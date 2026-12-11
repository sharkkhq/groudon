#!/usr/bin/env python3
"""Wave C Standalone Bare-Metal Assembly PCIe Microdriver & Fault-Injection E2E Suite.

Builds and verifies all three dual-arch userspace microdrivers (`virtio-rng.exe`,
`virtio-blk.exe`, `virtio-net.exe`) plus the PID-1 `driver_swap_probe.asm` supervisor
in an isolated scratch directory (never mutating workspace `build/`), and proves:

  1. Machine-checked `--no-simd --contracts` proofs on both `sysv_x64` and `aapcs64`.
  2. Strict W^X `EXE1` PIC validation (`gcheck gex`) and independent `DEP0` + `DBG0.build_id`
     inspection (`sapphire inspect`) across all 6 driver binaries (`x64` & `arm64`).
  3. Live bare-metal Ring-3/EL0 QEMU execution on BOTH `x86_64` and `aarch64`:
     - Real VirtIO-Rng (`1af4:1044`) hardware entropy via `RNG1`
     - Real VirtIO-Blk (`1af4:1042`) capacity, LBA 1 write, flush, readback, and host-side disk verification
     - Real VirtIO-Net (`1af4:1041`) hardware MAC read and TX queue Ethernet/ARP transmit
     - Live on-the-fly `v1 -> v2` baton-pass hot-swap on `virtio-rng` (under queued burst) and `virtio-blk`
     - Mandatory fault injection:
       * FI-A: Pre-commit abort -> `HO_OP_RESUME_LOCAL` -> resumed hardware entropy
       * FI-B: Post-handover probation kill (`SYS_PROC_KILL`) -> `DEV_OP_QUIESCE_RESET` ->
         warm respawn from cached RO `HandoverBlob` on the EXACT SAME escrowed channel with ZERO `ERR_PEER_CLOSED`!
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

DRIVERS: tuple[tuple[str, str], ...] = (
    ("virtio-rng.exe", "user/drivers/virtio_rng/virtio_rng.asm"),
    ("virtio-blk.exe", "user/drivers/virtio_blk/virtio_blk.asm"),
    ("virtio-net.exe", "user/drivers/virtio_net/virtio_net.asm"),
)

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


def run_arch_suite(arch: str, work_dir: Path, kyogre: Path) -> None:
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

    built_drivers: dict[str, Path] = {}
    build_ids: dict[str, str] = {}
    contract_counts: dict[str, int] = {}

    # 1. Contract-prove, build, gcheck, and sapphire-inspect all 3 microdrivers
    for exe_name, src_rel in DRIVERS:
        chk = run_checked(
            [str(kyogre), "check", "--emit", "exe", "--no-simd", "--contracts", "--target", target, "-I", ".", src_rel],
            f"contract check {src_rel} ({arch})",
        )
        m_sum = SUMMARY_RE.search(chk.stdout)
        if not m_sum or int(m_sum.group(2)) != 0 or int(m_sum.group(3)) != 0 or int(m_sum.group(4)) != 0:
            raise RuntimeError(f"[{arch}] unexpected contract check summary for {src_rel}:\n{chk.stdout}")
        contract_counts[exe_name] = int(m_sum.group(1))

        out_exe = arch_dir / exe_name
        run_checked(
            [
                str(kyogre), "build", "--emit", "exe", "--target", target,
                "--prune", "-I", ".", "-o", str(out_exe), src_rel,
            ],
            f"build {exe_name} ({arch})",
        )
        run_checked(
            [str(gcheck_tool), "exe", "--arch", arch, "--kind", "user", str(out_exe)],
            f"gcheck {exe_name} ({arch})",
        )

        insp = run_checked([str(kyogre), "inspect", str(out_exe)], f"sapphire inspect {exe_name} ({arch})").stdout
        expected_hdr = f"EXE1 arch={arch} kind=user flags=pic"
        if expected_hdr not in insp:
            raise RuntimeError(f"[{arch}] {exe_name} inspect missing {expected_hdr!r}:\n{insp}")
        if "DEP0:" not in insp or "driver.asm" not in insp:
            raise RuntimeError(f"[{arch}] {exe_name} inspect missing DEP0 / driver.asm:\n{insp}")
        if "SEG_RWX" in insp:
            raise RuntimeError(f"[{arch}] {exe_name} has forbidden RWX segment:\n{insp}")

        m_bid = BUILD_ID_RE.search(insp)
        if not m_bid:
            raise RuntimeError(f"[{arch}] {exe_name} missing DBG0.build_id:\n{insp}")
        build_ids[exe_name] = m_bid.group(1)
        built_drivers[exe_name] = out_exe

    # Prove all 3 drivers have independent build IDs
    if len(set(build_ids.values())) != len(DRIVERS):
        raise RuntimeError(f"[{arch}] driver build IDs are not distinct: {build_ids}")

    # 2. Build PID-1 driver_swap_probe.exe (loaded as overseer.exe in isolated initrd)
    probe_exe = arch_dir / "driver_swap_probe.exe"
    run_checked(
        [
            str(kyogre), "build", "--emit", "exe", "--target", target,
            "--prune", "-I", ".", "-o", str(probe_exe), "user/tests/driver_swap_probe.asm",
        ],
        f"build driver_swap_probe.exe ({arch})",
    )
    run_checked(
        [str(gcheck_tool), "exe", "--arch", arch, "--kind", "user", str(probe_exe)],
        f"gcheck driver_swap_probe.exe ({arch})",
    )

    # 3. Pack isolated GRD1 initrd & create 4 MiB raw disk image for VirtIO-Blk persistence test
    initrd_img = arch_dir / f"initrd-drv-{bin_sub}.img"
    run_checked(
        [
            str(pack_tool), "initrd", "-o", str(initrd_img),
            f"overseer.exe={probe_exe}",
            f"virtio-rng.exe={built_drivers['virtio-rng.exe']}",
            f"virtio-blk.exe={built_drivers['virtio-blk.exe']}",
            f"virtio-net.exe={built_drivers['virtio-net.exe']}",
        ],
        f"pack driver test initrd ({arch})",
    )

    disk_img = arch_dir / f"test_blk_{bin_sub}.img"
    with disk_img.open("wb") as f:
        f.truncate(4 * 1024 * 1024)

    # 4. Boot REAL Ruby kernel + VirtIO-Rng + VirtIO-Blk + VirtIO-Net in QEMU!
    if arch == "x86_64":
        cmd = qemu_cmd("x86_64") + [
            "-M", "q35",
            "-cpu", "qemu64,+smep,+smap,+nx",
            "-smp", "4",
            "-m", "1024M",
            "-kernel", str(kernel_img),
            "-initrd", str(initrd_img),
            "-device", "virtio-rng-pci,disable-legacy=on",
            "-drive", f"if=none,id=blk0,format=raw,file={disk_img},cache=writeback",
            "-device", "virtio-blk-pci,drive=blk0,disable-legacy=on",
            "-netdev", "user,id=n0",
            "-device", "virtio-net-pci,netdev=n0,disable-legacy=on,mac=52:54:00:5c:c0:01",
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
            "-device", "virtio-rng-pci,disable-legacy=on",
            "-drive", f"if=none,id=blk0,format=raw,file={disk_img},cache=writeback",
            "-device", "virtio-blk-pci,drive=blk0,disable-legacy=on",
            "-netdev", "user,id=n0",
            "-device", "virtio-net-pci,netdev=n0,disable-legacy=on,mac=52:54:00:5c:c0:02",
            "-serial", "stdio",
            "-display", "none",
            "-no-reboot",
        ]

    print(f"[DRV-E2E {arch}] booting QEMU (real Ruby kernel + VirtIO-Rng/Blk/Net microdrivers)...")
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

    for forbidden in ("[DRV-E2E] FAIL", "ERR_PEER_CLOSED", "KERNEL PANIC", "PANIC:"):
        if forbidden in serial:
            raise RuntimeError(f"QEMU ({arch}) output contained forbidden marker {forbidden!r}!\n--- serial ---\n{serial}")

    required_beacons = [
        "[DRV-E2E] PID-1 Wave C microdriver E2E probe starting",
        "[DRV-E2E] discovered raw PCIe VirtIO-Rng + VirtIO-Blk + VirtIO-Net",
        "[DRV-E2E] PASS 1/5 virtio_rng_hw_entropy",
        "[DRV-E2E] PASS 2/5 virtio_blk_hw_rw_flush",
        "[DRV-E2E] PASS 3/5 virtio_net_hw_mac_and_tx",
        "[DRV-E2E] PASS 4/5 live_hot_swap_rng_burst_and_blk_persist",
        "[DRV-E2E] PASS 5/5 fault_injection_precommit_rollback_and_probation_kill_recovery",
        "[DRV-E2E] ALL 5 WAVE-C MICRODRIVER E2E SCENARIOS PASSED!",
        "[DRV-E2E] powering off cleanly",
    ]
    for beacon in required_beacons:
        if beacon not in serial:
            raise RuntimeError(f"QEMU ({arch}) missing required beacon {beacon!r}!\n--- serial ---\n{serial}")

    # 5. Independent host-side verification of VirtIO-Blk LBA 1 sector write!
    expected_sector = bytes(((i * 13) ^ 0xA5) & 0xFF for i in range(512))
    with disk_img.open("rb") as f:
        f.seek(512)
        actual_sector = f.read(512)
    if actual_sector != expected_sector:
        raise RuntimeError(
            f"[{arch}] host-side LBA 1 disk verification mismatch! "
            f"first 16 actual={actual_sector[:16].hex()} expected={expected_sector[:16].hex()}"
        )

    elapsed = time.monotonic() - t0
    print(f"[DRV-E2E {arch} PASS] All 5 Wave-C scenarios + host LBA1 verify + gcheck/inspect PASSED in {elapsed:.2f}s!")
    for line in serial.splitlines():
        if line.startswith("[DRV-E2E]"):
            print(f"  {line}")
    for exe_name, _ in DRIVERS:
        sz = built_drivers[exe_name].stat().st_size
        print(
            f"  {exe_name:15s}: {sz:6d} B | {contract_counts[exe_name]} contracts proven | "
            f"build_id={build_ids[exe_name][:16]}..."
        )


def main() -> int:
    ap = argparse.ArgumentParser(description="Wave C Userspace PCIe Microdriver & Fault-Injection E2E Suite")
    ap.add_argument("--arch", choices=("x86_64", "aarch64", "both"), default="both")
    ap.add_argument("--build-dir", type=Path, default=None, help="Isolated scratch directory (never mutates workspace build/)")
    args = ap.parse_args()

    kyogre = find_kyogre()
    arches: list[str] = []
    if args.arch in ("x86_64", "both"):
        arches.append("x86_64")
    if args.arch in ("aarch64", "both"):
        if shutil.which(qemu_cmd("aarch64")[0]) and (ROOT / "build" / "Image").is_file():
            arches.append("aarch64")
        elif args.arch == "aarch64":
            raise FileNotFoundError("qemu-system-aarch64 or build/Image not available")
        else:
            print("[DRV-E2E] skipping aarch64 (qemu-system-aarch64 or build/Image not found)")

    if args.build_dir is not None:
        args.build_dir.mkdir(parents=True, exist_ok=True)
        for arch in arches:
            run_arch_suite(arch, args.build_dir, kyogre)
    else:
        with temp_dir(prefix="ruby_wavec_") as td:
            for arch in arches:
                run_arch_suite(arch, Path(td), kyogre)

    print("[WAVE C E2E] ALL REQUESTED ARCHITECTURES PASSED!")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
