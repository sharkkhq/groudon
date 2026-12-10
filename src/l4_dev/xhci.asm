// src/l4_dev/xhci.asm — L4 DEV: Bare-Metal xHCI USB 3.0 Host Controller & USB HID Keyboard/Mouse Driver
// Dual-arch (x86_64 + aarch64), CSZ 32/64B contexts, Scratchpad buffers, non-coherent DMA cache sync.

import "std/mem.asm" as smem
import "l0/errors.asm" as err
import "l0/types.asm" as typ
import "l0/dev_types.asm" as devt
import "l1/mmio.asm" as mmio
import "l1/timer.asm" as timer
import "l2/pmm.asm" as pmm

// ---- xHCI Capability Register Offsets (from bar0_va) ----
XHCI_CAP_CAPLENGTH      = 0x00
XHCI_CAP_HCIVERSION     = 0x02
XHCI_CAP_HCSPARAMS1     = 0x04
XHCI_CAP_HCSPARAMS2     = 0x08
XHCI_CAP_HCCPARAMS1     = 0x10
XHCI_CAP_DBOFF          = 0x14
XHCI_CAP_RTSOFF         = 0x18

// ---- xHCI Operational Register Offsets (from op_base) ----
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
XHCI_PORTSC_PED         = 1 << 1
XHCI_PORTSC_PR          = 1 << 4
XHCI_PORTSC_PP          = 1 << 9
XHCI_PORTSC_PRC         = 1 << 21
XHCI_PORTSC_RW1C_MASK   = 0x00fe0000

// ---- Interrupter 0 Register Offsets (from rt_base + 0x20) ----
XHCI_IR0_OFF            = 0x20
XHCI_IR_IMAN            = 0x00
XHCI_IR_IMOD            = 0x04
XHCI_IR_ERSTSZ          = 0x08
XHCI_IR_ERSTBA          = 0x10
XHCI_IR_ERDP            = 0x18
XHCI_IMAN_IP            = 1 << 0
XHCI_IMAN_IE            = 1 << 1
XHCI_ERDP_EHB           = 1 << 3

// ---- TRB Types & Flags ----
TRB_TYPE_NORMAL         = 1
TRB_TYPE_SETUP          = 2
TRB_TYPE_DATA           = 3
TRB_TYPE_STATUS         = 4
TRB_TYPE_LINK           = 6
TRB_TYPE_ENABLE_SLOT    = 9
TRB_TYPE_ADDR_DEV       = 11
TRB_TYPE_CFG_EP         = 12
TRB_TYPE_TRANSFER_EV    = 32
TRB_TYPE_CMD_COMP_EV    = 33

TRB_FLAG_TC             = 1 << 1
TRB_FLAG_ISP            = 1 << 2
TRB_FLAG_IOC            = 1 << 5
TRB_FLAG_IDT            = 1 << 6
TRB_FLAG_DIR_IN         = 1 << 16

XHCI_CC_SUCCESS         = 1
XHCI_CC_SHORT_PACKET    = 13

// ---- USB Speeds, Descriptors & HID Constants ----
USB_SPEED_FS            = 1
USB_SPEED_LS            = 2
USB_SPEED_HS            = 3
USB_SPEED_SS            = 4

USB_DESC_CONFIG         = 2
USB_DESC_IFACE          = 4
USB_DESC_EP             = 5
USB_CLASS_HID           = 3
USB_HID_SUB_BOOT        = 1
USB_HID_PROTO_KBD       = 1
USB_HID_PROTO_MOUSE     = 2

XHCI_HID_KIND_NONE      = 0
XHCI_HID_KIND_KBD       = 1
XHCI_HID_KIND_MOUSE     = 2

// ---- Ring & Table Sizing ----
XHCI_RING_TRBS          = 256               // 256 x 16 B = 4 KiB
XHCI_RING_USABLE        = 255               // slot 255 is Link TRB on producer rings
XHCI_MAX_SLOTS_CAP      = 16
XHCI_MAX_PORTS_CAP      = 16
XHCI_MAX_SCRATCHPADS    = 512               // 1 x 4 KiB scratchpad array page = 512 x 8 B PAs
MAX_XHCI_HID            = 8
XHCI_REPORT_Q_CAP       = 32
XHCI_REPORT_Q_MASK      = 31
XHCI_MAX_CFG_DESC       = 512

// ---- Hardware Structures ----
struct XhciTrb, layout=c
    param:      u64                         // +0x00
    status:     u32                         // +0x08
    control:    u32                         // +0x0C
end
assert XhciTrb.SIZE == 16

struct XhciErstEntry, layout=c
    ring_base:  u64                         // +0x00
    ring_size:  u32                         // +0x08
    reserved:   u32                         // +0x0C
end
assert XhciErstEntry.SIZE == 16

struct XhciHidDev, layout=c
    in_use:     u32                         // +0x00
    kind:       u32                         // +0x04 1=boot kbd, 2=boot mouse/hid
    slot_id:    u32                         // +0x08 1..16
    dci:        u32                         // +0x0C 3..31
    mps:        u32                         // +0x10 1..64
    ring_idx:   u32                         // +0x14 producer enqueue index 0..254
    ring_pcs:   u32                         // +0x18 producer cycle state 0/1
    pad:        u32                         // +0x1C
    ring_pa:    u64                         // +0x20 Interrupt IN transfer ring PA
    ring_va:    u64                         // +0x28 Interrupt IN transfer ring VA
    buf_pa:     u64                         // +0x30 64B report DMA buffer PA
    buf_va:     u64                         // +0x38 64B report DMA buffer VA
end
assert XhciHidDev.SIZE == 64

struct XhciReportItem, layout=c
    kind:       u32                         // +0x00 1=kbd, 2=mouse
    pad0:       u32                         // +0x04
    data:       u8[16]                      // +0x08
    pad1:       u64                         // +0x18
end
assert XhciReportItem.SIZE == 32

struct XhciProbeTmp, layout=c
    port:       u32                         // +0x00
    speed:      u32                         // +0x04
    slot_id:    u32                         // +0x08
    ep0_idx:    u32                         // +0x0C
    ep0_pcs:    u32                         // +0x10
    cfg_val:    u32                         // +0x14
    hid_found:  u32                         // +0x18
    hid_iface:  u32                         // +0x1C
    hid_kind:   u32                         // +0x20
    hid_dci:    u32                         // +0x24
    hid_mps:    u32                         // +0x28
    hid_bival:  u32                         // +0x2C
    dev_ctx_pa: u64                         // +0x30
    in_ctx_pa:  u64                         // +0x38
    in_ctx_va:  u64                         // +0x40
    ep0_pa:     u64                         // +0x48
    ep0_va:     u64                         // +0x50
    buf_pa:     u64                         // +0x58
    buf_va:     u64                         // +0x60
    intr_pa:    u64                         // +0x68
    intr_va:    u64                         // +0x70
end
assert XhciProbeTmp.SIZE == 120

region rodata
    align 4
    xhci_bit32_lut:
        dword 0x00000001, 0x00000002, 0x00000004, 0x00000008, 0x00000010, 0x00000020, 0x00000040, 0x00000080
        dword 0x00000100, 0x00000200, 0x00000400, 0x00000800, 0x00001000, 0x00002000, 0x00004000, 0x00008000
        dword 0x00010000, 0x00020000, 0x00040000, 0x00080000, 0x00100000, 0x00200000, 0x00400000, 0x00800000
        dword 0x01000000, 0x02000000, 0x04000000, 0x08000000, 0x10000000, 0x20000000, 0x40000000, 0x80000000
end

region bss, nobits, align=64
    xhci_bar0_va:       reserve u64
    xhci_op_base:       reserve u64
    xhci_rt_base:       reserve u64
    xhci_ir0_base:      reserve u64
    xhci_db_base:       reserve u64
    xhci_dcbaa_pa:      reserve u64
    xhci_dcbaa_va:      reserve u64
    xhci_cmd_ring_pa:   reserve u64
    xhci_cmd_ring_va:   reserve u64
    xhci_ev_ring_pa:    reserve u64
    xhci_ev_ring_va:    reserve u64
    xhci_erst_pa:       reserve u64
    xhci_erst_va:       reserve u64
    xhci_ctx_stride:    reserve u32         // 32 or 64 bytes (HCCPARAMS1.CSZ)
    xhci_max_slots:     reserve u32
    xhci_max_ports:     reserve u32
    xhci_cmd_idx:       reserve u32
    xhci_cmd_pcs:       reserve u32
    xhci_ev_idx:        reserve u32
    xhci_ev_ccs:        reserve u32
    xhci_online:        reserve u32
    xhci_hid_cnt:       reserve u32
    xhci_rq_head:       reserve u32
    xhci_rq_tail:       reserve u32
    xhci_rq_count:      reserve u32
    xhci_hid_devs:      reserve u8[MAX_XHCI_HID * XhciHidDev.SIZE]
    xhci_report_q:      reserve u8[XHCI_REPORT_Q_CAP * XhciReportItem.SIZE]
    xhci_tmp:           reserve u8[XhciProbeTmp.SIZE]
end

region text
    // xhci_write64(arg0=reg_va, arg1=val_u64) — xHCI §5.5 low-then-high 32-bit MMIO register write
    align 4
    contract xhci_write64
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.t0, flags
        stack_max 32
        stack_net 0
    end
    xhci_write64:
        do
            let in_va @ abi.arg0, in_val @ abi.arg1
            let rva @ abi.s0, val @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, align 16
                rva = in_va
                val = in_val
                a0 := rva
                a1 = val
                movi @t0, 0xffffffff
                a1 &= t0
                invoke mmio.mmio_write32
                a0 = rva
                a0 += 4
                a1 = val
                a1 >>= 32
                invoke mmio.mmio_write32
            end
            ret
        end

    // xhci_init_producer_ring(arg0=ring_pa, arg1=ring_va) — install Link TRB at slot 255 & sync FOR_DEV
    align 4
    contract xhci_init_producer_ring
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, abi.t1, flags
        stack_max 32
        stack_net 0
    end
    xhci_init_producer_ring:
        do
            let rpa @ abi.arg0, rva @ abi.arg1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, align 16
                t0 = rva
                t0 += XHCI_RING_USABLE * XhciTrb.SIZE
                mem64[t0 + XhciTrb.param] = rpa
                t1 = 0
                mem32[t0 + XhciTrb.status] = t1:32
                t1 = (TRB_TYPE_LINK << 10) | TRB_FLAG_TC | 1
                mem32[t0 + XhciTrb.control] = t1:32

                a0 := rva
                a1 = typ.PAGE_SIZE
                a2 = devt.DMA_SYNC_FOR_DEV
                invoke mmio.dma_cache_sync
            end
            ret
        end

    // xhci_cmd_send(arg0=param, arg1=status, arg2=ctrl_no_cycle) — enqueue Command TRB & ring DB 0
    align 4
    contract xhci_cmd_send
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    xhci_cmd_send:
        do
            let in_p @ abi.arg0, in_s @ abi.arg1, in_c @ abi.arg2
            let idx @ abi.s0, pcs @ abi.s1, rva @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                addr @t0, xhci_cmd_idx
                idx:32 = mem32[t0]
                addr @t0, xhci_cmd_pcs
                pcs:32 = mem32[t0]
                addr @t0, xhci_cmd_ring_va
                rva = mem64[t0]

                // Write TRB at rva + idx * 16
                t0 = idx
                t0 <<= 4
                t0 += rva
                mem64[t0 + XhciTrb.param] = in_p
                mem32[t0 + XhciTrb.status] = in_s:32
                t1 = in_c
                t1 |= pcs
                mem32[t0 + XhciTrb.control] = t1:32

                a0 := t0
                a1 = XhciTrb.SIZE
                a2 = devt.DMA_SYNC_FOR_DEV
                invoke mmio.dma_cache_sync

                idx += 1
                if idx >=u XHCI_RING_USABLE then
                    // Update Link TRB cycle bit before wrapping & toggling PCS
                    t0 = rva
                    t0 += XHCI_RING_USABLE * XhciTrb.SIZE
                    addr @t1, xhci_cmd_ring_pa
                    t1 = mem64[t1]
                    mem64[t0 + XhciTrb.param] = t1
                    t1 = 0
                    mem32[t0 + XhciTrb.status] = t1:32
                    t1 = (TRB_TYPE_LINK << 10) | TRB_FLAG_TC
                    t1 |= pcs
                    mem32[t0 + XhciTrb.control] = t1:32
                    a0 := t0
                    a1 = XhciTrb.SIZE
                    a2 = devt.DMA_SYNC_FOR_DEV
                    invoke mmio.dma_cache_sync
                    idx = 0
                    pcs ~= 1
                end

                addr @t0, xhci_cmd_idx
                mem32[t0] = idx:32
                addr @t0, xhci_cmd_pcs
                mem32[t0] = pcs:32

                // Ring Host Controller Command Doorbell (slot 0, target 0)
                addr @t0, xhci_db_base
                a0 = mem64[t0]
                a1 = 0
                invoke mmio.mmio_write32
            end
            ret
        end

    // xhci_ev_pop(arg0=out_trb_va) -> ret0=1 if event popped else 0
    // Drains next ready Event Ring TRB, advances dequeue cursor, updates ERDP | EHB.
    align 4
    contract xhci_ev_pop
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 80
        stack_net 0
    end
    xhci_ev_pop:
        do
            let in_out @ abi.arg0
            let out_va @ abi.s0, idx @ abi.s1, ccs @ abi.s2, trb @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                out_va = in_out
                addr @t0, xhci_ev_idx
                idx:32 = mem32[t0]
                addr @t0, xhci_ev_ccs
                ccs:32 = mem32[t0]
                addr @t0, xhci_ev_ring_va
                trb = mem64[t0]
                t0 = idx
                t0 <<= 4
                trb += t0

                a0 := trb
                a1 = XhciTrb.SIZE
                a2 = devt.DMA_SYNC_FOR_CPU
                invoke mmio.dma_cache_sync

                t0:32 = mem32[trb + XhciTrb.control]
                t1 = t0
                t1 &= 1
                if t1 ~= ccs then
                    r0 = 0
                    goto .done
                end

                // Copy Event TRB to caller buffer
                t1 = mem64[trb + XhciTrb.param]
                mem64[out_va + XhciTrb.param] = t1
                t1:32 = mem32[trb + XhciTrb.status]
                mem32[out_va + XhciTrb.status] = t1:32
                mem32[out_va + XhciTrb.control] = t0:32

                // Advance Event Ring dequeue index & toggle CCS on wrap
                idx += 1
                if idx >=u XHCI_RING_TRBS then
                    idx = 0
                    ccs ~= 1
                end
                addr @t0, xhci_ev_idx
                mem32[t0] = idx:32
                addr @t0, xhci_ev_ccs
                mem32[t0] = ccs:32

                // Update Interrupter 0 ERDP | EHB (bit 3)
                addr @t0, xhci_ev_ring_pa
                a1 = mem64[t0]
                t1 = idx
                t1 <<= 4
                a1 += t1
                a1 |= XHCI_ERDP_EHB
                addr @t0, xhci_ir0_base
                a0 = mem64[t0]
                a0 += XHCI_IR_ERDP
                invoke xhci_write64

                r0 = 1
            .done:
            end
            ret
        end

    // xhci_wait_event(arg0=want_type, arg1=want_slot) -> (ret0=cc, ret1=slot_id)
    // Polls Event Ring up to 200 ms for a matching Command Completion or Transfer Event TRB.
    align 4
    contract xhci_wait_event
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 144
        stack_net 0
    end
    xhci_wait_event:
        do
            let in_type @ abi.arg0, in_slot @ abi.arg1
            let wtype @ abi.s0, wslot @ abi.s1, tries @ abi.s2
            let a0 @ abi.arg0, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(ev: XhciTrb), align 16
                wtype = in_type
                wslot = in_slot
                tries = 4000                        // 4000 x 50 us = 200 ms timeout

                while tries ~= 0 do
                    addr_stack @a0, frame.ev
                    invoke xhci_ev_pop
                    if r0 ~= 0 then
                        t0:32 = mem32[stack + frame.ev + XhciTrb.control]
                        t1 = t0
                        t1 >>= 10
                        t1 &= 0x3f                  // TRB Type
                        if t1 == wtype then
                            t1 = t0
                            t1 >>= 24
                            t1 &= 0xff              // Slot ID
                            if wslot == 0 then
                                r0:32 = mem32[stack + frame.ev + XhciTrb.status]
                                r0 >>= 24
                                r0 &= 0xff
                                r1 := t1
                                goto .done
                            end
                            if t1 == wslot then
                                r0:32 = mem32[stack + frame.ev + XhciTrb.status]
                                r0 >>= 24
                                r0 &= 0xff
                                r1 := t1
                                goto .done
                            end
                        end
                        continue
                    end
                    a0 = 50
                    invoke timer.timer_busy_wait_us
                    tries -= 1
                end
                r0 = 0
                r1 = 0
            .done:
            end
            ret
        end

    // xhci_ep0_push(arg0=param, arg1=status, arg2=ctrl_no_cycle) — push TRB onto xhci_tmp EP0 ring
    align 4
    contract xhci_ep0_push
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    xhci_ep0_push:
        do
            let in_p @ abi.arg0, in_s @ abi.arg1, in_c @ abi.arg2
            let tmp @ abi.s0, idx @ abi.s1, pcs @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                addr @tmp, xhci_tmp
                idx:32 = mem32[tmp + XhciProbeTmp.ep0_idx]
                pcs:32 = mem32[tmp + XhciProbeTmp.ep0_pcs]
                t0 = mem64[tmp + XhciProbeTmp.ep0_va]
                t1 = idx
                t1 <<= 4
                t0 += t1

                mem64[t0 + XhciTrb.param] = in_p
                mem32[t0 + XhciTrb.status] = in_s:32
                t1 = in_c
                t1 |= pcs
                mem32[t0 + XhciTrb.control] = t1:32

                a0 := t0
                a1 = XhciTrb.SIZE
                a2 = devt.DMA_SYNC_FOR_DEV
                invoke mmio.dma_cache_sync

                idx += 1
                if idx >=u XHCI_RING_USABLE then
                    t0 = mem64[tmp + XhciProbeTmp.ep0_va]
                    t0 += XHCI_RING_USABLE * XhciTrb.SIZE
                    t1 = mem64[tmp + XhciProbeTmp.ep0_pa]
                    mem64[t0 + XhciTrb.param] = t1
                    t1 = 0
                    mem32[t0 + XhciTrb.status] = t1:32
                    t1 = (TRB_TYPE_LINK << 10) | TRB_FLAG_TC
                    t1 |= pcs
                    mem32[t0 + XhciTrb.control] = t1:32
                    a0 := t0
                    a1 = XhciTrb.SIZE
                    a2 = devt.DMA_SYNC_FOR_DEV
                    invoke mmio.dma_cache_sync
                    idx = 0
                    pcs ~= 1
                end

                mem32[tmp + XhciProbeTmp.ep0_idx] = idx:32
                mem32[tmp + XhciProbeTmp.ep0_pcs] = pcs:32
            end
            ret
        end

    // xhci_ctrl_xfer(arg0=setup_u64, arg1=data_len, arg2=is_in) -> ret0=err
    // Executes a synchronous USB Control transfer on xhci_tmp.slot_id EP0 using xhci_tmp.buf_pa/va.
    align 4
    contract xhci_ctrl_xfer
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
    xhci_ctrl_xfer:
        do
            let in_setup @ abi.arg0, in_len @ abi.arg1, in_dir @ abi.arg2
            let dlen @ abi.s0, is_in @ abi.s1, tmp @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                dlen = in_len
                is_in = in_dir
                addr @tmp, xhci_tmp

                // 1. Setup Stage TRB (IDT=1; TRT: 0=NoData, 2=OUT, 3=IN)
                a0 := in_setup
                a1 = 8
                a2 = (TRB_TYPE_SETUP << 10) | TRB_FLAG_IDT
                if dlen ~= 0 then
                    if is_in ~= 0 then
                        movi @t0, 3 << 16
                    else
                        movi @t0, 2 << 16
                    end
                    a2 |= t0
                end
                invoke xhci_ep0_push

                // 2. Optional Data Stage TRB
                if dlen ~= 0 then
                    if is_in ~= 0 then
                        a0 = mem64[tmp + XhciProbeTmp.buf_va]
                        a1 := dlen
                        invoke smem.zero
                        a0 = mem64[tmp + XhciProbeTmp.buf_va]
                        a1 := dlen
                        a2 = devt.DMA_SYNC_FOR_DEV
                        invoke mmio.dma_cache_sync
                    end
                    a0 = mem64[tmp + XhciProbeTmp.buf_pa]
                    a1 := dlen
                    a2 = TRB_TYPE_DATA << 10
                    if is_in ~= 0 then
                        movi @t0, TRB_FLAG_DIR_IN
                        a2 |= t0
                    end
                    invoke xhci_ep0_push
                end

                // 3. Status Stage TRB (IOC=1; DIR=0 if IN data stage else DIR=IN)
                a0 = 0
                a1 = 0
                a2 = (TRB_TYPE_STATUS << 10) | TRB_FLAG_IOC
                if dlen == 0 then
                    movi @t0, TRB_FLAG_DIR_IN
                    a2 |= t0
                elseif is_in == 0 then
                    movi @t0, TRB_FLAG_DIR_IN
                    a2 |= t0
                end
                invoke xhci_ep0_push

                // 4. Ring Slot Doorbell for EP0 (dci = 1)
                t0:32 = mem32[tmp + XhciProbeTmp.slot_id]
                t0 <<= 2
                addr @a0, xhci_db_base
                a0 = mem64[a0]
                a0 += t0
                a1 = 1
                invoke mmio.mmio_write32

                // 5. Await Transfer Event TRB for this slot
                a0 = TRB_TYPE_TRANSFER_EV
                a1:32 = mem32[tmp + XhciProbeTmp.slot_id]
                invoke xhci_wait_event
                if r0 ~= XHCI_CC_SUCCESS then
                    if r0 ~= XHCI_CC_SHORT_PACKET then
                        r0 = err.ERR_IO
                        goto .done
                    end
                end

                if dlen ~= 0 then
                    if is_in ~= 0 then
                        a0 = mem64[tmp + XhciProbeTmp.buf_va]
                        a1 := dlen
                        a2 = devt.DMA_SYNC_FOR_CPU
                        invoke mmio.dma_cache_sync
                    end
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    // xhci_queue_hid_trb(arg0=dev_ptr) — queue Normal TRB (IOC|ISP) on HID Interrupt IN ring & ring DB
    align 4
    contract xhci_queue_hid_trb
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    xhci_queue_hid_trb:
        do
            let in_dev @ abi.arg0
            let dev @ abi.s0, idx @ abi.s1, pcs @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                dev = in_dev

                // Zero first 16 bytes of report buffer & sync FOR_DEV
                t0 = mem64[dev + XhciHidDev.buf_va]
                t1 = 0
                mem64[t0 + 0] = t1
                mem64[t0 + 8] = t1
                a0 := t0
                a1 = 64
                a2 = devt.DMA_SYNC_FOR_DEV
                invoke mmio.dma_cache_sync

                idx:32 = mem32[dev + XhciHidDev.ring_idx]
                pcs:32 = mem32[dev + XhciHidDev.ring_pcs]
                t0 = mem64[dev + XhciHidDev.ring_va]
                t1 = idx
                t1 <<= 4
                t0 += t1

                t1 = mem64[dev + XhciHidDev.buf_pa]
                mem64[t0 + XhciTrb.param] = t1
                t1:32 = mem32[dev + XhciHidDev.mps]
                mem32[t0 + XhciTrb.status] = t1:32
                t1 = (TRB_TYPE_NORMAL << 10) | TRB_FLAG_IOC | TRB_FLAG_ISP
                t1 |= pcs
                mem32[t0 + XhciTrb.control] = t1:32

                a0 := t0
                a1 = XhciTrb.SIZE
                a2 = devt.DMA_SYNC_FOR_DEV
                invoke mmio.dma_cache_sync

                idx += 1
                if idx >=u XHCI_RING_USABLE then
                    t0 = mem64[dev + XhciHidDev.ring_va]
                    t0 += XHCI_RING_USABLE * XhciTrb.SIZE
                    t1 = mem64[dev + XhciHidDev.ring_pa]
                    mem64[t0 + XhciTrb.param] = t1
                    t1 = 0
                    mem32[t0 + XhciTrb.status] = t1:32
                    t1 = (TRB_TYPE_LINK << 10) | TRB_FLAG_TC
                    t1 |= pcs
                    mem32[t0 + XhciTrb.control] = t1:32
                    a0 := t0
                    a1 = XhciTrb.SIZE
                    a2 = devt.DMA_SYNC_FOR_DEV
                    invoke mmio.dma_cache_sync
                    idx = 0
                    pcs ~= 1
                end

                mem32[dev + XhciHidDev.ring_idx] = idx:32
                mem32[dev + XhciHidDev.ring_pcs] = pcs:32

                // Ring slot doorbell for Interrupt IN endpoint DCI
                t0:32 = mem32[dev + XhciHidDev.slot_id]
                t0 <<= 2
                addr @a0, xhci_db_base
                a0 = mem64[a0]
                a0 += t0
                a1:32 = mem32[dev + XhciHidDev.dci]
                invoke mmio.mmio_write32
            end
            ret
        end

    // xhci_drain_events() -> ret0=events_drained
    // Drains Transfer Event TRBs from Event Ring, buffers HID reports, and re-arms Interrupt IN TRBs.
    align 4
    contract xhci_drain_events
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 160
        stack_net 0
    end
    xhci_drain_events:
        do
            let drained @ abi.s0, dev @ abi.s1, i @ abi.s2, eslot @ abi.s3, eep @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ev: XhciTrb), align 16
                drained = 0
                while drained <u XHCI_RING_TRBS do
                    addr_stack @a0, frame.ev
                    invoke xhci_ev_pop
                    if r0 == 0 then
                        break
                    end
                    drained += 1

                    t0:32 = mem32[stack + frame.ev + XhciTrb.control]
                    t1 = t0
                    t1 >>= 10
                    t1 &= 0x3f
                    if t1 ~= TRB_TYPE_TRANSFER_EV then
                        continue
                    end

                    eslot = t0
                    eslot >>= 24
                    eslot &= 0xff
                    eep = t0
                    eep >>= 16
                    eep &= 0x1f

                    // Locate matching HID device record
                    addr @dev, xhci_hid_devs
                    i = 0
                    while i <u MAX_XHCI_HID do
                        t0:32 = mem32[dev + XhciHidDev.in_use]
                        if t0:32 ~= 0 then
                            t0:32 = mem32[dev + XhciHidDev.slot_id]
                            if t0 == eslot then
                                t0:32 = mem32[dev + XhciHidDev.dci]
                                if t0 == eep then
                                    break
                                end
                            end
                        end
                        dev += XhciHidDev.SIZE
                        i += 1
                    end
                    if i >=u MAX_XHCI_HID then
                        continue
                    end

                    // Check completion code (Success=1 or Short Packet=13)
                    t0:32 = mem32[stack + frame.ev + XhciTrb.status]
                    t0 >>= 24
                    t0 &= 0xff
                    if t0 == XHCI_CC_SUCCESS then
                        goto .copy_rep
                    end
                    if t0 == XHCI_CC_SHORT_PACKET then
                        goto .copy_rep
                    end
                    goto .rearm

                .copy_rep:
                    a0 = mem64[dev + XhciHidDev.buf_va]
                    a1 = 64
                    a2 = devt.DMA_SYNC_FOR_CPU
                    invoke mmio.dma_cache_sync

                    // Push completed report into xhci_report_q if space available
                    addr @t0, xhci_rq_count
                    t1:32 = mem32[t0]
                    if t1 <u XHCI_REPORT_Q_CAP then
                        addr @a0, xhci_rq_tail
                        a1:32 = mem32[a0]
                        a2 = a1
                        a2 += 1
                        a2 &= XHCI_REPORT_Q_MASK
                        mem32[a0] = a2:32
                        t1 += 1
                        mem32[t0] = t1:32

                        a1 <<= 5                    // * XhciReportItem.SIZE (32)
                        addr @t0, xhci_report_q
                        t0 += a1
                        t1:32 = mem32[dev + XhciHidDev.kind]
                        mem32[t0 + XhciReportItem.kind] = t1:32
                        a0 = mem64[dev + XhciHidDev.buf_va]
                        t1 = mem64[a0 + 0]
                        mem64[t0 + XhciReportItem.data + 0] = t1
                        t1 = mem64[a0 + 8]
                        mem64[t0 + XhciReportItem.data + 8] = t1
                    end

                .rearm:
                    a0 := dev
                    invoke xhci_queue_hid_trb
                end
                r0 := drained
            end
            ret
        end

    // xhci_setup_port(arg0=port_1based, cpu) -> ret0=1 if HID device registered else 0
    // Resets port if needed, enables slot, addresses device, parses HID descriptors, configures Interrupt IN EP.
    align 4
    contract xhci_setup_port
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 288
        stack_net 0
    end
    xhci_setup_port:
        do
            let in_port @ abi.arg0
            let tmp @ abi.s0, port_va @ abi.s1, v @ abi.s2, off @ abi.s3, tot @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                port_va = in_port
                addr @tmp, xhci_tmp
                a0 := tmp
                a1 = XhciProbeTmp.SIZE
                invoke smem.zero
                mem32[tmp + XhciProbeTmp.port] = port_va:32

                // Compute PORTSC address: op_base + 0x400 + (port - 1) * 0x10
                port_va -= 1
                port_va <<= 4
                port_va += XHCI_OP_PORTSC_BASE
                addr @t0, xhci_op_base
                t0 = mem64[t0]
                port_va += t0

                a0 := port_va
                invoke mmio.mmio_read32
                v := r0
                t0 = v
                t0 &= XHCI_PORTSC_CCS
                if t0 == 0 then
                    r0 = 0
                    goto .done
                end

                // USB2 ports arrive with CCS=1, PED=0 -> issue Port Reset (PR), preserving PP & NOT writing PED!
                t0 = v
                t0 &= XHCI_PORTSC_PED
                if t0 == 0 then
                    a0 := port_va
                    a1 = v
                    a1 &= XHCI_PORTSC_PP
                    movi @t0, XHCI_PORTSC_PR | XHCI_PORTSC_PRC
                    a1 |= t0
                    invoke mmio.mmio_write32

                    off = 400                       // up to 200 ms reset wait
                    while off ~= 0 do
                        a0 := port_va
                        invoke mmio.mmio_read32
                        v := r0
                        t0 = v
                        t0 &= XHCI_PORTSC_PR
                        if t0 == 0 then
                            t1 = v
                            movi @a0, XHCI_PORTSC_PRC
                            t1 &= a0
                            if t1 ~= 0 then
                                break
                            end
                        end
                        a0 = 500
                        invoke timer.timer_busy_wait_us
                        off -= 1
                    end
                    if off == 0 then
                        r0 = 0
                        goto .done
                    end

                    // Clear RW1C status change bits while preserving PP
                    a0 := port_va
                    a1 = v
                    a1 &= XHCI_PORTSC_PP
                    movi @t0, XHCI_PORTSC_RW1C_MASK
                    t0 &= v
                    a1 |= t0
                    invoke mmio.mmio_write32

                    // USB 2.0 TRSTRCY (10 ms) device recovery time
                    a0 = 10000
                    invoke timer.timer_busy_wait_us

                    a0 := port_va
                    invoke mmio.mmio_read32
                    v := r0
                    t0 = v
                    t0 &= (XHCI_PORTSC_CCS | XHCI_PORTSC_PED)
                    if t0 ~= (XHCI_PORTSC_CCS | XHCI_PORTSC_PED) then
                        r0 = 0
                        goto .done
                    end
                else
                    // USB3 SuperSpeed port already enabled; clear any pending RW1C status change bits
                    movi @t0, XHCI_PORTSC_RW1C_MASK
                    t0 &= v
                    if t0 ~= 0 then
                        a0 := port_va
                        a1 = v
                        a1 &= XHCI_PORTSC_PP
                        a1 |= t0
                        invoke mmio.mmio_write32
                    end
                end

                // Extract PortSpeed [13:10]
                v >>= 10
                v &= 0xf
                if v == 0 then
                    r0 = 0
                    goto .done
                end
                mem32[tmp + XhciProbeTmp.speed] = v:32

                // 1. Enable Slot Command (type 9)
                a0 = 0
                a1 = 0
                a2 = TRB_TYPE_ENABLE_SLOT << 10
                invoke xhci_cmd_send

                a0 = TRB_TYPE_CMD_COMP_EV
                a1 = 0
                invoke xhci_wait_event
                if r0 ~= XHCI_CC_SUCCESS then
                    r0 = 0
                    goto .done
                end
                if r1 == 0 then
                    r0 = 0
                    goto .done
                end
                addr @t0, xhci_max_slots
                t0:32 = mem32[t0]
                if r1 >u t0 then
                    r0 = 0
                    goto .done
                end
                mem32[tmp + XhciProbeTmp.slot_id] = r1:32

                // 2. Allocate Output Device Context, Input Context, EP0 Ring, and 4 KiB Descriptor/Report Buffer
                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                mem64[tmp + XhciProbeTmp.dev_ctx_pa] = r0
                movi @t0, typ.RUBY_HHDM_BASE
                a0 := r0
                a0 += t0
                a1 = typ.PAGE_SIZE
                a2 = devt.DMA_SYNC_FOR_DEV
                invoke mmio.dma_cache_sync

                // Set DCBAA[slot_id] = dev_ctx_pa & sync DCBAA slot FOR_DEV
                t0:32 = mem32[tmp + XhciProbeTmp.slot_id]
                addr @t1, xhci_dcbaa_va
                t1 = mem64[t1]
                a0 = mem64[tmp + XhciProbeTmp.dev_ctx_pa]
                mem64[t1 + t0 * 8] = a0
                a0 = t0
                a0 <<= 3
                a0 += t1
                a1 = 8
                a2 = devt.DMA_SYNC_FOR_DEV
                invoke mmio.dma_cache_sync

                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                mem64[tmp + XhciProbeTmp.in_ctx_pa] = r0
                movi @t0, typ.RUBY_HHDM_BASE
                t0 += r0
                mem64[tmp + XhciProbeTmp.in_ctx_va] = t0

                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                mem64[tmp + XhciProbeTmp.ep0_pa] = r0
                movi @t0, typ.RUBY_HHDM_BASE
                t0 += r0
                mem64[tmp + XhciProbeTmp.ep0_va] = t0
                a0 := r0
                a1 := t0
                invoke xhci_init_producer_ring
                t0 = 0
                mem32[tmp + XhciProbeTmp.ep0_idx] = t0:32
                t0 = 1
                mem32[tmp + XhciProbeTmp.ep0_pcs] = t0:32

                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                mem64[tmp + XhciProbeTmp.buf_pa] = r0
                movi @t0, typ.RUBY_HHDM_BASE
                t0 += r0
                mem64[tmp + XhciProbeTmp.buf_va] = t0

                // 3. Populate Input Context for Address Device (respecting CSZ 32B vs 64B stride!)
                addr @t0, xhci_ctx_stride
                v:32 = mem32[t0]                    // v = ctx_stride (32 or 64)
                off = mem64[tmp + XhciProbeTmp.in_ctx_va]

                // Input Control Context (+0): Add Flags = A0 | A1 (0x3)
                t0 = 0x3
                mem32[off + 4] = t0:32

                // Slot Context (+1 * stride): Speed [23:20], ContextEntries=1 [31:27], RootHubPort [23:16]
                t0 = off
                t0 += v
                a0:32 = mem32[tmp + XhciProbeTmp.speed]
                a1 = a0
                a1 <<= 20
                movi @t1, 1 << 27
                a1 |= t1
                mem32[t0 + 0] = a1:32
                a1:32 = mem32[tmp + XhciProbeTmp.port]
                a1 <<= 16
                mem32[t0 + 4] = a1:32

                // EP0 Context (+2 * stride): CErr=3, EPType=4 (Control), MPS from speed, TRDeqPtr|1, AvgTRBLen=8
                t0 += v
                if a0 == USB_SPEED_LS then
                    a1 = 8
                elseif a0 >=u USB_SPEED_SS then
                    a1 = 512
                else
                    a1 = 64
                end
                a1 <<= 16
                movi @t1, (3 << 1) | (4 << 3)
                a1 |= t1
                mem32[t0 + 4] = a1:32
                a1 = mem64[tmp + XhciProbeTmp.ep0_pa]
                a1 |= 1                             // DCS = 1
                mem64[t0 + 8] = a1
                a1 = 8
                mem32[t0 + 16] = a1:32

                a0 := off
                a1 = typ.PAGE_SIZE
                a2 = devt.DMA_SYNC_FOR_DEV
                invoke mmio.dma_cache_sync

                // 4. Address Device Command (type 11, BSR=0)
                a0 = mem64[tmp + XhciProbeTmp.in_ctx_pa]
                a1 = 0
                a2:32 = mem32[tmp + XhciProbeTmp.slot_id]
                a2 <<= 24
                movi @t0, TRB_TYPE_ADDR_DEV << 10
                a2 |= t0
                invoke xhci_cmd_send

                a0 = TRB_TYPE_CMD_COMP_EV
                a1:32 = mem32[tmp + XhciProbeTmp.slot_id]
                invoke xhci_wait_event
                if r0 ~= XHCI_CC_SUCCESS then
                    r0 = 0
                    goto .done
                end

                // 5. GET_DESCRIPTOR(Configuration, index=0, len=9)
                // Setup packet: bmReqType=0x80, bReq=0x06, wVal=0x0200, wIdx=0, wLen=9
                movi @a0, 0x0009000002000680
                a1 = 9
                a2 = 1
                invoke xhci_ctrl_xfer
                if r0 ~= err.OK then
                    r0 = 0
                    goto .done
                end

                t0 = mem64[tmp + XhciProbeTmp.buf_va]
                t1 = mem8[t0 + 0]
                if t1 <u 9 then
                    r0 = 0
                    goto .done
                end
                t1 = mem8[t0 + 1]
                if t1 ~= USB_DESC_CONFIG then
                    r0 = 0
                    goto .done
                end
                tot = mem16[t0 + 2]                 // wTotalLength
                if tot <u 9 then
                    r0 = 0
                    goto .done
                end
                if tot >u XHCI_MAX_CFG_DESC then
                    tot = XHCI_MAX_CFG_DESC
                end
                t1 = mem8[t0 + 5]                   // bConfigurationValue
                mem32[tmp + XhciProbeTmp.cfg_val] = t1:32

                // 6. GET_DESCRIPTOR(Configuration, index=0, len=tot)
                a0 = tot
                a0 <<= 48
                movi @t0, 0x0000000002000680
                a0 |= t0
                a1 := tot
                a2 = 1
                invoke xhci_ctrl_xfer
                if r0 ~= err.OK then
                    r0 = 0
                    goto .done
                end

                // 7. Walk Configuration/Interface/Endpoint descriptors for HID (class 3) + Interrupt IN EP
                v = mem64[tmp + XhciProbeTmp.buf_va]
                off = 0
                a3 = 0                              // in_hid_iface flag
                while off <u tot do
                    t0 = off
                    t0 += 2
                    if t0 >u tot then
                        break
                    end
                    a2 = v
                    a2 += off
                    a0 = mem8[a2 + 0]               // bLength
                    a1 = mem8[a2 + 1]               // bDescriptorType
                    if a0 <u 2 then
                        break
                    end
                    t0 = off
                    t0 += a0
                    if t0 >u tot then
                        break
                    end

                    if a1 == USB_DESC_IFACE then
                        if a0 >=u 9 then
                            a3 = 0
                            t0 = mem8[a2 + 5]       // bInterfaceClass
                            if t0 == USB_CLASS_HID then
                                a3 = 1
                                t0 = mem8[a2 + 2]
                                mem32[tmp + XhciProbeTmp.hid_iface] = t0:32
                                t0 = mem8[a2 + 6]   // bInterfaceSubClass
                                t1 = mem8[a2 + 7]   // bInterfaceProtocol
                                if t0 == USB_HID_SUB_BOOT then
                                    if t1 == USB_HID_PROTO_KBD then
                                        t1 = XHCI_HID_KIND_KBD
                                    else
                                        t1 = XHCI_HID_KIND_MOUSE
                                    end
                                else
                                    t1 = XHCI_HID_KIND_MOUSE
                                end
                                mem32[tmp + XhciProbeTmp.hid_kind] = t1:32
                            end
                        end
                    elseif a1 == USB_DESC_EP then
                        if a3 ~= 0 then
                            if a0 >=u 7 then
                                t0 = mem8[a2 + 3]   // bmAttributes
                                t0 &= 3
                                if t0 == 3 then     // Interrupt endpoint
                                    t0 = mem8[a2 + 2] // bEndpointAddress
                                    t1 = t0
                                    t1 &= 0x80      // IN direction
                                    if t1 ~= 0 then
                                        t0 &= 0x0f  // ep_num (1..15)
                                        if t0 ~= 0 then
                                            t0 <<= 1
                                            t0 += 1 // DCI = ep_num * 2 + 1 (3..31)
                                            mem32[tmp + XhciProbeTmp.hid_dci] = t0:32
                                            t0 = mem16[a2 + 4]
                                            t0 &= 0x7ff
                                            if t0 == 0 then
                                                t0 = 8
                                            elseif t0 >u 64 then
                                                t0 = 64
                                            end
                                            mem32[tmp + XhciProbeTmp.hid_mps] = t0:32
                                            t0 = mem8[a2 + 6]
                                            mem32[tmp + XhciProbeTmp.hid_bival] = t0:32
                                            t0 = 1
                                            mem32[tmp + XhciProbeTmp.hid_found] = t0:32
                                            break
                                        end
                                    end
                                end
                            end
                        end
                    end
                    off += a0
                end

                t0:32 = mem32[tmp + XhciProbeTmp.hid_found]
                if t0:32 == 0 then
                    r0 = 0
                    goto .done
                end

                // Check HID device pool capacity
                addr @t0, xhci_hid_cnt
                t1:32 = mem32[t0]
                if t1 >=u MAX_XHCI_HID then
                    r0 = 0
                    goto .done
                end

                // 8. SET_CONFIGURATION(bConfigurationValue)
                a0:32 = mem32[tmp + XhciProbeTmp.cfg_val]
                a0 <<= 16
                movi @t0, 0x0900                    // bmReqType=0x00, bReq=0x09
                a0 |= t0
                a1 = 0
                a2 = 0
                invoke xhci_ctrl_xfer
                if r0 ~= err.OK then
                    r0 = 0
                    goto .done
                end

                // 9. SET_PROTOCOL(0 = Boot Protocol, wIndex = bInterfaceNumber)
                // Best-effort: non-boot generic HID interfaces may STALL SET_PROTOCOL.
                a0:32 = mem32[tmp + XhciProbeTmp.hid_iface]
                a0 <<= 32
                movi @t0, 0x0b21                    // bmReqType=0x21, bReq=0x0B, wVal=0
                a0 |= t0
                a1 = 0
                a2 = 0
                invoke xhci_ctrl_xfer

                // 10. Allocate Interrupt IN Transfer Ring page & initialize Link TRB
                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                mem64[tmp + XhciProbeTmp.intr_pa] = r0
                movi @t0, typ.RUBY_HHDM_BASE
                t0 += r0
                mem64[tmp + XhciProbeTmp.intr_va] = t0
                a0 := r0
                a1 := t0
                invoke xhci_init_producer_ring

                // 11. Build Configure Endpoint Input Context (respecting CSZ stride!)
                off = mem64[tmp + XhciProbeTmp.in_ctx_va]
                a0 := off
                a1 = typ.PAGE_SIZE
                invoke smem.zero

                addr @t0, xhci_ctx_stride
                v:32 = mem32[t0]                    // v = ctx_stride (32 or 64)
                tot:32 = mem32[tmp + XhciProbeTmp.hid_dci]

                // Input Control Context: Add Flags = A0 | (1 << dci)
                addr @t0, xhci_bit32_lut
                t1:32 = mem32[t0 + tot * 4]
                t1 |= 1
                mem32[off + 4] = t1:32

                // Slot Context (+1 * stride): Speed [23:20], ContextEntries = dci [31:27], RootHubPort [23:16]
                t0 = off
                t0 += v
                a0:32 = mem32[tmp + XhciProbeTmp.speed]
                a1 = a0
                a1 <<= 20
                t1 = tot
                t1 <<= 27
                a1 |= t1
                mem32[t0 + 0] = a1:32
                a1:32 = mem32[tmp + XhciProbeTmp.port]
                a1 <<= 16
                mem32[t0 + 4] = a1:32

                // Compute xHCI Interval from USB bInterval & port speed (xHCI §6.2.3.6)
                a1:32 = mem32[tmp + XhciProbeTmp.hid_bival]
                if a0 == USB_SPEED_LS then
                    goto .ival_lsfs
                end
                if a0 == USB_SPEED_FS then
                    goto .ival_lsfs
                end
                // High-Speed / SuperSpeed: interval = clamp(bInterval - 1, 0, 15)
                if a1 == 0 then
                    a2 = 3
                else
                    a2 = a1
                    a2 -= 1
                    if a2 >u 15 then
                        a2 = 15
                    end
                end
                goto .ival_done
            .ival_lsfs:
                // FS/LS: bInterval in ms -> floor(log2(bInterval * 8)), clamped [3, 10]
                if a1 == 0 then
                    a1 = 10
                end
                a1 <<= 3
                a2 = 0
                while a1 >u 1 do
                    a1 >>= 1
                    a2 += 1
                end
                if a2 <u 3 then
                    a2 = 3
                elseif a2 >u 10 then
                    a2 = 10
                end
            .ival_done:

                // Interrupt IN Endpoint Context (+ (1 + dci) * stride)
                t0 = tot
                t0 += 1
                t0 *= v
                t0 += off
                a2 <<= 16                           // DW0: Interval [23:16]
                mem32[t0 + 0] = a2:32
                a1:32 = mem32[tmp + XhciProbeTmp.hid_mps]
                t1 = a1
                t1 <<= 16
                t1 |= (3 << 1) | (7 << 3)           // DW1: CErr=3, EPType=7 (Interrupt IN), MaxPacketSize
                mem32[t0 + 4] = t1:32
                t1 = mem64[tmp + XhciProbeTmp.intr_pa]
                t1 |= 1                             // DW2..3: TRDeqPtr | DCS(1)
                mem64[t0 + 8] = t1
                t1 = a1
                t1 <<= 16
                t1 |= a1                            // DW4: AvgTRBLen | (MaxESITPayloadLo << 16)
                mem32[t0 + 16] = t1:32

                a0 := off
                a1 = typ.PAGE_SIZE
                a2 = devt.DMA_SYNC_FOR_DEV
                invoke mmio.dma_cache_sync

                // 12. Configure Endpoint Command (type 12)
                a0 = mem64[tmp + XhciProbeTmp.in_ctx_pa]
                a1 = 0
                a2:32 = mem32[tmp + XhciProbeTmp.slot_id]
                a2 <<= 24
                a2 |= TRB_TYPE_CFG_EP << 10
                invoke xhci_cmd_send

                a0 = TRB_TYPE_CMD_COMP_EV
                a1:32 = mem32[tmp + XhciProbeTmp.slot_id]
                invoke xhci_wait_event
                if r0 ~= XHCI_CC_SUCCESS then
                    r0 = 0
                    goto .done
                end

                // 13. Record HID device in xhci_hid_devs[] & arm initial Interrupt IN Normal TRB
                addr @t0, xhci_hid_cnt
                t1:32 = mem32[t0]
                v = t1
                t1 += 1
                mem32[t0] = t1:32

                v <<= 6                             // * XhciHidDev.SIZE (64)
                addr @off, xhci_hid_devs
                off += v

                t0 = 1
                mem32[off + XhciHidDev.in_use] = t0:32
                t0:32 = mem32[tmp + XhciProbeTmp.hid_kind]
                mem32[off + XhciHidDev.kind] = t0:32
                t0:32 = mem32[tmp + XhciProbeTmp.slot_id]
                mem32[off + XhciHidDev.slot_id] = t0:32
                t0:32 = mem32[tmp + XhciProbeTmp.hid_dci]
                mem32[off + XhciHidDev.dci] = t0:32
                t0:32 = mem32[tmp + XhciProbeTmp.hid_mps]
                mem32[off + XhciHidDev.mps] = t0:32
                t0 = 0
                mem32[off + XhciHidDev.ring_idx] = t0:32
                t0 = 1
                mem32[off + XhciHidDev.ring_pcs] = t0:32
                t0 = mem64[tmp + XhciProbeTmp.intr_pa]
                mem64[off + XhciHidDev.ring_pa] = t0
                t0 = mem64[tmp + XhciProbeTmp.intr_va]
                mem64[off + XhciHidDev.ring_va] = t0
                t0 = mem64[tmp + XhciProbeTmp.buf_pa]
                mem64[off + XhciHidDev.buf_pa] = t0
                t0 = mem64[tmp + XhciProbeTmp.buf_va]
                mem64[off + XhciHidDev.buf_va] = t0

                a0 := off
                invoke xhci_queue_hid_trb

                r0 = 1
            .done:
            end
            ret
        end

    // xhci_probe(arg0=bar0_va, cpu) -> (ret0=hid_dev_count, ret1=err)
    // Brings up an xHCI USB 3.0 controller at mapped MMIO `bar0_va` and enumerates USB HID keyboards/mice.
    align 4
    contract xhci_probe
        inputs    abi.arg0, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 368
        stack_net 0
    end
    xhci_probe:
        do
            let in_bar @ abi.arg0
            let bar @ abi.s0, op @ abi.s1, ir0 @ abi.s2, i @ abi.s3, nsp @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(sp_va: u64), align 16
                if in_bar == 0 then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end
                bar = in_bar

                // Reset driver state cleanly
                t1 = 0
                addr @t0, xhci_online
                mem32[t0] = t1:32
                addr @t0, xhci_hid_cnt
                mem32[t0] = t1:32
                addr @t0, xhci_rq_head
                mem32[t0] = t1:32
                addr @t0, xhci_rq_tail
                mem32[t0] = t1:32
                addr @t0, xhci_rq_count
                mem32[t0] = t1:32
                addr @a0, xhci_hid_devs
                a1 = MAX_XHCI_HID * XhciHidDev.SIZE
                invoke smem.zero

                addr @t0, xhci_bar0_va
                mem64[t0] = bar

                // 1. Read Capability Registers: CAPLENGTH, HCSPARAMS1, HCSPARAMS2, HCCPARAMS1, DBOFF, RTSOFF
                a0 := bar
                invoke mmio.mmio_read8
                if r0 <u 0x20 then
                    r0 = 0
                    r1 = err.ERR_IO
                    goto .done
                end
                op = bar
                op += r0
                addr @t0, xhci_op_base
                mem64[t0] = op

                a0 = bar
                a0 += XHCI_CAP_HCSPARAMS1
                invoke mmio.mmio_read32
                t0 = r0
                t0 &= 0xff                          // MaxSlots
                if t0 == 0 then
                    r0 = 0
                    r1 = err.ERR_IO
                    goto .done
                end
                if t0 >u XHCI_MAX_SLOTS_CAP then
                    t0 = XHCI_MAX_SLOTS_CAP
                end
                addr @t1, xhci_max_slots
                mem32[t1] = t0:32

                t0 = r0
                t0 >>= 24
                t0 &= 0xff                          // MaxPorts
                if t0 >u XHCI_MAX_PORTS_CAP then
                    t0 = XHCI_MAX_PORTS_CAP
                end
                addr @t1, xhci_max_ports
                mem32[t1] = t0:32

                // HCSPARAMS2: MaxScratchpadBufs = (([25:21] << 5) | [31:27])
                a0 = bar
                a0 += XHCI_CAP_HCSPARAMS2
                invoke mmio.mmio_read32
                nsp = r0
                nsp >>= 21
                nsp &= 0x1f
                nsp <<= 5
                t0 = r0
                t0 >>= 27
                t0 &= 0x1f
                nsp |= t0
                if nsp >u XHCI_MAX_SCRATCHPADS then
                    r0 = 0
                    r1 = err.ERR_UNSUPPORTED
                    goto .done
                end

                // HCCPARAMS1: CSZ bit 2 (0 -> 32B contexts, 1 -> 64B contexts)
                a0 = bar
                a0 += XHCI_CAP_HCCPARAMS1
                invoke mmio.mmio_read32
                t0 = r0
                t0 &= 4
                if t0 ~= 0 then
                    t0 = 64
                else
                    t0 = 32
                end
                addr @t1, xhci_ctx_stride
                mem32[t1] = t0:32

                // DBOFF & RTSOFF
                a0 = bar
                a0 += XHCI_CAP_DBOFF
                invoke mmio.mmio_read32
                movi @t0, 0xfffffffc
                r0 &= t0
                if r0 == 0 then
                    r0 = 0
                    r1 = err.ERR_IO
                    goto .done
                end
                r0 += bar
                addr @t0, xhci_db_base
                mem64[t0] = r0

                a0 = bar
                a0 += XHCI_CAP_RTSOFF
                invoke mmio.mmio_read32
                movi @t0, 0xffffffe0
                r0 &= t0
                if r0 == 0 then
                    r0 = 0
                    r1 = err.ERR_IO
                    goto .done
                end
                r0 += bar
                addr @t0, xhci_rt_base
                mem64[t0] = r0
                ir0 = r0
                ir0 += XHCI_IR0_OFF
                addr @t0, xhci_ir0_base
                mem64[t0] = ir0

                // Verify 4 KiB page size support (PAGESIZE bit 0)
                a0 = op
                a0 += XHCI_OP_PAGESIZE
                invoke mmio.mmio_read32
                r0 &= 1
                if r0 == 0 then
                    r0 = 0
                    r1 = err.ERR_UNSUPPORTED
                    goto .done
                end

                // 2. Wait for Controller Not Ready (USBSTS.CNR == 0) before touching operational registers
                i = 500
                while i ~= 0 do
                    a0 = op
                    a0 += XHCI_OP_USBSTS
                    invoke mmio.mmio_read32
                    r0 &= XHCI_STS_CNR
                    if r0 == 0 then
                        break
                    end
                    a0 = 1000
                    invoke timer.timer_busy_wait_us
                    i -= 1
                end
                if i == 0 then
                    r0 = 0
                    r1 = err.ERR_TIMED_OUT
                    goto .done
                end

                // 3. Halt controller (USBCMD.RS = 0, wait USBSTS.HCH == 1)
                a0 = op
                a0 += XHCI_OP_USBCMD
                invoke mmio.mmio_read32
                movi @t0, 0xfffffffe
                r0 &= t0
                a1 := r0
                a0 = op
                a0 += XHCI_OP_USBCMD
                invoke mmio.mmio_write32

                i = 200
                while i ~= 0 do
                    a0 = op
                    a0 += XHCI_OP_USBSTS
                    invoke mmio.mmio_read32
                    r0 &= XHCI_STS_HCH
                    if r0 ~= 0 then
                        break
                    end
                    a0 = 1000
                    invoke timer.timer_busy_wait_us
                    i -= 1
                end
                if i == 0 then
                    r0 = 0
                    r1 = err.ERR_TIMED_OUT
                    goto .done
                end

                // 3. Reset controller (USBCMD.HCRST = 1, wait HCRST == 0 AND USBSTS.CNR == 0)
                a0 = op
                a0 += XHCI_OP_USBCMD
                a1 = XHCI_CMD_HCRST
                invoke mmio.mmio_write32

                i = 500
                while i ~= 0 do
                    a0 = op
                    a0 += XHCI_OP_USBCMD
                    invoke mmio.mmio_read32
                    r0 &= XHCI_CMD_HCRST
                    if r0 == 0 then
                        a0 = op
                        a0 += XHCI_OP_USBSTS
                        invoke mmio.mmio_read32
                        r0 &= XHCI_STS_CNR
                        if r0 == 0 then
                            break
                        end
                    end
                    a0 = 1000
                    invoke timer.timer_busy_wait_us
                    i -= 1
                end
                if i == 0 then
                    r0 = 0
                    r1 = err.ERR_TIMED_OUT
                    goto .done
                end

                // 4. Allocate DCBAA, optional Scratchpad Array + Buffers, Command Ring, Event Ring, ERST
                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                addr @t0, xhci_dcbaa_pa
                mem64[t0] = r0
                movi @t1, typ.RUBY_HHDM_BASE
                t1 += r0
                addr @t0, xhci_dcbaa_va
                mem64[t0] = t1

                if nsp ~= 0 then
                    a0 = 1
                    invoke pmm.pmm_alloc_zero_page
                    if r1 ~= err.OK then
                        r0 = 0
                        goto .done
                    end
                    // DCBAA[0] = scratchpad_array_pa
                    addr @t0, xhci_dcbaa_va
                    t0 = mem64[t0]
                    mem64[t0 + 0] = r0

                    movi @t1, typ.RUBY_HHDM_BASE
                    t1 += r0
                    mem64[stack + frame.sp_va] = t1

                    i = 0
                    while i <u nsp do
                        a0 = 1
                        invoke pmm.pmm_alloc_zero_page
                        if r1 ~= err.OK then
                            r0 = 0
                            goto .done
                        end
                        t0 = mem64[stack + frame.sp_va]
                        mem64[t0 + i * 8] = r0
                        movi @t1, typ.RUBY_HHDM_BASE
                        a0 := r0
                        a0 += t1
                        a1 = typ.PAGE_SIZE
                        a2 = devt.DMA_SYNC_FOR_DEV
                        invoke mmio.dma_cache_sync
                        i += 1
                    end

                    a0 = mem64[stack + frame.sp_va]
                    a1 = typ.PAGE_SIZE
                    a2 = devt.DMA_SYNC_FOR_DEV
                    invoke mmio.dma_cache_sync
                end

                addr @t0, xhci_dcbaa_va
                a0 = mem64[t0]
                a1 = typ.PAGE_SIZE
                a2 = devt.DMA_SYNC_FOR_DEV
                invoke mmio.dma_cache_sync

                // Command Ring (256 TRBs, Link TRB at 255)
                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                addr @t0, xhci_cmd_ring_pa
                mem64[t0] = r0
                movi @t1, typ.RUBY_HHDM_BASE
                t1 += r0
                addr @t0, xhci_cmd_ring_va
                mem64[t0] = t1
                a0 := r0
                a1 := t1
                invoke xhci_init_producer_ring
                t1 = 0
                addr @t0, xhci_cmd_idx
                mem32[t0] = t1:32
                t1 = 1
                addr @t0, xhci_cmd_pcs
                mem32[t0] = t1:32

                // Event Ring (256 TRBs, zeroed, synced FOR_DEV)
                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                addr @t0, xhci_ev_ring_pa
                mem64[t0] = r0
                movi @t1, typ.RUBY_HHDM_BASE
                t1 += r0
                addr @t0, xhci_ev_ring_va
                mem64[t0] = t1
                a0 := t1
                a1 = typ.PAGE_SIZE
                a2 = devt.DMA_SYNC_FOR_DEV
                invoke mmio.dma_cache_sync
                t1 = 0
                addr @t0, xhci_ev_idx
                mem32[t0] = t1:32
                t1 = 1
                addr @t0, xhci_ev_ccs
                mem32[t0] = t1:32

                // ERST (1 segment entry pointing to Event Ring)
                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                addr @t0, xhci_erst_pa
                mem64[t0] = r0
                movi @t1, typ.RUBY_HHDM_BASE
                t1 += r0
                addr @t0, xhci_erst_va
                mem64[t0] = t1

                addr @t0, xhci_ev_ring_pa
                t0 = mem64[t0]
                mem64[t1 + XhciErstEntry.ring_base] = t0
                t0 = XHCI_RING_TRBS
                mem32[t1 + XhciErstEntry.ring_size] = t0:32
                a0 := t1
                a1 = XhciErstEntry.SIZE
                a2 = devt.DMA_SYNC_FOR_DEV
                invoke mmio.dma_cache_sync

                // 5. Program CONFIG, DCBAAP, CRCR, and Interrupter 0 (ERSTSZ, ERDP, ERSTBA, IMOD, IMAN)
                a0 = op
                a0 += XHCI_OP_CONFIG
                addr @t0, xhci_max_slots
                a1:32 = mem32[t0]
                invoke mmio.mmio_write32

                a0 = op
                a0 += XHCI_OP_DCBAAP
                addr @t0, xhci_dcbaa_pa
                a1 = mem64[t0]
                invoke xhci_write64

                a0 = op
                a0 += XHCI_OP_CRCR
                addr @t0, xhci_cmd_ring_pa
                a1 = mem64[t0]
                a1 |= 1                             // RCS = 1
                invoke xhci_write64

                a0 = ir0
                a0 += XHCI_IR_ERSTSZ
                a1 = 1
                invoke mmio.mmio_write32

                a0 = ir0
                a0 += XHCI_IR_ERDP
                addr @t0, xhci_ev_ring_pa
                a1 = mem64[t0]
                invoke xhci_write64

                a0 = ir0
                a0 += XHCI_IR_ERSTBA
                addr @t0, xhci_erst_pa
                a1 = mem64[t0]
                invoke xhci_write64

                a0 = ir0
                a0 += XHCI_IR_IMOD
                a1 = 0
                invoke mmio.mmio_write32

                a0 = ir0
                a0 += XHCI_IR_IMAN
                a1 = XHCI_IMAN_IE | XHCI_IMAN_IP
                invoke mmio.mmio_write32

                // 6. Start controller (USBCMD = RS | INTE), wait USBSTS.HCH == 0
                a0 = op
                a0 += XHCI_OP_USBCMD
                a1 = XHCI_CMD_RS | XHCI_CMD_INTE
                invoke mmio.mmio_write32

                i = 200
                while i ~= 0 do
                    a0 = op
                    a0 += XHCI_OP_USBSTS
                    invoke mmio.mmio_read32
                    r0 &= XHCI_STS_HCH
                    if r0 == 0 then
                        break
                    end
                    a0 = 1000
                    invoke timer.timer_busy_wait_us
                    i -= 1
                end
                if i == 0 then
                    r0 = 0
                    r1 = err.ERR_TIMED_OUT
                    goto .done
                end

                // Mark controller online before port scan
                t1 = 1
                addr @t0, xhci_online
                mem32[t0] = t1:32

                // 7. Scan Root Hub Ports 1 .. min(MaxPorts, 16) for USB HID Keyboards & Mice
                addr @t0, xhci_max_ports
                nsp:32 = mem32[t0]
                i = 1
                while i <=u nsp do
                    a0 := i
                    invoke xhci_setup_port
                    i += 1
                end

                // Clear any startup EINT/IP status so IRQ line starts clean
                a0 = op
                a0 += XHCI_OP_USBSTS
                a1 = XHCI_STS_EINT
                invoke mmio.mmio_write32
                a0 = ir0
                a0 += XHCI_IR_IMAN
                a1 = XHCI_IMAN_IE | XHCI_IMAN_IP
                invoke mmio.mmio_write32

                addr @t0, xhci_hid_cnt
                r0:32 = mem32[t0]
                r1 = err.OK
            .done:
            end
            ret
        end

    // xhci_is_online() -> ret0 (1 if online, 0 otherwise)
    align 4
    contract xhci_is_online
        inputs    none
        outputs   abi.ret0
        clobbers  abi.ret0, abi.t0
        stack_max 0
        stack_net 0
    end
    xhci_is_online:
        do
            let r0 @ abi.ret0, t0 @ abi.t0
            addr @t0, xhci_online
            r0:32 = mem32[t0]
            ret
        end

    // xhci_hid_count() -> ret0 (number of active USB HID devices)
    align 4
    contract xhci_hid_count
        inputs    none
        outputs   abi.ret0
        clobbers  abi.ret0, abi.t0
        stack_max 0
        stack_net 0
    end
    xhci_hid_count:
        do
            let r0 @ abi.ret0, t0 @ abi.t0
            addr @t0, xhci_hid_cnt
            r0:32 = mem32[t0]
            ret
        end

    // xhci_handle_irq() -> ret0=1 if IMAN.IP was pending else 0
    // Strictly lock-free MMIO acknowledgment of USBSTS.EINT + IMAN.IP (preserving IE) before EOI.
    // All Event Ring draining runs under dev_lock inside xhci_poll_report().
    align 4
    contract xhci_handle_irq
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.ret0, abi.t0, abi.t1, flags
        stack_max 32
        stack_net 0
    end
    xhci_handle_irq:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, align 16
                addr @t0, xhci_online
                t1:32 = mem32[t0]
                if t1:32 == 0 then
                    r0 = 0
                    goto .done
                end

                // Acknowledge USBSTS.EINT (bit 3, RW1C) unconditionally (lock-free MMIO)
                addr @t0, xhci_op_base
                a0 = mem64[t0]
                a0 += XHCI_OP_USBSTS
                a1 = XHCI_STS_EINT
                invoke mmio.mmio_write32

                // Read-modify-write Interrupter 0 IMAN |= IP (bit 0, RW1C) preserving IE (bit 1)
                addr @t0, xhci_ir0_base
                a0 = mem64[t0]
                a0 += XHCI_IR_IMAN
                invoke mmio.mmio_read32
                t1 = r0
                t1 &= XHCI_IMAN_IP
                a1 = r0
                a1 |= XHCI_IMAN_IP
                addr @t0, xhci_ir0_base
                a0 = mem64[t0]
                a0 += XHCI_IR_IMAN
                invoke mmio.mmio_write32
                r0 := t1
            .done:
            end
            ret
        end

    // xhci_poll_report(arg0=out_report_16b) -> ret0=kind (0=none, 1=boot kbd 8B, 2=boot mouse 4B)
    // Drains Event Ring, re-arms Interrupt IN endpoints, and pops one completed HID report into out_report_16b.
    align 4
    contract xhci_poll_report
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
    xhci_poll_report:
        do
            let in_out @ abi.arg0
            let out_va @ abi.s0
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1, a0 @ abi.arg0, a1 @ abi.arg1

            frame save abi.lr, abi.s0, align 16
                if in_out == 0 then
                    r0 = XHCI_HID_KIND_NONE
                    goto .done
                end
                addr @t0, xhci_online
                t1:32 = mem32[t0]
                if t1:32 == 0 then
                    r0 = XHCI_HID_KIND_NONE
                    goto .done
                end
                out_va = in_out

                invoke xhci_drain_events

                addr @t0, xhci_rq_count
                t1:32 = mem32[t0]
                if t1:32 == 0 then
                    r0 = XHCI_HID_KIND_NONE
                    goto .done
                end
                t1 -= 1
                mem32[t0] = t1:32

                addr @t0, xhci_rq_head
                a0:32 = mem32[t0]
                a1 = a0
                a1 += 1
                a1 &= XHCI_REPORT_Q_MASK
                mem32[t0] = a1:32

                a0 <<= 5                            // * XhciReportItem.SIZE (32)
                addr @t0, xhci_report_q
                t0 += a0
                r0:32 = mem32[t0 + XhciReportItem.kind]
                t1 = mem64[t0 + XhciReportItem.data + 0]
                mem64[out_va + 0] = t1
                t1 = mem64[t0 + XhciReportItem.data + 8]
                mem64[out_va + 8] = t1
            .done:
            end
            ret
        end
end
