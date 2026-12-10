# 10 — Simplicity, Complexity Budget & Production Hardening

> **Governing Axiom:** *"Build the simplest coherent system that fulfills the actual contract. Make intent obvious, complexity accountable, and results verifiable."* — SharkkHQ `monte-carlo-method`. Every line of Ring-0 / EL1 code in Ruby is a permanent TCB liability; complexity enters the kernel **only** when hardware isolation or crash durability strictly requires it, and every subsystem answers to an audited LOC ceiling.

---

## 1. Eliminated & Collapsed Complexity (vs. Linux / POSIX)

Ruby achieves a single-engineer-auditable TCB not by cutting safety corners, but by **deleting entire legacy OS subsystems** whose complexity exists solely to preserve 1970s–1990s POSIX/Unix accidents:

| Legacy Linux / POSIX Subsystem Refused | Ruby Replacement (12 Public Objects) | Why Eliminated & Direct Ecosystem / LOC Payoff | Spec Ref |
| :--- | :--- | :--- | :---: |
| **`fork()` + CoW address-space cloning** | Atomic `proc_spawn` + explicit `HandleGrant[]` | Eliminates latent CoW write-fault OOM amplification, multi-threaded `fork()` lock hazards, and implicit fd/cwd inheritance. | `01`, `03` |
| **POSIX signals (`sigaction`, `sigaltstack`, `EINTR`, `signalfd4`)** | Immutable 64 B `FaultRecord` on `Proc` + `ChannelEnd` cancel + `RIGHT_KILL` | Eliminates asynchronous stack hijacking, `SA_RESTART` syscall corruption, and signal-mask side-tables across every app. | `04`, `05` |
| **6 wait primitives (`poll`/`epoll`/`eventfd`/`timerfd`/`signalfd`/`wait4`)** | One unified `Port` + `(VmObj, offset)` futex | Collapses 6 overlapping kernel event/wait engines into one zero-drop completion hub with atomic `port_bind` level-check. | `04`, `05` |
| **Kernel PTY / `termios` line discipline & `/dev/ptmx`** | `(ByteStream, ChannelEnd)` `Console` pairing | Moves VT parsing, line editing, and job control to userspace; deletes ~800 LOC of `/dev/ptmx` + 5-ioctl plumbing in Rotom. | `01`, `05` |
| **Ambient `/` FS, `ioctl()` soup, `/proc` & `/sysfs` scraping** | Capability-rooted `Dir`, typed `dev_control`, `RubySysPage` + typed `sysinfo` | Eliminates path-escape races, untyped driver ioctl sprawl, and fragile text-file parsing for `PAGE_SIZE`/clocks/topology. | `01`, `05`, `06`, `07` |
| **Wayland/X11 wire protocols, XKB DSL, Fontconfig in app cores** | `DisplayLease` / `PresentEndpoint` (`32 B Surface`), `48 B InputEvent`, RO `/sys/fonts` | One pixel/input ABI for bare-metal scanout and compositors; saves **~9,500 LOC in Rotom alone** (`wayland`/`x11`/`xkb`/`sysfont`/`pty`). | `01`, `06` |
| **In-kernel TCP/IP stack + netfilter + BSD socket layer** | One restartable userspace `netd` per network namespace over `NetQueue` (`Device`) | Removes the single largest remote-attack surface from Ring 0 / EL1; apps consume `ByteStream`/`ChannelEnd` with zero NIC privilege. | `07` |
| **50-filesystem VFS maze** | 1 native CoW transactional FS (`GFS`) + `tmpfs` + RO `initrd.lz4` | Eliminates multi-FS VFS abstraction tax and replaces Regigigas's 4-step `flock`/`fsync`/`renameat2` dance with atomic `fs_tx_commit`. | `01`, `07` |
| **GRUB2/Limine, `ld`/`lld` scripts, `.percpu`/`.ex_table` magic, UEFI Runtime Services** | Self-contained `kyogre --emit bin` + PIC UEFI PE32+ + `CpuLocal[MAX_CPUS]` + static `ExFixupTable[]` | Zero external C bootloaders or linkers; enables whole-program `kyogre check --contracts` and eliminates firmware Ring-0 code execution post-boot. | `02`, `03`, `04`, `08` |
| **Nested IRQs, lazy FPU `#NM` traps, kernel-mode SIMD** | Flat `irq_depth <= 1`, eager FPU on context switch, `no_simd` integer-only kernel core | Bounds stack depth statically (`<= 12 KiB`), kills SMP lazy-FPU migration races, and keeps syscall/IRQ entry fast and deterministic. | `04`, `08` |

### 1.1 Direct Ecosystem Collapse Metrics

| Stack Layer | Legacy Tax Removed | Ruby Surface Retained |
| :--- | :--- | :--- |
| **Kernel ABI Surface** | ~450 divergent x86/ARM syscalls, ~130 errno codes, 6 wait engines, ambient `/` | 12 public object types, 18 canonical errors (`OK`..`ERR_RANGE`), 54 unified dual-arch syscalls (`0x00..0x6F`) |
| **Rotom (Terminal / UI)** | `wayland.asm` + `x11.asm` (~5.1k), `xkb.asm` (~1.6k), `sysfont.asm` (~1.4k), `pty.asm` (~0.8k), signal/timer plumbing (~0.6k) ≈ **~9,500 LOC** | `PresentEndpoint` (`32 B Surface`), `48 B InputEvent`, RO `/sys/fonts`, `(ByteStream, ChannelEnd)` `Console`, `Port` |
| **Regigigas (Engine / Server)** | `auxv` scraping, 3-syscall guard slabs, `openat2` sandboxing, 4-step WAL/`fsync`/`renameat2`, 4 preview backends | `RubySysPage`, atomic `VM_GUARD_BOTH`, scoped `Dir`, `fs_tx_commit`, `PresentEndpoint`, gated `GpuSubmitDesc` |
| **Build & Boot Sovereignty** | GRUB2/Limine C trees, `ld`/`lld` linker scripts, `.percpu`/`.ex_table` relocations, UEFI runtime callbacks | Pure Kyogre `--emit bin`, `std/pe64.asm` UEFI loaders, `CpuLocal[MAX_CPUS]`, static `.rodata` `ExFixupTable[]` |

---

## 2. Irreducible Complexity & Subsystem LOC Budgets (`G5` Gate)

Ruby's **irreducible kernel complexity** is strictly bounded to six responsibilities: dual-arch boot/HAL (`x86_64` + `aarch64`), zero-overcommit VMM + IOMMU quarantine, `Job`-fair SMP scheduling + 12-object capability enforcement, mediated zero-copy I/O (`Port`), tight audited drivers + `GFS` crash durability, and syscall/ELF64 dispatch.

Every commit is checked against the **`G5` Complexity & Sovereignty Gate** (`09-bringup-milestones-and-verification.md`), counting non-blank, non-comment source lines across `boot/`, `src/spine.asm`, and `src/l0_abi/`–`src/l5_sys/` (reused freestanding Layer-1 `kyogre/std/` modules are audited separately under `08-kyogre-toolchain-and-gaps.md`):

> **Stewardship Policy:** Structural invariants enforced by CI gate `G5` — strict acyclic `L0`–`L5` DAG, zero-byte-on-import, and freestanding stdlib isolation — remain **hard build gates**. Hard-number LOC ceilings are lifted in favor of **continuous stewardship telemetry** reported on every `make check` run: real bare-metal hardware probing, interrupt-driven I/O (0% idle CPU), real device drivers (NVMe, xHCI, NICs), and airtight kernel security are never crippled to fit an arbitrary line count, while every line of Ring-0 / EL1 code must still earn its place through clear responsibility and single-engineer auditability.

| Layer / Tree | Directory | Core Scope | Stewardship Role |
| :---: | :--- | :--- | :--- |
| **Boot** | `boot/uefi/` + `boot/direct/` + `boot/common/` | 100% PIC UEFI PE32+ loaders (`BOOTX64.EFI`/`BOOTAA64.EFI`), QEMU CI shims & shared GEX1/PT builders (`x86_64` + `aarch64`) | Firmware handoff & clean pre-kernel setup |
| **`L0`** | `src/l0_abi/` | Frozen ABI structs, constants, 18 canonical errors, syscall numbers (0 bytes emitted) | Zero-byte canonical contract |
| **`L1`** | `src/l1_hal/` | Dual-arch paging/TLB, traps, APIC/x2APIC/IOAPIC/GICv3/GICv2, ACPI/FDT discovery, timers, `uaccess`, `fpu`, SMP bring-up | Real-hardware HAL & isolation |
| **`L2`** | `src/l2_mm/` | PMM buddy + per-CPU magazines, VMM, `VmSpace`/`VmObj`/`DmaBuf`, zero-overcommit, Hydro `port_ring_math`, kernel heap | Memory & DMA safety |
| **`L3`** | `src/l3_core/` | `Job`/`Proc`/`Thread`, `Job`-fair tickless SMP sched, locks/futex, handle table, `Port`/IPC + SPSC rings + full-duplex console + confinement | Capability core & 0% idle scheduling |
| **`L4`** | `src/l4_dev/` | PCIe ECAM/MSI-X, VirtIO 1.x, NVMe, xHCI USB HID, bare-metal NIC, GOP/display, `DmaBuf`, RTC/RNG, `initrd` | Probed bare-metal & virtual devices |
| **`L5`** | `src/l5_sys/` + `src/spine.asm` | Syscall dispatch, `proc_spawn` + `GEX1` loader (`std/gex.asm`), `ktest`/initrd boot, root `src/spine.asm` | Syscall entry & boot orchestration |

```kyogre
// Structural bounds keeping kernel memory, stacks & queues finite (P0-4 / P0-5)
const KSTACK_MAPPED_BYTES:  u32 = 16_384 // 16 KiB mapped inside 64 KiB guarded slot
const KSTACK_PROOF_MAX:     u32 = 12_288 // <= 12 KiB static proof leaves >= 4 KiB reserve
const KERNEL_OBJECT_TYPES:  u32 = 12     // closed v1 public object vocabulary
const KERNEL_ERROR_CODES:   u32 = 18     // closed v1 negative error set (-1..-18)
const MAX_IRQ_DEPTH:        u32 = 1      // zero nested hardware IRQs in v1
```

- **Stewardship Accountability (`G5` Enforcement):** Structural DAG, zero-byte-on-import, and stdlib isolation violations **fail CI (`G5`) automatically**. Kernel LOC is reported on every build as stewardship visibility rather than a hard number: every subsystem added to Ring 0 / EL1 must justify why it cannot live in userspace, avoid duplication and dev-environment hardcoding, and ship with automated tests proving both normal and adversarial failure paths.
- **Real-Hardware, Security & 0% Idle CPU Mandate:** All kernel and bootloader development must probe real hardware/firmware tables (never hardcoded QEMU addresses), defend every Ring-3/EL0 and DMA boundary against hostile inputs, and uphold 0% idle CPU via tickless sleep and interrupt-driven I/O.

---

## 3. Explicitly Refused & Deferred in v1 (Anti-Scope-Creep Ledger)

Every item below is a well-known kernel scope trap **explicitly refused or deferred in Ruby v1**. Requests to exercise refused paths return `ERR_UNSUPPORTED` or belong strictly in userspace:

| Refused / Deferred Temptation | Status | Why Refused & Permanent Architectural Boundary | Spec Ref |
| :--- | :---: | :--- | :---: |
| **In-kernel POSIX / Linux ABI compatibility layer** | Refused | Re-introduces ambient authority, signals, and fd semantics into Ring 0; if ever wanted, build strictly as an optional userspace library/translator. | `01`, `05` |
| **Loadable Kernel Modules (LKM / out-of-tree binary plugins)** | Refused | Destroys whole-program `kyogre check --contracts` stack/SIMD proofs (`G0`/`G1`), W^X segment determinism (`G3`), and TCB auditability. | `08`, `09` |
| **Swap / paging to disk & `userfaultfd` / userspace pagers** | Refused | Breaks deterministic zero-overcommit guarantees (`B3`) and injects deadlock-prone storage reentrancy into memory faults. | `03`, `09` |
| **Writable copy-on-write (COW) snapshots & `fork()`** | Refused | Creates unbudgeted write-fault OOM amplification; anonymous commits must be backed upfront (`ERR_QUOTA` / `ERR_OOM`). | `01`, `03` |
| **JIT `W -> X` code transitions & `RWX` mappings** | Refused | Violates alias-safe strict W^X (`G3`); executable code must pass `vmobj_seal_exec` with zero writable mappings or active DMA write leases. | `03`, `09` |
| **Transparent huge-page background compaction** | Refused | Introduces unpredictable latency spikes and complex page-migration locks; use explicit `VM_HUGE_HINT` / `VM_HUGE_REQUIRE` at admission. | `03` |
| **Hard real-time (EDF / RT) scheduling guarantees** | Deferred | Out of v1 scope; `Job`-fair preemptive scheduling with bounded `4 ms` quantum prevents starvation without RT priority-inversion bloat. | `04` |
| **Universal GPU command language / unverified raw GPU submission** | Refused | GPU vendors diverge deeply and GPUVM alone cannot block privileged CP packets; `GPU_SUB_RAW_PACKETS` requires clearing the 3-part Security Gate. | `06` |
| **Raw multi-tenant NVMe controller SQ / doorbell `mmap`** | Refused | IOMMU bounds DMA memory, **not** LBA ranges or admin commands; use mediated `BlockVolume` or exclusive SR-IOV VF / dedicated controller. | `07` |
| **Universal capability-revocation trees** | Refused | Per-handle tree locks bloat every dup/close; generation != revocation—enforce revocation cleanly at `Job`, `VmSpace`, and `Device` lease boundaries. | `01` |
| **Symlinks, reflinks, FS snapshots, FS compression, cross-volume rename** | Deferred | Keeps `GFS` minimal, crash-verifiable, and free of path-escape loops (`B2`); cross-volume atomic rename returns `ERR_UNSUPPORTED`. | `07`, `09` |
| **ACPI AML interpreter; laptop suspend / Wi-Fi / I2C touchpad breadth** | Deferred | AML interpreters alone exceed Ruby's entire `L1`+`L2` budget; v1 uses static ACPI/DTB tables and targeted desktop/server/QEMU hardware. | `02`, `06`, `09` |
| **Duplicate in-kernel TCP/IP stack** | Refused | Splits maintenance and re-expands Ring-0 remote attack surface; scale userspace `netd` horizontally via RSS per-queue worker sharding first. | `07` |
| **Mapped SQ/CQ rings before batched syscalls are benchmarked** | Deferred | Lock the async `Port` + `IoSubmitEntry` contract on day 1 via `port_submit_batch`; activate `port_ring_attach` only when real workloads prove a win (`M7`). | `05`, `09` |

---

## 4. Normative P0 / P1 Production Hardening Contracts

These six hardening invariants are **non-negotiable release blockers** verified continuously across `M1`–`M8` (`09-bringup-milestones-and-verification.md`). No subsystem or milestone is complete until its corresponding P0/P1 contract holds under hostile fault injection.

### P0-1 — TOCTOU Defense (Snapshot-Before-Validate)
- **Contract:** The kernel **never** validates or re-reads a struct directly in user-accessible memory. Every user descriptor below MUST be copied once into kernel-private stack or slab memory via audited `copy_from_user` (`03-memory-and-vmm.md`) before rights checks, bounds checks, or hardware enqueue:

| Descriptor / Array | Wire Size | Entry Path | Mandatory Snapshot Target & Post-Snapshot Rule |
| :--- | :---: | :--- | :--- |
| `ProcSpawnDesc` + `HandleGrant[]` | `64 B` + `24 B/ea` | `proc_spawn` | Snapshot descriptor + full grant array before validating rights; rollback all state on error (`01`). |
| `VmMapFlags` | `16 B` | `vm_reserve` / `vm_map` | Snapshot before rejecting `W\|X`, unknown flags, or unsealed `VM_PROT_EXEC` (`03`). |
| `ChanMsgDesc` + `HandleGrant[]` | `32 B` + `24 B/ea` | `chan_send` / `chan_recv` | Snapshot descriptor + handle grants before atomic move-on-enqueue (`05`). |
| `IoSubmitEntry` | `64 B` | `port_submit_batch` / SQ ring | Copy **every** SQ entry into kernel memory before inspecting `opcode`, handles, or offsets (`05`). |
| `PresentReq` + `RectU32[]` | `64 B` + `16 B/ea` | Display `PresentEndpoint` | Snapshot `Surface`, `damage_count <= 16`, and damage rects before backend enqueue (`06`). |
| `BlockReq` | `48 B` | `BlockVolume` SQ | Snapshot before LBA range (`ERR_RANGE`), sector alignment (`ERR_INVAL`), and `DmaBuf` bounds check (`07`). |
| `GpuSubmitDesc` + `GpuBufUse[]` + fences | `64 B` + `16 B/ea` | GPU `Device` submit | Snapshot header, residency list, and `wait_fences[]` before queue admission; in `GPU_SUB_CHECKED_SUBSET` mode, copy & validate the command stream into kernel-private memory and synthesize hardware packets into kernel-owned immutable ring/IB storage—never letting hardware fetch mutable user command bytes (`06`). |

- **Failure Contract:** Any unmapped or out-of-range user pointer faults through static `ExFixupTable[]` and returns `(0, ERR_FAULT)` with zero partial side effects (`05-syscall-abi-ports-and-ipc.md`).

### P0-2 — DMA Quarantine & Reset Safety (*"Death Is Not a DMA Fence"*)
- **Contract:** Killing a `Job`/`Proc`, unmapping a `VmSpace`, or closing a `VmObj`/`DmaBuf`/`Device` handle **never** recycles any physical `PageFrame` with `pin_count > 0` (`03-memory-and-vmm.md`). Reclaim is permitted **only after** (1) the device session quiesces its DMA queues or completes hardware reset/FLR **and** (2) synchronous IOMMU/SMMU/GPUVM TLB invalidation finishes.
- **Failure Contract:** If wedged hardware fails to quiesce before timeout (`ERR_TIMED_OUT`), the kernel transitions every affected frame permanently to `PF_STATE_QUARANTINED` (never returned to PMM), flags `VMO_F_QUARANTINED` / `DMA_F_QUARANTINED`, offlines the offending `Device`, and fails pending/future operations with `ERR_DEVICE_LOST`.

### P0-3 — Alias-Safe Strict W^X & Hardware Isolation
- **Contract:** Zero `RWX` pages may exist in kernel or user address spaces at any instant:
  1. `ruby.exe` separates `.text` (`PF_R|PF_X`), `.rodata` (`PF_R`), and `.data`/`.bss` (`PF_R|PF_W`) by 4 KiB boundaries with non-exec `PT_GNU_STACK` (`08-kyogre-toolchain-and-gaps.md`).
  2. `vm_map` rejects `VM_PROT_WRITE | VM_PROT_EXEC` with `ERR_INVAL`; `VM_PROT_EXEC` requires `VMO_F_EXEC_SEALED`, which `vmobj_seal_exec` enforces as **immutable-after-seal** (zero `RWX`, zero mutable-to-exec-to-mutable JIT transitions in v1) **only** after verifying zero writable mappings across **all** `VmSpace`s and zero active DMA write leases, then **downgrades/splits HHDM aliases of sealed frames to kernel `RO` + ARM I-cache sync** (`03-memory-and-vmm.md`).
  3. Hardware isolation is mandatory from `M1`: `CR4.SMEP | SMAP`, `EFER.NXE`, `CR0.WP`, and `IA32_FMASK` clearing `RFLAGS.AC` (`x86_64`); `PXN`, `UXN`, and `PSTATE.PAN` with `SCTLR_EL1.SPAN = 0` (`aarch64`).
  4. HHDM (`0xFFFF_8800_0000_0000`) maps **direct-mappable normal RAM (`< 64 TiB`)**—strictly excluding MMIO, PCIe BARs, `ACPI_NVS`, and `FRAMEBUFFER`—eliminating ARMv8 mismatched-attribute aliases and speculative MMIO reads (`03-memory-and-vmm.md`).

### P0-4 — Bounded Everything & Zero OOM Killer
- **Contract:** No unprivileged `Job` may induce unbounded kernel memory growth or trigger a heuristic OOM killer. Every kernel-managed resource carries an explicit hard bound billed to its owning `Job` until the **final** kernel reference drops (preventing memory laundering across `ChannelEnd` transfers; `01-architecture-and-objects.md`):

| Bounded Kernel Resource | Hard Limit / Formula | Billing & Exhaustion Contract | Spec Ref |
| :--- | :--- | :--- | :---: |
| **Committed RAM (`VmObj`)** | `job.mem_limit` + `pmm.admissible_free` | Dual-gate upfront admission (backing + worst-case PTE/VMA metadata) → `ERR_QUOTA` / `ERR_OOM` | `03` |
| **Pinned DMA (`DmaBuf`)** | `job.dma_pinned_limit` | Separate non-movable pin quota; frames stay billed until hardware quiescence/quarantine → `ERR_QUOTA` | `03` |
| **Handle Table Slots** | Per-`Proc` cap within `Job` handle budget | Monotonic slot generation (skips `0`); slots reaching `gen == 0xFFFF_FFFF` are **permanently retired (never reused)** so stale handle tokens can never repeat → `ERR_QUOTA` | `01` |
| **`ChannelEnd` Queue** | `<= 4096 B/msg`, `<= 8 handles/msg`, depth `1..1024` | Bounded by both bytes & handle count; full queue returns `ERR_AGAIN` with sender handles intact | `05` |
| **`ByteStream` Buffer** | `4 KiB..1 MiB` (default `64 KiB`) | Fixed ring billed to owning `Job`; partial writes return `(n > 0, OK)` or `(0, ERR_AGAIN)` | `05` |
| **`Port` Completion Queue** | Fixed `cq_capacity` set at `port_create` | One CQ slot reserved on admission → `ERR_AGAIN` under backpressure (**zero silent drops**) | `05` |
| **Kernel Recovery Reserve** | `PMM_KERNEL_RESERVE = clamp(1% RAM, 16 MiB, 128 MiB)` | Permanently excluded from user pool so traps, TLB shootdowns & teardown never starve | `03` |
| **Kernel Stack & Per-CPU** | `16 KiB` mapped in `64 KiB` guarded slot; `MAX_CPUS = 256` | Static `<= 12 KiB` proof (`G1`); flat `CpuLocal[MAX_CPUS]` (64 KiB total, zero dynamic per-CPU) | `04` |

### P0-5 — Static Proof, Fault Containment & GPU Security Gate
- **Contract:**
  1. **Compile-Time Stack & Register Proof:** `kyogre check --target sysv_x64,aapcs64 --contracts` proves `max(syscall_stack) + max(irq_stack) + 2 * sizeof(TrapFrame) <= 12 KiB` on every 16 KiB guarded kernel stack, zero SIMD/FP opcodes outside `arch/*/fpu.asm`, and pinned `cpu` (`r15`/`x28`) preservation (`04-arch-hal-traps-and-scheduling.md`, `08-kyogre-toolchain-and-gaps.md`).
  2. **Immediate Process Fault Containment:** Any unhandled user exception immediately halts **all** sibling threads via `PROC_HALT` IPIs (preventing concurrent heap corruption) and latches one immutable `FaultRecord` on `Proc` (`04-arch-hal-traps-and-scheduling.md`).
  3. **3-Part GPU Raw Submission Gate:** `GPU_SUB_RAW_PACKETS` remains locked (`ERR_UNSUPPORTED`) for any `(GPU gen, firmware rev, engine)` tuple until it passes (a) hardware unprivileged-queue opcode/register filtering proof, (b) kernel-bound fixed VMID/PASID/ASID translation identity, and (c) the automated adversarial hang/fault/reset suite (`06-display-input-and-gpu.md`).

### P1-1 — Crash Durability & Deterministic Service Recovery
- **Contract:**
  1. **`GFS` Dual-Flush Atomic Checkpoints:** `fs_tx_commit` enforces the strict durability barrier: write all new data & CoW B-tree blocks and **await all writes** → issue & **await `FLUSH-1`** (`BLOCK_OP_FLUSH`) → write alternating 4 KiB-aligned `crc32c`-protected `GfsSuperblock` (**Block 0/1**, slot `(generation + 1) & 1`) and **await completion** → issue & **await `FLUSH-2`** (`BLOCK_OP_FLUSH`) before posting `OK` to `Port`. Blocks reachable from the prior committed generation are **never** overwritten until `FLUSH-2` completes; concurrent conflicts fail cleanly with `ERR_CONFLICT`, and mount deterministically selects the highest valid `generation` (`07-storage-fs-and-networking.md`).
  2. **Honest Service & Seat Recovery:** On `netd` crash/restart from `initrd.lz4`, `netd` teardown emits **`STREAM_ABORT`** on existing app `ByteStream`s (strictly distinct from clean `STREAM_SHUT_WR` EOF) and closes app `ChannelEnd`s so handles fail promptly with `ERR_PEER_CLOSED` / `ERR_DEVICE_LOST` (no fake state survival). A kernel-intercepted **Secure Attention Key (SAK)** chord plus `RIGHT_CONTROL` on the display `Device` deterministically revokes a wedged `DisplayLease`, quiesces scanout DMA, and restores a clean recovery console (`06-display-input-and-gpu.md`).

### 4.1 Hardening Verification Matrix

| Contract | Priority | Active From | Gates & Suites (`09`) | Primary Adversarial Verification & Canonical Error(s) |
| :--- | :---: | :---: | :---: | :--- |
| **P0-1 TOCTOU Defense** | **P0** | `M4` | `G3`, `B4` | Concurrent mutator-thread fuzzing across all syscall/SQ descriptors → `ERR_FAULT`, `ERR_INVAL`, `ERR_RANGE` |
| **P0-2 DMA Quarantine** | **P0** | `M6` | `G3`, `B5` | Forced `proc_kill` mid-DMA + simulated reset timeout (`PF_STATE_QUARANTINED`) → `ERR_TIMED_OUT`, `ERR_DEVICE_LOST` |
| **P0-3 W^X & Isolation** | **P0** | `M1` | `G3`, `B3` | ELF W^X inspector + aliased `vmobj_seal_exec` + SMAP/PAN fault injection → `ERR_INVAL`, `ERR_ACCESS`, `ERR_BUSY` |
| **P0-4 Bounded Everything** | **P0** | `M4` | `G3`, `B2`–`B4` | 100% `Job` quota, CQ saturation & 100% RAM exhaustion tests → `ERR_QUOTA`, `ERR_OOM`, `ERR_AGAIN` |
| **P0-5 Static Proof & Containment** | **P0** | `M1` / `M8` | `G0`, `G1`, `G4` | `kyogre check --contracts` + multi-thread `PROC_HALT` + GPU adversarial suite → `ERR_UNSUPPORTED`, `ERR_DEVICE_LOST` |
| **P1-1 Crash & Service Recovery** | **P1** | `M6` | `B1`, `B2` | `GFS` torn-write / power-cut replay + `netd` kill/restart + SAK lease revoke → `ERR_CONFLICT`, `ERR_IO`, `ERR_PEER_CLOSED`, `ERR_DEVICE_LOST` |

---

## 5. Complexity Accountability Protocol & Cross-References

Before accepting any new kernel syscall, object right, driver, or abstraction beyond v0.1, the proposal MUST answer four `monte-carlo-method` questions in writing:
1. **Contract Test:** *Which concrete workload (`Rotom`, `Regigigas`, `netd`, or compositor) breaks without this in Ring 0 / EL1?*
2. **Userspace Test:** *Why can this not run in userspace over the existing 12 object types and `Port`?*
3. **Budget Test:** *How many LOC does it add, which layer (`L0`–`L5`) pays for it under `G5`, and what is deleted if a ceiling is approached?*
4. **Failure Test:** *What happens on hostile input, quota exhaustion, mid-DMA process death, and power loss—and which automated gate (`G0`–`G5`, `B1`–`B5`) verifies it?*

### Full Specification Cross-Reference Index
- `01-architecture-and-objects.md` — 12 public object types, `Handle` rights, `proc_spawn`, ecosystem proof, 18 canonical errors
- `02-boot-and-platform.md` — `RubyBootInfo` v1, PIC UEFI PE32+ & CI shims, static ACPI/DTB, kernel-owned SMP
- `03-memory-and-vmm.md` — 48-bit VA map, RAM-only HHDM, zero-overcommit, `DmaBuf` quarantine, W^X, `ExFixupTable[]`
- `04-arch-hal-traps-and-scheduling.md` — `CpuLocal[MAX_CPUS]`, flat IRQs, `12 KiB` stack proof, `no_simd`, `Job`-fair sched, `FaultRecord`
- `05-syscall-abi-ports-and-ipc.md` — Unified syscall table, `RubySysPage`, zero-drop `Port`, `ChannelEnd`/`ByteStream` `Console`
- `06-display-input-and-gpu.md` — `DisplayLease`/`PresentEndpoint` (`32 B Surface`), `48 B InputEvent`, SAK, 3-part GPU Security Gate
- `07-storage-fs-and-networking.md` — Mediated `BlockVolume`, `GFS` dual-flush transactions, `NetQueue` + restartable userspace `netd`
- `08-kyogre-toolchain-and-gaps.md` — Single-image `--emit bin`, `L0`–`L5` acyclic DAG, freestanding `std/` audit, `GAP-K1..K8`
- `09-bringup-milestones-and-verification.md` — Milestones `M0`–`M8`, CI release gates (`G0`–`G5`), behavioral acceptance suites (`B1`–`B5`)
