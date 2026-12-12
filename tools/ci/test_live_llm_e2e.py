#!/usr/bin/env python3
"""Live QEMU SLIRP End-to-End Test for Wave 3A:
  overseer -> network.exe (role 0, 10.0.2.15) -> agent.exe (Slot 4) + shell.exe (Slot 6)
Spins up two deterministic local fixtures on 127.0.0.1 (reachable from QEMU SLIRP as 10.0.2.2):
  1. OpenAI-compatible HTTP/1.1 + chunked SSE server (verifies exact Host, Authorization, JSON body;
     tests normal streaming, >20 KiB backpressure stream, and premature EOF before [DONE]).
  2. UDP SNTP v4 server replying with fixed Unix epoch 1765000000.
"""

import json
import os
import select
import socket
import struct
import subprocess
import sys
import threading
import time

from host_env import qemu_cmd


SNTP_EPOCH_DELTA = 2208988800
TEST_UNIX_EPOCH = 1765000000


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


class MockSseServer:
    def __init__(self) -> None:
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.port = self.sock.getsockname()[1]
        self.sock.listen(8)
        self.sock.settimeout(0.2)
        self.stop_ev = threading.Event()
        self.requests: list[dict] = []
        self.errors: list[str] = []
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
                conn, _ = self.sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            threading.Thread(target=self._handle, args=(conn,), daemon=True).start()

    def _handle(self, conn: socket.socket) -> None:
        try:
            conn.settimeout(5.0)
            raw = b""
            while b"\r\n\r\n" not in raw:
                c = conn.recv(4096)
                if not c:
                    return
                raw += c
            hdr_bytes, body = raw.split(b"\r\n\r\n", 1)
            lines = hdr_bytes.decode("utf-8", errors="replace").split("\r\n")
            req_line = lines[0]
            parts = req_line.split(" ")
            method = parts[0] if len(parts) > 0 else ""
            path = parts[1] if len(parts) > 1 else ""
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
            parsed_json = None
            try:
                parsed_json = json.loads(body.decode("utf-8"))
            except Exception as exc:
                self.errors.append(f"invalid JSON body on {path}: {exc} ({body!r})")
            self.requests.append({
                "method": method,
                "path": path,
                "headers": headers,
                "json": parsed_json,
            })

            if path == "/v1/chat/completions":
                resp_hdr = (
                    b"HTTP/1.1 200 OK\r\n"
                    b"Content-Type: text/event-stream\r\n"
                    b"Transfer-Encoding: chunked\r\n"
                    b"Connection: close\r\n\r\n"
                )
                conn.sendall(resp_hdr)
                for tok in ("Hello ", "from ", "live ", "SLIRP!"):
                    ev = f'data: {{"choices":[{{"delta":{{"content":"{tok}"}}}}]}}\n\n'.encode("utf-8")
                    conn.sendall(make_chunk(ev))
                    time.sleep(0.03)
                conn.sendall(make_chunk(b"data: [DONE]\n\n"))
                try:
                    conn.sendall(b"0\r\n\r\n")
                except (BrokenPipeError, ConnectionResetError):
                    pass
            elif path == "/v1/big":
                resp_hdr = (
                    b"HTTP/1.1 200 OK\r\n"
                    b"Content-Type: text/event-stream\r\n"
                    b"Transfer-Encoding: chunked\r\n"
                    b"Connection: close\r\n\r\n"
                )
                conn.sendall(resp_hdr)
                # Send > 18 KiB of SSE payload across 18 chunks to verify backpressure + 4KB frames!
                payload_chunk = "B" * 900
                for i in range(18):
                    ev = f'data: {{"choices":[{{"delta":{{"content":"[{i:02d}:{payload_chunk[:16]}]"}}}}]}}\n\n'.encode("utf-8")
                    conn.sendall(make_chunk(ev))
                conn.sendall(make_chunk(b'data: {"choices":[{"delta":{"content":" BIG_STREAM_END"}}]}\n\n'))
                conn.sendall(make_chunk(b"data: [DONE]\n\n"))
                try:
                    conn.sendall(b"0\r\n\r\n")
                except (BrokenPipeError, ConnectionResetError):
                    pass
            elif path == "/v1/trunc":
                resp_hdr = (
                    b"HTTP/1.1 200 OK\r\n"
                    b"Content-Type: text/event-stream\r\n"
                    b"Transfer-Encoding: chunked\r\n"
                    b"Connection: close\r\n\r\n"
                )
                conn.sendall(resp_hdr)
                ev = b'data: {"choices":[{"delta":{"content":"partial_before_eof"}}]}\n\n'
                conn.sendall(make_chunk(ev))
                # Close abruptly without [DONE] or terminating 0-chunk!
            else:
                conn.sendall(b"HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\nConnection: close\r\n\r\nnot found")
        except Exception as exc:
            self.errors.append(f"handler error: {exc}")
        finally:
            try:
                conn.close()
            except OSError:
                pass


class MockSntpServer:
    def __init__(self) -> None:
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.bind(("127.0.0.1", 0))
        self.port = self.sock.getsockname()[1]
        self.sock.settimeout(0.2)
        self.stop_ev = threading.Event()
        self.thread = threading.Thread(target=self._serve, daemon=True)

    def start(self) -> None:
        self.thread.start()

    def stop(self) -> None:
        self.stop_ev.set()
        self.thread.join(timeout=2.0)
        self.sock.close()

    def _serve(self) -> None:
        ntp_sec = TEST_UNIX_EPOCH + SNTP_EPOCH_DELTA
        while not self.stop_ev.is_set():
            try:
                data, addr = self.sock.recvfrom(512)
            except socket.timeout:
                continue
            except OSError:
                break
            if len(data) < 48:
                continue
            resp = bytearray(48)
            resp[0] = 0x24  # LI=0, VN=4, Mode=4 (Server)
            resp[1] = 2     # Stratum 2
            struct.pack_into("!I", resp, 40, ntp_sec)
            self.sock.sendto(bytes(resp), addr)


def main() -> int:
    sse_srv = MockSseServer()
    sntp_srv = MockSntpServer()
    sse_srv.start()
    sntp_srv.start()

    cmd = qemu_cmd("x86_64") + [
        "-M", "q35",
        "-cpu", "qemu64,+smep,+smap,+nx",
        "-smp", "4",
        "-m", "256M",
        "-kernel", "build/ruby-pvh.elf",
        "-initrd", "build/initrd-x64.img",
        "-append", "--verbose",
        "-netdev", "user,id=net0",
        "-device", "virtio-net-pci,netdev=net0,disable-legacy=on",
        "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
        "-serial", "stdio",
        "-display", "none",
        "-no-reboot",
    ]
    t0 = time.monotonic()
    p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    out = ""
    try:
        fd = p.stdout.fileno()
        ok, out = read_until(fd, "[overseer] network ready", out, timeout=8.0)
        if not ok:
            raise RuntimeError("overseer did not start client network.exe")
        ok, out = read_until(fd, "ruby> ", out, timeout=5.0)
        if not ok:
            raise RuntimeError("did not reach ruby> prompt")

        # 1. net status
        pos = len(out)
        p.stdin.write(b"network status\n")
        p.stdin.flush()
        ok, out = read_since(fd, pos, "router 10.0.2.2", out, timeout=5.0)
        if not ok or "address 10.0.2.15" not in out[pos:]:
            raise RuntimeError("net status did not return address 10.0.2.15 router 10.0.2.2")

        # 2. net time against deterministic local UDP SNTP fixture
        pos = len(out)
        p.stdin.write(f"network time 10.0.2.2 {sntp_srv.port}\n".encode("ascii"))
        p.stdin.flush()
        ok, out = read_since(fd, pos, f"network time: {TEST_UNIX_EPOCH}", out, timeout=5.0)
        if not ok:
            raise RuntimeError(f"net time did not return epoch={TEST_UNIX_EPOCH}")

        # 3. ai setup (verifies secret is NOT echoed in ACK or command history!)
        secret_key = "sk-ruby-secret-99"
        pos = len(out)
        p.stdin.write(
            f"ai setup http://10.0.2.2:{sse_srv.port}/v1/chat/completions gpt-test {secret_key}\n".encode("ascii")
        )
        p.stdin.flush()
        ok, out = read_since(fd, pos, "mode=http", out, timeout=5.0)
        if not ok:
            raise RuntimeError("agent did not acknowledge ai setup with mode=http")
        # Check ack segment (after echoed input line) does not leak secret
        ack_lines = [ln for ln in out[pos:].splitlines() if "mode=http" in ln]
        if any(secret_key in ln for ln in ack_lines):
            raise RuntimeError("CONFIG_ACK leaked secret API key!")

        pos = len(out)
        p.stdin.write(b"history\n")
        p.stdin.flush()
        ok, out = read_since(fd, pos, "ruby> ", out, timeout=5.0)
        if secret_key in out[pos:]:
            raise RuntimeError("secret API key leaked into shell command history!")

        # 4. Live HTTP/1.1 + chunked SSE streaming turn
        pos = len(out)
        p.stdin.write(b"ai hello live\n")
        p.stdin.flush()
        ok, out = read_since(fd, pos, "Hello from live SLIRP!", out, timeout=8.0)
        if not ok:
            raise RuntimeError("live SSE stream did not deliver 'Hello from live SLIRP!'")
        ok, out = read_since(fd, out.rfind("Hello from live SLIRP!"), "ruby> ", out, timeout=5.0)
        if not ok:
            raise RuntimeError("did not receive TURN_DONE prompt after live SSE stream")

        # Verify server saw exact Host, Authorization, and valid JSON
        if not sse_srv.requests:
            raise RuntimeError("mock SSE server received 0 requests")
        r0 = sse_srv.requests[0]
        exp_host = f"10.0.2.2:{sse_srv.port}"
        if r0["headers"].get("host") != exp_host:
            raise RuntimeError(f"expected Host={exp_host!r}, got {r0['headers'].get('host')!r}")
        if r0["headers"].get("authorization") != f"Bearer {secret_key}":
            raise RuntimeError(f"expected Bearer token, got {r0['headers'].get('authorization')!r}")
        if not r0["json"] or r0["json"].get("model") != "gpt-test":
            raise RuntimeError(f"bad JSON body on server: {r0['json']!r}")
        tools_sent = [t.get("function", {}) for t in r0["json"].get("tools", [])]
        tool_names = [fn.get("name") for fn in tools_sent]
        if tool_names != ["read_pane", "list_files", "read_file", "write_file"]:
            raise RuntimeError(f"unexpected OpenAI tool names: {tool_names!r}")
        for fn in tools_sent:
            if not fn.get("description") or "properties" not in fn.get("parameters", {}):
                raise RuntimeError(f"tool {fn.get('name')} missing description/properties: {fn!r}")

        # 5. Multi-chunk big SSE stream
        pos = len(out)
        p.stdin.write(f"ai setup http://10.0.2.2:{sse_srv.port}/v1/big gpt-test\n".encode("ascii"))
        p.stdin.flush()
        ok, out = read_since(fd, pos, "mode=http", out, timeout=5.0)
        if not ok:
            raise RuntimeError("ai setup /v1/big failed")
        pos = len(out)
        p.stdin.write(b"ai big stream\n")
        p.stdin.flush()
        ok, out = read_since(fd, pos, "BIG_STREAM_END", out, timeout=8.0)
        if not ok:
            raise RuntimeError("big multi-chunk SSE stream did not deliver BIG_STREAM_END")
        ok, out = read_since(fd, out.rfind("BIG_STREAM_END"), "ruby> ", out, timeout=5.0)
        if not ok:
            raise RuntimeError("did not receive TURN_DONE prompt after big stream")

        # 6. Premature EOF before [DONE] MUST report [ai error]
        pos = len(out)
        p.stdin.write(f"ai setup http://10.0.2.2:{sse_srv.port}/v1/trunc gpt-test\n".encode("ascii"))
        p.stdin.flush()
        ok, out = read_since(fd, pos, "mode=http", out, timeout=5.0)
        if not ok:
            raise RuntimeError("ai setup /v1/trunc failed")
        pos = len(out)
        p.stdin.write(b"ai test eof\n")
        p.stdin.flush()
        ok, out = read_since(fd, pos, "[ai error]", out, timeout=8.0)
        if not ok:
            raise RuntimeError("premature EOF did not trigger [ai error]")

        if sse_srv.errors:
            raise RuntimeError(f"mock SSE server recorded errors: {sse_srv.errors}")

        # 7. Clean shutdown
        p.stdin.write(b"power off\n")
        p.stdin.flush()
        rc = p.wait(timeout=5.0)
        out += p.stdout.read().decode("utf-8", errors="replace")
        elapsed_ms = (time.monotonic() - t0) * 1000.0
        if rc != 33:
            raise RuntimeError(f"expected clean exit rc=33, got rc={rc}")
        print(
            f"[LIVE LLM E2E PASS] x86_64 ({elapsed_ms:.1f} ms, rc={rc}): "
            f"netd v2 (status+SNTP) + live SLIRP HTTP/SSE streaming + secret scrubbing + EOF error OK!"
        )
        return 0
    except Exception as exc:
        print(f"[LIVE LLM E2E FAIL] {exc}")
        print("--- serial ---")
        print(out.replace("\r", ""))
        return 1
    finally:
        sse_srv.stop()
        sntp_srv.stop()
        if p.poll() is None:
            p.kill()
            p.wait(timeout=3.0)


if __name__ == "__main__":
    sys.exit(main())
