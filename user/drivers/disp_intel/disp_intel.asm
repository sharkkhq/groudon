// user/drivers/disp_intel/disp_intel.asm — Standalone Dual-Arch Bare-Metal Intel Display Microdriver
// Supports Intel Gen9 (Skylake–Comet Lake / Apollo / Gemini Lake), Gen11 (Ice Lake),
// Gen12 (Tiger / Rocket / Alder / Raptor Lake), and Xe (Arc Alchemist / Meteor / Lunar / Arrow Lake).
//
// Claims PCI Class 0x03 Vendor 0x8086 on Slot 3 (H_DRV_PCI), maps the first 2 MiB of BAR0
// (GTTMMADR) via `drv.pci_map_bar_range` without disturbing UEFI GOP's live PLL/pipe/link training,
// discovers active GOP pipe/plane state, probes EDID (DP AUX + GMBUS) + DPCD, serves `DSP1`
// (`INFO`, `GET_EDID`, `FLIP`) over Slot 4 (H_DRV_CLIENT), and supports flicker-free `RHO1`
// live handover over Slot 5 (H_DRV_HANDOVER) with 0% idle CPU (`SYS_PORT_WAIT`).
//
// 100% PIC, 0 RWX, --no-simd, --contracts proven on sysv_x64 & aapcs64.

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/sys_types.asm" as st
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/abi/pci.asm" as pci
import "std/mem.asm" as mem
import "std/hash/crc32c.asm" as crc32c
import "std/display/edid.asm" as edid
import "std/display/dpcd.asm" as dpcd
import "user/lib/system_calls.asm" as usys
import "user/lib/handover.asm" as handover
import "user/lib/driver.asm" as drv
import "user/drivers/disp_intel/disp_intel_core.asm" as intel

if_arch x86
    bits 64
end

export _start

// ============================================================================
// DSP1 Display Microdriver Wire Protocol (layout=c, Compile-Time Size Proofs)
// ============================================================================

DRV_DSP_MAGIC           = 0x31505344            // "DSP1" LE
DRV_DSP_OP_INFO         = 1
DRV_DSP_OP_GET_EDID     = 2
DRV_DSP_OP_FLIP         = 3

DSP_MSG_MAX             = 512

struct DrvDspReq, layout=c
    magic:      u32                             // +0x00 DRV_DSP_MAGIC ("DSP1")
    op:         u16                             // +0x04 DRV_DSP_OP_*
    flags:      u16                             // +0x06 reserved (0)
    param:      u64                             // +0x08 FLIP: 32-bit GGTT surface addr; INFO/GET_EDID: 0
    seq:        u64                             // +0x10 caller sequence number
end
assert DrvDspReq.SIZE == 24

struct DrvDspResp, layout=c
    magic:        u32                           // +0x00 DRV_DSP_MAGIC ("DSP1")
    status:       i32                           // +0x04 err.OK or negative error
    width:        u32                           // +0x08 active GOP pipe width
    height:       u32                           // +0x0C active GOP pipe height
    stride_bytes: u32                           // +0x10 active primary plane stride in bytes
    surf_addr:    u32                           // +0x14 current live 4 KiB-aligned GGTT surface addr
    frame_count:  u32                           // +0x18 last observed PIPE_FRMCOUNT_G4X
    gen_pipe:     u32                           // +0x1C (gen << 16) | (pipe_active << 8) | active_pipe
    refresh_mhz:  u32                           // +0x20 preferred EDID refresh rate in mHz (0 if none)
    edid_bytes:   u32                           // +0x24 EDID bytes (for GET_EDID: trailing payload bytes)
    epoch:        u32                           // +0x28 RHO1 handover epoch
    vendor_dev:   u32                           // +0x2C (vendor_id << 16) | device_id
    seq:          u64                           // +0x30 echoed caller sequence number
end
assert DrvDspResp.SIZE == 56

// ============================================================================
// Driver BSS State (Zero-Initialized RW)
// ============================================================================

region bss, write, nobits, align=16
    g_port_h:       reserve u64
    g_sleep_port:   reserve u64
    g_has_ho:       reserve u64
    g_epoch:        reserve u64
    g_reqs:         reserve u64
    g_bar_va:       reserve u64
    g_bar_vmo:      reserve u64
    g_ops:          reserve u8[intel.IntelOps.SIZE]
    g_intel:        reserve u8[intel.IntelState.SIZE]
    g_ev:           reserve u8[ipc.PortEvent.SIZE]
    g_req_buf:      reserve u8[DSP_MSG_MAX]
    g_resp_buf:     reserve u8[DSP_MSG_MAX]
    g_ho_msg:       reserve u8[handover.HandoverControlMsg.SIZE]
    g_ho_h:         reserve u64[8]
end

// ============================================================================
// Machine-Checked Contracts
// ============================================================================

contract bm_read32
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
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

contract hw_init
    inputs    none
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 960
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
    stack_max 640
    stack_net 0
end

contract handle_handover
    inputs    none
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 1088
    stack_net 0
end

contract wait_activate
    inputs    none
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 1088
    stack_net 0
end

contract _start
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1216
    stack_net 0
end

// ============================================================================
// Read-Only Data
// ============================================================================

region rodata, alloc, align=8
    emit edid.rodata
    emit crc32c.rodata
end

// ============================================================================
// Executable Code
// ============================================================================

region text, exec, align=16

    // ========================================================================
    // Bare-Metal Bounds-Checked MMIO & Tickless Sleep Callbacks
    // ========================================================================

    align 4
    bm_read32:
        do
            let a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            // Bounds-check 32-bit aligned offset within the mapped 2 MiB GTTMMADR window
            t0 := a1
            t0 &= 3
            if t0 ~= 0 then
                movi @r0, 0xffffffff
                ret
            end
            movi @t0, intel.GTTMMADR_MAP_BYTES - 4
            if a1 >u t0 then
                movi @r0, 0xffffffff
                ret
            end
            frame save abi.lr, align 16
                addr @t0, g_bar_va
                t0 = mem64[t0]
                if t0 == 0 then
                    movi @r0, 0xffffffff
                else
                    t0 += a1
                    invoke drv.mmio_barrier
                    r0:32 = mem32[t0]
                    invoke drv.mmio_barrier
                end
            end
            ret
        end

    align 4
    bm_write32:
        do
            let a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0
            t0 := a1
            t0 &= 3
            if t0 ~= 0 then
                ret
            end
            movi @t0, intel.GTTMMADR_MAP_BYTES - 4
            if a1 >u t0 then
                ret
            end
            frame save abi.lr, align 16
                addr @t0, g_bar_va
                t0 = mem64[t0]
                if t0 ~= 0 then
                    t0 += a1
                    invoke drv.mmio_barrier
                    mem32[t0] = a2:32
                    invoke drv.mmio_barrier
                end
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

    align 4
    bm_barrier:
        do
            frame save abi.lr, align 16
                invoke drv.mmio_barrier
            end
            ret
        end

    // init_ops_table() — populates PIC IntelOps vtable at runtime (0 relocations in rodata)
    align 4
    init_ops_table:
        do
            let ops @ abi.t0, fn_p @ abi.t1
            addr @ops, g_ops
            addr @fn_p, bm_read32
            mem64[ops + intel.IntelOps.read32] = fn_p
            addr @fn_p, bm_write32
            mem64[ops + intel.IntelOps.write32] = fn_p
            addr @fn_p, bm_sleep_ns
            mem64[ops + intel.IntelOps.sleep_ns] = fn_p
            addr @fn_p, bm_barrier
            mem64[ops + intel.IntelOps.barrier] = fn_p
            ret
        end

    // ========================================================================
    // Hardware Discovery (Zero-Modeset UEFI GOP Handoff)
    // ========================================================================

    // hw_init() -> ret0=err
    // Claims PCI Class 0x03 Vendor 0x8086, maps BAR0 GTTMMADR [0..2 MiB) via pci_map_bar_range,
    // discovers active UEFI GOP pipe/plane without disturbing PLLs or link training, and probes EDID.
    align 4
    hw_init:
        do
            let ven_s @ abi.s0, dev_s @ abi.s1, gen_s @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                // 1. Verify PCI Vendor 0x8086 + supported Intel display generation
                movi @a0, drv.H_DRV_PCI
                a1 = pci.CFG_VENDOR_ID
                invoke drv.pci_cfg_read32
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                ven_s := r0
                ven_s &= 0xffff
                dev_s := r0
                dev_s >>= 16
                dev_s &= 0xffff

                // Verify PCI Base Class == 0x03 (Display Controller)
                movi @a0, drv.H_DRV_PCI
                a1 = pci.CFG_REVISION_ID
                invoke drv.pci_cfg_read32
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                a2 := r0
                a2 >>= 24
                a2 &= 0xff

                a0 := ven_s
                a1 := dev_s
                invoke intel.is_supported_device
                if r0 == 0 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end

                a0 := ven_s
                a1 := dev_s
                invoke intel.classify_device
                gen_s := r0

                // 2. Claim exclusive raw PCIe ownership
                movi @a0, drv.H_DRV_PCI
                invoke drv.pci_claim_raw
                if r0 ~= err.OK then
                    goto .done
                end

                // 3. Ensure PCI MEM_SPACE is enabled without altering GOP/VGA routing
                movi @a0, drv.H_DRV_PCI
                a1 = pci.CFG_COMMAND
                invoke drv.pci_cfg_read32
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                t0 := r0
                t0 &= pci.CMD_MEM_SPACE
                if t0 == 0 then
                    a2 := r0
                    a2 &= 0xffff
                    a2 |= pci.CMD_MEM_SPACE
                    movi @a0, drv.H_DRV_PCI
                    a1 = pci.CFG_COMMAND
                    invoke drv.pci_cfg_write32
                    if r0 ~= err.OK then
                        goto .done
                    end
                end

                // 4. Map first 2 MiB of BAR0 (GTTMMADR) UC via Wave H1 `drv.pci_map_bar_range`
                addr @t0, g_bar_va
                t0 = mem64[t0]
                if t0 == 0 then
                    movi @a0, drv.H_DRV_PCI
                    a1 = 0                      // BAR0 = GTTMMADR
                    a2 = 0                      // UC MMIO
                    a3 = 0                      // offset 0
                    movi @a4, intel.GTTMMADR_MAP_BYTES
                    addr @a5, g_bar_vmo
                    invoke drv.pci_map_bar_range
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    addr @t0, g_bar_va
                    mem64[t0] = r0
                end

                // 5. Populate IntelOps + IntelState & run zero-modeset GOP pipe + EDID discovery
                invoke init_ops_table
                addr @a0, g_intel
                movi @a1, intel.IntelState.SIZE
                invoke mem.zero

                addr @t0, g_intel
                addr @t1, g_ops
                mem64[t0 + intel.IntelState.ops] = t1
                a0 = 0
                mem64[t0 + intel.IntelState.io_ctx] = a0
                mem16[t0 + intel.IntelState.vendor_id] = ven_s
                mem16[t0 + intel.IntelState.device_id] = dev_s
                mem32[t0 + intel.IntelState.gen] = gen_s:32

                // Probe live GOP pipe & primary plane (non-destructive; never resets PLLs!)
                addr @a0, g_intel
                invoke intel.discover_gop_pipe

                // Harvest EDID + DPCD via DP AUX / GMBUS (non-fatal if display has no DDC/AUX)
                addr @a0, g_intel
                invoke intel.probe_edid

                r0 = err.OK
            .done:
            end
            ret
        end

    // ========================================================================
    // Port Event Binding, DSP1 Server & Flicker-Free RHO1 Live Handover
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
    // Serves DSP1 protocol: INFO (1), GET_EDID (2), FLIP (3).
    align 4
    handle_client:
        do
            let mlen_s @ abi.s0, op_s @ abi.s1, param_s @ abi.s2, rlen_s @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                movi @a0, drv.H_DRV_CLIENT
                addr @a1, g_req_buf
                a2 = DSP_MSG_MAX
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
                if mlen_s <u DrvDspReq.SIZE then
                    r0 = 1
                    goto .done
                end

                addr @t0, g_req_buf
                t1:32 = mem32[t0 + DrvDspReq.magic]
                movi @a0, DRV_DSP_MAGIC
                if t1:32 ~= a0:32 then
                    r0 = 1
                    goto .done
                end

                op_s = mem16[t0 + DrvDspReq.op]
                param_s = mem64[t0 + DrvDspReq.param]
                rlen_s = DrvDspResp.SIZE

                addr @a0, g_resp_buf
                a1 = DrvDspResp.SIZE
                invoke mem.zero

                // Populate standard DSP1 response header fields
                addr @t0, g_resp_buf
                movi @t1, DRV_DSP_MAGIC
                mem32[t0 + DrvDspResp.magic] = t1:32
                addr @t1, g_req_buf
                a0 = mem64[t1 + DrvDspReq.seq]
                mem64[t0 + DrvDspResp.seq] = a0
                addr @t1, g_epoch
                a0 = mem64[t1]
                mem32[t0 + DrvDspResp.epoch] = a0:32

                // Snapshot live IntelState metadata into response
                addr @t1, g_intel
                a0:32 = mem32[t1 + intel.IntelState.width]
                mem32[t0 + DrvDspResp.width] = a0:32
                a0:32 = mem32[t1 + intel.IntelState.height]
                mem32[t0 + DrvDspResp.height] = a0:32
                a0:32 = mem32[t1 + intel.IntelState.stride_bytes]
                mem32[t0 + DrvDspResp.stride_bytes] = a0:32
                a0:32 = mem32[t1 + intel.IntelState.surf_addr]
                mem32[t0 + DrvDspResp.surf_addr] = a0:32
                a0:32 = mem32[t1 + intel.IntelState.frame_count]
                mem32[t0 + DrvDspResp.frame_count] = a0:32

                // Pack gen_pipe = (gen << 16) | (pipe_active << 8) | active_pipe
                a0:32 = mem32[t1 + intel.IntelState.gen]
                a0 <<= 16
                a1:32 = mem32[t1 + intel.IntelState.pipe_active]
                a1 &= 1
                a1 <<= 8
                a0 |= a1
                a1:32 = mem32[t1 + intel.IntelState.active_pipe]
                a1 &= 0xff
                a0 |= a1
                mem32[t0 + DrvDspResp.gen_pipe] = a0:32

                // Pack vendor_dev = (vendor_id << 16) | device_id
                a0 = mem16[t1 + intel.IntelState.vendor_id]
                a0 <<= 16
                a1 = mem16[t1 + intel.IntelState.device_id]
                a0 |= a1
                mem32[t0 + DrvDspResp.vendor_dev] = a0:32

                // Preferred EDID refresh_mhz & raw EDID length
                a0:32 = mem32[t1 + intel.IntelState.has_edid]
                if a0 ~= 0 then
                    a0:32 = mem32[t1 + intel.IntelState.edid_info + edid.EdidInfo.pref_mode + edid.EdidMode.refresh_mhz]
                    mem32[t0 + DrvDspResp.refresh_mhz] = a0:32
                    a0:32 = mem32[t1 + intel.IntelState.edid_len]
                    mem32[t0 + DrvDspResp.edid_bytes] = a0:32
                end

                // Dispatch DSP1 operation
                if op_s == DRV_DSP_OP_INFO then
                    a0 = err.OK
                    mem32[t0 + DrvDspResp.status] = a0:32
                    addr @t1, g_reqs
                    a0 = mem64[t1]
                    a0 += 1
                    mem64[t1] = a0
                elseif op_s == DRV_DSP_OP_GET_EDID then
                    addr @t1, g_intel
                    a0:32 = mem32[t1 + intel.IntelState.has_edid]
                    a2:32 = mem32[t1 + intel.IntelState.edid_len]
                    if a0 == 0 then
                        a0 = err.ERR_NOT_FOUND
                        mem32[t0 + DrvDspResp.status] = a0:32
                        a0 = 0
                        mem32[t0 + DrvDspResp.edid_bytes] = a0:32
                    elseif a2 == 0 then
                        a0 = err.ERR_NOT_FOUND
                        mem32[t0 + DrvDspResp.status] = a0:32
                        a0 = 0
                        mem32[t0 + DrvDspResp.edid_bytes] = a0:32
                    elseif a2 >u 256 then
                        a0 = err.ERR_RANGE
                        mem32[t0 + DrvDspResp.status] = a0:32
                        a0 = 0
                        mem32[t0 + DrvDspResp.edid_bytes] = a0:32
                    else
                        a0 = err.OK
                        mem32[t0 + DrvDspResp.status] = a0:32
                        mem32[t0 + DrvDspResp.edid_bytes] = a2:32
                        rlen_s = DrvDspResp.SIZE
                        rlen_s += a2
                        addr @a0, g_resp_buf
                        a0 += DrvDspResp.SIZE
                        addr @a1, g_intel
                        movi @t0, intel.IntelState.edid_raw
                        a1 += t0
                        invoke mem.copy
                        addr @t1, g_reqs
                        a0 = mem64[t1]
                        a0 += 1
                        mem64[t1] = a0
                    end
                elseif op_s == DRV_DSP_OP_FLIP then
                    addr @a0, g_intel
                    a1 := param_s
                    invoke intel.flip_surface
                    addr @t0, g_resp_buf
                    mem32[t0 + DrvDspResp.status] = r0:32
                    if r0 == err.OK then
                        addr @t1, g_intel
                        a0:32 = mem32[t1 + intel.IntelState.surf_addr]
                        mem32[t0 + DrvDspResp.surf_addr] = a0:32
                        a0:32 = mem32[t1 + intel.IntelState.frame_count]
                        mem32[t0 + DrvDspResp.frame_count] = a0:32
                        addr @t1, g_reqs
                        a0 = mem64[t1]
                        a0 += 1
                        mem64[t1] = a0
                    end
                else
                    a0 = err.ERR_UNSUPPORTED
                    mem32[t0 + DrvDspResp.status] = a0:32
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
    // Keeps live display pipe untouched during RHO1 checkpoint for 0-flicker upgrades!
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

                // ---- HO_OP_PREPARE: unbind client, leave live scanout active, seal blob ----
                invoke unbind_active

                a0 = handover.HO_SVC_DRV_GPU
                a1 := ep_s
                addr @t0, g_reqs
                a2 = mem64[t0]
                addr @t0, g_intel
                a3:32 = mem32[t0 + intel.IntelState.surf_addr]
                a4:32 = mem32[t0 + intel.IntelState.gen]
                a4 <<= 16
                t1:32 = mem32[t0 + intel.IntelState.active_pipe]
                t1 &= 0xff
                a4 |= t1
                invoke drv.handover_seal_blob
                if r1 ~= err.OK then
                    a2 := r1
                    a0 = handover.HO_OP_CHECKPOINT_FAIL
                    a1 := ep_s
                    a3 = 0
                    invoke send_handover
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
                    a1 = handover.HO_SVC_DRV_GPU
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

    emit intel.text
    emit edid.text
    emit dpcd.text
    emit drv.text
    emit handover.text
    emit crc32c.text
    emit usys.text
    emit mem.text
end
