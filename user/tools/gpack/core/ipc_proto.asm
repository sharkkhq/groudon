// user/tools/gpack/core/ipc_proto.asm — Confined gpack Worker IPC Wire Protocol (0 bytes emitted on import)
// Dual-Arch (`sysv_x64` + `aapcs64`), little-endian, compile-time layout proofs.
//
// Handle Slot Convention for confined worker invocation:
//   Slot 0..2: Standard self handles (SelfProc, SelfVmSpace, SelfJob)
//   Slot 3:    HANDLE_GPACK_CTL — OBJ_CHANNEL_END carrying GpackRequest / GpackReply + VmObj handles
//
// Security & Resource Contract:
//   - Callers seal untrusted input VmObjs read-only (SYS_VMOBJ_SEAL_EXEC with VMO_SEAL_FLAG_READ_ONLY)
//     before transfer to prevent concurrent TOCTOU mutation during validation/packing.
//   - Produced out_vmo handles (OP_SCAFFOLD_APP, OP_PACK_APP) are permanently sealed VMO_F_SEALED_RO (NX)
//     and granted with RIGHT_READ | RIGHT_MAP | RIGHT_INSPECT | RIGHT_DUP | RIGHT_TRANSFER (no WRITE/EXEC/CONTROL).

import "l0/ipc_types.asm" as ipc

// ---- Capability Slot & Protocol Constants ----
HANDLE_GPACK_CTL    = (1 << 16) | 3         // Slot 3 (gen=1): worker control ChannelEnd
GPACK_MAGIC         = 0x31445247            // "GRD1" little-endian (matches grd1.GRD1_MAGIC)
MAX_INPUT_BYTES     = 16777216              // 16 MiB max attached input VmObj

// ---- Request Opcodes (GpackRequest.op) ----
OP_VERIFY_APP       = 1                     // RO in_vmo (.app) -> GpackReply(status, runtime, entry_count, err_code)
OP_VERIFY_GRD       = 2                     // RO in_vmo (GRD1) -> GpackReply(status, entry_count, err_code)
OP_SCAFFOLD_APP     = 3                     // (name, identifier, category) -> permanently sealed RO NX `.app` out_vmo
OP_PACK_APP         = 4                     // RO in_vmo (raw GRD1 staged members) -> validated, canonically ordered sealed RO NX `.app` out_vmo

// ---- Frozen 160-Byte Request Payload (align 8) ----
struct GpackRequest, layout=c
    magic:      u32                         // +0x00  GPACK_MAGIC ("GRD1")
    op:         u16                         // +0x04  OP_VERIFY_APP / OP_VERIFY_GRD / OP_SCAFFOLD_APP / OP_PACK_APP
    name_len:   u8                          // +0x06  OP_SCAFFOLD_APP name length (1..48)
    ident_len:  u8                          // +0x07  OP_SCAFFOLD_APP identifier length (2..63)
    cat_len:    u8                          // +0x08  OP_SCAFFOLD_APP optional category length (0..24)
    _pad0:      u8[3]                       // +0x09  must be 0
    flags:      u32                         // +0x0C  reserved (must be 0)
    in_len:     u64                         // +0x10  exact byte length of attached RO in_vmo (0 for OP_SCAFFOLD_APP)
    name:       u8[48]                      // +0x18  OP_SCAFFOLD_APP display name
    identifier: u8[64]                      // +0x48  OP_SCAFFOLD_APP bundle identifier
    category:   u8[24]                      // +0x88  OP_SCAFFOLD_APP optional category
end

assert GpackRequest.SIZE == 160
assert GpackRequest.magic == 0
assert GpackRequest.op == 4
assert GpackRequest.name_len == 6
assert GpackRequest.ident_len == 7
assert GpackRequest.cat_len == 8
assert GpackRequest.flags == 12
assert GpackRequest.in_len == 16
assert GpackRequest.name == 24
assert GpackRequest.identifier == 72
assert GpackRequest.category == 136
assert GpackRequest.SIZE <= ipc.CHAN_MAX_MSG_BYTES

// ---- Frozen 32-Byte Reply Payload (align 8) ----
struct GpackReply, layout=c
    magic:       u32                        // +0x00  GPACK_MAGIC ("GRD1")
    status:      u32                        // +0x04  0 (OK) or grd1.ERR_*
    out_len:     u64                        // +0x08  exact bytes in attached sealed RO out_vmo (or 0)
    runtime:     u32                        // +0x10  0 (GRD/invalid), 1 (exe), 2 (kahlua)
    entry_count: u32                        // +0x14  member count in verified/produced archive
    err_code:    u32                        // +0x18  detailed grd1.ERR_* code (0 on OK)
    diag_line:   u32                        // +0x1C  parse diagnostic line number (0 if none)
end

assert GpackReply.SIZE == 32
assert GpackReply.magic == 0
assert GpackReply.status == 4
assert GpackReply.out_len == 8
assert GpackReply.runtime == 16
assert GpackReply.entry_count == 20
assert GpackReply.err_code == 24
assert GpackReply.diag_line == 28
assert GpackReply.SIZE <= ipc.CHAN_MAX_MSG_BYTES
