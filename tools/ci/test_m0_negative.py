#!/usr/bin/env python3
"""M0 adversarial negative [BOOT-FAIL] test matrix.
Compiles direct-boot shims with -D BOOT_INJECT_FAULT=1..6 and verifies that
higher-half kmain deterministically emits the exact [BOOT-FAIL] code, never prints
[RUBY] M0 OK, and exits with FAIL status.
"""

import argparse
import shutil
import subprocess
import sys
from pathlib import Path

from host_env import find_kyogre, qemu_cmd

ROOT = Path(__file__).resolve().parents[2]

CASES = [
    (1, "bad_magic", "0x0000000000000002"),
    (2, "bad_version", "0x0000000000000003"),
    (3, "mmap_overlap", "0x0000000000000009"),
    (4, "ram_above_64tib", "0x000000000000000a"),
    (5, "no_discovery_table", "0x000000000000000c"),
    (6, "bad_boot_ptr", "0x0000000000000001"),
]


def run_cmd(cmd: list[str]) -> subprocess.CompletedProcess[str]:
    return subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--kyogre", default=None)
    ap.add_argument("--build-dir", type=Path, default=Path("build"))
    args = ap.parse_args()
    kyogre = args.kyogre or str(find_kyogre())

    arm_cmd = qemu_cmd("aarch64")
    has_qemu_arm64 = shutil.which(arm_cmd[0]) is not None

    for fid, name, code_hex in CASES:
        # 1. Build & run x86_64 PVH fault-injected image
        out_x64 = args.build_dir / f"ruby-pvh-neg{fid}.elf"
        b = run_cmd([
            kyogre, "build", "--target", "sysv_x64", "--emit", "bin",
            "-I", str(args.build_dir), f"-D", f"BOOT_INJECT_FAULT={fid}",
            "-o", str(out_x64), "boot/direct/x86_64_pvh.asm",
        ])
        if b.returncode != 0:
            print(f"[M0-NEG FAIL] x86_64 build {name} failed:\n{b.stderr}", file=sys.stderr)
            return 1

        r = run_cmd([
            sys.executable, "tools/ci/run_qemu.py",
            "--arch", "x86_64",
            "--image", str(out_x64),
            "--expect", f"[BOOT-FAIL] code={code_hex}",
            "--forbid", "[RUBY] M0 OK",
            "--expect-fail",
        ])
        if r.returncode != 0:
            print(f"[M0-NEG FAIL] x86_64 {name} (fault={fid}):\n{r.stdout}\n{r.stderr}", file=sys.stderr)
            return 1
        print(f"[M0-NEG PASS] x86_64 {name:18s} -> [BOOT-FAIL] code={code_hex}")

        # 2. Build (and run if qemu-system-aarch64 installed) aarch64 Image fault-injected variant
        out_a64 = args.build_dir / f"Image-neg{fid}"
        b2 = run_cmd([
            kyogre, "build", "--target", "aapcs64", "--emit", "bin",
            "-I", str(args.build_dir), f"-D", f"BOOT_INJECT_FAULT={fid}",
            "-o", str(out_a64), "boot/direct/aarch64_fdt.asm",
        ])
        if b2.returncode != 0:
            print(f"[M0-NEG FAIL] aarch64 build {name} failed:\n{b2.stderr}", file=sys.stderr)
            return 1

        if has_qemu_arm64:
            r2 = run_cmd([
                sys.executable, "tools/ci/run_qemu.py",
                "--arch", "aarch64",
                "--image", str(out_a64),
                "--expect", f"[BOOT-FAIL] code={code_hex}",
                "--forbid", "[RUBY] M0 OK",
                "--expect-fail",
            ])
            if r2.returncode != 0:
                print(f"[M0-NEG FAIL] aarch64 {name} (fault={fid}):\n{r2.stdout}\n{r2.stderr}", file=sys.stderr)
                return 1
            print(f"[M0-NEG PASS] aarch64 {name:18s} -> [BOOT-FAIL] code={code_hex}")

    if not has_qemu_arm64:
        print("[M0-NEG INFO] aarch64: all 6 fault-injection Images assembled cleanly (QEMU runtime skipped: qemu-system-aarch64 not installed)")
    print(f"[M0-NEG PASS] All {len(CASES)} negative [BOOT-FAIL] cases passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
