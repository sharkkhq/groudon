#!/usr/bin/env python3
"""Wave 5C Live-Update, Escrowed Handover, Fault-Injection & On-System Reassembly E2E Suite.

Boots REAL production Ruby kernel (`ruby-pvh.elf` / `Image`), REAL production `overseer.exe`,
REAL production `storage.exe`, REAL production `network.exe`, REAL `sapphire.exe`, REAL
`signer.exe`, and REAL `update.exe` in QEMU (x86_64 and aarch64 when available) and proves:

  1. Boot-from-GFS `/System/Services/network.exe` + Live `network.exe` baton-pass handover
     under burst queue saturation (zero `ERR_PEER_CLOSED`).
  2. Fault Injection FI-1 & FI-2: Post-handover probation crash on `network.exe` (`fault-kill-net`)
     -> `overseer` catches `SIG_PROC_TERMINATED`, escrowed endpoints survive, automatic rollback
     & recovery (`rollback=1`), seamless reuse of the EXACT SAME client `ChannelEnd`.
  3. Live `storage.exe` baton-pass handover + post-handover probation crash recovery
     (`fault-kill-storage`) -> `/Home/user_notes.txt` readable across both cutover and crash
     on the EXACT SAME client `ChannelEnd` with zero `ERR_PEER_CLOSED`, plus clean `gfs-tool verify`.
  4. Scoped `/System` rollback via real `update.exe rollback <snap>` preserving concurrent
     `/Home/user_work.txt` user writes while reverting `/System/test_pkg.bin` to `"v1"`.
  5. Native on-system reassembly + isolated `signer.exe` signing inside Ruby QEMU via real
     `update.exe` (`status` + `rebuild`) + zero-key `sapphire.exe` sandbox, verified from host
     with `sapphire inspect` (`EXE1` + `DEP0` + `SIG0 local_rebuild`) and `sapphire verify`.
"""

from __future__ import annotations

import argparse
import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tools" / "ci"))
from host_env import find_kyogre, qemu_accel_cpu_flags, qemu_cmd, temp_dir  # noqa: E402

TINY_HELLO_ASM = """\
// tiny_hello.asm — Minimal dual-arch EXE1 source importing std/mem.asm for Wave 5C E2E
import "std/mem.asm" as mem

if_arch x86
    bits 64
end

export _start

region bss, write, nobits, align=16
    scratch: reserve u8[64]
end

region text, exec, align=16
    align 4
    _start:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1
            frame save abi.lr, align 16
                addr @a0, scratch
                a1 = 64
                invoke mem.zero
            end
            ret
        end

    emit mem.text
end
"""

PUBKEY_RE = re.compile(r"\[PROBE\] SIGNER_PUBKEY=([0-9a-f]{64})")


def run_checked(cmd: list[str], label: str, cwd: Path = ROOT, timeout: float = 120.0) -> subprocess.CompletedProcess:
    proc = subprocess.run(cmd, cwd=str(cwd), capture_output=True, text=True, timeout=timeout)
    if proc.returncode != 0:
        raise RuntimeError(
            f"{label} failed (rc={proc.returncode}): {' '.join(cmd)}\n"
            f"--- stdout ---\n{proc.stdout}\n--- stderr ---\n{proc.stderr}"
        )
    return proc


def run_arch_suite(arch: str, work_dir: Path, kyogre: Path, std_dir: Path) -> None:
    t0 = time.monotonic()
    arch_dir = work_dir / arch
    arch_dir.mkdir(parents=True, exist_ok=True)

    target = "sysv_x64" if arch == "x86_64" else "aapcs64"
    bin_sub = "x64" if arch == "x86_64" else "arm64"
    kernel_img = ROOT / "build" / ("ruby-pvh.elf" if arch == "x86_64" else "Image")
    pack_tool = ROOT / "build" / "pack-tool"
    gfs_tool = ROOT / "build" / "gfs-tool"
    gcheck_tool = ROOT / "build" / "gcheck"

    storage_exe = ROOT / "build" / bin_sub / "storage.exe"
    network_exe = ROOT / "build" / bin_sub / "network.exe"
    sapphire_exe = ROOT / "build" / bin_sub / "sapphire.exe"
    signer_exe = ROOT / "build" / bin_sub / "signer.exe"
    update_exe = ROOT / "build" / bin_sub / "update.exe"

    for req in (kernel_img, pack_tool, gfs_tool, gcheck_tool, storage_exe, network_exe, sapphire_exe, signer_exe, update_exe):
        if not req.is_file():
            raise FileNotFoundError(f"Missing required build artifact for {arch}: {req}")

    # 1. Build REAL production overseer.exe & live_update_probe.exe into isolated work_dir (never mutates build/)
    overseer_exe = arch_dir / "overseer.exe"
    probe_exe = arch_dir / "live_update_probe.exe"
    run_checked(
        [str(kyogre), "build", "--emit", "exe", "--target", target, "--prune", "-I", ".", "-o", str(overseer_exe), "user/overseer/overseer.asm"],
        f"build overseer.exe ({arch})",
    )
    run_checked(
        [str(gcheck_tool), "exe", "--arch", arch, "--kind", "user", str(overseer_exe)],
        f"gcheck overseer.exe ({arch})",
    )
    run_checked(
        [str(kyogre), "build", "--emit", "exe", "--target", target, "--prune", "-I", ".", "-o", str(probe_exe), "user/tests/live_update_probe.asm"],
        f"build live_update_probe.exe ({arch})",
    )
    run_checked(
        [str(gcheck_tool), "exe", "--arch", arch, "--kind", "user", str(probe_exe)],
        f"gcheck live_update_probe.exe ({arch})",
    )

    # 2. Pack temporary GRD1 initrd with REAL production overseer.exe + storage.exe + network.exe + probe as shell.exe
    initrd_img = arch_dir / f"initrd-{bin_sub}.img"
    run_checked(
        [
            str(pack_tool), "initrd", "-o", str(initrd_img),
            f"overseer.exe={overseer_exe}",
            f"storage.exe={storage_exe}",
            f"network.exe={network_exe}",
            f"shell.exe={probe_exe}",
            f"boot.toml={ROOT / 'user' / 'boot.toml'}",
        ],
        f"pack initrd ({arch})",
    )

    # 3. Seed test GeodeFS disk with REAL production services, updater, sapphire, signer, stdlib, and tiny_hello.asm
    tiny_src = arch_dir / "tiny_hello.asm"
    tiny_src.write_text(TINY_HELLO_ASM, encoding="utf-8")
    disk_img = arch_dir / f"live_update_{bin_sub}.img"
    run_checked(
        [
            str(gfs_tool), "pack", str(disk_img), "--size", "128M", "--label", "RubyLiveUpd",
            "--mkdir",
            "Home", "Settings", "System", "System/Commands", "System/Services",
            "System/Sources", "System/Toolchain", "Temp",
            "--seed",
            f"System/Services/network.exe={network_exe}",
            f"System/Services/storage.exe={storage_exe}",
            f"System/Commands/update.exe={update_exe}",
            f"System/Toolchain/sapphire.exe={sapphire_exe}",
            f"System/Toolchain/signer.exe={signer_exe}",
            f"System/Sources/tiny_hello.asm={tiny_src}",
            "--seed-dir",
            f"System/Toolchain/std={std_dir}",
        ],
        f"pack GeodeFS test disk ({arch})",
    )
    run_checked([str(gfs_tool), "verify", str(disk_img)], f"pre-boot gfs-tool verify ({arch})")

    # 4. Boot REAL Ruby kernel + VirtIO-Blk + VirtIO-Net in QEMU!
    if arch == "x86_64":
        cmd = qemu_cmd("x86_64") + [
            "-M", "q35",
            "-cpu", "qemu64,+smep,+smap,+nx",
            "-smp", "4",
            "-m", "1024M",
            "-kernel", str(kernel_img),
            "-initrd", str(initrd_img),
            "-append", "--verbose",
            "-drive", f"if=none,id=gfs0,format=raw,file={disk_img},cache=writeback",
            "-device", "virtio-blk-pci,drive=gfs0,disable-legacy=on",
            "-netdev", "user,id=n0",
            "-device", "virtio-net-pci,netdev=n0,disable-legacy=on,mac=52:54:00:5c:00:01",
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
            "-append", "--verbose",
            "-drive", f"if=none,id=gfs0,format=raw,file={disk_img},cache=writeback",
            "-device", "virtio-blk-pci,drive=gfs0,disable-legacy=on",
            "-netdev", "user,id=n0",
            "-device", "virtio-net-pci,netdev=n0,disable-legacy=on,mac=52:54:00:5c:00:02",
            "-serial", "stdio",
            "-display", "none",
            "-no-reboot",
        ]

    print(f"[E2E {arch}] booting QEMU (real overseer + storage + network + sapphire + signer + update)...")
    try:
        proc = subprocess.run(cmd, cwd=str(ROOT), capture_output=True, text=True, timeout=90.0)
    except subprocess.TimeoutExpired as exc:
        out = exc.stdout.decode("utf-8", errors="replace") if isinstance(exc.stdout, bytes) else (exc.stdout or "")
        raise RuntimeError(f"QEMU ({arch}) timed out after 90s!\n--- serial ---\n{out}")

    serial = proc.stdout.replace("\r", "")
    expected_rc = 33 if arch == "x86_64" else 0
    if proc.returncode != expected_rc:
        raise RuntimeError(
            f"QEMU ({arch}) exited with rc={proc.returncode} (expected {expected_rc})\n"
            f"--- serial ---\n{serial}\n--- stderr ---\n{proc.stderr}"
        )

    # 5. Assert EVERY mandatory beacon and FORBID any ERR_PEER_CLOSED or PROBE FAIL!
    for forbidden in ("[PROBE] FAIL", "ERR_PEER_CLOSED", "KERNEL PANIC", "PANIC:"):
        if forbidden in serial:
            raise RuntimeError(f"QEMU ({arch}) output contained forbidden marker {forbidden!r}!\n--- serial ---\n{serial}")

    required_beacons = [
        "[overseer] disk ready",
        "[overseer] loaded network.exe from /System/Services/",
        "OK upgrade network epoch=1",
        "[PROBE] PASS 1/5 network_live_handover_and_saturation",
        "[OVERSEER] recovered network.exe (escrow preserved, rollback=1)",
        "[PROBE] PASS 2/5 network_probation_crash_escrowed_rollback",
        "OK upgrade storage epoch=1",
        "[OVERSEER] recovered storage.exe (escrow preserved, rollback=1)",
        "[PROBE] PASS 3/5 storage_live_handover_and_probation_crash_recovery",
        "[PROBE] PASS 4/5 scoped_system_rollback_preserves_home",
        "[PROBE] PASS 5/5 native_reassembly_and_isolated_signer",
        "[PROBE] ALL 5 LIVE-UPDATE E2E SCENARIOS PASSED!",
        "[overseer] powering off",
    ]
    for beacon in required_beacons:
        if beacon not in serial:
            raise RuntimeError(f"QEMU ({arch}) missing required beacon {beacon!r}!\n--- serial ---\n{serial}")

    m = PUBKEY_RE.search(serial)
    if not m:
        raise RuntimeError(f"QEMU ({arch}) missing SIGNER_PUBKEY beacon!\n--- serial ---\n{serial}")
    pubkey_hex = m.group(1)

    # 6. Host-side disk integrity & cryptographic verification!
    run_checked([str(gfs_tool), "verify", str(disk_img)], f"post-boot gfs-tool verify ({arch})")

    def gfs_cat_bytes(rel_path: str) -> bytes:
        res = subprocess.run([str(gfs_tool), "cat", str(disk_img), rel_path], capture_output=True, timeout=30.0)
        if res.returncode != 0:
            raise RuntimeError(f"gfs-tool cat {rel_path} failed: {res.stderr.decode('utf-8', errors='replace')}")
        return res.stdout

    notes = gfs_cat_bytes("Home/user_notes.txt")
    if notes != b"keep-me-safe":
        raise RuntimeError(f"[{arch}] Home/user_notes.txt mismatch: {notes!r}")

    pkg = gfs_cat_bytes("System/test_pkg.bin")
    if pkg != b"v1":
        raise RuntimeError(f"[{arch}] System/test_pkg.bin rollback mismatch: {pkg!r}")

    work = gfs_cat_bytes("Home/user_work.txt")
    if work != b"concurrent-user-write":
        raise RuntimeError(f"[{arch}] Home/user_work.txt preservation mismatch: {work!r}")

    rebuilt_bytes = gfs_cat_bytes("System/Commands/tiny_hello.exe")
    rebuilt_exe = arch_dir / "extracted_tiny_hello.exe"
    rebuilt_exe.write_bytes(rebuilt_bytes)
    pubkey_file = arch_dir / "machine_signer.pub"
    pubkey_file.write_text(pubkey_hex + "\n", encoding="utf-8")

    # Verify extracted EXE1 via gcheck + sapphire inspect + sapphire verify!
    run_checked([str(gcheck_tool), "exe", "--arch", arch, "--kind", "user", str(rebuilt_exe)], f"gcheck rebuilt tiny_hello.exe ({arch})")
    insp = run_checked([str(kyogre), "inspect", str(rebuilt_exe)], f"sapphire inspect tiny_hello.exe ({arch})").stdout
    for exp_tok in ("EXE1 ", "DEP0:", "std/mem.asm", "SIG0: signed (trust=local)"):
        if exp_tok not in insp:
            raise RuntimeError(f"[{arch}] sapphire inspect missing {exp_tok!r}:\n{insp}")

    ver = run_checked(
        [str(kyogre), "verify", str(rebuilt_exe), "--pubkey", str(pubkey_file), "--require-trust", "local"],
        f"sapphire verify tiny_hello.exe ({arch})",
    ).stdout

    elapsed = time.monotonic() - t0
    print(f"[E2E {arch} PASS] All 5 live-update scenarios + gfs-tool verify + sapphire inspect/verify PASSED in {elapsed:.2f}s!")
    print(f"  signer pubkey: {pubkey_hex}")
    print(f"  sapphire verify: {ver.strip()}")


def main() -> int:
    ap = argparse.ArgumentParser(description="Wave 5C Live-Update & Escrowed Handover E2E Test Suite")
    ap.add_argument("--arch", choices=("x86_64", "aarch64", "both"), default="x86_64")
    ap.add_argument("--build-dir", type=Path, default=None, help="Isolated scratch directory (never mutates workspace build/)")
    args = ap.parse_args()

    kyogre = find_kyogre()
    std_dir = kyogre.parent / "std"
    if not (std_dir / "manifest.kidx").is_file():
        raise FileNotFoundError(f"Missing stdlib manifest.kidx at {std_dir / 'manifest.kidx'}")

    arches: list[str] = []
    if args.arch in ("x86_64", "both"):
        arches.append("x86_64")
    if args.arch in ("aarch64", "both"):
        if shutil.which(qemu_cmd("aarch64")[0]) and (ROOT / "build" / "Image").is_file():
            arches.append("aarch64")
        elif args.arch == "aarch64":
            raise FileNotFoundError("qemu-system-aarch64 or build/Image not available")
        else:
            print("[E2E] skipping aarch64 (qemu-system-aarch64 or build/Image not found)")

    if args.build_dir is not None:
        args.build_dir.mkdir(parents=True, exist_ok=True)
        for arch in arches:
            run_arch_suite(arch, args.build_dir, kyogre, std_dir)
    else:
        with temp_dir(prefix="ruby_live_upd_") as td:
            for arch in arches:
                run_arch_suite(arch, Path(td), kyogre, std_dir)

    print("[WAVE 5C E2E] ALL REQUESTED ARCHITECTURES PASSED!")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
