#!/usr/bin/env python3
"""Automated Interactive Console Groundwork Test (make test-console).
Boots Ruby with initrd and NO --ktest flag -> PID 1 overseer -> shell.exe,
drives live stdin commands (help, status, crash -> auto-respawn, status, halt),
and verifies event-driven Console RX, ChannelEnd control protocol, FaultRecord
recovery, and clean VM shutdown (rc=33).
"""

import argparse
import os
import select
import subprocess
import sys
import time

from host_env import default_guest_arch, normalize_arch, qemu_accel_cpu_flags, qemu_cmd


def resolve_arches(raw: str) -> list[str]:
    tok = raw.strip().lower()
    if tok == "both":
        return ["x86_64", "aarch64"]
    if tok == "auto":
        return [default_guest_arch()]
    norm = normalize_arch(tok)
    assert norm is not None
    return [norm]


def read_until(fd: int, needle: str, buf: str, timeout: float = 8.0) -> tuple[bool, str]:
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


def send_line(p: subprocess.Popen, data: bytes) -> None:
    assert p.stdin is not None
    p.stdin.write(data)
    p.stdin.flush()


def run_one(arch: str) -> int:
    if arch == "x86_64":
        cmd = qemu_cmd("x86_64") + [
            "-M", "q35",
            *qemu_accel_cpu_flags("x86_64"),
            "-smp", "4",
            "-m", "256M",
            "-kernel", "build/ruby-pvh.elf",
            "-initrd", "build/initrd-x64.img",
            "-append", "--verbose",
            "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
            "-serial", "stdio",
            "-display", "none",
            "-no-reboot",
        ]
        expected_rc = 33
    else:
        cmd = qemu_cmd("aarch64") + [
            "-M", "virt,gic-version=3",
            *qemu_accel_cpu_flags("aarch64"),
            "-smp", "4",
            "-m", "256M",
            "-kernel", "build/Image",
            "-initrd", "build/initrd-arm64.img",
            "-append", "--verbose",
            "-serial", "stdio",
            "-display", "none",
            "-no-reboot",
        ]
        expected_rc = 0
    t0 = time.monotonic()
    p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    out = ""
    try:
        fd = p.stdout.fileno()
        ok, out = read_until(fd, "ruby> ", out, timeout=8.0)
        if not ok:
            raise RuntimeError("did not reach initial ruby> prompt")

        # 1. Test `status` (ChannelEnd round-trip to PID 1 overseer, restarts=0)
        send_line(p, b"status\n")
        ok, out = read_until(fd, "overseer=ready shell=ready restarts=0", out, timeout=5.0)
        if not ok:
            raise RuntimeError("status command did not report restarts=0")
        marker_pos = out.rfind("restarts=0")
        while "ruby> " not in out[marker_pos:]:
            r, _, _ = select.select([fd], [], [], 0.2)
            if r:
                chunk = os.read(fd, 4096)
                if not chunk:
                    break
                out += chunk.decode("utf-8", errors="replace")
            if time.monotonic() - t0 > 15.0:
                raise RuntimeError("shell did not show ruby> prompt after status")

        # 2. Test `crash` -> FaultRecord capture + overseer auto-respawn -> fresh prompt!
        send_line(p, b"crash\n")
        ok, out = read_until(fd, "[overseer] shell crashed; restarting", out, timeout=5.0)
        if not ok:
            raise RuntimeError("overseer did not report shell crash & respawn")
        # Wait for the respawned shell's banner + prompt
        marker_pos = out.rfind("[overseer] shell crashed; restarting") + 1
        while "ruby> " not in out[marker_pos:]:
            r, _, _ = select.select([fd], [], [], 0.2)
            if r:
                chunk = os.read(fd, 4096)
                if not chunk:
                    break
                out += chunk.decode("utf-8", errors="replace")
            if time.monotonic() - t0 > 15.0:
                raise RuntimeError("respawned shell did not show ruby> prompt")

        # 3. Verify `status` now reports restarts=1!
        send_line(p, b"status\n")
        ok, out = read_until(fd, "overseer=ready shell=ready restarts=1", out, timeout=5.0)
        if not ok:
            raise RuntimeError("respawned shell did not report restarts=1")
        marker_pos = out.rfind("restarts=1")
        while "ruby> " not in out[marker_pos:]:
            r, _, _ = select.select([fd], [], [], 0.2)
            if r:
                chunk = os.read(fd, 4096)
                if not chunk:
                    break
                out += chunk.decode("utf-8", errors="replace")
            if time.monotonic() - t0 > 15.0:
                raise RuntimeError("respawned shell did not show ruby> prompt after status")

        # 4. Clean shutdown via `halt` -> overseer powers off VM cleanly!
        send_line(p, b"power off\n")
        rc = p.wait(timeout=5.0)
        rem = p.stdout.read().decode("utf-8", errors="replace")
        out += rem
        elapsed_ms = (time.monotonic() - t0) * 1000.0
        if rc != expected_rc:
            raise RuntimeError(f"expected clean exit rc={expected_rc}, got rc={rc}")
        print(f"[CONSOLE PASS] {arch} ({elapsed_ms:.1f} ms, rc={rc}): event-driven serial RX + overseer ChannelEnd + FaultRecord crash-respawn + clean halt OK!")
        for line in out.replace("\r", "").strip().splitlines():
            print(f"  | {line}")
        return 0
    except Exception as exc:
        p.kill()
        p.wait()
        print(f"[CONSOLE FAIL] {arch}: {exc}\n--- serial ---\n{out}", file=sys.stderr)
        return 1


def main() -> int:
    ap = argparse.ArgumentParser(description="Ruby Interactive Console E2E test")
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
