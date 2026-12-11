// src/l0_abi/mm_types.asm — L0 ABI: VMM protection/flags, PageFrame, PMM constants (0 bytes emitted)
// Spec: docs/spec/03-memory-and-vmm.md §2–§4

// ---- Protection Bits (VmMapFlags.prot) ----
VM_PROT_READ            = 0x01
VM_PROT_WRITE           = 0x02
VM_PROT_EXEC            = 0x04

// ---- Mapping & Admission Flags ----
VM_FIXED                = 0x0001
VM_RESERVE_ONLY         = 0x0002
VM_GUARD_LOW            = 0x0004
VM_GUARD_HIGH           = 0x0008
VM_GUARD_BOTH           = 0x000c
VM_HUGE_HINT            = 0x0010
VM_HUGE_REQUIRE         = 0x0020
VM_SHARED               = 0x0040
VM_POPULATE             = 0x0080

// ---- VmObj Kinds & Flags ----
VMO_KIND_ANON           = 1
VMO_KIND_FILE_RO        = 2
VMO_KIND_MMIO           = 3
VMO_F_SEALED_EXEC       = 1 << 0
VMO_F_SEALED_RO         = 1 << 1
VMO_F_RING_PINNED       = 1 << 2
VMO_F_MMIO_WC           = 1 << 3
VMO_SEAL_FLAG_READ_ONLY = 1 << 0

// ---- Guarded Kernel Stack Slot Geometry (64 KiB slot) ----
KSTACK_SLOT_BYTES       = 0x10000          // 64 KiB total slot
KSTACK_GUARD_LOW_BYTES  = 0x1000           // 4 KiB unmapped bottom guard [slot+0x0000..+0x1000)
KSTACK_MAPPED_BYTES     = 0x4000           // 16 KiB mapped RW+NX stack [slot+0x1000..+0x5000)
KSTACK_TOP_OFF          = 0x5000           // initial SP = slot + 0x5000 (44 KiB high guard above)
KSTACK_PROOF_MAX        = 12288            // <= 12 KiB static proof ceiling (G1)

// ---- PMM Buddy Geometry (Order 0..10: 4 KiB .. 4 MiB) ----
PMM_MAX_ORDER           = 10
PMM_NUM_ORDERS          = 11
PMM_RESERVE_MIN_BYTES   = 0x01000000       // 16 MiB floor
PMM_RESERVE_MAX_BYTES   = 0x08000000       // 128 MiB cap

// ---- PageFrame States ----
PF_STATE_FREE           = 0
PF_STATE_ALLOC_KERN     = 1
PF_STATE_ALLOC_SLAB     = 2
PF_STATE_VMO_BACKING    = 3
PF_STATE_PTABLE         = 4
PF_STATE_QUARANTINED    = 5
PF_STATE_RESERVED       = 6                // withheld boot/ACPI/kernel/hole frame

// ---- PageFrame Flags ----
PF_F_ZEROED             = 1 << 0
PF_F_HUGE_HEAD          = 1 << 1
PF_F_KERN_RESERVE       = 1 << 2
PF_F_QUARANTINED        = 1 << 3
PF_F_IN_MAG             = 1 << 4
PF_F_EXEC_SEALED        = 1 << 5
PF_F_ATTR_NC            = 1 << 6

struct VmMapFlags, layout=c
    prot:        u32
    flags:       u32
    guard_pages: u32
    align_shift: u8
    mem_attr:    u8
    pad:         u8[2]
end
assert VmMapFlags.SIZE == 16

// ---- Sparse PageFrame Descriptor (32 bytes; 2 per 64 B cache line, 128 per 4 KiB page) ----
struct PageFrame, layout=c
    link_next_or_owner: u64
    link_prev_or_meta:  u64
    ref_count:          u32
    pin_count:          u32
    state:              u8
    order:              u8
    numa_node:          u8
    cpu_mag:            u8
    flags:              u32
end
assert PageFrame.SIZE == 32
assert PageFrame.link_next_or_owner == 0x00
assert PageFrame.link_prev_or_meta == 0x08
assert PageFrame.ref_count == 0x10
assert PageFrame.pin_count == 0x14
assert PageFrame.state == 0x18
assert PageFrame.order == 0x19
assert PageFrame.numa_node == 0x1a
assert PageFrame.cpu_mag == 0x1b
assert PageFrame.flags == 0x1c
