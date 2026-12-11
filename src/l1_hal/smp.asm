// src/l1_hal/smp.asm — L1 HAL: ACPI & Bounds-Checked FDT Platform/CPU Discovery, AP Trampolines & PSCI
// Spec: docs/spec/02-boot-and-platform.md §4, 04-arch-hal-traps-and-scheduling.md §1–§2
// Pure L1 leaf: imports only L0 + std/mem.asm (strict acyclic DAG).

import "std/mem.asm" as mem
import "l0/errors.asm" as err
import "l0/types.asm" as typ
import "l0/boot_info.asm" as bi
import "l0/trap_types.asm" as tt
import "l0/lock_types.asm" as lt
import "l0/platform_types.asm" as pt

AP_TRAMP_PA_X64 = 0x8000
AP_MBOX_PA_X64  = 0x8200
AP_SIPI_VEC_X64 = 0x08

FDT_MAGIC       = 0xd00dfeed
FDT_MAX_SIZE    = 0x400000
FDT_BEGIN_NODE  = 1
FDT_END_NODE    = 2
FDT_PROP        = 3
FDT_NOP         = 4
FDT_END         = 9

// Internal node kind tags and per-node state for FDT platform walker
FDT_NK_NONE     = 0
FDT_NK_GICV3    = 1
FDT_NK_GICV2    = 2
FDT_NK_ECAM     = 3
FDT_NK_PSCI     = 4
FDT_NK_PL011    = 5
FDT_NK_NS16550  = 6
FDT_NK_RTC      = 7
FDT_NK_SMMU_V3  = 8
FDT_MAX_DEPTH   = 16

struct FdtNodeState, layout=c
    dis:     u64
    regp:    u64
    regl:    u64
    rngp:    u64
    rngl:    u64
    bstart:  u64
    bend:    u64
    has_br:  u64
    rshift:  u64
    pmethod: u64
    pac:     u64
    psc:     u64
    nsc:     u64
end
assert FdtNodeState.SIZE == 104

region rodata, align=16
if_arch x86
ap_tramp16_blob:
    incbin "ap_tramp16_x64.bin"
ap_tramp16_blob_end:
end
    align 4
    s_cpus:        byte "cpus", 0
    s_psci:        byte "psci", 0
    s_compatible:  byte "compatible", 0
    s_reg:         byte "reg", 0
    s_ranges:      byte "ranges", 0
    s_bus_range:   byte "bus-range", 0
    s_method:      byte "method", 0
    s_reg_shift:   byte "reg-shift", 0
    s_status:      byte "status", 0
    s_addr_cells:  byte "#address-cells", 0
    s_size_cells:  byte "#size-cells", 0
    s_device_type: byte "device_type", 0
    s_cpu:         byte "cpu", 0
    s_hvc:         byte "hvc", 0
    s_smc:         byte "smc", 0
    s_gicv3:       byte "arm,gic-v3", 0
    s_gic400:      byte "arm,gic-400", 0
    s_gica15:      byte "arm,cortex-a15-gic", 0
    s_ecam:        byte "pci-host-ecam-generic", 0
    s_psci_10:     byte "arm,psci-1.0", 0
    s_psci_02:     byte "arm,psci-0.2", 0
    s_psci_01:     byte "arm,psci", 0
    s_pl011:       byte "arm,pl011", 0
    s_ns16550a:    byte "ns16550a", 0
    s_ns16550:     byte "ns16550", 0
    s_pl031:       byte "arm,pl031", 0
    s_smmu_v3:     byte "arm,smmu-v3", 0
end

region text
    // smp_copy_x64_trampoline(arg0=dst_va) — copy 16->32->64 AP trampoline to HHDM + 0x8000 (no-op on arm64)
    align 4
    contract smp_copy_x64_trampoline
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    smp_copy_x64_trampoline:
        do
            if_arch x86
                lea rsi, [rel ap_tramp16_blob]
                mov rdx, ap_tramp16_blob_end - ap_tramp16_blob
                jmp mem.copy
            elseif_arch aarch64
                ret
            end
        end

    // smp_acpi_cksum(arg0=ptr, arg1=len) -> ret0=byte_sum & 0xff (0 if valid)
    align 4
    contract smp_acpi_cksum
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    smp_acpi_cksum:
        do
            let ptr @ abi.arg0, len @ abi.arg1, i @ abi.arg2
            let sum @ abi.t1, b @ abi.t0, r0 @ abi.ret0
            i = 0
            sum = 0
            while i <u len do
                b = mem8[ptr + i]
                sum += b
                i += 1
            end
            sum &= 0xff
            r0 := sum
            ret
        end

    // smp_parse_rsdp(arg0=rsdp_va) -> (ret0=sdt_pa [0 on err], ret1=is_xsdt [1=XSDT, 0=RSDT])
    // Validates "RSD PTR " signature and ACPI v1 (20B) + v2 (36B) checksums.
    align 4
    contract smp_parse_rsdp
        inputs    abi.arg0
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 32
        stack_net 0
    end
    smp_parse_rsdp:
        do
            let in_rsdp @ abi.arg0, rsdp @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, rev @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, align 16
                rsdp = in_rsdp
                // Check 8-byte signature "RSD PTR " (0x2052545020445352 LE)
                t0 = mem64[rsdp]
                movi @t1, 0x2052545020445352
                if t0 ~= t1 then
                    goto .bad
                end
                a0 := rsdp
                a1 = 20
                invoke smp_acpi_cksum
                if r0 ~= 0 then
                    goto .bad
                end

                rev = mem8[rsdp + 15]
                if rev >=u 2 then
                    t1 = mem64[rsdp + 24]               // xsdt_address
                    if t1 ~= 0 then
                        a0 := rsdp
                        a1 = 36
                        invoke smp_acpi_cksum
                        if r0 == 0 then
                            r0 = mem64[rsdp + 24]
                            r1 = 1
                            goto .done
                        end
                    end
                end
                // Fallback: 32-bit RSDT at +16
                r0:32 = mem32[rsdp + 16]
                r1 = 0
                goto .done
            .bad:
                r0 = 0
                r1 = 0
            .done:
            end
            ret
        end

    // smp_sdt_entry_count(arg0=sdt_va, arg1=is_xsdt) -> ret0=entry_count (0 on invalid header/checksum)
    align 4
    contract smp_sdt_entry_count
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 32
        stack_net 0
    end
    smp_sdt_entry_count:
        do
            let in_sdt @ abi.arg0, in_x @ abi.arg1
            let len @ abi.s0, is_x @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, align 16
                is_x = in_x
                len:32 = mem32[in_sdt + 4]
                movi @t0, 65536
                if len <u 36 then
                    r0 = 0
                    goto .done
                end
                if len >u t0 then
                    r0 = 0
                    goto .done
                end
                a1 := len
                invoke smp_acpi_cksum
                if r0 ~= 0 then
                    r0 = 0
                    goto .done
                end
                len -= 36
                if is_x ~= 0 then
                    len >>= 3
                else
                    len >>= 2
                end
                r0 := len
            .done:
            end
            ret
        end

    // smp_sdt_get_entry(arg0=sdt_va, arg1=is_xsdt, arg2=idx) -> ret0=child_sdt_pa
    align 4
    contract smp_sdt_get_entry
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg2, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    smp_sdt_get_entry:
        do
            let sdt @ abi.arg0, is_x @ abi.arg1, idx @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0
            t0 = sdt
            t0 += 36
            if is_x ~= 0 then
                idx <<= 3
                r0 = mem64[t0 + idx]
            else
                idx <<= 2
                r0:32 = mem32[t0 + idx]
            end
            ret
        end

    // smp_probe_madt_platform(arg0=madt_va, arg1=plat_info_ptr) -> ret0=OK(0) or ERR_INVAL
    // Extracts LAPIC (header +36 / Type 5 override), IOAPIC (Type 1), GICC (0x0B), GICD (0x0C), GICR (0x0E).
    align 4
    contract smp_probe_madt_platform
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    smp_probe_madt_platform:
        do
            let in_madt @ abi.arg0, in_plat @ abi.arg1
            let madt @ abi.s0, pinfo @ abi.s1, mlen @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, off @ abi.arg2, rtype @ abi.arg3, rlen @ abi.arg4, rec @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                madt = in_madt
                pinfo = in_plat
                if madt == 0 then
                    goto .bad
                end
                if pinfo == 0 then
                    goto .bad
                end
                // Verify "APIC" signature, length [44..65536], and ACPI checksum
                t0:32 = mem32[madt]
                movi @t1, 0x43495041
                if t0:32 ~= t1:32 then
                    goto .bad
                end
                mlen:32 = mem32[madt + 4]
                if mlen <u 44 then
                    goto .bad
                end
                movi @t0, 65536
                if mlen >u t0 then
                    goto .bad
                end
                a0 := madt
                a1 := mlen
                invoke smp_acpi_cksum
                if r0 ~= 0 then
                    goto .bad
                end

                // Mark ACPI present & record 32-bit default LAPIC PA at header +36
                t0 = mem64[pinfo + pt.PlatformInfo.flags]
                t0 |= pt.PLAT_F_ACPI
                mem64[pinfo + pt.PlatformInfo.flags] = t0
                t0:32 = mem32[madt + 36]
                if t0 ~= 0 then
                    t1 = mem64[pinfo + pt.PlatformInfo.lapic_pa]
                    if t1 == 0 then
                        mem64[pinfo + pt.PlatformInfo.lapic_pa] = t0
                    end
                end

                off = 44
                while off <u mlen do
                    t0 = off
                    t0 += 2
                    if t0 >u mlen then
                        break
                    end
                    rec = madt
                    rec += off
                    rtype = mem8[rec]
                    rlen = mem8[rec + 1]
                    if rlen <u 2 then
                        break
                    end
                    t0 = off
                    t0 += rlen
                    if t0 >u mlen then
                        break
                    end

                    match rtype
                    when 1 then                         // Type 1: I/O APIC
                        if rlen >=u 12 then
                            t0 = mem64[pinfo + pt.PlatformInfo.flags]
                            t1 = t0
                            t1 &= pt.PLAT_F_IOAPIC
                            if t1 == 0 then
                                t1:32 = mem32[rec + 4]
                                mem64[pinfo + pt.PlatformInfo.ioapic_pa] = t1
                                t1:32 = mem32[rec + 8]
                                mem32[pinfo + pt.PlatformInfo.ioapic_gsi_base] = t1:32
                                t0 |= pt.PLAT_F_IOAPIC
                                mem64[pinfo + pt.PlatformInfo.flags] = t0
                            end
                        end
                    when 5 then                         // Type 5: 64-bit Local APIC Address Override
                        if rlen >=u 12 then
                            t0 = mem64[rec + 4]
                            if t0 ~= 0 then
                                mem64[pinfo + pt.PlatformInfo.lapic_pa] = t0
                            end
                        end
                    when 0x0b then                      // Type 0x0B: GICC (base_addr @ +32, gicr_base_addr @ +60)
                        if rlen >=u 76 then
                            t0 = mem64[rec + 32]
                            if t0 ~= 0 then
                                t1 = mem64[pinfo + pt.PlatformInfo.gicc_pa]
                                if t1 == 0 then
                                    mem64[pinfo + pt.PlatformInfo.gicc_pa] = t0
                                end
                            end
                            t0 = mem64[rec + 60]
                            if t0 ~= 0 then
                                t1 = mem64[pinfo + pt.PlatformInfo.gicr_pa]
                                if t1 == 0 then
                                    mem64[pinfo + pt.PlatformInfo.gicr_pa] = t0
                                end
                            end
                        end
                    when 0x0c then                      // Type 0x0C: GICD (gicd_pa @ +8, gic_version @ +20)
                        if rlen >=u 24 then
                            t0 = mem64[rec + 8]
                            if t0 ~= 0 then
                                mem64[pinfo + pt.PlatformInfo.gicd_pa] = t0
                            end
                            t1 = mem8[rec + 20]
                            t0 = mem64[pinfo + pt.PlatformInfo.flags]
                            if t1 == 2 then
                                t1 = t0
                                t1 &= pt.PLAT_F_GICV3
                                if t1 == 0 then
                                    t0 |= pt.PLAT_F_GICV2
                                end
                            else
                                t0 |= pt.PLAT_F_GICV3
                                t1 = ~pt.PLAT_F_GICV2
                                t0 &= t1
                            end
                            mem64[pinfo + pt.PlatformInfo.flags] = t0
                        end
                    when 0x0e then                      // Type 0x0E: GICR (base @ +4, length @ +12)
                        if rlen >=u 16 then
                            t0 = mem64[rec + 4]
                            t1:32 = mem32[rec + 12]
                            if t0 ~= 0 then
                                mem64[pinfo + pt.PlatformInfo.gicr_pa] = t0
                                mem64[pinfo + pt.PlatformInfo.gicr_size] = t1
                                t0 = mem64[pinfo + pt.PlatformInfo.flags]
                                t0 |= pt.PLAT_F_GICV3
                                t1 = ~pt.PLAT_F_GICV2
                                t0 &= t1
                                mem64[pinfo + pt.PlatformInfo.flags] = t0
                            end
                        end
                    end

                    off += rlen
                end
                r0 = err.OK
                goto .done
            .bad:
                r0 = err.ERR_INVAL
            .done:
            end
            ret
        end

    // smp_probe_acpi_table(arg0=tbl_va, arg1=mapped_len, arg2=plat_info_ptr) -> ret0=OK(0) or ERR_INVAL
    // Checksum-validates and parses MADT ("APIC"), MCFG, HPET, FADT ("FACP"), and SPCR into PlatformInfo.
    align 4
    contract smp_probe_acpi_table
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    smp_probe_acpi_table:
        do
            let in_va @ abi.arg0, in_mlen @ abi.arg1, in_plat @ abi.arg2
            let tbl @ abi.s0, tlen @ abi.s1, pinfo @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                tbl = in_va
                pinfo = in_plat
                if tbl == 0 then
                    goto .bad
                end
                if pinfo == 0 then
                    goto .bad
                end
                if in_mlen <u 36 then
                    goto .bad
                end
                tlen:32 = mem32[tbl + 4]
                if tlen <u 36 then
                    goto .bad
                end
                if tlen >u in_mlen then
                    goto .bad
                end
                movi @t0, 65536
                if tlen >u t0 then
                    goto .bad
                end

                a0 := tbl
                a1 := tlen
                invoke smp_acpi_cksum
                if r0 ~= 0 then
                    goto .bad
                end

                t0 = mem64[pinfo + pt.PlatformInfo.flags]
                t0 |= pt.PLAT_F_ACPI
                mem64[pinfo + pt.PlatformInfo.flags] = t0

                a0:32 = mem32[tbl]
                // 1. "APIC" (MADT)
                movi @t0, 0x43495041
                if a0:32 == t0:32 then
                    a0 := tbl
                    a1 := pinfo
                    invoke smp_probe_madt_platform
                    goto .done
                end

                // 2. "MCFG" (PCIe ECAM)
                movi @t0, 0x4746434d
                if a0:32 == t0:32 then
                    if tlen >=u 60 then
                        t0 = mem64[tbl + 44]            // ecam_pa
                        a1 = mem16[tbl + 52]            // segment
                        a2 = mem8[tbl + 54]             // bus_start
                        a3 = mem8[tbl + 55]             // bus_end
                        if t0 ~= 0 then
                            if a3 >=u a2 then
                                mem64[pinfo + pt.PlatformInfo.ecam_pa] = t0
                                mem16[pinfo + pt.PlatformInfo.ecam_seg] = a1
                                mem8[pinfo + pt.PlatformInfo.ecam_bus_start] = a2
                                mem8[pinfo + pt.PlatformInfo.ecam_bus_end] = a3
                                t0 = mem64[pinfo + pt.PlatformInfo.flags]
                                t0 |= pt.PLAT_F_ECAM
                                mem64[pinfo + pt.PlatformInfo.flags] = t0
                            end
                        end
                    end
                    r0 = err.OK
                    goto .done
                end

                // 3. "HPET" (GAS at +40: +40=space, +44=u64 pa)
                movi @t0, 0x54455048
                if a0:32 == t0:32 then
                    if tlen >=u 56 then
                        t0 = mem8[tbl + 40]
                        if t0 == pt.ACPI_GAS_MMIO then
                            t1 = mem64[tbl + 44]
                            if t1 ~= 0 then
                                mem64[pinfo + pt.PlatformInfo.hpet_pa] = t1
                                t0 = mem64[pinfo + pt.PlatformInfo.flags]
                                t0 |= pt.PLAT_F_HPET
                                mem64[pinfo + pt.PlatformInfo.flags] = t0
                            end
                        end
                    end
                    r0 = err.OK
                    goto .done
                end

                // 4. "FACP" (FADT: PM1a/PM1b, RESET_REG, ARM_BOOT_ARCH)
                movi @t0, 0x50434146
                if a0:32 == t0:32 then
                    if tlen >=u 116 then
                        a1:32 = mem32[tbl + 64]         // legacy PM1a_CNT_BLK
                        a2:32 = mem32[tbl + 68]         // legacy PM1b_CNT_BLK
                        if tlen >=u 184 then
                            t0 = mem64[tbl + 176]       // X_PM1a_CNT_BLK.Address (+172 GAS + 4)
                            if t0 ~= 0 then
                                a1 := t0
                            end
                        end
                        if tlen >=u 196 then
                            t0 = mem64[tbl + 188]       // X_PM1b_CNT_BLK.Address (+184 GAS + 4)
                            if t0 ~= 0 then
                                a2 := t0
                            end
                        end
                        if a1 ~= 0 then
                            mem64[pinfo + pt.PlatformInfo.fadt_pm1a_cnt] = a1
                            mem64[pinfo + pt.PlatformInfo.fadt_pm1b_cnt] = a2
                            t0 = 0
                            mem8[pinfo + pt.PlatformInfo.fadt_slp_typa] = t0
                            mem8[pinfo + pt.PlatformInfo.fadt_slp_typb] = t0
                            t0 = mem64[pinfo + pt.PlatformInfo.flags]
                            t0 |= pt.PLAT_F_FADT_S5
                            mem64[pinfo + pt.PlatformInfo.flags] = t0
                        end
                        // RESET_REG (+116 GAS, +128 RESET_VALUE) guarded by FADT flags bit 10 (RESET_REG_SUP)
                        if tlen >=u 129 then
                            t0:32 = mem32[tbl + 112]
                            t0 &= (1 << 10)
                            if t0 ~= 0 then
                                a1 = mem8[tbl + 116]    // space_id
                                a2 = mem64[tbl + 120]   // address
                                a3 = mem8[tbl + 128]    // reset_value
                                if a2 ~= 0 then
                                    mem64[pinfo + pt.PlatformInfo.fadt_reset_addr] = a2
                                    mem8[pinfo + pt.PlatformInfo.fadt_reset_space] = a1
                                    mem8[pinfo + pt.PlatformInfo.fadt_reset_val] = a3
                                    t0 = mem64[pinfo + pt.PlatformInfo.flags]
                                    t0 |= pt.PLAT_F_FADT_RESET
                                    mem64[pinfo + pt.PlatformInfo.flags] = t0
                                end
                            end
                        end
                        // ARM_BOOT_ARCH (+129 u16: bit 0 PSCI_COMPLIANT, bit 1 PSCI_USE_HVC)
                        if tlen >=u 131 then
                            a1 = mem16[tbl + 129]
                            t0 = a1
                            t0 &= 1
                            if t0 ~= 0 then
                                t0 = mem64[pinfo + pt.PlatformInfo.flags]
                                a1 &= 2
                                if a1 ~= 0 then
                                    t0 |= pt.PLAT_F_PSCI_HVC
                                else
                                    t1 = ~pt.PLAT_F_PSCI_HVC
                                    t0 &= t1
                                end
                                mem64[pinfo + pt.PlatformInfo.flags] = t0
                            end
                        end
                    end
                    r0 = err.OK
                    goto .done
                end

                // 5. "SPCR" (Serial Port Console Redirection: +36 interface type, +40 GAS)
                movi @t0, 0x52435053
                if a0:32 == t0:32 then
                    if tlen >=u 52 then
                        a1 = mem8[tbl + 36]             // interface type
                        a2 = mem8[tbl + 40]             // GAS address space (0=MMIO, 1=PIO)
                        a3 = mem64[tbl + 44]            // GAS address
                        t0 = bi.UART_KIND_NONE
                        match a1
                        when 0, 1, 18 then
                            if a2 == pt.ACPI_GAS_PIO then
                                t0 = bi.UART_KIND_NS16550_PIO
                            elseif a2 == pt.ACPI_GAS_MMIO then
                                t0 = bi.UART_KIND_NS16550_MMIO
                            end
                        when 3, 14 then
                            t0 = bi.UART_KIND_PL011
                        end
                        if t0 ~= bi.UART_KIND_NONE then
                            if a3 ~= 0 then
                                mem64[pinfo + pt.PlatformInfo.uart_pa] = a3
                                mem32[pinfo + pt.PlatformInfo.uart_kind] = t0:32
                                // Compute stride from GAS access_size (+43) / bit_width (+41)
                                a1 = mem8[tbl + 43]     // access_size: 1=byte, 2=word, 3=dword
                                a2 = mem8[tbl + 41]     // bit_width
                                t1 = 1
                                if a1 == 3 then
                                    t1 = 4
                                elseif a1 == 2 then
                                    t1 = 2
                                elseif a2 == 32 then
                                    t1 = 4
                                end
                                mem32[pinfo + pt.PlatformInfo.uart_stride] = t1:32
                                t0 = mem64[pinfo + pt.PlatformInfo.flags]
                                t0 |= pt.PLAT_F_SPCR_UART
                                mem64[pinfo + pt.PlatformInfo.flags] = t0
                            end
                        end
                    end
                    r0 = err.OK
                    goto .done
                end

                // 6. "DMAR" (Intel VT-d: 48B header + remapping structures; Type 0 DRHD: flags at +4, reg base at +8)
                movi @t0, 0x52414d44
                if a0:32 == t0:32 then
                    if tlen >=u 48 then
                        a0 = 0                          // picked_all = 0 (prefer DRHD with INCLUDE_PCI_ALL flag bit 0)
                        a1 = 48
                        while a1 <u tlen do
                            t0 = tlen
                            t0 -= a1
                            if t0 <u 4 then
                                break
                            end
                            a2 = tbl
                            a2 += a1
                            a3 = mem16[a2 + 0]          // entry type
                            a4 = mem16[a2 + 2]          // entry length
                            if a4 <u 4 then
                                break
                            end
                            if a4 >u t0 then
                                break
                            end
                            if a3 == 0 then
                                if a4 >=u 16 then
                                    a5 = mem64[a2 + 8]  // DRHD Register Base Address
                                    if a5 ~= 0 then
                                        t1 = mem8[a2 + 4]   // DRHD flags (bit 0 = INCLUDE_PCI_ALL)
                                        t1 &= 1
                                        t0 = mem64[pinfo + pt.PlatformInfo.iommu_base]
                                        if t0 == 0 then
                                            mem64[pinfo + pt.PlatformInfo.iommu_base] = a5
                                            if t1 ~= 0 then
                                                a0 = 1
                                            end
                                        elseif t1 ~= 0 then
                                            if a0 == 0 then
                                                mem64[pinfo + pt.PlatformInfo.iommu_base] = a5
                                                a0 = 1
                                            end
                                        end
                                        t0:32 = mem32[pinfo + pt.PlatformInfo.iommu_count]
                                        t0:32 += 1
                                        mem32[pinfo + pt.PlatformInfo.iommu_count] = t0:32
                                        t0:32 = mem32[pinfo + pt.PlatformInfo.iommu_flags]
                                        t0 |= pt.PLAT_F_IOMMU_VTD
                                        mem32[pinfo + pt.PlatformInfo.iommu_flags] = t0:32
                                        t0 = mem64[pinfo + pt.PlatformInfo.flags]
                                        t0 |= pt.PLAT_F_IOMMU_VTD
                                        mem64[pinfo + pt.PlatformInfo.flags] = t0
                                    end
                                end
                            end
                            a1 += a4
                        end
                    end
                    r0 = err.OK
                    goto .done
                end

                // 7. "IVRS" (AMD-Vi: 48B header + IVDB blocks; IVHD types 0x10/0x11/0x40 base at +8)
                movi @t0, 0x53525649
                if a0:32 == t0:32 then
                    if tlen >=u 48 then
                        a1 = 48
                        while a1 <u tlen do
                            t0 = tlen
                            t0 -= a1
                            if t0 <u 4 then
                                break
                            end
                            a2 = tbl
                            a2 += a1
                            a3 = mem8[a2 + 0]           // IVDB type
                            a4 = mem16[a2 + 2]          // IVDB length
                            if a4 <u 4 then
                                break
                            end
                            if a4 >u t0 then
                                break
                            end
                            if a4 >=u 24 then
                                t1 = 0
                                if a3 == 0x10 then
                                    t1 = 1
                                elseif a3 == 0x11 then
                                    t1 = 1
                                elseif a3 == 0x40 then
                                    t1 = 1
                                end
                                if t1 ~= 0 then
                                    a5 = mem64[a2 + 8]  // IVHD IOMMU Base Address
                                    if a5 ~= 0 then
                                        t0 = mem64[pinfo + pt.PlatformInfo.iommu_base]
                                        if t0 == 0 then
                                            mem64[pinfo + pt.PlatformInfo.iommu_base] = a5
                                        end
                                        t0:32 = mem32[pinfo + pt.PlatformInfo.iommu_count]
                                        t0:32 += 1
                                        mem32[pinfo + pt.PlatformInfo.iommu_count] = t0:32
                                        t0:32 = mem32[pinfo + pt.PlatformInfo.iommu_flags]
                                        t0 |= pt.PLAT_F_IOMMU_AMDVI
                                        mem32[pinfo + pt.PlatformInfo.iommu_flags] = t0:32
                                        t0 = mem64[pinfo + pt.PlatformInfo.flags]
                                        t0 |= pt.PLAT_F_IOMMU_AMDVI
                                        mem64[pinfo + pt.PlatformInfo.flags] = t0
                                    end
                                end
                            end
                            a1 += a4
                        end
                    end
                    r0 = err.OK
                    goto .done
                end

                // 8. "IORT" (ARM64 SMMUv3: +36 node_count u32, +40 node_off u32; Type 4 SMMUv3 base at +16)
                movi @t0, 0x54524f49
                if a0:32 == t0:32 then
                    if tlen >=u 48 then
                        a5:32 = mem32[tbl + 36]
                        if a5 >u 256 then
                            a5 = 256
                        end
                        a1:32 = mem32[tbl + 40]
                        if a1 >=u 48 then
                            while a5 ~= 0 do
                                if a1 >=u tlen then
                                    break
                                end
                                t0 = tlen
                                t0 -= a1
                                if t0 <u 16 then
                                    break
                                end
                                a2 = tbl
                                a2 += a1
                                a3 = mem8[a2 + 0]       // IORT node type
                                a4 = mem16[a2 + 1]      // IORT node length
                                if a4 <u 16 then
                                    break
                                end
                                if a4 >u t0 then
                                    break
                                end
                                if a3 == 4 then
                                    if a4 >=u 24 then
                                        t1 = mem64[a2 + 16] // SMMUv3 Base Address
                                        if t1 ~= 0 then
                                            t0 = mem64[pinfo + pt.PlatformInfo.iommu_base]
                                            if t0 == 0 then
                                                mem64[pinfo + pt.PlatformInfo.iommu_base] = t1
                                            end
                                            t0:32 = mem32[pinfo + pt.PlatformInfo.iommu_count]
                                            t0:32 += 1
                                            mem32[pinfo + pt.PlatformInfo.iommu_count] = t0:32
                                            t0:32 = mem32[pinfo + pt.PlatformInfo.iommu_flags]
                                            t0 |= pt.PLAT_F_IOMMU_SMMUV3
                                            mem32[pinfo + pt.PlatformInfo.iommu_flags] = t0:32
                                            t0 = mem64[pinfo + pt.PlatformInfo.flags]
                                            t0 |= pt.PLAT_F_IOMMU_SMMUV3
                                            mem64[pinfo + pt.PlatformInfo.flags] = t0
                                        end
                                    end
                                end
                                a1 += a4
                                a5 -= 1
                            end
                        end
                    end
                    r0 = err.OK
                    goto .done
                end

                r0 = err.OK
                goto .done
            .bad:
                r0 = err.ERR_INVAL
            .done:
            end
            ret
        end

    // smp_parse_madt(arg0=madt_va, arg1=bsp_hw_id, arg2=out_hw_ids, arg3=max_aps) -> ret0=ap_count
    // Validates "APIC" signature + checksum, extracts enabled secondary CPUs:
    //   - x86_64: Type 0 (LAPIC) & Type 9 (x2APIC)
    //   - aarch64: Type 0x0B (GICC, 64-bit MPIDR at +68)
    align 4
    contract smp_parse_madt
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    smp_parse_madt:
        do
            let in_madt @ abi.arg0, in_bsp @ abi.arg1, in_out @ abi.arg2, in_max @ abi.arg3
            let madt @ abi.s0, bsp @ abi.s1, out @ abi.s2, maxn @ abi.s3
            let off @ abi.arg0, mlen @ abi.arg1, cnt @ abi.arg2, rtype @ abi.arg3
            let rlen @ abi.arg4, hwid @ abi.arg5, t0 @ abi.t0, t1 @ abi.t1, r0 @ abi.ret0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                madt = in_madt
                bsp = in_bsp
                out = in_out
                maxn = in_max

                // Signature must be "APIC" (0x43495041 LE), length >= 44
                t0:32 = mem32[madt]
                movi @t1, 0x43495041
                if t0:32 ~= t1:32 then
                    r0 = 0
                    goto .done
                end
                mlen:32 = mem32[madt + 4]
                if mlen <u 44 then
                    r0 = 0
                    goto .done
                end
                movi @t0, 65536
                if mlen >u t0 then
                    r0 = 0
                    goto .done
                end
                // Verify ACPI checksum
                off := madt
                invoke smp_acpi_cksum
                if r0 ~= 0 then
                    r0 = 0
                    goto .done
                end
                mlen:32 = mem32[madt + 4]

                cnt = 0
                off = 44
                while off <u mlen do
                    t0 = off
                    t0 += 2
                    if t0 >u mlen then
                        break
                    end
                    t0 = madt
                    t0 += off
                    rtype = mem8[t0]
                    rlen = mem8[t0 + 1]
                    if rlen <u 2 then
                        break
                    end
                    t0 = off
                    t0 += rlen
                    if t0 >u mlen then
                        break
                    end

                    if_arch x86
                        cmp @rtype, 0                       // Type 0 = Processor Local APIC
                        jne .chk_x2apic
                        cmp @rlen, 8
                        jb .next_rec
                        mov @t0:32, dword [@madt + @off + 4]
                        test @t0:32, 3                      // Enabled (bit 0) or Online Capable (bit 1)
                        jz .next_rec
                        movzx @hwid:32, byte [@madt + @off + 3]
                        jmp .rec_x64_cpu
                    .chk_x2apic:
                        cmp @rtype, 9                       // Type 9 = Processor Local x2APIC
                        jne .next_rec
                        cmp @rlen, 16
                        jb .next_rec
                        mov @t0:32, dword [@madt + @off + 8]
                        test @t0:32, 3                      // Enabled (bit 0) or Online Capable (bit 1)
                        jz .next_rec
                        mov @hwid:32, dword [@madt + @off + 4]
                    .rec_x64_cpu:
                        cmp @hwid, @bsp
                        je .next_rec
                        cmp @cnt, @maxn
                        jae .next_rec
                        mov qword [@out + @cnt * 8], @hwid
                        inc @cnt
                    .next_rec:
                    elseif_arch aarch64
                        cmp @rtype, 0x0b                    // Type 0x0B = GICC
                        b.ne .next_rec
                        cmp @rlen, 76
                        b.lo .next_rec
                        add @t1, @madt, @off
                        ldr @t0:32, [@t1, 12]
                        tst @t0:32, 1                       // Enabled (bit 0)
                        b.ne .gicc_ok
                        tst @t0:32, 8                       // Online Capable (bit 3)
                        b.eq .next_rec
                    .gicc_ok:
                        ldr @hwid, [@t1, 68]                // MPIDR at +68
                        movz @t0, 0xffff
                        movk @t0, 0x00ff, lsl 16
                        movk @t0, 0x00ff, lsl 32
                        and @hwid, @hwid, @t0
                        cmp @hwid, @bsp
                        b.eq .next_rec
                        cmp @cnt, @maxn
                        b.hs .next_rec
                        str @hwid, [@out, @cnt, lsl 3]
                        add @cnt, @cnt, 1
                    .next_rec:
                    end
                    off += rlen
                end
                r0 := cnt
            .done:
            end
            ret
        end

    // ---- Bounds-Checked Big-Endian FDT Helpers ----
    // fdt_read_be32(arg0=ptr) -> ret0=u32 (zero-extended)
    align 4
    contract fdt_read_be32
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.ret0, flags
        stack_max 0
        stack_net 0
    end
    fdt_read_be32:
        do
            if_arch x86
                mov eax, dword [rdi]
                bswap eax
            elseif_arch aarch64
                ldr w0, [x0]
                rev w0, w0
            end
            ret
        end

    // fdt_read_cells(arg0=ptr, arg1=end_ptr, arg2=ncells[1..2]) -> (ret0=val, ret1=next_ptr or 0 on OOB)
    align 4
    contract fdt_read_cells
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 16
        stack_net 0
    end
    fdt_read_cells:
        do
            let ptr @ abi.arg0, endp @ abi.arg1, nc @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                if nc == 1 then
                    t0 = ptr
                    t0 += 4
                    if t0 <u ptr then
                        goto .oob
                    end
                    if t0 >u endp then
                        goto .oob
                    end
                    t1 := t0
                    invoke fdt_read_be32
                    r1 := t1
                    goto .done
                elseif nc == 2 then
                    t0 = ptr
                    t0 += 8
                    if t0 <u ptr then
                        goto .oob
                    end
                    if t0 >u endp then
                        goto .oob
                    end
                    t1 := ptr
                    invoke fdt_read_be32
                    t0 := r0
                    t0 <<= 32
                    ptr = t1
                    ptr += 4
                    invoke fdt_read_be32
                    r0 |= t0
                    r1 = t1
                    r1 += 8
                    goto .done
                end
            .oob:
                r0 = 0
                r1 = 0
            .done:
            end
            ret
        end

    // fdt_cstr_eq(arg0=s_ptr, arg1=s_end, arg2=lit_ptr) -> ret0=1 if exact NUL-terminated match within [s_ptr, s_end)
    align 4
    contract fdt_cstr_eq
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    fdt_cstr_eq:
        do
            let cur_p @ abi.arg0, ep @ abi.arg1, lp @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            while cur_p <u ep do
                t0 = mem8[cur_p]
                t1 = mem8[lp]
                if t0 ~= t1 then
                    r0 = 0
                    ret
                end
                if t0 == 0 then
                    r0 = 1
                    ret
                end
                cur_p += 1
                lp += 1
            end
            r0 = 0
            ret
        end

    // fdt_compat_has(arg0=prop_ptr, arg1=prop_len, arg2=lit_ptr) -> ret0=1 if NUL-separated compatible list contains lit_ptr
    align 4
    contract fdt_compat_has
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 48
        stack_net 0
    end
    fdt_compat_has:
        do
            let in_p @ abi.arg0, in_l @ abi.arg1, in_lit @ abi.arg2
            let cur @ abi.s0, ep @ abi.s1, lit @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                cur = in_p
                ep = in_p
                ep += in_l
                lit = in_lit
                while cur <u ep do
                    a0 := cur
                    a1 := ep
                    a2 := lit
                    invoke fdt_cstr_eq
                    if r0 ~= 0 then
                        goto .done
                    end
                    while cur <u ep do
                        t0 = mem8[cur]
                        cur += 1
                        if t0 == 0 then
                            break
                        end
                    end
                end
                r0 = 0
            .done:
            end
            ret
        end

    // fdt_validate_hdr(arg0=dtb_va, arg1=max_size[0=use header totalsize]) -> (ret0=struct_ptr [0 on err], ret1=struct_end)
    // Writes strings_ptr & strings_end into caller-supplied u64[2] at arg2!
    align 4
    contract fdt_validate_hdr
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    fdt_validate_hdr:
        do
            let in_dtb @ abi.arg0, in_max @ abi.arg1, in_out @ abi.arg2
            let dtb @ abi.s0, maxsz @ abi.s1, outp @ abi.s2, tot @ abi.s3, off_s @ abi.s4
            let a0 @ abi.arg0, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                dtb = in_dtb
                maxsz = in_max
                outp = in_out
                if dtb == 0 then
                    goto .bad
                end
                if maxsz ~= 0 then
                    if maxsz <u 40 then
                        goto .bad
                    end
                end
                a0 := dtb
                invoke fdt_read_be32
                movi @t0, FDT_MAGIC
                if r0:32 ~= t0:32 then
                    goto .bad
                end
                a0 = dtb
                a0 += 4
                invoke fdt_read_be32
                tot := r0
                if tot <u 40 then
                    goto .bad
                end
                movi @t0, FDT_MAX_SIZE
                if tot >u t0 then
                    goto .bad
                end
                if maxsz ~= 0 then
                    if tot >u maxsz then
                        goto .bad
                    end
                end
                // Validate strings block: off_dt_strings (+12), size_dt_strings (+32)
                a0 = dtb
                a0 += 12
                invoke fdt_read_be32
                off_s := r0
                a0 = dtb
                a0 += 32
                invoke fdt_read_be32
                t0 := r0                                // size_dt_strings
                if off_s >u tot then
                    goto .bad
                end
                t1 = tot
                t1 -= off_s
                if t0 >u t1 then
                    goto .bad
                end
                t1 = dtb
                t1 += off_s
                mem64[outp + 0] = t1                    // strings_ptr
                t1 += t0
                mem64[outp + 8] = t1                    // strings_end

                // Validate struct block: off_dt_struct (+8), size_dt_struct (+36)
                a0 = dtb
                a0 += 8
                invoke fdt_read_be32
                off_s := r0
                a0 = dtb
                a0 += 36
                invoke fdt_read_be32
                t0 := r0                                // size_dt_struct
                if off_s >u tot then
                    goto .bad
                end
                t1 = tot
                t1 -= off_s
                if t0 >u t1 then
                    goto .bad
                end
                r0 = dtb
                r0 += off_s                             // struct_ptr
                r1 = r0
                r1 += t0                                // struct_end
                goto .done
            .bad:
                r0 = 0
                r1 = 0
            .done:
            end
            ret
        end

    // smp_parse_fdt_cpus(arg0=dtb_va, arg1=bsp_hw_id, arg2=out_hw_ids, arg3=max_aps) -> ret0=ap_count
    // Full bounds-checked big-endian FDT /cpus scanner: honors #address-cells, matches cpu@* OR device_type="cpu", respects status.
    align 4
    contract smp_parse_fdt_cpus
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 224
        stack_net 0
    end
    smp_parse_fdt_cpus:
        do
            let in_dtb @ abi.arg0, in_bsp @ abi.arg1, in_out @ abi.arg2, in_max @ abi.arg3
            let cur_p @ abi.s0, sep @ abi.s1, depth @ abi.s2, state @ abi.s3, cnt @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(strs: u64[2], bsp_s: u64, out_s: u64, max_s: u64, acells: u64, creg: u64, pname: u64, pval: u64, plen: u64), align 16
                if in_dtb == 0 then
                    r0 = 0
                    goto .done
                end
                mem64[stack + frame.bsp_s] = in_bsp
                mem64[stack + frame.out_s] = in_out
                mem64[stack + frame.max_s] = in_max
                t0 = 2
                mem64[stack + frame.acells] = t0        // default #address-cells = 2 on ARM64
                t0 = 0
                mem64[stack + frame.creg] = t0

                a0 := in_dtb
                a1 = 0
                addr_stack @a2, frame.strs
                invoke fdt_validate_hdr
                if r0 == 0 then
                    goto .done
                end
                cur_p := r0
                sep := r1
                depth = 0
                // state bits: bit0=in_/cpus, bit1=in_cpu_child, bit2=is_cpu(name cpu@ or device_type=cpu), bit3=has_reg, bit4=disabled
                state = 0
                cnt = 0

                while cur_p <u sep do
                    t0 = sep
                    t0 -= cur_p
                    if t0 <u 4 then
                        break
                    end
                    a0 := cur_p
                    invoke fdt_read_be32
                    cur_p += 4

                    if r0 == FDT_END then
                        break
                    elseif r0 == FDT_NOP then
                        continue
                    elseif r0 == FDT_BEGIN_NODE then
                        depth += 1
                        a0 := cur_p                     // node_name ptr
                        // Bounded NUL scan for node name
                        while cur_p <u sep do
                            t0 = mem8[cur_p]
                            cur_p += 1
                            if t0 == 0 then
                                break
                            end
                        end
                        if cur_p >u sep then
                            break
                        end
                        t0 = cur_p
                        t0 -= 1
                        t1 = mem8[t0]
                        if t1 ~= 0 then
                            break                       // unterminated node name -> OOB guard
                        end
                        // Align cur_p up to 4 bytes
                        t0 = cur_p
                        t0 += 3
                        t0 &= -4
                        if t0 >u sep then
                            break
                        end
                        cur_p := t0

                        if depth == 2 then
                            a1 := sep
                            addr @a2, s_cpus
                            invoke fdt_cstr_eq
                            if r0 ~= 0 then
                                state = 1
                            end
                        elseif depth == 3 then
                            t0 = state
                            t0 &= 1
                            if t0 ~= 0 then
                                state = 3               // in /cpus child node
                                t1 = 0
                                mem64[stack + frame.creg] = t1
                                // Check prefix "cpu@" (4 bytes)
                                t0 = sep
                                t0 -= a0
                                if t0 >=u 4 then
                                    t1:32 = mem32[a0]
                                    movi @a1, 0x40757063 // "cpu@" LE
                                    if t1:32 == a1:32 then
                                        state |= 4      // is_cpu
                                    end
                                end
                            end
                        end
                    elseif r0 == FDT_END_NODE then
                        if depth == 0 then
                            break
                        end
                        depth -= 1
                        if depth == 2 then
                            t0 = state
                            t0 &= 2
                            if t0 ~= 0 then
                                // Emit CPU iff is_cpu(4) && has_reg(8) && !disabled(16)
                                t0 = state
                                t0 &= (4 | 8 | 16)
                                if t0 == (4 | 8) then
                                    t0 = mem64[stack + frame.creg]
                                    movi @t1, 0x000000ff00ffffff
                                    t0 &= t1
                                    t1 = mem64[stack + frame.bsp_s]
                                    if t0 ~= t1 then
                                        t1 = mem64[stack + frame.max_s]
                                        if cnt <u t1 then
                                            a0 = mem64[stack + frame.out_s]
                                            mem64[a0 + cnt * 8] = t0
                                            cnt += 1
                                        end
                                    end
                                end
                                state = 1
                            end
                        elseif depth <=u 1 then
                            state = 0
                        end
                    elseif r0 == FDT_PROP then
                        t0 = sep
                        t0 -= cur_p
                        if t0 <u 8 then
                            break
                        end
                        a0 := cur_p
                        invoke fdt_read_be32
                        mem64[stack + frame.plen] = r0
                        a0 = cur_p
                        a0 += 4
                        invoke fdt_read_be32
                        cur_p += 8
                        t0 = mem64[stack + frame.plen]
                        t1 = sep
                        t1 -= cur_p
                        if t0 >u t1 then
                            break
                        end
                        mem64[stack + frame.pval] = cur_p
                        t0 += 3
                        t0 &= -4
                        if t0 >u t1 then
                            break
                        end
                        cur_p += t0

                        // Validate nameoff within strings block
                        a1 := r0
                        t0 = mem64[stack + frame.strs + 0]
                        t1 = mem64[stack + frame.strs + 8]
                        a0 = t1
                        a0 -= t0
                        if a1 >=u a0 then
                            break
                        end
                        t0 += a1
                        mem64[stack + frame.pname] = t0

                        // Inside /cpus (depth 2): check #address-cells
                        if depth == 2 then
                            t0 = state
                            t0 &= 1
                            if t0 ~= 0 then
                                a0 = mem64[stack + frame.pname]
                                a1 = mem64[stack + frame.strs + 8]
                                addr @a2, s_addr_cells
                                invoke fdt_cstr_eq
                                if r0 ~= 0 then
                                    t0 = mem64[stack + frame.plen]
                                    if t0 == 4 then
                                        a0 = mem64[stack + frame.pval]
                                        invoke fdt_read_be32
                                        if r0 >=u 1 then
                                            if r0 <=u 2 then
                                                mem64[stack + frame.acells] = r0
                                            end
                                        end
                                    end
                                end
                            end
                        elseif depth == 3 then
                            t0 = state
                            t0 &= 2
                            if t0 ~= 0 then
                                // Check "reg"
                                a0 = mem64[stack + frame.pname]
                                a1 = mem64[stack + frame.strs + 8]
                                addr @a2, s_reg
                                invoke fdt_cstr_eq
                                if r0 ~= 0 then
                                    a0 = mem64[stack + frame.pval]
                                    a1 = a0
                                    t0 = mem64[stack + frame.plen]
                                    a1 += t0
                                    a2 = mem64[stack + frame.acells]
                                    invoke fdt_read_cells
                                    if r1 ~= 0 then
                                        mem64[stack + frame.creg] = r0
                                        state |= 8
                                    end
                                    continue
                                end
                                // Check "device_type" == "cpu"
                                a0 = mem64[stack + frame.pname]
                                a1 = mem64[stack + frame.strs + 8]
                                addr @a2, s_device_type
                                invoke fdt_cstr_eq
                                if r0 ~= 0 then
                                    a0 = mem64[stack + frame.pval]
                                    a1 = a0
                                    t0 = mem64[stack + frame.plen]
                                    a1 += t0
                                    addr @a2, s_cpu
                                    invoke fdt_cstr_eq
                                    if r0 ~= 0 then
                                        state |= 4
                                    end
                                    continue
                                end
                                // Check "status" (must start with "ok")
                                a0 = mem64[stack + frame.pname]
                                a1 = mem64[stack + frame.strs + 8]
                                addr @a2, s_status
                                invoke fdt_cstr_eq
                                if r0 ~= 0 then
                                    t0 = mem64[stack + frame.plen]
                                    if t0 <u 2 then
                                        state |= 16
                                    else
                                        a0 = mem64[stack + frame.pval]
                                        t0 = mem8[a0]
                                        t1 = mem8[a0 + 1]
                                        if t0 ~= 'o' then
                                            state |= 16
                                        elseif t1 ~= 'k' then
                                            state |= 16
                                        end
                                    end
                                end
                            end
                        end
                    else
                        break
                    end
                end
                r0 := cnt
            .done:
            end
            ret
        end

    // smp_fdt_commit_node(arg0=pinfo, arg1=nkind, arg2=state_ptr, arg3=depth, arg4=acells_ptr, arg5=scells_ptr)
    // Commits a pending enabled FDT platform node to PlatformInfo using parent's #address-cells/#size-cells
    // (and node's own #size-cells for PCIe ranges). Called on BOTH FDT_BEGIN_NODE (before entering a child
    // node such as its@* inside intc@*) and FDT_END_NODE so child nodes never wipe parent discoveries.
    align 4
    contract smp_fdt_commit_node
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 112
        stack_net 0
    end
    smp_fdt_commit_node:
        do
            let in_pinfo @ abi.arg0, in_nkind @ abi.arg1, in_st @ abi.arg2
            let in_depth @ abi.arg3, in_ac @ abi.arg4, in_sc @ abi.arg5
            let pinfo @ abi.s0, nkind @ abi.s1, nst @ abi.s2, r_end @ abi.s3, tmp_p @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if in_nkind == FDT_NK_NONE then
                ret
            end
            t0 = mem64[in_st + FdtNodeState.dis]
            if t0 ~= 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(space: u64, cpu_pa: u64), align 16
                pinfo = in_pinfo
                nkind = in_nkind
                nst = in_st

                // Resolve parent's #address-cells / #size-cells (depth - 1) and node's #size-cells (depth)
                t0 = in_depth
                if t0 ~= 0 then
                    t0 -= 1
                end
                if t0 >=u FDT_MAX_DEPTH then
                    t0 = 1
                end
                t1 = mem8[in_ac + t0]
                mem64[nst + FdtNodeState.pac] = t1
                t1 = mem8[in_sc + t0]
                mem64[nst + FdtNodeState.psc] = t1
                t0 = in_depth
                if t0 >=u FDT_MAX_DEPTH then
                    t0 = 1
                end
                t1 = mem8[in_sc + t0]
                mem64[nst + FdtNodeState.nsc] = t1

                if nkind == FDT_NK_GICV3 then
                    a0 = mem64[nst + FdtNodeState.regp]
                    a1 = a0
                    t0 = mem64[nst + FdtNodeState.regl]
                    a1 += t0
                    r_end := a1
                    a2 = mem64[nst + FdtNodeState.pac]
                    invoke fdt_read_cells                   // tuple 0 addr = gicd_pa
                    if r1 ~= 0 then
                        mem64[pinfo + pt.PlatformInfo.gicd_pa] = r0
                        a0 := r1
                        a1 := r_end
                        a2 = mem64[nst + FdtNodeState.psc]
                        invoke fdt_read_cells               // tuple 0 size (skip)
                        if r1 ~= 0 then
                            a0 := r1
                            a1 := r_end
                            a2 = mem64[nst + FdtNodeState.pac]
                            invoke fdt_read_cells           // tuple 1 addr = gicr_pa
                            if r1 ~= 0 then
                                mem64[pinfo + pt.PlatformInfo.gicr_pa] = r0
                                a0 := r1
                                a1 := r_end
                                a2 = mem64[nst + FdtNodeState.psc]
                                invoke fdt_read_cells       // tuple 1 size = gicr_size
                                if r1 ~= 0 then
                                    mem64[pinfo + pt.PlatformInfo.gicr_size] = r0
                                end
                                t0 = mem64[pinfo + pt.PlatformInfo.flags]
                                t0 |= pt.PLAT_F_GICV3
                                t1 = ~pt.PLAT_F_GICV2
                                t0 &= t1
                                mem64[pinfo + pt.PlatformInfo.flags] = t0
                            end
                        end
                    end
                elseif nkind == FDT_NK_GICV2 then
                    t0 = mem64[pinfo + pt.PlatformInfo.flags]
                    t0 &= pt.PLAT_F_GICV3
                    if t0 == 0 then
                        a0 = mem64[nst + FdtNodeState.regp]
                        a1 = a0
                        t0 = mem64[nst + FdtNodeState.regl]
                        a1 += t0
                        r_end := a1
                        a2 = mem64[nst + FdtNodeState.pac]
                        invoke fdt_read_cells               // tuple 0 = gicd_pa
                        if r1 ~= 0 then
                            mem64[pinfo + pt.PlatformInfo.gicd_pa] = r0
                            a0 := r1
                            a1 := r_end
                            a2 = mem64[nst + FdtNodeState.psc]
                            invoke fdt_read_cells           // skip gicd size
                            if r1 ~= 0 then
                                a0 := r1
                                a1 := r_end
                                a2 = mem64[nst + FdtNodeState.pac]
                                invoke fdt_read_cells       // tuple 1 = gicc_pa
                                if r1 ~= 0 then
                                    mem64[pinfo + pt.PlatformInfo.gicc_pa] = r0
                                    t0 = mem64[pinfo + pt.PlatformInfo.flags]
                                    t0 |= pt.PLAT_F_GICV2
                                    mem64[pinfo + pt.PlatformInfo.flags] = t0
                                end
                            end
                        end
                    end
                elseif nkind == FDT_NK_ECAM then
                    a0 = mem64[nst + FdtNodeState.regp]
                    a1 = a0
                    t0 = mem64[nst + FdtNodeState.regl]
                    a1 += t0
                    r_end := a1
                    a2 = mem64[nst + FdtNodeState.pac]
                    invoke fdt_read_cells                   // ecam_pa
                    if r1 ~= 0 then
                        if r0 ~= 0 then
                            mem64[pinfo + pt.PlatformInfo.ecam_pa] = r0
                            a0 := r1
                            a1 := r_end
                            a2 = mem64[nst + FdtNodeState.psc]
                            invoke fdt_read_cells           // ecam_size
                            tmp_p := r0
                            t0 = mem64[nst + FdtNodeState.has_br]
                            if t0 ~= 0 then
                                t0 = mem64[nst + FdtNodeState.bstart]
                                t1 = mem64[nst + FdtNodeState.bend]
                            else
                                t0 = 0
                                t1 := tmp_p
                                t1 >>= 20
                                if t1 ~= 0 then
                                    t1 -= 1
                                end
                                if t1 >u 255 then
                                    t1 = 255
                                end
                            end
                            mem8[pinfo + pt.PlatformInfo.ecam_bus_start] = t0
                            mem8[pinfo + pt.PlatformInfo.ecam_bus_end] = t1
                            t0 = 0
                            mem16[pinfo + pt.PlatformInfo.ecam_seg] = t0
                            t0 = mem64[pinfo + pt.PlatformInfo.flags]
                            t0 |= pt.PLAT_F_ECAM
                            mem64[pinfo + pt.PlatformInfo.flags] = t0

                            // Parse PCI ranges for 32-bit (space=2) or 64-bit (space=3) MMIO window
                            a0 = mem64[nst + FdtNodeState.rngp]
                            t0 = mem64[nst + FdtNodeState.rngl]
                            r_end = a0
                            r_end += t0
                            while a0 <u r_end do
                                // Tuple: 3 child cells (12B) + parent addr (pac) + child size (nsc)
                                t0 = r_end
                                t0 -= a0
                                if t0 <u 12 then
                                    break
                                end
                                tmp_p := a0
                                invoke fdt_read_be32        // phys.hi
                                r0 >>= 24
                                r0 &= 3                     // space: 1=IO, 2=MMIO32, 3=MMIO64
                                mem64[stack + frame.space] = r0
                                a0 = tmp_p
                                a0 += 12                    // skip 3 child cells -> parent addr
                                a1 := r_end
                                a2 = mem64[nst + FdtNodeState.pac]
                                invoke fdt_read_cells       // cpu_pa
                                if r1 == 0 then
                                    break
                                end
                                mem64[stack + frame.cpu_pa] = r0
                                a0 := r1
                                a1 := r_end
                                a2 = mem64[nst + FdtNodeState.nsc]
                                invoke fdt_read_cells       // mmio_size
                                if r1 == 0 then
                                    break
                                end
                                // Record MMIO32 (preferred) or first MMIO64 if pci_mmio_base == 0
                                t0 = mem64[stack + frame.space]
                                if t0 == 2 then
                                    t1 = mem64[stack + frame.cpu_pa]
                                    if t1 ~= 0 then
                                        if r0 ~= 0 then
                                            mem64[pinfo + pt.PlatformInfo.pci_mmio_base] = t1
                                            mem64[pinfo + pt.PlatformInfo.pci_mmio_size] = r0
                                        end
                                    end
                                elseif t0 == 3 then
                                    t1 = mem64[pinfo + pt.PlatformInfo.pci_mmio_base]
                                    if t1 == 0 then
                                        t1 = mem64[stack + frame.cpu_pa]
                                        if t1 ~= 0 then
                                            if r0 ~= 0 then
                                                mem64[pinfo + pt.PlatformInfo.pci_mmio_base] = t1
                                                mem64[pinfo + pt.PlatformInfo.pci_mmio_size] = r0
                                            end
                                        end
                                    end
                                end
                                a0 := r1
                            end
                        end
                    end
                elseif nkind == FDT_NK_PSCI then
                    t0 = mem64[nst + FdtNodeState.pmethod]
                    if t0 == 1 then
                        t1 = mem64[pinfo + pt.PlatformInfo.flags]
                        t1 |= pt.PLAT_F_PSCI_HVC
                        mem64[pinfo + pt.PlatformInfo.flags] = t1
                    elseif t0 == 2 then
                        t1 = mem64[pinfo + pt.PlatformInfo.flags]
                        a0 = ~pt.PLAT_F_PSCI_HVC
                        t1 &= a0
                        mem64[pinfo + pt.PlatformInfo.flags] = t1
                    end
                elseif nkind == FDT_NK_PL011 then
                    t0 = mem64[pinfo + pt.PlatformInfo.uart_pa]
                    if t0 == 0 then
                        a0 = mem64[nst + FdtNodeState.regp]
                        a1 = a0
                        t0 = mem64[nst + FdtNodeState.regl]
                        a1 += t0
                        a2 = mem64[nst + FdtNodeState.pac]
                        invoke fdt_read_cells
                        if r1 ~= 0 then
                            if r0 ~= 0 then
                                mem64[pinfo + pt.PlatformInfo.uart_pa] = r0
                                t0 = bi.UART_KIND_PL011
                                mem32[pinfo + pt.PlatformInfo.uart_kind] = t0:32
                                t0 = 4
                                mem32[pinfo + pt.PlatformInfo.uart_stride] = t0:32
                            end
                        end
                    end
                elseif nkind == FDT_NK_NS16550 then
                    t0 = mem64[pinfo + pt.PlatformInfo.uart_pa]
                    if t0 == 0 then
                        a0 = mem64[nst + FdtNodeState.regp]
                        a1 = a0
                        t0 = mem64[nst + FdtNodeState.regl]
                        a1 += t0
                        a2 = mem64[nst + FdtNodeState.pac]
                        invoke fdt_read_cells
                        if r1 ~= 0 then
                            if r0 ~= 0 then
                                mem64[pinfo + pt.PlatformInfo.uart_pa] = r0
                                t0 = bi.UART_KIND_NS16550_MMIO
                                mem32[pinfo + pt.PlatformInfo.uart_kind] = t0:32
                                t0 = mem64[nst + FdtNodeState.rshift]
                                t1 = 1
                                if t0 == 1 then
                                    t1 = 2
                                elseif t0 >=u 2 then
                                    t1 = 4
                                end
                                mem32[pinfo + pt.PlatformInfo.uart_stride] = t1:32
                            end
                        end
                    end
                elseif nkind == FDT_NK_RTC then
                    t0 = mem64[pinfo + pt.PlatformInfo.rtc_pa]
                    if t0 == 0 then
                        a0 = mem64[nst + FdtNodeState.regp]
                        a1 = a0
                        t0 = mem64[nst + FdtNodeState.regl]
                        a1 += t0
                        a2 = mem64[nst + FdtNodeState.pac]
                        invoke fdt_read_cells
                        if r1 ~= 0 then
                            if r0 ~= 0 then
                                mem64[pinfo + pt.PlatformInfo.rtc_pa] = r0
                                t0 = mem64[pinfo + pt.PlatformInfo.flags]
                                t0 |= pt.PLAT_F_RTC_PL031
                                mem64[pinfo + pt.PlatformInfo.flags] = t0
                            end
                        end
                    end
                elseif nkind == FDT_NK_SMMU_V3 then
                    a0 = mem64[nst + FdtNodeState.regp]
                    a1 = a0
                    t0 = mem64[nst + FdtNodeState.regl]
                    a1 += t0
                    a2 = mem64[nst + FdtNodeState.pac]
                    invoke fdt_read_cells
                    if r1 ~= 0 then
                        if r0 ~= 0 then
                            t0 = mem64[pinfo + pt.PlatformInfo.iommu_base]
                            if t0 == 0 then
                                mem64[pinfo + pt.PlatformInfo.iommu_base] = r0
                            end
                            t0:32 = mem32[pinfo + pt.PlatformInfo.iommu_count]
                            t0:32 += 1
                            mem32[pinfo + pt.PlatformInfo.iommu_count] = t0:32
                            t0:32 = mem32[pinfo + pt.PlatformInfo.iommu_flags]
                            t0 |= pt.PLAT_F_IOMMU_SMMUV3
                            mem32[pinfo + pt.PlatformInfo.iommu_flags] = t0:32
                            t0 = mem64[pinfo + pt.PlatformInfo.flags]
                            t0 |= pt.PLAT_F_IOMMU_SMMUV3
                            mem64[pinfo + pt.PlatformInfo.flags] = t0
                        end
                    end
                end
            end
            ret
        end

    // smp_probe_fdt_platform(arg0=dtb_va, arg1=dtb_size, arg2=plat_info_ptr) -> ret0=OK(0) or ERR_INVAL
    // Bounds-checked FDT platform walker extracting GICv3/GICv2, PCIe ECAM + MMIO ranges, PSCI method, and PL011/NS16550 UART.
    align 4
    contract smp_probe_fdt_platform
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 384
        stack_net 0
    end
    smp_probe_fdt_platform:
        do
            let in_dtb @ abi.arg0, in_sz @ abi.arg1, in_plat @ abi.arg2
            let cur_p @ abi.s0, sep @ abi.s1, pinfo @ abi.s2, depth @ abi.s3, nkind @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(strs: u64[2], nst: FdtNodeState, acells: u8[16], scells: u8[16], pname: u64, pval: u64, plen: u64), align 16
                pinfo = in_plat
                if in_dtb == 0 then
                    goto .bad
                end
                if pinfo == 0 then
                    goto .bad
                end

                a0 := in_dtb
                a1 := in_sz
                addr_stack @a2, frame.strs
                invoke fdt_validate_hdr
                if r0 == 0 then
                    goto .bad
                end
                cur_p := r0
                sep := r1

                t0 = mem64[pinfo + pt.PlatformInfo.flags]
                t0 |= pt.PLAT_F_DTB
                mem64[pinfo + pt.PlatformInfo.flags] = t0

                // Initialize default per-depth #address-cells = 2, #size-cells = 2
                addr_stack @a0, frame.acells
                addr_stack @a1, frame.scells
                t0 = 2
                mem8[a0 + 0] = t0
                mem8[a0 + 1] = t0
                mem8[a1 + 0] = t0
                mem8[a1 + 1] = t0
                depth = 0
                nkind = FDT_NK_NONE
                t0 = 0
                mem64[stack + frame.nst + FdtNodeState.dis] = t0
                mem64[stack + frame.nst + FdtNodeState.regp] = t0
                mem64[stack + frame.nst + FdtNodeState.regl] = t0
                mem64[stack + frame.nst + FdtNodeState.rngp] = t0
                mem64[stack + frame.nst + FdtNodeState.rngl] = t0
                mem64[stack + frame.nst + FdtNodeState.has_br] = t0
                mem64[stack + frame.nst + FdtNodeState.rshift] = t0
                mem64[stack + frame.nst + FdtNodeState.pmethod] = t0

                while cur_p <u sep do
                    t0 = sep
                    t0 -= cur_p
                    if t0 <u 4 then
                        break
                    end
                    a0 := cur_p
                    invoke fdt_read_be32
                    cur_p += 4

                    if r0 == FDT_END then
                        break
                    elseif r0 == FDT_NOP then
                        continue
                    elseif r0 == FDT_BEGIN_NODE then
                        // Commit any pending parent node BEFORE entering child (e.g. its@* inside intc@*)
                        if nkind ~= FDT_NK_NONE then
                            a0 := pinfo
                            a1 := nkind
                            addr_stack @a2, frame.nst
                            a3 := depth
                            addr_stack @a4, frame.acells
                            addr_stack @a5, frame.scells
                            invoke smp_fdt_commit_node
                            nkind = FDT_NK_NONE
                        end

                        // Reset per-node pending properties on node entry
                        t0 = 0
                        mem64[stack + frame.nst + FdtNodeState.dis] = t0
                        mem64[stack + frame.nst + FdtNodeState.regp] = t0
                        mem64[stack + frame.nst + FdtNodeState.regl] = t0
                        mem64[stack + frame.nst + FdtNodeState.rngp] = t0
                        mem64[stack + frame.nst + FdtNodeState.rngl] = t0
                        mem64[stack + frame.nst + FdtNodeState.has_br] = t0
                        mem64[stack + frame.nst + FdtNodeState.rshift] = t0
                        mem64[stack + frame.nst + FdtNodeState.pmethod] = t0

                        depth += 1
                        // Inherit parent #address-cells / #size-cells for depths 2..FDT_MAX_DEPTH-1
                        if depth >=u 2 then
                            if depth <u FDT_MAX_DEPTH then
                                a1 = depth
                                a1 -= 1
                                addr_stack @a2, frame.acells
                                t0 = mem8[a2 + a1]
                                mem8[a2 + depth] = t0
                                addr_stack @a2, frame.scells
                                t0 = mem8[a2 + a1]
                                mem8[a2 + depth] = t0
                            end
                        end

                        a0 := cur_p
                        while cur_p <u sep do
                            t0 = mem8[cur_p]
                            cur_p += 1
                            if t0 == 0 then
                                break
                            end
                        end
                        if cur_p >u sep then
                            break
                        end
                        t0 = cur_p
                        t0 -= 1
                        t1 = mem8[t0]
                        if t1 ~= 0 then
                            break
                        end
                        t0 = cur_p
                        t0 += 3
                        t0 &= -4
                        if t0 >u sep then
                            break
                        end
                        cur_p := t0

                        if depth == 2 then
                            a1 := sep
                            addr @a2, s_psci
                            invoke fdt_cstr_eq
                            if r0 ~= 0 then
                                nkind = FDT_NK_PSCI
                            end
                        end
                    elseif r0 == FDT_END_NODE then
                        if depth == 0 then
                            break
                        end
                        if nkind ~= FDT_NK_NONE then
                            a0 := pinfo
                            a1 := nkind
                            addr_stack @a2, frame.nst
                            a3 := depth
                            addr_stack @a4, frame.acells
                            addr_stack @a5, frame.scells
                            invoke smp_fdt_commit_node
                            nkind = FDT_NK_NONE
                        end
                        t0 = 0
                        mem64[stack + frame.nst + FdtNodeState.dis] = t0
                        mem64[stack + frame.nst + FdtNodeState.regp] = t0
                        mem64[stack + frame.nst + FdtNodeState.regl] = t0
                        mem64[stack + frame.nst + FdtNodeState.rngp] = t0
                        mem64[stack + frame.nst + FdtNodeState.rngl] = t0
                        mem64[stack + frame.nst + FdtNodeState.has_br] = t0
                        mem64[stack + frame.nst + FdtNodeState.rshift] = t0
                        mem64[stack + frame.nst + FdtNodeState.pmethod] = t0
                        depth -= 1
                    elseif r0 == FDT_PROP then
                        t0 = sep
                        t0 -= cur_p
                        if t0 <u 8 then
                            break
                        end
                        a0 := cur_p
                        invoke fdt_read_be32
                        mem64[stack + frame.plen] = r0
                        a0 = cur_p
                        a0 += 4
                        invoke fdt_read_be32
                        cur_p += 8
                        t0 = mem64[stack + frame.plen]
                        t1 = sep
                        t1 -= cur_p
                        if t0 >u t1 then
                            break
                        end
                        mem64[stack + frame.pval] = cur_p
                        t0 += 3
                        t0 &= -4
                        if t0 >u t1 then
                            break
                        end
                        cur_p += t0

                        // Validate nameoff within strings block
                        a1 := r0
                        t0 = mem64[stack + frame.strs + 0]
                        t1 = mem64[stack + frame.strs + 8]
                        a0 = t1
                        a0 -= t0
                        if a1 >=u a0 then
                            break
                        end
                        t0 += a1
                        mem64[stack + frame.pname] = t0

                        // Track #address-cells and #size-cells at ANY depth (root, /soc, bus bridges)
                        if depth >=u 1 then
                            if depth <u FDT_MAX_DEPTH then
                                t0 = mem64[stack + frame.plen]
                                if t0 == 4 then
                                    a0 = mem64[stack + frame.pname]
                                    a1 = mem64[stack + frame.strs + 8]
                                    addr @a2, s_addr_cells
                                    invoke fdt_cstr_eq
                                    if r0 ~= 0 then
                                        a0 = mem64[stack + frame.pval]
                                        invoke fdt_read_be32
                                        if r0 >=u 1 then
                                            if r0 <=u 2 then
                                                addr_stack @a1, frame.acells
                                                mem8[a1 + depth] = r0
                                            end
                                        end
                                        continue
                                    end
                                    a0 = mem64[stack + frame.pname]
                                    a1 = mem64[stack + frame.strs + 8]
                                    addr @a2, s_size_cells
                                    invoke fdt_cstr_eq
                                    if r0 ~= 0 then
                                        a0 = mem64[stack + frame.pval]
                                        invoke fdt_read_be32
                                        if r0 >=u 1 then
                                            if r0 <=u 2 then
                                                addr_stack @a1, frame.scells
                                                mem8[a1 + depth] = r0
                                            end
                                        end
                                        continue
                                    end
                                end
                            end
                        end
                        if depth <=u 1 then
                            continue
                        end

                        // Device nodes: inspect compatible, reg, ranges, bus-range, method, reg-shift, status
                        a0 = mem64[stack + frame.pname]
                        a1 = mem64[stack + frame.strs + 8]
                        addr @a2, s_compatible
                        invoke fdt_cstr_eq
                        if r0 ~= 0 then
                            a0 = mem64[stack + frame.pval]
                            a1 = mem64[stack + frame.plen]
                            addr @a2, s_gicv3
                            invoke fdt_compat_has
                            if r0 ~= 0 then
                                nkind = FDT_NK_GICV3
                                continue
                            end
                            a0 = mem64[stack + frame.pval]
                            a1 = mem64[stack + frame.plen]
                            addr @a2, s_gic400
                            invoke fdt_compat_has
                            if r0 ~= 0 then
                                nkind = FDT_NK_GICV2
                                continue
                            end
                            a0 = mem64[stack + frame.pval]
                            a1 = mem64[stack + frame.plen]
                            addr @a2, s_gica15
                            invoke fdt_compat_has
                            if r0 ~= 0 then
                                nkind = FDT_NK_GICV2
                                continue
                            end
                            a0 = mem64[stack + frame.pval]
                            a1 = mem64[stack + frame.plen]
                            addr @a2, s_ecam
                            invoke fdt_compat_has
                            if r0 ~= 0 then
                                nkind = FDT_NK_ECAM
                                continue
                            end
                            a0 = mem64[stack + frame.pval]
                            a1 = mem64[stack + frame.plen]
                            addr @a2, s_psci_10
                            invoke fdt_compat_has
                            if r0 ~= 0 then
                                nkind = FDT_NK_PSCI
                                continue
                            end
                            a0 = mem64[stack + frame.pval]
                            a1 = mem64[stack + frame.plen]
                            addr @a2, s_psci_02
                            invoke fdt_compat_has
                            if r0 ~= 0 then
                                nkind = FDT_NK_PSCI
                                continue
                            end
                            a0 = mem64[stack + frame.pval]
                            a1 = mem64[stack + frame.plen]
                            addr @a2, s_psci_01
                            invoke fdt_compat_has
                            if r0 ~= 0 then
                                nkind = FDT_NK_PSCI
                                continue
                            end
                            a0 = mem64[stack + frame.pval]
                            a1 = mem64[stack + frame.plen]
                            addr @a2, s_pl011
                            invoke fdt_compat_has
                            if r0 ~= 0 then
                                nkind = FDT_NK_PL011
                                continue
                            end
                            a0 = mem64[stack + frame.pval]
                            a1 = mem64[stack + frame.plen]
                            addr @a2, s_ns16550a
                            invoke fdt_compat_has
                            if r0 ~= 0 then
                                nkind = FDT_NK_NS16550
                                continue
                            end
                            a0 = mem64[stack + frame.pval]
                            a1 = mem64[stack + frame.plen]
                            addr @a2, s_ns16550
                            invoke fdt_compat_has
                            if r0 ~= 0 then
                                nkind = FDT_NK_NS16550
                                continue
                            end
                            a0 = mem64[stack + frame.pval]
                            a1 = mem64[stack + frame.plen]
                            addr @a2, s_pl031
                            invoke fdt_compat_has
                            if r0 ~= 0 then
                                nkind = FDT_NK_RTC
                                continue
                            end
                            a0 = mem64[stack + frame.pval]
                            a1 = mem64[stack + frame.plen]
                            addr @a2, s_smmu_v3
                            invoke fdt_compat_has
                            if r0 ~= 0 then
                                nkind = FDT_NK_SMMU_V3
                            end
                            continue
                        end

                        a0 = mem64[stack + frame.pname]
                        a1 = mem64[stack + frame.strs + 8]
                        addr @a2, s_reg
                        invoke fdt_cstr_eq
                        if r0 ~= 0 then
                            t0 = mem64[stack + frame.pval]
                            mem64[stack + frame.nst + FdtNodeState.regp] = t0
                            t0 = mem64[stack + frame.plen]
                            mem64[stack + frame.nst + FdtNodeState.regl] = t0
                            continue
                        end

                        a0 = mem64[stack + frame.pname]
                        a1 = mem64[stack + frame.strs + 8]
                        addr @a2, s_ranges
                        invoke fdt_cstr_eq
                        if r0 ~= 0 then
                            t0 = mem64[stack + frame.pval]
                            mem64[stack + frame.nst + FdtNodeState.rngp] = t0
                            t0 = mem64[stack + frame.plen]
                            mem64[stack + frame.nst + FdtNodeState.rngl] = t0
                            continue
                        end

                        a0 = mem64[stack + frame.pname]
                        a1 = mem64[stack + frame.strs + 8]
                        addr @a2, s_bus_range
                        invoke fdt_cstr_eq
                        if r0 ~= 0 then
                            t0 = mem64[stack + frame.plen]
                            if t0 == 8 then
                                a0 = mem64[stack + frame.pval]
                                invoke fdt_read_be32
                                mem64[stack + frame.nst + FdtNodeState.bstart] = r0
                                a0 = mem64[stack + frame.pval]
                                a0 += 4
                                invoke fdt_read_be32
                                if r0 >u 255 then
                                    r0 = 255
                                end
                                mem64[stack + frame.nst + FdtNodeState.bend] = r0
                                t0 = 1
                                mem64[stack + frame.nst + FdtNodeState.has_br] = t0
                            end
                            continue
                        end

                        a0 = mem64[stack + frame.pname]
                        a1 = mem64[stack + frame.strs + 8]
                        addr @a2, s_method
                        invoke fdt_cstr_eq
                        if r0 ~= 0 then
                            a0 = mem64[stack + frame.pval]
                            a1 = a0
                            t0 = mem64[stack + frame.plen]
                            a1 += t0
                            addr @a2, s_hvc
                            invoke fdt_cstr_eq
                            if r0 ~= 0 then
                                t0 = 1
                                mem64[stack + frame.nst + FdtNodeState.pmethod] = t0
                                continue
                            end
                            a0 = mem64[stack + frame.pval]
                            a1 = a0
                            t0 = mem64[stack + frame.plen]
                            a1 += t0
                            addr @a2, s_smc
                            invoke fdt_cstr_eq
                            if r0 ~= 0 then
                                t0 = 2
                                mem64[stack + frame.nst + FdtNodeState.pmethod] = t0
                            end
                            continue
                        end

                        a0 = mem64[stack + frame.pname]
                        a1 = mem64[stack + frame.strs + 8]
                        addr @a2, s_reg_shift
                        invoke fdt_cstr_eq
                        if r0 ~= 0 then
                            t0 = mem64[stack + frame.plen]
                            if t0 == 4 then
                                a0 = mem64[stack + frame.pval]
                                invoke fdt_read_be32
                                mem64[stack + frame.nst + FdtNodeState.rshift] = r0
                            end
                            continue
                        end

                        a0 = mem64[stack + frame.pname]
                        a1 = mem64[stack + frame.strs + 8]
                        addr @a2, s_status
                        invoke fdt_cstr_eq
                        if r0 ~= 0 then
                            t0 = mem64[stack + frame.plen]
                            if t0 <u 2 then
                                t1 = 1
                                mem64[stack + frame.nst + FdtNodeState.dis] = t1
                            else
                                a0 = mem64[stack + frame.pval]
                                t0 = mem8[a0]
                                t1 = mem8[a0 + 1]
                                if t0 ~= 'o' then
                                    t1 = 1
                                    mem64[stack + frame.nst + FdtNodeState.dis] = t1
                                elseif t1 ~= 'k' then
                                    t1 = 1
                                    mem64[stack + frame.nst + FdtNodeState.dis] = t1
                                end
                            end
                        end
                    else
                        break
                    end
                end
                r0 = err.OK
                goto .done
            .bad:
                r0 = err.ERR_INVAL
            .done:
            end
            ret
        end

    // smp_a64_clean_poc(arg0=va, arg1=len) — clean D-cache to PoC using CTR_EL0.DminLine (no-op on x64)
    align 4
    contract smp_a64_clean_poc
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    smp_a64_clean_poc:
        do
            if_arch x86
            elseif_arch aarch64
                cbz x1, .cl_done
                add x1, x0, x1
                mrs x9, ctr_el0
                ubfx x9, x9, 16, 4                      // CTR_EL0.DminLine [19:16]
                mov x10, 4
                lsl x10, x10, x9                        // dline = 4 << DminLine
                sub x9, x10, 1
                bic x0, x0, x9
            .cl_loop:
                cmp x0, x1
                b.hs .cl_done
                dc cvac, x0
                add x0, x0, x10
                b .cl_loop
            .cl_done:
                dsb sy
                isb
            end
            ret
        end

    // smp_psci_cpu_on(arg0=mpidr, arg1=entry_pa, arg2=ctx_pa, arg3=use_hvc) -> ret0=psci_status
    align 4
    contract smp_psci_cpu_on
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    smp_psci_cpu_on:
        do
            if_arch x86
                xor eax, eax
            elseif_arch aarch64
                mov x9, x3
                mov x3, x2                                  // context_id = ap_boot_info_pa
                mov x2, x1                                  // entry_pa
                mov x1, x0                                  // target_mpidr
                movz x0, 0x0003
                movk x0, 0xc400, lsl 16                     // PSCI_CPU_ON (SMC64/HVC64)
                cbnz x9, .do_hvc
                smc 0
                ret
            .do_hvc:
                hvc 0
            end
            ret
        end

    // smp_a64_disable_ttbr0() — set TCR_EL1.EPD0=1 and flush TLB on aarch64 AP after entering higher half
    align 4
    contract smp_a64_disable_ttbr0
        inputs    none
        outputs   none
        clobbers  abi.t0
        stack_max 0
        stack_net 0
    end
    smp_a64_disable_ttbr0:
        do
            if_arch x86
            elseif_arch aarch64
                mrs x9, tcr_el1
                orr x9, x9, (1 << 7)
                msr tcr_el1, x9
                isb
                tlbi vmalle1
                dsb nsh
                isb
            end
            ret
        end

    // smp_a64_tramp_va() -> ret0=ap_trampoline_a64 VA (0 on x64)
    align 4
    contract smp_a64_tramp_va
        inputs    none
        outputs   abi.ret0
        clobbers  abi.ret0, flags
        stack_max 0
        stack_net 0
    end
    smp_a64_tramp_va:
        do
            if_arch x86
                xor eax, eax
            elseif_arch aarch64
                adrp x0, ap_trampoline_a64
                add x0, x0, (ap_trampoline_a64 & 0xfff)
            end
            ret
        end

if_arch aarch64
    // Physical AP entry called by PSCI CPU_ON with MMU OFF and x0 = ap_boot_info_pa
    align 4096
    ap_trampoline_a64:
        msr daifset, 0xf
        mov x19, x0                                         // preserve ap_boot_info_pa
        mrs x1, currentel
        ubfx x1, x1, 2, 2
        cmp x1, 2
        b.ne .ap_el1
        movz x1, 0x8000, lsl 16
        movk x1, 0x0300, lsl 32                             // HCR_EL2: RW | API | APK
        msr hcr_el2, x1
        isb
        mrs x1, midr_el1
        msr s3_4_c0_c0_0, x1                                // VPIDR_EL2
        mrs x1, mpidr_el1
        msr s3_4_c0_c0_5, x1                                // VMPIDR_EL2
        // Enable GICv3 system register interface at EL2 if ID_AA64PFR0_EL1.GIC != 0
        mrs x1, id_aa64pfr0_el1
        ubfx x1, x1, 24, 4
        cbz x1, .ap_no_gic_sre
        mrs x1, s3_4_c12_c9_5                               // ICC_SRE_EL2
        orr x1, x1, 1                                       // SRE
        orr x1, x1, 8                                       // Enable
        msr s3_4_c12_c9_5, x1
        isb
    .ap_no_gic_sre:
        mov x1, 3
        msr cnthctl_el2, x1
        msr cntvoff_el2, xzr
        msr cptr_el2, xzr
        movz x1, 0x0800
        movk x1, 0x30d0, lsl 16
        msr sctlr_el1, x1
        mov x1, 0x3c5
        msr spsr_el2, x1
        adr x1, .ap_el1
        msr elr_el2, x1
        isb
        eret
    .ap_el1:
        msr cpacr_el1, xzr
        msr mdscr_el1, xzr
        isb
        movz x10, 0x44ff
        msr mair_el1, x10
        mrs x10, id_aa64mmfr0_el1
        ubfx x11, x10, 28, 4                                // TGran4[31:28]: 0xF = 4 KiB unsupported
        cmp x11, 0xf
        b.eq .ap_halt
        and x11, x10, 0xf
        cmp x11, 5
        b.ls .ap_ips_ok
        mov x11, 5
    .ap_ips_ok:
        lsl x11, x11, 32
        ubfx x12, x10, 4, 4
        cmp x12, 2
        b.ne .ap_asid8
        orr x11, x11, (1 << 36)
    .ap_asid8:
        movz x12, 0x3510
        movk x12, 0xb510, lsl 16
        orr x11, x11, x12
        msr tcr_el1, x11
        ldr x10, [x19, lt.ApBootInfo.root_lo_pa]
        msr ttbr0_el1, x10
        ldr x10, [x19, lt.ApBootInfo.root_hi_pa]
        msr ttbr1_el1, x10
        dsb ishst
        ic iallu
        tlbi vmalle1
        dsb nsh
        isb
        ldr x0, [x19, lt.ApBootInfo.cpu_id]
        ldr x1, [x19, lt.ApBootInfo.kstack_top]
        ldr x2, [x19, lt.ApBootInfo.entry_va]
        movz x3, 0x1805
        movk x3, 0x30d0, lsl 16                             // SCTLR_EL1: RES1 | I | C | M (clears WXN/A/EE/PAC/BTI)
        msr sctlr_el1, x3
        isb
        mov sp, x1
        br x2
    .ap_halt:
        wfi
        b .ap_halt
    ap_trampoline_a64_end:
    assert (ap_trampoline_a64_end - ap_trampoline_a64) <= 4096
end
end
