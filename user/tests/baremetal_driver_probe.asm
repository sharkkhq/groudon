// user/tests/baremetal_driver_probe.asm — Wave D2 PID-1 Bare-Metal Hardware & Live-Swap E2E Probe
// Loaded as `overseer.exe` in isolated test initrd alongside `nvme.exe`, `e1000e.exe`, `xhci.exe`.
// Proves live in QEMU on BOTH x86_64 and aarch64:
//   1. nvme.exe (Ring 3 / EL0): claims real NVMe PCIe controller (0x010802), queries capacity,
//      writes 512B pattern to LBA 1 + flushes + reads back exact match
//   2. e1000e.exe (Ring 3 / EL0): claims real Intel e1000e PCIe NIC (8086:10d3), reads exact MAC
//      52:54:00:e1:00:01, transmits real 60B Ethernet ARP frame, polls RX cleanly
//   3. xhci.exe (Ring 3 / EL0): claims real xHCI USB 3.0 controller (0x0c0330), reports max_ports > 0
//      & connected USB keyboard port, executes live NO-OP Command TRB completion on hardware rings
//   4. Live v1 -> v2 baton-pass hot-swap on ALL THREE bare-metal drivers (+ pre-commit RESUME_LOCAL
//      rollback on NVMe) with ZERO ERR_PEER_CLOSED!
//   5. Post-handover probation kill (SYS_PROC_KILL) of nvme.exe v2 -> queued GBLK001 READ while no
//      driver exists -> DEV_OP_QUIESCE_RESET -> warm respawn v3 from cached RO HandoverBlob -> exact LBA 1 match!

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

PCI_CLASS_NVME      = 0x010802
PCI_CLASS_XHCI      = 0x0c0330
PCI_VDEV_E1000E     = 0x10d38086

// GINP001 wire protocol (matching user/drivers/xhci/xhci.asm)
DRV_XHCI_MAGIC      = 0x31504E49
DRV_XHCI_OP_INFO    = 1
DRV_XHCI_OP_PING_CMD = 2

struct DrvXhciReq, layout=c
    magic:      u32
    op:         u16
    flags:      u16
    seq:        u64
end
assert DrvXhciReq.SIZE == 16

struct DrvXhciResp, layout=c
    magic:            u32
    status:           i32
    max_slots:        u16
    max_ports:        u16
    connected_ports:  u16
    last_cc:          u16
    gen:              u32
    noop_completions: u32
    seq:              u64
end
assert DrvXhciResp.SIZE == 32

region rodata, alloc, align=8
    str_nvme_exe:   byte "nvme.exe", 0
    str_e1000e_exe: byte "e1000e.exe", 0
    str_xhci_exe:   byte "xhci.exe", 0

    msg_boot:       byte "[BM-E2E] PID-1 Wave D2 bare-metal microdriver E2E probe starting\n", 0
    msg_pci_ok:     byte "[BM-E2E] discovered raw PCIe NVMe + Intel e1000e + xHCI USB 3.0\n", 0
    msg_pass_1:     byte "[BM-E2E] PASS 1/5 nvme_hw_rw_flush\n", 0
    msg_pass_2:     byte "[BM-E2E] PASS 2/5 e1000e_hw_mac_and_tx\n", 0
    msg_pass_3:     byte "[BM-E2E] PASS 3/5 xhci_hw_ports_and_noop_trb\n", 0
    msg_pass_4:     byte "[BM-E2E] PASS 4/5 live_hot_swap_nvme_e1000e_xhci\n", 0
    msg_pass_5:     byte "[BM-E2E] PASS 5/5 nvme_probation_kill_and_escrowed_recovery\n", 0
    msg_pass_all:   byte "[BM-E2E] ALL 5 WAVE-D2 BARE-METAL MICRODRIVER E2E SCENARIOS PASSED!\n", 0
    msg_poff:       byte "[BM-E2E] powering off cleanly\n", 0
    msg_fail_pfx:   byte "[BM-E2E] FAIL step=", 0
    msg_nl:         byte "\n", 0

    emit crc.rodata
end

region bss, write, nobits, align=16
    g_port_h:       reserve u64
    g_initrd_va:    reserve u64
    g_initrd_len:   reserve u64

    g_pci_nvme:     reserve u64
    g_pci_e1000e:   reserve u64
    g_pci_xhci:     reserve u64

    g_img_nvme:     reserve u64
    g_img_e1000e:   reserve u64
    g_img_xhci:     reserve u64

    g_nvme_cli:     reserve u64
    g_nvme_srv:     reserve u64
    g_nvme_ho1:     reserve u64
    g_nvme_ho2:     reserve u64
    g_nvme_ho3:     reserve u64
    g_nvme_proc1:   reserve u64
    g_nvme_proc2:   reserve u64
    g_nvme_proc3:   reserve u64
    g_nvme_blob:    reserve u64

    g_net_cli:      reserve u64
    g_net_srv:      reserve u64
    g_net_ho1:      reserve u64
    g_net_ho2:      reserve u64
    g_net_proc1:    reserve u64
    g_net_proc2:    reserve u64

    g_xhci_cli:     reserve u64
    g_xhci_srv:     reserve u64
    g_xhci_ho1:     reserve u64
    g_xhci_ho2:     reserve u64
    g_xhci_proc1:   reserve u64
    g_xhci_proc2:   reserve u64
    g_xhci_noops:   reserve u64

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

    // verify_e1000e_mac(arg0=mac_ptr) -> ret0=1 if exact 52:54:00:e1:00:01 else 0
    align 4
    verify_e1000e_mac:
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
            if t0 ~= 0xe1 then
                r0 = 0
                ret
            end
            t0 = mem8[a0 + 4]
            if t0 ~= 0x00 then
                r0 = 0
                ret
            end
            t0 = mem8[a0 + 5]
            if t0 ~= 0x01 then
                r0 = 0
                ret
            end
            r0 = 1
            ret
        end

    // send_arp_tx(arg0=seq) -> ret0=err (sends 60B ARP broadcast Ethernet frame on g_net_cli & verifies OK)
    align 4
    send_arp_tx:
        do
            let seq_s @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, align 16
                seq_s := a0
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
                a1 = 0xff
                a2 = 6
                invoke mem.set
                // Ethernet src = hardware MAC
                addr @a0, g_tx_buf
                a0 += drv.DrvNetReq.SIZE + 6
                addr @a1, g_net_mac
                a2 = 6
                invoke mem.copy
                // EtherType = 0x0806 (ARP) + minimal ARP payload
                addr @t0, g_tx_buf
                t0 += drv.DrvNetReq.SIZE
                t1 = 0x08
                mem8[t0 + 12] = t1
                t1 = 0x06
                mem8[t0 + 13] = t1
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
                    goto .done
                end

                addr @t0, g_net_cli
                a0 = mem64[t0]
                addr @a1, g_rx_buf
                a2 = 768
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
                r0 = err.OK
            .done:
            end
            ret
        end

    // nvme_read_verify_lba1(arg0=seq, arg1=exp_gen) -> ret0=err
    align 4
    nvme_read_verify_lba1:
        do
            let seq_s @ abi.s0, gen_s @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, align 16
                seq_s := a0
                gen_s := a1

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
                mem64[t0 + drv.DrvBlkReq.seq] = seq_s

                addr @t1, g_nvme_cli
                a0 = mem64[t1]
                a1 := t0
                a2 = drv.DrvBlkReq.SIZE
                a3 = 0
                a4 = 0
                invoke drv.chan_send_msg
                if r0 ~= err.OK then
                    goto .done
                end

                addr @t0, g_nvme_cli
                a0 = mem64[t0]
                addr @a1, g_rx_buf
                a2 = 640
                a3 = 0
                a4 = 0
                invoke recv_wait
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end

                addr @t0, g_rx_buf
                t1:32 = mem32[t0 + drv.DrvBlkResp.status]
                if t1:32 ~= err.OK then
                    r0 = err.ERR_IO
                    goto .done
                end
                t1:32 = mem32[t0 + drv.DrvBlkResp.out_bytes]
                if t1:32 ~= 512 then
                    r0 = err.ERR_RANGE
                    goto .done
                end
                if gen_s ~= 0 then
                    t1:32 = mem32[t0 + drv.DrvBlkResp.gen]
                    if t1:32 ~= gen_s:32 then
                        r0 = err.ERR_INVAL
                        goto .done
                    end
                end
                a0 := t0
                a0 += drv.DrvBlkResp.SIZE
                addr @a1, g_blk_pat
                a2 = 512
                invoke mem.eq
                if r0 == 0 then
                    r0 = err.ERR_IO
                    goto .done
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    // xhci_req(arg0=op, arg1=seq) -> ret0=err (response left in g_rx_buf)
    align 4
    xhci_req:
        do
            let op_s @ abi.s0, seq_s @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, align 16
                op_s := a0
                seq_s := a1

                addr @t0, g_tx_buf
                movi @t1, DRV_XHCI_MAGIC
                mem32[t0 + DrvXhciReq.magic] = t1:32
                mem16[t0 + DrvXhciReq.op] = op_s
                t1 = 0
                mem16[t0 + DrvXhciReq.flags] = t1
                mem64[t0 + DrvXhciReq.seq] = seq_s

                addr @t1, g_xhci_cli
                a0 = mem64[t1]
                a1 := t0
                a2 = DrvXhciReq.SIZE
                a3 = 0
                a4 = 0
                invoke drv.chan_send_msg
                if r0 ~= err.OK then
                    goto .done
                end

                addr @t0, g_xhci_cli
                a0 = mem64[t0]
                addr @a1, g_rx_buf
                a2 = 64
                a3 = 0
                a4 = 0
                invoke recv_wait
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end

                addr @t0, g_rx_buf
                t1:32 = mem32[t0 + DrvXhciResp.magic]
                movi @a0, DRV_XHCI_MAGIC
                if t1:32 ~= a0:32 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                t1:32 = mem32[t0 + DrvXhciResp.status]
                if t1:32 ~= err.OK then
                    r0 = err.ERR_IO
                    goto .done
                end
                t1 = mem64[t0 + DrvXhciResp.seq]
                if t1 ~= seq_s then
                    r0 = err.ERR_INVAL
                    goto .done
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
            let i_s @ abi.s0, h_s @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, locals(ho_drv: u64, blob_tmp: u64, aux_v: u64), align 16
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

                // ---- 0. Discover real QEMU PCIe NVMe, e1000e, and xHCI via DEV_KIND_PCI_RAW ----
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
                        a0:32 = mem32[t0 + devt.DevInfo.aux0]       // class_rev
                        a0 >>= 8                                    // 24-bit PCI class code
                        a1:32 = mem32[t0 + devt.DevInfo.vendor_dev]

                        movi @t1, PCI_CLASS_NVME
                        if a0 == t1 then
                            addr @t0, g_pci_nvme
                            mem64[t0] = h_s
                            h_s = 0
                        else
                            movi @t1, PCI_CLASS_XHCI
                            if a0 == t1 then
                                addr @t0, g_pci_xhci
                                mem64[t0] = h_s
                                h_s = 0
                            else
                                movi @t1, PCI_VDEV_E1000E
                                if a1:32 == t1:32 then
                                    addr @t0, g_pci_e1000e
                                    mem64[t0] = h_s
                                    h_s = 0
                                end
                            end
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

                addr @t0, g_pci_nvme
                t0 = mem64[t0]
                if t0 == 0 then
                    a0 = 2
                    invoke fail_step
                end
                addr @t0, g_pci_e1000e
                t0 = mem64[t0]
                if t0 == 0 then
                    a0 = 3
                    invoke fail_step
                end
                addr @t0, g_pci_xhci
                t0 = mem64[t0]
                if t0 == 0 then
                    a0 = 4
                    invoke fail_step
                end
                addr @a0, msg_pci_ok
                invoke log_cstr

                // Load all 3 standalone microdriver EXE1 images from GRD1 initrd
                addr @a0, str_nvme_exe
                invoke load_initrd_exe
                if r0 == 0 then
                    a0 = 5
                    invoke fail_step
                end
                addr @t0, g_img_nvme
                mem64[t0] = r0

                addr @a0, str_e1000e_exe
                invoke load_initrd_exe
                if r0 == 0 then
                    a0 = 6
                    invoke fail_step
                end
                addr @t0, g_img_e1000e
                mem64[t0] = r0

                addr @a0, str_xhci_exe
                invoke load_initrd_exe
                if r0 == 0 then
                    a0 = 7
                    invoke fail_step
                end
                addr @t0, g_img_xhci
                mem64[t0] = r0

                // ====================================================================
                // PASS 1/5: Real Bare-Metal NVMe Microdriver (GBLK001)
                // ====================================================================
                addr @a0, g_nvme_cli
                addr @a1, g_nvme_srv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 10
                    invoke fail_step
                end
                addr @a0, g_nvme_ho1
                addr_stack @a1, frame.ho_drv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 11
                    invoke fail_step
                end

                addr @t0, g_img_nvme
                a0 = mem64[t0]
                addr @t0, g_pci_nvme
                a1 = mem64[t0]
                addr @t0, g_nvme_srv
                a2 = mem64[t0]
                a3 = mem64[stack + frame.ho_drv]
                a4 = 0
                invoke spawn_driver
                if r1 ~= err.OK then
                    a0 = 12
                    invoke fail_step
                end
                addr @t0, g_nvme_proc1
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
                addr @t1, g_nvme_cli
                a0 = mem64[t1]
                a1 := t0
                a2 = drv.DrvBlkReq.SIZE
                a3 = 0
                a4 = 0
                invoke drv.chan_send_msg
                if r0 ~= err.OK then
                    a0 = 13
                    invoke fail_step
                end
                addr @t0, g_nvme_cli
                a0 = mem64[t0]
                addr @a1, g_rx_buf
                a2 = 640
                a3 = 0
                a4 = 0
                invoke recv_wait
                if r1 ~= err.OK then
                    a0 = 14
                    invoke fail_step
                end
                addr @t0, g_rx_buf
                t1:32 = mem32[t0 + drv.DrvBlkResp.status]
                if t1:32 ~= err.OK then
                    a0 = 15
                    invoke fail_step
                end
                t1 = mem64[t0 + drv.DrvBlkResp.cap_sectors]
                if t1 <u 16 then
                    a0 = 16
                    invoke fail_step
                end

                // Build deterministic 512B pattern ((i * 17) ^ 0x5A) & 0xFF & write to LBA 1
                addr @t0, g_blk_pat
                t1 = 17
                a1 = 0x5a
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

                addr @t1, g_nvme_cli
                a0 = mem64[t1]
                addr @a1, g_tx_buf
                a2 = drv.DrvBlkReq.SIZE + 512
                a3 = 0
                a4 = 0
                invoke drv.chan_send_msg
                if r0 ~= err.OK then
                    a0 = 17
                    invoke fail_step
                end
                addr @t0, g_nvme_cli
                a0 = mem64[t0]
                addr @a1, g_rx_buf
                a2 = 640
                a3 = 0
                a4 = 0
                invoke recv_wait
                if r1 ~= err.OK then
                    a0 = 18
                    invoke fail_step
                end
                addr @t0, g_rx_buf
                t1:32 = mem32[t0 + drv.DrvBlkResp.status]
                if t1:32 ~= err.OK then
                    a0 = 19
                    invoke fail_step
                end

                // Flush NVMe namespace
                addr @t0, g_tx_buf
                t1 = drv.DRV_BLK_OP_FLUSH
                mem16[t0 + drv.DrvBlkReq.op] = t1
                t1 = 12
                mem64[t0 + drv.DrvBlkReq.seq] = t1
                addr @t1, g_nvme_cli
                a0 = mem64[t1]
                a1 := t0
                a2 = drv.DrvBlkReq.SIZE
                a3 = 0
                a4 = 0
                invoke drv.chan_send_msg
                if r0 ~= err.OK then
                    a0 = 20
                    invoke fail_step
                end
                addr @t0, g_nvme_cli
                a0 = mem64[t0]
                addr @a1, g_rx_buf
                a2 = 640
                a3 = 0
                a4 = 0
                invoke recv_wait
                if r1 ~= err.OK then
                    a0 = 21
                    invoke fail_step
                end
                addr @t0, g_rx_buf
                t1:32 = mem32[t0 + drv.DrvBlkResp.status]
                if t1:32 ~= err.OK then
                    a0 = 22
                    invoke fail_step
                end

                // Read LBA 1 back & verify exact 512B match
                a0 = 13
                a1 = 0
                invoke nvme_read_verify_lba1
                if r0 ~= err.OK then
                    a0 = 23
                    invoke fail_step
                end

                addr @a0, msg_pass_1
                invoke log_cstr

                // ====================================================================
                // PASS 2/5: Real Bare-Metal Intel e1000e Microdriver (GNET001)
                // ====================================================================
                addr @a0, g_net_cli
                addr @a1, g_net_srv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 30
                    invoke fail_step
                end
                addr @a0, g_net_ho1
                addr_stack @a1, frame.ho_drv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 31
                    invoke fail_step
                end

                addr @t0, g_img_e1000e
                a0 = mem64[t0]
                addr @t0, g_pci_e1000e
                a1 = mem64[t0]
                addr @t0, g_net_srv
                a2 = mem64[t0]
                a3 = mem64[stack + frame.ho_drv]
                a4 = 0
                invoke spawn_driver
                if r1 ~= err.OK then
                    a0 = 32
                    invoke fail_step
                end
                addr @t0, g_net_proc1
                mem64[t0] = r0

                // Query INFO -> verify exact MAC 52:54:00:e1:00:01 & link_up == 1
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
                    a0 = 33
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
                    a0 = 34
                    invoke fail_step
                end
                addr @t0, g_rx_buf
                t1:32 = mem32[t0 + drv.DrvNetResp.status]
                if t1:32 ~= err.OK then
                    a0 = 35
                    invoke fail_step
                end
                t1 = mem16[t0 + drv.DrvNetResp.link_up]
                if t1 ~= 1 then
                    a0 = 36
                    invoke fail_step
                end
                addr @a0, g_net_mac
                a1 := t0
                a1 += drv.DrvNetResp.mac
                a2 = 6
                invoke mem.copy
                addr @a0, g_net_mac
                invoke verify_e1000e_mac
                if r0 == 0 then
                    a0 = 37
                    invoke fail_step
                end

                // Transmit real 60B Ethernet ARP frame through e1000e TX ring
                a0 = 21
                invoke send_arp_tx
                if r0 ~= err.OK then
                    a0 = 38
                    invoke fail_step
                end

                // Test RX_POLL cleanly (returns OK or ERR_AGAIN)
                addr @t0, g_tx_buf
                movi @t1, drv.DRV_NET_MAGIC
                mem32[t0 + drv.DrvNetReq.magic] = t1:32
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
                    a0 = 39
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
                    a0 = 40
                    invoke fail_step
                end

                addr @a0, msg_pass_2
                invoke log_cstr

                // ====================================================================
                // PASS 3/5: Real Bare-Metal xHCI USB 3.0 Microdriver (GINP001)
                // ====================================================================
                addr @a0, g_xhci_cli
                addr @a1, g_xhci_srv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 50
                    invoke fail_step
                end
                addr @a0, g_xhci_ho1
                addr_stack @a1, frame.ho_drv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 51
                    invoke fail_step
                end

                addr @t0, g_img_xhci
                a0 = mem64[t0]
                addr @t0, g_pci_xhci
                a1 = mem64[t0]
                addr @t0, g_xhci_srv
                a2 = mem64[t0]
                a3 = mem64[stack + frame.ho_drv]
                a4 = 0
                invoke spawn_driver
                if r1 ~= err.OK then
                    a0 = 52
                    invoke fail_step
                end
                addr @t0, g_xhci_proc1
                mem64[t0] = r0

                // Query INFO -> verify max_slots > 0, max_ports > 0, connected_ports >= 1 (usb-kbd), last_cc == 1
                a0 = DRV_XHCI_OP_INFO
                a1 = 30
                invoke xhci_req
                if r0 ~= err.OK then
                    a0 = 53
                    invoke fail_step
                end
                addr @t0, g_rx_buf
                t1 = mem16[t0 + DrvXhciResp.max_slots]
                if t1 == 0 then
                    a0 = 54
                    invoke fail_step
                end
                t1 = mem16[t0 + DrvXhciResp.max_ports]
                if t1 == 0 then
                    a0 = 55
                    invoke fail_step
                end
                t1 = mem16[t0 + DrvXhciResp.connected_ports]
                if t1 == 0 then
                    a0 = 56
                    invoke fail_step
                end
                t1 = mem16[t0 + DrvXhciResp.last_cc]
                if t1 ~= 1 then
                    a0 = 57
                    invoke fail_step
                end
                t1:32 = mem32[t0 + DrvXhciResp.noop_completions]
                if t1 == 0 then
                    a0 = 58
                    invoke fail_step
                end
                addr @a0, g_xhci_noops
                mem64[a0] = t1

                // Execute live xHCI NO-OP Command TRB via OP_PING_CMD & verify completion count increments!
                a0 = DRV_XHCI_OP_PING_CMD
                a1 = 31
                invoke xhci_req
                if r0 ~= err.OK then
                    a0 = 59
                    invoke fail_step
                end
                addr @t0, g_rx_buf
                t1 = mem16[t0 + DrvXhciResp.last_cc]
                if t1 ~= 1 then
                    a0 = 60
                    invoke fail_step
                end
                t1:32 = mem32[t0 + DrvXhciResp.noop_completions]
                addr @a0, g_xhci_noops
                a1 = mem64[a0]
                if t1 <=u a1 then
                    a0 = 61
                    invoke fail_step
                end
                mem64[a0] = t1

                addr @a0, msg_pass_3
                invoke log_cstr

                // ====================================================================
                // PASS 4/5: Live Hot-Swap on ALL THREE Bare-Metal Drivers (nvme + e1000e + xhci)
                // ====================================================================

                // 4a-pre. Pre-commit abort -> HO_OP_RESUME_LOCAL rollback test on NVMe v1!
                addr @t0, g_nvme_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_PREPARE
                a2 = 1
                a3 = 0
                a4 = 0
                a5 = 0
                invoke send_ho_cmd
                if r0 ~= err.OK then
                    a0 = 65
                    invoke fail_step
                end
                addr @t0, g_nvme_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_CHECKPOINT_OK
                addr_stack @a2, frame.blob_tmp
                a3 = 0
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    a0 = 66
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
                addr @t0, g_nvme_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_RESUME_LOCAL
                a2 = 1
                a3 = 0
                a4 = 0
                a5 = 0
                invoke send_ho_cmd
                if r0 ~= err.OK then
                    a0 = 67
                    invoke fail_step
                end
                addr @t0, g_nvme_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_READY
                a2 = 0
                a3 = 0
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    a0 = 68
                    invoke fail_step
                end
                a0 = 14
                a1 = 0
                invoke nvme_read_verify_lba1
                if r0 ~= err.OK then
                    a0 = 69
                    invoke fail_step
                end

                // 4a. Live baton-pass hot-swap on NVMe (v1 -> v2, retaining cached RO blob for PASS 5!)
                addr @t0, g_nvme_ho1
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
                addr @t0, g_nvme_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_CHECKPOINT_OK
                addr @a2, g_nvme_blob
                a3 = 0
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    a0 = 71
                    invoke fail_step
                end
                addr @t0, g_nvme_blob
                t0 = mem64[t0]
                if t0 == 0 then
                    a0 = 72
                    invoke fail_step
                end

                // Duplicate cached RO HandoverBlob so supervisor keeps copy for PASS 5!
                a0 = sc.SYS_HANDLE_DUP
                addr @t0, g_nvme_blob
                a1 = mem64[t0]
                movi @a2, typ.RIGHT_ALL
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 73
                    invoke fail_step
                end
                mem64[stack + frame.blob_tmp] = r0

                addr @a0, g_nvme_ho2
                addr_stack @a1, frame.ho_drv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 74
                    invoke fail_step
                end
                addr @t0, g_img_nvme
                a0 = mem64[t0]
                addr @t0, g_pci_nvme
                a1 = mem64[t0]
                addr @t0, g_nvme_srv
                a2 = mem64[t0]
                a3 = mem64[stack + frame.ho_drv]
                a4 = drv.DRV_ENTRY_STANDBY
                invoke spawn_driver
                if r1 ~= err.OK then
                    a0 = 75
                    invoke fail_step
                end
                addr @t0, g_nvme_proc2
                mem64[t0] = r0

                addr @t0, g_nvme_ho2
                a0 = mem64[t0]
                a1 = handover.HO_OP_ACTIVATE
                a2 = 1
                a3 = drv.DRV_HANDOVER_BLOB_BYTES
                a4 = mem64[stack + frame.blob_tmp]
                a5 = st.GRANT_MOVE
                invoke send_ho_cmd
                if r0 ~= err.OK then
                    a0 = 76
                    invoke fail_step
                end
                addr @t0, g_nvme_ho2
                a0 = mem64[t0]
                a1 = handover.HO_OP_READY
                a2 = 0
                a3 = 0
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    a0 = 77
                    invoke fail_step
                end

                // Verify probation PING/PONG on nvme v2 & retire v1
                addr @t0, g_nvme_ho2
                a0 = mem64[t0]
                a1 = handover.HO_OP_PING
                a2 = 1
                movi @a3, 0x1234abcd
                a4 = 0
                a5 = 0
                invoke send_ho_cmd
                addr @t0, g_nvme_ho2
                a0 = mem64[t0]
                a1 = handover.HO_OP_PONG
                a2 = 0
                addr_stack @a3, frame.aux_v
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    a0 = 78
                    invoke fail_step
                end
                t0 = mem64[stack + frame.aux_v]
                movi @t1, 0x1234abcd
                if t0 ~= t1 then
                    a0 = 79
                    invoke fail_step
                end

                addr @t0, g_nvme_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_RETIRE
                a2 = 1
                a3 = 0
                a4 = 0
                a5 = 0
                invoke send_ho_cmd

                // Verify LBA 1 persists through nvme v2 (gen == 1)!
                a0 = 15
                a1 = 1
                invoke nvme_read_verify_lba1
                if r0 ~= err.OK then
                    a0 = 80
                    invoke fail_step
                end

                // 4b. Live baton-pass hot-swap on Intel e1000e (v1 -> v2)
                addr @t0, g_net_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_PREPARE
                a2 = 1
                a3 = 0
                a4 = 0
                a5 = 0
                invoke send_ho_cmd
                if r0 ~= err.OK then
                    a0 = 81
                    invoke fail_step
                end
                addr @t0, g_net_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_CHECKPOINT_OK
                addr_stack @a2, frame.blob_tmp
                a3 = 0
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    a0 = 82
                    invoke fail_step
                end

                addr @a0, g_net_ho2
                addr_stack @a1, frame.ho_drv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 83
                    invoke fail_step
                end
                addr @t0, g_img_e1000e
                a0 = mem64[t0]
                addr @t0, g_pci_e1000e
                a1 = mem64[t0]
                addr @t0, g_net_srv
                a2 = mem64[t0]
                a3 = mem64[stack + frame.ho_drv]
                a4 = drv.DRV_ENTRY_STANDBY
                invoke spawn_driver
                if r1 ~= err.OK then
                    a0 = 84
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
                    a0 = 85
                    invoke fail_step
                end
                addr @t0, g_net_ho2
                a0 = mem64[t0]
                a1 = handover.HO_OP_READY
                a2 = 0
                a3 = 0
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    a0 = 86
                    invoke fail_step
                end

                addr @t0, g_net_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_RETIRE
                a2 = 1
                a3 = 0
                a4 = 0
                a5 = 0
                invoke send_ho_cmd

                // Verify e1000e v2 serves INFO (gen==1, exact MAC) & TX on same channel!
                addr @t0, g_tx_buf
                movi @t1, drv.DRV_NET_MAGIC
                mem32[t0 + drv.DrvNetReq.magic] = t1:32
                t1 = drv.DRV_NET_OP_INFO
                mem16[t0 + drv.DrvNetReq.op] = t1
                t1 = 0
                mem16[t0 + drv.DrvNetReq.frame_len] = t1
                t1 = 23
                mem64[t0 + drv.DrvNetReq.seq] = t1
                addr @t1, g_net_cli
                a0 = mem64[t1]
                a1 := t0
                a2 = drv.DrvNetReq.SIZE
                a3 = 0
                a4 = 0
                invoke drv.chan_send_msg
                if r0 ~= err.OK then
                    a0 = 87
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
                    a0 = 88
                    invoke fail_step
                end
                addr @t0, g_rx_buf
                t1:32 = mem32[t0 + drv.DrvNetResp.reserved]
                if t1:32 ~= 1 then
                    a0 = 89
                    invoke fail_step
                end
                a0 := t0
                a0 += drv.DrvNetResp.mac
                invoke verify_e1000e_mac
                if r0 == 0 then
                    a0 = 90
                    invoke fail_step
                end
                a0 = 24
                invoke send_arp_tx
                if r0 ~= err.OK then
                    a0 = 91
                    invoke fail_step
                end

                // 4c. Live baton-pass hot-swap on xHCI USB 3.0 (v1 -> v2)
                addr @t0, g_xhci_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_PREPARE
                a2 = 1
                a3 = 0
                a4 = 0
                a5 = 0
                invoke send_ho_cmd
                if r0 ~= err.OK then
                    a0 = 92
                    invoke fail_step
                end
                addr @t0, g_xhci_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_CHECKPOINT_OK
                addr_stack @a2, frame.blob_tmp
                a3 = 0
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    a0 = 93
                    invoke fail_step
                end

                addr @a0, g_xhci_ho2
                addr_stack @a1, frame.ho_drv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 94
                    invoke fail_step
                end
                addr @t0, g_img_xhci
                a0 = mem64[t0]
                addr @t0, g_pci_xhci
                a1 = mem64[t0]
                addr @t0, g_xhci_srv
                a2 = mem64[t0]
                a3 = mem64[stack + frame.ho_drv]
                a4 = drv.DRV_ENTRY_STANDBY
                invoke spawn_driver
                if r1 ~= err.OK then
                    a0 = 95
                    invoke fail_step
                end
                addr @t0, g_xhci_proc2
                mem64[t0] = r0

                addr @t0, g_xhci_ho2
                a0 = mem64[t0]
                a1 = handover.HO_OP_ACTIVATE
                a2 = 1
                a3 = drv.DRV_HANDOVER_BLOB_BYTES
                a4 = mem64[stack + frame.blob_tmp]
                a5 = st.GRANT_MOVE
                invoke send_ho_cmd
                if r0 ~= err.OK then
                    a0 = 96
                    invoke fail_step
                end
                addr @t0, g_xhci_ho2
                a0 = mem64[t0]
                a1 = handover.HO_OP_READY
                a2 = 0
                a3 = 0
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    a0 = 97
                    invoke fail_step
                end

                addr @t0, g_xhci_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_RETIRE
                a2 = 1
                a3 = 0
                a4 = 0
                a5 = 0
                invoke send_ho_cmd

                // Verify xHCI v2 executes live NO-OP Command TRB with preserved+incremented count & gen==1!
                a0 = DRV_XHCI_OP_PING_CMD
                a1 = 32
                invoke xhci_req
                if r0 ~= err.OK then
                    a0 = 98
                    invoke fail_step
                end
                addr @t0, g_rx_buf
                t1:32 = mem32[t0 + DrvXhciResp.gen]
                if t1:32 ~= 1 then
                    a0 = 99
                    invoke fail_step
                end
                t1 = mem16[t0 + DrvXhciResp.last_cc]
                if t1 ~= 1 then
                    a0 = 100
                    invoke fail_step
                end
                t1 = mem16[t0 + DrvXhciResp.connected_ports]
                if t1 == 0 then
                    a0 = 101
                    invoke fail_step
                end
                t1:32 = mem32[t0 + DrvXhciResp.noop_completions]
                addr @a0, g_xhci_noops
                a1 = mem64[a0]
                if t1 <=u a1 then
                    a0 = 102
                    invoke fail_step
                end

                addr @a0, msg_pass_4
                invoke log_cstr

                // ====================================================================
                // PASS 5/5: Post-Handover Probation Kill (NVMe v2) & Escrowed Recovery (v3)
                // ====================================================================
                addr @t0, g_port_h
                a0 = mem64[t0]
                addr @t1, g_nvme_proc2
                a1 = mem64[t1]
                a2 = ipc.SIG_PROC_TERMINATED
                a3 = 555
                a4 = 0
                invoke drv.port_bind_sig

                a0 = sc.SYS_PROC_KILL
                addr @t0, g_nvme_proc2
                a1 = mem64[t0]
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 105
                    invoke fail_step
                end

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
                    a0 = 106
                    invoke fail_step
                end
                addr @t0, g_port_h
                a0 = mem64[t0]
                addr @t1, g_nvme_proc2
                a1 = mem64[t1]
                a2 = 0
                a3 = 555
                a4 = ipc.PORT_BIND_UNBIND
                invoke drv.port_bind_sig

                // Queue GBLK001 READ (LBA 1, seq=301) WHILE NO NVMe DRIVER PROCESS EXISTS -> ZERO ERR_PEER_CLOSED!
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
                movi @t1, 301
                mem64[t0 + drv.DrvBlkReq.seq] = t1
                addr @t1, g_nvme_cli
                a0 = mem64[t1]
                a1 := t0
                a2 = drv.DrvBlkReq.SIZE
                a3 = 0
                a4 = 0
                invoke drv.chan_send_msg
                if r0 ~= err.OK then
                    a0 = 107
                    invoke fail_step
                end

                // Reset raw PCIe NVMe controller via DEV_OP_QUIESCE_RESET
                a0 = sc.SYS_DEV_CONTROL
                addr @t0, g_pci_nvme
                a1 = mem64[t0]
                a2 = devt.DEV_OP_QUIESCE_RESET
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 108
                    invoke fail_step
                end

                // Respawn nvme.exe v3 (standby) on SAME escrowed channel & activate with cached RO g_nvme_blob!
                addr @a0, g_nvme_ho3
                addr_stack @a1, frame.ho_drv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 109
                    invoke fail_step
                end
                addr @t0, g_img_nvme
                a0 = mem64[t0]
                addr @t0, g_pci_nvme
                a1 = mem64[t0]
                addr @t0, g_nvme_srv
                a2 = mem64[t0]
                a3 = mem64[stack + frame.ho_drv]
                a4 = drv.DRV_ENTRY_STANDBY
                invoke spawn_driver
                if r1 ~= err.OK then
                    a0 = 110
                    invoke fail_step
                end
                addr @t0, g_nvme_proc3
                mem64[t0] = r0

                addr @t0, g_nvme_ho3
                a0 = mem64[t0]
                a1 = handover.HO_OP_ACTIVATE
                a2 = 1
                a3 = drv.DRV_HANDOVER_BLOB_BYTES
                addr @t1, g_nvme_blob
                a4 = mem64[t1]
                a5 = st.GRANT_MOVE
                invoke send_ho_cmd
                if r0 ~= err.OK then
                    a0 = 111
                    invoke fail_step
                end
                addr @t0, g_nvme_ho3
                a0 = mem64[t0]
                a1 = handover.HO_OP_READY
                a2 = 0
                a3 = 0
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    a0 = 112
                    invoke fail_step
                end

                // Receive the queued LBA 1 READ reply (seq=301) from nvme v3 on EXACT SAME escrowed channel!
                addr @t0, g_nvme_cli
                a0 = mem64[t0]
                addr @a1, g_rx_buf
                a2 = 640
                a3 = 0
                a4 = 0
                invoke recv_wait
                if r1 ~= err.OK then
                    a0 = 113
                    invoke fail_step
                end
                addr @t0, g_rx_buf
                t1:32 = mem32[t0 + drv.DrvBlkResp.status]
                if t1:32 ~= err.OK then
                    a0 = 114
                    invoke fail_step
                end
                t1 = mem64[t0 + drv.DrvBlkResp.seq]
                movi @a0, 301
                if t1 ~= a0 then
                    a0 = 115
                    invoke fail_step
                end
                t1:32 = mem32[t0 + drv.DrvBlkResp.gen]
                if t1:32 ~= 1 then
                    a0 = 116
                    invoke fail_step
                end
                t1:32 = mem32[t0 + drv.DrvBlkResp.out_bytes]
                if t1:32 ~= 512 then
                    a0 = 117
                    invoke fail_step
                end
                a0 := t0
                a0 += drv.DrvBlkResp.SIZE
                addr @a1, g_blk_pat
                a2 = 512
                invoke mem.eq
                if r0 == 0 then
                    a0 = 118
                    invoke fail_step
                end

                addr @a0, msg_pass_5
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
