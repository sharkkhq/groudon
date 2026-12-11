#!/usr/bin/env python3
"""Wave H2-B Standalone Bare-Metal Intel igb / igc PCIe Microdriver & Live-Swap E2E Suite.

Builds and verifies the dual-arch userspace bare-metal Intel igb/igc NIC microdriver
(`user/drivers/igb/igb.asm` -> `igb.exe`) plus the PID-1 `user/tests/igb_probe.asm`
supervisor in an isolated scratch directory (never mutating workspace `build/`), and proves:

  1. Machine-checked `--no-simd --contracts` proofs on both `sysv_x64` and `aapcs64` (0 findings).
  2. Strict W^X `EXE1` PIC validation (`gcheck exe`) and `sapphire inspect` (`DEP0`, `DBG0.build_id`,
     zero `SEG_RWX`) across both architectures.
  3. Live bare-metal Ring-3/EL0 QEMU 11.1.4 execution (`-netdev user,id=i0 -device igb,netdev=i0,mac=52:54:00:12:34:56`)
     on BOTH `x86_64` (MSI-X) and `aarch64` (GICv3 SPI INTx):
     - Raw PCIe `8086:10C9` (Intel 82576) discovery & exclusive claim,
     - `igb.exe` exact hardware MAC (`52:54:00:12:34:56`) & `link_up == 1`,
     - Real Ethernet ARP Request TX & real ARP Reply RX from QEMU SLIRP gateway (`10.0.2.2`)
       over 16-byte Advanced TX/RX Descriptors (plus pre-commit `HO_OP_RESUME_LOCAL` rollback),
     - Live `RHO1` baton-pass hot-swap `igb.exe v1 -> v2` + post-swap INFO (`epoch == 1`) &
       ARP TX/RX round-trip proving clean hardware handover and zero `ERR_PEER_CLOSED`!
"""

from __future__ import annotations

import argparse
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tools" / "ci"))
from host_env import find_kyogre, qemu_accel_cpu_flags, qemu_cmd, temp_dir  # noqa: E402

IGB_SRC = "user/drivers/igb/igb.asm"
PROBE_SRC = "user/tests/igb_probe.asm"

BUILD_ID_RE = re.compile(r"^DBG0\.build_id:\s+([0-9a-f]{64})$", re.MULTILINE)
SUMMARY_RE = re.compile(r"# check summary:\s+(\d+) proven,\s+(\d+) violated,\s+(\d+) unproven,\s+(\d+) findings")


def run_checked(cmd: list[str], label: str, cwd: Path = ROOT, timeout: float = 120.0) -> subprocess.CompletedProcess:
    proc = subprocess.run(cmd, cwd=str(cwd), capture_output=True, text=True, timeout=timeout)
    if proc.returncode != 0:
        raise RuntimeError(
            f"{label} failed (rc={proc.returncode}): {' '.join(cmd)}\n"
            f"--- stdout ---\n{proc.stdout}\n--- stderr ---\n{proc.stderr}"
        )
    return proc


def run_arch_suite(arch: str, work_dir: Path, sapphire: Path) -> None:
    t0 = time.monotonic()
    arch_dir = work_dir / arch
    arch_dir.mkdir(parents=True, exist_ok=True)

    target = "sysv_x64" if arch == "x86_64" else "aapcs64"
    bin_sub = "x64" if arch == "x86_64" else "arm64"
    kernel_img = ROOT / "build" / ("ruby-pvh.elf" if arch == "x86_64" else "Image")
    pack_tool = ROOT / "build" / "pack-tool"
    gcheck_tool = ROOT / "build" / "gcheck"

    for req in (kernel_img, pack_tool, gcheck_tool):
        if not req.is_file():
            raise FileNotFoundError(f"Missing required build artifact for {arch}: {req}")

    # 1. Contract-prove, build, gcheck, and inspect igb.exe
    chk = run_checked(
        [str(sapphire), "check", "--emit", "exe", "--no-simd", "--contracts", "--target", target, "-I", ".", IGB_SRC],
        f"contract check {IGB_SRC} ({arch})",
    )
    m_sum = SUMMARY_RE.search(chk.stdout)
    if not m_sum or int(m_sum.group(2)) != 0 or int(m_sum.group(3)) != 0 or int(m_sum.group(4)) != 0:
        raise RuntimeError(f"[{arch}] unexpected contract check summary for {IGB_SRC}:\n{chk.stdout}")
    proven_count = int(m_sum.group(1))

    igb_exe = arch_dir / "igb.exe"
    run_checked(
        [
            str(sapphire), "build", "--emit", "exe", "--target", target,
            "--prune", "-I", ".", "-o", str(igb_exe), IGB_SRC,
        ],
        f"build igb.exe ({arch})",
    )
    run_checked(
        [str(gcheck_tool), "exe", "--arch", arch, "--kind", "user", str(igb_exe)],
        f"gcheck igb.exe ({arch})",
    )

    insp = run_checked([str(sapphire), "inspect", str(igb_exe)], f"sapphire inspect igb.exe ({arch})").stdout
    expected_hdr = f"EXE1 arch={arch} kind=user flags=pic"
    if expected_hdr not in insp:
        raise RuntimeError(f"[{arch}] igb.exe inspect missing {expected_hdr!r}:\n{insp}")
    if "DEP0:" not in insp or "driver.asm" not in insp:
        raise RuntimeError(f"[{arch}] igb.exe inspect missing DEP0 / driver.asm:\n{insp}")
    if "SEG_RWX" in insp:
        raise RuntimeError(f"[{arch}] igb.exe has forbidden RWX segment:\n{insp}")

    m_bid = BUILD_ID_RE.search(insp)
    if not m_bid:
        raise RuntimeError(f"[{arch}] igb.exe missing DBG0.build_id:\n{insp}")
    build_id = m_bid.group(1)

    # 2. Build PID-1 igb_probe.exe (loaded as overseer.exe in isolated initrd)
    probe_exe = arch_dir / "igb_probe.exe"
    run_checked(
        [
            str(sapphire), "build", "--emit", "exe", "--target", target,
            "--prune", "-I", ".", "-o", str(probe_exe), PROBE_SRC,
        ],
        f"build igb_probe.exe ({arch})",
    )
    run_checked(
        [str(gcheck_tool), "exe", "--arch", arch, "--kind", "user", str(probe_exe)],
        f"gcheck igb_probe.exe ({arch})",
    )

    # 3. Pack isolated GRD1 initrd
    initrd_img = arch_dir / f"initrd-igb-{bin_sub}.img"
    run_checked(
        [
            str(pack_tool), "initrd", "-o", str(initrd_img),
            f"overseer.exe={probe_exe}",
            f"igb.exe={igb_exe}",
        ],
        f"pack igb E2E initrd ({arch})",
    )

    # 4. Boot REAL Ruby kernel + QEMU 11.1.4 Intel 82576 (-device igb) + SLIRP!
    if arch == "x86_64":
        cmd = qemu_cmd("x86_64") + [
            "-M", "q35",
            *qemu_accel_cpu_flags("x86_64"),
            "-smp", "4",
            "-m", "1024M",
            "-kernel", str(kernel_img),
            "-initrd", str(initrd_img),
            "-netdev", "user,id=i0",
            "-device", "igb,netdev=i0,mac=52:54:00:12:34:56",
            "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
            "-serial", "stdio",
            "-display", "none",
            "-no-reboot",
        ]
    else:
        cmd = qemu_cmd("aarch64") + [
            "-M", "virt,gic-version=3",
            *qemu_accel_cpu_flags("aarch64"),
            "-smp", "4",
            "-m", "1024M",
            "-kernel", str(kernel_img),
            "-initrd", str(initrd_img),
            "-netdev", "user,id=i0",
            "-device", "igb,netdev=i0,mac=52:54:00:12:34:56",
            "-serial", "stdio",
            "-display", "none",
            "-no-reboot",
        ]

    print(f"[IGB-E2E {arch}] booting QEMU (real Ruby kernel + Intel 82576 igb + SLIRP ARP + RHO1 hot-swap)...")
    try:
        proc = subprocess.run(cmd, cwd=str(ROOT), capture_output=True, text=True, timeout=60.0)
    except subprocess.TimeoutExpired as exc:
        out = exc.stdout.decode("utf-8", errors="replace") if isinstance(exc.stdout, bytes) else (exc.stdout or "")
        raise RuntimeError(f"QEMU ({arch}) timed out after 60s!\n--- serial ---\n{out}")

    serial = proc.stdout.replace("\r", "")
    if proc.returncode != 0:
        raise RuntimeError(
            f"QEMU ({arch}) exited with rc={proc.returncode} (expected 0)\n"
            f"--- serial ---\n{serial}\n--- stderr ---\n{proc.stderr}"
        )

    for forbidden in ("[IGB-E2E] FAIL", "ERR_PEER_CLOSED", "KERNEL PANIC", "PANIC:"):
        if forbidden in serial:
            raise RuntimeError(f"QEMU ({arch}) output contained forbidden marker {forbidden!r}!\n--- serial ---\n{serial}")

    required_beacons = [
        "[IGB-E2E] PID-1 Intel igb/igc bare-metal E2E probe starting",
        "[IGB-E2E] PASS 1/4 pci_8086_10c9_discovered",
        "[IGB-E2E] PASS 2/4 igb_v1_mac_and_link_up",
        "[IGB-E2E] PASS 3/4 igb_v1_arp_tx_rx_gateway_10_0_2_2",
        "[IGB-E2E] PASS 4/4 igb_rho1_hotswap_v1_to_v2_arp_tx_rx",
        "[IGB-E2E] ALL 4 INTEL IGB E2E SCENARIOS PASSED!",
        "[IGB-E2E] powering off cleanly",
    ]
    for beacon in required_beacons:
        if beacon not in serial:
            raise RuntimeError(f"QEMU ({arch}) missing required beacon {beacon!r}!\n--- serial ---\n{serial}")

    elapsed = time.monotonic() - t0
    sz = igb_exe.stat().st_size
    print(f"[IGB-E2E {arch} PASS] All 4 Intel igb E2E scenarios + gcheck/inspect PASSED in {elapsed:.2f}s!")
    for line in serial.splitlines():
        if line.startswith("[IGB-E2E]"):
            print(f"  {line}")
    print(f"  igb.exe        : {sz:6d} B | {proven_count} contracts proven | build_id={build_id[:16]}...")


def main() -> int:
    ap = argparse.ArgumentParser(description="Wave H2-B Intel igb / igc Microdriver & RHO1 Live-Swap E2E Suite")
    ap.add_argument("--arch", choices=("x86_64", "aarch64", "both"), default="both")
    ap.add_argument("--build-dir", type=Path, default=None, help="Isolated scratch directory (never mutates workspace build/)")
    args = ap.parse_args()

    sapphire = find_kyogre()
    arches: list[str] = []
    if args.arch in ("x86_64", "both"):
        arches.append("x86_64")
    if args.arch in ("aarch64", "both"):
        if shutil.which(qemu_cmd("aarch64")[0]) and (ROOT / "build" / "Image").is_file():
            arches.append("aarch64")
        elif args.arch == "aarch64":
            raise FileNotFoundError("qemu-system-aarch64 or build/Image not available")
        else:
            print("[IGB-E2E] skipping aarch64 (qemu-system-aarch64 or build/Image not found)")

    if args.build_dir is not None:
        args.build_dir.mkdir(parents=True, exist_ok=True)
        for arch in arches:
            run_arch_suite(arch, args.build_dir, sapphire)
    else:
        with temp_dir(prefix="ruby_igb_e2e_") as td:
            for arch in arches:
                run_arch_suite(arch, Path(td), sapphire)

    print("[WAVE H2-B IGB E2E] ALL REQUESTED ARCHITECTURES PASSED!")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
