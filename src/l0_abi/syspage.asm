// src/l0_abi/syspage.asm — L0 ABI: RubySysPage read-only clock & platform page (0 bytes emitted)
// Spec: docs/spec/05-syscall-abi-ports-and-ipc.md §4

SYSPAGE_MAGIC                = 0x3130505359425552   // "RUBYSP01" (LE)
SYSPAGE_ABI_VERSION          = 1
SYSPAGE_CLOCK_USERSPACE_SAFE = 1 << 0
SYSPAGE_BOOT_VERBOSE         = 1 << 0               // --verbose or --ktest: plain sequential stdout logs
SYSPAGE_BOOT_TUI             = 1 << 1               // interactive dynamic ANSI boot TUI active

struct RubySysPage
    // Cache Line 0 (0x00..0x3F): Immutable boot & topology metadata
    magic:           u64
    abi_version:     u32
    arch_id:         u32
    page_size:       u32
    page_shift:      u32
    cpu_count:       u32
    pad0:            u32
    cpu_features:    u64
    mem_total_bytes: u64
    boot_flags:      u32                            // +0x30 SYSPAGE_BOOT_*
    pad1:            u32                            // +0x34
    reserved0:       u8[8]                          // +0x38
    // Cache Line 1 (0x40..0x7F): SeqLock-guarded monotonic clock calibration
    clock_seq:       u32
    clock_flags:     u32
    tsc_or_cnt_base: u64
    mono_base_ns:    u64
    clock_mult:      u32
    clock_shift:     u32
    reserved1:       u8[32]
end
assert RubySysPage.SIZE == 128
assert RubySysPage.magic == 0x00
assert RubySysPage.abi_version == 0x08
assert RubySysPage.arch_id == 0x0c
assert RubySysPage.page_size == 0x10
assert RubySysPage.page_shift == 0x14
assert RubySysPage.cpu_count == 0x18
assert RubySysPage.cpu_features == 0x20
assert RubySysPage.mem_total_bytes == 0x28
assert RubySysPage.boot_flags == 0x30
assert RubySysPage.clock_seq == 0x40
assert RubySysPage.clock_flags == 0x44
assert RubySysPage.tsc_or_cnt_base == 0x48
assert RubySysPage.mono_base_ns == 0x50
assert RubySysPage.clock_mult == 0x58
assert RubySysPage.clock_shift == 0x5c
