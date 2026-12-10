# 03 — Memory Model, Virtual Layout & Zero-Overcommit VMM

> **Core Promise:** Ruby exposes one identical 48-bit canonical virtual address layout across `x86_64` and `aarch64`, enforces hard zero-overcommit admission so committed anonymous memory never faults with OOM on first touch, isolates hardware DMA with quarantine-safe pinning, and bans `RWX` pages kernel- and user-wide.

---

## 1. Shared 48-Bit Canonical Virtual Address Map (`x86_64` & `aarch64`)

Both architectures run an identical 4-level, 48-bit paging geometry with a `4 KiB` base granule (`PAGE_SIZE = 4096`, `PAGE_SHIFT = 12`). All VMM structures, syscall contracts, and `RubySysPage` fields parameterize `PAGE_SIZE` and `PAGE_SHIFT` so future `16 KiB` / `64 KiB` AArch64 granules require zero ABI changes.

- **`x86_64`**: 4-level PML4 (`L4 -> L3 -> L2 -> L1`), 512 × 8 B entries per table, sign-extended bit 47 canonical form.
- **`aarch64`**: `TCR_EL1.T0SZ = 16`, `TCR_EL1.T1SZ = 16`, `TG0 = 4 KiB`, `TG1 = 4 KiB`; `TTBR0_EL1` maps user space (capped at `0x0000_7FFF_FFFF_FFFF` for parity with `x86_64`) and `TTBR1_EL1` maps the high-half kernel (`0xFFFF_8000_0000_0000`..`0xFFFF_FFFF_FFFF_FFFF`).

| Virtual Address Range | Size | Region | Permissions & Attributes |
|---|---|---|---|
| `0x0000_0000_0000_0000` .. `0x0000_0000_0000_FFFF` | 64 KiB | Null Guard | Unmapped (traps null + struct-offset derefs) |
| `0x0000_0000_0001_0000` .. `0x0000_7FFF_FFFE_FFFF` | ~128 TiB | User Space (`VmSpace`) | Per-VMA (`R`, `RW`, or sealed `RX`; never `RWX`) |
| `0x0000_7FFF_FFFF_0000` .. `0x0000_7FFF_FFFF_FFFF` | 64 KiB | `RubySysPage` | User `RO`, `NX`, `Normal-WB` (clock, `PAGE_SIZE`, topology) |
| `0xFFFF_8000_0000_0000` .. `0xFFFF_87FF_FFFF_FFFF` | 8 TiB | Low Kernel Guard | Unmapped (HHDM underflow & boundary guard) |
| `0xFFFF_8800_0000_0000` .. `0xFFFF_C7FF_FFFF_FFFF` | 64 TiB | **HHDM (Direct-Mappable RAM Only — NEVER MMIO)** | Kernel `RW`, `NX`, `Global`, `Normal-WB`, `1 GiB`/`2 MiB` pages (split to `4 KiB` `RO`/`Normal-NC` on seal or non-coherent DMA) |
| `0xFFFF_C800_0000_0000` .. `0xFFFF_CFFF_FFFF_FFFF` | 8 TiB | MMIO / Device Window | Kernel `RW`, `NX`, `Device-nGnRnE`/`UC` (regs) or `Normal-NC`/`WC` (FB) |
| `0xFFFF_D000_0000_0000` .. `0xFFFF_D7FF_FFFF_FFFF` | 8 TiB | `PageFrame[]` Sparse Array | Kernel `RW`, `NX`, `Normal-WB` (indexed by `PA >> 12`, covers 1 PiB PA) |
| `0xFFFF_D800_0000_0000` .. `0xFFFF_EFFF_FFFF_FFFF` | 24 TiB | `vmalloc` / Kernel Dynamic | Kernel `RW`, `NX`, `Normal-WB` (non-contiguous slabs & buffers) |
| `0xFFFF_F000_0000_0000` .. `0xFFFF_F7FF_FFFF_FFFF` | 8 TiB | Per-CPU & Guarded Kernel Stacks | 64 KiB slot = 4 KiB unmapped low guard + 16 KiB stack + 44 KiB unmapped high guard |
| `0xFFFF_F800_0000_0000` .. `0xFFFF_FFFF_7FFF_FFFF` | ~8 TiB | High Kernel Guard | Unmapped reserved gap |
| `0xFFFF_FFFF_8000_0000` .. `0xFFFF_FFFF_FFFF_FFFF` | 2 GiB | Kernel Image (`-2 GiB`) | Strict W^X: `.text` `RX`, `.rodata` `R NX`, `.data`/`.bss` `RW NX` |

### Architectural Invariants

1. **Why `-2 GiB` works cleanly on both architectures:** On `x86_64`, the kernel code model (`mcmodel=kernel`) places all symbols in `[-2 GiB, 0)`, allowing single-instruction `±2 GiB` RIP-relative addressing and 32-bit sign-extended immediates without GOT/PLT overhead. On `aarch64`, `adrp` + `add`/`ldr` reaches `±4 GiB` PC-relative, covering the entire 2 GiB kernel image in two instructions with zero literal-pool indirection (see `08-kyogre-toolchain-and-gaps.md`).
2. **HHDM Direct-Mappable RAM vs PMM-Allocatable RAM & `64 TiB` Cap (NEVER MMIO):**
   - HHDM (`0xFFFF_8800_0000_0000`, `64 TiB`) maps **direct-mappable normal RAM** (`USABLE`, `BOOT_RECLAIM`, `ACPI_RECLAIM`, `KERNEL_IMAGE`, strictly `PA < 64 TiB` with overflow-checked `[base, end)` bounds) — **NEVER** `MMIO`, `RESERVED`, `ACPI_NVS`, or `FRAMEBUFFER`. Any physical RAM at `PA >= 64 TiB` is withheld during boot map normalization (`02-boot-and-platform.md`) so `hhdm_base + PA` can never overflow into the MMIO window (`0xFFFF_C800_0000_0000`).
   - **PMM-allocatable RAM** is a strict subset: only `USABLE` enters PMM free lists at bootstrap, `BOOT_RECLAIM` and `ACPI_RECLAIM` are released into PMM only after their respective reclaim gates complete (`02-boot-and-platform.md`), and `KERNEL_IMAGE` is permanently excluded from PMM.
   - **Why HHDM MUST NEVER map MMIO:** On ARMv8, concurrent virtual aliases to the same physical address with mismatched memory types (`Normal-WB` in HHDM vs `Device-nGnRnE` in MMIO) invoke CONSTRAINED UNPREDICTABLE behavior and silent bus corruption. Even without aliases, `Normal-WB` permits speculative reads, prefetching, and write merging against read-sensitive device registers (FIFOs, clear-on-read IRQ status). Every hole, `RESERVED`, `ACPI_NVS`, `FRAMEBUFFER`, and PCIe BAR remains unmapped in HHDM and is mapped exclusively via `0xFFFF_C800_0000_0000`.
3. **Top-level kernel table synchronization:**
   - **`x86_64`**: A single `CR3` holds user (`PML4[0..255]`) and kernel (`PML4[256..511]`). During boot, Ruby pre-allocates and pins every kernel L3 PDPT root for all active upper-half slots (`256..511`) and copies those immutable entries into every new `VmSpace`. Because dynamic kernel mappings only mutate tables below L3, cross-process PML4 sync races and lazy kernel-PML4 faults are structurally impossible.
   - **`aarch64`**: Hardware separates `TTBR0_EL1` (per-`VmSpace`, tagged with hardware-detected `8`-bit or `16`-bit ASID per `ID_AA64MMFR0_EL1.ASIDBits`, with `TCR_EL1.AS` / `TCR_EL1.A1` programmed consistently) from `TTBR1_EL1` (single shared kernel tree). Context switches write only `TTBR0_EL1` (`04-arch-hal-traps-and-scheduling.md`) without touching kernel translations or flushing global TLB entries.

### Memory-Attribute Parity (`MAIR_EL1` vs `x86_64` `PAT`)

| Logical Class | Use Cases | `aarch64` `MAIR_EL1` | `x86_64` `PAT` Entry |
|---|---|---|---|
| `MEM_ATTR_WB` (`0`) | RAM, HHDM, kernel image, user anon | `Attr0 = 0xFF` (Inner/Outer WB-RWA) | `PAT0 = 0x06` (`WB`: `PWT=0, PCD=0, PAT=0`) |
| `MEM_ATTR_WC` (`1`) | Framebuffers, WC BARs, non-coherent DMA | `Attr1 = 0x44` (`Normal-NC`, Inner/Outer NC) | `PAT1 = 0x01` (`WC`: `PWT=1, PCD=0, PAT=0`) |
| `MEM_ATTR_UC` (`2`) | MMIO control/status registers | `Attr2 = 0x00` (`Device-nGnRnE`) | `PAT2 = 0x00` (`UC`: `PWT=0, PCD=1, PAT=0`) |

- **Mandatory `IA32_PAT` Bring-Up Programming:** On `x86_64`, the BSP and **every** AP explicitly program MSR `IA32_PAT` (`0x277`) at bring-up (`PAT0 = 0x06`, `PAT1 = 0x01`, `PAT2 = 0x00`) rather than relying on x86 power-on reset defaults (where `PAT1` defaults to `WT = 0x04` and `PAT2` defaults to `UC- = 0x07`). On `aarch64`, the BSP and every AP program identical `MAIR_EL1` encodings before enabling the MMU.

---

## 2. Zero-Overcommit Contract

> **Mathematical Invariant:** *After a successful anonymous-memory commit, first touch of any byte in the committed range cannot fail for ordinary lack of RAM.*

Every committing operation must atomically pass **both** admission gates before returning `OK`:

1. **Job Quota Gate (`01-architecture-and-objects.md`):** `job.mem_committed + delta_backing + delta_meta <= job.mem_limit`, else return `ERR_QUOTA`.
2. **Global Physical Pool Gate:** `pmm.admissible_free >= delta_backing + delta_meta`, else return `ERR_OOM`.

- **Metadata surcharge (`delta_meta`):** Admission charges worst-case page-table pages (`L1`/`L2`/`L3` required for the VA span) and VMA tracking nodes alongside data pages, preventing page-table allocation faults during first touch.
- **Kernel Recovery Reserve:** A dedicated physical reserve (`PMM_KERNEL_RESERVE = clamp(1% of RAM, 16 MiB, 128 MiB)`) is permanently excluded from `pmm.admissible_free`. Even at 100% user memory saturation, kernel trap paths, TLB shootdowns, and teardown never starve.

### Edge-Case Behavior Matrix

| Case | Contract & Semantics |
|---|---|
| **Sparse regions** | `vm_reserve` claims VA range only (charges bounded VMA metadata to `Job`, zero physical backing). `vm_commit` passes dual-gate admission and binds backing. Touching uncommitted reserved pages raises a deterministic user fault (`FAULT_PAGE_UNCOMMITTED`, `reason = 9` in `04-arch-hal-traps-and-scheduling.md`) — never a surprise demand allocation. |
| **Guarded stacks & slabs (`VM_GUARD_BOTH`)** | A single `vm_map` (or `vm_reserve` + `vm_commit`) call atomically installs the VA reservation, inaccessible leading guard, committed usable range, and inaccessible trailing guard (eliminating `regigigas`'s 3-syscall `mmap` + 2×`mprotect` slab setup). User stacks in v1 are fixed-size committed allocations with no implicit stack-growth faults. |
| **Shared pages** | Backing physical pages of a `VmObj` are charged **once** to the owning `Job`. Each mapping `VmSpace` is charged only for its own page-table and mapping metadata. Shared RO zero-page deduplication is allowed only when writable commit has already admitted full physical backing so write faults cannot fail with `ERR_OOM`. |
| **Copy-on-write (COW)** | **Forbidden in v1.** Ruby has no `fork()` and no writable COW snapshots, eliminating latent write-fault OOM amplification. |
| **Huge pages** | `VM_HUGE_HINT` requests best-effort `2 MiB`/`1 GiB` contiguous backing with silent `PAGE_SIZE` fallback at admission. `VM_HUGE_REQUIRE` must acquire contiguous huge-page backing synchronously at admission or fail immediately with `ERR_OOM`. |
| **File mappings** | Immutable file-backed `VmObj` views in v1 (pins the file version; mutations use explicit write/staging APIs). Backing storage I/O failure returns `ERR_IO`, strictly distinct from `ERR_OOM`. |
| **Alias-Safe Strict W^X (Immutable-After-Seal)** | Permission state and memory attributes are enforced **per physical `PageFrame`** under `VmObj`/frame synchronization. `vmobj_seal_exec(vmo)` acquires `VmObj` + frame locks, verifies zero writable user mappings across **all** `VmSpace`s and zero active DMA write leases, **splits/downgrades the HHDM alias of every backing frame to kernel `RO` (removing the writable kernel alias)**, completes required global TLB shootdowns, executes ARMv8 I-cache synchronization (`dc cvau` + `dsb ish` + `ic ivau` + `dsb ish` + `isb`), marks every frame `PF_F_EXEC_SEALED`, and irreversibly sets `VMO_F_EXEC_SEALED` so **no future writable mapping or DMA write lease can ever be created**. Only sealed `VmObj`s may be mapped with `VM_PROT_EXEC`. Policy is **immutable-after-seal**: zero `RWX` pages anywhere and zero mutable-to-exec-to-mutable JIT transitions in v1. |

---

## 3. `VmObj`, `VmSpace`, and `DmaBuf` Contracts

A `VmObj` owns physical backing (anonymous RAM, immutable file cache, or privileged MMIO window) and is billed to one owning `Job`. A `VmSpace` is a process's hardware address-space root (`CR3` / `TTBR0_EL1`) plus its interval tree of `VmaNode`s referencing `VmObj` slices.

```kyogre
// Protection bits (VmMapFlags.prot)
const VM_PROT_READ       = 0x01
const VM_PROT_WRITE      = 0x02
const VM_PROT_EXEC       = 0x04

// Mapping & admission flags (VmMapFlags.flags)
const VM_FIXED         = 0x0001  // map at exact VA hint (fail if occupied)
const VM_RESERVE_ONLY  = 0x0002  // VA reservation without backing commit
const VM_GUARD_LOW     = 0x0004  // unmapped guard pages below usable range
const VM_GUARD_HIGH    = 0x0008  // unmapped guard pages above usable range
const VM_GUARD_BOTH    = 0x000C  // atomic low + high guard (VM_GUARD_LOW | VM_GUARD_HIGH)
const VM_HUGE_HINT     = 0x0010  // prefer 2 MiB/1 GiB backing; fallback to PAGE_SIZE
const VM_HUGE_REQUIRE  = 0x0020  // require contiguous huge backing or return ERR_OOM
const VM_SHARED        = 0x0040  // share VmObj backing across VmSpaces
const VM_POPULATE      = 0x0080  // pre-populate PTEs before syscall return

struct VmMapFlags {
    prot:        u32,   // +0x00  VM_PROT_* (W|X rejected; EXEC requires VMO_F_EXEC_SEALED)
    flags:       u32,   // +0x04  VM_* mapping & admission flags
    guard_pages: u32,   // +0x08  pages per guard end when VM_GUARD_* set (0 -> default 1)
    align_shift: u8,    // +0x0C  log2 VA alignment (0 -> PAGE_SHIFT; range 12..30)
    mem_attr:    u8,    // +0x0D  MEM_ATTR_* (non-WB requires device/MMIO right)
    _pad:        u8[2], // +0x0E  must be zero
}
assert VmMapFlags.SIZE == 16

const VMO_KIND_ANON      = 1
const VMO_KIND_FILE_RO   = 2
const VMO_KIND_MMIO      = 3

const VMO_F_EXEC_SEALED  = 0x0001  // alias-free immutable; eligible for VM_PROT_EXEC
const VMO_F_DMA_ELIGIBLE = 0x0002  // physically pinnable for DmaBuf leases
const VMO_F_CONTIGUOUS   = 0x0004  // physically contiguous backing
const VMO_F_QUARANTINED  = 0x0008  // contains unquiesceable DMA pages (permanently locked)

struct VmObjInfo {
    obj_id:          u64, // +0x00  unique kernel object ID
    size_bytes:      u64, // +0x08  logical object length (PAGE_SIZE aligned)
    committed_bytes: u64, // +0x10  admitted physical backing bytes charged to owner_job_id
    pinned_bytes:    u64, // +0x18  bytes currently pinned by active DmaBuf leases
    owner_job_id:    u64, // +0x20  Job charged for physical backing
    kind:            u16, // +0x28  VMO_KIND_*
    flags:           u16, // +0x2A  VMO_F_*
    map_count:       u32, // +0x2C  active VmSpace mappings across all processes
}
assert VmObjInfo.SIZE == 48

const DMA_TO_DEVICE      = 1  // CPU wrote -> device reads
const DMA_FROM_DEVICE    = 2  // device writes -> CPU reads
const DMA_BIDIR          = 3  // bidirectional CPU <-> device transfer

// Explicit ownership-transition phase (OR'd with DMA_* direction in dmabuf_sync)
const DMA_PREPARE_DEVICE = 0x0100 // ownership CPU -> device (hand buffer to hardware)
const DMA_FINISH_DEVICE  = 0x0200 // ownership device -> CPU (reclaim buffer for CPU)

const DMA_F_COHERENT     = 0x0001  // hardware-coherent bus (sync degrades to barrier)
const DMA_F_IOMMU_MAPPED = 0x0002  // iova_base translated via IOMMU/SMMU/GPUVM
const DMA_F_QUIESCING    = 0x0004  // teardown awaiting device quiescence + TLB flush
const DMA_F_QUARANTINED  = 0x0008  // device failed reset; backing pages permanently leaked

struct DmaBufDesc {
    lease_id:    u64, // +0x00  unique DmaBuf lease ID
    vmo_id:      u64, // +0x08  backing VmObj ID (must carry VMO_F_DMA_ELIGIBLE)
    vmo_offset:  u64, // +0x10  byte offset within VmObj (PAGE_SIZE aligned)
    length:      u64, // +0x18  pinned byte length (PAGE_SIZE aligned)
    iova_base:   u64, // +0x20  device-visible IOVA (or PA when identity-mapped)
    dev_sess_id: u32, // +0x28  owning device-session handle ID
    dir:         u16, // +0x2C  DMA_TO_DEVICE | DMA_FROM_DEVICE | DMA_BIDIR
    flags:       u16, // +0x2E  DMA_F_*
}
assert DmaBufDesc.SIZE == 48

const PF_STATE_FREE        = 0
const PF_STATE_ALLOC_KERN  = 1
const PF_STATE_ALLOC_SLAB  = 2
const PF_STATE_VMO_BACKING = 3
const PF_STATE_PTABLE      = 4
const PF_STATE_QUARANTINED = 5  // unquiesceable DMA; never returned to PMM

// Per-frame flags (PageFrame.flags)
const PF_F_ZEROED          = 1 << 0  // frame contents verified zeroed
const PF_F_HUGE_HEAD       = 1 << 1  // head frame of a compound 2 MiB / 1 GiB block
const PF_F_KERN_RESERVE    = 1 << 2  // allocated from PMM_KERNEL_RESERVE
const PF_F_QUARANTINED     = 1 << 3  // permanently quarantined (unquiesceable DMA)
const PF_F_IN_MAG          = 1 << 4  // frame resides in per-CPU magazine cpu_mag (0..255)
const PF_F_EXEC_SEALED     = 1 << 5  // immutable exec-sealed frame; HHDM alias downgraded to RO
const PF_F_ATTR_NC         = 1 << 6  // non-coherent Normal-NC / WC frame; HHDM alias NC or unmapped

struct PageFrame {
    link_next_or_owner: u64, // +0x00  FREE: next PageFrame*; ALLOC: VmObj*/Slab*/VmSpace*
    link_prev_or_meta:  u64, // +0x08  FREE: prev PageFrame*; VMO: byte offset; SLAB: freelist
    ref_count:          u32, // +0x10  atomic mapping + kernel reference count
    pin_count:          u32, // +0x14  atomic DMA/I/O pin count (reclaim forbidden while > 0)
    state:              u8,  // +0x18  PF_STATE_*
    order:              u8,  // +0x19  buddy order 0..10 (2^order pages)
    numa_node:          u8,  // +0x1A  NUMA domain ID (0 on UMA)
    cpu_mag:            u8,  // +0x1B  logical CPU 0..255 (MAX_CPUS = 256); valid iff PF_F_IN_MAG set
    flags:              u32, // +0x1C  PF_F_* per-frame state, W^X seal, and attribute bits
}
assert PageFrame.SIZE == 32  // exactly 2 PageFrame descriptors per 64 B cache line
```

### `DmaBuf` Safety, Alias Coherency & Quarantine Rules

1. **Device-session lease & pinned budget:** A `DmaBuf` is a device-session-bound lease over an eligible `VmObj` range (`VMO_F_DMA_ELIGIBLE`). Pinning is billed against a separate `job.dma_pinned_limit` (`ERR_QUOTA` on exhaustion) so unprivileged jobs cannot exhaust physical memory with non-movable DMA pins. Any `VmObj` with `VMO_F_EXEC_SEALED` rejects writable DMA leases (`DMA_FROM_DEVICE` / `DMA_BIDIR`) with `ERR_ACCESS`.
2. **Per-frame cache-attribute alias safety (Non-Coherent DMA):** Before exposing backing frames for non-coherent `MEM_ATTR_WC` / `Normal-NC` DMA use, the kernel acquires the `VmObj` and `PageFrame` locks, splits/downgrades every backing frame's HHDM alias to matching `Normal-NC` (or unmaps the HHDM alias entirely), sets `PF_F_ATTR_NC`, and completes an all-online-CPU global TLB shootdown before device use — eliminating `Normal-WB` vs `Normal-NC` attribute aliasing on ARMv8. When a sealed (`PF_F_EXEC_SEALED`) or non-coherent (`PF_F_ATTR_NC`) frame is finally freed (`ref_count == 0` and `pin_count == 0`), the kernel restores its HHDM alias to `Normal-WB` `RW` with a global TLB shootdown before returning it to the PMM.
3. **Explicit CPU ↔ Device cache coherency (`dmabuf_sync`):** Drivers and userspace device sessions invoke `dmabuf_sync(dmabuf, offset, len, dir_and_phase)`, specifying **both** the explicit ownership-transition phase (`DMA_PREPARE_DEVICE` [CPU→device] or `DMA_FINISH_DEVICE` [device→CPU]) and direction (`DMA_TO_DEVICE`, `DMA_FROM_DEVICE`, or `DMA_BIDIR`):
   - On non-coherent ARM64 SoCs: `DMA_PREPARE_DEVICE | DMA_TO_DEVICE` cleans D-cache to PoC (`dc cvac` + `dsb sy`); `DMA_PREPARE_DEVICE | (DMA_FROM_DEVICE | DMA_BIDIR)` cleans and invalidates (`dc civac` + `dsb sy`) so dirty cache lines cannot evict over in-flight DMA writes; `DMA_FINISH_DEVICE | (DMA_FROM_DEVICE | DMA_BIDIR)` invalidates (`dc ivac` + `dsb sy`) to discard speculative CPU prefetches before CPU reads (`DMA_FINISH_DEVICE | DMA_TO_DEVICE` degrades to an ordering barrier). On hardware-coherent buses (`DMA_F_COHERENT`), `dmabuf_sync` collapses to an ordering barrier.
   - **Cache-line alignment discipline:** Non-coherent DMA sub-ranges (`offset` and `len`) MUST be `64 B` cache-line-aligned (the largest architectural cache-line granule), or the kernel routes the transfer through an internal `64 B`-aligned bounce buffer on non-coherent ARM64 so invalidating a dirty partial line can never corrupt adjacent CPU data.
4. **Death is not a DMA fence:** Killing a process, destroying a `VmSpace`, or closing a `VmObj` handle **never** frees pages with `pin_count > 0`. Backing frames stay pinned until (a) the device session quiesces the DMA engine or completes hardware FLR/reset **and** (b) IOMMU/SMMU/GPUVM TLB invalidation finishes synchronously. If a wedged device fails reset, the kernel transitions every pinned frame to `PF_STATE_QUARANTINED` (and sets `PF_F_QUARANTINED` — permanent leak, never reallocated), flags `VMO_F_QUARANTINED` / `DMA_F_QUARANTINED`, and offlines the offending device.

---

## 4. Kernel Allocators (PMM, Slab, Arena)

- **Physical Memory Manager (PMM):** Order `0..10` binary buddy allocator (`4 KiB` .. `4 MiB`; order `9` directly serves `2 MiB` huge pages) backed by the sparse `PageFrame[]` array at `0xFFFF_D000_0000_0000`. Each CPU owns a lock-free order-0 **page magazine** (capacity 128 pages, batch refill/drain of 32 pages against the buddy lock) to eliminate cross-CPU contention on hot page-table, commit, and slab-refill paths.
- **Kernel Heap (`std/slab.asm` & `std/arena.asm`):** Rather than duplicating heap allocators, Ruby directly links Kyogre's freestanding `std/slab.asm` (per-CPU cache-line-aligned fixed pools for `16 B..2048 B` and dedicated caches for `VmObj`, `VmaNode`, `DmaBuf`, and `Thread`) and `std/arena.asm` (monotonic boot, ACPI/DTB parse, and bounded per-CPU scratch arenas), backed by PMM frames accessed directly through HHDM (`08-kyogre-toolchain-and-gaps.md`). Only allocations exceeding a single contiguous buddy block or requiring guard pages use `vmalloc` (`0xFFFF_D800_0000_0000`).

---

## 5. Hardware Isolation & Safe User Memory Access

### Active Hardware Defenses (Required from `M1`)

- **`x86_64`**: `CR4.SMEP = 1`, `CR4.SMAP = 1`, `EFER.NXE = 1`, `CR0.WP = 1`. `IA32_FMASK` clears `RFLAGS.AC` (and `DF`) on `SYSCALL`, while IDT and emergency entry stubs explicitly execute `cld` + `clac` after saving the interrupted `RFLAGS` (`04-arch-hal-traps-and-scheduling.md`) so hardware interrupts or exceptions arriving inside the `stac`/`clac` copy window cannot leak `AC = 1` or `DF = 1` into kernel code.
- **`aarch64`**: `PXN = 1` on all user and writable kernel PTEs, `UXN = 1` on all kernel and non-exec user PTEs, and `PSTATE.PAN = 1` (`SCTLR_EL1.SPAN = 0` enforces `PAN=1` on every exception entry).

### Audited User Copy & Static `ExFixupTable[]`

Kernel code never dereferences user pointers directly. Every user read/write enters `copy_from_user` / `copy_to_user`, which first validates the half-open range `[uaddr, uaddr + len)` against user bounds (`[0x0000_0000_0001_0000, 0x0000_7FFF_FFFF_0000)` for writes; up to `0x0000_7FFF_FFFF_FFFF` for reads):

- **`x86_64`**: Minimal `stac` / `clac` bracket wrapping only the faulting load/store loop.
- **`aarch64`**: Unprivileged `ldtr` / `sttr` instructions perform EL0-checked accesses while `PSTATE.PAN` stays asserted continuously.

Because Kyogre forbids magic linker sections (`08-kyogre-toolchain-and-gaps.md`), every potentially faulting user-copy instruction PC is registered in an explicit, sorted static table in `.rodata` (`ExFixupTable[]` with `EX_FIXUP_COUNT`). On a kernel-mode page fault (`04-arch-hal-traps-and-scheduling.md`), the trap handler binary-searches `ExFixupTable[]`, redirects `RIP`/`ELR_EL1` to `fixup_pc` (clearing `RFLAGS.AC` on `x86_64`), and returns `ERR_FAULT` cleanly without panicking.

```kyogre
struct ExFixupEntry {
    fault_pc: u64, // +0x00  exact PC of audited user-access instruction (sorted ascending)
    fixup_pc: u64, // +0x08  recovery PC returning ERR_FAULT (clears AC on x86_64)
}
assert ExFixupEntry.SIZE == 16
```

### TLB Shootdown Protocol

- **`x86_64` PCID Generation & Stale-Retention Safety:** Every `VmSpace` maintains a monotonic `vmspace.tlb_gen: u64`, and each CPU tracks its retained PCID cache (`pcid_vmspace[slot]`, `pcid_gen[slot]`). Every user-space shootdown increments `vmspace.tlb_gen` and sends a `VEC_TLB_SHOOTDOWN` IPI to CPUs currently executing `vmspace` (synchronously awaiting every target's `ack` before PMM frame reuse). Any CPU later switching back to a retained PCID compares `pcid_gen[slot] != vmspace.tlb_gen` and flushes that PCID (`invpcid` single-context or `CR3` reload with bit 63 clear) before entering user mode, guaranteeing stale cached PCID translations on non-active CPUs can never survive.
- **`aarch64` Detected ASID Width:** At boot, Ruby reads `ID_AA64MMFR0_EL1.ASIDBits` (`0b0000` → `8`-bit, `0b0010` → `16`-bit), programs `TCR_EL1.AS` (`0` for 8-bit, `1` for 16-bit) and `TCR_EL1.A1 = 0` (`TTBR0_EL1` carries the ASID) identically on BSP and every AP, and sizes the ASID allocator and generation rollover strictly against the detected width (never assuming 16-bit unconditionally).

| Operation | `x86_64` (12-bit PCID + `tlb_gen` + IPI) | `aarch64` (Detected 8/16-bit ASID + Broadcast `tlbi`) |
|---|---|---|
| **Small user unmap / prot downgrade** (`<= 32` pages) | Increment `vmspace.tlb_gen`; local `invlpg` per page + `VEC_TLB_SHOOTDOWN` IPI to CPUs currently running `vmspace`; await `ack` before PMM free (non-active CPUs catch up on switch via `pcid_gen != vmspace.tlb_gen`) | `dsb ishst` -> loop `tlbi vae1is, xN` (or `vale1is`) -> `dsb ish` -> `isb` (zero software IPIs) |
| **Large user unmap / `VmSpace` teardown** (`> 32` pages) | Increment `vmspace.tlb_gen`; `invpcid` single-context (or `CR3` flush) + targeted IPI to CPUs running `vmspace`; await `ack` (non-active CPUs flush on next switch) | `dsb ishst` -> `tlbi aside1is, xN` -> `dsb ish` -> `isb` |
| **Shared global kernel mapping** (`HHDM` alias split/downgrade, `vmalloc`) | Broadcast `VEC_TLB_SHOOTDOWN` IPI to **all online CPUs** executing global invalidation (`invpcid` type 2 all-contexts including globals, or `CR4.PGE` toggle); synchronously await **every** online CPU's `ack` before frame reuse or attribute/permission transition | `dsb ishst` -> `tlbi vaae1is` (or `tlbi vmalle1is`) -> `dsb ish` -> `isb` |
| **PCID / ASID generation rollover** | Global `invpcid` type 2 (all contexts) + broadcast IPI barrier to all online CPUs | Single coordinated `tlbi vmalle1is` -> `dsb ish` -> `isb` against detected 8-bit or 16-bit ASID ceiling |
