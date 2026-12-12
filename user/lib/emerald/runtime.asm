// user/lib/emerald/runtime.asm — Shared Dual-Arch Emerald Client Runtime Helpers (0 bytes emitted on import)
// Dual-Arch (`sysv_x64` + `aapcs64`), 100% PIC, `--no-simd`, `contract`-proven.
//
// Namespace-local plain-English API (`import "user/lib/emerald/runtime.asm" as rt`):
//   Callers emitting `rt.text` must also emit `mem.text`, `usys.text`, and `window.text`.
//   rt.SurfacePool (struct, 368 B)
//   rt.AnimTimer (struct, 24 B)
//   rt.free_vmo(vmo_h, vmo_va, vmo_bytes)
//   rt.alloc_rw_vmo(size_bytes) -> (va, vmo_h)
//   rt.map_ro_vmo_ex(handle, expected_magic_u32, min_bytes, allow_len_prefix, out_map_va, out_map_len) -> (data_ptr, data_len)
//   rt.map_ro_asset_vmo(handle, expected_magic_u32, min_bytes, allow_len_prefix) -> (data_ptr, data_len)
//   rt.ensure_pool_size(pool_ptr, win_channel, native_w, native_h, fallback_w, fallback_h) -> 1 ok / 0 fail
//   rt.retire_old_pool(pool_ptr)
//   rt.pool_can_present(pool_ptr, now_ns) -> 1 ok / 0 defer
//   rt.pool_acquire_back_slot(pool_ptr) -> (slot_idx, slot_va)
//   rt.pool_sync_back_slot(pool_ptr) -> (slot_idx, slot_va)
//   rt.pool_mark_presented(pool_ptr, slot_idx, now_ns)
//   rt.pool_present(pool_ptr, win_ch, slot_idx, config_serial, dmg_ptr, dmg_cnt) -> status
//   rt.pool_on_frame_shown(pool_ptr)
//   rt.anim_timer_init(t)
//   rt.anim_timer_sync(t, port_h, key, now_ns, delay_ns) -> status
//   rt.anim_timer_on_fired(t, ev_req_id) -> matched
//   rt.sync_cursor(pool_ptr, win_channel, desired_cursor)
//   rt.log_bytes(stream_h, ptr, len)
//   rt.log_cstr(stream_h, cstr_ptr)

import "l0/types.asm" as typ
import "l0/syspage.asm" as spg
import "l0/sys_types.asm" as st
import "l0/mm_types.asm" as mm
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/mem.asm" as mem
import "user/lib/system_calls.asm" as usys
import "user/lib/emerald/protocol.asm" as proto
import "user/lib/emerald/client.asm" as window

if_arch x86
    bits 64
end

// ---- Asset Pack Magic Constants & Sanity Limits ----
MAGIC_GLYF        = 0x46594C47                  // "GLYF" LE (total_bytes: u32 at +12)
MAGIC_VPK2        = 0x324B5056                  // "VPK2" LE (total_bytes: u32 at +24)
MAGIC_GRD1        = st.GRD1_MAGIC               // "GRD1" LE (total_bytes: u64 at +16)
MAX_ASSET_BYTES   = 67108864                    // 64 MiB RO asset ceiling
MAX_SURFACE_DIM   = 16384                       // 16384x16384 px overflow ceiling
LOG_CSTR_MAX_LEN  = 4096                        // bounded log_cstr scan limit
FRAME_WATCHDOG_NS = 100000000                   // 100 ms defensive frame-shown watchdog

// ---- Canonical Double-Buffered RO-VMO Surface Pool State (368 bytes) ----
struct SurfacePool, layout=c
    vmo_h:            u64                       // +0x00  active backing VmObj handle
    vmo_va:           u64                       // +0x08  mapped RW VA of active 2-slot pool
    vmo_bytes:        u64                       // +0x10  total mapped byte size of active pool
    slot_stride:      u64                       // +0x18  4 KiB-aligned byte stride between slot 0 and slot 1
    old_vmo_h:        u64                       // +0x20  previous pool handle deferred until >= old_vmo_gen shown
    old_vmo_va:       u64                       // +0x28  previous pool VA
    old_vmo_bytes:    u64                       // +0x30  previous pool byte size
    native_w:         u32                       // +0x38  current physical backing width (px)
    native_h:         u32                       // +0x3C  current physical backing height (px)
    pool_gen:         u32                       // +0x40  monotonic pool generation
    frame_seq:        u32                       // +0x44  monotonic frame serial counter
    cur_slot:         u32                       // +0x48  active front/last-presented slot (0 or 1)
    fresh_pool:       u32                       // +0x4C  1 after pool swap until first full-surface present
    last_cursor:      u32                       // +0x50  last sent proto.CURSOR_* (avoids redundant IPC)
    frame_pending:    u32                       // +0x54  1 while waiting for EVENT_FRAME_SHOWN; 0 when safe to draw & present
    old_vmo_gen:      u32                       // +0x58  pool_gen that replaced old_vmo_* (retire once last_present_gen >= old_vmo_gen)
    last_present_gen: u32                       // +0x5C  pool_gen of the most recent MSG_PRESENT
    frame_pending_ns: u64                       // +0x60  monotonic timestamp of most recent MSG_PRESENT (100 ms watchdog)
    prev_dirty_full:  u32                       // +0x68  1 => next pool_sync_back_slot copies full surface
    prev_dirty_count: u32                       // +0x6C  0..16 valid DamageRect entries in prev_dirty_rects
    prev_dirty_rects: proto.DamageRect[16]      // +0x70  previous presented frame's damage rects (256 B)
end
assert SurfacePool.SIZE == 368
assert SurfacePool.ALIGN == 8
assert SurfacePool.prev_dirty_full == 104
assert SurfacePool.prev_dirty_count == 108
assert SurfacePool.prev_dirty_rects == 112

// ---- Canonical One-Shot Port Timer State (24 bytes, align 8) ----
struct AnimTimer, layout=c
    req_id:           u64                       // +0x00  active SYS_PORT_TIMER req_id (0 if disarmed)
    deadline_ns:      u64                       // +0x08  monotonic deadline of active timer (0 if disarmed)
    armed:            u32                       // +0x10  1 if armed, 0 if disarmed
    _pad:             u32                       // +0x14  0
end
assert AnimTimer.SIZE == 24
assert AnimTimer.ALIGN == 8

// ---- Machine-Checked Contracts ----

// hydro: function free_vmo(vmo_h: u64, vmo_va: u64, vmo_bytes: u64)
contract free_vmo
    inputs    abi.arg0, abi.arg1, abi.arg2
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 64
    stack_net 0
end

// hydro: function alloc_rw_vmo(size_bytes: u64): (u64, u64)
contract alloc_rw_vmo
    inputs    abi.arg0
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

// hydro: function map_ro_vmo_ex(handle: u64, expected_magic_u32: u32, min_bytes: u64, allow_len_prefix: u32, out_map_va: *u64, out_map_len: *u64): (u64, u64)
contract map_ro_vmo_ex
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 160
    stack_net 0
end

// hydro: function map_ro_asset_vmo(handle: u64, expected_magic_u32: u32, min_bytes: u64, allow_len_prefix: u32): (u64, u64)
contract map_ro_asset_vmo
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 160
    stack_net 0
end

// hydro: function ensure_pool_size(pool: *SurfacePool, win_channel: u64, native_w: u32, native_h: u32, fallback_w: u32, fallback_h: u32): u64
contract ensure_pool_size
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 448
    stack_net 0
end

// hydro: function retire_old_pool(pool: *SurfacePool)
contract retire_old_pool
    inputs    abi.arg0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 64
    stack_net 0
end

// hydro: function pool_can_present(pool: *SurfacePool, now_ns: u64): u32
contract pool_can_present
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.ret0, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// hydro: function pool_acquire_back_slot(pool: *SurfacePool): (u32, u64)
contract pool_acquire_back_slot
    inputs    abi.arg0
    outputs   abi.ret0, abi.ret1
    clobbers  abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// hydro: function pool_sync_back_slot(pool: *SurfacePool): (u32, u64)
contract pool_sync_back_slot
    inputs    abi.arg0
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 192
    stack_net 0
end

// hydro: function pool_mark_presented(pool: *SurfacePool, slot_idx: u32, now_ns: u64)
contract pool_mark_presented
    inputs    abi.arg0, abi.arg1, abi.arg2
    clobbers  abi.t0, flags
    stack_max 0
    stack_net 0
end

// hydro: function pool_on_frame_shown(pool: *SurfacePool)
contract pool_on_frame_shown
    inputs    abi.arg0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 64
    stack_net 0
end

// hydro: function pool_present(pool: *SurfacePool, win_ch: u64, slot_idx: u32, config_serial: u32, dmg_ptr: *const proto.DamageRect, dmg_cnt: u32): i64
contract pool_present
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 640
    stack_net 0
end

// hydro: function anim_timer_init(t: *AnimTimer)
contract anim_timer_init
    inputs    abi.arg0
    clobbers  abi.t0, flags
    stack_max 0
    stack_net 0
end

// hydro: function anim_timer_sync(t: *AnimTimer, port_h: u64, key: u64, now_ns: u64, delay_ns: u64): i64
contract anim_timer_sync
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 64
    stack_net 0
end

// hydro: function anim_timer_on_fired(t: *AnimTimer, ev_req_id: u64): u32
contract anim_timer_on_fired
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.ret0, abi.t0, flags
    stack_max 0
    stack_net 0
end

// hydro: function sync_cursor(pool: *SurfacePool, win_channel: u64, desired_cursor: u32)
contract sync_cursor
    inputs    abi.arg0, abi.arg1, abi.arg2
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

// hydro: function log_bytes(stream_h: u64, ptr: *const u8, len: u64)
contract log_bytes
    inputs    abi.arg0, abi.arg1, abi.arg2
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 0
    stack_net 0
end

// hydro: function log_cstr(stream_h: u64, cstr_ptr: *const u8)
contract log_cstr
    inputs    abi.arg0, abi.arg1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 0
    stack_net 0
end

region text, align=16

    // free_vmo(vmo_h, vmo_va, vmo_bytes)
    // Unmaps (vmo_va, vmo_bytes) from HANDLE_SELF_SPACE if non-zero, then closes vmo_h if non-zero.
    align 4
    free_vmo:
        do
            let vh @ abi.s0, va @ abi.s1, bytes @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            if a0 == 0 then
                if a1 == 0 then
                    ret
                end
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                vh := a0
                va := a1
                bytes := a2
                if va ~= 0 then
                    if bytes ~= 0 then
                        a0 = sc.SYS_VM_UNMAP
                        movi @a1, proto.HANDLE_SELF_SPACE
                        a2 := va
                        a3 := bytes
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                    end
                end
                if vh ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := vh
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
            end
            ret
        end

    // alloc_rw_vmo(size_bytes) -> (ret0=va, ret1=vmo_h) or (0, 0) on failure
    align 4
    alloc_rw_vmo:
        do
            let sz @ abi.s0, vh @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1
            if a0 == 0 then
                r0 = 0
                r1 = 0
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, align 16
                sz := a0
                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, proto.HANDLE_SELF_JOB
                a2 := sz
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    r1 = 0
                    goto .done
                end
                vh := r0

                movi @a0, proto.HANDLE_SELF_SPACE
                a1 = 0
                a2 := vh
                a3 = 0
                a4 := sz
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    a0 := vh
                    a1 = 0
                    a2 = 0
                    invoke free_vmo
                    r0 = 0
                    r1 = 0
                    goto .done
                end
                r1 := vh
            .done:
            end
            ret
        end

    // map_ro_vmo_ex(handle, expected_magic_u32, min_bytes, allow_len_prefix, out_map_va, out_map_len)
    //   -> (ret0=data_ptr, ret1=data_len) or (0, 0) on failure.
    // Validates OBJ_VMOBJ, maps 1 probe page RO, verifies raw magic ("GLYF"/"VPK2"/"GRD1") at +0
    // or optional 8-byte u64 length-prefixed payload at +8, remaps full page-aligned RO VmObj,
    // and optionally stores raw (mapped_va, map_len) for caller unmap tracking.
    align 4
    map_ro_vmo_ex:
        do
            let vh @ abi.s0, emagic @ abi.s1, min_b @ abi.s2, allow_pfx @ abi.s3, pva @ abi.s4, dlen @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            t0 = 0
            if a4 ~= 0 then
                mem64[a4] = t0
            end
            if a5 ~= 0 then
                mem64[a5] = t0
            end
            if a0 == 0 then
                r0 = 0
                r1 = 0
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(out_va: u64, out_ml: u64, doff: u64, map_len: u64), align 16
                vh := a0
                emagic:32 := a1:32
                min_b := a2
                allow_pfx:32 := a3:32
                mem64[stack + frame.out_va] = a4
                mem64[stack + frame.out_ml] = a5

                // 1. Inspect handle kind == OBJ_VMOBJ
                a0 = sc.SYS_HANDLE_INSPECT
                a1 := vh
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                r0 &= 0xFFFF
                if r0 ~= typ.OBJ_VMOBJ then
                    goto .fail
                end

                // 2. Map first 4 KiB page RO to probe header
                movi @a0, proto.HANDLE_SELF_SPACE
                a1 = 0
                a2 := vh
                a3 = 0
                movi @a4, typ.PAGE_SIZE
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .fail
                end
                pva := r0
                dlen = 0
                t0 = 0
                mem64[stack + frame.doff] = t0

                // 3a. Raw magic match at +0
                if emagic:32 ~= 0 then
                    t0:32 = mem32[pva + 0]
                    if t0:32 == emagic:32 then
                        movi @t1, MAGIC_GRD1
                        if emagic:32 == t1:32 then
                            dlen = mem64[pva + 16]
                        else
                            movi @t1, MAGIC_GLYF
                            if emagic:32 == t1:32 then
                                dlen:32 = mem32[pva + 12]
                            else
                                movi @t1, MAGIC_VPK2
                                if emagic:32 == t1:32 then
                                    dlen:32 = mem32[pva + 24]
                                end
                            end
                        end
                    end
                end

                // 3b. Optional 8-byte u64 length-prefixed payload (magic at +8)
                if dlen == 0 then
                    if allow_pfx:32 ~= 0 then
                        a0 = 1
                        if emagic:32 ~= 0 then
                            t0:32 = mem32[pva + 8]
                            if t0:32 ~= emagic:32 then
                                a0 = 0
                            end
                        end
                        if a0 ~= 0 then
                            t0 = 8
                            mem64[stack + frame.doff] = t0
                            dlen = mem64[pva + 0]
                            movi @t1, MAX_ASSET_BYTES
                            if dlen == 0 then
                                dlen = 0
                            elseif dlen <u min_b then
                                dlen = 0
                            elseif dlen >u t1 then
                                dlen = 0
                            end
                            // Fallback to embedded header length at +8 if u64 prefix is 0/out-of-range
                            if dlen == 0 then
                                movi @t1, MAGIC_GRD1
                                if emagic:32 == t1:32 then
                                    dlen = mem64[pva + 24]
                                else
                                    movi @t1, MAGIC_GLYF
                                    if emagic:32 == t1:32 then
                                        dlen:32 = mem32[pva + 20]
                                    else
                                        movi @t1, MAGIC_VPK2
                                        if emagic:32 == t1:32 then
                                            dlen:32 = mem32[pva + 32]
                                        end
                                    end
                                end
                            end
                        end
                    end
                end

                // 4. Unmap 1-page probe mapping before full map or exit
                a0 = sc.SYS_VM_UNMAP
                movi @a1, proto.HANDLE_SELF_SPACE
                a2 := pva
                movi @a3, typ.PAGE_SIZE
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5

                // 5. Validate payload bounds
                if dlen == 0 then
                    goto .fail
                end
                if dlen <u min_b then
                    goto .fail
                end
                movi @t1, MAX_ASSET_BYTES
                if dlen >u t1 then
                    goto .fail
                end

                // 6. Map full page-aligned RO VmObj
                a4 = mem64[stack + frame.doff]
                a4 += dlen
                a4 += 4095
                movi @t0, typ.PAGE_MASK
                a4 &= t0
                mem64[stack + frame.map_len] = a4

                movi @a0, proto.HANDLE_SELF_SPACE
                a1 = 0
                a2 := vh
                a3 = 0
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .fail
                end

                t0 = mem64[stack + frame.out_va]
                if t0 ~= 0 then
                    mem64[t0] = r0
                end
                t0 = mem64[stack + frame.out_ml]
                if t0 ~= 0 then
                    t1 = mem64[stack + frame.map_len]
                    mem64[t0] = t1
                end

                t0 = mem64[stack + frame.doff]
                r0 += t0
                r1 := dlen
                goto .done

            .fail:
                r0 = 0
                r1 = 0
            .done:
            end
            ret
        end

    // map_ro_asset_vmo(handle, expected_magic_u32, min_bytes, allow_len_prefix) -> (data_ptr, data_len)
    align 4
    map_ro_asset_vmo:
        do
            let a4 @ abi.arg4, a5 @ abi.arg5
            a4 = 0
            a5 = 0
            tail_invoke map_ro_vmo_ex
        end

    // ensure_pool_size(pool_ptr, win_channel, native_w, native_h, fallback_w, fallback_h) -> 1 ok, 0 fail
    // Allocates a 2-slot 4 KiB-aligned backing VmObj, attaches an attenuated RO handle to Porygon,
    // and defers freeing the previous pool into old_vmo_* until EVENT_BUFFER_RELEASED (zero flicker).
    align 4
    ensure_pool_size:
        do
            let pool @ abi.s0, win_ch @ abi.s1, nw @ abi.s2, nh @ abi.s3, sstride @ abi.s4, total_b @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = 0
                ret
            end
            if a1 == 0 then
                r0 = 0
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(new_vmo: u64, new_va: u64, next_gen: u64, areq: u8[proto.AttachBuffersRequest.SIZE]), align 16
                pool := a0
                win_ch := a1
                nw:32 := a2:32
                nh:32 := a3:32
                if nw == 0 then
                    nw:32 := a4:32
                    if nw == 0 then
                        nw = 64
                    end
                end
                if nh == 0 then
                    nh:32 := a5:32
                    if nh == 0 then
                        nh = 64
                    end
                end

                // Fast path: pool already matches requested native dimensions
                t0 = mem64[pool + SurfacePool.vmo_va]
                if t0 ~= 0 then
                    a0:32 = mem32[pool + SurfacePool.native_w]
                    a1:32 = mem32[pool + SurfacePool.native_h]
                    if a0:32 == nw:32 then
                        if a1:32 == nh:32 then
                            r0 = 1
                            goto .done
                        end
                    end
                end

                movi @t0, MAX_SURFACE_DIM
                if nw >u t0 then
                    r0 = 0
                    goto .done
                end
                if nh >u t0 then
                    r0 = 0
                    goto .done
                end

                // 2-slot pool geometry, each slot 4 KiB-aligned
                sstride := nw
                sstride <<= 2
                sstride *= nh
                sstride += 4095
                movi @t0, typ.PAGE_MASK
                sstride &= t0
                total_b := sstride
                total_b <<= 1

                a0 := total_b
                invoke alloc_rw_vmo
                if r0 == 0 then
                    r0 = 0
                    goto .done
                end
                mem64[stack + frame.new_va] = r0
                mem64[stack + frame.new_vmo] = r1

                t1:32 = mem32[pool + SurfacePool.pool_gen]
                t1 += 1
                mem64[stack + frame.next_gen] = t1

                addr_stack @a2, frame.areq
                a0 = 0
                mem64[a2 + 0] = a0
                mem64[a2 + 8] = a0
                mem32[a2 + proto.AttachBuffersRequest.width] = nw:32
                mem32[a2 + proto.AttachBuffersRequest.height] = nh:32
                a0 := nw
                a0 <<= 2
                mem32[a2 + proto.AttachBuffersRequest.stride_bytes] = a0:32
                a0 = 2
                mem32[a2 + proto.AttachBuffersRequest.buffer_count] = a0:32
                mem64[a2 + proto.AttachBuffersRequest.slot_stride] = sstride
                a0 = proto.PIXEL_ARGB8888_PREMUL
                mem32[a2 + proto.AttachBuffersRequest.pixel_format] = a0:32
                mem32[a2 + proto.AttachBuffersRequest.pool_generation] = t1:32

                a0 := win_ch
                a1 = mem64[stack + frame.new_vmo]
                invoke window.attach_buffers
                if r0 ~= err.OK then
                    a0 = mem64[stack + frame.new_vmo]
                    a1 = mem64[stack + frame.new_va]
                    a2 := total_b
                    invoke free_vmo
                    r0 = 0
                    goto .done
                end

                // Free any earlier pending old_vmo before shifting current pool into old_vmo_*
                a0 = mem64[pool + SurfacePool.old_vmo_h]
                a1 = mem64[pool + SurfacePool.old_vmo_va]
                a2 = mem64[pool + SurfacePool.old_vmo_bytes]
                if a0 ~= 0 then
                    invoke free_vmo
                elseif a1 ~= 0 then
                    invoke free_vmo
                end

                t0 = mem64[pool + SurfacePool.vmo_h]
                mem64[pool + SurfacePool.old_vmo_h] = t0
                t1 = mem64[pool + SurfacePool.vmo_va]
                mem64[pool + SurfacePool.old_vmo_va] = t1
                a0 = mem64[pool + SurfacePool.vmo_bytes]
                mem64[pool + SurfacePool.old_vmo_bytes] = a0
                a1 = 0
                if t0 ~= 0 then
                    a1 = mem64[stack + frame.next_gen]
                elseif t1 ~= 0 then
                    a1 = mem64[stack + frame.next_gen]
                end
                mem32[pool + SurfacePool.old_vmo_gen] = a1:32

                t1 = mem64[stack + frame.new_vmo]
                mem64[pool + SurfacePool.vmo_h] = t1
                t1 = mem64[stack + frame.new_va]
                mem64[pool + SurfacePool.vmo_va] = t1
                mem64[pool + SurfacePool.vmo_bytes] = total_b
                mem64[pool + SurfacePool.slot_stride] = sstride
                mem32[pool + SurfacePool.native_w] = nw:32
                mem32[pool + SurfacePool.native_h] = nh:32
                t1 = mem64[stack + frame.next_gen]
                mem32[pool + SurfacePool.pool_gen] = t1:32
                t1 = 0
                mem32[pool + SurfacePool.cur_slot] = t1:32
                mem32[pool + SurfacePool.frame_pending] = t1:32
                mem64[pool + SurfacePool.frame_pending_ns] = t1
                mem32[pool + SurfacePool.prev_dirty_count] = t1:32
                t1 = 1
                mem32[pool + SurfacePool.fresh_pool] = t1:32
                mem32[pool + SurfacePool.prev_dirty_full] = t1:32
                r0 = 1
            .done:
            end
            ret
        end

    // retire_old_pool(pool_ptr)
    // Releases deferred previous backing pool only once a frame from >= old_vmo_gen has been
    // presented (or when old_vmo_gen == 0), preventing premature retirement from stale releases.
    align 4
    retire_old_pool:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1
            if a0 == 0 then
                ret
            end
            t0 := a0
            a0 = mem64[t0 + SurfacePool.old_vmo_h]
            a1 = mem64[t0 + SurfacePool.old_vmo_va]
            a2 = mem64[t0 + SurfacePool.old_vmo_bytes]
            if a0 == 0 then
                if a1 == 0 then
                    ret
                end
            end
            t1:32 = mem32[t0 + SurfacePool.old_vmo_gen]
            if t1:32 ~= 0 then
                a3:32 = mem32[t0 + SurfacePool.last_present_gen]
                if a3:32 <u t1:32 then
                    ret
                end
            end
            t1 = 0
            mem64[t0 + SurfacePool.old_vmo_h] = t1
            mem64[t0 + SurfacePool.old_vmo_va] = t1
            mem64[t0 + SurfacePool.old_vmo_bytes] = t1
            mem32[t0 + SurfacePool.old_vmo_gen] = t1:32
            tail_invoke free_vmo
        end

    // pool_can_present(pool_ptr, now_ns) -> ret0: 1 if safe to paint & present, 0 to defer
    // Enforces 1-frame-in-flight pacing with a 100 ms monotonic watchdog fallback.
    align 4
    pool_can_present:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if a0 == 0 then
                r0 = 0
                ret
            end
            t0 = mem64[a0 + SurfacePool.vmo_va]
            if t0 == 0 then
                r0 = 0
                ret
            end
            t0:32 = mem32[a0 + SurfacePool.frame_pending]
            if t0:32 == 0 then
                r0 = 1
                ret
            end
            if a1 == 0 then
                r0 = 1
                ret
            end
            t0 = mem64[a0 + SurfacePool.frame_pending_ns]
            if a1 >u t0 then
                t1 := a1
                t1 -= t0
                movi @t0, FRAME_WATCHDOG_NS
                if t1 >=u t0 then
                    t0 = 0
                    mem32[a0 + SurfacePool.frame_pending] = t0:32
                    mem64[a0 + SurfacePool.frame_pending_ns] = t0
                    r0 = 1
                    ret
                end
            end
            r0 = 0
            ret
        end

    // pool_acquire_back_slot(pool_ptr) -> (ret0=slot_idx, ret1=slot_va)
    // Acquires the back buffer slot for a full repaint without mutating cur_slot.
    // Returns (0, 0) if pool_ptr is null or unallocated.
    align 4
    pool_acquire_back_slot:
        do
            let a0 @ abi.arg0
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            if a0 == 0 then
                r0 = 0
                r1 = 0
                ret
            end
            t0 := a0
            r1 = mem64[t0 + SurfacePool.vmo_va]
            if r1 == 0 then
                r0 = 0
                ret
            end
            t1:32 = mem32[t0 + SurfacePool.fresh_pool]
            if t1:32 ~= 0 then
                r0 = 0
                ret
            end
            t1:32 = mem32[t0 + SurfacePool.cur_slot]
            t1 ^= 1
            t1 &= 1
            if t1 ~= 0 then
                t0 = mem64[t0 + SurfacePool.slot_stride]
                r1 += t0
            end
            r0:32 := t1:32
            ret
        end

    // pool_sync_back_slot(pool_ptr) -> (ret0=slot_idx, ret1=slot_va)
    // For partial/incremental repaints: synchronizes the opposite back slot from the active front
    // slot using previous frame's DamageRect[1..16] (or full surface if prev_dirty_full != 0),
    // returning (back_slot, back_va). Purely non-destructive: NEVER mutates cur_slot or prev_dirty_*.
    // If fresh_pool != 0, returns (0, vmo_va) without copying.
    // Returns (0, 0) if pool_ptr is null or unallocated.
    align 4
    pool_sync_back_slot:
        do
            let pool @ abi.s0, back @ abi.s1, src_va @ abi.s2, dst_va @ abi.s3, nw @ abi.s4, nh @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            if a0 == 0 then
                r0 = 0
                r1 = 0
                ret
            end
            t0 := a0
            a1 = mem64[t0 + SurfacePool.vmo_va]
            if a1 == 0 then
                r0 = 0
                r1 = 0
                ret
            end
            t1:32 = mem32[t0 + SurfacePool.fresh_pool]
            if t1:32 ~= 0 then
                r1 := a1
                r0 = 0
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(rect_i: u64, rect_n: u64, row_b: u64, y_cur: u64, y_end: u64, copy_b: u64, r_src: u64, r_dst: u64), align 16
                pool := t0
                t1 = mem64[pool + SurfacePool.slot_stride]
                a3:32 = mem32[pool + SurfacePool.cur_slot]
                a3 &= 1
                back := a3
                back ^= 1
                src_va := a1
                dst_va := a1
                if a3 ~= 0 then
                    src_va += t1
                else
                    dst_va += t1
                end
                nw:32 = mem32[pool + SurfacePool.native_w]
                nh:32 = mem32[pool + SurfacePool.native_h]

                // Incremental sync when 1..16 prev_dirty_rects are valid and prev_dirty_full == 0
                a0:32 = mem32[pool + SurfacePool.prev_dirty_full]
                a1:32 = mem32[pool + SurfacePool.prev_dirty_count]
                if a0:32 == 0 then
                    if a1:32 >=u 1 then
                        if a1:32 <=u proto.MAX_DAMAGE_RECTS then
                            if nw ~= 0 then
                                if nh ~= 0 then
                                    movi @a2, MAX_SURFACE_DIM
                                    if nw <=u a2 then
                                        if nh <=u a2 then
                                            a2 := nw
                                            a2 <<= 2
                                            mem64[stack + frame.row_b] = a2
                                            a3 := a2
                                            a3 *= nh
                                            if a3 <=u t1 then
                                                mem64[stack + frame.rect_n] = a1
                                                a0 = 0
                                                mem64[stack + frame.rect_i] = a0
                                                while a0 <u a1 do
                                                    a2 := a0
                                                    a2 <<= 4
                                                    a2 += pool
                                                    a2 += SurfacePool.prev_dirty_rects
                                                    a3:32 = mem32[a2 + proto.DamageRect.x]
                                                    a4:32 = mem32[a2 + proto.DamageRect.y]
                                                    a5:32 = mem32[a2 + proto.DamageRect.width]
                                                    t0:32 = mem32[a2 + proto.DamageRect.height]
                                                    if a3 <u nw then
                                                        if a4 <u nh then
                                                            if a5 ~= 0 then
                                                                if t0 ~= 0 then
                                                                    a5 += a3
                                                                    if a5 >u nw then
                                                                        a5 := nw
                                                                    end
                                                                    t0 += a4
                                                                    if t0 >u nh then
                                                                        t0 := nh
                                                                    end
                                                                    a5 -= a3
                                                                    a5 <<= 2
                                                                    mem64[stack + frame.copy_b] = a5
                                                                    mem64[stack + frame.y_cur] = a4
                                                                    mem64[stack + frame.y_end] = t0
                                                                    t1 := a4
                                                                    t1 *= nw
                                                                    t1 += a3
                                                                    t1 <<= 2
                                                                    a0 := src_va
                                                                    a0 += t1
                                                                    mem64[stack + frame.r_src] = a0
                                                                    a0 := dst_va
                                                                    a0 += t1
                                                                    mem64[stack + frame.r_dst] = a0
                                                                    while a4 <u t0 do
                                                                        a0 = mem64[stack + frame.r_dst]
                                                                        a1 = mem64[stack + frame.r_src]
                                                                        a2 = mem64[stack + frame.copy_b]
                                                                        invoke mem.copy
                                                                        t1 = mem64[stack + frame.row_b]
                                                                        a0 = mem64[stack + frame.r_dst]
                                                                        a0 += t1
                                                                        mem64[stack + frame.r_dst] = a0
                                                                        a1 = mem64[stack + frame.r_src]
                                                                        a1 += t1
                                                                        mem64[stack + frame.r_src] = a1
                                                                        a4 = mem64[stack + frame.y_cur]
                                                                        a4 += 1
                                                                        mem64[stack + frame.y_cur] = a4
                                                                        t0 = mem64[stack + frame.y_end]
                                                                    end
                                                                end
                                                            end
                                                        end
                                                    end
                                                    a0 = mem64[stack + frame.rect_i]
                                                    a0 += 1
                                                    mem64[stack + frame.rect_i] = a0
                                                    a1 = mem64[stack + frame.rect_n]
                                                end
                                                goto .done
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end
                end

                // Full-surface fallback: copy min(native_h * (native_w * 4), slot_stride) bytes
                t1 = mem64[pool + SurfacePool.slot_stride]
                a2 := nw
                a3 := nh
                if a2 == 0 then
                    a2 = 0
                elseif a3 == 0 then
                    a2 = 0
                else
                    movi @a0, MAX_SURFACE_DIM
                    if a2 >u a0 then
                        a2 := t1
                    elseif a3 >u a0 then
                        a2 := t1
                    else
                        a2 <<= 2
                        a2 *= a3
                        if a2 >u t1 then
                            a2 := t1
                        end
                    end
                end
                if a2 ~= 0 then
                    a0 := dst_va
                    a1 := src_va
                    invoke mem.copy
                end
            .done:
                r0:32 := back:32
                r1 := dst_va
            end
            ret
        end

    // pool_mark_presented(pool_ptr, slot_idx, now_ns)
    // Records a completed MSG_PRESENT for slot_idx at monotonic timestamp now_ns.
    // Defaults prev_dirty_full = 1, prev_dirty_count = 0 so direct legacy callers stay safe.
    align 4
    pool_mark_presented:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let t0 @ abi.t0
            if a0 == 0 then
                ret
            end
            t0:32 := a1:32
            t0 &= 1
            mem32[a0 + SurfacePool.cur_slot] = t0:32
            t0 = 0
            mem32[a0 + SurfacePool.fresh_pool] = t0:32
            mem32[a0 + SurfacePool.prev_dirty_count] = t0:32
            t0 = 1
            mem32[a0 + SurfacePool.frame_pending] = t0:32
            mem32[a0 + SurfacePool.prev_dirty_full] = t0:32
            mem64[a0 + SurfacePool.frame_pending_ns] = a2
            t0:32 = mem32[a0 + SurfacePool.pool_gen]
            mem32[a0 + SurfacePool.last_present_gen] = t0:32
            ret
        end

    // pool_on_frame_shown(pool_ptr)
    // Clears frame_pending on EVENT_FRAME_SHOWN and retires old_vmo once >= old_vmo_gen is shown.
    align 4
    pool_on_frame_shown:
        do
            let a0 @ abi.arg0
            let t0 @ abi.t0, t1 @ abi.t1
            if a0 == 0 then
                ret
            end
            t0 = 0
            mem32[a0 + SurfacePool.frame_pending] = t0:32
            mem64[a0 + SurfacePool.frame_pending_ns] = t0
            t0 = mem64[a0 + SurfacePool.old_vmo_h]
            t1 = mem64[a0 + SurfacePool.old_vmo_va]
            if t0 == 0 then
                if t1 == 0 then
                    ret
                end
            end
            t0:32 = mem32[a0 + SurfacePool.last_present_gen]
            t1:32 = mem32[a0 + SurfacePool.old_vmo_gen]
            if t0:32 >=u t1:32 then
                tail_invoke retire_old_pool
            end
            ret
        end

    // pool_present(pool_ptr, win_ch, slot_idx, config_serial, dmg_ptr, dmg_cnt) -> status
    // Forces full-frame present (dmg_cnt=0) when fresh_pool != 0, increments frame_seq,
    // invokes window.present_damage, and commits frame_seq + pool_mark_presented + prev_dirty_*
    // ONLY on err.OK. On failure, marks prev_dirty_full = 1 without flipping cur_slot.
    align 4
    pool_present:
        do
            let pool_r @ abi.s0, slot_r @ abi.s1, seq_r @ abi.s2, st_r @ abi.s3, dptr_r @ abi.s4, dcnt_r @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0

            if a0 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            if a1 == 0 then
                r0 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                pool_r := a0
                slot_r:32 := a2:32
                dptr_r := a4
                dcnt_r:32 := a5:32
                seq_r:32 = mem32[pool_r + SurfacePool.frame_seq]
                seq_r += 1

                t0:32 = mem32[pool_r + SurfacePool.fresh_pool]
                if t0:32 ~= 0 then
                    dcnt_r = 0
                    a5 = 0
                end

                a0 := a1
                a1:32 := slot_r:32
                a2:32 := seq_r:32
                invoke window.present_damage
                st_r := r0

                if st_r == err.OK then
                    mem32[pool_r + SurfacePool.frame_seq] = seq_r:32
                    invoke usys.u_clock_monotonic
                    a2 := r0
                    a0 := pool_r
                    a1:32 := slot_r:32
                    invoke pool_mark_presented
                    // Record incremental prev_dirty_rects ONLY when 1..16 valid rects were presented
                    if dcnt_r >=u 1 then
                        if dcnt_r <=u proto.MAX_DAMAGE_RECTS then
                            if dptr_r ~= 0 then
                                t0 = 0
                                mem32[pool_r + SurfacePool.prev_dirty_full] = t0:32
                                mem32[pool_r + SurfacePool.prev_dirty_count] = dcnt_r:32
                                a0 := pool_r
                                a0 += SurfacePool.prev_dirty_rects
                                a1 := dptr_r
                                a2 := dcnt_r
                                a2 <<= 4
                                invoke mem.copy
                            end
                        end
                    end
                else
                    // Back slot may have un-presented mutations; force full sync on next repaint
                    t0 = 1
                    mem32[pool_r + SurfacePool.prev_dirty_full] = t0:32
                    t0 = 0
                    mem32[pool_r + SurfacePool.prev_dirty_count] = t0:32
                end
                r0 := st_r
            end
            ret
        end

    // anim_timer_init(t: *AnimTimer)
    // Zeroes an AnimTimer struct cleanly.
    align 4
    anim_timer_init:
        do
            let a0 @ abi.arg0, t0 @ abi.t0
            if a0 == 0 then
                ret
            end
            t0 = 0
            mem64[a0 + AnimTimer.req_id] = t0
            mem64[a0 + AnimTimer.deadline_ns] = t0
            mem64[a0 + AnimTimer.armed] = t0
            ret
        end

    // anim_timer_sync(t: *AnimTimer, port_h: u64, key: u64, now_ns: u64, delay_ns: u64) -> status
    // Synchronizes a one-shot Port timer with 0 syscalls in steady state, cancelling and re-arming
    // only when disarming (delay_ns == 0) or tightening to a shorter deadline.
    align 4
    anim_timer_sync:
        do
            let tm @ abi.s0, ph @ abi.s1, ky @ abi.s2, ndl @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            if a1 == 0 then
                r0 = err.ERR_INVAL
                ret
            end

            // Zero-syscall fast path
            if a4 == 0 then
                t0:32 = mem32[a0 + AnimTimer.armed]
                if t0:32 == 0 then
                    r0 = err.OK
                    ret
                end
            else
                t0 := a3
                t0 += a4
                if t0 <u a3 then
                    movi @t0, 0xFFFFFFFFFFFFFFFF
                end
                t1:32 = mem32[a0 + AnimTimer.armed]
                if t1:32 ~= 0 then
                    t1 = mem64[a0 + AnimTimer.deadline_ns]
                    if t0 >=u t1 then
                        r0 = err.OK
                        ret
                    end
                end
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                tm := a0
                ph := a1
                ky := a2
                if a4 == 0 then
                    ndl = 0
                else
                    ndl := a3
                    ndl += a4
                    if ndl <u a3 then
                        movi @ndl, 0xFFFFFFFFFFFFFFFF
                    end
                end

                t0:32 = mem32[tm + AnimTimer.armed]
                if t0:32 ~= 0 then
                    a2 = mem64[tm + AnimTimer.req_id]
                    if a2 ~= 0 then
                        a0 = sc.SYS_PORT_CANCEL
                        a1 := ph
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                    end
                    t0 = 0
                    mem64[tm + AnimTimer.req_id] = t0
                    mem64[tm + AnimTimer.deadline_ns] = t0
                    mem32[tm + AnimTimer.armed] = t0:32
                end

                if ndl == 0 then
                    r0 = err.OK
                else
                    a0 = sc.SYS_PORT_TIMER
                    a1 := ph
                    a2 := ndl
                    a3 := ky
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        mem64[tm + AnimTimer.req_id] = r0
                        mem64[tm + AnimTimer.deadline_ns] = ndl
                        t0 = 1
                        mem32[tm + AnimTimer.armed] = t0:32
                    end
                    r0 := r1
                end
            end
            ret
        end

    // anim_timer_on_fired(t: *AnimTimer, ev_req_id: u64) -> matched: u32
    // Returns 1 and disarms if armed != 0 && ev_req_id == t.req_id; else 0 (filters stale packets).
    align 4
    anim_timer_on_fired:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1
            let r0 @ abi.ret0, t0 @ abi.t0

            if a0 == 0 then
                r0 = 0
                ret
            end
            t0:32 = mem32[a0 + AnimTimer.armed]
            if t0:32 == 0 then
                r0 = 0
                ret
            end
            t0 = mem64[a0 + AnimTimer.req_id]
            if t0 ~= a1 then
                r0 = 0
                ret
            end
            t0 = 0
            mem64[a0 + AnimTimer.req_id] = t0
            mem64[a0 + AnimTimer.deadline_ns] = t0
            mem32[a0 + AnimTimer.armed] = t0:32
            r0 = 1
            ret
        end

    // sync_cursor(pool_ptr, win_channel, desired_cursor)
    // Sends window.set_cursor only when desired_cursor differs from pool.last_cursor.
    align 4
    sync_cursor:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let t0 @ abi.t0
            if a0 == 0 then
                ret
            end
            if a1 == 0 then
                ret
            end
            t0:32 = mem32[a0 + SurfacePool.last_cursor]
            if t0:32 == a2:32 then
                ret
            end
            mem32[a0 + SurfacePool.last_cursor] = a2:32
            a0 := a1
            a1 := a2
            tail_invoke window.set_cursor
        end

    // log_bytes(stream_h, ptr, len)
    // Writes bounded byte slice to optional ByteStream handle when SYSPAGE_BOOT_VERBOSE is set.
    align 4
    log_bytes:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            movi @t0, typ.SYSPAGE_VA
            t1:32 = mem32[t0 + spg.RubySysPage.boot_flags]
            t1 &= spg.SYSPAGE_BOOT_VERBOSE
            if t1 == 0 then
                ret
            end
            if a0 == 0 then
                ret
            end
            if a1 == 0 then
                ret
            end
            if a2 == 0 then
                ret
            end
            a3 := a2
            a2 := a1
            a1 := a0
            a0 = sc.SYS_STREAM_WRITE
            a4 = 0
            a5 = 0
            tail_invoke usys.u_syscall5
        end

    // log_cstr(stream_h, cstr_ptr)
    // Computes bounded NUL-terminated length (<= 4096 B) and tail-invokes log_bytes
    // when SYSPAGE_BOOT_VERBOSE is set (zero syscalls & zero scan when quiet).
    align 4
    log_cstr:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let t0 @ abi.t0, t1 @ abi.t1
            movi @t0, typ.SYSPAGE_VA
            t1:32 = mem32[t0 + spg.RubySysPage.boot_flags]
            t1 &= spg.SYSPAGE_BOOT_VERBOSE
            if t1 == 0 then
                ret
            end
            if a0 == 0 then
                ret
            end
            if a1 == 0 then
                ret
            end
            a2 = 0
            movi @t1, LOG_CSTR_MAX_LEN
            while a2 <u t1 do
                t0 = mem8[a1 + a2]
                if t0 == 0 then
                    break
                end
                a2 += 1
            end
            tail_invoke log_bytes
        end
end
