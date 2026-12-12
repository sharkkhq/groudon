// user/milotic/milotic.asm — Shared Milotic Kahlua App Runner (EXE_KIND_USER, 100% PIC, Strict W^X, Dual-Arch)
// Normative Specs: docs/spec/14-emerald-architecture.md & docs/spec/15-milotic-uiml-and-css.md
//
// Shared Read-Only Code, Independently Isolated Processes:
//   Each Kahlua `.app` instance executes in its own Proc, VmSpace, Job quota, Kahlua heap, and handle table.
//   Multiple Kahlua apps share ONLY this immutable, sealed RO `milotic.exe` executable VmObj.
//
// Standard Graphical App Handle Slots (Zero Ambient Authority):
//   Slot 0: Self Proc   | Slot 1: Self VmSpace | Slot 2: Self Job
//   Slot 3: HANDLE_WINDOW (private ChannelEnd to porygon.exe)
//   Slot 4: HANDLE_FONTS  (RO VmObj: fonts.glyf — raw "GLYF" at +0 or u64-len prefixed at +8)
//   Slot 5: HANDLE_ICONS  (RO VmObj: icons.vpk / core_icons.vpk — raw "VPK2" at +0 or u64-len prefixed at +8)
//   Slot 6: HANDLE_BUNDLE  (Storage Protocol v1 ChannelEnd for `.app/` dir bundle OR RO VmObj for flat GRD1 fallback)
//   Slot 7: HANDLE_EXTRA     (optional: ChannelEnd for system_settings)
//   Slot 8: HANDLE_STORAGE   (optional: ChannelEnd for Storage Protocol v1 via storage.exe)
//   Slot 9: HANDLE_TELEMETRY (optional: read-only DEV_KIND_TELEMETRY OBJ_DEVICE)

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/sys_types.asm" as st
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/mem.asm" as mem
import "std/str.asm" as str
import "std/toml.asm" as toml
import "std/enc/codec.asm" as codec
import "std/compress/deflate.asm" as deflate
import "std/gfx/png.asm" as png
import "std/gfx/qoi.asm" as qoi
import "std/gfx/blit.asm" as blit
import "user/lib/system_calls.asm" as usys
import "user/lib/grd1.asm" as grd1
import "user/lib/storage.asm" as storage
import "user/gfs/protocol/storage_protocol.asm" as sproto
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color
import "user/lib/gfx/motion.asm" as motion
import "user/lib/gfx/surface.asm" as surf
import "user/lib/gfx/blur_shadow.asm" as effects
import "user/lib/gfx/font.asm" as font
import "user/vex/vector.asm" as vec
import "user/lib/gfx/jpeg.asm" as jpeg
import "user/lib/emerald/protocol.asm" as proto
import "user/lib/emerald/client.asm" as window
import "user/lib/emerald/runtime.asm" as rt
import "user/lib/milotic/types.asm" as mtypes
import "user/lib/milotic/uiml.asm" as muiml
import "user/lib/milotic/css.asm" as mcss
import "user/lib/milotic/layout.asm" as mlay
import "user/lib/milotic/render.asm" as mren
import "user/lib/milotic/milotic.asm" as milotic
import "kahlua/lib.asm" as klua
import "kahlua/vm.asm" as kvm
import "user/milotic/runner_core.asm" as rcore

export _start

// Single-Port event correlation keys
KEY_WINDOW       = 1
KEY_TOAST_TIMER  = 2
KEY_SETTINGS     = 3
KEY_APP_TIMER    = 4
KEY_ANIM_TIMER   = 5

ANIM_FRAME_NS    = 16000000
KAHLUA_OUT_CAP   = 2048
CALLBACK_BUF_CAP = 512
TOAST_TIMEOUT_NS = 3000000000
TELEM_CPUS_CAP   = 128

// ============================================================================
// OS Runtime State (small BSS; large arenas live in private RW VmObjs)
// ============================================================================

struct RuntimeState, layout=c
    pool:                rt.SurfacePool // +0x00  (368 B: backing VmObj, old pool, native_w/h, cursor, frame pacing, prev_dirty_rects)
    port_h:              u64            // +0x68
    toast_timer_id:      u64            // +0x70
    arena_vmo_h:         u64            // +0x78  2.5 MiB Milotic arenas VmObj
    arena_va:            u64            // +0x80
    kheap_vmo_h:         u64            // +0x88  1 MiB isolated Kahlua heap VmObj
    kheap_va:            u64            // +0x90
    fonts_va:            u64            // +0x98  prefix-stripped Slot 4 data_ptr from rt.map_ro_asset_vmo (fallback only, never unmapped)
    fonts_map_len:       u64            // +0xA0  prefix-stripped Slot 4 data_len from rt.map_ro_asset_vmo (fallback only, never unmapped)
    fonts_ready:         u32            // +0xA8
    config_serial:       u32            // +0xAC
    icons_data_ptr:      u64            // +0xB0  mapped RO icons.vpk
    icons_data_len:      u64            // +0xB8
    bundle_data_ptr:     u64            // +0xC0  mapped RO .app GRD1 bundle
    bundle_data_len:     u64            // +0xC8
    fs_port_h:           u64            // +0xD0  optional Port slot passed to storage.*
    settings_h:          u64            // +0xD8  optional system_settings ChannelEnd (Slot 7)
    storage_h:           u64            // +0xE0  optional Storage Protocol v1 ChannelEnd (Slot 8)
    media_vmo_h:         u64            // +0xE8  on-demand decoded media RW VmObj
    media_va:            u64            // +0xF0  mapped VA of media_vmo_h
    extra_kind:          u32            // +0xF8
    _pad0:               u32            // +0xFC
    custom_font_vmo:     u64            // +0x100 active hot-swapped GLYF RO VmObj handle
    custom_font_va:      u64            // +0x108 mapped RO VA of custom_font_vmo
    custom_font_mlen:    u64            // +0x110 mapped byte length of custom_font_vmo
    app_timer_id:        u64            // +0x118 active periodic app timer id (0 = unarmed)
    has_telemetry:       u32            // +0x120 1 if Slot 9 read-only OBJ_DEVICE telemetry handle is present
    anim_timer_armed:    u32            // +0x124 1 if one-shot KEY_ANIM_TIMER is armed (0 = 0% idle CPU)
    anim_timer_id:       u64            // +0x128 active KEY_ANIM_TIMER timer id (0 = unarmed)
    anim_timer_is_long:  u32            // +0x130 1 if armed delay > ANIM_FRAME_NS (e.g. tooltip hover wait)
    _pad1:               u32            // +0x134
    anim_timer_deadline: u64            // +0x138 monotonic deadline of active KEY_ANIM_TIMER
end
assert RuntimeState.SIZE == 0x248

// ============================================================================
// Machine-Checked Dual-Arch Contracts (100% Local Routine Coverage)
// ============================================================================

contract load_bundle_file_ro
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 7168
    stack_net 0
end

contract load_bundle_dir
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 7680
    stack_net 0
end

contract resolve_parent_object
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 7168
    stack_net 0
end

contract os_list_dir
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 7168
    stack_net 0
end

contract os_fs_mkdir
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 7680
    stack_net 0
end

contract os_fs_delete
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 7680
    stack_net 0
end

contract os_fs_rename
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 7680
    stack_net 0
end

contract os_fs_copy
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 8192
    stack_net 0
end

contract os_load_media
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 7168
    stack_net 0
end

contract os_set_wallpaper
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 7168
    stack_net 0
end

contract os_set_font
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 1024
    stack_net 0
end

contract sync_cursor_if_changed
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

contract flush_pending_ipc
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 2048
    stack_net 0
end

contract reload_chooser_dir
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 7680
    stack_net 0
end

contract host_dispatch
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 9216
    stack_net 0
end

contract register_kahlua_bindings
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

contract eval_kahlua_checked
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

contract dispatch_kahlua_callback
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 512
    stack_net 0
end

contract arm_toast_timer_if_needed
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract arm_app_timer_if_needed
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract arm_anim_timer_if_needed
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 512
    stack_net 0
end

contract flush_ui_updates
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 2048
    stack_net 0
end

contract handle_porygon_event
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 9216
    stack_net 0
end

contract drain_settings_channel
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 4096
    stack_net 0
end

// ============================================================================
// Read-Only Data (1:1 elementary system.css embedded ONCE — zero duplication!)
// ============================================================================

region rodata, alloc, align=16
    sys_css_start:
        incbin "assets/emerald/styles/system.css"
    sys_css_end:

    // Kahlua host native names
    str_ui_set_text:       byte "ui_set_text"
    str_ui_set_value:      byte "ui_set_value"
    str_ui_set_checked:    byte "ui_set_checked"
    str_ui_add_class:      byte "ui_add_class"
    str_ui_remove_class:   byte "ui_remove_class"
    str_ui_set_active:     byte "ui_set_active"
    str_ui_show_toast:     byte "ui_show_toast"
    str_ui_set_appearance: byte "ui_set_appearance"
    str_ui_sys_info:        byte "ui_sys_info"
    str_ui_list_dir:        byte "ui_list_dir"
    str_ui_close:           byte "ui_close"
    str_ui_clear:           byte "ui_clear"
    str_ui_add:             byte "ui_add"
    str_ui_set_icon:        byte "ui_set_icon"
    str_ui_set_disabled:    byte "ui_set_disabled"
    str_ui_set_tooltip:     byte "ui_set_tooltip"
    str_ui_show_menu:       byte "ui_show_menu"
    str_ui_show_dialog:     byte "ui_show_dialog"
    str_ui_clipboard_copy:  byte "ui_clipboard_copy"
    str_ui_clipboard_paste: byte "ui_clipboard_paste"
    str_ui_launch_app:      byte "ui_launch_app"
    str_ui_notify:          byte "ui_notify"
    str_ui_set_prefs:       byte "ui_set_prefs"
    str_fs_mkdir:           byte "fs_mkdir"
    str_fs_rename:          byte "fs_rename"
    str_fs_delete:          byte "fs_delete"
    str_fs_copy:            byte "fs_copy"
    str_fs_volume_info:       byte "fs_volume_info"
    str_ui_show_file_chooser: byte "ui_show_file_chooser"
    str_ui_focus:             byte "ui_focus"
    str_ui_scroll_to:         byte "ui_scroll_to"
    str_ui_load_media:        byte "ui_load_media"
    str_ui_text_insert:       byte "ui_text_insert"
    str_ui_text_wrap:         byte "ui_text_wrap"
    str_ui_text_backspace:    byte "ui_text_backspace"
    str_ui_set_window_size:   byte "ui_set_window_size"
    str_ui_set_wallpaper:     byte "ui_set_wallpaper"
    str_ui_set_font:          byte "ui_set_font"
    str_ui_font_info:         byte "ui_font_info"
    str_ui_set_graph:         byte "ui_set_graph"
    str_ui_set_interval:      byte "ui_set_interval"
    str_ui_sys_telemetry:     byte "ui_sys_telemetry"
    str_ui_proc_list:         byte "ui_proc_list"
    str_ui_show_popover:      byte "ui_show_popover"
    str_ui_hide_popover:      byte "ui_hide_popover"
    str_ui_set_class:         byte "ui_set_class"
    str_wp_day:               byte "default:day"
    str_wp_night:             byte "default:night"
    str_wp_solid:             byte "default:solid"
    str_app_toml:             byte "app.toml"
    str_icon_vex:             byte "icon.vex"

    align 8
    emit deflate.rodata
    emit codec.rodata
    emit png.rodata
    emit math.rodata
    emit color.rodata
    emit vec.rodata
    emit mtypes.rodata
    emit muiml.rodata
    emit mcss.rodata
    emit mlay.rodata
    emit mren.rodata
    emit milotic.rodata
    emit rcore.rodata
    emit klua.rodata
end

// ============================================================================
// Compact Per-Process BSS (< 24 KiB)
// ============================================================================

region bss, write, nobits, align=16
    rstate:       reserve u8[RuntimeState.SIZE]
    runner:       reserve u8[rcore.RunnerState.SIZE]
    bfiles:       reserve u8[rcore.BundleFiles.SIZE]
    font_svc:     reserve u8[font.Service.SIZE]
    open_req:     reserve u8[proto.OpenRequest.SIZE]
    ev_rx_buf:    reserve u8[ipc.CHAN_MAX_MSG_BYTES]
    rx_handle:    reserve u64[1]
    port_evs:     reserve u8[8 * ipc.PortEvent.SIZE]
    kahlua_vm:    reserve u8[klua.KAHLUA_VM_SIZE]
    kahlua_out:   reserve u8[KAHLUA_OUT_CAP]
    cb_buf:       reserve u8[CALLBACK_BUF_CAP]
    dir_path_buf:  reserve u8[1024]
    dir_path_buf2: reserve u8[1024]
    dir_list_buf:  reserve u8[3840]
    telem_sys_buf:  reserve u8[devt.SysTelemetry.SIZE]
    telem_cpu_buf:  reserve u8[TELEM_CPUS_CAP * devt.CpuTelemetry.SIZE]
    telem_proc_buf: reserve u8[devt.TELEM_MAX_PROCS * devt.ProcTelemetry.SIZE]
end

// ============================================================================
// Executable Code
// ============================================================================

region text, exec, align=16

    // load_bundle_file_ro(bundle_ch, name_ptr, name_len, out_ptr, out_len) -> ret0 = 1 ok, 0 fail
    // Opens a regular file inside a Storage Protocol v1 `.app/` directory bundle,
    // obtains an immutable RO VmObj via storage.map_file_as_memory, maps it RO into HANDLE_SELF_SPACE
    // (page-aligned up to 4 KiB), closes the temporary VmObj handle (kernel VMA keeps the mapping alive),
    // and writes (mapped_va, exact_size_bytes) to (*out_ptr, *out_len).
    align 4
    load_bundle_file_ro:
        do
            let bch @ abi.s0, out_p @ abi.s1, out_l @ abi.s2, fsize @ abi.s3, map_va @ abi.s4, ok @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            t0 = 0
            if a3 ~= 0 then
                mem64[a3] = t0
            end
            if a4 ~= 0 then
                mem64[a4] = t0
            end
            if a0 == 0 then
                r0 = 0
                ret
            end
            if a1 == 0 then
                r0 = 0
                ret
            end
            if a2 == 0 then
                r0 = 0
                ret
            end
            if a3 == 0 then
                r0 = 0
                ret
            end
            if a4 == 0 then
                r0 = 0
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(vmo_h: u64, info: u8[sproto.ObjectInfo.SIZE]), align 16
                bch := a0
                out_p := a3
                out_l := a4
                fsize = 0
                map_va = 0
                ok = 0
                t0 = 0
                mem64[stack + frame.vmo_h] = t0

                // 1. Open file relative to `.app/` directory bundle root (base_object_id = 0)
                a3 := a1
                a4 := a2
                a0 := bch
                addr @a1, rstate
                a1 += RuntimeState.fs_port_h
                a2 = 0
                addr_stack @a5, frame.info
                invoke storage.open_path
                if r0 ~= err.OK then
                    goto .done
                end

                addr_stack @t0, frame.info
                t1 = mem16[t0 + sproto.ObjectInfo.kind]
                if t1 ~= sproto.OBJECT_KIND_FILE then
                    goto .done
                end
                fsize = mem64[t0 + sproto.ObjectInfo.size_bytes]
                if fsize == 0 then
                    goto .done
                end
                movi @t1, rt.MAX_ASSET_BYTES
                if fsize >u t1 then
                    goto .done
                end

                // 2. Snapshot file as immutable RO VmObj via storage.map_file_as_memory
                a2 = mem64[t0 + sproto.ObjectInfo.object_id]
                a0 := bch
                addr @a1, rstate
                a1 += RuntimeState.fs_port_h
                addr_stack @a3, frame.vmo_h
                invoke storage.map_file_as_memory
                if r0 ~= err.OK then
                    goto .cleanup
                end

                t0 = mem64[stack + frame.vmo_h]
                if t0 == 0 then
                    goto .done
                end

                // 3. Map RO into HANDLE_SELF_SPACE (page-aligned up to 4 KiB)
                a4 := fsize
                a4 += 4095
                movi @t1, typ.PAGE_MASK
                a4 &= t1
                movi @a0, proto.HANDLE_SELF_SPACE
                a1 = 0
                a2 := t0
                a3 = 0
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 == err.OK then
                    map_va := r0
                    ok = 1
                end

            .cleanup:
                // Close VmObj handle (kernel VMA keeps the mapping alive if u_sys_vm_map succeeded)
                a1 = mem64[stack + frame.vmo_h]
                if a1 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end

                if ok ~= 0 then
                    mem64[out_p] = map_va
                    mem64[out_l] = fsize
                end
            .done:
                r0 := ok
            end
            ret
        end

    // load_bundle_dir(bundle_ch) -> ret0 = 1 ok, 0 fail
    // Loads a real macOS-style `.app/` directory bundle anchored at Storage Protocol v1 `bundle_ch`:
    //   app.toml (optional) -> parsed via shared rcore.parse_bundle_manifest
    //   view (required, default "view.uiml"), style (optional, "style.css"),
    //   entry (optional, "main.lua"), icon (optional, "icon.vex").
    align 4
    load_bundle_dir:
        do
            let bch @ abi.s0, ok @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, locals(names: u8[rcore.BundleManifestNames.SIZE]), align 16
                bch := a0
                ok = 0

                addr @a0, bfiles
                a1 = rcore.BundleFiles.SIZE
                invoke mem.zero

                // 1. Optional app.toml manifest
                a0 := bch
                addr @a1, str_app_toml
                a2 = 8
                addr @a3, bfiles
                a3 += rcore.BundleFiles.toml_ptr
                addr @a4, bfiles
                a4 += rcore.BundleFiles.toml_len
                invoke load_bundle_file_ro

                // 2. Parse app.toml via shared rcore.parse_bundle_manifest (zero duplication with GRD1!)
                addr @t0, bfiles
                a0 = mem64[t0 + rcore.BundleFiles.toml_ptr]
                a1 = mem64[t0 + rcore.BundleFiles.toml_len]
                a2 := t0
                addr_stack @a3, frame.names
                invoke rcore.parse_bundle_manifest

                // 3. Required view UIML file
                a0 := bch
                addr_stack @a1, frame.names
                a2:32 = mem32[a1 + rcore.BundleManifestNames.view_len]
                a1 += rcore.BundleManifestNames.view
                addr @a3, bfiles
                a3 += rcore.BundleFiles.view_ptr
                addr @a4, bfiles
                a4 += rcore.BundleFiles.view_len
                invoke load_bundle_file_ro
                if r0 == 0 then
                    goto .done
                end

                // 4. Optional CSS stylesheet
                a0 := bch
                addr_stack @a1, frame.names
                a2:32 = mem32[a1 + rcore.BundleManifestNames.style_len]
                a1 += rcore.BundleManifestNames.style
                addr @a3, bfiles
                a3 += rcore.BundleFiles.style_ptr
                addr @a4, bfiles
                a4 += rcore.BundleFiles.style_len
                invoke load_bundle_file_ro

                // 5. Optional Kahlua script (entry)
                a0 := bch
                addr_stack @a1, frame.names
                a2:32 = mem32[a1 + rcore.BundleManifestNames.script_len]
                a1 += rcore.BundleManifestNames.script
                addr @a3, bfiles
                a3 += rcore.BundleFiles.script_ptr
                addr @a4, bfiles
                a4 += rcore.BundleFiles.script_len
                invoke load_bundle_file_ro

                // 6. Optional VEX app icon
                a0 := bch
                addr_stack @a1, frame.names
                a2:32 = mem32[a1 + rcore.BundleManifestNames.icon_len]
                a1 += rcore.BundleManifestNames.icon
                addr @a3, bfiles
                a3 += rcore.BundleFiles.icon_ptr
                addr @a4, bfiles
                a4 += rcore.BundleFiles.icon_len
                invoke load_bundle_file_ro

                ok = 1
            .done:
                r0 := ok
            end
            ret
        end

    // resolve_parent_object(path_ptr, path_len, out_leaf_ptr, out_leaf_len)
    //   -> (ret0 = parent_object_id, ret1 = status)
    // Strips slashes, splits parent directory and leaf name, and resolves parent object_id via storage.open_path.
    align 4
    resolve_parent_object:
        do
            let out_lp @ abi.s0, out_ll @ abi.s1, clean_p @ abi.s2, clean_n @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(info: u8[sproto.ObjectInfo.SIZE]), align 16
                out_lp := a2
                out_ll := a3

                addr @t0, rstate
                t1 = mem64[t0 + RuntimeState.storage_h]
                if t1 == 0 then
                    r0 = 0
                    r1 = err.ERR_BAD_HANDLE
                    goto .done
                end

                invoke storage.strip_slashes
                clean_p := r0
                clean_n := r1
                if clean_n == 0 then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end

                a0 := clean_p
                a1 := clean_n
                invoke storage.split_parent_leaf
                if r0 == 0 then
                    if r1 == 0 then
                        mem64[out_lp] = clean_p
                        mem64[out_ll] = clean_n
                        r0 = 0
                        r1 = err.OK
                        goto .done
                    end
                end

                if r1 >=u clean_n then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end
                t0 := clean_p
                t0 += r1
                mem64[out_lp] = t0
                t0 := clean_n
                t0 -= r1
                mem64[out_ll] = t0

                a4 := r0
                addr @t0, rstate
                a0 = mem64[t0 + RuntimeState.storage_h]
                a1 := t0
                a1 += RuntimeState.fs_port_h
                a2 = 0
                a3 := clean_p
                addr_stack @a5, frame.info
                invoke storage.open_path
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end

                addr_stack @t0, frame.info
                t1 = mem16[t0 + sproto.ObjectInfo.kind]
                if t1 ~= sproto.OBJECT_KIND_DIRECTORY then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end
                r0 = mem64[t0 + sproto.ObjectInfo.object_id]
                r1 = err.OK
            .done:
            end
            ret
        end

    // os_list_dir(path_ptr, path_len, vm_ptr, arr_or_filter) -> ret0 = entry count
    // Storage Protocol v1 directory walker (zero name-length cap, zero entry-count cap!).
    //   vm_ptr ~= 0: streams entries into Kahlua array `arr_or_filter` via rcore.dir_list_append
    //                with exact size_bytes & modified_nanoseconds from storage.get_object_info.
    //   vm_ptr == 0: streams entries into OverlayFileChooser via rcore.chooser_list_append
    //                (arr_or_filter: 1 = directories only, 2 = non-directories only).
    align 4
    os_list_dir:
        do
            let vm_p @ abi.s0, arr_f @ abi.s1, dir_id @ abi.s2, cnt @ abi.s3, page_len @ abi.s4, off @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(pptr: u64, plen: u64, ent_p: u64, rec_sz: u64, nlen: u64, is_dir: u64, cursor: u8[sproto.DirectoryCursor.SIZE], info: u8[sproto.ObjectInfo.SIZE], item: u8[rcore.StorageListItem.SIZE]), align 16
                mem64[stack + frame.pptr] = a0
                mem64[stack + frame.plen] = a1
                vm_p := a2
                arr_f := a3
                cnt = 0

                // Require granted Storage Protocol v1 ChannelEnd (Slot 8)
                addr @t0, rstate
                t1 = mem64[t0 + RuntimeState.storage_h]
                if t1 == 0 then
                    goto .done
                end

                a0 := t1
                a1 := t0
                a1 += RuntimeState.fs_port_h
                a2 = 0
                a3 = mem64[stack + frame.pptr]
                a4 = mem64[stack + frame.plen]
                addr_stack @a5, frame.info
                invoke storage.open_path
                if r0 ~= err.OK then
                    goto .done
                end

                addr_stack @t0, frame.info
                t1 = mem16[t0 + sproto.ObjectInfo.kind]
                if t1 ~= sproto.OBJECT_KIND_DIRECTORY then
                    goto .done
                end
                dir_id = mem64[t0 + sproto.ObjectInfo.object_id]

                // Initialize DirectoryCursor to (0, 0)
                addr_stack @t0, frame.cursor
                t1 = 0
                mem64[t0 + sproto.DirectoryCursor.primary] = t1
                mem64[t0 + sproto.DirectoryCursor.secondary] = t1

            .page_loop:
                addr @t0, rstate
                a0 = mem64[t0 + RuntimeState.storage_h]
                a1 := t0
                a1 += RuntimeState.fs_port_h
                a2 := dir_id
                addr_stack @a3, frame.cursor
                addr @a4, dir_list_buf
                movi @a5, 3824
                invoke storage.list_directory
                if r1 ~= err.OK then
                    goto .done
                end
                page_len := r0
                if page_len == 0 then
                    goto .done
                end

                off = 0
            .entry_loop:
                t0 := off
                t0 += sproto.DirectoryListEntry.SIZE
                if t0 >u page_len then
                    goto .next_page
                end

                addr @t0, dir_list_buf
                t0 += off
                mem64[stack + frame.ent_p] = t0

                t1:32 = mem32[t0 + sproto.DirectoryListEntry.inline_name_bytes]
                mem64[stack + frame.nlen] = t1
                // Record size = 32 + align_up_8(inline_name_bytes)
                t1 += 7
                movi @a0, ~7
                t1 &= a0
                t1 += sproto.DirectoryListEntry.SIZE
                mem64[stack + frame.rec_sz] = t1

                a0 := off
                a0 += t1
                if a0 >u page_len then
                    goto .next_page
                end

                t0 = mem64[stack + frame.ent_p]
                t1 = mem16[t0 + sproto.DirectoryListEntry.kind]
                if t1 == sproto.OBJECT_KIND_DIRECTORY then
                    a0 = 1
                else
                    a0 = 0
                end
                mem64[stack + frame.is_dir] = a0

                if vm_p ~= 0 then
                    // Query exact size_bytes & modified_nanoseconds via storage.get_object_info
                    a2 = mem64[t0 + sproto.DirectoryListEntry.object_id]
                    addr @t1, rstate
                    a0 = mem64[t1 + RuntimeState.storage_h]
                    a1 := t1
                    a1 += RuntimeState.fs_port_h
                    addr_stack @a3, frame.info
                    invoke storage.get_object_info

                    addr_stack @t0, frame.item
                    t1 = mem64[stack + frame.ent_p]
                    t1 += sproto.DirectoryListEntry.SIZE
                    mem64[t0 + rcore.StorageListItem.name_ptr] = t1
                    t1 = mem64[stack + frame.nlen]
                    mem64[t0 + rcore.StorageListItem.name_len] = t1
                    if r0 == err.OK then
                        addr_stack @a0, frame.info
                        t1 = mem64[stack + frame.is_dir]
                        if t1 ~= 0 then
                            t1 = mem64[a0 + sproto.ObjectInfo.subtree_logical_bytes]
                        else
                            t1 = mem64[a0 + sproto.ObjectInfo.size_bytes]
                        end
                        mem64[t0 + rcore.StorageListItem.size_bytes] = t1
                        t1 = mem64[a0 + sproto.ObjectInfo.modified_nanoseconds]
                        mem64[t0 + rcore.StorageListItem.modified_nanoseconds] = t1
                    else
                        t1 = 0
                        mem64[t0 + rcore.StorageListItem.size_bytes] = t1
                        mem64[t0 + rcore.StorageListItem.modified_nanoseconds] = t1
                    end
                    t1 = mem64[stack + frame.is_dir]
                    mem32[t0 + rcore.StorageListItem.is_dir] = t1:32
                    t1 = 0
                    mem32[t0 + rcore.StorageListItem._pad0] = t1:32

                    cnt += 1
                    a0 := vm_p
                    a1 := arr_f
                    a2 := t0
                    a3 := cnt
                    invoke rcore.dir_list_append
                else
                    // OverlayFileChooser mode: arr_f == 1 -> dirs only, arr_f == 2 -> files only
                    t1 = mem64[stack + frame.is_dir]
                    a0 = 0
                    if arr_f == 1 then
                        if t1 ~= 0 then
                            a0 = 1
                        end
                    elseif arr_f == 2 then
                        if t1 == 0 then
                            a0 = 1
                        end
                    end
                    if a0 ~= 0 then
                        addr @a0, runner
                        a1 = mem64[stack + frame.ent_p]
                        a1 += sproto.DirectoryListEntry.SIZE
                        a2 = mem64[stack + frame.nlen]
                        a3 := t1
                        invoke rcore.chooser_list_append
                        cnt += 1
                    end
                end

                t0 = mem64[stack + frame.rec_sz]
                off += t0
                goto .entry_loop

            .next_page:
                addr_stack @t0, frame.cursor
                t1 = mem64[t0 + sproto.DirectoryCursor.primary]
                a0 = mem64[t0 + sproto.DirectoryCursor.secondary]
                t1 |= a0
                if t1 ~= 0 then
                    goto .page_loop
                end

            .done:
                r0 := cnt
            end
            ret
        end

    // ---- Scoped Storage Protocol v1 Operations (via shared user/lib/storage.asm) ----

    // os_fs_mkdir(path_ptr, path_len) -> ret0 = 1 ok, 0 fail
    align 4
    os_fs_mkdir:
        do
            let ok @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, locals(leaf_p: u64, leaf_l: u64), align 16
                ok = 0
                addr_stack @a2, frame.leaf_p
                addr_stack @a3, frame.leaf_l
                invoke resolve_parent_object
                if r1 ~= err.OK then
                    goto .done
                end

                a2 := r0
                addr @t0, rstate
                a0 = mem64[t0 + RuntimeState.storage_h]
                a1 := t0
                a1 += RuntimeState.fs_port_h
                a3 = sproto.OBJECT_KIND_DIRECTORY
                a4 = mem64[stack + frame.leaf_p]
                a5 = mem64[stack + frame.leaf_l]
                invoke storage.create_object
                if r1 == err.OK then
                    ok = 1
                end
            .done:
                r0 := ok
            end
            ret
        end

    // os_fs_delete(path_ptr, path_len) -> ret0 = 1 ok, 0 fail
    align 4
    os_fs_delete:
        do
            let ok @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, locals(leaf_p: u64, leaf_l: u64), align 16
                ok = 0
                addr_stack @a2, frame.leaf_p
                addr_stack @a3, frame.leaf_l
                invoke resolve_parent_object
                if r1 ~= err.OK then
                    goto .done
                end

                a2 := r0
                addr @t0, rstate
                a0 = mem64[t0 + RuntimeState.storage_h]
                a1 := t0
                a1 += RuntimeState.fs_port_h
                a3 = mem64[stack + frame.leaf_p]
                a4 = mem64[stack + frame.leaf_l]
                invoke storage.delete_child
                if r0 == err.OK then
                    ok = 1
                end
            .done:
                r0 := ok
            end
            ret
        end

    // os_fs_rename(old_ptr, old_len, new_ptr, new_len) -> ret0 = 1 ok, 0 fail
    // Supports both same-directory renames and cross-directory moves via storage.rename_child!
    align 4
    os_fs_rename:
        do
            let np @ abi.s0, nl @ abi.s1, src_pid @ abi.s2, ok @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(src_lp: u64, src_ll: u64, dst_lp: u64, dst_ll: u64, args: u8[storage.StorageRenameArgs.SIZE]), align 16
                ok = 0
                np := a2
                nl := a3

                addr_stack @a2, frame.src_lp
                addr_stack @a3, frame.src_ll
                invoke resolve_parent_object
                if r1 ~= err.OK then
                    goto .done
                end
                src_pid := r0

                a0 := np
                a1 := nl
                addr_stack @a2, frame.dst_lp
                addr_stack @a3, frame.dst_ll
                invoke resolve_parent_object
                if r1 ~= err.OK then
                    goto .done
                end

                addr_stack @t0, frame.args
                mem64[t0 + storage.StorageRenameArgs.src_parent_id] = src_pid
                t1 = mem64[stack + frame.src_lp]
                mem64[t0 + storage.StorageRenameArgs.src_name_ptr] = t1
                t1 = mem64[stack + frame.src_ll]
                mem64[t0 + storage.StorageRenameArgs.src_name_bytes] = t1
                mem64[t0 + storage.StorageRenameArgs.dst_parent_id] = r0
                t1 = mem64[stack + frame.dst_lp]
                mem64[t0 + storage.StorageRenameArgs.dst_name_ptr] = t1
                t1 = mem64[stack + frame.dst_ll]
                mem64[t0 + storage.StorageRenameArgs.dst_name_bytes] = t1

                addr @t1, rstate
                a0 = mem64[t1 + RuntimeState.storage_h]
                a1 := t1
                a1 += RuntimeState.fs_port_h
                a2 := t0
                invoke storage.rename_child
                if r0 == err.OK then
                    ok = 1
                end
            .done:
                r0 := ok
            end
            ret
        end

    // os_fs_copy(src_ptr, src_len, dst_ptr, dst_len) -> ret0 = 1 ok, 0 fail
    // Maps source file via storage.map_file_as_memory and writes destination via storage.write_path_atomic.
    align 4
    os_fs_copy:
        do
            let src_p @ abi.s0, src_l @ abi.s1, dst_p @ abi.s2, dst_l @ abi.s3, fsize @ abi.s4, ok @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(vmo_h: u64, map_va: u64, map_len: u64, info: u8[sproto.ObjectInfo.SIZE]), align 16
                ok = 0
                fsize = 0
                t0 = 0
                mem64[stack + frame.vmo_h] = t0
                mem64[stack + frame.map_va] = t0
                mem64[stack + frame.map_len] = t0
                dst_p := a2
                dst_l := a3

                addr @t0, rstate
                t1 = mem64[t0 + RuntimeState.storage_h]
                if t1 == 0 then
                    goto .done
                end

                invoke storage.strip_slashes
                src_p := r0
                src_l := r1
                a0 := dst_p
                a1 := dst_l
                invoke storage.strip_slashes
                dst_p := r0
                dst_l := r1
                if src_l == 0 then
                    goto .done
                end
                if dst_l == 0 then
                    goto .done
                end

                // 1. Resolve source file via storage.open_path
                addr @t0, rstate
                a0 = mem64[t0 + RuntimeState.storage_h]
                a1 := t0
                a1 += RuntimeState.fs_port_h
                a2 = 0
                a3 := src_p
                a4 := src_l
                addr_stack @a5, frame.info
                invoke storage.open_path
                if r0 ~= err.OK then
                    goto .done
                end
                addr_stack @t0, frame.info
                t1 = mem16[t0 + sproto.ObjectInfo.kind]
                if t1 ~= sproto.OBJECT_KIND_FILE then
                    goto .done
                end
                fsize = mem64[t0 + sproto.ObjectInfo.size_bytes]

                // 2. Map RO VMO of source file when non-empty
                if fsize >u 0 then
                    a2 = mem64[t0 + sproto.ObjectInfo.object_id]
                    addr @t1, rstate
                    a0 = mem64[t1 + RuntimeState.storage_h]
                    a1 := t1
                    a1 += RuntimeState.fs_port_h
                    addr_stack @a3, frame.vmo_h
                    invoke storage.map_file_as_memory
                    if r0 ~= err.OK then
                        goto .cleanup
                    end

                    t0 := fsize
                    t0 += 4095
                    movi @t1, typ.PAGE_MASK
                    t0 &= t1
                    mem64[stack + frame.map_len] = t0

                    movi @a0, proto.HANDLE_SELF_SPACE
                    a1 = 0
                    a2 = mem64[stack + frame.vmo_h]
                    a3 = 0
                    a4 := t0
                    a5 = mm.VM_PROT_READ
                    invoke usys.u_sys_vm_map
                    if r1 ~= err.OK then
                        goto .cleanup
                    end
                    mem64[stack + frame.map_va] = r0
                end

                // 3. Write destination file atomically via storage.write_path_atomic
                addr @t0, rstate
                a0 = mem64[t0 + RuntimeState.storage_h]
                a1 := t0
                a1 += RuntimeState.fs_port_h
                a2 := dst_p
                a3 := dst_l
                a4 = mem64[stack + frame.map_va]
                a5 := fsize
                invoke storage.write_path_atomic
                if r0 == err.OK then
                    ok = 1
                end

            .cleanup:
                a0 = mem64[stack + frame.vmo_h]
                a1 = mem64[stack + frame.map_va]
                a2 = mem64[stack + frame.map_len]
                invoke rt.free_vmo
            .done:
                r0 := ok
            end
            ret
        end

    // os_load_media(node_id: i32, path_ptr, path_len) -> ret0 = 1 ok, 0 fail
    // Reads a .png, .qoi, .jpg, .vex, .app (GRD1), or .app/ directory bundle's icon.vex via Storage Protocol v1 and decodes into media VMO.
    align 4
    os_load_media:
        do
            let nid @ abi.s0, p_ptr @ abi.s1, p_len @ abi.s2, fsize @ abi.s3, ok @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(vmo_h: u64, map_va: u64, map_len: u64, info: u8[sproto.ObjectInfo.SIZE], mspec: u8[rcore.MediaDecodeSpec.SIZE]), align 16
                nid := a0
                p_ptr := a1
                p_len := a2
                fsize = 0
                ok = 0
                t0 = 0
                mem64[stack + frame.vmo_h] = t0
                mem64[stack + frame.map_va] = t0
                mem64[stack + frame.map_len] = t0

                if nid <s 0 then
                    goto .done
                end
                addr @t0, rstate
                t1 = mem64[t0 + RuntimeState.storage_h]
                if t1 == 0 then
                    goto .done
                end

                a0 := p_ptr
                a1 := p_len
                invoke storage.strip_slashes
                p_ptr := r0
                p_len := r1
                if p_len == 0 then
                    goto .done
                end

                // 1. Resolve file (or `.app/` directory bundle's child `icon.vex`) via storage.open_path
                addr @t0, rstate
                a0 = mem64[t0 + RuntimeState.storage_h]
                a1 := t0
                a1 += RuntimeState.fs_port_h
                a2 = 0
                a3 := p_ptr
                a4 := p_len
                addr_stack @a5, frame.info
                invoke storage.open_path
                if r0 ~= err.OK then
                    goto .done
                end

                addr_stack @t0, frame.info
                t1 = mem16[t0 + sproto.ObjectInfo.kind]
                if t1 == sproto.OBJECT_KIND_DIRECTORY then
                    // Directory bundle (e.g. /Applications/Calculator.app) -> open child "icon.vex"
                    a2 = mem64[t0 + sproto.ObjectInfo.object_id]
                    addr @t1, rstate
                    a0 = mem64[t1 + RuntimeState.storage_h]
                    a1 := t1
                    a1 += RuntimeState.fs_port_h
                    addr @a3, str_icon_vex
                    a4 = 8
                    addr_stack @a5, frame.info
                    invoke storage.open_path
                    if r0 ~= err.OK then
                        goto .done
                    end
                    addr_stack @t0, frame.info
                    t1 = mem16[t0 + sproto.ObjectInfo.kind]
                end
                if t1 ~= sproto.OBJECT_KIND_FILE then
                    goto .done
                end
                fsize = mem64[t0 + sproto.ObjectInfo.size_bytes]
                if fsize == 0 then
                    goto .done
                end

                // 2. Map RO VMO of source file via storage.map_file_as_memory
                a2 = mem64[t0 + sproto.ObjectInfo.object_id]
                addr @t1, rstate
                a0 = mem64[t1 + RuntimeState.storage_h]
                a1 := t1
                a1 += RuntimeState.fs_port_h
                addr_stack @a3, frame.vmo_h
                invoke storage.map_file_as_memory
                if r0 ~= err.OK then
                    goto .cleanup
                end

                t0 := fsize
                t0 += 4095
                movi @t1, typ.PAGE_MASK
                t0 &= t1
                mem64[stack + frame.map_len] = t0

                movi @a0, proto.HANDLE_SELF_SPACE
                a1 = 0
                a2 = mem64[stack + frame.vmo_h]
                a3 = 0
                a4 := t0
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .cleanup
                end
                mem64[stack + frame.map_va] = r0

                // 3. Allocate on-demand media RW VMO if not yet created
                addr @t0, rstate
                t1 = mem64[t0 + RuntimeState.media_va]
                if t1 == 0 then
                    movi @a0, rcore.MEDIA_VMO_BYTES
                    invoke rt.alloc_rw_vmo
                    if r0 == 0 then
                        goto .cleanup
                    end
                    addr @t0, rstate
                    mem64[t0 + RuntimeState.media_va] = r0
                    mem64[t0 + RuntimeState.media_vmo_h] = r1
                    t1 := r0
                end

                // 4. Decode PNG / QOI / JPEG / VEX / GRD1 icon.vex via runner_core
                addr_stack @a1, frame.mspec
                mem32[a1 + rcore.MediaDecodeSpec.node_id] = nid:32
                t0 = 0
                mem32[a1 + rcore.MediaDecodeSpec._pad0] = t0:32
                t0 = mem64[stack + frame.map_va]
                mem64[a1 + rcore.MediaDecodeSpec.src_ptr] = t0
                mem64[a1 + rcore.MediaDecodeSpec.src_len] = fsize
                mem64[a1 + rcore.MediaDecodeSpec.dst_ptr] = t1
                movi @t0, rcore.MEDIA_PIXELS_CAP
                mem64[a1 + rcore.MediaDecodeSpec.dst_cap] = t0
                t1 += t0
                mem64[a1 + rcore.MediaDecodeSpec.scratch_ptr] = t1
                movi @t0, rcore.MEDIA_SCRATCH_CAP
                mem64[a1 + rcore.MediaDecodeSpec.scratch_cap] = t0

                addr @a0, runner
                invoke rcore.decode_loaded_media
                ok := r0

            .cleanup:
                a0 = mem64[stack + frame.vmo_h]
                a1 = mem64[stack + frame.map_va]
                a2 = mem64[stack + frame.map_len]
                invoke rt.free_vmo
            .done:
                r0 := ok
            end
            ret
        end

    // os_set_wallpaper(path_ptr, path_len) -> ret0 = 1 ok, 0 fail
    // Requires granted system_settings channel (rstate.settings_h). Supports "default:day",
    // "default:night", "default:solid", or any storage image path (transferred as RO VmObj with RIGHT_TRANSFER).
    align 4
    os_set_wallpaper:
        do
            let p_ptr @ abi.s0, p_len @ abi.s1, fsize @ abi.s2, ok @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(vmo_h: u64, info: u8[sproto.ObjectInfo.SIZE], hdr: u8[proto.Header.SIZE], desc: u8[ipc.ChanMsgDesc.SIZE], grant: u8[st.HandleGrant.SIZE]), align 16
                p_ptr := a0
                p_len := a1
                fsize = 0
                ok = 0
                t0 = 0
                mem64[stack + frame.vmo_h] = t0

                addr @t0, rstate
                t1 = mem64[t0 + RuntimeState.settings_h]
                if t1 == 0 then
                    goto .done
                end
                if p_len == 0 then
                    goto .done
                end

                // Check built-in selectors: "default:day" (0), "default:night" (1), "default:solid" (2)
                a0 := p_ptr
                a1 := p_len
                addr @a2, str_wp_day
                a3 = 11
                invoke str.span_eq
                if r0 ~= 0 then
                    addr @t0, rstate
                    a0 = mem64[t0 + RuntimeState.settings_h]
                    a1 = proto.SHELL_SET_WALLPAPER
                    a2 = 0
                    a3 = 0
                    invoke window.send_header
                    if r0 == err.OK then
                        ok = 1
                    end
                    goto .done
                end

                a0 := p_ptr
                a1 := p_len
                addr @a2, str_wp_night
                a3 = 13
                invoke str.span_eq
                if r0 ~= 0 then
                    addr @t0, rstate
                    a0 = mem64[t0 + RuntimeState.settings_h]
                    a1 = proto.SHELL_SET_WALLPAPER
                    a2 = 0
                    a3 = 1
                    invoke window.send_header
                    if r0 == err.OK then
                        ok = 1
                    end
                    goto .done
                end

                a0 := p_ptr
                a1 := p_len
                addr @a2, str_wp_solid
                a3 = 13
                invoke str.span_eq
                if r0 ~= 0 then
                    addr @t0, rstate
                    a0 = mem64[t0 + RuntimeState.settings_h]
                    a1 = proto.SHELL_SET_WALLPAPER
                    a2 = 0
                    a3 = 2
                    invoke window.send_header
                    if r0 == err.OK then
                        ok = 1
                    end
                    goto .done
                end

                // Custom image path: requires granted Storage Protocol v1 ChannelEnd (Slot 8)
                addr @t0, rstate
                t1 = mem64[t0 + RuntimeState.storage_h]
                if t1 == 0 then
                    goto .done
                end

                a0 := p_ptr
                a1 := p_len
                invoke storage.strip_slashes
                p_ptr := r0
                p_len := r1
                if p_len == 0 then
                    goto .done
                end

                // 1. Resolve file via storage.open_path
                addr @t0, rstate
                a0 = mem64[t0 + RuntimeState.storage_h]
                a1 := t0
                a1 += RuntimeState.fs_port_h
                a2 = 0
                a3 := p_ptr
                a4 := p_len
                addr_stack @a5, frame.info
                invoke storage.open_path
                if r0 ~= err.OK then
                    goto .done
                end
                addr_stack @t0, frame.info
                t1 = mem16[t0 + sproto.ObjectInfo.kind]
                if t1 ~= sproto.OBJECT_KIND_FILE then
                    goto .done
                end
                fsize = mem64[t0 + sproto.ObjectInfo.size_bytes]
                if fsize <u 33 then
                    goto .done
                end

                // 2. Snapshot RO VMO via storage.map_file_as_memory
                a2 = mem64[t0 + sproto.ObjectInfo.object_id]
                addr @t1, rstate
                a0 = mem64[t1 + RuntimeState.storage_h]
                a1 := t1
                a1 += RuntimeState.fs_port_h
                addr_stack @a3, frame.vmo_h
                invoke storage.map_file_as_memory
                if r0 ~= err.OK then
                    goto .cleanup
                end

                // 3. Build SHELL_SET_WALLPAPER header + GRANT_MOVE descriptor (preserving RIGHT_TRANSFER for Emerald -> Porygon hop)
                addr_stack @t0, frame.hdr
                a0 = proto.SHELL_SET_WALLPAPER
                mem16[t0 + proto.Header.kind] = a0
                a0 = 0
                mem16[t0 + proto.Header.flags] = a0
                a0 = proto.Header.SIZE
                mem32[t0 + proto.Header.size] = a0:32
                a0 = 0
                mem32[t0 + proto.Header.serial] = a0:32
                mem32[t0 + proto.Header.aux] = fsize:32

                addr_stack @a0, frame.grant
                t1 = mem64[stack + frame.vmo_h]
                mem64[a0 + st.HandleGrant.src_handle] = t1
                t1 = 0
                mem32[a0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT | typ.RIGHT_TRANSFER
                mem32[a0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[a0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[a0 + st.HandleGrant.pad] = t1:32

                addr_stack @t1, frame.desc
                mem64[t1 + ipc.ChanMsgDesc.bytes_ptr] = t0
                a1 = proto.Header.SIZE
                mem32[t1 + ipc.ChanMsgDesc.bytes_len] = a1:32
                mem64[t1 + ipc.ChanMsgDesc.handles_ptr] = a0
                a1 = 1
                mem32[t1 + ipc.ChanMsgDesc.handles_len] = a1:32
                a1 = 0
                mem32[t1 + ipc.ChanMsgDesc.flags] = a1:32
                mem32[t1 + ipc.ChanMsgDesc.pad] = a1:32

                a0 = sc.SYS_CHAN_SEND
                addr @t0, rstate
                a1 = mem64[t0 + RuntimeState.settings_h]
                addr_stack @a2, frame.desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    t0 = 0
                    mem64[stack + frame.vmo_h] = t0     // moved atomically to Emerald -> Porygon
                    ok = 1
                end

            .cleanup:
                a1 = mem64[stack + frame.vmo_h]
                if a1 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
            .done:
                r0 := ok
            end
            ret
        end

    // os_set_font(path_ptr, path_len, role_hint) -> ret0 = 1 ok, 0 fail
    // Requires granted system_settings / shell-control channel (rstate.settings_h).
    // Validates via rcore.validate_font_path (rejects >= 128 B, NUL/control/DEL/'\"'/'\\', "..", slash-only).
    // Empty string "" or "default" sends path_len = 0 to restore the bundled default system font.
    align 4
    os_set_font:
        do
            let p_ptr @ abi.s0, p_len @ abi.s1, r_hint @ abi.s2, ok @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(req: u8[proto.FontRequest.SIZE]), align 16
                p_ptr := a0
                p_len := a1
                r_hint:32 := a2:32
                ok = 0

                addr @t0, rstate
                t1 = mem64[t0 + RuntimeState.settings_h]
                if t1 == 0 then
                    goto .done
                end

                a0 := p_ptr
                a1 := p_len
                invoke rcore.validate_font_path
                if r0 <s 0 then
                    goto .done
                end
                p_len := r0

                addr_stack @a0, frame.req
                a1 = proto.FontRequest.SIZE
                invoke mem.zero

                addr_stack @t0, frame.req
                t1 = proto.SHELL_SET_FONT
                mem16[t0 + proto.Header.kind] = t1
                t1 = proto.FontRequest.SIZE
                mem32[t0 + proto.Header.size] = t1:32
                mem32[t0 + proto.FontRequest.path_len] = p_len:32
                mem32[t0 + proto.FontRequest.role_hint] = r_hint:32

                if p_len ~= 0 then
                    a0 := t0
                    a0 += proto.FontRequest.path
                    a1 := p_ptr
                    a2 := p_len
                    invoke mem.copy
                end

                addr @t0, rstate
                a0 = mem64[t0 + RuntimeState.settings_h]
                addr_stack @a1, frame.req
                a2 = proto.FontRequest.SIZE
                a3 = 0
                invoke window.send_raw
                if r0 == err.OK then
                    ok = 1
                end

            .done:
                r0 := ok
            end
            ret
        end

    // sync_cursor_if_changed() — delegates to shared rt.sync_cursor
    align 4
    sync_cursor_if_changed:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0
            addr @t0, runner
            a2 = mem8[t0 + rcore.RunnerState.tree + mtypes.Tree.active_cursor]
            addr @a0, rstate
            movi @a1, proto.HANDLE_WINDOW
            tail_invoke rt.sync_cursor
        end

    // flush_pending_ipc() — sends pending appearance, clipboard, app launch, notify, and prefs via window.*
    align 4
    flush_pending_ipc:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, locals(nreq: u8[proto.NotifyMessage.SIZE], preq: u8[proto.PrefsRequest.SIZE]), align 16
                // 1. Clipboard copy (MSG_CLIPBOARD_SET on HANDLE_WINDOW)
                addr @t0, runner
                t1:32 = mem32[t0 + rcore.RunnerState.clip_copy_pending]
                if t1:32 ~= 0 then
                    t1 = 0
                    mem32[t0 + rcore.RunnerState.clip_copy_pending] = t1:32
                    movi @a0, proto.HANDLE_WINDOW
                    addr @a1, runner
                    a2:32 = mem32[a1 + rcore.RunnerState.clip_out_len]
                    movi @t1, rcore.RunnerState.clip_out_buf
                    a1 += t1
                    invoke window.clipboard_set
                end

                // 2. Clipboard get (MSG_CLIPBOARD_GET on HANDLE_WINDOW)
                addr @t0, runner
                t1:32 = mem32[t0 + rcore.RunnerState.clip_get_pending]
                if t1:32 ~= 0 then
                    t1 = 0
                    mem32[t0 + rcore.RunnerState.clip_get_pending] = t1:32
                    movi @a0, proto.HANDLE_WINDOW
                    invoke window.clipboard_get
                end

                // 2b. Programmatic window resize (MSG_SET_SIZE on HANDLE_WINDOW)
                addr @t0, runner
                t1:32 = mem32[t0 + rcore.RunnerState.win_resize_pending]
                if t1:32 ~= 0 then
                    t1 = 0
                    mem32[t0 + rcore.RunnerState.win_resize_pending] = t1:32
                    a1:32 = mem32[t0 + rcore.RunnerState.win_resize_w]
                    a2:32 = mem32[t0 + rcore.RunnerState.win_resize_h]
                    movi @a0, proto.HANDLE_WINDOW
                    invoke window.set_size
                end

                // Remaining shell-control messages require granted system_settings ChannelEnd
                addr @t0, rstate
                t1 = mem64[t0 + RuntimeState.settings_h]
                if t1 == 0 then
                    addr @t0, runner
                    t1 = 0
                    mem32[t0 + rcore.RunnerState.appear_pending] = t1:32
                    mem32[t0 + rcore.RunnerState.launch_pending] = t1:32
                    mem32[t0 + rcore.RunnerState.notify_pending] = t1:32
                    mem32[t0 + rcore.RunnerState.prefs_pending] = t1:32
                    goto .done
                end

                // 3. SHELL_SET_APPEARANCE via window.send_appearance
                addr @t0, runner
                t1:32 = mem32[t0 + rcore.RunnerState.appear_pending]
                if t1:32 ~= 0 then
                    t1 = 0
                    mem32[t0 + rcore.RunnerState.appear_pending] = t1:32
                    a1:32 = mem32[t0 + rcore.RunnerState.appear_theme]
                    a2:32 = mem32[t0 + rcore.RunnerState.appear_accent]
                    a3:32 = mem32[t0 + rcore.RunnerState.appear_scale]
                    addr @t0, rstate
                    a0 = mem64[t0 + RuntimeState.settings_h]
                    invoke window.send_appearance
                end

                // 4. SHELL_LAUNCH_APP via window.send_launch_app
                addr @t0, runner
                t1:32 = mem32[t0 + rcore.RunnerState.launch_pending]
                if t1:32 ~= 0 then
                    t1 = 0
                    mem32[t0 + rcore.RunnerState.launch_pending] = t1:32
                    a2:32 = mem32[t0 + rcore.RunnerState.launch_len]
                    a1 := t0
                    movi @t1, rcore.RunnerState.launch_buf
                    a1 += t1
                    addr @t0, rstate
                    a0 = mem64[t0 + RuntimeState.settings_h]
                    invoke window.send_launch_app
                end

                // 5. SHELL_NOTIFY via window.send_notify
                addr @t0, runner
                t1:32 = mem32[t0 + rcore.RunnerState.notify_pending]
                if t1:32 ~= 0 then
                    t1 = 0
                    mem32[t0 + rcore.RunnerState.notify_pending] = t1:32
                    addr_stack @a0, frame.nreq
                    a1 = proto.NotifyMessage.SIZE
                    invoke mem.zero
                    addr_stack @t0, frame.nreq
                    t1 = 1
                    mem32[t0 + proto.NotifyMessage.urgency] = t1:32

                    addr @a1, runner
                    a2:32 = mem32[a1 + rcore.RunnerState.notify_title_len]
                    if a2 >u 47 then
                        a2 = 47
                    end
                    mem16[t0 + proto.NotifyMessage.title_len] = a2
                    a0 := t0
                    a0 += proto.NotifyMessage.title
                    movi @t1, rcore.RunnerState.notify_title
                    a1 += t1
                    invoke mem.copy

                    addr_stack @t0, frame.nreq
                    addr @a1, runner
                    a2:32 = mem32[a1 + rcore.RunnerState.notify_body_len]
                    if a2 >u 95 then
                        a2 = 95
                    end
                    mem16[t0 + proto.NotifyMessage.body_len] = a2
                    a0 := t0
                    a0 += proto.NotifyMessage.body
                    movi @t1, rcore.RunnerState.notify_body
                    a1 += t1
                    invoke mem.copy

                    addr_stack @t0, frame.nreq
                    addr @a1, runner
                    a2:32 = mem32[a1 + rcore.RunnerState.notify_icon_len]
                    if a2 >u 47 then
                        a2 = 47
                    end
                    mem16[t0 + proto.NotifyMessage.icon_len] = a2
                    a0 := t0
                    a0 += proto.NotifyMessage.icon
                    movi @t1, rcore.RunnerState.notify_icon
                    a1 += t1
                    invoke mem.copy

                    addr @t0, rstate
                    a0 = mem64[t0 + RuntimeState.settings_h]
                    addr_stack @a1, frame.nreq
                    invoke window.send_notify
                end

                // 6. SHELL_SET_PREFS via window.send_prefs
                addr @t0, runner
                t1:32 = mem32[t0 + rcore.RunnerState.prefs_pending]
                if t1:32 ~= 0 then
                    t1 = 0
                    mem32[t0 + rcore.RunnerState.prefs_pending] = t1:32
                    addr_stack @a0, frame.preq
                    a1 = proto.PrefsRequest.SIZE
                    invoke mem.zero
                    addr_stack @t0, frame.preq
                    addr @a0, runner
                    t1:32 = mem32[a0 + rcore.RunnerState.prefs_night_light]
                    mem32[t0 + proto.PrefsRequest.night_light] = t1:32
                    t1:32 = mem32[a0 + rcore.RunnerState.prefs_hot_corners]
                    mem32[t0 + proto.PrefsRequest.hot_corners] = t1:32
                    t1:32 = mem32[a0 + rcore.RunnerState.prefs_dock_intellihide]
                    mem32[t0 + proto.PrefsRequest.dock_intellihide] = t1:32
                    t1:32 = mem32[a0 + rcore.RunnerState.prefs_onboarding_done]
                    mem32[t0 + proto.PrefsRequest.onboarding_done] = t1:32
                    t1:32 = mem32[a0 + rcore.RunnerState.prefs_clock_24h]
                    mem32[t0 + proto.PrefsRequest.clock_24h] = t1:32
                    t1:32 = mem32[a0 + rcore.RunnerState.prefs_dnd]
                    mem32[t0 + proto.PrefsRequest.dnd_enabled] = t1:32
                    t1:32 = mem32[a0 + rcore.RunnerState.prefs_dock_icon_size]
                    mem32[t0 + proto.PrefsRequest.dock_icon_size] = t1:32
                    t1:32 = mem32[a0 + rcore.RunnerState.prefs_text_scale]
                    mem32[t0 + proto.PrefsRequest.text_scale] = t1:32
                    t1:32 = mem32[a0 + rcore.RunnerState.prefs_natural_scroll]
                    mem32[t0 + proto.PrefsRequest.natural_scroll] = t1:32
                    t1:32 = mem32[a0 + rcore.RunnerState.prefs_reduce_motion]
                    mem32[t0 + proto.PrefsRequest.reduce_motion] = t1:32

                    addr @t0, rstate
                    a0 = mem64[t0 + RuntimeState.settings_h]
                    addr_stack @a1, frame.preq
                    invoke window.send_prefs
                end
            .done:
            end
            ret
        end

    // reload_chooser_dir() — lists runner.tree.chooser.dir_path via Slot 8 Storage Protocol v1 (if granted) and populates entries
    align 4
    reload_chooser_dir:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @a0, runner
                invoke rcore.chooser_list_begin

                // Pass 1: directories first
                addr @t0, runner
                movi @t1, rcore.RunnerState.tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.dir_len
                t0 += t1
                a1 = mem16[t0]
                addr @a0, runner
                movi @t1, rcore.RunnerState.tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.dir_path
                a0 += t1
                a2 = 0
                a3 = 1
                invoke os_list_dir

                // Pass 2: regular files second
                addr @t0, runner
                movi @t1, rcore.RunnerState.tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.dir_len
                t0 += t1
                a1 = mem16[t0]
                addr @a0, runner
                movi @t1, rcore.RunnerState.tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.dir_path
                a0 += t1
                a2 = 0
                a3 = 2
                invoke os_list_dir

                addr @a0, runner
                invoke rcore.chooser_list_finish
            end
            ret
        end

    // host_dispatch(vm_ptr=arg0, nat_id=arg1, nargs=arg2) -> nret=ret0
    // Invoked synchronously by Kahlua VM via rt.rt_host_call for all registered `ui_*` & `fs_*` natives.
    align 4
    host_dispatch:
        do
            let vmp @ abi.s0, nid @ abi.s1, nargs @ abi.s2, nret @ abi.s3, p1_l @ abi.s4, p2_l @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(vol_sum: u8[rcore.StorageVolumeSummary.SIZE], vol_info: u8[sproto.VolumeInfo.SIZE], root_info: u8[sproto.ObjectInfo.SIZE]), align 16
                vmp := a0
                nid:32 := a1:32
                nargs:32 := a2:32

                if nid:32 == rcore.NAT_UI_LIST_DIR then
                    a0 := vmp
                    a1 := nargs
                    addr @a2, dir_path_buf
                    movi @a3, 1023
                    invoke rcore.extract_dir_path
                    p1_l := r0

                    a0 := vmp
                    invoke rcore.dir_list_begin
                    p2_l := r0

                    if p2_l ~= 0 then
                        addr @a0, dir_path_buf
                        a1 := p1_l
                        a2 := vmp
                        a3 := p2_l
                        invoke os_list_dir
                    end

                    a0 := vmp
                    a1 := nargs
                    a2 := p2_l
                    invoke rcore.dir_list_finish
                    nret := r0

                elseif nid:32 == rcore.NAT_FS_MKDIR then
                    a0 := vmp
                    a1 := nargs
                    a2 = 0
                    addr @a3, dir_path_buf
                    movi @a4, 1023
                    invoke rcore.extract_str_arg
                    a1 := r0
                    addr @a0, dir_path_buf
                    invoke os_fs_mkdir
                    a2 := r0
                    a0 := vmp
                    a1 := nargs
                    invoke rcore.push_bool_result
                    nret := r0

                elseif nid:32 == rcore.NAT_FS_DELETE then
                    a0 := vmp
                    a1 := nargs
                    a2 = 0
                    addr @a3, dir_path_buf
                    movi @a4, 1023
                    invoke rcore.extract_str_arg
                    a1 := r0
                    addr @a0, dir_path_buf
                    invoke os_fs_delete
                    a2 := r0
                    a0 := vmp
                    a1 := nargs
                    invoke rcore.push_bool_result
                    nret := r0

                elseif nid:32 == rcore.NAT_FS_RENAME then
                    a0 := vmp
                    a1 := nargs
                    a2 = 0
                    addr @a3, dir_path_buf
                    movi @a4, 1023
                    invoke rcore.extract_str_arg
                    p1_l := r0
                    a0 := vmp
                    a1 := nargs
                    a2 = 1
                    addr @a3, dir_path_buf2
                    movi @a4, 1023
                    invoke rcore.extract_str_arg
                    p2_l := r0
                    addr @a0, dir_path_buf
                    a1 := p1_l
                    addr @a2, dir_path_buf2
                    a3 := p2_l
                    invoke os_fs_rename
                    a2 := r0
                    a0 := vmp
                    a1 := nargs
                    invoke rcore.push_bool_result
                    nret := r0

                elseif nid:32 == rcore.NAT_FS_COPY then
                    a0 := vmp
                    a1 := nargs
                    a2 = 0
                    addr @a3, dir_path_buf
                    movi @a4, 1023
                    invoke rcore.extract_str_arg
                    p1_l := r0
                    a0 := vmp
                    a1 := nargs
                    a2 = 1
                    addr @a3, dir_path_buf2
                    movi @a4, 1023
                    invoke rcore.extract_str_arg
                    p2_l := r0
                    addr @a0, dir_path_buf
                    a1 := p1_l
                    addr @a2, dir_path_buf2
                    a3 := p2_l
                    invoke os_fs_copy
                    a2 := r0
                    a0 := vmp
                    a1 := nargs
                    invoke rcore.push_bool_result
                    nret := r0

                elseif nid:32 == rcore.NAT_FS_VOLUME_INFO then
                    // Query real total_bytes, free_bytes, preferred_block_bytes via storage.get_volume_info
                    // and recursive root file/dir counts via storage.get_object_info(0)
                    addr_stack @a0, frame.vol_sum
                    a1 = rcore.StorageVolumeSummary.SIZE
                    invoke mem.zero

                    addr @t0, rstate
                    t1 = mem64[t0 + RuntimeState.storage_h]
                    if t1 ~= 0 then
                        a0 := t1
                        a1 := t0
                        a1 += RuntimeState.fs_port_h
                        addr_stack @a2, frame.vol_info
                        invoke storage.get_volume_info
                        if r0 == err.OK then
                            addr_stack @t0, frame.vol_info
                            addr_stack @t1, frame.vol_sum
                            a0 = mem64[t0 + sproto.VolumeInfo.total_bytes]
                            a1 = mem64[t0 + sproto.VolumeInfo.free_bytes]
                            mem64[t1 + rcore.StorageVolumeSummary.total_bytes] = a0
                            mem64[t1 + rcore.StorageVolumeSummary.free_bytes] = a1
                            if a0 >=u a1 then
                                a0 -= a1
                            else
                                a0 = 0
                            end
                            mem64[t1 + rcore.StorageVolumeSummary.used_bytes] = a0
                            a0:32 = mem32[t0 + sproto.VolumeInfo.preferred_block_bytes]
                            mem64[t1 + rcore.StorageVolumeSummary.preferred_block_bytes] = a0
                        end

                        addr @t0, rstate
                        a0 = mem64[t0 + RuntimeState.storage_h]
                        a1 := t0
                        a1 += RuntimeState.fs_port_h
                        a2 = 0
                        addr_stack @a3, frame.root_info
                        invoke storage.get_object_info
                        if r0 == err.OK then
                            addr_stack @t0, frame.root_info
                            addr_stack @t1, frame.vol_sum
                            a0 = mem64[t0 + sproto.ObjectInfo.descendant_files]
                            mem64[t1 + rcore.StorageVolumeSummary.files] = a0
                            a0 = mem64[t0 + sproto.ObjectInfo.descendant_directories]
                            mem64[t1 + rcore.StorageVolumeSummary.dirs] = a0
                        end
                    end

                    a0 := vmp
                    a1 := nargs
                    addr_stack @a2, frame.vol_sum
                    invoke rcore.push_volume_info_result
                    nret := r0

                elseif nid:32 == rcore.NAT_UI_SHOW_FILE_CHOOSER then
                    addr @a0, runner
                    a1 := vmp
                    a2 := nargs
                    invoke rcore.open_file_chooser_from_lua
                    if r0 ~= 0 then
                        invoke reload_chooser_dir
                    end
                    nret = 0

                elseif nid:32 == rcore.NAT_UI_LOAD_MEDIA then
                    addr @a0, runner
                    a1 := vmp
                    a2 := nargs
                    addr @a3, dir_path_buf
                    movi @a4, 1023
                    invoke rcore.extract_media_args
                    p1_l := r0
                    p2_l := r1
                    a0 := p1_l
                    addr @a1, dir_path_buf
                    a2 := p2_l
                    invoke os_load_media
                    a3 := r0
                    addr @a0, runner
                    a1 := vmp
                    a2 := nargs
                    invoke rcore.push_media_result
                    nret := r0

                elseif nid:32 == rcore.NAT_UI_SET_WALLPAPER then
                    a0 := vmp
                    a1 := nargs
                    a2 = 0
                    addr @a3, dir_path_buf
                    movi @a4, 1023
                    invoke rcore.extract_str_arg
                    p1_l := r0
                    addr @a0, dir_path_buf
                    a1 := p1_l
                    invoke os_set_wallpaper
                    a2 := r0
                    a0 := vmp
                    a1 := nargs
                    invoke rcore.push_bool_result
                    nret := r0

                elseif nid:32 == rcore.NAT_UI_SET_FONT then
                    a0 := vmp
                    a1 := nargs
                    addr @a2, dir_path_buf
                    a3 = 127
                    invoke rcore.extract_font_path_arg
                    if r0 <s 0 then
                        a0 := vmp
                        a1 := nargs
                        a2 = 0
                        invoke rcore.push_bool_result
                        nret := r0
                    else
                        p1_l := r0
                        a0 := vmp
                        a1 := nargs
                        a2 = 1
                        a3 = 0xFF
                        invoke rcore.extract_int_arg
                        p2_l := r0
                        addr @a0, dir_path_buf
                        a1 := p1_l
                        a2 := p2_l
                        invoke os_set_font
                        a2 := r0
                        a0 := vmp
                        a1 := nargs
                        invoke rcore.push_bool_result
                        nret := r0
                    end

                elseif nid:32 == rcore.NAT_UI_FONT_INFO then
                    addr @t0, rstate
                    t1:32 = mem32[t0 + RuntimeState.fonts_ready]
                    if t1:32 ~= 0 then
                        addr @a2, font_svc
                    else
                        a2 = 0
                    end
                    a0 := vmp
                    a1 := nargs
                    invoke rcore.push_font_info_result
                    nret := r0

                elseif nid:32 == rcore.NAT_UI_SYS_TELEMETRY then
                    p1_l = 0
                    p2_l = 0
                    addr @t0, rstate
                    t1:32 = mem32[t0 + RuntimeState.has_telemetry]
                    if t1:32 ~= 0 then
                        a0 = sc.SYS_DEV_CONTROL
                        movi @a1, rcore.HANDLE_TELEMETRY
                        a2 = devt.DEV_OP_TELEM_SYSTEM
                        addr @a3, telem_sys_buf
                        movi @a4, devt.SysTelemetry.SIZE
                        a5 = 0
                        invoke usys.u_syscall5
                        if r1 == err.OK then
                            movi @t0, devt.SysTelemetry.SIZE
                            if r0 >=u t0 then
                                addr @p1_l, telem_sys_buf
                                a0 = sc.SYS_DEV_CONTROL
                                movi @a1, rcore.HANDLE_TELEMETRY
                                a2 = devt.DEV_OP_TELEM_CPUS
                                addr @a3, telem_cpu_buf
                                movi @a4, TELEM_CPUS_CAP
                                a5 = 0
                                invoke usys.u_syscall5
                                if r1 == err.OK then
                                    p2_l := r0
                                end
                            end
                        end
                    end
                    a0 := vmp
                    a1 := nargs
                    a2 := p1_l
                    if p2_l ~= 0 then
                        addr @a3, telem_cpu_buf
                    else
                        a3 = 0
                    end
                    a4 := p2_l
                    invoke rcore.push_sys_telemetry_result
                    nret := r0

                elseif nid:32 == rcore.NAT_UI_PROC_LIST then
                    a2 = 0
                    a3 = 0
                    addr @t0, rstate
                    t1:32 = mem32[t0 + RuntimeState.has_telemetry]
                    if t1:32 ~= 0 then
                        a0 = sc.SYS_DEV_CONTROL
                        movi @a1, rcore.HANDLE_TELEMETRY
                        a2 = devt.DEV_OP_TELEM_PROCS
                        addr @a3, telem_proc_buf
                        movi @a4, devt.TELEM_MAX_PROCS
                        a5 = 0
                        invoke usys.u_syscall5
                        if r1 == err.OK then
                            a3 := r0
                            addr @a2, telem_proc_buf
                        else
                            a2 = 0
                            a3 = 0
                        end
                    end
                    a0 := vmp
                    a1 := nargs
                    invoke rcore.push_proc_list_result
                    nret := r0

                else
                    addr @a0, runner
                    a1 := vmp
                    a2 := nid
                    a3 := nargs
                    invoke rcore.handle_native
                    nret := r0
                    invoke flush_pending_ipc
                end

                r0 := nret
            end
            ret
        end

    // register_kahlua_bindings() — registers all 28 plain-English `ui_*` & `fs_*` host bindings
    align 4
    register_kahlua_bindings:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            frame save abi.lr, align 16
                addr @a0, kahlua_vm
                addr @a1, host_dispatch
                invoke kvm.kahlua_vm_set_host_dispatch

                addr @a0, kahlua_vm
                addr @a1, str_ui_set_text
                a2 = 11
                a3 = rcore.NAT_UI_SET_TEXT
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_set_value
                a2 = 12
                a3 = rcore.NAT_UI_SET_VALUE
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_set_checked
                a2 = 14
                a3 = rcore.NAT_UI_SET_CHECKED
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_add_class
                a2 = 12
                a3 = rcore.NAT_UI_ADD_CLASS
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_remove_class
                a2 = 15
                a3 = rcore.NAT_UI_REMOVE_CLASS
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_set_active
                a2 = 13
                a3 = rcore.NAT_UI_SET_ACTIVE
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_show_toast
                a2 = 13
                a3 = rcore.NAT_UI_SHOW_TOAST
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_set_appearance
                a2 = 17
                a3 = rcore.NAT_UI_SET_APPEARANCE
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_sys_info
                a2 = 11
                a3 = rcore.NAT_UI_SYS_INFO
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_list_dir
                a2 = 11
                a3 = rcore.NAT_UI_LIST_DIR
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_close
                a2 = 8
                a3 = rcore.NAT_UI_CLOSE
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_clear
                a2 = 8
                a3 = rcore.NAT_UI_CLEAR
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_add
                a2 = 6
                a3 = rcore.NAT_UI_ADD
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_set_icon
                a2 = 11
                a3 = rcore.NAT_UI_SET_ICON
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_set_disabled
                a2 = 15
                a3 = rcore.NAT_UI_SET_DISABLED
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_set_tooltip
                a2 = 14
                a3 = rcore.NAT_UI_SET_TOOLTIP
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_show_menu
                a2 = 12
                a3 = rcore.NAT_UI_SHOW_MENU
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_show_dialog
                a2 = 14
                a3 = rcore.NAT_UI_SHOW_DIALOG
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_clipboard_copy
                a2 = 17
                a3 = rcore.NAT_UI_CLIPBOARD_COPY
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_clipboard_paste
                a2 = 18
                a3 = rcore.NAT_UI_CLIPBOARD_PASTE
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_launch_app
                a2 = 13
                a3 = rcore.NAT_UI_LAUNCH_APP
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_notify
                a2 = 9
                a3 = rcore.NAT_UI_NOTIFY
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_set_prefs
                a2 = 12
                a3 = rcore.NAT_UI_SET_PREFS
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_fs_mkdir
                a2 = 8
                a3 = rcore.NAT_FS_MKDIR
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_fs_rename
                a2 = 9
                a3 = rcore.NAT_FS_RENAME
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_fs_delete
                a2 = 9
                a3 = rcore.NAT_FS_DELETE
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_fs_copy
                a2 = 7
                a3 = rcore.NAT_FS_COPY
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_fs_volume_info
                a2 = 14
                a3 = rcore.NAT_FS_VOLUME_INFO
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_show_file_chooser
                a2 = 20
                a3 = rcore.NAT_UI_SHOW_FILE_CHOOSER
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_focus
                a2 = 8
                a3 = rcore.NAT_UI_FOCUS
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_scroll_to
                a2 = 12
                a3 = rcore.NAT_UI_SCROLL_TO
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_load_media
                a2 = 13
                a3 = rcore.NAT_UI_LOAD_MEDIA
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_text_insert
                a2 = 14
                a3 = rcore.NAT_UI_TEXT_INSERT
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_text_wrap
                a2 = 12
                a3 = rcore.NAT_UI_TEXT_WRAP
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_text_backspace
                a2 = 17
                a3 = rcore.NAT_UI_TEXT_BACKSPACE
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_set_window_size
                a2 = 18
                a3 = rcore.NAT_UI_SET_WINDOW_SIZE
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_set_wallpaper
                a2 = 16
                a3 = rcore.NAT_UI_SET_WALLPAPER
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_set_font
                a2 = 11
                a3 = rcore.NAT_UI_SET_FONT
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_font_info
                a2 = 12
                a3 = rcore.NAT_UI_FONT_INFO
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_set_graph
                a2 = 12
                a3 = rcore.NAT_UI_SET_GRAPH
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_set_interval
                a2 = 15
                a3 = rcore.NAT_UI_SET_INTERVAL
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_sys_telemetry
                a2 = 16
                a3 = rcore.NAT_UI_SYS_TELEMETRY
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_proc_list
                a2 = 12
                a3 = rcore.NAT_UI_PROC_LIST
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_show_popover
                a2 = 15
                a3 = rcore.NAT_UI_SHOW_POPOVER
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_hide_popover
                a2 = 15
                a3 = rcore.NAT_UI_HIDE_POPOVER
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_set_class
                a2 = 12
                a3 = rcore.NAT_UI_SET_CLASS
                invoke kvm.kahlua_vm_register_native

                addr @a0, kahlua_vm
                invoke rcore.register_kahlua_globals
            end
            ret
        end

    // eval_kahlua_checked(src_ptr=arg0, src_len=arg1, fuel=arg2)
    // Evaluates Kahlua source in kahlua_vm and surfaces any compile/runtime/fuel/OOM error loudly via toast!
    align 4
    eval_kahlua_checked:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                a3 := a2
                a2 := a1
                a1 := a0
                addr @a0, kahlua_vm
                addr @a4, kahlua_out
                movi @a5, KAHLUA_OUT_CAP
                invoke kvm.kahlua_vm_eval
                if r1:32 ~= 0 then
                    a3:32 := r1:32
                    a2 := r0
                    addr @a0, runner
                    addr @a1, kahlua_out
                    invoke rcore.show_eval_error
                    addr @t0, rstate
                    a2 = mem64[t0 + RuntimeState.toast_timer_id]
                    if a2 ~= 0 then
                        t1 = 0
                        mem64[t0 + RuntimeState.toast_timer_id] = t1
                        a0 = sc.SYS_PORT_CANCEL
                        a1 = mem64[t0 + RuntimeState.port_h]
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                    end
                end
            end
            ret
        end

    // dispatch_kahlua_callback() — runs fuel-metered (500,000) Kahlua handler for tree.last_event
    align 4
    dispatch_kahlua_callback:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0
            frame save abi.lr, align 16
                addr @a0, runner
                addr @a1, cb_buf
                movi @a2, CALLBACK_BUF_CAP
                invoke rcore.format_event_callback
                if r0 ~= 0 then
                    a1 := r0
                    addr @a0, cb_buf
                    movi @a2, rcore.KAHLUA_CALLBACK_FUEL
                    invoke eval_kahlua_checked
                end
            end
            ret
        end

    // arm_toast_timer_if_needed() — cancels prior toast timer & arms one-shot Port timer for RunnerState.toast_duration_ms (0 = sticky)
    align 4
    arm_toast_timer_if_needed:
        do
            let deadline @ abi.s0, ms_val @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, runner
            t1:32 = mem32[t0 + rcore.RunnerState.toast_arm_timer]
            if t1:32 == 0 then
                ret
            end
            t1 = 0
            mem32[t0 + rcore.RunnerState.toast_arm_timer] = t1:32

            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @t0, rstate
                a2 = mem64[t0 + RuntimeState.toast_timer_id]
                if a2 ~= 0 then
                    t1 = 0
                    mem64[t0 + RuntimeState.toast_timer_id] = t1
                    a0 = sc.SYS_PORT_CANCEL
                    a1 = mem64[t0 + RuntimeState.port_h]
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end

                addr @t0, runner
                ms_val:32 = mem32[t0 + rcore.RunnerState.toast_duration_ms]
                if ms_val:32 ~= 0 then
                    invoke usys.u_clock_monotonic
                    deadline := r0
                    movi @t0, 1000000
                    ms_val *= t0
                    deadline += ms_val

                    a0 = sc.SYS_PORT_TIMER
                    addr @t0, rstate
                    a1 = mem64[t0 + RuntimeState.port_h]
                    a2 := deadline
                    a3 = KEY_TOAST_TIMER
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        addr @t0, rstate
                        mem64[t0 + RuntimeState.toast_timer_id] = r0
                    end
                end
            end
            ret
        end

    // arm_app_timer_if_needed() — cancels prior app interval timer and arms next one-shot Port timer if interval_ms > 0 (0% idle CPU when unarmed)
    align 4
    arm_app_timer_if_needed:
        do
            let deadline @ abi.s0, ms_val @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, runner
            t1:32 = mem32[t0 + rcore.RunnerState.interval_dirty]
            if t1:32 == 0 then
                ret
            end
            addr @t0, rstate
            t1 = mem64[t0 + RuntimeState.port_h]
            if t1 == 0 then
                ret
            end
            addr @t0, runner
            t1 = 0
            mem32[t0 + rcore.RunnerState.interval_dirty] = t1:32

            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @t0, rstate
                a2 = mem64[t0 + RuntimeState.app_timer_id]
                if a2 ~= 0 then
                    t1 = 0
                    mem64[t0 + RuntimeState.app_timer_id] = t1
                    a0 = sc.SYS_PORT_CANCEL
                    a1 = mem64[t0 + RuntimeState.port_h]
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end

                addr @t0, runner
                ms_val:32 = mem32[t0 + rcore.RunnerState.interval_ms]
                if ms_val:32 ~= 0 then
                    invoke usys.u_clock_monotonic
                    deadline := r0
                    movi @t0, 1000000
                    ms_val *= t0
                    deadline += ms_val

                    a0 = sc.SYS_PORT_TIMER
                    addr @t0, rstate
                    a1 = mem64[t0 + RuntimeState.port_h]
                    a2 := deadline
                    a3 = KEY_APP_TIMER
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        addr @t0, rstate
                        mem64[t0 + RuntimeState.app_timer_id] = r0
                    end
                end
            end
            ret
        end

    // arm_anim_timer_if_needed() — arms one-shot KEY_ANIM_TIMER ONLY while an animation or hover delay is active (0% idle CPU!)
    align 4
    arm_anim_timer_if_needed:
        do
            let now_ns @ abi.s0, delay_ns @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, rstate
            t1 = mem64[t0 + RuntimeState.port_h]
            if t1 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, align 16
                invoke usys.u_clock_monotonic
                now_ns := r0
                addr @t0, runner
                mem64[t0 + rcore.RunnerState.tree + mtypes.Tree.clock_ns] = now_ns

                addr @a0, runner
                a1 := now_ns
                invoke rcore.next_anim_delay_ns
                delay_ns := r0

                addr @t0, rstate
                t1:32 = mem32[t0 + RuntimeState.anim_timer_armed]
                if t1:32 ~= 0 then
                    if delay_ns == 0 then
                        // All animations settled -> cancel stale timer for strict 0% idle CPU
                        a2 = mem64[t0 + RuntimeState.anim_timer_id]
                        t1 = 0
                        mem32[t0 + RuntimeState.anim_timer_armed] = t1:32
                        mem64[t0 + RuntimeState.anim_timer_id] = t1
                        mem32[t0 + RuntimeState.anim_timer_is_long] = t1:32
                        mem64[t0 + RuntimeState.anim_timer_deadline] = t1
                        if a2 ~= 0 then
                            a0 = sc.SYS_PORT_CANCEL
                            a1 = mem64[t0 + RuntimeState.port_h]
                            a3 = 0
                            a4 = 0
                            a5 = 0
                            invoke usys.u_syscall5
                        end
                        goto .done
                    end
                    t1:32 = mem32[t0 + RuntimeState.anim_timer_is_long]
                    if t1:32 == 0 then
                        goto .done
                    end
                    a3 := now_ns
                    a3 += delay_ns
                    a4 = mem64[t0 + RuntimeState.anim_timer_deadline]
                    movi @t1, ANIM_FRAME_NS
                    a5 = 0
                    if delay_ns <=u t1 then
                        // Upgrade long hover wait to 16 ms frame tick immediately
                        a5 = 1
                    elseif a3 ~= a4 then
                        // Long deadline shifted (earlier e.g. 650 ms hold -> 260 ms tooltip, or later on new hover target): cancel & re-arm
                        a5 = 1
                    end
                    if a5 == 0 then
                        goto .done
                    end
                    a2 = mem64[t0 + RuntimeState.anim_timer_id]
                    t1 = 0
                    mem32[t0 + RuntimeState.anim_timer_armed] = t1:32
                    mem64[t0 + RuntimeState.anim_timer_id] = t1
                    mem32[t0 + RuntimeState.anim_timer_is_long] = t1:32
                    mem64[t0 + RuntimeState.anim_timer_deadline] = t1
                    if a2 ~= 0 then
                        a0 = sc.SYS_PORT_CANCEL
                        a1 = mem64[t0 + RuntimeState.port_h]
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                    end
                end

                if delay_ns == 0 then
                    goto .done
                end

                a2 := now_ns
                a2 += delay_ns
                a0 = sc.SYS_PORT_TIMER
                addr @t0, rstate
                a1 = mem64[t0 + RuntimeState.port_h]
                a3 = KEY_ANIM_TIMER
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, rstate
                    mem64[t0 + RuntimeState.anim_timer_id] = r0
                    t1 := now_ns
                    t1 += delay_ns
                    mem64[t0 + RuntimeState.anim_timer_deadline] = t1
                    t1 = 1
                    mem32[t0 + RuntimeState.anim_timer_armed] = t1:32
                    movi @t1, ANIM_FRAME_NS
                    if delay_ns >u t1 then
                        t1 = 1
                    else
                        t1 = 0
                    end
                    mem32[t0 + RuntimeState.anim_timer_is_long] = t1:32
                end
            .done:
            end
            ret
        end

    // flush_ui_updates() — updates window title, arms timers, repaints full OR dirty rects only!
    align 4
    flush_ui_updates:
        do
            let slot_i @ abi.s0, nw @ abi.s1, nh @ abi.s2, dcnt @ abi.s3, idx @ abi.s4, out_n @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(bsurf: u8[blit.BlitSurface.SIZE], pctx: u8[mtypes.PaintContext.SIZE], dmgs: u8[proto.MAX_DAMAGE_RECTS * proto.DamageRect.SIZE], rx0: u64, ry0: u64, rx1: u64, ry1: u64, now_ns: u64), align 16
                // 1. Update Porygon window title if root <window> text changed
                addr @t0, runner
                t1:32 = mem32[t0 + rcore.RunnerState.title_dirty]
                if t1:32 ~= 0 then
                    t1 = 0
                    mem32[t0 + rcore.RunnerState.title_dirty] = t1:32
                    addr @a0, runner
                    invoke rcore.get_window_title
                    if r0 ~= 0 then
                        a2 := r1
                        a1 := r0
                        movi @a0, proto.HANDLE_WINDOW
                        invoke window.set_title
                    end
                end

                // 2. Arm toast auto-dismiss timer, optional app interval timer, and 0%-idle animation timer
                invoke arm_toast_timer_if_needed
                invoke arm_app_timer_if_needed
                invoke arm_anim_timer_if_needed

                // 3. Check if backing VMO is ready and anything is dirty
                addr @t0, rstate
                t1 = mem64[t0 + RuntimeState.pool + rt.SurfacePool.vmo_va]
                if t1 == 0 then
                    goto .done
                end

                addr @t0, runner
                a0:32 = mem32[t0 + rcore.RunnerState.need_paint]
                a1:32 = mem32[t0 + rcore.RunnerState.tree + mtypes.Tree.dirty_full]
                a2:32 = mem32[t0 + rcore.RunnerState.tree + mtypes.Tree.dirty_count]
                a0 |= a1
                a0 |= a2
                if a0:32 == 0 then
                    goto .done
                end

                // 3b. 1-frame-in-flight pacing: defer painting (keeping dirty flags intact!) until EVENT_FRAME_SHOWN
                invoke usys.u_clock_monotonic
                mem64[stack + frame.now_ns] = r0
                a1 := r0
                addr @a0, rstate
                invoke rt.pool_can_present
                if r0 == 0 then
                    goto .done
                end

                // 4. Resolve CSS & re-layout if needed
                addr @a0, runner
                addr @t0, rstate
                t1:32 = mem32[t0 + RuntimeState.fonts_ready]
                if t1:32 ~= 0 then
                    addr @a1, font_svc
                else
                    a1 = 0
                end
                invoke rcore.prepare_paint

                // 5. Prepare PaintContext
                addr_stack @a0, frame.pctx
                addr_stack @t0, frame.bsurf
                mem64[a0 + mtypes.PaintContext.surface] = t0
                addr @t0, rstate
                t1:32 = mem32[t0 + RuntimeState.fonts_ready]
                if t1:32 ~= 0 then
                    addr @t1, font_svc
                else
                    t1 = 0
                end
                mem64[a0 + mtypes.PaintContext.fonts] = t1
                t1 = mem64[t0 + RuntimeState.icons_data_ptr]
                mem64[a0 + mtypes.PaintContext.icons_pack] = t1
                t1 = mem64[t0 + RuntimeState.icons_data_len]
                mem64[a0 + mtypes.PaintContext.icons_len] = t1

                addr @t0, runner
                t1 = mem64[t0 + rcore.RunnerState.vec_scratch_ptr]
                mem64[a0 + mtypes.PaintContext.scratch] = t1
                t1 = mem64[t0 + rcore.RunnerState.vec_scratch_len]
                mem64[a0 + mtypes.PaintContext.scratch_len] = t1
                t1 = mem64[t0 + rcore.RunnerState.icon_vex_ptr]
                mem64[a0 + mtypes.PaintContext.vector_src] = t1
                t1 = mem64[t0 + rcore.RunnerState.icon_vex_len]
                mem64[a0 + mtypes.PaintContext.vector_len] = t1
                t1 = mem64[t0 + rcore.RunnerState.media_ptr]
                mem64[a0 + mtypes.PaintContext.media_data] = t1
                t1 = mem64[t0 + rcore.RunnerState.media_len]
                mem64[a0 + mtypes.PaintContext.media_len] = t1
                t1:32 = mem32[t0 + rcore.RunnerState.media_kind]
                mem32[a0 + mtypes.PaintContext.media_kind] = t1:32
                t1:32 = mem32[t0 + rcore.RunnerState.media_w]
                mem32[a0 + mtypes.PaintContext.media_w] = t1:32
                t1:32 = mem32[t0 + rcore.RunnerState.media_h]
                mem32[a0 + mtypes.PaintContext.media_h] = t1:32
                t1:32 = mem32[t0 + rcore.RunnerState.media_node_id]
                mem32[a0 + mtypes.PaintContext.media_node] = t1:32

                addr @t0, rstate
                nw:32 = mem32[t0 + RuntimeState.pool + rt.SurfacePool.native_w]
                nh:32 = mem32[t0 + RuntimeState.pool + rt.SurfacePool.native_h]

                // Full repaint vs damage-only repaint
                addr @t0, runner
                t1:32 = mem32[t0 + rcore.RunnerState.tree + mtypes.Tree.dirty_full]
                dcnt:32 = mem32[t0 + rcore.RunnerState.tree + mtypes.Tree.dirty_count]
                addr @a0, rstate
                a1:32 = mem32[a0 + RuntimeState.pool + rt.SurfacePool.fresh_pool]
                if t1:32 ~= 0 then
                    goto .do_full
                end
                if a1:32 ~= 0 then
                    goto .do_full
                end
                if dcnt:32 == 0 then
                    goto .clear_and_done
                end

                // ---- Partial Damage-Only Repaint into synced back_slot (NEVER mutate live cur_slot!) ----
                addr @a0, rstate
                invoke rt.pool_sync_back_slot
                if r1 == 0 then
                    goto .done
                end
                slot_i:32 := r0:32
                a1 := r1
                addr_stack @a0, frame.bsurf
                a2 := nw
                a3 := nh
                a4 := nw
                invoke blit.surface_init

                idx = 0
                out_n = 0
                while idx <u dcnt do
                    if idx >=u proto.MAX_DAMAGE_RECTS then
                        goto .partial_present
                    end
                    // Read dirty_rects[idx] (16B Rect: x, y, w, h) with portable sign extension
                    t0 := idx
                    t0 <<= 4
                    addr @t1, runner
                    t1 += rcore.RunnerState.tree + mtypes.Tree.dirty_rects
                    t1 += t0
                    a0 = smem32[t1 + mtypes.Rect.x]
                    a1 = smem32[t1 + mtypes.Rect.y]
                    a2 = smem32[t1 + mtypes.Rect.w]
                    a3 = smem32[t1 + mtypes.Rect.h]
                    a2 += a0                    // x1
                    a3 += a1                    // y1
                    if a0 <s 0 then
                        a0 = 0
                    end
                    if a1 <s 0 then
                        a1 = 0
                    end
                    if a2 >s nw then
                        a2 := nw
                    end
                    if a3 >s nh then
                        a3 := nh
                    end
                    if a2 >s a0 then
                        if a3 >s a1 then
                            mem64[stack + frame.rx0] = a0
                            mem64[stack + frame.ry0] = a1
                            mem64[stack + frame.rx1] = a2
                            mem64[stack + frame.ry1] = a3

                            // Record DamageRect
                            t0 := out_n
                            t0 <<= 4
                            addr_stack @t1, frame.dmgs
                            t1 += t0
                            mem32[t1 + proto.DamageRect.x] = a0:32
                            mem32[t1 + proto.DamageRect.y] = a1:32
                            a4 := a2
                            a4 -= a0
                            mem32[t1 + proto.DamageRect.width] = a4:32
                            a4 := a3
                            a4 -= a1
                            mem32[t1 + proto.DamageRect.height] = a4:32
                            out_n += 1

                            // Clipped repaint of just this dirty rect
                            addr_stack @a0, frame.bsurf
                            a1 = mem64[stack + frame.rx0]
                            a2 = mem64[stack + frame.ry0]
                            a3 = mem64[stack + frame.rx1]
                            a4 = mem64[stack + frame.ry1]
                            invoke blit.set_clip

                            addr @a0, runner
                            a0 += rcore.RunnerState.tree
                            addr_stack @a1, frame.pctx
                            invoke milotic.paint

                            addr @a0, runner
                            addr_stack @a1, frame.pctx
                            invoke rcore.paint_toast_fallback
                        end
                    end
                    idx += 1
                end

            .partial_present:
                if out_n ~= 0 then
                    addr @a0, rstate
                    a3:32 = mem32[a0 + RuntimeState.config_serial]
                    movi @a1, proto.HANDLE_WINDOW
                    a2:32 := slot_i:32
                    addr_stack @a4, frame.dmgs
                    a5:32 := out_n:32
                    invoke rt.pool_present
                end
                goto .clear_and_done

                // ---- Full Double-Buffered Repaint into inactive back_slot ----
            .do_full:
                addr @a0, rstate
                invoke rt.pool_acquire_back_slot
                if r1 == 0 then
                    goto .done
                end
                slot_i:32 := r0:32
                a1 := r1
                addr_stack @a0, frame.bsurf
                a2 := nw
                a3 := nh
                a4 := nw
                invoke blit.surface_init

                addr @a0, runner
                a0 += rcore.RunnerState.tree
                addr_stack @a1, frame.pctx
                invoke milotic.paint

                addr @a0, runner
                addr_stack @a1, frame.pctx
                invoke rcore.paint_toast_fallback

                // Present full surface (damage_count = 0)
                addr @a0, rstate
                a3:32 = mem32[a0 + RuntimeState.config_serial]
                movi @a1, proto.HANDLE_WINDOW
                a2:32 := slot_i:32
                a4 = 0
                a5 = 0
                invoke rt.pool_present

            .clear_and_done:
                addr @a0, runner
                a0 += rcore.RunnerState.tree
                invoke mtypes.clear_dirty
                addr @t0, runner
                t1 = 0
                mem32[t0 + rcore.RunnerState.need_paint] = t1:32
            .done:
            end
            ret
        end

    // handle_porygon_event(buf_ptr, blen, rx_handle)
    align 4
    handle_porygon_event:
        do
            let bufp @ abi.s0, blen @ abi.s1, kind @ abi.s2, lx @ abi.s3, ly @ abi.s4, rxh @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(new_va: u64, new_mlen: u64), align 16
                bufp := a0
                blen := a1
                rxh := a2
                if blen <u proto.Header.SIZE then
                    goto .done
                end
                kind = mem16[bufp + proto.Header.kind]

                if kind == proto.EVENT_CONFIGURED then
                    if blen <u proto.ConfigureEvent.SIZE then
                        goto .done
                    end
                    addr @t0, rstate
                    t1:32 = mem32[bufp + proto.Header.serial]
                    mem32[t0 + RuntimeState.config_serial] = t1:32

                    movi @a0, proto.HANDLE_WINDOW
                    a1 := t1
                    invoke window.ack_configure

                    addr @a0, rstate
                    movi @a1, proto.HANDLE_WINDOW
                    a2:32 = mem32[bufp + proto.ConfigureEvent.native_width]
                    a3:32 = mem32[bufp + proto.ConfigureEvent.native_height]
                    a4 = 64
                    a5 = 64
                    invoke rt.ensure_pool_size
                    if r0 ~= 0 then
                        invoke usys.u_clock_monotonic
                        addr @t0, runner
                        mem64[t0 + rcore.RunnerState.tree + mtypes.Tree.clock_ns] = r0

                        addr @a0, runner
                        a1 := bufp
                        addr @t0, rstate
                        t1:32 = mem32[t0 + RuntimeState.fonts_ready]
                        if t1:32 ~= 0 then
                            addr @a2, font_svc
                        else
                            a2 = 0
                        end
                        invoke rcore.apply_configure
                        blen := r0
                        if blen ~= 0 then
                            addr @t0, rstate
                            t1 = mem64[t0 + RuntimeState.kheap_va]
                            if t1 ~= 0 then
                                t0 := blen
                                t0 &= 1
                                if t0 ~= 0 then
                                    addr @a0, runner
                                    addr @a1, cb_buf
                                    movi @a2, CALLBACK_BUF_CAP
                                    invoke rcore.format_appearance_callback
                                    if r0 ~= 0 then
                                        a1 := r0
                                        addr @a0, cb_buf
                                        movi @a2, rcore.KAHLUA_CALLBACK_FUEL
                                        invoke eval_kahlua_checked
                                    end
                                end
                                t0 := blen
                                t0 &= 2
                                if t0 ~= 0 then
                                    addr @a0, runner
                                    addr @a1, cb_buf
                                    movi @a2, CALLBACK_BUF_CAP
                                    invoke rcore.format_resize_callback
                                    if r0 ~= 0 then
                                        a1 := r0
                                        addr @a0, cb_buf
                                        movi @a2, rcore.KAHLUA_CALLBACK_FUEL
                                        invoke eval_kahlua_checked
                                    end
                                end
                            end
                        end
                    end

                elseif kind == proto.EVENT_FRAME_SHOWN then
                    addr @a0, rstate
                    invoke rt.pool_on_frame_shown

                elseif kind == proto.EVENT_BUFFER_RELEASED then
                    addr @a0, rstate
                    invoke rt.retire_old_pool

                elseif kind == proto.EVENT_FOCUS then
                    addr @a0, runner
                    a1:32 = mem32[bufp + proto.Header.aux]
                    invoke rcore.apply_focus

                elseif kind == proto.EVENT_POINTER then
                    if blen <u proto.PointerEvent.SIZE then
                        goto .done
                    end
                    invoke usys.u_clock_monotonic
                    addr @t0, runner
                    mem64[t0 + rcore.RunnerState.tree + mtypes.Tree.clock_ns] = r0

                    // Convert Q24.8 surface-local coordinates to integer logical points
                    lx = smem32[bufp + proto.PointerEvent.x_q8]
                    ly = smem32[bufp + proto.PointerEvent.y_q8]
                    lx >>>= 8
                    ly >>>= 8

                    t0:32 = mem32[bufp + proto.PointerEvent.kind]
                    if t0:32 == proto.POINTER_MOVE then
                        addr @a0, runner
                        a0 += rcore.RunnerState.tree
                        a1 := lx
                        a2 := ly
                        invoke milotic.on_pointer_move
                        if r0 ~= mtypes.EVENT_NONE then
                            invoke dispatch_kahlua_callback
                        end
                    elseif t0:32 == proto.POINTER_ENTER then
                        addr @a0, runner
                        a0 += rcore.RunnerState.tree
                        a1 := lx
                        a2 := ly
                        invoke milotic.on_pointer_move
                    elseif t0:32 == proto.POINTER_LEAVE then
                        addr @a0, runner
                        a0 += rcore.RunnerState.tree
                        a1 = -1
                        a2 = -1
                        invoke milotic.on_pointer_move
                    elseif t0:32 == proto.POINTER_SCROLL then
                        addr @a0, runner
                        a1 := lx
                        a2 := ly
                        a3 = smem32[bufp + proto.PointerEvent.scroll_y]
                        invoke rcore.on_scroll
                    elseif t0:32 == proto.POINTER_DOWN then
                        invoke usys.u_clock_monotonic
                        a0 := r0
                        movi @a1, 1000000
                        invoke math.divide_signed_64
                        a5 := r0
                        addr @a0, runner
                        a0 += rcore.RunnerState.tree
                        a1 := lx
                        a2 := ly
                        a3:32 = mem32[bufp + proto.PointerEvent.button]
                        a4 = 1
                        invoke milotic.on_pointer_button_at
                        if r0 == mtypes.EVENT_BEGIN_MOVE then
                            movi @a0, proto.HANDLE_WINDOW
                            a1:32 = mem32[bufp + proto.PointerEvent.press_serial]
                            invoke window.begin_move
                        elseif r0 == mtypes.EVENT_BEGIN_RESIZE then
                            movi @a0, proto.HANDLE_WINDOW
                            a1:32 = mem32[bufp + proto.PointerEvent.press_serial]
                            addr @t0, runner
                            a2:32 = mem32[t0 + rcore.RunnerState.tree + mtypes.Tree.last_event + mtypes.UiEvent.aux]
                            invoke window.begin_resize
                        elseif r0 == mtypes.EVENT_TOGGLE_MAXIMIZE then
                            movi @a0, proto.HANDLE_WINDOW
                            a1 = proto.REQUEST_TOGGLE_MAX
                            invoke window.request_state
                        elseif r0 ~= mtypes.EVENT_NONE then
                            invoke dispatch_kahlua_callback
                        end
                    elseif t0:32 == proto.POINTER_UP then
                        invoke usys.u_clock_monotonic
                        a0 := r0
                        movi @a1, 1000000
                        invoke math.divide_signed_64
                        a5 := r0
                        addr @a0, runner
                        a0 += rcore.RunnerState.tree
                        a1 := lx
                        a2 := ly
                        a3:32 = mem32[bufp + proto.PointerEvent.button]
                        a4 = 0
                        invoke milotic.on_pointer_button_at
                        if r0 == mtypes.EVENT_CLOSE_REQUESTED then
                            movi @a0, proto.HANDLE_WINDOW
                            invoke window.close
                            addr @t0, runner
                            t1 = 1
                            mem32[t0 + rcore.RunnerState.should_exit] = t1:32
                        elseif r0 == mtypes.EVENT_TOGGLE_MAXIMIZE then
                            movi @a0, proto.HANDLE_WINDOW
                            a1 = proto.REQUEST_TOGGLE_MAX
                            invoke window.request_state
                        elseif r0 == mtypes.EVENT_MINIMIZE_REQ then
                            movi @a0, proto.HANDLE_WINDOW
                            a1 = proto.REQUEST_MINIMIZE
                            invoke window.request_state
                        elseif r0 == mtypes.EVENT_CLIPBOARD_COPY then
                            addr @t0, runner
                            a1 = mem64[t0 + rcore.RunnerState.tree + mtypes.Tree.strings]
                            t1:32 = mem32[t0 + rcore.RunnerState.tree + mtypes.Tree.clip_span + mtypes.Span.off]
                            a1 += t1
                            a2:32 = mem32[t0 + rcore.RunnerState.tree + mtypes.Tree.clip_span + mtypes.Span.len]
                            movi @a0, proto.HANDLE_WINDOW
                            invoke window.clipboard_set
                            addr @t0, runner
                            t1:32 = mem32[t0 + rcore.RunnerState.tree + mtypes.Tree.last_event + mtypes.UiEvent.aux]
                            if t1:32 == 1 then
                                invoke dispatch_kahlua_callback
                            end
                        elseif r0 == mtypes.EVENT_CLIPBOARD_PASTE then
                            movi @a0, proto.HANDLE_WINDOW
                            invoke window.clipboard_get
                        elseif r0 == mtypes.EVENT_CHOOSER_NAV then
                            invoke reload_chooser_dir
                        elseif r0 ~= mtypes.EVENT_NONE then
                            invoke dispatch_kahlua_callback
                        end
                    end

                elseif kind == proto.EVENT_KEY then
                    if blen <u proto.KeyEvent.SIZE then
                        goto .done
                    end
                    t0:32 = mem32[bufp + proto.KeyEvent.key_flags]
                    movi @t1, devt.KEY_DOWN | devt.KEY_REPEAT
                    t0 &= t1
                    if t0 == 0 then
                        goto .done
                    end
                    invoke usys.u_clock_monotonic
                    addr @t0, runner
                    mem64[t0 + rcore.RunnerState.tree + mtypes.Tree.clock_ns] = r0

                    addr @a0, runner
                    a0 += rcore.RunnerState.tree
                    a1:32 = mem32[bufp + proto.KeyEvent.hid_code]
                    a2:32 = mem32[bufp + proto.KeyEvent.utf32]
                    a3:32 = mem32[bufp + proto.KeyEvent.modifiers]
                    a4 = 1
                    invoke milotic.on_key
                    if r0 == mtypes.EVENT_CLIPBOARD_COPY then
                        addr @t0, runner
                        a1 = mem64[t0 + rcore.RunnerState.tree + mtypes.Tree.strings]
                        t1:32 = mem32[t0 + rcore.RunnerState.tree + mtypes.Tree.clip_span + mtypes.Span.off]
                        a1 += t1
                        a2:32 = mem32[t0 + rcore.RunnerState.tree + mtypes.Tree.clip_span + mtypes.Span.len]
                        movi @a0, proto.HANDLE_WINDOW
                        invoke window.clipboard_set
                        addr @t0, runner
                        t1:32 = mem32[t0 + rcore.RunnerState.tree + mtypes.Tree.last_event + mtypes.UiEvent.aux]
                        if t1:32 == 1 then
                            invoke dispatch_kahlua_callback
                        end
                    elseif r0 == mtypes.EVENT_CLIPBOARD_PASTE then
                        movi @a0, proto.HANDLE_WINDOW
                        invoke window.clipboard_get
                    elseif r0 == mtypes.EVENT_CLOSE_REQUESTED then
                        movi @a0, proto.HANDLE_WINDOW
                        invoke window.close
                        addr @t0, runner
                        t1 = 1
                        mem32[t0 + rcore.RunnerState.should_exit] = t1:32
                    elseif r0 == mtypes.EVENT_TOGGLE_MAXIMIZE then
                        movi @a0, proto.HANDLE_WINDOW
                        a1 = proto.REQUEST_TOGGLE_MAX
                        invoke window.request_state
                    elseif r0 == mtypes.EVENT_MINIMIZE_REQ then
                        movi @a0, proto.HANDLE_WINDOW
                        a1 = proto.REQUEST_MINIMIZE
                        invoke window.request_state
                    elseif r0 == mtypes.EVENT_CHOOSER_NAV then
                        invoke reload_chooser_dir
                    elseif r0 ~= mtypes.EVENT_NONE then
                        invoke dispatch_kahlua_callback
                    end

                elseif kind == proto.EVENT_CLIPBOARD_DATA then
                    lx := bufp
                    lx += proto.Header.SIZE
                    ly := blen
                    ly -= proto.Header.SIZE
                    t0:32 = mem32[bufp + proto.Header.aux]
                    if t0 <u ly then
                        ly := t0
                    end
                    addr @a0, runner
                    a1 := lx
                    a2 := ly
                    invoke rcore.store_clipboard_data

                    addr @a0, runner
                    a0 += rcore.RunnerState.tree
                    a1 := lx
                    a2 := ly
                    invoke milotic.paste_text
                    if r0 ~= mtypes.EVENT_NONE then
                        invoke dispatch_kahlua_callback
                    end

                    addr @a0, runner
                    addr @a1, cb_buf
                    movi @a2, CALLBACK_BUF_CAP
                    invoke rcore.format_clipboard_callback
                    if r0 ~= 0 then
                        a1 := r0
                        addr @a0, cb_buf
                        movi @a2, rcore.KAHLUA_CALLBACK_FUEL
                        invoke eval_kahlua_checked
                    end

                elseif kind == proto.EVENT_FONT_CHANGED then
                    if rxh ~= 0 then
                        a0 := rxh
                        movi @a1, rt.MAGIC_GLYF
                        a2 = 48
                        a3 = 1
                        addr_stack @a4, frame.new_va
                        addr_stack @a5, frame.new_mlen
                        invoke rt.map_ro_vmo_ex
                        if r0 ~= 0 then
                            a2 := r1
                            a1 := r0
                            addr @a0, font_svc
                            addr @t1, runner
                            a3 = mem64[t1 + rcore.RunnerState.font_cache_ptr]
                            movi @a4, rcore.FONT_CACHE_CAP
                            invoke font.init
                            if r0 == font.OK then
                                addr @t0, rstate
                                t1 = 1
                                mem32[t0 + RuntimeState.fonts_ready] = t1:32

                                // Always attach initial Slot 4 bundled pack as fallback
                                a1 = mem64[t0 + RuntimeState.fonts_va]
                                a2 = mem64[t0 + RuntimeState.fonts_map_len]
                                if a1 ~= 0 then
                                    if a2 ~= 0 then
                                        addr @a0, font_svc
                                        invoke font.set_fallback
                                    end
                                end

                                // Unmap & close previous custom font VMO if any, then adopt new mapping
                                addr @t0, rstate
                                a0 = mem64[t0 + RuntimeState.custom_font_vmo]
                                a1 = mem64[t0 + RuntimeState.custom_font_va]
                                a2 = mem64[t0 + RuntimeState.custom_font_mlen]
                                invoke rt.free_vmo

                                addr @t0, rstate
                                mem64[t0 + RuntimeState.custom_font_vmo] = rxh
                                t1 = mem64[stack + frame.new_va]
                                mem64[t0 + RuntimeState.custom_font_va] = t1
                                t1 = mem64[stack + frame.new_mlen]
                                mem64[t0 + RuntimeState.custom_font_mlen] = t1
                                rxh = 0

                                // Mark UI tree dirty for full relayout + repaint & notify Lua on_font_changed()
                                addr @a0, runner
                                invoke rcore.mark_font_dirty

                                addr @t0, rstate
                                t1 = mem64[t0 + RuntimeState.kheap_va]
                                if t1 ~= 0 then
                                    addr @a0, cb_buf
                                    movi @a1, CALLBACK_BUF_CAP
                                    invoke rcore.format_font_changed_callback
                                    if r0 ~= 0 then
                                        a1 := r0
                                        addr @a0, cb_buf
                                        movi @a2, rcore.KAHLUA_CALLBACK_FUEL
                                        invoke eval_kahlua_checked
                                    end
                                end
                            else
                                // Atomic font.init failed: unmap & close new VMO without mutating active font_svc
                                a0 := rxh
                                a1 = mem64[stack + frame.new_va]
                                a2 = mem64[stack + frame.new_mlen]
                                invoke rt.free_vmo
                                rxh = 0
                            end
                        else
                            a0 := rxh
                            a1 = 0
                            a2 = 0
                            invoke rt.free_vmo
                            rxh = 0
                        end
                    end

                elseif kind == proto.EVENT_CLOSE_REQUESTED then
                    movi @a0, proto.HANDLE_WINDOW
                    invoke window.close
                    addr @t0, runner
                    t1 = 1
                    mem32[t0 + rcore.RunnerState.should_exit] = t1:32
                end
            .done:
                if rxh ~= 0 then
                    a0 := rxh
                    a1 = 0
                    a2 = 0
                    invoke rt.free_vmo
                end
            end
            ret
        end

    // drain_settings_channel() — drains queued SHELL_SET_PREFS messages from Slot 7 settings_h,
    // updates runner.live_*, and notifies Lua via on_prefs_changed() (coalesced flush runs per batch).
    align 4
    drain_settings_channel:
        do
            let any_changed @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, rstate
            t1 = mem64[t0 + RuntimeState.settings_h]
            if t1 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, align 16
                any_changed = 0
            .drain:
                addr @t0, rstate
                a0 = mem64[t0 + RuntimeState.settings_h]
                if a0 == 0 then
                    goto .drained
                end
                addr @a1, ev_rx_buf
                movi @a2, ipc.CHAN_MAX_MSG_BYTES
                a3 = 0
                invoke window.receive_event
                t0 = err.ERR_AGAIN
                if r1 == t0 then
                    goto .drained
                end
                if r1 ~= err.OK then
                    // Peer closed or error: close and clear settings_h so port won't spin
                    addr @t0, rstate
                    a1 = mem64[t0 + RuntimeState.settings_h]
                    t1 = 0
                    mem64[t0 + RuntimeState.settings_h] = t1
                    if a1 ~= 0 then
                        a0 = sc.SYS_HANDLE_CLOSE
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                    end
                    goto .drained
                end
                a2 := r0
                addr @a0, runner
                addr @a1, ev_rx_buf
                invoke rcore.apply_live_prefs
                if r0 ~= 0 then
                    any_changed = 1
                end
                goto .drain

            .drained:
                if any_changed ~= 0 then
                    addr @t0, rstate
                    t1 = mem64[t0 + RuntimeState.kheap_va]
                    if t1 ~= 0 then
                        addr @a0, runner
                        addr @a1, cb_buf
                        movi @a2, CALLBACK_BUF_CAP
                        invoke rcore.format_prefs_callback
                        if r0 ~= 0 then
                            a1 := r0
                            addr @a0, cb_buf
                            movi @a2, rcore.KAHLUA_CALLBACK_FUEL
                            invoke eval_kahlua_checked
                        end
                    end
                end
            end
            ret
        end

    // ========================================================================
    // Entry Point
    // ========================================================================

    align 4
    _start:
        do
            let drained @ abi.s0, i @ abi.s1, ev_ptr @ abi.s2, key @ abi.s3, ev_closed @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            // 1. Inspect canonical Slot 7 (HANDLE_EXTRA: system_settings ChannelEnd),
            //    Slot 8 (HANDLE_STORAGE: Storage Protocol v1 ChannelEnd), and
            //    Slot 9 (HANDLE_TELEMETRY: read-only DEV_KIND_TELEMETRY OBJ_DEVICE)
            addr @t0, rstate
            t1 = 0
            mem32[t0 + RuntimeState.extra_kind] = t1:32
            mem64[t0 + RuntimeState.settings_h] = t1
            mem64[t0 + RuntimeState.storage_h] = t1
            mem64[t0 + RuntimeState.app_timer_id] = t1
            mem32[t0 + RuntimeState.has_telemetry] = t1:32

            a0 = sc.SYS_HANDLE_INSPECT
            movi @a1, rcore.HANDLE_EXTRA
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 == err.OK then
                r0 &= 0xFFFF
                addr @t0, rstate
                if r0 == typ.OBJ_CHANNEL_END then
                    movi @t1, rcore.HANDLE_EXTRA
                    mem64[t0 + RuntimeState.settings_h] = t1
                    t1:32 = mem32[t0 + RuntimeState.extra_kind]
                    t1 |= rcore.EXTRA_SETTINGS
                    mem32[t0 + RuntimeState.extra_kind] = t1:32
                end
            end

            a0 = sc.SYS_HANDLE_INSPECT
            movi @a1, rcore.HANDLE_STORAGE
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 == err.OK then
                r0 &= 0xFFFF
                addr @t0, rstate
                if r0 == typ.OBJ_CHANNEL_END then
                    movi @t1, rcore.HANDLE_STORAGE
                    mem64[t0 + RuntimeState.storage_h] = t1
                    t1:32 = mem32[t0 + RuntimeState.extra_kind]
                    t1 |= rcore.EXTRA_STORAGE
                    mem32[t0 + RuntimeState.extra_kind] = t1:32
                end
            end

            a0 = sc.SYS_HANDLE_INSPECT
            movi @a1, rcore.HANDLE_TELEMETRY
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 == err.OK then
                r0 &= 0xFFFF
                if r0 == typ.OBJ_DEVICE then
                    addr @t0, rstate
                    t1 = 1
                    mem32[t0 + RuntimeState.has_telemetry] = t1:32
                end
            end

            // 2. Allocate private 2.5 MiB RW VmObj for Milotic arenas
            movi @a0, rcore.ARENA_TOTAL_BYTES
            invoke rt.alloc_rw_vmo
            if r0 == 0 then
                goto .exit_fail
            end
            addr @t0, rstate
            mem64[t0 + RuntimeState.arena_va] = r0
            mem64[t0 + RuntimeState.arena_vmo_h] = r1

            // 3. Initialize RunnerState with SysPage VA and Extra capability kind
            a1 := r0
            addr @a0, runner
            movi @a2, typ.SYSPAGE_VA
            a3:32 = mem32[t0 + RuntimeState.extra_kind]
            invoke rcore.init

            // 4. Map Slot 4 (HANDLE_FONTS: fonts.glyf) and initialize FontService
            movi @a0, proto.HANDLE_FONTS
            movi @a1, rt.MAGIC_GLYF
            a2 = 32
            a3 = 1
            invoke rt.map_ro_asset_vmo
            if r0 ~= 0 then
                addr @t0, rstate
                mem64[t0 + RuntimeState.fonts_va] = r0
                mem64[t0 + RuntimeState.fonts_map_len] = r1
                a2 := r1
                a1 := r0
                addr @a0, font_svc
                addr @t1, runner
                a3 = mem64[t1 + rcore.RunnerState.font_cache_ptr]
                movi @a4, rcore.FONT_CACHE_CAP
                invoke font.init
                if r0 == 0 then
                    addr @t0, rstate
                    t1 = 1
                    mem32[t0 + RuntimeState.fonts_ready] = t1:32
                end
            end

            // 5. Map Slot 5 (HANDLE_ICONS: icons.vpk / core_icons.vpk)
            movi @a0, proto.HANDLE_ICONS
            movi @a1, rt.MAGIC_VPK2
            a2 = 32
            a3 = 1
            invoke rt.map_ro_asset_vmo
            if r0 ~= 0 then
                addr @t0, rstate
                mem64[t0 + RuntimeState.icons_data_ptr] = r0
                mem64[t0 + RuntimeState.icons_data_len] = r1
            end

            // 6. Inspect Slot 6 (HANDLE_BUNDLE):
            //    - OBJ_CHANNEL_END: real macOS-style `.app/` directory bundle (Storage Protocol v1)
            //    - OBJ_VMOBJ:       legacy flat GRD1 archive bundle (initrd fallback)
            a0 = sc.SYS_HANDLE_INSPECT
            movi @a1, proto.HANDLE_BUNDLE
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .exit_fail
            end
            r0 &= 0xFFFF
            if r0 == typ.OBJ_CHANNEL_END then
                movi @a0, proto.HANDLE_BUNDLE
                invoke load_bundle_dir
                if r0 == 0 then
                    goto .exit_fail
                end
            elseif r0 == typ.OBJ_VMOBJ then
                movi @a0, proto.HANDLE_BUNDLE
                movi @a1, rt.MAGIC_GRD1
                movi @a2, 4096
                a3 = 1
                invoke rt.map_ro_asset_vmo
                if r0 == 0 then
                    goto .exit_fail
                end
                addr @t0, rstate
                mem64[t0 + RuntimeState.bundle_data_ptr] = r0
                mem64[t0 + RuntimeState.bundle_data_len] = r1

                a0 := r0
                a1 := r1
                addr @a2, bfiles
                invoke rcore.load_bundle_files
                if r0 == 0 then
                    goto .exit_fail
                end
            else
                goto .exit_fail
            end

            // 7. Parse view.uiml + embedded system.css + optional style.css
            addr @a0, runner
            addr @a1, bfiles
            addr @a2, sys_css_start
            addr @a3, sys_css_end
            a3 -= a2
            invoke rcore.load_document
            if r0 ~= mtypes.OK then
                goto .exit_fail
            end

            // 8. Allocate private 1 MiB Kahlua heap VmObj & initialize isolated Kahlua 5.5 VM
            movi @a0, rcore.KAHLUA_HEAP_BYTES
            invoke rt.alloc_rw_vmo
            if r0 == 0 then
                goto .exit_fail
            end
            addr @t0, rstate
            mem64[t0 + RuntimeState.kheap_va] = r0
            mem64[t0 + RuntimeState.kheap_vmo_h] = r1

            a1 := r0
            addr @a0, kahlua_vm
            movi @a2, rcore.KAHLUA_HEAP_BYTES
            invoke kvm.kahlua_vm_init
            if r0 ~= 0 then
                goto .exit_fail
            end

            invoke register_kahlua_bindings

            // 9. Evaluate bundle's main.lua (initializes handlers & live initial state)
            addr @t0, bfiles
            a0 = mem64[t0 + rcore.BundleFiles.script_ptr]
            a1 = mem64[t0 + rcore.BundleFiles.script_len]
            if a0 ~= 0 then
                if a1 ~= 0 then
                    movi @a2, rcore.KAHLUA_INIT_FUEL
                    invoke eval_kahlua_checked
                end
            end

            // 10. Create single Port (cap 16) and bind Slot 3 (HANDLE_WINDOW)
            a0 = sc.SYS_PORT_CREATE
            movi @a1, proto.HANDLE_SELF_JOB
            a2 = 16
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .exit_fail
            end
            addr @t0, rstate
            mem64[t0 + RuntimeState.port_h] = r0

            a1 := r0
            a0 = sc.SYS_PORT_BIND
            movi @a2, proto.HANDLE_WINDOW
            a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
            a4 = KEY_WINDOW
            a5 = 0
            invoke usys.u_syscall5

            // Bind optional Slot 7 system_settings channel (KEY_SETTINGS) and drain any initial SHELL_SET_PREFS
            addr @t0, rstate
            a2 = mem64[t0 + RuntimeState.settings_h]
            if a2 ~= 0 then
                a1 = mem64[t0 + RuntimeState.port_h]
                a0 = sc.SYS_PORT_BIND
                a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                a4 = KEY_SETTINGS
                a5 = 0
                invoke usys.u_syscall5
                invoke drain_settings_channel
            end

            // 11. Build OpenRequest from <window> + app.toml and open CSD window
            addr @a0, runner
            addr @a1, bfiles
            addr @a2, open_req
            invoke rcore.build_open_request

            movi @a0, proto.HANDLE_WINDOW
            addr @a1, open_req
            invoke window.open

            // Arm optional app interval timer if main.lua requested ui_set_interval during init
            invoke arm_app_timer_if_needed

            // 12. Single-Port Event Loop (0% Idle CPU)
        .wait_loop:
            addr @t0, runner
            t1:32 = mem32[t0 + rcore.RunnerState.should_exit]
            if t1:32 ~= 0 then
                goto .exit_ok
            end
            invoke arm_app_timer_if_needed
            invoke arm_anim_timer_if_needed

            a0 = sc.SYS_PORT_WAIT
            addr @t0, rstate
            a1 = mem64[t0 + RuntimeState.port_h]
            addr @a2, port_evs
            a3 = 8
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .wait_loop
            end

            drained := r0
            i = 0
            while i <u drained do
                ev_ptr := i
                ev_ptr <<= 6                    // * 64 (ipc.PortEvent.SIZE)
                addr @t0, port_evs
                ev_ptr += t0
                key = mem64[ev_ptr + ipc.PortEvent.user_key]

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

                if key == KEY_WINDOW then
                .drain_win:
                    movi @a0, proto.HANDLE_WINDOW
                    addr @a1, ev_rx_buf
                    movi @a2, ipc.CHAN_MAX_MSG_BYTES
                    addr @a3, rx_handle
                    invoke window.receive_event
                    t0 = err.ERR_AGAIN
                    if r1 == t0 then
                        goto .win_drained
                    end
                    if r1 ~= err.OK then
                        goto .exit_ok
                    end
                    a1 := r0
                    addr @a0, ev_rx_buf
                    addr @t0, rx_handle
                    a2 = mem64[t0]
                    invoke handle_porygon_event
                    addr @t0, runner
                    t1:32 = mem32[t0 + rcore.RunnerState.should_exit]
                    if t1:32 ~= 0 then
                        goto .exit_ok
                    end
                    goto .drain_win
                .win_drained:
                    if ev_closed ~= 0 then
                        goto .exit_ok
                    end
                elseif key == KEY_TOAST_TIMER then
                    a0 = mem64[ev_ptr + ipc.PortEvent.req_id]
                    addr @t0, rstate
                    t1 = mem64[t0 + RuntimeState.toast_timer_id]
                    if t1 ~= 0 then
                        if a0 == t1 then
                            t1 = 0
                            mem64[t0 + RuntimeState.toast_timer_id] = t1
                            invoke usys.u_clock_monotonic
                            addr @t0, runner
                            mem64[t0 + rcore.RunnerState.tree + mtypes.Tree.clock_ns] = r0
                            addr @a0, runner
                            invoke rcore.dismiss_toast
                        end
                    end
                elseif key == KEY_ANIM_TIMER then
                    a0 = mem64[ev_ptr + ipc.PortEvent.req_id]
                    addr @t0, rstate
                    t1 = mem64[t0 + RuntimeState.anim_timer_id]
                    if t1 ~= 0 then
                        if a0 == t1 then
                            t1 = 0
                            mem32[t0 + RuntimeState.anim_timer_armed] = t1:32
                            mem64[t0 + RuntimeState.anim_timer_id] = t1
                            mem32[t0 + RuntimeState.anim_timer_is_long] = t1:32
                            mem64[t0 + RuntimeState.anim_timer_deadline] = t1
                            invoke usys.u_clock_monotonic
                            a1 := r0
                            addr @a0, runner
                            invoke rcore.tick_animations
                        end
                    end
                elseif key == KEY_APP_TIMER then
                    a0 = mem64[ev_ptr + ipc.PortEvent.req_id]
                    addr @t0, rstate
                    t1 = mem64[t0 + RuntimeState.app_timer_id]
                    if t1 ~= 0 then
                        if a0 == t1 then
                            t1 = 0
                            mem64[t0 + RuntimeState.app_timer_id] = t1
                            invoke usys.u_clock_monotonic
                            addr @t0, runner
                            mem64[t0 + rcore.RunnerState.tree + mtypes.Tree.clock_ns] = r0
                            addr @t0, rstate
                            t1 = mem64[t0 + RuntimeState.kheap_va]
                            if t1 ~= 0 then
                                addr @a0, runner
                                addr @a1, cb_buf
                                movi @a2, CALLBACK_BUF_CAP
                                invoke rcore.format_interval_callback
                                if r0 ~= 0 then
                                    a1 := r0
                                    addr @a0, cb_buf
                                    movi @a2, rcore.KAHLUA_CALLBACK_FUEL
                                    invoke eval_kahlua_checked
                                end
                            end
                            addr @t0, runner
                            t1:32 = mem32[t0 + rcore.RunnerState.interval_ms]
                            if t1:32 ~= 0 then
                                t1:32 = mem32[t0 + rcore.RunnerState.interval_dirty]
                                if t1:32 == 0 then
                                    t1 = 1
                                    mem32[t0 + rcore.RunnerState.interval_dirty] = t1:32
                                end
                            end
                            invoke arm_app_timer_if_needed
                        end
                    end
                elseif key == KEY_SETTINGS then
                    invoke drain_settings_channel
                    if ev_closed ~= 0 then
                        addr @t0, rstate
                        a1 = mem64[t0 + RuntimeState.settings_h]
                        if a1 ~= 0 then
                            t1 = 0
                            mem64[t0 + RuntimeState.settings_h] = t1
                            a0 = sc.SYS_HANDLE_CLOSE
                            a2 = 0
                            a3 = 0
                            a4 = 0
                            a5 = 0
                            invoke usys.u_syscall5
                        end
                    end
                end
                i += 1
            end
            addr @t0, runner
            t1:32 = mem32[t0 + rcore.RunnerState.should_exit]
            if t1:32 == 0 then
                invoke sync_cursor_if_changed
                invoke flush_ui_updates
            end
            goto .wait_loop

        .exit_ok:
            // Cleanly close window & release backing VMOs
            movi @a0, proto.HANDLE_WINDOW
            invoke window.close

            addr @t0, rstate
            a0 = mem64[t0 + RuntimeState.pool + rt.SurfacePool.vmo_h]
            a1 = mem64[t0 + RuntimeState.pool + rt.SurfacePool.vmo_va]
            a2 = mem64[t0 + RuntimeState.pool + rt.SurfacePool.vmo_bytes]
            invoke rt.free_vmo

            addr @a0, rstate
            invoke rt.retire_old_pool

            addr @t0, rstate
            a0 = mem64[t0 + RuntimeState.media_vmo_h]
            a1 = mem64[t0 + RuntimeState.media_va]
            movi @a2, rcore.MEDIA_VMO_BYTES
            invoke rt.free_vmo

            addr @t0, rstate
            a0 = mem64[t0 + RuntimeState.custom_font_vmo]
            a1 = mem64[t0 + RuntimeState.custom_font_va]
            a2 = mem64[t0 + RuntimeState.custom_font_mlen]
            invoke rt.free_vmo

            a0 = sc.SYS_PROC_EXIT
            a1 = 0
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5

        .exit_fail:
            a0 = sc.SYS_PROC_EXIT
            a1 = 1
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

    // ---- Shared Library Code Emits (Zero Duplication) ----
    emit usys.text
    emit mem.text
    emit str.text
    emit toml.text
    emit grd1.text
    emit storage.text
    emit deflate.text
    emit codec.text
    emit png.text
    emit qoi.text
    emit blit.text
    emit math.text
    emit color.text
    emit motion.text
    emit surf.text
    emit effects.text
    emit font.text
    emit vec.text
    emit jpeg.text
    emit window.text
    emit rt.text
    emit mtypes.text
    emit muiml.text
    emit mcss.text
    emit mlay.text
    emit mren.text
    emit milotic.text
    emit rcore.text
    emit klua.text
end
