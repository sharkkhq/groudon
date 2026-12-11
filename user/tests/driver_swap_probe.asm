// user/tests/driver_swap_probe.asm — Wave C PID-1 Microdriver Supervisor & Fault-Injection E2E Probe
// Loaded as `overseer.exe` in isolated test initrd alongside `virtio-rng.exe`, `virtio-blk.exe`, `virtio-net.exe`.
// Proves live in QEMU on BOTH x86_64 and aarch64:
//   1. Real Ring-3/EL0 hardware control for VirtIO-Rng, VirtIO-Blk, and VirtIO-Net via DEV_KIND_PCI_RAW
//   2. Live hot-swap (v1 -> v2) for VirtIO-Rng (under queued burst) and VirtIO-Blk (sector persistence)
//   3. Mandatory fault injection:
//      - FI-A: Pre-commit abort -> HO_OP_RESUME_LOCAL -> resumed hardware entropy
//      - FI-B: Post-handover probation kill (SYS_PROC_KILL) -> DEV_OP_QUIESCE_RESET -> warm respawn
//              from cached RO HandoverBlob on the EXACT SAME escrowed channel with ZERO ERR_PEER_CLOSED!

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

H_SELF_PROC     = (1 << 16) | 0
H_SELF_SPACE    = (1 << 16) | 1
H_ROOT_JOB      = (1 << 16) | 2
H_CONSOLE       = (1 << 16) | 4
H_INITRD        = (1 << 16) | 5

PCI_VDEV_RNG    = 0x10441af4
PCI_VDEV_BLK    = 0x10421af4
PCI_VDEV_NET    = 0x10411af4

region rodata, alloc, align=8
    str_rng_exe:    byte "virtio-rng.exe", 0
    str_blk_exe:    byte "virtio-blk.exe", 0
    str_net_exe:    byte "virtio-net.exe", 0

    msg_boot:       byte "[DRV-E2E] PID-1 Wave C microdriver E2E probe starting\n", 0
    msg_pci_ok:     byte "[DRV-E2E] discovered raw PCIe VirtIO-Rng + VirtIO-Blk + VirtIO-Net\n", 0
    msg_pass_1:     byte "[DRV-E2E] PASS 1/5 virtio_rng_hw_entropy\n", 0
    msg_pass_2:     byte "[DRV-E2E] PASS 2/5 virtio_blk_hw_rw_flush\n", 0
    msg_pass_3:     byte "[DRV-E2E] PASS 3/5 virtio_net_hw_mac_and_tx\n", 0
    msg_pass_4:     byte "[DRV-E2E] PASS 4/5 live_hot_swap_rng_burst_and_blk_persist\n", 0
    msg_pass_5:     byte "[DRV-E2E] PASS 5/5 fault_injection_precommit_rollback_and_probation_kill_recovery\n", 0
    msg_pass_all:   byte "[DRV-E2E] ALL 5 WAVE-C MICRODRIVER E2E SCENARIOS PASSED!\n", 0
    msg_poff:       byte "[DRV-E2E] powering off cleanly\n", 0
    msg_fail_pfx:   byte "[DRV-E2E] FAIL step=", 0
    msg_nl:         byte "\n", 0

    emit crc.rodata
end

region bss, write, nobits, align=16
    g_port_h:       reserve u64
    g_initrd_va:    reserve u64
    g_initrd_len:   reserve u64

    g_pci_rng:      reserve u64
    g_pci_blk:      reserve u64
    g_pci_net:      reserve u64

    g_img_rng:      reserve u64
    g_img_blk:      reserve u64
    g_img_net:      reserve u64

    g_rng_cli:      reserve u64
    g_rng_srv:      reserve u64
    g_rng_ho1:      reserve u64
    g_rng_ho2:      reserve u64
    g_rng_ho3:      reserve u64
    g_rng_proc1:    reserve u64
    g_rng_proc2:    reserve u64
    g_rng_proc3:    reserve u64
    g_rng_blob:     reserve u64

    g_blk_cli:      reserve u64
    g_blk_srv:      reserve u64
    g_blk_ho1:      reserve u64
    g_blk_ho2:      reserve u64
    g_blk_proc1:    reserve u64
    g_blk_proc2:    reserve u64

    g_net_cli:      reserve u64
    g_net_srv:      reserve u64
    g_net_ho1:      reserve u64
    g_net_proc1:    reserve u64

    g_rng_s1:       reserve u8[32]
    g_rng_s2:       reserve u8[32]
    g_blk_pat:      reserve u8[512]
    g_net_mac:      reserve u8[8]
    g_tx_buf:       reserve u8[768]
    g_rx_buf:       reserve u8[768]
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

    // fail_step(arg0=step_num) -> logs failure and powers off
    align 4
    fail_step:
        do
            let st_n @ abi.s0, idx @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, align 16
                st_n := a0
                addr @a0, msg_fail_pfx
                invoke log_cstr

                // Format up to 3 decimal digits cleanly
                addr @t0, g_num_buf
                idx = 0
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
    // Waits on g_port_h with a 5-second deadline until a message arrives (returns ERR_PEER_CLOSED immediately if closed).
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

                // Fast path: try immediate non-blocking recv
                invoke drv.chan_recv_msg
                t0 = err.ERR_AGAIN
                if r1 ~= t0 then
                    goto .done
                end

                // Compute 5-second absolute monotonic deadline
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

                // Bind channel temporarily to g_port_h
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
    // Spawns microdriver in a fresh isolated child Job; DUPs pci_h (Slot 3) and srv_chan_h (Slot 4) for escrow, MOVEs ho_drv_h (Slot 5).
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

                // Create isolated child Job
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

                // Zero ProcSpawnDesc & HandleGrant[3]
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

                // Grant[1]: Slot 4 = H_DRV_CLIENT (DUP — supervisor retains escrow!)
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

                // Fill ProcSpawnDesc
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

                // Close parent ref to child job handle (child retains its own Slot 2)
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
                t0 >>= 32                               // hcnt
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

    // is_nonzero_buf(arg0=ptr, arg1=len) -> ret0=1 if any byte != 0, else 0
    align 4
    is_nonzero_buf:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            t0 = 0
            while t0 <u a1 do
                t1 = mem8[a0 + t0]
                if t1 ~= 0 then
                    r0 = 1
                    ret
                end
                t0 += 1
            end
            r0 = 0
            ret
        end

    // rng_send_req(arg0=op, arg1=req_bytes, arg2=seq) -> ret0=err
    align 4
    rng_send_req:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, locals(req: u8[drv.DrvRngReq.SIZE]), align 16
                addr_stack @t0, frame.req
                movi @t1, drv.DRV_RNG_MAGIC
                mem32[t0 + drv.DrvRngReq.magic] = t1:32
                mem16[t0 + drv.DrvRngReq.op] = a0
                mem16[t0 + drv.DrvRngReq.req_bytes] = a1
                mem64[t0 + drv.DrvRngReq.seq] = a2

                addr @t1, g_rng_cli
                a0 = mem64[t1]
                a1 := t0
                a2 = drv.DrvRngReq.SIZE
                a3 = 0
                a4 = 0
                invoke drv.chan_send_msg
            end
            ret
        end

    // rng_recv_check(arg0=exp_seq, arg1=exp_gen, arg2=out_32b_ptr) -> ret0=err
    align 4
    rng_recv_check:
        do
            let eseq_s @ abi.s0, egen_s @ abi.s1, out_s @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                eseq_s := a0
                egen_s := a1
                out_s := a2

                addr @t0, g_rng_cli
                a0 = mem64[t0]
                addr @a1, g_rx_buf
                a2 = drv.DrvRngResp.SIZE
                a3 = 0
                a4 = 0
                invoke recv_wait
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end

                addr @t0, g_rx_buf
                t1:32 = mem32[t0 + drv.DrvRngResp.magic]
                movi @a0, drv.DRV_RNG_MAGIC
                if t1:32 ~= a0:32 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                t1:32 = mem32[t0 + drv.DrvRngResp.status]
                if t1:32 ~= err.OK then
                    r0 = err.ERR_IO
                    goto .done
                end
                t1 = mem64[t0 + drv.DrvRngResp.seq]
                if t1 ~= eseq_s then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                if egen_s ~= 0 then
                    t1:32 = mem32[t0 + drv.DrvRngResp.gen]
                    if t1:32 ~= egen_s:32 then
                        r0 = err.ERR_INVAL
                        goto .done
                    end
                end
                t1:32 = mem32[t0 + drv.DrvRngResp.out_bytes]
                if t1:32 ~= 32 then
                    r0 = err.ERR_RANGE
                    goto .done
                end

                a0 := t0
                a0 += drv.DrvRngResp.data
                a1 = 32
                invoke is_nonzero_buf
                if r0 == 0 then
                    r0 = err.ERR_IO
                    goto .done
                end

                if out_s ~= 0 then
                    a0 := out_s
                    addr @a1, g_rx_buf
                    a1 += drv.DrvRngResp.data
                    a2 = 32
                    invoke mem.copy
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    // _start() — PID 1 entry
    align 4
    _start:
        do
            let i_s @ abi.s0, h_s @ abi.s1, tmp_s @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(ho_drv: u64, blob_dup: u64, aux_v: u64, seq_i: u64), align 16
                addr @a0, msg_boot
                invoke log_cstr

                // Create supervisor Port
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

                // ---- 0. Discover real QEMU PCIe devices via SYS_DEV_OPEN(DEV_KIND_PCI_RAW, ordinal) ----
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
                        t1:32 = mem32[t0 + devt.DevInfo.vendor_dev]
                        movi @a0, PCI_VDEV_RNG
                        movi @a1, PCI_VDEV_BLK
                        movi @a2, PCI_VDEV_NET
                        if t1:32 == a0:32 then
                            addr @t0, g_pci_rng
                            mem64[t0] = h_s
                            h_s = 0
                        elseif t1:32 == a1:32 then
                            addr @t0, g_pci_blk
                            mem64[t0] = h_s
                            h_s = 0
                        elseif t1:32 == a2:32 then
                            addr @t0, g_pci_net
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

                addr @t0, g_pci_rng
                t0 = mem64[t0]
                if t0 == 0 then
                    a0 = 2
                    invoke fail_step
                end
                addr @t0, g_pci_blk
                t0 = mem64[t0]
                if t0 == 0 then
                    a0 = 3
                    invoke fail_step
                end
                addr @t0, g_pci_net
                t0 = mem64[t0]
                if t0 == 0 then
                    a0 = 4
                    invoke fail_step
                end
                addr @a0, msg_pci_ok
                invoke log_cstr

                // Load all 3 standalone microdriver EXE1 images from GRD1 initrd
                addr @a0, str_rng_exe
                invoke load_initrd_exe
                if r0 == 0 then
                    a0 = 5
                    invoke fail_step
                end
                addr @t0, g_img_rng
                mem64[t0] = r0

                addr @a0, str_blk_exe
                invoke load_initrd_exe
                if r0 == 0 then
                    a0 = 6
                    invoke fail_step
                end
                addr @t0, g_img_blk
                mem64[t0] = r0

                addr @a0, str_net_exe
                invoke load_initrd_exe
                if r0 == 0 then
                    a0 = 7
                    invoke fail_step
                end
                addr @t0, g_img_net
                mem64[t0] = r0

                // ====================================================================
                // PASS 1/5: Real Bare-Metal VirtIO-Rng Microdriver (GRNG001)
                // ====================================================================
                addr @a0, g_rng_cli
                addr @a1, g_rng_srv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 10
                    invoke fail_step
                end
                addr @a0, g_rng_ho1
                addr_stack @a1, frame.ho_drv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 11
                    invoke fail_step
                end

                addr @t0, g_img_rng
                a0 = mem64[t0]
                addr @t0, g_pci_rng
                a1 = mem64[t0]
                addr @t0, g_rng_srv
                a2 = mem64[t0]
                a3 = mem64[stack + frame.ho_drv]
                a4 = 0
                invoke spawn_driver
                if r1 ~= err.OK then
                    a0 = 12
                    invoke fail_step
                end
                addr @t0, g_rng_proc1
                mem64[t0] = r0

                // Query INFO
                a0 = drv.DRV_RNG_OP_INFO
                a1 = 0
                a2 = 1
                invoke rng_send_req
                if r0 ~= err.OK then
                    a0 = 13
                    invoke fail_step
                end
                addr @t0, g_rng_cli
                a0 = mem64[t0]
                addr @a1, g_rx_buf
                a2 = drv.DrvRngResp.SIZE
                a3 = 0
                a4 = 0
                invoke recv_wait
                if r1 ~= err.OK then
                    a0 = 14
                    invoke fail_step
                end
                addr @t0, g_rx_buf
                t1:32 = mem32[t0 + drv.DrvRngResp.status]
                if t1:32 ~= err.OK then
                    a0 = 15
                    invoke fail_step
                end
                t1:32 = mem32[t0 + drv.DrvRngResp.data + 0]
                movi @a0, PCI_VDEV_RNG
                if t1:32 ~= a0:32 then
                    a0 = 16
                    invoke fail_step
                end

                // Read 2 distinct non-zero 32-byte hardware entropy samples
                a0 = drv.DRV_RNG_OP_READ
                a1 = 32
                a2 = 2
                invoke rng_send_req
                if r0 ~= err.OK then
                    a0 = 17
                    invoke fail_step
                end
                a0 = 2
                a1 = 0
                addr @a2, g_rng_s1
                invoke rng_recv_check
                if r0 ~= err.OK then
                    a0 = 18
                    invoke fail_step
                end

                a0 = drv.DRV_RNG_OP_READ
                a1 = 32
                a2 = 3
                invoke rng_send_req
                if r0 ~= err.OK then
                    a0 = 19
                    invoke fail_step
                end
                a0 = 3
                a1 = 0
                addr @a2, g_rng_s2
                invoke rng_recv_check
                if r0 ~= err.OK then
                    a0 = 20
                    invoke fail_step
                end

                // Verify sample1 != sample2 (real hardware entropy!)
                addr @a0, g_rng_s1
                addr @a1, g_rng_s2
                a2 = 32
                invoke mem.eq
                if r0 ~= 0 then
                    a0 = 21
                    invoke fail_step
                end

                addr @a0, msg_pass_1
                invoke log_cstr

                // ====================================================================
                // PASS 2/5: Real Bare-Metal VirtIO-Blk Microdriver (GBLK001)
                // ====================================================================
                addr @a0, g_blk_cli
                addr @a1, g_blk_srv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 30
                    invoke fail_step
                end
                addr @a0, g_blk_ho1
                addr_stack @a1, frame.ho_drv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 31
                    invoke fail_step
                end

                addr @t0, g_img_blk
                a0 = mem64[t0]
                addr @t0, g_pci_blk
                a1 = mem64[t0]
                addr @t0, g_blk_srv
                a2 = mem64[t0]
                a3 = mem64[stack + frame.ho_drv]
                a4 = 0
                invoke spawn_driver
                if r1 ~= err.OK then
                    a0 = 32
                    invoke fail_step
                end
                addr @t0, g_blk_proc1
                mem64[t0] = r0

                // Query INFO -> verify cap_sectors >= 16
                addr @a0, g_tx_buf
                a1 = drv.DrvBlkReq.SIZE
                invoke mem.zero
                addr @t0, g_tx_buf
                movi @t1, drv.DRV_BLK_MAGIC
                mem32[t0 + drv.DrvBlkReq.magic] = t1:32
                t1 = drv.DRV_BLK_OP_INFO
                mem16[t0 + drv.DrvBlkReq.op] = t1
                t1 = 10
                mem64[t0 + drv.DrvBlkReq.seq] = t1
                addr @t1, g_blk_cli
                a0 = mem64[t1]
                a1 := t0
                a2 = drv.DrvBlkReq.SIZE
                a3 = 0
                a4 = 0
                invoke drv.chan_send_msg
                if r0 ~= err.OK then
                    a0 = 33
                    invoke fail_step
                end
                addr @t0, g_blk_cli
                a0 = mem64[t0]
                addr @a1, g_rx_buf
                a2 = 640
                a3 = 0
                a4 = 0
                invoke recv_wait
                if r1 ~= err.OK then
                    a0 = 34
                    invoke fail_step
                end
                addr @t0, g_rx_buf
                t1:32 = mem32[t0 + drv.DrvBlkResp.status]
                if t1:32 ~= err.OK then
                    a0 = 35
                    invoke fail_step
                end
                t1 = mem64[t0 + drv.DrvBlkResp.cap_sectors]
                if t1 <u 16 then
                    a0 = 36
                    invoke fail_step
                end

                // Build deterministic 512B pattern & write to LBA 1
                addr @t0, g_blk_pat
                t1 = 13
                a1 = 0xa5
                i_s = 0
                while i_s <u 512 do
                    a0 := i_s
                    a0 *= t1
                    a0 ^= a1
                    mem8[t0 + i_s] = a0
                    i_s += 1
                end

                addr @a0, g_tx_buf
                a1 = drv.DrvBlkReq.SIZE
                invoke mem.zero
                addr @t0, g_tx_buf
                movi @t1, drv.DRV_BLK_MAGIC
                mem32[t0 + drv.DrvBlkReq.magic] = t1:32
                t1 = drv.DRV_BLK_OP_WRITE
                mem16[t0 + drv.DrvBlkReq.op] = t1
                t1 = 1
                mem64[t0 + drv.DrvBlkReq.lba] = t1
                mem32[t0 + drv.DrvBlkReq.count] = t1:32
                t1 = 11
                mem64[t0 + drv.DrvBlkReq.seq] = t1
                a0 := t0
                a0 += drv.DrvBlkReq.SIZE
                addr @a1, g_blk_pat
                a2 = 512
                invoke mem.copy

                addr @t1, g_blk_cli
                a0 = mem64[t1]
                addr @a1, g_tx_buf
                a2 = drv.DrvBlkReq.SIZE + 512
                a3 = 0
                a4 = 0
                invoke drv.chan_send_msg
                if r0 ~= err.OK then
                    a0 = 37
                    invoke fail_step
                end
                addr @t0, g_blk_cli
                a0 = mem64[t0]
                addr @a1, g_rx_buf
                a2 = 640
                a3 = 0
                a4 = 0
                invoke recv_wait
                if r1 ~= err.OK then
                    a0 = 38
                    invoke fail_step
                end
                addr @t0, g_rx_buf
                t1:32 = mem32[t0 + drv.DrvBlkResp.status]
                if t1:32 ~= err.OK then
                    a0 = 39
                    invoke fail_step
                end

                // Flush disk
                addr @t0, g_tx_buf
                t1 = drv.DRV_BLK_OP_FLUSH
                mem16[t0 + drv.DrvBlkReq.op] = t1
                t1 = 12
                mem64[t0 + drv.DrvBlkReq.seq] = t1
                addr @t1, g_blk_cli
                a0 = mem64[t1]
                a1 := t0
                a2 = drv.DrvBlkReq.SIZE
                a3 = 0
                a4 = 0
                invoke drv.chan_send_msg
                if r0 ~= err.OK then
                    a0 = 40
                    invoke fail_step
                end
                addr @t0, g_blk_cli
                a0 = mem64[t0]
                addr @a1, g_rx_buf
                a2 = 640
                a3 = 0
                a4 = 0
                invoke recv_wait
                if r1 ~= err.OK then
                    a0 = 41
                    invoke fail_step
                end
                addr @t0, g_rx_buf
                t1:32 = mem32[t0 + drv.DrvBlkResp.status]
                if t1:32 ~= err.OK then
                    a0 = 42
                    invoke fail_step
                end

                // Read LBA 1 back & verify exact 512-byte match!
                addr @t0, g_tx_buf
                t1 = drv.DRV_BLK_OP_READ
                mem16[t0 + drv.DrvBlkReq.op] = t1
                t1 = 1
                mem64[t0 + drv.DrvBlkReq.lba] = t1
                mem32[t0 + drv.DrvBlkReq.count] = t1:32
                t1 = 13
                mem64[t0 + drv.DrvBlkReq.seq] = t1
                addr @t1, g_blk_cli
                a0 = mem64[t1]
                a1 := t0
                a2 = drv.DrvBlkReq.SIZE
                a3 = 0
                a4 = 0
                invoke drv.chan_send_msg
                if r0 ~= err.OK then
                    a0 = 43
                    invoke fail_step
                end
                addr @t0, g_blk_cli
                a0 = mem64[t0]
                addr @a1, g_rx_buf
                a2 = 640
                a3 = 0
                a4 = 0
                invoke recv_wait
                if r1 ~= err.OK then
                    a0 = 44
                    invoke fail_step
                end
                addr @t0, g_rx_buf
                t1:32 = mem32[t0 + drv.DrvBlkResp.status]
                if t1:32 ~= err.OK then
                    a0 = 45
                    invoke fail_step
                end
                t1:32 = mem32[t0 + drv.DrvBlkResp.out_bytes]
                if t1:32 ~= 512 then
                    a0 = 46
                    invoke fail_step
                end
                a0 := t0
                a0 += drv.DrvBlkResp.SIZE
                addr @a1, g_blk_pat
                a2 = 512
                invoke mem.eq
                if r0 == 0 then
                    a0 = 47
                    invoke fail_step
                end

                addr @a0, msg_pass_2
                invoke log_cstr

                // ====================================================================
                // PASS 3/5: Real Bare-Metal VirtIO-Net Microdriver (GNET001)
                // ====================================================================
                addr @a0, g_net_cli
                addr @a1, g_net_srv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 50
                    invoke fail_step
                end
                addr @a0, g_net_ho1
                addr_stack @a1, frame.ho_drv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 51
                    invoke fail_step
                end

                addr @t0, g_img_net
                a0 = mem64[t0]
                addr @t0, g_pci_net
                a1 = mem64[t0]
                addr @t0, g_net_srv
                a2 = mem64[t0]
                a3 = mem64[stack + frame.ho_drv]
                a4 = 0
                invoke spawn_driver
                if r1 ~= err.OK then
                    a0 = 52
                    invoke fail_step
                end
                addr @t0, g_net_proc1
                mem64[t0] = r0

                // Query INFO -> verify non-zero hardware MAC & link_up == 1
                addr @t0, g_tx_buf
                movi @t1, drv.DRV_NET_MAGIC
                mem32[t0 + drv.DrvNetReq.magic] = t1:32
                t1 = drv.DRV_NET_OP_INFO
                mem16[t0 + drv.DrvNetReq.op] = t1
                t1 = 0
                mem16[t0 + drv.DrvNetReq.frame_len] = t1
                t1 = 20
                mem64[t0 + drv.DrvNetReq.seq] = t1
                addr @t1, g_net_cli
                a0 = mem64[t1]
                a1 := t0
                a2 = drv.DrvNetReq.SIZE
                a3 = 0
                a4 = 0
                invoke drv.chan_send_msg
                if r0 ~= err.OK then
                    a0 = 53
                    invoke fail_step
                end
                addr @t0, g_net_cli
                a0 = mem64[t0]
                addr @a1, g_rx_buf
                a2 = 768
                a3 = 0
                a4 = 0
                invoke recv_wait
                if r1 ~= err.OK then
                    a0 = 54
                    invoke fail_step
                end
                addr @t0, g_rx_buf
                t1:32 = mem32[t0 + drv.DrvNetResp.status]
                if t1:32 ~= err.OK then
                    a0 = 55
                    invoke fail_step
                end
                t1 = mem16[t0 + drv.DrvNetResp.link_up]
                if t1 ~= 1 then
                    a0 = 56
                    invoke fail_step
                end
                addr @a0, g_net_mac
                a1 := t0
                a1 += drv.DrvNetResp.mac
                a2 = 6
                invoke mem.copy
                addr @a0, g_net_mac
                a1 = 6
                invoke is_nonzero_buf
                if r0 == 0 then
                    a0 = 57
                    invoke fail_step
                end
                // Verify exact QEMU NIC MAC prefix 52:54:00:5c:c0 (proves real DEVICE_CFG MMIO read!)
                addr @t0, g_net_mac
                t1 = mem8[t0 + 0]
                if t1 ~= 0x52 then
                    a0 = 57
                    invoke fail_step
                end
                t1 = mem8[t0 + 1]
                if t1 ~= 0x54 then
                    a0 = 57
                    invoke fail_step
                end
                t1 = mem8[t0 + 3]
                if t1 ~= 0x5c then
                    a0 = 57
                    invoke fail_step
                end
                t1 = mem8[t0 + 4]
                if t1 ~= 0xc0 then
                    a0 = 57
                    invoke fail_step
                end

                // Build valid 60-byte ARP broadcast Ethernet frame & TX through Q1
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
                t1 = 21
                mem64[t0 + drv.DrvNetReq.seq] = t1
                // Ethernet dst = FF:FF:FF:FF:FF:FF
                a0 := t0
                a0 += drv.DrvNetReq.SIZE
                a1 = 0xff
                a2 = 6
                invoke mem.set
                // Ethernet src = hardware MAC
                addr @a0, g_tx_buf
                a0 += drv.DrvNetReq.SIZE + 6
                addr @a1, g_net_mac
                a2 = 6
                invoke mem.copy
                // EtherType = 0x0806 (ARP)
                addr @t0, g_tx_buf
                t0 += drv.DrvNetReq.SIZE
                t1 = 0x08
                mem8[t0 + 12] = t1
                t1 = 0x06
                mem8[t0 + 13] = t1
                // Minimal ARP payload (htype=1, ptype=0x0800, hlen=6, plen=4, oper=1)
                t1 = 0x01
                mem8[t0 + 15] = t1
                t1 = 0x08
                mem8[t0 + 16] = t1
                t1 = 0x06
                mem8[t0 + 18] = t1
                t1 = 0x04
                mem8[t0 + 19] = t1
                t1 = 0x01
                mem8[t0 + 21] = t1

                addr @t1, g_net_cli
                a0 = mem64[t1]
                addr @a1, g_tx_buf
                a2 = drv.DrvNetReq.SIZE + 60
                a3 = 0
                a4 = 0
                invoke drv.chan_send_msg
                if r0 ~= err.OK then
                    a0 = 58
                    invoke fail_step
                end
                addr @t0, g_net_cli
                a0 = mem64[t0]
                addr @a1, g_rx_buf
                a2 = 768
                a3 = 0
                a4 = 0
                invoke recv_wait
                if r1 ~= err.OK then
                    a0 = 59
                    invoke fail_step
                end
                addr @t0, g_rx_buf
                t1:32 = mem32[t0 + drv.DrvNetResp.status]
                if t1:32 ~= err.OK then
                    a0 = 60
                    invoke fail_step
                end
                t1:32 = mem32[t0 + drv.DrvNetResp.frame_len]
                if t1:32 ~= 60 then
                    a0 = 61
                    invoke fail_step
                end

                // Also test RX_POLL (must return OK or ERR_AGAIN cleanly)
                addr @t0, g_tx_buf
                t1 = drv.DRV_NET_OP_RX_POLL
                mem16[t0 + drv.DrvNetReq.op] = t1
                t1 = 0
                mem16[t0 + drv.DrvNetReq.frame_len] = t1
                t1 = 22
                mem64[t0 + drv.DrvNetReq.seq] = t1
                addr @t1, g_net_cli
                a0 = mem64[t1]
                a1 := t0
                a2 = drv.DrvNetReq.SIZE
                a3 = 0
                a4 = 0
                invoke drv.chan_send_msg
                if r0 ~= err.OK then
                    a0 = 62
                    invoke fail_step
                end
                addr @t0, g_net_cli
                a0 = mem64[t0]
                addr @a1, g_rx_buf
                a2 = 768
                a3 = 0
                a4 = 0
                invoke recv_wait
                if r1 ~= err.OK then
                    a0 = 63
                    invoke fail_step
                end

                addr @a0, msg_pass_3
                invoke log_cstr

                // ====================================================================
                // PASS 4/5: Live Hot-Swap (virtio-rng v1->v2 under burst + virtio-blk v1->v2)
                // ====================================================================
                // 4a. Quiesce virtio-rng v1 (HO_OP_PREPARE epoch=1)
                addr @t0, g_rng_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_PREPARE
                a2 = 1
                a3 = 0
                a4 = 0
                a5 = 0
                invoke send_ho_cmd
                if r0 ~= err.OK then
                    a0 = 70
                    invoke fail_step
                end
                addr @t0, g_rng_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_CHECKPOINT_OK
                addr @a2, g_rng_blob
                a3 = 0
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    a0 = 71
                    invoke fail_step
                end
                addr @t0, g_rng_blob
                t0 = mem64[t0]
                if t0 == 0 then
                    a0 = 72
                    invoke fail_step
                end

                // Queue a burst of 4 GRNG001 requests WHILE v1 is quiesced!
                i_s = 101
                while i_s <=u 104 do
                    a0 = drv.DRV_RNG_OP_READ
                    a1 = 32
                    a2 := i_s
                    invoke rng_send_req
                    if r0 ~= err.OK then
                        a0 = 73
                        invoke fail_step
                    end
                    i_s += 1
                end

                // Spawn standby virtio-rng v2 (entry_arg = 100) on the SAME escrowed PCI & client handles!
                addr @a0, g_rng_ho2
                addr_stack @a1, frame.ho_drv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 74
                    invoke fail_step
                end
                addr @t0, g_img_rng
                a0 = mem64[t0]
                addr @t0, g_pci_rng
                a1 = mem64[t0]
                addr @t0, g_rng_srv
                a2 = mem64[t0]
                a3 = mem64[stack + frame.ho_drv]
                a4 = drv.DRV_ENTRY_STANDBY
                invoke spawn_driver
                if r1 ~= err.OK then
                    a0 = 75
                    invoke fail_step
                end
                addr @t0, g_rng_proc2
                mem64[t0] = r0

                // Duplicate cached RO HandoverBlob so supervisor retains copy for FI-B!
                a0 = sc.SYS_HANDLE_DUP
                addr @t0, g_rng_blob
                a1 = mem64[t0]
                movi @a2, typ.RIGHT_ALL
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 76
                    invoke fail_step
                end
                mem64[stack + frame.blob_dup] = r0

                // Send HO_OP_ACTIVATE to v2 with moved dup_blob
                addr @t0, g_rng_ho2
                a0 = mem64[t0]
                a1 = handover.HO_OP_ACTIVATE
                a2 = 1
                a3 = drv.DRV_HANDOVER_BLOB_BYTES
                a4 = mem64[stack + frame.blob_dup]
                a5 = st.GRANT_MOVE
                invoke send_ho_cmd
                if r0 ~= err.OK then
                    a0 = 77
                    invoke fail_step
                end
                addr @t0, g_rng_ho2
                a0 = mem64[t0]
                a1 = handover.HO_OP_READY
                a2 = 0
                a3 = 0
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    a0 = 78
                    invoke fail_step
                end

                // Verify probation HO_OP_PING / HO_OP_PONG on v2
                addr @t0, g_rng_ho2
                a0 = mem64[t0]
                a1 = handover.HO_OP_PING
                a2 = 1
                movi @a3, 0xcafe1234
                a4 = 0
                a5 = 0
                invoke send_ho_cmd
                if r0 ~= err.OK then
                    a0 = 79
                    invoke fail_step
                end
                addr @t0, g_rng_ho2
                a0 = mem64[t0]
                a1 = handover.HO_OP_PONG
                a2 = 0
                addr_stack @a3, frame.aux_v
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    a0 = 80
                    invoke fail_step
                end
                t0 = mem64[stack + frame.aux_v]
                movi @t1, 0xcafe1234
                if t0 ~= t1 then
                    a0 = 81
                    invoke fail_step
                end

                // Retire v1 cleanly
                addr @t0, g_rng_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_RETIRE
                a2 = 1
                a3 = 0
                a4 = 0
                a5 = 0
                invoke send_ho_cmd

                // Drain ALL 4 queued GRNG001 replies -> served by v2 (gen == 1), ZERO ERR_PEER_CLOSED!
                i_s = 101
                while i_s <=u 104 do
                    a0 := i_s
                    a1 = 1
                    a2 = 0
                    invoke rng_recv_check
                    if r0 ~= err.OK then
                        a0 = 82
                        invoke fail_step
                    end
                    i_s += 1
                end

                // 4b. Live baton-pass hot-swap on virtio-blk (v1 -> v2)
                addr @t0, g_blk_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_PREPARE
                a2 = 1
                a3 = 0
                a4 = 0
                a5 = 0
                invoke send_ho_cmd
                if r0 ~= err.OK then
                    a0 = 83
                    invoke fail_step
                end
                addr @t0, g_blk_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_CHECKPOINT_OK
                addr_stack @a2, frame.blob_dup
                a3 = 0
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    a0 = 84
                    invoke fail_step
                end

                addr @a0, g_blk_ho2
                addr_stack @a1, frame.ho_drv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 85
                    invoke fail_step
                end
                addr @t0, g_img_blk
                a0 = mem64[t0]
                addr @t0, g_pci_blk
                a1 = mem64[t0]
                addr @t0, g_blk_srv
                a2 = mem64[t0]
                a3 = mem64[stack + frame.ho_drv]
                a4 = drv.DRV_ENTRY_STANDBY
                invoke spawn_driver
                if r1 ~= err.OK then
                    a0 = 86
                    invoke fail_step
                end
                addr @t0, g_blk_proc2
                mem64[t0] = r0

                addr @t0, g_blk_ho2
                a0 = mem64[t0]
                a1 = handover.HO_OP_ACTIVATE
                a2 = 1
                a3 = drv.DRV_HANDOVER_BLOB_BYTES
                a4 = mem64[stack + frame.blob_dup]
                a5 = st.GRANT_MOVE
                invoke send_ho_cmd
                if r0 ~= err.OK then
                    a0 = 87
                    invoke fail_step
                end
                addr @t0, g_blk_ho2
                a0 = mem64[t0]
                a1 = handover.HO_OP_READY
                a2 = 0
                a3 = 0
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    a0 = 88
                    invoke fail_step
                end

                // Retire blk v1 & verify LBA 1 persists through blk v2 (gen == 1)!
                addr @t0, g_blk_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_RETIRE
                a2 = 1
                a3 = 0
                a4 = 0
                a5 = 0
                invoke send_ho_cmd

                addr @a0, g_tx_buf
                a1 = drv.DrvBlkReq.SIZE
                invoke mem.zero
                addr @t0, g_tx_buf
                movi @t1, drv.DRV_BLK_MAGIC
                mem32[t0 + drv.DrvBlkReq.magic] = t1:32
                t1 = drv.DRV_BLK_OP_READ
                mem16[t0 + drv.DrvBlkReq.op] = t1
                t1 = 1
                mem64[t0 + drv.DrvBlkReq.lba] = t1
                mem32[t0 + drv.DrvBlkReq.count] = t1:32
                t1 = 14
                mem64[t0 + drv.DrvBlkReq.seq] = t1
                addr @t1, g_blk_cli
                a0 = mem64[t1]
                a1 := t0
                a2 = drv.DrvBlkReq.SIZE
                a3 = 0
                a4 = 0
                invoke drv.chan_send_msg
                if r0 ~= err.OK then
                    a0 = 89
                    invoke fail_step
                end
                addr @t0, g_blk_cli
                a0 = mem64[t0]
                addr @a1, g_rx_buf
                a2 = 640
                a3 = 0
                a4 = 0
                invoke recv_wait
                if r1 ~= err.OK then
                    a0 = 90
                    invoke fail_step
                end
                addr @t0, g_rx_buf
                t1:32 = mem32[t0 + drv.DrvBlkResp.status]
                if t1:32 ~= err.OK then
                    a0 = 91
                    invoke fail_step
                end
                t1:32 = mem32[t0 + drv.DrvBlkResp.gen]
                if t1:32 ~= 1 then
                    a0 = 92
                    invoke fail_step
                end
                a0 := t0
                a0 += drv.DrvBlkResp.SIZE
                addr @a1, g_blk_pat
                a2 = 512
                invoke mem.eq
                if r0 == 0 then
                    a0 = 93
                    invoke fail_step
                end

                addr @a0, msg_pass_4
                invoke log_cstr

                // ====================================================================
                // PASS 5/5: Mandatory Fault Injection (FI-A Pre-Commit Rollback + FI-B Probation Kill Recovery)
                // ====================================================================
                // FI-A: Send HO_OP_PREPARE (epoch=2) to virtio-rng v2, abort, send HO_OP_RESUME_LOCAL!
                addr @t0, g_rng_ho2
                a0 = mem64[t0]
                a1 = handover.HO_OP_PREPARE
                a2 = 2
                a3 = 0
                a4 = 0
                a5 = 0
                invoke send_ho_cmd
                if r0 ~= err.OK then
                    a0 = 100
                    invoke fail_step
                end
                addr @t0, g_rng_ho2
                a0 = mem64[t0]
                a1 = handover.HO_OP_CHECKPOINT_OK
                addr_stack @a2, frame.blob_dup
                a3 = 0
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    a0 = 101
                    invoke fail_step
                end
                // Discard unused aborted blob2
                a1 = mem64[stack + frame.blob_dup]
                if a1 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end

                // Roll back pre-cutover via HO_OP_RESUME_LOCAL!
                addr @t0, g_rng_ho2
                a0 = mem64[t0]
                a1 = handover.HO_OP_RESUME_LOCAL
                a2 = 2
                a3 = 0
                a4 = 0
                a5 = 0
                invoke send_ho_cmd
                if r0 ~= err.OK then
                    a0 = 102
                    invoke fail_step
                end
                addr @t0, g_rng_ho2
                a0 = mem64[t0]
                a1 = handover.HO_OP_READY
                a2 = 0
                a3 = 0
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    a0 = 103
                    invoke fail_step
                end

                // Prove v2 re-inited hardware and serves fresh entropy on g_rng_cli!
                a0 = drv.DRV_RNG_OP_READ
                a1 = 32
                a2 = 201
                invoke rng_send_req
                if r0 ~= err.OK then
                    a0 = 104
                    invoke fail_step
                end
                a0 = 201
                a1 = 1
                a2 = 0
                invoke rng_recv_check
                if r0 ~= err.OK then
                    a0 = 105
                    invoke fail_step
                end

                // FI-B: Kill virtio-rng v2 with SYS_PROC_KILL -> escrowed channel survives -> DEV_OP_QUIESCE_RESET -> warm respawn!
                addr @t0, g_port_h
                a0 = mem64[t0]
                addr @t1, g_rng_proc2
                a1 = mem64[t1]
                a2 = ipc.SIG_PROC_TERMINATED
                a3 = 555
                a4 = 0
                invoke drv.port_bind_sig

                a0 = sc.SYS_PROC_KILL
                addr @t0, g_rng_proc2
                a1 = mem64[t0]
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 106
                    invoke fail_step
                end

                // Wait for SIG_PROC_TERMINATED confirming v2 is dead
                a0 = sc.SYS_CLOCK_MONOTONIC
                a1 = 0
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                movi @t0, 5000000000
                a4 := r0
                a4 += t0
                a0 = sc.SYS_PORT_WAIT
                addr @t0, g_port_h
                a1 = mem64[t0]
                addr @a2, g_ev
                a3 = 1
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 107
                    invoke fail_step
                end
                addr @t0, g_port_h
                a0 = mem64[t0]
                addr @t1, g_rng_proc2
                a1 = mem64[t1]
                a2 = 0
                a3 = 555
                a4 = ipc.PORT_BIND_UNBIND
                invoke drv.port_bind_sig

                // Queue a GRNG001 request WHILE NO DRIVER PROCESS EXISTS -> MUST NOT return ERR_PEER_CLOSED!
                a0 = drv.DRV_RNG_OP_READ
                a1 = 32
                a2 = 301
                invoke rng_send_req
                if r0 ~= err.OK then
                    a0 = 108
                    invoke fail_step
                end

                // Quiesce & reset raw PCIe hardware from PID 1 supervisor
                a0 = sc.SYS_DEV_CONTROL
                addr @t0, g_pci_rng
                a1 = mem64[t0]
                a2 = devt.DEV_OP_QUIESCE_RESET
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 109
                    invoke fail_step
                end

                // Respawn virtio-rng (entry_arg = 100) on SAME escrowed channel & activate with cached RO g_rng_blob!
                addr @a0, g_rng_ho3
                addr_stack @a1, frame.ho_drv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 110
                    invoke fail_step
                end
                addr @t0, g_img_rng
                a0 = mem64[t0]
                addr @t0, g_pci_rng
                a1 = mem64[t0]
                addr @t0, g_rng_srv
                a2 = mem64[t0]
                a3 = mem64[stack + frame.ho_drv]
                a4 = drv.DRV_ENTRY_STANDBY
                invoke spawn_driver
                if r1 ~= err.OK then
                    a0 = 111
                    invoke fail_step
                end
                addr @t0, g_rng_proc3
                mem64[t0] = r0

                addr @t0, g_rng_ho3
                a0 = mem64[t0]
                a1 = handover.HO_OP_ACTIVATE
                a2 = 1
                a3 = drv.DRV_HANDOVER_BLOB_BYTES
                addr @t1, g_rng_blob
                a4 = mem64[t1]
                a5 = st.GRANT_MOVE
                invoke send_ho_cmd
                if r0 ~= err.OK then
                    a0 = 112
                    invoke fail_step
                end
                addr @t0, g_rng_ho3
                a0 = mem64[t0]
                a1 = handover.HO_OP_READY
                a2 = 0
                a3 = 0
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    a0 = 113
                    invoke fail_step
                end

                // Receive fresh hardware entropy for request seq=301 on EXACT SAME escrowed channel!
                a0 = 301
                a1 = 1
                addr @a2, g_rng_s2
                invoke rng_recv_check
                if r0 ~= err.OK then
                    a0 = 114
                    invoke fail_step
                end
                addr @a0, g_rng_s1
                addr @a1, g_rng_s2
                a2 = 32
                invoke mem.eq
                if r0 ~= 0 then
                    a0 = 115
                    invoke fail_step
                end

                addr @a0, msg_pass_5
                invoke log_cstr
                addr @a0, msg_pass_all
                invoke log_cstr
                addr @a0, msg_poff
                invoke log_cstr

                // Clean QEMU shutdown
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
