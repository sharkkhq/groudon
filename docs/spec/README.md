# Ruby — Kernel Specification Suite (First Pass v0.1)

> *"Userspace owns the work; the kernel owns the grants. Hardware-shaped capabilities, not hardware control registers."*

This specification suite defines **Ruby**, a from-scratch, bare-metal monolithic kernel for `x86_64` and `aarch64` written in Kyogre assembly for the [SharkkHQ](https://github.com/sharkkhq) ecosystem (`ruby`, `emerald`, `kyogre`, `vex`, `glyf`, `gfs`, `milotic`). Every document below is normative for the v0.1 bring-up contract; cross-document invariants (object IDs, error codes, VA layout, register bindings, and verification gates) are frozen across the suite.

---

## 1. Specification Index

| # | Document | Scope & Owned Contracts |
| :---: | :--- | :--- |
| **01** | [Architecture & Capability Object Model](01-architecture-and-objects.md) | 12 public objects, `Handle`/rights, `proc_spawn`, ecosystem alignment, 18 canonical error codes |
| **02** | [Boot Protocol & Platform Bring-Up](02-boot-and-platform.md) | `RubyBootInfo` v1 (192 B), PIC UEFI PE32+ loaders, ~80 ms QEMU direct shims, static ACPI/DTB, kernel-owned SMP |
| **03** | [Memory Model, Virtual Layout & Zero-Overcommit VMM](03-memory-and-vmm.md) | Shared 48-bit VA map, RAM-only HHDM, dual-gate zero-overcommit, `VM_GUARD_BOTH`, alias-safe W^X, `DmaBuf` quarantine, PMM/slab, `ExFixupTable[]` |
| **04** | [Architecture HAL, Traps, Interrupts & SMP Scheduling](04-arch-hal-traps-and-scheduling.md) | `r15`/`x28` pinned `CpuLocal` + IRQ reload invariant, `TrapFrame`, `stack_max <= 12 KiB`, `no_simd` + eager FPU, `Job`-fair SMP scheduler, `(VmObj, offset)` futexes, zero POSIX signals / `FaultRecord` |
| **05** | [Unified Syscall ABI, SysPage, Ports & IPC](05-syscall-abi-ports-and-ipc.md) | 54 dual-arch syscalls, `(ret0, ret1)` tuple, 128 B `RubySysPage` SeqLock clock, `Port` completion/backpressure & SPSC SQ/CQ rings, `ChannelEnd`, `ByteStream`, zero-PTY `Console` |
| **06** | [Display Scanout, Input Events & Zero-Libc GPU](06-display-input-and-gpu.md) | `DisplayLease` vs `PresentEndpoint`, 32 B `Surface`, split feedback/release, 48 B `InputEvent` + overflow reset, `/System/Fonts`, 3-gate GPU security boundary aligned with `shader_ir` |
| **07** | [Storage, Transactional Filesystem & Userspace Networking](07-storage-fs-and-networking.md) | `BlockVolume` mediated SQ/CQ, single native CoW transactional **GeodeFS** (`GFS` v1) + **OSP**, `NetQueue` rings + single restartable userspace `network.exe` |
| **08** | [Kyogre Toolchain Strategy, `std/` Audit & Gap Matrix](08-kyogre-toolchain-and-gaps.md) | Single-image `--emit gex`/`--emit bin` W^X EXE/PE32+, `L0`–`L5` acyclic DAG, Kyogre `.asm` vs Hydro policy, freestanding `std/` audit, `GAP-K1`..`GAP-K8` |
| **09** | [Hardware Bring-Up Ladder, Milestones & Verification Gates](09-bringup-milestones-and-verification.md) | 5-rung hardware ladder, `M0`–`M8` measurable exit gates, `G0`–`G5`, `B1`–`B5` behavioral suites, `ktest` & Defogger CI |
| **10** | [Simplicity, Complexity Budget & Production Hardening](10-simplicity-and-complexity-budget.md) | Eliminated Linux/POSIX complexity, stewardship telemetry, explicit v1 refusal ledger, P0/P1 hardening contracts |
| **11** | [EXE (Ruby Executable) Binary Format Specification (v1)](11-exe-executable-format.md) | Simplified general-purpose W^X executable wrapper (`.exe`, `GEX1` wire envelope, `64 B` hdr, `<= 8` page-aligned segments, `<= 8` bounded extensions, `GEXF` envelope, Kyogre `--emit gex`) |
| **12** | [`overseer`: Bare-Metal PID 1 & Plain-English Service Supervision](12-overseer-bare-metal-init.md) | Non-systemd bare-metal PID 1 (`overseer.exe`): pre-wired capability grants, TOML `/boot.toml`, 8 control verbs, single `Port` loop over `Job`/`Proc`/`FaultRecord` |
| **13** | [VEX v1: Native Vector Exchange Format & VPK2 Packs](13-vex-vector-format.md) | Authoritative text `.vex` + binary `.vexb` vector format (`vex 1`), `.vpk` (`VPK2`) icon packs, Q32.16 integer math, linear-light analytic rasterization, strict resource profile |
| **14** | [Emerald Desktop Architecture, Protocol v1, Milotic UI & `.app` Bundles](14-emerald-architecture.md) | Clean-break desktop (`Porygon` Kyogre `.asm` compositor, `Milotic` UIML+CSS+Kahlua framework, `Wingull` panel, `Pelipper` dock, `Klink` settings, self-contained `.app` bundles) |
| **15** | [Milotic UIML & Scoped CSS Specification (v1)](15-milotic-uiml-and-css.md) | Finite, authoritative UIML grammar, tag table, Flex/Grid CSS property allowlist, layout rules, resource bounds, and anti-browser-creep refusal ledger |
| **16** | [GLYF: Clean, Portable Font Container Specification](16-glyf-font-format.md) | Clean little-endian `.glyf` font container (zero OpenType/TrueType gremlins, full Unicode runs, flat quadratic outlines, optional kerning & MTSDF, CRC32C) + native Kyogre converters (`sharkkhq/glyf`) |

---

## 2. Core Design Budgets & Release Gates

### Quantitative Invariants (Normative Ceilings)

| Invariant | Frozen Budget | Enforcement Mechanism |
| :--- | :---: | :--- |
| **Public Kernel Object Types** | `12` | Capability table & handle dispatcher (`01`, `10`) |
| **Canonical Error Codes** | `18` | Exhaustive `ERR_*` enum returned in `ret1` (`01`, `05`) |
| **Unified Dual-Arch Syscalls** | `54` | Single dispatch table `0x00..0x7F` on `x86_64` & `aarch64` (`05`) |
| **Worst-Case Kernel Stack** | `<= 12 KiB` | Whole-program `kyogre check --contracts` on `16 KiB` double-guarded stacks (`04`, `08`) |
| **v0.1 Kernel Complexity Ceiling** | `<= 30,000 LOC` | CI line-count gate across acyclic `L0`–`L5` source layers (`08`, `10`) |
| **RWX Pages (Kernel & User)** | `0` | W^X `PT_LOAD` verification + alias-safe `vmobj_seal_exec` (`03`, `08`) |
| **External Linker / Bootloader Deps** | `0` | 100% `kyogre --emit bin` for kernel, UEFI PE32+, and CI shims (`02`, `08`) |
| **QEMU Direct-Boot CI Turnaround** | `~80 ms` | Native PVH (`x86_64`) & FDT (`aarch64`) direct-boot shims (`02`, `09`) |

### Release Verification Gates (`G0`–`G5`)

| Gate | Name | Active | Normative Pass Requirement |
| :---: | :--- | :---: | :--- |
| **`G0`** | **Static Correctness** | `M0` | `kyogre check --target sysv_x64,aapcs64 --contracts` exits `0`; `no_simd` lint proves `0` vector opcodes outside `fpu.asm`; pinned `r15`/`x28` integrity; all `assert *.SIZE`/`*.OFF` pass (`08`). |
| **`G1`** | **Provable Stack Safety** | `M1` | Whole-program call-graph proof verifies `max(syscall_stack) + max(irq_stack) + 2 * sizeof(TrapFrame) <= 12 KiB` on `16 KiB` guarded stacks; zero recursion or VLAs (`04`, `09`). |
| **`G2`** | **Dual-Arch Parity** | `M0` | Every milestone `M0`–`M8`, `ktest` suite, and behavioral suite `B1`–`B5` passes identically on both `x86_64` and `aarch64` in CI before closing (`02`, `09`). |
| **`G3`** | **Memory & Privilege Hygiene** | `M1` | Zero `WX` pages anywhere; RAM-only HHDM (zero MMIO aliases); SMEP/SMAP & PAN/PXN/UXN active from `M1`; `copy_{from,to}_user` fault injection returns `ERR_FAULT` (`03`, `09`). |
| **`G4`** | **SMP Soundness** | `M3` | `-smp 4` QEMU stress passes on `x86_64` and weakly-ordered `aarch64` (TCG + KVM): `0` deadlocks, `0` lock-order inversions, `0` lost wakeups, `0` data corruption (`04`, `09`). |
| **`G5`** | **Complexity & Sovereignty** | `M0` | Kernel stays `<= 30,000 LOC` across acyclic `L0`–`L5` layers; `0` external linkers, `0` third-party bootloaders, `0` libc, `0` v1 refusal-ledger regressions (`08`, `10`). |

---

## 3. Multi-Model Co-Design & Cross-Review Synthesis

This specification suite was co-designed and adversarially cross-reviewed across **Gemini 4 Neon**, **GPT-6.2 Astra**, and **GPT-6.2 Sol**. Every major structural hazard was resolved before `M0` coding began:

| Domain | Hazard Eliminated During Cross-Review | Locked Architectural Breakthrough |
| :--- | :--- | :--- |
| **Capability & Memory Safety** | Ambient root authority, `fork()` CoW spikes, OOM killer, W^X alias bypass, DMA use-after-free on wedged hardware | 12 orthogonal objects + 18 error codes, atomic `proc_spawn`, dual-gate zero-overcommit (`Job` + PMM), alias-safe `vmobj_seal_exec`, and `DmaBuf` frame quarantine (`01`, `03`) |
| **Dual-Arch Boot & VA Map** | Firmware lock-in, slow ISO-only CI, ARMv8 `Normal-WB`/`Device-nGnRnE` aliasing, kernel PML4 sync races | PIC UEFI PE32+ + ~80 ms PVH/FDT shims converging on one 192 B `RubyBootInfo` v1 at `-2 GiB`, **RAM-only HHDM**, and pinned upper-half L3 roots (`02`, `03`) |
| **Traps, Stacks & Linker Elimination** | `.percpu`/`.ex_table` linker-script fragility, clobbered per-CPU register on IRQ, silent stack overflow, POSIX signal reentrancy | Flat `CpuLocal[MAX_CPUS]` pinned in `r15`/`x28` with mandatory IRQ reload invariant, static `ExFixupTable[]`, `stack_max <= 12 KiB` static proof, `no_simd` + eager FPU, and `FaultRecord` on `Port` (`04`, `05`, `08`) |
| **Display, Input & GPU** | Compositor/fullscreen ABI fork, dishonest frame pacing, unbounded input queues, unverified GPU command/DMA exposure | `DisplayLease` vs `PresentEndpoint` over one 32 B `Surface` (split `PresentationFeedback`/`BufferRelease`), 48 B `InputEvent` + overflow reset, and 3-gate GPU boundary aligned with `shader_ir` (`06`) |
| **Storage & Networking** | Shared NVMe SQ `mmap` breaking LBA isolation, multi-FS bloat, in-kernel TCP/IP attack surface | Mediated zero-copy `BlockVolume` SQ/CQ, single native CoW transactional `GFS`, and single restartable userspace `netd` over `NetQueue` rings (`07`) |
| **Kyogre Toolchain Grounding** | Blocking bring-up on unbuilt compiler features or broken `std/` assumptions | Single-image `kyogre --emit bin` with whole-program `--contracts` + `--prune`, symbol-verified freestanding `std/` audit, Hydro deferred to Phase 1b (`M7`), and `GAP-K1`..`GAP-K8` each paired with an immediate bring-up workaround (`08`) |

---

## 4. Source Layering (`L0`–`L5` Acyclic DAG)

Ruby enforces a strict acyclic six-layer module hierarchy with zero-byte-on-import hygiene (`08-kyogre-toolchain-and-gaps.md`):

| Layer | Directory | Ownership |
| :---: | :--- | :--- |
| **`L0`** | `src/l0_abi/` | Constants, 18 canonical error codes, `RubyBootInfo`, `RubySysPage`, `Handle`, syscall numbers, wire structs (**0 bytes emitted**) |
| **`L1`** | `src/l1_hal/` | `arch/{x86_64,aarch64}/` boot entry, paging/TLB, traps/IRQs, APIC/GICv3, timers, `uaccess.asm` (`ExFixupTable[]`), `fpu.asm`, SMP trampolines |
| **`L2`** | `src/l2_mm/` | PMM buddy + per-CPU magazines, VMM (`VmSpace`/`VmObj`/`DmaBuf`), slab/arena wrappers, dual-gate zero-overcommit, DMA quarantine |
| **`L3`** | `src/l3_core/` | `Job`, `Proc`, `Thread`, `CpuLocal` (`r15`/`x28`), `Job`-fair SMP scheduler, futexes, handle table, `Port`, `ChannelEnd`, `ByteStream` |
| **`L4`** | `src/l4_dev/` | PCIe/IOMMU/SMMU, VirtIO 1.x, NVMe, xHCI/HID, GOP/display, RDNA GPU, mediated `BlockVolume`, `GFS` transactional FS, `NetQueue` |
| **`L5`** | `src/l5_sys/` | Unified 54-syscall dispatch table, `proc_spawn`/ELF64 loader, `ktest` harness |
| **Root** | `src/spine.asm` | Single-image W^X ELF64 composition root importing `L0`–`L5` (zero cycles) |

> **Zero-Byte-On-Import:** Importing any module emits `0` bytes at the import site; all code and data live in named `region` blocks composed deterministically by `src/spine.asm`.

---

## 5. Recommended Reading Order

- **Core architecture & binary ABI:** `01` → `05` → `03` → `04`
- **Subsystem & ecosystem integration (Rotom / Regigigas):** `06` → `07`
- **Boot, toolchain, verification & complexity governance:** `02` → `08` → `09` → `10`
