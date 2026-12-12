# AGENTS.md — Ruby & Emerald Engineering Alignment

This file is the authoritative engineering contract for all coding agents working in this repository. Follow every rule below without exception.

---

## 1. Core Design Philosophy

> **"Userspace owns the work; the kernel owns the grants. Abstract notation, never machine behavior."**

Ruby is a from-scratch, bare-metal OS written in **Kyogre assembly** and **Hydro** (`x86_64` + `aarch64` parity). We deliberately refuse 40 years of C, GNU, GNOME, GTK, POSIX, and systemd cruft:
- No POSIX emulation (`fork()`, ambient root, POSIX signals, PTY/termios, `ioctl` sprawl).
- No systemd-style catch-all daemons, INI unit matrices, D-Bus, Fontconfig crawls, or XML/HTML tag-soup engines.
- No C-style coding, no duplicated logic, and no naming surprises.
- **Abstract Genuinely Useful Tools — Power Should Be an Always-Present Option, Not a Ritual:**
  - When a capability solves a real cross-cutting problem (adaptive anchored placement, linear-light shadows, vector rasterization, hardware wire codecs), factor it into **one reusable engine** shared across every primitive that benefits — never hand-roll ad-hoc copies per widget or per service.
  - Every everyday call must work cleanly with **sensible, zero-ceremony defaults**, while exposing full declarative power through **one consistent optional contract** across related APIs (learn it once, use it everywhere — e.g., the same optional `anchor` / `placement` / `fallback_placements` / `offset` / `flip` / `shift` / `padding` vocabulary across menus, tooltips, popovers, toasts, and dialogs).
- **Real-Hardware & Security-First Mandate:** All current and future development across the kernel, bootloaders, and userspace *must* be engineered with **real bare-metal hardware** and **adversarial security** in mind:
  - Always probe real hardware and firmware tables (ACPI `MADT`/`MCFG`/`HPET`/`FADT`/`SPCR`, bounds-checked FDT, PCIe ECAM, CPUID/`ID_AA64*` feature registers, `CTR_EL0`, UEFI GOP/GetTime) — **never** rely on hardcoded QEMU addresses, fixed dev RAM sizes, test values, or emulator-only shortcuts.
  - Design for >4 GiB RAM with MMIO/PCI holes, real multi-CPU SMP topologies, non-coherent DMA cache maintenance, real interrupt controllers (IOAPIC/MSI-X/x2APIC/GICv3 SPI/GICv2), and real silicon quirks.
  - Treat every Ring-3/EL0 boundary, syscall descriptor, handle slot, DMA offset, and SMP shared structure as hostile: snapshot before validate (TOCTOU-proof), check all integer arithmetic for wraparound, enforce strict capability rights and reference lifetimes, and zero-trust every user pointer and register value.
  - **0% Idle CPU** is an explicit, non-negotiable architectural goal: engineer tickless idle (`hlt`/`wfi` with nearest-deadline arming) and interrupt-driven I/O wakeups rather than periodic polling loops.

---

## 2. Canonical Ecosystem Naming (One Name Everywhere)

Every service, library, and `.app` uses **one consistent name** on disk, in manifests, in logs, and in source code:

| Component | Path / Artifact | Language | Single Responsibility |
| :--- | :--- | :--- | :--- |
| **Ruby** | `src/l0_abi`..`src/l5_sys` | Kyogre `.asm` | Bare-metal monolithic kernel (auditable stewardship, `0` RWX pages, `stack_max <= 12 KiB`) |
| **`overseer`** | `user/overseer/overseer.asm` → `overseer.exe` | Kyogre `.asm` | PID 1 init: reads `boot.toml`, opens raw hardware handles once, grants scoped capabilities, supervises top-level services, handles clean shutdown. **Never** a desktop launcher, app registry, or settings daemon. |
| **`storage`** | `user/gfs/` → `storage.exe` | Hydro + Kyogre `.asm` | Userspace CoW transactional filesystem (**GeodeFS / GFS v1**, `"GEODEFS1"`) & **Storage Protocol v1 (`"GSTOR001"`, OSP)** server over `BlockVolume` + `DmaBuf` + `ChannelEnd`/`VmObj` (`user/gfs/docs/`). |
| **`network`** | `user/network/` → `network.exe` | Kyogre `.asm` + Hydro | Userspace TCP/IP stack over `NetQueue` |
| **Emerald** | `user/emerald/` → `emerald.exe` | Hydro | Desktop session coordinator: runs in its own child `Job`, starts Porygon/Wingull/Pelipper/Terminal, launches `/Applications/*.app` bundles from `app.toml`, persists `/Settings/desktop.toml`. |
| **Porygon** | `user/emerald/porygon/` → `porygon.exe` | **Kyogre `.asm`** | Pure-CSD compositor & window manager: display lease, input seat, workspaces, tiling, Multitasking View, shadows, animations, Layer-Shell. **Zero built-in apps, zero server-side widgets.** |
| **VEX** | `user/vex/` (`sharkkhq/vex`) | **Kyogre `.asm`** | Authoritative **VEX v1.1** (Vector Exchange) static & animated vector format (`.vex`, `vex 1`), **VPK** (`VPK2`, `.vpk`) icon packer, SVG converter & linear-light analytic rasterizer (`docs/spec/13-vex-vector-format.md`). |
| **GLYF** | `user/glyf/` (`sharkkhq/glyf`) | Hydro + Kyogre `.asm` | Clean, portable **GLYF** font container & freestanding dual-arch converters (`TTF`/`OTF`/`WOFF1` → `.glyf`, `/System/Commands/glyf.exe`, `docs/spec/16-glyf-font-format.md`). |
| **Milotic** | `user/lib/milotic/` → `milotic.exe` | **Hydro** | Reusable client-side UI framework: **UIML** (quirk-free strict UI markup), scoped **CSS** (Flexbox/Grid + elementary 1:1 visual tokens), Pantheon standard components, drag-and-drop, and **Kahlua** app runner. |
| **Wingull** | `user/emerald/wingull/` → `wingull.exe` | Hydro | Top bar: dynamic transparency, Applications launcher popover, Date/Calendar, Quick Settings. |
| **Pelipper** | `user/emerald/pelipper/` → `pelipper.exe` | Hydro | Floating frosted-glass dock: drag-and-drop `.app` pinning, running dots, intellihide, Workspace Switcher. |
| **Klink** | `user/apps/klink/` → `/Applications/Settings.app` | Kahlua + UIML + CSS | Modular System Settings (icon-grid home + `BackButton` panes: Desktop, Displays, Network, System). |
| **Kahlua** | `user/kahlua/` | Hydro + Kyogre `.asm` | Embedded freestanding Lua 5.5 VM with instruction fuel metering for general-purpose `.app` development. |

---

## 3. Strict Language Stratum

1. **Pure Dual-Arch Kyogre Assembly (`.asm`) — All Foundational Layers:**
   - Kernel (`src/`), bootloaders (`boot/`), PID 1 (`user/overseer/`).
   - All core rendering & graphics (`user/lib/gfx/`: Retina Q16.16 math, 12-bit linear-light color, SDF/blur/shadow blitter, `FontService`, and **VEX v1**).
   - Desktop wire protocol & client surface transport (`user/lib/emerald/`).
   - **Porygon** compositor & window manager (`user/emerald/porygon/`).
2. **Hydro (`.hydro` → portable `.asm`) — Userspace Framework & Hot-Path Services:**
   - **Milotic** framework (UIML parser, Flex/Grid layout engine, scoped CSS engine, standard components, Kahlua bridge).
   - **Emerald** session coordinator, **Wingull**, **Pelipper**, and hot-path native apps (`Terminal.app` VT500 grid, `Code.app` text buffer).
3. **Kahlua (Lua 5.5) + UIML + CSS — General & Ergonomic Applications:**
   - General standalone `.app` bundles (`Settings.app`, `Files.app`, `Showcase.app`, utilities, third-party apps), hosted on the shared `milotic.exe` runner with zero per-app runtime duplication.

---

## 4. Use Kyogre's Ergonomics (No C-Style Coding, No Duplication)

Write **idiomatic Kyogre assembly** and **idiomatic Hydro** — never translate C habits into assembly:

- **Use Kyogre's structured constructs:**
  - Portable `do … end` blocks with ABI aliases (`let surface @ abi.arg0, width @ abi.arg1`), structured `if … elseif … else … end`, `while … do … end`, `repeat … until`, and checked `frame save abi.lr, …, locals(…) align 16`.
  - Typed layouts (`struct … layout=c`) with compile-time `assert Struct.SIZE == …` proofs.
  - Machine-checked `contract` blocks (`inputs`, `outputs`, `clobbers`, `stack_max`, `stack_net`) proven via `kyogre check --contracts --target sysv_x64,aapcs64`.
  - Reuse audited freestanding `std/` modules (`std/toml.asm`, `std/gfx/blit.asm`, `std/gfx/png.asm`, `std/compress/deflate.asm`, `std/str.asm`, `std/mem.asm`) instead of reimplementing parsing or decompression.
- **No C-style coding or prefix stutter:**
  - Never use cryptic C abbreviations (`ctx`, `wnd`, `btn`, `rc`, `sz`, `cb`, `lpstr`, `ioctl` magic bags, or bit-packed opaque payloads where named struct fields belong).
  - Never stutter module or type names onto symbols (`surface_draw_rounded_box`, `header_bar_add_button`, `win_present_damage`). Kyogre `import "…" as surface` and Hydro modules/methods already provide namespaces — use **descriptive, namespace-local names and type methods**: `surface.draw_rounded_box`, `vector.render_text`, `window.present_damage`, `header:add_button(...)`, `toast:show(...)`.
  - Always pass explicit bounded spans (`pointer + byte_length`), never assume null-terminated strings inside internal APIs.
  - Every public and internal API must be **plain English**, concise, and unambiguous.
- **Zero duplication:**
  - One canonical definition per wire struct, color ramp, font renderer, VEX engine, layout engine, and widget.
  - Shared read-only `VmObj` handles for system fonts (`fonts.glyf`), system icons (`icons.vpk`), and the `milotic.exe` executable image — never embed duplicate copies inside individual `.app` bundles.

---

## 5. Configuration, Packaging & Desktop Invariants

- **Plain-English Filesystem Layout (Zero Unix/Linux FHS Cruft):**
  - `/Applications/` — macOS-style `.app/` directory bundles (`app.toml`, `icon.vex`, plus `main.exe` or `view.uiml` + `style.css` + `main.lua`). `.app` suffixes are hidden in UI inside `/Applications/` while preserved on disk and outside `/Applications/`. Dropping a `.app/` bundle into `/Applications/` installs it; deleting it uninstalls it cleanly; dragging to Pelipper pins it.
  - `/Home/` (`Documents/`, `Downloads/`, `Pictures/`, `Projects/`) — user's personal space.
  - `/Settings/` — human-readable TOML configuration (`desktop.toml`, `startup.lua`), plus optional per-app subfolders (`/Settings/<AppName>/`) for apps needing multiple config files outside their bundle.
  - `/System/` — read-only OS core (`Commands/` for standalone CLI `.exe` binaries, `Fonts/` for system `.glyf` / `.ttf` fonts, `Shims/` for sandboxed storage shims, `Wallpapers/` for bundled system wallpapers).
  - `/Temp/` — system-level temporary scratch files.
  - `/Trash/` — plain-English Trash (zero Unix `.trash` dotfile).
  - `/Volumes/` — mounted external drives, partitions, archives, and network shares.
- **Human-readable TOML everywhere:** `boot.toml`, `app.toml`, `desktop.toml`, `network.toml` — parsed via one shared `std/toml.asm`. No ad-hoc custom config formats or INI files.
- **Shared Runtime Code, Independently Isolated Processes (Never Shared Failure Domains):**
  - Every Kahlua `.app` instance MUST execute in its **own independent `Proc`, `VmSpace`, `Job` quota, Kahlua heap, and handle table**.
  - Multiple Kahlua apps share only the immutable, sealed read-only executable `VmObj` of `milotic.exe` (sharing code pages without sharing failure domains, memory, or capability tables). A crash, OOM, or fuel exhaustion in one `.app` can never affect any other `.app`.
- **Strict Least-Privilege Capabilities:**
  - Every graphical `.app` starts with **only** Slot 3 (`H_APP_WINDOW`), Slot 4 (`H_APP_FONTS` RO), Slot 5 (`H_APP_ICONS` RO), and Slot 6 (`H_APP_BUNDLE` RO).
  - Any extra capability (`console_stream`, `storage_folder`, `shell_control`, `system_settings`, `system_telemetry`) must be declared in `app.toml` and explicitly granted by policy.
- **Finite UIML + Scoped CSS Scope (Anti-Browser-Creep Gate):**
  - **UIML** and **CSS** are strictly bounded by the finite grammar, tag table, selector syntax, property allowlist, and refusal ledger frozen in `docs/spec/15-milotic-uiml-and-css.md`. Adding any new tag, selector, or CSS property requires an explicit spec amendment and justification against the refusal ledger.
- **Visual & Interaction Standard:**
  - Genuine **1:1 elementary / Pantheon appearance** (CSD `HeaderBar` with close-left & maximize-right, 6pt/12pt HIG rhythm, crisp 1px translucent borders, dynamic transparent-to-black Wingull top bar, floating frosted Pelipper dock, Inter + Roboto Mono typography, upstream `elementary/icons` compiled to VEX v1 as a separate external GPL-3.0 data pack).
  - **Apple HIG ergonomics:** direct manipulation, drag-and-drop everywhere, release-inside button tracking, forgiving dialogs, plain-English copy.
  - **Aqua-named accents** (`Blue`, `Purple`, `Pink`, `Red`, `Orange`, `Yellow`, `Green`, `Graphite`) backed by calibrated `100 / 300 / 500 / 700 / 900` Light/Dark contrast ramps.
- **Minimal Resource Budgets:**
  - 0% idle CPU (`Port`-blocked loops), damage-only redraws & `IO_OP_PRESENT` with 2-credit frame pacing, pool-staged RO-VMO swaps (zero flicker), bounded arenas (zero per-token heap allocations), full Q16.16 live Retina scaling, and strict W^X **EXE** (`.exe`, emitted via `sapphire --emit exe` with the `EXE1` wire envelope from `sharkkhq/exe`, `0` RWX pages) across both `x86_64` and `aarch64`.

---

## 6. Multi-Repo Organization (`sharkkhq/*`) & Verification Discipline

- **Standalone Component & App Repositories (`sharkkhq/*`):**
  - Core components & apps live in dedicated repositories under `https://github.com/sharkkhq/*` mounted as git submodules (`user/gfs` → `sharkkhq/gfs`, `user/lib/gfx` → `sharkkhq/gfx`, `user/vex` → `sharkkhq/vex`, `user/glyf` → `sharkkhq/glyf`, `assets/emerald/icons` → `sharkkhq/icons`, `user/emerald` → `sharkkhq/emerald`, `user/lib/milotic` → `sharkkhq/milotic`, `user/apps/{terminal,code,files,klink,showcase,onboarding,calculator,monitor,viewer}` → matching `sharkkhq/*` repos, and `user/kahlua` → `sharkkhq/kahlua`).
  - On every wave/milestone: commit & push changes inside each modified `sharkkhq/*` submodule FIRST, then commit & push the updated submodule pointers in the root repo to `sharkkhq/ruby` (`origin`).
- Never claim green without running real commands: `make check`, `make all`, and relevant QEMU / host verification suites.
- Keep kernel `G0`–`G5` structural & safety gates (`stack_max <= 12 KiB`, `--no-simd`, `0` RWX pages, acyclic `L0`–`L5` DAG, zero-byte-on-import, stdlib isolation) passing on every change. Kernel LOC is tracked as stewardship telemetry rather than an artificial hard cap — keep complexity minimal, justified, and auditable without crippling real-hardware support or security.
- Always verify both `x86_64` and `aarch64` builds cleanly.
