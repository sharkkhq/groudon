// user/drivers/r8169/r8169.asm — Standalone Dual-Arch Bare-Metal Realtek PCIe Microdriver
// Supports RTL8111/8168 (1GbE), RTL8125/8125B/8125D (2.5GbE), and RTL8126A (5GbE).
// Serves NET1 over Slot 4 (H_DRV_CLIENT) using raw PCIe handle Slot 3 (H_DRV_PCI).
// Drop-in interchangeable with virtio-net.exe and e1000e.exe!
// Drives 64-entry C+ RX & TX descriptor rings + packet pools in IOMMU-pinned DmaBufs with full ARM64 DMA sync.
// Supports live RHO1 handover on Slot 5 (H_DRV_HANDOVER) and standby activation (entry_arg == 100).
// 100% PIC, 0 RWX, --no-simd, --contracts proven on sysv_x64 & aapcs64, 0% idle CPU.

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/sys_types.asm" as st
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/abi/pci.asm" as pci
import "std/mem.asm" as mem
import "std/hash/crc32.asm" as crc32
import "std/hash/crc32c.asm" as crc32c
import "user/lib/system_calls.asm" as usys
import "user/lib/handover.asm" as handover
import "user/lib/driver.asm" as drv
import "user/drivers/r8169/r8169_core.asm" as rtl

if_arch x86
    bits 64
end

export _start

NET_MSG_MAX             = 2048

region bss, write, nobits, align=16
    g_port_h:       reserve u64
    g_sleep_port:   reserve u64
    g_has_ho:       reserve u64
    g_epoch:        reserve u64
    g_reqs:         reserve u64
    g_bar_idx:      reserve u64
    g_bar_va:       reserve u64
    g_bar_vmo:      reserve u64
    g_bar_size:     reserve u64
    g_rxr_vmo:      reserve u64
    g_rxr_dma:      reserve u64
    g_rxr_va:       reserve u64
    g_rxr_iova:     reserve u64
    g_txr_vmo:      reserve u64
    g_txr_dma:      reserve u64
    g_txr_va:       reserve u64
    g_txr_iova:     reserve u64
    g_rxb_vmo:      reserve u64
    g_rxb_dma:      reserve u64
    g_rxb_va:       reserve u64
    g_txb_vmo:      reserve u64
    g_txb_dma:      reserve u64
    g_txb_va:       reserve u64
    g_rx_iova:      reserve u64[rtl.RTL_NRX]
    g_tx_iova:      reserve u64[rtl.RTL_NTX]
    g_ops:          reserve u8[rtl.RtlOps.SIZE]
    g_rtl:          reserve u8[rtl.RtlState.SIZE]
    g_ev:           reserve u8[ipc.PortEvent.SIZE]
    g_req_buf:      reserve u8[NET_MSG_MAX]
    g_resp_buf:     reserve u8[NET_MSG_MAX]
    g_ho_msg:       reserve u8[handover.HandoverControlMsg.SIZE]
    g_ho_h:         reserve u64[8]
end

// ============================================================================
// Machine-Checked Contracts
// ============================================================================

contract bm_read8
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 32
    stack_net 0
end

contract bm_read16
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 32
    stack_net 0
end

contract bm_read32
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 32
    stack_net 0
end

contract bm_write8
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 32
    stack_net 0
end

contract bm_write16
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 32
    stack_net 0
end

contract bm_write32
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 32
    stack_net 0
end

contract bm_sleep_ns
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract bm_clock_ns
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 64
    stack_net 0
end

contract bm_dma_sync
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 96
    stack_net 0
end

contract bm_barrier
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 32
    stack_net 0
end

contract init_ops_table
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 0
    stack_net 0
end

contract select_mmio_bar
    inputs    none
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract ack_irq
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 320
    stack_net 0
end

contract hw_quiesce
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 448
    stack_net 0
end

contract hw_init
    inputs    none
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 768
    stack_net 0
end

contract bind_active
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract unbind_active
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract send_handover
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract handle_client
    inputs    none
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 768
    stack_net 0
end

contract handle_handover
    inputs    none
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 960
    stack_net 0
end

contract wait_activate
    inputs    none
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 960
    stack_net 0
end

contract _start
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1088
    stack_net 0
end

region rodata, alloc, align=8
    emit crc32.rodata
    emit crc32c.rodata
end

region text, exec, align=16

    // ========================================================================
    // Bare-Metal MMIO / Clock / Sleep / DMA-Sync Callbacks for r8169_core
    // ========================================================================

    align 4
    bm_read8:
        do
            let a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, align 16
                addr @t0, g_bar_va
                t0 = mem64[t0]
                t0 += a1
                invoke drv.mmio_barrier
                r0 = mem8[t0]
                invoke drv.mmio_barrier
            end
            ret
        end

    align 4
    bm_read16:
        do
            let a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, align 16
                addr @t0, g_bar_va
                t0 = mem64[t0]
                t0 += a1
                invoke drv.mmio_barrier
                r0 = mem16[t0]
                invoke drv.mmio_barrier
            end
            ret
        end

    align 4
    bm_read32:
        do
            let a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, align 16
                addr @t0, g_bar_va
                t0 = mem64[t0]
                t0 += a1
                invoke drv.mmio_barrier
                r0:32 = mem32[t0]
                invoke drv.mmio_barrier
            end
            ret
        end

    align 4
    bm_write8:
        do
            let a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0
            frame save abi.lr, align 16
                addr @t0, g_bar_va
                t0 = mem64[t0]
                t0 += a1
                invoke drv.mmio_barrier
                mem8[t0] = a2
                invoke drv.mmio_barrier
            end
            ret
        end

    align 4
    bm_write16:
        do
            let a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0
            frame save abi.lr, align 16
                addr @t0, g_bar_va
                t0 = mem64[t0]
                t0 += a1
                invoke drv.mmio_barrier
                mem16[t0] = a2
                invoke drv.mmio_barrier
            end
            ret
        end

    align 4
    bm_write32:
        do
            let a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0
            frame save abi.lr, align 16
                addr @t0, g_bar_va
                t0 = mem64[t0]
                t0 += a1
                invoke drv.mmio_barrier
                mem32[t0] = a2:32
                invoke drv.mmio_barrier
            end
            ret
        end

    // bm_sleep_ns(arg0=io_ctx, arg1=delta_ns) — 0%-CPU bounded tickless Port sleep
    align 4
    bm_sleep_ns:
        do
            let dt_s @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, locals(ev: u8[ipc.PortEvent.SIZE]), align 16
                dt_s := a1
                a0 = sc.SYS_CLOCK_MONOTONIC
                a1 = 0
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                a4 := r0
                a4 += dt_s
                a0 = sc.SYS_PORT_WAIT
                addr @t0, g_sleep_port
                a1 = mem64[t0]
                addr_stack @a2, frame.ev
                a3 = 1
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // bm_clock_ns(arg0=io_ctx) -> ret0=monotonic_ns
    align 4
    bm_clock_ns:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            frame save abi.lr, align 16
                a0 = sc.SYS_CLOCK_MONOTONIC
                a1 = 0
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // bm_dma_sync(arg0=io_ctx, arg1=buf_kind, arg2=off, arg3=len, arg4=dir)
    align 4
    bm_dma_sync:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let t0 @ abi.t0
            frame save abi.lr, align 16
                if a1 == rtl.RTL_DMA_RX_RING then
                    addr @t0, g_rxr_dma
                elseif a1 == rtl.RTL_DMA_TX_RING then
                    addr @t0, g_txr_dma
                elseif a1 == rtl.RTL_DMA_RX_BUF then
                    addr @t0, g_rxb_dma
                else
                    addr @t0, g_txb_dma
                end
                a0 = mem64[t0]
                if a0 ~= 0 then
                    a1 := a2
                    a2 := a3
                    a3 := a4
                    invoke drv.dmabuf_sync
                end
            end
            ret
        end

    align 4
    bm_barrier:
        do
            frame save abi.lr, align 16
                invoke drv.mmio_barrier
            end
            ret
        end

    // init_ops_table() — populates PIC RtlOps function pointers at runtime (0 relocations in rodata)
    align 4
    init_ops_table:
        do
            let ops @ abi.t0, fn_p @ abi.t1
            addr @ops, g_ops
            addr @fn_p, bm_read8
            mem64[ops + rtl.RtlOps.read8] = fn_p
            addr @fn_p, bm_read16
            mem64[ops + rtl.RtlOps.read16] = fn_p
            addr @fn_p, bm_read32
            mem64[ops + rtl.RtlOps.read32] = fn_p
            addr @fn_p, bm_write8
            mem64[ops + rtl.RtlOps.write8] = fn_p
            addr @fn_p, bm_write16
            mem64[ops + rtl.RtlOps.write16] = fn_p
            addr @fn_p, bm_write32
            mem64[ops + rtl.RtlOps.write32] = fn_p
            addr @fn_p, bm_sleep_ns
            mem64[ops + rtl.RtlOps.sleep_ns] = fn_p
            addr @fn_p, bm_clock_ns
            mem64[ops + rtl.RtlOps.clock_ns] = fn_p
            addr @fn_p, bm_dma_sync
            mem64[ops + rtl.RtlOps.dma_sync] = fn_p
            addr @fn_p, bm_barrier
            mem64[ops + rtl.RtlOps.barrier] = fn_p
            ret
        end

    // ========================================================================
    // PCI BAR2-Preferred MMIO Discovery & Hardware Lifecycle
    // ========================================================================

    // select_mmio_bar() -> (ret0=bar_idx, ret1=err)
    // Probes BAR2 first (standard Realtek PCIe MMIO BAR), falling back to BAR1 then BAR0.
    // Accepts only non-zero MMIO BARs with (flags & pci.BAR_IO_SPACE) == 0.
    align 4
    select_mmio_bar:
        do
            let step_s @ abi.s0, bidx_s @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1

            frame save abi.lr, abi.s0, abi.s1, align 16
                step_s = 0
                while step_s <u 3 do
                    if step_s == 0 then
                        bidx_s = 2
                    elseif step_s == 1 then
                        bidx_s = 1
                    else
                        bidx_s = 0
                    end

                    // Query BAR size (arg1 = 0)
                    a0 = sc.SYS_DEV_CONTROL
                    movi @a1, drv.H_DRV_PCI
                    a2 = devt.DEV_OP_PCI_BAR_INFO
                    a3 := bidx_s
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        if r0 ~= 0 then
                            // Query BAR flags (arg1 = 1); bit 0 == 0 means MMIO
                            a0 = sc.SYS_DEV_CONTROL
                            movi @a1, drv.H_DRV_PCI
                            a2 = devt.DEV_OP_PCI_BAR_INFO
                            a3 := bidx_s
                            a4 = 1
                            a5 = 0
                            invoke usys.u_syscall5
                            if r1 == err.OK then
                                r0 &= pci.BAR_IO_SPACE
                                if r0 == 0 then
                                    r0 := bidx_s
                                    r1 = err.OK
                                    goto .done
                                end
                            end
                        end
                    end
                    step_s += 1
                end
                r0 = 0
                r1 = err.ERR_NOT_FOUND
            .done:
            end
            ret
        end

    // ack_irq() — clears hardware ISR & unmasks kernel PCI IRQ
    align 4
    ack_irq:
        do
            let a0 @ abi.arg0, t0 @ abi.t0
            frame save abi.lr, align 16
                addr @t0, g_bar_va
                t0 = mem64[t0]
                if t0 ~= 0 then
                    addr @a0, g_rtl
                    invoke rtl.ack_irqs
                end
                movi @a0, drv.H_DRV_PCI
                invoke drv.pci_irq_ack
            end
            ret
        end

    // hw_quiesce() — masks IRQs, halts RX/TX, and issues CmdReset via shared core engine
    align 4
    hw_quiesce:
        do
            let a0 @ abi.arg0, t0 @ abi.t0
            frame save abi.lr, align 16
                addr @t0, g_bar_va
                t0 = mem64[t0]
                if t0 ~= 0 then
                    addr @a0, g_rtl
                    invoke rtl.quiesce_device
                end
            end
            ret
        end

    // hw_init() -> ret0=err
    align 4
    hw_init:
        do
            let i_s @ abi.s0, bidx_s @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, locals(tmp_iova: u64), align 16
                // 1. Validate Realtek PCI vendor/device ID (Vendor 0x10EC, 8168/8125/8126 families)
                movi @a0, drv.H_DRV_PCI
                a1 = pci.CFG_VENDOR_ID
                invoke drv.pci_cfg_read32
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                t0 := r0
                a0 := t0
                a0 &= 0xffff
                a1 := t0
                a1 >>= 16
                a1 &= 0xffff
                invoke rtl.is_supported_device
                if r0 == 0 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end

                // 2. Claim exclusive raw PCIe ownership
                movi @a0, drv.H_DRV_PCI
                invoke drv.pci_claim_raw
                if r0 ~= err.OK then
                    goto .done
                end

                // 3. Select & map BAR2 MMIO UC once (fallback BAR1 -> BAR0)
                addr @t0, g_bar_va
                t0 = mem64[t0]
                if t0 == 0 then
                    invoke select_mmio_bar
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    bidx_s := r0
                    addr @t0, g_bar_idx
                    mem64[t0] = bidx_s

                    movi @a0, drv.H_DRV_PCI
                    a1 := bidx_s
                    a2 = 0                      // UC MMIO
                    addr @a3, g_bar_vmo
                    addr @a4, g_bar_size
                    invoke drv.pci_map_bar
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    addr @t0, g_bar_va
                    mem64[t0] = r0
                end

                // 4. Enable PCI MEM_SPACE | BUS_MASTER (and clear INTX_DISABLE on aarch64)
                movi @a0, drv.H_DRV_PCI
                a1 = pci.CFG_COMMAND
                invoke drv.pci_cfg_read32
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                a2 := r0
                a2 &= 0xffff
                a2 |= pci.CMD_MEM_SPACE | pci.CMD_BUS_MASTER
                t0 = drv.DRV_IS_ARM64
                if t0 ~= 0 then
                    movi @t1, 0xfffffbff        // ~pci.CMD_INTX_DISABLE
                    a2 &= t1
                end
                movi @a0, drv.H_DRV_PCI
                a1 = pci.CFG_COMMAND
                invoke drv.pci_cfg_write32
                if r0 ~= err.OK then
                    goto .done
                end

                // 5. Allocate (or zero-reuse) 4 KiB RX ring, 4 KiB TX ring, 128 KiB RX pool, 128 KiB TX pool
                addr @t0, g_rxr_va
                a0 = mem64[t0]
                if a0 == 0 then
                    movi @a0, drv.H_DRV_PCI
                    movi @a1, typ.PAGE_SIZE
                    a2 = devt.DMA_DIR_BIDIR
                    addr @a3, g_rxr_vmo
                    addr @a4, g_rxr_dma
                    addr @a5, g_rxr_iova
                    invoke drv.dmabuf_alloc
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    addr @t0, g_rxr_va
                    mem64[t0] = r0
                else
                    movi @a1, typ.PAGE_SIZE
                    invoke mem.zero
                end

                addr @t0, g_txr_va
                a0 = mem64[t0]
                if a0 == 0 then
                    movi @a0, drv.H_DRV_PCI
                    movi @a1, typ.PAGE_SIZE
                    a2 = devt.DMA_DIR_BIDIR
                    addr @a3, g_txr_vmo
                    addr @a4, g_txr_dma
                    addr @a5, g_txr_iova
                    invoke drv.dmabuf_alloc
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    addr @t0, g_txr_va
                    mem64[t0] = r0
                else
                    movi @a1, typ.PAGE_SIZE
                    invoke mem.zero
                end

                addr @t0, g_rxb_va
                a0 = mem64[t0]
                if a0 == 0 then
                    movi @a0, drv.H_DRV_PCI
                    movi @a1, rtl.RTL_BUF_POOL_BYTES
                    a2 = devt.DMA_DIR_FROM_DEV
                    addr @a3, g_rxb_vmo
                    addr @a4, g_rxb_dma
                    addr_stack @a5, frame.tmp_iova
                    invoke drv.dmabuf_alloc
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    addr @t0, g_rxb_va
                    mem64[t0] = r0

                    // Resolve all 32 physical page IOVAs into 64 x 2 KiB RX buffer slots
                    i_s = 0
                    while i_s <u rtl.RTL_BUF_PAGES do
                        movi @a0, drv.H_DRV_PCI
                        addr @t0, g_rxb_dma
                        a1 = mem64[t0]
                        a2 := i_s
                        invoke drv.dmabuf_page_iova
                        if r1 ~= err.OK then
                            r0 := r1
                            goto .done
                        end
                        t0 := i_s
                        t0 <<= 1
                        addr @t1, g_rx_iova
                        mem64[t1 + t0 * 8] = r0
                        a0 := r0
                        movi @a1, rtl.RTL_BUF_SIZE
                        a0 += a1
                        t0 += 1
                        mem64[t1 + t0 * 8] = a0
                        i_s += 1
                    end
                else
                    movi @a1, rtl.RTL_BUF_POOL_BYTES
                    invoke mem.zero
                end

                addr @t0, g_txb_va
                a0 = mem64[t0]
                if a0 == 0 then
                    movi @a0, drv.H_DRV_PCI
                    movi @a1, rtl.RTL_BUF_POOL_BYTES
                    a2 = devt.DMA_DIR_TO_DEV
                    addr @a3, g_txb_vmo
                    addr @a4, g_txb_dma
                    addr_stack @a5, frame.tmp_iova
                    invoke drv.dmabuf_alloc
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    addr @t0, g_txb_va
                    mem64[t0] = r0

                    // Resolve all 32 physical page IOVAs into 64 x 2 KiB TX buffer slots
                    i_s = 0
                    while i_s <u rtl.RTL_BUF_PAGES do
                        movi @a0, drv.H_DRV_PCI
                        addr @t0, g_txb_dma
                        a1 = mem64[t0]
                        a2 := i_s
                        invoke drv.dmabuf_page_iova
                        if r1 ~= err.OK then
                            r0 := r1
                            goto .done
                        end
                        t0 := i_s
                        t0 <<= 1
                        addr @t1, g_tx_iova
                        mem64[t1 + t0 * 8] = r0
                        a0 := r0
                        movi @a1, rtl.RTL_BUF_SIZE
                        a0 += a1
                        t0 += 1
                        mem64[t1 + t0 * 8] = a0
                        i_s += 1
                    end
                else
                    movi @a1, rtl.RTL_BUF_POOL_BYTES
                    invoke mem.zero
                end

                // 6. Populate RtlOps + RtlState & execute unified real-silicon init_device
                invoke init_ops_table
                addr @a0, g_rtl
                a1 = rtl.RtlState.SIZE
                invoke mem.zero

                addr @t0, g_rtl
                addr @t1, g_ops
                mem64[t0 + rtl.RtlState.ops] = t1
                a0 = 0
                mem64[t0 + rtl.RtlState.io_ctx] = a0

                addr @t1, g_rxr_va
                a0 = mem64[t1]
                mem64[t0 + rtl.RtlState.rx_ring_va] = a0
                addr @t1, g_rxr_iova
                a0 = mem64[t1]
                mem64[t0 + rtl.RtlState.rx_ring_iova] = a0

                addr @t1, g_txr_va
                a0 = mem64[t1]
                mem64[t0 + rtl.RtlState.tx_ring_va] = a0
                addr @t1, g_txr_iova
                a0 = mem64[t1]
                mem64[t0 + rtl.RtlState.tx_ring_iova] = a0

                addr @t1, g_rxb_va
                a0 = mem64[t1]
                mem64[t0 + rtl.RtlState.rx_buf_va] = a0
                addr @t1, g_txb_va
                a0 = mem64[t1]
                mem64[t0 + rtl.RtlState.tx_buf_va] = a0

                addr @t1, g_rx_iova
                mem64[t0 + rtl.RtlState.rx_buf_iova_ptr] = t1
                addr @t1, g_tx_iova
                mem64[t0 + rtl.RtlState.tx_buf_iova_ptr] = t1

                addr @a0, g_rtl
                invoke rtl.init_device
                if r0 ~= err.OK then
                    goto .done
                end

                invoke ack_irq
                r0 = err.OK
            .done:
            end
            ret
        end

    // ========================================================================
    // Port Event Binding, NET1 Server & RHO1 Live Handover
    // ========================================================================

    align 4
    bind_active:
        do
            let pt_s @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, t0 @ abi.t0
            frame save abi.lr, abi.s0, align 16
                addr @t0, g_port_h
                pt_s = mem64[t0]

                a0 := pt_s
                movi @a1, drv.H_DRV_CLIENT
                a2 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                a3 = drv.DRV_KEY_CLIENT
                a4 = 0
                invoke drv.port_bind_sig

                a0 := pt_s
                movi @a1, drv.H_DRV_PCI
                a2 = ipc.SIG_READABLE
                a3 = drv.DRV_KEY_PCI_IRQ
                a4 = 0
                invoke drv.port_bind_sig
            end
            ret
        end

    align 4
    unbind_active:
        do
            let pt_s @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, t0 @ abi.t0
            frame save abi.lr, abi.s0, align 16
                addr @t0, g_port_h
                pt_s = mem64[t0]

                a0 := pt_s
                movi @a1, drv.H_DRV_CLIENT
                a2 = 0
                a3 = drv.DRV_KEY_CLIENT
                a4 = ipc.PORT_BIND_UNBIND
                invoke drv.port_bind_sig

                a0 := pt_s
                movi @a1, drv.H_DRV_PCI
                a2 = 0
                a3 = drv.DRV_KEY_PCI_IRQ
                a4 = ipc.PORT_BIND_UNBIND
                invoke drv.port_bind_sig
            end
            ret
        end

    // send_handover(arg0=op, arg1=epoch, arg2=aux, arg3=opt_vmo_h) -> ret0=err
    align 4
    send_handover:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, locals(msg: u8[handover.HandoverControlMsg.SIZE], gr: u8[st.HandleGrant.SIZE]), align 16
                addr_stack @t0, frame.msg
                movi @t1, handover.HANDOVER_MAGIC
                mem32[t0 + handover.HandoverControlMsg.magic] = t1:32
                t1 = handover.HANDOVER_VER_MAJOR
                mem16[t0 + handover.HandoverControlMsg.ver_major] = t1
                t1 = handover.HANDOVER_VER_MINOR
                mem16[t0 + handover.HandoverControlMsg.ver_minor] = t1
                mem32[t0 + handover.HandoverControlMsg.op] = a0:32
                t1 = 0
                mem32[t0 + handover.HandoverControlMsg.flags] = t1:32
                mem64[t0 + handover.HandoverControlMsg.epoch] = a1
                mem64[t0 + handover.HandoverControlMsg.aux] = a2

                if a3 ~= 0 then
                    addr_stack @t1, frame.gr
                    mem64[t1 + st.HandleGrant.src_handle] = a3
                    a0 = 0
                    mem32[t1 + st.HandleGrant.dst_slot] = a0:32
                    movi @a0, typ.RIGHT_ALL
                    mem32[t1 + st.HandleGrant.rights_mask] = a0:32
                    a0 = st.GRANT_MOVE
                    mem32[t1 + st.HandleGrant.flags] = a0:32
                    a0 = 0
                    mem32[t1 + st.HandleGrant.pad] = a0:32

                    movi @a0, drv.H_DRV_HANDOVER
                    a1 := t0
                    a2 = handover.HandoverControlMsg.SIZE
                    a3 := t1
                    a4 = 1
                else
                    movi @a0, drv.H_DRV_HANDOVER
                    a1 := t0
                    a2 = handover.HandoverControlMsg.SIZE
                    a3 = 0
                    a4 = 0
                end
                invoke drv.chan_send_msg
            end
            ret
        end

    // handle_client() -> ret0=1 if message handled, 0 if none pending
    // Speaks canonical NET1 wire protocol (interchangeable with virtio-net.exe & e1000e.exe).
    align 4
    handle_client:
        do
            let mlen_s @ abi.s0, op_s @ abi.s1, flen_s @ abi.s2, rlen_s @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                movi @a0, drv.H_DRV_CLIENT
                addr @a1, g_req_buf
                a2 = NET_MSG_MAX
                a3 = 0
                a4 = 0
                invoke drv.chan_recv_msg
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end

                mlen_s := r0
                movi @t1, 0xffffffff
                mlen_s &= t1
                if mlen_s <u drv.DrvNetReq.SIZE then
                    r0 = 1
                    goto .done
                end

                addr @t0, g_req_buf
                t1:32 = mem32[t0 + drv.DrvNetReq.magic]
                movi @a0, drv.DRV_NET_MAGIC
                if t1:32 ~= a0:32 then
                    r0 = 1
                    goto .done
                end

                op_s = mem16[t0 + drv.DrvNetReq.op]
                flen_s = mem16[t0 + drv.DrvNetReq.frame_len]
                rlen_s = drv.DrvNetResp.SIZE

                addr @a0, g_resp_buf
                a1 = drv.DrvNetResp.SIZE
                invoke mem.zero

                addr @t0, g_resp_buf
                movi @t1, drv.DRV_NET_MAGIC
                mem32[t0 + drv.DrvNetResp.magic] = t1:32
                addr @t1, g_req_buf
                a0 = mem64[t1 + drv.DrvNetReq.seq]
                mem64[t0 + drv.DrvNetResp.seq] = a0
                addr @t1, g_epoch
                a0 = mem64[t1]
                mem32[t0 + drv.DrvNetResp.reserved] = a0:32

                // Query live hardware link status via PHYstatus (0x6C)
                addr @a0, g_rtl
                invoke rtl.read_link_speed
                addr @t0, g_resp_buf
                mem16[t0 + drv.DrvNetResp.link_up] = r0

                // Copy 6-byte hardware MAC from g_rtl.mac
                a0 := t0
                a0 += drv.DrvNetResp.mac
                addr @a1, g_rtl
                a1 += rtl.RtlState.mac
                a2 = 6
                invoke mem.copy

                addr @t0, g_resp_buf
                if op_s == drv.DRV_NET_OP_INFO then
                    t1 = err.OK
                    mem32[t0 + drv.DrvNetResp.status] = t1:32
                elseif op_s == drv.DRV_NET_OP_TX then
                    a0 := flen_s
                    a0 += drv.DrvNetReq.SIZE
                    if flen_s <u rtl.RTL_MIN_FRAME then
                        t1 = err.ERR_INVAL
                        mem32[t0 + drv.DrvNetResp.status] = t1:32
                    elseif flen_s >u rtl.RTL_MAX_FRAME then
                        t1 = err.ERR_RANGE
                        mem32[t0 + drv.DrvNetResp.status] = t1:32
                    elseif mlen_s <u a0 then
                        t1 = err.ERR_INVAL
                        mem32[t0 + drv.DrvNetResp.status] = t1:32
                    else
                        addr @a0, g_rtl
                        addr @a1, g_req_buf
                        a1 += drv.DrvNetReq.SIZE
                        a2 := flen_s
                        a3 = 0
                        invoke rtl.tx_frame
                        addr @t0, g_resp_buf
                        mem32[t0 + drv.DrvNetResp.status] = r0:32
                        if r0 == err.OK then
                            mem32[t0 + drv.DrvNetResp.frame_len] = flen_s:32
                            addr @t1, g_reqs
                            a0 = mem64[t1]
                            a0 += 1
                            mem64[t1] = a0
                            invoke ack_irq
                        end
                    end
                elseif op_s == drv.DRV_NET_OP_RX_POLL then
                    addr @a0, g_rtl
                    addr @a1, g_resp_buf
                    a1 += drv.DrvNetResp.SIZE
                    invoke rtl.rx_poll
                    addr @t0, g_resp_buf
                    mem32[t0 + drv.DrvNetResp.status] = r1:32
                    if r1 == err.OK then
                        mem32[t0 + drv.DrvNetResp.frame_len] = r0:32
                        rlen_s = drv.DrvNetResp.SIZE
                        rlen_s += r0
                        invoke ack_irq
                    end
                else
                    t1 = err.ERR_UNSUPPORTED
                    mem32[t0 + drv.DrvNetResp.status] = t1:32
                end

                movi @a0, drv.H_DRV_CLIENT
                addr @a1, g_resp_buf
                a2 := rlen_s
                a3 = 0
                a4 = 0
                invoke drv.chan_send_msg
                r0 = 1
            .done:
            end
            ret
        end

    // handle_handover() -> ret0=0 none, 1 handled, 2 retire
    align 4
    handle_handover:
        do
            let op_s @ abi.s0, ep_s @ abi.s1, aux_s @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                addr @t0, g_has_ho
                t0 = mem64[t0]
                if t0 == 0 then
                    r0 = 0
                    goto .done
                end

                movi @a0, drv.H_DRV_HANDOVER
                addr @a1, g_ho_msg
                a2 = handover.HandoverControlMsg.SIZE
                addr @a3, g_ho_h
                a4 = 8
                invoke drv.chan_recv_msg
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end

                addr @t0, g_ho_msg
                t1:32 = mem32[t0 + handover.HandoverControlMsg.magic]
                movi @a0, handover.HANDOVER_MAGIC
                if t1:32 ~= a0:32 then
                    r0 = 1
                    goto .done
                end

                op_s:32 = mem32[t0 + handover.HandoverControlMsg.op]
                ep_s = mem64[t0 + handover.HandoverControlMsg.epoch]
                aux_s = mem64[t0 + handover.HandoverControlMsg.aux]

                if op_s:32 == handover.HO_OP_PING then
                    a0 = handover.HO_OP_PONG
                    a1 := ep_s
                    a2 := aux_s
                    a3 = 0
                    invoke send_handover
                    r0 = 1
                    goto .done
                end
                if op_s:32 == handover.HO_OP_RETIRE then
                    r0 = 2
                    goto .done
                end
                if op_s:32 ~= handover.HO_OP_PREPARE then
                    r0 = 1
                    goto .done
                end

                // ---- HO_OP_PREPARE: unbind, quiesce hardware, seal HandoverBlob ----
                invoke unbind_active
                invoke hw_quiesce

                a0 = handover.HO_SVC_DRV_NET
                a1 := ep_s
                addr @t0, g_reqs
                a2 = mem64[t0]
                addr @t0, g_rtl
                a3 = mem64[t0 + rtl.RtlState.mac]
                a4:32 = mem32[t0 + rtl.RtlState.xid]
                invoke drv.handover_seal_blob
                if r1 ~= err.OK then
                    a2 := r1
                    a0 = handover.HO_OP_CHECKPOINT_FAIL
                    a1 := ep_s
                    a3 = 0
                    invoke send_handover
                    invoke hw_init
                    invoke bind_active
                    r0 = 1
                    goto .done
                end

                a3 := r0
                a0 = handover.HO_OP_CHECKPOINT_OK
                a1 := ep_s
                a2 = drv.DRV_HANDOVER_BLOB_BYTES
                invoke send_handover

            .quiesced_wait:
                movi @a0, drv.H_DRV_HANDOVER
                addr @a1, g_ho_msg
                a2 = handover.HandoverControlMsg.SIZE
                addr @a3, g_ho_h
                a4 = 8
                invoke drv.chan_recv_msg
                t0 = err.ERR_PEER_CLOSED
                if r1 == t0 then
                    r0 = 2
                    goto .done
                end
                if r1 ~= err.OK then
                    a0 = sc.SYS_PORT_WAIT
                    addr @t0, g_port_h
                    a1 = mem64[t0]
                    addr @a2, g_ev
                    a3 = 1
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    goto .quiesced_wait
                end

                addr @t0, g_ho_msg
                t1:32 = mem32[t0 + handover.HandoverControlMsg.magic]
                movi @a0, handover.HANDOVER_MAGIC
                if t1:32 ~= a0:32 then
                    goto .quiesced_wait
                end

                op_s:32 = mem32[t0 + handover.HandoverControlMsg.op]
                ep_s = mem64[t0 + handover.HandoverControlMsg.epoch]
                aux_s = mem64[t0 + handover.HandoverControlMsg.aux]

                if op_s:32 == handover.HO_OP_PING then
                    a0 = handover.HO_OP_PONG
                    a1 := ep_s
                    a2 := aux_s
                    a3 = 0
                    invoke send_handover
                    goto .quiesced_wait
                end
                if op_s:32 == handover.HO_OP_RETIRE then
                    r0 = 2
                    goto .done
                end
                if op_s:32 == handover.HO_OP_RESUME_LOCAL then
                    invoke hw_init
                    if r0 ~= err.OK then
                        a2 := r0
                        a0 = handover.HO_OP_CHECKPOINT_FAIL
                        a1 := ep_s
                        a3 = 0
                        invoke send_handover
                        r0 = 2
                        goto .done
                    end
                    invoke bind_active
                    a0 = handover.HO_OP_READY
                    a1 := ep_s
                    a2 = 0
                    a3 = 0
                    invoke send_handover
                    r0 = 1
                    goto .done
                end
                goto .quiesced_wait
            .done:
            end
            ret
        end

    // wait_activate() -> ret0=err (standby live handover activation path)
    align 4
    wait_activate:
        do
            let ep_s @ abi.s0, hcnt_s @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, locals(pl: u8[drv.DriverHandoverPayload.SIZE]), align 16
            .wait_loop:
                movi @a0, drv.H_DRV_HANDOVER
                addr @a1, g_ho_msg
                a2 = handover.HandoverControlMsg.SIZE
                addr @a3, g_ho_h
                a4 = 8
                invoke drv.chan_recv_msg
                t0 = err.ERR_PEER_CLOSED
                if r1 == t0 then
                    r0 = err.ERR_PEER_CLOSED
                    goto .done
                end
                if r1 ~= err.OK then
                    a0 = sc.SYS_PORT_WAIT
                    addr @t0, g_port_h
                    a1 = mem64[t0]
                    addr @a2, g_ev
                    a3 = 1
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    goto .wait_loop
                end

                hcnt_s := r0
                hcnt_s >>= 32
                addr @t0, g_ho_msg
                t1:32 = mem32[t0 + handover.HandoverControlMsg.magic]
                movi @a0, handover.HANDOVER_MAGIC
                if t1:32 ~= a0:32 then
                    goto .wait_loop
                end

                t1:32 = mem32[t0 + handover.HandoverControlMsg.op]
                ep_s = mem64[t0 + handover.HandoverControlMsg.epoch]
                if t1:32 == handover.HO_OP_PING then
                    a0 = handover.HO_OP_PONG
                    a1 := ep_s
                    a2 = mem64[t0 + handover.HandoverControlMsg.aux]
                    a3 = 0
                    invoke send_handover
                    goto .wait_loop
                end
                if t1:32 ~= handover.HO_OP_ACTIVATE then
                    goto .wait_loop
                end

                if hcnt_s >=u 1 then
                    addr @t0, g_ho_h
                    a0 = mem64[t0]
                    a1 = handover.HO_SVC_DRV_NET
                    addr_stack @a2, frame.pl
                    invoke drv.handover_read_blob
                    ep_s := r0

                    a0 = sc.SYS_HANDLE_CLOSE
                    addr @t0, g_ho_h
                    a1 = mem64[t0]
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5

                    if ep_s ~= err.OK then
                        a0 = handover.HO_OP_CHECKPOINT_FAIL
                        addr @t0, g_ho_msg
                        a1 = mem64[t0 + handover.HandoverControlMsg.epoch]
                        a2 := ep_s
                        a3 = 0
                        invoke send_handover
                        r0 := ep_s
                        goto .done
                    end
                    addr_stack @t0, frame.pl
                    a0 = mem64[t0 + drv.DriverHandoverPayload.epoch]
                    addr @t1, g_epoch
                    mem64[t1] = a0
                    a0 = mem64[t0 + drv.DriverHandoverPayload.requests_served]
                    addr @t1, g_reqs
                    mem64[t1] = a0
                else
                    addr @t1, g_epoch
                    mem64[t1] = ep_s
                end

                invoke hw_init
                if r0 ~= err.OK then
                    ep_s := r0
                    a0 = handover.HO_OP_CHECKPOINT_FAIL
                    addr @t0, g_epoch
                    a1 = mem64[t0]
                    a2 := ep_s
                    a3 = 0
                    invoke send_handover
                    r0 := ep_s
                    goto .done
                end

                invoke bind_active
                a0 = handover.HO_OP_READY
                addr @t0, g_epoch
                a1 = mem64[t0]
                a2 = 0
                a3 = 0
                invoke send_handover
                r0 = err.OK
            .done:
            end
            ret
        end

    // ========================================================================
    // Entry Point (0% Idle CPU Port-Blocked Event Loop)
    // ========================================================================

    align 4
    _start:
        do
            let mode_s @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, align 16
                mode_s := a0

                a0 = sc.SYS_PORT_CREATE
                movi @a1, drv.H_DRV_SELF_JOB
                a2 = 32
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .exit_err
                end
                addr @t0, g_port_h
                mem64[t0] = r0

                a0 = sc.SYS_PORT_CREATE
                movi @a1, drv.H_DRV_SELF_JOB
                a2 = 4
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .exit_err
                end
                addr @t0, g_sleep_port
                mem64[t0] = r0

                addr @t0, g_port_h
                a0 = mem64[t0]
                movi @a1, drv.H_DRV_HANDOVER
                a2 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                a3 = drv.DRV_KEY_HANDOVER
                a4 = 0
                invoke drv.port_bind_sig
                if r0 == err.OK then
                    addr @t0, g_has_ho
                    a0 = 1
                    mem64[t0] = a0
                end

                if mode_s == drv.DRV_ENTRY_STANDBY then
                    invoke wait_activate
                    if r0 ~= err.OK then
                        goto .exit_err
                    end
                else
                    invoke hw_init
                    if r0 ~= err.OK then
                        goto .exit_err
                    end
                    invoke bind_active
                end

            .main_loop:
                invoke handle_handover
                if r0 == 2 then
                    goto .exit_ok
                end
                if r0 == 1 then
                    goto .main_loop
                end

                invoke handle_client
                if r0 ~= 0 then
                    goto .main_loop
                end

                a0 = sc.SYS_PORT_WAIT
                addr @t0, g_port_h
                a1 = mem64[t0]
                addr @a2, g_ev
                a3 = 1
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, g_ev
                    a0 = mem64[t0 + ipc.PortEvent.user_key]
                    if a0 == drv.DRV_KEY_PCI_IRQ then
                        invoke ack_irq
                    end
                end
                goto .main_loop

            .exit_ok:
                a0 = sc.SYS_PROC_EXIT
                a1 = 0
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                goto .done

            .exit_err:
                a0 = sc.SYS_PROC_EXIT
                a1 = 1
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            .done:
            end
            ret
        end

    emit rtl.text
    emit drv.text
    emit handover.text
    emit crc32.text
    emit crc32c.text
    emit usys.text
    emit mem.text
end
