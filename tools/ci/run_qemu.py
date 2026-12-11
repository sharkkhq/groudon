#!/usr/bin/env python3
"""Deterministic QEMU runner & exit-code normalizer for Ruby CI.
Supports both fast direct-boot (PVH / ARM64 Image) and M2 UEFI firmware boot (OVMF / AAVMF + VVFAT ESP).
- x86_64: isa-debug-exit at 0xF4 (raw 33 = PASS -> 0, raw 35 = FAIL -> 1, raw 37 = PANIC -> 2)
- aarch64: [KTEST-RESULT] PASS + PSCI SYSTEM_OFF -> 0
"""

import argparse
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from host_env import find_aavmf, find_ovmf, qemu_accel_cpu_flags, qemu_cmd

ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--arch", required=True, choices=("x86_64", "aarch64"))
    ap.add_argument("--image", type=Path, default=None)
    ap.add_argument("--uefi", action="store_true")
    ap.add_argument("--ovmf-code", type=Path, default=None)
    ap.add_argument("--ovmf-vars", type=Path, default=None)
    ap.add_argument("--esp", type=Path, default=None)
    ap.add_argument("--expect", required=True)
    ap.add_argument("--forbid", default=None)
    ap.add_argument("--expect-fail", action="store_true")
    ap.add_argument("--append", default="")
    ap.add_argument("--initrd", type=Path, default=None)
    ap.add_argument("--cpu", default=None)
    ap.add_argument("--accel", default="auto", choices=("auto", "hvf", "kvm", "tcg"))
    ap.add_argument("--smp", type=int, default=1)
    ap.add_argument("--mem", default=None)
    ap.add_argument("--timeout", type=float, default=None)
    ap.add_argument("--disk", type=Path, default=None)
    ap.add_argument("--nvme", type=Path, default=None)
    ap.add_argument("--xhci", action="store_true")
    ap.add_argument("--e1000e", action="store_true")
    ap.add_argument("--rng", action="store_true")
    ap.add_argument("--iommu", action="store_true")
    ap.add_argument("--iommu-aw", type=int, default=None, choices=(39, 48))
    ap.add_argument("--gpu", action="store_true")
    ap.add_argument("--net-listen", default=None)
    ap.add_argument("--net-connect", default=None)
    ap.add_argument("--mac", default="52:54:00:06:00:01")
    args = ap.parse_args()

    mem = args.mem or ("256M" if args.uefi else "128M")
    timeout = args.timeout or (20.0 if args.uefi else 5.0)
    cpu_flags = qemu_accel_cpu_flags(args.arch, args.cpu, args.accel)
    accel_name = cpu_flags[cpu_flags.index("-accel") + 1] if "-accel" in cpu_flags else "tcg"
    tmp_dir = None

    try:
        if args.uefi:
            if not args.esp or not args.esp.is_dir():
                print(f"[QEMU FAIL] --uefi requires existing --esp directory", file=sys.stderr)
                return 1
            ovmf_code = args.ovmf_code
            ovmf_vars = args.ovmf_vars
            if ovmf_code is None or not ovmf_code.exists():
                auto_code, auto_vars = find_ovmf() if args.arch == "x86_64" else find_aavmf()
                if ovmf_code is None or (auto_code is not None and not ovmf_code.exists()):
                    ovmf_code = auto_code
                    if ovmf_vars is None or not ovmf_vars.exists():
                        ovmf_vars = auto_vars
            if not ovmf_code or not ovmf_code.exists():
                print(f"[QEMU FAIL] missing firmware code image: {ovmf_code or args.ovmf_code}", file=sys.stderr)
                return 1
            tmp_dir = Path(tempfile.mkdtemp(prefix="ruby-uefi-"))
            vars_copy = tmp_dir / "VARS.fd"
            if ovmf_vars and ovmf_vars.exists():
                shutil.copyfile(ovmf_vars, vars_copy)

            if args.arch == "x86_64":
                cmd = qemu_cmd("x86_64") + [
                    "-M", "q35",
                    *cpu_flags,
                    "-smp", str(args.smp),
                    "-m", mem,
                    "-drive", f"if=pflash,format=raw,readonly=on,file={ovmf_code}",
                ]
                if vars_copy.exists():
                    cmd += ["-drive", f"if=pflash,format=raw,file={vars_copy}"]
                cmd += [
                    "-drive", f"format=raw,file=fat:rw:{args.esp}",
                    "-vga", "std",
                    "-display", "none",
                    "-serial", "stdio",
                    "-net", "none",
                    "-no-reboot",
                    "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
                ]
            else:
                cmd = qemu_cmd("aarch64") + [
                    "-M", "virt,gic-version=3",
                    *cpu_flags,
                    "-smp", str(args.smp),
                    "-m", mem,
                    "-drive", f"if=pflash,format=raw,readonly=on,file={ovmf_code}",
                ]
                if vars_copy.exists():
                    cmd += ["-drive", f"if=pflash,format=raw,file={vars_copy}"]
                cmd += [
                    "-drive", f"if=none,id=esp,format=raw,file=fat:rw:{args.esp}",
                    "-device", "virtio-blk-pci,drive=esp",
                    "-device", "ramfb",
                    "-display", "none",
                    "-serial", "stdio",
                    "-net", "none",
                    "-no-reboot",
                ]
        else:
            if not args.image:
                print("[QEMU FAIL] --image is required for direct boot", file=sys.stderr)
                return 1
            if args.arch == "x86_64":
                mach = "q35,kernel-irqchip=split" if args.iommu else "q35"
                cmd = qemu_cmd("x86_64") + [
                    "-M", mach,
                    *cpu_flags,
                    "-smp", str(args.smp),
                    "-m", mem,
                    "-kernel", str(args.image),
                    "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
                    "-serial", "stdio",
                    "-display", "none",
                    "-no-reboot",
                ]
                if args.iommu:
                    vtd = "intel-iommu,intremap=off"
                    if args.iommu_aw is not None:
                        vtd += f",aw-bits={args.iommu_aw}"
                    cmd += ["-device", vtd]
            else:
                mach = "virt,gic-version=3,iommu=smmuv3" if args.iommu else "virt,gic-version=3"
                cmd = qemu_cmd("aarch64") + [
                    "-M", mach,
                    *cpu_flags,
                    "-smp", str(args.smp),
                    "-m", mem,
                    "-kernel", str(args.image),
                    "-serial", "stdio",
                    "-display", "none",
                    "-no-reboot",
                ]
            if args.initrd:
                cmd += ["-initrd", str(args.initrd)]
            if args.append:
                cmd += ["-append", args.append]

        if args.disk:
            cmd += [
                "-drive", f"if=none,id=gfs0,format=raw,file={args.disk},cache=writeback",
                "-device", "virtio-blk-pci,drive=gfs0,disable-legacy=on,serial=GFS-M6",
            ]
        if args.nvme:
            cmd += [
                "-drive", f"if=none,id=nvme0,format=raw,file={args.nvme}",
                "-device", "nvme,drive=nvme0,serial=NVME-K4",
            ]
        if args.xhci:
            cmd += [
                "-device", "qemu-xhci",
                "-device", "usb-kbd",
                "-device", "usb-mouse",
            ]
        if args.e1000e:
            cmd += [
                "-netdev", "user,id=e0",
                "-device", "e1000e,netdev=e0",
            ]
        if args.rng:
            rng_dev = "virtio-rng-pci,rng=rng0,disable-legacy=on"
            if args.iommu:
                rng_dev += ",iommu_platform=on"
            cmd += [
                "-object", "rng-random,id=rng0,filename=/dev/urandom",
                "-device", rng_dev,
            ]
        if args.gpu:
            cmd += ["-device", "virtio-gpu-pci,disable-legacy=on"]
        if args.net_listen:
            cmd += [
                "-netdev", f"socket,id=n0,listen={args.net_listen}",
                "-device", f"virtio-net-pci,netdev=n0,disable-legacy=on,mac={args.mac}",
            ]
        elif args.net_connect:
            cmd += [
                "-netdev", f"socket,id=n0,connect={args.net_connect}",
                "-device", f"virtio-net-pci,netdev=n0,disable-legacy=on,mac={args.mac}",
            ]

        t0 = time.monotonic()
        try:
            proc = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        except subprocess.TimeoutExpired as exc:
            out = (exc.stdout or b"").decode("utf-8", errors="replace") if isinstance(exc.stdout, bytes) else (exc.stdout or "")
            print(f"[QEMU TIMEOUT] {args.arch} exceeded {timeout}s\n--- serial ---\n{out}", file=sys.stderr)
            return 2
        elapsed_ms = (time.monotonic() - t0) * 1000.0
    finally:
        if tmp_dir is not None:
            shutil.rmtree(tmp_dir, ignore_errors=True)

    serial = proc.stdout
    rc = proc.returncode

    if args.arch == "x86_64":
        expected_rc = 35 if args.expect_fail else 33
        exit_ok = (rc == expected_rc)
    else:
        if args.expect_fail:
            exit_ok = (rc == 0) and ("[KTEST-RESULT] FAIL" in serial or "[BOOT-FAIL]" in serial)
        else:
            exit_ok = (rc == 0) and ("[KTEST-RESULT] PASS" in serial)

    banner_ok = args.expect in serial
    forbid_ok = (args.forbid is None) or (args.forbid not in serial)

    mode = "UEFI" if args.uefi else "direct"
    if exit_ok and banner_ok and forbid_ok:
        print(f"[QEMU PASS] {args.arch} ({mode}, {accel_name}, {elapsed_ms:.1f} ms, raw_rc={rc}): matched `{args.expect}`")
        for line in ANSI_RE.sub("", serial).replace("\r", "").strip().splitlines():
            if line.strip():
                print(f"  | {line}")
        return 0

    print(
        f"[QEMU FAIL] {args.arch} ({mode}, {accel_name}, {elapsed_ms:.1f} ms, raw_rc={rc}): "
        f"exit_ok={exit_ok}, banner_ok={banner_ok}, forbid_ok={forbid_ok}",
        file=sys.stderr,
    )
    print("--- serial ---", file=sys.stderr)
    print(ANSI_RE.sub("", serial), file=sys.stderr)
    if proc.stderr:
        print("--- stderr ---", file=sys.stderr)
        print(proc.stderr, file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
