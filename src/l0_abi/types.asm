// src/l0_abi/types.asm — L0 ABI: shared 48-bit VA map, capabilities & common types (0 bytes emitted)
// Spec: docs/spec/01-architecture-and-objects.md, 03-memory-and-vmm.md, 09-bringup-milestones-and-verification.md

// ---- Paging Geometry (4 KiB base granule) ----
PAGE_SIZE               = 4096
PAGE_SHIFT              = 12
PAGE_MASK               = 0xfffffffffffff000
PAGE_OFFSET_MASK        = 0xfff
CACHE_LINE_SIZE         = 64

// ---- Shared 48-Bit Canonical Virtual Address Layout (x86_64 & aarch64) ----
USER_NULL_GUARD_END     = 0x0000000000010000
USER_SPACE_END          = 0x00007fffffff0000
SYSPAGE_VA              = 0x00007fffffff0000
RUBY_HHDM_BASE          = 0xffff880000000000
RUBY_HHDM_LIMIT         = 0x0000400000000000   // 64 TiB exclusive PA cap for HHDM
RUBY_MMIO_BASE          = 0xffffc80000000000
RUBY_EARLY_UART_VA      = 0xffffc80000000000   // Fixed early UART MMIO page (Device-nGnRnE / UC)
RUBY_PAGEFRAME_BASE     = 0xffffd00000000000
RUBY_VMALLOC_BASE       = 0xffffd80000000000
RUBY_KSTACK_BASE        = 0xfffff00000000000
RUBY_KERNEL_VBASE       = 0xffffffff80000000

// ---- Architecture IDs ----
ARCH_ID_X86_64          = 1
ARCH_ID_AARCH64         = 2

// ---- Logical Memory Attribute Classes (MAIR_EL1 / IA32_PAT parity) ----
MEM_ATTR_WB             = 0
MEM_ATTR_WC             = 1
MEM_ATTR_UC             = 2

// ---- 12 Public Kernel Object Types ----
OBJ_JOB                 = 1
OBJ_PROC                = 2
OBJ_THREAD              = 3
OBJ_VMSPACE             = 4
OBJ_VMOBJ               = 5
OBJ_DMABUF              = 6
OBJ_CHANNEL_END         = 7
OBJ_BYTE_STREAM         = 8
OBJ_PORT                = 9
OBJ_DIR                 = 10   // retired (reserved; legacy in-kernel GFS removed)
OBJ_FILE                = 11   // retired (reserved; legacy in-kernel GFS removed)
OBJ_DEVICE              = 12
KERNEL_OBJECT_TYPES     = 12

// ---- Capability Handle (8 bytes) ----
struct Handle
    slot_idx: u32
    gen:      u32
end
assert Handle.SIZE == 8
assert Handle.slot_idx == 0
assert Handle.gen == 4

HANDLE_INVALID_U64      = 0

// ---- Capability Rights Bitmasks ----
RIGHT_DUP               = 1 << 0
RIGHT_TRANSFER          = 1 << 1
RIGHT_WAIT              = 1 << 2
RIGHT_READ              = 1 << 3
RIGHT_WRITE             = 1 << 4
RIGHT_MAP               = 1 << 5
RIGHT_EXEC              = 1 << 6
RIGHT_INSPECT           = 1 << 7
RIGHT_CONTROL           = 1 << 8

RIGHT_SPAWN             = 1 << 16
RIGHT_KILL              = 1 << 17
RIGHT_ENUMERATE         = 1 << 18
RIGHT_FLUSH             = 1 << 19
RIGHT_DMA               = 1 << 20
RIGHT_MODESET           = 1 << 21
RIGHT_ALL               = 0x003fffff

// ---- Deterministic QEMU / ktest Exit Codes ----
KTEST_EXIT_PASS         = 0x10   // x86_64 isa-debug-exit 0xF4 -> raw host status 33
KTEST_EXIT_FAIL         = 0x11   // x86_64 isa-debug-exit 0xF4 -> raw host status 35
KTEST_EXIT_PANIC        = 0x12   // x86_64 isa-debug-exit 0xF4 -> raw host status 37
