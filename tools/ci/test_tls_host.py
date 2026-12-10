#!/usr/bin/env python3
"""tools/ci/test_tls_host.py — End-to-End Verification Suite for Ruby Wave 3C
Freestanding TLS 1.3 Stream Library (user/lib/tls_stream.asm & user/lib/tls_roots.asm).

Verifies:
  0. Static & dual-arch checks:
     - Zero-byte-on-import on sysv_x64 & aapcs64 (tls_stream.asm, tls_roots.asm)
     - Freestanding check (0 OS imports, 0 syscall/svc)
     - kyogre check --no-simd --target sysv_x64,aapcs64 --contracts (0 violated, 0 unproven, 0 findings)
     - Dual-arch GEX1 user smoke build & W^X verification on BOTH sysv_x64 & aapcs64
     - tools/mkroots.py --pem <test_ca.pem> generation & dual-arch contract check
     - Native selftest (fail-closed guards + tls_roots.asm API)
  1. Live TLS 1.3 handshake + HTTP/1.1 chunked SSE round-trip with 7-byte fragmented server writes
  2. Wrong SNI hostname (wrong.test) -> MUST FAIL CLOSED (nonzero exit, 0 plaintext)
  3. Untrusted root CA -> MUST FAIL CLOSED (nonzero exit, 0 plaintext)
  4. Expired certificate (unix_now past notAfter) -> MUST FAIL CLOSED (nonzero exit, 0 plaintext)
  5. Tampered ciphertext record (1-bit flip in encrypted appdata) -> MUST FAIL CLOSED (nonzero exit, 0 plaintext)
"""

from __future__ import annotations

import os
import re
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

from host_env import find_kyogre, temp_dir

ROOT = Path(__file__).resolve().parents[2]
KYOGRE = find_kyogre()

SSE_HTTP_RESPONSE = (
    b"HTTP/1.1 200 OK\r\n"
    b"Content-Type: text/event-stream\r\n"
    b"Transfer-Encoding: chunked\r\n"
    b"Connection: close\r\n"
    b"\r\n"
    b"4b\r\n"
    b'data: {"choices":[{"delta":{"content":"Hello, "},"finish_reason":null}]}\n\n'
    b"\r\n"
    b"4b\r\n"
    b'data: {"choices":[{"delta":{"content":"Ruby!\\n"},"finish_reason":null}]}\n\n'
    b"\r\n"
    b"e\r\n"
    b"data: [DONE]\n\n"
    b"\r\n"
    b"0\r\n\r\n"
)


def run_cmd(cmd: list[str], cwd: Path = ROOT, check: bool = True) -> subprocess.CompletedProcess:
    proc = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True)
    if check and proc.returncode != 0:
        raise RuntimeError(
            f"Command failed (rc={proc.returncode}): {' '.join(cmd)}\n"
            f"STDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}"
        )
    return proc


def check_static_and_dual_arch_gex(tmp: Path) -> None:
    print("=== [0A] Zero-Byte-on-Import & Freestanding Checks (sysv_x64 + aapcs64) ===")
    imp_asm = tmp / "import_only.asm"
    imp_asm.write_text(
        'import "user/lib/tls_stream.asm" as tlss\n'
        'import "user/lib/tls_roots.asm" as roots\n',
        encoding="utf-8",
    )
    for tgt in ("sysv_x64", "aapcs64"):
        out_bin = tmp / f"imp_{tgt}.bin"
        run_cmd([str(KYOGRE), "build", "--target", tgt, str(imp_asm), "-o", str(out_bin)])
        sz = out_bin.stat().st_size
        if sz != 0:
            raise AssertionError(f"Zero-byte-on-import violated on {tgt}: emitted {sz} bytes")

    for mod in ("user/lib/tls_stream.asm", "user/lib/tls_roots.asm"):
        src = (ROOT / mod).read_text(encoding="utf-8")
        stripped = "\n".join(re.sub(r"//.*", "", ln) for ln in src.splitlines())
        if re.search(r"\b(linux|win32|syscall|svc)\b", stripped):
            raise AssertionError(f"{mod} contains forbidden OS dependency or syscall/svc")
    print("PASS: Zero-byte-on-import (0 B on sysv_x64 & aapcs64) & 100% freestanding")

    print("=== [0B] Dual-Arch Contract & --no-simd Verification (sysv_x64 + aapcs64) ===")
    chk_asm = tmp / "check_contracts.asm"
    chk_asm.write_text(
        'import "user/lib/tls_stream.asm" as tlss\n'
        'import "user/lib/tls_roots.asm" as roots\n'
        "if_arch x86\n    bits 64\nend\n"
        "org 0x400000\n"
        "emit tlss.rodata\n"
        "emit roots.rodata\n"
        "emit tlss.text\n"
        "emit roots.text\n",
        encoding="utf-8",
    )
    res = run_cmd(
        [str(KYOGRE), "check", "--no-simd", "--target", "sysv_x64,aapcs64", "--contracts", str(chk_asm)]
    )
    clean_count = len(re.findall(r"0 violated, 0 unproven, 0 findings", res.stdout))
    if clean_count != 2:
        raise AssertionError(f"Expected 2 clean target summaries, got {clean_count}:\n{res.stdout}")
    print("PASS: 100% PROVEN contracts on sysv_x64 & aapcs64 (0 violated, 0 unproven, 0 findings)")

    print("=== [0C] Dual-Arch GEX1 User Smoke Build & W^X Verification (x86_64 + aarch64) ===")
    gex_smoke = tmp / "tls_gex_smoke.asm"
    gex_smoke.write_text(
        'import "user/lib/tls_stream.asm" as tlss\n'
        'import "user/lib/tls_roots.asm" as roots\n'
        "if_arch x86\n    bits 64\nend\n"
        "export _start\n"
        "region rodata, alloc, align=16\n"
        '    smoke_host: byte "example.com"\n'
        "    smoke_seed: byte 1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31,32\n"
        "    emit tlss.rodata\n"
        "    emit roots.rodata\n"
        "end\n"
        "region bss, write, nobits, align=16\n"
        "    smoke_ts:    reserve u8[tlss.TlsStream.SIZE]\n"
        "    smoke_ptrs:  reserve u64[16]\n"
        "    smoke_lens:  reserve u64[16]\n"
        "    smoke_buf:   reserve u8[64]\n"
        "end\n"
        "region text, exec, align=16\n"
        "_start:\n"
        "    do\n"
        "        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4\n"
        "        let rv @ abi.ret0, cnt_s @ abi.s0\n"
        "        frame save abi.lr, abi.s0, align 16\n"
        "            addr @a0, smoke_ptrs\n"
        "            addr @a1, smoke_lens\n"
        "            a2 = 16\n"
        "            invoke roots.tls_fill_root_tables\n"
        "            cnt_s = rv\n"
        "            addr @a0, smoke_ts\n"
        "            addr @a1, smoke_ptrs\n"
        "            addr @a2, smoke_lens\n"
        "            a3 = cnt_s\n"
        "            invoke tlss.tls_stream_set_roots\n"
        "            addr @a0, smoke_ts\n"
        "            addr @a1, smoke_host\n"
        "            a2 = 11\n"
        "            addr @a3, smoke_seed\n"
        "            movi @a4, 1750000000\n"
        "            invoke tlss.tls_stream_start\n"
        "            addr @a0, smoke_ts\n"
        "            addr @a1, smoke_buf\n"
        "            a2 = 0\n"
        "            invoke tlss.tls_stream_feed_wire\n"
        "            addr @a0, smoke_ts\n"
        "            addr @a1, smoke_host\n"
        "            a2 = 11\n"
        "            invoke tlss.tls_stream_write_plain\n"
        "            addr @a0, smoke_ts\n"
        "            invoke tlss.tls_stream_peek_tx\n"
        "            addr @a0, smoke_ts\n"
        "            a1 = 0\n"
        "            invoke tlss.tls_stream_consume_tx\n"
        "            addr @a0, smoke_ts\n"
        "            addr @a1, smoke_buf\n"
        "            a2 = 64\n"
        "            invoke tlss.tls_stream_read_plain\n"
        "            addr @a0, smoke_ts\n"
        "            invoke tlss.tls_stream_write_close_notify\n"
        "            addr @a0, smoke_ts\n"
        "            invoke tlss.tls_stream_is_established\n"
        "            addr @a0, smoke_ts\n"
        "            invoke tlss.tls_stream_is_closed\n"
        "            addr @a0, smoke_ts\n"
        "            invoke tlss.tls_stream_get_err\n"
        "        end\n"
        "        ret\n"
        "    end\n"
        "    emit tlss.text\n"
        "    emit roots.text\n"
        "end\n",
        encoding="utf-8",
    )
    for tgt, arch in (("sysv_x64", "x86_64"), ("aapcs64", "aarch64")):
        out_exe = tmp / f"tls_smoke_{arch}.exe"
        run_cmd([str(KYOGRE), "build", "--emit", "gex", "--target", tgt, "--prune", "-o", str(out_exe), str(gex_smoke)])
        run_cmd([str(ROOT / "build" / "gcheck"), "gex", "--arch", arch, "--kind", "user", str(out_exe)])
    print("PASS: Dual-arch GEX1 W^X user binaries built & verified on x86_64 and aarch64")


def generate_test_pki(pki_dir: Path) -> dict[str, Path]:
    print("=== [0D] Generating Temporary P-256 Test PKI via OpenSSL ===")
    pki_dir.mkdir(parents=True, exist_ok=True)
    if not shutil.which("openssl"):
        raise RuntimeError("openssl CLI not found in PATH")

    ext_leaf = pki_dir / "ext_leaf.cnf"
    ext_leaf.write_text(
        "basicConstraints = critical, CA:FALSE\n"
        "keyUsage = critical, digitalSignature\n"
        "extendedKeyUsage = serverAuth\n"
        "subjectAltName = DNS:ruby.test\n",
        encoding="utf-8",
    )

    # Trusted P-256 Root CA (valid now .. now + 365 days)
    root_key = pki_dir / "root.key"
    root_pem = pki_dir / "root.pem"
    root_der = pki_dir / "root.der"
    run_cmd(["openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", str(root_key)])
    run_cmd([
        "openssl", "req", "-new", "-x509", "-sha256", "-key", str(root_key), "-days", "365",
        "-subj", "/CN=Ruby Test Root CA",
        "-addext", "basicConstraints=critical,CA:TRUE",
        "-addext", "keyUsage=critical,keyCertSign,cRLSign",
        "-out", str(root_pem),
    ])
    run_cmd(["openssl", "x509", "-in", str(root_pem), "-outform", "DER", "-out", str(root_der)])

    # Untrusted P-256 Root CA
    bad_key = pki_dir / "bad_root.key"
    bad_pem = pki_dir / "bad_root.pem"
    bad_der = pki_dir / "bad_root.der"
    run_cmd(["openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", str(bad_key)])
    run_cmd([
        "openssl", "req", "-new", "-x509", "-sha256", "-key", str(bad_key), "-days", "365",
        "-subj", "/CN=Ruby Untrusted Root CA",
        "-addext", "basicConstraints=critical,CA:TRUE",
        "-addext", "keyUsage=critical,keyCertSign,cRLSign",
        "-out", str(bad_pem),
    ])
    run_cmd(["openssl", "x509", "-in", str(bad_pem), "-outform", "DER", "-out", str(bad_der)])

    # Leaf P-256 cert signed by Trusted Root CA (SAN: DNS:ruby.test, valid now .. now + 180 days)
    leaf_key = pki_dir / "leaf.key"
    leaf_csr = pki_dir / "leaf.csr"
    leaf_pem = pki_dir / "leaf.pem"
    run_cmd(["openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", str(leaf_key)])
    run_cmd(["openssl", "req", "-new", "-sha256", "-key", str(leaf_key), "-subj", "/CN=ruby.test", "-out", str(leaf_csr)])
    run_cmd([
        "openssl", "x509", "-req", "-in", str(leaf_csr),
        "-CA", str(root_pem), "-CAkey", str(root_key), "-CAcreateserial",
        "-days", "180", "-sha256", "-extfile", str(ext_leaf),
        "-out", str(leaf_pem),
    ])

    # Verify tools/mkroots.py --pem works on this test CA and passes dual-arch contract check
    test_roots_asm = pki_dir / "test_roots.asm"
    run_cmd([sys.executable, str(ROOT / "tools/mkroots.py"), "--pem", str(root_pem), "-o", str(test_roots_asm)])
    chk_roots = pki_dir / "chk_test_roots.asm"
    chk_roots.write_text(
        f'import "{test_roots_asm}" as troots\n'
        "if_arch x86\n    bits 64\nend\n"
        "org 0x400000\n"
        "emit troots.rodata\n"
        "emit troots.text\n",
        encoding="utf-8",
    )
    res = run_cmd([str(KYOGRE), "check", "--target", "sysv_x64,aapcs64", "--contracts", str(chk_roots)])
    if len(re.findall(r"0 violated, 0 unproven, 0 findings", res.stdout)) != 2:
        raise AssertionError(f"Generated test_roots.asm failed contract check:\n{res.stdout}")
    print("PASS: P-256 PKI generated & tools/mkroots.py --pem dual-arch check passed")

    # P-384 / SHA-384 root + leaf PKI (verifies upstream sharkkhq/kyogre#58 P-384 + SHA-384 support!)
    p384_root_key = pki_dir / "p384_root.key"
    p384_root_pem = pki_dir / "p384_root.pem"
    p384_root_der = pki_dir / "p384_root.der"
    p384_leaf_key = pki_dir / "p384_leaf.key"
    p384_leaf_csr = pki_dir / "p384_leaf.csr"
    p384_leaf_pem = pki_dir / "p384_leaf.pem"
    run_cmd(["openssl", "ecparam", "-name", "secp384r1", "-genkey", "-noout", "-out", str(p384_root_key)])
    run_cmd([
        "openssl", "req", "-x509", "-new", "-sha384", "-days", "365",
        "-key", str(p384_root_key), "-subj", "/CN=Ruby P384 Root CA",
        "-addext", "basicConstraints=critical,CA:TRUE",
        "-addext", "keyUsage=critical,keyCertSign,cRLSign",
        "-out", str(p384_root_pem),
    ])
    run_cmd(["openssl", "x509", "-in", str(p384_root_pem), "-outform", "DER", "-out", str(p384_root_der)])
    run_cmd(["openssl", "ecparam", "-name", "secp384r1", "-genkey", "-noout", "-out", str(p384_leaf_key)])
    run_cmd(["openssl", "req", "-new", "-sha384", "-key", str(p384_leaf_key), "-subj", "/CN=ruby.test", "-out", str(p384_leaf_csr)])
    run_cmd([
        "openssl", "x509", "-req", "-in", str(p384_leaf_csr),
        "-CA", str(p384_root_pem), "-CAkey", str(p384_root_key), "-CAcreateserial",
        "-days", "180", "-sha384", "-extfile", str(ext_leaf),
        "-out", str(p384_leaf_pem),
    ])

    return {
        "root_pem": root_pem,
        "root_der": root_der,
        "bad_der": bad_der,
        "leaf_pem": leaf_pem,
        "leaf_key": leaf_key,
        "p384_root_der": p384_root_der,
        "p384_leaf_pem": p384_leaf_pem,
        "p384_leaf_key": p384_leaf_key,
    }


def tamper_first_appdata_record(raw: bytes) -> bytes:
    """Flip 1 bit inside the payload of the first TLS 1.3 TLSCiphertext (0x17) record."""
    buf = bytearray(raw)
    pos = 0
    while pos + 5 <= len(buf):
        ct = buf[pos]
        rlen = (buf[pos + 3] << 8) | buf[pos + 4]
        if pos + 5 + rlen > len(buf):
            break
        if ct == 0x17 and rlen >= 18:
            flip_idx = pos + 5 + (rlen // 2)
            buf[flip_idx] ^= 0x01
            return bytes(buf)
        pos += 5 + rlen
    raise AssertionError("No TLS 1.3 TLSCiphertext (0x17) record found to tamper")


class OneShotTls13Server:
    """Real Python ssl.SSLContext(PROTOCOL_TLS_SERVER) TLS 1.3 server over MemoryBIO.

    Supports exact wire-level fragmentation (e.g. 7-byte writes) and 1-bit ciphertext
    tampering while using genuine OpenSSL TLS 1.3 handshake and AEAD encryption.
    """

    def __init__(
        self,
        leaf_pem: Path,
        leaf_key: Path,
        response: bytes,
        frag_size: int | None = None,
        tamper_appdata: bool = False,
    ) -> None:
        self.ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.ctx.minimum_version = ssl.TLSVersion.TLSv1_3
        self.ctx.maximum_version = ssl.TLSVersion.TLSv1_3
        self.ctx.load_cert_chain(certfile=str(leaf_pem), keyfile=str(leaf_key))
        self.response = response
        self.frag_size = frag_size
        self.tamper_appdata = tamper_appdata
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(1)
        self.sock.settimeout(10.0)
        self.port = self.sock.getsockname()[1]
        self.server_exc: Exception | None = None
        self.received_request = b""
        self.thread = threading.Thread(target=self._serve, daemon=True)

    def start(self) -> None:
        self.thread.start()

    def join(self) -> None:
        self.thread.join(timeout=10.0)
        self.sock.close()

    def _send_wire(self, conn: socket.socket, data: bytes) -> None:
        if not data:
            return
        if self.frag_size is None:
            conn.sendall(data)
            return
        for i in range(0, len(data), self.frag_size):
            conn.sendall(data[i : i + self.frag_size])
            time.sleep(0.0005)

    def _serve(self) -> None:
        conn = None
        try:
            conn, _ = self.sock.accept()
            conn.settimeout(5.0)
            conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)

            in_bio = ssl.MemoryBIO()
            out_bio = ssl.MemoryBIO()
            tls_obj = self.ctx.wrap_bio(in_bio, out_bio, server_side=True)

            # 1. TLS 1.3 Handshake
            while True:
                try:
                    tls_obj.do_handshake()
                    self._send_wire(conn, out_bio.read())
                    break
                except ssl.SSLWantReadError:
                    self._send_wire(conn, out_bio.read())
                    wire = conn.recv(4096)
                    if not wire:
                        return
                    in_bio.write(wire)

            # 2. Read HTTP request
            req = b""
            while b"\r\n\r\n" not in req:
                try:
                    chunk = tls_obj.read(4096)
                    self._send_wire(conn, out_bio.read())
                    if not chunk:
                        return
                    req += chunk
                except ssl.SSLWantReadError:
                    self._send_wire(conn, out_bio.read())
                    wire = conn.recv(4096)
                    if not wire:
                        return
                    in_bio.write(wire)
            self.received_request = req

            # Flush any pending post-handshake records (e.g. NewSessionTicket) before appdata
            pending = out_bio.read()
            if pending:
                self._send_wire(conn, pending)

            # 3. Encrypt HTTP response
            tls_obj.write(self.response)
            enc_app = out_bio.read()
            if self.tamper_appdata:
                enc_app = tamper_first_appdata_record(enc_app)
                self._send_wire(conn, enc_app)
                # Keep connection briefly open until client rejects and closes
                try:
                    conn.recv(256)
                except OSError:
                    pass
                return

            self._send_wire(conn, enc_app)

            # 4. Send authenticated TLS 1.3 close_notify
            try:
                tls_obj.unwrap()
            except ssl.SSLWantReadError:
                pass
            self._send_wire(conn, out_bio.read())
        except (BrokenPipeError, ConnectionResetError, TimeoutError, ssl.SSLError):
            # Expected on negative client-reject tests
            pass
        except Exception as exc:
            self.server_exc = exc
        finally:
            if conn is not None:
                try:
                    conn.close()
                except OSError:
                    pass


def build_host_test(tmp: Path) -> Path:
    print("=== [0E] Building Native Linux x86_64 Host Test (user/tests/tls_host_test.asm) ===")
    obj_path = tmp / "tls_host_test.o"
    bin_path = tmp / "tls_host_test"
    run_cmd([
        str(KYOGRE), "build", "--target", "sysv_x64", "--emit", "obj",
        "-o", str(obj_path), str(ROOT / "user/tests/tls_host_test.asm"),
    ])
    run_cmd(["ld", "-o", str(bin_path), str(obj_path)])
    res = run_cmd([str(bin_path), "selftest"])
    print(res.stdout.strip())
    return bin_path


def run_client(
    bin_path: Path,
    port: int,
    host: str,
    ca_der: Path,
    unix_now: int,
    http_path: str = "/sse",
) -> subprocess.CompletedProcess:
    return subprocess.run(
        [str(bin_path), str(port), host, str(ca_der), str(unix_now), http_path],
        capture_output=True,
        timeout=15,
    )


def main() -> int:
    with temp_dir(prefix="ruby_tls_host_") as td:
        tmp = Path(td)
        check_static_and_dual_arch_gex(tmp)
        pki = generate_test_pki(tmp / "pki")
        bin_path = build_host_test(tmp)

        valid_now = int(time.time()) + 60
        expired_now = int(time.time()) + 400 * 86400

        # ---- Test 1: Valid TLS 1.3 handshake + HTTP/1.1 chunked SSE with 7-byte server writes ----
        print("=== [1/5] Valid TLS 1.3 + HTTP/1.1 Chunked SSE (7-byte fragmented server writes) ===")
        srv = OneShotTls13Server(pki["leaf_pem"], pki["leaf_key"], SSE_HTTP_RESPONSE, frag_size=7)
        srv.start()
        res = run_client(bin_path, srv.port, "ruby.test", pki["root_der"], valid_now, "/sse")
        srv.join()
        if srv.server_exc:
            raise srv.server_exc
        if res.returncode != 0:
            raise AssertionError(f"Test 1 failed: rc={res.returncode}, stdout={res.stdout!r}, stderr={res.stderr!r}")
        if res.stdout != SSE_HTTP_RESPONSE:
            raise AssertionError(
                f"Test 1 plaintext mismatch!\nExpected ({len(SSE_HTTP_RESPONSE)}B): {SSE_HTTP_RESPONSE!r}\n"
                f"Got ({len(res.stdout)}B): {res.stdout!r}"
            )
        if b"GET /sse HTTP/1.1\r\nHost: ruby.test\r\n" not in srv.received_request:
            raise AssertionError(f"Test 1 server did not receive expected HTTP request: {srv.received_request!r}")
        print(f"PASS [1/5]: Exact {len(res.stdout)}-byte HTTP/1.1 chunked SSE plaintext verified across 7-byte TCP fragments!")

        # ---- Test 2: Wrong SNI hostname -> MUST FAIL CLOSED ----
        print("=== [2/5] Wrong SNI Hostname (wrong.test) -> MUST FAIL CLOSED ===")
        srv = OneShotTls13Server(pki["leaf_pem"], pki["leaf_key"], SSE_HTTP_RESPONSE)
        srv.start()
        res = run_client(bin_path, srv.port, "wrong.test", pki["root_der"], valid_now)
        srv.join()
        if res.returncode == 0 or len(res.stdout) != 0:
            raise AssertionError(f"Test 2 DID NOT FAIL CLOSED! rc={res.returncode}, stdout={res.stdout!r}")
        print(f"PASS [2/5]: Wrong SNI hostname rejected (rc={res.returncode}, 0 plaintext bytes)")

        # ---- Test 3: Untrusted root CA -> MUST FAIL CLOSED ----
        print("=== [3/5] Untrusted Root CA -> MUST FAIL CLOSED ===")
        srv = OneShotTls13Server(pki["leaf_pem"], pki["leaf_key"], SSE_HTTP_RESPONSE)
        srv.start()
        res = run_client(bin_path, srv.port, "ruby.test", pki["bad_der"], valid_now)
        srv.join()
        if res.returncode == 0 or len(res.stdout) != 0:
            raise AssertionError(f"Test 3 DID NOT FAIL CLOSED! rc={res.returncode}, stdout={res.stdout!r}")
        print(f"PASS [3/5]: Untrusted root CA rejected (rc={res.returncode}, 0 plaintext bytes)")

        # ---- Test 4: Expired certificate (unix_now past notAfter) -> MUST FAIL CLOSED ----
        print("=== [4/5] Expired Certificate (unix_now past notAfter) -> MUST FAIL CLOSED ===")
        srv = OneShotTls13Server(pki["leaf_pem"], pki["leaf_key"], SSE_HTTP_RESPONSE)
        srv.start()
        res = run_client(bin_path, srv.port, "ruby.test", pki["root_der"], expired_now)
        srv.join()
        if res.returncode == 0 or len(res.stdout) != 0:
            raise AssertionError(f"Test 4 DID NOT FAIL CLOSED! rc={res.returncode}, stdout={res.stdout!r}")
        print(f"PASS [4/5]: Expired certificate rejected (rc={res.returncode}, 0 plaintext bytes)")

        # ---- Test 5: Tampered ciphertext record (1-bit flip) -> MUST FAIL CLOSED ----
        print("=== [5/5] Tampered Ciphertext Record (1-bit flip) -> MUST FAIL CLOSED ===")
        srv = OneShotTls13Server(pki["leaf_pem"], pki["leaf_key"], SSE_HTTP_RESPONSE, tamper_appdata=True)
        srv.start()
        res = run_client(bin_path, srv.port, "ruby.test", pki["root_der"], valid_now)
        srv.join()
        if srv.server_exc:
            raise srv.server_exc
        if res.returncode == 0 or len(res.stdout) != 0:
            raise AssertionError(f"Test 5 DID NOT FAIL CLOSED! rc={res.returncode}, stdout={res.stdout!r}")
        print(f"PASS [5/6]: Tampered TLS 1.3 ciphertext rejected by AEAD (rc={res.returncode}, 0 plaintext bytes)")

        # ---- Test 6: Valid TLS 1.3 P-384 / SHA-384 handshake (sharkkhq/kyogre#58) ----
        print("=== [6/6] Valid TLS 1.3 P-384 / SHA-384 Handshake + Chunked SSE ===")
        srv = OneShotTls13Server(pki["p384_leaf_pem"], pki["p384_leaf_key"], SSE_HTTP_RESPONSE, frag_size=11)
        srv.start()
        res = run_client(bin_path, srv.port, "ruby.test", pki["p384_root_der"], valid_now, "/sse")
        srv.join()
        if srv.server_exc:
            raise srv.server_exc
        if res.returncode != 0 or res.stdout != SSE_HTTP_RESPONSE:
            raise AssertionError(
                f"Test 6 (P-384/SHA-384) failed: rc={res.returncode}, stdout={res.stdout!r}, stderr={res.stderr!r}"
            )
        print(f"PASS [6/6]: P-384 / SHA-384 TLS 1.3 + {len(res.stdout)}-byte SSE verified!")

    print("\n[TLS-HOST-SUITE] ALL CHECKS & 6/6 LIVE TLS 1.3 TESTS PASSED!")
    return 0


if __name__ == "__main__":
    sys.exit(main())
