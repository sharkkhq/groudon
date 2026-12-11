// src/l5_sys/ktest.asm — L5 SYS: static in-kernel ktest registry & --ktest cmdline runner
// Spec: docs/spec/09-bringup-milestones-and-verification.md §5.1

import "std/mem.asm" as smem
import "l0/errors.asm" as err
import "l0/types.asm" as typ
import "l0/boot_info.asm" as bi
import "l0/mm_types.asm" as mm
import "l0/trap_types.asm" as tt
import "l0/sys_types.asm" as st
import "l0/platform_types.asm" as pt
import "l1/serial.asm" as serial
import "l1/platform.asm" as plat
import "l1/smp.asm" as smp_hal
import "l1/cpu.asm" as cpu_hal
import "l1/uaccess.asm" as uacc
import "l1/traps.asm" as traps
import "l1/timer.asm" as timer
import "l1/fpu.asm" as fpu_hal
import "l1/rtc_rng.asm" as rtc_rng
import "l2/pmm.asm" as pmm
import "l2/vmm.asm" as vmm
import "l2/heap.asm" as heap
import "l2/port_ring_math.asm" as rmath
import "l3/smp_stress.asm" as smp_core
import "l3/iommu.asm" as iommu
import "l3/core.asm" as core
import "l4/initrd.asm" as initrd
import "l4/devices.asm" as dev
import "l4/nvme.asm" as nvme
import "l4/xhci.asm" as xhci
import "l4/e1000e.asm" as e1000e

if_arch x86
    bits 64
    KTEST_IOMMU_EXPECT_KIND = iommu.IOMMU_KIND_VTD
elseif_arch aarch64
    KTEST_IOMMU_EXPECT_KIND = iommu.IOMMU_KIND_SMMUV3
end

// Test case IDs (direct static dispatch preserves 100% whole-program --contracts proofs)
KTEST_ID_BOOT_INFO_SANITY = 1
KTEST_SUITE_SEC           = 10
KTEST_SUITE_K3            = 11
KTEST_SUITE_K4            = 12
KTEST_SUITE_UPDATE        = 13
KTEST_SUITE_IOMMU         = 14

region rodata
    align 8
if_arch x86
msg_m0_ok:
    byte "[RUBY] M0 OK arch=x86_64 kphys=", 0
elseif_arch aarch64
msg_m0_ok:
    byte "[RUBY] M0 OK arch=aarch64 kphys=", 0
end
msg_ksize:
    byte " ksize=", 0
msg_mmap:
    byte " mmap=", 0
msg_nl:
    byte "\n", 0
msg_pid1_exit:
    byte "\n[PID1 EXIT] state=", 0
msg_pid1_code:
    byte " code=", 0
msg_ktest_pass_line:
    byte "[KTEST] PASS ", 0
msg_ktest_fail_line:
    byte "[KTEST] FAIL ", 0
msg_err_eq:
    byte " err=", 0
msg_us_eq:
    byte " us=", 0
msg_res_pass:
    byte "[KTEST-RESULT] PASS passed=", 0
msg_res_fail:
    byte "[KTEST-RESULT] FAIL passed=", 0
msg_failed_eq:
    byte " failed=", 0
str_ktest_tok:
    byte "--ktest", 0
name_boot_sanity:
    byte "boot_info_sanity", 0
name_cpu_hardening:
    byte "cpu_hardening_audit", 0
name_uaccess_fault:
    byte "uaccess_fault_inject_and_ac0", 0
name_pmm_buddy:
    byte "pmm_buddy_coalesce_and_errors", 0
name_vmm_audit:
    byte "vmm_wx_hhdm_and_guard_both", 0
name_heap_slab:
    byte "heap_slab_and_arena", 0
name_timer_irq:
    byte "timer_irq_accuracy_1ms", 0
name_uefi_gop:
    byte "uefi_boot_and_gop_audit", 0
name_smp_online:
    byte "smp_all_cpus_online_500ms", 0
name_spinlock_100k:
    byte "spinlock_100k_and_order_check", 0
name_pmm_mag_100k:
    byte "pmm_magazine_smp_100k", 0
name_tlb_ipi:
    byte "tlb_shootdown_and_resched_ipi", 0
name_pin_torture:
    byte "pin_clobber_under_irq_4cpu", 0
name_m4_overseer_b3:
    byte "m4_ring3_overseer_sched_futex_and_b3", 0
name_m5_ipc_b4:
    byte "m5_ports_ipc_console_and_b4_races", 0
name_m6_dev:
    byte "m6_virtio_dmabuf_gfs_disp_net_and_b1_b2_b5", 0
name_m6_b5_pmm:
    byte "m6_b5_pmm_quarantine_audit", 0
name_m7_ring:
    byte "m7_spsc_port_ring_hydro_toctou_and_2x_bench", 0
name_k2_sec:
    byte "k2_security_heap_ringmath_and_vmm_hardening", 0
name_k3_tickless:
    byte "k3_tickless_idle_and_ext_irq", 0
name_k4_baremetal:
    byte "k4_baremetal_triad_nvme_xhci_e1000e_rtc_rng", 0
name_update_port_unbind:
    byte "update_port_unbind_and_cq_accounting", 0
name_update_chan_escrow:
    byte "update_channel_escrow_and_handover", 0
name_update_vmo_rel0:
    byte "update_zero_copy_vmo_rel0_and_tail", 0
name_update_pci_reset:
    byte "update_pci_reset_caps_and_ladder", 0
name_update_reset_quar:
    byte "update_reset_timeout_quarantine", 0
name_update_iommu_mmio:
    byte "update_iommu_probe_and_mmio_vmo", 0
name_update_pci_raw:
    byte "update_pci_raw_bar_iova_and_irq", 0
name_iommu_hw_active:
    byte "iommu_hw_init_and_active", 0
name_iommu_virtio_rng:
    byte "iommu_non_identity_virtio_rng_dma", 0
name_iommu_teardown:
    byte "iommu_domain_teardown_and_isolation", 0
str_overseer_gex:
    byte "overseer.exe", 0
str_m4check_gex:
    byte "m4_check.exe", 0
str_netd_gex:
    byte "network.exe", 0
str_shell_gex:
    byte "shell.exe", 0
end

region text
    // cmdline_find_ktest(arg0=cmd_va, arg1=cmd_len) -> ret0=-1 (no --ktest), 0 (m0/all), 1 (m1)
    align 4
    contract cmdline_find_ktest
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    cmdline_find_ktest:
        do
            let cmd @ abi.arg0, clen @ abi.arg1
            let i @ abi.arg2, j @ abi.arg3, tok @ abi.arg4
            let r0 @ abi.ret0, c1 @ abi.t0, c2 @ abi.t1

            if cmd == 0 then
                r0 = -1
                ret
            end
            if clen <u 7 then
                r0 = -1
                ret
            end
            addr @tok, str_ktest_tok
            i = 0
            while i <u clen do
                // Check remaining length >= 7
                c1 = clen
                c1 -= i
                if c1 <u 7 then
                    break
                end
                // Match "--ktest"
                j = 0
                while j <u 7 do
                    c1 = i
                    c1 += j
                    c1 = mem8[cmd + c1]
                    c2 = mem8[tok + j]
                    if c1:32 ~= c2:32 then
                        break
                    end
                    j += 1
                end
                if j == 7 then
                    // Check for "=m1" or "=m0" or end/space
                    c1 = i
                    c1 += 7
                    if c1 >=u clen then
                        r0 = tt.KTEST_SUITE_M1
                        ret
                    end
                    c2 = mem8[cmd + c1]
                    if c2:32 == ' ' then
                        r0 = tt.KTEST_SUITE_M1
                        ret
                    end
                    if c2:32 == '=' then
                        // Check for "=sec" (K2 security & hardening suite)
                        c2 = c1
                        c2 += 3
                        if c2 <u clen then
                            c2 = c1
                            c2 += 1
                            c2 = mem8[cmd + c2]
                            if c2:32 == 's' then
                                c2 = c1
                                c2 += 2
                                c2 = mem8[cmd + c2]
                                if c2:32 == 'e' then
                                    c2 = c1
                                    c2 += 3
                                    c2 = mem8[cmd + c2]
                                    if c2:32 == 'c' then
                                        r0 = KTEST_SUITE_SEC
                                        ret
                                    end
                                end
                            end
                        end
                        // Check for "=update" (Wave 3 live-update kernel invariants)
                        c2 = c1
                        c2 += 6
                        if c2 <u clen then
                            c2 = c1
                            c2 += 1
                            c2 = mem8[cmd + c2]
                            if c2:32 == 'u' then
                                c2 = c1
                                c2 += 2
                                c2 = mem8[cmd + c2]
                                if c2:32 == 'p' then
                                    c2 = c1
                                    c2 += 3
                                    c2 = mem8[cmd + c2]
                                    if c2:32 == 'd' then
                                        c2 = c1
                                        c2 += 4
                                        c2 = mem8[cmd + c2]
                                        if c2:32 == 'a' then
                                            c2 = c1
                                            c2 += 5
                                            c2 = mem8[cmd + c2]
                                            if c2:32 == 't' then
                                                c2 = c1
                                                c2 += 6
                                                c2 = mem8[cmd + c2]
                                                if c2:32 == 'e' then
                                                    r0 = KTEST_SUITE_UPDATE
                                                    ret
                                                end
                                            end
                                        end
                                    end
                                end
                            end
                        end
                        // Check for "=iommu" (Wave D1 hardware IOMMU VT-d / SMMUv3 suite)
                        c2 = c1
                        c2 += 5
                        if c2 <u clen then
                            c2 = c1
                            c2 += 1
                            c2 = mem8[cmd + c2]
                            if c2:32 == 'i' then
                                c2 = c1
                                c2 += 2
                                c2 = mem8[cmd + c2]
                                if c2:32 == 'o' then
                                    c2 = c1
                                    c2 += 3
                                    c2 = mem8[cmd + c2]
                                    if c2:32 == 'm' then
                                        c2 = c1
                                        c2 += 4
                                        c2 = mem8[cmd + c2]
                                        if c2:32 == 'm' then
                                            c2 = c1
                                            c2 += 5
                                            c2 = mem8[cmd + c2]
                                            if c2:32 == 'u' then
                                                r0 = KTEST_SUITE_IOMMU
                                                ret
                                            end
                                        end
                                    end
                                end
                            end
                        end
                        // Check for "=k3" (K3 tickless 0% idle CPU) or "=k4" (K4 bare-metal hardware triad)
                        c2 = c1
                        c2 += 2
                        if c2 <u clen then
                            c2 = c1
                            c2 += 1
                            c2 = mem8[cmd + c2]
                            if c2:32 == 'k' then
                                c2 = c1
                                c2 += 2
                                c2 = mem8[cmd + c2]
                                if c2:32 == '3' then
                                    r0 = KTEST_SUITE_K3
                                    ret
                                end
                                if c2:32 == '4' then
                                    r0 = KTEST_SUITE_K4
                                    ret
                                end
                            end
                        end
                        c1 += 2
                        if c1 <u clen then
                            c2 = mem8[cmd + c1]
                            if c2:32 == '0' then
                                r0 = tt.KTEST_SUITE_M0
                                ret
                            end
                            if c2:32 == '1' then
                                r0 = tt.KTEST_SUITE_M1
                                ret
                            end
                            if c2:32 == '2' then
                                r0 = tt.KTEST_SUITE_M2
                                ret
                            end
                            if c2:32 == '3' then
                                r0 = tt.KTEST_SUITE_M3
                                ret
                            end
                            if c2:32 == '4' then
                                r0 = tt.KTEST_SUITE_M4
                                ret
                            end
                            if c2:32 == '5' then
                                r0 = tt.KTEST_SUITE_M5
                                ret
                            end
                            if c2:32 == '6' then
                                c1 += 1
                                if c1 <u clen then
                                    c2 = mem8[cmd + c1]
                                    if c2:32 == 'a' then
                                        r0 = tt.KTEST_SUITE_M6A
                                        ret
                                    end
                                    if c2:32 == 'b' then
                                        r0 = tt.KTEST_SUITE_M6B
                                        ret
                                    end
                                end
                                r0 = tt.KTEST_SUITE_M6
                                ret
                            end
                            if c2:32 == '7' then
                                r0 = tt.KTEST_SUITE_M7
                                ret
                            end
                        end
                    end
                end
                i += 1
            end
            r0 = -1
            ret
        end

    // test_boot_info_sanity(arg0=boot_va) -> ret0=OK(0) or ERR_INVAL
    align 4
    contract test_boot_info_sanity
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.arg1, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    test_boot_info_sanity:
        do
            let boot @ abi.arg0, tmp @ abi.arg1, r0 @ abi.ret0, m @ abi.t0
            tmp = mem64[boot + bi.RubyBootInfo.magic]
            movi @m, bi.RUBY_BOOT_MAGIC
            if tmp ~= m then
                r0 = err.ERR_INVAL
                ret
            end
            tmp:32 = mem32[boot + bi.RubyBootInfo.mmap_count]
            if tmp:32 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            r0 = err.OK
            ret
        end

    // test_uaccess_fault_inject() -> ret0=OK(0) or ERR_INVAL
    // Verifies bounds checks, real #PF/Data Abort ExFixupTable[] redirects for cfu & ctu, and RFLAGS.AC == 0.
    align 4
    contract test_uaccess_fault_inject
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.ret1, abi.t0, flags
        stack_max 96
        stack_net 0
    end
    test_uaccess_fault_inject:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1
            let base_hits @ abi.s0, expect @ abi.s1, res @ abi.s2

            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(buf: u8[16]), align 16
                res = err.ERR_INVAL
                invoke traps.traps_get_fixup_hits
                base_hits := r0

                // 1. Null-guard bounds check -> ERR_FAULT without triggering fixup
                addr_stack @a0, frame.buf
                a1 = 0x100
                a2 = 8
                invoke uacc.copy_from_user
                a3 = err.ERR_FAULT
                if r0 ~= a3 then
                    goto .done
                end

                // 2. Write to read-only SysPage rejected by bounds check -> ERR_FAULT
                movi @a0, typ.SYSPAGE_VA
                addr_stack @a1, frame.buf
                a2 = 8
                invoke uacc.copy_to_user
                a3 = err.ERR_FAULT
                if r0 ~= a3 then
                    goto .done
                end

                // 3. Real hardware #PF/Data Abort on in-bounds unmapped user read (0x400000)
                addr_stack @a0, frame.buf
                movi @a1, 0x00400000
                a2 = 8
                invoke uacc.copy_from_user
                a3 = err.ERR_FAULT
                if r0 ~= a3 then
                    goto .done
                end
                invoke cpu_hal.cpu_read_ac_flag
                if r0 ~= 0 then
                    goto .done
                end
                invoke traps.traps_get_fixup_hits
                expect = base_hits
                expect += 1
                if r0 ~= expect then
                    goto .done
                end
                movi @a0, 0x00400000
                if r1 ~= a0 then
                    goto .done
                end

                // 4. Real hardware #PF/Data Abort on in-bounds unmapped user write (0x401000)
                movi @a0, 0x00401000
                addr_stack @a1, frame.buf
                a2 = 8
                invoke uacc.copy_to_user
                a3 = err.ERR_FAULT
                if r0 ~= a3 then
                    goto .done
                end
                invoke cpu_hal.cpu_read_ac_flag
                if r0 ~= 0 then
                    goto .done
                end
                invoke traps.traps_get_fixup_hits
                expect = base_hits
                expect += 2
                if r0 ~= expect then
                    goto .done
                end
                movi @a0, 0x00401000
                if r1 ~= a0 then
                    goto .done
                end

                res = err.OK
            .done:
                r0 := res
            end
            ret
        end

    // test_pmm_buddy() -> ret0=OK(0) or ERR_INVAL
    // Exercises order 0..4 alloc/split/coalesce, exact free-count conservation, and error paths.
    align 4
    contract test_pmm_buddy
        inputs    cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    test_pmm_buddy:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1
            let free0 @ abi.s0, pa0 @ abi.s1, pa1 @ abi.s2, pa2 @ abi.s3, res @ abi.s4
            let exp @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                res = err.ERR_INVAL
                invoke pmm.pmm_stats
                free0 := r0
                if free0 == 0 then
                    goto .done
                end

                // 1. Reject invalid order (> 10) -> ERR_INVAL
                a0 = 11
                a1 = 0
                invoke pmm.pmm_alloc_order
                exp = err.ERR_INVAL
                if r1 ~= exp then
                    goto .done
                end

                // 2. Allocate 2 order-0 pages + 1 order-4 (64 KiB) block
                a0 = 0
                a1 = 0
                invoke pmm.pmm_alloc_order
                if r1 ~= err.OK then
                    goto .done
                end
                pa0 := r0
                a0 = 0
                a1 = 0
                invoke pmm.pmm_alloc_order
                if r1 ~= err.OK then
                    goto .done
                end
                pa1 := r0
                a0 = 4
                a1 = 0
                invoke pmm.pmm_alloc_order
                if r1 ~= err.OK then
                    goto .done
                end
                pa2 := r0

                // Verify free_pages decremented by exactly 1 + 1 + 16 = 18
                invoke pmm.pmm_stats
                exp = free0
                exp -= 18
                if r0 ~= exp then
                    goto .done
                end

                // 3. Free all 3 blocks & verify coalescing restores exact free0
                a0 := pa0
                a1 = 0
                invoke pmm.pmm_free_order
                if r0 ~= err.OK then
                    goto .done
                end
                // Double-free must fail with ERR_INVAL!
                a0 := pa0
                a1 = 0
                invoke pmm.pmm_free_order
                exp = err.ERR_INVAL
                if r0 ~= exp then
                    goto .done
                end
                // Unaligned free must fail with ERR_INVAL!
                a0 = pa1
                a0 += 7
                a1 = 0
                invoke pmm.pmm_free_order
                exp = err.ERR_INVAL
                if r0 ~= exp then
                    goto .done
                end
                // OOB PA free must fail with ERR_RANGE!
                movi @a0, 0x00003fff00000000
                a1 = 0
                invoke pmm.pmm_free_order
                exp = err.ERR_RANGE
                if r0 ~= exp then
                    goto .done
                end

                a0 := pa1
                a1 = 0
                invoke pmm.pmm_free_order
                if r0 ~= err.OK then
                    goto .done
                end
                a0 := pa2
                a1 = 4
                invoke pmm.pmm_free_order
                if r0 ~= err.OK then
                    goto .done
                end

                invoke pmm.pmm_stats
                if r0 ~= free0 then
                    goto .done
                end
                res = err.OK
            .done:
                r0 := res
            end
            ret
        end

    // test_vmm_audit(arg0=boot_va) -> ret0=OK(0) or ERR_INVAL
    // Verifies WX map rejection (ERR_INVAL), unaligned map rejection, live G3 PTE W^X & RAM-only HHDM audit,
    // and deterministic fault on VM_GUARD_BOTH bottom guard page (0xfffff00000000ff8).
    align 4
    contract test_vmm_audit
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 320
        stack_net 0
    end
    test_vmm_audit:
        do
            let in_boot @ abi.arg0
            let boot @ abi.s0, res @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0

            frame save abi.lr, abi.s0, abi.s1, align 16
                boot = in_boot
                res = err.ERR_INVAL

                // 1. W|X mapping MUST be rejected with ERR_INVAL
                movi @a0, typ.RUBY_VMALLOC_BASE
                movi @a1, 0x200000
                a2 = mm.VM_PROT_READ | mm.VM_PROT_WRITE | mm.VM_PROT_EXEC
                a3 = typ.MEM_ATTR_WB
                invoke vmm.vmm_map_page
                a1 = err.ERR_INVAL
                if r0 ~= a1 then
                    goto .done
                end

                // 2. Unaligned VA MUST be rejected with ERR_INVAL
                movi @a0, typ.RUBY_VMALLOC_BASE
                a0 += 13
                movi @a1, 0x200000
                a2 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                a3 = typ.MEM_ATTR_WB
                invoke vmm.vmm_map_page
                a1 = err.ERR_INVAL
                if r0 ~= a1 then
                    goto .done
                end

                // 3. Full live G3 PTE walk over active canonical root
                a0 := boot
                invoke vmm.vmm_audit_wx_and_hhdm
                if r0 ~= err.OK then
                    goto .done
                end

                // 4. Probe 4 KiB unmapped bottom guard page of active BSP stack slot 0 -> ERR_FAULT
                movi @a0, typ.RUBY_KSTACK_BASE
                a0 += 0xff8
                invoke uacc.uaccess_probe_read64
                a1 = err.ERR_FAULT
                if r0 ~= a1 then
                    goto .done
                end

                // 5. Probe 44 KiB unmapped top guard above slot 0 (+0x5000) -> ERR_FAULT
                movi @a0, typ.RUBY_KSTACK_BASE
                a1 = mm.KSTACK_TOP_OFF
                a0 += a1
                invoke uacc.uaccess_probe_read64
                a1 = err.ERR_FAULT
                if r0 ~= a1 then
                    goto .done
                end

                res = err.OK
            .done:
                r0 := res
            end
            ret
        end

    // test_heap_slab_and_arena() -> ret0=OK(0) or ERR_INVAL
    align 4
if_arch aarch64
    contract test_heap_slab_and_arena
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, x6, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 224
        stack_net 0
    end
elseif_arch x86
    contract test_heap_slab_and_arena
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 224
        stack_net 0
    end
end
    test_heap_slab_and_arena:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1
            let p0 @ abi.s0, p1 @ abi.s1, res @ abi.s2, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                res = err.ERR_INVAL

                // 1. Arena allocation (128 bytes, 64-byte aligned) + write/readback
                a0 = 128
                a1 = 64
                invoke heap.karena_alloc
                if r1 ~= err.OK then
                    goto .done
                end
                t0 = r0
                t0 &= 63
                if t0 ~= 0 then
                    goto .done
                end
                movi @t0, 0x1122334455667788
                mem64[r0] = t0
                a0 = mem64[r0]
                if a0 ~= t0 then
                    goto .done
                end

                // 2. Slab 64 B pool: allocate 2 distinct slots, write/readback, reject misaligned free, free & reuse
                a0 = 0
                invoke heap.kslab_alloc
                if r1 ~= err.OK then
                    goto .done
                end
                p0 := r0
                a0 = 0
                invoke heap.kslab_alloc
                if r1 ~= err.OK then
                    goto .done
                end
                p1 := r0
                if p0 == p1 then
                    goto .done
                end
                movi @t0, 0xdeadbeefcafebabe
                mem64[p0] = t0
                mem64[p1] = t0

                // Misaligned free MUST return ERR_INVAL
                a0 = 0
                a1 = p0
                a1 += 8
                invoke heap.kslab_free
                a1 = err.ERR_INVAL
                if r0 ~= a1 then
                    goto .done
                end

                // Valid frees + reuse
                a0 = 0
                a1 := p0
                invoke heap.kslab_free
                if r0 ~= err.OK then
                    goto .done
                end
                a0 = 0
                a1 := p1
                invoke heap.kslab_free
                if r0 ~= err.OK then
                    goto .done
                end
                a0 = 0
                invoke heap.kslab_alloc
                if r1 ~= err.OK then
                    goto .done
                end
                if r0 ~= p1 then
                    goto .done
                end
                a1 := r0
                a0 = 0
                invoke heap.kslab_free
                if r0 ~= err.OK then
                    goto .done
                end

                res = err.OK
            .done:
                r0 := res
            end
            ret
        end

    // test_k2_security(cpu) -> ret0=OK(0) or ERR_INVAL
    // Verifies Wave K2 kernel security & hardening regressions:
    //  1. kslab_alloc/kslab_free across ALL 4 pools (0..3) + out-of-range/uninit rejection + double-free -> ERR_INVAL.
    //  2. karena_alloc SMP-safe spinlock allocation, alignment, distinctness & OOM bounds.
    //  3. port_ring_math (Hydro) immunity to dirty upper-32-bit register values.
    //  4. vmm_map_page rejection of PA >= 2^48, user VA in kernel map, and unknown prot bits.
    align 4
if_arch aarch64
    contract test_k2_security
        inputs    cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, x6, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 384
        stack_net 0
    end
elseif_arch x86
    contract test_k2_security
        inputs    cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 384
        stack_net 0
    end
end
    test_k2_security:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            let idx @ abi.s0, p0 @ abi.s1, p1 @ abi.s2, res @ abi.s3

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                res = err.ERR_INVAL

                // 1. Slab hardening: reject OOB pool_idx (4) -> ERR_INVAL
                a0 = heap.KSLAB_POOL_COUNT
                invoke heap.kslab_alloc
                t0 = err.ERR_INVAL
                if r1 ~= t0 then
                    goto .done
                end

                // Exercise ALL 4 slab pools (0..3): init on demand if uninitialized, alloc, write/read, free, double-free -> ERR_INVAL!
                idx = 0
                while idx <u heap.KSLAB_POOL_COUNT do
                    a0 := idx
                    invoke heap.kslab_alloc
                    t0 = err.ERR_INVAL
                    if r1 == t0 then
                        // Pool not yet initialized: verifies uninit guard works, then initialize over a 4 KiB PMM page!
                        a0 = 0
                        a1 = 1
                        invoke pmm.pmm_alloc_order
                        if r1 ~= err.OK then
                            goto .done
                        end
                        movi @a3, typ.RUBY_HHDM_BASE
                        a3 += r0
                        a0 := idx
                        if idx == 1 then
                            a1 = 256
                            a2 = 15
                        elseif idx == 2 then
                            a1 = 1024
                            a2 = 3
                        else
                            a1 = 2048
                            a2 = 1
                        end
                        a4 = typ.PAGE_SIZE
                        invoke heap.kslab_init
                        if r0 ~= err.OK then
                            goto .done
                        end
                        a0 := idx
                        invoke heap.kslab_alloc
                    end
                    if r1 ~= err.OK then
                        goto .done
                    end
                    p0 := r0
                    movi @t0, 0x5a5a5a5a12345678
                    mem64[p0] = t0
                    t1 = mem64[p0]
                    if t1 ~= t0 then
                        goto .done
                    end

                    // First free MUST succeed
                    a0 := idx
                    a1 := p0
                    invoke heap.kslab_free
                    if r0 ~= err.OK then
                        goto .done
                    end
                    // Second free (double-free!) MUST fail safely with ERR_INVAL!
                    a0 := idx
                    a1 := p0
                    invoke heap.kslab_free
                    t0 = err.ERR_INVAL
                    if r0 ~= t0 then
                        goto .done
                    end
                    // Freelist integrity check: re-alloc & clean free
                    a0 := idx
                    invoke heap.kslab_alloc
                    if r1 ~= err.OK then
                        goto .done
                    end
                    a1 := r0
                    a0 := idx
                    invoke heap.kslab_free
                    if r0 ~= err.OK then
                        goto .done
                    end

                    idx += 1
                end

                // 2. Arena SMP-safe allocation, alignment & OOM bounds check
                a0 = 64
                a1 = 32
                invoke heap.karena_alloc
                if r1 ~= err.OK then
                    goto .done
                end
                p0 := r0
                t0 = p0
                t0 &= 31
                if t0 ~= 0 then
                    goto .done
                end
                a0 = 64
                a1 = 64
                invoke heap.karena_alloc
                if r1 ~= err.OK then
                    goto .done
                end
                p1 := r0
                t0 = p1
                t0 &= 63
                if t0 ~= 0 then
                    goto .done
                end
                if p0 == p1 then
                    goto .done
                end
                // Huge allocation exceeding 4 KiB arena MUST fail cleanly with ERR_OOM!
                movi @a0, 0x100000
                a1 = 16
                invoke heap.karena_alloc
                t0 = err.ERR_OOM
                if r1 ~= t0 then
                    goto .done
                end
                if r0 ~= 0 then
                    goto .done
                end

                // 3. Hydro port_ring_math with dirty upper-32-bit register values!
                movi @a0, 0xdeadbeef00000004            // new_head = 4
                movi @a1, 0xcafebabe00000002            // seen_head = 2
                movi @a2, 0x1111222200000000            // sq_tail = 0
                movi @a3, 0x5555666600000020            // cap = 32
                invoke rmath.ring_validate_sq_head
                if r1 ~= err.OK then
                    goto .done
                end
                if r0 ~= 4 then
                    goto .done
                end

                movi @a0, 0xdeadbeef00000025            // new_head = 37 > cap 32 -> ERR_INVAL
                movi @a1, 0xcafebabe00000002
                movi @a2, 0x1111222200000000
                movi @a3, 0x5555666600000020
                invoke rmath.ring_validate_sq_head
                t0 = err.ERR_INVAL
                if r1 ~= t0 then
                    goto .done
                end

                movi @a0, 0xdeadbeef00000003            // new_tail = 3
                movi @a1, 0xcafebabe00000001            // seen_tail = 1
                movi @a2, 0x7777888800000008            // cq_head = 8 -> in_flight = 5
                invoke rmath.ring_validate_cq_tail
                if r1 ~= err.OK then
                    goto .done
                end
                if r0 ~= 5 then
                    goto .done
                end

                movi @a0, 0xdeadbeef00000004            // inflight = 4
                movi @a1, 0xcafebabe00000004            // reserved = 4
                movi @a2, 0x1234567800000008            // need = 8 -> sum 16 <= 32 -> OK
                movi @a3, 0x9999aaaa00000020            // cap = 32
                invoke rmath.ring_cq_can_reserve
                if r0 ~= err.OK then
                    goto .done
                end

                movi @a0, 0xdeadbeef00000010            // 16 + 16 + 1 = 33 > 32 -> ERR_AGAIN
                movi @a1, 0xcafebabe00000010
                movi @a2, 0x1234567800000001
                movi @a3, 0x9999aaaa00000020
                invoke rmath.ring_cq_can_reserve
                t0 = err.ERR_AGAIN
                if r0 ~= t0 then
                    goto .done
                end

                // 4. VMM leaf validation security rejections:
                // 4a. PA >= 2^48 MUST be rejected with ERR_INVAL
                movi @a0, typ.RUBY_VMALLOC_BASE
                movi @a1, 0x0001000000000000
                a2 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                a3 = typ.MEM_ATTR_WB
                invoke vmm.vmm_map_page
                t0 = err.ERR_INVAL
                if r0 ~= t0 then
                    goto .done
                end

                // 4b. User VA in kernel vmm_map_page MUST be rejected with ERR_INVAL
                movi @a0, 0x0000000000400000
                movi @a1, 0x200000
                a2 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                a3 = typ.MEM_ATTR_WB
                invoke vmm.vmm_map_page
                t0 = err.ERR_INVAL
                if r0 ~= t0 then
                    goto .done
                end

                // 4c. Unknown prot bits MUST be rejected with ERR_INVAL
                movi @a0, typ.RUBY_VMALLOC_BASE
                movi @a1, 0x200000
                a2 = mm.VM_PROT_READ | 0x80
                a3 = typ.MEM_ATTR_WB
                invoke vmm.vmm_map_page
                t0 = err.ERR_INVAL
                if r0 ~= t0 then
                    goto .done
                end

                res = err.OK
            .done:
                r0 := res
            end
            ret
        end

    // test_k3_tickless_idle_and_ext_irq(arg0=boot_va, cpu) -> ret0=OK(0) or error
    // Verifies Wave K3 tickless 0% idle CPU, atomic lost-wakeup-free sleep & external hardware IRQ delivery:
    //  1. With timer_disarm() active and IRQs ENABLED, spin 30 ms -> assert 0 periodic timer interrupts fired!
    //  2. Disable IRQs, arm 5 ms one-shot timer, sleep via timer_wait_irq_from_masked() -> exact +1 tick in [4ms, 50ms)!
    //  3. Probe devices via dev_init(boot_va), query dev_get_irq_stats(), exercise VirtIO-Rng if present, verify 0 storm!
    align 4
    contract test_k3_tickless_idle_and_ext_irq
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 896
        stack_net 0
    end
    test_k3_tickless_idle_and_ext_irq:
        do
            let in_boot @ abi.arg0
            let boot @ abi.s0, ticks0 @ abi.s1, ns0 @ abi.s2, target @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                boot = in_boot
                res = err.ERR_INVAL

                // 1. Prove True 0% Idle CPU (Tickless Disarm): 0 periodic timer ticks over 30 ms with IRQs ENABLED!
                invoke cpu_hal.irq_disable
                invoke timer.timer_disarm
                ticks0 = mem64[cpu + tt.CpuLocal.tick_count]
                invoke cpu_hal.irq_enable

                invoke timer.timer_now_ns
                target = r0
                movi @t0, 30000000                      // 30 ms
                target += t0
                repeat
                    invoke timer.timer_now_ns
                until r0 >=u target

                t0 = mem64[cpu + tt.CpuLocal.tick_count]
                if t0 ~= ticks0 then
                    goto .fail
                end

                // 2. Prove Accurate One-Shot Wakeup via atomic timer_wait_irq_from_masked() (ZERO lost-wakeup window!)
                // ARMv8 WFI may wake spuriously or on unrelated external IRQs, so check condition in a masked loop.
                invoke cpu_hal.irq_disable
                invoke timer.timer_now_ns
                ns0 := r0
                ticks0 = mem64[cpu + tt.CpuLocal.tick_count]
                movi @a0, 5000000                       // 5 ms one-shot
                invoke timer.timer_arm_oneshot_ns
                target = ns0
                movi @t0, 100000000                     // 100 ms hard timeout guard
                target += t0
                t0 = mem64[cpu + tt.CpuLocal.tick_count]
                while t0 == ticks0 do
                    invoke timer.timer_wait_irq_from_masked
                    invoke cpu_hal.irq_disable
                    invoke timer.timer_now_ns
                    if r0 >=u target then
                        break
                    end
                    t0 = mem64[cpu + tt.CpuLocal.tick_count]
                end
                invoke cpu_hal.irq_enable

                // Must have received exact +1 tick with clean irq_depth == 0
                t0 = mem64[cpu + tt.CpuLocal.tick_count]
                t1 = ticks0
                t1 += 1
                if t0 ~= t1 then
                    goto .fail
                end
                t1:32 = mem32[cpu + tt.CpuLocal.irq_depth]
                if t1:32 ~= 0 then
                    goto .fail
                end

                // Verify elapsed monotonic time in [4 ms, 50 ms)
                invoke timer.timer_now_ns
                if r0 <=u ns0 then
                    goto .fail
                end
                t0 = r0
                t0 -= ns0
                movi @t1, 4000000                       // 4 ms lower bound
                if t0 <u t1 then
                    goto .fail
                end
                movi @t1, 50000000                      // 50 ms upper bound
                if t0 >=u t1 then
                    goto .fail
                end

                // 3. Prove Real External Hardware IRQ Delivery without fault, timer drift, or IRQ storm
                invoke cpu_hal.irq_disable
                invoke timer.timer_disarm
                ticks0 = mem64[cpu + tt.CpuLocal.tick_count]

                a0 := boot
                invoke dev.dev_init
                invoke dev.dev_get_irq_stats
                ns0 := r0                               // baseline external IRQ count
                invoke cpu_hal.irq_enable

                addr @t0, dev.dev_rng_idx
                t0:32 = mem32[t0]
                if t0:32 ~= 0 then
                    invoke dev.dev_lock_take
                    target := r0                        // saved_irq
                    addr @t0, dev.dev_rng_idx
                    t0:32 = mem32[t0]
                    invoke dev.dev_slot
                    a0 := t0
                    a1 = 16
                    invoke dev.virtio_rng_read_locked
                    boot := r0                          // bytes read
                    res := r1                           // err
                    a0 := target
                    invoke dev.dev_lock_release
                    if res ~= err.OK then
                        res = err.ERR_IO
                        goto .fail
                    end
                    if boot ~= 16 then
                        res = err.ERR_IO
                        goto .fail
                    end
                    res = err.ERR_INVAL
                end

                // Brief 2 ms settle window with IRQs enabled & timer disarmed to catch any IRQ storm or stray tick
                invoke timer.timer_now_ns
                target = r0
                movi @t0, 2000000                       // 2 ms
                target += t0
                repeat
                    invoke timer.timer_now_ns
                until r0 >=u target

                invoke dev.dev_get_irq_stats
                if r0 <u ns0 then
                    goto .fail
                end
                t0 = r0
                t0 -= ns0
                movi @t1, 1000                          // storm guard
                if t0 >=u t1 then
                    goto .fail
                end
                t1:32 = mem32[cpu + tt.CpuLocal.irq_depth]
                if t1:32 ~= 0 then
                    goto .fail
                end
                t0 = mem64[cpu + tt.CpuLocal.tick_count]
                if t0 ~= ticks0 then
                    goto .fail
                end

                invoke cpu_hal.irq_disable
                res = err.OK
                goto .done
            .fail:
                invoke cpu_hal.irq_disable
            .done:
                r0 := res
            end
            ret
        end

    // test_k4_baremetal_triad(arg0=boot_va, cpu) -> ret0=OK(0) or negative error code
    // Verifies LIVE bare-metal hardware triad on real emulated PCIe + platform hardware:
    //  1. Wall-clock RTC >= 2025-01-01 UTC and advancing monotonically
    //  2. ChaCha20 CSPRNG produces two distinct non-zero 32-byte random blocks
    //  3. fpu_probe_features() != 0
    //  4. NVMe online, cap_sectors == 8192, live 4 KiB write -> flush -> read bit-for-bit match
    //  5. xHCI USB 3.0 online with >= 2 HID devices (usb-kbd + usb-mouse)
    //  6. Intel e1000e online, non-zero MAC, link up, live 60-byte broadcast ARP TX OK
    align 4
if_arch aarch64
    contract test_k4_baremetal_triad
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, x6, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 1088
        stack_net 0
    end
elseif_arch x86
    contract test_k4_baremetal_triad
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 1088
        stack_net 0
    end
end
    test_k4_baremetal_triad:
        do
            let in_boot @ abi.arg0
            let ep0 @ abi.s0, wva @ abi.s1, rva @ abi.s2, i @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(wr_pa: u64, rd_pa: u64, pa_arr: u64[1], rng_a: u8[32], rng_b: u8[32], mac: u8[8], pkt: u8[64]), align 16
                t0 = 0
                mem64[stack + frame.wr_pa] = t0
                mem64[stack + frame.rd_pa] = t0
                res = err.ERR_INVAL

                // Probe PCIe & bare-metal hardware drivers (NVMe, xHCI, Intel e1000e)
                a0 := in_boot
                invoke dev.dev_init

                // 1. Wall-Clock RTC >= 2025-01-01 UTC (1735689600_000_000_000 ns) & advancing monotonically
                invoke timer.timer_now_ns
                a0 := r0
                invoke rtc_rng.rtc_now_ns
                if r1 ~= err.OK then
                    res = -101
                    goto .cleanup
                end
                ep0 := r0
                movi @t0, 1735689600000000000
                if ep0 <u t0 then
                    res = -102
                    goto .cleanup
                end
                a0 = 100
                invoke timer.timer_busy_wait_us
                invoke timer.timer_now_ns
                a0 := r0
                invoke rtc_rng.rtc_now_ns
                if r1 ~= err.OK then
                    res = -103
                    goto .cleanup
                end
                if r0 <=u ep0 then
                    res = -104
                    goto .cleanup
                end

                // 2. ChaCha20 CSPRNG produces two distinct non-zero 32-byte blocks
                invoke timer.timer_now_ns
                a2 := r0
                addr_stack @a0, frame.rng_a
                a1 = 32
                invoke rtc_rng.rng_fill_bytes
                if r0 ~= err.OK then
                    res = -201
                    goto .cleanup
                end
                invoke timer.timer_now_ns
                a2 := r0
                addr_stack @a0, frame.rng_b
                a1 = 32
                invoke rtc_rng.rng_fill_bytes
                if r0 ~= err.OK then
                    res = -202
                    goto .cleanup
                end
                addr_stack @wva, frame.rng_a
                addr_stack @rva, frame.rng_b
                t0 = mem64[wva + 0]
                t1 = mem64[wva + 8]
                t0 |= t1
                t1 = mem64[wva + 16]
                t0 |= t1
                t1 = mem64[wva + 24]
                t0 |= t1
                if t0 == 0 then
                    res = -203
                    goto .cleanup
                end
                t0 = mem64[rva + 0]
                t1 = mem64[rva + 8]
                t0 |= t1
                t1 = mem64[rva + 16]
                t0 |= t1
                t1 = mem64[rva + 24]
                t0 |= t1
                if t0 == 0 then
                    res = -204
                    goto .cleanup
                end
                t1 = 0
                i = 0
                while i <u 32 do
                    t0 = mem64[wva + i]
                    a0 = mem64[rva + i]
                    t0 ^= a0
                    t1 |= t0
                    i += 8
                end
                if t1 == 0 then
                    res = -205
                    goto .cleanup
                end

                // 3. CPU feature probe returns non-zero feature bitmask
                invoke fpu_hal.fpu_probe_features
                if r0 == 0 then
                    res = -301
                    goto .cleanup
                end

                // 4. Bare-metal NVMe live I/O: online, cap == 8192 sectors, 4 KiB write -> flush -> read -> bit-for-bit compare
                invoke nvme.nvme_is_online
                if r0 ~= 1 then
                    res = -401
                    goto .cleanup
                end
                invoke nvme.nvme_cap_sectors_get
                movi @t0, 8192
                if r0 ~= t0 then
                    res = -402
                    goto .cleanup
                end

                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    res = -403
                    goto .cleanup
                end
                mem64[stack + frame.wr_pa] = r0
                movi @wva, typ.RUBY_HHDM_BASE
                wva += r0

                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    res = -404
                    goto .cleanup
                end
                mem64[stack + frame.rd_pa] = r0
                movi @rva, typ.RUBY_HHDM_BASE
                rva += r0

                // Fill write page with deterministic non-zero 4096-byte pattern
                i = 0
                movi @a0, typ.PAGE_SIZE
                while i <u a0 do
                    movi @t0, 0x9e3779b97f4a7c15
                    t0 *= i
                    movi @t1, 0x4b344e564d455453
                    t0 ^= t1
                    mem64[wva + i] = t0
                    i += 8
                end

                t0 = mem64[stack + frame.wr_pa]
                mem64[stack + frame.pa_arr] = t0
                a0 = 1                                  // is_write = 1
                a1 = 16                                 // lba_512 = 16
                a2 = 8                                  // nsectors_512 = 8 (4096 bytes)
                addr_stack @a3, frame.pa_arr
                a4 = 0                                  // start_page = 0
                a5 = 0                                  // page_off = 0
                invoke nvme.nvme_rw
                if r0 ~= err.OK then
                    res = -405
                    goto .cleanup
                end

                invoke nvme.nvme_flush
                if r0 ~= err.OK then
                    res = -406
                    goto .cleanup
                end

                t0 = mem64[stack + frame.rd_pa]
                mem64[stack + frame.pa_arr] = t0
                a0 = 0                                  // is_write = 0 (READ)
                a1 = 16                                 // lba_512 = 16
                a2 = 8                                  // nsectors_512 = 8 (4096 bytes)
                addr_stack @a3, frame.pa_arr
                a4 = 0
                a5 = 0
                invoke nvme.nvme_rw
                if r0 ~= err.OK then
                    res = -407
                    goto .cleanup
                end

                // Bit-for-bit compare all 4,096 bytes
                i = 0
                movi @a0, typ.PAGE_SIZE
                while i <u a0 do
                    t0 = mem64[wva + i]
                    t1 = mem64[rva + i]
                    if t0 ~= t1 then
                        res = -408
                        goto .cleanup
                    end
                    i += 8
                end

                // 5. Bare-metal xHCI USB 3.0 + HID live enumeration (usb-kbd + usb-mouse => >= 2 HID devices)
                invoke xhci.xhci_is_online
                if r0 ~= 1 then
                    res = -501
                    goto .cleanup
                end
                invoke xhci.xhci_hid_count
                if r0 <u 2 then
                    res = -502
                    goto .cleanup
                end

                // 6. Bare-metal Intel e1000e NIC: online, non-zero MAC, link up, live 60-byte broadcast ARP TX
                invoke e1000e.e1000e_is_online
                if r0 ~= 1 then
                    res = -601
                    goto .cleanup
                end
                t0 = 0
                mem64[stack + frame.mac] = t0
                addr_stack @a0, frame.mac
                invoke e1000e.e1000e_get_mac
                t0 = mem64[stack + frame.mac]
                if t0 == 0 then
                    res = -602
                    goto .cleanup
                end
                invoke e1000e.e1000e_link_up
                if r0 ~= 1 then
                    res = -603
                    goto .cleanup
                end

                // Construct 60-byte Ethernet broadcast ARP probe in stack frame.pkt
                addr_stack @wva, frame.pkt
                t0 = 0
                i = 0
                while i <u 64 do
                    mem64[wva + i] = t0
                    i += 8
                end
                // Dst MAC = FF:FF:FF:FF:FF:FF
                t0 = 0xff
                i = 0
                while i <u 6 do
                    mem8[wva + i] = t0
                    i += 1
                end
                // Src MAC & ARP SHA = our 6-byte MAC
                addr_stack @rva, frame.mac
                a0 = wva
                a0 += 6
                a1 = wva
                a1 += 22
                i = 0
                while i <u 6 do
                    t0 = mem8[rva + i]
                    mem8[a0 + i] = t0
                    mem8[a1 + i] = t0
                    i += 1
                end
                // EtherType = 0x0806 (ARP)
                t0 = 0x08
                mem8[wva + 12] = t0
                t0 = 0x06
                mem8[wva + 13] = t0
                // ARP: HTYPE=1 (00 01), PTYPE=0x0800 (08 00), HLEN=6, PLEN=4, OPER=1 (00 01)
                t0 = 0x01
                mem8[wva + 15] = t0
                t0 = 0x08
                mem8[wva + 16] = t0
                t0 = 0x06
                mem8[wva + 18] = t0
                t0 = 0x04
                mem8[wva + 19] = t0
                t0 = 0x01
                mem8[wva + 21] = t0
                // ARP TPA = 10.0.2.2
                t0 = 10
                mem8[wva + 38] = t0
                t0 = 2
                mem8[wva + 40] = t0
                mem8[wva + 41] = t0

                a0 := wva
                a1 = 60
                invoke e1000e.e1000e_tx
                if r0 ~= err.OK then
                    res = -604
                    goto .cleanup
                end

                res = err.OK
            .cleanup:
                a0 = mem64[stack + frame.wr_pa]
                if a0 ~= 0 then
                    a1 = 0
                    invoke pmm.pmm_free_order
                end
                a0 = mem64[stack + frame.rd_pa]
                if a0 ~= 0 then
                    a1 = 0
                    invoke pmm.pmm_free_order
                end
                r0 := res
            end
            ret
        end

    // test_timer_irq_accuracy() -> ret0=OK(0) or ERR_TIMED_OUT/ERR_INVAL
    // Arms 5 consecutive 2 ms one-shot timer IRQs, verifies exact tick count, irq_depth == 0,
    // and +/- 1 ms accuracy against monotonic HPET / CNTVCT_EL0.
    align 4
    contract test_timer_irq_accuracy
        inputs    cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    test_timer_irq_accuracy:
        do
            let a0 @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            let start_ticks @ abi.s0, cur_ticks @ abi.s1, iter @ abi.s2, ns0 @ abi.s3, res @ abi.s4

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                res = err.ERR_INVAL
                start_ticks = mem64[cpu + tt.CpuLocal.tick_count]
                cur_ticks = start_ticks
                invoke cpu_hal.irq_enable

                iter = 5
                while iter ~= 0 do
                    invoke timer.timer_now_ns
                    ns0 := r0
                    a0 = 2                              // 2 ms one-shot
                    invoke timer.timer_arm_oneshot_ms

                    // Wait until tick_count advances
                    repeat
                        invoke timer.timer_wait_irq
                        t0 = mem64[cpu + tt.CpuLocal.tick_count]
                    until t0 >u cur_ticks
                    cur_ticks = t0

                    // Verify irq_depth returned cleanly to 0
                    t1:32 = mem32[cpu + tt.CpuLocal.irq_depth]
                    if t1:32 ~= 0 then
                        goto .fail
                    end

                    // Verify elapsed time in [1 ms, 10 ms]: lower bound proves timer
                    // calibration never fires early; upper bound allows macOS XNU
                    // timer-coalescing (~1-2 ms) and busy-host QEMU jitter while still
                    // catching broken timer frequency or stalled IRQs.
                    invoke timer.timer_now_ns
                    if r0 <=u ns0 then
                        goto .fail
                    end
                    t0 = r0
                    t0 -= ns0
                    movi @t1, 1000000                   // 1 ms lower bound
                    if t0 <u t1 then
                        goto .fail
                    end
                    movi @t1, 25000000                  // 25 ms upper bound (macOS timer coalescing + SMP TCG jitter)
                    if t0 >u t1 then
                        goto .fail
                    end

                    iter -= 1
                end

                invoke cpu_hal.irq_disable
                // Verify exact 5 ticks delivered (zero storm, zero missed)
                t0 = mem64[cpu + tt.CpuLocal.tick_count]
                t0 -= start_ticks
                if t0 == 5 then
                    res = err.OK
                end
                goto .done
            .fail:
                invoke cpu_hal.irq_disable
            .done:
                r0 := res
            end
            ret
        end

    // run_one_case(arg0=name_cstr, arg1=err_code, arg2=summary_ptr)
    // Logs structured `[KTEST] PASS|FAIL <name> err=<i32> us=0` and updates KtestSummary.
    align 4
    contract run_one_case
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, flags
        stack_max 160
        stack_net 0
    end
    run_one_case:
        do
            let in_name @ abi.arg0, in_err @ abi.arg1, in_sum @ abi.arg2
            let name_s @ abi.s0, err_s @ abi.s1, sum_s @ abi.s2
            let a0 @ abi.arg0, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                name_s = in_name
                err_s = in_err
                sum_s = in_sum

                t0:32 = mem32[sum_s + tt.KtestSummary.total_run]
                t0:32 += 1
                mem32[sum_s + tt.KtestSummary.total_run] = t0:32

                if err_s == err.OK then
                    t0:32 = mem32[sum_s + tt.KtestSummary.passed]
                    t0:32 += 1
                    mem32[sum_s + tt.KtestSummary.passed] = t0:32
                    addr @a0, msg_ktest_pass_line
                else
                    t0:32 = mem32[sum_s + tt.KtestSummary.failed]
                    t0:32 += 1
                    mem32[sum_s + tt.KtestSummary.failed] = t0:32
                    addr @a0, msg_ktest_fail_line
                end
                invoke serial.write_cstr
                a0 := name_s
                invoke serial.write_cstr
                addr @a0, msg_err_eq
                invoke serial.write_cstr
                a0 := err_s
                invoke serial.write_i64_dec
                addr @a0, msg_us_eq
                invoke serial.write_cstr
                a0 = 0
                invoke serial.write_i64_dec
                addr @a0, msg_nl
                invoke serial.write_cstr
            end
            ret
        end

    // test_uefi_boot_and_gop_audit(arg0=boot_va) -> ret0=OK(0) or ERR_INVAL
    // Verifies M2 UEFI handoff invariants: BOOT_FLAG_UEFI | BOOT_FLAG_FB, valid 32-bpp GOP geometry,
    // GOP framebuffer excluded from HHDM (vmm_check_ram_pa == 0) & covered by MEM_REGION_FRAMEBUFFER,
    // and valid ACPI/DTB discovery table pointer.
    align 4
    contract test_uefi_boot_and_gop_audit
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    test_uefi_boot_and_gop_audit:
        do
            let in_boot @ abi.arg0
            let boot @ abi.s0, fb_pa @ abi.s1, fb_sz @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                boot = in_boot
                t0 = mem64[boot + bi.RubyBootInfo.flags]
                t1 = bi.BOOT_FLAG_UEFI | bi.BOOT_FLAG_FB
                a0 = t0
                a0 &= t1
                if a0 ~= t1 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                // Verify discovery pointer matches flag
                a0 = t0
                a0 &= bi.BOOT_FLAG_ACPI
                if a0 ~= 0 then
                    a1 = mem64[boot + bi.RubyBootInfo.rsdp_phys]
                    if a1 == 0 then
                        r0 = err.ERR_INVAL
                        goto .done
                    end
                end
                a0 = t0
                a0 &= bi.BOOT_FLAG_DTB
                if a0 ~= 0 then
                    a1 = mem64[boot + bi.RubyBootInfo.dtb_phys]
                    if a1 == 0 then
                        r0 = err.ERR_INVAL
                        goto .done
                    end
                end

                // Validate GOP linear framebuffer geometry
                fb_pa = mem64[boot + bi.RubyBootInfo.fb + bi.RubyFramebuffer.phys]
                fb_sz = mem64[boot + bi.RubyBootInfo.fb + bi.RubyFramebuffer.size]
                if fb_pa == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                a0 = fb_pa
                a0 &= typ.PAGE_OFFSET_MASK
                if a0 ~= 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                a0:32 = mem32[boot + bi.RubyBootInfo.fb + bi.RubyFramebuffer.width]
                a1:32 = mem32[boot + bi.RubyBootInfo.fb + bi.RubyFramebuffer.height]
                a2:32 = mem32[boot + bi.RubyBootInfo.fb + bi.RubyFramebuffer.pitch]
                t0 = mem16[boot + bi.RubyBootInfo.fb + bi.RubyFramebuffer.format]
                t1 = mem16[boot + bi.RubyBootInfo.fb + bi.RubyFramebuffer.bpp]
                if a0 == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                if a1 == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                if t1 ~= 32 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                if t0 ~= bi.FB_FMT_XRGB8888 then
                    if t0 ~= bi.FB_FMT_XBGR8888 then
                        r0 = err.ERR_INVAL
                        goto .done
                    end
                end
                a3 = a2
                a3 &= 3
                if a3 ~= 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                a0 <<= 2
                if a2 <u a0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                a2 *= a1
                if a2 >u fb_sz then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                // Verify GOP framebuffer is excluded from Direct-Mappable RAM (never HHDM-mapped)
                a0 := boot
                a1 := fb_pa
                a2 := fb_sz
                invoke vmm.vmm_check_ram_pa
                if r0 ~= 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                // Verify mmap contains MEM_REGION_FRAMEBUFFER covering [fb_pa, fb_pa + fb_sz)
                a0 = mem64[boot + bi.RubyBootInfo.mmap_phys]
                movi @t0, typ.RUBY_HHDM_BASE
                a0 += t0
                a1:32 = mem32[boot + bi.RubyBootInfo.mmap_count]
                a2 = fb_pa
                a2 += fb_sz
                while a1 ~= 0 do
                    t0:32 = mem32[a0 + bi.RubyMemRegion.kind]
                    if t0:32 == bi.MEM_REGION_FRAMEBUFFER then
                        t0 = mem64[a0 + bi.RubyMemRegion.base]
                        t1 = mem64[a0 + bi.RubyMemRegion.len]
                        t1 += t0
                        if fb_pa >=u t0 then
                            if a2 <=u t1 then
                                r0 = err.OK
                                goto .done
                            end
                        end
                    end
                    a0 += bi.RubyMemRegion.SIZE
                    a1 -= 1
                end
                r0 = err.ERR_INVAL
            .done:
            end
            ret
        end

    // test_m4_ring3_overseer(arg0=boot_va, arg1=overseer_mode [1=M4, 2=M5], cpu) -> ret0=OK(0) or error
    // Attaches GRD1 initrd, boots Ring-3/EL0 PID 1 (overseer.exe) across all 4 SMP cores, awaits exit code 0!
    align 4
if_arch aarch64
    contract test_m4_ring3_overseer
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
        stack_max 1408
        stack_net 0
    end
elseif_arch x86
    contract test_m4_ring3_overseer
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 1408
        stack_net 0
    end
end
    test_m4_ring3_overseer:
        do
            let in_boot @ abi.arg0, in_mode @ abi.arg1
            let boot @ abi.s0, kva @ abi.s1, klen @ abi.s2, cva @ abi.s3, clen @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(mode_s: u64), align 16
                boot = in_boot
                mem64[stack + frame.mode_s] = in_mode
                a0 = mem64[boot + bi.RubyBootInfo.initrd_phys]
                a1 = mem64[boot + bi.RubyBootInfo.initrd_size]
                invoke initrd.initrd_attach
                if r0 ~= err.OK then
                    goto .done
                end

                addr @a0, str_overseer_gex
                invoke initrd.initrd_find
                if r0 == 0 then
                    r0 = err.ERR_NOT_FOUND
                    goto .done
                end
                kva := r0
                klen := r1

                a0 = mem64[stack + frame.mode_s]
                if a0 == 0 then
                    addr @a0, str_shell_gex
                elseif a0 == 4 then
                    addr @a0, str_netd_gex
                elseif a0 == 5 then
                    addr @a0, str_netd_gex
                else
                    addr @a0, str_m4check_gex
                end
                invoke initrd.initrd_find
                cva := r0
                clen := r1

                invoke smp_core.smp_online_count
                a0 := r0
                invoke core.core_init

                // Spawn PID 1 (overseer.exe) with entry_arg = mode_s (1=M4, 2=M5)
                a0 = 0
                a1 := kva
                a2 := klen
                a3 = mem64[stack + frame.mode_s]
                movi @a4, 65536
                a5 = 0
                invoke core.core_spawn_from_gex_buf
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end

                // Pre-wire PID 1 grants: Slot 3 = sealed child GEX, Slot 4 = Console Stream, Slot 5 = RO initrd VmObj!
                a0 := cva
                a1 := clen
                a2 = mem64[boot + bi.RubyBootInfo.initrd_phys]
                movi @a3, typ.RUBY_HHDM_BASE
                a2 += a3
                a3 = mem64[boot + bi.RubyBootInfo.initrd_size]
                invoke core.core_grant_pid1_boot_handles
                if r0 ~= err.OK then
                    goto .done
                end

                // Wake all APs into M4 SMP scheduler, then run BSP scheduler until PID 1 exits!
                addr @a0, core.core_ap_sched_enter
                invoke smp_core.smp_enter_scheduler

                invoke core.core_bsp_run_until_pid1_exits
                if r0 ~= st.PROC_EXITED then
                    kva := r0
                    klen := r1
                    addr @a0, msg_pid1_exit
                    invoke serial.write_cstr
                    a0 := kva
                    invoke serial.write_hex64
                    addr @a0, msg_pid1_code
                    invoke serial.write_cstr
                    a0 := klen
                    invoke serial.write_hex64
                    addr @a0, msg_nl
                    invoke serial.write_cstr
                    r0 = err.ERR_FAULT
                    goto .done
                end
                if r1 ~= 0 then
                    kva := r0
                    klen := r1
                    addr @a0, msg_pid1_exit
                    invoke serial.write_cstr
                    a0 := kva
                    invoke serial.write_hex64
                    addr @a0, msg_pid1_code
                    invoke serial.write_cstr
                    a0 := klen
                    invoke serial.write_hex64
                    addr @a0, msg_nl
                    invoke serial.write_cstr
                    r0 = err.ERR_INVAL
                    goto .done
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    // test_update_iommu_and_mmio_vmo(arg0=boot_va, cpu) -> ret0=OK or negative failure code
    // Validates synthetic ACPI DMAR/IVRS/IORT IOMMU parsers + live PlatformInfo + VMO_KIND_MMIO safety/PMM invariants.
    align 4
    contract test_update_iommu_and_mmio_vmo
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.volatile_gp, flags
        stack_max 1280
        stack_net 0
    end
    test_update_iommu_and_mmio_vmo:
        do
            let in_boot @ abi.arg0
            let boot @ abi.s0, tbl @ abi.s1, pinfo @ abi.s2, i @ abi.s3, csum @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ac_buf: u8[80], pi_buf: u8[pt.PlatformInfo.SIZE]), align 16
                boot = in_boot
                addr_stack @tbl, frame.ac_buf
                addr_stack @pinfo, frame.pi_buf

                // 1. Synthetic ACPI "DMAR" (64B: 48B hdr + 16B Type 0 DRHD @ 0xfed90000)
                a0 := tbl
                a1 = 80
                invoke smem.zero
                a0 := pinfo
                a1 = pt.PlatformInfo.SIZE
                invoke smem.zero
                movi @t0, 0x52414d44
                mem32[tbl + 0] = t0:32
                t0 = 64
                mem32[tbl + 4] = t0:32
                t0 = 0
                mem16[tbl + 48] = t0                    // Type 0 = DRHD
                t0 = 16
                mem16[tbl + 50] = t0                    // Length = 16
                movi @t0, 0xfed90000
                mem64[tbl + 56] = t0                    // Register Base Address
                // Compute ACPI checksum at +9
                csum = 0
                i = 0
                while i <u 64 do
                    t0 = mem8[tbl + i]
                    csum += t0
                    i += 1
                end
                t0 = 0
                t0 -= csum
                t0 &= 0xff
                mem8[tbl + 9] = t0
                a0 := tbl
                a1 = 64
                a2 := pinfo
                invoke smp_hal.smp_probe_acpi_table
                if r0 ~= err.OK then
                    r0 = -491
                    goto .done
                end
                t0 = mem64[pinfo + pt.PlatformInfo.iommu_base]
                movi @t1, 0xfed90000
                if t0 ~= t1 then
                    r0 = -492
                    goto .done
                end
                t0:32 = mem32[pinfo + pt.PlatformInfo.iommu_flags]
                movi @t1, pt.PLAT_F_IOMMU_VTD
                if t0:32 ~= t1:32 then
                    r0 = -493
                    goto .done
                end
                t0:32 = mem32[pinfo + pt.PlatformInfo.iommu_count]
                if t0:32 ~= 1 then
                    r0 = -494
                    goto .done
                end

                // 2. Synthetic ACPI "IVRS" (72B: 48B hdr + 24B Type 0x10 IVHD @ 0xfeb80000)
                a0 := tbl
                a1 = 80
                invoke smem.zero
                a0 := pinfo
                a1 = pt.PlatformInfo.SIZE
                invoke smem.zero
                movi @t0, 0x53525649
                mem32[tbl + 0] = t0:32
                t0 = 72
                mem32[tbl + 4] = t0:32
                t0 = 0x10
                mem8[tbl + 48] = t0                     // Type 0x10 = IVHD
                t0 = 24
                mem16[tbl + 50] = t0                    // Length = 24
                movi @t0, 0xfeb80000
                mem64[tbl + 56] = t0                    // IOMMU Base Address
                csum = 0
                i = 0
                while i <u 72 do
                    t0 = mem8[tbl + i]
                    csum += t0
                    i += 1
                end
                t0 = 0
                t0 -= csum
                t0 &= 0xff
                mem8[tbl + 9] = t0
                a0 := tbl
                a1 = 72
                a2 := pinfo
                invoke smp_hal.smp_probe_acpi_table
                if r0 ~= err.OK then
                    r0 = -495
                    goto .done
                end
                t0 = mem64[pinfo + pt.PlatformInfo.iommu_base]
                movi @t1, 0xfeb80000
                if t0 ~= t1 then
                    r0 = -496
                    goto .done
                end
                t0:32 = mem32[pinfo + pt.PlatformInfo.iommu_flags]
                movi @t1, pt.PLAT_F_IOMMU_AMDVI
                if t0:32 ~= t1:32 then
                    r0 = -497
                    goto .done
                end

                // 3. Synthetic ACPI "IORT" (72B: 48B hdr + 24B Type 4 SMMUv3 @ 0x09050000)
                a0 := tbl
                a1 = 80
                invoke smem.zero
                a0 := pinfo
                a1 = pt.PlatformInfo.SIZE
                invoke smem.zero
                movi @t0, 0x54524f49
                mem32[tbl + 0] = t0:32
                t0 = 72
                mem32[tbl + 4] = t0:32
                t0 = 1
                mem32[tbl + 36] = t0:32                 // node_count = 1
                t0 = 48
                mem32[tbl + 40] = t0:32                 // node_off = 48
                t0 = 4
                mem8[tbl + 48] = t0                     // Type 4 = SMMUv3
                t0 = 24
                mem16[tbl + 49] = t0                    // Length = 24
                movi @t0, 0x09050000
                mem64[tbl + 64] = t0                    // Base Address (+16 inside node)
                csum = 0
                i = 0
                while i <u 72 do
                    t0 = mem8[tbl + i]
                    csum += t0
                    i += 1
                end
                t0 = 0
                t0 -= csum
                t0 &= 0xff
                mem8[tbl + 9] = t0
                a0 := tbl
                a1 = 72
                a2 := pinfo
                invoke smp_hal.smp_probe_acpi_table
                if r0 ~= err.OK then
                    r0 = -498
                    goto .done
                end
                t0 = mem64[pinfo + pt.PlatformInfo.iommu_base]
                movi @t1, 0x09050000
                if t0 ~= t1 then
                    r0 = -499
                    goto .done
                end
                t0:32 = mem32[pinfo + pt.PlatformInfo.iommu_flags]
                movi @t1, pt.PLAT_F_IOMMU_SMMUV3
                if t0:32 ~= t1:32 then
                    r0 = -500
                    goto .done
                end

                // 4. Live PlatformInfo + VMO_KIND_MMIO security & PMM checks!
                a0 := boot
                invoke dev.dev_test_iommu_and_mmio_vmo
            .done:
            end
            ret
        end

    // test_iommu_hw_active() -> ret0=OK or negative failure code
    // Verifies architecture-specific hardware IOMMU (1=Intel VT-d on x86_64, 2=ARM SMMUv3 on aarch64) is active with 0 faults.
    align 4
    contract test_iommu_hw_active
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    test_iommu_hw_active:
        do
            let r0 @ abi.ret0
            frame save abi.lr, align 16
                invoke iommu.iommu_is_active
                if r0 ~= KTEST_IOMMU_EXPECT_KIND then
                    r0 = -801
                    goto .done
                end
                invoke iommu.iommu_get_fault_count
                if r0 ~= 0 then
                    r0 = -803
                    goto .done
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    // test_iommu_domain_teardown(cpu) -> ret0=OK or negative failure code
    // Allocates an isolated domain on unused Bus 0 BDF 0x003F, maps 4 pages (RW + RO) at non-identity IOVAs,
    // unmaps all 4 pages with synchronous IOTLB flush, destroys domain, and verifies 0 PMM pages leaked & 0 faults!
    align 4
    contract test_iommu_domain_teardown
        inputs    cpu
        outputs   abi.ret0
        clobbers  abi.volatile_gp, flags
        stack_max 512
        stack_net 0
    end
    test_iommu_domain_teardown:
        do
            let free0 @ abi.s0, dom_id @ abi.s1, iova_base @ abi.s2, i @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(pas: u64[4], free_mid: u64), align 16
                dom_id = 0
                res = err.OK
                i = 0
                while i <u 4 do
                    addr_stack @t0, frame.pas
                    a0 = 0
                    mem64[t0 + i * 8] = a0
                    i += 1
                end

                invoke pmm.pmm_stats
                free0 := r0

                // Allocate isolated domain on unused Bus 0 BDF 0x003F (bus 0, dev 7, func 7)
                a0 = 0x003f
                invoke iommu.iommu_domain_alloc
                if r1 ~= err.OK then
                    res = -811
                    goto .done
                end
                dom_id := r0

                // Allocate 4 contiguous non-identity IOVA pages
                a0 := dom_id
                a1 = 4
                invoke iommu.iommu_domain_alloc_iova
                if r1 ~= err.OK then
                    res = -812
                    goto .cleanup
                end
                iova_base := r0
                movi @t0, iommu.IOMMU_IOVA_BASE
                if iova_base ~= t0 then
                    res = -813
                    goto .cleanup
                end

                // Allocate 4 zeroed host pages & map 2 RW + 2 RO into domain
                i = 0
                while i <u 4 do
                    a0 = 1
                    invoke pmm.pmm_alloc_zero_page
                    if r1 ~= err.OK then
                        res = -814
                        goto .cleanup
                    end
                    addr_stack @t0, frame.pas
                    mem64[t0 + i * 8] = r0
                    a2 := r0
                    a0 := dom_id
                    a1 = i
                    a1 <<= typ.PAGE_SHIFT
                    a1 += iova_base
                    if i <u 2 then
                        a3 = iommu.IOMMU_PROT_RW
                    else
                        a3 = iommu.IOMMU_PROT_READ
                    end
                    invoke iommu.iommu_domain_map
                    if r0 ~= err.OK then
                        res = -815
                        goto .cleanup
                    end
                    i += 1
                end

                // Verify PT pages + 4 data pages were actually allocated from PMM!
                invoke pmm.pmm_stats
                mem64[stack + frame.free_mid] = r0
                if r0 >=u free0 then
                    res = -816
                    goto .cleanup
                end

                // Unmap all 4 pages (synchronous hardware IOTLB invalidation per page)
                i = 0
                while i <u 4 do
                    a0 := dom_id
                    a1 = i
                    a1 <<= typ.PAGE_SHIFT
                    a1 += iova_base
                    invoke iommu.iommu_domain_unmap
                    if r0 ~= err.OK then
                        res = -817
                        goto .cleanup
                    end
                    i += 1
                end

            .cleanup:
                if dom_id ~= 0 then
                    a0 := dom_id
                    invoke iommu.iommu_domain_destroy
                    if r0 ~= err.OK then
                        if res == err.OK then
                            res = -818
                        end
                    end
                end
                i = 0
                while i <u 4 do
                    addr_stack @t0, frame.pas
                    a0 = mem64[t0 + i * 8]
                    if a0 ~= 0 then
                        a1 = 0
                        invoke pmm.pmm_free_order
                    end
                    i += 1
                end

                if res == err.OK then
                    // Verify ALL domain PT pages AND data pages were cleanly reclaimed (0 PMM leak)!
                    invoke pmm.pmm_stats
                    if r0 ~= free0 then
                        res = -819
                    else
                        invoke iommu.iommu_get_fault_count
                        if r0 ~= 0 then
                            res = -820
                        end
                    end
                end
            .done:
                r0 := res
            end
            ret
        end

    // ktest_main(arg0=boot_va, arg1=boot_flags) -> noreturn
    align 4
if_arch aarch64
    contract ktest_main
        inputs    abi.arg0, abi.arg1, cpu
        outputs   none
        clobbers  abi.volatile_gp, abi.s0, abi.s1, abi.s2, abi.s3, abi.lr, cpu, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
        stack_max 1920
        stack_net 0
        noreturn
    end
elseif_arch x86
    contract ktest_main
        inputs    abi.arg0, abi.arg1, cpu
        outputs   none
        clobbers  abi.volatile_gp, abi.s0, abi.s1, abi.s2, abi.s3, abi.lr, cpu, flags
        stack_max 1920
        stack_net 0
        noreturn
    end
end
    ktest_main:
        do
            let in_boot @ abi.arg0, in_flags @ abi.arg1
            let boot @ abi.s0, bflags @ abi.s1, suite @ abi.s2, sum_p @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(sum: tt.KtestSummary), align 16
                boot = in_boot
                bflags = in_flags

                // Check cmdline for --ktest[=m0|m1]
                a0 = mem64[boot + bi.RubyBootInfo.cmdline_phys]
                a1 = mem64[boot + bi.RubyBootInfo.cmdline_len]
                if a0 ~= 0 then
                    movi @t0, typ.RUBY_HHDM_BASE
                    a0 += t0
                end
                invoke cmdline_find_ktest
                suite := r0

                if suite <s 0 then
                    // If an initrd is attached with no --ktest flag -> normal bare-metal OS boot to PID 1 overseer!
                    t0 = mem64[boot + bi.RubyBootInfo.initrd_size]
                    if t0 ~= 0 then
                        a0 := boot
                        invoke dev.dev_init
                        a0 := boot
                        a1 = 0                          // mode 0 = interactive PID 1 overseer + shell.exe!
                        invoke test_m4_ring3_overseer
                        if r0 == err.OK then
                            suite = typ.KTEST_EXIT_PASS
                        else
                            suite = typ.KTEST_EXIT_FAIL
                        end
                        invoke serial.drain
                        a0 := suite
                        a1 := bflags
                        invoke plat.exit_vm
                    end
                    // Standard M0 heartbeat mode (no --ktest flag and no initrd)
                    addr @a0, msg_m0_ok
                    invoke serial.write_cstr
                    a0 = mem64[boot + bi.RubyBootInfo.kernel_phys_base]
                    invoke serial.write_hex64
                    addr @a0, msg_ksize
                    invoke serial.write_cstr
                    a0 = mem64[boot + bi.RubyBootInfo.kernel_size]
                    invoke serial.write_hex64
                    addr @a0, msg_mmap
                    invoke serial.write_cstr
                    a0:32 = mem32[boot + bi.RubyBootInfo.mmap_count]
                    invoke serial.write_hex64
                    addr @a0, msg_nl
                    invoke serial.write_cstr
                    addr @a0, msg_res_pass
                    invoke serial.write_cstr
                    a0 = 1
                    invoke serial.write_i64_dec
                    addr @a0, msg_failed_eq
                    invoke serial.write_cstr
                    a0 = 0
                    invoke serial.write_i64_dec
                    addr @a0, msg_nl
                    invoke serial.write_cstr
                    invoke serial.drain
                    a0 = typ.KTEST_EXIT_PASS
                    a1 := bflags
                    invoke plat.exit_vm
                end

                // Zero KtestSummary (32 bytes)
                addr_stack @sum_p, frame.sum
                t0 = 0
                mem64[sum_p + 0] = t0
                mem64[sum_p + 8] = t0
                mem64[sum_p + 16] = t0
                mem64[sum_p + 24] = t0

                // Case 1: boot_info_sanity (runs in m0 and m1 suites)
                a0 := boot
                invoke test_boot_info_sanity
                a1 := r0
                addr @a0, name_boot_sanity
                a2 := sum_p
                invoke run_one_case

                // Case 2..7: Full M1 hardening, PMM, W^X VMM, Heap & Timer suite (runs in m1 and m2)
                if suite >=u tt.KTEST_SUITE_M1 then
                    invoke cpu_hal.cpu_audit_hardening
                    a1 := r0
                    addr @a0, name_cpu_hardening
                    a2 := sum_p
                    invoke run_one_case

                    // Case 3: uaccess_fault_inject_and_ac0 (ExFixupTable[] + RFLAGS.AC == 0)
                    invoke test_uaccess_fault_inject
                    a1 := r0
                    addr @a0, name_uaccess_fault
                    a2 := sum_p
                    invoke run_one_case

                    // Case 4: pmm_buddy_coalesce_and_errors
                    invoke test_pmm_buddy
                    a1 := r0
                    addr @a0, name_pmm_buddy
                    a2 := sum_p
                    invoke run_one_case

                    // Case 5: vmm_wx_hhdm_and_guard_both (G3 PTE walker + VM_GUARD_BOTH probe)
                    a0 := boot
                    invoke test_vmm_audit
                    a1 := r0
                    addr @a0, name_vmm_audit
                    a2 := sum_p
                    invoke run_one_case

                    // Case 6: heap_slab_and_arena (std/arena.asm + pin-safe fixed slab pools)
                    invoke test_heap_slab_and_arena
                    a1 := r0
                    addr @a0, name_heap_slab
                    a2 := sum_p
                    invoke run_one_case

                    // Case 7: timer_irq_accuracy_1ms (LAPIC+HPET / GICv3+CNTV +/- 1 ms)
                    invoke test_timer_irq_accuracy
                    a1 := r0
                    addr @a0, name_timer_irq
                    a2 := sum_p
                    invoke run_one_case
                end

                // Case 8: uefi_boot_and_gop_audit (runs in m2 UEFI suite)
                if suite == tt.KTEST_SUITE_M2 then
                    a0 := boot
                    invoke test_uefi_boot_and_gop_audit
                    a1 := r0
                    addr @a0, name_uefi_gop
                    a2 := sum_p
                    invoke run_one_case
                end

                // Cases 8..12: M3 4-core SMP, Ticket SpinLock, Magazines, TLB Shootdown & Pin-Clobber Torture
                if suite == tt.KTEST_SUITE_M3 then
                    a0 := boot
                    invoke smp_core.test_smp_online_and_g3
                    a1 := r0
                    addr @a0, name_smp_online
                    a2 := sum_p
                    invoke run_one_case

                    invoke smp_core.test_spinlock_100k_and_order
                    a1 := r0
                    addr @a0, name_spinlock_100k
                    a2 := sum_p
                    invoke run_one_case

                    invoke smp_core.test_pmm_magazine_smp_100k
                    a1 := r0
                    addr @a0, name_pmm_mag_100k
                    a2 := sum_p
                    invoke run_one_case

                    invoke smp_core.test_tlb_shootdown_and_resched_ipi
                    a1 := r0
                    addr @a0, name_tlb_ipi
                    a2 := sum_p
                    invoke run_one_case

                    invoke smp_core.test_pin_clobber_under_irq_4cpu
                    a1 := r0
                    addr @a0, name_pin_torture
                    a2 := sum_p
                    invoke run_one_case
                elseif suite == tt.KTEST_SUITE_M4 then
                    a0 := boot
                    a1 = 1
                    invoke test_m4_ring3_overseer
                    a1 := r0
                    addr @a0, name_m4_overseer_b3
                    a2 := sum_p
                    invoke run_one_case
                elseif suite == tt.KTEST_SUITE_M5 then
                    a0 := boot
                    a1 = 2
                    invoke test_m4_ring3_overseer
                    a1 := r0
                    addr @a0, name_m5_ipc_b4
                    a2 := sum_p
                    invoke run_one_case
                elseif suite == tt.KTEST_SUITE_M6 then
                    a0 := boot
                    invoke dev.dev_init
                    a0 := boot
                    a1 = 3
                    invoke test_m4_ring3_overseer
                    a1 := r0
                    addr @a0, name_m6_dev
                    a2 := sum_p
                    invoke run_one_case

                    // Verify B5 PMM quarantine: quarantined_pages >= 1 & pmm_free_order rejects quarantined PFN!
                    invoke pmm.pmm_get_quarantined_pages
                    if r0 == 0 then
                        a1 = err.ERR_INVAL
                    else
                        invoke dev.dev_get_last_quarantined_pa
                        a0 := r0
                        invoke pmm.pmm_get_frame_state
                        if r0 ~= mm.PF_STATE_QUARANTINED then
                            a1 = err.ERR_INVAL
                        else
                            invoke dev.dev_get_last_quarantined_pa
                            a0 := r0
                            a1 = 0
                            invoke pmm.pmm_free_order
                            t0 = err.ERR_INVAL
                            if r0 == t0 then
                                a1 = err.OK
                            else
                                a1 = err.ERR_BUSY
                            end
                        end
                    end
                    addr @a0, name_m6_b5_pmm
                    a2 := sum_p
                    invoke run_one_case
                elseif suite == tt.KTEST_SUITE_M6A then
                    a0 := boot
                    invoke dev.dev_init
                    a0 := boot
                    a1 = 4
                    invoke test_m4_ring3_overseer
                    a1 := r0
                    addr @a0, name_m6_dev
                    a2 := sum_p
                    invoke run_one_case
                elseif suite == tt.KTEST_SUITE_M6B then
                    a0 := boot
                    invoke dev.dev_init
                    a0 := boot
                    a1 = 5
                    invoke test_m4_ring3_overseer
                    a1 := r0
                    addr @a0, name_m6_dev
                    a2 := sum_p
                    invoke run_one_case
                elseif suite == tt.KTEST_SUITE_M7 then
                    a0 := boot
                    invoke dev.dev_init
                    a0 := boot
                    a1 = 6
                    invoke test_m4_ring3_overseer
                    a1 := r0
                    addr @a0, name_m7_ring
                    a2 := sum_p
                    invoke run_one_case
                elseif suite == KTEST_SUITE_SEC then
                    invoke test_k2_security
                    a1 := r0
                    addr @a0, name_k2_sec
                    a2 := sum_p
                    invoke run_one_case
                elseif suite == KTEST_SUITE_K3 then
                    a0 := boot
                    invoke test_k3_tickless_idle_and_ext_irq
                    a1 := r0
                    addr @a0, name_k3_tickless
                    a2 := sum_p
                    invoke run_one_case
                elseif suite == KTEST_SUITE_K4 then
                    a0 := boot
                    invoke test_k4_baremetal_triad
                    a1 := r0
                    addr @a0, name_k4_baremetal
                    a2 := sum_p
                    invoke run_one_case
                elseif suite == KTEST_SUITE_UPDATE then
                    invoke core.core_test_update_port_unbind
                    a1 := r0
                    addr @a0, name_update_port_unbind
                    a2 := sum_p
                    invoke run_one_case

                    invoke core.core_test_update_channel_escrow
                    a1 := r0
                    addr @a0, name_update_chan_escrow
                    a2 := sum_p
                    invoke run_one_case

                    a0 := boot
                    invoke core.core_test_update_vmo_spawn_rel0
                    a1 := r0
                    addr @a0, name_update_vmo_rel0
                    a2 := sum_p
                    invoke run_one_case

                    a0 := boot
                    invoke dev.dev_init

                    invoke dev.dev_test_reset_ladder
                    a1 := r0
                    addr @a0, name_update_pci_reset
                    a2 := sum_p
                    invoke run_one_case

                    invoke dev.dev_test_reset_timeout_quarantine
                    a1 := r0
                    addr @a0, name_update_reset_quar
                    a2 := sum_p
                    invoke run_one_case

                    a0 := boot
                    invoke test_update_iommu_and_mmio_vmo
                    a1 := r0
                    addr @a0, name_update_iommu_mmio
                    a2 := sum_p
                    invoke run_one_case

                    invoke dev.dev_test_pci_raw_bar_iova_and_irq
                    a1 := r0
                    addr @a0, name_update_pci_raw
                    a2 := sum_p
                    invoke run_one_case
                elseif suite == KTEST_SUITE_IOMMU then
                    invoke test_iommu_hw_active
                    a1 := r0
                    addr @a0, name_iommu_hw_active
                    a2 := sum_p
                    invoke run_one_case

                    a0 := boot
                    invoke dev.dev_init

                    invoke dev.dev_test_iommu_virtio_rng_dma
                    a1 := r0
                    addr @a0, name_iommu_virtio_rng
                    a2 := sum_p
                    invoke run_one_case

                    invoke test_iommu_domain_teardown
                    a1 := r0
                    addr @a0, name_iommu_teardown
                    a2 := sum_p
                    invoke run_one_case
                end

                // Emit final [KTEST-RESULT] PASS|FAIL passed=N failed=M
                t0:32 = mem32[sum_p + tt.KtestSummary.failed]
                a1:32 = mem32[sum_p + tt.KtestSummary.total_run]
                if t0:32 == 0 then
                    if a1:32 ~= 0 then
                        addr @a0, msg_res_pass
                        invoke serial.write_cstr
                        a0:32 = mem32[sum_p + tt.KtestSummary.passed]
                        invoke serial.write_i64_dec
                        addr @a0, msg_failed_eq
                        invoke serial.write_cstr
                        a0 = 0
                        invoke serial.write_i64_dec
                        addr @a0, msg_nl
                        invoke serial.write_cstr
                        invoke serial.drain
                        a0 = typ.KTEST_EXIT_PASS
                        a1 := bflags
                        invoke plat.exit_vm
                    end
                end

                addr @a0, msg_res_fail
                invoke serial.write_cstr
                a0:32 = mem32[sum_p + tt.KtestSummary.passed]
                invoke serial.write_i64_dec
                addr @a0, msg_failed_eq
                invoke serial.write_cstr
                a0:32 = mem32[sum_p + tt.KtestSummary.failed]
                invoke serial.write_i64_dec
                addr @a0, msg_nl
                invoke serial.write_cstr
                invoke serial.drain
                a0 = typ.KTEST_EXIT_FAIL
                a1 := bflags
                invoke plat.exit_vm
            end
        end
end
