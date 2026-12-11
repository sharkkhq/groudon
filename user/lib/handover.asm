// user/lib/handover.asm — Canonical Shared Live-Handover Wire Protocol (0 bytes emitted on import)
// Spec: docs/spec/17-updates-and-versioning.md §2–§3 (Handover v1)
// Dual-Arch (`sysv_x64` + `aapcs64`), 100% PIC, `--no-simd`, `contract`-proven, pin-safe.
//
// Callers emitting `handover.text` must also emit `crc.rodata` and `crc.text` (`std/hash/crc32c.asm`).
//
// Plain-English API (`import "user/lib/handover.asm" as handover`):
//   handover.compute_blob_crc32c(buf, total_len) -> u32
//   handover.finalize_blob_header(buf, len) -> i64
//   handover.validate_blob_header(buf, len, expected_kind) -> i64

module_version 1, 0, 0

import "l0/errors.asm" as err
import "std/hash/crc32c.asm" as crc

if_arch x86
    bits 64
end

// ============================================================================
// Frozen Wire Constants
// ============================================================================

HANDOVER_MAGIC          = 0x314F4852            // "RHO1" LE
HANDOVER_BLOB_MAGIC     = 0x31424852            // "RHB1" LE
HANDOVER_VER_MAJOR      = 1
HANDOVER_VER_MINOR      = 0

// Service Kind Enum (HandoverBlobHeader.service_kind)
HO_SVC_STORAGE          = 1
HO_SVC_NETWORK          = 2
HO_SVC_PORYGON          = 3
HO_SVC_DRV_NET          = 4
HO_SVC_DRV_BLK          = 5
HO_SVC_DRV_INP          = 6
HO_SVC_DRV_RNG          = 7
HO_SVC_DRV_GPU          = 8
HO_SVC_DRV_USB          = 9
HO_SVC_MAX              = 16

// Control Operations (HandoverControlMsg.op)
HO_OP_PREPARE           = 1                     // overseer -> v(N): quiesce, checkpoint to sealed RO HandoverBlob VmObj, unbind handles
HO_OP_CHECKPOINT_OK     = 2                     // v(N) -> overseer: carries sealed RO HandoverBlob VmObj via GRANT_MOVE
HO_OP_CHECKPOINT_FAIL   = 3                     // v(N) -> overseer: aux = canonical negative error code
HO_OP_RESUME_LOCAL      = 4                     // overseer -> v(N): handover aborted pre-cutover; re-bind handles and resume
HO_OP_ACTIVATE          = 5                     // overseer -> v(N+1): carries sealed HandoverBlob VmObj + escrowed client handles via GRANT_MOVE
HO_OP_READY             = 6                     // v(N+1) -> overseer: state imported, channels bound, serving live
HO_OP_PING              = 7                     // overseer -> v(N+1): probation liveness probe
HO_OP_PONG              = 8                     // v(N+1) -> overseer: probation liveness response
HO_OP_RETIRE            = 9                     // overseer -> v(N): clean exit after v(N+1) passes probation
HO_OP_EPOCH_RESYNC      = 10                    // rollback epoch resynchronization hint

// ============================================================================
// Frozen Wire Structures (layout=c, Compile-Time Size & Offset Proofs)
// ============================================================================

struct HandoverControlMsg, layout=c
    magic:      u32                             // +0x00  HANDOVER_MAGIC ("RHO1")
    ver_major:  u16                             // +0x04  HANDOVER_VER_MAJOR (1)
    ver_minor:  u16                             // +0x06  HANDOVER_VER_MINOR (0)
    op:         u32                             // +0x08  HO_OP_*
    flags:      u32                             // +0x0C  reserved (0)
    epoch:      u64                             // +0x10  monotonic handover epoch
    aux:        u64                             // +0x18  optional error code / payload size / nonce
end
assert HandoverControlMsg.SIZE == 32
assert HandoverControlMsg.magic == 0x00
assert HandoverControlMsg.ver_major == 0x04
assert HandoverControlMsg.ver_minor == 0x06
assert HandoverControlMsg.op == 0x08
assert HandoverControlMsg.flags == 0x0C
assert HandoverControlMsg.epoch == 0x10
assert HandoverControlMsg.aux == 0x18

struct HandoverBlobHeader, layout=c
    magic:          u32                         // +0x00  HANDOVER_BLOB_MAGIC ("RHB1")
    service_kind:   u16                         // +0x04  HO_SVC_* (1..HO_SVC_MAX)
    ver_major:      u16                         // +0x06  HANDOVER_VER_MAJOR (1)
    ver_minor:      u16                         // +0x08  HANDOVER_VER_MINOR (0)
    flags:          u16                         // +0x0A  service-defined flags
    _pad:           u32                         // +0x0C  must be 0
    epoch:          u64                         // +0x10  monotonic handover epoch
    payload_bytes:  u64                         // +0x18  exact byte length of payload following this 48 B header
    entry_count:    u32                         // +0x20  number of trailing records in payload
    crc32c:         u32                         // +0x24  Castagnoli CRC32C over [0..48+payload_bytes) with [0x24..0x28)=0
    reserved:       u64                         // +0x28  must be 0
end
assert HandoverBlobHeader.SIZE == 48
assert HandoverBlobHeader.magic == 0x00
assert HandoverBlobHeader.service_kind == 0x04
assert HandoverBlobHeader.ver_major == 0x06
assert HandoverBlobHeader.ver_minor == 0x08
assert HandoverBlobHeader.flags == 0x0A
assert HandoverBlobHeader._pad == 0x0C
assert HandoverBlobHeader.epoch == 0x10
assert HandoverBlobHeader.payload_bytes == 0x18
assert HandoverBlobHeader.entry_count == 0x20
assert HandoverBlobHeader.crc32c == 0x24
assert HandoverBlobHeader.reserved == 0x28

struct NetHandoverHeader, layout=c
    local_ip:   u32                             // +0x00  IPv4 local address (NBO)
    gw_ip:      u32                             // +0x04  IPv4 gateway address (NBO)
    mask_ip:    u32                             // +0x08  IPv4 subnet mask (NBO)
    dns_ip:     u32                             // +0x0C  IPv4 DNS server (NBO)
    ip_id_ctr:  u32                             // +0x10  IPv4 identification counter
    ephem_port: u32                             // +0x14  ephemeral port allocator cursor
    isn_ctr:    u32                             // +0x18  TCP initial sequence number counter
    arp_count:  u16                             // +0x1C  number of ARP cache entries following
    tcp_count:  u16                             // +0x1E  number of TCP connection records following
end
assert NetHandoverHeader.SIZE == 32
assert NetHandoverHeader.local_ip == 0x00
assert NetHandoverHeader.gw_ip == 0x04
assert NetHandoverHeader.mask_ip == 0x08
assert NetHandoverHeader.dns_ip == 0x0C
assert NetHandoverHeader.ip_id_ctr == 0x10
assert NetHandoverHeader.ephem_port == 0x14
assert NetHandoverHeader.isn_ctr == 0x18
assert NetHandoverHeader.arp_count == 0x1C
assert NetHandoverHeader.tcp_count == 0x1E

struct StorageHandoverSession, layout=c
    session_id:     u64                         // +0x00  persistent client session identifier
    root_object_id: u64                         // +0x08  confined GeodeFS root anchor object_id
    rights:         u64                         // +0x10  effective capability rights mask
    flags:          u64                         // +0x18  session state flags
end
assert StorageHandoverSession.SIZE == 32
assert StorageHandoverSession.session_id == 0x00
assert StorageHandoverSession.root_object_id == 0x08
assert StorageHandoverSession.rights == 0x10
assert StorageHandoverSession.flags == 0x18

// ============================================================================
// Machine-Checked Contracts (--no-simd, pin-safe)
// ============================================================================

// hydro: function compute_blob_crc32c(buf: *const u8, total_len: usize): u32
contract compute_blob_crc32c
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
    stack_max 96
    stack_net 0
end

// hydro: function finalize_blob_header(buf: *u8, len: usize): i64
contract finalize_blob_header
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
    stack_max 160
    stack_net 0
end

// hydro: function validate_blob_header(buf: *const u8, len: usize, expected_kind: u64): i64
contract validate_blob_header
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
    stack_max 160
    stack_net 0
end

// ============================================================================
// Portable Dual-Arch Implementation (region text)
// ============================================================================

region text, align=16

    // compute_blob_crc32c(arg0=buf, arg1=total_len) -> ret0=u32 Castagnoli CRC32C
    // Computes CRC32C over [0..total_len) treating [HandoverBlobHeader.crc32c..+4) as zero.
    align 4
    compute_blob_crc32c:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0
            let buf_s @ abi.s0, len_s @ abi.s1

            if a0 == 0 then
                r0 = 0
                ret
            end
            if a1 <u HandoverBlobHeader.SIZE then
                r0 = 0
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, locals(z4: u32), align 16
                buf_s := a0
                len_s := a1
                t0 = 0
                mem32[stack + frame.z4] = t0:32

                // 1. Prefix [0 .. HandoverBlobHeader.crc32c) (36 bytes)
                a0 = 0
                a1 := buf_s
                a2 = HandoverBlobHeader.crc32c
                invoke crc.update

                // 2. Zeroed 4-byte crc32c slot [0x24 .. 0x28)
                a0 := r0
                addr_stack @a1, frame.z4
                a2 = 4
                invoke crc.update

                // 3. Tail [0x28 .. total_len): reserved (8 B) + payload_bytes
                a0 := r0
                a1 := buf_s
                a1 += HandoverBlobHeader.crc32c + 4
                a2 := len_s
                a2 -= HandoverBlobHeader.crc32c + 4
                invoke crc.update
            end
            ret
        end

    // finalize_blob_header(arg0=buf, arg1=len) -> ret0=err.OK or negative error
    // Verifies structural header invariants & bounds, computes Castagnoli CRC32C, and writes crc32c.
    align 4
    finalize_blob_header:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            let buf_s @ abi.s0, total_s @ abi.s1

            if a0 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            if a1 <u HandoverBlobHeader.SIZE then
                r0 = err.ERR_INVAL
                ret
            end

            t0:32 = mem32[a0 + HandoverBlobHeader.magic]
            movi @t1:32, HANDOVER_BLOB_MAGIC
            if t0:32 ~= t1:32 then
                r0 = err.ERR_INVAL
                ret
            end
            t0 = mem16[a0 + HandoverBlobHeader.ver_major]
            if t0 ~= HANDOVER_VER_MAJOR then
                r0 = err.ERR_UNSUPPORTED
                ret
            end
            t0 = mem16[a0 + HandoverBlobHeader.service_kind]
            if t0 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            if t0 >u HO_SVC_MAX then
                r0 = err.ERR_INVAL
                ret
            end
            t0:32 = mem32[a0 + HandoverBlobHeader._pad]
            if t0:32 ~= 0 then
                r0 = err.ERR_INVAL
                ret
            end
            t0 = mem64[a0 + HandoverBlobHeader.reserved]
            if t0 ~= 0 then
                r0 = err.ERR_INVAL
                ret
            end

            t0 = mem64[a0 + HandoverBlobHeader.payload_bytes]
            t1 := t0
            t1 += HandoverBlobHeader.SIZE
            if t1 <u HandoverBlobHeader.SIZE then
                r0 = err.ERR_RANGE
                ret
            end
            if t1 >u a1 then
                r0 = err.ERR_RANGE
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, align 16
                buf_s := a0
                total_s := t1

                a0 := buf_s
                a1 := total_s
                invoke compute_blob_crc32c

                mem32[buf_s + HandoverBlobHeader.crc32c] = r0:32
                r0 = err.OK
            end
            ret
        end

    // validate_blob_header(arg0=buf, arg1=len, arg2=expected_kind) -> ret0=err.OK or negative error
    // Verifies magic, ver_major==1, service_kind (if expected_kind!=0), zeroed reserved fields,
    // bounds without wraparound, and full header+payload Castagnoli CRC32C.
    align 4
    validate_blob_header:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            let buf_s @ abi.s0, total_s @ abi.s1

            if a0 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            if a1 <u HandoverBlobHeader.SIZE then
                r0 = err.ERR_INVAL
                ret
            end

            t0:32 = mem32[a0 + HandoverBlobHeader.magic]
            movi @t1:32, HANDOVER_BLOB_MAGIC
            if t0:32 ~= t1:32 then
                r0 = err.ERR_INVAL
                ret
            end
            t0 = mem16[a0 + HandoverBlobHeader.ver_major]
            if t0 ~= HANDOVER_VER_MAJOR then
                r0 = err.ERR_UNSUPPORTED
                ret
            end
            t0 = mem16[a0 + HandoverBlobHeader.service_kind]
            if t0 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            if t0 >u HO_SVC_MAX then
                r0 = err.ERR_INVAL
                ret
            end
            if a2 ~= 0 then
                if t0 ~= a2 then
                    r0 = err.ERR_INVAL
                    ret
                end
            end
            t0:32 = mem32[a0 + HandoverBlobHeader._pad]
            if t0:32 ~= 0 then
                r0 = err.ERR_INVAL
                ret
            end
            t0 = mem64[a0 + HandoverBlobHeader.reserved]
            if t0 ~= 0 then
                r0 = err.ERR_INVAL
                ret
            end

            t0 = mem64[a0 + HandoverBlobHeader.payload_bytes]
            t1 := t0
            t1 += HandoverBlobHeader.SIZE
            if t1 <u HandoverBlobHeader.SIZE then
                r0 = err.ERR_RANGE
                ret
            end
            if t1 >u a1 then
                r0 = err.ERR_RANGE
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, align 16
                buf_s := a0
                total_s := t1

                a0 := buf_s
                a1 := total_s
                invoke compute_blob_crc32c

                t0:32 = mem32[buf_s + HandoverBlobHeader.crc32c]
                if r0:32 ~= t0:32 then
                    r0 = err.ERR_INVAL
                else
                    r0 = err.OK
                end
            end
            ret
        end
end
