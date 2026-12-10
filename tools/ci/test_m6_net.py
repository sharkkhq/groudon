#!/usr/bin/env python3
"""Rootless 2-Guest QEMU VirtIO-Net + Restartable netd Verification Harness (M6).
Links Guest A (10.0.2.1, server + crash-restart) and Guest B (10.0.2.2, client) over
QEMU's rootless TCP socket netdev (-netdev socket,listen=... / connect=...).
"""

import socket
import subprocess
import sys
import time
from pathlib import Path

from host_env import qemu_cmd


def pick_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def wait_port_open(port: int, timeout: float = 5.0) -> bool:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.1):
                # Do NOT consume QEMU's single socket listener! Instead check /proc/net/tcp or sleep briefly
                return True
        except OSError:
            time.sleep(0.05)
    return False


def wait_listener_in_proc_net_tcp(port: int, timeout: float = 5.0) -> bool:
    proc_tcp = Path("/proc/net/tcp")
    if not proc_tcp.is_file():
        # Non-Linux hosts (e.g. macOS) lack /proc/net/tcp; give Guest A a moment to bind.
        time.sleep(0.5)
        return True
    hex_port = f":{port:04X}"
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            txt = proc_tcp.read_text()
            for line in txt.splitlines()[1:]:
                cols = line.split()
                if len(cols) >= 4 and cols[1].endswith(hex_port) and cols[3] == "0A":
                    return True
        except OSError:
            pass
        time.sleep(0.05)
    return False


def main() -> int:
    port = pick_free_port()
    base = qemu_cmd("x86_64") + [
        "-M", "q35",
        "-cpu", "qemu64,+smep,+smap,+nx",
        "-smp", "2",
        "-m", "192M",
        "-kernel", "build/ruby-pvh.elf",
        "-initrd", "build/initrd-x64.img",
        "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
        "-serial", "stdio",
        "-display", "none",
        "-no-reboot",
    ]
    cmd_a = base + [
        "-netdev", f"socket,id=n0,listen=127.0.0.1:{port}",
        "-device", "virtio-net-pci,netdev=n0,disable-legacy=on,mac=52:54:00:06:00:01",
        "-append", "--ktest=m6a",
    ]
    cmd_b = base + [
        "-netdev", f"socket,id=n0,connect=127.0.0.1:{port}",
        "-device", "virtio-net-pci,netdev=n0,disable-legacy=on,mac=52:54:00:06:00:02",
        "-append", "--ktest=m6b",
    ]

    t0 = time.monotonic()
    pa = subprocess.Popen(cmd_a, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    pb = None
    try:
        if not wait_listener_in_proc_net_tcp(port, timeout=5.0):
            print(f"[M6-NET FAIL] Guest A listener on 127.0.0.1:{port} did not open", file=sys.stderr)
            pa.kill()
            return 1
        pb = subprocess.Popen(cmd_b, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        out_a, err_a = pa.communicate(timeout=20.0)
        out_b, err_b = pb.communicate(timeout=20.0)
    except subprocess.TimeoutExpired:
        pa.kill()
        if pb:
            pb.kill()
        out_a, _ = pa.communicate()
        out_b, _ = pb.communicate() if pb else ("", "")
        print(f"[M6-NET TIMEOUT]\n--- Guest A ---\n{out_a}\n--- Guest B ---\n{out_b}", file=sys.stderr)
        return 2

    elapsed_ms = (time.monotonic() - t0) * 1000.0
    ok_a = (pa.returncode == 33) and ("[KTEST-RESULT] PASS passed=8 failed=0" in out_a)
    ok_b = (pb.returncode == 33) and ("[KTEST-RESULT] PASS passed=8 failed=0" in out_b)

    if ok_a and ok_b:
        print(f"[QEMU 2-GUEST NET PASS] x86_64 ({elapsed_ms:.1f} ms, rcA={pa.returncode}, rcB={pb.returncode}): ARP + UDP + netd crash-restart (STREAM_ABORT) + TCP OK!")
        for tag, out in (("A", out_a), ("B", out_b)):
            for line in out.replace("\r", "").strip().splitlines():
                if any(k in line for k in ("[DEV]", "[OVERSEER", "[KTEST-RESULT]")):
                    print(f"  [{tag}] {line}")
        return 0

    print(f"[M6-NET FAIL] rcA={pa.returncode} rcB={pb.returncode}\n--- Guest A ---\n{out_a}\n--- Guest B ---\n{out_b}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
