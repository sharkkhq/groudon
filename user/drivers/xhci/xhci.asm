// user/drivers/xhci/xhci.asm — Standalone Dual-Arch Bare-Metal xHCI USB 3.0 PCIe Microdriver
// Serves GINP001 (DrvXhciReq 16B / DrvXhciResp 32B) over Slot 4 (H_DRV_CLIENT) using raw PCIe handle Slot 3 (H_DRV_PCI).
// Drives real xHCI DCBAA, Scratchpad, Command Ring, Event Ring, ERST & Doorbell 0 in pinned DmaBufs with full ARM64 DMA sync.
// Supports live RHO1 handover on Slot 5 (H_DRV_HANDOVER) and standby activation (entry_arg == 100).
// 100% PIC, 0 RWX, --no-simd, --contracts proven on sysv_x64 & aapcs64, 0% idle CPU.

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/sys_types.asm" as st
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/mem.asm" as mem
import "std/hash/crc32c.asm" as crc
import "user/lib/system_calls.asm" as usys
import "user/lib/handover.asm" as handover
import "user/lib/driver.asm" as drv

if_arch x86
    bits 64
end

export _start

// ---- xHCI PCI Class & Capability Register Offsets ----
XHCI_PCI_CLASS          = 0x0c0330              // Serial Bus / USB / xHCI
XHCI_CAP_CAPLENGTH      = 0x00
XHCI_CAP_HCSPARAMS1     = 0x04
XHCI_CAP_HCSPARAMS2     = 0x08
XHCI_CAP_DBOFF          = 0x14
XHCI_CAP_RTSOFF         = 0x18

// ---- xHCI Operational Register Offsets (from g_op_base) ----
XHCI_OP_USBCMD          = 0x00
XHCI_OP_USBSTS          = 0x04
XHCI_OP_PAGESIZE        = 0x08
XHCI_OP_CRCR            = 0x18
XHCI_OP_DCBAAP          = 0x30
XHCI_OP_CONFIG          = 0x38
XHCI_OP_PORTSC_BASE     = 0x400

// ---- USBCMD / USBSTS / PORTSC Bits ----
XHCI_CMD_RS             = 1 << 0
XHCI_CMD_HCRST          = 1 << 1
XHCI_CMD_INTE           = 1 << 2
XHCI_STS_HCH            = 1 << 0
XHCI_STS_EINT           = 1 << 3
XHCI_STS_CNR            = 1 << 11
XHCI_PORTSC_CCS         = 1 << 0

// ---- Interrupter 0 Register Offsets (from g_rt_base + 0x20) ----
XHCI_IR0_OFF            = 0x20
XHCI_IR_IMAN            = 0x00
XHCI_IR_IMOD            = 0x04
XHCI_IR_ERSTSZ          = 0x08
XHCI_IR_ERSTBA          = 0x10
XHCI_IR_ERDP            = 0x18
XHCI_IMAN_IP            = 1 << 0
XHCI_IMAN_IE            = 1 << 1
XHCI_ERDP_EHB           = 1 << 3

// ---- TRB Types & Completion Codes ----
TRB_TYPE_LINK           = 6
TRB_TYPE_NOOP_CMD       = 23
TRB_TYPE_CMD_COMP_EV    = 33
TRB_FLAG_TC             = 1 << 1
XHCI_CC_SUCCESS         = 1

// ---- Ring & Limit Constants ----
XHCI_RING_TRBS          = 256                   // 256 * 16 B = 4 KiB
XHCI_RING_USABLE        = 255                   // slot 255 is Link TRB on Command Ring
XHCI_MAX_SLOTS_CAP      = 16
XHCI_MAX_PORTS_CAP      = 32
XHCI_MAX_SCRATCHPADS    = 512

XHCI_SLEEP_STEP_NS      = 1000000               // 1 ms Port-sleep quantum
XHCI_CMD_TIMEOUT_NS     = 2000000000            // 2 s command completion timeout

// ---- GINP001: xHCI Microdriver Channel Protocol ----
DRV_XHCI_MAGIC          = 0x31504E49            // "INP1" LE
DRV_XHCI_OP_INFO        = 1
DRV_XHCI_OP_PING_CMD    = 2

struct DrvXhciReq, layout=c
    magic:      u32                             // +0x00 DRV_XHCI_MAGIC
    op:         u16                             // +0x04 DRV_XHCI_OP_*
    flags:      u16                             // +0x06 reserved (0)
    seq:        u64                             // +0x08 caller sequence number
end
assert DrvXhciReq.SIZE == 16

struct DrvXhciResp, layout=c
    magic:            u32                       // +0x00 DRV_XHCI_MAGIC
    status:           i32                       // +0x04 err.OK or negative error
    max_slots:        u16                       // +0x08 HCSPARAMS1.MaxSlots (capped)
    max_ports:        u16                       // +0x0A HCSPARAMS1.MaxPorts (capped)
    connected_ports:  u16                       // +0x0C live count of PORTSC.CCS==1 ports
    last_cc:          u16                       // +0x0E last xHCI command completion code (1=SUCCESS)
    gen:              u32                       // +0x10 driver handover generation / epoch
    noop_completions: u32                       // +0x14 total completed hardware NO-OP Command TRBs
    seq:              u64                       // +0x18 echoed sequence number
end
assert DrvXhciResp.SIZE == 32

// ---- Hardware Structures ----
struct XhciTrb, layout=c
    param:      u64                             // +0x00
    status:     u32                             // +0x08
    control:    u32                             // +0x0C
end
assert XhciTrb.SIZE == 16

struct XhciErstEntry, layout=c
    ring_base:  u64                             // +0x00
    ring_size:  u32                             // +0x08
    reserved:   u32                             // +0x0C
end
assert XhciErstEntry.SIZE == 16

region bss, write, nobits, align=16
    g_port_h:           reserve u64
    g_sleep_port:       reserve u64
    g_has_ho:           reserve u64
    g_epoch:            reserve u64
    g_reqs:             reserve u64
    g_noop_completions: reserve u64
    g_bar0_va:          reserve u64
    g_bar0_vmo:         reserve u64
    g_bar0_size:        reserve u64
    g_op_base:          reserve u64
    g_rt_base:          reserve u64
    g_ir0_base:         reserve u64
    g_db_base:          reserve u64
    g_dcbaa_vmo:        reserve u64
    g_dcbaa_dma:        reserve u64
    g_dcbaa_va:         reserve u64
    g_dcbaa_iova:       reserve u64
    g_spa_vmo:          reserve u64
    g_spa_dma:          reserve u64
    g_spa_va:           reserve u64
    g_spa_iova:         reserve u64
    g_spb_vmo:          reserve u64
    g_spb_dma:          reserve u64
    g_spb_va:           reserve u64
    g_spb_bytes:        reserve u64
    g_cmd_vmo:          reserve u64
    g_cmd_dma:          reserve u64
    g_cmd_va:           reserve u64
    g_cmd_iova:         reserve u64
    g_ev_vmo:           reserve u64
    g_ev_dma:           reserve u64
    g_ev_va:            reserve u64
    g_ev_iova:          reserve u64
    g_erst_vmo:         reserve u64
    g_erst_dma:         reserve u64
    g_erst_va:          reserve u64
    g_erst_iova:        reserve u64
    g_max_slots:        reserve u32
    g_max_ports:        reserve u32
    g_cmd_idx:          reserve u32
    g_cmd_pcs:          reserve u32
    g_ev_idx:           reserve u32
    g_ev_ccs:           reserve u32
    g_last_cc:          reserve u32
    g_pad0:             reserve u32
    g_ev:               reserve u8[ipc.PortEvent.SIZE]
    g_req_buf:          reserve u8[64]
    g_resp_buf:         reserve u8[64]
    g_ho_msg:           reserve u8[handover.HandoverControlMsg.SIZE]
    g_ho_h:             reserve u64[8]
end

contract xhci_sleep_ns
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract xhci_wr64
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.t0, flags
    stack_max 32
    stack_net 0
end

contract xhci_ack_irq
    inputs    none
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 64
    stack_net 0
end

contract xhci_count_connected_ports
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.ret0, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end

contract xhci_ev_pop
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract xhci_run_noop
    inputs    none
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 320
    stack_net 0
end

contract xhci_hw_quiesce
    inputs    none
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 192
    stack_net 0
end

contract xhci_hw_init
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 512
    stack_net 0
end

contract xhci_bind_active
    inputs    none
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract xhci_unbind_active
    inputs    none
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract xhci_send_ho
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

contract xhci_handle_client
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 512
    stack_net 0
end

contract xhci_handle_handover
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 896
    stack_net 0
end

contract xhci_wait_activate
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 896
    stack_net 0
end

contract _start
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 1024
    stack_net 0
end

region rodata, alloc, align=8
    emit crc.rodata
end

region text, exec, align=16

    // xhci_sleep_ns(arg0=delta_ns) — tickless 0%-CPU bounded sleep on unbound g_sleep_port
    align 4
    xhci_sleep_ns:
        do
            let dt_s @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, locals(ev: u8[ipc.PortEvent.SIZE]), align 16
                dt_s := a0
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

    // xhci_wr64(arg0=reg_va, arg1=val64) — xHCI §5.5 low-then-high 32-bit MMIO register write
    align 4
    xhci_wr64:
        do
            let rva @ abi.s0, val @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, align 16
                rva := a0
                val := a1
                invoke drv.mmio_barrier
                mem32[rva + 0] = val:32
                t0 := val
                t0 >>= 32
                mem32[rva + 4] = t0:32
                invoke drv.mmio_barrier
            end
            ret
        end

    // xhci_ack_irq() — clears USBSTS.EINT & Interrupter 0 IMAN.IP (preserving IE) & acks kernel IRQ
    align 4
    xhci_ack_irq:
        do
            let a0 @ abi.arg0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @t0, g_op_base
                t0 = mem64[t0]
                if t0 ~= 0 then
                    t1 = XHCI_STS_EINT
                    mem32[t0 + XHCI_OP_USBSTS] = t1:32
                    invoke drv.mmio_barrier
                end
                addr @t0, g_ir0_base
                t0 = mem64[t0]
                if t0 ~= 0 then
                    t1:32 = mem32[t0 + XHCI_IR_IMAN]
                    t1 |= XHCI_IMAN_IP
                    mem32[t0 + XHCI_IR_IMAN] = t1:32
                    invoke drv.mmio_barrier
                end
                movi @a0, drv.H_DRV_PCI
                invoke drv.pci_irq_ack
            end
            ret
        end

    // xhci_count_connected_ports() -> ret0=live count of Root Hub ports with PORTSC.CCS == 1
    align 4
    xhci_count_connected_ports:
        do
            let op_s @ abi.s0, nports @ abi.s1, i_s @ abi.s2, cnt_s @ abi.s3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                addr @t0, g_op_base
                op_s = mem64[t0]
                addr @t0, g_max_ports
                nports:32 = mem32[t0]
                cnt_s = 0
                if op_s ~= 0 then
                    invoke drv.mmio_barrier
                    i_s = 0
                    while i_s <u nports do
                        t0 := i_s
                        t0 <<= 4
                        t0 += XHCI_OP_PORTSC_BASE
                        t0 += op_s
                        t1:32 = mem32[t0]
                        t1 &= XHCI_PORTSC_CCS
                        if t1 ~= 0 then
                            cnt_s += 1
                        end
                        i_s += 1
                    end
                end
                r0 := cnt_s
            end
            ret
        end

    // xhci_ev_pop(arg0=out_trb_va) -> ret0=1 if event popped else 0
    align 4
    xhci_ev_pop:
        do
            let out_s @ abi.s0, idx_s @ abi.s1, ccs_s @ abi.s2, trb_s @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                out_s := a0
                addr @t0, g_ev_idx
                idx_s:32 = mem32[t0]
                addr @t0, g_ev_ccs
                ccs_s:32 = mem32[t0]

                a1 := idx_s
                a1 <<= 4
                addr @t0, g_ev_va
                trb_s = mem64[t0]
                trb_s += a1

                addr @t0, g_ev_dma
                a0 = mem64[t0]
                a2 = XhciTrb.SIZE
                a3 = devt.DMA_SYNC_FOR_CPU
                invoke drv.dmabuf_sync
                invoke drv.mmio_barrier

                t0:32 = mem32[trb_s + XhciTrb.control]
                t1 := t0
                t1 &= 1
                if t1 ~= ccs_s then
                    r0 = 0
                    goto .done
                end

                t1 = mem64[trb_s + XhciTrb.param]
                mem64[out_s + XhciTrb.param] = t1
                t1:32 = mem32[trb_s + XhciTrb.status]
                mem32[out_s + XhciTrb.status] = t1:32
                mem32[out_s + XhciTrb.control] = t0:32

                idx_s += 1
                if idx_s >=u XHCI_RING_TRBS then
                    idx_s = 0
                    ccs_s ^= 1
                end
                addr @t0, g_ev_idx
                mem32[t0] = idx_s:32
                addr @t0, g_ev_ccs
                mem32[t0] = ccs_s:32

                // Update Interrupter 0 ERDP | EHB (bit 3)
                addr @t0, g_ev_iova
                a1 = mem64[t0]
                t1 := idx_s
                t1 <<= 4
                a1 += t1
                a1 |= XHCI_ERDP_EHB
                addr @t0, g_ir0_base
                a0 = mem64[t0]
                a0 += XHCI_IR_ERDP
                invoke xhci_wr64

                r0 = 1
            .done:
            end
            ret
        end

    // xhci_run_noop() -> (ret0=cc, ret1=err)
    // Submits a real xHCI NO-OP Command TRB (type=23) on Command Ring, rings Host Controller Doorbell 0,
    // and verifies the real Command Completion Event TRB (type=33, CC==1 SUCCESS) on the Event Ring!
    align 4
    xhci_run_noop:
        do
            let idx_s @ abi.s0, pcs_s @ abi.s1, t0_s @ abi.s2, spins @ abi.s3, cc_s @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ev: XhciTrb), align 16
                addr @t0, g_cmd_idx
                idx_s:32 = mem32[t0]
                addr @t0, g_cmd_pcs
                pcs_s:32 = mem32[t0]

                // Write NO-OP Command TRB (type 23) at g_cmd_va + idx_s * 16
                a1 := idx_s
                a1 <<= 4
                addr @t0, g_cmd_va
                t0 = mem64[t0]
                t0 += a1
                t1 = 0
                mem64[t0 + XhciTrb.param] = t1
                mem32[t0 + XhciTrb.status] = t1:32
                t1 = (TRB_TYPE_NOOP_CMD << 10)
                t1 |= pcs_s
                mem32[t0 + XhciTrb.control] = t1:32

                addr @t0, g_cmd_dma
                a0 = mem64[t0]
                a2 = XhciTrb.SIZE
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke drv.dmabuf_sync

                // Advance producer index; update Link TRB at slot 255 & toggle PCS on wrap
                idx_s += 1
                if idx_s >=u XHCI_RING_USABLE then
                    addr @t0, g_cmd_va
                    t0 = mem64[t0]
                    t0 += XHCI_RING_USABLE * XhciTrb.SIZE
                    addr @t1, g_cmd_iova
                    t1 = mem64[t1]
                    mem64[t0 + XhciTrb.param] = t1
                    t1 = 0
                    mem32[t0 + XhciTrb.status] = t1:32
                    t1 = (TRB_TYPE_LINK << 10) | TRB_FLAG_TC
                    t1 |= pcs_s
                    mem32[t0 + XhciTrb.control] = t1:32

                    addr @t0, g_cmd_dma
                    a0 = mem64[t0]
                    a1 = XHCI_RING_USABLE * XhciTrb.SIZE
                    a2 = XhciTrb.SIZE
                    a3 = devt.DMA_SYNC_FOR_DEV
                    invoke drv.dmabuf_sync

                    idx_s = 0
                    pcs_s ^= 1
                end

                addr @t0, g_cmd_idx
                mem32[t0] = idx_s:32
                addr @t0, g_cmd_pcs
                mem32[t0] = pcs_s:32

                // Ring Host Controller Command Doorbell 0 (slot 0, target 0)
                invoke drv.mmio_barrier
                addr @t0, g_db_base
                t0 = mem64[t0]
                t1 = 0
                mem32[t0] = t1:32
                invoke drv.mmio_barrier

                // Wait for Command Completion Event TRB (type=33) on Event Ring
                a0 = sc.SYS_CLOCK_MONOTONIC
                a1 = 0
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                t0_s := r0
                spins = 0

                while spins <u 2000 do
                    addr_stack @a0, frame.ev
                    invoke xhci_ev_pop
                    if r0 ~= 0 then
                        t0:32 = mem32[stack + frame.ev + XhciTrb.control]
                        t0 >>= 10
                        t0 &= 0x3f
                        if t0 == TRB_TYPE_CMD_COMP_EV then
                            cc_s:32 = mem32[stack + frame.ev + XhciTrb.status]
                            cc_s >>= 24
                            cc_s &= 0xff
                            addr @t0, g_last_cc
                            mem32[t0] = cc_s:32
                            invoke xhci_ack_irq
                            if cc_s == XHCI_CC_SUCCESS then
                                addr @t0, g_noop_completions
                                t1 = mem64[t0]
                                t1 += 1
                                mem64[t0] = t1
                                r0 := cc_s
                                r1 = err.OK
                            else
                                r0 := cc_s
                                r1 = err.ERR_IO
                            end
                            goto .done
                        end
                        // Skip Port Status Change / other asynchronous Event TRBs cleanly
                        continue
                    end

                    spins += 1
                    if spins <=u 16 then
                        if_arch x86
                            pause
                        elseif_arch aarch64
                            yield
                        end
                    else
                        a0 = sc.SYS_CLOCK_MONOTONIC
                        a1 = 0
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                        t0 := r0
                        t0 -= t0_s
                        movi @t1, XHCI_CMD_TIMEOUT_NS
                        if t0 >=u t1 then
                            r0 = 0
                            r1 = err.ERR_TIMED_OUT
                            goto .done
                        end
                        movi @a0, XHCI_SLEEP_STEP_NS
                        invoke xhci_sleep_ns
                    end
                end
                r0 = 0
                r1 = err.ERR_TIMED_OUT
            .done:
            end
            ret
        end

    // xhci_hw_quiesce() — halts controller (USBCMD.RS = 0) & waits for USBSTS.HCH == 1
    align 4
    xhci_hw_quiesce:
        do
            let op_s @ abi.s0, i_s @ abi.s1
            let a0 @ abi.arg0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @t0, g_op_base
                op_s = mem64[t0]
                if op_s ~= 0 then
                    t0:32 = mem32[op_s + XHCI_OP_USBCMD]
                    movi @t1, 0xfffffff8                // clear RS, HCRST, INTE
                    t0 &= t1
                    mem32[op_s + XHCI_OP_USBCMD] = t0:32
                    invoke drv.mmio_barrier

                    i_s = 200
                    while i_s ~= 0 do
                        invoke drv.mmio_barrier
                        t0:32 = mem32[op_s + XHCI_OP_USBSTS]
                        t0 &= XHCI_STS_HCH
                        if t0 ~= 0 then
                            break
                        end
                        movi @a0, XHCI_SLEEP_STEP_NS
                        invoke xhci_sleep_ns
                        i_s -= 1
                    end
                end
            end
            ret
        end

    // xhci_hw_init() -> ret0=err
    align 4
    xhci_hw_init:
        do
            let bar_s @ abi.s0, op_s @ abi.s1, ir0_s @ abi.s2, i_s @ abi.s3, nsp_s @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(tmp_iova: u64), align 16
                // 1. Verify PCIe class code == 0x0c0330 (xHCI) & claim raw PCIe ownership
                movi @a0, drv.H_DRV_PCI
                a1 = 0x08
                invoke drv.pci_cfg_read32
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                r0 >>= 8
                movi @t0, XHCI_PCI_CLASS
                if r0 ~= t0 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end

                movi @a0, drv.H_DRV_PCI
                invoke drv.pci_claim_raw
                if r0 ~= err.OK then
                    goto .done
                end

                // 2. Map BAR0 UC once
                addr @t0, g_bar0_va
                bar_s = mem64[t0]
                if bar_s == 0 then
                    movi @a0, drv.H_DRV_PCI
                    a1 = 0
                    a2 = 0
                    addr @a3, g_bar0_vmo
                    addr @a4, g_bar0_size
                    invoke drv.pci_map_bar
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    bar_s := r0
                    addr @t0, g_bar0_va
                    mem64[t0] = bar_s
                end

                // 3. Enable PCI MEM_SPACE | BUS_MASTER (and clear INTX_DISABLE on aarch64)
                movi @a0, drv.H_DRV_PCI
                a1 = 0x04
                invoke drv.pci_cfg_read32
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                a2 := r0
                a2 &= 0xffff
                a2 |= 0x06
                t0 = drv.DRV_IS_ARM64
                if t0 ~= 0 then
                    movi @t1, 0xfffffbff
                    a2 &= t1
                end
                movi @a0, drv.H_DRV_PCI
                a1 = 0x04
                invoke drv.pci_cfg_write32
                if r0 ~= err.OK then
                    goto .done
                end

                // 4. Read Capability Registers: CAPLENGTH, HCSPARAMS1, HCSPARAMS2, DBOFF, RTSOFF
                invoke drv.mmio_barrier
                t0 = mem8[bar_s + XHCI_CAP_CAPLENGTH]
                if t0 <u 0x20 then
                    r0 = err.ERR_IO
                    goto .done
                end
                op_s := bar_s
                op_s += t0
                addr @t0, g_op_base
                mem64[t0] = op_s

                t0:32 = mem32[bar_s + XHCI_CAP_HCSPARAMS1]
                t1 := t0
                t1 &= 0xff                              // MaxSlots
                if t1 == 0 then
                    r0 = err.ERR_IO
                    goto .done
                end
                if t1 >u XHCI_MAX_SLOTS_CAP then
                    t1 = XHCI_MAX_SLOTS_CAP
                end
                addr @a0, g_max_slots
                mem32[a0] = t1:32

                t1 := t0
                t1 >>= 24
                t1 &= 0xff                              // MaxPorts
                if t1 >u XHCI_MAX_PORTS_CAP then
                    t1 = XHCI_MAX_PORTS_CAP
                end
                addr @a0, g_max_ports
                mem32[a0] = t1:32

                // HCSPARAMS2: MaxScratchpadBufs = (([25:21] << 5) | [31:27])
                t0:32 = mem32[bar_s + XHCI_CAP_HCSPARAMS2]
                nsp_s := t0
                nsp_s >>= 21
                nsp_s &= 0x1f
                nsp_s <<= 5
                t1 := t0
                t1 >>= 27
                t1 &= 0x1f
                nsp_s |= t1
                if nsp_s >u XHCI_MAX_SCRATCHPADS then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end

                t0:32 = mem32[bar_s + XHCI_CAP_DBOFF]
                movi @t1, 0xfffffffc
                t0 &= t1
                if t0 == 0 then
                    r0 = err.ERR_IO
                    goto .done
                end
                t0 += bar_s
                addr @t1, g_db_base
                mem64[t1] = t0

                t0:32 = mem32[bar_s + XHCI_CAP_RTSOFF]
                movi @t1, 0xffffffe0
                t0 &= t1
                if t0 == 0 then
                    r0 = err.ERR_IO
                    goto .done
                end
                t0 += bar_s
                addr @t1, g_rt_base
                mem64[t1] = t0
                ir0_s := t0
                ir0_s += XHCI_IR0_OFF
                addr @t1, g_ir0_base
                mem64[t1] = ir0_s

                // Verify 4 KiB page size support (PAGESIZE bit 0)
                t0:32 = mem32[op_s + XHCI_OP_PAGESIZE]
                t0 &= 1
                if t0 == 0 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end

                // 5. Wait USBSTS.CNR == 0 before touching operational registers
                i_s = 500
                while i_s ~= 0 do
                    invoke drv.mmio_barrier
                    t0:32 = mem32[op_s + XHCI_OP_USBSTS]
                    t0 &= XHCI_STS_CNR
                    if t0 == 0 then
                        break
                    end
                    movi @a0, XHCI_SLEEP_STEP_NS
                    invoke xhci_sleep_ns
                    i_s -= 1
                end
                if i_s == 0 then
                    r0 = err.ERR_TIMED_OUT
                    goto .done
                end

                // 6. Halt controller (USBCMD.RS = 0, wait USBSTS.HCH == 1)
                t0:32 = mem32[op_s + XHCI_OP_USBCMD]
                movi @t1, 0xfffffffe
                t0 &= t1
                mem32[op_s + XHCI_OP_USBCMD] = t0:32
                invoke drv.mmio_barrier

                i_s = 200
                while i_s ~= 0 do
                    invoke drv.mmio_barrier
                    t0:32 = mem32[op_s + XHCI_OP_USBSTS]
                    t0 &= XHCI_STS_HCH
                    if t0 ~= 0 then
                        break
                    end
                    movi @a0, XHCI_SLEEP_STEP_NS
                    invoke xhci_sleep_ns
                    i_s -= 1
                end
                if i_s == 0 then
                    r0 = err.ERR_TIMED_OUT
                    goto .done
                end

                // 7. Reset controller (USBCMD.HCRST = 1, wait HCRST == 0 && USBSTS.CNR == 0)
                t0 = XHCI_CMD_HCRST
                mem32[op_s + XHCI_OP_USBCMD] = t0:32
                invoke drv.mmio_barrier

                i_s = 500
                while i_s ~= 0 do
                    invoke drv.mmio_barrier
                    t0:32 = mem32[op_s + XHCI_OP_USBCMD]
                    t0 &= XHCI_CMD_HCRST
                    if t0 == 0 then
                        t1:32 = mem32[op_s + XHCI_OP_USBSTS]
                        t1 &= XHCI_STS_CNR
                        if t1 == 0 then
                            break
                        end
                    end
                    movi @a0, XHCI_SLEEP_STEP_NS
                    invoke xhci_sleep_ns
                    i_s -= 1
                end
                if i_s == 0 then
                    r0 = err.ERR_TIMED_OUT
                    goto .done
                end

                // 8. Allocate (or zero-reuse) DCBAA, optional Scratchpad, Command Ring, Event Ring, ERST
                addr @t0, g_dcbaa_va
                a0 = mem64[t0]
                if a0 == 0 then
                    movi @a0, drv.H_DRV_PCI
                    movi @a1, typ.PAGE_SIZE
                    a2 = devt.DMA_DIR_BIDIR
                    addr @a3, g_dcbaa_vmo
                    addr @a4, g_dcbaa_dma
                    addr @a5, g_dcbaa_iova
                    invoke drv.dmabuf_alloc
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    addr @t0, g_dcbaa_va
                    mem64[t0] = r0
                else
                    movi @a1, typ.PAGE_SIZE
                    invoke mem.zero
                end

                if nsp_s ~= 0 then
                    addr @t0, g_spa_va
                    a0 = mem64[t0]
                    if a0 == 0 then
                        movi @a0, drv.H_DRV_PCI
                        movi @a1, typ.PAGE_SIZE
                        a2 = devt.DMA_DIR_BIDIR
                        addr @a3, g_spa_vmo
                        addr @a4, g_spa_dma
                        addr @a5, g_spa_iova
                        invoke drv.dmabuf_alloc
                        if r1 ~= err.OK then
                            r0 := r1
                            goto .done
                        end
                        addr @t0, g_spa_va
                        mem64[t0] = r0
                    else
                        movi @a1, typ.PAGE_SIZE
                        invoke mem.zero
                    end

                    addr @t0, g_spb_va
                    a0 = mem64[t0]
                    if a0 == 0 then
                        a1 := nsp_s
                        a1 <<= typ.PAGE_SHIFT
                        addr @t0, g_spb_bytes
                        mem64[t0] = a1
                        movi @a0, drv.H_DRV_PCI
                        a2 = devt.DMA_DIR_BIDIR
                        addr @a3, g_spb_vmo
                        addr @a4, g_spb_dma
                        addr_stack @a5, frame.tmp_iova
                        invoke drv.dmabuf_alloc
                        if r1 ~= err.OK then
                            r0 := r1
                            goto .done
                        end
                        addr @t0, g_spb_va
                        mem64[t0] = r0
                    else
                        addr @t0, g_spb_bytes
                        a1 = mem64[t0]
                        invoke mem.zero
                    end

                    // Populate Scratchpad Buffer Array with every page IOVA & set DCBAA[0]
                    i_s = 0
                    while i_s <u nsp_s do
                        movi @a0, drv.H_DRV_PCI
                        addr @t0, g_spb_dma
                        a1 = mem64[t0]
                        a2 := i_s
                        invoke drv.dmabuf_page_iova
                        if r1 ~= err.OK then
                            r0 := r1
                            goto .done
                        end
                        addr @t0, g_spa_va
                        t0 = mem64[t0]
                        mem64[t0 + i_s * 8] = r0
                        i_s += 1
                    end

                    addr @t0, g_spb_dma
                    a0 = mem64[t0]
                    a1 = 0
                    addr @t0, g_spb_bytes
                    a2 = mem64[t0]
                    a3 = devt.DMA_SYNC_FOR_DEV
                    invoke drv.dmabuf_sync

                    addr @t0, g_spa_dma
                    a0 = mem64[t0]
                    a1 = 0
                    movi @a2, typ.PAGE_SIZE
                    a3 = devt.DMA_SYNC_FOR_DEV
                    invoke drv.dmabuf_sync

                    addr @t0, g_dcbaa_va
                    t0 = mem64[t0]
                    addr @t1, g_spa_iova
                    t1 = mem64[t1]
                    mem64[t0 + 0] = t1
                end

                addr @t0, g_dcbaa_dma
                a0 = mem64[t0]
                a1 = 0
                movi @a2, typ.PAGE_SIZE
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke drv.dmabuf_sync

                // Command Ring (256 TRBs, Link TRB at slot 255)
                addr @t0, g_cmd_va
                a0 = mem64[t0]
                if a0 == 0 then
                    movi @a0, drv.H_DRV_PCI
                    movi @a1, typ.PAGE_SIZE
                    a2 = devt.DMA_DIR_BIDIR
                    addr @a3, g_cmd_vmo
                    addr @a4, g_cmd_dma
                    addr @a5, g_cmd_iova
                    invoke drv.dmabuf_alloc
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    addr @t0, g_cmd_va
                    mem64[t0] = r0
                else
                    movi @a1, typ.PAGE_SIZE
                    invoke mem.zero
                end

                addr @t0, g_cmd_va
                t0 = mem64[t0]
                t0 += XHCI_RING_USABLE * XhciTrb.SIZE
                addr @t1, g_cmd_iova
                t1 = mem64[t1]
                mem64[t0 + XhciTrb.param] = t1
                t1 = 0
                mem32[t0 + XhciTrb.status] = t1:32
                t1 = (TRB_TYPE_LINK << 10) | TRB_FLAG_TC | 1
                mem32[t0 + XhciTrb.control] = t1:32

                addr @t0, g_cmd_dma
                a0 = mem64[t0]
                a1 = 0
                movi @a2, typ.PAGE_SIZE
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke drv.dmabuf_sync

                t1 = 0
                addr @t0, g_cmd_idx
                mem32[t0] = t1:32
                t1 = 1
                addr @t0, g_cmd_pcs
                mem32[t0] = t1:32

                // Event Ring (256 TRBs, zeroed & synced FOR_CPU to flush zeroes + invalidate)
                addr @t0, g_ev_va
                a0 = mem64[t0]
                if a0 == 0 then
                    movi @a0, drv.H_DRV_PCI
                    movi @a1, typ.PAGE_SIZE
                    a2 = devt.DMA_DIR_BIDIR
                    addr @a3, g_ev_vmo
                    addr @a4, g_ev_dma
                    addr @a5, g_ev_iova
                    invoke drv.dmabuf_alloc
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    addr @t0, g_ev_va
                    mem64[t0] = r0
                else
                    movi @a1, typ.PAGE_SIZE
                    invoke mem.zero
                end

                addr @t0, g_ev_dma
                a0 = mem64[t0]
                a1 = 0
                movi @a2, typ.PAGE_SIZE
                a3 = devt.DMA_SYNC_FOR_CPU
                invoke drv.dmabuf_sync

                t1 = 0
                addr @t0, g_ev_idx
                mem32[t0] = t1:32
                t1 = 1
                addr @t0, g_ev_ccs
                mem32[t0] = t1:32

                // ERST (1 segment pointing to Event Ring)
                addr @t0, g_erst_va
                a0 = mem64[t0]
                if a0 == 0 then
                    movi @a0, drv.H_DRV_PCI
                    movi @a1, typ.PAGE_SIZE
                    a2 = devt.DMA_DIR_BIDIR
                    addr @a3, g_erst_vmo
                    addr @a4, g_erst_dma
                    addr @a5, g_erst_iova
                    invoke drv.dmabuf_alloc
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    addr @t0, g_erst_va
                    mem64[t0] = r0
                else
                    movi @a1, typ.PAGE_SIZE
                    invoke mem.zero
                end

                addr @t0, g_erst_va
                t0 = mem64[t0]
                addr @t1, g_ev_iova
                t1 = mem64[t1]
                mem64[t0 + XhciErstEntry.ring_base] = t1
                t1 = XHCI_RING_TRBS
                mem32[t0 + XhciErstEntry.ring_size] = t1:32
                t1 = 0
                mem32[t0 + XhciErstEntry.reserved] = t1:32

                addr @t0, g_erst_dma
                a0 = mem64[t0]
                a1 = 0
                a2 = XhciErstEntry.SIZE
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke drv.dmabuf_sync

                // 9. Program CONFIG, DCBAAP, CRCR, and Interrupter 0 (ERSTSZ, ERDP, ERSTBA, IMOD, IMAN)
                addr @t0, g_max_slots
                t0:32 = mem32[t0]
                mem32[op_s + XHCI_OP_CONFIG] = t0:32
                invoke drv.mmio_barrier

                a0 := op_s
                a0 += XHCI_OP_DCBAAP
                addr @t0, g_dcbaa_iova
                a1 = mem64[t0]
                invoke xhci_wr64

                a0 := op_s
                a0 += XHCI_OP_CRCR
                addr @t0, g_cmd_iova
                a1 = mem64[t0]
                a1 |= 1                                 // RCS = 1
                invoke xhci_wr64

                t0 = 1
                mem32[ir0_s + XHCI_IR_ERSTSZ] = t0:32
                invoke drv.mmio_barrier

                a0 := ir0_s
                a0 += XHCI_IR_ERDP
                addr @t0, g_ev_iova
                a1 = mem64[t0]
                invoke xhci_wr64

                a0 := ir0_s
                a0 += XHCI_IR_ERSTBA
                addr @t0, g_erst_iova
                a1 = mem64[t0]
                invoke xhci_wr64

                t0 = 0
                mem32[ir0_s + XHCI_IR_IMOD] = t0:32
                t0 = XHCI_IMAN_IE | XHCI_IMAN_IP
                mem32[ir0_s + XHCI_IR_IMAN] = t0:32
                invoke drv.mmio_barrier

                // 10. Start controller (USBCMD = RS | INTE), wait USBSTS.HCH == 0
                t0 = XHCI_CMD_RS | XHCI_CMD_INTE
                mem32[op_s + XHCI_OP_USBCMD] = t0:32
                invoke drv.mmio_barrier

                i_s = 200
                while i_s ~= 0 do
                    invoke drv.mmio_barrier
                    t0:32 = mem32[op_s + XHCI_OP_USBSTS]
                    t0 &= XHCI_STS_HCH
                    if t0 == 0 then
                        break
                    end
                    movi @a0, XHCI_SLEEP_STEP_NS
                    invoke xhci_sleep_ns
                    i_s -= 1
                end
                if i_s == 0 then
                    r0 = err.ERR_TIMED_OUT
                    goto .done
                end

                invoke xhci_ack_irq

                // 11. Self-test live hardware rings with a real xHCI NO-OP Command TRB (type=23 -> CC==1)!
                invoke xhci_run_noop
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    align 4
    xhci_bind_active:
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
    xhci_unbind_active:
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

    // xhci_send_ho(arg0=op, arg1=epoch, arg2=aux, arg3=opt_vmo_h) -> ret0=err
    align 4
    xhci_send_ho:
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

    // xhci_handle_client() -> ret0=1 if message handled, 0 if none pending
    // Speaks GINP001 (DrvXhciReq 16B / DrvXhciResp 32B)
    align 4
    xhci_handle_client:
        do
            let mlen_s @ abi.s0, op_s @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, align 16
                movi @a0, drv.H_DRV_CLIENT
                addr @a1, g_req_buf
                a2 = 64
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
                if mlen_s <u DrvXhciReq.SIZE then
                    r0 = 1
                    goto .done
                end

                addr @t0, g_req_buf
                t1:32 = mem32[t0 + DrvXhciReq.magic]
                movi @a0, DRV_XHCI_MAGIC
                if t1:32 ~= a0:32 then
                    r0 = 1
                    goto .done
                end

                op_s = mem16[t0 + DrvXhciReq.op]

                addr @a0, g_resp_buf
                a1 = DrvXhciResp.SIZE
                invoke mem.zero
                addr @t0, g_resp_buf
                movi @t1, DRV_XHCI_MAGIC
                mem32[t0 + DrvXhciResp.magic] = t1:32
                addr @t1, g_req_buf
                a0 = mem64[t1 + DrvXhciReq.seq]
                mem64[t0 + DrvXhciResp.seq] = a0
                addr @t1, g_max_slots
                a0:32 = mem32[t1]
                mem16[t0 + DrvXhciResp.max_slots] = a0
                addr @t1, g_max_ports
                a0:32 = mem32[t1]
                mem16[t0 + DrvXhciResp.max_ports] = a0
                addr @t1, g_epoch
                a0 = mem64[t1]
                mem32[t0 + DrvXhciResp.gen] = a0:32

                if op_s == DRV_XHCI_OP_INFO then
                    t1 = err.OK
                    mem32[t0 + DrvXhciResp.status] = t1:32
                elseif op_s == DRV_XHCI_OP_PING_CMD then
                    invoke xhci_run_noop
                    addr @t0, g_resp_buf
                    mem32[t0 + DrvXhciResp.status] = r1:32
                    if r1 == err.OK then
                        addr @t1, g_reqs
                        a0 = mem64[t1]
                        a0 += 1
                        mem64[t1] = a0
                    end
                else
                    t1 = err.ERR_UNSUPPORTED
                    mem32[t0 + DrvXhciResp.status] = t1:32
                end

                // Populate live connected port count, last completion code, and total NO-OP completions
                invoke xhci_count_connected_ports
                addr @t0, g_resp_buf
                mem16[t0 + DrvXhciResp.connected_ports] = r0
                addr @t1, g_last_cc
                a0:32 = mem32[t1]
                mem16[t0 + DrvXhciResp.last_cc] = a0
                addr @t1, g_noop_completions
                a0 = mem64[t1]
                mem32[t0 + DrvXhciResp.noop_completions] = a0:32

                movi @a0, drv.H_DRV_CLIENT
                addr @a1, g_resp_buf
                a2 = DrvXhciResp.SIZE
                a3 = 0
                a4 = 0
                invoke drv.chan_send_msg
                r0 = 1
            .done:
            end
            ret
        end

    // xhci_handle_handover() -> ret0=0 none, 1 handled, 2 retire
    align 4
    xhci_handle_handover:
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
                    invoke xhci_send_ho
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

                // ---- HO_OP_PREPARE: unbind, halt USBCMD.RS=0, seal HandoverBlob (HO_SVC_DRV_INP) ----
                invoke xhci_unbind_active
                invoke xhci_hw_quiesce

                a0 = handover.HO_SVC_DRV_INP
                a1 := ep_s
                addr @t0, g_reqs
                a2 = mem64[t0]
                addr @t0, g_noop_completions
                a3 = mem64[t0]
                a4 = 0
                invoke drv.handover_seal_blob
                if r1 ~= err.OK then
                    a2 := r1
                    a0 = handover.HO_OP_CHECKPOINT_FAIL
                    a1 := ep_s
                    a3 = 0
                    invoke xhci_send_ho
                    invoke xhci_hw_init
                    invoke xhci_bind_active
                    r0 = 1
                    goto .done
                end

                a3 := r0
                a0 = handover.HO_OP_CHECKPOINT_OK
                a1 := ep_s
                a2 = drv.DRV_HANDOVER_BLOB_BYTES
                invoke xhci_send_ho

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
                    invoke xhci_send_ho
                    goto .quiesced_wait
                end
                if op_s:32 == handover.HO_OP_RETIRE then
                    r0 = 2
                    goto .done
                end
                if op_s:32 == handover.HO_OP_RESUME_LOCAL then
                    invoke xhci_hw_init
                    if r0 ~= err.OK then
                        a2 := r0
                        a0 = handover.HO_OP_CHECKPOINT_FAIL
                        a1 := ep_s
                        a3 = 0
                        invoke xhci_send_ho
                        r0 = 2
                        goto .done
                    end
                    invoke xhci_bind_active
                    a0 = handover.HO_OP_READY
                    a1 := ep_s
                    a2 = 0
                    a3 = 0
                    invoke xhci_send_ho
                    r0 = 1
                    goto .done
                end
                goto .quiesced_wait
            .done:
            end
            ret
        end

    // xhci_wait_activate() -> ret0=err
    align 4
    xhci_wait_activate:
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
                    invoke xhci_send_ho
                    goto .wait_loop
                end
                if t1:32 ~= handover.HO_OP_ACTIVATE then
                    goto .wait_loop
                end

                if hcnt_s >=u 1 then
                    addr @t0, g_ho_h
                    a0 = mem64[t0]
                    a1 = handover.HO_SVC_DRV_INP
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
                        invoke xhci_send_ho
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
                    a0 = mem64[t0 + drv.DriverHandoverPayload.aux0]
                    addr @t1, g_noop_completions
                    mem64[t1] = a0
                else
                    addr @t1, g_epoch
                    mem64[t1] = ep_s
                end

                invoke xhci_hw_init
                if r0 ~= err.OK then
                    ep_s := r0
                    a0 = handover.HO_OP_CHECKPOINT_FAIL
                    addr @t0, g_epoch
                    a1 = mem64[t0]
                    a2 := ep_s
                    a3 = 0
                    invoke xhci_send_ho
                    r0 := ep_s
                    goto .done
                end

                invoke xhci_bind_active
                a0 = handover.HO_OP_READY
                addr @t0, g_epoch
                a1 = mem64[t0]
                a2 = 0
                a3 = 0
                invoke xhci_send_ho
                r0 = err.OK
            .done:
            end
            ret
        end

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
                    invoke xhci_wait_activate
                    if r0 ~= err.OK then
                        goto .exit_err
                    end
                else
                    invoke xhci_hw_init
                    if r0 ~= err.OK then
                        goto .exit_err
                    end
                    invoke xhci_bind_active
                end

            .main_loop:
                invoke xhci_handle_handover
                if r0 == 2 then
                    goto .exit_ok
                end
                if r0 == 1 then
                    goto .main_loop
                end

                invoke xhci_handle_client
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
                        invoke xhci_ack_irq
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

    emit drv.text
    emit handover.text
    emit crc.text
    emit usys.text
    emit mem.text
end
