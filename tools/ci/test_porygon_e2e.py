#!/usr/bin/env python3
"""Live QEMU VirtIO-GPU E2E verification harness for Porygon (Phase 2B).

Boots a temporary GRD1 initrd containing:
  - A minimal temporary PID-1 test launcher (`overseer.exe` in tempdir)
  - `porygon.exe` (pure-CSD bare-metal compositor & WM)
  - `porygon_smoke_client.exe` (standalone zero-ambient-capability CSD client)
  - `default_light.png`, `default_dark.png`, `core_icons.vpk`

Drives live QMP VirtIO-Tablet + VirtIO-Keyboard events, ShellControl commands,
and QMP `screendump` PPM pixel checks to verify:
  1. Display bring-up (1024x768), real PNG wallpaper decode, VEX v1 vector cursor,
     and initial CSD smoke window rendering.
  2. Partial inline DamageRect update on clicking the content tile.
  3. Bogus-serial `MSG_BEGIN_MOVE(0xDEAD)` rejection without moving the window.
  4. Serial-validated `MSG_BEGIN_MOVE` smooth HeaderBar drag move + dirty restore.
  5. Anchored left-edge `MSG_BEGIN_RESIZE(EDGE_LEFT)` widening window with right edge pinned.
  6. Maximize / Restore toggling `has_maximized` cleanly.
  7. Live Retina scale transitions (1.0x -> 1.5x -> 2.0x -> 1.0x) and Light -> Dark
     theme switch broadcasting `EVENT_CONFIGURED` and reallocating backing pools cleanly.
  8. `Super+S` Multitasking View toggle rendering scaled live thumbnail + workspace pills.
  9. Clean window close (`SHELL_CLOSE_WINDOW` -> `MSG_CLOSE`) freeing client VMOs & clean exit.
"""

from __future__ import annotations

import argparse
import json
import os
import select
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from host_env import (
    default_guest_arch,
    find_kyogre,
    normalize_arch,
    qemu_accel_cpu_flags,
    qemu_cmd,
    temp_root,
)

ROOT = Path(__file__).resolve().parents[2]
KYOGRE = find_kyogre()
PACK_TOOL = ROOT / "build" / "pack-tool"
WP_LIGHT = ROOT / "assets" / "emerald" / "wallpapers" / "default_light.png"
WP_DARK = ROOT / "assets" / "emerald" / "wallpapers" / "default_dark.png"
CORE_ICONS = ROOT / "assets" / "emerald" / "icons" / "core_icons.vpk"
ICONS_VPK = ROOT / "assets" / "emerald" / "icons" / "icons.vpk"

SCREEN_W = 1024
SCREEN_H = 768


def resolve_arches(raw: str) -> list[str]:
    tok = raw.strip().lower()
    if tok == "both":
        return ["x86_64", "aarch64"]
    if tok == "auto":
        return [default_guest_arch()]
    norm = normalize_arch(tok)
    assert norm is not None
    return [norm]

# Minimal temporary PID-1 test launcher for live Porygon E2E verification.
# Opens DEV_KIND_DISPLAY + DEV_KIND_INPUT, spawns porygon.exe + porygon_smoke_client.exe
# (zero ambient capabilities on client!), forwards ShellControl window-list beacons to
# serial, and translates 1-byte serial test commands into privileged ShellControl messages.
LAUNCHER_ASM = r"""
import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/sys_types.asm" as st
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "user/lib/system_calls.asm" as usys
import "user/lib/gfx/math.asm" as math
import "user/lib/emerald/protocol.asm" as proto

if_arch x86
    bits 64
end

export _start

H_SELF_PROC  = (1 << 16) | 0
H_SELF_SPACE = (1 << 16) | 1
H_ROOT_JOB   = (1 << 16) | 2
H_CONSOLE    = (1 << 16) | 4
H_INITRD     = (1 << 16) | 5

region rodata, alloc, align=8
    str_porygon:   byte "porygon.exe", 0
    str_smoke:     byte "porygon_smoke_client.exe", 0
    str_boot:      byte "[launcher] starting porygon e2e\n", 0
    str_spawned:   byte "[launcher] spawned porygon + smoke client\n", 0
    str_fail:      byte "[launcher] FAIL\n", 0
    str_wl_pfx:    byte "[WINLIST] count=", 0
    str_ws:        byte " ws=", 0
    str_slash:     byte "/", 0
    str_max:       byte " max=", 0
    str_ov:        byte " ov=", 0
    str_theme:     byte " theme=", 0
    str_acc:       byte " acc=", 0
    str_scale:     byte " scale=", 0
    str_title:     byte " title=", 0
    str_dmenu:     byte "[SHELL] desktop_menu aux=", 0
    str_dshort:    byte "[SHELL] dock_shortcut idx=", 0
    str_nl:        byte "\n", 0
end

region bss, write, nobits, align=16
    initrd_va:     reserve u64
    initrd_bytes:  reserve u64
    port_h:        reserve u64
    disp_h:        reserve u64
    in_h:          reserve u64
    shell_host_h:  reserve u64
    shell_pory_h:  reserve u64
    cli_host_h:    reserve u64
    cli_app_h:     reserve u64
    pory_img_h:    reserve u64
    smoke_img_h:   reserve u64
    assets_vmo_h:  reserve u64
    pory_job_h:    reserve u64
    smoke_job_h:   reserve u64
    ends_buf:      reserve u64[2]
    quota_buf:     reserve u8[st.JobQuotaDesc.SIZE]
    desc_buf:      reserve u8[st.ProcSpawnDesc.SIZE]
    grants_buf:    reserve u8[8 * st.HandleGrant.SIZE]
    chan_desc:     reserve u8[ipc.ChanMsgDesc.SIZE]
    chan_grant:    reserve u8[st.HandleGrant.SIZE]
    ev_buf:        reserve u8[8 * ipc.PortEvent.SIZE]
    msg_buf:       reserve u8[ipc.CHAN_MAX_MSG_BYTES]
    tx_buf:        reserve u8[64]
    cmd_buf:       reserve u8[32]
end

region text, exec, align=16

    align 4
    write_bytes:
        do
            let p @ abi.s0, n @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            if a1 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, align 16
                p := a0
                n := a1
                a0 = sc.SYS_STREAM_WRITE
                movi @a1, H_CONSOLE
                a2 := p
                a3 := n
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    align 4
    write_cstr:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0
            a1 = 0
            while a1 <u 256 do
                t0 = mem8[a0 + a1]
                if t0 == 0 then
                    break
                end
                a1 += 1
            end
            frame save abi.lr, align 16
                invoke write_bytes
            end
            ret
        end

    align 4
    write_u64:
        do
            let v @ abi.s0, idx @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, locals(dig: u8[32]), align 16
                v := a0
                idx = 31
                if v == 0 then
                    addr_stack @t0, frame.dig
                    t1 = '0'
                    mem8[t0 + idx] = t1
                    idx -= 1
                else
                    while v ~= 0 do
                        a0 := v
                        a1 = 10
                        invoke math.divide_unsigned_64
                        t0 := r0
                        t1 = 10
                        t0 *= t1
                        t1 := v
                        t1 -= t0
                        t1 += '0'
                        addr_stack @t0, frame.dig
                        mem8[t0 + idx] = t1
                        idx -= 1
                        v := r0
                    end
                end
                idx += 1
                addr_stack @a0, frame.dig
                a0 += idx
                a1 = 32
                a1 -= idx
                invoke write_bytes
            end
            ret
        end

    // load_initrd_gex(name_cstr) -> sealed_exec_vmo_h (0 on fail)
    align 4
    load_initrd_gex:
        do
            let nm @ abi.s0, iva @ abi.s1, doff @ abi.s2, dsz @ abi.s3, psz @ abi.s4, vh @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(dst_va: u64), align 16
                nm := a0
                vh = 0
                addr @t0, initrd_va
                iva = mem64[t0]
                if iva == 0 then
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
                    dsz = mem64[iva + st.Grd1Header.total_bytes]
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
                    a4 := dsz
                    a5 = mm.VM_PROT_READ
                    invoke usys.u_sys_vm_map
                    if r1 ~= err.OK then
                        goto .done
                    end
                    iva := r0
                    addr @t0, initrd_va
                    mem64[t0] = iva
                    addr @t0, initrd_bytes
                    mem64[t0] = dsz
                end

                a0:32 = mem32[iva + st.Grd1Header.entry_count]
                a1 = 0
                while a1 <u a0 do
                    a2 := a1
                    t0 = st.Grd1Entry.SIZE
                    a2 *= t0
                    a2 += st.Grd1Header.SIZE
                    a2 += iva
                    a3 = 0
                    while a3 <u 32 do
                        t0 = mem8[a2 + a3]
                        t1 = mem8[nm + a3]
                        if t0 ~= t1 then
                            goto .next_e
                        end
                        if t0 == 0 then
                            doff = mem64[a2 + st.Grd1Entry.data_off]
                            dsz = mem64[a2 + st.Grd1Entry.data_size]
                            goto .found
                        end
                        a3 += 1
                    end
                .next_e:
                    a1 += 1
                end
                goto .done

            .found:
                psz := dsz
                psz += 4095
                movi @t0, typ.PAGE_MASK
                psz &= t0
                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_ROOT_JOB
                a2 := psz
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                vh := r0

                movi @a0, H_SELF_SPACE
                a1 = 0
                a2 := vh
                a3 = 0
                a4 := psz
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    vh = 0
                    goto .done
                end
                mem64[stack + frame.dst_va] = r0

                a0 := r0
                a1 := iva
                a1 += doff
                a2 = 0
                while a2 <u dsz do
                    t0 = mem8[a1 + a2]
                    mem8[a0 + a2] = t0
                    a2 += 1
                end

                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_SELF_SPACE
                a2 = mem64[stack + frame.dst_va]
                a3 := psz
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5

                a0 = sc.SYS_VMOBJ_SEAL_EXEC
                a1 := vh
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    vh = 0
                end
            .done:
                r0 := vh
            end
            ret
        end

    // send_shell_msg(bytes_ptr, bytes_len, opt_move_handle)
    align 4
    send_shell_msg:
        do
            let bptr @ abi.s0, blen @ abi.s1, mh @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                bptr := a0
                blen := a1
                mh := a2
                addr @t0, chan_desc
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = bptr
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = blen:32
                if mh ~= 0 then
                    addr @a0, chan_grant
                    mem64[a0 + st.HandleGrant.src_handle] = mh
                    t1 = 0
                    mem32[a0 + st.HandleGrant.dst_slot] = t1:32
                    movi @t1, typ.RIGHT_ALL
                    mem32[a0 + st.HandleGrant.rights_mask] = t1:32
                    t1 = st.GRANT_MOVE
                    mem32[a0 + st.HandleGrant.flags] = t1:32
                    t1 = 0
                    mem32[a0 + st.HandleGrant.pad] = t1:32
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = a0
                    t1 = 1
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                else
                    t1 = 0
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                end
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_SEND
                addr @t1, shell_host_h
                a1 = mem64[t1]
                a2 := t0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    align 4
    send_shell_hdr:
        do
            let kind @ abi.s0, aux @ abi.s1, mh @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                kind := a0
                aux := a1
                mh := a2
                addr @t0, tx_buf
                mem16[t0 + proto.Header.kind] = kind
                t1 = 0
                mem16[t0 + proto.Header.flags] = t1
                t1 = proto.Header.SIZE
                mem32[t0 + proto.Header.size] = t1:32
                t1 = 0
                mem32[t0 + proto.Header.serial] = t1:32
                mem32[t0 + proto.Header.aux] = aux:32
                a0 := t0
                a1 = proto.Header.SIZE
                a2 := mh
                invoke send_shell_msg
            end
            ret
        end

    align 4
    send_appearance:
        do
            let th @ abi.s0, ac @ abi.s1, scq @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                th := a0
                ac := a1
                scq := a2
                addr @t0, tx_buf
                t1 = proto.SHELL_SET_APPEARANCE
                mem16[t0 + proto.Header.kind] = t1
                t1 = 0
                mem16[t0 + proto.Header.flags] = t1
                t1 = proto.AppearanceRequest.SIZE
                mem32[t0 + proto.Header.size] = t1:32
                t1 = 0
                mem32[t0 + proto.Header.serial] = t1:32
                mem32[t0 + proto.Header.aux] = t1:32
                mem32[t0 + proto.AppearanceRequest.theme] = th:32
                mem32[t0 + proto.AppearanceRequest.accent] = ac:32
                mem32[t0 + proto.AppearanceRequest.scale_q16] = scq:32
                a0 := t0
                a1 = proto.AppearanceRequest.SIZE
                a2 = 0
                invoke send_shell_msg
            end
            ret
        end

    align 4
    send_prefs:
        do
            let nl @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                nl := a0
                addr @t0, tx_buf
                t1 = proto.SHELL_SET_PREFS
                mem16[t0 + proto.Header.kind] = t1
                t1 = 0
                mem16[t0 + proto.Header.flags] = t1
                t1 = proto.PrefsRequest.SIZE
                mem32[t0 + proto.Header.size] = t1:32
                t1 = 0
                mem32[t0 + proto.Header.serial] = t1:32
                mem32[t0 + proto.Header.aux] = t1:32
                mem32[t0 + proto.PrefsRequest.night_light] = nl:32
                movi @t1, 0xFFFFFFFF
                mem32[t0 + proto.PrefsRequest.hot_corners] = t1:32
                mem32[t0 + proto.PrefsRequest.dock_intellihide] = t1:32
                mem32[t0 + proto.PrefsRequest.onboarding_done] = t1:32
                mem32[t0 + proto.PrefsRequest.clock_24h] = t1:32
                mem32[t0 + proto.PrefsRequest.dnd_enabled] = t1:32
                mem32[t0 + proto.PrefsRequest.dock_icon_size] = t1:32
                mem32[t0 + proto.PrefsRequest.text_scale] = t1:32
                mem32[t0 + proto.PrefsRequest.natural_scroll] = t1:32
                mem32[t0 + proto.PrefsRequest.reduce_motion] = t1:32
                a0 := t0
                a1 = proto.PrefsRequest.SIZE
                a2 = 0
                invoke send_shell_msg
            end
            ret
        end

    align 4
    drain_shell_replies:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
            .lp:
                addr @t0, chan_desc
                addr @a0, msg_buf
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = a0
                movi @a0, ipc.CHAN_MAX_MSG_BYTES
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = a0:32
                a0 = 0
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = a0
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = a0:32
                mem32[t0 + ipc.ChanMsgDesc.flags] = a0:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = a0:32

                a0 = sc.SYS_CHAN_RECV
                addr @t1, shell_host_h
                a1 = mem64[t1]
                a2 := t0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                movi @t0, 0xFFFFFFFF
                r0 &= t0
                if r0 <u proto.Header.SIZE then
                    goto .lp
                end
                addr @t0, msg_buf
                t1 = mem16[t0 + proto.Header.kind]
                if t1 == proto.SHELL_DESKTOP_MENU then
                    addr @a0, str_dmenu
                    invoke write_cstr
                    addr @t0, msg_buf
                    a0:32 = mem32[t0 + proto.Header.aux]
                    invoke write_u64
                    addr @a0, str_nl
                    invoke write_cstr
                    goto .lp
                elseif t1 == proto.SHELL_DOCK_SHORTCUT then
                    addr @a0, str_dshort
                    invoke write_cstr
                    addr @t0, msg_buf
                    a0:32 = mem32[t0 + proto.Header.aux]
                    invoke write_u64
                    addr @a0, str_nl
                    invoke write_cstr
                    goto .lp
                elseif t1 ~= proto.SHELL_WINDOW_LIST then
                    goto .lp
                end
                if r0 <u proto.WindowListHeader.SIZE then
                    goto .lp
                end

                addr @a0, str_wl_pfx
                invoke write_cstr
                addr @t0, msg_buf
                a0:32 = mem32[t0 + proto.WindowListHeader.window_count]
                invoke write_u64

                addr @a0, str_ws
                invoke write_cstr
                addr @t0, msg_buf
                a0:32 = mem32[t0 + proto.WindowListHeader.active_workspace]
                invoke write_u64
                addr @a0, str_slash
                invoke write_cstr
                addr @t0, msg_buf
                a0:32 = mem32[t0 + proto.WindowListHeader.workspace_count]
                invoke write_u64

                addr @a0, str_max
                invoke write_cstr
                addr @t0, msg_buf
                a0:32 = mem32[t0 + proto.WindowListHeader.has_maximized]
                invoke write_u64

                addr @a0, str_ov
                invoke write_cstr
                addr @t0, msg_buf
                a0:32 = mem32[t0 + proto.WindowListHeader.overview_active]
                invoke write_u64

                addr @a0, str_theme
                invoke write_cstr
                addr @t0, msg_buf
                a0:32 = mem32[t0 + proto.WindowListHeader.theme]
                invoke write_u64

                addr @a0, str_acc
                invoke write_cstr
                addr @t0, msg_buf
                a0:32 = mem32[t0 + proto.WindowListHeader.accent]
                invoke write_u64

                addr @a0, str_scale
                invoke write_cstr
                addr @t0, msg_buf
                a0:32 = mem32[t0 + proto.WindowListHeader.scale_q16]
                invoke write_u64

                addr @t0, msg_buf
                t1:32 = mem32[t0 + proto.WindowListHeader.window_count]
                if t1 ~= 0 then
                    addr @a0, str_title
                    invoke write_cstr
                    addr @t0, msg_buf
                    t0 += proto.WindowListHeader.SIZE
                    a0 := t0
                    a0 += proto.WindowSummary.title
                    a1 = mem16[t0 + proto.WindowSummary.title_len]
                    invoke write_bytes
                end

                addr @a0, str_nl
                invoke write_cstr
                goto .lp
            .done:
            end
            ret
        end

    align 4
    _start:
        do
            let i @ abi.s0, n @ abi.s1, evp @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            addr @a0, str_boot
            invoke write_cstr

            // 1. Load porygon.exe & porygon_smoke_client.exe from GRD1 initrd
            addr @a0, str_porygon
            invoke load_initrd_gex
            if r0 == 0 then
                goto .fail
            end
            addr @t0, pory_img_h
            mem64[t0] = r0

            addr @a0, str_smoke
            invoke load_initrd_gex
            if r0 == 0 then
                goto .fail
            end
            addr @t0, smoke_img_h
            mem64[t0] = r0

            // 1b. Copy GRD1 pack into a transferable VmObj for Porygon Slot 6 (HANDLE_ASSETS)
            addr @t0, initrd_bytes
            a2 = mem64[t0]
            a0 = sc.SYS_VMOBJ_CREATE
            movi @a1, H_ROOT_JOB
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .fail
            end
            addr @t0, assets_vmo_h
            mem64[t0] = r0

            a2 := r0
            movi @a0, H_SELF_SPACE
            a1 = 0
            a3 = 0
            addr @t0, initrd_bytes
            a4 = mem64[t0]
            a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
            invoke usys.u_sys_vm_map
            if r1 ~= err.OK then
                goto .fail
            end
            a0 := r0                        // dst_va
            addr @t0, initrd_va
            a1 = mem64[t0]
            addr @t0, initrd_bytes
            a2 = mem64[t0]
            a3 = 0
            while a3 <u a2 do
                t0 = mem64[a1 + a3]
                mem64[a0 + a3] = t0
                a3 += 8
            end
            a2 := a0
            a0 = sc.SYS_VM_UNMAP
            movi @a1, H_SELF_SPACE
            addr @t0, initrd_bytes
            a3 = mem64[t0]
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5

            // 2. Open DEV_KIND_DISPLAY & DEV_KIND_INPUT
            a0 = sc.SYS_DEV_OPEN
            a1 = devt.DEV_KIND_DISPLAY
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .fail
            end
            addr @t0, disp_h
            mem64[t0] = r0

            a0 = sc.SYS_DEV_OPEN
            a1 = devt.DEV_KIND_INPUT
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .fail
            end
            addr @t0, in_h
            mem64[t0] = r0

            // 3. Create ShellControl & Client channels
            a0 = sc.SYS_CHAN_CREATE
            movi @a1, H_ROOT_JOB
            a2 = 64
            a3 = 0
            addr @a4, ends_buf
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .fail
            end
            addr @t0, ends_buf
            a0 = mem64[t0 + 0]
            a1 = mem64[t0 + 8]
            addr @t1, shell_host_h
            mem64[t1] = a0
            addr @t1, shell_pory_h
            mem64[t1] = a1

            a0 = sc.SYS_CHAN_CREATE
            movi @a1, H_ROOT_JOB
            a2 = 64
            a3 = 0
            addr @a4, ends_buf
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .fail
            end
            addr @t0, ends_buf
            a0 = mem64[t0 + 0]
            a1 = mem64[t0 + 8]
            addr @t1, cli_host_h
            mem64[t1] = a0
            addr @t1, cli_app_h
            mem64[t1] = a1

            // 4. Create 96 MiB Job for Porygon & spawn with Slots 3..7
            a0 = sc.SYS_JOB_CREATE
            movi @a1, H_ROOT_JOB
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .fail
            end
            addr @t0, pory_job_h
            mem64[t0] = r0

            addr @t0, quota_buf
            movi @t1, 100663296             // 96 MiB
            mem64[t0 + st.JobQuotaDesc.mem_limit] = t1
            t1 = 100
            mem32[t0 + st.JobQuotaDesc.cpu_weight] = t1:32
            t1 = 128
            mem32[t0 + st.JobQuotaDesc.max_handles] = t1:32
            t1 = 0
            mem64[t0 + st.JobQuotaDesc.cpu_mask] = t1
            mem64[t0 + st.JobQuotaDesc.flags] = t1
            a0 = sc.SYS_JOB_SET_QUOTA
            addr @t1, pory_job_h
            a1 = mem64[t1]
            a2 := t0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5

            // Grants: Slot 3=disp, Slot 4=input, Slot 5=shell_pory, Slot 6=H_INITRD (RO), Slot 7=H_CONSOLE
            addr @t0, grants_buf
            addr @a0, disp_h
            t1 = mem64[a0]
            mem64[t0 + st.HandleGrant.src_handle] = t1
            t1 = 3
            mem32[t0 + st.HandleGrant.dst_slot] = t1:32
            movi @t1, typ.RIGHT_ALL
            mem32[t0 + st.HandleGrant.rights_mask] = t1:32
            t1 = st.GRANT_MOVE
            mem32[t0 + st.HandleGrant.flags] = t1:32
            t1 = 0
            mem32[t0 + st.HandleGrant.pad] = t1:32

            t0 += st.HandleGrant.SIZE
            addr @a0, in_h
            t1 = mem64[a0]
            mem64[t0 + st.HandleGrant.src_handle] = t1
            t1 = 4
            mem32[t0 + st.HandleGrant.dst_slot] = t1:32
            movi @t1, typ.RIGHT_ALL
            mem32[t0 + st.HandleGrant.rights_mask] = t1:32
            t1 = st.GRANT_MOVE
            mem32[t0 + st.HandleGrant.flags] = t1:32
            t1 = 0
            mem32[t0 + st.HandleGrant.pad] = t1:32

            t0 += st.HandleGrant.SIZE
            addr @a0, shell_pory_h
            t1 = mem64[a0]
            mem64[t0 + st.HandleGrant.src_handle] = t1
            t1 = 5
            mem32[t0 + st.HandleGrant.dst_slot] = t1:32
            movi @t1, typ.RIGHT_ALL
            mem32[t0 + st.HandleGrant.rights_mask] = t1:32
            t1 = st.GRANT_MOVE
            mem32[t0 + st.HandleGrant.flags] = t1:32
            t1 = 0
            mem32[t0 + st.HandleGrant.pad] = t1:32

            t0 += st.HandleGrant.SIZE
            addr @a0, assets_vmo_h
            t1 = mem64[a0]
            mem64[t0 + st.HandleGrant.src_handle] = t1
            t1 = 6
            mem32[t0 + st.HandleGrant.dst_slot] = t1:32
            movi @t1, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT
            mem32[t0 + st.HandleGrant.rights_mask] = t1:32
            t1 = st.GRANT_MOVE
            mem32[t0 + st.HandleGrant.flags] = t1:32
            t1 = 0
            mem32[t0 + st.HandleGrant.pad] = t1:32

            t0 += st.HandleGrant.SIZE
            movi @t1, H_CONSOLE
            mem64[t0 + st.HandleGrant.src_handle] = t1
            t1 = 7
            mem32[t0 + st.HandleGrant.dst_slot] = t1:32
            movi @t1, typ.RIGHT_WRITE | typ.RIGHT_INSPECT
            mem32[t0 + st.HandleGrant.rights_mask] = t1:32
            t1 = 0
            mem32[t0 + st.HandleGrant.flags] = t1:32
            mem32[t0 + st.HandleGrant.pad] = t1:32

            addr @t0, desc_buf
            addr @t1, grants_buf
            mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
            t1 = 5
            mem32[t0 + st.ProcSpawnDesc.grants_len] = t1:32
            t1 = 0
            mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
            mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
            movi @t1, 65536
            mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1
            t1 = 0
            mem64[t0 + st.ProcSpawnDesc.bootstrap_vmo] = t1
            mem64[t0 + st.ProcSpawnDesc.exception_port] = t1
            mem64[t0 + st.ProcSpawnDesc.name_ptr] = t1
            mem32[t0 + st.ProcSpawnDesc.name_len] = t1:32
            mem32[t0 + st.ProcSpawnDesc.pad] = t1:32

            a0 = sc.SYS_PROC_SPAWN
            addr @t1, pory_job_h
            a1 = mem64[t1]
            addr @t1, pory_img_h
            a2 = mem64[t1]
            a3 := t0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .fail
            end

            // 5. Register smoke client channel with Porygon via SHELL_ADD_CLIENT
            a0 = proto.SHELL_ADD_CLIENT
            a1 = 0
            addr @t0, cli_host_h
            a2 = mem64[t0]
            invoke send_shell_hdr

            // 6. Spawn porygon_smoke_client.exe in isolated 32 MiB Job with ONLY Slot 3 (HANDLE_WINDOW)!
            a0 = sc.SYS_JOB_CREATE
            movi @a1, H_ROOT_JOB
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .fail
            end
            addr @t0, smoke_job_h
            mem64[t0] = r0

            addr @t0, quota_buf
            movi @t1, 33554432              // 32 MiB
            mem64[t0 + st.JobQuotaDesc.mem_limit] = t1
            t1 = 100
            mem32[t0 + st.JobQuotaDesc.cpu_weight] = t1:32
            t1 = 64
            mem32[t0 + st.JobQuotaDesc.max_handles] = t1:32
            t1 = 0
            mem64[t0 + st.JobQuotaDesc.cpu_mask] = t1
            mem64[t0 + st.JobQuotaDesc.flags] = t1
            a0 = sc.SYS_JOB_SET_QUOTA
            addr @t1, smoke_job_h
            a1 = mem64[t1]
            a2 := t0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5

            addr @t0, grants_buf
            addr @a0, cli_app_h
            t1 = mem64[a0]
            mem64[t0 + st.HandleGrant.src_handle] = t1
            t1 = 3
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
            t1 = 1
            mem32[t0 + st.ProcSpawnDesc.grants_len] = t1:32
            t1 = 0
            mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
            mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
            movi @t1, 32768
            mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1
            t1 = 0
            mem64[t0 + st.ProcSpawnDesc.bootstrap_vmo] = t1
            mem64[t0 + st.ProcSpawnDesc.exception_port] = t1
            mem64[t0 + st.ProcSpawnDesc.name_ptr] = t1
            mem32[t0 + st.ProcSpawnDesc.name_len] = t1:32
            mem32[t0 + st.ProcSpawnDesc.pad] = t1:32

            a0 = sc.SYS_PROC_SPAWN
            addr @t1, smoke_job_h
            a1 = mem64[t1]
            addr @t1, smoke_img_h
            a2 = mem64[t1]
            a3 := t0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .fail
            end

            addr @a0, str_spawned
            invoke write_cstr

            // 7. Create Port & bind shell_host_h (key=1) + H_CONSOLE (key=2)
            a0 = sc.SYS_PORT_CREATE
            movi @a1, H_ROOT_JOB
            a2 = 16
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            addr @t0, port_h
            mem64[t0] = r0

            a1 := r0
            a0 = sc.SYS_PORT_BIND
            addr @t0, shell_host_h
            a2 = mem64[t0]
            a3 = ipc.SIG_READABLE
            a4 = 1
            a5 = 0
            invoke usys.u_syscall5

            a0 = sc.SYS_PORT_BIND
            addr @t0, port_h
            a1 = mem64[t0]
            movi @a2, H_CONSOLE
            a3 = ipc.SIG_READABLE
            a4 = 2
            a5 = 0
            invoke usys.u_syscall5

        .ev_loop:
            a0 = sc.SYS_PORT_WAIT
            addr @t0, port_h
            a1 = mem64[t0]
            addr @a2, ev_buf
            a3 = 8
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .ev_loop
            end
            n := r0
            i = 0
            while i <u n do
                evp := i
                evp <<= 6
                addr @t0, ev_buf
                evp += t0
                a0 = mem64[evp + ipc.PortEvent.user_key]
                if a0 == 1 then
                    invoke drain_shell_replies
                elseif a0 == 2 then
                    a0 = sc.SYS_STREAM_READ
                    movi @a1, H_CONSOLE
                    addr @a2, cmd_buf
                    a3 = 32
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        a4 := r0
                        a5 = 0
                        while a5 <u a4 do
                            addr @t0, cmd_buf
                            t1 = mem8[t0 + a5]
                            if t1 == '1' then
                                movi @a0, 0xFFFFFFFF
                                movi @a1, 0xFFFFFFFF
                                movi @a2, 98304
                                invoke send_appearance
                            elseif t1 == '2' then
                                movi @a0, 0xFFFFFFFF
                                movi @a1, 0xFFFFFFFF
                                movi @a2, 131072
                                invoke send_appearance
                            elseif t1 == '0' then
                                movi @a0, 0xFFFFFFFF
                                movi @a1, 0xFFFFFFFF
                                movi @a2, 65536
                                invoke send_appearance
                            elseif t1 == 'd' then
                                a0 = 1
                                a1 = 2
                                a2 = 0
                                invoke send_appearance
                            elseif t1 == 'l' then
                                a0 = 0
                                a1 = 0
                                a2 = 0
                                invoke send_appearance
                            elseif t1 == 'o' then
                                a0 = proto.SHELL_TOGGLE_OVERVIEW
                                a1 = 0
                                a2 = 0
                                invoke send_shell_hdr
                            elseif t1 == 'w' then
                                a0 = proto.SHELL_SWITCH_WORKSPACE
                                a1 = 1
                                a2 = 0
                                invoke send_shell_hdr
                            elseif t1 == 'p' then
                                a0 = proto.SHELL_SWITCH_WORKSPACE
                                a1 = 0
                                a2 = 0
                                invoke send_shell_hdr
                            elseif t1 == 'c' then
                                a0 = proto.SHELL_CLOSE_WINDOW
                                a1 = 1
                                a2 = 0
                                invoke send_shell_hdr
                            elseif t1 == 'n' then
                                a0 = 80
                                invoke send_prefs
                            elseif t1 == 'N' then
                                a0 = 0
                                invoke send_prefs
                            elseif t1 == 'q' then
                                a0 = sc.SYS_PROC_EXIT
                                a1 = 0
                                a2 = 0
                                a3 = 0
                                a4 = 0
                                a5 = 0
                                invoke usys.u_syscall5
                            end
                            a5 += 1
                        end
                    end
                end
                i += 1
            end
            goto .ev_loop

        .fail:
            addr @a0, str_fail
            invoke write_cstr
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

    emit usys.text
    emit math.text
end
"""


class QmpClient:
    def __init__(self, sock_path: Path) -> None:
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        deadline = time.monotonic() + 10.0
        while True:
            try:
                self.sock.connect(str(sock_path))
                break
            except OSError:
                if time.monotonic() > deadline:
                    raise RuntimeError(f"QMP socket {sock_path} did not appear")
                time.sleep(0.05)
        self.sock.settimeout(10.0)
        self.buf = b""
        self._recv_obj()  # greeting
        self.cmd("qmp_capabilities")

    def _recv_obj(self) -> dict:
        while b"\n" not in self.buf:
            chunk = self.sock.recv(4096)
            if not chunk:
                raise RuntimeError("QMP EOF")
            self.buf += chunk
        line, self.buf = self.buf.split(b"\n", 1)
        return json.loads(line.decode("utf-8"))

    def cmd(self, execute: str, arguments: dict | None = None) -> dict:
        req: dict = {"execute": execute}
        if arguments is not None:
            req["arguments"] = arguments
        self.sock.sendall((json.dumps(req) + "\n").encode("utf-8"))
        while True:
            msg = self._recv_obj()
            if "return" in msg or "error" in msg:
                if "error" in msg:
                    raise RuntimeError(f"QMP error on {execute}: {msg['error']}")
                return msg["return"]

    def move_abs(self, px_x: int, px_y: int) -> None:
        ax = max(0, min(32767, round(px_x * 32767 / (SCREEN_W - 1))))
        ay = max(0, min(32767, round(px_y * 32767 / (SCREEN_H - 1))))
        self.cmd(
            "input-send-event",
            {
                "events": [
                    {"type": "abs", "data": {"axis": "x", "value": ax}},
                    {"type": "abs", "data": {"axis": "y", "value": ay}},
                ]
            },
        )

    def btn(self, down: bool, button: str = "left") -> None:
        self.cmd(
            "input-send-event",
            {"events": [{"type": "btn", "data": {"button": button, "down": down}}]},
        )

    def click(self, px_x: int, px_y: int) -> None:
        self.move_abs(px_x, px_y)
        time.sleep(0.08)
        self.btn(True)
        time.sleep(0.08)
        self.btn(False)
        time.sleep(0.12)

    def key(self, qcode: str, down: bool) -> None:
        self.cmd(
            "input-send-event",
            {
                "events": [
                    {
                        "type": "key",
                        "data": {"key": {"type": "qcode", "data": qcode}, "down": down},
                    }
                ]
            },
        )

    def screendump(self, out_ppm: Path) -> tuple[int, int, bytes]:
        self.cmd("screendump", {"filename": str(out_ppm)})
        data = out_ppm.read_bytes()
        # Parse binary PPM (P6) header
        idx = 0
        tokens: list[bytes] = []
        while len(tokens) < 4:
            while idx < len(data) and data[idx] in b" \t\r\n":
                idx += 1
            if data[idx : idx + 1] == b"#":
                while idx < len(data) and data[idx : idx + 1] != b"\n":
                    idx += 1
                continue
            start = idx
            while idx < len(data) and data[idx] not in b" \t\r\n":
                idx += 1
            tokens.append(data[start:idx])
        assert tokens[0] == b"P6", f"unexpected PPM magic {tokens[0]!r}"
        w, h, maxval = int(tokens[1]), int(tokens[2]), int(tokens[3])
        assert maxval == 255
        idx += 1  # single whitespace after maxval
        pixels = data[idx : idx + w * h * 3]
        assert len(pixels) == w * h * 3, f"truncated PPM: {len(pixels)} vs {w*h*3}"
        return w, h, pixels

    def close(self) -> None:
        try:
            self.sock.close()
        except OSError:
            pass


def px_rgb(w: int, pixels: bytes, x: int, y: int) -> tuple[int, int, int]:
    off = (y * w + x) * 3
    return pixels[off], pixels[off + 1], pixels[off + 2]


def color_close(got: tuple[int, int, int], exp: tuple[int, int, int], tol: int = 18) -> bool:
    return all(abs(g - e) <= tol for g, e in zip(got, exp))


def read_until(fd: int, needle: str, buf: str, timeout: float = 12.0, start_pos: int = 0) -> tuple[bool, str]:
    deadline = time.monotonic() + timeout
    while needle not in buf[start_pos:]:
        rem = deadline - time.monotonic()
        if rem <= 0:
            return False, buf
        r, _, _ = select.select([fd], [], [], min(rem, 0.15))
        if not r:
            continue
        chunk = os.read(fd, 4096)
        if not chunk:
            break
        buf += chunk.decode("utf-8", errors="replace")
    return (needle in buf[start_pos:]), buf


def drain_serial(fd: int, buf: str, duration: float = 0.25) -> str:
    end = time.monotonic() + duration
    while time.monotonic() < end:
        r, _, _ = select.select([fd], [], [], 0.05)
        if not r:
            continue
        chunk = os.read(fd, 4096)
        if not chunk:
            break
        buf += chunk.decode("utf-8", errors="replace")
    return buf


def ensure_binaries(arch: str) -> tuple[Path, Path, Path, str]:
    if arch == "x86_64":
        kernel = ROOT / "build" / "ruby-pvh.elf"
        arch_dir = "x64"
        target = "sysv_x64"
    else:
        kernel = ROOT / "build" / "Image"
        arch_dir = "arm64"
        target = "aapcs64"
    porygon_exe = ROOT / "build" / arch_dir / "porygon.exe"
    smoke_exe = ROOT / "build" / arch_dir / "porygon_smoke_client.exe"
    if not kernel.exists():
        subprocess.run(["make", "direct"], cwd=ROOT, check=True)
    for src, out in [
        (ROOT / "user/emerald/porygon/porygon.asm", porygon_exe),
        (ROOT / "user/tests/porygon_smoke_client.asm", smoke_exe),
    ]:
        out.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(
            [str(KYOGRE), "build", "--emit", "exe", "--target", target, "--prune", "-I", str(ROOT), "-o", str(out), str(src)],
            cwd=ROOT,
            check=True,
        )
    return kernel, porygon_exe, smoke_exe, target


def run_one(arch: str) -> int:
    kernel, porygon_exe, smoke_exe, target = ensure_binaries(arch)
    expected_rc = 33 if arch == "x86_64" else 0
    tmp_dir = Path(tempfile.mkdtemp(prefix="porygon-e2e-", dir=temp_root()))
    qmp: QmpClient | None = None
    proc: subprocess.Popen | None = None
    serial_buf = ""

    try:
        # 1. Assemble temporary PID-1 test launcher & build temporary GRD1 initrd
        launcher_asm = tmp_dir / "launcher.asm"
        launcher_exe = tmp_dir / "overseer.exe"
        initrd_img = tmp_dir / "initrd.img"
        qmp_sock = tmp_dir / "qmp.sock"
        ppm_path = tmp_dir / "frame.ppm"

        launcher_asm.write_text(LAUNCHER_ASM, encoding="utf-8")
        subprocess.run(
            [str(KYOGRE), "build", "--emit", "exe", "--target", target, "--prune", "-I", str(ROOT), "-o", str(launcher_exe), str(launcher_asm)],
            cwd=ROOT,
            check=True,
        )
        subprocess.run(
            [
                str(PACK_TOOL),
                "initrd",
                "-o",
                str(initrd_img),
                f"overseer.exe={launcher_exe}",
                f"porygon.exe={porygon_exe}",
                f"porygon_smoke_client.exe={smoke_exe}",
                f"default_light.png={WP_LIGHT}",
                f"default_dark.png={WP_DARK}",
                f"core_icons.vpk={CORE_ICONS}",
                f"icons.vpk={ICONS_VPK}",
            ],
            cwd=ROOT,
            check=True,
            stdout=subprocess.DEVNULL,
        )

        # 2. Launch headless QEMU with VirtIO-GPU + VirtIO-Keyboard + VirtIO-Tablet + QMP
        if arch == "x86_64":
            cmd = qemu_cmd("x86_64") + [
                "-M", "q35",
                *qemu_accel_cpu_flags("x86_64"),
                "-smp", "4",
                "-m", "512M",
                "-vga", "none",
                "-display", "none",
                "-kernel", str(kernel),
                "-initrd", str(initrd_img),
                "-append", "--verbose",
                "-device", f"virtio-gpu-pci,xres={SCREEN_W},yres={SCREEN_H},disable-legacy=on",
                "-device", "virtio-keyboard-pci,disable-legacy=on",
                "-device", "virtio-tablet-pci,disable-legacy=on",
                "-qmp", f"unix:{qmp_sock},server=on,wait=off",
                "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
                "-serial", "stdio",
                "-no-reboot",
            ]
        else:
            cmd = qemu_cmd("aarch64") + [
                "-M", "virt,gic-version=3",
                *qemu_accel_cpu_flags("aarch64"),
                "-smp", "4",
                "-m", "512M",
                "-display", "none",
                "-kernel", str(kernel),
                "-initrd", str(initrd_img),
                "-append", "--verbose",
                "-device", f"virtio-gpu-pci,xres={SCREEN_W},yres={SCREEN_H},disable-legacy=on",
                "-device", "virtio-keyboard-pci,disable-legacy=on",
                "-device", "virtio-tablet-pci,disable-legacy=on",
                "-qmp", f"unix:{qmp_sock},server=on,wait=off",
                "-serial", "stdio",
                "-no-reboot",
            ]
        t0 = time.monotonic()
        proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        fd = proc.stdout.fileno()
        qmp = QmpClient(qmp_sock)

        # --------------------------------------------------------------------
        # Check 1: Display Bring-Up, PNG Wallpaper, VEX Cursor & CSD Window
        # --------------------------------------------------------------------
        ok, serial_buf = read_until(fd, "[porygon] ready 1024x768 scale=65536", serial_buf, timeout=20.0)
        assert ok, "Porygon did not emit ready 1024x768 beacon"
        ok, serial_buf = read_until(fd, "[porygon] opened Smoke CSD", serial_buf, timeout=10.0)
        assert ok, "Smoke client did not open window"
        ok, serial_buf = read_until(fd, "title=Smoke 480x320 t0", serial_buf, timeout=10.0)
        assert ok, "Smoke client did not present initial 480x320 Light frame"
        serial_buf = drain_serial(fd, serial_buf, 0.35)

        w, h, pix1 = qmp.screendump(ppm_path)
        assert (w, h) == (SCREEN_W, SCREEN_H), f"unexpected scanout size {w}x{h}"
        wp_light_px = px_rgb(w, pix1, 20, 20)
        # Prove real default_light.png decoded (NOT the (45,110,177) fallback gradient!)
        assert wp_light_px != (0, 0, 0), "light wallpaper did not render (got black)"
        assert not color_close(wp_light_px, (45, 110, 177), tol=6), f"got fallback gradient instead of real default_light.png: {wp_light_px}"
        # Window centered at (272, 224), size 480x320
        close_px = px_rgb(w, pix1, 290, 240)
        max_px = px_rgb(w, pix1, 734, 240)
        tile_px = px_rgb(w, pix1, 380, 350)
        body_px = px_rgb(w, pix1, 600, 350)
        assert color_close(close_px, (0xED, 0x53, 0x53)), f"close button expected red, got {close_px}"
        assert color_close(max_px, (0x68, 0xB7, 0x23)), f"max button expected green, got {max_px}"
        assert color_close(tile_px, (0x36, 0x89, 0xE6)), f"content tile expected Aqua Blue, got {tile_px}"
        assert color_close(body_px, (0xFA, 0xFA, 0xFA)), f"window body expected Light #FAFAFA, got {body_px}"
        # Verify VEX vector cursor drew non-body pixels inside [512..536) x [384..408)
        cursor_diff = sum(
            1
            for cy in range(384, 408)
            for cx in range(512, 536)
            if not color_close(px_rgb(w, pix1, cx, cy), (0xFA, 0xFA, 0xFA), tol=12)
        )
        assert cursor_diff >= 20, f"VEX cursor did not render visibly at (512,384) (diff pixels={cursor_diff})"
        print(f"  [PASS 1/14] Display 1024x768 + PNG wallpaper {wp_light_px} + VEX cursor ({cursor_diff} px) + CSD window")

        # --------------------------------------------------------------------
        # Check 2: Partial Inline DamageRect Update on Content Tile Click
        # --------------------------------------------------------------------
        qmp.click(380, 350)
        qmp.move_abs(80, 80)
        serial_buf = drain_serial(fd, serial_buf, 0.35)
        w, h, pix2 = qmp.screendump(ppm_path)
        tile_px2 = px_rgb(w, pix2, 380, 350)
        body_px2 = px_rgb(w, pix2, 600, 350)
        assert color_close(tile_px2, (0xF3, 0x73, 0x29)), f"partial damage tile expected Orange #F37329, got {tile_px2}"
        assert color_close(body_px2, (0xFA, 0xFA, 0xFA)), f"surrounding body disturbed: {body_px2}"
        print(f"  [PASS 2/14] Partial inline DamageRect update on click ({tile_px} -> {tile_px2})")

        # --------------------------------------------------------------------
        # Check 3: Bogus-Serial MSG_BEGIN_MOVE(0xDEAD) Rejected Cleanly
        # --------------------------------------------------------------------
        mark = len(serial_buf)
        qmp.move_abs(490, 350)
        time.sleep(0.08)
        qmp.btn(True)
        ok, serial_buf = read_until(fd, "[porygon] rejected begin_move bad_serial", serial_buf, timeout=5.0, start_pos=mark)
        assert ok, "Porygon did not log rejection of bogus-serial begin_move(0xDEAD)"
        qmp.move_abs(570, 390)
        time.sleep(0.08)
        qmp.btn(False)
        serial_buf = drain_serial(fd, serial_buf, 0.25)
        w, h, pix3 = qmp.screendump(ppm_path)
        assert color_close(px_rgb(w, pix3, 290, 240), (0xED, 0x53, 0x53)), "window moved despite bogus serial!"
        print("  [PASS 3/14] Bogus-serial MSG_BEGIN_MOVE(0xDEAD) rejected without moving window")

        # --------------------------------------------------------------------
        # Check 4: Serial-Validated MSG_BEGIN_MOVE Smooth HeaderBar Drag
        # --------------------------------------------------------------------
        mark = len(serial_buf)
        qmp.move_abs(450, 240)
        time.sleep(0.08)
        qmp.btn(True)
        time.sleep(0.10)
        qmp.move_abs(550, 280)  # +100, +40 -> new top-left (372, 264)
        time.sleep(0.10)
        qmp.btn(False)
        ok, serial_buf = read_until(fd, "[porygon] moved Smoke", serial_buf, timeout=5.0, start_pos=mark)
        assert ok, "Porygon did not log moved beacon"
        moved_pos = serial_buf.find("[porygon] moved Smoke", mark)
        ok, serial_buf = read_until(fd, "\n", serial_buf, timeout=5.0, start_pos=moved_pos)
        assert ok and "to 372,264" in serial_buf[moved_pos:], f"expected move to 372,264, got: {serial_buf[moved_pos:]}"
        qmp.move_abs(80, 80)
        serial_buf = drain_serial(fd, serial_buf, 0.30)
        w, h, pix4 = qmp.screendump(ppm_path)
        assert color_close(px_rgb(w, pix4, 390, 280), (0xED, 0x53, 0x53)), "close button did not move to (390, 280)"
        assert not color_close(px_rgb(w, pix4, 290, 240), (0xED, 0x53, 0x53)), "old close button area was not repainted"
        print("  [PASS 4/14] Serial-validated MSG_BEGIN_MOVE moved window cleanly to (372, 264)")

        # --------------------------------------------------------------------
        # Check 5: Anchored Left-Edge MSG_BEGIN_RESIZE(EDGE_LEFT)
        # Window at (372, 264, 480x320) -> right edge strictly pinned at 852!
        # Drag left edge from x=376 -> x=296 (dx=-80) => new x=292, w=560, right=852!
        # --------------------------------------------------------------------
        mark = len(serial_buf)
        qmp.move_abs(376, 400)
        time.sleep(0.08)
        qmp.btn(True)
        time.sleep(0.10)
        qmp.move_abs(296, 400)
        time.sleep(0.12)
        qmp.btn(False)
        ok, serial_buf = read_until(fd, "[porygon] resized Smoke", serial_buf, timeout=5.0, start_pos=mark)
        assert ok, "Porygon did not log resized beacon"
        ok, serial_buf = read_until(fd, "title=Smoke 560x320 t0", serial_buf, timeout=5.0, start_pos=mark)
        assert ok, f"client did not resize backing to 560x320; serial tail: {serial_buf[mark:]}"
        qmp.move_abs(80, 80)
        serial_buf = drain_serial(fd, serial_buf, 0.35)
        w, h, pix5 = qmp.screendump(ppm_path)
        # New left close button at x = 292 + 18 = 310; pinned right maximize button at x = 852 - 18 = 834
        assert color_close(px_rgb(w, pix5, 310, 280), (0xED, 0x53, 0x53)), f"left edge did not grow to x=292: {px_rgb(w, pix5, 310, 280)}"
        assert color_close(px_rgb(w, pix5, 834, 280), (0x68, 0xB7, 0x23)), f"right edge did not stay pinned at x=852: {px_rgb(w, pix5, 834, 280)}"
        print("  [PASS 5/14] Anchored EDGE_LEFT resize widened window to 560x320 with right edge pinned at x=852")

        # --------------------------------------------------------------------
        # Check 6: Maximize / Restore Toggles `has_maximized`
        # --------------------------------------------------------------------
        mark = len(serial_buf)
        qmp.click(834, 280)
        ok, serial_buf = read_until(fd, "max=1", serial_buf, timeout=5.0, start_pos=mark)
        assert ok, "Maximize did not set has_maximized=1 in SHELL_WINDOW_LIST"
        ok, serial_buf = read_until(fd, "title=Smoke 1024x768 t0", serial_buf, timeout=5.0, start_pos=mark)
        assert ok, "Maximized window did not configure to 1024x768"

        mark = len(serial_buf)
        qmp.click(1004, 18)
        ok, serial_buf = read_until(fd, "max=0", serial_buf, timeout=5.0, start_pos=mark)
        assert ok, "Restore did not clear has_maximized=0"
        ok, serial_buf = read_until(fd, "title=Smoke 560x320 t0", serial_buf, timeout=5.0, start_pos=mark)
        assert ok, "Restored window did not return to 560x320"
        print("  [PASS 6/14] Maximize / Restore toggled has_maximized (0 -> 1 -> 0) and restored 560x320")

        # --------------------------------------------------------------------
        # Check 7: Live Retina Scale (1.0x -> 1.5x -> 2.0x -> 1.0x) + Dark Theme
        # --------------------------------------------------------------------
        mark = len(serial_buf)
        proc.stdin.write(b"1")
        proc.stdin.flush()
        ok, serial_buf = read_until(fd, "scale=98304 title=Smoke 840x480 t0", serial_buf, timeout=6.0, start_pos=mark)
        assert ok, f"1.5x live scale failed; tail: {serial_buf[mark:]}"

        mark = len(serial_buf)
        proc.stdin.write(b"2")
        proc.stdin.flush()
        ok, serial_buf = read_until(fd, "scale=131072 title=Smoke 1120x640 t0", serial_buf, timeout=6.0, start_pos=mark)
        assert ok, f"2.0x live scale failed; tail: {serial_buf[mark:]}"

        mark = len(serial_buf)
        proc.stdin.write(b"0")
        proc.stdin.flush()
        ok, serial_buf = read_until(fd, "scale=65536 title=Smoke 560x320 t0", serial_buf, timeout=6.0, start_pos=mark)
        assert ok, f"return to 1.0x scale failed; tail: {serial_buf[mark:]}"

        mark = len(serial_buf)
        proc.stdin.write(b"d")
        proc.stdin.flush()
        ok, serial_buf = read_until(fd, "theme=1 acc=2 scale=65536 title=Smoke 560x320 t1", serial_buf, timeout=15.0, start_pos=mark)
        assert ok, f"Light -> Dark theme switch failed; tail: {serial_buf[mark:]}"
        serial_buf = drain_serial(fd, serial_buf, 0.35)
        w, h, pix6 = qmp.screendump(ppm_path)
        dark_body = px_rgb(w, pix6, 620, 420)
        wp_dark_px = px_rgb(w, pix6, 20, 20)
        assert color_close(dark_body, (0x2B, 0x2B, 0x2B)), f"Dark theme window body expected #2B2B2B, got {dark_body}"
        assert sum(wp_dark_px) < sum(wp_light_px), f"Dark wallpaper {wp_dark_px} not darker than light {wp_light_px}"
        print(f"  [PASS 7/14] Live Retina scale (1.0x->1.5x->2.0x->1.0x) + Dark theme ({dark_body}, wp {wp_dark_px})")

        # --------------------------------------------------------------------
        # Check 8: Super+S Multitasking View Toggle & Scaled Thumbnail
        # --------------------------------------------------------------------
        mark = len(serial_buf)
        qmp.key("meta_l", True)
        time.sleep(0.05)
        qmp.key("s", True)
        time.sleep(0.05)
        qmp.key("s", False)
        time.sleep(0.05)
        qmp.key("meta_l", False)
        ok, serial_buf = read_until(fd, "ov=1", serial_buf, timeout=5.0, start_pos=mark)
        assert ok, f"Super+S did not toggle Multitasking View on; tail: {serial_buf[mark:]}"
        serial_buf = drain_serial(fd, serial_buf, 0.35)
        w, h, pix7 = qmp.screendump(ppm_path)
        # Verify workspace pill indicator rendered near bottom center (y=726, x=486) in Pink accent (#DE3E80)
        pill_px = px_rgb(w, pix7, 486, 726)
        assert color_close(pill_px, (0xDE, 0x3E, 0x80), tol=30), f"active workspace pill expected Pink accent, got {pill_px}"
        # Verify scaled live thumbnail rendered at (260, 280) (orange content tile — outside non-overview window x>=292!)
        thumb_px = px_rgb(w, pix7, 260, 280)
        assert color_close(thumb_px, (0xF3, 0x73, 0x29), tol=24), f"overview scaled thumbnail expected Orange tile at (260,280), got {thumb_px}"
        # Toggle overview off via Super+S again
        mark = len(serial_buf)
        qmp.key("meta_l", True)
        time.sleep(0.05)
        qmp.key("s", True)
        time.sleep(0.05)
        qmp.key("s", False)
        time.sleep(0.05)
        qmp.key("meta_l", False)
        ok, serial_buf = read_until(fd, "ov=0", serial_buf, timeout=5.0, start_pos=mark)
        assert ok, "Second Super+S did not exit Multitasking View"
        print(f"  [PASS 8/14] Super+S toggled Multitasking View (workspace pill {pill_px}) and exited cleanly")

        # --------------------------------------------------------------------
        # Check 9: Dynamic VEX Cursor Switch (MSG_SET_CURSOR -> CURSOR_TEXT)
        # --------------------------------------------------------------------
        qmp.move_abs(600, 420)
        serial_buf = drain_serial(fd, serial_buf, 0.20)
        w, h, pix_cur_def = qmp.screendump(ppm_path)
        mark = len(serial_buf)
        qmp.key("p", True)
        time.sleep(0.05)
        qmp.key("p", False)
        ok, serial_buf = read_until(fd, "[porygon] cursor=2", serial_buf, timeout=5.0, start_pos=mark)
        assert ok, f"MSG_SET_CURSOR(CURSOR_TEXT) did not activate cursor=2; tail: {serial_buf[mark:]}"
        serial_buf = drain_serial(fd, serial_buf, 0.25)
        w, h, pix_cur_txt = qmp.screendump(ppm_path)
        cur_changed = sum(
            1
            for cy in range(404, 444)
            for cx in range(584, 624)
            if px_rgb(w, pix_cur_def, cx, cy) != px_rgb(w, pix_cur_txt, cx, cy)
        )
        assert cur_changed >= 15, f"Dynamic VEX cursor switch did not visibly change cursor pixels (diff={cur_changed})"
        mark = len(serial_buf)
        qmp.key("r", True)
        time.sleep(0.05)
        qmp.key("r", False)
        ok, serial_buf = read_until(fd, "[porygon] cursor=0", serial_buf, timeout=5.0, start_pos=mark)
        assert ok, "Failed to switch cursor back to CURSOR_DEFAULT (0)"
        print(f"  [PASS 9/14] Dynamic VEX cursor switch (CURSOR_DEFAULT <-> CURSOR_TEXT, {cur_changed} px diff)")

        # --------------------------------------------------------------------
        # Check 10: Visual Edge-Snap Preview Ghost + Left-Half Tile Commit + Super+Down Restore
        # --------------------------------------------------------------------
        mark = len(serial_buf)
        qmp.move_abs(450, 280)
        time.sleep(0.08)
        qmp.btn(True)
        time.sleep(0.10)
        qmp.move_abs(4, 300)  # Enter left edge snap zone (x <= 10) while holding!
        serial_buf = drain_serial(fd, serial_buf, 0.25)
        w, h, pix_snap = qmp.screendump(ppm_path)
        # Verify Pink Aqua translucent snap-preview ghost rendered over left half (20, 60) above dragged window
        ghost_px = px_rgb(w, pix_snap, 20, 60)
        wp_ref = px_rgb(w, pix6, 20, 60)
        assert ghost_px[0] > wp_ref[0] + 15, f"Edge-snap preview ghost not visible at (20,60): got {ghost_px} vs wp {wp_ref}"
        # Release to commit exact left-half tile (512x768)
        qmp.btn(False)
        ok, serial_buf = read_until(fd, "[porygon] snapped ", serial_buf, timeout=5.0, start_pos=mark)
        assert ok, f"Edge-snap release did not commit SNAP_LEFT; tail: {serial_buf[mark:]}"
        ok, serial_buf = read_until(fd, "title=Smoke 512x768 t1", serial_buf, timeout=5.0, start_pos=mark)
        assert ok, f"Snapped window did not configure to exact left half 512x768; tail: {serial_buf[mark:]}"
        # Restore via Super+Down global shortcut!
        mark = len(serial_buf)
        qmp.key("meta_l", True)
        time.sleep(0.05)
        qmp.key("down", True)
        time.sleep(0.05)
        qmp.key("down", False)
        time.sleep(0.05)
        qmp.key("meta_l", False)
        ok, serial_buf = read_until(fd, "title=Smoke 560x320 t1", serial_buf, timeout=5.0, start_pos=mark)
        assert ok, f"Super+Down did not restore snapped window to 560x320; tail: {serial_buf[mark:]}"
        print(f"  [PASS 10/14] Edge-snap ghost ({wp_ref} -> {ghost_px}) + left-half tile 512x768 + Super+Down restore")

        # --------------------------------------------------------------------
        # Check 11: Focus-Gated Clipboard Round-Trip (MSG_CLIPBOARD_SET + GET -> EVENT_CLIPBOARD_DATA)
        # --------------------------------------------------------------------
        mark = len(serial_buf)
        qmp.key("c", True)
        time.sleep(0.05)
        qmp.key("c", False)
        ok, serial_buf = read_until(fd, "title=Clip:RubyClip!", serial_buf, timeout=5.0, start_pos=mark)
        assert ok, f"Focus-gated clipboard round-trip failed; tail: {serial_buf[mark:]}"
        print("  [PASS 11/14] Focus-gated clipboard round-tripped exact UTF-8 payload ('RubyClip!')")

        # --------------------------------------------------------------------
        # Check 12: Serial-Validated Drag-and-Drop (MSG_BEGIN_DRAG -> CURSOR_COPY -> EVENT_DROP)
        # Window restored at (292, 264, 560x320); drag pad is local [280..360) x [80..180) -> screen (612, 384)
        # --------------------------------------------------------------------
        mark = len(serial_buf)
        qmp.move_abs(612, 384)
        time.sleep(0.08)
        qmp.btn(True)
        ok, serial_buf = read_until(fd, "[porygon] cursor=11", serial_buf, timeout=5.0, start_pos=mark)
        assert ok, f"MSG_BEGIN_DRAG did not switch cursor to CURSOR_COPY (11); tail: {serial_buf[mark:]}"
        qmp.move_abs(712, 414)
        time.sleep(0.08)
        qmp.btn(False)
        ok, serial_buf = read_until(fd, "[porygon] drop target=1 kind=3 len=7", serial_buf, timeout=5.0, start_pos=mark)
        assert ok, f"Porygon did not deliver EVENT_DROP; tail: {serial_buf[mark:]}"
        ok, serial_buf = read_until(fd, "title=Drop:DropOK!", serial_buf, timeout=5.0, start_pos=mark)
        assert ok, f"Client did not receive exact DropEvent payload 'DropOK!'; tail: {serial_buf[mark:]}"
        print("  [PASS 12/14] Serial-validated MSG_BEGIN_DRAG (CURSOR_COPY) -> EVENT_DROP ('DropOK!')")

        # --------------------------------------------------------------------
        # Check 13: Alt+Tab Switcher Overlay + Night Light Warmth + Hot Corner + Desktop Right-Click
        # --------------------------------------------------------------------
        qmp.move_abs(80, 80)
        serial_buf = drain_serial(fd, serial_buf, 0.20)
        w, h, pix_pre_at = qmp.screendump(ppm_path)
        mark = len(serial_buf)
        qmp.key("alt", True)
        time.sleep(0.05)
        qmp.key("tab", True)
        time.sleep(0.05)
        qmp.key("tab", False)
        ok, serial_buf = read_until(fd, "[porygon] alttab open count=1", serial_buf, timeout=5.0, start_pos=mark)
        assert ok, f"Alt+Tab did not open switcher overlay; tail: {serial_buf[mark:]}"
        serial_buf = drain_serial(fd, serial_buf, 0.25)
        w, h, pix_at = qmp.screendump(ppm_path)
        at_diff = sum(
            1
            for cy in range(330, 440, 2)
            for cx in range(440, 584, 2)
            if px_rgb(w, pix_pre_at, cx, cy) != px_rgb(w, pix_at, cx, cy)
        )
        assert at_diff >= 200, f"Alt+Tab frosted switcher overlay did not render visibly at center (diff={at_diff})"
        qmp.key("alt", False)
        ok, serial_buf = read_until(fd, "[porygon] alttab commit slot=0", serial_buf, timeout=5.0, start_pos=mark)
        assert ok, f"Releasing Alt did not commit Alt+Tab selection; tail: {serial_buf[mark:]}"

        # Night Light warmth filter via SHELL_SET_PREFS (night_light=80 -> Blue channel drops cleanly!)
        serial_buf = drain_serial(fd, serial_buf, 0.20)
        w, h, pix_pre_nl = qmp.screendump(ppm_path)
        pre_nl_px = px_rgb(w, pix_pre_nl, 620, 420)
        mark = len(serial_buf)
        proc.stdin.write(b"n")
        proc.stdin.flush()
        ok, serial_buf = read_until(fd, "[porygon] prefs night_light=80", serial_buf, timeout=5.0, start_pos=mark)
        assert ok, f"SHELL_SET_PREFS(night_light=80) not applied; tail: {serial_buf[mark:]}"
        serial_buf = drain_serial(fd, serial_buf, 0.25)
        w, h, pix_nl = qmp.screendump(ppm_path)
        nl_px = px_rgb(w, pix_nl, 620, 420)
        assert nl_px[0] == pre_nl_px[0] and nl_px[2] <= pre_nl_px[2] - 10, (
            f"Night Light warmth did not attenuate Blue channel: pre={pre_nl_px} post={nl_px}"
        )
        mark = len(serial_buf)
        proc.stdin.write(b"N")
        proc.stdin.flush()
        ok, serial_buf = read_until(fd, "[porygon] prefs night_light=0", serial_buf, timeout=5.0, start_pos=mark)
        assert ok, "SHELL_SET_PREFS(night_light=0) did not reset Night Light"

        # Bottom-left hot corner -> Multitasking View, then Esc exits cleanly
        mark = len(serial_buf)
        qmp.move_abs(2, 766)
        ok, serial_buf = read_until(fd, "[porygon] hot_corner overview", serial_buf, timeout=5.0, start_pos=mark)
        assert ok, f"Bottom-left hot corner did not trigger overview; tail: {serial_buf[mark:]}"
        ok, serial_buf = read_until(fd, "ov=1", serial_buf, timeout=5.0, start_pos=mark)
        assert ok, "Hot corner overview did not broadcast ov=1"
        qmp.move_abs(80, 80)
        time.sleep(0.06)
        mark = len(serial_buf)
        qmp.key("esc", True)
        time.sleep(0.05)
        qmp.key("esc", False)
        ok, serial_buf = read_until(fd, "ov=0", serial_buf, timeout=5.0, start_pos=mark)
        assert ok, "Esc did not exit overview"

        # Empty desktop right-click -> SHELL_DESKTOP_MENU
        mark = len(serial_buf)
        qmp.move_abs(80, 80)
        time.sleep(0.06)
        qmp.btn(True, button="right")
        time.sleep(0.06)
        qmp.btn(False, button="right")
        ok, serial_buf = read_until(fd, "[SHELL] desktop_menu aux=", serial_buf, timeout=5.0, start_pos=mark)
        assert ok, f"Right-clicking empty desktop did not send SHELL_DESKTOP_MENU; tail: {serial_buf[mark:]}"
        print(f"  [PASS 13/14] Alt+Tab overlay ({at_diff} px) + Night Light ({pre_nl_px}->{nl_px}) + Hot Corner + Desktop Right-Click")

        # --------------------------------------------------------------------
        # Check 14: Clean Window Close Frees Client VMOs + Clean Shutdown
        # --------------------------------------------------------------------
        mark = len(serial_buf)
        proc.stdin.write(b"c")
        proc.stdin.flush()
        ok, serial_buf = read_until(fd, "[porygon] closed ", serial_buf, timeout=5.0, start_pos=mark)
        assert ok, "Porygon did not log clean window close"
        ok, serial_buf = read_until(fd, "[WINLIST] count=0", serial_buf, timeout=5.0, start_pos=mark)
        assert ok, "Window count did not drop to 0 after close"
        serial_buf = drain_serial(fd, serial_buf, 0.35)
        w, h, pix8 = qmp.screendump(ppm_path)
        closed_px = px_rgb(w, pix8, 620, 420)
        assert not color_close(closed_px, (0x2B, 0x2B, 0x2B), tol=5) or closed_px != dark_body, "closed window still visible"

        proc.stdin.write(b"q")
        proc.stdin.flush()
        rc = proc.wait(timeout=5.0)
        elapsed_ms = (time.monotonic() - t0) * 1000.0
        assert rc == expected_rc, f"expected clean exit rc={expected_rc}, got rc={rc}"
        print(f"  [PASS 14/14] Clean window close freed client VMOs & VM exited cleanly (rc={rc})")
        print(f"[PORYGON E2E PASS] {arch}: All 14/14 live QEMU VirtIO-GPU checks passed ({elapsed_ms:.0f} ms)!")
        return 0

    except Exception as exc:
        print(f"[PORYGON E2E FAIL] {arch}: {exc}", file=sys.stderr)
        if serial_buf:
            print("--- serial ---", file=sys.stderr)
            print(serial_buf, file=sys.stderr)
        return 1
    finally:
        if qmp is not None:
            qmp.close()
        if proc is not None and proc.poll() is None:
            proc.kill()
            proc.wait()
        shutil.rmtree(tmp_dir, ignore_errors=True)


def main() -> int:
    ap = argparse.ArgumentParser(description="Ruby Porygon VirtIO-GPU E2E test")
    ap.add_argument(
        "--arch",
        default="auto",
        choices=("auto", "x86_64", "aarch64", "arm64", "both"),
        help="Target guest architecture (default: auto)",
    )
    args = ap.parse_args()
    for arch in resolve_arches(args.arch):
        rc = run_one(arch)
        if rc != 0:
            return rc
    return 0


if __name__ == "__main__":
    sys.exit(main())
