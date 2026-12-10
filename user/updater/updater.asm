// user/updater/updater.asm — Native On-System Updater Command (`update.exe`, EXE_KIND_USER, 100% PIC)
// Spec: docs/spec/17-updates-and-versioning.md
// Dual-Arch (`sysv_x64` + `aapcs64`), `--emit exe`, 0 RWX pages, `--no-simd`, `contract`-proven, 0% idle CPU.
//
// Strict Privilege Separation:
//   - Spawns `/System/Toolchain/sapphire.exe` inside a bounded (64 MiB), zero-key sandbox `Job`
//     with strictly attenuated GeodeFS subtree handles (`std` RO, `src` RO, `Temp/rebuild` RW)
//     and ZERO signing keys.
//   - Delegates `SIG0_TRUST_LOCAL_REBUILD` signing strictly outside the compiler sandbox to the
//     isolated `signer.exe` authority over `H_UPD_SIGNER_CTL` (`SIGNER_MAGIC="RSG1"`), then
//     independently verifies the signed `EXE1` image via `exefmt.verify_sig0` before atomic install.
//
// Handle-Slot Contract (Discovered Dynamically via SYS_HANDLE_INSPECT):
//   Slot 0: H_SELF_PROC       — OBJ_PROC
//   Slot 1: H_SELF_SPACE      — OBJ_VMSPACE
//   Slot 2: H_SELF_JOB        — OBJ_JOB
//   Slot 3: H_UPD_GFS_ROOT    — OBJ_CHANNEL_END (Storage Protocol v1 root channel)
//   Slot 4: H_UPD_CONSOLE     — OBJ_BYTE_STREAM (matches overseer_handle_spawn H_PANE_CONSOLE)
//   Slot 5: H_UPD_SIGNER_CTL  — optional OBJ_CHANNEL_END to signer.exe (only when Slot 3 present)
//   Slot 6: H_UPD_OVERSEER_CTL— optional OBJ_CHANNEL_END to overseer, or fallback OBJ_BYTE_STREAM console
//   Slot 7: H_UPD_ARGS_VMO    — optional RO OBJ_VMOBJ: u64 argc + packed NUL-terminated UTF-8 strings
//                               (exact same layout as sapphire_ruby.asm; defaults to ["update", "status"])
//
// CLI Subcommands:
//   update status [dir]                         — inspect .exe freshness vs /System/Toolchain/std/manifest.kidx
//   update rebuild <src_rel_path> <out_rel_path>— snapshot, sandbox-compile, verify/sign, atomic replace
//   update run [dir]                            — snapshot & rebuild stale patch/minor .exe targets in [dir]
//   update rollback <snapshot_id>               — roll back ONLY /System subtree (/Home & /Settings preserved)
//   update snapshots                            — list GeodeFS volume snapshots

module_version 1, 0, 0

import "l0/types.asm" as typ
import "l0/errors.asm" as err
import "l0/ipc_types.asm" as ipc
import "l0/mm_types.asm" as mm
import "l0/sys_types.asm" as st
import "l0/trap_types.asm" as tt
import "l0/syscalls.asm" as sc
import "user/lib/system_calls.asm" as usys
import "user/gfs/protocol/storage_protocol.asm" as sproto
import "user/lib/storage.asm" as storage
import "std/mem.asm" as mem
import "std/str.asm" as str
import "std/hash/crc32c.asm" as crc
import "std/crypto/blake3.asm" as blake3
import "std/crypto/fe25519.asm" as fe
import "std/crypto/sha512.asm" as s512
import "std/crypto/ed25519.asm" as ed25519
import "exe/abi/exe.asm" as exe
import "exe/exe.asm" as exefmt

if_arch x86
    bits 64
    HOST_EXE_ARCH = exe.EXE_ARCH_X64
elseif_arch aarch64
    HOST_EXE_ARCH = exe.EXE_ARCH_ARM64
end

export _start

// ============================================================================
// Capability Handle Slots, Limits & Wire Protocol Constants
// ============================================================================

H_SELF_PROC               = (1 << 16) | 0
H_SELF_SPACE              = (1 << 16) | 1
H_SELF_JOB                = (1 << 16) | 2
H_UPD_GFS_ROOT            = (1 << 16) | 3
H_UPD_CONSOLE             = (1 << 16) | 4
H_UPD_SIGNER_CTL          = (1 << 16) | 5
H_UPD_OVERSEER_CTL        = (1 << 16) | 6
H_UPD_ARGS_VMO            = (1 << 16) | 7

ARGS_VMO_MAX_BYTES        = 16384
ARGS_MAX_COUNT            = 64
CON_WRITE_CHUNK_MAX       = 4096
MAX_IMAGE_BYTES           = 16777216            // 16 MiB hard cap per EXE1 image
MAX_KIDX_BYTES            = 4194304             // 4 MiB hard cap for manifest.kidx
MAX_PATH_BYTES            = 255
MAX_STALE_TARGETS         = 32

SANDBOX_MEM_LIMIT         = 67108864            // 64 MiB bounded compiler sandbox quota
SANDBOX_MAX_HANDLES       = 64
SANDBOX_STACK_BYTES       = 262144              // 256 KiB stack for sapphire.exe

GFS_RIGHTS_RO             = typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT | typ.RIGHT_ENUMERATE
GFS_RIGHTS_RW             = GFS_RIGHTS_RO | typ.RIGHT_WRITE | typ.RIGHT_FLUSH
CHAN_IPC_RIGHTS           = typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_WAIT | typ.RIGHT_INSPECT | typ.RIGHT_TRANSFER
CON_DUP_RIGHTS            = typ.RIGHT_WRITE | typ.RIGHT_WAIT | typ.RIGHT_INSPECT
VMO_RO_RIGHTS             = typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT

// Isolated Signer RPC constants (must match user/signer/signer.asm)
SIGNER_MAGIC              = 0x31475352          // "RSG1" LE
SIGNER_OP_SIGN_LOCAL      = 1
SIGNER_OP_VERIFY          = 2
SIGNER_OP_GET_PUBKEY      = 3

// KIDX binary stdlib manifest constants (must match sapphire std-manifest)
KIDX_MAGIC                = 0x5844494B          // "KIDX" LE
KIDX_VERSION              = 1

// Freshness classification codes
ST_FRESH                  = 0
ST_STALE_PATCH            = 1
ST_STALE_MINOR            = 2
ST_STALE_MAJOR            = 3
ST_LEGACY                 = 4
ST_INVALID                = 5

// ============================================================================
// Frozen Wire & Internal Structures (Compile-Time Layout Proofs)
// ============================================================================

struct SignerRequest, layout=c
    magic:      u32                             // +0x00  SIGNER_MAGIC ("RSG1")
    op:         u16                             // +0x04  SIGNER_OP_*
    flags:      u16                             // +0x06  0
    in_len:     u64                             // +0x08  input unsigned EXE1 byte length
    req_trust:  u32                             // +0x10
    reserved:   u32                             // +0x14  must be 0
    pubkey:     u8[32]                          // +0x18
    pad:        u64                             // +0x38  must be 0
end
assert SignerRequest.SIZE == 64

struct SignerReply, layout=c
    magic:      u32                             // +0x00  SIGNER_MAGIC ("RSG1")
    status:     i32                             // +0x04  err.OK or canonical negative err
    out_len:    u64                             // +0x08  signed EXE1 byte length
    trust_tier: u32                             // +0x10  SIG0_TRUST_*
    flags:      u32                             // +0x14
    pubkey:     u8[32]                          // +0x18
    key_id:     u8[32]                          // +0x38
end
assert SignerReply.SIZE == 88

struct KidxHeader, layout=c
    magic:          u32                         // +0x00  "KIDX"
    version:        u32                         // +0x04  1
    entry_count:    u32                         // +0x08
    str_pool_bytes: u32                         // +0x0C
    stdlib_major:   u16                         // +0x10
    stdlib_minor:   u16                         // +0x12
    stdlib_patch:   u16                         // +0x14
    stdlib_pre:     u16                         // +0x16
    stdlib_merkle:  u8[32]                      // +0x18
end
assert KidxHeader.SIZE == 56
assert KidxHeader.entry_count == 8
assert KidxHeader.str_pool_bytes == 12
assert KidxHeader.stdlib_merkle == 24

struct KidxEntry, layout=c
    path_off:  u32                              // +0x00  offset into KIDX string pool
    path_len:  u32                              // +0x04  byte length (excluding NUL)
    ver_major: u16                              // +0x08
    ver_minor: u16                              // +0x0A
    ver_patch: u16                              // +0x0C
    ver_pre:   u16                              // +0x0E
    blake3:    u8[32]                           // +0x10
end
assert KidxEntry.SIZE == 48
assert KidxEntry.ver_major == 8
assert KidxEntry.ver_minor == 10
assert KidxEntry.ver_patch == 12
assert KidxEntry.blake3 == 16

struct ExeInspectResult, layout=c
    status:       u64                           // +0x00  ST_*
    has_build_id: u64                           // +0x08  1 if DBG0.build_id present
    has_sig0:     u64                           // +0x10  1 if SIG0 present
    src_len:      u64                           // +0x18  discovered local .asm source path len (0 if none)
    build_id:     u8[32]                        // +0x20  DBG0.build_id
    src_path:     u8[256]                       // +0x40  NUL-terminated local .asm source path from DEP0
end
assert ExeInspectResult.SIZE == 320

struct StaleTarget, layout=c
    src_len:  u64                               // +0x00
    out_len:  u64                               // +0x08
    src_path: u8[256]                           // +0x10
    out_path: u8[256]                           // +0x110
end
assert StaleTarget.SIZE == 528

// ============================================================================
// Machine-Checked Routine Contracts (--no-simd, dual-arch)
// ============================================================================

contract align_up_page
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.ret0, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract udivmod10
    inputs    abi.arg0
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.ret1, abi.t0, flags
    stack_max 0
    stack_net 0
end

contract close_handle_if_valid
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 48
    stack_net 0
end

contract unmap_and_close_vmo
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 96
    stack_net 0
end

contract wait_object_signal
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

contract con_write_all
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 384
    stack_net 0
end

contract con_write_cstr
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 448
    stack_net 0
end

contract con_write_u64
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 512
    stack_net 0
end

contract con_write_i64
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 576
    stack_net 0
end

contract con_write_hex
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 576
    stack_net 0
end

contract parse_u64_dec
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg2, abi.arg3, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract ends_with_suffix
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract path_has_dotdot
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract join_path_2
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 160
    stack_net 0
end

contract discover_handles
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 96
    stack_net 0
end

contract load_args
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 160
    stack_net 0
end

contract load_kidx_manifest
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 6656
    stack_net 0
end

contract kidx_find_entry
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 160
    stack_net 0
end

contract inspect_exe_object
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 2560
    stack_net 0
end

contract ensure_dir_child
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 6656
    stack_net 0
end

contract load_sealed_exe_from_gfs
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 6656
    stack_net 0
end

contract build_sapphire_args_vmo
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

contract spawn_sapphire_sandbox
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 2048
    stack_net 0
end

contract signer_rpc_exchange
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 640
    stack_net 0
end

contract signer_sign_and_verify
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 5632
    stack_net 0
end

contract print_usage
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 512
    stack_net 0
end

contract cmd_status
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 7168
    stack_net 0
end

contract rebuild_single
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 8192
    stack_net 0
end

contract cmd_run
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 9216
    stack_net 0
end

contract cmd_rollback
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 6656
    stack_net 0
end

contract cmd_snapshots
    inputs    none
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 6656
    stack_net 0
end

// ============================================================================
// Read-Only Data
// ============================================================================

region rodata, alloc, align=16
    emit crc.rodata
    emit s512.rodata
    emit ed25519.rodata

    hex_digits:          byte "0123456789abcdef"

    str_def_arg0:        byte "update", 0
    str_def_arg1:        byte "status", 0

    str_cmd_status:      byte "status", 0
    str_cmd_rebuild:     byte "rebuild", 0
    str_cmd_run:         byte "run", 0
    str_cmd_rollback:    byte "rollback", 0
    str_cmd_snapshots:   byte "snapshots", 0
    str_cmd_help:        byte "help", 0
    str_cmd_hflag:       byte "-h", 0
    str_cmd_helpflag:    byte "--help", 0

    str_def_dir:         byte "System/Commands", 0
    str_kidx_path:       byte "System/Toolchain/std/manifest.kidx", 0
    str_std_dir:         byte "System/Toolchain/std", 0
    str_sapphire_exe:    byte "System/Toolchain/sapphire.exe", 0
    str_sources_dir:     byte "System/Sources", 0
    str_sources_pfx:     byte "System/Sources/", 0
    str_temp_dir:        byte "Temp", 0
    str_rebuild_leaf:    byte "rebuild", 0
    str_temp_rebuild:    byte "Temp/rebuild", 0
    str_system_subtree:  byte "System", 0
    str_snap_pre:        byte "pre-update", 0
    str_suf_exe:         byte ".exe", 0
    str_suf_asm:         byte ".asm", 0

    str_tc_arg0:         byte "sapphire", 0
    str_tc_arg1:         byte "build", 0
    str_tc_arg2:         byte "--emit", 0
    str_tc_arg3:         byte "exe", 0
    str_tc_arg4:         byte "--target", 0
if_arch x86
    str_tc_target:       byte "sysv_x64", 0
elseif_arch aarch64
    str_tc_target:       byte "aapcs64", 0
end
    str_tc_arg6:         byte "--prune", 0
    str_tc_arg7:         byte "-o", 0
    str_sandbox_name:    byte "sapphire-sandbox", 0

    str_st_fresh:        byte "FRESH", 0
    str_st_patch:        byte "STALE_PATCH", 0
    str_st_minor:        byte "STALE_MINOR", 0
    str_st_major:        byte "STALE_MAJOR", 0
    str_st_legacy:       byte "LEGACY", 0
    str_st_invalid:      byte "INVALID", 0

    str_sep2:            byte "  ", 0
    str_bid_pfx:         byte "  build_id=", 0
    str_bid_none:        byte "none", 0
    str_signed:          byte "  signed\n", 0
    str_unsigned:        byte "  unsigned\n", 0
    str_nl:              byte "\n", 0
    str_minus:           byte "-", 0

    msg_usage:           byte "usage: update <status [dir] | rebuild <src> <out> | run [dir] | rollback <snapshot_id> | snapshots>\n", 0
    msg_no_gfs:          byte "update: storage root capability (slot 3) not granted\n", 0
    msg_no_kidx:         byte "update: failed to load /System/Toolchain/std/manifest.kidx (err=", 0
    msg_dir_err:         byte "update: cannot open directory (err=", 0
    msg_list_err:        byte "update: directory listing failed (err=", 0
    msg_bad_path:        byte "update: invalid path\n", 0
    msg_src_not_found:   byte "update: source not found: ", 0
    msg_snap_ok:         byte "snapshot created: id=", 0
    msg_snap_err:        byte "update: snapshot_create failed (err=", 0
    msg_sandbox_err:     byte "update: sandboxed sapphire rebuild failed (err=", 0
    msg_sapphire_rc:     byte "update: sapphire exited with code ", 0
    msg_bad_new_exe:     byte "update: rebuilt image failed EXE1 validation (err=", 0
    msg_noop_equiv:      byte ": NOOP_EQUIVALENT (build_id unchanged, skipped)\n", 0
    msg_sign_err:        byte "update: signer RPC / SIG0 verification failed (err=", 0
    msg_install_err:     byte "update: atomic install failed (err=", 0
    msg_installed_pfx:   byte "installed: ", 0
    msg_installed_mid:   byte " (", 0
    msg_installed_sig:   byte " bytes, signed)\n", 0
    msg_installed_uns:   byte " bytes, unsigned)\n", 0
    msg_major_blocked:   byte "BLOCKED (STALE_MAJOR): ", 0
    msg_run_all_fresh:   byte "update: all targets fresh\n", 0
    msg_run_blocked_cnt: byte "update: blocked major-bump targets: ", 0
    msg_rb_bad_id:       byte "update: invalid snapshot_id\n", 0
    msg_rb_ok_1:         byte "rolled back /System to snapshot ", 0
    msg_rb_ok_2:         byte " (/Home and /Settings preserved)\n", 0
    msg_rb_err:          byte "update: rollback failed (err=", 0
    msg_snaps_err:       byte "update: snapshot_list failed (err=", 0
    msg_snaps_none:      byte "(no snapshots)\n", 0
    msg_snap_row_id:     byte "id=", 0
    msg_snap_row_gen:    byte "  gen=", 0
    msg_snap_row_name:   byte "  name=", 0
    msg_err_close:       byte ")\n", 0
end

// ============================================================================
// Mutable Zero-Initialized State (.bss, keeps stack usage small & deterministic)
// ============================================================================

region bss, write, nobits, align=16
    g_gfs_root_h:        reserve u64[1], align=8
    g_console_h:         reserve u64[1], align=8
    g_signer_ctl_h:      reserve u64[1], align=8
    g_overseer_ctl_h:    reserve u64[1], align=8
    g_args_vmo_h:        reserve u64[1], align=8
    g_gfs_port:          reserve u64[1], align=8

    g_argc:              reserve u64[1], align=8
    g_argv:              reserve u64[ARGS_MAX_COUNT], align=8
    g_args_buf:          reserve u8[ARGS_VMO_MAX_BYTES], align=8

    g_dir_buf:           reserve u8[4096], align=16
    g_snap_buf:          reserve u8[4096], align=16
    g_inspect_res:       reserve u8[ExeInspectResult.SIZE], align=16

    g_path_tmp0:         reserve u8[512], align=8
    g_path_tmp1:         reserve u8[512], align=8
    g_path_tmp2:         reserve u8[512], align=8
    g_old_bid:           reserve u8[32], align=8

    g_stale_count:       reserve u64[1], align=8
    g_stale_queue:       reserve u8[MAX_STALE_TARGETS * StaleTarget.SIZE], align=16
end

// ============================================================================
// Executable Code
// ============================================================================

region text, alloc, exec, align=16

    // ------------------------------------------------------------------------
    // Low-Level Utility, Handle, Wait & Formatting Helpers
    // ------------------------------------------------------------------------

    // align_up_page(arg0=bytes) -> ret0=page-aligned bytes (4096 if 0; 0 on overflow)
    align 4
    align_up_page:
        do
            let n @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if n == 0 then
                movi @r0, typ.PAGE_SIZE
                ret
            end
            t1 := n
            movi @t0, typ.PAGE_OFFSET_MASK
            r0 := t1
            r0 += t0
            if r0 <u t1 then
                r0 = 0
                ret
            end
            movi @t0, typ.PAGE_MASK
            r0 &= t0
            ret
        end

    // udivmod10(arg0=val) -> (ret0=val/10, ret1=val%10), integer-only dual-arch
    align 4
    udivmod10:
if_arch x86
        mov rax, rdi
        xor edx, edx
        mov ecx, 10
        div rcx
        ret
elseif_arch aarch64
        mov x2, #10
        udiv x1, x0, x2
        msub x2, x1, x2, x0
        mov x0, x1
        mov x1, x2
        ret
end

    // close_handle_if_valid(arg0=handle)
    align 4
    close_handle_if_valid:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            if a0 == 0 then
                ret
            end
            frame save abi.lr, align 16
                a1 := a0
                a0 = sc.SYS_HANDLE_CLOSE
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // unmap_and_close_vmo(arg0=vmo_h, arg1=va, arg2=aligned_len)
    align 4
    unmap_and_close_vmo:
        do
            let vmo_s @ abi.s0, va_s @ abi.s1, aln_s @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                vmo_s := a0
                va_s := a1
                aln_s := a2
                if va_s ~= 0 then
                    if aln_s ~= 0 then
                        a0 = sc.SYS_VM_UNMAP
                        movi @a1, H_SELF_SPACE
                        a2 := va_s
                        a3 := aln_s
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                    end
                end
                a0 := vmo_s
                invoke close_handle_if_valid
            end
            ret
        end

    // wait_object_signal(arg0=obj_h, arg1=sig_mask) -> (ret0=err, ret1=ready_mask)
    // Uses a scoped 2-slot Port for 0% idle CPU wakeups without leaking PortBindRec credits.
    align 4
    wait_object_signal:
        do
            let obj_h @ abi.s0, sigs @ abi.s1, port_h @ abi.s2, res_err @ abi.s3, ready_mask @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ev: u8[ipc.PortEvent.SIZE]), align 16
                obj_h := a0
                sigs := a1
                port_h = 0
                ready_mask = 0

                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_SELF_JOB
                a2 = 2
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    res_err := r1
                    goto .done
                end
                port_h := r0

                a0 = sc.SYS_PORT_BIND
                a1 := port_h
                a2 := obj_h
                a3 := sigs
                a4 = 1
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    res_err := r1
                    goto .close_port
                end

                a0 = sc.SYS_PORT_WAIT
                a1 := port_h
                addr_stack @a2, frame.ev
                a3 = 1
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    res_err := r1
                    goto .close_port
                end
                addr_stack @t0, frame.ev
                ready_mask = mem64[t0 + ipc.PortEvent.result0]
                res_err = err.OK

            .close_port:
                a0 := port_h
                invoke close_handle_if_valid
            .done:
                r0 := res_err
                r1 := ready_mask
            end
            ret
        end

    // con_write_all(arg0=ptr, arg1=len)
    // Writes bytes to discovered g_console_h, blocking via wait_object_signal on ERR_AGAIN (0% idle CPU).
    align 4
    con_write_all:
        do
            let ptr @ abi.s0, rem @ abi.s1, con_h @ abi.s2, chunk @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            if a0 == 0 then
                ret
            end
            if a1 == 0 then
                ret
            end
            addr @t0, g_console_h
            t0 = mem64[t0]
            if t0 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                ptr := a0
                rem := a1
                con_h := t0
                while rem ~= 0 do
                    chunk := rem
                    movi @t0, CON_WRITE_CHUNK_MAX
                    if chunk >u t0 then
                        chunk := t0
                    end
                    a0 = sc.SYS_STREAM_WRITE
                    a1 := con_h
                    a2 := ptr
                    a3 := chunk
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        if r0 == 0 then
                            break
                        end
                        ptr += r0
                        rem -= r0
                    else
                        movi @t0, err.ERR_AGAIN
                        if r1 == t0 then
                            a0 := con_h
                            a1 = ipc.SIG_WRITABLE | ipc.SIG_PEER_CLOSED
                            invoke wait_object_signal
                            if r0 ~= err.OK then
                                break
                            end
                            t0 := r1
                            t0 &= ipc.SIG_PEER_CLOSED
                            if t0 ~= 0 then
                                break
                            end
                        else
                            break
                        end
                    end
                end
            end
            ret
        end

    // con_write_cstr(arg0=cstr)
    align 4
    con_write_cstr:
        do
            let s @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0
            if a0 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, align 16
                s := a0
                invoke str.len
                if r0 ~= 0 then
                    a1 := r0
                    a0 := s
                    invoke con_write_all
                end
            end
            ret
        end

    // con_write_u64(arg0=val)
    align 4
    con_write_u64:
        do
            let val @ abi.s0, cnt @ abi.s1, i @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(rev: u8[24], out: u8[24]), align 16
                val := a0
                cnt = 0
                if val == 0 then
                    addr_stack @a0, frame.out
                    t0 = '0'
                    mem8[a0] = t0
                    a1 = 1
                    invoke con_write_all
                    goto .done
                end
                while val ~= 0 do
                    a0 := val
                    invoke udivmod10
                    val := r0
                    r1 += '0'
                    addr_stack @t0, frame.rev
                    mem8[t0 + cnt] = r1
                    cnt += 1
                end
                i = 0
                while i <u cnt do
                    addr_stack @t0, frame.rev
                    t1 := cnt
                    t1 -= 1
                    t1 -= i
                    t0 = mem8[t0 + t1]
                    addr_stack @a0, frame.out
                    mem8[a0 + i] = t0
                    i += 1
                end
                addr_stack @a0, frame.out
                a1 := cnt
                invoke con_write_all
            .done:
            end
            ret
        end

    // con_write_i64(arg0=val)
    align 4
    con_write_i64:
        do
            let val @ abi.s0
            let a0 @ abi.arg0, t0 @ abi.t0
            frame save abi.lr, abi.s0, align 16
                val := a0
                if val <s 0 then
                    addr @a0, str_minus
                    invoke con_write_cstr
                    t0 = 0
                    t0 -= val
                    val := t0
                end
                a0 := val
                invoke con_write_u64
            end
            ret
        end

    // con_write_hex(arg0=ptr, arg1=nbytes) — prints up to 32 bytes as lowercase hex
    align 4
    con_write_hex:
        do
            let ptr @ abi.s0, n @ abi.s1, i @ abi.s2, tbl @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0, t1 @ abi.t1
            if a0 == 0 then
                ret
            end
            if a1 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(hbuf: u8[64]), align 16
                ptr := a0
                n := a1
                if n >u 32 then
                    n = 32
                end
                addr @tbl, hex_digits
                i = 0
                while i <u n do
                    t0 = mem8[ptr + i]
                    t1 := t0
                    t1 >>= 4
                    t1 = mem8[tbl + t1]
                    a0 := i
                    a0 <<= 1
                    addr_stack @a1, frame.hbuf
                    mem8[a1 + a0] = t1
                    t0 &= 15
                    t0 = mem8[tbl + t0]
                    a0 += 1
                    mem8[a1 + a0] = t0
                    i += 1
                end
                addr_stack @a0, frame.hbuf
                a1 := n
                a1 <<= 1
                invoke con_write_all
            end
            ret
        end

    // parse_u64_dec(arg0=ptr, arg1=len) -> (ret0=val, ret1=1_ok/0_err)
    align 4
    parse_u64_dec:
        do
            let ptr @ abi.arg0, len @ abi.arg1, idx @ abi.arg2, acc @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            if ptr == 0 then
                r0 = 0
                r1 = 0
                ret
            end
            if len == 0 then
                r0 = 0
                r1 = 0
                ret
            end
            if len >u 20 then
                r0 = 0
                r1 = 0
                ret
            end
            acc = 0
            idx = 0
            while idx <u len do
                t0 = mem8[ptr + idx]
                if t0 <u '0' then
                    r0 = 0
                    r1 = 0
                    ret
                end
                if t0 >u '9' then
                    r0 = 0
                    r1 = 0
                    ret
                end
                t0 -= '0'
                // Check overflow before acc * 10 + digit: max_before_mul = 1844674407370955161
                movi @t1, 1844674407370955161
                if acc >u t1 then
                    r0 = 0
                    r1 = 0
                    ret
                end
                if acc == t1 then
                    if t0 >u 5 then
                        r0 = 0
                        r1 = 0
                        ret
                    end
                end
                t1 := acc
                t1 <<= 3
                acc <<= 1
                acc += t1
                acc += t0
                idx += 1
            end
            r0 := acc
            r1 = 1
            ret
        end

    // ends_with_suffix(arg0=ptr, arg1=len, arg2=suf_ptr, arg3=suf_len) -> ret0=1/0
    align 4
    ends_with_suffix:
        do
            let p @ abi.arg0, n @ abi.arg1, suf_p @ abi.arg2, suf_n @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if p == 0 then
                r0 = 0
                ret
            end
            if n <=u suf_n then
                r0 = 0
                ret
            end
            p += n
            p -= suf_n
            n = 0
            while n <u suf_n do
                t0 = mem8[p + n]
                t1 = mem8[suf_p + n]
                if t0 ~= t1 then
                    r0 = 0
                    ret
                end
                n += 1
            end
            r0 = 1
            ret
        end

    // path_has_dotdot(arg0=ptr, arg1=len) -> ret0=1 if invalid/contains '..' or NUL, else 0
    align 4
    path_has_dotdot:
        do
            let p @ abi.arg0, n @ abi.arg1, idx @ abi.arg2, seg_start @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if p == 0 then
                r0 = 1
                ret
            end
            idx = 0
            seg_start = 1
            while idx <u n do
                t0 = mem8[p + idx]
                if t0 == 0 then
                    r0 = 1
                    ret
                end
                if seg_start ~= 0 then
                    if t0 == '.' then
                        t1 := idx
                        t1 += 1
                        if t1 <u n then
                            t0 = mem8[p + t1]
                            if t0 == '.' then
                                t1 += 1
                                if t1 == n then
                                    r0 = 1
                                    ret
                                end
                                t0 = mem8[p + t1]
                                if t0 == '/' then
                                    r0 = 1
                                    ret
                                end
                            end
                        end
                    end
                end
                t0 = mem8[p + idx]
                if t0 == '/' then
                    seg_start = 1
                else
                    seg_start = 0
                end
                idx += 1
            end
            r0 = 0
            ret
        end

    // join_path_2(arg0=a_ptr, arg1=a_len, arg2=b_ptr, arg3=b_len, arg4=dst, arg5=cap) -> ret0=out_len (0 on overflow)
    // Writes NUL-terminated "<a>/<b>" (or "<b>" if a_len==0) into dst.
    align 4
    join_path_2:
        do
            let lhs_p @ abi.s0, lhs_n @ abi.s1, rhs_p @ abi.s2, rhs_n @ abi.s3, dst @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(cap: u64), align 16
                lhs_p := a0
                lhs_n := a1
                rhs_p := a2
                rhs_n := a3
                dst := a4
                mem64[stack + frame.cap] = a5

                if lhs_n == 0 then
                    t0 := rhs_n
                    t0 += 1
                    if t0 <u rhs_n then
                        r0 = 0
                        goto .done
                    end
                    t1 = mem64[stack + frame.cap]
                    if t0 >u t1 then
                        r0 = 0
                        goto .done
                    end
                    a0 := dst
                    a1 := rhs_p
                    a2 := rhs_n
                    invoke mem.copy
                    t0 = 0
                    mem8[dst + rhs_n] = t0
                    r0 := rhs_n
                    goto .done
                end

                // Check lhs_n + 1 + rhs_n + 1 <= cap
                t0 := lhs_n
                t0 += rhs_n
                if t0 <u lhs_n then
                    r0 = 0
                    goto .done
                end
                t0 += 2
                if t0 <u 2 then
                    r0 = 0
                    goto .done
                end
                t1 = mem64[stack + frame.cap]
                if t0 >u t1 then
                    r0 = 0
                    goto .done
                end

                a0 := dst
                a1 := lhs_p
                a2 := lhs_n
                invoke mem.copy

                t1 = '/'
                mem8[dst + lhs_n] = t1

                a0 := dst
                a0 += lhs_n
                a0 += 1
                a1 := rhs_p
                a2 := rhs_n
                invoke mem.copy

                t0 := lhs_n
                t0 += 1
                t0 += rhs_n
                t1 = 0
                mem8[dst + t0] = t1
                r0 := t0
            .done:
            end
            ret
        end

    // ------------------------------------------------------------------------
    // Handle Discovery & Argument Block Loader
    // ------------------------------------------------------------------------

    // discover_handles()
    // Probes Slots 3..7 via SYS_HANDLE_INSPECT so update.exe works seamlessly both interactively
    // from shell (overseer_handle_spawn: Slot 4 = H_PANE_CONSOLE, Slot 5 = H_PANE_CTL) AND when
    // orchestrated by overseer/test harnesses (Slot 3 = GFS root, Slot 4/6 = console, Slot 5 = signer,
    // Slot 6 = overseer, Slot 7 = RO args VMO).
    align 4
    discover_handles:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                // Slot 3: H_UPD_GFS_ROOT (OBJ_CHANNEL_END)
                a0 = sc.SYS_HANDLE_INSPECT
                movi @a1, H_UPD_GFS_ROOT
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    r0 &= 0xffff
                    if r0 == typ.OBJ_CHANNEL_END then
                        addr @t0, g_gfs_root_h
                        movi @t1, H_UPD_GFS_ROOT
                        mem64[t0] = t1
                    end
                end

                // Slot 4: H_UPD_CONSOLE (OBJ_BYTE_STREAM, matches overseer_handle_spawn Slot 4)
                a0 = sc.SYS_HANDLE_INSPECT
                movi @a1, H_UPD_CONSOLE
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    r0 &= 0xffff
                    if r0 == typ.OBJ_BYTE_STREAM then
                        addr @t0, g_console_h
                        movi @t1, H_UPD_CONSOLE
                        mem64[t0] = t1
                    end
                end

                // Slot 5: H_UPD_SIGNER_CTL (OBJ_CHANNEL_END) — only bind when Slot 3 (GFS root)
                // is present so interactive shell's Slot 5 (H_PANE_CTL) is never mistaken for signer.exe!
                addr @t0, g_gfs_root_h
                t0 = mem64[t0]
                if t0 ~= 0 then
                    a0 = sc.SYS_HANDLE_INSPECT
                    movi @a1, H_UPD_SIGNER_CTL
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        r0 &= 0xffff
                        if r0 == typ.OBJ_CHANNEL_END then
                            addr @t0, g_signer_ctl_h
                            movi @t1, H_UPD_SIGNER_CTL
                            mem64[t0] = t1
                        end
                    end
                end

                // Slot 6: H_UPD_OVERSEER_CTL (OBJ_CHANNEL_END) OR fallback console (OBJ_BYTE_STREAM)
                a0 = sc.SYS_HANDLE_INSPECT
                movi @a1, H_UPD_OVERSEER_CTL
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    r0 &= 0xffff
                    if r0 == typ.OBJ_CHANNEL_END then
                        addr @t0, g_overseer_ctl_h
                        movi @t1, H_UPD_OVERSEER_CTL
                        mem64[t0] = t1
                    elseif r0 == typ.OBJ_BYTE_STREAM then
                        addr @t0, g_console_h
                        t1 = mem64[t0]
                        if t1 == 0 then
                            movi @t1, H_UPD_OVERSEER_CTL
                            mem64[t0] = t1
                        end
                    end
                end

                // Slot 7: H_UPD_ARGS_VMO (OBJ_VMOBJ, exact same slot as sapphire_ruby.asm)
                a0 = sc.SYS_HANDLE_INSPECT
                movi @a1, H_UPD_ARGS_VMO
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    r0 &= 0xffff
                    if r0 == typ.OBJ_VMOBJ then
                        addr @t0, g_args_vmo_h
                        movi @t1, H_UPD_ARGS_VMO
                        mem64[t0] = t1
                    end
                end
            end
            ret
        end

    // load_args()
    // Parses u64 argc + packed NUL-terminated UTF-8 strings from H_UPD_ARGS_VMO into g_argc / g_argv[].
    // Defaults to ["update", "status"] when Slot 7 is absent or malformed.
    align 4
    load_args:
        do
            let s_va @ abi.s0, s_mlen @ abi.s1, s_argc @ abi.s2, s_dlen @ abi.s3, s_buf @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                addr @t0, g_args_vmo_h
                t0 = mem64[t0]
                if t0 == 0 then
                    goto .fallback
                end

                // Probe mapping sizes from 16 KiB down to 4 KiB (handles 1..4 page VMOs)
                s_va = 0
                movi @s_mlen, ARGS_VMO_MAX_BYTES
                while s_mlen ~= 0 do
                    movi @a0, H_SELF_SPACE
                    a1 = 0
                    addr @t0, g_args_vmo_h
                    a2 = mem64[t0]
                    a3 = 0
                    a4 := s_mlen
                    a5 = mm.VM_PROT_READ
                    invoke usys.u_sys_vm_map
                    if r1 == err.OK then
                        s_va := r0
                        break
                    end
                    movi @t0, typ.PAGE_SIZE
                    s_mlen -= t0
                end
                if s_va == 0 then
                    goto .fallback
                end

                s_argc = mem64[s_va]
                if s_argc == 0 then
                    goto .unmap_fallback
                end
                if s_argc >u ARGS_MAX_COUNT then
                    goto .unmap_fallback
                end

                // Validate all s_argc NUL-terminated strings lie strictly inside [8..s_mlen)
                a0 = 8
                a1 = 0
                while a1 <u s_argc do
                    if a0 >=u s_mlen then
                        goto .unmap_fallback
                    end
                    while a0 <u s_mlen do
                        t0 = mem8[s_va + a0]
                        if t0 == 0 then
                            break
                        end
                        a0 += 1
                    end
                    if a0 >=u s_mlen then
                        goto .unmap_fallback
                    end
                    a0 += 1
                    a1 += 1
                end

                s_dlen := a0
                s_dlen -= 8
                movi @t0, ARGS_VMO_MAX_BYTES
                if s_dlen >=u t0 then
                    goto .unmap_fallback
                end

                addr @s_buf, g_args_buf
                a0 := s_buf
                a1 := s_va
                a1 += 8
                a2 := s_dlen
                invoke mem.copy
                t0 = 0
                mem8[s_buf + s_dlen] = t0

                // Unmap H_UPD_ARGS_VMO immediately after snapshot copy
                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_SELF_SPACE
                a2 := s_va
                a3 := s_mlen
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5

                // Populate g_argv[0..s_argc-1]
                a0 = 0
                a1 := s_buf
                addr @t0, g_argv
                while a0 <u s_argc do
                    t1 := a0
                    t1 <<= 3
                    mem64[t0 + t1] = a1
                    a2 = mem8[a1]
                    while a2 ~= 0 do
                        a1 += 1
                        a2 = mem8[a1]
                    end
                    a1 += 1
                    a0 += 1
                end
                addr @t0, g_argc
                mem64[t0] = s_argc
                goto .done

            .unmap_fallback:
                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_SELF_SPACE
                a2 := s_va
                a3 := s_mlen
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5

            .fallback:
                addr @t0, g_argv
                addr @t1, str_def_arg0
                mem64[t0 + 0] = t1
                addr @t1, str_def_arg1
                mem64[t0 + 8] = t1
                addr @t0, g_argc
                t1 = 2
                mem64[t0] = t1
            .done:
            end
            ret
        end

    // ------------------------------------------------------------------------
    // KIDX Stdlib Manifest Loader & Binary Search + EXE1/DEP0/SIG0 Inspector
    // ------------------------------------------------------------------------

    // load_kidx_manifest(arg0=out_vmo, arg1=out_va, arg2=out_len, arg3=out_aln) -> ret0=err
    align 4
    load_kidx_manifest:
        do
            let out_vmo @ abi.s0, out_va @ abi.s1, out_len @ abi.s2, out_aln @ abi.s3, fvmo @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(fva: u64, fsize: u64, faln: u64, vtmp: u64, oinfo: u8[sproto.ObjectInfo.SIZE]), align 16
                out_vmo := a0
                out_va := a1
                out_len := a2
                out_aln := a3
                fvmo = 0
                t0 = 0
                mem64[stack + frame.fva] = t0
                mem64[out_vmo] = t0
                mem64[out_va] = t0
                mem64[out_len] = t0
                mem64[out_aln] = t0
                mem64[stack + frame.faln] = t0

                addr @t0, g_gfs_root_h
                a0 = mem64[t0]
                addr @a1, g_gfs_port
                a2 = 0
                addr @a3, str_kidx_path
                a4 = 34                         // len("System/Toolchain/std/manifest.kidx")
                addr_stack @a5, frame.oinfo
                invoke storage.open_path
                if r0 ~= err.OK then
                    goto .done
                end

                addr_stack @t0, frame.oinfo
                t1 = mem16[t0 + sproto.ObjectInfo.kind]
                if t1 ~= sproto.OBJECT_KIND_FILE then
                    movi @r0, err.ERR_INVAL
                    goto .done
                end
                t1 = mem64[t0 + sproto.ObjectInfo.size_bytes]
                if t1 <u KidxHeader.SIZE then
                    movi @r0, err.ERR_INVAL
                    goto .done
                end
                movi @a4, MAX_KIDX_BYTES
                if t1 >u a4 then
                    movi @r0, err.ERR_RANGE
                    goto .done
                end
                mem64[stack + frame.fsize] = t1

                a0 := t1
                invoke align_up_page
                if r0 == 0 then
                    movi @r0, err.ERR_RANGE
                    goto .done
                end
                mem64[stack + frame.faln] = r0

                addr @t0, g_gfs_root_h
                a0 = mem64[t0]
                addr @a1, g_gfs_port
                addr_stack @t1, frame.oinfo
                a2 = mem64[t1 + sproto.ObjectInfo.object_id]
                addr_stack @a3, frame.vtmp
                invoke storage.map_file_as_memory
                if r0 ~= err.OK then
                    goto .done
                end
                fvmo = mem64[stack + frame.vtmp]

                movi @a0, H_SELF_SPACE
                a1 = 0
                a2 := fvmo
                a3 = 0
                a4 = mem64[stack + frame.faln]
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    mem64[stack + frame.vtmp] = r1
                    a0 := fvmo
                    invoke close_handle_if_valid
                    r0 = mem64[stack + frame.vtmp]
                    goto .done
                end
                mem64[stack + frame.fva] = r0

                // Validate KIDX header magic, version, and overflow-safe section bounds
                a3 := r0
                t0:32 = mem32[a3 + KidxHeader.magic]
                movi @t1:32, KIDX_MAGIC
                if t0:32 ~= t1:32 then
                    goto .fail_inval
                end
                t0:32 = mem32[a3 + KidxHeader.version]
                if t0:32 ~= KIDX_VERSION then
                    goto .fail_inval
                end
                a0:32 = mem32[a3 + KidxHeader.entry_count]
                movi @t0, 65536
                if a0 >u t0 then
                    goto .fail_inval
                end
                // total = 56 + entry_count * 48 + str_pool_bytes <= fsize
                t0 := a0
                t0 <<= 5
                t1 := a0
                t1 <<= 4
                t0 += t1
                t0 += KidxHeader.SIZE
                a1:32 = mem32[a3 + KidxHeader.str_pool_bytes]
                t1 := t0
                t1 += a1
                if t1 <u t0 then
                    goto .fail_inval
                end
                a2 = mem64[stack + frame.fsize]
                if t1 >u a2 then
                    goto .fail_inval
                end

                mem64[out_vmo] = fvmo
                mem64[out_va] = a3
                mem64[out_len] = a2
                t0 = mem64[stack + frame.faln]
                mem64[out_aln] = t0
                r0 = err.OK
                goto .done

            .fail_inval:
                a0 := fvmo
                a1 = mem64[stack + frame.fva]
                a2 = mem64[stack + frame.faln]
                invoke unmap_and_close_vmo
                movi @r0, err.ERR_INVAL
            .done:
            end
            ret
        end

    // kidx_find_entry(arg0=kidx_va, arg1=kidx_len, arg2=path_ptr, arg3=path_len) -> ret0=KidxEntry*_or_0
    // Binary search over sorted 48-byte KIDX entries with strict pool bounds validation.
    align 4
    kidx_find_entry:
        do
            let kva @ abi.s0, pool_p @ abi.s1, pool_n @ abi.s2, lo @ abi.s3, hi @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if a0 == 0 then
                r0 = 0
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(tgt_p: u64, tgt_n: u64, ents_p: u64, ent_p: u64, ent_n: u64), align 16
                kva := a0
                mem64[stack + frame.tgt_p] = a2
                mem64[stack + frame.tgt_n] = a3

                hi:32 = mem32[kva + KidxHeader.entry_count]
                pool_n:32 = mem32[kva + KidxHeader.str_pool_bytes]
                t0 := kva
                t0 += KidxHeader.SIZE
                mem64[stack + frame.ents_p] = t0

                t1 := hi
                t1 <<= 5
                a4 := hi
                a4 <<= 4
                t1 += a4
                pool_p := t0
                pool_p += t1
                lo = 0

                while lo <u hi do
                    a4 := lo
                    a4 += hi
                    a4 >>= 1                    // mid
                    t0 := a4
                    t0 <<= 5
                    t1 := a4
                    t1 <<= 4
                    t0 += t1
                    a0 = mem64[stack + frame.ents_p]
                    a0 += t0
                    mem64[stack + frame.ent_p] = a0

                    a1:32 = mem32[a0 + KidxEntry.path_len]
                    a0:32 = mem32[a0 + KidxEntry.path_off]
                    t0 := a0
                    t0 += a1
                    if t0 <u a0 then
                        r0 = 0
                        goto .done
                    end
                    if t0 >u pool_n then
                        r0 = 0
                        goto .done
                    end
                    mem64[stack + frame.ent_n] = a1
                    a0 += pool_p                // ent_path_ptr
                    a2 = mem64[stack + frame.tgt_p]
                    a3 = mem64[stack + frame.tgt_n]

                    // Lexicographical unsigned byte comparison: ent_path vs tgt_path
                    a5 := a1
                    if a3 <u a5 then
                        a5 := a3                // min_len
                    end
                    t0 = 0
                    while t0 <u a5 do
                        t1 = mem8[a0 + t0]
                        a1 = mem8[a2 + t0]
                        if t1 ~= a1 then
                            if t1 <u a1 then
                                lo := a4
                                lo += 1
                            else
                                hi := a4
                            end
                            goto .next_iter
                        end
                        t0 += 1
                    end
                    a1 = mem64[stack + frame.ent_n]
                    if a1 == a3 then
                        r0 = mem64[stack + frame.ent_p]
                        goto .done
                    elseif a1 <u a3 then
                        lo := a4
                        lo += 1
                    else
                        hi := a4
                    end
                .next_iter:
                end
                r0 = 0
            .done:
            end
            ret
        end

    // inspect_exe_object(arg0=file_id, arg1=kidx_va, arg2=kidx_len, arg3=ExeInspectResult*) -> ret0=err
    // Maps file_id RO, validates EXE1 + DEP0, classifies FRESH/STALE_PATCH/STALE_MINOR/STALE_MAJOR/
    // LEGACY/INVALID against manifest.kidx, extracts DBG0.build_id, SIG0 presence, and local .asm path.
    align 4
    inspect_exe_object:
        do
            let kva @ abi.s0, klen @ abi.s1, res_p @ abi.s2, fvmo @ abi.s3, fva @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(dep_base: u64, fid: u64, fsize: u64, faln: u64, vtmp: u64, sev: u64, idx: u64, in_cnt: u64, in_base: u64, str_base: u64, in_p: u64, oinfo: u8[sproto.ObjectInfo.SIZE], einfo: u8[exefmt.ExeInfo.SIZE]), align 16
                mem64[stack + frame.fid] = a0
                kva := a1
                klen := a2
                res_p := a3
                fvmo = 0
                fva = 0
                t0 = 0
                mem64[stack + frame.faln] = t0

                a0 := res_p
                a1 = ExeInspectResult.SIZE
                invoke mem.zero
                t0 = ST_INVALID
                mem64[res_p + ExeInspectResult.status] = t0

                addr @t0, g_gfs_root_h
                a0 = mem64[t0]
                addr @a1, g_gfs_port
                a2 = mem64[stack + frame.fid]
                addr_stack @a3, frame.oinfo
                invoke storage.get_object_info
                if r0 ~= err.OK then
                    goto .done
                end

                addr_stack @t0, frame.oinfo
                t1 = mem64[t0 + sproto.ObjectInfo.size_bytes]
                if t1 <u exe.ExeHeader.SIZE then
                    r0 = err.OK
                    goto .done
                end
                movi @a4, MAX_IMAGE_BYTES
                if t1 >u a4 then
                    r0 = err.OK
                    goto .done
                end
                mem64[stack + frame.fsize] = t1

                a0 := t1
                invoke align_up_page
                if r0 == 0 then
                    r0 = err.OK
                    goto .done
                end
                mem64[stack + frame.faln] = r0

                addr @t0, g_gfs_root_h
                a0 = mem64[t0]
                addr @a1, g_gfs_port
                a2 = mem64[stack + frame.fid]
                addr_stack @a3, frame.vtmp
                invoke storage.map_file_as_memory
                if r0 ~= err.OK then
                    goto .done
                end
                fvmo = mem64[stack + frame.vtmp]

                movi @a0, H_SELF_SPACE
                a1 = 0
                a2 := fvmo
                a3 = 0
                a4 = mem64[stack + frame.faln]
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    mem64[stack + frame.vtmp] = r1
                    a0 := fvmo
                    invoke close_handle_if_valid
                    r0 = mem64[stack + frame.vtmp]
                    goto .done
                end
                fva := r0

                // 1. Validate EXE1 core structure & W^X invariants
                a0 := fva
                a1 = mem64[stack + frame.fsize]
                a2 = 0
                addr_stack @a3, frame.einfo
                invoke exefmt.validate
                if r0 ~= exe.EXE_OK then
                    goto .cleanup_ok
                end

                // 2. Record DBG0.build_id (if present) and SIG0 presence
                addr_stack @t0, frame.einfo
                a1:32 = mem32[t0 + exefmt.ExeInfo.dbg0_off]
                a2:32 = mem32[t0 + exefmt.ExeInfo.dbg0_size]
                if a1:32 ~= 0 then
                    if a2:32 >=u exe.ExeDbgHeader.SIZE then
                        a0 := res_p
                        a0 += ExeInspectResult.build_id
                        a1 += fva
                        a1 += exe.ExeDbgHeader.build_id
                        a2 = 32
                        invoke mem.copy
                        t1 = 1
                        mem64[res_p + ExeInspectResult.has_build_id] = t1
                    end
                end

                addr_stack @t0, frame.einfo
                a1:32 = mem32[t0 + exefmt.ExeInfo.sig0_off]
                a2:32 = mem32[t0 + exefmt.ExeInfo.sig0_size]
                if a1:32 ~= 0 then
                    if a2:32 == exe.Sig0Payload.SIZE then
                        t1 = 1
                        mem64[res_p + ExeInspectResult.has_sig0] = t1
                    end
                end

                // 3. Validate DEP0 provenance (missing DEP0 => LEGACY)
                addr_stack @t0, frame.einfo
                a2:32 = mem32[t0 + exefmt.ExeInfo.dep0_off]
                a3:32 = mem32[t0 + exefmt.ExeInfo.dep0_size]
                if a2:32 == 0 then
                    t1 = ST_LEGACY
                    mem64[res_p + ExeInspectResult.status] = t1
                    goto .cleanup_ok
                end

                t0 := fva
                t0 += a2
                mem64[stack + frame.dep_base] = t0
                a0 := fva
                a1 = mem64[stack + frame.fsize]
                invoke exefmt.validate_dep0
                if r0 ~= exe.EXE_OK then
                    goto .cleanup_ok
                end

                // Prepare DEP0 input/string table pointers (needed both for source discovery & stdlib check)
                t0 = mem64[stack + frame.dep_base]
                a0:32 = mem32[t0 + exe.Dep0Header.input_count]
                mem64[stack + frame.in_cnt] = a0
                a1:32 = mem32[t0 + exe.Dep0Header.inputs_off]
                a1 += t0
                mem64[stack + frame.in_base] = a1
                a2:32 = mem32[t0 + exe.Dep0Header.strings_off]
                a2 += t0
                mem64[stack + frame.str_base] = a2

                // Extract first DEP0_KIND_LOCAL .asm path (for `update run` source discovery)
                a0 = 0
                mem64[stack + frame.idx] = a0
                a1 = mem64[stack + frame.in_cnt]
                while a0 <u a1 do
                    t0 := a0
                    t0 <<= 5
                    t1 := a0
                    t1 <<= 4
                    t0 += t1
                    t1 = mem64[stack + frame.in_base]
                    t0 += t1
                    mem64[stack + frame.in_p] = t0
                    t1 = mem8[t0 + exe.Dep0Input.kind]
                    if t1 == exe.DEP0_KIND_LOCAL then
                        a0:32 = mem32[t0 + exe.Dep0Input.path_off]
                        t1 = mem64[stack + frame.str_base]
                        a0 += t1
                        a1 = mem16[t0 + exe.Dep0Input.path_len]
                        addr @a2, str_suf_asm
                        a3 = 4
                        invoke ends_with_suffix
                        if r0 ~= 0 then
                            t0 = mem64[stack + frame.in_p]
                            a1:32 = mem32[t0 + exe.Dep0Input.path_off]
                            t1 = mem64[stack + frame.str_base]
                            a1 += t1
                            a2 = mem16[t0 + exe.Dep0Input.path_len]
                            if a2 <=u MAX_PATH_BYTES then
                                a0 := res_p
                                a0 += ExeInspectResult.src_path
                                invoke mem.copy
                                t0 = mem64[stack + frame.in_p]
                                a2 = mem16[t0 + exe.Dep0Input.path_len]
                                mem64[res_p + ExeInspectResult.src_len] = a2
                                a0 := res_p
                                a0 += ExeInspectResult.src_path
                                t1 = 0
                                mem8[a0 + a2] = t1
                                break
                            end
                        end
                    end
                    a0 = mem64[stack + frame.idx]
                    a0 += 1
                    mem64[stack + frame.idx] = a0
                    a1 = mem64[stack + frame.in_cnt]
                end

                // 4. Fast path: DEP0.stdlib_merkle == manifest.kidx stdlib_merkle => FRESH
                a0 = mem64[stack + frame.dep_base]
                a0 += exe.Dep0Header.stdlib_merkle
                a1 := kva
                a1 += KidxHeader.stdlib_merkle
                a2 = 32
                invoke mem.eq
                if r0 ~= 0 then
                    t1 = ST_FRESH
                    mem64[res_p + ExeInspectResult.status] = t1
                    goto .cleanup_ok
                end

                // 5. Slow path: compare every DEP0_KIND_STD entry against manifest.kidx
                t0 = ST_FRESH
                mem64[stack + frame.sev] = t0
                a0 = 0
                mem64[stack + frame.idx] = a0
                a1 = mem64[stack + frame.in_cnt]
                while a0 <u a1 do
                    t0 := a0
                    t0 <<= 5
                    t1 := a0
                    t1 <<= 4
                    t0 += t1
                    t1 = mem64[stack + frame.in_base]
                    t0 += t1
                    mem64[stack + frame.in_p] = t0
                    t1 = mem8[t0 + exe.Dep0Input.kind]
                    if t1 == exe.DEP0_KIND_STD then
                        a0 := kva
                        a1 := klen
                        a2:32 = mem32[t0 + exe.Dep0Input.path_off]
                        t1 = mem64[stack + frame.str_base]
                        a2 += t1
                        a3 = mem16[t0 + exe.Dep0Input.path_len]
                        invoke kidx_find_entry
                        if r0 == 0 then
                            // Stdlib module missing from current manifest -> breaking major change
                            t1 = ST_STALE_MAJOR
                            mem64[stack + frame.sev] = t1
                            break
                        end
                        a4 := r0                // KidxEntry*
                        a0 = mem64[stack + frame.in_p]
                        a0 += exe.Dep0Input.blake3
                        a1 := a4
                        a1 += KidxEntry.blake3
                        a2 = 32
                        invoke mem.eq
                        if r0 == 0 then
                            // Hash mismatch: classify major vs minor vs patch delta
                            a0 = mem64[stack + frame.in_p]
                            t0 = mem16[a0 + exe.Dep0Input.ver + 0]
                            t1 = mem16[a4 + KidxEntry.ver_major]
                            if t0 ~= t1 then
                                t1 = ST_STALE_MAJOR
                                mem64[stack + frame.sev] = t1
                                break
                            end
                            t0 = mem16[a0 + exe.Dep0Input.ver + 2]
                            t1 = mem16[a4 + KidxEntry.ver_minor]
                            if t0 ~= t1 then
                                t0 = mem64[stack + frame.sev]
                                if t0 <u ST_STALE_MINOR then
                                    t1 = ST_STALE_MINOR
                                    mem64[stack + frame.sev] = t1
                                end
                            else
                                t0 = mem64[stack + frame.sev]
                                if t0 <u ST_STALE_PATCH then
                                    t1 = ST_STALE_PATCH
                                    mem64[stack + frame.sev] = t1
                                end
                            end
                        end
                    end
                    a0 = mem64[stack + frame.idx]
                    a0 += 1
                    mem64[stack + frame.idx] = a0
                    a1 = mem64[stack + frame.in_cnt]
                end

                t0 = mem64[stack + frame.sev]
                mem64[res_p + ExeInspectResult.status] = t0

            .cleanup_ok:
                a0 := fvmo
                a1 := fva
                a2 = mem64[stack + frame.faln]
                invoke unmap_and_close_vmo
                r0 = err.OK
            .done:
            end
            ret
        end

    // ------------------------------------------------------------------------
    // Storage Helpers & Zero-Key Compiler Sandbox Execution
    // ------------------------------------------------------------------------

    // ensure_dir_child(arg0=parent_id, arg1=name_ptr, arg2=name_len, arg3=out_oid) -> ret0=err
    align 4
    ensure_dir_child:
        do
            let parent_id @ abi.s0, name_p @ abi.s1, name_n @ abi.s2, out_p @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(oinfo: u8[sproto.ObjectInfo.SIZE]), align 16
                parent_id := a0
                name_p := a1
                name_n := a2
                out_p := a3

                addr @t0, g_gfs_root_h
                a0 = mem64[t0]
                addr @a1, g_gfs_port
                a2 := parent_id
                a3 := name_p
                a4 := name_n
                addr_stack @a5, frame.oinfo
                invoke storage.open_path
                if r0 == err.OK then
                    addr_stack @t0, frame.oinfo
                    t1 = mem16[t0 + sproto.ObjectInfo.kind]
                    if t1 ~= sproto.OBJECT_KIND_DIRECTORY then
                        movi @r0, err.ERR_INVAL
                        goto .done
                    end
                    t1 = mem64[t0 + sproto.ObjectInfo.object_id]
                    mem64[out_p] = t1
                    r0 = err.OK
                    goto .done
                end

                addr @t0, g_gfs_root_h
                a0 = mem64[t0]
                addr @a1, g_gfs_port
                a2 := parent_id
                a3 = sproto.OBJECT_KIND_DIRECTORY
                a4 := name_p
                a5 := name_n
                invoke storage.create_object
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                mem64[out_p] = r0
                r0 = err.OK
            .done:
            end
            ret
        end

    // load_sealed_exe_from_gfs(arg0=path_ptr, arg1=path_len, arg2=out_vmo) -> ret0=err
    // Opens an EXE1 image from GFS, validates EXE1 headers, copies to a fresh anonymous VmObj,
    // unmaps both, closes file VMO, and seals with VMO_F_SEALED_EXEC for SYS_PROC_SPAWN.
    align 4
    load_sealed_exe_from_gfs:
        do
            let out_p @ abi.s0, fvmo @ abi.s1, src_va @ abi.s2, exec_vmo @ abi.s3, dst_va @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(aln: u64, fsize: u64, vtmp: u64, err_st: i64, oinfo: u8[sproto.ObjectInfo.SIZE], einfo: u8[exefmt.ExeInfo.SIZE]), align 16
                out_p := a2
                fvmo = 0
                src_va = 0
                exec_vmo = 0
                dst_va = 0
                t0 = 0
                mem64[stack + frame.aln] = t0
                mem64[out_p] = t0
                movi @t0, err.ERR_INVAL
                mem64[stack + frame.err_st] = t0

                a3 := a0
                a4 := a1
                addr @t0, g_gfs_root_h
                a0 = mem64[t0]
                addr @a1, g_gfs_port
                a2 = 0
                addr_stack @a5, frame.oinfo
                invoke storage.open_path
                if r0 ~= err.OK then
                    mem64[stack + frame.err_st] = r0
                    goto .fail
                end

                addr_stack @t0, frame.oinfo
                t1 = mem16[t0 + sproto.ObjectInfo.kind]
                if t1 ~= sproto.OBJECT_KIND_FILE then
                    goto .fail
                end
                t1 = mem64[t0 + sproto.ObjectInfo.size_bytes]
                if t1 <u exe.ExeHeader.SIZE then
                    goto .fail
                end
                movi @a4, MAX_IMAGE_BYTES
                if t1 >u a4 then
                    movi @t0, err.ERR_RANGE
                    mem64[stack + frame.err_st] = t0
                    goto .fail
                end
                mem64[stack + frame.fsize] = t1

                a0 := t1
                invoke align_up_page
                if r0 == 0 then
                    movi @t0, err.ERR_RANGE
                    mem64[stack + frame.err_st] = t0
                    goto .fail
                end
                mem64[stack + frame.aln] = r0

                addr @t0, g_gfs_root_h
                a0 = mem64[t0]
                addr @a1, g_gfs_port
                addr_stack @t1, frame.oinfo
                a2 = mem64[t1 + sproto.ObjectInfo.object_id]
                addr_stack @a3, frame.vtmp
                invoke storage.map_file_as_memory
                if r0 ~= err.OK then
                    mem64[stack + frame.err_st] = r0
                    goto .fail
                end
                fvmo = mem64[stack + frame.vtmp]

                movi @a0, H_SELF_SPACE
                a1 = 0
                a2 := fvmo
                a3 = 0
                a4 = mem64[stack + frame.aln]
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    mem64[stack + frame.err_st] = r1
                    goto .fail
                end
                src_va := r0

                a0 := src_va
                a1 = mem64[stack + frame.fsize]
                a2 = 0
                addr_stack @a3, frame.einfo
                invoke exefmt.validate
                if r0 ~= exe.EXE_OK then
                    mem64[stack + frame.err_st] = r0
                    goto .fail
                end

                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_SELF_JOB
                a2 = mem64[stack + frame.aln]
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.err_st] = r1
                    goto .fail
                end
                exec_vmo := r0

                movi @a0, H_SELF_SPACE
                a1 = 0
                a2 := exec_vmo
                a3 = 0
                a4 = mem64[stack + frame.aln]
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    mem64[stack + frame.err_st] = r1
                    goto .fail
                end
                dst_va := r0

                a0 := dst_va
                a1 := src_va
                a2 = mem64[stack + frame.fsize]
                invoke mem.copy

                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_SELF_SPACE
                a2 := dst_va
                a3 = mem64[stack + frame.aln]
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                dst_va = 0

                a0 := fvmo
                a1 := src_va
                a2 = mem64[stack + frame.aln]
                invoke unmap_and_close_vmo
                fvmo = 0
                src_va = 0

                a0 = sc.SYS_VMOBJ_SEAL_EXEC
                a1 := exec_vmo
                a2 = 0                          // 0 => VMO_F_SEALED_EXEC
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.err_st] = r1
                    goto .fail
                end

                mem64[out_p] = exec_vmo
                r0 = err.OK
                goto .done

            .fail:
                a0 := exec_vmo
                a1 := dst_va
                a2 = mem64[stack + frame.aln]
                invoke unmap_and_close_vmo
                a0 := fvmo
                a1 := src_va
                a2 = mem64[stack + frame.aln]
                invoke unmap_and_close_vmo
                r0 = mem64[stack + frame.err_st]
            .done:
            end
            ret
        end

    // build_sapphire_args_vmo(arg0=out_leaf_p, arg1=out_leaf_n, arg2=src_rel_p, arg3=src_rel_n, arg4=out_vmo) -> ret0=err
    // Constructs sealed RO 4 KiB H_TC_ARGS_VMO:
    //   ["sapphire", "build", "--emit", "exe", "--target", <host_arch_target>, "--prune", "-o", <out_leaf>, <src_rel>]
    align 4
    build_sapphire_args_vmo:
        do
            let out_n @ abi.s0, src_p @ abi.s1, src_n @ abi.s2, vmo_h @ abi.s3, va @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(out_p: u64, ret_p: u64, off: u64, err_st: i64), align 16
                mem64[stack + frame.out_p] = a0
                out_n := a1
                src_p := a2
                src_n := a3
                mem64[stack + frame.ret_p] = a4
                vmo_h = 0
                va = 0
                t0 = 0
                mem64[a4] = t0

                // Sanity check: fixed args (< 96 B) + out_n + src_n + 2 NULs must fit in 4 KiB
                t0 := out_n
                t0 += src_n
                if t0 <u out_n then
                    movi @r0, err.ERR_RANGE
                    goto .done
                end
                movi @t1, 3500
                if t0 >u t1 then
                    movi @r0, err.ERR_RANGE
                    goto .done
                end

                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_SELF_JOB
                movi @a2, typ.PAGE_SIZE
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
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
                    mem64[stack + frame.err_st] = r1
                    goto .fail
                end
                va := r0

                // u64 argc = 10
                t0 = 10
                mem64[va] = t0
                t0 = 8
                mem64[stack + frame.off] = t0

                // Arg 0..7 fixed strings (with NUL terminator)
                t0 = mem64[stack + frame.off]
                a0 := va
                a0 += t0
                addr @a1, str_tc_arg0
                a2 = 9                          // "sapphire\0"
                invoke mem.copy
                t0 = mem64[stack + frame.off]
                t0 += 9
                mem64[stack + frame.off] = t0

                a0 := va
                a0 += t0
                addr @a1, str_tc_arg1
                a2 = 6                          // "build\0"
                invoke mem.copy
                t0 = mem64[stack + frame.off]
                t0 += 6
                mem64[stack + frame.off] = t0

                a0 := va
                a0 += t0
                addr @a1, str_tc_arg2
                a2 = 7                          // "--emit\0"
                invoke mem.copy
                t0 = mem64[stack + frame.off]
                t0 += 7
                mem64[stack + frame.off] = t0

                a0 := va
                a0 += t0
                addr @a1, str_tc_arg3
                a2 = 4                          // "exe\0"
                invoke mem.copy
                t0 = mem64[stack + frame.off]
                t0 += 4
                mem64[stack + frame.off] = t0

                a0 := va
                a0 += t0
                addr @a1, str_tc_arg4
                a2 = 9                          // "--target\0"
                invoke mem.copy
                t0 = mem64[stack + frame.off]
                t0 += 9
                mem64[stack + frame.off] = t0

                addr @a0, str_tc_target
                invoke str.len
                t1 := r0
                t1 += 1
                t0 = mem64[stack + frame.off]
                a0 := va
                a0 += t0
                addr @a1, str_tc_target
                a2 := t1
                invoke mem.copy
                t0 = mem64[stack + frame.off]
                t0 += t1
                mem64[stack + frame.off] = t0

                a0 := va
                a0 += t0
                addr @a1, str_tc_arg6
                a2 = 8                          // "--prune\0"
                invoke mem.copy
                t0 = mem64[stack + frame.off]
                t0 += 8
                mem64[stack + frame.off] = t0

                a0 := va
                a0 += t0
                addr @a1, str_tc_arg7
                a2 = 3                          // "-o\0"
                invoke mem.copy
                t0 = mem64[stack + frame.off]
                t0 += 3
                mem64[stack + frame.off] = t0

                // Arg 8: <out_leaf>\0
                a0 := va
                a0 += t0
                a1 = mem64[stack + frame.out_p]
                a2 := out_n
                invoke mem.copy
                t0 = mem64[stack + frame.off]
                t0 += out_n
                t1 = 0
                mem8[va + t0] = t1
                t0 += 1
                mem64[stack + frame.off] = t0

                // Arg 9: <src_rel>\0
                a0 := va
                a0 += t0
                a1 := src_p
                a2 := src_n
                invoke mem.copy
                t0 = mem64[stack + frame.off]
                t0 += src_n
                t1 = 0
                mem8[va + t0] = t1

                // Unmap RW mapping before sealing RO
                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_SELF_SPACE
                a2 := va
                movi @a3, typ.PAGE_SIZE
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                va = 0

                a0 = sc.SYS_VMOBJ_SEAL_EXEC
                a1 := vmo_h
                a2 = mm.VMO_SEAL_FLAG_READ_ONLY
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.err_st] = r1
                    goto .fail
                end

                t0 = mem64[stack + frame.ret_p]
                mem64[t0] = vmo_h
                r0 = err.OK
                goto .done

            .fail:
                a0 := vmo_h
                a1 := va
                movi @a2, typ.PAGE_SIZE
                invoke unmap_and_close_vmo
                r0 = mem64[stack + frame.err_st]
            .done:
            end
            ret
        end

    // spawn_sapphire_sandbox(arg0=std_oid, arg1=src_oid, arg2=out_oid, arg3=args_vmo, arg4=img_vmo, arg5=out_exit_code) -> ret0=err
    // Derives strictly confined RO/RW GFS channels, creates a 64 MiB zero-key sandbox Job,
    // grants ONLY Slots 3..7 (ZERO signing keys!), waits via Port on SIG_PROC_TERMINATED,
    // and reads FaultRecord via SYS_PROC_FAULT_INFO. Takes ownership of args_vmo (always cleaned up).
    align 4
    spawn_sapphire_sandbox:
        do
            let ch_std @ abi.s0, ch_src @ abi.s1, ch_out @ abi.s2, sjob_h @ abi.s3, proc_h @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(port_h: u64, std_oid: u64, src_oid: u64, out_oid: u64, args_vmo: u64, img_vmo: u64, out_rc: u64, err_st: i64, gcnt: u64, quota: u8[st.JobQuotaDesc.SIZE], grants: u8[5 * st.HandleGrant.SIZE], sdesc: u8[st.ProcSpawnDesc.SIZE], ev: u8[ipc.PortEvent.SIZE], frec: u8[tt.FaultRecord.SIZE]), align 16
                mem64[stack + frame.std_oid] = a0
                mem64[stack + frame.src_oid] = a1
                mem64[stack + frame.out_oid] = a2
                mem64[stack + frame.args_vmo] = a3
                mem64[stack + frame.img_vmo] = a4
                mem64[stack + frame.out_rc] = a5
                ch_std = 0
                ch_src = 0
                ch_out = 0
                sjob_h = 0
                proc_h = 0
                t0 = 0
                mem64[stack + frame.port_h] = t0
                t0 = -1
                mem64[a5] = t0
                movi @t0, err.ERR_INVAL
                mem64[stack + frame.err_st] = t0

                // 1. Derive strictly scoped GFS channels: std RO, src RO, Temp/rebuild RW
                addr @t0, g_gfs_root_h
                a0 = mem64[t0]
                addr @a1, g_gfs_port
                a2 = mem64[stack + frame.std_oid]
                movi @a3, GFS_RIGHTS_RO
                invoke storage.derive_root
                if r1 ~= err.OK then
                    mem64[stack + frame.err_st] = r1
                    goto .cleanup
                end
                ch_std := r0

                addr @t0, g_gfs_root_h
                a0 = mem64[t0]
                addr @a1, g_gfs_port
                a2 = mem64[stack + frame.src_oid]
                movi @a3, GFS_RIGHTS_RO
                invoke storage.derive_root
                if r1 ~= err.OK then
                    mem64[stack + frame.err_st] = r1
                    goto .cleanup
                end
                ch_src := r0

                addr @t0, g_gfs_root_h
                a0 = mem64[t0]
                addr @a1, g_gfs_port
                a2 = mem64[stack + frame.out_oid]
                movi @a3, GFS_RIGHTS_RW
                invoke storage.derive_root
                if r1 ~= err.OK then
                    mem64[stack + frame.err_st] = r1
                    goto .cleanup
                end
                ch_out := r0

                // 2. Create bounded 64 MiB zero-key sandbox Job
                a0 = sc.SYS_JOB_CREATE
                movi @a1, H_SELF_JOB
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.err_st] = r1
                    goto .cleanup
                end
                sjob_h := r0

                addr_stack @t0, frame.quota
                movi @t1, SANDBOX_MEM_LIMIT
                mem64[t0 + st.JobQuotaDesc.mem_limit] = t1
                t1 = 100
                mem32[t0 + st.JobQuotaDesc.cpu_weight] = t1:32
                t1 = SANDBOX_MAX_HANDLES
                mem32[t0 + st.JobQuotaDesc.max_handles] = t1:32
                t1 = 0
                mem64[t0 + st.JobQuotaDesc.cpu_mask] = t1
                mem64[t0 + st.JobQuotaDesc.flags] = t1

                a0 = sc.SYS_JOB_SET_QUOTA
                a1 := sjob_h
                addr_stack @a2, frame.quota
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.err_st] = r1
                    goto .cleanup
                end

                // 3. Populate HandleGrant array (Slots 3..7, ZERO signing keys!)
                addr_stack @t0, frame.grants
                // Slot 3: H_TC_STD_DIR (RO derived GFS channel, GRANT_MOVE)
                mem64[t0 + st.HandleGrant.src_handle] = ch_std
                t1 = 3
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, CHAN_IPC_RIGHTS
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                // Slot 4: H_TC_SRC_DIR (RO derived GFS channel, GRANT_MOVE)
                t0 += st.HandleGrant.SIZE
                mem64[t0 + st.HandleGrant.src_handle] = ch_src
                t1 = 4
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, CHAN_IPC_RIGHTS
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                // Slot 5: H_TC_OUT_DIR (RW derived GFS channel on Temp/rebuild, GRANT_MOVE)
                t0 += st.HandleGrant.SIZE
                mem64[t0 + st.HandleGrant.src_handle] = ch_out
                t1 = 5
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, CHAN_IPC_RIGHTS
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                // Slot 7: H_TC_ARGS_VMO (sealed RO VMO, GRANT_MOVE)
                t0 += st.HandleGrant.SIZE
                t1 = mem64[stack + frame.args_vmo]
                mem64[t0 + st.HandleGrant.src_handle] = t1
                t1 = 7
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, VMO_RO_RIGHTS
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                t1 = 4
                mem64[stack + frame.gcnt] = t1

                // Optional Slot 6: H_TC_CONSOLE (ByteStream, GRANT_DUP => flags = 0)
                addr @a0, g_console_h
                a0 = mem64[a0]
                if a0 ~= 0 then
                    t0 += st.HandleGrant.SIZE
                    mem64[t0 + st.HandleGrant.src_handle] = a0
                    t1 = 6
                    mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                    movi @t1, CON_DUP_RIGHTS
                    mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                    t1 = 0                      // DUP (keep parent's console handle!)
                    mem32[t0 + st.HandleGrant.flags] = t1:32
                    mem32[t0 + st.HandleGrant.pad] = t1:32
                    t1 = 5
                    mem64[stack + frame.gcnt] = t1
                end

                // 4. Spawn sapphire.exe suspended
                addr_stack @t0, frame.sdesc
                addr_stack @t1, frame.grants
                mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
                t1 = mem64[stack + frame.gcnt]
                mem32[t0 + st.ProcSpawnDesc.grants_len] = t1:32
                t1 = st.SPAWN_SUSPENDED
                mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
                t1 = 0
                mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
                movi @t1, SANDBOX_STACK_BYTES
                mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1
                t1 = 0
                mem64[t0 + st.ProcSpawnDesc.bootstrap_vmo] = t1
                mem64[t0 + st.ProcSpawnDesc.exception_port] = t1
                addr @t1, str_sandbox_name
                mem64[t0 + st.ProcSpawnDesc.name_ptr] = t1
                t1 = 16                         // len("sapphire-sandbox")
                mem32[t0 + st.ProcSpawnDesc.name_len] = t1:32
                t1 = 0
                mem32[t0 + st.ProcSpawnDesc.pad] = t1:32

                a0 = sc.SYS_PROC_SPAWN
                a1 := sjob_h
                a2 = mem64[stack + frame.img_vmo]
                addr_stack @a3, frame.sdesc
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.err_st] = r1
                    goto .cleanup
                end
                proc_h := r0
                // GRANT_MOVE handles consumed atomically on SYS_PROC_SPAWN success!
                ch_std = 0
                ch_src = 0
                ch_out = 0
                t0 = 0
                mem64[stack + frame.args_vmo] = t0

                // 5. Bind SIG_PROC_TERMINATED BEFORE SYS_PROC_START (race-free wait)
                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_SELF_JOB
                a2 = 2
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.err_st] = r1
                    goto .cleanup
                end
                mem64[stack + frame.port_h] = r0

                a0 = sc.SYS_PORT_BIND
                a1 = mem64[stack + frame.port_h]
                a2 := proc_h
                a3 = ipc.SIG_PROC_TERMINATED
                a4 = 1
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.err_st] = r1
                    goto .cleanup
                end

                a0 = sc.SYS_PROC_START
                a1 := proc_h
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.err_st] = r1
                    goto .cleanup
                end

                // 6. Block cleanly on Port until sapphire.exe terminates (0% idle CPU)
                a0 = sc.SYS_PORT_WAIT
                a1 = mem64[stack + frame.port_h]
                addr_stack @a2, frame.ev
                a3 = 1
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.err_st] = r1
                    goto .cleanup
                end

                // 7. Inspect immutable FaultRecord via SYS_PROC_FAULT_INFO
                a0 = sc.SYS_PROC_FAULT_INFO
                a1 := proc_h
                addr_stack @a2, frame.frec
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.err_st] = r1
                    goto .cleanup
                end

                addr_stack @t0, frame.frec
                t1:32 = mem32[t0 + tt.FaultRecord.reason]
                if t1:32 ~= tt.FAULT_NONE then
                    movi @t1, err.ERR_FAULT
                    mem64[stack + frame.err_st] = t1
                    goto .cleanup
                end

                a0 = smem32[t0 + tt.FaultRecord.exit_status]
                t1 = mem64[stack + frame.out_rc]
                mem64[t1] = a0
                t0 = err.OK
                mem64[stack + frame.err_st] = t0

            .cleanup:
                a0 = mem64[stack + frame.port_h]
                invoke close_handle_if_valid
                a0 := proc_h
                invoke close_handle_if_valid
                if sjob_h ~= 0 then
                    a0 = sc.SYS_JOB_KILL
                    a1 := sjob_h
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    a0 := sjob_h
                    invoke close_handle_if_valid
                end
                a0 := ch_std
                invoke close_handle_if_valid
                a0 := ch_src
                invoke close_handle_if_valid
                a0 := ch_out
                invoke close_handle_if_valid
                a0 = mem64[stack + frame.args_vmo]
                invoke close_handle_if_valid

                r0 = mem64[stack + frame.err_st]
            end
            ret
        end

    // ------------------------------------------------------------------------
    // Isolated Signer Authority RPC Client (Strictly Outside Compiler Sandbox)
    // ------------------------------------------------------------------------

    // signer_rpc_exchange(arg0=req_ptr, arg1=send_vmo_h_or_0, arg2=rep_ptr, arg3=out_vmo_h_or_0) -> ret0=err
    // Always takes ownership of send_vmo_h (moved on send success, closed on failure).
    align 4
    signer_rpc_exchange:
        do
            let req_p @ abi.s0, send_h @ abi.s1, rep_p @ abi.s2, out_h_p @ abi.s3, ch_h @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(rx_hcnt: u64, err_st: i64, desc: u8[ipc.ChanMsgDesc.SIZE], grant: u8[st.HandleGrant.SIZE], rx_handles: u64[ipc.CHAN_MAX_MSG_HANDLES]), align 16
                req_p := a0
                send_h := a1
                rep_p := a2
                out_h_p := a3
                if out_h_p ~= 0 then
                    t0 = 0
                    mem64[out_h_p] = t0
                end

                addr @t0, g_signer_ctl_h
                ch_h = mem64[t0]
                if ch_h == 0 then
                    movi @t0, err.ERR_BAD_HANDLE
                    mem64[stack + frame.err_st] = t0
                    goto .fail_close_send
                end

            .send_try:
                addr_stack @t0, frame.desc
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = req_p
                t1 = SignerRequest.SIZE
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                if send_h ~= 0 then
                    addr_stack @a0, frame.grant
                    mem64[a0 + st.HandleGrant.src_handle] = send_h
                    t1 = 0
                    mem32[a0 + st.HandleGrant.dst_slot] = t1:32
                    movi @t1, VMO_RO_RIGHTS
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
                a1 := ch_h
                addr_stack @a2, frame.desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                movi @t0, err.ERR_AGAIN
                if r1 == t0 then
                    a0 := ch_h
                    a1 = ipc.SIG_WRITABLE | ipc.SIG_PEER_CLOSED
                    invoke wait_object_signal
                    if r0 ~= err.OK then
                        mem64[stack + frame.err_st] = r0
                        goto .fail_close_send
                    end
                    t0 := r1
                    t0 &= ipc.SIG_PEER_CLOSED
                    if t0 ~= 0 then
                        movi @t0, err.ERR_PEER_CLOSED
                        mem64[stack + frame.err_st] = t0
                        goto .fail_close_send
                    end
                    goto .send_try
                end
                if r1 ~= err.OK then
                    mem64[stack + frame.err_st] = r1
                    goto .fail_close_send
                end
                // send_h ownership moved atomically into channel
                send_h = 0

            .recv_try:
                addr_stack @t0, frame.desc
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = rep_p
                t1 = SignerReply.SIZE
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                addr_stack @t1, frame.rx_handles
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = ipc.CHAN_MAX_MSG_HANDLES
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_RECV
                a1 := ch_h
                addr_stack @a2, frame.desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                movi @t0, err.ERR_AGAIN
                if r1 == t0 then
                    a0 := ch_h
                    a1 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                    invoke wait_object_signal
                    if r0 ~= err.OK then
                        mem64[stack + frame.err_st] = r0
                        goto .done
                    end
                    t0 := r1
                    t0 &= ipc.SIG_READABLE
                    if t0 ~= 0 then
                        goto .recv_try
                    end
                    movi @t0, err.ERR_PEER_CLOSED
                    mem64[stack + frame.err_st] = t0
                    goto .done
                end
                if r1 ~= err.OK then
                    mem64[stack + frame.err_st] = r1
                    goto .done
                end

                t0 := r0
                movi @t1, 0xffffffff
                t0 &= t1
                t1 := r0
                t1 >>= 32
                mem64[stack + frame.rx_hcnt] = t1

                if t0 ~= SignerReply.SIZE then
                    goto .bad_reply
                end
                t0:32 = mem32[rep_p + SignerReply.magic]
                movi @t1:32, SIGNER_MAGIC
                if t0:32 ~= t1:32 then
                    goto .bad_reply
                end

                // Hand back first handle if caller requested it; close any extra/unwanted handles
                t0 = 0
                if out_h_p ~= 0 then
                    t1 = mem64[stack + frame.rx_hcnt]
                    if t1 >=u 1 then
                        addr_stack @t1, frame.rx_handles
                        t1 = mem64[t1]
                        mem64[out_h_p] = t1
                        t0 = 1
                    end
                end
                a1 = mem64[stack + frame.rx_hcnt]
                while t0 <u a1 do
                    addr_stack @t1, frame.rx_handles
                    a0 := t0
                    a0 <<= 3
                    a0 = mem64[t1 + a0]
                    mem64[stack + frame.err_st] = t0
                    invoke close_handle_if_valid
                    t0 = mem64[stack + frame.err_st]
                    t0 += 1
                    a1 = mem64[stack + frame.rx_hcnt]
                end

                a0 = smem32[rep_p + SignerReply.status]
                mem64[stack + frame.err_st] = a0
                goto .done

            .bad_reply:
                t0 = 0
                a1 = mem64[stack + frame.rx_hcnt]
                while t0 <u a1 do
                    addr_stack @t1, frame.rx_handles
                    a0 := t0
                    a0 <<= 3
                    a0 = mem64[t1 + a0]
                    mem64[stack + frame.err_st] = t0
                    invoke close_handle_if_valid
                    t0 = mem64[stack + frame.err_st]
                    t0 += 1
                    a1 = mem64[stack + frame.rx_hcnt]
                end
                movi @t0, err.ERR_INVAL
                mem64[stack + frame.err_st] = t0
                goto .done

            .fail_close_send:
                a0 := send_h
                invoke close_handle_if_valid
            .done:
                r0 = mem64[stack + frame.err_st]
            end
            ret
        end

    // signer_sign_and_verify(arg0=in_vmo_h, arg1=in_len, arg2=out_vmo_p, arg3=out_va_p, arg4=out_len_p, arg5=out_aln_p) -> ret0=err
    // Fetches machine Ed25519 pubkey via SIGNER_OP_GET_PUBKEY, sends unsigned EXE1 VmObj via
    // SIGNER_OP_SIGN_LOCAL, maps sealed signed EXE1 VmObj RO, and independently verifies SIG0 via
    // exefmt.verify_sig0(..., SIG0_TRUST_LOCAL_REBUILD). Always consumes in_vmo_h.
    align 4
    signer_sign_and_verify:
        do
            let in_vmo @ abi.s0, in_len @ abi.s1, svmo @ abi.s2, sva @ abi.s3, slen @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(saln: u64, out_vmo_p: u64, out_va_p: u64, out_len_p: u64, out_aln_p: u64, err_st: i64, svmo_tmp: u64, pub32: u8[32], req: u8[SignerRequest.SIZE], rep: u8[SignerReply.SIZE]), align 16
                in_vmo := a0
                in_len := a1
                mem64[stack + frame.out_vmo_p] = a2
                mem64[stack + frame.out_va_p] = a3
                mem64[stack + frame.out_len_p] = a4
                mem64[stack + frame.out_aln_p] = a5
                svmo = 0
                sva = 0
                slen = 0
                t0 = 0
                mem64[stack + frame.saln] = t0
                mem64[a2] = t0
                mem64[a3] = t0
                mem64[a4] = t0
                mem64[a5] = t0
                movi @t0, err.ERR_INVAL
                mem64[stack + frame.err_st] = t0

                // 1. Fetch machine Ed25519 pubkey via SIGNER_OP_GET_PUBKEY
                addr_stack @a0, frame.req
                a1 = SignerRequest.SIZE
                invoke mem.zero
                addr_stack @t0, frame.req
                movi @t1:32, SIGNER_MAGIC
                mem32[t0 + SignerRequest.magic] = t1:32
                t1 = SIGNER_OP_GET_PUBKEY
                mem16[t0 + SignerRequest.op] = t1

                a0 := t0
                a1 = 0
                addr_stack @a2, frame.rep
                a3 = 0
                invoke signer_rpc_exchange
                if r0 ~= err.OK then
                    mem64[stack + frame.err_st] = r0
                    a0 := in_vmo
                    invoke close_handle_if_valid
                    goto .fail
                end

                addr_stack @a0, frame.pub32
                addr_stack @a1, frame.rep
                a1 += SignerReply.pubkey
                a2 = 32
                invoke mem.copy

                // 2. Request SIGNER_OP_SIGN_LOCAL (consumes in_vmo via GRANT_MOVE)
                addr_stack @a0, frame.req
                a1 = SignerRequest.SIZE
                invoke mem.zero
                addr_stack @t0, frame.req
                movi @t1:32, SIGNER_MAGIC
                mem32[t0 + SignerRequest.magic] = t1:32
                t1 = SIGNER_OP_SIGN_LOCAL
                mem16[t0 + SignerRequest.op] = t1
                mem64[t0 + SignerRequest.in_len] = in_len

                a0 := t0
                a1 := in_vmo
                in_vmo = 0                      // ownership transferred to signer_rpc_exchange
                addr_stack @a2, frame.rep
                addr_stack @a3, frame.svmo_tmp
                invoke signer_rpc_exchange
                if r0 ~= err.OK then
                    mem64[stack + frame.err_st] = r0
                    svmo = mem64[stack + frame.svmo_tmp]
                    goto .fail
                end
                svmo = mem64[stack + frame.svmo_tmp]
                if svmo == 0 then
                    goto .fail
                end

                addr_stack @t0, frame.rep
                t1:32 = mem32[t0 + SignerReply.trust_tier]
                if t1:32 ~= exe.SIG0_TRUST_LOCAL_REBUILD then
                    movi @t1, err.ERR_ACCESS
                    mem64[stack + frame.err_st] = t1
                    goto .fail
                end
                slen = mem64[t0 + SignerReply.out_len]
                if slen <u exe.ExeHeader.SIZE then
                    goto .fail
                end
                movi @t1, MAX_IMAGE_BYTES
                if slen >u t1 then
                    movi @t1, err.ERR_RANGE
                    mem64[stack + frame.err_st] = t1
                    goto .fail
                end

                a0 := slen
                invoke align_up_page
                if r0 == 0 then
                    movi @t1, err.ERR_RANGE
                    mem64[stack + frame.err_st] = t1
                    goto .fail
                end
                mem64[stack + frame.saln] = r0

                movi @a0, H_SELF_SPACE
                a1 = 0
                a2 := svmo
                a3 = 0
                a4 = mem64[stack + frame.saln]
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    mem64[stack + frame.err_st] = r1
                    goto .fail
                end
                sva := r0

                // 3. Independently verify SIG0 with exefmt.verify_sig0 before installing!
                a0 := sva
                a1 := slen
                addr_stack @a2, frame.pub32
                a3 = exe.SIG0_TRUST_LOCAL_REBUILD
                invoke exefmt.verify_sig0
                if r0 ~= exe.EXE_OK then
                    mem64[stack + frame.err_st] = r0
                    goto .fail
                end
                if r1 ~= exe.SIG0_TRUST_LOCAL_REBUILD then
                    movi @t1, err.ERR_ACCESS
                    mem64[stack + frame.err_st] = t1
                    goto .fail
                end

                t0 = mem64[stack + frame.out_vmo_p]
                mem64[t0] = svmo
                t0 = mem64[stack + frame.out_va_p]
                mem64[t0] = sva
                t0 = mem64[stack + frame.out_len_p]
                mem64[t0] = slen
                t0 = mem64[stack + frame.out_aln_p]
                t1 = mem64[stack + frame.saln]
                mem64[t0] = t1
                r0 = err.OK
                goto .done

            .fail:
                a0 := svmo
                a1 := sva
                a2 = mem64[stack + frame.saln]
                invoke unmap_and_close_vmo
                r0 = mem64[stack + frame.err_st]
            .done:
            end
            ret
        end

    // ------------------------------------------------------------------------
    // CLI Subcommands: status, rebuild, run, rollback, snapshots
    // ------------------------------------------------------------------------

    align 4
    print_usage:
        do
            let a0 @ abi.arg0
            frame save abi.lr, align 16
                addr @a0, msg_usage
                invoke con_write_cstr
            end
            ret
        end

    // cmd_status(arg0=dir_ptr, arg1=dir_len) -> ret0=exit_code
    align 4
    cmd_status:
        do
            let dir_id @ abi.s0, kvmo @ abi.s1, kva @ abi.s2, off @ abi.s3, page_len @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ent_p: u64, dir_p: u64, dir_n: u64, klen: u64, kaln: u64, ilen: u64, rc: u64, oinfo: u8[sproto.ObjectInfo.SIZE], cursor: u8[sproto.DirectoryCursor.SIZE]), align 16
                mem64[stack + frame.dir_p] = a0
                mem64[stack + frame.dir_n] = a1
                kvmo = 0
                kva = 0
                t0 = 0
                mem64[stack + frame.kaln] = t0
                t0 = 1
                mem64[stack + frame.rc] = t0

                addr @t0, g_gfs_root_h
                t0 = mem64[t0]
                if t0 == 0 then
                    addr @a0, msg_no_gfs
                    invoke con_write_cstr
                    goto .done
                end

                // 1. Load /System/Toolchain/std/manifest.kidx (reuse frame.oinfo[0..31] for out slots)
                addr_stack @a0, frame.oinfo
                a1 := a0
                a1 += 8
                a2 := a0
                a2 += 16
                a3 := a0
                a3 += 24
                invoke load_kidx_manifest
                if r0 ~= err.OK then
                    mem64[stack + frame.ilen] = r0
                    addr @a0, msg_no_kidx
                    invoke con_write_cstr
                    a0 = mem64[stack + frame.ilen]
                    invoke con_write_i64
                    addr @a0, msg_err_close
                    invoke con_write_cstr
                    goto .done
                end
                addr_stack @t0, frame.oinfo
                kvmo = mem64[t0 + 0]
                kva = mem64[t0 + 8]
                t1 = mem64[t0 + 16]
                mem64[stack + frame.klen] = t1
                t1 = mem64[t0 + 24]
                mem64[stack + frame.kaln] = t1

                // 2. Open target directory
                addr @t0, g_gfs_root_h
                a0 = mem64[t0]
                addr @a1, g_gfs_port
                a2 = 0
                a3 = mem64[stack + frame.dir_p]
                a4 = mem64[stack + frame.dir_n]
                addr_stack @a5, frame.oinfo
                invoke storage.open_path
                if r0 ~= err.OK then
                    mem64[stack + frame.ilen] = r0
                    addr @a0, msg_dir_err
                    invoke con_write_cstr
                    a0 = mem64[stack + frame.ilen]
                    invoke con_write_i64
                    addr @a0, msg_err_close
                    invoke con_write_cstr
                    goto .cleanup_kidx
                end
                addr_stack @t0, frame.oinfo
                t1 = mem16[t0 + sproto.ObjectInfo.kind]
                if t1 ~= sproto.OBJECT_KIND_DIRECTORY then
                    addr @a0, msg_bad_path
                    invoke con_write_cstr
                    goto .cleanup_kidx
                end
                dir_id = mem64[t0 + sproto.ObjectInfo.object_id]

                // 3. Paginate directory entries and inspect every .exe file
                addr_stack @t0, frame.cursor
                t1 = 0
                mem64[t0 + sproto.DirectoryCursor.primary] = t1
                mem64[t0 + sproto.DirectoryCursor.secondary] = t1

            .page_loop:
                addr @t0, g_gfs_root_h
                a0 = mem64[t0]
                addr @a1, g_gfs_port
                a2 := dir_id
                addr_stack @a3, frame.cursor
                addr @a4, g_dir_buf
                movi @a5, 3824
                invoke storage.list_directory
                if r1 ~= err.OK then
                    mem64[stack + frame.ilen] = r1
                    addr @a0, msg_list_err
                    invoke con_write_cstr
                    a0 = mem64[stack + frame.ilen]
                    invoke con_write_i64
                    addr @a0, msg_err_close
                    invoke con_write_cstr
                    goto .cleanup_kidx
                end
                page_len := r0
                if page_len == 0 then
                    goto .status_ok
                end

                off = 0
            .ent_loop:
                t0 := off
                t0 += sproto.DirectoryListEntry.SIZE
                if t0 >u page_len then
                    goto .page_next
                end

                addr @t0, g_dir_buf
                t0 += off
                mem64[stack + frame.ent_p] = t0
                t1:32 = mem32[t0 + sproto.DirectoryListEntry.inline_name_bytes]
                mem64[stack + frame.ilen] = t1
                a0 := off
                a0 += sproto.DirectoryListEntry.SIZE
                a0 += t1
                if a0 >u page_len then
                    goto .page_next
                end

                t0 = mem64[stack + frame.ent_p]
                t0 = mem16[t0 + sproto.DirectoryListEntry.kind]
                if t0 == sproto.OBJECT_KIND_FILE then
                    a0 = mem64[stack + frame.ent_p]
                    a0 += sproto.DirectoryListEntry.SIZE
                    a1 := t1
                    addr @a2, str_suf_exe
                    a3 = 4
                    invoke ends_with_suffix
                    if r0 ~= 0 then
                        // Inspect EXE1 + DEP0 + DBG0 + SIG0
                        t0 = mem64[stack + frame.ent_p]
                        a0 = mem64[t0 + sproto.DirectoryListEntry.object_id]
                        a1 := kva
                        a2 = mem64[stack + frame.klen]
                        addr @a3, g_inspect_res
                        invoke inspect_exe_object

                        // Print "<name>  <STATUS>  build_id=<16 hex|none>  <signed|unsigned>\n"
                        a0 = mem64[stack + frame.ent_p]
                        a0 += sproto.DirectoryListEntry.SIZE
                        a1 = mem64[stack + frame.ilen]
                        invoke con_write_all

                        addr @a0, str_sep2
                        invoke con_write_cstr

                        addr @t0, g_inspect_res
                        t1 = mem64[t0 + ExeInspectResult.status]
                        if t1 == ST_FRESH then
                            addr @a0, str_st_fresh
                        elseif t1 == ST_STALE_PATCH then
                            addr @a0, str_st_patch
                        elseif t1 == ST_STALE_MINOR then
                            addr @a0, str_st_minor
                        elseif t1 == ST_STALE_MAJOR then
                            addr @a0, str_st_major
                        elseif t1 == ST_LEGACY then
                            addr @a0, str_st_legacy
                        else
                            addr @a0, str_st_invalid
                        end
                        invoke con_write_cstr

                        addr @a0, str_bid_pfx
                        invoke con_write_cstr

                        addr @t0, g_inspect_res
                        t1 = mem64[t0 + ExeInspectResult.has_build_id]
                        if t1 ~= 0 then
                            a0 := t0
                            a0 += ExeInspectResult.build_id
                            a1 = 8              // first 8 bytes = 16 hex chars
                            invoke con_write_hex
                        else
                            addr @a0, str_bid_none
                            invoke con_write_cstr
                        end

                        addr @t0, g_inspect_res
                        t1 = mem64[t0 + ExeInspectResult.has_sig0]
                        if t1 ~= 0 then
                            addr @a0, str_signed
                        else
                            addr @a0, str_unsigned
                        end
                        invoke con_write_cstr
                    end
                end

                t0 = mem64[stack + frame.ilen]
                t0 += 7
                movi @t1, ~7
                t0 &= t1
                off += sproto.DirectoryListEntry.SIZE
                off += t0
                goto .ent_loop

            .page_next:
                addr_stack @t0, frame.cursor
                a0 = mem64[t0 + sproto.DirectoryCursor.primary]
                a1 = mem64[t0 + sproto.DirectoryCursor.secondary]
                a0 |= a1
                if a0 ~= 0 then
                    goto .page_loop
                end

            .status_ok:
                t0 = 0
                mem64[stack + frame.rc] = t0

            .cleanup_kidx:
                a0 := kvmo
                a1 := kva
                a2 = mem64[stack + frame.kaln]
                invoke unmap_and_close_vmo
            .done:
                r0 = mem64[stack + frame.rc]
            end
            ret
        end

    // rebuild_single(arg0=src_ptr, arg1=src_len, arg2=out_ptr, arg3=out_len, arg4=take_snapshot) -> ret0=exit_code
    // Orchestrates: optional snapshot -> zero-key sapphire.exe sandbox -> EXE1 validation + build_id
    // NOOP_EQUIVALENT skip -> isolated signer.exe SIGN_LOCAL + independent verify_sig0 -> atomic install.
    align 4
    rebuild_single:
        do
            let img_vmo @ abi.s0, new_vmo @ abi.s1, new_va @ abi.s2, fin_vmo @ abi.s3, fin_va @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(fin_len: u64, src_p: u64, src_n: u64, out_p: u64, out_n: u64, take_snap: u64, src_dir_oid: u64, src_arg_p: u64, src_arg_n: u64, out_leaf_p: u64, out_leaf_n: u64, std_oid: u64, temp_oid: u64, reb_oid: u64, has_old_bid: u64, new_len: u64, new_aln: u64, fin_aln: u64, was_signed: u64, tmp_u64: u64, rc: u64, oinfo: u8[sproto.ObjectInfo.SIZE], pol: u8[exefmt.ExePolicy.SIZE], einfo: u8[exefmt.ExeInfo.SIZE]), align 16
                mem64[stack + frame.src_p] = a0
                mem64[stack + frame.src_n] = a1
                mem64[stack + frame.out_p] = a2
                mem64[stack + frame.out_n] = a3
                mem64[stack + frame.take_snap] = a4
                img_vmo = 0
                new_vmo = 0
                new_va = 0
                fin_vmo = 0
                fin_va = 0
                t0 = 0
                mem64[stack + frame.fin_len] = t0
                mem64[stack + frame.has_old_bid] = t0
                mem64[stack + frame.new_aln] = t0
                mem64[stack + frame.fin_aln] = t0
                mem64[stack + frame.was_signed] = t0
                t0 = 1
                mem64[stack + frame.rc] = t0

                addr @t0, g_gfs_root_h
                t0 = mem64[t0]
                if t0 == 0 then
                    addr @a0, msg_no_gfs
                    invoke con_write_cstr
                    goto .cleanup
                end

                // 1. Normalize & validate paths (reject empty or '..' traversal)
                a0 = mem64[stack + frame.src_p]
                a1 = mem64[stack + frame.src_n]
                invoke storage.strip_slashes
                mem64[stack + frame.src_p] = r0
                mem64[stack + frame.src_n] = r1
                if r1 == 0 then
                    addr @a0, msg_bad_path
                    invoke con_write_cstr
                    goto .cleanup
                end
                a0 := r0
                a1 := r1
                invoke path_has_dotdot
                if r0 ~= 0 then
                    addr @a0, msg_bad_path
                    invoke con_write_cstr
                    goto .cleanup
                end

                a0 = mem64[stack + frame.out_p]
                a1 = mem64[stack + frame.out_n]
                invoke storage.strip_slashes
                mem64[stack + frame.out_p] = r0
                mem64[stack + frame.out_n] = r1
                if r1 == 0 then
                    addr @a0, msg_bad_path
                    invoke con_write_cstr
                    goto .cleanup
                end
                a0 := r0
                a1 := r1
                invoke path_has_dotdot
                if r0 ~= 0 then
                    addr @a0, msg_bad_path
                    invoke con_write_cstr
                    goto .cleanup
                end

                // Extract <out_leaf> from <out_rel_path>
                a0 = mem64[stack + frame.out_p]
                a1 = mem64[stack + frame.out_n]
                invoke storage.split_parent_leaf
                if r1 == 0 then
                    t0 = mem64[stack + frame.out_p]
                    t1 = mem64[stack + frame.out_n]
                    mem64[stack + frame.out_leaf_p] = t0
                    mem64[stack + frame.out_leaf_n] = t1
                else
                    t0 = mem64[stack + frame.out_p]
                    t0 += r1
                    mem64[stack + frame.out_leaf_p] = t0
                    t1 = mem64[stack + frame.out_n]
                    t1 -= r1
                    mem64[stack + frame.out_leaf_n] = t1
                end
                t0 = mem64[stack + frame.out_leaf_n]
                if t0 == 0 then
                    addr @a0, msg_bad_path
                    invoke con_write_cstr
                    goto .cleanup
                end

                // 2. Resolve source file & anchor directory (H_TC_SRC_DIR)
                // Case A: starts with "System/Sources/" (15 bytes) -> anchor at System/Sources
                a0 = mem64[stack + frame.src_p]
                a1 = mem64[stack + frame.src_n]
                if a1 >u 15 then
                    addr @a2, str_sources_pfx
                    a3 = 15
                    // Compare prefix
                    a1 = 15
                    invoke str.span_eq
                    if r0 ~= 0 then
                        addr @t0, g_gfs_root_h
                        a0 = mem64[t0]
                        addr @a1, g_gfs_port
                        a2 = 0
                        addr @a3, str_sources_dir
                        a4 = 14
                        addr_stack @a5, frame.oinfo
                        invoke storage.open_path
                        if r0 == err.OK then
                            addr_stack @t0, frame.oinfo
                            t1 = mem64[t0 + sproto.ObjectInfo.object_id]
                            mem64[stack + frame.src_dir_oid] = t1
                            t0 = mem64[stack + frame.src_p]
                            t0 += 15
                            mem64[stack + frame.src_arg_p] = t0
                            t1 = mem64[stack + frame.src_n]
                            t1 -= 15
                            mem64[stack + frame.src_arg_n] = t1
                            // Verify source file exists
                            addr @t0, g_gfs_root_h
                            a0 = mem64[t0]
                            addr @a1, g_gfs_port
                            a2 = mem64[stack + frame.src_dir_oid]
                            a3 = mem64[stack + frame.src_arg_p]
                            a4 = mem64[stack + frame.src_arg_n]
                            addr_stack @a5, frame.oinfo
                            invoke storage.open_path
                            if r0 == err.OK then
                                addr_stack @t0, frame.oinfo
                                t1 = mem16[t0 + sproto.ObjectInfo.kind]
                                if t1 == sproto.OBJECT_KIND_FILE then
                                    goto .src_resolved
                                end
                            end
                        end
                    end
                end

                // Case B: direct relative path from GFS root
                addr @t0, g_gfs_root_h
                a0 = mem64[t0]
                addr @a1, g_gfs_port
                a2 = 0
                a3 = mem64[stack + frame.src_p]
                a4 = mem64[stack + frame.src_n]
                addr_stack @a5, frame.oinfo
                invoke storage.open_path
                if r0 == err.OK then
                    addr_stack @t0, frame.oinfo
                    t1 = mem16[t0 + sproto.ObjectInfo.kind]
                    if t1 == sproto.OBJECT_KIND_FILE then
                        a0 = mem64[stack + frame.src_p]
                        a1 = mem64[stack + frame.src_n]
                        invoke storage.split_parent_leaf
                        if r0 == 0 then
                            if r1 == 0 then
                                t0 = 0
                                mem64[stack + frame.src_dir_oid] = t0
                                t0 = mem64[stack + frame.src_p]
                                t1 = mem64[stack + frame.src_n]
                                mem64[stack + frame.src_arg_p] = t0
                                mem64[stack + frame.src_arg_n] = t1
                                goto .src_resolved
                            end
                        end
                        // Save parent_len (r0) and leaf_off (r1)
                        mem64[stack + frame.tmp_u64] = r0
                        t0 = mem64[stack + frame.src_p]
                        t0 += r1
                        mem64[stack + frame.src_arg_p] = t0
                        t1 = mem64[stack + frame.src_n]
                        t1 -= r1
                        mem64[stack + frame.src_arg_n] = t1

                        addr @t0, g_gfs_root_h
                        a0 = mem64[t0]
                        addr @a1, g_gfs_port
                        a2 = 0
                        a3 = mem64[stack + frame.src_p]
                        a4 = mem64[stack + frame.tmp_u64]
                        addr_stack @a5, frame.oinfo
                        invoke storage.open_path
                        if r0 == err.OK then
                            addr_stack @t0, frame.oinfo
                            t1 = mem16[t0 + sproto.ObjectInfo.kind]
                            if t1 == sproto.OBJECT_KIND_DIRECTORY then
                                t1 = mem64[t0 + sproto.ObjectInfo.object_id]
                                mem64[stack + frame.src_dir_oid] = t1
                                goto .src_resolved
                            end
                        end
                    end
                end

                // Case C: relative to System/Sources/
                addr @t0, g_gfs_root_h
                a0 = mem64[t0]
                addr @a1, g_gfs_port
                a2 = 0
                addr @a3, str_sources_dir
                a4 = 14
                addr_stack @a5, frame.oinfo
                invoke storage.open_path
                if r0 == err.OK then
                    addr_stack @t0, frame.oinfo
                    t1 = mem64[t0 + sproto.ObjectInfo.object_id]
                    mem64[stack + frame.src_dir_oid] = t1
                    addr @t0, g_gfs_root_h
                    a0 = mem64[t0]
                    addr @a1, g_gfs_port
                    a2 := t1
                    a3 = mem64[stack + frame.src_p]
                    a4 = mem64[stack + frame.src_n]
                    addr_stack @a5, frame.oinfo
                    invoke storage.open_path
                    if r0 == err.OK then
                        addr_stack @t0, frame.oinfo
                        t1 = mem16[t0 + sproto.ObjectInfo.kind]
                        if t1 == sproto.OBJECT_KIND_FILE then
                            t0 = mem64[stack + frame.src_p]
                            t1 = mem64[stack + frame.src_n]
                            mem64[stack + frame.src_arg_p] = t0
                            mem64[stack + frame.src_arg_n] = t1
                            goto .src_resolved
                        end
                    end
                end

                addr @a0, msg_src_not_found
                invoke con_write_cstr
                a0 = mem64[stack + frame.src_p]
                a1 = mem64[stack + frame.src_n]
                invoke con_write_all
                addr @a0, str_nl
                invoke con_write_cstr
                goto .cleanup

            .src_resolved:
                // 3. Optional pre-update GeodeFS snapshot
                t0 = mem64[stack + frame.take_snap]
                if t0 ~= 0 then
                    addr @t0, g_gfs_root_h
                    a0 = mem64[t0]
                    addr @a1, g_gfs_port
                    addr @a2, str_snap_pre
                    a3 = 10                     // len("pre-update")
                    invoke storage.snapshot_create
                    if r1 ~= err.OK then
                        mem64[stack + frame.tmp_u64] = r1
                        addr @a0, msg_snap_err
                        invoke con_write_cstr
                        a0 = mem64[stack + frame.tmp_u64]
                        invoke con_write_i64
                        addr @a0, msg_err_close
                        invoke con_write_cstr
                        goto .cleanup
                    end
                    mem64[stack + frame.tmp_u64] = r0
                    addr @a0, msg_snap_ok
                    invoke con_write_cstr
                    a0 = mem64[stack + frame.tmp_u64]
                    invoke con_write_u64
                    addr @a0, str_nl
                    invoke con_write_cstr
                end

                // 4. Snapshot existing <out_rel_path> DBG0.build_id (best-effort for NOOP_EQUIVALENT)
                addr @t0, g_gfs_root_h
                a0 = mem64[t0]
                addr @a1, g_gfs_port
                a2 = 0
                a3 = mem64[stack + frame.out_p]
                a4 = mem64[stack + frame.out_n]
                addr_stack @a5, frame.oinfo
                invoke storage.open_path
                if r0 == err.OK then
                    addr_stack @t0, frame.oinfo
                    t1 = mem16[t0 + sproto.ObjectInfo.kind]
                    if t1 == sproto.OBJECT_KIND_FILE then
                        a0 = mem64[t0 + sproto.ObjectInfo.size_bytes]
                        if a0 >=u exe.ExeHeader.SIZE then
                            movi @t1, MAX_IMAGE_BYTES
                            if a0 <=u t1 then
                                mem64[stack + frame.new_len] = a0
                                invoke align_up_page
                                if r0 ~= 0 then
                                    mem64[stack + frame.new_aln] = r0
                                    addr @t0, g_gfs_root_h
                                    a0 = mem64[t0]
                                    addr @a1, g_gfs_port
                                    addr_stack @t1, frame.oinfo
                                    a2 = mem64[t1 + sproto.ObjectInfo.object_id]
                                    addr_stack @a3, frame.tmp_u64
                                    invoke storage.map_file_as_memory
                                    if r0 == err.OK then
                                        new_vmo = mem64[stack + frame.tmp_u64]
                                        movi @a0, H_SELF_SPACE
                                        a1 = 0
                                        a2 := new_vmo
                                        a3 = 0
                                        a4 = mem64[stack + frame.new_aln]
                                        a5 = mm.VM_PROT_READ
                                        invoke usys.u_sys_vm_map
                                        if r1 == err.OK then
                                            new_va := r0
                                            a0 := new_va
                                            a1 = mem64[stack + frame.new_len]
                                            a2 = 0
                                            addr_stack @a3, frame.einfo
                                            invoke exefmt.validate
                                            if r0 == exe.EXE_OK then
                                                addr_stack @t0, frame.einfo
                                                a1:32 = mem32[t0 + exefmt.ExeInfo.dbg0_off]
                                                a2:32 = mem32[t0 + exefmt.ExeInfo.dbg0_size]
                                                if a1:32 ~= 0 then
                                                    if a2:32 >=u exe.ExeDbgHeader.SIZE then
                                                        addr @a0, g_old_bid
                                                        a1 += new_va
                                                        a1 += exe.ExeDbgHeader.build_id
                                                        a2 = 32
                                                        invoke mem.copy
                                                        t1 = 1
                                                        mem64[stack + frame.has_old_bid] = t1
                                                    end
                                                end
                                            end
                                        end
                                        a0 := new_vmo
                                        a1 := new_va
                                        a2 = mem64[stack + frame.new_aln]
                                        invoke unmap_and_close_vmo
                                        new_vmo = 0
                                        new_va = 0
                                        t0 = 0
                                        mem64[stack + frame.new_aln] = t0
                                    end
                                end
                            end
                        end
                    end
                end

                // 5. Open /System/Toolchain/std and ensure /Temp/rebuild exists
                addr @t0, g_gfs_root_h
                a0 = mem64[t0]
                addr @a1, g_gfs_port
                a2 = 0
                addr @a3, str_std_dir
                a4 = 20                         // len("System/Toolchain/std")
                addr_stack @a5, frame.oinfo
                invoke storage.open_path
                if r0 ~= err.OK then
                    mem64[stack + frame.tmp_u64] = r0
                    addr @a0, msg_dir_err
                    invoke con_write_cstr
                    a0 = mem64[stack + frame.tmp_u64]
                    invoke con_write_i64
                    addr @a0, msg_err_close
                    invoke con_write_cstr
                    goto .cleanup
                end
                addr_stack @t0, frame.oinfo
                t1 = mem64[t0 + sproto.ObjectInfo.object_id]
                mem64[stack + frame.std_oid] = t1

                a0 = 0
                addr @a1, str_temp_dir
                a2 = 4                          // "Temp"
                addr_stack @a3, frame.temp_oid
                invoke ensure_dir_child
                if r0 ~= err.OK then
                    mem64[stack + frame.tmp_u64] = r0
                    addr @a0, msg_dir_err
                    invoke con_write_cstr
                    a0 = mem64[stack + frame.tmp_u64]
                    invoke con_write_i64
                    addr @a0, msg_err_close
                    invoke con_write_cstr
                    goto .cleanup
                end

                a0 = mem64[stack + frame.temp_oid]
                addr @a1, str_rebuild_leaf
                a2 = 7                          // "rebuild"
                addr_stack @a3, frame.reb_oid
                invoke ensure_dir_child
                if r0 ~= err.OK then
                    mem64[stack + frame.tmp_u64] = r0
                    addr @a0, msg_dir_err
                    invoke con_write_cstr
                    a0 = mem64[stack + frame.tmp_u64]
                    invoke con_write_i64
                    addr @a0, msg_err_close
                    invoke con_write_cstr
                    goto .cleanup
                end

                // 6. Load /System/Toolchain/sapphire.exe as sealed exec VMO & build RO args VMO
                addr @a0, str_sapphire_exe
                a1 = 29                         // len("System/Toolchain/sapphire.exe")
                addr_stack @a2, frame.tmp_u64
                invoke load_sealed_exe_from_gfs
                if r0 ~= err.OK then
                    mem64[stack + frame.tmp_u64] = r0
                    addr @a0, msg_sandbox_err
                    invoke con_write_cstr
                    a0 = mem64[stack + frame.tmp_u64]
                    invoke con_write_i64
                    addr @a0, msg_err_close
                    invoke con_write_cstr
                    goto .cleanup
                end
                img_vmo = mem64[stack + frame.tmp_u64]

                a0 = mem64[stack + frame.out_leaf_p]
                a1 = mem64[stack + frame.out_leaf_n]
                a2 = mem64[stack + frame.src_arg_p]
                a3 = mem64[stack + frame.src_arg_n]
                addr_stack @a4, frame.tmp_u64
                invoke build_sapphire_args_vmo
                if r0 ~= err.OK then
                    mem64[stack + frame.tmp_u64] = r0
                    addr @a0, msg_sandbox_err
                    invoke con_write_cstr
                    a0 = mem64[stack + frame.tmp_u64]
                    invoke con_write_i64
                    addr @a0, msg_err_close
                    invoke con_write_cstr
                    goto .cleanup
                end

                // 7. Execute sapphire.exe inside bounded 64 MiB zero-key sandbox Job
                a0 = mem64[stack + frame.std_oid]
                a1 = mem64[stack + frame.src_dir_oid]
                a2 = mem64[stack + frame.reb_oid]
                a3 = mem64[stack + frame.tmp_u64]   // args_vmo (consumed by spawn_sapphire_sandbox)
                a4 := img_vmo
                addr_stack @a5, frame.tmp_u64       // out_exit_code
                invoke spawn_sapphire_sandbox
                if r0 ~= err.OK then
                    mem64[stack + frame.tmp_u64] = r0
                    addr @a0, msg_sandbox_err
                    invoke con_write_cstr
                    a0 = mem64[stack + frame.tmp_u64]
                    invoke con_write_i64
                    addr @a0, msg_err_close
                    invoke con_write_cstr
                    goto .cleanup
                end

                a0 := img_vmo
                invoke close_handle_if_valid
                img_vmo = 0

                t0 = mem64[stack + frame.tmp_u64]
                if t0 ~= 0 then
                    addr @a0, msg_sapphire_rc
                    invoke con_write_cstr
                    a0 = mem64[stack + frame.tmp_u64]
                    invoke con_write_i64
                    addr @a0, str_nl
                    invoke con_write_cstr
                    goto .cleanup
                end

                // 8. Load & validate newly built unsigned EXE1 from /Temp/rebuild/<out_leaf>
                addr @a0, str_temp_rebuild
                a1 = 12                         // len("Temp/rebuild")
                a2 = mem64[stack + frame.out_leaf_p]
                a3 = mem64[stack + frame.out_leaf_n]
                addr @a4, g_path_tmp0
                a5 = 512
                invoke join_path_2
                if r0 == 0 then
                    addr @a0, msg_bad_path
                    invoke con_write_cstr
                    goto .cleanup
                end

                a4 := r0
                addr @t0, g_gfs_root_h
                a0 = mem64[t0]
                addr @a1, g_gfs_port
                a2 = 0
                addr @a3, g_path_tmp0
                addr_stack @a5, frame.oinfo
                invoke storage.open_path
                if r0 ~= err.OK then
                    mem64[stack + frame.tmp_u64] = r0
                    addr @a0, msg_bad_new_exe
                    invoke con_write_cstr
                    a0 = mem64[stack + frame.tmp_u64]
                    invoke con_write_i64
                    addr @a0, msg_err_close
                    invoke con_write_cstr
                    goto .cleanup
                end

                addr_stack @t0, frame.oinfo
                t1 = mem64[t0 + sproto.ObjectInfo.size_bytes]
                if t1 <u exe.ExeHeader.SIZE then
                    movi @t0, err.ERR_INVAL
                    mem64[stack + frame.tmp_u64] = t0
                    addr @a0, msg_bad_new_exe
                    invoke con_write_cstr
                    a0 = mem64[stack + frame.tmp_u64]
                    invoke con_write_i64
                    addr @a0, msg_err_close
                    invoke con_write_cstr
                    goto .cleanup
                end
                movi @a4, MAX_IMAGE_BYTES
                if t1 >u a4 then
                    movi @t0, err.ERR_RANGE
                    mem64[stack + frame.tmp_u64] = t0
                    addr @a0, msg_bad_new_exe
                    invoke con_write_cstr
                    a0 = mem64[stack + frame.tmp_u64]
                    invoke con_write_i64
                    addr @a0, msg_err_close
                    invoke con_write_cstr
                    goto .cleanup
                end
                mem64[stack + frame.new_len] = t1

                a0 := t1
                invoke align_up_page
                if r0 == 0 then
                    goto .cleanup
                end
                mem64[stack + frame.new_aln] = r0

                addr @t0, g_gfs_root_h
                a0 = mem64[t0]
                addr @a1, g_gfs_port
                addr_stack @t1, frame.oinfo
                a2 = mem64[t1 + sproto.ObjectInfo.object_id]
                addr_stack @a3, frame.tmp_u64
                invoke storage.map_file_as_memory
                if r0 ~= err.OK then
                    mem64[stack + frame.tmp_u64] = r0
                    addr @a0, msg_bad_new_exe
                    invoke con_write_cstr
                    a0 = mem64[stack + frame.tmp_u64]
                    invoke con_write_i64
                    addr @a0, msg_err_close
                    invoke con_write_cstr
                    goto .cleanup
                end
                new_vmo = mem64[stack + frame.tmp_u64]

                movi @a0, H_SELF_SPACE
                a1 = 0
                a2 := new_vmo
                a3 = 0
                a4 = mem64[stack + frame.new_aln]
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .cleanup
                end
                new_va := r0

                // Strict host-arch EXE_KIND_USER validation via exe/exe.asm
                addr_stack @a0, frame.pol
                a1 = exefmt.ExePolicy.SIZE
                invoke mem.zero
                addr_stack @t0, frame.pol
                t1 = HOST_EXE_ARCH
                mem8[t0 + exefmt.ExePolicy.expected_arch] = t1
                t1 = exe.EXE_KIND_USER
                mem8[t0 + exefmt.ExePolicy.expected_kind] = t1
                t1 = typ.PAGE_SHIFT
                mem8[t0 + exefmt.ExePolicy.host_page_shift] = t1

                a0 := new_va
                a1 = mem64[stack + frame.new_len]
                a2 := t0
                addr_stack @a3, frame.einfo
                invoke exefmt.validate
                if r0 ~= exe.EXE_OK then
                    mem64[stack + frame.tmp_u64] = r0
                    addr @a0, msg_bad_new_exe
                    invoke con_write_cstr
                    a0 = mem64[stack + frame.tmp_u64]
                    invoke con_write_i64
                    addr @a0, msg_err_close
                    invoke con_write_cstr
                    goto .cleanup
                end

                // Validate DEP0 if present
                addr_stack @t0, frame.einfo
                a2:32 = mem32[t0 + exefmt.ExeInfo.dep0_off]
                if a2:32 ~= 0 then
                    a3:32 = mem32[t0 + exefmt.ExeInfo.dep0_size]
                    a0 := new_va
                    a1 = mem64[stack + frame.new_len]
                    invoke exefmt.validate_dep0
                    if r0 ~= exe.EXE_OK then
                        mem64[stack + frame.tmp_u64] = r0
                        addr @a0, msg_bad_new_exe
                        invoke con_write_cstr
                        a0 = mem64[stack + frame.tmp_u64]
                        invoke con_write_i64
                        addr @a0, msg_err_close
                        invoke con_write_cstr
                        goto .cleanup
                    end
                end

                // 9. DBG0.build_id equivalence check: skip replacement if NOOP_EQUIVALENT!
                t0 = mem64[stack + frame.has_old_bid]
                if t0 ~= 0 then
                    addr_stack @t0, frame.einfo
                    a1:32 = mem32[t0 + exefmt.ExeInfo.dbg0_off]
                    a2:32 = mem32[t0 + exefmt.ExeInfo.dbg0_size]
                    if a1:32 ~= 0 then
                        if a2:32 >=u exe.ExeDbgHeader.SIZE then
                            a0 := new_va
                            a0 += a1
                            a0 += exe.ExeDbgHeader.build_id
                            addr @a1, g_old_bid
                            a2 = 32
                            invoke mem.eq
                            if r0 ~= 0 then
                                a0 = mem64[stack + frame.out_p]
                                a1 = mem64[stack + frame.out_n]
                                invoke con_write_all
                                addr @a0, msg_noop_equiv
                                invoke con_write_cstr
                                t0 = 0
                                mem64[stack + frame.rc] = t0
                                goto .cleanup
                            end
                        end
                    end
                end

                // 10. Sign outside compiler sandbox via signer.exe if H_UPD_SIGNER_CTL present
                addr @t0, g_signer_ctl_h
                t0 = mem64[t0]
                if t0 ~= 0 then
                    // Unmap our RO view before moving new_vmo to signer.exe
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, H_SELF_SPACE
                    a2 := new_va
                    a3 = mem64[stack + frame.new_aln]
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    new_va = 0

                    a0 := new_vmo
                    new_vmo = 0                 // ownership transferred to signer_sign_and_verify
                    a1 = mem64[stack + frame.new_len]
                    addr_stack @a2, frame.oinfo // reuse oinfo[0..31] for 4 output pointers
                    a3 := a2
                    a3 += 8
                    a4 := a2
                    a4 += 16
                    a5 := a2
                    a5 += 24
                    invoke signer_sign_and_verify
                    if r0 ~= err.OK then
                        mem64[stack + frame.tmp_u64] = r0
                        addr @a0, msg_sign_err
                        invoke con_write_cstr
                        a0 = mem64[stack + frame.tmp_u64]
                        invoke con_write_i64
                        addr @a0, msg_err_close
                        invoke con_write_cstr
                        goto .cleanup
                    end
                    addr_stack @t0, frame.oinfo
                    fin_vmo = mem64[t0 + 0]
                    fin_va = mem64[t0 + 8]
                    t1 = mem64[t0 + 16]
                    mem64[stack + frame.fin_len] = t1
                    t1 = mem64[t0 + 24]
                    mem64[stack + frame.fin_aln] = t1
                    t1 = 1
                    mem64[stack + frame.was_signed] = t1
                else
                    fin_vmo := new_vmo
                    fin_va := new_va
                    t1 = mem64[stack + frame.new_len]
                    mem64[stack + frame.fin_len] = t1
                    t1 = mem64[stack + frame.new_aln]
                    mem64[stack + frame.fin_aln] = t1
                    new_vmo = 0
                    new_va = 0
                end

                // 11. Atomic install via storage.write_path_atomic (MVCC tx + RENAME_FLAG_REPLACE)
                addr @t0, g_gfs_root_h
                a0 = mem64[t0]
                addr @a1, g_gfs_port
                a2 = mem64[stack + frame.out_p]
                a3 = mem64[stack + frame.out_n]
                a4 := fin_va
                a5 = mem64[stack + frame.fin_len]
                invoke storage.write_path_atomic
                if r0 ~= err.OK then
                    mem64[stack + frame.tmp_u64] = r0
                    addr @a0, msg_install_err
                    invoke con_write_cstr
                    a0 = mem64[stack + frame.tmp_u64]
                    invoke con_write_i64
                    addr @a0, msg_err_close
                    invoke con_write_cstr
                    goto .cleanup
                end

                addr @t0, g_gfs_root_h
                a0 = mem64[t0]
                addr @a1, g_gfs_port
                invoke storage.flush_volume

                addr @a0, msg_installed_pfx
                invoke con_write_cstr
                a0 = mem64[stack + frame.out_p]
                a1 = mem64[stack + frame.out_n]
                invoke con_write_all
                addr @a0, msg_installed_mid
                invoke con_write_cstr
                a0 = mem64[stack + frame.fin_len]
                invoke con_write_u64
                t0 = mem64[stack + frame.was_signed]
                if t0 ~= 0 then
                    addr @a0, msg_installed_sig
                else
                    addr @a0, msg_installed_uns
                end
                invoke con_write_cstr

                t0 = 0
                mem64[stack + frame.rc] = t0

            .cleanup:
                a0 := fin_vmo
                a1 := fin_va
                a2 = mem64[stack + frame.fin_aln]
                invoke unmap_and_close_vmo
                a0 := new_vmo
                a1 := new_va
                a2 = mem64[stack + frame.new_aln]
                invoke unmap_and_close_vmo
                a0 := img_vmo
                invoke close_handle_if_valid
                r0 = mem64[stack + frame.rc]
            end
            ret
        end

    // cmd_run(arg0=dir_ptr, arg1=dir_len) -> ret0=exit_code
    // Scans dir against manifest.kidx, blocks STALE_MAJOR targets, takes ONE pre-update snapshot
    // if >= 1 STALE_PATCH/STALE_MINOR target exists, and rebuilds each atomically.
    align 4
    cmd_run:
        do
            let dir_id @ abi.s0, kvmo @ abi.s1, kva @ abi.s2, off @ abi.s3, page_len @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ent_p: u64, dir_p: u64, dir_n: u64, klen: u64, kaln: u64, ilen: u64, major_cnt: u64, idx: u64, rc: u64, oinfo: u8[sproto.ObjectInfo.SIZE], cursor: u8[sproto.DirectoryCursor.SIZE]), align 16
                mem64[stack + frame.dir_p] = a0
                mem64[stack + frame.dir_n] = a1
                kvmo = 0
                kva = 0
                t0 = 0
                mem64[stack + frame.kaln] = t0
                mem64[stack + frame.major_cnt] = t0
                addr @t1, g_stale_count
                mem64[t1] = t0
                t0 = 1
                mem64[stack + frame.rc] = t0

                addr @t0, g_gfs_root_h
                t0 = mem64[t0]
                if t0 == 0 then
                    addr @a0, msg_no_gfs
                    invoke con_write_cstr
                    goto .done
                end

                // 1. Load manifest.kidx
                addr_stack @a0, frame.oinfo
                a1 := a0
                a1 += 8
                a2 := a0
                a2 += 16
                a3 := a0
                a3 += 24
                invoke load_kidx_manifest
                if r0 ~= err.OK then
                    mem64[stack + frame.ilen] = r0
                    addr @a0, msg_no_kidx
                    invoke con_write_cstr
                    a0 = mem64[stack + frame.ilen]
                    invoke con_write_i64
                    addr @a0, msg_err_close
                    invoke con_write_cstr
                    goto .done
                end
                addr_stack @t0, frame.oinfo
                kvmo = mem64[t0 + 0]
                kva = mem64[t0 + 8]
                t1 = mem64[t0 + 16]
                mem64[stack + frame.klen] = t1
                t1 = mem64[t0 + 24]
                mem64[stack + frame.kaln] = t1

                // 2. Open target dir
                addr @t0, g_gfs_root_h
                a0 = mem64[t0]
                addr @a1, g_gfs_port
                a2 = 0
                a3 = mem64[stack + frame.dir_p]
                a4 = mem64[stack + frame.dir_n]
                addr_stack @a5, frame.oinfo
                invoke storage.open_path
                if r0 ~= err.OK then
                    mem64[stack + frame.ilen] = r0
                    addr @a0, msg_dir_err
                    invoke con_write_cstr
                    a0 = mem64[stack + frame.ilen]
                    invoke con_write_i64
                    addr @a0, msg_err_close
                    invoke con_write_cstr
                    goto .cleanup_kidx
                end
                addr_stack @t0, frame.oinfo
                t1 = mem16[t0 + sproto.ObjectInfo.kind]
                if t1 ~= sproto.OBJECT_KIND_DIRECTORY then
                    addr @a0, msg_bad_path
                    invoke con_write_cstr
                    goto .cleanup_kidx
                end
                dir_id = mem64[t0 + sproto.ObjectInfo.object_id]

                // 3. Scan directory and enqueue STALE_PATCH / STALE_MINOR targets
                addr_stack @t0, frame.cursor
                t1 = 0
                mem64[t0 + sproto.DirectoryCursor.primary] = t1
                mem64[t0 + sproto.DirectoryCursor.secondary] = t1

            .page_loop:
                addr @t0, g_gfs_root_h
                a0 = mem64[t0]
                addr @a1, g_gfs_port
                a2 := dir_id
                addr_stack @a3, frame.cursor
                addr @a4, g_dir_buf
                movi @a5, 3824
                invoke storage.list_directory
                if r1 ~= err.OK then
                    goto .cleanup_kidx
                end
                page_len := r0
                if page_len == 0 then
                    goto .scan_done
                end

                off = 0
            .ent_loop:
                t0 := off
                t0 += sproto.DirectoryListEntry.SIZE
                if t0 >u page_len then
                    goto .page_next
                end

                addr @t0, g_dir_buf
                t0 += off
                mem64[stack + frame.ent_p] = t0
                t1:32 = mem32[t0 + sproto.DirectoryListEntry.inline_name_bytes]
                mem64[stack + frame.ilen] = t1
                a0 := off
                a0 += sproto.DirectoryListEntry.SIZE
                a0 += t1
                if a0 >u page_len then
                    goto .page_next
                end

                t0 = mem64[stack + frame.ent_p]
                t0 = mem16[t0 + sproto.DirectoryListEntry.kind]
                if t0 == sproto.OBJECT_KIND_FILE then
                    a0 = mem64[stack + frame.ent_p]
                    a0 += sproto.DirectoryListEntry.SIZE
                    a1 := t1
                    addr @a2, str_suf_exe
                    a3 = 4
                    invoke ends_with_suffix
                    if r0 ~= 0 then
                        t0 = mem64[stack + frame.ent_p]
                        a0 = mem64[t0 + sproto.DirectoryListEntry.object_id]
                        a1 := kva
                        a2 = mem64[stack + frame.klen]
                        addr @a3, g_inspect_res
                        invoke inspect_exe_object

                        addr @t0, g_inspect_res
                        t1 = mem64[t0 + ExeInspectResult.status]
                        if t1 == ST_STALE_MAJOR then
                            t0 = mem64[stack + frame.major_cnt]
                            t0 += 1
                            mem64[stack + frame.major_cnt] = t0
                            addr @a0, msg_major_blocked
                            invoke con_write_cstr
                            a0 = mem64[stack + frame.ent_p]
                            a0 += sproto.DirectoryListEntry.SIZE
                            a1 = mem64[stack + frame.ilen]
                            invoke con_write_all
                            addr @a0, str_nl
                            invoke con_write_cstr
                        elseif t1 == ST_STALE_PATCH then
                            goto .enqueue_stale
                        elseif t1 == ST_STALE_MINOR then
                        .enqueue_stale:
                            addr @a0, g_stale_count
                            a1 = mem64[a0]
                            if a1 <u MAX_STALE_TARGETS then
                                // Compute slot pointer = g_stale_queue + a1 * StaleTarget.SIZE (528 = 512 + 16)
                                t0 := a1
                                t0 <<= 9
                                t1 := a1
                                t1 <<= 4
                                t0 += t1
                                addr @a2, g_stale_queue
                                a2 += t0
                                mem64[stack + frame.idx] = a2   // stash StaleTarget*

                                // out_path = "<dir>/<name>"
                                a0 = mem64[stack + frame.dir_p]
                                a1 = mem64[stack + frame.dir_n]
                                a2 = mem64[stack + frame.ent_p]
                                a2 += sproto.DirectoryListEntry.SIZE
                                a3 = mem64[stack + frame.ilen]
                                a4 = mem64[stack + frame.idx]
                                a4 += StaleTarget.out_path
                                a5 = 256
                                invoke join_path_2
                                if r0 ~= 0 then
                                    t0 = mem64[stack + frame.idx]
                                    mem64[t0 + StaleTarget.out_len] = r0

                                    // src_path = DEP0 local .asm path, or fallback "System/Sources/<stem>.asm"
                                    addr @t1, g_inspect_res
                                    a2 = mem64[t1 + ExeInspectResult.src_len]
                                    if a2 ~= 0 then
                                        a0 := t0
                                        a0 += StaleTarget.src_path
                                        a1 := t1
                                        a1 += ExeInspectResult.src_path
                                        invoke mem.copy
                                        t0 = mem64[stack + frame.idx]
                                        addr @t1, g_inspect_res
                                        a2 = mem64[t1 + ExeInspectResult.src_len]
                                        mem64[t0 + StaleTarget.src_len] = a2
                                        a0 := t0
                                        a0 += StaleTarget.src_path
                                        t1 = 0
                                        mem8[a0 + a2] = t1
                                    else
                                        // Build "<stem>.asm" in g_path_tmp2, then join "System/Sources"
                                        a2 = mem64[stack + frame.ilen]
                                        a2 -= 4                 // strip ".exe"
                                        if a2 <=u 200 then
                                            addr @a0, g_path_tmp2
                                            a1 = mem64[stack + frame.ent_p]
                                            a1 += sproto.DirectoryListEntry.SIZE
                                            invoke mem.copy
                                            addr @a0, g_path_tmp2
                                            a2 = mem64[stack + frame.ilen]
                                            a2 -= 4
                                            a0 += a2
                                            addr @a1, str_suf_asm
                                            a2 = 4
                                            invoke mem.copy
                                            addr @a0, str_sources_dir
                                            a1 = 14
                                            addr @a2, g_path_tmp2
                                            a3 = mem64[stack + frame.ilen]
                                            a4 = mem64[stack + frame.idx]
                                            a4 += StaleTarget.src_path
                                            a5 = 256
                                            invoke join_path_2
                                            t0 = mem64[stack + frame.idx]
                                            mem64[t0 + StaleTarget.src_len] = r0
                                        end
                                    end

                                    t0 = mem64[stack + frame.idx]
                                    t1 = mem64[t0 + StaleTarget.src_len]
                                    if t1 ~= 0 then
                                        addr @a0, g_stale_count
                                        a1 = mem64[a0]
                                        a1 += 1
                                        mem64[a0] = a1
                                    end
                                end
                            end
                        end
                    end
                end

                t0 = mem64[stack + frame.ilen]
                t0 += 7
                movi @t1, ~7
                t0 &= t1
                off += sproto.DirectoryListEntry.SIZE
                off += t0
                goto .ent_loop

            .page_next:
                addr_stack @t0, frame.cursor
                a0 = mem64[t0 + sproto.DirectoryCursor.primary]
                a1 = mem64[t0 + sproto.DirectoryCursor.secondary]
                a0 |= a1
                if a0 ~= 0 then
                    goto .page_loop
                end

            .scan_done:
                // Release manifest.kidx VMO before spawning compiler sandboxes
                a0 := kvmo
                a1 := kva
                a2 = mem64[stack + frame.kaln]
                invoke unmap_and_close_vmo
                kvmo = 0
                kva = 0

                addr @t0, g_stale_count
                t1 = mem64[t0]
                if t1 == 0 then
                    addr @a0, msg_run_all_fresh
                    invoke con_write_cstr
                    t0 = mem64[stack + frame.major_cnt]
                    if t0 ~= 0 then
                        addr @a0, msg_run_blocked_cnt
                        invoke con_write_cstr
                        a0 = mem64[stack + frame.major_cnt]
                        invoke con_write_u64
                        addr @a0, str_nl
                        invoke con_write_cstr
                    end
                    t0 = 0
                    mem64[stack + frame.rc] = t0
                    goto .done
                end

                // 4. Take ONE pre-update snapshot covering the whole batch
                addr @t0, g_gfs_root_h
                a0 = mem64[t0]
                addr @a1, g_gfs_port
                addr @a2, str_snap_pre
                a3 = 10
                invoke storage.snapshot_create
                if r1 ~= err.OK then
                    mem64[stack + frame.ilen] = r1
                    addr @a0, msg_snap_err
                    invoke con_write_cstr
                    a0 = mem64[stack + frame.ilen]
                    invoke con_write_i64
                    addr @a0, msg_err_close
                    invoke con_write_cstr
                    goto .done
                end
                mem64[stack + frame.ilen] = r0
                addr @a0, msg_snap_ok
                invoke con_write_cstr
                a0 = mem64[stack + frame.ilen]
                invoke con_write_u64
                addr @a0, str_nl
                invoke con_write_cstr

                // 5. Rebuild every queued stale target (take_snapshot = 0)
                t0 = 0
                mem64[stack + frame.rc] = t0
                mem64[stack + frame.idx] = t0
                while t0 <u MAX_STALE_TARGETS do
                    a0 = mem64[stack + frame.idx]
                    addr @t1, g_stale_count
                    t1 = mem64[t1]
                    if a0 >=u t1 then
                        break
                    end
                    t0 := a0
                    t0 <<= 9
                    t1 := a0
                    t1 <<= 4
                    t0 += t1
                    addr @a5, g_stale_queue
                    a5 += t0

                    a0 := a5
                    a0 += StaleTarget.src_path
                    a1 = mem64[a5 + StaleTarget.src_len]
                    a2 := a5
                    a2 += StaleTarget.out_path
                    a3 = mem64[a5 + StaleTarget.out_len]
                    a4 = 0                      // snapshot already taken for batch
                    invoke rebuild_single
                    if r0 ~= 0 then
                        mem64[stack + frame.rc] = r0
                    end

                    t0 = mem64[stack + frame.idx]
                    t0 += 1
                    mem64[stack + frame.idx] = t0
                end

                t0 = mem64[stack + frame.major_cnt]
                if t0 ~= 0 then
                    addr @a0, msg_run_blocked_cnt
                    invoke con_write_cstr
                    a0 = mem64[stack + frame.major_cnt]
                    invoke con_write_u64
                    addr @a0, str_nl
                    invoke con_write_cstr
                end
                goto .done

            .cleanup_kidx:
                a0 := kvmo
                a1 := kva
                a2 = mem64[stack + frame.kaln]
                invoke unmap_and_close_vmo
            .done:
                r0 = mem64[stack + frame.rc]
            end
            ret
        end

    // cmd_rollback(arg0=snapshot_id) -> ret0=exit_code
    // Rolls back ONLY /System subtree while preserving /Home and /Settings untouched.
    align 4
    cmd_rollback:
        do
            let snap_id @ abi.s0, rb_err @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, align 16
                snap_id := a0
                addr @t0, g_gfs_root_h
                t0 = mem64[t0]
                if t0 == 0 then
                    addr @a0, msg_no_gfs
                    invoke con_write_cstr
                    r0 = 1
                    goto .done
                end

                a0 := t0
                addr @a1, g_gfs_port
                a2 := snap_id
                addr @a3, str_system_subtree
                a4 = 6                          // len("System")
                invoke storage.snapshot_rollback_subtree
                if r0 ~= err.OK then
                    rb_err := r0
                    addr @a0, msg_rb_err
                    invoke con_write_cstr
                    a0 := rb_err
                    invoke con_write_i64
                    addr @a0, msg_err_close
                    invoke con_write_cstr
                    r0 = 1
                    goto .done
                end

                addr @t0, g_gfs_root_h
                a0 = mem64[t0]
                addr @a1, g_gfs_port
                invoke storage.flush_volume

                addr @a0, msg_rb_ok_1
                invoke con_write_cstr
                a0 := snap_id
                invoke con_write_u64
                addr @a0, msg_rb_ok_2
                invoke con_write_cstr
                r0 = 0
            .done:
            end
            ret
        end

    // cmd_snapshots() -> ret0=exit_code
    align 4
    cmd_snapshots:
        do
            let cnt @ abi.s0, pay_len @ abi.s1, idx @ abi.s2, off @ abi.s3, ent_p @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(nlen: u64), align 16
                addr @t0, g_gfs_root_h
                t0 = mem64[t0]
                if t0 == 0 then
                    addr @a0, msg_no_gfs
                    invoke con_write_cstr
                    r0 = 1
                    goto .done
                end

                a0 := t0
                addr @a1, g_gfs_port
                addr @a2, g_snap_buf
                movi @a3, 3840
                invoke storage.snapshot_list
                if r1 <s 0 then
                    mem64[stack + frame.nlen] = r1
                    addr @a0, msg_snaps_err
                    invoke con_write_cstr
                    a0 = mem64[stack + frame.nlen]
                    invoke con_write_i64
                    addr @a0, msg_err_close
                    invoke con_write_cstr
                    r0 = 1
                    goto .done
                end

                cnt := r0
                pay_len := r1
                if cnt == 0 then
                    addr @a0, msg_snaps_none
                    invoke con_write_cstr
                    r0 = 0
                    goto .done
                end

                idx = 0
                off = 0
                while idx <u cnt do
                    t0 := off
                    t0 += sproto.SnapshotListEntry.SIZE
                    if t0 >u pay_len then
                        break
                    end
                    addr @ent_p, g_snap_buf
                    ent_p += off
                    t1:32 = mem32[ent_p + sproto.SnapshotListEntry.name_bytes]
                    mem64[stack + frame.nlen] = t1
                    t0 += t1
                    if t0 >u pay_len then
                        break
                    end

                    addr @a0, msg_snap_row_id
                    invoke con_write_cstr
                    a0 = mem64[ent_p + sproto.SnapshotListEntry.snapshot_id]
                    invoke con_write_u64

                    addr @a0, msg_snap_row_gen
                    invoke con_write_cstr
                    a0 = mem64[ent_p + sproto.SnapshotListEntry.generation]
                    invoke con_write_u64

                    addr @a0, msg_snap_row_name
                    invoke con_write_cstr
                    a0 := ent_p
                    a0 += sproto.SnapshotListEntry.SIZE
                    a1 = mem64[stack + frame.nlen]
                    invoke con_write_all
                    addr @a0, str_nl
                    invoke con_write_cstr

                    // Advance off by SnapshotListEntry.SIZE + align_up_8(name_bytes)
                    t0 = mem64[stack + frame.nlen]
                    t0 += 7
                    movi @t1, ~7
                    t0 &= t1
                    off += sproto.SnapshotListEntry.SIZE
                    off += t0
                    idx += 1
                end
                r0 = 0
            .done:
            end
            ret
        end

    // ========================================================================
    // Process Entry Point
    // ========================================================================
    align 4
    _start:
        do
            let rc @ abi.s0, verb @ abi.s1, argc @ abi.s2, saved_len @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                invoke discover_handles
                invoke load_args

                addr @t0, g_argc
                argc = mem64[t0]
                if argc <u 2 then
                    addr @a0, str_def_dir
                    a1 = 15                     // len("System/Commands")
                    invoke cmd_status
                    rc := r0
                    goto .exit_now
                end

                addr @t0, g_argv
                verb = mem64[t0 + 8]            // argv[1]

                // Dispatch subcommand
                a0 := verb
                addr @a1, str_cmd_status
                invoke str.eq
                if r0 ~= 0 then
                    if argc >=u 3 then
                        addr @t0, g_argv
                        a0 = mem64[t0 + 16]
                        invoke str.len
                        a1 := r0
                        addr @t0, g_argv
                        a0 = mem64[t0 + 16]
                    else
                        addr @a0, str_def_dir
                        a1 = 15
                    end
                    invoke cmd_status
                    rc := r0
                    goto .exit_now
                end

                a0 := verb
                addr @a1, str_cmd_rebuild
                invoke str.eq
                if r0 ~= 0 then
                    if argc <u 4 then
                        invoke print_usage
                        rc = 2
                        goto .exit_now
                    end
                    addr @t0, g_argv
                    a0 = mem64[t0 + 16]
                    invoke str.len
                    saved_len := r0             // src_len preserved across next str.len
                    addr @t0, g_argv
                    a0 = mem64[t0 + 24]
                    invoke str.len
                    a3 := r0                    // out_len
                    addr @t0, g_argv
                    a0 = mem64[t0 + 16]         // src_ptr
                    a1 := saved_len             // src_len
                    a2 = mem64[t0 + 24]         // out_ptr
                    a4 = 1                      // take_snapshot = 1
                    invoke rebuild_single
                    rc := r0
                    goto .exit_now
                end

                a0 := verb
                addr @a1, str_cmd_run
                invoke str.eq
                if r0 ~= 0 then
                    if argc >=u 3 then
                        addr @t0, g_argv
                        a0 = mem64[t0 + 16]
                        invoke str.len
                        a1 := r0
                        addr @t0, g_argv
                        a0 = mem64[t0 + 16]
                    else
                        addr @a0, str_def_dir
                        a1 = 15
                    end
                    invoke cmd_run
                    rc := r0
                    goto .exit_now
                end

                a0 := verb
                addr @a1, str_cmd_rollback
                invoke str.eq
                if r0 ~= 0 then
                    if argc <u 3 then
                        invoke print_usage
                        rc = 2
                        goto .exit_now
                    end
                    addr @t0, g_argv
                    a0 = mem64[t0 + 16]
                    invoke str.len
                    a1 := r0
                    addr @t0, g_argv
                    a0 = mem64[t0 + 16]
                    invoke parse_u64_dec
                    if r1 == 0 then
                        addr @a0, msg_rb_bad_id
                        invoke con_write_cstr
                        rc = 2
                        goto .exit_now
                    end
                    if r0 == 0 then
                        addr @a0, msg_rb_bad_id
                        invoke con_write_cstr
                        rc = 2
                        goto .exit_now
                    end
                    a0 := r0
                    invoke cmd_rollback
                    rc := r0
                    goto .exit_now
                end

                a0 := verb
                addr @a1, str_cmd_snapshots
                invoke str.eq
                if r0 ~= 0 then
                    invoke cmd_snapshots
                    rc := r0
                    goto .exit_now
                end

                a0 := verb
                addr @a1, str_cmd_help
                invoke str.eq
                if r0 ~= 0 then
                    invoke print_usage
                    rc = 0
                    goto .exit_now
                end
                a0 := verb
                addr @a1, str_cmd_hflag
                invoke str.eq
                if r0 ~= 0 then
                    invoke print_usage
                    rc = 0
                    goto .exit_now
                end
                a0 := verb
                addr @a1, str_cmd_helpflag
                invoke str.eq
                if r0 ~= 0 then
                    invoke print_usage
                    rc = 0
                    goto .exit_now
                end

                invoke print_usage
                rc = 2

            .exit_now:
                addr @t0, g_gfs_port
                a0 = mem64[t0]
                invoke close_handle_if_valid

                a0 = sc.SYS_PROC_EXIT
                a1 := rc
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
            ret
        end

    // Emitted freestanding libraries (strictly zero compiler code, zero SIMD!)
    emit usys.text
    emit storage.text
    emit mem.text
    emit str.text
    emit crc.text
    emit blake3.text
    emit fe.text
    emit s512.text
    emit ed25519.text
    emit exefmt.text
    emit exefmt.text_dep0
    emit exefmt.text_sig0
end
