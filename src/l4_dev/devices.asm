// src/l4_dev/devices.asm — L4 DEV: PCIe ECAM, DEV_KIND_PCI_RAW, Modern VirtIO 1.x, DmaBuf/B5, Block & Net
// Display (UEFI GOP + VirtIO-GPU) lives in src/l4_dev/display.asm; Input seat (PS/2 + VirtIO-Input + xHCI HID) lives in src/l4_dev/input.asm.
// Spec: docs/spec/05, 06, 07, 09

import "std/mem.asm" as smem
import "std/atomic.asm" as atom
import "l0/errors.asm" as err
import "l0/types.asm" as typ
import "l0/boot_info.asm" as bi
import "l0/mm_types.asm" as mm
import "l0/trap_types.asm" as tt
import "l0/lock_types.asm" as lt
import "l0/sys_types.asm" as st
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/platform_types.asm" as pt
import "l1/mmio.asm" as mmio
import "l1/platform.asm" as plat
import "l1/timer.asm" as timer
import "l1/irq.asm" as irq
import "l1/uaccess.asm" as uacc
import "l1/lock.asm" as lck
import "l1/serial.asm" as serial
import "l1/boot_tui.asm" as btui
import "l1/rtc_rng.asm" as rtc_rng
import "l2/pmm.asm" as pmm
import "l2/vmm.asm" as vmm
import "l3/iommu.asm" as iommu
import "l3/core.asm" as core

if_arch x86
    PCI_MMIO_BUMP_INIT = 0xc0000000
    PCI_MMIO_BUMP_SIZE = 0x20000000
    PCI_HAS_LEGACY_PIO = 1
    DEV_IS_ARM64       = 0
    DEV_RESCHED_VEC    = tt.VEC_RESCHED_X64
    DEV_UART_IRQ_ID    = tt.VEC_COM1_X64
elseif_arch aarch64
    PCI_MMIO_BUMP_INIT = 0x10000000
    PCI_MMIO_BUMP_SIZE = 0x2eff0000
    PCI_HAS_LEGACY_PIO = 0
    DEV_IS_ARM64       = 1
    DEV_RESCHED_VEC    = tt.SGI_RESCHED_A64
    DEV_UART_IRQ_ID    = tt.SPI_PL011_A64
end

// ---- PCI & Modern VirtIO 1.x / Bare-Metal Constants ----
PCI_VENDOR_VIRTIO        = 0x1af4
PCI_VENDOR_INTEL         = 0x8086
PCI_DEV_NET_LEGACY       = 0x1000
PCI_DEV_BLK_LEGACY       = 0x1001
PCI_DEV_RNG_LEGACY       = 0x1005
PCI_DEV_NET_MODERN       = 0x1041
PCI_DEV_BLK_MODERN       = 0x1042
PCI_DEV_RNG_MODERN       = 0x1044
PCI_DEV_GPU_MODERN       = 0x1050
PCI_DEV_INPUT_MODERN     = 0x1052

BLK_BACKEND_VIRTIO       = 0
BLK_BACKEND_NVME         = 1
NET_BACKEND_VIRTIO       = 0
NET_BACKEND_E1000E       = 1
RNG_BACKEND_VIRTIO       = 0
RNG_BACKEND_HW           = 1

IN_READ_MAX              = 16

VIRTIO_CAP_COMMON_CFG    = 1
VIRTIO_CAP_NOTIFY_CFG    = 2
VIRTIO_CAP_ISR_CFG       = 3
VIRTIO_CAP_DEVICE_CFG    = 4

VIRTIO_ST_ACK            = 1
VIRTIO_ST_DRIVER         = 2
VIRTIO_ST_DRIVER_OK      = 4
VIRTIO_ST_FEATURES_OK    = 8

VIRTQ_SIZE               = lt.VIRTQ_SIZE
VIRTQ_AVAIL_OFF          = lt.VIRTQ_AVAIL_OFF
VIRTQ_AVAIL_IDX_OFF      = lt.VIRTQ_AVAIL_IDX_OFF
VIRTQ_AVAIL_RING_OFF     = lt.VIRTQ_AVAIL_RING_OFF
VIRTQ_USED_OFF           = lt.VIRTQ_USED_OFF
VIRTQ_USED_IDX_OFF       = lt.VIRTQ_USED_IDX_OFF
VIRTQ_USED_RING_OFF      = lt.VIRTQ_USED_RING_OFF
VIRTQ_DESC_F_NEXT        = lt.VIRTQ_DESC_F_NEXT
VIRTQ_DESC_F_WRITE       = lt.VIRTQ_DESC_F_WRITE

VIRTIO_BLK_T_IN          = 0
VIRTIO_BLK_T_OUT         = 1
VIRTIO_BLK_T_FLUSH       = 4
VIRTIO_BLK_T_DISCARD     = 11

MAX_DEV_SLOTS            = 128              // 1..127 (idx 0 unused)
MAX_PCI_RAW              = 128              // discovered PCIe endpoints for DEV_KIND_PCI_RAW
MAX_DMABUFS              = 512
MAX_DEV_SESSIONS         = 128              // per-open handle session recording lease_epoch!

PCI_MSI_VEC_BASE         = tt.VEC_PCI_MSI_BASE_X64
PCI_MSI_VEC_MAX          = tt.VEC_EXT_MAX_X64
PCI_MSI_VEC_COUNT        = PCI_MSI_VEC_MAX - PCI_MSI_VEC_BASE + 1
assert PCI_MSI_VEC_COUNT <= 192

// ---- Per-Open Device Session (56 bytes, OBJ_DEVICE handle points here!) ----
struct DevSession, layout=c
    in_use:           u32                   // +0x00
    dev_idx:          u32                   // +0x04 index into devs_pool (1..31)
    owner_proc:       u32                   // +0x08
    has_lease:        u32                   // +0x0C 1 if lease-bound
    lease_epoch:      u64                   // +0x10 captured lease epoch
    flags:            u64                   // +0x18
    scope_base_bytes: u64                   // +0x20 partition LBA scope base (0 = full device)
    scope_len_bytes:  u64                   // +0x28 partition LBA scope len (0 = full device)
    ref_count:        u32                   // +0x30 handle reference count
    pad_34:           u32                   // +0x34 reserved alignment pad
end
assert DevSession.SIZE == 56

// ---- Kernel DmaBuf Record (80 bytes, OBJ_DMABUF handle points here!) ----
struct DmaBufRec, layout=c
    in_use:       u32                       // +0x00
    owner_proc:   u32                       // +0x04
    vmo_idx:      u32                       // +0x08
    dev_idx:      u32                       // +0x0C bound DevRec index
    dir:          u32                       // +0x10 DMA_DIR_*
    pinned:       u32                       // +0x14 1 while frames pinned in PMM
    quarantined:  u32                       // +0x18 1 if B5 quarantined
    num_pages:    u32                       // +0x1C
    start_page:   u64                       // +0x20
    len_bytes:    u64                       // +0x28
    pages_pa_va:  u64                       // +0x30 HHDM VA of VmObj's u64[] PA array
    first_pa:     u64                       // +0x38 cached first backing PA (for inspection)
    ref_count:    u32                       // +0x40 handle reference count
    iommu_dom_id: u32                       // +0x44 active IOMMU domain ID (0 = identity/none)
    iova_base:    u64                       // +0x48 non-identity IOVA base (>= 0x1000_0000) or 0
end
assert DmaBufRec.SIZE == 80

MAX_NET_RX_SLOTS         = 32               // max 2-desc RX slots in 64-entry VirtIO RX ring
struct NetRxSlot, layout=c
    in_use:       u32                       // +0x00
    owner_proc:   u32                       // +0x04
    port_idx:     u32                       // +0x08
    head_desc:    u32                       // +0x0C (slot * 2)
    user_key:     u64                       // +0x10
    req_id:       u64                       // +0x18
    dev_idx:      u32                       // +0x20 bound DevRec index
    pad:          u32                       // +0x24 alignment padding
end
assert NetRxSlot.SIZE == 40

// ---- Discovered PCIe Endpoint Record for Userspace Microdrivers (184 bytes) ----
struct PciRawRec, layout=c
    in_use:       u32                       // +0x00
    bdf:          u32                       // +0x04 (bus<<8)|(dev<<3)|func
    vendor_dev:   u32                       // +0x08 (dev_id<<16)|vendor_id
    class_rev:    u32                       // +0x0C PCI reg 0x08
    bar_pa:       u64[6]                    // +0x10 BAR0..BAR5 physical base
    bar_size:     u64[6]                    // +0x40 BAR0..BAR5 byte size (0 if unused)
    bar_flags:    u32[6]                    // +0x70 bit0=IO, bit1=64bit, bit2=prefetchable
    irq_vec:      u32                       // +0x88 routed vector (x86) or SPI (arm64)
    irq_is_level: u32                       // +0x8C 1 if level-triggered INTx/SPI
    irq_masked:   u32                       // +0x90 1 if masked awaiting DEV_OP_PCI_IRQ_ACK
    irq_count:    u32                       // +0x94 delivered IRQ count
    reset_caps:   u32                       // +0x98 PCI_RESET_CAP_*
    flr_cap_off:  u16                       // +0x9C PCIe Cap 0x10 offset
    pm_cap_off:   u16                       // +0x9E PCI PM Cap 0x01 offset
    kernel_didx:  u32                       // +0xA0 kernel DevRec index owning this BDF (0 if none)
    raw_didx:     u32                       // +0xA4 DEV_KIND_PCI_RAW DevRec index (0 until opened)
    claimed_raw:  u32                       // +0xA8 1 if exclusively claimed by raw userspace driver
    owner_sidx:   u32                       // +0xAC DevSession index holding exclusive raw claim
    iommu_dom_id: u32                       // +0xB0 isolated hardware IOMMU domain ID (0 if none)
    iommu_pad:    u32                       // +0xB4 alignment padding
end
assert PciRawRec.SIZE == 184

region rodata
    str_dev_blk:  byte "[DEV] Modern VirtIO-Blk online (cap_sectors=", 0
    str_dev_rng:  byte "[DEV] Modern VirtIO-Rng online\n", 0
    str_dev_net:  byte "[DEV] Modern VirtIO-Net online\n", 0
    str_dev_nvme: byte "[DEV] Bare-metal NVMe online (cap_sectors=", 0
    str_dev_xhci: byte "[DEV] Bare-metal xHCI USB 3.0 online (hid_devs=", 0
    str_dev_e1000e: byte "[DEV] Bare-metal Intel e1000e online\n", 0
    str_dev_hw_rng: byte "[DEV] Bare-metal CSPRNG RNG online\n", 0
    str_iommu_rng:  byte "[IOMMU-DMA] VirtIO-Rng non-identity IOVA=", 0
    str_iommu_pa:   byte " host_pa=", 0
    str_iommu_ent:  byte " entropy0=", 0
    str_iommu_nl:   byte "\n", 0
    str_rparen:   byte ")\n", 0

    // Portable bit mask table (1 << 0 .. 1 << 31) eliminating arch-specific variable shifts
    align 4
    bit32_lut:
        dword 0x00000001, 0x00000002, 0x00000004, 0x00000008, 0x00000010, 0x00000020, 0x00000040, 0x00000080
        dword 0x00000100, 0x00000200, 0x00000400, 0x00000800, 0x00001000, 0x00002000, 0x00004000, 0x00008000
        dword 0x00010000, 0x00020000, 0x00040000, 0x00080000, 0x00100000, 0x00200000, 0x00400000, 0x00800000
        dword 0x01000000, 0x02000000, 0x04000000, 0x08000000, 0x10000000, 0x20000000, 0x40000000, 0x80000000
end

region bss, nobits, align=64
    dev_lock:           reserve u8[lt.SpinLock.SIZE]
    pci_ecam_enabled:   reserve u32
    pci_ecam_bus_start: reserve u32
    pci_ecam_bus_end:   reserve u32
    pci_ecam_pad:       reserve u32
    pci_ecam_pa:        reserve u64
    pci_ecam_bus_va:    reserve u64[256]
    pci_mmio_bump:      reserve u64
    pci_mmio_end:       reserve u64
    dev_count:         reserve u32
    dev_blk_idx:       reserve u32
    dev_rng_idx:       reserve u32
    dev_net_idx:       reserve u32
    dev_disp_idx:      reserve u32
    dev_in_idx:        reserve u32
    dev_telem_idx:     reserve u32
    dev_input_active:  reserve u32          // 1 when VirtIO-Input or PS/2 input source is active
    in_lease_sidx:     reserve u32          // session idx holding active DEV_KIND_INPUT lease (0 if none)
    disp_lease_sidx:   reserve u32          // session idx holding active DEV_KIND_DISPLAY lease (0 if none)
    disp_cfg_pending:  reserve u32          // atomic flag set when VirtIO-GPU reports VIRTIO_GPU_EVENT_DISPLAY
    dev_last_quar_pa:  reserve u64          // records last quarantined PA for B5 verification
    devs_pool:         reserve u8[MAX_DEV_SLOTS * lt.DevRec.SIZE]
    pci_raw_count:     reserve u32
    pci_raw_pad:       reserve u32
    pci_raw_pool:      reserve u8[MAX_PCI_RAW * PciRawRec.SIZE]
    sessions_pool:     reserve u8[MAX_DEV_SESSIONS * DevSession.SIZE]
    dmabufs_pool:      reserve u8[MAX_DMABUFS * DmaBufRec.SIZE]
    // Per-probe BAR VA cache (6 BARs)
    probe_bar_va:      reserve u64[6]
    net_rx_slots:      reserve u8[MAX_NET_RX_SLOTS * NetRxSlot.SIZE]
    net_rx_dma:        reserve u32[MAX_NET_RX_SLOTS]
    net_rx_fpa:        reserve u64[MAX_NET_RX_SLOTS]
    net_rx_flen:       reserve u32[MAX_NET_RX_SLOTS]
    dev_ext_irq_total: reserve u64          // total external hardware IRQs handled by dev_on_ext_irq
    dev_irq_pending:   reserve u32          // atomic flag set when dev_on_ext_irq saw dev_lock contended
    dev_irq_enabled:   reserve u32          // 1 once any hardware device IRQ is active
    pci_irq_pad:       reserve u32
    pci_msi_vec_bitmap: reserve u64[3]      // 192-bit x86_64 PCI MSI/MSI-X vector allocator [PCI_MSI_VEC_BASE..PCI_MSI_VEC_MAX]
    hw_drivers_ptr:    reserve u64          // L5-registered HwDriversTable* (NVMe, xHCI, e1000e)
    disp_drv_ptr:      reserve u64          // L5-registered DisplayTable* (display.asm)
    input_drv_ptr:     reserve u64          // L5-registered InputTable* (input.asm)
    nvme_online:       reserve u32          // 1 when bare-metal NVMe controller is online
    xhci_online:       reserve u32          // 1 when bare-metal xHCI USB 3.0 controller is online
    e1000e_online:     reserve u32          // 1 when bare-metal Intel e1000e NIC is online
    xhci_bdf:          reserve u32          // PCI BDF of kernel-owned bare-metal xHCI controller
    xhci_irq_vec:      reserve u32          // routed x86_64 MSI vector of kernel-owned xHCI controller (0 if none)
    hw_pad:            reserve u32
    // Real inline block/network I/O telemetry counters (protected by dev_lock)
    telem_blk_read_bytes:  reserve u64
    telem_blk_write_bytes: reserve u64
    telem_blk_ops:         reserve u64
    telem_net_rx_bytes:    reserve u64
    telem_net_tx_bytes:    reserve u64
    telem_net_rx_pkts:     reserve u64
    telem_net_tx_pkts:     reserve u64
end

region text
    // dev_set_hw_drivers(arg0=tbl_ptr) — L5 registers HwDriversTable* (NVMe, xHCI, e1000e) at boot
    align 4
    contract dev_set_hw_drivers
        inputs    abi.arg0
        outputs   none
        clobbers  abi.t0
        stack_max 0
        stack_net 0
    end
    dev_set_hw_drivers:
        do
            let ptr @ abi.arg0, t0 @ abi.t0
            addr @t0, hw_drivers_ptr
            mem64[t0] = ptr
            ret
        end

    // dev_set_display(arg0=tbl_ptr) — L5 registers DisplayTable* (display.asm) at boot
    align 4
    contract dev_set_display
        inputs    abi.arg0
        outputs   none
        clobbers  abi.t0
        stack_max 0
        stack_net 0
    end
    dev_set_display:
        do
            let ptr @ abi.arg0, t0 @ abi.t0
            addr @t0, disp_drv_ptr
            mem64[t0] = ptr
            ret
        end

    // dev_set_input(arg0=tbl_ptr) — L5 registers InputTable* (input.asm) at boot
    align 4
    contract dev_set_input
        inputs    abi.arg0
        outputs   none
        clobbers  abi.t0
        stack_max 0
        stack_net 0
    end
    dev_set_input:
        do
            let ptr @ abi.arg0, t0 @ abi.t0
            addr @t0, input_drv_ptr
            mem64[t0] = ptr
            ret
        end

    // ---- Compact Leaf Pool-Slot & Lock Helpers ----
    // Pool-slot leaf helpers take index in abi.t0, return pointer in abi.t0, clobbering only {abi.t0, abi.t1, flags}.
    align 4
    contract dev_slot
        inputs    abi.t0
        outputs   abi.t0
        clobbers  abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    dev_slot:
        do
            let t0 @ abi.t0, t1 @ abi.t1
            movi @t1, lt.DevRec.SIZE
            t0 *= t1
            addr @t1, devs_pool
            t0 += t1
            ret
        end

    align 4
    contract pci_raw_slot
        inputs    abi.t0
        outputs   abi.t0
        clobbers  abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    pci_raw_slot:
        do
            let t0 @ abi.t0, t1 @ abi.t1
            movi @t1, PciRawRec.SIZE
            t0 *= t1
            addr @t1, pci_raw_pool
            t0 += t1
            ret
        end

    align 4
    contract dmabuf_slot
        inputs    abi.t0
        outputs   abi.t0
        clobbers  abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    dmabuf_slot:
        do
            let t0 @ abi.t0, t1 @ abi.t1
            movi @t1, DmaBufRec.SIZE
            t0 *= t1
            addr @t1, dmabufs_pool
            t0 += t1
            ret
        end

    align 4
    contract session_slot
        inputs    abi.t0
        outputs   abi.t0
        clobbers  abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    session_slot:
        do
            let t0 @ abi.t0, t1 @ abi.t1
            movi @t1, DevSession.SIZE
            t0 *= t1
            addr @t1, sessions_pool
            t0 += t1
            ret
        end

    // dev_lock_take(cpu) -> ret0=saved_irq
    align 4
    contract dev_lock_take
        inputs    cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    dev_lock_take:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1
            frame save abi.lr, align 16
                addr @a0, dev_lock
                a1 = lt.LOCK_RANK_PROC
                invoke lck.lock_take
            end
            ret
        end

    // dev_lock_try_take(cpu) -> (ret0=acquired[1/0], ret1=saved_irq) — non-blocking lock acquisition for IRQ context
    align 4
    contract dev_lock_try_take
        inputs    cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    dev_lock_try_take:
        do
            let saved @ abi.s0, a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                // Never violate global lock-order hierarchy
                a0 = lt.LOCK_RANK_PROC
                invoke lck.lock_check_order_only
                if r0 ~= err.OK then
                    r0 = 0
                    r1 = 0
                    goto .done
                end

                // Save & mask local IRQs before atomic try-acquire
                if_arch x86
                    pushfq
                    pop @saved
                    cli
                elseif_arch aarch64
                    mrs @saved, daif
                    msr daifset, 2
                end

                addr @a0, dev_lock
                invoke atom.load_acquire_u64
                t0 = r0
                movi @t1, 0xffffffff
                t0 &= t1                                // lo32 = next
                t1 = r0
                t1 >>= 32                               // hi32 = serving
                if t0 ~= t1 then
                    goto .busy
                end
                t0 += 1
                movi @a2, 0xffffffff
                t0 &= a2
                t1 <<= 32
                a2 = t1
                a2 |= t0                                // desired = (serving << 32) | ((next + 1) & 0xffffffff)
                a1 := r0                                // expected
                addr @a0, dev_lock
                invoke atom.compare_exchange_u64
                if r1 == 0 then
                    goto .busy
                end

                // Acquired! Bump preempt_count and push lock rank
                t0:32 = mem32[cpu + tt.CpuLocal.preempt_count]
                t0:32 += 1
                mem32[cpu + tt.CpuLocal.preempt_count] = t0:32
                a0 = lt.LOCK_RANK_PROC
                invoke lck.lock_order_check_and_push
                r0 = 1
                r1 := saved
                goto .done

            .busy:
                if_arch x86
                    test @saved, (1 << 9)
                    jz .busy_ret
                    sti
                .busy_ret:
                elseif_arch aarch64
                    msr daif, @saved
                end
                r0 = 0
                r1 = 0
            .done:
            end
            ret
        end

    // dev_lock_release(arg0=saved_irq, cpu)
    align 4
    contract dev_lock_release
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, flags
        stack_max 64
        stack_net 0
    end
    dev_lock_release:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0
            frame save abi.lr, align 16
                a1 := a0
                addr @a0, dev_lock
                a2 = lt.LOCK_RANK_PROC
                invoke lck.lock_release
                // If an external IRQ arrived while dev_lock was held, schedule immediate drain & wake peer CPUs!
                addr @a0, dev_irq_pending
                t0:32 = mem32[a0]
                if t0:32 ~= 0 then
                    t0:32 = mem32[cpu + tt.CpuLocal.need_resched]
                    t0:32 += 1
                    mem32[cpu + tt.CpuLocal.need_resched] = t0:32
                    a0 = DEV_RESCHED_VEC
                    invoke timer.timer_send_ipi_all_others
                end
            end
            ret
        end

    // dev_alloc_static_slot(arg0=kind) -> (ret0=dev_idx or 0, ret1=dr)
    // Allocates next DevRec slot in dev_count, stamps in_use=1, kind, lease_epoch=1!
    align 4
    contract dev_alloc_static_slot
        inputs    abi.arg0
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 16
        stack_net 0
    end
    dev_alloc_static_slot:
        do
            let knd @ abi.arg0, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @t1, dev_count
                t0:32 = mem32[t1]
                t0 += 1
                if t0 >=u MAX_DEV_SLOTS then
                    r0 = 0
                    r1 = 0
                else
                    mem32[t1] = t0:32
                    r1 := t0
                    invoke dev_slot
                    mem32[t0 + lt.DevRec.kind] = knd:32
                    t1 = 1
                    mem32[t0 + lt.DevRec.in_use] = t1:32
                    mem64[t0 + lt.DevRec.lease_epoch] = t1
                    r0 := r1
                    r1 := t0
                end
            end
            ret
        end

    // ---- PCIe Config Space Access (Unified ECAM 4 KiB + x86_64 0xCF8/0xCFC PIO fallback) ----
    // pci_cfg_read32(arg0=bdf, arg1=reg) -> ret0=u32
    align 4
    contract pci_cfg_read32
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, flags
        stack_max 32
        stack_net 0
    end
    pci_cfg_read32:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, align 16
                addr @t0, pci_ecam_enabled
                t0:32 = mem32[t0]
                if t0:32 ~= 0 then
                    t0 = a0
                    t0 >>= 8
                    t0 &= 0xff                          // bus
                    addr @a2, pci_ecam_bus_va
                    t0 = mem64[a2 + t0 * 8]
                    if t0 == 0 then
                        movi @r0, 0xffffffff
                    else
                        a0 &= 0xff                      // (dev<<3)|fn
                        a0 <<= 12
                        a1 &= 0xffc                     // full 4 KiB PCIe config space
                        t0 += a0
                        t0 += a1
                        a0 := t0
                        invoke mmio.mmio_read32
                    end
                else
                    t0 = PCI_HAS_LEGACY_PIO
                    if t0 == 0 then
                        movi @r0, 0xffffffff
                    elseif a1 >=u 256 then
                        movi @r0, 0xffffffff
                    else
                        t0 = a0
                        t0 <<= 8
                        a1 &= 0xfc
                        t0 |= a1
                        movi @a1, 0x80000000
                        t0 |= a1
                        a0 = 0xcf8
                        a1 := t0
                        invoke mmio.pio_write32
                        a0 = 0xcfc
                        invoke mmio.pio_read32
                    end
                end
            end
            ret
        end

    // pci_cfg_write32(arg0=bdf, arg1=reg, arg2=val)
    align 4
    contract pci_cfg_write32
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 48
        stack_net 0
    end
    pci_cfg_write32:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @t0, pci_ecam_enabled
                t0:32 = mem32[t0]
                if t0:32 ~= 0 then
                    t0 = a0
                    t0 >>= 8
                    t0 &= 0xff                          // bus
                    addr @t1, pci_ecam_bus_va
                    t0 = mem64[t1 + t0 * 8]
                    if t0 ~= 0 then
                        a0 &= 0xff                      // (dev<<3)|fn
                        a0 <<= 12
                        a1 &= 0xffc                     // full 4 KiB PCIe config space
                        t0 += a0
                        t0 += a1
                        a0 := t0
                        a1 := a2
                        invoke mmio.mmio_write32
                    end
                else
                    t0 = PCI_HAS_LEGACY_PIO
                    if t0 ~= 0 then
                        if a1 <u 256 then
                            t1 := a2
                            t0 = a0
                            t0 <<= 8
                            a1 &= 0xfc
                            t0 |= a1
                            movi @a1, 0x80000000
                            t0 |= a1
                            a0 = 0xcf8
                            a1 := t0
                            invoke mmio.pio_write32
                            a0 = 0xcfc
                            a1 := t1
                            invoke mmio.pio_write32
                        end
                    end
                end
            end
            ret
        end

    // pci_alloc_mmio_bar(arg0=bar_size, arg1=is_64) -> (ret0=pa, ret1=err)
    // Allocates a naturally-aligned BAR range from [pci_mmio_bump, pci_mmio_end) with u64 wraparound
    // and 32-bit BAR truncation guards. Commits pci_mmio_bump only on success.
    align 4
    contract pci_alloc_mmio_bar
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    pci_alloc_mmio_bar:
        do
            let bsz @ abi.arg0, is_64 @ abi.arg1, cur @ abi.arg2, cand @ abi.arg3, next @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if bsz == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            addr @t0, pci_mmio_bump
            cur = mem64[t0]
            t1 = bsz
            t1 -= 1                                     // align_m1 = bsz - 1
            cand = cur
            cand += t1
            if cand <u cur then
                r0 = 0
                r1 = err.ERR_RANGE                      // u64 wraparound on align
                ret
            end
            t1 &= cand
            cand -= t1                                  // cand = naturally aligned PA
            next = cand
            next += bsz
            if next <u cand then
                r0 = 0
                r1 = err.ERR_RANGE                      // u64 wraparound on cand + bsz
                ret
            end
            addr @t1, pci_mmio_end
            t1 = mem64[t1]
            if next >u t1 then
                r0 = 0
                r1 = err.ERR_RANGE                      // exceeds pci_mmio_base + pci_mmio_size
                ret
            end
            if is_64 == 0 then
                movi @t1, 0x100000000
                if next >u t1 then
                    r0 = 0
                    r1 = err.ERR_RANGE                  // 32-bit BAR cannot hold > 0xFFFFFFFF
                    ret
                end
            end
            mem64[t0] = next
            r0 := cand
            r1 = err.OK
            ret
        end

    // pci_map_bar(arg0=dev, arg1=bar_idx, cpu) -> (ret0=va, ret1=err)
    // True 32-bit and 64-bit BAR sizing; uses probed pci_mmio_bump ONLY when BAR is unassigned (0).
    align 4
    contract pci_map_bar
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 384
        stack_net 0
    end
    pci_map_bar:
        do
            let in_d @ abi.arg0, in_b @ abi.arg1
            let dev @ abi.s0, bidx @ abi.s1, breg @ abi.s2, pa @ abi.s3, bsz @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if in_b >=u 6 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(orig_cmd: u64, is_64: u64, sz_lo: u64), align 16
                dev = in_d
                bidx = in_b
                addr @t0, probe_bar_va
                t1 = mem64[t0 + bidx * 8]
                if t1 ~= 0 then
                    r0 := t1
                    r1 = err.OK
                    goto .done
                end

                breg = bidx
                breg <<= 2
                breg += 0x10

                a0 := dev
                a1 := breg
                invoke pci_cfg_read32
                t0 := r0                                // orig_lo
                t1 = t0
                t1 &= 1
                if t1 ~= 0 then                         // I/O BAR unsupported for modern MMIO caps
                    r0 = 0
                    r1 = err.ERR_UNSUPPORTED
                    goto .done
                end
                pa = t0
                movi @t1, 0xfffffff0
                pa &= t1
                t1 = t0
                t1 &= 6                                 // bits 2:1 == 4 -> 64-bit BAR
                a0 = 0
                mem64[stack + frame.is_64] = a0
                if t1 == 4 then
                    if bidx >=u 5 then
                        r0 = 0
                        r1 = err.ERR_INVAL
                        goto .done
                    end
                    a0 = 1
                    mem64[stack + frame.is_64] = a0
                    a0 := dev
                    a1 = breg
                    a1 += 4
                    invoke pci_cfg_read32
                    t0 = r0
                    t0 <<= 32
                    pa |= t0
                end

                // Disable MEM & I/O decode (Command bits 1:0) safely before sizing BAR
                a0 := dev
                a1 = 0x04
                invoke pci_cfg_read32
                mem64[stack + frame.orig_cmd] = r0
                a2 := r0
                movi @t0, 0xfffffffc
                a2 &= t0
                a0 := dev
                a1 = 0x04
                invoke pci_cfg_write32

                // Probe BAR size (both low & high 32-bit registers for 64-bit BARs!)
                a0 := dev
                a1 := breg
                movi @a2, 0xffffffff
                invoke pci_cfg_write32
                t0 = mem64[stack + frame.is_64]
                if t0 ~= 0 then
                    a0 := dev
                    a1 = breg
                    a1 += 4
                    movi @a2, 0xffffffff
                    invoke pci_cfg_write32
                end

                a0 := dev
                a1 := breg
                invoke pci_cfg_read32
                t0 := r0
                movi @t1, 0xfffffff0
                t0 &= t1
                mem64[stack + frame.sz_lo] = t0

                t1 = mem64[stack + frame.is_64]
                if t1 ~= 0 then
                    a0 := dev
                    a1 = breg
                    a1 += 4
                    invoke pci_cfg_read32
                    bsz = r0
                    bsz <<= 32
                    t0 = mem64[stack + frame.sz_lo]
                    bsz |= t0
                    if bsz == 0 then
                        bsz = 0x4000
                    else
                        bsz = ~bsz
                        bsz += 1                        // true 64-bit size = (~mask64) + 1
                    end
                else
                    bsz = mem64[stack + frame.sz_lo]
                    if bsz == 0 then
                        bsz = 0x4000
                    else
                        movi @t0, 0xffffffff
                        t0 -= bsz
                        t0 += 1                         // 32-bit size = (~mask32) + 1
                        bsz := t0
                    end
                end
                movi @t0, typ.PAGE_SIZE
                if bsz <u t0 then
                    bsz := t0
                end
                movi @t0, 0x04000000
                if bsz >u t0 then
                    bsz = t0                            // cap single BAR MMIO window at 64 MiB
                end

                if pa == 0 then
                    // Unassigned BAR: assign naturally-aligned MMIO PA within firmware PCI MMIO window
                    a0 := bsz
                    a1 = mem64[stack + frame.is_64]
                    invoke pci_alloc_mmio_bar
                    if r1 ~= err.OK then
                        goto .bar_alloc_fail
                    end
                    pa := r0
                else
                    // Guard 32-bit BARs against exceeding 0xFFFFFFFF (pa + bsz - 1 <= 0xFFFFFFFF)
                    t0 = mem64[stack + frame.is_64]
                    if t0 == 0 then
                        t1 = pa
                        t1 += bsz
                        if t1 <u pa then
                            goto .bar_alloc_fail
                        end
                        movi @t0, 0x100000000
                        if t1 >u t0 then
                            goto .bar_alloc_fail
                        end
                    end
                end

                // Restore/write BAR low (and high 32 if 64-bit)
                a0 := dev
                a1 := breg
                a2 = pa
                movi @t0, 0xffffffff
                a2 &= t0
                invoke pci_cfg_write32

                t0 = mem64[stack + frame.is_64]
                if t0 ~= 0 then
                    a0 := dev
                    a1 = breg
                    a1 += 4
                    a2 = pa
                    a2 >>= 32
                    invoke pci_cfg_write32
                end

                // Restore Command register with MEM_SPACE (1<<1) | BUS_MASTER (1<<2) | INTX_DISABLE (1<<10)
                a2 = mem64[stack + frame.orig_cmd]
                a2 |= 0x06
                a2 |= (1 << 10)
                a0 := dev
                a1 = 0x04
                invoke pci_cfg_write32

                a0 := pa
                a1 := bsz
                a2 = typ.MEM_ATTR_UC
                invoke vmm.vmm_map_mmio
                if r1 == err.OK then
                    addr @t0, probe_bar_va
                    mem64[t0 + bidx * 8] = r0
                end
                goto .done

            .bar_alloc_fail:
                // Restore original BAR register(s) and PCI Command register cleanly on failure
                a0 := dev
                a1 := breg
                a2 = pa
                movi @t0, 0xffffffff
                a2 &= t0
                invoke pci_cfg_write32
                t0 = mem64[stack + frame.is_64]
                if t0 ~= 0 then
                    a0 := dev
                    a1 = breg
                    a1 += 4
                    a2 = pa
                    a2 >>= 32
                    invoke pci_cfg_write32
                end
                a0 := dev
                a1 = 0x04
                a2 = mem64[stack + frame.orig_cmd]
                invoke pci_cfg_write32
                r0 = 0
                r1 = err.ERR_RANGE
            .done:
            end
            ret
        end

    // pci_msi_alloc_vec_locked() -> ret0=vec (PCI_MSI_VEC_BASE..PCI_MSI_VEC_MAX) or 0 if exhausted / aarch64
    align 4
    contract pci_msi_alloc_vec_locked
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    pci_msi_alloc_vec_locked:
        do
            let idx @ abi.arg1, widx @ abi.arg2, bidx @ abi.arg3, mask @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            t0 = DEV_IS_ARM64
            if t0 ~= 0 then
                r0 = 0
                ret
            end

            idx = 0
            while idx <u PCI_MSI_VEC_COUNT do
                widx = idx
                widx >>= 6                              // word index 0..2
                bidx = idx
                bidx &= 63                              // bit index 0..63
                if bidx <u 32 then
                    addr @t0, bit32_lut
                    mask:32 = mem32[t0 + bidx * 4]
                else
                    bidx -= 32
                    addr @t0, bit32_lut
                    mask:32 = mem32[t0 + bidx * 4]
                    mask <<= 32
                end
                addr @t0, pci_msi_vec_bitmap
                t1 = mem64[t0 + widx * 8]
                r0 = t1
                r0 &= mask
                if r0 == 0 then
                    t1 |= mask
                    mem64[t0 + widx * 8] = t1
                    r0 = idx
                    r0 += PCI_MSI_VEC_BASE
                    ret
                end
                idx += 1
            end
            r0 = 0
            ret
        end

    // pci_msi_free_vec_locked(arg0=vec) — returns an x86_64 MSI/MSI-X vector to pci_msi_vec_bitmap
    align 4
    contract pci_msi_free_vec_locked
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    pci_msi_free_vec_locked:
        do
            let vec @ abi.arg0, widx @ abi.arg1, bidx @ abi.arg2, mask @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1

            t0 = DEV_IS_ARM64
            if t0 ~= 0 then
                ret
            end
            if vec <u PCI_MSI_VEC_BASE then
                ret
            end
            if vec >u PCI_MSI_VEC_MAX then
                ret
            end
            vec -= PCI_MSI_VEC_BASE
            widx = vec
            widx >>= 6
            bidx = vec
            bidx &= 63
            if bidx <u 32 then
                addr @t0, bit32_lut
                mask:32 = mem32[t0 + bidx * 4]
            else
                bidx -= 32
                addr @t0, bit32_lut
                mask:32 = mem32[t0 + bidx * 4]
                mask <<= 32
            end
            mask = ~mask
            addr @t0, pci_msi_vec_bitmap
            t1 = mem64[t0 + widx * 8]
            t1 &= mask
            mem64[t0 + widx * 8] = t1
            ret
        end

    // pci_setup_interrupt(arg0=bdf, arg1=vector, arg2=is_virtio, arg3=common_cfg_va, cpu) -> ret0=irq_mode
    // x86_64: prefers MSI-X (0x11) then MSI (0x05) with INTX_DISABLE=1; returns (1=MSIX | 2=MSI) | (vec << 8).
    // aarch64: routes swizzled PCIe INTx SPI (35..38) via GICv3/v2 and clears INTX_DISABLE; returns 4 | (spi << 8).
    align 4
    contract pci_setup_interrupt
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 512
        stack_net 0
    end
    pci_setup_interrupt:
        do
            let in_bdf @ abi.arg0, in_vec @ abi.arg1, in_vio @ abi.arg2, in_cva @ abi.arg3
            let bdf @ abi.s0, vec @ abi.s1, cap @ abi.s2, msix_c @ abi.s3, msi_c @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(is_v: u64, cva: u64, cap_n: u64, bsp_id: u64, tbl_off: u64, maddr: u64, mdata: u64), align 16
                bdf = in_bdf
                vec = in_vec
                mem64[stack + frame.is_v] = in_vio
                mem64[stack + frame.cva] = in_cva

                t0 = DEV_IS_ARM64
                if t0 == 0 then
                    // x86_64: Walk PCI capability list (0x34) for MSI-X (0x11) and MSI (0x05)
                    msix_c = 0
                    msi_c = 0
                    a0 := bdf
                    a1 = 0x34
                    invoke pci_cfg_read32
                    cap = r0
                    cap &= 0xfc
                    t0 = 0
                    mem64[stack + frame.cap_n] = t0
                    while cap ~= 0 do
                        t0 = mem64[stack + frame.cap_n]
                        if t0 >=u 48 then
                            break
                        end
                        t0 += 1
                        mem64[stack + frame.cap_n] = t0
                        a0 := bdf
                        a1 := cap
                        invoke pci_cfg_read32
                        t0 = r0
                        t0 &= 0xff
                        if t0 == 0x11 then
                            if msix_c == 0 then
                                msix_c := cap
                            end
                        elseif t0 == 0x05 then
                            if msi_c == 0 then
                                msi_c := cap
                            end
                        end
                        cap = r0
                        cap >>= 8
                        cap &= 0xfc
                    end

                    invoke irq.irq_get_bsp_hw_id
                    mem64[stack + frame.bsp_id] = r0

                    // 1. Prefer MSI-X (cap_id 0x11)
                    if msix_c ~= 0 then
                        a0 := bdf
                        a1 = msix_c
                        a1 += 4                         // Table Offset / BIR
                        invoke pci_cfg_read32
                        t0 = r0
                        t0 &= 7                         // BIR (BAR index 0..5)
                        movi @t1, 0xfffffff8
                        r0 &= t1                        // 8-byte aligned table offset
                        mem64[stack + frame.tbl_off] = r0
                        a0 := bdf
                        a1 := t0
                        invoke pci_map_bar
                        if r1 == err.OK then
                            cap = r0                    // reuse cap as entry0_va
                            t0 = mem64[stack + frame.tbl_off]
                            cap += t0

                            a0 = mem64[stack + frame.bsp_id]
                            a1 := vec
                            invoke irq.irq_msi_compose
                            mem64[stack + frame.maddr] = r0
                            mem64[stack + frame.mdata] = r1

                            // Program MSI-X table entry 0: addr_lo, addr_hi=0, data=vec, vec_ctrl=0 (unmasked)
                            a0 := cap
                            a1 = mem64[stack + frame.maddr]
                            invoke mmio.mmio_write32
                            a0 = cap
                            a0 += 4
                            a1 = 0
                            invoke mmio.mmio_write32
                            a0 = cap
                            a0 += 8
                            a1 = mem64[stack + frame.mdata]
                            invoke mmio.mmio_write32
                            a0 = cap
                            a0 += 12
                            a1 = 0
                            invoke mmio.mmio_write32

                            // Enable MSI-X (MsgCtrl bit 15 -> dword bit 31 = 1, Function Mask bit 30 = 0)
                            a0 := bdf
                            a1 := msix_c
                            invoke pci_cfg_read32
                            a2 := r0
                            movi @t0, 0xbfffffff        // clear bit 30 (Function Mask = 0)
                            a2 &= t0
                            movi @t0, 0x80000000        // set bit 31 (MSI-X Enable = 1)
                            a2 |= t0
                            a0 := bdf
                            a1 := msix_c
                            invoke pci_cfg_write32

                            // Keep PCI_COMMAND_INTX_DISABLE = 1
                            a0 := bdf
                            a1 = 0x04
                            invoke pci_cfg_read32
                            a2 := r0
                            a2 |= (1 << 10)
                            a0 := bdf
                            a1 = 0x04
                            invoke pci_cfg_write32

                            // If VirtIO, route config_msix_vector (+0x10) = 0 (entry 0); queue vectors also set to 0 in virtio_setup_vq
                            t0 = mem64[stack + frame.is_v]
                            if t0 ~= 0 then
                                a0 = mem64[stack + frame.cva]
                                if a0 ~= 0 then
                                    a0 += 0x10
                                    a1 = 0
                                    invoke mmio.mmio_write16
                                end
                            end

                            addr @t0, dev_irq_enabled
                            t1 = 1
                            mem32[t0] = t1:32
                            r0 = vec
                            r0 &= 0xff
                            r0 <<= 8
                            r0 |= 1                     // bit 0 = MSI-X active
                            goto .irq_done
                        end
                    end

                    // 2. Fallback to MSI (cap_id 0x05)
                    if msi_c ~= 0 then
                        a0 := bdf
                        a1 := msi_c
                        invoke pci_cfg_read32
                        cap := r0                       // save cap0 + MsgCtrl dword
                        a0 = mem64[stack + frame.bsp_id]
                        a1 := vec
                        invoke irq.irq_msi_compose
                        mem64[stack + frame.maddr] = r0
                        mem64[stack + frame.mdata] = r1

                        a0 := bdf
                        a1 = msi_c
                        a1 += 4
                        a2 = mem64[stack + frame.maddr]
                        invoke pci_cfg_write32

                        t0 = cap
                        t0 >>= 23
                        t0 &= 1                         // MsgCtrl bit 7 = 64-bit address capable
                        if t0 ~= 0 then
                            a0 := bdf
                            a1 = msi_c
                            a1 += 8
                            a2 = 0                      // upper 32-bit address = 0
                            invoke pci_cfg_write32
                            a0 := bdf
                            a1 = msi_c
                            a1 += 12
                            invoke pci_cfg_read32
                            movi @t1, 0xffff0000
                            a2 = r0
                            a2 &= t1
                            t0 = mem64[stack + frame.mdata]
                            a2 |= t0
                            a0 := bdf
                            a1 = msi_c
                            a1 += 12
                            invoke pci_cfg_write32
                        else
                            a0 := bdf
                            a1 = msi_c
                            a1 += 8
                            invoke pci_cfg_read32
                            movi @t1, 0xffff0000
                            a2 = r0
                            a2 &= t1
                            t0 = mem64[stack + frame.mdata]
                            a2 |= t0
                            a0 := bdf
                            a1 = msi_c
                            a1 += 8
                            invoke pci_cfg_write32
                        end

                        // Enable MSI (bit 16 = 1, MME [22:20] = 0 -> 1 vector)
                        a2 := cap
                        movi @t0, 0xff8fffff
                        a2 &= t0
                        a2 |= (1 << 16)
                        a0 := bdf
                        a1 := msi_c
                        invoke pci_cfg_write32

                        // Keep PCI_COMMAND_INTX_DISABLE = 1
                        a0 := bdf
                        a1 = 0x04
                        invoke pci_cfg_read32
                        a2 := r0
                        a2 |= (1 << 10)
                        a0 := bdf
                        a1 = 0x04
                        invoke pci_cfg_write32

                        addr @t0, dev_irq_enabled
                        t1 = 1
                        mem32[t0] = t1:32
                        r0 = vec
                        r0 &= 0xff
                        r0 <<= 8
                        r0 |= 2                         // bit 1 = MSI active
                        goto .irq_done
                    end
                    r0 = 0
                else
                    // aarch64: QEMU virt / standard PCIe swizzled INTx SPI: 35 + ((dev + pin - 1) & 3)
                    a0 := bdf
                    a1 = 0x3c
                    invoke pci_cfg_read32
                    t0 = r0
                    t0 >>= 8
                    t0 &= 0xff                          // interrupt pin (1=INTA..4=INTD)
                    r0 = 0
                    if t0 >=u 1 then
                        if t0 <=u 4 then
                            t1 = bdf
                            t1 >>= 3
                            t1 &= 0x1f                  // PCI device slot
                            t1 += t0
                            t1 -= 1
                            t1 &= 3
                            t1 += tt.SPI_PCIE_BASE_A64
                            cap := t1                   // save SPI INTID
                            a0 := t1
                            a1 = 0                      // level-sensitive
                            invoke irq.irq_enable_spi
                            if r0 == err.OK then
                                // Clear PCI_COMMAND_INTX_DISABLE (bit 10) while keeping MEM|BUS_MASTER
                                a0 := bdf
                                a1 = 0x04
                                invoke pci_cfg_read32
                                a2 := r0
                                movi @t0, 0xfffffbff
                                a2 &= t0
                                a2 |= 0x06
                                a0 := bdf
                                a1 = 0x04
                                invoke pci_cfg_write32

                                addr @t0, dev_irq_enabled
                                t1 = 1
                                mem32[t0] = t1:32
                                r0 = cap
                                r0 &= 0xff
                                r0 <<= 8
                                r0 |= 4                 // bit 2 = INTx active
                            else
                                r0 = 0
                            end
                        end
                    end
                end
            .irq_done:
            end
            ret
        end

    // dev_probe_pci_reset_caps_locked(arg0=bus, arg1=dev, arg2=func) -> (ret0=caps_mask, ret1=(pm_cap_off << 16) | flr_cap_off)
    // Walks PCI capability list with 64-bit visited cycle guard & 48-hop cap bound (Spec 17 §3.6).
    align 4
    contract dev_probe_pci_reset_caps_locked
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 144
        stack_net 0
    end
    dev_probe_pci_reset_caps_locked:
        do
            let in_bus @ abi.arg0, in_dev @ abi.arg1, in_fn @ abi.arg2
            let bdf @ abi.s0, caps @ abi.s1, cap @ abi.s2, vis_lo @ abi.s3, vis_hi @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(hops: u64, flr_off: u64, pm_off: u64, next_c: u64), align 16
                bdf = in_bus
                bdf &= 0xff
                bdf <<= 8
                t0 = in_dev
                t0 &= 0x1f
                t0 <<= 3
                bdf |= t0
                t0 = in_fn
                t0 &= 7
                bdf |= t0

                caps = 0
                t0 = 0
                mem64[stack + frame.hops] = t0
                mem64[stack + frame.flr_off] = t0
                mem64[stack + frame.pm_off] = t0

                // Verify function is present (Vendor ID != 0xFFFF)
                a0 := bdf
                a1 = 0x00
                invoke pci_cfg_read32
                t0 = r0
                t0 &= 0xffff
                movi @t1, 0xffff
                if t0 == t1 then
                    goto .done
                end
                caps = devt.PCI_RESET_CAP_PCI

                // Check PCI Status Register bit 4 (CapList -> dword 0x04 bit 20)
                a0 := bdf
                a1 = 0x04
                invoke pci_cfg_read32
                t0 = r0
                movi @t1, (1 << 20)
                t0 &= t1
                if t0 == 0 then
                    goto .done
                end

                // Walk Capabilities Pointer at 0x34 (& 0xFC, >= 0x40), max 48 hops + visited cycle guard
                a0 := bdf
                a1 = 0x34
                invoke pci_cfg_read32
                cap = r0
                cap &= 0xfc
                vis_lo = 0
                vis_hi = 0

                while cap >=u 0x40 do
                    t0 = mem64[stack + frame.hops]
                    if t0 >=u 48 then
                        break
                    end
                    t1 = cap
                    t1 >>= 2
                    if t1 <u 32 then
                        addr @a2, bit32_lut
                        a2:32 = mem32[a2 + t1 * 4]
                        t0 = vis_lo
                        t0 &= a2
                        if t0 ~= 0 then
                            break
                        end
                        vis_lo |= a2
                    else
                        t1 -= 32
                        addr @a2, bit32_lut
                        a2:32 = mem32[a2 + t1 * 4]
                        t0 = vis_hi
                        t0 &= a2
                        if t0 ~= 0 then
                            break
                        end
                        vis_hi |= a2
                    end

                    t0 = mem64[stack + frame.hops]
                    t0 += 1
                    mem64[stack + frame.hops] = t0

                    a0 := bdf
                    a1 := cap
                    invoke pci_cfg_read32
                    movi @t0, 0xffffffff
                    if r0:32 == t0:32 then
                        break
                    end
                    t1 = r0
                    t1 >>= 8
                    t1 &= 0xfc
                    mem64[stack + frame.next_c] = t1

                    t0 = r0
                    t0 &= 0xff                          // cap_id
                    if t0 == 0x10 then
                        // PCIe Cap (0x10): DevCap at cap_off + 4, bit 28 = FLR_CAP
                        a0 := bdf
                        a1 = cap
                        a1 += 4
                        invoke pci_cfg_read32
                        movi @t1, (1 << 28)
                        r0 &= t1
                        if r0 ~= 0 then
                            caps |= devt.PCI_RESET_CAP_FLR
                            t0 = mem64[stack + frame.flr_off]
                            if t0 == 0 then
                                mem64[stack + frame.flr_off] = cap
                            end
                        end
                    elseif t0 == 0x01 then
                        // PCI PM Cap (0x01): PMCSR at cap_off + 4, bit 3 = No_Soft_Reset (0 => D3hot->D0 resets!)
                        a0 := bdf
                        a1 = cap
                        a1 += 4
                        invoke pci_cfg_read32
                        r0 &= (1 << 3)
                        if r0 == 0 then
                            caps |= devt.PCI_RESET_CAP_PM_D3
                            t0 = mem64[stack + frame.pm_off]
                            if t0 == 0 then
                                mem64[stack + frame.pm_off] = cap
                            end
                        end
                    end

                    cap = mem64[stack + frame.next_c]
                end

            .done:
                r0 := caps
                r1 = mem64[stack + frame.pm_off]
                r1 <<= 16
                t0 = mem64[stack + frame.flr_off]
                r1 |= t0
            end
            ret
        end

    // dev_record_pci_reset_caps(arg0=dr, arg1=bdf, arg2=extra_caps) — probes & records reset_caps + cap offsets on DevRec
    align 4
    contract dev_record_pci_reset_caps
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
    dev_record_pci_reset_caps:
        do
            let in_dr @ abi.arg0, in_bdf @ abi.arg1, in_extra @ abi.arg2
            let dr @ abi.s0, extra @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, align 16
                dr = in_dr
                extra = in_extra
                a2 = in_bdf
                a2 &= 7                                 // func (extract before shifting a1/in_bdf!)
                a0 = in_bdf
                a0 >>= 8
                a0 &= 0xff                              // bus
                a1 >>= 3
                a1 &= 0x1f                              // dev
                invoke dev_probe_pci_reset_caps_locked
                r0 |= extra
                mem32[dr + lt.DevRec.reset_caps] = r0:32
                t0 = r1
                t0 &= 0xffff
                mem16[dr + lt.DevRec.flr_cap_off] = t0
                t0 = r1
                t0 >>= 16
                t0 &= 0xffff
                mem16[dr + lt.DevRec.pm_cap_off] = t0
            end
            ret
        end

    // pci_raw_record_endpoint(arg0=bdf, arg1=vendor_dev) — records Type-0 non-bridge PCIe endpoint in pci_raw_pool!
    align 4
    contract pci_raw_record_endpoint
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 352
        stack_net 0
    end
    pci_raw_record_endpoint:
        do
            let in_bdf @ abi.arg0, in_vd @ abi.arg1
            let bdf @ abi.s0, vd @ abi.s1, rec @ abi.s2, bi @ abi.s3, bpa @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(crev: u64, ocmd: u64, olo: u64, ohi: u64, bfl: u64, bsz: u64), align 16
                bdf = in_bdf
                vd = in_vd

                addr @t0, pci_raw_count
                t1:32 = mem32[t0]
                if t1:32 >=u MAX_PCI_RAW then
                    goto .done
                end

                // Require Type-0 PCIe endpoint header (skip Type-1/Type-2 bridges)
                a0 := bdf
                a1 = 0x0c
                invoke pci_cfg_read32
                r0 >>= 16
                r0 &= 0x7f
                if r0 ~= 0 then
                    goto .done
                end

                // Skip PCI Bridge Devices (base class 0x06: Host/ISA/PCI-PCI bridge)
                a0 := bdf
                a1 = 0x08
                invoke pci_cfg_read32
                mem64[stack + frame.crev] = r0
                t0 = r0
                t0 >>= 24
                t0 &= 0xff
                if t0 == 0x06 then
                    goto .done
                end

                // Allocate next PciRawRec slot
                addr @t0, pci_raw_count
                a1:32 = mem32[t0]
                t1 = a1
                t1 += 1
                mem32[t0] = t1:32
                t0 := a1
                invoke pci_raw_slot
                rec := t0

                a0 := rec
                a1 = PciRawRec.SIZE
                invoke smem.zero
                t0 = 1
                mem32[rec + PciRawRec.in_use] = t0:32
                mem32[rec + PciRawRec.bdf] = bdf:32
                mem32[rec + PciRawRec.vendor_dev] = vd:32
                t0 = mem64[stack + frame.crev]
                mem32[rec + PciRawRec.class_rev] = t0:32

                // Save Command register and disable MEM/IO decode while sizing BAR0..BAR5
                a0 := bdf
                a1 = 0x04
                invoke pci_cfg_read32
                mem64[stack + frame.ocmd] = r0
                a2 := r0
                movi @t0, 0xfffffffc
                a2 &= t0
                a0 := bdf
                a1 = 0x04
                invoke pci_cfg_write32

                bi = 0
                while bi <u 6 do
                    a0 := bdf
                    a1 = bi
                    a1 <<= 2
                    a1 += 0x10
                    invoke pci_cfg_read32
                    mem64[stack + frame.olo] = r0
                    t0 = r0
                    t0 &= 1
                    if t0 ~= 0 then
                        // I/O BAR (bit0 = 1)
                        t1 = 1
                        mem64[stack + frame.bfl] = t1
                        bpa = r0
                        movi @t0, 0xfffffffc
                        bpa &= t0
                        a0 := bdf
                        a1 = bi
                        a1 <<= 2
                        a1 += 0x10
                        movi @a2, 0xffffffff
                        invoke pci_cfg_write32
                        a0 := bdf
                        a1 = bi
                        a1 <<= 2
                        a1 += 0x10
                        invoke pci_cfg_read32
                        t0 = r0
                        movi @t1, 0xfffffffc
                        t0 &= t1
                        t0 &= 0xffff
                        mem64[stack + frame.bsz] = t0
                        a2 = mem64[stack + frame.olo]
                        a0 := bdf
                        a1 = bi
                        a1 <<= 2
                        a1 += 0x10
                        invoke pci_cfg_write32
                        t0 = mem64[stack + frame.bsz]
                        t1 = 0
                        if t0 ~= 0 then
                            t1 = 0xffff
                            t1 -= t0
                            t1 += 1
                        end
                        a0 = rec
                        a0 += PciRawRec.bar_pa
                        mem64[a0 + bi * 8] = bpa
                        a0 = rec
                        a0 += PciRawRec.bar_size
                        mem64[a0 + bi * 8] = t1
                        a0 = rec
                        a0 += PciRawRec.bar_flags
                        t0 = 1
                        mem32[a0 + bi * 4] = t0:32
                        bi += 1
                        continue
                    end

                    // MMIO BAR: parse 64-bit (bit1) & prefetchable (bit2)
                    t1 = 0
                    t0 = r0
                    t0 &= 6
                    if t0 == 4 then
                        if bi <u 5 then
                            t1 |= 2
                        end
                    end
                    t0 = r0
                    t0 &= 8
                    if t0 ~= 0 then
                        t1 |= 4
                    end
                    mem64[stack + frame.bfl] = t1

                    bpa = r0
                    movi @t0, 0xfffffff0
                    bpa &= t0
                    t0 = 0
                    mem64[stack + frame.ohi] = t0
                    t1 &= 2
                    if t1 ~= 0 then
                        a0 := bdf
                        a1 = bi
                        a1 <<= 2
                        a1 += 0x14
                        invoke pci_cfg_read32
                        mem64[stack + frame.ohi] = r0
                        t0 = r0
                        t0 <<= 32
                        bpa |= t0
                    end

                    // Write all-1s to probe BAR size
                    a0 := bdf
                    a1 = bi
                    a1 <<= 2
                    a1 += 0x10
                    movi @a2, 0xffffffff
                    invoke pci_cfg_write32
                    t1 = mem64[stack + frame.bfl]
                    t1 &= 2
                    if t1 ~= 0 then
                        a0 := bdf
                        a1 = bi
                        a1 <<= 2
                        a1 += 0x14
                        movi @a2, 0xffffffff
                        invoke pci_cfg_write32
                    end

                    a0 := bdf
                    a1 = bi
                    a1 <<= 2
                    a1 += 0x10
                    invoke pci_cfg_read32
                    movi @t0, 0xfffffff0
                    r0 &= t0
                    mem64[stack + frame.bsz] = r0

                    t1 = mem64[stack + frame.bfl]
                    t1 &= 2
                    if t1 ~= 0 then
                        a0 := bdf
                        a1 = bi
                        a1 <<= 2
                        a1 += 0x14
                        invoke pci_cfg_read32
                        t0 = r0
                        t0 <<= 32
                        t1 = mem64[stack + frame.bsz]
                        t0 |= t1
                        if t0 ~= 0 then
                            t0 = ~t0
                            t0 += 1
                        end
                        mem64[stack + frame.bsz] = t0
                    else
                        t0 = mem64[stack + frame.bsz]
                        if t0 ~= 0 then
                            movi @t1, 0xffffffff
                            t1 -= t0
                            t1 += 1
                            t0 := t1
                        end
                        mem64[stack + frame.bsz] = t0
                    end

                    // Assign unassigned MMIO BAR within firmware PCI MMIO window (naturally aligned, <= 256 MiB)
                    t0 = mem64[stack + frame.bsz]
                    if t0 ~= 0 then
                        if bpa == 0 then
                            movi @t1, 0x10000000
                            if t0 <=u t1 then
                                a0 := t0
                                movi @t1, typ.PAGE_SIZE
                                if a0 <u t1 then
                                    a0 := t1
                                end
                                a1 = mem64[stack + frame.bfl]
                                a1 &= 2
                                invoke pci_alloc_mmio_bar
                                if r1 == err.OK then
                                    bpa := r0
                                    // Program newly assigned PA into BAR register(s)
                                    a0 = bpa
                                    movi @t0, 0xffffffff
                                    a0 &= t0
                                    mem64[stack + frame.olo] = a0
                                    a0 = bpa
                                    a0 >>= 32
                                    mem64[stack + frame.ohi] = a0
                                end
                            end
                        end
                    end

                    // Restore BAR low (and high if 64-bit)
                    a0 := bdf
                    a1 = bi
                    a1 <<= 2
                    a1 += 0x10
                    a2 = mem64[stack + frame.olo]
                    invoke pci_cfg_write32
                    t1 = mem64[stack + frame.bfl]
                    t1 &= 2
                    if t1 ~= 0 then
                        a0 := bdf
                        a1 = bi
                        a1 <<= 2
                        a1 += 0x14
                        a2 = mem64[stack + frame.ohi]
                        invoke pci_cfg_write32
                    end

                    a0 = rec
                    a0 += PciRawRec.bar_pa
                    mem64[a0 + bi * 8] = bpa
                    a0 = rec
                    a0 += PciRawRec.bar_size
                    t0 = mem64[stack + frame.bsz]
                    mem64[a0 + bi * 8] = t0
                    a0 = rec
                    a0 += PciRawRec.bar_flags
                    t0 = mem64[stack + frame.bfl]
                    mem32[a0 + bi * 4] = t0:32

                    t0 &= 2
                    if t0 ~= 0 then
                        bi += 2
                    else
                        bi += 1
                    end
                end

                // Restore PCI Command register
                a0 := bdf
                a1 = 0x04
                a2 = mem64[stack + frame.ocmd]
                invoke pci_cfg_write32

                // Probe PCI reset capabilities (FLR / PM D3hot->D0)
                a0 = bdf
                a0 >>= 8
                a0 &= 0xff
                a1 = bdf
                a1 >>= 3
                a1 &= 0x1f
                a2 = bdf
                a2 &= 7
                invoke dev_probe_pci_reset_caps_locked
                mem32[rec + PciRawRec.reset_caps] = r0:32
                t0 = r1
                t0 &= 0xffff
                mem16[rec + PciRawRec.flr_cap_off] = t0
                t0 = r1
                t0 >>= 16
                t0 &= 0xffff
                mem16[rec + PciRawRec.pm_cap_off] = t0

                // Link any kernel driver DevRec already owning this BDF
                addr @t0, dev_count
                bi:32 = mem32[t0]
                if bi >=u MAX_DEV_SLOTS then
                    bi = MAX_DEV_SLOTS - 1
                end
                bpa = 1
                while bpa <=u bi do
                    t0 := bpa
                    invoke dev_slot
                    t1:32 = mem32[t0 + lt.DevRec.in_use]
                    if t1:32 ~= 0 then
                        t1:32 = mem32[t0 + lt.DevRec.kind]
                        if t1:32 ~= devt.DEV_KIND_PCI_RAW then
                            t1:32 = mem32[t0 + lt.DevRec.bdf]
                            if t1:32 == bdf:32 then
                                mem32[rec + PciRawRec.kernel_didx] = bpa:32
                                t1:32 = mem32[t0 + lt.DevRec.irq_mode]
                                if t1:32 ~= 0 then
                                    a0 = t1
                                    a0 >>= 8
                                    a0 &= 0xff
                                    mem32[rec + PciRawRec.irq_vec] = a0:32
                                    t1 &= 4
                                    if t1 ~= 0 then
                                        a0 = 1
                                        mem32[rec + PciRawRec.irq_is_level] = a0:32
                                    end
                                end
                                break
                            end
                        end
                    end
                    bpa += 1
                end
            .done:
            end
            ret
        end

    // pci_raw_cfg_write_mediated_locked(arg0=rec_ptr, arg1=reg_off, arg2=val32) -> ret0=err
    // Mediated PCI config write: allows safe Command/Status & non-MSI/MSI-X device caps; blocks BAR/ROM/MSI corruption!
    align 4
    contract pci_raw_cfg_write_mediated_locked
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 160
        stack_net 0
    end
    pci_raw_cfg_write_mediated_locked:
        do
            let in_rec @ abi.arg0, in_off @ abi.arg1, in_val @ abi.arg2
            let rec @ abi.s0, roff @ abi.s1, val @ abi.s2, bdf @ abi.s3, cap @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            t0 = in_off
            t0 &= 3
            if t0 ~= 0 then
                r0 = err.ERR_INVAL
                ret
            end
            if in_off >=u 256 then
                r0 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(hops: u64, vis_lo: u64, vis_hi: u64), align 16
                rec = in_rec
                roff = in_off
                val = in_val
                bdf:32 = mem32[rec + PciRawRec.bdf]

                if roff == 0x04 then
                    // Mediated Command/Status write: preserve IO_SPACE & reserved bits; mediate BUS_MASTER!
                    a0 := bdf
                    a1 = 0x04
                    invoke pci_cfg_read32
                    cap := r0                           // save cur command/status across cross-target alias
                    t0 = cap
                    t0 &= 4
                    t1 = val
                    t1 &= 4
                    if t0 ~= t1 then
                        // Reject BUS_MASTER mutation while a kernel driver still owns this BDF!
                        a0:32 = mem32[rec + PciRawRec.kernel_didx]
                        if a0:32 ~= 0 then
                            a0:32 = mem32[rec + PciRawRec.claimed_raw]
                            if a0:32 == 0 then
                                r0 = err.ERR_BUSY
                                goto .done
                            end
                        end
                    end
                    movi @t0, 0x0000fae9                // preserve low 16 bits outside safe writable mask 0x0516
                    cap &= t0
                    movi @t1, 0xffff0516                // MEM|BM|MWI|SERR|INTX_DIS + W1C status bits
                    a2 = val
                    a2 &= t1
                    a2 |= cap
                    a0 := bdf
                    a1 = 0x04
                    invoke pci_cfg_write32
                    r0 = err.OK
                    goto .done
                end

                // Block raw BAR / ROM / Header / IRQ-line overwrites (< 0x40)
                if roff <u 0x40 then
                    r0 = err.ERR_ACCESS
                    goto .done
                end

                // Walk PCI capability list to block MSI (0x05) & MSI-X (0x11) table/register corruption
                a0 := bdf
                a1 = 0x04
                invoke pci_cfg_read32
                t0 = r0
                t0 &= (1 << 20)
                if t0 ~= 0 then
                    a0 := bdf
                    a1 = 0x34
                    invoke pci_cfg_read32
                    cap = r0
                    cap &= 0xfc
                    t0 = 0
                    mem64[stack + frame.vis_lo] = t0
                    mem64[stack + frame.vis_hi] = t0
                    t0 = 48
                    mem64[stack + frame.hops] = t0
                    while cap >=u 0x40 do
                        t0 = mem64[stack + frame.hops]
                        if t0 == 0 then
                            break
                        end
                        t0 -= 1
                        mem64[stack + frame.hops] = t0
                        t0 = cap
                        t0 >>= 2
                        if t0 <u 32 then
                            addr @t1, bit32_lut
                            t1:32 = mem32[t1 + t0 * 4]
                            a0 = mem64[stack + frame.vis_lo]
                            a1 = a0
                            a1 &= t1
                            if a1 ~= 0 then
                                break
                            end
                            a0 |= t1
                            mem64[stack + frame.vis_lo] = a0
                        else
                            t0 -= 32
                            addr @t1, bit32_lut
                            t1:32 = mem32[t1 + t0 * 4]
                            a0 = mem64[stack + frame.vis_hi]
                            a1 = a0
                            a1 &= t1
                            if a1 ~= 0 then
                                break
                            end
                            a0 |= t1
                            mem64[stack + frame.vis_hi] = a0
                        end
                        a0 := bdf
                        a1 := cap
                        invoke pci_cfg_read32
                        t0 = r0
                        t0 &= 0xff                      // cap_id
                        if t0 == 0x05 then
                            // MSI capability (up to 24 bytes)
                            t1 = cap
                            t1 += 24
                            if roff >=u cap then
                                if roff <u t1 then
                                    r0 = err.ERR_ACCESS
                                    goto .done
                                end
                            end
                        elseif t0 == 0x11 then
                            // MSI-X capability (12 bytes)
                            t1 = cap
                            t1 += 12
                            if roff >=u cap then
                                if roff <u t1 then
                                    r0 = err.ERR_ACCESS
                                    goto .done
                                end
                            end
                        end
                        cap = r0
                        cap >>= 8
                        cap &= 0xfc
                    end
                end

                a0 := bdf
                a1 := roff
                a2 := val
                invoke pci_cfg_write32
                r0 = err.OK
            .done:
            end
            ret
        end

    // pci_raw_release_owner_locked(arg0=sidx, cpu) — releases any exclusive raw PCIe claim & destroys IOMMU domain
    align 4
    contract pci_raw_release_owner_locked
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    pci_raw_release_owner_locked:
        do
            let in_sidx @ abi.arg0
            let sidx @ abi.s0, i @ abi.s1, cnt @ abi.s2, rec @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                sidx = in_sidx
                addr @t0, pci_raw_count
                cnt:32 = mem32[t0]
                if cnt >u MAX_PCI_RAW then
                    cnt = MAX_PCI_RAW
                end
                i = 0
                while i <u cnt do
                    t0 := i
                    invoke pci_raw_slot
                    rec := t0
                    t1:32 = mem32[rec + PciRawRec.claimed_raw]
                    if t1:32 ~= 0 then
                        t1:32 = mem32[rec + PciRawRec.owner_sidx]
                        if t1:32 == sidx:32 then
                            // Quiesce DMA (clear BUS_MASTER) and silence INTx (set INTX_DISABLE)
                            a0:32 = mem32[rec + PciRawRec.bdf]
                            a1 = 0x04
                            invoke pci_cfg_read32
                            a2 := r0
                            movi @t0, 0xfffffffb
                            a2 &= t0
                            a2 |= (1 << 10)
                            a0:32 = mem32[rec + PciRawRec.bdf]
                            a1 = 0x04
                            invoke pci_cfg_write32

                            // Destroy isolated hardware IOMMU domain (after detaching any still-open DmaBuf records!)
                            a3:32 = mem32[rec + PciRawRec.iommu_dom_id]
                            if a3:32 ~= 0 then
                                a1 = 1
                                while a1 <u MAX_DMABUFS do
                                    t0 := a1
                                    invoke dmabuf_slot
                                    t1:32 = mem32[t0 + DmaBufRec.in_use]
                                    if t1:32 ~= 0 then
                                        t1:32 = mem32[t0 + DmaBufRec.iommu_dom_id]
                                        if t1:32 == a3:32 then
                                            t1 = 0
                                            mem32[t0 + DmaBufRec.iommu_dom_id] = t1:32
                                            mem64[t0 + DmaBufRec.iova_base] = t1
                                        end
                                    end
                                    a1 += 1
                                end
                                a0 := a3
                                invoke iommu.iommu_domain_destroy
                                t0 = 0
                                mem32[rec + PciRawRec.iommu_dom_id] = t0:32
                            end

                            // Free x86_64 MSI/MSI-X vector back to pci_msi_vec_bitmap so re-claims never leak vectors
                            t0 = DEV_IS_ARM64
                            if t0 == 0 then
                                t1:32 = mem32[rec + PciRawRec.irq_is_level]
                                if t1:32 == 0 then
                                    a0:32 = mem32[rec + PciRawRec.irq_vec]
                                    if a0:32 ~= 0 then
                                        invoke pci_msi_free_vec_locked
                                        t0 = 0
                                        mem32[rec + PciRawRec.irq_vec] = t0:32
                                        t0:32 = mem32[rec + PciRawRec.raw_didx]
                                        if t0:32 ~= 0 then
                                            invoke dev_slot
                                            t1 = 0
                                            mem32[t0 + lt.DevRec.irq_mode] = t1:32
                                        end
                                    end
                                end
                            end

                            // Unmask shared GIC SPI if this dead raw session left it masked
                            t0:32 = mem32[rec + PciRawRec.irq_masked]
                            if t0:32 ~= 0 then
                                t0:32 = mem32[rec + PciRawRec.irq_is_level]
                                if t0:32 ~= 0 then
                                    t0 = DEV_IS_ARM64
                                    if t0 ~= 0 then
                                        a0:32 = mem32[rec + PciRawRec.irq_vec]
                                        a1 = 0
                                        invoke irq.irq_mask_spi
                                    end
                                end
                            end
                            t0 = 0
                            mem32[rec + PciRawRec.irq_masked] = t0:32
                            mem32[rec + PciRawRec.claimed_raw] = t0:32
                            mem32[rec + PciRawRec.owner_sidx] = t0:32
                        end
                    end
                    i += 1
                end
            end
            ret
        end

    // pci_raw_claim_locked(arg0=rec_ptr, arg1=raw_didx, arg2=sidx, cpu) -> (ret0=irq_vec, ret1=err)
    // Detaches any kernel driver on this BDF, quiesces/resets hardware, routes IRQ, and grants exclusive raw ownership.
    align 4
    contract pci_raw_claim_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 736
        stack_net 0
    end
    pci_raw_claim_locked:
        do
            let in_rec @ abi.arg0, in_rdidx @ abi.arg1, in_sidx @ abi.arg2
            let rec @ abi.s0, rdidx @ abi.s1, sidx @ abi.s2, bdf @ abi.s3, kdr @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(msi_v: u64, msi_new: u64), align 16
                rec = in_rec
                rdidx = in_rdidx
                sidx = in_sidx
                bdf:32 = mem32[rec + PciRawRec.bdf]
                t0 = 0
                mem64[stack + frame.msi_v] = t0
                mem64[stack + frame.msi_new] = t0

                t0:32 = mem32[rec + PciRawRec.claimed_raw]
                if t0:32 ~= 0 then
                    t1:32 = mem32[rec + PciRawRec.owner_sidx]
                    if t1:32 ~= sidx:32 then
                        r0 = 0
                        r1 = err.ERR_BUSY
                        goto .done
                    end
                    r0:32 = mem32[rec + PciRawRec.irq_vec]
                    r1 = err.OK
                    goto .done
                end

                // 1. Atomically detach any kernel driver owning this BDF
                t0:32 = mem32[rec + PciRawRec.kernel_didx]
                if t0:32 ~= 0 then
                    invoke dev_slot
                    kdr := t0
                    t1:32 = mem32[kdr + lt.DevRec.in_use]
                    if t1:32 ~= 0 then
                        t1:32 = mem32[kdr + lt.DevRec.offlined]
                        if t1:32 == 0 then
                            // Invalidate active kernel leases
                            t1 = mem64[kdr + lt.DevRec.lease_epoch]
                            t1 += 1
                            mem64[kdr + lt.DevRec.lease_epoch] = t1
                            // Halt VirtIO DMA if VirtIO-backed
                            t1 = mem64[kdr + lt.DevRec.common_va]
                            if t1 ~= 0 then
                                a0 = t1
                                a0 += 0x14
                                a1 = 0
                                invoke mmio.mmio_write8
                                movi @a2, 100000
                                while a2 ~= 0 do
                                    a0 = mem64[kdr + lt.DevRec.common_va]
                                    a0 += 0x14
                                    invoke mmio.mmio_read8
                                    if r0 == 0 then
                                        break
                                    end
                                    invoke atom.spin_hint
                                    a2 -= 1
                                end
                            end
                            // Silence kernel ISR drain & mark kernel DevRec detached
                            t1 = 0
                            mem64[kdr + lt.DevRec.isr_va] = t1
                            t1 = 1
                            mem32[kdr + lt.DevRec.offlined] = t1:32
                            // Clear bare-metal online flags if detached device was NVMe / e1000e
                            t0:32 = mem32[kdr + lt.DevRec.kind]
                            t1:32 = mem32[kdr + lt.DevRec.backend]
                            if t0:32 == devt.DEV_KIND_BLK then
                                if t1:32 == BLK_BACKEND_NVME then
                                    addr @a0, nvme_online
                                    a1 = 0
                                    mem32[a0] = a1:32
                                end
                            elseif t0:32 == devt.DEV_KIND_NET then
                                if t1:32 == NET_BACKEND_E1000E then
                                    addr @a0, e1000e_online
                                    a1 = 0
                                    mem32[a0] = a1:32
                                end
                            end
                        end
                    end
                end

                // 1b. Detach bare-metal kernel xHCI controller (tracked via xhci_online/xhci_bdf, no DevRec slot)
                addr @t0, xhci_online
                t1:32 = mem32[t0]
                if t1:32 ~= 0 then
                    addr @a0, xhci_bdf
                    a1:32 = mem32[a0]
                    t1:32 = mem32[rec + PciRawRec.class_rev]
                    t1 >>= 8
                    movi @a0, 0x0c0330
                    if a1:32 == bdf:32 then
                        goto .detach_xhci
                    end
                    if t1 == a0 then
                    .detach_xhci:
                        addr @a0, xhci_online
                        a1 = 0
                        invoke atom.store_release_u32
                        addr @t0, xhci_irq_vec
                        a0:32 = mem32[t0]
                        if a0:32 ~= 0 then
                            t1 = 0
                            mem32[t0] = t1:32
                            invoke pci_msi_free_vec_locked
                        end
                    end
                end

                // 2. Run hardware quiesce & reset ladder on raw_didx (FLR / PM D3hot->D0 + BAR restore)
                a0 := rdidx
                a1 = 0
                invoke dev_quiesce_reset_locked
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end

                // 3. Route PCI IRQ (MSI/MSI-X via bitmap allocator on x86_64; GIC SPI on aarch64)
                addr @a0, probe_bar_va
                a1 = 48
                invoke smem.zero
                t0 = DEV_IS_ARM64
                if t0 == 0 then
                    a1:32 = mem32[rec + PciRawRec.irq_vec]
                    if a1:32 == 0 then
                        invoke pci_msi_alloc_vec_locked
                        a1 := r0
                        if a1 ~= 0 then
                            t0 = 1
                            mem64[stack + frame.msi_new] = t0
                        end
                    end
                    if a1 ~= 0 then
                        mem64[stack + frame.msi_v] = a1
                        a0 := bdf
                        a2 = 0
                        a3 = 0
                        invoke pci_setup_interrupt
                        if r0 ~= 0 then
                            t0 = r0
                            t0 >>= 8
                            t0 &= 0xff
                            mem32[rec + PciRawRec.irq_vec] = t0:32
                            t0 = 0
                            mem32[rec + PciRawRec.irq_is_level] = t0:32
                            t0 := rdidx
                            invoke dev_slot
                            mem32[t0 + lt.DevRec.irq_mode] = r0:32
                        else
                            t0 = mem64[stack + frame.msi_new]
                            if t0 ~= 0 then
                                a0 = mem64[stack + frame.msi_v]
                                invoke pci_msi_free_vec_locked
                                t0 = 0
                                mem64[stack + frame.msi_new] = t0
                            end
                        end
                    end
                else
                    t0:32 = mem32[rec + PciRawRec.irq_vec]
                    if t0:32 == 0 then
                        a0 := bdf
                        a1 = 0
                        a2 = 0
                        a3 = 0
                        invoke pci_setup_interrupt
                        if r0 ~= 0 then
                            t0 = r0
                            t0 >>= 8
                            t0 &= 0xff
                            mem32[rec + PciRawRec.irq_vec] = t0:32
                            t1 = r0
                            t1 &= 4
                            if t1 ~= 0 then
                                t0 = 1
                                mem32[rec + PciRawRec.irq_is_level] = t0:32
                            end
                            t0 := rdidx
                            invoke dev_slot
                            mem32[t0 + lt.DevRec.irq_mode] = r0:32
                        end
                    end
                end

                // 3b. Allocate dedicated hardware IOMMU domain for this PCIe endpoint when IOMMU is active!
                invoke iommu.iommu_is_active
                if r0 ~= 0 then
                    t0:32 = mem32[rec + PciRawRec.iommu_dom_id]
                    if t0:32 == 0 then
                        a0 := bdf
                        invoke iommu.iommu_domain_alloc
                        if r1 ~= err.OK then
                            t0 = mem64[stack + frame.msi_new]
                            if t0 ~= 0 then
                                kdr := r1
                                a0 = mem64[stack + frame.msi_v]
                                invoke pci_msi_free_vec_locked
                                t0 = 0
                                mem32[rec + PciRawRec.irq_vec] = t0:32
                                t0 := rdidx
                                invoke dev_slot
                                t1 = 0
                                mem32[t0 + lt.DevRec.irq_mode] = t1:32
                                r1 := kdr
                            end
                            r0 = 0
                            goto .done
                        end
                        mem32[rec + PciRawRec.iommu_dom_id] = r0:32
                    end
                end

                // 4. Mark exclusive raw ownership
                t0 = 1
                mem32[rec + PciRawRec.claimed_raw] = t0:32
                mem32[rec + PciRawRec.owner_sidx] = sidx:32
                t0 = 0
                mem32[rec + PciRawRec.irq_masked] = t0:32
                r0:32 = mem32[rec + PciRawRec.irq_vec]
                r1 = err.OK
            .done:
            end
            ret
        end

    // virtio_write_qaddr(arg0=common_va, arg1=reg_off, arg2=pa) — split 64-bit MMIO queue address write
    align 4
    contract virtio_write_qaddr
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.t0, abi.t1, flags
        stack_max 16
        stack_net 0
    end
    virtio_write_qaddr:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, pa @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                t0 := a0
                t0 += a1
                a0 := t0
                a1 := pa
                movi @t1, 0xffffffff
                a1 &= t1
                invoke mmio.mmio_write32
                a0 := t0
                a0 += 4
                a1 := pa
                a1 >>= 32
                invoke mmio.mmio_write32
            end
            ret
        end

    // virtio_desc_set(arg0=qva, arg1=idx, arg2=pa, arg3=len, arg4=flags, arg5=next) — write 16B virtq_desc
    align 4
    contract virtio_desc_set
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
        outputs   none
        clobbers  abi.t0, flags
        stack_max 0
        stack_net 0
    end
    virtio_desc_set:
        do
            let qva @ abi.arg0, idx @ abi.arg1, pa @ abi.arg2, dlen @ abi.arg3, flg @ abi.arg4, nxt @ abi.arg5
            let t0 @ abi.t0
            t0 = idx
            t0 <<= 4
            t0 += qva
            mem64[t0 + 0] = pa
            mem32[t0 + 8] = dlen:32
            mem16[t0 + 12] = flg
            mem16[t0 + 14] = nxt
            ret
        end

    // virtio_vq_commit_kick(arg0=dr, arg1=q_idx, arg2=delta) — wmb, advance avail.idx by delta, DMA-sync ring, ring doorbell
    align 4
    contract virtio_vq_commit_kick
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, abi.t1, flags
        stack_max 48
        stack_net 0
    end
    virtio_vq_commit_kick:
        do
            let in_dr @ abi.arg0, in_qi @ abi.arg1, delta @ abi.arg2
            let dr @ abi.s0, qi @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                dr = in_dr
                qi = in_qi
                invoke mmio.wmb
                t0 = qi
                t0 <<= 5
                t0 += lt.DevRec.vq
                t0 += dr                                // &dr.vq[qi]
                t1:32 = mem32[t0 + lt.VirtqState.avail_idx]
                t1 += delta
                t1 &= 0xffff
                mem32[t0 + lt.VirtqState.avail_idx] = t1:32
                a0 = mem64[t0 + lt.VirtqState.va]
                mem16[a0 + VIRTQ_AVAIL_IDX_OFF] = t1
                // Non-coherent ARM64 DMA sync: clean desc + avail ring (2 KiB) to PoC before doorbell!
                a1 = VIRTQ_USED_OFF
                a2 = 1                                  // FOR_DEV
                invoke mmio.dma_cache_sync
                // Ring notify doorbell: notify_va + vq[qi].notify * notify_mult
                t0 = qi
                t0 <<= 5
                t0 += lt.DevRec.vq
                t0 += dr
                t0:32 = mem32[t0 + lt.VirtqState.notify]
                t1:32 = mem32[dr + lt.DevRec.notify_mult]
                t0 *= t1
                t1 = mem64[dr + lt.DevRec.notify_va]
                t0 += t1
                a0 := t0
                a1 := qi
                invoke mmio.mmio_write16
            end
            ret
        end

    // virtio_vq_push_kick(arg0=dr, arg1=q_idx, arg2=head_desc) — append 1 head_desc to avail.ring & kick
    align 4
    contract virtio_vq_push_kick
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, abi.t1, flags
        stack_max 80
        stack_net 0
    end
    virtio_vq_push_kick:
        do
            let dr @ abi.arg0, qi @ abi.arg1, head @ abi.arg2, qmask @ abi.s0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                t0 = qi
                t0 <<= 5
                t0 += lt.DevRec.vq
                t0 += dr
                qmask:32 = mem32[t0 + lt.VirtqState.qsize]
                if qmask == 0 then
                    qmask = VIRTQ_SIZE
                end
                qmask -= 1
                t1:32 = mem32[t0 + lt.VirtqState.avail_idx]
                t1 &= qmask
                t0 = mem64[t0 + lt.VirtqState.va]
                t0 += VIRTQ_AVAIL_RING_OFF
                mem16[t0 + t1 * 2] = head
                head = 1
                invoke virtio_vq_commit_kick
            end
            ret
        end

    // virtio_vq_wait_used(arg0=dr, arg1=q_idx, arg2=count(0=any advance), arg3=max_iters) -> ret0=err
    align 4
    contract virtio_vq_wait_used
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
        stack_max 80
        stack_net 0
    end
    virtio_vq_wait_used:
        do
            let in_dr @ abi.arg0, in_qi @ abi.arg1, in_cnt @ abi.arg2, in_lim @ abi.arg3
            let vqs @ abi.s0, qva @ abi.s1, exp @ abi.s2, cnt @ abi.s3, lim @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, it @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                t0 = in_qi
                t0 <<= 5
                t0 += lt.DevRec.vq
                t0 += in_dr                             // &dr.vq[qi]
                vqs := t0
                qva = mem64[vqs + lt.VirtqState.va]
                cnt = in_cnt
                lim = in_lim
                exp:32 = mem32[vqs + lt.VirtqState.last_used]
                if cnt ~= 0 then
                    exp += cnt
                    exp &= 0xffff                       // expected used.idx
                end
                it = 0
                while it <u lim do
                    a0 = qva
                    a0 += VIRTQ_USED_OFF
                    a1 = 0x800
                    a2 = 2                              // FOR_CPU (clean+invalidate used ring on ARM64)
                    invoke mmio.dma_cache_sync
                    t0 = mem16[qva + VIRTQ_USED_IDX_OFF]
                    if cnt == 0 then
                        if t0 ~= exp then
                            mem32[vqs + lt.VirtqState.last_used] = t0:32
                            r0 = err.OK
                            goto .done
                        end
                    else
                        if t0 == exp then
                            mem32[vqs + lt.VirtqState.last_used] = exp:32
                            r0 = err.OK
                            goto .done
                        end
                    end
                    // Fast hot-poll for microsecond QEMU VirtIO completions (<2000 iters), then polite backed-off spin
                    invoke atom.spin_hint
                    if it >=u 2000 then
                        a0 = 15
                        while a0 ~= 0 do
                            invoke atom.spin_hint
                            a0 -= 1
                        end
                    end
                    it += 1
                end
                r0 = err.ERR_TIMED_OUT
            .done:
            end
            ret
        end

    // virtio_vq_kick_and_wait(arg0=dr, arg1=q_idx, arg2=head_desc) -> ret0=err
    align 4
    contract virtio_vq_kick_and_wait
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
        stack_max 128
        stack_net 0
    end
    virtio_vq_kick_and_wait:
        do
            let dr @ abi.s0, qi @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            frame save abi.lr, abi.s0, abi.s1, align 16
                dr = a0
                qi = a1
                invoke virtio_vq_push_kick
                a0 := dr
                a1 := qi
                a2 = 1
                movi @a3, 50000000
                invoke virtio_vq_wait_used
            end
            ret
        end

    // virtio_vq_kick_and_wait_n(arg0=dr, arg1=q_idx, arg2=count) -> ret0=err
    // Pushes count 2-descriptor chains (heads 0, 2, ..., 2*(count-1)), kicks once, and waits for all count completions.
    align 4
    contract virtio_vq_kick_and_wait_n
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
        stack_max 128
        stack_net 0
    end
    virtio_vq_kick_and_wait_n:
        do
            let dr @ abi.s0, qi @ abi.s1, cnt @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                dr = a0
                qi = a1
                cnt = a2
                if qi >=u 2 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                if cnt == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                t0 = qi
                t0 <<= 5
                t0 += lt.DevRec.vq
                t0 += dr                                // &dr.vq[qi]
                a3:32 = mem32[t0 + lt.VirtqState.qsize]
                if a3 == 0 then
                    a3 = VIRTQ_SIZE
                end
                t1 = a3
                t1 >>= 1                                // max_chains = qsize / 2
                if cnt >u t1 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                // Push count head indices (0, 2, ..., 2*(count-1)) into avail.ring[(avail_idx + k) & (qsize - 1)]
                a3 -= 1                                 // qmask = qsize - 1
                a4:32 = mem32[t0 + lt.VirtqState.avail_idx]
                a0 = mem64[t0 + lt.VirtqState.va]
                a0 += VIRTQ_AVAIL_RING_OFF
                a1 = 0                                  // k = 0
                while a1 <u cnt do
                    t0 = a4
                    t0 += a1
                    t0 &= a3                            // slot = (avail_idx + k) & qmask
                    t1 = a1
                    t1 <<= 1                            // head_desc = 2 * k
                    mem16[a0 + t0 * 2] = t1
                    a1 += 1
                end

                // One wmb + avail.idx += count + DMA-sync + one MMIO doorbell kick
                a0 := dr
                a1 := qi
                a2 := cnt
                invoke virtio_vq_commit_kick

                // Wait for all count completions
                a0 := dr
                a1 := qi
                a2 := cnt
                movi @a3, 50000000
                invoke virtio_vq_wait_used
            .done:
            end
            ret
        end

    // virtio_vq_pop_used(arg0=dr, arg1=q_idx) -> (ret0=uid or 0xffffffff if empty, ret1=ulen)
    align 4
    contract virtio_vq_pop_used
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    virtio_vq_pop_used:
        do
            let in_dr @ abi.arg0, in_qi @ abi.arg1
            let vqs @ abi.s0, qva @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                t0 = in_qi
                t0 <<= 5
                t0 += lt.DevRec.vq
                t0 += in_dr                             // &dr.vq[qi]
                vqs := t0
                qva = mem64[vqs + lt.VirtqState.va]
                a0 = qva
                a0 += VIRTQ_USED_OFF
                a1 = 0x800
                a2 = 2                                  // FOR_CPU
                invoke mmio.dma_cache_sync
                t0 = mem16[qva + VIRTQ_USED_IDX_OFF]
                t1:32 = mem32[vqs + lt.VirtqState.last_used]
                if t0 == t1 then
                    movi @r0, 0xffffffff
                    r1 = 0
                else
                    a0:32 = mem32[vqs + lt.VirtqState.qsize]
                    if a0 == 0 then
                        a0 = VIRTQ_SIZE
                    end
                    a0 -= 1
                    t0 = t1
                    t0 &= a0
                    t0 <<= 3
                    t1 += 1
                    t1 &= 0xffff
                    mem32[vqs + lt.VirtqState.last_used] = t1:32
                    qva += VIRTQ_USED_RING_OFF
                    qva += t0
                    r0:32 = mem32[qva + 0]
                    r1:32 = mem32[qva + 4]
                end
            end
            ret
        end

    // virtio_setup_vq(arg0=dev_rec, arg1=q_idx, cpu) -> ret0=err
    align 4
    contract virtio_setup_vq
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    virtio_setup_vq:
        do
            let in_dr @ abi.arg0, in_q @ abi.arg1
            let dr @ abi.s0, qi @ abi.s1, cva @ abi.s2, qpa @ abi.s3, qsz @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                dr = in_dr
                qi = in_q
                cva = mem64[dr + lt.DevRec.common_va]

                // Select queue_select (+0x16) & read max queue_size (+0x18)
                a0 = cva
                a0 += 0x16
                a1 := qi
                invoke mmio.mmio_write16
                a0 = cva
                a0 += 0x18
                invoke mmio.mmio_read16
                if r0 == 0 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end
                if r0 >u VIRTQ_SIZE then
                    r0 = VIRTQ_SIZE
                end
                qsz := r0
                a1 := r0
                a0 = cva
                a0 += 0x18
                invoke mmio.mmio_write16

                // Allocate 1 zeroed PMM page for desc+avail+used
                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                qpa := r0

                // Write queue_desc (+0x20), queue_driver (+0x28), queue_device (+0x30)
                a0 := cva
                a1 = 0x20
                a2 := qpa
                invoke virtio_write_qaddr
                a0 := cva
                a1 = 0x28
                a2 = qpa
                a2 += VIRTQ_AVAIL_OFF
                invoke virtio_write_qaddr
                a0 := cva
                a1 = 0x30
                a2 = qpa
                a2 += VIRTQ_USED_OFF
                invoke virtio_write_qaddr

                // Read queue_notify_off (+0x1E), route queue_msix_vector (+0x1A) = 0 if MSI-X enabled, & enable queue_enable (+0x1C) = 1
                a0 = cva
                a0 += 0x1e
                invoke mmio.mmio_read16
                t1 := r0
                a0:32 = mem32[dr + lt.DevRec.irq_mode]
                a0 &= 1
                if a0 ~= 0 then
                    a0 = cva
                    a0 += 0x1a
                    a1 = 0
                    invoke mmio.mmio_write16
                end
                a0 = cva
                a0 += 0x1c
                a1 = 1
                invoke mmio.mmio_write16

                // Store into dr.vq[qi]
                a0 = qi
                a0 <<= 5
                a0 += lt.DevRec.vq
                a0 += dr
                movi @t0, typ.RUBY_HHDM_BASE
                t0 += qpa
                mem64[a0 + lt.VirtqState.pa] = qpa
                mem64[a0 + lt.VirtqState.va] = t0
                mem32[a0 + lt.VirtqState.notify] = t1:32
                t1 = 0
                mem32[a0 + lt.VirtqState.last_used] = t1:32
                mem32[a0 + lt.VirtqState.avail_idx] = t1:32
                mem32[a0 + lt.VirtqState.qsize] = qsz:32
                r0 = err.OK
            .done:
            end
            ret
        end

    // virtio_probe_pci(arg0=pci_dev, arg1=kind, arg2=vdev, cpu) -> ret0=dev_idx or 0
    align 4
    contract virtio_probe_pci
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 640
        stack_net 0
    end
    virtio_probe_pci:
        do
            let in_d @ abi.arg0, in_k @ abi.arg1, in_vd @ abi.arg2
            let pdev @ abi.s0, dkind @ abi.s1, dr @ abi.s2, cap_off @ abi.s3, didx @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(vd_s: u64, ctype: u64, bar_s: u64, boff: u64, cap_n: u64), align 16
                pdev = in_d
                dkind = in_k
                mem64[stack + frame.vd_s] = in_vd

                // Allocate DevRec slot (1..MAX_DEV_SLOTS-1)
                addr @t0, dev_count
                didx:32 = mem32[t0]
                didx += 1
                if didx >=u MAX_DEV_SLOTS then
                    r0 = 0
                    goto .done
                end
                t0 := didx
                invoke dev_slot
                dr := t0

                // Clear probe_bar_va[0..5]
                addr @a0, probe_bar_va
                a1 = 48
                invoke smem.zero

                // Walk PCI capability list (cfg[0x34] & 0xFC) for cap_id == 0x09 (VIRTIO_PCI_CAP)
                a0 := pdev
                a1 = 0x34
                invoke pci_cfg_read32
                cap_off = r0
                cap_off &= 0xfc
                t0 = 0                                  // loop bound <= 48 caps
                mem64[stack + frame.cap_n] = t0
                while cap_off ~= 0 do
                    t0 = mem64[stack + frame.cap_n]
                    if t0 >=u 48 then
                        break
                    end
                    t0 += 1
                    mem64[stack + frame.cap_n] = t0
                    a0 := pdev
                    a1 := cap_off
                    invoke pci_cfg_read32
                    t0 = r0
                    t0 &= 0xff                          // cap_id
                    if t0 == 0x09 then
                        // VirtIO PCI cap! byte+3 = cfg_type, byte+4 = bar, dword+8 = offset
                        t1 = r0
                        t1 >>= 24
                        t1 &= 0xff
                        mem64[stack + frame.ctype] = t1
                        a0 := pdev
                        a1 = cap_off
                        a1 += 4
                        invoke pci_cfg_read32
                        r0 &= 0xff
                        mem64[stack + frame.bar_s] = r0

                        a0 := pdev
                        a1 = cap_off
                        a1 += 8
                        invoke pci_cfg_read32
                        mem64[stack + frame.boff] = r0

                        a0 := pdev
                        a1 = mem64[stack + frame.bar_s]
                        invoke pci_map_bar
                        if r1 == err.OK then
                            t0 = r0
                            t1 = mem64[stack + frame.boff]
                            t0 += t1
                            a1 = mem64[stack + frame.ctype]
                            match a1
                            when VIRTIO_CAP_COMMON_CFG then
                                mem64[dr + lt.DevRec.common_va] = t0
                            when VIRTIO_CAP_NOTIFY_CFG then
                                mem64[dr + lt.DevRec.notify_va] = t0
                                a0 := pdev
                                a1 = cap_off
                                a1 += 16
                                invoke pci_cfg_read32
                                mem32[dr + lt.DevRec.notify_mult] = r0:32
                            when VIRTIO_CAP_ISR_CFG then
                                mem64[dr + lt.DevRec.isr_va] = t0
                            when VIRTIO_CAP_DEVICE_CFG then
                                mem64[dr + lt.DevRec.devcfg_va] = t0
                            end
                        end
                    end
                    // Re-read next_cap cleanly
                    a0 := pdev
                    a1 := cap_off
                    invoke pci_cfg_read32
                    cap_off = r0
                    cap_off >>= 8
                    cap_off &= 0xfc
                end

                // Require COMMON_CFG & NOTIFY_CFG (modern VirtIO 1.x!)
                cap_off = mem64[dr + lt.DevRec.common_va]  // reuse cap_off (abi.s3) as common_va!
                if cap_off == 0 then
                    goto .fail
                end
                t1 = mem64[dr + lt.DevRec.notify_va]
                if t1 == 0 then
                    goto .fail
                end

                // For VirtIO-Input (0x1052), classify by EV_BITS via InputTable (1=kbd, 2=tablet, 3=mouse)!
                if dkind == devt.DEV_KIND_INPUT then
                    t1 = mem64[dr + lt.DevRec.devcfg_va]
                    if t1 == 0 then
                        goto .fail
                    end
                    addr @t0, input_drv_ptr
                    t0 = mem64[t0]
                    if t0 == 0 then
                        goto .fail
                    end
                    a0 := t1
                    t0 = mem64[t0 + lt.InputTable.virtio_classify]
                    invoke_ind @t0 // advise:contract lt.cb_in_vclassify_fn
                    if r0 == 0 then
                        goto .fail
                    end
                    mem32[dr + lt.DevRec.aux2] = r0:32  // store subtype (1=kbd, 2=tablet, 3=mouse)
                end

                // Modern VirtIO 1.x Init Sequence (cap_off == common_va):
                // 1. Reset status = 0 and observe 0
                a0 = cap_off
                a0 += 0x14                              // device_status
                a1 = 0
                invoke mmio.mmio_write8
                a2 = 0
                while a2 <u 1000 do
                    a0 = cap_off
                    a0 += 0x14
                    invoke mmio.mmio_read8
                    if r0 == 0 then
                        break
                    end
                    a2 += 1
                end

                // 2. ACKNOWLEDGE | DRIVER
                a0 = cap_off
                a0 += 0x14
                a1 = VIRTIO_ST_ACK | VIRTIO_ST_DRIVER
                invoke mmio.mmio_write8

                // 3. Negotiate VIRTIO_F_VERSION_1 (bit 32) + VIRTIO_F_ACCESS_PLATFORM (bit 33 if offered) + low word 0 features
                a0 := cap_off
                a1 = 1
                invoke mmio.mmio_write32                // device_feature_select = 1
                a0 = cap_off
                a0 += 0x04
                invoke mmio.mmio_read32                 // device_feature
                t0 = r0
                t0 &= 1
                if t0 == 0 then
                    goto .fail
                end
                t1 = r0
                t1 &= 3                                 // VERSION_1 | (ACCESS_PLATFORM if offered)
                a0 = cap_off
                a0 += 0x08
                a1 = 1
                invoke mmio.mmio_write32                // driver_feature_select = 1
                a0 = cap_off
                a0 += 0x0c
                a1 := t1
                invoke mmio.mmio_write32                // driver_feature = VERSION_1 [| ACCESS_PLATFORM]

                a0 := cap_off
                a1 = 0
                invoke mmio.mmio_write32                // device_feature_select = 0
                a0 = cap_off
                a0 += 0x04
                invoke mmio.mmio_read32
                t0 = 0
                if dkind == devt.DEV_KIND_BLK then
                    t0 = r0
                    movi @t1, (1 << 9) | (1 << 13)      // VIRTIO_BLK_F_FLUSH | VIRTIO_BLK_F_DISCARD
                    t0 &= t1
                elseif dkind == devt.DEV_KIND_NET then
                    t0 = r0
                    t0 &= (1 << 5)                      // VIRTIO_NET_F_MAC
                elseif dkind == devt.DEV_KIND_DISPLAY then
                    t0 = r0
                    t0 &= 2                             // VIRTIO_GPU_F_EDID (bit 1)
                end
                mem32[dr + lt.DevRec.aux0] = t0:32
                a0 = cap_off
                a0 += 0x08
                a1 = 0
                invoke mmio.mmio_write32
                a0 = cap_off
                a0 += 0x0c
                a1 := t0
                invoke mmio.mmio_write32

                // 4. Set FEATURES_OK and verify bit 3 stays set
                a0 = cap_off
                a0 += 0x14
                a1 = VIRTIO_ST_ACK | VIRTIO_ST_DRIVER | VIRTIO_ST_FEATURES_OK
                invoke mmio.mmio_write8
                a0 = cap_off
                a0 += 0x14
                invoke mmio.mmio_read8
                r0 &= VIRTIO_ST_FEATURES_OK
                if r0 == 0 then
                    goto .fail
                end

                // 4b. Configure PCI MSI-X / MSI (x86_64) or GICv3/v2 PCIe INTx SPI (aarch64) BEFORE virtio_setup_vq!
                t0 = 0
                mem32[dr + lt.DevRec.irq_mode] = t0:32
                invoke pci_msi_alloc_vec_locked
                mem64[stack + frame.cap_n] = r0
                t0 = DEV_IS_ARM64
                if t0 == 0 then
                    if r0 == 0 then
                        goto .vq_irq_done
                    end
                end
                a1 := r0
                a0 := pdev
                a2 = 1
                a3 := cap_off
                invoke pci_setup_interrupt
                mem32[dr + lt.DevRec.irq_mode] = r0:32
                if r0 == 0 then
                    a0 = mem64[stack + frame.cap_n]
                    if a0 ~= 0 then
                        invoke pci_msi_free_vec_locked
                    end
                end
            .vq_irq_done:

                // 5. Setup Q0 (and Q1 for NET)
                a0 := dr
                a1 = 0
                invoke virtio_setup_vq
                if r0 ~= err.OK then
                    goto .fail
                end
                if dkind == devt.DEV_KIND_NET then
                    a0 := dr
                    a1 = 1
                    invoke virtio_setup_vq
                    if r0 ~= err.OK then
                        goto .fail
                    end
                end

                // 6. Allocate 1 zeroed scratch page for sync request headers/status
                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    goto .fail
                end
                mem64[dr + lt.DevRec.scratch_pa] = r0
                movi @t0, typ.RUBY_HHDM_BASE
                t0 += r0
                mem64[dr + lt.DevRec.scratch_va] = t0

                // For VirtIO-Input: pre-post all 64 writable 8-byte event descriptors in Q0 BEFORE DRIVER_OK!
                if dkind == devt.DEV_KIND_INPUT then
                    a0 = mem64[dr + lt.DevRec.vq + lt.VirtqState.va]
                    a2 = mem64[dr + lt.DevRec.scratch_pa]
                    a3 = 8
                    a4 = VIRTQ_DESC_F_WRITE
                    a5 = 0
                    a1 = 0
                    while a1 <u VIRTQ_SIZE do
                        invoke virtio_desc_set
                        t0 = a1
                        t0 <<= 1
                        t0 += VIRTQ_AVAIL_RING_OFF
                        mem16[a0 + t0] = a1
                        a2 += 8
                        a1 += 1
                    end
                    invoke mmio.wmb
                    t0 = VIRTQ_SIZE
                    mem16[a0 + VIRTQ_AVAIL_IDX_OFF] = t0
                    mem32[dr + lt.DevRec.vq + lt.VirtqState.avail_idx] = t0:32
                    t0 = 0
                    mem32[dr + lt.DevRec.vq + lt.VirtqState.last_used] = t0:32
                end

                // 7. Set DRIVER_OK
                a0 = cap_off
                a0 += 0x14
                a1 = VIRTIO_ST_ACK | VIRTIO_ST_DRIVER | VIRTIO_ST_FEATURES_OK | VIRTIO_ST_DRIVER_OK
                invoke mmio.mmio_write8

                // Populate DevRec metadata & read device-specific config
                t0 = 1
                mem32[dr + lt.DevRec.in_use] = t0:32
                mem32[dr + lt.DevRec.kind] = dkind:32
                t0 = mem64[stack + frame.vd_s]
                mem32[dr + lt.DevRec.vendor_dev] = t0:32
                mem32[dr + lt.DevRec.bdf] = pdev:32
                t0 = 1
                mem64[dr + lt.DevRec.lease_epoch] = t0
                a0 := dr
                a1 := pdev
                a2 = devt.PCI_RESET_CAP_SOFT
                invoke dev_record_pci_reset_caps

                match dkind
                when devt.DEV_KIND_BLK then
                    a0 = mem64[dr + lt.DevRec.devcfg_va]
                    invoke mmio.mmio_read64             // capacity in 512B sectors
                    mem64[stack + frame.boff] = r0
                    t1 = r0
                    t1 <<= 9                            // bytes
                    mem64[dr + lt.DevRec.cap_bytes] = t1
                    t1 = devt.BLOCK_SECTOR_BYTES
                    mem32[dr + lt.DevRec.block_bytes] = t1:32
                    addr @t1, dev_blk_idx
                    t1:32 = mem32[t1]
                    if t1:32 == 0 then
                        addr @a0, dev_blk_idx
                        mem32[a0] = didx:32
                    end
                    invoke btui.btui_is_verbose
                    if r0 ~= 0 then
                        addr @a0, str_dev_blk
                        invoke serial.write_cstr
                        a0 = mem64[stack + frame.boff]
                        invoke serial.write_i64_dec
                        addr @a0, str_rparen
                        invoke serial.write_cstr
                    end
                when devt.DEV_KIND_RNG then
                    addr @a0, dev_rng_idx
                    mem32[a0] = didx:32
                    invoke btui.btui_is_verbose
                    if r0 ~= 0 then
                        addr @a0, str_dev_rng
                        invoke serial.write_cstr
                    end
                when devt.DEV_KIND_NET then
                    // Read 6-byte MAC from device_cfg[0..5]
                    a0 = mem64[dr + lt.DevRec.devcfg_va]
                    invoke mmio.mmio_read32
                    mem32[dr + lt.DevRec.aux1] = r0:32
                    a0 = mem64[dr + lt.DevRec.devcfg_va]
                    a0 += 4
                    invoke mmio.mmio_read16
                    mem32[dr + lt.DevRec.aux2] = r0:32
                    t0 = 1500
                    mem64[dr + lt.DevRec.cap_bytes] = t0
                    addr @a0, dev_net_idx
                    mem32[a0] = didx:32
                    invoke btui.btui_is_verbose
                    if r0 ~= 0 then
                        addr @a0, str_dev_net
                        invoke serial.write_cstr
                    end
                when devt.DEV_KIND_DISPLAY then
                    addr @t0, disp_drv_ptr
                    t0 = mem64[t0]
                    if t0 ~= 0 then
                        a0 := dr
                        t0 = mem64[t0 + lt.DisplayTable.gpu_probe_locked]
                        invoke_ind @t0 // advise:contract lt.cb_disp_gpu_probe_fn
                    end
                    addr @a0, dev_disp_idx
                    mem32[a0] = didx:32
                when devt.DEV_KIND_INPUT then
                    // Kick Q0 so host device can start delivering events immediately!
                    a0 := dr
                    a1 = 0
                    a2 = 0
                    invoke virtio_vq_commit_kick
                    addr @t0, input_drv_ptr
                    t0 = mem64[t0]
                    if t0 ~= 0 then
                        a0 := dr
                        t0 = mem64[t0 + lt.InputTable.virtio_register]
                        invoke_ind @t0 // advise:contract lt.cb_in_vregister_fn
                    end
                    addr @t0, dev_input_active
                    t1 = 1
                    mem32[t0] = t1:32
                end

                addr @t0, dev_count
                mem32[t0] = didx:32
                r0 := didx
                goto .done
            .fail:
                t0 = DEV_IS_ARM64
                if t0 == 0 then
                    a0:32 = mem32[dr + lt.DevRec.irq_mode]
                    if a0:32 ~= 0 then
                        a0 >>= 8
                        a0 &= 0xff
                        invoke pci_msi_free_vec_locked
                        t0 = 0
                        mem32[dr + lt.DevRec.irq_mode] = t0:32
                    end
                end
                r0 = 0
            .done:
            end
            ret
        end

    // baremetal_probe_pci(arg0=bdf, arg1=vd, cpu) — probes NVMe, xHCI USB 3.0 & Intel e1000e via L5 HwDriversTable
    align 4
    contract baremetal_probe_pci
        inputs    abi.arg0, abi.arg1, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 640
        stack_net 0
    end
    baremetal_probe_pci:
        do
            let in_bdf @ abi.arg0, in_vd @ abi.arg1
            let bdf @ abi.s0, vd @ abi.s1, hw @ abi.s2, bar0 @ abi.s3, saved_irq @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, hw_drivers_ptr
            t0 = mem64[t0]
            if t0 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(irq_m: u64, cap_s: u64, kind_s: u64, mac_buf: u8[8]), align 16
                bdf = in_bdf
                vd = in_vd
                hw = t0

                // Classify device: 1=NVMe (0x010802), 2=xHCI (0x0C0330), 3=Intel e1000e (0x8086)
                t0 = 0
                mem64[stack + frame.kind_s] = t0
                a0 := bdf
                a1 = 0x08
                invoke pci_cfg_read32
                r0 >>= 8
                movi @t0, 0x010802
                if r0 == t0 then
                    addr @t1, nvme_online
                    t1:32 = mem32[t1]
                    if t1:32 == 0 then
                        t0 = 1
                        mem64[stack + frame.kind_s] = t0
                    end
                else
                    movi @t0, 0x0c0330
                    if r0 == t0 then
                        addr @t1, xhci_online
                        t1:32 = mem32[t1]
                        if t1:32 == 0 then
                            t0 = 2
                            mem64[stack + frame.kind_s] = t0
                        end
                    else
                        t0 = vd
                        t0 &= 0xffff
                        movi @t1, PCI_VENDOR_INTEL
                        if t0 == t1 then
                            addr @t1, e1000e_online
                            t1:32 = mem32[t1]
                            if t1:32 == 0 then
                                t0 = vd
                                t0 >>= 16
                                t0 &= 0xffff
                                movi @t1, 0x10d3
                                if t0 == t1 then
                                    goto .is_e1000e
                                end
                                movi @t1, 0x10ea
                                if t0 == t1 then
                                    goto .is_e1000e
                                end
                                movi @t1, 0x153a
                                if t0 == t1 then
                                    goto .is_e1000e
                                end
                                movi @t1, 0x15b7
                                if t0 == t1 then
                                    goto .is_e1000e
                                end
                                movi @t1, 0x15b8
                                if t0 == t1 then
                                .is_e1000e:
                                    t0 = 3
                                    mem64[stack + frame.kind_s] = t0
                                end
                            end
                        end
                    end
                end

                t0 = mem64[stack + frame.kind_s]
                if t0 == 0 then
                    goto .done
                end

                // Clear per-device BAR VA cache & map BAR0 (enables MEM_SPACE + BUS_MASTER)
                addr @a0, probe_bar_va
                a1 = 48
                invoke smem.zero

                a0 := bdf
                a1 = 0
                invoke pci_map_bar
                if r1 ~= err.OK then
                    goto .done
                end
                bar0 := r0

                // Mask local CPU IRQs across pci_setup_interrupt + polled hardware probe + online publish
                if_arch x86
                    pushfq
                    pop @saved_irq
                    cli
                elseif_arch aarch64
                    mrs @saved_irq, daif
                    msr daifset, 2
                end

                // Allocate x86_64 MSI vector from bitmap and wire PCI interrupt (MSI-X / MSI / aarch64 GIC SPI)
                t0 = 0
                mem64[stack + frame.irq_m] = t0
                invoke pci_msi_alloc_vec_locked
                mem64[stack + frame.cap_s] = r0
                t0 = DEV_IS_ARM64
                if t0 == 0 then
                    if r0 == 0 then
                        goto .bm_irq_done
                    end
                end
                a1 := r0
                a0 := bdf
                a2 = 0
                a3 = 0
                invoke pci_setup_interrupt
                mem64[stack + frame.irq_m] = r0
                if r0 == 0 then
                    a0 = mem64[stack + frame.cap_s]
                    if a0 ~= 0 then
                        invoke pci_msi_free_vec_locked
                    end
                end
            .bm_irq_done:

                t0 = mem64[stack + frame.kind_s]
                if t0 == 1 then
                    // ---- Bare-Metal NVMe ----
                    a0 := bar0
                    t0 = mem64[hw + lt.HwDriversTable.nvme_probe]
                    if t0 == 0 then
                        goto .restore_irq
                    end
                    invoke_ind @t0 // advise:contract lt.cb_hw_nvme_probe_fn
                    if r1 ~= err.OK then
                        goto .probe_fail
                    end
                    mem64[stack + frame.cap_s] = r0
                    addr @t0, nvme_online
                    t1 = 1
                    mem32[t0] = t1:32

                    // Restore IRQs once driver is online and interrupt-ready
                    if_arch x86
                        test @saved_irq, (1 << 9)
                        jz .nvme_irq_restored
                        sti
                    .nvme_irq_restored:
                    elseif_arch aarch64
                        msr daif, @saved_irq
                    end

                    a0 = devt.DEV_KIND_BLK
                    invoke dev_alloc_static_slot
                    if r0 ~= 0 then
                        mem32[r1 + lt.DevRec.vendor_dev] = vd:32
                        mem32[r1 + lt.DevRec.bdf] = bdf:32
                        t0 = BLK_BACKEND_NVME
                        mem32[r1 + lt.DevRec.backend] = t0:32
                        t0 = mem64[stack + frame.irq_m]
                        mem32[r1 + lt.DevRec.irq_mode] = t0:32
                        t0 = mem64[stack + frame.cap_s]
                        t0 <<= 9
                        mem64[r1 + lt.DevRec.cap_bytes] = t0
                        t0 = devt.BLOCK_SECTOR_BYTES
                        mem32[r1 + lt.DevRec.block_bytes] = t0:32
                        addr @t0, dev_blk_idx
                        t1:32 = mem32[t0]
                        if t1:32 == 0 then
                            mem32[t0] = r0:32
                        end
                        a0 := r1
                        a1 := bdf
                        a2 = devt.PCI_RESET_CAP_SOFT
                        invoke dev_record_pci_reset_caps
                    end
                    invoke btui.btui_is_verbose
                    if r0 ~= 0 then
                        addr @a0, str_dev_nvme
                        invoke serial.write_cstr
                        a0 = mem64[stack + frame.cap_s]
                        invoke serial.write_i64_dec
                        addr @a0, str_rparen
                        invoke serial.write_cstr
                    end
                    goto .done
                elseif t0 == 2 then
                    // ---- Bare-Metal xHCI USB 3.0 ----
                    a0 := bar0
                    t0 = mem64[hw + lt.HwDriversTable.xhci_probe]
                    if t0 == 0 then
                        goto .restore_irq
                    end
                    invoke_ind @t0 // advise:contract lt.cb_hw_xhci_probe_fn
                    if r1 ~= err.OK then
                        goto .probe_fail
                    end
                    mem64[stack + frame.cap_s] = r0
                    addr @t0, xhci_bdf
                    mem32[t0] = bdf:32
                    t1 = mem64[stack + frame.irq_m]
                    t1 >>= 8
                    t1 &= 0xff
                    addr @t0, xhci_irq_vec
                    mem32[t0] = t1:32
                    addr @a0, xhci_online
                    a1 = 1
                    invoke atom.store_release_u32

                    if_arch x86
                        test @saved_irq, (1 << 9)
                        jz .xhci_irq_restored
                        sti
                    .xhci_irq_restored:
                    elseif_arch aarch64
                        msr daif, @saved_irq
                    end

                    invoke btui.btui_is_verbose
                    if r0 ~= 0 then
                        addr @a0, str_dev_xhci
                        invoke serial.write_cstr
                        a0 = mem64[stack + frame.cap_s]
                        invoke serial.write_i64_dec
                        addr @a0, str_rparen
                        invoke serial.write_cstr
                    end
                    goto .done
                else
                    // ---- Bare-Metal Intel e1000e ----
                    a0 := bar0
                    t0 = mem64[hw + lt.HwDriversTable.e1000e_probe]
                    if t0 == 0 then
                        goto .restore_irq
                    end
                    invoke_ind @t0 // advise:contract lt.cb_hw_e1000e_probe_fn
                    if r0 ~= err.OK then
                        goto .probe_fail
                    end
                    addr @t0, e1000e_online
                    t1 = 1
                    mem32[t0] = t1:32

                    if_arch x86
                        test @saved_irq, (1 << 9)
                        jz .e1000_irq_restored
                        sti
                    .e1000_irq_restored:
                    elseif_arch aarch64
                        msr daif, @saved_irq
                    end

                    t0 = 0
                    mem64[stack + frame.mac_buf] = t0
                    addr_stack @a0, frame.mac_buf
                    t0 = mem64[hw + lt.HwDriversTable.e1000e_get_mac]
                    if t0 ~= 0 then
                        invoke_ind @t0 // advise:contract lt.cb_hw_e1000e_mac_fn
                    end
                    a0 = devt.DEV_KIND_NET
                    invoke dev_alloc_static_slot
                    if r0 ~= 0 then
                        mem32[r1 + lt.DevRec.vendor_dev] = vd:32
                        mem32[r1 + lt.DevRec.bdf] = bdf:32
                        t0 = NET_BACKEND_E1000E
                        mem32[r1 + lt.DevRec.backend] = t0:32
                        t0 = mem64[stack + frame.irq_m]
                        mem32[r1 + lt.DevRec.irq_mode] = t0:32
                        t0 = 1500
                        mem64[r1 + lt.DevRec.cap_bytes] = t0
                        addr_stack @a3, frame.mac_buf
                        t0:32 = mem32[a3 + 0]
                        mem32[r1 + lt.DevRec.aux1] = t0:32
                        t0 = mem16[a3 + 4]
                        mem32[r1 + lt.DevRec.aux2] = t0:32
                        addr @t0, dev_net_idx
                        t1:32 = mem32[t0]
                        if t1:32 == 0 then
                            mem32[t0] = r0:32
                        end
                        a0 := r1
                        a1 := bdf
                        a2 = devt.PCI_RESET_CAP_SOFT
                        invoke dev_record_pci_reset_caps
                    end
                    invoke btui.btui_is_verbose
                    if r0 ~= 0 then
                        addr @a0, str_dev_e1000e
                        invoke serial.write_cstr
                    end
                    goto .done
                end

            .probe_fail:
                // Re-mask INTx on failed probe so a non-online device cannot assert level INTx
                a0 := bdf
                a1 = 0x04
                invoke pci_cfg_read32
                a2 := r0
                a2 |= (1 << 10)
                a0 := bdf
                a1 = 0x04
                invoke pci_cfg_write32
            .restore_irq:
                t0 = DEV_IS_ARM64
                if t0 == 0 then
                    a0 = mem64[stack + frame.irq_m]
                    if a0 ~= 0 then
                        a0 >>= 8
                        a0 &= 0xff
                        invoke pci_msi_free_vec_locked
                    end
                end
                if_arch x86
                    test @saved_irq, (1 << 9)
                    jz .done
                    sti
                elseif_arch aarch64
                    msr daif, @saved_irq
                end
            .done:
            end
            ret
        end

    // ---- dev_init(arg0=boot_va, cpu) — called once from kmain_init after VMM+PMM+Core ----
    align 4
    contract dev_init
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 768
        stack_net 0
    end
    dev_init:
        do
            let in_boot @ abi.arg0
            let boot @ abi.s0, pdev @ abi.s1, vd @ abi.s2, bus_i @ abi.s3, fn_lim @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(fn_i: u64, bdf_s: u64, bus_start: u64, bus_end: u64, bus_limit: u64, is_acpi: u64), align 16
                boot = in_boot
                addr @a0, dev_lock
                invoke lck.lock_init

                // Configure PCIe ECAM & MMIO bump window from firmware-probed PlatformInfo (MCFG / FDT)
                invoke plat.plat_get_info
                t0 := r0
                a0 = mem64[t0 + pt.PlatformInfo.pci_mmio_base]
                a1 = mem64[t0 + pt.PlatformInfo.pci_mmio_size]
                if a0 == 0 then
                    movi @a0, PCI_MMIO_BUMP_INIT
                    movi @a1, PCI_MMIO_BUMP_SIZE
                end
                addr @t1, pci_mmio_bump
                mem64[t1] = a0
                a2 = a0
                a2 += a1
                if a2 <u a0 then
                    a2 := a0                            // u64 wraparound guard: 0-byte window
                end
                addr @t1, pci_mmio_end
                mem64[t1] = a2

                a1 = mem64[t0 + pt.PlatformInfo.flags]
                a2 := a1
                a2 &= pt.PLAT_F_ACPI
                mem64[stack + frame.is_acpi] = a2
                a1 &= pt.PLAT_F_ECAM
                a2 = mem64[t0 + pt.PlatformInfo.ecam_pa]
                if a1 ~= 0 then
                    if a2 ~= 0 then
                        addr @t1, pci_ecam_pa
                        mem64[t1] = a2
                        a0 = 1
                        addr @t1, pci_ecam_enabled
                        mem32[t1] = a0:32
                        a0 = mem8[t0 + pt.PlatformInfo.ecam_bus_start]
                        a1 = mem8[t0 + pt.PlatformInfo.ecam_bus_end]
                        addr @t1, pci_ecam_bus_start
                        mem32[t1] = a0:32
                        addr @t1, pci_ecam_bus_end
                        mem32[t1] = a1:32
                        // Bridge-aware enumeration: start with root bus [bus_start..bus_start], dynamically
                        // expanding bus_end up to ecam_bus_end (max 255) whenever Type-1 PCI-to-PCI bridges exist!
                        if a1 >u 255 then
                            a1 = 255
                        end
                        mem64[stack + frame.bus_start] = a0
                        mem64[stack + frame.bus_end] = a0
                        mem64[stack + frame.bus_limit] = a1
                        goto .pci_scan_start
                    end
                end

                // No ECAM from firmware: fallback to legacy 0xCF8/0xCFC PIO on x86_64, skip PCI on aarch64
                a0 = 0
                addr @t1, pci_ecam_enabled
                mem32[t1] = a0:32
                t0 = PCI_HAS_LEGACY_PIO
                if t0 ~= 0 then
                    mem64[stack + frame.bus_start] = a0
                    mem64[stack + frame.bus_end] = a0
                    a1 = 255
                    mem64[stack + frame.bus_limit] = a1
                else
                    a0 = 1
                    mem64[stack + frame.bus_start] = a0
                    a1 = 0
                    mem64[stack + frame.bus_end] = a1
                    mem64[stack + frame.bus_limit] = a1
                end

            .pci_scan_start:
                // Bridge-aware PCIe bus scan: maps 1 MiB ECAM window only for root bus & discovered bridge buses!
                bus_i = mem64[stack + frame.bus_start]
                t1 = mem64[stack + frame.bus_end]
                while bus_i <=u t1 do
                    addr @t0, pci_ecam_enabled
                    t0:32 = mem32[t0]
                    if t0:32 ~= 0 then
                        a0 = bus_i
                        t1 = mem64[stack + frame.is_acpi]
                        if t1 == 0 then
                            t0 = mem64[stack + frame.bus_start]
                            if t0 ~= 0 then
                                a0 -= t0                // FDT reg starts at ecam_bus_start; ACPI MCFG Base Address is Bus-0 relative
                            end
                        end
                        a0 <<= 20                       // 1 MiB per bus
                        addr @t0, pci_ecam_pa
                        t0 = mem64[t0]
                        a0 += t0
                        movi @a1, 0x100000              // 1 MiB per bus
                        a2 = typ.MEM_ATTR_UC
                        invoke vmm.vmm_map_mmio
                        if r1 ~= err.OK then
                            break
                        end
                        addr @t0, pci_ecam_bus_va
                        mem64[t0 + bus_i * 8] = r0
                    end

                    pdev = 0
                    while pdev <u 32 do
                        fn_lim = 1
                        t0 = 0
                        mem64[stack + frame.fn_i] = t0
                        while t0 <u fn_lim do
                            a0 = bus_i
                            a0 <<= 8
                            t1 = pdev
                            t1 <<= 3
                            a0 |= t1
                            a0 |= t0
                            mem64[stack + frame.bdf_s] = a0
                            a1 = 0x00
                            invoke pci_cfg_read32
                            vd := r0
                            t0 = vd
                            t0 &= 0xffff
                            movi @t1, 0xffff
                            if t0 == t1 then
                                t0 = mem64[stack + frame.fn_i]
                                if t0 == 0 then
                                    break
                                end
                                goto .next_fn
                            end
                            // Inspect Header Type (+0x0E): bit 7 (multi-function on fn 0) & bits [6:0] == 1 (PCI-to-PCI bridge)
                            a0 = mem64[stack + frame.bdf_s]
                            a1 = 0x0c
                            invoke pci_cfg_read32
                            r0 >>= 16
                            t1 = mem64[stack + frame.fn_i]
                            if t1 == 0 then
                                t0 := r0
                                t0 &= 0x80
                                if t0 ~= 0 then
                                    fn_lim = 8
                                end
                            end
                            t0 := r0
                            t0 &= 0x7f
                            if t0 == 1 then
                                // Type-1 PCI-to-PCI Bridge / PCIe Root Port: expand scan to Subordinate Bus (+0x18[23:16])
                                a0 = mem64[stack + frame.bdf_s]
                                a1 = 0x18
                                invoke pci_cfg_read32
                                t0 := r0
                                t0 >>= 8
                                t0 &= 0xff              // secondary bus
                                r0 >>= 16
                                r0 &= 0xff              // subordinate bus
                                if t0 >u r0 then
                                    r0 := t0
                                end
                                t1 = mem64[stack + frame.bus_limit]
                                if r0 >u t1 then
                                    r0 := t1
                                end
                                t1 = mem64[stack + frame.bus_end]
                                if r0 >u t1 then
                                    mem64[stack + frame.bus_end] = r0
                                end
                            end
                            t0 = vd
                            t0 &= 0xffff
                            movi @t1, PCI_VENDOR_VIRTIO
                            if t0 == t1 then
                                t1 = vd
                                t1 >>= 16
                                t1 &= 0xffff
                                a1 = 0
                                movi @t0, 0x1000
                                if t1 >=u t0 then
                                    t1 -= t0
                                    match t1
                                    when (PCI_DEV_BLK_MODERN - 0x1000), (PCI_DEV_BLK_LEGACY - 0x1000) then
                                        a1 = devt.DEV_KIND_BLK
                                    when (PCI_DEV_RNG_MODERN - 0x1000), (PCI_DEV_RNG_LEGACY - 0x1000) then
                                        a1 = devt.DEV_KIND_RNG
                                    when (PCI_DEV_NET_MODERN - 0x1000), (PCI_DEV_NET_LEGACY - 0x1000) then
                                        a1 = devt.DEV_KIND_NET
                                    when (PCI_DEV_GPU_MODERN - 0x1000) then
                                        a1 = devt.DEV_KIND_DISPLAY
                                    when (PCI_DEV_INPUT_MODERN - 0x1000) then
                                        a1 = devt.DEV_KIND_INPUT
                                    end
                                end
                                if a1 ~= 0 then
                                    a0 = mem64[stack + frame.bdf_s]
                                    a2 := vd
                                    invoke virtio_probe_pci
                                end
                            else
                                a0 = mem64[stack + frame.bdf_s]
                                a1 := vd
                                invoke baremetal_probe_pci
                            end
                            a0 = mem64[stack + frame.bdf_s]
                            a1 := vd
                            invoke pci_raw_record_endpoint
                        .next_fn:
                            t0 = mem64[stack + frame.fn_i]
                            t0 += 1
                            mem64[stack + frame.fn_i] = t0
                        end
                        pdev += 1
                    end
                    bus_i += 1
                    t1 = mem64[stack + frame.bus_end]
                end

                // Register UEFI GOP linear framebuffer as DEV_KIND_DISPLAY if present & no VirtIO-GPU
                t0 = mem64[boot + bi.RubyBootInfo.flags]
                t0 &= bi.BOOT_FLAG_FB
                if t0 ~= 0 then
                    addr @t1, dev_disp_idx
                    t1:32 = mem32[t1]
                    if t1:32 == 0 then
                        a0 = devt.DEV_KIND_DISPLAY
                        invoke dev_alloc_static_slot
                        if r0 ~= 0 then
                            pdev := r0
                            vd := r1
                            addr @t0, disp_drv_ptr
                            t0 = mem64[t0]
                            if t0 ~= 0 then
                                a0 := boot
                                a1 := vd
                                t0 = mem64[t0 + lt.DisplayTable.gop_init]
                                invoke_ind @t0 // advise:contract lt.cb_disp_gop_init_fn
                                if r0 == err.OK then
                                    addr @t0, dev_disp_idx
                                    mem32[t0] = pdev:32
                                end
                            end
                        end
                    end
                end

                // Always register canonical seat Input Device (DEV_KIND_INPUT)
                a0 = devt.DEV_KIND_INPUT
                invoke dev_alloc_static_slot
                if r0 ~= 0 then
                    addr @t0, dev_in_idx
                    mem32[t0] = r0:32
                end

                // Expose bare-metal CSPRNG fallback as DEV_KIND_RNG when no VirtIO-Rng is present
                addr @t0, dev_rng_idx
                t0:32 = mem32[t0]
                if t0:32 == 0 then
                    a0 = devt.DEV_KIND_RNG
                    invoke dev_alloc_static_slot
                    if r0 ~= 0 then
                        t1 = RNG_BACKEND_HW
                        mem32[r1 + lt.DevRec.backend] = t1:32
                        addr @t0, dev_rng_idx
                        mem32[t0] = r0:32
                        invoke btui.btui_is_verbose
                        if r0 ~= 0 then
                            addr @a0, str_dev_hw_rng
                            invoke serial.write_cstr
                        end
                    end
                end

                // Always register canonical Read-Only System Telemetry Device (DEV_KIND_TELEMETRY)
                a0 = devt.DEV_KIND_TELEMETRY
                invoke dev_alloc_static_slot
                if r0 ~= 0 then
                    addr @t0, dev_telem_idx
                    mem32[t0] = r0:32
                end

                // Probe & initialize x86 PS/2 i8042 keyboard & AUX mouse safely via InputTable (no-op on aarch64!)
                addr @t0, input_drv_ptr
                t0 = mem64[t0]
                if t0 ~= 0 then
                    t0 = mem64[t0 + lt.InputTable.ps2_init]
                    invoke_ind @t0 // advise:contract lt.cb_in_ps2_init_fn
                    if r0 ~= 0 then
                        addr @t0, dev_input_active
                        t1 = 1
                        mem32[t0] = t1:32
                    end
                    if r1 ~= 0 then
                        addr @t0, dev_irq_enabled
                        t1 = 1
                        mem32[t0] = t1:32
                    end
                end
            end
            ret
        end

    // ---- VirtIO-Rng Synchronous Read (arg0=dev_rec, arg1=out_len <= 64, cpu) -> (ret0=bytes, ret1=err) ----
    // Writes random bytes into dev_rec.scratch_va[0..out_len)
    align 4
    contract virtio_rng_read_locked
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 160
        stack_net 0
    end
    virtio_rng_read_locked:
        do
            let in_dr @ abi.arg0, in_len @ abi.arg1
            let dr @ abi.s0, nlen @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1

            frame save abi.lr, abi.s0, abi.s1, align 16
                dr = in_dr
                nlen = in_len
                a0 = mem64[dr + lt.DevRec.scratch_va]
                a1 := nlen
                a2 = 2                                  // clean+invalidate before device DMA write
                invoke mmio.dma_cache_sync

                a0 = mem64[dr + lt.DevRec.vq + lt.VirtqState.va]
                a1 = 0
                a2 = mem64[dr + lt.DevRec.scratch_pa]
                a3 := nlen
                a4 = VIRTQ_DESC_F_WRITE
                a5 = 0
                invoke virtio_desc_set

                a0 := dr
                a1 = 0
                a2 = 0
                invoke virtio_vq_kick_and_wait
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                else
                    a0 = mem64[dr + lt.DevRec.scratch_va]
                    a1 := nlen
                    a2 = 2                              // FOR_CPU after device DMA write
                    invoke mmio.dma_cache_sync
                    r0 := nlen
                    r1 = err.OK
                end
            end
            ret
        end

    // ---- VirtIO-Blk Scatter-Gather I/O (caller holds dev_lock!) ----
    // virtio_blk_rw_locked(arg0=dev_rec, arg1=op(0=R,1=W,4=FLUSH), arg2=sector, arg3=pa_list_va, arg4=byte_off_in_first_page, arg5=byte_len) -> ret0=err
    // If pa_list_va == 0 (for FLUSH), submits header+status only. If byte_off_in_first_page has bit 63 set, pa_list_va is a SINGLE raw PA!
    align 4
    contract virtio_blk_rw_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    virtio_blk_rw_locked:
        do
            let in_dr @ abi.arg0, in_op @ abi.arg1, in_sec @ abi.arg2
            let in_pal @ abi.arg3, in_off @ abi.arg4, in_len @ abi.arg5
            let dr @ abi.s0, qva @ abi.s1, rem @ abi.s2, d_i @ abi.s3, p_i @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(op_s: u64, pal_s: u64, off_s: u64), align 16
                dr = in_dr
                mem64[stack + frame.op_s] = in_op
                mem64[stack + frame.pal_s] = in_pal
                mem64[stack + frame.off_s] = in_off
                rem = in_len

                t0:32 = mem32[dr + lt.DevRec.offlined]
                if t0:32 ~= 0 then
                    r0 = err.ERR_DEVICE_LOST
                    goto .done
                end

                // Build 16-byte virtio_blk_req header at scratch_va[0..16), status at scratch_va[0x40]
                t0 = mem64[dr + lt.DevRec.scratch_va]
                mem32[t0 + 0] = in_op:32                // type
                t1 = 0
                mem32[t0 + 4] = t1:32                   // reserved
                mem64[t0 + 8] = in_sec                  // sector (512B units)
                t1 = 0xff
                mem8[t0 + 0x40] = t1                    // sentinel status byte
                // Clean header/discard + clean/invalidate status line before DMA
                a0 := t0
                a1 = 0x80
                a2 = 2
                invoke mmio.dma_cache_sync

                qva = mem64[dr + lt.DevRec.vq + lt.VirtqState.va]
                // desc[0]: 16B header (device-readable, NEXT -> 1)
                a0 := qva
                a1 = 0
                a2 = mem64[dr + lt.DevRec.scratch_pa]
                a3 = 16
                a4 = VIRTQ_DESC_F_NEXT
                a5 = 1
                invoke virtio_desc_set

                d_i = 1
                p_i = 0
                while rem ~= 0 do
                    if d_i >=u (VIRTQ_SIZE - 2) then
                        r0 = err.ERR_RANGE
                        goto .done
                    end
                    t0 = mem64[stack + frame.off_s]
                    t1 = 1
                    t1 <<= 63
                    a0 = t0
                    a0 &= t1
                    if a0 ~= 0 then
                        // Single contiguous raw PA mode!
                        a2 = mem64[stack + frame.pal_s]
                        a3 := rem
                    else
                        // Scatter-gather page array mode!
                        a0 = mem64[stack + frame.pal_s]
                        a2 = mem64[a0 + p_i * 8]
                        a1 = mem64[stack + frame.off_s]
                        if p_i == 0 then
                            a2 += a1
                            t1 = typ.PAGE_SIZE
                            t1 -= a1
                        else
                            t1 = typ.PAGE_SIZE
                        end
                        if rem <u t1 then
                            a3 := rem
                        else
                            a3 := t1
                        end
                    end

                    a0 := qva
                    a1 := d_i
                    a4 = VIRTQ_DESC_F_NEXT
                    t0 = mem64[stack + frame.op_s]
                    if t0 == VIRTIO_BLK_T_IN then
                        a4 |= VIRTQ_DESC_F_WRITE        // device writes read data to RAM
                    end
                    a5 = d_i
                    a5 += 1
                    invoke virtio_desc_set

                    rem -= a3
                    d_i += 1
                    p_i += 1
                end

                // Final desc[d_i]: 1-byte status (device-writable)
                a0 := qva
                a1 := d_i
                a2 = mem64[dr + lt.DevRec.scratch_pa]
                a2 += 0x40
                a3 = 1
                a4 = VIRTQ_DESC_F_WRITE
                a5 = 0
                invoke virtio_desc_set

                a0 := dr
                a1 = 0
                a2 = 0
                invoke virtio_vq_kick_and_wait
                if r0 ~= err.OK then
                    goto .done
                end

                a0 = mem64[dr + lt.DevRec.scratch_va]
                a0 += 0x40
                a1 = 64
                a2 = 2                                  // FOR_CPU for hardware-written status byte
                invoke mmio.dma_cache_sync
                t0 = mem64[dr + lt.DevRec.scratch_va]
                t1 = mem8[t0 + 0x40]
                if t1 == 0 then
                    r0 = err.OK
                else
                    r0 = err.ERR_IO
                end
            .done:
            end
            ret
        end

    // ---- VirtIO-Blk Discard (caller holds dev_lock!) ----
    // virtio_blk_discard_locked(arg0=dev_rec, arg1=start_sector, arg2=num_sectors) -> ret0=err
    // Completes OK cleanly if device does not advertise VIRTIO_BLK_F_DISCARD (bit 13) or replies UNSUPP.
    align 4
    contract virtio_blk_discard_locked
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 288
        stack_net 0
    end
    virtio_blk_discard_locked:
        do
            let in_dr @ abi.arg0, in_sec @ abi.arg1, in_nsec @ abi.arg2
            let dr @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            t0:32 = mem32[in_dr + lt.DevRec.offlined]
            if t0:32 ~= 0 then
                r0 = err.ERR_DEVICE_LOST
                ret
            end
            t0:32 = mem32[in_dr + lt.DevRec.aux0]
            t0 &= (1 << 13)                             // VIRTIO_BLK_F_DISCARD
            if t0 == 0 then
                r0 = err.OK
                ret
            end
            movi @t0, 0xffffffff
            if in_nsec >u t0 then
                r0 = err.ERR_RANGE
                ret
            end

            frame save abi.lr, abi.s0, align 16
                dr = in_dr
                // Populate 16-byte virtio_blk_discard_write_zeroes descriptor at scratch_va[0x20..0x30)
                t0 = mem64[dr + lt.DevRec.scratch_va]
                mem64[t0 + 0x20] = in_sec
                mem32[t0 + 0x28] = in_nsec:32
                t1 = 0
                mem32[t0 + 0x2c] = t1:32

                a0 := dr
                a1 = VIRTIO_BLK_T_DISCARD
                a2 = 0
                a3 = mem64[dr + lt.DevRec.scratch_pa]
                a3 += 0x20
                a4 = 1
                a4 <<= 63                               // single contiguous raw PA mode
                a5 = 16
                invoke virtio_blk_rw_locked
                t0 = err.ERR_IO
                if r0 == t0 then
                    t0 = mem64[dr + lt.DevRec.scratch_va]
                    t1 = mem8[t0 + 0x40]
                    if t1 == 2 then                     // VIRTIO_BLK_S_UNSUPP -> advisory discard OK
                        r0 = err.OK
                    end
                end
            end
            ret
        end

    // ---- virtio_blk_read_batch_locked(arg0=DevRec*, arg1=bat_ptr (32B*N), arg2=count (1..16), arg3=dma_i, arg4=scope_base, arg5=scope_len, cpu) ----
    // Enqueues up to 16 single-page VirtIO-Blk READs onto Q0 with ONE MMIO doorbell kick!
    // Input per 32B item: +0x00 user_key, +0x08 req_id, +0x10 target_off, +0x18 (len<<48)|buf_off.
    // Output per 32B item: +0x10 len, +0x18 status (OK or negative ERR_*).
    align 4
    contract virtio_blk_read_batch_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 288
        stack_net 0
    end
    virtio_blk_read_batch_locked:
        do
            let dr @ abi.s0, bat @ abi.s1, cnt @ abi.s2, drec @ abi.s3, i @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(n_sub: u64, qva: u64, sva: u64, spa: u64, dpa: u64, dlen: u64, hpa: u64, sbase: u64, ecap: u64), align 16
                dr = a0
                bat = a1
                cnt = a2
                mem64[stack + frame.sbase] = a4
                if a5 == 0 then
                    t0 = mem64[dr + lt.DevRec.cap_bytes]
                else
                    t0 := a5
                end
                mem64[stack + frame.ecap] = t0
                drec = a3
                movi @t0, DmaBufRec.SIZE
                drec *= t0
                addr @t0, dmabufs_pool
                drec += t0

                t0 = mem64[dr + lt.DevRec.vq + lt.VirtqState.va]
                mem64[stack + frame.qva] = t0
                t0 = mem64[dr + lt.DevRec.scratch_va]
                mem64[stack + frame.sva] = t0
                t0 = mem64[dr + lt.DevRec.scratch_pa]
                mem64[stack + frame.spa] = t0
                t0 = 0
                mem64[stack + frame.n_sub] = t0

                t0:32 = mem32[dr + lt.DevRec.kind]
                if t0:32 ~= devt.DEV_KIND_BLK then
                    a0 = err.ERR_UNSUPPORTED
                    goto .fail_all
                end
                t0:32 = mem32[drec + DmaBufRec.in_use]
                if t0:32 ~= 1 then
                    a0 = err.ERR_BAD_HANDLE
                    goto .fail_all
                end
                t0:32 = mem32[drec + DmaBufRec.quarantined]
                if t0:32 ~= 0 then
                    a0 = err.ERR_DEVICE_LOST
                    goto .fail_all
                end
                // Enforce DmaBuf device binding: dev_slot(DmaBufRec.dev_idx) == dr <==> DmaBufRec.dev_idx == DevSession.dev_idx
                t0:32 = mem32[drec + DmaBufRec.dev_idx]
                invoke dev_slot
                if t0 ~= dr then
                    a0 = err.ERR_ACCESS
                    goto .fail_all
                end
                t0:32 = mem32[drec + DmaBufRec.dir]
                t0 &= devt.DMA_DIR_FROM_DEV
                if t0 == 0 then
                    a0 = err.ERR_ACCESS
                    goto .fail_all
                end

                i = 0
                while i <u cnt do
                    a0 = i
                    a0 <<= 5
                    a0 += bat
                    a1 = mem64[a0 + 0x10]               // target_off
                    a2 = mem64[a0 + 0x18]               // (len<<48) | buf_off
                    a3 = a2
                    a3 >>= 48                           // len
                    mem64[a0 + 0x10] = a3               // save len for CQ result0!
                    mem64[stack + frame.dlen] = a3
                    movi @t0, 0x0000ffffffffffff
                    a2 &= t0                            // buf_off

                    // Defense-in-depth: require 0 < dlen <= 4096 and single-page (buf_off & 0xfff) + dlen <= 4096!
                    if a3 == 0 then
                        goto .item_range
                    end
                    movi @t0, typ.PAGE_SIZE
                    if a3 >u t0 then
                        goto .item_range
                    end
                    t1 = a2
                    t1 &= typ.PAGE_OFFSET_MASK
                    t1 += a3
                    if t1 >u t0 then
                        goto .item_range
                    end

                    t0 = mem64[stack + frame.ecap]
                    if a1 >u t0 then
                        goto .item_range
                    end
                    t0 -= a1
                    if a3 >u t0 then
                        goto .item_range
                    end
                    t0 = mem64[drec + DmaBufRec.len_bytes]
                    if a2 >u t0 then
                        goto .item_range
                    end
                    t0 -= a2
                    if a3 >u t0 then
                    .item_range:
                        t1 = err.ERR_RANGE
                        mem64[a0 + 0x18] = t1
                        goto .next_b
                    end

                    t0 = a2
                    t0 >>= typ.PAGE_SHIFT
                    t1 = mem64[drec + DmaBufRec.start_page]
                    t0 += t1
                    t1 = mem64[drec + DmaBufRec.pages_pa_va]
                    t0 = mem64[t1 + t0 * 8]
                    a2 &= typ.PAGE_OFFSET_MASK
                    t0 += a2                            // data_pa
                    mem64[stack + frame.dpa] = t0

                    a4 = mem64[stack + frame.n_sub]     // scratch slot k (0..15)
                    mem64[a0 + 0x18] = a4               // positive 0..15 -> submitted!
                    a5 = a4
                    a5 <<= 5
                    t1 = mem64[stack + frame.sva]
                    t1 += a5
                    r0 = VIRTIO_BLK_T_IN
                    mem32[t1 + 0] = r0:32
                    r0 = 0
                    mem32[t1 + 4] = r0:32
                    r0 = mem64[stack + frame.sbase]
                    a1 += r0
                    a1 >>= 9
                    mem64[t1 + 8] = a1
                    r0 = 0xff
                    mem8[t1 + 16] = r0

                    // head_desc = k * 3; set 3 chained descriptors via virtio_desc_set!
                    t1 = a4
                    t1 <<= 1
                    t1 += a4                            // t1 = head_desc (preserved across virtio_desc_set!)
                    a2 = mem64[stack + frame.spa]
                    a2 += a5
                    mem64[stack + frame.hpa] = a2

                    a0 = mem64[stack + frame.qva]
                    a1 := t1
                    a3 = 16
                    a4 = VIRTQ_DESC_F_NEXT
                    a5 = t1
                    a5 += 1
                    invoke virtio_desc_set

                    a1 = t1
                    a1 += 1
                    a2 = mem64[stack + frame.dpa]
                    a3 = mem64[stack + frame.dlen]
                    a4 = VIRTQ_DESC_F_NEXT | VIRTQ_DESC_F_WRITE
                    a5 = t1
                    a5 += 2
                    invoke virtio_desc_set

                    a1 = t1
                    a1 += 2
                    a2 = mem64[stack + frame.hpa]
                    a2 += 16
                    a3 = 1
                    a4 = VIRTQ_DESC_F_WRITE
                    a5 = 0
                    invoke virtio_desc_set

                    a4 = mem64[stack + frame.n_sub]
                    a2:32 = mem32[dr + lt.DevRec.vq + lt.VirtqState.avail_idx]
                    a2 += a4
                    a3:32 = mem32[dr + lt.DevRec.vq + lt.VirtqState.qsize]
                    if a3 == 0 then
                        a3 = VIRTQ_SIZE
                    end
                    a3 -= 1
                    a2 &= a3
                    a0 += VIRTQ_AVAIL_RING_OFF
                    mem16[a0 + a2 * 2] = t1

                    a4 += 1
                    mem64[stack + frame.n_sub] = a4
                .next_b:
                    i += 1
                end

                a4 = mem64[stack + frame.n_sub]
                if a4 ~= 0 then
                    // Non-coherent ARM64 DMA sync: flush batch headers & invalidate status bytes before kick
                    a0 = mem64[stack + frame.sva]
                    a1 = 512
                    a2 = 2
                    invoke mmio.dma_cache_sync
                    // Single MMIO doorbell write & wait for the entire batch!
                    a0 := dr
                    a1 = 0
                    a2 = mem64[stack + frame.n_sub]
                    invoke virtio_vq_commit_kick
                    a0 := dr
                    a1 = 0
                    a2 = mem64[stack + frame.n_sub]
                    movi @a3, 20000000
                    invoke virtio_vq_wait_used
                    if r0 ~= err.OK then
                        a0 := r0
                        goto .fail_all
                    end
                    a0 = mem64[stack + frame.sva]
                    a1 = 512
                    a2 = 2                              // FOR_CPU for device-written status bytes
                    invoke mmio.dma_cache_sync

                    i = 0
                    while i <u cnt do
                        a0 = i
                        a0 <<= 5
                        a0 += bat
                        a1 = mem64[a0 + 0x18]
                        if a1 <u 32 then
                            a1 <<= 5
                            t1 = mem64[stack + frame.sva]
                            t1 += a1
                            t0 = mem8[t1 + 16]
                            if t0 == 0 then
                                t1 = mem64[a0 + 0x10]
                                addr @a2, telem_blk_read_bytes
                                a3 = mem64[a2]
                                a3 += t1
                                mem64[a2] = a3
                                addr @a2, telem_blk_ops
                                a3 = mem64[a2]
                                a3 += 1
                                mem64[a2] = a3
                                t1 = err.OK
                            else
                                t1 = err.ERR_IO
                            end
                            mem64[a0 + 0x18] = t1
                        end
                        i += 1
                    end
                end
                goto .done

            .fail_all:
                i = 0
                while i <u cnt do
                    a1 = i
                    a1 <<= 5
                    a1 += bat
                    mem64[a1 + 0x18] = a0
                    i += 1
                end
            .done:
            end
            ret
        end

    // ---- nvme_blk_read_batch_locked(arg0=DevRec*, arg1=bat_ptr (32B*N), arg2=count (1..16), arg3=dma_i, arg4=scope_base, arg5=scope_len) ----
    // Dispatches SQ-ring batched single-page IO_OP_READ items to bare-metal NVMe via HwDriversTable.nvme_rw.
    align 4
    contract nvme_blk_read_batch_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 352
        stack_net 0
    end
    nvme_blk_read_batch_locked:
        do
            let dr @ abi.s0, bat @ abi.s1, cnt @ abi.s2, drec @ abi.s3, i @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(sbase: u64, ecap: u64, rw_fn: u64), align 16
                dr = a0
                bat = a1
                cnt = a2
                mem64[stack + frame.sbase] = a4
                if a5 == 0 then
                    t0 = mem64[dr + lt.DevRec.cap_bytes]
                else
                    t0 := a5
                end
                mem64[stack + frame.ecap] = t0
                drec = a3
                movi @t0, DmaBufRec.SIZE
                drec *= t0
                addr @t0, dmabufs_pool
                drec += t0

                addr @t0, hw_drivers_ptr
                t0 = mem64[t0]
                if t0 == 0 then
                    a0 = err.ERR_UNSUPPORTED
                    goto .fail_all
                end
                t0 = mem64[t0 + lt.HwDriversTable.nvme_rw]
                if t0 == 0 then
                    a0 = err.ERR_UNSUPPORTED
                    goto .fail_all
                end
                mem64[stack + frame.rw_fn] = t0

                t0:32 = mem32[dr + lt.DevRec.kind]
                if t0:32 ~= devt.DEV_KIND_BLK then
                    a0 = err.ERR_UNSUPPORTED
                    goto .fail_all
                end
                t0:32 = mem32[drec + DmaBufRec.in_use]
                if t0:32 ~= 1 then
                    a0 = err.ERR_BAD_HANDLE
                    goto .fail_all
                end
                t0:32 = mem32[drec + DmaBufRec.quarantined]
                if t0:32 ~= 0 then
                    a0 = err.ERR_DEVICE_LOST
                    goto .fail_all
                end
                // Enforce DmaBuf device binding: dev_slot(DmaBufRec.dev_idx) == dr <==> DmaBufRec.dev_idx == DevSession.dev_idx
                t0:32 = mem32[drec + DmaBufRec.dev_idx]
                invoke dev_slot
                if t0 ~= dr then
                    a0 = err.ERR_ACCESS
                    goto .fail_all
                end
                t0:32 = mem32[drec + DmaBufRec.dir]
                t0 &= devt.DMA_DIR_FROM_DEV
                if t0 == 0 then
                    a0 = err.ERR_ACCESS
                    goto .fail_all
                end

                i = 0
                while i <u cnt do
                    a0 = i
                    a0 <<= 5
                    a0 += bat
                    a1 = mem64[a0 + 0x10]               // target_off
                    a2 = mem64[a0 + 0x18]               // (len<<48) | buf_off
                    a3 = a2
                    a3 >>= 48                           // len
                    mem64[a0 + 0x10] = a3
                    movi @t0, 0x0000ffffffffffff
                    a2 &= t0                            // buf_off

                    if a3 == 0 then
                        goto .item_range
                    end
                    t0 = mem64[stack + frame.ecap]
                    if a1 >u t0 then
                        goto .item_range
                    end
                    t0 -= a1
                    if a3 >u t0 then
                        goto .item_range
                    end
                    t0 = mem64[drec + DmaBufRec.len_bytes]
                    if a2 >u t0 then
                        goto .item_range
                    end
                    t0 -= a2
                    if a3 >u t0 then
                    .item_range:
                        t1 = err.ERR_RANGE
                        mem64[a0 + 0x18] = t1
                        goto .next_i
                    end

                    t0 = mem64[stack + frame.sbase]
                    a1 += t0
                    a1 >>= 9                            // lba_512
                    a5 = a2
                    a5 &= typ.PAGE_OFFSET_MASK          // page_off
                    a4 = a2
                    a4 >>= typ.PAGE_SHIFT
                    t0 = mem64[drec + DmaBufRec.start_page]
                    a4 += t0                            // start_page
                    a2 := a3
                    a2 >>= 9                            // nsectors_512
                    a3 = mem64[drec + DmaBufRec.pages_pa_va]
                    a0 = 0                              // is_write = 0 (READ)
                    t0 = mem64[stack + frame.rw_fn]
                    invoke_ind @t0 // advise:contract lt.cb_hw_nvme_rw_fn
                    a1 = i
                    a1 <<= 5
                    a1 += bat
                    mem64[a1 + 0x18] = r0
                    if r0 == err.OK then
                        t1 = mem64[a1 + 0x10]
                        addr @a2, telem_blk_read_bytes
                        a3 = mem64[a2]
                        a3 += t1
                        mem64[a2] = a3
                        addr @a2, telem_blk_ops
                        a3 = mem64[a2]
                        a3 += 1
                        mem64[a2] = a3
                    end
                .next_i:
                    i += 1
                end
                goto .done

            .fail_all:
                i = 0
                while i <u cnt do
                    a1 = i
                    a1 <<= 5
                    a1 += bat
                    mem64[a1 + 0x18] = a0
                    i += 1
                end
            .done:
            end
            ret
        end

    // ---- Internal helper: resolve DevSession + DevRec under dev_lock ----
    // dev_resolve_session_locked(arg0=sess_idx) -> (ret0=dr, ret1=err)
    align 4
    contract dev_resolve_session_locked
        inputs    abi.arg0
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    dev_resolve_session_locked:
        do
            let sidx @ abi.arg0, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            if sidx == 0 then
                goto .bad
            end
            if sidx >=u MAX_DEV_SESSIONS then
                goto .bad
            end
            t0 := sidx
            movi @t1, DevSession.SIZE
            t0 *= t1
            addr @t1, sessions_pool
            t0 += t1
            t1:32 = mem32[t0 + DevSession.in_use]
            if t1:32 == 0 then
            .bad:
                r0 = 0
                r1 = err.ERR_BAD_HANDLE
                ret
            end
            t1:32 = mem32[t0 + DevSession.dev_idx]
            r0 = t1
            movi @r1, lt.DevRec.SIZE
            r0 *= r1
            addr @r1, devs_pool
            r0 += r1
            t1:32 = mem32[r0 + lt.DevRec.offlined]
            if t1:32 ~= 0 then
                goto .lost
            end
            // If session holds a lease, verify lease_epoch still matches current lt.DevRec.lease_epoch!
            t1:32 = mem32[t0 + DevSession.has_lease]
            if t1:32 ~= 0 then
                t0 = mem64[t0 + DevSession.lease_epoch]
                t1 = mem64[r0 + lt.DevRec.lease_epoch]
                if t0 ~= t1 then
                .lost:
                    r0 = 0
                    r1 = err.ERR_DEVICE_LOST
                    ret
                end
            end
            r1 = err.OK
            ret
        end

    // net_has_orphaned_dma_locked(arg0=dma_idx) -> ret0=1 if ANY live (in_use==1) or orphaned (in_use==2) NetRxSlot references dma_idx
    align 4
    contract net_has_orphaned_dma_locked
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    net_has_orphaned_dma_locked:
        do
            let didx @ abi.arg0, i @ abi.arg1, rec @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            addr @rec, net_rx_slots
            addr @t0, net_rx_dma
            i = 0
            while i <u MAX_NET_RX_SLOTS do
                t1:32 = mem32[rec + NetRxSlot.in_use]
                if t1:32 ~= 0 then
                    t1:32 = mem32[t0 + i * 4]
                    if t1:32 == didx:32 then
                        r0 = 1
                        ret
                    end
                end
                rec += NetRxSlot.SIZE
                i += 1
            end
            r0 = 0
            ret
        end

    // dmabuf_unpin_all_locked(arg0=DmaBufRec*, arg1=is_quarantine, cpu) — unmaps IOVA + flushes IOTLB, then unpins/quarantines PMM frames
    align 4
    contract dmabuf_unpin_all_locked
        inputs    abi.arg0, abi.arg1, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
    dmabuf_unpin_all_locked:
        do
            let rec @ abi.s0, quar @ abi.s1, pi @ abi.s2, np @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                rec = a0
                quar = a1
                np:32 = mem32[rec + DmaBufRec.num_pages]

                // 1. Unmap all IOVA pages + synchronous hardware IOTLB flush BEFORE releasing or quarantining PMM frames!
                t0:32 = mem32[rec + DmaBufRec.iommu_dom_id]
                if t0:32 ~= 0 then
                    t1 = mem64[rec + DmaBufRec.iova_base]
                    if t1 ~= 0 then
                        pi = 0
                        while pi <u np do
                            a0:32 = mem32[rec + DmaBufRec.iommu_dom_id]
                            a1 = mem64[rec + DmaBufRec.iova_base]
                            t0 = pi
                            t0 <<= typ.PAGE_SHIFT
                            a1 += t0
                            invoke iommu.iommu_domain_unmap
                            pi += 1
                        end
                    end
                    t0 = 0
                    mem32[rec + DmaBufRec.iommu_dom_id] = t0:32
                    mem64[rec + DmaBufRec.iova_base] = t0
                end

                // 2. Unpin or quarantine all backing PMM frames
                pi = 0
                while pi <u np do
                    t0 = mem64[rec + DmaBufRec.pages_pa_va]
                    t1 = mem64[rec + DmaBufRec.start_page]
                    t1 += pi
                    a0 = mem64[t0 + t1 * 8]
                    if quar ~= 0 then
                        addr @t0, dev_last_quar_pa
                        mem64[t0] = a0
                        invoke pmm.pmm_quarantine_frame
                    else
                        invoke pmm.pmm_unpin_frame
                    end
                    pi += 1
                end
            end
            ret
        end

    // ---- Verified L3 -> L4 Callbacks: B5 Process Teardown & Periodic Device Poll ----
    // dev_on_proc_teardown(arg0=proc_idx, cpu) — matches devt.cb_dev_teardown_fn!
    // Unpins normal DmaBufs; on FI_DEV_WEDGE_RESET (permanent), offlines device & quarantines ALL pinned PFNs!
    align 4
    contract dev_on_proc_teardown
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 384
        stack_net 0
    end
    dev_on_proc_teardown:
        do
            let in_p @ abi.arg0
            let pidx @ abi.s0, saved @ abi.s1, i @ abi.s2, rec @ abi.s3, pi @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ndrop: u64, more_s: u64, vdrop: u16[32]), align 16
                pidx = in_p
            .teardown_pass:
                t0 = 0
                mem64[stack + frame.ndrop] = t0
                mem64[stack + frame.more_s] = t0
                invoke dev_lock_take
                saved := r0

                // 1. Mark any pending VirtIO-Net RX slots owned by this dying process ORPHANED (in_use=2)
                addr @rec, net_rx_slots
                i = 0
                while i <u MAX_NET_RX_SLOTS do
                    t0:32 = mem32[rec + NetRxSlot.in_use]
                    if t0:32 == 1 then
                        t0:32 = mem32[rec + NetRxSlot.owner_proc]
                        if t0:32 == pidx:32 then
                            t0 = 2
                            mem32[rec + NetRxSlot.in_use] = t0:32
                            t0 = 0
                            mem32[rec + NetRxSlot.owner_proc] = t0:32
                        end
                    end
                    rec += NetRxSlot.SIZE
                    i += 1
                end

                // 2. Unpin/quarantine/orphan DmaBufs owned by this dying process (only reclaim if ref_count == 0!)
                i = 1
                while i <u MAX_DMABUFS do
                    t0 := i
                    invoke dmabuf_slot
                    rec := t0
                    t0:32 = mem32[rec + DmaBufRec.in_use]
                    if t0:32 == 1 then
                        t0:32 = mem32[rec + DmaBufRec.owner_proc]
                        if t0:32 == pidx:32 then
                            t0:32 = mem32[rec + DmaBufRec.ref_count]
                            if t0:32 ~= 0 then
                                // Surviving process still holds a handle: detach creator ownership only!
                                t0 = 0
                                mem32[rec + DmaBufRec.owner_proc] = t0:32
                                i += 1
                                continue
                            end
                            a0 := i
                            invoke net_has_orphaned_dma_locked
                            if r0 ~= 0 then
                                t0 = 2
                                mem32[rec + DmaBufRec.in_use] = t0:32
                                t0 = 0
                                mem32[rec + DmaBufRec.owner_proc] = t0:32
                                i += 1
                                continue
                            end
                            // Stop this batch before mutating if vdrop[32] is full; outer pass will drain the rest!
                            a0 = mem64[stack + frame.ndrop]
                            if a0 >=u 32 then
                                t0 = 1
                                mem64[stack + frame.more_s] = t0
                                break
                            end

                            t0:32 = mem32[rec + DmaBufRec.pinned]
                            if t0:32 ~= 0 then
                                t0:32 = mem32[rec + DmaBufRec.dev_idx]
                                invoke dev_slot
                                t1:32 = mem32[t0 + lt.DevRec.wedge_mode]
                                if t1:32 == 2 then
                                    // B5 Permanent Wedge: offline device & QUARANTINE every pinned PFN!
                                    t1 = 1
                                    mem32[t0 + lt.DevRec.offlined] = t1:32
                                    mem32[rec + DmaBufRec.quarantined] = t1:32
                                    a0 := rec
                                    a1 = 1
                                    invoke dmabuf_unpin_all_locked
                                    t0 = 0
                                    mem32[rec + DmaBufRec.pinned] = t0:32
                                    mem32[rec + DmaBufRec.owner_proc] = t0:32
                                    i += 1
                                    continue
                                end
                                if t1:32 == 1 then
                                    a0 = 100
                                    invoke timer.timer_busy_wait_us
                                end
                                a0 := rec
                                a1 = 0
                                invoke dmabuf_unpin_all_locked
                            end
                            t0 = 0
                            mem32[rec + DmaBufRec.pinned] = t0:32
                            mem32[rec + DmaBufRec.owner_proc] = t0:32
                            mem32[rec + DmaBufRec.in_use] = t0:32
                            // Queue VmObj write_pin (bit 15 if DMA_DIR_FROM_DEV) + ref drop outside dev_lock!
                            a0 = mem64[stack + frame.ndrop]
                            t1:32 = mem32[rec + DmaBufRec.vmo_idx]
                            t0:32 = mem32[rec + DmaBufRec.dir]
                            t0 &= devt.DMA_DIR_FROM_DEV
                            if t0 ~= 0 then
                                t1 |= 0x8000
                            end
                            addr_stack @a1, frame.vdrop
                            mem16[a1 + a0 * 2] = t1
                            a0 += 1
                            mem64[stack + frame.ndrop] = a0
                        end
                    end
                    i += 1
                end

                // 3. Release any DispBacking owned by this dying process (detaching VirtIO-GPU if active!)
                addr @t0, disp_drv_ptr
                t0 = mem64[t0]
                if t0 ~= 0 then
                    a1 = 0
                    addr @t1, dev_disp_idx
                    t0:32 = mem32[t1]
                    if t0:32 ~= 0 then
                        invoke dev_slot
                        a1 := t0
                    end
                    a0 := pidx
                    addr_stack @a2, frame.vdrop
                    a3 = mem64[stack + frame.ndrop]
                    addr @t0, disp_drv_ptr
                    t0 = mem64[t0]
                    t0 = mem64[t0 + lt.DisplayTable.teardown_proc_locked]
                    invoke_ind @t0 // advise:contract lt.cb_disp_teardown_fn
                    mem64[stack + frame.ndrop] = r0
                    if r1 ~= 0 then
                        t0 = 1
                        mem64[stack + frame.more_s] = t0
                    end
                end

                // 4. Recycle DevSession slots opened directly by dying non-PID-1 process (only if ref_count == 0!)
                if pidx >u 1 then
                    i = 1
                    while i <u MAX_DEV_SESSIONS do
                        t0 := i
                        invoke session_slot
                        t1:32 = mem32[t0 + DevSession.in_use]
                        if t1:32 ~= 0 then
                            t1:32 = mem32[t0 + DevSession.owner_proc]
                            if t1:32 == pidx:32 then
                                a0:32 = mem32[t0 + DevSession.ref_count]
                                if a0:32 ~= 0 then
                                    // Surviving process still holds a handle: detach creator ownership only!
                                    t1 = 0
                                    mem32[t0 + DevSession.owner_proc] = t1:32
                                else
                                    t1 = 0
                                    mem32[t0 + DevSession.in_use] = t1:32
                                    mem32[t0 + DevSession.has_lease] = t1:32
                                    mem32[t0 + DevSession.owner_proc] = t1:32
                                    mem64[t0 + DevSession.scope_base_bytes] = t1
                                    mem64[t0 + DevSession.scope_len_bytes] = t1
                                    addr @t1, in_lease_sidx
                                    a0:32 = mem32[t1]
                                    if a0:32 == i:32 then
                                        a0 = 0
                                        mem32[t1] = a0:32
                                    end
                                    addr @t1, disp_lease_sidx
                                    a0:32 = mem32[t1]
                                    if a0:32 == i:32 then
                                        a0 = 0
                                        mem32[t1] = a0:32
                                    end
                                    a0 := i
                                    invoke pci_raw_release_owner_locked
                                end
                            end
                        end
                        i += 1
                    end
                end

                a0 := saved
                invoke dev_lock_release

                // Drop queued VmObj write_maps (if bit 15) + refs strictly OUTSIDE dev_lock (core_lock(1) < dev_lock(2)!)
                i = 0
                pi = mem64[stack + frame.ndrop]
                while i <u pi do
                    addr_stack @a1, frame.vdrop
                    a0 = mem16[a1 + i * 2]
                    t0 = a0
                    t0 &= 0x8000
                    a0 &= 0x7fff
                    if t0 ~= 0 then
                        rec := a0
                        invoke core.core_vmo_write_pin_dec
                        a0 := rec
                    end
                    invoke core.core_vmo_ref_dec
                    i += 1
                end
                t0 = mem64[stack + frame.more_s]
                if t0 ~= 0 then
                    goto .teardown_pass
                end
            end
            ret
        end

    // dev_on_handle_event(arg0=op[0=dup,1=close], arg1=obj_kind, arg2=obj_idx, cpu) -> ret0=drop_vmo_idx or 0xffffffff
    // Maintains handle ref_count on OBJ_DEVICE (DevSession) and OBJ_DMABUF (DmaBufRec), reclaiming when ref_count hits 0.
    // Returns backing vmo_idx (or 0xffffffff) so caller (holding core_lock) decrements vmo ref_count without lock inversion.
    align 4
    contract dev_on_handle_event
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 320
        stack_net 0
    end
    dev_on_handle_event:
        do
            let in_op @ abi.arg0, in_kind @ abi.arg1, in_idx @ abi.arg2
            let op @ abi.s0, kind @ abi.s1, oidx @ abi.s2, saved @ abi.s3, rec @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(drop_vmo: u64), align 16
                op = in_op
                kind = in_kind
                oidx = in_idx
                movi @t0, 0xffffffff
                mem64[stack + frame.drop_vmo] = t0

                if oidx == 0 then
                    goto .done
                end

                invoke dev_lock_take
                saved := r0

                if kind == typ.OBJ_DEVICE then
                    if oidx <u MAX_DEV_SESSIONS then
                        t0 := oidx
                        invoke session_slot
                        rec := t0
                        t1:32 = mem32[rec + DevSession.in_use]
                        if t1:32 ~= 0 then
                            t1:32 = mem32[rec + DevSession.ref_count]
                            if op == 0 then
                                t1:32 += 1
                                mem32[rec + DevSession.ref_count] = t1:32
                            elseif op == 1 then
                                if t1:32 >u 1 then
                                    t1:32 -= 1
                                    mem32[rec + DevSession.ref_count] = t1:32
                                else
                                    t1 = 0
                                    mem32[rec + DevSession.ref_count] = t1:32
                                    mem32[rec + DevSession.in_use] = t1:32
                                    mem32[rec + DevSession.has_lease] = t1:32
                                    mem32[rec + DevSession.owner_proc] = t1:32
                                    mem64[rec + DevSession.scope_base_bytes] = t1
                                    mem64[rec + DevSession.scope_len_bytes] = t1
                                    addr @t0, in_lease_sidx
                                    a0:32 = mem32[t0]
                                    if a0:32 == oidx:32 then
                                        mem32[t0] = t1:32
                                    end
                                    addr @t0, disp_lease_sidx
                                    a0:32 = mem32[t0]
                                    if a0:32 == oidx:32 then
                                        mem32[t0] = t1:32
                                    end
                                    a0 := oidx
                                    invoke pci_raw_release_owner_locked
                                end
                            end
                        end
                    end
                elseif kind == typ.OBJ_DMABUF then
                    if oidx <u MAX_DMABUFS then
                        t0 := oidx
                        invoke dmabuf_slot
                        rec := t0
                        t1:32 = mem32[rec + DmaBufRec.in_use]
                        if t1:32 == 1 then
                            t1:32 = mem32[rec + DmaBufRec.ref_count]
                            if op == 0 then
                                t1:32 += 1
                                mem32[rec + DmaBufRec.ref_count] = t1:32
                            elseif op == 1 then
                                if t1:32 >u 1 then
                                    t1:32 -= 1
                                    mem32[rec + DmaBufRec.ref_count] = t1:32
                                else
                                    a0 := oidx
                                    invoke net_has_orphaned_dma_locked
                                    if r0 ~= 0 then
                                        t0 = 2
                                        mem32[rec + DmaBufRec.in_use] = t0:32
                                        t0 = 0
                                        mem32[rec + DmaBufRec.ref_count] = t0:32
                                        mem32[rec + DmaBufRec.owner_proc] = t0:32
                                    else
                                        t0:32 = mem32[rec + DmaBufRec.pinned]
                                        if t0:32 ~= 0 then
                                            t0:32 = mem32[rec + DmaBufRec.dev_idx]
                                            invoke dev_slot
                                            t1:32 = mem32[t0 + lt.DevRec.wedge_mode]
                                            if t1:32 == 2 then
                                                t1 = 1
                                                mem32[t0 + lt.DevRec.offlined] = t1:32
                                                mem32[rec + DmaBufRec.quarantined] = t1:32
                                                a0 := rec
                                                a1 = 1
                                                invoke dmabuf_unpin_all_locked
                                                t0 = 0
                                                mem32[rec + DmaBufRec.pinned] = t0:32
                                                mem32[rec + DmaBufRec.ref_count] = t0:32
                                                mem32[rec + DmaBufRec.owner_proc] = t0:32
                                                goto .rel
                                            end
                                            a0 := rec
                                            a1 = 0
                                            invoke dmabuf_unpin_all_locked
                                        end
                                        t1:32 = mem32[rec + DmaBufRec.vmo_idx]
                                        a0:32 = mem32[rec + DmaBufRec.dir]
                                        a0 &= devt.DMA_DIR_FROM_DEV
                                        if a0 ~= 0 then
                                            a0 = 1
                                            a0 <<= 32
                                            t1 |= a0
                                        end
                                        mem64[stack + frame.drop_vmo] = t1
                                        t0 = 0
                                        mem32[rec + DmaBufRec.pinned] = t0:32
                                        mem32[rec + DmaBufRec.ref_count] = t0:32
                                        mem32[rec + DmaBufRec.owner_proc] = t0:32
                                        mem32[rec + DmaBufRec.in_use] = t0:32
                                    end
                                end
                            end
                        end
                    end
                end

            .rel:
                a0 := saved
                invoke dev_lock_release
            .done:
                r0 = mem64[stack + frame.drop_vmo]
            end
            ret
        end

    // port_post_completion_ev(arg0=pt_i, arg1=user_key, arg2=req_id, arg3=status_i32, arg4=res0, arg5=(res1<<16)|kind, cpu)
    // Builds zero-initialized 64B PortEvent and posts consuming 1 reserved CQ credit!
    align 4
    contract port_post_completion_ev
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 288
        stack_net 0
    end
    port_post_completion_ev:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, locals(ev: u8[64]), align 16
                addr_stack @t0, frame.ev
                t1 = 0
                mem64[t0 + 0] = t1
                mem64[t0 + 8] = t1
                mem64[t0 + 16] = t1
                mem64[t0 + 24] = t1
                mem64[t0 + 32] = t1
                mem64[t0 + 40] = t1
                mem64[t0 + 48] = t1
                mem64[t0 + 56] = t1
                mem64[t0 + ipc.PortEvent.user_key] = a1
                mem64[t0 + ipc.PortEvent.req_id] = a2
                t1 = a5
                t1 &= 0xffff
                mem16[t0 + ipc.PortEvent.kind] = t1
                mem32[t0 + ipc.PortEvent.status] = a3:32
                mem64[t0 + ipc.PortEvent.result0] = a4
                a5 >>= 16
                mem64[t0 + ipc.PortEvent.result1] = a5
                a1 := t0
                a2 = 1
                invoke core.core_port_post_reserved_ev
            end
            ret
        end

    // dev_poll_all_body(arg0=try_only, cpu) -> (ret0=in_notify_sidx | (net_woke<<32), ret1=acquired[1/0])
    align 4
    contract dev_poll_all_body
        inputs    abi.arg0, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 368
        stack_net 0
    end
    dev_poll_all_body:
        do
            let in_try @ abi.arg0
            let dr @ abi.s0, saved @ abi.s1, uid @ abi.s2, ulen @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(net_woke: u64, drop_vmo: u64, in_sidx: u64), align 16
                movi @t0, 0xffffffff
                mem64[stack + frame.drop_vmo] = t0
                t0 = 0
                mem64[stack + frame.net_woke] = t0
                // Pack try_only in bit 32 of frame.in_sidx (zero extra stack bytes; low 32 bits hold in_lease_sidx)
                t0 = in_try
                if t0 ~= 0 then
                    t0 = 1
                    t0 <<= 32
                end
                mem64[stack + frame.in_sidx] = t0
                if in_try ~= 0 then
                    invoke dev_lock_try_take
                    if r0 == 0 then
                        r0 = 0
                        r1 = 0
                        goto .poll_ret
                    end
                    saved := r1
                else
                    invoke dev_lock_take
                    saved := r0
                end

                // Clear pending IRQ drain flag now that we hold dev_lock
                addr @a0, dev_irq_pending
                a1 = 0
                invoke atom.store_release_u32

                // 1. Poll physical input sources (VirtIO-Input + PS/2 i8042 + xHCI USB HID via InputTable)
                addr @t0, input_drv_ptr
                t0 = mem64[t0]
                if t0 ~= 0 then
                    addr @t1, xhci_online
                    a0:32 = mem32[t1]
                    t0 = mem64[t0 + lt.InputTable.poll_locked]
                    invoke_ind @t0 // advise:contract lt.cb_in_poll_fn
                    if r0 ~= 0 then
                        addr @t0, in_lease_sidx
                        a0:32 = mem32[t0]
                        if a0:32 ~= 0 then
                            a0 &= 0xffff
                            t1 = mem64[stack + frame.in_sidx]
                            t1 |= a0
                            mem64[stack + frame.in_sidx] = t1
                        end
                    end
                end

                // 1b. Handle deferred VirtIO-GPU config change (VIRTIO_GPU_EVENT_DISPLAY) under dev_lock
                addr @a0, disp_cfg_pending
                invoke atom.load_acquire_u32
                if r0 ~= 0 then
                    addr @a0, disp_cfg_pending
                    a1 = 0
                    invoke atom.store_release_u32
                    addr @t0, dev_disp_idx
                    t0:32 = mem32[t0]
                    if t0:32 ~= 0 then
                        invoke dev_slot
                        a0 := t0
                        addr @t1, disp_drv_ptr
                        t1 = mem64[t1]
                        if t1 ~= 0 then
                            t1 = mem64[t1 + lt.DisplayTable.gpu_check_events_locked]
                            if t1 ~= 0 then
                                invoke_ind @t1 // advise:contract lt.cb_disp_gpu_check_events_fn
                                if r0 ~= 0 then
                                    addr @t0, disp_lease_sidx
                                    a0:32 = mem32[t0]
                                    if a0:32 == 0 then
                                        // Fallback: find active DEV_KIND_DISPLAY session if unleased
                                        addr @t1, dev_disp_idx
                                        a1:32 = mem32[t1]
                                        a2 = 1
                                        while a2 <u MAX_DEV_SESSIONS do
                                            t0 := a2
                                            invoke session_slot
                                            t1:32 = mem32[t0 + DevSession.in_use]
                                            if t1:32 ~= 0 then
                                                t1:32 = mem32[t0 + DevSession.dev_idx]
                                                if t1:32 == a1:32 then
                                                    a0 := a2
                                                    break
                                                end
                                            end
                                            a2 += 1
                                        end
                                    end
                                    if a0:32 ~= 0 then
                                        a0 &= 0xffff
                                        a0 <<= 16
                                        t1 = mem64[stack + frame.in_sidx]
                                        t1 |= a0
                                        mem64[stack + frame.in_sidx] = t1
                                    end
                                end
                            end
                        end
                    end
                end

                // 2. Poll ALL active Network devices (1..dev_count) with kind == DEV_KIND_NET (VirtIO-Net + Intel e1000e)
                // Pack cur_dev_idx in high 32 bits of frame.net_woke (bit 0 holds net_woke flag; zero extra stack bytes!)
                t0 = 1
                t0 <<= 32
                mem64[stack + frame.net_woke] = t0

            .net_dev_loop:
                a0 = mem64[stack + frame.net_woke]
                a0 >>= 32
                addr @t0, dev_count
                t1:32 = mem32[t0]
                if t1 >=u MAX_DEV_SLOTS then
                    t1 = MAX_DEV_SLOTS - 1
                end
                if a0 >u t1 then
                    goto .net_done
                end
                t0 := a0
                invoke dev_slot
                dr := t0
                t1:32 = mem32[dr + lt.DevRec.in_use]
                if t1:32 == 0 then
                    goto .net_dev_next
                end
                t1:32 = mem32[dr + lt.DevRec.kind]
                if t1:32 ~= devt.DEV_KIND_NET then
                    goto .net_dev_next
                end
                t1:32 = mem32[dr + lt.DevRec.offlined]
                if t1:32 ~= 0 then
                    goto .net_dev_next
                end

            .net_rx_loop:
                t0:32 = mem32[dr + lt.DevRec.backend]
                if t0:32 == NET_BACKEND_E1000E then
                    // Bare-metal Intel e1000e RX drain into pending NetRxSlots bound to cur_dev_idx
                    uid = 0
                    while uid <u MAX_NET_RX_SLOTS do
                        t0 = uid
                        movi @t1, NetRxSlot.SIZE
                        t0 *= t1
                        addr @t1, net_rx_slots
                        t0 += t1
                        t1:32 = mem32[t0 + NetRxSlot.in_use]
                        if t1:32 ~= 0 then
                            a0 = mem64[stack + frame.net_woke]
                            a0 >>= 32
                            a1:32 = mem32[t0 + NetRxSlot.dev_idx]
                            if a1:32 ~= a0:32 then
                                uid += 1
                                continue
                            end
                        end
                        if t1:32 == 2 then
                            // Reclaim orphaned e1000e RX slot immediately (NIC uses internal RX ring buffers)
                            a1 = 0
                            mem32[t0 + NetRxSlot.in_use] = a1:32
                            addr @t1, net_rx_dma
                            a2:32 = mem32[t1 + uid * 4]
                            mem32[t1 + uid * 4] = a1:32
                            if a2 ~= 0 then
                                uid := a2
                                a0 := uid
                                invoke net_has_orphaned_dma_locked
                                if r0 == 0 then
                                    t0 := uid
                                    invoke dmabuf_slot
                                    uid := t0
                                    a1:32 = mem32[uid + DmaBufRec.in_use]
                                    if a1:32 == 2 then
                                        a0 := uid
                                        a1 = 0
                                        invoke dmabuf_unpin_all_locked
                                        t1 = 0
                                        mem32[uid + DmaBufRec.pinned] = t1:32
                                        mem32[uid + DmaBufRec.in_use] = t1:32
                                        t1:32 = mem32[uid + DmaBufRec.vmo_idx]
                                        a1:32 = mem32[uid + DmaBufRec.dir]
                                        a1 &= devt.DMA_DIR_FROM_DEV
                                        if a1 ~= 0 then
                                            a1 = 1
                                            a1 <<= 32
                                            t1 |= a1
                                        end
                                        mem64[stack + frame.drop_vmo] = t1
                                        goto .net_reclaim_drop
                                    end
                                end
                            end
                            goto .net_rx_loop
                        elseif t1:32 == 1 then
                            addr @t1, hw_drivers_ptr
                            t1 = mem64[t1]
                            if t1 == 0 then
                                goto .net_dev_next
                            end
                            t1 = mem64[t1 + lt.HwDriversTable.e1000e_rx_pop]
                            if t1 == 0 then
                                goto .net_dev_next
                            end
                            addr @a2, net_rx_fpa
                            a0 = mem64[a2 + uid * 8]
                            movi @a2, typ.RUBY_HHDM_BASE
                            a0 += a2
                            addr @a2, net_rx_flen
                            a1:32 = mem32[a2 + uid * 4]
                            t0 := t1
                            invoke_ind @t0 // advise:contract lt.cb_hw_e1000e_rx_fn
                            if r1 ~= err.OK then
                                goto .net_dev_next
                            end
                            ulen := r0
                            addr @t0, telem_net_rx_bytes
                            t1 = mem64[t0]
                            t1 += ulen
                            mem64[t0] = t1
                            addr @t0, telem_net_rx_pkts
                            t1 = mem64[t0]
                            t1 += 1
                            mem64[t0] = t1
                            t0 = uid
                            movi @t1, NetRxSlot.SIZE
                            t0 *= t1
                            addr @t1, net_rx_slots
                            t0 += t1
                            a1 = 0
                            mem32[t0 + NetRxSlot.in_use] = a1:32
                            addr @t1, net_rx_dma
                            a2:32 = mem32[t1 + uid * 4]
                            mem32[t1 + uid * 4] = a1:32
                            uid := a2
                            t1 = mem64[stack + frame.net_woke]
                            t1 |= 1
                            mem64[stack + frame.net_woke] = t1
                            a0:32 = mem32[t0 + NetRxSlot.port_idx]
                            a1 = mem64[t0 + NetRxSlot.user_key]
                            a2 = mem64[t0 + NetRxSlot.req_id]
                            a3 = err.OK
                            a4 := ulen
                            a5 = ipc.PORT_EV_COMPLETE
                            invoke port_post_completion_ev
                            if uid ~= 0 then
                                a0 := uid
                                invoke net_has_orphaned_dma_locked
                                if r0 == 0 then
                                    t0 := uid
                                    invoke dmabuf_slot
                                    uid := t0
                                    a1:32 = mem32[uid + DmaBufRec.in_use]
                                    if a1:32 == 2 then
                                        a0 := uid
                                        a1 = 0
                                        invoke dmabuf_unpin_all_locked
                                        t1 = 0
                                        mem32[uid + DmaBufRec.pinned] = t1:32
                                        mem32[uid + DmaBufRec.in_use] = t1:32
                                        t1:32 = mem32[uid + DmaBufRec.vmo_idx]
                                        a1:32 = mem32[uid + DmaBufRec.dir]
                                        a1 &= devt.DMA_DIR_FROM_DEV
                                        if a1 ~= 0 then
                                            a1 = 1
                                            a1 <<= 32
                                            t1 |= a1
                                        end
                                        mem64[stack + frame.drop_vmo] = t1
                                        goto .net_reclaim_drop
                                    end
                                end
                            end
                            goto .net_rx_loop
                        end
                        uid += 1
                    end
                    goto .net_dev_next
                end

                a0 := dr
                a1 = 0
                invoke virtio_vq_pop_used
                movi @t0, 0xffffffff
                if r0 == t0 then
                    goto .net_dev_next
                end
                uid := r0
                ulen := r1

                // Match NetRxSlot with dev_idx == cur_dev_idx AND head_desc == uid
                a0 = 0
                while a0 <u MAX_NET_RX_SLOTS do
                    t0 = a0
                    movi @t1, NetRxSlot.SIZE
                    t0 *= t1
                    addr @t1, net_rx_slots
                    t0 += t1
                    t1:32 = mem32[t0 + NetRxSlot.in_use]
                    if t1:32 ~= 0 then
                        a1 = mem64[stack + frame.net_woke]
                        a1 >>= 32
                        a2:32 = mem32[t0 + NetRxSlot.dev_idx]
                        if a2:32 == a1:32 then
                            a2:32 = mem32[t0 + NetRxSlot.head_desc]
                            if a2:32 == uid:32 then
                                a2 := t1                // save state (1=live, 2=orphaned)
                                t1 = 0
                                mem32[t0 + NetRxSlot.in_use] = t1:32
                                // Always capture & clear net_rx_dma[slot] so deferred DmaBuf reclaim runs for BOTH live (1) & orphaned (2) slots!
                                addr @t1, net_rx_dma
                                uid:32 = mem32[t1 + a0 * 4] // uid (s2) now holds db_idx across port_post_completion_ev!
                                a1 = 0
                                mem32[t1 + a0 * 4] = a1:32
                                if a2:32 == 1 then
                                    // Post 64B PORT_EV_COMPLETE with payload len = max(0, ulen - 12)!
                                    // (Port rank 5 > dev_lock rank 2 -> strict ascending lock order!)
                                    t1 = mem64[stack + frame.net_woke]
                                    t1 |= 1
                                    mem64[stack + frame.net_woke] = t1
                                    a0:32 = mem32[t0 + NetRxSlot.port_idx]
                                    a1 = mem64[t0 + NetRxSlot.user_key]
                                    a2 = mem64[t0 + NetRxSlot.req_id]
                                    a3 = err.OK
                                    if ulen >=u 12 then
                                        a4 = ulen
                                        a4 -= 12
                                    else
                                        a4 = 0
                                    end
                                    addr @t0, telem_net_rx_bytes
                                    t1 = mem64[t0]
                                    t1 += a4
                                    mem64[t0] = t1
                                    addr @t0, telem_net_rx_pkts
                                    t1 = mem64[t0]
                                    t1 += 1
                                    mem64[t0] = t1
                                    a5 = ipc.PORT_EV_COMPLETE
                                    invoke port_post_completion_ev
                                end
                                if uid ~= 0 then
                                    a0 := uid
                                    invoke net_has_orphaned_dma_locked
                                    if r0 == 0 then
                                        t0 := uid
                                        invoke dmabuf_slot
                                        uid := t0
                                        a1:32 = mem32[uid + DmaBufRec.in_use]
                                        if a1:32 == 2 then
                                            a0 := uid
                                            a1 = 0
                                            invoke dmabuf_unpin_all_locked
                                            t1 = 0
                                            mem32[uid + DmaBufRec.pinned] = t1:32
                                            mem32[uid + DmaBufRec.in_use] = t1:32
                                            t1:32 = mem32[uid + DmaBufRec.vmo_idx]
                                            a1:32 = mem32[uid + DmaBufRec.dir]
                                            a1 &= devt.DMA_DIR_FROM_DEV
                                            if a1 ~= 0 then
                                                a1 = 1
                                                a1 <<= 32
                                                t1 |= a1
                                            end
                                            mem64[stack + frame.drop_vmo] = t1
                                            goto .net_reclaim_drop
                                        end
                                    end
                                end
                                break
                            end
                        end
                    end
                    a0 += 1
                end
                goto .net_rx_loop

            .net_dev_next:
                t0 = 1
                t0 <<= 32
                t1 = mem64[stack + frame.net_woke]
                t1 += t0
                mem64[stack + frame.net_woke] = t1
                goto .net_dev_loop

            .net_reclaim_drop:
                // Release dev_lock(2) before calling core_lock(1) helpers; then resume draining RX ring!
                a0 := saved
                invoke dev_lock_release
                a0 = mem64[stack + frame.drop_vmo]
                movi @t0, 0xffffffff
                mem64[stack + frame.drop_vmo] = t0
                t1 = a0
                t1 >>= 32
                a0 &= t0
                if t1 ~= 0 then
                    uid := a0
                    invoke core.core_vmo_write_pin_dec
                    a0 := uid
                end
                invoke core.core_vmo_ref_dec
                t0 = mem64[stack + frame.in_sidx]
                t0 >>= 32
                if t0 ~= 0 then
                    invoke dev_lock_try_take
                    if r0 == 0 then
                        addr @a0, dev_irq_pending
                        a1 = 1
                        invoke atom.store_release_u32
                        goto .poll_pack_ret
                    end
                    saved := r1
                else
                    invoke dev_lock_take
                    saved := r0
                end
                goto .net_rx_loop

            .net_done:
                a0 := saved
                invoke dev_lock_release
            .poll_pack_ret:
                r0 = mem64[stack + frame.net_woke]
                r0 &= 1
                r0 <<= 32
                t0 = mem64[stack + frame.in_sidx]
                movi @t1, 0xffffffff
                t0 &= t1
                r0 |= t0
                r1 = 1
            .poll_ret:
            end
            ret
        end

    // dev_poll_all(cpu) — matches lt.cb_dev_poll_fn (drains VirtIO-Input/PS2 + VirtIO-GPU cfg + VirtIO-Net + wakes Ports!)
    align 4
    contract dev_poll_all
        inputs    cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 416
        stack_net 0
    end
    dev_poll_all:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0
            // Fast exit only when NEITHER Net NOR VirtIO-Input/PS2 NOR xHCI NOR deferred IRQ/Display work is active!
            addr @t0, dev_net_idx
            a0:32 = mem32[t0]
            addr @t0, dev_input_active
            a1:32 = mem32[t0]
            a0 |= a1
            addr @t0, xhci_online
            a1:32 = mem32[t0]
            a0 |= a1
            addr @t0, dev_irq_pending
            a1:32 = mem32[t0]
            a0 |= a1
            addr @t0, disp_cfg_pending
            a1:32 = mem32[t0]
            a0 |= a1
            if a0 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, align 16
                let mask @ abi.s0
                a0 = 0
                invoke dev_poll_all_body
                mask := r0
                a1 = mask
                a1 &= 0xffff
                if a1 ~= 0 then
                    a0 = typ.OBJ_DEVICE
                    a2 = ipc.SIG_READABLE
                    invoke core.core_ipc_notify_locked
                end
                a1 = mask
                a1 >>= 16
                a1 &= 0xffff
                if a1 ~= 0 then
                    a0 = typ.OBJ_DEVICE
                    a2 = ipc.SIG_READABLE
                    invoke core.core_ipc_notify_locked
                end
            end
            ret
        end

    // dev_on_ext_irq(arg0=irq_vec_or_intid, cpu) — matches lt.cb_ext_irq_fn (external hardware IRQ handler before EOI)
    align 4
    contract dev_on_ext_irq
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 512
        stack_net 0
    end
    dev_on_ext_irq:
        do
            let in_vec @ abi.arg0
            let vec @ abi.s0, woke @ abi.s1, idx @ abi.s2, cnt @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            // 1. Atomically increment external hardware IRQ telemetry counter
            if_arch x86
                lea @t0, [rel dev_ext_irq_total]
                lock inc qword [@t0]
            elseif_arch aarch64
                adrp @a1, dev_ext_irq_total
                add @a1, @a1, (dev_ext_irq_total & 0xfff)
            .irq_cnt_cas:
                ldaxr @t0, [@a1]
                add @t0, @t0, 1
                stlxr @t1:32, @t0, [@a1]
                cbnz @t1:32, .irq_cnt_cas
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                vec = in_vec
                woke = 0
                invoke core.core_note_irq               // lock-free per-CPU SeqLock IRQ counter (pinned cpu reg)

                // 2. Deassert level-triggered VirtIO INTx ISR status registers before EOI (lock-free MMIO read)
                //    and capture VirtIO-GPU config-change events (INTx ISR bit 1 or MSI-X/MSI events_read bit 0)
                addr @t0, dev_count
                cnt:32 = mem32[t0]
                if cnt >=u MAX_DEV_SLOTS then
                    cnt = MAX_DEV_SLOTS - 1
                end
                idx = 1
                while idx <=u cnt do
                    t0 := idx
                    invoke dev_slot
                    t1:32 = mem32[t0 + lt.DevRec.in_use]
                    if t1:32 ~= 0 then
                        a1:32 = mem32[t0 + lt.DevRec.irq_mode]
                        t1 = a1
                        t1 &= 4                         // bit 2 = INTx active
                        if t1 ~= 0 then
                            a0 = mem64[t0 + lt.DevRec.isr_va]
                            if a0 ~= 0 then
                                a2:32 = mem32[t0 + lt.DevRec.kind]
                                invoke mmio.mmio_read8
                                if a2:32 == devt.DEV_KIND_DISPLAY then
                                    r0 &= 2             // VIRTIO_PCI_ISR_CONFIG
                                    if r0 ~= 0 then
                                        addr @a0, disp_cfg_pending
                                        a1 = 1
                                        invoke atom.store_release_u32
                                    end
                                end
                            end
                        else
                            t1 = a1
                            t1 &= 3                     // MSI-X (bit 0) or MSI (bit 1)
                            if t1 ~= 0 then
                                a2:32 = mem32[t0 + lt.DevRec.kind]
                                if a2:32 == devt.DEV_KIND_DISPLAY then
                                    a1 >>= 8
                                    a1 &= 0xff
                                    if a1 == vec then
                                        a0 = mem64[t0 + lt.DevRec.devcfg_va]
                                        if a0 ~= 0 then
                                            invoke mmio.mmio_read32
                                            r0 &= 1     // VIRTIO_GPU_EVENT_DISPLAY
                                            if r0 ~= 0 then
                                                addr @a0, disp_cfg_pending
                                                a1 = 1
                                                invoke atom.store_release_u32
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end
                    idx += 1
                end

                // 2b. Acknowledge bare-metal NVMe, xHCI & Intel e1000e hardware IRQs before EOI (lock-free MMIO)
                addr @t0, hw_drivers_ptr
                cnt = mem64[t0]
                if cnt ~= 0 then
                    addr @t0, nvme_online
                    t0:32 = mem32[t0]
                    if t0:32 ~= 0 then
                        t0 = mem64[cnt + lt.HwDriversTable.nvme_handle_irq]
                        if t0 ~= 0 then
                            invoke_ind @t0 // advise:contract lt.cb_hw_nvme_irq_fn
                        end
                    end
                    addr @t0, xhci_online
                    t0:32 = mem32[t0]
                    if t0:32 ~= 0 then
                        t0 = mem64[cnt + lt.HwDriversTable.xhci_handle_irq]
                        if t0 ~= 0 then
                            invoke_ind @t0 // advise:contract lt.cb_hw_xhci_irq_fn
                        end
                    end
                    addr @t0, e1000e_online
                    t0:32 = mem32[t0]
                    if t0:32 ~= 0 then
                        t0 = mem64[cnt + lt.HwDriversTable.e1000e_handle_irq]
                        if t0 ~= 0 then
                            invoke_ind @t0 // advise:contract lt.cb_hw_e1000e_irq_fn
                        end
                    end
                end

                // 2c. Userspace raw PCIe microdriver IRQ delivery -> Port SIG_READABLE wakeup (0% Idle CPU!)
                addr @t0, pci_raw_count
                cnt:32 = mem32[t0]
                if cnt >u MAX_PCI_RAW then
                    cnt = MAX_PCI_RAW
                end
                idx = 0
                while idx <u cnt do
                    t0 := idx
                    invoke pci_raw_slot
                    t1:32 = mem32[t0 + PciRawRec.claimed_raw]
                    if t1:32 ~= 0 then
                        t1:32 = mem32[t0 + PciRawRec.irq_vec]
                        if t1:32 ~= 0 then
                            if t1:32 == vec:32 then
                                a0:32 = mem32[t0 + PciRawRec.irq_count]
                                a0:32 += 1
                                mem32[t0 + PciRawRec.irq_count] = a0:32
                                a1:32 = mem32[t0 + PciRawRec.irq_is_level]
                                if a1:32 ~= 0 then
                                    a2 = 1
                                    mem32[t0 + PciRawRec.irq_masked] = a2:32
                                    a2 = DEV_IS_ARM64
                                    if a2 ~= 0 then
                                        a0 := vec
                                        a1 = 1
                                        invoke irq.irq_mask_spi
                                    else
                                        a0:32 = mem32[t0 + PciRawRec.bdf]
                                        a1 = 0x04
                                        invoke pci_cfg_read32
                                        a2 := r0
                                        a2 |= (1 << 10)
                                        t0 := idx
                                        invoke pci_raw_slot
                                        a0:32 = mem32[t0 + PciRawRec.bdf]
                                        a1 = 0x04
                                        invoke pci_cfg_write32
                                    end
                                end
                                t0 := idx
                                invoke pci_raw_slot
                                a1:32 = mem32[t0 + PciRawRec.owner_sidx]
                                if a1:32 ~= 0 then
                                    a0 = typ.OBJ_DEVICE
                                    a2 = ipc.SIG_READABLE
                                    invoke core.core_ipc_notify_locked
                                    woke = 1
                                end
                            end
                        end
                    end
                    idx += 1
                end

                // 3. Hardware UART RX IRQ (COM1 IRQ4 vec 52 on x86_64; PL011 SPI 33 on aarch64)
                if vec == DEV_UART_IRQ_ID then
                    invoke core.core_console_rx_irq
                    t0:32 = mem32[cpu + tt.CpuLocal.need_resched]
                    t0:32 += 1
                    mem32[cpu + tt.CpuLocal.need_resched] = t0:32
                    a0 = DEV_RESCHED_VEC
                    invoke timer.timer_send_ipi_all_others
                    goto .ext_done
                end

                // 4. Non-blocking drain of PS/2, VirtIO-Input & VirtIO-Net RX; defer via dev_irq_pending if dev_lock busy
                a0 = 1
                invoke dev_poll_all_body
                if r1 == 0 then
                    addr @a0, dev_irq_pending
                    a1 = 1
                    invoke atom.store_release_u32
                    t0:32 = mem32[cpu + tt.CpuLocal.need_resched]
                    t0:32 += 1
                    mem32[cpu + tt.CpuLocal.need_resched] = t0:32
                    goto .ext_done
                end

                // Wake any blocked Port waiters & nudge local/peer schedulers
                idx := r0                               // save packed (net_woke<<32)|(disp_sidx<<16)|in_sidx
                t1 = idx
                t1 >>= 32                               // net_woke
                woke |= t1
                a1 = idx
                a1 &= 0xffff                            // in_sidx
                if a1 ~= 0 then
                    woke = 1
                    a0 = typ.OBJ_DEVICE
                    a2 = ipc.SIG_READABLE
                    invoke core.core_ipc_notify_locked
                end
                a1 = idx
                a1 >>= 16
                a1 &= 0xffff                            // disp_sidx
                if a1 ~= 0 then
                    woke = 1
                    a0 = typ.OBJ_DEVICE
                    a2 = ipc.SIG_READABLE
                    invoke core.core_ipc_notify_locked
                end
                t0:32 = mem32[cpu + tt.CpuLocal.need_resched]
                t0:32 += 1
                mem32[cpu + tt.CpuLocal.need_resched] = t0:32
                if woke ~= 0 then
                    a0 = DEV_RESCHED_VEC
                    invoke timer.timer_send_ipi_all_others
                end
            .ext_done:
            end
            ret
        end

    // dev_get_irq_stats() -> ret0=total external hardware IRQs handled by dev_on_ext_irq
    align 4
    contract dev_get_irq_stats
        inputs    none
        outputs   abi.ret0
        clobbers  abi.ret0, abi.t0
        stack_max 0
        stack_net 0
    end
    dev_get_irq_stats:
        do
            let r0 @ abi.ret0, t0 @ abi.t0
            addr @t0, dev_ext_irq_total
            r0 = mem64[t0]
            ret
        end

    // =========================================================================
    // Syscalls: DmaBuf (0x26..0x27), Device (0x60..0x64), port_submit_batch (0x33)
    // =========================================================================

    // dev_sys_dmabuf_create(arg0=vmo_h, arg1=off, arg2=len, arg3=dir, arg4=dev_h, cpu) -> (ret0=dma_h, ret1=err)
    align 4
    contract dev_sys_dmabuf_create
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 640
        stack_net 0
    end
    dev_sys_dmabuf_create:
        do
            let in_vh @ abi.arg0, in_off @ abi.arg1, in_len @ abi.arg2, in_dir @ abi.arg3, in_dh @ abi.arg4
            let vidx @ abi.s0, didx @ abi.s1, np @ abi.s2, st_p @ abi.s3, pva @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if in_len == 0 then
                goto .early_inval
            end
            t0 = in_off
            t0 |= in_len
            t0 &= typ.PAGE_OFFSET_MASK
            if t0 ~= 0 then
                goto .early_inval
            end
            if in_dir == 0 then
                goto .early_inval
            end
            if in_dir >u devt.DMA_DIR_BIDIR then
            .early_inval:
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(dir_s: u64, dh_s: u64, len_s: u64, saved: u64, slot_s: u64, pidx_s: u64, pin_i: u64, dom_s: u64, iova_s: u64), align 16
                mem64[stack + frame.dir_s] = in_dir
                mem64[stack + frame.dh_s] = in_dh
                mem64[stack + frame.len_s] = in_len
                st_p = in_off
                st_p >>= typ.PAGE_SHIFT
                np = in_len
                np >>= typ.PAGE_SHIFT

                // Resolve & atomically pin (+1 ref_count) VmObj handle with direction-appropriate rights!
                // On success this +1 ref transfers to the new DmaBufRec; on any error we call core_obj_unpin_cur!
                a0 := in_vh
                a1 = typ.OBJ_VMOBJ
                a2 = typ.RIGHT_READ
                t0 = in_dir
                t0 &= devt.DMA_DIR_FROM_DEV
                if t0 ~= 0 then
                    a2 |= typ.RIGHT_WRITE
                end
                invoke core.core_handle_resolve_pin_cur
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                vidx := r0

                // Resolve Device handle requiring RIGHT_DMA!
                a0 = mem64[stack + frame.dh_s]
                a1 = typ.OBJ_DEVICE
                movi @a2, typ.RIGHT_DMA
                invoke core.core_handle_resolve_cur
                if r1 ~= err.OK then
                    mem64[stack + frame.slot_s] = r1
                    goto .unpin_vmo_err
                end
                didx := r0                              // DevSession index

                // Reject VMO_KIND_MMIO: userspace may never pin an MMIO BAR as a DMA buffer!
                a0 := vidx
                invoke core.core_vmo_flags
                if r1 == mm.VMO_KIND_MMIO then
                    t0 = err.ERR_INVAL
                    mem64[stack + frame.slot_s] = t0
                    goto .unpin_vmo_err
                end

                // Inspect VmObj backing PA array & verify range [st_p, st_p+np) <= page_count!
                a0 := vidx
                invoke core.core_vmo_inspect
                pva := r0
                if pva == 0 then
                    t0 = err.ERR_INVAL
                    mem64[stack + frame.slot_s] = t0
                    goto .unpin_vmo_err
                end
                t0 = st_p
                t0 += np
                if t0 >u r1 then
                    t0 = err.ERR_RANGE
                    mem64[stack + frame.slot_s] = t0
                    goto .unpin_vmo_err
                end

                // Atomically verify not sealed/FILE_RO & take VmObj write_maps pin under core_lock(1) for DMA_DIR_FROM_DEV!
                t0 = mem64[stack + frame.dir_s]
                t0 &= devt.DMA_DIR_FROM_DEV
                if t0 ~= 0 then
                    a0 := vidx
                    invoke core.core_vmo_write_pin_inc
                    if r0 ~= err.OK then
                        mem64[stack + frame.slot_s] = r0
                        goto .unpin_vmo_err
                    end
                end

                invoke core.core_cur_proc_job_idx
                mem64[stack + frame.pidx_s] = r0

                invoke dev_lock_take
                mem64[stack + frame.saved] = r0

                a0 := didx
                invoke dev_resolve_session_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.slot_s] = r1
                    goto .rel_err
                end
                // Extract physical DevRec index from DevSession
                t0 := didx
                invoke session_slot
                didx:32 = mem32[t0 + DevSession.dev_idx]

                // Find free DmaBufRec slot (1..MAX_DMABUFS-1)
                a0 = 1
                while a0 <u MAX_DMABUFS do
                    t0 := a0
                    invoke dmabuf_slot
                    t1:32 = mem32[t0 + DmaBufRec.in_use]
                    if t1:32 == 0 then
                        goto .got_slot
                    end
                    a0 += 1
                end
                t1 = err.ERR_OOM
                mem64[stack + frame.slot_s] = t1
                goto .rel_err

            .got_slot:
                mem64[stack + frame.slot_s] = a0
                // Pin every frame [st_p .. st_p+np) in PMM!
                t0 = 0
                mem64[stack + frame.pin_i] = t0
                while t0 <u np do
                    t1 = st_p
                    t1 += t0
                    a0 = mem64[pva + t1 * 8]
                    invoke pmm.pmm_pin_frame
                    if r0 ~= err.OK then
                        // Rollback already-pinned frames!
                        mem64[stack + frame.slot_s] = r0
                        t0 = mem64[stack + frame.pin_i]
                        while t0 ~= 0 do
                            t0 -= 1
                            mem64[stack + frame.pin_i] = t0
                            t1 = st_p
                            t1 += t0
                            a0 = mem64[pva + t1 * 8]
                            invoke pmm.pmm_unpin_frame
                            t0 = mem64[stack + frame.pin_i]
                        end
                        goto .rel_err
                    end
                    t0 = mem64[stack + frame.pin_i]
                    t0 += 1
                    mem64[stack + frame.pin_i] = t0
                end

                // Map pinned pages into PCIe endpoint's hardware IOMMU domain at non-identity IOVA (>= 0x1000_0000) if active!
                t0 = 0
                mem64[stack + frame.dom_s] = t0
                mem64[stack + frame.iova_s] = t0
                invoke iommu.iommu_is_active
                if r0 ~= 0 then
                    t0 := didx
                    invoke dev_slot
                    t1:32 = mem32[t0 + lt.DevRec.kind]
                    if t1:32 == devt.DEV_KIND_PCI_RAW then
                        t0:32 = mem32[t0 + lt.DevRec.backend]
                        invoke pci_raw_slot
                        t1:32 = mem32[t0 + PciRawRec.iommu_dom_id]
                        if t1:32 ~= 0 then
                            mem64[stack + frame.dom_s] = t1
                            a0 := t1
                            a1 := np
                            invoke iommu.iommu_domain_alloc_iova
                            if r1 ~= err.OK then
                                mem64[stack + frame.slot_s] = r1
                                goto .rollback_pins
                            end
                            mem64[stack + frame.iova_s] = r0
                            t0 = 0
                            mem64[stack + frame.pin_i] = t0
                            while t0 <u np do
                                a0 = mem64[stack + frame.dom_s]
                                a1 = mem64[stack + frame.iova_s]
                                t1 = t0
                                t1 <<= typ.PAGE_SHIFT
                                a1 += t1
                                t1 = st_p
                                t1 += t0
                                a2 = mem64[pva + t1 * 8]
                                a3 = mem64[stack + frame.dir_s]
                                invoke iommu.iommu_domain_map
                                if r0 ~= err.OK then
                                    mem64[stack + frame.slot_s] = r0
                                    t0 = mem64[stack + frame.pin_i]
                                    while t0 ~= 0 do
                                        t0 -= 1
                                        mem64[stack + frame.pin_i] = t0
                                        a0 = mem64[stack + frame.dom_s]
                                        a1 = mem64[stack + frame.iova_s]
                                        t1 = t0
                                        t1 <<= typ.PAGE_SHIFT
                                        a1 += t1
                                        invoke iommu.iommu_domain_unmap
                                        t0 = mem64[stack + frame.pin_i]
                                    end
                                    goto .rollback_pins
                                end
                                t0 = mem64[stack + frame.pin_i]
                                t0 += 1
                                mem64[stack + frame.pin_i] = t0
                            end
                        end
                    end
                end
                goto .publish_dma

            .rollback_pins:
                t0 := np
                mem64[stack + frame.pin_i] = t0
                while t0 ~= 0 do
                    t0 -= 1
                    mem64[stack + frame.pin_i] = t0
                    t1 = st_p
                    t1 += t0
                    a0 = mem64[pva + t1 * 8]
                    invoke pmm.pmm_unpin_frame
                    t0 = mem64[stack + frame.pin_i]
                end
                goto .rel_err

            .publish_dma:
                // Publish DmaBufRec
                t0 = mem64[stack + frame.slot_s]
                invoke dmabuf_slot
                t1 = 1
                mem32[t0 + DmaBufRec.in_use] = t1:32
                mem32[t0 + DmaBufRec.pinned] = t1:32
                mem32[t0 + DmaBufRec.ref_count] = t1:32
                t1 = 0
                mem32[t0 + DmaBufRec.quarantined] = t1:32
                t1 = mem64[stack + frame.pidx_s]
                mem32[t0 + DmaBufRec.owner_proc] = t1:32
                mem32[t0 + DmaBufRec.vmo_idx] = vidx:32
                mem32[t0 + DmaBufRec.dev_idx] = didx:32
                t1 = mem64[stack + frame.dir_s]
                mem32[t0 + DmaBufRec.dir] = t1:32
                mem32[t0 + DmaBufRec.num_pages] = np:32
                mem64[t0 + DmaBufRec.start_page] = st_p
                t1 = mem64[stack + frame.len_s]
                mem64[t0 + DmaBufRec.len_bytes] = t1
                mem64[t0 + DmaBufRec.pages_pa_va] = pva
                t1 = mem64[pva + st_p * 8]
                mem64[t0 + DmaBufRec.first_pa] = t1
                t1 = mem64[stack + frame.dom_s]
                mem32[t0 + DmaBufRec.iommu_dom_id] = t1:32
                t1 = mem64[stack + frame.iova_s]
                mem64[t0 + DmaBufRec.iova_base] = t1

                a0 = mem64[stack + frame.saved]
                invoke dev_lock_release

                // Allocate OBJ_DMABUF handle in caller's table (outside dev_lock!); roll back cleanly on ERR_QUOTA!
                a0 = typ.OBJ_DMABUF
                a1 = mem64[stack + frame.slot_s]
                movi @a2, typ.RIGHT_ALL
                invoke core.core_handle_alloc_cur
                if r1 == err.OK then
                    goto .done
                end

                // Roll back DmaBufRec + PMM pins + write_maps + VmObj ref on handle allocation failure!
                mem64[stack + frame.pin_i] = r1
                invoke dev_lock_take
                mem64[stack + frame.saved] = r0
                t0 = mem64[stack + frame.slot_s]
                invoke dmabuf_slot
                a0 := t0
                a1 = 0
                invoke dmabuf_unpin_all_locked
                t0 = mem64[stack + frame.slot_s]
                invoke dmabuf_slot
                t1 = 0
                mem32[t0 + DmaBufRec.pinned] = t1:32
                mem32[t0 + DmaBufRec.ref_count] = t1:32
                mem32[t0 + DmaBufRec.owner_proc] = t1:32
                mem32[t0 + DmaBufRec.in_use] = t1:32
                t0 = mem64[stack + frame.pin_i]
                mem64[stack + frame.slot_s] = t0

            .rel_err:
                a0 = mem64[stack + frame.saved]
                invoke dev_lock_release
            .unpin_wr_err:
                t0 = mem64[stack + frame.dir_s]
                t0 &= devt.DMA_DIR_FROM_DEV
                if t0 ~= 0 then
                    a0 := vidx
                    invoke core.core_vmo_write_pin_dec
                end
            .unpin_vmo_err:
                a0 = typ.OBJ_VMOBJ
                a1 := vidx
                invoke core.core_obj_unpin_cur
                r0 = 0
                r1 = mem64[stack + frame.slot_s]
            .done:
            end
            ret
        end

    // dev_sys_dmabuf_sync(arg0=dma_h, arg1=off, arg2=len, arg3=dir, cpu) -> (ret0=0, ret1=err)
    align 4
    contract dev_sys_dmabuf_sync
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 352
        stack_net 0
    end
    dev_sys_dmabuf_sync:
        do
            let in_dh @ abi.arg0, in_off @ abi.arg1, in_len @ abi.arg2, in_dir @ abi.arg3
            let off @ abi.s0, len @ abi.s1, dir @ abi.s2, rec @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(didx_s: u64), align 16
                off = in_off
                len = in_len
                dir = in_dir

                a0 := in_dh
                a1 = typ.OBJ_DMABUF
                a2 = 0
                invoke core.core_handle_resolve_cur
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                mem64[stack + frame.didx_s] = r0

                invoke dev_lock_take
                saved := r0

                t0 = mem64[stack + frame.didx_s]
                invoke dmabuf_slot
                rec := t0
                t0:32 = mem32[rec + DmaBufRec.quarantined]
                if t0:32 ~= 0 then
                    rec = err.ERR_DEVICE_LOST
                    goto .rel
                end
                t0 = mem64[rec + DmaBufRec.len_bytes]
                if off >u t0 then
                    rec = err.ERR_RANGE
                    goto .rel
                end
                t0 -= off
                if len >u t0 then
                    rec = err.ERR_RANGE
                    goto .rel
                end

                // Sync each backing page covered by [off, off+len) via L1 dma_cache_sync!
                t1 = 0                                  // done bytes
                while t1 <u len do
                    a0 = off
                    a0 += t1
                    a1 = a0
                    a1 >>= typ.PAGE_SHIFT               // rel page idx
                    a0 &= typ.PAGE_OFFSET_MASK          // offset in page
                    a2 = typ.PAGE_SIZE
                    a2 -= a0
                    t0 = len
                    t0 -= t1
                    if t0 <u a2 then
                        a2 := t0
                    end
                    t0 = mem64[rec + DmaBufRec.start_page]
                    t0 += a1
                    a1 = mem64[rec + DmaBufRec.pages_pa_va]
                    t0 = mem64[a1 + t0 * 8]
                    movi @a1, typ.RUBY_HHDM_BASE
                    t0 += a1
                    t0 += a0                            // HHDM VA of slice
                    a0 := t0
                    a1 := a2
                    a2 := dir
                    t1 += a1
                    invoke mmio.dma_cache_sync
                end
                rec = err.OK

            .rel:
                a0 := saved
                invoke dev_lock_release
                r0 = 0
                r1 := rec
            .done:
            end
            ret
        end

    // dev_sys_open(arg0=dev_kind, arg1=flags, cpu) -> (ret0=dev_h, ret1=err)
    align 4
    contract dev_sys_open
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 320
        stack_net 0
    end
    dev_sys_open:
        do
            let in_k @ abi.arg0, in_f @ abi.arg1
            let dk @ abi.s0, flg @ abi.s1, pidx @ abi.s2, sidx @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                dk = in_k
                flg = in_f
                invoke core.core_cur_proc_job_idx
                pidx := r0
                // Confinement: only PID 1 (overseer) may open raw hardware devices directly!
                if pidx ~= 1 then
                    r0 = 0
                    r1 = err.ERR_ACCESS
                    goto .done
                end

                invoke dev_lock_take
                saved := r0

                // Look up device index by DEV_KIND_* (flags & 0xff == 0 -> primary; ordinal > 0 -> ordinal-th active match)
                a0 = 0
                a1 = flg
                a1 &= 0xff
                if dk == devt.DEV_KIND_PCI_RAW then
                    // Open ordinal-th discovered PCIe endpoint from pci_raw_pool, lazily allocating its DevRec!
                    addr @t0, pci_raw_count
                    t1:32 = mem32[t0]
                    if a1 <u t1 then
                        t0 := a1
                        invoke pci_raw_slot
                        sidx := t0                      // PciRawRec*
                        a0:32 = mem32[sidx + PciRawRec.raw_didx]
                        if a0:32 == 0 then
                            a0 = devt.DEV_KIND_PCI_RAW
                            invoke dev_alloc_static_slot
                            if r0 == 0 then
                                dk = err.ERR_OOM
                                goto .rel_err
                            end
                            // Populate DevRec for SYS_DEV_QUERY & reset ladder!
                            a0 := r0                    // didx
                            mem32[sidx + PciRawRec.raw_didx] = a0:32
                            t0:32 = mem32[sidx + PciRawRec.vendor_dev]
                            mem32[r1 + lt.DevRec.vendor_dev] = t0:32
                            t0:32 = mem32[sidx + PciRawRec.bdf]
                            mem32[r1 + lt.DevRec.bdf] = t0:32
                            t0:32 = mem32[sidx + PciRawRec.class_rev]
                            mem32[r1 + lt.DevRec.aux0] = t0:32
                            t0:32 = mem32[sidx + PciRawRec.reset_caps]
                            mem32[r1 + lt.DevRec.aux1] = t0:32
                            mem32[r1 + lt.DevRec.reset_caps] = t0:32
                            t0 = mem16[sidx + PciRawRec.flr_cap_off]
                            mem16[r1 + lt.DevRec.flr_cap_off] = t0
                            t0 = mem16[sidx + PciRawRec.pm_cap_off]
                            mem16[r1 + lt.DevRec.pm_cap_off] = t0
                            t0 = flg
                            t0 &= 0xff
                            mem32[r1 + lt.DevRec.backend] = t0:32
                            sidx := r1                  // save DevRec* across plat_get_info
                            a2 := a0                    // save didx
                            invoke plat.plat_get_info
                            t0:32 = mem32[r0 + pt.PlatformInfo.iommu_flags]
                            mem32[sidx + lt.DevRec.aux2] = t0:32
                            a0 := a2
                        end
                    end
                elseif a1 == 0 then
                    match dk
                    when devt.DEV_KIND_BLK then
                        addr @t0, dev_blk_idx
                        a0:32 = mem32[t0]
                    when devt.DEV_KIND_RNG then
                        addr @t0, dev_rng_idx
                        a0:32 = mem32[t0]
                    when devt.DEV_KIND_NET then
                        addr @t0, dev_net_idx
                        a0:32 = mem32[t0]
                    when devt.DEV_KIND_DISPLAY then
                        addr @t0, dev_disp_idx
                        a0:32 = mem32[t0]
                    when devt.DEV_KIND_INPUT then
                        addr @t0, dev_in_idx
                        a0:32 = mem32[t0]
                    when devt.DEV_KIND_TELEMETRY then
                        addr @t0, dev_telem_idx
                        a0:32 = mem32[t0]
                    end
                else
                    // Scan devs_pool[1..MAX_DEV_SLOTS-1] for 0-based ordinal-th active device matching dk
                    a2 = 0                              // matched count
                    sidx = 1
                    while sidx <u MAX_DEV_SLOTS do
                        t0 := sidx
                        invoke dev_slot
                        t1:32 = mem32[t0 + lt.DevRec.in_use]
                        if t1:32 ~= 0 then
                            t1:32 = mem32[t0 + lt.DevRec.kind]
                            if t1:32 == dk:32 then
                                if a2 == a1 then
                                    a0 := sidx
                                    break
                                end
                                a2 += 1
                            end
                        end
                        sidx += 1
                    end
                end

                if a0 == 0 then
                    dk = err.ERR_NOT_FOUND
                    goto .rel_err
                end

                // Check DevRec status
                t0 := a0
                invoke dev_slot
                t1:32 = mem32[t0 + lt.DevRec.offlined]
                if t1:32 ~= 0 then
                    dk = err.ERR_DEVICE_LOST
                    goto .rel_err
                end

                // Allocate DevSession slot (1..MAX_DEV_SESSIONS-1)
                a2 := t0                                // save DevRec*
                sidx = 1
                while sidx <u MAX_DEV_SESSIONS do
                    t0 := sidx
                    invoke session_slot
                    a1:32 = mem32[t0 + DevSession.in_use]
                    if a1:32 == 0 then
                        a1 = 1
                        mem32[t0 + DevSession.in_use] = a1:32
                        mem32[t0 + DevSession.ref_count] = a1:32
                        mem32[t0 + DevSession.dev_idx] = a0:32
                        mem32[t0 + DevSession.owner_proc] = pidx:32
                        a1 = 0
                        mem32[t0 + DevSession.has_lease] = a1:32
                        mem64[t0 + DevSession.scope_base_bytes] = a1
                        mem64[t0 + DevSession.scope_len_bytes] = a1
                        a1 = mem64[a2 + lt.DevRec.lease_epoch]
                        mem64[t0 + DevSession.lease_epoch] = a1
                        mem64[t0 + DevSession.flags] = flg
                        dk = err.OK
                        goto .rel
                    end
                    sidx += 1
                end
                dk = err.ERR_OOM
            .rel_err:
                sidx = 0
            .rel:
                a0 := saved
                invoke dev_lock_release

                if dk ~= err.OK then
                    r0 = 0
                    r1 := dk
                    goto .done
                end
                a0 = typ.OBJ_DEVICE
                a1 := sidx
                movi @a2, typ.RIGHT_ALL
                invoke core.core_handle_alloc_cur
            .done:
            end
            ret
        end

    // dev_sys_query(arg0=dev_h, arg1=out_user_va, cpu) -> (ret0=64, ret1=err)
    align 4
    contract dev_sys_query
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 352
        stack_net 0
    end
    dev_sys_query:
        do
            let in_dh @ abi.arg0, in_va @ abi.arg1
            let uva @ abi.s0, sidx @ abi.s1, saved @ abi.s2, res @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(info: u8[64], cap_s: u64), align 16
                uva = in_va
                a0 := in_dh
                a1 = typ.OBJ_DEVICE
                a2 = typ.RIGHT_INSPECT
                invoke core.core_handle_resolve_cur
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                sidx := r0

                invoke dev_lock_take
                saved := r0

                a0 := sidx
                invoke dev_resolve_session_locked
                res := r1
                if r1 == err.OK then
                    t0 := sidx
                    invoke session_slot
                    t1 = mem64[t0 + DevSession.scope_len_bytes]
                    if t1 == 0 then
                        t1 = mem64[r0 + lt.DevRec.cap_bytes]
                    end
                    mem64[stack + frame.cap_s] = t1
                    sidx := r0                          // save DevRec* across smem.zero
                    addr_stack @a0, frame.info
                    a1 = devt.DevInfo.SIZE
                    invoke smem.zero
                    addr_stack @a1, frame.info
                    t0:32 = mem32[sidx + lt.DevRec.kind]
                    mem32[a1 + devt.DevInfo.kind] = t0:32
                    t0 = mem64[stack + frame.cap_s]
                    mem64[a1 + devt.DevInfo.cap_bytes] = t0
                    t0:32 = mem32[sidx + lt.DevRec.block_bytes]
                    mem32[a1 + devt.DevInfo.block_bytes] = t0:32
                    t0:32 = mem32[sidx + lt.DevRec.aux0]
                    mem32[a1 + devt.DevInfo.aux0] = t0:32
                    t0:32 = mem32[sidx + lt.DevRec.aux1]
                    mem32[a1 + devt.DevInfo.aux1] = t0:32
                    t0:32 = mem32[sidx + lt.DevRec.aux2]
                    mem32[a1 + devt.DevInfo.aux2] = t0:32
                    t0 = mem64[sidx + lt.DevRec.lease_epoch]
                    mem64[a1 + devt.DevInfo.lease_epoch] = t0
                    t0:32 = mem32[sidx + lt.DevRec.vendor_dev]
                    mem32[a1 + devt.DevInfo.vendor_dev] = t0:32
                    t0:32 = mem32[sidx + lt.DevRec.bdf]
                    mem32[a1 + devt.DevInfo.bdf] = t0:32
                end

                a0 := saved
                invoke dev_lock_release

                if res ~= err.OK then
                    r0 = 0
                    r1 := res
                    goto .done
                end
                a0 := uva
                addr_stack @a1, frame.info
                a2 = devt.DevInfo.SIZE
                invoke uacc.copy_to_user
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                else
                    r0 = devt.DevInfo.SIZE
                    r1 = err.OK
                end
            .done:
            end
            ret
        end

    // dev_dmabuf_get_sg_impl(arg0=sidx, arg1=dma_idx, arg2=user_va, arg3=max_entries, arg4=tmp_ptr, cpu) -> (ret0=entry_count, ret1=err)
    // Coalesces DmaBuf IOVA (1 entry when IOMMU active) or contiguous host PAs into 16B DmaSgEntry records,
    // copying out in 32-entry (512B) batches strictly outside dev_lock.
    align 4
    contract dev_dmabuf_get_sg_impl
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 320
        stack_net 0
    end
    dev_dmabuf_get_sg_impl:
        do
            let in_sidx @ abi.arg0, in_didx @ abi.arg1, in_uva @ abi.arg2, in_max @ abi.arg3, in_tmp @ abi.arg4
            let sidx @ abi.s0, didx @ abi.s1, pcur @ abi.s2, copied @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if in_uva == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if in_max == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if in_didx == 0 then
                r0 = 0
                r1 = err.ERR_BAD_HANDLE
                ret
            end
            if in_didx >=u MAX_DMABUFS then
                r0 = 0
                r1 = err.ERR_BAD_HANDLE
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(uva: u64, max_e: u64, tmp_p: u64, npages: u64, bcnt: u64, drec: u64, run_pa: u64, run_len: u64, err_s: u64), align 16
                sidx = in_sidx
                didx = in_didx
                mem64[stack + frame.uva] = in_uva
                mem64[stack + frame.max_e] = in_max
                mem64[stack + frame.tmp_p] = in_tmp
                pcur = 0
                copied = 0

            .sg_batch_loop:
                invoke dev_lock_take
                saved := r0

                a0 := sidx
                invoke dev_resolve_session_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.err_s] = r1
                    a0 := saved
                    invoke dev_lock_release
                    r0 = 0
                    r1 = mem64[stack + frame.err_s]
                    goto .done
                end
                t0:32 = mem32[r0 + lt.DevRec.kind]
                if t0:32 ~= devt.DEV_KIND_PCI_RAW then
                    a0 := saved
                    invoke dev_lock_release
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end

                t0 := didx
                invoke dmabuf_slot
                mem64[stack + frame.drec] = t0
                a0:32 = mem32[t0 + DmaBufRec.in_use]
                if a0:32 == 0 then
                    a0 := saved
                    invoke dev_lock_release
                    r0 = 0
                    r1 = err.ERR_BAD_HANDLE
                    goto .done
                end
                a0:32 = mem32[t0 + DmaBufRec.quarantined]
                if a0:32 ~= 0 then
                    a0 := saved
                    invoke dev_lock_release
                    r0 = 0
                    r1 = err.ERR_DEVICE_LOST
                    goto .done
                end
                a0:32 = mem32[t0 + DmaBufRec.pinned]
                if a0:32 == 0 then
                    a0 := saved
                    invoke dev_lock_release
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end

                // Verify DmaBuf is bound to THIS DEV_KIND_PCI_RAW device
                t0 := sidx
                invoke session_slot
                a0:32 = mem32[t0 + DevSession.dev_idx]
                t0 = mem64[stack + frame.drec]
                a1:32 = mem32[t0 + DmaBufRec.dev_idx]
                if a0:32 ~= a1:32 then
                    a0 := saved
                    invoke dev_lock_release
                    r0 = 0
                    r1 = err.ERR_ACCESS
                    goto .done
                end

                a0:32 = mem32[t0 + DmaBufRec.num_pages]
                mem64[stack + frame.npages] = a0
                if a0 == 0 then
                    a0 := saved
                    invoke dev_lock_release
                    r0 = 0
                    r1 = err.OK
                    goto .done
                end

                // IOMMU fast path: 1 single coalesced IOVA entry covering all pages
                a1 = mem64[t0 + DmaBufRec.iova_base]
                if a1 ~= 0 then
                    a0 <<= typ.PAGE_SHIFT
                    t1 = mem64[stack + frame.tmp_p]
                    mem64[t1 + devt.DmaSgEntry.iova] = a1
                    mem64[t1 + devt.DmaSgEntry.len] = a0
                    a0 := saved
                    invoke dev_lock_release
                    a0 = mem64[stack + frame.uva]
                    a1 = mem64[stack + frame.tmp_p]
                    a2 = devt.DmaSgEntry.SIZE
                    invoke uacc.copy_to_user
                    if r0 ~= err.OK then
                        r1 := r0
                        r0 = 0
                        goto .done
                    end
                    r0 = 1
                    r1 = err.OK
                    goto .done
                end

                // Identity host PA path: coalesce contiguous physical pages in 32-entry batches
                a1 = mem64[t0 + DmaBufRec.pages_pa_va]
                if a1 == 0 then
                    a0 := saved
                    invoke dev_lock_release
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end

                a2 = 0
                mem64[stack + frame.bcnt] = a2
                while pcur <u a0 do
                    a2 = mem64[stack + frame.bcnt]
                    if a2 >=u 32 then
                        break
                    end
                    t1 = copied
                    t1 += a2
                    a3 = mem64[stack + frame.max_e]
                    if t1 >=u a3 then
                        a0 := saved
                        invoke dev_lock_release
                        r0 = 0
                        r1 = err.ERR_RANGE
                        goto .done
                    end

                    // Start new contiguous physical run at pcur
                    t0 = mem64[stack + frame.drec]
                    t1 = mem64[t0 + DmaBufRec.start_page]
                    t1 += pcur
                    a1 = mem64[t0 + DmaBufRec.pages_pa_va]
                    a3 = mem64[a1 + t1 * 8]
                    mem64[stack + frame.run_pa] = a3
                    movi @t1, typ.PAGE_SIZE
                    mem64[stack + frame.run_len] = t1
                    pcur += 1

                    while pcur <u a0 do
                        t0 = mem64[stack + frame.drec]
                        t1 = mem64[t0 + DmaBufRec.start_page]
                        t1 += pcur
                        a1 = mem64[t0 + DmaBufRec.pages_pa_va]
                        a3 = mem64[a1 + t1 * 8]
                        t0 = mem64[stack + frame.run_pa]
                        t1 = mem64[stack + frame.run_len]
                        t0 += t1
                        if a3 ~= t0 then
                            break
                        end
                        movi @t0, typ.PAGE_SIZE
                        t1 += t0
                        mem64[stack + frame.run_len] = t1
                        pcur += 1
                    end

                    // Append DmaSgEntry to staging batch buffer
                    a2 = mem64[stack + frame.bcnt]
                    t0 := a2
                    t0 <<= 4                            // * DmaSgEntry.SIZE (16)
                    t1 = mem64[stack + frame.tmp_p]
                    t1 += t0
                    a3 = mem64[stack + frame.run_pa]
                    mem64[t1 + devt.DmaSgEntry.iova] = a3
                    a3 = mem64[stack + frame.run_len]
                    mem64[t1 + devt.DmaSgEntry.len] = a3
                    a2 += 1
                    mem64[stack + frame.bcnt] = a2
                end

                // If more pages remain AND this batch already filled max_entries, fail ERR_RANGE before copying
                if pcur <u a0 then
                    a2 = mem64[stack + frame.bcnt]
                    t1 = copied
                    t1 += a2
                    a3 = mem64[stack + frame.max_e]
                    if t1 >=u a3 then
                        a0 := saved
                        invoke dev_lock_release
                        r0 = 0
                        r1 = err.ERR_RANGE
                        goto .done
                    end
                end

                a0 := saved
                invoke dev_lock_release

                a2 = mem64[stack + frame.bcnt]
                if a2 ~= 0 then
                    t0 := copied
                    t0 <<= 4
                    a0 = mem64[stack + frame.uva]
                    t1 := a0
                    a0 += t0
                    if a0 <u t1 then
                        r0 = 0
                        r1 = err.ERR_FAULT
                        goto .done
                    end
                    a1 = mem64[stack + frame.tmp_p]
                    a2 <<= 4
                    invoke uacc.copy_to_user
                    if r0 ~= err.OK then
                        r1 := r0
                        r0 = 0
                        goto .done
                    end
                    a2 = mem64[stack + frame.bcnt]
                    copied += a2
                end

                a0 = mem64[stack + frame.npages]
                if pcur <u a0 then
                    goto .sg_batch_loop
                end

                r0 := copied
                r1 = err.OK
            .done:
            end
            ret
        end

    // dev_sys_control(arg0=dev_h, arg1=op, arg2=arg0, arg3=arg1, arg4=arg2, cpu) -> (ret0=val, ret1=err)
    align 4
if_arch aarch64
    contract dev_sys_control
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, x6, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 1600
        stack_net 0
    end
elseif_arch x86
    contract dev_sys_control
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 1600
        stack_net 0
    end
end
    dev_sys_control:
        do
            let in_dh @ abi.arg0, in_op @ abi.arg1, in_a0 @ abi.arg2, in_a1 @ abi.arg3, in_a2 @ abi.arg4
            let op @ abi.s0, ca0 @ abi.s1, ca1 @ abi.s2, sidx @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ca2: u64, res_v: u64, res_e: u64, dr_s: u64, aux_s: u64, tmp: u8[768]), align 16
                op = in_op
                ca0 = in_a0
                ca1 = in_a1
                mem64[stack + frame.ca2] = in_a2
                t0 = 0
                mem64[stack + frame.res_v] = t0
                mem64[stack + frame.aux_s] = t0

                sidx = in_dh
                a0 := sidx
                a1 = typ.OBJ_DEVICE
                a2 = typ.RIGHT_CONTROL
                if op == devt.DEV_OP_QUERY_RESET_CAPS then
                    a2 = typ.RIGHT_INSPECT
                elseif op == devt.DEV_OP_DISPLAY_EDID then
                    a2 = typ.RIGHT_INSPECT
                elseif op == devt.DEV_OP_TELEM_SYSTEM then
                    a2 = typ.RIGHT_INSPECT
                elseif op == devt.DEV_OP_TELEM_PROCS then
                    a2 = typ.RIGHT_INSPECT
                elseif op == devt.DEV_OP_TELEM_CPUS then
                    a2 = typ.RIGHT_INSPECT
                elseif op == devt.DEV_OP_DMABUF_IOVA then
                    movi @a2, typ.RIGHT_DMA
                elseif op == devt.DEV_OP_DMABUF_GET_SG then
                    movi @a2, typ.RIGHT_DMA
                end
                invoke core.core_handle_resolve_cur
                t0 = err.ERR_ACCESS
                if r1 == t0 then
                    if op == devt.DEV_OP_QUERY_RESET_CAPS then
                        a0 := sidx
                        a1 = typ.OBJ_DEVICE
                        a2 = typ.RIGHT_CONTROL
                        invoke core.core_handle_resolve_cur
                    elseif op == devt.DEV_OP_DISPLAY_EDID then
                        a0 := sidx
                        a1 = typ.OBJ_DEVICE
                        a2 = typ.RIGHT_CONTROL
                        invoke core.core_handle_resolve_cur
                    end
                end
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                sidx := r0

                // K2 confinement: fault-injection (0x80+) & hardware quiesce/reset ops are PID-1-only!
                if op >=u devt.DEV_OP_FI_WEDGE then
                    goto .chk_pid1
                end
                if op == devt.DEV_OP_QUIESCE_RESET then
                .chk_pid1:
                    invoke core.core_cur_proc_job_idx
                    if r0 ~= 1 then
                        r0 = 0
                        r1 = err.ERR_ACCESS
                        goto .done
                    end
                end

                // Pre-resolve VmObj/DmaBuf handle BEFORE taking dev_lock(2) (strict lock order: core(1) < dev(2)!)
                if op == devt.DEV_OP_PRESENT_IMPORT_BACKING then
                    a0 := ca0
                    a1 = typ.OBJ_VMOBJ
                    a2 = typ.RIGHT_READ
                    invoke core.core_handle_resolve_cur
                    if r1 ~= err.OK then
                        r0 = 0
                        goto .done
                    end
                    mem64[stack + frame.aux_s] = r0
                    a0 := r0
                    invoke core.core_vmo_ref_inc
                    invoke core.core_cur_proc_job_idx
                    ca1 := r0                           // capture importing proc idx (unused for IMPORT_BACKING)
                elseif op == devt.DEV_OP_PRESENT_RELEASE_BACKING then
                    // Opcode 0x04 is shared with DEV_OP_INPUT_SNAPSHOT; preserve ca1 and stash cur_pidx in aux_s
                    invoke core.core_cur_proc_job_idx
                    mem64[stack + frame.aux_s] = r0
                elseif op == devt.DEV_OP_DMABUF_IOVA then
                    a0 := ca0
                    a1 = typ.OBJ_DMABUF
                    movi @a2, typ.RIGHT_DMA
                    invoke core.core_handle_resolve_cur
                    if r1 ~= err.OK then
                        r0 = 0
                        goto .done
                    end
                    mem64[stack + frame.aux_s] = r0
                elseif op == devt.DEV_OP_DMABUF_GET_SG then
                    a0 := ca0
                    a1 = typ.OBJ_DMABUF
                    movi @a2, typ.RIGHT_DMA
                    invoke core.core_handle_resolve_cur
                    if r1 ~= err.OK then
                        r0 = 0
                        goto .done
                    end
                    a1 := r0
                    a0 := sidx
                    a2 := ca1
                    a3 = mem64[stack + frame.ca2]
                    addr_stack @a4, frame.tmp
                    invoke dev_dmabuf_get_sg_impl
                    goto .done
                end

                invoke dev_lock_take
                saved := r0

                a0 := sidx
                invoke dev_resolve_session_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.res_e] = r1
                    goto .rel
                end
                t1 := r0                                // DevRec*
                mem64[stack + frame.dr_s] = t1

                // K2 device-kind gate: ensure op matches target lt.DevRec.kind!
                a0:32 = mem32[t1 + lt.DevRec.kind]
                a1 = 0
                match op
                when devt.DEV_OP_MODESET_TEST, devt.DEV_OP_MODESET_COMMIT, devt.DEV_OP_PRESENT_IMPORT_BACKING, devt.DEV_OP_DISPLAY_EDID then
                    a1 = devt.DEV_KIND_DISPLAY
                when devt.DEV_OP_INPUT_SNAPSHOT then
                    // Opcode 0x04 is valid for both DEV_KIND_DISPLAY (RELEASE_BACKING) and DEV_KIND_INPUT (INPUT_SNAPSHOT)
                    if a0 ~= devt.DEV_KIND_DISPLAY then
                        a1 = devt.DEV_KIND_INPUT
                    end
                when devt.DEV_OP_INPUT_READ then
                    a1 = devt.DEV_KIND_INPUT
                when devt.DEV_OP_RNG_READ then
                    a1 = devt.DEV_KIND_RNG
                when devt.DEV_OP_NET_MAC then
                    a1 = devt.DEV_KIND_NET
                when devt.DEV_OP_BLK_SCOPE then
                    a1 = devt.DEV_KIND_BLK
                when devt.DEV_OP_PCI_CFG_READ, devt.DEV_OP_PCI_CFG_WRITE, devt.DEV_OP_PCI_BAR_INFO, devt.DEV_OP_PCI_MAP_BAR, devt.DEV_OP_PCI_MAP_BAR_RANGE, devt.DEV_OP_PCI_IRQ_ACK, devt.DEV_OP_DMABUF_IOVA, devt.DEV_OP_PCI_CLAIM_RAW then
                    a1 = devt.DEV_KIND_PCI_RAW
                when devt.DEV_OP_TELEM_SYSTEM, devt.DEV_OP_TELEM_PROCS, devt.DEV_OP_TELEM_CPUS then
                    a1 = devt.DEV_KIND_TELEMETRY
                end
                if a1 ~= 0 then
                    if a0 ~= a1 then
                        t0 = err.ERR_INVAL
                        mem64[stack + frame.res_e] = t0
                        goto .rel
                    end
                end

                t0 = err.ERR_UNSUPPORTED
                mem64[stack + frame.res_e] = t0
                match op
                when devt.DEV_OP_RNG_READ then
                    // ca0 = out_user_va, ca1 = len (1..64)
                    if ca1 == 0 then
                        t0 = err.ERR_INVAL
                        mem64[stack + frame.res_e] = t0
                        goto .rel
                    end
                    if ca1 >u 64 then
                        ca1 = 64
                    end
                    t0:32 = mem32[t1 + lt.DevRec.backend]
                    if t0:32 == RNG_BACKEND_HW then
                        invoke timer.timer_now_ns
                        a2 := r0
                        addr_stack @a0, frame.tmp
                        a1 := ca1
                        invoke rtc_rng.rng_fill_bytes
                        mem64[stack + frame.res_e] = r0
                        if r0 == err.OK then
                            mem64[stack + frame.res_v] = ca1
                        end
                    else
                        a0 := t1
                        a1 := ca1
                        invoke virtio_rng_read_locked
                        mem64[stack + frame.res_v] = r0
                        mem64[stack + frame.res_e] = r1
                        if r1 == err.OK then
                            t1 = mem64[stack + frame.dr_s]
                            addr_stack @a0, frame.tmp
                            a1 = mem64[t1 + lt.DevRec.scratch_va]
                            a2 := ca1
                            invoke smem.copy
                        end
                    end
                when devt.DEV_OP_FI_WEDGE then
                    // B5 fault-injection: ca0 = 0(off) / 1(slow) / 2(permanent)
                    mem32[t1 + lt.DevRec.wedge_mode] = ca0:32
                    if ca0 == 0 then
                        mem32[t1 + lt.DevRec.offlined] = ca0:32
                    end
                    goto .rel_ok
                when devt.DEV_OP_QUERY_RESET_CAPS then
                    t0:32 = mem32[t1 + lt.DevRec.reset_caps]
                    mem64[stack + frame.res_v] = t0
                    goto .rel_ok
                when devt.DEV_OP_QUIESCE_RESET then
                    if ca0 ~= 0 then
                        t0 = err.ERR_INVAL
                        mem64[stack + frame.res_e] = t0
                    elseif ca1 ~= 0 then
                        t0 = err.ERR_INVAL
                        mem64[stack + frame.res_e] = t0
                    else
                        t0 := sidx
                        invoke session_slot
                        a0:32 = mem32[t0 + DevSession.dev_idx]
                        a1 = 0
                        invoke dev_quiesce_reset_locked
                        mem64[stack + frame.res_e] = r0
                        if r0 == err.OK then
                            t1 = mem64[stack + frame.dr_s]
                            t0 = mem64[t1 + lt.DevRec.lease_epoch]
                            mem64[stack + frame.res_v] = t0
                        end
                    end
                when devt.DEV_OP_NET_MAC then
                    t0:32 = mem32[t1 + lt.DevRec.aux2]
                    t0 <<= 32
                    a0:32 = mem32[t1 + lt.DevRec.aux1]
                    t0 |= a0
                    mem64[stack + frame.res_v] = t0
                    goto .rel_ok
                when devt.DEV_OP_BLK_SCOPE then
                    // Partition LBA scoping: ca0 = base_bytes, ca1 = len_bytes (512B aligned, monotonic narrowing!)
                    a0 = ca0
                    a0 |= ca1
                    a0 &= 511
                    if ca1 == 0 then
                        t0 = err.ERR_INVAL
                        mem64[stack + frame.res_e] = t0
                    elseif a0 ~= 0 then
                        t0 = err.ERR_INVAL
                        mem64[stack + frame.res_e] = t0
                    else
                        a0 = mem64[t1 + lt.DevRec.cap_bytes]
                        if ca0 >u a0 then
                            t0 = err.ERR_RANGE
                            mem64[stack + frame.res_e] = t0
                        else
                            a0 -= ca0
                            if ca1 >u a0 then
                                t0 = err.ERR_RANGE
                                mem64[stack + frame.res_e] = t0
                            else
                                t0 := sidx
                                invoke session_slot
                                a1 = mem64[t0 + DevSession.scope_len_bytes]
                                if a1 ~= 0 then
                                    // Already scoped: enforce monotonic narrowing [ca0, ca0+ca1) <= [old_base, old_base+old_len)!
                                    a0 = mem64[t0 + DevSession.scope_base_bytes]
                                    if ca0 <u a0 then
                                        t0 = err.ERR_ACCESS
                                        mem64[stack + frame.res_e] = t0
                                        goto .rel
                                    end
                                    a2 = ca0
                                    a2 -= a0
                                    if a2 >u a1 then
                                        t0 = err.ERR_ACCESS
                                        mem64[stack + frame.res_e] = t0
                                        goto .rel
                                    end
                                    a1 -= a2
                                    if ca1 >u a1 then
                                        t0 = err.ERR_ACCESS
                                        mem64[stack + frame.res_e] = t0
                                        goto .rel
                                    end
                                end
                                mem64[t0 + DevSession.scope_base_bytes] = ca0
                                mem64[t0 + DevSession.scope_len_bytes] = ca1
                                goto .rel_ok
                            end
                        end
                    end
                when devt.DEV_OP_PRESENT_IMPORT_BACKING then
                    addr @t0, disp_drv_ptr
                    t0 = mem64[t0]
                    if t0 == 0 then
                        t0 = err.ERR_UNSUPPORTED
                        mem64[stack + frame.res_e] = t0
                    else
                        a0 = mem64[stack + frame.aux_s] // vmo_idx
                        a1 := ca1                       // owner_pidx
                        t0 = mem64[t0 + lt.DisplayTable.import_backing_locked]
                        invoke_ind @t0 // advise:contract lt.cb_disp_import_fn
                        mem64[stack + frame.res_v] = r0
                        mem64[stack + frame.res_e] = r1
                    end
                when devt.DEV_OP_MODESET_TEST, devt.DEV_OP_MODESET_COMMIT then
                    // MODESET_TEST (1) & MODESET_COMMIT (2): ca0 = (w<<32)|h, ca1 = fmt (1..2)
                    addr @t0, disp_drv_ptr
                    t0 = mem64[t0]
                    if t0 == 0 then
                        t0 = err.ERR_UNSUPPORTED
                        mem64[stack + frame.res_e] = t0
                    else
                        a0 = mem64[stack + frame.dr_s]
                        a1 = 0
                        if op == devt.DEV_OP_MODESET_COMMIT then
                            a1 = 1
                        end
                        a2 := ca0
                        a3 := ca1
                        t0 = mem64[t0 + lt.DisplayTable.modeset_locked]
                        invoke_ind @t0 // advise:contract lt.cb_disp_modeset_fn
                        mem64[stack + frame.res_e] = r0
                    end
                when devt.DEV_OP_DISPLAY_EDID then
                    // ca0 = user_buf_va, ca1 = cap -> copy up to min(cap, disp_edid_len) bytes via frame.tmp[768]
                    addr @t0, disp_drv_ptr
                    t0 = mem64[t0]
                    if t0 == 0 then
                        t0 = err.ERR_UNSUPPORTED
                        mem64[stack + frame.res_e] = t0
                    else
                        addr_stack @a0, frame.tmp
                        a1 := ca1
                        if a1 >u 512 then
                            a1 = 512
                        end
                        t0 = mem64[t0 + lt.DisplayTable.get_edid_locked]
                        invoke_ind @t0 // advise:contract lt.cb_disp_get_edid_fn
                        mem64[stack + frame.res_v] = r0
                        goto .rel_ok
                    end
                when devt.DEV_OP_FI_INPUT_SAT then
                    // B1: saturate input ring, latch HID key bit in authoritative bitmap & post IN_OVERFLOW_RESET!
                    addr @t0, input_drv_ptr
                    t0 = mem64[t0]
                    if t0 == 0 then
                        t0 = err.ERR_UNSUPPORTED
                        mem64[stack + frame.res_e] = t0
                    else
                        a0 := ca0
                        a1 := ca1
                        t0 = mem64[t0 + lt.InputTable.inject_sat_locked]
                        invoke_ind @t0 // advise:contract lt.cb_in_sat_fn
                        mem64[stack + frame.res_v] = r0
                        goto .rel_ok
                    end
                when devt.DEV_OP_INPUT_SNAPSHOT then
                    // Opcode 0x04 is shared between DEV_KIND_DISPLAY (DEV_OP_PRESENT_RELEASE_BACKING)
                    // and DEV_KIND_INPUT (DEV_OP_INPUT_SNAPSHOT), disambiguated by DevRec.kind!
                    a0:32 = mem32[t1 + lt.DevRec.kind]
                    if a0:32 == devt.DEV_KIND_DISPLAY then
                        t0 = 1
                        mem64[stack + frame.dr_s] = t0  // post-lock sentinel: 1 = RELEASE_BACKING
                        addr @t0, disp_drv_ptr
                        t0 = mem64[t0]
                        if t0 == 0 then
                            t0 = err.ERR_UNSUPPORTED
                            mem64[stack + frame.res_e] = t0
                        else
                            a0 := t1                    // dr
                            a1 := ca0                   // backing_id
                            a2 = mem64[stack + frame.aux_s] // cur_pidx
                            t0 = mem64[t0 + lt.DisplayTable.release_backing_locked]
                            invoke_ind @t0 // advise:contract lt.cb_disp_release_backing_fn
                            mem64[stack + frame.aux_s] = r0 // vmo_idx to drop outside dev_lock
                            mem64[stack + frame.res_e] = r1
                            t0 = 0
                            mem64[stack + frame.res_v] = t0
                        end
                    else
                        t0 = 0
                        mem64[stack + frame.dr_s] = t0  // post-lock sentinel: 0 = INPUT_SNAPSHOT
                        // Copy 48B InputOverflowSnapshot into stack frame.tmp; ack happens ONLY after copy_to_user == OK!
                        addr @t0, input_drv_ptr
                        t0 = mem64[t0]
                        if t0 == 0 then
                            t0 = err.ERR_UNSUPPORTED
                            mem64[stack + frame.res_e] = t0
                        else
                            addr_stack @a0, frame.tmp
                            a1 = 0
                            t0 = mem64[t0 + lt.InputTable.build_snapshot_locked]
                            invoke_ind @t0 // advise:contract lt.cb_in_snap_fn
                            mem64[stack + frame.res_v] = r0
                            goto .rel_ok
                        end
                    end
                when devt.DEV_OP_INPUT_READ then
                    // Single lease-holder consumer: require active lease on DEV_KIND_INPUT session!
                    t0 := sidx
                    invoke session_slot
                    a0:32 = mem32[t0 + DevSession.has_lease]
                    if a0:32 == 0 then
                        t0 = err.ERR_ACCESS
                        mem64[stack + frame.res_e] = t0
                    elseif ca1 == 0 then
                        t0 = err.ERR_INVAL
                        mem64[stack + frame.res_e] = t0
                    else
                        addr @t0, input_drv_ptr
                        t0 = mem64[t0]
                        if t0 == 0 then
                            t0 = err.ERR_UNSUPPORTED
                            mem64[stack + frame.res_e] = t0
                        else
                            addr @t1, xhci_online
                            a0:32 = mem32[t1]
                            t0 = mem64[t0 + lt.InputTable.poll_locked]
                            invoke_ind @t0 // advise:contract lt.cb_in_poll_fn
                            addr_stack @a0, frame.tmp
                            a1 := ca1
                            if a1 >u IN_READ_MAX then
                                a1 = IN_READ_MAX
                            end
                            addr @t0, input_drv_ptr
                            t0 = mem64[t0]
                            t0 = mem64[t0 + lt.InputTable.peek_ring_locked]
                            invoke_ind @t0 // advise:contract lt.cb_in_peek_fn
                            mem64[stack + frame.res_v] = r0
                            goto .rel_ok
                        end
                    end
                when devt.DEV_OP_PCI_CFG_READ then
                    // ca0 = reg_off (4B-aligned < 4096) -> (val32, OK)
                    t0 = ca0
                    t0 &= 3
                    if t0 ~= 0 then
                        t0 = err.ERR_INVAL
                        mem64[stack + frame.res_e] = t0
                    else
                        movi @t0, 4096
                        if ca0 >=u t0 then
                            t0 = err.ERR_INVAL
                            mem64[stack + frame.res_e] = t0
                        else
                            a0:32 = mem32[t1 + lt.DevRec.bdf]
                            a1 := ca0
                            invoke pci_cfg_read32
                            mem64[stack + frame.res_v] = r0
                            goto .rel_ok
                        end
                    end
                when devt.DEV_OP_PCI_CFG_WRITE then
                    // ca0 = (val32 << 32) | reg_off (mediated PCI config write)
                    t0:32 = mem32[t1 + lt.DevRec.backend]
                    invoke pci_raw_slot
                    a0 := t0
                    a1 = ca0
                    movi @t0, 0xffffffff
                    a1 &= t0
                    a2 = ca0
                    a2 >>= 32
                    invoke pci_raw_cfg_write_mediated_locked
                    mem64[stack + frame.res_e] = r0
                when devt.DEV_OP_PCI_BAR_INFO then
                    // ca0 = bar_idx (0..5), ca1 = 0:size / 1:flags -> (val, OK) or ERR_NOT_FOUND
                    if ca0 >=u 6 then
                        t0 = err.ERR_INVAL
                        mem64[stack + frame.res_e] = t0
                    elseif ca1 >u 1 then
                        t0 = err.ERR_INVAL
                        mem64[stack + frame.res_e] = t0
                    else
                        t0:32 = mem32[t1 + lt.DevRec.backend]
                        invoke pci_raw_slot
                        t1 := t0
                        t1 += PciRawRec.bar_size
                        a0 = mem64[t1 + ca0 * 8]
                        if a0 == 0 then
                            t1 = err.ERR_NOT_FOUND
                            mem64[stack + frame.res_e] = t1
                        elseif ca1 == 0 then
                            mem64[stack + frame.res_v] = a0
                            goto .rel_ok
                        else
                            t1 := t0
                            t1 += PciRawRec.bar_flags
                            a0:32 = mem32[t1 + ca0 * 4]
                            mem64[stack + frame.res_v] = a0
                            goto .rel_ok
                        end
                    end
                when devt.DEV_OP_PCI_MAP_BAR then
                    // ca0 = bar_idx (0..5), ca1 = flags (bit0=WC_HINT); mint VMO_KIND_MMIO handle AFTER dev_lock_release!
                    if ca0 >=u 6 then
                        t0 = err.ERR_INVAL
                        mem64[stack + frame.res_e] = t0
                    elseif ca1 >u 1 then
                        t0 = err.ERR_INVAL
                        mem64[stack + frame.res_e] = t0
                    else
                        t0:32 = mem32[t1 + lt.DevRec.backend]
                        invoke pci_raw_slot
                        t1 := t0
                        t1 += PciRawRec.bar_size
                        a0 = mem64[t1 + ca0 * 8]
                        if a0 == 0 then
                            t1 = err.ERR_NOT_FOUND
                            mem64[stack + frame.res_e] = t1
                        else
                            t1 := t0
                            t1 += PciRawRec.bar_flags
                            a1:32 = mem32[t1 + ca0 * 4]
                            a1 &= 1
                            if a1 ~= 0 then
                                t1 = err.ERR_UNSUPPORTED
                                mem64[stack + frame.res_e] = t1
                            else
                                t1 := t0
                                t1 += PciRawRec.bar_pa
                                a1 = mem64[t1 + ca0 * 8]
                                a2 = a1
                                a2 &= typ.PAGE_OFFSET_MASK
                                if a1 == 0 then
                                    t1 = err.ERR_INVAL
                                    mem64[stack + frame.res_e] = t1
                                elseif a2 ~= 0 then
                                    t1 = err.ERR_INVAL
                                    mem64[stack + frame.res_e] = t1
                                else
                                    // Round BAR size up to 4 KiB page multiple (capped at 256 MiB)
                                    movi @t1, typ.PAGE_OFFSET_MASK
                                    a0 += t1
                                    a0 &= ~typ.PAGE_OFFSET_MASK
                                    movi @t1, 0x10000000
                                    if a0 >u t1 then
                                        t1 = err.ERR_RANGE
                                        mem64[stack + frame.res_e] = t1
                                    else
                                        addr_stack @t1, frame.tmp
                                        mem64[t1 + 0] = a1          // bar_pa
                                        mem64[t1 + 8] = a0          // map_sz
                                        a2 = 0
                                        if ca1 ~= 0 then
                                            a2 = mm.VMO_F_MMIO_WC
                                        end
                                        mem64[t1 + 16] = a2         // vmo_flags
                                        goto .rel_ok
                                    end
                                end
                            end
                        end
                    end
                when devt.DEV_OP_PCI_MAP_BAR_RANGE then
                    // ca0 = bar_idx | (flags << 8), ca1 = page-aligned off, frame.ca2 = page-aligned len
                    a2 = ca0
                    a2 &= 0xff                          // bar_idx (0..5)
                    a3 = ca0
                    a3 >>= 8                            // flags (0=UC, 1=WC_HINT)
                    a0 = mem64[stack + frame.ca2]       // len
                    if a2 >=u 6 then
                        t0 = err.ERR_INVAL
                        mem64[stack + frame.res_e] = t0
                    elseif a3 >u 1 then
                        t0 = err.ERR_INVAL
                        mem64[stack + frame.res_e] = t0
                    elseif a0 == 0 then
                        t0 = err.ERR_INVAL
                        mem64[stack + frame.res_e] = t0
                    else
                        t0 := ca1
                        t0 |= a0
                        t0 &= typ.PAGE_OFFSET_MASK
                        if t0 ~= 0 then
                            t0 = err.ERR_INVAL
                            mem64[stack + frame.res_e] = t0
                        else
                            movi @t0, 0x10000000        // 256 MiB max single MMIO BAR range VmObj
                            if a0 >u t0 then
                                t0 = err.ERR_RANGE
                                mem64[stack + frame.res_e] = t0
                            else
                                a1 := ca1
                                a1 += a0                // end = off + len
                                if a1 <u ca1 then
                                    t0 = err.ERR_RANGE
                                    mem64[stack + frame.res_e] = t0
                                else
                                    t0:32 = mem32[t1 + lt.DevRec.backend]
                                    invoke pci_raw_slot
                                    t1 := t0
                                    t1 += PciRawRec.bar_size
                                    a0 = mem64[t1 + a2 * 8]
                                    if a0 == 0 then
                                        t1 = err.ERR_NOT_FOUND
                                        mem64[stack + frame.res_e] = t1
                                    else
                                        movi @t1, typ.PAGE_OFFSET_MASK
                                        a4 := a0
                                        a0 += t1
                                        if a0 <u a4 then
                                            a0 := a4
                                        end
                                        a0 &= ~typ.PAGE_OFFSET_MASK
                                        if a1 >u a0 then
                                            t1 = err.ERR_RANGE
                                            mem64[stack + frame.res_e] = t1
                                        else
                                            t1 := t0
                                            t1 += PciRawRec.bar_flags
                                            a1:32 = mem32[t1 + a2 * 4]
                                            a1 &= 1
                                            if a1 ~= 0 then
                                                t1 = err.ERR_UNSUPPORTED
                                                mem64[stack + frame.res_e] = t1
                                            else
                                                t1 := t0
                                                t1 += PciRawRec.bar_pa
                                                a1 = mem64[t1 + a2 * 8]
                                                a0 := a1
                                                a0 &= typ.PAGE_OFFSET_MASK
                                                if a1 == 0 then
                                                    t1 = err.ERR_INVAL
                                                    mem64[stack + frame.res_e] = t1
                                                elseif a0 ~= 0 then
                                                    t1 = err.ERR_INVAL
                                                    mem64[stack + frame.res_e] = t1
                                                else
                                                    a0 := a1
                                                    a0 += ca1           // map_pa = bar_pa + off
                                                    if a0 <u a1 then
                                                        t1 = err.ERR_RANGE
                                                        mem64[stack + frame.res_e] = t1
                                                    else
                                                        t0 = mem64[stack + frame.ca2]
                                                        a1 := a0
                                                        a1 += t0        // map_pa + len wraparound check
                                                        if a1 <u a0 then
                                                            t1 = err.ERR_RANGE
                                                            mem64[stack + frame.res_e] = t1
                                                        else
                                                            addr_stack @t1, frame.tmp
                                                            mem64[t1 + 0] = a0  // map_pa
                                                            mem64[t1 + 8] = t0  // map_len
                                                            a2 = 0
                                                            if a3 ~= 0 then
                                                                a2 = mm.VMO_F_MMIO_WC
                                                            end
                                                            mem64[t1 + 16] = a2 // vmo_flags
                                                            goto .rel_ok
                                                        end
                                                    end
                                                end
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end
                when devt.DEV_OP_PCI_IRQ_ACK then
                    // Unmask level-triggered INTx/SPI after userspace cleared device ISR -> (irq_count, OK)
                    t0:32 = mem32[t1 + lt.DevRec.backend]
                    invoke pci_raw_slot
                    a3 := t0
                    t1:32 = mem32[a3 + PciRawRec.irq_masked]
                    if t1:32 ~= 0 then
                        t1 = 0
                        mem32[a3 + PciRawRec.irq_masked] = t1:32
                        t1:32 = mem32[a3 + PciRawRec.irq_is_level]
                        if t1:32 ~= 0 then
                            t1 = DEV_IS_ARM64
                            if t1 ~= 0 then
                                a0:32 = mem32[a3 + PciRawRec.irq_vec]
                                a1 = 0
                                invoke irq.irq_mask_spi
                            else
                                a0:32 = mem32[a3 + PciRawRec.bdf]
                                a1 = 0x04
                                invoke pci_cfg_read32
                                a2 := r0
                                movi @t0, 0xfffffbff
                                a2 &= t0
                                a0:32 = mem32[a3 + PciRawRec.bdf]
                                a1 = 0x04
                                invoke pci_cfg_write32
                            end
                        end
                    end
                    t0:32 = mem32[a3 + PciRawRec.irq_count]
                    mem64[stack + frame.res_v] = t0
                    goto .rel_ok
                when devt.DEV_OP_DMABUF_IOVA then
                    // frame.aux_s = dmabuf_idx, ca1 = page_index -> (iova_pa, OK)
                    t0 = mem64[stack + frame.aux_s]
                    if t0 == 0 then
                        t1 = err.ERR_BAD_HANDLE
                        mem64[stack + frame.res_e] = t1
                    elseif t0 >=u MAX_DMABUFS then
                        t1 = err.ERR_BAD_HANDLE
                        mem64[stack + frame.res_e] = t1
                    else
                        invoke dmabuf_slot
                        a3 := t0                        // DmaBufRec*
                        a0:32 = mem32[a3 + DmaBufRec.in_use]
                        if a0:32 == 0 then
                            t1 = err.ERR_BAD_HANDLE
                            mem64[stack + frame.res_e] = t1
                        else
                            a0:32 = mem32[a3 + DmaBufRec.quarantined]
                            if a0:32 ~= 0 then
                                t1 = err.ERR_DEVICE_LOST
                                mem64[stack + frame.res_e] = t1
                            else
                                a0:32 = mem32[a3 + DmaBufRec.pinned]
                                if a0:32 == 0 then
                                    t1 = err.ERR_INVAL
                                    mem64[stack + frame.res_e] = t1
                                else
                                    // Verify DmaBuf is bound to THIS DEV_KIND_PCI_RAW device!
                                    t0 := sidx
                                    invoke session_slot
                                    a0:32 = mem32[t0 + DevSession.dev_idx]
                                    a1:32 = mem32[a3 + DmaBufRec.dev_idx]
                                    if a0:32 ~= a1:32 then
                                        t1 = err.ERR_ACCESS
                                        mem64[stack + frame.res_e] = t1
                                    else
                                        a0:32 = mem32[a3 + DmaBufRec.num_pages]
                                        if ca1 >=u a0 then
                                            t1 = err.ERR_RANGE
                                            mem64[stack + frame.res_e] = t1
                                        else
                                            // Return hardware IOMMU non-identity IOVA when mapped; else identity host PA
                                            a2 = mem64[a3 + DmaBufRec.iova_base]
                                            if a2 ~= 0 then
                                                a0 = ca1
                                                a0 <<= typ.PAGE_SHIFT
                                                a2 += a0
                                            else
                                                a0 = mem64[a3 + DmaBufRec.start_page]
                                                a0 += ca1
                                                a1 = mem64[a3 + DmaBufRec.pages_pa_va]
                                                a2 = mem64[a1 + a0 * 8]
                                            end
                                            mem64[stack + frame.res_v] = a2
                                            goto .rel_ok
                                        end
                                    end
                                end
                            end
                        end
                    end
                when devt.DEV_OP_PCI_CLAIM_RAW then
                    // Detach kernel driver on BDF, quiesce/reset hardware, route IRQ & claim exclusive raw ownership!
                    t0:32 = mem32[t1 + lt.DevRec.backend]
                    invoke pci_raw_slot
                    a0 := t0
                    t0 := sidx
                    invoke session_slot
                    a1:32 = mem32[t0 + DevSession.dev_idx]
                    a2 := sidx
                    invoke pci_raw_claim_locked
                    mem64[stack + frame.res_v] = r0
                    mem64[stack + frame.res_e] = r1
                when devt.DEV_OP_TELEM_SYSTEM then
                    // ca0 = user_buf_va, ca1 = cap >= SysTelemetry.SIZE (168)
                    if ca0 == 0 then
                        t0 = err.ERR_INVAL
                        mem64[stack + frame.res_e] = t0
                        goto .rel
                    end
                    movi @t0, devt.SysTelemetry.SIZE
                    if ca1 <u t0 then
                        t0 = err.ERR_INVAL
                        mem64[stack + frame.res_e] = t0
                        goto .rel
                    end
                    // Snapshot blk/net counters under dev_lock into frame.tmp[512..567] (disjoint from SysTelemetry 0..167!)
                    addr_stack @a0, frame.tmp
                    a0 += 512
                    addr @t0, telem_blk_read_bytes
                    t1 = mem64[t0]
                    mem64[a0 + 0] = t1
                    addr @t0, telem_blk_write_bytes
                    t1 = mem64[t0]
                    mem64[a0 + 8] = t1
                    addr @t0, telem_blk_ops
                    t1 = mem64[t0]
                    mem64[a0 + 16] = t1
                    addr @t0, telem_net_rx_bytes
                    t1 = mem64[t0]
                    mem64[a0 + 24] = t1
                    addr @t0, telem_net_tx_bytes
                    t1 = mem64[t0]
                    mem64[a0 + 32] = t1
                    addr @t0, telem_net_rx_pkts
                    t1 = mem64[t0]
                    mem64[a0 + 40] = t1
                    addr @t0, telem_net_tx_pkts
                    t1 = mem64[t0]
                    mem64[a0 + 48] = t1
                    movi @t0, devt.SysTelemetry.SIZE
                    mem64[stack + frame.res_v] = t0
                    goto .rel_ok
                when devt.DEV_OP_TELEM_PROCS then
                    // ca0 = user_buf_va, ca1 = max_procs (1..TELEM_MAX_PROCS)
                    if ca0 == 0 then
                        t0 = err.ERR_INVAL
                        mem64[stack + frame.res_e] = t0
                        goto .rel
                    end
                    if ca1 == 0 then
                        t0 = err.ERR_INVAL
                        mem64[stack + frame.res_e] = t0
                        goto .rel
                    end
                    if ca1 >u devt.TELEM_MAX_PROCS then
                        ca1 = devt.TELEM_MAX_PROCS
                    end
                    goto .rel_ok
                when devt.DEV_OP_TELEM_CPUS then
                    // ca0 = user_buf_va, ca1 = max_cpus (clamped to 128 so max_cpus * 32 <= 4096)
                    if ca0 == 0 then
                        t0 = err.ERR_INVAL
                        mem64[stack + frame.res_e] = t0
                        goto .rel
                    end
                    if ca1 == 0 then
                        t0 = err.ERR_INVAL
                        mem64[stack + frame.res_e] = t0
                        goto .rel
                    end
                    if ca1 >u 128 then
                        ca1 = 128
                    end
                    goto .rel_ok
                end
                goto .rel

            .rel_ok:
                t0 = err.OK
                mem64[stack + frame.res_e] = t0
            .rel:
                a0 := saved
                invoke dev_lock_release

                r1 = mem64[stack + frame.res_e]
                if op == devt.DEV_OP_PRESENT_IMPORT_BACKING then
                    t0 = err.ERR_EXISTS
                    if r1 == t0 then
                        a0 = mem64[stack + frame.aux_s]
                        invoke core.core_vmo_ref_dec
                        r1 = err.OK
                        mem64[stack + frame.res_e] = r1
                    elseif r1 ~= err.OK then
                        a0 = mem64[stack + frame.aux_s]
                        invoke core.core_vmo_ref_dec
                        r0 = 0
                        r1 = mem64[stack + frame.res_e]
                        goto .done
                    end
                end
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                match op
                when devt.DEV_OP_PCI_MAP_BAR, devt.DEV_OP_PCI_MAP_BAR_RANGE then
                    invoke core.core_cur_proc_job_idx
                    a0 := r0
                    addr_stack @t0, frame.tmp
                    a1 = mem64[t0 + 0]
                    a2 = mem64[t0 + 8]
                    a3 = mem64[t0 + 16]
                    invoke core.core_grant_mmio_vmo
                    if r1 ~= err.OK then
                        r0 = 0
                        goto .done
                    end
                    mem64[stack + frame.res_v] = r0
                when devt.DEV_OP_RNG_READ then
                    a0 := ca0
                    addr_stack @a1, frame.tmp
                    a2 := ca1
                    invoke uacc.copy_to_user
                    if r0 ~= err.OK then
                        goto .copy_err
                    end
                when devt.DEV_OP_DISPLAY_EDID then
                    a2 = mem64[stack + frame.res_v]
                    if a2 ~= 0 then
                        a0 := ca0
                        addr_stack @a1, frame.tmp
                        invoke uacc.copy_to_user
                        if r0 ~= err.OK then
                            goto .copy_err
                        end
                    end
                when devt.DEV_OP_INPUT_SNAPSHOT then
                    t0 = mem64[stack + frame.dr_s]
                    if t0 ~= 0 then
                        // DEV_OP_PRESENT_RELEASE_BACKING: drop backing VMO ref strictly outside dev_lock!
                        a0 = mem64[stack + frame.aux_s]
                        invoke core.core_vmo_ref_dec
                    else
                        a0 := ca0
                        addr_stack @a1, frame.tmp
                        a2 = devt.InputOverflowSnapshot.SIZE
                        invoke uacc.copy_to_user
                        if r0 ~= err.OK then
                            goto .copy_err
                        end
                        // Post-copyout ack: clear in_paused/in_ovf_pending ONLY after user buffer received snapshot!
                        t0 = mem64[stack + frame.res_v]
                        if ca1 == t0 then
                            if t0 ~= 0 then
                                invoke dev_lock_take
                                saved := r0
                                addr @t0, input_drv_ptr
                                t0 = mem64[t0]
                                if t0 ~= 0 then
                                    a0 := ca1
                                    t0 = mem64[t0 + lt.InputTable.ack_snapshot_locked]
                                    invoke_ind @t0 // advise:contract lt.cb_in_ack_fn
                                end
                                a0 := saved
                                invoke dev_lock_release
                            end
                        end
                    end
                when devt.DEV_OP_INPUT_READ then
                    a2 = mem64[stack + frame.res_v]
                    if a2 ~= 0 then
                        t0 = devt.InputEvent.SIZE
                        a2 *= t0
                        a0 := ca0
                        addr_stack @a1, frame.tmp
                        invoke uacc.copy_to_user
                        if r0 ~= err.OK then
                            goto .copy_err
                        end
                        // Advance tail ONLY after copy_to_user succeeded (zero lost events on EFAULT!)
                        invoke dev_lock_take
                        saved := r0
                        addr @t0, input_drv_ptr
                        t0 = mem64[t0]
                        if t0 ~= 0 then
                            a0 = mem64[stack + frame.res_v]
                            t0 = mem64[t0 + lt.InputTable.advance_tail_locked]
                            invoke_ind @t0 // advise:contract lt.cb_in_adv_fn
                        end
                        a0 := saved
                        invoke dev_lock_release
                    end
                when devt.DEV_OP_TELEM_SYSTEM then
                    // dev_lock is released -> safe to take core_lock(1) inside core_fill_sys_telemetry!
                    addr_stack @a0, frame.tmp
                    invoke core.core_fill_sys_telemetry
                    if r0 ~= err.OK then
                        goto .copy_err
                    end
                    addr_stack @a0, frame.tmp
                    a1 := a0
                    a1 += 512
                    t0 = mem64[a1 + 0]
                    mem64[a0 + devt.SysTelemetry.blk_read_bytes] = t0
                    t0 = mem64[a1 + 8]
                    mem64[a0 + devt.SysTelemetry.blk_write_bytes] = t0
                    t0 = mem64[a1 + 16]
                    mem64[a0 + devt.SysTelemetry.blk_ops] = t0
                    t0 = mem64[a1 + 24]
                    mem64[a0 + devt.SysTelemetry.net_rx_bytes] = t0
                    t0 = mem64[a1 + 32]
                    mem64[a0 + devt.SysTelemetry.net_tx_bytes] = t0
                    t0 = mem64[a1 + 40]
                    mem64[a0 + devt.SysTelemetry.net_rx_pkts] = t0
                    t0 = mem64[a1 + 48]
                    mem64[a0 + devt.SysTelemetry.net_tx_pkts] = t0
                    a1 := a0
                    a0 := ca0
                    movi @a2, devt.SysTelemetry.SIZE
                    invoke uacc.copy_to_user
                    if r0 ~= err.OK then
                        goto .copy_err
                    end
                when devt.DEV_OP_TELEM_PROCS then
                    // Allocate private 8 KiB (order-1) staging buffer so concurrent readers never race and
                    // no spinlock is ever held across uacc.copy_to_user! (64 * 88 B = 5632 B <= 8192 B)
                    a0 = 1
                    a1 = 0
                    invoke pmm.pmm_alloc_order
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .copy_err
                    end
                    mem64[stack + frame.aux_s] = r0
                    movi @t0, typ.RUBY_HHDM_BASE
                    a0 := r0
                    a0 += t0
                    a1 := ca1
                    invoke core.core_fill_proc_telemetry
                    mem64[stack + frame.res_v] = r0
                    saved = err.OK
                    if r0 ~= 0 then
                        a2 := r0
                        movi @t0, devt.ProcTelemetry.SIZE
                        a2 *= t0
                        a1 = mem64[stack + frame.aux_s]
                        movi @t0, typ.RUBY_HHDM_BASE
                        a1 += t0
                        a0 := ca0
                        invoke uacc.copy_to_user
                        saved := r0
                    end
                    a0 = mem64[stack + frame.aux_s]
                    a1 = 1
                    invoke pmm.pmm_free_order
                    if saved ~= err.OK then
                        r0 := saved
                        goto .copy_err
                    end
                when devt.DEV_OP_TELEM_CPUS then
                    // Allocate private 4 KiB (order-0) staging page (up to 128 CPUs * 32 B = 4096 B);
                    // zero kernel stack bloat and NO spinlock held across core_fill_cpu_telemetry or copy_to_user!
                    a0 = 0
                    a1 = 0
                    invoke pmm.pmm_alloc_order
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .copy_err
                    end
                    mem64[stack + frame.aux_s] = r0
                    movi @t0, typ.RUBY_HHDM_BASE
                    a0 := r0
                    a0 += t0
                    a1 := ca1
                    invoke core.core_fill_cpu_telemetry
                    mem64[stack + frame.res_v] = r0
                    saved = err.OK
                    if r0 ~= 0 then
                        a2 := r0
                        a2 <<= 5                        // * CpuTelemetry.SIZE (32)
                        a1 = mem64[stack + frame.aux_s]
                        movi @t0, typ.RUBY_HHDM_BASE
                        a1 += t0
                        a0 := ca0
                        invoke uacc.copy_to_user
                        saved := r0
                    end
                    a0 = mem64[stack + frame.aux_s]
                    a1 = 0
                    invoke pmm.pmm_free_order
                    if saved ~= err.OK then
                        r0 := saved
                        goto .copy_err
                    end
                end
                r0 = mem64[stack + frame.res_v]
                r1 = err.OK
                goto .done
            .copy_err:
                r1 := r0
                r0 = 0
            .done:
            end
            ret
        end

    // dev_lease_op_common(arg0=dev_h, arg1=is_revoke, cpu) -> (ret0=new_epoch, ret1=err)
    align 4
    contract dev_lease_op_common
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    dev_lease_op_common:
        do
            let in_dh @ abi.arg0, in_rev @ abi.arg1
            let sidx @ abi.s0, saved @ abi.s1, ep @ abi.s2, res @ abi.s3, rev @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                rev = in_rev
                a0 := in_dh
                a1 = typ.OBJ_DEVICE
                a2 = typ.RIGHT_CONTROL
                invoke core.core_handle_resolve_cur
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                sidx := r0

                invoke dev_lock_take
                saved := r0
                ep = 0

                if rev == 0 then
                    a0 := sidx
                    invoke dev_resolve_session_locked
                    res := r1
                    if r1 == err.OK then
                        ep = mem64[r0 + lt.DevRec.lease_epoch]
                        ep += 1
                        mem64[r0 + lt.DevRec.lease_epoch] = ep
                        t0 := sidx
                        invoke session_slot
                        t1 = 1
                        mem32[t0 + DevSession.has_lease] = t1:32
                        mem64[t0 + DevSession.lease_epoch] = ep
                        t1:32 = mem32[r0 + lt.DevRec.kind]
                        if t1:32 == devt.DEV_KIND_INPUT then
                            addr @t1, in_lease_sidx
                            mem32[t1] = sidx:32
                        elseif t1:32 == devt.DEV_KIND_DISPLAY then
                            addr @t1, disp_lease_sidx
                            mem32[t1] = sidx:32
                        end
                    end
                else
                    t0 := sidx
                    invoke session_slot
                    t1:32 = mem32[t0 + DevSession.in_use]
                    if t1:32 == 0 then
                        res = err.ERR_BAD_HANDLE
                    else
                        t0:32 = mem32[t0 + DevSession.dev_idx]
                        invoke dev_slot
                        ep = mem64[t0 + lt.DevRec.lease_epoch]
                        ep += 1
                        mem64[t0 + lt.DevRec.lease_epoch] = ep
                        t1:32 = mem32[t0 + lt.DevRec.kind]
                        if t1:32 == devt.DEV_KIND_INPUT then
                            addr @t1, in_lease_sidx
                            t0 = 0
                            mem32[t1] = t0:32
                        elseif t1:32 == devt.DEV_KIND_DISPLAY then
                            addr @t1, disp_lease_sidx
                            t0 = 0
                            mem32[t1] = t0:32
                        end
                        res = err.OK
                    end
                end

                a0 := saved
                invoke dev_lock_release
                r0 := ep
                r1 := res
            .done:
            end
            ret
        end

    // dev_sys_lease_acquire(arg0=dev_h, arg1=flags, cpu) -> (ret0=epoch, ret1=err)
    align 4
    contract dev_sys_lease_acquire
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 288
        stack_net 0
    end
    dev_sys_lease_acquire:
        do
            let a1 @ abi.arg1
            frame save abi.lr, align 16
                a1 = 0
                invoke dev_lease_op_common
            end
            ret
        end

    // dev_sys_lease_revoke(arg0=dev_h, arg1=flags, cpu) -> (ret0=new_epoch, ret1=err)
    align 4
    contract dev_sys_lease_revoke
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 288
        stack_net 0
    end
    dev_sys_lease_revoke:
        do
            let a1 @ abi.arg1
            frame save abi.lr, align 16
                a1 = 1
                invoke dev_lease_op_common
            end
            ret
        end

    // ---- SYS_PORT_SUBMIT_BATCH (0x33) — Mediated Async I/O Batch Submission ----
    // dev_sys_port_submit_batch(arg0=port_h, arg1=entries_va, arg2=count, arg3=flags, cpu) -> (ret0=accepted, ret1=err)
    align 4
    contract dev_sys_port_submit_batch
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 1760
        stack_net 0
    end
    dev_sys_port_submit_batch:
        do
            let in_ph @ abi.arg0, in_va @ abi.arg1, in_cnt @ abi.arg2, in_flg @ abi.arg3
            let pt_i @ abi.s0, uva @ abi.s1, cnt @ abi.s2, acc @ abi.s3, sidx @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if in_flg ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if in_cnt >u 16 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ent: u8[64], sq_info: u64[3], bat: u8[512], dma_i: u64, rid_s: u64, saved: u64, io_e: u64, rmode: u64, f_tgt: u64, f_buf: u64, bn: u64, sbase: u64, dr_s: u64), align 16
                uva = in_va
                cnt = in_cnt
                acc = 0
                t0 = 0
                mem64[stack + frame.rmode] = t0

                a0 := in_ph
                a1 = typ.OBJ_PORT
                a2 = typ.RIGHT_WRITE
                invoke core.core_handle_resolve_cur
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                pt_i := r0

                // Mapped SQ Ring Doorbell Mode (Spec 05 §5.2): entries_va == 0 && count == 0!
                if cnt == 0 then
                    if uva ~= 0 then
                        r0 = 0
                        r1 = err.OK
                        goto .done
                    end
                    a0 := pt_i
                    addr_stack @a1, frame.sq_info
                    invoke core.core_port_sq_begin
                    if r1 ~= err.OK then
                        r0 = 0
                        goto .done
                    end
                    if r0 == 0 then
                        r0 = 0
                        r1 = err.OK
                        goto .done
                    end
                    cnt := r0
                    t0 = 1
                    mem64[stack + frame.rmode] = t0
                end

                while acc <u cnt do
                    // Fast batched VirtIO-Blk READ path in SQ Ring Doorbell Mode (up to 16 ops per 1 MMIO kick!)
                    t0 = mem64[stack + frame.rmode]
                    if t0 ~= 0 then
                        a0 = cnt
                        a0 -= acc
                        if a0 >=u 2 then
                            if a0 >u 16 then
                                a0 = 16
                            end
                            mem64[stack + frame.bn] = a0
                            // Snapshot up to 16 consecutive single-page IO_OP_READs targeting same Device & DmaBuf!
                            sidx = 0
                            while sidx <u a0 do
                                // Compute slot VA = sq_page0_va + 128 + (((sq_tail + acc + sidx) & sq_mask) << 6)
                                addr_stack @t0, frame.sq_info
                                a1 = mem64[t0 + 8]      // sq_tail
                                a1 += acc
                                a1 += sidx
                                a2 = mem64[t0 + 16]     // sq_mask
                                a1 &= a2
                                a1 <<= 6
                                a1 += ipc.PortRingHeader.SIZE
                                a2 = mem64[t0 + 0]      // sq_page0_va
                                a1 += a2
                                // Snapshot 64B entry into frame.ent (TOCTOU-safe!)
                                addr_stack @a0, frame.ent
                                a2 = 64
                                invoke smem.copy
                                addr_stack @a3, frame.ent
                                t0 = mem16[a3 + ipc.IoSubmitEntry.opcode]
                                if t0 ~= ipc.IO_OP_READ then
                                    break
                                end
                                t0 = mem16[a3 + ipc.IoSubmitEntry.flags]
                                if t0 ~= 0 then
                                    break
                                end
                                t0 = mem64[a3 + ipc.IoSubmitEntry.len]
                                if t0 == 0 then
                                    break
                                end
                                movi @a4, typ.PAGE_SIZE
                                if t0 >u a4 then
                                    break
                                end
                                t1 = mem64[a3 + ipc.IoSubmitEntry.target_off]
                                t1 |= t0
                                t1 &= 511
                                if t1 ~= 0 then
                                    break
                                end
                                a5 = mem64[a3 + ipc.IoSubmitEntry.buf_off]
                                // Require buf_off < (1 << 48) and no buf_off + len wraparound before packing (len<<48)|buf_off!
                                t1 = a5
                                t1 >>= 48
                                if t1 ~= 0 then
                                    break
                                end
                                t1 = a5
                                t1 += t0
                                if t1 <u a5 then
                                    break
                                end
                                t1 = a5
                                t1 &= typ.PAGE_OFFSET_MASK
                                t1 += t0
                                if t1 >u a4 then
                                    break
                                end
                                if sidx == 0 then
                                    t1 = mem64[a3 + ipc.IoSubmitEntry.target]
                                    mem64[stack + frame.f_tgt] = t1
                                    t1 = mem64[a3 + ipc.IoSubmitEntry.buf_handle]
                                    mem64[stack + frame.f_buf] = t1
                                else
                                    t1 = mem64[a3 + ipc.IoSubmitEntry.target]
                                    a4 = mem64[stack + frame.f_tgt]
                                    if t1 ~= a4 then
                                        break
                                    end
                                    t1 = mem64[a3 + ipc.IoSubmitEntry.buf_handle]
                                    a4 = mem64[stack + frame.f_buf]
                                    if t1 ~= a4 then
                                        break
                                    end
                                end
                                // Pack into 32B frame.bat[sidx]
                                addr_stack @a4, frame.bat
                                a5 = sidx
                                a5 <<= 5
                                a4 += a5
                                t1 = mem64[a3 + ipc.IoSubmitEntry.user_key]
                                mem64[a4 + 0x00] = t1
                                t1 = mem64[a3 + ipc.IoSubmitEntry.req_id]
                                mem64[a4 + 0x08] = t1
                                t1 = mem64[a3 + ipc.IoSubmitEntry.target_off]
                                mem64[a4 + 0x10] = t1
                                t1 = t0                 // len (<= 4096)
                                t1 <<= 48
                                a5 = mem64[a3 + ipc.IoSubmitEntry.buf_off]
                                t1 |= a5
                                mem64[a4 + 0x18] = t1
                                sidx += 1
                                a0 = mem64[stack + frame.bn]
                            end
                            if sidx >=u 2 then
                                mem64[stack + frame.bn] = sidx
                                // Resolve Device & DmaBuf handles ONCE for entire batch!
                                a0 = mem64[stack + frame.f_tgt]
                                a1 = typ.OBJ_DEVICE
                                a2 = typ.RIGHT_READ
                                invoke core.core_handle_resolve_cur
                                if r1 ~= err.OK then
                                    goto .single_ent
                                end
                                sidx := r0
                                a0 = mem64[stack + frame.f_buf]
                                a1 = typ.OBJ_DMABUF
                                a2 = 0
                                invoke core.core_handle_resolve_cur
                                if r1 ~= err.OK then
                                    goto .single_ent
                                end
                                mem64[stack + frame.dma_i] = r0
                                // Reserve bn CQ credits upfront!
                                a0 := pt_i
                                a1 = mem64[stack + frame.bn]
                                a2 = 1
                                invoke core.core_port_reserve_credits
                                if r1 ~= err.OK then
                                    goto .single_ent
                                end
                                // Execute batched VirtIO-Blk Q0 kick under dev_lock(2)!
                                invoke dev_lock_take
                                mem64[stack + frame.saved] = r0

                                a0 := sidx
                                invoke dev_resolve_session_locked
                                if r1 ~= err.OK then
                                    t1 := r1
                                    addr_stack @a3, frame.bat
                                    a1 = 0
                                    a2 = mem64[stack + frame.bn]
                                    while a1 <u a2 do
                                        mem64[a3 + 0x18] = t1
                                        a3 += 32
                                        a1 += 1
                                    end
                                else
                                    a0 := r0
                                    t0 := sidx
                                    invoke session_slot
                                    a4 = mem64[t0 + DevSession.scope_base_bytes]
                                    a5 = mem64[t0 + DevSession.scope_len_bytes]
                                    addr_stack @a1, frame.bat
                                    a2 = mem64[stack + frame.bn]
                                    a3 = mem64[stack + frame.dma_i]
                                    t0:32 = mem32[a0 + lt.DevRec.backend]
                                    if t0:32 == BLK_BACKEND_NVME then
                                        invoke nvme_blk_read_batch_locked
                                    else
                                        invoke virtio_blk_read_batch_locked
                                    end
                                end

                                a0 = mem64[stack + frame.saved]
                                invoke dev_lock_release

                                // Post all bn completions directly into mapped CQ ring!
                                sidx = 0
                                a5 = mem64[stack + frame.bn]
                                while sidx <u a5 do
                                    addr_stack @t0, frame.bat
                                    a2 = sidx
                                    a2 <<= 5
                                    t0 += a2
                                    a0 := pt_i
                                    a1 = mem64[t0 + 0x00]
                                    a2 = mem64[t0 + 0x08]
                                    a3 = mem64[t0 + 0x18]
                                    a4 = 0
                                    if a3 == err.OK then
                                        a4 = mem64[t0 + 0x10]
                                    end
                                    a5 = ipc.PORT_EV_COMPLETE
                                    invoke port_post_completion_ev
                                    sidx += 1
                                    a5 = mem64[stack + frame.bn]
                                end
                                a4 = mem64[stack + frame.bn]
                                acc += a4
                                goto .batch_loop_tail
                            end
                        end
                    end

                .single_ent:
                    // 1. Snapshot 64B IoSubmitEntry from SQ ring page (ring_mode) or user VA (syscall batch)
                    t0 = mem64[stack + frame.rmode]
                    if t0 ~= 0 then
                        addr_stack @t0, frame.sq_info
                        a1 = mem64[t0 + 8]              // sq_tail
                        a1 += acc
                        a2 = mem64[t0 + 16]             // sq_mask
                        a1 &= a2
                        a1 <<= 6
                        a1 += ipc.PortRingHeader.SIZE
                        a2 = mem64[t0 + 0]              // sq_page0_va
                        a1 += a2
                        addr_stack @a0, frame.ent
                        a2 = 64
                        invoke smem.copy
                    else
                        addr_stack @a0, frame.ent
                        a1 = acc
                        a1 <<= 6
                        a1 += uva
                        a2 = ipc.IoSubmitEntry.SIZE
                        invoke uacc.copy_from_user
                        if r0 ~= err.OK then
                            goto .batch_err
                        end
                    end

                    // 2. Resolve target Device handle
                    addr_stack @t0, frame.ent
                    a0 = mem64[t0 + ipc.IoSubmitEntry.target]
                    a1 = typ.OBJ_DEVICE
                    a2 = 0
                    t1 = mem16[t0 + ipc.IoSubmitEntry.opcode]
                    match t1
                    when ipc.IO_OP_READ, ipc.IO_OP_NET_RX then
                        a2 = typ.RIGHT_READ
                    when ipc.IO_OP_WRITE, ipc.IO_OP_DISCARD, ipc.IO_OP_PRESENT, ipc.IO_OP_NET_TX then
                        a2 = typ.RIGHT_WRITE
                    when ipc.IO_OP_FLUSH then
                        movi @a2, typ.RIGHT_FLUSH
                    else
                        r0 = err.ERR_UNSUPPORTED
                        goto .batch_err
                    end
                    invoke core.core_handle_resolve_cur
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .batch_err
                    end
                    sidx := r0

                    // Fast route for IO_OP_PRESENT / IO_OP_NET_TX / IO_OP_NET_RX!
                    addr_stack @t0, frame.ent
                    t1 = mem16[t0 + ipc.IoSubmitEntry.opcode]
                    match t1
                    when ipc.IO_OP_PRESENT then
                        addr @t0, disp_drv_ptr
                        t0 = mem64[t0]
                        if t0 == 0 then
                            r0 = err.ERR_UNSUPPORTED
                            goto .batch_err
                        end
                        a0 := pt_i
                        a1 := sidx
                        addr_stack @a2, frame.ent
                        t0 = mem64[t0 + lt.DisplayTable.submit_present]
                        invoke_ind @t0 // advise:contract lt.cb_disp_present_fn
                        if r0 ~= err.OK then
                            goto .batch_err
                        end
                        goto .next_ent
                    when ipc.IO_OP_NET_TX, ipc.IO_OP_NET_RX then
                        a0 := pt_i
                        a1 := sidx
                        addr_stack @a2, frame.ent
                        invoke net_submit_op
                        if r0 ~= err.OK then
                            goto .batch_err
                        end
                        goto .next_ent
                    end

                    // 3. Resolve DmaBuf handle if READ or WRITE
                    a0 = 0
                    mem64[stack + frame.dma_i] = a0
                    match t1
                    when ipc.IO_OP_READ, ipc.IO_OP_WRITE then
                        a0 = mem64[t0 + ipc.IoSubmitEntry.buf_handle]
                        a1 = typ.OBJ_DMABUF
                        a2 = 0
                        invoke core.core_handle_resolve_cur
                        if r1 ~= err.OK then
                            r0 := r1
                            goto .batch_err
                        end
                        mem64[stack + frame.dma_i] = r0
                    end

                    // 4. Reserve 1 CQ credit upfront on Port (ERR_AGAIN if full!)
                    addr_stack @t0, frame.ent
                    a0 := pt_i
                    a1 = 1
                    a2 = mem64[t0 + ipc.IoSubmitEntry.req_id]
                    invoke core.core_port_reserve_credits
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .batch_err
                    end
                    mem64[stack + frame.rid_s] = r0

                    // 5. Execute mediated BlockVolume I/O under dev_lock!
                    invoke dev_lock_take
                    mem64[stack + frame.saved] = r0

                    a0 := sidx
                    invoke dev_resolve_session_locked
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .post_ev_r0
                    end
                    mem64[stack + frame.dr_s] = r0      // DevRec*
                    t1:32 = mem32[r0 + lt.DevRec.kind]
                    if t1:32 ~= devt.DEV_KIND_BLK then
                        r0 = err.ERR_UNSUPPORTED
                        goto .post_ev_r0
                    end

                    // Capture session LBA scope [scope_base_bytes, scope_base_bytes + eff_cap)
                    t0 := sidx
                    invoke session_slot
                    a1 = mem64[t0 + DevSession.scope_base_bytes]
                    mem64[stack + frame.sbase] = a1
                    a3 = mem64[t0 + DevSession.scope_len_bytes]
                    if a3 == 0 then
                        a3 = mem64[r0 + lt.DevRec.cap_bytes]
                    end

                    addr_stack @t0, frame.ent
                    t1 = mem16[t0 + ipc.IoSubmitEntry.opcode]
                    if t1 == ipc.IO_OP_FLUSH then
                        a0 = mem64[stack + frame.dr_s]
                        t0:32 = mem32[a0 + lt.DevRec.backend]
                        if t0:32 == BLK_BACKEND_NVME then
                            addr @t0, hw_drivers_ptr
                            t0 = mem64[t0]
                            if t0 == 0 then
                                r0 = err.ERR_UNSUPPORTED
                            else
                                t0 = mem64[t0 + lt.HwDriversTable.nvme_flush]
                                if t0 == 0 then
                                    r0 = err.ERR_UNSUPPORTED
                                else
                                    invoke_ind @t0 // advise:contract lt.cb_hw_nvme_flush_fn
                                end
                            end
                        else
                            a1 = VIRTIO_BLK_T_FLUSH
                            a2 = 0
                            a3 = 0
                            a4 = 0
                            a5 = 0
                            invoke virtio_blk_rw_locked
                        end
                    else
                        // Validate sector alignment (512B), non-zero len, and scoped volume bounds!
                        a2 = mem64[t0 + ipc.IoSubmitEntry.target_off]
                        a5 = mem64[t0 + ipc.IoSubmitEntry.len]
                        a1 = a2
                        a1 |= a5
                        a1 &= 511
                        if a1 ~= 0 then
                            goto .post_ev_inval
                        end
                        if a5 == 0 then
                            goto .post_ev_inval
                        end
                        if a2 >u a3 then
                            goto .post_ev_range
                        end
                        a3 -= a2
                        if a5 >u a3 then
                            goto .post_ev_range
                        end

                        // Handle IO_OP_DISCARD BEFORE the DmaBuf branch (never touches dmabuf_slot!)
                        if t1 == ipc.IO_OP_DISCARD then
                            a3 = mem64[t0 + ipc.IoSubmitEntry.buf_handle]
                            if a3 ~= 0 then
                                goto .post_ev_inval
                            end
                            a0 = mem64[stack + frame.dr_s]
                            a1 = mem64[stack + frame.sbase]
                            a1 += a2                    // physical byte offset = target_off + scope_base
                            a1 >>= 9                    // start 512B sector LBA
                            a2 := a5
                            a2 >>= 9                    // num_sectors
                            t0:32 = mem32[a0 + lt.DevRec.backend]
                            if t0:32 == BLK_BACKEND_NVME then
                                a0 := a1                // lba_512
                                a1 := a2                // nsectors_512
                                addr @t0, hw_drivers_ptr
                                t0 = mem64[t0]
                                if t0 == 0 then
                                    r0 = err.ERR_UNSUPPORTED
                                else
                                    t0 = mem64[t0 + lt.HwDriversTable.nvme_discard]
                                    if t0 == 0 then
                                        r0 = err.ERR_UNSUPPORTED
                                    else
                                        invoke_ind @t0 // advise:contract lt.cb_hw_nvme_discard_fn
                                    end
                                end
                            else
                                invoke virtio_blk_discard_locked
                            end
                            goto .post_ev_r0
                        end

                        a4 = mem64[t0 + ipc.IoSubmitEntry.buf_off]
                        t0 = mem64[stack + frame.dma_i]
                        invoke dmabuf_slot
                        a3 := t0
                        t0:32 = mem32[a3 + DmaBufRec.in_use]
                        if t0:32 ~= 1 then
                            r0 = err.ERR_BAD_HANDLE
                            goto .post_ev_r0
                        end
                        t0:32 = mem32[a3 + DmaBufRec.quarantined]
                        if t0:32 ~= 0 then
                            r0 = err.ERR_DEVICE_LOST
                            goto .post_ev_r0
                        end
                        // Enforce DmaBuf device binding: DmaBufRec.dev_idx == DevSession.dev_idx
                        t0 := sidx
                        invoke session_slot
                        t1:32 = mem32[t0 + DevSession.dev_idx]
                        t0:32 = mem32[a3 + DmaBufRec.dev_idx]
                        if t0:32 ~= t1:32 then
                            r0 = err.ERR_ACCESS
                            goto .post_ev_r0
                        end
                        r1 = mem64[a3 + DmaBufRec.len_bytes]
                        if a4 >u r1 then
                            goto .post_ev_range
                        end
                        r1 -= a4
                        if a5 >u r1 then
                            goto .post_ev_range
                        end
                        // Check DMA direction matches op (READ needs FROM_DEV, WRITE needs TO_DEV!)
                        addr_stack @t1, frame.ent
                        t1 = mem16[t1 + ipc.IoSubmitEntry.opcode]
                        t0:32 = mem32[a3 + DmaBufRec.dir]
                        if t1 == ipc.IO_OP_READ then
                            t0 &= devt.DMA_DIR_FROM_DEV
                            a1 = VIRTIO_BLK_T_IN
                        else
                            t0 &= devt.DMA_DIR_TO_DEV
                            a1 = VIRTIO_BLK_T_OUT
                        end
                        if t0 == 0 then
                            r0 = err.ERR_ACCESS
                            goto .post_ev_r0
                        end

                        a0 = mem64[stack + frame.dr_s]
                        t0:32 = mem32[a0 + lt.DevRec.backend]
                        if t0:32 == BLK_BACKEND_NVME then
                            // Dispatch to bare-metal NVMe: nvme_rw(is_write, lba_512, nsec_512, pages_pa_ptr, start_page, page_off)
                            a0 := a1                    // is_write (0=READ, 1=WRITE)
                            a2 := a5
                            a2 >>= 9                    // nsectors_512
                            t1 = mem64[a3 + DmaBufRec.start_page]
                            t0 = a4
                            t0 >>= typ.PAGE_SHIFT
                            t1 += t0                    // start_page
                            a5 = a4
                            a5 &= typ.PAGE_OFFSET_MASK  // page_off
                            a4 := t1                    // start_page
                            a3 = mem64[a3 + DmaBufRec.pages_pa_va]
                            addr_stack @t0, frame.ent
                            a1 = mem64[t0 + ipc.IoSubmitEntry.target_off]
                            t1 = mem64[stack + frame.sbase]
                            a1 += t1
                            a1 >>= 9                    // lba_512
                            addr @t0, hw_drivers_ptr
                            t0 = mem64[t0]
                            if t0 == 0 then
                                r0 = err.ERR_UNSUPPORTED
                            else
                                t0 = mem64[t0 + lt.HwDriversTable.nvme_rw]
                                if t0 == 0 then
                                    r0 = err.ERR_UNSUPPORTED
                                else
                                    invoke_ind @t0 // advise:contract lt.cb_hw_nvme_rw_fn
                                end
                            end
                        else
                            // Compute PA array pointer starting at start_page + (buf_off >> 12)
                            t1 = mem64[a3 + DmaBufRec.start_page]
                            t0 = a4
                            t0 >>= typ.PAGE_SHIFT
                            t1 += t0
                            t1 <<= 3
                            t0 = mem64[a3 + DmaBufRec.pages_pa_va]
                            a3 = t0
                            a3 += t1
                            a4 &= typ.PAGE_OFFSET_MASK
                            a0 = mem64[stack + frame.dr_s]
                            addr_stack @t0, frame.ent
                            a2 = mem64[t0 + ipc.IoSubmitEntry.target_off]
                            t1 = mem64[stack + frame.sbase]
                            a2 += t1                    // physical byte offset = target_off + scope_base
                            a2 >>= 9                    // byte offset -> 512B sector LBA
                            invoke virtio_blk_rw_locked
                        end

                        // If WRITE + BLOCK_F_FUA succeeded, follow with synchronous FLUSH!
                        if r0 == err.OK then
                            addr_stack @t0, frame.ent
                            a1 = mem64[t0 + ipc.IoSubmitEntry.len]
                            t1 = mem16[t0 + ipc.IoSubmitEntry.opcode]
                            addr @a2, telem_blk_ops
                            a3 = mem64[a2]
                            a3 += 1
                            mem64[a2] = a3
                            if t1 == ipc.IO_OP_READ then
                                addr @a2, telem_blk_read_bytes
                                a3 = mem64[a2]
                                a3 += a1
                                mem64[a2] = a3
                            else
                                addr @a2, telem_blk_write_bytes
                                a3 = mem64[a2]
                                a3 += a1
                                mem64[a2] = a3
                            end
                            if t1 == ipc.IO_OP_WRITE then
                                t1 = mem16[t0 + ipc.IoSubmitEntry.flags]
                                t1 &= devt.BLOCK_F_FUA
                                if t1 ~= 0 then
                                    a0 = mem64[stack + frame.dr_s]
                                    t0:32 = mem32[a0 + lt.DevRec.backend]
                                    if t0:32 == BLK_BACKEND_NVME then
                                        r0 = err.OK
                                        addr @t0, hw_drivers_ptr
                                        t0 = mem64[t0]
                                        if t0 ~= 0 then
                                            t0 = mem64[t0 + lt.HwDriversTable.nvme_flush]
                                            if t0 ~= 0 then
                                                invoke_ind @t0 // advise:contract lt.cb_hw_nvme_flush_fn
                                            end
                                        end
                                    else
                                        a1 = VIRTIO_BLK_T_FLUSH
                                        a2 = 0
                                        a3 = 0
                                        a4 = 0
                                        a5 = 0
                                        invoke virtio_blk_rw_locked
                                    end
                                end
                            end
                        end
                    end
                    goto .post_ev_r0

                .post_ev_inval:
                    r0 = err.ERR_INVAL
                    goto .post_ev_r0
                .post_ev_range:
                    r0 = err.ERR_RANGE
                .post_ev_r0:
                    mem64[stack + frame.io_e] = r0
                    a0 = mem64[stack + frame.saved]
                    invoke dev_lock_release

                    // Build 64B PORT_EV_COMPLETE and post into Port consuming our reserved credit!
                    addr_stack @t0, frame.ent
                    a0 := pt_i
                    a1 = mem64[t0 + ipc.IoSubmitEntry.user_key]
                    a2 = mem64[stack + frame.rid_s]
                    a3 = mem64[stack + frame.io_e]
                    a4 = 0
                    a5 = ipc.PORT_EV_COMPLETE
                    if a3 == err.OK then
                        a4 = mem64[t0 + ipc.IoSubmitEntry.len]
                        t1 = mem16[t0 + ipc.IoSubmitEntry.opcode]
                        if t1 == ipc.IO_OP_FLUSH then
                            a5 |= (devt.BLOCK_CQ_MEDIA << 16)
                        else
                            t1 = mem16[t0 + ipc.IoSubmitEntry.flags]
                            t1 &= devt.BLOCK_F_FUA
                            if t1 ~= 0 then
                                a5 |= (devt.BLOCK_CQ_MEDIA << 16)
                            end
                        end
                    end
                    invoke port_post_completion_ev
                .next_ent:
                    acc += 1
                .batch_loop_tail:
                end
                r0 := acc
                r1 = err.OK
                goto .sq_finish

            .batch_err:
                if acc ~= 0 then
                    r0 := acc
                    r1 = err.OK
                else
                    r1 := r0
                    r0 = 0
                end
            .sq_finish:
                t0 = mem64[stack + frame.rmode]
                if t0 ~= 0 then
                    mem64[stack + frame.io_e] = r1
                    mem64[stack + frame.rid_s] = r0
                    a0 := pt_i
                    addr_stack @t0, frame.sq_info
                    a1 = mem64[t0 + 8]                  // initial sq_tail
                    a1 += acc                           // ONLY advance by admitted acc!
                    invoke core.core_port_sq_end
                    r0 = mem64[stack + frame.rid_s]
                    r1 = mem64[stack + frame.io_e]
                end
            .done:
            end
            ret
        end

    // ---- Kernel-internal helper for B5 test inspection ----
    align 4
    contract dev_get_last_quarantined_pa
        inputs    none
        outputs   abi.ret0
        clobbers  abi.ret0
        stack_max 0
        stack_net 0
    end
    dev_get_last_quarantined_pa:
        do
            let r0 @ abi.ret0
            addr @r0, dev_last_quar_pa
            r0 = mem64[r0]
            ret
        end

    // ---- Wave 6: Capability-Probed Hardware Reset Ladder & Live Re-Init (Spec 17 §3.6) ----
    // virtio_reprogram_vq_locked(arg0=dr, arg1=q_idx) -> ret0=err
    // Reuses existing dr.vq[q_idx].pa (zero leaks!), zeroes ring memory, and re-programs VirtIO queue registers.
    align 4
    contract virtio_reprogram_vq_locked
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
        stack_max 112
        stack_net 0
    end
    virtio_reprogram_vq_locked:
        do
            let in_dr @ abi.arg0, in_q @ abi.arg1
            let dr @ abi.s0, qi @ abi.s1, cva @ abi.s2, vqs @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                dr = in_dr
                qi = in_q
                cva = mem64[dr + lt.DevRec.common_va]
                vqs = qi
                vqs <<= 5
                vqs += lt.DevRec.vq
                vqs += dr

                t0 = mem64[vqs + lt.VirtqState.pa]
                if t0 == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                // Zero existing 4 KiB ring page and clean cache to PoC before hardware re-attach
                a0 = mem64[vqs + lt.VirtqState.va]
                a1 = typ.PAGE_SIZE
                invoke smem.zero
                a0 = mem64[vqs + lt.VirtqState.va]
                a1 = typ.PAGE_SIZE
                a2 = 1                                  // FOR_DEV
                invoke mmio.dma_cache_sync

                // Select queue_select (+0x16), read max queue_size (+0x18), clamp to VIRTQ_SIZE
                a0 = cva
                a0 += 0x16
                a1 := qi
                invoke mmio.mmio_write16
                a0 = cva
                a0 += 0x18
                invoke mmio.mmio_read16
                if r0 == 0 then
                    r0 = err.ERR_DEVICE_LOST
                    goto .done
                end
                if r0 >u VIRTQ_SIZE then
                    r0 = VIRTQ_SIZE
                end
                mem32[vqs + lt.VirtqState.qsize] = r0:32
                a1 := r0
                a0 = cva
                a0 += 0x18
                invoke mmio.mmio_write16

                // Re-program queue_desc (+0x20), queue_driver (+0x28), queue_device (+0x30)
                t0 = mem64[vqs + lt.VirtqState.pa]
                a0 := cva
                a1 = 0x20
                a2 := t0
                invoke virtio_write_qaddr
                a0 := cva
                a1 = 0x28
                a2 = mem64[vqs + lt.VirtqState.pa]
                a2 += VIRTQ_AVAIL_OFF
                invoke virtio_write_qaddr
                a0 := cva
                a1 = 0x30
                a2 = mem64[vqs + lt.VirtqState.pa]
                a2 += VIRTQ_USED_OFF
                invoke virtio_write_qaddr

                // Read queue_notify_off (+0x1E), re-bind queue_msix_vector (+0x1A) if MSI-X active, enable queue (+0x1C)
                a0 = cva
                a0 += 0x1e
                invoke mmio.mmio_read16
                mem32[vqs + lt.VirtqState.notify] = r0:32
                t0:32 = mem32[dr + lt.DevRec.irq_mode]
                t0 &= 1
                if t0 ~= 0 then
                    a0 = cva
                    a0 += 0x1a
                    a1 = 0
                    invoke mmio.mmio_write16
                end
                a0 = cva
                a0 += 0x1c
                a1 = 1
                invoke mmio.mmio_write16

                t1 = 0
                mem32[vqs + lt.VirtqState.last_used] = t1:32
                mem32[vqs + lt.VirtqState.avail_idx] = t1:32
                r0 = err.OK
            .done:
            end
            ret
        end

    // virtio_reinit_locked(arg0=dr) -> ret0=err
    // Re-negotiates Modern VirtIO 1.x features, re-programs existing queues, and restores DRIVER_OK after reset.
    align 4
    contract virtio_reinit_locked
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
    virtio_reinit_locked:
        do
            let in_dr @ abi.arg0
            let dr @ abi.s0, cva @ abi.s1, dkind @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                dr = in_dr
                cva = mem64[dr + lt.DevRec.common_va]
                dkind:32 = mem32[dr + lt.DevRec.kind]
                if cva == 0 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end

                // 1. ACKNOWLEDGE | DRIVER
                a0 = cva
                a0 += 0x14
                a1 = VIRTIO_ST_ACK | VIRTIO_ST_DRIVER
                invoke mmio.mmio_write8

                // 2. Negotiate VIRTIO_F_VERSION_1 (word 1 bit 0) + kind-specific low features (word 0)
                a0 := cva
                a1 = 1
                invoke mmio.mmio_write32
                a0 = cva
                a0 += 0x04
                invoke mmio.mmio_read32
                t0 = r0
                t0 &= 1
                if t0 == 0 then
                    r0 = err.ERR_DEVICE_LOST
                    goto .done
                end
                t1 = r0
                t1 &= 3                                 // VERSION_1 | (ACCESS_PLATFORM if offered)
                a0 = cva
                a0 += 0x08
                a1 = 1
                invoke mmio.mmio_write32
                a0 = cva
                a0 += 0x0c
                a1 := t1
                invoke mmio.mmio_write32

                a0 := cva
                a1 = 0
                invoke mmio.mmio_write32
                a0 = cva
                a0 += 0x04
                invoke mmio.mmio_read32
                t0 = 0
                if dkind == devt.DEV_KIND_BLK then
                    t0 = r0
                    movi @t1, (1 << 9) | (1 << 13)
                    t0 &= t1
                elseif dkind == devt.DEV_KIND_NET then
                    t0 = r0
                    t0 &= (1 << 5)
                elseif dkind == devt.DEV_KIND_DISPLAY then
                    t0 = r0
                    t0 &= 2                             // VIRTIO_GPU_F_EDID (bit 1)
                end
                a0 = cva
                a0 += 0x08
                a1 = 0
                invoke mmio.mmio_write32
                a0 = cva
                a0 += 0x0c
                a1 := t0
                invoke mmio.mmio_write32

                // 3. Set FEATURES_OK & verify hardware retains bit 3
                a0 = cva
                a0 += 0x14
                a1 = VIRTIO_ST_ACK | VIRTIO_ST_DRIVER | VIRTIO_ST_FEATURES_OK
                invoke mmio.mmio_write8
                a0 = cva
                a0 += 0x14
                invoke mmio.mmio_read8
                r0 &= VIRTIO_ST_FEATURES_OK
                if r0 == 0 then
                    r0 = err.ERR_DEVICE_LOST
                    goto .done
                end

                // 4. Restore config_msix_vector (+0x10) = NO_VECTOR if MSI-X active
                t0:32 = mem32[dr + lt.DevRec.irq_mode]
                t0 &= 1
                if t0 ~= 0 then
                    a0 = cva
                    a0 += 0x10
                    movi @a1, 0xffff
                    invoke mmio.mmio_write16
                end

                // 5. Re-program Q0 (and Q1 for NET)
                a0 := dr
                a1 = 0
                invoke virtio_reprogram_vq_locked
                if r0 ~= err.OK then
                    goto .done
                end
                if dkind == devt.DEV_KIND_NET then
                    a0 := dr
                    a1 = 1
                    invoke virtio_reprogram_vq_locked
                    if r0 ~= err.OK then
                        goto .done
                    end
                end

                // 6. Kind-specific queue pre-fill / state reset before DRIVER_OK
                if dkind == devt.DEV_KIND_INPUT then
                    a0 = mem64[dr + lt.DevRec.vq + lt.VirtqState.va]
                    a2 = mem64[dr + lt.DevRec.scratch_pa]
                    a3 = 8
                    a4 = VIRTQ_DESC_F_WRITE
                    a5 = 0
                    a1 = 0
                    while a1 <u VIRTQ_SIZE do
                        invoke virtio_desc_set
                        t0 = a1
                        t0 <<= 1
                        t0 += VIRTQ_AVAIL_RING_OFF
                        mem16[a0 + t0] = a1
                        a2 += 8
                        a1 += 1
                    end
                    invoke mmio.wmb
                    t0 = VIRTQ_SIZE
                    mem16[a0 + VIRTQ_AVAIL_IDX_OFF] = t0
                    mem32[dr + lt.DevRec.vq + lt.VirtqState.avail_idx] = t0:32
                    t0 = 0
                    mem32[dr + lt.DevRec.vq + lt.VirtqState.last_used] = t0:32
                elseif dkind == devt.DEV_KIND_DISPLAY then
                    addr @t0, disp_drv_ptr
                    t0 = mem64[t0]
                    if t0 ~= 0 then
                        t0 = mem64[t0 + lt.DisplayTable.gpu_reset_state_locked]
                        invoke_ind @t0 // advise:contract lt.cb_disp_reset_fn
                    end
                end

                // 7. Set DRIVER_OK
                a0 = cva
                a0 += 0x14
                a1 = VIRTIO_ST_ACK | VIRTIO_ST_DRIVER | VIRTIO_ST_FEATURES_OK | VIRTIO_ST_DRIVER_OK
                invoke mmio.mmio_write8

                if dkind == devt.DEV_KIND_INPUT then
                    a0 := dr
                    a1 = 0
                    a2 = 0
                    invoke virtio_vq_commit_kick
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    // dev_quiesce_reset_locked(arg0=didx, arg1=inject_timeout, cpu) -> ret0=err
    // Caller holds dev_lock. Bumps lease_epoch, executes capability-probed reset ladder:
    //   (1) Device-native soft reset (VirtIO STATUS=0 poll <= 50ms)
    //   (2) PCIe FLR (DevCap.FLR_CAP -> poll DevSta.TransPending==0 -> DevCtl.InitFLR -> CRS poll <= 100ms)
    //   (3) PCI PM D3hot->D0 (!FLR && No_Soft_Reset==0 -> PMCSR 3->0 poll <= 100ms)
    //   (4) Timeout / failure -> permanently quarantine all bound DmaBuf PFNs (B5) & offline device (ERR_DEVICE_LOST)!
    align 4
    contract dev_quiesce_reset_locked
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 672
        stack_net 0
    end
    dev_quiesce_reset_locked:
        do
            let in_didx @ abi.arg0, in_inj @ abi.arg1
            let didx @ abi.s0, dr @ abi.s1, rcaps @ abi.s2, bdf @ abi.s3, cap_off @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(inj: u64, deadline: u64, saved_cmd: u64, bars: u32[6]), align 16
                didx = in_didx
                mem64[stack + frame.inj] = in_inj

                if didx == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                if didx >=u MAX_DEV_SLOTS then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                t0 := didx
                invoke dev_slot
                dr := t0
                t0:32 = mem32[dr + lt.DevRec.in_use]
                if t0:32 == 0 then
                    r0 = err.ERR_NOT_FOUND
                    goto .done
                end
                t0:32 = mem32[dr + lt.DevRec.offlined]
                if t0:32 ~= 0 then
                    r0 = err.ERR_DEVICE_LOST
                    goto .done
                end

                // Non-PCI / virtual devices lacking hardware reset fail closed -> defer to reboot (ERR_UNSUPPORTED)
                rcaps:32 = mem32[dr + lt.DevRec.reset_caps]
                if rcaps == 0 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end
                t0 = mem64[stack + frame.inj]
                if t0 == 0 then
                    // Live hardware re-init requires a kernel-managed VirtIO common_va OR DEV_KIND_PCI_RAW!
                    t1:32 = mem32[dr + lt.DevRec.kind]
                    if t1:32 ~= devt.DEV_KIND_PCI_RAW then
                        t1 = mem64[dr + lt.DevRec.common_va]
                        if t1 == 0 then
                            r0 = err.ERR_UNSUPPORTED
                            goto .done
                        end
                    end
                end

                // 1. Bump lease_epoch immediately (invalidating stale lease-bound sessions)
                t0 = mem64[dr + lt.DevRec.lease_epoch]
                t0 += 1
                mem64[dr + lt.DevRec.lease_epoch] = t0
                t0:32 = mem32[dr + lt.DevRec.kind]
                if t0:32 == devt.DEV_KIND_INPUT then
                    addr @t1, in_lease_sidx
                    t0 = 0
                    mem32[t1] = t0:32
                elseif t0:32 == devt.DEV_KIND_DISPLAY then
                    addr @t1, disp_lease_sidx
                    t0 = 0
                    mem32[t1] = t0:32
                end

                // Fault-injected reset timeout enters exact production quarantine + offline path!
                t0 = mem64[stack + frame.inj]
                if t0 ~= 0 then
                    goto .timeout_quarantine
                end

                bdf:32 = mem32[dr + lt.DevRec.bdf]

                // For DEV_KIND_PCI_RAW, quiesce DMA (clear BUS_MASTER) & silence INTx before FLR/PM reset!
                t0:32 = mem32[dr + lt.DevRec.kind]
                if t0:32 == devt.DEV_KIND_PCI_RAW then
                    a0 := bdf
                    a1 = 0x04
                    invoke pci_cfg_read32
                    a2 := r0
                    movi @t0, 0xfffffffb
                    a2 &= t0
                    a2 |= (1 << 10)
                    a0 := bdf
                    a1 = 0x04
                    invoke pci_cfg_write32
                end

                // 2. Ladder Step 1: Device-Native Soft Reset (VirtIO STATUS = 0 + readback == 0 <= 50 ms)
                t0 = rcaps
                t0 &= devt.PCI_RESET_CAP_SOFT
                if t0 ~= 0 then
                    cap_off = mem64[dr + lt.DevRec.common_va]
                    a0 = cap_off
                    a0 += 0x14
                    a1 = 0
                    invoke mmio.mmio_write8

                    invoke timer.timer_now_ns
                    movi @t0, 50000000                  // 50 ms budget
                    r0 += t0
                    mem64[stack + frame.deadline] = r0
                    movi @a3, 5000000                   // defense-in-depth iteration cap
                    while a3 ~= 0 do
                        a0 = cap_off
                        a0 += 0x14
                        invoke mmio.mmio_read8
                        if r0 == 0 then
                            goto .soft_ok
                        end
                        invoke atom.spin_hint
                        invoke timer.timer_now_ns
                        t0 = mem64[stack + frame.deadline]
                        if r0 >=u t0 then
                            goto .timeout_quarantine
                        end
                        a3 -= 1
                    end
                    goto .timeout_quarantine
                .soft_ok:
                end

                // 3. Ladder Step 2 (PCIe FLR if FLR_CAP) or Step 3 (PM D3hot->D0 if !FLR && PM_D3)
                t0 = rcaps
                t0 &= devt.PCI_RESET_CAP_FLR
                if t0 ~= 0 then
                    cap_off = mem16[dr + lt.DevRec.flr_cap_off]
                    if cap_off >=u 0x40 then
                        // Save PCI Command (0x04) & BAR0..BAR5 (0x10..0x24) before FLR
                        a0 := bdf
                        a1 = 0x04
                        invoke pci_cfg_read32
                        mem64[stack + frame.saved_cmd] = r0
                        a3 = 0
                        while a3 <u 6 do
                            a0 := bdf
                            a1 = a3
                            a1 <<= 2
                            a1 += 0x10
                            invoke pci_cfg_read32
                            addr_stack @t0, frame.bars
                            mem32[t0 + a3 * 4] = r0:32
                            a3 += 1
                        end

                        // Poll DevSta bit 5 (Transactions Pending == 0 -> dword cap_off+8 bit 21) <= 100 ms
                        invoke timer.timer_now_ns
                        movi @t0, 100000000             // 100 ms budget
                        r0 += t0
                        mem64[stack + frame.deadline] = r0
                        movi @a3, 5000000
                        while a3 ~= 0 do
                            a0 := bdf
                            a1 = cap_off
                            a1 += 8
                            invoke pci_cfg_read32
                            movi @t0, (1 << 21)
                            r0 &= t0
                            if r0 == 0 then
                                goto .flr_tp_ok
                            end
                            invoke atom.spin_hint
                            invoke timer.timer_now_ns
                            t0 = mem64[stack + frame.deadline]
                            if r0 >=u t0 then
                                goto .timeout_quarantine
                            end
                            a3 -= 1
                        end
                        goto .timeout_quarantine
                    .flr_tp_ok:
                        // Initiate FLR: set DevCtl bit 15 (0x8000) without touching RW1C DevSta bits [31:16]
                        a0 := bdf
                        a1 = cap_off
                        a1 += 8
                        invoke pci_cfg_read32
                        a2 = r0
                        a2 &= 0xffff
                        a2 |= 0x8000
                        a0 := bdf
                        a1 = cap_off
                        a1 += 8
                        invoke pci_cfg_write32

                        // Poll CRS completion: cfg_read32(0) != 0xFFFFFFFF <= 100 ms
                        a0 = 1000                       // 1 ms initial settle
                        invoke timer.timer_busy_wait_us
                        invoke timer.timer_now_ns
                        movi @t0, 100000000             // 100 ms budget
                        r0 += t0
                        mem64[stack + frame.deadline] = r0
                        movi @a3, 5000000
                        while a3 ~= 0 do
                            a0 := bdf
                            a1 = 0x00
                            invoke pci_cfg_read32
                            movi @t0, 0xffffffff
                            if r0:32 ~= t0:32 then
                                t0 = r0
                                t0 &= 0xffff
                                movi @t1, 0xffff
                                if t0 ~= t1 then
                                    goto .pci_restore
                                end
                            end
                            invoke atom.spin_hint
                            invoke timer.timer_now_ns
                            t0 = mem64[stack + frame.deadline]
                            if r0 >=u t0 then
                                goto .timeout_quarantine
                            end
                            a3 -= 1
                        end
                        goto .timeout_quarantine
                    end
                else
                    // Step 3: PCI PM D3hot -> D0 (only when !FLR && PCI_RESET_CAP_PM_D3)
                    t0 = rcaps
                    t0 &= devt.PCI_RESET_CAP_PM_D3
                    if t0 ~= 0 then
                        cap_off = mem16[dr + lt.DevRec.pm_cap_off]
                        if cap_off >=u 0x40 then
                            // Save PCI Command & BAR0..BAR5 before D3hot->D0 transition
                            a0 := bdf
                            a1 = 0x04
                            invoke pci_cfg_read32
                            mem64[stack + frame.saved_cmd] = r0
                            a3 = 0
                            while a3 <u 6 do
                                a0 := bdf
                                a1 = a3
                                a1 <<= 2
                                a1 += 0x10
                                invoke pci_cfg_read32
                                addr_stack @t0, frame.bars
                                mem32[t0 + a3 * 4] = r0:32
                                a3 += 1
                            end

                            // Transition PMCSR[1:0]: D0 (0) -> D3hot (3) -> D0 (0)
                            a0 := bdf
                            a1 = cap_off
                            a1 += 4
                            invoke pci_cfg_read32
                            a2 = r0
                            a2 &= 0xffff
                            a2 |= 3                     // D3hot
                            a0 := bdf
                            a1 = cap_off
                            a1 += 4
                            invoke pci_cfg_write32

                            a0 = 10000                  // 10 ms PCI PM D3hot recovery window
                            invoke timer.timer_busy_wait_us

                            a0 := bdf
                            a1 = cap_off
                            a1 += 4
                            invoke pci_cfg_read32
                            a2 = r0
                            movi @t0, 0xfffc
                            a2 &= t0                    // D0 (PMCSR[1:0] = 0)
                            a0 := bdf
                            a1 = cap_off
                            a1 += 4
                            invoke pci_cfg_write32

                            // Poll PMCSR[1:0] == 0 & Vendor != 0xFFFF <= 100 ms
                            invoke timer.timer_now_ns
                            movi @t0, 100000000
                            r0 += t0
                            mem64[stack + frame.deadline] = r0
                            movi @a3, 5000000
                            while a3 ~= 0 do
                                a0 := bdf
                                a1 = cap_off
                                a1 += 4
                                invoke pci_cfg_read32
                                r0 &= 3
                                if r0 == 0 then
                                    a0 := bdf
                                    a1 = 0x00
                                    invoke pci_cfg_read32
                                    t0 = r0
                                    t0 &= 0xffff
                                    movi @t1, 0xffff
                                    if t0 ~= t1 then
                                        goto .pci_restore
                                    end
                                end
                                invoke atom.spin_hint
                                invoke timer.timer_now_ns
                                t0 = mem64[stack + frame.deadline]
                                if r0 >=u t0 then
                                    goto .timeout_quarantine
                                end
                                a3 -= 1
                            end
                            goto .timeout_quarantine
                        end
                    end
                end
                goto .reinit

            .pci_restore:
                // Restore BAR0..BAR5 with MEM/IO decode disabled, then re-enable Command + PCI interrupts
                a2 = mem64[stack + frame.saved_cmd]
                movi @t0, 0xfffc
                a2 &= t0
                a0 := bdf
                a1 = 0x04
                invoke pci_cfg_write32

                a3 = 0
                while a3 <u 6 do
                    addr_stack @t0, frame.bars
                    a2:32 = mem32[t0 + a3 * 4]
                    a0 := bdf
                    a1 = a3
                    a1 <<= 2
                    a1 += 0x10
                    invoke pci_cfg_write32
                    a3 += 1
                end

                a2 = mem64[stack + frame.saved_cmd]
                a2 &= 0xffff
                a2 |= 0x06                              // MEM_SPACE | BUS_MASTER
                a0 := bdf
                a1 = 0x04
                invoke pci_cfg_write32

                t0:32 = mem32[dr + lt.DevRec.irq_mode]
                if t0:32 ~= 0 then
                    addr @a0, probe_bar_va
                    a1 = 48
                    invoke smem.zero
                    a1:32 = mem32[dr + lt.DevRec.irq_mode]
                    a1 >>= 8
                    a1 &= 0xff
                    a0 := bdf
                    a2 = 1
                    a3 = mem64[dr + lt.DevRec.common_va]
                    if a3 == 0 then
                        a2 = 0
                    end
                    invoke pci_setup_interrupt
                    if r0 ~= 0 then
                        mem32[dr + lt.DevRec.irq_mode] = r0:32
                    end
                end

            .reinit:
                // 4. Clean post-reset VirtIO re-initialization (skip for DEV_KIND_PCI_RAW: userspace owns re-init!)
                t0:32 = mem32[dr + lt.DevRec.kind]
                if t0:32 == devt.DEV_KIND_PCI_RAW then
                    // Flush device's hardware IOMMU domain IOTLB if attached so no stale translation survives reset
                    t0:32 = mem32[dr + lt.DevRec.backend]
                    invoke pci_raw_slot
                    a0:32 = mem32[t0 + PciRawRec.iommu_dom_id]
                    if a0:32 ~= 0 then
                        invoke iommu.iommu_domain_flush
                    end
                    r0 = err.OK
                    goto .done
                end
                a0 := dr
                invoke virtio_reinit_locked
                if r0 ~= err.OK then
                    goto .timeout_quarantine
                end
                r0 = err.OK
                goto .done

            .timeout_quarantine:
                // 5. Hung / timed-out device: offline DevRec & permanently quarantine every pinned DmaBuf frame (B5)!
                t0 = 1
                mem32[dr + lt.DevRec.offlined] = t0:32
                cap_off = 1                             // reuse cap_off as dmabuf slot index
                while cap_off <u MAX_DMABUFS do
                    t0 := cap_off
                    invoke dmabuf_slot
                    bdf := t0                           // reuse bdf as DmaBufRec*
                    t0:32 = mem32[bdf + DmaBufRec.in_use]
                    if t0:32 ~= 0 then
                        t0:32 = mem32[bdf + DmaBufRec.dev_idx]
                        if t0:32 == didx:32 then
                            t0:32 = mem32[bdf + DmaBufRec.pinned]
                            if t0:32 ~= 0 then
                                t0 = 1
                                mem32[bdf + DmaBufRec.quarantined] = t0:32
                                a0 := bdf
                                a1 = 1                  // is_quarantine = 1 -> pmm_quarantine_frame!
                                invoke dmabuf_unpin_all_locked
                                t0 = 0
                                mem32[bdf + DmaBufRec.pinned] = t0:32
                            end
                        end
                    end
                    cap_off += 1
                end
                r0 = err.ERR_DEVICE_LOST
            .done:
            end
            ret
        end

    // ---- Wave 6 Kernel Test Entrypoints (called by --ktest=update) ----
    // dev_test_reset_ladder(cpu) -> ret0=OK or negative failure code
    // Proves: (1) virtual/non-PCI devices fail closed (ERR_UNSUPPORTED), (2) PCIe cap walk on real bus,
    // (3) real VirtIO-Rng PCI device undergoes 2 live reset-ladder + re-init cycles with post-reset entropy reads!
    align 4
    contract dev_test_reset_ladder
        inputs    cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 896
        stack_net 0
    end
    dev_test_reset_ladder:
        do
            let saved @ abi.s0, dr @ abi.s1, didx @ abi.s2, ep0 @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(pre_buf: u8[32], post_buf: u8[32]), align 16
                res = err.OK
                invoke dev_lock_take
                saved := r0

                // 1. Virtual / non-PCI seat input device must have reset_caps == 0 and fail closed (ERR_UNSUPPORTED)
                addr @t0, dev_in_idx
                didx:32 = mem32[t0]
                if didx == 0 then
                    res = -301
                    goto .rel
                end
                t0 := didx
                invoke dev_slot
                dr := t0
                t0:32 = mem32[dr + lt.DevRec.reset_caps]
                if t0:32 ~= 0 then
                    res = -302
                    goto .rel
                end
                a0 := didx
                a1 = 0
                invoke dev_quiesce_reset_locked
                t0 = err.ERR_UNSUPPORTED
                if r0 ~= t0 then
                    res = -303
                    goto .rel
                end
                t0:32 = mem32[dr + lt.DevRec.offlined]
                if t0:32 ~= 0 then
                    res = -304
                    goto .rel
                end

                // 2. Real PCIe capability probe: host bridge (0:0.0) has PCI_RESET_CAP_PCI; absent BDF (0:31.7) returns 0
                a0 = 0
                a1 = 0
                a2 = 0
                invoke dev_probe_pci_reset_caps_locked
                r0 &= devt.PCI_RESET_CAP_PCI
                if r0 == 0 then
                    res = -305
                    goto .rel
                end
                a0 = 0
                a1 = 31
                a2 = 7
                invoke dev_probe_pci_reset_caps_locked
                if r0 ~= 0 then
                    res = -306
                    goto .rel
                end

                // 3. Real VirtIO-Rng PCI live reset ladder + re-init + post-reset entropy verification!
                addr @t0, dev_rng_idx
                didx:32 = mem32[t0]
                if didx ~= 0 then
                    t0 := didx
                    invoke dev_slot
                    dr := t0
                    t0:32 = mem32[dr + lt.DevRec.backend]
                    if t0:32 == RNG_BACKEND_VIRTIO then
                        t0 = mem64[dr + lt.DevRec.common_va]
                        if t0 ~= 0 then
                            // Verify probed caps match PCI_RESET_CAP_PCI | PCI_RESET_CAP_SOFT + live cap walk
                            t1:32 = mem32[dr + lt.DevRec.reset_caps]
                            t0 = (devt.PCI_RESET_CAP_PCI | devt.PCI_RESET_CAP_SOFT)
                            t1 &= t0
                            if t1 ~= t0 then
                                res = -307
                                goto .rel
                            end
                            t1:32 = mem32[dr + lt.DevRec.bdf]
                            a0 = t1
                            a0 >>= 8
                            a0 &= 0xff
                            a1 = t1
                            a1 >>= 3
                            a1 &= 0x1f
                            a2 = t1
                            a2 &= 7
                            invoke dev_probe_pci_reset_caps_locked
                            r0 |= devt.PCI_RESET_CAP_SOFT
                            t0:32 = mem32[dr + lt.DevRec.reset_caps]
                            if r0:32 ~= t0:32 then
                                res = -308
                                goto .rel
                            end

                            // Pre-reset real VirtIO-Rng entropy read (32 bytes, non-zero)
                            a0 := dr
                            a1 = 32
                            invoke virtio_rng_read_locked
                            if r1 ~= err.OK then
                                res = -309
                                goto .rel
                            end
                            addr_stack @a0, frame.pre_buf
                            a1 = mem64[dr + lt.DevRec.scratch_va]
                            a2 = 32
                            invoke smem.copy
                            addr_stack @t1, frame.pre_buf
                            t0 = mem64[t1 + 0]
                            a0 = mem64[t1 + 8]
                            t0 |= a0
                            a0 = mem64[t1 + 16]
                            t0 |= a0
                            a0 = mem64[t1 + 24]
                            t0 |= a0
                            if t0 == 0 then
                                res = -310
                                goto .rel
                            end

                            // Live reset #1: full capability-probed reset ladder + VirtIO re-init
                            ep0 = mem64[dr + lt.DevRec.lease_epoch]
                            a0 := didx
                            a1 = 0
                            invoke dev_quiesce_reset_locked
                            if r0 ~= err.OK then
                                res = -311
                                goto .rel
                            end
                            t0 = mem64[dr + lt.DevRec.lease_epoch]
                            t1 = ep0
                            t1 += 1
                            if t0 ~= t1 then
                                res = -312
                                goto .rel
                            end
                            t0:32 = mem32[dr + lt.DevRec.offlined]
                            if t0:32 ~= 0 then
                                res = -313
                                goto .rel
                            end

                            // Post-reset real VirtIO-Rng entropy read (must succeed, non-zero, & distinct from pre_buf!)
                            a0 := dr
                            a1 = 32
                            invoke virtio_rng_read_locked
                            if r1 ~= err.OK then
                                res = -314
                                goto .rel
                            end
                            addr_stack @a0, frame.post_buf
                            a1 = mem64[dr + lt.DevRec.scratch_va]
                            a2 = 32
                            invoke smem.copy
                            addr_stack @t1, frame.post_buf
                            t0 = mem64[t1 + 0]
                            a0 = mem64[t1 + 8]
                            t0 |= a0
                            a0 = mem64[t1 + 16]
                            t0 |= a0
                            a0 = mem64[t1 + 24]
                            t0 |= a0
                            if t0 == 0 then
                                res = -315
                                goto .rel
                            end
                            addr_stack @a0, frame.pre_buf
                            addr_stack @a1, frame.post_buf
                            t0 = mem64[a0 + 0]
                            t1 = mem64[a1 + 0]
                            t0 ^= t1
                            a2 = mem64[a0 + 8]
                            t1 = mem64[a1 + 8]
                            a2 ^= t1
                            t0 |= a2
                            a2 = mem64[a0 + 16]
                            t1 = mem64[a1 + 16]
                            a2 ^= t1
                            t0 |= a2
                            a2 = mem64[a0 + 24]
                            t1 = mem64[a1 + 24]
                            a2 ^= t1
                            t0 |= a2
                            if t0 == 0 then
                                res = -316
                                goto .rel
                            end

                            // Live reset #2: verify idempotency & post-reset DMA still healthy (zero page leaks)
                            a0 := didx
                            a1 = 0
                            invoke dev_quiesce_reset_locked
                            if r0 ~= err.OK then
                                res = -317
                                goto .rel
                            end
                            t0 = mem64[dr + lt.DevRec.lease_epoch]
                            t1 = ep0
                            t1 += 2
                            if t0 ~= t1 then
                                res = -318
                                goto .rel
                            end
                            a0 := dr
                            a1 = 32
                            invoke virtio_rng_read_locked
                            if r1 ~= err.OK then
                                res = -319
                                goto .rel
                            end
                            goto .rel
                        end
                    end
                end

                // Fallback when --rng is not attached: verify any discovered VirtIO PCI device recorded reset_caps
                addr @t0, dev_count
                ep0:32 = mem32[t0]
                didx = 1
                while didx <=u ep0 do
                    t0 := didx
                    invoke dev_slot
                    t1 = mem64[t0 + lt.DevRec.common_va]
                    if t1 ~= 0 then
                        t1:32 = mem32[t0 + lt.DevRec.reset_caps]
                        t0 = (devt.PCI_RESET_CAP_PCI | devt.PCI_RESET_CAP_SOFT)
                        t1 &= t0
                        if t1 ~= t0 then
                            res = -320
                            goto .rel
                        end
                    end
                    didx += 1
                end

            .rel:
                a0 := saved
                invoke dev_lock_release
                r0 := res
            end
            ret
        end

    // dev_test_reset_timeout_quarantine(cpu) -> ret0=OK or negative failure code
    // Binds a 2-page pinned DmaBuf + leased DevSession to a synthetic test device slot, injects reset timeout,
    // proves both PFNs enter PF_STATE_QUARANTINED (pmm_quarantined_pages += 2, pmm_free_order -> ERR_INVAL),
    // proves device offlines (ERR_DEVICE_LOST on subsequent ops), and cleans up synthetic slots cleanly!
    align 4
    contract dev_test_reset_timeout_quarantine
        inputs    cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 896
        stack_net 0
    end
    dev_test_reset_timeout_quarantine:
        do
            let saved @ abi.s0, tdidx @ abi.s1, tsidx @ abi.s2, tdma @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(pa_arr: u64[2], q_before: u64, dr_p: u64), align 16
                res = err.OK
                tdidx = 0
                tsidx = 0
                tdma = 0
                t0 = 0
                addr_stack @t1, frame.pa_arr
                mem64[t1 + 0] = t0
                mem64[t1 + 8] = t0

                // 1. Allocate & pin 2 real physical frames for multi-page DmaBuf quarantine verification
                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    res = -401
                    goto .done
                end
                addr_stack @t1, frame.pa_arr
                mem64[t1 + 0] = r0
                a0 := r0
                invoke pmm.pmm_pin_frame
                if r0 ~= err.OK then
                    res = -402
                    goto .done
                end

                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    res = -403
                    goto .done
                end
                addr_stack @t1, frame.pa_arr
                mem64[t1 + 8] = r0
                a0 := r0
                invoke pmm.pmm_pin_frame
                if r0 ~= err.OK then
                    res = -404
                    goto .done
                end

                invoke pmm.pmm_get_quarantined_pages
                mem64[stack + frame.q_before] = r0

                // 2. Under dev_lock: create synthetic DevRec + leased DevSession + pinned 2-page DmaBufRec
                invoke dev_lock_take
                saved := r0

                a0 = devt.DEV_KIND_RNG
                invoke dev_alloc_static_slot
                if r0 == 0 then
                    res = -405
                    goto .rel_cleanup
                end
                tdidx := r0
                mem64[stack + frame.dr_p] = r1
                t0 = devt.PCI_RESET_CAP_SOFT
                mem32[r1 + lt.DevRec.reset_caps] = t0:32

                // Find free DevSession slot
                tsidx = 1
                while tsidx <u MAX_DEV_SESSIONS do
                    t0 := tsidx
                    invoke session_slot
                    t1:32 = mem32[t0 + DevSession.in_use]
                    if t1:32 == 0 then
                        t1 = 1
                        mem32[t0 + DevSession.in_use] = t1:32
                        mem32[t0 + DevSession.dev_idx] = tdidx:32
                        mem32[t0 + DevSession.has_lease] = t1:32
                        mem64[t0 + DevSession.lease_epoch] = t1
                        mem32[t0 + DevSession.ref_count] = t1:32
                        goto .sess_ok
                    end
                    tsidx += 1
                end
                tsidx = 0
                res = -406
                goto .rel_cleanup
            .sess_ok:

                // Confirm session resolves cleanly BEFORE timeout
                a0 := tsidx
                invoke dev_resolve_session_locked
                if r1 ~= err.OK then
                    res = -407
                    goto .rel_cleanup
                end

                // Find free DmaBufRec slot & bind both pinned pages to tdidx
                tdma = 1
                while tdma <u MAX_DMABUFS do
                    t0 := tdma
                    invoke dmabuf_slot
                    t1:32 = mem32[t0 + DmaBufRec.in_use]
                    if t1:32 == 0 then
                        t1 = 1
                        mem32[t0 + DmaBufRec.in_use] = t1:32
                        mem32[t0 + DmaBufRec.dev_idx] = tdidx:32
                        mem32[t0 + DmaBufRec.pinned] = t1:32
                        mem32[t0 + DmaBufRec.ref_count] = t1:32
                        t1 = 0
                        mem32[t0 + DmaBufRec.quarantined] = t1:32
                        mem64[t0 + DmaBufRec.start_page] = t1
                        t1 = 2
                        mem32[t0 + DmaBufRec.num_pages] = t1:32
                        movi @t1, 2 * typ.PAGE_SIZE
                        mem64[t0 + DmaBufRec.len_bytes] = t1
                        addr_stack @t1, frame.pa_arr
                        mem64[t0 + DmaBufRec.pages_pa_va] = t1
                        t1 = mem64[t1 + 0]
                        mem64[t0 + DmaBufRec.first_pa] = t1
                        goto .dma_ok
                    end
                    tdma += 1
                end
                tdma = 0
                res = -408
                goto .rel_cleanup
            .dma_ok:

                // 3. Inject reset timeout! Must offline device, bump lease_epoch, quarantine both pages, return ERR_DEVICE_LOST!
                a0 := tdidx
                a1 = 1                                  // inject_timeout = 1
                invoke dev_quiesce_reset_locked
                t0 = err.ERR_DEVICE_LOST
                if r0 ~= t0 then
                    res = -409
                    goto .rel_cleanup
                end

                t1 = mem64[stack + frame.dr_p]
                t0 = mem64[t1 + lt.DevRec.lease_epoch]
                if t0 ~= 2 then
                    res = -410
                    goto .rel_cleanup
                end
                t0:32 = mem32[t1 + lt.DevRec.offlined]
                if t0:32 == 0 then
                    res = -411
                    goto .rel_cleanup
                end

                t0 := tdma
                invoke dmabuf_slot
                t1:32 = mem32[t0 + DmaBufRec.quarantined]
                if t1:32 == 0 then
                    res = -412
                    goto .rel_cleanup
                end
                t1:32 = mem32[t0 + DmaBufRec.pinned]
                if t1:32 ~= 0 then
                    res = -413
                    goto .rel_cleanup
                end

                // Subsequent ops on offlined device MUST fail closed with ERR_DEVICE_LOST!
                a0 := tsidx
                invoke dev_resolve_session_locked
                t0 = err.ERR_DEVICE_LOST
                if r1 ~= t0 then
                    res = -414
                    goto .rel_cleanup
                end
                a0 := tdidx
                a1 = 0
                invoke dev_quiesce_reset_locked
                t0 = err.ERR_DEVICE_LOST
                if r0 ~= t0 then
                    res = -415
                    goto .rel_cleanup
                end

            .rel_cleanup:
                // Leave real system device/session/dmabuf tables completely clean!
                if tdma ~= 0 then
                    t0 := tdma
                    invoke dmabuf_slot
                    a0 := t0
                    a1 = DmaBufRec.SIZE
                    invoke smem.zero
                end
                if tsidx ~= 0 then
                    t0 := tsidx
                    invoke session_slot
                    a0 := t0
                    a1 = DevSession.SIZE
                    invoke smem.zero
                end
                if tdidx ~= 0 then
                    a0 = mem64[stack + frame.dr_p]
                    a1 = lt.DevRec.SIZE
                    invoke smem.zero
                    addr @t0, dev_count
                    t1:32 = mem32[t0]
                    if t1:32 == tdidx:32 then
                        t1 -= 1
                        mem32[t0] = t1:32
                    end
                end
                a0 := saved
                invoke dev_lock_release

                if res ~= err.OK then
                    goto .done
                end

                // 4. Outside dev_lock: verify PMM quarantine invariants for both frames!
                invoke pmm.pmm_get_quarantined_pages
                t0 = mem64[stack + frame.q_before]
                t0 += 2
                if r0 ~= t0 then
                    res = -416
                    goto .done
                end

                addr_stack @t1, frame.pa_arr
                a0 = mem64[t1 + 0]
                invoke pmm.pmm_get_frame_state
                if r0 ~= mm.PF_STATE_QUARANTINED then
                    res = -417
                    goto .done
                end
                addr_stack @t1, frame.pa_arr
                a0 = mem64[t1 + 8]
                invoke pmm.pmm_get_frame_state
                if r0 ~= mm.PF_STATE_QUARANTINED then
                    res = -418
                    goto .done
                end

                // pmm_free_order MUST reject both quarantined frames with ERR_INVAL!
                addr_stack @t1, frame.pa_arr
                a0 = mem64[t1 + 0]
                a1 = 0
                invoke pmm.pmm_free_order
                t0 = err.ERR_INVAL
                if r0 ~= t0 then
                    res = -419
                    goto .done
                end
                addr_stack @t1, frame.pa_arr
                a0 = mem64[t1 + 8]
                a1 = 0
                invoke pmm.pmm_free_order
                t0 = err.ERR_INVAL
                if r0 ~= t0 then
                    res = -420
                    goto .done
                end

                invoke dev_get_last_quarantined_pa
                addr_stack @t1, frame.pa_arr
                t0 = mem64[t1 + 8]
                if r0 ~= t0 then
                    res = -421
                    goto .done
                end
            .done:
                r0 := res
            end
            ret
        end

    // ---- Wave B1 Kernel Test Entrypoints (called by --ktest=update) ----
    // dev_test_iommu_and_mmio_vmo(arg0=boot_va, cpu) -> ret0=OK or negative failure code
    // Proves:
    //   1. PlatformInfo IOMMU probe invariants are consistent
    //   2. Kernel-only VMO_KIND_MMIO allocates 0 PMM pages
    //   3. VM_PROT_EXEC, seal_exec, futex, and dmabuf_create ALL fail closed on VMO_KIND_MMIO
    //   4. MEM_ATTR_UC user mapping passes vmm_audit_wx_and_hhdm (0 RWX pages)
    //   5. Clean unmap + close + reap frees 0 backing PMM pages (no PMM corruption)
    align 4
    contract dev_test_iommu_and_mmio_vmo
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.volatile_gp, flags
        stack_max 832
        stack_net 0
    end
    dev_test_iommu_and_mmio_vmo:
        do
            let in_boot @ abi.arg0
            let boot @ abi.s0, mmio_h @ abi.s1, dev_h @ abi.s2, uva @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(env: u64[3], free0: u64, free1: u64), align 16
                boot = in_boot
                mmio_h = 0
                dev_h = 0
                uva = 0
                res = err.OK

                // 1. Live PlatformInfo IOMMU probe consistency check
                invoke plat.plat_get_info
                if r0 == 0 then
                    res = -501
                    goto .done
                end
                t0:32 = mem32[r0 + pt.PlatformInfo.iommu_count]
                t1 = mem64[r0 + pt.PlatformInfo.iommu_base]
                if t0:32 == 0 then
                    if t1 ~= 0 then
                        res = -502
                        goto .done
                    end
                else
                    if t1 == 0 then
                        res = -503
                        goto .done
                    end
                    a0:32 = mem32[r0 + pt.PlatformInfo.iommu_flags]
                    movi @a1, pt.PLAT_F_IOMMU_VTD | pt.PLAT_F_IOMMU_AMDVI | pt.PLAT_F_IOMMU_SMMUV3
                    a0 &= a1
                    if a0 == 0 then
                        res = -504
                        goto .done
                    end
                end

                // 2. Set up live PID 1 environment with real VmSpace
                addr_stack @a0, frame.env
                invoke core.core_test_setup_pid1_env
                if r0 ~= err.OK then
                    res = -505
                    goto .done
                end

                // Record free PMM pages before creating VMO_KIND_MMIO
                invoke pmm.pmm_stats
                mem64[stack + frame.free0] = r0

                // 3. Mint kernel-only 2-page VMO_KIND_MMIO handle into PID 1
                a0 = 1
                movi @a1, 0x10000000
                movi @a2, 8192
                a3 = 0
                invoke core.core_grant_mmio_vmo
                if r1 ~= err.OK then
                    res = -506
                    goto .done
                end
                if r0 == 0 then
                    res = -507
                    goto .done
                end
                mmio_h := r0

                // Must allocate 0 PMM pages!
                invoke pmm.pmm_stats
                t0 = mem64[stack + frame.free0]
                if r0 ~= t0 then
                    res = -508
                    goto .cleanup
                end

                // 4. Reject VM_PROT_EXEC on UC/WC directly in VMM and via core_sys_vm_map!
                addr_stack @t0, frame.env
                a0 = mem64[t0 + 16]                     // root_pa
                movi @a1, 0x20000000
                movi @a2, 0x10000000
                a3 = mm.VM_PROT_READ | mm.VM_PROT_EXEC
                a4 = typ.MEM_ATTR_UC
                invoke vmm.vmm_map_user_page_attr
                t0 = err.ERR_INVAL
                if r0 ~= t0 then
                    res = -509
                    goto .cleanup
                end

                addr_stack @t0, frame.env
                a0 = mem64[t0 + 16]                     // root_pa
                movi @a1, 0x20000000
                movi @a2, 0x10000000
                a3 = mm.VM_PROT_READ | mm.VM_PROT_EXEC
                a4 = typ.MEM_ATTR_WC
                invoke vmm.vmm_map_user_page_attr
                t0 = err.ERR_INVAL
                if r0 ~= t0 then
                    res = -510
                    goto .cleanup
                end

                addr_stack @t0, frame.env
                a0 = mem64[t0 + 8]                      // space_h
                a1 = 0
                a2 := mmio_h
                a3 = 0
                a4 = 4096
                a5 = mm.VM_PROT_READ | mm.VM_PROT_EXEC
                invoke core.core_sys_vm_map
                if r1 == err.OK then
                    res = -511
                    goto .cleanup
                end

                // 5. Reject seal_exec on VMO_KIND_MMIO (ERR_INVAL)!
                a0 := mmio_h
                a1 = 0
                invoke core.core_sys_vmo_seal_exec
                t0 = err.ERR_INVAL
                if r1 ~= t0 then
                    res = -512
                    goto .cleanup
                end

                // 6. Reject dmabuf_create on VMO_KIND_MMIO (ERR_INVAL)!
                a0 = devt.DEV_KIND_RNG
                a1 = 0
                invoke dev_sys_open
                if r1 ~= err.OK then
                    a0 = devt.DEV_KIND_PCI_RAW
                    a1 = 0
                    invoke dev_sys_open
                end
                if r1 ~= err.OK then
                    res = -513
                    goto .cleanup
                end
                dev_h := r0

                a0 := mmio_h
                a1 = 0
                a2 = 4096
                a3 = devt.DMA_DIR_BIDIR
                a4 := dev_h
                invoke dev_sys_dmabuf_create
                t0 = err.ERR_INVAL
                if r1 ~= t0 then
                    res = -514
                    goto .cleanup
                end

                // 7. Map VMO_KIND_MMIO RW (MEM_ATTR_UC) into user VmSpace & audit 0 RWX pages!
                addr_stack @t0, frame.env
                a0 = mem64[t0 + 8]                      // space_h
                a1 = 0
                a2 := mmio_h
                a3 = 0
                a4 = 8192
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke core.core_sys_vm_map
                if r1 ~= err.OK then
                    res = -515
                    goto .cleanup
                end
                uva := r0

                // Reject futex on VMO_KIND_MMIO mapping (ERR_INVAL)!
                a0 := uva
                a1 = 1
                invoke core.core_sys_futex_wake
                t0 = err.ERR_INVAL
                if r1 ~= t0 then
                    res = -516
                    goto .cleanup
                end

                // G3 live W^X + HHDM PTE audit MUST pass (0 RWX pages)!
                a0 := boot
                invoke vmm.vmm_audit_wx_and_hhdm
                if r0 ~= err.OK then
                    res = -517
                    goto .cleanup
                end

                // 8. Record PMM free count after map, then unmap + close + reap -> MUST free 0 backing pages!
                invoke pmm.pmm_stats
                mem64[stack + frame.free1] = r0

                addr_stack @t0, frame.env
                a0 = mem64[t0 + 8]                      // space_h
                a1 := uva
                a2 = 8192
                invoke core.core_sys_vm_unmap
                if r1 ~= err.OK then
                    res = -518
                    goto .cleanup
                end
                uva = 0

                a0 := mmio_h
                invoke core.core_sys_handle_close
                mmio_h = 0
                invoke core.core_reap_step

                invoke pmm.pmm_stats
                t0 = mem64[stack + frame.free1]
                if r0 ~= t0 then
                    res = -519
                    goto .cleanup
                end

            .cleanup:
                if uva ~= 0 then
                    addr_stack @t0, frame.env
                    a0 = mem64[t0 + 8]
                    a1 := uva
                    a2 = 8192
                    invoke core.core_sys_vm_unmap
                end
                if mmio_h ~= 0 then
                    a0 := mmio_h
                    invoke core.core_sys_handle_close
                end
                if dev_h ~= 0 then
                    a0 := dev_h
                    invoke core.core_sys_handle_close
                end
                invoke core.core_reap_step
            .done:
                r0 := res
            end
            ret
        end

    // dev_test_pci_raw_bar_iova_and_irq(cpu) -> ret0=OK or negative failure code
    // Proves:
    //   1. Opens a real QEMU PCIe endpoint via DEV_KIND_PCI_RAW (preferring VirtIO-Rng when --rng passed)
    //   2. DEV_OP_PCI_CFG_READ matches vendor_dev; mediated DEV_OP_PCI_CFG_WRITE blocks raw BAR overwrite
    //   3. DEV_OP_PCI_BAR_INFO + DEV_OP_PCI_MAP_BAR mints a valid non-executable VMO_KIND_MMIO
    //   4. SYS_DMABUF_CREATE + DEV_OP_DMABUF_IOVA returns valid 4 KiB-aligned IOVA/PA & rejects OOB page index
    //   5. DEV_OP_PCI_CLAIM_RAW + DEV_OP_PCI_IRQ_ACK + clean teardown restore all resources
    align 4
    contract dev_test_pci_raw_bar_iova_and_irq
        inputs    cpu
        outputs   abi.ret0
        clobbers  abi.volatile_gp, flags
        stack_max 1760
        stack_net 0
    end
    dev_test_pci_raw_bar_iova_and_irq:
        do
            let dev_h @ abi.s0, bar_vmo @ abi.s1, anon_vmo @ abi.s2, dma_h @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(env: u64[3], ord: u64, exp_vd: u64, bar_idx: u64, uva: u64), align 16
                dev_h = 0
                bar_vmo = 0
                anon_vmo = 0
                dma_h = 0
                res = err.OK
                t0 = 0
                mem64[stack + frame.uva] = t0

                addr_stack @a0, frame.env
                invoke core.core_test_setup_pid1_env
                if r0 ~= err.OK then
                    res = -601
                    goto .done
                end

                // 1. Pick VirtIO-Rng endpoint if present, otherwise first PCIe endpoint with a valid MMIO BAR!
                addr @t0, pci_raw_count
                a2:32 = mem32[t0]
                if a2:32 == 0 then
                    res = -602
                    goto .done
                end
                movi @t1, 0xffffffff
                mem64[stack + frame.ord] = t1
                a0 = 0
                while a0 <u a2 do
                    t0 := a0
                    invoke pci_raw_slot
                    a1:32 = mem32[t0 + PciRawRec.vendor_dev]
                    movi @t1, (PCI_DEV_RNG_MODERN << 16) | PCI_VENDOR_VIRTIO
                    if a1:32 == t1:32 then
                        mem64[stack + frame.ord] = a0
                        mem64[stack + frame.exp_vd] = a1
                        goto .found_ep
                    end
                    movi @t1, (PCI_DEV_RNG_LEGACY << 16) | PCI_VENDOR_VIRTIO
                    if a1:32 == t1:32 then
                        mem64[stack + frame.ord] = a0
                        mem64[stack + frame.exp_vd] = a1
                        goto .found_ep
                    end
                    // Fallback: remember first endpoint with any MMIO BAR
                    t1 = mem64[stack + frame.ord]
                    movi @a3, 0xffffffff
                    if t1 == a3 then
                        a3 = 0
                        while a3 <u 6 do
                            t1 := t0
                            t1 += PciRawRec.bar_size
                            a4 = mem64[t1 + a3 * 8]
                            if a4 ~= 0 then
                                t1 := t0
                                t1 += PciRawRec.bar_flags
                                a5:32 = mem32[t1 + a3 * 4]
                                a5 &= 1
                                if a5 == 0 then
                                    mem64[stack + frame.ord] = a0
                                    mem64[stack + frame.exp_vd] = a1
                                    break
                                end
                            end
                            a3 += 1
                        end
                    end
                    a0 += 1
                end

            .found_ep:
                t0 = mem64[stack + frame.ord]
                movi @t1, 0xffffffff
                if t0 == t1 then
                    res = -603
                    goto .done
                end

                // Open real DEV_KIND_PCI_RAW handle via dev_sys_open!
                a0 = devt.DEV_KIND_PCI_RAW
                a1 = mem64[stack + frame.ord]
                invoke dev_sys_open
                if r1 ~= err.OK then
                    res = -604
                    goto .done
                end
                dev_h := r0

                // 2. Verify DEV_OP_PCI_CFG_READ(0x00) matches vendor_dev & negative checks!
                a0 := dev_h
                a1 = devt.DEV_OP_PCI_CFG_READ
                a2 = 0x00
                a3 = 0
                a4 = 0
                invoke dev_sys_control
                if r1 ~= err.OK then
                    res = -605
                    goto .cleanup
                end
                t0 = mem64[stack + frame.exp_vd]
                if r0:32 ~= t0:32 then
                    res = -606
                    goto .cleanup
                end

                // Unaligned CFG_READ must fail with ERR_INVAL
                a0 := dev_h
                a1 = devt.DEV_OP_PCI_CFG_READ
                a2 = 0x01
                a3 = 0
                a4 = 0
                invoke dev_sys_control
                t0 = err.ERR_INVAL
                if r1 ~= t0 then
                    res = -607
                    goto .cleanup
                end

                // Mediated CFG_WRITE MUST block raw BAR0 overwrite (ERR_ACCESS)!
                a0 := dev_h
                a1 = devt.DEV_OP_PCI_CFG_WRITE
                movi @a2, 0xdeadbeef00000010
                a3 = 0
                a4 = 0
                invoke dev_sys_control
                t0 = err.ERR_ACCESS
                if r1 ~= t0 then
                    res = -608
                    goto .cleanup
                end

                // 3. Find a valid MMIO BAR via DEV_OP_PCI_BAR_INFO and map it via DEV_OP_PCI_MAP_BAR!
                movi @t0, 0xffffffff
                mem64[stack + frame.bar_idx] = t0
                a4 = 0
                while a4 <u 6 do
                    mem64[stack + frame.bar_idx] = a4
                    a0 := dev_h
                    a1 = devt.DEV_OP_PCI_BAR_INFO
                    a2 := a4
                    a3 = 0
                    a4 = 0
                    invoke dev_sys_control
                    if r1 == err.OK then
                        if r0 ~= 0 then
                            a0 := dev_h
                            a1 = devt.DEV_OP_PCI_BAR_INFO
                            a2 = mem64[stack + frame.bar_idx]
                            a3 = 1
                            a4 = 0
                            invoke dev_sys_control
                            if r1 == err.OK then
                                r0 &= 1
                                if r0 == 0 then
                                    goto .got_mmio_bar
                                end
                            end
                        end
                    end
                    a4 = mem64[stack + frame.bar_idx]
                    a4 += 1
                end
                res = -609
                goto .cleanup

            .got_mmio_bar:
                a0 := dev_h
                a1 = devt.DEV_OP_PCI_MAP_BAR
                a2 = mem64[stack + frame.bar_idx]
                a3 = 0
                a4 = 0
                invoke dev_sys_control
                if r1 ~= err.OK then
                    res = -610
                    goto .cleanup
                end
                bar_vmo := r0

                // Map 1 page of the minted BAR VMO into PID 1 VmSpace (UC RW)!
                addr_stack @t0, frame.env
                a0 = mem64[t0 + 8]                      // space_h
                a1 = 0
                a2 := bar_vmo
                a3 = 0
                a4 = 4096
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke core.core_sys_vm_map
                if r1 ~= err.OK then
                    res = -611
                    goto .cleanup
                end
                mem64[stack + frame.uva] = r0

                // 4. Create 2-page anon VMO -> SYS_DMABUF_CREATE -> DEV_OP_DMABUF_IOVA!
                addr_stack @t0, frame.env
                a0 = mem64[t0 + 0]                      // job_h
                a1 = 8192
                a2 = 0
                invoke core.core_sys_vmo_create
                if r1 ~= err.OK then
                    res = -612
                    goto .cleanup
                end
                anon_vmo := r0

                a0 := anon_vmo
                a1 = 0
                a2 = 8192
                a3 = devt.DMA_DIR_BIDIR
                a4 := dev_h
                invoke dev_sys_dmabuf_create
                if r1 ~= err.OK then
                    res = -613
                    goto .cleanup
                end
                dma_h := r0

                // Page 0 IOVA: non-zero & 4 KiB page-aligned
                a0 := dev_h
                a1 = devt.DEV_OP_DMABUF_IOVA
                a2 := dma_h
                a3 = 0
                a4 = 0
                invoke dev_sys_control
                if r1 ~= err.OK then
                    res = -614
                    goto .cleanup
                end
                if r0 == 0 then
                    res = -615
                    goto .cleanup
                end
                t0 = r0
                t0 &= typ.PAGE_OFFSET_MASK
                if t0 ~= 0 then
                    res = -616
                    goto .cleanup
                end

                // Page 1 IOVA: non-zero & 4 KiB page-aligned
                a0 := dev_h
                a1 = devt.DEV_OP_DMABUF_IOVA
                a2 := dma_h
                a3 = 1
                a4 = 0
                invoke dev_sys_control
                if r1 ~= err.OK then
                    res = -617
                    goto .cleanup
                end
                if r0 == 0 then
                    res = -618
                    goto .cleanup
                end
                t0 = r0
                t0 &= typ.PAGE_OFFSET_MASK
                if t0 ~= 0 then
                    res = -619
                    goto .cleanup
                end

                // Out-of-bounds page index 2 MUST fail with ERR_RANGE!
                a0 := dev_h
                a1 = devt.DEV_OP_DMABUF_IOVA
                a2 := dma_h
                a3 = 2
                a4 = 0
                invoke dev_sys_control
                t0 = err.ERR_RANGE
                if r1 ~= t0 then
                    res = -620
                    goto .cleanup
                end

                // 5. Verify DEV_OP_QUERY_RESET_CAPS + DEV_OP_PCI_CLAIM_RAW + DEV_OP_PCI_IRQ_ACK!
                a0 := dev_h
                a1 = devt.DEV_OP_QUERY_RESET_CAPS
                a2 = 0
                a3 = 0
                a4 = 0
                invoke dev_sys_control
                if r1 ~= err.OK then
                    res = -621
                    goto .cleanup
                end
                r0 &= devt.PCI_RESET_CAP_PCI
                if r0 == 0 then
                    res = -622
                    goto .cleanup
                end

                a0 := dev_h
                a1 = devt.DEV_OP_PCI_CLAIM_RAW
                a2 = 0
                a3 = 0
                a4 = 0
                invoke dev_sys_control
                if r1 ~= err.OK then
                    res = -623
                    goto .cleanup
                end

                a0 := dev_h
                a1 = devt.DEV_OP_PCI_IRQ_ACK
                a2 = 0
                a3 = 0
                a4 = 0
                invoke dev_sys_control
                if r1 ~= err.OK then
                    res = -624
                    goto .cleanup
                end

            .cleanup:
                t0 = mem64[stack + frame.uva]
                if t0 ~= 0 then
                    addr_stack @t1, frame.env
                    a0 = mem64[t1 + 8]
                    a1 := t0
                    a2 = 4096
                    invoke core.core_sys_vm_unmap
                end
                if dma_h ~= 0 then
                    a0 := dma_h
                    invoke core.core_sys_handle_close
                end
                if anon_vmo ~= 0 then
                    a0 := anon_vmo
                    invoke core.core_sys_handle_close
                end
                if bar_vmo ~= 0 then
                    a0 := bar_vmo
                    invoke core.core_sys_handle_close
                end
                if dev_h ~= 0 then
                    a0 := dev_h
                    invoke core.core_sys_handle_close
                end
                invoke core.core_reap_step
            .done:
                r0 := res
            end
            ret
        end

    // dev_test_iommu_virtio_rng_dma(cpu) -> ret0=OK or negative failure code
    // Wave D1 live hardware IOMMU proof: claims VirtIO-Rng via DEV_KIND_PCI_RAW, verifies non-identity
    // IOVA (>= 0x1000_0000, iova != host_pa), drives real VirtIO-Rng DMA using ONLY non-identity IOVAs,
    // reads 32 bytes of real hardware entropy, unmaps IOVA + flushes IOTLB, destroys domain, & checks 0 faults!
    align 4
    contract dev_test_iommu_virtio_rng_dma
        inputs    cpu
        outputs   abi.ret0
        clobbers  abi.volatile_gp, flags
        stack_max 1760
        stack_net 0
    end
    dev_test_iommu_virtio_rng_dma:
        do
            let dev_h @ abi.s0, anon_vmo @ abi.s1, dma_h @ abi.s2, cva @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(env: u64[3], ord: u64, nva: u64, nmult: u64, iova0: u64, iova1: u64, pa0: u64, pa1: u64, ent0: u64), align 16
                dev_h = 0
                anon_vmo = 0
                dma_h = 0
                cva = 0
                res = err.OK

                invoke iommu.iommu_is_active
                if r0 == 0 then
                    res = -701
                    goto .done
                end

                addr_stack @a0, frame.env
                invoke core.core_test_setup_pid1_env
                if r0 ~= err.OK then
                    res = -702
                    goto .done
                end

                // 1. Locate VirtIO-Rng PCIe endpoint (modern 0x1044 or legacy 0x1005)
                addr @t0, pci_raw_count
                a2:32 = mem32[t0]
                if a2:32 == 0 then
                    res = -703
                    goto .done
                end
                movi @t1, 0xffffffff
                mem64[stack + frame.ord] = t1
                a0 = 0
                while a0 <u a2 do
                    t0 := a0
                    invoke pci_raw_slot
                    a1:32 = mem32[t0 + PciRawRec.vendor_dev]
                    movi @t1, (PCI_DEV_RNG_MODERN << 16) | PCI_VENDOR_VIRTIO
                    if a1:32 == t1:32 then
                        mem64[stack + frame.ord] = a0
                        goto .found_rng
                    end
                    movi @t1, (PCI_DEV_RNG_LEGACY << 16) | PCI_VENDOR_VIRTIO
                    if a1:32 == t1:32 then
                        mem64[stack + frame.ord] = a0
                        goto .found_rng
                    end
                    a0 += 1
                end
                res = -704
                goto .done

            .found_rng:
                // Fetch mapped VirtIO COMMON_CFG + NOTIFY_CFG VAs from kernel_didx before claiming raw
                t0 = mem64[stack + frame.ord]
                invoke pci_raw_slot
                t0:32 = mem32[t0 + PciRawRec.kernel_didx]
                if t0:32 == 0 then
                    res = -705
                    goto .done
                end
                invoke dev_slot
                cva = mem64[t0 + lt.DevRec.common_va]
                a0 = mem64[t0 + lt.DevRec.notify_va]
                mem64[stack + frame.nva] = a0
                a0:32 = mem32[t0 + lt.DevRec.notify_mult]
                mem64[stack + frame.nmult] = a0
                if cva == 0 then
                    res = -706
                    goto .done
                end
                t0 = mem64[stack + frame.nva]
                if t0 == 0 then
                    res = -707
                    goto .done
                end

                // 2. Open DEV_KIND_PCI_RAW handle & claim exclusive ownership (allocates isolated IOMMU domain!)
                a0 = devt.DEV_KIND_PCI_RAW
                a1 = mem64[stack + frame.ord]
                invoke dev_sys_open
                if r1 ~= err.OK then
                    res = -708
                    goto .done
                end
                dev_h := r0

                a0 := dev_h
                a1 = devt.DEV_OP_PCI_CLAIM_RAW
                a2 = 0
                a3 = 0
                a4 = 0
                invoke dev_sys_control
                if r1 ~= err.OK then
                    res = -709
                    goto .cleanup
                end

                // 3. Create 2-page anon VMO (Page 0 = VirtQueue ring, Page 1 = 32-byte RNG output) & pin as DmaBuf
                addr_stack @t0, frame.env
                a0 = mem64[t0 + 0]                      // job_h
                a1 = 8192
                a2 = 0
                invoke core.core_sys_vmo_create
                if r1 ~= err.OK then
                    res = -710
                    goto .cleanup
                end
                anon_vmo := r0

                // Inspect backing host PAs (pa0, pa1) to prove IOVA != host_pa!
                a0 := anon_vmo
                a1 = typ.OBJ_VMOBJ
                a2 = typ.RIGHT_READ
                invoke core.core_handle_resolve_cur
                if r1 ~= err.OK then
                    res = -711
                    goto .cleanup
                end
                a0 := r0
                invoke core.core_vmo_inspect
                if r0 == 0 then
                    res = -712
                    goto .cleanup
                end
                t0 = mem64[r0 + 0]
                mem64[stack + frame.pa0] = t0
                t0 = mem64[r0 + 8]
                mem64[stack + frame.pa1] = t0

                // Pin & map VMO into VirtIO-Rng's hardware IOMMU domain
                a0 := anon_vmo
                a1 = 0
                a2 = 8192
                a3 = devt.DMA_DIR_BIDIR
                a4 := dev_h
                invoke dev_sys_dmabuf_create
                if r1 ~= err.OK then
                    res = -713
                    goto .cleanup
                end
                dma_h := r0

                // 4. Query DEV_OP_DMABUF_IOVA(0) and (1) and assert STRICT non-identity IOVAs (>= 0x1000_0000)!
                a0 := dev_h
                a1 = devt.DEV_OP_DMABUF_IOVA
                a2 := dma_h
                a3 = 0
                a4 = 0
                invoke dev_sys_control
                if r1 ~= err.OK then
                    res = -714
                    goto .cleanup
                end
                mem64[stack + frame.iova0] = r0
                movi @t0, iommu.IOMMU_IOVA_BASE
                if r0 <u t0 then
                    res = -715
                    goto .cleanup
                end
                t0 = mem64[stack + frame.pa0]
                if r0 == t0 then
                    res = -716
                    goto .cleanup
                end

                a0 := dev_h
                a1 = devt.DEV_OP_DMABUF_IOVA
                a2 := dma_h
                a3 = 1
                a4 = 0
                invoke dev_sys_control
                if r1 ~= err.OK then
                    res = -717
                    goto .cleanup
                end
                mem64[stack + frame.iova1] = r0
                t0 = mem64[stack + frame.iova0]
                movi @t1, typ.PAGE_SIZE
                t0 += t1
                if r0 ~= t0 then
                    res = -718
                    goto .cleanup
                end
                t0 = mem64[stack + frame.pa1]
                if r0 == t0 then
                    res = -719
                    goto .cleanup
                end

                // 5. Re-enable PCI MEMORY_SPACE | BUS_MASTER | INTX_DISABLE (0x0406) via mediated CFG_WRITE
                a0 := dev_h
                a1 = devt.DEV_OP_PCI_CFG_WRITE
                movi @a2, 0x0000040600000004
                a3 = 0
                a4 = 0
                invoke dev_sys_control
                if r1 ~= err.OK then
                    res = -720
                    goto .cleanup
                end

                // 6. Drive real Modern VirtIO 1.x initialization on VirtIO-Rng using ONLY non-identity IOVAs!
                a0 = cva
                a0 += 0x14                              // device_status = 0 (reset)
                a1 = 0
                invoke mmio.mmio_write8
                a2 = 10000
                while a2 ~= 0 do
                    a0 = cva
                    a0 += 0x14
                    invoke mmio.mmio_read8
                    if r0 == 0 then
                        break
                    end
                    a2 -= 1
                end

                a0 = cva
                a0 += 0x14
                a1 = VIRTIO_ST_ACK | VIRTIO_ST_DRIVER
                invoke mmio.mmio_write8

                // Negotiate VIRTIO_F_VERSION_1 | VIRTIO_F_ACCESS_PLATFORM (word 1 bits 0..1)
                a0 := cva
                a1 = 1
                invoke mmio.mmio_write32
                a0 = cva
                a0 += 0x04
                invoke mmio.mmio_read32
                t0 = r0
                t0 &= 1
                if t0 == 0 then
                    res = -721
                    goto .cleanup
                end
                t1 = r0
                t1 &= 3
                a0 = cva
                a0 += 0x08
                a1 = 1
                invoke mmio.mmio_write32
                a0 = cva
                a0 += 0x0c
                a1 := t1
                invoke mmio.mmio_write32

                a0 = cva
                a0 += 0x08
                a1 = 0
                invoke mmio.mmio_write32
                a0 = cva
                a0 += 0x0c
                a1 = 0
                invoke mmio.mmio_write32

                a0 = cva
                a0 += 0x14
                a1 = VIRTIO_ST_ACK | VIRTIO_ST_DRIVER | VIRTIO_ST_FEATURES_OK
                invoke mmio.mmio_write8
                a0 = cva
                a0 += 0x14
                invoke mmio.mmio_read8
                r0 &= VIRTIO_ST_FEATURES_OK
                if r0 == 0 then
                    res = -722
                    goto .cleanup
                end

                // Program Queue 0 exclusively with NON-IDENTITY IOVA addresses (iova0 + 0x000/0x400/0x800)!
                a0 = cva
                a0 += 0x16                              // queue_select = 0
                a1 = 0
                invoke mmio.mmio_write16

                a0 = cva
                a0 += 0x18                              // read max queue_size & clamp to <= 8
                invoke mmio.mmio_read16
                if r0 == 0 then
                    res = -722
                    goto .cleanup
                end
                a1 := r0
                if a1 >u 8 then
                    a1 = 8
                end
                a0 = cva
                a0 += 0x18
                invoke mmio.mmio_write16

                a0 := cva
                a1 = 0x20                               // queue_desc = iova0
                a2 = mem64[stack + frame.iova0]
                invoke virtio_write_qaddr

                a0 := cva
                a1 = 0x28                               // queue_driver (avail) = iova0 + 0x400
                a2 = mem64[stack + frame.iova0]
                a2 += 0x400
                invoke virtio_write_qaddr

                a0 := cva
                a1 = 0x30                               // queue_device (used) = iova0 + 0x800
                a2 = mem64[stack + frame.iova0]
                a2 += 0x800
                invoke virtio_write_qaddr

                a0 = cva
                a0 += 0x1e                              // queue_notify_off
                invoke mmio.mmio_read16
                t0 = mem64[stack + frame.nmult]
                r0 *= t0
                t0 = mem64[stack + frame.nva]
                t0 += r0
                mem64[stack + frame.nva] = t0           // exact Q0 doorbell VA

                a0 = cva
                a0 += 0x1c                              // queue_enable = 1
                a1 = 1
                invoke mmio.mmio_write16

                a0 = cva
                a0 += 0x14                              // DRIVER_OK
                a1 = VIRTIO_ST_ACK | VIRTIO_ST_DRIVER | VIRTIO_ST_FEATURES_OK | VIRTIO_ST_DRIVER_OK
                invoke mmio.mmio_write8

                // 7. Submit 32-byte VirtIO-Rng entropy read pointing to NON-IDENTITY IOVA iova1!
                movi @t0, typ.RUBY_HHDM_BASE
                a0 = mem64[stack + frame.pa0]
                a0 += t0                                // ring_va
                a1 = mem64[stack + frame.iova1]
                mem64[a0 + 0] = a1                      // desc[0].addr = iova1 (NON-IDENTITY!)
                t1 = 32
                mem32[a0 + 8] = t1:32                   // desc[0].len = 32
                t1 = VIRTQ_DESC_F_WRITE
                mem16[a0 + 12] = t1                     // desc[0].flags = DEVICE_WRITE
                t1 = 0
                mem16[a0 + 14] = t1                     // desc[0].next = 0
                mem16[a0 + 0x400] = t1                  // avail.flags = 0
                mem16[a0 + 0x404] = t1                  // avail.ring[0] = desc 0
                // Sync ring page & output page to PoC before bumping avail.idx
                a1 = typ.PAGE_SIZE
                a2 = 1
                invoke mmio.dma_cache_sync
                movi @t0, typ.RUBY_HHDM_BASE
                a0 = mem64[stack + frame.pa1]
                a0 += t0
                a1 = typ.PAGE_SIZE
                a2 = 1
                invoke mmio.dma_cache_sync

                movi @t0, typ.RUBY_HHDM_BASE
                a0 = mem64[stack + frame.pa0]
                a0 += t0
                t1 = 1
                mem16[a0 + 0x402] = t1                  // avail.idx = 1
                a0 += 0x400
                a1 = 64
                a2 = 1
                invoke mmio.dma_cache_sync

                // Kick VirtIO-Rng Q0 doorbell!
                a0 = mem64[stack + frame.nva]
                a1 = 0
                invoke mmio.mmio_write16

                // Poll used.idx == 1 with cache invalidation for ARM64 non-coherent DMA
                movi @a3, 2000000
                while a3 ~= 0 do
                    movi @t0, typ.RUBY_HHDM_BASE
                    a0 = mem64[stack + frame.pa0]
                    a0 += t0
                    a0 += 0x800
                    a1 = 64
                    a2 = 2                              // FOR_CPU (clean+invalidate)
                    invoke mmio.dma_cache_sync
                    movi @t0, typ.RUBY_HHDM_BASE
                    a0 = mem64[stack + frame.pa0]
                    a0 += t0
                    t1 = mem16[a0 + 0x802]              // used.idx
                    if t1 ~= 0 then
                        break
                    end
                    invoke atom.spin_hint
                    a3 -= 1
                end
                if a3 == 0 then
                    res = -723
                    goto .stop_dev
                end

                // Invalidate output page & verify 32 bytes of real non-zero hardware entropy!
                movi @t0, typ.RUBY_HHDM_BASE
                a0 = mem64[stack + frame.pa1]
                a0 += t0
                a1 = 64
                a2 = 2
                invoke mmio.dma_cache_sync

                movi @t0, typ.RUBY_HHDM_BASE
                a0 = mem64[stack + frame.pa1]
                a0 += t0
                t1 = mem64[a0 + 0]
                mem64[stack + frame.ent0] = t1
                a1 = mem64[a0 + 8]
                t1 |= a1
                a1 = mem64[a0 + 16]
                t1 |= a1
                a1 = mem64[a0 + 24]
                t1 |= a1
                if t1 == 0 then
                    res = -724
                    goto .stop_dev
                end

                // Log non-identity DMA proof telemetry
                addr @a0, str_iommu_rng
                invoke serial.write_cstr
                a0 = mem64[stack + frame.iova1]
                invoke serial.write_hex64
                addr @a0, str_iommu_pa
                invoke serial.write_cstr
                a0 = mem64[stack + frame.pa1]
                invoke serial.write_hex64
                addr @a0, str_iommu_ent
                invoke serial.write_cstr
                a0 = mem64[stack + frame.ent0]
                invoke serial.write_hex64
                addr @a0, str_iommu_nl
                invoke serial.write_cstr

            .stop_dev:
                // Halt VirtIO-Rng cleanly before unmapping IOVA & destroying domain
                a0 = cva
                a0 += 0x14
                a1 = 0
                invoke mmio.mmio_write8

            .cleanup:
                if dma_h ~= 0 then
                    a0 := dma_h
                    invoke core.core_sys_handle_close
                end
                if anon_vmo ~= 0 then
                    a0 := anon_vmo
                    invoke core.core_sys_handle_close
                end
                if dev_h ~= 0 then
                    a0 := dev_h
                    invoke core.core_sys_handle_close
                end
                invoke core.core_reap_step

                // Verify zero hardware IOMMU faults throughout entire non-identity DMA lifecycle!
                if res == err.OK then
                    invoke iommu.iommu_get_fault_count
                    if r0 ~= 0 then
                        res = -725
                    end
                end
            .done:
                r0 := res
            end
            ret
        end

    // =========================================================================
    // Modern VirtIO-Net 1.x NetQueue (IO_OP_NET_TX on Q1, Async IO_OP_NET_RX on Q0)
    // =========================================================================

    // net_submit_op(arg0=pt_i, arg1=sidx, arg2=ent_ptr, cpu) -> ret0=err
    align 4
    contract net_submit_op
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 512
        stack_net 0
    end
    net_submit_op:
        do
            let in_pt @ abi.arg0, in_si @ abi.arg1, in_ep @ abi.arg2
            let pt_i @ abi.s0, sidx @ abi.s1, ent @ abi.s2, dma_i @ abi.s3, rid @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(saved: u64, dr_s: u64, fpa: u64, flen: u64, pidx_s: u64, io_e: u64), align 16
                pt_i = in_pt
                sidx = in_si
                ent = in_ep

                // 1. Resolve DmaBuf handle BEFORE dev_lock
                a0 = mem64[ent + ipc.IoSubmitEntry.buf_handle]
                a1 = typ.OBJ_DMABUF
                a2 = 0
                invoke core.core_handle_resolve_cur
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                dma_i := r0

                invoke core.core_cur_proc_job_idx
                mem64[stack + frame.pidx_s] = r0

                // 2. Reserve 1 CQ credit upfront on Port
                a0 := pt_i
                a1 = 1
                a2 = mem64[ent + ipc.IoSubmitEntry.req_id]
                invoke core.core_port_reserve_credits
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                rid := r0

                // 3. Validate DmaBuf slice & resolve DevRec under dev_lock
                invoke dev_lock_take
                mem64[stack + frame.saved] = r0

                a0 := sidx
                invoke dev_resolve_session_locked
                if r1 ~= err.OK then
                    r0 := r1
                    goto .tx_post_r0
                end
                mem64[stack + frame.dr_s] = r0
                t1:32 = mem32[r0 + lt.DevRec.kind]
                if t1:32 ~= devt.DEV_KIND_NET then
                    r0 = err.ERR_UNSUPPORTED
                    goto .tx_post_r0
                end
                t0 := sidx
                invoke session_slot
                a3:32 = mem32[t0 + DevSession.dev_idx]  // bound net_dev_idx for this session

                // Compute physical address of frame slice inside DmaBuf (single page <= 2048 B Ethernet frame)
                t0 := dma_i
                invoke dmabuf_slot
                t1:32 = mem32[t0 + DmaBufRec.in_use]
                if t1:32 ~= 1 then
                    r0 = err.ERR_BAD_HANDLE
                    goto .tx_post_r0
                end
                t1:32 = mem32[t0 + DmaBufRec.quarantined]
                if t1:32 ~= 0 then
                    r0 = err.ERR_DEVICE_LOST
                    goto .tx_post_r0
                end
                t1:32 = mem32[t0 + DmaBufRec.dev_idx]
                if t1:32 ~= a3:32 then
                    r0 = err.ERR_ACCESS
                    goto .tx_post_r0
                end
                // Enforce DMA direction: IO_OP_NET_RX requires DMA_DIR_FROM_DEV, IO_OP_NET_TX requires DMA_DIR_TO_DEV!
                a0 = mem16[ent + ipc.IoSubmitEntry.opcode]
                t1:32 = mem32[t0 + DmaBufRec.dir]
                if a0 == ipc.IO_OP_NET_RX then
                    t1 &= devt.DMA_DIR_FROM_DEV
                else
                    t1 &= devt.DMA_DIR_TO_DEV
                end
                if t1 == 0 then
                    r0 = err.ERR_ACCESS
                    goto .tx_post_r0
                end
                a0 = mem64[ent + ipc.IoSubmitEntry.buf_off]
                a1 = mem64[ent + ipc.IoSubmitEntry.len]
                if a1 == 0 then
                    r0 = err.ERR_INVAL
                    goto .tx_post_r0
                end
                if a1 >u 2048 then
                    goto .net_range
                end
                a2 = mem64[t0 + DmaBufRec.len_bytes]
                if a0 >u a2 then
                    goto .net_range
                end
                a2 -= a0
                if a1 >u a2 then
                .net_range:
                    r0 = err.ERR_RANGE
                    goto .tx_post_r0
                end
                // Reject single-descriptor packets crossing a 4 KiB non-contiguous DmaBuf page boundary!
                t1 = a0
                t1 &= typ.PAGE_OFFSET_MASK
                t1 += a1
                movi @a2, typ.PAGE_SIZE
                if t1 >u a2 then
                    r0 = err.ERR_INVAL
                    goto .tx_post_r0
                end
                mem64[stack + frame.flen] = a1
                a2 = a0
                a2 >>= typ.PAGE_SHIFT
                a1 = mem64[t0 + DmaBufRec.start_page]
                a2 += a1
                t1 = mem64[t0 + DmaBufRec.pages_pa_va]
                t1 = mem64[t1 + a2 * 8]
                a0 &= typ.PAGE_OFFSET_MASK
                t1 += a0
                mem64[stack + frame.fpa] = t1

                t0 = mem16[ent + ipc.IoSubmitEntry.opcode]
                if t0 == ipc.IO_OP_NET_RX then
                    goto .do_net_rx
                end

                // ---- IO_OP_NET_TX: Dispatch to Intel e1000e or VirtIO-Net Q1 ----
                t0 = mem64[stack + frame.dr_s]
                t1:32 = mem32[t0 + lt.DevRec.backend]
                if t1:32 == NET_BACKEND_E1000E then
                    addr @t0, hw_drivers_ptr
                    t0 = mem64[t0]
                    if t0 == 0 then
                        r0 = err.ERR_UNSUPPORTED
                    else
                        t0 = mem64[t0 + lt.HwDriversTable.e1000e_tx]
                        if t0 == 0 then
                            r0 = err.ERR_UNSUPPORTED
                        else
                            a0 = mem64[stack + frame.fpa]
                            movi @t1, typ.RUBY_HHDM_BASE
                            a0 += t1
                            a1 = mem64[stack + frame.flen]
                            invoke_ind @t0 // advise:contract lt.cb_hw_e1000e_tx_fn
                        end
                    end
                    goto .tx_post_r0
                end

                // Zero 12-byte virtio_net_hdr at scratch_va[0..16) and clean to PoC for non-coherent ARM64 DMA
                t1 = mem64[t0 + lt.DevRec.scratch_va]
                a0 = 0
                mem64[t1 + 0] = a0
                mem64[t1 + 8] = a0
                a0 := t1
                a1 = 64
                a2 = 1
                invoke mmio.dma_cache_sync
                t0 = mem64[stack + frame.dr_s]

                // desc[0]: 12B virtio_net_hdr, desc[1]: Ethernet frame in DmaBuf (Q1 = vq[1])
                a0 = mem64[t0 + lt.DevRec.vq + lt.VirtqState.SIZE + lt.VirtqState.va]
                a1 = 0
                a2 = mem64[t0 + lt.DevRec.scratch_pa]
                a3 = 12
                a4 = VIRTQ_DESC_F_NEXT
                a5 = 1
                invoke virtio_desc_set

                a1 = 1
                a2 = mem64[stack + frame.fpa]
                a3 = mem64[stack + frame.flen]
                a4 = 0
                a5 = 0
                invoke virtio_desc_set

                a0 = mem64[stack + frame.dr_s]
                a1 = 1
                a2 = 0
                invoke virtio_vq_push_kick

                // Poll Q1 used.idx until TX completes (count=0: any advance from last_used!)
                a0 = mem64[stack + frame.dr_s]
                a1 = 1
                a2 = 0
                movi @a3, 500000
                invoke virtio_vq_wait_used

            .tx_post_r0:
                mem64[stack + frame.io_e] = r0
                if r0 == err.OK then
                    a1 = mem64[stack + frame.flen]
                    addr @t0, telem_net_tx_bytes
                    t1 = mem64[t0]
                    t1 += a1
                    mem64[t0] = t1
                    addr @t0, telem_net_tx_pkts
                    t1 = mem64[t0]
                    t1 += 1
                    mem64[t0] = t1
                end
                a0 = mem64[stack + frame.saved]
                invoke dev_lock_release

                a0 := pt_i
                a1 = mem64[ent + ipc.IoSubmitEntry.user_key]
                a2 := rid
                a3 = mem64[stack + frame.io_e]
                a4 = 0
                if a3 == err.OK then
                    a4 = mem64[stack + frame.flen]
                end
                a5 = ipc.PORT_EV_COMPLETE
                invoke port_post_completion_ev
                r0 = err.OK
                goto .done

            .do_net_rx:
                // ---- IO_OP_NET_RX: Post async 2-desc buffer on Q0 (completed by dev_poll_all!) ----
                t0 := sidx
                invoke session_slot
                a3:32 = mem32[t0 + DevSession.dev_idx]
                addr @t0, net_rx_slots
                a0 = 0
                while a0 <u MAX_NET_RX_SLOTS do
                    t1:32 = mem32[t0 + NetRxSlot.in_use]
                    if t1:32 == 0 then
                        t1 = 1
                        mem32[t0 + NetRxSlot.in_use] = t1:32
                        mem32[t0 + NetRxSlot.dev_idx] = a3:32
                        addr @t1, net_rx_dma
                        mem32[t1 + a0 * 4] = dma_i:32
                        addr @t1, net_rx_fpa
                        a1 = mem64[stack + frame.fpa]
                        mem64[t1 + a0 * 8] = a1
                        addr @t1, net_rx_flen
                        a1 = mem64[stack + frame.flen]
                        mem32[t1 + a0 * 4] = a1:32
                        t1 = mem64[stack + frame.pidx_s]
                        mem32[t0 + NetRxSlot.owner_proc] = t1:32
                        mem32[t0 + NetRxSlot.port_idx] = pt_i:32
                        t1 = a0
                        t1 <<= 1                        // t1 = head_desc = slot * 2 (preserved across virtio_desc_set!)
                        mem32[t0 + NetRxSlot.head_desc] = t1:32
                        a1 = mem64[ent + ipc.IoSubmitEntry.user_key]
                        mem64[t0 + NetRxSlot.user_key] = a1
                        mem64[t0 + NetRxSlot.req_id] = rid

                        // For Intel e1000e, dev_poll_all_body drains hardware RX ring into this slot!
                        a1 = mem64[stack + frame.dr_s]
                        a2:32 = mem32[a1 + lt.DevRec.backend]
                        if a2:32 == NET_BACKEND_E1000E then
                            a0 = mem64[stack + frame.saved]
                            invoke dev_lock_release
                            r0 = err.OK
                            goto .done
                        end

                        // Populate desc[head_desc] (12B hdr) & desc[head_desc+1] (DmaBuf) on Q0!
                        a4 = a0
                        a4 <<= 4
                        t0 = mem64[stack + frame.dr_s]
                        a2 = mem64[t0 + lt.DevRec.scratch_pa]
                        a2 += 0x100
                        a2 += a4
                        a0 = mem64[t0 + lt.DevRec.vq + lt.VirtqState.va]
                        a1 := t1
                        a3 = 12
                        a4 = VIRTQ_DESC_F_NEXT | VIRTQ_DESC_F_WRITE
                        a5 = t1
                        a5 += 1
                        invoke virtio_desc_set

                        a1 = t1
                        a1 += 1
                        a2 = mem64[stack + frame.fpa]
                        a3 = mem64[stack + frame.flen]
                        a4 = VIRTQ_DESC_F_WRITE
                        a5 = 0
                        invoke virtio_desc_set

                        a0 = mem64[stack + frame.dr_s]
                        a1 = 0
                        a2 := t1
                        invoke virtio_vq_push_kick

                        a0 = mem64[stack + frame.saved]
                        invoke dev_lock_release
                        r0 = err.OK
                        goto .done
                    end
                    t0 += NetRxSlot.SIZE
                    a0 += 1
                end
                r0 = err.ERR_AGAIN
                goto .tx_post_r0
            .done:
            end
            ret
        end
end
