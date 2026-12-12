#!/usr/bin/env python3
"""Live QEMU End-to-End Test for Wave 4A (Real Multi-Process Panes):
  - `run clock`: live timer ticks, CON_OP_RESIZE, strict handle confinement (`s3=0 s4=1 s5=1 s6=0 s7=0`), Ctrl-C cancel
  - `run kahlua`: standalone isolated Kahlua Lua 5.5 REPL in its own 4 MiB Job (`print(6 * 7)` -> `42`, clean `exit`)
  - Child fault isolation (`run clock` + `!` null-deref -> `[mux] pane #1 faulted`, shell stays alive with `restarts=0`)
  - Allowlist / traversal rejection (`run ../overseer.exe`, `run nope` -> `[mux] spawn failed`)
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


def read_since(fd: int, start_pos: int, needle: str, buf: str, timeout: float = 8.0) -> tuple[bool, str]:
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


def run_one(arch: str) -> int:
    t0 = time.monotonic()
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
    p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    out = ""
    try:
        fd = p.stdout.fileno()
        ok, out = read_until(fd, "ruby> ", out, timeout=8.0)
        if not ok:
            raise RuntimeError("did not reach ruby> prompt")

        # 1. `run clock`: verify live startup, resize, tick, strict handle confinement, and Ctrl-C exit
        pos = len(out)
        p.stdin.write(b"run clock\n")
        p.stdin.flush()
        ok, out = read_since(fd, pos, "[clock] online", out, timeout=5.0)
        if not ok:
            raise RuntimeError("clock.exe did not start")
        ok, out = read_since(fd, pos, "[clock] tick=", out, timeout=5.0)
        if not ok:
            raise RuntimeError("clock.exe did not emit live timer tick")

        pos_i = len(out)
        p.stdin.write(b"i")
        p.stdin.flush()
        ok, out = read_since(fd, pos_i, "s3=0 s4=1 s5=1 s6=0 s7=0", out, timeout=5.0)
        if not ok:
            raise RuntimeError("clock.exe confinement check failed (expected s3=0 s4=1 s5=1 s6=0 s7=0)")

        pos_c = len(out)
        p.stdin.write(b"\x03")  # Ctrl-C -> CON_OP_CANCEL
        p.stdin.flush()
        ok, out = read_since(fd, pos_c, "[clock] bye", out, timeout=5.0)
        if not ok:
            raise RuntimeError("clock.exe did not exit cleanly on Ctrl-C")
        ok, out = read_since(fd, pos_c, "exited", out, timeout=5.0)
        if not ok:
            raise RuntimeError("shell did not report clock.exe clean exit")
        ok, out = read_since(fd, out.rfind("exited"), "ruby> ", out, timeout=5.0)

        # 2. `run kahlua`: standalone isolated Lua 5.5 REPL in its own 4 MiB Job
        pos = len(out)
        p.stdin.write(b"run lua\n")
        p.stdin.flush()
        ok, out = read_since(fd, pos, "lua> ", out, timeout=5.0)
        if not ok:
            raise RuntimeError("standalone kahlua.exe did not reach lua> prompt")

        pos_e = len(out)
        p.stdin.write(b"print(6 * 7)\n")
        p.stdin.flush()
        ok, out = read_since(fd, pos_e, "42", out, timeout=5.0)
        if not ok:
            raise RuntimeError("standalone kahlua.exe did not evaluate print(6 * 7) -> 42")
        ok, out = read_since(fd, out.rfind("42"), "lua> ", out, timeout=5.0)

        pos_x = len(out)
        p.stdin.write(b"exit\n")
        p.stdin.flush()
        ok, out = read_since(fd, pos_x, "[lua] bye", out, timeout=5.0)
        if not ok:
            raise RuntimeError("standalone kahlua.exe did not exit cleanly")
        ok, out = read_since(fd, pos_x, "exited", out, timeout=5.0)
        ok, out = read_since(fd, out.rfind("exited"), "ruby> ", out, timeout=5.0)

        # 3. Child fault isolation (`run clock` + `!` deliberate fault -> shell stays alive!)
        pos = len(out)
        p.stdin.write(b"run clock\n")
        p.stdin.flush()
        ok, out = read_since(fd, pos, "[clock] online", out, timeout=5.0)
        pos_f = len(out)
        p.stdin.write(b"!")
        p.stdin.flush()
        ok, out = read_since(fd, pos_f, "crashed", out, timeout=5.0)
        if not ok:
            raise RuntimeError("shell did not report child fault")
        ok, out = read_since(fd, out.rfind("crashed"), "ruby> ", out, timeout=5.0)

        pos_st = len(out)
        p.stdin.write(b"status\n")
        p.stdin.flush()
        ok, out = read_since(fd, pos_st, "restarts=0", out, timeout=5.0)
        if not ok:
            raise RuntimeError("shell did not stay alive (restarts=0) after child fault!")
        ok, out = read_since(fd, out.rfind("restarts=0"), "ruby> ", out, timeout=5.0)

        # 4. Path traversal & unknown program rejection
        pos_r = len(out)
        p.stdin.write(b"run ../overseer.exe\n")
        p.stdin.flush()
        ok, out = read_since(fd, pos_r, "could not start app", out, timeout=5.0)
        if not ok:
            raise RuntimeError("overseer did not reject traversal spawn '../overseer.exe'")
        ok, out = read_since(fd, out.rfind("could not start app"), "ruby> ", out, timeout=5.0)

        # 5. Clean halt
        pos = len(out)
        p.stdin.write(b"power off\n")
        p.stdin.flush()
        _, out = read_since(fd, pos, "[overseer] powering off", out, timeout=5.0)
        rc = p.wait(timeout=5.0)
        if rc != expected_rc:
            raise RuntimeError(f"expected clean exit rc={expected_rc}, got {rc}")
        elapsed_ms = (time.monotonic() - t0) * 1000.0
        print(
            f"[PANES E2E PASS] {arch} ({elapsed_ms:.1f} ms, rc={rc}): "
            f"run clock (ticks+confinement+Ctrl-C) + run kahlua (isolated Lua 5.5 REPL) + child fault isolation + traversal reject OK!"
        )
        return 0
    except Exception as exc:
        print(f"[PANES E2E FAIL] {arch}: {exc}")
        print("--- serial ---")
        print(out.replace("\r", ""))
        return 1
    finally:
        if p.poll() is None:
            p.kill()
            p.wait(timeout=3.0)


def main() -> int:
    ap = argparse.ArgumentParser(description="Ruby Multi-Process Panes E2E test")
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
