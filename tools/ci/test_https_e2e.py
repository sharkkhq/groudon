#!/usr/bin/env python3
"""Live Bare-Metal QEMU Direct HTTPS / TLS 1.3 End-to-End Test (Wave 3C).
Proves the ENTIRE bare-metal HTTPS stack inside 4-CPU QEMU with ZERO host HTTP proxy:
  overseer (VirtIO-RNG -> Slot 5 RO entropy VMO)
    -> agent.exe (std/net/tls13.asm + X.509 P-256 verification + AEAD)
    -> network.exe (VirtIO-Net TCP over QEMU SLIRP 10.0.2.2)
    -> Real Python ssl.SSLContext (TLS 1.3) OpenAI-compatible chunked SSE server!

Builds a temporary test `agent_tls_e2e.exe` in /tmp/opencode using a fresh ephemeral P-256 test CA
(never modifying `user/lib/tls_roots.asm` or the production `agent.exe` binary!).

Verifies:
  1. Direct HTTPS/TLS 1.3 handshake + encrypted HTTP POST + decrypted SSE streaming ("Hello over TLS 1.3!").
  2. Wrong SNI hostname (`wrong.test`) fails closed with `[ai error]` and 0 plaintext leaked.
  3. Bare IPv4 HTTPS without SNI fails closed at config time (`https requires DNS hostname`).
  4. Missing VirtIO-RNG (no hardware entropy) fails closed (`TLS requires hardware entropy`).
"""

from __future__ import annotations

from datetime import datetime, timezone
import json
import os
import pathlib
import re
import select
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time

from host_env import find_kyogre, qemu_cmd, temp_dir


def read_until(fd: int, needle: str, buf: str, timeout: float = 10.0) -> tuple[bool, str]:
    deadline = time.monotonic() + timeout
    while needle not in buf:
        rem = deadline - time.monotonic()
        if rem <= 0:
            return False, buf
        r, _, _ = select.select([fd], [], [], min(rem, 0.2))
        if not r:
            continue
        chunk = os.read(fd, 4096)
        if not chunk:
            break
        buf += chunk.decode("utf-8", errors="replace")
    return (needle in buf), buf


def read_since(fd: int, start_pos: int, needle: str, buf: str, timeout: float = 10.0) -> tuple[bool, str]:
    deadline = time.monotonic() + timeout
    while needle not in buf[start_pos:]:
        rem = deadline - time.monotonic()
        if rem <= 0:
            return False, buf
        r, _, _ = select.select([fd], [], [], min(rem, 0.2))
        if not r:
            continue
        chunk = os.read(fd, 4096)
        if not chunk:
            break
        buf += chunk.decode("utf-8", errors="replace")
    return (needle in buf[start_pos:]), buf


def make_chunk(data: bytes) -> bytes:
    return f"{len(data):x}\r\n".encode("ascii") + data + b"\r\n"


def read_guest_unix_epoch(agent_src: str) -> int | None:
    m = re.search(r"^\s*BUILD_UNIX_EPOCH\s*=\s*(\d+)", agent_src, flags=re.MULTILINE)
    return int(m.group(1)) if m else None


def cert_validity_window(
    guest_epoch: int | None = None,
    now_epoch: int | None = None,
) -> tuple[str, str]:
    """Return (not_before, not_after) in ASN.1/OpenSSL YYYYMMDDHHMMSSZ spanning
    both host wall-clock and guest BUILD_UNIX_EPOCH:
      [min(now, guest_epoch) - 1 year .. max(now, guest_epoch) + 5 years].
    """
    now = int(time.time()) if now_epoch is None else int(now_epoch)
    lo = min(now, guest_epoch) if guest_epoch is not None else now
    hi = max(now, guest_epoch) if guest_epoch is not None else now
    not_before = datetime.fromtimestamp(lo - 365 * 86400, tz=timezone.utc).strftime("%Y%m%d%H%M%SZ")
    not_after = datetime.fromtimestamp(hi + 5 * 365 * 86400, tz=timezone.utc).strftime("%Y%m%d%H%M%SZ")
    return not_before, not_after


def _openssl_x509_supports_not_before() -> bool:
    try:
        proc = subprocess.run(
            ["openssl", "x509", "-help"],
            capture_output=True,
            text=True,
            timeout=5.0,
        )
        out = (proc.stdout or "") + "\n" + (proc.stderr or "")
        return "-not_before" in out and "-not_after" in out
    except Exception:
        return False


def generate_test_pki(
    tmpdir: pathlib.Path,
    guest_epoch: int | None = None,
) -> tuple[pathlib.Path, pathlib.Path, pathlib.Path]:
    not_before, not_after = cert_validity_window(guest_epoch=guest_epoch)
    ca_key = tmpdir / "ca.key"
    ca_crt = tmpdir / "ca.pem"
    srv_key = tmpdir / "srv.key"
    srv_csr = tmpdir / "srv.csr"
    srv_crt = tmpdir / "srv.pem"
    ext_cfg = tmpdir / "ext.cnf"
    ext_cfg.write_text(
        "basicConstraints=CA:FALSE\n"
        "keyUsage=digitalSignature\n"
        "extendedKeyUsage=serverAuth\n"
        "subjectAltName=DNS:ruby.test\n"
    )
    subprocess.run(["openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", str(ca_key)], check=True, stderr=subprocess.DEVNULL)
    ca_csr = tmpdir / "ca.csr"
    ca_ext = tmpdir / "ca.ext"
    ca_ext.write_text("basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\n")
    subprocess.run([
        "openssl", "req", "-new", "-key", str(ca_key), "-subj", "/CN=Ruby E2E Test CA", "-out", str(ca_csr),
    ], check=True, stderr=subprocess.DEVNULL)
    subprocess.run(["openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", str(srv_key)], check=True, stderr=subprocess.DEVNULL)
    subprocess.run([
        "openssl", "req", "-new", "-key", str(srv_key), "-subj", "/CN=ruby.test", "-out", str(srv_csr),
    ], check=True, stderr=subprocess.DEVNULL)

    if _openssl_x509_supports_not_before():
        subprocess.run([
            "openssl", "x509", "-req", "-in", str(ca_csr), "-signkey", str(ca_key), "-sha256",
            "-not_before", not_before, "-not_after", not_after,
            "-extfile", str(ca_ext), "-out", str(ca_crt),
        ], check=True, stderr=subprocess.DEVNULL)
        subprocess.run([
            "openssl", "x509", "-req", "-in", str(srv_csr), "-CA", str(ca_crt), "-CAkey", str(ca_key),
            "-CAcreateserial", "-out", str(srv_crt), "-sha256",
            "-not_before", not_before, "-not_after", not_after,
            "-extfile", str(ext_cfg),
        ], check=True, stderr=subprocess.DEVNULL)
    else:
        # LibreSSL (macOS /usr/bin/openssl) and OpenSSL < 3.2 lack `x509 -not_before/-not_after`,
        # but `openssl ca -startdate/-enddate` supports explicit validity windows across both.
        ca_dir = tmpdir / "ca_db"
        (ca_dir / "newcerts").mkdir(parents=True, exist_ok=True)
        (ca_dir / "index.txt").write_text("")
        (ca_dir / "serial").write_text("1000\n")
        ca_cnf = ca_dir / "ca.cnf"
        ca_cnf.write_text(
            "[ ca ]\n"
            "default_ca = CA_default\n\n"
            "[ CA_default ]\n"
            f"dir = {ca_dir}\n"
            "database = $dir/index.txt\n"
            "new_certs_dir = $dir/newcerts\n"
            "serial = $dir/serial\n"
            "default_md = sha256\n"
            "policy = policy_anything\n"
            "copy_extensions = none\n\n"
            "[ policy_anything ]\n"
            "commonName = supplied\n"
        )
        subprocess.run([
            "openssl", "ca", "-batch", "-notext", "-selfsign", "-config", str(ca_cnf),
            "-keyfile", str(ca_key), "-in", str(ca_csr),
            "-startdate", not_before, "-enddate", not_after,
            "-extfile", str(ca_ext), "-out", str(ca_crt),
        ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        subprocess.run([
            "openssl", "ca", "-batch", "-notext", "-config", str(ca_cnf),
            "-cert", str(ca_crt), "-keyfile", str(ca_key), "-in", str(srv_csr),
            "-startdate", not_before, "-enddate", not_after,
            "-extfile", str(ext_cfg), "-out", str(srv_crt),
        ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return ca_crt, srv_crt, srv_key


class MockHttpsSseServer:
    def __init__(self, certfile: pathlib.Path, keyfile: pathlib.Path) -> None:
        self.ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.ctx.minimum_version = ssl.TLSVersion.TLSv1_3
        self.ctx.maximum_version = ssl.TLSVersion.TLSv1_3
        self.ctx.load_cert_chain(str(certfile), str(keyfile))
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.port = self.sock.getsockname()[1]
        self.sock.listen(8)
        self.sock.settimeout(0.2)
        self.stop_ev = threading.Event()
        self.requests: list[dict] = []
        self.thread = threading.Thread(target=self._serve, daemon=True)

    def start(self) -> None:
        self.thread.start()

    def stop(self) -> None:
        self.stop_ev.set()
        self.thread.join(timeout=2.0)
        self.sock.close()

    def _serve(self) -> None:
        while not self.stop_ev.is_set():
            try:
                raw_conn, _ = self.sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            threading.Thread(target=self._handle, args=(raw_conn,), daemon=True).start()

    def _handle(self, raw_conn: socket.socket) -> None:
        try:
            raw_conn.settimeout(8.0)
            with self.ctx.wrap_socket(raw_conn, server_side=True) as conn:
                raw = b""
                while b"\r\n\r\n" not in raw:
                    c = conn.recv(4096)
                    if not c:
                        return
                    raw += c
                hdr_bytes, body = raw.split(b"\r\n\r\n", 1)
                lines = hdr_bytes.decode("utf-8", errors="replace").split("\r\n")
                headers: dict[str, str] = {}
                for ln in lines[1:]:
                    if ":" in ln:
                        k, v = ln.split(":", 1)
                        headers[k.strip().lower()] = v.strip()
                clen = int(headers.get("content-length", "0"))
                while len(body) < clen:
                    c = conn.recv(4096)
                    if not c:
                        break
                    body += c
                self.requests.append({
                    "headers": headers,
                    "json": json.loads(body.decode("utf-8")),
                    "cipher": conn.cipher(),
                    "version": conn.version(),
                })
                resp_hdr = (
                    b"HTTP/1.1 200 OK\r\n"
                    b"Content-Type: text/event-stream\r\n"
                    b"Transfer-Encoding: chunked\r\n"
                    b"Connection: close\r\n\r\n"
                )
                conn.sendall(resp_hdr)
                for tok in ("Hello ", "over ", "direct ", "TLS 1.3!"):
                    ev = f'data: {{"choices":[{{"delta":{{"content":"{tok}"}}}}]}}\n\n'.encode("utf-8")
                    conn.sendall(make_chunk(ev))
                    time.sleep(0.02)
                conn.sendall(make_chunk(b"data: [DONE]\n\n"))
                try:
                    conn.sendall(b"0\r\n\r\n")
                except (BrokenPipeError, ConnectionResetError, ssl.SSLError):
                    pass
        except Exception:
            pass


def main() -> int:
    t0 = time.monotonic()
    kyogre = str(find_kyogre())
    with temp_dir(prefix="ruby_https_") as td:
        tmp = pathlib.Path(td)
        agent_src = pathlib.Path("user/agent/agent.asm").read_text()
        ca_crt, srv_crt, srv_key = generate_test_pki(tmp, guest_epoch=read_guest_unix_epoch(agent_src))

        # Build temp test root CA module + temp agent_tls_e2e.exe + temp initrd (prod binaries untouched!)
        test_roots_asm = tmp / "tls_roots_test.asm"
        subprocess.run(
            [sys.executable, "tools/mkroots.py", "--pem", str(ca_crt), "-o", str(test_roots_asm)],
            check=True,
        )
        agent_test_src = tmp / "agent_tls_e2e.asm"
        agent_test_src.write_text(
            agent_src.replace('import "user/lib/tls_roots.asm" as tlsr', f'import "{test_roots_asm}" as tlsr')
        )
        agent_exe = tmp / "agent_tls_e2e.exe"
        subprocess.run([
            kyogre, "build", "--emit", "exe", "--target", "sysv_x64", "--prune",
            "-o", str(agent_exe), str(agent_test_src),
        ], check=True)
        subprocess.run(["build/gcheck", "exe", "--arch", "x86_64", "--kind", "user", str(agent_exe)], check=True)

        test_initrd = tmp / "initrd_https_e2e.img"
        subprocess.run([
            "build/pack-tool", "initrd", "-o", str(test_initrd),
            "overseer.exe=build/x64/overseer.exe",
            "m4_check.exe=build/x64/m4_check.exe",
            "network.exe=build/x64/network.exe",
            "shell.exe=build/x64/shell.exe",
            f"agent.exe={agent_exe}",
            "boot.toml=user/boot.toml",
            "startup.lua=user/startup.lua",
        ], check=True)

        srv = MockHttpsSseServer(srv_crt, srv_key)
        srv.start()
        try:
            # ---- Boot 1: WITH VirtIO-RNG + VirtIO-Net -> Direct TLS 1.3 HTTPS + wrong SNI + bare IP fail-closed ----
            cmd = qemu_cmd("x86_64") + [
                "-M", "q35", "-cpu", "qemu64,+smep,+smap,+nx",
                "-smp", "4", "-m", "256M",
                "-kernel", "build/ruby-pvh.elf",
                "-initrd", str(test_initrd),
                "-object", "rng-random,id=rng0,filename=/dev/urandom",
                "-device", "virtio-rng-pci,rng=rng0,disable-legacy=on",
                "-netdev", "user,id=net0",
                "-device", "virtio-net-pci,netdev=net0,disable-legacy=on",
                "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
                "-serial", "stdio", "-display", "none", "-no-reboot",
            ]
            p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            out = ""
            try:
                fd = p.stdout.fileno()
                ok, out = read_until(fd, "ruby> ", out, timeout=8.0)
                if not ok:
                    raise RuntimeError("did not reach ruby> prompt")

                # 1. Bare IP HTTPS without SNI MUST fail closed!
                pos = len(out)
                p.stdin.write(f"ai setup https://10.0.2.2:{srv.port}/v1/chat/completions gpt-tls sk-tls-key\n".encode())
                p.stdin.flush()
                ok, out = read_since(fd, pos, "https requires DNS hostname", out, timeout=5.0)
                if not ok:
                    raise RuntimeError("bare IP HTTPS without SNI did not fail closed")

                # 2. Valid HTTPS with SNI=ruby.test -> live RFC 8446 TLS 1.3 handshake + decrypted SSE!
                pos = len(out)
                p.stdin.write(
                    f"ai setup https://10.0.2.2:{srv.port}/v1/chat/completions gpt-tls sk-tls-key ruby.test\n".encode()
                )
                p.stdin.flush()
                ok, out = read_since(fd, pos, "mode=https", out, timeout=5.0)
                if not ok:
                    raise RuntimeError("agent did not ack mode=https config")
                pos = len(out)
                p.stdin.write(b"ai hello tls\n")
                p.stdin.flush()
                ok, out = read_since(fd, pos, "Hello over direct TLS 1.3!", out, timeout=12.0)
                if not ok:
                    raise RuntimeError("direct TLS 1.3 HTTPS stream did not deliver 'Hello over direct TLS 1.3!'")
                ok, out = read_since(fd, out.rfind("Hello over direct TLS 1.3!"), "ruby> ", out, timeout=5.0)
                if not ok:
                    raise RuntimeError("did not reach prompt after TLS 1.3 TURN_DONE")

                if not srv.requests:
                    raise RuntimeError("HTTPS server recorded 0 requests")
                req0 = srv.requests[0]
                if req0["version"] != "TLSv1.3":
                    raise RuntimeError(f"expected TLSv1.3, got {req0['version']!r}")
                if req0["headers"].get("authorization") != "Bearer sk-tls-key":
                    raise RuntimeError(f"bad Authorization over TLS: {req0['headers'].get('authorization')!r}")

                # 3. Wrong SNI (wrong.test) MUST fail closed with [ai error] and 0 requests!
                prev_reqs = len(srv.requests)
                pos = len(out)
                p.stdin.write(
                    f"ai setup https://10.0.2.2:{srv.port}/v1/chat/completions gpt-tls sk-tls-key wrong.test\n".encode()
                )
                p.stdin.flush()
                ok, out = read_since(fd, pos, "mode=https", out, timeout=5.0)
                pos = len(out)
                p.stdin.write(b"ai should fail sni\n")
                p.stdin.flush()
                ok, out = read_since(fd, pos, "[ai error]", out, timeout=10.0)
                if not ok:
                    raise RuntimeError("wrong SNI did not trigger [ai error]")
                if len(srv.requests) != prev_reqs:
                    raise RuntimeError("SECURITY VIOLATION: HTTP request reached server despite wrong SNI!")

                p.stdin.write(b"power off\n")
                p.stdin.flush()
                rc = p.wait(timeout=5.0)
                if rc != 33:
                    raise RuntimeError(f"expected rc=33, got {rc}")
            except Exception:
                print("--- HTTPS Boot 1 serial ---")
                print(out.replace("\r", ""))
                raise
            finally:
                if p.poll() is None:
                    p.kill()
                    p.wait(timeout=3.0)

            # ---- Boot 2: WITHOUT VirtIO-RNG -> MUST fail closed ("TLS requires hardware entropy") ----
            cmd_norng = qemu_cmd("x86_64") + [
                "-M", "q35", "-cpu", "qemu64,+smep,+smap,+nx",
                "-smp", "4", "-m", "256M",
                "-kernel", "build/ruby-pvh.elf",
                "-initrd", str(test_initrd),
                "-netdev", "user,id=net0",
                "-device", "virtio-net-pci,netdev=net0,disable-legacy=on",
                "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
                "-serial", "stdio", "-display", "none", "-no-reboot",
            ]
            p = subprocess.Popen(cmd_norng, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            out = ""
            try:
                fd = p.stdout.fileno()
                ok, out = read_until(fd, "ruby> ", out, timeout=8.0)
                pos = len(out)
                p.stdin.write(
                    f"ai setup https://10.0.2.2:{srv.port}/v1/chat/completions gpt-tls sk-tls-key ruby.test\n".encode()
                )
                p.stdin.flush()
                ok, out = read_since(fd, pos, "mode=https", out, timeout=5.0)
                pos = len(out)
                p.stdin.write(b"ai no entropy\n")
                p.stdin.flush()
                ok, out = read_since(fd, pos, "TLS requires hardware entropy", out, timeout=5.0)
                if not ok:
                    raise RuntimeError("missing VirtIO-RNG did not fail closed with 'TLS requires hardware entropy'")
                p.stdin.write(b"power off\n")
                p.stdin.flush()
                rc = p.wait(timeout=5.0)
                if rc != 33:
                    raise RuntimeError(f"boot 2 expected rc=33, got {rc}")
            except Exception:
                print("--- HTTPS Boot 2 (no RNG) serial ---")
                print(out.replace("\r", ""))
                raise
            finally:
                if p.poll() is None:
                    p.kill()
                    p.wait(timeout=3.0)
        finally:
            srv.stop()

    elapsed_ms = (time.monotonic() - t0) * 1000.0
    print(
        f"[HTTPS E2E PASS] x86_64 ({elapsed_ms:.1f} ms): bare-metal QEMU direct RFC 8446 TLS 1.3 SSE + "
        f"VirtIO-RNG entropy + wrong-SNI/bare-IP/no-RNG fail-closed OK!"
    )
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:
        print(f"[HTTPS E2E FAIL] {exc}")
        sys.exit(1)
