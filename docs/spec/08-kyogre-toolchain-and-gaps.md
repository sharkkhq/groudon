# 08 — Kyogre Toolchain Strategy, std/ Audit & Gap Matrix

> **Core Contract:** Ruby builds 100% from source with `kyogre` alone via a single-image `--emit bin` pipeline emitting strict W^X ELF64 kernel and UEFI PE32+ images, with zero external linkers, zero linker-script magic, whole-program `kyogre check --contracts` stack/SIMD/pin verification, and audited reuse of freestanding Layer-1 `kyogre/std/` modules.

---

## 1. Single-Image `--emit bin` Build Pipeline (Zero Linker-Script Magic)

Ruby produces its higher-half ELF64 kernel (`ruby.exe` via `std/abi/elf64.asm`), UEFI loaders (`BOOTX64.EFI` / `BOOTAA64.EFI` via `std/pe64.asm`), and fast CI direct-boot shims (`02-boot-and-platform.md`) directly from `kyogre --emit bin`.

| Criterion | `--emit bin` (Locked Primary) | `--emit obj` + `lld` Script (Optional Debug) |
| :--- | :--- | :--- |
| **Whole-Program Proof** | `kyogre check --target sysv_x64,aapcs64 --contracts` sees full call graph; proves `stack_max <= 12 KiB` | Per-TU only; cross-object stack/pin proofs blind across linker boundary |
| **Dead-Code Elimination** | Whole-kernel `--prune` strips unused `std/` and driver helpers deterministically | Requires `--gc-sections` + per-symbol section splitting |
| **Segment Determinism** | Exact hand-audited `PT_LOAD` W^X segments; zero surprise `.got`/`.plt`/`.eh_frame` | Linker synthesizes stubs/sections unless defensively suppressed |
| **External Dependencies** | **Zero** (`kyogre` builds kernel, UEFI loaders, and CI shims) | Requires external `lld` + maintained ~30-line linker script |
| **Debugging Surface** | Defogger (`kdp`/`rsp`/`ktr`) + QEMU `-s -S` + `.map` symbol table | Adds optional GDB `.symtab`/DWARF inspection if desired |

### Locked Decision & Design Discipline

1. **Primary Production & CI Build (`--emit bin`):** Locked for all releases and CI gates (`09-bringup-milestones-and-verification.md`) because it preserves whole-program contract verification (`stack_max <= 12 KiB`, `04-arch-hal-traps-and-scheduling.md`), whole-kernel `--prune`, exact 4 KiB-separated W^X `PT_LOAD` segments (`PF_R|PF_X` `.text`, `PF_R` `.rodata`, `PF_R|PF_W` `.data` + `nobits` `.bss`, plus non-exec `PT_GNU_STACK`), and zero external toolchain dependencies (`10-simplicity-and-complexity-budget.md`).
2. **Eliminating Linker-Script Magic by Design:**
   - **No `.percpu` section:** Per-CPU state is a flat boot-allocated `CpuLocal[MAX_CPUS]` array indexed by `cpu_id` (`04-arch-hal-traps-and-scheduling.md`).
   - **No `.ex_table` section gathering:** All audited user-memory accesses live inside one module (`src/l1_hal/arch/*/uaccess.asm`) exporting a static, address-sorted `ExFixupTable[]` and `EX_FIXUP_COUNT` in `.rodata` (`03-memory-and-vmm.md`).
3. **Optional Secondary Debug Target:** Module boundaries remain clean enough that `--emit obj` + a minimal ~30-line `lld` script can be maintained as a non-gating secondary target whenever GDB `.symtab`/DWARF inspection is desired alongside Defogger.

### Build Artifacts & Binary Formats

| Artifact | Entry Module | Emitter | Format & Layout Invariants |
| :--- | :--- | :--- | :--- |
| `ruby-{x64,arm64}.exe` | `src/spine.asm` | `std/abi/elf64.asm` | ELF64 @ `0xFFFF_FFFF_8000_0000`, 3 W^X `PT_LOAD` (4 KiB gap), `nobits` `.bss`, non-exec `PT_GNU_STACK` |
| `BOOTX64.EFI` / `BOOTAA64.EFI` | `boot/uefi/{x86_64,aarch64}.asm` | `std/pe64.asm` | PE32+ `Subsystem = 10` (`EFI_APPLICATION`), 100% PIC + minimal valid `.reloc` block (`02-boot-and-platform.md`) |
| `ruby-pvh.elf` / `Image` | `boot/direct/{x86_64_pvh,aarch64_fdt}.asm` | `std/abi/elf64.asm` / raw | QEMU `-kernel` CI shims (~80 ms boot); emit identical `RubyBootInfo` v1 |
| `ruby.debug.elf` *(opt)* | `src/spine.asm` | `--emit obj` + `lld` | Non-gating secondary target for GDB `.symtab`/DWARF alongside Defogger |

```kyogre
// src/spine.asm -- root composition spine (above L0..L5) for single-image higher-half ELF64
import "std/abi/elf64.asm" as elf
import "src/l1_hal/entry.asm" as hal_entry
import "src/l1_hal/uaccess.asm" as hal_uaccess
import "src/l2_mm/vmm.asm" as mm_vmm
import "src/l3_core/sched.asm" as core_sched
import "src/l4_dev/drivers.asm" as dev_drv
import "src/l5_sys/syscall.asm" as sys_call

KERNEL_VBASE = 0xFFFF_FFFF_8000_0000
org KERNEL_VBASE

// Emit strict W^X ELF64 headers (PF_R|PF_X .text, PF_R .rodata, PF_R|PF_W .data/.bss)
emit elf.elf64_wx_header(entry=kmain, text_end=text_end, bss_end=bss_end)

// Segment 0 (PF_R | PF_X): executable .text aligned to 4 KiB
align 4096
emit hal_entry.text
emit hal_uaccess.text
emit mm_vmm.text
emit core_sched.text
emit dev_drv.text
emit sys_call.text
text_end:

// Segment 1 (PF_R): immutable .rodata page-separated from .text (strict W^X)
align 4096
emit hal_uaccess.rodata   // static sorted ExFixupTable[] + EX_FIXUP_COUNT
emit sys_call.rodata      // immutable syscall dispatch table
rodata_end:

// Segment 2 (PF_R | PF_W): initialized .data followed by zero-cost nobits .bss
align 4096
emit mm_vmm.data
emit core_sched.data
emit dev_drv.data

region bss, nobits, align=4096
    emit mm_vmm.bss
    emit core_sched.bss
    emit dev_drv.bss
    bss_end: reserve u8[0]
end
```

---

## 2. Kernel Source Layering (`L0`–`L5`) & Zero-Byte-On-Import Rule

Every kernel source module obeys two structural invariants enforced automatically in CI:
- **Strictly Acyclic DAG:** Layer `N` imports only modules from Layers `0..N-1` plus audited Layer-1 freestanding `kyogre/std/` modules (`L5` itself imports strictly `L0..L4`). The sole top-level composition root, `src/spine.asm`, sits above `L0`–`L5` and imports `L0..L5` cleanly. Upward, same-layer, or cross-layer cycles fail the build immediately.
- **Zero-Byte-On-Import:** Importing any module emits `0` bytes at the import site. All machine code and static data live exclusively inside named `region` blocks (`mod.text`, `mod.rodata`, `mod.data`, `mod.bss`) composed in deterministic order by `src/spine.asm`.

| Layer | Directory | Allowed Imports | Responsibilities & Contents |
| :---: | :--- | :--- | :--- |
| **`L0`** | `src/l0_abi/` | `std/types.asm` | Constants, 18 canonical error codes, `RubyBootInfo`, `RubySysPage`, `Handle`, syscall numbers, wire structs (**0 bytes emitted**) |
| **`L1`** | `src/l1_hal/` | `L0`, Layer-1 `std/` | `arch/{x86_64,aarch64}/` boot entry, paging/TLB, GDT/IDT/`VBAR_EL1`, APIC/GICv3, timers, `uaccess.asm`, `fpu.asm`, MMIO barriers, SMP trampolines |
| **`L2`** | `src/l2_mm/` | `L0..L1`, Layer-1 `std/` | PMM buddy + per-CPU magazines, VMM (`VmSpace`/`VmObj`/`DmaBuf`), `std/slab.asm` & `std/arena.asm` wrappers, zero-overcommit accounting (`03-memory-and-vmm.md`) |
| **`L3`** | `src/l3_core/` | `L0..L2`, Layer-1 `std/` | `Job`, `Proc`, `Thread`, `CpuLocal`, job-fair SMP scheduler, `SpinLock`/`WaitQueue`/futex, handle table, `Port`, `ChannelEnd`, `ByteStream` (`04-arch-hal-traps-and-scheduling.md`) |
| **`L4`** | `src/l4_dev/` | `L0..L3`, Layer-1 `std/` | PCIe ECAM/MSI-X, IOMMU/SMMU, VirtIO 1.x PCI (`blk`/`net`/`gpu`/`input`/`rng`), NVMe, xHCI/HID, GOP/display, RDNA GPU, `BlockVolume`, `GFS` transactional FS, `initrd.lz4` |
| **`L5`** | `src/l5_sys/` | `L0..L4`, Layer-1 `std/` | Syscall dispatch table, `proc_spawn` + ELF64 user loader, `ktest` in-kernel test harness |
| **Root** | `src/spine.asm` | `L0..L5`, `std/abi/elf64.asm` | Top-level image composition spine above `L0`–`L5`; emits ELF64 header & deterministic W^X segment layout |

---

## 3. Kyogre `.asm` vs Hydro `.hydro` Split Policy

- **Rule 0 (Zero Bring-Up Blocking):** Milestones `M0`–`M3` (`09-bringup-milestones-and-verification.md`) are **100% pure Kyogre `.asm`**. Kernel bring-up never waits on Hydro compiler work.
- **Unified Compilation Pipeline:** Because Hydro lowers directly to contract-annotated portable Kyogre `.asm`, any module migrated after Hydro Phase 1b drops straight into the single-image `--emit bin` spine and passes the exact same `kyogre check --contracts` stack, `no_simd`, and `pin` verification gates.

| Tier | Share | Scope & Modules | Language Policy |
| :--- | :---: | :--- | :--- |
| **Hardware & ABI Core** | ~15–20% | `boot/uefi/`, `boot/direct/`, SMP 16/32/64 & PSCI trampolines, trap/IRQ/syscall stubs, `sched_switch_ctx`, `fpu.asm`, `uaccess.asm`, MMIO/barrier/lock primitives, `L1` arch HAL | **Permanently Kyogre `.asm`** — exact register/encoding/privilege control |
| **Portable Policy & Drivers** | ~80–85% | `L2`–`L5`: VMA/quota policy, scheduler logic, handle table, `Port`/IPC, PCIe/VirtIO/NVMe/GFS logic, `ktest` | Pure Kyogre `.asm` in `M0`–`M6`; **eligible for Hydro `.hydro`** once Phase 1b (`import`, `region`, `enum`, `match`, `pin`, record literals) lands (`GAP-K8`) |

---

## 4. Freestanding `kyogre/std/` Audit (Symbol-Verified Reuse Matrix)

Ruby reuses audited Layer-1 freestanding modules from `sharkkhq/kyogre/std/` to keep total kernel LOC tight (`10-simplicity-and-complexity-budget.md`). Every module is classified strictly by register class (`no_simd`), OS independence, and bounded stack depth:

| `kyogre/std/` Module | Disposition | Kernel Usage & Verified Constraints |
| :--- | :--- | :--- |
| `std/types.asm` | **Direct Reuse** | Fixed-width integer aliases, alignment/size helpers (0 emitted bytes) |
| `std/arch/{x86_64,aarch64}.asm` | **Direct Reuse** | ISA register/encoding helpers for `L1` HAL and boot adapters |
| `std/abi/elf64.asm` | **Direct Reuse** | Kernel image emission in `src/spine.asm` + `proc_spawn` user ELF64 validation (`L5`) |
| `std/pe64.asm` | **Direct Reuse** | `BOOTX64.EFI` / `BOOTAA64.EFI` UEFI image emission (with `GAP-K5` extensions) |
| `std/mem.asm` | **Audit / RAM Only** | `memcpy`/`memset`/`memcmp` on Normal-WB RAM **ONLY** — **STRICTLY FORBIDDEN on Device MMIO** (unaligned Device-nGnRnE accesses fault on AArch64; use `L1` `mmio_read/write{8,16,32,64}`) |
| `std/str.asm` | **Direct Reuse** | Bounded slice/UTF-8 parsing for `cmdline`, ACPI/FDT strings, and GFS names |
| `std/arena.asm` | **Direct Reuse** | Monotonic boot, ACPI/DTB parse, and bounded per-CPU scratch arenas (`03-memory-and-vmm.md`) |
| `std/slab.asm` | **Direct Reuse** | Import `region text` **only** (exclude hosted `region linux`); backed by HHDM PMM pages (`03-memory-and-vmm.md`) |
| `std/ds/hashmap.asm` | **Direct Reuse** | Kernel object lookup, futex `(vmobj_id, offset)` buckets, and GFS block/inode maps |
| `std/hash/crc32c.asm` | **Direct Reuse** | GFS transactional superblock & checkpoint integrity verification (`L4`) |
| `std/fmt.asm` | **Audit Required** | Early serial `[BOOT-FAIL]`/`klog` formatting; verify worst-case `stack_max` fits inside `12 KiB` ceiling |
| `std/compress/lz4.asm` | **Audit Required** | Boot-time `initrd.lz4` decompression (`02-boot-and-platform.md`); verify `stack_max <= 12 KiB` and zero dynamic stack |
| `std/atomic.asm` | **Audit Required** | Verify ARMv8.0 LL/SC (`ldaxr`/`stlxr`) fallback vs ARMv8.1 LSE (`casal`/`ldaddal`) for Cortex-A72/RPi4-class CPUs (`GAP-K6`) + `dmb ish` barrier coverage |
| `std/simd/*` | **Excluded** | **Forbidden in kernel:** violates `no_simd` integer-only kernel core (`04-arch-hal-traps-and-scheduling.md`) |
| `std/os/*` | **Excluded** | Hosted Linux/Win32 syscall wrappers; incompatible with bare-metal Ring 0 / EL1 |
| `std/net/*`, `std/crypto/*` | **Excluded** | Protocol and cryptographic stacks live strictly in userspace (`netd`/apps), never in kernel |

### Pre-Use Audit Rules for Flagged `std/` Modules

```kyogre
// L1 MMIO accessors replace std/mem.asm for all Device-nGnRnE / UC windows
// Every access is width-exact, naturally aligned, and never speculatively widened
fn mmio_read8(va: u64) -> u8
fn mmio_read16(va: u64) -> u16
fn mmio_read32(va: u64) -> u32
fn mmio_read64(va: u64) -> u64
fn mmio_write8(va: u64, val: u8) -> void
fn mmio_write16(va: u64, val: u16) -> void
fn mmio_write32(va: u64, val: u32) -> void
fn mmio_write64(va: u64, val: u64) -> void
```

- **`std/atomic.asm`:** Audit every read-modify-write helper for full `acquire`/`release`/`acq_rel` ordering (`dmb ish` on ARMv8.0 LL/SC paths; `lock` prefix on `x86_64`) before enabling SMP in `M3`.
- **`std/fmt.asm` & `std/compress/lz4.asm`:** Run `kyogre check --contracts` over both modules with `--no-simd` to confirm `stack_max <= 2 KiB` per leaf chain so total kernel call-graph depth stays well under `12 KiB`.

---

## 5. Symbol-Verified Kyogre Toolchain Gap Matrix

Every gap is mapped to its blocking bring-up gate (`09-bringup-milestones-and-verification.md`). `P0` gaps gate `M0`–`M1`; `P1` gaps gate `M2`–`M3` CI hardening and real UEFI hardware boot; `P2` gaps accelerate debugging and `M7` Hydro migration.

| ID | Sev | Gate | Verified Gap | Temporary Workaround (`M0`–`M3`) | Upstream Kyogre Fix |
| :--- | :---: | :---: | :--- | :--- | :--- |
| **`GAP-K1`** | **P0** | `M0` | AArch64 higher-half `adrp`/`add` signed 21-bit offset arithmetic at `org 0xFFFF_FFFF_8000_0000` | Verify generated encodings against `objdump` on `M0` smoke image; isolate any failing symbol via `movz`/`movk` helper | Fix signed 64-bit page-delta arithmetic in AArch64 encoder + add immediate oracle regression test at `0xFFFF_FFFF_8000_0000` |
| **`GAP-K2`** | **P0** | `M0` | `--emit bin` multi-region VMA vs file-offset separation, `align = 4096` W^X gaps, `nobits` `.bss` without file inflation, and cross-module `emit mod.region` | Emit minimal 3-region flat layout with explicit page-pad macro and CI `.bss` zero-tail check | First-class `region <name> @ vma=..., align=..., nobits` + cross-module `emit` in Kyogre backend |
| **`GAP-K3`** | **P0** | `M1` | `kyogre check --contracts` rejects trap/IRQ/syscall stubs exiting via `iretq`/`sysretq`/`eret` without standard prologue/epilogue | Isolate raw stubs in `arch/*/traps.asm` — **NOT** excluded from `G1` stack proofs: during `M1` (before upstream `naked` lands), every raw entry stub carries an explicit audited stack summary verified in CI and composed with `--contracts` callee proofs across **all** root entries (syscalls, IRQs, exceptions, kernel threads, and distinct IST1/IST2/IST3 emergency stacks) | Add `naked` / `raw_entry` annotation to `kyogre check --contracts` honoring explicit stack/clobber bounds across all root entries |
| **`GAP-K4`** | **P1** | `M1`–`M2` | `kyogre check` lacks global `--no-simd` verifier (zero `xmm`/`ymm`/`zmm`/`v0..v31` outside `fpu.asm`) and `--pin` enforcement (`r15`/`x28` never clobbered) | CI post-build disassembly grep forbidding vector opcodes outside `fpu.asm` + mandatory IRQ `r15`/`x28` reload (`04-arch-hal-traps-and-scheduling.md`) | Add global `--no-simd` (with per-file allowlist for `fpu.asm`) and `--pin` reservation checks to `kyogre check` |
| **`GAP-K5`** | **P1** | `M1`–`M2` | `std/pe64.asm` lacks UEFI `EFI_APPLICATION` (`Subsystem = 10`), `IMAGE_FILE_MACHINE_ARM64` (`0xAA64`), minimal valid `.reloc` block, and `ms_x64` ABI target | Use `boot/direct/` shims in `M0`–`M1` CI; wrap UEFI calls with tiny `efi_call0..6` trampoline + 12-byte dummy `.reloc` block | Extend `std/pe64.asm` (`Subsystem = 10`, `0xAA64`, dummy `.reloc`) and add `--target ms_x64` ABI profile |
| **`GAP-K6`** | **P1** | `M3` | `std/atomic.asm` assumes ARMv8.1 LSE (`casal`/`ldaddal`), faulting on ARMv8.0 CPUs (Cortex-A72 / RPi4 class) | Provide tiny `L1` `arch/aarch64/atomic_llsc.asm` fallback (`ldaxr`/`stlxr` + `dmb ish`) | Add ARMv8.0 LL/SC profile toggle (`--arch-profile armv8.0`) to `std/atomic.asm` with barrier test suite |
| **`GAP-K7`** | **P2** | `M2`–`M3` | Defogger (`tools/defogger/` — `kdp`/`rsp`/`ktr`) needs higher-half `0xFFFF_FFFF_8000_0000` symbol resolution & phys→virt switch in QEMU `-s -S` | Use physical breakpoints in boot trampoline + serial hex trace until MMU enable | Teach Defogger `kdp`/`rsp` dual-base phys→virt translation and higher-half `.map` loading |
| **`GAP-K8`** | **P2** | `M7` | Hydro Phase 1b (`import`, `region`, `enum`, `match`, `pin`, record literals) needed to unlock portable `L2`–`L5` migration | Stay 100% pure Kyogre `.asm` through `M0`–`M6` (Rule 0 — zero bring-up impact) | Ship Hydro Phase 1b emitting contract-verified portable `.asm` compatible with `--emit bin` |

---

## 6. Mandatory Build & CI Contract Gates

Every commit runs four deterministic static gates prior to QEMU boot tests (`09-bringup-milestones-and-verification.md`):

1. **Contract, Stack & Register Gate (`G1`):** `kyogre check --target sysv_x64,aapcs64 --contracts` passes cleanly across **all** root entries (syscalls, IRQs, exceptions, kernel threads, and distinct IST1/IST2/IST3 emergency stacks), proving `max(syscall_stack) + max(irq_stack) + 2 * sizeof(TrapFrame) <= 12 KiB` (`04-arch-hal-traps-and-scheduling.md`), zero vector opcodes outside `fpu.asm`, and pinned `r15`/`x28` safety (`GAP-K3`, `GAP-K4`). Raw trap/IRQ/syscall stubs (`arch/*/traps.asm`) are **NOT** excluded: during `M1` (before upstream `naked` lands), every raw entry stub carries an explicit audited stack summary verified in CI and included in the whole-program `G1` proof.
2. **Acyclic Layer & Zero-Byte-On-Import Gate:** Static DAG lint verifies strict `L0`→`L5` import order (`L5` imports strictly `L0..L4`; `src/spine.asm` is the sole composition root above `L0`–`L5` importing `L0..L5`) and confirms every module emits `0` bytes outside named `region` blocks.
3. **Binary W^X & PE32+ Header Gate:** Post-build inspector runs the ELF64 W^X gate from **`M0`** (verifying `ruby.exe` has zero `PF_W|PF_X` `PT_LOAD` segments, 4 KiB page separation across `.text`/`.rodata`/`.data`, non-exec `PT_GNU_STACK`, and zero `.got`/`.plt`), while the PE32+ header gate activates at **`M2`** when UEFI bootloaders enter the build (verifying `BOOTX64.EFI`/`BOOTAA64.EFI` carry `Subsystem = 10` plus a valid `.reloc` entry; `02-boot-and-platform.md`, `09-bringup-milestones-and-verification.md`).
4. **Stdlib Isolation Gate:** Rejects imports of `std/simd/*`, `std/os/*`, `std/net/*`, `std/crypto/*`, or `std/slab.asm`'s `region linux`, and verifies zero `std/mem.asm` invocations on MMIO pointers (`03-memory-and-vmm.md`).

### Canonical Build & Check Invocations

```bash
# 1. Whole-program contract, stack_max (<= 12 KiB), no-simd & pin verification
kyogre check src/spine.asm --target sysv_x64,aapcs64 --contracts

# 2. Primary production & CI kernel images (single-image W^X ELF64 + dead-code prune)
kyogre build src/spine.asm --target sysv_x64  --emit bin --prune -o build/ruby-x64.exe
kyogre build src/spine.asm --target aapcs64   --emit bin --prune -o build/ruby-arm64.exe

# 3. Production UEFI PE32+ loaders (100% PIC, Subsystem = 10, minimal .reloc; active from M2)
kyogre build boot/uefi/x86_64.asm  --target sysv_x64 --emit bin --prune -o build/BOOTX64.EFI
kyogre build boot/uefi/aarch64.asm --target aapcs64  --emit bin --prune -o build/BOOTAA64.EFI
```

### Cross-References

- Boot adapters, `std/pe64.asm` UEFI loaders, and direct-boot CI shims: `02-boot-and-platform.md`
- HHDM vs MMIO rules, `std/slab.asm`/`std/arena.asm`, and static `ExFixupTable[]`: `03-memory-and-vmm.md`
- Pinned `CpuLocal[MAX_CPUS]`, `12 KiB` static stack ceiling, and `no_simd` kernel core: `04-arch-hal-traps-and-scheduling.md`
- Milestone gates (`M0`–`M7`) and CI verification harness: `09-bringup-milestones-and-verification.md`
- Zero-dependency simplicity and LOC complexity budget: `10-simplicity-and-complexity-budget.md`
