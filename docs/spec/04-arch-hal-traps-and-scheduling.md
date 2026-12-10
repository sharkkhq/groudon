# 04 — Architecture HAL, Traps, Interrupts & SMP Scheduling

> **Core Invariant:** Every CPU executes portable kernel code with `cpu` (`*CpuLocal`) pinned in a dedicated architectural register reloaded unconditionally on every trap/IRQ entry, on a statically bounded integer-only kernel stack with zero nested IRQs, zero lazy-FPU traps, job-fair SMP scheduling, and zero POSIX signals.

---

## 1. Pinned `CpuLocal` & Mandatory IRQ Reload Invariant

Portable kernel code declares `pin cpu @ sysv_x64:r15, aapcs64:x28` (see `08-kyogre-toolchain-and-gaps.md`), keeping `*CpuLocal` permanently resident in a register without TLS/segment lookups. Hardware backs this pointer via `gs:[0]` (`IA32_KERNEL_GS_BASE`, swapped via `swapgs`) on `x86_64` and `tpidr_el1` on `aarch64`.

- **No `.percpu` Linker Magic:** Per-CPU state is a flat boot-allocated array `CpuLocal[MAX_CPUS]` (`MAX_CPUS = 256` in v1; 64 KiB total), indexed directly by `cpu_id`.
- **Mandatory Trap/IRQ Entry & Reload Invariants:** Although `r15` (`x86_64`) and `x28` (`aarch64`) are callee-saved, a `std/` leaf or external library routine may spill and reuse `r15`/`x28` temporarily while IRQs are unmasked. Every entry stub MUST obey the exact architecture- and entry-class-specific recipe below:
  - **`x86_64` `SYSCALL` Fast Path:** `IA32_FMASK` atomically clears `IF|DF|TF|AC|NT` on entry. Execute `swapgs`, save user `rsp` to `[gs:8]` (`scratch_rsp`), load kernel `rsp` from `[gs:16]` (`kstack_top`), push `TrapFrameX64` (saving user `r15`), then load `mov r15, [gs:0]`. On return: validate canonical user `rcx` (`RIP`) and `rsp` (fault/halt the process on non-canonical return rather than trusting `iretq` blindly), restore `r15` and `rsp`, execute `swapgs`, and return via `sysretq`.
  - **`x86_64` Ordinary IDT (Exceptions / IRQs):** Hardware pushes the `iret` frame (`ss`/`rsp`/`rflags`/`cs`/`rip`) onto `tss.rsp0` (if from CPL 3) or the active kernel stack (if from CPL 0). Preserve interrupted `RFLAGS` in the frame, immediately execute `cld` + `clac` (closing any `SMAP`/`DF` leak if an IRQ interrupted `copy_{from,to}_user`), execute `swapgs` iff `(cs & 3) == 3`, push remaining GPRs (including `r15`), then unconditionally reload `mov r15, [gs:0]`. On return: restore `r15`, restore `RFLAGS` (restoring `AC` only for a valid interrupted user-copy continuation; the exception fixup path clears saved `AC`), execute `swapgs` iff returning to CPL 3, and return via `iretq`.
  - **`x86_64` Emergency Entries (`#DF` / `NMI` / `#MC`):** Assign distinct IST stacks (`IST1 = #DF`, `IST2 = NMI`, `IST3 = #MC`) so emergency faults never collide on a shared IST top. Because an NMI can land inside a `swapgs` transition window, read `IA32_GS_BASE` MSR directly: execute `swapgs` iff `IA32_GS_BASE` is not in the higher-half kernel range, execute `cld` + `clac`, save `r15`, load `mov r15, [gs:0]`, and restore the original `GS` base on exit.
  - **`aarch64` All Trap/IRQ Entries:** Save `x0..x30` (including `x28`) into `TrapFrameArm64` on `SP_EL1`, then unconditionally reload `mrs x28, tpidr_el1`. On return, restore `x0..x30` (including `x28`) from `TrapFrameArm64` and return via `eret`.

```kyogre
struct CpuLocal align 64 {
    // Cache Line 0 (0x00..0x3F): Entry-hot trap/syscall slots & CPU identity
    self_va:          u64     // 0x00  Virtual address of this CpuLocal (gs:[0])
    scratch_rsp:      u64     // 0x08  Syscall entry user RSP scratch (gs:[8])
    kstack_top:       u64     // 0x10  Active thread kernel stack top (tss.rsp0)
    current_thread:   u64     // 0x18  *Thread currently running on this CPU
    idle_thread:      u64     // 0x20  *Thread per-CPU idle thread
    cpu_id:           u32     // 0x28  Logical CPU index (0..MAX_CPUS-1)
    hw_id:            u32     // 0x2C  LAPIC ID (x86_64) or MPIDR affinity (aarch64)
    preempt_count:    u32     // 0x30  Non-preemptible critical section depth
    irq_depth:        u32     // 0x34  Active ISR depth (0 or 1; no nested IRQs)
    need_resched:     u32     // 0x38  Non-zero triggers reschedule on exit
    online_flags:     u32     // 0x3C  Bitmask: ONLINE | IDLE | HALTED

    // Cache Line 1 (0x40..0x7F): Per-CPU allocator magazines, TLB & timers
    page_mag_head:    u64     // 0x40  Per-CPU 4 KiB page magazine head (03-memory)
    page_mag_count:   u32     // 0x48  Cached free pages in local magazine
    tlb_pending:      u32     // 0x4C  Pending TLB shootdown IPI flag
    slab_cache:       u64     // 0x50  *SlabCpuCache per-CPU slab magazines (03-memory)
    tlb_gen:          u64     // 0x58  Last acknowledged TLB shootdown generation
    active_vmspace:   u64     // 0x60  *VmSpace loaded in CR3 / TTBR0_EL1
    tick_count:       u64     // 0x68  Monotonic local timer interrupt count
    next_deadline_ns: u64     // 0x70  Armed one-shot local timer deadline (ns)
    softwork_head:    u64     // 0x78  Deferred ISR soft-work queue head

    // Cache Line 2 (0x80..0xBF): Isolated per-CPU runqueue (minimizes steal sharing)
    runq_lock:        u64     // 0x80  SpinLock guarding local runqueue
    runq_head:        u64     // 0x88  *Thread runnable queue head
    runq_tail:        u64     // 0x90  *Thread runnable queue tail
    runq_len:         u32     // 0x98  Count of runnable threads on this CPU
    steal_cursor:     u32     // 0x9C  Round-robin victim CPU for work-stealing
    runq_min_vruntime:u64     // 0xA0  Floor vruntime for newly enqueued threads
    slice_deadline_ns:u64     // 0xA8  Current thread quantum expiry (ns)
    ctx_switches:     u64     // 0xB0  Telemetry: total context switches
    irq_count:        u64     // 0xB8  Telemetry: total hardware IRQs serviced

    // Cache Line 3 (0xC0..0xFF): Arch pointers & telemetry
    arch_tss_or_gicr: u64     // 0xC0  *Tss64 (x86_64) or GICv3 Redistributor VA
    arch_ist_stack:   u64     // 0xC8  Base of dedicated IST1..IST3 emergency stacks
    syscall_count:    u64     // 0xD0  Telemetry: total syscalls dispatched
    idle_ns:          u64     // 0xD8  Accumulated idle nanoseconds
    _reserved:        u8[32]  // 0xE0  Zero-initialized pad to 4 cache lines
}
assert CpuLocal.SIZE == 256
assert CpuLocal.ALIGN == 64
```

---

## 2. Trap, Exception & Interrupt Architecture (`x86_64` & `aarch64`)

Both architectures push a 16-byte-aligned `TrapFrame` onto the active thread's kernel stack before branching to portable Kyogre dispatch (`trap_dispatch` / `syscall_dispatch`; see `05-syscall-abi-ports-and-ipc.md`).

```kyogre
struct TrapFrameX64 align 16 {
    r15:      u64   // 0x00  Saved BEFORE `mov r15, [gs:0]`
    r14:      u64   // 0x08
    r13:      u64   // 0x10
    r12:      u64   // 0x18
    rbp:      u64   // 0x20
    rbx:      u64   // 0x28
    r11:      u64   // 0x30  User RFLAGS on `syscall`
    r10:      u64   // 0x38
    r9:       u64   // 0x40
    r8:       u64   // 0x48
    rax:      u64   // 0x50  Syscall number / return value
    rcx:      u64   // 0x58  User RIP on `syscall`
    rdx:      u64   // 0x60
    rsi:      u64   // 0x68
    rdi:      u64   // 0x70
    cr2:      u64   // 0x78  CR2 on #PF, else 0
    flags:    u64   // 0x80  Entry kind: EXC=0, IRQ=1, SYSCALL=2
    vector:   u64   // 0x88  IDT vector 0..255 (or 0x100 for syscall)
    err_code: u64   // 0x90  Hardware error code or synthetic 0
    rip:      u64   // 0x98  Hardware iret frame begins here
    cs:       u64   // 0xA0
    rflags:   u64   // 0xA8
    rsp:      u64   // 0xB0
    ss:       u64   // 0xB8
}
assert TrapFrameX64.SIZE == 192
assert TrapFrameX64.SIZE % 16 == 0

struct TrapFrameArm64 align 16 {
    x:        u64[31] // 0x00  x0..x30 (x28 saved BEFORE `mrs x28, tpidr_el1`)
    sp_el0:   u64     // 0xF8  User stack pointer
    elr_el1:  u64     // 0x100 Interrupted PC
    spsr_el1: u64     // 0x108 Interrupted PSTATE
    esr_el1:  u64     // 0x110 Exception Syndrome Register
    far_el1:  u64     // 0x118 Fault Address Register
    irq_id:   u32     // 0x120 GICv3 ICC_IAR1_EL1 INTID on IRQ, else 0
    flags:    u32     // 0x124 Entry kind: EL0 | SYNC | IRQ | SERROR
    _pad:     u64     // 0x128 Maintains mandatory 16-byte SP alignment
}
assert TrapFrameArm64.SIZE == 304
assert TrapFrameArm64.SIZE % 16 == 0
```

| Subsystem | `x86_64` Contract | `aarch64` Contract |
| :--- | :--- | :--- |
| **Descriptor / Vector Table** | GDT: `0x00` Null, `0x08` `kcode64`, `0x10` `kdata64`, `0x18` `udata64` (`0x1B`), `0x20` `ucode64` (`0x23`, ordered for `sysretq`), `0x28` 16-byte 64-bit TSS (`rsp0` = `kstack_top`; distinct emergency stacks `IST1 = #DF`, `IST2 = NMI`, `IST3 = #MC`). 256-entry IDT (`0..31` exc, `32..239` IRQs, `240..254` IPIs, `255` spurious). | 2048-byte aligned `VBAR_EL1` (16 × 128 B vectors across Current-EL SP0/SPx and Lower-EL AArch64/AArch32 × Sync/IRQ/FIQ/SError). SP0 and AArch32 vectors unconditionally trap/fault. |
| **Syscall Fast Path** | `IA32_EFER.SCE = 1`; `syscall`/`sysretq` via `IA32_STAR` (`0x13 << 48 \| 0x08 << 32`, with RPL=3 so AMD `sysretq` loads `SS = 0x1B` and `CS = 0x23`), `IA32_LSTAR` = entry stub, `IA32_FMASK` clears `IF\|DF\|TF\|AC\|NT`. Return validates canonical user `rcx` (`RIP`) and `rsp` (faulting/halting the process on non-canonical return rather than trusting `iretq` blindly). | `svc #0` enters Lower-EL Sync (`ESR_EL1.EC == 0x15`); returns via `eret`. |
| **Interrupt Controller** | LAPIC (x2APIC preferred, xAPIC MMIO fallback) + IOAPIC (legacy/ACPI GSIs) + PCIe MSI/MSI-X direct LAPIC vectors. | GICv3 Distributor (`GICD`) + per-CPU Redistributor (`GICR`) + CPU interface (`ICC_*_EL1` via generic sysreg encodings) + ITS (`GITS`) for PCIe MSI/MSI-X LPIs. |
| **Local Timer** | TSC-deadline mode (`IA32_TSC_DEADLINE`) preferred; LAPIC one-shot timer fallback. | ARMv8 Generic Timer: monotonic `CNTVCT_EL0` (`CNTFRQ_EL0`) + per-CPU one-shot EL1 Virtual Timer `CNTV_CVAL_EL0`/`CNTV_CTL_EL0` PPI (same counter domain as `CNTVCT_EL0`, zero offset mismatch). Kernel HAL explicitly enables `CNTKCTL_EL1.EL0VCTEN = 1` (plus `CNTHCTL_EL2` when dropping from EL2) before advertising `SYSPAGE_CLOCK_USERSPACE_SAFE`. |
| **Kernel IPIs** | IDT vectors `240` (`TLB_SHOOTDOWN`), `241` (`RESCHED`), `242` (`PROC_HALT`), `243` (`PANIC_HALT`). | GICv3 SGIs via `ICC_SGI1R_EL1`: `SGI 0` (`TLB_SHOOTDOWN`), `SGI 1` (`RESCHED`), `SGI 2` (`PROC_HALT`), `SGI 3` (`PANIC_HALT`). |

- **No Nested IRQs in v1:** Hardware interrupt gates (`x86_64`) and `PSTATE.DAIF` masking (`aarch64`) keep IRQs masked for the entire top-half ISR (`irq_depth <= 1`). Drivers perform minimal register acknowledgment/ring copy in top-half and defer heavy processing to `cpu.softwork_head` or dedicated kernel threads.

---

## 3. Static Stack Safety & Integer-Only Kernel Core

- **Static `stack_max` Budget:** Each thread owns a 16 KiB mapped kernel stack inside a 64 KiB virtual slot fronted by a 4 KiB unmapped bottom guard page (see `03-memory-and-vmm.md`). Recursion and dynamic stack allocations (`alloca`/VLAs) are forbidden in kernel code; `kyogre check --contracts` (see `08-kyogre-toolchain-and-gaps.md`) computes whole-program static call-graph upper bounds and proves:
  `max(syscall_stack) + max(irq_stack) + 2 * sizeof(TrapFrame) <= 12 KiB`
  leaving `>= 4 KiB` hard reserve and eliminating kernel stack overflow at compile time.

| Stack Component | `x86_64` | `aarch64` | Enforcement |
| :--- | :--- | :--- | :--- |
| Virtual slot / guard / mapped | 64 KiB / 4 KiB / 16 KiB | 64 KiB / 4 KiB / 16 KiB | VMM page tables (`03-memory-and-vmm.md`) |
| `2 * sizeof(TrapFrame)` | 384 B (`2 * 192`) | 608 B (`2 * 304`) | Compile-time `assert` |
| Static call-graph proof ceiling | `<= 12 KiB` total | `<= 12 KiB` total | `kyogre check --contracts` |
| Hard safety reserve | `>= 4 KiB` | `>= 4 KiB` | Compile-time proof + guard `#PF`/abort |

- **Zero Red Zone:** Kyogre `frame` recipes never use SysV `x86_64`'s 128-byte red zone; asynchronous CPL 0 interrupts pushing onto the active kernel `rsp` cannot clobber live locals.
- **Integer-Only Kernel & Eager FPU/SIMD:** All kernel and Layer 1 `std/` code uses strictly integer GP registers, statically enforced by the `no_simd` lint outside `arch/*/fpu.asm`. Syscalls and IRQs perform **zero** FPU/SIMD save/restore. Context switch (`sched_switch_ctx`) eagerly saves/restores vector state into the thread's aligned `FpuState` buffer (`xsave64`/`xrstor64` with `XCR0` on `x86_64`; `q0..q31` + `fpcr`/`fpsr` on `aarch64`), eliminating lazy-FPU `#NM`/`CPACR_EL1` traps and SMP migration races.

---

## 4. Job-Fair Preemptive SMP Scheduler

| Parameter / Rule | Value / Contract |
| :--- | :--- |
| **Target Quantum (`QUANTUM_NS`)** | `4_000_000 ns` (4 ms), armed via tickless one-shot local timer `min(slice_deadline_ns, next_timer_ns)` |
| **Work Stealing (`STEAL_PROBES`)** | Idle CPU probes at most `4` peers from `steal_cursor` (respecting affinity) before `idle_thread` (`hlt` / `wfi`) |
| **Job-Fair Key** | `job_vruntime += delta_ns * BASE_WEIGHT / job.weight` (`BASE_WEIGHT = 100`), subdivided by intra-job thread deficit |
| **Wakeup Lag Cap** | `<= 1 * QUANTUM_NS` for runnable I/O or IPC wakeup queueing latency under non-overloaded affinity-permitted CPUs; all executed time is billed to the owning `Job` |

- **Job-Fairness Invariant (Work-Conserving on SMP):** CPU bandwidth is allocated **by `Job` weight before `Thread` count** (see `01-architecture-and-objects.md`), with entitlement bounded by each `Job`'s runnable parallelism so SMP cores are never left idle unnecessarily. On a single contended CPU, a 1-thread Rotom terminal `Job` and a 32-thread Regigigas render `Job` of equal weight split CPU time 50%/50% rather than suffering 32:1 starvation; on 4 cores, Rotom receives its full 1 core cleanly while Regigigas utilizes the remaining idle capacity without starving Rotom.
- **Context Switch (`sched_switch_ctx`):** Saves callee-saved GPRs + eager FPU/SIMD state, switches `CR3`/`TTBR0_EL1` if `VmSpace` differs (updating `cpu.active_vmspace`), updates `cpu.kstack_top` (`tss.rsp0`), swaps user TLS (`IA32_FS_BASE`/`TPIDR_EL0`), and restores the next thread.
- **Preemption, Pinning & Non-RT Scope:** Non-preemptible kernel critical sections increment `cpu.preempt_count` for strictly bounded durations and reschedule when dropping back to `0` if `cpu.need_resched != 0`. Optional thread CPU affinity masks are intersected with `job.cpu_mask`. Kernel background tasks execute in the reserved system `Job`; Ruby v1 provides **no hard real-time (EDF/RT) guarantees**.

---

## 5. Synchronization Primitives (Kernel & Userspace)

### 5.1 Kernel Internal Primitives
- **`SpinLock`:** Fair 8-byte ticket lock (`next: u32, serving: u32`; MCS lock for high-contention global locks) always paired with `irq_save`/`irq_restore` and `preempt_count` increment. All acquisitions obey a strict global lock-ordering hierarchy to eliminate AB-BA deadlocks:
  `Job` -> `Proc` -> `VmSpace` -> `VmObj` -> `Port` -> `WaitQueue` -> `CpuLocal.runq_lock` -> `PhysAlloc`.
- **`WaitQueue`:** Sleep queue protected by an internal `SpinLock`; waiters publish `THREAD_BLOCKED` and enqueue while holding `WaitQueue.lock`, acquire the `sched_switch_ctx` handoff (preventing wake-before-switch loss by pinning the context switch until `prev` is off CPU), and release `WaitQueue.lock` inside the switch handoff.
- **`SeqLock`:** Single-writer, lock-free multi-reader sequence counter (odd = write active, even = consistent snapshot) used to update `RubySysPage` clocks (see `05-syscall-abi-ports-and-ipc.md`).

### 5.2 Userspace Futex (`futex_wait` / `futex_wake`)
Uncontended locks stay 100% in userspace atomics; contended paths invoke `futex_wait(addr, expected, deadline_ns)` and `futex_wake(addr, max_count)` (see `05-syscall-abi-ports-and-ipc.md`).
- **Cross-Process Key Invariant:** Futex hash buckets key on `(vmobj_id: u64, byte_offset: u64)` resolved via the caller's `VmSpace` (see `03-memory-and-vmm.md`), **never** virtual address—so processes mapping the same `VmObj` at different VAs synchronize accurately. During resolution, `futex_wait` retains a `VmObj` reference and snapshots `vmspace.map_gen`.
- **Alignment & Atomic Compare-and-Park:** `addr` MUST satisfy `(addr & 3) == 0` (`ERR_INVAL` otherwise). Under the bucket spinlock (ordered below `VmSpace` per the lock hierarchy, or revalidating `vmspace.map_gen` under the bucket lock before parking), the kernel atomically re-checks `vmspace.map_gen` and performs a fault-safe 32-bit load verifying `*addr == expected` before publishing the waiter (returning `ERR_AGAIN` on value mismatch, or retrying/faulting if `vmspace.map_gen` changed—zero lost wakeups and zero unmap/park race).
- **Spurious Wakes & Unmap Behavior:** Callers MUST re-check predicates in a loop (spurious wakes are legal; `deadline_ns == 0` waits indefinitely, else returns `ERR_TIMED_OUT`). Each waiter is tagged with both `(vmobj_id, byte_offset)` and `vmspace_id`, so `vm_unmap` (or backing `VmObj` revocation) wakes every waiter on that mapping with `ERR_FAULT` with zero race window.

---

## 6. Zero POSIX Signals — Explicit Faults, Exit Records & Cancellation

Ruby eliminates POSIX signals entirely (no async user handlers, `sigaltstack`, or `EINTR`/`SA_RESTART` corruption).

- **Valid VM Faults:** Committed-but-unpopulated demand pages (see `03-memory-and-vmm.md`; COW is forbidden in v1) are resolved silently in-kernel and resume transparently.
- **Unhandled Execution Faults:** Any fatal user fault immediately **halts all threads** of the faulting `Proc` via `PROC_HALT` IPIs (preventing sibling threads from mutating a corrupted heap), releases non-DMA resources, and atomically latches an immutable 64-byte `FaultRecord` on `Proc` (first fatal fault wins):

```kyogre
struct FaultRecord align 8 {
    reason:       u32   // 0x00  Arch-neutral fault/exit reason (table below)
    exit_status:  i32   // 0x04  Normal proc_exit code or negative fault summary
    thread_id:    u64   // 0x08  Faulting or exiting Thread object ID
    pc:           u64   // 0x10  Faulting instruction pointer (RIP / ELR_EL1)
    fault_addr:   u64   // 0x18  Faulting virtual address (CR2 / FAR_EL1, else 0)
    arch_code:    u64   // 0x20  x86_64: (vector << 32) | err_code; aarch64: ESR_EL1
    timestamp_ns: u64   // 0x28  Monotonic kernel timestamp when latched
    sp:           u64   // 0x30  User stack pointer at fault (RSP / SP_EL0)
    _reserved:    u64   // 0x38  Zero-initialized pad to 1 cache line
}
assert FaultRecord.SIZE == 64
```

| `reason` | Name | `x86_64` Cause | `aarch64` Cause |
| :--- | :--- | :--- | :--- |
| `0` | `FAULT_NONE` | Clean `proc_exit` | Clean `proc_exit` |
| `1` | `FAULT_PAGE_UNMAPPED` | `#PF` non-present outside VMA | Data/Insn Abort (Translation fault) |
| `2` | `FAULT_PAGE_PERM` | `#PF` W^X / write-protect violation | Data/Insn Abort (Permission fault) |
| `3` | `FAULT_GUARD_PAGE` | `#PF` on stack guard page | Data Abort on stack guard page |
| `4` | `FAULT_ILLEGAL_INSN` | `#UD` | Unknown / illegal `ESR_EL1.EC` |
| `5` | `FAULT_ARITH` | `#DE` / `#OF` / `#XF` | Trapped FP exception (`ESR_EL1.EC == 0x2C`; integer divide-by-zero does not trap in hardware) |
| `6` | `FAULT_ALIGN` | `#AC` | PC/SP alignment (`EC == 0x22/0x26`) or Data Abort alignment fault (`DFSC == 0x21`) |
| `7` | `FAULT_GENERAL` | `#GP` / `#SS` / `#BR` | Unhandled synchronous abort / SError |
| `8` | `FAULT_KILLED` | `proc_kill` / `job_kill` | `proc_kill` / `job_kill` |
| `9` | `FAULT_PAGE_UNCOMMITTED` | `#PF` on `vm_reserve`-only uncommitted VA (`03-memory-and-vmm.md`) | Data/Insn Abort on `vm_reserve`-only uncommitted VA (`03-memory-and-vmm.md`) |

- **Non-Destructive Observation:** Waiting on a `Proc` handle via `Port` readiness (see `01-architecture-and-objects.md`, `05-syscall-abi-ports-and-ipc.md`) observes the latched `FaultRecord` without destructively reaping it; all authorized observers read the identical record until the last `Proc` handle closes.
- **Cancellation & Forced Termination:** Cooperative cancellation (including `Ctrl-C`) is an explicit typed message on a control `ChannelEnd` from the terminal/session manager to the foreground workload. Forced termination (`proc_kill` / `job_kill`) requires `RIGHT_KILL`, latches `FAULT_KILLED`, stops all target threads immediately via `PROC_HALT` IPIs, and returns without blocking the caller on wedged DMA teardown (asynchronous kernel teardown quiesces IOMMU/DMA safely per `03-memory-and-vmm.md`).
