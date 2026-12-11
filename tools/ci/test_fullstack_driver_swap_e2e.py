#!/usr/bin/env python3
"""Wave D3C Full-Stack Bare-Metal Driver Swap & Probation Crash Recovery E2E Suite.

Proves live on-the-fly hardware driver replacement (`nvme.exe` & `e1000e.exe`) and
post-handover probation crash recovery directly underneath live production
`storage.exe` (GeodeFS) and `network.exe` (TCP/IP) on BOTH `x86_64` and `aarch64`:

  1. Machine-checked `--no-simd --contracts` proof & `gcheck gex` validation of
     `user/tests/fullstack_driver_swap_probe.asm` (built into an isolated scratch dir,
     never mutating workspace `build/`).
  2. Packs a fresh 16 MiB GeodeFS image via `./build/gfs-tool pack` seeded with
     `/Home/before.txt = "before-driver-swap"` and attaches it as a real QEMU `-device nvme`.
  3. Packs a temporary GRD1 initrd pairing `fullstack_driver_swap_probe.exe` (as `overseer.exe`)
     with real production `build/{x64,arm64}/{nvme,e1000e,storage,network}.exe`.
  4. Boots QEMU on BOTH `x86_64` and `aarch64` with real `-device nvme` and
     `-device e1000e,mac=52:54:00:d3:00:01` and verifies all 5 scenarios:
       1/5: Full-stack boot (`storage.exe -> BLK1 -> nvme.exe v1` + `network.exe -> NET1 -> e1000e.exe v1`)
       2/5: Live `nvme.exe v1 -> v2` baton-pass hot-swap underneath continuously mounted `storage.exe`
       3/5: Mandatory probation `SYS_PROC_KILL` of `nvme.exe v2` + `DEV_OP_QUIESCE_RESET` +
            escrowed warm respawn `v3` from cached RO HandoverBlob underneath running `storage.exe`
       4/5: Live `e1000e.exe v1 -> v2` baton-pass hot-swap underneath continuously alive `network.exe`
       5/5: Clean GeodeFS unmount, clean service/driver retirement, and power-off
  5. Host-side post-boot disk verification via `./build/gfs-tool verify` (0 leaks) and
     `./build/gfs-tool cat` verifying exact byte-for-byte persistence of
     `Home/before.txt`, `Home/after_swap.txt`, and `Home/after_crash.txt` on the NVMe image!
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

SUMMARY_RE = re.compile(
    r"# check summary:\s+(\d+) proven,\s+(\d+) violated,\s+(\d+) unproven,\s+(\d+) findings"
)

EXPECTED_FILES: tuple[tuple[str, bytes], ...] = (
    ("Home/before.txt", b"before-driver-swap"),
    ("Home/after_swap.txt", b"written-after-nvme-hotswap"),
    ("Home/after_crash.txt", b"survived-driver-probation-kill"),
)

REQUIRED_BEACONS: tuple[str, ...] = (
    "[FS-DRV] PID-1 Wave D3C full-stack driver-swap E2E probe starting",
    "[FS-DRV] discovered raw PCIe NVMe + Intel e1000e",
    "[FS-DRV] PASS 1/5 fullstack_geodefs_over_nvme_and_netd_over_e1000e",
    "[FS-DRV] PASS 2/5 live_nvme_hotswap_under_mounted_geodefs",
    "[FS-DRV] PASS 3/5 nvme_probation_kill_recovery_under_mounted_geodefs",
    "[FS-DRV] PASS 4/5 live_e1000e_hotswap_under_running_network",
    "[FS-DRV] PASS 5/5 clean_unmount_and_teardown",
    "[FS-DRV] ALL 5 WAVE-D3C FULL-STACK DRIVER-SWAP SCENARIOS PASSED!",
    "[FS-DRV] powering off cleanly",
)


def run_checked(
    cmd: list[str], label: str, cwd: Path = ROOT, timeout: float = 120.0
) -> subprocess.CompletedProcess[str]:
    proc = subprocess.run(cmd, cwd=str(cwd), capture_output=True, text=True, timeout=timeout)
    if proc.returncode != 0:
        raise RuntimeError(
            f"{label} failed (rc={proc.returncode}): {' '.join(cmd)}\n"
            f"--- stdout ---\n{proc.stdout}\n--- stderr ---\n{proc.stderr}"
        )
    return proc


def run_checked_bytes(
    cmd: list[str], label: str, cwd: Path = ROOT, timeout: float = 60.0
) -> subprocess.CompletedProcess[bytes]:
    proc = subprocess.run(cmd, cwd=str(cwd), capture_output=True, timeout=timeout)
    if proc.returncode != 0:
        raise RuntimeError(
            f"{label} failed (rc={proc.returncode}): {' '.join(cmd)}\n"
            f"--- stdout ---\n{proc.stdout.decode('utf-8', errors='replace')}\n"
            f"--- stderr ---\n{proc.stderr.decode('utf-8', errors='replace')}"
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
    gfs_tool = ROOT / "build" / "gfs-tool"

    prod_dir = ROOT / "build" / bin_sub
    prod_bins = {
        name: prod_dir / name
        for name in ("nvme.exe", "e1000e.exe", "storage.exe", "network.exe")
    }

    for req in (kernel_img, pack_tool, gcheck_tool, gfs_tool, *prod_bins.values()):
        if not req.is_file():
            raise FileNotFoundError(f"Missing required build artifact for {arch}: {req}")

    # 1. Machine-checked --no-simd --contracts proof & PIC W^X build of PID-1 probe
    probe_src = "user/tests/fullstack_driver_swap_probe.asm"
    chk = run_checked(
        [str(kyogre), "check", "--emit", "exe", "--no-simd", "--contracts", "--target", target, "-I", ".", probe_src],
        f"contract check {probe_src} ({arch})",
    )
    m_sum = SUMMARY_RE.search(chk.stdout)
    if not m_sum or int(m_sum.group(2)) != 0 or int(m_sum.group(3)) != 0 or int(m_sum.group(4)) != 0:
        raise RuntimeError(f"[{arch}] unexpected contract check summary for {probe_src}:\n{chk.stdout}")
    proven_count = int(m_sum.group(1))

    probe_exe = arch_dir / "fullstack_driver_swap_probe.exe"
    run_checked(
        [
            str(kyogre), "build", "--emit", "exe", "--target", target,
            "--prune", "-I", ".", "-o", str(probe_exe), probe_src,
        ],
        f"build fullstack_driver_swap_probe.exe ({arch})",
    )
    run_checked(
        [str(gcheck_tool), "exe", "--arch", arch, "--kind", "user", str(probe_exe)],
        f"gcheck fullstack_driver_swap_probe.exe ({arch})",
    )

    # 2. Pack isolated GRD1 initrd with real production binaries
    initrd_img = arch_dir / f"initrd-fs-drv-{bin_sub}.img"
    run_checked(
        [
            str(pack_tool), "initrd", "-o", str(initrd_img),
            f"overseer.exe={probe_exe}",
            f"nvme.exe={prod_bins['nvme.exe']}",
            f"e1000e.exe={prod_bins['e1000e.exe']}",
            f"storage.exe={prod_bins['storage.exe']}",
            f"network.exe={prod_bins['network.exe']}",
        ],
        f"pack fullstack driver-swap initrd ({arch})",
    )

    # 3. Pack fresh 16 MiB GeodeFS image seeded with /Home/before.txt = "before-driver-swap"
    seed_before = arch_dir / "seed_before.txt"
    seed_before.write_bytes(b"before-driver-swap")
    nvme_img = arch_dir / f"nvme_geodefs_{bin_sub}.img"
    if nvme_img.exists():
        nvme_img.unlink()

    run_checked(
        [
            str(gfs_tool), "pack", str(nvme_img),
            "--size", "16M",
            "--label", "RubyD3C",
            "--mkdir", "Home",
            "--seed", f"Home/before.txt={seed_before}",
        ],
        f"gfs-tool pack 16M NVMe GeodeFS image ({arch})",
    )

    # 4. Boot REAL Ruby kernel + real QEMU NVMe + Intel e1000e (mac=52:54:00:d3:00:01)
    if arch == "x86_64":
        cmd = qemu_cmd("x86_64") + [
            "-M", "q35",
            "-cpu", "qemu64,+smep,+smap,+nx",
            "-smp", "4",
            "-m", "1024M",
            "-kernel", str(kernel_img),
            "-initrd", str(initrd_img),
            "-drive", f"file={nvme_img},if=none,id=nvme0,format=raw,cache=writeback",
            "-device", "nvme,drive=nvme0,serial=RUBYD3C1",
            "-netdev", "user,id=net0",
            "-device", "e1000e,netdev=net0,mac=52:54:00:d3:00:01",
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
            "-drive", f"file={nvme_img},if=none,id=nvme0,format=raw,cache=writeback",
            "-device", "nvme,drive=nvme0,serial=RUBYD3C1",
            "-netdev", "user,id=net0",
            "-device", "e1000e,netdev=net0,mac=52:54:00:d3:00:01",
            "-serial", "stdio",
            "-display", "none",
            "-no-reboot",
        ]

    print(
        f"[FS-DRV {arch}] booting QEMU (real Ruby kernel + GeodeFS/storage.exe->nvme.exe + "
        f"TCP/IP/network.exe->e1000e.exe)..."
    )
    t_qemu = time.monotonic()
    try:
        proc = subprocess.run(cmd, cwd=str(ROOT), capture_output=True, text=True, timeout=90.0)
    except subprocess.TimeoutExpired as exc:
        out = exc.stdout.decode("utf-8", errors="replace") if isinstance(exc.stdout, bytes) else (exc.stdout or "")
        raise RuntimeError(f"QEMU ({arch}) timed out after 90s!\n--- serial ---\n{out}")
    qemu_elapsed = time.monotonic() - t_qemu

    serial = proc.stdout.replace("\r", "")
    if proc.returncode != 0:
        raise RuntimeError(
            f"QEMU ({arch}) exited with rc={proc.returncode} (expected 0)\n"
            f"--- serial ---\n{serial}\n--- stderr ---\n{proc.stderr}"
        )

    for forbidden in ("[FS-DRV] FAIL", "ERR_PEER_CLOSED", "KERNEL PANIC", "PANIC:"):
        if forbidden in serial:
            raise RuntimeError(
                f"QEMU ({arch}) output contained forbidden marker {forbidden!r}!\n--- serial ---\n{serial}"
            )

    for beacon in REQUIRED_BEACONS:
        if beacon not in serial:
            raise RuntimeError(
                f"QEMU ({arch}) missing required beacon {beacon!r}!\n--- serial ---\n{serial}"
            )

    # 5. Independent host-side GeodeFS integrity & byte-for-byte persistence checks on NVMe disk image
    verify_res = run_checked(
        [str(gfs_tool), "verify", str(nvme_img)],
        f"gfs-tool verify {nvme_img.name} ({arch})",
    )
    verify_out = (verify_res.stdout + verify_res.stderr).strip()
    if "VERIFY OK" not in verify_out:
        raise RuntimeError(f"[{arch}] gfs-tool verify did not report VERIFY OK:\n{verify_out}")

    cat_outputs: list[tuple[str, str]] = []
    for rel_path, expected_bytes in EXPECTED_FILES:
        cat_res = run_checked_bytes(
            [str(gfs_tool), "cat", str(nvme_img), rel_path],
            f"gfs-tool cat {rel_path} ({arch})",
        )
        if cat_res.stdout != expected_bytes:
            raise RuntimeError(
                f"[{arch}] host-side gfs-tool cat {rel_path} mismatch!\n"
                f"  expected ({len(expected_bytes)} B): {expected_bytes!r}\n"
                f"  actual   ({len(cat_res.stdout)} B): {cat_res.stdout!r}"
            )
        cat_outputs.append((rel_path, cat_res.stdout.decode("utf-8")))

    elapsed = time.monotonic() - t0
    print(
        f"[FS-DRV {arch} PASS] All 5 Wave-D3C full-stack driver-swap scenarios + "
        f"host gfs-tool verify/cat PASSED in {elapsed:.2f}s (QEMU {qemu_elapsed:.2f}s, "
        f"{proven_count} contracts proven)!"
    )
    for line in serial.splitlines():
        if line.startswith("[FS-DRV]"):
            print(f"  {line}")
    print(f"  [host gfs-tool verify] {verify_out}")
    for rel_path, content in cat_outputs:
        print(f"  [host gfs-tool cat {rel_path}] {content!r}")


def main() -> int:
    ap = argparse.ArgumentParser(
        description="Wave D3C Full-Stack Bare-Metal Driver Swap & Probation Recovery E2E Suite"
    )
    ap.add_argument("--arch", choices=("x86_64", "aarch64", "both"), default="both")
    ap.add_argument(
        "--build-dir",
        type=Path,
        default=None,
        help="Isolated scratch directory (never mutates workspace build/)",
    )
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
            print("[FS-DRV] skipping aarch64 (qemu-system-aarch64 or build/Image not found)")

    if args.build_dir is not None:
        args.build_dir.mkdir(parents=True, exist_ok=True)
        for arch in arches:
            run_arch_suite(arch, args.build_dir, kyogre)
    else:
        with temp_dir(prefix="ruby_waved3c_") as td:
            for arch in arches:
                run_arch_suite(arch, Path(td), kyogre)

    print("[WAVE D3C E2E] ALL REQUESTED ARCHITECTURES PASSED!")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
