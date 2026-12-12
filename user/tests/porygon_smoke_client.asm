// user/tests/porygon_smoke_client.asm — Standalone Zero-Ambient-Capability CSD Protocol v1 Smoke Client
// Pure Dual-Arch Kyogre Assembly (`sysv_x64` + `aapcs64`), 100% PIC, Strict W^X GEX_KIND_USER, `--no-simd`.
// Uses ONLY Slot 0..2 (Self Proc/VmSpace/Job) and Slot 3 (proto.HANDLE_WINDOW).
//
// Interactive CSD geometry (logical points):
//   - HeaderBar:       y in [0..38)
//       Close btn:     x in [0..34)              -> MSG_CLOSE + clean exit
//       Maximize btn:  x in [width-34..width)    -> MSG_REQUEST_STATE(REQUEST_TOGGLE_MAX)
//       Drag region:   x in [34..width-34)       -> MSG_BEGIN_MOVE(live press_serial)
//   - Left edge:       x in [0..12), y >= 38     -> MSG_BEGIN_RESIZE(live press_serial, EDGE_LEFT)
//   - Content tile:    x in [60..160), y in [80..180) -> toggles color & sends 1 inline DamageRect
//   - Bogus-serial pad: x in [180..260), y in [80..180) -> sends MSG_BEGIN_MOVE(0xDEAD) (must be rejected!)
//   - Keys (KEY_DOWN): 'm' toggle maximize, 'b' bogus-serial begin_move(0xDEAD), 'q' clean close.

import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/mem.asm" as mem
import "std/gfx/blit.asm" as blit
import "user/lib/system_calls.asm" as usys
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color
import "user/lib/gfx/surface.asm" as surface
import "user/lib/emerald/protocol.asm" as proto
import "user/lib/emerald/client.asm" as window
import "user/lib/emerald/runtime.asm" as rt

export _start

// ============================================================================
// Client State Layout
// ============================================================================

struct ClientState, layout=c
    pool:            rt.SurfacePool // +0x00 (104 B: backing VmObj, old pool, native_w/h, pool_gen, frame_seq, cur_slot, pacing)
    port_h:          u64            // +0x68
    log_w:           u32            // +0x70
    log_h:           u32            // +0x74
    scale_q16:       u32            // +0x78
    theme:           u32            // +0x7C
    accent:          u32            // +0x80
    states:          u32            // +0x84
    config_serial:   u32            // +0x88
    tile_toggled:    u32            // +0x8C
    should_exit:     u32            // +0x90
    _pad:            u32            // +0x94
end
assert ClientState.SIZE == 0x98
assert ClientState.ALIGN == 8

// ============================================================================
// Machine-Checked Routine Contracts
// ============================================================================

contract draw_and_present_full
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 832
    stack_net 0
end

contract draw_and_present_tile_damage
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 832
    stack_net 0
end

contract update_status_title
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 448
    stack_net 0
end

contract handle_event
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 1664
    stack_net 0
end

// ============================================================================
// Read-Only Data & BSS
// ============================================================================

region rodata, alloc, align=8
    str_init_title:   byte "Smoke CSD", 0
    str_app_id:       byte "ruby.smoke", 0
    str_pfx_smoke:    byte "Smoke ", 0
    str_clip_payload: byte "RubyClip!", 0
    str_clip_pfx:     byte "Clip:", 0
    str_drag_payload: byte "DropOK!", 0
    str_drop_pfx:     byte "Drop:", 0

    emit math.rodata
    emit color.rodata
end

region bss, write, nobits, align=16
    cstate:      reserve u8[ClientState.SIZE]
    open_req:    reserve u8[proto.OpenRequest.SIZE]
    ev_rx_buf:   reserve u8[ipc.CHAN_MAX_MSG_BYTES]
    port_evs:    reserve u8[8 * ipc.PortEvent.SIZE]
    title_buf:   reserve u8[48]
end

// ============================================================================
// Executable Code
// ============================================================================

region text, exec, align=16

    // update_status_title() — sets title to "Smoke <nw>x<nh> t<theme>" for ShellControl telemetry
    align 4
    update_status_title:
        do
            let dst @ abi.s0, pos @ abi.s1, val @ abi.s2, tmp_i @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(dig: u8[16]), align 16
                addr @dst, title_buf
                pos = 0
                // Copy "Smoke "
                addr @t0, str_pfx_smoke
                while pos <u 6 do
                    t1 = mem8[t0 + pos]
                    mem8[dst + pos] = t1
                    pos += 1
                end

                // Append native_w
                addr @t0, cstate
                val:32 = mem32[t0 + ClientState.pool + rt.SurfacePool.native_w]
                tmp_i = 15
                if val == 0 then
                    addr_stack @t0, frame.dig
                    t1 = '0'
                    mem8[t0 + tmp_i] = t1
                    tmp_i -= 1
                else
                    while val ~= 0 do
                        a0 := val
                        a1 = 10
                        invoke math.divide_unsigned_64
                        t0 := r0
                        t1 = 10
                        t0 *= t1
                        t1 := val
                        t1 -= t0
                        t1 += '0'
                        addr_stack @t0, frame.dig
                        mem8[t0 + tmp_i] = t1
                        tmp_i -= 1
                        val := r0
                    end
                end
                tmp_i += 1
                while tmp_i <u 16 do
                    addr_stack @t0, frame.dig
                    t1 = mem8[t0 + tmp_i]
                    mem8[dst + pos] = t1
                    pos += 1
                    tmp_i += 1
                end

                // 'x'
                t1 = 'x'
                mem8[dst + pos] = t1
                pos += 1

                // Append native_h
                addr @t0, cstate
                val:32 = mem32[t0 + ClientState.pool + rt.SurfacePool.native_h]
                tmp_i = 15
                if val == 0 then
                    addr_stack @t0, frame.dig
                    t1 = '0'
                    mem8[t0 + tmp_i] = t1
                    tmp_i -= 1
                else
                    while val ~= 0 do
                        a0 := val
                        a1 = 10
                        invoke math.divide_unsigned_64
                        t0 := r0
                        t1 = 10
                        t0 *= t1
                        t1 := val
                        t1 -= t0
                        t1 += '0'
                        addr_stack @t0, frame.dig
                        mem8[t0 + tmp_i] = t1
                        tmp_i -= 1
                        val := r0
                    end
                end
                tmp_i += 1
                while tmp_i <u 16 do
                    addr_stack @t0, frame.dig
                    t1 = mem8[t0 + tmp_i]
                    mem8[dst + pos] = t1
                    pos += 1
                    tmp_i += 1
                end

                // " t" + theme digit
                t1 = ' '
                mem8[dst + pos] = t1
                pos += 1
                t1 = 't'
                mem8[dst + pos] = t1
                pos += 1
                addr @t0, cstate
                t1:32 = mem32[t0 + ClientState.theme]
                t1 += '0'
                mem8[dst + pos] = t1
                pos += 1

                movi @a0, proto.HANDLE_WINDOW
                addr @a1, title_buf
                a2 := pos
                invoke window.set_title
            end
            ret
        end

    // draw_and_present_full() — renders elementary CSD chrome + buttons + content tile & presents full frame
    align 4
    draw_and_present_full:
        do
            let slot_i @ abi.s0, nw @ abi.s1, nh @ abi.s2, sc_q @ abi.s3, hb_h @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, cstate
            t1 = mem64[t0 + ClientState.pool + rt.SurfacePool.vmo_va]
            if t1 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(surf: u8[blit.BlitSurface.SIZE], box: u8[surface.RoundedBoxSpec.SIZE], tx: u64, ty: u64, tw: u64, th: u64), align 16
                addr @t0, cstate
                slot_i:32 = mem32[t0 + ClientState.pool + rt.SurfacePool.cur_slot]
                slot_i ^= 1
                mem32[t0 + ClientState.pool + rt.SurfacePool.cur_slot] = slot_i:32
                nw:32 = mem32[t0 + ClientState.pool + rt.SurfacePool.native_w]
                nh:32 = mem32[t0 + ClientState.pool + rt.SurfacePool.native_h]
                sc_q:32 = mem32[t0 + ClientState.scale_q16]

                a1 = mem64[t0 + ClientState.pool + rt.SurfacePool.vmo_va]
                if slot_i ~= 0 then
                    t1 = mem64[t0 + ClientState.pool + rt.SurfacePool.slot_stride]
                    a1 += t1
                end
                addr_stack @a0, frame.surf
                a2 := nw
                a3 := nh
                a4 := nw
                invoke blit.surface_init

                // 1. Fill full window body with Light or Dark elementary background
                addr @t0, cstate
                t1:32 = mem32[t0 + ClientState.theme]
                if t1:32 == color.THEME_DARK then
                    movi @a5, 0xFF2B2B2B
                else
                    movi @a5, 0xFFFAFAFA
                end
                addr_stack @a0, frame.surf
                a1 = 0
                a2 = 0
                a3 := nw
                a4 := nh
                invoke blit.fill_rect

                // 2. Elementary CSD HeaderBar (38 pt scaled)
                a0 = 38
                a1 := sc_q
                invoke math.scale_q16_min1
                hb_h := r0
                if hb_h >u nh then
                    hb_h := nh
                end

                addr_stack @a1, frame.box
                t0 = 0
                mem32[a1 + surface.RoundedBoxSpec.x] = t0:32
                mem32[a1 + surface.RoundedBoxSpec.y] = t0:32
                mem32[a1 + surface.RoundedBoxSpec.width] = nw:32
                mem32[a1 + surface.RoundedBoxSpec.height] = hb_h:32
                mem32[a1 + surface.RoundedBoxSpec.radius_px] = t0:32
                mem32[a1 + surface.RoundedBoxSpec._pad] = t0:32
                addr @t0, cstate
                t1:32 = mem32[t0 + ClientState.theme]
                if t1:32 == color.THEME_DARK then
                    movi @t0, 0xFF3A3A3A
                    mem32[a1 + surface.RoundedBoxSpec.fill_top] = t0:32
                    movi @t0, 0xFF2F2F2F
                    mem32[a1 + surface.RoundedBoxSpec.fill_bottom] = t0:32
                    movi @t0, 0xFF181818
                    mem32[a1 + surface.RoundedBoxSpec.border_color] = t0:32
                    movi @t0, 0xFF4A4A4A
                    mem32[a1 + surface.RoundedBoxSpec.highlight_color] = t0:32
                else
                    movi @t0, 0xFFEDEDED
                    mem32[a1 + surface.RoundedBoxSpec.fill_top] = t0:32
                    movi @t0, 0xFFDFDFDF
                    mem32[a1 + surface.RoundedBoxSpec.fill_bottom] = t0:32
                    movi @t0, 0xFFB8B8B8
                    mem32[a1 + surface.RoundedBoxSpec.border_color] = t0:32
                    movi @t0, 0xFFFFFFFF
                    mem32[a1 + surface.RoundedBoxSpec.highlight_color] = t0:32
                end
                addr_stack @a0, frame.surf
                invoke surface.draw_bordered_box

                // 3. Close button (left) & Maximize button (right)
                a0 = 12
                a1 := sc_q
                invoke math.scale_q16_min1
                mem64[stack + frame.tx] = r0
                a0 = 11
                a1 := sc_q
                invoke math.scale_q16_min1
                mem64[stack + frame.ty] = r0
                a0 = 16
                a1 := sc_q
                invoke math.scale_q16_min1
                mem64[stack + frame.tw] = r0

                addr_stack @a0, frame.surf
                a1 = mem64[stack + frame.tx]
                a2 = mem64[stack + frame.ty]
                a3 = mem64[stack + frame.tw]
                a4 := a3
                movi @a5, 0xFFED5353            // Close red
                invoke blit.fill_rect

                addr_stack @a0, frame.surf
                a1 := nw
                t0 = mem64[stack + frame.tx]
                t1 = mem64[stack + frame.tw]
                t0 += t1
                if a1 >u t0 then
                    a1 -= t0
                else
                    a1 = 0
                end
                a2 = mem64[stack + frame.ty]
                a3 = mem64[stack + frame.tw]
                a4 := a3
                movi @a5, 0xFF68B723            // Maximize green
                invoke blit.fill_rect

                // 4. Interactive Content Tile: logical [60, 80, 100, 100]
                a0 = 60
                a1 := sc_q
                invoke math.scale_q16
                mem64[stack + frame.tx] = r0
                a0 = 80
                a1 := sc_q
                invoke math.scale_q16
                mem64[stack + frame.ty] = r0
                a0 = 100
                a1 := sc_q
                invoke math.scale_q16_min1
                mem64[stack + frame.tw] = r0
                mem64[stack + frame.th] = r0

                addr @t0, cstate
                t1:32 = mem32[t0 + ClientState.tile_toggled]
                if t1:32 ~= 0 then
                    movi @a5, 0xFFF37329        // Toggled bright Orange
                else
                    a0:32 = mem32[t0 + ClientState.accent]
                    a1 = color.SHADE_500
                    invoke color.accent_shade
                    a5 := r0                    // Default Aqua accent (Blue #3689E6)
                end
                addr_stack @a0, frame.surf
                a1 = mem64[stack + frame.tx]
                a2 = mem64[stack + frame.ty]
                a3 = mem64[stack + frame.tw]
                a4 = mem64[stack + frame.th]
                invoke blit.fill_rect

                // 5. Present full surface (damage_count = 0)
                addr @t0, cstate
                a2:32 = mem32[t0 + ClientState.pool + rt.SurfacePool.frame_seq]
                a2 += 1
                mem32[t0 + ClientState.pool + rt.SurfacePool.frame_seq] = a2:32
                a3:32 = mem32[t0 + ClientState.config_serial]
                movi @a0, proto.HANDLE_WINDOW
                a1 := slot_i
                a4 = 0
                a5 = 0
                invoke window.present_damage

                // Free any deferred old pool now that Porygon promoted the new pool!
                addr @a0, cstate
                invoke rt.retire_old_pool
            end
            ret
        end

    // draw_and_present_tile_damage() — updates ONLY the content tile in current slot & sends 1 inline DamageRect!
    align 4
    draw_and_present_tile_damage:
        do
            let slot_i @ abi.s0, nw @ abi.s1, nh @ abi.s2, sc_q @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, cstate
            t1 = mem64[t0 + ClientState.pool + rt.SurfacePool.vmo_va]
            if t1 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(surf: u8[blit.BlitSurface.SIZE], dmg: u8[proto.DamageRect.SIZE]), align 16
                addr @t0, cstate
                slot_i:32 = mem32[t0 + ClientState.pool + rt.SurfacePool.cur_slot]
                nw:32 = mem32[t0 + ClientState.pool + rt.SurfacePool.native_w]
                nh:32 = mem32[t0 + ClientState.pool + rt.SurfacePool.native_h]
                sc_q:32 = mem32[t0 + ClientState.scale_q16]

                a1 = mem64[t0 + ClientState.pool + rt.SurfacePool.vmo_va]
                if slot_i ~= 0 then
                    t1 = mem64[t0 + ClientState.pool + rt.SurfacePool.slot_stride]
                    a1 += t1
                end
                addr_stack @a0, frame.surf
                a2 := nw
                a3 := nh
                a4 := nw
                invoke blit.surface_init

                a0 = 60
                a1 := sc_q
                invoke math.scale_q16
                addr_stack @t0, frame.dmg
                mem32[t0 + proto.DamageRect.x] = r0:32
                a0 = 80
                a1 := sc_q
                invoke math.scale_q16
                addr_stack @t0, frame.dmg
                mem32[t0 + proto.DamageRect.y] = r0:32
                a0 = 100
                a1 := sc_q
                invoke math.scale_q16_min1
                addr_stack @t0, frame.dmg
                mem32[t0 + proto.DamageRect.width] = r0:32
                mem32[t0 + proto.DamageRect.height] = r0:32

                addr @t0, cstate
                t1:32 = mem32[t0 + ClientState.tile_toggled]
                if t1:32 ~= 0 then
                    movi @a5, 0xFFF37329
                else
                    a0:32 = mem32[t0 + ClientState.accent]
                    a1 = color.SHADE_500
                    invoke color.accent_shade
                    a5 := r0
                end
                addr_stack @t0, frame.dmg
                addr_stack @a0, frame.surf
                a1:32 = mem32[t0 + proto.DamageRect.x]
                a2:32 = mem32[t0 + proto.DamageRect.y]
                a3:32 = mem32[t0 + proto.DamageRect.width]
                a4:32 = mem32[t0 + proto.DamageRect.height]
                invoke blit.fill_rect

                // Submit 1 inline DamageRect via window.present_damage!
                addr @t0, cstate
                a2:32 = mem32[t0 + ClientState.pool + rt.SurfacePool.frame_seq]
                a2 += 1
                mem32[t0 + ClientState.pool + rt.SurfacePool.frame_seq] = a2:32
                a3:32 = mem32[t0 + ClientState.config_serial]
                movi @a0, proto.HANDLE_WINDOW
                a1 := slot_i
                addr_stack @a4, frame.dmg
                a5 = 1
                invoke window.present_damage
            end
            ret
        end

    // handle_event(buf_ptr, blen)
    align 4
    handle_event:
        do
            let bufp @ abi.s0, blen @ abi.s1, kind @ abi.s2, lx @ abi.s3, ly @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a1 <u proto.Header.SIZE then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(dreq: u8[proto.DragRequest.SIZE]), align 16
                bufp := a0
                blen := a1
                kind = mem16[bufp + proto.Header.kind]

                if kind == proto.EVENT_CONFIGURED then
                    if blen <u proto.ConfigureEvent.SIZE then
                        goto .done
                    end
                    addr @t0, cstate
                    t1:32 = mem32[bufp + proto.Header.serial]
                    mem32[t0 + ClientState.config_serial] = t1:32
                    a0:32 = mem32[bufp + proto.ConfigureEvent.width]
                    mem32[t0 + ClientState.log_w] = a0:32
                    a0:32 = mem32[bufp + proto.ConfigureEvent.height]
                    mem32[t0 + ClientState.log_h] = a0:32
                    a0:32 = mem32[bufp + proto.ConfigureEvent.scale_q16]
                    mem32[t0 + ClientState.scale_q16] = a0:32
                    a0:32 = mem32[bufp + proto.ConfigureEvent.theme]
                    mem32[t0 + ClientState.theme] = a0:32
                    a0:32 = mem32[bufp + proto.ConfigureEvent.accent]
                    mem32[t0 + ClientState.accent] = a0:32
                    a0:32 = mem32[bufp + proto.ConfigureEvent.states]
                    mem32[t0 + ClientState.states] = a0:32

                    movi @a0, proto.HANDLE_WINDOW
                    a1:32 = mem32[bufp + proto.Header.serial]
                    invoke window.ack_configure

                    addr @a0, cstate
                    movi @a1, proto.HANDLE_WINDOW
                    a2:32 = mem32[bufp + proto.ConfigureEvent.native_width]
                    a3:32 = mem32[bufp + proto.ConfigureEvent.native_height]
                    a4 = 64
                    a5 = 64
                    invoke rt.ensure_pool_size
                    if r0 ~= 0 then
                        invoke draw_and_present_full
                        invoke update_status_title
                    end

                elseif kind == proto.EVENT_POINTER then
                    if blen <u proto.PointerEvent.SIZE then
                        goto .done
                    end
                    t0:32 = mem32[bufp + proto.PointerEvent.kind]
                    if t0:32 ~= proto.POINTER_DOWN then
                        goto .done
                    end
                    t0:32 = mem32[bufp + proto.PointerEvent.button]
                    if t0:32 ~= 1 then
                        goto .done
                    end

                    // Convert Q24.8 surface-local coordinates to integer logical points
                    lx = smem32[bufp + proto.PointerEvent.x_q8]
                    ly = smem32[bufp + proto.PointerEvent.y_q8]
                    lx >>>= 8
                    ly >>>= 8

                    if ly <s 38 then
                        // HeaderBar hit testing
                        if lx <s 34 then
                            // Close button
                            movi @a0, proto.HANDLE_WINDOW
                            invoke window.close
                            addr @t0, cstate
                            t1 = 1
                            mem32[t0 + ClientState.should_exit] = t1:32
                        else
                            addr @t0, cstate
                            t1:32 = mem32[t0 + ClientState.log_w]
                            t1 -= 34
                            if lx >=s t1 then
                                // Maximize / Restore toggle button
                                movi @a0, proto.HANDLE_WINDOW
                                a1 = proto.REQUEST_TOGGLE_MAX
                                invoke window.request_state
                            else
                                // HeaderBar drag -> serial-validated MSG_BEGIN_MOVE
                                movi @a0, proto.HANDLE_WINDOW
                                a1:32 = mem32[bufp + proto.PointerEvent.press_serial]
                                invoke window.begin_move
                            end
                        end
                    elseif lx <s 12 then
                        // Left border -> anchored EDGE_LEFT resize!
                        movi @a0, proto.HANDLE_WINDOW
                        a1:32 = mem32[bufp + proto.PointerEvent.press_serial]
                        a2 = proto.EDGE_LEFT
                        invoke window.begin_resize
                    elseif ly >=s 80 then
                        if ly <s 180 then
                            if lx >=s 60 then
                                if lx <s 160 then
                                    // Content tile click -> toggle color & submit 1 inline DamageRect!
                                    addr @t0, cstate
                                    t1:32 = mem32[t0 + ClientState.tile_toggled]
                                    t1 ^= 1
                                    mem32[t0 + ClientState.tile_toggled] = t1:32
                                    invoke draw_and_present_tile_damage
                                elseif lx >=s 180 then
                                    if lx <s 260 then
                                        // Negative test pad -> send bogus serial 0xDEAD!
                                        movi @a0, proto.HANDLE_WINDOW
                                        movi @a1, 0xDEAD
                                        invoke window.begin_move
                                    elseif lx >=s 280 then
                                        if lx <s 360 then
                                            // Drag-and-Drop pad -> serial-validated MSG_BEGIN_DRAG!
                                            addr_stack @t0, frame.dreq
                                            a0 = 0
                                            t1 = 0
                                            while a0 <u proto.DragRequest.SIZE do
                                                mem64[t0 + a0] = t1
                                                a0 += 8
                                            end
                                            t1 = proto.MSG_BEGIN_DRAG
                                            mem16[t0 + proto.Header.kind] = t1
                                            t1 = proto.DragRequest.SIZE
                                            mem32[t0 + proto.Header.size] = t1:32
                                            t1:32 = mem32[bufp + proto.PointerEvent.press_serial]
                                            mem32[t0 + proto.Header.serial] = t1:32
                                            t1 = 3
                                            mem32[t0 + proto.DragRequest.kind] = t1:32
                                            t1 = 7
                                            mem32[t0 + proto.DragRequest.payload_len] = t1:32
                                            addr @a1, str_drag_payload
                                            a2 := t0
                                            a2 += proto.DragRequest.payload
                                            a0 = 0
                                            while a0 <u 7 do
                                                t1 = mem8[a1 + a0]
                                                mem8[a2 + a0] = t1
                                                a0 += 1
                                            end
                                            movi @a0, proto.HANDLE_WINDOW
                                            a1 := t0
                                            a2 = proto.DragRequest.SIZE
                                            a3 = 0
                                            invoke window.send_raw
                                        end
                                    end
                                end
                            end
                        end
                    end

                elseif kind == proto.EVENT_KEY then
                    if blen <u proto.KeyEvent.SIZE then
                        goto .done
                    end
                    t0:32 = mem32[bufp + proto.KeyEvent.key_flags]
                    t0 &= devt.KEY_DOWN
                    if t0 == 0 then
                        goto .done
                    end
                    t0:32 = mem32[bufp + proto.KeyEvent.utf32]
                    if t0 == 'm' then
                        movi @a0, proto.HANDLE_WINDOW
                        a1 = proto.REQUEST_TOGGLE_MAX
                        invoke window.request_state
                    elseif t0 == 'b' then
                        movi @a0, proto.HANDLE_WINDOW
                        movi @a1, 0xDEAD
                        invoke window.begin_move
                    elseif t0 == 'c' then
                        movi @a0, proto.HANDLE_WINDOW
                        addr @a1, str_clip_payload
                        a2 = 9
                        invoke window.clipboard_set
                        movi @a0, proto.HANDLE_WINDOW
                        invoke window.clipboard_get
                    elseif t0 == 'p' then
                        movi @a0, proto.HANDLE_WINDOW
                        a1 = proto.CURSOR_TEXT
                        invoke window.set_cursor
                    elseif t0 == 'r' then
                        movi @a0, proto.HANDLE_WINDOW
                        a1 = proto.CURSOR_DEFAULT
                        invoke window.set_cursor
                    elseif t0 == 'q' then
                        movi @a0, proto.HANDLE_WINDOW
                        invoke window.close
                        addr @t0, cstate
                        t1 = 1
                        mem32[t0 + ClientState.should_exit] = t1:32
                    end

                elseif kind == proto.EVENT_CLIPBOARD_DATA then
                    a0:32 = mem32[bufp + proto.Header.aux]
                    a1 := blen
                    a1 -= proto.Header.SIZE
                    if a0 >u a1 then
                        a0 := a1
                    end
                    if a0 >u 40 then
                        a0 = 40
                    end
                    addr @a1, title_buf
                    addr @a2, str_clip_pfx
                    t0 = 0
                    while t0 <u 5 do
                        t1 = mem8[a2 + t0]
                        mem8[a1 + t0] = t1
                        t0 += 1
                    end
                    a2 := bufp
                    a2 += proto.Header.SIZE
                    a3 := a1
                    a3 += 5
                    t0 = 0
                    while t0 <u a0 do
                        t1 = mem8[a2 + t0]
                        mem8[a3 + t0] = t1
                        t0 += 1
                    end
                    a2 := a0
                    a2 += 5
                    movi @a0, proto.HANDLE_WINDOW
                    invoke window.set_title

                elseif kind == proto.EVENT_DROP then
                    if blen >=u proto.DropEvent.SIZE then
                        a0:32 = mem32[bufp + proto.DropEvent.payload_len]
                        a1 := blen
                        a1 -= proto.DropEvent.SIZE
                        if a0 >u a1 then
                            a0 := a1
                        end
                        if a0 >u 40 then
                            a0 = 40
                        end
                        addr @a1, title_buf
                        addr @a2, str_drop_pfx
                        t0 = 0
                        while t0 <u 5 do
                            t1 = mem8[a2 + t0]
                            mem8[a1 + t0] = t1
                            t0 += 1
                        end
                        a2 := bufp
                        a2 += proto.DropEvent.SIZE
                        a3 := a1
                        a3 += 5
                        t0 = 0
                        while t0 <u a0 do
                            t1 = mem8[a2 + t0]
                            mem8[a3 + t0] = t1
                            t0 += 1
                        end
                        a2 := a0
                        a2 += 5
                        movi @a0, proto.HANDLE_WINDOW
                        invoke window.set_title
                    end

                elseif kind == proto.EVENT_CLOSE_REQUESTED then
                    movi @a0, proto.HANDLE_WINDOW
                    invoke window.close
                    addr @t0, cstate
                    t1 = 1
                    mem32[t0 + ClientState.should_exit] = t1:32
                end
            .done:
            end
            ret
        end

    // ---- Entry Point ----
    align 4
    _start:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            // 1. Create private Port and bind Slot 3 (proto.HANDLE_WINDOW)
            a0 = sc.SYS_PORT_CREATE
            movi @a1, proto.HANDLE_SELF_JOB
            a2 = 16
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .exit_now
            end
            addr @t0, cstate
            mem64[t0 + ClientState.port_h] = r0

            a1 := r0
            a0 = sc.SYS_PORT_BIND
            movi @a2, proto.HANDLE_WINDOW
            a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
            a4 = 1
            a5 = 0
            invoke usys.u_syscall5

            // 2. Open pure-CSD toplevel window (480x320)
            addr @a1, open_req
            a0 = 0
            t0 = 0
            while a0 <u proto.OpenRequest.SIZE do
                mem64[a1 + a0] = t0
                a0 += 8
            end
            t0 = proto.ROLE_WINDOW
            mem32[a1 + proto.OpenRequest.role] = t0:32
            t0 = 6
            mem32[a1 + proto.OpenRequest.corner_radius] = t0:32
            t0 = 480
            mem32[a1 + proto.OpenRequest.width] = t0:32
            t0 = 320
            mem32[a1 + proto.OpenRequest.height] = t0:32
            t0 = 240
            mem32[a1 + proto.OpenRequest.min_width] = t0:32
            t0 = 160
            mem32[a1 + proto.OpenRequest.min_height] = t0:32
            t0 = proto.FLAG_RESIZABLE | proto.FLAG_CLOSABLE | proto.FLAG_MAXIMIZABLE | proto.FLAG_PREMUL_ALPHA | proto.FLAG_ROUNDED_CLIP
            mem32[a1 + proto.OpenRequest.surface_flags] = t0:32
            t0 = 9
            mem32[a1 + proto.OpenRequest.title_len] = t0:32
            t0 = 10
            mem32[a1 + proto.OpenRequest.app_id_len] = t0:32

            addr @a2, str_init_title
            a3 := a1
            a3 += proto.OpenRequest.title
            a0 = 0
            while a0 <u 9 do
                t0 = mem8[a2 + a0]
                mem8[a3 + a0] = t0
                a0 += 1
            end

            addr @a2, str_app_id
            a3 := a1
            a3 += proto.OpenRequest.app_id
            a0 = 0
            while a0 <u 10 do
                t0 = mem8[a2 + a0]
                mem8[a3 + a0] = t0
                a0 += 1
            end

            movi @a0, proto.HANDLE_WINDOW
            invoke window.open

            // 3. 0% Idle CPU Port-Blocked Event Loop
        .wait_loop:
            addr @t0, cstate
            t1:32 = mem32[t0 + ClientState.should_exit]
            if t1:32 ~= 0 then
                goto .exit_now
            end

            a0 = sc.SYS_PORT_WAIT
            a1 = mem64[t0 + ClientState.port_h]
            addr @a2, port_evs
            a3 = 8
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .wait_loop
            end

            // Drain all queued channel events
        .drain:
            movi @a0, proto.HANDLE_WINDOW
            addr @a1, ev_rx_buf
            movi @a2, ipc.CHAN_MAX_MSG_BYTES
            a3 = 0
            invoke window.receive_event
            t0 = err.ERR_AGAIN
            if r1 == t0 then
                goto .wait_loop
            end
            if r1 ~= err.OK then
                goto .exit_now
            end
            a1 := r0
            addr @a0, ev_rx_buf
            invoke handle_event
            addr @t0, cstate
            t1:32 = mem32[t0 + ClientState.should_exit]
            if t1:32 ~= 0 then
                goto .exit_now
            end
            goto .drain

        .exit_now:
            // Cleanly release backing VMOs before exiting
            addr @t0, cstate
            a0 = mem64[t0 + ClientState.pool + rt.SurfacePool.vmo_h]
            a1 = mem64[t0 + ClientState.pool + rt.SurfacePool.vmo_va]
            a2 = mem64[t0 + ClientState.pool + rt.SurfacePool.vmo_bytes]
            invoke rt.free_vmo

            addr @a0, cstate
            invoke rt.retire_old_pool

            a0 = sc.SYS_PROC_EXIT
            a1 = 0
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
        .spin:
            a0 = sc.SYS_THREAD_YIELD
            a1 = 0
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            goto .spin
        end

    emit mem.text
    emit usys.text
    emit blit.text
    emit math.text
    emit color.text
    emit surface.text
    emit window.text
    emit rt.text
end
