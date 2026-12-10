// user/shell/shell.asm — Ruby Multi-Pane Serial Multiplexer & Interactive Shell (GEX_KIND_USER, 100% PIC)
// Single non-blocking Port event loop (capacity 32, ZERO nested PORT_WAIT calls).
// Pre-wired handles granted by PID 1 overseer (user/lib/console_messages.asm):
//   Slot 0 = Self Proc, Slot 1 = Self VmSpace, Slot 2 = Bounded Session Job (16 MiB),
//   Slot 3 = overseer Control ChannelEnd (H_SHELL_OVERSEER),
//   Slot 4 = Full-Duplex Console ByteStream (H_SHELL_CONSOLE),
//   Slot 5 = Optional agent.exe ChannelEnd (H_SHELL_AGENT),
//   Slot 6 = Optional network.exe ChannelEnd (H_SHELL_NETD),
//   Slot 7 = Optional GeodeFS (GFS) root DirHandle (H_SHELL_GFS_ROOT),
//   Slot 8 = Optional initrd default init.lua RO VMO (H_SHELL_INIT_LUA).

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/ipc_types.asm" as ipc
import "l0/sys_types.asm" as st
import "l0/trap_types.asm" as tt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/mem.asm" as mem
import "user/lib/system_calls.asm" as usys
import "user/lib/helpers.asm" as uuser
import "user/lib/error_text.asm" as errt
import "user/lib/console_messages.asm" as pcon
import "user/lib/console.asm" as ucon
import "user/lib/storage.asm" as storage
import "user/lib/agent_messages.asm" as pagent
import "user/lib/network_messages.asm" as pnet
import "std/tui/vt.asm" as vt
import "std/tui/ansi.asm" as ansi
import "user/shell/panes_core.asm" as mux
import "user/shell/files.asm" as gfs
import "kahlua/kahlua_lib.asm" as klua
import "kahlua/kahlua_core.asm" as kcore

export _start

// ---- Single-Port Correlation Keys ----
KEY_CONSOLE        = 1
KEY_OVERSEER       = 2
KEY_AGENT          = 3
KEY_TIMER_DRAW     = 4
KEY_TIMER_ESC      = 5
KEY_NETD           = 6
KEY_PANE_IO_BASE   = 16
KEY_PANE_CTL_BASE  = 32
KEY_PANE_PROC_BASE = 48

RENDER_BUF_CAP     = 65536
FS_IO_BUF_CAP      = 65536
AI_TOOL_OUT_CAP    = 3800

DRAW_COALESCE_NS   = 33000000       // 33 ms (~30 FPS dirty-diff coalescing)
ESC_DISAMBIG_NS    = 25000000       // 25 ms ESC vs CSI disambiguation

region rodata, alloc, align=8
    msg_banner:     byte "\nWelcome to Ruby. Type 'help' to see commands.\n", 0
    str_nat_mcnt:   byte "pane_count", 0
    str_nat_mspl:   byte "split_pane", 0
    str_nat_up:     byte "uptime_ms", 0
    str_nat_fsls:   byte "list_files", 0
    str_nat_fsrd:   byte "read_file", 0
    str_nat_fswr:   byte "write_file", 0
    str_nat_fsrm:   byte "delete_file", 0
    str_nat_mfoc:   byte "focus_pane", 0
    str_nat_mkdir:  byte "make_folder", 0
    str_nat_ren:    byte "rename_file", 0
    str_init_lua:   byte "Settings/startup.lua", 0
    msg_safe_mode:  byte "[shell] safe mode (restarts >= 2): skipping startup.lua\n", 0
    msg_init_err:   byte "[startup.lua error] ", 0
    msg_init_fuel:  byte "[startup.lua error] script ran too long\n", 0
    msg_init_rderr: byte "[startup.lua error] could not read file\n", 0
    msg_lua_err:    byte "[lua error] ", 0
    msg_lua_fuel:   byte "[lua] script ran too long and was stopped\n", 0
    msg_brk_tc:     byte "[ai] tool: ", 0
    str_tr_id_pre:  byte "{\"id\":\"", 0
    str_tr_mid:     byte "\",\"ok\":true,\"output\":\"", 0
    str_tr_mid_f:   byte "\",\"ok\":false,\"output\":\"", 0
    str_tr_suf:     byte "\"}", 0
    str_key_id:     byte "id", 0
    str_key_name:   byte "name", 0
    str_key_pane:   byte "pane", 0
    str_key_path:   byte "path", 0
    str_key_cont:   byte "content", 0
    str_t_snap:     byte "read_pane", 0
    str_t_fls:      byte "list_files", 0
    str_t_frd:      byte "read_file", 0
    str_t_fwr:      byte "write_file", 0
    str_brk_deny:   byte "not allowed: protected or invalid path", 0
    str_brk_nogfs:  byte "no disk attached", 0
    str_brk_lserr:  byte "could not list files", 0
    str_brk_rderr:  byte "could not read file", 0
    str_brk_wrerr:  byte "could not write file", 0
    str_brk_unk:    byte "unknown tool", 0
    str_brk_userdn: byte "denied by user", 0
    str_brk_busy:   byte "approval already waiting", 0
    str_brk_nocnt:  byte "missing file content", 0
    str_brk_wr1:    byte "saved ", 0
    str_brk_wr2:    byte " bytes", 0
    msg_brk_ask1:   byte "\n[ai] Allow AI to write '", 0
    msg_brk_ask2:   byte "' (", 0
    msg_brk_ask3:   byte " bytes)? [y/N]: ", 0
    msg_yes_nl:     byte "yes\n", 0
    msg_no_nl:      byte "no\n", 0
    msg_fs_unmnt:   byte "no disk attached\n", 0
    msg_fs_empty:   byte "(empty)\n", 0
    msg_cat_usage:  byte "Usage: read <file>\n", 0
    msg_wr_usage:   byte "Usage: write <file> <text>\n", 0
    msg_rm_usage:   byte "Usage: delete <path>\n", 0
    msg_mk_usage:   byte "Usage: newfolder <path>\n", 0
    msg_rn_usage:   byte "Usage: rename <path> <new-name>\n", 0
    msg_lf_usage:   byte "Usage: run <file.lua>\n", 0
    msg_fs_ls_err:  byte "cannot list files: ", 0
    msg_fs_cat_err: byte "cannot read file: ", 0
    msg_fs_wr_err:  byte "cannot save file: ", 0
    msg_fs_rm_err:  byte "cannot delete: ", 0
    msg_fs_mk_err:  byte "cannot create folder: ", 0
    msg_fs_rn_err:  byte "cannot rename: ", 0
    msg_fs_not_emp: byte "cannot delete: folder is not empty\n", 0
    msg_fs_lf_err:  byte "cannot run script: ", 0
    msg_fs_wrote1:  byte "saved ", 0
    msg_fs_wrote2:  byte " bytes to ", 0
    msg_fs_rm_ok:   byte "deleted ", 0
    msg_fs_mk_ok:   byte "created folder ", 0
    msg_fs_rn_ok1:  byte "renamed ", 0
    msg_fs_rn_ok2:  byte " to ", 0
    str_cfg_http1:  byte "{\"mode\":\"http\",\"url\":\"", 0
    str_cfg_http2:  byte "\",\"model\":\"", 0
    str_cfg_http3:  byte "\",\"key\":\"", 0
    str_cfg_sni:    byte "\",\"sni\":\"", 0
    str_cfg_mock:   byte "{\"mode\":\"mock\"}", 0
    str_ai_redact:  byte "ai setup <redacted>", 0
    emit klua.rodata
    emit gfs.rodata
    emit errt.rodata
    emit mux.rodata
    msg_prompt:     byte "ruby> ", 0
    msg_help:       byte "Files:   list/ls [dir], read/cat <file>, write <file> <text>, cp <src> <dst>,\n"
                    byte "         delete/rm <path>, newfolder/mkdir <path>, rename/mv <old> <new>, touch <file>\n"
                    byte "Apps:    run [clock | lua | /System/Commands/<name>.exe | file.lua], open <app>, lua <code>\n"
                    byte "Panes:   panes/tmux [split right|down | list | focus <n> | close | peek <n> | off]\n"
                    byte "Network: network/ip/ifconfig <status | lookup <host> | time [ip] [port]>\n"
                    byte "AI:      ai <question | setup <url> <model> [key] | demo | stop>\n"
                    byte "System:  help/man, status/ps, uptime, uname, pwd, echo, clear, history,\n"
                    byte "         resize <cols> <rows>, random, power off/poweroff/shutdown/halt\n"
                    byte "Keys:    Ctrl-A then r/d (split), n/p (next/prev), a (AI), x (close), m (toggle)\n", 0
    msg_mux_keys:   byte "[panes] Keys: Ctrl-A r=right d=down n=next p=prev a=AI x=close m=toggle q=line\n", 0
    msg_unknown:    byte "Unknown command. Type 'help' to see commands.\n", 0
    msg_hint_pre:   byte "Did you mean '", 0
    msg_hint_suf:   byte "'?\n", 0
    msg_bs:         byte 8, 32, 8, 0
    msg_nl:         byte "\n", 0
    msg_ctrl_c:     byte "^C\n", 0
    msg_mux_off:    byte "\n[panes] returned to single-pane mode\n", 0
    msg_mux_full:   byte "[panes] maximum 8 panes open\n", 0
    msg_mux_opened: byte "[panes] opened pane ", 0
    msg_mux_vsp:    byte " (side by side)\n", 0
    msg_mux_hsp:    byte " (top and bottom)\n", 0
    msg_mux_foc:    byte "[panes] focused pane ", 0
    msg_mux_badid:  byte "[panes] invalid pane number\n", 0
    msg_mux_closed: byte "[panes] closed pane ", 0
    msg_mux_last:   byte "[panes] cannot close the last pane\n", 0
    msg_mux_exited: byte "[panes] app exited\n", 0
    msg_run_usage:  byte "Usage: run [clock | lua | /System/Commands/<name>.exe | file.lua]\n", 0
    msg_run_bltin:  byte "Built-in apps: clock, lua\n", 0
    msg_run_disk:   byte "System commands (/System/Commands/):\n", 0
    str_cmds_dir:   byte "System/Commands", 0
    str_apps_dir:   byte "Applications", 0
    msg_run_busy:   byte "[panes] another app is already starting\n", 0
    msg_run_reqerr: byte "[panes] could not send start request\n", 0
    msg_run_sp1:    byte "[panes] starting ", 0
    msg_run_sp2:    byte " in pane ", 0
    msg_run_sp3:    byte "...\n", 0
    msg_pane_hdr:   byte "[panes] pane ", 0
    msg_pane_run:   byte " running\n", 0
    msg_pane_exit:  byte " exited\n", 0
    msg_pane_fault: byte " crashed\n", 0
    msg_run_fail:   byte "[panes] could not start app\n", 0
    str_spawn_pre:  byte "start ", 0
    msg_mux_size:   byte "[panes] resized to ", 0
    msg_mux_usage:  byte "Usage: panes [split right|down | list | focus <n> | close | peek <n> | off]\n", 0
    msg_size_usage: byte "Usage: resize <cols> <rows> (20..200 x 6..64)\n", 0
    msg_ask_usage:  byte "Usage: random\n", 0
    msg_snap_hdr:   byte "--- pane ", 0
    msg_snap_hdr2:  byte " ---\n", 0
    msg_snap_end:   byte "--- end pane ---\n", 0
    msg_uptime_pre: byte "uptime: ", 0
    msg_pane_pre:   byte "pane ", 0
    msg_kind_repl:  byte " [shell] ", 0
    msg_kind_ai:    byte " [ai]    ", 0
    msg_kind_proc:  byte " [app]   ", 0
    msg_st_active:  byte "focused ", 0
    msg_st_bg:      byte "idle    ", 0
    msg_gen_pre:    byte " updates=", 0
    msg_hist_empty: byte "(history empty)\n", 0
    msg_lua_hook:   byte "[lua] ready: ", 0
    msg_ai_hook:    byte "[ai] ready: ", 0
    msg_ai_sent:    byte "[ai] question sent\n", 0
    msg_ai_pre:     byte "[ai] ", 0
    msg_ai_err:     byte "[ai error] ", 0
    msg_ai_cfg_snt: byte "[ai] setup saved\n", 0
    msg_ai_can_snt: byte "[ai] stopped\n", 0
    msg_ai_unavail: byte "[ai] helper unavailable\n", 0
    msg_ai_usage:   byte "Usage: ai <question | setup <url> <model> [key] | demo | stop>\n", 0
    msg_ai_cfg_use: byte "Usage: ai setup <url> <model> [key]\n", 0
    msg_net_unav:   byte "[network] unavailable\n", 0
    msg_net_usage:  byte "Usage: network <status | lookup <host> | time [ip] [port]>\n", 0
    msg_net_dns_u:  byte "Usage: network lookup <host>\n", 0
    msg_net_tm_u:   byte "Usage: network time [ip] [port]\n", 0
    msg_net_tx_err: byte "[network] request failed\n", 0
    str_net_lnk_up: byte "connected | mac ", 0
    str_net_lnk_dn: byte "disconnected | mac ", 0
    str_net_ip:     byte " | address ", 0
    str_net_gw:     byte " | router ", 0
    str_net_tcp:    byte " | connections ", 0
    str_net_st_err: byte "network status error: ", 0
    str_net_dns_ok: byte "lookup ", 0
    str_net_dns_er: byte "lookup failed: ", 0
    str_net_sntp_k: byte "network time: ", 0
    str_net_sntp_e: byte "network time error: ", 0
    verb_status:    byte "status", 0
    verb_poff:      byte "power off", 0
    verb_random:    byte "random", 0
    cmd_help:       byte "help", 0
    cmd_status:     byte "status", 0
    cmd_crash:      byte "crash", 0
    cmd_poff:       byte "power off", 0
    cmd_uptime:     byte "uptime", 0
    cmd_history:    byte "history", 0
    cmd_mux:        byte "panes", 0
    cmd_size:       byte "resize", 0
    cmd_ask:        byte "random", 0
    cmd_lua:        byte "lua", 0
    cmd_ai:         byte "ai", 0
    cmd_net:        byte "network", 0
    cmd_ls:         byte "list", 0
    cmd_cat:        byte "read", 0
    cmd_write:      byte "write", 0
    cmd_rm:         byte "delete", 0
    cmd_mkdir:      byte "newfolder", 0
    cmd_rename:     byte "rename", 0
    cmd_run:        byte "run", 0
    cmd_open:       byte "open", 0
    // GNU/POSIX utility aliases & built-ins
    hint_ls:        byte "ls", 0
    alias_dir:      byte "dir", 0
    hint_cat:       byte "cat", 0
    hint_rm:        byte "rm", 0
    alias_unlink:   byte "unlink", 0
    hint_mkdir:     byte "mkdir", 0
    hint_mv:        byte "mv", 0
    alias_cp:       byte "cp", 0
    alias_touch:    byte "touch", 0
    alias_echo:     byte "echo", 0
    alias_pwd:      byte "pwd", 0
    alias_clear:    byte "clear", 0
    alias_cls:      byte "cls", 0
    alias_uname:    byte "uname", 0
    alias_ps:       byte "ps", 0
    alias_man:      byte "man", 0
    alias_poweroff: byte "poweroff", 0
    alias_shutdown: byte "shutdown", 0
    alias_ifconfig: byte "ifconfig", 0
    alias_ip:       byte "ip", 0
    alias_tmux:     byte "tmux", 0
    hint_mux:       byte "mux", 0
    hint_net:       byte "net", 0
    hint_halt:      byte "halt", 0
    hint_size:      byte "size", 0
    msg_pwd:        byte "/\n", 0
    msg_clear_seq:  byte 27, "[2J", 27, "[H", 0
    msg_uname:      byte "Ruby 0.1.0 bare-metal\n", 0
    msg_cp_usage:   byte "Usage: cp <source> <dest>\n", 0
    msg_cp_ok1:     byte "copied ", 0
    msg_cp_ok2:     byte " to ", 0
    msg_tch_usage:  byte "Usage: touch <file>\n", 0
    msg_tch_ok:     byte "touched ", 0
    sub_split:      byte "split", 0
    sub_list:       byte "list", 0
    sub_focus:      byte "focus", 0
    sub_close:      byte "close", 0
    sub_snap:       byte "peek", 0
    sub_off:        byte "off", 0
    sub_on:         byte "on", 0
    sub_config:     byte "setup", 0
    sub_mock:       byte "demo", 0
    sub_cancel:     byte "stop", 0
    sub_status:     byte "status", 0
    sub_dns:        byte "lookup", 0
    sub_time:       byte "time", 0
end

region bss, write, nobits, align=16
    emit gfs.bss
    shell_restart_count:      reserve u64
    port_h:                   reserve u64
    has_agent:                reserve u64
    netd_ok:                  reserve u64
    has_gfs:                  reserve u64
    has_init_lua:             reserve u64
    confirm_pending:          reserve u64
    pending_tool_turn:        reserve u64
    pending_tool_pane:        reserve u64
    pending_tool_id_len:      reserve u64
    pending_tool_path_len:    reserve u64
    pending_tool_content_len: reserve u64
    ctrl_a_pending:           reserve u64
    esc_state:                reserve u64
    esc_timer_req:            reserve u64
    draw_timer_armed:         reserve u64
    overseer_pending:         reserve u64
    overseer_pane:            reserve u64
    cancel_seq:               reserve u64
    agent_turn_id:            reserve u64
    agent_last_ch:            reserve u64
    net_req_id:               reserve u64
    net_req_pane:             reserve u64
    pending_spawn_pane:       reserve u64
    pending_spawn_io:         reserve u64
    pending_spawn_ctl:        reserve u64

    ev_buf:                   reserve u8[8 * ipc.PortEvent.SIZE]
    rx_chunk:                 reserve u8[64]
    pane_rx_chunk:            reserve u8[128]
    chan_desc:                reserve u8[ipc.ChanMsgDesc.SIZE]
    ctl_tx_buf:               reserve u8[256]
    ctl_reply:                reserve u8[256]
    ctl_h_rx:                 reserve u64[8]
    spawn_grants:             reserve u8[2 * st.HandleGrant.SIZE]
    pair_ends:                reserve u64[2]
    fault_rec_buf:            reserve u8[tt.FaultRecord.SIZE]
    rx_handles:               reserve u64[8]
    con_ctrl_tx:              reserve u8[pcon.ConCtrlFrame.SIZE]
    con_ctrl_rx:              reserve u8[pcon.ConCtrlFrame.SIZE]
    agent_tx_buf:             reserve u8[4096]
    agent_rx_buf:             reserve u8[4096]
    tool_id_buf:              reserve u8[64]
    tool_name_buf:            reserve u8[64]
    tool_path_buf:            reserve u8[136]
    pending_tool_id:          reserve u8[64]
    pending_tool_path:        reserve u8[136]
    pending_tool_content:     reserve u8[4096]
    fs_io_buf:                reserve u8[FS_IO_BUF_CAP]
    net_tx_buf:       reserve u8[304]
    net_rx_buf:       reserve u8[256]
    tmp_buf:          reserve u8[512]
    one_byte:         reserve u8[8]
    snap_buf:         reserve u8[16384]
    render_buf:       reserve u8[RENDER_BUF_CAP]

    // 8-Pane Multiplexer backing buffers (200x64 cells + 256-line scrollback + 32-entry history)
    mux_ctx:          reserve u8[mux.MuxCtx.SIZE]
    mux_panes:        reserve u8[mux.MAX_PANES * mux.Pane.SIZE]
    mux_cells:        reserve u8[mux.MAX_PANES * mux.MAX_CELLS * 2]
    mux_scroll:       reserve u8[mux.MAX_PANES * mux.SCROLL_LINES * mux.MAX_COLS]
    mux_vts:          reserve u8[mux.MAX_PANES * vt.VtParser.SIZE]
    mux_front:        reserve u8[mux.MAX_CELLS * 2]
    mux_back:         reserve u8[mux.MAX_CELLS * 2]
    mux_lines:        reserve u8[mux.MAX_PANES * mux.LINE_CAP]
    mux_hists:        reserve u8[mux.MAX_PANES * mux.HIST_CAP * mux.LINE_CAP]
    // Kahlua Lua 5.5 VM state & output capture buffer (heap backed by 1 MiB VmObj!)
    kahlua_vm:        reserve u8[klua.KAHLUA_VM_SIZE]
    kahlua_ready:     reserve u64
    kahlua_out:       reserve u8[8192]
end

region text, exec, align=16

    // ========================================================================
    // Multiplexer Render & Pane Output Helpers (Console I/O via user/lib/console.asm)
    // ========================================================================

    // arm_draw_timer() — arms 33 ms coalescing timer if mux_mode==1 and not armed
    align 4
    arm_draw_timer:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @t0, mux_ctx
                t1:32 = mem32[t0 + mux.MuxCtx.mux_mode]
                if t1 == 0 then
                    goto .done
                end
                addr @t0, draw_timer_armed
                t1 = mem64[t0]
                if t1 ~= 0 then
                    goto .done
                end
                invoke uuser.g_clock_mono
                movi @t1, DRAW_COALESCE_NS
                r0 += t1
                a2 := r0
                a0 = sc.SYS_PORT_TIMER
                addr @t0, port_h
                a1 = mem64[t0]
                a3 = KEY_TIMER_DRAW
                a4 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, draw_timer_armed
                    t1 = 1
                    mem64[t0] = t1
                end
            .done:
            end
            ret
        end

    // flush_mux_frame() — composes & writes dirty-diff ANSI frame immediately
    align 4
    flush_mux_frame:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @t0, mux_ctx
                t1:32 = mem32[t0 + mux.MuxCtx.mux_mode]
                if t1 == 0 then
                    goto .done
                end
                t1:32 = mem32[t0 + mux.MuxCtx.dirty]
                if t1 == 0 then
                    goto .done
                end
                addr @a0, mux_ctx
                addr @a1, render_buf
                movi @a2, RENDER_BUF_CAP
                invoke mux.mux_compose_and_diff
                if r0 ~= 0 then
                    a1 := r0
                    addr @a0, render_buf
                    invoke ucon.con_write_all
                end
            .done:
            end
            ret
        end

    // pane_out_bytes(arg0=pane_id, arg1=ptr, arg2=len)
    // Feeds pane's VT500 screen; mirrors directly to H_SHELL_CONSOLE in line mode, or arms 33ms draw timer in mux mode!
    align 4
    pane_out_bytes:
        do
            let pid @ abi.s0, ptr @ abi.s1, n @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                pid = a0
                ptr = a1
                n = a2
                if n == 0 then
                    goto .done
                end
                addr @a0, mux_ctx
                a1 := pid
                a2 := ptr
                a3 := n
                invoke mux.pane_feed

                addr @t0, mux_ctx
                t1:32 = mem32[t0 + mux.MuxCtx.mux_mode]
                if t1 == 0 then
                    t1:32 = mem32[t0 + mux.MuxCtx.active_pane]
                    if pid == t1 then
                        a0 := ptr
                        a1 := n
                        invoke ucon.con_write_all
                    end
                else
                    invoke arm_draw_timer
                end
            .done:
            end
            ret
        end

    // pane_out_cstr(arg0=pane_id, arg1=cstr)
    align 4
    pane_out_cstr:
        do
            let pid @ abi.s0, s @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0
            frame save abi.lr, abi.s0, abi.s1, align 16
                pid = a0
                s = a1
                a0 := s
                invoke ucon.cstr_len
                if r0 ~= 0 then
                    a2 := r0
                    a0 := pid
                    a1 := s
                    invoke pane_out_bytes
                end
            end
            ret
        end

    // emit_prompt(arg0=pane_id)
    align 4
    emit_prompt:
        do
            let a1 @ abi.arg1
            frame save abi.lr, align 16
                addr @a1, msg_prompt
                invoke pane_out_cstr
            end
            ret
        end

    // ========================================================================
    // Formatting & Parsing Helpers (u64_to_dec & close_rx_handles via user/lib/console.asm)
    // ========================================================================

    // parse_u32(arg0=ptr, arg1=len) -> (ret0=val, ret1=consumed)
    align 4
    parse_u32:
        do
            let p @ abi.arg0, n @ abi.arg1
            let val @ abi.arg2, idx @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            val = 0
            idx = 0
            while idx <u n do
                t0 = mem8[p + idx]
                if t0 <u '0' then
                    break
                end
                if t0 >u '9' then
                    break
                end
                t1 = val
                val <<= 3
                t1 <<= 1
                val += t1
                t0 -= '0'
                val += t0
                idx += 1
            end
            r0 := val
            r1 := idx
            ret
        end

    // skip_spaces(arg0=ptr, arg1=len, arg2=pos) -> ret0=new_pos
    align 4
    skip_spaces:
        do
            let p @ abi.arg0, n @ abi.arg1, pos @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0
            while pos <u n do
                t0 = mem8[p + pos]
                if t0 ~= ' ' then
                    break
                end
                pos += 1
            end
            r0 := pos
            ret
        end

    // match_word(arg0=line, arg1=len, arg2=word_cstr) -> ret0=1 if line starts with word followed by NUL/space/end
    align 4
    match_word:
        do
            let line @ abi.arg0, n @ abi.arg1, wstr @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1, i @ abi.arg3
            i = 0
            while i <u 128 do
                t0 = mem8[wstr + i]
                if t0 == 0 then
                    // End of word: line must end or have space at i
                    if i == n then
                        r0 = 1
                        ret
                    end
                    t1 = mem8[line + i]
                    if t1 == ' ' then
                        r0 = 1
                        ret
                    end
                    r0 = 0
                    ret
                end
                if i >=u n then
                    r0 = 0
                    ret
                end
                t1 = mem8[line + i]
                if t1 ~= t0 then
                    r0 = 0
                    ret
                end
                i += 1
            end
            r0 = 0
            ret
        end

    // i32_to_dec(arg0=val_i32, arg1=dst) -> ret0=len (signed 32-bit decimal)
    align 4
    i32_to_dec:
        do
            let dst @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                dst = a1
                a0:32 := a0:32
                movi @t0, 0x80000000
                t1 = a0
                t1 &= t0
                if t1 ~= 0 then
                    t0 = '-'
                    mem8[dst] = t0
                    t0 = 0
                    t0 -= a0
                    t0:32 := t0:32
                    a0 := t0
                    a1 := dst
                    a1 += 1
                    invoke ucon.u64_to_dec
                    r0 += 1
                else
                    invoke ucon.u64_to_dec
                end
            end
            ret
        end

    // u8_to_hex2(arg0=byte_val, arg1=dst) — writes 2 lowercase hex digits
    align 4
    u8_to_hex2:
        do
            let v @ abi.arg0, dst @ abi.arg1, t0 @ abi.t0, t1 @ abi.t1
            t0 = v
            t0 >>= 4
            t0 &= 15
            if t0 <u 10 then
                t0 += '0'
            else
                t0 += 87
            end
            mem8[dst] = t0
            t1 = v
            t1 &= 15
            if t1 <u 10 then
                t1 += '0'
            else
                t1 += 87
            end
            mem8[dst + 1] = t1
            ret
        end

    // ipv4_nbo_to_str(arg0=ip_nbo_u32, arg1=dst) -> ret0=len ("A.B.C.D")
    align 4
    ipv4_nbo_to_str:
        do
            let ip @ abi.s0, dst @ abi.s1, wpos @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                ip = a0
                dst = a1
                wpos = 0

                a0 = ip
                a0 &= 255
                a1 := dst
                invoke ucon.u64_to_dec
                wpos += r0
                t0 = '.'
                mem8[dst + wpos] = t0
                wpos += 1

                a0 = ip
                a0 >>= 8
                a0 &= 255
                a1 := dst
                a1 += wpos
                invoke ucon.u64_to_dec
                wpos += r0
                t0 = '.'
                mem8[dst + wpos] = t0
                wpos += 1

                a0 = ip
                a0 >>= 16
                a0 &= 255
                a1 := dst
                a1 += wpos
                invoke ucon.u64_to_dec
                wpos += r0
                t0 = '.'
                mem8[dst + wpos] = t0
                wpos += 1

                a0 = ip
                a0 >>= 24
                a0 &= 255
                a1 := dst
                a1 += wpos
                invoke ucon.u64_to_dec
                wpos += r0
                r0 := wpos
            end
            ret
        end

    // parse_ipv4_nbo(arg0=ptr, arg1=len) -> (ret0=ip_nbo_u32, ret1=consumed or 0 on fail)
    align 4
    parse_ipv4_nbo:
        do
            let p @ abi.s0, n @ abi.s1, pos @ abi.s2, res @ abi.s3, oct @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                p = a0
                n = a1
                pos = 0
                res = 0
                oct = 0
                while oct <u 4 do
                    if pos >=u n then
                        r0 = 0
                        r1 = 0
                        goto .done
                    end
                    a0 := p
                    a0 += pos
                    a1 := n
                    a1 -= pos
                    invoke parse_u32
                    if r1 == 0 then
                        r0 = 0
                        r1 = 0
                        goto .done
                    end
                    if r0 >u 255 then
                        r0 = 0
                        r1 = 0
                        goto .done
                    end
                    if oct == 1 then
                        r0 <<= 8
                    elseif oct == 2 then
                        r0 <<= 16
                    elseif oct == 3 then
                        r0 <<= 24
                    end
                    res |= r0
                    pos += r1
                    if oct <u 3 then
                        if pos >=u n then
                            r0 = 0
                            r1 = 0
                            goto .done
                        end
                        t0 = mem8[p + pos]
                        if t0 ~= '.' then
                            r0 = 0
                            r1 = 0
                            goto .done
                        end
                        pos += 1
                    end
                    oct += 1
                end
                if pos <u n then
                    t0 = mem8[p + pos]
                    if t0 ~= ' ' then
                        r0 = 0
                        r1 = 0
                        goto .done
                    end
                end
                r0 := res
                r1 := pos
            .done:
            end
            ret
        end

    // next_token(arg0=ptr, arg1=len, arg2=pos) -> (ret0=tok_start, ret1=tok_len)
    align 4
    next_token:
        do
            let p @ abi.arg0, n @ abi.arg1, pos @ abi.arg2
            let endp @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            while pos <u n do
                t0 = mem8[p + pos]
                if t0 ~= ' ' then
                    break
                end
                pos += 1
            end
            endp = pos
            while endp <u n do
                t0 = mem8[p + endp]
                if t0 == ' ' then
                    break
                end
                endp += 1
            end
            endp -= pos
            r0 := pos
            r1 := endp
            ret
        end

    // buf_append_cstr(arg0=dst, arg1=wpos, arg2=cap, arg3=cstr) -> ret0=new_wpos
    align 4
    buf_append_cstr:
        do
            let dst @ abi.arg0, wpos @ abi.arg1, cap @ abi.arg2, s @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            t1 = 0
            while wpos <u cap do
                t0 = mem8[s + t1]
                if t0 == 0 then
                    break
                end
                mem8[dst + wpos] = t0
                wpos += 1
                t1 += 1
            end
            r0 := wpos
            ret
        end

    // buf_append_json_esc(arg0=dst, arg1=wpos, arg2=cap, arg3=src, arg4=slen) -> ret0=new_wpos
    // Escapes " -> \", \ -> \\, \n -> \n, other control/non-ASCII chars -> space (0x20)
    align 4
    buf_append_json_esc:
        do
            let dst @ abi.arg0, wpos @ abi.arg1, cap @ abi.arg2, src @ abi.arg3, slen @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1, i @ abi.arg5
            i = 0
            while i <u slen do
                t0 = mem8[src + i]
                if t0 == 34 then
                    t1 = wpos
                    t1 += 2
                    if t1 >u cap then
                        break
                    end
                    t1 = 92
                    mem8[dst + wpos] = t1
                    wpos += 1
                    t1 = 34
                    mem8[dst + wpos] = t1
                    wpos += 1
                elseif t0 == 92 then
                    t1 = wpos
                    t1 += 2
                    if t1 >u cap then
                        break
                    end
                    t1 = 92
                    mem8[dst + wpos] = t1
                    wpos += 1
                    mem8[dst + wpos] = t1
                    wpos += 1
                elseif t0 == 10 then
                    t1 = wpos
                    t1 += 2
                    if t1 >u cap then
                        break
                    end
                    t1 = 92
                    mem8[dst + wpos] = t1
                    wpos += 1
                    t1 = 'n'
                    mem8[dst + wpos] = t1
                    wpos += 1
                else
                    if wpos >=u cap then
                        break
                    end
                    if t0 <u 32 then
                        t0 = 32
                    elseif t0 >=u 127 then
                        t0 = 32
                    end
                    mem8[dst + wpos] = t0
                    wpos += 1
                end
                i += 1
            end
            r0 := wpos
            ret
        end

    // buf_eq_cstr(arg0=buf, arg1=blen, arg2=cstr) -> ret0 = 1 if exact match else 0
    align 4
    buf_eq_cstr:
        do
            let buf @ abi.arg0, blen @ abi.arg1, s @ abi.arg2
            let i @ abi.arg3, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            i = 0
            while i <u blen do
                t0 = mem8[s + i]
                if t0 == 0 then
                    r0 = 0
                    ret
                end
                t1 = mem8[buf + i]
                if t1 ~= t0 then
                    r0 = 0
                    ret
                end
                i += 1
            end
            t0 = mem8[s + i]
            if t0 == 0 then
                r0 = 1
            else
                r0 = 0
            end
            ret
        end

    // path_matches_prefix_ci(arg0=buf, arg1=blen, arg2=cstr) -> ret0 = 1 if buf equals cstr
    // or starts with "<cstr>/" (ASCII case-insensitive), else 0
    align 4
    path_matches_prefix_ci:
        do
            let buf @ abi.arg0, blen @ abi.arg1, s @ abi.arg2
            let i @ abi.arg3, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            i = 0
            while i <u blen do
                t0 = mem8[s + i]
                if t0 == 0 then
                    t1 = mem8[buf + i]
                    if t1 == '/' then
                        r0 = 1
                    else
                        r0 = 0
                    end
                    ret
                end
                t1 = mem8[buf + i]
                if t0 >=u 'A' then
                    if t0 <=u 'Z' then
                        t0 += 32
                    end
                end
                if t1 >=u 'A' then
                    if t1 <=u 'Z' then
                        t1 += 32
                    end
                end
                if t1 ~= t0 then
                    r0 = 0
                    ret
                end
                i += 1
            end
            t0 = mem8[s + i]
            if t0 == 0 then
                r0 = 1
            else
                r0 = 0
            end
            ret
        end

    // json_find_value(arg0=jptr, arg1=jlen, arg2=key_cstr) -> (ret0=val_off, ret1=found)
    // Scans JSON string tokens (skipping string interiors safely) for "<key>" : <val>,
    // returning the byte offset of <val> after optional whitespace.
    align 4
    json_find_value:
        do
            let jp @ abi.s0, jn @ abi.s1, key @ abi.s2, i @ abi.s3, s0_i @ abi.s4, s1_i @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                jp = a0
                jn = a1
                key = a2
                i = 0
                while i <u jn do
                    t0 = mem8[jp + i]
                    if t0 == 34 then
                        // Found opening quote of a JSON string token
                        i += 1
                        s0_i = i
                        while i <u jn do
                            t0 = mem8[jp + i]
                            if t0 == 92 then
                                i += 2
                            elseif t0 == 34 then
                                break
                            else
                                i += 1
                            end
                        end
                        if i >=u jn then
                            break
                        end
                        s1_i = i
                        // Check if token == key
                        a0 := jp
                        a0 += s0_i
                        a1 := s1_i
                        a1 -= s0_i
                        a2 := key
                        invoke buf_eq_cstr
                        if r0 ~= 0 then
                            // Check for optional whitespace + ':' + optional whitespace
                            a0 = s1_i
                            a0 += 1
                            while a0 <u jn do
                                t0 = mem8[jp + a0]
                                if t0 == ' ' then
                                    a0 += 1
                                elseif t0 == 9 then
                                    a0 += 1
                                elseif t0 == 10 then
                                    a0 += 1
                                elseif t0 == 13 then
                                    a0 += 1
                                else
                                    break
                                end
                            end
                            if a0 <u jn then
                                t0 = mem8[jp + a0]
                                if t0 == ':' then
                                    a0 += 1
                                    while a0 <u jn do
                                        t0 = mem8[jp + a0]
                                        if t0 == ' ' then
                                            a0 += 1
                                        elseif t0 == 9 then
                                            a0 += 1
                                        elseif t0 == 10 then
                                            a0 += 1
                                        elseif t0 == 13 then
                                            a0 += 1
                                        else
                                            break
                                        end
                                    end
                                    if a0 <u jn then
                                        r0 := a0
                                        r1 = 1
                                        goto .done
                                    end
                                end
                            end
                        end
                        i = s1_i
                        i += 1
                    else
                        i += 1
                    end
                end
                r0 = 0
                r1 = 0
            .done:
            end
            ret
        end

    // json_extract_str(arg0=jptr, arg1=jlen, arg2=key_cstr, arg3=dst, arg4=cap) -> (ret0=out_len, ret1=found)
    // Uses json_find_value for "<key>" : "<val>" and unescapes \", \\, \n, \r, \t, \/ into dst[0..cap).
    align 4
    json_extract_str:
        do
            let jp @ abi.s0, jn @ abi.s1, dst @ abi.s2, cap @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                jp = a0
                jn = a1
                dst = a3
                cap = a4
                invoke json_find_value
                if r1 == 0 then
                    r0 = 0
                    r1 = 0
                    goto .done
                end
                a0 := r0
                t0 = mem8[jp + a0]
                if t0 ~= 34 then
                    r0 = 0
                    r1 = 0
                    goto .done
                end
                // Parse & unescape string value into dst[0..cap)
                a0 += 1
                a2 = 0
                while a0 <u jn do
                    t0 = mem8[jp + a0]
                    if t0 == 34 then
                        break
                    end
                    if t0 == 92 then
                        t1 = a0
                        t1 += 1
                        if t1 >=u jn then
                            break
                        end
                        a0 = t1
                        t0 = mem8[jp + a0]
                        if t0 == 'n' then
                            t0 = 10
                        elseif t0 == 'r' then
                            t0 = 13
                        elseif t0 == 't' then
                            t0 = 9
                        end
                    end
                    if a2 <u cap then
                        mem8[dst + a2] = t0
                        a2 += 1
                    end
                    a0 += 1
                end
                r0 := a2
                r1 = 1
            .done:
            end
            ret
        end

    // is_protected_path(arg0=ptr, arg1=len) -> ret0 = 1 if invalid or protected
    // ("Settings/startup.lua", "System/Commands/*", "Applications/*", "*.exe"), else 0
    align 4
    is_protected_path:
        do
            let p @ abi.s0, n @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                p = a0
                n = a1
                invoke gfs.fs_validate_path
                if r0 == 0 then
                    r0 = 1
                    goto .done
                end
                // Hard-deny "Settings/startup.lua" (case-insensitive)
                a0 := p
                a1 := n
                addr @a2, str_init_lua
                invoke path_matches_prefix_ci
                if r0 ~= 0 then
                    r0 = 1
                    goto .done
                end
                // Hard-deny "System/Commands" or "System/Commands/..." (immutable CLI binaries)
                a0 := p
                a1 := n
                addr @a2, str_cmds_dir
                invoke path_matches_prefix_ci
                if r0 ~= 0 then
                    r0 = 1
                    goto .done
                end
                // Hard-deny "Applications" or "Applications/..." (immutable .app bundles)
                a0 := p
                a1 := n
                addr @a2, str_apps_dir
                invoke path_matches_prefix_ci
                if r0 ~= 0 then
                    r0 = 1
                    goto .done
                end
                // Hard-deny any "*.exe" executable suffix (case-insensitive)
                if n >=u 4 then
                    t1 = p
                    t1 += n
                    t1 -= 4
                    t0 = mem8[t1 + 0]
                    if t0 == '.' then
                        t0 = mem8[t1 + 1]
                        t0 |= 0x20
                        if t0 == 'e' then
                            t0 = mem8[t1 + 2]
                            t0 |= 0x20
                            if t0 == 'x' then
                                t0 = mem8[t1 + 3]
                                t0 |= 0x20
                                if t0 == 'e' then
                                    r0 = 1
                                    goto .done
                                end
                            end
                        end
                    end
                end
                r0 = 0
            .done:
            end
            ret
        end

    // send_tool_result(arg0=turn_id, arg1=id_ptr, arg2=id_len, arg3=ok_flag, arg4=out_ptr, arg5=out_len)
    align 4
    send_tool_result:
        do
            let tid @ abi.s0, idp @ abi.s1, idl @ abi.s2, okf @ abi.s3, outp @ abi.s4, outl @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                tid = a0
                idp = a1
                idl = a2
                okf = a3
                outp = a4
                outl = a5

                addr @t0, agent_tx_buf
                movi @t1, pagent.AGENT_PROTO_MAGIC
                mem32[t0 + pagent.AgentFrameHdr.magic]   = t1:32
                t1 = pagent.AGENT_MSG_TOOL_RESULT
                mem16[t0 + pagent.AgentFrameHdr.kind]    = t1
                t1 = 0
                mem16[t0 + pagent.AgentFrameHdr.flags]   = t1
                mem32[t0 + pagent.AgentFrameHdr.turn_id] = tid:32
                mem32[t0 + pagent.AgentFrameHdr.seq]     = t1:32

                addr @a0, agent_tx_buf
                a1 = pagent.AgentFrameHdr.SIZE
                movi @a2, 4094
                addr @a3, str_tr_id_pre
                invoke buf_append_cstr
                tid = r0                            // reuse tid as wpos

                addr @a0, agent_tx_buf
                a1 := tid
                movi @a2, 4094
                a3 := idp
                a4 := idl
                invoke buf_append_json_esc
                tid = r0

                addr @a0, agent_tx_buf
                a1 := tid
                movi @a2, 4094
                if okf ~= 0 then
                    addr @a3, str_tr_mid
                else
                    addr @a3, str_tr_mid_f
                end
                invoke buf_append_cstr
                tid = r0

                addr @a0, agent_tx_buf
                a1 := tid
                movi @a2, 4094
                a3 := outp
                a4 := outl
                invoke buf_append_json_esc
                tid = r0

                addr @a0, agent_tx_buf
                a1 := tid
                movi @a2, 4096
                addr @a3, str_tr_suf
                invoke buf_append_cstr
                tid = r0

                addr @t0, chan_desc
                addr @t1, agent_tx_buf
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr]   = t1
                mem32[t0 + ipc.ChanMsgDesc.bytes_len]   = tid:32
                t1 = 0
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.flags]       = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad]         = t1:32

                a0 = sc.SYS_CHAN_SEND
                movi @a1, pcon.H_SHELL_AGENT
                addr @a2, chan_desc
                invoke usys.u_syscall5
            end
            ret
        end

    // send_tool_result_cstr(arg0=turn_id, arg1=id_ptr, arg2=id_len, arg3=ok_flag, arg4=out_cstr)
    align 4
    send_tool_result_cstr:
        do
            let tid @ abi.s0, idp @ abi.s1, idl @ abi.s2, okf @ abi.s3, outc @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                tid = a0
                idp = a1
                idl = a2
                okf = a3
                outc = a4
                a0 := outc
                invoke ucon.cstr_len
                a5 := r0
                a0 := tid
                a1 := idp
                a2 := idl
                a3 := okf
                a4 := outc
                invoke send_tool_result
            end
            ret
        end

    // json_extract_id(arg0=jptr, arg1=jlen, arg2=dst, arg3=cap) -> ret0=len (fallback "t1")
    align 4
    json_extract_id:
        do
            let dst @ abi.s0, cap @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, align 16
                dst = a2
                cap = a3
                a4 := cap
                a3 := dst
                addr @a2, str_key_id
                invoke json_extract_str
                if r1 ~= 0 then
                    if r0 ~= 0 then
                        goto .done
                    end
                end
                // Fallback "t1"
                if cap >=u 2 then
                    t0 = 't'
                    mem8[dst] = t0
                    t0 = '1'
                    mem8[dst + 1] = t0
                    r0 = 2
                else
                    r0 = 0
                end
            .done:
            end
            ret
        end

    // json_extract_pane(arg0=jptr, arg1=jlen) -> ret0=pane_id (0..MAX_PANES-1, default 0)
    align 4
    json_extract_pane:
        do
            let jp @ abi.s0, jn @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, align 16
                jp = a0
                jn = a1
                addr @a2, str_key_pane
                invoke json_find_value
                if r1 ~= 0 then
                    t0 := r0
                    a0 := jp
                    a0 += t0
                    a1 := jn
                    a1 -= t0
                    invoke parse_u32
                    if r1 ~= 0 then
                        if r0 <u mux.MAX_PANES then
                            goto .done
                        end
                    end
                end
                r0 = 0
            .done:
            end
            ret
        end

    // ========================================================================
    // Child Pane Control Frames & Async Overseer / Agent IPC
    // ========================================================================

    // send_pane_ctrl(arg0=pane_id, arg1=kind, arg2=a16, arg3=b16, arg4=c32)
    align 4
    send_pane_ctrl:
        do
            let pid @ abi.s0, hctl @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                pid = a0
                t0 = pid
                movi @t1, mux.Pane.SIZE
                t0 *= t1
                addr @t1, mux_panes
                t1 += t0
                hctl = mem64[t1 + mux.Pane.h_ctl]
                if hctl == 0 then
                    goto .done
                end
                addr @t0, con_ctrl_tx
                mem32[t0 + pcon.ConCtrlFrame.kind] = a1:32
                mem16[t0 + pcon.ConCtrlFrame.a16]  = a2
                mem16[t0 + pcon.ConCtrlFrame.b16]  = a3
                mem32[t0 + pcon.ConCtrlFrame.c32]  = a4:32
                t1 = 0
                mem32[t0 + pcon.ConCtrlFrame.d32]  = t1:32

                addr @t1, chan_desc
                mem64[t1 + ipc.ChanMsgDesc.bytes_ptr]   = t0
                t0 = pcon.ConCtrlFrame.SIZE
                mem32[t1 + ipc.ChanMsgDesc.bytes_len]   = t0:32
                t0 = 0
                mem64[t1 + ipc.ChanMsgDesc.handles_ptr] = t0
                mem32[t1 + ipc.ChanMsgDesc.handles_len] = t0:32
                mem32[t1 + ipc.ChanMsgDesc.flags]       = t0:32
                mem32[t1 + ipc.ChanMsgDesc.pad]         = t0:32

                a0 = sc.SYS_CHAN_SEND
                a1 := hctl
                a2 := t1
                invoke usys.u_syscall5
            .done:
            end
            ret
        end

    // broadcast_pane_resizes() — sends ConCtrlFrame(CON_OP_RESIZE, p.cols, p.rows) to every active PANE_PROC pane
    align 4
    broadcast_pane_resizes:
        do
            let i @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                i = 0
                while i <u mux.MAX_PANES do
                    t0 = i
                    movi @t1, mux.Pane.SIZE
                    t0 *= t1
                    addr @t1, mux_panes
                    t1 += t0
                    t0:32 = mem32[t1 + mux.Pane.active]
                    if t0 ~= 0 then
                        t0:32 = mem32[t1 + mux.Pane.kind]
                        if t0 == mux.PANE_PROC then
                            t0 = mem64[t1 + mux.Pane.h_ctl]
                            if t0 ~= 0 then
                                a0 := i
                                a1 = pcon.CON_OP_RESIZE
                                a2:32 = mem32[t1 + mux.Pane.cols]
                                a3:32 = mem32[t1 + mux.Pane.rows]
                                a4 = 0
                                invoke send_pane_ctrl
                            end
                        end
                    end
                    i += 1
                end
            end
            ret
        end

    // send_overseer_verb(arg0=ptr, arg1=len, arg2=pane_id, arg3=is_halt)
    // 100% NON-BLOCKING: sends ChannelEnd message and returns to single Port event loop!
    align 4
    send_overseer_verb:
        do
            let pid @ abi.s0, is_halt @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                pid = a2
                is_halt = a3
                addr @t0, chan_desc
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr]   = a0
                mem32[t0 + ipc.ChanMsgDesc.bytes_len]   = a1:32
                t1 = 0
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.flags]       = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad]         = t1:32

                a0 = sc.SYS_CHAN_SEND
                movi @a1, pcon.H_SHELL_OVERSEER
                addr @a2, chan_desc
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, overseer_pane
                    mem64[t0] = pid
                    addr @t0, overseer_pending
                    if is_halt ~= 0 then
                        t1 = 2
                    else
                        t1 = 1
                    end
                    mem64[t0] = t1
                end
            end
            ret
        end

    // drain_overseer() — non-blocking drain of H_SHELL_OVERSEER replies
    // Handles both pending `run <name>` spawn replies (moving child_proc_h into Pane[pid])
    // and normal overseer replies (`status`, `ask rng`, `halt`).
    align 4
    drain_overseer:
        do
            let nbytes @ abi.s0, nhand @ abi.s1, spid @ abi.s2, p_ptr @ abi.s3, cproc @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
            .loop:
                addr @t0, chan_desc
                addr @t1, ctl_reply
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr]   = t1
                t1 = 240
                mem32[t0 + ipc.ChanMsgDesc.bytes_len]   = t1:32
                addr @t1, ctl_h_rx
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = 8
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags]       = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad]         = t1:32

                a0 = sc.SYS_CHAN_RECV
                movi @a1, pcon.H_SHELL_OVERSEER
                addr @a2, chan_desc
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                nbytes:32 := r0:32
                nhand = r0
                nhand >>= 32

                // IMPORTANT: Check pending_spawn_pane != -1 BEFORE closing received handles!
                addr @t0, pending_spawn_pane
                spid = mem64[t0]
                if spid >=s 0 then
                    if nbytes >=u 2 then
                        addr @t0, ctl_reply
                        t1 = mem8[t0 + 0]
                        if t1 == 'o' then
                            t1 = mem8[t0 + 1]
                            if t1 == 'k' then
                                if nhand == 1 then
                                    goto .spawn_ok
                                end
                            end
                        end
                    end

                    // Spawn failed ("err..." or hgot != 1): close any received handles,
                    // close pending_spawn_io & pending_spawn_ctl, close temp pane!
                    if nhand ~= 0 then
                        addr @a0, ctl_h_rx
                        a1 := nhand
                        invoke ucon.close_rx_handles
                    end
                    addr @t0, pending_spawn_io
                    a1 = mem64[t0]
                    t1 = 0
                    mem64[t0] = t1
                    if a1 ~= 0 then
                        a0 = sc.SYS_HANDLE_CLOSE
                        invoke usys.u_syscall5
                    end
                    addr @t0, pending_spawn_ctl
                    a1 = mem64[t0]
                    t1 = 0
                    mem64[t0] = t1
                    if a1 ~= 0 then
                        a0 = sc.SYS_HANDLE_CLOSE
                        invoke usys.u_syscall5
                    end
                    addr @t0, pending_spawn_pane
                    t1 = -1
                    mem64[t0] = t1

                    addr @a0, mux_ctx
                    a1 := spid
                    invoke mux.mux_close_pane
                    invoke broadcast_pane_resizes

                    addr @t0, mux_ctx
                    spid:32 = mem32[t0 + mux.MuxCtx.active_pane]
                    a0 := spid
                    addr @a1, msg_run_fail
                    invoke pane_out_cstr
                    t0 = spid
                    movi @t1, mux.Pane.SIZE
                    t0 *= t1
                    addr @t1, mux_panes
                    t1 += t0
                    t0:32 = mem32[t1 + mux.Pane.kind]
                    if t0 ~= mux.PANE_PROC then
                        a0 := spid
                        invoke emit_prompt
                    end
                    goto .loop

                .spawn_ok:
                    // Extract child_proc_h = ctl_h_rx[0]
                    addr @t0, ctl_h_rx
                    cproc = mem64[t0 + 0]
                    t1 = 0
                    mem64[t0 + 0] = t1

                    // Clear pending_spawn_pane = -1
                    addr @t0, pending_spawn_pane
                    t1 = -1
                    mem64[t0] = t1

                    // Safety: verify spid is still valid & active
                    if spid >=u mux.MAX_PANES then
                        goto .spawn_aborted
                    end
                    t0 = spid
                    movi @t1, mux.Pane.SIZE
                    t0 *= t1
                    addr @p_ptr, mux_panes
                    p_ptr += t0
                    t1:32 = mem32[p_ptr + mux.Pane.active]
                    if t1 == 0 then
                    .spawn_aborted:
                        if cproc ~= 0 then
                            a0 = sc.SYS_PROC_KILL
                            a1 := cproc
                            invoke usys.u_syscall5
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 := cproc
                            invoke usys.u_syscall5
                        end
                        addr @t0, pending_spawn_io
                        a1 = mem64[t0]
                        t1 = 0
                        mem64[t0] = t1
                        if a1 ~= 0 then
                            a0 = sc.SYS_HANDLE_CLOSE
                            invoke usys.u_syscall5
                        end
                        addr @t0, pending_spawn_ctl
                        a1 = mem64[t0]
                        t1 = 0
                        mem64[t0] = t1
                        if a1 ~= 0 then
                            a0 = sc.SYS_HANDLE_CLOSE
                            invoke usys.u_syscall5
                        end
                        goto .loop
                    end

                    // Populate Pane[spid]: kind=PANE_PROC, h_io, h_ctl, h_proc
                    t1 = mux.PANE_PROC
                    mem32[p_ptr + mux.Pane.kind]   = t1:32
                    addr @t0, pending_spawn_io
                    t1 = mem64[t0]
                    mem64[p_ptr + mux.Pane.h_io]   = t1
                    t1 = 0
                    mem64[t0] = t1
                    addr @t0, pending_spawn_ctl
                    t1 = mem64[t0]
                    mem64[p_ptr + mux.Pane.h_ctl]  = t1
                    t1 = 0
                    mem64[t0] = t1
                    mem64[p_ptr + mux.Pane.h_proc] = cproc
                    t1 = 0
                    mem64[p_ptr + mux.Pane.h_job]  = t1

                    // Bind all 3 handles to port_h:
                    //   h_io   -> SIG_READABLE | SIG_PEER_CLOSED, KEY_PANE_IO_BASE + spid
                    //   h_ctl  -> SIG_READABLE | SIG_PEER_CLOSED, KEY_PANE_CTL_BASE + spid
                    //   h_proc -> SIG_PROC_TERMINATED,            KEY_PANE_PROC_BASE + spid
                    a0 = sc.SYS_PORT_BIND
                    addr @t0, port_h
                    a1 = mem64[t0]
                    a2 = mem64[p_ptr + mux.Pane.h_io]
                    a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                    a4 = KEY_PANE_IO_BASE
                    a4 += spid
                    a5 = 0
                    invoke usys.u_syscall5

                    a0 = sc.SYS_PORT_BIND
                    addr @t0, port_h
                    a1 = mem64[t0]
                    a2 = mem64[p_ptr + mux.Pane.h_ctl]
                    a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                    a4 = KEY_PANE_CTL_BASE
                    a4 += spid
                    a5 = 0
                    invoke usys.u_syscall5

                    a0 = sc.SYS_PORT_BIND
                    addr @t0, port_h
                    a1 = mem64[t0]
                    a2 := cproc
                    a3 = ipc.SIG_PROC_TERMINATED
                    a4 = KEY_PANE_PROC_BASE
                    a4 += spid
                    a5 = 0
                    invoke usys.u_syscall5

                    // Focus spid
                    addr @a0, mux_ctx
                    a1 := spid
                    invoke mux.mux_focus_id

                    // Send initial ConCtrlFrame(CON_OP_RESIZE, pane.cols, pane.rows) on h_ctl
                    a0 := spid
                    a1 = pcon.CON_OP_RESIZE
                    a2:32 = mem32[p_ptr + mux.Pane.cols]
                    a3:32 = mem32[p_ptr + mux.Pane.rows]
                    a4 = 0
                    invoke send_pane_ctrl

                    // Send CON_OP_FOCUS(1) to newly focused child pane
                    a0 := spid
                    a1 = pcon.CON_OP_FOCUS
                    a2 = 0
                    a3 = 0
                    a4 = 1
                    invoke send_pane_ctrl

                    // Print "[mux] pane #<spid> running\n"
                    a0 := spid
                    addr @a1, msg_pane_hdr
                    invoke pane_out_cstr
                    addr @t0, tmp_buf
                    t1 = spid
                    t1 += '0'
                    mem8[t0] = t1
                    a0 := spid
                    addr @a1, tmp_buf
                    a2 = 1
                    invoke pane_out_bytes
                    a0 := spid
                    addr @a1, msg_pane_run
                    invoke pane_out_cstr

                    // Drain any immediate child output already queued
                    a0 := spid
                    invoke drain_child_pane_io
                    goto .loop
                end

                // Close any brokered test handles received from `ask <rng>` cleanly
                if nhand ~= 0 then
                    addr @a0, ctl_h_rx
                    a1 := nhand
                    invoke ucon.close_rx_handles
                end

                addr @t0, overseer_pane
                a0 = mem64[t0]
                addr @a1, ctl_reply
                a2 := nbytes
                invoke pane_out_bytes

                addr @t0, overseer_pending
                t1 = mem64[t0]
                if t1 == 1 then
                    t1 = 0
                    mem64[t0] = t1
                    addr @t0, overseer_pane
                    a0 = mem64[t0]
                    invoke emit_prompt
                end
                goto .loop
            .done:
            end
            ret
        end

    // drain_agent() — non-blocking drain of ALL queued H_SHELL_AGENT frames (4096 B max, closes unexpected handles!)
    align 4
    drain_agent:
        do
            let nbytes @ abi.s0, ai_pid @ abi.s1, kind @ abi.s2, id_len @ abi.s3, snap_len @ abi.s4, wpos @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(tid_s: u64, nlen_s: u64, plen_s: u64, clen_s: u64), align 16
                addr @t0, has_agent
                t1 = mem64[t0]
                if t1 == 0 then
                    goto .done
                end
            .loop:
                addr @t0, chan_desc
                addr @t1, agent_rx_buf
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr]   = t1
                movi @t1, 4096
                mem32[t0 + ipc.ChanMsgDesc.bytes_len]   = t1:32
                addr @t1, rx_handles
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = 8
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags]       = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad]         = t1:32

                a0 = sc.SYS_CHAN_RECV
                movi @a1, pcon.H_SHELL_AGENT
                addr @a2, chan_desc
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                nbytes:32 := r0:32
                a1 = r0
                a1 >>= 32
                if a1 ~= 0 then
                    addr @a0, rx_handles
                    invoke ucon.close_rx_handles
                end
                if nbytes <u pagent.AgentFrameHdr.SIZE then
                    goto .loop
                end
                addr @t0, agent_rx_buf
                t1:32 = mem32[t0 + pagent.AgentFrameHdr.magic]
                movi @a0, pagent.AGENT_PROTO_MAGIC
                if t1 ~= a0 then
                    goto .loop
                end
                nbytes -= pagent.AgentFrameHdr.SIZE
                kind = mem16[t0 + pagent.AgentFrameHdr.kind]

                if kind == pagent.AGENT_MSG_TEXT_DELTA then
                    addr @a0, mux_ctx
                    invoke mux.mux_find_or_open_ai
                    if r0 <s 0 then
                        addr @t0, mux_ctx
                        ai_pid:32 = mem32[t0 + mux.MuxCtx.active_pane]
                    else
                        ai_pid = r0
                    end
                    if nbytes ~= 0 then
                        a0 := ai_pid
                        addr @a1, agent_rx_buf
                        a1 += pagent.AgentFrameHdr.SIZE
                        a2 := nbytes
                        invoke pane_out_bytes
                        addr @t0, agent_rx_buf
                        t0 += pagent.AgentFrameHdr.SIZE
                        t0 += nbytes
                        t0 -= 1
                        t1 = mem8[t0]
                        addr @t0, agent_last_ch
                        mem64[t0] = t1
                    end
                    goto .loop
                end

                if kind == pagent.AGENT_MSG_TOOL_CALL then
                    addr @a0, mux_ctx
                    invoke mux.mux_find_or_open_ai
                    if r0 <s 0 then
                        addr @t0, mux_ctx
                        ai_pid:32 = mem32[t0 + mux.MuxCtx.active_pane]
                    else
                        ai_pid = r0
                    end
                    // Trusted Tool Broker: print proposal, parse id & name, dispatch pane.snapshot / fs.*!
                    a0 := ai_pid
                    addr @a1, msg_brk_tc
                    invoke pane_out_cstr
                    if nbytes ~= 0 then
                        a0 := ai_pid
                        addr @a1, agent_rx_buf
                        a1 += pagent.AgentFrameHdr.SIZE
                        a2 := nbytes
                        invoke pane_out_bytes
                    end
                    a0 := ai_pid
                    addr @a1, msg_nl
                    invoke pane_out_cstr
                    addr @t0, agent_last_ch
                    t1 = 10
                    mem64[t0] = t1

                    addr @t0, agent_rx_buf
                    t1:32 = mem32[t0 + pagent.AgentFrameHdr.turn_id]
                    mem64[stack + frame.tid_s] = t1

                    // Extract real "id" (fallback "t1")
                    addr @a0, agent_rx_buf
                    a0 += pagent.AgentFrameHdr.SIZE
                    a1 := nbytes
                    addr @a2, tool_id_buf
                    a3 = 48
                    invoke json_extract_id
                    id_len = r0

                    // Extract tool "name"
                    addr @a0, agent_rx_buf
                    a0 += pagent.AgentFrameHdr.SIZE
                    a1 := nbytes
                    addr @a2, str_key_name
                    addr @a3, tool_name_buf
                    a4 = 64
                    invoke json_extract_str
                    mem64[stack + frame.nlen_s] = r0
                    if r1 == 0 then
                        goto .tc_unknown
                    end

                    // ---- 1. "pane.snapshot" ----
                    addr @a0, tool_name_buf
                    a1 = mem64[stack + frame.nlen_s]
                    addr @a2, str_t_snap
                    invoke buf_eq_cstr
                    if r0 ~= 0 then
                        addr @a0, agent_rx_buf
                        a0 += pagent.AgentFrameHdr.SIZE
                        a1 := nbytes
                        invoke json_extract_pane
                        a1 := r0
                        addr @a0, mux_ctx
                        addr @a2, snap_buf
                        movi @a3, AI_TOOL_OUT_CAP
                        invoke mux.pane_snapshot
                        snap_len = r0
                        a0 = mem64[stack + frame.tid_s]
                        addr @a1, tool_id_buf
                        a2 := id_len
                        a3 = 1
                        addr @a4, snap_buf
                        a5 := snap_len
                        invoke send_tool_result
                        goto .loop
                    end

                    // ---- 2. "fs.list" ----
                    addr @a0, tool_name_buf
                    a1 = mem64[stack + frame.nlen_s]
                    addr @a2, str_t_fls
                    invoke buf_eq_cstr
                    if r0 ~= 0 then
                        addr @t0, has_gfs
                        t1 = mem64[t0]
                        if t1 == 0 then
                            a0 = mem64[stack + frame.tid_s]
                            addr @a1, tool_id_buf
                            a2 := id_len
                            a3 = 0
                            addr @a4, str_brk_nogfs
                            invoke send_tool_result_cstr
                            goto .loop
                        end
                        addr @a0, fs_io_buf
                        movi @a1, AI_TOOL_OUT_CAP
                        invoke gfs.fs_list
                        if r1 ~= err.OK then
                            a0 = mem64[stack + frame.tid_s]
                            addr @a1, tool_id_buf
                            a2 := id_len
                            a3 = 0
                            addr @a4, str_brk_lserr
                            invoke send_tool_result_cstr
                        else
                            snap_len = r0
                            a0 = mem64[stack + frame.tid_s]
                            addr @a1, tool_id_buf
                            a2 := id_len
                            a3 = 1
                            addr @a4, fs_io_buf
                            a5 := snap_len
                            invoke send_tool_result
                        end
                        goto .loop
                    end

                    // ---- 3. "fs.read" ----
                    addr @a0, tool_name_buf
                    a1 = mem64[stack + frame.nlen_s]
                    addr @a2, str_t_frd
                    invoke buf_eq_cstr
                    if r0 ~= 0 then
                        addr @a0, agent_rx_buf
                        a0 += pagent.AgentFrameHdr.SIZE
                        a1 := nbytes
                        addr @a2, str_key_path
                        addr @a3, tool_path_buf
                        a4 = 128
                        invoke json_extract_str
                        mem64[stack + frame.plen_s] = r0
                        if r1 == 0 then
                            goto .tc_deny_path
                        end
                        addr @a0, tool_path_buf
                        a1 = mem64[stack + frame.plen_s]
                        invoke is_protected_path
                        if r0 ~= 0 then
                        .tc_deny_path:
                            a0 = mem64[stack + frame.tid_s]
                            addr @a1, tool_id_buf
                            a2 := id_len
                            a3 = 0
                            addr @a4, str_brk_deny
                            invoke send_tool_result_cstr
                            goto .loop
                        end
                        addr @t0, has_gfs
                        t1 = mem64[t0]
                        if t1 == 0 then
                            a0 = mem64[stack + frame.tid_s]
                            addr @a1, tool_id_buf
                            a2 := id_len
                            a3 = 0
                            addr @a4, str_brk_nogfs
                            invoke send_tool_result_cstr
                            goto .loop
                        end
                        addr @a0, tool_path_buf
                        a1 = mem64[stack + frame.plen_s]
                        addr @a2, fs_io_buf
                        movi @a3, AI_TOOL_OUT_CAP
                        invoke gfs.fs_read
                        if r1 ~= err.OK then
                            a0 = mem64[stack + frame.tid_s]
                            addr @a1, tool_id_buf
                            a2 := id_len
                            a3 = 0
                            addr @a4, str_brk_rderr
                            invoke send_tool_result_cstr
                        else
                            snap_len = r0
                            a0 = mem64[stack + frame.tid_s]
                            addr @a1, tool_id_buf
                            a2 := id_len
                            a3 = 1
                            addr @a4, fs_io_buf
                            a5 := snap_len
                            invoke send_tool_result
                        end
                        goto .loop
                    end

                    // ---- 4. "write_file" with hard deny + interactive [y/N] gate! ----
                    addr @a0, tool_name_buf
                    a1 = mem64[stack + frame.nlen_s]
                    addr @a2, str_t_fwr
                    invoke buf_eq_cstr
                    if r0 ~= 0 then
                    .tc_do_fswrite:
                        addr @a0, agent_rx_buf
                        a0 += pagent.AgentFrameHdr.SIZE
                        a1 := nbytes
                        addr @a2, str_key_path
                        addr @a3, tool_path_buf
                        a4 = 128
                        invoke json_extract_str
                        mem64[stack + frame.plen_s] = r0
                        if r1 == 0 then
                            goto .tc_deny_path
                        end
                        // Hard security deny (WITHOUT prompting!) for invalid or protected paths
                        addr @a0, tool_path_buf
                        a1 = mem64[stack + frame.plen_s]
                        invoke is_protected_path
                        if r0 ~= 0 then
                            goto .tc_deny_path
                        end
                        addr @t0, has_gfs
                        t1 = mem64[t0]
                        if t1 == 0 then
                            a0 = mem64[stack + frame.tid_s]
                            addr @a1, tool_id_buf
                            a2 := id_len
                            a3 = 0
                            addr @a4, str_brk_nogfs
                            invoke send_tool_result_cstr
                            goto .loop
                        end
                        addr @t0, confirm_pending
                        t1 = mem64[t0]
                        if t1 ~= 0 then
                            a0 = mem64[stack + frame.tid_s]
                            addr @a1, tool_id_buf
                            a2 := id_len
                            a3 = 0
                            addr @a4, str_brk_busy
                            invoke send_tool_result_cstr
                            goto .loop
                        end
                        addr @a0, agent_rx_buf
                        a0 += pagent.AgentFrameHdr.SIZE
                        a1 := nbytes
                        addr @a2, str_key_cont
                        addr @a3, pending_tool_content
                        movi @a4, 4096
                        invoke json_extract_str
                        mem64[stack + frame.clen_s] = r0
                        if r1 == 0 then
                            a0 = mem64[stack + frame.tid_s]
                            addr @a1, tool_id_buf
                            a2 := id_len
                            a3 = 0
                            addr @a4, str_brk_nocnt
                            invoke send_tool_result_cstr
                            goto .loop
                        end

                        // Stash pending tool call & prompt user interactively!
                        addr @t0, pending_tool_turn
                        t1 = mem64[stack + frame.tid_s]
                        mem64[t0] = t1
                        addr @t0, pending_tool_pane
                        mem64[t0] = ai_pid
                        addr @t0, pending_tool_id_len
                        mem64[t0] = id_len
                        addr @a0, pending_tool_id
                        addr @a1, tool_id_buf
                        a2 := id_len
                        invoke uuser.g_memcpy
                        t1 = mem64[stack + frame.plen_s]
                        addr @t0, pending_tool_path_len
                        mem64[t0] = t1
                        addr @a0, pending_tool_path
                        addr @a1, tool_path_buf
                        a2 := t1
                        invoke uuser.g_memcpy
                        t1 = mem64[stack + frame.clen_s]
                        addr @t0, pending_tool_content_len
                        mem64[t0] = t1
                        addr @t0, confirm_pending
                        t1 = 1
                        mem64[t0] = t1

                        // Print "\n[broker] ALLOW fs.write '<path>' (<N> B)? [y/N]: "
                        a0 := ai_pid
                        addr @a1, msg_brk_ask1
                        invoke pane_out_cstr
                        a0 := ai_pid
                        addr @a1, pending_tool_path
                        a2 = mem64[stack + frame.plen_s]
                        invoke pane_out_bytes
                        a0 := ai_pid
                        addr @a1, msg_brk_ask2
                        invoke pane_out_cstr
                        a0 = mem64[stack + frame.clen_s]
                        addr @a1, tmp_buf
                        invoke ucon.u64_to_dec
                        t0 := r0
                        a0 := ai_pid
                        addr @a1, tmp_buf
                        a2 := t0
                        invoke pane_out_bytes
                        a0 := ai_pid
                        addr @a1, msg_brk_ask3
                        invoke pane_out_cstr
                        addr @t0, agent_last_ch
                        t1 = ' '
                        mem64[t0] = t1
                        goto .loop
                    end

                    // ---- 5. Unknown tool name ----
                .tc_unknown:
                    a0 = mem64[stack + frame.tid_s]
                    addr @a1, tool_id_buf
                    a2 := id_len
                    a3 = 0
                    addr @a4, str_brk_unk
                    invoke send_tool_result_cstr
                    goto .loop
                end

                if kind == pagent.AGENT_MSG_TURN_DONE then
                    addr @a0, mux_ctx
                    invoke mux.mux_find_or_open_ai
                    if r0 <s 0 then
                        addr @t0, mux_ctx
                        ai_pid:32 = mem32[t0 + mux.MuxCtx.active_pane]
                    else
                        ai_pid = r0
                    end
                    if nbytes ~= 0 then
                        a0 := ai_pid
                        addr @a1, agent_rx_buf
                        a1 += pagent.AgentFrameHdr.SIZE
                        a2 := nbytes
                        invoke pane_out_bytes
                        addr @t0, agent_rx_buf
                        t0 += pagent.AgentFrameHdr.SIZE
                        t0 += nbytes
                        t0 -= 1
                        t1 = mem8[t0]
                        addr @t0, agent_last_ch
                        mem64[t0] = t1
                    end
                    addr @t0, agent_last_ch
                    t1 = mem64[t0]
                    if t1 ~= 10 then
                        t1 = 10
                        mem64[t0] = t1
                        a0 := ai_pid
                        addr @a1, msg_nl
                        invoke pane_out_cstr
                    end
                    a0 := ai_pid
                    invoke emit_prompt
                    goto .loop
                end

                if kind == pagent.AGENT_MSG_ERROR then
                    addr @t0, mux_ctx
                    ai_pid:32 = mem32[t0 + mux.MuxCtx.active_pane]
                    addr @t0, agent_last_ch
                    t1 = mem64[t0]
                    if t1 ~= 10 then
                        a0 := ai_pid
                        addr @a1, msg_nl
                        invoke pane_out_cstr
                    end
                    a0 := ai_pid
                    addr @a1, msg_ai_err
                    invoke pane_out_cstr
                    if nbytes ~= 0 then
                        a0 := ai_pid
                        addr @a1, agent_rx_buf
                        a1 += pagent.AgentFrameHdr.SIZE
                        a2 := nbytes
                        invoke pane_out_bytes
                        addr @t0, agent_rx_buf
                        t0 += pagent.AgentFrameHdr.SIZE
                        t0 += nbytes
                        t0 -= 1
                        t1 = mem8[t0]
                        if t1 ~= 10 then
                            a0 := ai_pid
                            addr @a1, msg_nl
                            invoke pane_out_cstr
                        end
                    else
                        a0 := ai_pid
                        addr @a1, msg_nl
                        invoke pane_out_cstr
                    end
                    addr @t0, agent_last_ch
                    t1 = 10
                    mem64[t0] = t1
                    a0 := ai_pid
                    invoke emit_prompt
                    goto .loop
                end

                if kind == pagent.AGENT_MSG_CONFIG_ACK then
                    addr @t0, mux_ctx
                    ai_pid:32 = mem32[t0 + mux.MuxCtx.active_pane]
                    addr @t0, agent_last_ch
                    t1 = mem64[t0]
                    if t1 ~= 10 then
                        a0 := ai_pid
                        addr @a1, msg_nl
                        invoke pane_out_cstr
                    end
                    a0 := ai_pid
                    addr @a1, msg_ai_pre
                    invoke pane_out_cstr
                    if nbytes ~= 0 then
                        a0 := ai_pid
                        addr @a1, agent_rx_buf
                        a1 += pagent.AgentFrameHdr.SIZE
                        a2 := nbytes
                        invoke pane_out_bytes
                        addr @t0, agent_rx_buf
                        t0 += pagent.AgentFrameHdr.SIZE
                        t0 += nbytes
                        t0 -= 1
                        t1 = mem8[t0]
                        if t1 ~= 10 then
                            a0 := ai_pid
                            addr @a1, msg_nl
                            invoke pane_out_cstr
                        end
                    else
                        a0 := ai_pid
                        addr @a1, msg_nl
                        invoke pane_out_cstr
                    end
                    addr @t0, agent_last_ch
                    t1 = 10
                    mem64[t0] = t1
                    a0 := ai_pid
                    invoke emit_prompt
                    goto .loop
                end

                goto .loop
            .done:
            end
            ret
        end

    // drain_netd() — non-blocking drain of ALL queued H_SHELL_NETD replies (closes unexpected handles!)
    align 4
    drain_netd:
        do
            let nbytes @ abi.s0, pid @ abi.s1, op @ abi.s2, st @ abi.s3, wpos @ abi.s4, idx @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                addr @t0, netd_ok
                t1 = mem64[t0]
                if t1 == 0 then
                    goto .done
                end
            .loop:
                addr @t0, chan_desc
                addr @t1, net_rx_buf
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr]   = t1
                t1 = 256
                mem32[t0 + ipc.ChanMsgDesc.bytes_len]   = t1:32
                addr @t1, rx_handles
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = 8
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags]       = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad]         = t1:32

                a0 = sc.SYS_CHAN_RECV
                movi @a1, pcon.H_SHELL_NETD
                addr @a2, chan_desc
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    t0 = err.ERR_PEER_CLOSED
                    if r1 == t0 then
                        addr @t0, netd_ok
                        t1 = 0
                        mem64[t0] = t1
                    end
                    goto .done
                end
                nbytes:32 := r0:32
                a1 = r0
                a1 >>= 32
                if a1 ~= 0 then
                    addr @a0, rx_handles
                    invoke ucon.close_rx_handles
                end
                if nbytes <u pnet.NetRespHdr.SIZE then
                    goto .loop
                end
                addr @t0, net_rx_buf
                t1:32 = mem32[t0 + pnet.NetRespHdr.magic]
                movi @a0, pnet.NETD_PROTO_MAGIC
                if t1 ~= a0 then
                    goto .loop
                end

                // Pick target pane (net_req_pane if still active, else active_pane)
                addr @t0, net_req_pane
                pid = mem64[t0]
                if pid >=u mux.MAX_PANES then
                    addr @t0, mux_ctx
                    pid:32 = mem32[t0 + mux.MuxCtx.active_pane]
                else
                    t0 = pid
                    movi @t1, mux.Pane.SIZE
                    t0 *= t1
                    addr @t1, mux_panes
                    t1 += t0
                    t0:32 = mem32[t1 + mux.Pane.active]
                    if t0 == 0 then
                        addr @t0, mux_ctx
                        pid:32 = mem32[t0 + mux.MuxCtx.active_pane]
                    end
                end

                addr @t0, net_rx_buf
                op = mem16[t0 + pnet.NetRespHdr.op]
                st:32 = mem32[t0 + pnet.NetRespHdr.status]

                if op == pnet.NETD_OP_STATUS then
                    t1 = pnet.NetRespHdr.SIZE
                    t1 += pnet.NetStatusPayload.SIZE
                    if st ~= 0 then
                        goto .st_err
                    end
                    if nbytes <u t1 then
                    .st_err:
                        addr @a0, tmp_buf
                        a1 = 0
                        movi @a2, 500
                        addr @a3, str_net_st_err
                        invoke buf_append_cstr
                        wpos = r0
                        a0 := st
                        addr @a1, tmp_buf
                        a1 += wpos
                        invoke i32_to_dec
                        wpos += r0
                        addr @t0, tmp_buf
                        t1 = 10
                        mem8[t0 + wpos] = t1
                        wpos += 1
                    else
                        // Format "[net] link=up mac=XX:XX:XX:XX:XX:XX ip=A.B.C.D gw=A.B.C.D tcp=<N>\n"
                        addr @t0, net_rx_buf
                        t0 += pnet.NetRespHdr.SIZE
                        t1 = mem8[t0 + pnet.NetStatusPayload.link_up]
                        addr @a0, tmp_buf
                        a1 = 0
                        movi @a2, 500
                        if t1 ~= 0 then
                            addr @a3, str_net_lnk_up
                        else
                            addr @a3, str_net_lnk_dn
                        end
                        invoke buf_append_cstr
                        wpos = r0

                        idx = 0
                        while idx <u 6 do
                            if idx ~= 0 then
                                addr @t0, tmp_buf
                                t1 = ':'
                                mem8[t0 + wpos] = t1
                                wpos += 1
                            end
                            addr @t0, net_rx_buf
                            t0 += pnet.NetRespHdr.SIZE
                            a0 = mem8[t0 + idx]
                            addr @a1, tmp_buf
                            a1 += wpos
                            invoke u8_to_hex2
                            wpos += 2
                            idx += 1
                        end

                        addr @a0, tmp_buf
                        a1 := wpos
                        movi @a2, 500
                        addr @a3, str_net_ip
                        invoke buf_append_cstr
                        wpos = r0

                        addr @t0, net_rx_buf
                        t0 += pnet.NetRespHdr.SIZE
                        a0:32 = mem32[t0 + pnet.NetStatusPayload.local_ip]
                        addr @a1, tmp_buf
                        a1 += wpos
                        invoke ipv4_nbo_to_str
                        wpos += r0

                        addr @a0, tmp_buf
                        a1 := wpos
                        movi @a2, 500
                        addr @a3, str_net_gw
                        invoke buf_append_cstr
                        wpos = r0

                        addr @t0, net_rx_buf
                        t0 += pnet.NetRespHdr.SIZE
                        a0:32 = mem32[t0 + pnet.NetStatusPayload.gw_ip]
                        addr @a1, tmp_buf
                        a1 += wpos
                        invoke ipv4_nbo_to_str
                        wpos += r0

                        addr @a0, tmp_buf
                        a1 := wpos
                        movi @a2, 500
                        addr @a3, str_net_tcp
                        invoke buf_append_cstr
                        wpos = r0

                        addr @t0, net_rx_buf
                        t0 += pnet.NetRespHdr.SIZE
                        a0 = mem8[t0 + pnet.NetStatusPayload.active_tcp]
                        addr @a1, tmp_buf
                        a1 += wpos
                        invoke ucon.u64_to_dec
                        wpos += r0

                        addr @t0, tmp_buf
                        t1 = 10
                        mem8[t0 + wpos] = t1
                        wpos += 1
                    end
                    a0 := pid
                    addr @a1, tmp_buf
                    a2 := wpos
                    invoke pane_out_bytes
                    a0 := pid
                    invoke emit_prompt
                    goto .loop
                end

                if op == pnet.NETD_OP_DNS_A then
                    if st == 0 then
                        addr @a0, tmp_buf
                        a1 = 0
                        movi @a2, 500
                        addr @a3, str_net_dns_ok
                        invoke buf_append_cstr
                        wpos = r0
                        addr @t0, net_rx_buf
                        a0:32 = mem32[t0 + pnet.NetRespHdr.aux0]
                        addr @a1, tmp_buf
                        a1 += wpos
                        invoke ipv4_nbo_to_str
                        wpos += r0
                    else
                        addr @a0, tmp_buf
                        a1 = 0
                        movi @a2, 500
                        addr @a3, str_net_dns_er
                        invoke buf_append_cstr
                        wpos = r0
                        a0 := st
                        addr @a1, tmp_buf
                        a1 += wpos
                        invoke i32_to_dec
                        wpos += r0
                    end
                    addr @t0, tmp_buf
                    t1 = 10
                    mem8[t0 + wpos] = t1
                    wpos += 1
                    a0 := pid
                    addr @a1, tmp_buf
                    a2 := wpos
                    invoke pane_out_bytes
                    a0 := pid
                    invoke emit_prompt
                    goto .loop
                end

                if op == pnet.NETD_OP_SNTP_TIME then
                    if st == 0 then
                        addr @a0, tmp_buf
                        a1 = 0
                        movi @a2, 500
                        addr @a3, str_net_sntp_k
                        invoke buf_append_cstr
                        wpos = r0
                        addr @t0, net_rx_buf
                        a0 = mem64[t0 + pnet.NetRespHdr.aux0]
                        addr @a1, tmp_buf
                        a1 += wpos
                        invoke ucon.u64_to_dec
                        wpos += r0
                    else
                        addr @a0, tmp_buf
                        a1 = 0
                        movi @a2, 500
                        addr @a3, str_net_sntp_e
                        invoke buf_append_cstr
                        wpos = r0
                        a0 := st
                        addr @a1, tmp_buf
                        a1 += wpos
                        invoke i32_to_dec
                        wpos += r0
                    end
                    addr @t0, tmp_buf
                    t1 = 10
                    mem8[t0 + wpos] = t1
                    wpos += 1
                    a0 := pid
                    addr @a1, tmp_buf
                    a2 := wpos
                    invoke pane_out_bytes
                    a0 := pid
                    invoke emit_prompt
                    goto .loop
                end

                goto .loop
            .done:
            end
            ret
        end

    // drain_child_pane_io(arg0=pane_id)
    align 4
    drain_child_pane_io:
        do
            let pid @ abi.s0, hio @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                pid = a0
                if pid >=u mux.MAX_PANES then
                    goto .done
                end
                t0 = pid
                movi @t1, mux.Pane.SIZE
                t0 *= t1
                addr @t1, mux_panes
                t1 += t0
                hio = mem64[t1 + mux.Pane.h_io]
                if hio == 0 then
                    goto .done
                end
            .loop:
                a0 = sc.SYS_STREAM_READ
                a1 := hio
                addr @a2, pane_rx_chunk
                a3 = 128
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                if r0 == 0 then
                    goto .done
                end
                a2 := r0
                a0 := pid
                addr @a1, pane_rx_chunk
                invoke pane_out_bytes
                goto .loop
            .done:
            end
            ret
        end

    // drain_child_pane_ctl(arg0=pane_id)
    align 4
    drain_child_pane_ctl:
        do
            let pid @ abi.s0, hctl @ abi.s1, nbytes @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                pid = a0
                if pid >=u mux.MAX_PANES then
                    goto .done
                end
                t0 = pid
                movi @t1, mux.Pane.SIZE
                t0 *= t1
                addr @t1, mux_panes
                t1 += t0
                hctl = mem64[t1 + mux.Pane.h_ctl]
                if hctl == 0 then
                    goto .done
                end
            .loop:
                addr @t0, chan_desc
                addr @t1, con_ctrl_rx
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr]   = t1
                t1 = pcon.ConCtrlFrame.SIZE
                mem32[t0 + ipc.ChanMsgDesc.bytes_len]   = t1:32
                addr @t1, rx_handles
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = 8
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags]       = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad]         = t1:32

                a0 = sc.SYS_CHAN_RECV
                a1 := hctl
                addr @a2, chan_desc
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                nbytes:32 := r0:32
                a1 = r0
                a1 >>= 32
                if a1 ~= 0 then
                    addr @a0, rx_handles
                    invoke ucon.close_rx_handles
                end
                if nbytes >=u pcon.ConCtrlFrame.SIZE then
                    addr @t0, con_ctrl_rx
                    t1:32 = mem32[t0 + pcon.ConCtrlFrame.kind]
                    if t1 == pcon.CON_OP_MODE then
                        t1:32 = mem32[t0 + pcon.ConCtrlFrame.c32]
                        t0 = pid
                        movi @a0, mux.Pane.SIZE
                        t0 *= a0
                        addr @a0, mux_panes
                        a0 += t0
                        mem32[a0 + mux.Pane.con_mode] = t1:32
                    end
                end
                goto .loop
            .done:
            end
            ret
        end

    // handle_child_pane_exit(arg0=pane_id)
    // Drains final trailing bytes from h_io, inspects FaultRecord via SYS_PROC_FAULT_INFO,
    // closes h_io/h_ctl/h_proc with ZERO leaks, resets Pane[pid].kind = PANE_REPL,
    // closes pane if pane_count > 1 (focusing pane 0 + emitting prompt).
    align 4
    handle_child_pane_exit:
        do
            let pid @ abi.s0, p_ptr @ abi.s1, faulted @ abi.s2, h_io @ abi.s3, h_ctl @ abi.s4, h_proc @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(h_job_s: u64, target_pid: u64), align 16
                pid = a0
                if pid >=u mux.MAX_PANES then
                    goto .done
                end
                t0 = pid
                movi @t1, mux.Pane.SIZE
                t0 *= t1
                addr @p_ptr, mux_panes
                p_ptr += t0

                h_proc = mem64[p_ptr + mux.Pane.h_proc]
                if h_proc == 0 then
                    goto .done
                end

                // 1. Drain any final trailing bytes from Pane[pid].h_io first!
                a0 := pid
                invoke drain_child_pane_io

                // 2. Inspect FaultRecord via SYS_PROC_FAULT_INFO(h_proc, &fault_rec_buf)
                addr @a0, fault_rec_buf
                a1 = 0
                a2 = tt.FaultRecord.SIZE
                invoke uuser.g_memset

                a0 = sc.SYS_PROC_FAULT_INFO
                a1 := h_proc
                addr @a2, fault_rec_buf
                invoke usys.u_syscall5
                t0 = err.ERR_AGAIN
                if r1 == t0 then
                    goto .done
                end
                faulted = 0
                if r1 == err.OK then
                    addr @t0, fault_rec_buf
                    t1:32 = mem32[t0 + tt.FaultRecord.reason]
                    if t1 ~= tt.FAULT_NONE then
                        faulted = 1
                    end
                end

                // 3. Snapshot handles, zero Pane[pid] handles, reset kind = PANE_REPL
                h_io  = mem64[p_ptr + mux.Pane.h_io]
                h_ctl = mem64[p_ptr + mux.Pane.h_ctl]
                t0    = mem64[p_ptr + mux.Pane.h_job]
                mem64[stack + frame.h_job_s] = t0
                t1 = 0
                mem64[p_ptr + mux.Pane.h_io]   = t1
                mem64[p_ptr + mux.Pane.h_ctl]  = t1
                mem64[p_ptr + mux.Pane.h_proc] = t1
                mem64[p_ptr + mux.Pane.h_job]  = t1
                t1 = mux.PANE_REPL
                mem32[p_ptr + mux.Pane.kind]   = t1:32

                // 4. Close h_io, h_ctl, h_proc (and h_job if set) via SYS_HANDLE_CLOSE
                if h_io ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := h_io
                    invoke usys.u_syscall5
                end
                if h_ctl ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := h_ctl
                    invoke usys.u_syscall5
                end
                if h_proc ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := h_proc
                    invoke usys.u_syscall5
                end
                a1 = mem64[stack + frame.h_job_s]
                if a1 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    invoke usys.u_syscall5
                end

                // 5. Close pane if pane_count > 1 (focusing pane 0)
                addr @t0, mux_ctx
                t1:32 = mem32[t0 + mux.MuxCtx.pane_count]
                if t1 >u 1 then
                    addr @a0, mux_ctx
                    a1 := pid
                    invoke mux.mux_close_pane
                    addr @a0, mux_ctx
                    a1 = 0
                    invoke mux.mux_focus_id
                    invoke broadcast_pane_resizes
                end

                addr @t0, mux_ctx
                t1:32 = mem32[t0 + mux.MuxCtx.active_pane]
                mem64[stack + frame.target_pid] = t1

                // 6. Print "[mux] pane #<pid> exited\n" or "[mux] pane #<pid> faulted\n"
                a0 = mem64[stack + frame.target_pid]
                addr @a1, msg_pane_hdr
                invoke pane_out_cstr
                addr @t0, tmp_buf
                t1 = pid
                t1 += '0'
                mem8[t0] = t1
                a0 = mem64[stack + frame.target_pid]
                addr @a1, tmp_buf
                a2 = 1
                invoke pane_out_bytes
                a0 = mem64[stack + frame.target_pid]
                if faulted ~= 0 then
                    addr @a1, msg_pane_fault
                else
                    addr @a1, msg_pane_exit
                end
                invoke pane_out_cstr

                // 7. Emit prompt on focused REPL pane & flush TUI frame if active
                a0 = mem64[stack + frame.target_pid]
                t0 = a0
                movi @t1, mux.Pane.SIZE
                t0 *= t1
                addr @t1, mux_panes
                t1 += t0
                t0:32 = mem32[t1 + mux.Pane.kind]
                if t0 ~= mux.PANE_PROC then
                    invoke emit_prompt
                end
                invoke flush_mux_frame
            .done:
            end
            ret
        end

    // close_active_pane_action() -> ret0=closed_id or -1
    // Sends CON_OP_HANGUP, calls SYS_PROC_KILL(h_proc) / SYS_JOB_KILL(h_job),
    // closes & zeros ALL handles (h_io, h_ctl, h_proc, h_job) before mux_close_pane!
    align 4
    close_active_pane_action:
        do
            let pid @ abi.s0, p_ptr @ abi.s1, h_io @ abi.s2, h_ctl @ abi.s3, h_proc @ abi.s4, h_job @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                addr @t0, mux_ctx
                t1:32 = mem32[t0 + mux.MuxCtx.pane_count]
                if t1 <=u 1 then
                    r0 = -1
                    goto .done
                end
                pid:32 = mem32[t0 + mux.MuxCtx.active_pane]
                t0 = pid
                movi @t1, mux.Pane.SIZE
                t0 *= t1
                addr @p_ptr, mux_panes
                p_ptr += t0
                h_io   = mem64[p_ptr + mux.Pane.h_io]
                h_ctl  = mem64[p_ptr + mux.Pane.h_ctl]
                h_proc = mem64[p_ptr + mux.Pane.h_proc]
                h_job  = mem64[p_ptr + mux.Pane.h_job]

                if h_ctl ~= 0 then
                    a0 := pid
                    a1 = pcon.CON_OP_HANGUP
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    invoke send_pane_ctrl
                end
                if h_proc ~= 0 then
                    a0 = sc.SYS_PROC_KILL
                    a1 := h_proc
                    invoke usys.u_syscall5
                end
                if h_job ~= 0 then
                    a0 = sc.SYS_JOB_KILL
                    a1 := h_job
                    invoke usys.u_syscall5
                end

                // Zero all pane handles & reset kind BEFORE closing handles & pane
                t1 = 0
                mem64[p_ptr + mux.Pane.h_io]   = t1
                mem64[p_ptr + mux.Pane.h_ctl]  = t1
                mem64[p_ptr + mux.Pane.h_proc] = t1
                mem64[p_ptr + mux.Pane.h_job]  = t1
                t1 = mux.PANE_REPL
                mem32[p_ptr + mux.Pane.kind]   = t1:32

                if h_io ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := h_io
                    invoke usys.u_syscall5
                end
                if h_ctl ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := h_ctl
                    invoke usys.u_syscall5
                end
                if h_proc ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := h_proc
                    invoke usys.u_syscall5
                end
                if h_job ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := h_job
                    invoke usys.u_syscall5
                end

                addr @a0, mux_ctx
                a1 := pid
                invoke mux.mux_close_pane
                if r0 >=s 0 then
                    // Preserve closed id across broadcast_pane_resizes
                    pid = r0
                    invoke broadcast_pane_resizes
                    r0 := pid
                end
            .done:
            end
            ret
        end

    // ========================================================================
    // Kahlua Lua 5.5 Host Native Dispatcher & Live Eval + AI Agent Broker
    // ========================================================================

    // shell_kahlua_host_dispatch(a0=vm_ptr, a1=native_id, a2=nargs) -> r0=1 (or -1 on err)
    // Native IDs:
    //   100 = mux_count(), 101 = mux_split(dir), 102 = sys_uptime(),
    //   103 = fs_ls(), 104 = fs_read(path), 105 = fs_write(path, content),
    //   106 = fs_rm(path), 107 = mux_focus(id)
    align 4
    shell_kahlua_host_dispatch:
        do
            let vm @ abi.s0, nid @ abi.s1, slot @ abi.s2, nargs @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                vm = a0
                nid = a1
                nargs = a2
                // Compute result slot = vm.stack + ((vm.stack_top - nargs) << 4)
                t0:32 = mem32[vm + 136]                 // vm.stack_top
                t0 -= nargs                             // base = stack_top - nargs
                t0 <<= 4                                // * 16 (KVal.SIZE)
                slot = mem64[vm + 56]                   // vm.stack
                slot += t0

                if nid == 100 then
                    // mux_count() -> active pane count
                    addr @t0, mux_ctx
                    r0:32 = mem32[t0 + mux.MuxCtx.pane_count]
                    t0 = 2                              // KVAL_INT
                    mem32[slot + 0] = t0:32
                    t0 = 0
                    mem32[slot + 4] = t0:32
                    mem64[slot + 8] = r0
                    r0 = 1
                elseif nid == 101 then
                    // split_pane("right"|"down" or 0|1) -> new pane_id
                    a2 = 0
                    if nargs >=u 1 then
                        t0:32 = mem32[slot + 0]
                        if t0:32 == 2 then
                            a2 = mem64[slot + 8]
                        elseif t0:32 == 4 then
                            t1 = mem64[slot + 8]
                            a0 = mem64[t1 + 24]         // KStr.ptr
                            a1:32 = mem32[t1 + 16]      // KStr.len
                            if a1 >=u 1 then
                                t0 = mem8[a0]
                                if t0 == 'd' then
                                    a2 = 1
                                elseif t0 == 'h' then
                                    a2 = 1
                                end
                            end
                        end
                    end
                    addr @a0, mux_ctx
                    a1 = 0                              // PANE_REPL
                    invoke mux.mux_split
                    t0 = 2
                    mem32[slot + 0] = t0:32
                    t0 = 0
                    mem32[slot + 4] = t0:32
                    mem64[slot + 8] = r0
                    if r0 >=s 0 then
                        invoke broadcast_pane_resizes
                    end
                    r0 = 1
                elseif nid == 102 then
                    // sys_uptime() -> monotonic ms
                    invoke uuser.g_clock_mono
                    a0 := r0
                    movi @a1, 1000000
                    invoke uuser.g_udiv_u64
                    t0 = 2
                    mem32[slot + 0] = t0:32
                    t0 = 0
                    mem32[slot + 4] = t0:32
                    mem64[slot + 8] = r0
                    r0 = 1
                elseif nid == 103 then
                    // list_files([folder]) -> string or nil
                    a0 = 0
                    a1 = 0
                    if nargs >=u 1 then
                        t0:32 = mem32[slot + 0]
                        if t0:32 == 4 then
                            t1 = mem64[slot + 8]
                            a0 = mem64[t1 + 24]         // KStr.ptr
                            a1:32 = mem32[t1 + 16]      // KStr.len
                        end
                    end
                    addr @a2, fs_io_buf
                    movi @a3, FS_IO_BUF_CAP
                    invoke gfs.fs_list_dir
                    if r1 ~= err.OK then
                        goto .ret_nil
                    end
                    t0 := r0
                    a0 := vm
                    addr @a1, fs_io_buf
                    a2 := t0
                    invoke kcore.kstr_new
                    if r0 == 0 then
                        goto .ret_nil
                    end
                    t0 = 4                              // KVAL_STR
                    mem32[slot + 0] = t0:32
                    t0 = 0
                    mem32[slot + 4] = t0:32
                    mem64[slot + 8] = r0
                    r0 = 1
                elseif nid == 104 then
                    // fs_read(path) -> string or nil
                    if nargs <u 1 then
                        goto .ret_nil
                    end
                    t0:32 = mem32[slot + 0]
                    if t0:32 ~= 4 then
                        goto .ret_nil
                    end
                    t1 = mem64[slot + 8]
                    a0 = mem64[t1 + 24]                 // KStr.ptr
                    a1:32 = mem32[t1 + 16]              // KStr.len
                    addr @a2, fs_io_buf
                    movi @a3, 65536
                    invoke gfs.fs_read
                    if r1 ~= err.OK then
                        goto .ret_nil
                    end
                    t0 := r0
                    a0 := vm
                    addr @a1, fs_io_buf
                    a2 := t0
                    invoke kcore.kstr_new
                    if r0 == 0 then
                        goto .ret_nil
                    end
                    t0 = 4                              // KVAL_STR
                    mem32[slot + 0] = t0:32
                    t0 = 0
                    mem32[slot + 4] = t0:32
                    mem64[slot + 8] = r0
                    r0 = 1
                elseif nid == 105 then
                    // fs_write(path, content) -> true / false
                    if nargs <u 2 then
                        goto .ret_false
                    end
                    t0:32 = mem32[slot + 0]
                    if t0:32 ~= 4 then
                        goto .ret_false
                    end
                    t0:32 = mem32[slot + 16]
                    if t0:32 ~= 4 then
                        goto .ret_false
                    end
                    t0 = mem64[slot + 8]
                    t1 = mem64[slot + 24]
                    a0 = mem64[t0 + 24]
                    a1:32 = mem32[t0 + 16]
                    a2 = mem64[t1 + 24]
                    a3:32 = mem32[t1 + 16]
                    invoke gfs.fs_write
                    if r0 == err.OK then
                        goto .ret_true
                    else
                        goto .ret_false
                    end
                elseif nid == 106 then
                    // fs_rm(path) -> true / false
                    if nargs <u 1 then
                        goto .ret_false
                    end
                    t0:32 = mem32[slot + 0]
                    if t0:32 ~= 4 then
                        goto .ret_false
                    end
                    t0 = mem64[slot + 8]
                    a0 = mem64[t0 + 24]
                    a1:32 = mem32[t0 + 16]
                    invoke gfs.fs_rm
                    if r0 == err.OK then
                        goto .ret_true
                    else
                        goto .ret_false
                    end
                elseif nid == 107 then
                    // mux_focus(id) -> true / false
                    if nargs <u 1 then
                        goto .ret_false
                    end
                    t0:32 = mem32[slot + 0]
                    if t0:32 ~= 2 then
                        goto .ret_false
                    end
                    addr @a0, mux_ctx
                    a1 = mem64[slot + 8]
                    invoke mux.mux_focus_id
                    if r0 >=s 0 then
                        goto .ret_true
                    else
                        goto .ret_false
                    end
                elseif nid == 108 then
                    // make_folder(path) -> true / false
                    if nargs <u 1 then
                        goto .ret_false
                    end
                    t0:32 = mem32[slot + 0]
                    if t0:32 ~= 4 then
                        goto .ret_false
                    end
                    t0 = mem64[slot + 8]
                    a0 = mem64[t0 + 24]
                    a1:32 = mem32[t0 + 16]
                    invoke gfs.fs_mkdir
                    if r0 == err.OK then
                        goto .ret_true
                    else
                        goto .ret_false
                    end
                elseif nid == 109 then
                    // rename_file(path, new_name) -> true / false
                    if nargs <u 2 then
                        goto .ret_false
                    end
                    t0:32 = mem32[slot + 0]
                    if t0:32 ~= 4 then
                        goto .ret_false
                    end
                    t0:32 = mem32[slot + 16]
                    if t0:32 ~= 4 then
                        goto .ret_false
                    end
                    t0 = mem64[slot + 8]
                    t1 = mem64[slot + 24]
                    a0 = mem64[t0 + 24]
                    a1:32 = mem32[t0 + 16]
                    a2 = mem64[t1 + 24]
                    a3:32 = mem32[t1 + 16]
                    invoke gfs.fs_rename
                    if r0 == err.OK then
                        goto .ret_true
                    else
                        goto .ret_false
                    end
                else
                    r0 = -1
                    goto .done
                end
                goto .done

            .ret_nil:
                t0 = 0                                  // KVAL_NIL
                mem32[slot + 0] = t0:32
                mem32[slot + 4] = t0:32
                mem64[slot + 8] = t0
                r0 = 1
                goto .done
            .ret_true:
                t0 = 1                                  // KVAL_BOOL (aux=1 -> true!)
                mem32[slot + 0] = t0:32
                mem32[slot + 4] = t0:32
                t1 = 0
                mem64[slot + 8] = t1
                r0 = 1
                goto .done
            .ret_false:
                t0 = 1                                  // KVAL_BOOL (aux=0 -> false!)
                mem32[slot + 0] = t0:32
                t1 = 0
                mem32[slot + 4] = t1:32
                mem64[slot + 8] = t1
                r0 = 1
            .done:
            end
            ret
        end

    // shell_eval_init_lua(arg0=pane_id, arg1=src_ptr, arg2=src_len)
    // Evaluates init.lua with 200k fuel, prefixing compile/runtime errors with "[init.lua error] ".
    align 4
    shell_eval_init_lua:
        do
            let pid @ abi.s0, ptr @ abi.s1, n @ abi.s2, out_n @ abi.s3, kerr @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                pid = a0
                ptr = a1
                n = a2
                if n == 0 then
                    goto .done
                end
                addr @a0, kahlua_vm
                a1 := ptr
                a2 := n
                movi @a3, 2000000
                addr @a4, kahlua_out
                movi @a5, 8188
                invoke klua.kahlua_eval
                out_n := r0
                kerr := r1
                addr @t0, mux_ctx
                pid:32 = mem32[t0 + mux.MuxCtx.active_pane]
                if kerr == klua.KAHLUA_ERR_FUEL then
                    a0 := pid
                    addr @a1, msg_init_fuel
                    invoke pane_out_cstr
                    goto .done
                end
                if kerr ~= klua.KAHLUA_ERR_OK then
                    a0 := pid
                    addr @a1, msg_init_err
                    invoke pane_out_cstr
                end
                if out_n ~= 0 then
                    a0 := pid
                    addr @a1, kahlua_out
                    a2 := out_n
                    invoke pane_out_bytes
                    addr @t0, kahlua_out
                    t0 += out_n
                    t0 -= 1
                    t0 = mem8[t0]
                    if t0 ~= 10 then
                        a0 := pid
                        addr @a1, msg_nl
                        invoke pane_out_cstr
                    end
                elseif kerr ~= klua.KAHLUA_ERR_OK then
                    a0 := pid
                    addr @a1, msg_nl
                    invoke pane_out_cstr
                end
            .done:
            end
            ret
        end

    // shell_run_init_lua() — Boot-time Settings/startup.lua loader with Safe Mode (restarts >= 2)!
    // Priority:
    //   1. If restart_count >= 2: skip startup.lua (safe mode).
    //   2. If GFS mounted: read "Settings/startup.lua". If found -> eval & return (NEVER run fallback on error!).
    //   3. ONLY if GFS not mounted OR "Settings/startup.lua" is ERR_NOT_FOUND: if Slot 8 RO VMO present, map & eval.
    align 4
    shell_run_init_lua:
        do
            let map_va @ abi.s0, ilen @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @t0, kahlua_ready
                t0 = mem64[t0]
                if t0 == 0 then
                    goto .done
                end

                // Safe mode guard: if restarts >= 2, skip startup.lua!
                addr @t0, shell_restart_count
                t0 = mem64[t0]
                if t0 >=u 2 then
                    a0 = 0
                    addr @a1, msg_safe_mode
                    invoke pane_out_cstr
                    goto .done
                end

                // 1. Primary: persistent disk Settings/startup.lua
                addr @t0, has_gfs
                t0 = mem64[t0]
                if t0 ~= 0 then
                    addr @a0, str_init_lua
                    a1 = 20
                    addr @a2, fs_io_buf
                    movi @a3, 65536
                    invoke gfs.fs_read
                    if r1 == err.OK then
                        t0 := r0
                        a0 = 0
                        addr @a1, fs_io_buf
                        a2 := t0
                        invoke shell_eval_init_lua
                        goto .done
                    end
                    t0 = err.ERR_NOT_FOUND
                    if r1 ~= t0 then
                        a0 = 0
                        addr @a1, msg_init_rderr
                        invoke pane_out_cstr
                        goto .done
                    end
                end

                // 2. Fallback (ONLY when no GFS or GFS init.lua == ERR_NOT_FOUND): Slot 8 RO VMO
                addr @t0, has_init_lua
                t0 = mem64[t0]
                if t0 == 0 then
                    goto .done
                end
                movi @a0, pcon.H_SLOT_SELF_SPACE
                a1 = 0
                movi @a2, pcon.H_SHELL_INIT_LUA
                a3 = 0
                movi @a4, 4096
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .done
                end
                map_va = r0
                ilen = mem64[map_va + 0]
                movi @t0, 4088
                if ilen ~= 0 then
                    if ilen <=u t0 then
                        addr @a0, fs_io_buf
                        a1 := map_va
                        a1 += 8
                        a2 := ilen
                        invoke uuser.g_memcpy
                    else
                        ilen = 0
                    end
                end
                a0 = sc.SYS_VM_UNMAP
                movi @a1, pcon.H_SLOT_SELF_SPACE
                a2 := map_va
                movi @a3, 4096
                invoke usys.u_syscall5
                if ilen ~= 0 then
                    a0 = 0
                    addr @a1, fs_io_buf
                    a2 := ilen
                    invoke shell_eval_init_lua
                end
            .done:
            end
            ret
        end

    // shell_eval_kahlua(arg0=pane_id, arg1=expr_ptr, arg2=expr_len)
    align 4
    shell_eval_kahlua:
        do
            let pid @ abi.s0, ptr @ abi.s1, n @ abi.s2, out_n @ abi.s3, kerr @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                pid = a0
                ptr = a1
                n = a2
                if n == 0 then
                    goto .done
                end
                addr @t0, kahlua_ready
                t0 = mem64[t0]
                if t0 == 0 then
                    a0 := pid
                    addr @a1, msg_lua_err
                    invoke pane_out_cstr
                    goto .done
                end
                addr @a0, kahlua_vm
                a1 := ptr
                a2 := n
                movi @a3, 2000000                       // 2M instruction fuel budget!
                addr @a4, kahlua_out
                movi @a5, 8188
                invoke klua.kahlua_eval
                out_n := r0
                kerr := r1
                // Refresh pid to current active_pane in case Lua called mux_split/focus!
                addr @t0, mux_ctx
                pid:32 = mem32[t0 + mux.MuxCtx.active_pane]
                if kerr == klua.KAHLUA_ERR_FUEL then
                    a0 := pid
                    addr @a1, msg_lua_fuel
                    invoke pane_out_cstr
                    goto .done
                end
                if kerr ~= klua.KAHLUA_ERR_OK then
                    a0 := pid
                    addr @a1, msg_lua_err
                    invoke pane_out_cstr
                end
                if out_n ~= 0 then
                    a0 := pid
                    addr @a1, kahlua_out
                    a2 := out_n
                    invoke pane_out_bytes
                    // Ensure trailing newline if Kahlua output didn't end with LF
                    addr @t0, kahlua_out
                    t0 += out_n
                    t0 -= 1
                    t0 = mem8[t0]
                    if t0 ~= 10 then
                        a0 := pid
                        addr @a1, msg_nl
                        invoke pane_out_cstr
                    end
                elseif kerr ~= klua.KAHLUA_ERR_OK then
                    a0 := pid
                    addr @a1, msg_nl
                    invoke pane_out_cstr
                end
            .done:
            end
            ret
        end

    // shell_send_ai(arg0=pane_id, arg1=prompt_ptr, arg2=prompt_len)
    align 4
    shell_send_ai:
        do
            let pid @ abi.s0, ptr @ abi.s1, n @ abi.s2, ai_pid @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                pid = a0
                ptr = a1
                n = a2
                addr @a0, mux_ctx
                invoke mux.mux_find_or_open_ai
                if r0 <s 0 then
                    a0 := pid
                    addr @a1, msg_mux_full
                    invoke pane_out_cstr
                    goto .done
                end
                ai_pid = r0
                addr @t0, has_agent
                t1 = mem64[t0]
                if t1 ~= 0 then
                    // Frame AgentFrameHdr + prompt payload and send over H_SHELL_AGENT
                    movi @t0, pagent.AGENT_MAX_PAYLOAD
                    if n >u t0 then
                        n := t0
                    end
                    addr @t0, agent_tx_buf
                    movi @t1, pagent.AGENT_PROTO_MAGIC
                    mem32[t0 + pagent.AgentFrameHdr.magic] = t1:32
                    t1 = pagent.AGENT_MSG_PROMPT
                    mem16[t0 + pagent.AgentFrameHdr.kind]  = t1
                    t1 = 0
                    mem16[t0 + pagent.AgentFrameHdr.flags] = t1
                    addr @a0, agent_turn_id
                    t1 = mem64[a0]
                    t1 += 1
                    mem64[a0] = t1
                    mem32[t0 + pagent.AgentFrameHdr.turn_id] = t1:32
                    t1 = 0
                    mem32[t0 + pagent.AgentFrameHdr.seq] = t1:32

                    a0 := t0
                    a0 += pagent.AgentFrameHdr.SIZE
                    a1 := ptr
                    a2 := n
                    invoke uuser.g_memcpy

                    addr @t0, chan_desc
                    addr @t1, agent_tx_buf
                    mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                    t1 = n
                    t1 += pagent.AgentFrameHdr.SIZE
                    mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                    t1 = 0
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                    mem32[t0 + ipc.ChanMsgDesc.flags]       = t1:32
                    mem32[t0 + ipc.ChanMsgDesc.pad]         = t1:32

                    a0 = sc.SYS_CHAN_SEND
                    movi @a1, pcon.H_SHELL_AGENT
                    addr @a2, chan_desc
                    invoke usys.u_syscall5

                    a0 := ai_pid
                    addr @a1, msg_ai_sent
                    invoke pane_out_cstr
                else
                    a0 := ai_pid
                    addr @a1, msg_ai_hook
                    invoke pane_out_cstr
                    if n ~= 0 then
                        a0 := ai_pid
                        a1 := ptr
                        a2 := n
                        invoke pane_out_bytes
                    end
                    a0 := ai_pid
                    addr @a1, msg_nl
                    invoke pane_out_cstr
                end
            .done:
            end
            ret
        end

    // cmd_do_ai(arg0=pane_id, arg1=arg_ptr, arg2=arg_len)
    // Supports: `ai config <url> <model> [key]`, `ai mock`, `ai cancel`, `ai <prompt>`
    align 4
    cmd_do_ai:
        do
            let pid @ abi.s0, ap @ abi.s1, alen @ abi.s2, wpos @ abi.s3, pos @ abi.s4, tok_len @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                pid = a0
                ap = a1
                alen = a2
                if alen == 0 then
                    a0 := pid
                    addr @a1, msg_ai_usage
                    invoke pane_out_cstr
                    goto .done
                end

                // ---- 1. `ai setup <url> <model> [key]` ----
                a0 := ap
                a1 := alen
                addr @a2, sub_config
                invoke match_word
                if r0 ~= 0 then
                    // Token 1: <url>
                    a0 := ap
                    a1 := alen
                    a2 = 5
                    invoke next_token
                    if r1 == 0 then
                        a0 := pid
                        addr @a1, msg_ai_cfg_use
                        invoke pane_out_cstr
                        goto .done
                    end
                    pos = r0
                    tok_len = r1

                    // Check agent availability
                    addr @t0, has_agent
                    t1 = mem64[t0]
                    if t1 == 0 then
                        a0 := pid
                        addr @a1, msg_ai_unavail
                        invoke pane_out_cstr
                        goto .done
                    end

                    // Build AGENT_MSG_SET_CONFIG header (turn_id = 0)
                    addr @t0, agent_tx_buf
                    movi @t1, pagent.AGENT_PROTO_MAGIC
                    mem32[t0 + pagent.AgentFrameHdr.magic]   = t1:32
                    t1 = pagent.AGENT_MSG_SET_CONFIG
                    mem16[t0 + pagent.AgentFrameHdr.kind]    = t1
                    t1 = 0
                    mem16[t0 + pagent.AgentFrameHdr.flags]   = t1
                    mem32[t0 + pagent.AgentFrameHdr.turn_id] = t1:32
                    mem32[t0 + pagent.AgentFrameHdr.seq]     = t1:32

                    // {"mode":"http","url":"<url>","model":"<model>","key":"<key>"}
                    addr @a0, agent_tx_buf
                    a1 = pagent.AgentFrameHdr.SIZE
                    movi @a2, 4000
                    addr @a3, str_cfg_http1
                    invoke buf_append_cstr
                    wpos = r0

                    addr @a0, agent_tx_buf
                    a1 := wpos
                    movi @a2, 4000
                    a3 := ap
                    a3 += pos
                    a4 := tok_len
                    invoke buf_append_json_esc
                    wpos = r0

                    // Token 2: <model> (required)
                    a0 := ap
                    a1 := alen
                    a2 := pos
                    a2 += tok_len
                    invoke next_token
                    if r1 == 0 then
                        a0 := pid
                        addr @a1, msg_ai_cfg_use
                        invoke pane_out_cstr
                        goto .done
                    end
                    pos = r0
                    tok_len = r1

                    addr @a0, agent_tx_buf
                    a1 := wpos
                    movi @a2, 4000
                    addr @a3, str_cfg_http2
                    invoke buf_append_cstr
                    wpos = r0

                    addr @a0, agent_tx_buf
                    a1 := wpos
                    movi @a2, 4000
                    a3 := ap
                    a3 += pos
                    a4 := tok_len
                    invoke buf_append_json_esc
                    wpos = r0

                    // Token 3: [key] (optional)
                    addr @a0, agent_tx_buf
                    a1 := wpos
                    movi @a2, 4000
                    addr @a3, str_cfg_http3
                    invoke buf_append_cstr
                    wpos = r0

                    a0 := ap
                    a1 := alen
                    a2 := pos
                    a2 += tok_len
                    invoke next_token
                    if r1 ~= 0 then
                        pos = r0
                        tok_len = r1
                        addr @a0, agent_tx_buf
                        a1 := wpos
                        movi @a2, 4000
                        a3 := ap
                        a3 += pos
                        a4 := tok_len
                        invoke buf_append_json_esc
                        wpos = r0

                        // Token 4: [sni] (optional DNS SNI for HTTPS verification)
                        a0 := ap
                        a1 := alen
                        a2 := pos
                        a2 += tok_len
                        invoke next_token
                        if r1 ~= 0 then
                            pos = r0
                            tok_len = r1
                            addr @a0, agent_tx_buf
                            a1 := wpos
                            movi @a2, 4000
                            addr @a3, str_cfg_sni
                            invoke buf_append_cstr
                            wpos = r0
                            addr @a0, agent_tx_buf
                            a1 := wpos
                            movi @a2, 4094
                            a3 := ap
                            a3 += pos
                            a4 := tok_len
                            invoke buf_append_json_esc
                            wpos = r0
                        end
                    end

                    addr @a0, agent_tx_buf
                    a1 := wpos
                    movi @a2, 4096
                    addr @a3, str_tr_suf
                    invoke buf_append_cstr
                    wpos = r0

                    // Send AGENT_MSG_SET_CONFIG to H_SHELL_AGENT
                    addr @t0, chan_desc
                    addr @t1, agent_tx_buf
                    mem64[t0 + ipc.ChanMsgDesc.bytes_ptr]   = t1
                    mem32[t0 + ipc.ChanMsgDesc.bytes_len]   = wpos:32
                    t1 = 0
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                    mem32[t0 + ipc.ChanMsgDesc.flags]       = t1:32
                    mem32[t0 + ipc.ChanMsgDesc.pad]         = t1:32

                    a0 = sc.SYS_CHAN_SEND
                    movi @a1, pcon.H_SHELL_AGENT
                    addr @a2, chan_desc
                    invoke usys.u_syscall5

                    // Scrub key bytes from agent_tx_buf & pane input line buffer!
                    addr @a0, agent_tx_buf
                    a1 = 0
                    a2 := wpos
                    invoke uuser.g_memset
                    t0 = pid
                    movi @t1, mux.LINE_CAP
                    t0 *= t1
                    addr @a0, mux_lines
                    a0 += t0
                    a1 = 0
                    movi @a2, mux.LINE_CAP
                    invoke uuser.g_memset

                    a0 := pid
                    addr @a1, msg_ai_cfg_snt
                    invoke pane_out_cstr
                    goto .done
                end

                // ---- 2. `ai mock` ----
                a0 := ap
                a1 := alen
                addr @a2, sub_mock
                invoke match_word
                if r0 ~= 0 then
                    addr @t0, has_agent
                    t1 = mem64[t0]
                    if t1 == 0 then
                        a0 := pid
                        addr @a1, msg_ai_unavail
                        invoke pane_out_cstr
                        goto .done
                    end
                    addr @t0, agent_tx_buf
                    movi @t1, pagent.AGENT_PROTO_MAGIC
                    mem32[t0 + pagent.AgentFrameHdr.magic]   = t1:32
                    t1 = pagent.AGENT_MSG_SET_CONFIG
                    mem16[t0 + pagent.AgentFrameHdr.kind]    = t1
                    t1 = 0
                    mem16[t0 + pagent.AgentFrameHdr.flags]   = t1
                    mem32[t0 + pagent.AgentFrameHdr.turn_id] = t1:32
                    mem32[t0 + pagent.AgentFrameHdr.seq]     = t1:32

                    addr @a0, agent_tx_buf
                    a1 = pagent.AgentFrameHdr.SIZE
                    movi @a2, 4096
                    addr @a3, str_cfg_mock
                    invoke buf_append_cstr
                    wpos = r0

                    addr @t0, chan_desc
                    addr @t1, agent_tx_buf
                    mem64[t0 + ipc.ChanMsgDesc.bytes_ptr]   = t1
                    mem32[t0 + ipc.ChanMsgDesc.bytes_len]   = wpos:32
                    t1 = 0
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                    mem32[t0 + ipc.ChanMsgDesc.flags]       = t1:32
                    mem32[t0 + ipc.ChanMsgDesc.pad]         = t1:32

                    a0 = sc.SYS_CHAN_SEND
                    movi @a1, pcon.H_SHELL_AGENT
                    addr @a2, chan_desc
                    invoke usys.u_syscall5

                    a0 := pid
                    addr @a1, msg_ai_cfg_snt
                    invoke pane_out_cstr
                    goto .done
                end

                // ---- 3. `ai cancel` ----
                a0 := ap
                a1 := alen
                addr @a2, sub_cancel
                invoke match_word
                if r0 ~= 0 then
                    addr @t0, has_agent
                    t1 = mem64[t0]
                    if t1 == 0 then
                        a0 := pid
                        addr @a1, msg_ai_unavail
                        invoke pane_out_cstr
                        goto .done
                    end
                    addr @t0, agent_tx_buf
                    movi @t1, pagent.AGENT_PROTO_MAGIC
                    mem32[t0 + pagent.AgentFrameHdr.magic]   = t1:32
                    t1 = pagent.AGENT_MSG_CANCEL
                    mem16[t0 + pagent.AgentFrameHdr.kind]    = t1
                    t1 = 0
                    mem16[t0 + pagent.AgentFrameHdr.flags]   = t1
                    addr @a0, agent_turn_id
                    t1 = mem64[a0]
                    mem32[t0 + pagent.AgentFrameHdr.turn_id] = t1:32
                    t1 = 0
                    mem32[t0 + pagent.AgentFrameHdr.seq]     = t1:32

                    addr @t0, chan_desc
                    addr @t1, agent_tx_buf
                    mem64[t0 + ipc.ChanMsgDesc.bytes_ptr]   = t1
                    t1 = pagent.AgentFrameHdr.SIZE
                    mem32[t0 + ipc.ChanMsgDesc.bytes_len]   = t1:32
                    t1 = 0
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                    mem32[t0 + ipc.ChanMsgDesc.flags]       = t1:32
                    mem32[t0 + ipc.ChanMsgDesc.pad]         = t1:32

                    a0 = sc.SYS_CHAN_SEND
                    movi @a1, pcon.H_SHELL_AGENT
                    addr @a2, chan_desc
                    invoke usys.u_syscall5

                    a0 := pid
                    addr @a1, msg_ai_can_snt
                    invoke pane_out_cstr
                    goto .done
                end

                // ---- 4. `ai <prompt>` ----
                a0 := pid
                a1 := ap
                a2 := alen
                invoke shell_send_ai
            .done:
            end
            ret
        end

    // cmd_do_net(arg0=pane_id, arg1=arg_ptr, arg2=arg_len) -> ret0=suppress_prompt
    // Non-blocking netd v2 client commands: `net status`, `net dns <hostname>`, `net time [ip] [port]`
    align 4
    cmd_do_net:
        do
            let pid @ abi.s0, ap @ abi.s1, alen @ abi.s2, ip_v @ abi.s3, port_v @ abi.s4, pay_n @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                pid = a0
                ap = a1
                alen = a2

                addr @t0, netd_ok
                t1 = mem64[t0]
                if t1 == 0 then
                    a0 := pid
                    addr @a1, msg_net_unav
                    invoke pane_out_cstr
                    r0 = 0
                    goto .done
                end

                if alen == 0 then
                    a0 := pid
                    addr @a1, msg_net_usage
                    invoke pane_out_cstr
                    r0 = 0
                    goto .done
                end

                // ---- 1. `net status` ----
                a0 := ap
                a1 := alen
                addr @a2, sub_status
                invoke match_word
                if r0 ~= 0 then
                    addr @t0, net_tx_buf
                    movi @t1, pnet.NETD_PROTO_MAGIC
                    mem32[t0 + pnet.NetReqHdr.magic]   = t1:32
                    t1 = pnet.NETD_PROTO_VERSION
                    mem16[t0 + pnet.NetReqHdr.version] = t1
                    t1 = pnet.NETD_OP_STATUS
                    mem16[t0 + pnet.NetReqHdr.op]      = t1
                    addr @a0, net_req_id
                    t1 = mem64[a0]
                    t1 += 1
                    mem64[a0] = t1
                    mem32[t0 + pnet.NetReqHdr.req_id]  = t1:32
                    t1 = 0
                    mem16[t0 + pnet.NetReqHdr.port]    = t1
                    mem16[t0 + pnet.NetReqHdr.flags]   = t1
                    mem32[t0 + pnet.NetReqHdr.ipv4_be] = t1:32
                    mem32[t0 + pnet.NetReqHdr.arg0]    = t1:32
                    pay_n = pnet.NetReqHdr.SIZE
                    goto .do_send
                end

                // ---- 2. `network lookup <hostname>` ----
                a0 := ap
                a1 := alen
                addr @a2, sub_dns
                invoke match_word
                if r0 ~= 0 then
                    a0 := ap
                    a1 := alen
                    a2 = 6
                    invoke next_token
                    if r1 == 0 then
                        a0 := pid
                        addr @a1, msg_net_dns_u
                        invoke pane_out_cstr
                        r0 = 0
                        goto .done
                    end
                    if r1 >u 253 then
                        a0 := pid
                        addr @a1, msg_net_dns_u
                        invoke pane_out_cstr
                        r0 = 0
                        goto .done
                    end
                    ip_v = r0                       // token start offset
                    pay_n = r1                      // hostname length

                    addr @t0, net_tx_buf
                    movi @t1, pnet.NETD_PROTO_MAGIC
                    mem32[t0 + pnet.NetReqHdr.magic]   = t1:32
                    t1 = pnet.NETD_PROTO_VERSION
                    mem16[t0 + pnet.NetReqHdr.version] = t1
                    t1 = pnet.NETD_OP_DNS_A
                    mem16[t0 + pnet.NetReqHdr.op]      = t1
                    addr @a0, net_req_id
                    t1 = mem64[a0]
                    t1 += 1
                    mem64[a0] = t1
                    mem32[t0 + pnet.NetReqHdr.req_id]  = t1:32
                    t1 = 0
                    mem16[t0 + pnet.NetReqHdr.port]    = t1
                    mem16[t0 + pnet.NetReqHdr.flags]   = t1
                    mem32[t0 + pnet.NetReqHdr.ipv4_be] = t1:32
                    mem32[t0 + pnet.NetReqHdr.arg0]    = t1:32

                    addr @a0, net_tx_buf
                    a0 += pnet.NetReqHdr.SIZE
                    a1 := ap
                    a1 += ip_v
                    a2 := pay_n
                    invoke uuser.g_memcpy
                    pay_n += pnet.NetReqHdr.SIZE
                    goto .do_send
                end

                // ---- 3. `net time [ip] [port]` ----
                a0 := ap
                a1 := alen
                addr @a2, sub_time
                invoke match_word
                if r0 ~= 0 then
                    ip_v = 0
                    port_v = 0
                    a0 := ap
                    a1 := alen
                    a2 = 4
                    invoke skip_spaces
                    if r0 <u alen then
                        // Parse optional IPv4 dotted quad
                        pay_n = r0
                        a0 := ap
                        a0 += pay_n
                        a1 := alen
                        a1 -= pay_n
                        invoke parse_ipv4_nbo
                        if r1 == 0 then
                            a0 := pid
                            addr @a1, msg_net_tm_u
                            invoke pane_out_cstr
                            r0 = 0
                            goto .done
                        end
                        ip_v = r0
                        pay_n += r1
                        // Parse optional port
                        a0 := ap
                        a1 := alen
                        a2 := pay_n
                        invoke skip_spaces
                        if r0 <u alen then
                            pay_n = r0
                            a0 := ap
                            a0 += pay_n
                            a1 := alen
                            a1 -= pay_n
                            invoke parse_u32
                            if r1 == 0 then
                                a0 := pid
                                addr @a1, msg_net_tm_u
                                invoke pane_out_cstr
                                r0 = 0
                                goto .done
                            end
                            if r0 == 0 then
                                a0 := pid
                                addr @a1, msg_net_tm_u
                                invoke pane_out_cstr
                                r0 = 0
                                goto .done
                            end
                            movi @t0, 65535
                            if r0 >u t0 then
                                a0 := pid
                                addr @a1, msg_net_tm_u
                                invoke pane_out_cstr
                                r0 = 0
                                goto .done
                            end
                            port_v = r0
                        end
                    end

                    addr @t0, net_tx_buf
                    movi @t1, pnet.NETD_PROTO_MAGIC
                    mem32[t0 + pnet.NetReqHdr.magic]   = t1:32
                    t1 = pnet.NETD_PROTO_VERSION
                    mem16[t0 + pnet.NetReqHdr.version] = t1
                    t1 = pnet.NETD_OP_SNTP_TIME
                    mem16[t0 + pnet.NetReqHdr.op]      = t1
                    addr @a0, net_req_id
                    t1 = mem64[a0]
                    t1 += 1
                    mem64[a0] = t1
                    mem32[t0 + pnet.NetReqHdr.req_id]  = t1:32
                    mem16[t0 + pnet.NetReqHdr.port]    = port_v
                    t1 = 0
                    mem16[t0 + pnet.NetReqHdr.flags]   = t1
                    mem32[t0 + pnet.NetReqHdr.ipv4_be] = ip_v:32
                    mem32[t0 + pnet.NetReqHdr.arg0]    = t1:32
                    pay_n = pnet.NetReqHdr.SIZE
                    goto .do_send
                end

                a0 := pid
                addr @a1, msg_net_usage
                invoke pane_out_cstr
                r0 = 0
                goto .done

            .do_send:
                addr @t0, chan_desc
                addr @t1, net_tx_buf
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr]   = t1
                mem32[t0 + ipc.ChanMsgDesc.bytes_len]   = pay_n:32
                t1 = 0
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.flags]       = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad]         = t1:32

                a0 = sc.SYS_CHAN_SEND
                movi @a1, pcon.H_SHELL_NETD
                addr @a2, chan_desc
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 := pid
                    addr @a1, msg_net_tx_err
                    invoke pane_out_cstr
                    r0 = 0
                    goto .done
                end
                addr @t0, net_req_pane
                mem64[t0] = pid
                r0 = 1
            .done:
            end
            ret
        end

    // ========================================================================
    // Built-in Command Implementations
    // ========================================================================

    // cmd_do_uptime(arg0=pane_id)
    align 4
    cmd_do_uptime:
        do
            let pid @ abi.s0, ns @ abi.s1, secs @ abi.s2, ms @ abi.s3, wpos @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                pid = a0
                invoke uuser.g_clock_mono
                ns = r0
                a0 := ns
                movi @a1, 1000000000
                invoke uuser.g_udiv_u64
                secs = r0
                a0 := ns
                movi @a1, 1000000000
                invoke uuser.g_umod_u64
                a0 := r0
                movi @a1, 1000000
                invoke uuser.g_udiv_u64
                ms = r0

                a0 := pid
                addr @a1, msg_uptime_pre
                invoke pane_out_cstr

                // Format "<secs>.<3-digit-ms>s\n" in tmp_buf
                a0 := secs
                addr @a1, tmp_buf
                invoke ucon.u64_to_dec
                wpos = r0
                addr @t0, tmp_buf
                t1 = '.'
                mem8[t0 + wpos] = t1
                wpos += 1

                // Hundreds, tens, ones of ms
                a0 := ms
                a1 = 100
                invoke uuser.g_udiv_u64
                r0 += '0'
                addr @t0, tmp_buf
                mem8[t0 + wpos] = r0
                wpos += 1

                a0 := ms
                a1 = 100
                invoke uuser.g_umod_u64
                a0 := r0
                a1 = 10
                invoke uuser.g_udiv_u64
                r0 += '0'
                addr @t0, tmp_buf
                mem8[t0 + wpos] = r0
                wpos += 1

                a0 := ms
                a1 = 10
                invoke uuser.g_umod_u64
                r0 += '0'
                addr @t0, tmp_buf
                mem8[t0 + wpos] = r0
                wpos += 1

                t1 = 's'
                mem8[t0 + wpos] = t1
                wpos += 1
                t1 = 10
                mem8[t0 + wpos] = t1
                wpos += 1

                a0 := pid
                addr @a1, tmp_buf
                a2 := wpos
                invoke pane_out_bytes
            end
            ret
        end

    // cmd_do_history(arg0=pane_id)
    align 4
    cmd_do_history:
        do
            let pid @ abi.s0, cnt @ abi.s1, head @ abi.s2, idx @ abi.s3, start @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                pid = a0
                t0 = pid
                movi @t1, mux.Pane.SIZE
                t0 *= t1
                addr @t1, mux_panes
                t1 += t0
                cnt:32 = mem32[t1 + mux.Pane.hist_count]
                head:32 = mem32[t1 + mux.Pane.hist_head]
                if cnt == 0 then
                    a0 := pid
                    addr @a1, msg_hist_empty
                    invoke pane_out_cstr
                    goto .done
                end
                start = head
                start += mux.HIST_CAP
                start -= cnt
                if start >=u mux.HIST_CAP then
                    start -= mux.HIST_CAP
                end
                idx = 0
                while idx <u cnt do
                    // Print "<idx+1>: <entry>\n"
                    a0 := idx
                    a0 += 1
                    addr @a1, tmp_buf
                    invoke ucon.u64_to_dec
                    addr @t0, tmp_buf
                    t1 = ':'
                    mem8[t0 + r0] = t1
                    r0 += 1
                    t1 = ' '
                    mem8[t0 + r0] = t1
                    r0 += 1
                    a2 := r0
                    a0 := pid
                    addr @a1, tmp_buf
                    invoke pane_out_bytes

                    // Compute slot = (start + idx) % HIST_CAP; offset = (pid * HIST_CAP + slot) * LINE_CAP
                    t0 = start
                    t0 += idx
                    if t0 >=u mux.HIST_CAP then
                        t0 -= mux.HIST_CAP
                    end
                    t1 = pid
                    movi @a1, mux.HIST_CAP
                    t1 *= a1
                    t1 += t0
                    movi @a1, mux.LINE_CAP
                    t1 *= a1
                    addr @a1, mux_hists
                    a1 += t1
                    a0 := pid
                    invoke pane_out_cstr

                    a0 := pid
                    addr @a1, msg_nl
                    invoke pane_out_cstr
                    idx += 1
                end
            .done:
            end
            ret
        end

    // cmd_do_mux_list(arg0=pane_id)
    align 4
    cmd_do_mux_list:
        do
            let out_pid @ abi.s0, i @ abi.s1, p_ptr @ abi.s2, wpos @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                out_pid = a0
                i = 0
                while i <u mux.MAX_PANES do
                    t0 = i
                    movi @t1, mux.Pane.SIZE
                    t0 *= t1
                    addr @p_ptr, mux_panes
                    p_ptr += t0
                    t0:32 = mem32[p_ptr + mux.Pane.active]
                    if t0 ~= 0 then
                        a0 := out_pid
                        addr @a1, msg_pane_pre
                        invoke pane_out_cstr

                        // digit i
                        addr @t0, tmp_buf
                        t1 = i
                        t1 += '0'
                        mem8[t0] = t1
                        a0 := out_pid
                        addr @a1, tmp_buf
                        a2 = 1
                        invoke pane_out_bytes

                        // kind
                        t0:32 = mem32[p_ptr + mux.Pane.kind]
                        if t0 == mux.PANE_AI then
                            addr @a1, msg_kind_ai
                        elseif t0 == mux.PANE_PROC then
                            addr @a1, msg_kind_proc
                        else
                            addr @a1, msg_kind_repl
                        end
                        a0 := out_pid
                        invoke pane_out_cstr

                        // active vs bg
                        addr @t0, mux_ctx
                        t1:32 = mem32[t0 + mux.MuxCtx.active_pane]
                        if i == t1 then
                            addr @a1, msg_st_active
                        else
                            addr @a1, msg_st_bg
                        end
                        a0 := out_pid
                        invoke pane_out_cstr

                        // "<cols>x<rows> (<x>,<y>) gen=<gen>\n"
                        a0:32 = mem32[p_ptr + mux.Pane.cols]
                        addr @a1, tmp_buf
                        invoke ucon.u64_to_dec
                        wpos = r0
                        addr @t0, tmp_buf
                        t1 = 'x'
                        mem8[t0 + wpos] = t1
                        wpos += 1

                        a0:32 = mem32[p_ptr + mux.Pane.rows]
                        addr @a1, tmp_buf
                        a1 += wpos
                        invoke ucon.u64_to_dec
                        wpos += r0
                        addr @t0, tmp_buf
                        t1 = ' '
                        mem8[t0 + wpos] = t1
                        wpos += 1
                        t1 = '('
                        mem8[t0 + wpos] = t1
                        wpos += 1

                        a0:32 = mem32[p_ptr + mux.Pane.x]
                        addr @a1, tmp_buf
                        a1 += wpos
                        invoke ucon.u64_to_dec
                        wpos += r0
                        addr @t0, tmp_buf
                        t1 = ','
                        mem8[t0 + wpos] = t1
                        wpos += 1

                        a0:32 = mem32[p_ptr + mux.Pane.y]
                        addr @a1, tmp_buf
                        a1 += wpos
                        invoke ucon.u64_to_dec
                        wpos += r0
                        addr @t0, tmp_buf
                        t1 = ')'
                        mem8[t0 + wpos] = t1
                        wpos += 1

                        a0 := out_pid
                        addr @a1, tmp_buf
                        a2 := wpos
                        invoke pane_out_bytes

                        a0 := out_pid
                        addr @a1, msg_gen_pre
                        invoke pane_out_cstr

                        a0:32 = mem32[p_ptr + mux.Pane.gen]
                        addr @a1, tmp_buf
                        invoke ucon.u64_to_dec
                        addr @t0, tmp_buf
                        t1 = 10
                        mem8[t0 + r0] = t1
                        r0 += 1
                        a2 := r0
                        a0 := out_pid
                        addr @a1, tmp_buf
                        invoke pane_out_bytes
                    end
                    i += 1
                end
            end
            ret
        end

    // cmd_do_mux(arg0=pane_id, arg1=arg_ptr, arg2=arg_len) -> ret0=suppress_prompt
    align 4
    cmd_do_mux:
        do
            let pid @ abi.s0, ap @ abi.s1, alen @ abi.s2, sub_id @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                pid = a0
                ap = a1
                alen = a2

                // No args or "on" -> enter ANSI mux TUI mode
                if alen == 0 then
                    goto .enter_mux
                end
                a0 := ap
                a1 := alen
                addr @a2, sub_on
                invoke match_word
                if r0 ~= 0 then
                .enter_mux:
                    addr @t0, mux_ctx
                    t1 = 1
                    mem32[t0 + mux.MuxCtx.mux_mode]   = t1:32
                    mem32[t0 + mux.MuxCtx.dirty]      = t1:32
                    mem32[t0 + mux.MuxCtx.force_full] = t1:32
                    invoke flush_mux_frame
                    r0 = 0
                    goto .done
                end

                // "off" -> return to clean line-console mode
                a0 := ap
                a1 := alen
                addr @a2, sub_off
                invoke match_word
                if r0 ~= 0 then
                    addr @t0, mux_ctx
                    t1 = 0
                    mem32[t0 + mux.MuxCtx.mux_mode] = t1:32
                    addr @a0, msg_mux_off
                    invoke ucon.con_write_cstr
                    r0 = 0
                    goto .done
                end

                // "list"
                a0 := ap
                a1 := alen
                addr @a2, sub_list
                invoke match_word
                if r0 ~= 0 then
                    a0 := pid
                    invoke cmd_do_mux_list
                    r0 = 0
                    goto .done
                end

                // "split right" / "split down"
                a0 := ap
                a1 := alen
                addr @a2, sub_split
                invoke match_word
                if r0 ~= 0 then
                    a0 := ap
                    a1 := alen
                    a2 = 5
                    invoke skip_spaces
                    t1 = 0
                    if r0 <u alen then
                        t0 = mem8[ap + r0]
                        if t0 == 'd' then
                            t1 = 1
                        elseif t0 == 'h' then
                            t1 = 1
                        end
                    end
                    sub_id = t1
                    addr @a0, mux_ctx
                    a1 = mux.PANE_REPL
                    a2 := sub_id
                    invoke mux.mux_split
                    if r0 <s 0 then
                        a0 := pid
                        addr @a1, msg_mux_full
                        invoke pane_out_cstr
                        r0 = 0
                        goto .done
                    end
                    // New pane is now active! Report on new active pane (and print banner/prompt)
                    pid = r0
                    invoke broadcast_pane_resizes
                    a0 := pid
                    addr @a1, msg_mux_opened
                    invoke pane_out_cstr
                    addr @t0, tmp_buf
                    t1 = pid
                    t1 += '0'
                    mem8[t0] = t1
                    a0 := pid
                    addr @a1, tmp_buf
                    a2 = 1
                    invoke pane_out_bytes
                    a0 := pid
                    if sub_id ~= 0 then
                        addr @a1, msg_mux_hsp
                    else
                        addr @a1, msg_mux_vsp
                    end
                    invoke pane_out_cstr
                    r0 = 0
                    goto .done
                end

                // "focus <id>"
                a0 := ap
                a1 := alen
                addr @a2, sub_focus
                invoke match_word
                if r0 ~= 0 then
                    a0 := ap
                    a1 := alen
                    a2 = 5
                    invoke skip_spaces
                    if r0 >=u alen then
                        a0 := pid
                        addr @a1, msg_mux_badid
                        invoke pane_out_cstr
                        r0 = 0
                        goto .done
                    end
                    t0 := r0
                    a0 := ap
                    a0 += t0
                    a1 := alen
                    a1 -= t0
                    invoke parse_u32
                    if r1 == 0 then
                        a0 := pid
                        addr @a1, msg_mux_badid
                        invoke pane_out_cstr
                        r0 = 0
                        goto .done
                    end
                    sub_id = r0
                    addr @a0, mux_ctx
                    a1 := sub_id
                    invoke mux.mux_focus_id
                    if r0 <s 0 then
                        a0 := pid
                        addr @a1, msg_mux_badid
                        invoke pane_out_cstr
                        r0 = 0
                        goto .done
                    end
                    if pid ~= sub_id then
                        a0 := pid
                        a1 = pcon.CON_OP_FOCUS
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        invoke send_pane_ctrl
                        a0 := sub_id
                        a1 = pcon.CON_OP_FOCUS
                        a2 = 0
                        a3 = 0
                        a4 = 1
                        invoke send_pane_ctrl
                    end
                    a0 := sub_id
                    addr @a1, msg_mux_foc
                    invoke pane_out_cstr
                    addr @t0, tmp_buf
                    t1 = sub_id
                    t1 += '0'
                    mem8[t0] = t1
                    t1 = 10
                    mem8[t0 + 1] = t1
                    a0 := sub_id
                    addr @a1, tmp_buf
                    a2 = 2
                    invoke pane_out_bytes
                    r0 = 0
                    goto .done
                end

                // "close"
                a0 := ap
                a1 := alen
                addr @a2, sub_close
                invoke match_word
                if r0 ~= 0 then
                    invoke close_active_pane_action
                    if r0 <s 0 then
                        a0 := pid
                        addr @a1, msg_mux_last
                        invoke pane_out_cstr
                    else
                        sub_id = r0
                        addr @t0, mux_ctx
                        pid:32 = mem32[t0 + mux.MuxCtx.active_pane]
                        a0 := pid
                        addr @a1, msg_mux_closed
                        invoke pane_out_cstr
                        addr @t0, tmp_buf
                        t1 = sub_id
                        t1 += '0'
                        mem8[t0] = t1
                        t1 = 10
                        mem8[t0 + 1] = t1
                        a0 := pid
                        addr @a1, tmp_buf
                        a2 = 2
                        invoke pane_out_bytes
                    end
                    r0 = 0
                    goto .done
                end

                // "snap <id>"
                a0 := ap
                a1 := alen
                addr @a2, sub_snap
                invoke match_word
                if r0 ~= 0 then
                    a0 := ap
                    a1 := alen
                    a2 = 4
                    invoke skip_spaces
                    if r0 >=u alen then
                        sub_id = pid
                    else
                        t0 := r0
                        a0 := ap
                        a0 += t0
                        a1 := alen
                        a1 -= t0
                        invoke parse_u32
                        if r1 == 0 then
                            a0 := pid
                            addr @a1, msg_mux_badid
                            invoke pane_out_cstr
                            r0 = 0
                            goto .done
                        end
                        sub_id = r0
                    end
                    if sub_id >=u mux.MAX_PANES then
                        a0 := pid
                        addr @a1, msg_mux_badid
                        invoke pane_out_cstr
                        r0 = 0
                        goto .done
                    end
                    a0 := pid
                    addr @a1, msg_snap_hdr
                    invoke pane_out_cstr
                    addr @t0, tmp_buf
                    t1 = sub_id
                    t1 += '0'
                    mem8[t0] = t1
                    a0 := pid
                    addr @a1, tmp_buf
                    a2 = 1
                    invoke pane_out_bytes
                    a0 := pid
                    addr @a1, msg_snap_hdr2
                    invoke pane_out_cstr

                    addr @a0, mux_ctx
                    a1 := sub_id
                    addr @a2, snap_buf
                    movi @a3, 16384
                    invoke mux.pane_snapshot
                    if r0 ~= 0 then
                        a2 := r0
                        a0 := pid
                        addr @a1, snap_buf
                        invoke pane_out_bytes
                    end
                    a0 := pid
                    addr @a1, msg_snap_end
                    invoke pane_out_cstr
                    r0 = 0
                    goto .done
                end

                a0 := pid
                addr @a1, msg_mux_usage
                invoke pane_out_cstr
                r0 = 0
            .done:
            end
            ret
        end

    // cmd_do_size(arg0=pane_id, arg1=arg_ptr, arg2=arg_len)
    align 4
    cmd_do_size:
        do
            let pid @ abi.s0, ap @ abi.s1, alen @ abi.s2, cols @ abi.s3, rows @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                pid = a0
                ap = a1
                alen = a2
                a0 := ap
                a1 := alen
                invoke parse_u32
                if r1 == 0 then
                    a0 := pid
                    addr @a1, msg_size_usage
                    invoke pane_out_cstr
                    goto .done
                end
                cols = r0
                a2 := r1
                a0 := ap
                a1 := alen
                invoke skip_spaces
                if r0 >=u alen then
                    a0 := pid
                    addr @a1, msg_size_usage
                    invoke pane_out_cstr
                    goto .done
                end
                t0 := r0
                a0 := ap
                a0 += t0
                a1 := alen
                a1 -= t0
                invoke parse_u32
                if r1 == 0 then
                    a0 := pid
                    addr @a1, msg_size_usage
                    invoke pane_out_cstr
                    goto .done
                end
                rows = r0

                addr @a0, mux_ctx
                a1 := cols
                a2 := rows
                invoke mux.mux_resize
                invoke broadcast_pane_resizes

                // Print clamped actual size
                a0 := pid
                addr @a1, msg_mux_size
                invoke pane_out_cstr
                addr @t0, mux_ctx
                a0:32 = mem32[t0 + mux.MuxCtx.host_cols]
                addr @a1, tmp_buf
                invoke ucon.u64_to_dec
                cols = r0
                addr @t0, tmp_buf
                t1 = 'x'
                mem8[t0 + cols] = t1
                cols += 1
                addr @t0, mux_ctx
                a0:32 = mem32[t0 + mux.MuxCtx.host_rows]
                addr @a1, tmp_buf
                a1 += cols
                invoke ucon.u64_to_dec
                cols += r0
                addr @t0, tmp_buf
                t1 = 10
                mem8[t0 + cols] = t1
                cols += 1
                a0 := pid
                addr @a1, tmp_buf
                a2 := cols
                invoke pane_out_bytes
            .done:
            end
            ret
        end

    // ========================================================================
    // Persistent GFS CLI Commands (ls, cat, write, rm, luafile)
    // ========================================================================

    // pane_out_fs_err(arg0=pane_id, arg1=prefix_cstr, arg2=err_i32)
    // Prints "<prefix><plain-English error_text(err)>\n"
    align 4
    pane_out_fs_err:
        do
            let pid @ abi.s0, pre @ abi.s1, ec @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                pid = a0
                pre = a1
                ec = a2
                a0 := pid
                a1 := pre
                invoke pane_out_cstr
                a0 := ec
                invoke errt.error_text
                a1 := r0
                a0 := pid
                invoke pane_out_cstr
                a0 := pid
                addr @a1, msg_nl
                invoke pane_out_cstr
            end
            ret
        end

    // next_nonflag_token(arg0=ptr, arg1=len, arg2=off) -> (ret0=tok_off, ret1=tok_len)
    // Skips leading '-' option tokens (e.g. -l, -la, -rf, -p) so GNU flags work smoothly.
    align 4
    next_nonflag_token:
        do
            let bufp @ abi.s0, blen @ abi.s1, pos @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                bufp = a0
                blen = a1
                pos = a2
            .again:
                a0 := bufp
                a1 := blen
                a2 := pos
                invoke next_token
                if r1 == 0 then
                    goto .done
                end
                t0 = mem8[bufp + r0]
                if t0 == 45 then
                    // '-' flag token: advance past it and look for next token
                    pos = r0
                    pos += r1
                    goto .again
                end
            .done:
            end
            ret
        end

    // cmd_do_ls(arg0=pane_id, arg1=arg_ptr, arg2=arg_len)
    align 4
    cmd_do_ls:
        do
            let pid @ abi.s0, ap @ abi.s1, alen @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                pid = a0
                ap = a1
                alen = a2
                addr @t0, has_gfs
                t0 = mem64[t0]
                if t0 == 0 then
                    a0 := pid
                    addr @a1, msg_fs_unmnt
                    invoke pane_out_cstr
                    goto .done
                end
                a0 := ap
                a1 := alen
                a2 = 0
                invoke next_nonflag_token
                if r1 == 0 then
                    a0 = 0
                    a1 = 0
                else
                    t0 := r0
                    a1 := r1
                    a0 = ap
                    a0 += t0
                end
                addr @a2, fs_io_buf
                movi @a3, FS_IO_BUF_CAP
                invoke gfs.fs_list_dir
                if r1 ~= err.OK then
                    t0 := r1
                    a0 := pid
                    addr @a1, msg_fs_ls_err
                    a2 := t0
                    invoke pane_out_fs_err
                elseif r0 == 0 then
                    a0 := pid
                    addr @a1, msg_fs_empty
                    invoke pane_out_cstr
                else
                    t0 := r0
                    a0 := pid
                    addr @a1, fs_io_buf
                    a2 := t0
                    invoke pane_out_bytes
                end
            .done:
            end
            ret
        end

    // cmd_do_mkdir(arg0=pane_id, arg1=arg_ptr, arg2=arg_len)
    align 4
    cmd_do_mkdir:
        do
            let pid @ abi.s0, p_ptr @ abi.s1, p_len @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                pid = a0
                p_ptr = a1
                p_len = a2
                a0 := p_ptr
                a1 := p_len
                a2 = 0
                invoke next_nonflag_token
                if r1 == 0 then
                    a0 := pid
                    addr @a1, msg_mk_usage
                    invoke pane_out_cstr
                    goto .done
                end
                p_ptr += r0
                p_len = r1
                addr @t0, has_gfs
                t0 = mem64[t0]
                if t0 == 0 then
                    a0 := pid
                    addr @a1, msg_fs_unmnt
                    invoke pane_out_cstr
                    goto .done
                end
                a0 := p_ptr
                a1 := p_len
                invoke gfs.fs_mkdir
                if r0 ~= err.OK then
                    t0 := r0
                    a0 := pid
                    addr @a1, msg_fs_mk_err
                    a2 := t0
                    invoke pane_out_fs_err
                    goto .done
                end
                a0 := pid
                addr @a1, msg_fs_mk_ok
                invoke pane_out_cstr
                a0 := pid
                a1 := p_ptr
                a2 := p_len
                invoke pane_out_bytes
                a0 := pid
                addr @a1, msg_nl
                invoke pane_out_cstr
            .done:
            end
            ret
        end

    // cmd_do_rename(arg0=pane_id, arg1=arg_ptr, arg2=arg_len)
    align 4
    cmd_do_rename:
        do
            let pid @ abi.s0, ap @ abi.s1, alen @ abi.s2, p_ptr @ abi.s3, p_len @ abi.s4, n_ptr @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(n_len: u64), align 16
                pid = a0
                ap = a1
                alen = a2
                a0 := ap
                a1 := alen
                a2 = 0
                invoke next_token
                if r1 == 0 then
                    a0 := pid
                    addr @a1, msg_rn_usage
                    invoke pane_out_cstr
                    goto .done
                end
                p_ptr = ap
                p_ptr += r0
                p_len = r1
                a2 := r0
                a2 += p_len
                a0 := ap
                a1 := alen
                invoke next_token
                if r1 == 0 then
                    a0 := pid
                    addr @a1, msg_rn_usage
                    invoke pane_out_cstr
                    goto .done
                end
                n_ptr = ap
                n_ptr += r0
                mem64[stack + frame.n_len] = r1
                // If both <src> and <dst> share the same parent prefix (e.g. `mv dir/a dir/b`), strip prefix from <dst>
                a0 = 0
                a1 = 0
                while a0 <u p_len do
                    t0 = mem8[p_ptr + a0]
                    if t0 == 47 then
                        a1 = a0
                        a1 += 1
                    end
                    a0 += 1
                end
                if a1 >u 0 then
                    a2 = mem64[stack + frame.n_len]
                    if a2 >u a1 then
                        a0 = 0
                        a3 = 1
                        while a0 <u a1 do
                            t0 = mem8[p_ptr + a0]
                            t1 = mem8[n_ptr + a0]
                            if t0 ~= t1 then
                                a3 = 0
                            end
                            a0 += 1
                        end
                        if a3 == 1 then
                            n_ptr += a1
                            a2 -= a1
                            mem64[stack + frame.n_len] = a2
                        end
                    end
                end
                addr @t0, has_gfs
                t0 = mem64[t0]
                if t0 == 0 then
                    a0 := pid
                    addr @a1, msg_fs_unmnt
                    invoke pane_out_cstr
                    goto .done
                end
                a0 := p_ptr
                a1 := p_len
                a2 := n_ptr
                a3 = mem64[stack + frame.n_len]
                invoke gfs.fs_rename
                if r0 ~= err.OK then
                    t0 := r0
                    a0 := pid
                    addr @a1, msg_fs_rn_err
                    a2 := t0
                    invoke pane_out_fs_err
                    goto .done
                end
                a0 := pid
                addr @a1, msg_fs_rn_ok1
                invoke pane_out_cstr
                a0 := pid
                a1 := p_ptr
                a2 := p_len
                invoke pane_out_bytes
                a0 := pid
                addr @a1, msg_fs_rn_ok2
                invoke pane_out_cstr
                a0 := pid
                a1 := n_ptr
                a2 = mem64[stack + frame.n_len]
                invoke pane_out_bytes
                a0 := pid
                addr @a1, msg_nl
                invoke pane_out_cstr
            .done:
            end
            ret
        end

    // cmd_do_cat(arg0=pane_id, arg1=arg_ptr, arg2=arg_len)
    align 4
    cmd_do_cat:
        do
            let pid @ abi.s0, ap @ abi.s1, alen @ abi.s2, nbytes @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                pid = a0
                ap = a1
                alen = a2
                a0 := ap
                a1 := alen
                a2 = 0
                invoke next_token
                if r1 == 0 then
                    a0 := pid
                    addr @a1, msg_cat_usage
                    invoke pane_out_cstr
                    goto .done
                end
                ap += r0
                alen = r1
                addr @t0, has_gfs
                t0 = mem64[t0]
                if t0 == 0 then
                    a0 := pid
                    addr @a1, msg_fs_unmnt
                    invoke pane_out_cstr
                    goto .done
                end
                a0 := ap
                a1 := alen
                addr @a2, fs_io_buf
                movi @a3, 65536
                invoke gfs.fs_read
                if r1 ~= err.OK then
                    t0 := r1
                    a0 := pid
                    addr @a1, msg_fs_cat_err
                    a2 := t0
                    invoke pane_out_fs_err
                    goto .done
                end
                nbytes = r0
                if nbytes ~= 0 then
                    a0 := pid
                    addr @a1, fs_io_buf
                    a2 := nbytes
                    invoke pane_out_bytes
                    addr @t0, fs_io_buf
                    t0 += nbytes
                    t0 -= 1
                    t0 = mem8[t0]
                    if t0 ~= 10 then
                        a0 := pid
                        addr @a1, msg_nl
                        invoke pane_out_cstr
                    end
                end
            .done:
            end
            ret
        end

    // cmd_do_write(arg0=pane_id, arg1=arg_ptr, arg2=arg_len)
    align 4
    cmd_do_write:
        do
            let pid @ abi.s0, ap @ abi.s1, alen @ abi.s2, p_ptr @ abi.s3, p_len @ abi.s4, d_len @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(d_ptr: u64), align 16
                pid = a0
                ap = a1
                alen = a2
                a0 := ap
                a1 := alen
                a2 = 0
                invoke next_token
                if r1 == 0 then
                    a0 := pid
                    addr @a1, msg_wr_usage
                    invoke pane_out_cstr
                    goto .done
                end
                p_ptr = ap
                p_ptr += r0
                p_len = r1

                t0 = r0
                t0 += p_len
                a0 := ap
                a1 := alen
                a2 := t0
                invoke skip_spaces
                if r0 >=u alen then
                    a0 := pid
                    addr @a1, msg_wr_usage
                    invoke pane_out_cstr
                    goto .done
                end
                t0 = ap
                t0 += r0
                mem64[stack + frame.d_ptr] = t0
                d_len = alen
                d_len -= r0

                addr @t0, has_gfs
                t0 = mem64[t0]
                if t0 == 0 then
                    a0 := pid
                    addr @a1, msg_fs_unmnt
                    invoke pane_out_cstr
                    goto .done
                end

                a0 := p_ptr
                a1 := p_len
                a2 = mem64[stack + frame.d_ptr]
                a3 := d_len
                invoke gfs.fs_write
                if r0 ~= err.OK then
                    t0 := r0
                    a0 := pid
                    addr @a1, msg_fs_wr_err
                    a2 := t0
                    invoke pane_out_fs_err
                    goto .done
                end

                // Print "[fs] wrote <N> B to <path>\n"
                a0 := pid
                addr @a1, msg_fs_wrote1
                invoke pane_out_cstr
                a0 := d_len
                addr @a1, tmp_buf
                invoke ucon.u64_to_dec
                t0 := r0
                a0 := pid
                addr @a1, tmp_buf
                a2 := t0
                invoke pane_out_bytes
                a0 := pid
                addr @a1, msg_fs_wrote2
                invoke pane_out_cstr
                a0 := pid
                a1 := p_ptr
                a2 := p_len
                invoke pane_out_bytes
                a0 := pid
                addr @a1, msg_nl
                invoke pane_out_cstr
            .done:
            end
            ret
        end

    // cmd_do_rm(arg0=pane_id, arg1=arg_ptr, arg2=arg_len)
    align 4
    cmd_do_rm:
        do
            let pid @ abi.s0, p_ptr @ abi.s1, p_len @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                pid = a0
                p_ptr = a1
                p_len = a2
                a0 := p_ptr
                a1 := p_len
                a2 = 0
                invoke next_nonflag_token
                if r1 == 0 then
                    a0 := pid
                    addr @a1, msg_rm_usage
                    invoke pane_out_cstr
                    goto .done
                end
                p_ptr += r0
                p_len = r1
                addr @t0, has_gfs
                t0 = mem64[t0]
                if t0 == 0 then
                    a0 := pid
                    addr @a1, msg_fs_unmnt
                    invoke pane_out_cstr
                    goto .done
                end
                a0 := p_ptr
                a1 := p_len
                invoke gfs.fs_rm
                if r0 ~= err.OK then
                    t0 := r0
                    a1 = err.ERR_BUSY
                    if t0 == a1 then
                        a0 := pid
                        addr @a1, msg_fs_not_emp
                        invoke pane_out_cstr
                    else
                        a0 := pid
                        addr @a1, msg_fs_rm_err
                        a2 := t0
                        invoke pane_out_fs_err
                    end
                    goto .done
                end
                a0 := pid
                addr @a1, msg_fs_rm_ok
                invoke pane_out_cstr
                a0 := pid
                a1 := p_ptr
                a2 := p_len
                invoke pane_out_bytes
                a0 := pid
                addr @a1, msg_nl
                invoke pane_out_cstr
            .done:
            end
            ret
        end

    // cmd_do_cp(arg0=pane_id, arg1=arg_ptr, arg2=arg_len) — copy file <src> <dst>
    align 4
    cmd_do_cp:
        do
            let pid @ abi.s0, ap @ abi.s1, alen @ abi.s2, nbytes @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(s_ptr: u64, s_len: u64, d_ptr: u64, d_len: u64), align 16
                pid = a0
                ap = a1
                alen = a2
                a0 := ap
                a1 := alen
                a2 = 0
                invoke next_nonflag_token
                if r1 == 0 then
                    a0 := pid
                    addr @a1, msg_cp_usage
                    invoke pane_out_cstr
                    goto .done
                end
                t0 = ap
                t0 += r0
                mem64[stack + frame.s_ptr] = t0
                mem64[stack + frame.s_len] = r1
                t0 = r0
                t0 += r1
                a2 := t0
                a0 := ap
                a1 := alen
                invoke next_nonflag_token
                if r1 == 0 then
                    a0 := pid
                    addr @a1, msg_cp_usage
                    invoke pane_out_cstr
                    goto .done
                end
                t0 = ap
                t0 += r0
                mem64[stack + frame.d_ptr] = t0
                mem64[stack + frame.d_len] = r1
                addr @t0, has_gfs
                t0 = mem64[t0]
                if t0 == 0 then
                    a0 := pid
                    addr @a1, msg_fs_unmnt
                    invoke pane_out_cstr
                    goto .done
                end
                a0 = mem64[stack + frame.s_ptr]
                a1 = mem64[stack + frame.s_len]
                addr @a2, fs_io_buf
                movi @a3, 65536
                invoke gfs.fs_read
                if r1 ~= err.OK then
                    t0 := r1
                    a0 := pid
                    addr @a1, msg_fs_cat_err
                    a2 := t0
                    invoke pane_out_fs_err
                    goto .done
                end
                nbytes := r0
                a0 = mem64[stack + frame.d_ptr]
                a1 = mem64[stack + frame.d_len]
                addr @a2, fs_io_buf
                a3 := nbytes
                invoke gfs.fs_write
                if r0 ~= err.OK then
                    t0 := r0
                    a0 := pid
                    addr @a1, msg_fs_wr_err
                    a2 := t0
                    invoke pane_out_fs_err
                    goto .done
                end
                a0 := pid
                addr @a1, msg_cp_ok1
                invoke pane_out_cstr
                a0 := pid
                a1 = mem64[stack + frame.s_ptr]
                a2 = mem64[stack + frame.s_len]
                invoke pane_out_bytes
                a0 := pid
                addr @a1, msg_cp_ok2
                invoke pane_out_cstr
                a0 := pid
                a1 = mem64[stack + frame.d_ptr]
                a2 = mem64[stack + frame.d_len]
                invoke pane_out_bytes
                a0 := pid
                addr @a1, msg_nl
                invoke pane_out_cstr
            .done:
            end
            ret
        end

    // cmd_do_touch(arg0=pane_id, arg1=arg_ptr, arg2=arg_len) — create empty file if absent
    align 4
    cmd_do_touch:
        do
            let pid @ abi.s0, p_ptr @ abi.s1, p_len @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                pid = a0
                p_ptr = a1
                p_len = a2
                a0 := p_ptr
                a1 := p_len
                a2 = 0
                invoke next_nonflag_token
                if r1 == 0 then
                    a0 := pid
                    addr @a1, msg_tch_usage
                    invoke pane_out_cstr
                    goto .done
                end
                p_ptr += r0
                p_len = r1
                addr @t0, has_gfs
                t0 = mem64[t0]
                if t0 == 0 then
                    a0 := pid
                    addr @a1, msg_fs_unmnt
                    invoke pane_out_cstr
                    goto .done
                end
                // If file already exists, leave its contents intact
                a0 := p_ptr
                a1 := p_len
                addr @a2, fs_io_buf
                a3 = 1
                invoke gfs.fs_read
                if r1 ~= err.OK then
                    a0 := p_ptr
                    a1 := p_len
                    addr @a2, fs_io_buf
                    a3 = 0
                    invoke gfs.fs_write
                    if r0 ~= err.OK then
                        t0 := r0
                        a0 := pid
                        addr @a1, msg_fs_wr_err
                        a2 := t0
                        invoke pane_out_fs_err
                        goto .done
                    end
                end
                a0 := pid
                addr @a1, msg_tch_ok
                invoke pane_out_cstr
                a0 := pid
                a1 := p_ptr
                a2 := p_len
                invoke pane_out_bytes
                a0 := pid
                addr @a1, msg_nl
                invoke pane_out_cstr
            .done:
            end
            ret
        end

    // cmd_do_luafile(arg0=pane_id, arg1=arg_ptr, arg2=arg_len)
    align 4
    cmd_do_luafile:
        do
            let pid @ abi.s0, p_ptr @ abi.s1, p_len @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                pid = a0
                p_ptr = a1
                p_len = a2
                a0 := p_ptr
                a1 := p_len
                a2 = 0
                invoke next_token
                if r1 == 0 then
                    a0 := pid
                    addr @a1, msg_lf_usage
                    invoke pane_out_cstr
                    goto .done
                end
                p_ptr += r0
                p_len = r1
                addr @t0, has_gfs
                t0 = mem64[t0]
                if t0 == 0 then
                    a0 := pid
                    addr @a1, msg_fs_unmnt
                    invoke pane_out_cstr
                    goto .done
                end
                a0 := p_ptr
                a1 := p_len
                addr @a2, fs_io_buf
                movi @a3, 65536
                invoke gfs.fs_read
                if r1 ~= err.OK then
                    t0 := r1
                    a0 := pid
                    addr @a1, msg_fs_lf_err
                    a2 := t0
                    invoke pane_out_fs_err
                    goto .done
                end
                t0 := r0
                a0 := pid
                addr @a1, fs_io_buf
                a2 := t0
                invoke shell_eval_kahlua
            .done:
            end
            ret
        end

    // cmd_do_run(arg0=pane_id, arg1=arg_ptr, arg2=arg_len) -> ret0=suppress_prompt
    // Spawns a child process pane via PID 1 overseer over H_SHELL_OVERSEER:
    //   "spawn <name>" + 2 moved handles (GRANT_MOVE): [0]=ch_io, [1]=ch_ctl
    align 4
    cmd_do_run:
        do
            let pid @ abi.s0, name_p @ abi.s1, name_n @ abi.s2, new_pid @ abi.s3
            let sh_io @ abi.s4, ch_io @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(sh_ctl_s: u64, ch_ctl_s: u64, tx_len_s: u64), align 16
                pid = a0
                name_p = a1
                name_n = a2

                // 1. Parse program name token; if omitted, list built-in and /System/Commands/ disk commands!
                a0 := name_p
                a1 := name_n
                a2 = 0
                invoke next_token
                if r1 == 0 then
                    a0 := pid
                    addr @a1, msg_run_bltin
                    invoke pane_out_cstr
                    addr @t0, has_gfs
                    t0 = mem64[t0]
                    if t0 ~= 0 then
                        addr @a0, str_cmds_dir
                        a1 = 15
                        addr @a2, fs_io_buf
                        movi @a3, FS_IO_BUF_CAP
                        invoke gfs.fs_list_dir
                        if r1 == err.OK then
                            if r0 ~= 0 then
                                name_n := r0
                                a0 := pid
                                addr @a1, msg_run_disk
                                invoke pane_out_cstr
                                a0 := pid
                                addr @a1, fs_io_buf
                                a2 := name_n
                                invoke pane_out_bytes
                            end
                        end
                    end
                    r0 = 0
                    goto .done
                end
                if r1 >u 128 then
                    a0 := pid
                    addr @a1, msg_run_usage
                    invoke pane_out_cstr
                    r0 = 0
                    goto .done
                end
                name_p += r0
                name_n = r1

                // If argument ends with ".lua", execute Lua script file directly!
                if name_n >=u 5 then
                    t0 = name_p
                    t0 += name_n
                    t0 -= 4
                    t1 = mem8[t0 + 0]
                    if t1 == '.' then
                        t1 = mem8[t0 + 1]
                        if t1 == 'l' then
                            t1 = mem8[t0 + 2]
                            if t1 == 'u' then
                                t1 = mem8[t0 + 3]
                                if t1 == 'a' then
                                    a0 := pid
                                    a1 := name_p
                                    a2 := name_n
                                    invoke cmd_do_luafile
                                    r0 = 0
                                    goto .done
                                end
                            end
                        end
                    end
                end

                // 2. Reject if another spawn is already in flight (pending_spawn_pane != -1)
                addr @t0, pending_spawn_pane
                t1 = mem64[t0]
                if t1 >=s 0 then
                    a0 := pid
                    addr @a1, msg_run_busy
                    invoke pane_out_cstr
                    r0 = 0
                    goto .done
                end

                // 3. Allocate a new pane via vertical split (is_horiz = 0)
                addr @a0, mux_ctx
                a1 = mux.PANE_REPL
                a2 = 0
                invoke mux.mux_split
                if r0 <s 0 then
                    a0 := pid
                    addr @a1, msg_mux_full
                    invoke pane_out_cstr
                    r0 = 0
                    goto .done
                end
                new_pid = r0
                sh_io = 0
                ch_io = 0
                t1 = 0
                mem64[stack + frame.sh_ctl_s] = t1
                mem64[stack + frame.ch_ctl_s] = t1

                // 4. Create full-duplex ByteStream pair (sh_io, ch_io), 65536 B
                a0 = sc.SYS_STREAM_CREATE
                movi @a1, pcon.H_SLOT_SELF_JOB
                movi @a2, 65536
                a3 = 0
                addr @a4, pair_ends
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail_cleanup
                end
                addr @t0, pair_ends
                sh_io = mem64[t0 + 0]
                ch_io = mem64[t0 + 8]

                // 5. Create ChannelEnd pair (sh_ctl, ch_ctl), depth 8
                a0 = sc.SYS_CHAN_CREATE
                movi @a1, pcon.H_SLOT_SELF_JOB
                a2 = 8
                a3 = 0
                addr @a4, pair_ends
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail_cleanup
                end
                addr @t0, pair_ends
                t1 = mem64[t0 + 0]
                mem64[stack + frame.sh_ctl_s] = t1
                t1 = mem64[t0 + 8]
                mem64[stack + frame.ch_ctl_s] = t1

                // 6. Build "spawn <name>" in ctl_tx_buf
                addr @a0, ctl_tx_buf
                a1 = 0
                a2 = 240
                addr @a3, str_spawn_pre
                invoke buf_append_cstr
                t0 := r0
                addr @a0, ctl_tx_buf
                a0 += t0
                a1 := name_p
                a2 := name_n
                invoke uuser.g_memcpy
                t0 = name_n
                t0 += 6
                mem64[stack + frame.tx_len_s] = t0

                // 7. Prepare 2 HandleGrants (GRANT_MOVE, RIGHT_ALL): [0]=ch_io, [1]=ch_ctl
                addr @t0, spawn_grants
                mem64[t0 + st.HandleGrant.src_handle]  = ch_io
                t1 = 0
                mem32[t0 + st.HandleGrant.dst_slot]    = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags]       = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad]         = t1:32

                t0 += st.HandleGrant.SIZE
                t1 = mem64[stack + frame.ch_ctl_s]
                mem64[t0 + st.HandleGrant.src_handle]  = t1
                t1 = 0
                mem32[t0 + st.HandleGrant.dst_slot]    = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags]       = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad]         = t1:32

                // 8. Send over H_SHELL_OVERSEER
                addr @t0, chan_desc
                addr @t1, ctl_tx_buf
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr]   = t1
                t1 = mem64[stack + frame.tx_len_s]
                mem32[t0 + ipc.ChanMsgDesc.bytes_len]   = t1:32
                addr @t1, spawn_grants
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = 2
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags]       = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad]         = t1:32

                a0 = sc.SYS_CHAN_SEND
                movi @a1, pcon.H_SHELL_OVERSEER
                addr @a2, chan_desc
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail_cleanup
                end

                // 9. Send succeeded! Record pending spawn state (ch_io & ch_ctl were GRANT_MOVEd!)
                addr @t0, pending_spawn_pane
                mem64[t0] = new_pid
                addr @t0, pending_spawn_io
                mem64[t0] = sh_io
                addr @t0, pending_spawn_ctl
                t1 = mem64[stack + frame.sh_ctl_s]
                mem64[t0] = t1

                // Notify any existing child panes of layout split
                invoke broadcast_pane_resizes

                // Print "[mux] spawning <name> in pane #<new_pid>...\n"
                a0 := new_pid
                addr @a1, msg_run_sp1
                invoke pane_out_cstr
                a0 := new_pid
                a1 := name_p
                a2 := name_n
                invoke pane_out_bytes
                a0 := new_pid
                addr @a1, msg_run_sp2
                invoke pane_out_cstr
                addr @t0, tmp_buf
                t1 = new_pid
                t1 += '0'
                mem8[t0] = t1
                a0 := new_pid
                addr @a1, tmp_buf
                a2 = 1
                invoke pane_out_bytes
                a0 := new_pid
                addr @a1, msg_run_sp3
                invoke pane_out_cstr
                r0 = 1
                goto .done

            .fail_cleanup:
                if sh_io ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := sh_io
                    invoke usys.u_syscall5
                end
                if ch_io ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := ch_io
                    invoke usys.u_syscall5
                end
                a1 = mem64[stack + frame.sh_ctl_s]
                if a1 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    invoke usys.u_syscall5
                end
                a1 = mem64[stack + frame.ch_ctl_s]
                if a1 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    invoke usys.u_syscall5
                end
                addr @a0, mux_ctx
                a1 := new_pid
                invoke mux.mux_close_pane
                addr @a0, mux_ctx
                a1 := pid
                invoke mux.mux_focus_id
                a0 := pid
                addr @a1, msg_run_reqerr
                invoke pane_out_cstr
                r0 = 0
            .done:
            end
            ret
        end

    // ========================================================================
    // Command Dispatcher
    // ========================================================================

    // dispatch_line(arg0=pane_id) -> ret0 = suppress_prompt (0 or 1)
    align 4
    dispatch_line:
        do
            let pid @ abi.s0, lbuf @ abi.s1, llen @ abi.s2, off @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                pid = a0
                t0 = pid
                movi @t1, mux.Pane.SIZE
                t0 *= t1
                addr @t1, mux_panes
                t1 += t0
                llen:32 = mem32[t1 + mux.Pane.line_len]
                t0 = pid
                movi @t1, mux.LINE_CAP
                t0 *= t1
                addr @lbuf, mux_lines
                lbuf += t0
                if llen == 0 then
                    r0 = 0
                    goto .done
                end
                t1 = 0
                mem8[lbuf + llen] = t1

                // Skip leading spaces
                a0 := lbuf
                a1 := llen
                a2 = 0
                invoke skip_spaces
                if r0 >=u llen then
                    r0 = 0
                    goto .done
                end
                lbuf += r0
                llen -= r0

                // Push into per-pane command history ring (SCRUB secrets for `ai config ...`!)
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_ai
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 2
                    invoke skip_spaces
                    if r0 <u llen then
                        off = r0
                        a0 := lbuf
                        a0 += off
                        a1 := llen
                        a1 -= off
                        addr @a2, sub_config
                        invoke match_word
                        if r0 ~= 0 then
                            addr @a0, mux_ctx
                            a1 := pid
                            addr @a2, str_ai_redact
                            a3 = 19
                            invoke mux.mux_hist_push
                            goto .hist_done
                        end
                    end
                end
                addr @a0, mux_ctx
                a1 := pid
                a2 := lbuf
                a3 := llen
                invoke mux.mux_hist_push
            .hist_done:

                // 1. help
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_help
                invoke match_word
                if r0 ~= 0 then
                    a0 := pid
                    addr @a1, msg_help
                    invoke pane_out_cstr
                    r0 = 0
                    goto .done
                end

                // 2. status (async non-blocking round-trip to PID 1 overseer!)
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_status
                invoke match_word
                if r0 ~= 0 then
                    addr @a0, verb_status
                    a1 = 6
                    a2 := pid
                    a3 = 0
                    invoke send_overseer_verb
                    r0 = 1
                    goto .done
                end

                // 3. crash (deliberate NULL dereference -> FaultRecord & auto-respawn!)
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_crash
                invoke match_word
                if r0 ~= 0 then
                    t0 = 0
                    t1 = mem64[t0]
                    r0 = 0
                    goto .done
                end

                // 4. power off (async power off -> supervisor shuts down VM cleanly rc=33)
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_poff
                invoke match_word
                if r0 ~= 0 then
                    addr @a0, verb_poff
                    a1 = 9
                    a2 := pid
                    a3 = 1
                    invoke send_overseer_verb
                    r0 = 1
                    goto .done
                end

                // 5. uptime
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_uptime
                invoke match_word
                if r0 ~= 0 then
                    a0 := pid
                    invoke cmd_do_uptime
                    r0 = 0
                    goto .done
                end

                // 6. history
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_history
                invoke match_word
                if r0 ~= 0 then
                    a0 := pid
                    invoke cmd_do_history
                    r0 = 0
                    goto .done
                end

                // 7. random (live hardware random check with supervisor)
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_ask
                invoke match_word
                if r0 ~= 0 then
                    addr @a0, verb_random
                    a1 = 6
                    a2 := pid
                    a3 = 0
                    invoke send_overseer_verb
                    r0 = 1
                    goto .done
                end

                // 7b. open <app> (launch standalone graphical app window via supervisor!)
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_open
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 := pid
                    a3 = 0
                    invoke send_overseer_verb
                    r0 = 1
                    goto .done
                end

                // 8. panes [...]
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_mux
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 5
                    invoke skip_spaces
                    off = r0
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke cmd_do_mux
                    goto .done
                end

                // 9. resize <cols> <rows>
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_size
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 6
                    invoke skip_spaces
                    off = r0
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke cmd_do_size
                    r0 = 0
                    goto .done
                end

                // 10. lua <code>
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_lua
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 3
                    invoke skip_spaces
                    off = r0
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke shell_eval_kahlua
                    r0 = 0
                    goto .done
                end

                // 11. ai <setup | demo | stop | question>
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_ai
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 2
                    invoke skip_spaces
                    off = r0
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke cmd_do_ai
                    r0 = 0
                    goto .done
                end

                // 12. network <status | lookup <host> | time [ip] [port]>
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_net
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 7
                    invoke skip_spaces
                    off = r0
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke cmd_do_net
                    goto .done
                end

                // 13. list [folder]
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_ls
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 4
                    invoke skip_spaces
                    off = r0
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke cmd_do_ls
                    r0 = 0
                    goto .done
                end

                // 14. read <path>
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_cat
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 4
                    invoke skip_spaces
                    off = r0
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke cmd_do_cat
                    r0 = 0
                    goto .done
                end

                // 15. write <path> <text>
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_write
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 5
                    invoke skip_spaces
                    off = r0
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke cmd_do_write
                    r0 = 0
                    goto .done
                end

                // 16. delete <path>
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_rm
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 6
                    invoke skip_spaces
                    off = r0
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke cmd_do_rm
                    r0 = 0
                    goto .done
                end

                // 16b. newfolder <path>
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_mkdir
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 9
                    invoke skip_spaces
                    off = r0
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke cmd_do_mkdir
                    r0 = 0
                    goto .done
                end

                // 16c. rename <path> <new-name>
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_rename
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 6
                    invoke skip_spaces
                    off = r0
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke cmd_do_rename
                    r0 = 0
                    goto .done
                end

                // 17. run <app | file.lua>
                a0 := lbuf
                a1 := llen
                addr @a2, cmd_run
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 3
                    invoke skip_spaces
                    off = r0
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke cmd_do_run
                    goto .done
                end

                // GNU/POSIX utility aliases & built-ins
                // ls [flags] [dir] -> list
                a0 := lbuf
                a1 := llen
                addr @a2, hint_ls
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 2
                    invoke skip_spaces
                    off = r0
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke cmd_do_ls
                    r0 = 0
                    goto .done
                end
                // dir [dir] -> list
                a0 := lbuf
                a1 := llen
                addr @a2, alias_dir
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 3
                    invoke skip_spaces
                    off = r0
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke cmd_do_ls
                    r0 = 0
                    goto .done
                end
                // cat <file> -> read
                a0 := lbuf
                a1 := llen
                addr @a2, hint_cat
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 3
                    invoke skip_spaces
                    off = r0
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke cmd_do_cat
                    r0 = 0
                    goto .done
                end
                // rm [flags] <path> -> delete
                a0 := lbuf
                a1 := llen
                addr @a2, hint_rm
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 2
                    invoke skip_spaces
                    off = r0
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke cmd_do_rm
                    r0 = 0
                    goto .done
                end
                // unlink <path> -> delete
                a0 := lbuf
                a1 := llen
                addr @a2, alias_unlink
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 6
                    invoke skip_spaces
                    off = r0
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke cmd_do_rm
                    r0 = 0
                    goto .done
                end
                // mkdir [flags] <path> -> newfolder
                a0 := lbuf
                a1 := llen
                addr @a2, hint_mkdir
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 5
                    invoke skip_spaces
                    off = r0
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke cmd_do_mkdir
                    r0 = 0
                    goto .done
                end
                // mv <old> <new> -> rename
                a0 := lbuf
                a1 := llen
                addr @a2, hint_mv
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 2
                    invoke skip_spaces
                    off = r0
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke cmd_do_rename
                    r0 = 0
                    goto .done
                end
                // cp <src> <dst>
                a0 := lbuf
                a1 := llen
                addr @a2, alias_cp
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 2
                    invoke skip_spaces
                    off = r0
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke cmd_do_cp
                    r0 = 0
                    goto .done
                end
                // touch <file>
                a0 := lbuf
                a1 := llen
                addr @a2, alias_touch
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 5
                    invoke skip_spaces
                    off = r0
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke cmd_do_touch
                    r0 = 0
                    goto .done
                end
                // echo [text]
                a0 := lbuf
                a1 := llen
                addr @a2, alias_echo
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 4
                    invoke skip_spaces
                    off = r0
                    if off <u llen then
                        a0 := pid
                        a1 := lbuf
                        a1 += off
                        a2 := llen
                        a2 -= off
                        invoke pane_out_bytes
                    end
                    a0 := pid
                    addr @a1, msg_nl
                    invoke pane_out_cstr
                    r0 = 0
                    goto .done
                end
                // pwd
                a0 := lbuf
                a1 := llen
                addr @a2, alias_pwd
                invoke match_word
                if r0 ~= 0 then
                    a0 := pid
                    addr @a1, msg_pwd
                    invoke pane_out_cstr
                    r0 = 0
                    goto .done
                end
                // clear / cls
                a0 := lbuf
                a1 := llen
                addr @a2, alias_clear
                invoke match_word
                if r0 ~= 0 then
                    a0 := pid
                    addr @a1, msg_clear_seq
                    invoke pane_out_cstr
                    r0 = 0
                    goto .done
                end
                a0 := lbuf
                a1 := llen
                addr @a2, alias_cls
                invoke match_word
                if r0 ~= 0 then
                    a0 := pid
                    addr @a1, msg_clear_seq
                    invoke pane_out_cstr
                    r0 = 0
                    goto .done
                end
                // uname
                a0 := lbuf
                a1 := llen
                addr @a2, alias_uname
                invoke match_word
                if r0 ~= 0 then
                    a0 := pid
                    addr @a1, msg_uname
                    invoke pane_out_cstr
                    r0 = 0
                    goto .done
                end
                // ps -> status
                a0 := lbuf
                a1 := llen
                addr @a2, alias_ps
                invoke match_word
                if r0 ~= 0 then
                    addr @a0, verb_status
                    a1 = 6
                    a2 := pid
                    a3 = 0
                    invoke send_overseer_verb
                    r0 = 1
                    goto .done
                end
                // man -> help
                a0 := lbuf
                a1 := llen
                addr @a2, alias_man
                invoke match_word
                if r0 ~= 0 then
                    a0 := pid
                    addr @a1, msg_help
                    invoke pane_out_cstr
                    r0 = 0
                    goto .done
                end
                // poweroff / shutdown / halt -> power off
                a0 := lbuf
                a1 := llen
                addr @a2, alias_poweroff
                invoke match_word
                if r0 ~= 0 then
                    addr @a0, verb_poff
                    a1 = 9
                    a2 := pid
                    a3 = 1
                    invoke send_overseer_verb
                    r0 = 1
                    goto .done
                end
                a0 := lbuf
                a1 := llen
                addr @a2, alias_shutdown
                invoke match_word
                if r0 ~= 0 then
                    addr @a0, verb_poff
                    a1 = 9
                    a2 := pid
                    a3 = 1
                    invoke send_overseer_verb
                    r0 = 1
                    goto .done
                end
                a0 := lbuf
                a1 := llen
                addr @a2, hint_halt
                invoke match_word
                if r0 ~= 0 then
                    addr @a0, verb_poff
                    a1 = 9
                    a2 := pid
                    a3 = 1
                    invoke send_overseer_verb
                    r0 = 1
                    goto .done
                end
                // tmux / mux -> panes
                a0 := lbuf
                a1 := llen
                addr @a2, alias_tmux
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 4
                    invoke skip_spaces
                    off = r0
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke cmd_do_mux
                    goto .done
                end
                a0 := lbuf
                a1 := llen
                addr @a2, hint_mux
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 3
                    invoke skip_spaces
                    off = r0
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke cmd_do_mux
                    goto .done
                end
                // ifconfig / ip / net -> network (default to "status" when no subcommand given)
                a0 := lbuf
                a1 := llen
                addr @a2, alias_ifconfig
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 8
                    invoke skip_spaces
                    off = r0
                    if off >=u llen then
                        a0 := pid
                        addr @a1, sub_status
                        a2 = 6
                        invoke cmd_do_net
                        goto .done
                    end
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke cmd_do_net
                    goto .done
                end
                a0 := lbuf
                a1 := llen
                addr @a2, alias_ip
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 2
                    invoke skip_spaces
                    off = r0
                    if off >=u llen then
                        a0 := pid
                        addr @a1, sub_status
                        a2 = 6
                        invoke cmd_do_net
                        goto .done
                    end
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke cmd_do_net
                    goto .done
                end
                a0 := lbuf
                a1 := llen
                addr @a2, hint_net
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 3
                    invoke skip_spaces
                    off = r0
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke cmd_do_net
                    goto .done
                end
                // size -> resize
                a0 := lbuf
                a1 := llen
                addr @a2, hint_size
                invoke match_word
                if r0 ~= 0 then
                    a0 := lbuf
                    a1 := llen
                    a2 = 4
                    invoke skip_spaces
                    off = r0
                    a0 := pid
                    a1 := lbuf
                    a1 += off
                    a2 := llen
                    a2 -= off
                    invoke cmd_do_size
                    r0 = 0
                    goto .done
                end

                a0 := pid
                addr @a1, msg_unknown
                invoke pane_out_cstr
                r0 = 0
                goto .done
            .done:
            end
            ret
        end

    // ========================================================================
    // Input State Machine (Ctrl-A prefix, Ctrl-C, 25 ms ESC disambiguation)
    // ========================================================================

    // handle_input_byte(arg0=bch)
    align 4
    handle_input_byte:
        do
            let bch @ abi.s0, pid @ abi.s1, p_ptr @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                bch = a0
                addr @t0, mux_ctx
                pid:32 = mem32[t0 + mux.MuxCtx.active_pane]

                // ---- 0. Interactive AI broker confirmation gate (`fs.write [y/N]`) ----
                addr @t0, confirm_pending
                t1 = mem64[t0]
                if t1 ~= 0 then
                    t1 = 0
                    mem64[t0] = t1
                    addr @t0, pending_tool_pane
                    p_ptr = mem64[t0]                   // reuse p_ptr as prompt pane_id
                    if bch == 'y' then
                        goto .confirm_yes
                    elseif bch == 'Y' then
                    .confirm_yes:
                        a0 := p_ptr
                        addr @a1, msg_yes_nl
                        invoke pane_out_cstr
                        addr @t0, agent_last_ch
                        t1 = 10
                        mem64[t0] = t1

                        addr @a0, pending_tool_path
                        addr @t0, pending_tool_path_len
                        a1 = mem64[t0]
                        addr @a2, pending_tool_content
                        addr @t0, pending_tool_content_len
                        a3 = mem64[t0]
                        invoke gfs.fs_write
                        if r0 == err.OK then
                            // Build "wrote <N> B" in tmp_buf
                            addr @a0, tmp_buf
                            a1 = 0
                            movi @a2, 500
                            addr @a3, str_brk_wr1
                            invoke buf_append_cstr
                            p_ptr = r0
                            addr @t0, pending_tool_content_len
                            a0 = mem64[t0]
                            addr @a1, tmp_buf
                            a1 += p_ptr
                            invoke ucon.u64_to_dec
                            p_ptr += r0
                            addr @a0, tmp_buf
                            a1 := p_ptr
                            movi @a2, 500
                            addr @a3, str_brk_wr2
                            invoke buf_append_cstr
                            p_ptr = r0

                            addr @t0, pending_tool_turn
                            a0 = mem64[t0]
                            addr @a1, pending_tool_id
                            addr @t0, pending_tool_id_len
                            a2 = mem64[t0]
                            a3 = 1
                            addr @a4, tmp_buf
                            a5 := p_ptr
                            invoke send_tool_result
                        else
                            addr @t0, pending_tool_turn
                            a0 = mem64[t0]
                            addr @a1, pending_tool_id
                            addr @t0, pending_tool_id_len
                            a2 = mem64[t0]
                            a3 = 0
                            addr @a4, str_brk_wrerr
                            invoke send_tool_result_cstr
                        end
                    else
                        a0 := p_ptr
                        addr @a1, msg_no_nl
                        invoke pane_out_cstr
                        addr @t0, agent_last_ch
                        t1 = 10
                        mem64[t0] = t1

                        addr @t0, pending_tool_turn
                        a0 = mem64[t0]
                        addr @a1, pending_tool_id
                        addr @t0, pending_tool_id_len
                        a2 = mem64[t0]
                        a3 = 0
                        addr @a4, str_brk_userdn
                        invoke send_tool_result_cstr
                    end
                    goto .done
                end

                // ---- 1. Ctrl-A prefix dispatch ----
                addr @t0, ctrl_a_pending
                t1 = mem64[t0]
                if t1 ~= 0 then
                    t1 = 0
                    mem64[t0] = t1
                    if bch == 'r' then
                        goto .ctrl_a_right
                    elseif bch == 'v' then
                    .ctrl_a_right:
                        addr @a0, mux_ctx
                        a1 = mux.PANE_REPL
                        a2 = 0
                        invoke mux.mux_split
                        if r0 >=s 0 then
                            pid = r0
                            invoke broadcast_pane_resizes
                            a0 := pid
                            invoke emit_prompt
                        end
                        addr @t0, mux_ctx
                        t1 = 1
                        mem32[t0 + mux.MuxCtx.mux_mode]   = t1:32
                        mem32[t0 + mux.MuxCtx.dirty]      = t1:32
                        mem32[t0 + mux.MuxCtx.force_full] = t1:32
                        invoke flush_mux_frame
                        goto .done
                    elseif bch == 'd' then
                        goto .ctrl_a_down
                    elseif bch == 'h' then
                    .ctrl_a_down:
                        addr @a0, mux_ctx
                        a1 = mux.PANE_REPL
                        a2 = 1
                        invoke mux.mux_split
                        if r0 >=s 0 then
                            pid = r0
                            invoke broadcast_pane_resizes
                            a0 := pid
                            invoke emit_prompt
                        end
                        addr @t0, mux_ctx
                        t1 = 1
                        mem32[t0 + mux.MuxCtx.mux_mode]   = t1:32
                        mem32[t0 + mux.MuxCtx.dirty]      = t1:32
                        mem32[t0 + mux.MuxCtx.force_full] = t1:32
                        invoke flush_mux_frame
                        goto .done
                    elseif bch == 'm' then
                        addr @t0, mux_ctx
                        t1:32 = mem32[t0 + mux.MuxCtx.mux_mode]
                        if t1 == 0 then
                            t1 = 1
                            mem32[t0 + mux.MuxCtx.mux_mode]   = t1:32
                            mem32[t0 + mux.MuxCtx.dirty]      = t1:32
                            mem32[t0 + mux.MuxCtx.force_full] = t1:32
                            invoke flush_mux_frame
                        else
                            t1 = 0
                            mem32[t0 + mux.MuxCtx.mux_mode] = t1:32
                            addr @a0, msg_mux_off
                            invoke ucon.con_write_cstr
                            addr @a0, msg_prompt
                            invoke ucon.con_write_cstr
                        end
                        goto .done
                    elseif bch == 'q' then
                        addr @t0, mux_ctx
                        t1:32 = mem32[t0 + mux.MuxCtx.mux_mode]
                        if t1 ~= 0 then
                            t1 = 0
                            mem32[t0 + mux.MuxCtx.mux_mode] = t1:32
                            addr @a0, msg_mux_off
                            invoke ucon.con_write_cstr
                            addr @a0, msg_prompt
                            invoke ucon.con_write_cstr
                        end
                        goto .done
                    elseif bch == 'n' then
                        addr @a0, mux_ctx
                        a1 = 1
                        invoke mux.mux_focus_cycle
                        if r0 ~= pid then
                            p_ptr = r0
                            a0 := pid
                            a1 = pcon.CON_OP_FOCUS
                            a2 = 0
                            a3 = 0
                            a4 = 0
                            invoke send_pane_ctrl
                            a0 := p_ptr
                            a1 = pcon.CON_OP_FOCUS
                            a2 = 0
                            a3 = 0
                            a4 = 1
                            invoke send_pane_ctrl
                        end
                        invoke arm_draw_timer
                        goto .done
                    elseif bch == 'p' then
                        addr @a0, mux_ctx
                        a1 = -1
                        invoke mux.mux_focus_cycle
                        if r0 ~= pid then
                            p_ptr = r0
                            a0 := pid
                            a1 = pcon.CON_OP_FOCUS
                            a2 = 0
                            a3 = 0
                            a4 = 0
                            invoke send_pane_ctrl
                            a0 := p_ptr
                            a1 = pcon.CON_OP_FOCUS
                            a2 = 0
                            a3 = 0
                            a4 = 1
                            invoke send_pane_ctrl
                        end
                        invoke arm_draw_timer
                        goto .done
                    elseif bch == 'a' then
                        addr @a0, mux_ctx
                        invoke mux.mux_find_or_open_ai
                        invoke broadcast_pane_resizes
                        invoke arm_draw_timer
                        goto .done
                    elseif bch == 'x' then
                        invoke close_active_pane_action
                        if r0 >=s 0 then
                            addr @t0, mux_ctx
                            t1:32 = mem32[t0 + mux.MuxCtx.mux_mode]
                            if t1 == 0 then
                                pid = r0
                                p_ptr:32 = mem32[t0 + mux.MuxCtx.active_pane]
                                a0 := p_ptr
                                addr @a1, msg_mux_closed
                                invoke pane_out_cstr
                                addr @t0, tmp_buf
                                t1 = pid
                                t1 += '0'
                                mem8[t0] = t1
                                t1 = 10
                                mem8[t0 + 1] = t1
                                a0 := p_ptr
                                addr @a1, tmp_buf
                                a2 = 2
                                invoke pane_out_bytes
                                t0 = p_ptr
                                movi @t1, mux.Pane.SIZE
                                t0 *= t1
                                addr @t1, mux_panes
                                t1 += t0
                                t0:32 = mem32[t1 + mux.Pane.kind]
                                if t0 ~= mux.PANE_PROC then
                                    a0 := p_ptr
                                    invoke emit_prompt
                                end
                            else
                                invoke flush_mux_frame
                            end
                        end
                        goto .done
                    elseif bch == '?' then
                        a0 := pid
                        addr @a1, msg_mux_keys
                        invoke pane_out_cstr
                        goto .done
                    elseif bch == 1 then
                        // Ctrl-A Ctrl-A -> send literal 0x01 to focused pane!
                        goto .forward_pane
                    else
                        goto .done
                    end
                end

                // ---- 2. ESC / CSI disambiguation (25 ms timer) ----
                addr @t0, esc_state
                t1 = mem64[t0]
                if t1 == 1 then
                    // Cancel pending 25 ms ESC timer
                    addr @a0, esc_timer_req
                    a2 = mem64[a0]
                    if a2 ~= 0 then
                        t1 = 0
                        mem64[a0] = t1
                        a0 = sc.SYS_PORT_CANCEL
                        addr @t0, port_h
                        a1 = mem64[t0]
                        invoke usys.u_syscall5
                    end
                    addr @t0, esc_state
                    if bch == '[' then
                        t1 = 2
                        mem64[t0] = t1
                        goto .done
                    else
                        t1 = 0
                        mem64[t0] = t1
                    end
                elseif t1 == 2 then
                    // Consume CSI params until final byte 0x40..0x7E
                    if bch >=u 0x40 then
                        if bch <=u 0x7e then
                            t1 = 0
                            mem64[t0] = t1
                        end
                    end
                    goto .done
                end

                // ---- 3. Global control keys ----
                if bch == 1 then
                    // Ctrl-A prefix!
                    addr @t0, ctrl_a_pending
                    t1 = 1
                    mem64[t0] = t1
                    goto .done
                elseif bch == 3 then
                    // Ctrl-C: CON_OP_CANCEL to child proc, or cancel current line
                    t0 = pid
                    movi @t1, mux.Pane.SIZE
                    t0 *= t1
                    addr @p_ptr, mux_panes
                    p_ptr += t0
                    t0 = mem64[p_ptr + mux.Pane.h_ctl]
                    if t0 ~= 0 then
                        addr @t0, cancel_seq
                        t1 = mem64[t0]
                        t1 += 1
                        mem64[t0] = t1
                        a0 := pid
                        a1 = pcon.CON_OP_CANCEL
                        a2 = 0
                        a3 = 0
                        a4 := t1
                        invoke send_pane_ctrl
                    else
                        t1 = 0
                        mem32[p_ptr + mux.Pane.line_len] = t1:32
                        a0 := pid
                        addr @a1, msg_ctrl_c
                        invoke pane_out_cstr
                        a0 := pid
                        invoke emit_prompt
                    end
                    goto .done
                elseif bch == 27 then
                    // Bare ESC: arm 25 ms disambiguation timer
                    addr @t0, esc_state
                    t1 = 1
                    mem64[t0] = t1
                    invoke uuser.g_clock_mono
                    movi @t1, ESC_DISAMBIG_NS
                    r0 += t1
                    a2 := r0
                    a0 = sc.SYS_PORT_TIMER
                    addr @t0, port_h
                    a1 = mem64[t0]
                    a3 = KEY_TIMER_ESC
                    a4 = 0
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        addr @t0, esc_timer_req
                        mem64[t0] = r0
                    end
                    goto .done
                end

                // ---- 4. Forward raw bytes to child PANE_PROC if attached ----
            .forward_pane:
                t0 = pid
                movi @t1, mux.Pane.SIZE
                t0 *= t1
                addr @p_ptr, mux_panes
                p_ptr += t0
                t0 = mem64[p_ptr + mux.Pane.h_io]
                if t0 ~= 0 then
                    addr @a2, one_byte
                    mem8[a2] = bch
                    a0 = sc.SYS_STREAM_WRITE
                    a1 = mem64[p_ptr + mux.Pane.h_io]
                    a3 = 1
                    a4 = 0
                    invoke usys.u_syscall5
                    goto .done
                end

                // ---- 5. Interactive line editing for built-in REPL / AI pane ----
                if bch == 13 then
                    goto .do_enter
                elseif bch == 10 then
                .do_enter:
                    a0 := pid
                    addr @a1, msg_nl
                    invoke pane_out_cstr
                    a0 := pid
                    invoke dispatch_line
                    // Reset line_len of the pane that ran the command
                    t1 = 0
                    mem32[p_ptr + mux.Pane.line_len] = t1:32
                    if r0 == 0 then
                        addr @t0, mux_ctx
                        a0:32 = mem32[t0 + mux.MuxCtx.active_pane]
                        invoke emit_prompt
                    end
                elseif bch == 8 then
                    goto .do_bs
                elseif bch == 127 then
                .do_bs:
                    t1:32 = mem32[p_ptr + mux.Pane.line_len]
                    if t1 ~= 0 then
                        t1 -= 1
                        mem32[p_ptr + mux.Pane.line_len] = t1:32
                        a0 := pid
                        addr @a1, msg_bs
                        invoke pane_out_cstr
                    end
                elseif bch >=u 32 then
                    if bch <=u 126 then
                        t1:32 = mem32[p_ptr + mux.Pane.line_len]
                        movi @t0, mux.LINE_CAP - 1
                        if t1 <u t0 then
                            t0 = pid
                            movi @a0, mux.LINE_CAP
                            t0 *= a0
                            addr @a0, mux_lines
                            a0 += t0
                            mem8[a0 + t1] = bch
                            t1 += 1
                            mem32[p_ptr + mux.Pane.line_len] = t1:32
                            addr @a1, one_byte
                            mem8[a1] = bch
                            a0 := pid
                            a2 = 1
                            invoke pane_out_bytes
                        end
                    end
                end
            .done:
            end
            ret
        end

    // drain_console() — non-blocking drain of H_SHELL_CONSOLE RX
    align 4
    drain_console:
        do
            let nread @ abi.s0, idx @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, align 16
            .loop:
                a0 = sc.SYS_STREAM_READ
                movi @a1, pcon.H_SHELL_CONSOLE
                addr @a2, rx_chunk
                a3 = 64
                invoke usys.u_syscall5
                t0 = err.ERR_AGAIN
                if r1 == t0 then
                    goto .done
                end
                if r1 ~= err.OK then
                    a0 = sc.SYS_PROC_EXIT
                    a1 = 1
                    invoke usys.u_syscall5
                end
                nread = r0
                idx = 0
                while idx <u nread do
                    addr @t0, rx_chunk
                    a0 = mem8[t0 + idx]
                    invoke handle_input_byte
                    idx += 1
                end
                goto .loop
            .done:
            end
            ret
        end

    // ========================================================================
    // Entry Point & Single Non-Blocking Port Event Loop
    // ========================================================================

_start:
    do
        let drained @ abi.s0, i @ abi.s1, ev_ptr @ abi.s2, key @ abi.s3
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

        // 0a. Preserve entry_arg (restart_count from PID 1 overseer) before any syscall clobbers a0!
        addr @t0, shell_restart_count
        mem64[t0] = a0

        // 0b. Probe optional pre-wired Slots 5..8 BEFORE calling SYS_PORT_CREATE (avoid slot collision!)
        addr @t0, pending_spawn_pane
        t1 = -1
        mem64[t0] = t1
        addr @t0, agent_last_ch
        t1 = 10
        mem64[t0] = t1

        a0 = sc.SYS_HANDLE_INSPECT
        movi @a1, pcon.H_SHELL_AGENT
        a2 = 0
        invoke usys.u_syscall5
        addr @t0, has_agent
        if r1 == err.OK then
            t1 = 1
        else
            t1 = 0
        end
        mem64[t0] = t1

        a0 = sc.SYS_HANDLE_INSPECT
        movi @a1, pcon.H_SHELL_NETD
        a2 = 0
        invoke usys.u_syscall5
        addr @t0, netd_ok
        if r1 == err.OK then
            t1 = 1
        else
            t1 = 0
        end
        mem64[t0] = t1

        a0 = sc.SYS_HANDLE_INSPECT
        movi @a1, pcon.H_SHELL_GFS_ROOT
        a2 = 0
        invoke usys.u_syscall5
        addr @t0, has_gfs
        if r1 == err.OK then
            t1 = 1
        else
            t1 = 0
        end
        mem64[t0] = t1

        a0 = sc.SYS_HANDLE_INSPECT
        movi @a1, pcon.H_SHELL_INIT_LUA
        a2 = 0
        invoke usys.u_syscall5
        addr @t0, has_init_lua
        if r1 == err.OK then
            t1 = 1
        else
            a0 = err.ERR_ACCESS
            if r1 == a0 then
                t1 = 1
            else
                t1 = 0
            end
        end
        mem64[t0] = t1

        // 1. Create single event Port (capacity 32)
        a0 = sc.SYS_PORT_CREATE
        movi @a1, pcon.H_SLOT_SELF_JOB
        a2 = 32
        a3 = 0
        invoke usys.u_syscall5
        addr @t0, port_h
        mem64[t0] = r0

        // 1b. Initialize GFS adapter with dedicated private 4-slot fs_port_h if Slot 7 is wired!
        addr @t0, has_gfs
        t1 = mem64[t0]
        if t1 ~= 0 then
            movi @a0, pcon.H_SHELL_GFS_ROOT
            invoke gfs.fs_init
            if r0 ~= err.OK then
                addr @t0, has_gfs
                t1 = 0
                mem64[t0] = t1
            end
        end

        // 2. Bind H_SHELL_CONSOLE (SIG_READABLE, key=1)
        a0 = sc.SYS_PORT_BIND
        addr @t0, port_h
        a1 = mem64[t0]
        movi @a2, pcon.H_SHELL_CONSOLE
        a3 = ipc.SIG_READABLE
        a4 = KEY_CONSOLE
        a5 = 0
        invoke usys.u_syscall5

        // 3. Bind H_SHELL_OVERSEER (SIG_READABLE, key=2)
        a0 = sc.SYS_PORT_BIND
        addr @t0, port_h
        a1 = mem64[t0]
        movi @a2, pcon.H_SHELL_OVERSEER
        a3 = ipc.SIG_READABLE
        a4 = KEY_OVERSEER
        a5 = 0
        invoke usys.u_syscall5

        // 4. Bind optional H_SHELL_AGENT (SIG_READABLE, key=3) only if pre-wired
        addr @t0, has_agent
        t1 = mem64[t0]
        if t1 ~= 0 then
            a0 = sc.SYS_PORT_BIND
            addr @t0, port_h
            a1 = mem64[t0]
            movi @a2, pcon.H_SHELL_AGENT
            a3 = ipc.SIG_READABLE
            a4 = KEY_AGENT
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                addr @t0, has_agent
                t1 = 0
                mem64[t0] = t1
            end
        end

        // 4b. Bind optional H_SHELL_NETD (SIG_READABLE | SIG_PEER_CLOSED, key=6) only if pre-wired
        addr @t0, netd_ok
        t1 = mem64[t0]
        if t1 ~= 0 then
            a0 = sc.SYS_PORT_BIND
            addr @t0, port_h
            a1 = mem64[t0]
            movi @a2, pcon.H_SHELL_NETD
            a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
            a4 = KEY_NETD
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                addr @t0, netd_ok
                t1 = 0
                mem64[t0] = t1
            end
        end

        // 5b. Initialize Kahlua Lua 5.5 VM backed by a 1 MiB VmObj heap!
        a0 = sc.SYS_VMOBJ_CREATE
        movi @a1, pcon.H_SLOT_SELF_JOB
        movi @a2, 1048576
        a3 = 0
        invoke usys.u_syscall5
        if r1 == err.OK then
            a2 := r0
            movi @a0, pcon.H_SLOT_SELF_SPACE
            a1 = 0
            a3 = 0
            movi @a4, 1048576
            a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
            invoke usys.u_sys_vm_map
            if r1 == err.OK then
                a1 := r0
                addr @a0, kahlua_vm
                movi @a2, 1048576
                invoke klua.kahlua_init
                if r0 == 0 then
                    addr @a0, kahlua_vm
                    addr @a1, shell_kahlua_host_dispatch
                    invoke klua.kahlua_set_host_dispatch
                    addr @a0, kahlua_vm
                    addr @a1, str_nat_mcnt
                    a2 = 10                             // "pane_count"
                    a3 = 100
                    invoke klua.kahlua_register_native
                    addr @a0, kahlua_vm
                    addr @a1, str_nat_mspl
                    a2 = 10                             // "split_pane"
                    a3 = 101
                    invoke klua.kahlua_register_native
                    addr @a0, kahlua_vm
                    addr @a1, str_nat_up
                    a2 = 9                              // "uptime_ms"
                    a3 = 102
                    invoke klua.kahlua_register_native
                    addr @a0, kahlua_vm
                    addr @a1, str_nat_fsls
                    a2 = 10                             // "list_files"
                    a3 = 103
                    invoke klua.kahlua_register_native
                    addr @a0, kahlua_vm
                    addr @a1, str_nat_fsrd
                    a2 = 9                              // "read_file"
                    a3 = 104
                    invoke klua.kahlua_register_native
                    addr @a0, kahlua_vm
                    addr @a1, str_nat_fswr
                    a2 = 10                             // "write_file"
                    a3 = 105
                    invoke klua.kahlua_register_native
                    addr @a0, kahlua_vm
                    addr @a1, str_nat_fsrm
                    a2 = 11                             // "delete_file"
                    a3 = 106
                    invoke klua.kahlua_register_native
                    addr @a0, kahlua_vm
                    addr @a1, str_nat_mfoc
                    a2 = 10                             // "focus_pane"
                    a3 = 107
                    invoke klua.kahlua_register_native
                    addr @a0, kahlua_vm
                    addr @a1, str_nat_mkdir
                    a2 = 11                             // "make_folder"
                    a3 = 108
                    invoke klua.kahlua_register_native
                    addr @a0, kahlua_vm
                    addr @a1, str_nat_ren
                    a2 = 11                             // "rename_file"
                    a3 = 109
                    invoke klua.kahlua_register_native
                    addr @t0, kahlua_ready
                    t1 = 1
                    mem64[t0] = t1
                end
            end
        end

        // 5. Wire MuxCtx pointers & initialize 8-pane multiplexer (starts in clean line mode!)
        addr @t0, mux_ctx
        addr @t1, mux_panes
        mem64[t0 + mux.MuxCtx.panes]     = t1
        addr @t1, mux_cells
        mem64[t0 + mux.MuxCtx.cells]     = t1
        addr @t1, mux_scroll
        mem64[t0 + mux.MuxCtx.scroll]    = t1
        addr @t1, mux_vts
        mem64[t0 + mux.MuxCtx.vts]       = t1
        addr @t1, mux_front
        mem64[t0 + mux.MuxCtx.front_buf] = t1
        addr @t1, mux_back
        mem64[t0 + mux.MuxCtx.back_buf]  = t1
        addr @t1, mux_lines
        mem64[t0 + mux.MuxCtx.lines]     = t1
        addr @t1, mux_hists
        mem64[t0 + mux.MuxCtx.hists]     = t1

        addr @a0, mux_ctx
        invoke mux.mux_init

        // 6. Print initial banner, auto-load /init.lua (with Safe Mode!), & emit prompt!
        a0 = 0
        addr @a1, msg_banner
        invoke pane_out_cstr
        invoke shell_run_init_lua
        addr @t0, mux_ctx
        a0:32 = mem32[t0 + mux.MuxCtx.active_pane]
        invoke emit_prompt

        // 7. Single Non-Blocking Port Event Loop (0% CPU idle in SYS_PORT_WAIT!)
    .event_loop:
        invoke drain_console
        invoke drain_overseer
        invoke drain_agent
        invoke drain_netd

        a0 = sc.SYS_PORT_WAIT
        addr @t0, port_h
        a1 = mem64[t0]
        addr @a2, ev_buf
        a3 = 8
        a4 = 0
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            goto .event_loop
        end
        drained = r0
        i = 0
        while i <u drained do
            ev_ptr = i
            ev_ptr <<= 6                            // PortEvent.SIZE == 64
            addr @t0, ev_buf
            ev_ptr += t0
            key = mem64[ev_ptr + ipc.PortEvent.user_key]

            if key == KEY_CONSOLE then
                invoke drain_console
            elseif key == KEY_OVERSEER then
                invoke drain_overseer
            elseif key == KEY_AGENT then
                invoke drain_agent
            elseif key == KEY_NETD then
                invoke drain_netd
            elseif key == KEY_TIMER_DRAW then
                addr @t0, draw_timer_armed
                t1 = 0
                mem64[t0] = t1
                invoke flush_mux_frame
            elseif key == KEY_TIMER_ESC then
                addr @t0, esc_timer_req
                t1 = 0
                mem64[t0] = t1
                addr @t0, esc_state
                t1 = mem64[t0]
                if t1 == 1 then
                    t1 = 0
                    mem64[t0] = t1
                end
            elseif key >=u KEY_PANE_IO_BASE then
                if key <u KEY_PANE_CTL_BASE then
                    a0 = key
                    a0 -= KEY_PANE_IO_BASE
                    invoke drain_child_pane_io
                elseif key <u KEY_PANE_PROC_BASE then
                    a0 = key
                    a0 -= KEY_PANE_CTL_BASE
                    invoke drain_child_pane_ctl
                else
                    a0 = key
                    a0 -= KEY_PANE_PROC_BASE
                    invoke handle_child_pane_exit
                end
            end
            i += 1
        end
        goto .event_loop
    end

emit mem.text
emit uuser.text
emit ucon.text
emit storage.text
emit errt.text
emit vt.text
emit ansi.text
emit mux.text
emit gfs.text
emit klua.text
end
