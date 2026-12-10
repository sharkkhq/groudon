# 09 — Hardware Bring-Up Ladder, Milestones & Verification Gates

> **Core Contract:** Every Ruby milestone (`M0`–`M8`) closes only when both `x86_64` and `aarch64` pass automated static contract proofs (`G0`–`G1`), dual-arch CI parity (`G2`–`G5`), hardware-rung checks, and adversarial behavioral suites (`B1`–`B5`)—zero hand-waved bring-up and zero untested silicon leaps.

---

## 1. Top-Level Release Gates (`G0`–`G5`)

Once activated by its introducing milestone, a release gate is permanently mandatory on every commit. No milestone may close while any active gate is red on either architecture, and all six gates must pass with zero waivers to ship v0.1 (`M8`).

| Gate | Name | Active | Exact Measurable Pass Criterion | Enforcement Mechanism |
| :---: | :--- | :---: | :--- | :--- |
| **`G0`** | **Static Correctness** | `M0` | `kyogre check --target sysv_x64,aapcs64 --contracts` exits `0`; `no_simd` lint proves `0` vector opcodes outside `arch/*/fpu.asm`; pinned `r15`/`x28` never clobbered; all `assert *.SIZE` and `*.OFF` pass (`08-kyogre-toolchain-and-gaps.md`). | Pre-boot CI static step (`< 2 s`) |
| **`G1`** | **Provable Stack Safety** | `M1` | Whole-program static call-graph proof verifies `max(syscall_stack) + max(irq_stack) + 2 * sizeof(TrapFrame) <= 12 KiB` (`12_288 B`) on 16 KiB mapped kernel stacks with 4 KiB unmapped bottom guard (`04-arch-hal-traps-and-scheduling.md`); zero recursion or VLAs. | `kyogre check --contracts` + `ktest` guard-page abort check |
| **`G2`** | **Dual-Arch Parity** | `M0` | Every active milestone (`M0`–`M8`), every active `ktest` suite, and every active behavioral suite (`B3` from `M4`, `B4` from `M5`, `B1`/`B2`/`B5` from `M6`) passes identically on both `x86_64` and `aarch64` in CI before the milestone closes—zero single-arch lead. | Mandatory dual-arch CI matrix |
| **`G3`** | **Memory & Privilege Hygiene** | `M1` | Zero `WX` pages in ELF `PT_LOAD` segments or runtime page tables; RAM-only HHDM (zero MMIO aliases); `CR4.SMEP\|SMAP`, `EFER.NXE`, `CR0.WP` (`x86_64`) and `PAN`/`PXN`/`UXN` (`aarch64`) active from `M1`; `copy_{from,to}_user` fault-injection tests return `ERR_FAULT` (`03-memory-and-vmm.md`). | Post-build W^X inspector + `ktest` PTE walker & fault injection |
| **`G4`** | **SMP Soundness** | `M3` | 4-core QEMU SMP stress (`-smp 4`) runs ≥30 s per PR and ≥10 min nightly on `x86_64` and weakly-ordered `aarch64` (TCG + KVM where available): `0` deadlocks, `0` lock-order inversions, `0` lost wakeups, `0` data corruption. | `-smp 4` stress runner + debug lock-order graph verifier |
| **`G5`** | **Complexity & Sovereignty** | `M0` | Every subsystem stays within `10-simplicity-and-complexity-budget.md` LOC ceilings; `0` external linkers in primary `--emit bin` build, `0` third-party bootloaders, `0` libc, `0` forbidden `std/` imports (`08-kyogre-toolchain-and-gaps.md`). | CI LOC budget + acyclic layer DAG lint |

### Gate Hardening & Failure Discipline
- **Stack Headroom (`G1`):** `2 * sizeof(TrapFrame)` consumes `384 B` on `x86_64` and `608 B` on `aarch64`, leaving `>= 4 KiB` hard reserve above the `12 KiB` proof ceiling so emergency diagnostics never triple-fault (`04-arch-hal-traps-and-scheduling.md`).
- **Lock-Order Verification (`G4`):** Debug builds assert the strict global lock hierarchy (`Job -> Proc -> VmSpace -> VmObj -> Port -> WaitQueue -> CpuLocal.runq_lock -> PhysAlloc`) on every `SpinLock` acquisition; any inversion immediately panics and fails CI.
- **No Waiver Roll-Forward:** Regressing an earlier gate (`G0`–`G5`) automatically blocks PR merge even if the target milestone's new tests pass.

---

## 2. Five-Rung Hardware Bring-Up Ladder

Ruby climbs one hardware complexity rung at a time. Each rung isolates a distinct risk class (boot/MMU, full I/O loop, real x86-64 silicon/IOMMU, non-coherent ARM64 DMA/SMMU, and GPU acceleration) before advancing.

| Rung | Target Platform | Hardware Surface Brought Up | Key Engineering Rule & Exit Proof |
| :---: | :--- | :--- | :--- |
| **Rung 1** | **QEMU Q35/OVMF** (`x86_64`) & **QEMU `virt`** (`aarch64`) | Direct CI shims + UEFI (`BOOTX64.EFI`/`BOOTAA64.EFI`), serial (`NS16550`/`PL011`), LAPIC/IOAPIC & GICv3/ITS, TSC-deadline & Generic Timer, `INIT`–`SIPI`–`SIPI` & PSCI `CPU_ON`, **modern VirtIO 1.x PCI** on **both** arches. | Modern VirtIO PCI on both arches eliminates maintaining two separate transports (`virtio-mmio` vs `virtio-pci`) during bring-up; both boots produce identical `RubyBootInfo` v1 (`02-boot-and-platform.md`). |
| **Rung 2** | **Complete QEMU I/O Loop** | UEFI GOP, VirtIO-GPU 2D, VirtIO-Input (kbd/tablet), VirtIO-Blk, VirtIO-Net, VirtIO-RNG, `initrd.lz4`, `GFS`, restartable `netd` (`06-display-input-and-gpu.md`, `07-storage-fs-and-networking.md`). | Full userspace stack runs end-to-end (Rotom direct + 2-window compositor, Regigigas HTTP/WS + `GFS` transactions + CPU compute fallback) before touching physical silicon. |
| **Rung 3** | **One Real `x86_64` Desktop** | Fixed UEFI desktop: ACPI `MADT`/`MCFG`/`HPET`/`FADT`/`DMAR` (Intel VT-d) or `IVRS` (AMD-Vi), PCIe ECAM + MSI-X, NVMe (`BlockVolume`), xHCI USB HID, one known wired NIC (Intel I210 / e1000e), UEFI GOP. | **Zero legacy PIC, PIT, or PS/2 dependency.** Proves real VT-d/AMD-Vi DMA translation, NVMe `BLOCK_OP_FLUSH`/`BLOCK_F_FUA` media durability, and GOP scanout on physical hardware. |
| **Rung 4** | **One Real `aarch64` Platform** | Fixed UEFI/SBSA-class board with PCIe, reachable UART serial, GICv3 + ITS, PSCI, SMMUv3 (`IORT`), known NVMe, xHCI USB HID, and wired NIC. | Explicitly verifies **non-coherent DMA cache visibility** (`dmabuf_sync` `dc cvac`/`dc ivac`) and SMMUv3 teardown + page quarantine (`03-memory-and-vmm.md`) **before** attempting phone-class SoCs. |
| **Rung 5** | **Accelerate a Fixed Target** | One fixed AMD RDNA2/RDNA3 compute engine + pinned firmware (clearing the 3-part GPU Security Gate in `06-display-input-and-gpu.md`), then native AMD DCN display output; Adreno A7xx as a separate SoC port. | `GPU_SUB_RAW_PACKETS` remains locked behind the kernel-checked command subset until Unprivileged-Queue Confinement, Fixed VMID/PASID, and Adversarial Fault/Reset tests pass 100%. |

### Real-Silicon Guardrails & Deferred Scope
- **Mandatory Hardware Bring-Up Prerequisites (Rungs 3–5):** Every real-hardware target MUST provide (1) reachable hardware serial (`NS16550`/`PL011`) for early `[BOOT-FAIL]`/panic capture, (2) pinned firmware/BIOS revision recorded in the bring-up manifest, and (3) reproducible cold-boot power-cycle automation for `GFS` crash tests.
- **Explicitly Deferred Past v0.1 (`10-simplicity-and-complexity-budget.md`):** Laptop breadth—ACPI AML interpreters, S3/S0ix suspend/resume, Wi-Fi/Bluetooth firmware blobs, battery/EC controllers, and I2C HID touchpads—is out of scope until Rungs 1–5 are green.

---

## 3. Phased Bring-Up Milestones (`M0`–`M8`)

Each milestone maps to its blocking Kyogre toolchain gaps (`GAP-K1`..`GAP-K8`, `08-kyogre-toolchain-and-gaps.md`), required release gates (`G0`–`G5`), hardware rung, and machine-checked exit criteria across both `x86_64` and `aarch64`:

| Milestone | Rung / Gaps | Deliverable Scope | Required Gates | Measurable Exit Criteria (Both Arches) |
| :---: | :---: | :--- | :---: | :--- |
| **`M0`** | Rung 1 / `GAP-K1`, `GAP-K2` | **Dual-Arch Higher-Half Heartbeat** — `boot/direct/{x86_64_pvh,aarch64_fdt}.asm` + `kmain` @ `0xFFFF_FFFF_8000_0000`, `RubyBootInfo` v1 validation, early serial, `spine.asm` `--emit gex`. | `G0`, `G2`, `G5` | Direct shims boot QEMU in `< 200 ms`, emit deterministic `[RUBY] M0 OK arch=...` serial banner, exit cleanly, and pass `kyogre check` in `< 2 s` CI (`02-boot-and-platform.md`). |
| **`M1`** | Rung 1 / `GAP-K3`, `GAP-K4` | **Memory, Traps & Static Stack Proofs** — PMM buddy (`order 0..10`), W^X 4-level VMM, RAM-only HHDM, `VM_GUARD_BOTH`, IDT/`VBAR_EL1`, LAPIC/GICv3 timer, `std/slab.asm` + `std/arena.asm`, `ExFixupTable[]`, `ktest` core. | `G0`–`G3`, `G5` | `ktest --suite=m1` passes 100%: buddy coalescing stress, PTE W^X & zero-MMIO-in-HHDM audit, SMEP/SMAP & PAN/PXN/UXN checks, `copy_{from,to}_user` fault injection → `ERR_FAULT`, timer IRQ accuracy within `±1 ms`, and `G1` `<= 12 KiB` proof green (`03-memory-and-vmm.md`, `04-arch-hal-traps-and-scheduling.md`). |
| **`M2`** | Rung 1 / `GAP-K5` | **Self-Contained UEFI Bootloaders** — `BOOTX64.EFI` & `BOOTAA64.EFI` via `std/pe64.asm` (100% PIC + minimal `.reloc`, `Subsystem = 10`), ESP load of `ruby.exe` + `initrd.lz4`, GOP console, `ExitBootServices()` retry loop. | `G0`–`G3`, `G5` | Byte-identical `ruby-{x64,arm64}.exe` boots under OVMF & AAVMF VVFAT with GOP linear framebuffer active, `0` UEFI Runtime Services calls post-exit, and `ktest --suite=m2` proving `RubyBootInfo` v1 parity with `M0` direct shims (`02-boot-and-platform.md`). |
| **`M3`** | Rung 1 / `GAP-K6`, `GAP-K7` | **SMP & Pinned `CpuLocal`** — `INIT`–`SIPI`–`SIPI` (`x86_64`) & PSCI `CPU_ON` (`aarch64`), `CpuLocal[MAX_CPUS]` pinned in `r15`/`x28` with mandatory IRQ reload, per-CPU page/slab magazines, `TLB_SHOOTDOWN` & `RESCHED` IPIs. | `G0`–`G5` | `-smp 4` brings all 4 CPUs online within `500 ms` on both arches; `ktest --suite=m3` completes 100k cross-CPU `SpinLock`/magazine/TLB-shootdown ops + deliberate `r15`/`x28` clobber-under-IRQ torture with `0` faults or deadlocks (`04-arch-hal-traps-and-scheduling.md`). |
| **`M4`** | Rung 1 / — | **Job-Fair Scheduler & First Userspace** — `Job`/`Proc`/`Thread`, `proc_spawn` + ELF64 loader from `initrd.lz4`, `RubySysPage` (`0x0000_7FFF_FFFF_0000`), `syscall`/`svc #0` dual-return ABI, `(VmObj, offset)` futexes, `FaultRecord`. | `G0`–`G5`, `B3` | Ring-3 / EL0 test binary loaded from `initrd.lz4` verifies `RubySysPage` SeqLock clock monotonicity, job-fair 50/50 CPU split (`±5%`) between a 32-thread `Job` and a 1-thread `Job` pinned to one contended CPU (and on unpinned 4-core work-conserving SMP, the 1-thread `Job` receives its full 1 core unstarved while the 32-thread `Job` utilizes remaining cores), `VM_GUARD_BOTH` + `B3` zero-overcommit, cross-VA futexes, and `PROC_HALT` `FaultRecord` latching (`05-syscall-abi-ports-and-ipc.md`). |
| **`M5`** | Rung 1–2 / — | **Capabilities, Ports, IPC & `Console`** — `Handle` monotonic attenuation (`RIGHT_*`), `Port` admission reservation & coalescing, `port_timer`, `port_cancel`, `ChannelEnd` move-on-enqueue, `ByteStream` half-close, `Console` pairing. | `G0`–`G5`, `B3`, `B4` | `B4` lifecycle/completion race suite passes 100% on `-smp 4` both arches; Rotom headless/console test spawns child via `proc_spawn`, sends `CON_RESIZE`, drains nonblocking `ByteStream` flood without deadlock, and observes child `FaultRecord` on exit (`01-architecture-and-objects.md`, `05-syscall-abi-ports-and-ipc.md`). |
| **`M6`** | Rung 2 / — | **Full QEMU I/O, `GFS`, Display & `netd`** — PCIe ECAM/MSI-X, `virtio-{blk,net,gpu,input,rng}`, `BlockVolume`, `GFS` (`fs_tx_begin`/`fs_tx_stage`/`fs_tx_commit`), `DisplayLease`/`PresentEndpoint`, `InputEvent`, `netd` userspace TCP/IP. | `G0`–`G5`, `B1`–`B5` | Rung 2 complete: `GFS` passes torn-write/power-loss matrix; 2-guest QEMU TAP passes TCP/UDP throughput & `netd` crash-restart (`ERR_PEER_CLOSED`); Rotom runs direct scanout + 2-window compositor (`B1`); Regigigas serves HTTP/WS + CPU compute (`B2`); `B5` DMA quarantine passes (`06-display-input-and-gpu.md`, `07-storage-fs-and-networking.md`). |
| **`M7`** | Rung 2 / `GAP-K8` | **Direct-Hardware Userspace & Hydro Pilot** — Mapped SPSC SQ/CQ `Port` rings (`port_ring_attach`) benchmarked vs `port_submit_batch`; first portable `L2`–`L5` subsystem migrated to Hydro Phase 1b. | `G0`–`G5`, `B1`–`B5` | Mapped SPSC SQ/CQ ring achieves `>= 2x` ops/sec throughput (or `<= 50%` kernel CPU cycles per op) compared to `port_submit_batch` on the `BlockVolume`/`NetQueue` microbench with zero TOCTOU regressions; migrated Hydro module builds via `--emit bin` and clears identical `G0`–`G5` + `B1`–`B5` gates (`08-kyogre-toolchain-and-gaps.md`). |
| **`M8`** | Rungs 3–5 / — | **Real Silicon Bring-Up & v0.1 Release** — UEFI cold boot on fixed `x86_64` desktop (VT-d/AMD-Vi, NVMe, xHCI, Intel I210/e1000e, GOP), SBSA `aarch64` board (GICv3/ITS, SMMUv3, non-coherent DMA), and AMD RDNA2/3 compute + DCN display. | `G0`–`G5`, `B1`–`B5` | Cold UEFI boot to interactive Rotom + Regigigas on real `x86_64` and `aarch64` hardware; GPU 3-part Security Gate signed off for fixed RDNA target; all `G0`–`G5` and `B1`–`B5` suites green with zero waivers (`10-simplicity-and-complexity-budget.md`). |

### Milestone Closure & Canonical Error Coverage Matrix

Every milestone closes only when its built artifacts and targeted canonical error-path assertions (`01-architecture-and-objects.md`) are verified by automated `ktest` / userspace harnesses on both architectures:

| Milestone | Required CI Artifacts | Mandatory Error-Path & Invariant Assertions |
| :---: | :--- | :--- |
| **`M0`** | `ruby-pvh.elf`, `Image`, `ruby-{x64,arm64}.exe` | Bad `RubyBootInfo` magic/version/overlap triggers deterministic `[BOOT-FAIL]` halt; valid boot prints arch banner & CI wrapper exits `0` (`x86_64` `isa-debug-exit` raw `33` → `0`, `aarch64` `[KTEST-RESULT] PASS` + PSCI `SYSTEM_OFF` → `0`). |
| **`M1`** | `M0` artifacts + `ktest` `m1` suite | `copy_{from,to}_user` faults → `ERR_FAULT`; `WX` map rejected → `ERR_INVAL`; unaligned/OOB PMM/VMM ops → `ERR_INVAL`/`ERR_OOM`/`ERR_RANGE`. |
| **`M2`** | `BOOTX64.EFI`, `BOOTAA64.EFI`, VVFAT ESPs | `ExitBootServices()` key-mismatch retry succeeds; zero UEFI Runtime calls; GOP descriptor fields match OVMF/AAVMF mode. |
| **`M3`** | `M2` artifacts + `-smp 4` `ktest` `m3` suite | Concurrent PMM magazine drain/refill + TLB shootdowns across 4 CPUs; `r15`/`x28` reload verified after synthetic IRQ clobber. |
| **`M4`** | `initrd.lz4` + EL0/Ring-3 `uinit_test` | Unmapped/unaligned `futex_wait` → `ERR_FAULT`/`ERR_INVAL`; value mismatch → `ERR_AGAIN`; deadline expiry → `ERR_TIMED_OUT`; `Job` cap → `ERR_QUOTA`. |
| **`M5`** | `M4` + `console_test` + `b4_race_test` | Rights amplification → `ERR_INVAL`; stale handle → `ERR_BAD_HANDLE`; missing right → `ERR_ACCESS`; full `ChannelEnd`/`Port` → `ERR_AGAIN`; closed peer → `ERR_PEER_CLOSED`; cancel race → `OK` or `ERR_CANCELED`. |
| **`M6`** | `netd`, `rotom`, `regigigas`, `GFS` disk image | Duplicate mount/lease → `ERR_BUSY`; concurrent `fs_tx_commit` collision → `ERR_CONFLICT`; missing/duplicate path → `ERR_NOT_FOUND`/`ERR_EXISTS`; media fault → `ERR_IO`; revoked lease/wedged dev → `ERR_DEVICE_LOST`; unsupported mode/flag → `ERR_UNSUPPORTED`. |
| **`M7`** | SPSC ring bench + Hydro pilot binary | `port_wait` with non-zero buffer on attached CQ ring → `ERR_BUSY`; TOCTOU mutator thread cannot corrupt kernel SQ snapshot. |
| **`M8`** | Signed Rung 3–5 bring-up logs + v0.1 images | Full `OK` + `ERR_INVAL`..`ERR_RANGE` matrix green on real `x86_64`, real `aarch64`, and fixed RDNA target. |

---

## 4. Five Mandatory Behavioral Acceptance Suites (`B1`–`B5`)

These adversarial end-to-end suites verify Ruby's architectural contracts (`01-architecture-and-objects.md`) under stress and fault injection rather than happy-path unit tests. Every suite runs on both `x86_64` and `aarch64` once activated:

| Suite | Target Domain | Objects & Syscalls Exercised | Adversarial Scenario & Fault Injection | Concrete Pass Criterion |
| :---: | :--- | :--- | :--- | :--- |
| **`B1`** | **Rotom** (Display, Input & Job Fairness) | `Job`, `Device`, `VmObj`, `DmaBuf`, `ChannelEnd`, `Port` (`dev_lease_acquire`, `port_wait`) | Run Rotom unmodified on `-smp 4` on (a) direct scanout (`DisplayLease` + `PresentEndpoint`) and (b) a 2-window userspace compositor over the exact same `Surface` + `PresentEndpoint` + `InputEvent` ABI while a sibling `Job` saturates 100% of all 4 CPUs (`06-display-input-and-gpu.md`); flood pointer moves + keystrokes to trigger `IN_OVERFLOW_RESET`. | Zero display protocol or kernel font service in Rotom core; `BufferRelease` never releases active scanout buffer `A` before `B` latches; `0` silently lost key-ups; under the 4-core run with the sibling `Job` saturating all 4 CPUs (unpinned default affinity), Rotom p99 input-to-present latency stays `<= 2 * QUANTUM_NS` (`8 ms` on native/KVM, bounded TCG multiple). |
| **`B2`** | **Regigigas** (Confinement, Quotas & `GFS`) | `Job`, `Proc`, `Dir`, `File`, `Port` (`proc_spawn`, `dir_open`, `file_open`, `fs_tx_*`) | Spawn a worker with one scoped `Dir` grant and explicit `Job` memory cap; attempt `..`, leading `/`, and symlink escapes; allocate up to cap alongside an active sibling `Job`; inject torn writes and mid-commit power loss during `fs_tx_commit` (`07-storage-fs-and-networking.md`). | All escape attempts return `ERR_ACCESS`; budget hit returns deterministic `ERR_QUOTA` / `ERR_OOM` at commit with `0` peer kills; post-crash `GFS` remount selects highest valid CRC32C superblock with 100% intact prior or new multi-file transaction (zero torn state). |
| **`B3`** | **Zero-Overcommit Pressure** | `Job`, `VmSpace`, `VmObj` (`vmobj_create`, `vm_map` w/ `VM_GUARD_BOTH`) | Pre-commit a `VM_GUARD_BOTH` user stack in `Job A`; exhaust `100%` of `pmm.admissible_free` across sibling `Job`s until new commits return `ERR_OOM`; dirty every page of `Job A`'s stack through its final usable byte, then touch its guard page (`03-memory-and-vmm.md`). | Writing the last usable stack page succeeds cleanly with zero `ERR_OOM` kill; kernel recovery reserve (`PMM_KERNEL_RESERVE`) keeps traps/teardown alive; stepping onto the guard page deterministically latches `FAULT_GUARD_PAGE` in `FaultRecord` (`04-arch-hal-traps-and-scheduling.md`). |
| **`B4`** | **Lifecycle & Completion Races** | `Proc`, `VmObj`, `Port`, `ChannelEnd` (`port_bind`, `port_cancel`, `port_submit_batch`, `futex_*`) | Hammer `-smp 4` on `x86_64` and weakly-ordered `aarch64` across 4 race matrices (`10_000` iterations each): (1) `port_bind` on an already-exited `Proc`, (2) `port_cancel` racing live completion, (3) saturating CQ without draining, (4) cross-VA shared `VmObj` futex wait/wake + `vm_unmap` (`05-syscall-abi-ports-and-ipc.md`). | (1) Immediate `PORT_EV_READY` delivery (`0` missed exits); (2) **exactly one** terminal `PortEvent` (`OK` or `ERR_CANCELED`); (3) full CQ returns `ERR_AGAIN` with `0` dropped or overwritten completions; (4) `0` lost futex wakeups and deterministic `ERR_FAULT` on unmap. |
| **`B5`** | **DMA Failure & Quarantine** | `Job`, `Proc`, `Device`, `DmaBuf`, `VmObj` (`dmabuf_create`, `proc_kill`, `job_kill`) | Issue in-flight `DmaBuf` I/O on a fault-injected/wedged `Device`, then execute `proc_kill` / `job_kill` on the client under two sub-cases: (a) slow quiesce + IOMMU flush, (b) unrecoverable reset failure (`03-memory-and-vmm.md`, `06-display-input-and-gpu.md`). | `proc_kill` returns nonblocking; `0` physical pages return to PMM free lists until hardware quiescence + IOMMU/SMMU TLB flush completes; in sub-case (b), every pinned frame enters `PF_STATE_QUARANTINED` (never reallocated) and the `Device` transitions permanently to `ERR_DEVICE_LOST`. |

### Deterministic Fault-Injection Hooks (`--ktest` Build Only)

To keep `B1`–`B5` 100% deterministic and free of timing-flaky sleeps, `--ktest` builds enable four compile-gated injection hooks compiled out of release builds (`G5`):

| Hook | Target Suite | Deterministic Trigger | Verified Post-Condition |
| :--- | :---: | :--- | :--- |
| **`FI_INPUT_SATURATE`** | `B1` | Fills seat input ring to `cap` with mixed `IN_KEY`/`IN_POINTER_MOVE` packets before consumer drains. | Pointer moves coalesce first; overflow emits `IN_OVERFLOW_RESET` + depressed-key snapshot with `0` lost key-ups. |
| **`FI_GFS_POWER_CUT`** | `B2` | Drops `BlockVolume` writes after N sectors inside `fs_tx_commit` (before flush 1, mid-superblock write, or before flush 2). | Next mount selects valid CRC32C superblock with zero partial-transaction visibility (`ERR_IO` on torn media). |
| **`FI_PORT_STALL_COMPLETE`** | `B4` | Holds an in-flight async completion at a barrier so `port_cancel` executes concurrently on CPU 1 while completion fires on CPU 2. | Exactly one terminal `PortEvent` (`OK` or `ERR_CANCELED`) lands in CQ across `10_000` iterations. |
| **`FI_DEV_WEDGE_RESET`** | `B5` | Forces a test `Device` to stall DMA quiescence (`mode=slow`) or reject FLR/reset (`mode=permanent`) on teardown. | `PageFrame.pin_count > 0` blocks PMM free until flush (`slow`), or frames latch `PF_STATE_QUARANTINED` + `ERR_DEVICE_LOST` (`permanent`). |

---

## 5. Test Harness, QEMU CI Matrix & Debugging Workflow

### 5.1 In-Kernel `ktest` Runner & Deterministic QEMU Exit

Passing `--ktest` (or `--ktest=<suite>`) via `RubyBootInfo.cmdline_phys` routes `kmain` into `src/l5_sys/ktest.asm` once milestone initialization completes. Each `KtestCase` runs under a per-test watchdog timer, emits structured `[KTEST] PASS|FAIL <name> err=<i32> us=<u64>` lines on early serial, and exits QEMU deterministically:

- **`x86_64` Exit:** Writes `(code & 0xFF)` to QEMU `isa-debug-exit` I/O port `0xF4` (QEMU host exit = `(code << 1) | 1`: `0x10` → raw `33` = **PASS**, `0x11` → raw `35` = **FAIL**, `0x12` → raw `37` = **TIMEOUT/PANIC**); the CI wrapper normalizes raw `isa-debug-exit` status (`33` → wrapper exit `0`, `35` → `1`, `37` → `2`).
- **`aarch64` Exit:** Emits `[KTEST-RESULT] PASS|FAIL passed=<u32> failed=<u32>` and invokes PSCI `SYSTEM_OFF` (`0x8400_0008` via `hvc #0`/`smc #0` per `BOOT_FLAG_PSCI_HVC`), or QEMU `-semihosting` `SYS_EXIT`; the CI wrapper normalizes `[KTEST-RESULT] PASS` + PSCI `SYSTEM_OFF` → wrapper exit `0` (`FAIL`/timeout → non-zero).

```kyogre
// src/l5_sys/ktest.asm -- static test registry & summary (zero dynamic alloc, zero linker magic)
const KTEST_FLAG_SMP:   u32 = 1 << 0 // requires >= 2 online CPUs (M3+)
const KTEST_FLAG_FAULT: u32 = 1 << 1 // exercises ExFixupTable / trap fault injection
const KTEST_EXIT_PASS:  u32 = 0x10   // x86_64 isa-debug-exit -> host status 33
const KTEST_EXIT_FAIL:  u32 = 0x11   // x86_64 isa-debug-exit -> host status 35
const KTEST_EXIT_PANIC: u32 = 0x12   // x86_64 isa-debug-exit -> host status 37

struct KtestCase align 8 {
    name_ptr:   u64, // +0x00  static UTF-8 test name in .rodata
    fn_ptr:     u64, // +0x08  fn() -> i32 (OK=0 on pass, canonical ERR_* on fail)
    name_len:   u32, // +0x10  byte length of name
    suite_id:   u16, // +0x14  0..8 = M0..M8, 101..105 = B1..B5
    flags:      u16, // +0x16  KTEST_FLAG_*
    timeout_ms: u32, // +0x18  watchdog bound in milliseconds
    _pad:       u32, // +0x1C  reserved, must be 0
}
assert KtestCase.SIZE == 32
assert KtestCase.fn_ptr.OFF == 8

struct KtestSummary align 8 {
    total_run:   u32, // +0x00  tests executed in requested suite
    passed:      u32, // +0x04  tests returning OK (0)
    failed:      u32, // +0x08  tests returning canonical ERR_*
    timed_out:   u32, // +0x0C  tests exceeding timeout_ms
    elapsed_us:  u64, // +0x10  total monotonic suite runtime in microseconds
    exit_code:   u32, // +0x18  KTEST_EXIT_*
    _pad:        u32, // +0x1C  reserved, must be 0
}
assert KtestSummary.SIZE == 32
assert KtestSummary.elapsed_us.OFF == 16
```

### 5.2 Automated QEMU CI Matrix

| CI Lane | Trigger | `x86_64` Configuration | `aarch64` Configuration | Target Budget |
| :--- | :--- | :--- | :--- | :---: |
| **Static (`G0`/`G1`/`G5`)** | Every PR | `kyogre check --target sysv_x64,aapcs64 --contracts` + W^X / DAG / LOC lint | *(unified dual-target pass)* | `< 2 s` |
| **Fast Direct (`M0`–`M7`, `G3` Positive)** | Every PR | `qemu-system-x86_64 -M q35 -cpu qemu64,+smep,+smap,+nx,+pcid,+invpcid -kernel build/ruby-pvh.elf -device isa-debug-exit,iobase=0xf4,iosize=0x04 -nographic` (`-cpu max` under KVM; attach `-initrd build/initrd.lz4` for `M4`–`M7`) | `qemu-system-aarch64 -M virt,gic-version=3 -cpu max -kernel build/Image -nographic` (primary `G3` lane: ARMv8.1 `PAN` + LSE; attach `-initrd build/initrd.lz4` for `M4`–`M7`) | `~80 ms` boot / `< 15 s` |
| **ARMv8.0 Compat (`M1`+, `GAP-K6`)** | Every PR (`M1`+) | *(n/a — `x86_64` baseline pinned above)* | `qemu-system-aarch64 -M virt,gic-version=3 -cpu cortex-a72 -kernel build/Image -nographic` (ARMv8.0 LL/SC + no-HW-PAN lane verifying `GAP-K6` LL/SC atomics and software `ldtr`/`sttr` user-access isolation; attach `-initrd build/initrd.lz4` for `M4`–`M7`) | `< 15 s` |
| **UEFI VVFAT (`M2`+)** | Every PR | `qemu-system-x86_64 -M q35 -cpu qemu64,+smep,+smap,+nx,+pcid,+invpcid -drive if=pflash,readonly=on,file=OVMF_CODE.fd -drive format=raw,file=fat:rw:build/esp-x64` (`-cpu max` under KVM) | `qemu-system-aarch64 -M virt,gic-version=3 -cpu max -bios AAVMF_CODE.fd -drive format=raw,file=fat:rw:build/esp-arm64` | `< 25 s` |
| **SMP Stress (`G4`, `B4`)** | PR / Nightly | Q35 with `-cpu qemu64,+smep,+smap,+nx,+pcid,+invpcid -smp 4` (`-cpu max` when `/dev/kvm` available + TCG fallback; attach `-initrd build/initrd.lz4` for `M4`–`M7`) | `virt,gic-version=3 -smp 4 -cpu max` (weak-ordering TCG + KVM on ARM64 runners; attach `-initrd build/initrd.lz4` for `M4`–`M7`) | `30 s` / `10 m` |
| **2-Guest TAP (`M6`–`M7`, `netd`)** | PR (`M6`+) | Two Q35 guests (`-cpu qemu64,+smep,+smap,+nx,+pcid,+invpcid`, `-initrd build/initrd.lz4` on direct-boot lanes) linked over socket/TAP `virtio-net-pci` running `netd` TCP/UDP + crash-restart test | Two `virt` guests (`-cpu max`, `-initrd build/initrd.lz4` on direct-boot lanes) linked over identical `virtio-net-pci` socket/TAP harness | `< 30 s` |

```bash
# Canonical local dual-arch SMP, M4-M7 initrd, ARMv8.0 compat & UEFI smoke runs (mirrors PR CI lanes)
qemu-system-x86_64  -M q35 -cpu qemu64,+smep,+smap,+nx,+pcid,+invpcid -smp 4 -m 512M -kernel build/ruby-pvh.elf -append "--ktest=m3" -device isa-debug-exit,iobase=0xf4,iosize=0x04 -nographic
qemu-system-aarch64 -M virt,gic-version=3 -cpu max -smp 4 -m 512M -kernel build/Image -append "--ktest=m3" -semihosting -nographic
qemu-system-aarch64 -M virt,gic-version=3 -cpu cortex-a72 -smp 4 -m 512M -kernel build/Image -append "--ktest=m1" -semihosting -nographic
qemu-system-x86_64  -M q35 -cpu qemu64,+smep,+smap,+nx,+pcid,+invpcid -smp 4 -m 512M -kernel build/ruby-pvh.elf -initrd build/initrd.lz4 -append "--ktest=m6" -device isa-debug-exit,iobase=0xf4,iosize=0x04 -nographic
qemu-system-aarch64 -M virt,gic-version=3 -cpu max -smp 4 -m 512M -kernel build/Image -initrd build/initrd.lz4 -append "--ktest=m6" -semihosting -nographic
qemu-system-x86_64  -M q35 -cpu qemu64,+smep,+smap,+nx,+pcid,+invpcid -m 512M -drive if=pflash,readonly=on,file=OVMF_CODE.fd -drive format=raw,file=fat:rw:build/esp-x64 -nographic
qemu-system-aarch64 -M virt,gic-version=3 -cpu max -m 512M -bios AAVMF_CODE.fd -drive format=raw,file=fat:rw:build/esp-arm64 -nographic
```

### 5.3 Defogger (`kdp`/`rsp`/`ktr`) & QEMU `-s -S` Debugging Workflow

Ruby debugs bare-metal faults using Kyogre's native **Defogger** suite (`tools/defogger/` — `08-kyogre-toolchain-and-gaps.md`) attached to QEMU's GDB remote stub (`-s -S` on TCP `:1234`), requiring zero external C debugger toolchain:

```bash
# 1. Start frozen guest with interrupt/fault trace logging (x86_64 or aarch64)
qemu-system-x86_64  -M q35 -cpu qemu64,+smep,+smap,+nx,+pcid,+invpcid -kernel build/ruby-pvh.elf -append "--ktest=m1" -nographic -s -S -d int,guest_errors -D /tmp/qemu-x64.log
qemu-system-aarch64 -M virt,gic-version=3 -cpu max -kernel build/Image -append "--ktest=m1" -nographic -s -S -d int,guest_errors -D /tmp/qemu-arm64.log

# 2. Attach Defogger (kdp/rsp) with .map symbols and capture instruction/trap trace (ktr)
kdp attach tcp://127.0.0.1:1234 --map build/ruby-x64.map --arch x86_64
kdp attach tcp://127.0.0.1:1234 --map build/ruby-arm64.map --arch aarch64
ktr record --until-trap --out /tmp/ruby-m1.ktr
```

- **Phys→Virt Transition (`GAP-K7`):** Until `kdp`/`rsp` implements automatic higher-half base switching, set physical breakpoints in the early boot trampoline and switch symbol base to `0xFFFF_FFFF_8000_0000` immediately after `CR3`/`TTBR1_EL1` activation.
- **Fault Inspection & Optional DWARF:** Inspect pinned `CpuLocal` directly through `r15` (`x86_64`) or `x28` (`aarch64`), dump `TrapFrame` + `FaultRecord` + `ExFixupTable[]` match state, and use the non-gating `ruby.debug.elf` (`--emit obj` + `lld`, `08-kyogre-toolchain-and-gaps.md`) only when DWARF inspection is needed alongside Defogger.

### 5.4 Real-Silicon Verification Evidence (`M8` Sign-Off)

Closing `M8` archives four reproducible artifacts per physical target alongside the green QEMU CI run:
1. **Cold UEFI Serial Capture:** Full UART log from `BOOTX64.EFI`/`BOOTAA64.EFI` handoff through `kmain`, SMP bring-up, and `ktest` `PASS` summary (`0` `[BOOT-FAIL]` warnings, `0` UEFI Runtime calls).
2. **IOMMU / SMMUv3 Audit Log:** Verified PCIe BDF → domain attachment table, non-coherent `dmabuf_sync` readback checksums (Rung 4), and `B5` quarantine proof.
3. **Storage & Network Soak Report:** `GFS` cold power-cut recovery log over real NVMe (`BLOCK_OP_FLUSH` + `BLOCK_F_FUA`) and sustained `netd` TCP/UDP soak over wired Intel I210/e1000e.
4. **RDNA Security Gate Dossier:** Automated pass report for all three GPU Security Gate proofs (`06-display-input-and-gpu.md`) pinned to the exact GPU revision and firmware hash before unlocking `GPU_SUB_RAW_PACKETS`.

### Cross-References

- Capability object model, rights, `proc_spawn`, and canonical errors (`OK`..`ERR_RANGE`): `01-architecture-and-objects.md`
- `RubyBootInfo` v1, UEFI PE32+ loaders, direct CI shims, and SMP bring-up: `02-boot-and-platform.md`
- Zero-overcommit VMM, RAM-only HHDM, `DmaBuf` quarantine, and `ExFixupTable[]`: `03-memory-and-vmm.md`
- Pinned `CpuLocal`, `12 KiB` static stack proof, job-fair scheduler, and `FaultRecord`: `04-arch-hal-traps-and-scheduling.md`
- Unified syscall ABI, `RubySysPage`, `Port` backpressure/SQ-CQ rings, and `Console`: `05-syscall-abi-ports-and-ipc.md`
- `Surface`/`PresentEndpoint`/`InputEvent` ABI and 3-part GPU Security Gate: `06-display-input-and-gpu.md`
- Mediated `BlockVolume`, `GFS` transactions, and restartable `netd`: `07-storage-fs-and-networking.md`
- `--emit bin` pipeline, `kyogre check --contracts`, `GAP-K1`..`GAP-K8`, and Defogger: `08-kyogre-toolchain-and-gaps.md`
- Subsystem LOC ceilings, simplicity rules, and v0.1 deferred scope: `10-simplicity-and-complexity-budget.md`
