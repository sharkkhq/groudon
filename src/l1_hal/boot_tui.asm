// src/l1_hal/boot_tui.asm — L1 HAL: Live In-Place ANSI Dynamic Boot TUI Engine
// Zero-heap, --no-simd, --pin-safe, strict acyclic L0<-L1 DAG (serial writer registered by L5).
// Spec: src/l0_abi/boot_tui.asm

import "l0/boot_tui.asm" as bt

// Verified callback contract matching serial.write_cstr(arg0=cstr_ptr)
contract cb_btui_write_fn
    callback
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, flags
    stack_max 64
    stack_net 0
end

BTUI_BUF_CAP       = 384
BTUI_BUF_LAST      = BTUI_BUF_CAP - 1
BTUI_STAGE_COL_W   = 18
BTUI_VERB_COL_W    = 12
BTUI_DETAIL_COL_W  = 23
BTUI_RIGHT_TAG_W   = 19                     // "bare-metal secure  "

region rodata
    align 8
    str_clear_hide: byte 0x1b, "[2J", 0x1b, "[H", 0x1b, "[?25l", 0
    str_csi:        byte 0x1b, "[", 0
    str_row_end:    byte ";1H", 0
    str_park_exit:  byte 0x1b, "[18;1H", 0
    str_rst:        byte 0x1b, "[0m", 0
    str_c_border:   byte 0x1b, "[90m", 0
    str_c_dim:      byte 0x1b, "[2;37m", 0
    str_c_ruby:     byte 0x1b, "[38;5;197m", 0
    str_c_bold_w:   byte 0x1b, "[1;97m", 0
    str_c_white:    byte 0x1b, "[97m", 0
    str_c_light:    byte 0x1b, "[37m", 0
    str_c_cyan:     byte 0x1b, "[36m", 0
    str_c_bcyan:    byte 0x1b, "[1;96m", 0
    str_c_lcyan:    byte 0x1b, "[96m", 0
    str_c_bgreen:   byte 0x1b, "[1;92m", 0
    str_c_green:    byte 0x1b, "[92m", 0
    str_c_bamber:   byte 0x1b, "[1;93m", 0
    str_c_amber:    byte 0x1b, "[93m", 0

    // UTF-8 box-drawing & status glyphs
    str_tl:         byte 0xe2, 0x95, 0xad, 0             // ╭
    str_tr:         byte 0xe2, 0x95, 0xae, 0             // ╮
    str_bl:         byte 0xe2, 0x95, 0xb0, 0             // ╰
    str_br:         byte 0xe2, 0x95, 0xaf, 0             // ╯
    str_ml:         byte 0xe2, 0x94, 0x9c, 0             // ├
    str_mr:         byte 0xe2, 0x94, 0xa4, 0             // ┤
    str_hline:      byte 0xe2, 0x94, 0x80, 0             // ─
    str_vl:         byte 0xe2, 0x94, 0x82, 0             // │
    str_diamond:    byte 0xe2, 0x97, 0x86, 0             // ◆
    str_mid_sep:    byte " ", 0xc2, 0xb7, " ", 0         // " · "
    str_g_pend:     byte 0xe2, 0x97, 0x8b, 0             // ○
    str_g_act:      byte 0xe2, 0x97, 0x90, 0             // ◐
    str_g_ok:       byte 0xe2, 0x97, 0x8f, 0             // ●
    str_g_warn:     byte 0xe2, 0x96, 0xb2, 0             // ▲
    str_b_pend:     byte 0xc2, 0xb7, " ", 0              // "· "
    str_b_act:      byte 0xe2, 0x80, 0xa6, " ", 0        // "… "
    str_b_ok:       byte 0xe2, 0x9c, 0x93, " ", 0        // "✓ "
    str_b_skip:     byte 0xe2, 0x80, 0x93, " ", 0        // "– "
    str_b_warn:     byte "! ", 0
    str_time_dash:  byte "     ", 0xe2, 0x80, 0x94, " ", 0 // "     — " (7 cols)
    str_blk_full:   byte 0xe2, 0x96, 0x88, 0             // █
    str_blk_dim:    byte 0xe2, 0x96, 0x91, 0             // ░

    // Static header & column labels
    str_title:      byte "RUBY OS 0.1.0", 0
    str_smp_sfx:    byte " SMP", 0
    str_ram_sfx:    byte " MiB RAM", 0
    str_right_tag:  byte "bare-metal secure  ", 0
    str_colhdr:     byte "  STAGE                STATUS         DETAIL                     TIME ", 0
    str_pending:    byte "pending", 0
    str_empty:      byte 0
    str_ms_sp:      byte " ms", 0
    str_ms_tight:   byte "ms", 0
    str_margin:     byte "  ", 0
    str_sp3:        byte "   ", 0
    str_bar_l:      byte "  ", 0
    str_bar_r:      byte "] ", 0

    // Canonical 8 stage labels (match src/l0_abi/boot_tui.asm)
    str_st0:        byte "Firmware & Tables", 0
    str_st1:        byte "Memory & W^X", 0
    str_st2:        byte "Hardware & IOMMU", 0
    str_st3:        byte "SMP & Clock", 0
    str_st4:        byte "PID 1 Overseer", 0
    str_st5:        byte "GeodeFS Storage", 0
    str_st6:        byte "Network Stack", 0
    str_st7:        byte "Emerald Desktop", 0
end

region bss, nobits, align=8
    btui_flags:    reserve u32              // bit 0 = VERBOSE, bit 1 = TUI_ACTIVE
    btui_pad0:     reserve u32
    btui_write_fn: reserve u64              // L5-registered serial.write_cstr callback
end

region text
    // btui_set_writer(arg0=write_cstr_fn) — registers L5-wired serial.write_cstr callback
    align 4
    contract btui_set_writer
        inputs    abi.arg0
        outputs   none
        clobbers  abi.t0
        stack_max 0
        stack_net 0
    end
    btui_set_writer:
        do
            let fn_p @ abi.arg0, t0 @ abi.t0
            addr @t0, btui_write_fn
            mem64[t0] = fn_p
            ret
        end

    // btui_set_flags(arg0=flags) — stores SYSPAGE_BOOT_* flags (bit 0=VERBOSE, bit 1=TUI)
    align 4
    contract btui_set_flags
        inputs    abi.arg0
        outputs   none
        clobbers  abi.t0
        stack_max 0
        stack_net 0
    end
    btui_set_flags:
        do
            let flg @ abi.arg0, t0 @ abi.t0
            addr @t0, btui_flags
            mem32[t0] = flg:32
            ret
        end

    // btui_get_flags() -> ret0=flags
    align 4
    contract btui_get_flags
        inputs    none
        outputs   abi.ret0
        clobbers  abi.ret0, abi.t0
        stack_max 0
        stack_net 0
    end
    btui_get_flags:
        do
            let r0 @ abi.ret0, t0 @ abi.t0
            addr @t0, btui_flags
            r0:32 = mem32[t0]
            ret
        end

    // btui_is_verbose() -> ret0=0|1
    align 4
    contract btui_is_verbose
        inputs    none
        outputs   abi.ret0
        clobbers  abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    btui_is_verbose:
        do
            let r0 @ abi.ret0, t0 @ abi.t0
            addr @t0, btui_flags
            r0:32 = mem32[t0]
            r0 &= 1
            ret
        end

    // btui_is_tui() -> ret0=0|1
    align 4
    contract btui_is_tui
        inputs    none
        outputs   abi.ret0
        clobbers  abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    btui_is_tui:
        do
            let r0 @ abi.ret0, t0 @ abi.t0
            addr @t0, btui_flags
            r0:32 = mem32[t0]
            r0 >>= 1
            r0 &= 1
            ret
        end

    // btui_emit_cstr(arg0=cstr_ptr) — dispatches NUL-terminated buffer to registered serial writer
    align 4
    contract btui_emit_cstr
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, flags
        stack_max 80
        stack_net 0
    end
    btui_emit_cstr:
        do
            let t0 @ abi.t0
            frame save abi.lr, align 16
                addr @t0, btui_write_fn
                t0 = mem64[t0]
                if t0 ~= 0 then
                    invoke_ind @t0 // advise:contract cb_btui_write_fn
                end
            end
            ret
        end

    // btui_stage_name(arg0=stage_idx) -> ret0=cstr_ptr
    align 4
    contract btui_stage_name
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.ret0, flags
        stack_max 0
        stack_net 0
    end
    btui_stage_name:
        do
            let idx @ abi.arg0, r0 @ abi.ret0
            match idx
            when bt.BOOT_STAGE_FIRMWARE then
                addr @r0, str_st0
            when bt.BOOT_STAGE_MEMORY then
                addr @r0, str_st1
            when bt.BOOT_STAGE_HARDWARE then
                addr @r0, str_st2
            when bt.BOOT_STAGE_SMP then
                addr @r0, str_st3
            when bt.BOOT_STAGE_OVERSEER then
                addr @r0, str_st4
            when bt.BOOT_STAGE_STORAGE then
                addr @r0, str_st5
            when bt.BOOT_STAGE_NETWORK then
                addr @r0, str_st6
            else
                addr @r0, str_st7
            end
            ret
        end

    // utf8_visual_len(arg0=cstr) -> ret0=visual_cols (counts non-continuation UTF-8 bytes)
    align 4
    contract utf8_visual_len
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.arg0, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    utf8_visual_len:
        do
            let src @ abi.arg0, r0 @ abi.ret0, b @ abi.t0, cnt @ abi.t1
            cnt = 0
            if src ~= 0 then
                while src ~= 0 do
                    b = mem8[src]
                    if b == 0 then
                        break
                    end
                    b &= 0xc0
                    if b ~= 0x80 then
                        cnt += 1
                    end
                    src += 1
                end
            end
            r0 := cnt
            ret
        end

    // buf_put_byte(arg0=cur, arg1=end, arg2=byte) -> ret0=new_cur
    align 4
    contract buf_put_byte
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.ret0, flags
        stack_max 0
        stack_net 0
    end
    buf_put_byte:
        do
            let cur @ abi.arg0, lim @ abi.arg1, byt @ abi.arg2, r0 @ abi.ret0
            if cur <u lim then
                mem8[cur] = byt
                cur += 1
            end
            r0 := cur
            ret
        end

    // buf_put_cstr(arg0=cur, arg1=end, arg2=cstr) -> ret0=new_cur
    align 4
    contract buf_put_cstr
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg2, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    buf_put_cstr:
        do
            let cur @ abi.arg0, lim @ abi.arg1, src @ abi.arg2, r0 @ abi.ret0, b @ abi.t0
            if src ~= 0 then
                while cur <u lim do
                    b = mem8[src]
                    if b == 0 then
                        break
                    end
                    mem8[cur] = b
                    cur += 1
                    src += 1
                end
            end
            r0 := cur
            ret
        end

    // buf_put_spaces(arg0=cur, arg1=end, arg2=count) -> ret0=new_cur
    align 4
    contract buf_put_spaces
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg2, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    buf_put_spaces:
        do
            let cur @ abi.arg0, lim @ abi.arg1, cnt @ abi.arg2, r0 @ abi.ret0, spc @ abi.t0
            spc = ' '
            while cnt ~= 0 do
                if cur >=u lim then
                    break
                end
                mem8[cur] = spc
                cur += 1
                cnt -= 1
            end
            r0 := cur
            ret
        end

    // buf_put_repeat(arg0=cur, arg1=end, arg2=cstr, arg3=count) -> ret0=new_cur
    align 4
    contract buf_put_repeat
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    buf_put_repeat:
        do
            let cur @ abi.arg0, lim @ abi.arg1, src @ abi.arg2, cnt @ abi.arg3
            let r0 @ abi.ret0, p @ abi.t0, b @ abi.t1
            if src ~= 0 then
                while cnt ~= 0 do
                    p := src
                    while cur <u lim do
                        b = mem8[p]
                        if b == 0 then
                            break
                        end
                        mem8[cur] = b
                        cur += 1
                        p += 1
                    end
                    cnt -= 1
                end
            end
            r0 := cur
            ret
        end

    // buf_put_padded(arg0=cur, arg1=end, arg2=cstr, arg3=width) -> ret0=new_cur
    // Appends UTF-8 cstr truncated cleanly on codepoint boundary to `width` visual columns, right-padded with spaces.
    align 4
    contract buf_put_padded
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    buf_put_padded:
        do
            let cur @ abi.arg0, lim @ abi.arg1, src @ abi.arg2, wid @ abi.arg3
            let cols @ abi.arg4, r0 @ abi.ret0, b @ abi.t0, t1 @ abi.t1
            cols = 0
            if src ~= 0 then
                while cur <u lim do
                    b = mem8[src]
                    if b == 0 then
                        break
                    end
                    t1 = b
                    t1 &= 0xc0
                    if t1 ~= 0x80 then
                        if cols >=u wid then
                            break
                        end
                        cols += 1
                    end
                    mem8[cur] = b
                    cur += 1
                    src += 1
                end
            end
            t1 = ' '
            while cols <u wid do
                if cur >=u lim then
                    break
                end
                mem8[cur] = t1
                cur += 1
                cols += 1
            end
            r0 := cur
            ret
        end

    // buf_put_u64_rjust(arg0=cur, arg1=end, arg2=val, arg3=min_width) -> (ret0=new_cur, ret1=cols_written)
    align 4
    contract buf_put_u64_rjust
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    buf_put_u64_rjust:
        do
            let in_cur @ abi.arg0, in_end @ abi.arg1, in_val @ abi.arg2, in_min @ abi.arg3
            let cur @ abi.s0, lim @ abi.s1, val @ abi.s2, minw @ abi.s3, idx @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, p @ abi.t0, cols @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(dig: u8[24]), align 16
                cur = in_cur
                lim = in_end
                val = in_val
                minw = in_min
                addr_stack @p, frame.dig
                idx = 0
                repeat
                    if_arch x86
                        mov rax, @val
                        xor edx, edx
                        mov ecx, 10
                        div rcx
                        mov @val, rax
                        add dl, '0'
                    elseif_arch aarch64
                        mov @a3, 10
                        udiv @a1, @val, @a3
                        msub @a2, @a1, @a3, @val
                        mov @val, @a1
                        add @a2, @a2, '0'
                    end
                    mem8[p + idx] = a2
                    idx += 1
                until val == 0

                cols := idx
                if minw >u idx then
                    cols := minw
                    a2 = minw
                    a2 -= idx
                    a0 := cur
                    a1 := lim
                    invoke buf_put_spaces
                    cur := r0
                end

                addr_stack @p, frame.dig
                repeat
                    idx -= 1
                    a2 = mem8[p + idx]
                    if cur <u lim then
                        mem8[cur] = a2
                        cur += 1
                    end
                until idx == 0

                r0 := cur
                r1 := cols
            end
            ret
        end

    // buf_put_goto_row(arg0=cur, arg1=end, arg2=row) -> ret0=new_cur
    align 4
    contract buf_put_goto_row
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 128
        stack_net 0
    end
    buf_put_goto_row:
        do
            let in_cur @ abi.arg0, in_end @ abi.arg1, in_row @ abi.arg2
            let cur @ abi.s0, lim @ abi.s1, row @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                cur = in_cur
                lim = in_end
                row = in_row
                a0 := cur
                a1 := lim
                addr @a2, str_csi
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                a2 := row
                a3 = 0
                invoke buf_put_u64_rjust
                a0 := r0
                a1 := lim
                addr @a2, str_row_end
                invoke buf_put_cstr
            end
            ret
        end

    // u64_pct_bar_cells(arg0=pct_0_100) -> ret0=filled (0..BOOT_BAR_CELLS)
    align 4
    contract u64_pct_bar_cells
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    u64_pct_bar_cells:
        do
            let pct @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0
            if pct >u 100 then
                pct = 100
            end
            t0 = bt.BOOT_BAR_CELLS
            pct *= t0
            if_arch x86
                mov rax, @pct
                xor edx, edx
                mov r10d, 100
                div r10
            elseif_arch aarch64
                mov x9, 100
                udiv x0, @pct, x9
            end
            ret
        end

    // btui_draw_border_row(arg0=row, arg1=left_glyph, arg2=right_glyph) — internal 70-col horizontal rule
    align 4
    contract btui_draw_border_row
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 576
        stack_net 0
    end
    btui_draw_border_row:
        do
            let in_row @ abi.arg0, in_lg @ abi.arg1, in_rg @ abi.arg2
            let cur @ abi.s0, lim @ abi.s1, lg @ abi.s2, rg @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(buf: u8[BTUI_BUF_CAP]), align 16
                lg = in_lg
                rg = in_rg
                addr_stack @cur, frame.buf
                lim = cur
                lim += BTUI_BUF_LAST

                a2 := in_row
                a0 := cur
                a1 := lim
                invoke buf_put_goto_row
                a0 := r0
                a1 := lim
                addr @a2, str_margin
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_c_border
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                a2 := lg
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_hline
                a3 = bt.BOOT_INNER_W
                invoke buf_put_repeat
                a0 := r0
                a1 := lim
                a2 := rg
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_rst
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_park_exit
                invoke buf_put_cstr
                t0 = 0
                mem8[r0] = t0

                addr_stack @a0, frame.buf
                invoke btui_emit_cstr
            end
            ret
        end

    // btui_draw_colhdr_row() — renders Row 5 dim uppercase column headers
    align 4
    contract btui_draw_colhdr_row
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 576
        stack_net 0
    end
    btui_draw_colhdr_row:
        do
            let cur @ abi.s0, lim @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, locals(buf: u8[BTUI_BUF_CAP]), align 16
                addr_stack @cur, frame.buf
                lim = cur
                lim += BTUI_BUF_LAST

                a0 := cur
                a1 := lim
                a2 = bt.BOOT_ROW_COLHDR
                invoke buf_put_goto_row
                a0 := r0
                a1 := lim
                addr @a2, str_margin
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_c_border
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_vl
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_c_dim
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_colhdr
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_c_border
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_vl
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_rst
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_park_exit
                invoke buf_put_cstr
                t0 = 0
                mem8[r0] = t0

                addr_stack @a0, frame.buf
                invoke btui_emit_cstr
            end
            ret
        end

    // btui_update_header_cpus(arg0=arch_cstr, arg1=ram_mib, arg2=cpus)
    // Renders Row 3 header bar with Ruby crimson diamond, bold title, arch, optional SMP count, & MiB RAM.
    align 4
    contract btui_update_header_cpus
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 592
        stack_net 0
    end
    btui_update_header_cpus:
        do
            let in_arch @ abi.arg0, in_ram @ abi.arg1, in_cpus @ abi.arg2
            let cur @ abi.s0, lim @ abi.s1, cols @ abi.s2, ram @ abi.s3, cpus @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(buf: u8[BTUI_BUF_CAP], arch_p: u64), align 16
                mem64[stack + frame.arch_p] = in_arch
                ram = in_ram
                cpus = in_cpus
                invoke btui_is_tui
                if r0 == 0 then
                    goto .done
                end

                addr_stack @cur, frame.buf
                lim = cur
                lim += BTUI_BUF_LAST

                a0 := cur
                a1 := lim
                a2 = bt.BOOT_ROW_HEADER
                invoke buf_put_goto_row
                a0 := r0
                a1 := lim
                addr @a2, str_margin
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_c_border
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_vl
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_rst
                invoke buf_put_cstr
                // "  " + crimson ◆ + " " + bold "RUBY OS 0.1.0" + "   " = 2 + 1 + 1 + 13 + 3 = 20 cols
                a0 := r0
                a1 := lim
                addr @a2, str_margin
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_c_ruby
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_diamond
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_rst
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                a2 = ' '
                invoke buf_put_byte
                a0 := r0
                a1 := lim
                addr @a2, str_c_bold_w
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_title
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_rst
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_sp3
                invoke buf_put_cstr
                cur := r0
                cols = 20

                // <arch> in cyan
                a0 := cur
                a1 := lim
                addr @a2, str_c_cyan
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                a2 = mem64[stack + frame.arch_p]
                invoke buf_put_cstr
                cur := r0
                a0 = mem64[stack + frame.arch_p]
                invoke utf8_visual_len
                cols += r0

                // Optional " · <cpus> SMP" when cpus > 1
                if cpus >u 1 then
                    a0 := cur
                    a1 := lim
                    addr @a2, str_c_border
                    invoke buf_put_cstr
                    a0 := r0
                    a1 := lim
                    addr @a2, str_mid_sep
                    invoke buf_put_cstr
                    a0 := r0
                    a1 := lim
                    addr @a2, str_c_cyan
                    invoke buf_put_cstr
                    a0 := r0
                    a1 := lim
                    a2 := cpus
                    a3 = 0
                    invoke buf_put_u64_rjust
                    cols += 3
                    cols += r1
                    a0 := r0
                    a1 := lim
                    addr @a2, str_smp_sfx
                    invoke buf_put_cstr
                    cur := r0
                    cols += 4
                end

                // " · <ram_mib> MiB RAM"
                a0 := cur
                a1 := lim
                addr @a2, str_c_border
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_mid_sep
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_c_cyan
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                a2 := ram
                a3 = 0
                invoke buf_put_u64_rjust
                cols += 3
                cols += r1
                a0 := r0
                a1 := lim
                addr @a2, str_ram_sfx
                invoke buf_put_cstr
                cur := r0
                cols += 8

                // Right-aligned muted "bare-metal secure  " if it fits within BOOT_INNER_W (70)
                t0 = cols
                t0 += BTUI_RIGHT_TAG_W
                if t0 <=u bt.BOOT_INNER_W then
                    a2 = bt.BOOT_INNER_W
                    a2 -= t0
                    a0 := cur
                    a1 := lim
                    invoke buf_put_spaces
                    a0 := r0
                    a1 := lim
                    addr @a2, str_c_border
                    invoke buf_put_cstr
                    a0 := r0
                    a1 := lim
                    addr @a2, str_right_tag
                    invoke buf_put_cstr
                    cur := r0
                elseif cols <u bt.BOOT_INNER_W then
                    a2 = bt.BOOT_INNER_W
                    a2 -= cols
                    a0 := cur
                    a1 := lim
                    invoke buf_put_spaces
                    cur := r0
                end

                a0 := cur
                a1 := lim
                addr @a2, str_c_border
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_vl
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_rst
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_park_exit
                invoke buf_put_cstr
                t0 = 0
                mem8[r0] = t0

                addr_stack @a0, frame.buf
                invoke btui_emit_cstr
            .done:
            end
            ret
        end

    // btui_update_stage(arg0=stage_idx, arg1=status, arg2=verb_cstr, arg3=detail_cstr, arg4=elapsed_ms)
    // In-place overwrites row (BOOT_ROW_STAGE0 + stage_idx) with exact 70-col alignment and parks cursor at row 18.
    align 4
    contract btui_update_stage
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 592
        stack_net 0
    end
    btui_update_stage:
        do
            let in_idx @ abi.arg0, in_st @ abi.arg1, in_verb @ abi.arg2, in_det @ abi.arg3, in_ms @ abi.arg4
            let cur @ abi.s0, lim @ abi.s1, sidx @ abi.s2, st @ abi.s3, ms @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(buf: u8[BTUI_BUF_CAP], verb_p: u64, det_p: u64), align 16
                sidx = in_idx
                st = in_st
                mem64[stack + frame.verb_p] = in_verb
                mem64[stack + frame.det_p] = in_det
                ms = in_ms

                invoke btui_is_tui
                if r0 == 0 then
                    goto .done
                end
                if sidx >=u bt.BOOT_STAGE_COUNT then
                    goto .done
                end

                addr_stack @cur, frame.buf
                lim = cur
                lim += BTUI_BUF_LAST

                // Move cursor to BOOT_ROW_STAGE0 + stage_idx, draw left border "  │  " (2 inner cols)
                a0 := cur
                a1 := lim
                a2 = bt.BOOT_ROW_STAGE0
                a2 += sidx
                invoke buf_put_goto_row
                a0 := r0
                a1 := lim
                addr @a2, str_margin
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_c_border
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_vl
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_margin
                invoke buf_put_cstr
                cur := r0

                // 1. Glyph (1 col) + " " (1 col)
                match st
                when bt.BOOT_ST_ACTIVE then
                    addr @a2, str_c_bcyan
                when bt.BOOT_ST_OK then
                    addr @a2, str_c_bgreen
                when bt.BOOT_ST_WARN then
                    addr @a2, str_c_bamber
                else
                    addr @a2, str_c_border
                end
                a0 := cur
                a1 := lim
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                match st
                when bt.BOOT_ST_ACTIVE then
                    addr @a2, str_g_act
                when bt.BOOT_ST_OK then
                    addr @a2, str_g_ok
                when bt.BOOT_ST_WARN then
                    addr @a2, str_g_warn
                else
                    addr @a2, str_g_pend
                end
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                a2 = ' '
                invoke buf_put_byte
                cur := r0

                // 2. Stage Name (18 cols) + " " (1 col) -> Stage column total = 21 cols
                match st
                when bt.BOOT_ST_ACTIVE then
                    addr @a2, str_c_bold_w
                when bt.BOOT_ST_OK, bt.BOOT_ST_WARN then
                    addr @a2, str_c_white
                else
                    addr @a2, str_c_border
                end
                a0 := cur
                a1 := lim
                invoke buf_put_cstr
                cur := r0
                a0 := sidx
                invoke btui_stage_name
                a2 := r0
                a0 := cur
                a1 := lim
                a3 = BTUI_STAGE_COL_W
                invoke buf_put_padded
                a0 := r0
                a1 := lim
                a2 = ' '
                invoke buf_put_byte
                cur := r0

                // 3. Status badge (2 cols) + verb (12 cols) + " " (1 col) -> Status column total = 15 cols
                match st
                when bt.BOOT_ST_ACTIVE then
                    addr @a2, str_c_lcyan
                when bt.BOOT_ST_OK then
                    addr @a2, str_c_green
                when bt.BOOT_ST_WARN then
                    addr @a2, str_c_amber
                else
                    addr @a2, str_c_border
                end
                a0 := cur
                a1 := lim
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                match st
                when bt.BOOT_ST_ACTIVE then
                    addr @a2, str_b_act
                when bt.BOOT_ST_OK then
                    addr @a2, str_b_ok
                when bt.BOOT_ST_SKIP then
                    addr @a2, str_b_skip
                when bt.BOOT_ST_WARN then
                    addr @a2, str_b_warn
                else
                    addr @a2, str_b_pend
                end
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                a2 = mem64[stack + frame.verb_p]
                a3 = BTUI_VERB_COL_W
                invoke buf_put_padded
                a0 := r0
                a1 := lim
                a2 = ' '
                invoke buf_put_byte
                cur := r0

                // 4. Detail (23 cols) + " " (1 col) -> Detail column total = 24 cols
                match st
                when bt.BOOT_ST_WARN then
                    addr @a2, str_c_amber
                when bt.BOOT_ST_ACTIVE, bt.BOOT_ST_OK then
                    addr @a2, str_c_light
                else
                    addr @a2, str_c_border
                end
                a0 := cur
                a1 := lim
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                a2 = mem64[stack + frame.det_p]
                a3 = BTUI_DETAIL_COL_W
                invoke buf_put_padded
                a0 := r0
                a1 := lim
                a2 = ' '
                invoke buf_put_byte
                cur := r0

                // 5. Elapsed Time (7 cols) + trailing " " (1 col) -> total = 2+21+15+24+7+1 = 70 cols!
                a0 := cur
                a1 := lim
                addr @a2, str_c_border
                invoke buf_put_cstr
                cur := r0

                t0 = 0
                if st == bt.BOOT_ST_OK then
                    t0 = 1
                elseif st == bt.BOOT_ST_WARN then
                    t0 = 1
                end
                if t0 == 0 then
                    a0 := cur
                    a1 := lim
                    addr @a2, str_time_dash
                    invoke buf_put_cstr
                    cur := r0
                else
                    movi @t0, 99999
                    if ms >u t0 then
                        ms := t0
                    end
                    movi @t0, 9999
                    if ms <=u t0 then
                        a0 := cur
                        a1 := lim
                        a2 := ms
                        a3 = 4
                        invoke buf_put_u64_rjust
                        a0 := r0
                        a1 := lim
                        addr @a2, str_ms_sp
                        invoke buf_put_cstr
                        cur := r0
                    else
                        a0 := cur
                        a1 := lim
                        a2 := ms
                        a3 = 5
                        invoke buf_put_u64_rjust
                        a0 := r0
                        a1 := lim
                        addr @a2, str_ms_tight
                        invoke buf_put_cstr
                        cur := r0
                    end
                end

                a0 := cur
                a1 := lim
                a2 = ' '
                invoke buf_put_byte
                a0 := r0
                a1 := lim
                addr @a2, str_c_border
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_vl
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_rst
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_park_exit
                invoke buf_put_cstr
                t0 = 0
                mem8[r0] = t0

                addr_stack @a0, frame.buf
                invoke btui_emit_cstr
            .done:
            end
            ret
        end

    // btui_update_progress(arg0=pct_0_100, arg1=elapsed_ms)
    // In-place updates Row 15 progress bar "[████░░░] 100% ·   42 ms" and parks cursor at row 18.
    align 4
    contract btui_update_progress
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 576
        stack_net 0
    end
    btui_update_progress:
        do
            let in_pct @ abi.arg0, in_ms @ abi.arg1
            let cur @ abi.s0, lim @ abi.s1, pct @ abi.s2, ms @ abi.s3, cols @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(buf: u8[BTUI_BUF_CAP], filled: u64), align 16
                pct = in_pct
                ms = in_ms
                invoke btui_is_tui
                if r0 == 0 then
                    goto .done
                end

                if pct >u 100 then
                    pct = 100
                end
                a0 := pct
                invoke u64_pct_bar_cells
                mem64[stack + frame.filled] = r0

                addr_stack @cur, frame.buf
                lim = cur
                lim += BTUI_BUF_LAST

                a0 := cur
                a1 := lim
                a2 = bt.BOOT_ROW_BAR
                invoke buf_put_goto_row
                a0 := r0
                a1 := lim
                addr @a2, str_margin
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_c_border
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_vl
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_bar_l
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                a2 = '['
                invoke buf_put_byte
                a0 := r0
                a1 := lim
                addr @a2, str_c_green
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_blk_full
                a3 = mem64[stack + frame.filled]
                invoke buf_put_repeat
                a0 := r0
                a1 := lim
                addr @a2, str_c_border
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_blk_dim
                a3 = bt.BOOT_BAR_CELLS
                t0 = mem64[stack + frame.filled]
                a3 -= t0
                invoke buf_put_repeat
                a0 := r0
                a1 := lim
                addr @a2, str_bar_r
                invoke buf_put_cstr
                // Bold percentage: "  0%" .. "100%" (4 cols)
                a0 := r0
                a1 := lim
                addr @a2, str_c_bold_w
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                a2 := pct
                a3 = 3
                invoke buf_put_u64_rjust
                a0 := r0
                a1 := lim
                a2 = '%'
                invoke buf_put_byte
                // Muted " · <ms:4> ms"
                a0 := r0
                a1 := lim
                addr @a2, str_c_border
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_mid_sep
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                a2 := ms
                a3 = 4
                invoke buf_put_u64_rjust
                // cols so far = 2 + 1 + 46 + 2 + 4 + 3 + ms_cols + 3 = 61 + ms_cols
                cols = 61
                cols += r1
                a0 := r0
                a1 := lim
                addr @a2, str_ms_sp
                invoke buf_put_cstr
                cur := r0

                if cols <u bt.BOOT_INNER_W then
                    a2 = bt.BOOT_INNER_W
                    a2 -= cols
                    a0 := cur
                    a1 := lim
                    invoke buf_put_spaces
                    cur := r0
                end

                a0 := cur
                a1 := lim
                addr @a2, str_c_border
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_vl
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_rst
                invoke buf_put_cstr
                a0 := r0
                a1 := lim
                addr @a2, str_park_exit
                invoke buf_put_cstr
                t0 = 0
                mem8[r0] = t0

                addr_stack @a0, frame.buf
                invoke btui_emit_cstr
            .done:
            end
            ret
        end

    // btui_draw_frame(arg0=arch_cstr, arg1=ram_mib, arg2=cpus)
    // Clears terminal, hides cursor, and renders the full 72-col dynamic Boot TUI card initialized to pending.
    align 4
    contract btui_draw_frame
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 656
        stack_net 0
    end
    btui_draw_frame:
        do
            let in_arch @ abi.arg0, in_ram @ abi.arg1, in_cpus @ abi.arg2
            let arch_p @ abi.s0, ram @ abi.s1, cpus @ abi.s2, idx @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, r0 @ abi.ret0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                arch_p = in_arch
                ram = in_ram
                cpus = in_cpus
                invoke btui_is_tui
                if r0 == 0 then
                    goto .done
                end

                addr @a0, str_clear_hide
                invoke btui_emit_cstr

                // Row 2: Top rounded border
                a0 = bt.BOOT_ROW_TOP
                addr @a1, str_tl
                addr @a2, str_tr
                invoke btui_draw_border_row

                // Row 3: Header bar
                a0 := arch_p
                a1 := ram
                a2 := cpus
                invoke btui_update_header_cpus

                // Row 4: Divider 1
                a0 = bt.BOOT_ROW_DIV1
                addr @a1, str_ml
                addr @a2, str_mr
                invoke btui_draw_border_row

                // Row 5: Column headers
                invoke btui_draw_colhdr_row

                // Rows 6..13: All 8 stages initialized to pending
                idx = 0
                while idx <u bt.BOOT_STAGE_COUNT do
                    a0 := idx
                    a1 = bt.BOOT_ST_PENDING
                    addr @a2, str_pending
                    addr @a3, str_empty
                    a4 = 0
                    invoke btui_update_stage
                    idx += 1
                end

                // Row 14: Divider 2
                a0 = bt.BOOT_ROW_DIV2
                addr @a1, str_ml
                addr @a2, str_mr
                invoke btui_draw_border_row

                // Row 15: Initial 0% progress bar
                a0 = 0
                a1 = 0
                invoke btui_update_progress

                // Row 16: Bottom rounded border (also parks cursor at Row 18)
                a0 = bt.BOOT_ROW_BOTTOM
                addr @a1, str_bl
                addr @a2, str_br
                invoke btui_draw_border_row
            .done:
            end
            ret
        end
end
