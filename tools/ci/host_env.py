#!/usr/bin/env python3
"""Cross-machine host discovery & preflight checks for Ruby build/test scripts.

Resolves toolchain binaries (kyogre, hydro), UEFI firmware (OVMF, AAVMF),
QEMU commands, and writable temporary directories across Linux distros
(Arch, Debian/Ubuntu, Fedora/RHEL) and macOS (Homebrew), while always
honoring explicit environment overrides.
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
import platform
import shlex
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]

OVMF_PAIRS: tuple[tuple[str, str], ...] = (
    # Debian / Ubuntu (4 MiB)
    ("/usr/share/OVMF/OVMF_CODE_4M.fd", "/usr/share/OVMF/OVMF_VARS_4M.fd"),
    # Arch Linux (edk2-ovmf)
    ("/usr/share/edk2/x64/OVMF_CODE.4m.fd", "/usr/share/edk2/x64/OVMF_VARS.4m.fd"),
    ("/usr/share/OVMF/x64/OVMF_CODE.4m.fd", "/usr/share/OVMF/x64/OVMF_VARS.4m.fd"),
    # Debian / Ubuntu (2 MiB)
    ("/usr/share/OVMF/OVMF_CODE.fd", "/usr/share/OVMF/OVMF_VARS.fd"),
    # Fedora / RHEL
    ("/usr/share/edk2/ovmf/OVMF_CODE.fd", "/usr/share/edk2/ovmf/OVMF_VARS.fd"),
    # QEMU bundled (Linux / macOS Homebrew)
    ("/usr/share/qemu/edk2-x86_64-code.fd", "/usr/share/qemu/edk2-i386-vars.fd"),
    ("/opt/homebrew/share/qemu/edk2-x86_64-code.fd", "/opt/homebrew/share/qemu/edk2-i386-vars.fd"),
    ("/usr/local/share/qemu/edk2-x86_64-code.fd", "/usr/local/share/qemu/edk2-i386-vars.fd"),
)

AAVMF_PAIRS: tuple[tuple[str, str], ...] = (
    # Debian / Ubuntu / Arch symlink
    ("/usr/share/AAVMF/AAVMF_CODE.fd", "/usr/share/AAVMF/AAVMF_VARS.fd"),
    # Arch Linux (edk2-armvirt)
    ("/usr/share/edk2/aarch64/QEMU_EFI.fd", "/usr/share/edk2/aarch64/QEMU_VARS.fd"),
    # Fedora / RHEL
    ("/usr/share/edk2/aarch64/QEMU_EFI-pflash.raw", "/usr/share/edk2/aarch64/vars-template-pflash.raw"),
    # QEMU bundled (Linux / macOS Homebrew)
    ("/usr/share/qemu/edk2-aarch64-code.fd", "/usr/share/qemu/edk2-arm-vars.fd"),
    ("/opt/homebrew/share/qemu/edk2-aarch64-code.fd", "/opt/homebrew/share/qemu/edk2-arm-vars.fd"),
    ("/usr/local/share/qemu/edk2-aarch64-code.fd", "/usr/local/share/qemu/edk2-arm-vars.fd"),
)

AAVMF_CODE_ONLY: tuple[str, ...] = (
    "/usr/share/qemu-efi-aarch64/QEMU_EFI.fd",
)


def _find_tool(env_var: str, binary_name: str) -> Path | None:
    override = os.environ.get(env_var, "").strip()
    if override:
        p = Path(override).expanduser()
        if p.is_file():
            return p
        found = shutil.which(override)
        return Path(found) if found else p

    candidates = [
        ROOT.parent / "sapphire" / binary_name,
        ROOT.parent / "kyogre" / binary_name,
        Path.home() / "projects" / "sapphire" / binary_name,
        Path.home() / "Projects" / "sapphire" / binary_name,
        Path.home() / "projects" / "kyogre" / binary_name,
        Path.home() / "Projects" / "kyogre" / binary_name,
    ]
    for cand in candidates:
        if cand.is_file() and os.access(cand, os.X_OK):
            return cand

    which = shutil.which(binary_name)
    if which:
        return Path(which)
    return None


def find_sapphire() -> Path:
    found = _find_tool("SAPPHIRE", "sapphire") or _find_tool("KYOGRE", "sapphire")
    if found is not None:
        return found
    raise FileNotFoundError(
        "Could not locate `sapphire` binary. Set SAPPHIRE=/path/to/sapphire "
        "or place the sapphire checkout beside ruby (../sapphire/sapphire)."
    )


find_kyogre = find_sapphire


def find_hydro() -> Path:
    found = _find_tool("HYDRO", "hydro")
    if found is not None:
        return found
    raise FileNotFoundError(
        "Could not locate `hydro` binary. Set HYDRO=/path/to/hydro or place the "
        "sapphire checkout beside ruby (../sapphire/hydro)."
    )


def _parse_flat_toml_strings(text: str) -> dict[str, str]:
    out: dict[str, str] = {}
    section = ""
    for raw in text.splitlines():
        line = raw.split("#", 1)[0].strip()
        if not line:
            continue
        if line.startswith("[") and line.endswith("]"):
            section = line[1:-1].strip()
            continue
        if "=" not in line:
            continue
        k, v = line.split("=", 1)
        k = k.strip()
        v = v.strip()
        if len(v) >= 2 and v[0] == '"' and v[-1] == '"':
            v = v[1:-1]
        key = f"{section}.{k}" if section else k
        out[key] = v
    return out


def check_toolchain() -> int:
    """Verify latest sapphire & hydro are discoverable and agree on stdlib coherence (unpinned)."""
    sap = find_sapphire()
    hy = find_hydro()

    sap_out = subprocess.run([str(sap), "version", "--toml"], capture_output=True, text=True, check=True).stdout
    hy_out = subprocess.run([str(hy), "version", "--toml"], capture_output=True, text=True, check=True).stdout
    sap_info = _parse_flat_toml_strings(sap_out)
    hy_info = _parse_flat_toml_strings(hy_out)

    sap_ver = sap_info.get("sapphire_version", "")
    hy_ver = hy_info.get("hydro_version", "")
    sap_std_ver = sap_info.get("stdlib_version", "")
    hy_std_ver = hy_info.get("stdlib_version", "")
    sap_merkle = sap_info.get("stdlib_merkle", "")
    hy_merkle = hy_info.get("stdlib_merkle", "")

    failed = False
    if not sap_ver or not hy_ver:
        print(f"[TOOLCHAIN FAIL] missing version metadata (sapphire={sap_ver!r}, hydro={hy_ver!r})", file=sys.stderr)
        failed = True
    if sap_std_ver and hy_std_ver and sap_std_ver != hy_std_ver:
        print(f"[TOOLCHAIN FAIL] stdlib_version mismatch: sapphire={sap_std_ver!r} vs hydro={hy_std_ver!r}", file=sys.stderr)
        failed = True
    if sap_merkle and hy_merkle and sap_merkle != hy_merkle:
        print(f"[TOOLCHAIN FAIL] stdlib_merkle mismatch: sapphire={sap_merkle!r} vs hydro={hy_merkle!r}", file=sys.stderr)
        failed = True
    if failed:
        print(
            "[TOOLCHAIN FAIL] Rebuild sapphire & hydro from the same checkout so they share one stdlib.",
            file=sys.stderr,
        )
        return 1
    print(
        f"[TOOLCHAIN OK] sapphire={sap_ver} ({sap}) "
        f"hydro={hy_ver} ({hy}) "
        f"stdlib={sap_std_ver} "
        f"merkle={sap_merkle[:16]}..."
    )
    return 0


def find_ovmf() -> tuple[Path | None, Path | None]:
    code_env = os.environ.get("OVMF_CODE", "").strip()
    vars_env = os.environ.get("OVMF_VARS", "").strip()
    if code_env:
        c = Path(code_env).expanduser()
        v = Path(vars_env).expanduser() if vars_env else None
        if c.is_file():
            return c, (v if v and v.is_file() else None)
    for code_s, vars_s in OVMF_PAIRS:
        c, v = Path(code_s), Path(vars_s)
        if c.is_file() and v.is_file():
            return c, v
    for code_s, _ in OVMF_PAIRS:
        c = Path(code_s)
        if c.is_file():
            return c, None
    return None, None


def find_aavmf() -> tuple[Path | None, Path | None]:
    code_env = os.environ.get("AAVMF_CODE", "").strip()
    vars_env = os.environ.get("AAVMF_VARS", "").strip()
    if code_env:
        c = Path(code_env).expanduser()
        v = Path(vars_env).expanduser() if vars_env else None
        if c.is_file():
            return c, (v if v and v.is_file() else None)
    for code_s, vars_s in AAVMF_PAIRS:
        c, v = Path(code_s), Path(vars_s)
        if c.is_file() and v.is_file():
            return c, v
    for code_s in [p[0] for p in AAVMF_PAIRS] + list(AAVMF_CODE_ONLY):
        c = Path(code_s)
        if c.is_file():
            return c, None
    return None, None


def qemu_cmd(arch: str = "x86_64") -> list[str]:
    if arch == "x86_64":
        raw = os.environ.get("QEMU_X64", "qemu-system-x86_64").strip()
    elif arch == "aarch64":
        raw = os.environ.get("QEMU_ARM64", "qemu-system-aarch64").strip()
    else:
        raise ValueError(f"unsupported arch: {arch}")
    return shlex.split(raw)


def temp_root() -> str | None:
    opencode_tmp = Path("/tmp/opencode")
    if opencode_tmp.is_dir() and os.access(opencode_tmp, os.W_OK):
        return str(opencode_tmp)
    return None


def temp_dir(prefix: str) -> tempfile.TemporaryDirectory[str]:
    return tempfile.TemporaryDirectory(prefix=prefix, dir=temp_root())


def normalize_arch(raw: str | None) -> str | None:
    if not raw:
        return None
    tok = raw.strip().lower()
    if not tok or tok == "auto":
        return None
    if tok in ("aarch64", "arm64"):
        return "aarch64"
    if tok in ("x86_64", "amd64", "x64"):
        return "x86_64"
    raise ValueError(f"unsupported arch: {raw}")


def host_is_arm64() -> bool:
    mach = platform.machine().lower()
    if mach in ("arm64", "aarch64"):
        return True
    if sys.platform == "darwin":
        try:
            proc = subprocess.run(
                ["sysctl", "-n", "hw.optional.arm64"],
                capture_output=True,
                text=True,
                timeout=2.0,
            )
            if proc.returncode == 0 and proc.stdout.strip() == "1":
                return True
        except Exception:
            pass
    return False


def default_guest_arch() -> str:
    env_arch = normalize_arch(os.environ.get("ARCH"))
    if env_arch is not None:
        return env_arch
    return "aarch64" if host_is_arm64() else "x86_64"


def _qemu_query(cmd_prefix: list[str], flag: str) -> tuple[str, str | None]:
    try:
        proc = subprocess.run(
            [*cmd_prefix, flag, "help"],
            capture_output=True,
            text=True,
            timeout=5.0,
        )
        out = (proc.stdout or "") + "\n" + (proc.stderr or "")
        if proc.returncode != 0:
            detail = (proc.stderr or proc.stdout or "").strip().splitlines()
            msg = detail[0] if detail else f"exited {proc.returncode}"
            return out, f"{cmd_prefix[0]} {flag} help failed ({proc.returncode}): {msg}"
        return out, None
    except Exception as exc:
        return "", str(exc)


def _accel_usable(arch: str, accels: list[str]) -> str:
    host_arch = "aarch64" if host_is_arm64() else ("x86_64" if platform.machine().lower() in ("x86_64", "amd64") else "")
    if sys.platform == "darwin" and host_arch == arch and "hvf" in accels:
        return "hvf"
    if host_arch == arch and "kvm" in accels and os.access("/dev/kvm", os.R_OK | os.W_OK):
        return "kvm"
    return "tcg"


def qemu_accel_cpu_flags(
    arch: str,
    cpu: str | None = None,
    accel: str = "auto",
) -> list[str]:
    """Return canonical QEMU `-accel` / `-cpu` flags for `arch`.

    - On Darwin arm64 with `arch == "aarch64"`, `accel="auto"` selects
      `-accel hvf -cpu host` whenever no explicit TCG CPU model (such as
      `cortex-a72` or `max`) was requested.
    - Explicit `accel="hvf"` / `"kvm"` / `"tcg"` is always honored.
    """
    req = (accel or "auto").strip().lower()
    if req == "auto":
        req = (os.environ.get("RUBY_QEMU_ACCEL", "") or "auto").strip().lower()
    if req not in ("auto", "hvf", "kvm", "tcg"):
        raise ValueError(f"unsupported accel: {accel}")

    if arch == "aarch64":
        if req == "hvf":
            return ["-accel", "hvf", "-cpu", cpu or "host"]
        if req == "kvm":
            return ["-accel", "kvm", "-cpu", cpu or "host"]
        if req == "tcg":
            return ["-accel", "tcg", "-cpu", cpu or "max"]
        # auto: use HVF/KVM when host matches and caller did not pin a TCG model
        if cpu is None or cpu == "host":
            usable = str(probe_qemu_caps("aarch64").get("accel_usable", "tcg"))
            if usable in ("hvf", "kvm"):
                return ["-accel", usable, "-cpu", "host"]
        return ["-cpu", cpu or "max"]

    if arch == "x86_64":
        if req == "kvm":
            return ["-accel", "kvm", "-cpu", cpu or "host"]
        if req == "hvf":
            raise ValueError("hvf is not supported for x86_64 guests on arm64")
        if req == "tcg":
            return ["-accel", "tcg", "-cpu", cpu or "qemu64,+smep,+smap,+nx"]
        return ["-cpu", cpu or "qemu64,+smep,+smap,+nx"]

    raise ValueError(f"unsupported arch: {arch}")


def probe_qemu_caps(arch: str = "x86_64") -> dict[str, object]:
    cmd = qemu_cmd(arch)
    exe = shutil.which(cmd[0])
    if not exe:
        return {
            "arch": arch,
            "exe": None,
            "probe_error": None,
            "has_virtio_gpu_pci": False,
            "has_virtio_gpu_device": False,
            "gui_displays": [],
            "local_gui_displays": [],
            "accels": [],
            "accel_usable": "none",
        }
    exe_real = os.path.realpath(exe)
    cache_path = ROOT / "build" / f".qemu-caps-{arch}.json"
    stat_key: list[object] | None = None
    try:
        st = os.stat(exe_real)
        stat_key = [exe_real, st.st_mtime_ns, st.st_size, cmd]
        if cache_path.is_file():
            cached = json.loads(cache_path.read_text(encoding="utf-8"))
            if cached.get("stat_key") == stat_key and isinstance(cached.get("caps"), dict):
                caps = dict(cached["caps"])
                caps["accel_usable"] = _accel_usable(arch, list(caps.get("accels", [])))
                return caps
    except Exception:
        pass

    with ThreadPoolExecutor(max_workers=3) as pool:
        f_dev = pool.submit(_qemu_query, cmd, "-device")
        f_disp = pool.submit(_qemu_query, cmd, "-display")
        f_acc = pool.submit(_qemu_query, cmd, "-accel")
        dev_help, dev_err = f_dev.result()
        disp_help, disp_err = f_disp.result()
        accel_help, accel_err = f_acc.result()

    gui_backends = []
    local_gui = []
    for line in disp_help.splitlines():
        tok = line.strip()
        if tok in ("gtk", "sdl", "cocoa", "dbus", "spice-app"):
            gui_backends.append(tok)
        if tok in ("gtk", "sdl", "cocoa"):
            local_gui.append(tok)
    accels = []
    for line in accel_help.splitlines():
        tok = line.strip().lower()
        if tok in ("kvm", "hvf", "tcg", "whpx", "xen", "qtest"):
            accels.append(tok)
    probe_err = dev_err or disp_err or accel_err
    result: dict[str, object] = {
        "arch": arch,
        "exe": exe,
        "probe_error": probe_err,
        "has_virtio_gpu_pci": '"virtio-gpu-pci"' in dev_help,
        "has_virtio_gpu_device": '"virtio-gpu-device"' in dev_help,
        "gui_displays": gui_backends,
        "local_gui_displays": local_gui,
        "accels": accels,
        "accel_usable": _accel_usable(arch, accels),
    }
    if probe_err is None and stat_key is not None:
        try:
            cache_path.parent.mkdir(parents=True, exist_ok=True)
            cache_path.write_text(json.dumps({"stat_key": stat_key, "caps": result}), encoding="utf-8")
        except Exception:
            pass
    return result


def probe_qemu_x64_caps() -> dict[str, object]:
    return probe_qemu_caps("x86_64")


def _install_hint(kind: str) -> str:
    if sys.platform == "darwin":
        return "(macOS Homebrew: `brew install qemu`)"
    if kind == "gpu":
        return (
            "(Arch: `sudo pacman -S qemu-hw-display-virtio-gpu qemu-hw-display-virtio-gpu-pci` "
            "or `qemu-desktop`)"
        )
    return (
        "(Arch: `sudo pacman -S qemu-ui-gtk` or `qemu-desktop`; "
        "Debian/Ubuntu: `sudo apt install qemu-system-gui`)"
    )


def _requested_display_backend(gui_display: str | None) -> str | None:
    if not gui_display:
        return None
    toks = shlex.split(gui_display)
    for idx, tok in enumerate(toks):
        if tok == "-display" and idx + 1 < len(toks):
            return toks[idx + 1].split(",", 1)[0].strip()
        if tok.startswith("-display="):
            return tok.split("=", 1)[1].split(",", 1)[0].strip()
    return None


def check_gui_prereqs(arch: str | None = None, gui_display: str | None = None) -> int:
    target = normalize_arch(arch) or default_guest_arch()
    caps = probe_qemu_caps(target)
    binary = "qemu-system-aarch64" if target == "aarch64" else "qemu-system-x86_64"
    requested = _requested_display_backend(gui_display if gui_display is not None else os.environ.get("GUI_DISPLAY"))
    problems: list[str] = []
    if not caps["exe"]:
        problems.append(f"{binary} not found on PATH {_install_hint('gui')}")
    elif caps["probe_error"]:
        problems.append(f"failed to probe {caps['exe']}: {caps['probe_error']}")
    else:
        if not caps["has_virtio_gpu_pci"]:
            problems.append(
                f"{binary} is missing VirtIO-GPU PCI device (`virtio-gpu-pci`) {_install_hint('gpu')}"
            )
        if requested:
            all_displays = list(caps["gui_displays"]) + ["none", "curses"]
            if requested not in all_displays:
                found = ", ".join(caps["gui_displays"]) if caps["gui_displays"] else "none"
                problems.append(
                    f"{binary} does not support requested GUI_DISPLAY backend `{requested}` "
                    f"(available GUI backends: {found}) {_install_hint('gui')}"
                )
        elif not caps["local_gui_displays"]:
            found = ", ".join(caps["gui_displays"]) if caps["gui_displays"] else "none"
            problems.append(
                f"{binary} has no local GUI display backend (cocoa/gtk/sdl; found: {found}) "
                f"{_install_hint('gui')}"
            )
    if problems:
        for p in problems:
            print(f"[GUI PREFLIGHT FAIL] {p}", file=sys.stderr)
        return 1
    return 0


def run_doctor() -> int:
    ok = True
    target = default_guest_arch()
    print(f"[RUBY DOCTOR] Host environment discovery (host={platform.system()} {platform.machine()}, default_arch={target}):")

    ky = _find_tool("SAPPHIRE", "sapphire") or _find_tool("KYOGRE", "sapphire")
    hy = _find_tool("HYDRO", "hydro")
    if ky:
        print(f"  [OK  ] SAPPHIRE        = {ky}")
    else:
        print("  [FAIL] SAPPHIRE        = not found (set SAPPHIRE=... or build ../sapphire)")
        ok = False
    if hy:
        print(f"  [OK  ] HYDRO           = {hy}")
    else:
        print("  [FAIL] HYDRO           = not found (set HYDRO=... or build ../sapphire)")
        ok = False

    kahlua = ROOT / "user" / "kahlua" / "kahlua" / "kahlua_lib.asm"
    if kahlua.is_file():
        print(f"  [OK  ] submodule       = user/kahlua initialized")
    else:
        print("  [FAIL] submodule       = user/kahlua missing (run: git submodule update --init)")
        ok = False

    for arch, label in (("x86_64", "QEMU_X64"), ("aarch64", "QEMU_ARM64")):
        caps = probe_qemu_caps(arch)
        if caps["exe"] and caps["probe_error"]:
            sev = "FAIL" if arch == target else "WARN"
            print(f"  [{sev:4s}] {label:15s} = {caps['exe']} (probe failed: {caps['probe_error']})")
            if arch == target:
                ok = False
        elif caps["exe"]:
            gui_list = ", ".join(caps["gui_displays"]) if caps["gui_displays"] else "none"
            gpu_ok = bool(caps["has_virtio_gpu_pci"])
            accel = caps["accel_usable"]
            print(
                f"  [OK  ] {label:15s} = {caps['exe']} "
                f"(gui={gui_list}, accel={accel}, virtio-gpu-pci={'yes' if gpu_ok else 'NO'})"
            )
            if arch == target and not gpu_ok:
                print(f"  [WARN] virtio-gpu-pci  = missing in {label} {_install_hint('gpu')}")
            if arch == target and not caps["local_gui_displays"]:
                print(f"  [WARN] run-gui         = no local GUI backend in {label} {_install_hint('gui')}")
        elif arch == target:
            print(f"  [FAIL] {label:15s} = not found {_install_hint('gui')}")
            ok = False
        elif arch == "x86_64":
            print(f"  [WARN] {label:15s} = not found (required for x86_64 milestone tests) {_install_hint('gui')}")
        else:
            print(f"  [INFO] {label:15s} = not installed ({arch} runtime tests skipped)")

    ovmf_c, ovmf_v = find_ovmf()
    if ovmf_c:
        print(f"  [OK  ] OVMF            = {ovmf_c} / {ovmf_v or '(no vars)'}")
    else:
        print("  [WARN] OVMF            = not found (x86_64 UEFI tests need edk2-ovmf / ovmf)")

    aavmf_c, aavmf_v = find_aavmf()
    if aavmf_c:
        print(f"  [OK  ] AAVMF           = {aavmf_c} / {aavmf_v or '(no vars)'}")
    else:
        print("  [INFO] AAVMF           = not found (aarch64 UEFI tests skipped)")

    host_tools = ("codesign", "openssl") if sys.platform == "darwin" else ("ld", "openssl")
    for tool in host_tools:
        p = shutil.which(tool)
        if p:
            print(f"  [OK  ] {tool:15s} = {p}")
        elif tool == "codesign":
            print(f"  [FAIL] {tool:15s} = not found (required on macOS arm64 for ad-hoc Mach-O signing)")
            ok = False
        else:
            print(f"  [WARN] {tool:15s} = not found")

    print(f"  [OK  ] temp_root       = {temp_root() or tempfile.gettempdir()}")
    return 0 if ok else 1


def main() -> int:
    ap = argparse.ArgumentParser(description="Ruby cross-machine environment probe")
    ap.add_argument("--doctor", action="store_true", help="Print full host environment report")
    ap.add_argument("--check-toolchain", action="store_true", help="Verify sapphire/hydro match toolchain.toml")
    ap.add_argument("--check-gui", action="store_true", help="Verify QEMU GUI + VirtIO-GPU prereqs")
    ap.add_argument("--arch", default=None, help="Target guest arch for --check-gui (auto|x86_64|aarch64)")
    ap.add_argument("--display", default=None, help="Override GUI_DISPLAY string to validate")
    args = ap.parse_args()
    if args.check_toolchain:
        return check_toolchain()
    if args.check_gui:
        return check_gui_prereqs(args.arch, args.display)
    return run_doctor()


if __name__ == "__main__":
    sys.exit(main())
