#!/usr/bin/env python3
"""Live QEMU End-to-End Test for Userspace storage.exe (GeodeFS / GFS v1 over Storage Protocol v1):
  - Blank disk safety (NEVER auto-format; SHA-256 unchanged; initrd startup.lua fallback runs)
  - Offline GFS v1 formatting via user/gfs/tools/gfs_tool.py + real VirtIO-Blk persistence across 2 boots
  - Shell CLI (`list`, `read`, `write`, `delete`, `newfolder`, `rename`, `run`) + Kahlua files API
  - Arbitrary-length >27-byte (60-byte) filename creation, listing, readback, and persistence
  - GFS `/startup.lua` precedence over initrd fallback on reboot
  - Safe mode (`restarts >= 2` skips `startup.lua`)
  - Offline Merkle scrub via `gfs_tool.verify_volume(...)` with zero corruption or leaks
"""

import argparse
import hashlib
import os
import pathlib
import select
import subprocess
import sys
import time

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "user/gfs/tools"))
import gfs_tool  # noqa: E402
from host_env import default_guest_arch, normalize_arch, qemu_accel_cpu_flags, qemu_cmd, temp_dir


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


def spawn_qemu(disk_path: str, arch: str) -> subprocess.Popen:
    if arch == "x86_64":
        cmd = qemu_cmd("x86_64") + [
            "-M", "q35",
            *qemu_accel_cpu_flags("x86_64"),
            "-smp", "4",
            "-m", "256M",
            "-kernel", "build/ruby-pvh.elf",
            "-initrd", "build/initrd-x64.img",
            "-append", "--verbose",
            "-drive", f"if=none,id=gfs0,format=raw,file={disk_path},cache=writeback",
            "-device", "virtio-blk-pci,drive=gfs0,disable-legacy=on",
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
            "-m", "256M",
            "-kernel", "build/Image",
            "-initrd", "build/initrd-arm64.img",
            "-append", "--verbose",
            "-drive", f"if=none,id=gfs0,format=raw,file={disk_path},cache=writeback",
            "-device", "virtio-blk-pci,drive=gfs0,disable-legacy=on",
            "-serial", "stdio",
            "-display", "none",
            "-no-reboot",
        ]
    return subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)


def sha256_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            b = f.read(65536)
            if not b:
                break
            h.update(b)
    return h.hexdigest()


def main() -> int:
    ap = argparse.ArgumentParser(description="Ruby GeodeFS (GFS v1) E2E test")
    ap.add_argument(
        "--arch",
        default="auto",
        choices=("auto", "x86_64", "aarch64", "arm64", "both"),
        help="Target guest architecture (default: auto)",
    )
    args = ap.parse_args()
    for arch in resolve_arches(args.arch):
        with temp_dir(prefix="ruby_gfs_") as td:
            rc = run_suite(pathlib.Path(td), arch)
            if rc != 0:
                return rc
    return 0


def send_line(p: subprocess.Popen, data: bytes) -> None:
    assert p.stdin is not None
    p.stdin.write(data)
    p.stdin.flush()


def run_suite(tmp: pathlib.Path, arch: str) -> int:
    t0 = time.monotonic()
    expected_rc = 33 if arch == "x86_64" else 0
    blank_img = str(tmp / "gfs_blank_e2e.img")
    gfs_img = str(tmp / "gfs_persist_e2e.img")
    seed_txt = str(tmp / "gfs_seed.txt")
    pathlib.Path(seed_txt).write_text("seeded_from_host_mkgfs")

    # ---- Phase 1: Blank disk MUST NOT be auto-formatted & initrd init.lua fallback runs ----
    with open(blank_img, "wb") as f:
        f.truncate(4 * 1024 * 1024)
    blank_hash_before = sha256_file(blank_img)

    p = spawn_qemu(blank_img, arch)
    out = ""
    try:
        fd = p.stdout.fileno()
        ok, out = read_until(fd, "no disk found; files will not be saved", out, timeout=8.0)
        if not ok:
            raise RuntimeError("blank disk did not report 'no disk found'")
        ok, out = read_until(fd, "[startup.lua]", out, timeout=5.0)
        if not ok:
            raise RuntimeError("initrd fallback startup.lua did not run on blank disk")
        ok, out = read_until(fd, "ruby> ", out, timeout=5.0)
        if not ok:
            raise RuntimeError("did not reach prompt on blank disk")
        send_line(p, b"power off\n")
        rc = p.wait(timeout=5.0)
        if rc != expected_rc:
            raise RuntimeError(f"blank disk boot expected rc={expected_rc}, got {rc}")
    except Exception:
        print(f"--- {arch} blank boot serial ---")
        print(out.replace("\r", ""))
        raise
    finally:
        if p.poll() is None:
            p.kill()
            p.wait(timeout=3.0)

    blank_hash_after = sha256_file(blank_img)
    if blank_hash_before != blank_hash_after:
        raise RuntimeError("SAFETY VIOLATION: blank disk was modified (auto-formatted)!")

    # ---- Phase 2: Format GFS v1 disk offline via user/gfs/tools/gfs_tool.py, Boot 1 writes persistent files ----
    gfs_tool.build_gfs_image(
        gfs_img,
        size_bytes=4 * 1024 * 1024,
        seeds=[("seed.txt", seed_txt)],
    )
    seed_report = gfs_tool.verify_volume(gfs_img)
    if not seed_report.ok:
        raise RuntimeError(f"Seed GFS v1 image failed verify_volume: {seed_report.errors}")

    p = spawn_qemu(gfs_img, arch)
    out = ""
    try:
        fd = p.stdout.fileno()
        ok, out = read_until(fd, "[overseer] disk ready", out, timeout=8.0)
        if not ok:
            raise RuntimeError("overseer did not mount formatted GFS disk")
        ok, out = read_until(fd, "[startup.lua]", out, timeout=5.0)
        if not ok:
            raise RuntimeError("initrd fallback startup.lua did not run when GFS has no startup.lua")
        ok, out = read_until(fd, "ruby> ", out, timeout=5.0)
        if not ok:
            raise RuntimeError("did not reach prompt on boot 1")

        # ls + cat seeded file
        pos = len(out)
        send_line(p, b"list\n")
        ok, out = read_since(fd, pos, "seed.txt", out, timeout=5.0)
        if not ok:
            raise RuntimeError("ls did not list seed.txt")
        ok, out = read_since(fd, out.rfind("seed.txt"), "ruby> ", out, timeout=5.0)

        pos = len(out)
        send_line(p, b"read seed.txt\n")
        ok, out = read_since(fd, pos, "seeded_from_host_mkgfs", out, timeout=5.0)
        if not ok:
            raise RuntimeError("cat seed.txt did not print seeded content")
        ok, out = read_since(fd, out.rfind("seeded_from_host_mkgfs"), "ruby> ", out, timeout=5.0)

        # write + Kahlua fs_read + fs_write custom GFS init.lua + luafile + rm
        pos = len(out)
        send_line(p, b"write note.txt hello persistent gfs\n")
        ok, out = read_since(fd, pos, "ruby> ", out, timeout=5.0)

        pos = len(out)
        send_line(p, b"newfolder Settings\n")
        ok, out = read_since(fd, pos, "ruby> ", out, timeout=5.0)

        pos = len(out)
        send_line(p, b"lua print('READ:' .. tostring(read_file('note.txt'))); write_file('Settings/startup.lua', 'print(\"[gfs-init] custom persisted startup.lua!\")')\n")
        ok, out = read_since(fd, pos, "READ:hello persistent gfs", out, timeout=5.0)
        if not ok:
            raise RuntimeError("Kahlua read_file('note.txt') did not return written data")
        ok, out = read_since(fd, out.rfind("READ:hello persistent gfs"), "ruby> ", out, timeout=5.0)

        pos = len(out)
        send_line(p, b"run Settings/startup.lua\n")
        ok, out = read_since(fd, pos, "[gfs-init] custom persisted startup.lua!", out, timeout=5.0)
        if not ok:
            raise RuntimeError("luafile Settings/startup.lua did not execute custom GFS script")
        ok, out = read_since(fd, out.rfind("[gfs-init]"), "ruby> ", out, timeout=5.0)

        pos = len(out)
        send_line(p, b"delete seed.txt\n")
        ok, out = read_since(fd, pos, "ruby> ", out, timeout=5.0)

        # Folder operations: newfolder, subfolder write, 27-byte & 60-byte (>27B!) filename round-trip,
        # rename + collision check, non-empty folder delete rejection, and Lua folder API!
        long27 = "abcdefghijklmnopqrstuvw.txt"
        assert len(long27) == 27
        long60 = "this_is_a_60_byte_filename_proving_zero_27_byte_cap_gfs1.txt"
        assert len(long60) == 60
        for cmd_str, exp in [
            ("newfolder notes", "created folder notes"),
            ("write notes/todo.txt buy milk", "saved 8 bytes to notes/todo.txt"),
            (f"write notes/{long27} long27-ok", f"saved 9 bytes to notes/{long27}"),
            (f"write notes/{long60} long60-ok", f"saved 9 bytes to notes/{long60}"),
            ("list notes", long27),
            ("list notes", long60),
            (f"read notes/{long27}", "long27-ok"),
            (f"read notes/{long60}", "long60-ok"),
            ("rename notes/todo.txt done.txt", "renamed notes/todo.txt to done.txt"),
            (f"rename notes/done.txt {long27}", "cannot rename: already exists"),
            ("read notes/done.txt", "buy milk"),
            ("delete notes", "cannot delete: folder is not empty"),
            ("delete notes/done.txt", "deleted notes/done.txt"),
            (f"delete notes/{long27}", f"deleted notes/{long27}"),
            (f"delete notes/{long60}", f"deleted notes/{long60}"),
            ("delete notes", "deleted notes"),
            ("lua print('MK=' .. tostring(make_folder('sub')) .. ',' .. tostring(write_file('sub/a.txt', 'from-lua')) .. ',' .. tostring(rename_file('sub/a.txt', 'b.txt')))", "MK=true,true,true"),
            (f"write sub/{long60} persist60-ok", f"saved 12 bytes to sub/{long60}"),
            ("lua print('SUB=' .. tostring(list_files('sub')))", "b.txt"),
        ]:
            pos = len(out)
            send_line(p, (cmd_str + "\n").encode("ascii"))
            ok, out = read_since(fd, pos, exp, out, timeout=5.0)
            if not ok:
                raise RuntimeError(f"Command {cmd_str!r} did not produce {exp!r}")
            ok, out = read_since(fd, out.rfind(exp), "ruby> ", out, timeout=5.0)

        send_line(p, b"power off\n")
        rc = p.wait(timeout=5.0)
        if rc != expected_rc:
            raise RuntimeError(f"boot 1 expected rc={expected_rc}, got {rc}")
    except Exception:
        print(f"--- {arch} boot 1 serial ---")
        print(out.replace("\r", ""))
        raise
    finally:
        if p.poll() is None:
            p.kill()
            p.wait(timeout=3.0)

    # ---- Phase 3: Boot 2 on SAME disk image — proves real persistence + GFS init.lua precedence + safe mode ----
    p = spawn_qemu(gfs_img, arch)
    out = ""
    try:
        fd = p.stdout.fileno()
        ok, out = read_until(fd, "[gfs-init] custom persisted startup.lua!", out, timeout=8.0)
        if not ok:
            raise RuntimeError("Boot 2 did not auto-run persisted GFS startup.lua!")
        ok, out = read_until(fd, "ruby> ", out, timeout=5.0)
        if not ok:
            raise RuntimeError("Boot 2 did not reach prompt")

        pos = len(out)
        send_line(p, b"read note.txt\n")
        ok, out = read_since(fd, pos, "hello persistent gfs", out, timeout=5.0)
        if not ok:
            raise RuntimeError("Boot 2 did not persist note.txt across reboot!")
        ok, out = read_since(fd, out.rfind("hello persistent gfs"), "ruby> ", out, timeout=5.0)

        pos = len(out)
        send_line(p, b"read sub/b.txt\n")
        ok, out = read_since(fd, pos, "from-lua", out, timeout=5.0)
        if not ok:
            raise RuntimeError("Boot 2 did not persist sub/b.txt across reboot!")
        ok, out = read_since(fd, out.rfind("from-lua"), "ruby> ", out, timeout=5.0)

        pos = len(out)
        send_line(p, f"read sub/{long60}\n".encode("ascii"))
        ok, out = read_since(fd, pos, "persist60-ok", out, timeout=5.0)
        if not ok:
            raise RuntimeError("Boot 2 did not persist 60-byte filename across reboot!")
        ok, out = read_since(fd, out.rfind("persist60-ok"), "ruby> ", out, timeout=5.0)

        # Safe mode test: crash twice -> 3rd boot (restarts == 2) skips startup.lua!
        for _ in range(2):
            pos = len(out)
            send_line(p, b"crash\n")
            ok, out = read_since(fd, pos, "ruby> ", out, timeout=5.0)
            if not ok:
                raise RuntimeError("shell did not respawn after crash")
        if "safe mode" not in out[pos:]:
            raise RuntimeError("shell did not enter safe mode after 2 crashes!")

        send_line(p, b"power off\n")
        rc = p.wait(timeout=5.0)
        if rc != expected_rc:
            raise RuntimeError(f"boot 2 expected rc={expected_rc}, got {rc}")
    except Exception:
        print(f"--- {arch} boot 2 serial ---")
        print(out.replace("\r", ""))
        raise
    finally:
        if p.poll() is None:
            p.kill()
            p.wait(timeout=3.0)

    # Verify post-reboot GFS v1 disk image Merkle & free-tree integrity via gfs_tool.verify_volume!
    report = gfs_tool.verify_volume(gfs_img)
    if not report.ok:
        raise RuntimeError(f"GFS v1 verify_volume failed: {report.errors}")

    elapsed_ms = (time.monotonic() - t0) * 1000.0
    print(
        f"[GFS E2E PASS] {arch} ({elapsed_ms:.1f} ms): blank-disk safety + 2-boot GFS v1 CoW persistence + "
        f"folders/60B-names/rename/delete + Lua files API + startup.lua + safe mode "
        f"(gen={report.generation}, objects={report.verified_objects}, free={report.free_blocks}, 0 leaks) OK!"
    )
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:
        print(f"[GFS E2E FAIL] {exc}")
        sys.exit(1)
