// user/lib/tls_stream.asm — Freestanding Dual-Arch Sans-IO TLS 1.3 Client Stream Library
// Dependencies: Kyogre Layer 1 stdlib ONLY (asn1, sha256, sha512, fe25519, aes_gcm,
//               chacha20_poly1305, x25519, p256, ed25519, rsa_verify, x509, csprng,
//               tls13_record, tls13).
// Zero OS dependencies, zero syscalls/svc, zero libc, zero heap, zero mutable globals.
// Zero-byte-on-import (`region rodata` + `region text`).
// 100% pure portable `do ... end` (`sysv_x64` + `aapcs64`), 100% PIC for GEX1 userspace.

import "std/parse/asn1.asm" as asn1
import "std/crypto/sha256.asm" as sha
import "std/crypto/sha512.asm" as sha512
import "std/crypto/fe25519.asm" as fe
import "std/crypto/aes_gcm.asm" as aes
import "std/crypto/chacha20_poly1305.asm" as cc
import "std/crypto/x25519.asm" as x25519
import "std/crypto/p256.asm" as p256
import "std/crypto/p384.asm" as p384
import "std/crypto/ed25519.asm" as ed25519
import "std/crypto/rsa_verify.asm" as rsa
import "std/crypto/x509.asm" as x509
import "std/crypto/csprng.asm" as csprng
import "std/net/tls13_record.asm" as rec
import "std/net/tls13.asm" as tls

if_arch x86
    bits 64
end

// ============================================================================
// Public Constants & Status / Error Codes
// ============================================================================

TLS_STREAM_OK            = 0
TLS_STREAM_ESTABLISHED   = 1
TLS_STREAM_CLOSED        = 2

TLS_STREAM_ERR_ARGS      = -1   // Invalid arguments or fail-closed guard triggered
TLS_STREAM_ERR_INIT      = -2   // TLS 1.3 engine init / ClientHello generation failed
TLS_STREAM_ERR_TLS       = -3   // TLS 1.3 handshake / X.509 / AEAD / framing error
TLS_STREAM_ERR_OVERFLOW  = -4   // TX or plaintext buffer full
TLS_STREAM_ERR_STATE     = -5   // Operation invalid in current stream state
TLS_STREAM_ERR_CLOSED    = -6   // Peer already closed stream

TLS_STREAM_MAX_HOST      = 255
TLS_STREAM_MAX_ROOTS     = 16
TLS_STREAM_MAX_REC_WIRE  = 16640    // RFC 8446 §5.2 max TLSCiphertext payload length
TLS_STREAM_RX_CAP        = 16645    // 5 B TLS record header + 16640 B max payload
TLS_STREAM_RX_BUF_SZ     = 16648    // 8-byte aligned storage for rx_buf
TLS_STREAM_TX_CAP        = 20480    // Outbound wire ciphertext buffer
TLS_STREAM_PLAIN_CAP     = 16640    // Decrypted application plaintext buffer
TLS_STREAM_MAX_REC_PLAIN = 16384    // RFC 8446 §5.1 max plaintext record fragment
TLS_STREAM_REC_OVERHEAD  = 22       // 5 B header + 1 B inner CT + 16 B AEAD tag

// ============================================================================
// Structs (C Layout)
// ============================================================================

struct TlsStreamCfg, layout=c
    host_ptr:    u64        // +0   *const u8  SNI & X.509 hostname (1..255 B)
    host_len:    u64        // +8   usize
    seed32_ptr:  u64        // +16  *const u8  32-byte CSPRNG seed (non-null)
    unix_now:    i64        // +24  i64        current Unix timestamp (> 0)
    root_ptrs:   u64        // +32  *const u64 array of trusted root CA DER pointers
    root_lens:   u64        // +40  *const u64 array of trusted root CA DER lengths
    root_cnt:    u64        // +48  usize      number of root CAs (1..TLS_STREAM_MAX_ROOTS)
    cipher_pref: u32        // +56  u32        0=both, 0x1301=AES-128-GCM, 0x1303=ChaCha20-Poly1305
    _pad:        u32        // +60
end
assert TlsStreamCfg.SIZE == 64
assert TlsStreamCfg.host_ptr == 0
assert TlsStreamCfg.host_len == 8
assert TlsStreamCfg.seed32_ptr == 16
assert TlsStreamCfg.unix_now == 24
assert TlsStreamCfg.root_ptrs == 32
assert TlsStreamCfg.root_lens == 40
assert TlsStreamCfg.root_cnt == 48
assert TlsStreamCfg.cipher_pref == 56

// Caller-owned TLS 1.3 stream state (~84.3 KiB — fits cleanly in agent.exe BSS).
// Hot scalar fields are placed first (< 256 B) for single-instruction addressing on AArch64.
struct TlsStream, layout=c
    cfg:         tls.Tls13ClientCfg     // +0     64 B
    io:          tls.Tls13Io            // +64    48 B
    root_count:  u64                    // +112   8 B
    rx_len:      u64                    // +120   8 B
    tx_off:      u64                    // +128   8 B
    tx_len:      u64                    // +136   8 B
    plain_off:   u64                    // +144   8 B
    plain_len:   u64                    // +152   8 B
    error_code:  i64                    // +160   8 B
    established: u32                    // +168   4 B
    peer_closed: u32                    // +172   4 B
    host_len:    u32                    // +176   4 B
    _pad0:       u32                    // +180   4 B
    seed32:      u8[32]                 // +184   32 B
    root_ptrs:   u64[16]                // +216   128 B
    root_lens:   u64[16]                // +344   128 B
    host_buf:    u8[256]                // +472   256 B
    conn:        tls.Tls13Conn          // +728   33920 B -> +34648 (4 KiB leaf DER + P-384/SHA-384!)
    rx_buf:      u8[16648]              // +34648 16648 B -> +51296
    tx_buf:      u8[20480]              // +51296 20480 B -> +71776
    plain_buf:   u8[16640]              // +71776 16640 B -> +88416
end
assert TlsStream.SIZE == 88416
assert TlsStream.cfg == 0
assert TlsStream.io == 64
assert TlsStream.root_count == 112
assert TlsStream.rx_len == 120
assert TlsStream.tx_off == 128
assert TlsStream.tx_len == 136
assert TlsStream.plain_off == 144
assert TlsStream.plain_len == 152
assert TlsStream.error_code == 160
assert TlsStream.established == 168
assert TlsStream.peer_closed == 172
assert TlsStream.host_len == 176
assert TlsStream.seed32 == 184
assert TlsStream.root_ptrs == 216
assert TlsStream.root_lens == 344
assert TlsStream.host_buf == 472
assert TlsStream.conn == 728
assert TlsStream.rx_buf == TlsStream.conn + tls.Tls13Conn.SIZE
assert TlsStream.tx_buf == TlsStream.rx_buf + 16648
assert TlsStream.plain_buf == TlsStream.tx_buf + 20480

// ============================================================================
// Contracts & Hydro Typed Signatures
// ============================================================================

// ---- Public TLS 1.3 Stream API ----

// hydro: function tls_stream_init(ts: *TlsStream, cfg: *const TlsStreamCfg): i64
contract tls_stream_init
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 2048
    stack_net 0
end

// hydro: function tls_stream_set_roots(ts: *TlsStream, root_ptrs: *const u64, root_lens: *const u64, root_cnt: usize): i64
contract tls_stream_set_roots
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 32
    stack_net 0
end

// hydro: function tls_stream_start(ts: *TlsStream, host_ptr: *const u8, host_len: usize, seed32_ptr: *const u8, unix_now: i64): i64
contract tls_stream_start
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 2048
    stack_net 0
end

// hydro: function tls_stream_feed_wire(ts: *TlsStream, data_ptr: *const u8, data_len: usize): i64
contract tls_stream_feed_wire
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 7680
    stack_net 0
end

// hydro: function tls_stream_write_plain(ts: *TlsStream, plain_ptr: *const u8, plain_len: usize): i64
contract tls_stream_write_plain
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 1536
    stack_net 0
end

// hydro: function tls_stream_write_close_notify(ts: *TlsStream): i64
contract tls_stream_write_close_notify
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 1536
    stack_net 0
end

// hydro: function tls_stream_peek_tx(ts: *const TlsStream): (*const u8, usize)
contract tls_stream_peek_tx
    inputs    abi.arg0
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg3, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// hydro: function tls_stream_tx_ptr(ts: *const TlsStream): *const u8
contract tls_stream_tx_ptr
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// hydro: function tls_stream_tx_len(ts: *const TlsStream): usize
contract tls_stream_tx_len
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// hydro: function tls_stream_consume_tx(ts: *TlsStream, n: usize)
contract tls_stream_consume_tx
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// hydro: function tls_stream_read_plain(ts: *TlsStream, dst: *u8, cap: usize): usize
contract tls_stream_read_plain
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 64
    stack_net 0
end

// hydro: function tls_stream_is_established(ts: *const TlsStream): u64
contract tls_stream_is_established
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// hydro: function tls_stream_is_closed(ts: *const TlsStream): u64
contract tls_stream_is_closed
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// hydro: function tls_stream_get_err(ts: *const TlsStream): i64
contract tls_stream_get_err
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.t0, flags
    stack_max 0
    stack_net 0
end

// ---- Internal Helpers ----

contract tls_stream_memcpy
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.arg3, abi.t0, flags
    stack_max 0
    stack_net 0
end

contract tls_stream_compact_tx
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 64
    stack_net 0
end

contract tls_stream_compact_plain
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 64
    stack_net 0
end

contract tls_stream_start_inner
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 1920
    stack_net 0
end

// ============================================================================
// Read-Only Data Region (aggregates Layer 1 crypto/TLS rodata)
// ============================================================================
region rodata, align=16
    emit sha512.rodata
    emit aes.rodata
    emit p256.rodata
    emit p384.rodata
    emit ed25519.rodata
    emit rsa.rodata
    emit x509.rodata
    emit rec.rodata
    emit tls.rodata
end

// ============================================================================
// Implementation Region
// ============================================================================
region text, align=16

// ---- Internal: tls_stream_memcpy(dst, src, len) ----
// Forward byte copy (also safe for overlapping left-shift compaction when dst <= src).
align 16
tls_stream_memcpy:
    do
        let dst @ abi.arg0, src @ abi.arg1, n @ abi.arg2
        let i @ abi.arg3, b @ abi.t0
        i = 0
        while i <u n do
            b = mem8[src + i]
            mem8[dst + i] = b
            i += 1
        end
        ret
    end

// ---- Internal: tls_stream_compact_tx(ts) ----
align 16
tls_stream_compact_tx:
    do
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
        let t0 @ abi.t0, t1 @ abi.t1
        let ts_s @ abi.s0, rem_s @ abi.s1
        frame save abi.lr, abi.s0, abi.s1, align 16
            ts_s = a0
            t0 = mem64[ts_s + TlsStream.tx_off]
            if t0 ~= 0 then
                t1 = mem64[ts_s + TlsStream.tx_len]
                if t0 >=u t1 then
                    t0 = 0
                    mem64[ts_s + TlsStream.tx_off] = t0
                    mem64[ts_s + TlsStream.tx_len] = t0
                else
                    rem_s = t1
                    rem_s -= t0
                    t1 = TlsStream.tx_buf
                    a0 = ts_s
                    a0 += t1
                    a1 = a0
                    a1 += t0
                    a2 = rem_s
                    invoke tls_stream_memcpy
                    t0 = 0
                    mem64[ts_s + TlsStream.tx_off] = t0
                    mem64[ts_s + TlsStream.tx_len] = rem_s
                end
            end
        end
        ret
    end

// ---- Internal: tls_stream_compact_plain(ts) ----
align 16
tls_stream_compact_plain:
    do
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
        let t0 @ abi.t0, t1 @ abi.t1
        let ts_s @ abi.s0, rem_s @ abi.s1
        frame save abi.lr, abi.s0, abi.s1, align 16
            ts_s = a0
            t0 = mem64[ts_s + TlsStream.plain_off]
            if t0 ~= 0 then
                t1 = mem64[ts_s + TlsStream.plain_len]
                if t0 >=u t1 then
                    t0 = 0
                    mem64[ts_s + TlsStream.plain_off] = t0
                    mem64[ts_s + TlsStream.plain_len] = t0
                else
                    rem_s = t1
                    rem_s -= t0
                    movi @t1, TlsStream.plain_buf
                    a0 = ts_s
                    a0 += t1
                    a1 = a0
                    a1 += t0
                    a2 = rem_s
                    invoke tls_stream_memcpy
                    t0 = 0
                    mem64[ts_s + TlsStream.plain_off] = t0
                    mem64[ts_s + TlsStream.plain_len] = rem_s
                end
            end
        end
        ret
    end

// ---- Public: tls_stream_set_roots(ts, root_ptrs, root_lens, root_cnt) -> i64 ----
align 16
tls_stream_set_roots:
    do
        let ts_in @ abi.arg0, rptrs @ abi.arg1, rlens @ abi.arg2, rcnt @ abi.arg3
        let idx @ abi.arg4, off @ abi.arg5
        let rv @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
        let ts @ abi.s0
        frame save abi.s0, align 16
            ts = ts_in
            rv = TLS_STREAM_ERR_ARGS
            if ts ~= 0 then
                // Fail closed by clearing root_count before validating
                t0 = 0
                mem64[ts + TlsStream.root_count] = t0
                if rptrs ~= 0 then
                    if rlens ~= 0 then
                        if rcnt >=u 1 then
                            if rcnt <=u TLS_STREAM_MAX_ROOTS then
                                // Validate every root entry is non-null and non-empty
                                idx = 0
                                rv = TLS_STREAM_OK
                                while idx <u rcnt do
                                    off = idx
                                    off <<= 3
                                    t0 = mem64[rptrs + off]
                                    t1 = mem64[rlens + off]
                                    if t0 == 0 then
                                        rv = TLS_STREAM_ERR_ARGS
                                        break
                                    end
                                    if t1 == 0 then
                                        rv = TLS_STREAM_ERR_ARGS
                                        break
                                    end
                                    idx += 1
                                end

                                if rv == TLS_STREAM_OK then
                                    idx = 0
                                    while idx <u rcnt do
                                        off = idx
                                        off <<= 3
                                        t0 = mem64[rptrs + off]
                                        t1 = ts
                                        t1 += TlsStream.root_ptrs
                                        mem64[t1 + off] = t0
                                        t0 = mem64[rlens + off]
                                        t1 = ts
                                        t1 += TlsStream.root_lens
                                        mem64[t1 + off] = t0
                                        idx += 1
                                    end
                                    mem64[ts + TlsStream.root_count] = rcnt
                                end
                            end
                        end
                    end
                end
            end
        end
        ret
    end

// ---- Internal: tls_stream_start_inner(ts, host_ptr, host_len, seed32_ptr, unix_now, cipher_pref) -> i64 ----
align 16
tls_stream_start_inner:
    do
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
        let a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let rv0 @ abi.ret0, rv1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1
        let ts_s @ abi.s0, host_s @ abi.s1, hlen_s @ abi.s2
        let seed_s @ abi.s3, now_s @ abi.s4, cpref_s @ abi.s5
        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
            ts_s = a0
            host_s = a1
            hlen_s = a2
            seed_s = a3
            now_s = a4
            cpref_s = a5

            rv0 = TLS_STREAM_ERR_ARGS
            if ts_s ~= 0 then
                // Reset stream state fields (preserving root_count/root_ptrs/root_lens)
                t0 = 0
                mem64[ts_s + TlsStream.rx_len] = t0
                mem64[ts_s + TlsStream.tx_off] = t0
                mem64[ts_s + TlsStream.tx_len] = t0
                mem64[ts_s + TlsStream.plain_off] = t0
                mem64[ts_s + TlsStream.plain_len] = t0
                mem32[ts_s + TlsStream.established] = t0:32
                mem32[ts_s + TlsStream.peer_closed] = t0:32
                mem32[ts_s + TlsStream.host_len] = t0:32
                t1 = TLS_STREAM_ERR_ARGS
                mem64[ts_s + TlsStream.error_code] = t1

                // Fail-closed validation: host, seed32, unix_now > 0, roots >= 1
                if host_s ~= 0 then
                    if hlen_s >=u 1 then
                        if hlen_s <=u TLS_STREAM_MAX_HOST then
                            if seed_s ~= 0 then
                                if now_s >s 0 then
                                    t0 = mem64[ts_s + TlsStream.root_count]
                                    if t0 >=u 1 then
                                        if t0 <=u TLS_STREAM_MAX_ROOTS then
                                            // Copy hostname into embedded host_buf
                                            a0 = ts_s
                                            a0 += TlsStream.host_buf
                                            a1 = host_s
                                            a2 = hlen_s
                                            invoke tls_stream_memcpy
                                            // NUL-terminate host_buf[hlen_s] for convenience
                                            a0 = ts_s
                                            a0 += TlsStream.host_buf
                                            t0 = 0
                                            mem8[a0 + hlen_s] = t0
                                            mem32[ts_s + TlsStream.host_len] = hlen_s:32

                                            // Copy 32-byte seed into embedded seed32
                                            a0 = ts_s
                                            a0 += TlsStream.seed32
                                            a1 = seed_s
                                            a2 = 32
                                            invoke tls_stream_memcpy

                                            // Populate embedded Tls13ClientCfg
                                            t0 = ts_s
                                            t0 += TlsStream.host_buf
                                            mem64[ts_s + TlsStream.cfg + tls.Tls13ClientCfg.sni_ptr] = t0
                                            mem64[ts_s + TlsStream.cfg + tls.Tls13ClientCfg.sni_len] = hlen_s
                                            t0 = ts_s
                                            t0 += TlsStream.root_ptrs
                                            mem64[ts_s + TlsStream.cfg + tls.Tls13ClientCfg.roots_ders] = t0
                                            t0 = ts_s
                                            t0 += TlsStream.root_lens
                                            mem64[ts_s + TlsStream.cfg + tls.Tls13ClientCfg.roots_lens] = t0
                                            t0 = mem64[ts_s + TlsStream.root_count]
                                            mem64[ts_s + TlsStream.cfg + tls.Tls13ClientCfg.roots_count] = t0
                                            mem64[ts_s + TlsStream.cfg + tls.Tls13ClientCfg.now_unix] = now_s
                                            t0 = ts_s
                                            t0 += TlsStream.seed32
                                            mem64[ts_s + TlsStream.cfg + tls.Tls13ClientCfg.seed32] = t0
                                            mem32[ts_s + TlsStream.cfg + tls.Tls13ClientCfg.cipher_pref] = cpref_s:32
                                            t0 = 0
                                            mem32[ts_s + TlsStream.cfg + tls.Tls13ClientCfg._pad] = t0:32

                                            // Initialize TLS 1.3 client engine
                                            t0 = TlsStream.conn
                                            a0 = ts_s
                                            a0 += t0
                                            a1 = ts_s
                                            a1 += TlsStream.cfg
                                            invoke tls.client_init
                                            if rv0 ~= 0 then
                                                // Generate ClientHello directly into ts.tx_buf
                                                t0 = TlsStream.conn
                                                a0 = ts_s
                                                a0 += t0
                                                t1 = TlsStream.tx_buf
                                                a1 = ts_s
                                                a1 += t1
                                                a2 = TLS_STREAM_TX_CAP
                                                invoke tls.client_start
                                                if rv1 ~= 0 then
                                                    t0 = 0
                                                    mem64[ts_s + TlsStream.tx_off] = t0
                                                    mem64[ts_s + TlsStream.tx_len] = rv0
                                                    mem64[ts_s + TlsStream.error_code] = t0
                                                    rv0 = TLS_STREAM_OK
                                                else
                                                    t0 = TLS_STREAM_ERR_INIT
                                                    mem64[ts_s + TlsStream.error_code] = t0
                                                    rv0 = TLS_STREAM_ERR_INIT
                                                end
                                            else
                                                t0 = TLS_STREAM_ERR_INIT
                                                mem64[ts_s + TlsStream.error_code] = t0
                                                rv0 = TLS_STREAM_ERR_INIT
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
        ret
    end

// ---- Public: tls_stream_start(ts, host_ptr, host_len, seed32_ptr, unix_now) -> i64 ----
align 16
tls_stream_start:
    do
        let a5 @ abi.arg5
        frame save abi.lr, align 16
            a5 = 0
            invoke tls_stream_start_inner
        end
        ret
    end

// ---- Public: tls_stream_init(ts, cfg) -> i64 ----
align 16
tls_stream_init:
    do
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
        let a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let rv @ abi.ret0, t0 @ abi.t0
        let ts_s @ abi.s0, cfg_s @ abi.s1
        frame save abi.lr, abi.s0, abi.s1, align 16
            ts_s = a0
            cfg_s = a1
            rv = TLS_STREAM_ERR_ARGS
            if ts_s ~= 0 then
                t0 = TLS_STREAM_ERR_ARGS
                mem64[ts_s + TlsStream.error_code] = t0
                t0 = 0
                mem32[ts_s + TlsStream.established] = t0:32
                mem32[ts_s + TlsStream.peer_closed] = t0:32
                mem64[ts_s + TlsStream.tx_off] = t0
                mem64[ts_s + TlsStream.tx_len] = t0
                mem64[ts_s + TlsStream.plain_off] = t0
                mem64[ts_s + TlsStream.plain_len] = t0
                mem64[ts_s + TlsStream.rx_len] = t0

                if cfg_s ~= 0 then
                    a0 = ts_s
                    a1 = mem64[cfg_s + TlsStreamCfg.root_ptrs]
                    a2 = mem64[cfg_s + TlsStreamCfg.root_lens]
                    a3 = mem64[cfg_s + TlsStreamCfg.root_cnt]
                    invoke tls_stream_set_roots
                    if rv == TLS_STREAM_OK then
                        a0 = ts_s
                        a1 = mem64[cfg_s + TlsStreamCfg.host_ptr]
                        a2 = mem64[cfg_s + TlsStreamCfg.host_len]
                        a3 = mem64[cfg_s + TlsStreamCfg.seed32_ptr]
                        a4 = mem64[cfg_s + TlsStreamCfg.unix_now]
                        a5 = mem32[cfg_s + TlsStreamCfg.cipher_pref]
                        invoke tls_stream_start_inner
                    end
                end
            end
        end
        ret
    end

// ---- Public: tls_stream_feed_wire(ts, data_ptr, data_len) -> i64 ----
// Returns TLS_STREAM_OK (0), TLS_STREAM_ESTABLISHED (1), TLS_STREAM_CLOSED (2), or <0 error.
align 16
tls_stream_feed_wire:
    do
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let rv @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
        let ts_s @ abi.s0, data_s @ abi.s1, dlen_s @ abi.s2
        let pos_s @ abi.s3, rx_ptr_s @ abi.s4, st_s @ abi.s5
        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
            ts_s = a0
            data_s = a1
            dlen_s = a2

            if ts_s == 0 then
                st_s = TLS_STREAM_ERR_ARGS
            else
                t0 = mem64[ts_s + TlsStream.error_code]
                if t0 <s 0 then
                    st_s = t0
                else
                    t0 = mem32[ts_s + TlsStream.peer_closed]
                    if t0 ~= 0 then
                        st_s = TLS_STREAM_CLOSED
                    else
                        if dlen_s == 0 then
                            t0 = mem32[ts_s + TlsStream.established]
                            if t0 ~= 0 then
                                st_s = TLS_STREAM_ESTABLISHED
                            else
                                st_s = TLS_STREAM_OK
                            end
                        else
                            if data_s == 0 then
                                t0 = TLS_STREAM_ERR_ARGS
                                mem64[ts_s + TlsStream.error_code] = t0
                                st_s = t0
                            else
                                t0 = TlsStream.rx_buf
                                rx_ptr_s = ts_s
                                rx_ptr_s += t0
                                pos_s = 0
                                st_s = TLS_STREAM_OK

                                while pos_s <u dlen_s do
                                    // Determine bytes needed to reach 5B header or complete record
                                    t0 = mem64[ts_s + TlsStream.rx_len]
                                    if t0 <u 5 then
                                        t1 = 5
                                        t1 -= t0            // need = 5 - rx_len
                                    else
                                        a0 = mem8[rx_ptr_s + 3]
                                        a0 <<= 8
                                        a1 = mem8[rx_ptr_s + 4]
                                        a0 |= a1
                                        t1 = TLS_STREAM_MAX_REC_WIRE
                                        if a0 >u t1 then
                                            t0 = TLS_STREAM_ERR_TLS
                                            mem64[ts_s + TlsStream.error_code] = t0
                                            t1 = 0
                                            mem32[ts_s + TlsStream.established] = t1:32
                                            st_s = t0
                                            break
                                        end
                                        a0 += 5             // total_rec = 5 + payload_len
                                        t1 = a0
                                        t1 -= t0            // need = total_rec - rx_len
                                    end

                                    // Clamp copy length to remaining input bytes
                                    a2 = dlen_s
                                    a2 -= pos_s
                                    if t1 <u a2 then
                                        a2 = t1
                                    end

                                    // Append a2 bytes into rx_buf[rx_len..]
                                    a0 = rx_ptr_s
                                    a0 += t0
                                    a1 = data_s
                                    a1 += pos_s
                                    t0 += a2
                                    mem64[ts_s + TlsStream.rx_len] = t0
                                    pos_s += a2
                                    invoke tls_stream_memcpy

                                    // Check if a complete TLS record is now assembled in rx_buf
                                    t0 = mem64[ts_s + TlsStream.rx_len]
                                    if t0 >=u 5 then
                                        a0 = mem8[rx_ptr_s + 3]
                                        a0 <<= 8
                                        a1 = mem8[rx_ptr_s + 4]
                                        a0 |= a1
                                        t1 = TLS_STREAM_MAX_REC_WIRE
                                        if a0 >u t1 then
                                            t0 = TLS_STREAM_ERR_TLS
                                            mem64[ts_s + TlsStream.error_code] = t0
                                            t1 = 0
                                            mem32[ts_s + TlsStream.established] = t1:32
                                            st_s = t0
                                            break
                                        end
                                        a0 += 5             // total_rec
                                        if t0 == a0 then
                                            // Compact tx_buf and plain_buf for maximum contiguous tail space
                                            a0 = ts_s
                                            invoke tls_stream_compact_tx
                                            a0 = ts_s
                                            invoke tls_stream_compact_plain

                                            // Configure embedded Tls13Io pointing to tx_buf & plain_buf
                                            t0 = TlsStream.tx_buf
                                            t0 += ts_s
                                            mem64[ts_s + TlsStream.io + tls.Tls13Io.tx_buf] = t0
                                            t0 = TLS_STREAM_TX_CAP
                                            mem64[ts_s + TlsStream.io + tls.Tls13Io.tx_cap] = t0
                                            t0 = mem64[ts_s + TlsStream.tx_len]
                                            mem64[ts_s + TlsStream.io + tls.Tls13Io.tx_len] = t0

                                            movi @t0, TlsStream.plain_buf
                                            t0 += ts_s
                                            mem64[ts_s + TlsStream.io + tls.Tls13Io.app_buf] = t0
                                            t0 = TLS_STREAM_PLAIN_CAP
                                            mem64[ts_s + TlsStream.io + tls.Tls13Io.app_cap] = t0
                                            t0 = mem64[ts_s + TlsStream.plain_len]
                                            mem64[ts_s + TlsStream.io + tls.Tls13Io.app_len] = t0

                                            // Feed complete record into TLS 1.3 engine
                                            t0 = TlsStream.conn
                                            a0 = ts_s
                                            a0 += t0
                                            a1 = rx_ptr_s
                                            a2 = mem64[ts_s + TlsStream.rx_len]
                                            a3 = ts_s
                                            a3 += TlsStream.io
                                            t1 = 0
                                            mem64[ts_s + TlsStream.rx_len] = t1
                                            invoke tls.feed_record

                                            // Sync updated tx_len and plain_len from Tls13Io
                                            t0 = mem64[ts_s + TlsStream.io + tls.Tls13Io.tx_len]
                                            mem64[ts_s + TlsStream.tx_len] = t0
                                            t0 = mem64[ts_s + TlsStream.io + tls.Tls13Io.app_len]
                                            mem64[ts_s + TlsStream.plain_len] = t0

                                            if rv <s 0 then
                                                t0 = TLS_STREAM_ERR_TLS
                                                mem64[ts_s + TlsStream.error_code] = t0
                                                t1 = 0
                                                mem32[ts_s + TlsStream.established] = t1:32
                                                st_s = t0
                                                break
                                            end
                                            if rv == tls.TLS_ESTABLISHED then
                                                t0 = 1
                                                mem32[ts_s + TlsStream.established] = t0:32
                                            end
                                            if rv == tls.TLS_CLOSED then
                                                t0 = 1
                                                mem32[ts_s + TlsStream.peer_closed] = t0:32
                                                st_s = TLS_STREAM_CLOSED
                                                break
                                            end
                                        end
                                    end
                                end

                                // If loop exited without error or close, report established vs ok
                                if st_s >=s 0 then
                                    if st_s ~= TLS_STREAM_CLOSED then
                                        t0 = mem32[ts_s + TlsStream.established]
                                        if t0 ~= 0 then
                                            st_s = TLS_STREAM_ESTABLISHED
                                        else
                                            st_s = TLS_STREAM_OK
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end

            rv = st_s
        end
        ret
    end

// ---- Public: tls_stream_write_plain(ts, plain_ptr, plain_len) -> i64 ----
// Encrypts plaintext (chunking at <= 16384 B) atomically into ts.tx_buf.
// Returns TLS_STREAM_OK (0) on success, or < 0 on error.
align 16
tls_stream_write_plain:
    do
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
        let a3 @ abi.arg3, a4 @ abi.arg4
        let rv0 @ abi.ret0, rv1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1
        let ts_s @ abi.s0, pt_s @ abi.s1, plen_s @ abi.s2
        let off_s @ abi.s3, chk_s @ abi.s4, err_s @ abi.s5
        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
            ts_s = a0
            pt_s = a1
            plen_s = a2
            err_s = TLS_STREAM_OK

            if ts_s == 0 then
                err_s = TLS_STREAM_ERR_ARGS
            else
                t0 = mem64[ts_s + TlsStream.error_code]
                if t0 <s 0 then
                    err_s = t0
                else
                    t0 = mem32[ts_s + TlsStream.peer_closed]
                    if t0 ~= 0 then
                        err_s = TLS_STREAM_ERR_CLOSED
                    else
                        t0 = mem32[ts_s + TlsStream.established]
                        if t0 == 0 then
                            err_s = TLS_STREAM_ERR_STATE
                        else
                            if plen_s ~= 0 then
                                if pt_s == 0 then
                                    err_s = TLS_STREAM_ERR_ARGS
                                else
                                    // Compact tx_buf before space check
                                    a0 = ts_s
                                    invoke tls_stream_compact_tx

                                    // Compute total wire bytes required so write is atomic
                                    // Each chunk of <= 16384 B adds 22 B TLS 1.3 record overhead
                                    t0 = TLS_STREAM_TX_CAP
                                    t1 = mem64[ts_s + TlsStream.tx_len]
                                    t0 -= t1            // t0 = free tx bytes
                                    if plen_s >u t0 then
                                        err_s = TLS_STREAM_ERR_OVERFLOW
                                    else
                                        off_s = 0
                                        chk_s = 0       // required total wire bytes
                                        while off_s <u plen_s do
                                            a0 = plen_s
                                            a0 -= off_s
                                            t1 = TLS_STREAM_MAX_REC_PLAIN
                                            if a0 >u t1 then
                                                a0 = t1
                                            end
                                            off_s += a0
                                            chk_s += a0
                                            chk_s += TLS_STREAM_REC_OVERHEAD
                                        end

                                        if chk_s >u t0 then
                                            err_s = TLS_STREAM_ERR_OVERFLOW
                                        else
                                            // Encrypt each chunk into tx_buf
                                            off_s = 0
                                            while off_s <u plen_s do
                                                chk_s = plen_s
                                                chk_s -= off_s
                                                t1 = TLS_STREAM_MAX_REC_PLAIN
                                                if chk_s >u t1 then
                                                    chk_s = t1
                                                end

                                                t0 = TlsStream.conn
                                                a0 = ts_s
                                                a0 += t0
                                                a1 = pt_s
                                                a1 += off_s
                                                a2 = chk_s
                                                t1 = mem64[ts_s + TlsStream.tx_len]
                                                t0 = TlsStream.tx_buf
                                                a3 = ts_s
                                                a3 += t0
                                                a3 += t1
                                                a4 = TLS_STREAM_TX_CAP
                                                a4 -= t1
                                                invoke tls.write_app
                                                if rv1 == 0 then
                                                    t0 = TLS_STREAM_ERR_TLS
                                                    mem64[ts_s + TlsStream.error_code] = t0
                                                    err_s = t0
                                                    break
                                                end
                                                t0 = mem64[ts_s + TlsStream.tx_len]
                                                t0 += rv0
                                                mem64[ts_s + TlsStream.tx_len] = t0
                                                off_s += chk_s
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end

            rv0 = err_s
        end
        ret
    end

// ---- Public: tls_stream_write_close_notify(ts) -> i64 ----
align 16
tls_stream_write_close_notify:
    do
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
        let rv0 @ abi.ret0, rv1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1
        let ts_s @ abi.s0, err_s @ abi.s1
        frame save abi.lr, abi.s0, abi.s1, align 16
            ts_s = a0
            err_s = TLS_STREAM_ERR_ARGS
            if ts_s ~= 0 then
                a0 = ts_s
                invoke tls_stream_compact_tx

                t0 = TlsStream.conn
                a0 = ts_s
                a0 += t0
                t1 = mem64[ts_s + TlsStream.tx_len]
                t0 = TlsStream.tx_buf
                a1 = ts_s
                a1 += t0
                a1 += t1
                a2 = TLS_STREAM_TX_CAP
                a2 -= t1
                invoke tls.close_notify
                if rv1 ~= 0 then
                    t0 = mem64[ts_s + TlsStream.tx_len]
                    t0 += rv0
                    mem64[ts_s + TlsStream.tx_len] = t0
                    err_s = TLS_STREAM_OK
                else
                    err_s = TLS_STREAM_ERR_STATE
                end
            end
            rv0 = err_s
        end
        ret
    end

// ---- Public: tls_stream_peek_tx(ts) -> (ptr, len) ----
align 16
tls_stream_peek_tx:
    do
        let ts_in @ abi.arg0, ts @ abi.arg3
        let rv0 @ abi.ret0, rv1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        ts = ts_in
        rv0 = 0
        rv1 = 0
        if ts ~= 0 then
            t0 = mem64[ts + TlsStream.tx_off]
            t1 = mem64[ts + TlsStream.tx_len]
            if t1 >u t0 then
                rv1 = t1
                rv1 -= t0
                t1 = TlsStream.tx_buf
                rv0 = ts
                rv0 += t1
                rv0 += t0
            end
        end
        ret
    end

// ---- Public: tls_stream_tx_ptr(ts) -> *const u8 ----
align 16
tls_stream_tx_ptr:
    do
        let ts_in @ abi.arg0, ts @ abi.arg1
        let rv @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
        ts = ts_in
        rv = 0
        if ts ~= 0 then
            t0 = mem64[ts + TlsStream.tx_off]
            t1 = mem64[ts + TlsStream.tx_len]
            if t1 >u t0 then
                t1 = TlsStream.tx_buf
                rv = ts
                rv += t1
                rv += t0
            end
        end
        ret
    end

// ---- Public: tls_stream_tx_len(ts) -> usize ----
align 16
tls_stream_tx_len:
    do
        let ts_in @ abi.arg0, ts @ abi.arg1
        let rv @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
        ts = ts_in
        rv = 0
        if ts ~= 0 then
            t0 = mem64[ts + TlsStream.tx_off]
            t1 = mem64[ts + TlsStream.tx_len]
            if t1 >u t0 then
                rv = t1
                rv -= t0
            end
        end
        ret
    end

// ---- Public: tls_stream_consume_tx(ts, n) ----
align 16
tls_stream_consume_tx:
    do
        let ts @ abi.arg0, n @ abi.arg1
        let t0 @ abi.t0, t1 @ abi.t1

        if ts ~= 0 then
            t0 = mem64[ts + TlsStream.tx_off]
            t1 = mem64[ts + TlsStream.tx_len]
            if t1 <=u t0 then
                t0 = 0
                mem64[ts + TlsStream.tx_off] = t0
                mem64[ts + TlsStream.tx_len] = t0
            else
                t1 -= t0            // t1 = available
                if n >=u t1 then
                    t0 = 0
                    mem64[ts + TlsStream.tx_off] = t0
                    mem64[ts + TlsStream.tx_len] = t0
                else
                    t0 += n
                    mem64[ts + TlsStream.tx_off] = t0
                end
            end
        end
        ret
    end

// ---- Public: tls_stream_read_plain(ts, dst, cap) -> bytes_copied ----
align 16
tls_stream_read_plain:
    do
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
        let rv @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
        let ts_s @ abi.s0, dst_s @ abi.s1, cap_s @ abi.s2, n_s @ abi.s3
        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
            ts_s = a0
            dst_s = a1
            cap_s = a2
            n_s = 0

            if ts_s ~= 0 then
                if dst_s ~= 0 then
                    if cap_s ~= 0 then
                        t0 = mem64[ts_s + TlsStream.plain_off]
                        t1 = mem64[ts_s + TlsStream.plain_len]
                        if t1 >u t0 then
                            n_s = t1
                            n_s -= t0
                            if cap_s <u n_s then
                                n_s = cap_s
                            end

                            a0 = dst_s
                            movi @t1, TlsStream.plain_buf
                            a1 = ts_s
                            a1 += t1
                            a1 += t0
                            a2 = n_s
                            invoke tls_stream_memcpy

                            t0 = mem64[ts_s + TlsStream.plain_off]
                            t0 += n_s
                            t1 = mem64[ts_s + TlsStream.plain_len]
                            if t0 >=u t1 then
                                t0 = 0
                                mem64[ts_s + TlsStream.plain_off] = t0
                                mem64[ts_s + TlsStream.plain_len] = t0
                            else
                                mem64[ts_s + TlsStream.plain_off] = t0
                            end
                        end
                    end
                end
            end
            rv = n_s
        end
        ret
    end

// ---- Public: tls_stream_is_established(ts) -> 0/1 ----
align 16
tls_stream_is_established:
    do
        let ts_in @ abi.arg0, rv @ abi.ret0, t0 @ abi.t0, ts @ abi.t1
        ts = ts_in
        rv = 0
        if ts ~= 0 then
            t0 = mem64[ts + TlsStream.error_code]
            if t0 >=s 0 then
                t0 = mem32[ts + TlsStream.established]
                if t0 ~= 0 then
                    rv = 1
                end
            end
        end
        ret
    end

// ---- Public: tls_stream_is_closed(ts) -> 0/1 ----
align 16
tls_stream_is_closed:
    do
        let ts_in @ abi.arg0, rv @ abi.ret0, t0 @ abi.t0, ts @ abi.t1
        ts = ts_in
        rv = 0
        if ts ~= 0 then
            t0 = mem32[ts + TlsStream.peer_closed]
            if t0 ~= 0 then
                rv = 1
            end
        end
        ret
    end

// ---- Public: tls_stream_get_err(ts) -> i64 ----
align 16
tls_stream_get_err:
    do
        let ts_in @ abi.arg0, rv @ abi.ret0, ts @ abi.t0
        ts = ts_in
        rv = TLS_STREAM_ERR_ARGS
        if ts ~= 0 then
            rv = mem64[ts + TlsStream.error_code]
        end
        ret
    end

// ---- Aggregated Layer 1 Crypto & TLS 1.3 Implementations ----
    emit asn1.text
    emit sha.text
    emit sha512.text
    emit fe.text
    emit aes.text
    emit cc.text
    emit x25519.text
    emit p256.text
    emit p384.text
    emit ed25519.text
    emit rsa.text
    emit x509.text
    emit csprng.text
    emit rec.text
    emit tls.text

end
