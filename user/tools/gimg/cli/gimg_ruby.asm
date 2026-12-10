// user/tools/gimg/cli/gimg_ruby.asm — Native Dual-Arch Ruby OS Image Transcoder & Confined Worker
// Artifact: /System/Commands/gimg.exe (100% PIC, Dual-Arch sysv_x64 + aapcs64, --no-simd, --emit gex, Strict W^X)
//
// Reuses std/gfx/png.asm, std/gfx/qoi.asm, std/compress/deflate.asm, user/lib/gfx/jpeg.asm, and
// user/tools/gimg/core/image_ops.asm directly with zero duplication and zero global writable BSS.
//
// Execution Modes (selected automatically by inspecting Slot 3 via SYS_HANDLE_INSPECT):
//   Mode A — Confined RPC Worker (Slot 3 == OBJ_CHANNEL_END):
//     Receives one GimgRequest + 1 RO VmObj handle via SYS_CHAN_RECV + Port wait (0% idle CPU),
//     dispatches OP_INFO / OP_TO_QOI / OP_TO_PNG, releases scratch before trimming & permanently
//     sealing produced QOI/PNG VmObjs read-only NX (VMO_SEAL_FLAG_READ_ONLY), attenuates rights to
//     RIGHT_READ|RIGHT_MAP|RIGHT_INSPECT|RIGHT_DUP|RIGHT_TRANSFER, sends GimgReply, cleans up, exits 0.
//   Mode B — Interactive Shell Self-Check (Slot 3 != OBJ_CHANNEL_END, e.g. `run /System/Commands/gimg.exe`):
//     Prints architecture, supported image formats, and Slot 3..7 confinement self-audit on H_PANE_CONSOLE,
//     then exits 0.

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/sys_types.asm" as st
import "l0/ipc_types.asm" as ipc
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/compress/deflate.asm" as deflate
import "std/gfx/png.asm" as png
import "std/gfx/qoi.asm" as qoi
import "user/lib/gfx/jpeg.asm" as jpeg
import "user/lib/system_calls.asm" as usys
import "user/lib/console_messages.asm" as pcon
import "user/tools/gimg/core/image_ops.asm" as img
import "user/tools/gimg/core/ipc_proto.asm" as proto

if_arch x86
    bits 64
end

export _start

// ---- Worker Resource Caps & Console Constants ----
MAX_SCRATCH_VMO_BYTES   = 176160768         // 168 MiB hard ceiling (covers worst-case 32 MiB 4096x4096 PNG + RGBA8)
MAX_OUTPUT_VMO_BYTES    = 100663296         // 96 MiB hard ceiling (covers worst-case 4096x4096 QOI/PNG)

CON_WRITE_CHUNK_MAX     = 4096
CON_WRITE_MAX_RETRY     = 1024
CON_CSTR_MAX_LEN        = 4095

// ============================================================================
// Machine-Checked Contracts (Dual-Arch sysv_x64 + aapcs64, --no-simd)
// ============================================================================

contract align_up_page
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.ret0, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract close_handle_if_valid
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 32
    stack_net 0
end

contract unmap_and_close_vmo
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 96
    stack_net 0
end

contract alloc_rw_vmo
    inputs    abi.arg0
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, flags
    stack_max 96
    stack_net 0
end

contract wait_channel_signal
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, flags
    stack_max 192
    stack_net 0
end

contract recv_request
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, flags
    stack_max 288
    stack_net 0
end

contract send_reply
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 320
    stack_net 0
end

contract send_error_reply
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 384
    stack_net 0
end

contract publish_output_vmo
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 576
    stack_net 0
end

contract handle_info
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 512
    stack_net 0
end

contract handle_transcode
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1024
    stack_net 0
end

contract run_worker
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1280
    stack_net 0
end

contract write_console_all
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 64
    stack_net 0
end

contract write_console_cstr
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 96
    stack_net 0
end

contract inspect_slot_char
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 32
    stack_net 0
end

contract run_self_check
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 224
    stack_net 0
end

// ============================================================================
// Read-Only Data (Strict W^X: SEG_RO)
// ============================================================================

region rodata, alloc, align=8
    if_arch x86
        msg_banner: byte "[gimg.exe] Ruby Image Transcoder & Inspector (arch=x86_64, PIC, W^X, zero-SIMD)\n", 0
    elseif_arch aarch64
        msg_banner: byte "[gimg.exe] Ruby Image Transcoder & Inspector (arch=aarch64, PIC, W^X, zero-SIMD)\n", 0
    end
    msg_formats:    byte "[gimg.exe] formats: PNG, QOI, JPEG, BMP(info) <-> lossless QOI / PNG\n", 0
    msg_mode:       byte "[gimg.exe] mode: interactive self-check (Slot 3 ChannelEnd enables confined RPC worker)\n", 0
    msg_audit:      byte "[gimg.exe] confinement s3=? s4=? s5=? s6=? s7=?\n", 0

    align 8
    emit deflate.rodata
    emit png.rodata
end

// ============================================================================
// Executable Text (Strict W^X: SEG_RX)
// ============================================================================

region text, exec, align=16

    // align_up_page(arg0=bytes) -> ret0=page_aligned_bytes (minimum 4096; 0 on overflow)
    align 4
    align_up_page:
        do
            let n @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if n == 0 then
                r0 = typ.PAGE_SIZE
                ret
            end
            movi @t0, typ.PAGE_MASK
            if n >u t0 then
                r0 = 0
                ret
            end
            r0 := n
            r0 += 4095
            r0 &= t0
            ret
        end

    // close_handle_if_valid(arg0=handle)
    align 4
    close_handle_if_valid:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            if a0 == 0 then
                ret
            end
            frame save abi.lr, align 16
                a1 := a0
                a0 = sc.SYS_HANDLE_CLOSE
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // unmap_and_close_vmo(arg0=vmo_h, arg1=mapped_va, arg2=mapped_len)
    align 4
    unmap_and_close_vmo:
        do
            let vh @ abi.s0, va @ abi.s1, mlen @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                vh := a0
                va := a1
                mlen := a2
                if va ~= 0 then
                    if mlen ~= 0 then
                        a0 = sc.SYS_VM_UNMAP
                        movi @a1, pcon.H_SLOT_SELF_SPACE
                        a2 := va
                        a3 := mlen
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                    end
                end
                if vh ~= 0 then
                    a0 := vh
                    invoke close_handle_if_valid
                end
            end
            ret
        end

    // alloc_rw_vmo(arg0=aligned_bytes) -> (ret0=va, ret1=vmo_h) or (0, 0) on error
    align 4
    alloc_rw_vmo:
        do
            let sz @ abi.s0, vh @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1
            frame save abi.lr, abi.s0, abi.s1, align 16
                sz := a0
                vh = 0
                if sz == 0 then
                    r0 = 0
                    r1 = 0
                    goto .done
                end
                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, pcon.H_SLOT_SELF_JOB
                a2 := sz
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    r1 = 0
                    goto .done
                end
                vh := r0

                movi @a0, pcon.H_SLOT_SELF_SPACE
                a1 = 0
                a2 := vh
                a3 = 0
                a4 := sz
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    a0 := vh
                    invoke close_handle_if_valid
                    r0 = 0
                    r1 = 0
                    goto .done
                end
                r1 := vh
            .done:
            end
            ret
        end

    // wait_channel_signal(arg0=channel_h, arg1=sig_mask) -> (ret0=err, ret1=ready_mask)
    // Uses a scoped 2-slot Port so kernel PortBindRec / cq_reserved credits are released immediately.
    align 4
    wait_channel_signal:
        do
            let ch_h @ abi.s0, sigs @ abi.s1, port_h @ abi.s2, res_err @ abi.s3, ready_mask @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ev: u8[ipc.PortEvent.SIZE]), align 16
                ch_h := a0
                sigs := a1
                port_h = 0
                ready_mask = 0

                a0 = sc.SYS_PORT_CREATE
                movi @a1, pcon.H_SLOT_SELF_JOB
                a2 = 2
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    res_err := r1
                    goto .done
                end
                port_h := r0

                a0 = sc.SYS_PORT_BIND
                a1 := port_h
                a2 := ch_h
                a3 := sigs
                a4 = 1
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    res_err := r1
                    goto .close_port
                end

                a0 = sc.SYS_PORT_WAIT
                a1 := port_h
                addr_stack @a2, frame.ev
                a3 = 1
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    res_err := r1
                    goto .close_port
                end

                addr_stack @t0, frame.ev
                ready_mask = mem64[t0 + ipc.PortEvent.result0]
                res_err = err.OK

            .close_port:
                if port_h ~= 0 then
                    a0 := port_h
                    invoke close_handle_if_valid
                end
            .done:
                r0 := res_err
                r1 := ready_mask
            end
            ret
        end

    // recv_request(arg0=channel_h, arg1=req_ptr, arg2=handle_out_ptr) -> (ret0=bytes|(hcnt<<32), ret1=err)
    // Blocks cleanly on Port (0% idle CPU) when channel queue is temporarily empty.
    align 4
    recv_request:
        do
            let ch_h @ abi.s0, req_p @ abi.s1, h_p @ abi.s2, ready_m @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(desc: u8[ipc.ChanMsgDesc.SIZE]), align 16
                ch_h := a0
                req_p := a1
                h_p := a2

            .recv_try:
                addr_stack @t0, frame.desc
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = req_p
                t1 = proto.GimgRequest.SIZE
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = h_p
                t1 = 1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_RECV
                a1 := ch_h
                addr_stack @a2, frame.desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                movi @t0, err.ERR_AGAIN
                if r1 ~= t0 then
                    goto .done
                end

                a0 := ch_h
                a1 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                invoke wait_channel_signal
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end
                ready_m := r1

                // Always re-attempt recv before checking peer_closed so a message sent right before close is received.
                addr_stack @t0, frame.desc
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = req_p
                t1 = proto.GimgRequest.SIZE
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = h_p
                t1 = 1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_RECV
                a1 := ch_h
                addr_stack @a2, frame.desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                movi @t0, err.ERR_AGAIN
                if r1 == t0 then
                    t0 := ready_m
                    t0 &= ipc.SIG_PEER_CLOSED
                    if t0 ~= 0 then
                        r0 = 0
                        movi @r1, err.ERR_PEER_CLOSED
                        goto .done
                    end
                    goto .recv_try
                end
            .done:
            end
            ret
        end

    // send_reply(arg0=channel_h, arg1=reply_ptr, arg2=optional_vmo_h) -> ret0=err
    // When optional_vmo_h != 0 (already permanently sealed VMO_F_SEALED_RO NX), duplicates and transfers
    // with RIGHT_READ | RIGHT_MAP | RIGHT_INSPECT | RIGHT_DUP | RIGHT_TRANSFER (stripping WRITE/EXEC/CONTROL).
    align 4
    send_reply:
        do
            let ch_h @ abi.s0, rep_p @ abi.s1, vmo_h @ abi.s2, dup_h @ abi.s3, send_err @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(desc: u8[ipc.ChanMsgDesc.SIZE], grant: u8[st.HandleGrant.SIZE]), align 16
                ch_h := a0
                rep_p := a1
                vmo_h := a2
                dup_h = 0

                if vmo_h ~= 0 then
                    a0 = sc.SYS_HANDLE_DUP
                    a1 := vmo_h
                    movi @a2, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT | typ.RIGHT_DUP | typ.RIGHT_TRANSFER
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    dup_h := r0
                end

            .send_try:
                addr_stack @t0, frame.desc
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = rep_p
                t1 = proto.GimgReply.SIZE
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                if dup_h ~= 0 then
                    addr_stack @a0, frame.grant
                    mem64[a0 + st.HandleGrant.src_handle] = dup_h
                    t1 = 0
                    mem32[a0 + st.HandleGrant.dst_slot] = t1:32
                    movi @t1, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT | typ.RIGHT_DUP | typ.RIGHT_TRANSFER
                    mem32[a0 + st.HandleGrant.rights_mask] = t1:32
                    t1 = st.GRANT_MOVE
                    mem32[a0 + st.HandleGrant.flags] = t1:32
                    t1 = 0
                    mem32[a0 + st.HandleGrant.pad] = t1:32
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = a0
                    t1 = 1
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                else
                    t1 = 0
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                end
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_SEND
                a1 := ch_h
                addr_stack @a2, frame.desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                movi @t0, err.ERR_AGAIN
                if r1 == t0 then
                    a0 := ch_h
                    a1 = ipc.SIG_WRITABLE | ipc.SIG_PEER_CLOSED
                    invoke wait_channel_signal
                    if r0 ~= err.OK then
                        send_err := r0
                        goto .fail_close_dup
                    end
                    t0 := r1
                    t0 &= ipc.SIG_PEER_CLOSED
                    if t0 ~= 0 then
                        movi @send_err, err.ERR_PEER_CLOSED
                        goto .fail_close_dup
                    end
                    goto .send_try
                end
                if r1 ~= err.OK then
                    send_err := r1
                    goto .fail_close_dup
                end
                r0 = err.OK
                goto .done

            .fail_close_dup:
                if dup_h ~= 0 then
                    a0 := dup_h
                    invoke close_handle_if_valid
                end
                r0 := send_err
            .done:
            end
            ret
        end

    // send_error_reply(arg0=channel_h, arg1=status_u32)
    align 4
    send_error_reply:
        do
            let ch_h @ abi.s0, st_code @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, locals(rep: u8[proto.GimgReply.SIZE]), align 16
                ch_h := a0
                st_code := a1
                addr_stack @a0, frame.rep
                a1 = proto.GimgReply.SIZE
                invoke img.zero_bytes

                addr_stack @t0, frame.rep
                movi @t1, proto.GIMG_MAGIC
                mem32[t0 + proto.GimgReply.magic] = t1:32
                mem32[t0 + proto.GimgReply.status] = st_code:32

                a0 := ch_h
                a1 := t0
                a2 = 0
                invoke send_reply
            end
            ret
        end

    // publish_output_vmo(arg0=channel_h, arg1=work_vmo, arg2=work_va, arg3=work_sz, arg4=out_bytes)
    // Takes ownership of (work_vmo, work_va, work_sz), probes produced output metadata, trims into
    // exact page-sized VmObj when smaller, unmaps all RW mappings, permanently seals RO NX
    // (VMO_SEAL_FLAG_READ_ONLY), and sends GimgReply + attenuated RO VmObj.
    align 4
    publish_output_vmo:
        do
            let ch_h @ abi.s0, work_vmo @ abi.s1, work_va @ abi.s2, work_sz @ abi.s3, out_bytes @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(rep: u8[proto.GimgReply.SIZE], info: u8[img.ImageInfo.SIZE], final_vmo: u64, final_va: u64, exact_sz: u64), align 16
                ch_h := a0
                work_vmo := a1
                work_va := a2
                work_sz := a3
                out_bytes := a4
                t0 = 0
                mem64[stack + frame.final_vmo] = t0
                mem64[stack + frame.final_va] = t0
                mem64[stack + frame.exact_sz] = t0

                // Validate produced size and probe final output metadata
                if out_bytes == 0 then
                    a0 := work_vmo
                    a1 := work_va
                    a2 := work_sz
                    invoke unmap_and_close_vmo
                    a0 := ch_h
                    a1 = img.ERR_ENCODE_FAILED
                    invoke send_error_reply
                    goto .done
                end
                if out_bytes >u work_sz then
                    a0 := work_vmo
                    a1 := work_va
                    a2 := work_sz
                    invoke unmap_and_close_vmo
                    a0 := ch_h
                    a1 = img.ERR_ENCODE_FAILED
                    invoke send_error_reply
                    goto .done
                end

                a0 := work_va
                a1 := out_bytes
                addr_stack @a2, frame.info
                invoke img.probe_image
                if r0 ~= img.OK then
                    a0 := work_vmo
                    a1 := work_va
                    a2 := work_sz
                    invoke unmap_and_close_vmo
                    a0 := ch_h
                    a1 = img.ERR_VERIFY_FAILED
                    invoke send_error_reply
                    goto .done
                end

                a0 := out_bytes
                invoke align_up_page
                if r0 == 0 then
                    a0 := work_vmo
                    a1 := work_va
                    a2 := work_sz
                    invoke unmap_and_close_vmo
                    a0 := ch_h
                    a1 = img.ERR_ENCODE_FAILED
                    invoke send_error_reply
                    goto .done
                end
                mem64[stack + frame.exact_sz] = r0

                if r0 == work_sz then
                    // Work buffer is already exact page-aligned size: unmap RW & seal directly
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, pcon.H_SLOT_SELF_SPACE
                    a2 := work_va
                    a3 := work_sz
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    work_va = 0
                    mem64[stack + frame.final_vmo] = work_vmo
                    work_vmo = 0
                else
                    // Allocate exact-sized trimmed VmObj, copy out_bytes, release oversized work buffer
                    a0 := r0
                    invoke alloc_rw_vmo
                    if r0 == 0 then
                        a0 := work_vmo
                        a1 := work_va
                        a2 := work_sz
                        invoke unmap_and_close_vmo
                        a0 := ch_h
                        a1 = img.ERR_OUTPUT_TOO_SMALL
                        invoke send_error_reply
                        goto .done
                    end
                    mem64[stack + frame.final_va] = r0
                    mem64[stack + frame.final_vmo] = r1

                    a0 := r0
                    a1 := work_va
                    a2 := out_bytes
                    invoke img.copy_bytes

                    a0 := work_vmo
                    a1 := work_va
                    a2 := work_sz
                    invoke unmap_and_close_vmo
                    work_vmo = 0
                    work_va = 0

                    // Unmap our RW mapping of final_vmo before sealing immutable RO NX
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, pcon.H_SLOT_SELF_SPACE
                    a2 = mem64[stack + frame.final_va]
                    a3 = mem64[stack + frame.exact_sz]
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    t0 = 0
                    mem64[stack + frame.final_va] = t0
                end

                // Permanently seal output VmObj immutable read-only NX (VMO_F_SEALED_RO)
                a0 = sc.SYS_VMOBJ_SEAL_EXEC
                a1 = mem64[stack + frame.final_vmo]
                a2 = mm.VMO_SEAL_FLAG_READ_ONLY
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = mem64[stack + frame.final_vmo]
                    invoke close_handle_if_valid
                    a0 := ch_h
                    a1 = img.ERR_ENCODE_FAILED
                    invoke send_error_reply
                    goto .done
                end

                // Build GimgReply and send with attenuated RO VmObj handle
                addr_stack @a0, frame.rep
                a1 = proto.GimgReply.SIZE
                invoke img.zero_bytes

                addr_stack @t0, frame.rep
                addr_stack @a1, frame.info
                movi @t1, proto.GIMG_MAGIC
                mem32[t0 + proto.GimgReply.magic] = t1:32
                t1 = img.OK
                mem32[t0 + proto.GimgReply.status] = t1:32
                t1:32 = mem32[a1 + img.ImageInfo.format]
                mem32[t0 + proto.GimgReply.fmt] = t1:32
                t1:32 = mem32[a1 + img.ImageInfo.width]
                mem32[t0 + proto.GimgReply.width] = t1:32
                t1:32 = mem32[a1 + img.ImageInfo.height]
                mem32[t0 + proto.GimgReply.height] = t1:32
                t1:32 = mem32[a1 + img.ImageInfo.channels]
                mem32[t0 + proto.GimgReply.channels] = t1:32
                mem64[t0 + proto.GimgReply.out_len] = out_bytes

                a0 := ch_h
                a1 := t0
                a2 = mem64[stack + frame.final_vmo]
                invoke send_reply

                // Close our own handle reference to final_vmo (receiver owns the moved attenuated dup)
                a0 = mem64[stack + frame.final_vmo]
                invoke close_handle_if_valid
            .done:
            end
            ret
        end

    // handle_info(arg0=channel_h, arg1=in_va, arg2=in_len)
    align 4
    handle_info:
        do
            let ch_h @ abi.s0, in_va @ abi.s1, in_len @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(info: u8[img.ImageInfo.SIZE], rep: u8[proto.GimgReply.SIZE]), align 16
                ch_h := a0
                in_va := a1
                in_len := a2

                a0 := in_va
                a1 := in_len
                addr_stack @a2, frame.info
                invoke img.probe_image
                if r0 ~= img.OK then
                    a1 := r0
                    a0 := ch_h
                    invoke send_error_reply
                    goto .done
                end

                addr_stack @a0, frame.rep
                a1 = proto.GimgReply.SIZE
                invoke img.zero_bytes

                addr_stack @t0, frame.rep
                addr_stack @a1, frame.info
                movi @t1, proto.GIMG_MAGIC
                mem32[t0 + proto.GimgReply.magic] = t1:32
                t1 = img.OK
                mem32[t0 + proto.GimgReply.status] = t1:32
                t1:32 = mem32[a1 + img.ImageInfo.format]
                mem32[t0 + proto.GimgReply.fmt] = t1:32
                t1:32 = mem32[a1 + img.ImageInfo.width]
                mem32[t0 + proto.GimgReply.width] = t1:32
                t1:32 = mem32[a1 + img.ImageInfo.height]
                mem32[t0 + proto.GimgReply.height] = t1:32
                t1:32 = mem32[a1 + img.ImageInfo.channels]
                mem32[t0 + proto.GimgReply.channels] = t1:32

                a0 := ch_h
                a1 := t0
                a2 = 0
                invoke send_reply
            .done:
            end
            ret
        end

    // handle_transcode(arg0=channel_h, arg1=in_va, arg2=in_len, arg3=to_png_flag)
    // to_png_flag == 0 -> OP_TO_QOI, to_png_flag == 1 -> OP_TO_PNG.
    align 4
    handle_transcode:
        do
            let ch_h @ abi.s0, in_va @ abi.s1, in_len @ abi.s2, to_png @ abi.s3, st_code @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(info: u8[img.ImageInfo.SIZE], scr_vmo: u64, scr_va: u64, scr_sz: u64, out_vmo: u64, out_va: u64, out_sz: u64, out_len: u64), align 16
                ch_h := a0
                in_va := a1
                in_len := a2
                to_png := a3
                t0 = 0
                mem64[stack + frame.scr_vmo] = t0
                mem64[stack + frame.scr_va] = t0
                mem64[stack + frame.scr_sz] = t0
                mem64[stack + frame.out_vmo] = t0
                mem64[stack + frame.out_va] = t0
                mem64[stack + frame.out_sz] = t0
                mem64[stack + frame.out_len] = t0

                // 1. Probe input image to validate format & compute exact scratch/output sizes
                a0 := in_va
                a1 := in_len
                addr_stack @a2, frame.info
                invoke img.probe_image
                if r0 ~= img.OK then
                    a1 := r0
                    a0 := ch_h
                    invoke send_error_reply
                    goto .done
                end

                // Compute exact required scratch VmObj size
                a0 := in_va
                a1 := in_len
                addr_stack @a2, frame.info
                a3 := to_png
                invoke img.required_scratch_bytes
                if r0 == 0 then
                    a0 := ch_h
                    a1 = img.ERR_UNSUPPORTED_FORMAT
                    invoke send_error_reply
                    goto .done
                end
                a0 := r0
                invoke align_up_page
                movi @t0, MAX_SCRATCH_VMO_BYTES
                if r0 == 0 then
                    a0 := ch_h
                    a1 = img.ERR_SCRATCH_TOO_SMALL
                    invoke send_error_reply
                    goto .done
                elseif r0 >u t0 then
                    a0 := ch_h
                    a1 = img.ERR_SCRATCH_TOO_SMALL
                    invoke send_error_reply
                    goto .done
                end
                mem64[stack + frame.scr_sz] = r0

                // Compute exact upper-bound output VmObj size
                addr_stack @a0, frame.info
                if to_png ~= 0 then
                    a1 = img.FMT_PNG
                else
                    a1 = img.FMT_QOI
                end
                invoke img.max_output_bytes
                if r0 == 0 then
                    a0 := ch_h
                    a1 = img.ERR_DIM_OUT_OF_RANGE
                    invoke send_error_reply
                    goto .done
                end
                a0 := r0
                invoke align_up_page
                movi @t0, MAX_OUTPUT_VMO_BYTES
                if r0 == 0 then
                    a0 := ch_h
                    a1 = img.ERR_OUTPUT_TOO_SMALL
                    invoke send_error_reply
                    goto .done
                elseif r0 >u t0 then
                    a0 := ch_h
                    a1 = img.ERR_OUTPUT_TOO_SMALL
                    invoke send_error_reply
                    goto .done
                end
                mem64[stack + frame.out_sz] = r0

                // 2. Allocate scratch & work output VmObjs against worker Job quota
                a0 = mem64[stack + frame.scr_sz]
                invoke alloc_rw_vmo
                if r0 == 0 then
                    a0 := ch_h
                    a1 = img.ERR_SCRATCH_TOO_SMALL
                    invoke send_error_reply
                    goto .done
                end
                mem64[stack + frame.scr_va] = r0
                mem64[stack + frame.scr_vmo] = r1

                a0 = mem64[stack + frame.out_sz]
                invoke alloc_rw_vmo
                if r0 == 0 then
                    a0 = mem64[stack + frame.scr_vmo]
                    a1 = mem64[stack + frame.scr_va]
                    a2 = mem64[stack + frame.scr_sz]
                    invoke unmap_and_close_vmo
                    a0 := ch_h
                    a1 = img.ERR_OUTPUT_TOO_SMALL
                    invoke send_error_reply
                    goto .done
                end
                mem64[stack + frame.out_va] = r0
                mem64[stack + frame.out_vmo] = r1

                // 3. Run freestanding core transcoder
                a0 := in_va
                a1 := in_len
                a2 = mem64[stack + frame.scr_va]
                a3 = mem64[stack + frame.scr_sz]
                a4 = mem64[stack + frame.out_va]
                a5 = mem64[stack + frame.out_sz]
                if to_png ~= 0 then
                    invoke img.transcode_to_png
                else
                    invoke img.transcode_to_qoi
                end
                st_code := r0
                mem64[stack + frame.out_len] = r1

                // 4. Immediately release scratch VmObj to reclaim Job memory quota before trim/seal
                a0 = mem64[stack + frame.scr_vmo]
                a1 = mem64[stack + frame.scr_va]
                a2 = mem64[stack + frame.scr_sz]
                invoke unmap_and_close_vmo

                if st_code ~= img.OK then
                    a0 = mem64[stack + frame.out_vmo]
                    a1 = mem64[stack + frame.out_va]
                    a2 = mem64[stack + frame.out_sz]
                    invoke unmap_and_close_vmo
                    a0 := ch_h
                    a1 := st_code
                    invoke send_error_reply
                    goto .done
                end

                // 5. Trim, seal RO NX, and send GimgReply + attenuated RO out_vmo
                a0 := ch_h
                a1 = mem64[stack + frame.out_vmo]
                a2 = mem64[stack + frame.out_va]
                a3 = mem64[stack + frame.out_sz]
                a4 = mem64[stack + frame.out_len]
                invoke publish_output_vmo
            .done:
            end
            ret
        end

    // run_worker() — Mode A: Confined single-shot RPC worker on HANDLE_GIMG_CTL (Slot 3)
    align 4
    run_worker:
        do
            let ch_h @ abi.s0, rx_hcnt @ abi.s1, op @ abi.s2, in_len @ abi.s3, err_code @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(req: u8[proto.GimgRequest.SIZE], rx_h: u64, in_va: u64, in_aln: u64), align 16
                movi @ch_h, proto.HANDLE_GIMG_CTL
                t0 = 0
                mem64[stack + frame.rx_h] = t0
                mem64[stack + frame.in_va] = t0
                mem64[stack + frame.in_aln] = t0

                // 1. Receive one GimgRequest + 1 RO VmObj handle
                a0 := ch_h
                addr_stack @a1, frame.req
                addr_stack @a2, frame.rx_h
                invoke recv_request
                if r1 ~= err.OK then
                    movi @t0, err.ERR_PEER_CLOSED
                    if r1 == t0 then
                        goto .cleanup
                    end
                    a0 := ch_h
                    a1 = img.ERR_INVALID_ARG
                    invoke send_error_reply
                    goto .cleanup
                end

                // Unpack ret0 = rx_bytes | (rx_hcnt << 32)
                t0 := r0
                movi @t1, 0xffffffff
                t0 &= t1
                rx_hcnt := r0
                rx_hcnt >>= 32

                // 2. Strictly validate request size, handle count, magic, reserved fields, opcode, in_len
                if t0 ~= proto.GimgRequest.SIZE then
                    err_code = img.ERR_INVALID_ARG
                    goto .reply_err
                end
                if rx_hcnt ~= 1 then
                    err_code = img.ERR_INVALID_ARG
                    goto .reply_err
                end

                addr_stack @t0, frame.req
                t1:32 = mem32[t0 + proto.GimgRequest.magic]
                movi @a0, proto.GIMG_MAGIC
                if t1 ~= a0 then
                    err_code = img.ERR_BAD_HEADER
                    goto .reply_err
                end

                t1 = mem16[t0 + proto.GimgRequest.reserved0]
                if t1 ~= 0 then
                    err_code = img.ERR_INVALID_ARG
                    goto .reply_err
                end
                t1:32 = mem32[t0 + proto.GimgRequest.flags]
                if t1 ~= 0 then
                    err_code = img.ERR_INVALID_ARG
                    goto .reply_err
                end
                t1:32 = mem32[t0 + proto.GimgRequest.reserved1]
                if t1 ~= 0 then
                    err_code = img.ERR_INVALID_ARG
                    goto .reply_err
                end

                op = mem16[t0 + proto.GimgRequest.op]
                in_len = mem64[t0 + proto.GimgRequest.in_len]

                if op <u proto.OP_INFO then
                    err_code = img.ERR_INVALID_ARG
                    goto .reply_err
                end
                if op >u proto.OP_TO_PNG then
                    err_code = img.ERR_INVALID_ARG
                    goto .reply_err
                end

                if in_len == 0 then
                    err_code = img.ERR_TRUNCATED
                    goto .reply_err
                end
                movi @t1, proto.MAX_INPUT_BYTES
                if in_len >u t1 then
                    err_code = img.ERR_INVALID_ARG
                    goto .reply_err
                end

                // 3. Map attached input VmObj read-only (kernel enforces OBJ_VMOBJ, RIGHT_READ|RIGHT_MAP, size bounds)
                a0 := in_len
                invoke align_up_page
                if r0 == 0 then
                    err_code = img.ERR_INVALID_ARG
                    goto .reply_err
                end
                mem64[stack + frame.in_aln] = r0

                a4 := r0
                movi @a0, pcon.H_SLOT_SELF_SPACE
                a1 = 0
                a2 = mem64[stack + frame.rx_h]
                a3 = 0
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    movi @t0, err.ERR_RANGE
                    if r1 == t0 then
                        err_code = img.ERR_TRUNCATED
                    else
                        err_code = img.ERR_INVALID_ARG
                    end
                    goto .reply_err
                end
                mem64[stack + frame.in_va] = r0

                // 4. Dispatch validated operation
                if op == proto.OP_INFO then
                    a0 := ch_h
                    a1 = mem64[stack + frame.in_va]
                    a2 := in_len
                    invoke handle_info
                elseif op == proto.OP_TO_QOI then
                    a0 := ch_h
                    a1 = mem64[stack + frame.in_va]
                    a2 := in_len
                    a3 = 0
                    invoke handle_transcode
                else
                    a0 := ch_h
                    a1 = mem64[stack + frame.in_va]
                    a2 := in_len
                    a3 = 1
                    invoke handle_transcode
                end
                goto .cleanup

            .reply_err:
                a0 := ch_h
                a1 := err_code
                invoke send_error_reply

            .cleanup:
                a0 = mem64[stack + frame.rx_h]
                a1 = mem64[stack + frame.in_va]
                a2 = mem64[stack + frame.in_aln]
                invoke unmap_and_close_vmo
            end
            ret
        end

    // ========================================================================
    // Mode B: Interactive Shell Self-Check (Zero-SIMD Console Output + Audit)
    // ========================================================================

    align 4
    write_console_all:
        do
            let ptr @ abi.s0, rem @ abi.s1, retries @ abi.s2, chunk @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                ptr := a0
                rem := a1
                retries = 0
                while rem ~= 0 do
                    chunk := rem
                    movi @t0, CON_WRITE_CHUNK_MAX
                    if chunk >u t0 then
                        chunk := t0
                    end
                    a0 = sc.SYS_STREAM_WRITE
                    movi @a1, pcon.H_PANE_CONSOLE
                    a2 := ptr
                    a3 := chunk
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        if r0 == 0 then
                            break
                        end
                        ptr += r0
                        rem -= r0
                        retries = 0
                    else
                        movi @t0, err.ERR_AGAIN
                        if r1 == t0 then
                            retries += 1
                            movi @t0, CON_WRITE_MAX_RETRY
                            if retries >u t0 then
                                break
                            end
                            a0 = sc.SYS_THREAD_YIELD
                            a1 = 0
                            a2 = 0
                            a3 = 0
                            a4 = 0
                            a5 = 0
                            invoke usys.u_syscall5
                        else
                            break
                        end
                    end
                end
            end
            ret
        end

    align 4
    write_console_cstr:
        do
            let s @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                s := a0
                a1 = 0
                movi @t1, CON_CSTR_MAX_LEN
                while a1 <u t1 do
                    t0 = mem8[s + a1]
                    if t0 == 0 then
                        break
                    end
                    a1 += 1
                end
                if a1 ~= 0 then
                    a0 := s
                    invoke write_console_all
                end
            end
            ret
        end

    // inspect_slot_char(arg0=slot_idx) -> ret0 = ASCII tag ('-', 'S', 'C', 'V', 'P', 'D', 'F', '?')
    align 4
    inspect_slot_char:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, align 16
                a1 := a0
                movi @t0, 1 << 16
                a1 |= t0
                a0 = sc.SYS_HANDLE_INSPECT
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = '-'
                else
                    r0 &= 0xffff
                    if r0 == typ.OBJ_BYTE_STREAM then
                        r0 = 'S'
                    elseif r0 == typ.OBJ_CHANNEL_END then
                        r0 = 'C'
                    elseif r0 == typ.OBJ_VMOBJ then
                        r0 = 'V'
                    elseif r0 == typ.OBJ_PORT then
                        r0 = 'P'
                    elseif r0 == typ.OBJ_DIR then
                        r0 = 'D'
                    elseif r0 == typ.OBJ_FILE then
                        r0 = 'F'
                    else
                        r0 = '?'
                    end
                end
            end
            ret
        end

    // run_self_check() — Mode B: Prints banner, supported formats, and Slot 3..7 confinement self-audit
    align 4
    run_self_check:
        do
            let i @ abi.s0, n @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, locals(audit_buf: u8[64]), align 16
                addr @a0, msg_banner
                invoke write_console_cstr
                addr @a0, msg_formats
                invoke write_console_cstr
                addr @a0, msg_mode
                invoke write_console_cstr

                // Copy audit template "[gimg.exe] confinement s3=? s4=? s5=? s6=? s7=?\n"
                // '?' offsets are 26, 31, 36, 41, 46 (= 26 + i * 5)
                addr @t0, msg_audit
                addr_stack @t1, frame.audit_buf
                n = 0
                while n <u 63 do
                    a0 = mem8[t0 + n]
                    mem8[t1 + n] = a0
                    if a0 == 0 then
                        break
                    end
                    n += 1
                end

                i = 0
                while i <u 5 do
                    a0 := i
                    a0 += 3
                    invoke inspect_slot_char
                    t0 := i
                    t1 = 5
                    t0 *= t1
                    t0 += 26
                    addr_stack @t1, frame.audit_buf
                    mem8[t1 + t0] = r0
                    i += 1
                end

                addr_stack @a0, frame.audit_buf
                a1 := n
                invoke write_console_all
            end
            ret
        end

    // ========================================================================
    // Entry Point (_start)
    // ========================================================================

    align 4
    _start:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1

            // Probe Slot 3 (HANDLE_GIMG_CTL): ChannelEnd -> Mode A (RPC worker), else Mode B (self-check)
            a0 = sc.SYS_HANDLE_INSPECT
            movi @a1, proto.HANDLE_GIMG_CTL
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 == err.OK then
                r0 &= 0xffff
                if r0 == typ.OBJ_CHANNEL_END then
                    invoke run_worker
                    goto .exit_ok
                end
            end

            invoke run_self_check

        .exit_ok:
            a0 = sc.SYS_PROC_EXIT
            a1 = 0
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
        .spin:
            a0 = sc.SYS_THREAD_YIELD
            a1 = 0
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            goto .spin
        end

    // Emit shared runtime & GIMG core modules (zero duplication)
    emit usys.text
    emit deflate.text
    emit png.text
    emit qoi.text
    emit jpeg.text
    emit img.text
end
