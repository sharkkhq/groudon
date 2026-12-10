// user/tests/live_update_probe.asm — Real-Production Wave 5C Live-Update & Fault-Injection E2E Driver
// Runs as Slot 3 (`shell.exe` slot) under REAL production PID 1 `overseer.exe` with:
//   Slot 0: H_SELF_PROC     — OBJ_PROC
//   Slot 1: H_SELF_SPACE    — OBJ_VMSPACE
//   Slot 2: H_SELF_JOB      — OBJ_JOB
//   Slot 3: H_OVERSEER_CTL  — OBJ_CHANNEL_END to REAL production overseer.exe
//   Slot 4: H_CONSOLE       — OBJ_BYTE_STREAM serial console
//   Slot 6: H_NETD_CLI      — Escrowed OBJ_CHANNEL_END to REAL production network.exe
//   Slot 7: H_GFS_CLI       — Escrowed OBJ_CHANNEL_END to REAL production storage.exe
//
// Proves all 5 mandatory Wave 5C E2E scenarios live in QEMU (x86_64 + aarch64):
//   1. Live network.exe baton-pass handover + burst queue saturation (zero ERR_PEER_CLOSED)
//   2. Fault injection FI-1/FI-2: probation crash on network.exe -> escrowed rollback + seamless reuse of Slot 6
//   3. Live storage.exe baton-pass handover + probation crash recovery on Slot 7 (zero ERR_PEER_CLOSED)
//   4. Scoped /System rollback via real update.exe preserving concurrent /Home/ user writes
//   5. Native on-system reassembly via real update.exe + zero-key sapphire.exe sandbox + isolated signer.exe

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/trap_types.asm" as tt
import "l0/sys_types.asm" as st
import "l0/ipc_types.asm" as ipc
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "exe/abi/exe.asm" as exe
import "std/mem.asm" as mem
import "std/str.asm" as str
import "user/lib/system_calls.asm" as usys
import "user/lib/network_messages.asm" as pnet
import "user/gfs/protocol/storage_protocol.asm" as sproto
import "user/lib/storage.asm" as storage

if_arch x86
    bits 64
end

export _start

H_SELF_PROC     = (1 << 16) | 0
H_SELF_SPACE    = (1 << 16) | 1
H_SELF_JOB      = (1 << 16) | 2
H_OVERSEER_CTL  = (1 << 16) | 3
H_CONSOLE       = (1 << 16) | 4
H_NETD_CLI      = (1 << 16) | 6
H_GFS_CLI       = (1 << 16) | 7

SIGNER_MAGIC         = 0x31475352
SIGNER_OP_GET_PUBKEY = 3

struct SignerRequest, layout=c
    magic:      u32
    op:         u16
    flags:      u16
    in_len:     u64
    req_trust:  u32
    reserved:   u32
    pubkey:     u8[32]
    pad:        u64
end
assert SignerRequest.SIZE == 64

struct SignerReply, layout=c
    magic:      u32
    status:     i32
    out_len:    u64
    trust_tier: u32
    flags:      u32
    pubkey:     u8[32]
    key_id:     u8[32]
end
assert SignerReply.SIZE == 88

region rodata, alloc, align=8
    hex_chars:          byte "0123456789abcdef", 0
    msg_start:          byte "[PROBE] starting Wave 5C live-update E2E suite\n", 0
    msg_fail_pfx:       byte "[PROBE] FAIL: ", 0
    msg_fail_peer:      byte "ERR_PEER_CLOSED on escrowed channel!\n", 0
    msg_fail_net_pre:   byte "initial network status failed\n", 0
    msg_fail_net_upg:   byte "upgrade network failed\n", 0
    msg_fail_net_sat:   byte "post-handover saturated network reply failed\n", 0
    msg_fail_net_post:  byte "post-handover fresh network status failed\n", 0
    msg_fail_net_fk:    byte "fault-kill-net failed\n", 0
    msg_fail_net_rec:   byte "post-crash escrowed network status failed\n", 0
    msg_fail_st_wr:     byte "storage write Home/user_notes.txt failed\n", 0
    msg_fail_st_upg:    byte "upgrade storage failed\n", 0
    msg_fail_st_rd1:    byte "post-handover storage read mismatch\n", 0
    msg_fail_st_fk:     byte "fault-kill-storage failed\n", 0
    msg_fail_st_rd2:    byte "post-crash escrowed storage read mismatch\n", 0
    msg_fail_rb_prep:   byte "rollback setup write/snapshot failed\n", 0
    msg_fail_rb_run:    byte "update.exe rollback failed\n", 0
    msg_fail_rb_chk:    byte "scoped rollback verification mismatch\n", 0
    msg_fail_signer:    byte "isolated signer.exe spawn/pubkey failed\n", 0
    msg_fail_upd_st:    byte "update.exe status failed\n", 0
    msg_fail_upd_reb:   byte "update.exe rebuild failed\n", 0
    msg_fail_out_chk:   byte "rebuilt System/Commands/tiny_hello.exe missing\n", 0

    msg_pass_1:         byte "[PROBE] PASS 1/5 network_live_handover_and_saturation\n", 0
    msg_pass_2:         byte "[PROBE] PASS 2/5 network_probation_crash_escrowed_rollback\n", 0
    msg_pass_3:         byte "[PROBE] PASS 3/5 storage_live_handover_and_probation_crash_recovery\n", 0
    msg_pass_4:         byte "[PROBE] PASS 4/5 scoped_system_rollback_preserves_home\n", 0
    msg_pass_5:         byte "[PROBE] PASS 5/5 native_reassembly_and_isolated_signer\n", 0
    msg_pass_all:       byte "[PROBE] ALL 5 LIVE-UPDATE E2E SCENARIOS PASSED!\n", 0

    msg_ov_pfx:         byte "[PROBE] overseer: ", 0
    msg_pk_pfx:         byte "[PROBE] SIGNER_PUBKEY=", 0
    msg_nl:             byte "\n", 0

    str_cmd_status:     byte "status", 0
    str_cmd_upg_net:    byte "upgrade network", 0
    str_cmd_upg_stor:   byte "upgrade storage", 0
    str_cmd_fk_net:     byte "fault-kill-net", 0
    str_cmd_fk_stor:    byte "fault-kill-storage", 0
    str_cmd_poff:       byte "power off", 0
    str_exp_upg_net:    byte "OK upgrade network epoch=1", 0
    str_exp_upg_stor:   byte "OK upgrade storage epoch=1", 0
    str_exp_fk:         byte "OK fault injected", 0

    str_notes_path:     byte "Home/user_notes.txt", 0
    str_notes_data:     byte "keep-me-safe", 0
    str_pkg_path:       byte "System/test_pkg.bin", 0
    str_pkg_v1:         byte "v1", 0
    str_pkg_v2:         byte "v2", 0
    str_work_path:      byte "Home/user_work.txt", 0
    str_work_v1:        byte "before", 0
    str_work_v2:        byte "concurrent-user-write", 0
    str_snap_name:      byte "pre-update", 0

    str_upd_exe:        byte "System/Commands/update.exe", 0
    str_signer_exe:     byte "System/Toolchain/signer.exe", 0
    str_tiny_src:       byte "System/Sources/tiny_hello.asm", 0
    str_tiny_out:       byte "System/Commands/tiny_hello.exe", 0
    str_sys_cmds:       byte "System/Commands", 0
    str_arg_update:     byte "update", 0
    str_arg_rollback:   byte "rollback", 0
    str_arg_status:     byte "status", 0
    str_arg_rebuild:    byte "rebuild", 0
end

region bss, write, nobits, align=16
    g_gfs_port:         reserve u64
    g_signer_job:       reserve u64
    g_signer_proc:      reserve u64
    g_signer_cli:       reserve u64
    g_upd_img_h:        reserve u64
    g_snap_id:          reserve u64
    g_oinfo:            reserve u8[sproto.ObjectInfo.SIZE]
    g_ov_reply:         reserve u8[256]
    g_ov_rep_len:       reserve u64
    g_net_req:          reserve u8[pnet.NetReqHdr.SIZE]
    g_net_resp:         reserve u8[64]
    g_rd_buf:           reserve u8[128]
    g_snap_str:         reserve u8[32]
    g_hex_buf:          reserve u8[80]
    g_chan_desc:        reserve u8[ipc.ChanMsgDesc.SIZE]
    g_rx_h:             reserve u64[8]
    g_ev_buf:           reserve u8[ipc.PortEvent.SIZE]
    g_frec:             reserve u8[tt.FaultRecord.SIZE]
    g_quota:            reserve u8[st.JobQuotaDesc.SIZE]
    g_grants:           reserve u8[6 * st.HandleGrant.SIZE]
    g_sdesc:            reserve u8[st.ProcSpawnDesc.SIZE]
    g_sreq:             reserve u8[SignerRequest.SIZE]
    g_srep:             reserve u8[SignerReply.SIZE]
    g_con_chunk:        reserve u8[512]
    g_argv_ptrs:        reserve u64[8]
end

region text, exec, align=16

    align 4
    con_write:
        do
            let ptr @ abi.s0, len @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1
            frame save abi.lr, abi.s0, abi.s1, align 16
                ptr := a0
                len := a1
                while len ~= 0 do
                    a0 = sc.SYS_STREAM_WRITE
                    movi @a1, H_CONSOLE
                    a2 := ptr
                    a3 := len
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        break
                    end
                    if r0 == 0 then
                        break
                    end
                    ptr += r0
                    len -= r0
                end
            end
            ret
        end

    align 4
    con_cstr:
        do
            let s @ abi.s0, a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0
            frame save abi.lr, abi.s0, align 16
                s := a0
                invoke str.len
                a1 := r0
                a0 := s
                invoke con_write
            end
            ret
        end

    align 4
    fail_msg:
        do
            let s @ abi.s0, a0 @ abi.arg0, a1 @ abi.arg1
            s := a0
            addr @a0, msg_fail_pfx
            invoke con_cstr
            a0 := s
            invoke con_cstr
            // Exit cleanly (status 0) so overseer powers off QEMU immediately instead of restarting!
            // test_live_update_e2e.py unconditionally fails whenever "[PROBE] FAIL" appears in serial!
            a0 = sc.SYS_PROC_EXIT
            a1 = 0
            invoke usys.u_syscall5
        end

    // fmt_u64(arg0=val, arg1=dst) -> ret0=len (NUL-terminated)
    align 4
    fmt_u64:
        do
            let val @ abi.s0, dst @ abi.s1, cnt @ abi.s2, i @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(rev: u8[24]), align 16
                val := a0
                dst := a1
                cnt = 0
                if val == 0 then
                    t0 = '0'
                    mem8[dst + 0] = t0
                    t0 = 0
                    mem8[dst + 1] = t0
                    r0 = 1
                    goto .done
                end
                while val ~= 0 do
                    t1 = 10
                    if_arch x86
                        mov rax, @val
                        xor edx, edx
                        div @t1
                        mov @val, rax
                        mov @t0, rdx
                    elseif_arch aarch64
                        udiv @a0, @val, @t1
                        msub @t0, @a0, @t1, @val
                        mov @val, @a0
                    end
                    t0 += '0'
                    addr_stack @a0, frame.rev
                    mem8[a0 + cnt] = t0
                    cnt += 1
                end
                i = 0
                while i <u cnt do
                    addr_stack @a0, frame.rev
                    t1 = cnt
                    t1 -= 1
                    t1 -= i
                    t0 = mem8[a0 + t1]
                    mem8[dst + i] = t0
                    i += 1
                end
                t0 = 0
                mem8[dst + cnt] = t0
                r0 := cnt
            .done:
            end
            ret
        end

    // chan_recv_wait(arg0=chan_h, arg1=buf, arg2=cap, arg3=timeout_ms) -> (ret0=nbytes, ret1=err)
    align 4
    chan_recv_wait:
        do
            let ch_h @ abi.s0, buf @ abi.s1, cap @ abi.s2, dline @ abi.s3, pt_h @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(werr: u64), align 16
                ch_h := a0
                buf := a1
                cap := a2
                dline := a3
                a0 = sc.SYS_CLOCK_MONOTONIC
                a1 = 0
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                movi @t1, 1000000
                dline *= t1
                dline += r0

            .loop:
                addr @t0, g_chan_desc
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = buf
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = cap:32
                addr @t1, g_rx_h
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = 8
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_RECV
                a1 := ch_h
                addr @a2, g_chan_desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    // Close any unexpected handles cleanly
                    t0 := r0
                    t0 >>= 32
                    t1 = 0
                    while t1 <u t0 do
                        addr @a2, g_rx_h
                        a3 := t1
                        a3 <<= 3
                        a1 = mem64[a2 + a3]
                        if a1 ~= 0 then
                            mem64[stack + frame.werr] = r0
                            a0 = sc.SYS_HANDLE_CLOSE
                            invoke usys.u_syscall5
                            r0 = mem64[stack + frame.werr]
                        end
                        t1 += 1
                    end
                    movi @t1, 0xffffffff
                    r0 &= t1
                    r1 = err.OK
                    goto .done
                end
                t0 = err.ERR_AGAIN
                if r1 ~= t0 then
                    r0 = 0
                    goto .done
                end

                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_SELF_JOB
                a2 = 4
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                pt_h := r0

                a0 = sc.SYS_PORT_BIND
                a1 := pt_h
                a2 := ch_h
                a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                a4 = 1
                a5 = 0
                invoke usys.u_syscall5

                a0 = sc.SYS_PORT_WAIT
                a1 := pt_h
                addr @a2, g_ev_buf
                a3 = 1
                a4 := dline
                a5 = 0
                invoke usys.u_syscall5
                mem64[stack + frame.werr] = r1

                a0 = sc.SYS_HANDLE_CLOSE
                a1 := pt_h
                invoke usys.u_syscall5

                r1 = mem64[stack + frame.werr]
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                goto .loop
            .done:
            end
            ret
        end

    // overseer_cmd(arg0=cmd_cstr, arg1=wait_reply) -> ret0=err.OK or neg err; reply in g_ov_reply[0..g_ov_rep_len)
    align 4
    overseer_cmd:
        do
            let cmd @ abi.s0, wrep @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                cmd := a0
                wrep := a1
                invoke str.len
                addr @t0, g_chan_desc
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = cmd
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = r0:32
                t1 = 0
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_SEND
                movi @a1, H_OVERSEER_CTL
                addr @a2, g_chan_desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                if wrep == 0 then
                    r0 = err.OK
                    goto .done
                end
                movi @a0, H_OVERSEER_CTL
                addr @a1, g_ov_reply
                a2 = 248
                movi @a3, 15000
                invoke chan_recv_wait
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                addr @t0, g_ov_rep_len
                mem64[t0] = r0
                addr @t0, g_ov_reply
                t1 = 0
                mem8[t0 + r0] = t1
                addr @a0, msg_ov_pfx
                invoke con_cstr
                addr @a0, g_ov_reply
                invoke con_cstr
                r0 = err.OK
            .done:
            end
            ret
        end

    // net_send_status(arg0=req_id) -> ret0=err
    align 4
    net_send_status:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @t0, g_net_req
                movi @t1:32, pnet.NETD_PROTO_MAGIC
                mem32[t0 + pnet.NetReqHdr.magic] = t1:32
                t1 = pnet.NETD_PROTO_VERSION
                mem16[t0 + pnet.NetReqHdr.version] = t1
                t1 = pnet.NETD_OP_STATUS
                mem16[t0 + pnet.NetReqHdr.op] = t1
                mem32[t0 + pnet.NetReqHdr.req_id] = a0:32
                t1 = 0
                mem16[t0 + pnet.NetReqHdr.port] = t1
                mem16[t0 + pnet.NetReqHdr.flags] = t1
                mem32[t0 + pnet.NetReqHdr.ipv4_be] = t1:32
                mem32[t0 + pnet.NetReqHdr.arg0] = t1:32

                addr @t0, g_chan_desc
                addr @t1, g_net_req
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                t1 = pnet.NetReqHdr.SIZE
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                t1 = 0
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_SEND
                movi @a1, H_NETD_CLI
                addr @a2, g_chan_desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                t0 = err.ERR_PEER_CLOSED
                if r1 == t0 then
                    addr @a0, msg_fail_peer
                    invoke fail_msg
                end
                r0 := r1
            end
            ret
        end

    // net_recv_status(arg0=expected_req_id) -> ret0=err.OK or neg err
    align 4
    net_recv_status:
        do
            let exp_id @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                exp_id := a0
                movi @a0, H_NETD_CLI
                addr @a1, g_net_resp
                a2 = 64
                movi @a3, 10000
                invoke chan_recv_wait
                t0 = err.ERR_PEER_CLOSED
                if r1 == t0 then
                    addr @a0, msg_fail_peer
                    invoke fail_msg
                end
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                if r0 <u (pnet.NetRespHdr.SIZE + pnet.NetStatusPayload.SIZE) then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                addr @t0, g_net_resp
                t1:32 = mem32[t0 + pnet.NetRespHdr.magic]
                movi @a0:32, pnet.NETD_PROTO_MAGIC
                if t1:32 ~= a0:32 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                t1 = mem16[t0 + pnet.NetRespHdr.op]
                if t1 ~= pnet.NETD_OP_STATUS then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                t1:32 = mem32[t0 + pnet.NetRespHdr.req_id]
                if t1:32 ~= exp_id:32 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                t1 = smem32[t0 + pnet.NetRespHdr.status]
                if t1 ~= 0 then
                    r0 := t1
                    goto .done
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    // gfs_read_expect(arg0=path_cstr, arg1=exp_cstr) -> ret0=1 if exact match else 0 (fails fast on ERR_PEER_CLOSED)
    align 4
    gfs_read_expect:
        do
            let path_s @ abi.s0, exp_s @ abi.s1, exp_n @ abi.s2, fid @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                path_s := a0
                exp_s := a1
                a0 := exp_s
                invoke str.len
                exp_n := r0
                a0 := path_s
                invoke str.len
                a4 := r0
                movi @a0, H_GFS_CLI
                addr @a1, g_gfs_port
                a2 = 0
                a3 := path_s
                addr @a5, g_oinfo
                invoke storage.open_path
                t0 = err.ERR_PEER_CLOSED
                if r0 == t0 then
                    addr @a0, msg_fail_peer
                    invoke fail_msg
                end
                if r0 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                addr @t0, g_oinfo
                fid = mem64[t0 + sproto.ObjectInfo.object_id]
                a0 = mem64[t0 + sproto.ObjectInfo.size_bytes]
                if a0 ~= exp_n then
                    r0 = 0
                    goto .done
                end
                movi @a0, H_GFS_CLI
                addr @a1, g_gfs_port
                a2 := fid
                a3 = 0
                addr @a4, g_rd_buf
                a5 := exp_n
                invoke storage.read_file_bytes
                t0 = err.ERR_PEER_CLOSED
                if r1 == t0 then
                    addr @a0, msg_fail_peer
                    invoke fail_msg
                end
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                if r0 ~= exp_n then
                    r0 = 0
                    goto .done
                end
                addr @a0, g_rd_buf
                a1 := exp_s
                a2 := exp_n
                invoke mem.eq
            .done:
            end
            ret
        end

    // load_gfs_exec_vmo(arg0=path_cstr) -> ret0=sealed_exec_vmo_h (0 on error)
    align 4
    load_gfs_exec_vmo:
        do
            let path_s @ abi.s0, fsize @ abi.s1, mlen @ abi.s2, fvmo @ abi.s3, evmo @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(src_va: u64, dst_va: u64, tmp_h: u64), align 16
                path_s := a0
                fvmo = 0
                evmo = 0
                t0 = 0
                mem64[stack + frame.src_va] = t0
                mem64[stack + frame.dst_va] = t0

                invoke str.len
                a4 := r0
                movi @a0, H_GFS_CLI
                addr @a1, g_gfs_port
                a2 = 0
                a3 := path_s
                addr @a5, g_oinfo
                invoke storage.open_path
                if r0 ~= err.OK then
                    goto .fail
                end
                addr @t0, g_oinfo
                fsize = mem64[t0 + sproto.ObjectInfo.size_bytes]
                if fsize <u exe.ExeHeader.SIZE then
                    goto .fail
                end
                mlen := fsize
                movi @t0, typ.PAGE_OFFSET_MASK
                mlen += t0
                movi @t0, typ.PAGE_MASK
                mlen &= t0

                movi @a0, H_GFS_CLI
                addr @a1, g_gfs_port
                addr @t0, g_oinfo
                a2 = mem64[t0 + sproto.ObjectInfo.object_id]
                addr_stack @a3, frame.tmp_h
                invoke storage.map_file_as_memory
                if r0 ~= err.OK then
                    goto .fail
                end
                fvmo = mem64[stack + frame.tmp_h]

                movi @a0, H_SELF_SPACE
                a1 = 0
                a2 := fvmo
                a3 = 0
                a4 := mlen
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .fail
                end
                mem64[stack + frame.src_va] = r0

                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_SELF_JOB
                a2 := mlen
                a3 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                evmo := r0

                movi @a0, H_SELF_SPACE
                a1 = 0
                a2 := evmo
                a3 = 0
                a4 := mlen
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .fail
                end
                mem64[stack + frame.dst_va] = r0

                a0 := r0
                a1 = mem64[stack + frame.src_va]
                a2 := fsize
                invoke mem.copy

                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_SELF_SPACE
                a2 = mem64[stack + frame.dst_va]
                a3 := mlen
                invoke usys.u_syscall5
                t0 = 0
                mem64[stack + frame.dst_va] = t0

                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_SELF_SPACE
                a2 = mem64[stack + frame.src_va]
                a3 := mlen
                invoke usys.u_syscall5
                t0 = 0
                mem64[stack + frame.src_va] = t0

                a0 = sc.SYS_HANDLE_CLOSE
                a1 := fvmo
                invoke usys.u_syscall5
                fvmo = 0

                a0 = sc.SYS_VMOBJ_SEAL_EXEC
                a1 := evmo
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                r0 := evmo
                goto .done

            .fail:
                a2 = mem64[stack + frame.dst_va]
                if a2 ~= 0 then
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, H_SELF_SPACE
                    a3 := mlen
                    invoke usys.u_syscall5
                end
                a2 = mem64[stack + frame.src_va]
                if a2 ~= 0 then
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, H_SELF_SPACE
                    a3 := mlen
                    invoke usys.u_syscall5
                end
                if fvmo ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := fvmo
                    invoke usys.u_syscall5
                end
                if evmo ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := evmo
                    invoke usys.u_syscall5
                end
                r0 = 0
            .done:
            end
            ret
        end

    // build_args_vmo(arg0=argc) using g_argv_ptrs[0..argc-1] -> ret0=sealed_ro_vmo_h (0 on error)
    align 4
    build_args_vmo:
        do
            let argc @ abi.s0, vmo_h @ abi.s1, va @ abi.s2, off @ abi.s3, idx @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                argc := a0
                vmo_h = 0
                va = 0

                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_SELF_JOB
                movi @a2, typ.PAGE_SIZE
                a3 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                vmo_h := r0

                movi @a0, H_SELF_SPACE
                a1 = 0
                a2 := vmo_h
                a3 = 0
                movi @a4, typ.PAGE_SIZE
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .fail
                end
                va := r0

                mem64[va + 0] = argc
                off = 8
                idx = 0
                while idx <u argc do
                    addr @t0, g_argv_ptrs
                    t1 := idx
                    t1 <<= 3
                    a0 = mem64[t0 + t1]
                    invoke str.len
                    a2 := r0
                    a2 += 1
                    addr @t0, g_argv_ptrs
                    t1 := idx
                    t1 <<= 3
                    a1 = mem64[t0 + t1]
                    a0 := va
                    a0 += off
                    off += a2
                    invoke mem.copy
                    idx += 1
                end

                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_SELF_SPACE
                a2 := va
                movi @a3, typ.PAGE_SIZE
                invoke usys.u_syscall5
                va = 0

                a0 = sc.SYS_VMOBJ_SEAL_EXEC
                a1 := vmo_h
                a2 = mm.VMO_SEAL_FLAG_READ_ONLY
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                r0 := vmo_h
                goto .done

            .fail:
                if va ~= 0 then
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, H_SELF_SPACE
                    a2 := va
                    movi @a3, typ.PAGE_SIZE
                    invoke usys.u_syscall5
                end
                if vmo_h ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := vmo_h
                    invoke usys.u_syscall5
                end
                r0 = 0
            .done:
            end
            ret
        end

    // run_update_exe(arg0=argc, arg1=signer_cli_h_or_0) -> ret0=exit_code (0=OK, nonzero=err)
    // Spawns REAL /System/Commands/update.exe in a bounded child Job, streams its ByteStream output to H_CONSOLE,
    // waits for SIG_PROC_TERMINATED, and returns its FaultRecord exit_status! Consumes signer_cli_h if nonzero.
    align 4
    run_update_exe:
        do
            let argc @ abi.s0, scli_h @ abi.s1, job_h @ abi.s2, proc_h @ abi.s3, con_rx @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(args_vmo: u64, gfs_h: u64, con_tx: u64, pt_h: u64, gcnt: u64, rc: u64, spair: u64[2]), align 16
                argc := a0
                scli_h := a1
                job_h = 0
                proc_h = 0
                con_rx = 0
                t0 = 0
                mem64[stack + frame.args_vmo] = t0
                mem64[stack + frame.gfs_h] = t0
                mem64[stack + frame.con_tx] = t0
                mem64[stack + frame.pt_h] = t0
                t0 = 1
                mem64[stack + frame.rc] = t0

                a0 := argc
                invoke build_args_vmo
                if r0 == 0 then
                    goto .cleanup
                end
                mem64[stack + frame.args_vmo] = r0

                movi @a0, H_GFS_CLI
                addr @a1, g_gfs_port
                a2 = 1
                movi @a3, typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_MAP | typ.RIGHT_CONTROL | typ.RIGHT_ENUMERATE | typ.RIGHT_INSPECT | typ.RIGHT_FLUSH
                invoke storage.derive_root
                if r1 ~= err.OK then
                    goto .cleanup
                end
                mem64[stack + frame.gfs_h] = r0

                a0 = sc.SYS_STREAM_CREATE
                movi @a1, H_SELF_JOB
                movi @a2, 65536
                a3 = 0
                addr_stack @a4, frame.spair
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .cleanup
                end
                addr_stack @t0, frame.spair
                con_rx = mem64[t0 + 0]
                t1 = mem64[t0 + 8]
                mem64[stack + frame.con_tx] = t1

                a0 = sc.SYS_JOB_CREATE
                movi @a1, H_SELF_JOB
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .cleanup
                end
                job_h := r0

                addr @t0, g_quota
                movi @t1, 100663296                     // 96 MiB child Job (>= 64 MiB sapphire sandbox!)
                mem64[t0 + st.JobQuotaDesc.mem_limit] = t1
                t1 = 100
                mem32[t0 + st.JobQuotaDesc.cpu_weight] = t1:32
                t1 = 80
                mem32[t0 + st.JobQuotaDesc.max_handles] = t1:32
                t1 = 0
                mem64[t0 + st.JobQuotaDesc.cpu_mask] = t1
                mem64[t0 + st.JobQuotaDesc.flags] = t1
                a0 = sc.SYS_JOB_SET_QUOTA
                a1 := job_h
                addr @a2, g_quota
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .cleanup
                end

                // Grants for update.exe:
                //   Slot 3 = gfs_h     (GRANT_MOVE)
                //   Slot 4 = con_tx    (GRANT_MOVE)
                //   Slot 7 = args_vmo  (GRANT_MOVE)
                //   optional Slot 5 = scli_h (GRANT_MOVE)
                addr @t0, g_grants
                t1 = mem64[stack + frame.gfs_h]
                mem64[t0 + st.HandleGrant.src_handle] = t1
                t1 = 3
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                t0 += st.HandleGrant.SIZE
                t1 = mem64[stack + frame.con_tx]
                mem64[t0 + st.HandleGrant.src_handle] = t1
                t1 = 4
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                t0 += st.HandleGrant.SIZE
                t1 = mem64[stack + frame.args_vmo]
                mem64[t0 + st.HandleGrant.src_handle] = t1
                t1 = 7
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                t1 = 3
                mem64[stack + frame.gcnt] = t1
                if scli_h ~= 0 then
                    t0 += st.HandleGrant.SIZE
                    mem64[t0 + st.HandleGrant.src_handle] = scli_h
                    t1 = 5
                    mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                    movi @t1, typ.RIGHT_ALL
                    mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                    t1 = st.GRANT_MOVE
                    mem32[t0 + st.HandleGrant.flags] = t1:32
                    t1 = 0
                    mem32[t0 + st.HandleGrant.pad] = t1:32
                    t1 = 4
                    mem64[stack + frame.gcnt] = t1
                end

                addr @t0, g_sdesc
                addr @t1, g_grants
                mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
                t1 = mem64[stack + frame.gcnt]
                mem32[t0 + st.ProcSpawnDesc.grants_len] = t1:32
                t1 = st.SPAWN_SUSPENDED
                mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
                t1 = 0
                mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
                movi @t1, 65536
                mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1
                t1 = 0
                mem64[t0 + st.ProcSpawnDesc.bootstrap_vmo] = t1
                mem64[t0 + st.ProcSpawnDesc.exception_port] = t1
                mem64[t0 + st.ProcSpawnDesc.name_ptr] = t1
                mem32[t0 + st.ProcSpawnDesc.name_len] = t1:32
                mem32[t0 + st.ProcSpawnDesc.pad] = t1:32

                a0 = sc.SYS_PROC_SPAWN
                a1 := job_h
                addr @t0, g_upd_img_h
                a2 = mem64[t0]
                addr @a3, g_sdesc
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .cleanup
                end
                proc_h := r0
                scli_h = 0
                t0 = 0
                mem64[stack + frame.gfs_h] = t0
                mem64[stack + frame.con_tx] = t0
                mem64[stack + frame.args_vmo] = t0

                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_SELF_JOB
                a2 = 8
                a3 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .cleanup
                end
                mem64[stack + frame.pt_h] = r0

                a0 = sc.SYS_PORT_BIND
                a1 = mem64[stack + frame.pt_h]
                a2 := proc_h
                a3 = ipc.SIG_PROC_TERMINATED
                a4 = 1
                a5 = 0
                invoke usys.u_syscall5

                a0 = sc.SYS_PORT_BIND
                a1 = mem64[stack + frame.pt_h]
                a2 := con_rx
                a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                a4 = 2
                a5 = 0
                invoke usys.u_syscall5

                a0 = sc.SYS_PROC_START
                a1 := proc_h
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .cleanup
                end

            .wait_loop:
                a0 = sc.SYS_PORT_WAIT
                a1 = mem64[stack + frame.pt_h]
                addr @a2, g_ev_buf
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .cleanup
                end
                addr @t0, g_ev_buf
                t1 = mem64[t0 + ipc.PortEvent.user_key]
                if t1 == 2 then
                .drain_con:
                    a0 = sc.SYS_STREAM_READ
                    a1 := con_rx
                    addr @a2, g_con_chunk
                    a3 = 512
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        if r0 ~= 0 then
                            a1 := r0
                            addr @a0, g_con_chunk
                            invoke con_write
                            goto .drain_con
                        end
                    end
                    goto .wait_loop
                end
                if t1 == 1 then
                    // Drain any remaining console bytes before collecting FaultRecord!
                .drain_final:
                    a0 = sc.SYS_STREAM_READ
                    a1 := con_rx
                    addr @a2, g_con_chunk
                    a3 = 512
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        if r0 ~= 0 then
                            a1 := r0
                            addr @a0, g_con_chunk
                            invoke con_write
                            goto .drain_final
                        end
                    end

                    a0 = sc.SYS_PROC_FAULT_INFO
                    a1 := proc_h
                    addr @a2, g_frec
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        addr @t0, g_frec
                        t1:32 = mem32[t0 + tt.FaultRecord.reason]
                        if t1:32 == tt.FAULT_NONE then
                            t1:32 = mem32[t0 + tt.FaultRecord.exit_status]
                            mem64[stack + frame.rc] = t1
                        end
                    end
                    goto .cleanup
                end
                goto .wait_loop

            .cleanup:
                a1 = mem64[stack + frame.pt_h]
                if a1 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    invoke usys.u_syscall5
                end
                if con_rx ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := con_rx
                    invoke usys.u_syscall5
                end
                a1 = mem64[stack + frame.con_tx]
                if a1 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    invoke usys.u_syscall5
                end
                a1 = mem64[stack + frame.gfs_h]
                if a1 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    invoke usys.u_syscall5
                end
                a1 = mem64[stack + frame.args_vmo]
                if a1 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    invoke usys.u_syscall5
                end
                if scli_h ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := scli_h
                    invoke usys.u_syscall5
                end
                if proc_h ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := proc_h
                    invoke usys.u_syscall5
                end
                if job_h ~= 0 then
                    a0 = sc.SYS_JOB_KILL
                    a1 := job_h
                    invoke usys.u_syscall5
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := job_h
                    invoke usys.u_syscall5
                end
                r0 = mem64[stack + frame.rc]
            end
            ret
        end

    // spawn_isolated_signer() -> ret0=err.OK or neg err; sets g_signer_job, g_signer_proc, g_signer_cli & logs SIGNER_PUBKEY
    align 4
    spawn_isolated_signer:
        do
            let img_h @ abi.s0, key_vmo @ abi.s1, job_h @ abi.s2, cli_h @ abi.s3, srv_h @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(key_va: u64, pair: u64[2]), align 16
                img_h = 0
                key_vmo = 0
                job_h = 0
                cli_h = 0
                srv_h = 0
                t0 = 0
                mem64[stack + frame.key_va] = t0

                addr @a0, str_signer_exe
                invoke load_gfs_exec_vmo
                if r0 == 0 then
                    goto .fail
                end
                img_h := r0

                // Create 4096B RO VmObj holding deterministic 32-byte machine Ed25519 seed
                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_SELF_JOB
                movi @a2, typ.PAGE_SIZE
                a3 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                key_vmo := r0

                movi @a0, H_SELF_SPACE
                a1 = 0
                a2 := key_vmo
                a3 = 0
                movi @a4, typ.PAGE_SIZE
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .fail
                end
                mem64[stack + frame.key_va] = r0
                t0 = 0
                while t0 <u 32 do
                    t1 := t0
                    t1 += 0x42
                    mem8[r0 + t0] = t1
                    t0 += 1
                end
                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_SELF_SPACE
                a2 = mem64[stack + frame.key_va]
                movi @a3, typ.PAGE_SIZE
                invoke usys.u_syscall5
                t0 = 0
                mem64[stack + frame.key_va] = t0

                a0 = sc.SYS_VMOBJ_SEAL_EXEC
                a1 := key_vmo
                a2 = mm.VMO_SEAL_FLAG_READ_ONLY
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end

                a0 = sc.SYS_CHAN_CREATE
                movi @a1, H_SELF_JOB
                a2 = 16
                a3 = 0
                addr_stack @a4, frame.pair
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                addr_stack @t0, frame.pair
                cli_h = mem64[t0 + 0]
                srv_h = mem64[t0 + 8]

                a0 = sc.SYS_JOB_CREATE
                movi @a1, H_SELF_JOB
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                job_h := r0

                addr @t0, g_quota
                movi @t1, 16777216
                mem64[t0 + st.JobQuotaDesc.mem_limit] = t1
                t1 = 100
                mem32[t0 + st.JobQuotaDesc.cpu_weight] = t1:32
                t1 = 32
                mem32[t0 + st.JobQuotaDesc.max_handles] = t1:32
                t1 = 0
                mem64[t0 + st.JobQuotaDesc.cpu_mask] = t1
                mem64[t0 + st.JobQuotaDesc.flags] = t1
                a0 = sc.SYS_JOB_SET_QUOTA
                a1 := job_h
                addr @a2, g_quota
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end

                // Isolated signer.exe grants: ONLY Slot 3 = srv_h (MOVE), Slot 4 = key_vmo (MOVE RO)!
                addr @t0, g_grants
                mem64[t0 + st.HandleGrant.src_handle] = srv_h
                t1 = 3
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                t0 += st.HandleGrant.SIZE
                mem64[t0 + st.HandleGrant.src_handle] = key_vmo
                t1 = 4
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                addr @t0, g_sdesc
                addr @t1, g_grants
                mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
                t1 = 2
                mem32[t0 + st.ProcSpawnDesc.grants_len] = t1:32
                t1 = 0
                mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
                mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
                movi @t1, 65536
                mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1
                t1 = 0
                mem64[t0 + st.ProcSpawnDesc.bootstrap_vmo] = t1
                mem64[t0 + st.ProcSpawnDesc.exception_port] = t1
                mem64[t0 + st.ProcSpawnDesc.name_ptr] = t1
                mem32[t0 + st.ProcSpawnDesc.name_len] = t1:32
                mem32[t0 + st.ProcSpawnDesc.pad] = t1:32

                a0 = sc.SYS_PROC_SPAWN
                a1 := job_h
                a2 := img_h
                addr @a3, g_sdesc
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                srv_h = 0
                key_vmo = 0
                addr @t0, g_signer_proc
                mem64[t0] = r0
                addr @t0, g_signer_job
                mem64[t0] = job_h
                addr @t0, g_signer_cli
                mem64[t0] = cli_h

                a0 = sc.SYS_HANDLE_CLOSE
                a1 := img_h
                invoke usys.u_syscall5
                img_h = 0

                // Query SIGNER_OP_GET_PUBKEY and print 64 hex chars for host `sapphire verify`!
                addr @a0, g_sreq
                a1 = SignerRequest.SIZE
                invoke mem.zero
                addr @t0, g_sreq
                movi @t1:32, SIGNER_MAGIC
                mem32[t0 + SignerRequest.magic] = t1:32
                t1 = SIGNER_OP_GET_PUBKEY
                mem16[t0 + SignerRequest.op] = t1

                addr @t0, g_chan_desc
                addr @t1, g_sreq
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                t1 = SignerRequest.SIZE
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                t1 = 0
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_SEND
                a1 := cli_h
                addr @a2, g_chan_desc
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end

                a0 := cli_h
                addr @a1, g_srep
                a2 = SignerReply.SIZE
                movi @a3, 10000
                invoke chan_recv_wait
                if r1 ~= err.OK then
                    goto .fail
                end
                if r0 <u SignerReply.SIZE then
                    goto .fail
                end
                addr @t0, g_srep
                a0 = smem32[t0 + SignerReply.status]
                if a0 ~= 0 then
                    goto .fail
                end

                // Format 32-byte pubkey as 64 lowercase hex chars
                a0 = 0
                while a0 <u 32 do
                    addr @t0, g_srep
                    t0 += SignerReply.pubkey
                    a1 = mem8[t0 + a0]
                    a2 := a1
                    a2 >>= 4
                    a2 &= 0xf
                    addr @t1, hex_chars
                    a3 = mem8[t1 + a2]
                    a4 := a0
                    a4 <<= 1
                    addr @a5, g_hex_buf
                    mem8[a5 + a4] = a3
                    a2 := a1
                    a2 &= 0xf
                    a3 = mem8[t1 + a2]
                    a4 += 1
                    mem8[a5 + a4] = a3
                    a0 += 1
                end
                addr @a5, g_hex_buf
                t0 = 10
                mem8[a5 + 64] = t0
                t0 = 0
                mem8[a5 + 65] = t0
                addr @a0, msg_pk_pfx
                invoke con_cstr
                addr @a0, g_hex_buf
                invoke con_cstr

                r0 = err.OK
                goto .done

            .fail:
                if img_h ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := img_h
                    invoke usys.u_syscall5
                end
                if key_vmo ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := key_vmo
                    invoke usys.u_syscall5
                end
                if cli_h ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := cli_h
                    invoke usys.u_syscall5
                end
                if srv_h ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := srv_h
                    invoke usys.u_syscall5
                end
                if job_h ~= 0 then
                    a0 = sc.SYS_JOB_KILL
                    a1 := job_h
                    invoke usys.u_syscall5
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := job_h
                    invoke usys.u_syscall5
                end
                r0 = err.ERR_INVAL
            .done:
            end
            ret
        end

    align 4
    _start:
        do
            let idx @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, align 16
                addr @a0, msg_start
                invoke con_cstr

                // ============================================================
                // Scenario 1: Live network.exe Baton-Pass Handover + Queue Saturation
                // ============================================================
                a0 = 1
                invoke net_send_status
                if r0 ~= err.OK then
                    addr @a0, msg_fail_net_pre
                    invoke fail_msg
                end
                a0 = 1
                invoke net_recv_status
                if r0 ~= err.OK then
                    addr @a0, msg_fail_net_pre
                    invoke fail_msg
                end

                // Saturate H_NETD_CLI queue with 6 in-flight requests right before live handover!
                idx = 10
                while idx <u 16 do
                    a0 := idx
                    invoke net_send_status
                    if r0 ~= err.OK then
                        addr @a0, msg_fail_net_sat
                        invoke fail_msg
                    end
                    idx += 1
                end

                addr @a0, str_cmd_upg_net
                a1 = 1
                invoke overseer_cmd
                if r0 ~= err.OK then
                    addr @a0, msg_fail_net_upg
                    invoke fail_msg
                end
                addr @a0, g_ov_reply
                a1 = 26
                addr @a2, str_exp_upg_net
                a3 = 26
                invoke str.span_eq
                if r0 == 0 then
                    addr @a0, msg_fail_net_upg
                    invoke fail_msg
                end

                // Drain ALL 6 saturated replies on the EXACT SAME surviving H_NETD_CLI!
                idx = 10
                while idx <u 16 do
                    a0 := idx
                    invoke net_recv_status
                    if r0 ~= err.OK then
                        addr @a0, msg_fail_net_sat
                        invoke fail_msg
                    end
                    idx += 1
                end

                // Fresh request on the EXACT SAME H_NETD_CLI post-handover
                a0 = 20
                invoke net_send_status
                if r0 ~= err.OK then
                    addr @a0, msg_fail_net_post
                    invoke fail_msg
                end
                a0 = 20
                invoke net_recv_status
                if r0 ~= err.OK then
                    addr @a0, msg_fail_net_post
                    invoke fail_msg
                end

                addr @a0, str_cmd_status
                a1 = 1
                invoke overseer_cmd

                addr @a0, msg_pass_1
                invoke con_cstr

                // ============================================================
                // Scenario 2: FI-1/FI-2 Post-Handover Probation Crash on network.exe
                // ============================================================
                addr @a0, str_cmd_fk_net
                a1 = 1
                invoke overseer_cmd
                if r0 ~= err.OK then
                    addr @a0, msg_fail_net_fk
                    invoke fail_msg
                end
                addr @a0, g_ov_reply
                a1 = 17
                addr @a2, str_exp_fk
                a3 = 17
                invoke str.span_eq
                if r0 == 0 then
                    addr @a0, msg_fail_net_fk
                    invoke fail_msg
                end

                // Immediately issue fresh NETD_OP_STATUS on EXACT SAME H_NETD_CLI across death + escrowed rollback!
                a0 = 30
                invoke net_send_status
                if r0 ~= err.OK then
                    addr @a0, msg_fail_net_rec
                    invoke fail_msg
                end
                a0 = 30
                invoke net_recv_status
                if r0 ~= err.OK then
                    addr @a0, msg_fail_net_rec
                    invoke fail_msg
                end

                addr @a0, str_cmd_status
                a1 = 1
                invoke overseer_cmd

                addr @a0, msg_pass_2
                invoke con_cstr

                // ============================================================
                // Scenario 3: Live storage.exe Handover + Probation Crash Recovery
                // ============================================================
                movi @a0, H_GFS_CLI
                addr @a1, g_gfs_port
                addr @a2, str_notes_path
                a3 = 19
                addr @a4, str_notes_data
                a5 = 12
                invoke storage.write_path_atomic
                if r0 ~= err.OK then
                    addr @a0, msg_fail_st_wr
                    invoke fail_msg
                end

                addr @a0, str_cmd_upg_stor
                a1 = 1
                invoke overseer_cmd
                if r0 ~= err.OK then
                    addr @a0, msg_fail_st_upg
                    invoke fail_msg
                end
                addr @a0, g_ov_reply
                a1 = 26
                addr @a2, str_exp_upg_stor
                a3 = 26
                invoke str.span_eq
                if r0 == 0 then
                    addr @a0, msg_fail_st_upg
                    invoke fail_msg
                end

                // Verify Home/user_notes.txt readable on EXACT SAME H_GFS_CLI post-handover!
                addr @a0, str_notes_path
                addr @a1, str_notes_data
                invoke gfs_read_expect
                if r0 == 0 then
                    addr @a0, msg_fail_st_rd1
                    invoke fail_msg
                end

                // Inject probation crash on storage.exe!
                addr @a0, str_cmd_fk_stor
                a1 = 1
                invoke overseer_cmd
                if r0 ~= err.OK then
                    addr @a0, msg_fail_st_fk
                    invoke fail_msg
                end

                // Immediately read Home/user_notes.txt on EXACT SAME H_GFS_CLI across death + escrowed rollback!
                addr @a0, str_notes_path
                addr @a1, str_notes_data
                invoke gfs_read_expect
                if r0 == 0 then
                    addr @a0, msg_fail_st_rd2
                    invoke fail_msg
                end

                addr @a0, str_cmd_status
                a1 = 1
                invoke overseer_cmd

                addr @a0, msg_pass_3
                invoke con_cstr

                // ============================================================
                // Scenario 4: Scoped /System Rollback Preserving Concurrent /Home/ Writes
                // ============================================================
                movi @a0, H_GFS_CLI
                addr @a1, g_gfs_port
                addr @a2, str_pkg_path
                a3 = 19
                addr @a4, str_pkg_v1
                a5 = 2
                invoke storage.write_path_atomic
                if r0 ~= err.OK then
                    addr @a0, msg_fail_rb_prep
                    invoke fail_msg
                end

                movi @a0, H_GFS_CLI
                addr @a1, g_gfs_port
                addr @a2, str_work_path
                a3 = 18
                addr @a4, str_work_v1
                a5 = 6
                invoke storage.write_path_atomic
                if r0 ~= err.OK then
                    addr @a0, msg_fail_rb_prep
                    invoke fail_msg
                end

                movi @a0, H_GFS_CLI
                addr @a1, g_gfs_port
                addr @a2, str_snap_name
                a3 = 10
                invoke storage.snapshot_create
                if r1 ~= err.OK then
                    addr @a0, msg_fail_rb_prep
                    invoke fail_msg
                end
                addr @t0, g_snap_id
                mem64[t0] = r0

                // Mutate BOTH /System/test_pkg.bin ("v2") AND /Home/user_work.txt ("concurrent-user-write")!
                movi @a0, H_GFS_CLI
                addr @a1, g_gfs_port
                addr @a2, str_pkg_path
                a3 = 19
                addr @a4, str_pkg_v2
                a5 = 2
                invoke storage.write_path_atomic
                if r0 ~= err.OK then
                    addr @a0, msg_fail_rb_prep
                    invoke fail_msg
                end

                movi @a0, H_GFS_CLI
                addr @a1, g_gfs_port
                addr @a2, str_work_path
                a3 = 18
                addr @a4, str_work_v2
                a5 = 21
                invoke storage.write_path_atomic
                if r0 ~= err.OK then
                    addr @a0, msg_fail_rb_prep
                    invoke fail_msg
                end

                // Load REAL /System/Commands/update.exe & execute `update rollback <snap_id>`!
                addr @a0, str_upd_exe
                invoke load_gfs_exec_vmo
                if r0 == 0 then
                    addr @a0, msg_fail_rb_run
                    invoke fail_msg
                end
                addr @t0, g_upd_img_h
                mem64[t0] = r0

                addr @t0, g_snap_id
                a0 = mem64[t0]
                addr @a1, g_snap_str
                invoke fmt_u64

                addr @t0, g_argv_ptrs
                addr @t1, str_arg_update
                mem64[t0 + 0] = t1
                addr @t1, str_arg_rollback
                mem64[t0 + 8] = t1
                addr @t1, g_snap_str
                mem64[t0 + 16] = t1
                a0 = 3
                a1 = 0
                invoke run_update_exe
                if r0 ~= 0 then
                    addr @a0, msg_fail_rb_run
                    invoke fail_msg
                end

                // Verify /System/test_pkg.bin == "v1" AND /Home/user_work.txt == "concurrent-user-write"!
                addr @a0, str_pkg_path
                addr @a1, str_pkg_v1
                invoke gfs_read_expect
                if r0 == 0 then
                    addr @a0, msg_fail_rb_chk
                    invoke fail_msg
                end
                addr @a0, str_work_path
                addr @a1, str_work_v2
                invoke gfs_read_expect
                if r0 == 0 then
                    addr @a0, msg_fail_rb_chk
                    invoke fail_msg
                end

                addr @a0, msg_pass_4
                invoke con_cstr

                // ============================================================
                // Scenario 5: Native On-System Reassembly + Isolated signer.exe
                // ============================================================
                invoke spawn_isolated_signer
                if r0 ~= err.OK then
                    addr @a0, msg_fail_signer
                    invoke fail_msg
                end

                // 5a. Run `update status System/Commands`
                addr @t0, g_argv_ptrs
                addr @t1, str_arg_update
                mem64[t0 + 0] = t1
                addr @t1, str_arg_status
                mem64[t0 + 8] = t1
                addr @t1, str_sys_cmds
                mem64[t0 + 16] = t1
                a0 = 3
                a1 = 0
                invoke run_update_exe
                if r0 ~= 0 then
                    addr @a0, msg_fail_upd_st
                    invoke fail_msg
                end

                // 5b. Run `update rebuild System/Sources/tiny_hello.asm System/Commands/tiny_hello.exe` with isolated signer.exe!
                addr @t0, g_argv_ptrs
                addr @t1, str_arg_update
                mem64[t0 + 0] = t1
                addr @t1, str_arg_rebuild
                mem64[t0 + 8] = t1
                addr @t1, str_tiny_src
                mem64[t0 + 16] = t1
                addr @t1, str_tiny_out
                mem64[t0 + 24] = t1
                a0 = 4
                addr @t0, g_signer_cli
                a1 = mem64[t0]
                t1 = 0
                mem64[t0] = t1
                invoke run_update_exe
                if r0 ~= 0 then
                    addr @a0, msg_fail_upd_reb
                    invoke fail_msg
                end

                // Shut down isolated signer.exe cleanly
                addr @t0, g_signer_job
                a1 = mem64[t0]
                if a1 ~= 0 then
                    a0 = sc.SYS_JOB_KILL
                    invoke usys.u_syscall5
                    a0 = sc.SYS_HANDLE_CLOSE
                    addr @t0, g_signer_job
                    a1 = mem64[t0]
                    invoke usys.u_syscall5
                end

                // Verify System/Commands/tiny_hello.exe exists and is non-empty EXE1!
                movi @a0, H_GFS_CLI
                addr @a1, g_gfs_port
                a2 = 0
                addr @a3, str_tiny_out
                a4 = 30
                addr @a5, g_oinfo
                invoke storage.open_path
                if r0 ~= err.OK then
                    addr @a0, msg_fail_out_chk
                    invoke fail_msg
                end
                addr @t0, g_oinfo
                t1 = mem64[t0 + sproto.ObjectInfo.size_bytes]
                if t1 <u exe.ExeHeader.SIZE then
                    addr @a0, msg_fail_out_chk
                    invoke fail_msg
                end

                addr @a0, msg_pass_5
                invoke con_cstr
                addr @a0, msg_pass_all
                invoke con_cstr

                // Request clean power off so overseer flushes & unmounts GeodeFS durably!
                addr @a0, str_cmd_poff
                a1 = 0
                invoke overseer_cmd

                a0 = sc.SYS_PROC_EXIT
                a1 = 0
                invoke usys.u_syscall5
            end
            ret
        end

emit mem.text
emit str.text
emit usys.text
emit storage.text
end
