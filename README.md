# Ruby

From-scratch, bare-metal monolithic OS and **Emerald** desktop environment for `x86_64` and `aarch64`, written in **Kyogre assembly** and **Hydro** for the [SharkkHQ](https://github.com/sharkkhq) ecosystem (`ruby`, `emerald`, `kyogre`, `vex`, `glyf`, `gfs`, `gfx`, `milotic`, `kahlua`).

> **Repository:** [`sharkkhq/ruby`](https://github.com/sharkkhq/ruby) — dual-arch W^X **EXE** binaries (`.exe`, built via `sapphire --emit exe` using the `EXE1` envelope from [`sharkkhq/exe`](https://github.com/sharkkhq/exe)), **GeodeFS** (`GFS` v1 `"GEODEFS1"` + OSP Storage Protocol v1), **Emerald** desktop (Porygon, Wingull, Pelipper, Milotic UIML + CSS + Kahlua), **VEX** (`.vex`) + **VPK** (`.vpk`) vectors, and **GLYF** (`.glyf`) fonts.

---

## Architectural Thesis

> *"Userspace owns the work; the kernel owns the grants. Hardware-shaped capabilities, not hardware control registers."*

Ruby exists to **facilitate building the entire userspace directly on bare metal**, not to sit between software and silicon as a legacy POSIX/Linux compatibility bureaucracy.

- **Preparing work** stays in ordinary userspace memory with native instructions and zero syscalls: rasterizing pixels and VEX vectors, laying out UIML + scoped CSS, decoding GLYF fonts/keymaps, assembling GPU command streams, and formatting protocol frames.
- **Authorizing effects** crosses into the kernel through minimal, orthogonal capabilities: submitting DMA, transferring handles, committing persistent storage, enforcing `Job` memory budgets, and managing hardware isolation.
- **Architecture test:** *A backend gets faster without the application changing its contract*—whether **Emerald / Porygon** moves from UEFI GOP to VirtIO-GPU to native scanout/compositing, or **GeodeFS** moves from VirtIO-Blk to NVMe.

---

## Architectural Highlights

- **12 Orthogonal Capabilities:** Explicit per-process `Handle` + rights bitmasks, `Job` resource trees, atomic `proc_spawn`, 18 canonical error codes, zero ambient root authority, and zero POSIX signals (exceptions deliver typed `FaultRecord` packets on a `Port`).
- **True `x86_64` / `aarch64` Parity:** Identical 48-bit canonical virtual layout (`-2 GiB` kernel image), one 192 B `RubyBootInfo` v1 boot contract, 54 unified syscalls returning `(ret0, ret1)`, and one 128 B read-only `RubySysPage` SeqLock clock.
- **Zero-Overcommit VMM & DMA Safety:** Dual-gate admission (`Job` quota + PMM frames) so committed anonymous memory never OOM-faults on touch, `VM_GUARD_BOTH`, RAM-only HHDM, alias-safe W^X (`vmobj_seal_exec`, `0` RWX pages), and `DmaBuf` frame quarantine on unquiesceable hardware loss.
- **Statically Bounded Execution:** `r15`/`x28` pinned `CpuLocal` with mandatory IRQ reload invariant, integer-only kernel (`no_simd` + eager FPU), zero nested IRQs, static `ExFixupTable[]`, and whole-program `kyogre check --contracts` proofs enforcing `stack_max <= 12 KiB` on 16 KiB guarded stacks.
- **Emerald Desktop Environment:** Pure-CSD **Porygon** compositor in Kyogre `.asm`, **Wingull** top bar, **Pelipper** frosted dock, **Milotic** UI framework (finite **UIML** + scoped CSS + embedded **Kahlua** Lua 5.5 runner), **VEX** (`.vex`) / **VPK** (`VPK2`, `.vpk`) vector graphics, and **GLYF** (`.glyf`) fonts.
- **Focused Storage & Userspace Networking:** One native CoW transactional filesystem (**GeodeFS / GFS**, `"GEODEFS1"`) served over **OSP** (`"GSTOR001"`) with atomic multi-file commits, and zero in-kernel TCP/IP—one restartable userspace `network.exe` per namespace over `NetQueue` rings.
- **Zero-Dependency Single-Image Build:** Built 100% with `sapphire` (`--emit exe` / `--emit bin`) and `hydro`, emitting W^X `.exe` (`EXE1`) kernel and userspace images, PIC UEFI PE32+ loaders, and ~80 ms QEMU direct-boot CI shims with zero external linker or bootloader dependencies.

---

## Key Design Budgets & SharkkHQ Ecosystem

| Budget / Metric | Frozen Target | Enforcement |
| :--- | :---: | :--- |
| **Public Objects / Errors / Syscalls** | `12` / `18` / `54` | Single frozen binary ABI across `x86_64` & `aarch64` (`01`, `05`) |
| **Proven Kernel Stack / Guarded Slot** | `<= 12 KiB` / `16 KiB` | Whole-program `kyogre check --contracts` (`04`, `08`) |
| **RWX Pages / External Linker Deps** | `0` / `0` | Acyclic `L0`–`L5` DAG & W^X `--emit gex` (`03`, `08`, `10`, `11`) |
| **QEMU Direct CI / Idle CPU** | `~80 ms` / `0%` | Native PVH/FDT shims, PIC UEFI PE32+, tickless `hlt`/`wfi` (`02`, `04`) |

- **`kyogre` & `hydro`:** Compile the kernel, PIC UEFI loaders, CI shims, and userspace `.exe` binaries (`--emit gex` / `--emit bin`), enforce stack/SIMD/pin contracts, and supply audited freestanding `std/` modules.
- **`emerald` & `milotic`:** Full bare-metal desktop running directly on `DisplayLease`/`PresentEndpoint` (`32 B Surface`), `48 B InputEvent`, shared RO `fonts.glyf` and `icons.vpk`, and zero-PTY `Console` without DRM/Wayland/X11/evdev/xkb.
- **`gfs` (GeodeFS) & `vex` / `glyf`:** Standalone dual-arch freestanding storage, vector, and font toolchains (`sharkkhq/gfs`, `sharkkhq/vex`, `sharkkhq/glyf`).

### Explicit v1 Non-Goals

- **No POSIX/Linux emulation:** No `fork()`, ambient root, POSIX signals, PTY/termios line discipline, or `ioctl` sprawl.
- **No hidden kernel bloat:** No memory overcommit / OOM killer, no in-kernel TCP/IP stack, no multi-filesystem VFS matrix, and no external linker or bootloader dependencies.

---

## Specification Suite

Read the full normative index, release gates (`G0`–`G5`), and co-design synthesis in [`docs/spec/README.md`](docs/spec/README.md).

| # | Specification | Focus |
| :---: | :--- | :--- |
| **01** | [Architecture & Capability Object Model](docs/spec/01-architecture-and-objects.md) | 12 objects, handles/rights, `proc_spawn`, 18 error codes |
| **02** | [Boot Protocol & Platform Bring-Up](docs/spec/02-boot-and-platform.md) | `RubyBootInfo` v1, PIC UEFI PE32+, ~80 ms QEMU shims, SMP |
| **03** | [Memory Model, Virtual Layout & Zero-Overcommit VMM](docs/spec/03-memory-and-vmm.md) | 48-bit VA map, RAM-only HHDM, W^X, `DmaBuf` quarantine, PMM/slab |
| **04** | [Architecture HAL, Traps, Interrupts & SMP Scheduling](docs/spec/04-arch-hal-traps-and-scheduling.md) | Pinned `CpuLocal`, `stack_max <= 12 KiB`, `Job`-fair scheduler, futexes |
| **05** | [Unified Syscall ABI, SysPage, Ports & IPC](docs/spec/05-syscall-abi-ports-and-ipc.md) | 54 syscalls, `RubySysPage`, `Port` SQ/CQ rings, IPC & `Console` |
| **06** | [Display Scanout, Input Events & Zero-Libc GPU](docs/spec/06-display-input-and-gpu.md) | `DisplayLease`/`PresentEndpoint`, `Surface`, `InputEvent`, 3-gate GPU |
| **07** | [Storage, Transactional Filesystem & Userspace Networking](docs/spec/07-storage-fs-and-networking.md) | Mediated `BlockVolume`, native CoW **GeodeFS** (`GFS`), **OSP**, `NetQueue` + `network.exe` |
| **08** | [Kyogre Toolchain Strategy, `std/` Audit & Gap Matrix](docs/spec/08-kyogre-toolchain-and-gaps.md) | `--emit gex`/`--emit bin`, `L0`–`L5` DAG, `std/` audit, `GAP-K1`..`GAP-K8` |
| **09** | [Hardware Bring-Up Ladder, Milestones & Verification Gates](docs/spec/09-bringup-milestones-and-verification.md) | 5-rung hardware ladder, `M0`–`M8`, `G0`–`G5`, `B1`–`B5`, Defogger CI |
| **10** | [Simplicity, Complexity Budget & Production Hardening](docs/spec/10-simplicity-and-complexity-budget.md) | Stewardship telemetry, refusal ledger, P0/P1 hardening |
| **11** | [EXE (Ruby Executable) Binary Format (v1)](docs/spec/11-exe-executable-format.md) | Trimmed general-purpose W^X executable format (`.exe`, `GEX1` wire envelope), Kyogre `--emit gex` |
| **12** | [Overseer Bare-Metal Init & Service Supervision](docs/spec/12-overseer-bare-metal-init.md) | PID 1 `overseer.exe`, `boot.toml`, hardware handle grants, supervision |
| **13** | [VEX (Vector Exchange) Format & VPK2 Icon Packs (v1.1)](docs/spec/13-vex-vector-format.md) | `.vex` (`vex 1`) static & animated vectors, `.vpk` (`VPK2`) icon archives, linear-light rasterizer |
| **14** | [Emerald Desktop Architecture](docs/spec/14-emerald-architecture.md) | Porygon compositor, Wingull bar, Pelipper dock, session coordinator, `.app` bundles |
| **15** | [Milotic UI Framework: UIML & Scoped CSS](docs/spec/15-milotic-uiml-and-css.md) | Finite UIML grammar, scoped CSS allowlist, refusal ledger, Kahlua bridge |
| **16** | [GLYF Font Container & Converter Toolchain](docs/spec/16-glyf-font-format.md) | `.glyf` portable font container, dual-arch `TTF`/`OTF`/`WOFF1` converters |

---

## Bring-Up Roadmap (`M0`–`M8`)

| Milestone | Exit Deliverable |
| :---: | :--- |
| **`M0`** | **Dual-Arch Higher-Half Heartbeat** — `x86_64` PVH + `aarch64` FDT shims → `kmain` @ `0xFFFF_FFFF_8000_0000`, `RubyBootInfo` v1, early serial |
| **`M1`** | **Memory, Traps & Static Stack Proofs** — PMM buddy, W^X 4-level VMM, RAM-only HHDM, `VM_GUARD_BOTH`, IDT/`VBAR_EL1`, timers, `ExFixupTable[]`, `G1` `<= 12 KiB` proof, `ktest` |
| **`M2`** | **Self-Contained UEFI Bootloaders** — PIC `BOOTX64.EFI` & `BOOTAA64.EFI` (`std/pe64_exe.asm`) boot identical `ruby.exe` under OVMF/AAVMF with GOP console |
| **`M3`** | **SMP & Pinned `CpuLocal`** — `INIT`–`SIPI`–`SIPI` & PSCI `CPU_ON`, `r15`/`x28` reload invariant, per-CPU magazines/slabs, TLB shootdown IPIs (`G4`) |
| **`M4`** | **Job-Fair Scheduler & First Userspace** — `Job`/`Proc`/`Thread`, `proc_spawn` + `.exe` (`GEX1`) loader from `initrd`, `RubySysPage`, 54-syscall ABI, `(VmObj, offset)` futexes, `FaultRecord`, `B3` |
| **`M5`** | **Capabilities, Ports, IPC & `Console`** — handle attenuation, zero-drop `Port`, `ChannelEnd`, `ByteStream`, zero-PTY `Console` pairing, `B4` race suite |
| **`M6`** | **Full QEMU I/O, GeodeFS, Display & `network.exe`** — PCIe/MSI-X, VirtIO 1.x suite, `BlockVolume`, GeodeFS transactions, `DisplayLease`/`PresentEndpoint`, `network.exe` 2-guest socket — `B1`/`B2`/`B5` |
| **`M7`** | **Direct-Hardware Userspace & Hydro Pilot** — mapped SPSC SQ/CQ `Port` rings benchmarked vs `port_submit_batch`; first portable `L2`–`L5` subsystem migrated to Hydro |
| **`M8`** | **Real Silicon Bring-Up & v0.1 Release** — UEFI cold boot on real `x86_64` & `aarch64` hardware (NVMe, xHCI USB 3.0 + HID, e1000e, RTC, CSPRNG); all `G0`–`G5` & `B1`–`B5` green |

---

## License

MIT License — see [`LICENSE`](LICENSE).
