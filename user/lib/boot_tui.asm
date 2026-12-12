// user/lib/boot_tui.asm — Userspace Dynamic ANSI Boot TUI Helper (0 bytes emitted on import)
// Dual-Arch (`sysv_x64` + `aapcs64`), 100% PIC, `--no-simd`, `contract`-proven.
// Continues Ruby's 72-column in-place Boot TUI seamlessly across userspace stages 4..7,
// matching src/l1_hal/boot_tui.asm column-for-column, glyph-for-glyph, and color-for-color.
//
// Namespace-local plain-English API (`import "user/lib/boot_tui.asm" as btui`):
//   btui.is_verbose() -> 0 | 1
//   btui.is_tui() -> 0 | 1
//   btui.update_stage(console_h, stage_idx, status, verb_cstr, detail_cstr)
//   btui.update_progress(console_h, pct_0_100)
//   btui.finish(console_h)

import "l0/types.asm" as typ
import "l0/syspage.asm" as spg
import "l0/syscalls.asm" as sc
import "l0/boot_tui.asm" as bt
import "user/lib/system_calls.asm" as usys

if_arch x86
    bits 64
end

BUF_CAP          = 384
NS_PER_MS        = 1000000
STAGE_NAME_COLS  = 18
STAGE_VERB_COLS  = 12
STAGE_DET_COLS   = 23
FINISH_LEN       = 13

// ---- Machine-Checked Contracts ----

contract is_verbose
    outputs   abi.ret0
    clobbers  abi.ret0, abi.t0, flags
    stack_max 0
    stack_net 0
end

contract is_tui
    outputs   abi.ret0
    clobbers  abi.ret0, abi.t0, flags
    stack_max 0
    stack_net 0
end

contract div_u64
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.ret0, abi.ret1, abi.t0, flags
    stack_max 0
    stack_net 0
end

contract monotonic_ms
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 64
    stack_net 0
end

contract buf_append_bytes
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract buf_append_cstr
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract buf_append_padded
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract buf_append_u64
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 96
    stack_net 0
end

contract buf_append_u64_right
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 96
    stack_net 0
end

contract stage_name_ptr
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.ret0, flags
    stack_max 0
    stack_net 0
end

contract update_stage
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    clobbers  abi.volatile_gp, flags
    stack_max 576
    stack_net 0
end

contract update_progress
    inputs    abi.arg0, abi.arg1
    clobbers  abi.volatile_gp, flags
    stack_max 576
    stack_net 0
end

contract finish
    inputs    abi.arg0
    clobbers  abi.volatile_gp, flags
    stack_max 0
    stack_net 0
end

region rodata, align=8
    str_csi:         byte 0x1b, "[", 0
    str_col1_stage:  byte ";1H  ", 0x1b, "[90m", 0xe2, 0x94, 0x82, "  ", 0
    str_col1_bar:    byte ";1H  ", 0x1b, "[90m", 0xe2, 0x94, 0x82, "  [", 0
    str_rborder:     byte 0x1b, "[90m", 0xe2, 0x94, 0x82, 0x1b, "[0m", 0
    str_park_exit:   byte 0x1b, "[18;1H", 0
    str_finish:      byte 0x1b, "[?25h", 0x1b, "[18;1H", 0

    // Colors matching src/l1_hal/boot_tui.asm 1:1
    str_c_border:    byte 0x1b, "[90m", 0
    str_c_bold_w:    byte 0x1b, "[1;97m", 0
    str_c_white:     byte 0x1b, "[97m", 0
    str_c_light:     byte 0x1b, "[37m", 0
    str_c_bcyan:     byte 0x1b, "[1;96m", 0
    str_c_lcyan:     byte 0x1b, "[96m", 0
    str_c_bgreen:    byte 0x1b, "[1;92m", 0
    str_c_green:     byte 0x1b, "[92m", 0
    str_c_bamber:    byte 0x1b, "[1;93m", 0
    str_c_amber:     byte 0x1b, "[93m", 0

    // UTF-8 status glyphs & 2-col badges matching src/l1_hal/boot_tui.asm 1:1
    str_g_pend:      byte 0xe2, 0x97, 0x8b, " ", 0             // "○ "
    str_g_act:       byte 0xe2, 0x97, 0x90, " ", 0             // "◐ "
    str_g_ok:        byte 0xe2, 0x97, 0x8f, " ", 0             // "● "
    str_g_warn:      byte 0xe2, 0x96, 0xb2, " ", 0             // "▲ "
    str_b_pend:      byte 0xc2, 0xb7, " ", 0                   // "· "
    str_b_act:       byte 0xe2, 0x80, 0xa6, " ", 0             // "… "
    str_b_ok:        byte 0xe2, 0x9c, 0x93, " ", 0             // "✓ "
    str_b_skip:      byte 0xe2, 0x80, 0x93, " ", 0             // "– "
    str_b_warn:      byte "! ", 0
    str_time_dash:   byte "     ", 0xe2, 0x80, 0x94, " ", 0    // "     — " (7 cols)

    str_sp:          byte " ", 0
    str_ms_sp:       byte " ms", 0
    str_ms_tight:    byte "ms", 0
    str_bar_full:    byte 0xe2, 0x96, 0x88, 0                  // █
    str_bar_empty:   byte 0xe2, 0x96, 0x91, 0                  // ░
    str_bar_mid1:    byte 0x1b, "[90m] ", 0x1b, "[1;97m", 0
    str_bar_mid2:    byte "%", 0x1b, "[90m ", 0xc2, 0xb7, " ", 0

    str_st_0:        byte "Firmware & Tables", 0
    str_st_1:        byte "Memory & W^X", 0
    str_st_2:        byte "Hardware & IOMMU", 0
    str_st_3:        byte "SMP & Clock", 0
    str_st_4:        byte "PID 1 Overseer", 0
    str_st_5:        byte "GeodeFS Storage", 0
    str_st_6:        byte "Network Stack", 0
    str_st_7:        byte "Emerald Desktop", 0
end

region text, align=16

    // is_verbose() -> ret0 = 1 if SYSPAGE_BOOT_VERBOSE is set, else 0
    align 4
    is_verbose:
        do
            let r0 @ abi.ret0, t0 @ abi.t0
            movi @t0, typ.SYSPAGE_VA
            r0:32 = mem32[t0 + spg.RubySysPage.boot_flags]
            r0 &= spg.SYSPAGE_BOOT_VERBOSE
            if r0 ~= 0 then
                r0 = 1
            else
                r0 = 0
            end
            ret
        end

    // is_tui() -> ret0 = 1 if SYSPAGE_BOOT_TUI is set, else 0
    align 4
    is_tui:
        do
            let r0 @ abi.ret0, t0 @ abi.t0
            movi @t0, typ.SYSPAGE_VA
            r0:32 = mem32[t0 + spg.RubySysPage.boot_flags]
            r0 &= spg.SYSPAGE_BOOT_TUI
            if r0 ~= 0 then
                r0 = 1
            else
                r0 = 0
            end
            ret
        end

    // div_u64(arg0=dividend, arg1=divisor) -> (ret0=quotient, ret1=remainder)
    align 4
    div_u64:
        do
            if_arch x86
                test rsi, rsi
                jz .x64_dz
                mov rax, rdi
                xor edx, edx
                div rsi
                ret
            .x64_dz:
                xor eax, eax
                xor edx, edx
                ret
            elseif_arch aarch64
                cbz x1, .a64_dz
                udiv x9, x0, x1
                msub x1, x9, x1, x0
                mov x0, x9
                ret
            .a64_dz:
                mov x0, 0
                mov x1, 0
                ret
            end
        end

    // monotonic_ms() -> ret0 = elapsed milliseconds since boot
    align 4
    monotonic_ms:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0
            frame save abi.lr, align 16
                invoke usys.u_clock_monotonic
                a0 := r0
                movi @a1, NS_PER_MS
                invoke div_u64
            end
            ret
        end

    // buf_append_bytes(buf, cur_len, src, src_len) -> new_len (clamped to BUF_CAP)
    align 4
    buf_append_bytes:
        do
            let buf @ abi.arg0, cur @ abi.arg1, src @ abi.arg2, slen @ abi.arg3
            let idx @ abi.arg4, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if src == 0 then
                r0 := cur
                ret
            end
            idx = 0
            movi @t1, BUF_CAP
            while idx <u slen do
                if cur >=u t1 then
                    break
                end
                t0 = mem8[src + idx]
                mem8[buf + cur] = t0
                cur += 1
                idx += 1
            end
            r0 := cur
            ret
        end

    // buf_append_cstr(buf, cur_len, src_str) -> new_len (clamped to BUF_CAP)
    align 4
    buf_append_cstr:
        do
            let buf @ abi.arg0, cur @ abi.arg1, src_str @ abi.arg2
            let idx @ abi.arg3, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if src_str == 0 then
                r0 := cur
                ret
            end
            idx = 0
            movi @t1, BUF_CAP
            while cur <u t1 do
                t0 = mem8[src_str + idx]
                if t0 == 0 then
                    break
                end
                mem8[buf + cur] = t0
                cur += 1
                idx += 1
            end
            r0 := cur
            ret
        end

    // buf_append_padded(buf, cur_len, src_str, col_width) -> new_len
    // Appends UTF-8 string counting codepoints as 1 visible column and right-pads with spaces
    // to exact `col_width` visible columns without ever splitting a multi-byte UTF-8 character.
    align 4
    buf_append_padded:
        do
            let buf @ abi.arg0, cur @ abi.arg1, src_str @ abi.arg2, width @ abi.arg3
            let idx @ abi.arg4, cols @ abi.arg5, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            cols = 0
            if src_str ~= 0 then
                idx = 0
                while idx <u BUF_CAP do
                    t0 = mem8[src_str + idx]
                    if t0 == 0 then
                        break
                    end
                    // Continuation byte check: (b & 0xC0) == 0x80
                    t1 := t0
                    t1 &= 0xc0
                    if t1 ~= 0x80 then
                        if cols >=u width then
                            break
                        end
                        cols += 1
                    end
                    if cur <u BUF_CAP then
                        mem8[buf + cur] = t0
                        cur += 1
                    end
                    idx += 1
                end
            end
            t0 = ' '
            while cols <u width do
                if cur >=u BUF_CAP then
                    break
                end
                mem8[buf + cur] = t0
                cur += 1
                cols += 1
            end
            r0 := cur
            ret
        end

    // buf_append_u64(buf, cur_len, val) -> new_len
    align 4
    buf_append_u64:
        do
            let buf @ abi.s0, cur @ abi.s1, val @ abi.s2, pos @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(dig: u8[24]), align 16
                buf := a0
                cur := a1
                val := a2
                pos = 24
                if val == 0 then
                    pos -= 1
                    addr_stack @t0, frame.dig
                    a0 = '0'
                    mem8[t0 + pos] = a0
                else
                    while val ~= 0 do
                        if pos == 0 then
                            break
                        end
                        a0 := val
                        a1 = 10
                        invoke div_u64
                        val := r0
                        r1 += '0'
                        pos -= 1
                        addr_stack @t0, frame.dig
                        mem8[t0 + pos] = r1
                    end
                end
                a0 := buf
                a1 := cur
                addr_stack @a2, frame.dig
                a2 += pos
                a3 = 24
                a3 -= pos
                invoke buf_append_bytes
            end
            ret
        end

    // buf_append_u64_right(buf, cur_len, val, width) -> (ret0=new_len, ret1=cols_written)
    align 4
    buf_append_u64_right:
        do
            let buf @ abi.s0, cur @ abi.s1, val @ abi.s2, pos @ abi.s3, wid @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(dig: u8[24]), align 16
                buf := a0
                cur := a1
                val := a2
                wid := a3
                pos = 24
                if val == 0 then
                    pos -= 1
                    addr_stack @t0, frame.dig
                    a0 = '0'
                    mem8[t0 + pos] = a0
                else
                    while val ~= 0 do
                        if pos == 0 then
                            break
                        end
                        a0 := val
                        a1 = 10
                        invoke div_u64
                        val := r0
                        r1 += '0'
                        pos -= 1
                        addr_stack @t0, frame.dig
                        mem8[t0 + pos] = r1
                    end
                end
                // Emit leading spaces when digit_count < wid
                a0 = 24
                a0 -= pos
                if wid <u a0 then
                    wid := a0
                end
                t0 = ' '
                while a0 <u wid do
                    if cur >=u BUF_CAP then
                        break
                    end
                    mem8[buf + cur] = t0
                    cur += 1
                    a0 += 1
                end
                a0 := buf
                a1 := cur
                addr_stack @a2, frame.dig
                a2 += pos
                a3 = 24
                a3 -= pos
                invoke buf_append_bytes
                r1 := wid
            end
            ret
        end

    // stage_name_ptr(stage_idx) -> cstr pointer
    align 4
    stage_name_ptr:
        do
            let idx @ abi.arg0, r0 @ abi.ret0
            if idx == 0 then
                addr @r0, str_st_0
            elseif idx == 1 then
                addr @r0, str_st_1
            elseif idx == 2 then
                addr @r0, str_st_2
            elseif idx == 3 then
                addr @r0, str_st_3
            elseif idx == 4 then
                addr @r0, str_st_4
            elseif idx == 5 then
                addr @r0, str_st_5
            elseif idx == 6 then
                addr @r0, str_st_6
            else
                addr @r0, str_st_7
            end
            ret
        end

    // update_stage(arg0=console_h, arg1=stage_idx, arg2=status, arg3=verb_cstr, arg4=detail_cstr)
    // Atomically redraws one 72-column stage row in-place via a single SYS_STREAM_WRITE,
    // matching src/l1_hal/boot_tui.asm 1:1 (exact inner width = 70 visible columns):
    //   2("  ") + 2(glyph+" ") + 18(stage) + 1(" ") + 2(badge) + 12(verb) + 1(" ") + 23(detail) + 1(" ") + 7(time) + 1(" ") = 70
    align 4
    update_stage:
        do
            let con @ abi.s0, stg @ abi.s1, status @ abi.s2, verb @ abi.s3, det @ abi.s4, cur @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if a0 == 0 then
                ret
            end
            if a1 >=u bt.BOOT_STAGE_COUNT then
                ret
            end
            movi @t0, typ.SYSPAGE_VA
            t1:32 = mem32[t0 + spg.RubySysPage.boot_flags]
            t1 &= spg.SYSPAGE_BOOT_TUI
            if t1 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(buf: u8[BUF_CAP], ms: u64), align 16
                con := a0
                stg := a1
                status := a2
                verb := a3
                det := a4

                invoke monotonic_ms
                mem64[stack + frame.ms] = r0

                cur = 0

                // 1. Move cursor to fixed stage row: \x1b[<BOOT_ROW_STAGE0 + stg>;1H  │  (2 inner cols)
                addr_stack @a0, frame.buf
                a1 := cur
                addr @a2, str_csi
                invoke buf_append_cstr
                cur := r0

                addr_stack @a0, frame.buf
                a1 := cur
                a2 := stg
                a2 += bt.BOOT_ROW_STAGE0
                invoke buf_append_u64
                cur := r0

                addr_stack @a0, frame.buf
                a1 := cur
                addr @a2, str_col1_stage
                invoke buf_append_cstr
                cur := r0

                // 2. Status glyph (1 visible col) + space (1 col)
                addr_stack @a0, frame.buf
                a1 := cur
                if status == bt.BOOT_ST_ACTIVE then
                    addr @a2, str_c_bcyan
                elseif status == bt.BOOT_ST_OK then
                    addr @a2, str_c_bgreen
                elseif status == bt.BOOT_ST_WARN then
                    addr @a2, str_c_bamber
                else
                    addr @a2, str_c_border
                end
                invoke buf_append_cstr
                cur := r0

                addr_stack @a0, frame.buf
                a1 := cur
                if status == bt.BOOT_ST_ACTIVE then
                    addr @a2, str_g_act
                elseif status == bt.BOOT_ST_OK then
                    addr @a2, str_g_ok
                elseif status == bt.BOOT_ST_WARN then
                    addr @a2, str_g_warn
                else
                    addr @a2, str_g_pend
                end
                invoke buf_append_cstr
                cur := r0

                // 3. Stage name (18 visible cols) + space (1 col)
                addr_stack @a0, frame.buf
                a1 := cur
                if status == bt.BOOT_ST_ACTIVE then
                    addr @a2, str_c_bold_w
                elseif status == bt.BOOT_ST_OK then
                    addr @a2, str_c_white
                elseif status == bt.BOOT_ST_WARN then
                    addr @a2, str_c_white
                else
                    addr @a2, str_c_border
                end
                invoke buf_append_cstr
                cur := r0

                a0 := stg
                invoke stage_name_ptr
                a2 := r0
                addr_stack @a0, frame.buf
                a1 := cur
                a3 = STAGE_NAME_COLS
                invoke buf_append_padded
                cur := r0

                addr_stack @a0, frame.buf
                a1 := cur
                addr @a2, str_sp
                invoke buf_append_cstr
                cur := r0

                // 4. Status badge (2 visible cols) + verb (12 visible cols) + space (1 col)
                addr_stack @a0, frame.buf
                a1 := cur
                if status == bt.BOOT_ST_ACTIVE then
                    addr @a2, str_c_lcyan
                elseif status == bt.BOOT_ST_OK then
                    addr @a2, str_c_green
                elseif status == bt.BOOT_ST_WARN then
                    addr @a2, str_c_amber
                else
                    addr @a2, str_c_border
                end
                invoke buf_append_cstr
                cur := r0

                addr_stack @a0, frame.buf
                a1 := cur
                if status == bt.BOOT_ST_ACTIVE then
                    addr @a2, str_b_act
                elseif status == bt.BOOT_ST_OK then
                    addr @a2, str_b_ok
                elseif status == bt.BOOT_ST_SKIP then
                    addr @a2, str_b_skip
                elseif status == bt.BOOT_ST_WARN then
                    addr @a2, str_b_warn
                else
                    addr @a2, str_b_pend
                end
                invoke buf_append_cstr
                cur := r0

                addr_stack @a0, frame.buf
                a1 := cur
                a2 := verb
                a3 = STAGE_VERB_COLS
                invoke buf_append_padded
                cur := r0

                addr_stack @a0, frame.buf
                a1 := cur
                addr @a2, str_sp
                invoke buf_append_cstr
                cur := r0

                // 5. Detail text (23 visible cols) + space (1 col)
                addr_stack @a0, frame.buf
                a1 := cur
                if status == bt.BOOT_ST_WARN then
                    addr @a2, str_c_amber
                elseif status == bt.BOOT_ST_ACTIVE then
                    addr @a2, str_c_light
                elseif status == bt.BOOT_ST_OK then
                    addr @a2, str_c_light
                else
                    addr @a2, str_c_border
                end
                invoke buf_append_cstr
                cur := r0

                addr_stack @a0, frame.buf
                a1 := cur
                a2 := det
                a3 = STAGE_DET_COLS
                invoke buf_append_padded
                cur := r0

                addr_stack @a0, frame.buf
                a1 := cur
                addr @a2, str_sp
                invoke buf_append_cstr
                cur := r0

                // 6. Elapsed Time (7 visible cols) + trailing space (1 col) -> exact 70 inner cols!
                addr_stack @a0, frame.buf
                a1 := cur
                addr @a2, str_c_border
                invoke buf_append_cstr
                cur := r0

                t0 = 0
                if status == bt.BOOT_ST_OK then
                    t0 = 1
                elseif status == bt.BOOT_ST_WARN then
                    t0 = 1
                end
                if t0 == 0 then
                    addr_stack @a0, frame.buf
                    a1 := cur
                    addr @a2, str_time_dash
                    invoke buf_append_cstr
                    cur := r0
                else
                    a2 = mem64[stack + frame.ms]
                    movi @t0, 99999
                    if a2 >u t0 then
                        a2 := t0
                    end
                    movi @t0, 9999
                    if a2 <=u t0 then
                        addr_stack @a0, frame.buf
                        a1 := cur
                        a3 = 4
                        invoke buf_append_u64_right
                        cur := r0

                        addr_stack @a0, frame.buf
                        a1 := cur
                        addr @a2, str_ms_sp
                        invoke buf_append_cstr
                        cur := r0
                    else
                        addr_stack @a0, frame.buf
                        a1 := cur
                        a3 = 5
                        invoke buf_append_u64_right
                        cur := r0

                        addr_stack @a0, frame.buf
                        a1 := cur
                        addr @a2, str_ms_tight
                        invoke buf_append_cstr
                        cur := r0
                    end
                end

                addr_stack @a0, frame.buf
                a1 := cur
                addr @a2, str_sp
                invoke buf_append_cstr
                cur := r0

                // 7. Right border │ + park cursor at row 18
                addr_stack @a0, frame.buf
                a1 := cur
                addr @a2, str_rborder
                invoke buf_append_cstr
                cur := r0

                addr_stack @a0, frame.buf
                a1 := cur
                addr @a2, str_park_exit
                invoke buf_append_cstr
                cur := r0

                // Single atomic SYS_STREAM_WRITE (zero flicker / zero tearing!)
                a0 = sc.SYS_STREAM_WRITE
                a1 := con
                addr_stack @a2, frame.buf
                a3 := cur
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // update_progress(arg0=console_h, arg1=pct_0_100)
    // Atomically redraws row 15 (BOOT_ROW_BAR) progress bar + elapsed ms in ONE SYS_STREAM_WRITE,
    // matching src/l1_hal/boot_tui.asm 1:1 (exact inner width = 70 visible columns):
    //   2("  ") + 1("[") + 46(cells) + 2("] ") + 4("<pct:3>%") + 3(" · ") + ms_cols(>=4) + 3(" ms") + pad = 70
    align 4
    update_progress:
        do
            let con @ abi.s0, pct @ abi.s1, filled @ abi.s2, idx @ abi.s3, cur @ abi.s4, cols @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            if a0 == 0 then
                ret
            end
            movi @t0, typ.SYSPAGE_VA
            t1:32 = mem32[t0 + spg.RubySysPage.boot_flags]
            t1 &= spg.SYSPAGE_BOOT_TUI
            if t1 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(buf: u8[BUF_CAP], ms: u64), align 16
                con := a0
                pct := a1
                if pct >u 100 then
                    pct = 100
                end

                invoke monotonic_ms
                movi @t0, 999999
                if r0 >u t0 then
                    r0 := t0
                end
                mem64[stack + frame.ms] = r0

                // filled = (pct * BOOT_BAR_CELLS) / 100 (matches src/l1_hal/boot_tui.asm)
                a0 := pct
                t0 = bt.BOOT_BAR_CELLS
                a0 *= t0
                a1 = 100
                invoke div_u64
                filled := r0
                if filled >u bt.BOOT_BAR_CELLS then
                    filled = bt.BOOT_BAR_CELLS
                end

                cur = 0

                // 1. \x1b[15;1H  │  [
                addr_stack @a0, frame.buf
                a1 := cur
                addr @a2, str_csi
                invoke buf_append_cstr
                cur := r0

                addr_stack @a0, frame.buf
                a1 := cur
                a2 = bt.BOOT_ROW_BAR
                invoke buf_append_u64
                cur := r0

                addr_stack @a0, frame.buf
                a1 := cur
                addr @a2, str_col1_bar
                invoke buf_append_cstr
                cur := r0

                // 2. Filled bar blocks (Emerald green)
                if filled ~= 0 then
                    addr_stack @a0, frame.buf
                    a1 := cur
                    addr @a2, str_c_green
                    invoke buf_append_cstr
                    cur := r0

                    idx = 0
                    while idx <u filled do
                        addr_stack @a0, frame.buf
                        a1 := cur
                        addr @a2, str_bar_full
                        invoke buf_append_cstr
                        cur := r0
                        idx += 1
                    end
                end

                // 3. Remaining empty bar blocks (muted gray)
                if filled <u bt.BOOT_BAR_CELLS then
                    addr_stack @a0, frame.buf
                    a1 := cur
                    addr @a2, str_c_border
                    invoke buf_append_cstr
                    cur := r0

                    idx := filled
                    while idx <u bt.BOOT_BAR_CELLS do
                        addr_stack @a0, frame.buf
                        a1 := cur
                        addr @a2, str_bar_empty
                        invoke buf_append_cstr
                        cur := r0
                        idx += 1
                    end
                end

                // 4. ] <pct:3>% · <ms:4> ms + spaces to exact BOOT_INNER_W (70)
                addr_stack @a0, frame.buf
                a1 := cur
                addr @a2, str_bar_mid1
                invoke buf_append_cstr
                cur := r0

                addr_stack @a0, frame.buf
                a1 := cur
                a2 := pct
                a3 = 3
                invoke buf_append_u64_right
                cur := r0

                addr_stack @a0, frame.buf
                a1 := cur
                addr @a2, str_bar_mid2
                invoke buf_append_cstr
                cur := r0

                addr_stack @a0, frame.buf
                a1 := cur
                a2 = mem64[stack + frame.ms]
                a3 = 4
                invoke buf_append_u64_right
                cur := r0
                cols = 61
                cols += r1

                addr_stack @a0, frame.buf
                a1 := cur
                addr @a2, str_ms_sp
                invoke buf_append_cstr
                cur := r0

                while cols <u bt.BOOT_INNER_W do
                    addr_stack @a0, frame.buf
                    a1 := cur
                    addr @a2, str_sp
                    invoke buf_append_cstr
                    cur := r0
                    cols += 1
                end

                addr_stack @a0, frame.buf
                a1 := cur
                addr @a2, str_rborder
                invoke buf_append_cstr
                cur := r0

                addr_stack @a0, frame.buf
                a1 := cur
                addr @a2, str_park_exit
                invoke buf_append_cstr
                cur := r0

                // Single atomic SYS_STREAM_WRITE
                a0 = sc.SYS_STREAM_WRITE
                a1 := con
                addr_stack @a2, frame.buf
                a3 := cur
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // finish(arg0=console_h)
    // Restores cursor visibility (\x1b[?25h) cleanly parked at row 18 below the card.
    align 4
    finish:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            if a0 == 0 then
                ret
            end
            movi @t0, typ.SYSPAGE_VA
            t1:32 = mem32[t0 + spg.RubySysPage.boot_flags]
            t1 &= spg.SYSPAGE_BOOT_TUI
            if t1 == 0 then
                ret
            end
            a1 := a0
            a0 = sc.SYS_STREAM_WRITE
            addr @a2, str_finish
            a3 = FINISH_LEN
            a4 = 0
            a5 = 0
            tail_invoke usys.u_syscall5
        end

end
