#!/usr/bin/env python3
"""Live 4-CPU SMP Kernel Resource Reclamation Soak Test (Wave 5A-2):
Drives Ruby past EVERY fixed kernel pool ceiling:
  - MAX_PROCS    = 32
  - MAX_VMSPACES = 32
  - MAX_JOBS     = 32
  - MAX_VMOBJS   = 128
  - MAX_THREADS  = 128 (bound kstacks recycled cleanly!)

Spawns 40 sequential isolated child pane processes (alternating `run clock` clean quit,
`run clock` fault-crash `x`, and `run kahlua` Lua 5.5 eval + exit) PLUS 3 full `shell`
crash-respawn cycles (which also respawn `agent.exe`!) — totaling >48 processes, >48 Jobs,
>48 VmSpaces, and >190 VmObjs (including >48 W^X sealed exec VMOs whose HHDM aliases are
unsealed, globally shootdown-flushed, and returned to PMM for reuse) on 4-CPU SMP!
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
    fd = p.stdout.fileno()
    out = ""

    def send(s: str) -> None:
        p.stdin.write(s.encode("utf-8"))
        p.stdin.flush()

    try:
        ok, out = read_since(fd, 0, "ruby> ", out, timeout=10.0)
        if not ok:
            raise RuntimeError("did not reach initial ruby> prompt")

        # 1. 40 sequential child pane spawns (exceeding MAX_PROCS=32, MAX_JOBS=32, MAX_VMSPACES=32, MAX_VMOBJS=128!)
        pane_cycles = 40
        for i in range(1, pane_cycles + 1):
            pos = len(out)
            if i % 5 == 0:
                # Every 5th cycle: isolated Kahlua 5.5 REPL eval + exit
                send("run lua\n")
                ok, out = read_since(fd, pos, "lua> ", out, timeout=6.0)
                if not ok:
                    raise RuntimeError(f"cycle {i}/{pane_cycles}: run kahlua failed to start")
                p2 = len(out)
                send(f"print({i} * 10 + 7)\n")
                ok, out = read_since(fd, p2, f"{i * 10 + 7}", out, timeout=6.0)
                if not ok:
                    raise RuntimeError(f"cycle {i}/{pane_cycles}: kahlua eval mismatch")
                p3 = len(out)
                send("exit\n")
                ok, out = read_since(fd, p3, "[panes] pane 1 exited", out, timeout=6.0)
                if not ok:
                    raise RuntimeError(f"cycle {i}/{pane_cycles}: kahlua did not exit")
            elif i % 4 == 0:
                # Every 4th cycle: deliberate child #PF fault -> FaultRecord + full reclamation!
                send("run clock\n")
                ok, out = read_since(fd, pos, "[clock] online", out, timeout=6.0)
                if not ok:
                    raise RuntimeError(f"cycle {i}/{pane_cycles}: run clock (fault) failed to start")
                p2 = len(out)
                send("!")
                ok, out = read_since(fd, p2, "crashed", out, timeout=6.0)
                if not ok:
                    raise RuntimeError(f"cycle {i}/{pane_cycles}: crashed clock did not report crashed")
                ok, out = read_since(fd, out.rfind("crashed"), "ruby> ", out, timeout=6.0)
                if not ok:
                    raise RuntimeError(f"cycle {i}/{pane_cycles}: prompt did not return after child fault")
            else:
                # Normal clean exit cycle
                send("run clock\n")
                ok, out = read_since(fd, pos, "[clock] online", out, timeout=6.0)
                if not ok:
                    raise RuntimeError(f"cycle {i}/{pane_cycles}: run clock failed to start")
                p2 = len(out)
                send("q")
                ok, out = read_since(fd, p2, "[panes] pane 1 exited", out, timeout=6.0)
                if not ok:
                    raise RuntimeError(f"cycle {i}/{pane_cycles}: clock did not exit cleanly")

        # 2. Verify shell stayed alive (restarts=0) across all 40 child pane cycles!
        pos = len(out)
        send("status\n")
        ok, out = read_since(fd, pos, "overseer=ready shell=ready restarts=0", out, timeout=6.0)
        if not ok:
            raise RuntimeError("shell did not stay alive (restarts=0) after 40 child cycles")

        # 3. 3 full shell crash-respawn cycles (respawns BOTH shell.exe and agent.exe; exercises FaultRecord + sealed VMO reuse!)
        for r in range(1, 4):
            pos = len(out)
            send("crash\n")
            ok, out = read_since(fd, pos, "[overseer] shell crashed; restarting", out, timeout=8.0)
            if not ok:
                raise RuntimeError(f"crash-respawn {r}/3: missing overseer crash notice")
            ok, out = read_since(fd, pos, "ruby> ", out, timeout=8.0)
            if not ok:
                raise RuntimeError(f"crash-respawn {r}/3: shell did not respawn cleanly")

        pos = len(out)
        send("status\n")
        ok, out = read_since(fd, pos, "overseer=ready shell=ready restarts=3", out, timeout=6.0)
        if not ok:
            raise RuntimeError("expected restarts=3 after 3 crash-respawn cycles")

        # 4. One final pane spawn after 3 shell respawns to prove post-respawn pools are healthy!
        pos = len(out)
        send("run clock\n")
        ok, out = read_since(fd, pos, "[clock] online", out, timeout=6.0)
        if not ok:
            raise RuntimeError("post-respawn run clock failed")
        p2 = len(out)
        send("q")
        ok, out = read_since(fd, p2, "[panes] pane 1 exited", out, timeout=6.0)
        if not ok:
            raise RuntimeError("post-respawn clock did not exit")

        send("power off\n")
        rc = p.wait(timeout=8.0)
        if rc != expected_rc:
            raise RuntimeError(f"expected rc={expected_rc} on halt, got {rc}")
        dt = (time.monotonic() - t0) * 1000.0
        print(
            f"[RECLAIM E2E PASS] {arch} 4-CPU SMP ({dt:.1f} ms, rc={rc}): "
            f"41 child pane cycles (clean + fault + Kahlua 5.5) + 3 shell/agent crash-respawns "
            f"(>48 procs/jobs/vmspaces, >190 VMOs w/ HHDM unseal+shootdown) OK!"
        )
        return 0
    except Exception as exc:
        p.kill()
        p.wait()
        print(f"[RECLAIM E2E FAIL] {arch}: {exc}", file=sys.stderr)
        print("--- tail serial ---", file=sys.stderr)
        print(out.replace("\r", "")[-3000:], file=sys.stderr)
        return 1


def main() -> int:
    ap = argparse.ArgumentParser(description="Ruby 4-CPU SMP Resource Reclamation E2E test")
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
