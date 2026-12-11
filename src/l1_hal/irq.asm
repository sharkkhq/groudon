// src/l1_hal/irq.asm — L1 HAL: External Hardware Interrupt Controllers (IOAPIC + x86 MSI + GICv3/v2 SPIs)
// Spec: docs/spec/04-arch-hal-traps-and-scheduling.md §2

import "l0/errors.asm" as err
import "l0/trap_types.asm" as tt

IOAPIC_REG_VER    = 0x01
IOAPIC_REDTBL_LO  = 0x10
IOAPIC_MASK_BIT   = 0x00010000
IOAPIC_POL_LOW    = 0x00002000
IOAPIC_TRIG_LEVEL = 0x00008000
MSI_ADDR_BASE_X64 = 0xfee00000
GICD_RWP_TIMEOUT  = 1000000

region bss, nobits, align=16
    ioapic_va:        reserve u64
    ioapic_gsi_base:  reserve u32
    ioapic_max_redir: reserve u32
    irq_bsp_hw_id:    reserve u64
    gicd_va:          reserve u64
    gic_bsp_mpidr:    reserve u64
    gic_is_v2:        reserve u32
    irq_pad:          reserve u32
end

region text
    // irq_get_bsp_hw_id() -> ret0=bsp_hw_id (LAPIC ID on x86_64, MPIDR affinity on aarch64)
    align 4
    contract irq_get_bsp_hw_id
        inputs    none
        outputs   abi.ret0
        clobbers  abi.ret0, abi.t0
        stack_max 0
        stack_net 0
    end
    irq_get_bsp_hw_id:
        do
            if_arch x86
                lea r10, [rel irq_bsp_hw_id]
                mov rax, qword [r10]
            elseif_arch aarch64
                adrp x9, gic_bsp_mpidr
                add x9, x9, (gic_bsp_mpidr & 0xfff)
                ldr x0, [x9]
            end
            ret
        end

    // irq_init_ioapic(arg0=ioapic_va, arg1=gsi_base, arg2=bsp_lapic_id)
    // Probes IOAPICVER max redirection entries, masks all pins, and records base/BSP ID (no-op on aarch64).
    align 4
    contract irq_init_ioapic
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    irq_init_ioapic:
        do
            if_arch x86
                test rdi, rdi
                jz .ioa_init_done
                lea r10, [rel ioapic_va]
                mov qword [r10], rdi
                lea r10, [rel ioapic_gsi_base]
                mov dword [r10], esi
                lea r10, [rel irq_bsp_hw_id]
                mov qword [r10], rdx

                // Read IOAPICVER (reg 0x01): max_redir = ((ver >> 16) & 0xff) + 1
                mov dword [rdi + 0x00], IOAPIC_REG_VER
                mov eax, dword [rdi + 0x10]
                shr eax, 16
                and eax, 0xff
                inc eax
                lea r10, [rel ioapic_max_redir]
                mov dword [r10], eax

                // Mask every redirection entry cleanly (bit 16 = 1)
                xor ecx, ecx
            .ioa_mask_loop:
                cmp ecx, eax
                jae .ioa_init_done
                mov r10d, ecx
                shl r10d, 1
                add r10d, IOAPIC_REDTBL_LO
                mov dword [rdi + 0x00], r10d
                mov dword [rdi + 0x10], IOAPIC_MASK_BIT
                inc r10d
                mov dword [rdi + 0x00], r10d
                mov dword [rdi + 0x10], 0
                inc ecx
                jmp .ioa_mask_loop
            .ioa_init_done:
            elseif_arch aarch64
            end
            ret
        end

    // irq_route_ioapic(arg0=gsi, arg1=vector, arg2=flags[bit0=level, bit1=active_low], arg3=dest_lapic_id) -> ret0=OK or ERR_RANGE
    align 4
    contract irq_route_ioapic
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    irq_route_ioapic:
        do
            if_arch x86
                lea r10, [rel ioapic_va]
                mov r10, qword [r10]
                test r10, r10
                jz .ioa_rt_range
                lea r11, [rel ioapic_gsi_base]
                mov eax, dword [r11]
                cmp edi, eax
                jb .ioa_rt_range
                sub edi, eax                            // edi = pin = gsi - gsi_base
                lea r11, [rel ioapic_max_redir]
                cmp edi, dword [r11]
                jae .ioa_rt_range
                cmp esi, 32
                jb .ioa_rt_range
                cmp esi, 254
                ja .ioa_rt_range

                // Compute IOREDTBL low register index = 0x10 + 2*pin
                shl edi, 1
                add edi, IOAPIC_REDTBL_LO

                // Mask low entry while updating high destination field
                mov dword [r10 + 0x00], edi
                mov dword [r10 + 0x10], IOAPIC_MASK_BIT

                // Write IOREDTBL high (reg + 1): bits [31:24] = dest_lapic_id & 0xff
                mov r11d, edi
                inc r11d
                and ecx, 0xff
                shl ecx, 24
                mov dword [r10 + 0x00], r11d
                mov dword [r10 + 0x10], ecx

                // Build IOREDTBL low: fixed delivery, physical dest, unmasked (bit 16 = 0)
                mov eax, esi
                and eax, 0xff
                test edx, 1                             // bit 0 = level-triggered
                jz .ioa_rt_edge
                or eax, IOAPIC_TRIG_LEVEL
            .ioa_rt_edge:
                test edx, 2                             // bit 1 = active-low
                jz .ioa_rt_hi
                or eax, IOAPIC_POL_LOW
            .ioa_rt_hi:
                mov dword [r10 + 0x00], edi
                mov dword [r10 + 0x10], eax
                xor eax, eax                            // err.OK
                ret
            .ioa_rt_range:
                mov rax, err.ERR_RANGE
                ret
            elseif_arch aarch64
                mov x0, err.OK
                ret
            end
        end

    // irq_mask_ioapic(arg0=gsi, arg1=masked) — sets/clears mask bit 16 on an IOAPIC pin (no-op on aarch64)
    align 4
    contract irq_mask_ioapic
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    irq_mask_ioapic:
        do
            if_arch x86
                lea r10, [rel ioapic_va]
                mov r10, qword [r10]
                test r10, r10
                jz .ioa_m_done
                lea r11, [rel ioapic_gsi_base]
                mov eax, dword [r11]
                cmp edi, eax
                jb .ioa_m_done
                sub edi, eax
                lea r11, [rel ioapic_max_redir]
                cmp edi, dword [r11]
                jae .ioa_m_done
                shl edi, 1
                add edi, IOAPIC_REDTBL_LO
                mov dword [r10 + 0x00], edi
                mov eax, dword [r10 + 0x10]
                test esi, esi
                jz .ioa_unmask
                or eax, IOAPIC_MASK_BIT
                jmp .ioa_m_write
            .ioa_unmask:
                and eax, ~IOAPIC_MASK_BIT
            .ioa_m_write:
                mov dword [r10 + 0x00], edi
                mov dword [r10 + 0x10], eax
            .ioa_m_done:
            elseif_arch aarch64
            end
            ret
        end

    // irq_msi_compose(arg0=dest_lapic_id, arg1=vector) -> (ret0=msi_addr, ret1=msi_data)
    align 4
    contract irq_msi_compose
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0, abi.ret1
        clobbers  abi.ret0, abi.ret1, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    irq_msi_compose:
        do
            if_arch x86
                mov eax, edi
                and eax, 0xff
                shl eax, 12
                or eax, MSI_ADDR_BASE_X64
                mov edx, esi
                and edx, 0xff
            elseif_arch aarch64
                mov x0, 0
                mov x1, 0
            end
            ret
        end

    // irq_init_gic_spi(arg0=gicd_va, arg1=bsp_mpidr, arg2=is_gicv2) — configure GICv3/v2 distributor SPI routing (no-op on x86_64)
    align 4
    contract irq_init_gic_spi
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    irq_init_gic_spi:
        do
            if_arch aarch64
                adrp x9, gicd_va
                add x9, x9, (gicd_va & 0xfff)
                str x0, [x9]
                adrp x9, gic_bsp_mpidr
                add x9, x9, (gic_bsp_mpidr & 0xfff)
                str x1, [x9]
                adrp x9, gic_is_v2
                add x9, x9, (gic_is_v2 & 0xfff)
                str w2, [x9]
            elseif_arch x86
            end
            ret
        end

    // irq_enable_spi(arg0=intid, arg1=flags[bit0=edge]) -> ret0=OK or ERR_RANGE
    // Validates 32 <= intid < min(1020, ITLines), sets Group 1 NS, priority 0x80, trigger config, BSP routing, and enables SPI.
    align 4
    contract irq_enable_spi
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    irq_enable_spi:
        do
            if_arch aarch64
                adrp x9, gicd_va
                add x9, x9, (gicd_va & 0xfff)
                ldr x2, [x9]                            // x2 = gicd_va
                cbz x2, .spi_range
                cmp x0, 32
                b.lo .spi_range
                cmp x0, 1020
                b.hs .spi_range
                // Bounds-check against hardware GICD_TYPER.ITLinesNumber
                ldr w9, [x2, 4]
                dmb oshld
                and w9, w9, 0x1f
                add w9, w9, 1
                lsl w9, w9, 5                           // max_intids = (ITLinesNumber + 1) * 32
                cmp w0, w9
                b.hs .spi_range

                // x3 = (intid >> 5) * 4 (word offset), w4 = 1 << (intid & 31)
                lsr x3, x0, 5
                lsl x3, x3, 2
                and w9, w0, 31
                mov w4, 1
                lsl w4, w4, w9

                // 1. Disable SPI while reconfiguring (GICD_ICENABLER +0x180) and wait for GICD_CTLR.RWP (GICv3)
                add x9, x2, 0x180
                str w4, [x9, x3]
                dmb oshst

                adrp x9, gic_is_v2
                add x9, x9, (gic_is_v2 & 0xfff)
                ldr w5, [x9]                            // w5 = is_gicv2
                cbnz w5, .spi_rwp_done
                movz w10, (GICD_RWP_TIMEOUT & 0xffff)
                movk w10, (GICD_RWP_TIMEOUT >> 16), lsl 16
            .spi_wait_rwp:
                ldr w9, [x2, 0]                         // GICD_CTLR
                dmb oshld
                tst w9, (1 << 31)                       // RWP (bit 31)
                b.eq .spi_rwp_done
                subs w10, w10, 1
                b.ne .spi_wait_rwp
            .spi_rwp_done:

                // 2. Group 1 Non-Secure: set bit in GICD_IGROUPR (+0x080) and clear bit in GICD_IGRPMODR (+0xD00, GICv3)
                add x9, x2, 0x080
                ldr w10, [x9, x3]
                dmb oshld
                orr w10, w10, w4
                dmb oshst
                str w10, [x9, x3]

                cbnz w5, .spi_prio
                add x9, x2, 0xd00
                ldr w10, [x9, x3]
                dmb oshld
                bic w10, w10, w4
                dmb oshst
                str w10, [x9, x3]

            .spi_prio:
                // 3. Priority = 0x80 via 32-bit RMW in GICD_IPRIORITYR (+0x400 + (intid & ~3))
                bic x9, x0, 3
                add x9, x9, 0x400
                add x9, x2, x9
                and w10, w0, 3
                lsl w10, w10, 3                         // byte bit shift (0, 8, 16, 24)
                mov w3, 0xff
                lsl w3, w3, w10
                ldr w10, [x9]
                dmb oshld
                bic w10, w10, w3
                and w3, w0, 3
                lsl w3, w3, 3
                mov w4, 0x80
                lsl w4, w4, w3
                orr w10, w10, w4
                dmb oshst
                str w10, [x9]

                // 4. Trigger mode in GICD_ICFGR (+0xC00 + (intid >> 4) * 4): 0b10 edge vs 0b00 level
                lsr x9, x0, 4
                lsl x9, x9, 2
                add x9, x9, 0xc00
                add x9, x2, x9
                and w3, w0, 15
                lsl w3, w3, 1                           // 2-bit field shift (0..30)
                mov w4, 3
                lsl w4, w4, w3
                ldr w10, [x9]
                dmb oshld
                bic w10, w10, w4
                tst x1, 1                               // bit 0 = edge-triggered
                b.eq .spi_icfgr_wr
                mov w4, 2
                lsl w4, w4, w3
                orr w10, w10, w4
            .spi_icfgr_wr:
                dmb oshst
                str w10, [x9]

                // 5. Route SPI to BSP: GICD_IROUTER (+0x6000 + intid*8) on GICv3, GICD_ITARGETSR (+0x800) on GICv2
                cbnz w5, .spi_route_v2
                adrp x9, gic_bsp_mpidr
                add x9, x9, (gic_bsp_mpidr & 0xfff)
                ldr x10, [x9]
                // Keep Aff3[39:32] and Aff2:Aff1:Aff0[23:0] (IRM bit 31 = 0 -> specific PE)
                movz x3, 0xffff
                movk x3, 0x00ff, lsl 16
                movk x3, 0x00ff, lsl 32
                and x10, x10, x3
                mov x9, 0x6000
                add x9, x2, x9
                add x9, x9, x0, lsl 3
                dmb oshst
                str x10, [x9]
                b .spi_enable
            .spi_route_v2:
                bic x9, x0, 3
                add x9, x9, 0x800
                add x9, x2, x9
                and w3, w0, 3
                lsl w3, w3, 3
                mov w4, 0xff
                lsl w4, w4, w3
                ldr w10, [x9]
                dmb oshld
                bic w10, w10, w4
                mov w4, 0x01                            // target CPU0
                lsl w4, w4, w3
                orr w10, w10, w4
                dmb oshst
                str w10, [x9]

            .spi_enable:
                // 6. Enable SPI in GICD_ISENABLER (+0x100 + (intid >> 5) * 4)
                lsr x3, x0, 5
                lsl x3, x3, 2
                and w9, w0, 31
                mov w4, 1
                lsl w4, w4, w9
                add x9, x2, 0x100
                dmb oshst
                str w4, [x9, x3]
                dmb oshst
                mov x0, err.OK
                ret
            .spi_range:
                mov x0, err.ERR_RANGE
                ret
            elseif_arch x86
                xor eax, eax
                ret
            end
        end

    // irq_mask_spi(arg0=intid, arg1=masked) — masks (GICD_ICENABLER) or unmasks (GICD_ISENABLER) an SPI (no-op on x86_64)
    align 4
    contract irq_mask_spi
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    irq_mask_spi:
        do
            if_arch aarch64
                adrp x9, gicd_va
                add x9, x9, (gicd_va & 0xfff)
                ldr x2, [x9]
                cbz x2, .spi_m_done
                cmp x0, 32
                b.lo .spi_m_done
                cmp x0, 1020
                b.hs .spi_m_done
                lsr x9, x0, 5
                lsl x9, x9, 2
                and w10, w0, 31
                mov w0, 1
                lsl w0, w0, w10
                cbz x1, .spi_unmask
                add x10, x2, 0x180                      // GICD_ICENABLER
                b .spi_m_wr
            .spi_unmask:
                add x10, x2, 0x100                      // GICD_ISENABLER
            .spi_m_wr:
                dmb oshst
                str w0, [x10, x9]
                dmb oshst
            .spi_m_done:
            elseif_arch x86
            end
            ret
        end
end
