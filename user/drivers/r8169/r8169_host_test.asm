// user/drivers/r8169/r8169_host_test.asm — Deterministic Native Host MMIO/DMA Simulator Test for r8169_core.asm
// Exercises the EXACT shared hardware engine (`user/drivers/r8169/r8169_core.asm`) across 4 Realtek chip profiles:
//   Suite 0: PCI Vendor/Device table (11 IDs), XID classification & 256B ring alignment enforcement
//   Suite 1: RTL8168H (XID 0x541, 1 GbE, GPHY_OCP, 16-bit IMR/ISR, TPPoll 0x38, Cfg9346 lock order, CRC32 MAR0/MAR4, 70x TX/RX EOR wrap, FCS strip)
//   Suite 2: RTL8125B (XID 0x641, 2.5 GbE, 32-bit IMR0/ISR0, TPPoll 0x90, 2500M PHYstatus, 70x TX/RX wrap, TX v2 csum & RX csum offload validation)
//   Suite 3: RTL8126A (XID 0x649, 5 GbE, 32-bit IMR0/ISR0, TPPoll 0x90, 5000M PHYstatus, RxRES error frame drop & recycle without ring wedge)
//   Suite 4: RTL8168E Legacy (XID 0x2C1, 1 GbE, PHYAR 0x60 MDIO read/write path, 16-bit IMR/ISR, TPPoll 0x38)
//
// Cross-OS standalone executable (zero libc, zero linker):
//   macOS ARM64 (`darwin_a64`): std/macho64_exe.asm (`hdr_minimal_bss` with S_ZEROFILL __DATA,__bss)
//   Linux x86-64 / ARM64 (`sysv_x64`, `aapcs64`): std/elf64_exe.asm (`wx`)

if_abi darwin_a64
    org 0x100000000
    import "std/macho64_exe.asm" as mo_exe
    import "std/abi/darwin.asm" as dsys
else
    org 0x400000
    import "std/elf64_exe.asm" as elf_exe
end

import "l0/errors.asm" as err
import "std/mem.asm" as mem
import "std/hash/crc32.asm" as crc32
import "user/drivers/r8169/r8169_core.asm" as rtl

if_arch x86
    bits 64
end

// ============================================================================
// Simulated Realtek NIC Register File & DMA State
// ============================================================================

struct SimNic, layout=c
    // Configured silicon identity & capabilities
    xid:                 u32                    // +0x00 simulated XID (0x2C1, 0x541, 0x641, 0x649)
    is_8125_class:       u32                    // +0x04 1 if 32-bit IMR0/ISR0 & TPPoll_8125
    mac_lo:              u32                    // +0x08 MAC0 (0x00)
    mac_hi:              u32                    // +0x0C MAC4 (0x04, low 16 bits)
    mar0:                u32                    // +0x10 MAR0 (0x08)
    mar4:                u32                    // +0x14 MAR4 (0x0C)
    tnpds_lo:            u32                    // +0x18 TNPDS low (0x20)
    tnpds_hi:            u32                    // +0x1C TNPDS high (0x24)
    rdsar_lo:            u32                    // +0x20 RDSAR low (0xE4)
    rdsar_hi:            u32                    // +0x24 RDSAR high (0xE8)
    chip_cmd:            u32                    // +0x28 ChipCmd (0x37)
    reset_ticks:         u32                    // +0x2C countdown until CmdReset bit clears
    reset_count:         u32                    // +0x30 number of soft resets observed
    tx_config:           u32                    // +0x34 TxConfig (0x40)
    last_tx_cfg_wr:      u32                    // +0x38 last raw value written to TxConfig
    rx_config:           u32                    // +0x3C RxConfig (0x44)
    cfg9346:             u32                    // +0x40 Cfg9346 (0x50)
    cfg9346_unlocked:    u32                    // +0x44 1 while 0xC0 active
    cfg9346_unlock_cnt:  u32                    // +0x48 unlock count
    cfg9346_lock_cnt:    u32                    // +0x4C lock count
    cfg9346_violations:  u32                    // +0x50 writes to locked regs while locked
    cplus_cmd:           u32                    // +0x54 CPlusCmd (0xE0)
    rx_max_size:         u32                    // +0x58 RxMaxSize (0xDA)
    max_tx_pkt_size:     u32                    // +0x5C MaxTxPacketSize (0xEC)
    intr_mitigate:       u32                    // +0x60 IntrMitigate (0xE2)
    phy_status:          u32                    // +0x64 PHYstatus (0x6C)
    imr_val:             u32                    // +0x68 active IMR (16b or 32b)
    isr_val:             u32                    // +0x6C active ISR (16b or 32b)
    imr16_writes:        u32                    // +0x70 16-bit IMR (0x3C) write count
    imr32_writes:        u32                    // +0x74 32-bit IMR0 (0x38) write count
    tppoll_8168_cnt:     u32                    // +0x78 RTL8168 TPPoll (0x38) write count
    tppoll_8125_cnt:     u32                    // +0x7C RTL8125/8126 TPPoll (0x90) write count
    phyar_reg:           u32                    // +0x80 PHYAR (0x60) latch
    phyar_reads:         u32                    // +0x84 PHYAR read count
    phyar_writes:        u32                    // +0x88 PHYAR write count
    gphy_ocp_reg:        u32                    // +0x8C GPHY_OCP (0xB8) latch
    ocp_reads:           u32                    // +0x90 GPHY_OCP read count
    ocp_writes:          u32                    // +0x94 GPHY_OCP write count
    ocp_a5d4:            u32                    // +0x98 RTL8125/8126 2.5G/5G AN advertise reg
    hw_tx_idx:           u32                    // +0x9C HW DMA TX descriptor cursor (0..63)
    hw_rx_idx:           u32                    // +0xA0 HW DMA RX descriptor cursor (0..63)
    hw_tx_done:          u32                    // +0xA4 total TX frames completed by HW DMA
    eor_mismatch:        u32                    // +0xA8 non-zero if any descriptor EOR bit violated
    last_tx_len:         u32                    // +0xAC byte length of last DMA'd TX frame
    last_tx_opts2:       u32                    // +0xB0 opts2 of last DMA'd TX frame
    dma_sync_cnt:        u32                    // +0xB4 DMA sync callback count
    sleep_cnt:           u32                    // +0xB8 sleep callback count
    clock_ticks:         u64                    // +0xC0 synthetic monotonic clock (ns)
    arena_ptr:           u64                    // +0xC8 back-pointer to SimArena
    phy_regs:            u16[32]                // +0xD0 standard MII PHY register file (64 bytes)
end
assert SimNic.SIZE == 0x110

// Zero-initialized RW BSS Arena (mapped at bss_base, 4 KiB / 16 KiB aligned!)
struct SimArena, layout=c
    rx_ring:        u8[rtl.RTL_RING_BYTES]      // +0x00000 (256B aligned!)
    tx_ring:        u8[rtl.RTL_RING_BYTES]      // +0x00400 (256B aligned!)
    rx_bufs:        u8[rtl.RTL_BUF_POOL_BYTES]  // +0x00800 (64 * 2048B)
    tx_bufs:        u8[rtl.RTL_BUF_POOL_BYTES]  // +0x20800 (64 * 2048B)
    rx_iova:        u64[rtl.RTL_NRX]            // +0x40800
    tx_iova:        u64[rtl.RTL_NTX]            // +0x40A00
    ops:            u8[rtl.RtlOps.SIZE]         // +0x40C00
    rtl_state:      u8[rtl.RtlState.SIZE]       // +0x40C50
    pad_0:          u8[8]                       // +0x40CE8
    sim:            u8[SimNic.SIZE]             // +0x40CF0
    tx_frame_buf:   u8[2048]                    // +0x40E00
    rx_frame_buf:   u8[2048]                    // +0x41600
    cap_tx_buf:     u8[2048]                    // +0x41E00
    fail_buf:       u8[16]                      // +0x42600
end
assert (SimArena.rx_ring & 0xff) == 0
assert (SimArena.tx_ring & 0xff) == 0

BSS_SIZE = SimArena.SIZE
MSG_PASS_LEN = 114
MSG_FAIL_LEN = 31

// ============================================================================
// Executable Container Header (Mach-O 64 with S_ZEROFILL BSS / Linux ELF64 W^X)
// ============================================================================

if_abi darwin_a64
ehdr:
    emit mo_exe.hdr_minimal_bss(entry=_start, base=ehdr, text_end=text_end, file_end=file_end, bss_size=BSS_SIZE, uuid0=0x36313872, uuid1=0x6f685f39, uuid2=0x745f7473, uuid3=0x34367473)
else
ehdr:
    emit elf_exe.wx(entry=_start, text_end=file_end, mem_end=file_end + BSS_SIZE)
end

// ============================================================================
// Contracts
// ============================================================================

contract host_write
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 0
    stack_net 0
end

contract host_exit
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 0
    stack_net 0
end

contract fail_step
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 64
    stack_net 0
end

contract sim_process_tx_dma
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 192
    stack_net 0
end

contract sim_read8
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 64
    stack_net 0
end

contract sim_read16
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 64
    stack_net 0
end

contract sim_read32
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 64
    stack_net 0
end

contract sim_write8
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract sim_write16
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract sim_write32
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 64
    stack_net 0
end

contract sim_sleep_ns
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 0
    stack_net 0
end

contract sim_clock_ns
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 0
    stack_net 0
end

contract sim_dma_sync
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 0
    stack_net 0
end

contract sim_barrier
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 0
    stack_net 0
end

contract sim_setup_chip
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 192
    stack_net 0
end

contract sim_inject_rx
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 192
    stack_net 0
end

contract sim_inject_rx_raw
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 64
    stack_net 0
end

contract fill_pattern
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 0
    stack_net 0
end

contract test_ids_and_xid
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 768
    stack_net 0
end

contract test_rtl8168h
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 960
    stack_net 0
end

contract test_rtl8125b
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 960
    stack_net 0
end

contract test_rtl8126a
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 960
    stack_net 0
end

contract test_rtl8168e_legacy
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 960
    stack_net 0
end

contract run_all_tests
    inputs    none
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 1152
    stack_net 0
end

// ============================================================================
// Entry Point & Minimal Host Syscalls (Darwin ARM64 / Linux x86-64 & ARM64)
// ============================================================================

align 4
_start:
if_abi darwin_a64
    bl run_all_tests
    b host_exit
elseif_arch aarch64
    mov x9, sp
    and x9, x9, -16
    mov sp, x9
    bl run_all_tests
    b host_exit
else
    and rsp, -16
    call run_all_tests
    mov rdi, rax
    call host_exit
end

align 4
host_write:
if_abi darwin_a64
    mov x16, dsys.SYS_WRITE
    svc 0x80
    ret
elseif_arch aarch64
    mov x8, 64                                  // Linux aarch64 SYS_WRITE
    svc 0
    ret
else
    mov eax, 1                                  // Linux x86_64 SYS_WRITE
    syscall
    ret
end

align 4
host_exit:
if_abi darwin_a64
    mov x16, dsys.SYS_EXIT
    svc 0x80
    ret
elseif_arch aarch64
    mov x8, 94                                  // Linux aarch64 SYS_EXIT_GROUP
    svc 0
    ret
else
    mov eax, 231                                // Linux x86_64 SYS_EXIT_GROUP
    syscall
    ret
end

// fail_step(arg0=u32 step_id 0..999) — prints failing step number to stderr and exits 1
align 4
fail_step:
    do
        let code_s @ abi.s0
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, align 16
            code_s := a0
            a0 = 2
            addr @a1, msg_fail
            a2 = MSG_FAIL_LEN
            invoke host_write

            // Format 3-digit decimal code into arena.fail_buf
            addr @t0, bss_base
            movi @t1, SimArena.fail_buf
            t0 += t1

            // Hundreds digit
            t1 = 0
            while code_s >=u 100 do
                code_s -= 100
                t1 += 1
            end
            t1 += '0'
            mem8[t0 + 0] = t1

            // Tens digit
            t1 = 0
            while code_s >=u 10 do
                code_s -= 10
                t1 += 1
            end
            t1 += '0'
            mem8[t0 + 1] = t1

            // Ones digit
            code_s += '0'
            mem8[t0 + 2] = code_s
            t1 = 10
            mem8[t0 + 3] = t1

            a0 = 2
            a1 := t0
            a2 = 4
            invoke host_write

            a0 = 1
            invoke host_exit
        end
        ret
    end

// ============================================================================
// Simulated Realtek MMIO + C+ DMA Hardware Engine
// ============================================================================

// sim_process_tx_dma(arg0=sim*) — executes hardware TX C+ DMA ring processing on TPPoll doorbell
align 4
sim_process_tx_dma:
    do
        let sim_s @ abi.s0, arena_s @ abi.s1, idx_s @ abi.s2, desc_s @ abi.s3, opts1_s @ abi.s4, flen_s @ abi.s5
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
            sim_s := a0
            arena_s = mem64[sim_s + SimNic.arena_ptr]

            // Process all hardware-owned TX descriptors starting at hw_tx_idx
            a2 = rtl.RTL_NTX
            while a2 ~= 0 do
                idx_s:32 = mem32[sim_s + SimNic.hw_tx_idx]
                idx_s &= rtl.RTL_RING_MASK
                desc_s := arena_s
                movi @t0, SimArena.tx_ring
                desc_s += t0
                t0 := idx_s
                t0 <<= 4
                desc_s += t0

                opts1_s:32 = mem32[desc_s + rtl.RtlDesc.opts1]
                movi @t0, rtl.DESC_OWN
                t0 &= opts1_s
                if t0 == 0 then
                    break
                end

                // Check EOR invariant: MUST be set iff idx_s == 63
                movi @t0, rtl.DESC_EOR
                t0 &= opts1_s
                if idx_s == rtl.RTL_RING_MASK then
                    if t0 == 0 then
                        t1 = 1
                        mem32[sim_s + SimNic.eor_mismatch] = t1:32
                    end
                else
                    if t0 ~= 0 then
                        t1 = 1
                        mem32[sim_s + SimNic.eor_mismatch] = t1:32
                    end
                end

                // Verify descriptor DMA addr matches tx_iova[idx_s]
                t0 := arena_s
                movi @t1, SimArena.tx_iova
                t0 += t1
                t0 = mem64[t0 + idx_s * 8]
                t1 = mem64[desc_s + rtl.RtlDesc.addr]
                if t0 ~= t1 then
                    t1 = 2
                    mem32[sim_s + SimNic.eor_mismatch] = t1:32
                end

                // Capture TX metadata & payload into arena.cap_tx_buf
                flen_s := opts1_s
                flen_s &= rtl.DESC_RX_LEN_MASK
                mem32[sim_s + SimNic.last_tx_len] = flen_s:32
                t0:32 = mem32[desc_s + rtl.RtlDesc.opts2]
                mem32[sim_s + SimNic.last_tx_opts2] = t0:32

                if flen_s <=u 2048 then
                    a0 := arena_s
                    movi @t0, SimArena.cap_tx_buf
                    a0 += t0
                    a1 := arena_s
                    movi @t0, SimArena.tx_bufs
                    a1 += t0
                    t0 := idx_s
                    t0 <<= 11
                    a1 += t0
                    a2 := flen_s
                    invoke mem.copy
                end

                // Clear OWN bit (preserve EOR if slot 63)
                movi @t0, 0x7fffffff
                opts1_s &= t0
                mem32[desc_s + rtl.RtlDesc.opts1] = opts1_s:32

                // Raise TX_OK in ISR & advance hw_tx_idx
                t0:32 = mem32[sim_s + SimNic.isr_val]
                t0 |= rtl.IRQ_TX_OK
                mem32[sim_s + SimNic.isr_val] = t0:32

                t0:32 = mem32[sim_s + SimNic.hw_tx_done]
                t0 += 1
                mem32[sim_s + SimNic.hw_tx_done] = t0:32

                idx_s += 1
                idx_s &= rtl.RTL_RING_MASK
                mem32[sim_s + SimNic.hw_tx_idx] = idx_s:32

                // Re-loop up to RTL_NTX times
                a2 = rtl.RTL_NTX
                t0:32 = mem32[sim_s + SimNic.hw_tx_done]
                if t0 >=u 256 then
                    break
                end
            end
        end
        ret
    end

align 4
sim_read8:
    do
        let sim @ abi.arg0, off @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
        if off == rtl.REG_CHIP_CMD then
            t0:32 = mem32[sim + SimNic.reset_ticks]
            if t0 ~= 0 then
                t0 -= 1
                mem32[sim + SimNic.reset_ticks] = t0:32
                if t0 == 0 then
                    t1:32 = mem32[sim + SimNic.chip_cmd]
                    movi @t0, 0xef              // clear CMD_RESET
                    t1 &= t0
                    mem32[sim + SimNic.chip_cmd] = t1:32
                end
            end
            r0:32 = mem32[sim + SimNic.chip_cmd]
            r0 &= 0xff
            ret
        elseif off == rtl.REG_CFG9346 then
            r0:32 = mem32[sim + SimNic.cfg9346]
            r0 &= 0xff
            ret
        elseif off == rtl.REG_PHY_STATUS then
            r0:32 = mem32[sim + SimNic.phy_status]
            r0 &= 0xff
            ret
        elseif off == rtl.REG_MAX_TX_PKT_SIZE then
            r0:32 = mem32[sim + SimNic.max_tx_pkt_size]
            r0 &= 0xff
            ret
        end
        r0 = 0
        ret
    end

align 4
sim_read16:
    do
        let sim @ abi.arg0, off @ abi.arg1, r0 @ abi.ret0
        if off == rtl.REG_MAC4 then
            r0:32 = mem32[sim + SimNic.mac_hi]
            r0 &= 0xffff
            ret
        elseif off == rtl.REG_IMR_8168 then
            r0:32 = mem32[sim + SimNic.imr_val]
            r0 &= 0xffff
            ret
        elseif off == rtl.REG_ISR_8168 then
            r0:32 = mem32[sim + SimNic.isr_val]
            r0 &= 0xffff
            ret
        elseif off == rtl.REG_CPLUS_CMD then
            r0:32 = mem32[sim + SimNic.cplus_cmd]
            r0 &= 0xffff
            ret
        elseif off == rtl.REG_RX_MAX_SIZE then
            r0:32 = mem32[sim + SimNic.rx_max_size]
            r0 &= 0xffff
            ret
        elseif off == rtl.REG_INTR_MITIGATE then
            r0:32 = mem32[sim + SimNic.intr_mitigate]
            r0 &= 0xffff
            ret
        end
        r0 = 0
        ret
    end

align 4
sim_read32:
    do
        let sim @ abi.arg0, off @ abi.arg1, r0 @ abi.ret0
        if off == rtl.REG_MAC0 then
            r0:32 = mem32[sim + SimNic.mac_lo]
            ret
        elseif off == rtl.REG_MAR0 then
            r0:32 = mem32[sim + SimNic.mar0]
            ret
        elseif off == rtl.REG_MAR4 then
            r0:32 = mem32[sim + SimNic.mar4]
            ret
        elseif off == rtl.REG_TNPDS_LO then
            r0:32 = mem32[sim + SimNic.tnpds_lo]
            ret
        elseif off == rtl.REG_TNPDS_HI then
            r0:32 = mem32[sim + SimNic.tnpds_hi]
            ret
        elseif off == rtl.REG_IMR0_8125 then
            r0:32 = mem32[sim + SimNic.imr_val]
            ret
        elseif off == rtl.REG_ISR0_8125 then
            r0:32 = mem32[sim + SimNic.isr_val]
            ret
        elseif off == rtl.REG_TX_CONFIG then
            r0:32 = mem32[sim + SimNic.tx_config]
            ret
        elseif off == rtl.REG_RX_CONFIG then
            r0:32 = mem32[sim + SimNic.rx_config]
            ret
        elseif off == rtl.REG_PHYAR then
            r0:32 = mem32[sim + SimNic.phyar_reg]
            ret
        elseif off == rtl.REG_PHY_STATUS then
            r0:32 = mem32[sim + SimNic.phy_status]
            ret
        elseif off == rtl.REG_GPHY_OCP then
            r0:32 = mem32[sim + SimNic.gphy_ocp_reg]
            ret
        elseif off == rtl.REG_RDSAR_LO then
            r0:32 = mem32[sim + SimNic.rdsar_lo]
            ret
        elseif off == rtl.REG_RDSAR_HI then
            r0:32 = mem32[sim + SimNic.rdsar_hi]
            ret
        end
        r0 = 0
        ret
    end

align 4
sim_write8:
    do
        let sim_s @ abi.s0
        let sim @ abi.arg0, off @ abi.arg1, val @ abi.arg2, t0 @ abi.t0

        frame save abi.lr, abi.s0, align 16
            sim_s := sim
            val &= 0xff
            if off == rtl.REG_CHIP_CMD then
                mem32[sim_s + SimNic.chip_cmd] = val:32
                t0 := val
                t0 &= rtl.CMD_RESET
                if t0 ~= 0 then
                    t0 = 2
                    mem32[sim_s + SimNic.reset_ticks] = t0:32
                    t0:32 = mem32[sim_s + SimNic.reset_count]
                    t0 += 1
                    mem32[sim_s + SimNic.reset_count] = t0:32
                end
            elseif off == rtl.REG_CFG9346 then
                mem32[sim_s + SimNic.cfg9346] = val:32
                if val == rtl.CFG9346_UNLOCK then
                    t0 = 1
                    mem32[sim_s + SimNic.cfg9346_unlocked] = t0:32
                    t0:32 = mem32[sim_s + SimNic.cfg9346_unlock_cnt]
                    t0 += 1
                    mem32[sim_s + SimNic.cfg9346_unlock_cnt] = t0:32
                elseif val == rtl.CFG9346_LOCK then
                    t0 = 0
                    mem32[sim_s + SimNic.cfg9346_unlocked] = t0:32
                    t0:32 = mem32[sim_s + SimNic.cfg9346_lock_cnt]
                    t0 += 1
                    mem32[sim_s + SimNic.cfg9346_lock_cnt] = t0:32
                end
            elseif off == rtl.REG_MAX_TX_PKT_SIZE then
                t0:32 = mem32[sim_s + SimNic.cfg9346_unlocked]
                if t0 == 0 then
                    t0:32 = mem32[sim_s + SimNic.cfg9346_violations]
                    t0 += 1
                    mem32[sim_s + SimNic.cfg9346_violations] = t0:32
                end
                mem32[sim_s + SimNic.max_tx_pkt_size] = val:32
            elseif off == rtl.REG_TPPOLL then
                t0:32 = mem32[sim_s + SimNic.tppoll_8168_cnt]
                t0 += 1
                mem32[sim_s + SimNic.tppoll_8168_cnt] = t0:32
                t0 := val
                t0 &= rtl.TPPOLL_NPQ_8168
                if t0 ~= 0 then
                    sim := sim_s
                    invoke sim_process_tx_dma
                end
            end
        end
        ret
    end

align 4
sim_write16:
    do
        let sim_s @ abi.s0
        let sim @ abi.arg0, off @ abi.arg1, val @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, align 16
            sim_s := sim
            val &= 0xffff
            if off == rtl.REG_IMR_8168 then
                mem32[sim_s + SimNic.imr_val] = val:32
                t0:32 = mem32[sim_s + SimNic.imr16_writes]
                t0 += 1
                mem32[sim_s + SimNic.imr16_writes] = t0:32
            elseif off == rtl.REG_ISR_8168 then
                // W1C clear
                t0:32 = mem32[sim_s + SimNic.isr_val]
                t1 := val
                t1:32 = ~t1:32
                t0 &= t1
                mem32[sim_s + SimNic.isr_val] = t0:32
            elseif off == rtl.REG_CPLUS_CMD then
                t0:32 = mem32[sim_s + SimNic.cfg9346_unlocked]
                if t0 == 0 then
                    t0:32 = mem32[sim_s + SimNic.cfg9346_violations]
                    t0 += 1
                    mem32[sim_s + SimNic.cfg9346_violations] = t0:32
                end
                mem32[sim_s + SimNic.cplus_cmd] = val:32
            elseif off == rtl.REG_RX_MAX_SIZE then
                t0:32 = mem32[sim_s + SimNic.cfg9346_unlocked]
                if t0 == 0 then
                    t0:32 = mem32[sim_s + SimNic.cfg9346_violations]
                    t0 += 1
                    mem32[sim_s + SimNic.cfg9346_violations] = t0:32
                end
                mem32[sim_s + SimNic.rx_max_size] = val:32
            elseif off == rtl.REG_INTR_MITIGATE then
                mem32[sim_s + SimNic.intr_mitigate] = val:32
            elseif off == rtl.REG_TPPOLL_8125 then
                t0:32 = mem32[sim_s + SimNic.tppoll_8125_cnt]
                t0 += 1
                mem32[sim_s + SimNic.tppoll_8125_cnt] = t0:32
                t0 := val
                t0 &= rtl.TPPOLL_NPQ_8125
                if t0 ~= 0 then
                    sim := sim_s
                    invoke sim_process_tx_dma
                end
            end
        end
        ret
    end

align 4
sim_write32:
    do
        let sim @ abi.arg0, off @ abi.arg1, val @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1

        movi @t0, 0xffffffff
        val &= t0
        if off == rtl.REG_MAR0 then
            mem32[sim + SimNic.mar0] = val:32
            ret
        elseif off == rtl.REG_MAR4 then
            mem32[sim + SimNic.mar4] = val:32
            ret
        elseif off == rtl.REG_TNPDS_LO then
            t0:32 = mem32[sim + SimNic.cfg9346_unlocked]
            if t0 == 0 then
                t0:32 = mem32[sim + SimNic.cfg9346_violations]
                t0 += 1
                mem32[sim + SimNic.cfg9346_violations] = t0:32
            end
            mem32[sim + SimNic.tnpds_lo] = val:32
            ret
        elseif off == rtl.REG_TNPDS_HI then
            t0:32 = mem32[sim + SimNic.cfg9346_unlocked]
            if t0 == 0 then
                t0:32 = mem32[sim + SimNic.cfg9346_violations]
                t0 += 1
                mem32[sim + SimNic.cfg9346_violations] = t0:32
            end
            mem32[sim + SimNic.tnpds_hi] = val:32
            ret
        elseif off == rtl.REG_RDSAR_LO then
            t0:32 = mem32[sim + SimNic.cfg9346_unlocked]
            if t0 == 0 then
                t0:32 = mem32[sim + SimNic.cfg9346_violations]
                t0 += 1
                mem32[sim + SimNic.cfg9346_violations] = t0:32
            end
            mem32[sim + SimNic.rdsar_lo] = val:32
            ret
        elseif off == rtl.REG_RDSAR_HI then
            t0:32 = mem32[sim + SimNic.cfg9346_unlocked]
            if t0 == 0 then
                t0:32 = mem32[sim + SimNic.cfg9346_violations]
                t0 += 1
                mem32[sim + SimNic.cfg9346_violations] = t0:32
            end
            mem32[sim + SimNic.rdsar_hi] = val:32
            ret
        elseif off == rtl.REG_IMR0_8125 then
            mem32[sim + SimNic.imr_val] = val:32
            t0:32 = mem32[sim + SimNic.imr32_writes]
            t0 += 1
            mem32[sim + SimNic.imr32_writes] = t0:32
            ret
        elseif off == rtl.REG_ISR0_8125 then
            t0:32 = mem32[sim + SimNic.isr_val]
            t1 := val
            t1:32 = ~t1:32
            t0 &= t1
            mem32[sim + SimNic.isr_val] = t0:32
            ret
        elseif off == rtl.REG_TX_CONFIG then
            mem32[sim + SimNic.last_tx_cfg_wr] = val:32
            // Real silicon preserves read-only XID bits while latching writable TX config bits
            t0:32 = mem32[sim + SimNic.xid]
            t0 <<= rtl.XID_SHIFT
            movi @t1, rtl.TX_CONFIG_INIT
            t1 &= val
            t0 |= t1
            mem32[sim + SimNic.tx_config] = t0:32
            ret
        elseif off == rtl.REG_RX_CONFIG then
            mem32[sim + SimNic.rx_config] = val:32
            ret
        elseif off == rtl.REG_PHYAR then
            // Legacy PHYAR (0x60): bit 31 = 1 write (clears bit 31 on done), bit 31 = 0 read (sets bit 31 on done)
            t0 := val
            t0 >>= 16
            t0 &= 0x1f
            movi @t1, rtl.PHYAR_WRITE_FLAG
            t1 &= val
            if t1 ~= 0 then
                // PHYAR write
                t1:32 = mem32[sim + SimNic.phyar_writes]
                t1 += 1
                mem32[sim + SimNic.phyar_writes] = t1:32
                t1 := sim
                t1 += SimNic.phy_regs
                mem16[t1 + t0 * 2] = val
                movi @t1, 0x7fffffff
                val &= t1
                mem32[sim + SimNic.phyar_reg] = val:32
            else
                // PHYAR read
                t1:32 = mem32[sim + SimNic.phyar_reads]
                t1 += 1
                mem32[sim + SimNic.phyar_reads] = t1:32
                t1 := sim
                t1 += SimNic.phy_regs
                t0 = mem16[t1 + t0 * 2]
                movi @t1, rtl.PHYAR_WRITE_FLAG
                t0 |= t1
                mem32[sim + SimNic.phyar_reg] = t0:32
            end
            ret
        elseif off == rtl.REG_GPHY_OCP then
            // GPHY_OCP (0xB8): ocp_addr = (val >> 15) & 0xFFFE
            t0 := val
            t0 >>= 15
            movi @t1, 0xfffe
            t0 &= t1
            movi @t1, rtl.GPHY_OCP_WRITE_FLAG
            t1 &= val
            if t1 ~= 0 then
                // OCP write
                t1:32 = mem32[sim + SimNic.ocp_writes]
                t1 += 1
                mem32[sim + SimNic.ocp_writes] = t1:32
                movi @t1, rtl.GPHY_OCP_AN_10G_CTRL
                if t0 == t1 then
                    t1 := val
                    t1 &= 0xffff
                    mem32[sim + SimNic.ocp_a5d4] = t1:32
                else
                    movi @t1, rtl.GPHY_OCP_MII_BASE
                    if t0 >=u t1 then
                        t0 -= t1
                        t0 >>= 1
                        if t0 <u 32 then
                            t1 := sim
                            t1 += SimNic.phy_regs
                            mem16[t1 + t0 * 2] = val
                        end
                    end
                end
                movi @t1, 0x7fffffff
                val &= t1
                mem32[sim + SimNic.gphy_ocp_reg] = val:32
            else
                // OCP read
                t1:32 = mem32[sim + SimNic.ocp_reads]
                t1 += 1
                mem32[sim + SimNic.ocp_reads] = t1:32
                movi @t1, rtl.GPHY_OCP_AN_10G_CTRL
                if t0 == t1 then
                    t0:32 = mem32[sim + SimNic.ocp_a5d4]
                else
                    movi @t1, rtl.GPHY_OCP_MII_BASE
                    if t0 >=u t1 then
                        t0 -= t1
                        t0 >>= 1
                        if t0 <u 32 then
                            t1 := sim
                            t1 += SimNic.phy_regs
                            t0 = mem16[t1 + t0 * 2]
                        else
                            t0 = 0
                        end
                    else
                        t0 = 0
                    end
                end
                t0 &= 0xffff
                movi @t1, rtl.GPHY_OCP_WRITE_FLAG
                t0 |= t1
                mem32[sim + SimNic.gphy_ocp_reg] = t0:32
            end
            ret
        end
        ret
    end

align 4
sim_sleep_ns:
    do
        let sim @ abi.arg0, dt @ abi.arg1, t0 @ abi.t0
        t0 = mem64[sim + SimNic.clock_ticks]
        t0 += dt
        mem64[sim + SimNic.clock_ticks] = t0
        t0:32 = mem32[sim + SimNic.sleep_cnt]
        t0 += 1
        mem32[sim + SimNic.sleep_cnt] = t0:32
        ret
    end

align 4
sim_clock_ns:
    do
        let sim @ abi.arg0, r0 @ abi.ret0
        r0 = mem64[sim + SimNic.clock_ticks]
        ret
    end

align 4
sim_dma_sync:
    do
        let sim @ abi.arg0, t0 @ abi.t0
        t0:32 = mem32[sim + SimNic.dma_sync_cnt]
        t0 += 1
        mem32[sim + SimNic.dma_sync_cnt] = t0:32
        ret
    end

align 4
sim_barrier:
    do
        ret
    end

// ============================================================================
// Simulator Setup & RX Packet Injection Helpers
// ============================================================================

// sim_setup_chip(arg0=arena*, arg1=xid, arg2=mac_lo, arg3=mac_hi, arg4=phy_status)
align 4
sim_setup_chip:
    do
        let arena_s @ abi.s0, xid_s @ abi.s1, mlo_s @ abi.s2, mhi_s @ abi.s3, pst_s @ abi.s4, i_s @ abi.s5
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
            arena_s := a0
            xid_s := a1
            mlo_s := a2
            mhi_s := a3
            pst_s := a4

            // Zero entire SimArena
            a0 := arena_s
            movi @a1, SimArena.SIZE
            invoke mem.zero

            // Populate RtlOps vtable with PIC addresses
            t0 := arena_s
            movi @t1, SimArena.ops
            t0 += t1
            addr @t1, sim_read8
            mem64[t0 + rtl.RtlOps.read8] = t1
            addr @t1, sim_read16
            mem64[t0 + rtl.RtlOps.read16] = t1
            addr @t1, sim_read32
            mem64[t0 + rtl.RtlOps.read32] = t1
            addr @t1, sim_write8
            mem64[t0 + rtl.RtlOps.write8] = t1
            addr @t1, sim_write16
            mem64[t0 + rtl.RtlOps.write16] = t1
            addr @t1, sim_write32
            mem64[t0 + rtl.RtlOps.write32] = t1
            addr @t1, sim_sleep_ns
            mem64[t0 + rtl.RtlOps.sleep_ns] = t1
            addr @t1, sim_clock_ns
            mem64[t0 + rtl.RtlOps.clock_ns] = t1
            addr @t1, sim_dma_sync
            mem64[t0 + rtl.RtlOps.dma_sync] = t1
            addr @t1, sim_barrier
            mem64[t0 + rtl.RtlOps.barrier] = t1

            // Populate per-slot synthetic IOVAs (identity + high base 0x0000_0001_2000_0000 to verify 64-bit RDSAR/TNPDS!)
            i_s = 0
            while i_s <u rtl.RTL_NRX do
                t0 := arena_s
                movi @t1, SimArena.rx_iova
                t0 += t1
                movi @t1, 0x120100000
                a0 := i_s
                a0 <<= 11
                t1 += a0
                mem64[t0 + i_s * 8] = t1

                t0 := arena_s
                movi @t1, SimArena.tx_iova
                t0 += t1
                movi @t1, 0x120200000
                t1 += a0
                mem64[t0 + i_s * 8] = t1
                i_s += 1
            end

            // Populate SimNic initial silicon state
            t0 := arena_s
            movi @t1, SimArena.sim
            t0 += t1
            mem64[t0 + SimNic.arena_ptr] = arena_s
            mem32[t0 + SimNic.xid] = xid_s:32
            t1 := xid_s
            t1 <<= rtl.XID_SHIFT
            mem32[t0 + SimNic.tx_config] = t1:32
            mem32[t0 + SimNic.mac_lo] = mlo_s:32
            mem32[t0 + SimNic.mac_hi] = mhi_s:32
            mem32[t0 + SimNic.phy_status] = pst_s:32
            // Start PHY in power-down (BMCR_PDOWN) so init_device MUST clear it!
            t1 = rtl.BMCR_PDOWN
            mem16[t0 + SimNic.phy_regs + rtl.MII_REG_BMCR * 2] = t1
            t1 = 0x796d
            mem16[t0 + SimNic.phy_regs + rtl.MII_REG_BMSR * 2] = t1
            // Start with stale ISR bits to prove init clears them
            t1 = 0x00ff
            mem32[t0 + SimNic.isr_val] = t1:32
            if xid_s >=u rtl.XID_8125_MIN then
                t1 = 1
                mem32[t0 + SimNic.is_8125_class] = t1:32
            end

            // Populate RtlState pointing at SimArena rings, buffers, IOVAs, and SimNic
            t0 := arena_s
            movi @t1, SimArena.rtl_state
            t0 += t1

            a0 := arena_s
            movi @t1, SimArena.ops
            a0 += t1
            mem64[t0 + rtl.RtlState.ops] = a0

            a0 := arena_s
            movi @t1, SimArena.sim
            a0 += t1
            mem64[t0 + rtl.RtlState.io_ctx] = a0

            a0 := arena_s
            movi @t1, SimArena.rx_ring
            a0 += t1
            mem64[t0 + rtl.RtlState.rx_ring_va] = a0
            movi @a0, 0x120000100               // 64-bit, 256-byte aligned!
            mem64[t0 + rtl.RtlState.rx_ring_iova] = a0

            a0 := arena_s
            movi @t1, SimArena.tx_ring
            a0 += t1
            mem64[t0 + rtl.RtlState.tx_ring_va] = a0
            movi @a0, 0x120000800               // 64-bit, 256-byte aligned!
            mem64[t0 + rtl.RtlState.tx_ring_iova] = a0

            a0 := arena_s
            movi @t1, SimArena.rx_bufs
            a0 += t1
            mem64[t0 + rtl.RtlState.rx_buf_va] = a0

            a0 := arena_s
            movi @t1, SimArena.tx_bufs
            a0 += t1
            mem64[t0 + rtl.RtlState.tx_buf_va] = a0

            a0 := arena_s
            movi @t1, SimArena.rx_iova
            a0 += t1
            mem64[t0 + rtl.RtlState.rx_buf_iova_ptr] = a0

            a0 := arena_s
            movi @t1, SimArena.tx_iova
            a0 += t1
            mem64[t0 + rtl.RtlState.tx_buf_iova_ptr] = a0
        end
        ret
    end

// sim_inject_rx(arg0=arena*, arg1=payload_ptr, arg2=payload_len, arg3=csum_opts1_bits) -> ret0=err
// Appends 4-byte FCS, writes payload to rx_bufs[hw_rx_idx], clears DESC_OWN with FS|LS|csum|(len+4).
align 4
sim_inject_rx:
    do
        let arena_s @ abi.s0, sim_s @ abi.s1, idx_s @ abi.s2, desc_s @ abi.s3, plen_s @ abi.s4, csum_s @ abi.s5
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(src_p: u64), align 16
            arena_s := a0
            mem64[stack + frame.src_p] = a1
            plen_s := a2
            csum_s := a3

            sim_s := arena_s
            movi @t0, SimArena.sim
            sim_s += t0

            idx_s:32 = mem32[sim_s + SimNic.hw_rx_idx]
            idx_s &= rtl.RTL_RING_MASK
            desc_s := arena_s
            movi @t0, SimArena.rx_ring
            desc_s += t0
            t0 := idx_s
            t0 <<= 4
            desc_s += t0

            // Must be owned by NIC and have valid EOR invariant
            t0:32 = mem32[desc_s + rtl.RtlDesc.opts1]
            movi @t1, rtl.DESC_OWN
            t1 &= t0
            if t1 == 0 then
                r0 = err.ERR_BUSY
                goto .done
            end
            movi @t1, rtl.DESC_EOR
            t1 &= t0
            if idx_s == rtl.RTL_RING_MASK then
                if t1 == 0 then
                    r0 = err.ERR_FAULT
                    goto .done
                end
            else
                if t1 ~= 0 then
                    r0 = err.ERR_FAULT
                    goto .done
                end
            end

            // Copy payload + 4-byte FCS into rx_bufs[idx_s]
            a0 := arena_s
            movi @t0, SimArena.rx_bufs
            a0 += t0
            t0 := idx_s
            t0 <<= 11
            a0 += t0
            a1 = mem64[stack + frame.src_p]
            a2 := plen_s
            invoke mem.copy

            t0 := arena_s
            movi @t1, SimArena.rx_bufs
            t0 += t1
            t1 := idx_s
            t1 <<= 11
            t0 += t1
            t0 += plen_s
            movi @t1, 0xefbeadde                // 4-byte Ethernet FCS
            mem32[t0] = t1:32

            // Complete descriptor (clear OWN, set FS|LS|csum|(EOR if 63)|(plen+4))
            movi @t0, rtl.DESC_FS_LS
            t0 |= csum_s
            t1 := plen_s
            t1 += rtl.RTL_FCS_BYTES
            t0 |= t1
            if idx_s == rtl.RTL_RING_MASK then
                movi @t1, rtl.DESC_EOR
                t0 |= t1
            end
            mem32[desc_s + rtl.RtlDesc.opts1] = t0:32

            // Raise RX_OK in ISR & advance hw_rx_idx
            t0:32 = mem32[sim_s + SimNic.isr_val]
            t0 |= rtl.IRQ_RX_OK
            mem32[sim_s + SimNic.isr_val] = t0:32

            idx_s += 1
            idx_s &= rtl.RTL_RING_MASK
            mem32[sim_s + SimNic.hw_rx_idx] = idx_s:32
            r0 = err.OK
        .done:
        end
        ret
    end

// sim_inject_rx_raw(arg0=arena*, arg1=raw_opts1_without_own, arg2=raw_len) -> ret0=err
// Injects an error / fragmented / runt RX descriptor to test drop & recycle resilience.
align 4
sim_inject_rx_raw:
    do
        let arena @ abi.arg0, opts_fl @ abi.arg1, rlen @ abi.arg2
        let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1, a3 @ abi.arg3, a4 @ abi.arg4

        t0 := arena
        movi @t1, SimArena.sim
        t0 += t1
        a3:32 = mem32[t0 + SimNic.hw_rx_idx]
        a3 &= rtl.RTL_RING_MASK

        t1 := arena
        movi @a4, SimArena.rx_ring
        t1 += a4
        a4 := a3
        a4 <<= 4
        t1 += a4

        // Must be owned by NIC
        a4:32 = mem32[t1 + rtl.RtlDesc.opts1]
        movi @r0, rtl.DESC_OWN
        a4 &= r0
        if a4 == 0 then
            r0 = err.ERR_BUSY
            ret
        end

        a4 := opts_fl
        a4 |= rlen
        if a3 == rtl.RTL_RING_MASK then
            movi @r0, rtl.DESC_EOR
            a4 |= r0
        end
        mem32[t1 + rtl.RtlDesc.opts1] = a4:32

        a3 += 1
        a3 &= rtl.RTL_RING_MASK
        mem32[t0 + SimNic.hw_rx_idx] = a3:32
        r0 = err.OK
        ret
    end

// fill_pattern(arg0=buf*, arg1=len, arg2=seed)
align 4
fill_pattern:
    do
        let buf @ abi.arg0, len @ abi.arg1, seed @ abi.arg2, t0 @ abi.t0
        t0 = 0
        while t0 <u len do
            seed += 13
            mem8[buf + t0] = seed
            t0 += 1
        end
        ret
    end

// ============================================================================
// Suite 0: PCI Device Table, XID Classification & Alignment Gate
// ============================================================================

align 4
test_ids_and_xid:
    do
        let arena_s @ abi.s0, i_s @ abi.s1
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
        let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, align 16
            arena_s := a0

            // Check all 11 supported Realtek PCI device IDs
            i_s = 0
            while i_s <u 11 do
                addr @t0, supported_devs
                movi @a0, rtl.PCI_VENDOR_REALTEK
                a1 = mem16[t0 + i_s * 2]
                invoke rtl.is_supported_device
                if r0 ~= 1 then
                    a0 = 1
                    invoke fail_step
                end
                i_s += 1
            end

            // Reject non-Realtek vendor & unsupported device
            movi @a0, 0x8086
            movi @a1, 0x8168
            invoke rtl.is_supported_device
            if r0 ~= 0 then
                a0 = 2
                invoke fail_step
            end
            movi @a0, rtl.PCI_VENDOR_REALTEK
            movi @a1, 0x9999
            invoke rtl.is_supported_device
            if r0 ~= 0 then
                a0 = 3
                invoke fail_step
            end

            // Verify XID classification across all 4 generations + hot-unplug 0xFFFFFFFF
            movi @a0, (0x2c1 << 20)
            invoke rtl.classify_xid
            if r0 ~= rtl.RTL_GEN_8168_LEGACY then
                a0 = 4
                invoke fail_step
            end
            movi @t0, 0x2c1
            if r1 ~= t0 then
                a0 = 5
                invoke fail_step
            end

            movi @a0, (0x541 << 20)
            invoke rtl.classify_xid
            if r0 ~= rtl.RTL_GEN_8168_OCP then
                a0 = 6
                invoke fail_step
            end

            movi @a0, (0x609 << 20)
            invoke rtl.classify_xid
            if r0 ~= rtl.RTL_GEN_8125 then
                a0 = 7
                invoke fail_step
            end

            movi @a0, (0x641 << 20)
            invoke rtl.classify_xid
            if r0 ~= rtl.RTL_GEN_8125 then
                a0 = 8
                invoke fail_step
            end

            movi @a0, (0x688 << 20)
            invoke rtl.classify_xid
            if r0 ~= rtl.RTL_GEN_8125 then
                a0 = 9
                invoke fail_step
            end

            movi @a0, (0x649 << 20)
            invoke rtl.classify_xid
            if r0 ~= rtl.RTL_GEN_8126 then
                a0 = 10
                invoke fail_step
            end

            movi @a0, (0x64a << 20)
            invoke rtl.classify_xid
            if r0 ~= rtl.RTL_GEN_8126 then
                a0 = 11
                invoke fail_step
            end

            movi @a0, 0xffffffff
            invoke rtl.classify_xid
            if r0 ~= rtl.RTL_GEN_UNKNOWN then
                a0 = 12
                invoke fail_step
            end

            // Reject non-256B-aligned RDSAR in init_device!
            a0 := arena_s
            movi @a1, 0x541
            movi @a2, 0x11223344
            movi @a3, 0x5566
            a4 = rtl.PHY_ST_LINK_UP | rtl.PHY_ST_1000M
            invoke sim_setup_chip

            a0 := arena_s
            movi @t0, SimArena.rtl_state
            a0 += t0
            movi @t1, 0x120000110               // misaligned (+0x10)!
            mem64[a0 + rtl.RtlState.rx_ring_iova] = t1
            invoke rtl.init_device
            t0 = err.ERR_INVAL
            if r0 ~= t0 then
                a0 = 13
                invoke fail_step
            end
        end
        ret
    end

// ============================================================================
// Suite 1: RTL8168H (XID 0x541, 1 GbE, GPHY_OCP, 16-bit IMR/ISR, TPPoll 0x38)
// ============================================================================

align 4
test_rtl8168h:
    do
        let arena_s @ abi.s0, st_s @ abi.s1, sim_s @ abi.s2, i_s @ abi.s3, bit1_s @ abi.s4, bit2_s @ abi.s5
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
        let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
            arena_s := a0
            st_s := arena_s
            movi @t0, SimArena.rtl_state
            st_s += t0
            sim_s := arena_s
            movi @t0, SimArena.sim
            sim_s += t0

            a0 := arena_s
            movi @a1, 0x541
            movi @a2, 0x04030201
            movi @a3, 0x0605
            a4 = rtl.PHY_ST_LINK_UP | rtl.PHY_ST_1000M | rtl.PHY_ST_FULL_DUP
            invoke sim_setup_chip

            a0 := st_s
            invoke rtl.init_device
            if r0 ~= err.OK then
                a0 = 101
                invoke fail_step
            end

            // Verify XID, gen, reset, Cfg9346 strict lock ordering, 256B-aligned RDSAR/TNPDS
            t0:32 = mem32[st_s + rtl.RtlState.gen]
            if t0 ~= rtl.RTL_GEN_8168_OCP then
                a0 = 102
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.cfg9346_violations]
            if t0 ~= 0 then
                a0 = 103
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.cfg9346_unlocked]
            if t0 ~= 0 then
                a0 = 104
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.cfg9346_unlock_cnt]
            if t0 ~= 1 then
                a0 = 105
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.cfg9346_lock_cnt]
            if t0 ~= 1 then
                a0 = 106
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.reset_count]
            if t0 ~= 1 then
                a0 = 107
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.rdsar_lo]
            movi @t1, 0x20000100
            if t0 ~= t1 then
                a0 = 108
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.rdsar_hi]
            if t0 ~= 1 then
                a0 = 109
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.tnpds_lo]
            movi @t1, 0x20000800
            if t0 ~= t1 then
                a0 = 110
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.tnpds_hi]
            if t0 ~= 1 then
                a0 = 111
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.cplus_cmd]
            t0 &= rtl.CPLUS_RX_CHKSUM
            if t0 == 0 then
                a0 = 112
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.rx_max_size]
            movi @t1, rtl.RTL_BUF_SIZE
            if t0 ~= t1 then
                a0 = 113
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.max_tx_pkt_size]
            if t0 ~= rtl.MAX_TX_PKT_8168 then
                a0 = 114
                invoke fail_step
            end

            // Verify GPHY_OCP used (not legacy PHYAR), PDOWN cleared, AN enabled, 16-bit IMR used
            t0:32 = mem32[sim_s + SimNic.ocp_writes]
            if t0 == 0 then
                a0 = 115
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.phyar_writes]
            if t0 ~= 0 then
                a0 = 116
                invoke fail_step
            end
            t0 = mem16[sim_s + SimNic.phy_regs + rtl.MII_REG_BMCR * 2]
            t1 := t0
            t1 &= rtl.BMCR_PDOWN
            if t1 ~= 0 then
                a0 = 117
                invoke fail_step
            end
            t0 = mem16[sim_s + SimNic.phy_regs + rtl.MII_REG_BMCR * 2]
            t1 := t0
            movi @a0, rtl.BMCR_ANENABLE | rtl.BMCR_ANRESTART
            t1 &= a0
            if t1 ~= a0 then
                a0 = 118
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.imr16_writes]
            if t0 == 0 then
                a0 = 119
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.imr32_writes]
            if t0 ~= 0 then
                a0 = 120
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.imr_val]
            if t0 ~= rtl.IRQ_MASK_DEFAULT then
                a0 = 121
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.chip_cmd]
            if t0 ~= (rtl.CMD_TX_ENABLE | rtl.CMD_RX_ENABLE) then
                a0 = 122
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.rx_config]
            movi @t1, rtl.RX_CONFIG_INIT
            if t0 ~= t1 then
                a0 = 123
                invoke fail_step
            end

            // Verify MAC read
            t0:32 = mem32[st_s + rtl.RtlState.mac]
            movi @t1, 0x04030201
            if t0 ~= t1 then
                a0 = 124
                invoke fail_step
            end
            t0 = mem16[st_s + rtl.RtlState.mac + 4]
            movi @t1, 0x0605
            if t0 ~= t1 then
                a0 = 125
                invoke fail_step
            end

            // Verify exact IEEE 802.3 Ethernet CRC32 multicast hash vectors:
            //   01:00:5e:00:00:fb -> bit 15, 33:33:ff:12:34:56 -> bit 2
            //   lo32 = (1 << 15) | (1 << 2) = 0x00008004, hi32 = 0
            //   Realtek PCIe MAR0 = bswap32(hi32) = 0x00000000, MAR4 = bswap32(lo32) = 0x04800000
            addr @a0, mcast_macs
            invoke rtl.mcast_hash_bit
            bit1_s := r0
            if bit1_s ~= 15 then
                a0 = 126
                invoke fail_step
            end
            addr @a0, mcast_macs
            a0 += 6
            invoke rtl.mcast_hash_bit
            bit2_s := r0
            if bit2_s ~= 2 then
                a0 = 127
                invoke fail_step
            end

            a0 := st_s
            addr @a1, mcast_macs
            a2 = 2
            invoke rtl.set_multicast

            t0:32 = mem32[sim_s + SimNic.mar0]
            if t0 ~= 0 then
                a0 = 128
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.mar4]
            movi @t1, 0x04800000
            if t0 ~= t1 then
                a0 = 128
                invoke fail_step
            end

            // Verify all-multicast sets both MAR0 & MAR4 to 0xFFFFFFFF
            a0 := st_s
            a1 = 0
            movi @a2, 0xffffffff
            invoke rtl.set_multicast
            t0:32 = mem32[sim_s + SimNic.mar0]
            movi @t1, 0xffffffff
            if t0 ~= t1 then
                a0 = 129
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.mar4]
            movi @t1, 0xffffffff
            if t0 ~= t1 then
                a0 = 130
                invoke fail_step
            end

            // Verify 70x TX wrap-around across descriptor 63 (EOR) using TPPoll 0x38
            i_s = 0
            while i_s <u 70 do
                a0 := arena_s
                movi @t0, SimArena.tx_frame_buf
                a0 += t0
                a1 = 64
                a2 := i_s
                a2 += 1
                invoke fill_pattern

                a0 := st_s
                a1 := arena_s
                movi @t0, SimArena.tx_frame_buf
                a1 += t0
                a2 = 64
                a3 = 0
                invoke rtl.tx_frame
                if r0 ~= err.OK then
                    a0 = 131
                    invoke fail_step
                end

                // Verify exact payload equality on wrap boundary frames (63 and 64)
                if i_s == 63 then
                    a0 := arena_s
                    movi @t0, SimArena.tx_frame_buf
                    a0 += t0
                    a1 := arena_s
                    movi @t0, SimArena.cap_tx_buf
                    a1 += t0
                    a2 = 64
                    invoke mem.eq
                    if r0 ~= 1 then
                        a0 = 132
                        invoke fail_step
                    end
                elseif i_s == 64 then
                    a0 := arena_s
                    movi @t0, SimArena.tx_frame_buf
                    a0 += t0
                    a1 := arena_s
                    movi @t0, SimArena.cap_tx_buf
                    a1 += t0
                    a2 = 64
                    invoke mem.eq
                    if r0 ~= 1 then
                        a0 = 133
                        invoke fail_step
                    end
                end
                i_s += 1
            end

            t0:32 = mem32[sim_s + SimNic.tppoll_8168_cnt]
            if t0 ~= 70 then
                a0 = 134
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.tppoll_8125_cnt]
            if t0 ~= 0 then
                a0 = 135
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.eor_mismatch]
            if t0 ~= 0 then
                a0 = 136
                invoke fail_step
            end
            t0 = mem64[st_s + rtl.RtlState.tx_packets]
            if t0 ~= 70 then
                a0 = 137
                invoke fail_step
            end

            // Verify 70x RX wrap-around across descriptor 63 (EOR) + 4-byte FCS stripping
            i_s = 0
            while i_s <u 70 do
                a0 := arena_s
                movi @t0, SimArena.tx_frame_buf
                a0 += t0
                a1 = 96
                a2 := i_s
                a2 += 100
                invoke fill_pattern

                a0 := arena_s
                a1 := arena_s
                movi @t0, SimArena.tx_frame_buf
                a1 += t0
                a2 = 96
                a3 = 0
                invoke sim_inject_rx
                if r0 ~= err.OK then
                    a0 = 138
                    invoke fail_step
                end

                a0 := st_s
                a1 := arena_s
                movi @t0, SimArena.rx_frame_buf
                a1 += t0
                invoke rtl.rx_poll
                if r1 ~= err.OK then
                    a0 = 139
                    invoke fail_step
                end
                if r0 ~= 96 then
                    a0 = 140
                    invoke fail_step
                end

                // Check payload equality on every wrap-boundary frame (62, 63, 64, 65)
                if i_s >=u 62 then
                    if i_s <=u 65 then
                        a0 := arena_s
                        movi @t0, SimArena.tx_frame_buf
                        a0 += t0
                        a1 := arena_s
                        movi @t0, SimArena.rx_frame_buf
                        a1 += t0
                        a2 = 96
                        invoke mem.eq
                        if r0 ~= 1 then
                            a0 = 141
                            invoke fail_step
                        end
                    end
                end
                i_s += 1
            end

            // Empty RX ring must return ERR_AGAIN
            a0 := st_s
            a1 := arena_s
            movi @t0, SimArena.rx_frame_buf
            a1 += t0
            invoke rtl.rx_poll
            t0 = err.ERR_AGAIN
            if r1 ~= t0 then
                a0 = 142
                invoke fail_step
            end

            // Verify link-up 1000 Mbps & clean quiesce
            a0 := st_s
            invoke rtl.read_link_speed
            if r0 ~= 1 then
                a0 = 143
                invoke fail_step
            end
            movi @t0, 1000
            if r1 ~= t0 then
                a0 = 144
                invoke fail_step
            end

            a0 := st_s
            invoke rtl.quiesce_device
            t0:32 = mem32[sim_s + SimNic.imr_val]
            if t0 ~= 0 then
                a0 = 145
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.rx_config]
            if t0 ~= 0 then
                a0 = 146
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.chip_cmd]
            if t0 ~= 0 then
                a0 = 147
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.reset_count]
            if t0 ~= 2 then
                a0 = 148
                invoke fail_step
            end
        end
        ret
    end

// ============================================================================
// Suite 2: RTL8125B (XID 0x641, 2.5 GbE, 32-bit IMR0/ISR0, TPPoll 0x90, RxChkSum)
// ============================================================================

align 4
test_rtl8125b:
    do
        let arena_s @ abi.s0, st_s @ abi.s1, sim_s @ abi.s2, i_s @ abi.s3
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
        let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
            arena_s := a0
            st_s := arena_s
            movi @t0, SimArena.rtl_state
            st_s += t0
            sim_s := arena_s
            movi @t0, SimArena.sim
            sim_s += t0

            a0 := arena_s
            movi @a1, 0x641
            movi @a2, 0x25251200
            movi @a3, 0xbeef
            movi @a4, rtl.PHY_ST_LINK_UP | rtl.PHY_ST_2500M | rtl.PHY_ST_FULL_DUP
            invoke sim_setup_chip

            a0 := st_s
            invoke rtl.init_device
            if r0 ~= err.OK then
                a0 = 201
                invoke fail_step
            end

            t0:32 = mem32[st_s + rtl.RtlState.gen]
            if t0 ~= rtl.RTL_GEN_8125 then
                a0 = 202
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.cfg9346_violations]
            if t0 ~= 0 then
                a0 = 203
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.max_tx_pkt_size]
            if t0 ~= rtl.MAX_TX_PKT_8125 then
                a0 = 204
                invoke fail_step
            end
            // Verify 32-bit IMR0/ISR0 used (NOT 16-bit IMR)
            t0:32 = mem32[sim_s + SimNic.imr32_writes]
            if t0 == 0 then
                a0 = 205
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.imr16_writes]
            if t0 ~= 0 then
                a0 = 206
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.imr_val]
            if t0 ~= rtl.IRQ_MASK_DEFAULT then
                a0 = 207
                invoke fail_step
            end
            // Verify 2.5G advertise bit set (and 5G bit NOT set) in OCP 0xA5D4
            t0:32 = mem32[sim_s + SimNic.ocp_a5d4]
            if t0 ~= rtl.GPHY_ADV_2500M then
                a0 = 208
                invoke fail_step
            end

            // Verify 2500 Mbps link speed decode
            a0 := st_s
            invoke rtl.read_link_speed
            if r0 ~= 1 then
                a0 = 209
                invoke fail_step
            end
            movi @t0, 2500
            if r1 ~= t0 then
                a0 = 210
                invoke fail_step
            end

            // Verify 70x TX wrap with TX_V2_IPCS | TX_V2_TCPCS using TPPoll_8125 (0x90)
            i_s = 0
            while i_s <u 70 do
                a0 := arena_s
                movi @t0, SimArena.tx_frame_buf
                a0 += t0
                a1 = 128
                a2 := i_s
                a2 += 5
                invoke fill_pattern

                a0 := st_s
                a1 := arena_s
                movi @t0, SimArena.tx_frame_buf
                a1 += t0
                a2 = 128
                movi @a3, rtl.TX_V2_IPCS | rtl.TX_V2_TCPCS
                invoke rtl.tx_frame
                if r0 ~= err.OK then
                    a0 = 211
                    invoke fail_step
                end
                i_s += 1
            end

            t0:32 = mem32[sim_s + SimNic.tppoll_8125_cnt]
            if t0 ~= 70 then
                a0 = 212
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.tppoll_8168_cnt]
            if t0 ~= 0 then
                a0 = 213
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.eor_mismatch]
            if t0 ~= 0 then
                a0 = 214
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.last_tx_opts2]
            movi @t1, rtl.TX_V2_IPCS | rtl.TX_V2_TCPCS
            if t0 ~= t1 then
                a0 = 215
                invoke fail_step
            end

            // Verify 70x RX wrap + RxChkSum status inspection across all 4 checksum outcomes!
            i_s = 0
            while i_s <u 70 do
                a0 := arena_s
                movi @t0, SimArena.tx_frame_buf
                a0 += t0
                a1 = 80
                a2 := i_s
                invoke fill_pattern

                // Cycle through ProtoID/error combinations on slots 0..3 & wrap slots 62..65
                t0 := i_s
                t0 &= 3
                if t0 == 0 then
                    movi @a3, (1 << rtl.DESC_RX_PROTO_SHIFT)                    // TCP/IP good
                elseif t0 == 1 then
                    movi @a3, (2 << rtl.DESC_RX_PROTO_SHIFT) | rtl.DESC_RX_UDPF // UDP/IP bad L4
                elseif t0 == 2 then
                    movi @a3, (1 << rtl.DESC_RX_PROTO_SHIFT) | rtl.DESC_RX_IPF  // IPv4 bad IP
                else
                    a3 = 0                                                      // Non-IP
                end

                a0 := arena_s
                a1 := arena_s
                movi @t0, SimArena.tx_frame_buf
                a1 += t0
                a2 = 80
                invoke sim_inject_rx
                if r0 ~= err.OK then
                    a0 = 216
                    invoke fail_step
                end

                a0 := st_s
                a1 := arena_s
                movi @t0, SimArena.rx_frame_buf
                a1 += t0
                invoke rtl.rx_poll
                if r1 ~= err.OK then
                    a0 = 217
                    invoke fail_step
                end
                if r0 ~= 80 then
                    a0 = 218
                    invoke fail_step
                end

                t1:32 = mem32[st_s + rtl.RtlState.last_rx_csum]
                t0 := i_s
                t0 &= 3
                if t0 == 0 then
                    if t1 ~= rtl.RX_CSUM_GOOD then
                        a0 = 219
                        invoke fail_step
                    end
                elseif t0 == 1 then
                    if t1 ~= rtl.RX_CSUM_BAD_L4 then
                        a0 = 220
                        invoke fail_step
                    end
                elseif t0 == 2 then
                    if t1 ~= rtl.RX_CSUM_BAD_IP then
                        a0 = 221
                        invoke fail_step
                    end
                else
                    if t1 ~= rtl.RX_CSUM_NONE then
                        a0 = 222
                        invoke fail_step
                    end
                end
                i_s += 1
            end

            // Verify 32-bit ISR0 ack clears pending IRQ bits
            a0 := st_s
            invoke rtl.ack_irqs
            if r0 == 0 then
                a0 = 223
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.isr_val]
            if t0 ~= 0 then
                a0 = 224
                invoke fail_step
            end

            a0 := st_s
            invoke rtl.quiesce_device
            t0:32 = mem32[sim_s + SimNic.imr_val]
            if t0 ~= 0 then
                a0 = 225
                invoke fail_step
            end
        end
        ret
    end

// ============================================================================
// Suite 3: RTL8126A (XID 0x649, 5 GbE, 5000M PHYstatus, RxRES Drop & Recycle)
// ============================================================================

align 4
test_rtl8126a:
    do
        let arena_s @ abi.s0, st_s @ abi.s1, sim_s @ abi.s2, i_s @ abi.s3
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
        let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
            arena_s := a0
            st_s := arena_s
            movi @t0, SimArena.rtl_state
            st_s += t0
            sim_s := arena_s
            movi @t0, SimArena.sim
            sim_s += t0

            a0 := arena_s
            movi @a1, 0x649
            movi @a2, 0x26261200
            movi @a3, 0x5000
            movi @a4, rtl.PHY_ST_LINK_UP | rtl.PHY_ST_5000M | rtl.PHY_ST_FULL_DUP
            invoke sim_setup_chip

            a0 := st_s
            invoke rtl.init_device
            if r0 ~= err.OK then
                a0 = 301
                invoke fail_step
            end

            t0:32 = mem32[st_s + rtl.RtlState.gen]
            if t0 ~= rtl.RTL_GEN_8126 then
                a0 = 302
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.cfg9346_violations]
            if t0 ~= 0 then
                a0 = 303
                invoke fail_step
            end
            // Verify 2.5G + 5G advertise bits set in OCP 0xA5D4
            t0:32 = mem32[sim_s + SimNic.ocp_a5d4]
            movi @t1, rtl.GPHY_ADV_2500M | rtl.GPHY_ADV_5000M
            if t0 ~= t1 then
                a0 = 304
                invoke fail_step
            end

            // Verify 5000 Mbps link speed decode
            a0 := st_s
            invoke rtl.read_link_speed
            if r0 ~= 1 then
                a0 = 305
                invoke fail_step
            end
            movi @t0, 5000
            if r1 ~= t0 then
                a0 = 306
                invoke fail_step
            end

            // Advance RX ring to slot 62 so error-frame recycling crosses EOR slot 63!
            i_s = 0
            while i_s <u 62 do
                a0 := arena_s
                movi @t0, SimArena.tx_frame_buf
                a0 += t0
                a1 = 60
                a2 := i_s
                invoke fill_pattern

                a0 := arena_s
                a1 := arena_s
                movi @t0, SimArena.tx_frame_buf
                a1 += t0
                a2 = 60
                movi @a3, (1 << rtl.DESC_RX_PROTO_SHIFT)
                invoke sim_inject_rx
                if r0 ~= err.OK then
                    a0 = 307
                    invoke fail_step
                end
                a0 := st_s
                a1 := arena_s
                movi @t0, SimArena.rx_frame_buf
                a1 += t0
                invoke rtl.rx_poll
                if r1 ~= err.OK then
                    a0 = 308
                    invoke fail_step
                end
                i_s += 1
            end

            // Now at slot 62: inject 3 error frames (62=RxRES, 63=EOR+missing LS, 0=runt) + 1 valid frame at slot 1!
            a0 := arena_s
            movi @a1, rtl.DESC_FS_LS | rtl.DESC_RX_RES
            a2 = 64
            invoke sim_inject_rx_raw
            if r0 ~= err.OK then
                a0 = 309
                invoke fail_step
            end

            a0 := arena_s
            movi @a1, rtl.DESC_FS               // missing LS on EOR slot 63!
            a2 = 64
            invoke sim_inject_rx_raw
            if r0 ~= err.OK then
                a0 = 310
                invoke fail_step
            end

            a0 := arena_s
            movi @a1, rtl.DESC_FS_LS            // runt (< 18 bytes) on slot 0!
            a2 = 10
            invoke sim_inject_rx_raw
            if r0 ~= err.OK then
                a0 = 311
                invoke fail_step
            end

            // Slot 1: valid 112-byte frame
            a0 := arena_s
            movi @t0, SimArena.tx_frame_buf
            a0 += t0
            a1 = 112
            a2 = 0x5a
            invoke fill_pattern

            a0 := arena_s
            a1 := arena_s
            movi @t0, SimArena.tx_frame_buf
            a1 += t0
            a2 = 112
            movi @a3, (2 << rtl.DESC_RX_PROTO_SHIFT)
            invoke sim_inject_rx
            if r0 ~= err.OK then
                a0 = 312
                invoke fail_step
            end

            // Single rx_poll MUST drop & recycle all 3 bad frames (preserving EOR on slot 63!) and deliver slot 1!
            a0 := st_s
            a1 := arena_s
            movi @t0, SimArena.rx_frame_buf
            a1 += t0
            invoke rtl.rx_poll
            if r1 ~= err.OK then
                a0 = 313
                invoke fail_step
            end
            if r0 ~= 112 then
                a0 = 314
                invoke fail_step
            end

            a0 := arena_s
            movi @t0, SimArena.tx_frame_buf
            a0 += t0
            a1 := arena_s
            movi @t0, SimArena.rx_frame_buf
            a1 += t0
            a2 = 112
            invoke mem.eq
            if r0 ~= 1 then
                a0 = 315
                invoke fail_step
            end

            t0 = mem64[st_s + rtl.RtlState.rx_errors]
            if t0 ~= 3 then
                a0 = 316
                invoke fail_step
            end

            // Confirm recycled slot 63 still has DESC_OWN | DESC_EOR | 2048!
            t0 := arena_s
            movi @t1, SimArena.rx_ring + 63 * rtl.RtlDesc.SIZE
            t0 += t1
            t0:32 = mem32[t0 + rtl.RtlDesc.opts1]
            movi @t1, rtl.DESC_OWN | rtl.DESC_EOR | rtl.RTL_BUF_SIZE
            if t0 ~= t1 then
                a0 = 317
                invoke fail_step
            end

            // Verify TX via TPPoll_8125 (0x90) & quiesce
            a0 := st_s
            a1 := arena_s
            movi @t0, SimArena.tx_frame_buf
            a1 += t0
            a2 = 112
            a3 = 0
            invoke rtl.tx_frame
            if r0 ~= err.OK then
                a0 = 318
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.tppoll_8125_cnt]
            if t0 ~= 1 then
                a0 = 319
                invoke fail_step
            end

            a0 := st_s
            invoke rtl.quiesce_device
            t0:32 = mem32[sim_s + SimNic.imr_val]
            if t0 ~= 0 then
                a0 = 320
                invoke fail_step
            end
        end
        ret
    end

// ============================================================================
// Suite 4: RTL8168E Legacy (XID 0x2C1, 1 GbE, PHYAR 0x60 MDIO Read/Write Path)
// ============================================================================

align 4
test_rtl8168e_legacy:
    do
        let arena_s @ abi.s0, st_s @ abi.s1, sim_s @ abi.s2
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
        let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
            arena_s := a0
            st_s := arena_s
            movi @t0, SimArena.rtl_state
            st_s += t0
            sim_s := arena_s
            movi @t0, SimArena.sim
            sim_s += t0

            a0 := arena_s
            movi @a1, 0x2c1
            movi @a2, 0x68681200
            movi @a3, 0x02c1
            a4 = rtl.PHY_ST_LINK_UP | rtl.PHY_ST_1000M | rtl.PHY_ST_FULL_DUP
            invoke sim_setup_chip

            a0 := st_s
            invoke rtl.init_device
            if r0 ~= err.OK then
                a0 = 401
                invoke fail_step
            end

            t0:32 = mem32[st_s + rtl.RtlState.gen]
            if t0 ~= rtl.RTL_GEN_8168_LEGACY then
                a0 = 402
                invoke fail_step
            end
            // Must use PHYAR (0x60) and ZERO GPHY_OCP accesses!
            t0:32 = mem32[sim_s + SimNic.phyar_reads]
            if t0 == 0 then
                a0 = 403
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.phyar_writes]
            if t0 == 0 then
                a0 = 404
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.ocp_reads]
            if t0 ~= 0 then
                a0 = 405
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.ocp_writes]
            if t0 ~= 0 then
                a0 = 406
                invoke fail_step
            end

            // Explicit PHYAR write + readback roundtrip on MII reg 5
            a0 := st_s
            a1 = 5
            movi @a2, 0x45e1
            invoke rtl.phy_write
            if r0 ~= err.OK then
                a0 = 407
                invoke fail_step
            end
            a0 := st_s
            a1 = 5
            invoke rtl.phy_read
            if r1 ~= err.OK then
                a0 = 408
                invoke fail_step
            end
            movi @t0, 0x45e1
            if r0 ~= t0 then
                a0 = 409
                invoke fail_step
            end

            // Verify BMCR.PDOWN cleared via PHYAR, 1000 Mbps link, TX via TPPoll 0x38, and quiesce
            a0 := st_s
            a1 = rtl.MII_REG_BMCR
            invoke rtl.phy_read
            if r1 ~= err.OK then
                a0 = 410
                invoke fail_step
            else
                t0 := r0
                t0 &= rtl.BMCR_PDOWN
                if t0 ~= 0 then
                    a0 = 411
                    invoke fail_step
                end
            end

            a0 := st_s
            invoke rtl.read_link_speed
            if r0 ~= 1 then
                a0 = 412
                invoke fail_step
            end
            movi @t0, 1000
            if r1 ~= t0 then
                a0 = 413
                invoke fail_step
            end

            a0 := arena_s
            movi @t0, SimArena.tx_frame_buf
            a0 += t0
            a1 = 64
            a2 = 0x33
            invoke fill_pattern

            a0 := st_s
            a1 := arena_s
            movi @t0, SimArena.tx_frame_buf
            a1 += t0
            a2 = 64
            a3 = 0
            invoke rtl.tx_frame
            if r0 ~= err.OK then
                a0 = 414
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimNic.tppoll_8168_cnt]
            if t0 ~= 1 then
                a0 = 415
                invoke fail_step
            end

            a0 := st_s
            invoke rtl.quiesce_device
            t0:32 = mem32[sim_s + SimNic.imr_val]
            if t0 ~= 0 then
                a0 = 416
                invoke fail_step
            end
        end
        ret
    end

// ============================================================================
// Top-Level Test Runner
// ============================================================================

align 4
run_all_tests:
    do
        let arena_s @ abi.s0
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0

        frame save abi.lr, abi.s0, align 16
            addr @arena_s, bss_base

            a0 := arena_s
            invoke test_ids_and_xid

            a0 := arena_s
            invoke test_rtl8168h

            a0 := arena_s
            invoke test_rtl8125b

            a0 := arena_s
            invoke test_rtl8126a

            a0 := arena_s
            invoke test_rtl8168e_legacy

            a0 = 1
            addr @a1, msg_pass
            a2 = MSG_PASS_LEN
            invoke host_write

            r0 = 0
        end
        ret
    end

// ============================================================================
// Emitted Shared Hardware Engine, Stdlib & Read-Only Data
// ============================================================================

emit rtl.text
emit crc32.text
emit mem.text

align 16
emit crc32.rodata

align 4
supported_devs:
    word rtl.PCI_DEV_RTL8168, rtl.PCI_DEV_RTL8161, rtl.PCI_DEV_RTL8162, rtl.PCI_DEV_RTL8169
    word rtl.PCI_DEV_RTL8167, rtl.PCI_DEV_RTL8136, rtl.PCI_DEV_RTL2600
    word rtl.PCI_DEV_RTL8125, rtl.PCI_DEV_KILLER_E3000
    word rtl.PCI_DEV_RTL8126, rtl.PCI_DEV_KILLER_E5000

mcast_macs:
    byte 0x01, 0x00, 0x5e, 0x00, 0x00, 0xfb     // mDNS IPv4 multicast
    byte 0x33, 0x33, 0xff, 0x12, 0x34, 0x56     // IPv6 solicited-node multicast

msg_pass:
    byte "[R8169 HOST TEST] ALL 5 SUITES PASSED (PCI_ID/XID, RTL8168H 1GbE, RTL8125B 2.5GbE, RTL8126A 5GbE, RTL8168E PHYAR)\n"
msg_pass_end:
assert (msg_pass_end - msg_pass) == MSG_PASS_LEN

msg_fail:
    byte "[R8169 HOST TEST] FAIL at step "
msg_fail_end:
assert (msg_fail_end - msg_fail) == MSG_FAIL_LEN

text_end:
if_abi darwin_a64
    align 0x4000
else
    align 0x1000
end
file_end:
bss_base:
