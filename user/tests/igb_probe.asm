// user/tests/igb_probe.asm — Wave H2-B PID-1 Bare-Metal Intel igb (82576) & RHO1 Live-Swap E2E Probe
// Loaded as `overseer.exe` in isolated test initrd alongside `igb.exe`.
// Proves live in QEMU 11.1.4 (-device igb,mac=52:54:00:12:34:56) on BOTH x86_64 and aarch64:
//   1. Raw PCIe 8086:10C9 (Intel 82576) discovery & exclusive claim by igb.exe
//   2. igb.exe v1 INFO: exact MAC 52:54:00:12:34:56 & link_up == 1
//   3. Real Ethernet ARP Request TX & real ARP Reply RX from QEMU SLIRP gateway (10.0.2.2)
//      over 16-byte Advanced TX/RX Descriptors (plus pre-commit RESUME_LOCAL rollback)
//   4. Live RHO1 baton-pass hot-swap igb.exe v1 -> v2 (PREPARE -> CHECKPOINT_OK -> standby spawn
//      -> ACTIVATE -> READY -> PING/PONG -> RETIRE) + post-swap INFO (epoch==1) & ARP TX/RX
//      proving clean hardware handover with zero ERR_PEER_CLOSED!

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/sys_types.asm" as st
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/mem.asm" as mem
import "std/str.asm" as str
import "std/hash/crc32c.asm" as crc
import "user/lib/grd1.asm" as grd1
import "user/lib/system_calls.asm" as usys
import "user/lib/handover.asm" as handover
import "user/lib/driver.asm" as drv

if_arch x86
    bits 64
end

export _start

H_SELF_PROC         = (1 << 16) | 0
H_SELF_SPACE        = (1 << 16) | 1
H_ROOT_JOB          = (1 << 16) | 2
H_CONSOLE           = (1 << 16) | 4
H_INITRD            = (1 << 16) | 5

PCI_VDEV_IGB_82576  = 0x10C98086
ARP_POLL_STEP_NS    = 5000000                   // 5 ms tickless sleep between RX polls
ARP_MAX_POLLS       = 400                       // up to 2 s for SLIRP ARP reply
NET_BUF_CAP         = 2048

region rodata, alloc, align=8
    str_igb_exe:    byte "igb.exe", 0

    msg_boot:       byte "[IGB-E2E] PID-1 Intel igb/igc bare-metal E2E probe starting\n", 0
    msg_pass_1:     byte "[IGB-E2E] PASS 1/4 pci_8086_10c9_discovered\n", 0
    msg_pass_2:     byte "[IGB-E2E] PASS 2/4 igb_v1_mac_and_link_up\n", 0
    msg_pass_3:     byte "[IGB-E2E] PASS 3/4 igb_v1_arp_tx_rx_gateway_10_0_2_2\n", 0
    msg_pass_4:     byte "[IGB-E2E] PASS 4/4 igb_rho1_hotswap_v1_to_v2_arp_tx_rx\n", 0
    msg_pass_all:   byte "[IGB-E2E] ALL 4 INTEL IGB E2E SCENARIOS PASSED!\n", 0
    msg_poff:       byte "[IGB-E2E] powering off cleanly\n", 0
    msg_fail_pfx:   byte "[IGB-E2E] FAIL step=", 0
    msg_nl:         byte "\n", 0

    emit crc.rodata
end

region bss, write, nobits, align=16
    g_port_h:       reserve u64
    g_sleep_port:   reserve u64
    g_initrd_va:    reserve u64
    g_initrd_len:   reserve u64

    g_pci_igb:      reserve u64
    g_img_igb:      reserve u64

    g_net_cli:      reserve u64
    g_net_srv:      reserve u64
    g_net_ho1:      reserve u64
    g_net_ho2:      reserve u64
    g_net_proc1:    reserve u64
    g_net_proc2:    reserve u64

    g_net_mac:      reserve u8[8]
    g_tx_buf:       reserve u8[NET_BUF_CAP]
    g_rx_buf:       reserve u8[NET_BUF_CAP]
    g_rx_h:         reserve u64[8]
    g_ev:           reserve u8[ipc.PortEvent.SIZE]
    g_dinfo:        reserve u8[devt.DevInfo.SIZE]
    g_num_buf:      reserve u8[32]
end

region text, exec, align=16

    // log_cstr(arg0=cstr_ptr)
    align 4
    log_cstr:
        do
            let s_p @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0
            frame save abi.lr, abi.s0, align 16
                s_p := a0
                invoke str.len
                a3 := r0
                a0 = sc.SYS_STREAM_WRITE
                movi @a1, H_CONSOLE
                a2 := s_p
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // sleep_ns(arg0=delta_ns) — tickless sleep on unbound g_sleep_port
    align 4
    sleep_ns:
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

    // fail_step(arg0=step_num) -> logs failure and powers off
    align 4
    fail_step:
        do
            let st_n @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0

            frame save abi.lr, abi.s0, align 16
                st_n := a0
                addr @a0, msg_fail_pfx
                invoke log_cstr

                addr @t0, g_num_buf
                a0 = 0
                while st_n >=u 100 do
                    st_n -= 100
                    a0 += 1
                end
                a0 += 48
                mem8[t0 + 0] = a0
                a0 = 0
                while st_n >=u 10 do
                    st_n -= 10
                    a0 += 1
                end
                a0 += 48
                mem8[t0 + 1] = a0
                st_n += 48
                mem8[t0 + 2] = st_n
                a0 = 0
                mem8[t0 + 3] = a0

                addr @a0, g_num_buf
                invoke log_cstr
                addr @a0, msg_nl
                invoke log_cstr

                a0 = sc.SYS_POWER_CONTROL
                a1 = sc.POWER_OP_SHUTDOWN
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // ensure_initrd() -> (ret0=va, ret1=len)
    align 4
    ensure_initrd:
        do
            let iva @ abi.s0, ilen @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            addr @t0, g_initrd_va
            r0 = mem64[t0]
            if r0 ~= 0 then
                addr @t0, g_initrd_len
                r1 = mem64[t0]
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, locals(total_b: u64), align 16
                iva = 0
                ilen = 0
                movi @a0, H_SELF_SPACE
                a1 = 0
                movi @a2, H_INITRD
                a3 = 0
                movi @a4, typ.PAGE_SIZE
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .done
                end
                iva := r0

                a0 := iva
                movi @a1, typ.PAGE_SIZE
                a2 = 0
                addr_stack @a3, frame.total_b
                invoke grd1.probe
                if r0 == 0 then
                    iva = 0
                    goto .done
                end
                ilen = mem64[stack + frame.total_b]

                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_SELF_SPACE
                a2 := iva
                movi @a3, typ.PAGE_SIZE
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5

                movi @a0, H_SELF_SPACE
                a1 = 0
                movi @a2, H_INITRD
                a3 = 0
                a4 := ilen
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    iva = 0
                    ilen = 0
                    goto .done
                end
                iva := r0
                addr @t0, g_initrd_va
                mem64[t0] = iva
                addr @t0, g_initrd_len
                mem64[t0] = ilen
            .done:
                r0 := iva
                r1 := ilen
            end
            ret
        end

    // load_initrd_exe(arg0=name_cstr) -> ret0=sealed_vmo_h (0 on fail)
    align 4
    load_initrd_exe:
        do
            let nm @ abi.s0, iva @ abi.s1, ilen @ abi.s2, dsz @ abi.s3, vmo_h @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(psz: u64, dst_va: u64, ent_p: u64, ent_l: u64), align 16
                nm := a0
                vmo_h = 0

                invoke ensure_initrd
                if r0 == 0 then
                    goto .done
                end
                iva := r0
                ilen := r1

                a0 := nm
                invoke str.len
                a3 := r0
                a0 := iva
                a1 := ilen
                a2 := nm
                addr_stack @a4, frame.ent_p
                addr_stack @a5, frame.ent_l
                invoke grd1.find
                if r0 == 0 then
                    goto .done
                end
                dsz = mem64[stack + frame.ent_l]

                a2 := dsz
                movi @t0, typ.PAGE_OFFSET_MASK
                a2 += t0
                movi @t0, typ.PAGE_MASK
                a2 &= t0
                mem64[stack + frame.psz] = a2

                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_ROOT_JOB
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                vmo_h := r0

                movi @a0, H_SELF_SPACE
                a1 = 0
                a2 := vmo_h
                a3 = 0
                a4 = mem64[stack + frame.psz]
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    vmo_h = 0
                    goto .done
                end
                mem64[stack + frame.dst_va] = r0

                a0 := r0
                a1 = mem64[stack + frame.ent_p]
                a2 := dsz
                invoke mem.copy

                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_SELF_SPACE
                a2 = mem64[stack + frame.dst_va]
                a3 = mem64[stack + frame.psz]
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5

                a0 = sc.SYS_VMOBJ_SEAL_EXEC
                a1 := vmo_h
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    vmo_h = 0
                end
            .done:
                r0 := vmo_h
            end
            ret
        end

    // make_chan_pair(arg0=out_end0_p, arg1=out_end1_p) -> ret0=err
    align 4
    make_chan_pair:
        do
            let p0 @ abi.s0, p1 @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, locals(ends: u64[2]), align 16
                p0 := a0
                p1 := a1
                a0 = sc.SYS_CHAN_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 32
                a3 = 0
                addr_stack @a4, frame.ends
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr_stack @t0, frame.ends
                    a0 = mem64[t0 + 0]
                    mem64[p0] = a0
                    a0 = mem64[t0 + 8]
                    mem64[p1] = a0
                end
                r0 := r1
            end
            ret
        end

    // recv_wait(arg0=chan_h, arg1=buf_p, arg2=buf_cap, arg3=h_p, arg4=h_cap) -> (ret0=bytes|(hcnt<<32), ret1=err)
    align 4
    recv_wait:
        do
            let ch_s @ abi.s0, bp_s @ abi.s1, bc_s @ abi.s2, hp_s @ abi.s3, hc_s @ abi.s4, dl_s @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                ch_s := a0
                bp_s := a1
                bc_s := a2
                hp_s := a3
                hc_s := a4

                invoke drv.chan_recv_msg
                t0 = err.ERR_AGAIN
                if r1 ~= t0 then
                    goto .done
                end

                a0 = sc.SYS_CLOCK_MONOTONIC
                a1 = 0
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                movi @t0, 5000000000
                dl_s := r0
                dl_s += t0

                addr @t0, g_port_h
                a0 = mem64[t0]
                a1 := ch_s
                a2 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                a3 = 99
                a4 = 0
                invoke drv.port_bind_sig

            .wait_loop:
                a0 := ch_s
                a1 := bp_s
                a2 := bc_s
                a3 := hp_s
                a4 := hc_s
                invoke drv.chan_recv_msg
                t0 = err.ERR_AGAIN
                if r1 ~= t0 then
                    goto .unbind_done
                end

                a0 = sc.SYS_PORT_WAIT
                addr @t0, g_port_h
                a1 = mem64[t0]
                addr @a2, g_ev
                a3 = 1
                a4 := dl_s
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .unbind_done
                end
                goto .wait_loop

            .unbind_done:
                bp_s := r0
                bc_s := r1
                addr @t0, g_port_h
                a0 = mem64[t0]
                a1 := ch_s
                a2 = 0
                a3 = 99
                a4 = ipc.PORT_BIND_UNBIND
                invoke drv.port_bind_sig
                r0 := bp_s
                r1 := bc_s
            .done:
            end
            ret
        end

    // spawn_driver(arg0=img_vmo, arg1=pci_h, arg2=srv_chan_h, arg3=ho_drv_h, arg4=entry_arg) -> (ret0=proc_h, ret1=err)
    align 4
    spawn_driver:
        do
            let img_s @ abi.s0, pci_s @ abi.s1, srv_s @ abi.s2, ho_s @ abi.s3, earg_s @ abi.s4, job_s @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(desc: u8[st.ProcSpawnDesc.SIZE], gr: u8[3 * st.HandleGrant.SIZE], proc_h: u64), align 16
                img_s := a0
                pci_s := a1
                srv_s := a2
                ho_s := a3
                earg_s := a4

                a0 = sc.SYS_JOB_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                job_s := r0

                addr_stack @a0, frame.desc
                a1 = st.ProcSpawnDesc.SIZE
                invoke mem.zero
                addr_stack @a0, frame.gr
                a1 = 3 * st.HandleGrant.SIZE
                invoke mem.zero

                // Grant[0]: Slot 3 = H_DRV_PCI (DUP)
                addr_stack @t0, frame.gr
                mem64[t0 + st.HandleGrant.src_handle] = pci_s
                t1 = 3
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.flags] = t1:32

                // Grant[1]: Slot 4 = H_DRV_CLIENT (DUP — supervisor retains escrow)
                t0 += st.HandleGrant.SIZE
                mem64[t0 + st.HandleGrant.src_handle] = srv_s
                t1 = 4
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.flags] = t1:32

                // Grant[2]: Slot 5 = H_DRV_HANDOVER (GRANT_MOVE)
                t0 += st.HandleGrant.SIZE
                mem64[t0 + st.HandleGrant.src_handle] = ho_s
                t1 = 5
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32

                addr_stack @t0, frame.desc
                addr_stack @t1, frame.gr
                mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
                t1 = 3
                mem32[t0 + st.ProcSpawnDesc.grants_len] = t1:32
                t1 = st.SPAWN_SUSPENDED
                mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
                mem64[t0 + st.ProcSpawnDesc.entry_arg] = earg_s
                movi @t1, 65536
                mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1

                a0 = sc.SYS_PROC_SPAWN
                a1 := job_s
                a2 := img_s
                a3 := t0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                mem64[stack + frame.proc_h] = r0

                a1 := r0
                a0 = sc.SYS_PROC_START
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end

                a0 = sc.SYS_HANDLE_CLOSE
                a1 := job_s
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5

                r0 = mem64[stack + frame.proc_h]
                r1 = err.OK
            .done:
            end
            ret
        end

    // send_ho_cmd(arg0=ho_chan, arg1=op, arg2=epoch, arg3=aux, arg4=opt_h, arg5=move_flag) -> ret0=err
    align 4
    send_ho_cmd:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, locals(msg: u8[handover.HandoverControlMsg.SIZE], gr: u8[st.HandleGrant.SIZE]), align 16
                addr_stack @t0, frame.msg
                movi @t1, handover.HANDOVER_MAGIC
                mem32[t0 + handover.HandoverControlMsg.magic] = t1:32
                t1 = handover.HANDOVER_VER_MAJOR
                mem16[t0 + handover.HandoverControlMsg.ver_major] = t1
                t1 = handover.HANDOVER_VER_MINOR
                mem16[t0 + handover.HandoverControlMsg.ver_minor] = t1
                mem32[t0 + handover.HandoverControlMsg.op] = a1:32
                t1 = 0
                mem32[t0 + handover.HandoverControlMsg.flags] = t1:32
                mem64[t0 + handover.HandoverControlMsg.epoch] = a2
                mem64[t0 + handover.HandoverControlMsg.aux] = a3

                if a4 ~= 0 then
                    addr_stack @t1, frame.gr
                    mem64[t1 + st.HandleGrant.src_handle] = a4
                    a1 = 0
                    mem32[t1 + st.HandleGrant.dst_slot] = a1:32
                    movi @a1, typ.RIGHT_ALL
                    mem32[t1 + st.HandleGrant.rights_mask] = a1:32
                    mem32[t1 + st.HandleGrant.flags] = a5:32
                    a1 = 0
                    mem32[t1 + st.HandleGrant.pad] = a1:32

                    a1 := t0
                    a2 = handover.HandoverControlMsg.SIZE
                    a3 := t1
                    a4 = 1
                else
                    a1 := t0
                    a2 = handover.HandoverControlMsg.SIZE
                    a3 = 0
                    a4 = 0
                end
                invoke drv.chan_send_msg
            end
            ret
        end

    // wait_ho_reply(arg0=ho_chan, arg1=exp_op, arg2=out_h0_p, arg3=out_aux_p) -> ret0=err
    align 4
    wait_ho_reply:
        do
            let exp_s @ abi.s0, oh_s @ abi.s1, oaux_s @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                exp_s := a1
                oh_s := a2
                oaux_s := a3

                addr @a1, g_rx_buf
                a2 = handover.HandoverControlMsg.SIZE
                addr @a3, g_rx_h
                a4 = 8
                invoke recv_wait
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end

                t0 := r0
                t0 >>= 32
                if oh_s ~= 0 then
                    if t0 >=u 1 then
                        addr @t1, g_rx_h
                        t1 = mem64[t1]
                        mem64[oh_s] = t1
                    else
                        t1 = 0
                        mem64[oh_s] = t1
                    end
                end

                addr @t0, g_rx_buf
                t1:32 = mem32[t0 + handover.HandoverControlMsg.magic]
                movi @a0, handover.HANDOVER_MAGIC
                if t1:32 ~= a0:32 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                t1:32 = mem32[t0 + handover.HandoverControlMsg.op]
                if t1:32 ~= exp_s:32 then
                    r0 = err.ERR_IO
                    goto .done
                end
                if oaux_s ~= 0 then
                    t1 = mem64[t0 + handover.HandoverControlMsg.aux]
                    mem64[oaux_s] = t1
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    // verify_expected_mac(arg0=mac_ptr) -> ret0=1 if exact 52:54:00:12:34:56 else 0
    align 4
    verify_expected_mac:
        do
            let a0 @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0
            t0 = mem8[a0 + 0]
            if t0 ~= 0x52 then
                r0 = 0
                ret
            end
            t0 = mem8[a0 + 1]
            if t0 ~= 0x54 then
                r0 = 0
                ret
            end
            t0 = mem8[a0 + 2]
            if t0 ~= 0x00 then
                r0 = 0
                ret
            end
            t0 = mem8[a0 + 3]
            if t0 ~= 0x12 then
                r0 = 0
                ret
            end
            t0 = mem8[a0 + 4]
            if t0 ~= 0x34 then
                r0 = 0
                ret
            end
            t0 = mem8[a0 + 5]
            if t0 ~= 0x56 then
                r0 = 0
                ret
            end
            r0 = 1
            ret
        end

    // query_net_info(arg0=seq, arg1=exp_epoch) -> ret0=err
    // Queries DRV_NET_OP_INFO, verifies link_up == 1, exact MAC 52:54:00:12:34:56, and epoch == exp_epoch.
    align 4
    query_net_info:
        do
            let seq_s @ abi.s0, ep_s @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, align 16
                seq_s := a0
                ep_s := a1

                addr @t0, g_tx_buf
                movi @t1, drv.DRV_NET_MAGIC
                mem32[t0 + drv.DrvNetReq.magic] = t1:32
                t1 = drv.DRV_NET_OP_INFO
                mem16[t0 + drv.DrvNetReq.op] = t1
                t1 = 0
                mem16[t0 + drv.DrvNetReq.frame_len] = t1
                mem64[t0 + drv.DrvNetReq.seq] = seq_s

                addr @t1, g_net_cli
                a0 = mem64[t1]
                a1 := t0
                a2 = drv.DrvNetReq.SIZE
                a3 = 0
                a4 = 0
                invoke drv.chan_send_msg
                if r0 ~= err.OK then
                    goto .done
                end

                addr @t0, g_net_cli
                a0 = mem64[t0]
                addr @a1, g_rx_buf
                a2 = NET_BUF_CAP
                a3 = 0
                a4 = 0
                invoke recv_wait
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end

                addr @t0, g_rx_buf
                t1:32 = mem32[t0 + drv.DrvNetResp.status]
                if t1:32 ~= err.OK then
                    r0 = err.ERR_IO
                    goto .done
                end
                t1 = mem16[t0 + drv.DrvNetResp.link_up]
                if t1 ~= 1 then
                    r0 = err.ERR_IO
                    goto .done
                end
                t1:32 = mem32[t0 + drv.DrvNetResp.reserved]
                if t1:32 ~= ep_s:32 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                addr @a0, g_net_mac
                a1 := t0
                a1 += drv.DrvNetResp.mac
                a2 = 6
                invoke mem.copy

                addr @a0, g_net_mac
                invoke verify_expected_mac
                if r0 == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    // arp_exchange_gateway(arg0=base_seq) -> ret0=err
    // Sends a real 60-byte Ethernet ARP Request for QEMU SLIRP gateway 10.0.2.2 (from 10.0.2.15),
    // then polls DRV_NET_OP_RX_POLL until a valid ARP Reply from 10.0.2.2 is received & verified!
    align 4
    arp_exchange_gateway:
        do
            let seq_s @ abi.s0, polls_s @ abi.s1, frm @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                seq_s := a0

                // Build DrvNetReq + 60-byte Ethernet ARP Request (Who has 10.0.2.2? Tell 10.0.2.15)
                addr @a0, g_tx_buf
                a1 = drv.DrvNetReq.SIZE + 60
                invoke mem.zero

                addr @t0, g_tx_buf
                movi @t1, drv.DRV_NET_MAGIC
                mem32[t0 + drv.DrvNetReq.magic] = t1:32
                t1 = drv.DRV_NET_OP_TX
                mem16[t0 + drv.DrvNetReq.op] = t1
                t1 = 60
                mem16[t0 + drv.DrvNetReq.frame_len] = t1
                mem64[t0 + drv.DrvNetReq.seq] = seq_s

                // Ethernet dst = FF:FF:FF:FF:FF:FF
                a0 := t0
                a0 += drv.DrvNetReq.SIZE
                a1 = 0xFF
                a2 = 6
                invoke mem.set
                // Ethernet src = 52:54:00:12:34:56
                addr @a0, g_tx_buf
                a0 += drv.DrvNetReq.SIZE + 6
                addr @a1, g_net_mac
                a2 = 6
                invoke mem.copy

                addr @frm, g_tx_buf
                frm += drv.DrvNetReq.SIZE
                // EtherType = 0x0806 (ARP)
                t1 = 0x08
                mem8[frm + 12] = t1
                t1 = 0x06
                mem8[frm + 13] = t1
                // HTYPE = 0x0001 (Ethernet), PTYPE = 0x0800 (IPv4), HLEN = 6, PLEN = 4, OPER = 0x0001 (Request)
                t1 = 0x01
                mem8[frm + 15] = t1
                t1 = 0x08
                mem8[frm + 16] = t1
                t1 = 0x06
                mem8[frm + 18] = t1
                t1 = 0x04
                mem8[frm + 19] = t1
                t1 = 0x01
                mem8[frm + 21] = t1

                // SHA = 52:54:00:12:34:56
                a0 := frm
                a0 += 22
                addr @a1, g_net_mac
                a2 = 6
                invoke mem.copy

                // SPA = 10.0.2.15
                t1 = 10
                mem8[frm + 28] = t1
                t1 = 0
                mem8[frm + 29] = t1
                t1 = 2
                mem8[frm + 30] = t1
                t1 = 15
                mem8[frm + 31] = t1

                // THA = 00:00:00:00:00:00 (already zeroed)
                // TPA = 10.0.2.2 (QEMU SLIRP gateway)
                t1 = 10
                mem8[frm + 38] = t1
                t1 = 0
                mem8[frm + 39] = t1
                t1 = 2
                mem8[frm + 40] = t1
                t1 = 2
                mem8[frm + 41] = t1

                // Transmit ARP Request via DRV_NET_OP_TX
                addr @t1, g_net_cli
                a0 = mem64[t1]
                addr @a1, g_tx_buf
                a2 = drv.DrvNetReq.SIZE + 60
                a3 = 0
                a4 = 0
                invoke drv.chan_send_msg
                if r0 ~= err.OK then
                    goto .done
                end

                addr @t0, g_net_cli
                a0 = mem64[t0]
                addr @a1, g_rx_buf
                a2 = NET_BUF_CAP
                a3 = 0
                a4 = 0
                invoke recv_wait
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end

                addr @t0, g_rx_buf
                t1:32 = mem32[t0 + drv.DrvNetResp.status]
                if t1:32 ~= err.OK then
                    r0 = err.ERR_IO
                    goto .done
                end
                t1:32 = mem32[t0 + drv.DrvNetResp.frame_len]
                if t1:32 ~= 60 then
                    r0 = err.ERR_RANGE
                    goto .done
                end

                // Poll DRV_NET_OP_RX_POLL until ARP Reply from 10.0.2.2 arrives!
                movi @polls_s, ARP_MAX_POLLS
                while polls_s ~= 0 do
                    seq_s += 1
                    addr @t0, g_tx_buf
                    movi @t1, drv.DRV_NET_MAGIC
                    mem32[t0 + drv.DrvNetReq.magic] = t1:32
                    t1 = drv.DRV_NET_OP_RX_POLL
                    mem16[t0 + drv.DrvNetReq.op] = t1
                    t1 = 0
                    mem16[t0 + drv.DrvNetReq.frame_len] = t1
                    mem64[t0 + drv.DrvNetReq.seq] = seq_s

                    addr @t1, g_net_cli
                    a0 = mem64[t1]
                    a1 := t0
                    a2 = drv.DrvNetReq.SIZE
                    a3 = 0
                    a4 = 0
                    invoke drv.chan_send_msg
                    if r0 ~= err.OK then
                        goto .done
                    end

                    addr @t0, g_net_cli
                    a0 = mem64[t0]
                    addr @a1, g_rx_buf
                    a2 = NET_BUF_CAP
                    a3 = 0
                    a4 = 0
                    invoke recv_wait
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end

                    addr @t0, g_rx_buf
                    t1:32 = mem32[t0 + drv.DrvNetResp.status]
                    if t1:32 == err.OK then
                        t1:32 = mem32[t0 + drv.DrvNetResp.frame_len]
                        if t1:32 >=u 42 then
                            frm := t0
                            frm += drv.DrvNetResp.SIZE

                            // Verify EtherType == 0x0806 (ARP)
                            t1 = mem8[frm + 12]
                            if t1 ~= 0x08 then
                                goto .next_poll
                            end
                            t1 = mem8[frm + 13]
                            if t1 ~= 0x06 then
                                goto .next_poll
                            end
                            // Verify OPER == 0x0002 (ARP Reply)
                            t1 = mem8[frm + 20]
                            if t1 ~= 0x00 then
                                goto .next_poll
                            end
                            t1 = mem8[frm + 21]
                            if t1 ~= 0x02 then
                                goto .next_poll
                            end
                            // Verify SPA == 10.0.2.2 (SLIRP gateway)
                            t1 = mem8[frm + 28]
                            if t1 ~= 10 then
                                goto .next_poll
                            end
                            t1 = mem8[frm + 29]
                            if t1 ~= 0 then
                                goto .next_poll
                            end
                            t1 = mem8[frm + 30]
                            if t1 ~= 2 then
                                goto .next_poll
                            end
                            t1 = mem8[frm + 31]
                            if t1 ~= 2 then
                                goto .next_poll
                            end
                            // Verify TPA == 10.0.2.15
                            t1 = mem8[frm + 38]
                            if t1 ~= 10 then
                                goto .next_poll
                            end
                            t1 = mem8[frm + 39]
                            if t1 ~= 0 then
                                goto .next_poll
                            end
                            t1 = mem8[frm + 40]
                            if t1 ~= 2 then
                                goto .next_poll
                            end
                            t1 = mem8[frm + 41]
                            if t1 ~= 15 then
                                goto .next_poll
                            end
                            // Verify Dst MAC == 52:54:00:12:34:56
                            a0 := frm
                            invoke verify_expected_mac
                            if r0 == 1 then
                                r0 = err.OK
                                goto .done
                            end
                        end
                    else
                        a0 = err.ERR_AGAIN
                        if t1:32 ~= a0:32 then
                            r0 := t1
                            goto .done
                        end
                    end

                .next_poll:
                    movi @a0, ARP_POLL_STEP_NS
                    invoke sleep_ns
                    polls_s -= 1
                end
                r0 = err.ERR_TIMED_OUT
            .done:
            end
            ret
        end

    // _start() — PID 1 entry
    align 4
    _start:
        do
            let i_s @ abi.s0, h_s @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, locals(ho_drv: u64, blob_tmp: u64, aux_v: u64), align 16
                addr @a0, msg_boot
                invoke log_cstr

                // Create supervisor Port & sleep Port
                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 32
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 1
                    invoke fail_step
                end
                addr @t0, g_port_h
                mem64[t0] = r0

                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 4
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 2
                    invoke fail_step
                end
                addr @t0, g_sleep_port
                mem64[t0] = r0

                // ====================================================================
                // PASS 1/4: Discover raw PCIe 8086:10C9 (Intel 82576)
                // ====================================================================
                i_s = 0
                while i_s <u 32 do
                    a0 = sc.SYS_DEV_OPEN
                    a1 = devt.DEV_KIND_PCI_RAW
                    a2 := i_s
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        break
                    end
                    h_s := r0

                    a0 = sc.SYS_DEV_QUERY
                    a1 := h_s
                    addr @a2, g_dinfo
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        addr @t0, g_dinfo
                        a1:32 = mem32[t0 + devt.DevInfo.vendor_dev]
                        movi @t1, PCI_VDEV_IGB_82576
                        if a1:32 == t1:32 then
                            addr @t0, g_pci_igb
                            mem64[t0] = h_s
                            h_s = 0
                        end
                    end

                    if h_s ~= 0 then
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 := h_s
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                    end
                    i_s += 1
                end

                addr @t0, g_pci_igb
                t0 = mem64[t0]
                if t0 == 0 then
                    a0 = 10
                    invoke fail_step
                end

                addr @a0, str_igb_exe
                invoke load_initrd_exe
                if r0 == 0 then
                    a0 = 11
                    invoke fail_step
                end
                addr @t0, g_img_igb
                mem64[t0] = r0

                addr @a0, msg_pass_1
                invoke log_cstr

                // ====================================================================
                // PASS 2/4: Spawn igb.exe v1 -> verify MAC 52:54:00:12:34:56 & link_up == 1
                // ====================================================================
                addr @a0, g_net_cli
                addr @a1, g_net_srv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 20
                    invoke fail_step
                end
                addr @a0, g_net_ho1
                addr_stack @a1, frame.ho_drv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 21
                    invoke fail_step
                end

                addr @t0, g_img_igb
                a0 = mem64[t0]
                addr @t0, g_pci_igb
                a1 = mem64[t0]
                addr @t0, g_net_srv
                a2 = mem64[t0]
                a3 = mem64[stack + frame.ho_drv]
                a4 = 0
                invoke spawn_driver
                if r1 ~= err.OK then
                    a0 = 22
                    invoke fail_step
                end
                addr @t0, g_net_proc1
                mem64[t0] = r0

                a0 = 100
                a1 = 0
                invoke query_net_info
                if r0 ~= err.OK then
                    a0 = 23
                    invoke fail_step
                end

                addr @a0, msg_pass_2
                invoke log_cstr

                // ====================================================================
                // PASS 3/4: Real Ethernet ARP TX & ARP Reply RX from QEMU SLIRP 10.0.2.2
                //           (plus pre-commit RESUME_LOCAL rollback verification)
                // ====================================================================
                movi @a0, 200
                invoke arp_exchange_gateway
                if r0 ~= err.OK then
                    a0 = 30
                    invoke fail_step
                end

                // Pre-commit rollback test: PREPARE -> CHECKPOINT_OK -> RESUME_LOCAL -> READY
                addr @t0, g_net_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_PREPARE
                a2 = 1
                a3 = 0
                a4 = 0
                a5 = 0
                invoke send_ho_cmd
                if r0 ~= err.OK then
                    a0 = 31
                    invoke fail_step
                end
                addr @t0, g_net_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_CHECKPOINT_OK
                addr_stack @a2, frame.blob_tmp
                a3 = 0
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    a0 = 32
                    invoke fail_step
                end
                a1 = mem64[stack + frame.blob_tmp]
                if a1 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                addr @t0, g_net_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_RESUME_LOCAL
                a2 = 1
                a3 = 0
                a4 = 0
                a5 = 0
                invoke send_ho_cmd
                if r0 ~= err.OK then
                    a0 = 33
                    invoke fail_step
                end
                addr @t0, g_net_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_READY
                a2 = 0
                a3 = 0
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    a0 = 34
                    invoke fail_step
                end

                // Verify v1 still exchanges ARP cleanly after local resume
                movi @a0, 700
                invoke arp_exchange_gateway
                if r0 ~= err.OK then
                    a0 = 35
                    invoke fail_step
                end

                addr @a0, msg_pass_3
                invoke log_cstr

                // ====================================================================
                // PASS 4/4: Live RHO1 Hot-Swap igb.exe v1 -> v2 + post-swap ARP TX/RX
                // ====================================================================
                addr @t0, g_net_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_PREPARE
                a2 = 1
                a3 = 0
                a4 = 0
                a5 = 0
                invoke send_ho_cmd
                if r0 ~= err.OK then
                    a0 = 40
                    invoke fail_step
                end
                addr @t0, g_net_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_CHECKPOINT_OK
                addr_stack @a2, frame.blob_tmp
                a3 = 0
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    a0 = 41
                    invoke fail_step
                end
                t0 = mem64[stack + frame.blob_tmp]
                if t0 == 0 then
                    a0 = 42
                    invoke fail_step
                end

                addr @a0, g_net_ho2
                addr_stack @a1, frame.ho_drv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 43
                    invoke fail_step
                end
                addr @t0, g_img_igb
                a0 = mem64[t0]
                addr @t0, g_pci_igb
                a1 = mem64[t0]
                addr @t0, g_net_srv
                a2 = mem64[t0]
                a3 = mem64[stack + frame.ho_drv]
                a4 = drv.DRV_ENTRY_STANDBY
                invoke spawn_driver
                if r1 ~= err.OK then
                    a0 = 44
                    invoke fail_step
                end
                addr @t0, g_net_proc2
                mem64[t0] = r0

                addr @t0, g_net_ho2
                a0 = mem64[t0]
                a1 = handover.HO_OP_ACTIVATE
                a2 = 1
                a3 = drv.DRV_HANDOVER_BLOB_BYTES
                a4 = mem64[stack + frame.blob_tmp]
                a5 = st.GRANT_MOVE
                invoke send_ho_cmd
                if r0 ~= err.OK then
                    a0 = 45
                    invoke fail_step
                end
                addr @t0, g_net_ho2
                a0 = mem64[t0]
                a1 = handover.HO_OP_READY
                a2 = 0
                a3 = 0
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    a0 = 46
                    invoke fail_step
                end

                // Verify probation PING / PONG on igb.exe v2
                addr @t0, g_net_ho2
                a0 = mem64[t0]
                a1 = handover.HO_OP_PING
                a2 = 1
                movi @a3, 0x1234ABCD
                a4 = 0
                a5 = 0
                invoke send_ho_cmd
                if r0 ~= err.OK then
                    a0 = 47
                    invoke fail_step
                end
                addr @t0, g_net_ho2
                a0 = mem64[t0]
                a1 = handover.HO_OP_PONG
                a2 = 0
                addr_stack @a3, frame.aux_v
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    a0 = 48
                    invoke fail_step
                end
                t0 = mem64[stack + frame.aux_v]
                movi @t1, 0x1234ABCD
                if t0 ~= t1 then
                    a0 = 49
                    invoke fail_step
                end

                // Retire v1 cleanly
                addr @t0, g_net_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_RETIRE
                a2 = 1
                a3 = 0
                a4 = 0
                a5 = 0
                invoke send_ho_cmd

                // Verify igb.exe v2 serves INFO (epoch == 1, exact MAC, link_up == 1) on SAME escrowed channel
                movi @a0, 1200
                a1 = 1
                invoke query_net_info
                if r0 ~= err.OK then
                    a0 = 50
                    invoke fail_step
                end

                // Verify igb.exe v2 completes live ARP Request TX & ARP Reply RX from 10.0.2.2!
                movi @a0, 1300
                invoke arp_exchange_gateway
                if r0 ~= err.OK then
                    a0 = 51
                    invoke fail_step
                end

                addr @a0, msg_pass_4
                invoke log_cstr
                addr @a0, msg_pass_all
                invoke log_cstr
                addr @a0, msg_poff
                invoke log_cstr

                a0 = sc.SYS_POWER_CONTROL
                a1 = sc.POWER_OP_SHUTDOWN
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    emit drv.text
    emit grd1.text
    emit handover.text
    emit crc.text
    emit usys.text
    emit mem.text
    emit str.text
end
