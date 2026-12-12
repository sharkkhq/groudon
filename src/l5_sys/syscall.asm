// src/l5_sys/syscall.asm — L5 SYS: Unified Dual-Arch Syscall Dispatch & Verified TrapCallbacks Table
// Spec: docs/spec/05-syscall-abi-ports-and-ipc.md §1–§3

import "l0/errors.asm" as err
import "l0/syscalls.asm" as sc
import "l0/trap_types.asm" as tt
import "l0/lock_types.asm" as lt
import "l0/dev_types.asm" as devt
import "l1/traps.asm" as traps
import "l1/timer.asm" as timer
import "l1/platform.asm" as plat
import "l1/uaccess.asm" as uacc
import "l1/rtc_rng.asm" as rtc_rng
import "l3/core.asm" as core
import "l4/devices.asm" as dev
import "l4/display.asm" as disp
import "l4/input.asm" as inp
import "l4/nvme.asm" as nvme
import "l4/xhci.asm" as xhci
import "l4/e1000e.asm" as e1000e

region rodata
    align 8
trap_callbacks_tbl:
    qword syscall_dispatch          // advise:callback lt.cb_syscall_fn
    qword core.core_handle_user_fault // advise:callback lt.cb_user_fault_fn
    qword core.core_sched_resched   // advise:callback lt.cb_sched_tick_fn
    qword core.core_sched_resched   // advise:callback lt.cb_sched_tick_fn
    qword dev.dev_on_ext_irq        // advise:callback lt.cb_ext_irq_fn
dev_callbacks_tbl:
    qword dev.dev_on_proc_teardown  // advise:callback lt.cb_dev_teardown_fn
    qword dev.dev_poll_all          // advise:callback lt.cb_dev_poll_fn
    qword dev.dev_on_handle_event   // advise:callback lt.cb_dev_handle_fn
hw_drivers_tbl:
    qword nvme.nvme_probe           // advise:callback lt.cb_hw_nvme_probe_fn
    qword nvme.nvme_rw              // advise:callback lt.cb_hw_nvme_rw_fn
    qword nvme.nvme_flush           // advise:callback lt.cb_hw_nvme_flush_fn
    qword nvme.nvme_discard         // advise:callback lt.cb_hw_nvme_discard_fn
    qword nvme.nvme_handle_irq      // advise:callback lt.cb_hw_nvme_irq_fn
    qword xhci.xhci_probe           // advise:callback lt.cb_hw_xhci_probe_fn
    qword xhci.xhci_handle_irq      // advise:callback lt.cb_hw_xhci_irq_fn
    qword xhci.xhci_poll_report     // advise:callback lt.cb_hw_xhci_poll_fn
    qword e1000e.e1000e_probe       // advise:callback lt.cb_hw_e1000e_probe_fn
    qword e1000e.e1000e_get_mac     // advise:callback lt.cb_hw_e1000e_mac_fn
    qword e1000e.e1000e_tx          // advise:callback lt.cb_hw_e1000e_tx_fn
    qword e1000e.e1000e_rx_pop      // advise:callback lt.cb_hw_e1000e_rx_fn
    qword e1000e.e1000e_handle_irq  // advise:callback lt.cb_hw_e1000e_irq_fn
dev_bus_tbl:
    qword dev.dev_lock_take              // advise:callback lt.cb_bus_lock_take_fn
    qword dev.dev_lock_release           // advise:callback lt.cb_bus_lock_release_fn
    qword dev.dev_resolve_session_locked // advise:callback lt.cb_bus_resolve_sess_fn
    qword dev.port_post_completion_ev    // advise:callback lt.cb_bus_port_post_fn
    qword dev.virtio_desc_set            // advise:callback lt.cb_bus_virtio_desc_fn
    qword dev.virtio_vq_kick_and_wait    // advise:callback lt.cb_bus_virtio_kaw_fn
    qword dev.virtio_vq_pop_used         // advise:callback lt.cb_bus_virtio_pop_fn
    qword dev.virtio_vq_commit_kick      // advise:callback lt.cb_bus_virtio_kick_fn
    qword xhci.xhci_poll_report          // advise:callback lt.cb_hw_xhci_poll_fn
    qword dev.virtio_vq_kick_and_wait_n  // advise:callback lt.cb_bus_virtio_kaw_fn
display_tbl:
    qword disp.disp_gop_init                 // advise:callback lt.cb_disp_gop_init_fn
    qword disp.disp_gpu_probe_locked         // advise:callback lt.cb_disp_gpu_probe_fn
    qword disp.disp_import_backing_locked    // advise:callback lt.cb_disp_import_fn
    qword disp.disp_modeset_locked           // advise:callback lt.cb_disp_modeset_fn
    qword disp.disp_submit_present           // advise:callback lt.cb_disp_present_fn
    qword disp.disp_teardown_proc_locked     // advise:callback lt.cb_disp_teardown_fn
    qword disp.disp_gpu_reset_state_locked   // advise:callback lt.cb_disp_reset_fn
    qword disp.disp_gpu_check_events_locked  // advise:callback lt.cb_disp_gpu_check_events_fn
    qword disp.disp_release_backing_locked   // advise:callback lt.cb_disp_release_backing_fn
    qword disp.disp_get_edid_locked          // advise:callback lt.cb_disp_get_edid_fn
input_tbl:
    qword inp.input_ps2_init             // advise:callback lt.cb_in_ps2_init_fn
    qword inp.input_virtio_classify      // advise:callback lt.cb_in_vclassify_fn
    qword inp.input_virtio_register      // advise:callback lt.cb_in_vregister_fn
    qword inp.input_poll_locked          // advise:callback lt.cb_in_poll_fn
    qword inp.input_inject_sat_locked    // advise:callback lt.cb_in_sat_fn
    qword inp.input_build_snapshot_locked // advise:callback lt.cb_in_snap_fn
    qword inp.input_ack_snapshot_locked  // advise:callback lt.cb_in_ack_fn
    qword inp.input_peek_ring_locked     // advise:callback lt.cb_in_peek_fn
    qword inp.input_advance_tail_locked  // advise:callback lt.cb_in_adv_fn
end

region text
    // syscall_install_callbacks() — register verified TrapCallbacks, DevCallbacks, HwDriversTable, DisplayTable & InputTable
    align 4
    contract syscall_install_callbacks
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.t0, flags
        stack_max 16
        stack_net 0
    end
    syscall_install_callbacks:
        do
            let a0 @ abi.arg0
            frame save abi.lr, align 16
                addr @a0, trap_callbacks_tbl
                invoke traps.traps_set_callbacks
                addr @a0, dev_callbacks_tbl
                invoke core.core_set_dev_callbacks
                addr @a0, hw_drivers_tbl
                invoke dev.dev_set_hw_drivers
                addr @a0, dev_bus_tbl
                invoke disp.disp_set_bus
                addr @a0, dev_bus_tbl
                invoke inp.input_set_bus
                addr @a0, display_tbl
                invoke dev.dev_set_display
                addr @a0, input_tbl
                invoke dev.dev_set_input
            end
            ret
        end

    // sys_getrandom_impl(arg0=dst_user_va, arg1=len, arg2=flags) -> (ret0=bytes_written, ret1=err)
    // Validates flags==0, len<=4096, fills 256-byte stack chunks via ChaCha20 CSPRNG, copies to user, scrubs stack.
    align 4
if_arch aarch64
    contract sys_getrandom_impl
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, x6, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 704
        stack_net 0
    end
elseif_arch x86
    contract sys_getrandom_impl
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 704
        stack_net 0
    end
end
    sys_getrandom_impl:
        do
            let in_dst @ abi.arg0, in_len @ abi.arg1, in_flg @ abi.arg2
            let dst @ abi.s0, total @ abi.s1, done @ abi.s2, chunk @ abi.s3, res_e @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            if in_flg ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            movi @t0, 4096
            if in_len >u t0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if in_len == 0 then
                r0 = 0
                r1 = err.OK
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(buf: u8[256]), align 16
                dst = in_dst
                total = in_len
                done = 0
                res_e = err.OK

                while done <u total do
                    chunk = total
                    chunk -= done
                    if chunk >u 256 then
                        chunk = 256
                    end
                    invoke timer.timer_now_ns
                    a2 := r0
                    addr_stack @a0, frame.buf
                    a1 := chunk
                    invoke rtc_rng.rng_fill_bytes
                    if r0 ~= err.OK then
                        res_e := r0
                        break
                    end
                    a0 = dst
                    a0 += done
                    addr_stack @a1, frame.buf
                    a2 := chunk
                    invoke uacc.copy_to_user
                    if r0 ~= err.OK then
                        res_e := r0
                        break
                    end
                    done += chunk
                end

                // Scrub 256-byte kernel stack buffer before returning
                addr_stack @a0, frame.buf
                t0 = 0
                a1 = 0
                while a1 <u 256 do
                    mem64[a0 + a1] = t0
                    a1 += 8
                end

                if res_e == err.OK then
                    r0 := total
                    r1 = err.OK
                else
                    r0 = 0
                    r1 := res_e
                end
            end
            ret
        end

    // syscall_dispatch(arg0=sys_num, arg1=tf_ptr, cpu) -> (ret0=val, ret1=err)
    // Matches lt.cb_syscall_fn contract cleanly! Extracts wire args (rdi,rsi,rdx,r10,r8,r9 / x0..x5) from tf_ptr.
    align 4
if_arch aarch64
    contract syscall_dispatch
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
        stack_max 1792
        stack_net 0
    end
elseif_arch x86
    contract syscall_dispatch
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 1792
        stack_net 0
    end
end
    syscall_dispatch:
        do
            let in_num @ abi.arg0, in_tf @ abi.arg1
            let num @ abi.s0, tf @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1

            frame save abi.lr, abi.s0, abi.s1, align 16
                num = in_num
                tf = in_tf
                invoke core.core_note_syscall           // lock-free per-CPU SeqLock syscall counter (pinned cpu reg)

                // Extract 6 syscall wire arguments from architecture TrapFrame
                if_arch x86
                    mov @a0, qword [@tf + tt.TrapFrameX64.rdi]
                    mov @a1, qword [@tf + tt.TrapFrameX64.rsi]
                    mov @a2, qword [@tf + tt.TrapFrameX64.rdx]
                    mov @a3, qword [@tf + tt.TrapFrameX64.r10]
                    mov @a4, qword [@tf + tt.TrapFrameX64.r8]
                    mov @a5, qword [@tf + tt.TrapFrameX64.r9]
                elseif_arch aarch64
                    ldp @a0, @a1, [@tf, tt.TrapFrameArm64.x + 0]
                    ldp @a2, @a3, [@tf, tt.TrapFrameArm64.x + 16]
                    ldp @a4, @a5, [@tf, tt.TrapFrameArm64.x + 32]
                end

                match num
                // Handles & Clock (0x00..0x0F)
                when sc.SYS_HANDLE_CLOSE then
                    invoke core.core_sys_handle_close
                when sc.SYS_HANDLE_DUP then
                    invoke core.core_sys_handle_dup
                when sc.SYS_HANDLE_INSPECT then
                    invoke core.core_sys_handle_inspect
                when sc.SYS_CLOCK_MONOTONIC then
                    invoke timer.timer_now_ns
                    r1 = err.OK
                when sc.SYS_CLOCK_REALTIME then
                    invoke timer.timer_now_ns
                    a0 := r0
                    invoke rtc_rng.rtc_now_ns
                when sc.SYS_GETRANDOM then
                    invoke sys_getrandom_impl
                when sc.SYS_POWER_CONTROL then
                    if a1 ~= 0 then
                        r0 = 0
                        r1 = err.ERR_INVAL
                    else
                        tf := a0                        // save power op across core_cur_proc_idx
                        invoke core.core_cur_proc_idx
                        if r0 ~= 1 then
                            r0 = 0
                            r1 = err.ERR_ACCESS
                        elseif tf == sc.POWER_OP_SHUTDOWN then
                            invoke plat.plat_shutdown
                        elseif tf == sc.POWER_OP_REBOOT then
                            invoke plat.plat_reboot
                        else
                            r0 = 0
                            r1 = err.ERR_INVAL
                        end
                    end

                // Jobs, Procs & Threads (0x10..0x1F)
                when sc.SYS_JOB_CREATE then
                    invoke core.core_sys_job_create
                when sc.SYS_JOB_SET_QUOTA then
                    invoke core.core_sys_job_set_quota
                when sc.SYS_JOB_KILL then
                    invoke core.core_sys_job_kill
                when sc.SYS_PROC_SPAWN then
                    invoke core.core_sys_proc_spawn
                when sc.SYS_PROC_EXIT then
                    invoke core.core_sys_proc_exit
                when sc.SYS_PROC_KILL then
                    invoke core.core_sys_proc_kill
                when sc.SYS_PROC_FAULT_INFO then
                    invoke core.core_sys_proc_fault_info
                when sc.SYS_THREAD_CREATE then
                    invoke core.core_sys_thread_create
                when sc.SYS_THREAD_EXIT then
                    invoke core.core_sys_thread_exit
                when sc.SYS_THREAD_YIELD then
                    invoke dev.dev_poll_all
                    invoke core.core_sched_resched
                    r0 = 0
                    r1 = err.OK
                when sc.SYS_FUTEX_WAIT then
                    invoke core.core_sys_futex_wait
                when sc.SYS_FUTEX_WAKE then
                    invoke core.core_sys_futex_wake
                when sc.SYS_PROC_START then
                    invoke core.core_sys_proc_start
                when sc.SYS_PROC_GET_VMSPACE then
                    invoke core.core_sys_proc_get_vmspace

                // Memory & DMA (0x20..0x27)
                when sc.SYS_VMOBJ_CREATE then
                    invoke core.core_sys_vmo_create
                when sc.SYS_VMOBJ_SEAL_EXEC then
                    invoke core.core_sys_vmo_seal_exec
                when sc.SYS_VM_RESERVE then
                    invoke core.core_sys_vm_reserve
                when sc.SYS_VM_COMMIT then
                    invoke core.core_sys_vm_commit
                when sc.SYS_VM_MAP then
                    invoke core.core_sys_vm_map
                when sc.SYS_VM_UNMAP then
                    invoke core.core_sys_vm_unmap
                when sc.SYS_DMABUF_CREATE then
                    invoke dev.dev_sys_dmabuf_create
                when sc.SYS_DMABUF_SYNC then
                    invoke dev.dev_sys_dmabuf_sync

                // Ports & Async I/O (0x30..0x35)
                when sc.SYS_PORT_CREATE then
                    invoke core.core_sys_port_create
                when sc.SYS_PORT_BIND then
                    invoke core.core_sys_port_bind
                when sc.SYS_PORT_TIMER then
                    invoke core.core_sys_port_timer
                when sc.SYS_PORT_SUBMIT_BATCH then
                    invoke dev.dev_sys_port_submit_batch
                when sc.SYS_PORT_CANCEL then
                    invoke core.core_sys_port_cancel
                when sc.SYS_PORT_WAIT then
                    invoke core.core_sys_port_wait
                when sc.SYS_PORT_RING_ATTACH then
                    invoke core.core_sys_port_ring_attach

                // IPC: ChannelEnd & ByteStream (0x40..0x46)
                when sc.SYS_CHAN_CREATE then
                    invoke core.core_sys_chan_create
                when sc.SYS_CHAN_SEND then
                    invoke core.core_sys_chan_send
                when sc.SYS_CHAN_RECV then
                    invoke core.core_sys_chan_recv
                when sc.SYS_STREAM_CREATE then
                    invoke core.core_sys_stream_create
                when sc.SYS_STREAM_WRITE then
                    invoke core.core_sys_stream_write
                when sc.SYS_STREAM_READ then
                    invoke core.core_sys_stream_read
                when sc.SYS_STREAM_HALF_CLOSE then
                    invoke core.core_sys_stream_half_close

                // 0x50..0x58 reserved/retired (filesystem served in userspace by storage.exe -> ERR_UNSUPPORTED)

                // Devices (0x60..0x64)
                when sc.SYS_DEV_OPEN then
                    invoke dev.dev_sys_open
                when sc.SYS_DEV_QUERY then
                    invoke dev.dev_sys_query
                when sc.SYS_DEV_CONTROL then
                    invoke dev.dev_sys_control
                when sc.SYS_DEV_LEASE_ACQUIRE then
                    invoke dev.dev_sys_lease_acquire
                when sc.SYS_DEV_LEASE_REVOKE then
                    invoke dev.dev_sys_lease_revoke
                else
                    r0 = 0
                    r1 = err.ERR_UNSUPPORTED
                end
            end
            ret
        end
end
