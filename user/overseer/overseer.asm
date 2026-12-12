// user/overseer/overseer.asm — Ruby Bare-Metal PID 1 (overseer) & M4/B3 Userspace Verification Suite
// Spec: docs/spec/12-overseer-bare-metal-init.md, 09-bringup-milestones-and-verification.md §3
// Compiled with NO `org` -> emits EXE_KIND_USER + EXE_F_PIC strict W^X userspace image!
// Pre-wired boot handles:
//   Slot 0 = Self Proc, Slot 1 = Self VmSpace, Slot 2 = Root Job,
//   Slot 3 = Sealed m4_check.exe VmObj, Slot 4 = Console Stream

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/trap_types.asm" as tt
import "l0/syspage.asm" as spg
import "l0/sys_types.asm" as st
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "l0/boot_tui.asm" as bt
import "exe/abi/exe.asm" as gex_abi
import "std/mem.asm" as mem
import "std/str.asm" as str
import "user/lib/grd1.asm" as grd1
import "user/lib/system_calls.asm" as usys
import "user/lib/boot_tui.asm" as btui
import "user/lib/handover.asm" as handover
import "user/gfs/protocol/storage_protocol.asm" as sproto
import "user/lib/storage.asm" as storage

export _start

H_SELF_PROC     = (1 << 16) | 0
H_SELF_SPACE    = (1 << 16) | 1
H_ROOT_JOB      = (1 << 16) | 2
H_CHECK_IMG     = (1 << 16) | 3
H_CONSOLE       = (1 << 16) | 4
H_INITRD        = (1 << 16) | 5

SHARED_WORK_A   = 0
SHARED_WORK_B   = 8
SHARED_STOP     = 16
SHARED_READY    = 24
SHARED_SENTINEL = 32
SHARED_FUTEX    = 64

region rodata, alloc, align=8
msg_boot:       byte "[OVERSEER] PID 1 online in Ring 3/EL0!\n", 0
msg_t1_ok:      byte "[OVERSEER] PASS 1/6 syspage_seqlock_monotonic\n", 0
msg_t2_ok:      byte "[OVERSEER] PASS 2/6 handles_and_syscall_matrix\n", 0
msg_t3_ok:      byte "[OVERSEER] PASS 3/6 zero_overcommit_wx_and_quotas\n", 0
msg_t4_ok:      byte "[OVERSEER] PASS 4/6 job_fair_smp_sched_8vs1\n", 0
msg_t5_ok:      byte "[OVERSEER] PASS 5/6 cross_va_futex_timeout_and_unmap\n", 0
msg_t6_ok:      byte "[OVERSEER] PASS 6/6 b3_guard_page_and_immutable_fault_record\n", 0
msg_all_ok:     byte "[OVERSEER] ALL M4 + B3 USERSPACE CHECKS PASSED!\n", 0
msg_m5_1:       byte "[OVERSEER] PASS M5 1/6 b4_exit_before_bind_and_coalesce\n", 0
msg_m5_2:       byte "[OVERSEER] PASS M5 2/6 b4_port_cancel_vs_timer_smp_race\n", 0
msg_m5_3:       byte "[OVERSEER] PASS M5 3/6 b4_cq_saturation_and_fault_preserve\n", 0
msg_m5_4:       byte "[OVERSEER] PASS M5 4/6 channel_move_on_enqueue_and_drain\n", 0
msg_m5_5:       byte "[OVERSEER] PASS M5 5/6 bytestream_duplex_flood_and_abort\n", 0
msg_m5_6:       byte "[OVERSEER] PASS M5 6/6 overseer_single_port_and_console\n", 0
msg_m5_all:     byte "[OVERSEER] ALL M5 + B4 + CONSOLE CHECKS PASSED!\n", 0
msg_m6_1:       byte "[OVERSEER] PASS M6 1/7 virtio_rng_and_dev_query\n", 0
msg_m6_2:       byte "[OVERSEER] PASS M6 2/7 dmabuf_sg_virtio_blk_and_lease\n", 0
msg_m6_3:       byte "[OVERSEER] PASS M6 3/7 gfs_cow_tx_conflict_confinement_and_vmo\n", 0
msg_m6_4:       byte "[OVERSEER] PASS M6 4/7 b2_gfs_torn_superblock_and_power_cut\n", 0
msg_m6_5:       byte "[OVERSEER] PASS M6 5/7 display_2credit_honest_fb_and_input_overflow\n", 0
msg_m6_6:       byte "[OVERSEER] PASS M6 6/7 b1_2window_compositor_and_lease_revoke\n", 0
msg_m6_7:       byte "[OVERSEER] PASS M6 7/7 b5_wedge_quarantine_on_proc_kill\n", 0
msg_m6_all:     byte "[OVERSEER] ALL M6 STORAGE + DISPLAY + B1/B2/B5 CHECKS PASSED!\n", 0
msg_neta_1:     byte "[OVERSEER-A] PASS 1/3 netd_online_and_rt1_udp_received\n", 0
msg_neta_2:     byte "[OVERSEER-A] PASS 2/3 netd_killed_bytestream_aborted_err_peer_closed\n", 0
msg_neta_3:     byte "[OVERSEER-A] PASS 3/3 netd_restarted_and_rt2_tcp_received\n", 0
msg_netb_ok:    byte "[OVERSEER-B] PASS netd_client_arp_rt1_and_post_restart_rt2\n", 0
msg_m7_1:       byte "[OVERSEER] PASS M7 1/4 ring_attach_hardening_and_single_drain_mode\n", 0
msg_m7_2:       byte "[OVERSEER] PASS M7 2/4 ring_monotonic_index_and_midbatch_tail_safety\n", 0
msg_m7_3:       byte "[OVERSEER] PASS M7 3/4 smp_toctou_mutator_torture_4cpu\n", 0
msg_m7_4:       byte "[OVERSEER] PASS M7 4/4 spsc_ring_vs_submit_batch_2x_benchmark\n", 0
msg_m7_all:     byte "[OVERSEER] ALL M7 SPSC PORT RING + HYDRO PILOT CHECKS PASSED!\n", 0
msg_k_online:   byte "[overseer] Ruby overseer ready\n", 0
msg_k_spawn:    byte "[overseer] starting shell\n", 0
msg_k_crash:    byte "[overseer] shell crashed; restarting\n", 0
msg_k_clean:    byte "[overseer] shell exited; powering off\n", 0
msg_k_poff:     byte "[overseer] powering off\n", 0
msg_k_st_pre:   byte "overseer=ready shell=ready restarts=", 0
msg_k_ok_rng:   byte "random generator ready\n", 0
msg_k_unavail:  byte "unavailable\n", 0
msg_k_unknown:  byte "unknown\n", 0
msg_k_ok:       byte "ok\n", 0
msg_k_err:      byte "err\n", 0
str_verb_status: byte "status", 0
str_verb_poff:  byte "power off", 0
str_verb_halt:  byte "halt", 0
str_verb_reboot: byte "reboot", 0
msg_k_reboot:   byte "[overseer] rebooting...\n", 0
str_verb_askrng: byte "random", 0
str_verb_spawn_pfx: byte "start ", 0
str_verb_spawn_clock: byte "start clock", 0
str_verb_spawn_kahlua: byte "start lua", 0
str_verb_spawn_bin: byte "start /System/Commands/", 0
str_verb_spawn_upd: byte "start /System/Commands/update.exe", 0
str_verb_upg_net: byte "upgrade network", 0
str_verb_upg_stor: byte "upgrade storage", 0
str_verb_fk_net: byte "fault-kill-net", 0
str_verb_fk_stor: byte "fault-kill-storage", 0
str_gfs_svc_net: byte "System/Services/network.exe", 0
str_gfs_act_net: byte "System/Active/network.exe", 0
str_gfs_svc_stor: byte "System/Services/storage.exe", 0
msg_k_svc_net_gfs: byte "[overseer] loaded network.exe from /System/Services/\n", 0
msg_k_rec_net_0: byte "[OVERSEER] recovered network.exe (escrow preserved, rollback=0)\n", 0
msg_k_rec_net_1: byte "[OVERSEER] recovered network.exe (escrow preserved, rollback=1)\n", 0
msg_k_rec_stor_0: byte "[OVERSEER] recovered storage.exe (escrow preserved, rollback=0)\n", 0
msg_k_rec_stor_1: byte "[OVERSEER] recovered storage.exe (escrow preserved, rollback=1)\n", 0
msg_k_upg_net_ok: byte "OK upgrade network epoch=", 0
msg_k_upg_stor_ok: byte "OK upgrade storage epoch=", 0
msg_k_upg_err:   byte "ERR upgrade failed\n", 0
msg_k_fk_ok:     byte "OK fault injected\n", 0
msg_k_st_stor:   byte " stor_epoch=", 0
msg_k_st_sprob:  byte " stor_prob=", 0
msg_k_st_srec:   byte " stor_rec=", 0
msg_k_st_net:    byte " net_epoch=", 0
msg_k_st_nprob:  byte " net_prob=", 0
msg_k_st_nrec:   byte " net_rec=", 0
msg_k_agent_dead: byte "[overseer] agent exited\n", 0
msg_k_ray_dead:  byte "[overseer] desktop session exited\n", 0
str_agent_gex:  byte "agent.exe", 0
str_netd_gex:   byte "network.exe", 0
str_storage_gex: byte "storage.exe", 0
str_init_lua:   byte "startup.lua", 0
str_clock_gex:  byte "clock.exe", 0
str_kahlua_gex: byte "lua.exe", 0
str_ray_gex:    byte "emerald.exe", 0
str_shell_gex:  byte "shell.exe", 0
msg_k_agent:    byte "[overseer] AI helper ready (no file or screen access)\n", 0
msg_k_netd:     byte "[overseer] network ready\n", 0
msg_k_ray:      byte "[overseer] desktop session ready\n", 0
msg_k_gfs_ok:   byte "[overseer] disk ready\n", 0
msg_k_gfs_eph:  byte "[overseer] no disk found; files will not be saved\n", 0
str_gfs_alpha:  byte "alpha.txt", 0
str_gfs_beta:   byte "beta.txt", 0
str_gfs_gamma:  byte "gamma.txt", 0
str_gfs_sub:    byte "sub", 0
str_gfs_bad1:   byte "/etc", 0
str_gfs_bad2:   byte "../x", 0
str_gfs_bad3:   byte "a/../b", 0
str_gfs_v1:     byte "RUBY-OS-GFS-V1!", 0
str_gfs_v2:     byte "ATOMIC-PAIR-OK!", 0
str_gfs_cut1:   byte "CUT1-UNSEEN-!!", 0
str_gfs_torn:   byte "TORN-SB-BAD-!!", 0
str_gfs_gen3:   byte "GEN3-SURVIVED!!", 0
msg_fail:       byte "[OVERSEER] FAIL step=", 0
msg_nl:         byte "\n", 0
// Dynamic Boot TUI Stage 4..7 status labels & clean shutdown messages
tui_v_granted:  byte "GRANTED", 0
tui_d_overseer: byte "boot.toml ", 0xc2, 0xb7, " scoped cap", 0
tui_v_mounting: byte "mounting", 0
tui_d_st_probe: byte "VirtIO-Blk ", 0xc2, 0xb7, " GFS v1", 0
tui_v_mounted:  byte "MOUNTED", 0
tui_d_st_ok:    byte "GFS v1 CoW ", 0xc2, 0xb7, " storage", 0
tui_v_ephem:    byte "ephemeral", 0
tui_d_st_skip:  byte "no disk ", 0xc2, 0xb7, " initrd RO", 0
tui_v_negot:    byte "negotiating", 0
tui_d_net_act:  byte "TCP/IP ", 0xc2, 0xb7, " DHCPv4", 0
tui_v_bound:    byte "BOUND", 0
tui_d_net_ok:   byte "TCP/IP ", 0xc2, 0xb7, " DHCPv4 ready", 0
tui_v_offline:  byte "offline", 0
tui_d_net_skip: byte "no NIC detected", 0
tui_v_launch:   byte "launching", 0
tui_d_desk_act: byte "Porygon ", 0xc2, 0xb7, " Wingull/Dock", 0
tui_v_ready:    byte "READY", 0
tui_d_desk_ok:  byte "Porygon ", 0xc2, 0xb7, " Emerald UI", 0
tui_v_headless: byte "headless", 0
tui_d_desk_skp: byte "serial shell active", 0
msg_tui_poff:   byte "  ", 0xe2, 0x97, 0x86, " Ruby OS powered off cleanly.\n", 0
msg_tui_reboot: byte "  ", 0xe2, 0x97, 0x86, " Ruby OS rebooting...\n", 0
emit btui.rodata
end

region bss, write, nobits, align=16
    quota_buf:  reserve u8[st.JobQuotaDesc.SIZE]
    desc_buf:   reserve u8[st.ProcSpawnDesc.SIZE]
    grants_buf: reserve u8[12 * st.HandleGrant.SIZE]
    frec1_buf:  reserve u8[64]
    frec2_buf:  reserve u8[64]
    digit_buf:  reserve u8[8]
    unmap_res:  reserve u64
    unmap_rdy:  reserve u64
    unmap_va:   reserve u64
    unmap_stk:  reserve u8[4096]
    fpu_bad:    reserve u64
    fpu_done:   reserve u64
    fpu_stk:    reserve u8[4096]
    // M5 + B4 scratch & worker stacks
    m5_ev_buf:  reserve u8[8 * ipc.PortEvent.SIZE]
    m5_ends:    reserve u64[2]
    m5_desc:    reserve u8[ipc.ChanMsgDesc.SIZE]
    m5_grants:  reserve u8[2 * st.HandleGrant.SIZE]
    m5_rx_h:    reserve u64[8]
    m5_tx_buf:  reserve u8[1024]
    m5_rx_buf:  reserve u8[1024]
    m5_race_pt: reserve u64
    m5_race_id: reserve u64
    m5_race_go: reserve u64
    m5_race_rc: reserve u64
    m5_race_dn: reserve u64
    m5_race_sk: reserve u8[4096]
    m5_wr_h:    reserve u64
    m5_wr_dn:   reserve u64
    m5_wr_sk:   reserve u8[4096]
    // M6 device scratch
    m6_info:        reserve u8[devt.DevInfo.SIZE]
    m6_io_sq:       reserve u8[4 * ipc.IoSubmitEntry.SIZE]
    m6_rng:         reserve u8[64]
    m6_gfs_pt:      reserve u64
    m6_gfs_blk:     reserve u64
    m6_stor_job:    reserve u64
    m6_stor_proc:   reserve u64
    m6_stor_port:   reserve u64
    m6_stor_vinfo:  reserve u8[sproto.VolumeInfo.SIZE]
    m6_stor_oinfo:  reserve u8[sproto.ObjectInfo.SIZE]
    m6_stor_dirbuf: reserve u8[512]
    m6_stor_cur:    reserve u8[sproto.DirectoryCursor.SIZE]
    m6_stor_ren:    reserve u8[storage.StorageRenameArgs.SIZE]
    m6_stor_span:   reserve u8[storage.StorageByteSpan.SIZE]
    m6_stor_rdbuf:  reserve u8[64]
    m6_stor_vmo:    reserve u64
    m6_preq:        reserve u8[devt.PresentReq.SIZE]
    m6_isnap:   reserve u8[devt.InputOverflowSnapshot.SIZE]
    m6_comp_ch: reserve u64[2]
    m6_comp_pr: reserve u64[2]
    // M7 SPSC ring & TOCTOU mutator state
    m7_sq_va:   reserve u64
    m7_cq_va:   reserve u64
    m7_sq_vmo:  reserve u64
    m7_cq_vmo:  reserve u64
    m7_blk_h:   reserve u64
    m7_dma_h:   reserve u64
    m7_stop:    reserve u64
    m7_done:    reserve u64
    m7_base_ns: reserve u64
    m7_ring_ns: reserve u64
    m7_sq_ent:  reserve u8[ipc.IoSubmitEntry.SIZE]
    m7_mut_stk: reserve u8[4096]
    // PID 1 overseer (entry_arg == 0) state
    k_restarts:     reserve u64
    k_job_h:        reserve u64
    k_proc_h:       reserve u64
    k_ctl_h:        reserve u64
    k_msg_buf:      reserve u8[256]
    k_rep_buf:      reserve u8[256]
    k_gr_one:       reserve u8[st.HandleGrant.SIZE]
    k_chan_desc:    reserve u8[ipc.ChanMsgDesc.SIZE]
    k_h_rx:         reserve u64[8]
    k_h_tx:         reserve u64[2]
    k_initrd_va:    reserve u64
    k_initrd_len:   reserve u64
    k_agent_img_h:   reserve u64
    k_netd_img_h:    reserve u64
    k_storage_img_h: reserve u64
    k_clock_img_h:   reserve u64
    k_kahlua_img_h:  reserve u64
    k_net_dev_h:     reserve u64
    k_netd_job_h:    reserve u64
    k_netd_proc_h:   reserve u64
    k_agent_job_h:   reserve u64
    k_agent_proc_h:  reserve u64
    k_agent_sh:      reserve u64
    k_net_a_cli:     reserve u64
    k_net_s_cli:     reserve u64
    k_blk_dev_h:     reserve u64
    k_storage_job_h: reserve u64
    k_storage_proc_h: reserve u64
    k_storage_chan_h: reserve u64
    k_storage_port:  reserve u64
    k_storage_vinfo: reserve u8[sproto.VolumeInfo.SIZE]
    k_storage_oinfo: reserve u8[sproto.ObjectInfo.SIZE]
    k_ray_gfs_cli:   reserve u64
    k_shell_gfs_cli: reserve u64
    k_init_lua_h:    reserve u64
    k_rng_dev_h:    reserve u64
    k_ent_vmo_h:    reserve u64
    k_rng_buf:      reserve u8[64]
    k_disp_dev_h:   reserve u64
    k_in_dev_h:     reserve u64
    k_telem_dev_h:  reserve u64
    k_ray_img_h:    reserve u64
    k_ray_job_h:    reserve u64
    k_ray_proc_h:   reserve u64
    k_ray_ctl_h:    reserve u64
    k_ray_sh_con:   reserve u64
    // Escrowed supervision & live handover state
    k_sup_pt_h:            reserve u64
    k_stor_initrd_img_h:   reserve u64
    k_stor_prev_img_h:     reserve u64
    k_stor_escrow_h:       reserve u64
    k_stor_shell_escrow_h: reserve u64
    k_stor_shell_cli_h:    reserve u64
    k_stor_ray_escrow_h:   reserve u64
    k_stor_ray_cli_h:      reserve u64
    k_stor_ho_h:           reserve u64
    k_stor_blob_h:         reserve u64
    k_stor_blob_len:       reserve u64
    k_stor_epoch:          reserve u64
    k_stor_probation:      reserve u64
    k_stor_recoveries:     reserve u64
    k_net_initrd_img_h:    reserve u64
    k_net_prev_img_h:      reserve u64
    k_net_escrow_a_h:      reserve u64
    k_net_escrow_s_h:      reserve u64
    k_net_ho_h:            reserve u64
    k_net_blob_h:          reserve u64
    k_net_blob_len:        reserve u64
    k_net_blob_socks:      reserve u64
    k_net_epoch:           reserve u64
    k_net_probation:       reserve u64
    k_net_recoveries:      reserve u64
    k_ho_msg_tx:           reserve u8[handover.HandoverControlMsg.SIZE]
    k_ho_msg_rx:           reserve u8[handover.HandoverControlMsg.SIZE]
    k_ho_grants:           reserve u8[8 * st.HandleGrant.SIZE]
    k_ho_sock_h:           reserve u64[64]
    k_ho_ev_buf:           reserve u8[ipc.PortEvent.SIZE]
    k_ho_desc:             reserve u8[ipc.ChanMsgDesc.SIZE]
    k_ho_rx_h:             reserve u64[8]
end

region text, exec, align=16
    // overseer_scale_quota(arg0=min_bytes, arg1=ram_shift, arg2=max_bytes) -> ret0=page-aligned quota
    // Scales Job memory quota proportionally from live RubySysPage.mem_total_bytes!
    align 4
    overseer_scale_quota:
        do
            let in_min @ abi.arg0, in_sh @ abi.arg1, in_max @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            movi @t0, typ.SYSPAGE_VA
            t1 = mem64[t0 + spg.RubySysPage.mem_total_bytes]
            if_arch x86
                mov ecx, @in_sh:32
                shr @t1, cl
            elseif_arch aarch64
                lsr @t1, @t1, @in_sh
            end
            movi @t0, typ.PAGE_MASK
            t1 &= t0
            if t1 <u in_min then
                t1 := in_min
            end
            if t1 >u in_max then
                t1 := in_max
            end
            r0 := t1
            ret
        end

    // log_cstr(arg0=cstr) — write NUL-terminated string to pre-wired Console Stream (Slot 4)
    align 4
    log_cstr:
        do
            let s @ abi.s0, n @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, align 16
                s = a0
                n = 0
                while n <u 240 do
                    t0 = mem8[s + n]
                    if t0 == 0 then
                        break
                    end
                    n += 1
                end
                a0 = sc.SYS_STREAM_WRITE
                movi @a1, H_CONSOLE
                a2 := s
                a3 := n
                invoke usys.u_syscall5
            end
            ret
        end

    // con_write_verbose(arg0=cstr) — write routine status line only when SYSPAGE_BOOT_VERBOSE is set
    align 4
    con_write_verbose:
        do
            let s @ abi.s0, a0 @ abi.arg0, r0 @ abi.ret0
            frame save abi.lr, abi.s0, align 16
                s := a0
                invoke btui.is_verbose
                if r0 ~= 0 then
                    a0 := s
                    invoke log_cstr
                end
            end
            ret
        end

    // log_tui_shutdown(arg0=verbose_cstr, arg1=tui_cstr) — verbose log or single crisp TUI exit line
    align 4
    log_tui_shutdown:
        do
            let vstr @ abi.s0, tstr @ abi.s1, a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0
            frame save abi.lr, abi.s0, abi.s1, align 16
                vstr := a0
                tstr := a1
                invoke btui.is_verbose
                if r0 ~= 0 then
                    a0 := vstr
                    invoke log_cstr
                else
                    invoke btui.is_tui
                    if r0 ~= 0 then
                        a0 := tstr
                        invoke log_cstr
                    end
                end
            end
            ret
        end

    // fail_step(arg0=step_digit_char) -> noreturn (exits PID 1 with nonzero error code!)
    align 4
    fail_step:
        do
            let cval @ abi.s0, a0 @ abi.arg0, a1 @ abi.arg1
            cval = a0
            addr @a0, msg_fail
            invoke log_cstr
            addr @a0, digit_buf
            mem8[a0 + 0] = cval
            a1 = 0
            mem8[a0 + 1] = a1
            invoke log_cstr
            addr @a0, msg_nl
            invoke log_cstr
            a0 = sc.SYS_PROC_EXIT
            a1 = 1
            invoke usys.u_syscall5
        end

    // wait_proc_done(arg0=proc_h, arg1=out_frec_va) -> ret0=OK or err
    align 4
    wait_proc_done:
        do
            let ph @ abi.s0, out @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                ph = a0
                out = a1
            .wp_loop:
                a0 = sc.SYS_PROC_FAULT_INFO
                a1 := ph
                a2 := out
                invoke usys.u_syscall5
                t1 = err.ERR_AGAIN
                if r1 == t1 then
                    a0 = sc.SYS_THREAD_YIELD
                    invoke usys.u_syscall5
                    goto .wp_loop
                end
                r0 := r1
            end
            ret
        end

    // unmap_waiter_thread(arg0=futex_va) — parks in futex_wait until overseer vm_unmaps the VMA -> expects ERR_FAULT!
    align 4
    unmap_waiter_thread:
        do
            let fva @ abi.s0, a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r1 @ abi.ret1, t0 @ abi.t0
            fva = a0
            addr @t0, unmap_rdy
            a0 = 1
            mem64[t0] = a0
            a0 = sc.SYS_FUTEX_WAIT
            a1 := fva
            a2 = 0
            a3 = 0
            invoke usys.u_syscall5
            addr @t0, unmap_res
            mem64[t0] = r1
            a0 = sc.SYS_THREAD_EXIT
            invoke usys.u_syscall5
        end

    // fpu_sentinel_thread() — loads distinct SIMD sentinel into xmm0/v0, yields/spins across preemption, checks preservation!
    align 4
    fpu_sentinel_thread:
        do
            let i @ abi.s0, a0 @ abi.arg0, t0 @ abi.t0, t1 @ abi.t1
            if_arch x86
                mov rax, 0x1122334455667788
                movq xmm0, rax
            elseif_arch aarch64
                movz x9, 0x7788
                movk x9, 0x5566, lsl 16
                movk x9, 0x3344, lsl 32
                movk x9, 0x1122, lsl 48
                fmov d0, x9
            end
            i = 0
            while i <u 20 do
                a0 = sc.SYS_THREAD_YIELD
                invoke usys.u_syscall5
                i += 1
            end
            if_arch x86
                movq rax, xmm0
                mov rdx, 0x1122334455667788
                cmp rax, rdx
                je .fpu_s_ok
                lea r10, [rel fpu_bad]
                mov qword [r10], 1
            .fpu_s_ok:
            elseif_arch aarch64
                fmov x9, d0
                movz x10, 0x7788
                movk x10, 0x5566, lsl 16
                movk x10, 0x3344, lsl 32
                movk x10, 0x1122, lsl 48
                cmp x9, x10
                b.eq .fpu_s_ok
                adrp x10, fpu_bad
                add x10, x10, (fpu_bad & 0xfff)
                mov x9, 1
                str x9, [x10]
            .fpu_s_ok:
            end
            addr @t0, fpu_done
            t1 = 1
            mem64[t0] = t1
            a0 = sc.SYS_THREAD_EXIT
            invoke usys.u_syscall5
        end

_start:
    do
        let r_a @ abi.s0, r_b @ abi.s1, r_c @ abi.s2, r_d @ abi.s3, r_e @ abi.s4
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

        r_a = a0                                // preserve entry_arg (1=M4, 2=M5)

        // If entry_arg == 0 (normal initrd boot, no --ktest flag), run PID 1 overseer!
        if r_a == 0 then
            addr @a0, msg_boot
            invoke con_write_verbose
            invoke run_pid1_overseer
            a0 = sc.SYS_PROC_EXIT
            a1 = 0
            invoke usys.u_syscall5
        end
        addr @a0, msg_boot
        invoke log_cstr
        // If entry_arg == 2 (--ktest=m5), jump to full M5 + B4 + Console suite!
        if r_a == 2 then
            invoke run_m5_suite
            a0 = sc.SYS_PROC_EXIT
            a1 = 0
            invoke usys.u_syscall5
        end
        // If entry_arg == 3 (--ktest=m6), jump to M6 VirtIO + DmaBuf + GFS + Display + B1/B2/B5 suite!
        if r_a == 3 then
            invoke run_m6_suite
            a0 = sc.SYS_PROC_EXIT
            a1 = 0
            invoke usys.u_syscall5
        end
        // If entry_arg == 4 (--ktest=m6a), Guest A netd server + crash-restart supervisor!
        if r_a == 4 then
            invoke run_m6_net_guest_a
            a0 = sc.SYS_PROC_EXIT
            a1 = 0
            invoke usys.u_syscall5
        end
        // If entry_arg == 5 (--ktest=m6b), Guest B netd client supervisor!
        if r_a == 5 then
            invoke run_m6_net_guest_b
            a0 = sc.SYS_PROC_EXIT
            a1 = 0
            invoke usys.u_syscall5
        end
        // If entry_arg == 6 (--ktest=m7), M7 SPSC Port Ring + Hydro Pilot + 2x Bench suite!
        if r_a == 6 then
            invoke run_m7_suite
            a0 = sc.SYS_PROC_EXIT
            a1 = 0
            invoke usys.u_syscall5
        end

        // =====================================================================
        // TEST 1: RubySysPage RO Mapping + SeqLock Clock Monotonicity
        // =====================================================================
        movi @r_a, typ.SYSPAGE_VA
        t0 = mem64[r_a + spg.RubySysPage.magic]
        movi @t1, spg.SYSPAGE_MAGIC
        if t0 ~= t1 then
            a0 = '1'
            invoke fail_step
        end
        t0:32 = mem32[r_a + spg.RubySysPage.abi_version]
        if t0:32 ~= spg.SYSPAGE_ABI_VERSION then
            a0 = '1'
            invoke fail_step
        end
        t0:32 = mem32[r_a + spg.RubySysPage.page_size]
        movi @t1, typ.PAGE_SIZE
        if t0:32 ~= t1:32 then
            a0 = '1'
            invoke fail_step
        end
        invoke usys.u_clock_monotonic
        r_b := r0                                // prev_ns
        r_c = 0
        while r_c <u 2000 do
            invoke usys.u_clock_monotonic
            if r0 <u r_b then
                a0 = '1'
                invoke fail_step
            end
            r_b := r0
            r_c += 1
        end
        // Cross-check against SYS_CLOCK_MONOTONIC
        a0 = sc.SYS_CLOCK_MONOTONIC
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '1'
            invoke fail_step
        end
        addr @a0, msg_t1_ok
        invoke log_cstr

        // =====================================================================
        // TEST 2: Capability Handles, Attenuation, Generation Reuse & Syscall Matrix
        // =====================================================================
        // Unknown syscall 0x69 -> (0, ERR_UNSUPPORTED)
        a0 = 0x69
        invoke usys.u_syscall5
        t1 = err.ERR_UNSUPPORTED
        if r1 ~= t1 then
            a0 = '2'
            invoke fail_step
        end
        // Inspect Root Job handle -> kind == OBJ_JOB (1)
        a0 = sc.SYS_HANDLE_INSPECT
        movi @a1, H_ROOT_JOB
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '2'
            invoke fail_step
        end
        t0 = r0
        t0 &= 0xffff
        if t0 ~= typ.OBJ_JOB then
            a0 = '2'
            invoke fail_step
        end
        // Dup Root Job attenuated to RIGHT_INSPECT | RIGHT_DUP only
        a0 = sc.SYS_HANDLE_DUP
        movi @a1, H_ROOT_JOB
        a2 = typ.RIGHT_INSPECT | typ.RIGHT_DUP
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '2'
            invoke fail_step
        end
        r_a := r0                                // dup'd attenuated handle
        // Attempt rights escalation -> must fail with ERR_INVAL (per M5 error matrix)!
        a0 = sc.SYS_HANDLE_DUP
        a1 := r_a
        a2 = typ.RIGHT_INSPECT | typ.RIGHT_CONTROL
        invoke usys.u_syscall5
        t1 = err.ERR_INVAL
        if r1 ~= t1 then
            a0 = '2'
            invoke fail_step
        end
        // Close dup'd handle, then verify stale handle returns ERR_BAD_HANDLE (generation check!)
        a0 = sc.SYS_HANDLE_CLOSE
        a1 := r_a
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '2'
            invoke fail_step
        end
        a0 = sc.SYS_HANDLE_INSPECT
        a1 := r_a
        invoke usys.u_syscall5
        t1 = err.ERR_BAD_HANDLE
        if r1 ~= t1 then
            a0 = '2'
            invoke fail_step
        end
        addr @a0, msg_t2_ok
        invoke log_cstr

        // =====================================================================
        // TEST 3: Zero-Overcommit Admission, Job Quotas & Strict W^X Sealing
        // =====================================================================
        a0 = sc.SYS_JOB_CREATE
        movi @a1, H_ROOT_JOB
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '3'
            invoke fail_step
        end
        r_a := r0                                // quota_job_h

        // Cap quota_job_h at 16 KiB
        addr @t0, quota_buf
        movi @t1, 16384
        mem64[t0 + st.JobQuotaDesc.mem_limit] = t1
        t1 = 100
        mem32[t0 + st.JobQuotaDesc.cpu_weight] = t1:32
        t1 = 0
        mem32[t0 + st.JobQuotaDesc.max_handles] = t1:32
        mem64[t0 + st.JobQuotaDesc.cpu_mask] = t1
        mem64[t0 + st.JobQuotaDesc.flags] = t1
        a0 = sc.SYS_JOB_SET_QUOTA
        a1 := r_a
        addr @a2, quota_buf
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '3'
            invoke fail_step
        end
        // Request 32 KiB VmObj -> must fail with ERR_QUOTA!
        a0 = sc.SYS_VMOBJ_CREATE
        a1 := r_a
        movi @a2, 32768
        a3 = 0
        invoke usys.u_syscall5
        t1 = err.ERR_QUOTA
        if r1 ~= t1 then
            a0 = '3'
            invoke fail_step
        end
        // Request 4 KiB VmObj -> must succeed!
        a0 = sc.SYS_VMOBJ_CREATE
        a1 := r_a
        a2 = typ.PAGE_SIZE
        a3 = 0
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '3'
            invoke fail_step
        end
        r_b := r0                                // test_vmo_h

        // Attempt RWX map -> must fail with ERR_INVAL!
        movi @a0, H_SELF_SPACE
        a1 = 0
        a2 := r_b
        a3 = 0
        a4 = typ.PAGE_SIZE
        a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE | mm.VM_PROT_EXEC
        invoke usys.u_sys_vm_map
        t1 = err.ERR_INVAL
        if r1 ~= t1 then
            a0 = '3'
            invoke fail_step
        end
        // Attempt RX map BEFORE seal -> must fail with ERR_ACCESS!
        movi @a0, H_SELF_SPACE
        a1 = 0
        a2 := r_b
        a3 = 0
        a4 = typ.PAGE_SIZE
        a5 = mm.VM_PROT_READ | mm.VM_PROT_EXEC
        invoke usys.u_sys_vm_map
        t1 = err.ERR_ACCESS
        if r1 ~= t1 then
            a0 = '3'
            invoke fail_step
        end
        // Map RW, verify seal while writable-mapped fails with ERR_BUSY!
        movi @a0, H_SELF_SPACE
        a1 = 0
        a2 := r_b
        a3 = 0
        a4 = typ.PAGE_SIZE
        a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
        invoke usys.u_sys_vm_map
        if r1 ~= err.OK then
            a0 = '3'
            invoke fail_step
        end
        r_c := r0                                // rw_va
        a0 = sc.SYS_VMOBJ_SEAL_EXEC
        a1 := r_b
        a2 = 0
        invoke usys.u_syscall5
        t1 = err.ERR_BUSY
        if r1 ~= t1 then
            a0 = '3'
            invoke fail_step
        end
        // Unmap RW, seal exec, verify RW map now fails with ERR_ACCESS and RX map succeeds!
        a0 = sc.SYS_VM_UNMAP
        movi @a1, H_SELF_SPACE
        a2 := r_c
        a3 = typ.PAGE_SIZE
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '3'
            invoke fail_step
        end
        a0 = sc.SYS_VMOBJ_SEAL_EXEC
        a1 := r_b
        a2 = 0
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '3'
            invoke fail_step
        end
        movi @a0, H_SELF_SPACE
        a1 = 0
        a2 := r_b
        a3 = 0
        a4 = typ.PAGE_SIZE
        a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
        invoke usys.u_sys_vm_map
        t1 = err.ERR_ACCESS
        if r1 ~= t1 then
            a0 = '3'
            invoke fail_step
        end
        movi @a0, H_SELF_SPACE
        a1 = 0
        a2 := r_b
        a3 = 0
        a4 = typ.PAGE_SIZE
        a5 = mm.VM_PROT_READ | mm.VM_PROT_EXEC
        invoke usys.u_sys_vm_map
        if r1 ~= err.OK then
            a0 = '3'
            invoke fail_step
        end
        addr @a0, msg_t3_ok
        invoke log_cstr

        // =====================================================================
        // TEST 4: Job-Fair Preemptive SMP Scheduling (Job A 1-thread vs Job B 8-threads on CPU 1!)
        // =====================================================================
        // Create shared 4 KiB VmObj and map in overseer at VA_1
        a0 = sc.SYS_VMOBJ_CREATE
        movi @a1, H_ROOT_JOB
        a2 = typ.PAGE_SIZE
        a3 = 0
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '4'
            invoke fail_step
        end
        r_a := r0                                // shared_vmo_h
        movi @a0, H_SELF_SPACE
        a1 = 0
        a2 := r_a
        a3 = 0
        a4 = typ.PAGE_SIZE
        a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
        invoke usys.u_sys_vm_map
        if r1 ~= err.OK then
            a0 = '4'
            invoke fail_step
        end
        r_b := r0                                // shm_va

        // Create Job A & Job B pinned to CPU 1 (cpu_mask = 1<<1 = 2), equal cpu_weight = 100
        a0 = sc.SYS_JOB_CREATE
        movi @a1, H_ROOT_JOB
        invoke usys.u_syscall5
        r_c := r0                                // job_a_h
        a0 = sc.SYS_JOB_CREATE
        movi @a1, H_ROOT_JOB
        invoke usys.u_syscall5
        r_d := r0                                // job_b_h

        addr @t0, quota_buf
        t1 = 0
        mem64[t0 + st.JobQuotaDesc.mem_limit] = t1
        t1 = 100
        mem32[t0 + st.JobQuotaDesc.cpu_weight] = t1:32
        t1 = 0
        mem32[t0 + st.JobQuotaDesc.max_handles] = t1:32
        t1 = 2                                  // pin to CPU 1!
        mem64[t0 + st.JobQuotaDesc.cpu_mask] = t1
        t1 = 0
        mem64[t0 + st.JobQuotaDesc.flags] = t1

        a0 = sc.SYS_JOB_SET_QUOTA
        a1 := r_c
        addr @a2, quota_buf
        invoke usys.u_syscall5
        a0 = sc.SYS_JOB_SET_QUOTA
        a1 := r_d
        addr @a2, quota_buf
        invoke usys.u_syscall5

        // Build HandleGrant[0] = shared_vmo_h -> child Slot 3
        addr @t0, grants_buf
        mem64[t0 + st.HandleGrant.src_handle] = r_a
        t1 = 3
        mem32[t0 + st.HandleGrant.dst_slot] = t1:32
        movi @t1, typ.RIGHT_ALL
        mem32[t0 + st.HandleGrant.rights_mask] = t1:32
        t1 = 0
        mem32[t0 + st.HandleGrant.flags] = t1:32
        mem32[t0 + st.HandleGrant.pad] = t1:32

        // Spawn Job A (mode 1: 1 thread) & Job B (mode 2: 8 threads)
        addr @t0, desc_buf
        addr @t1, grants_buf
        mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
        t1 = 1
        mem32[t0 + st.ProcSpawnDesc.grants_len] = t1:32
        t1 = 0
        mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
        t1 = 1                                  // entry_arg = 1 (Job A spinner)
        mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
        movi @t1, 16384
        mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1

        a0 = sc.SYS_PROC_SPAWN
        a1 := r_c
        movi @a2, H_CHECK_IMG
        addr @a3, desc_buf
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '4'
            invoke fail_step
        end
        r_e := r0                                // proc_a_h

        addr @t0, desc_buf
        t1 = 2                                  // entry_arg = 2 (Job B 8-thread spinner)
        mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
        a0 = sc.SYS_PROC_SPAWN
        a1 := r_d
        movi @a2, H_CHECK_IMG
        addr @a3, desc_buf
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '4'
            invoke fail_step
        end
        r_c := r0                                // reuse r_c = proc_b_h

        // Wait until both Jobs signal ready, then measure over 160 ms (~40 quanta!)
        t0 = mem64[r_b + SHARED_READY]
        while t0 <u 2 do
            a0 = sc.SYS_THREAD_YIELD
            invoke usys.u_syscall5
            t0 = mem64[r_b + SHARED_READY]
        end
        // Reset counters after warmup
        t0 = 0
        mem64[r_b + SHARED_WORK_A] = t0
        mem64[r_b + SHARED_WORK_B] = t0

        a0 = sc.SYS_CLOCK_MONOTONIC
        invoke usys.u_syscall5
        r_d := r0
        movi @t0, 160000000                     // 160 ms measurement window
        r_d += t0
    .wait_fair:
        a0 = sc.SYS_CLOCK_MONOTONIC
        invoke usys.u_syscall5
        if r0 <u r_d then
            a0 = sc.SYS_THREAD_YIELD
            invoke usys.u_syscall5
            goto .wait_fair
        end

        // Stop both Jobs and verify neither starved (work_a > 0, work_b > 0, ratio within 2x — Job-fair 8v1!)
        t0 = 1
        mem64[r_b + SHARED_STOP] = t0

        a0 := r_e
        addr @a1, frec1_buf
        invoke wait_proc_done
        a0 := r_c
        addr @a1, frec2_buf
        invoke wait_proc_done

        t0 = mem64[r_b + SHARED_WORK_A]
        t1 = mem64[r_b + SHARED_WORK_B]
        if t0 == 0 then
            a0 = '4'
            invoke fail_step
        end
        if t1 == 0 then
            a0 = '4'
            invoke fail_step
        end
        // Verify 1-thread Job A got at least 30% of total work (without Job-fair, 8v1 would give <= 11%!)
        a0 = t0
        a0 += t1                                // total
        a1 = t0
        t1 = 100
        a1 *= t1
        if_arch x86
            mov rax, @a1
            xor edx, edx
            div @a0
            mov @a1, rax
        elseif_arch aarch64
            udiv @a1, @a1, @a0
        end
        if a1 <u 30 then
            a0 = '4'
            invoke fail_step
        end
        if a1 >u 70 then
            a0 = '4'
            invoke fail_step
        end
        addr @a0, msg_t4_ok
        invoke log_cstr

        // =====================================================================
        // TEST 5: Cross-VA (VmObj, offset) Futex + Error Matrix + Timeout
        // =====================================================================
        // Unaligned futex VA -> ERR_INVAL
        a0 = sc.SYS_FUTEX_WAIT
        a1 = r_b
        a1 += 1
        a2 = 0
        a3 = 0
        invoke usys.u_syscall5
        t1 = err.ERR_INVAL
        if r1 ~= t1 then
            a0 = 'a'
            invoke fail_step
        end
        // Unmapped futex VA -> ERR_FAULT
        a0 = sc.SYS_FUTEX_WAIT
        movi @a1, 0x0000000012340000
        a2 = 0
        a3 = 0
        invoke usys.u_syscall5
        t1 = err.ERR_FAULT
        if r1 ~= t1 then
            a0 = 'b'
            invoke fail_step
        end
        // Mismatched expected value -> ERR_AGAIN
        t0 = 42
        mem32[r_b + SHARED_FUTEX] = t0:32
        a0 = sc.SYS_FUTEX_WAIT
        a1 = r_b
        a1 += SHARED_FUTEX
        a2 = 99
        a3 = 0
        invoke usys.u_syscall5
        t1 = err.ERR_AGAIN
        if r1 ~= t1 then
            a0 = 'c'
            invoke fail_step
        end
        // Short deadline timeout (10 ms) -> ERR_TIMED_OUT!
        a0 = sc.SYS_CLOCK_MONOTONIC
        invoke usys.u_syscall5
        a3 = r0
        movi @t0, 10000000                      // +10 ms
        a3 += t0
        a0 = sc.SYS_FUTEX_WAIT
        a1 = r_b
        a1 += SHARED_FUTEX
        a2 = 42
        invoke usys.u_syscall5
        t1 = err.ERR_TIMED_OUT
        if r1 ~= t1 then
            a0 = 'd'
            invoke fail_step
        end

        // Cross-VA wake: reset futex word to 0, spawn m4_check (mode 3) mapping SAME VmObj at 0x55000000!
        t0 = 0
        mem32[r_b + SHARED_FUTEX] = t0:32
        mem64[r_b + SHARED_SENTINEL] = t0
        addr @t0, desc_buf
        t1 = 3                                  // entry_arg = 3 (cross-VA futex waker)
        mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
        a0 = sc.SYS_PROC_SPAWN
        movi @a1, H_ROOT_JOB
        movi @a2, H_CHECK_IMG
        addr @a3, desc_buf
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = 'e'
            invoke fail_step
        end
        r_c := r0

        // Wait on VA_1 + SHARED_FUTEX (with 1 s safety deadline)
        a0 = sc.SYS_CLOCK_MONOTONIC
        invoke usys.u_syscall5
        a3 = r0
        movi @t0, 1000000000
        a3 += t0
        a0 = sc.SYS_FUTEX_WAIT
        a1 = r_b
        a1 += SHARED_FUTEX
        a2 = 0
        invoke usys.u_syscall5
        // Either woken cleanly (OK) or waker already flipped 0->1 before park (ERR_AGAIN) — either way sentinel MUST match!
        if r1 ~= err.OK then
            t1 = err.ERR_AGAIN
            if r1 ~= t1 then
                a0 = 'f'
                invoke fail_step
            end
        end
        t0 = mem64[r_b + SHARED_SENTINEL]
        movi @t1, 0xcafebabe12345678
        if t0 ~= t1 then
            a0 = 'g'
            invoke fail_step
        end
        a0 := r_c
        addr @a1, frec1_buf
        invoke wait_proc_done

        // Test 5b: vm_unmap cancels parked futex waiter with ERR_FAULT!
        a0 = sc.SYS_VMOBJ_CREATE
        movi @a1, H_ROOT_JOB
        a2 = typ.PAGE_SIZE
        a3 = 0
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = 'h'
            invoke fail_step
        end
        a2 := r0
        movi @a0, H_SELF_SPACE
        a1 = 0
        a3 = 0
        a4 = typ.PAGE_SIZE
        a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
        invoke usys.u_sys_vm_map
        if r1 ~= err.OK then
            a0 = 'i'
            invoke fail_step
        end
        r_c := r0                               // temp_futex_va
        addr @t0, unmap_res
        t1 = 0
        mem64[t0] = t1
        addr @t0, unmap_rdy
        mem64[t0] = t1

        a0 = sc.SYS_THREAD_CREATE
        movi @a1, H_SELF_PROC
        addr @a2, unmap_waiter_thread
        addr @a3, unmap_stk
        movi @t0, 4080
        a3 += t0
        a4 := r_c
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = 'j'
            invoke fail_step
        end
        // Wait for waiter thread to enter kernel futex_wait, then unmap the VMA!
        addr @t0, unmap_rdy
        t1 = mem64[t0]
        while t1 == 0 do
            a0 = sc.SYS_THREAD_YIELD
            invoke usys.u_syscall5
            addr @t0, unmap_rdy
            t1 = mem64[t0]
        end
        // Yield several times so waiter parks inside futex_wait
        r_d = 0
        while r_d <u 8 do
            a0 = sc.SYS_THREAD_YIELD
            invoke usys.u_syscall5
            r_d += 1
        end
        a0 = sc.SYS_VM_UNMAP
        movi @a1, H_SELF_SPACE
        a2 := r_c
        a3 = typ.PAGE_SIZE
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = 'k'
            invoke fail_step
        end
        // Wait for waiter to record ERR_FAULT
        addr @t0, unmap_res
        t1 = mem64[t0]
        while t1 == 0 do
            a0 = sc.SYS_THREAD_YIELD
            invoke usys.u_syscall5
            addr @t0, unmap_res
            t1 = mem64[t0]
        end
        t0 = err.ERR_FAULT
        if t1 ~= t0 then
            a0 = 'l'
            invoke fail_step
        end

        // Test 5c: Eager FPU/SIMD context preservation across threads (two distinct XMM0/D0 sentinels!)
        addr @t0, fpu_bad
        t1 = 0
        mem64[t0] = t1
        addr @t0, fpu_done
        mem64[t0] = t1
        a0 = sc.SYS_THREAD_CREATE
        movi @a1, H_SELF_PROC
        addr @a2, fpu_sentinel_thread
        addr @a3, fpu_stk
        movi @t0, 4080
        a3 += t0
        a4 = 0
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = 'm'
            invoke fail_step
        end
        if_arch x86
            mov rax, 0xaabbccddeeff0011
            movq xmm0, rax
        elseif_arch aarch64
            movz x9, 0x0011
            movk x9, 0xeeff, lsl 16
            movk x9, 0xccdd, lsl 32
            movk x9, 0xaabb, lsl 48
            fmov d0, x9
        end
        addr @t0, fpu_done
        t1 = mem64[t0]
        while t1 == 0 do
            a0 = sc.SYS_THREAD_YIELD
            invoke usys.u_syscall5
            addr @t0, fpu_done
            t1 = mem64[t0]
        end
        if_arch x86
            movq rax, xmm0
            mov rdx, 0xaabbccddeeff0011
            cmp rax, rdx
            je .fpu_m_ok
            lea r10, [rel fpu_bad]
            mov qword [r10], 1
        .fpu_m_ok:
        elseif_arch aarch64
            fmov x9, d0
            movz x10, 0x0011
            movk x10, 0xeeff, lsl 16
            movk x10, 0xccdd, lsl 32
            movk x10, 0xaabb, lsl 48
            cmp x9, x10
            b.eq .fpu_m_ok
            adrp x10, fpu_bad
            add x10, x10, (fpu_bad & 0xfff)
            mov x9, 1
            str x9, [x10]
        .fpu_m_ok:
        end
        addr @t0, fpu_bad
        t1 = mem64[t0]
        if t1 ~= 0 then
            a0 = 'n'
            invoke fail_step
        end

        addr @a0, msg_t5_ok
        invoke log_cstr

        // =====================================================================
        // TEST 6: B3 Guard-Page Fault, Immutable Non-Destructive FaultRecord & Sibling Isolation
        // =====================================================================
        // Spawn unrelated sibling canary (mode 5) alongside B3 guard-page faulter (mode 4)!
        addr @t0, desc_buf
        t1 = 0
        mem32[t0 + st.ProcSpawnDesc.grants_len] = t1:32
        t1 = 5
        mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
        a0 = sc.SYS_PROC_SPAWN
        movi @a1, H_ROOT_JOB
        movi @a2, H_CHECK_IMG
        addr @a3, desc_buf
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '6'
            invoke fail_step
        end
        r_c := r0                                // canary_h

        // Spawn B3 bottom stack-guard faulter (mode 4, stack_bytes = 16384 -> guard at 0x1fffb000..0x1fffc000!)
        addr @t0, desc_buf
        t1 = 4
        mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
        movi @t1, 16384
        mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1
        a0 = sc.SYS_PROC_SPAWN
        movi @a1, H_ROOT_JOB
        movi @a2, H_CHECK_IMG
        addr @a3, desc_buf
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '6'
            invoke fail_step
        end
        r_d := r0                                // faulter_h

        // Read FaultRecord TWICE and verify byte-identical immutability + FAULT_GUARD_PAGE (3)!
        a0 := r_d
        addr @a1, frec1_buf
        invoke wait_proc_done
        if r0 ~= err.OK then
            a0 = '6'
            invoke fail_step
        end
        a0 = sc.SYS_PROC_FAULT_INFO
        a1 := r_d
        addr @a2, frec2_buf
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '6'
            invoke fail_step
        end

        addr @a0, frec1_buf
        t0:32 = mem32[a0 + tt.FaultRecord.reason]
        if t0:32 ~= tt.FAULT_GUARD_PAGE then
            a0 = '6'
            invoke fail_step
        end
        // Verify exact fault_addr == 0x20000000 - 16384 - 16 = 0x1fffbff0
        t0 = mem64[a0 + tt.FaultRecord.fault_addr]
        movi @t1, 0x000000001fffbff0
        if t0 ~= t1 then
            a0 = '6'
            invoke fail_step
        end
        // Byte-for-byte identity across both reads (non-destructive!)
        addr @a1, frec2_buf
        r_e = 0
        while r_e <u 64 do
            t0 = mem64[a0 + r_e]
            t1 = mem64[a1 + r_e]
            if t0 ~= t1 then
                a0 = '6'
                invoke fail_step
            end
            r_e += 8
        end

        // Verify sibling canary exited cleanly with FAULT_NONE (0)!
        a0 := r_c
        addr @a1, frec1_buf
        invoke wait_proc_done
        if r0 ~= err.OK then
            a0 = '6'
            invoke fail_step
        end
        addr @a0, frec1_buf
        t0:32 = mem32[a0 + tt.FaultRecord.reason]
        if t0:32 ~= tt.FAULT_NONE then
            a0 = '6'
            invoke fail_step
        end

        // Verify reserve-only fault classifies as FAULT_PAGE_UNCOMMITTED (9)!
        addr @t0, desc_buf
        t1 = 6
        mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
        a0 = sc.SYS_PROC_SPAWN
        movi @a1, H_ROOT_JOB
        movi @a2, H_CHECK_IMG
        addr @a3, desc_buf
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '6'
            invoke fail_step
        end
        a0 := r0
        addr @a1, frec1_buf
        invoke wait_proc_done
        addr @a0, frec1_buf
        t0:32 = mem32[a0 + tt.FaultRecord.reason]
        if t0:32 ~= tt.FAULT_PAGE_UNCOMMITTED then
            a0 = '6'
            invoke fail_step
        end

        addr @a0, msg_t6_ok
        invoke log_cstr
        addr @a0, msg_all_ok
        invoke log_cstr

        // Clean PID 1 exit with code 0 -> signals ktest_m4 PASS!
        a0 = sc.SYS_PROC_EXIT
        a1 = 0
        invoke usys.u_syscall5
    end

    // ---- M5 Helper Thread 1: Cross-CPU port_cancel Racer (B4 Matrix #2) ----
    align 4
    m5_cancel_racer_thread:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
        .rc_wait:
            addr @t0, m5_race_go
            t1 = mem64[t0]
            if t1 == 0 then
                a0 = sc.SYS_THREAD_YIELD
                invoke usys.u_syscall5
                goto .rc_wait
            end
            if t1 == 2 then
                a0 = sc.SYS_THREAD_EXIT
                invoke usys.u_syscall5
            end
            // Reset trigger and race port_cancel(m5_race_pt, m5_race_id, 0) against live timer expiry!
            t1 = 0
            mem64[t0] = t1
            a0 = sc.SYS_PORT_CANCEL
            addr @t0, m5_race_pt
            a1 = mem64[t0]
            addr @t0, m5_race_id
            a2 = mem64[t0]
            a3 = 0
            invoke usys.u_syscall5
            addr @t0, m5_race_rc
            mem64[t0] = r1
            addr @t0, m5_race_dn
            t1 = 1
            mem64[t0] = t1
            goto .rc_wait
        end

    // ---- M5 Helper Thread 2: Full-Duplex 32 KiB ByteStream Flood Writer ----
    align 4
    m5_stream_writer_thread:
        do
            let sent @ abi.s0, sh @ abi.s1, i @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            addr @t0, m5_wr_h
            sh = mem64[t0]
            // Fill 1024 B deterministic pattern buffer
            addr @t0, m5_tx_buf
            i = 0
            while i <u 1024 do
                t1 = i
                t1 &= 0xff
                a3 = 0xa5
                t1 ^= a3
                mem8[t0 + i] = t1
                i += 1
            end
            sent = 0
            movi @t1, 32768
            while sent <u t1 do
                i = sent
                i &= 1023
                a0 = sc.SYS_STREAM_WRITE
                a1 := sh
                addr @a2, m5_tx_buf
                a2 += i
                a3 = 1024
                a3 -= i
                invoke usys.u_syscall5
                if r1 == err.OK then
                    sent += r0
                else
                    a0 = sc.SYS_THREAD_YIELD
                    invoke usys.u_syscall5
                end
                movi @t1, 32768
            end
            // Half-close WR side so reader observes clean (0, OK) EOF after draining all 32 KiB!
            a0 = sc.SYS_STREAM_HALF_CLOSE
            a1 := sh
            a2 = ipc.STREAM_SHUT_WR
            invoke usys.u_syscall5
            addr @t0, m5_wr_dn
            t1 = 1
            mem64[t0] = t1
            a0 = sc.SYS_THREAD_EXIT
            invoke usys.u_syscall5
        end

    // =========================================================================
    // run_m5_suite() — Complete M5 + B4 + Console + Single-Port overseer Suite!
    // =========================================================================
    align 4
    run_m5_suite:
        do
            let r_a @ abi.s0, r_b @ abi.s1, r_c @ abi.s2, r_d @ abi.s3, r_e @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                // -------------------------------------------------------------
                // M5 TEST 1/6: B4 Matrix #1 — port_bind on Already-Exited Proc
                //              + Exit Status Preservation + Channel Coalescing!
                // -------------------------------------------------------------
                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 16
                a3 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'A'
                    invoke fail_step
                end
                r_a := r0                               // port_h

                // Spawn Mode 11 child (exits immediately with exit_status = 42!)
                addr @t0, desc_buf
                t1 = 0
                mem32[t0 + st.ProcSpawnDesc.grants_len] = t1:32
                mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
                t1 = 11
                mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
                movi @t1, 16384
                mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1
                a0 = sc.SYS_PROC_SPAWN
                movi @a1, H_ROOT_JOB
                movi @a2, H_CHECK_IMG
                addr @a3, desc_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'A'
                    invoke fail_step
                end
                r_b := r0                               // exited_child_h

                // Wait until child ALREADY exited, verify reason==FAULT_NONE & exit_status==42!
                a0 := r_b
                addr @a1, frec1_buf
                invoke wait_proc_done
                if r0 ~= err.OK then
                    a0 = 'A'
                    invoke fail_step
                end
                addr @t0, frec1_buf
                t1:32 = mem32[t0 + tt.FaultRecord.reason]
                if t1:32 ~= tt.FAULT_NONE then
                    a0 = 'A'
                    invoke fail_step
                end
                t1:32 = mem32[t0 + tt.FaultRecord.exit_status]
                if t1:32 ~= 42 then
                    a0 = 'A'
                    invoke fail_step
                end

                // Now call port_bind AFTER exit -> MUST immediately emit PORT_EV_READY!
                a0 = sc.SYS_PORT_BIND
                a1 := r_a
                a2 := r_b
                a3 = ipc.SIG_PROC_TERMINATED
                movi @a4, 0x11112222
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'A'
                    invoke fail_step
                end
                a0 = sc.SYS_PORT_WAIT
                a1 := r_a
                addr @a2, m5_ev_buf
                a3 = 4
                a4 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'A'
                    invoke fail_step
                end
                if r0 ~= 1 then
                    a0 = 'A'
                    invoke fail_step
                end
                addr @t0, m5_ev_buf
                t1 = mem64[t0 + ipc.PortEvent.user_key]
                movi @a0, 0x11112222
                if t1 ~= a0 then
                    a0 = 'A'
                    invoke fail_step
                end
                t1 = mem16[t0 + ipc.PortEvent.kind]
                if t1 ~= ipc.PORT_EV_READY then
                    a0 = 'A'
                    invoke fail_step
                end
                t1 = mem64[t0 + ipc.PortEvent.result0]
                if t1 ~= ipc.SIG_PROC_TERMINATED then
                    a0 = 'A'
                    invoke fail_step
                end
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_b
                invoke usys.u_syscall5

                // Also verify data-before-bind + EV_F_COALESCED on ChannelEnd!
                a0 = sc.SYS_CHAN_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 8
                a3 = 0
                addr @a4, m5_ends
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'A'
                    invoke fail_step
                end
                addr @t0, m5_ends
                r_b = mem64[t0 + 0]                     // end0
                r_c = mem64[t0 + 8]                     // end1
                // Send 1 msg BEFORE port_bind
                addr @t0, m5_desc
                addr @t1, m5_tx_buf
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                t1 = 0
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = 4
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32
                a0 = sc.SYS_CHAN_SEND
                a1 := r_b
                addr @a2, m5_desc
                invoke usys.u_syscall5
                // Bind end1 -> immediately queues PORT_EV_READY!
                a0 = sc.SYS_PORT_BIND
                a1 := r_a
                a2 := r_c
                a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                movi @a4, 0x22223333
                a5 = 0
                invoke usys.u_syscall5
                // Send 2nd msg BEFORE draining -> coalesces into same slot with EV_F_COALESCED!
                a0 = sc.SYS_CHAN_SEND
                a1 := r_b
                addr @a2, m5_desc
                invoke usys.u_syscall5
                a0 = sc.SYS_PORT_WAIT
                a1 := r_a
                addr @a2, m5_ev_buf
                a3 = 4
                a4 = 0
                invoke usys.u_syscall5
                if r0 ~= 1 then
                    a0 = 'A'
                    invoke fail_step
                end
                addr @t0, m5_ev_buf
                t1 = mem16[t0 + ipc.PortEvent.flags]
                t1 &= ipc.EV_F_COALESCED
                if t1 == 0 then
                    a0 = 'A'
                    invoke fail_step
                end
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_b
                invoke usys.u_syscall5
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_c
                invoke usys.u_syscall5
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_a
                invoke usys.u_syscall5
                addr @a0, msg_m5_1
                invoke log_cstr

                // -------------------------------------------------------------
                // M5 TEST 2/6: B4 Matrix #2 — port_cancel Racing Live port_timer
                //              on -smp 4 (100 iterations, strictly 1 terminal event!)
                // -------------------------------------------------------------
                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 16
                a3 = 0
                invoke usys.u_syscall5
                r_a := r0
                addr @t0, m5_race_pt
                mem64[t0] = r_a
                t1 = 0
                addr @t0, m5_race_go
                mem64[t0] = t1
                addr @t0, m5_race_dn
                mem64[t0] = t1

                a0 = sc.SYS_THREAD_CREATE
                movi @a1, H_SELF_PROC
                addr @a2, m5_cancel_racer_thread
                addr @a3, m5_race_sk
                movi @t0, 4080
                a3 += t0
                a4 = 0
                invoke usys.u_syscall5

                r_b = 0                                 // iteration counter (0..99)
                while r_b <u 100 do
                    a0 = sc.SYS_CLOCK_MONOTONIC
                    invoke usys.u_syscall5
                    // Vary deadline between +0 ns (already expired!) and +2 ms (cancel wins!)
                    t0 = r_b
                    t0 &= 3
                    if t0 == 0 then
                        a2 := r0                        // immediate expiry
                    elseif t0 == 1 then
                        movi @t1, 100000                // +100 us
                        a2 = r0
                        a2 += t1
                    else
                        movi @t1, 5000000               // +5 ms
                        a2 = r0
                        a2 += t1
                    end
                    a0 = sc.SYS_PORT_TIMER
                    a1 := r_a
                    a3 := r_b                           // user_key = iter
                    a4 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        a0 = 'B'
                        invoke fail_step
                    end
                    r_c := r0                           // req_id

                    // Release racer thread on another CPU to race port_cancel!
                    addr @t0, m5_race_id
                    mem64[t0] = r_c
                    addr @t0, m5_race_dn
                    t1 = 0
                    mem64[t0] = t1
                    addr @t0, m5_race_go
                    t1 = 1
                    mem64[t0] = t1

                    // Wait for racer to finish port_cancel
                    addr @t0, m5_race_dn
                    t1 = mem64[t0]
                    while t1 == 0 do
                        a0 = sc.SYS_THREAD_YIELD
                        invoke usys.u_syscall5
                        addr @t0, m5_race_dn
                        t1 = mem64[t0]
                    end

                    // Drain strictly ONE terminal event for req_id!
                    a0 = sc.SYS_PORT_WAIT
                    a1 := r_a
                    addr @a2, m5_ev_buf
                    a3 = 4
                    a4 = 0
                    invoke usys.u_syscall5
                    if r0 ~= 1 then
                        a0 = 'B'
                        invoke fail_step
                    end
                    addr @t0, m5_ev_buf
                    t1 = mem64[t0 + ipc.PortEvent.req_id]
                    if t1 ~= r_c then
                        a0 = 'B'
                        invoke fail_step
                    end
                    // Cross-check return code vs event status: cancel==OK <-> ERR_CANCELED, cancel==ERR_NOT_FOUND <-> OK!
                    addr @a0, m5_race_rc
                    a1 = mem64[a0]
                    t1:32 = mem32[t0 + ipc.PortEvent.status]
                    if a1 == err.OK then
                        a2 = err.ERR_CANCELED
                        if t1:32 ~= a2:32 then
                            a0 = 'B'
                            invoke fail_step
                        end
                    else
                        if t1:32 ~= err.OK then
                            a0 = 'B'
                            invoke fail_step
                        end
                    end
                    r_b += 1
                end
                // Stop racer thread & close port
                addr @t0, m5_race_go
                t1 = 2
                mem64[t0] = t1
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_a
                invoke usys.u_syscall5
                addr @a0, msg_m5_2
                invoke log_cstr

                // -------------------------------------------------------------
                // M5 TEST 3/6: B4 Matrix #3 — CQ Saturation (ERR_AGAIN, 0 drops)
                //              & port_wait ERR_FAULT Event Preservation!
                // -------------------------------------------------------------
                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 8                                  // exact cap = 8
                a3 = 0
                invoke usys.u_syscall5
                r_a := r0

                // Arm 8 immediately-expiring timers -> fills all 8 CQ slots!
                r_b = 0
                while r_b <u 8 do
                    a0 = sc.SYS_PORT_TIMER
                    a1 := r_a
                    a2 = 1                              // already elapsed
                    a3 := r_b
                    a4 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        a0 = 'C'
                        invoke fail_step
                    end
                    r_b += 1
                end
                // 9th timer MUST fail synchronously with ERR_AGAIN!
                a0 = sc.SYS_PORT_TIMER
                a1 := r_a
                a2 = 1
                a3 = 99
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_AGAIN
                if r1 ~= t1 then
                    a0 = 'C'
                    invoke fail_step
                end
                // Calling port_wait with invalid user buffer -> ERR_FAULT with ZERO lost events!
                a0 = sc.SYS_PORT_WAIT
                a1 := r_a
                a2 = 0x100                              // unmapped null-guard address!
                a3 = 8
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_FAULT
                if r1 ~= t1 then
                    a0 = 'C'
                    invoke fail_step
                end
                // Now drain all 8 preserved events cleanly!
                a0 = sc.SYS_PORT_WAIT
                a1 := r_a
                addr @a2, m5_ev_buf
                a3 = 8
                a4 = 0
                invoke usys.u_syscall5
                if r0 ~= 8 then
                    a0 = 'C'
                    invoke fail_step
                end
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_a
                invoke usys.u_syscall5
                addr @a0, msg_m5_3
                invoke log_cstr

                // -------------------------------------------------------------
                // M5 TEST 4/6: ChannelEnd Atomic Move-on-Enqueue, ERR_RANGE,
                //              ERR_AGAIN Preservation & Drain-Before-PEER_CLOSED!
                // -------------------------------------------------------------
                a0 = sc.SYS_CHAN_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 2                                  // depth = 2
                a3 = 0
                addr @a4, m5_ends
                invoke usys.u_syscall5
                addr @t0, m5_ends
                r_a = mem64[t0 + 0]                     // tx_end
                r_b = mem64[t0 + 8]                     // rx_end

                // Create a VmObj handle to move across the channel!
                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_ROOT_JOB
                a2 = typ.PAGE_SIZE
                a3 = 0
                invoke usys.u_syscall5
                r_c := r0                               // vmo_h1
                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_ROOT_JOB
                a2 = typ.PAGE_SIZE
                a3 = 0
                invoke usys.u_syscall5
                r_d := r0                               // vmo_h2 (for full-queue preservation test!)

                // Attempt send with flags == 0 (missing GRANT_MOVE) -> ERR_INVAL!
                addr @t0, m5_grants
                mem64[t0 + st.HandleGrant.src_handle] = r_c
                t1 = 0
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = 0                                  // missing GRANT_MOVE!
                mem32[t0 + st.HandleGrant.flags] = t1:32
                mem32[t0 + st.HandleGrant.pad] = t1:32

                addr @t0, m5_desc
                addr @t1, m5_tx_buf
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                addr @t1, m5_grants
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = 8
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                t1 = 1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_SEND
                a1 := r_a
                addr @a2, m5_desc
                invoke usys.u_syscall5
                t1 = err.ERR_INVAL
                if r1 ~= t1 then
                    a0 = 'D'
                    invoke fail_step
                end

                // Valid GRANT_MOVE send #1 (8 bytes + moved vmo_h1)
                addr @t0, m5_tx_buf
                movi @t1, 0x1122334455667788
                mem64[t0] = t1
                addr @t0, m5_grants
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                a0 = sc.SYS_CHAN_SEND
                a1 := r_a
                addr @a2, m5_desc
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'D'
                    invoke fail_step
                end
                // Verify vmo_h1 was atomically removed from sender table (-> ERR_BAD_HANDLE)!
                a0 = sc.SYS_HANDLE_INSPECT
                a1 := r_c
                invoke usys.u_syscall5
                t1 = err.ERR_BAD_HANDLE
                if r1 ~= t1 then
                    a0 = 'D'
                    invoke fail_step
                end

                // Send #2 (0 handles, 8 bytes) -> fills depth=2 queue!
                addr @t0, m5_desc
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                a0 = sc.SYS_CHAN_SEND
                a1 := r_a
                addr @a2, m5_desc
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'D'
                    invoke fail_step
                end

                // Send #3 with vmo_h2 on FULL queue -> ERR_AGAIN leaving vmo_h2 100% INTACT!
                addr @t0, m5_grants
                mem64[t0 + st.HandleGrant.src_handle] = r_d
                addr @t0, m5_desc
                t1 = 1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                a0 = sc.SYS_CHAN_SEND
                a1 := r_a
                addr @a2, m5_desc
                invoke usys.u_syscall5
                t1 = err.ERR_AGAIN
                if r1 ~= t1 then
                    a0 = 'D'
                    invoke fail_step
                end
                a0 = sc.SYS_HANDLE_INSPECT
                a1 := r_d
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'D'
                    invoke fail_step
                end

                // Close tx_end BEFORE receiving -> receiver MUST drain both queued msgs before ERR_PEER_CLOSED!
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_a
                invoke usys.u_syscall5

                // Undersized recv buffer (bytes_len = 4 < 8) -> ERR_RANGE leaving msg #1 queued!
                addr @t0, m5_desc
                addr @t1, m5_rx_buf
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                addr @t1, m5_rx_h
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = 4
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                t1 = 8
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                a0 = sc.SYS_CHAN_RECV
                a1 := r_b
                addr @a2, m5_desc
                invoke usys.u_syscall5
                t1 = err.ERR_RANGE
                if r1 ~= t1 then
                    a0 = 'D'
                    invoke fail_step
                end

                // Full recv #1 -> receives 8 bytes + 1 moved VmObj handle!
                addr @t0, m5_desc
                t1 = 64
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                a0 = sc.SYS_CHAN_RECV
                a1 := r_b
                addr @a2, m5_desc
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'D'
                    invoke fail_step
                end
                // Verify packed (8 | (1 << 32)) + payload + received handle inspectable!
                t0 = r0
                movi @t1, 0xffffffff
                t0 &= t1
                if t0 ~= 8 then
                    a0 = 'D'
                    invoke fail_step
                end
                t0 = r0
                t0 >>= 32
                if t0 ~= 1 then
                    a0 = 'D'
                    invoke fail_step
                end
                addr @t0, m5_rx_h
                a1 = mem64[t0]
                a0 = sc.SYS_HANDLE_INSPECT
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'D'
                    invoke fail_step
                end
                // Drain msg #2, then 3rd recv MUST return ERR_PEER_CLOSED!
                a0 = sc.SYS_CHAN_RECV
                a1 := r_b
                addr @a2, m5_desc
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'D'
                    invoke fail_step
                end
                a0 = sc.SYS_CHAN_RECV
                a1 := r_b
                addr @a2, m5_desc
                invoke usys.u_syscall5
                t1 = err.ERR_PEER_CLOSED
                if r1 ~= t1 then
                    a0 = 'D'
                    invoke fail_step
                end
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_b
                invoke usys.u_syscall5
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_d
                invoke usys.u_syscall5
                addr @a0, msg_m5_4
                invoke log_cstr

                // -------------------------------------------------------------
                // M5 TEST 5/6: ByteStream 32 KiB Flood Through 4 KiB Ring +
                //              STREAM_SHUT_WR Clean EOF + STREAM_ABORT + SHUT_RD!
                // -------------------------------------------------------------
                a0 = sc.SYS_STREAM_CREATE
                movi @a1, H_ROOT_JOB
                a2 = typ.PAGE_SIZE                      // 4 KiB ring!
                a3 = 0
                addr @a4, m5_ends
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'E'
                    invoke fail_step
                end
                addr @t0, m5_ends
                r_a = mem64[t0 + 0]                     // writer end
                r_b = mem64[t0 + 8]                     // reader end

                addr @t0, m5_wr_h
                mem64[t0] = r_a
                addr @t0, m5_wr_dn
                t1 = 0
                mem64[t0] = t1

                a0 = sc.SYS_THREAD_CREATE
                movi @a1, H_SELF_PROC
                addr @a2, m5_stream_writer_thread
                addr @a3, m5_wr_sk
                movi @t0, 4080
                a3 += t0
                a4 = 0
                invoke usys.u_syscall5

                // Drain all 32 KiB, verify EVERY byte matches (idx & 0xFF) ^ 0xA5, then observe clean (0, OK) EOF!
                r_c = 0                                 // total bytes verified
            .st_drain:
                a0 = sc.SYS_STREAM_READ
                a1 := r_b
                addr @a2, m5_rx_buf
                a3 = 1024
                invoke usys.u_syscall5
                if r1 == err.OK then
                    if r0 == 0 then
                        goto .st_eof
                    end
                    // Verify every received byte
                    r_d = 0
                    addr @a2, m5_rx_buf
                    while r_d <u r0 do
                        t0 = mem8[a2 + r_d]
                        t1 = r_c
                        t1 &= 0xff
                        a3 = 0xa5
                        t1 ^= a3
                        if t0 ~= t1 then
                            a0 = 'E'
                            invoke fail_step
                        end
                        r_c += 1
                        r_d += 1
                    end
                    goto .st_drain
                end
                t1 = err.ERR_AGAIN
                if r1 == t1 then
                    a0 = sc.SYS_THREAD_YIELD
                    invoke usys.u_syscall5
                    goto .st_drain
                end
                a0 = 'E'
                invoke fail_step
            .st_eof:
                movi @t1, 32768
                if r_c ~= t1 then
                    a0 = 'E'
                    invoke fail_step
                end
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_a
                invoke usys.u_syscall5
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_b
                invoke usys.u_syscall5

                // Verify STREAM_ABORT overrides buffered bytes -> immediate ERR_PEER_CLOSED!
                a0 = sc.SYS_STREAM_CREATE
                movi @a1, H_ROOT_JOB
                a2 = typ.PAGE_SIZE
                a3 = 0
                addr @a4, m5_ends
                invoke usys.u_syscall5
                addr @t0, m5_ends
                r_a = mem64[t0 + 0]
                r_b = mem64[t0 + 8]
                a0 = sc.SYS_STREAM_WRITE
                a1 := r_a
                addr @a2, m5_tx_buf
                a3 = 64
                invoke usys.u_syscall5
                a0 = sc.SYS_STREAM_HALF_CLOSE
                a1 := r_a
                a2 = ipc.STREAM_ABORT
                invoke usys.u_syscall5
                a0 = sc.SYS_STREAM_READ
                a1 := r_b
                addr @a2, m5_rx_buf
                a3 = 64
                invoke usys.u_syscall5
                t1 = err.ERR_PEER_CLOSED
                if r1 ~= t1 then
                    a0 = 'E'
                    invoke fail_step
                end
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_a
                invoke usys.u_syscall5
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_b
                invoke usys.u_syscall5
                addr @a0, msg_m5_5
                invoke log_cstr

                // -------------------------------------------------------------
                // M5 TEST 6/6: overseer Single-Port Supervision + Console Pairing
                //              (ByteStream 8 KiB flood + ChannelEnd CON_RESIZE)
                // -------------------------------------------------------------
                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 16
                a3 = 0
                invoke usys.u_syscall5
                r_a := r0                               // overseer's ONE Port!

                // Create Console ByteStream [con_k, con_c] and Control ChannelEnd [ctl_k, ctl_c]
                a0 = sc.SYS_STREAM_CREATE
                movi @a1, H_ROOT_JOB
                a2 = typ.PAGE_SIZE
                a3 = 0
                addr @a4, m5_ends
                invoke usys.u_syscall5
                addr @t0, m5_ends
                r_b = mem64[t0 + 0]                     // con_k (overseer)
                r_c = mem64[t0 + 8]                     // con_c (moved to child Slot 3!)

                a0 = sc.SYS_CHAN_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 8
                a3 = 0
                addr @a4, m5_ends
                invoke usys.u_syscall5
                addr @t0, m5_ends
                r_d = mem64[t0 + 0]                     // ctl_k (overseer)
                r_e = mem64[t0 + 8]                     // ctl_c (moved to child Slot 4!)

                // Pre-wire HandleGrant[0..1] with GRANT_MOVE!
                addr @t0, grants_buf
                mem64[t0 + st.HandleGrant.src_handle] = r_c
                t1 = 3
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                t0 += st.HandleGrant.SIZE
                mem64[t0 + st.HandleGrant.src_handle] = r_e
                t1 = 4
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                addr @t0, desc_buf
                addr @t1, grants_buf
                mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
                t1 = 2
                mem32[t0 + st.ProcSpawnDesc.grants_len] = t1:32
                t1 = 0
                mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
                t1 = 10                                 // Mode 10: Console child!
                mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
                movi @t1, 16384
                mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1

                a0 = sc.SYS_PROC_SPAWN
                movi @a1, H_ROOT_JOB
                movi @a2, H_CHECK_IMG
                addr @a3, desc_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'F'
                    invoke fail_step
                end
                r_c := r0                               // child_proc_h (con_c was moved!)

                // Bind con_k (key=1), ctl_k (key=2), child_proc_h (key=3) to overseer's single Port!
                a0 = sc.SYS_PORT_BIND
                a1 := r_a
                a2 := r_b
                a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                a4 = 1
                a5 = 0
                invoke usys.u_syscall5

                a0 = sc.SYS_PORT_BIND
                a1 := r_a
                a2 := r_d
                a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                a4 = 2
                a5 = 0
                invoke usys.u_syscall5

                a0 = sc.SYS_PORT_BIND
                a1 := r_a
                a2 := r_c
                a3 = ipc.SIG_PROC_TERMINATED
                a4 = 3
                a5 = 0
                invoke usys.u_syscall5

                // Single-Port Event Loop: wait for "ready", send CON_RESIZE, drain 8 KiB, send "stop", observe exit=7!
                r_e = 0                                 // console bytes drained (target 8192)
            .k_loop:
                a0 = sc.SYS_PORT_WAIT
                a1 := r_a
                addr @a2, m5_ev_buf
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'F'
                    invoke fail_step
                end
                addr @t0, m5_ev_buf
                t1 = mem64[t0 + ipc.PortEvent.user_key]
                if t1 == 2 then
                    // Control channel readable -> read "ready" and send CON_RESIZE(120x40)!
                    addr @a2, m5_desc
                    addr @t0, m5_rx_buf
                    mem64[a2 + ipc.ChanMsgDesc.bytes_ptr] = t0
                    t1 = 0
                    mem64[a2 + ipc.ChanMsgDesc.handles_ptr] = t1
                    t1 = 64
                    mem32[a2 + ipc.ChanMsgDesc.bytes_len] = t1:32
                    t1 = 0
                    mem32[a2 + ipc.ChanMsgDesc.handles_len] = t1:32
                    a0 = sc.SYS_CHAN_RECV
                    a1 := r_d
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        // Send ConsoleResizeMsg (120 x 40)
                        addr @t0, m5_tx_buf
                        t1 = ipc.CON_RESIZE
                        mem32[t0 + ipc.ConsoleResizeMsg.kind] = t1:32
                        t1 = 120
                        mem16[t0 + ipc.ConsoleResizeMsg.cols] = t1
                        t1 = 40
                        mem16[t0 + ipc.ConsoleResizeMsg.rows] = t1
                        movi @t1, 960
                        mem32[t0 + ipc.ConsoleResizeMsg.px_w] = t1:32
                        movi @t1, 640
                        mem32[t0 + ipc.ConsoleResizeMsg.px_h] = t1:32
                        addr @a2, m5_desc
                        mem64[a2 + ipc.ChanMsgDesc.bytes_ptr] = t0
                        t1 = ipc.ConsoleResizeMsg.SIZE
                        mem32[a2 + ipc.ChanMsgDesc.bytes_len] = t1:32
                        t1 = 0
                        mem32[a2 + ipc.ChanMsgDesc.handles_len] = t1:32
                        a0 = sc.SYS_CHAN_SEND
                        a1 := r_d
                        invoke usys.u_syscall5
                    end
                    goto .k_loop
                elseif t1 == 1 then
                    // Console ByteStream readable -> drain until EAGAIN!
                .con_drain:
                    a0 = sc.SYS_STREAM_READ
                    a1 := r_b
                    addr @a2, m5_rx_buf
                    a3 = 1024
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        if r0 ~= 0 then
                            r_e += r0
                            movi @t1, 8192
                            if r_e == t1 then
                                // All 8 KiB console output drained -> send "stop" on ctl_k!
                                addr @t0, m5_tx_buf
                                t1 = 's'
                                mem8[t0 + 0] = t1
                                t1 = 't'
                                mem8[t0 + 1] = t1
                                t1 = 'o'
                                mem8[t0 + 2] = t1
                                t1 = 'p'
                                mem8[t0 + 3] = t1
                                addr @a2, m5_desc
                                mem64[a2 + ipc.ChanMsgDesc.bytes_ptr] = t0
                                t1 = 4
                                mem32[a2 + ipc.ChanMsgDesc.bytes_len] = t1:32
                                t1 = 0
                                mem32[a2 + ipc.ChanMsgDesc.handles_len] = t1:32
                                a0 = sc.SYS_CHAN_SEND
                                a1 := r_d
                                invoke usys.u_syscall5
                            end
                            goto .con_drain
                        end
                    end
                    goto .k_loop
                elseif t1 == 3 then
                    // Child terminated! Verify 8 KiB received + FaultRecord (FAULT_NONE, exit_status == 7)!
                    movi @t1, 8192
                    if r_e ~= t1 then
                        a0 = 'F'
                        invoke fail_step
                    end
                    a0 = sc.SYS_PROC_FAULT_INFO
                    a1 := r_c
                    addr @a2, frec1_buf
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        a0 = 'F'
                        invoke fail_step
                    end
                    addr @t0, frec1_buf
                    t1:32 = mem32[t0 + tt.FaultRecord.reason]
                    if t1:32 ~= tt.FAULT_NONE then
                        a0 = 'F'
                        invoke fail_step
                    end
                    t1:32 = mem32[t0 + tt.FaultRecord.exit_status]
                    if t1:32 ~= 7 then
                        a0 = 'F'
                        invoke fail_step
                    end
                    // Because child's ctl_c was GRANT_MOVEd and closed on exit, ctl_k MUST see ERR_PEER_CLOSED!
                    addr @a2, m5_desc
                    addr @t0, m5_rx_buf
                    mem64[a2 + ipc.ChanMsgDesc.bytes_ptr] = t0
                    t1 = 64
                    mem32[a2 + ipc.ChanMsgDesc.bytes_len] = t1:32
                    t1 = 0
                    mem32[a2 + ipc.ChanMsgDesc.handles_len] = t1:32
                    a0 = sc.SYS_CHAN_RECV
                    a1 := r_d
                    invoke usys.u_syscall5
                    t1 = err.ERR_PEER_CLOSED
                    if r1 ~= t1 then
                        a0 = 'F'
                        invoke fail_step
                    end
                    goto .m5_done
                end
                goto .k_loop

            .m5_done:
                addr @a0, msg_m5_6
                invoke log_cstr
                addr @a0, msg_m5_all
                invoke log_cstr
            end
            ret
        end

    // =========================================================================
    // run_m6_suite() — M6 Commit 1: Modern VirtIO-Rng/Blk, DmaBuf SG, Lease & B5!
    // =========================================================================
    align 4
    run_m6_suite:
        do
            let r_a @ abi.s0, r_b @ abi.s1, r_c @ abi.s2, r_d @ abi.s3, r_e @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                // -------------------------------------------------------------
                // M6 TEST 1/3: Modern VirtIO-Rng entropy + VirtIO-Blk dev_query!
                // -------------------------------------------------------------
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_RNG
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '1'
                    invoke fail_step
                end
                r_a := r0                               // rng_h

                // Zero m6_rng[0..32) and read 32 bytes from real VirtIO-Rng!
                addr @t0, m6_rng
                t1 = 0
                mem64[t0 + 0] = t1
                mem64[t0 + 8] = t1
                mem64[t0 + 16] = t1
                mem64[t0 + 24] = t1
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_a
                a2 = devt.DEV_OP_RNG_READ
                addr @a3, m6_rng
                a4 = 32
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '1'
                    invoke fail_step
                end
                if r0 ~= 32 then
                    a0 = '1'
                    invoke fail_step
                end
                addr @t0, m6_rng
                t1 = mem64[t0 + 0]
                a0 = mem64[t0 + 8]
                t1 |= a0
                a0 = mem64[t0 + 16]
                t1 |= a0
                a0 = mem64[t0 + 24]
                t1 |= a0
                if t1 == 0 then
                    a0 = '1'
                    invoke fail_step
                end
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_a
                invoke usys.u_syscall5

                // Open DEV_KIND_BLK and inspect DevInfo!
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_BLK
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '1'
                    invoke fail_step
                end
                r_a := r0                               // blk_h
                a0 = sc.SYS_DEV_QUERY
                a1 := r_a
                addr @a2, m6_info
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '1'
                    invoke fail_step
                end
                addr @t0, m6_info
                t1:32 = mem32[t0 + devt.DevInfo.block_bytes]
                if t1:32 ~= 512 then
                    a0 = '1'
                    invoke fail_step
                end
                t1 = mem64[t0 + devt.DevInfo.cap_bytes]
                movi @a0, 0x400000                      // 4 MiB test disk!
                if t1 ~= a0 then
                    a0 = '1'
                    invoke fail_step
                end
                addr @a0, msg_m6_1
                invoke log_cstr

                // -------------------------------------------------------------
                // M6 TEST 2/3: Multi-Page DmaBuf SG Write(FUA)+Flush+Readback + Lease Revoke!
                // -------------------------------------------------------------
                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 16
                a3 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '2'
                    invoke fail_step
                end
                r_b := r0                               // port_h

                // Allocate 8 KiB VmObj (2 disjoint physical pages!), map RW, fill pattern!
                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_ROOT_JOB
                movi @a2, 8192
                a3 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '2'
                    invoke fail_step
                end
                r_c := r0                               // vmo_h

                movi @a0, H_SELF_SPACE
                a1 = 0
                a2 := r_c
                a3 = 0
                movi @a4, 8192
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    a0 = '2'
                    invoke fail_step
                end
                r_d := r0                               // mapped user VA of 8 KiB VMO

                // Write 8 KiB deterministic pattern (spans 2 disjoint PMM pages!)
                t0 = 0
                movi @a1, 8192
                while t0 <u a1 do
                    t1 = t0
                    t1 &= 0xff
                    a3 = 0x5c
                    t1 ^= a3
                    mem8[r_d + t0] = t1
                    t0 += 1
                    movi @a1, 8192
                end

                // Create DmaBuf (DMA_DIR_BIDIR) pinning both pages!
                a0 = sc.SYS_DMABUF_CREATE
                a1 := r_c
                a2 = 0
                movi @a3, 8192
                a4 = devt.DMA_DIR_BIDIR
                a5 := r_a
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '2'
                    invoke fail_step
                end
                r_e := r0                               // dma_h

                a0 = sc.SYS_DMABUF_SYNC
                a1 := r_e
                a2 = 0
                movi @a3, 8192
                a4 = devt.DMA_SYNC_FOR_DEV
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '2'
                    invoke fail_step
                end

                // Batch-submit 2 ops: [0] IO_OP_WRITE (8 KiB @ LBA 16 = 8192B, FUA), [1] IO_OP_FLUSH!
                addr @t0, m6_io_sq
                t1 = 0x101
                mem64[t0 + ipc.IoSubmitEntry.user_key] = t1
                mem64[t0 + ipc.IoSubmitEntry.target] = r_a
                mem64[t0 + ipc.IoSubmitEntry.buf_handle] = r_e
                t1 = ipc.IO_OP_WRITE
                mem16[t0 + ipc.IoSubmitEntry.opcode] = t1
                t1 = devt.BLOCK_F_FUA
                mem16[t0 + ipc.IoSubmitEntry.flags] = t1
                t1 = 0
                mem32[t0 + ipc.IoSubmitEntry.aux32] = t1:32
                movi @t1, 8192
                mem64[t0 + ipc.IoSubmitEntry.target_off] = t1
                t1 = 0
                mem64[t0 + ipc.IoSubmitEntry.buf_off] = t1
                movi @t1, 8192
                mem64[t0 + ipc.IoSubmitEntry.len] = t1
                t1 = 0
                mem64[t0 + ipc.IoSubmitEntry.req_id] = t1

                t0 += ipc.IoSubmitEntry.SIZE
                t1 = 0x102
                mem64[t0 + ipc.IoSubmitEntry.user_key] = t1
                mem64[t0 + ipc.IoSubmitEntry.target] = r_a
                t1 = 0
                mem64[t0 + ipc.IoSubmitEntry.buf_handle] = t1
                t1 = ipc.IO_OP_FLUSH
                mem16[t0 + ipc.IoSubmitEntry.opcode] = t1
                t1 = 0
                mem16[t0 + ipc.IoSubmitEntry.flags] = t1
                mem32[t0 + ipc.IoSubmitEntry.aux32] = t1:32
                mem64[t0 + ipc.IoSubmitEntry.target_off] = t1
                mem64[t0 + ipc.IoSubmitEntry.buf_off] = t1
                mem64[t0 + ipc.IoSubmitEntry.len] = t1
                mem64[t0 + ipc.IoSubmitEntry.req_id] = t1

                a0 = sc.SYS_PORT_SUBMIT_BATCH
                a1 := r_b
                addr @a2, m6_io_sq
                a3 = 2
                a4 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '2'
                    invoke fail_step
                end
                if r0 ~= 2 then
                    a0 = '2'
                    invoke fail_step
                end

                // Wait for both completions and verify OK + BLOCK_CQ_MEDIA!
                a0 = sc.SYS_PORT_WAIT
                a1 := r_b
                addr @a2, m5_ev_buf
                a3 = 2
                a4 = 0
                invoke usys.u_syscall5
                if r0 ~= 2 then
                    a0 = '2'
                    invoke fail_step
                end
                addr @t0, m5_ev_buf
                t1:32 = mem32[t0 + ipc.PortEvent.status]
                if t1:32 ~= err.OK then
                    a0 = '2'
                    invoke fail_step
                end
                t1 = mem64[t0 + ipc.PortEvent.result1]
                if t1 ~= devt.BLOCK_CQ_MEDIA then
                    a0 = '2'
                    invoke fail_step
                end

                // Zero user VMO completely, then IO_OP_READ 8 KiB back from VirtIO-Blk!
                a0 := r_d
                movi @a1, 8192
                invoke mem.zero

                addr @t0, m6_io_sq
                t1 = 0x103
                mem64[t0 + ipc.IoSubmitEntry.user_key] = t1
                t1 = ipc.IO_OP_READ
                mem16[t0 + ipc.IoSubmitEntry.opcode] = t1
                t1 = 0
                mem16[t0 + ipc.IoSubmitEntry.flags] = t1
                a0 = sc.SYS_PORT_SUBMIT_BATCH
                a1 := r_b
                addr @a2, m6_io_sq
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                if r0 ~= 1 then
                    a0 = '2'
                    invoke fail_step
                end
                a0 = sc.SYS_PORT_WAIT
                a1 := r_b
                addr @a2, m5_ev_buf
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                if r0 ~= 1 then
                    a0 = '2'
                    invoke fail_step
                end
                addr @t0, m5_ev_buf
                t1:32 = mem32[t0 + ipc.PortEvent.status]
                if t1:32 ~= err.OK then
                    a0 = '2'
                    invoke fail_step
                end

                // Sync FOR_CPU & verify EVERY byte across both disjoint SG pages!
                a0 = sc.SYS_DMABUF_SYNC
                a1 := r_e
                a2 = 0
                movi @a3, 8192
                a4 = devt.DMA_SYNC_FOR_CPU
                invoke usys.u_syscall5
                t0 = 0
                movi @a1, 8192
                while t0 <u a1 do
                    a2 = mem8[r_d + t0]
                    t1 = t0
                    t1 &= 0xff
                    a3 = 0x5c
                    t1 ^= a3
                    if a2 ~= t1 then
                        a0 = '2'
                        invoke fail_step
                    end
                    t0 += 1
                    movi @a1, 8192
                end

                // Acquire lease on blk_h, revoke it, verify stale blk_h fails with ERR_DEVICE_LOST!
                a0 = sc.SYS_DEV_LEASE_ACQUIRE
                a1 := r_a
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '2'
                    invoke fail_step
                end
                a0 = sc.SYS_DEV_LEASE_REVOKE
                a1 := r_a
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '2'
                    invoke fail_step
                end
                a0 = sc.SYS_DEV_QUERY
                a1 := r_a
                addr @a2, m6_info
                invoke usys.u_syscall5
                t1 = err.ERR_DEVICE_LOST
                if r1 ~= t1 then
                    a0 = '2'
                    invoke fail_step
                end
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_a
                invoke usys.u_syscall5
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_b
                invoke usys.u_syscall5
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_e
                invoke usys.u_syscall5
                addr @a0, msg_m6_2
                invoke log_cstr

                // -------------------------------------------------------------
                // M6 TEST 3/7: Partition Scoping (DEV_OP_BLK_SCOPE) + Userspace
                //              storage.exe Format (entry_arg=1), Storage Protocol v1
                //              VolumeInfo/Create/AtomicWrite/Open/List/MapAsMemory,
                //              derive_root Confinement, MVCC Transaction, & Unmount!
                // -------------------------------------------------------------
                // 3a. Verify DEV_OP_BLK_SCOPE alignment, monotonic narrowing, & widening denial
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_BLK
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'a'
                    invoke fail_step
                end
                r_a := r0                               // temporary scope_blk

                // Unaligned offset 513 -> ERR_INVAL
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_a
                a2 = devt.DEV_OP_BLK_SCOPE
                movi @a3, 513
                movi @a4, 4096
                invoke usys.u_syscall5
                t1 = err.ERR_INVAL
                if r1 ~= t1 then
                    a0 = 'b'
                    invoke fail_step
                end

                // Valid scope [4096 .. 4096 + 2 MiB) -> OK
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_a
                a2 = devt.DEV_OP_BLK_SCOPE
                movi @a3, 4096
                movi @a4, 2097152
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'c'
                    invoke fail_step
                end

                // Monotonic narrowing [8192 .. 8192 + 1 MiB) -> OK
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_a
                a2 = devt.DEV_OP_BLK_SCOPE
                movi @a3, 8192
                movi @a4, 1048576
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'd'
                    invoke fail_step
                end

                // Widening attempt [0 .. 4 MiB) -> ERR_ACCESS
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_a
                a2 = devt.DEV_OP_BLK_SCOPE
                a3 = 0
                movi @a4, 4194304
                invoke usys.u_syscall5
                t1 = err.ERR_ACCESS
                if r1 ~= t1 then
                    a0 = 'e'
                    invoke fail_step
                end

                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_a
                invoke usys.u_syscall5

                // 3b. Open full DEV_KIND_BLK, load storage.exe from initrd, & format fresh 4 MiB GFS v1!
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_BLK
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'f'
                    invoke fail_step
                end
                r_a := r0                               // m6_gfs_blk
                addr @t0, m6_gfs_blk
                mem64[t0] = r_a

                t1 = 0
                addr @t0, m6_stor_job
                mem64[t0] = t1
                addr @t0, m6_stor_proc
                mem64[t0] = t1
                addr @t0, m6_stor_port
                mem64[t0] = t1
                addr @t0, k_storage_img_h
                mem64[t0] = t1

                addr @a0, str_storage_gex
                invoke overseer_load_initrd_gex
                if r0 == 0 then
                    a0 = 'g'
                    invoke fail_step
                end
                addr @t0, k_storage_img_h
                mem64[t0] = r0

                // Spawn storage.exe with entry_arg = 1 (format fresh GFS v1 volume!)
                a1 := r0
                a0 := r_a
                a2 = 1
                addr @a3, m6_stor_job
                addr @a4, m6_stor_proc
                invoke overseer_spawn_storage
                if r1 ~= err.OK then
                    a0 = 'h'
                    invoke fail_step
                end
                r_b := r0                               // stor_cli

                // Verify get_volume_info reports Storage Protocol v1 + 4 MiB capacity
                a0 := r_b
                addr @a1, m6_stor_port
                addr @a2, m6_stor_vinfo
                invoke storage.get_volume_info
                if r0 ~= err.OK then
                    a0 = 'i'
                    invoke fail_step
                end
                addr @t0, m6_stor_vinfo
                t1:32 = mem32[t0 + sproto.VolumeInfo.protocol_version]
                if t1:32 ~= 1 then
                    a0 = 'j'
                    invoke fail_step
                end
                t1 = mem64[t0 + sproto.VolumeInfo.free_bytes]
                if t1 == 0 then
                    a0 = 'j'
                    invoke fail_step
                end

                // Create "sub" directory under root (object_id = 1)
                a0 := r_b
                addr @a1, m6_stor_port
                a2 = 1
                a3 = sproto.OBJECT_KIND_DIRECTORY
                addr @a4, str_gfs_sub
                a5 = 3
                invoke storage.create_object
                if r1 ~= err.OK then
                    a0 = 'k'
                    invoke fail_step
                end
                r_c := r0                               // sub_dir_id

                // Atomic write "alpha.txt" = "RUBY-OS-GFS-V1!" (15 B)
                a0 := r_b
                addr @a1, m6_stor_port
                addr @a2, str_gfs_alpha
                a3 = 9
                addr @a4, str_gfs_v1
                a5 = 15
                invoke storage.write_path_atomic
                if r0 ~= err.OK then
                    a0 = 'l'
                    invoke fail_step
                end

                // Open "alpha.txt" via open_path & verify kind=FILE, size=15
                a0 := r_b
                addr @a1, m6_stor_port
                a2 = 0
                addr @a3, str_gfs_alpha
                a4 = 9
                addr @a5, m6_stor_oinfo
                invoke storage.open_path
                if r0 ~= err.OK then
                    a0 = 'm'
                    invoke fail_step
                end
                addr @t0, m6_stor_oinfo
                t1 = mem16[t0 + sproto.ObjectInfo.kind]
                if t1 ~= sproto.OBJECT_KIND_FILE then
                    a0 = 'n'
                    invoke fail_step
                end
                t1 = mem64[t0 + sproto.ObjectInfo.size_bytes]
                if t1 ~= 15 then
                    a0 = 'n'
                    invoke fail_step
                end
                r_d = mem64[t0 + sproto.ObjectInfo.object_id] // alpha_id

                // List root directory and verify non-empty packed DirectoryListEntry output
                addr @t0, m6_stor_cur
                t1 = 0
                mem64[t0 + sproto.DirectoryCursor.primary] = t1
                mem64[t0 + sproto.DirectoryCursor.secondary] = t1
                a0 := r_b
                addr @a1, m6_stor_port
                a2 = 1
                addr @a3, m6_stor_cur
                addr @a4, m6_stor_dirbuf
                movi @a5, 512
                invoke storage.list_directory
                if r1 ~= err.OK then
                    a0 = 'o'
                    invoke fail_step
                end
                if r0 == 0 then
                    a0 = 'o'
                    invoke fail_step
                end

                // Map alpha.txt read-only via map_file_as_memory and verify exact bytes!
                a0 := r_b
                addr @a1, m6_stor_port
                a2 := r_d
                addr @a3, m6_stor_vmo
                invoke storage.map_file_as_memory
                if r0 ~= err.OK then
                    a0 = 'p'
                    invoke fail_step
                end
                addr @t0, m6_stor_vmo
                a2 = mem64[t0]
                movi @a0, H_SELF_SPACE
                a1 = 0
                a3 = 0
                movi @a4, 4096
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    a0 = 'q'
                    invoke fail_step
                end
                r_e := r0                               // mapped VA
                t0 = mem64[r_e]                         // first 8 bytes = "RUBY-OS-"
                addr @a1, str_gfs_v1
                t1 = mem64[a1]
                if t0 ~= t1 then
                    a0 = 'r'
                    invoke fail_step
                end
                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_SELF_SPACE
                a2 := r_e
                movi @a3, 4096
                invoke usys.u_syscall5
                addr @a0, m6_stor_vmo
                invoke overseer_close_h

                // Derive read-only subtree channel rooted at "sub" (r_c) & verify strict confinement!
                a0 := r_b
                addr @a1, m6_stor_port
                a2 := r_c
                movi @a3, typ.RIGHT_READ | typ.RIGHT_INSPECT | typ.RIGHT_ENUMERATE
                invoke storage.derive_root
                if r1 ~= err.OK then
                    a0 = 's'
                    invoke fail_step
                end
                r_e := r0                               // sub_cli

                // Accessing alpha_id (outside "sub" subtree) MUST fail with ERR_ACCESS!
                a0 := r_e
                addr @a1, m6_stor_port
                a2 := r_d
                addr @a3, m6_stor_oinfo
                invoke storage.get_object_info
                t1 = err.ERR_ACCESS
                if r0 ~= t1 then
                    a0 = 't'
                    invoke fail_step
                end

                // Creating a file on RO sub_cli MUST fail with ERR_ACCESS!
                a0 := r_e
                addr @a1, m6_stor_port
                a2 = 0
                a3 = sproto.OBJECT_KIND_FILE
                addr @a4, str_gfs_beta
                a5 = 8
                invoke storage.create_object
                t1 = err.ERR_ACCESS
                if r1 ~= t1 then
                    a0 = 'u'
                    invoke fail_step
                end

                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_e
                invoke usys.u_syscall5

                // Explicit MVCC transaction_begin -> create_object_in_tx -> write_file_bytes_in_tx -> transaction_commit!
                a0 := r_b
                addr @a1, m6_stor_port
                invoke storage.transaction_begin
                if r1 ~= err.OK then
                    a0 = 'v'
                    invoke fail_step
                end
                r_c := r0                               // tx_id

                addr @t0, m6_stor_span
                addr @t1, str_gfs_beta
                mem64[t0 + storage.StorageByteSpan.data] = t1
                t1 = 8
                mem64[t0 + storage.StorageByteSpan.byte_count] = t1
                a0 := r_b
                addr @a1, m6_stor_port
                a2 := r_c
                a3 = 1
                a4 = sproto.OBJECT_KIND_FILE
                a5 := t0
                invoke storage.create_object_in_tx
                if r1 ~= err.OK then
                    a0 = 'w'
                    invoke fail_step
                end
                r_d := r0                               // beta_id

                addr @t0, m6_stor_span
                addr @t1, str_gfs_v2
                mem64[t0 + storage.StorageByteSpan.data] = t1
                t1 = 15
                mem64[t0 + storage.StorageByteSpan.byte_count] = t1
                a0 := r_b
                addr @a1, m6_stor_port
                a2 := r_c
                a3 := r_d
                a4 = 0
                a5 := t0
                invoke storage.write_file_bytes_in_tx
                if r0 ~= err.OK then
                    a0 = 'x'
                    invoke fail_step
                end

                a0 := r_b
                addr @a1, m6_stor_port
                a2 := r_c
                invoke storage.transaction_commit
                if r0 ~= err.OK then
                    a0 = 'y'
                    invoke fail_step
                end

                // Cleanly unmount & stop storage.exe before remount persistence test!
                a0 := r_b
                addr @a1, m6_stor_port
                invoke storage.unmount_volume
                if r0 ~= err.OK then
                    a0 = 'z'
                    invoke fail_step
                end
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_b
                invoke usys.u_syscall5
                addr @a0, m6_stor_job
                addr @a1, m6_stor_proc
                invoke overseer_kill_job

                addr @a0, msg_m6_3
                invoke log_cstr

                // -------------------------------------------------------------
                // M6 TEST 4/7: Respawn storage.exe (entry_arg=0 Mount!) on SAME
                //              Disk, Verify Full Crash-Safe Persistence, Readback,
                //              rename_child, delete_child, & Clean Unmount!
                // -------------------------------------------------------------
                a0 := r_a                               // m6_gfs_blk
                addr @t0, k_storage_img_h
                a1 = mem64[t0]
                a2 = 0                                  // mount existing volume!
                addr @a3, m6_stor_job
                addr @a4, m6_stor_proc
                invoke overseer_spawn_storage
                if r1 ~= err.OK then
                    a0 = 'H'
                    invoke fail_step
                end
                r_b := r0                               // remounted stor_cli

                // Verify alpha.txt persisted with exact bytes "RUBY-OS-GFS-V1!"
                a0 := r_b
                addr @a1, m6_stor_port
                a2 = 0
                addr @a3, str_gfs_alpha
                a4 = 9
                addr @a5, m6_stor_oinfo
                invoke storage.open_path
                if r0 ~= err.OK then
                    a0 = 'H'
                    invoke fail_step
                end
                addr @t0, m6_stor_oinfo
                t1 = mem64[t0 + sproto.ObjectInfo.size_bytes]
                if t1 ~= 15 then
                    a0 = 'H'
                    invoke fail_step
                end
                a2 = mem64[t0 + sproto.ObjectInfo.object_id]
                a0 := r_b
                addr @a1, m6_stor_port
                a3 = 0
                addr @a4, m6_stor_rdbuf
                a5 = 15
                invoke storage.read_file_bytes
                if r1 ~= err.OK then
                    a0 = 'H'
                    invoke fail_step
                end
                if r0 ~= 15 then
                    a0 = 'H'
                    invoke fail_step
                end
                addr @a0, m6_stor_rdbuf
                t0 = mem64[a0]
                addr @a1, str_gfs_v1
                t1 = mem64[a1]
                if t0 ~= t1 then
                    a0 = 'H'
                    invoke fail_step
                end

                // Verify beta.txt persisted with exact bytes "ATOMIC-PAIR-OK!"
                a0 := r_b
                addr @a1, m6_stor_port
                a2 = 0
                addr @a3, str_gfs_beta
                a4 = 8
                addr @a5, m6_stor_oinfo
                invoke storage.open_path
                if r0 ~= err.OK then
                    a0 = 'H'
                    invoke fail_step
                end
                addr @t0, m6_stor_oinfo
                t1 = mem64[t0 + sproto.ObjectInfo.size_bytes]
                if t1 ~= 15 then
                    a0 = 'H'
                    invoke fail_step
                end
                a2 = mem64[t0 + sproto.ObjectInfo.object_id]
                a0 := r_b
                addr @a1, m6_stor_port
                a3 = 0
                addr @a4, m6_stor_rdbuf
                a5 = 15
                invoke storage.read_file_bytes
                if r1 ~= err.OK then
                    a0 = 'H'
                    invoke fail_step
                end
                if r0 ~= 15 then
                    a0 = 'H'
                    invoke fail_step
                end
                addr @a0, m6_stor_rdbuf
                t0 = mem64[a0]
                addr @a1, str_gfs_v2
                t1 = mem64[a1]
                if t0 ~= t1 then
                    a0 = 'H'
                    invoke fail_step
                end

                // Rename beta.txt -> gamma.txt in root (parent = 1)
                addr @t0, m6_stor_ren
                t1 = 1
                mem64[t0 + storage.StorageRenameArgs.src_parent_id] = t1
                mem64[t0 + storage.StorageRenameArgs.dst_parent_id] = t1
                addr @t1, str_gfs_beta
                mem64[t0 + storage.StorageRenameArgs.src_name_ptr] = t1
                t1 = 8
                mem64[t0 + storage.StorageRenameArgs.src_name_bytes] = t1
                addr @t1, str_gfs_gamma
                mem64[t0 + storage.StorageRenameArgs.dst_name_ptr] = t1
                t1 = 9
                mem64[t0 + storage.StorageRenameArgs.dst_name_bytes] = t1

                a0 := r_b
                addr @a1, m6_stor_port
                a2 := t0
                invoke storage.rename_child
                if r0 ~= err.OK then
                    a0 = 'H'
                    invoke fail_step
                end

                // Old name beta.txt MUST return ERR_NOT_FOUND; new name gamma.txt MUST succeed
                a0 := r_b
                addr @a1, m6_stor_port
                a2 = 0
                addr @a3, str_gfs_beta
                a4 = 8
                addr @a5, m6_stor_oinfo
                invoke storage.open_path
                t1 = err.ERR_NOT_FOUND
                if r0 ~= t1 then
                    a0 = 'H'
                    invoke fail_step
                end
                a0 := r_b
                addr @a1, m6_stor_port
                a2 = 0
                addr @a3, str_gfs_gamma
                a4 = 9
                addr @a5, m6_stor_oinfo
                invoke storage.open_path
                if r0 ~= err.OK then
                    a0 = 'H'
                    invoke fail_step
                end

                // Delete gamma.txt and confirm ERR_NOT_FOUND
                a0 := r_b
                addr @a1, m6_stor_port
                a2 = 1
                addr @a3, str_gfs_gamma
                a4 = 9
                invoke storage.delete_child
                if r0 ~= err.OK then
                    a0 = 'H'
                    invoke fail_step
                end
                a0 := r_b
                addr @a1, m6_stor_port
                a2 = 0
                addr @a3, str_gfs_gamma
                a4 = 9
                addr @a5, m6_stor_oinfo
                invoke storage.open_path
                t1 = err.ERR_NOT_FOUND
                if r0 ~= t1 then
                    a0 = 'H'
                    invoke fail_step
                end

                // Cleanly unmount & tear down storage.exe Job + handles before Tests 5/6/7!
                a0 := r_b
                addr @a1, m6_stor_port
                invoke storage.unmount_volume
                if r0 ~= err.OK then
                    a0 = 'H'
                    invoke fail_step
                end
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_b
                invoke usys.u_syscall5
                addr @a0, m6_stor_job
                addr @a1, m6_stor_proc
                invoke overseer_kill_job
                addr @a0, m6_stor_port
                invoke overseer_close_h
                addr @a0, k_storage_img_h
                invoke overseer_close_h
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_a
                invoke usys.u_syscall5
                addr @a0, msg_m6_4
                invoke log_cstr

                // -------------------------------------------------------------
                // M6 TEST 5/7: Display (VirtIO-GPU 2D / UEFI GOP WC) Modeset,
                //              2-Credit Backpressure, Honest Feedback, & Input
                //              Overflow Snapshot (0 Lost Key-Ups)!
                // -------------------------------------------------------------
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_DISPLAY
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'D'
                    invoke fail_step
                end
                r_a := r0                               // disp_h

                // Modeset TEST & COMMIT: valid 640x480 FMT_XRGB8888 -> OK, invalid 0x480 -> ERR_INVAL
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_a
                a2 = devt.DEV_OP_MODESET_TEST
                a3 = 640
                a3 <<= 32
                a3 |= 480
                a4 = devt.FMT_XRGB8888
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'D'
                    invoke fail_step
                end
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_a
                a2 = devt.DEV_OP_MODESET_TEST
                a3 = 480                                // width == 0 -> ERR_INVAL!
                a4 = devt.FMT_XRGB8888
                invoke usys.u_syscall5
                t1 = err.ERR_INVAL
                if r1 ~= t1 then
                    a0 = 'D'
                    invoke fail_step
                end
                // Odd width -> ERR_INVAL; out-of-range 8192x4320 (> 7680x4320 / 64 MiB) -> ERR_RANGE!
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_a
                a2 = devt.DEV_OP_MODESET_TEST
                movi @a3, (641 << 32) | 480
                a4 = devt.FMT_XRGB8888
                invoke usys.u_syscall5
                t1 = err.ERR_INVAL
                if r1 ~= t1 then
                    a0 = 'D'
                    invoke fail_step
                end
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_a
                a2 = devt.DEV_OP_MODESET_TEST
                movi @a3, (8192 << 32) | 4320
                a4 = devt.FMT_XRGB8888
                invoke usys.u_syscall5
                t1 = err.ERR_RANGE
                if r1 ~= t1 then
                    a0 = 'D'
                    invoke fail_step
                end

                // Allocate 4 KiB display backing VmObj, import into Display endpoint!
                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_ROOT_JOB
                movi @a2, 4096
                a3 = 0
                invoke usys.u_syscall5
                r_b := r0                               // disp_vmo_h
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_a
                a2 = devt.DEV_OP_PRESENT_IMPORT_BACKING
                a3 := r_b
                a4 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'D'
                    invoke fail_step
                end
                r_c := r0                               // backing_id

                // Create Port with exact cap = 8, fill 7 slots with timers -> only 1 slot free!
                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 8
                a3 = 0
                invoke usys.u_syscall5
                r_d := r0                               // disp_port_h

                // Build valid 64B PresentReq (32x32 XRGB8888, 4096 B)
                addr @t0, m6_preq
                t1 = 0
                a0 = 0
                while a0 <u 64 do
                    mem64[t0 + a0] = t1
                    a0 += 8
                end
                mem64[t0 + devt.PresentReq.backing_id] = r_c
                t1 = 32
                mem32[t0 + devt.PresentReq.width] = t1:32
                mem32[t0 + devt.PresentReq.height] = t1:32
                t1 = 128
                mem32[t0 + devt.PresentReq.stride_bytes] = t1:32
                t1 = devt.FMT_XRGB8888
                mem16[t0 + devt.PresentReq.format] = t1
                t1 = 501
                mem64[t0 + devt.PresentReq.present_id] = t1

                // Build IoSubmitEntry for IO_OP_PRESENT (buf_off = &m6_preq)
                addr @t0, m6_io_sq
                t1 = 0x301
                mem64[t0 + ipc.IoSubmitEntry.user_key] = t1
                mem64[t0 + ipc.IoSubmitEntry.target] = r_a
                t1 = 0
                mem64[t0 + ipc.IoSubmitEntry.buf_handle] = t1
                t1 = ipc.IO_OP_PRESENT
                mem16[t0 + ipc.IoSubmitEntry.opcode] = t1
                t1 = 0
                mem16[t0 + ipc.IoSubmitEntry.flags] = t1
                mem32[t0 + ipc.IoSubmitEntry.aux32] = t1:32
                mem64[t0 + ipc.IoSubmitEntry.target_off] = t1
                addr @t1, m6_preq
                mem64[t0 + ipc.IoSubmitEntry.buf_off] = t1
                t1 = devt.PresentReq.SIZE
                mem64[t0 + ipc.IoSubmitEntry.len] = t1
                t1 = 501
                mem64[t0 + ipc.IoSubmitEntry.req_id] = t1

                // First verify PRESENT_REQUIRE_DIRECT returns ERR_UNSUPPORTED on GOP & VirtIO-GPU!
                addr @t0, m6_preq
                t1 = devt.PRESENT_REQUIRE_DIRECT
                mem32[t0 + devt.PresentReq.flags] = t1:32
                a0 = sc.SYS_PORT_SUBMIT_BATCH
                a1 := r_d
                addr @a2, m6_io_sq
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_UNSUPPORTED
                if r1 ~= t1 then
                    a0 = 'D'
                    invoke fail_step
                end
                addr @t0, m6_preq
                t1 = 0
                mem32[t0 + devt.PresentReq.flags] = t1:32

                // Verify damage_count > 16 and (damage_count=1, damage_ptr=0) return ERR_INVAL!
                t1 = 17
                mem32[t0 + devt.PresentReq.damage_count] = t1:32
                a0 = sc.SYS_PORT_SUBMIT_BATCH
                a1 := r_d
                addr @a2, m6_io_sq
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_INVAL
                if r1 ~= t1 then
                    a0 = 'D'
                    invoke fail_step
                end
                addr @t0, m6_preq
                t1 = 1
                mem32[t0 + devt.PresentReq.damage_count] = t1:32
                t1 = 0
                mem64[t0 + devt.PresentReq.damage_ptr] = t1
                a0 = sc.SYS_PORT_SUBMIT_BATCH
                a1 := r_d
                addr @a2, m6_io_sq
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_INVAL
                if r1 ~= t1 then
                    a0 = 'D'
                    invoke fail_step
                end
                addr @t0, m6_preq
                t1 = 0
                mem32[t0 + devt.PresentReq.damage_count] = t1:32

                // Fill 7 of 8 Port slots -> IO_OP_PRESENT (needs 2 credits!) MUST fail with ERR_AGAIN!
                r_e = 0
                while r_e <u 7 do
                    a0 = sc.SYS_PORT_TIMER
                    a1 := r_d
                    a2 = 1
                    a3 := r_e
                    a4 = 0
                    invoke usys.u_syscall5
                    r_e += 1
                end
                a0 = sc.SYS_PORT_SUBMIT_BATCH
                a1 := r_d
                addr @a2, m6_io_sq
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_AGAIN
                if r1 ~= t1 then
                    a0 = 'D'
                    invoke fail_step
                end
                // Drain all 7 timers, then submit IO_OP_PRESENT -> receives PORT_EV_PRESENT_FB + PORT_EV_BUF_RELEASE!
                a0 = sc.SYS_PORT_WAIT
                a1 := r_d
                addr @a2, m5_ev_buf
                a3 = 7
                a4 = 0
                invoke usys.u_syscall5
                a0 = sc.SYS_PORT_SUBMIT_BATCH
                a1 := r_d
                addr @a2, m6_io_sq
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                if r0 ~= 1 then
                    a0 = 'D'
                    invoke fail_step
                end
                a0 = sc.SYS_PORT_WAIT
                a1 := r_d
                addr @a2, m5_ev_buf
                a3 = 2
                a4 = 0
                invoke usys.u_syscall5
                if r0 ~= 2 then
                    a0 = 'D'
                    invoke fail_step
                end
                // Event 0: honest PORT_EV_PRESENT_FB (kind=6, result0=PF_STATUS_LATCHED, flags=0!)
                addr @t0, m5_ev_buf
                t1 = mem16[t0 + ipc.PortEvent.kind]
                if t1 ~= ipc.PORT_EV_PRESENT_FB then
                    a0 = 'D'
                    invoke fail_step
                end
                t1 = mem64[t0 + ipc.PortEvent.result0]
                if t1 ~= devt.PF_STATUS_LATCHED then
                    a0 = 'D'
                    invoke fail_step
                end
                // Event 1: terminal PORT_EV_BUF_RELEASE (kind=7, result0=backing_id!)
                t0 += ipc.PortEvent.SIZE
                t1 = mem16[t0 + ipc.PortEvent.kind]
                if t1 ~= ipc.PORT_EV_BUF_RELEASE then
                    a0 = 'D'
                    invoke fail_step
                end
                t1 = mem64[t0 + ipc.PortEvent.result0]
                if t1 ~= r_c then
                    a0 = 'D'
                    invoke fail_step
                end

                // Verify DEV_KIND_INPUT FI_INPUT_SATURATE + DEV_OP_INPUT_SNAPSHOT (0 lost key-ups!)
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_INPUT
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'I'
                    invoke fail_step
                end
                r_e := r0                               // input_h
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_e
                a2 = devt.DEV_OP_FI_INPUT_SAT
                a3 = 4                                  // HID key usage 4 ('A')
                a4 = 17                                 // 17 dropped events
                invoke usys.u_syscall5
                if r0 ~= 1 then
                    a0 = 'I'
                    invoke fail_step
                end
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_e
                a2 = devt.DEV_OP_INPUT_SNAPSHOT
                addr @a3, m6_isnap
                a4 = 1                                  // ack epoch 1
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'I'
                    invoke fail_step
                end
                addr @t0, m6_isnap
                t1 = mem64[t0 + devt.InputOverflowSnapshot.epoch]
                if t1 ~= 1 then
                    a0 = 'I'
                    invoke fail_step
                end
                t1:32 = mem32[t0 + devt.InputOverflowSnapshot.dropped_count]
                if t1:32 ~= 17 then
                    a0 = 'I'
                    invoke fail_step
                end
                t1:32 = mem32[t0 + devt.InputOverflowSnapshot.key_bitmap_words]
                t1 &= (1 << 4)
                if t1 == 0 then
                    a0 = 'I'
                    invoke fail_step
                end
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_e
                invoke usys.u_syscall5
                addr @a0, msg_m6_5
                invoke log_cstr

                // -------------------------------------------------------------
                // M6 TEST 6/7: B1 2-Window Userspace Compositor (Same Surface/
                //              PresentReq ABI Over ChannelEnd!) + Lease Revoke!
                // -------------------------------------------------------------
                // Spawn 2 Mode-13 compositor clients (each shares disp_vmo_h + its own ChannelEnd!)
                r_e = 0
                while r_e <u 2 do
                    a0 = sc.SYS_CHAN_CREATE
                    movi @a1, H_ROOT_JOB
                    a2 = 4
                    a3 = 0
                    addr @a4, m5_ends
                    invoke usys.u_syscall5
                    addr @t0, m5_ends
                    t1 = mem64[t0 + 0]                  // comp_end
                    addr @a0, m6_comp_ch
                    mem64[a0 + r_e * 8] = t1
                    t1 = mem64[t0 + 8]                  // client_end -> moved to Slot 4!

                    addr @t0, grants_buf
                    mem64[t0 + st.HandleGrant.src_handle] = r_b
                    a1 = 3
                    mem32[t0 + st.HandleGrant.dst_slot] = a1:32
                    movi @a1, typ.RIGHT_ALL
                    mem32[t0 + st.HandleGrant.rights_mask] = a1:32
                    a1 = 0                              // dup VMO
                    mem32[t0 + st.HandleGrant.flags] = a1:32
                    mem32[t0 + st.HandleGrant.pad] = a1:32

                    t0 += st.HandleGrant.SIZE
                    mem64[t0 + st.HandleGrant.src_handle] = t1
                    a1 = 4
                    mem32[t0 + st.HandleGrant.dst_slot] = a1:32
                    movi @a1, typ.RIGHT_ALL
                    mem32[t0 + st.HandleGrant.rights_mask] = a1:32
                    a1 = st.GRANT_MOVE
                    mem32[t0 + st.HandleGrant.flags] = a1:32
                    a1 = 0
                    mem32[t0 + st.HandleGrant.pad] = a1:32

                    addr @t0, desc_buf
                    addr @t1, grants_buf
                    mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
                    t1 = 2
                    mem32[t0 + st.ProcSpawnDesc.grants_len] = t1:32
                    t1 = 0
                    mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
                    t1 = 13                             // Mode 13: B1 Compositor Client!
                    mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
                    movi @t1, 16384
                    mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1

                    a0 = sc.SYS_PROC_SPAWN
                    movi @a1, H_ROOT_JOB
                    movi @a2, H_CHECK_IMG
                    addr @a3, desc_buf
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        a0 = 'W'
                        invoke fail_step
                    end
                    addr @t0, m6_comp_pr
                    mem64[t0 + r_e * 8] = r0
                    r_e += 1
                end

                // Receive 64B PresentReq from BOTH client windows!
                r_e = 0
                while r_e <u 2 do
                .comp_rx:
                    addr @a2, m5_desc
                    addr @t0, m5_rx_buf
                    mem64[a2 + ipc.ChanMsgDesc.bytes_ptr] = t0
                    t1 = 0
                    mem64[a2 + ipc.ChanMsgDesc.handles_ptr] = t1
                    t1 = 64
                    mem32[a2 + ipc.ChanMsgDesc.bytes_len] = t1:32
                    t1 = 0
                    mem32[a2 + ipc.ChanMsgDesc.handles_len] = t1:32
                    addr @t0, m6_comp_ch
                    a1 = mem64[t0 + r_e * 8]
                    a0 = sc.SYS_CHAN_RECV
                    invoke usys.u_syscall5
                    t1 = err.ERR_AGAIN
                    if r1 == t1 then
                        a0 = sc.SYS_THREAD_YIELD
                        invoke usys.u_syscall5
                        goto .comp_rx
                    end
                    addr @t0, m5_rx_buf
                    t1 = mem64[t0 + devt.PresentReq.present_id]
                    if t1 ~= 77 then
                        a0 = 'W'
                        invoke fail_step
                    end
                    r_e += 1
                end

                // Composite & present to hardware Display BEFORE releasing either client's buffer!
                a0 = sc.SYS_PORT_SUBMIT_BATCH
                a1 := r_d
                addr @a2, m6_io_sq
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                a0 = sc.SYS_PORT_WAIT
                a1 := r_d
                addr @a2, m5_ev_buf
                a3 = 2
                a4 = 0
                invoke usys.u_syscall5
                if r0 ~= 2 then
                    a0 = 'W'
                    invoke fail_step
                end

                // Now reply PresentationFeedback (32B) + BufferRelease (24B) to BOTH clients & wait clean exit!
                addr @t0, m5_tx_buf
                t1 = 0
                a0 = 0
                while a0 <u 64 do
                    mem64[t0 + a0] = t1
                    a0 += 8
                end
                t1 = 77
                mem64[t0 + devt.PresentationFeedback.present_id] = t1
                t1 = devt.PF_STATUS_LATCHED
                mem32[t0 + devt.PresentationFeedback.status] = t1:32
                t0 += 32
                t1 = 77
                mem64[t0 + devt.BufferRelease.present_id] = t1
                t1 = 1
                mem64[t0 + devt.BufferRelease.backing_id] = t1

                r_e = 0
                while r_e <u 2 do
                    addr @a2, m5_desc
                    addr @t0, m5_tx_buf
                    mem64[a2 + ipc.ChanMsgDesc.bytes_ptr] = t0
                    t1 = 56
                    mem32[a2 + ipc.ChanMsgDesc.bytes_len] = t1:32
                    t1 = 0
                    mem32[a2 + ipc.ChanMsgDesc.handles_len] = t1:32
                    addr @t0, m6_comp_ch
                    a1 = mem64[t0 + r_e * 8]
                    a0 = sc.SYS_CHAN_SEND
                    invoke usys.u_syscall5

                    addr @t0, m6_comp_pr
                    a0 = mem64[t0 + r_e * 8]
                    addr @a1, frec1_buf
                    invoke wait_proc_done
                    addr @t0, frec1_buf
                    t1:32 = mem32[t0 + tt.FaultRecord.exit_status]
                    if t1:32 ~= 0 then
                        a0 = 'W'
                        invoke fail_step
                    end
                    addr @t0, m6_comp_ch
                    a1 = mem64[t0 + r_e * 8]
                    a0 = sc.SYS_HANDLE_CLOSE
                    invoke usys.u_syscall5
                    addr @t0, m6_comp_pr
                    a1 = mem64[t0 + r_e * 8]
                    a0 = sc.SYS_HANDLE_CLOSE
                    invoke usys.u_syscall5
                    r_e += 1
                end

                // Verify DisplayLease revoke invalidates leased disp_h -> ERR_DEVICE_LOST!
                a0 = sc.SYS_DEV_LEASE_ACQUIRE
                a1 := r_a
                a2 = 0
                invoke usys.u_syscall5
                a0 = sc.SYS_DEV_LEASE_REVOKE
                a1 := r_a
                a2 = 0
                invoke usys.u_syscall5
                a0 = sc.SYS_PORT_SUBMIT_BATCH
                a1 := r_d
                addr @a2, m6_io_sq
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                a0 = sc.SYS_PORT_WAIT
                a1 := r_d
                addr @a2, m5_ev_buf
                a3 = 2
                a4 = 0
                invoke usys.u_syscall5
                addr @t0, m5_ev_buf
                t1:32 = mem32[t0 + ipc.PortEvent.status]
                a0 = err.ERR_DEVICE_LOST
                if t1:32 ~= a0:32 then
                    a0 = 'W'
                    invoke fail_step
                end

                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_d
                invoke usys.u_syscall5
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_b
                invoke usys.u_syscall5
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_a
                invoke usys.u_syscall5
                addr @a0, msg_m6_6
                invoke log_cstr

                // -------------------------------------------------------------
                // M6 TEST 7/7: B5 Permanent Wedge Quarantine on proc_kill!
                // -------------------------------------------------------------
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_BLK
                a2 = 0
                invoke usys.u_syscall5
                r_d := r0                               // blk_h -> granted to Mode 12 in Slot 5!

                a0 = sc.SYS_CHAN_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 4
                a3 = 0
                addr @a4, m5_ends
                invoke usys.u_syscall5
                addr @t0, m5_ends
                r_a = mem64[t0 + 0]                     // ctl_k
                r_b = mem64[t0 + 8]                     // ctl_c -> moved to child Slot 4!

                addr @t0, grants_buf
                mem64[t0 + st.HandleGrant.src_handle] = r_b
                t1 = 4
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                t0 += st.HandleGrant.SIZE
                mem64[t0 + st.HandleGrant.src_handle] = r_d
                t1 = 5
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = 0                                  // dup (overseer keeps r_d to arm FI_WEDGE)
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                addr @t0, desc_buf
                addr @t1, grants_buf
                mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
                t1 = 2
                mem32[t0 + st.ProcSpawnDesc.grants_len] = t1:32
                t1 = 0
                mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
                t1 = 12                                 // Mode 12: B5 permanent wedge child!
                mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
                movi @t1, 16384
                mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1

                a0 = sc.SYS_PROC_SPAWN
                movi @a1, H_ROOT_JOB
                movi @a2, H_CHECK_IMG
                addr @a3, desc_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '3'
                    invoke fail_step
                end
                r_c := r0                               // child_h

                // Wait for child's "rdy" msg (means DmaBuf is pinned & FI_WEDGE=2 is armed!)
            .b5_wait_rdy:
                addr @a2, m5_desc
                addr @t0, m5_rx_buf
                mem64[a2 + ipc.ChanMsgDesc.bytes_ptr] = t0
                t1 = 0
                mem64[a2 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = 64
                mem32[a2 + ipc.ChanMsgDesc.bytes_len] = t1:32
                t1 = 0
                mem32[a2 + ipc.ChanMsgDesc.handles_len] = t1:32
                a0 = sc.SYS_CHAN_RECV
                a1 := r_a
                invoke usys.u_syscall5
                t1 = err.ERR_AGAIN
                if r1 == t1 then
                    a0 = sc.SYS_THREAD_YIELD
                    invoke usys.u_syscall5
                    goto .b5_wait_rdy
                end

                // PID 1 (overseer) arms permanent B5 wedge (mode = 2) on BLK before killing child!
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_d
                a2 = devt.DEV_OP_FI_WEDGE
                a3 = 2
                a4 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '3'
                    invoke fail_step
                end

                // Kill child -> triggers dev_on_proc_teardown -> offlines BLK & quarantines 2 PFNs!
                a0 = sc.SYS_PROC_KILL
                a1 := r_c
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '3'
                    invoke fail_step
                end

                // Verify subsequent dev_open(DEV_KIND_BLK) returns ERR_DEVICE_LOST!
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_BLK
                a2 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_DEVICE_LOST
                if r1 ~= t1 then
                    a0 = '3'
                    invoke fail_step
                end

                addr @a0, msg_m6_7
                invoke log_cstr
                addr @a0, msg_m6_all
                invoke log_cstr
            end
            ret
        end

    // =========================================================================
    // run_m6_net_guest_a() — Guest A (10.0.2.1): Supervises netd, verifies
    //   Round-Trip #1, proc_kills netd -> verifies STREAM_ABORT ERR_PEER_CLOSED,
    //   respawns fresh netd & verifies Round-Trip #2!
    // =========================================================================
    align 4
    run_m6_net_guest_a:
        do
            let r_a @ abi.s0, r_b @ abi.s1, r_c @ abi.s2, r_d @ abi.s3, r_e @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                // Open VirtIO-Net device
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_NET
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'N'
                    invoke fail_step
                end
                r_a := r0                               // net_h

                // --- Instance #1 of netd ---
                a0 = sc.SYS_STREAM_CREATE
                movi @a1, H_ROOT_JOB
                a2 = typ.PAGE_SIZE
                a3 = 0
                addr @a4, m5_ends
                invoke usys.u_syscall5
                addr @t0, m5_ends
                r_b = mem64[t0 + 0]                     // app_end1
                r_c = mem64[t0 + 8]                     // netd_end1 -> GRANT_MOVE to Slot 4!

                addr @t0, grants_buf
                mem64[t0 + st.HandleGrant.src_handle] = r_a
                t1 = 3
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = 0                                  // dup net_h so overseer keeps it for respawn!
                mem32[t0 + st.HandleGrant.flags] = t1:32
                mem32[t0 + st.HandleGrant.pad] = t1:32

                t0 += st.HandleGrant.SIZE
                mem64[t0 + st.HandleGrant.src_handle] = r_c
                t1 = 4
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                addr @t0, desc_buf
                addr @t1, grants_buf
                mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
                t1 = 2
                mem32[t0 + st.ProcSpawnDesc.grants_len] = t1:32
                t1 = 0
                mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
                t1 = 1                                  // netd role = 1 (Guest A Server!)
                mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
                movi @t1, 16384
                mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1

                a0 = sc.SYS_PROC_SPAWN
                movi @a1, H_ROOT_JOB
                movi @a2, H_CHECK_IMG                   // Slot 3 = network.exe in mode >= 4!
                addr @a3, desc_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'N'
                    invoke fail_step
                end
                r_d := r0                               // netd1_h

                // Wait for Round-Trip #1 payload ("RUBY-OS-NETD-1!") forwarded over ByteStream!
            .na_wait1:
                a0 = sc.SYS_STREAM_READ
                a1 := r_b
                addr @a2, m5_rx_buf
                a3 = 64
                invoke usys.u_syscall5
                t1 = err.ERR_AGAIN
                if r1 == t1 then
                    a0 = sc.SYS_THREAD_YIELD
                    invoke usys.u_syscall5
                    goto .na_wait1
                end
                if r1 ~= err.OK then
                    a0 = 'N'
                    invoke fail_step
                end
                addr @t0, m5_rx_buf
                t1 = mem8[t0 + 13]                      // '1' in "RUBY-OS-NETD-1!"
                if t1 ~= '1' then
                    a0 = 'N'
                    invoke fail_step
                end
                addr @a0, msg_neta_1
                invoke log_cstr

                // Wait 40 ms so netd1 finishes echoing RT1 reply back to Guest B, then KILL netd1!
                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 8
                a3 = 0
                invoke usys.u_syscall5
                r_e := r0                               // timer port
                a0 = sc.SYS_CLOCK_MONOTONIC
                invoke usys.u_syscall5
                movi @t0, 40000000
                a2 = r0
                a2 += t0
                a0 = sc.SYS_PORT_TIMER
                a1 := r_e
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                a0 = sc.SYS_PORT_WAIT
                a1 := r_e
                addr @a2, m5_ev_buf
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5

                a0 = sc.SYS_PROC_KILL
                a1 := r_d
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'N'
                    invoke fail_step
                end

                // Verify abrupt kill caused STREAM_ABORT -> immediate ERR_PEER_CLOSED on app_end1!
                a0 = sc.SYS_STREAM_READ
                a1 := r_b
                addr @a2, m5_rx_buf
                a3 = 64
                invoke usys.u_syscall5
                t1 = err.ERR_PEER_CLOSED
                if r1 ~= t1 then
                    a0 = 'A'
                    invoke fail_step
                end
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_b
                invoke usys.u_syscall5
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_d
                invoke usys.u_syscall5
                addr @a0, msg_neta_2
                invoke log_cstr

                // --- Instance #2 of netd (Clean Restart!) ---
                a0 = sc.SYS_STREAM_CREATE
                movi @a1, H_ROOT_JOB
                a2 = typ.PAGE_SIZE
                a3 = 0
                addr @a4, m5_ends
                invoke usys.u_syscall5
                addr @t0, m5_ends
                r_b = mem64[t0 + 0]                     // app_end2
                r_c = mem64[t0 + 8]                     // netd_end2 -> GRANT_MOVE to Slot 4!

                addr @t0, grants_buf
                t0 += st.HandleGrant.SIZE
                mem64[t0 + st.HandleGrant.src_handle] = r_c

                a0 = sc.SYS_PROC_SPAWN
                movi @a1, H_ROOT_JOB
                movi @a2, H_CHECK_IMG
                addr @a3, desc_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'R'
                    invoke fail_step
                end
                r_d := r0                               // netd2_h

                // Wait for Round-Trip #2 payload ("RUBY-OS-NETD-2!") from Guest B via restarted netd!
            .na_wait2:
                a0 = sc.SYS_STREAM_READ
                a1 := r_b
                addr @a2, m5_rx_buf
                a3 = 64
                invoke usys.u_syscall5
                t1 = err.ERR_AGAIN
                if r1 == t1 then
                    a0 = sc.SYS_THREAD_YIELD
                    invoke usys.u_syscall5
                    goto .na_wait2
                end
                addr @t0, m5_rx_buf
                t1 = mem8[t0 + 13]                      // '2' in "RUBY-OS-NETD-2!"
                if t1 ~= '2' then
                    a0 = 'R'
                    invoke fail_step
                end

                // Wait 80 ms so netd2 finishes echoing RT2 reply back to Guest B before exiting!
                a0 = sc.SYS_CLOCK_MONOTONIC
                invoke usys.u_syscall5
                movi @t0, 80000000
                a2 = r0
                a2 += t0
                a0 = sc.SYS_PORT_TIMER
                a1 := r_e
                a3 = 2
                a4 = 0
                invoke usys.u_syscall5
                a0 = sc.SYS_PORT_WAIT
                a1 := r_e
                addr @a2, m5_ev_buf
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5

                a0 = sc.SYS_PROC_KILL
                a1 := r_d
                invoke usys.u_syscall5
                addr @a0, msg_neta_3
                invoke log_cstr
            end
            ret
        end

    // =========================================================================
    // run_m6_net_guest_b() — Guest B (10.0.2.2): Spawns client netd & verifies
    //   ARP + Round-Trip #1 (UDP) + Round-Trip #2 (TCP post-restart)!
    // =========================================================================
    align 4
    run_m6_net_guest_b:
        do
            let r_a @ abi.s0, r_b @ abi.s1, r_c @ abi.s2, r_d @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_NET
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'B'
                    invoke fail_step
                end
                r_a := r0

                a0 = sc.SYS_STREAM_CREATE
                movi @a1, H_ROOT_JOB
                a2 = typ.PAGE_SIZE
                a3 = 0
                addr @a4, m5_ends
                invoke usys.u_syscall5
                addr @t0, m5_ends
                r_b = mem64[t0 + 0]
                r_c = mem64[t0 + 8]

                addr @t0, grants_buf
                mem64[t0 + st.HandleGrant.src_handle] = r_a
                t1 = 3
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.flags] = t1:32
                mem32[t0 + st.HandleGrant.pad] = t1:32

                t0 += st.HandleGrant.SIZE
                mem64[t0 + st.HandleGrant.src_handle] = r_c
                t1 = 4
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                addr @t0, desc_buf
                addr @t1, grants_buf
                mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
                t1 = 2
                mem32[t0 + st.ProcSpawnDesc.grants_len] = t1:32
                t1 = 0
                mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
                t1 = 2                                  // netd role = 2 (Guest B Client!)
                mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
                movi @t1, 16384
                mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1

                a0 = sc.SYS_PROC_SPAWN
                movi @a1, H_ROOT_JOB
                movi @a2, H_CHECK_IMG
                addr @a3, desc_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'B'
                    invoke fail_step
                end
                r_d := r0

                a0 := r_d
                addr @a1, frec1_buf
                invoke wait_proc_done
                addr @t0, frec1_buf
                t1:32 = mem32[t0 + tt.FaultRecord.reason]
                if t1:32 ~= tt.FAULT_NONE then
                    a0 = 'B'
                    invoke fail_step
                end
                t1:32 = mem32[t0 + tt.FaultRecord.exit_status]
                if t1:32 ~= 0 then
                    a0 = 'B'
                    invoke fail_step
                end
                addr @a0, msg_netb_ok
                invoke log_cstr
            end
            ret
        end

    // =========================================================================
    // M7 Helpers: TOCTOU Mutator Thread + M7 SPSC Port Ring Suite & 2x Bench
    // =========================================================================

    // m7_mutator_thread(arg0=sq_va) — runs on sibling CPU (-smp 4), rapidly mutating
    // SQ entry slots [0..31] concurrently with kernel SQ doorbell snapshots!
    align 4
    m7_mutator_thread:
        do
            let sqva @ abi.s0, k @ abi.s1
            let a0 @ abi.arg0, t0 @ abi.t0, t1 @ abi.t1
            sqva = a0
            k = 0
        .mut_loop:
            addr @t0, m7_stop
            t1 = mem64[t0]
            if t1 ~= 0 then
                addr @t0, m7_done
                t1 = 1
                mem64[t0] = t1
                a0 = sc.SYS_THREAD_EXIT
                invoke usys.u_syscall5
            end
            // Flip slot (k & 31) opcode/target/len between valid & invalid values!
            t0 = k
            t0 &= 31
            t0 <<= 6
            t0 += ipc.PortRingHeader.SIZE
            t0 += sqva
            t1 = k
            t1 &= 1
            if t1 == 0 then
                t1 = 0xDEAD
                mem64[t0 + ipc.IoSubmitEntry.target] = t1
                t1 = 99
                mem16[t0 + ipc.IoSubmitEntry.opcode] = t1
                movi @t1, 0x12345678
                mem64[t0 + ipc.IoSubmitEntry.len] = t1
            else
                addr @t1, m7_blk_h
                t1 = mem64[t1]
                mem64[t0 + ipc.IoSubmitEntry.target] = t1
                t1 = ipc.IO_OP_READ
                mem16[t0 + ipc.IoSubmitEntry.opcode] = t1
                t1 = 512
                mem64[t0 + ipc.IoSubmitEntry.len] = t1
            end
            k += 1
            goto .mut_loop
        end

    // helper: m7_fill_read_ent(arg0=dst_64b, arg1=lba_bytes, arg2=req_id)
    align 4
    m7_fill_read_ent:
        do
            let dst @ abi.arg0, off @ abi.arg1, rid @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1
            t0 = 0
            t1 = 0
            while t0 <u 64 do
                mem64[dst + t0] = t1
                t0 += 8
            end
            mem64[dst + ipc.IoSubmitEntry.user_key] = rid
            addr @t0, m7_blk_h
            t0 = mem64[t0]
            mem64[dst + ipc.IoSubmitEntry.target] = t0
            addr @t0, m7_dma_h
            t0 = mem64[t0]
            mem64[dst + ipc.IoSubmitEntry.buf_handle] = t0
            t0 = ipc.IO_OP_READ
            mem16[dst + ipc.IoSubmitEntry.opcode] = t0
            mem64[dst + ipc.IoSubmitEntry.target_off] = off
            t0 = 512
            mem64[dst + ipc.IoSubmitEntry.len] = t0
            mem64[dst + ipc.IoSubmitEntry.req_id] = rid
            ret
        end

    // run_m7_suite() — M7 SPSC Port Rings (0x36), Hardening, TOCTOU Torture & 2x Microbench!
    align 4
    run_m7_suite:
        do
            let pt_h @ abi.s0, sq_va @ abi.s1, cq_va @ abi.s2, r_c @ abi.s3, r_d @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                // =============================================================
                // M7 TEST 1: Hardened port_ring_attach & Single Active Drain Mode
                // =============================================================
                // Allocate 2x 4 KiB VmObjs (SQ & CQ) and map RW
                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_ROOT_JOB
                movi @a2, typ.PAGE_SIZE
                a3 = 0
                invoke usys.u_syscall5
                addr @t0, m7_sq_vmo
                mem64[t0] = r0

                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_ROOT_JOB
                movi @a2, typ.PAGE_SIZE
                a3 = 0
                invoke usys.u_syscall5
                addr @t0, m7_cq_vmo
                mem64[t0] = r0

                movi @a0, H_SELF_SPACE
                a1 = 0
                addr @t0, m7_sq_vmo
                a2 = mem64[t0]
                a3 = 0
                movi @a4, typ.PAGE_SIZE
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                sq_va := r0
                addr @t0, m7_sq_va
                mem64[t0] = sq_va

                movi @a0, H_SELF_SPACE
                a1 = 0
                addr @t0, m7_cq_vmo
                a2 = mem64[t0]
                a3 = 0
                movi @a4, typ.PAGE_SIZE
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                cq_va := r0
                addr @t0, m7_cq_va
                mem64[t0] = cq_va

                // Negative 1: wrong Port capacity (cap=16 != 32) -> ERR_INVAL
                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 16
                a3 = 0
                invoke usys.u_syscall5
                r_c := r0
                a0 = sc.SYS_PORT_RING_ATTACH
                a1 := r_c
                addr @t0, m7_sq_vmo
                a2 = mem64[t0]
                addr @t0, m7_cq_vmo
                a3 = mem64[t0]
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_INVAL
                if r1 ~= t1 then
                    a0 = '1'
                    invoke fail_step
                end
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_c
                invoke usys.u_syscall5

                // Create cap=32 Port
                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_ROOT_JOB
                a2 = ipc.PORT_RING_CAP
                a3 = 0
                invoke usys.u_syscall5
                pt_h := r0

                // Negative 2: sq == cq -> ERR_INVAL
                a0 = sc.SYS_PORT_RING_ATTACH
                a1 := pt_h
                addr @t0, m7_sq_vmo
                a2 = mem64[t0]
                a3 := a2
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_INVAL
                if r1 ~= t1 then
                    a0 = '1'
                    invoke fail_step
                end

                // Negative 3: non-zero flags -> ERR_INVAL
                a0 = sc.SYS_PORT_RING_ATTACH
                a1 := pt_h
                addr @t0, m7_sq_vmo
                a2 = mem64[t0]
                addr @t0, m7_cq_vmo
                a3 = mem64[t0]
                a4 = 1
                invoke usys.u_syscall5
                t1 = err.ERR_INVAL
                if r1 ~= t1 then
                    a0 = '1'
                    invoke fail_step
                end

                // Positive attach!
                a0 = sc.SYS_PORT_RING_ATTACH
                a1 := pt_h
                addr @t0, m7_sq_vmo
                a2 = mem64[t0]
                addr @t0, m7_cq_vmo
                a3 = mem64[t0]
                a4 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '1'
                    invoke fail_step
                end

                // Verify PortRingHeader magic ("PRNG"), version=1, entry_size=64, ring_mask=31
                t0:32 = mem32[sq_va + ipc.PortRingHeader.magic]
                movi @t1, ipc.PORT_RING_MAGIC
                if t0:32 ~= t1:32 then
                    a0 = '1'
                    invoke fail_step
                end
                t0:32 = mem32[cq_va + ipc.PortRingHeader.ring_mask]
                if t0:32 ~= ipc.PORT_RING_MASK then
                    a0 = '1'
                    invoke fail_step
                end

                // Negative 4: re-attach -> ERR_BUSY
                a0 = sc.SYS_PORT_RING_ATTACH
                a1 := pt_h
                addr @t0, m7_sq_vmo
                a2 = mem64[t0]
                addr @t0, m7_cq_vmo
                a3 = mem64[t0]
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_BUSY
                if r1 ~= t1 then
                    a0 = '1'
                    invoke fail_step
                end

                // Negative 5: vmobj_seal_exec on attached ring VmObj -> ERR_BUSY!
                a0 = sc.SYS_VMOBJ_SEAL_EXEC
                addr @t0, m7_sq_vmo
                a1 = mem64[t0]
                a2 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_BUSY
                if r1 ~= t1 then
                    a0 = '1'
                    invoke fail_step
                end

                // Negative 6: Single Active Drain Mode — port_wait with non-zero out_ptr -> ERR_BUSY!
                a0 = sc.SYS_PORT_WAIT
                a1 := pt_h
                addr @a2, m5_ev_buf
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_BUSY
                if r1 ~= t1 then
                    a0 = '1'
                    invoke fail_step
                end

                // Negative 7: port_wait(pt_h, 0, 1, 0) -> ERR_INVAL!
                a0 = sc.SYS_PORT_WAIT
                a1 := pt_h
                a2 = 0
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_INVAL
                if r1 ~= t1 then
                    a0 = '1'
                    invoke fail_step
                end

                // Positive 8: port_wait(pt_h, 0, 0, now + 2 ms) -> ERR_TIMED_OUT!
                a0 = sc.SYS_CLOCK_MONOTONIC
                invoke usys.u_syscall5
                movi @t0, 2000000
                a4 = r0
                a4 += t0
                a0 = sc.SYS_PORT_WAIT
                a1 := pt_h
                a2 = 0
                a3 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_TIMED_OUT
                if r1 ~= t1 then
                    a0 = '1'
                    invoke fail_step
                end
                addr @a0, msg_m7_1
                invoke log_cstr

                // =============================================================
                // M7 TEST 2: Monotonic Index Security & Mid-Batch Tail Safety
                // =============================================================
                // Open VirtIO-Blk & create 4 KiB DmaBuf
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_BLK
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '2'
                    invoke fail_step
                end
                addr @t0, m7_blk_h
                mem64[t0] = r0

                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_ROOT_JOB
                movi @a2, typ.PAGE_SIZE
                a3 = 0
                invoke usys.u_syscall5
                r_c := r0
                a0 = sc.SYS_DMABUF_CREATE
                a1 := r_c
                a2 = 0
                movi @a3, typ.PAGE_SIZE
                a4 = devt.DMA_DIR_BIDIR
                addr @t0, m7_blk_h
                a5 = mem64[t0]
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '2'
                    invoke fail_step
                end
                addr @t0, m7_dma_h
                mem64[t0] = r0

                // Corrupt sq.head backward (0xFFFFFFFF) -> ERR_INVAL!
                movi @t0, 0xffffffff
                mem32[sq_va + ipc.PortRingHeader.head] = t0:32
                a0 = sc.SYS_PORT_SUBMIT_BATCH
                a1 := pt_h
                a2 = 0
                a3 = 0
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_INVAL
                if r1 ~= t1 then
                    a0 = '2'
                    invoke fail_step
                end

                // Corrupt sq.head > cap (33) -> ERR_INVAL!
                t0 = 33
                mem32[sq_va + ipc.PortRingHeader.head] = t0:32
                a0 = sc.SYS_PORT_SUBMIT_BATCH
                a1 := pt_h
                a2 = 0
                a3 = 0
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_INVAL
                if r1 ~= t1 then
                    a0 = '2'
                    invoke fail_step
                end

                // Mid-batch failure: 4 entries where #0,#1 valid, #2 bad target, #3 valid!
                a0 = sq_va
                a0 += 128
                a1 = 0
                a2 = 10
                invoke m7_fill_read_ent
                a0 = sq_va
                a0 += 192
                a1 = 512
                a2 = 11
                invoke m7_fill_read_ent
                a0 = sq_va
                a0 += 256
                a1 = 1024
                a2 = 12
                invoke m7_fill_read_ent
                // Sabotage entry #2 target handle!
                a0 = sq_va
                a0 += 256
                movi @t0, 0xDEAD
                mem64[a0 + ipc.IoSubmitEntry.target] = t0
                a0 = sq_va
                a0 += 320
                a1 = 1536
                a2 = 13
                invoke m7_fill_read_ent

                if_arch aarch64
                    dmb ishst
                elseif_arch x86
                    sfence
                end
                t0 = 4
                mem32[sq_va + ipc.PortRingHeader.head] = t0:32
                a0 = sc.SYS_PORT_SUBMIT_BATCH
                a1 := pt_h
                a2 = 0
                a3 = 0
                a4 = 0
                invoke usys.u_syscall5
                // MUST return (2, OK), sq.tail == 2 (entry #2 NOT dropped!), cq.head == 2!
                if r1 ~= err.OK then
                    a0 = '2'
                    invoke fail_step
                end
                if r0 ~= 2 then
                    a0 = '2'
                    invoke fail_step
                end
                t0:32 = mem32[sq_va + ipc.PortRingHeader.tail]
                if t0:32 ~= 2 then
                    a0 = '2'
                    invoke fail_step
                end
                t0:32 = mem32[cq_va + ipc.PortRingHeader.head]
                if t0:32 ~= 2 then
                    a0 = '2'
                    invoke fail_step
                end

                // port_wait(pt_h, 0, 0, 0) -> returns (2, OK) without copying!
                a0 = sc.SYS_PORT_WAIT
                a1 := pt_h
                a2 = 0
                a3 = 0
                a4 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '2'
                    invoke fail_step
                end
                if r0 ~= 2 then
                    a0 = '2'
                    invoke fail_step
                end

                // Corrupt cq.tail backward (0xFFFFFFFF) & ahead of head (3) -> ERR_INVAL!
                movi @t0, 0xffffffff
                mem32[cq_va + ipc.PortRingHeader.tail] = t0:32
                a0 = sc.SYS_PORT_WAIT
                a1 := pt_h
                a2 = 0
                a3 = 0
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_INVAL
                if r1 ~= t1 then
                    a0 = '2'
                    invoke fail_step
                end
                t0 = 3
                mem32[cq_va + ipc.PortRingHeader.tail] = t0:32
                a0 = sc.SYS_PORT_WAIT
                a1 := pt_h
                a2 = 0
                a3 = 0
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_INVAL
                if r1 ~= t1 then
                    a0 = '2'
                    invoke fail_step
                end

                // Consume 2 CQ events, repair entry #2, kick again -> completes #2 and #3!
                t0 = 2
                mem32[cq_va + ipc.PortRingHeader.tail] = t0:32
                a0 = sq_va
                a0 += 256
                a1 = 1024
                a2 = 12
                invoke m7_fill_read_ent
                a0 = sc.SYS_PORT_SUBMIT_BATCH
                a1 := pt_h
                a2 = 0
                a3 = 0
                a4 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '2'
                    invoke fail_step
                end
                if r0 ~= 2 then
                    a0 = '2'
                    invoke fail_step
                end
                t0:32 = mem32[sq_va + ipc.PortRingHeader.tail]
                if t0:32 ~= 4 then
                    a0 = '2'
                    invoke fail_step
                end
                t0:32 = mem32[cq_va + ipc.PortRingHeader.head]
                if t0:32 ~= 4 then
                    a0 = '2'
                    invoke fail_step
                end
                mem32[cq_va + ipc.PortRingHeader.tail] = t0:32
                addr @a0, msg_m7_2
                invoke log_cstr

                // =============================================================
                // M7 TEST 3: SMP TOCTOU Mutator Thread Torture (-smp 4)
                // =============================================================
                addr @t0, m7_stop
                t1 = 0
                mem64[t0] = t1
                addr @t0, m7_done
                mem64[t0] = t1

                a0 = sc.SYS_THREAD_CREATE
                movi @a1, H_SELF_PROC
                addr @a2, m7_mutator_thread
                addr @a3, m7_mut_stk
                movi @t0, 4080
                a3 += t0
                a4 := sq_va
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '3'
                    invoke fail_step
                end

                // Hammer 128 SQ doorbell kicks while sibling CPU mutates SQ entries!
                r_c = 0
                r_d = 4                                 // current sq.head
                while r_c <u 128 do
                    // Fill slot (r_d & 31) with valid READ, advance head by 1, kick doorbell
                    t0 = r_d
                    t0 &= 31
                    t0 <<= 6
                    t0 += ipc.PortRingHeader.SIZE
                    a0 = sq_va
                    a0 += t0
                    a1 = 0
                    a2 = 100
                    a2 += r_c
                    invoke m7_fill_read_ent
                    // Only advance sq.head if previous entry was consumed (sq.tail == r_d)
                    t0:32 = mem32[sq_va + ipc.PortRingHeader.tail]
                    if t0:32 == r_d:32 then
                        r_d += 1
                        if_arch aarch64
                            dmb ishst
                        elseif_arch x86
                            sfence
                        end
                        mem32[sq_va + ipc.PortRingHeader.head] = r_d:32
                    end
                    a0 = sc.SYS_PORT_SUBMIT_BATCH
                    a1 := pt_h
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    invoke usys.u_syscall5
                    // Drain any completed CQ events cleanly
                    t0:32 = mem32[cq_va + ipc.PortRingHeader.head]
                    mem32[cq_va + ipc.PortRingHeader.tail] = t0:32
                    r_c += 1
                end

                // Stop mutator thread & wait for clean exit
                addr @t0, m7_stop
                t1 = 1
                mem64[t0] = t1
            .wait_mut:
                addr @t0, m7_done
                t1 = mem64[t0]
                if t1 == 0 then
                    a0 = sc.SYS_THREAD_YIELD
                    invoke usys.u_syscall5
                    goto .wait_mut
                end
                addr @a0, msg_m7_3
                invoke log_cstr

                // =============================================================
                // M7 TEST 4: Clean Port Teardown/Re-Attach + 2x Throughput Benchmark!
                // =============================================================
                // Close pt_h -> verifies OBJ_PORT ref_count==0 unpins VMO_F_RING_PINNED!
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := pt_h
                invoke usys.u_syscall5

                // Create fresh cap=32 ring Port + baseline copy-mode Port
                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_ROOT_JOB
                a2 = ipc.PORT_RING_CAP
                a3 = 0
                invoke usys.u_syscall5
                pt_h := r0                              // ring port
                a0 = sc.SYS_PORT_RING_ATTACH
                a1 := pt_h
                addr @t0, m7_sq_vmo
                a2 = mem64[t0]
                addr @t0, m7_cq_vmo
                a3 = mem64[t0]
                a4 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '4'
                    invoke fail_step
                end

                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_ROOT_JOB
                a2 = ipc.PORT_RING_CAP
                a3 = 0
                invoke usys.u_syscall5
                r_c := r0                               // baseline copy-mode port

                // Warmup both paths (16 ops each)
                r_d = 0
                while r_d <u 16 do
                    addr @a0, m7_sq_ent
                    a1 = 0
                    a2 = 1
                    invoke m7_fill_read_ent
                    a0 = sc.SYS_PORT_SUBMIT_BATCH
                    a1 := r_c
                    addr @a2, m7_sq_ent
                    a3 = 1
                    a4 = 0
                    invoke usys.u_syscall5
                    a0 = sc.SYS_PORT_WAIT
                    a1 := r_c
                    addr @a2, m5_ev_buf
                    a3 = 1
                    a4 = 0
                    invoke usys.u_syscall5
                    r_d += 1
                end
                r_d = 0
                while r_d <u 16 do
                    t0 = r_d
                    t0 <<= 6
                    t0 += ipc.PortRingHeader.SIZE
                    a0 = sq_va
                    a0 += t0
                    a1 = 0
                    a2 = 1
                    a2 += r_d
                    invoke m7_fill_read_ent
                    r_d += 1
                end
                t0 = 16
                mem32[sq_va + ipc.PortRingHeader.head] = t0:32
                a0 = sc.SYS_PORT_SUBMIT_BATCH
                a1 := pt_h
                a2 = 0
                a3 = 0
                a4 = 0
                invoke usys.u_syscall5
                mem32[cq_va + ipc.PortRingHeader.tail] = t0:32

                // Alternating A / B / A / B benchmark: 2 rounds x 128 ops = 256 completed, drained ops each!
                addr @t0, m7_base_ns
                t1 = 0
                mem64[t0] = t1
                addr @t0, m7_ring_ns
                mem64[t0] = t1

                // Track ring cursor in m7_stop (reused temp: starts at 16!)
                addr @t0, m7_stop
                t1 = 16
                mem64[t0] = t1

                // 2 alternating rounds (round stored in m7_done)
                addr @t0, m7_done
                t1 = 0
                mem64[t0] = t1
            .bench_round:
                addr @t0, m7_done
                t1 = mem64[t0]
                if t1 >=u 2 then
                    goto .bench_check
                end

                // --- Path A: Baseline port_submit_batch + port_wait (128 ops) ---
                a0 = sc.SYS_CLOCK_MONOTONIC
                invoke usys.u_syscall5
                addr @t0, m6_gfs_pt
                mem64[t0] = r0                          // t_start
                r_d = 0
                while r_d <u 128 do
                    addr @a0, m7_sq_ent
                    a1 = 0
                    a2 = 1
                    a2 += r_d
                    invoke m7_fill_read_ent
                    a0 = sc.SYS_PORT_SUBMIT_BATCH
                    a1 := r_c
                    addr @a2, m7_sq_ent
                    a3 = 1
                    a4 = 0
                    invoke usys.u_syscall5
                    if r0 ~= 1 then
                        a0 = '4'
                        invoke fail_step
                    end
                    a0 = sc.SYS_PORT_WAIT
                    a1 := r_c
                    addr @a2, m5_ev_buf
                    a3 = 1
                    a4 = 0
                    invoke usys.u_syscall5
                    if r0 ~= 1 then
                        a0 = '4'
                        invoke fail_step
                    end
                    r_d += 1
                end
                a0 = sc.SYS_CLOCK_MONOTONIC
                invoke usys.u_syscall5
                addr @t0, m6_gfs_pt
                t1 = mem64[t0]
                r0 -= t1
                addr @t0, m7_base_ns
                t1 = mem64[t0]
                t1 += r0
                mem64[t0] = t1

                // --- Path B: Mapped SPSC Ring (8 x 16-op batches = 128 ops, 0 port_wait syscalls!) ---
                a0 = sc.SYS_CLOCK_MONOTONIC
                invoke usys.u_syscall5
                addr @t0, m6_gfs_pt
                mem64[t0] = r0
                r_d = 0
                while r_d <u 8 do
                    addr @t0, m7_stop
                    a4 = mem64[t0]                      // cur ring head
                    a5 = 0
                    while a5 <u 16 do
                        t0 = a4
                        t0 += a5
                        t0 &= 31
                        t0 <<= 6
                        t0 += ipc.PortRingHeader.SIZE
                        a0 = sq_va
                        a0 += t0
                        a1 = 0
                        a2 = 1
                        a2 += a5
                        invoke m7_fill_read_ent
                        a5 += 1
                    end
                    a4 += 16
                    addr @t0, m7_stop
                    mem64[t0] = a4
                    if_arch aarch64
                        dmb ishst
                    elseif_arch x86
                        sfence
                    end
                    mem32[sq_va + ipc.PortRingHeader.head] = a4:32
                    a0 = sc.SYS_PORT_SUBMIT_BATCH
                    a1 := pt_h
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    invoke usys.u_syscall5
                    if r0 ~= 16 then
                        a0 = '4'
                        invoke fail_step
                    end
                    // Zero-syscall mapped CQ drain & status verification!
                    if_arch aarch64
                        dmb ishld
                    elseif_arch x86
                        lfence
                    end
                    addr @t0, m7_stop
                    a4 = mem64[t0]
                    t0:32 = mem32[cq_va + ipc.PortRingHeader.head]
                    if t0:32 ~= a4:32 then
                        a0 = '4'
                        invoke fail_step
                    end
                    // Verify all 16 CQ slots had status == OK & result0 == 512
                    a5 = a4
                    a5 -= 16
                    while a5 <u a4 do
                        t0 = a5
                        t0 &= 31
                        t0 <<= 6
                        t0 += ipc.PortRingHeader.SIZE
                        t0 += cq_va
                        t1:32 = mem32[t0 + ipc.PortEvent.status]
                        if t1:32 ~= 0 then
                            a0 = '4'
                            invoke fail_step
                        end
                        t1 = mem64[t0 + ipc.PortEvent.result0]
                        if t1 ~= 512 then
                            a0 = '4'
                            invoke fail_step
                        end
                        a5 += 1
                    end
                    if_arch aarch64
                        dmb ish
                    elseif_arch x86
                        sfence
                    end
                    mem32[cq_va + ipc.PortRingHeader.tail] = a4:32
                    r_d += 1
                end
                a0 = sc.SYS_CLOCK_MONOTONIC
                invoke usys.u_syscall5
                addr @t0, m6_gfs_pt
                t1 = mem64[t0]
                r0 -= t1
                addr @t0, m7_ring_ns
                t1 = mem64[t0]
                t1 += r0
                mem64[t0] = t1

                addr @t0, m7_done
                t1 = mem64[t0]
                t1 += 1
                mem64[t0] = t1
                goto .bench_round

            .bench_check:
                // Assert >= 2x ops/sec throughput (base_ns >= 2 * ring_ns)!
                addr @t0, m7_base_ns
                a0 = mem64[t0]
                addr @t0, m7_ring_ns
                a1 = mem64[t0]
                if a1 == 0 then
                    a0 = '4'
                    invoke fail_step
                end
                a1 <<= 1                                // 2 * ring_ns
                if a0 <u a1 then
                    a0 = 'B'
                    invoke fail_step
                end

                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_c
                invoke usys.u_syscall5
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := pt_h
                invoke usys.u_syscall5

                addr @a0, msg_m7_4
                invoke log_cstr
                addr @a0, msg_m7_all
                invoke log_cstr
            end
            ret
        end

    // =========================================================================
    // PID 1 Bare-Metal Supervisor (entry_arg == 0; Spec 12)
    // Single-Port event loop: supervises netd + isolated agent + shell cohort,
    // serves exact control verbs over ChannelEnd (status, ask rng, spawn <name>, power off/halt),
    // inspects FaultRecord on crash and auto-respawns!
    // =========================================================================
    align 4
    overseer_send_reply:
        // arg0 = cstr_ptr, arg1 = optional handle to GRANT_MOVE (0 = none),
        // arg2 = optional rights_mask (0 -> typ.RIGHT_ALL)
        // returns ret0 = send_err (err.OK on success; caller cleans up opt handle on failure!)
        do
            let s @ abi.s0, gh @ abi.s1, rmask @ abi.s2, n @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                s = a0
                gh = a1
                rmask = a2
                if rmask == 0 then
                    movi @rmask, typ.RIGHT_ALL
                end
                n = 0
                while n <u 120 do
                    t0 = mem8[s + n]
                    if t0 == 0 then
                        break
                    end
                    n += 1
                end
                addr @t0, k_chan_desc
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = s
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = n:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32
                if gh ~= 0 then
                    addr @a2, k_gr_one
                    mem64[a2 + st.HandleGrant.src_handle] = gh
                    mem32[a2 + st.HandleGrant.dst_slot] = t1:32
                    mem32[a2 + st.HandleGrant.rights_mask] = rmask:32
                    t1 = st.GRANT_MOVE
                    mem32[a2 + st.HandleGrant.flags] = t1:32
                    t1 = 0
                    mem32[a2 + st.HandleGrant.pad] = t1:32
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = a2
                    t1 = 1
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                else
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                end
                a0 = sc.SYS_CHAN_SEND
                addr @t1, k_ctl_h
                a1 = mem64[t1]
                addr @a2, k_chan_desc
                invoke usys.u_syscall5
                r0 := r1
            end
            ret
        end

    // overseer_ensure_initrd() -> (ret0=iva, ret1=ilen) or (0, 0) on error
    // Lazily maps Slot 5 (H_INITRD) RO once and validates the GRD1 archive via grd1.probe.
    align 4
    overseer_ensure_initrd:
        do
            let iva @ abi.s0, ilen @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            addr @t0, k_initrd_va
            r0 = mem64[t0]
            if r0 ~= 0 then
                addr @t0, k_initrd_len
                r1 = mem64[t0]
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, locals(total_bytes: u64), align 16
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
                addr_stack @a3, frame.total_bytes
                invoke grd1.probe
                if r0 == 0 then
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, H_SELF_SPACE
                    a2 := iva
                    movi @a3, typ.PAGE_SIZE
                    invoke usys.u_syscall5
                    iva = 0
                    goto .done
                end
                ilen = mem64[stack + frame.total_bytes]

                // Unmap probe page 0 & remap full archive RO!
                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_SELF_SPACE
                a2 := iva
                movi @a3, typ.PAGE_SIZE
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
                addr @t0, k_initrd_va
                mem64[t0] = iva
                addr @t0, k_initrd_len
                mem64[t0] = ilen
            .done:
                r0 := iva
                r1 := ilen
            end
            ret
        end

    // overseer_load_initrd_gex(arg0=name_cstr) -> ret0=sealed_vmo_h (0 if not found)
    // Maps Slot 5 RO initrd archive, parses GRD1 table via user/lib/grd1.asm, carves & seals a VmObj!
    align 4
    overseer_load_initrd_gex:
        do
            let nm @ abi.s0, iva @ abi.s1, ilen @ abi.s2, dsz @ abi.s3, vmo_h @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(psz: u64, dst_va: u64, ent_ptr: u64, ent_len: u64), align 16
                nm := a0
                vmo_h = 0

                invoke overseer_ensure_initrd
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
                addr_stack @a4, frame.ent_ptr
                addr_stack @a5, frame.ent_len
                invoke grd1.find
                if r0 == 0 then
                    goto .done
                end
                dsz = mem64[stack + frame.ent_len]

                // Create page-rounded VmObj, map RW, copy payload, unmap, and seal RO+X!
                a2 := dsz
                movi @t0, typ.PAGE_OFFSET_MASK
                a2 += t0
                movi @t0, typ.PAGE_MASK
                a2 &= t0
                mem64[stack + frame.psz] = a2

                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_ROOT_JOB
                a3 = 0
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
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := vmo_h
                    invoke usys.u_syscall5
                    vmo_h = 0
                    goto .done
                end
                mem64[stack + frame.dst_va] = r0

                a0 := r0
                a1 = mem64[stack + frame.ent_ptr]
                a2 := dsz
                invoke mem.copy

                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_SELF_SPACE
                a2 = mem64[stack + frame.dst_va]
                a3 = mem64[stack + frame.psz]
                invoke usys.u_syscall5

                a0 = sc.SYS_VMOBJ_SEAL_EXEC
                a1 := vmo_h
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := vmo_h
                    invoke usys.u_syscall5
                    vmo_h = 0
                end
            .done:
                r0 := vmo_h
            end
            ret
        end

    // overseer_spawn_storage(arg0=blk_h, arg1=img_h, arg2=entry_arg, arg3=out_job_ptr, arg4=out_proc_ptr)
    //   -> (ret0=cli_chan_h, ret1=err.OK or negative err)
    // Spawns userspace storage.exe in a RAM-scaled child Job (32..256 MiB, shift=3, cpu_weight=100,
    // max_handles=128) with stack_bytes=65536, Slot 3 = blk_h (GRANT_DUP), Slot 4 = stor_srv (GRANT_MOVE).
    align 4
    overseer_spawn_storage:
        do
            let blk_h @ abi.s0, img_h @ abi.s1, earg @ abi.s2, cli_h @ abi.s3, srv_h @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(out_j: u64, out_p: u64, job_h: u64, res_e: u64, pair: u64[2]), align 16
                blk_h := a0
                img_h := a1
                earg := a2
                mem64[stack + frame.out_j] = a3
                mem64[stack + frame.out_p] = a4
                cli_h = 0
                srv_h = 0
                t0 = 0
                mem64[stack + frame.job_h] = t0

                if blk_h == 0 then
                    r0 = 0
                    r1 = err.ERR_BAD_HANDLE
                    goto .done
                end
                if img_h == 0 then
                    r0 = 0
                    r1 = err.ERR_NOT_FOUND
                    goto .done
                end

                a0 = sc.SYS_CHAN_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 16
                a3 = 0
                addr_stack @a4, frame.pair
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                addr_stack @t0, frame.pair
                cli_h = mem64[t0 + 0]
                srv_h = mem64[t0 + 8]

                a0 = sc.SYS_JOB_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.res_e] = r1
                    goto .fail
                end
                mem64[stack + frame.job_h] = r0

                movi @a0, 33554432                      // 32..256 MiB RAM-scaled cap for storage.exe
                a1 = 3
                movi @a2, 268435456
                invoke overseer_scale_quota
                addr @t0, quota_buf
                mem64[t0 + st.JobQuotaDesc.mem_limit] = r0
                t1 = 100
                mem32[t0 + st.JobQuotaDesc.cpu_weight] = t1:32
                t1 = 128
                mem32[t0 + st.JobQuotaDesc.max_handles] = t1:32
                t1 = 0
                mem64[t0 + st.JobQuotaDesc.cpu_mask] = t1
                mem64[t0 + st.JobQuotaDesc.flags] = t1
                a0 = sc.SYS_JOB_SET_QUOTA
                a1 = mem64[stack + frame.job_h]
                addr @a2, quota_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.res_e] = r1
                    goto .fail
                end

                // Pre-wire storage.exe HandleGrant[2]:
                //   Slot 3 = blk_h    (GRANT_DUP,  RIGHT_ALL)
                //   Slot 4 = stor_srv (GRANT_MOVE, RIGHT_ALL)
                addr @t0, grants_buf
                mem64[t0 + st.HandleGrant.src_handle] = blk_h
                t1 = 3
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = 0                                  // GRANT_DUP
                mem32[t0 + st.HandleGrant.flags] = t1:32
                mem32[t0 + st.HandleGrant.pad] = t1:32

                t0 += st.HandleGrant.SIZE
                mem64[t0 + st.HandleGrant.src_handle] = srv_h
                t1 = 4
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                addr @t0, desc_buf
                addr @t1, grants_buf
                mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
                t1 = 2
                mem32[t0 + st.ProcSpawnDesc.grants_len] = t1:32
                t1 = 0
                mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
                mem64[t0 + st.ProcSpawnDesc.entry_arg] = earg
                movi @t1, 65536
                mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1
                t1 = 0
                mem64[t0 + st.ProcSpawnDesc.bootstrap_vmo] = t1
                mem64[t0 + st.ProcSpawnDesc.exception_port] = t1
                addr @t1, str_netd_gex
                mem64[t0 + st.ProcSpawnDesc.name_ptr] = t1
                t1 = 11
                mem32[t0 + st.ProcSpawnDesc.name_len] = t1:32
                t1 = 0
                mem32[t0 + st.ProcSpawnDesc.pad] = t1:32

                a0 = sc.SYS_PROC_SPAWN
                a1 = mem64[stack + frame.job_h]
                a2 := img_h
                addr @a3, desc_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.res_e] = r1
                    goto .fail
                end

                t0 = mem64[stack + frame.out_j]
                if t0 ~= 0 then
                    t1 = mem64[stack + frame.job_h]
                    mem64[t0] = t1
                end
                t0 = mem64[stack + frame.out_p]
                if t0 ~= 0 then
                    mem64[t0] = r0
                end
                r0 := cli_h
                r1 = err.OK
                goto .done

            .fail:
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
                a1 = mem64[stack + frame.job_h]
                if a1 ~= 0 then
                    a0 = sc.SYS_JOB_KILL
                    invoke usys.u_syscall5
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 = mem64[stack + frame.job_h]
                    invoke usys.u_syscall5
                end
                r0 = 0
                r1 = mem64[stack + frame.res_e]
            .done:
            end
            ret
        end

    // overseer_load_gfs_gex(arg0=rel_ptr, arg1=rel_len) -> ret0=sealed_exec_vmo_h (0 on error)
    // Loads a disk-backed EXE1 binary from userspace storage.exe (e.g. "System/Commands/hello.exe") via
    // Storage Protocol v1 open_path + map_file_as_memory: validates EXE1 header & file_bytes,
    // copies into a fresh anonymous VmObj, unmaps both, closes fvmo, and calls SYS_VMOBJ_SEAL_EXEC(..., 0).
    // Guarantees zero leaked handles or VM mappings on EVERY success and error exit path!
    align 4
    overseer_load_gfs_gex:
        do
            let rel_p @ abi.s0, rel_l @ abi.s1, file_id @ abi.s2, fvmo_h @ abi.s3, exec_h @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(fsize: u64, map_len: u64, src_va: u64, dst_va: u64, fbytes: u64, fvmo_tmp: u64), align 16
                rel_p = a0
                rel_l = a1
                file_id = 0
                fvmo_h = 0
                exec_h = 0
                t0 = 0
                mem64[stack + frame.map_len] = t0
                mem64[stack + frame.src_va] = t0
                mem64[stack + frame.dst_va] = t0
                mem64[stack + frame.fvmo_tmp] = t0

                addr @t0, k_storage_chan_h
                a0 = mem64[t0]
                if a0 == 0 then
                    goto .fail
                end

                // 1. Resolve file on storage.exe via Storage Protocol v1 open_path
                addr @a1, k_storage_port
                a2 = 0
                a3 := rel_p
                a4 := rel_l
                addr @a5, k_storage_oinfo
                invoke storage.open_path
                if r0 ~= err.OK then
                    goto .fail
                end

                // 2. Verify regular file & enforce [ExeHeader.SIZE .. 4 MiB] byte bounds
                addr @t0, k_storage_oinfo
                t1 = mem16[t0 + sproto.ObjectInfo.kind]
                if t1 ~= sproto.OBJECT_KIND_FILE then
                    goto .fail
                end
                file_id = mem64[t0 + sproto.ObjectInfo.object_id]
                t1 = mem64[t0 + sproto.ObjectInfo.size_bytes]
                if t1 <u gex_abi.ExeHeader.SIZE then
                    goto .fail
                end
                movi @t0, 4194304                       // 4 MiB ceiling (matches child Job quota)
                if t1 >u t0 then
                    goto .fail
                end
                mem64[stack + frame.fsize] = t1

                // Compute page-aligned mapping size
                a4 = t1
                movi @t0, typ.PAGE_OFFSET_MASK
                a4 += t0
                movi @t0, typ.PAGE_MASK
                a4 &= t0
                mem64[stack + frame.map_len] = a4

                // 3. Obtain sealed RO VmObj snapshot via map_file_as_memory & map RO
                addr @t0, k_storage_chan_h
                a0 = mem64[t0]
                addr @a1, k_storage_port
                a2 := file_id
                addr_stack @a3, frame.fvmo_tmp
                invoke storage.map_file_as_memory
                if r0 ~= err.OK then
                    goto .fail
                end
                fvmo_h = mem64[stack + frame.fvmo_tmp]

                movi @a0, H_SELF_SPACE
                a1 = 0
                a2 := fvmo_h
                a3 = 0
                a4 = mem64[stack + frame.map_len]
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .fail
                end
                mem64[stack + frame.src_va] = r0

                // 4. Pre-check EXE1 magic & logical file_bytes <= fsize
                t0:32 = mem32[r0 + gex_abi.ExeHeader.magic]
                movi @t1, gex_abi.EXE_MAGIC
                if t0:32 ~= t1:32 then
                    goto .fail
                end
                t0 = mem64[r0 + gex_abi.ExeHeader.file_bytes]
                if t0 <u gex_abi.ExeHeader.SIZE then
                    goto .fail
                end
                t1 = mem64[stack + frame.fsize]
                if t0 >u t1 then
                    goto .fail
                end
                mem64[stack + frame.fbytes] = t0

                // 5. Allocate fresh anonymous VMO in H_ROOT_JOB, map RW, copy file_bytes!
                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_ROOT_JOB
                a2 = mem64[stack + frame.map_len]
                a3 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                exec_h := r0

                movi @a0, H_SELF_SPACE
                a1 = 0
                a2 := exec_h
                a3 = 0
                a4 = mem64[stack + frame.map_len]
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .fail
                end
                mem64[stack + frame.dst_va] = r0

                // Copy fbytes from src_va -> dst_va via std/mem.copy
                a0 := r0
                a1 = mem64[stack + frame.src_va]
                a2 = mem64[stack + frame.fbytes]
                invoke mem.copy

                // 6. Unmap BOTH mappings & close fvmo BEFORE sealing exec_h!
                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_SELF_SPACE
                a2 = mem64[stack + frame.dst_va]
                a3 = mem64[stack + frame.map_len]
                invoke usys.u_syscall5
                t0 = 0
                mem64[stack + frame.dst_va] = t0

                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_SELF_SPACE
                a2 = mem64[stack + frame.src_va]
                a3 = mem64[stack + frame.map_len]
                invoke usys.u_syscall5
                t0 = 0
                mem64[stack + frame.src_va] = t0

                a0 = sc.SYS_HANDLE_CLOSE
                a1 := fvmo_h
                invoke usys.u_syscall5
                fvmo_h = 0

                // 7. Seal anonymous VMO W^X -> RO+X!
                a0 = sc.SYS_VMOBJ_SEAL_EXEC
                a1 := exec_h
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                r0 := exec_h
                goto .done

            .fail:
                a2 = mem64[stack + frame.dst_va]
                if a2 ~= 0 then
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, H_SELF_SPACE
                    a3 = mem64[stack + frame.map_len]
                    invoke usys.u_syscall5
                end
                a2 = mem64[stack + frame.src_va]
                if a2 ~= 0 then
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, H_SELF_SPACE
                    a3 = mem64[stack + frame.map_len]
                    invoke usys.u_syscall5
                end
                if fvmo_h ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := fvmo_h
                    invoke usys.u_syscall5
                end
                if exec_h ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := exec_h
                    invoke usys.u_syscall5
                end
                r0 = 0
            .done:
            end
            ret
        end

    // overseer_load_initrd_data_vmo(arg0=name_cstr) -> ret0=data_vmo_h (0 if not found)
    // Carves a named data file (e.g. "startup.lua") from Slot 5 RO initrd (GRD1) via user/lib/grd1.asm
    // into a page-aligned NX data VmObj (does NOT call SEAL_EXEC).
    // Data VMO layout (zero-ambiguity exact length header):
    //   [0x00..0x08)            = u64 byte_len (exact payload length in bytes)
    //   [0x08..0x08 + byte_len) = raw file bytes (trailing bytes zero-filled)
    align 4
    overseer_load_initrd_data_vmo:
        do
            let nm @ abi.s0, iva @ abi.s1, ilen @ abi.s2, dsz @ abi.s3, vmo_h @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(psz: u64, dst_va: u64, ent_ptr: u64, ent_len: u64), align 16
                nm := a0
                vmo_h = 0

                invoke overseer_ensure_initrd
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
                addr_stack @a4, frame.ent_ptr
                addr_stack @a5, frame.ent_len
                invoke grd1.find
                if r0 == 0 then
                    goto .done
                end
                dsz = mem64[stack + frame.ent_len]

                // Create page_align(dsz + 8) VmObj, map RW, write [0..8)=dsz + [8..8+dsz)=data, unmap (NX!)
                a2 := dsz
                a2 += 8
                movi @t0, typ.PAGE_OFFSET_MASK
                a2 += t0
                movi @t0, typ.PAGE_MASK
                a2 &= t0
                mem64[stack + frame.psz] = a2

                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_ROOT_JOB
                a3 = 0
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
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := vmo_h
                    invoke usys.u_syscall5
                    vmo_h = 0
                    goto .done
                end
                mem64[stack + frame.dst_va] = r0

                a0 := r0
                mem64[a0 + 0] = dsz
                a0 += 8
                a1 = mem64[stack + frame.ent_ptr]
                a2 := dsz
                invoke mem.copy

                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_SELF_SPACE
                a2 = mem64[stack + frame.dst_va]
                a3 = mem64[stack + frame.psz]
                invoke usys.u_syscall5
            .done:
                r0 := vmo_h
            end
            ret
        end

    // overseer_make_entropy_vmo(arg0=job_h) -> ret0=vmo_h (0 if RNG unavailable)
    // Reads 64 hardware random bytes from k_rng_dev_h into a fresh 4096B NX VmObj:
    //   [0x00..0x08) = u64 64 (valid byte length)
    //   [0x08..0x48) = 64 hardware random bytes
    // Immediately zeros k_rng_buf in overseer before returning!
    align 4
    overseer_make_entropy_vmo:
        do
            let job_h @ abi.s0, vmo_h @ abi.s1, dst_va @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                job_h = a0
                vmo_h = 0

                addr @t0, k_rng_dev_h
                a1 = mem64[t0]
                if a1 == 0 then
                    goto .done
                end

                a0 = sc.SYS_DEV_CONTROL
                a2 = devt.DEV_OP_RNG_READ
                addr @a3, k_rng_buf
                a4 = 64
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .zero_buf
                end
                if r0 <u 64 then
                    goto .zero_buf
                end

                a0 = sc.SYS_VMOBJ_CREATE
                a1 := job_h
                movi @a2, typ.PAGE_SIZE
                a3 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .zero_buf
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
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := vmo_h
                    invoke usys.u_syscall5
                    vmo_h = 0
                    goto .zero_buf
                end
                dst_va := r0

                t0 = 64
                mem64[dst_va + 0] = t0
                a0 := dst_va
                a0 += 8
                addr @a1, k_rng_buf
                a2 = 64
                invoke mem.copy

                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_SELF_SPACE
                a2 := dst_va
                movi @a3, typ.PAGE_SIZE
                invoke usys.u_syscall5

            .zero_buf:
                // Scrub k_rng_buf immediately so overseer retains zero seed bytes!
                addr @a0, k_rng_buf
                a1 = 64
                invoke mem.zero
            .done:
                r0 := vmo_h
            end
            ret
        end

    // overseer_close_h(arg0=ptr_to_u64_handle) — closes non-zero handle & clears slot to 0
    align 4
    overseer_close_h:
        do
            let p @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0
            frame save abi.lr, abi.s0, align 16
                p = a0
                a1 = mem64[p]
                if a1 ~= 0 then
                    t0 = 0
                    mem64[p] = t0
                    a0 = sc.SYS_HANDLE_CLOSE
                    invoke usys.u_syscall5
                end
            end
            ret
        end

    // overseer_kill_job(arg0=ptr_to_job_h, arg1=ptr_to_proc_h) — kills Job & closes both handles
    align 4
    overseer_kill_job:
        do
            let jp @ abi.s0, pp @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1
            frame save abi.lr, abi.s0, abi.s1, align 16
                jp = a0
                pp = a1
                if jp ~= 0 then
                    a1 = mem64[jp]
                    if a1 ~= 0 then
                        a0 = sc.SYS_JOB_KILL
                        invoke usys.u_syscall5
                        a0 := jp
                        invoke overseer_close_h
                    end
                end
                if pp ~= 0 then
                    a0 := pp
                    invoke overseer_close_h
                end
            end
            ret
        end

    // overseer_cleanup_cohort() — kills & closes prior agent/netd Jobs & any unmoved channel ends
    align 4
    overseer_cleanup_cohort:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @a0, k_agent_job_h
                addr @a1, k_agent_proc_h
                invoke overseer_kill_job
                addr @a0, k_netd_job_h
                addr @a1, k_netd_proc_h
                invoke overseer_kill_job
                addr @a0, k_net_ho_h
                invoke overseer_close_h
                addr @a0, k_net_escrow_a_h
                invoke overseer_close_h
                addr @a0, k_net_escrow_s_h
                invoke overseer_close_h
                addr @a0, k_net_blob_h
                invoke overseer_close_h
                t1 = 0
                addr @t0, k_net_blob_len
                mem64[t0] = t1
                addr @t0, k_net_blob_socks
                mem64[t0] = t1
                addr @t0, k_net_probation
                mem64[t0] = t1
                addr @a0, k_ray_job_h
                addr @a1, k_ray_proc_h
                invoke overseer_kill_job
                addr @a0, k_ray_ctl_h
                invoke overseer_close_h
                addr @a0, k_ray_sh_con
                invoke overseer_close_h
                addr @a0, k_agent_sh
                invoke overseer_close_h
                addr @a0, k_net_a_cli
                invoke overseer_close_h
                addr @a0, k_net_s_cli
                invoke overseer_close_h
                addr @a0, k_ray_gfs_cli
                invoke overseer_close_h
                addr @a0, k_shell_gfs_cli
                invoke overseer_close_h
                addr @a0, k_ent_vmo_h
                invoke overseer_close_h
            end
            ret
        end

    // overseer_kill_all_jobs() — kills & closes shell, agent, netd Jobs and session handles
    align 4
    overseer_kill_all_jobs:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1
            frame save abi.lr, align 16
                addr @a0, k_job_h
                addr @a1, k_proc_h
                invoke overseer_kill_job
                addr @a0, k_ctl_h
                invoke overseer_close_h
                invoke overseer_cleanup_cohort
            end
            ret
        end

    // overseer_streq(arg0=buf, arg1=len, arg2=pat) -> ret0=1 if exact match else 0
    align 4
    overseer_streq:
        do
            let buf @ abi.s0, n @ abi.s1, pat @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                buf := a0
                n := a1
                pat := a2
                a0 := pat
                invoke str.len
                a3 := r0
                a0 := buf
                a1 := n
                a2 := pat
                invoke str.span_eq
            end
            ret
        end

    // overseer_fmt_u64(arg0=val, arg1=dst) -> ret0=len (writes ASCII decimal digits, no NUL)
    align 4
    overseer_fmt_u64:
        do
            let val @ abi.s0, dst @ abi.s1, cnt @ abi.s2, i @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(rev: u8[24]), align 16
                val = a0
                dst = a1
                cnt = 0
                if val == 0 then
                    t0 = '0'
                    mem8[dst] = t0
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
                r0 := cnt
            .done:
            end
            ret
        end

    // overseer_handle_spawn(arg0=msg_len, arg1=hcnt)
    // Handles `spawn <name>` control verb on k_ctl_h with strict allowlist & bounded 4 MiB child Job.
    // Expects exactly 2 handles in k_h_rx[0..1]: (child_io_h -> Slot 4, child_ctl_h -> Slot 5).
    align 4
    overseer_handle_spawn:
        do
            let mlen @ abi.s0, hcnt @ abi.s1, io_h @ abi.s2, ctl_h @ abi.s3, cjob_h @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(img_h: u64, cproc_h: u64, own_img: u64, is_upd: u64, upd_gfs_h: u64, gcnt: u64), align 16
                mlen = a0
                hcnt = a1
                io_h = 0
                ctl_h = 0
                cjob_h = 0
                t1 = 0
                mem64[stack + frame.img_h] = t1
                mem64[stack + frame.cproc_h] = t1
                mem64[stack + frame.own_img] = t1
                mem64[stack + frame.is_upd] = t1
                mem64[stack + frame.upd_gfs_h] = t1
                mem64[stack + frame.gcnt] = t1

                // 1. Require exact hcnt == 2 (k_h_rx[0] = child_io_h, k_h_rx[1] = child_ctl_h)!
                if hcnt ~= 2 then
                    io_h = 0
                    while io_h <u hcnt do
                        addr @t0, k_h_rx
                        t1 = io_h
                        t1 <<= 3
                        a1 = mem64[t0 + t1]
                        if a1 ~= 0 then
                            a0 = sc.SYS_HANDLE_CLOSE
                            invoke usys.u_syscall5
                        end
                        io_h += 1
                    end
                    addr @a0, msg_k_err
                    a1 = 0
                    a2 = 0
                    invoke overseer_send_reply
                    goto .done
                end

                addr @t0, k_h_rx
                io_h = mem64[t0 + 0]
                ctl_h = mem64[t0 + 8]
                if io_h == 0 then
                    goto .fail
                end
                if ctl_h == 0 then
                    goto .fail
                end

                // 2. Match exact builtin allowlist ("clock", "lua") OR explicit disk path "/System/Commands/<name>.exe"!
                addr @a0, k_msg_buf
                a1 := mlen
                addr @a2, str_verb_spawn_clock
                invoke overseer_streq
                if r0 ~= 0 then
                    addr @t0, k_clock_img_h
                    t1 = mem64[t0]
                    mem64[stack + frame.img_h] = t1
                else
                    addr @a0, k_msg_buf
                    a1 := mlen
                    addr @a2, str_verb_spawn_kahlua
                    invoke overseer_streq
                    if r0 ~= 0 then
                        addr @t0, k_kahlua_img_h
                        t1 = mem64[t0]
                        mem64[stack + frame.img_h] = t1
                    else
                        // Explicit disk-backed EXE1 path: "start /System/Commands/<name>.exe" (28..240 bytes)
                        if mlen >=u 28 then
                            if mlen <=u 240 then
                                addr @a0, k_msg_buf
                                a1 = 23
                                addr @a2, str_verb_spawn_bin
                                invoke overseer_streq
                                if r0 ~= 0 then
                                    // Validate single component k_msg_buf[23..mlen):
                                    // - first char != '.' (prevents '.exe', '.', '..')
                                    // - every char in [A-Za-z0-9._-] (rejects '/', '..', NUL, spaces)
                                    // - ends with exact ".exe"
                                    addr @a0, k_msg_buf
                                    t0 = mem8[a0 + 23]
                                    if t0 == '.' then
                                        goto .fail
                                    end
                                    a1 = 23
                                    while a1 <u mlen do
                                        t0 = mem8[a0 + a1]
                                        t1 = 0
                                        if t0 >=u 'a' then
                                            if t0 <=u 'z' then
                                                t1 = 1
                                            end
                                        end
                                        if t0 >=u 'A' then
                                            if t0 <=u 'Z' then
                                                t1 = 1
                                            end
                                        end
                                        if t0 >=u '0' then
                                            if t0 <=u '9' then
                                                t1 = 1
                                            end
                                        end
                                        if t0 == '.' then
                                            t1 = 1
                                        elseif t0 == '_' then
                                            t1 = 1
                                        elseif t0 == '-' then
                                            t1 = 1
                                        end
                                        if t1 == 0 then
                                            goto .fail
                                        end
                                        a1 += 1
                                    end
                                    a1 = mlen
                                    a1 -= 4
                                    a0 += a1
                                    t0 = mem8[a0 + 0]
                                    if t0 ~= '.' then
                                        goto .fail
                                    end
                                    t0 = mem8[a0 + 1]
                                    if t0 ~= 'e' then
                                        goto .fail
                                    end
                                    t0 = mem8[a0 + 2]
                                    if t0 ~= 'x' then
                                        goto .fail
                                    end
                                    t0 = mem8[a0 + 3]
                                    if t0 ~= 'e' then
                                        goto .fail
                                    end

                                    // Pass relative GeodeFS path "System/Commands/<name>.exe" = &k_msg_buf[7], len = mlen - 7
                                    addr @a0, k_msg_buf
                                    a0 += 7
                                    a1 = mlen
                                    a1 -= 7
                                    invoke overseer_load_gfs_gex
                                    if r0 ~= 0 then
                                        mem64[stack + frame.img_h] = r0
                                        t1 = 1
                                        mem64[stack + frame.own_img] = t1
                                    end
                                end
                            end
                        end
                    end
                end

                t1 = mem64[stack + frame.img_h]
                if t1 == 0 then
                    goto .fail
                end

                // Check if launching /System/Commands/update.exe (receives GFS root in Slot 3 + console in Slot 4)
                addr @a0, k_msg_buf
                a1 := mlen
                addr @a2, str_verb_spawn_upd
                invoke overseer_streq
                mem64[stack + frame.is_upd] = r0

                // 3. Create bounded child Job parented to k_job_h (killing shell's Job kills all child panes!)
                addr @t0, k_job_h
                a1 = mem64[t0]
                if a1 == 0 then
                    goto .fail
                end
                a0 = sc.SYS_JOB_CREATE
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                cjob_h := r0

                // Set RAM-scaled quota on child_job_h (update.exe needs 64..256 MiB for sapphire sandbox; panes 4..128 MiB)
                t0 = mem64[stack + frame.is_upd]
                if t0 ~= 0 then
                    movi @a0, 67108864
                    a1 = 3
                    movi @a2, 268435456
                else
                    movi @a0, 4194304
                    a1 = 4
                    movi @a2, 134217728
                end
                invoke overseer_scale_quota
                addr @t0, quota_buf
                mem64[t0 + st.JobQuotaDesc.mem_limit] = r0
                t1 = 100
                mem32[t0 + st.JobQuotaDesc.cpu_weight] = t1:32
                t1 = 64
                a0 = mem64[stack + frame.is_upd]
                if a0 ~= 0 then
                    t1 = 96
                end
                mem32[t0 + st.JobQuotaDesc.max_handles] = t1:32
                t1 = 0
                mem64[t0 + st.JobQuotaDesc.cpu_mask] = t1
                mem64[t0 + st.JobQuotaDesc.flags] = t1
                a0 = sc.SYS_JOB_SET_QUOTA
                a1 := cjob_h
                addr @a2, quota_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end

                // 4. Build grants in grants_buf:
                //    update.exe: Slot 4 = io_h (H_UPD_CONSOLE) + optional Slot 3 = derived GFS root (H_UPD_GFS_ROOT), no Slot 5 pane ctl
                //    all other panes: Slot 4 = io_h (H_PANE_CONSOLE), Slot 5 = ctl_h (H_PANE_CTL); ZERO host caps!
                addr @t0, grants_buf
                mem64[t0 + st.HandleGrant.src_handle] = io_h
                t1 = 4
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                a0 = mem64[stack + frame.is_upd]
                if a0 ~= 0 then
                    // Close pane ctl_h so Slot 5 is NOT mistaken for H_UPD_SIGNER_CTL!
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := ctl_h
                    invoke usys.u_syscall5
                    ctl_h = 0
                    t1 = 1
                    mem64[stack + frame.gcnt] = t1

                    addr @t0, k_storage_chan_h
                    a0 = mem64[t0]
                    if a0 ~= 0 then
                        addr @a1, k_storage_port
                        a2 = 1
                        movi @a3, typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_MAP | typ.RIGHT_CONTROL | typ.RIGHT_ENUMERATE | typ.RIGHT_INSPECT | typ.RIGHT_FLUSH
                        invoke storage.derive_root
                        if r1 == err.OK then
                            mem64[stack + frame.upd_gfs_h] = r0
                            addr @t0, grants_buf
                            t0 += st.HandleGrant.SIZE
                            mem64[t0 + st.HandleGrant.src_handle] = r0
                            t1 = 3
                            mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                            movi @t1, typ.RIGHT_ALL
                            mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                            t1 = st.GRANT_MOVE
                            mem32[t0 + st.HandleGrant.flags] = t1:32
                            t1 = 0
                            mem32[t0 + st.HandleGrant.pad] = t1:32
                            t1 = 2
                            mem64[stack + frame.gcnt] = t1
                        end
                    end
                else
                    t0 += st.HandleGrant.SIZE
                    mem64[t0 + st.HandleGrant.src_handle] = ctl_h
                    t1 = 5
                    mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                    movi @t1, typ.RIGHT_ALL
                    mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                    t1 = st.GRANT_MOVE
                    mem32[t0 + st.HandleGrant.flags] = t1:32
                    t1 = 0
                    mem32[t0 + st.HandleGrant.pad] = t1:32
                    t1 = 2
                    mem64[stack + frame.gcnt] = t1
                end

                // 5. Spawn child suspended via SYS_PROC_SPAWN (stack_bytes = 65536, entry_arg = 0)
                addr @t0, desc_buf
                addr @t1, grants_buf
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
                addr @t1, str_clock_gex
                mem64[t0 + st.ProcSpawnDesc.name_ptr] = t1
                t1 = 9
                mem32[t0 + st.ProcSpawnDesc.name_len] = t1:32
                t1 = 0
                mem32[t0 + st.ProcSpawnDesc.pad] = t1:32

                a0 = sc.SYS_PROC_SPAWN
                a1 := cjob_h
                a2 = mem64[stack + frame.img_h]
                addr @a3, desc_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                mem64[stack + frame.cproc_h] = r0
                // Moved handles consumed on SYS_PROC_SPAWN success!
                io_h = 0
                ctl_h = 0
                t1 = 0
                mem64[stack + frame.upd_gfs_h] = t1

                // 6. Start child via SYS_PROC_START(child_proc_h)
                a0 = sc.SYS_PROC_START
                a1 = mem64[stack + frame.cproc_h]
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end

                // 7. Close ephemeral disk-backed exec VMO (if own_img != 0) & child_job_h!
                t0 = mem64[stack + frame.own_img]
                if t0 ~= 0 then
                    a1 = mem64[stack + frame.img_h]
                    if a1 ~= 0 then
                        a0 = sc.SYS_HANDLE_CLOSE
                        invoke usys.u_syscall5
                        t1 = 0
                        mem64[stack + frame.img_h] = t1
                    end
                end
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := cjob_h
                invoke usys.u_syscall5
                cjob_h = 0

                // 8. Reply "ok\n" with 1 moved handle (child_proc_h, GRANT_MOVE, RIGHT_WAIT|RIGHT_KILL|RIGHT_INSPECT)
                addr @a0, msg_k_ok
                a1 = mem64[stack + frame.cproc_h]
                movi @a2, typ.RIGHT_WAIT | typ.RIGHT_KILL | typ.RIGHT_INSPECT
                invoke overseer_send_reply
                if r0 ~= err.OK then
                    a0 = sc.SYS_PROC_KILL
                    a1 = mem64[stack + frame.cproc_h]
                    invoke usys.u_syscall5
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 = mem64[stack + frame.cproc_h]
                    invoke usys.u_syscall5
                end
                goto .done

            .fail:
                t0 = mem64[stack + frame.own_img]
                if t0 ~= 0 then
                    a1 = mem64[stack + frame.img_h]
                    if a1 ~= 0 then
                        a0 = sc.SYS_HANDLE_CLOSE
                        invoke usys.u_syscall5
                    end
                end
                if io_h ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := io_h
                    invoke usys.u_syscall5
                end
                if ctl_h ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := ctl_h
                    invoke usys.u_syscall5
                end
                a1 = mem64[stack + frame.upd_gfs_h]
                if a1 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    invoke usys.u_syscall5
                end
                if cjob_h ~= 0 then
                    a0 = sc.SYS_JOB_KILL
                    a1 := cjob_h
                    invoke usys.u_syscall5
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := cjob_h
                    invoke usys.u_syscall5
                end
                a1 = mem64[stack + frame.cproc_h]
                if a1 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    invoke usys.u_syscall5
                end
                addr @a0, msg_k_err
                a1 = 0
                a2 = 0
                invoke overseer_send_reply

            .done:
            end
            ret
        end

    // ========================================================================
    // Escrowed Supervision & Live Handover Helpers (Wave 5C)
    // ========================================================================

    // overseer_bind_proc(arg0=proc_h, arg1=key) — binds proc_h SIG_PROC_TERMINATED onto k_sup_pt_h
    align 4
    overseer_bind_proc:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0
            frame save abi.lr, align 16
                if a0 ~= 0 then
                    addr @t0, k_sup_pt_h
                    t0 = mem64[t0]
                    if t0 ~= 0 then
                        a4 := a1
                        a2 := a0
                        a1 := t0
                        a0 = sc.SYS_PORT_BIND
                        a3 = ipc.SIG_PROC_TERMINATED
                        a5 = 0
                        invoke usys.u_syscall5
                    end
                end
            end
            ret
        end

    // overseer_unbind_proc(arg0=proc_h, arg1=key) — unbinds proc_h from k_sup_pt_h before retiring
    align 4
    overseer_unbind_proc:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0
            frame save abi.lr, align 16
                if a0 ~= 0 then
                    addr @t0, k_sup_pt_h
                    t0 = mem64[t0]
                    if t0 ~= 0 then
                        a4 := a1
                        a2 := a0
                        a1 := t0
                        a0 = sc.SYS_PORT_BIND
                        a3 = 0
                        a5 = ipc.PORT_BIND_UNBIND
                        invoke usys.u_syscall5
                    end
                end
            end
            ret
        end

    // overseer_close_h_array(arg0=arr_ptr, arg1=start_idx, arg2=end_idx)
    align 4
    overseer_close_h_array:
        do
            let arr @ abi.s0, idx @ abi.s1, end_i @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                arr := a0
                idx := a1
                end_i := a2
                while idx <u end_i do
                    t0 := idx
                    t0 <<= 3
                    a1 = mem64[arr + t0]
                    if a1 ~= 0 then
                        t1 = 0
                        mem64[arr + t0] = t1
                        a0 = sc.SYS_HANDLE_CLOSE
                        invoke usys.u_syscall5
                    end
                    idx += 1
                end
            end
            ret
        end

    // overseer_append_cstr_u64(arg0=dst_buf, arg1=off, arg2=cstr, arg3=val) -> ret0=new_off
    align 4
    overseer_append_cstr_u64:
        do
            let dst @ abi.s0, off @ abi.s1, pat @ abi.s2, val @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                dst := a0
                off := a1
                pat := a2
                val := a3
                a0 := pat
                invoke str.len
                a2 := r0
                a0 := dst
                a0 += off
                a1 := pat
                off += a2
                invoke mem.copy
                a0 := val
                a1 := dst
                a1 += off
                invoke overseer_fmt_u64
                off += r0
                r0 := off
            end
            ret
        end

    // overseer_clone_ro_vmo(arg0=src_vmo, arg1=byte_len) -> ret0=cloned_ro_vmo_h (0 on error)
    // Copies sealed RO HandoverBlob into a fresh H_ROOT_JOB-owned sealed RO VmObj (with RIGHT_DUP)
    // strictly outside both v(N) and v(N+1) Job lifetimes! Caller closes src_vmo.
    align 4
    overseer_clone_ro_vmo:
        do
            let src_h @ abi.s0, blen @ abi.s1, mlen @ abi.s2, src_va @ abi.s3, dst_h @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(dst_va: u64), align 16
                src_h := a0
                blen := a1
                src_va = 0
                dst_h = 0
                t0 = 0
                mem64[stack + frame.dst_va] = t0

                if src_h == 0 then
                    goto .fail
                end
                if blen == 0 then
                    movi @blen, typ.PAGE_SIZE
                end
                movi @t0, 16777216
                if blen >u t0 then
                    goto .fail
                end
                mlen := blen
                movi @t0, typ.PAGE_OFFSET_MASK
                mlen += t0
                movi @t0, typ.PAGE_MASK
                mlen &= t0

                movi @a0, H_SELF_SPACE
                a1 = 0
                a2 := src_h
                a3 = 0
                a4 := mlen
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .fail
                end
                src_va := r0

                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_ROOT_JOB
                a2 := mlen
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                dst_h := r0

                movi @a0, H_SELF_SPACE
                a1 = 0
                a2 := dst_h
                a3 = 0
                a4 := mlen
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .fail
                end
                mem64[stack + frame.dst_va] = r0

                a0 := r0
                a1 := src_va
                a2 := blen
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
                a2 := src_va
                a3 := mlen
                invoke usys.u_syscall5
                src_va = 0

                a0 = sc.SYS_VMOBJ_SEAL_EXEC
                a1 := dst_h
                a2 = mm.VMO_SEAL_FLAG_READ_ONLY
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                r0 := dst_h
                goto .done

            .fail:
                a2 = mem64[stack + frame.dst_va]
                if a2 ~= 0 then
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, H_SELF_SPACE
                    a3 := mlen
                    invoke usys.u_syscall5
                end
                if src_va ~= 0 then
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, H_SELF_SPACE
                    a2 := src_va
                    a3 := mlen
                    invoke usys.u_syscall5
                end
                if dst_h ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := dst_h
                    invoke usys.u_syscall5
                end
                r0 = 0
            .done:
            end
            ret
        end

    // overseer_ho_send(arg0=chan_h, arg1=op, arg2=flags, arg3=epoch, arg4=aux, arg5=grants_len) -> ret0=err
    // Sends a 32B HandoverControlMsg ("RHO1" v1.0) + optional grants in k_ho_grants[0..grants_len-1]
    align 4
    overseer_ho_send:
        do
            let chan_h @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                chan_h := a0
                addr @t0, k_ho_msg_tx
                movi @t1:32, handover.HANDOVER_MAGIC
                mem32[t0 + handover.HandoverControlMsg.magic] = t1:32
                t1 = handover.HANDOVER_VER_MAJOR
                mem16[t0 + handover.HandoverControlMsg.ver_major] = t1
                t1 = handover.HANDOVER_VER_MINOR
                mem16[t0 + handover.HandoverControlMsg.ver_minor] = t1
                mem32[t0 + handover.HandoverControlMsg.op] = a1:32
                mem32[t0 + handover.HandoverControlMsg.flags] = a2:32
                mem64[t0 + handover.HandoverControlMsg.epoch] = a3
                mem64[t0 + handover.HandoverControlMsg.aux] = a4

                addr @t0, k_ho_desc
                addr @t1, k_ho_msg_tx
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                t1 = handover.HandoverControlMsg.SIZE
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                if a5 ~= 0 then
                    addr @t1, k_ho_grants
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = a5:32
                else
                    t1 = 0
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                end
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_SEND
                a1 := chan_h
                addr @a2, k_ho_desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                r0 := r1
            end
            ret
        end

    // overseer_ho_recv_wait(arg0=chan_h, arg1=timeout_ms, arg2=out_h_buf, arg3=max_h) -> (ret0=packed(hcnt<<32|nbytes), ret1=err)
    // Receives a 32B HandoverControlMsg into k_ho_msg_rx with bounded monotonic timeout (0% idle CPU via temporary Port!)
    align 4
    overseer_ho_recv_wait:
        do
            let chan_h @ abi.s0, dline @ abi.s1, hbuf @ abi.s2, hmax @ abi.s3, tmp_pt @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(werr: u64), align 16
                chan_h := a0
                dline := a1
                hbuf := a2
                hmax := a3
                tmp_pt = 0

                // Compute absolute deadline = now_ns + timeout_ms * 1_000_000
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
                addr @t0, k_ho_desc
                addr @t1, k_ho_msg_rx
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                t1 = handover.HandoverControlMsg.SIZE
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = hbuf
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = hmax:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_RECV
                a1 := chan_h
                addr @a2, k_ho_desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    goto .done
                end
                t0 = err.ERR_AGAIN
                if r1 ~= t0 then
                    r0 = 0
                    goto .done
                end

                // Create fresh ephemeral 4-slot Port, bind chan_h, wait with deadline, close Port
                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 4
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                tmp_pt := r0

                a0 = sc.SYS_PORT_BIND
                a1 := tmp_pt
                a2 := chan_h
                a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                a4 = 1
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.werr] = r1
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := tmp_pt
                    invoke usys.u_syscall5
                    r0 = 0
                    r1 = mem64[stack + frame.werr]
                    goto .done
                end

                a0 = sc.SYS_PORT_WAIT
                a1 := tmp_pt
                addr @a2, k_ho_ev_buf
                a3 = 1
                a4 := dline
                a5 = 0
                invoke usys.u_syscall5
                mem64[stack + frame.werr] = r1

                a0 = sc.SYS_HANDLE_CLOSE
                a1 := tmp_pt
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

    // overseer_spawn_storage_escrowed(arg0=img_h, arg1=earg, arg2=out_job_p, arg3=out_proc_p, arg4=out_ho_p) -> ret0=err
    // Spawns storage.exe in its own bounded Job with GRANT_DUP of k_blk_dev_h (Slot 3) and all escrowed
    // client server endpoints (Slot 4..6) + fresh dedicated handover control ChannelEnd (Slot 31)!
    align 4
    overseer_spawn_storage_escrowed:
        do
            let img_h @ abi.s0, earg @ abi.s1, job_h @ abi.s2, ho_ov @ abi.s3, ho_svc @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(out_j: u64, out_p: u64, out_ho: u64, res_e: u64, gcnt: u64, pair: u64[2]), align 16
                img_h := a0
                earg := a1
                mem64[stack + frame.out_j] = a2
                mem64[stack + frame.out_p] = a3
                mem64[stack + frame.out_ho] = a4
                job_h = 0
                ho_ov = 0
                ho_svc = 0
                t0 = err.ERR_INVAL
                mem64[stack + frame.res_e] = t0

                if img_h == 0 then
                    goto .fail
                end
                addr @t0, k_blk_dev_h
                t0 = mem64[t0]
                if t0 == 0 then
                    goto .fail
                end
                addr @t0, k_stor_escrow_h
                t0 = mem64[t0]
                if t0 == 0 then
                    goto .fail
                end

                // Dedicated handover control channel pair: (ho_ov <-> storage.exe Slot 31)
                a0 = sc.SYS_CHAN_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 16
                a3 = 0
                addr_stack @a4, frame.pair
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.res_e] = r1
                    goto .fail
                end
                addr_stack @t0, frame.pair
                ho_ov = mem64[t0 + 0]
                ho_svc = mem64[t0 + 8]

                a0 = sc.SYS_JOB_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.res_e] = r1
                    goto .fail
                end
                job_h := r0

                movi @a0, 33554432                      // 32..256 MiB RAM-scaled cap for storage.exe
                a1 = 3
                movi @a2, 268435456
                invoke overseer_scale_quota
                addr @t0, quota_buf
                mem64[t0 + st.JobQuotaDesc.mem_limit] = r0
                t1 = 100
                mem32[t0 + st.JobQuotaDesc.cpu_weight] = t1:32
                t1 = 128
                mem32[t0 + st.JobQuotaDesc.max_handles] = t1:32
                t1 = 0
                mem64[t0 + st.JobQuotaDesc.cpu_mask] = t1
                mem64[t0 + st.JobQuotaDesc.flags] = t1
                a0 = sc.SYS_JOB_SET_QUOTA
                a1 := job_h
                addr @a2, quota_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.res_e] = r1
                    goto .fail
                end

                // Build grants: Slot 3=blk (DUP), Slot 4=k_stor_escrow_h (DUP), optional Slot 5/6 (DUP), Slot 31=ho_svc (MOVE)
                addr @t0, grants_buf
                addr @a0, k_blk_dev_h
                t1 = mem64[a0]
                mem64[t0 + st.HandleGrant.src_handle] = t1
                t1 = 3
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.flags] = t1:32
                mem32[t0 + st.HandleGrant.pad] = t1:32

                t0 += st.HandleGrant.SIZE
                addr @a0, k_stor_escrow_h
                t1 = mem64[a0]
                mem64[t0 + st.HandleGrant.src_handle] = t1
                t1 = 4
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = 0                                  // GRANT_DUP: escrow ref_count >= 1!
                mem32[t0 + st.HandleGrant.flags] = t1:32
                mem32[t0 + st.HandleGrant.pad] = t1:32

                t1 = 2
                mem64[stack + frame.gcnt] = t1

                addr @a0, k_stor_shell_escrow_h
                a1 = mem64[a0]
                if a1 ~= 0 then
                    t0 += st.HandleGrant.SIZE
                    mem64[t0 + st.HandleGrant.src_handle] = a1
                    t1 = 5
                    mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                    movi @t1, typ.RIGHT_ALL
                    mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                    t1 = 0                              // GRANT_DUP: shell GFS escrow!
                    mem32[t0 + st.HandleGrant.flags] = t1:32
                    mem32[t0 + st.HandleGrant.pad] = t1:32
                    t1 = mem64[stack + frame.gcnt]
                    t1 += 1
                    mem64[stack + frame.gcnt] = t1
                end

                addr @a0, k_stor_ray_escrow_h
                a1 = mem64[a0]
                if a1 ~= 0 then
                    t0 += st.HandleGrant.SIZE
                    mem64[t0 + st.HandleGrant.src_handle] = a1
                    t1 = 6
                    mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                    movi @t1, typ.RIGHT_ALL
                    mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                    t1 = 0                              // GRANT_DUP: emerald GFS escrow!
                    mem32[t0 + st.HandleGrant.flags] = t1:32
                    mem32[t0 + st.HandleGrant.pad] = t1:32
                    t1 = mem64[stack + frame.gcnt]
                    t1 += 1
                    mem64[stack + frame.gcnt] = t1
                end

                t0 += st.HandleGrant.SIZE
                mem64[t0 + st.HandleGrant.src_handle] = ho_svc
                t1 = 31                                 // H_STORAGE_HANDOVER
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32
                t1 = mem64[stack + frame.gcnt]
                t1 += 1
                mem64[stack + frame.gcnt] = t1

                addr @t0, desc_buf
                addr @t1, grants_buf
                mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
                t1 = mem64[stack + frame.gcnt]
                mem32[t0 + st.ProcSpawnDesc.grants_len] = t1:32
                t1 = 0
                mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
                mem64[t0 + st.ProcSpawnDesc.entry_arg] = earg
                movi @t1, 65536
                mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1
                t1 = 0
                mem64[t0 + st.ProcSpawnDesc.bootstrap_vmo] = t1
                mem64[t0 + st.ProcSpawnDesc.exception_port] = t1
                addr @t1, str_storage_gex
                mem64[t0 + st.ProcSpawnDesc.name_ptr] = t1
                t1 = 11
                mem32[t0 + st.ProcSpawnDesc.name_len] = t1:32
                t1 = 0
                mem32[t0 + st.ProcSpawnDesc.pad] = t1:32

                a0 = sc.SYS_PROC_SPAWN
                a1 := job_h
                a2 := img_h
                addr @a3, desc_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.res_e] = r1
                    goto .fail
                end
                ho_svc = 0                              // GRANT_MOVE consumed

                t0 = mem64[stack + frame.out_j]
                mem64[t0] = job_h
                t0 = mem64[stack + frame.out_p]
                mem64[t0] = r0
                t0 = mem64[stack + frame.out_ho]
                mem64[t0] = ho_ov
                r0 = err.OK
                goto .done

            .fail:
                if ho_ov ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := ho_ov
                    invoke usys.u_syscall5
                end
                if ho_svc ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := ho_svc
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
                r0 = mem64[stack + frame.res_e]
            .done:
            end
            ret
        end

    // overseer_spawn_network_escrowed(arg0=img_h, arg1=earg, arg2=out_job_p, arg3=out_proc_p, arg4=out_ho_p) -> ret0=err
    // Spawns network.exe in its own bounded Job with GRANT_DUP of k_net_dev_h (Slot 3) and escrowed
    // k_net_escrow_a_h (Slot 4) + k_net_escrow_s_h (Slot 5) + dedicated handover control channel (Slot 6)!
    align 4
    overseer_spawn_network_escrowed:
        do
            let img_h @ abi.s0, earg @ abi.s1, job_h @ abi.s2, ho_ov @ abi.s3, ho_svc @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(out_j: u64, out_p: u64, out_ho: u64, res_e: u64, pair: u64[2]), align 16
                img_h := a0
                earg := a1
                mem64[stack + frame.out_j] = a2
                mem64[stack + frame.out_p] = a3
                mem64[stack + frame.out_ho] = a4
                job_h = 0
                ho_ov = 0
                ho_svc = 0
                t0 = err.ERR_INVAL
                mem64[stack + frame.res_e] = t0

                if img_h == 0 then
                    goto .fail
                end
                addr @t0, k_net_dev_h
                t0 = mem64[t0]
                if t0 == 0 then
                    goto .fail
                end
                addr @t0, k_net_escrow_a_h
                t0 = mem64[t0]
                if t0 == 0 then
                    goto .fail
                end
                addr @t0, k_net_escrow_s_h
                t0 = mem64[t0]
                if t0 == 0 then
                    goto .fail
                end

                // Dedicated handover control channel pair: (ho_ov <-> network.exe Slot 6)
                a0 = sc.SYS_CHAN_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 16
                a3 = 0
                addr_stack @a4, frame.pair
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.res_e] = r1
                    goto .fail
                end
                addr_stack @t0, frame.pair
                ho_ov = mem64[t0 + 0]
                ho_svc = mem64[t0 + 8]

                a0 = sc.SYS_JOB_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.res_e] = r1
                    goto .fail
                end
                job_h := r0

                movi @a0, 16777216                      // 16..256 MiB RAM-scaled cap for network.exe
                a1 = 4
                movi @a2, 268435456
                invoke overseer_scale_quota
                addr @t0, quota_buf
                mem64[t0 + st.JobQuotaDesc.mem_limit] = r0
                t1 = 100
                mem32[t0 + st.JobQuotaDesc.cpu_weight] = t1:32
                t1 = 64
                mem32[t0 + st.JobQuotaDesc.max_handles] = t1:32
                t1 = 0
                mem64[t0 + st.JobQuotaDesc.cpu_mask] = t1
                mem64[t0 + st.JobQuotaDesc.flags] = t1
                a0 = sc.SYS_JOB_SET_QUOTA
                a1 := job_h
                addr @a2, quota_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.res_e] = r1
                    goto .fail
                end

                // HandleGrant[4]:
                //   Slot 3 = k_net_dev_h      (GRANT_DUP)
                //   Slot 4 = k_net_escrow_a_h (GRANT_DUP — escrowed!)
                //   Slot 5 = k_net_escrow_s_h (GRANT_DUP — escrowed!)
                //   Slot 6 = ho_svc           (GRANT_MOVE — H_NETD_HANDOVER)
                addr @t0, grants_buf
                addr @a0, k_net_dev_h
                t1 = mem64[a0]
                mem64[t0 + st.HandleGrant.src_handle] = t1
                t1 = 3
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.flags] = t1:32
                mem32[t0 + st.HandleGrant.pad] = t1:32

                t0 += st.HandleGrant.SIZE
                addr @a0, k_net_escrow_a_h
                t1 = mem64[a0]
                mem64[t0 + st.HandleGrant.src_handle] = t1
                t1 = 4
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.flags] = t1:32
                mem32[t0 + st.HandleGrant.pad] = t1:32

                t0 += st.HandleGrant.SIZE
                addr @a0, k_net_escrow_s_h
                t1 = mem64[a0]
                mem64[t0 + st.HandleGrant.src_handle] = t1
                t1 = 5
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.flags] = t1:32
                mem32[t0 + st.HandleGrant.pad] = t1:32

                t0 += st.HandleGrant.SIZE
                mem64[t0 + st.HandleGrant.src_handle] = ho_svc
                t1 = 6
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                addr @t0, desc_buf
                addr @t1, grants_buf
                mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
                t1 = 4
                mem32[t0 + st.ProcSpawnDesc.grants_len] = t1:32
                t1 = 0
                mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
                mem64[t0 + st.ProcSpawnDesc.entry_arg] = earg
                movi @t1, 32768
                mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1
                t1 = 0
                mem64[t0 + st.ProcSpawnDesc.bootstrap_vmo] = t1
                mem64[t0 + st.ProcSpawnDesc.exception_port] = t1
                addr @t1, str_clock_gex
                mem64[t0 + st.ProcSpawnDesc.name_ptr] = t1
                t1 = 9
                mem32[t0 + st.ProcSpawnDesc.name_len] = t1:32
                t1 = 0
                mem32[t0 + st.ProcSpawnDesc.pad] = t1:32

                a0 = sc.SYS_PROC_SPAWN
                a1 := job_h
                a2 := img_h
                addr @a3, desc_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.res_e] = r1
                    goto .fail
                end
                ho_svc = 0

                t0 = mem64[stack + frame.out_j]
                mem64[t0] = job_h
                t0 = mem64[stack + frame.out_p]
                mem64[t0] = r0
                t0 = mem64[stack + frame.out_ho]
                mem64[t0] = ho_ov
                r0 = err.OK
                goto .done

            .fail:
                if ho_ov ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := ho_ov
                    invoke usys.u_syscall5
                end
                if ho_svc ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := ho_svc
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
                r0 = mem64[stack + frame.res_e]
            .done:
            end
            ret
        end

    // overseer_upgrade_network(arg0=path_ptr, arg1=path_len) -> ret0=err.OK or negative err
    // Executes 2-phase escrowed baton-pass live handover for network.exe (Guardrail 1 + pre-commit rollback!)
    align 4
    overseer_upgrade_network:
        do
            let new_img @ abi.s0, own_img @ abi.s1, next_ep @ abi.s2, blob_h @ abi.s3, sock_got @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(new_job: u64, new_proc: u64, new_ho: u64, blob_len: u64, sock_tot: u64, sent_s: u64, quiesced: u64, idx: u64, bcnt: u64, dup_blob: u64), align 16
                new_img = 0
                own_img = 0
                blob_h = 0
                sock_got = 0
                t0 = 0
                mem64[stack + frame.new_job] = t0
                mem64[stack + frame.new_proc] = t0
                mem64[stack + frame.new_ho] = t0
                mem64[stack + frame.blob_len] = t0
                mem64[stack + frame.sock_tot] = t0
                mem64[stack + frame.sent_s] = t0
                mem64[stack + frame.quiesced] = t0
                mem64[stack + frame.dup_blob] = t0

                // Verify active network.exe + handover channel exist
                addr @t0, k_netd_proc_h
                t0 = mem64[t0]
                if t0 == 0 then
                    r0 = err.ERR_NOT_FOUND
                    goto .done
                end
                addr @t0, k_net_ho_h
                t0 = mem64[t0]
                if t0 == 0 then
                    r0 = err.ERR_NOT_FOUND
                    goto .done
                end

                // 1. Stage new sealed exec image (explicit GFS path, else /System/Services/network.exe, else self-swap k_netd_img_h)
                if a1 ~= 0 then
                    invoke overseer_load_gfs_gex
                    if r0 == 0 then
                        r0 = err.ERR_NOT_FOUND
                        goto .done
                    end
                    new_img := r0
                    own_img = 1
                else
                    addr @a0, str_gfs_svc_net
                    a1 = 27
                    invoke overseer_load_gfs_gex
                    if r0 ~= 0 then
                        new_img := r0
                        own_img = 1
                    else
                        addr @t0, k_netd_img_h
                        new_img = mem64[t0]
                        own_img = 0
                    end
                end
                if new_img == 0 then
                    r0 = err.ERR_NOT_FOUND
                    goto .done
                end

                addr @t0, k_net_epoch
                next_ep = mem64[t0]
                next_ep += 1

                // 2. Spawn standby v(N+1) with entry_arg=100 BEFORE quiescing v(N)!
                a0 := new_img
                a1 = 100
                addr_stack @a2, frame.new_job
                addr_stack @a3, frame.new_proc
                addr_stack @a4, frame.new_ho
                invoke overseer_spawn_network_escrowed
                if r0 ~= err.OK then
                    goto .abort_clean
                end

                // 3. Quiesce & checkpoint active v(N): send HO_OP_PREPARE
                addr @t0, k_net_ho_h
                a0 = mem64[t0]
                a1 = handover.HO_OP_PREPARE
                a2 = 0
                a3 := next_ep
                a4 = 0
                a5 = 0
                invoke overseer_ho_send
                if r0 ~= err.OK then
                    goto .abort_clean
                end

                addr @t0, k_net_ho_h
                a0 = mem64[t0]
                movi @a1, 3000
                addr @a2, k_ho_rx_h
                a3 = 8
                invoke overseer_ho_recv_wait
                if r1 ~= err.OK then
                    goto .abort_clean
                end
                t0 := r0
                movi @t1, 0xffffffff
                t0 &= t1
                t1 := r0
                t1 >>= 32
                if t0 <u handover.HandoverControlMsg.SIZE then
                    addr @a0, k_ho_rx_h
                    a1 = 0
                    a2 := t1
                    invoke overseer_close_h_array
                    goto .abort_clean
                end
                addr @a0, k_ho_msg_rx
                a1:32 = mem32[a0 + handover.HandoverControlMsg.magic]
                movi @a2:32, handover.HANDOVER_MAGIC
                if a1:32 ~= a2:32 then
                    addr @a0, k_ho_rx_h
                    a1 = 0
                    a2 := t1
                    invoke overseer_close_h_array
                    goto .abort_clean
                end
                a1:32 = mem32[a0 + handover.HandoverControlMsg.op]
                if a1:32 ~= handover.HO_OP_CHECKPOINT_OK then
                    addr @a0, k_ho_rx_h
                    a1 = 0
                    a2 := t1
                    invoke overseer_close_h_array
                    goto .abort_clean
                end
                if t1 == 0 then
                    goto .abort_clean
                end

                // v(N) is now quiesced waiting for HO_OP_RESUME_LOCAL or HO_OP_RETIRE!
                a1 = 1
                mem64[stack + frame.quiesced] = a1

                a1:32 = mem32[a0 + handover.HandoverControlMsg.flags]
                mem64[stack + frame.sock_tot] = a1
                a1 = mem64[a0 + handover.HandoverControlMsg.aux]
                mem64[stack + frame.blob_len] = a1

                // Stash primary socket handles k_ho_rx_h[1..hcnt-1] into k_ho_sock_h[]
                a2 = 1
                while a2 <u t1 do
                    addr @a3, k_ho_rx_h
                    a4 := a2
                    a4 <<= 3
                    a5 = mem64[a3 + a4]
                    a0 = 0
                    mem64[a3 + a4] = a0
                    if sock_got <u 64 then
                        addr @a3, k_ho_sock_h
                        a4 := sock_got
                        a4 <<= 3
                        mem64[a3 + a4] = a5
                        sock_got += 1
                    elseif a5 ~= 0 then
                        mem64[stack + frame.idx] = a2
                        mem64[stack + frame.bcnt] = t1
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 := a5
                        invoke usys.u_syscall5
                        a2 = mem64[stack + frame.idx]
                        t1 = mem64[stack + frame.bcnt]
                    end
                    a2 += 1
                end

                // Clone received sealed RO HandoverBlob into H_ROOT_JOB (gives RIGHT_DUP & independent lifetime!)
                addr @a3, k_ho_rx_h
                a0 = mem64[a3 + 0]
                a1 = 0
                mem64[a3 + 0] = a1
                mem64[stack + frame.idx] = a0           // save raw blob handle to close after clone
                a1 = mem64[stack + frame.blob_len]
                invoke overseer_clone_ro_vmo
                blob_h := r0
                a0 = sc.SYS_HANDLE_CLOSE
                a1 = mem64[stack + frame.idx]
                invoke usys.u_syscall5
                if blob_h == 0 then
                    goto .abort_resume
                end

                // Drain any companion HO_OP_CHECKPOINT_OK socket handle batches if sock_tot > sock_got
            .rx_sock_batches:
                t0 = mem64[stack + frame.sock_tot]
                if sock_got <u t0 then
                    addr @t0, k_net_ho_h
                    a0 = mem64[t0]
                    movi @a1, 2000
                    addr @a2, k_ho_rx_h
                    a3 = 8
                    invoke overseer_ho_recv_wait
                    if r1 ~= err.OK then
                        goto .abort_resume
                    end
                    t1 := r0
                    t1 >>= 32
                    if t1 == 0 then
                        goto .abort_resume
                    end
                    a2 = 0
                    while a2 <u t1 do
                        addr @a3, k_ho_rx_h
                        a4 := a2
                        a4 <<= 3
                        a5 = mem64[a3 + a4]
                        a0 = 0
                        mem64[a3 + a4] = a0
                        if sock_got <u 64 then
                            addr @a3, k_ho_sock_h
                            a4 := sock_got
                            a4 <<= 3
                            mem64[a3 + a4] = a5
                            sock_got += 1
                        elseif a5 ~= 0 then
                            mem64[stack + frame.idx] = a2
                            mem64[stack + frame.bcnt] = t1
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 := a5
                            invoke usys.u_syscall5
                            a2 = mem64[stack + frame.idx]
                            t1 = mem64[stack + frame.bcnt]
                        end
                        a2 += 1
                    end
                    goto .rx_sock_batches
                end

                // 4. Cutover: revoke NIC lease (best-effort), duplicate blob_h, send HO_OP_ACTIVATE to v(N+1)!
                a0 = sc.SYS_DEV_LEASE_REVOKE
                addr @t0, k_net_dev_h
                a1 = mem64[t0]
                a2 = 0
                invoke usys.u_syscall5

                a0 = sc.SYS_HANDLE_DUP
                a1 := blob_h
                movi @a2, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT | typ.RIGHT_TRANSFER
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .abort_resume
                end
                mem64[stack + frame.dup_blob] = r0

                // Fill primary HO_OP_ACTIVATE grants: [0]=dup_blob, [1..min(7, sock_got)]=sockets
                addr @t0, k_ho_grants
                mem64[t0 + st.HandleGrant.src_handle] = r0
                t1 = 0
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT | typ.RIGHT_TRANSFER
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                a3 := sock_got
                if a3 >u 7 then
                    a3 = 7
                end
                mem64[stack + frame.bcnt] = a3
                a2 = 0
                while a2 <u a3 do
                    t0 += st.HandleGrant.SIZE
                    addr @a4, k_ho_sock_h
                    a5 := a2
                    a5 <<= 3
                    t1 = mem64[a4 + a5]
                    mem64[t0 + st.HandleGrant.src_handle] = t1
                    t1 = 0
                    mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                    movi @t1, typ.RIGHT_ALL
                    mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                    t1 = st.GRANT_MOVE
                    mem32[t0 + st.HandleGrant.flags] = t1:32
                    t1 = 0
                    mem32[t0 + st.HandleGrant.pad] = t1:32
                    a2 += 1
                end

                a0 = mem64[stack + frame.new_ho]
                a1 = handover.HO_OP_ACTIVATE
                a2 := sock_got
                a3 := next_ep
                a4 = mem64[stack + frame.blob_len]
                a5 = mem64[stack + frame.bcnt]
                a5 += 1
                invoke overseer_ho_send
                if r0 ~= err.OK then
                    goto .abort_resume
                end
                // Primary GRANT_MOVE succeeded: dup_blob & first bcnt sockets consumed!
                t0 = 0
                mem64[stack + frame.dup_blob] = t0
                t0 = mem64[stack + frame.bcnt]
                mem64[stack + frame.sent_s] = t0

                // Send companion HO_OP_ACTIVATE socket handle batches if sock_got > sent_s
            .tx_sock_batches:
                t0 = mem64[stack + frame.sent_s]
                if t0 <u sock_got then
                    a3 := sock_got
                    a3 -= t0
                    if a3 >u 8 then
                        a3 = 8
                    end
                    mem64[stack + frame.bcnt] = a3
                    addr @a1, k_ho_grants
                    a2 = 0
                    while a2 <u a3 do
                        addr @a4, k_ho_sock_h
                        a5 := t0
                        a5 += a2
                        a5 <<= 3
                        t1 = mem64[a4 + a5]
                        mem64[a1 + st.HandleGrant.src_handle] = t1
                        t1 = 0
                        mem32[a1 + st.HandleGrant.dst_slot] = t1:32
                        movi @t1, typ.RIGHT_ALL
                        mem32[a1 + st.HandleGrant.rights_mask] = t1:32
                        t1 = st.GRANT_MOVE
                        mem32[a1 + st.HandleGrant.flags] = t1:32
                        t1 = 0
                        mem32[a1 + st.HandleGrant.pad] = t1:32
                        a1 += st.HandleGrant.SIZE
                        a2 += 1
                    end
                    a0 = mem64[stack + frame.new_ho]
                    a1 = handover.HO_OP_ACTIVATE
                    a2 := sock_got
                    a3 := next_ep
                    a4 = mem64[stack + frame.sent_s]
                    a5 = mem64[stack + frame.bcnt]
                    invoke overseer_ho_send
                    if r0 ~= err.OK then
                        goto .abort_resume
                    end
                    t0 = mem64[stack + frame.sent_s]
                    t1 = mem64[stack + frame.bcnt]
                    t0 += t1
                    mem64[stack + frame.sent_s] = t0
                    goto .tx_sock_batches
                end

                // Wait for HO_OP_READY from v(N+1) (bounded 3000 ms!)
                a0 = mem64[stack + frame.new_ho]
                movi @a1, 3000
                addr @a2, k_ho_rx_h
                a3 = 8
                invoke overseer_ho_recv_wait
                if r1 ~= err.OK then
                    goto .abort_resume
                end
                t1 := r0
                t1 >>= 32
                if t1 ~= 0 then
                    addr @a0, k_ho_rx_h
                    a1 = 0
                    a2 := t1
                    invoke overseer_close_h_array
                end
                addr @a0, k_ho_msg_rx
                a1:32 = mem32[a0 + handover.HandoverControlMsg.op]
                if a1:32 ~= handover.HO_OP_READY then
                    goto .abort_resume
                end

                // 5. Liveness probe: HO_OP_PING -> HO_OP_PONG on v(N+1)
                a0 = mem64[stack + frame.new_ho]
                a1 = handover.HO_OP_PING
                a2 = 0
                a3 := next_ep
                a4 = 0
                a5 = 0
                invoke overseer_ho_send
                if r0 ~= err.OK then
                    goto .abort_resume
                end
                a0 = mem64[stack + frame.new_ho]
                movi @a1, 2000
                addr @a2, k_ho_rx_h
                a3 = 8
                invoke overseer_ho_recv_wait
                if r1 ~= err.OK then
                    goto .abort_resume
                end
                t1 := r0
                t1 >>= 32
                if t1 ~= 0 then
                    addr @a0, k_ho_rx_h
                    a1 = 0
                    a2 := t1
                    invoke overseer_close_h_array
                end
                addr @a0, k_ho_msg_rx
                a1:32 = mem32[a0 + handover.HandoverControlMsg.op]
                if a1:32 ~= handover.HO_OP_PONG then
                    goto .abort_resume
                end

                // 6. Commit cutover & enter probation!
                // Unbind old v(N) proc from pt_h BEFORE retiring so no stale SIG_PROC_TERMINATED fires!
                addr @t0, k_netd_proc_h
                a0 = mem64[t0]
                a1 = 5
                invoke overseer_unbind_proc

                addr @t0, k_net_ho_h
                a0 = mem64[t0]
                a1 = handover.HO_OP_RETIRE
                a2 = 0
                a3 := next_ep
                a4 = 0
                a5 = 0
                invoke overseer_ho_send

                addr @a0, k_net_ho_h
                invoke overseer_close_h
                addr @a0, k_netd_job_h
                addr @a1, k_netd_proc_h
                invoke overseer_kill_job

                // Retain sealed HandoverBlob in k_net_blob_h (closing prior blob)
                addr @a0, k_net_blob_h
                invoke overseer_close_h
                addr @t0, k_net_blob_h
                mem64[t0] = blob_h
                addr @t0, k_net_blob_len
                t1 = mem64[stack + frame.blob_len]
                mem64[t0] = t1
                addr @t0, k_net_blob_socks
                mem64[t0] = sock_got

                // Retain previous image in k_net_prev_img_h for probation rollback!
                addr @t0, k_net_prev_img_h
                a1 = mem64[t0]
                if a1 ~= 0 then
                    addr @a2, k_net_initrd_img_h
                    t1 = mem64[a2]
                    if a1 ~= t1 then
                        addr @a2, k_netd_img_h
                        t1 = mem64[a2]
                        if a1 ~= t1 then
                            a0 = sc.SYS_HANDLE_CLOSE
                            invoke usys.u_syscall5
                        end
                    end
                end
                addr @t0, k_netd_img_h
                t1 = mem64[t0]
                addr @a0, k_net_prev_img_h
                mem64[a0] = t1
                mem64[t0] = new_img

                // Install v(N+1) as active & enter probation
                addr @t0, k_netd_job_h
                t1 = mem64[stack + frame.new_job]
                mem64[t0] = t1
                addr @t0, k_netd_proc_h
                t1 = mem64[stack + frame.new_proc]
                mem64[t0] = t1
                addr @t0, k_net_ho_h
                t1 = mem64[stack + frame.new_ho]
                mem64[t0] = t1
                addr @t0, k_net_epoch
                mem64[t0] = next_ep
                addr @t0, k_net_probation
                t1 = 1
                mem64[t0] = t1

                a0 = mem64[stack + frame.new_proc]
                a1 = 5
                invoke overseer_bind_proc

                r0 = err.OK
                goto .done

            .abort_resume:
                // Kill failed standby v(N+1), close temporary resources, and resume v(N) locally!
                a1 = mem64[stack + frame.dup_blob]
                if a1 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    invoke usys.u_syscall5
                end
                addr @a0, k_ho_sock_h
                a1 = mem64[stack + frame.sent_s]
                a2 := sock_got
                invoke overseer_close_h_array
                if blob_h ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := blob_h
                    invoke usys.u_syscall5
                end
                a1 = mem64[stack + frame.new_ho]
                if a1 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    invoke usys.u_syscall5
                    t0 = 0
                    mem64[stack + frame.new_ho] = t0
                end
                addr_stack @a0, frame.new_job
                addr_stack @a1, frame.new_proc
                invoke overseer_kill_job

                t0 = mem64[stack + frame.quiesced]
                if t0 ~= 0 then
                    a0 = sc.SYS_DEV_LEASE_REVOKE
                    addr @t0, k_net_dev_h
                    a1 = mem64[t0]
                    a2 = 0
                    invoke usys.u_syscall5

                    addr @t0, k_net_ho_h
                    a0 = mem64[t0]
                    a1 = handover.HO_OP_RESUME_LOCAL
                    a2 = 0
                    a3 := next_ep
                    a4 = 0
                    a5 = 0
                    invoke overseer_ho_send

                    addr @t0, k_net_ho_h
                    a0 = mem64[t0]
                    movi @a1, 2000
                    addr @a2, k_ho_rx_h
                    a3 = 8
                    invoke overseer_ho_recv_wait
                    if r1 == err.OK then
                        t1 := r0
                        t1 >>= 32
                        if t1 ~= 0 then
                            addr @a0, k_ho_rx_h
                            a1 = 0
                            a2 := t1
                            invoke overseer_close_h_array
                        end
                    end
                end
                if own_img ~= 0 then
                    if new_img ~= 0 then
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 := new_img
                        invoke usys.u_syscall5
                    end
                end
                r0 = err.ERR_INVAL
                goto .done

            .abort_clean:
                a1 = mem64[stack + frame.new_ho]
                if a1 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    invoke usys.u_syscall5
                end
                addr_stack @a0, frame.new_job
                addr_stack @a1, frame.new_proc
                invoke overseer_kill_job
                if own_img ~= 0 then
                    if new_img ~= 0 then
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 := new_img
                        invoke usys.u_syscall5
                    end
                end
                r0 = err.ERR_INVAL
            .done:
            end
            ret
        end

    // overseer_upgrade_storage(arg0=path_ptr, arg1=path_len) -> ret0=err.OK or negative err
    // Pre-stages new storage.exe into sealed RAM VmObj BEFORE quiescing v(N), then executes 2-phase
    // escrowed baton-pass (entry_arg=2, Slot 31 H_STORAGE_HANDOVER) with HO_OP_RESUME_LOCAL rollback!
    align 4
    overseer_upgrade_storage:
        do
            let new_img @ abi.s0, own_img @ abi.s1, next_ep @ abi.s2, blob_h @ abi.s3, quiesced @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(new_job: u64, new_proc: u64, new_ho: u64, blob_len: u64, dup_blob: u64, raw_blob: u64), align 16
                new_img = 0
                own_img = 0
                blob_h = 0
                quiesced = 0
                t0 = 0
                mem64[stack + frame.new_job] = t0
                mem64[stack + frame.new_proc] = t0
                mem64[stack + frame.new_ho] = t0
                mem64[stack + frame.blob_len] = t0
                mem64[stack + frame.dup_blob] = t0

                addr @t0, k_storage_proc_h
                t0 = mem64[t0]
                if t0 == 0 then
                    r0 = err.ERR_NOT_FOUND
                    goto .done
                end
                addr @t0, k_stor_ho_h
                t0 = mem64[t0]
                if t0 == 0 then
                    r0 = err.ERR_NOT_FOUND
                    goto .done
                end

                // 1. Pre-stage new storage.exe in sealed RAM VmObj BEFORE sending HO_OP_PREPARE!
                if a1 ~= 0 then
                    invoke overseer_load_gfs_gex
                    if r0 == 0 then
                        r0 = err.ERR_NOT_FOUND
                        goto .done
                    end
                    new_img := r0
                    own_img = 1
                else
                    addr @a0, str_gfs_svc_stor
                    a1 = 27
                    invoke overseer_load_gfs_gex
                    if r0 ~= 0 then
                        new_img := r0
                        own_img = 1
                    else
                        addr @t0, k_storage_img_h
                        new_img = mem64[t0]
                        own_img = 0
                    end
                end
                if new_img == 0 then
                    r0 = err.ERR_NOT_FOUND
                    goto .done
                end

                addr @t0, k_stor_epoch
                next_ep = mem64[t0]
                next_ep += 1

                // 2. Spawn standby storage.exe v(N+1) (entry_arg = 2) with escrowed client endpoints!
                a0 := new_img
                a1 = 2
                addr_stack @a2, frame.new_job
                addr_stack @a3, frame.new_proc
                addr_stack @a4, frame.new_ho
                invoke overseer_spawn_storage_escrowed
                if r0 ~= err.OK then
                    goto .abort_clean
                end

                // 3. Quiesce & flush v(N): send HO_OP_PREPARE
                addr @t0, k_stor_ho_h
                a0 = mem64[t0]
                a1 = handover.HO_OP_PREPARE
                a2 = 0
                a3 := next_ep
                a4 = 0
                a5 = 0
                invoke overseer_ho_send
                if r0 ~= err.OK then
                    goto .abort_clean
                end

                addr @t0, k_stor_ho_h
                a0 = mem64[t0]
                movi @a1, 5000
                addr @a2, k_ho_rx_h
                a3 = 8
                invoke overseer_ho_recv_wait
                if r1 ~= err.OK then
                    goto .abort_clean
                end
                t0 := r0
                movi @t1, 0xffffffff
                t0 &= t1
                t1 := r0
                t1 >>= 32
                if t0 <u handover.HandoverControlMsg.SIZE then
                    addr @a0, k_ho_rx_h
                    a1 = 0
                    a2 := t1
                    invoke overseer_close_h_array
                    goto .abort_clean
                end
                addr @a0, k_ho_msg_rx
                a1:32 = mem32[a0 + handover.HandoverControlMsg.magic]
                movi @a2:32, handover.HANDOVER_MAGIC
                if a1:32 ~= a2:32 then
                    addr @a0, k_ho_rx_h
                    a1 = 0
                    a2 := t1
                    invoke overseer_close_h_array
                    goto .abort_clean
                end
                a1:32 = mem32[a0 + handover.HandoverControlMsg.op]
                if a1:32 ~= handover.HO_OP_CHECKPOINT_OK then
                    addr @a0, k_ho_rx_h
                    a1 = 0
                    a2 := t1
                    invoke overseer_close_h_array
                    goto .abort_clean
                end
                if t1 == 0 then
                    goto .abort_clean
                end

                quiesced = 1
                a1 = mem64[a0 + handover.HandoverControlMsg.aux]
                mem64[stack + frame.blob_len] = a1

                // Close any unexpected extra handles beyond [0]
                if t1 >u 1 then
                    addr @a0, k_ho_rx_h
                    a1 = 1
                    a2 := t1
                    invoke overseer_close_h_array
                end

                // Clone sealed RO HandoverBlob into H_ROOT_JOB so it outlives both v(N) and v(N+1)!
                addr @a3, k_ho_rx_h
                a0 = mem64[a3 + 0]
                t1 = 0
                mem64[a3 + 0] = t1
                mem64[stack + frame.raw_blob] = a0
                a1 = mem64[stack + frame.blob_len]
                invoke overseer_clone_ro_vmo
                blob_h := r0
                a0 = sc.SYS_HANDLE_CLOSE
                a1 = mem64[stack + frame.raw_blob]
                invoke usys.u_syscall5
                if blob_h == 0 then
                    goto .abort_resume
                end

                // 4. Cutover: duplicate blob_h and send HO_OP_ACTIVATE to standby v(N+1)!
                a0 = sc.SYS_HANDLE_DUP
                a1 := blob_h
                movi @a2, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT | typ.RIGHT_TRANSFER
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .abort_resume
                end
                mem64[stack + frame.dup_blob] = r0

                addr @t0, k_ho_grants
                mem64[t0 + st.HandleGrant.src_handle] = r0
                t1 = 0
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT | typ.RIGHT_TRANSFER
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                a0 = mem64[stack + frame.new_ho]
                a1 = handover.HO_OP_ACTIVATE
                a2 = 0
                a3 := next_ep
                a4 = mem64[stack + frame.blob_len]
                a5 = 1
                invoke overseer_ho_send
                if r0 ~= err.OK then
                    goto .abort_resume
                end
                t0 = 0
                mem64[stack + frame.dup_blob] = t0

                a0 = mem64[stack + frame.new_ho]
                movi @a1, 5000
                addr @a2, k_ho_rx_h
                a3 = 8
                invoke overseer_ho_recv_wait
                if r1 ~= err.OK then
                    goto .abort_resume
                end
                t1 := r0
                t1 >>= 32
                if t1 ~= 0 then
                    addr @a0, k_ho_rx_h
                    a1 = 0
                    a2 := t1
                    invoke overseer_close_h_array
                end
                addr @a0, k_ho_msg_rx
                a1:32 = mem32[a0 + handover.HandoverControlMsg.op]
                if a1:32 ~= handover.HO_OP_READY then
                    goto .abort_resume
                end

                // 5. Liveness probe: HO_OP_PING -> HO_OP_PONG on v(N+1)
                a0 = mem64[stack + frame.new_ho]
                a1 = handover.HO_OP_PING
                a2 = 0
                a3 := next_ep
                a4 = 0
                a5 = 0
                invoke overseer_ho_send
                if r0 ~= err.OK then
                    goto .abort_resume
                end
                a0 = mem64[stack + frame.new_ho]
                movi @a1, 2000
                addr @a2, k_ho_rx_h
                a3 = 8
                invoke overseer_ho_recv_wait
                if r1 ~= err.OK then
                    goto .abort_resume
                end
                t1 := r0
                t1 >>= 32
                if t1 ~= 0 then
                    addr @a0, k_ho_rx_h
                    a1 = 0
                    a2 := t1
                    invoke overseer_close_h_array
                end
                addr @a0, k_ho_msg_rx
                a1:32 = mem32[a0 + handover.HandoverControlMsg.op]
                if a1:32 ~= handover.HO_OP_PONG then
                    goto .abort_resume
                end

                // 6. Commit cutover & enter probation!
                addr @t0, k_storage_proc_h
                a0 = mem64[t0]
                a1 = 4
                invoke overseer_unbind_proc

                addr @t0, k_stor_ho_h
                a0 = mem64[t0]
                a1 = handover.HO_OP_RETIRE
                a2 = 0
                a3 := next_ep
                a4 = 0
                a5 = 0
                invoke overseer_ho_send

                addr @a0, k_stor_ho_h
                invoke overseer_close_h
                addr @a0, k_storage_job_h
                addr @a1, k_storage_proc_h
                invoke overseer_kill_job

                addr @a0, k_stor_blob_h
                invoke overseer_close_h
                addr @t0, k_stor_blob_h
                mem64[t0] = blob_h
                addr @t0, k_stor_blob_len
                t1 = mem64[stack + frame.blob_len]
                mem64[t0] = t1

                addr @t0, k_stor_prev_img_h
                a1 = mem64[t0]
                if a1 ~= 0 then
                    addr @a2, k_stor_initrd_img_h
                    t1 = mem64[a2]
                    if a1 ~= t1 then
                        addr @a2, k_storage_img_h
                        t1 = mem64[a2]
                        if a1 ~= t1 then
                            a0 = sc.SYS_HANDLE_CLOSE
                            invoke usys.u_syscall5
                        end
                    end
                end
                addr @t0, k_storage_img_h
                t1 = mem64[t0]
                addr @a0, k_stor_prev_img_h
                mem64[a0] = t1
                mem64[t0] = new_img

                addr @t0, k_storage_job_h
                t1 = mem64[stack + frame.new_job]
                mem64[t0] = t1
                addr @t0, k_storage_proc_h
                t1 = mem64[stack + frame.new_proc]
                mem64[t0] = t1
                addr @t0, k_stor_ho_h
                t1 = mem64[stack + frame.new_ho]
                mem64[t0] = t1
                addr @t0, k_stor_epoch
                mem64[t0] = next_ep
                addr @t0, k_stor_probation
                t1 = 1
                mem64[t0] = t1

                a0 = mem64[stack + frame.new_proc]
                a1 = 4
                invoke overseer_bind_proc

                r0 = err.OK
                goto .done

            .abort_resume:
                a1 = mem64[stack + frame.dup_blob]
                if a1 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    invoke usys.u_syscall5
                end
                if blob_h ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := blob_h
                    invoke usys.u_syscall5
                end
                a1 = mem64[stack + frame.new_ho]
                if a1 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    invoke usys.u_syscall5
                    t0 = 0
                    mem64[stack + frame.new_ho] = t0
                end
                addr_stack @a0, frame.new_job
                addr_stack @a1, frame.new_proc
                invoke overseer_kill_job

                if quiesced ~= 0 then
                    addr @t0, k_stor_ho_h
                    a0 = mem64[t0]
                    a1 = handover.HO_OP_RESUME_LOCAL
                    a2 = 0
                    a3 := next_ep
                    a4 = 0
                    a5 = 0
                    invoke overseer_ho_send

                    addr @t0, k_stor_ho_h
                    a0 = mem64[t0]
                    movi @a1, 2000
                    addr @a2, k_ho_rx_h
                    a3 = 8
                    invoke overseer_ho_recv_wait
                    if r1 == err.OK then
                        t1 := r0
                        t1 >>= 32
                        if t1 ~= 0 then
                            addr @a0, k_ho_rx_h
                            a1 = 0
                            a2 := t1
                            invoke overseer_close_h_array
                        end
                    end
                end
                if own_img ~= 0 then
                    if new_img ~= 0 then
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 := new_img
                        invoke usys.u_syscall5
                    end
                end
                r0 = err.ERR_INVAL
                goto .done

            .abort_clean:
                a1 = mem64[stack + frame.new_ho]
                if a1 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    invoke usys.u_syscall5
                end
                addr_stack @a0, frame.new_job
                addr_stack @a1, frame.new_proc
                invoke overseer_kill_job
                if own_img ~= 0 then
                    if new_img ~= 0 then
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 := new_img
                        invoke usys.u_syscall5
                    end
                end
                r0 = err.ERR_INVAL
            .done:
            end
            ret
        end

    // overseer_recover_network() — automatic escrowed crash recovery (with probation rollback!)
    align 4
    overseer_recover_network:
        do
            let is_rb @ abi.s0, dup_b @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                is_rb = 0
                dup_b = 0

                addr @t0, k_netd_proc_h
                a1 = mem64[t0]
                if a1 == 0 then
                    goto .done
                end
                // Verify process actually terminated (ignore stale events from retired v(N))
                a0 = sc.SYS_PROC_FAULT_INFO
                addr @a2, frec1_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end

                addr @t0, k_net_escrow_a_h
                t0 = mem64[t0]
                if t0 == 0 then
                    goto .done
                end
                addr @t0, k_net_escrow_s_h
                t0 = mem64[t0]
                if t0 == 0 then
                    goto .done
                end

                // Clean up dead process & handover channel (KEEP escrowed endpoints & k_net_blob_h!)
                addr @a0, k_net_ho_h
                invoke overseer_close_h
                addr @a0, k_netd_job_h
                addr @a1, k_netd_proc_h
                invoke overseer_kill_job

                // Probation rollback: restore previous good image (or immutable initrd fallback!)
                addr @t0, k_net_probation
                t1 = mem64[t0]
                if t1 ~= 0 then
                    is_rb = 1
                    t1 = 0
                    mem64[t0] = t1
                    addr @t0, k_net_prev_img_h
                    a2 = mem64[t0]
                    if a2 == 0 then
                        addr @a2, k_net_initrd_img_h
                        a2 = mem64[a2]
                    end
                    addr @t0, k_netd_img_h
                    a1 = mem64[t0]
                    mem64[t0] = a2
                    if a1 ~= 0 then
                        if a1 ~= a2 then
                            addr @t1, k_net_initrd_img_h
                            t1 = mem64[t1]
                            if a1 ~= t1 then
                                a0 = sc.SYS_HANDLE_CLOSE
                                invoke usys.u_syscall5
                            end
                        end
                    end
                end

                addr @t0, k_netd_img_h
                t1 = mem64[t0]
                if t1 == 0 then
                    addr @a0, k_net_initrd_img_h
                    t1 = mem64[a0]
                    mem64[t0] = t1
                end

                // Revoke stale NIC lease so respawned network.exe acquires cleanly
                a0 = sc.SYS_DEV_LEASE_REVOKE
                addr @t0, k_net_dev_h
                a1 = mem64[t0]
                a2 = 0
                invoke usys.u_syscall5

                // Warm recovery via cached sealed k_net_blob_h (when zero open TCP ByteStreams needed), else cold attach!
                addr @t0, k_net_blob_h
                t0 = mem64[t0]
                if t0 ~= 0 then
                    addr @t1, k_net_blob_socks
                    t1 = mem64[t1]
                    if t1 == 0 then
                        addr @a0, k_netd_img_h
                        a0 = mem64[a0]
                        a1 = 100
                        addr @a2, k_netd_job_h
                        addr @a3, k_netd_proc_h
                        addr @a4, k_net_ho_h
                        invoke overseer_spawn_network_escrowed
                        if r0 == err.OK then
                            a0 = sc.SYS_HANDLE_DUP
                            addr @t0, k_net_blob_h
                            a1 = mem64[t0]
                            movi @a2, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT | typ.RIGHT_TRANSFER
                            a3 = 0
                            a4 = 0
                            a5 = 0
                            invoke usys.u_syscall5
                            if r1 == err.OK then
                                dup_b := r0
                                addr @t0, k_ho_grants
                                mem64[t0 + st.HandleGrant.src_handle] = dup_b
                                t1 = 0
                                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                                movi @t1, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT | typ.RIGHT_TRANSFER
                                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                                t1 = st.GRANT_MOVE
                                mem32[t0 + st.HandleGrant.flags] = t1:32
                                t1 = 0
                                mem32[t0 + st.HandleGrant.pad] = t1:32

                                addr @t0, k_net_ho_h
                                a0 = mem64[t0]
                                a1 = handover.HO_OP_ACTIVATE
                                a2 = 0
                                addr @t0, k_net_epoch
                                a3 = mem64[t0]
                                addr @t0, k_net_blob_len
                                a4 = mem64[t0]
                                a5 = 1
                                invoke overseer_ho_send
                                if r0 == err.OK then
                                    dup_b = 0
                                    addr @t0, k_net_ho_h
                                    a0 = mem64[t0]
                                    movi @a1, 3000
                                    addr @a2, k_ho_rx_h
                                    a3 = 8
                                    invoke overseer_ho_recv_wait
                                    if r1 == err.OK then
                                        t1 := r0
                                        t1 >>= 32
                                        if t1 ~= 0 then
                                            addr @a0, k_ho_rx_h
                                            a1 = 0
                                            a2 := t1
                                            invoke overseer_close_h_array
                                        end
                                        addr @t0, k_ho_msg_rx
                                        t1:32 = mem32[t0 + handover.HandoverControlMsg.op]
                                        if t1:32 == handover.HO_OP_READY then
                                            goto .rec_ok
                                        end
                                    end
                                end
                                if dup_b ~= 0 then
                                    a0 = sc.SYS_HANDLE_CLOSE
                                    a1 := dup_b
                                    invoke usys.u_syscall5
                                end
                            end
                            // Warm activation failed -> clean up & fall through to cold attach
                            addr @a0, k_net_ho_h
                            invoke overseer_close_h
                            addr @a0, k_netd_job_h
                            addr @a1, k_netd_proc_h
                            invoke overseer_kill_job
                        end
                    end
                end

                // Cold attach onto escrowed CTL0/CTL1 endpoints (zero ERR_PEER_CLOSED!)
                addr @a0, k_netd_img_h
                a0 = mem64[a0]
                a1 = 0
                addr @a2, k_netd_job_h
                addr @a3, k_netd_proc_h
                addr @a4, k_net_ho_h
                invoke overseer_spawn_network_escrowed
                if r0 ~= err.OK then
                    goto .done
                end

            .rec_ok:
                addr @t0, k_netd_proc_h
                a0 = mem64[t0]
                a1 = 5
                invoke overseer_bind_proc

                addr @t0, k_net_recoveries
                t1 = mem64[t0]
                t1 += 1
                mem64[t0] = t1

                if is_rb ~= 0 then
                    addr @a0, msg_k_rec_net_1
                else
                    addr @a0, msg_k_rec_net_0
                end
                invoke log_cstr
            .done:
            end
            ret
        end

    // overseer_recover_storage() — automatic escrowed crash recovery for storage.exe (with probation rollback!)
    align 4
    overseer_recover_storage:
        do
            let is_rb @ abi.s0, dup_b @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                is_rb = 0
                dup_b = 0

                addr @t0, k_storage_proc_h
                a1 = mem64[t0]
                if a1 == 0 then
                    goto .done
                end
                a0 = sc.SYS_PROC_FAULT_INFO
                addr @a2, frec1_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end

                addr @t0, k_stor_escrow_h
                t0 = mem64[t0]
                if t0 == 0 then
                    goto .done
                end

                // Clean up dead process & handover channel (KEEP escrowed endpoints & k_stor_blob_h!)
                addr @a0, k_stor_ho_h
                invoke overseer_close_h
                addr @a0, k_storage_job_h
                addr @a1, k_storage_proc_h
                invoke overseer_kill_job

                // Probation rollback: restore previous good image (or immutable initrd fallback!)
                addr @t0, k_stor_probation
                t1 = mem64[t0]
                if t1 ~= 0 then
                    is_rb = 1
                    t1 = 0
                    mem64[t0] = t1
                    addr @t0, k_stor_prev_img_h
                    a2 = mem64[t0]
                    if a2 == 0 then
                        addr @a2, k_stor_initrd_img_h
                        a2 = mem64[a2]
                    end
                    addr @t0, k_storage_img_h
                    a1 = mem64[t0]
                    mem64[t0] = a2
                    if a1 ~= 0 then
                        if a1 ~= a2 then
                            addr @t1, k_stor_initrd_img_h
                            t1 = mem64[t1]
                            if a1 ~= t1 then
                                a0 = sc.SYS_HANDLE_CLOSE
                                invoke usys.u_syscall5
                            end
                        end
                    end
                end

                addr @t0, k_storage_img_h
                t1 = mem64[t0]
                if t1 == 0 then
                    addr @a0, k_stor_initrd_img_h
                    t1 = mem64[a0]
                    mem64[t0] = t1
                end

                // Warm recovery via cached sealed k_stor_blob_h (entry_arg = 2 + HO_OP_ACTIVATE!), else cold mount (entry_arg = 0)!
                addr @t0, k_stor_blob_h
                t0 = mem64[t0]
                if t0 ~= 0 then
                    addr @a0, k_storage_img_h
                    a0 = mem64[a0]
                    a1 = 2
                    addr @a2, k_storage_job_h
                    addr @a3, k_storage_proc_h
                    addr @a4, k_stor_ho_h
                    invoke overseer_spawn_storage_escrowed
                    if r0 == err.OK then
                        a0 = sc.SYS_HANDLE_DUP
                        addr @t0, k_stor_blob_h
                        a1 = mem64[t0]
                        movi @a2, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT | typ.RIGHT_TRANSFER
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                        if r1 == err.OK then
                            dup_b := r0
                            addr @t0, k_ho_grants
                            mem64[t0 + st.HandleGrant.src_handle] = dup_b
                            t1 = 0
                            mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                            movi @t1, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT | typ.RIGHT_TRANSFER
                            mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                            t1 = st.GRANT_MOVE
                            mem32[t0 + st.HandleGrant.flags] = t1:32
                            t1 = 0
                            mem32[t0 + st.HandleGrant.pad] = t1:32

                            addr @t0, k_stor_ho_h
                            a0 = mem64[t0]
                            a1 = handover.HO_OP_ACTIVATE
                            a2 = 0
                            addr @t0, k_stor_epoch
                            a3 = mem64[t0]
                            addr @t0, k_stor_blob_len
                            a4 = mem64[t0]
                            a5 = 1
                            invoke overseer_ho_send
                            if r0 == err.OK then
                                dup_b = 0
                                addr @t0, k_stor_ho_h
                                a0 = mem64[t0]
                                movi @a1, 5000
                                addr @a2, k_ho_rx_h
                                a3 = 8
                                invoke overseer_ho_recv_wait
                                if r1 == err.OK then
                                    t1 := r0
                                    t1 >>= 32
                                    if t1 ~= 0 then
                                        addr @a0, k_ho_rx_h
                                        a1 = 0
                                        a2 := t1
                                        invoke overseer_close_h_array
                                    end
                                    addr @t0, k_ho_msg_rx
                                    t1:32 = mem32[t0 + handover.HandoverControlMsg.op]
                                    if t1:32 == handover.HO_OP_READY then
                                        goto .rec_ok
                                    end
                                end
                            end
                            if dup_b ~= 0 then
                                a0 = sc.SYS_HANDLE_CLOSE
                                a1 := dup_b
                                invoke usys.u_syscall5
                            end
                        end
                        addr @a0, k_stor_ho_h
                        invoke overseer_close_h
                        addr @a0, k_storage_job_h
                        addr @a1, k_storage_proc_h
                        invoke overseer_kill_job
                    end
                end

                // Cold attach onto escrowed client endpoints (entry_arg = 0, auto-discovers Slots 4..6!)
                addr @a0, k_storage_img_h
                a0 = mem64[a0]
                a1 = 0
                addr @a2, k_storage_job_h
                addr @a3, k_storage_proc_h
                addr @a4, k_stor_ho_h
                invoke overseer_spawn_storage_escrowed
                if r0 ~= err.OK then
                    goto .done
                end

            .rec_ok:
                addr @t0, k_storage_proc_h
                a0 = mem64[t0]
                a1 = 4
                invoke overseer_bind_proc

                addr @t0, k_stor_recoveries
                t1 = mem64[t0]
                t1 += 1
                mem64[t0] = t1

                if is_rb ~= 0 then
                    addr @a0, msg_k_rec_stor_1
                else
                    addr @a0, msg_k_rec_stor_0
                end
                invoke log_cstr
            .done:
            end
            ret
        end

    align 4
    run_pid1_overseer:
        do
            let pt_h @ abi.s0, r_b @ abi.s1, r_c @ abi.s2, r_d @ abi.s3, r_e @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                addr @a0, msg_k_online
                invoke con_write_verbose

                t1 = 0
                addr @t0, k_restarts
                mem64[t0] = t1
                addr @t0, k_job_h
                mem64[t0] = t1
                addr @t0, k_proc_h
                mem64[t0] = t1
                addr @t0, k_ctl_h
                mem64[t0] = t1
                addr @t0, k_initrd_va
                mem64[t0] = t1
                addr @t0, k_initrd_len
                mem64[t0] = t1
                addr @t0, k_agent_img_h
                mem64[t0] = t1
                addr @t0, k_netd_img_h
                mem64[t0] = t1
                addr @t0, k_storage_img_h
                mem64[t0] = t1
                addr @t0, k_clock_img_h
                mem64[t0] = t1
                addr @t0, k_kahlua_img_h
                mem64[t0] = t1
                addr @t0, k_net_dev_h
                mem64[t0] = t1
                addr @t0, k_netd_job_h
                mem64[t0] = t1
                addr @t0, k_netd_proc_h
                mem64[t0] = t1
                addr @t0, k_agent_job_h
                mem64[t0] = t1
                addr @t0, k_agent_proc_h
                mem64[t0] = t1
                addr @t0, k_agent_sh
                mem64[t0] = t1
                addr @t0, k_net_a_cli
                mem64[t0] = t1
                addr @t0, k_net_s_cli
                mem64[t0] = t1
                addr @t0, k_blk_dev_h
                mem64[t0] = t1
                addr @t0, k_storage_job_h
                mem64[t0] = t1
                addr @t0, k_storage_proc_h
                mem64[t0] = t1
                addr @t0, k_storage_chan_h
                mem64[t0] = t1
                addr @t0, k_storage_port
                mem64[t0] = t1
                addr @t0, k_ray_gfs_cli
                mem64[t0] = t1
                addr @t0, k_shell_gfs_cli
                mem64[t0] = t1
                addr @t0, k_init_lua_h
                mem64[t0] = t1
                addr @t0, k_rng_dev_h
                mem64[t0] = t1
                addr @t0, k_ent_vmo_h
                mem64[t0] = t1
                addr @t0, k_disp_dev_h
                mem64[t0] = t1
                addr @t0, k_in_dev_h
                mem64[t0] = t1
                addr @t0, k_telem_dev_h
                mem64[t0] = t1
                addr @t0, k_ray_img_h
                mem64[t0] = t1
                addr @t0, k_ray_job_h
                mem64[t0] = t1
                addr @t0, k_ray_proc_h
                mem64[t0] = t1
                addr @t0, k_ray_ctl_h
                mem64[t0] = t1
                addr @t0, k_ray_sh_con
                mem64[t0] = t1
                addr @t0, k_sup_pt_h
                mem64[t0] = t1
                addr @t0, k_stor_initrd_img_h
                mem64[t0] = t1
                addr @t0, k_stor_prev_img_h
                mem64[t0] = t1
                addr @t0, k_stor_escrow_h
                mem64[t0] = t1
                addr @t0, k_stor_shell_escrow_h
                mem64[t0] = t1
                addr @t0, k_stor_shell_cli_h
                mem64[t0] = t1
                addr @t0, k_stor_ray_escrow_h
                mem64[t0] = t1
                addr @t0, k_stor_ray_cli_h
                mem64[t0] = t1
                addr @t0, k_stor_ho_h
                mem64[t0] = t1
                addr @t0, k_stor_blob_h
                mem64[t0] = t1
                addr @t0, k_stor_blob_len
                mem64[t0] = t1
                addr @t0, k_stor_epoch
                mem64[t0] = t1
                addr @t0, k_stor_probation
                mem64[t0] = t1
                addr @t0, k_stor_recoveries
                mem64[t0] = t1
                addr @t0, k_net_initrd_img_h
                mem64[t0] = t1
                addr @t0, k_net_prev_img_h
                mem64[t0] = t1
                addr @t0, k_net_escrow_a_h
                mem64[t0] = t1
                addr @t0, k_net_escrow_s_h
                mem64[t0] = t1
                addr @t0, k_net_ho_h
                mem64[t0] = t1
                addr @t0, k_net_blob_h
                mem64[t0] = t1
                addr @t0, k_net_blob_len
                mem64[t0] = t1
                addr @t0, k_net_blob_socks
                mem64[t0] = t1
                addr @t0, k_net_epoch
                mem64[t0] = t1
                addr @t0, k_net_probation
                mem64[t0] = t1
                addr @t0, k_net_recoveries
                mem64[t0] = t1

                // Pre-carve & cache sealed agent.exe, network.exe, and NX data VMO init.lua from Slot 5 RO initrd!
                addr @a0, str_agent_gex
                invoke overseer_load_initrd_gex
                addr @t0, k_agent_img_h
                mem64[t0] = r0

                addr @a0, str_netd_gex
                invoke overseer_load_initrd_gex
                addr @t0, k_netd_img_h
                mem64[t0] = r0
                addr @t0, k_net_initrd_img_h
                mem64[t0] = r0

                addr @a0, str_storage_gex
                invoke overseer_load_initrd_gex
                addr @t0, k_storage_img_h
                mem64[t0] = r0
                addr @t0, k_stor_initrd_img_h
                mem64[t0] = r0

                addr @a0, str_init_lua
                invoke overseer_load_initrd_data_vmo
                addr @t0, k_init_lua_h
                mem64[t0] = r0

                // Pre-carve & cache allowlisted child pane GEX images (0 if absent from initrd!)
                addr @a0, str_clock_gex
                invoke overseer_load_initrd_gex
                addr @t0, k_clock_img_h
                mem64[t0] = r0

                addr @a0, str_kahlua_gex
                invoke overseer_load_initrd_gex
                addr @t0, k_kahlua_img_h
                mem64[t0] = r0

                addr @a0, str_ray_gex
                invoke overseer_load_initrd_gex
                addr @t0, k_ray_img_h
                mem64[t0] = r0

                // Open DEV_KIND_RNG ONCE (0 if unavailable -> agent runs without HW entropy seed)
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_RNG
                a2 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, k_rng_dev_h
                    mem64[t0] = r0
                end

                // Open DEV_KIND_NET ONCE (0 if no NIC present -> degrade gracefully without netd)
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_NET
                a2 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, k_net_dev_h
                    mem64[t0] = r0
                end

                // Open DEV_KIND_DISPLAY ONCE (0 if headless serial -> shell uses H_CONSOLE directly!)
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_DISPLAY
                a2 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, k_disp_dev_h
                    mem64[t0] = r0
                end

                // Open canonical seat DEV_KIND_INPUT ONCE (granted to emerald.exe as Slot 4!)
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_INPUT
                a2 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, k_in_dev_h
                    mem64[t0] = r0
                end

                // Open read-only system telemetry DEV_KIND_TELEMETRY ONCE (granted to emerald.exe as Slot 10!)
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_TELEMETRY
                a2 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, k_telem_dev_h
                    mem64[t0] = r0
                end

                // Boot TUI Stage 4 (PID 1 Overseer) -> GRANTED (62%) & Stage 5 (GeodeFS Storage) -> mounting
                movi @a0, H_CONSOLE
                a1 = bt.BOOT_STAGE_OVERSEER
                a2 = bt.BOOT_ST_OK
                addr @a3, tui_v_granted
                addr @a4, tui_d_overseer
                invoke btui.update_stage
                movi @a0, H_CONSOLE
                a1 = 62
                invoke btui.update_progress
                movi @a0, H_CONSOLE
                a1 = bt.BOOT_STAGE_STORAGE
                a2 = bt.BOOT_ST_ACTIVE
                addr @a3, tui_v_mounting
                addr @a4, tui_d_st_probe
                invoke btui.update_stage

                // Open DEV_KIND_BLK ONCE with flags = 0 (non-exclusive; NEVER auto-format!)
                // Create unbound escrowed server endpoints (Slot 4=overseer, Slot 5=shell, optional Slot 6=emerald)
                // and spawn long-lived userspace storage.exe (entry_arg = 0 read-only probe/mount) with Slot 31 handover!
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_BLK
                a2 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, k_blk_dev_h
                    mem64[t0] = r0

                    // Escrow pair 1 (Slot 4): overseer's own GFS channel
                    a0 = sc.SYS_CHAN_CREATE
                    movi @a1, H_ROOT_JOB
                    a2 = 16
                    a3 = 0
                    addr @a4, m5_ends
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        addr @a0, msg_k_gfs_eph
                        invoke con_write_verbose
                        goto .gfs_boot_done
                    end
                    addr @t0, m5_ends
                    r_b = mem64[t0 + 0]                     // stor_cli
                    t1 = mem64[t0 + 8]                      // k_stor_escrow_h (NEVER bound to pt_h!)
                    addr @a0, k_stor_escrow_h
                    mem64[a0] = t1

                    // Escrow pair 2 (Slot 5): shell's GFS channel
                    a0 = sc.SYS_CHAN_CREATE
                    movi @a1, H_ROOT_JOB
                    a2 = 16
                    a3 = 0
                    addr @a4, m5_ends
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        addr @t0, m5_ends
                        t1 = mem64[t0 + 0]
                        addr @a0, k_stor_shell_cli_h
                        mem64[a0] = t1
                        t1 = mem64[t0 + 8]
                        addr @a0, k_stor_shell_escrow_h
                        mem64[a0] = t1
                    end

                    // Optional Escrow pair 3 (Slot 6): emerald's GFS channel if display & emerald.exe present
                    addr @t0, k_ray_img_h
                    t1 = mem64[t0]
                    if t1 ~= 0 then
                        addr @t0, k_disp_dev_h
                        t1 = mem64[t0]
                        if t1 ~= 0 then
                            a0 = sc.SYS_CHAN_CREATE
                            movi @a1, H_ROOT_JOB
                            a2 = 16
                            a3 = 0
                            addr @a4, m5_ends
                            invoke usys.u_syscall5
                            if r1 == err.OK then
                                addr @t0, m5_ends
                                t1 = mem64[t0 + 0]
                                addr @a0, k_stor_ray_cli_h
                                mem64[a0] = t1
                                t1 = mem64[t0 + 8]
                                addr @a0, k_stor_ray_escrow_h
                                mem64[a0] = t1
                            end
                        end
                    end

                    addr @t0, k_storage_img_h
                    a0 = mem64[t0]
                    a1 = 0                                  // entry_arg = 0: read-only blank-disk probe!
                    addr @a2, k_storage_job_h
                    addr @a3, k_storage_proc_h
                    addr @a4, k_stor_ho_h
                    invoke overseer_spawn_storage_escrowed
                    if r0 == err.OK then
                        // Verify storage.exe mounted GFS cleanly via non-escrowed k_stor_ho_h
                        // BEFORE calling get_volume_info on escrowed r_b (so blank-disk exit 1
                        // fails fast with ERR_PEER_CLOSED instead of blocking on k_stor_escrow_h!).
                        addr @t0, k_stor_ho_h
                        a0 = mem64[t0]
                        a1 = handover.HO_OP_PING
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke overseer_ho_send
                        if r0 == err.OK then
                            addr @t0, k_stor_ho_h
                            a0 = mem64[t0]
                            movi @a1, 3000
                            addr @a2, k_ho_rx_h
                            a3 = 8
                            invoke overseer_ho_recv_wait
                            if r1 == err.OK then
                                addr @t0, k_ho_msg_rx
                                t1:32 = mem32[t0 + handover.HandoverControlMsg.op]
                                if t1:32 == handover.HO_OP_PONG then
                                    a0 := r_b
                                    addr @a1, k_storage_port
                                    addr @a2, k_storage_vinfo
                                    invoke storage.get_volume_info
                                else
                                    r0 = err.ERR_INVAL
                                end
                            else
                                r0 := r1
                            end
                        end
                        if r0 == err.OK then
                            addr @t0, k_storage_chan_h
                            mem64[t0] = r_b
                            addr @a0, msg_k_gfs_ok
                            invoke con_write_verbose

                            // Boot-from-GFS /System/Services/ (keep k_net_initrd_img_h as immutable recovery fallback!)
                            addr @a0, str_gfs_svc_net
                            a1 = 27
                            invoke overseer_load_gfs_gex
                            if r0 == 0 then
                                addr @a0, str_gfs_act_net
                                a1 = 25
                                invoke overseer_load_gfs_gex
                            end
                            if r0 ~= 0 then
                                addr @t0, k_netd_img_h
                                mem64[t0] = r0
                                addr @a0, msg_k_svc_net_gfs
                                invoke con_write_verbose
                            end
                        else
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 := r_b
                            invoke usys.u_syscall5
                            addr @a0, k_stor_ho_h
                            invoke overseer_close_h
                            addr @a0, k_storage_job_h
                            addr @a1, k_storage_proc_h
                            invoke overseer_kill_job
                            addr @a0, k_stor_escrow_h
                            invoke overseer_close_h
                            addr @a0, k_stor_shell_cli_h
                            invoke overseer_close_h
                            addr @a0, k_stor_shell_escrow_h
                            invoke overseer_close_h
                            addr @a0, k_stor_ray_cli_h
                            invoke overseer_close_h
                            addr @a0, k_stor_ray_escrow_h
                            invoke overseer_close_h
                            addr @t0, k_storage_chan_h
                            t1 = 0
                            mem64[t0] = t1
                            addr @a0, msg_k_gfs_eph
                            invoke con_write_verbose
                        end
                    else
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 := r_b
                        invoke usys.u_syscall5
                        addr @a0, k_stor_escrow_h
                        invoke overseer_close_h
                        addr @a0, k_stor_shell_cli_h
                        invoke overseer_close_h
                        addr @a0, k_stor_shell_escrow_h
                        invoke overseer_close_h
                        addr @a0, k_stor_ray_cli_h
                        invoke overseer_close_h
                        addr @a0, k_stor_ray_escrow_h
                        invoke overseer_close_h
                        addr @a0, msg_k_gfs_eph
                        invoke con_write_verbose
                    end
                else
                    addr @a0, msg_k_gfs_eph
                    invoke con_write_verbose
                end
            .gfs_boot_done:
                // Boot TUI Stage 5 (GeodeFS Storage) completion -> 75%
                addr @t0, k_storage_chan_h
                t1 = mem64[t0]
                movi @a0, H_CONSOLE
                a1 = bt.BOOT_STAGE_STORAGE
                if t1 ~= 0 then
                    a2 = bt.BOOT_ST_OK
                    addr @a3, tui_v_mounted
                    addr @a4, tui_d_st_ok
                else
                    a2 = bt.BOOT_ST_SKIP
                    addr @a3, tui_v_ephem
                    addr @a4, tui_d_st_skip
                end
                invoke btui.update_stage
                movi @a0, H_CONSOLE
                a1 = 75
                invoke btui.update_progress

                // Create overseer's single supervision Port & bind storage.exe (key=4) if online!
                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 16
                a3 = 0
                invoke usys.u_syscall5
                pt_h := r0
                addr @t0, k_sup_pt_h
                mem64[t0] = pt_h

                addr @t0, k_storage_proc_h
                a0 = mem64[t0]
                a1 = 4
                invoke overseer_bind_proc

            .spawn_shell:
                // Ensure any prior cohort (agent + netd) is cleanly killed & closed before spawning fresh cohort!
                invoke overseer_cleanup_cohort

                addr @a0, msg_k_spawn
                invoke con_write_verbose

                // 0a. If network.exe and DEV_KIND_NET are both available, spawn netd with unbound escrowed endpoints!
                addr @t0, k_netd_img_h
                a0 = mem64[t0]
                addr @t0, k_net_dev_h
                a1 = mem64[t0]
                if a0 ~= 0 then
                    if a1 ~= 0 then
                        addr @t0, k_restarts
                        t1 = mem64[t0]
                        if t1 == 0 then
                            movi @a0, H_CONSOLE
                            a1 = bt.BOOT_STAGE_NETWORK
                            a2 = bt.BOOT_ST_ACTIVE
                            addr @a3, tui_v_negot
                            addr @a4, tui_d_net_act
                            invoke btui.update_stage
                        end
                        // Create channel pair 1: (net_a_cli, k_net_escrow_a_h) for agent
                        a0 = sc.SYS_CHAN_CREATE
                        movi @a1, H_ROOT_JOB
                        a2 = 16
                        a3 = 0
                        addr @a4, m5_ends
                        invoke usys.u_syscall5
                        if r1 ~= err.OK then
                            goto .netd_done
                        end
                        addr @t0, m5_ends
                        r_b = mem64[t0 + 0]                 // net_a_cli -> agent Slot 4
                        r_c = mem64[t0 + 8]                 // k_net_escrow_a_h -> escrowed (NEVER bound to pt_h!)

                        // Create channel pair 2: (net_s_cli, k_net_escrow_s_h) for shell
                        a0 = sc.SYS_CHAN_CREATE
                        movi @a1, H_ROOT_JOB
                        a2 = 16
                        a3 = 0
                        addr @a4, m5_ends
                        invoke usys.u_syscall5
                        if r1 ~= err.OK then
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 := r_b
                            invoke usys.u_syscall5
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 := r_c
                            invoke usys.u_syscall5
                            goto .netd_done
                        end
                        addr @t0, m5_ends
                        r_d = mem64[t0 + 0]                 // net_s_cli -> shell Slot 6
                        r_e = mem64[t0 + 8]                 // k_net_escrow_s_h -> escrowed (NEVER bound to pt_h!)

                        addr @t0, k_net_escrow_a_h
                        mem64[t0] = r_c
                        addr @t0, k_net_escrow_s_h
                        mem64[t0] = r_e

                        addr @t0, k_netd_img_h
                        a0 = mem64[t0]
                        a1 = 0
                        addr @a2, k_netd_job_h
                        addr @a3, k_netd_proc_h
                        addr @a4, k_net_ho_h
                        invoke overseer_spawn_network_escrowed
                        if r0 == err.OK then
                            addr @t0, k_net_a_cli
                            mem64[t0] = r_b
                            addr @t0, k_net_s_cli
                            mem64[t0] = r_d
                            addr @t0, k_netd_proc_h
                            a0 = mem64[t0]
                            a1 = 5
                            invoke overseer_bind_proc
                            addr @a0, msg_k_netd
                            invoke con_write_verbose
                        else
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 := r_b
                            invoke usys.u_syscall5
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 := r_d
                            invoke usys.u_syscall5
                            addr @a0, k_net_escrow_a_h
                            invoke overseer_close_h
                            addr @a0, k_net_escrow_s_h
                            invoke overseer_close_h
                        end
                    end
                end
            .netd_done:
                // Boot TUI Stage 6 (Network Stack) completion -> 88% (initial boot only)
                addr @t0, k_restarts
                t1 = mem64[t0]
                if t1 == 0 then
                    addr @t0, k_netd_proc_h
                    t1 = mem64[t0]
                    movi @a0, H_CONSOLE
                    a1 = bt.BOOT_STAGE_NETWORK
                    if t1 ~= 0 then
                        a2 = bt.BOOT_ST_OK
                        addr @a3, tui_v_bound
                        addr @a4, tui_d_net_ok
                    else
                        a2 = bt.BOOT_ST_SKIP
                        addr @a3, tui_v_offline
                        addr @a4, tui_d_net_skip
                    end
                    invoke btui.update_stage
                    movi @a0, H_CONSOLE
                    a1 = 88
                    invoke btui.update_progress
                end

                // 0b. If agent.exe is cached, spawn isolated agent.exe in its own 16 MiB Job (ZERO console/fs/dev handles!)
                addr @t0, k_agent_img_h
                t1 = mem64[t0]
                if t1 ~= 0 then
                    a0 = sc.SYS_CHAN_CREATE
                    movi @a1, H_ROOT_JOB
                    a2 = 16
                    a3 = 0
                    addr @a4, m5_ends
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        addr @a0, k_net_a_cli
                        invoke overseer_close_h
                        goto .agent_done
                    end
                    addr @t0, m5_ends
                    r_b = mem64[t0 + 0]                     // ag_cli -> shell Slot 5
                    r_c = mem64[t0 + 8]                     // ag_srv -> agent Slot 3

                    a0 = sc.SYS_JOB_CREATE
                    movi @a1, H_ROOT_JOB
                    a2 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 := r_b
                        invoke usys.u_syscall5
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 := r_c
                        invoke usys.u_syscall5
                        addr @a0, k_net_a_cli
                        invoke overseer_close_h
                        goto .agent_done
                    end
                    addr @t0, k_agent_job_h
                    mem64[t0] = r0

                    movi @a0, 16777216                      // 16..256 MiB RAM-scaled cap for agent
                    a1 = 4
                    movi @a2, 268435456
                    invoke overseer_scale_quota
                    addr @t0, quota_buf
                    mem64[t0 + st.JobQuotaDesc.mem_limit] = r0
                    t1 = 100
                    mem32[t0 + st.JobQuotaDesc.cpu_weight] = t1:32
                    t1 = 64
                    mem32[t0 + st.JobQuotaDesc.max_handles] = t1:32
                    t1 = 0
                    mem64[t0 + st.JobQuotaDesc.cpu_mask] = t1
                    mem64[t0 + st.JobQuotaDesc.flags] = t1
                    a0 = sc.SYS_JOB_SET_QUOTA
                    addr @t0, k_agent_job_h
                    a1 = mem64[t0]
                    addr @a2, quota_buf
                    invoke usys.u_syscall5

                    // Mint fresh 64B hardware entropy RO VMO in agent's Job (zero raw RNG handle!)
                    addr @t0, k_agent_job_h
                    a0 = mem64[t0]
                    invoke overseer_make_entropy_vmo
                    addr @t0, k_ent_vmo_h
                    mem64[t0] = r0

                    // Pre-wire agent HandleGrant[1..3]:
                    //   Slot 3 = ag_srv      (GRANT_MOVE, RIGHT_ALL)
                    //   Slot 4 = net_a_cli   (GRANT_MOVE, RIGHT_ALL, if netd online)
                    //   Slot 5 = k_ent_vmo_h (GRANT_MOVE, RIGHT_READ | RIGHT_MAP, if RNG online)
                    addr @t0, grants_buf
                    mem64[t0 + st.HandleGrant.src_handle] = r_c
                    t1 = 3
                    mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                    movi @t1, typ.RIGHT_ALL
                    mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                    t1 = st.GRANT_MOVE
                    mem32[t0 + st.HandleGrant.flags] = t1:32
                    t1 = 0
                    mem32[t0 + st.HandleGrant.pad] = t1:32

                    r_d = 1
                    addr @a0, k_net_a_cli
                    a1 = mem64[a0]
                    if a1 ~= 0 then
                        t0 += st.HandleGrant.SIZE
                        mem64[t0 + st.HandleGrant.src_handle] = a1
                        t1 = 4
                        mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                        movi @t1, typ.RIGHT_ALL
                        mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                        t1 = st.GRANT_MOVE
                        mem32[t0 + st.HandleGrant.flags] = t1:32
                        t1 = 0
                        mem32[t0 + st.HandleGrant.pad] = t1:32
                        r_d += 1
                    end

                    addr @a0, k_ent_vmo_h
                    a1 = mem64[a0]
                    if a1 ~= 0 then
                        t0 += st.HandleGrant.SIZE
                        mem64[t0 + st.HandleGrant.src_handle] = a1
                        t1 = 5
                        mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                        movi @t1, typ.RIGHT_READ | typ.RIGHT_MAP
                        mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                        t1 = st.GRANT_MOVE
                        mem32[t0 + st.HandleGrant.flags] = t1:32
                        t1 = 0
                        mem32[t0 + st.HandleGrant.pad] = t1:32
                        r_d += 1
                    end

                    addr @t0, desc_buf
                    addr @t1, grants_buf
                    mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
                    mem32[t0 + st.ProcSpawnDesc.grants_len] = r_d:32
                    t1 = 0
                    mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
                    mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
                    movi @t1, 65536                         // 64 KiB stack for deep TLS 1.3 X.509/RSA verification
                    mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1
                    t1 = 0
                    mem64[t0 + st.ProcSpawnDesc.bootstrap_vmo] = t1
                    mem64[t0 + st.ProcSpawnDesc.exception_port] = t1
                    addr @t1, str_agent_gex
                    mem64[t0 + st.ProcSpawnDesc.name_ptr] = t1
                    t1 = 9
                    mem32[t0 + st.ProcSpawnDesc.name_len] = t1:32
                    t1 = 0
                    mem32[t0 + st.ProcSpawnDesc.pad] = t1:32

                    a0 = sc.SYS_PROC_SPAWN
                    addr @t0, k_agent_job_h
                    a1 = mem64[t0]
                    addr @t0, k_agent_img_h
                    a2 = mem64[t0]
                    addr @a3, desc_buf
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        addr @t0, k_agent_proc_h
                        mem64[t0] = r0
                        addr @t0, k_agent_sh
                        mem64[t0] = r_b
                        addr @t0, k_net_a_cli
                        t1 = 0
                        mem64[t0] = t1                      // moved into agent Slot 4
                        addr @t0, k_ent_vmo_h
                        mem64[t0] = t1                      // moved into agent Slot 5
                        addr @t0, k_agent_proc_h
                        a0 = mem64[t0]
                        a1 = 6
                        invoke overseer_bind_proc
                        addr @a0, msg_k_agent
                        invoke con_write_verbose
                    else
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 := r_b
                        invoke usys.u_syscall5
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 := r_c
                        invoke usys.u_syscall5
                        addr @a0, k_net_a_cli
                        invoke overseer_close_h
                        addr @a0, k_ent_vmo_h
                        invoke overseer_close_h
                        addr @a0, k_agent_job_h
                        addr @a1, k_agent_proc_h
                        invoke overseer_kill_job
                    end
                else
                    // No agent.exe -> close unused net_a_cli if netd was spawned
                    addr @a0, k_net_a_cli
                    invoke overseer_close_h
                end
            .agent_done:

                // 0b. If DEV_KIND_DISPLAY & emerald.exe are present, delegate the desktop session to emerald.exe!
                //     Anti-systemd invariant: overseer hands out scoped handles only; emerald owns the entire GUI session.
                addr @t0, k_ray_img_h
                t1 = mem64[t0]
                if t1 ~= 0 then
                    addr @t0, k_disp_dev_h
                    t1 = mem64[t0]
                    if t1 ~= 0 then
                        addr @t0, k_restarts
                        t1 = mem64[t0]
                        if t1 == 0 then
                            movi @a0, H_CONSOLE
                            a1 = bt.BOOT_STAGE_DESKTOP
                            a2 = bt.BOOT_ST_ACTIVE
                            addr @a3, tui_v_launch
                            addr @a4, tui_d_desk_act
                            invoke btui.update_stage
                        end
                        a0 = sc.SYS_STREAM_CREATE
                        movi @a1, H_ROOT_JOB
                        movi @a2, 65536
                        a3 = 0
                        addr @a4, m5_ends
                        invoke usys.u_syscall5
                        if r1 ~= err.OK then
                            goto .ray_done
                        end
                        addr @t0, m5_ends
                        r_b = mem64[t0 + 0]                 // ray_shell_end -> Slot 7 of emerald (for Terminal.app)
                        r_c = mem64[t0 + 8]                 // shell_console_end -> Slot 4 of shell.exe

                        a0 = sc.SYS_CHAN_CREATE
                        movi @a1, H_ROOT_JOB
                        a2 = 16
                        a3 = 0
                        addr @a4, k_h_tx
                        invoke usys.u_syscall5
                        if r1 ~= err.OK then
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 := r_b
                            invoke usys.u_syscall5
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 := r_c
                            invoke usys.u_syscall5
                            goto .ray_done
                        end
                        addr @t0, k_h_tx
                        t1 = mem64[t0 + 0]
                        addr @a0, k_ray_ctl_h
                        mem64[a0] = t1
                        r_e = mem64[t0 + 8]                 // ray_overseer_ctl -> Slot 8 of emerald

                        a0 = sc.SYS_JOB_CREATE
                        movi @a1, H_ROOT_JOB
                        a2 = 0
                        invoke usys.u_syscall5
                        if r1 ~= err.OK then
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 := r_b
                            invoke usys.u_syscall5
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 := r_c
                            invoke usys.u_syscall5
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 := r_e
                            invoke usys.u_syscall5
                            addr @a0, k_ray_ctl_h
                            invoke overseer_close_h
                            goto .ray_done
                        end
                        addr @t0, k_ray_job_h
                        mem64[t0] = r0

                        movi @a0, 67108864                  // 64..512 MiB RAM-scaled cap for entire Emerald session Job tree
                        a1 = 1
                        movi @a2, 536870912
                        invoke overseer_scale_quota
                        addr @t0, quota_buf
                        mem64[t0 + st.JobQuotaDesc.mem_limit] = r0
                        t1 = 100
                        mem32[t0 + st.JobQuotaDesc.cpu_weight] = t1:32
                        t1 = 128
                        mem32[t0 + st.JobQuotaDesc.max_handles] = t1:32
                        t1 = 0
                        mem64[t0 + st.JobQuotaDesc.cpu_mask] = t1
                        mem64[t0 + st.JobQuotaDesc.flags] = t1
                        a0 = sc.SYS_JOB_SET_QUOTA
                        addr @t0, k_ray_job_h
                        a1 = mem64[t0]
                        addr @a2, quota_buf
                        invoke usys.u_syscall5

                        // Use pre-wired escrowed Storage Protocol v1 ChannelEnd for emerald.exe Slot 6 (fallback derive_root)!
                        addr @t0, k_ray_gfs_cli
                        t1 = 0
                        mem64[t0] = t1
                        addr @a0, k_stor_ray_cli_h
                        a1 = mem64[a0]
                        if a1 ~= 0 then
                            mem64[t0] = a1
                            mem64[a0] = t1
                        else
                            addr @t0, k_storage_chan_h
                            a0 = mem64[t0]
                            if a0 ~= 0 then
                                addr @a1, k_storage_port
                                a2 = 1
                                movi @a3, typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_ENUMERATE | typ.RIGHT_INSPECT | typ.RIGHT_FLUSH
                                invoke storage.derive_root
                                if r1 == err.OK then
                                    addr @t0, k_ray_gfs_cli
                                    mem64[t0] = r0
                                end
                            end
                        end

                        // Grants for emerald.exe:
                        //   Slot 3 = DISPLAY (DUP), Slot 5 = INITRD RO (DUP), Slot 7 = r_b SHELL_IO (MOVE),
                        //   Slot 8 = r_e OVERSEER_CTL (MOVE), Slot 9 = H_CONSOLE SERIAL (DUP),
                        //   optional Slot 4 = INPUT (DUP), optional Slot 6 = GFS_ROOT ChannelEnd (MOVE)
                        addr @t0, grants_buf
                        addr @a0, k_disp_dev_h
                        t1 = mem64[a0]
                        mem64[t0 + st.HandleGrant.src_handle] = t1
                        t1 = 3
                        mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                        movi @t1, typ.RIGHT_ALL
                        mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                        t1 = 0
                        mem32[t0 + st.HandleGrant.flags] = t1:32
                        mem32[t0 + st.HandleGrant.pad] = t1:32

                        t0 += st.HandleGrant.SIZE
                        movi @t1, H_INITRD
                        mem64[t0 + st.HandleGrant.src_handle] = t1
                        t1 = 5
                        mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                        movi @t1, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT | typ.RIGHT_DUP | typ.RIGHT_TRANSFER
                        mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                        t1 = 0
                        mem32[t0 + st.HandleGrant.flags] = t1:32
                        mem32[t0 + st.HandleGrant.pad] = t1:32

                        t0 += st.HandleGrant.SIZE
                        mem64[t0 + st.HandleGrant.src_handle] = r_b
                        t1 = 7
                        mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                        movi @t1, typ.RIGHT_ALL
                        mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                        t1 = st.GRANT_MOVE
                        mem32[t0 + st.HandleGrant.flags] = t1:32
                        t1 = 0
                        mem32[t0 + st.HandleGrant.pad] = t1:32

                        t0 += st.HandleGrant.SIZE
                        mem64[t0 + st.HandleGrant.src_handle] = r_e
                        t1 = 8
                        mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                        movi @t1, typ.RIGHT_ALL
                        mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                        t1 = st.GRANT_MOVE
                        mem32[t0 + st.HandleGrant.flags] = t1:32
                        t1 = 0
                        mem32[t0 + st.HandleGrant.pad] = t1:32

                        t0 += st.HandleGrant.SIZE
                        movi @t1, H_CONSOLE
                        mem64[t0 + st.HandleGrant.src_handle] = t1
                        t1 = 9
                        mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                        movi @t1, typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_WAIT | typ.RIGHT_DUP | typ.RIGHT_INSPECT | typ.RIGHT_TRANSFER
                        mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                        t1 = 0
                        mem32[t0 + st.HandleGrant.flags] = t1:32
                        mem32[t0 + st.HandleGrant.pad] = t1:32

                        r_d = 5
                        addr @a0, k_in_dev_h
                        t1 = mem64[a0]
                        if t1 ~= 0 then
                            t0 += st.HandleGrant.SIZE
                            mem64[t0 + st.HandleGrant.src_handle] = t1
                            t1 = 4
                            mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                            movi @t1, typ.RIGHT_ALL
                            mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                            t1 = 0
                            mem32[t0 + st.HandleGrant.flags] = t1:32
                            mem32[t0 + st.HandleGrant.pad] = t1:32
                            r_d += 1
                        end

                        addr @a0, k_ray_gfs_cli
                        t1 = mem64[a0]
                        if t1 ~= 0 then
                            t0 += st.HandleGrant.SIZE
                            mem64[t0 + st.HandleGrant.src_handle] = t1
                            t1 = 6
                            mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                            movi @t1, typ.RIGHT_ALL
                            mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                            t1 = st.GRANT_MOVE
                            mem32[t0 + st.HandleGrant.flags] = t1:32
                            t1 = 0
                            mem32[t0 + st.HandleGrant.pad] = t1:32
                            r_d += 1
                        end

                        addr @a0, k_telem_dev_h
                        t1 = mem64[a0]
                        if t1 ~= 0 then
                            t0 += st.HandleGrant.SIZE
                            mem64[t0 + st.HandleGrant.src_handle] = t1
                            t1 = 10
                            mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                            movi @t1, typ.RIGHT_INSPECT | typ.RIGHT_DUP | typ.RIGHT_TRANSFER
                            mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                            t1 = 0
                            mem32[t0 + st.HandleGrant.flags] = t1:32
                            mem32[t0 + st.HandleGrant.pad] = t1:32
                            r_d += 1
                        end

                        addr @t0, desc_buf
                        addr @t1, grants_buf
                        mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
                        mem32[t0 + st.ProcSpawnDesc.grants_len] = r_d:32
                        t1 = 0
                        mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
                        mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
                        movi @t1, 32768
                        mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1
                        t1 = 0
                        mem64[t0 + st.ProcSpawnDesc.bootstrap_vmo] = t1
                        mem64[t0 + st.ProcSpawnDesc.exception_port] = t1
                        addr @t1, str_ray_gex
                        mem64[t0 + st.ProcSpawnDesc.name_ptr] = t1
                        t1 = 11
                        mem32[t0 + st.ProcSpawnDesc.name_len] = t1:32
                        t1 = 0
                        mem32[t0 + st.ProcSpawnDesc.pad] = t1:32

                        a0 = sc.SYS_PROC_SPAWN
                        addr @t0, k_ray_job_h
                        a1 = mem64[t0]
                        addr @t0, k_ray_img_h
                        a2 = mem64[t0]
                        addr @a3, desc_buf
                        invoke usys.u_syscall5
                        if r1 == err.OK then
                            addr @t0, k_ray_proc_h
                            mem64[t0] = r0
                            addr @t0, k_ray_sh_con
                            mem64[t0] = r_c
                            addr @t0, k_ray_gfs_cli
                            t1 = 0
                            mem64[t0] = t1                  // moved into emerald Slot 6
                            addr @t0, k_ray_proc_h
                            a0 = mem64[t0]
                            a1 = 7
                            invoke overseer_bind_proc
                            addr @a0, msg_k_ray
                            invoke con_write_verbose
                        else
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 := r_b
                            invoke usys.u_syscall5
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 := r_c
                            invoke usys.u_syscall5
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 := r_e
                            invoke usys.u_syscall5
                            addr @a0, k_ray_gfs_cli
                            invoke overseer_close_h
                            addr @a0, k_ray_ctl_h
                            invoke overseer_close_h
                            addr @a0, k_ray_job_h
                            addr @a1, k_ray_proc_h
                            invoke overseer_kill_job
                        end
                    end
                end
            .ray_done:
                // Boot TUI Stage 7 (Emerald Desktop) completion -> 100% & restore cursor cleanly!
                addr @t0, k_restarts
                t1 = mem64[t0]
                if t1 == 0 then
                    addr @t0, k_ray_proc_h
                    t1 = mem64[t0]
                    movi @a0, H_CONSOLE
                    a1 = bt.BOOT_STAGE_DESKTOP
                    if t1 ~= 0 then
                        a2 = bt.BOOT_ST_OK
                        addr @a3, tui_v_ready
                        addr @a4, tui_d_desk_ok
                    else
                        a2 = bt.BOOT_ST_SKIP
                        addr @a3, tui_v_headless
                        addr @a4, tui_d_desk_skp
                    end
                    invoke btui.update_stage
                    movi @a0, H_CONSOLE
                    a1 = 100
                    invoke btui.update_progress
                    movi @a0, H_CONSOLE
                    invoke btui.finish
                end

                // 1. Bounded child Job for shell.exe (48 MiB memory quota for 4 panes + Kahlua VM!)
                a0 = sc.SYS_JOB_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    invoke overseer_kill_all_jobs
                    goto .sup_exit
                end
                addr @t0, k_job_h
                mem64[t0] = r0

                movi @a0, 83886080                          // 80..512 MiB RAM-scaled cap for shell.exe (+ update.exe 64 MiB sapphire sandbox!)
                a1 = 3
                movi @a2, 536870912
                invoke overseer_scale_quota
                addr @t0, quota_buf
                mem64[t0 + st.JobQuotaDesc.mem_limit] = r0
                t1 = 100
                mem32[t0 + st.JobQuotaDesc.cpu_weight] = t1:32
                t1 = 96
                mem32[t0 + st.JobQuotaDesc.max_handles] = t1:32
                t1 = 0
                mem64[t0 + st.JobQuotaDesc.cpu_mask] = t1
                mem64[t0 + st.JobQuotaDesc.flags] = t1
                a0 = sc.SYS_JOB_SET_QUOTA
                addr @t0, k_job_h
                a1 = mem64[t0]
                addr @a2, quota_buf
                invoke usys.u_syscall5

                // 2. Control ChannelEnd pair: [overseer_ctl, shell_ctl]
                a0 = sc.SYS_CHAN_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 8
                a3 = 0
                addr @a4, m5_ends
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    invoke overseer_kill_all_jobs
                    goto .sup_exit
                end
                addr @t0, m5_ends
                r_b = mem64[t0 + 0]                         // overseer_ctl
                r_c = mem64[t0 + 8]                         // shell_ctl -> GRANT_MOVE to Slot 3!
                addr @t0, k_ctl_h
                mem64[t0] = r_b

                // Use pre-wired escrowed Storage Protocol v1 ChannelEnd for shell.exe Slot 7 (fallback derive_root on restart)!
                addr @t0, k_shell_gfs_cli
                t1 = 0
                mem64[t0] = t1
                addr @a0, k_stor_shell_cli_h
                a1 = mem64[a0]
                if a1 ~= 0 then
                    mem64[t0] = a1
                    mem64[a0] = t1
                else
                    addr @t0, k_storage_chan_h
                    a0 = mem64[t0]
                    if a0 ~= 0 then
                        addr @a1, k_storage_port
                        a2 = 1
                        movi @a3, typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_ENUMERATE | typ.RIGHT_INSPECT | typ.RIGHT_FLUSH
                        invoke storage.derive_root
                        if r1 == err.OK then
                            addr @t0, k_shell_gfs_cli
                            mem64[t0] = r0
                        end
                    end
                end

                // 3. Pre-wire HandleGrant[2..6]:
                //    Slot 3 = shell_ctl       (GRANT_MOVE)
                //    Slot 4 = H_CONSOLE       (GRANT_DUP)
                //    Slot 5 = ag_cli          (GRANT_MOVE, optional)
                //    Slot 6 = net_s_cli       (GRANT_MOVE, optional)
                //    Slot 7 = k_shell_gfs_cli (GRANT_MOVE, optional Storage Protocol v1 ChannelEnd)
                //    Slot 8 = k_init_lua_h    (GRANT_DUP, optional initrd init.lua RO VMO)
                addr @t0, grants_buf
                mem64[t0 + st.HandleGrant.src_handle] = r_c
                t1 = 3
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                t0 += st.HandleGrant.SIZE
                addr @a0, k_ray_sh_con
                t1 = mem64[a0]
                if t1 ~= 0 then
                    mem64[t0 + st.HandleGrant.src_handle] = t1
                    t1 = 4
                    mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                    movi @t1, typ.RIGHT_ALL
                    mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                    t1 = st.GRANT_MOVE
                    mem32[t0 + st.HandleGrant.flags] = t1:32
                    t1 = 0
                    mem32[t0 + st.HandleGrant.pad] = t1:32
                    addr @a0, k_ray_sh_con
                    mem64[a0] = t1
                else
                    movi @t1, H_CONSOLE
                    mem64[t0 + st.HandleGrant.src_handle] = t1
                    t1 = 4
                    mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                    movi @t1, typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_WAIT | typ.RIGHT_DUP | typ.RIGHT_INSPECT
                    mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                    t1 = 0                                  // dup so overseer retains H_CONSOLE!
                    mem32[t0 + st.HandleGrant.flags] = t1:32
                    mem32[t0 + st.HandleGrant.pad] = t1:32
                end

                r_d = 2
                addr @a0, k_agent_sh
                a1 = mem64[a0]
                if a1 ~= 0 then
                    t0 += st.HandleGrant.SIZE
                    mem64[t0 + st.HandleGrant.src_handle] = a1
                    t1 = 5
                    mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                    movi @t1, typ.RIGHT_ALL
                    mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                    t1 = st.GRANT_MOVE
                    mem32[t0 + st.HandleGrant.flags] = t1:32
                    t1 = 0
                    mem32[t0 + st.HandleGrant.pad] = t1:32
                    r_d += 1
                end

                addr @a0, k_net_s_cli
                a1 = mem64[a0]
                if a1 ~= 0 then
                    t0 += st.HandleGrant.SIZE
                    mem64[t0 + st.HandleGrant.src_handle] = a1
                    t1 = 6
                    mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                    movi @t1, typ.RIGHT_ALL
                    mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                    t1 = st.GRANT_MOVE
                    mem32[t0 + st.HandleGrant.flags] = t1:32
                    t1 = 0
                    mem32[t0 + st.HandleGrant.pad] = t1:32
                    r_d += 1
                end

                addr @a0, k_shell_gfs_cli
                a1 = mem64[a0]
                if a1 ~= 0 then
                    t0 += st.HandleGrant.SIZE
                    mem64[t0 + st.HandleGrant.src_handle] = a1
                    t1 = 7
                    mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                    movi @t1, typ.RIGHT_ALL
                    mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                    t1 = st.GRANT_MOVE
                    mem32[t0 + st.HandleGrant.flags] = t1:32
                    t1 = 0
                    mem32[t0 + st.HandleGrant.pad] = t1:32
                    r_d += 1
                end

                addr @a0, k_init_lua_h
                a1 = mem64[a0]
                if a1 ~= 0 then
                    t0 += st.HandleGrant.SIZE
                    mem64[t0 + st.HandleGrant.src_handle] = a1
                    t1 = 8
                    mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                    movi @t1, typ.RIGHT_READ | typ.RIGHT_MAP
                    mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                    t1 = 0                                  // GRANT_DUP (overseer retains k_init_lua_h across respawns!)
                    mem32[t0 + st.HandleGrant.flags] = t1:32
                    mem32[t0 + st.HandleGrant.pad] = t1:32
                    r_d += 1
                end

                addr @t0, desc_buf
                addr @t1, grants_buf
                mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
                mem32[t0 + st.ProcSpawnDesc.grants_len] = r_d:32
                t1 = 0
                mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
                addr @a0, k_restarts
                t1 = mem64[a0]                              // Safe-mode restart count (>=2 skips init.lua!)
                mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
                movi @t1, 32768                             // 32 KiB stack for Kahlua + mux!
                mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1
                t1 = 0
                mem64[t0 + st.ProcSpawnDesc.bootstrap_vmo] = t1
                mem64[t0 + st.ProcSpawnDesc.exception_port] = t1
                addr @t1, str_shell_gex
                mem64[t0 + st.ProcSpawnDesc.name_ptr] = t1
                t1 = 9
                mem32[t0 + st.ProcSpawnDesc.name_len] = t1:32
                t1 = 0
                mem32[t0 + st.ProcSpawnDesc.pad] = t1:32

                a0 = sc.SYS_PROC_SPAWN
                addr @t0, k_job_h
                a1 = mem64[t0]
                movi @a2, H_CHECK_IMG                       // Slot 3 = shell.exe!
                addr @a3, desc_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := r_c
                    invoke usys.u_syscall5
                    invoke overseer_kill_all_jobs
                    goto .sup_exit
                end
                addr @t0, k_proc_h
                mem64[t0] = r0
                t1 = 0
                addr @t0, k_agent_sh
                mem64[t0] = t1                              // moved into shell Slot 5
                addr @t0, k_net_s_cli
                mem64[t0] = t1                              // moved into shell Slot 6
                addr @t0, k_shell_gfs_cli
                mem64[t0] = t1                              // moved into shell Slot 7

                // Bind shell_proc (key=1) & overseer_ctl (key=2) onto overseer's single Port!
                a0 = sc.SYS_PORT_BIND
                a1 := pt_h
                addr @t0, k_proc_h
                a2 = mem64[t0]
                a3 = ipc.SIG_PROC_TERMINATED
                a4 = 1
                a5 = 0
                invoke usys.u_syscall5

                a0 = sc.SYS_PORT_BIND
                a1 := pt_h
                addr @t0, k_ctl_h
                a2 = mem64[t0]
                a3 = ipc.SIG_READABLE
                a4 = 2
                a5 = 0
                invoke usys.u_syscall5

                // Bind optional k_ray_ctl_h (key=3) so emerald.exe can request clean power off!
                addr @t0, k_ray_ctl_h
                a2 = mem64[t0]
                if a2 ~= 0 then
                    a0 = sc.SYS_PORT_BIND
                    a1 := pt_h
                    a3 = ipc.SIG_READABLE
                    a4 = 3
                    a5 = 0
                    invoke usys.u_syscall5
                end

                // --- Single-Port Supervision Event Loop ---
            .sup_loop:
                a0 = sc.SYS_PORT_WAIT
                a1 := pt_h
                addr @a2, m5_ev_buf
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .sup_loop
                end
                addr @t0, m5_ev_buf
                r_d = mem64[t0 + ipc.PortEvent.user_key]

                if r_d == 3 then
                    addr @t0, k_chan_desc
                    addr @t1, k_msg_buf
                    mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                    t1 = 248
                    mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                    t1 = 0
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                    mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                    mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32
                    a0 = sc.SYS_CHAN_RECV
                    addr @t0, k_ray_ctl_h
                    a1 = mem64[t0]
                    addr @a2, k_chan_desc
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        r_e := r0
                        movi @t1, 0xffffffff
                        r_e &= t1
                        addr @a0, k_msg_buf
                        a1 := r_e
                        addr @a2, str_verb_poff
                        invoke overseer_streq
                        if r0 ~= 0 then
                            invoke overseer_kill_all_jobs
                            addr @a0, msg_k_poff
                            addr @a1, msg_tui_poff
                            invoke log_tui_shutdown
                            goto .sup_exit
                        end
                        addr @a0, k_msg_buf
                        a1 := r_e
                        addr @a2, str_verb_reboot
                        invoke overseer_streq
                        if r0 ~= 0 then
                            invoke overseer_kill_all_jobs
                            addr @a0, msg_k_reboot
                            addr @a1, msg_tui_reboot
                            invoke log_tui_shutdown
                            a0 = sc.SYS_POWER_CONTROL
                            a1 = sc.POWER_OP_REBOOT
                            a2 = 0
                            a3 = 0
                            a4 = 0
                            a5 = 0
                            invoke usys.u_syscall5
                            goto .sup_exit
                        end
                    end
                    goto .sup_loop
                end

                if r_d == 4 then
                    invoke overseer_recover_storage
                    goto .sup_loop
                end

                if r_d == 5 then
                    invoke overseer_recover_network
                    goto .sup_loop
                end

                if r_d == 6 then
                    addr @t0, k_agent_proc_h
                    a1 = mem64[t0]
                    if a1 ~= 0 then
                        a0 = sc.SYS_PROC_FAULT_INFO
                        addr @a2, frec1_buf
                        invoke usys.u_syscall5
                        if r1 == err.OK then
                            addr @a0, k_agent_job_h
                            addr @a1, k_agent_proc_h
                            invoke overseer_kill_job
                            addr @a0, msg_k_agent_dead
                            invoke log_cstr
                        end
                    end
                    goto .sup_loop
                end

                if r_d == 7 then
                    addr @t0, k_ray_proc_h
                    a1 = mem64[t0]
                    if a1 ~= 0 then
                        a0 = sc.SYS_PROC_FAULT_INFO
                        addr @a2, frec1_buf
                        invoke usys.u_syscall5
                        if r1 == err.OK then
                            addr @a0, k_ray_ctl_h
                            invoke overseer_close_h
                            addr @a0, k_ray_job_h
                            addr @a1, k_ray_proc_h
                            invoke overseer_kill_job
                            addr @a0, msg_k_ray_dead
                            invoke log_cstr
                        end
                    end
                    goto .sup_loop
                end

                if r_d == 2 then
                    // Drain exact control verbs on overseer_ctl!
                .drain_ctl:
                    addr @t0, k_chan_desc
                    addr @t1, k_msg_buf
                    mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                    t1 = 248
                    mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                    addr @t1, k_h_rx
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                    t1 = 8
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                    t1 = 0
                    mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                    mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                    a0 = sc.SYS_CHAN_RECV
                    addr @t0, k_ctl_h
                    a1 = mem64[t0]
                    addr @a2, k_chan_desc
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        goto .sup_loop
                    end

                    // Mask low 32 bits for byte count (clamped to < buf_cap) & extract handle count!
                    r_e := r0
                    movi @t1, 0xffffffff
                    r_e &= t1
                    if r_e >u 248 then
                        r_e = 248
                    end
                    r_b := r0
                    r_b >>= 32
                    if r_b >u 8 then
                        r_b = 8
                    end

                    // NUL-terminate received verb safely inside k_msg_buf[0..127]
                    addr @t0, k_msg_buf
                    t1 = 0
                    mem8[t0 + r_e] = t1

                    // 0. Check for "spawn " (6-byte prefix) BEFORE closing received handles!
                    r_c = 0
                    if r_e >=u 6 then
                        addr @a0, k_msg_buf
                        a1 = 6
                        addr @a2, str_verb_spawn_pfx
                        invoke overseer_streq
                        r_c := r0
                    end
                    if r_c ~= 0 then
                        a0 := r_e
                        a1 := r_b
                        invoke overseer_handle_spawn
                        goto .drain_ctl
                    end

                    // For any command OTHER than "spawn ...", close ALL unexpected received handles immediately!
                    r_c = 0
                    while r_c <u r_b do
                        addr @t0, k_h_rx
                        t1 = r_c
                        t1 <<= 3
                        a1 = mem64[t0 + t1]
                        if a1 ~= 0 then
                            a0 = sc.SYS_HANDLE_CLOSE
                            invoke usys.u_syscall5
                        end
                        r_c += 1
                    end

                    // 1. Exact match "status" (6 bytes)
                    addr @a0, k_msg_buf
                    a1 := r_e
                    addr @a2, str_verb_status
                    invoke overseer_streq
                    if r0 ~= 0 then
                        // Build "overseer=ready shell=ready restarts=<R> stor_epoch=<SE> stor_prob=<SP> stor_rec=<SR> net_epoch=<NE> net_prob=<NP> net_rec=<NR>\n"
                        addr @a0, k_rep_buf
                        a1 = 0
                        addr @a2, msg_k_st_pre
                        addr @t0, k_restarts
                        a3 = mem64[t0]
                        invoke overseer_append_cstr_u64
                        r_c := r0

                        addr @a0, k_rep_buf
                        a1 := r_c
                        addr @a2, msg_k_st_stor
                        addr @t0, k_stor_epoch
                        a3 = mem64[t0]
                        invoke overseer_append_cstr_u64
                        r_c := r0

                        addr @a0, k_rep_buf
                        a1 := r_c
                        addr @a2, msg_k_st_sprob
                        addr @t0, k_stor_probation
                        a3 = mem64[t0]
                        invoke overseer_append_cstr_u64
                        r_c := r0

                        addr @a0, k_rep_buf
                        a1 := r_c
                        addr @a2, msg_k_st_srec
                        addr @t0, k_stor_recoveries
                        a3 = mem64[t0]
                        invoke overseer_append_cstr_u64
                        r_c := r0

                        addr @a0, k_rep_buf
                        a1 := r_c
                        addr @a2, msg_k_st_net
                        addr @t0, k_net_epoch
                        a3 = mem64[t0]
                        invoke overseer_append_cstr_u64
                        r_c := r0

                        addr @a0, k_rep_buf
                        a1 := r_c
                        addr @a2, msg_k_st_nprob
                        addr @t0, k_net_probation
                        a3 = mem64[t0]
                        invoke overseer_append_cstr_u64
                        r_c := r0

                        addr @a0, k_rep_buf
                        a1 := r_c
                        addr @a2, msg_k_st_nrec
                        addr @t0, k_net_recoveries
                        a3 = mem64[t0]
                        invoke overseer_append_cstr_u64
                        r_c := r0

                        addr @a1, k_rep_buf
                        t1 = 10
                        mem8[a1 + r_c] = t1
                        r_c += 1
                        t1 = 0
                        mem8[a1 + r_c] = t1
                        addr @a0, k_rep_buf
                        a1 = 0
                        a2 = 0
                        invoke overseer_send_reply
                        goto .drain_ctl
                    end

                    // 1b. "upgrade network [path]" — live 2-phase escrowed handover for network.exe
                    r_c = 0
                    if r_e >=u 15 then
                        addr @a0, k_msg_buf
                        a1 = 15
                        addr @a2, str_verb_upg_net
                        invoke overseer_streq
                        if r0 ~= 0 then
                            if r_e == 15 then
                                r_c = 1
                                a0 = 0
                                a1 = 0
                            else
                                addr @t0, k_msg_buf
                                t1 = mem8[t0 + 15]
                                if t1 == ' ' then
                                    r_c = 1
                                    a0 := t0
                                    a0 += 16
                                    a1 := r_e
                                    a1 -= 16
                                    if a1 ~= 0 then
                                        t1 = mem8[a0]
                                        if t1 == '/' then
                                            a0 += 1
                                            a1 -= 1
                                        end
                                    end
                                end
                            end
                        end
                    end
                    if r_c ~= 0 then
                        invoke overseer_upgrade_network
                        if r0 == err.OK then
                            addr @a0, k_rep_buf
                            a1 = 0
                            addr @a2, msg_k_upg_net_ok
                            addr @t0, k_net_epoch
                            a3 = mem64[t0]
                            invoke overseer_append_cstr_u64
                            r_c := r0
                            addr @a1, k_rep_buf
                            t1 = 10
                            mem8[a1 + r_c] = t1
                            r_c += 1
                            t1 = 0
                            mem8[a1 + r_c] = t1
                            addr @a0, k_rep_buf
                            a1 = 0
                            a2 = 0
                            invoke overseer_send_reply
                        else
                            addr @a0, msg_k_upg_err
                            a1 = 0
                            a2 = 0
                            invoke overseer_send_reply
                        end
                        goto .drain_ctl
                    end

                    // 1c. "upgrade storage [path]" — live 2-phase escrowed handover for storage.exe
                    r_c = 0
                    if r_e >=u 15 then
                        addr @a0, k_msg_buf
                        a1 = 15
                        addr @a2, str_verb_upg_stor
                        invoke overseer_streq
                        if r0 ~= 0 then
                            if r_e == 15 then
                                r_c = 1
                                a0 = 0
                                a1 = 0
                            else
                                addr @t0, k_msg_buf
                                t1 = mem8[t0 + 15]
                                if t1 == ' ' then
                                    r_c = 1
                                    a0 := t0
                                    a0 += 16
                                    a1 := r_e
                                    a1 -= 16
                                    if a1 ~= 0 then
                                        t1 = mem8[a0]
                                        if t1 == '/' then
                                            a0 += 1
                                            a1 -= 1
                                        end
                                    end
                                end
                            end
                        end
                    end
                    if r_c ~= 0 then
                        invoke overseer_upgrade_storage
                        if r0 == err.OK then
                            addr @a0, k_rep_buf
                            a1 = 0
                            addr @a2, msg_k_upg_stor_ok
                            addr @t0, k_stor_epoch
                            a3 = mem64[t0]
                            invoke overseer_append_cstr_u64
                            r_c := r0
                            addr @a1, k_rep_buf
                            t1 = 10
                            mem8[a1 + r_c] = t1
                            r_c += 1
                            t1 = 0
                            mem8[a1 + r_c] = t1
                            addr @a0, k_rep_buf
                            a1 = 0
                            a2 = 0
                            invoke overseer_send_reply
                        else
                            addr @a0, msg_k_upg_err
                            a1 = 0
                            a2 = 0
                            invoke overseer_send_reply
                        end
                        goto .drain_ctl
                    end

                    // 1d. "fault-kill-net" — deterministic fault injection on active network.exe
                    addr @a0, k_msg_buf
                    a1 := r_e
                    addr @a2, str_verb_fk_net
                    invoke overseer_streq
                    if r0 ~= 0 then
                        addr @t0, k_netd_proc_h
                        a1 = mem64[t0]
                        if a1 ~= 0 then
                            a0 = sc.SYS_PROC_KILL
                            invoke usys.u_syscall5
                            addr @a0, msg_k_fk_ok
                        else
                            addr @a0, msg_k_err
                        end
                        a1 = 0
                        a2 = 0
                        invoke overseer_send_reply
                        goto .drain_ctl
                    end

                    // 1e. "fault-kill-storage" — deterministic fault injection on active storage.exe
                    addr @a0, k_msg_buf
                    a1 := r_e
                    addr @a2, str_verb_fk_stor
                    invoke overseer_streq
                    if r0 ~= 0 then
                        addr @t0, k_storage_proc_h
                        a1 = mem64[t0]
                        if a1 ~= 0 then
                            a0 = sc.SYS_PROC_KILL
                            invoke usys.u_syscall5
                            addr @a0, msg_k_fk_ok
                        else
                            addr @a0, msg_k_err
                        end
                        a1 = 0
                        a2 = 0
                        invoke overseer_send_reply
                        goto .drain_ctl
                    end

                    // 2. Exact match "power off" or "halt" -> kill ALL active session Jobs & exit cleanly!
                    addr @a0, k_msg_buf
                    a1 := r_e
                    addr @a2, str_verb_poff
                    invoke overseer_streq
                    if r0 == 0 then
                        addr @a0, k_msg_buf
                        a1 := r_e
                        addr @a2, str_verb_halt
                        invoke overseer_streq
                    end
                    if r0 ~= 0 then
                        invoke overseer_kill_all_jobs
                        addr @a0, msg_k_poff
                        addr @a1, msg_tui_poff
                        invoke log_tui_shutdown
                        goto .sup_exit
                    end

                    // 2b. Exact match "reboot" -> kill ALL active session Jobs & invoke SYS_POWER_CONTROL(POWER_OP_REBOOT)!
                    addr @a0, k_msg_buf
                    a1 := r_e
                    addr @a2, str_verb_reboot
                    invoke overseer_streq
                    if r0 ~= 0 then
                        invoke overseer_kill_all_jobs
                        addr @a0, msg_k_reboot
                        addr @a1, msg_tui_reboot
                        invoke log_tui_shutdown
                        a0 = sc.SYS_POWER_CONTROL
                        a1 = sc.POWER_OP_REBOOT
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                        goto .sup_exit
                    end

                    // 3. Exact match "ask rng" -> check RNG availability (NEVER grant raw blk!)
                    addr @a0, k_msg_buf
                    a1 := r_e
                    addr @a2, str_verb_askrng
                    invoke overseer_streq
                    if r0 ~= 0 then
                        a0 = sc.SYS_DEV_OPEN
                        a1 = devt.DEV_KIND_RNG
                        a2 = 0
                        invoke usys.u_syscall5
                        if r1 == err.OK then
                            r_c := r0
                            addr @a0, msg_k_ok_rng
                            a1 := r_c
                            a2 = 0
                            invoke overseer_send_reply
                            if r0 ~= err.OK then
                                a0 = sc.SYS_HANDLE_CLOSE
                                a1 := r_c
                                invoke usys.u_syscall5
                            end
                        else
                            addr @a0, msg_k_unavail
                            a1 = 0
                            a2 = 0
                            invoke overseer_send_reply
                        end
                        goto .drain_ctl
                    end

                    // 4. Anything else -> reply "unknown\n"
                    addr @a0, msg_k_unknown
                    a1 = 0
                    a2 = 0
                    invoke overseer_send_reply
                    goto .drain_ctl
                end

                if r_d == 1 then
                    // Shell exited or crashed — inspect immutable 64B FaultRecord!
                    a0 = sc.SYS_PROC_FAULT_INFO
                    addr @t0, k_proc_h
                    a1 = mem64[t0]
                    addr @a2, frec1_buf
                    invoke usys.u_syscall5

                    // Clean up ALL session Jobs & handles before deciding exit vs respawn
                    invoke overseer_kill_all_jobs

                    addr @t0, frec1_buf
                    t1:32 = mem32[t0 + tt.FaultRecord.reason]
                    if t1:32 == tt.FAULT_NONE then
                        t1:32 = mem32[t0 + tt.FaultRecord.exit_status]
                        if t1:32 == 0 then
                            addr @a0, msg_k_clean
                            addr @a1, msg_tui_poff
                            invoke log_tui_shutdown
                            goto .sup_exit
                        end
                    end
                    addr @a0, msg_k_crash
                    invoke log_cstr
                    addr @t0, k_restarts
                    t1 = mem64[t0]
                    t1 += 1
                    mem64[t0] = t1

                    // storage.exe auto-aborts any uncommitted transactions when the crashed shell's
                    // ChannelEnd closes; .spawn_shell derives a fresh ChannelEnd cleanly!
                    goto .spawn_shell
                end
                goto .sup_loop

            .sup_exit:
                // Cleanly unmount & shut down storage.exe on system power-off so all pending frees
                // and dirty checkpoints flush durably to media before PID 1 exits!
                addr @t0, k_storage_proc_h
                a0 = mem64[t0]
                a1 = 4
                invoke overseer_unbind_proc
                addr @t0, k_storage_chan_h
                a0 = mem64[t0]
                if a0 ~= 0 then
                    addr @a1, k_storage_port
                    invoke storage.unmount_volume
                    addr @a0, k_storage_chan_h
                    invoke overseer_close_h
                end
                addr @a0, k_storage_port
                invoke overseer_close_h
                addr @a0, k_stor_ho_h
                invoke overseer_close_h
                addr @a0, k_storage_job_h
                addr @a1, k_storage_proc_h
                invoke overseer_kill_job
                addr @a0, k_stor_escrow_h
                invoke overseer_close_h
                addr @a0, k_stor_shell_escrow_h
                invoke overseer_close_h
                addr @a0, k_stor_shell_cli_h
                invoke overseer_close_h
                addr @a0, k_stor_ray_escrow_h
                invoke overseer_close_h
                addr @a0, k_stor_ray_cli_h
                invoke overseer_close_h
                addr @a0, k_stor_blob_h
                invoke overseer_close_h
            end
            ret
        end

emit mem.text
emit str.text
emit grd1.text
emit usys.text
emit btui.text
emit storage.text
end
