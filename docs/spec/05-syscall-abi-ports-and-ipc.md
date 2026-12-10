# 05 — Unified Syscall ABI, SysPage, Ports & IPC

> **Core Contract:** Ruby exposes one identical syscall table, error vocabulary, and binary layout across `x86_64` and `aarch64`, matching dispatch cost to workload via synchronous syscalls, unified `Port` async completions (with optional mapped SPSC SQ/CQ rings), and a zero-authority read-only `RubySysPage`—with zero POSIX signals, zero hidden kernel buffering, and zero kernel PTY/termios line discipline.

---

## 1. Three ABI Paths (Cost-Matched Dispatch)

| ABI Path | Typical Operations | Cost Profile | Authority & Safety Boundary |
| :--- | :--- | :--- | :--- |
| **1. Synchronous Syscall** | Handle ops, `vm_reserve`/`vm_commit`/`vm_map`/`vmobj_seal_exec`, `proc_spawn`, `thread_create`, nonblocking `ChannelEnd`/`ByteStream` ops, `futex_*`, `port_wait`/`port_submit_batch`, `dev_control` | ~100–250 cycles; immediate return | Enters ring 0 / EL1; validates capability handles & snapshots input structs before acting |
| **2. Async Submission → `Port` Completion** | File/block I/O, `fs_tx_commit`, GPU compute batches, display presents, NIC RX/TX queues (`06-display-input-and-gpu.md`, `07-storage-fs-and-networking.md`) | Amortized over batches; zero-syscall prep/drain in ring mode | `port_submit_batch` syscall on day 1; optional mapped SPSC SQ/CQ ring mode (`port_ring_attach`) |
| **3. Read-Only `RubySysPage`** | Monotonic clock read, `page_size`/`page_shift`, `cpu_count`, `arch_id`, `cpu_features` | ~5–15 cycles; zero syscalls | Mapped at `0x0000_7FFF_FFFF_0000` (64 KiB, User `RO` `NX`); pure read-only data, **zero authority** |

---

## 2. Unified Dual-Arch Syscall Register Binding & Kyogre Contracts

Syscall numbers, canonical error codes (`01-architecture-and-objects.md`), field widths, and struct binary layouts are **100% identical** on `x86_64` and `aarch64`.

| Binding | `x86_64` (`syscall`) | `aarch64` (`svc #0`) |
| :--- | :--- | :--- |
| **Syscall Number** | `rax` | `x8` |
| **Arguments `arg0..arg5`** | `rdi`, `rsi`, `rdx`, `r10`, `r8`, `r9` | `x0`, `x1`, `x2`, `x3`, `x4`, `x5` |
| **Return Tuple `(ret0, ret1)`** | `(rax, rdx)` | `(x0, x1)` |
| **Kernel Clobbers** | `rcx`, `r11`, `RFLAGS` (all other GPRs preserved) | None beyond `x0`, `x1` (`x2..x30`, `sp_el0` preserved) |

- **Zero-Panic Dual-Return Tuple:** Every syscall returns `(value, OK)` (`ret1 == 0`) on success, or `(0, ERR_*)` (`ret1 < 0`, drawn strictly from the 18 canonical codes in `01-architecture-and-objects.md`) on failure—never panicking userspace or raising POSIX signals (`04-arch-hal-traps-and-scheduling.md`).
- **Explicit Partial-I/O Rule & Zero-Count Exceptions:** Streaming/batched syscalls (`stream_write`, `stream_read`, `port_submit_batch`, `port_wait`) either commit a non-empty prefix and return `(completed_count > 0, OK)` **or** commit nothing and return `(0, ERR_*)`—never `(n > 0, ERR_*)`. The **only** legitimate `(0, OK)` non-transfer exceptions are: (1) `stream_read` clean EOF after peer `STREAM_SHUT_WR` and drain, (2) `port_submit_batch(port, 0, 0, flags)` SQ ring doorbell kick, (3) `port_wait(port, 0, 0, deadline_ns)` mapped-CQ wakeup, and (4) zero-length `stream_read`/`stream_write` (`len == 0` returns `(0, OK)` only after handle and rights validation). Any non-`OK` return guarantees **zero** partial side effect so retrying never duplicates work; atomic ops (`chan_send`, `proc_spawn`, `vm_map`, `handle_dup`) are strictly all-or-nothing.
- **Kyogre `contract` vs. Hostile Callers:** Published Kyogre `contract` declarations statically verify userspace wrapper register bindings and clobbers (`08-kyogre-toolchain-and-gaps.md`). The kernel still treats every caller as hostile: it re-validates all handles/rights/flags and snapshots all user descriptors via `copy_from_user` (`03-memory-and-vmm.md`) into kernel-private memory before acting (closing TOCTOU per `01-architecture-and-objects.md`).

---

## 3. Syscall Table v1 (`0x00..0x6F`, 54 Unified Syscalls)

Ruby v1 exposes **54 unified syscalls** across `0x00..0x6F`. Numbers `0x70..0x7F` and unused gaps inside each range are reserved and return `(0, ERR_UNSUPPORTED)`. All arguments fit in `arg0..arg5` (`<= 6` registers); only the 12 public object types (`01-architecture-and-objects.md`) appear as handles.

| Group | Num | Syscall & Arguments | Return `ret0` on `OK` / Required Rights & Notes |
| :--- | :---: | :--- | :--- |
| **Handles & Clock** (`0x00..0x0F`) | `0x00` | `handle_close(h)` | `0`; drops local slot & advances slot generation |
| | `0x01` | `handle_dup(h, rights_mask)` | New `Handle`; requires `RIGHT_DUP`, monotonic attenuation only |
| | `0x02` | `handle_inspect(h, info_kind, out_ptr, out_len)` | Bytes written; `RIGHT_INSPECT` on `h` (or `HANDLE_INVALID` + `SYSINFO_*`) |
| | `0x03` | `clock_monotonic()` | Monotonic `ns`; fallback when `RubySysPage` clock is unsafe |
| **Jobs, Procs & Threads** (`0x10..0x1F`) | `0x10` | `job_create(parent_job, flags)` | Child `Job` handle; requires `RIGHT_SPAWN` |
| | `0x11` | `job_set_quota(job, quota_desc_ptr)` | `0`; requires `RIGHT_CONTROL` (mem/DMA/handle/CPU budgets) |
| | `0x12` | `job_kill(job)` | `0`; requires `RIGHT_KILL`; recursive kill, nonblocking DMA teardown |
| | `0x13` | `proc_spawn(job, image_vmo, desc_ptr)` | Child `Proc` handle; `RIGHT_SPAWN` + `RIGHT_READ\|EXEC` (`01`) |
| | `0x14` | `proc_exit(status)` | Never returns; latches `FAULT_NONE` + `exit_status` (`04`) |
| | `0x15` | `proc_kill(proc)` | `0`; requires `RIGHT_KILL`; halts threads, latches `FAULT_KILLED` |
| | `0x16` | `proc_fault_info(proc, out_ptr)` | `64` (`FaultRecord.SIZE`); `RIGHT_INSPECT`, non-destructive (`04`) |
| | `0x17` | `thread_create(proc, pc, sp, arg0, tls, flags)` | `Thread` handle; requires `RIGHT_SPAWN` on `Proc` |
| | `0x18` | `thread_exit()` | Never returns; terminates calling `Thread` |
| | `0x19` | `thread_yield()` | `0`; voluntary scheduler yield (`04-arch-hal-traps-and-scheduling.md`) |
| | `0x1A` | `futex_wait(addr, expected, deadline_ns)` | `0`; keyed on `(VmObj, offset)`, returns `ERR_AGAIN`/`ERR_TIMED_OUT` |
| | `0x1B` | `futex_wake(addr, max_count)` | Woken thread count; keyed on `(VmObj, offset)` (`04`) |
| | `0x1C` | `proc_start(proc)` | `0`; requires `RIGHT_CONTROL` on `Proc`; resumes `SPAWN_SUSPENDED` (`01`) |
| | `0x1D` | `proc_get_vmspace(proc, rights_mask)` | Attenuated `VmSpace` handle; requires `RIGHT_CONTROL` on `Proc` |
| **Memory & DMA** (`0x20..0x2F`) | `0x20` | `vmobj_create(job, size_bytes, flags)` | `VmObj` handle; dual-gate zero-overcommit admission (`03`) |
| | `0x21` | `vmobj_seal_exec(vmo)` | `0`; verifies zero writable aliases/DMA writes, sets `VMO_F_EXEC_SEALED` |
| | `0x22` | `vm_reserve(vmspace, va_hint, len, flags_ptr)` | Reserved base VA; requires `RIGHT_MAP`, charges VMA metadata only |
| | `0x23` | `vm_commit(vmspace, va, len, flags)` | `0`; requires `RIGHT_MAP`, commits reserved range (`ERR_QUOTA`/`ERR_OOM`) |
| | `0x24` | `vm_map(vmspace, vmo, off, len, va_hint, flags_ptr)` | Mapped usable base VA; supports atomic `VM_GUARD_BOTH` (`03`) |
| | `0x25` | `vm_unmap(vmspace, va, len)` | `0`; unmaps range & completes TLB shootdown (`03`) |
| | `0x26` | `dmabuf_create(dev, vmo, off, len, dir, out_ptr)` | `DmaBuf` handle; requires `RIGHT_DMA`, bills `job.dma_pinned_limit` |
| | `0x27` | `dmabuf_sync(dmabuf, offset, len, dir)` | `0`; CPU↔device cache clean/invalidate barrier (`03`) |
| **Ports & Async I/O** (`0x30..0x3F`) | `0x30` | `port_create(job, cq_capacity, flags)` | `Port` handle; bounds completion queue depth within `Job` quota |
| | `0x31` | `port_bind(port, target, signals, key, flags)` | `0`; requires `RIGHT_WAIT` on `target`, atomic level-check + register |
| | `0x32` | `port_timer(port, deadline_ns, key, flags)` | `req_id`; arms monotonic deadline on `Port` (replaces `timerfd`) |
| | `0x33` | `port_submit_batch(port, entries_ptr, count, flags)` | Accepted count (`0` entries = SQ ring doorbell kick); `ERR_AGAIN` if full |
| | `0x34` | `port_cancel(port, req_id, flags)` | `0` if cancel dispatched, else `ERR_NOT_FOUND` (races with completion) |
| | `0x35` | `port_wait(port, out_ptr, max_events, deadline_ns)` | Drained event count (`out_ptr==0` = mapped-CQ sleep wait) |
| | `0x36` | `port_ring_attach(port, sq_vmo, cq_vmo, flags)` | `0`; requires `RIGHT_CONTROL`, attaches SPSC SQ/CQ `VmObj` rings |
| **IPC** (`0x40..0x4F`) | `0x40` | `chan_create(job, max_msgs, flags, out_ends_ptr)` | `0`; writes `[end0, end1]` `ChannelEnd` pair |
| | `0x41` | `chan_send(chan, msg_desc_ptr)` | `0`; requires `RIGHT_WRITE`, atomic move-on-enqueue (`ERR_AGAIN` on full) |
| | `0x42` | `chan_recv(chan, msg_desc_ptr)` | Packed `(bytes_read \| (handles_read << 32))`; `RIGHT_READ` |
| | `0x43` | `stream_create(job, cap_bytes, flags, out_ends_ptr)` | `0`; writes full-duplex bidirectional `[end0, end1]` `ByteStream` pair (`4 KiB..1 MiB`) |
| | `0x44` | `stream_write(stream, buf_ptr, len)` | Bytes written (`> 0` on `OK`, except `len==0`); `RIGHT_WRITE`, else `ERR_AGAIN`/`ERR_PEER_CLOSED` |
| | `0x45` | `stream_read(stream, buf_ptr, len)` | Bytes read (`0` + `OK` = clean EOF or `len==0`); `RIGHT_READ`, else `ERR_AGAIN` |
| | `0x46` | `stream_half_close(stream, flags)` | `0`; `STREAM_SHUT_WR`, `STREAM_SHUT_RD`, or `STREAM_ABORT` |
| **Storage & FS** (`0x50..0x5F`) | `0x50` | `dir_open(base_dir, path_ptr, path_len, rights, flags)` | Child `Dir` handle; confined strictly beneath `base_dir` (`07`) |
| | `0x51` | `dir_list(dir, cursor, out_buf_ptr, buf_len)` | Bytes written; requires `RIGHT_ENUMERATE` (`07`) |
| | `0x52` | `file_open(base_dir, path_ptr, path_len, rights, flags)` | `File` handle; confined beneath `base_dir` (`07`) |
| | `0x53` | `file_stat(file, out_stat_ptr)` | `0`; requires `RIGHT_INSPECT` (size, version, extent attrs) |
| | `0x54` | `fs_tx_begin(dir, flags)` | Scoped `tx_id: u64` on `dir` (no new handle type); `RIGHT_WRITE` |
| | `0x55` | `fs_tx_stage(dir, tx_id, op_desc_ptr)` | `0`; stages CoW create/write/rename/unlink into `tx_id` (`07`) |
| | `0x56` | `fs_tx_commit(dir, tx_id, port, user_key, flags)` | `req_id`; async atomic durability commit → `PortEvent` (`RIGHT_FLUSH`) |
| | `0x57` | `fs_tx_abort(dir, tx_id)` | `0`; discards staged mutations cleanly |
| | `0x58` | `file_as_vmo(file, rights_mask)` | Immutable `VMO_KIND_FILE_RO` `VmObj` handle; requires `RIGHT_READ` on `File` (`03`, `07`) |
| **Devices** (`0x60..0x6F`) | `0x60` | `dev_open(scope, id_ptr, id_len, rights, flags)` | Scoped `Device` handle (`scope` is granted `Device`/`Dir`, `06`) |
| | `0x61` | `dev_query(dev, info_kind, out_ptr, out_len)` | Bytes written; requires `RIGHT_INSPECT` |
| | `0x62` | `dev_control(dev, op, arg_ptr, arg_len)` | Op result; requires `RIGHT_CONTROL` (or `RIGHT_MODESET` for display) |
| | `0x63` | `dev_lease_acquire(dev, lease_desc_ptr)` | Lease epoch `u64`; requires `RIGHT_CONTROL`/`RIGHT_MODESET` (`06`) |
| | `0x64` | `dev_lease_revoke(dev, lease_epoch)` | `0`; bumps epoch, fails stale I/O with `ERR_DEVICE_LOST`, quiesces DMA |

### 3.1 Hosted Sub-Operations, Rights Derivation & Atomic Snapshotting

- **Typed Sub-Operations on Existing Syscalls (Zero Unnamed Syscalls):**
  - **System & Device Queries:** Capability-gated typed `sysinfo` (`06-display-input-and-gpu.md`) is queried via `handle_inspect(HANDLE_INVALID, SYSINFO_*, out_ptr, out_len)` (for unprivileged platform info) or `dev_query(dev, info_kind, out_ptr, out_len)` (for scoped hardware/subsystem metadata).
  - **`dev_control` Sub-Ops (`06-display-input-and-gpu.md`):** `DEV_OP_PRESENT_IMPORT_BACKING`, `DEV_OP_MODESET_TEST`, `DEV_OP_MODESET_COMMIT`, `DEV_OP_GPU_CANCEL`, and `DEV_OP_INPUT_SNAPSHOT` are invoked through `dev_control(dev, op, arg_ptr, arg_len)` with fixed-size typed argument structs.
  - **`ByteStream` Endpoints & `stream_half_close` Flags:** `stream_create` creates **two full-duplex bidirectional `ByteStream` endpoints** `[end0, end1]` (matching `Console` and `netd` TCP streams; asymmetric pipes attenuate rights via `handle_dup`). `stream_half_close(stream, flags)` accepts `STREAM_SHUT_WR` (orderly write-side close → peer reads clean `(0, OK)` EOF after draining), `STREAM_SHUT_RD` (stops local reads; peer writes fail with `ERR_PEER_CLOSED`), and `STREAM_ABORT` (abnormal reset/service death → peer receives `ERR_PEER_CLOSED` or `ERR_DEVICE_LOST` immediately without clean EOF).
- **Per-Argument Rights & Derivation Matrix:**

| Syscall Family | Required Rights & Monotonic Derivation Invariant |
| :--- | :--- |
| **`dir_open` / `file_open` / `dev_open`** | `requested_rights` MUST be a subset of the parent scope handle's delegable rights (`requested_rights & ~parent_rights != 0` → `ERR_ACCESS`). |
| **`vm_map`** | Requires `RIGHT_MAP` on `VmSpace`, plus `RIGHT_MAP` and matching `RIGHT_READ` / `RIGHT_WRITE` / `RIGHT_EXEC` on `VmObj` (and `VMO_F_EXEC_SEALED` set on `VmObj` for `EXEC`). |
| **`dmabuf_create`** | Requires `RIGHT_DMA` on `Device`, plus `RIGHT_READ` (`DMA_TO_DEVICE`), `RIGHT_WRITE` (`DMA_FROM_DEVICE`), or `RIGHT_READ \| RIGHT_WRITE` (`DMA_BIDIR`) on `VmObj`. |
| **Job-Charged Creation (`vmobj_create`, `port_create`, `chan_create`, `stream_create`)** | Requires `RIGHT_WRITE` (or `RIGHT_SPAWN`) on target `Job`; atomically validates and charges resource quotas up the entire ancestor `Job` chain (`ERR_QUOTA` on breach with zero partial allocation). |

- **Header-First Bounded Snapshotting & Atomic Output:** Every syscall accepting variable-length descriptors (`HandleGrant[]` `<= 8`, `RectU32[]` `<= 16`, `GpuBufUse[]`, `wait_fences[]`) snapshots the fixed header first and validates hard count caps **before** any kernel allocation or element copy (`ERR_RANGE`/`ERR_INVAL` on breach). `chan_recv` and pair-creating syscalls (`chan_create`, `stream_create`) reserve destination handle slots upfront and pre-validate/fault-in output user buffers—or stage into reserved slots with full rollback on `ERR_FAULT`—so any `ERR_FAULT` leaves **zero** partial handle leaks or lost messages.

---

## 4. Read-Only `RubySysPage` Contract

Every `VmSpace` maps the single kernel-owned `RubySysPage` at virtual address `0x0000_7FFF_FFFF_0000` inside a 64 KiB-aligned slot (`03-memory-and-vmm.md`, ready for future `16 KiB`/`64 KiB` AArch64 granules) with `User RO | NX | Normal-WB` permissions. It grants **zero authority** and holds immutable platform metadata on Cache Line 0 separated from the SeqLock-updated monotonic clock (`04-arch-hal-traps-and-scheduling.md`) on Cache Line 1.

```kyogre
const SYSPAGE_VA:                   u64 = 0x0000_7FFF_FFFF_0000
const SYSPAGE_MAGIC:                u64 = 0x3130505359425552 // "RUBYSP01" (LE)
const SYSPAGE_CLOCK_USERSPACE_SAFE: u32 = 1 << 0             // invariant TSC / CNTVCT_EL0 safe

struct RubySysPage align 64 {
    // Cache Line 0 (0x00..0x3F): Immutable boot & topology metadata
    magic:           u64,    // +0x00  SYSPAGE_MAGIC
    abi_version:     u32,    // +0x08  1
    arch_id:         u32,    // +0x0C  1=x86_64, 2=aarch64
    page_size:       u32,    // +0x10  4096 (parameterized for 16K/64K granules)
    page_shift:      u32,    // +0x14  12
    cpu_count:       u32,    // +0x18  online logical CPUs
    _pad0:           u32,    // +0x1C  0
    cpu_features:    u64,    // +0x20  arch SIMD/crypto/ISA feature bitmask
    reserved0:       u8[24], // +0x28  zero-initialized pad to 0x40
    // Cache Line 1 (0x40..0x7F): SeqLock-guarded monotonic clock calibration
    clock_seq:       u32,    // +0x40  SeqLock (even = stable, odd = kernel updating)
    clock_flags:     u32,    // +0x44  bit 0 = SYSPAGE_CLOCK_USERSPACE_SAFE
    tsc_or_cnt_base: u64,    // +0x48  raw TSC / CNTVCT_EL0 at calibration epoch
    mono_base_ns:    u64,    // +0x50  monotonic nanoseconds at tsc_or_cnt_base
    clock_mult:      u32,    // +0x58  fixed-point multiplier
    clock_shift:     u32,    // +0x5C  fixed-point right shift
    reserved1:       u8[32], // +0x60  zero-initialized pad to 0x80
}
assert RubySysPage.SIZE == 128 // 2 x 64-byte cache lines

// Userspace SeqLock clock read
// x86_64: lfence + rdtsc ordered before final lfence + clock_seq recheck
// aarch64: isb + mrs CNTVCT_EL0 ordered before final dmb ishld + clock_seq recheck
loop {
    let s1 = atomic_load_acquire(&sys.clock_seq)
    if (s1 & 1) != 0 { continue }
    let flags = sys.clock_flags
    if (flags & SYSPAGE_CLOCK_USERSPACE_SAFE) == 0 { return clock_monotonic() }
    let base_cnt = sys.tsc_or_cnt_base
    let base_ns  = sys.mono_base_ns
    let mult     = sys.clock_mult
    let shift    = sys.clock_shift
    let now_cnt  = read_hw_counter_ordered() // lfence+rdtsc (x86_64) / isb+mrs CNTVCT_EL0 (aarch64)
    if fence_and_load_u32(&sys.clock_seq) == s1 { // lfence (x86_64) / dmb ishld (aarch64) + seq recheck
        let delta = if now_cnt >= base_cnt { now_cnt - base_cnt } else { 0 }
        // 128-bit intermediate multiply (mul + umulh) avoids u64 overflow
        return base_ns + mul_u64_u32_shr128(delta, mult, shift)
    }
}
```

- **Kernel Writer Protocol (SeqLock Publication):** Recalibration updates run under a single kernel clock writer lock with strict release ordering: `atomic_store_release(&sys.clock_seq, seq + 1)` (odd, writer active) → `dmb ishst` / compiler store barrier → update `tsc_or_cnt_base`, `mono_base_ns`, `clock_mult`, `clock_shift` → `dmb ishst` / compiler store barrier → `atomic_store_release(&sys.clock_seq, seq + 2)` (even, stable).
- **Reader Ordering, Overflow Bounds & Eligibility Gate:** Userspace MUST execute `lfence + rdtsc` (`x86_64`) or `isb + mrs CNTVCT_EL0` (`aarch64`) **before** the closing `lfence` / `dmb ishld` + `clock_seq` recheck so the hardware counter read cannot hoist ahead of `s1` or sink past the closing sequence check. Intermediate scaling uses a **128-bit product** (`mul`/`umulh`) paired with periodic kernel recalibration (`<= 1 s` interval) guaranteeing zero overflow across all counter frequencies. The kernel sets `SYSPAGE_CLOCK_USERSPACE_SAFE` **only** after verifying cross-CPU counter monotonicity (invariant TSC on `x86_64`; synchronized `CNTVCT_EL0` plus `CNTKCTL_EL1.EL0VCTEN = 1` on `aarch64`); otherwise userspace falls back transparently to `clock_monotonic()`.

---

## 5. `Port` Completion Semantics & Optional Mapped SPSC SQ/CQ Rings

`Port` unifies async I/O completions, readiness edges, fault/input delivery, and monotonic timers into one handle (replacing Linux's `epoll`/`io_uring`/`timerfd`/`eventfd`/`signalfd`/`wait4` split).

### 5.1 Completion, Cancellation & Backpressure Semantics
1. **Caller-Chosen Unique `req_id` & Terminal Completion:** Every `IoSubmitEntry` carries a **caller-chosen non-zero `req_id: u64`** that must be unique among all currently active (in-flight) requests on that `Port` (`req_id == 0` fails with `ERR_INVAL`; a duplicate active `req_id` fails with `ERR_BUSY`). Because `req_id` is known upfront—and serves directly as `present_id` (display) and `fence_id` (GPU)—`port_cancel(port, req_id, flags)` and GPU `wait_fences[]` work identically in both `port_submit_batch` and mapped-ring modes. Direct syscalls (`port_timer`, `fs_tx_commit`) return a unique kernel-allocated `req_id` from the same `Port` active-request namespace. Every accepted submission emits **exactly one** terminal `PortEvent` (after which `req_id` may be reused); any refused admission returns `(0, ERR_*)` synchronously and produces **zero** subsequent events.
2. **Capacity Reservation on Admission (Zero-Drop Backpressure & 2-Credit Presents):** Upon admitting an async request, the kernel reserves its required CQ credit(s) from the `Port`'s bounded capacity: standard async ops reserve **1** credit, while `IO_OP_PRESENT` reserves **2** credits upfront—one for the non-terminal `PORT_EV_PRESENT_FB` (kind `6`, carrying `PresentationFeedback`) and one for the terminal `PORT_EV_BUF_RELEASE` (kind `7`, carrying `BufferRelease`, `06-display-input-and-gpu.md`). If userspace stops draining the `Port` and unreserved CQ capacity is insufficient, new admissions fail synchronously with `ERR_AGAIN`. Completions are **never** silently dropped, overwritten, or backed by unbounded kernel queues.
3. **Coalescible Readiness vs. Non-Coalescible Completions:**
   - **Object readiness (`port_bind`):** Atomically registers interest on a handle (`ChannelEnd`, `ByteStream`, `Proc`, `Device`) **and** samples current state in the same critical section—so `Proc` exit-before-subscribe (`04-arch-hal-traps-and-scheduling.md`) or bytes-before-bind are **never** missed. Repeated readiness edges for the same binding coalesce into a single pre-reserved `PORT_EV_READY` slot.
   - **Async completions & timers:** Terminal I/O, `fs_tx_commit`, GPU/display/NIC completions, and `port_timer` expirations **never** coalesce; each delivers its exact `req_id`, `user_key`, `status`, and result payload.
4. **Cancellation (`port_cancel`):** Races legally with normal execution. Regardless of timing, the request emits **exactly one** terminal `PortEvent` retaining the winning completion's actual status (`OK`, `ERR_IO`, `ERR_DEVICE_LOST`, or `ERR_CANCELED`). **Cancellation is not rollback:** effects already committed to storage or hardware prior to cancellation remain visible.

### 5.2 Wire Structures, Unified Envelope Mapping & Optional SPSC SQ/CQ Ring Mode

```kyogre
// PortEvent.kind: 1=COMPLETE, 2=READY, 3=TIMER, 4=FAULT (04), 5=INPUT (06), 6=PRESENT_FB (06), 7=BUF_RELEASE (06)
// IoSubmitEntry.opcode: 1=READ, 2=WRITE, 3=FLUSH, 4=TX_COMMIT, 5=DEV_SUBMIT, 6=PRESENT, 7=NET_TX, 8=NET_RX, 9=DISCARD
struct PortEvent align 8 {
    user_key: u64,    // +0x00  caller-supplied opaque correlation key
    req_id:   u64,    // +0x08  matching IoSubmitEntry.req_id / present_id / fence_id (0 for readiness/input)
    kind:     u16,    // +0x10  PORT_EV_* (1..7)
    flags:    u16,    // +0x12  EV_F_COALESCED | EV_F_PEER_CLOSED
    status:   i32,    // +0x14  canonical error code (OK or ERR_*)
    result0:  u64,    // +0x18  bytes transferred / ready mask / latch_time_ns
    result1:  u64,    // +0x20  secondary payload (refresh_seq, exit_status, aux)
    payload:  u8[24], // +0x28  inline event tail (e.g. PresentationFeedback tail or 24 B BufferRelease; 48 B InputEvents travel on bound input ring/ChannelEnd)
}
assert PortEvent.SIZE == 64 // 1 cache line

struct IoSubmitEntry align 8 {
    user_key:   u64,    // +0x00  echoed verbatim in PortEvent.user_key
    target:     Handle, // +0x08  target File, Dir, or Device handle (lease_epoch bound to Device handle)
    buf_handle: Handle, // +0x10  backing VmObj or DmaBuf handle (or HANDLE_INVALID for VA descriptor)
    opcode:     u16,    // +0x18  IO_OP_* (1..9)
    flags:      u16,    // +0x1A  per-op flags (e.g. BLOCK_F_FUA, NET_PKT_*, IO_F_BARRIER)
    aux32:      u32,    // +0x1C  queue/engine index or op modifier (never lease_epoch)
    target_off: u64,    // +0x20  target byte/LBA offset, tx_id, or descriptor user VA
    buf_off:    u64,    // +0x28  byte offset inside buf_handle
    len:        u64,    // +0x30  transfer length or descriptor byte size
    req_id:     u64,    // +0x38  caller-chosen unique active req_id (!= 0; also present_id / fence_id)
}
assert IoSubmitEntry.SIZE == 64 // 1 cache line

struct PortRingHeader align 64 {
    // Cache Line 0 (0x00..0x3F): Producer-owned index + immutable geometry
    head:       u32,    // +0x00  monotonic producer write index (release-stored)
    prod_flags: u32,    // +0x04  producer doorbell / wakeup hints
    ring_mask:  u32,    // +0x08  capacity - 1 (power of two; kernel snapshots at attach, never trusted at runtime)
    entry_size: u32,    // +0x0C  64 (IoSubmitEntry.SIZE or PortEvent.SIZE)
    magic:      u32,    // +0x10  0x50524E47 ("PRNG")
    version:    u32,    // +0x14  1
    _pad_prod:  u8[40], // +0x18  pad to isolate producer cache line
    // Cache Line 1 (0x40..0x7F): Consumer-owned index (zero false sharing)
    tail:       u32,    // +0x40  monotonic consumer read index (release-stored)
    cons_flags: u32,    // +0x44  bit 0 = RING_F_WAIT_ARMED
    _pad_cons:  u8[56], // +0x48  entries[] begins at +0x80
}
assert PortRingHeader.SIZE == 128 // 2 x 64-byte cache lines
```

**Unified `IoSubmitEntry` Envelope Mapping** (shared identically by M6 `port_submit_batch` and M7 mapped SQ/CQ rings; display/device `lease_epoch` is bound directly to the `Device` handle and verified in kernel state, never packed into 32-bit `aux32`):

| Domain Descriptor | `opcode` | `IoSubmitEntry` Field Mapping | Completion `PortEvent`(s) |
| :--- | :--- | :--- | :--- |
| **`BlockReq`** (`07`) | `IO_OP_READ` (`1`), `WRITE` (`2`), `FLUSH` (`3`), `DISCARD` (`9`) | `target`=`BlockVolume`, `buf_handle`=`DmaBuf` (`HANDLE_INVALID` for flush/discard), `target_off`=LBA, `buf_off`=sector-aligned offset, `len`=bytes, `flags`=`BLOCK_F_*`, `req_id`=`BlockReq.req_id`, `user_key`=`user_data` | 1× `PORT_EV_COMPLETE` (`1`): `result0`=blocks done, `result1`=`BLOCK_CQ_*` |
| **`PresentReq`** (`06`) | `IO_OP_PRESENT` (`6`) | `target`=`PresentEndpoint` `Device`, descriptor via `buf_handle==HANDLE_INVALID` (`target_off`=user VA of `PresentReq`) or shared `VmObj` (`buf_handle`, `buf_off`), `len`=`64`, `req_id`=`PresentReq.present_id` (must match snapshotted `present_id`, else `ERR_INVAL`) | 2 credits reserved: non-terminal `PORT_EV_PRESENT_FB` (`6`: `result0`=`latch_time_ns`, `result1`=`refresh_seq`, `payload[0..8]`=`status`/`flags`) + terminal `PORT_EV_BUF_RELEASE` (`7`: 24 B `BufferRelease` in `payload`) |
| **`GpuSubmitDesc`** (`06`) | `IO_OP_DEV_SUBMIT` (`5`) | `target`=GPU context `Device`, descriptor via `buf_handle==HANDLE_INVALID` (`target_off`=user VA of `GpuSubmitDesc`) or shared `VmObj` (`buf_handle`, `buf_off`), `len`=`64`, `aux32`=`engine_id`, `req_id`=`fence_id` (used by `wait_fences[]` & `DEV_OP_GPU_CANCEL`) | 1× `PORT_EV_COMPLETE` (`1`): `req_id`=`fence_id`, `status`=`OK`/`ERR_CANCELED`/`ERR_DEVICE_LOST` |
| **`NetPktDesc`** (`07`) | `IO_OP_NET_TX` (`7`), `IO_OP_NET_RX` (`8`) | `target`=`NetQueue` `Device`, `buf_handle`=packet-pool `DmaBuf`, `buf_off`=L2 frame offset, `len`=frame bytes, `aux32`=`(vlan_tci << 16) \| queue_id`, `flags`=`NET_PKT_*`, `req_id`=caller ID, `user_key`=`NetPktDesc.user_data` | 1× `PORT_EV_COMPLETE` (`1`): `result0`=bytes transferred, `result1`=RX/TX `NET_PKT_*` flags & VLAN TCI |

- **SPSC Acquire/Release Protocol:** Each ring is strictly single-producer / single-consumer (**SQ**: user producer → kernel consumer; **CQ**: kernel producer → user consumer). Producers write `entries[head & ring_mask]` before `atomic_store_release(&head, head + 1)`; consumers `atomic_load_acquire(&head)`, read `entries[tail & ring_mask]`, and `atomic_store_release(&tail, tail + 1)`. The kernel snapshots every SQ entry into kernel-private memory before validation (TOCTOU-safe).
- **Hardened Ring Security Contract:** At `port_ring_attach`, the kernel validates both `VmObj`s and captures `ring_mask`, `ring_cap`, and verified `VmObj` mapping length in **kernel-private `Port` state**—never trusting user-writable `PortRingHeader` geometry fields at runtime. The kernel maintains kernel-private shadow copies of `sq_tail` and `cq_head`, validates user-updated `sq.head` (`((sq.head - sq_tail) as u32) <= sq_cap`) and `cq.tail` (`((cq_head - cq.tail) as u32) <= cq_cap`, monotonic forward) via wrap-safe modular distance—failing any backward or out-of-range index immediately with `ERR_INVAL`—binds the SQ ring explicitly to the **attaching `Proc`'s handle table**, and serializes all kernel CQ producers under `port.lock`.
- **Single Active Drain Mode:** Attaching a CQ ring via `port_ring_attach` switches the `Port` exclusively to mapped-CQ draining. Calling `port_wait` with `out_events_ptr != 0` returns `ERR_BUSY` (preventing dual-consumer races); `port_wait(port, 0, 0, deadline_ns)` sleeps cleanly until `cq.head != cq.tail`, and `port_submit_batch(port, 0, 0, flags)` kicks the SQ doorbell.

---

## 6. `ChannelEnd`, `ByteStream`, and `Console` Pairing

| Primitive | Transport Shape & Bounds | Transfer, Readiness & Lifecycle Contract |
| :--- | :--- | :--- |
| **`ChannelEnd`** | Bounded framed message queue (`MAX_MSG_BYTES = 4096`, `MAX_MSG_HANDLES = 8`, depth `1..1024` within `Job` quota) | Atomic **move-on-enqueue** (`chan_send` requires `GRANT_MOVE` on every `HandleGrant` — `0` or unknown flags → `ERR_INVAL` — requires `RIGHT_TRANSFER`, and rejects duplicate source handle slots in one message with `ERR_INVAL`). `ERR_AGAIN` on full leaves all sender handles intact; `chan_recv` validates receiver byte/handle capacity before dequeuing (`ERR_RANGE` leaves the head message queued if either caller buffer is too small); `ERR_PEER_CLOSED` once peer drops (receiver drains queued frames first). Bulk data (`> 4 KiB`) passes a `VmObj`/`DmaBuf` handle. |
| **`ByteStream`** | Full-duplex bidirectional pair `[end0, end1]` backed by bounded nonblocking byte rings (default `64 KiB` per direction, configurable `4 KiB..1 MiB` within `Job` quota) | Zero handle-passing overhead; obeys partial-I/O rule; independent half-close (`STREAM_SHUT_WR` / `STREAM_SHUT_RD`) plus abnormal reset (`STREAM_ABORT` → immediate peer `ERR_PEER_CLOSED` / `ERR_DEVICE_LOST`); `stream_read` returns `(0, OK)` on clean EOF after draining, `stream_write` returns `(0, ERR_PEER_CLOSED)` if reader closed; emits `Port` readiness edges. |

```kyogre
const CHAN_MAX_MSG_BYTES:   u32 = 4096
const CHAN_MAX_MSG_HANDLES: u32 = 8
const STREAM_SHUT_WR:       u32 = 1 << 0
const STREAM_SHUT_RD:       u32 = 1 << 1
const STREAM_ABORT:         u32 = 1 << 2

struct ChanMsgDesc align 8 {
    bytes_ptr:   u64, // +0x00  user VA of message payload bytes
    handles_ptr: u64, // +0x08  send: HandleGrant[handles_len] (GRANT_MOVE required, unique slots), recv: Handle[handles_len]
    bytes_len:   u32, // +0x10  <= CHAN_MAX_MSG_BYTES (4096); recv: capacity (ERR_RANGE leaves msg queued)
    handles_len: u32, // +0x14  <= CHAN_MAX_MSG_HANDLES (8); recv: capacity (ERR_RANGE leaves msg queued)
    flags:       u32, // +0x18  reserved, must be 0
    _pad:        u32, // +0x1C  reserved, must be 0
}
assert ChanMsgDesc.SIZE == 32
```

### The `Console` Pattern (Rotom & Shells — Zero Kernel PTY/Termios)
Ruby has **no** kernel PTY subsystem, `/dev/ptmx`, or `termios` line discipline. A `Console` is a pure `(ByteStream, ChannelEnd)` pairing granted at `proc_spawn`: bidirectional `ByteStream` handles carry raw UTF-8 / ANSI bytes (stdin/stdout/stderr), while one `ChannelEnd` carries typed control frames (`CON_RESIZE { cols, rows, px_w, px_h }`, `CON_CANCEL` for cooperative `Ctrl-C`, `CON_HANGUP`, `CON_FOCUS`). Line editing, VT parsing, and job control remain 100% in userspace.

**Cross-References:** `01-architecture-and-objects.md` (handles, rights, `proc_spawn`, errors) · `03-memory-and-vmm.md` (`VmSpace`/`VmObj`/`DmaBuf`, `copy_from_user`, `RubySysPage` map) · `04-arch-hal-traps-and-scheduling.md` (traps, `SeqLock`, futexes, `FaultRecord`) · `06-display-input-and-gpu.md` (`Device` leases, display/input, GPU submit) · `07-storage-fs-and-networking.md` (`Dir`/`File`, `fs_tx_*`, NIC queues).
