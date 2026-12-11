// user/tests/fullstack_driver_swap_probe.asm — Wave D3C Full-Stack Bare-Metal Driver Swap E2E Probe
// Loaded as `overseer.exe` in an isolated test initrd alongside production `nvme.exe`, `e1000e.exe`,
// `storage.exe`, and `network.exe`.
//
// Proves live in QEMU on BOTH x86_64 and aarch64:
//   1. Full-Stack Boot:
//      - GeodeFS `storage.exe` (entry_arg=0) mounted over `GBLK001` -> `nvme.exe v1` (real PCIe NVMe 0x010802)
//        verifies `get_volume_info` + reads pre-seeded `/Home/before.txt` ("before-driver-swap")
//      - TCP/IP `network.exe` (entry_arg=0) running over `GNET001` -> `e1000e.exe v1` (real PCIe 8086:10d3)
//        verifies `NETD_OP_STATUS` returns exact MAC `52:54:00:d3:00:01` and `link_up == 1`
//   2. Live On-the-Fly `nvme.exe` Hot-Swap (v1 -> v2) underneath continuously mounted `storage.exe`:
//      - 2-phase RHO1 baton-pass (`PREPARE` -> standby `v2` `ACTIVATE` -> `READY` -> `PING`/`PONG` -> `RETIRE v1`)
//      - Through the exact same `storage.exe` channel: writes `/Home/after_swap.txt` ("written-after-nvme-hotswap"),
//        flushes volume, and reads back both `/Home/before.txt` and `/Home/after_swap.txt`
//   3. Mandatory Fault Injection — Probation Kill (`SYS_PROC_KILL`) of `nvme.exe v2` underneath running `storage.exe`:
//      - Supervisor retains escrowed `GBLK001` server handle + cached RO HandoverBlob (`storage.exe` never sees ERR_PEER_CLOSED)
//      - Runs `DEV_OP_QUIESCE_RESET`, respawns `nvme.exe v3` (standby) + `ACTIVATE` with cached blob -> `READY`
//      - Through the exact same `storage.exe` channel: writes `/Home/after_crash.txt` ("survived-driver-probation-kill"),
//        flushes volume, and reads back all 3 files
//   4. Live On-the-Fly `e1000e.exe` Hot-Swap (v1 -> v2) underneath continuously alive `network.exe`:
//      - 2-phase RHO1 baton-pass over escrowed `GNET001`
//      - Queries `NETD_OP_STATUS` through the exact same `network.exe` channel; verifies MAC `52:54:00:d3:00:01`,
//        `link_up == 1`, and zero `ERR_PEER_CLOSED`
//   5. Clean GeodeFS Unmount (`storage.unmount_volume`), clean service/driver retirement, and power-off.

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
import "user/lib/network_messages.asm" as pnet
import "user/lib/storage.asm" as storage
import "user/gfs/protocol/storage_protocol.asm" as proto

if_arch x86
    bits 64
end

export _start

H_SELF_PROC             = (1 << 16) | 0
H_SELF_SPACE            = (1 << 16) | 1
H_ROOT_JOB              = (1 << 16) | 2
H_CONSOLE               = (1 << 16) | 4
H_INITRD                = (1 << 16) | 5

PCI_CLASS_NVME          = 0x010802
PCI_VDEV_E1000E         = 0x10d38086

SERVICE_STACK_BYTES     = 65536
WAIT_TIMEOUT_NS         = 5000000000
MIN_VOLUME_BYTES        = 4194304

PATH_BEFORE_LEN         = 16
VAL_BEFORE_LEN          = 18
PATH_AFTER_SWAP_LEN     = 20
VAL_AFTER_SWAP_LEN      = 26
PATH_AFTER_CRASH_LEN    = 21
VAL_AFTER_CRASH_LEN     = 30

// ============================================================================
// Read-Only Data (W^X SEG_RO)
// ============================================================================

region rodata, alloc, align=8
    str_nvme_exe:       byte "nvme.exe", 0
    str_e1000e_exe:     byte "e1000e.exe", 0
    str_storage_exe:    byte "storage.exe", 0
    str_network_exe:    byte "network.exe", 0

    str_path_before:    byte "/Home/before.txt", 0
    str_val_before:     byte "before-driver-swap", 0
    str_path_swap:      byte "/Home/after_swap.txt", 0
    str_val_swap:       byte "written-after-nvme-hotswap", 0
    str_path_crash:     byte "/Home/after_crash.txt", 0
    str_val_crash:      byte "survived-driver-probation-kill", 0

    msg_boot:           byte "[FS-DRV] PID-1 Wave D3C full-stack driver-swap E2E probe starting\n", 0
    msg_pci_ok:         byte "[FS-DRV] discovered raw PCIe NVMe + Intel e1000e\n", 0
    msg_pass_1:         byte "[FS-DRV] PASS 1/5 fullstack_geodefs_over_nvme_and_netd_over_e1000e\n", 0
    msg_pass_2:         byte "[FS-DRV] PASS 2/5 live_nvme_hotswap_under_mounted_geodefs\n", 0
    msg_pass_3:         byte "[FS-DRV] PASS 3/5 nvme_probation_kill_recovery_under_mounted_geodefs\n", 0
    msg_pass_4:         byte "[FS-DRV] PASS 4/5 live_e1000e_hotswap_under_running_network\n", 0
    msg_pass_5:         byte "[FS-DRV] PASS 5/5 clean_unmount_and_teardown\n", 0
    msg_pass_all:       byte "[FS-DRV] ALL 5 WAVE-D3C FULL-STACK DRIVER-SWAP SCENARIOS PASSED!\n", 0
    msg_poff:           byte "[FS-DRV] powering off cleanly\n", 0
    msg_fail_pfx:       byte "[FS-DRV] FAIL step=", 0
    msg_nl:             byte "\n", 0

    emit crc.rodata
end

// ============================================================================
// BSS State (Zero-Initialized, W^X SEG_RW)
// ============================================================================

region bss, write, nobits, align=16
    g_port_h:           reserve u64
    g_stor_port:        reserve u64
    g_initrd_va:        reserve u64
    g_initrd_len:       reserve u64

    g_pci_nvme:         reserve u64
    g_pci_e1000e:       reserve u64

    g_img_nvme:         reserve u64
    g_img_e1000e:       reserve u64
    g_img_storage:      reserve u64
    g_img_network:      reserve u64

    // NVMe microdriver + GeodeFS storage.exe handles
    g_nvme_srv:         reserve u64
    g_nvme_ho1:         reserve u64
    g_nvme_ho2:         reserve u64
    g_nvme_ho3:         reserve u64
    g_nvme_proc1:       reserve u64
    g_nvme_proc2:       reserve u64
    g_nvme_proc3:       reserve u64
    g_nvme_blob:        reserve u64

    g_stor_cli:         reserve u64
    g_stor_proc:        reserve u64

    // Intel e1000e microdriver + TCP/IP network.exe handles
    g_net_srv:          reserve u64
    g_net_ho1:          reserve u64
    g_net_ho2:          reserve u64
    g_net_proc1:        reserve u64
    g_net_proc2:        reserve u64

    g_netd_cli:         reserve u64
    g_netd_ho:          reserve u64
    g_netd_proc:        reserve u64

    // Reusable IPC & protocol scratch buffers
    g_tx_buf:           reserve u8[128]
    g_rx_buf:           reserve u8[128]
    g_rx_h:             reserve u64[8]
    g_file_buf:         reserve u8[128]
    g_vol_info:         reserve u8[proto.VolumeInfo.SIZE]
    g_obj_info:         reserve u8[proto.ObjectInfo.SIZE]
    g_ev:               reserve u8[ipc.PortEvent.SIZE]
    g_dinfo:            reserve u8[devt.DevInfo.SIZE]
    g_num_buf:          reserve u8[32]
end

// ============================================================================
// Machine-Checked Contracts (--no-simd, dual-arch)
// ============================================================================

contract log_cstr
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 64
    stack_net 0
end

contract fail_step
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract ensure_initrd
    inputs    none
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 192
    stack_net 0
end

contract load_initrd_exe
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 320
    stack_net 0
end

contract make_chan_pair
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 96
    stack_net 0
end

contract recv_wait
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

contract wait_proc_exit
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract spawn_driver
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 384
    stack_net 0
end

contract spawn_service
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 384
    stack_net 0
end

contract send_ho_cmd
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

contract wait_ho_reply
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 320
    stack_net 0
end

contract ping_driver_ready
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 448
    stack_net 0
end

contract verify_expected_mac
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.ret0, abi.t0, flags
    stack_max 0
    stack_net 0
end

contract verify_netd_status
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 384
    stack_net 0
end

contract verify_geodefs_file
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 6656
    stack_net 0
end

// ============================================================================
// Implementation (W^X SEG_RX)
// ============================================================================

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

    // fail_step(arg0=step_num) -> logs failure step and powers off cleanly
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
                movi @t0, WAIT_TIMEOUT_NS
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

    // wait_proc_exit(arg0=proc_h) -> ret0=err
    align 4
    wait_proc_exit:
        do
            let proc_s @ abi.s0, res_s @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, align 16
                proc_s := a0
                addr @t0, g_port_h
                a0 = mem64[t0]
                a1 := proc_s
                a2 = ipc.SIG_PROC_TERMINATED
                movi @a3, 555
                a4 = 0
                invoke drv.port_bind_sig
                if r0 ~= err.OK then
                    goto .done
                end

                a0 = sc.SYS_CLOCK_MONOTONIC
                a1 = 0
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                movi @t0, WAIT_TIMEOUT_NS
                a4 := r0
                a4 += t0

                a0 = sc.SYS_PORT_WAIT
                addr @t0, g_port_h
                a1 = mem64[t0]
                addr @a2, g_ev
                a3 = 1
                a5 = 0
                invoke usys.u_syscall5
                res_s := r1

                addr @t0, g_port_h
                a0 = mem64[t0]
                a1 := proc_s
                a2 = 0
                movi @a3, 555
                a4 = ipc.PORT_BIND_UNBIND
                invoke drv.port_bind_sig

                r0 := res_s
            .done:
            end
            ret
        end

    // spawn_driver(arg0=img_vmo, arg1=pci_h, arg2=srv_chan_h, arg3=ho_drv_h, arg4=entry_arg) -> (ret0=proc_h, ret1=err)
    // Slot 3 = H_DRV_PCI (DUP), Slot 4 = H_DRV_CLIENT (DUP — supervisor keeps escrow!), Slot 5 = H_DRV_HANDOVER (MOVE).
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
                movi @t1, SERVICE_STACK_BYTES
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

    // spawn_service(arg0=img_vmo, arg1=dev_chan_h, arg2=cli_srv_h, arg3=opt_ho_srv_h, arg4=opt_ho_slot)
    //   -> (ret0=proc_h, ret1=err)
    // Spawns production `storage.exe` or `network.exe` (entry_arg=0) with:
    //   Slot 3 = dev_chan_h (GRANT_MOVE — GBLK001 or GNET001 client ChannelEnd)
    //   Slot 4 = cli_srv_h  (GRANT_MOVE — GFS or NETD CTL0 server ChannelEnd)
    //   Optional opt_ho_slot = opt_ho_srv_h (GRANT_MOVE, if nonzero)
    align 4
    spawn_service:
        do
            let img_s @ abi.s0, dev_s @ abi.s1, cli_s @ abi.s2, ho_s @ abi.s3, hsl_s @ abi.s4, job_s @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(desc: u8[st.ProcSpawnDesc.SIZE], gr: u8[3 * st.HandleGrant.SIZE], proc_h: u64), align 16
                img_s := a0
                dev_s := a1
                cli_s := a2
                ho_s := a3
                hsl_s := a4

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

                // Grant[0]: Slot 3 = device channel end (GRANT_MOVE)
                addr_stack @t0, frame.gr
                mem64[t0 + st.HandleGrant.src_handle] = dev_s
                t1 = 3
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32

                // Grant[1]: Slot 4 = client server channel end (GRANT_MOVE)
                t0 += st.HandleGrant.SIZE
                mem64[t0 + st.HandleGrant.src_handle] = cli_s
                t1 = 4
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32

                // Optional Grant[2]: handover control channel (GRANT_MOVE)
                a2 = 2
                if ho_s ~= 0 then
                    t0 += st.HandleGrant.SIZE
                    mem64[t0 + st.HandleGrant.src_handle] = ho_s
                    mem32[t0 + st.HandleGrant.dst_slot] = hsl_s:32
                    movi @t1, typ.RIGHT_ALL
                    mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                    t1 = st.GRANT_MOVE
                    mem32[t0 + st.HandleGrant.flags] = t1:32
                    a2 = 3
                end

                addr_stack @t0, frame.desc
                addr_stack @t1, frame.gr
                mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
                mem32[t0 + st.ProcSpawnDesc.grants_len] = a2:32
                t1 = st.SPAWN_SUSPENDED
                mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
                t1 = 0
                mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
                movi @t1, SERVICE_STACK_BYTES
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

    // ping_driver_ready(arg0=ho_chan, arg1=epoch, arg2=nonce) -> ret0=err
    // Sends HO_OP_PING and verifies HO_OP_PONG echoes the exact nonce.
    align 4
    ping_driver_ready:
        do
            let ho_s @ abi.s0, ep_s @ abi.s1, nonce_s @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(aux_out: u64), align 16
                ho_s := a0
                ep_s := a1
                nonce_s := a2

                a0 := ho_s
                a1 = handover.HO_OP_PING
                a2 := ep_s
                a3 := nonce_s
                a4 = 0
                a5 = 0
                invoke send_ho_cmd
                if r0 ~= err.OK then
                    goto .done
                end

                a0 := ho_s
                a1 = handover.HO_OP_PONG
                a2 = 0
                addr_stack @a3, frame.aux_out
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    goto .done
                end

                t0 = mem64[stack + frame.aux_out]
                if t0 ~= nonce_s then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    // verify_expected_mac(arg0=mac_ptr) -> ret0=1 if exact 52:54:00:d3:00:01 else 0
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
            if t0 ~= 0xd3 then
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

    // verify_netd_status(arg0=req_id) -> ret0=err
    // Sends NETD_OP_STATUS to live `network.exe` over g_netd_cli and verifies:
    //   NetRespHdr (magic, version==2, op==NETD_OP_STATUS, req_id match, status==OK)
    //   NetStatusPayload (MAC == 52:54:00:d3:00:01, link_up == 1)
    align 4
    verify_netd_status:
        do
            let rid_s @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, align 16
                rid_s := a0

                addr @a0, g_tx_buf
                a1 = pnet.NetReqHdr.SIZE
                invoke mem.zero

                addr @t0, g_tx_buf
                movi @t1, pnet.NETD_PROTO_MAGIC
                mem32[t0 + pnet.NetReqHdr.magic] = t1:32
                t1 = pnet.NETD_PROTO_VERSION
                mem16[t0 + pnet.NetReqHdr.version] = t1
                t1 = pnet.NETD_OP_STATUS
                mem16[t0 + pnet.NetReqHdr.op] = t1
                mem32[t0 + pnet.NetReqHdr.req_id] = rid_s:32

                addr @t1, g_netd_cli
                a0 = mem64[t1]
                a1 := t0
                a2 = pnet.NetReqHdr.SIZE
                a3 = 0
                a4 = 0
                invoke drv.chan_send_msg
                if r0 ~= err.OK then
                    goto .done
                end

                addr @t1, g_netd_cli
                a0 = mem64[t1]
                addr @a1, g_rx_buf
                a2 = 128
                a3 = 0
                a4 = 0
                invoke recv_wait
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end

                // Expect at least NetRespHdr(24) + NetStatusPayload(16) = 40 bytes
                t0 := r0
                movi @t1, 0xffffffff
                t0 &= t1
                if t0 <u (pnet.NetRespHdr.SIZE + pnet.NetStatusPayload.SIZE) then
                    r0 = err.ERR_RANGE
                    goto .done
                end

                addr @t0, g_rx_buf
                t1:32 = mem32[t0 + pnet.NetRespHdr.magic]
                movi @a0, pnet.NETD_PROTO_MAGIC
                if t1:32 ~= a0:32 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                t1 = mem16[t0 + pnet.NetRespHdr.version]
                if t1 ~= pnet.NETD_PROTO_VERSION then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                t1 = mem16[t0 + pnet.NetRespHdr.op]
                if t1 ~= pnet.NETD_OP_STATUS then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                t1:32 = mem32[t0 + pnet.NetRespHdr.req_id]
                if t1:32 ~= rid_s:32 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                t1:32 = mem32[t0 + pnet.NetRespHdr.status]
                if t1:32 ~= err.OK then
                    r0 = err.ERR_IO
                    goto .done
                end

                // Check 16B NetStatusPayload: link_up == 1 & exact MAC 52:54:00:d3:00:01
                t0 += pnet.NetRespHdr.SIZE
                t1 = mem8[t0 + pnet.NetStatusPayload.link_up]
                if t1 ~= 1 then
                    r0 = err.ERR_IO
                    goto .done
                end

                a0 := t0
                a0 += pnet.NetStatusPayload.mac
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

    // verify_geodefs_file(arg0=path_ptr, arg1=path_len, arg2=exp_ptr, arg3=exp_len) -> ret0=err
    // Opens path on g_stor_cli, verifies file kind & exact byte size, reads bytes, and compares exact match.
    align 4
    verify_geodefs_file:
        do
            let exp_p @ abi.s0, exp_n @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, align 16
                exp_p := a2
                exp_n := a3

                a3 := a0
                a4 := a1
                addr @t0, g_stor_cli
                a0 = mem64[t0]
                addr @a1, g_stor_port
                a2 = 0
                addr @a5, g_obj_info
                invoke storage.open_path
                if r0 ~= err.OK then
                    goto .done
                end

                addr @t0, g_obj_info
                t1 = mem16[t0 + proto.ObjectInfo.kind]
                if t1 ~= proto.OBJECT_KIND_FILE then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                t1 = mem64[t0 + proto.ObjectInfo.size_bytes]
                if t1 ~= exp_n then
                    r0 = err.ERR_RANGE
                    goto .done
                end

                addr @t1, g_stor_cli
                a0 = mem64[t1]
                addr @a1, g_stor_port
                a2 = mem64[t0 + proto.ObjectInfo.object_id]
                a3 = 0
                addr @a4, g_file_buf
                a5 := exp_n
                invoke storage.read_file_bytes
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                if r0 ~= exp_n then
                    r0 = err.ERR_RANGE
                    goto .done
                end

                addr @a0, g_file_buf
                a1 := exp_p
                a2 := exp_n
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

    // _start() — PID-1 Wave D3C Full-Stack Bare-Metal Driver Swap Supervisor
    align 4
    _start:
        do
            let i_s @ abi.s0, h_s @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, locals(ho_drv: u64, dev_cli: u64, svc_srv: u64, svc_ho_srv: u64, blob_tmp: u64), align 16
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

                // ---- 0. Discover real PCIe NVMe (0x010802) and Intel e1000e (8086:10d3) ----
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
                        a0:32 = mem32[t0 + devt.DevInfo.aux0]
                        a0 >>= 8
                        a1:32 = mem32[t0 + devt.DevInfo.vendor_dev]

                        movi @t1, PCI_CLASS_NVME
                        if a0 == t1 then
                            addr @t0, g_pci_nvme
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
                addr @a0, msg_pci_ok
                invoke log_cstr

                // Load production EXE1 binaries from GRD1 initrd
                addr @a0, str_nvme_exe
                invoke load_initrd_exe
                if r0 == 0 then
                    a0 = 4
                    invoke fail_step
                end
                addr @t0, g_img_nvme
                mem64[t0] = r0

                addr @a0, str_e1000e_exe
                invoke load_initrd_exe
                if r0 == 0 then
                    a0 = 5
                    invoke fail_step
                end
                addr @t0, g_img_e1000e
                mem64[t0] = r0

                addr @a0, str_storage_exe
                invoke load_initrd_exe
                if r0 == 0 then
                    a0 = 6
                    invoke fail_step
                end
                addr @t0, g_img_storage
                mem64[t0] = r0

                addr @a0, str_network_exe
                invoke load_initrd_exe
                if r0 == 0 then
                    a0 = 7
                    invoke fail_step
                end
                addr @t0, g_img_network
                mem64[t0] = r0

                // ====================================================================
                // SCENARIO 1/5: Full-Stack Boot
                //   GeodeFS (`storage.exe` -> GBLK001 -> `nvme.exe v1`)
                // + TCP/IP  (`network.exe` -> GNET001 -> `e1000e.exe v1`)
                // ====================================================================

                // 1a. Spawn nvme.exe v1 with escrowed GBLK001 server end (ref_count >= 2)
                addr_stack @a0, frame.dev_cli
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

                // Wait for nvme.exe v1 hardware bringup via HO_OP_PING / HO_OP_PONG
                addr @t0, g_nvme_ho1
                a0 = mem64[t0]
                a1 = 0
                movi @a2, 0x11110001
                invoke ping_driver_ready
                if r0 ~= err.OK then
                    a0 = 13
                    invoke fail_step
                end

                // 1b. Spawn production storage.exe (entry_arg=0) over GBLK001 client end in Slot 3
                addr @a0, g_stor_cli
                addr_stack @a1, frame.svc_srv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 14
                    invoke fail_step
                end

                addr @t0, g_img_storage
                a0 = mem64[t0]
                a1 = mem64[stack + frame.dev_cli]
                a2 = mem64[stack + frame.svc_srv]
                a3 = 0
                a4 = 0
                invoke spawn_service
                if r1 ~= err.OK then
                    a0 = 15
                    invoke fail_step
                end
                addr @t0, g_stor_proc
                mem64[t0] = r0

                // Verify GeodeFS mounted cleanly via get_volume_info
                addr @t0, g_stor_cli
                a0 = mem64[t0]
                addr @a1, g_stor_port
                addr @a2, g_vol_info
                invoke storage.get_volume_info
                if r0 ~= err.OK then
                    a0 = 16
                    invoke fail_step
                end
                addr @t0, g_vol_info
                t1:32 = mem32[t0 + proto.VolumeInfo.protocol_version]
                if t1:32 ~= proto.PROTOCOL_VERSION then
                    a0 = 17
                    invoke fail_step
                end
                t1 = mem64[t0 + proto.VolumeInfo.total_bytes]
                movi @a0, MIN_VOLUME_BYTES
                if t1 <u a0 then
                    a0 = 18
                    invoke fail_step
                end

                // Read pre-seeded /Home/before.txt through full stack -> "before-driver-swap"
                addr @a0, str_path_before
                a1 = PATH_BEFORE_LEN
                addr @a2, str_val_before
                a3 = VAL_BEFORE_LEN
                invoke verify_geodefs_file
                if r0 ~= err.OK then
                    a0 = 19
                    invoke fail_step
                end

                // 1c. Spawn e1000e.exe v1 with escrowed GNET001 server end (ref_count >= 2)
                addr_stack @a0, frame.dev_cli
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
                    a0 = 22
                    invoke fail_step
                end
                addr @t0, g_net_proc1
                mem64[t0] = r0

                // Wait for e1000e.exe v1 hardware bringup via HO_OP_PING / HO_OP_PONG
                addr @t0, g_net_ho1
                a0 = mem64[t0]
                a1 = 0
                movi @a2, 0x22220001
                invoke ping_driver_ready
                if r0 ~= err.OK then
                    a0 = 23
                    invoke fail_step
                end

                // 1d. Spawn production network.exe (entry_arg=0) over GNET001 client end in Slot 3
                addr @a0, g_netd_cli
                addr_stack @a1, frame.svc_srv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 24
                    invoke fail_step
                end
                addr @a0, g_netd_ho
                addr_stack @a1, frame.svc_ho_srv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 25
                    invoke fail_step
                end

                addr @t0, g_img_network
                a0 = mem64[t0]
                a1 = mem64[stack + frame.dev_cli]
                a2 = mem64[stack + frame.svc_srv]
                a3 = mem64[stack + frame.svc_ho_srv]
                a4 = 6
                invoke spawn_service
                if r1 ~= err.OK then
                    a0 = 26
                    invoke fail_step
                end
                addr @t0, g_netd_proc
                mem64[t0] = r0

                // Verify NETD_OP_STATUS returns real hardware MAC 52:54:00:d3:00:01 & link_up == 1
                a0 = 1
                invoke verify_netd_status
                if r0 ~= err.OK then
                    a0 = 27
                    invoke fail_step
                end

                addr @a0, msg_pass_1
                invoke log_cstr

                // ====================================================================
                // SCENARIO 2/5: Live On-the-Fly nvme.exe Hot-Swap (v1 -> v2)
                //               Underneath Continuously Mounted storage.exe
                // ====================================================================
                addr @t0, g_nvme_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_PREPARE
                a2 = 1
                a3 = 0
                a4 = 0
                a5 = 0
                invoke send_ho_cmd
                if r0 ~= err.OK then
                    a0 = 30
                    invoke fail_step
                end

                addr @t0, g_nvme_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_CHECKPOINT_OK
                addr @a2, g_nvme_blob
                a3 = 0
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    a0 = 31
                    invoke fail_step
                end
                addr @t0, g_nvme_blob
                t0 = mem64[t0]
                if t0 == 0 then
                    a0 = 32
                    invoke fail_step
                end

                // Duplicate sealed RO HandoverBlob so supervisor retains copy for Scenario 3 crash recovery!
                a0 = sc.SYS_HANDLE_DUP
                addr @t0, g_nvme_blob
                a1 = mem64[t0]
                movi @a2, typ.RIGHT_ALL
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 33
                    invoke fail_step
                end
                mem64[stack + frame.blob_tmp] = r0

                // Spawn standby nvme.exe v2 (entry_arg = 100) on escrowed GBLK001 server end
                addr @a0, g_nvme_ho2
                addr_stack @a1, frame.ho_drv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 34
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
                    a0 = 35
                    invoke fail_step
                end
                addr @t0, g_nvme_proc2
                mem64[t0] = r0

                // Activate nvme.exe v2 with duplicated RO HandoverBlob & wait HO_OP_READY
                addr @t0, g_nvme_ho2
                a0 = mem64[t0]
                a1 = handover.HO_OP_ACTIVATE
                a2 = 1
                a3 = drv.DRV_HANDOVER_BLOB_BYTES
                a4 = mem64[stack + frame.blob_tmp]
                a5 = st.GRANT_MOVE
                invoke send_ho_cmd
                if r0 ~= err.OK then
                    a0 = 36
                    invoke fail_step
                end
                addr @t0, g_nvme_ho2
                a0 = mem64[t0]
                a1 = handover.HO_OP_READY
                a2 = 0
                a3 = 0
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    a0 = 37
                    invoke fail_step
                end

                // Probation PING/PONG on nvme.exe v2
                addr @t0, g_nvme_ho2
                a0 = mem64[t0]
                a1 = 1
                movi @a2, 0x55aa1234
                invoke ping_driver_ready
                if r0 ~= err.OK then
                    a0 = 38
                    invoke fail_step
                end

                // Retire nvme.exe v1 cleanly and await its exit
                addr @t0, g_nvme_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_RETIRE
                a2 = 1
                a3 = 0
                a4 = 0
                a5 = 0
                invoke send_ho_cmd
                if r0 ~= err.OK then
                    a0 = 39
                    invoke fail_step
                end
                addr @t0, g_nvme_proc1
                a0 = mem64[t0]
                invoke wait_proc_exit
                if r0 ~= err.OK then
                    a0 = 40
                    invoke fail_step
                end

                // Through the EXACT SAME storage.exe channel: write /Home/after_swap.txt, flush, & read back both files!
                addr @t0, g_stor_cli
                a0 = mem64[t0]
                addr @a1, g_stor_port
                addr @a2, str_path_swap
                a3 = PATH_AFTER_SWAP_LEN
                addr @a4, str_val_swap
                a5 = VAL_AFTER_SWAP_LEN
                invoke storage.write_path_atomic
                if r0 ~= err.OK then
                    a0 = 41
                    invoke fail_step
                end

                addr @t0, g_stor_cli
                a0 = mem64[t0]
                addr @a1, g_stor_port
                invoke storage.flush_volume
                if r0 ~= err.OK then
                    a0 = 42
                    invoke fail_step
                end

                addr @a0, str_path_before
                a1 = PATH_BEFORE_LEN
                addr @a2, str_val_before
                a3 = VAL_BEFORE_LEN
                invoke verify_geodefs_file
                if r0 ~= err.OK then
                    a0 = 43
                    invoke fail_step
                end

                addr @a0, str_path_swap
                a1 = PATH_AFTER_SWAP_LEN
                addr @a2, str_val_swap
                a3 = VAL_AFTER_SWAP_LEN
                invoke verify_geodefs_file
                if r0 ~= err.OK then
                    a0 = 44
                    invoke fail_step
                end

                addr @a0, msg_pass_2
                invoke log_cstr

                // ====================================================================
                // SCENARIO 3/5: Mandatory Fault Injection — Probation Kill of nvme.exe v2
                //               Underneath Running storage.exe -> Escrowed Recovery v3
                // ====================================================================
                a0 = sc.SYS_PROC_KILL
                addr @t0, g_nvme_proc2
                a1 = mem64[t0]
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 50
                    invoke fail_step
                end
                addr @t0, g_nvme_proc2
                a0 = mem64[t0]
                invoke wait_proc_exit
                if r0 ~= err.OK then
                    a0 = 51
                    invoke fail_step
                end

                // Reset PCIe NVMe controller cleanly via DEV_OP_QUIESCE_RESET
                a0 = sc.SYS_DEV_CONTROL
                addr @t0, g_pci_nvme
                a1 = mem64[t0]
                a2 = devt.DEV_OP_QUIESCE_RESET
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 52
                    invoke fail_step
                end

                // Respawn nvme.exe v3 (standby) on escrowed GBLK001 handle & activate from cached RO HandoverBlob!
                addr @a0, g_nvme_ho3
                addr_stack @a1, frame.ho_drv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 53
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
                    a0 = 54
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
                    a0 = 55
                    invoke fail_step
                end
                addr @t0, g_nvme_ho3
                a0 = mem64[t0]
                a1 = handover.HO_OP_READY
                a2 = 0
                a3 = 0
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    a0 = 56
                    invoke fail_step
                end

                // Through the EXACT SAME storage.exe channel: write /Home/after_crash.txt, flush, & read back all 3 files!
                addr @t0, g_stor_cli
                a0 = mem64[t0]
                addr @a1, g_stor_port
                addr @a2, str_path_crash
                a3 = PATH_AFTER_CRASH_LEN
                addr @a4, str_val_crash
                a5 = VAL_AFTER_CRASH_LEN
                invoke storage.write_path_atomic
                if r0 ~= err.OK then
                    a0 = 57
                    invoke fail_step
                end

                addr @t0, g_stor_cli
                a0 = mem64[t0]
                addr @a1, g_stor_port
                invoke storage.flush_volume
                if r0 ~= err.OK then
                    a0 = 58
                    invoke fail_step
                end

                addr @a0, str_path_before
                a1 = PATH_BEFORE_LEN
                addr @a2, str_val_before
                a3 = VAL_BEFORE_LEN
                invoke verify_geodefs_file
                if r0 ~= err.OK then
                    a0 = 59
                    invoke fail_step
                end

                addr @a0, str_path_swap
                a1 = PATH_AFTER_SWAP_LEN
                addr @a2, str_val_swap
                a3 = VAL_AFTER_SWAP_LEN
                invoke verify_geodefs_file
                if r0 ~= err.OK then
                    a0 = 60
                    invoke fail_step
                end

                addr @a0, str_path_crash
                a1 = PATH_AFTER_CRASH_LEN
                addr @a2, str_val_crash
                a3 = VAL_AFTER_CRASH_LEN
                invoke verify_geodefs_file
                if r0 ~= err.OK then
                    a0 = 61
                    invoke fail_step
                end

                addr @a0, msg_pass_3
                invoke log_cstr

                // ====================================================================
                // SCENARIO 4/5: Live On-the-Fly e1000e.exe Hot-Swap (v1 -> v2)
                //               Underneath Continuously Alive network.exe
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
                    a0 = 70
                    invoke fail_step
                end
                addr @t0, g_net_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_CHECKPOINT_OK
                addr_stack @a2, frame.blob_tmp
                a3 = 0
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    a0 = 71
                    invoke fail_step
                end

                addr @a0, g_net_ho2
                addr_stack @a1, frame.ho_drv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 72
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
                    a0 = 73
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
                    a0 = 74
                    invoke fail_step
                end
                addr @t0, g_net_ho2
                a0 = mem64[t0]
                a1 = handover.HO_OP_READY
                a2 = 0
                a3 = 0
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    a0 = 75
                    invoke fail_step
                end

                // Probation PING/PONG on e1000e.exe v2
                addr @t0, g_net_ho2
                a0 = mem64[t0]
                a1 = 1
                movi @a2, 0x77ee5678
                invoke ping_driver_ready
                if r0 ~= err.OK then
                    a0 = 76
                    invoke fail_step
                end

                // Retire e1000e.exe v1 cleanly and await its exit
                addr @t0, g_net_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_RETIRE
                a2 = 1
                a3 = 0
                a4 = 0
                a5 = 0
                invoke send_ho_cmd
                if r0 ~= err.OK then
                    a0 = 77
                    invoke fail_step
                end
                addr @t0, g_net_proc1
                a0 = mem64[t0]
                invoke wait_proc_exit
                if r0 ~= err.OK then
                    a0 = 78
                    invoke fail_step
                end

                // Through the EXACT SAME network.exe channel: query NETD_OP_STATUS -> MAC 52:54:00:d3:00:01 & link_up == 1!
                a0 = 2
                invoke verify_netd_status
                if r0 ~= err.OK then
                    a0 = 79
                    invoke fail_step
                end

                addr @a0, msg_pass_4
                invoke log_cstr

                // ====================================================================
                // SCENARIO 5/5: Clean GeodeFS Unmount, Service/Driver Teardown & Power-Off
                // ====================================================================
                addr @t0, g_stor_cli
                a0 = mem64[t0]
                addr @a1, g_stor_port
                invoke storage.unmount_volume
                if r0 ~= err.OK then
                    a0 = 80
                    invoke fail_step
                end
                addr @t0, g_stor_proc
                a0 = mem64[t0]
                invoke wait_proc_exit
                if r0 ~= err.OK then
                    a0 = 81
                    invoke fail_step
                end

                // Cleanly retire network.exe, nvme.exe v3, and e1000e.exe v2
                addr @t0, g_netd_ho
                a0 = mem64[t0]
                a1 = handover.HO_OP_RETIRE
                a2 = 1
                a3 = 0
                a4 = 0
                a5 = 0
                invoke send_ho_cmd
                if r0 ~= err.OK then
                    a0 = 82
                    invoke fail_step
                end
                addr @t0, g_netd_proc
                a0 = mem64[t0]
                invoke wait_proc_exit
                if r0 ~= err.OK then
                    a0 = 83
                    invoke fail_step
                end

                addr @t0, g_nvme_ho3
                a0 = mem64[t0]
                a1 = handover.HO_OP_RETIRE
                a2 = 1
                a3 = 0
                a4 = 0
                a5 = 0
                invoke send_ho_cmd
                if r0 ~= err.OK then
                    a0 = 84
                    invoke fail_step
                end
                addr @t0, g_nvme_proc3
                a0 = mem64[t0]
                invoke wait_proc_exit
                if r0 ~= err.OK then
                    a0 = 85
                    invoke fail_step
                end

                addr @t0, g_net_ho2
                a0 = mem64[t0]
                a1 = handover.HO_OP_RETIRE
                a2 = 1
                a3 = 0
                a4 = 0
                a5 = 0
                invoke send_ho_cmd
                if r0 ~= err.OK then
                    a0 = 86
                    invoke fail_step
                end
                addr @t0, g_net_proc2
                a0 = mem64[t0]
                invoke wait_proc_exit
                if r0 ~= err.OK then
                    a0 = 87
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

    emit storage.text
    emit drv.text
    emit grd1.text
    emit handover.text
    emit crc.text
    emit usys.text
    emit mem.text
    emit str.text
end
