// src/l5_sys/kmain.asm — L5 SYS: higher-half kernel bootstrap & firmware platform discovery
// Spec: docs/spec/02-boot-and-platform.md §1, §4, §6; 03-memory-and-vmm.md; 04-arch-hal-traps-and-scheduling.md

import "l0/errors.asm" as err
import "l0/types.asm" as typ
import "l0/boot_info.asm" as bi
import "l0/trap_types.asm" as tt
import "l0/platform_types.asm" as pt
import "l1/serial.asm" as serial
import "l1/platform.asm" as plat
import "l1/boot_validate.asm" as bv
import "l1/cpu.asm" as cpu_hal
import "l1/uaccess.asm" as uacc
import "l1/traps.asm" as traps
import "l1/timer.asm" as timer
import "l1/irq.asm" as irq_hal
import "l1/smp.asm" as smp_hal
import "l1/fpu.asm" as fpu_hal
import "l1/rtc_rng.asm" as rtc_rng
import "l2/pmm.asm" as pmm
import "l2/vmm.asm" as vmm
import "l2/heap.asm" as heap
import "l2/syspage.asm" as sysp
import "l3/smp_stress.asm" as smp_core
import "l3/iommu.asm" as iommu

if_arch x86
    bits 64
    TIMER_CTRL_MMIO_LEN = 0x1000
    TIMER_AUX_MMIO_LEN  = 0x1000
    KMAIN_IS_ARM64      = 0
elseif_arch aarch64
    TIMER_CTRL_MMIO_LEN = 0x10000
    TIMER_AUX_MMIO_LEN  = 0x20000
    KMAIN_IS_ARM64      = 1
end

region rodata
    align 8
msg_nl:
    byte "\n", 0
msg_boot_fail:
    byte "[BOOT-FAIL] code=", 0
msg_bss_fail:
    byte "[BOOT-FAIL] bss_not_zero\n", 0
msg_mm_fail:
    byte "[BOOT-FAIL] mm_init_failed\n", 0
msg_ktest_fail:
    byte "[KTEST-RESULT] FAIL passed=0 failed=1\n", 0
msg_smp_partial:
    byte "[SMP WARN] partial secondary CPU bringup\n", 0
end

region bss, nobits, align=8
    kmain_bss_canary: reserve u64
end

region text
    // kmain_probe_platform(arg0=boot_va, cpu)
    // Discovers real hardware addresses from ACPI (MADT/MCFG/HPET/FADT/SPCR) and/or bounds-checked FDT,
    // populates PlatformInfo, configures timer HAL & serial stride/SPCR UART before timer_init & dev_init.
    align 4
    contract kmain_probe_platform
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 576
        stack_net 0
    end
    kmain_probe_platform:
        do
            let in_boot @ abi.arg0
            let boot @ abi.s0, pinfo @ abi.s1, sdt_va @ abi.s2, sdt_cnt @ abi.s3, idx @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(tmp_va: u64, tmp_len: u64, is_xsdt: u64, sdt_len: u64, dtb_pa: u64), align 16
                boot = in_boot
                invoke plat.plat_get_info
                pinfo := r0

                // Seed initial PSCI HVC flag from boot_info (overridden below if FADT or FDT /psci specifies)
                t0 = mem64[boot + bi.RubyBootInfo.flags]
                t0 &= bi.BOOT_FLAG_PSCI_HVC
                if t0 ~= 0 then
                    t1 = mem64[pinfo + pt.PlatformInfo.flags]
                    t1 |= pt.PLAT_F_PSCI_HVC
                    mem64[pinfo + pt.PlatformInfo.flags] = t1
                end

                // ---- 1. ACPI Static Table Probing (RSDP -> XSDT/RSDT -> MADT/MCFG/HPET/FADT/SPCR) ----
                a0 = mem64[boot + bi.RubyBootInfo.rsdp_phys]
                if a0 ~= 0 then
                    a1 = typ.PAGE_SIZE
                    invoke vmm.vmm_map_fw_ro
                    if r1 == err.OK then
                        mem64[stack + frame.tmp_va] = r0
                        a0 := r0
                        invoke smp_hal.smp_parse_rsdp
                        sdt_va := r0                    // temporarily hold sdt_pa across unmap
                        mem64[stack + frame.is_xsdt] = r1
                        a0 = mem64[stack + frame.tmp_va]
                        a1 = typ.PAGE_SIZE
                        invoke vmm.vmm_unmap_fw_ro

                        if sdt_va ~= 0 then
                            a0 := sdt_va
                            invoke smp_core.smp_map_acpi_full
                            if r0 ~= 0 then
                                sdt_va := r0
                                mem64[stack + frame.sdt_len] = r1
                                a0 := sdt_va
                                a1 = mem64[stack + frame.is_xsdt]
                                invoke smp_hal.smp_sdt_entry_count
                                sdt_cnt := r0
                                idx = 0
                                while idx <u sdt_cnt do
                                    a0 := sdt_va
                                    a1 = mem64[stack + frame.is_xsdt]
                                    a2 := idx
                                    invoke smp_hal.smp_sdt_get_entry
                                    if r0 ~= 0 then
                                        a0 := r0
                                        invoke smp_core.smp_map_acpi_full
                                        if r0 ~= 0 then
                                            mem64[stack + frame.tmp_va] = r0
                                            mem64[stack + frame.tmp_len] = r1
                                            a0 := r0
                                            a1 := r1
                                            a2 := pinfo
                                            invoke smp_hal.smp_probe_acpi_table
                                            a0 = mem64[stack + frame.tmp_va]
                                            a1 = mem64[stack + frame.tmp_len]
                                            invoke vmm.vmm_unmap_fw_ro
                                        end
                                    end
                                    idx += 1
                                end
                                a0 := sdt_va
                                a1 = mem64[stack + frame.sdt_len]
                                invoke vmm.vmm_unmap_fw_ro
                            end
                        end
                    end
                end

                // ---- 2. Bounds-Checked FDT Platform Probing (GIC, PCIe ECAM + MMIO ranges, PSCI, UART) ----
                a0 = mem64[boot + bi.RubyBootInfo.dtb_phys]
                if a0 ~= 0 then
                    mem64[stack + frame.dtb_pa] = a0
                    a1 = mem64[boot + bi.RubyBootInfo.dtb_size]
                    if a1 == 0 then
                        a1 = typ.PAGE_SIZE
                        invoke vmm.vmm_map_fw_ro
                        if r1 == err.OK then
                            mem64[stack + frame.tmp_va] = r0
                            a0 := r0
                            a0 += 4
                            invoke smp_hal.fdt_read_be32
                            mem64[stack + frame.tmp_len] = r0
                            a0 = mem64[stack + frame.tmp_va]
                            a1 = typ.PAGE_SIZE
                            invoke vmm.vmm_unmap_fw_ro
                            a0 = mem64[stack + frame.dtb_pa]
                            a1 = mem64[stack + frame.tmp_len]
                        else
                            a1 = 0
                        end
                    end
                    if a1 >=u 40 then
                        movi @t0, smp_hal.FDT_MAX_SIZE
                        if a1 <=u t0 then
                            mem64[stack + frame.tmp_len] = a1
                            a0 = mem64[boot + bi.RubyBootInfo.dtb_phys]
                            invoke vmm.vmm_map_fw_ro
                            if r1 == err.OK then
                                mem64[stack + frame.tmp_va] = r0
                                a0 := r0
                                a1 = mem64[stack + frame.tmp_len]
                                a2 := pinfo
                                invoke smp_hal.smp_probe_fdt_platform
                                a0 = mem64[stack + frame.tmp_va]
                                a1 = mem64[stack + frame.tmp_len]
                                invoke vmm.vmm_unmap_fw_ro
                            end
                        end
                    end
                end

                // ---- 3. Configure Timer HAL & Serial Driver from Firmware-Probed PlatformInfo ----
                a0 := pinfo
                invoke timer.timer_configure_platform

                a0:32 = mem32[pinfo + pt.PlatformInfo.uart_stride]
                if a0 ~= 0 then
                    invoke serial.serial_set_stride
                end

                // Switch/enable console UART if ACPI SPCR discovered a real UART (different from boot_info or boot UART absent)
                t0 = mem64[pinfo + pt.PlatformInfo.flags]
                t0 &= pt.PLAT_F_SPCR_UART
                if t0 ~= 0 then
                    a0:32 = mem32[pinfo + pt.PlatformInfo.uart_kind]
                    a1 = mem64[pinfo + pt.PlatformInfo.uart_pa]
                    if a0:32 ~= bi.UART_KIND_NONE then
                        if a1 ~= 0 then
                            t0:32 = mem32[boot + bi.RubyBootInfo.uart_kind]
                            t1 = mem64[boot + bi.RubyBootInfo.uart_addr]
                            if t0:32 == bi.UART_KIND_NONE then
                                goto .apply_spcr
                            elseif t1 ~= a1 then
                            .apply_spcr:
                                if a0:32 == bi.UART_KIND_NS16550_PIO then
                                    invoke serial.init
                                else
                                    mem64[stack + frame.tmp_len] = a0
                                    a0 := a1
                                    a1 = typ.PAGE_SIZE
                                    a2 = typ.MEM_ATTR_UC
                                    invoke vmm.vmm_map_mmio
                                    if r1 == err.OK then
                                        a1 := r0
                                        a0 = mem64[stack + frame.tmp_len]
                                        invoke serial.init
                                    end
                                end
                            end
                        end
                    end
                end
            end
            ret
        end

    // kmain_init(arg0=boot_va, arg1=rx_bytes, arg2=ro_bytes) -> (ret0=boot_flags, ret1=bsp_kstack_top)
    // Validates RubyBootInfo v1 before touching UART, installs BSP CpuLocal + GDT/TSS/IST + G3 defenses,
    // builds canonical W^X VMM + sparse PageFrame[], seeds PMM buddy & all 4 kslab pools, probes ACPI/FDT
    // platform hardware, brings up timer & SMP, and publishes RO SysPage.
    align 4
if_arch aarch64
    contract kmain_init
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0, abi.ret1, cpu
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, x6, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 1024
        stack_net 0
    end
elseif_arch x86
    contract kmain_init
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0, abi.ret1, cpu
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 1024
        stack_net 0
    end
end
    kmain_init:
        do
            let boot_in @ abi.arg0, rx_in @ abi.arg1, ro_in @ abi.arg2
            let boot @ abi.s0, bflags @ abi.s1, bbase @ abi.s2, bused @ abi.s3, cnt @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(rx_sz: u64, ro_sz: u64, p0: u64, p1: u64, p2: u64, p3: u64), align 16
                boot = boot_in
                mem64[stack + frame.rx_sz] = rx_in
                mem64[stack + frame.ro_sz] = ro_in
                bflags = bi.BOOT_FLAG_PSCI_HVC

                // 1. Verify nobits .bss was zeroed by boot adapter (only init_default UART on failure!)
                addr @a0, kmain_bss_canary
                a1 = mem64[a0]
                if a1 ~= 0 then
                    invoke serial.init_default
                    addr @a0, msg_bss_fail
                    invoke serial.write_cstr
                    addr @a0, msg_ktest_fail
                    invoke serial.write_cstr
                    invoke serial.drain
                    a0 = typ.KTEST_EXIT_FAIL
                    a1 := bflags
                    invoke plat.exit_vm
                end

                // 2. Validate RubyBootInfo v1 contract BEFORE touching any UART hardware!
                a0 := boot
                invoke bv.validate_boot_info
                if r0 ~= bv.BF_OK then
                    bbase := r0
                    if bbase >u bv.BF_BAD_BOOT_PTR then
                        bflags = mem64[boot + bi.RubyBootInfo.flags]
                    end
                    // Safe fallback UART only for [BOOT-FAIL] diagnostics on unvalidated boot_info
                    invoke serial.init_default
                    addr @a0, msg_boot_fail
                    invoke serial.write_cstr
                    a0 := bbase
                    invoke serial.write_hex64
                    addr @a0, msg_nl
                    invoke serial.write_cstr
                    addr @a0, msg_ktest_fail
                    invoke serial.write_cstr
                    invoke serial.drain
                    a0 = typ.KTEST_EXIT_FAIL
                    a1 := bflags
                    invoke plat.exit_vm
                end

                // 3. Initialize serial strictly from validated boot_info.uart_kind / uart_addr (handles UART_KIND_NONE!)
                bflags = mem64[boot + bi.RubyBootInfo.flags]
                a0:32 = mem32[boot + bi.RubyBootInfo.uart_kind]
                a1 = mem64[boot + bi.RubyBootInfo.uart_addr]
                invoke serial.init

                // 4. Bring up BSP CpuLocal[0], higher-half GDT/TSS/IST1..3, pinned cpu reg, & G3 defenses
                a0:32 = mem32[boot + bi.RubyBootInfo.bsp_hw_id]
                a1 = 0
                invoke cpu_hal.cpu_init_bsp
                invoke cpu_hal.cpu_enable_hardening

                // 5. Install IDT / VBAR_EL1 with static sorted ExFixupTable[], FPU & SYSCALL MSRs (IRQs masked)
                invoke uacc.uaccess_fixup_info
                a0 := r0
                a1 := r1
                invoke traps.traps_init_bsp
                invoke fpu_hal.fpu_init_cpu
                invoke traps.traps_init_syscall

                // 6. Find pre-buddy bump window & build canonical W^X VMM + sparse PageFrame[] + unmap trampoline
                a0 := boot
                invoke pmm.pmm_find_bump_window
                if r0 == 0 then
                    goto .mm_fail
                end
                bbase := r0
                a2 := r1
                a0 := boot
                a1 := bbase
                a3 = mem64[stack + frame.rx_sz]
                a4 = mem64[stack + frame.ro_sz]
                invoke vmm.vmm_init_kernel
                if r1 ~= err.OK then
                    goto .mm_fail
                end
                bused := r0

                // 7. Initialize Order 0..10 buddy PMM over remaining USABLE pages & wire CpuLocal[] for magazine stats
                a0 := boot
                a1 := bbase
                a2 := bused
                invoke pmm.pmm_init
                if r0 ~= err.OK then
                    goto .mm_fail
                end
                invoke cpu_hal.cpu_get_table
                a0 := r0
                invoke pmm.pmm_set_cpu_table

                // 8. Supply 192 runtime PT pages from PMM reserve to VMM for kstacks, APs, FW tables, ECAM & MMIO
                cnt = 192
                while cnt ~= 0 do
                    a0 = 0
                    a1 = 1
                    invoke pmm.pmm_alloc_order
                    if r1 ~= err.OK then
                        goto .mm_fail
                    end
                    a0 := r0
                    invoke vmm.vmm_supply_pt_page
                    cnt -= 1
                end

                // 9. Allocate 4 pages (16 KiB) & map VM_GUARD_BOTH BSP kernel stack slot 0
                a0 = 0
                a1 = 1
                invoke pmm.pmm_alloc_order
                if r1 ~= err.OK then
                    goto .mm_fail
                end
                mem64[stack + frame.p0] = r0
                a0 = 0
                a1 = 1
                invoke pmm.pmm_alloc_order
                if r1 ~= err.OK then
                    goto .mm_fail
                end
                mem64[stack + frame.p1] = r0
                a0 = 0
                a1 = 1
                invoke pmm.pmm_alloc_order
                if r1 ~= err.OK then
                    goto .mm_fail
                end
                mem64[stack + frame.p2] = r0
                a0 = 0
                a1 = 1
                invoke pmm.pmm_alloc_order
                if r1 ~= err.OK then
                    goto .mm_fail
                end
                mem64[stack + frame.p3] = r0

                a0 = 0
                a1 = mem64[stack + frame.p0]
                a2 = mem64[stack + frame.p1]
                a3 = mem64[stack + frame.p2]
                a4 = mem64[stack + frame.p3]
                invoke vmm.vmm_map_kstack_slot
                if r1 ~= err.OK then
                    goto .mm_fail
                end
                bbase := r0                             // bsp_kstack_top = 0xfffff00000005000
                a0 := bbase
                invoke cpu_hal.cpu_set_kstack_top

                // 10. Initialize kernel scratch arena (std/arena.asm) & ALL 4 lock-free kslab pools (64/256/1024/2048 B)
                a0 = 0
                a1 = 1
                invoke pmm.pmm_alloc_order
                if r1 ~= err.OK then
                    goto .mm_fail
                end
                a2 = r0
                movi @a0, typ.RUBY_HHDM_BASE
                a0 += a2
                a1 = typ.PAGE_SIZE
                invoke heap.karena_init

                // Pool 0: 64 B x 56 slots in 1 page (4096 B: 56*64 + 56*4 = 3808 <= 4096)
                a0 = 0
                a1 = 1
                invoke pmm.pmm_alloc_order
                if r1 ~= err.OK then
                    goto .mm_fail
                end
                movi @a3, typ.RUBY_HHDM_BASE
                a3 += r0
                a0 = 0
                a1 = 64
                a2 = 56
                a4 = typ.PAGE_SIZE
                invoke heap.kslab_init
                if r0 ~= err.OK then
                    goto .mm_fail
                end

                // Pool 1: 256 B x 30 slots in order-1 (8192 B: 30*256 + 30*4 = 7800 <= 8192)
                a0 = 1
                a1 = 1
                invoke pmm.pmm_alloc_order
                if r1 ~= err.OK then
                    goto .mm_fail
                end
                movi @a3, typ.RUBY_HHDM_BASE
                a3 += r0
                a0 = 1
                a1 = 256
                a2 = 30
                movi @a4, typ.PAGE_SIZE * 2
                invoke heap.kslab_init
                if r0 ~= err.OK then
                    goto .mm_fail
                end

                // Pool 2: 1024 B x 15 slots in order-2 (16384 B: 15*1024 + 15*4 = 15420 <= 16384)
                a0 = 2
                a1 = 1
                invoke pmm.pmm_alloc_order
                if r1 ~= err.OK then
                    goto .mm_fail
                end
                movi @a3, typ.RUBY_HHDM_BASE
                a3 += r0
                a0 = 2
                a1 = 1024
                a2 = 15
                movi @a4, typ.PAGE_SIZE * 4
                invoke heap.kslab_init
                if r0 ~= err.OK then
                    goto .mm_fail
                end

                // Pool 3: 2048 B x 7 slots in order-2 (16384 B: 7*2048 + 7*4 = 14364 <= 16384)
                a0 = 2
                a1 = 1
                invoke pmm.pmm_alloc_order
                if r1 ~= err.OK then
                    goto .mm_fail
                end
                movi @a3, typ.RUBY_HHDM_BASE
                a3 += r0
                a0 = 3
                a1 = 2048
                a2 = 7
                movi @a4, typ.PAGE_SIZE * 4
                invoke heap.kslab_init
                if r0 ~= err.OK then
                    goto .mm_fail
                end

                // 11. Firmware Platform Discovery (ACPI MADT/MCFG/HPET/FADT/SPCR & FDT) BEFORE timer_init & dev_init!
                a0 := boot
                invoke kmain_probe_platform

                // 11b. Initialize Hardware IOMMU (Intel VT-d / ARM SMMUv3) if discovered in firmware tables!
                invoke plat.plat_get_info
                a0 := r0
                invoke iommu.iommu_init

                // 12. Map firmware-probed interrupt controller & local timer MMIO (UC) via VMM and initialize timer HAL
                invoke timer.timer_hw_addrs
                mem64[stack + frame.p0] = r0            // ctrl_pa (LAPIC / GICD)
                mem64[stack + frame.p1] = r1            // aux_pa  (HPET / GICR)

                a0 = mem64[stack + frame.p0]
                movi @a1, TIMER_CTRL_MMIO_LEN
                a2 = typ.MEM_ATTR_UC
                invoke vmm.vmm_map_mmio
                if r1 ~= err.OK then
                    goto .mm_fail
                end
                mem64[stack + frame.p2] = r0            // ctrl_va

                movi @a1, TIMER_AUX_MMIO_LEN
                t0 = KMAIN_IS_ARM64
                if t0 ~= 0 then
                    // On aarch64 map full GICR discovery window (up to 4 MiB) to locate BSP's exact MPIDR frame
                    invoke plat.plat_get_info
                    t0 = mem64[r0 + pt.PlatformInfo.gicr_size]
                    if t0 >u a1 then
                        a1 := t0
                    end
                    movi @t0, 0x400000
                    if a1 >u t0 then
                        a1 := t0
                    end
                end
                mem64[stack + frame.p0] = a1            // save aux_map_len
                a0 = mem64[stack + frame.p1]
                a2 = typ.MEM_ATTR_UC
                invoke vmm.vmm_map_mmio
                if r1 ~= err.OK then
                    goto .mm_fail
                end
                mem64[stack + frame.p3] = r0            // aux_va

                t0 = KMAIN_IS_ARM64
                if t0 ~= 0 then
                    // Match BSP's exact GICR frame via GICR_TYPER affinity walk (fallback to aux_va if absent)
                    invoke timer.timer_read_hw_id
                    a2 := r0
                    a0 = mem64[stack + frame.p3]
                    a1 = mem64[stack + frame.p0]
                    invoke timer.a64_find_gicr_for_mpidr
                    if r0 ~= 0 then
                        mem64[stack + frame.p3] = r0
                    end
                end

                a0 = mem64[stack + frame.p2]
                invoke traps.traps_set_timer_eoi_va

                a0 = mem64[stack + frame.p2]
                a1 = mem64[stack + frame.p3]
                invoke timer.timer_init
                if r0 ~= err.OK then
                    goto .mm_fail
                end

                // 12b. Initialize external hardware interrupt controller (IOAPIC on x86_64 / GICv3/v2 SPIs on aarch64) & UART RX IRQ
                t0 = KMAIN_IS_ARM64
                if t0 == 0 then
                    invoke plat.plat_get_info
                    mem64[stack + frame.p0] = r0        // save pinfo
                    t0 = mem64[r0 + pt.PlatformInfo.flags]
                    t0 &= pt.PLAT_F_IOAPIC
                    if t0 ~= 0 then
                        a0 = mem64[r0 + pt.PlatformInfo.ioapic_pa]
                        if a0 ~= 0 then
                            a1 = typ.PAGE_SIZE
                            a2 = typ.MEM_ATTR_UC
                            invoke vmm.vmm_map_mmio
                            if r1 == err.OK then
                                mem64[stack + frame.p1] = r0    // ioapic_va
                                invoke timer.timer_read_hw_id
                                mem64[stack + frame.p3] = r0    // bsp_hw_id
                                a2 := r0
                                a0 = mem64[stack + frame.p0]
                                a1:32 = mem32[a0 + pt.PlatformInfo.ioapic_gsi_base]
                                a0 = mem64[stack + frame.p1]
                                invoke irq_hal.irq_init_ioapic
                                invoke serial.serial_get_kind
                                if r0:32 == bi.UART_KIND_NS16550_PIO then
                                    invoke serial.serial_enable_rx_irq
                                    a0 = 4
                                    a1 = tt.VEC_COM1_X64
                                    a2 = 0
                                    a3 = mem64[stack + frame.p3]
                                    invoke irq_hal.irq_route_ioapic
                                end
                            end
                        end
                    end
                else
                    invoke plat.plat_get_info
                    t0 = mem64[r0 + pt.PlatformInfo.flags]
                    a2 = 0
                    a0 = t0
                    a0 &= pt.PLAT_F_GICV2
                    if a0 ~= 0 then
                        a0 = t0
                        a0 &= pt.PLAT_F_GICV3
                        if a0 == 0 then
                            a2 = 1
                        end
                    end
                    mem64[stack + frame.p0] = a2        // is_gicv2
                    invoke timer.timer_read_hw_id
                    a1 := r0                            // bsp_mpidr
                    a0 = mem64[stack + frame.p2]        // gicd_va
                    a2 = mem64[stack + frame.p0]        // is_gicv2
                    invoke irq_hal.irq_init_gic_spi
                    invoke serial.serial_get_kind
                    if r0:32 == bi.UART_KIND_PL011 then
                        invoke serial.serial_enable_rx_irq
                        a0 = tt.SPI_PL011_A64
                        a1 = 0                          // level-sensitive
                        invoke irq_hal.irq_enable_spi
                    end
                end

                // 12c. Initialize Wall-Clock RTC (CMOS MC146818 / PL031) & Hardware Entropy ChaCha20 CSPRNG
                a0 = 0
                mem64[stack + frame.p0] = a0            // pl031_va = 0 by default
                t0 = KMAIN_IS_ARM64
                if t0 ~= 0 then
                    invoke plat.plat_get_info
                    t0 = mem64[r0 + pt.PlatformInfo.flags]
                    t0 &= pt.PLAT_F_RTC_PL031
                    if t0 ~= 0 then
                        a0 = mem64[r0 + pt.PlatformInfo.rtc_pa]
                        if a0 ~= 0 then
                            a1 = typ.PAGE_SIZE
                            a2 = typ.MEM_ATTR_UC
                            invoke vmm.vmm_map_mmio
                            if r1 == err.OK then
                                mem64[stack + frame.p0] = r0
                            end
                        end
                    end
                end
                invoke timer.timer_now_ns
                a1 := r0
                a0 = mem64[stack + frame.p0]
                invoke rtc_rng.rtc_init
                invoke timer.timer_now_ns
                a0 := r0
                invoke rtc_rng.rng_init

                // 13. Discover & bring up secondary CPUs; check return value and warn if partial
                a0 := boot
                invoke smp_core.smp_bringup_all
                mem64[stack + frame.p0] = r0            // online_count
                invoke smp_core.smp_discovered_count
                r0 += 1                                 // expected total = BSP + discovered APs
                t0 = mem64[stack + frame.p0]
                if t0 <u r0 then
                    addr @a0, msg_smp_partial
                    invoke serial.write_cstr
                end

                // 14. Allocate and publish RO RubySysPage (Cache Line 0 topology + SeqLock clock)
                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    goto .mm_fail
                end
                mem64[stack + frame.p0] = r0
                invoke pmm.pmm_get_total_pages
                r0 <<= 12
                mem64[stack + frame.p1] = r0
                invoke smp_core.smp_online_count
                mem64[stack + frame.p2] = r0
                invoke fpu_hal.fpu_probe_features
                a2 := r0
                a0 = mem64[stack + frame.p0]
                a1 = mem64[stack + frame.p2]
                a3 = mem64[stack + frame.p1]
                invoke sysp.syspage_init

                r0 := bflags
                r1 := bbase
                goto .ok_ret

            .mm_fail:
                addr @a0, msg_mm_fail
                invoke serial.write_cstr
                addr @a0, msg_ktest_fail
                invoke serial.write_cstr
                invoke serial.drain
                a0 = typ.KTEST_EXIT_FAIL
                a1 := bflags
                invoke plat.exit_vm
            .ok_ret:
            end
            ret
        end
end
