# 11 — EXE (Ruby Executable) Binary Format Specification (v1)

> **Core Contract:** **EXE** (`.exe`, built via `kyogre --emit gex` with the `GEX1` wire envelope) is Ruby's simplified, general-purpose executable wrapper for both the higher-half kernel image and userspace binaries across `x86_64` and `aarch64` (with forward support for `riscv64`). It provides everything a modern general-purpose OS needs—strict W^X, zero-copy `VmObj` mapping, ASLR/PIE, `RELRO`, TLS, CPU feature gating, code signing, compact unwinding, debug provenance, and optional userspace libraries—with **bounded irreducible core complexity** (`<= 448 B` stack-only header/tables, `O(N)` validation, `0` heap allocation) and **bounded optional extensions**.

> **Shared Submodule:** The authoritative `EXE1` format specification, Layer-0 wire structs (`abi/exe.asm`), and freestanding validator/signer/loader (`exe.asm`, `signer.asm`, `loader.asm`) now live in [`sharkkhq/exe`](https://github.com/sharkkhq/exe), mounted as a git submodule at `exe/` in both Sapphire and Ruby (`exe/docs/exe-v1-format.md`).

---

## 1. Design Thesis & Boundary Split

ELF64 accumulates decades of complexity because it merges four distinct artifacts into one file: compiler object files (`.o`), static executables, an in-kernel/dynamic linker VM, and debug containers. `GEX` separates those responsibilities cleanly:

- **One view of the file:** No separate section headers (`Shdr`) vs. program headers (`Phdr`), eliminating parser differentials and dead metadata.
- **Security by structure, not opt-out convention:** `RWX` is unrepresentable in the segment enum, headers are never inside executable segments, stacks are always `RW+NX` with `VM_GUARD_BOTH`, and segments are strictly sorted, page-aligned, and disjoint.
- **Three-tier complexity discipline:**
  1. **Tier 1 — Irreducible Core:** Fixed `64 B` header + `1..8` page-aligned segments (`32 B` each). Required by every loader (`boot/uefi/`, `boot/direct/`, `L5` `proc_spawn`).
  2. **Tier 2 — Bounded Optional Extensions:** `0..8` tagged extension records (`16 B` each) with explicit `EXT_F_REQUIRED` semantics and hard per-tag size caps.
  3. **Tier 3 — Explicitly Refused Complexity:** Legacy ELF/Mach-O/PE features permanently excluded from `GEX` (`§9`).

### External vs. Sovereign Format Boundaries

`GEX` replaces ELF64 strictly at **Ruby-owned boundaries**; firmware and hypervisor boundaries retain their externally mandated wrappers:

| Boundary | Format | Owner |
| :--- | :--- | :--- |
| **UEFI Firmware** (`BOOTX64.EFI`, `BOOTAA64.EFI`) | PE32+ (`Subsystem = 10`, `02-boot-and-platform.md`) | Firmware-mandated |
| **QEMU `-kernel` Direct CI Shims** (`ruby-pvh.elf`, `Image`) | PVH ELF Note / Linux ARM64 `Image` | Hypervisor-mandated |
| **Ruby Kernel Image** (`ruby-{x64,arm64}.exe`) | **`GEX1` (`GEX_KIND_KERNEL`)** | Ruby / Kyogre |
| **Ruby Userspace Apps** (`overseer.exe`, `emerald.exe`, `network.exe`, etc.) | **`GEX1` (`GEX_KIND_USER`)** | Ruby / Kyogre |
| **Userspace Loadable Modules** (optional plugins/shared libs) | **`GEX1` (`GEX_KIND_LIB`)** | Userspace loader only |

---

## 2. Canonical File Layout

All multi-byte integers in `GEX` are **little-endian** and **naturally aligned**. Every valid `GEX` image obeys one linear layout:

```text
Offset 0x0000:
  ┌──────────────────────────────────────────────────────────┐
  │ GexHeader               64 B   (1 cache line)            │
  │ GexSegment[seg_count]   32..256 B (1..8 entries, sorted) │
  │ GexExt[ext_count]        0..128 B (0..8 entries, sorted) │
  ├──────────────────────────────────────────────────────────┤  <= 448 B (7 cache lines)
  │ Zero-filled padding to next page (1 << page_shift)       │  header_crc32c covers [0..meta_end)
  ├──────────────────────────────────────────────────────────┤
  │ File-backed Segment Payloads (SEG_RX, SEG_RO,            │  strictly page-aligned & disjoint
  │ SEG_RO_REL, SEG_RW) in ascending file_off order          │  zero-copy VmObj slice eligible
  ├──────────────────────────────────────────────────────────┤  seg_payload_end (page-aligned)
  │ Optional Unmapped Extension Tail                         │  8-byte aligned payloads; NEVER
  │ (REL0, TLS0, ISA0, SIG0, DBG0, CAP0, SYM0...)            │  mapped into process VmSpace
  └──────────────────────────────────────────────────────────┘  EOF == file_bytes
```

**Header Isolation Invariant:** Page 0 (`[0, 1 << page_shift)`) contains only `GexHeader`, `GexSegment[]`, `GexExt[]`, and zero padding. No file-backed segment may start below `1 << page_shift`, guaranteeing that headers are **never** mapped executable or writable into any address space.

---

## 3. Tier 1 — Irreducible Core Wire Structures

### 3.1 `GexHeader` (64 Bytes)

```kyogre
const GEX_MAGIC:        u32 = 0x31584547 // "GEX1" (bytes: 'G', 'E', 'X', '1')
const GEX_MAX_SEGS:     u8  = 8
const GEX_MAX_EXTS:     u8  = 8
const GEX_MAX_HDR_BYTES: u32 = 448       // 64 + 8*32 + 8*16 (7 cache lines)

// Target CPU architectures (GexHeader.arch)
const GEX_ARCH_X64:     u8  = 1          // x86_64 (little-endian)
const GEX_ARCH_ARM64:   u8  = 2          // aarch64 (little-endian)
const GEX_ARCH_RV64:    u8  = 3          // riscv64 (reserved for future targets)

// Image kinds (GexHeader.kind)
const GEX_KIND_KERNEL:  u8  = 1          // Higher-half kernel loaded by UEFI / direct shim
const GEX_KIND_USER:    u8  = 2          // Userspace executable loaded by proc_spawn
const GEX_KIND_LIB:     u8  = 3          // Userspace loadable module (rejected by proc_spawn)

// Image flags (GexHeader.flags) — exactly one of FIXED or PIC must be set
const GEX_F_FIXED:      u32 = 1 << 0     // Must load at exact image_base (e.g. -2 GiB kernel)
const GEX_F_PIC:        u32 = 1 << 1     // Relocatable anywhere (ASLR-ready)
const GEX_F_KNOWN_MASK: u32 = GEX_F_FIXED | GEX_F_PIC

// Stack bounds for GEX_KIND_USER
const GEX_DEFAULT_STACK_BYTES: u32 = 1_048_576  // 1 MiB when stack_bytes == 0
const GEX_MAX_STACK_BYTES:     u32 = 67_108_864 // 64 MiB hard cap

struct GexHeader {
    magic:         u32,   // +0x00  Must equal GEX_MAGIC ("GEX1")
    arch:          u8,    // +0x04  GEX_ARCH_*
    kind:          u8,    // +0x05  GEX_KIND_*
    page_shift:    u8,    // +0x06  Granule log2: 12 (4 KiB), 14 (16 KiB), or 16 (64 KiB)
    seg_count:     u8,    // +0x07  Segment count (1..GEX_MAX_SEGS)
    ext_count:     u8,    // +0x08  Extension count (0..GEX_MAX_EXTS)
    _pad0:         u8[3], // +0x09  Reserved, must be 0
    flags:         u32,   // +0x0C  GEX_F_FIXED XOR GEX_F_PIC; unknown bits -> ERR_INVAL
    abi_version:   u32,   // +0x10  (major << 16) | minor (v1 OS requires major == 1)
    stack_bytes:   u32,   // +0x14  User stack bytes (0 = default; 0 required for KERNEL/LIB)
    image_base:    u64,   // +0x18  Fixed VA (FIXED) or preferred VA / 0 (PIC), page-aligned
    entry_rva:     u64,   // +0x20  Entry offset from image_base (inside SEG_RX; 0 allowed for LIB)
    image_span:    u64,   // +0x28  Total page-aligned virtual span (> 0; 1-call ASLR reserve)
    file_bytes:    u64,   // +0x30  Exact expected file length in bytes
    reserved0:     u32,   // +0x38  Reserved, must be 0
    header_crc32c: u32,   // +0x3C  CRC32C over bytes [0 .. 64 + seg_count*32 + ext_count*16) with [0x3C..0x40)=0
}
assert GexHeader.SIZE == 64
```

### 3.2 `GexSegment` (32 Bytes)

Segments are the **only** structure that creates virtual memory mappings. Permissions are a closed, mutually exclusive enum so `VM_PROT_WRITE | VM_PROT_EXEC` is structurally unrepresentable:

```kyogre
const SEG_RX:           u8 = 1 // VM_PROT_READ | VM_PROT_EXEC (pure immutable code; never relocated)
const SEG_RO:           u8 = 2 // VM_PROT_READ (pure immutable read-only data; never relocated)
const SEG_RO_REL:       u8 = 3 // Relocate-once data (vtables/pointer tables); locked VM_PROT_READ pre-entry
const SEG_RW:           u8 = 4 // VM_PROT_READ | VM_PROT_WRITE (.data + zeroed trailing .bss)

const SEG_F_HUGE_HINT:  u8 = 1 << 0 // Prefer 2 MiB backing (VM_HUGE_HINT)
const SEG_F_GUARD_LOW:  u8 = 1 << 1 // Require >= 1 unmapped guard page below vaddr_rva
const SEG_F_GUARD_HIGH: u8 = 1 << 2 // Require >= 1 unmapped guard page above vaddr_rva + mem_size
const SEG_F_KNOWN_MASK: u8 = SEG_F_HUGE_HINT | SEG_F_GUARD_LOW | SEG_F_GUARD_HIGH

struct GexSegment {
    vaddr_rva: u64, // +0x00  Page-aligned offset from image_base (strictly ascending, disjoint)
    mem_size:  u64, // +0x08  Page-aligned virtual size (> 0)
    file_off:  u64, // +0x10  Page-aligned file offset (0 iff file_size == 0; >= page_size otherwise)
    file_size: u32, // +0x18  File-backed byte count (<= mem_size)
    kind:      u8,  // +0x1C  SEG_RX | SEG_RO | SEG_RO_REL | SEG_RW
    flags:     u8,  // +0x1D  SEG_F_* (unknown bits -> ERR_INVAL)
    _pad:      u16, // +0x1E  Reserved, must be 0
}
assert GexSegment.SIZE == 32
```

**Segment Kind Contracts:**
- **`SEG_RX`:** Must have `file_size == mem_size`, `file_size` page-aligned, `file_off >= (1 << page_shift)`, and **zero** relocations targeting it. Mapped directly zero-copy from `image_vmo` (requires `VMO_F_EXEC_SEALED`, `03-memory-and-vmm.md`).
- **`SEG_RO`:** Must have `file_size == mem_size`, `file_size` page-aligned, and **zero** relocations targeting it. Mapped directly zero-copy from `image_vmo` as `VM_PROT_READ`.
- **`SEG_RO_REL`:** Must have `file_size == mem_size` and `file_size` page-aligned. If `load_bias == 0` (loaded at `image_base`) or no `"REL0"` fixups target this segment, it maps zero-copy as `VM_PROT_READ`. Otherwise the loader allocates private pages billed to the child `Job`, copies `file_size` bytes, applies `"REL0"` fixups, and maps the pages `VM_PROT_READ` **before instruction 0**—replacing ELF's `PT_GNU_RELRO` + `.got` + post-load `mprotect()` dance with zero runtime writable window.
- **`SEG_RW`:** May have `0 <= file_size <= mem_size` (`file_off == 0` iff `file_size == 0`). Always backed by private anonymous memory billed to the child `Job` (dual-gate zero-overcommit, `03-memory-and-vmm.md`): first `file_size` bytes are copied from `image_vmo` (and relocated if targeted by `"REL0"`), and `[file_size .. mem_size)` is zero-initialized (`.bss`).

---

## 4. Tier 2 — Bounded Optional Extensions

Extensions immediately follow `GexSegment[seg_count]` in a sorted table of `0..8` entries (`<= 128 B`).

```kyogre
const EXT_F_REQUIRED:   u32 = 1 << 0 // Loader MUST return ERR_UNSUPPORTED if tag is unknown
const EXT_F_MAPPED:     u32 = 1 << 1 // Payload resides inside a mapped SEG_RO slice (else unmapped tail)
const EXT_F_KNOWN_MASK: u32 = EXT_F_REQUIRED | EXT_F_MAPPED

struct GexExt {
    tag:      u32, // +0x00  4-byte ASCII tag (strictly ascending u32; duplicates -> ERR_INVAL)
    flags:    u32, // +0x04  EXT_F_* (unknown bits -> ERR_INVAL)
    file_off: u32, // +0x08  8-byte aligned file offset
    size:     u32, // +0x0C  Exact payload length (> 0; capped per tag)
}
assert GexExt.SIZE == 16
```

**Anti-Smuggling Rules:**
1. `GexExt[]` entries MUST be sorted strictly ascending by `tag` (`exts[i].tag > exts[i - 1].tag`). Duplicate tags fail with `ERR_INVAL`.
2. If `EXT_F_MAPPED` is set, `[file_off, file_off + size)` MUST lie strictly inside a single `SEG_RO` segment's file-backed range.
3. If `EXT_F_MAPPED` is clear, `[file_off, file_off + size)` MUST lie strictly inside the unmapped tail `[seg_payload_end, file_bytes]` and MUST NOT overlap any other unmapped extension.

### 4.1 Standard Extension Registry

| Tag | Hex (`u32` LE) | Reader | `EXT_F_MAPPED` | Hard Size Bound | Purpose |
| :---: | :---: | :---: | :---: | :---: | :--- |
| **`"CAP0"`** | `0x30504143` | Userspace Launcher | `0` | `<= 16 KiB` | Declarative app metadata & sandbox hints (0 LOC in kernel) |
| **`"DBG0"`** | `0x30474244` | Defogger / Tools | `0` | `<= 4 KiB` (hdr+link) | `32 B` `build_id` + `.map`/`.defogger` provenance link (0 LOC in kernel) |
| **`"ISA0"`** | `0x30415349` | Kernel / Boot | `0` | `== 16 B` | Required/optional CPU ISA feature bitmask (pre-entry gate) |
| **`"REL0"`** | `0x304C4552` | Kernel / Boot | `0` | `<= 512 KiB` (`<= 65536` × `u64`) | Sorted base-relative 64-bit pointer fixups (`SEG_RO_REL`/`SEG_RW` only) |
| **`"SIG0"`** | `0x30474953` | Kernel / Policy | `0` | `<= 4 KiB` | BLAKE3/SHA-256 content digest + Ed25519 signature(s) |
| **`"SYM0"`** | `0x304D5953` | Userspace Loader | `0` | `<= 1 MiB` | Two-level `(module, symbol, ver)` export/import table for `GEX_KIND_LIB` |
| **`"TLS0"`** | `0x30534C54` | Kernel / Runtime | `0` | `== 24 B` | Static Thread-Local Storage template (`IA32_FS_BASE` / `TPIDR_EL0`) |
| **`"UNW0"`** | `0x30574E55` | Userspace / Crash | `1` (in `SEG_RO`) | `<= 1 MiB` | Compact sorted unwind table (no DWARF bytecode VM) |

*(Note: ASCII tags above are listed in ascending `u32` LE order for reference; emitters sort by the raw `u32` value.)*

### 4.2 Normative Extension Payloads

#### `"REL0"` — Base-Relative 64-Bit Pointer Fixups (Kernel / Boot)
- **Payload:** Sorted array of `count = size / 8` `u64` RVAs (`size % 8 == 0`, `1 <= count <= 65_536`).
- **Validation:** Every `rva` MUST be 8-byte aligned, strictly ascending (`rva[i] > rva[i - 1]`), and `[rva, rva + 8)` MUST fall strictly inside a `SEG_RO_REL` or `SEG_RW` segment's file-backed bytes (`[vaddr_rva, vaddr_rva + file_size)`). Any relocation targeting `SEG_RX`, `SEG_RO`, unmapped space, or `.bss` returns `ERR_INVAL`.
- **Execution:** When `load_bias = actual_base - image_base != 0`, for each entry: `*(u64*)(actual_base + rva) += load_bias`. Replaces all 40+ architecture-specific ELF relocation types and `IFUNC`s. Pure PC-relative Kyogre binaries emit no `"REL0"` extension (`0` relocation overhead).

#### `"TLS0"` — Static Thread-Local Storage (Kernel / Runtime)
```kyogre
const GEX_MAX_TLS_BYTES: u32 = 16_777_216 // 16 MiB hard cap

struct GexTlsDesc {
    template_rva: u64,   // +0x00  Inside SEG_RO or SEG_RO_REL if file_size > 0, else 0
    file_size:    u32,   // +0x08  Initialized template bytes (<= mem_size)
    mem_size:     u32,   // +0x0C  Total TLS block size (> 0, <= GEX_MAX_TLS_BYTES)
    align_shift:  u8,    // +0x10  log2 alignment (0..12, max 4 KiB)
    _pad:         u8[7], // +0x11  must be 0
}
assert GexTlsDesc.SIZE == 24
```
- Uses a single static TLS model (`IA32_FS_BASE` on `x86_64`, `TPIDR_EL0` on `aarch64`, `04-arch-hal-traps-and-scheduling.md`). No dynamic TLS (`GD`/`LD`/DTV reallocation) in the kernel.

#### `"ISA0"` — CPU Feature Gate (Kernel / Boot)
```kyogre
struct GexIsaDesc {
    required_mask: u64, // +0x00  Must be subset of host CPU features, else ERR_UNSUPPORTED
    optional_mask: u64, // +0x08  Advisory features binary may runtime-dispatch to
}
assert GexIsaDesc.SIZE == 16
```
- **Bit Assignments (`v1`):**
  - **`GEX_ARCH_X64`:** `bit 0 = SSE2`, `bit 1 = SSSE3`, `bit 2 = SSE4.2`, `bit 3 = POPCNT`, `bit 4 = AVX`, `bit 5 = AVX2`, `bit 6 = FMA3`, `bit 7 = BMI1`, `bit 8 = BMI2`, `bit 9 = AES`, `bit 10 = SHA`, `bit 11 = AVX512F`.
  - **`GEX_ARCH_ARM64`:** `bit 0 = ASIMD`, `bit 1 = LSE` (ARMv8.1 atomics), `bit 2 = CRC32`, `bit 3 = AES`, `bit 4 = SHA2`, `bit 5 = DOTPROD`, `bit 6 = FP16`, `bit 7 = SVE`, `bit 8 = SVE2`, `bit 9 = BTI`, `bit 10 = PAC`.
- **Toolchain Integration:** Kyogre's `region ..., requires=...` declarations map directly into `ISA0.required_mask`, preventing mid-execution `#UD` traps on incompatible silicon.

#### `"SIG0"` — Full-Image Digest & Code Signature (Kernel / Policy)
```kyogre
const GEX_HASH_BLAKE3: u16 = 1
const GEX_HASH_SHA256: u16 = 2

const GEX_SIG_NONE:    u16 = 0 // Digest only (integrity without asymmetric signature)
const GEX_SIG_ED25519: u16 = 1 // Ed25519 signature over ("GEX1-SIG0" || content_hash)

struct GexSigHeader {
    hash_alg:     u16,    // +0x00  GEX_HASH_*
    sig_alg:      u16,    // +0x02  GEX_SIG_*
    extra_sigs:   u16,    // +0x04  Additional (key_id: u64, sig: u8[64]) records (0..7)
    _pad:         u16,    // +0x06  must be 0
    key_id:       u64,    // +0x08  Signer public-key identifier (0 if GEX_SIG_NONE)
    content_hash: u8[32], // +0x10  Digest of canonical header/tables (SIG0 payload excluded) + segments + non-SIG0 exts
    signature:    u8[64], // +0x30  Primary Ed25519 signature (zeroed if GEX_SIG_NONE)
}
assert GexSigHeader.SIZE == 112
```
- Directly reuses Kyogre's audited freestanding `std/crypto/{blake3,sha256,ed25519}.asm` when signature enforcement policy is enabled.

#### `"UNW0"` — Compact Unwind Table (Userspace / Crash Reporter)
```kyogre
struct GexUnwindEntry {
    pc_rva: u32, // +0x00  Function start offset from image_base (strictly ascending)
    len:    u32, // +0x04  Function byte length (> 0, non-overlapping)
    rule:   u32, // +0x08  Compact unwind rule (bits 31..28 = kind: 0=FP_CHAIN, 1=FRAMELESS_IMM; bits 27..0 = frame_words/saved_reg_mask)
}
assert GexUnwindEntry.SIZE == 12
```
- Typically placed inside `SEG_RO` (`EXT_F_MAPPED = 1`) for `O(log N)` binary-search stack traces without a DWARF `.eh_frame` bytecode interpreter.

#### `"DBG0"` — Build ID & Defogger Provenance (Tools / 0 LOC in Kernel)
```kyogre
const GEX_DBG_NONE:         u16 = 0
const GEX_DBG_EXTERNAL_MAP: u16 = 1 // Followed by UTF-8 relative sidecar path (.map / .defogger)
const GEX_DBG_INLINE_SYMS:  u16 = 2 // Followed by flat sorted (rva: u64, name_off: u32, name_len: u32) table

struct GexDbgHeader {
    build_id:     u8[32], // +0x00  Deterministic content hash linking binary <-> .map / .defogger sidecar
    name_len:     u16,    // +0x20  Byte length of UTF-8 sidecar name (0 if none)
    sym_format:   u16,    // +0x22  GEX_DBG_*
    flags:        u32,    // +0x24  Reserved, must be 0
}
assert GexDbgHeader.SIZE == 40
```

#### `"CAP0"` & `"SYM0"` — Userspace-Only Extensions (0 LOC in Kernel)
- **`"CAP0"`:** Declarative UTF-8/binary manifest (app name, version, requested `Job` memory cap, named capability hints) consumed by userspace launchers and package managers. The kernel ignores `"CAP0"` and enforces **only** the explicit `HandleGrant[]` array passed to `proc_spawn` (`01-architecture-and-objects.md`).
- **`"SYM0"`:** Flat sorted two-level `(module_name, symbol_name, abi_version) <-> rva` table used exclusively by userspace loaders mounting `GEX_KIND_LIB` modules via `vm_map` + `vmobj_seal_exec` (eager binding only; zero lazy PLT stubs, zero global symbol interposition).

---

## 5. Normative Validation & Loading Algorithm

Every loader (`boot/uefi/`, `boot/direct/`, and `L5` `proc_spawn`) executes the exact same bounded validation contract, mapping every rejection deterministically to Ruby's closed 18-code error set (`01-architecture-and-objects.md`):

### 5.1 Pre-Mapping Validation (`P0-1`, `P0-3`, `P0-4`)

1. **Stack Snapshot (`P0-1`):** Read `min(image_vmo.size, GEX_MAX_HDR_BYTES)` (`<= 448 B`) once into a kernel-private stack buffer. Never re-read header/segment/ext bytes from user-accessible memory.
2. **Header Checks:**
   - `image_vmo.size < 64` or `magic != GEX_MAGIC` → `ERR_INVAL`.
   - `arch != HOST_ARCH` or `abi_version >> 16 != 1` → `ERR_UNSUPPORTED`.
   - `kind != EXPECTED_KIND` (e.g., `proc_spawn` requires `GEX_KIND_USER`) → `ERR_INVAL`.
   - `page_shift` not in `{12, 14, 16}` → `ERR_INVAL`; `page_shift < HOST_PAGE_SHIFT` → `ERR_UNSUPPORTED`.
   - `seg_count == 0` or `seg_count > GEX_MAX_SEGS` or `ext_count > GEX_MAX_EXTS` → `ERR_INVAL`.
   - `_pad0 != 0` or `reserved0 != 0` or `(flags & ~GEX_F_KNOWN_MASK) != 0` or `popcount(flags & (GEX_F_FIXED | GEX_F_PIC)) != 1` → `ERR_INVAL`.
   - `file_bytes != image_vmo.size` or `file_bytes < page_size` → `ERR_INVAL`.
   - Compute CRC32C over `[0 .. 64 + seg_count*32 + ext_count*16)` with `[0x3C..0x40)` zeroed; mismatch → `ERR_INVAL`.
   - For `GEX_KIND_USER`: if `stack_bytes != 0`, require page-aligned and `stack_bytes <= GEX_MAX_STACK_BYTES`, else `ERR_INVAL`.
3. **Segment Pass (`O(seg_count)`, `seg_count <= 8`):**
   - Check `kind in 1..4`, `(flags & ~SEG_F_KNOWN_MASK) == 0`, `_pad == 0`, `mem_size > 0`, and page alignment of `vaddr_rva`, `mem_size`, and `file_off`.
   - Check no `u64` overflow in `vaddr_rva + mem_size` or `file_off + file_size`.
   - Check strictly ascending & disjoint VA ranges (`vaddr_rva >= prev_va_end`, including any `SEG_F_GUARD_LOW`/`SEG_F_GUARD_HIGH` gap pages) and `vaddr_rva + mem_size <= image_span`.
   - For `SEG_RX`, `SEG_RO`, `SEG_RO_REL`: require `file_size == mem_size` and `file_off >= page_size`.
   - For `SEG_RW`: require `file_size <= mem_size`; if `file_size == 0` require `file_off == 0`, else require `file_off >= page_size`.
   - For all file-backed segments (`file_size > 0`): require strictly ascending, page-disjoint file ranges with `align_up(file_off + file_size, page_size) <= file_bytes`. Track `seg_payload_end`.
   - Verify `entry_rva` falls inside `[seg.vaddr_rva, seg.vaddr_rva + seg.file_size)` of at least one `SEG_RX` segment.
4. **Extension Pass (`O(ext_count)`, `ext_count <= 8`):**
   - Check `(flags & ~EXT_F_KNOWN_MASK) == 0`, `size > 0`, `(file_off & 7) == 0`, strictly ascending `tag`, and `u64(file_off) + u64(size) <= file_bytes`.
   - Enforce `EXT_F_MAPPED` containment inside a `SEG_RO` segment, or unmapped containment in `[seg_payload_end, file_bytes]` with zero overlaps.
   - If `tag` is unrecognized: return `ERR_UNSUPPORTED` if `EXT_F_REQUIRED` is set, else skip.
   - Validate recognized kernel extensions (`ISA0` feature check → `ERR_UNSUPPORTED`; `REL0` sorted 8-byte aligned RVAs strictly inside `SEG_RO_REL`/`SEG_RW` → `ERR_INVAL`; `TLS0` bounds → `ERR_INVAL`; `SIG0` digest/signature if policy requires → `ERR_ACCESS`).

### 5.2 Mapping into `VmSpace` (`proc_spawn` in `L5`)

1. **Base Selection & Reservation:**
   - If `GEX_F_FIXED`: verify `[image_base, image_base + image_span)` lies strictly within valid user VA bounds (`[0x0000_0000_0001_0000, 0x0000_7FFF_FFFF_0000)`, `03-memory-and-vmm.md`), and reserve atomically.
   - If `GEX_F_PIC`: choose randomized page-aligned `actual_base` (ASLR) and reserve `[actual_base, actual_base + image_span)` in a single `vm_reserve` call.
2. **Segment Installation:**
   - `SEG_RX`: Require `image_vmo` carries `RIGHT_READ | RIGHT_EXEC` and `VMO_F_EXEC_SEALED`; map slice **zero-copy** as `VM_PROT_READ | VM_PROT_EXEC`.
   - `SEG_RO`: Map slice **zero-copy** from `image_vmo` as `VM_PROT_READ`.
   - `SEG_RO_REL`: If `actual_base == image_base` or zero `"REL0"` entries target it, map **zero-copy** as `VM_PROT_READ`; otherwise allocate private pages billed to child `Job` (dual-gate admission → `ERR_QUOTA`/`ERR_OOM`), copy `file_size`, apply `"REL0"` `+load_bias` fixups, and map as `VM_PROT_READ`.
   - `SEG_RW`: Allocate private anonymous `VmObj` billed to child `Job` (dual-gate admission), copy `file_size` bytes, apply any `"REL0"` fixups targeting it, zero-fill `[file_size .. mem_size)`, and map as `VM_PROT_READ | VM_PROT_WRITE`.
3. **Stack & TLS:**
   - Allocate user stack (`stack_bytes` or `GEX_DEFAULT_STACK_BYTES`) with `VM_GUARD_BOTH` (`RW + NX`).
   - If `"TLS0"` is present, allocate initial thread's TLS block, copy `file_size` bytes from `template_rva`, zero tail, and program `IA32_FS_BASE` / `TPIDR_EL0`.
4. **Rollback Atomicity:** On any error at any step, tear down all partial allocations/mappings, preserve caller handles, and return the canonical error code with zero leaked memory (`01-architecture-and-objects.md`).

---

## 6. Optional Universal Fat Envelope (`GEXF`, Outside `GEX` Core)

`GEX` itself is strictly **single-architecture** so the core loader never parses multi-arch container trees. If universal multi-architecture distribution bundles are desired, they wrap verbatim, page-aligned `GEX1` files inside an optional `64 B` + `N × 32 B` outer envelope (`"GEXF"`):

```kyogre
const GEXF_MAGIC: u32 = 0x46584547 // "GEXF"

struct GexFatHeader {
    magic:       u32,   // +0x00  "GEXF"
    slice_count: u8,    // +0x04  1..8
    _pad0:       u8[3], // +0x05  must be 0
    flags:       u32,   // +0x08  0 in v1
    crc32c:      u32,   // +0x0C  CRC32C over header(crc=0) + GexFatSlice[slice_count]
    _reserved:   u8[48],// +0x10  must be 0
}
assert GexFatHeader.SIZE == 64

struct GexFatSlice {
    arch:        u8,    // +0x00  GEX_ARCH_*
    _pad:        u8[7], // +0x01  must be 0
    isa_req:     u64,   // +0x08  ISA0 required_mask for slice selection
    file_off:    u64,   // +0x10  Page-aligned offset of embedded GEX1 image
    file_bytes:  u64,   // +0x18  Exact byte length of embedded GEX1 image
}
assert GexFatSlice.SIZE == 32
```
A launcher or loader simply selects the matching `(arch, host_isa)` slice and passes that `VmObj` sub-range straight into the standard `GEX1` loader.

---

## 7. Toolchain Sovereignty: Kyogre vs. Ruby Ownership

`GEX` is **NOT** a Ruby-internal-only format—it belongs as **first-class support in Kyogre** (tracked in `sharkkhq/kyogre#37`), cleanly split along Kyogre's existing architectural boundaries (`08-kyogre-toolchain-and-gaps.md`):

| Layer / Component | Home Repo | Rationale |
| :--- | :---: | :--- |
| **Normative OS Contract & Loader Policy** (`docs/spec/11-exe-executable-format.md`) | **Ruby** | Ruby defines `proc_spawn`, `GEX_KIND_*`, VA bounds, and signature policy. |
| **`std/abi/gex.asm`** (Layer 0 wire structs, constants, `--emit bin` helpers) | **Kyogre** | Matches `std/abi/elf64.asm` & `std/abi/pe64.asm`; shared by kernel, bootloaders, `Rotom`, `Regigigas`, `netd`, and Hydro apps. |
| **`std/gex.asm`** (Layer 1 freestanding `no_simd` validator & parser) | **Kyogre** | Matches `std/pe64.asm`; reused verbatim by UEFI loader (`M2`), direct shims, `L5` `proc_spawn` (`M4`), and userspace plugin loaders. |
| **`--emit gex` Backend** (`src/gex_emit.asm`, companion to `src/elf64_obj.asm`) | **Kyogre** | Only the assembler can auto-compute post-relaxation `header_crc32c`, exact `file_bytes`/`image_span`, `"ISA0"` from `region ..., requires=...`, `"REL0"` base-relative data fixups in `SEG_RO_REL`/`SEG_RW`, and `"DBG0"` `build_id` synced with `--defogger`/`--map`—while preserving whole-program `--contracts` and `--prune`. |
| **`kyogre disasm` & Defogger `"GEX1"` Support** | **Kyogre** | Native disassembly of `SEG_RX` at exact `image_base + vaddr_rva` and automatic `"DBG0"` `build_id` sidecar resolution without ELF hacks. |
| **Host `elf2gex` Bridge** (optional offline packer) | **Ruby / Tools** | Converts strict W^X ELF64 outputs from third-party compilers (Rust/C/Zig) into `GEX1` offline, keeping ELF parsing permanently outside Ring 0 / EL1. |

---

## 8. Complexity Budget (`G5` Accountability)

| Component | Target LOC | Stack Proof | Heap Allocations |
| :--- | :---: | :---: | :---: |
| **Irreducible Core Validator + Mapper** (`std/gex.asm` + `proc_spawn` glue) | `<= 250 LOC` | `<= 1 KiB` (`448 B` snapshot) | `0` |
| **Optional Kernel Extensions** (`REL0`, `TLS0`, `ISA0`, `SIG0`) | `<= 250 LOC` total | `<= 1 KiB` | `0` |
| **Userspace-Only Extensions** (`UNW0`, `DBG0`, `CAP0`, `SYM0`) | **`0 LOC` in kernel** | N/A | N/A |

---

## 9. Tier 3 — Explicitly Refused Complexity (Anti-Bloat Ledger)

| Refused Feature | Why Permanently Excluded |
| :--- | :--- |
| **Section headers (`Shdr`) vs. Program headers (`Phdr`)** | Linking artifacts belong in compiler `.o` files, never runnable executables; removes parser-differential CVEs. |
| **`RWX` segments & executable stacks** | Structurally unrepresentable; violates `P0-3` strict W^X. |
| **Sub-page / overlapping segments** | Destroys zero-copy `VmObj` slicing and causes W^X page-sharing bugs. |
| **In-kernel dynamic linker (`PT_INTERP`)** | Kernel `proc_spawn` loads one image cleanly; dynamic plugins belong in userspace over `vm_map` + `vmobj_seal_exec`. |
| **Lazy PLT binding & global symbol interposition (`LD_PRELOAD`)** | Requires writable GOTs and breaks deterministic binding; `SYM0` is strictly eager and two-level. |
| **Hidden constructors (`DT_INIT_ARRAY`/`DT_FINI_ARRAY`) & `IFUNC`** | No arbitrary code executes during loading; `entry_rva` owns all runtime initialization. |
| **Turing-complete relocations & DWARF `.eh_frame` VM** | Replaced by flat `u64` base-relative fixups (`REL0`) and `12 B` compact unwind records (`UNW0`). |
| **Multi-arch fat container logic inside `GEX1`** | Composed externally via optional `GEXF` envelope (`§6`), keeping `GEX1` single-arch and minimal. |

---

### Cross-References
- Capability model, `proc_spawn`, and 18 canonical error codes: `01-architecture-and-objects.md`
- UEFI PE32+ loaders, direct shims, and `RubyBootInfo` v1: `02-boot-and-platform.md`
- 48-bit VA map, zero-overcommit, `VM_GUARD_BOTH`, and alias-safe `vmobj_seal_exec`: `03-memory-and-vmm.md`
- `stack_max <= 12 KiB`, `no_simd`, and TLS (`IA32_FS_BASE`/`TPIDR_EL0`): `04-arch-hal-traps-and-scheduling.md`
- Kyogre toolchain strategy, `std/` audit, and `GAP-K*` matrix: `08-kyogre-toolchain-and-gaps.md`
- `G5` complexity budget and `P0` hardening contracts: `10-simplicity-and-complexity-budget.md`
