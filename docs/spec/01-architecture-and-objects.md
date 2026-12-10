# 01 — Architecture & Capability Object Model

> **Core Premise:** Userspace owns the work; the kernel owns the grants. Hardware-shaped capabilities, not hardware control registers.

---

## 1. Thesis — Facilitator, Not POSIX Intermediary

Ruby is a bare-metal monolithic kernel designed to expose real hardware performance through a minimal, orthogonal capability surface rather than interposing a legacy POSIX compatibility layer. The architecture enforces a strict separation between two categories of work:

- **Preparing work** happens entirely in ordinary userspace memory with native instructions and zero syscalls: filling command or packet rings, rasterizing pixels into mapped `VmObj` buffers, assembling tensor graphs, decoding fonts/keymaps, and formatting protocol frames.
- **Authorizing effects** crosses an isolation boundary and enters the kernel: submitting DMA to devices, transferring capabilities across address spaces, committing persistent storage, allocating physical memory against a `Job` budget, or modifying hardware routing.

**Architecture Test:** *A backend gets faster without the application changing its contract.*
- **Rotom** progresses from UEFI GOP scanout → VirtIO-GPU → native scanout → userspace compositor over the same `Device` + `DmaBuf`/`VmObj` + `Port` surface.
- **Regigigas** progresses from CPU compute → RDNA GPU compute and from VirtIO-Blk → NVMe over the same `VmObj`/`DmaBuf`, `File`/`Device`, and `Port` submission/completion contract.

| Axis | Linux / POSIX | Ruby |
| :--- | :--- | :--- |
| **Authority** | Ambient root `/`, UID/GID, global `/dev`, inherited fd table | Explicit per-process capability handles (`Handle` + rights); zero ambient authority |
| **I/O** | Syscall-per-op `read`/`write`/`ioctl`, hidden page cache, `epoll`/`io_uring` split | Shared `VmObj`/`DmaBuf` buffers + unified `Port` (optional SQ/CQ ring mode) |
| **Process Lifecycle** | `fork()`/`execve()` CoW hazard + implicit fd/cwd/signal inheritance | Atomic `proc_spawn(job, image_vmo, startup_desc)` into isolated `Job` tree |
| **Display & Input** | DRM/KMS + GBM + Wayland/X11 + evdev + xkb stack | Direct scanout `DmaBuf`/`VmObj` + typed input packets delivered on `Port` |
| **Memory Quotas** | Overcommit, heuristic OOM killer, bolt-on cgroups | Deterministic `Job` byte budgets charged to owning `Job`; explicit `ERR_QUOTA` / `ERR_OOM` |
| **Signals** | Asynchronous POSIX signals interrupting arbitrary PC/stack (`signalfd4` hacks) | Typed `Port` completion/exception packets + explicit `Job`/`Proc` control handles |

---

## 2. Hardware Isolation Boundary Matrix

| Domain | Userspace Gets | Kernel Retains |
| :--- | :--- | :--- |
| **CPU** | Native unprivileged execution, SIMD/AVX/NEON, TLS, user-mode atomics + `(VmObj, offset)` futex waits | Ring-0 / EL1 privilege, preemption timer, IRQ routing, context switch, exception delivery, `Job` CPU accounting |
| **Memory** | Flat virtual ranges in `VmSpace`, anonymous/shared `VmObj`, fault-free pre-commit & huge-page hints, `DmaBuf` pinning | Page tables, TLB shootdowns, physical frame allocator, IOMMU domain tables, `Job` byte budgets |
| **Display & Input** | Direct scanout pixel buffers (`DmaBuf`/`VmObj`), page-flip commits, raw scancode & pointer packets on `Port` | CRTC/mode-setting (`RIGHT_MODESET`), connector/EDID discovery, lease revocation, HID/USB/PS2 IRQs |
| **Storage** | Async block/file I/O over `VmObj`/`DmaBuf` extents, explicit flush barriers (`RIGHT_FLUSH`), zero-copy streaming | NVMe/VirtIO-Blk hardware queues, DMA/IOMMU bounds, extent/FS metadata integrity, write-ordering barriers |
| **Networking** | Packet ring buffers (`VmObj`/`DmaBuf`) + `Port` RX/TX notifications; full L3/L4/TCP/TLS stack in userspace | NIC descriptor rings, MAC/link setup, IOMMU isolation, interrupt moderation, per-interface quotas |
| **Accelerators (GPU)** | Command-buffer `VmObj`/`DmaBuf` construction, shader/kernel binaries, queue submission, `Port` fence completions | GPU MMU/IOMMU context isolation, hardware ring arbitration, hang/fault detection, reset & quarantine |

**Core Safety Rule:** *A hardware queue is safe to delegate only if hardware confines its effects AND the kernel can recover control.*

Three traps of naive zero-copy are explicitly prevented by kernel contract (see `docs/spec/02-boot-and-platform.md`, `docs/spec/03-memory-and-vmm.md`, and `docs/spec/10-simplicity-and-complexity-budget.md`):
1. **Validation races (TOCTOU):** Userspace can mutate shared memory between validation and device fetch. **Contract:** The kernel snapshots all syscall structs and submission descriptors into kernel-private memory before validation and hardware enqueue.
2. ***"Death is not a DMA fence"***: Killing a `Proc` or closing a handle does not halt an in-flight bus-master DMA write. **Contract:** Before recycling any physical page, the kernel must quiesce the queue or complete device reset/FLR AND complete synchronous IOMMU/SMMU/GPUVM translation invalidation and observe hardware completion. If hardware fails to quiesce before deadline, the kernel **quarantines** the affected pages permanently and **offlines** the device.
3. **Monolithic driver trust:** Unbounded third-party driver sprawl destroys TCB simplicity. **Contract:** Keep the in-kernel driver matrix tight and audited (VirtIO, NVMe, GOP/simple-scanout, targeted NIC/RDNA); return an honest `ERR_UNSUPPORTED` rather than emulating unsupported hardware or accepting complexity bloat.

---

## 3. The 12 Public Kernel Object Types

Every kernel-managed capability is an instance of exactly one of 12 public object types:

| Type | Why It Earns a Handle | Owns |
| :--- | :--- | :--- |
| `Job` | Hierarchical policy, quota, and kill boundary | Child `Job`s, `Proc`s, byte/handle/CPU budgets, kill/stop domain |
| `Proc` | Isolation unit and capability container | One `VmSpace`, one handle table, owning `Job`, thread group |
| `Thread` | Schedulable execution context | Register state, kernel stack, priority/affinity, exception binding |
| `VmSpace` | Address-translation domain | Page-table root, ASID/PCID, `VmObj`/`DmaBuf` range mappings |
| `VmObj` | Paged memory backing (anon, file-backed, shared) | Physical page frames, byte length, owning `Job` budget attribution |
| `DmaBuf` | Device-accessible pinned memory backing | Pinned frames, IOMMU IOVA mappings, cache contract, DMA fence state |
| `ChannelEnd` | Framed, capability-passing bidirectional IPC endpoint | Bounded byte + handle FIFO queue, peer endpoint linkage |
| `ByteStream` | High-throughput unstructured byte pipe (stdio/logs) | Bounded byte ring buffer (no handle-passing overhead) |
| `Port` | Unified async event, timer, and completion hub | Completion FIFO, timer deadlines, object bindings, optional SQ/CQ rings |
| `Dir` | Scoped filesystem namespace root (no ambient `/`) | Mount/inode anchor, relative path lookup boundary |
| `File` | Open persistent storage object | Extent/inode reference, byte size, async read/write/flush target |
| `Device` | Scoped hardware resource or leased session | Driver binding, lease epoch, DMA/IRQ isolation domain |

**Explicitly NOT Kernel Objects (No Handle):**
- **Timers** are deadline registrations posted to an existing `Port` (no `timerfd`; see `docs/spec/05-syscall-abi-ports-and-ipc.md`).
- **Futexes** are wait/wake operations keyed on `(VmObj, byte_offset)` (see `docs/spec/04-arch-hal-traps-and-scheduling.md`).
- **Mappings** are address ranges inside a `VmSpace` (no standalone mapping handle; see `docs/spec/03-memory-and-vmm.md`).
- **SQ/CQ rings** are an optional shared-memory operating mode on a `Port` (`docs/spec/05-syscall-abi-ports-and-ipc.md`).
- **Policy & presentation stacks** — fonts, keymaps, terminal emulation, compositing policy, shader compilation, and TCP/IP/TLS — live strictly in userspace (`docs/spec/10-simplicity-and-complexity-budget.md`).

---

## 4. Handle & Capability Semantics

### 4.1 Handle Layout & Rights Bitmask

Handles are opaque 64-bit process-local tokens packing a table slot index and non-zero generation counter (`u64` wire form: `(gen << 32) | slot_idx`). Generation `0` is reserved for `HANDLE_INVALID`. When a handle table slot reaches `gen == 0xFFFF_FFFF`, the slot is **permanently retired** (never reused), guaranteeing that a previously issued `u64` handle token can never repeat or revalidate a stale capability.

```kyogre
struct Handle {
    slot_idx: u32, // +0x00: index into process handle table
    gen:      u32, // +0x04: slot generation (0 == invalid; slot permanently retired at 0xFFFF_FFFF)
}
assert Handle.SIZE == 8

const HANDLE_INVALID: Handle = Handle { slot_idx: 0, gen: 0 }

// Common rights (bits 0..15)
const RIGHT_DUP:       u32 = 1 << 0  // duplicate handle with equal or subset rights
const RIGHT_TRANSFER:  u32 = 1 << 1  // transfer over ChannelEnd or proc_spawn
const RIGHT_WAIT:      u32 = 1 << 2  // bind or wait on object readiness via Port
const RIGHT_READ:      u32 = 1 << 3  // read bytes, messages, or state
const RIGHT_WRITE:     u32 = 1 << 4  // write bytes, messages, or state
const RIGHT_MAP:       u32 = 1 << 5  // map VmObj/DmaBuf into VmSpace (or mutate VmSpace)
const RIGHT_EXEC:      u32 = 1 << 6  // map executable VmObj or start Proc/Thread
const RIGHT_INSPECT:   u32 = 1 << 7  // query metadata, stats, counters
const RIGHT_CONTROL:   u32 = 1 << 8  // mutate quotas, priority, device/port policy

// Type-specific rights (bits 16..31)
const RIGHT_SPAWN:     u32 = 1 << 16 // Job: spawn child Job/Proc; Proc: create Thread
const RIGHT_KILL:      u32 = 1 << 17 // Job/Proc/Thread: terminate or suspend
const RIGHT_ENUMERATE: u32 = 1 << 18 // Dir/Job: list entries or child objects
const RIGHT_FLUSH:     u32 = 1 << 19 // File/Dir/Device: issue persistence/cache barrier
const RIGHT_DMA:       u32 = 1 << 20 // DmaBuf/Device: bind or submit hardware DMA
const RIGHT_MODESET:   u32 = 1 << 21 // Device (display): change mode, CRTC, or lease
```

**Monotonicity & Derivation Rule:** Duplication (`handle_dup`) requires `RIGHT_DUP` and may only **attenuate** (subtract) rights: `(requested & ~held) == 0`. Attempting to amplify rights, set unknown bits, or combine rights invalid for the target object type returns `ERR_INVAL`. All authority-creating and authority-deriving calls (`dir_open`, `file_open`, `dev_open`, `vm_map`, `dmabuf_create`, `job_create`) obey the normative per-argument rights matrix in `docs/spec/05-syscall-abi-ports-and-ipc.md`, bounded by the scope's delegable rights and ancestor `Job` quotas.

### 4.2 Atomic Process Spawn (`proc_spawn`)

`proc_spawn(job, image_vmo, startup_desc)` creates a `Proc`, `VmSpace`, and initial `Thread` inside `job` (`RIGHT_SPAWN`) from an executable `image_vmo` (`RIGHT_READ | RIGHT_EXEC`). The child's initial handle table is installed **atomically before instruction 0**: there is zero ambient root `Dir`, zero inherited fd table, and zero ambient `Device` access. The kernel validates `grants_len <= 64` before copying the `HandleGrant` array (`P0-1`), snapshots `startup_desc` and all grants before validation, and on any failure rolls back all state, preserves caller handles, and leaves **no runnable half-child**.

```kyogre
const GRANT_MOVE:      u32 = 1 << 0 // move handle from caller (else duplicate on proc_spawn)
const SPAWN_SUSPENDED: u32 = 1 << 0 // create main thread in suspended state

struct HandleGrant {
    src_handle:  Handle, // +0x00: handle in caller's table
    dst_slot:    u32,    // +0x08: deterministic slot index in child's handle table
    rights_mask: u32,    // +0x0C: attenuation mask (granted = src.rights & rights_mask)
    flags:       u32,    // +0x10: proc_spawn: GRANT_MOVE (RIGHT_TRANSFER) or 0=dup (RIGHT_DUP); chan_send: GRANT_MOVE only
    _pad:        u32,    // +0x14: reserved, must be 0
}
assert HandleGrant.SIZE == 24

struct ProcSpawnDesc {
    grants_ptr:     u64,    // +0x00: user VA of HandleGrant[grants_len]
    grants_len:     u32,    // +0x08: count of initial handle grants (<= 64, checked pre-copy)
    flags:          u32,    // +0x0C: SPAWN_SUSPENDED; unknown bits -> ERR_INVAL
    entry_arg:      u64,    // +0x10: opaque u64 delivered in arg0 at instruction 0
    stack_bytes:    u64,    // +0x18: initial user stack bytes (0 = kernel default)
    bootstrap_vmo:  Handle, // +0x20: optional RO VmObj for argv/config (or HANDLE_INVALID)
    exception_port: Handle, // +0x28: optional Port for fault delivery (or HANDLE_INVALID)
    name_ptr:       u64,    // +0x30: user VA of UTF-8 diagnostic name
    name_len:       u32,    // +0x38: name byte length (max 64)
    _pad:           u32,    // +0x3C: reserved, must be 0
}
assert ProcSpawnDesc.SIZE == 64
```

- **Grant Flag Semantics & Bounds:** `grants_len` is strictly bounded (`<= 64`) and checked before array copy (`P0-1`; excess returns `ERR_INVAL`). On `proc_spawn`, `HandleGrant.flags == GRANT_MOVE` moves the handle (requires `RIGHT_TRANSFER`) and `0` duplicates it (requires `RIGHT_DUP`); unknown bits return `ERR_INVAL`. On `ChannelEnd` (`chan_send`), transfers are strictly **move-only** (`GRANT_MOVE` required; `0` returns `ERR_INVAL`).
- **Bootstrap Delivery & Suspended Start:** `proc_spawn` returns the child `Proc` handle to the caller. Before instruction 0, the child starts with its own `VmSpace` handle installed at reserved slot `0` and its own `Proc` handle at reserved slot `1`, unless overridden by explicit `HandleGrant`s. Callers holding `RIGHT_CONTROL` on a `SPAWN_SUSPENDED` child `Proc` inspect/map its address space via `proc_get_vmspace` and start execution via `proc_start` (see `docs/spec/05-syscall-abi-ports-and-ipc.md`).

### 4.3 Channel Transfer, Revocation & Budget Ownership

- **Channel Transfer:** Enqueueing a message on a `ChannelEnd` (`chan_send`) performs an **atomic move-on-enqueue** for all attached handles (`GRANT_MOVE` required and `RIGHT_TRANSFER` held; `flags == 0` returns `ERR_INVAL`), with optional per-handle rights attenuation. Every `ChannelEnd` bounds **both** queued bytes and queued handle count; if either limit is exceeded, the syscall returns `ERR_AGAIN` and leaves all sender handles completely intact.
- **Real Revocation Boundaries:** *"Generation is not revocation."* Closing a handle advances only that caller's slot generation and drops its local reference; existing duplicates remain valid. When a slot reaches `gen == 0xFFFF_FFFF`, it is **permanently retired** (never reused) so no previously issued `u64` handle token can ever repeat or revalidate a stale capability. True revocation occurs exclusively at enforcement boundaries:
  1. **`Job` kill/stop:** recursively terminates all descendant `Job`s/`Proc`s and closes their handle tables.
  2. **`VmSpace` unmap/teardown:** clears page-table entries and completes TLB shootdowns.
  3. **`Device` session/lease invalidation:** increments the device lease epoch, rejects stale submissions with `ERR_DEVICE_LOST`, and quiesces DMA before reassignment.
- **Budget Ownership:** Every physical page backing a `VmObj` or `DmaBuf` remains charged to its named owning `Job` budget until the **final** kernel reference drops—including references held by sibling processes, sitting in queued `ChannelEnd` messages, or pinned by in-flight DMA/I/O. Memory cannot be laundered out of a `Job` quota via IPC.

---

## 5. Canonical Ecosystem Proof (Rotom & Regigigas)

| Workload | Legacy Linux / POSIX Friction | Ruby Primitive Replacement |
| :--- | :--- | :--- |
| **Rotom** (~9.5k LOC tax) | `wayland.asm` + `x11.asm` display protocol boilerplate (~5.1k LOC) | Leased display `Device` (`PresentEndpoint`) + `VmObj`/`DmaBuf` `Surface` + `Port` feedback/release |
| **Rotom** | `xkb.asm` 3-pass XKB DSL compiler (~1.6k LOC) | Canonical `InputEvent` stream on `Port` (physical keycode + translated UTF-32 + mods) |
| **Rotom** | `sysfont.asm` `fc-match` subprocesses, XML & directory crawl (~1.4k LOC) | Read-only `/sys/fonts` `Dir`/`File` granted at `proc_spawn`; TrueType rasterization in userspace |
| **Rotom** | `pty.asm` `/dev/ptmx` + 5 ioctls + `fork` + `/proc/<pid>/cwd` (~0.8k LOC) | `ByteStream` pair + `ChannelEnd` geometry/control (`Console`) + `proc_spawn` + `RIGHT_INSPECT` |
| **Rotom** | `signalfd4` / `timerfd` / `poll` side-table plumbing | Unified `Port` timers, readiness, and non-destructive `Proc` exit observation |
| **Regigigas** (#1) | Divergent x86-64/AArch64 syscall numbers & ABIs | Identical dual-arch syscall table & zero-panic `(ret0, ret1)` tuple ABI (`05-syscall-abi-ports-and-ipc.md`) |
| **Regigigas** (#2) | 6 fragmented wait primitives (`epoll`/`eventfd`/`timerfd`/`signalfd`/`futex`/`wait4`) | Single unified `Port` (completions, readiness, deadlines) + `(VmObj, offset)` futex |
| **Regigigas** (#3) | Bolted-on `openat2(RESOLVE_BENEATH)` path-escape sandboxing | Capability-rooted workspace `Dir` handle with confined resolution (`07-storage-fs-and-networking.md`) |
| **Regigigas** (#4) | Non-atomic directory durability (`flock` + 4-step `fsync` + `renameat2` + WAL) | Native CoW transactional extent FS (`tx_begin` / `tx_commit`) with explicit persistence completion |
| **Regigigas** (#5) | `auxv` page-size scraping, 3-syscall guard-page slabs, Linux overcommit/OOM killer | `RubySysPage` page size, single-call `VM_GUARD_BOTH`, deterministic `Job` budgets (`ERR_QUOTA`/`ERR_OOM`) |
| **Regigigas** (#6) | 4 desktop live-preview backends (Wayland DMA-BUF/SHM, X11 SHM/PutImage) | One `PresentEndpoint` + `Surface` ABI for direct scanout and composited windows |
| **Regigigas** (#7) | Zero-libc GPU compute submission & cancellation friction (`shader_ir`) | Mediated GPU `Device` context + `DmaBuf` + explicit fence completion & cancel on `Port` |

---

## 6. Canonical Error Codes

All syscalls return the zero-panic dual-return tuple `(abi.ret0 = value, abi.ret1 = err)` where `err == 0` (`OK`) on success and `err < 0` from this closed 18-code set across `docs/spec/02-boot-and-platform.md` through `docs/spec/10-simplicity-and-complexity-budget.md`:

| Code | Value | Meaning |
| :--- | :---: | :--- |
| `OK` | `0` | Success |
| `ERR_INVAL` | `-1` | Invalid argument, flags, alignment, rights mask, or malformed descriptor |
| `ERR_BAD_HANDLE` | `-2` | Invalid slot, stale generation, closed handle, or wrong object type |
| `ERR_ACCESS` | `-3` | Valid handle, but missing required capability right(s) or confinement violation |
| `ERR_OOM` | `-4` | Global physical memory pool, contiguous huge-page pool, or kernel slab exhausted |
| `ERR_QUOTA` | `-5` | `Job` memory, DMA-pin, handle, process, thread, or queue budget exceeded |
| `ERR_AGAIN` | `-6` | Non-blocking operation would block, CQ backpressure active, or transient retry |
| `ERR_TIMED_OUT` | `-7` | Wait deadline or hardware quiescence timeout expired |
| `ERR_PEER_CLOSED` | `-8` | Peer endpoint of `ChannelEnd`, `ByteStream`, or `Port` is closed |
| `ERR_NOT_FOUND` | `-9` | Named entry, object, or path component does not exist |
| `ERR_EXISTS` | `-10` | Target entry or registration already exists |
| `ERR_BUSY` | `-11` | Resource is locked, active mapping conflict, or `Device` lease already held |
| `ERR_CONFLICT` | `-12` | Stale transaction generation or atomic compare/version mismatch |
| `ERR_IO` | `-13` | Unrecoverable hardware, bus, storage, or backing I/O failure |
| `ERR_DEVICE_LOST` | `-14` | Device reset, revoked lease, offlined device, or fatal hardware fault |
| `ERR_CANCELED` | `-15` | Pending request or `Port` operation explicitly canceled before completion |
| `ERR_UNSUPPORTED` | `-16` | Operation, device feature, or hardware capability unsupported on this backend |
| `ERR_FAULT` | `-17` | Invalid or unmapped user virtual address during copy/snapshot or unmapped wait target |
| `ERR_RANGE` | `-18` | Offset, length, index, or LBA range out of valid bounds |
