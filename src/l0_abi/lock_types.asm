// src/l0_abi/lock_types.asm — L0 ABI: Ticket SpinLock, Lock-Order Ranks, SMP Mailboxes (0 bytes emitted)
// Spec: docs/spec/04-arch-hal-traps-and-scheduling.md §5.1, 09-bringup-milestones-and-verification.md §1

// ---- Strict Global Lock-Order Hierarchy (ascending: acquire lower rank before higher) ----
LOCK_RANK_NONE       = 0
LOCK_RANK_JOB        = 1
LOCK_RANK_PROC       = 2
LOCK_RANK_VMSPACE    = 3
LOCK_RANK_VMOBJ      = 4
LOCK_RANK_PORT       = 5
LOCK_RANK_WAITQUEUE  = 6
LOCK_RANK_RUNQUEUE   = 7
LOCK_RANK_PHYS_ALLOC = 8
LOCK_RANK_CONSOLE    = 9
LOCK_ORDER_MAX_DEPTH = 16

// ---- Fair 8-byte Ticket SpinLock ----
struct SpinLock, layout=c
    next:    u32                            // +0x00  next ticket to dispense
    serving: u32                            // +0x04  currently serving ticket
end
assert SpinLock.SIZE == 8
assert SpinLock.next == 0
assert SpinLock.serving == 4

// ---- Per-AP Bootstrap Mailbox (64 bytes = 1 cache line) ----
struct ApBootInfo, layout=c
    cpu_id:       u64                       // +0x00  dense logical CPU id (1..MAX_CPUS-1)
    hw_id:        u64                       // +0x08  LAPIC ID (x64) or full MPIDR affinity (arm64)
    root_hi_pa:   u64                       // +0x10  CR3 (x64) or TTBR1_EL1 (arm64)
    root_lo_pa:   u64                       // +0x18  0 (x64) or identity TTBR0_EL1 (arm64)
    kstack_top:   u64                       // +0x20  VM_GUARD_BOTH AP kernel stack top VA
    cpu_local_va: u64                       // +0x28  &CpuLocal[cpu_id]
    entry_va:     u64                       // +0x30  higher-half ap_entry_high VA
    ack_flag:     u64                       // +0x38  0 -> 1 (high on stack) -> 2 (online + IPI ready)
end
assert ApBootInfo.SIZE == 64
assert ApBootInfo.cpu_id == 0x00
assert ApBootInfo.hw_id == 0x08
assert ApBootInfo.root_hi_pa == 0x10
assert ApBootInfo.root_lo_pa == 0x18
assert ApBootInfo.kstack_top == 0x20
assert ApBootInfo.cpu_local_va == 0x28
assert ApBootInfo.entry_va == 0x30
assert ApBootInfo.ack_flag == 0x38

// ---- Cross-CPU TLB Shootdown Request (32 bytes) ----
TLB_OP_PAGE   = 1
TLB_OP_ALL    = 2

struct TlbShootdownReq, layout=c
    gen:   u64                              // +0x00  monotonic shootdown generation
    op:    u64                              // +0x08  TLB_OP_PAGE or TLB_OP_ALL
    va:    u64                              // +0x10  target VA for TLB_OP_PAGE
    pages: u64                              // +0x18  page count (1..16; >16 promotes to TLB_OP_ALL)
end
assert TlbShootdownReq.SIZE == 32
assert TlbShootdownReq.gen == 0x00
assert TlbShootdownReq.op == 0x08
assert TlbShootdownReq.va == 0x10
assert TlbShootdownReq.pages == 0x18

// ---- Per-CPU Page Magazine Constants (Spec 03 §2) ----
PAGE_MAG_CAP   = 128
PAGE_MAG_BATCH = 32

// ---- Verified L3 -> L4 Device Callback Contracts ----
contract cb_dev_teardown_fn
    callback
    inputs    abi.arg0, cpu
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 384
    stack_net 0
end
contract cb_dev_poll_fn
    callback
    inputs    cpu
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 416
    stack_net 0
end
contract cb_dev_handle_fn
    callback
    inputs    abi.arg0, abi.arg1, abi.arg2, cpu
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 320
    stack_net 0
end

// ---- Verified L1 -> L3/L5 Callback Contracts (zero unproven indirect calls under G0/G1!) ----
// cb_syscall_fn(arg0=sys_num, arg1=tf_ptr, cpu) -> (ret0=val, ret1=err)
if_arch aarch64
contract cb_syscall_fn
    callback
    inputs    abi.arg0, abi.arg1, cpu
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
    stack_max 1792
    stack_net 0
end
elseif_arch x86
contract cb_syscall_fn
    callback
    inputs    abi.arg0, abi.arg1, cpu
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, flags
    stack_max 1792
    stack_net 0
end
end

// cb_user_fault_fn(arg0=reason, arg1=fault_addr, arg2=pc, arg3=sp, arg4=arch_code, cpu) -> noreturn or returns
if_arch aarch64
contract cb_user_fault_fn
    callback
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, cpu
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
    stack_max 640
    stack_net 0
end
elseif_arch x86
contract cb_user_fault_fn
    callback
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, cpu
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 640
    stack_net 0
end
end

// cb_sched_tick_fn(cpu) — called from timer IRQ / need_resched exit to run Job-fair preemption
if_arch aarch64
contract cb_sched_tick_fn
    callback
    inputs    cpu
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
    stack_max 512
    stack_net 0
end
elseif_arch x86
contract cb_sched_tick_fn
    callback
    inputs    cpu
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 512
    stack_net 0
end
end

// cb_ext_irq_fn(arg0=irq_vec_or_intid, cpu) — called from external hardware IRQ before EOI
contract cb_ext_irq_fn
    callback
    inputs    abi.arg0, cpu
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 512
    stack_net 0
end

struct TrapCallbacks, layout=c
    on_syscall:     u64  // advise:callback cb_syscall_fn
    on_user_fault:  u64  // advise:callback cb_user_fault_fn
    on_sched_tick:  u64  // advise:callback cb_sched_tick_fn
    on_resched:     u64  // advise:callback cb_sched_tick_fn
    on_ext_irq:     u64  // advise:callback cb_ext_irq_fn
end
assert TrapCallbacks.SIZE == 40
assert TrapCallbacks.on_ext_irq == 32

// ---- Verified L4 -> L4 Bare-Metal Hardware Driver Callback Contracts (via L5 HwDriversTable) ----
contract cb_hw_nvme_probe_fn
    callback
    inputs    abi.arg0, cpu
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 320
    stack_net 0
end
contract cb_hw_nvme_rw_fn
    callback
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
    stack_max 256
    stack_net 0
end
contract cb_hw_nvme_flush_fn
    callback
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
    stack_max 144
    stack_net 0
end
contract cb_hw_nvme_discard_fn
    callback
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
    stack_max 176
    stack_net 0
end
contract cb_hw_nvme_irq_fn
    callback
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end
contract cb_hw_xhci_probe_fn
    callback
    inputs    abi.arg0, cpu
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 368
    stack_net 0
end
contract cb_hw_xhci_irq_fn
    callback
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
    stack_max 192
    stack_net 0
end
contract cb_hw_xhci_poll_fn
    callback
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
    stack_max 192
    stack_net 0
end
contract cb_hw_e1000e_probe_fn
    callback
    inputs    abi.arg0, cpu
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 384
    stack_net 0
end
contract cb_hw_e1000e_mac_fn
    callback
    inputs    abi.arg0
    outputs   none
    clobbers  abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end
contract cb_hw_e1000e_tx_fn
    callback
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
    stack_max 128
    stack_net 0
end
contract cb_hw_e1000e_rx_fn
    callback
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 96
    stack_net 0
end
contract cb_hw_e1000e_irq_fn
    callback
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.ret0, abi.t0, flags
    stack_max 16
    stack_net 0
end

struct HwDriversTable, layout=c
    nvme_probe:        u64  // +0x00 advise:callback cb_hw_nvme_probe_fn
    nvme_rw:           u64  // +0x08 advise:callback cb_hw_nvme_rw_fn
    nvme_flush:        u64  // +0x10 advise:callback cb_hw_nvme_flush_fn
    nvme_discard:      u64  // +0x18 advise:callback cb_hw_nvme_discard_fn
    nvme_handle_irq:   u64  // +0x20 advise:callback cb_hw_nvme_irq_fn
    xhci_probe:        u64  // +0x28 advise:callback cb_hw_xhci_probe_fn
    xhci_handle_irq:   u64  // +0x30 advise:callback cb_hw_xhci_irq_fn
    xhci_poll_report:  u64  // +0x38 advise:callback cb_hw_xhci_poll_fn
    e1000e_probe:      u64  // +0x40 advise:callback cb_hw_e1000e_probe_fn
    e1000e_get_mac:    u64  // +0x48 advise:callback cb_hw_e1000e_mac_fn
    e1000e_tx:         u64  // +0x50 advise:callback cb_hw_e1000e_tx_fn
    e1000e_rx_pop:     u64  // +0x58 advise:callback cb_hw_e1000e_rx_fn
    e1000e_handle_irq: u64  // +0x60 advise:callback cb_hw_e1000e_irq_fn
end
assert HwDriversTable.SIZE == 104
assert HwDriversTable.nvme_probe == 0x00
assert HwDriversTable.xhci_probe == 0x28
assert HwDriversTable.e1000e_probe == 0x40
assert HwDriversTable.e1000e_handle_irq == 0x60

// ---- Shared L4 VirtIO Ring & Device Record Layouts (0 bytes emitted) ----
VIRTQ_SIZE               = 64               // 64 descs: desc@+0x000, avail@+0x400, used@+0x800 (1 4KiB page)
VIRTQ_AVAIL_OFF          = 0x400
VIRTQ_AVAIL_IDX_OFF      = 0x402
VIRTQ_AVAIL_RING_OFF     = 0x404
VIRTQ_USED_OFF           = 0x800
VIRTQ_USED_IDX_OFF       = 0x802
VIRTQ_USED_RING_OFF      = 0x804
VIRTQ_DESC_F_NEXT        = 1
VIRTQ_DESC_F_WRITE       = 2

struct VirtqState, layout=c
    pa:           u64                       // +0x00 ring physical address
    va:           u64                       // +0x08 ring HHDM VA
    notify:       u32                       // +0x10 queue notify_off
    last_used:    u32                       // +0x14 last observed hardware used.idx
    avail_idx:    u32                       // +0x18 driver avail.idx
    qsize:        u32                       // +0x1C negotiated hardware queue size (1..VIRTQ_SIZE)
end
assert VirtqState.SIZE == 32
assert VirtqState.qsize == 0x1C

struct DevRec, layout=c
    in_use:       u32                       // +0x00
    kind:         u32                       // +0x04 DEV_KIND_*
    vendor_dev:   u32                       // +0x08
    bdf:          u32                       // +0x0C (bus<<8)|(dev<<3)|fn
    offlined:     u32                       // +0x10 1 if permanently wedged / lost (B5)
    wedge_mode:   u32                       // +0x14 0=ok, 1=slow, 2=permanent
    lease_epoch:  u64                       // +0x18 current lease epoch
    cap_bytes:    u64                       // +0x20 capacity bytes / FB size / MTU
    block_bytes:  u32                       // +0x28 512 / FB width
    aux0:         u32                       // +0x2C FB height / features
    aux1:         u32                       // +0x30 FB pitch / MAC lo
    aux2:         u32                       // +0x34 FB bpp / MAC hi
    common_va:    u64                       // +0x38 VirtIO common cfg MMIO VA
    notify_va:    u64                       // +0x40 VirtIO notify cfg MMIO VA
    isr_va:       u64                       // +0x48 VirtIO ISR cfg MMIO VA
    devcfg_va:    u64                       // +0x50 VirtIO device cfg MMIO VA
    notify_mult:  u32                       // +0x58 notify_off_multiplier
    irq_mode:     u32                       // +0x5C bit0=MSIX, bit1=MSI, bit2=INTx, bits15:8=vec/spi
    vq:           VirtqState[2]             // +0x60 VirtIO queue 0 (RX/main) & queue 1 (net TX)
    scratch_pa:   u64                       // +0xA0 4 KiB scratch page PA
    scratch_va:   u64                       // +0xA8 4 KiB scratch page HHDM VA
    fb_pa:        u64                       // +0xB0 GOP framebuffer PA
    fb_va:        u64                       // +0xB8 GOP framebuffer WC VA
    backend:      u32                       // +0xC0 BLK/NET/RNG_BACKEND_*
    reset_caps:   u32                       // +0xC4 PCI_RESET_CAP_* bitmask
    flr_cap_off:  u16                       // +0xC8 PCIe Cap 0x10 offset (0 if none)
    pm_cap_off:   u16                       // +0xCA PCI PM Cap 0x01 offset (0 if none)
    pad_cc:       u32                       // +0xCC alignment padding
end
assert DevRec.SIZE == 208

// ---- Verified L4 Bus Services Table (devices.asm + xhci.asm -> display.asm & input.asm, wired by L5) ----
contract cb_bus_lock_take_fn
    callback
    inputs    cpu
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end
contract cb_bus_lock_release_fn
    callback
    inputs    abi.arg0, cpu
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, flags
    stack_max 64
    stack_net 0
end
contract cb_bus_resolve_sess_fn
    callback
    inputs    abi.arg0
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end
contract cb_bus_port_post_fn
    callback
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, cpu
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
    stack_max 288
    stack_net 0
end
contract cb_bus_virtio_desc_fn
    callback
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   none
    clobbers  abi.t0, flags
    stack_max 0
    stack_net 0
end
contract cb_bus_virtio_kaw_fn
    callback
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
    stack_max 128
    stack_net 0
end
contract cb_bus_virtio_pop_fn
    callback
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end
contract cb_bus_virtio_kick_fn
    callback
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, abi.t1, flags
    stack_max 48
    stack_net 0
end

struct DevBusTable, layout=c
    lock_take:                u64  // +0x00 advise:callback cb_bus_lock_take_fn
    lock_release:             u64  // +0x08 advise:callback cb_bus_lock_release_fn
    resolve_session_locked:   u64  // +0x10 advise:callback cb_bus_resolve_sess_fn
    port_post_completion:     u64  // +0x18 advise:callback cb_bus_port_post_fn
    virtio_desc_set:          u64  // +0x20 advise:callback cb_bus_virtio_desc_fn
    virtio_vq_kick_and_wait:  u64  // +0x28 advise:callback cb_bus_virtio_kaw_fn
    virtio_vq_pop_used:       u64  // +0x30 advise:callback cb_bus_virtio_pop_fn
    virtio_vq_commit_kick:    u64  // +0x38 advise:callback cb_bus_virtio_kick_fn
    xhci_poll_report:         u64  // +0x40 advise:callback cb_hw_xhci_poll_fn
    virtio_vq_kick_and_wait_n: u64 // +0x48 advise:callback cb_bus_virtio_kaw_fn
end
assert DevBusTable.SIZE == 80
assert DevBusTable.lock_take == 0x00
assert DevBusTable.virtio_desc_set == 0x20
assert DevBusTable.xhci_poll_report == 0x40
assert DevBusTable.virtio_vq_kick_and_wait_n == 0x48

// ---- Verified L4 Display Subsystem Callback Contracts (devices.asm -> display.asm, wired by L5) ----
contract cb_disp_gop_init_fn
    callback
    inputs    abi.arg0, abi.arg1, cpu
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 320
    stack_net 0
end
contract cb_disp_gpu_probe_fn
    callback
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 256
    stack_net 0
end
contract cb_disp_import_fn
    callback
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 48
    stack_net 0
end
contract cb_disp_modeset_fn
    callback
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
    stack_max 288
    stack_net 0
end
contract cb_disp_present_fn
    callback
    inputs    abi.arg0, abi.arg1, abi.arg2, cpu
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 1024
    stack_net 0
end
contract cb_disp_teardown_fn
    callback
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 256
    stack_net 0
end
contract cb_disp_reset_fn
    callback
    inputs    none
    outputs   none
    clobbers  abi.t0, abi.t1
    stack_max 0
    stack_net 0
end
contract cb_disp_gpu_check_events_fn
    callback
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 256
    stack_net 0
end
contract cb_disp_release_backing_fn
    callback
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 256
    stack_net 0
end
contract cb_disp_get_edid_fn
    callback
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end

struct DisplayTable, layout=c
    gop_init:                u64  // +0x00 advise:callback cb_disp_gop_init_fn
    gpu_probe_locked:        u64  // +0x08 advise:callback cb_disp_gpu_probe_fn
    import_backing_locked:   u64  // +0x10 advise:callback cb_disp_import_fn
    modeset_locked:          u64  // +0x18 advise:callback cb_disp_modeset_fn
    submit_present:          u64  // +0x20 advise:callback cb_disp_present_fn
    teardown_proc_locked:    u64  // +0x28 advise:callback cb_disp_teardown_fn
    gpu_reset_state_locked:  u64  // +0x30 advise:callback cb_disp_reset_fn
    gpu_check_events_locked: u64  // +0x38 advise:callback cb_disp_gpu_check_events_fn
    release_backing_locked:  u64  // +0x40 advise:callback cb_disp_release_backing_fn
    get_edid_locked:         u64  // +0x48 advise:callback cb_disp_get_edid_fn
end
assert DisplayTable.SIZE == 80
assert DisplayTable.gop_init == 0x00
assert DisplayTable.submit_present == 0x20
assert DisplayTable.gpu_reset_state_locked == 0x30
assert DisplayTable.gpu_check_events_locked == 0x38
assert DisplayTable.release_backing_locked == 0x40
assert DisplayTable.get_edid_locked == 0x48

// ---- Verified L4 Input Subsystem Callback Contracts (devices.asm -> input.asm, wired by L5) ----
contract cb_in_ps2_init_fn
    callback
    inputs    none
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 96
    stack_net 0
end
contract cb_in_vclassify_fn
    callback
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
    stack_max 80
    stack_net 0
end
contract cb_in_vregister_fn
    callback
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
    stack_max 128
    stack_net 0
end
contract cb_in_poll_fn
    callback
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 272
    stack_net 0
end
contract cb_in_sat_fn
    callback
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
    stack_max 48
    stack_net 0
end
contract cb_in_snap_fn
    callback
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end
contract cb_in_ack_fn
    callback
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end
contract cb_in_peek_fn
    callback
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end
contract cb_in_adv_fn
    callback
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

struct InputTable, layout=c
    ps2_init:              u64  // +0x00 advise:callback cb_in_ps2_init_fn
    virtio_classify:       u64  // +0x08 advise:callback cb_in_vclassify_fn
    virtio_register:       u64  // +0x10 advise:callback cb_in_vregister_fn
    poll_locked:           u64  // +0x18 advise:callback cb_in_poll_fn
    inject_sat_locked:     u64  // +0x20 advise:callback cb_in_sat_fn
    build_snapshot_locked: u64  // +0x28 advise:callback cb_in_snap_fn
    ack_snapshot_locked:   u64  // +0x30 advise:callback cb_in_ack_fn
    peek_ring_locked:      u64  // +0x38 advise:callback cb_in_peek_fn
    advance_tail_locked:   u64  // +0x40 advise:callback cb_in_adv_fn
end
assert InputTable.SIZE == 72
assert InputTable.ps2_init == 0x00
assert InputTable.poll_locked == 0x18
assert InputTable.advance_tail_locked == 0x40
