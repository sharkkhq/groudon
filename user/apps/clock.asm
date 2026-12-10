// user/apps/clock.asm — Ruby Standalone Pane Clock Demo (GEX_KIND_USER, 100% PIC, Dual-Arch)
// Strictly confined child pane application:
//   - Uses ONLY Slots 0..2 (Self Proc/VmSpace/Job), Slot 4 (H_PANE_CONSOLE), Slot 5 (H_PANE_CTL).
//   - Single Port (capacity 16): binds H_PANE_CONSOLE (key=1), H_PANE_CTL (key=2), 250 ms timer (key=3).
//   - Interactive keys: 'q'/'Q'/Ctrl-C/Ctrl-D = clean exit, 'i' = handle confinement audit, '!' = null-deref crash test.

import "l0/types.asm" as typ
import "l0/ipc_types.asm" as ipc
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "user/lib/system_calls.asm" as usys
import "user/lib/helpers.asm" as uuser
import "user/lib/console.asm" as ucon
import "user/lib/console_messages.asm" as pcon

if_arch x86
    bits 64
end

export _start

KEY_CONSOLE = 1
KEY_CTL     = 2
KEY_TIMER   = 3

TICK_NS     = 250000000

region rodata, alloc, align=8
    msg_online:   byte "[clock] online (q=quit, i=inspect handles, Ctrl-C=cancel)\n", 0
    msg_bye:      byte "[clock] bye\n", 0
    msg_tick_pre: byte "[clock] tick=", 0
    msg_uptime:   byte " uptime=", 0
    msg_ms_size:  byte "ms size=", 0
    msg_resized:  byte "[clock] resized ", 0
    msg_conf_s3:  byte "[clock] confinement s3=", 0
    msg_conf_s4:  byte " s4=", 0
    msg_conf_s5:  byte " s5=", 0
    msg_conf_s6:  byte " s6=", 0
    msg_conf_s7:  byte " s7=", 0
    msg_x:        byte "x", 0
    msg_nl:       byte "\n", 0
end

region bss, write, nobits, align=16
    port_h:      reserve u64
    cols:        reserve u64
    rows:        reserve u64
    tick_count:  reserve u64
    ev_buf:      reserve u8[8 * ipc.PortEvent.SIZE]
    rx_chunk:    reserve u8[256]
    chan_desc:   reserve u8[ipc.ChanMsgDesc.SIZE]
    con_ctrl_rx: reserve u8[pcon.ConCtrlFrame.SIZE]
    rx_handles:  reserve u64[8]
    fmt_buf:     reserve u8[256]
    conf_chars:  reserve u8[8]
end

region text, exec, align=16

    // buf_append_cstr(arg0=dst_base, arg1=pos, arg2=cstr) -> ret0=new_pos
    align 4
    buf_append_cstr:
        do
            let dst @ abi.arg0, pos @ abi.arg1, s @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            t0 = 0
            while pos <u 255 do
                t1 = mem8[s + t0]
                if t1 == 0 then
                    break
                end
                mem8[dst + pos] = t1
                pos += 1
                t0 += 1
            end
            r0 := pos
            ret
        end

    // buf_append_u64(arg0=dst_base, arg1=pos, arg2=val) -> ret0=new_pos
    align 4
    buf_append_u64:
        do
            let dst @ abi.s0, pos @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0
            frame save abi.lr, abi.s0, abi.s1, align 16
                dst = a0
                pos = a1
                if pos >u 235 then
                    r0 := pos
                    goto .done
                end
                a0 := a2
                a1 := dst
                a1 += pos
                invoke ucon.u64_to_dec
                r0 += pos
            .done:
            end
            ret
        end

    // bye_and_exit() — prints "[clock] bye\n" and exits cleanly with status 0
    align 4
    bye_and_exit:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1
            frame save abi.lr, align 16
                addr @a0, msg_bye
                invoke ucon.con_write_cstr
                a0 = sc.SYS_PROC_EXIT
                a1 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // arm_tick_timer_from(arg0=now_ns) — arms 250 ms repeating timer (KEY_TIMER)
    align 4
    arm_tick_timer_from:
        do
            let deadline @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                deadline = a0
                movi @t1, TICK_NS
                deadline += t1
                a0 = sc.SYS_PORT_TIMER
                addr @t0, port_h
                a1 = mem64[t0]
                a2 := deadline
                a3 = KEY_TIMER
                a4 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // on_tick() — reads SYS_CLOCK_MONOTONIC, prints tick/uptime/size line, re-arms 250 ms timer
    align 4
    on_tick:
        do
            let now_ns @ abi.s0, uptime_ms @ abi.s1, pos @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                a0 = sc.SYS_CLOCK_MONOTONIC
                invoke usys.u_syscall5
                now_ns = r0

                addr @t0, tick_count
                a2 = mem64[t0]
                a2 += 1
                mem64[t0] = a2

                a0 := now_ns
                movi @a1, 1000000
                invoke uuser.g_udiv_u64
                uptime_ms = r0

                pos = 0
                addr @a0, fmt_buf
                a1 := pos
                addr @a2, msg_tick_pre
                invoke buf_append_cstr
                pos = r0

                addr @a0, fmt_buf
                a1 := pos
                addr @t0, tick_count
                a2 = mem64[t0]
                invoke buf_append_u64
                pos = r0

                addr @a0, fmt_buf
                a1 := pos
                addr @a2, msg_uptime
                invoke buf_append_cstr
                pos = r0

                addr @a0, fmt_buf
                a1 := pos
                a2 := uptime_ms
                invoke buf_append_u64
                pos = r0

                addr @a0, fmt_buf
                a1 := pos
                addr @a2, msg_ms_size
                invoke buf_append_cstr
                pos = r0

                addr @a0, fmt_buf
                a1 := pos
                addr @t0, cols
                a2 = mem64[t0]
                invoke buf_append_u64
                pos = r0

                addr @a0, fmt_buf
                a1 := pos
                addr @a2, msg_x
                invoke buf_append_cstr
                pos = r0

                addr @a0, fmt_buf
                a1 := pos
                addr @t0, rows
                a2 = mem64[t0]
                invoke buf_append_u64
                pos = r0

                addr @a0, fmt_buf
                a1 := pos
                addr @a2, msg_nl
                invoke buf_append_cstr
                pos = r0

                addr @a0, fmt_buf
                a1 := pos
                invoke ucon.con_write_all

                a0 := now_ns
                invoke arm_tick_timer_from
            end
            ret
        end

    // print_resized() — prints "[clock] resized <cols>x<rows>\n"
    align 4
    print_resized:
        do
            let pos @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, abi.s0, align 16
                pos = 0
                addr @a0, fmt_buf
                a1 := pos
                addr @a2, msg_resized
                invoke buf_append_cstr
                pos = r0

                addr @a0, fmt_buf
                a1 := pos
                addr @t0, cols
                a2 = mem64[t0]
                invoke buf_append_u64
                pos = r0

                addr @a0, fmt_buf
                a1 := pos
                addr @a2, msg_x
                invoke buf_append_cstr
                pos = r0

                addr @a0, fmt_buf
                a1 := pos
                addr @t0, rows
                a2 = mem64[t0]
                invoke buf_append_u64
                pos = r0

                addr @a0, fmt_buf
                a1 := pos
                addr @a2, msg_nl
                invoke buf_append_cstr
                pos = r0

                addr @a0, fmt_buf
                a1 := pos
                invoke ucon.con_write_all
            end
            ret
        end

    // inspect_confinement() — probes Slots 3..7 via SYS_HANDLE_INSPECT and prints confinement audit
    // Excludes our own self-created port_h (which occupies an empty startup slot, e.g. Slot 3).
    align 4
    inspect_confinement:
        do
            let slot @ abi.s0, h @ abi.s1, pos @ abi.s2, own_port @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                addr @t0, port_h
                own_port = mem64[t0]

                slot = 3
                while slot <=u 7 do
                    h = 1
                    h <<= 16
                    h |= slot

                    a0 = sc.SYS_HANDLE_INSPECT
                    a1 := h
                    a2 = 0
                    invoke usys.u_syscall5

                    t1 = '0'
                    if h ~= own_port then
                        if r1 == err.OK then
                            t1 = '1'
                        else
                            t0 = err.ERR_ACCESS
                            if r1 == t0 then
                                t1 = '1'
                            end
                        end
                    end
                    t0 = slot
                    t0 -= 3
                    addr @a0, conf_chars
                    mem8[a0 + t0] = t1
                    slot += 1
                end

                pos = 0
                addr @a0, fmt_buf
                a1 := pos
                addr @a2, msg_conf_s3
                invoke buf_append_cstr
                pos = r0
                addr @t0, conf_chars
                t1 = mem8[t0 + 0]
                addr @a0, fmt_buf
                mem8[a0 + pos] = t1
                pos += 1

                a1 := pos
                addr @a2, msg_conf_s4
                invoke buf_append_cstr
                pos = r0
                addr @t0, conf_chars
                t1 = mem8[t0 + 1]
                addr @a0, fmt_buf
                mem8[a0 + pos] = t1
                pos += 1

                a1 := pos
                addr @a2, msg_conf_s5
                invoke buf_append_cstr
                pos = r0
                addr @t0, conf_chars
                t1 = mem8[t0 + 2]
                addr @a0, fmt_buf
                mem8[a0 + pos] = t1
                pos += 1

                a1 := pos
                addr @a2, msg_conf_s6
                invoke buf_append_cstr
                pos = r0
                addr @t0, conf_chars
                t1 = mem8[t0 + 3]
                addr @a0, fmt_buf
                mem8[a0 + pos] = t1
                pos += 1

                a1 := pos
                addr @a2, msg_conf_s7
                invoke buf_append_cstr
                pos = r0
                addr @t0, conf_chars
                t1 = mem8[t0 + 4]
                addr @a0, fmt_buf
                mem8[a0 + pos] = t1
                pos += 1

                a1 := pos
                addr @a2, msg_nl
                invoke buf_append_cstr
                pos = r0

                addr @a0, fmt_buf
                a1 := pos
                invoke ucon.con_write_all
            end
            ret
        end

    // handle_console_byte(arg0=cbyte)
    align 4
    handle_console_byte:
        do
            let cbyte @ abi.s0
            let a0 @ abi.arg0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                cbyte = a0
                if cbyte == 'q' then
                    invoke bye_and_exit
                elseif cbyte == 'Q' then
                    invoke bye_and_exit
                elseif cbyte == 3 then
                    invoke bye_and_exit
                elseif cbyte == 4 then
                    invoke bye_and_exit
                elseif cbyte == 'i' then
                    invoke inspect_confinement
                elseif cbyte == '!' then
                    // Deliberate NULL dereference for child fault isolation testing
                    t0 = 0
                    t1 = mem64[t0]
                end
            end
            ret
        end

    // drain_console() — drains H_PANE_CONSOLE non-blockingly; exits on EOF / peer close
    align 4
    drain_console:
        do
            let nread @ abi.s0, idx @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, align 16
            .loop:
                a0 = sc.SYS_STREAM_READ
                movi @a1, pcon.H_PANE_CONSOLE
                addr @a2, rx_chunk
                a3 = 256
                invoke usys.u_syscall5
                t0 = err.ERR_AGAIN
                if r1 == t0 then
                    goto .done
                end
                if r1 ~= err.OK then
                    invoke bye_and_exit
                end
                if r0 == 0 then
                    invoke bye_and_exit
                end
                nread = r0
                idx = 0
                while idx <u nread do
                    addr @t0, rx_chunk
                    a0 = mem8[t0 + idx]
                    invoke handle_console_byte
                    idx += 1
                end
                goto .loop
            .done:
            end
            ret
        end

    // drain_ctl() — drains 16-byte ConCtrlFrame messages from H_PANE_CTL
    align 4
    drain_ctl:
        do
            let nbytes @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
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
                movi @a1, pcon.H_PANE_CTL
                addr @a2, chan_desc
                invoke usys.u_syscall5
                t0 = err.ERR_AGAIN
                if r1 == t0 then
                    goto .done
                end
                if r1 ~= err.OK then
                    invoke bye_and_exit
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
                    if t1 == pcon.CON_OP_RESIZE then
                        t1 = mem16[t0 + pcon.ConCtrlFrame.a16]
                        addr @a0, cols
                        mem64[a0] = t1
                        t1 = mem16[t0 + pcon.ConCtrlFrame.b16]
                        addr @a0, rows
                        mem64[a0] = t1
                        invoke print_resized
                    elseif t1 == pcon.CON_OP_CANCEL then
                        invoke bye_and_exit
                    elseif t1 == pcon.CON_OP_HANGUP then
                        invoke bye_and_exit
                    end
                end
                goto .loop
            .done:
            end
            ret
        end

    // Entry point
    align 4
    _start:
        do
            let drained @ abi.s0, i @ abi.s1, ev_ptr @ abi.s2, key @ abi.s3, ev_closed @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            // 1. Default pane geometry (80x24) and tick counter
            addr @t0, cols
            t1 = 80
            mem64[t0] = t1
            addr @t0, rows
            t1 = 24
            mem64[t0] = t1
            addr @t0, tick_count
            t1 = 0
            mem64[t0] = t1

            // 2. Create single Port (capacity 16)
            a0 = sc.SYS_PORT_CREATE
            movi @a1, pcon.H_SLOT_SELF_JOB
            a2 = 16
            a3 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                a0 = sc.SYS_PROC_EXIT
                a1 = 1
                invoke usys.u_syscall5
            end
            addr @t0, port_h
            mem64[t0] = r0

            // 3. Bind H_PANE_CONSOLE (SIG_READABLE | SIG_PEER_CLOSED, key=1)
            a0 = sc.SYS_PORT_BIND
            addr @t0, port_h
            a1 = mem64[t0]
            movi @a2, pcon.H_PANE_CONSOLE
            a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
            a4 = KEY_CONSOLE
            a5 = 0
            invoke usys.u_syscall5

            // 4. Bind H_PANE_CTL (SIG_READABLE | SIG_PEER_CLOSED, key=2)
            a0 = sc.SYS_PORT_BIND
            addr @t0, port_h
            a1 = mem64[t0]
            movi @a2, pcon.H_PANE_CTL
            a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
            a4 = KEY_CTL
            a5 = 0
            invoke usys.u_syscall5

            // 5. Startup banner & arm initial 250 ms timer (key=3)
            addr @a0, msg_online
            invoke ucon.con_write_cstr

            a0 = sc.SYS_CLOCK_MONOTONIC
            invoke usys.u_syscall5
            a0 := r0
            invoke arm_tick_timer_from

            // 6. Initial drain of any already-queued input/control messages
            invoke drain_console
            invoke drain_ctl

            // 7. Single-Port Event Loop
        .event_loop:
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
                ev_ptr <<= 6
                addr @t0, ev_buf
                ev_ptr += t0
                key = mem64[ev_ptr + ipc.PortEvent.user_key]

                // Detect peer-closed via either SIG_PEER_CLOSED in result0 or EV_F_PEER_CLOSED in flags
                ev_closed = 0
                t0 = mem64[ev_ptr + ipc.PortEvent.result0]
                t0 &= ipc.SIG_PEER_CLOSED
                if t0 ~= 0 then
                    ev_closed = 1
                end
                t0 = mem16[ev_ptr + ipc.PortEvent.flags]
                t0 &= ipc.EV_F_PEER_CLOSED
                if t0 ~= 0 then
                    ev_closed = 1
                end

                if key == KEY_CONSOLE then
                    invoke drain_console
                    if ev_closed ~= 0 then
                        invoke bye_and_exit
                    end
                elseif key == KEY_CTL then
                    invoke drain_ctl
                    if ev_closed ~= 0 then
                        invoke bye_and_exit
                    end
                elseif key == KEY_TIMER then
                    invoke on_tick
                end
                i += 1
            end
            goto .event_loop
        end

    emit ucon.text
    emit uuser.text
end
