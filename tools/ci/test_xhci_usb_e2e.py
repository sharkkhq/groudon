#!/usr/bin/env python3
"""Wave H3 Standalone Bare-Metal xHCI USB 3.x/2.0 & RHO1 Live-Swap E2E Suite.

Builds and verifies the dual-arch userspace bare-metal xHCI USB 3.x/2.0 microdriver
(`user/drivers/xhci/xhci.asm` -> `xhci.exe`) using Sapphire's freestanding
`std/usb/xhci.asm`, `std/usb/desc.asm`, and `std/usb/hid.asm`, plus the PID-1
`user/tests/xhci_usb_probe.asm` supervisor in an isolated scratch directory
(never mutating workspace `build/`), and proves:

  1. Machine-checked `--no-simd --contracts` proofs on both `sysv_x64` and `aapcs64` (0 findings).
  2. Strict W^X `EXE1` PIC validation (`gcheck exe`) and `sapphire inspect` (`DEP0`, `DBG0.build_id`,
     zero `SEG_RWX`) across both architectures.
  3. Live bare-metal Ring-3/EL0 QEMU 11.1.4 execution on BOTH `x86_64` and `aarch64` HVF with:
     `-device qemu-xhci -device usb-kbd -device usb-mouse -device usb-tablet
      -drive if=none,id=usb0,format=raw,file=<seeded_disk> -device usb-storage,drive=usb0`:
     - Raw PCIe xHCI (`0x0c0330`) discovery & exclusive `DEV_OP_PCI_CLAIM_RAW` (Wave H1 detach),
     - `OP_INFO` + `OP_PING_CMD` (NO-OP Command TRB + Event Ring `ERDP|EHB`),
     - `OP_ENUMERATE`: discovers ALL 4 real USB devices (`usb-kbd`, `usb-mouse`, `usb-tablet`,
       `usb-storage`), parses real HID Report Descriptors via `std/usb/hid.asm`
       (`hid_count >= 3`, `total_hid_fields > 0`, keyboard + mouse + tablet classified),
       and probes `usb-storage` (`msc_count >= 1`, `msc_blocks > 0`, `block_bytes == 512`),
     - `OP_MSC_READ(LBA=0)`: reads sector 0 over real USB Bulk-Only Transport (`CBW` -> `Data` -> `CSW`)
       and verifies byte-for-byte match against seeded `"RUBY-USB-MSC-BOT-OK!"` + 512B pattern,
     - Live `RHO1` baton-pass hot-swap `xhci.exe v1 -> v2` + post-swap `OP_PING_CMD` (`gen == 1`)
       & `OP_MSC_READ(LBA=0)` exact 512B match with ZERO `ERR_PEER_CLOSED`!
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

XHCI_SRC = "user/drivers/xhci/xhci.asm"
PROBE_SRC = "user/tests/xhci_usb_probe.asm"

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


def make_seeded_usb_disk(path: Path) -> None:
    sig = b"RUBY-USB-MSC-BOT-OK!"
    assert len(sig) == 20
    tail = bytes(((i * 13) ^ 0xA5) & 0xFF for i in range(20, 512))
    lba0 = sig + tail
    assert len(lba0) == 512
    with path.open("wb") as f:
        f.write(lba0)
        f.truncate(1024 * 1024)  # 1 MiB (2048 x 512B sectors)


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

    # 1. Contract-prove, build, gcheck, and inspect xhci.exe
    chk = run_checked(
        [str(sapphire), "check", "--emit", "exe", "--no-simd", "--contracts", "--target", target, "-I", ".", XHCI_SRC],
        f"contract check {XHCI_SRC} ({arch})",
    )
    m_sum = SUMMARY_RE.search(chk.stdout)
    if not m_sum or int(m_sum.group(2)) != 0 or int(m_sum.group(3)) != 0 or int(m_sum.group(4)) != 0:
        raise RuntimeError(f"[{arch}] unexpected contract check summary for {XHCI_SRC}:\n{chk.stdout}")
    proven_count = int(m_sum.group(1))

    xhci_exe = arch_dir / "xhci.exe"
    run_checked(
        [
            str(sapphire), "build", "--emit", "exe", "--target", target,
            "--prune", "-I", ".", "-o", str(xhci_exe), XHCI_SRC,
        ],
        f"build xhci.exe ({arch})",
    )
    run_checked(
        [str(gcheck_tool), "exe", "--arch", arch, "--kind", "user", str(xhci_exe)],
        f"gcheck xhci.exe ({arch})",
    )

    insp = run_checked([str(sapphire), "inspect", str(xhci_exe)], f"sapphire inspect xhci.exe ({arch})").stdout
    expected_hdr = f"EXE1 arch={arch} kind=user flags=pic"
    if expected_hdr not in insp:
        raise RuntimeError(f"[{arch}] xhci.exe inspect missing {expected_hdr!r}:\n{insp}")
    for dep_tok in ("DEP0:", "driver.asm", "usb/xhci.asm", "usb/desc.asm", "usb/hid.asm"):
        if dep_tok not in insp:
            raise RuntimeError(f"[{arch}] xhci.exe inspect missing {dep_tok!r}:\n{insp}")
    if "SEG_RWX" in insp:
        raise RuntimeError(f"[{arch}] xhci.exe has forbidden RWX segment:\n{insp}")

    m_bid = BUILD_ID_RE.search(insp)
    if not m_bid:
        raise RuntimeError(f"[{arch}] xhci.exe missing DBG0.build_id:\n{insp}")
    build_id = m_bid.group(1)

    # 2. Build PID-1 xhci_usb_probe.exe (loaded as overseer.exe in isolated initrd)
    probe_exe = arch_dir / "xhci_usb_probe.exe"
    run_checked(
        [
            str(sapphire), "build", "--emit", "exe", "--target", target,
            "--prune", "-I", ".", "-o", str(probe_exe), PROBE_SRC,
        ],
        f"build xhci_usb_probe.exe ({arch})",
    )
    run_checked(
        [str(gcheck_tool), "exe", "--arch", arch, "--kind", "user", str(probe_exe)],
        f"gcheck xhci_usb_probe.exe ({arch})",
    )

    # 3. Pack isolated GRD1 initrd & create seeded USB Mass Storage raw disk image
    initrd_img = arch_dir / f"initrd-xhci-{bin_sub}.img"
    run_checked(
        [
            str(pack_tool), "initrd", "-o", str(initrd_img),
            f"overseer.exe={probe_exe}",
            f"xhci.exe={xhci_exe}",
        ],
        f"pack xhci USB E2E initrd ({arch})",
    )

    usb_disk = arch_dir / f"usb_msc_{bin_sub}.img"
    make_seeded_usb_disk(usb_disk)

    # 4. Boot REAL Ruby kernel + QEMU 11.1.4 qemu-xhci + usb-kbd + usb-mouse + usb-tablet + usb-storage!
    usb_devices = [
        "-device", "qemu-xhci",
        "-device", "usb-kbd",
        "-device", "usb-mouse",
        "-device", "usb-tablet",
        "-drive", f"if=none,id=usb0,format=raw,file={usb_disk}",
        "-device", "usb-storage,drive=usb0",
    ]
    if arch == "x86_64":
        cmd = qemu_cmd("x86_64") + [
            "-M", "q35",
            *qemu_accel_cpu_flags("x86_64"),
            "-smp", "4",
            "-m", "1024M",
            "-kernel", str(kernel_img),
            "-initrd", str(initrd_img),
            *usb_devices,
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
            *usb_devices,
            "-serial", "stdio",
            "-display", "none",
            "-no-reboot",
        ]

    print(
        f"[XHCI-E2E {arch}] booting QEMU (real Ruby kernel + qemu-xhci + "
        f"usb-kbd/mouse/tablet/storage + BOT/SCSI + RHO1 hot-swap)..."
    )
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

    for forbidden in ("[XHCI-E2E] FAIL", "ERR_PEER_CLOSED", "KERNEL PANIC", "PANIC:"):
        if forbidden in serial:
            raise RuntimeError(f"QEMU ({arch}) output contained forbidden marker {forbidden!r}!\n--- serial ---\n{serial}")

    required_beacons = [
        "[XHCI-E2E] PID-1 Wave H3 xHCI USB 3.x/2.0 bare-metal E2E probe starting",
        "[XHCI-E2E] PASS 1/5 pci_xhci_discovered_and_claimed",
        "[XHCI-E2E] PASS 2/5 xhci_v1_info_and_noop_ring_trb",
        "[XHCI-E2E] PASS 3/5 xhci_usb_enum_hid_parse_and_msc_probe",
        "[XHCI-E2E] PASS 4/5 xhci_msc_bot_scsi_read_lba0_verified",
        "[XHCI-E2E] PASS 5/5 xhci_rho1_hotswap_v1_to_v2_noop_and_msc_read",
        "[XHCI-E2E] ALL 5 WAVE-H3 XHCI USB E2E SCENARIOS PASSED!",
        "[XHCI-E2E] powering off cleanly",
    ]
    for beacon in required_beacons:
        if beacon not in serial:
            raise RuntimeError(f"QEMU ({arch}) missing required beacon {beacon!r}!\n--- serial ---\n{serial}")

    elapsed = time.monotonic() - t0
    sz = xhci_exe.stat().st_size
    print(f"[XHCI-E2E {arch} PASS] All 5 Wave-H3 xHCI USB E2E scenarios + gcheck/inspect PASSED in {elapsed:.2f}s!")
    for line in serial.splitlines():
        if line.startswith("[XHCI-E2E]"):
            print(f"  {line}")
    print(f"  xhci.exe       : {sz:6d} B | {proven_count} contracts proven | build_id={build_id[:16]}...")


def main() -> int:
    ap = argparse.ArgumentParser(description="Wave H3 Bare-Metal xHCI USB 3.x/2.0 & RHO1 Live-Swap E2E Suite")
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
            print("[XHCI-E2E] skipping aarch64 (qemu-system-aarch64 or build/Image not found)")

    if args.build_dir is not None:
        args.build_dir.mkdir(parents=True, exist_ok=True)
        for arch in arches:
            run_arch_suite(arch, args.build_dir, sapphire)
    else:
        with temp_dir(prefix="ruby_xhci_usb_e2e_") as td:
            for arch in arches:
                run_arch_suite(arch, Path(td), sapphire)

    print("[WAVE H3 XHCI USB E2E] ALL REQUESTED ARCHITECTURES PASSED!")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
