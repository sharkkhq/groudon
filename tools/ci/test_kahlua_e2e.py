#!/usr/bin/env python3
"""Live QEMU End-to-End Test for Kahlua (Lua 5.5 VM) inside Ruby's Multiplexer Shell.
Boots Ruby -> PID 1 overseer -> shell.exe, executes genuine Lua 5.5 scripts at `ruby> `,
including `global` declarations, named varargs `...args`, `table.create`, mux scripting via
host natives (`mux_split`, `mux_count`), and instruction fuel cutoff on infinite loops!
"""

import os
import select
import subprocess
import sys
import time

from host_env import qemu_cmd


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


def main() -> int:
    cmd = qemu_cmd("x86_64") + [
        "-M", "q35",
        "-cpu", "qemu64,+smep,+smap,+nx",
        "-smp", "4",
        "-m", "256M",
        "-kernel", "build/ruby-pvh.elf",
        "-initrd", "build/initrd-x64.img",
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
        ok, out = read_until(fd, "ruby> ", out, timeout=8.0)
        if not ok:
            raise RuntimeError("did not reach initial ruby> prompt")

        # 1. Lua 5.5 global declaration + floor division (-7 // 3 == -3, -7 % 3 == 2)
        p.stdin.write(b"lua global x = 21; print(x * 2, -7 // 3, -7 % 3)\n")
        p.stdin.flush()
        ok, out = read_until(fd, "42\t-3\t2", out, timeout=5.0)
        if not ok:
            raise RuntimeError("Lua 5.5 global + floor div/mod failed")

        # 2. Lua 5.5 named vararg table (...args) + table.create
        p.stdin.write(b"lua local function f(a, ...args) local t = table.create(4); print(args.n, args[1], #t) end; f(0, 77, 88)\n")
        p.stdin.flush()
        ok, out = read_until(fd, "2\t77\t0", out, timeout=5.0)
        if not ok:
            raise RuntimeError("Lua 5.5 named vararg table + table.create failed")

        # 3. Host native bindings scripting the live multiplexer (mux_split + mux_count)!
        p.stdin.write(b"lua split_pane('right'); print('panes=' .. tostring(pane_count()))\n")
        p.stdin.flush()
        ok, out = read_until(fd, "panes=2", out, timeout=5.0)
        if not ok:
            raise RuntimeError("Kahlua host native mux_split/mux_count failed")

        # 4. Instruction fuel cutoff prevents infinite loop from hanging shell!
        p.stdin.write(b"lua while true do end\n")
        p.stdin.flush()
        ok, out = read_until(fd, "[lua] script ran too long and was stopped", out, timeout=5.0)
        if not ok:
            raise RuntimeError("Kahlua fuel limit cutoff did not trigger")

        # 5. Clean shutdown
        p.stdin.write(b"power off\n")
        p.stdin.flush()
        rc = p.wait(timeout=5.0)
        out += p.stdout.read().decode("utf-8", errors="replace")
        elapsed_ms = (time.monotonic() - t0) * 1000.0
        if rc != 33:
            raise RuntimeError(f"expected clean exit rc=33, got rc={rc}")
        print(f"[KAHLUA E2E PASS] x86_64 ({elapsed_ms:.1f} ms, rc={rc}): Lua 5.5 global/varargs/table.create + mux scripting + fuel cutoff OK!")
        for line in out.replace("\r", "").strip().splitlines():
            print(f"  | {line}")
        return 0
    except Exception as exc:
        p.kill()
        p.wait()
        print(f"[KAHLUA E2E FAIL] {exc}\n--- serial ---\n{out}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
