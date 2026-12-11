// src/l4_dev/devices.asm — L4 DEV: PCIe, Modern VirtIO 1.x, DmaBuf/B5, BlockVolume, Display & Net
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
import "l1/rtc_rng.asm" as rtc_rng
import "l2/pmm.asm" as pmm
import "l2/vmm.asm" as vmm
import "l3/core.asm" as core

if_arch x86
    PCI_MMIO_BUMP_INIT = 0xc0000000
    PCI_HAS_LEGACY_PIO = 1
    DEV_IS_ARM64       = 0
    DEV_RESCHED_VEC    = tt.VEC_RESCHED_X64
    DEV_UART_IRQ_ID    = tt.VEC_COM1_X64
elseif_arch aarch64
    PCI_MMIO_BUMP_INIT = 0x10000000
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

VIRTIO_INPUT_CFG_EV_BITS  = 0x11
VIRTIO_INPUT_CFG_ABS_INFO = 0x12
EV_SYN                    = 0
EV_KEY                    = 1
EV_REL                    = 2
EV_ABS                    = 3
SYN_REPORT                = 0
SYN_DROPPED               = 3
REL_X                     = 0
REL_Y                     = 1
REL_WHEEL                 = 8
ABS_X                     = 0
ABS_Y                     = 1
BTN_LEFT                  = 0x110
BTN_RIGHT                 = 0x111
BTN_MIDDLE                = 0x112
IN_RING_CAP               = 256
IN_RING_MASK              = 255
IN_READ_MAX               = 16
MAX_VIN_DEVS              = 8

VIRTIO_CAP_COMMON_CFG    = 1
VIRTIO_CAP_NOTIFY_CFG    = 2
VIRTIO_CAP_ISR_CFG       = 3
VIRTIO_CAP_DEVICE_CFG    = 4

VIRTIO_ST_ACK            = 1
VIRTIO_ST_DRIVER         = 2
VIRTIO_ST_DRIVER_OK      = 4
VIRTIO_ST_FEATURES_OK    = 8

VIRTQ_SIZE               = 64               // 64 descs: desc@+0x000, avail@+0x400, used@+0x800 (fits in 1 4KiB page!)
VIRTQ_AVAIL_OFF          = 0x400
VIRTQ_AVAIL_IDX_OFF      = 0x402
VIRTQ_AVAIL_RING_OFF     = 0x404
VIRTQ_USED_OFF           = 0x800
VIRTQ_USED_IDX_OFF       = 0x802
VIRTQ_USED_RING_OFF      = 0x804
VIRTQ_DESC_F_NEXT        = 1
VIRTQ_DESC_F_WRITE       = 2

VIRTIO_BLK_T_IN          = 0
VIRTIO_BLK_T_OUT         = 1
VIRTIO_BLK_T_FLUSH       = 4
VIRTIO_BLK_T_DISCARD     = 11

MAX_DEV_SLOTS            = 64               // 1..63 (idx 0 unused)
MAX_PCI_RAW              = 32               // discovered PCIe endpoints for DEV_KIND_PCI_RAW
MAX_DMABUFS              = 128
MAX_DEV_SESSIONS         = 128              // per-open handle session recording lease_epoch!

// ---- Per-Queue VirtIO Ring State (32 bytes) ----
struct VirtqState, layout=c
    pa:           u64                       // +0x00 ring physical address
    va:           u64                       // +0x08 ring HHDM VA
    notify:       u32                       // +0x10 queue notify_off
    last_used:    u32                       // +0x14 last observed hardware used.idx
    avail_idx:    u32                       // +0x18 driver avail.idx
    pad:          u32                       // +0x1C
end
assert VirtqState.SIZE == 32

// ---- Internal Device Record (192 bytes) ----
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
    scratch_pa:   u64                       // +0xA0 4 KiB scratch page PA (blk req hdr/status or rng buf)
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

// ---- Kernel DmaBuf Record (72 bytes, OBJ_DMABUF handle points here!) ----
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
    pad_44:       u32                       // +0x44 reserved alignment pad
end
assert DmaBufRec.SIZE == 72

MAX_DISP_BACKINGS        = 64
struct DispBacking, layout=c
    in_use:       u32                       // +0x00
    vmo_idx:      u32                       // +0x04
    backing_id:   u64                       // +0x08
    pages_pa_va:  u64                       // +0x10
    size_bytes:   u64                       // +0x18
end
assert DispBacking.SIZE == 32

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

// ---- Discovered PCIe Endpoint Record for Userspace Microdrivers (176 bytes) ----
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
end
assert PciRawRec.SIZE == 176

region rodata
    str_dev_blk:  byte "[DEV] Modern VirtIO-Blk online (cap_sectors=", 0
    str_dev_rng:  byte "[DEV] Modern VirtIO-Rng online\n", 0
    str_dev_net:  byte "[DEV] Modern VirtIO-Net online\n", 0
    str_dev_gpu:  byte "[DEV] Modern VirtIO-GPU online\n", 0
    str_dev_gop:  byte "[DEV] UEFI GOP Display online\n", 0
    str_dev_vin:  byte "[DEV] Modern VirtIO-Input keyboard online\n", 0
    str_dev_vptr: byte "[DEV] Modern VirtIO-Input pointer online\n", 0
    str_dev_ps2:  byte "[DEV] PS/2 i8042 keyboard online\n", 0
    str_dev_ps2_aux: byte "[DEV] PS/2 i8042 AUX mouse online\n", 0
    str_dev_nvme: byte "[DEV] Bare-metal NVMe online (cap_sectors=", 0
    str_dev_xhci: byte "[DEV] Bare-metal xHCI USB 3.0 online (hid_devs=", 0
    str_dev_e1000e: byte "[DEV] Bare-metal Intel e1000e online\n", 0
    str_dev_hw_rng: byte "[DEV] Bare-metal CSPRNG RNG online\n", 0
    str_rparen:   byte ")\n", 0

    // Linux evdev keycode (0..127) -> USB HID Keyboard/Keypad Usage Page 0x07 (0 = unmapped)
    evdev_to_hid_tbl:
        byte 0x00, 0x29, 0x1e, 0x1f, 0x20, 0x21, 0x22, 0x23
        byte 0x24, 0x25, 0x26, 0x27, 0x2d, 0x2e, 0x2a, 0x2b
        byte 0x14, 0x1a, 0x08, 0x15, 0x17, 0x1c, 0x18, 0x0c
        byte 0x12, 0x13, 0x2f, 0x30, 0x28, 0xe0, 0x04, 0x16
        byte 0x07, 0x09, 0x0a, 0x0b, 0x0d, 0x0e, 0x0f, 0x33
        byte 0x34, 0x35, 0xe1, 0x31, 0x1d, 0x1b, 0x06, 0x19
        byte 0x05, 0x11, 0x10, 0x36, 0x37, 0x38, 0xe5, 0x55
        byte 0xe2, 0x2c, 0x39, 0x3a, 0x3b, 0x3c, 0x3d, 0x3e
        byte 0x3f, 0x40, 0x41, 0x42, 0x43, 0x53, 0x47, 0x5f
        byte 0x60, 0x61, 0x56, 0x5c, 0x5d, 0x5e, 0x57, 0x59
        byte 0x5a, 0x5b, 0x62, 0x63, 0x00, 0x00, 0x64, 0x44
        byte 0x45, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
        byte 0x58, 0xe4, 0x54, 0x46, 0xe6, 0x00, 0x4a, 0x52
        byte 0x4b, 0x50, 0x4f, 0x4d, 0x51, 0x4e, 0x49, 0x4c
        byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
        byte 0x00, 0x00, 0x00, 0x00, 0x00, 0xe3, 0xe7, 0x00

    // USB HID modifier 0xE0..0xE7 -> bit mask in in_mod_bits
    hid_mod_bit_tbl:
        byte 0x04, 0x01, 0x10, 0x40, 0x08, 0x02, 0x20, 0x80

    // PS/2 E0 Set-1 make code (0x00..0x5F) -> Linux evdev keycode (0 = unmapped)
    ps2_e0_to_evdev_tbl:
        byte 0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0
        byte 0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   96,  97,  0,   0
        byte 0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0
        byte 0,   0,   0,   0,   0,   98,  0,   99,  100, 0,   0,   0,   0,   0,   0,   0
        byte 0,   0,   0,   0,   0,   0,   0,   102, 103, 104, 0,   105, 0,   106, 0,   107
        byte 108, 109, 110, 111, 0,   0,   0,   0,   0,   0,   0,   125, 126, 0,   0,   0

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
    dev_count:         reserve u32
    dev_blk_idx:       reserve u32
    dev_rng_idx:       reserve u32
    dev_net_idx:       reserve u32
    dev_disp_idx:      reserve u32
    dev_in_idx:        reserve u32
    dev_vin_idx:       reserve u32          // first VirtIO-Input DevRec idx (compat)
    dev_vin_cnt:       reserve u32          // count of active VirtIO-Input devices (0..MAX_VIN_DEVS)
    dev_vin_devs:      reserve u32[MAX_VIN_DEVS] // DevRec indices for keyboard + tablet/mouse in any PCI order
    vin_abs_min_x:     reserve u32[MAX_VIN_DEVS]
    vin_abs_max_x:     reserve u32[MAX_VIN_DEVS]
    vin_abs_min_y:     reserve u32[MAX_VIN_DEVS]
    vin_abs_max_y:     reserve u32[MAX_VIN_DEVS]
    in_lease_sidx:     reserve u32          // session idx holding active DEV_KIND_INPUT lease (0 if none)
    ptr_dx:            reserve u32          // signed i32 accumulated relative X in current SYN_REPORT frame
    ptr_dy:            reserve u32          // signed i32 accumulated relative Y in current SYN_REPORT frame
    ptr_abs_x:         reserve u32          // latest scaled 0..32767 absolute X
    ptr_abs_y:         reserve u32          // latest scaled 0..32767 absolute Y
    ptr_has_abs:       reserve u32
    ptr_has_rel:       reserve u32
    ptr_wheel:         reserve u32          // signed i32 wheel delta in current SYN_REPORT frame
    ptr_btn_cnt:       reserve u32          // queued button edges (0..4) before SYN_REPORT
    ptr_btn_code:      reserve u8[4]
    ptr_btn_down:      reserve u8[4]
    ps2_present:       reserve u32          // 1 if x86 i8042 PS/2 keyboard initialized
    ps2_e0:            reserve u32          // 1 if previous PS/2 byte was 0xE0
    ps2_e1_rem:        reserve u32          // remaining bytes to swallow in 0xE1 Pause sequence
    dev_last_quar_pa:  reserve u64          // records last quarantined PA for B5 verification
    devs_pool:         reserve u8[MAX_DEV_SLOTS * DevRec.SIZE]
    pci_raw_count:     reserve u32
    pci_raw_pad:       reserve u32
    pci_raw_pool:      reserve u8[MAX_PCI_RAW * PciRawRec.SIZE]
    sessions_pool:     reserve u8[MAX_DEV_SESSIONS * DevSession.SIZE]
    dmabufs_pool:      reserve u8[MAX_DMABUFS * DmaBufRec.SIZE]
    // Per-probe BAR VA cache (6 BARs)
    probe_bar_va:      reserve u64[6]
    // Display backing & Input overflow state
    disp_next_bid:     reserve u64
    disp_gpu_att_pa:   reserve u64
    disp_gpu_att_va:   reserve u64
    disp_gpu_att_bid:  reserve u64
    disp_gpu_inited:   reserve u32
    in_paused:         reserve u32
    in_epoch:          reserve u64
    in_dropped:        reserve u32
    in_btn_mask:       reserve u32
    in_mods:           reserve u32
    in_ovf_pending:    reserve u32
    in_mod_bits:       reserve u32          // private L/R modifier bits 0..7 + CapsLock bit 8
    in_seq:            reserve u64
    in_ring_head:      reserve u32
    in_ring_tail:      reserve u32
    in_key_bitmap:     reserve u32[7]
    in_src_bm0:        reserve u32[7]       // per-source held HID bitmap: VirtIO-Input
    in_src_bm1:        reserve u32[7]       // per-source held HID bitmap: PS/2 i8042
    in_src_bm2:        reserve u32[7]       // per-source held HID bitmap: xHCI USB HID
    in_ring:           reserve u8[IN_RING_CAP * devt.InputEvent.SIZE]
    disp_backings:     reserve u8[MAX_DISP_BACKINGS * DispBacking.SIZE]
    disp_backing_own:  reserve u32[MAX_DISP_BACKINGS]
    net_rx_slots:      reserve u8[MAX_NET_RX_SLOTS * NetRxSlot.SIZE]
    net_rx_dma:        reserve u32[MAX_NET_RX_SLOTS]
    net_rx_fpa:        reserve u64[MAX_NET_RX_SLOTS]
    net_rx_flen:       reserve u32[MAX_NET_RX_SLOTS]
    dev_ext_irq_total: reserve u64          // total external hardware IRQs handled by dev_on_ext_irq
    dev_irq_pending:   reserve u32          // atomic flag set when dev_on_ext_irq saw dev_lock contended
    dev_irq_enabled:   reserve u32          // 1 once any hardware device IRQ is active
    pci_next_msi_vec:  reserve u32          // next x86_64 PCI MSI/MSI-X vector (64..127)
    pci_irq_pad:       reserve u32
    hw_drivers_ptr:    reserve u64          // L5-registered HwDriversTable* (NVMe, xHCI, e1000e)
    nvme_online:       reserve u32          // 1 when bare-metal NVMe controller is online
    xhci_online:       reserve u32          // 1 when bare-metal xHCI USB 3.0 controller is online
    e1000e_online:     reserve u32          // 1 when bare-metal Intel e1000e NIC is online
    ps2_aux_present:   reserve u32          // 1 when x86 PS/2 AUX mouse is online
    ps2_aux_idx:       reserve u32          // current byte index (0..2) in 3-byte PS/2 mouse packet
    ps2_aux_btn:       reserve u32          // previous PS/2 mouse button state (bits 0..2)
    ps2_aux_pkt:       reserve u8[4]        // 3-byte PS/2 mouse packet accumulator
    xhci_prev_btn:     reserve u32          // previous xHCI USB boot mouse button state (bits 0..2)
    xhci_prev_kbd:     reserve u8[8]        // previous 8-byte xHCI USB boot keyboard report
    xhci_rep_buf:      reserve u8[16]       // scratch 16-byte xHCI report buffer (guarded by dev_lock)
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
            movi @t1, DevRec.SIZE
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
                    mem32[t0 + DevRec.kind] = knd:32
                    t1 = 1
                    mem32[t0 + DevRec.in_use] = t1:32
                    mem64[t0 + DevRec.lease_epoch] = t1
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
                    // Unassigned BAR: assign naturally-aligned MMIO PA from firmware-probed bump cursor
                    addr @t0, pci_mmio_bump
                    pa = mem64[t0]
                    t1 = bsz
                    t1 -= 1
                    pa += t1
                    // align down: pa = pa - (pa & (bsz-1))
                    t1 &= pa
                    pa -= t1
                    t1 = pa
                    t1 += bsz
                    mem64[t0] = t1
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
            .done:
            end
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

                            // If VirtIO, set config_msix_vector (+0x10) = NO_VECTOR (0xFFFF); queue vectors set to 0 in virtio_setup_vq
                            t0 = mem64[stack + frame.is_v]
                            if t0 ~= 0 then
                                a0 = mem64[stack + frame.cva]
                                if a0 ~= 0 then
                                    a0 += 0x10
                                    movi @a1, 0xffff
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
                mem32[dr + DevRec.reset_caps] = r0:32
                t0 = r1
                t0 &= 0xffff
                mem16[dr + DevRec.flr_cap_off] = t0
                t0 = r1
                t0 >>= 16
                t0 &= 0xffff
                mem16[dr + DevRec.pm_cap_off] = t0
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

                    // Assign unassigned MMIO BAR from firmware-probed pci_mmio_bump (naturally aligned, <= 64 MiB)
                    t0 = mem64[stack + frame.bsz]
                    if t0 ~= 0 then
                        if bpa == 0 then
                            movi @t1, 0x04000000
                            if t0 <=u t1 then
                                a2 := t0
                                movi @t1, typ.PAGE_SIZE
                                if a2 <u t1 then
                                    a2 := t1
                                end
                                addr @t0, pci_mmio_bump
                                bpa = mem64[t0]
                                t1 = a2
                                t1 -= 1
                                bpa += t1
                                t1 &= bpa
                                bpa -= t1
                                t1 = bpa
                                t1 += a2
                                mem64[t0] = t1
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
                    t1:32 = mem32[t0 + DevRec.in_use]
                    if t1:32 ~= 0 then
                        t1:32 = mem32[t0 + DevRec.kind]
                        if t1:32 ~= devt.DEV_KIND_PCI_RAW then
                            t1:32 = mem32[t0 + DevRec.bdf]
                            if t1:32 == bdf:32 then
                                mem32[rec + PciRawRec.kernel_didx] = bpa:32
                                t1:32 = mem32[t0 + DevRec.irq_mode]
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

    // pci_raw_release_owner_locked(arg0=sidx) — releases any exclusive raw PCIe claim held by closing DevSession sidx
    align 4
    contract pci_raw_release_owner_locked
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 128
        stack_net 0
    end
    pci_raw_release_owner_locked:
        do
            let in_sidx @ abi.arg0
            let sidx @ abi.s0, i @ abi.s1, cnt @ abi.s2, rec @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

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

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                rec = in_rec
                rdidx = in_rdidx
                sidx = in_sidx
                bdf:32 = mem32[rec + PciRawRec.bdf]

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
                    t1:32 = mem32[kdr + DevRec.in_use]
                    if t1:32 ~= 0 then
                        t1:32 = mem32[kdr + DevRec.offlined]
                        if t1:32 == 0 then
                            // Invalidate active kernel leases
                            t1 = mem64[kdr + DevRec.lease_epoch]
                            t1 += 1
                            mem64[kdr + DevRec.lease_epoch] = t1
                            // Halt VirtIO DMA if VirtIO-backed
                            t1 = mem64[kdr + DevRec.common_va]
                            if t1 ~= 0 then
                                a0 = t1
                                a0 += 0x14
                                a1 = 0
                                invoke mmio.mmio_write8
                                movi @a2, 100000
                                while a2 ~= 0 do
                                    a0 = mem64[kdr + DevRec.common_va]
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
                            mem64[kdr + DevRec.isr_va] = t1
                            t1 = 1
                            mem32[kdr + DevRec.offlined] = t1:32
                            // Clear bare-metal online flags if detached device was NVMe / e1000e
                            t0:32 = mem32[kdr + DevRec.kind]
                            t1:32 = mem32[kdr + DevRec.backend]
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

                // 2. Run hardware quiesce & reset ladder on raw_didx (FLR / PM D3hot->D0 + BAR restore)
                a0 := rdidx
                a1 = 0
                invoke dev_quiesce_reset_locked
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end

                // 3. Route PCI IRQ (MSI/MSI-X on x86_64; GIC SPI on aarch64) if not already routed
                t0:32 = mem32[rec + PciRawRec.irq_vec]
                if t0:32 == 0 then
                    addr @t0, pci_next_msi_vec
                    a1:32 = mem32[t0]
                    if a1 <u tt.VEC_PCI_MSI_BASE_X64 then
                        a1 = tt.VEC_PCI_MSI_BASE_X64
                    end
                    t1 = a1
                    t1 += 1
                    if t1 >u tt.VEC_EXT_MAX_X64 then
                        t1 = tt.VEC_PCI_MSI_BASE_X64
                    end
                    mem32[t0] = t1:32
                    a0 := bdf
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
                t0 += DevRec.vq
                t0 += dr                                // &dr.vq[qi]
                t1:32 = mem32[t0 + VirtqState.avail_idx]
                t1 += delta
                t1 &= 0xffff
                mem32[t0 + VirtqState.avail_idx] = t1:32
                a0 = mem64[t0 + VirtqState.va]
                mem16[a0 + VIRTQ_AVAIL_IDX_OFF] = t1
                // Non-coherent ARM64 DMA sync: clean desc + avail ring (2 KiB) to PoC before doorbell!
                a1 = VIRTQ_USED_OFF
                a2 = 1                                  // FOR_DEV
                invoke mmio.dma_cache_sync
                // Ring notify doorbell: notify_va + vq[qi].notify * notify_mult
                t0 = qi
                t0 <<= 5
                t0 += DevRec.vq
                t0 += dr
                t0:32 = mem32[t0 + VirtqState.notify]
                t1:32 = mem32[dr + DevRec.notify_mult]
                t0 *= t1
                t1 = mem64[dr + DevRec.notify_va]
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
        stack_max 64
        stack_net 0
    end
    virtio_vq_push_kick:
        do
            let dr @ abi.arg0, qi @ abi.arg1, head @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                t0 = qi
                t0 <<= 5
                t0 += DevRec.vq
                t0 += dr
                t1:32 = mem32[t0 + VirtqState.avail_idx]
                t1 &= (VIRTQ_SIZE - 1)
                t0 = mem64[t0 + VirtqState.va]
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
                t0 += DevRec.vq
                t0 += in_dr                             // &dr.vq[qi]
                vqs := t0
                qva = mem64[vqs + VirtqState.va]
                cnt = in_cnt
                lim = in_lim
                exp:32 = mem32[vqs + VirtqState.last_used]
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
                            mem32[vqs + VirtqState.last_used] = t0:32
                            r0 = err.OK
                            goto .done
                        end
                    else
                        if t0 == exp then
                            mem32[vqs + VirtqState.last_used] = exp:32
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
                t0 += DevRec.vq
                t0 += in_dr                             // &dr.vq[qi]
                vqs := t0
                qva = mem64[vqs + VirtqState.va]
                a0 = qva
                a0 += VIRTQ_USED_OFF
                a1 = 0x800
                a2 = 2                                  // FOR_CPU
                invoke mmio.dma_cache_sync
                t0 = mem16[qva + VIRTQ_USED_IDX_OFF]
                t1:32 = mem32[vqs + VirtqState.last_used]
                if t0 == t1 then
                    movi @r0, 0xffffffff
                    r1 = 0
                else
                    t0 = t1
                    t0 &= (VIRTQ_SIZE - 1)
                    t0 <<= 3
                    t1 += 1
                    t1 &= 0xffff
                    mem32[vqs + VirtqState.last_used] = t1:32
                    qva += VIRTQ_USED_RING_OFF
                    qva += t0
                    r0:32 = mem32[qva + 0]
                    r1:32 = mem32[qva + 4]
                end
            end
            ret
        end

    // virtio_input_cfg_select(arg0=devcfg_va, arg1=select, arg2=subsel) -> ret0=size
    align 4
    contract virtio_input_cfg_select
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.ret0, abi.t0, flags
        stack_max 16
        stack_net 0
    end
    virtio_input_cfg_select:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0
            frame save abi.lr, align 16
                t0 := a0
                invoke mmio.mmio_write8
                a0 = t0
                a0 += 1
                a1 := a2
                invoke mmio.mmio_write8
                a0 = t0
                a0 += 2
                invoke mmio.mmio_read8
            end
            ret
        end

    // virtio_input_has_bit(arg0=devcfg_va, arg1=ev_type, arg2=bit_idx) -> ret0=1 if EV_BITS bit set, else 0
    align 4
    contract virtio_input_has_bit
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 48
        stack_net 0
    end
    virtio_input_has_bit:
        do
            let dc @ abi.s0, bidx @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                dc = a0
                bidx = a2
                a2 := a1                                // subsel = ev_type
                a1 = VIRTIO_INPUT_CFG_EV_BITS
                invoke virtio_input_cfg_select
                t0 = bidx
                t0 >>= 3                                // byte_idx = bit_idx >> 3
                if r0 <=u t0 then
                    r0 = 0
                else
                    a0 = dc
                    a0 += 8
                    a0 += t0
                    invoke mmio.mmio_read8
                    t1 = bidx
                    t1 &= 7
                    addr @t0, bit32_lut
                    t0:32 = mem32[t0 + t1 * 4]
                    r0 &= t0
                    if r0 ~= 0 then
                        r0 = 1
                    end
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
            let dr @ abi.s0, qi @ abi.s1, cva @ abi.s2, qpa @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                dr = in_dr
                qi = in_q
                cva = mem64[dr + DevRec.common_va]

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
                a0:32 = mem32[dr + DevRec.irq_mode]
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
                a0 += DevRec.vq
                a0 += dr
                movi @t0, typ.RUBY_HHDM_BASE
                t0 += qpa
                mem64[a0 + VirtqState.pa] = qpa
                mem64[a0 + VirtqState.va] = t0
                mem32[a0 + VirtqState.notify] = t1:32
                t1 = 0
                mem32[a0 + VirtqState.last_used] = t1:32
                mem32[a0 + VirtqState.avail_idx] = t1:32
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
                                mem64[dr + DevRec.common_va] = t0
                            when VIRTIO_CAP_NOTIFY_CFG then
                                mem64[dr + DevRec.notify_va] = t0
                                a0 := pdev
                                a1 = cap_off
                                a1 += 16
                                invoke pci_cfg_read32
                                mem32[dr + DevRec.notify_mult] = r0:32
                            when VIRTIO_CAP_ISR_CFG then
                                mem64[dr + DevRec.isr_va] = t0
                            when VIRTIO_CAP_DEVICE_CFG then
                                mem64[dr + DevRec.devcfg_va] = t0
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
                cap_off = mem64[dr + DevRec.common_va]  // reuse cap_off (abi.s3) as common_va!
                if cap_off == 0 then
                    goto .fail
                end
                t1 = mem64[dr + DevRec.notify_va]
                if t1 == 0 then
                    goto .fail
                end

                // For VirtIO-Input (0x1052), classify by EV_BITS: 1=keyboard (KEY_A=30), 2=tablet (ABS_X=0), 3=mouse (REL_X=0)!
                if dkind == devt.DEV_KIND_INPUT then
                    t1 = mem64[dr + DevRec.devcfg_va]
                    if t1 == 0 then
                        goto .fail
                    end
                    a3 = 0                              // detected subtype: 1=kbd, 2=tablet, 3=mouse
                    a0 := t1
                    a1 = EV_KEY
                    a2 = 30
                    invoke virtio_input_has_bit
                    if r0 ~= 0 then
                        a3 = 1
                    else
                        a0 = mem64[dr + DevRec.devcfg_va]
                        a1 = EV_ABS
                        a2 = 0
                        invoke virtio_input_has_bit
                        if r0 ~= 0 then
                            a3 = 2
                        else
                            a0 = mem64[dr + DevRec.devcfg_va]
                            a1 = EV_REL
                            a2 = 0
                            invoke virtio_input_has_bit
                            if r0 ~= 0 then
                                a3 = 3
                            end
                        end
                    end
                    if a3 == 0 then
                        goto .fail
                    end
                    mem32[dr + DevRec.aux2] = a3:32     // store subtype (1=kbd, 2=tablet, 3=mouse)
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

                // 3. Negotiate VIRTIO_F_VERSION_1 (feature word 1, bit 0) + low word 0 features
                a0 := cap_off
                a1 = 1
                invoke mmio.mmio_write32                // device_feature_select = 1
                a0 = cap_off
                a0 += 0x04
                invoke mmio.mmio_read32                 // device_feature
                r0 &= 1
                if r0 == 0 then
                    goto .fail
                end
                a0 = cap_off
                a0 += 0x08
                a1 = 1
                invoke mmio.mmio_write32                // driver_feature_select = 1
                a0 = cap_off
                a0 += 0x0c
                a1 = 1
                invoke mmio.mmio_write32                // driver_feature = VERSION_1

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
                end
                mem32[dr + DevRec.aux0] = t0:32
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
                addr @t0, pci_next_msi_vec
                a1:32 = mem32[t0]
                if a1 <u tt.VEC_PCI_MSI_BASE_X64 then
                    a1 = tt.VEC_PCI_MSI_BASE_X64
                end
                t1 = a1
                t1 += 1
                if t1 >u tt.VEC_EXT_MAX_X64 then
                    t1 = tt.VEC_PCI_MSI_BASE_X64
                end
                mem32[t0] = t1:32
                a0 := pdev
                a2 = 1
                a3 := cap_off
                invoke pci_setup_interrupt
                mem32[dr + DevRec.irq_mode] = r0:32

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
                mem64[dr + DevRec.scratch_pa] = r0
                movi @t0, typ.RUBY_HHDM_BASE
                t0 += r0
                mem64[dr + DevRec.scratch_va] = t0

                // For VirtIO-Input: pre-post all 64 writable 8-byte event descriptors in Q0 BEFORE DRIVER_OK!
                if dkind == devt.DEV_KIND_INPUT then
                    a0 = mem64[dr + DevRec.vq + VirtqState.va]
                    a2 = mem64[dr + DevRec.scratch_pa]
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
                    mem32[dr + DevRec.vq + VirtqState.avail_idx] = t0:32
                    t0 = 0
                    mem32[dr + DevRec.vq + VirtqState.last_used] = t0:32
                end

                // 7. Set DRIVER_OK
                a0 = cap_off
                a0 += 0x14
                a1 = VIRTIO_ST_ACK | VIRTIO_ST_DRIVER | VIRTIO_ST_FEATURES_OK | VIRTIO_ST_DRIVER_OK
                invoke mmio.mmio_write8

                // Populate DevRec metadata & read device-specific config
                t0 = 1
                mem32[dr + DevRec.in_use] = t0:32
                mem32[dr + DevRec.kind] = dkind:32
                t0 = mem64[stack + frame.vd_s]
                mem32[dr + DevRec.vendor_dev] = t0:32
                mem32[dr + DevRec.bdf] = pdev:32
                t0 = 1
                mem64[dr + DevRec.lease_epoch] = t0
                a0 := dr
                a1 := pdev
                a2 = devt.PCI_RESET_CAP_SOFT
                invoke dev_record_pci_reset_caps

                match dkind
                when devt.DEV_KIND_BLK then
                    a0 = mem64[dr + DevRec.devcfg_va]
                    invoke mmio.mmio_read64             // capacity in 512B sectors
                    mem64[stack + frame.boff] = r0
                    t1 = r0
                    t1 <<= 9                            // bytes
                    mem64[dr + DevRec.cap_bytes] = t1
                    t1 = devt.BLOCK_SECTOR_BYTES
                    mem32[dr + DevRec.block_bytes] = t1:32
                    addr @t1, dev_blk_idx
                    t1:32 = mem32[t1]
                    if t1:32 == 0 then
                        addr @a0, dev_blk_idx
                        mem32[a0] = didx:32
                    end
                    addr @a0, str_dev_blk
                    invoke serial.write_cstr
                    a0 = mem64[stack + frame.boff]
                    invoke serial.write_i64_dec
                    addr @a0, str_rparen
                    invoke serial.write_cstr
                when devt.DEV_KIND_RNG then
                    addr @a0, dev_rng_idx
                    mem32[a0] = didx:32
                    addr @a0, str_dev_rng
                    invoke serial.write_cstr
                when devt.DEV_KIND_NET then
                    // Read 6-byte MAC from device_cfg[0..5]
                    a0 = mem64[dr + DevRec.devcfg_va]
                    invoke mmio.mmio_read32
                    mem32[dr + DevRec.aux1] = r0:32
                    a0 = mem64[dr + DevRec.devcfg_va]
                    a0 += 4
                    invoke mmio.mmio_read16
                    mem32[dr + DevRec.aux2] = r0:32
                    t0 = 1500
                    mem64[dr + DevRec.cap_bytes] = t0
                    addr @a0, dev_net_idx
                    mem32[a0] = didx:32
                    addr @a0, str_dev_net
                    invoke serial.write_cstr
                when devt.DEV_KIND_DISPLAY then
                    // Query VirtIO-GPU native scanout mode via GET_DISPLAY_INFO (0x0100), fallback 640x480
                    a0 := dr
                    a1 = 0x0100
                    invoke virtio_gpu_prep_cmd
                    a0 := dr
                    a1 = 24
                    a2 = 408
                    a3 = 0
                    invoke virtio_gpu_cmd_locked
                    t0 = 640
                    t1 = 480
                    if r0 == err.OK then
                        a1 = mem64[dr + DevRec.scratch_va]
                        a1 += 0x200
                        a0:32 = mem32[a1 + 0]
                        movi @t0, 0x1101
                        if a0:32 == t0:32 then              // VIRTIO_GPU_RESP_OK_DISPLAY_INFO
                            t0 = 640
                            a0:32 = mem32[a1 + 40]          // pmodes[0].enabled
                            if a0:32 ~= 0 then
                                a0:32 = mem32[a1 + 32]      // pmodes[0].r.width
                                a2:32 = mem32[a1 + 36]      // pmodes[0].r.height
                                if a0 >=u 640 then
                                    if a2 >=u 480 then
                                        t0 := a0
                                        t0 *= a2
                                        t0 <<= 2
                                        movi @a1, devt.DISP_MAX_PAGES * typ.PAGE_SIZE
                                        if t0 <=u a1 then
                                            t0 := a0
                                            t1 := a2
                                        else
                                            t0 = 640
                                            t1 = 480
                                        end
                                    end
                                end
                            end
                        else
                            t0 = 640
                        end
                    end
                    mem32[dr + DevRec.block_bytes] = t0:32
                    mem32[dr + DevRec.aux0] = t1:32
                    a0 := t0
                    a0 <<= 2
                    mem32[dr + DevRec.aux1] = a0:32
                    a0 *= t1
                    mem64[dr + DevRec.cap_bytes] = a0
                    t0 = 32
                    mem32[dr + DevRec.aux2] = t0:32
                    addr @a0, dev_disp_idx
                    mem32[a0] = didx:32
                    addr @a0, str_dev_gpu
                    invoke serial.write_cstr
                when devt.DEV_KIND_INPUT then
                    // Kick Q0 so host device can start delivering events immediately!
                    a0 := dr
                    a1 = 0
                    a2 = 0
                    invoke virtio_vq_commit_kick
                    addr @t1, dev_vin_idx
                    t1:32 = mem32[t1]
                    if t1:32 == 0 then
                        addr @a0, dev_vin_idx
                        mem32[a0] = didx:32
                    end
                    addr @a2, dev_vin_cnt
                    t0:32 = mem32[a2]
                    if t0 <u MAX_VIN_DEVS then
                        addr @t1, dev_vin_devs
                        mem32[t1 + t0 * 4] = didx:32
                        // Default ABS axis range 0..32767; query ABS_INFO (0x12) for tablet subtype (aux2==2)
                        a0 = 0
                        addr @t1, vin_abs_min_x
                        mem32[t1 + t0 * 4] = a0:32
                        addr @t1, vin_abs_min_y
                        mem32[t1 + t0 * 4] = a0:32
                        movi @a0, 32767
                        addr @t1, vin_abs_max_x
                        mem32[t1 + t0 * 4] = a0:32
                        addr @t1, vin_abs_max_y
                        mem32[t1 + t0 * 4] = a0:32
                        a1:32 = mem32[dr + DevRec.aux2]
                        if a1:32 == 2 then
                            // Query ABS_X (axis=0) & ABS_Y (axis=1)
                            a3 = 0
                            while a3 <u 2 do
                                a0 = mem64[dr + DevRec.devcfg_va]
                                a1 = VIRTIO_INPUT_CFG_ABS_INFO
                                a2 := a3
                                invoke virtio_input_cfg_select
                                if r0 >=u 8 then
                                    a0 = mem64[dr + DevRec.devcfg_va]
                                    a0 += 8
                                    invoke mmio.mmio_read32
                                    a2 := r0
                                    a0 = mem64[dr + DevRec.devcfg_va]
                                    a0 += 12
                                    invoke mmio.mmio_read32
                                    if r0 >u a2 then
                                        addr @t1, dev_vin_cnt
                                        t0:32 = mem32[t1]
                                        if a3 == 0 then
                                            addr @t1, vin_abs_min_x
                                            mem32[t1 + t0 * 4] = a2:32
                                            addr @t1, vin_abs_max_x
                                            mem32[t1 + t0 * 4] = r0:32
                                        else
                                            addr @t1, vin_abs_min_y
                                            mem32[t1 + t0 * 4] = a2:32
                                            addr @t1, vin_abs_max_y
                                            mem32[t1 + t0 * 4] = r0:32
                                        end
                                    end
                                end
                                a3 += 1
                            end
                        end
                        addr @a2, dev_vin_cnt
                        t0:32 = mem32[a2]
                        t0 += 1
                        mem32[a2] = t0:32
                    end
                    a1:32 = mem32[dr + DevRec.aux2]
                    if a1:32 == 1 then
                        addr @a0, str_dev_vin
                    else
                        addr @a0, str_dev_vptr
                    end
                    invoke serial.write_cstr
                end

                addr @t0, dev_count
                mem32[t0] = didx:32
                r0 := didx
                goto .done
            .fail:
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

                // Allocate next x86 MSI vector and wire PCI interrupt (MSI-X / MSI / aarch64 GIC SPI)
                addr @t0, pci_next_msi_vec
                a1:32 = mem32[t0]
                if a1 <u tt.VEC_PCI_MSI_BASE_X64 then
                    a1 = tt.VEC_PCI_MSI_BASE_X64
                end
                t1 = a1
                t1 += 1
                if t1 >u tt.VEC_EXT_MAX_X64 then
                    t1 = tt.VEC_PCI_MSI_BASE_X64
                end
                mem32[t0] = t1:32
                a0 := bdf
                a2 = 0
                a3 = 0
                invoke pci_setup_interrupt
                mem64[stack + frame.irq_m] = r0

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
                        mem32[r1 + DevRec.vendor_dev] = vd:32
                        mem32[r1 + DevRec.bdf] = bdf:32
                        t0 = BLK_BACKEND_NVME
                        mem32[r1 + DevRec.backend] = t0:32
                        t0 = mem64[stack + frame.irq_m]
                        mem32[r1 + DevRec.irq_mode] = t0:32
                        t0 = mem64[stack + frame.cap_s]
                        t0 <<= 9
                        mem64[r1 + DevRec.cap_bytes] = t0
                        t0 = devt.BLOCK_SECTOR_BYTES
                        mem32[r1 + DevRec.block_bytes] = t0:32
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
                    addr @a0, str_dev_nvme
                    invoke serial.write_cstr
                    a0 = mem64[stack + frame.cap_s]
                    invoke serial.write_i64_dec
                    addr @a0, str_rparen
                    invoke serial.write_cstr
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
                    addr @t0, xhci_online
                    t1 = 1
                    mem32[t0] = t1:32

                    if_arch x86
                        test @saved_irq, (1 << 9)
                        jz .xhci_irq_restored
                        sti
                    .xhci_irq_restored:
                    elseif_arch aarch64
                        msr daif, @saved_irq
                    end

                    addr @a0, str_dev_xhci
                    invoke serial.write_cstr
                    a0 = mem64[stack + frame.cap_s]
                    invoke serial.write_i64_dec
                    addr @a0, str_rparen
                    invoke serial.write_cstr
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
                        mem32[r1 + DevRec.vendor_dev] = vd:32
                        mem32[r1 + DevRec.bdf] = bdf:32
                        t0 = NET_BACKEND_E1000E
                        mem32[r1 + DevRec.backend] = t0:32
                        t0 = mem64[stack + frame.irq_m]
                        mem32[r1 + DevRec.irq_mode] = t0:32
                        t0 = 1500
                        mem64[r1 + DevRec.cap_bytes] = t0
                        addr_stack @a3, frame.mac_buf
                        t0:32 = mem32[a3 + 0]
                        mem32[r1 + DevRec.aux1] = t0:32
                        t0 = mem16[a3 + 4]
                        mem32[r1 + DevRec.aux2] = t0:32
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
                    addr @a0, str_dev_e1000e
                    invoke serial.write_cstr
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

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(fn_i: u64, bdf_s: u64, bus_start: u64, bus_end: u64, bus_limit: u64, ecam_acpi: u64), align 16
                boot = in_boot
                addr @a0, dev_lock
                invoke lck.lock_init

                // Configure PCIe ECAM & MMIO bump base from firmware-probed PlatformInfo (MCFG / FDT)
                invoke plat.plat_get_info
                t0 := r0
                a0 = mem64[t0 + pt.PlatformInfo.pci_mmio_base]
                if a0 == 0 then
                    movi @a0, PCI_MMIO_BUMP_INIT
                end
                addr @t1, pci_mmio_bump
                mem64[t1] = a0

                t1 = 0
                mem64[stack + frame.ecam_acpi] = t1
                a1 = mem64[t0 + pt.PlatformInfo.flags]
                a1 &= pt.PLAT_F_ECAM
                a2 = mem64[t0 + pt.PlatformInfo.ecam_pa]
                if a1 ~= 0 then
                    if a2 ~= 0 then
                        addr @t1, pci_ecam_pa
                        mem64[t1] = a2
                        a0 = 1
                        addr @t1, pci_ecam_enabled
                        mem32[t1] = a0:32
                        // ACPI MCFG BaseAddress is always Bus-0-relative (PCI Firmware Spec §4.1.2);
                        // FDT pci-host-ecam-generic reg base starts at ecam_bus_start!
                        a0 = mem64[t0 + pt.PlatformInfo.flags]
                        a0 &= pt.PLAT_F_ACPI
                        if a0 ~= 0 then
                            a0 = 1
                            mem64[stack + frame.ecam_acpi] = a0
                        end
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
                        t0 = mem64[stack + frame.ecam_acpi]
                        if t0 == 0 then
                            t0 = mem64[stack + frame.bus_start]
                            a0 -= t0                    // FDT: (bus - bus_start) * 1 MiB
                        end
                        a0 <<= 20                       // ACPI MCFG: bus * 1 MiB (Bus-0-relative)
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
                            t1 = boot
                            t1 += bi.RubyBootInfo.fb
                            a0 = mem64[t1 + bi.RubyFramebuffer.phys]
                            a1 = mem64[t1 + bi.RubyFramebuffer.size]
                            mem64[vd + DevRec.fb_pa] = a0
                            mem64[vd + DevRec.cap_bytes] = a1
                            t0:32 = mem32[t1 + bi.RubyFramebuffer.width]
                            mem32[vd + DevRec.block_bytes] = t0:32
                            t0:32 = mem32[t1 + bi.RubyFramebuffer.height]
                            mem32[vd + DevRec.aux0] = t0:32
                            t0:32 = mem32[t1 + bi.RubyFramebuffer.pitch]
                            mem32[vd + DevRec.aux1] = t0:32
                            t0 = mem16[t1 + bi.RubyFramebuffer.bpp]
                            mem32[vd + DevRec.aux2] = t0:32
                            // Map GOP framebuffer Write-Combining (MEM_ATTR_WC)!
                            a2 = typ.MEM_ATTR_WC
                            invoke vmm.vmm_map_mmio
                            if r1 == err.OK then
                                mem64[vd + DevRec.fb_va] = r0
                                addr @t0, dev_disp_idx
                                mem32[t0] = pdev:32
                                addr @a0, str_dev_gop
                                invoke serial.write_cstr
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
                        mem32[r1 + DevRec.backend] = t1:32
                        addr @t0, dev_rng_idx
                        mem32[t0] = r0:32
                        addr @a0, str_dev_hw_rng
                        invoke serial.write_cstr
                    end
                end

                // Probe & initialize x86 PS/2 i8042 keyboard & AUX mouse safely (no-op on aarch64 or when i8042=off!)
                invoke ps2_kbd_init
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
                a0 = mem64[dr + DevRec.scratch_va]
                a1 := nlen
                a2 = 2                                  // clean+invalidate before device DMA write
                invoke mmio.dma_cache_sync

                a0 = mem64[dr + DevRec.vq + VirtqState.va]
                a1 = 0
                a2 = mem64[dr + DevRec.scratch_pa]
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
                    a0 = mem64[dr + DevRec.scratch_va]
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

                t0:32 = mem32[dr + DevRec.offlined]
                if t0:32 ~= 0 then
                    r0 = err.ERR_DEVICE_LOST
                    goto .done
                end

                // Build 16-byte virtio_blk_req header at scratch_va[0..16), status at scratch_va[0x40]
                t0 = mem64[dr + DevRec.scratch_va]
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

                qva = mem64[dr + DevRec.vq + VirtqState.va]
                // desc[0]: 16B header (device-readable, NEXT -> 1)
                a0 := qva
                a1 = 0
                a2 = mem64[dr + DevRec.scratch_pa]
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
                a2 = mem64[dr + DevRec.scratch_pa]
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

                a0 = mem64[dr + DevRec.scratch_va]
                a0 += 0x40
                a1 = 64
                a2 = 2                                  // FOR_CPU for hardware-written status byte
                invoke mmio.dma_cache_sync
                t0 = mem64[dr + DevRec.scratch_va]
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

            t0:32 = mem32[in_dr + DevRec.offlined]
            if t0:32 ~= 0 then
                r0 = err.ERR_DEVICE_LOST
                ret
            end
            t0:32 = mem32[in_dr + DevRec.aux0]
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
                t0 = mem64[dr + DevRec.scratch_va]
                mem64[t0 + 0x20] = in_sec
                mem32[t0 + 0x28] = in_nsec:32
                t1 = 0
                mem32[t0 + 0x2c] = t1:32

                a0 := dr
                a1 = VIRTIO_BLK_T_DISCARD
                a2 = 0
                a3 = mem64[dr + DevRec.scratch_pa]
                a3 += 0x20
                a4 = 1
                a4 <<= 63                               // single contiguous raw PA mode
                a5 = 16
                invoke virtio_blk_rw_locked
                t0 = err.ERR_IO
                if r0 == t0 then
                    t0 = mem64[dr + DevRec.scratch_va]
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
                    t0 = mem64[dr + DevRec.cap_bytes]
                else
                    t0 := a5
                end
                mem64[stack + frame.ecap] = t0
                drec = a3
                movi @t0, DmaBufRec.SIZE
                drec *= t0
                addr @t0, dmabufs_pool
                drec += t0

                t0 = mem64[dr + DevRec.vq + VirtqState.va]
                mem64[stack + frame.qva] = t0
                t0 = mem64[dr + DevRec.scratch_va]
                mem64[stack + frame.sva] = t0
                t0 = mem64[dr + DevRec.scratch_pa]
                mem64[stack + frame.spa] = t0
                t0 = 0
                mem64[stack + frame.n_sub] = t0

                t0:32 = mem32[dr + DevRec.kind]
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
                    a2:32 = mem32[dr + DevRec.vq + VirtqState.avail_idx]
                    a2 += a4
                    a2 &= (VIRTQ_SIZE - 1)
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
                    t0 = mem64[dr + DevRec.cap_bytes]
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

                t0:32 = mem32[dr + DevRec.kind]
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
            movi @r1, DevRec.SIZE
            r0 *= r1
            addr @r1, devs_pool
            r0 += r1
            t1:32 = mem32[r0 + DevRec.offlined]
            if t1:32 ~= 0 then
                goto .lost
            end
            // If session holds a lease, verify lease_epoch still matches current DevRec.lease_epoch!
            t1:32 = mem32[t0 + DevSession.has_lease]
            if t1:32 ~= 0 then
                t0 = mem64[t0 + DevSession.lease_epoch]
                t1 = mem64[r0 + DevRec.lease_epoch]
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

    // dmabuf_unpin_all_locked(arg0=DmaBufRec*, arg1=is_quarantine, cpu) — unpins or quarantines all pages in DmaBufRec
    align 4
    contract dmabuf_unpin_all_locked
        inputs    abi.arg0, abi.arg1, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
        stack_max 176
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
        stack_max 352
        stack_net 0
    end
    dev_on_proc_teardown:
        do
            let in_p @ abi.arg0
            let pidx @ abi.s0, saved @ abi.s1, i @ abi.s2, rec @ abi.s3, pi @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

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
                                t1:32 = mem32[t0 + DevRec.wedge_mode]
                                if t1:32 == 2 then
                                    // B5 Permanent Wedge: offline device & QUARANTINE every pinned PFN!
                                    t1 = 1
                                    mem32[t0 + DevRec.offlined] = t1:32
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
                addr @rec, disp_backings
                i = 0
                while i <u MAX_DISP_BACKINGS do
                    t0:32 = mem32[rec + DispBacking.in_use]
                    if t0:32 ~= 0 then
                        addr @t1, disp_backing_own
                        t1:32 = mem32[t1 + i * 4]
                        if t1:32 == pidx:32 then
                            a0 = mem64[stack + frame.ndrop]
                            if a0 >=u 32 then
                                t0 = 1
                                mem64[stack + frame.more_s] = t0
                                break
                            end
                            a0 = mem64[rec + DispBacking.backing_id]
                            addr @t1, disp_gpu_att_bid
                            t0 = mem64[t1]
                            if t0 == a0 then
                                t0 = 0
                                mem64[t1] = t0
                                addr @t0, dev_disp_idx
                                t0:32 = mem32[t0]
                                if t0:32 ~= 0 then
                                    invoke dev_slot
                                    a0 = mem64[t0 + DevRec.common_va]
                                    if a0 ~= 0 then
                                        a0 := t0
                                        a1 = 0x0107
                                        invoke disp_gpu_res_cmd_locked
                                    end
                                end
                            end
                            t0 = 0
                            mem32[rec + DispBacking.in_use] = t0:32
                            addr @t1, disp_backing_own
                            mem32[t1 + i * 4] = t0:32
                            a0 = mem64[stack + frame.ndrop]
                            t1:32 = mem32[rec + DispBacking.vmo_idx]
                            addr_stack @a1, frame.vdrop
                            mem16[a1 + a0 * 2] = t1
                            a0 += 1
                            mem64[stack + frame.ndrop] = a0
                        end
                    end
                    rec += DispBacking.SIZE
                    i += 1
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
                                            t1:32 = mem32[t0 + DevRec.wedge_mode]
                                            if t1:32 == 2 then
                                                t1 = 1
                                                mem32[t0 + DevRec.offlined] = t1:32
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

                // 1. Poll physical input sources (VirtIO-Input + PS/2 i8042 + xHCI USB HID via xhci_poll_report)
                invoke dev_poll_input_locked
                addr @t0, in_lease_sidx
                a0:32 = mem32[t0]
                if a0:32 ~= 0 then
                    addr @t0, in_ring_head
                    t1:32 = mem32[t0]
                    addr @t0, in_ring_tail
                    a1:32 = mem32[t0]
                    if t1:32 ~= a1:32 then
                        t1 = mem64[stack + frame.in_sidx]
                        t1 |= a0
                        mem64[stack + frame.in_sidx] = t1
                    else
                        addr @t0, in_ovf_pending
                        t1:32 = mem32[t0]
                        if t1:32 ~= 0 then
                            t1 = mem64[stack + frame.in_sidx]
                            t1 |= a0
                            mem64[stack + frame.in_sidx] = t1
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
                t1:32 = mem32[dr + DevRec.in_use]
                if t1:32 == 0 then
                    goto .net_dev_next
                end
                t1:32 = mem32[dr + DevRec.kind]
                if t1:32 ~= devt.DEV_KIND_NET then
                    goto .net_dev_next
                end
                t1:32 = mem32[dr + DevRec.offlined]
                if t1:32 ~= 0 then
                    goto .net_dev_next
                end

            .net_rx_loop:
                t0:32 = mem32[dr + DevRec.backend]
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

    // dev_poll_all(cpu) — matches lt.cb_dev_poll_fn (drains VirtIO-Input/PS2 + VirtIO-Net + wakes input Port!)
    align 4
    contract dev_poll_all
        inputs    cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 384
        stack_net 0
    end
    dev_poll_all:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0
            // Fast exit only when NEITHER Net NOR VirtIO-Input NOR PS/2 NOR xHCI NOR deferred IRQ work is active!
            addr @t0, dev_net_idx
            a0:32 = mem32[t0]
            addr @t0, dev_vin_cnt
            a1:32 = mem32[t0]
            a0 |= a1
            addr @t0, ps2_present
            a1:32 = mem32[t0]
            a0 |= a1
            addr @t0, xhci_online
            a1:32 = mem32[t0]
            a0 |= a1
            addr @t0, dev_irq_pending
            a1:32 = mem32[t0]
            a0 |= a1
            if a0 == 0 then
                ret
            end
            frame save abi.lr, align 16
                a0 = 0
                invoke dev_poll_all_body
                movi @t0, 0xffffffff
                r0 &= t0
                if r0 ~= 0 then
                    a1 := r0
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

                // 2. Deassert level-triggered VirtIO INTx ISR status registers before EOI (lock-free MMIO read)
                addr @t0, dev_count
                cnt:32 = mem32[t0]
                if cnt >=u MAX_DEV_SLOTS then
                    cnt = MAX_DEV_SLOTS - 1
                end
                idx = 1
                while idx <=u cnt do
                    t0 := idx
                    invoke dev_slot
                    t1:32 = mem32[t0 + DevRec.in_use]
                    if t1:32 ~= 0 then
                        t1:32 = mem32[t0 + DevRec.irq_mode]
                        t1 &= 4                         // bit 2 = INTx active
                        if t1 ~= 0 then
                            a0 = mem64[t0 + DevRec.isr_va]
                            if a0 ~= 0 then
                                invoke mmio.mmio_read8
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
                    invoke serial.serial_ack_rx_irq
                    a0 = typ.OBJ_BYTE_STREAM
                    a1 = 0                              // CONSOLE_STREAM_IDX
                    a2 = ipc.SIG_READABLE
                    invoke core.core_ipc_notify_locked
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
                t1 = r0
                t1 >>= 32                               // net_woke
                woke |= t1
                movi @t0, 0xffffffff
                r0 &= t0                                // in_sidx
                if r0 ~= 0 then
                    woke = 1
                    a1 := r0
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
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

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

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(dir_s: u64, dh_s: u64, len_s: u64, saved: u64, slot_s: u64, pidx_s: u64, pin_i: u64), align 16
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
                            mem32[r1 + DevRec.vendor_dev] = t0:32
                            t0:32 = mem32[sidx + PciRawRec.bdf]
                            mem32[r1 + DevRec.bdf] = t0:32
                            t0:32 = mem32[sidx + PciRawRec.class_rev]
                            mem32[r1 + DevRec.aux0] = t0:32
                            t0:32 = mem32[sidx + PciRawRec.reset_caps]
                            mem32[r1 + DevRec.aux1] = t0:32
                            mem32[r1 + DevRec.reset_caps] = t0:32
                            t0 = mem16[sidx + PciRawRec.flr_cap_off]
                            mem16[r1 + DevRec.flr_cap_off] = t0
                            t0 = mem16[sidx + PciRawRec.pm_cap_off]
                            mem16[r1 + DevRec.pm_cap_off] = t0
                            t0 = flg
                            t0 &= 0xff
                            mem32[r1 + DevRec.backend] = t0:32
                            sidx := r1                  // save DevRec* across plat_get_info
                            a2 := a0                    // save didx
                            invoke plat.plat_get_info
                            t0:32 = mem32[r0 + pt.PlatformInfo.iommu_flags]
                            mem32[sidx + DevRec.aux2] = t0:32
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
                    end
                else
                    // Scan devs_pool[1..MAX_DEV_SLOTS-1] for 0-based ordinal-th active device matching dk
                    a2 = 0                              // matched count
                    sidx = 1
                    while sidx <u MAX_DEV_SLOTS do
                        t0 := sidx
                        invoke dev_slot
                        t1:32 = mem32[t0 + DevRec.in_use]
                        if t1:32 ~= 0 then
                            t1:32 = mem32[t0 + DevRec.kind]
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
                t1:32 = mem32[t0 + DevRec.offlined]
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
                        a1 = mem64[a2 + DevRec.lease_epoch]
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
                        t1 = mem64[r0 + DevRec.cap_bytes]
                    end
                    mem64[stack + frame.cap_s] = t1
                    sidx := r0                          // save DevRec* across smem.zero
                    addr_stack @a0, frame.info
                    a1 = devt.DevInfo.SIZE
                    invoke smem.zero
                    addr_stack @a1, frame.info
                    t0:32 = mem32[sidx + DevRec.kind]
                    mem32[a1 + devt.DevInfo.kind] = t0:32
                    t0 = mem64[stack + frame.cap_s]
                    mem64[a1 + devt.DevInfo.cap_bytes] = t0
                    t0:32 = mem32[sidx + DevRec.block_bytes]
                    mem32[a1 + devt.DevInfo.block_bytes] = t0:32
                    t0:32 = mem32[sidx + DevRec.aux0]
                    mem32[a1 + devt.DevInfo.aux0] = t0:32
                    t0:32 = mem32[sidx + DevRec.aux1]
                    mem32[a1 + devt.DevInfo.aux1] = t0:32
                    t0:32 = mem32[sidx + DevRec.aux2]
                    mem32[a1 + devt.DevInfo.aux2] = t0:32
                    t0 = mem64[sidx + DevRec.lease_epoch]
                    mem64[a1 + devt.DevInfo.lease_epoch] = t0
                    t0:32 = mem32[sidx + DevRec.vendor_dev]
                    mem32[a1 + devt.DevInfo.vendor_dev] = t0:32
                    t0:32 = mem32[sidx + DevRec.bdf]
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

    // dev_sys_control(arg0=dev_h, arg1=op, arg2=arg0, arg3=arg1, cpu) -> (ret0=val, ret1=err)
    align 4
if_arch aarch64
    contract dev_sys_control
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, x6, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 1600
        stack_net 0
    end
elseif_arch x86
    contract dev_sys_control
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 1600
        stack_net 0
    end
end
    dev_sys_control:
        do
            let in_dh @ abi.arg0, in_op @ abi.arg1, in_a0 @ abi.arg2, in_a1 @ abi.arg3
            let op @ abi.s0, ca0 @ abi.s1, ca1 @ abi.s2, sidx @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(res_v: u64, res_e: u64, dr_s: u64, aux_s: u64, tmp: u8[768]), align 16
                op = in_op
                ca0 = in_a0
                ca1 = in_a1
                t0 = 0
                mem64[stack + frame.res_v] = t0
                mem64[stack + frame.aux_s] = t0

                sidx = in_dh
                a0 := sidx
                a1 = typ.OBJ_DEVICE
                a2 = typ.RIGHT_CONTROL
                if op == devt.DEV_OP_QUERY_RESET_CAPS then
                    a2 = typ.RIGHT_INSPECT
                elseif op == devt.DEV_OP_DMABUF_IOVA then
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

                // K2 device-kind gate: ensure op matches target DevRec.kind!
                a0:32 = mem32[t1 + DevRec.kind]
                a1 = 0
                match op
                when devt.DEV_OP_MODESET_TEST, devt.DEV_OP_MODESET_COMMIT, devt.DEV_OP_PRESENT_IMPORT_BACKING then
                    a1 = devt.DEV_KIND_DISPLAY
                when devt.DEV_OP_INPUT_SNAPSHOT, devt.DEV_OP_INPUT_READ then
                    a1 = devt.DEV_KIND_INPUT
                when devt.DEV_OP_RNG_READ then
                    a1 = devt.DEV_KIND_RNG
                when devt.DEV_OP_NET_MAC then
                    a1 = devt.DEV_KIND_NET
                when devt.DEV_OP_BLK_SCOPE then
                    a1 = devt.DEV_KIND_BLK
                when devt.DEV_OP_PCI_CFG_READ, devt.DEV_OP_PCI_CFG_WRITE, devt.DEV_OP_PCI_BAR_INFO, devt.DEV_OP_PCI_MAP_BAR, devt.DEV_OP_PCI_IRQ_ACK, devt.DEV_OP_DMABUF_IOVA, devt.DEV_OP_PCI_CLAIM_RAW then
                    a1 = devt.DEV_KIND_PCI_RAW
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
                    t0:32 = mem32[t1 + DevRec.backend]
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
                            a1 = mem64[t1 + DevRec.scratch_va]
                            a2 := ca1
                            invoke smem.copy
                        end
                    end
                when devt.DEV_OP_FI_WEDGE then
                    // B5 fault-injection: ca0 = 0(off) / 1(slow) / 2(permanent)
                    mem32[t1 + DevRec.wedge_mode] = ca0:32
                    if ca0 == 0 then
                        mem32[t1 + DevRec.offlined] = ca0:32
                    end
                    goto .rel_ok
                when devt.DEV_OP_QUERY_RESET_CAPS then
                    t0:32 = mem32[t1 + DevRec.reset_caps]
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
                            t0 = mem64[t1 + DevRec.lease_epoch]
                            mem64[stack + frame.res_v] = t0
                        end
                    end
                when devt.DEV_OP_NET_MAC then
                    t0:32 = mem32[t1 + DevRec.aux2]
                    t0 <<= 32
                    a0:32 = mem32[t1 + DevRec.aux1]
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
                        a0 = mem64[t1 + DevRec.cap_bytes]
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
                    a0 = mem64[stack + frame.aux_s]     // vmo_idx
                    invoke disp_import_backing_locked
                    mem64[stack + frame.res_v] = r0
                    mem64[stack + frame.res_e] = r1
                    if r1 == err.OK then
                        // Record owning process for DispBacking teardown on proc exit!
                        a0 = mem64[stack + frame.res_v]
                        addr @t1, disp_backings
                        t0 = 0
                        while t0 <u MAX_DISP_BACKINGS do
                            a1 = mem64[t1 + DispBacking.backing_id]
                            if a1 == a0 then
                                addr @t1, disp_backing_own
                                mem32[t1 + t0 * 4] = ca1:32
                                break
                            end
                            t1 += DispBacking.SIZE
                            t0 += 1
                        end
                    end
                when devt.DEV_OP_MODESET_TEST, devt.DEV_OP_MODESET_COMMIT then
                    // MODESET_TEST (1) & MODESET_COMMIT (2): ca0 = (w<<32)|h, ca1 = fmt (1..2)
                    a0 = ca0
                    a0 >>= 32
                    a1 = ca0
                    movi @t0, 0xffffffff
                    a1 &= t0
                    t0 = err.OK
                    if a0 == 0 then
                        t0 = err.ERR_INVAL
                    elseif a1 == 0 then
                        t0 = err.ERR_INVAL
                    elseif ca1 == 0 then
                        t0 = err.ERR_INVAL
                    elseif ca1 >u 2 then
                        t0 = err.ERR_UNSUPPORTED
                    else
                        movi @t1, 7680
                        if a0 >u t1 then
                            t0 = err.ERR_RANGE
                        else
                            movi @t1, 4320
                            if a1 >u t1 then
                                t0 = err.ERR_RANGE
                            else
                                t1 = a0
                                t1 &= 1
                                if t1 ~= 0 then
                                    t0 = err.ERR_INVAL          // require even width for 8-byte WC copies
                                else
                                    t1 = a0
                                    t1 *= a1
                                    t1 <<= 2                    // bytes = w * h * 4
                                    movi @a2, devt.DISP_MAX_PAGES * typ.PAGE_SIZE
                                    if t1 >u a2 then
                                        t0 = err.ERR_RANGE
                                    end
                                end
                            end
                        end
                    end
                    mem64[stack + frame.res_e] = t0
                    if t0 == err.OK then
                        t0 = mem64[stack + frame.dr_s]
                        t1 = mem64[t0 + DevRec.fb_va]
                        if t1 ~= 0 then
                            // UEFI GOP: firmware mode is fixed; reject dimensions larger than native GOP
                            a2:32 = mem32[t0 + DevRec.block_bytes]
                            if a0 >u a2 then
                                t1 = err.ERR_UNSUPPORTED
                                mem64[stack + frame.res_e] = t1
                            end
                            a2:32 = mem32[t0 + DevRec.aux0]
                            if a1 >u a2 then
                                t1 = err.ERR_UNSUPPORTED
                                mem64[stack + frame.res_e] = t1
                            end
                        elseif op == devt.DEV_OP_MODESET_COMMIT then
                            // VirtIO-GPU: commit new scanout geometry (tearing down old resource if size changed)
                            a2:32 = mem32[t0 + DevRec.block_bytes]
                            if a2:32 ~= a0:32 then
                                goto .gpu_remode
                            end
                            a2:32 = mem32[t0 + DevRec.aux0]
                            if a2:32 ~= a1:32 then
                            .gpu_remode:
                                mem32[t0 + DevRec.block_bytes] = a0:32
                                mem32[t0 + DevRec.aux0] = a1:32
                                t1 = a0
                                t1 <<= 2
                                mem32[t0 + DevRec.aux1] = t1:32
                                t1 *= a1
                                mem64[t0 + DevRec.cap_bytes] = t1
                                // Tear down prior VirtIO-GPU resource 1 if already initialized
                                addr @t1, disp_gpu_inited
                                a2:32 = mem32[t1]
                                if a2:32 ~= 0 then
                                    addr @a2, disp_gpu_att_bid
                                    t1 = mem64[a2]
                                    if t1 ~= 0 then
                                        a0 = mem64[stack + frame.dr_s]
                                        a1 = 0x0107
                                        invoke disp_gpu_res_cmd_locked
                                        t1 = 0
                                        addr @a2, disp_gpu_att_bid
                                        mem64[a2] = t1
                                    end
                                    a0 = mem64[stack + frame.dr_s]
                                    a1 = 0x0102
                                    invoke disp_gpu_res_cmd_locked
                                    t1 = 0
                                    addr @a2, disp_gpu_inited
                                    mem32[a2] = t1:32
                                end
                            end
                        end
                    end
                when devt.DEV_OP_FI_INPUT_SAT then
                    // B1: saturate input ring, latch HID key bit in authoritative bitmap & post IN_OVERFLOW_RESET!
                    a0 := ca0
                    a1 := ca1
                    invoke input_inject_sat_locked
                    mem64[stack + frame.res_v] = r0
                    goto .rel_ok
                when devt.DEV_OP_INPUT_SNAPSHOT then
                    // Copy 48B InputOverflowSnapshot into stack frame.tmp; ack happens ONLY after copy_to_user == OK!
                    addr_stack @a0, frame.tmp
                    a1 = 0
                    invoke input_build_snapshot_locked
                    mem64[stack + frame.res_v] = r0
                    goto .rel_ok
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
                        invoke dev_poll_input_locked
                        addr_stack @a0, frame.tmp
                        a1 := ca1
                        if a1 >u IN_READ_MAX then
                            a1 = IN_READ_MAX
                        end
                        invoke input_peek_ring_locked
                        mem64[stack + frame.res_v] = r0
                        goto .rel_ok
                    end
                when devt.DEV_OP_PCI_CFG_READ then
                    // ca0 = reg_off (4B-aligned < 256) -> (val32, OK)
                    t0 = ca0
                    t0 &= 3
                    if t0 ~= 0 then
                        t0 = err.ERR_INVAL
                        mem64[stack + frame.res_e] = t0
                    elseif ca0 >=u 256 then
                        t0 = err.ERR_INVAL
                        mem64[stack + frame.res_e] = t0
                    else
                        a0:32 = mem32[t1 + DevRec.bdf]
                        a1 := ca0
                        invoke pci_cfg_read32
                        mem64[stack + frame.res_v] = r0
                        goto .rel_ok
                    end
                when devt.DEV_OP_PCI_CFG_WRITE then
                    // ca0 = (val32 << 32) | reg_off (mediated PCI config write)
                    t0:32 = mem32[t1 + DevRec.backend]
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
                        t0:32 = mem32[t1 + DevRec.backend]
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
                        t0:32 = mem32[t1 + DevRec.backend]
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
                                    // Round BAR size up to 4 KiB page multiple (capped at 64 MiB)
                                    movi @t1, typ.PAGE_OFFSET_MASK
                                    a0 += t1
                                    a0 &= ~typ.PAGE_OFFSET_MASK
                                    movi @t1, 0x04000000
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
                when devt.DEV_OP_PCI_IRQ_ACK then
                    // Unmask level-triggered INTx/SPI after userspace cleared device ISR -> (irq_count, OK)
                    t0:32 = mem32[t1 + DevRec.backend]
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
                                            a0 = mem64[a3 + DmaBufRec.start_page]
                                            a0 += ca1
                                            a1 = mem64[a3 + DmaBufRec.pages_pa_va]
                                            a2 = mem64[a1 + a0 * 8]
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
                    t0:32 = mem32[t1 + DevRec.backend]
                    invoke pci_raw_slot
                    a0 := t0
                    t0 := sidx
                    invoke session_slot
                    a1:32 = mem32[t0 + DevSession.dev_idx]
                    a2 := sidx
                    invoke pci_raw_claim_locked
                    mem64[stack + frame.res_v] = r0
                    mem64[stack + frame.res_e] = r1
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
                when devt.DEV_OP_PCI_MAP_BAR then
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
                when devt.DEV_OP_INPUT_SNAPSHOT then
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
                            a0 := ca1
                            invoke input_ack_snapshot_locked
                            a0 := saved
                            invoke dev_lock_release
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
                        a0 = mem64[stack + frame.res_v]
                        invoke input_advance_tail_locked
                        a0 := saved
                        invoke dev_lock_release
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
                        ep = mem64[r0 + DevRec.lease_epoch]
                        ep += 1
                        mem64[r0 + DevRec.lease_epoch] = ep
                        t0 := sidx
                        invoke session_slot
                        t1 = 1
                        mem32[t0 + DevSession.has_lease] = t1:32
                        mem64[t0 + DevSession.lease_epoch] = ep
                        t1:32 = mem32[r0 + DevRec.kind]
                        if t1:32 == devt.DEV_KIND_INPUT then
                            addr @t1, in_lease_sidx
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
                        ep = mem64[t0 + DevRec.lease_epoch]
                        ep += 1
                        mem64[t0 + DevRec.lease_epoch] = ep
                        t1:32 = mem32[t0 + DevRec.kind]
                        if t1:32 == devt.DEV_KIND_INPUT then
                            addr @t1, in_lease_sidx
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
                                    t0:32 = mem32[a0 + DevRec.backend]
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
                        a0 := pt_i
                        a1 := sidx
                        addr_stack @a2, frame.ent
                        invoke disp_submit_present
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
                    t1:32 = mem32[r0 + DevRec.kind]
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
                        a3 = mem64[r0 + DevRec.cap_bytes]
                    end

                    addr_stack @t0, frame.ent
                    t1 = mem16[t0 + ipc.IoSubmitEntry.opcode]
                    if t1 == ipc.IO_OP_FLUSH then
                        a0 = mem64[stack + frame.dr_s]
                        t0:32 = mem32[a0 + DevRec.backend]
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
                            t0:32 = mem32[a0 + DevRec.backend]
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
                        t0:32 = mem32[a0 + DevRec.backend]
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
                            t1 = mem16[t0 + ipc.IoSubmitEntry.opcode]
                            if t1 == ipc.IO_OP_WRITE then
                                t1 = mem16[t0 + ipc.IoSubmitEntry.flags]
                                t1 &= devt.BLOCK_F_FUA
                                if t1 ~= 0 then
                                    a0 = mem64[stack + frame.dr_s]
                                    t0:32 = mem32[a0 + DevRec.backend]
                                    if t0:32 == BLK_BACKEND_NVME then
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
                cva = mem64[dr + DevRec.common_va]
                vqs = qi
                vqs <<= 5
                vqs += DevRec.vq
                vqs += dr

                t0 = mem64[vqs + VirtqState.pa]
                if t0 == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                // Zero existing 4 KiB ring page and clean cache to PoC before hardware re-attach
                a0 = mem64[vqs + VirtqState.va]
                a1 = typ.PAGE_SIZE
                invoke smem.zero
                a0 = mem64[vqs + VirtqState.va]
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
                a1 := r0
                a0 = cva
                a0 += 0x18
                invoke mmio.mmio_write16

                // Re-program queue_desc (+0x20), queue_driver (+0x28), queue_device (+0x30)
                t0 = mem64[vqs + VirtqState.pa]
                a0 := cva
                a1 = 0x20
                a2 := t0
                invoke virtio_write_qaddr
                a0 := cva
                a1 = 0x28
                a2 = mem64[vqs + VirtqState.pa]
                a2 += VIRTQ_AVAIL_OFF
                invoke virtio_write_qaddr
                a0 := cva
                a1 = 0x30
                a2 = mem64[vqs + VirtqState.pa]
                a2 += VIRTQ_USED_OFF
                invoke virtio_write_qaddr

                // Read queue_notify_off (+0x1E), re-bind queue_msix_vector (+0x1A) if MSI-X active, enable queue (+0x1C)
                a0 = cva
                a0 += 0x1e
                invoke mmio.mmio_read16
                mem32[vqs + VirtqState.notify] = r0:32
                t0:32 = mem32[dr + DevRec.irq_mode]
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
                mem32[vqs + VirtqState.last_used] = t1:32
                mem32[vqs + VirtqState.avail_idx] = t1:32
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
                cva = mem64[dr + DevRec.common_va]
                dkind:32 = mem32[dr + DevRec.kind]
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
                r0 &= 1
                if r0 == 0 then
                    r0 = err.ERR_DEVICE_LOST
                    goto .done
                end
                a0 = cva
                a0 += 0x08
                a1 = 1
                invoke mmio.mmio_write32
                a0 = cva
                a0 += 0x0c
                a1 = 1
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
                t0:32 = mem32[dr + DevRec.irq_mode]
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
                    a0 = mem64[dr + DevRec.vq + VirtqState.va]
                    a2 = mem64[dr + DevRec.scratch_pa]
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
                    mem32[dr + DevRec.vq + VirtqState.avail_idx] = t0:32
                    t0 = 0
                    mem32[dr + DevRec.vq + VirtqState.last_used] = t0:32
                elseif dkind == devt.DEV_KIND_DISPLAY then
                    t0 = 0
                    addr @t1, disp_gpu_inited
                    mem32[t1] = t0:32
                    addr @t1, disp_gpu_att_bid
                    mem64[t1] = t0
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
                t0:32 = mem32[dr + DevRec.in_use]
                if t0:32 == 0 then
                    r0 = err.ERR_NOT_FOUND
                    goto .done
                end
                t0:32 = mem32[dr + DevRec.offlined]
                if t0:32 ~= 0 then
                    r0 = err.ERR_DEVICE_LOST
                    goto .done
                end

                // Non-PCI / virtual devices lacking hardware reset fail closed -> defer to reboot (ERR_UNSUPPORTED)
                rcaps:32 = mem32[dr + DevRec.reset_caps]
                if rcaps == 0 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end
                t0 = mem64[stack + frame.inj]
                if t0 == 0 then
                    // Live hardware re-init requires a kernel-managed VirtIO common_va OR DEV_KIND_PCI_RAW!
                    t1:32 = mem32[dr + DevRec.kind]
                    if t1:32 ~= devt.DEV_KIND_PCI_RAW then
                        t1 = mem64[dr + DevRec.common_va]
                        if t1 == 0 then
                            r0 = err.ERR_UNSUPPORTED
                            goto .done
                        end
                    end
                end

                // 1. Bump lease_epoch immediately (invalidating stale lease-bound sessions)
                t0 = mem64[dr + DevRec.lease_epoch]
                t0 += 1
                mem64[dr + DevRec.lease_epoch] = t0
                t0:32 = mem32[dr + DevRec.kind]
                if t0:32 == devt.DEV_KIND_INPUT then
                    addr @t1, in_lease_sidx
                    t0 = 0
                    mem32[t1] = t0:32
                end

                // Fault-injected reset timeout enters exact production quarantine + offline path!
                t0 = mem64[stack + frame.inj]
                if t0 ~= 0 then
                    goto .timeout_quarantine
                end

                bdf:32 = mem32[dr + DevRec.bdf]

                // For DEV_KIND_PCI_RAW, quiesce DMA (clear BUS_MASTER) & silence INTx before FLR/PM reset!
                t0:32 = mem32[dr + DevRec.kind]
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
                    cap_off = mem64[dr + DevRec.common_va]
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
                    cap_off = mem16[dr + DevRec.flr_cap_off]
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
                        cap_off = mem16[dr + DevRec.pm_cap_off]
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

                t0:32 = mem32[dr + DevRec.irq_mode]
                if t0:32 ~= 0 then
                    addr @a0, probe_bar_va
                    a1 = 48
                    invoke smem.zero
                    a1:32 = mem32[dr + DevRec.irq_mode]
                    a1 >>= 8
                    a1 &= 0xff
                    a0 := bdf
                    a2 = 1
                    a3 = mem64[dr + DevRec.common_va]
                    if a3 == 0 then
                        a2 = 0
                    end
                    invoke pci_setup_interrupt
                    if r0 ~= 0 then
                        mem32[dr + DevRec.irq_mode] = r0:32
                    end
                end

            .reinit:
                // 4. Clean post-reset VirtIO re-initialization (skip for DEV_KIND_PCI_RAW: userspace owns re-init!)
                t0:32 = mem32[dr + DevRec.kind]
                if t0:32 == devt.DEV_KIND_PCI_RAW then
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
                mem32[dr + DevRec.offlined] = t0:32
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
                t0:32 = mem32[dr + DevRec.reset_caps]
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
                t0:32 = mem32[dr + DevRec.offlined]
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
                    t0:32 = mem32[dr + DevRec.backend]
                    if t0:32 == RNG_BACKEND_VIRTIO then
                        t0 = mem64[dr + DevRec.common_va]
                        if t0 ~= 0 then
                            // Verify probed caps match PCI_RESET_CAP_PCI | PCI_RESET_CAP_SOFT + live cap walk
                            t1:32 = mem32[dr + DevRec.reset_caps]
                            t0 = (devt.PCI_RESET_CAP_PCI | devt.PCI_RESET_CAP_SOFT)
                            t1 &= t0
                            if t1 ~= t0 then
                                res = -307
                                goto .rel
                            end
                            t1:32 = mem32[dr + DevRec.bdf]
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
                            t0:32 = mem32[dr + DevRec.reset_caps]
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
                            a1 = mem64[dr + DevRec.scratch_va]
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
                            ep0 = mem64[dr + DevRec.lease_epoch]
                            a0 := didx
                            a1 = 0
                            invoke dev_quiesce_reset_locked
                            if r0 ~= err.OK then
                                res = -311
                                goto .rel
                            end
                            t0 = mem64[dr + DevRec.lease_epoch]
                            t1 = ep0
                            t1 += 1
                            if t0 ~= t1 then
                                res = -312
                                goto .rel
                            end
                            t0:32 = mem32[dr + DevRec.offlined]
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
                            a1 = mem64[dr + DevRec.scratch_va]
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
                            t0 = mem64[dr + DevRec.lease_epoch]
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
                    t1 = mem64[t0 + DevRec.common_va]
                    if t1 ~= 0 then
                        t1:32 = mem32[t0 + DevRec.reset_caps]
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
                mem32[r1 + DevRec.reset_caps] = t0:32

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
                t0 = mem64[t1 + DevRec.lease_epoch]
                if t0 ~= 2 then
                    res = -410
                    goto .rel_cleanup
                end
                t0:32 = mem32[t1 + DevRec.offlined]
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
                    a1 = DevRec.SIZE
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
                    invoke dev_sys_control
                    if r1 == err.OK then
                        if r0 ~= 0 then
                            a0 := dev_h
                            a1 = devt.DEV_OP_PCI_BAR_INFO
                            a2 = mem64[stack + frame.bar_idx]
                            a3 = 1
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
                invoke dev_sys_control
                if r1 ~= err.OK then
                    res = -623
                    goto .cleanup
                end

                a0 := dev_h
                a1 = devt.DEV_OP_PCI_IRQ_ACK
                a2 = 0
                a3 = 0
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

    // =========================================================================
    // Display (GOP WC + VirtIO-GPU 2D), PresentEndpoint (2-Credit) & Input (B1)
    // =========================================================================

    // disp_import_backing_locked(arg0=vmo_idx) -> (ret0=backing_id, ret1=err)
    align 4
    contract disp_import_backing_locked
        inputs    abi.arg0
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 32
        stack_net 0
    end
    disp_import_backing_locked:
        do
            let in_v @ abi.arg0, vidx @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                vidx = in_v
                a0 := vidx
                invoke core.core_vmo_inspect            // r0 = pages_pa_va, r1 = page_count
                if r0 == 0 then
                    r1 = err.ERR_INVAL
                    goto .done
                end
                a2 := r1
                a2 <<= typ.PAGE_SHIFT                   // size_bytes (before touching a1!)
                a1 := r0                                // pages_pa_va

                // Deduplicate: reuse existing backing if this vmo_idx is already imported
                addr @t1, disp_backings
                t0 = 0
                while t0 <u MAX_DISP_BACKINGS do
                    r0:32 = mem32[t1 + DispBacking.in_use]
                    if r0:32 ~= 0 then
                        r0:32 = mem32[t1 + DispBacking.vmo_idx]
                        if r0:32 == vidx:32 then
                            r0 = mem64[t1 + DispBacking.backing_id]
                            r1 = err.ERR_EXISTS         // signal dedup hit so caller drops extra VMO ref!
                            goto .done
                        end
                    end
                    t1 += DispBacking.SIZE
                    t0 += 1
                end

                addr @t1, disp_backings
                t0 = 0
                while t0 <u MAX_DISP_BACKINGS do
                    r0:32 = mem32[t1 + DispBacking.in_use]
                    if r0:32 == 0 then
                        r0 = 1
                        mem32[t1 + DispBacking.in_use] = r0:32
                        mem32[t1 + DispBacking.vmo_idx] = vidx:32
                        mem64[t1 + DispBacking.pages_pa_va] = a1
                        mem64[t1 + DispBacking.size_bytes] = a2
                        addr @r0, disp_next_bid
                        r1 = mem64[r0]
                        r1 += 1
                        mem64[r0] = r1
                        mem64[t1 + DispBacking.backing_id] = r1
                        r0 := r1
                        r1 = err.OK
                        goto .done
                    end
                    t1 += DispBacking.SIZE
                    t0 += 1
                end
                r0 = 0
                r1 = err.ERR_OOM
            .done:
            end
            ret
        end

    // virtio_gpu_prep_cmd(arg0=dr, arg1=cmd_type) -> ret0=scratch_va (64B zeroed + cmd_type written at +0)
    align 4
    contract virtio_gpu_prep_cmd
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, flags
        stack_max 32
        stack_net 0
    end
    virtio_gpu_prep_cmd:
        do
            let cmd @ abi.s0, sva @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0
            frame save abi.lr, abi.s0, abi.s1, align 16
                sva = mem64[a0 + DevRec.scratch_va]
                cmd = a1
                a0 := sva
                a1 = 64
                invoke smem.zero
                mem32[sva + 0] = cmd:32
                r0 := sva
            end
            ret
        end

    // virtio_gpu_cmd_locked(arg0=dr, arg1=req_len, arg2=resp_len, arg3=is_att) -> ret0=err
    // is_att==0: req @ dr.scratch_pa[0..), resp @ +0x200; is_att!=0: req @ disp_gpu_att_pa[0..), resp @ +DISP_GPU_ATT_RESP_OFF!
    align 4
    contract virtio_gpu_cmd_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
    virtio_gpu_cmd_locked:
        do
            let in_dr @ abi.arg0, in_rql @ abi.arg1, in_rsl @ abi.arg2, in_att @ abi.arg3
            let dr @ abi.s0, rsl @ abi.s1, base_pa @ abi.s2, roff @ abi.s3, base_va @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5, r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(rql_s: u64, res_s: u64), align 16
                dr = in_dr
                mem64[stack + frame.rql_s] = in_rql
                rsl = in_rsl
                if in_att == 0 then
                    base_pa = mem64[dr + DevRec.scratch_pa]
                    base_va = mem64[dr + DevRec.scratch_va]
                    roff = 0x200
                else
                    addr @t0, disp_gpu_att_pa
                    base_pa = mem64[t0]
                    addr @t0, disp_gpu_att_va
                    base_va = mem64[t0]
                    movi @roff, devt.DISP_GPU_ATT_RESP_OFF
                end

                // Non-coherent ARM64 DMA sync: clean req (or 256 KiB attach list) & clean+invalidate resp
                a0 := base_va
                a1 = mem64[stack + frame.rql_s]
                a2 = 1
                invoke mmio.dma_cache_sync
                a0 = base_va
                a0 += roff
                a1 := rsl
                a2 = 2
                invoke mmio.dma_cache_sync

                a0 = mem64[dr + DevRec.vq + VirtqState.va]
                a3 = mem64[stack + frame.rql_s]
                a1 = 0
                a2 := base_pa
                a4 = VIRTQ_DESC_F_NEXT
                a5 = 1
                invoke virtio_desc_set

                a1 = 1
                a2 = base_pa
                a2 += roff
                a3 := rsl
                a4 = VIRTQ_DESC_F_WRITE
                a5 = 0
                invoke virtio_desc_set

                a0 := dr
                a1 = 0
                a2 = 0
                invoke virtio_vq_kick_and_wait
                mem64[stack + frame.res_s] = r0

                a0 = base_va
                a0 += roff
                a1 := rsl
                a2 = 2                                  // FOR_CPU for hardware-written GPU response
                invoke mmio.dma_cache_sync
                r0 = mem64[stack + frame.res_s]
            end
            ret
        end

    // disp_gpu_res_cmd_locked(arg0=dr, arg1=cmd_type(0x0102/0x0107)) -> ret0=err
    // Submits 32B VirtIO-GPU command targeting resource_id=1 (RESOURCE_UNREF / RESOURCE_DETACH_BACKING)
    align 4
    contract disp_gpu_res_cmd_locked
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 224
        stack_net 0
    end
    disp_gpu_res_cmd_locked:
        do
            let dr @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, abi.s0, align 16
                dr = a0
                invoke virtio_gpu_prep_cmd
                t0 = 1
                mem32[r0 + 24] = t0:32                      // resource_id = 1
                a0 := dr
                a1 = 32
                a2 = 24
                a3 = 0
                invoke virtio_gpu_cmd_locked
            end
            ret
        end

    // disp_gpu_rect_cmd_locked(arg0=dr, arg1=cmd(0x0103/0x0104/0x0105), arg2=(x<<32)|y, arg3=(w<<32)|h, arg4=byte_off) -> ret0=err
    // Submits VirtIO-GPU rect command (SET_SCANOUT / RESOURCE_FLUSH / TRANSFER_TO_HOST_2D) for resource_id=1!
    align 4
    contract disp_gpu_rect_cmd_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    disp_gpu_rect_cmd_locked:
        do
            let dr @ abi.s0, cmd @ abi.s1, xy @ abi.s2, wh @ abi.s3, boff @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                dr = a0
                cmd = a1
                xy = a2
                wh = a3
                boff = a4
                invoke virtio_gpu_prep_cmd
                t0 = xy
                t0 >>= 32
                mem32[r0 + 24] = t0:32                      // r.x
                mem32[r0 + 28] = xy:32                      // r.y
                t0 = wh
                t0 >>= 32
                mem32[r0 + 32] = t0:32                      // r.width
                mem32[r0 + 36] = wh:32                      // r.height
                t0 = 1
                a1 = 48
                if cmd == 0x0105 then
                    mem64[r0 + 40] = boff                   // TRANSFER_TO_HOST_2D offset
                    mem32[r0 + 48] = t0:32                  // resource_id = 1
                    a1 = 56
                elseif cmd == 0x0103 then
                    mem32[r0 + 44] = t0:32                  // SET_SCANOUT resource_id = 1
                else
                    mem32[r0 + 40] = t0:32                  // RESOURCE_FLUSH resource_id = 1
                end
                a0 := dr
                a2 = 24
                a3 = 0
                invoke virtio_gpu_cmd_locked
            end
            ret
        end

    // disp_gop_blit_locked(arg0=dr, arg1=bk, arg2=preq_ptr, arg3=dmg_ptr, arg4=dmg_cnt)
    // Multi-page per-rect scanline blitter from VMO backing pages into UEFI GOP WC framebuffer.
    align 4
    contract disp_gop_blit_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 224
        stack_net 0
    end
    disp_gop_blit_locked:
        do
            let in_dr @ abi.arg0, in_bk @ abi.arg1, in_req @ abi.arg2, in_dmg @ abi.arg3, in_dcnt @ abi.arg4
            let y @ abi.s0, src_off @ abi.s1, dst_va @ abi.s2, rem @ abi.s3, pages_va @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(fb_va: u64, fb_cap: u64, fb_pitch: u64, req_stride: u64, req_boff: u64, max_w: u64, max_h: u64, dmg_p: u64, dmg_n: u64, ri: u64, rx_b: u64, rw_b: u64, y_end: u64), align 16
                t0 = mem64[in_dr + DevRec.fb_va]
                if t0 == 0 then
                    goto .done
                end
                mem64[stack + frame.fb_va] = t0
                t0 = mem64[in_dr + DevRec.cap_bytes]
                mem64[stack + frame.fb_cap] = t0
                t0:32 = mem32[in_dr + DevRec.aux1]          // fb_pitch
                if t0 == 0 then
                    goto .done
                end
                mem64[stack + frame.fb_pitch] = t0
                t1:32 = mem32[in_dr + DevRec.aux0]          // fb_h
                if t1 == 0 then
                    goto .done
                end

                pages_va = mem64[in_bk + DispBacking.pages_pa_va]
                mem64[stack + frame.dmg_p] = in_dmg
                mem64[stack + frame.dmg_n] = in_dcnt

                // max_h = min(req.height, fb_h)
                a3:32 = mem32[in_req + devt.PresentReq.height]
                if a3 >u t1 then
                    a3 = t1
                end
                mem64[stack + frame.max_h] = a3

                // req_stride & req_boff
                a3:32 = mem32[in_req + devt.PresentReq.stride_bytes]
                mem64[stack + frame.req_stride] = a3
                t1 = mem64[in_req + devt.PresentReq.byte_offset]
                mem64[stack + frame.req_boff] = t1

                // max_w (in pixels) = min(req.width, fb_w, req_stride>>2, fb_pitch>>2)
                t1:32 = mem32[in_req + devt.PresentReq.width]
                a2 = a3
                a2 >>= 2
                if t1 >u a2 then
                    t1 = a2
                end
                a2 = t0
                a2 >>= 2
                if t1 >u a2 then
                    t1 = a2
                end
                a2:32 = mem32[in_dr + DevRec.block_bytes]   // fb_w
                if a2 ~= 0 then
                    if t1 >u a2 then
                        t1 = a2
                    end
                end
                if t1 == 0 then
                    goto .done
                end
                mem64[stack + frame.max_w] = t1

                // Loop over damage rects (or 1 full-frame rect if dmg_n == 0)
                t0 = 0
                mem64[stack + frame.ri] = t0
            .rect_loop:
                a0 = mem64[stack + frame.dmg_n]
                if a0 == 0 then
                    t0 = 0
                    mem64[stack + frame.rx_b] = t0
                    t1 = mem64[stack + frame.max_w]
                    t1 <<= 2
                    mem64[stack + frame.rw_b] = t1
                    y = 0
                    t1 = mem64[stack + frame.max_h]
                    mem64[stack + frame.y_end] = t1
                else
                    t0 = mem64[stack + frame.ri]
                    if t0 >=u a0 then
                        goto .done_rects
                    end
                    t0 <<= 4                                // * RectU32.SIZE (16)
                    t1 = mem64[stack + frame.dmg_p]
                    t0 += t1
                    a0:32 = mem32[t0 + devt.RectU32.x]
                    a1:32 = mem32[t0 + devt.RectU32.y]
                    a2:32 = mem32[t0 + devt.RectU32.w]
                    a3:32 = mem32[t0 + devt.RectU32.h]
                    t0 = mem64[stack + frame.max_w]
                    if a0 >=u t0 then
                        goto .next_rect
                    end
                    t1 = mem64[stack + frame.max_h]
                    if a1 >=u t1 then
                        goto .next_rect
                    end
                    if a2 == 0 then
                        goto .next_rect
                    end
                    if a3 == 0 then
                        goto .next_rect
                    end
                    t0 -= a0
                    if a2 >u t0 then
                        a2 := t0
                    end
                    t1 -= a1
                    if a3 >u t1 then
                        a3 := t1
                    end
                    // Align rx down to even pixel for fast 8-byte WC copies (expanding rw by 1 if needed)
                    t0 = a0
                    t0 &= 1
                    if t0 ~= 0 then
                        a0 -= 1
                        a2 += 1
                    end
                    a0 <<= 2
                    mem64[stack + frame.rx_b] = a0
                    a2 <<= 2
                    mem64[stack + frame.rw_b] = a2
                    y := a1
                    a1 += a3
                    mem64[stack + frame.y_end] = a1
                end

                t0 = mem64[stack + frame.y_end]
                while y <u t0 do
                    // Bounds check: (y + 1) * fb_pitch <= fb_cap
                    t0 = y
                    t0 += 1
                    t1 = mem64[stack + frame.fb_pitch]
                    t0 *= t1
                    t1 = mem64[stack + frame.fb_cap]
                    if t0 >u t1 then
                        break
                    end

                    // src_off = req.byte_offset + y * req.stride_bytes + rx_b
                    src_off = y
                    t0 = mem64[stack + frame.req_stride]
                    src_off *= t0
                    t0 = mem64[stack + frame.req_boff]
                    src_off += t0
                    t0 = mem64[stack + frame.rx_b]
                    src_off += t0

                    // dst_va = fb_va + y * fb_pitch + rx_b
                    dst_va = y
                    t1 = mem64[stack + frame.fb_pitch]
                    dst_va *= t1
                    t1 = mem64[stack + frame.fb_va]
                    dst_va += t1
                    dst_va += t0

                    rem = mem64[stack + frame.rw_b]
                    while rem ~= 0 do
                        a0 = src_off
                        a0 >>= typ.PAGE_SHIFT               // pg = src_off >> 12
                        a1 = src_off
                        a1 &= 4095                          // poff = src_off & 4095
                        movi @a2, 4096
                        a2 -= a1                            // 4096 - poff
                        if rem <u a2 then
                            a2 = rem
                        end                                 // a2 = chunk

                        // src_va = RUBY_HHDM_BASE + pages_pa_va[pg] + poff
                        a1 = mem64[pages_va + a0 * 8]
                        movi @t0, typ.RUBY_HHDM_BASE
                        a1 += t0
                        t0 = src_off
                        t0 &= 4095
                        a1 += t0                            // a1 = src_va
                        a0 := dst_va
                        t1 := a2                            // preserve chunk across smem.copy!
                        invoke smem.copy

                        src_off += t1
                        dst_va += t1
                        rem -= t1
                    end

                    y += 1
                    t0 = mem64[stack + frame.y_end]
                end

            .next_rect:
                t0 = mem64[stack + frame.dmg_n]
                if t0 ~= 0 then
                    t1 = mem64[stack + frame.ri]
                    t1 += 1
                    mem64[stack + frame.ri] = t1
                    goto .rect_loop
                end

            .done_rects:
                invoke mmio.wmb
            .done:
            end
            ret
        end

    // disp_gpu_present_locked(arg0=dr, arg1=bk, arg2=preq_ptr, arg3=dmg_ptr, arg4=dmg_cnt, cpu) -> ret0=err
    // Dynamic-mode multi-page VirtIO-GPU 2D backing attachment + per-rect TRANSFER_TO_HOST_2D + bounding-box RESOURCE_FLUSH.
    align 4
    contract disp_gpu_present_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 464
        stack_net 0
    end
    disp_gpu_present_locked:
        do
            let in_dr @ abi.arg0, in_bk @ abi.arg1, in_req @ abi.arg2, in_dmg @ abi.arg3, in_dcnt @ abi.arg4
            let dr @ abi.s0, bk @ abi.s1, req @ abi.s2, gw @ abi.s3, gh @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(dmg_p: u64, dmg_n: u64, disp_w: u64, disp_h: u64, ri: u64, bx0: u64, by0: u64, bx1: u64, by1: u64), align 16
                dr = in_dr
                bk = in_bk
                req = in_req
                mem64[stack + frame.dmg_p] = in_dmg
                mem64[stack + frame.dmg_n] = in_dcnt

                t0:32 = mem32[dr + DevRec.block_bytes]
                if t0 == 0 then
                    t0 = 640
                end
                mem64[stack + frame.disp_w] = t0
                t1:32 = mem32[dr + DevRec.aux0]
                if t1 == 0 then
                    t1 = 480
                end
                mem64[stack + frame.disp_h] = t1

                // Partial damage on VirtIO-GPU requires resource-matching stride (req.stride_bytes == disp_w * 4)!
                if in_dcnt ~= 0 then
                    a0:32 = mem32[req + devt.PresentReq.stride_bytes]
                    a1 = t0
                    a1 <<= 2
                    if a0 ~= a1 then
                        r0 = err.ERR_INVAL
                        goto .done
                    end
                end

                // One-time GPU 2D init (or re-init after MODESET_COMMIT): reuse 256 KiB attach DMA buffer!
                addr @t0, disp_gpu_inited
                t1:32 = mem32[t0]
                if t1:32 == 0 then
                    addr @t0, disp_gpu_att_pa
                    t1 = mem64[t0]
                    if t1 == 0 then
                        a0 = 6                                  // order-6 = 64 contiguous pages (256 KiB -> up to 16360 backing pages / 5K!)
                        a1 = 0
                        invoke pmm.pmm_alloc_order
                        if r1 ~= err.OK then
                            r0 := r1
                            goto .done
                        end
                        addr @t0, disp_gpu_att_pa
                        mem64[t0] = r0
                        movi @t1, typ.RUBY_HHDM_BASE
                        r0 += t1
                        addr @t0, disp_gpu_att_va
                        mem64[t0] = r0
                    end

                    // 1. RESOURCE_CREATE_2D (0x0101, res_id=1, fmt=2 B8G8R8X8_UNORM, disp_w x disp_h)
                    a0 := dr
                    a1 = 0x0101
                    invoke virtio_gpu_prep_cmd
                    t0 = 1
                    mem32[r0 + 24] = t0:32                  // resource_id = 1
                    t0 = 2
                    mem32[r0 + 28] = t0:32                  // B8G8R8X8_UNORM
                    t0 = mem64[stack + frame.disp_w]
                    mem32[r0 + 32] = t0:32
                    t0 = mem64[stack + frame.disp_h]
                    mem32[r0 + 36] = t0:32
                    a0 := dr
                    a1 = 40
                    a2 = 24
                    a3 = 0
                    invoke virtio_gpu_cmd_locked
                    if r0 ~= err.OK then
                        goto .done
                    end

                    addr @t0, disp_gpu_inited
                    t1 = 1
                    mem32[t0] = t1:32
                end

                // Re-attach backing only when backing_id changes
                t0 = mem64[bk + DispBacking.backing_id]
                addr @t1, disp_gpu_att_bid
                t1 = mem64[t1]
                if t0 ~= t1 then
                    if t1 ~= 0 then
                        // RESOURCE_DETACH_BACKING (0x0107, res_id=1)
                        a0 := dr
                        a1 = 0x0107
                        invoke disp_gpu_res_cmd_locked
                        t0 = 0
                        addr @t1, disp_gpu_att_bid
                        mem64[t1] = t0
                        if r0 ~= err.OK then
                            goto .done
                        end
                    end

                    // RESOURCE_ATTACH_BACKING (0x0106) with all backing pages (up to DISP_MAX_PAGES)
                    gw = mem64[bk + DispBacking.size_bytes]
                    gw >>= typ.PAGE_SHIFT                   // npages
                    movi @t0, devt.DISP_MAX_PAGES
                    if gw >u t0 then
                        r0 = err.ERR_RANGE
                        goto .done
                    end

                    addr @t0, disp_gpu_att_va
                    a0 = mem64[t0]
                    a1 = 32
                    invoke smem.zero
                    addr @t0, disp_gpu_att_va
                    a1 = mem64[t0]
                    t0 = 0x0106
                    mem32[a1 + 0] = t0:32
                    t0 = 1
                    mem32[a1 + 24] = t0:32                  // resource_id = 1
                    mem32[a1 + 28] = gw:32                  // nr_entries = npages

                    a1 += 32                                // ent = disp_gpu_att_va + 32
                    gh = mem64[bk + DispBacking.pages_pa_va]
                    a2 = 0
                    while a2 <u gw do
                        t0 = mem64[gh + a2 * 8]             // pages_pa[i]
                        mem64[a1 + 0] = t0
                        movi @t0, 4096
                        mem32[a1 + 8] = t0:32               // length = 4096
                        t0 = 0
                        mem32[a1 + 12] = t0:32              // padding = 0
                        a1 += 16
                        a2 += 1
                    end

                    a1 = gw
                    a1 <<= 4                                // npages * 16
                    a1 += 32                                // 32 + npages * 16
                    a0 := dr
                    a2 = 24
                    a3 = 1
                    invoke virtio_gpu_cmd_locked
                    if r0 ~= err.OK then
                        goto .done
                    end

                    t0 = mem64[bk + DispBacking.backing_id]
                    addr @t1, disp_gpu_att_bid
                    mem64[t1] = t0

                    // SET_SCANOUT (0x0103) AFTER RESOURCE_ATTACH_BACKING
                    a0 := dr
                    a1 = 0x0103
                    a2 = 0
                    a3 = mem64[stack + frame.disp_w]
                    a3 <<= 32
                    t0 = mem64[stack + frame.disp_h]
                    a3 |= t0
                    a4 = 0
                    invoke disp_gpu_rect_cmd_locked
                    if r0 ~= err.OK then
                        goto .done
                    end
                end

                // Compute copy_w = min(req.width, disp_w), copy_h = min(req.height, disp_h)
                gw:32 = mem32[req + devt.PresentReq.width]
                t0 = mem64[stack + frame.disp_w]
                if gw >u t0 then
                    gw := t0
                end
                gh:32 = mem32[req + devt.PresentReq.height]
                t0 = mem64[stack + frame.disp_h]
                if gh >u t0 then
                    gh := t0
                end

                t0 = mem64[stack + frame.dmg_n]
                if t0 == 0 then
                    // Legacy full-frame TRANSFER_TO_HOST_2D + RESOURCE_FLUSH
                    a0 := dr
                    a1 = 0x0105
                    a2 = 0
                    a3 = gw
                    a3 <<= 32
                    a3 |= gh
                    a4 = mem64[req + devt.PresentReq.byte_offset]
                    invoke disp_gpu_rect_cmd_locked
                    if r0 ~= err.OK then
                        goto .done
                    end

                    a0 := dr
                    a1 = 0x0104
                    a2 = 0
                    a3 = gw
                    a3 <<= 32
                    a3 |= gh
                    a4 = 0
                    invoke disp_gpu_rect_cmd_locked
                    goto .done
                end

                // Per-rect TRANSFER_TO_HOST_2D + single bounding-box RESOURCE_FLUSH!
                mem64[stack + frame.bx0] = gw
                mem64[stack + frame.by0] = gh
                t0 = 0
                mem64[stack + frame.bx1] = t0
                mem64[stack + frame.by1] = t0
                mem64[stack + frame.ri] = t0

            .gpu_dmg_loop:
                t0 = mem64[stack + frame.ri]
                t1 = mem64[stack + frame.dmg_n]
                if t0 >=u t1 then
                    goto .gpu_dmg_flush
                end
                t0 <<= 4
                t1 = mem64[stack + frame.dmg_p]
                t0 += t1
                a0:32 = mem32[t0 + devt.RectU32.x]
                a1:32 = mem32[t0 + devt.RectU32.y]
                a2:32 = mem32[t0 + devt.RectU32.w]
                a3:32 = mem32[t0 + devt.RectU32.h]
                if a0 >=u gw then
                    goto .gpu_dmg_next
                end
                if a1 >=u gh then
                    goto .gpu_dmg_next
                end
                if a2 == 0 then
                    goto .gpu_dmg_next
                end
                if a3 == 0 then
                    goto .gpu_dmg_next
                end
                t0 = gw
                t0 -= a0
                if a2 >u t0 then
                    a2 := t0
                end
                t1 = gh
                t1 -= a1
                if a3 >u t1 then
                    a3 := t1
                end

                // Expand flush bounding box
                t0 = mem64[stack + frame.bx0]
                if a0 <u t0 then
                    mem64[stack + frame.bx0] = a0
                end
                t0 = mem64[stack + frame.by0]
                if a1 <u t0 then
                    mem64[stack + frame.by0] = a1
                end
                t0 = a0
                t0 += a2
                t1 = mem64[stack + frame.bx1]
                if t0 >u t1 then
                    mem64[stack + frame.bx1] = t0
                end
                t0 = a1
                t0 += a3
                t1 = mem64[stack + frame.by1]
                if t0 >u t1 then
                    mem64[stack + frame.by1] = t0
                end

                // TRANSFER_TO_HOST_2D (0x0105): rect=(x,y,w,h), offset=boff+y*stride+x*4
                t0:32 = mem32[req + devt.PresentReq.stride_bytes]
                a4 = a1
                a4 *= t0
                t1 = a0
                t1 <<= 2
                a4 += t1
                t0 = mem64[req + devt.PresentReq.byte_offset]
                a4 += t0
                a2 <<= 32
                a3 |= a2                                    // (w<<32)|h
                a2 = a0
                a2 <<= 32
                a2 |= a1                                    // (x<<32)|y
                a0 := dr
                a1 = 0x0105
                invoke disp_gpu_rect_cmd_locked
                if r0 ~= err.OK then
                    goto .done
                end

            .gpu_dmg_next:
                t0 = mem64[stack + frame.ri]
                t0 += 1
                mem64[stack + frame.ri] = t0
                goto .gpu_dmg_loop

            .gpu_dmg_flush:
                a0 = mem64[stack + frame.bx0]
                a2 = mem64[stack + frame.bx1]
                a1 = mem64[stack + frame.by0]
                a3 = mem64[stack + frame.by1]
                if a2 <=u a0 then
                    r0 = err.OK
                    goto .done
                end
                if a3 <=u a1 then
                    r0 = err.OK
                    goto .done
                end
                a2 -= a0                                    // flush_w
                a3 -= a1                                    // flush_h
                a2 <<= 32
                a3 |= a2                                    // (flush_w<<32)|flush_h
                a2 = a0
                a2 <<= 32
                a2 |= a1                                    // (bx0<<32)|by0
                a0 := dr
                a1 = 0x0104
                a4 = 0
                invoke disp_gpu_rect_cmd_locked
            .done:
            end
            ret
        end

    // disp_submit_present(arg0=pt_i, arg1=sidx, arg2=ent_ptr, cpu) -> ret0=err
    // Validates PresentReq, rejects PRESENT_REQUIRE_DIRECT, reserves 2 CQ credits upfront,
    // executes real GOP WC copy or VirtIO-GPU 2D transfer+flush, posts honest PORT_EV_PRESENT_FB + PORT_EV_BUF_RELEASE!
    align 4
    contract disp_submit_present
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 1024
        stack_net 0
    end
    disp_submit_present:
        do
            let in_pt @ abi.arg0, in_si @ abi.arg1, in_ep @ abi.arg2
            let pt_i @ abi.s0, sidx @ abi.s1, uk @ abi.s2, saved @ abi.s3, pid @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(preq: u8[64], dmg_rects: u8[256], io_e: u64, dr_s: u64, bk_s: u64, dcnt_s: u64, dmg_va_s: u64), align 16
                pt_i = in_pt
                sidx = in_si
                uk = mem64[in_ep + ipc.IoSubmitEntry.user_key]

                // 1. Copy 64B PresentReq from user VA (carried in ent.buf_off!)
                addr_stack @a0, frame.preq
                a1 = mem64[in_ep + ipc.IoSubmitEntry.buf_off]
                a2 = devt.PresentReq.SIZE
                invoke uacc.copy_from_user
                if r0 ~= err.OK then
                    goto .done
                end

                // 2. Validate PresentReq honesty & geometry bounds
                addr_stack @t0, frame.preq
                t1:32 = mem32[t0 + devt.PresentReq.flags]
                t1 &= devt.PRESENT_REQUIRE_DIRECT
                if t1 ~= 0 then
                    goto .unsup
                end
                t1:32 = mem32[t0 + devt.PresentReq.damage_count]
                if t1:32 >u 16 then
                    goto .inval
                end
                mem64[stack + frame.dcnt_s] = t1
                a0 = 0
                mem64[stack + frame.dmg_va_s] = a0
                if t1 ~= 0 then
                    a1 = mem64[t0 + devt.PresentReq.damage_ptr]
                    if a1 == 0 then
                        goto .inval
                    end
                    a2 = t1
                    a2 <<= 4                            // dcnt * RectU32.SIZE (16)
                    addr_stack @a0, frame.dmg_rects
                    mem64[stack + frame.dmg_va_s] = a0
                    invoke uacc.copy_from_user
                    if r0 ~= err.OK then
                        goto .done
                    end
                    addr_stack @t0, frame.preq
                end
                t1 = mem16[t0 + devt.PresentReq.format]
                if t1 == 0 then
                    goto .inval
                end
                if t1 >u 2 then
                .unsup:
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end
                a0:32 = mem32[t0 + devt.PresentReq.width]
                a1:32 = mem32[t0 + devt.PresentReq.height]
                a2:32 = mem32[t0 + devt.PresentReq.stride_bytes]
                if a0:32 == 0 then
                    goto .inval
                end
                if a1:32 == 0 then
                    goto .inval
                end
                t1 = a0
                t1 <<= 2                                // width * 4
                if a2 <u t1 then
                .inval:
                    r0 = err.ERR_INVAL
                    goto .done
                end

                // 3. Reserve TWO CQ credits upfront (PORT_EV_PRESENT_FB + PORT_EV_BUF_RELEASE -> ERR_AGAIN if < 2!)
                pid = mem64[t0 + devt.PresentReq.present_id]
                a0 := pt_i
                a1 = 2
                a2 := pid
                invoke core.core_port_reserve_credits
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                pid := r0

                // 4. Execute GOP WC pixel copy or VirtIO-GPU 2D transfer+flush under dev_lock!
                invoke dev_lock_take
                saved := r0

                a0 := sidx
                invoke dev_resolve_session_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.io_e] = r1
                    goto .rel
                end
                mem64[stack + frame.dr_s] = r0

                // Lookup imported backing_id
                addr_stack @t0, frame.preq
                a0 = mem64[t0 + devt.PresentReq.backing_id]
                addr @t0, disp_backings
                a1 = 0
                t1 = 0
                while a1 <u MAX_DISP_BACKINGS do
                    a2:32 = mem32[t0 + DispBacking.in_use]
                    if a2:32 ~= 0 then
                        a2 = mem64[t0 + DispBacking.backing_id]
                        if a2 == a0 then
                            t1 := t0
                            break
                        end
                    end
                    t0 += DispBacking.SIZE
                    a1 += 1
                end
                if t1 == 0 then
                    t0 = err.ERR_INVAL
                    mem64[stack + frame.io_e] = t0
                    goto .rel
                end
                mem64[stack + frame.bk_s] = t1

                // Check backing size >= byte_offset + height * stride_bytes
                addr_stack @t0, frame.preq
                a0:32 = mem32[t0 + devt.PresentReq.height]
                a1:32 = mem32[t0 + devt.PresentReq.stride_bytes]
                a0 *= a1
                a1 = mem64[t0 + devt.PresentReq.byte_offset]
                a0 += a1
                a2 = mem64[t1 + DispBacking.size_bytes]
                if a0 >u a2 then
                    t0 = err.ERR_RANGE
                    mem64[stack + frame.io_e] = t0
                    goto .rel
                end

                // Backend A: UEFI GOP linear WC framebuffer, Backend B: VirtIO-GPU 2D
                a0 = mem64[stack + frame.dr_s]
                a1 = mem64[a0 + DevRec.fb_va]
                if a1 ~= 0 then
                    a1 = mem64[stack + frame.bk_s]
                    addr_stack @a2, frame.preq
                    a3 = mem64[stack + frame.dmg_va_s]
                    a4 = mem64[stack + frame.dcnt_s]
                    invoke disp_gop_blit_locked
                    t0 = err.OK
                    mem64[stack + frame.io_e] = t0
                    goto .rel
                end

                a1 = mem64[a0 + DevRec.common_va]
                if a1 ~= 0 then
                    a1 = mem64[stack + frame.bk_s]
                    addr_stack @a2, frame.preq
                    a3 = mem64[stack + frame.dmg_va_s]
                    a4 = mem64[stack + frame.dcnt_s]
                    invoke disp_gpu_present_locked
                    mem64[stack + frame.io_e] = r0
                    goto .rel
                end
                t0 = err.OK
                mem64[stack + frame.io_e] = t0

            .rel:
                a0 := saved
                invoke dev_lock_release

                // 5. Post Event 1: PORT_EV_PRESENT_FB (kind=6, honest PF_TIME_VALID=0, PF_SEQ_VALID=0!)
                a0 := pt_i
                a1 := uk
                a2 := pid
                a3 = mem64[stack + frame.io_e]
                if a3 == err.OK then
                    a4 = devt.PF_STATUS_LATCHED         // honest: latch_time=0, refresh_seq=0, flags=0!
                else
                    a4 = devt.PF_STATUS_FAILED
                end
                a5 = ipc.PORT_EV_PRESENT_FB
                invoke port_post_completion_ev

                // 6. Post Event 2: Terminal PORT_EV_BUF_RELEASE (kind=7) AFTER transfer/copy completes!
                a0 := pt_i
                a1 := uk
                a2 := pid
                a3 = mem64[stack + frame.io_e]
                addr_stack @t0, frame.preq
                a4 = mem64[t0 + devt.PresentReq.backing_id]
                a5 = ipc.PORT_EV_BUF_RELEASE
                invoke port_post_completion_ev
                r0 = err.OK
            .done:
            end
            ret
        end

    // ps2_io(arg0=op(0=flush, 1=out64, 2=out60, 3=in60), arg1=val) -> ret0=0/byte or 0xffffffff on err/arm64
    align 4
    contract ps2_io
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg2, abi.arg3, abi.ret0, flags
        stack_max 0
        stack_net 0
    end
    ps2_io:
        do
            let op @ abi.arg0, val @ abi.arg1, r0 @ abi.ret0
            if_arch x86
                cmp @op:32, 0
                je .flush
                cmp @op:32, 3
                je .read
                mov ecx, 4096
            .wibf:
                in al, 0x64
                test al, 2
                jz .w_ok
                dec ecx
                jnz .wibf
                jmp .fail
            .w_ok:
                mov eax, @val:32
                cmp @op:32, 1
                je .out64
                out 0x60, al
                xor eax, eax
                ret
            .out64:
                out 0x64, al
                xor eax, eax
                ret
            .read:
                mov ecx, 4096
            .robf:
                in al, 0x64
                test al, 1
                jnz .r_ok
                dec ecx
                jnz .robf
                jmp .fail
            .r_ok:
                xor eax, eax
                in al, 0x60
                ret
            .flush:
                xor eax, eax
                in al, 0x64
                cmp al, 0xff
                je .fail
                mov ecx, 32
            .fl:
                in al, 0x64
                cmp al, 0xff
                je .fail
                test al, 1
                jz .fl_ok
                in al, 0x60
                dec ecx
                jnz .fl
            .fl_ok:
                xor eax, eax
                ret
            .fail:
                mov eax, 0xffffffff
            elseif_arch aarch64
                mov x0, 0xffffffff
            end
            ret
        end

    // ps2_kbd_init() — Safe x86 PS/2 i8042 keyboard + AUX mouse probe & init (no-op on aarch64 or when i8042=off!)
    align 4
    contract ps2_kbd_init
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    ps2_kbd_init:
        do
            let cfg @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                a0 = 0
                a1 = 0
                invoke ps2_io
                if r0 ~= 0 then
                    goto .done
                end
                a0 = 1
                a1 = 0xa7                               // disable AUX mouse port during kbd init
                invoke ps2_io
                if r0 ~= 0 then
                    goto .done
                end
                a0 = 1
                a1 = 0xae                               // enable keyboard port
                invoke ps2_io
                if r0 ~= 0 then
                    goto .done
                end
                a0 = 1
                a1 = 0x20                               // read i8042 config byte
                invoke ps2_io
                if r0 ~= 0 then
                    goto .done
                end
                a0 = 3
                a1 = 0
                invoke ps2_io
                movi @t1, 0xffffffff
                if r0 == t1 then
                    goto .done
                end
                cfg := r0
                cfg &= 0xfc                             // clear IRQ12 for now
                cfg |= 0x40                             // ensure Set-1 scancode translation (bit 6)
                cfg |= 0x01                             // enable IRQ1 (bit 0)
                a0 = 1
                a1 = 0x60
                invoke ps2_io
                if r0 ~= 0 then
                    goto .done
                end
                a0 = 2
                a1 := cfg
                invoke ps2_io
                if r0 ~= 0 then
                    goto .done
                end
                a0 = 0
                a1 = 0
                invoke ps2_io
                addr @t0, ps2_present
                t1 = 1
                mem32[t0] = t1:32
                // Route PS/2 Keyboard IRQ1 (GSI 1 -> VEC_PS2_KBD_X64 = 49) on x86_64 IOAPIC
                invoke irq.irq_get_bsp_hw_id
                a3 := r0
                a0 = 1
                a1 = tt.VEC_PS2_KBD_X64
                a2 = 0
                invoke irq.irq_route_ioapic
                if r0 == err.OK then
                    addr @t0, dev_irq_enabled
                    t1 = 1
                    mem32[t0] = t1:32
                end
                addr @a0, str_dev_ps2
                invoke serial.write_cstr

                // Best-effort PS/2 AUX mouse init (bounded timeouts so keyboard-only hardware never hangs)
                a0 = 1
                a1 = 0xa8                               // enable AUX mouse port
                invoke ps2_io
                if r0 ~= 0 then
                    goto .done
                end
                t0 = cfg
                movi @t1, 0xdf
                t0 &= t1                                // clear bit 5 (enable AUX clock)
                t0 |= 0x02                              // enable IRQ12 (bit 1)
                a0 = 1
                a1 = 0x60
                invoke ps2_io
                if r0 ~= 0 then
                    goto .aux_disable
                end
                a0 = 2
                a1 := t0
                invoke ps2_io
                if r0 ~= 0 then
                    goto .aux_disable
                end
                // Send 0xD4 (write to AUX) + 0xF4 (Enable Data Reporting) & await 0xFA ACK
                a0 = 1
                a1 = 0xd4
                invoke ps2_io
                if r0 ~= 0 then
                    goto .aux_disable
                end
                a0 = 2
                a1 = 0xf4
                invoke ps2_io
                if r0 ~= 0 then
                    goto .aux_disable
                end
                a0 = 3
                a1 = 0
                invoke ps2_io
                if r0 == 0xfa then
                    addr @t0, ps2_aux_present
                    t1 = 1
                    mem32[t0] = t1:32
                    t1 = 0
                    addr @t0, ps2_aux_idx
                    mem32[t0] = t1:32
                    addr @t0, ps2_aux_btn
                    mem32[t0] = t1:32
                    invoke irq.irq_get_bsp_hw_id
                    a3 := r0
                    a0 = 12
                    a1 = tt.VEC_PS2_AUX_X64
                    a2 = 0
                    invoke irq.irq_route_ioapic
                    if r0 == err.OK then
                        addr @t0, dev_irq_enabled
                        t1 = 1
                        mem32[t0] = t1:32
                    end
                    a0 = 0
                    a1 = 0
                    invoke ps2_io
                    addr @a0, str_dev_ps2_aux
                    invoke serial.write_cstr
                    goto .done
                end
            .aux_disable:
                // Cleanly disable AUX port & IRQ12 on keyboard-only hardware
                a0 = 1
                a1 = 0xa7
                invoke ps2_io
                a0 = 1
                a1 = 0x60
                invoke ps2_io
                if r0 == 0 then
                    a0 = 2
                    a1 := cfg
                    invoke ps2_io
                end
                a0 = 0
                a1 = 0
                invoke ps2_io
            .done:
            end
            ret
        end

    // input_recompute_mods_locked() — recomputes public in_mods from private in_mod_bits
    align 4
    contract input_recompute_mods_locked
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    input_recompute_mods_locked:
        do
            let a0 @ abi.arg0, t0 @ abi.t0, t1 @ abi.t1
            addr @t0, in_mod_bits
            t0:32 = mem32[t0]
            t1 = 0
            // Shift (bits 0..1)
            a0 = t0
            a0 &= 0x03
            if a0 ~= 0 then
                t1 |= devt.MOD_SHIFT
            end
            // CapsLock (bit 8)
            a0 = t0
            a0 &= 0x100
            if a0 ~= 0 then
                t1 |= devt.MOD_CAPS
            end
            // Ctrl (bits 2..3)
            a0 = t0
            a0 &= 0x0c
            if a0 ~= 0 then
                t1 |= devt.MOD_CTRL
            end
            // Alt (bits 4..5)
            a0 = t0
            a0 &= 0x30
            if a0 ~= 0 then
                t1 |= devt.MOD_ALT
            end
            // Super (bits 6..7)
            a0 = t0
            a0 &= 0xc0
            if a0 ~= 0 then
                t1 |= devt.MOD_SUPER
            end
            addr @t0, in_mods
            mem32[t0] = t1:32
            ret
        end

    // input_ring_alloc_slot_locked(arg0=kind, arg1=flags, arg2=dev_id, arg3=code, arg4=max_used) -> ret0=slot_va or 0
    // Allocates next InputEvent ring slot if occupancy < max_used, fills common header & zeroes a..d, advances head!
    align 4
    contract input_ring_alloc_slot_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    input_ring_alloc_slot_locked:
        do
            let knd @ abi.arg0, flg @ abi.arg1, did @ abi.arg2, cod @ abi.arg3, lim @ abi.arg4, head @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, in_ring_head
            head:32 = mem32[t0]
            addr @t1, in_ring_tail
            t1:32 = mem32[t1]
            t0 = head
            t0 -= t1
            t0 &= IN_RING_MASK
            if t0 >=u lim then
                r0 = 0
                ret
            end

            t0 = head
            t1 = devt.InputEvent.SIZE
            t0 *= t1
            addr @t1, in_ring
            t0 += t1

            t1 = 0
            mem64[t0 + devt.InputEvent.timestamp_ns] = t1
            mem32[t0 + devt.InputEvent.a] = t1:32
            mem32[t0 + devt.InputEvent.b] = t1:32
            mem32[t0 + devt.InputEvent.c] = t1:32
            mem32[t0 + devt.InputEvent.d] = t1:32
            mem16[t0 + devt.InputEvent.kind] = knd
            mem16[t0 + devt.InputEvent.flags] = flg
            mem32[t0 + devt.InputEvent.device_id] = did:32
            mem32[t0 + devt.InputEvent.code] = cod:32

            addr @t1, in_seq
            r0 = mem64[t1]
            r0 += 1
            mem64[t1] = r0
            mem64[t0 + devt.InputEvent.seq] = r0
            addr @t1, in_mods
            r0:32 = mem32[t1]
            mem32[t0 + devt.InputEvent.mods] = r0:32

            head += 1
            head &= IN_RING_MASK
            addr @t1, in_ring_head
            mem32[t1] = head:32
            r0 := t0
            ret
        end

    // input_enqueue_ovf_locked() — writes IN_OVERFLOW_RESET into reserved ring slot if room exists
    align 4
    contract input_enqueue_ovf_locked
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 16
        stack_net 0
    end
    input_enqueue_ovf_locked:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                a0 = devt.IN_OVERFLOW_RESET
                a1 = 0
                a2 = 0
                addr @t0, in_btn_mask
                a3:32 = mem32[t0]
                a4 = IN_RING_CAP - 1
                invoke input_ring_alloc_slot_locked
                if r0 ~= 0 then
                    addr @t1, in_epoch
                    t0 = mem64[t1]
                    mem32[r0 + devt.InputEvent.a] = t0:32
                    t0 >>= 32
                    mem32[r0 + devt.InputEvent.b] = t0:32
                    addr @t1, in_dropped
                    t0:32 = mem32[t1]
                    mem32[r0 + devt.InputEvent.d] = t0:32
                end
            end
            ret
        end

    // input_trigger_ovf_locked(arg0=inc_epoch) — latches pause/overflow state & posts IN_OVERFLOW_RESET
    align 4
    contract input_trigger_ovf_locked
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 32
        stack_net 0
    end
    input_trigger_ovf_locked:
        do
            let a0 @ abi.arg0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                if a0 ~= 0 then
                    addr @t0, in_epoch
                    t1 = mem64[t0]
                    t1 += 1
                    mem64[t0] = t1
                end
                addr @t0, in_dropped
                t1:32 = mem32[t0]
                t1:32 += 1
                mem32[t0] = t1:32
                t1 = 1
                addr @t0, in_paused
                mem32[t0] = t1:32
                addr @t0, in_ovf_pending
                mem32[t0] = t1:32
                invoke input_enqueue_ovf_locked
            end
            ret
        end

    // ptr_reset_frame_locked() — clears accumulated pointer state for next SYN_REPORT frame
    align 4
    contract ptr_reset_frame_locked
        inputs    none
        outputs   none
        clobbers  abi.t0, abi.t1
        stack_max 0
        stack_net 0
    end
    ptr_reset_frame_locked:
        do
            let t0 @ abi.t0, t1 @ abi.t1
            t0 = 0
            addr @t1, ptr_dx
            mem32[t1] = t0:32
            addr @t1, ptr_dy
            mem32[t1] = t0:32
            addr @t1, ptr_has_abs
            mem32[t1] = t0:32
            addr @t1, ptr_has_rel
            mem32[t1] = t0:32
            addr @t1, ptr_wheel
            mem32[t1] = t0:32
            addr @t1, ptr_btn_cnt
            mem32[t1] = t0:32
            ret
        end

    // input_scale_abs(arg0=val, arg1=min, arg2=max) -> ret0=scaled 0..32767
    align 4
    contract input_scale_abs
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    input_scale_abs:
        do
            let val @ abi.arg0, lo @ abi.arg1, hi @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if val <u lo then
                val := lo
            end
            if val >u hi then
                val := hi
            end
            val -= lo
            hi -= lo
            if hi ~= 0 then
                movi @t0, 32767
                if hi ~= t0 then
                    val *= t0
                    if_arch x86
                        mov @t1, @hi
                        mov rax, @val
                        xor edx, edx
                        div @t1
                        mov @val, rax
                    elseif_arch aarch64
                        udiv @val, @val, @hi
                    end
                end
            end
            r0 := val
            ret
        end

    // input_post_hid_locked(arg0=src_id(0=virtio,1=ps2,2=xhci), arg1=hid_usage, arg2=val(0=up,1=down,2=rep))
    align 4
    contract input_post_hid_locked
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    input_post_hid_locked:
        do
            let in_src @ abi.arg0, in_hid @ abi.arg1, in_val @ abi.arg2
            let src @ abi.s0, hid @ abi.s1, flg @ abi.s2, val_s @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if in_hid == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                src = in_src
                hid = in_hid
                val_s = in_val
                flg = 0

                // Case 1: Modifier key (USB HID 0xE0..0xE7)
                if hid >=u 0xe0 then
                    if hid <=u 0xe7 then
                        t1 = hid
                        t1 -= 0xe0
                        addr @t0, hid_mod_bit_tbl
                        t0 = mem8[t0 + t1]
                        addr @a0, in_mod_bits
                        t1:32 = mem32[a0]
                        a1 = t1
                        a1 &= t0
                        if val_s == 0 then
                            if a1 == 0 then
                                goto .done              // never emit UP for unpressed modifier
                            end
                            t1 -= t0
                            mem32[a0] = t1:32
                            flg = devt.KEY_UP
                        else
                            if a1 ~= 0 then
                                flg = devt.KEY_REPEAT
                            else
                                t1 |= t0
                                mem32[a0] = t1:32
                                flg = devt.KEY_DOWN
                            end
                        end
                        invoke input_recompute_mods_locked
                        goto .enqueue
                    end
                    goto .done
                end

                if hid >=u 224 then
                    goto .done
                end

                // Case 2: Regular key (USB HID usage 1..223) — track per-source + merged 224-bit bitmap!
                t0 = hid
                t0 >>= 5                                // word idx 0..6
                t1 = hid
                t1 &= 31
                addr @a2, bit32_lut
                a2:32 = mem32[a2 + t1 * 4]
                if src == 0 then
                    addr @a0, in_src_bm0
                elseif src == 1 then
                    addr @a0, in_src_bm1
                else
                    addr @a0, in_src_bm2
                end
                a1:32 = mem32[a0 + t0 * 4]
                t1 = a1
                t1 &= a2
                if val_s == 0 then
                    if t1 == 0 then
                        goto .done                      // never emit UP for key not held on this source
                    end
                    a1 -= a2
                    mem32[a0 + t0 * 4] = a1:32
                    flg = devt.KEY_UP
                else
                    if t1 ~= 0 then
                        flg = devt.KEY_REPEAT           // already held -> repeat (never re-toggle CapsLock!)
                    else
                        a1 |= a2
                        mem32[a0 + t0 * 4] = a1:32
                        flg = devt.KEY_DOWN
                        if hid == 0x39 then             // CapsLock first press toggles MOD_CAPS!
                            addr @a0, in_mod_bits
                            t1:32 = mem32[a0]
                            t1 ^= 0x100
                            mem32[a0] = t1:32
                            invoke input_recompute_mods_locked
                        end
                    end
                end
                // Recompute merged authoritative word in_key_bitmap[w] = in_src_bm0[w] | in_src_bm1[w] | in_src_bm2[w]
                t0 = hid
                t0 >>= 5
                addr @a0, in_src_bm0
                a1:32 = mem32[a0 + t0 * 4]
                addr @a0, in_src_bm1
                t1:32 = mem32[a0 + t0 * 4]
                a1 |= t1
                addr @a0, in_src_bm2
                t1:32 = mem32[a0 + t0 * 4]
                a1 |= t1
                addr @a0, in_key_bitmap
                mem32[a0 + t0 * 4] = a1:32

            .enqueue:
                // If ring is paused (overflow pending), keep updating authoritative state above & count dropped!
                addr @t0, in_paused
                t1:32 = mem32[t0]
                if t1:32 ~= 0 then
                    addr @t0, in_dropped
                    t1:32 = mem32[t0]
                    t1:32 += 1
                    mem32[t0] = t1:32
                    goto .done
                end

                a0 = devt.IN_KEY
                a1 := flg
                a2 = src
                a2 += 1                                 // device_id: 1=virtio-kbd, 2=ps2, 3=xhci-kbd
                a3 = devt.HID_PAGE_KEYBOARD
                a3 <<= 16
                a3 |= hid                               // canonical USB HID (page << 16) | usage!
                a4 = IN_RING_CAP - 1
                invoke input_ring_alloc_slot_locked
                if r0 == 0 then
                    a0 = 1                              // increment in_epoch on ring overflow
                    invoke input_trigger_ovf_locked
                end
            .done:
            end
            ret
        end

    // input_post_evdev_locked(arg0=src_id(0=virtio,1=ps2), arg1=evdev_code, arg2=val(0=up,1=down,2=rep))
    align 4
    contract input_post_evdev_locked
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    input_post_evdev_locked:
        do
            let in_ev @ abi.arg1, t0 @ abi.t0, t1 @ abi.t1
            if in_ev >=u 128 then
                ret
            end
            addr @t0, evdev_to_hid_tbl
            t1 = mem8[t0 + in_ev]
            if t1 == 0 then
                ret
            end
            in_ev := t1
            tail_invoke input_post_hid_locked
        end

    // input_peek_ring_locked(arg0=dst_buf, arg1=max_cnt) -> ret0=copied_cnt (does NOT advance tail!)
    align 4
    contract input_peek_ring_locked
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    input_peek_ring_locked:
        do
            let in_dst @ abi.arg0, maxc @ abi.arg1, head @ abi.arg2, tail @ abi.arg3, dst @ abi.arg4
            let cnt @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            dst := in_dst
            addr @t0, in_ring_head
            head:32 = mem32[t0]
            addr @t0, in_ring_tail
            tail:32 = mem32[t0]
            cnt = 0
            while cnt <u maxc do
                if tail == head then
                    break
                end
                t0 = tail
                t1 = devt.InputEvent.SIZE
                t0 *= t1
                addr @t1, in_ring
                t0 += t1
                // Copy 48B (6 x u64)
                t1 = mem64[t0 + 0]
                mem64[dst + 0] = t1
                t1 = mem64[t0 + 8]
                mem64[dst + 8] = t1
                t1 = mem64[t0 + 16]
                mem64[dst + 16] = t1
                t1 = mem64[t0 + 24]
                mem64[dst + 24] = t1
                t1 = mem64[t0 + 32]
                mem64[dst + 32] = t1
                t1 = mem64[t0 + 40]
                mem64[dst + 40] = t1
                dst += devt.InputEvent.SIZE
                tail += 1
                tail &= IN_RING_MASK
                cnt += 1
            end
            ret
        end

    // input_advance_tail_locked(arg0=cnt) — advances in_ring_tail post-copyout (clamped to available)
    align 4
    contract input_advance_tail_locked
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    input_advance_tail_locked:
        do
            let cnt @ abi.arg0, avail @ abi.arg1, t0 @ abi.t0, t1 @ abi.t1
            addr @t0, in_ring_head
            avail:32 = mem32[t0]
            addr @t0, in_ring_tail
            t1:32 = mem32[t0]
            avail -= t1
            avail &= IN_RING_MASK
            if cnt >u avail then
                cnt := avail
            end
            t1 += cnt
            t1 &= IN_RING_MASK
            mem32[t0] = t1:32
            ret
        end

    // input_ack_snapshot_locked(arg0=ack_epoch) — resumes ring & purges synthetic injected bits post-copyout
    align 4
    contract input_ack_snapshot_locked
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    input_ack_snapshot_locked:
        do
            let ack @ abi.arg0, i @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1
            addr @t0, in_epoch
            t1 = mem64[t0]
            if ack ~= t1 then
                ret
            end
            t1 = 0
            addr @t0, in_paused
            mem32[t0] = t1:32
            addr @t0, in_ovf_pending
            mem32[t0] = t1:32
            addr @t0, in_ring_head
            mem32[t0] = t1:32
            addr @t0, in_ring_tail
            mem32[t0] = t1:32
            // Rebuild authoritative bitmap strictly from live hardware source bitmaps (clears B1 injected bits!)
            i = 0
            while i <u 7 do
                addr @t0, in_src_bm0
                t1:32 = mem32[t0 + i * 4]
                addr @t0, in_src_bm1
                a2:32 = mem32[t0 + i * 4]
                t1 |= a2
                addr @t0, in_src_bm2
                a2:32 = mem32[t0 + i * 4]
                t1 |= a2
                addr @t0, in_key_bitmap
                mem32[t0 + i * 4] = t1:32
                i += 1
            end
            ret
        end

    // input_post_ptr_sync_locked() — flushes accumulated pointer frame on SYN_REPORT:
    // 1) Coalesced IN_POINTER_MOVE (move before button so clicks land at post-move coordinates!)
    // 2) IN_POINTER_BTN edges updating authoritative in_btn_mask
    // 3) IN_POINTER_WHEEL (if any)
    align 4
    contract input_post_ptr_sync_locked
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    input_post_ptr_sync_locked:
        do
            let i @ abi.s0, cnt @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @t0, in_paused
                t1:32 = mem32[t0]
                if t1:32 ~= 0 then
                    goto .clear
                end

                // 1. Pointer motion (absolute and/or relative) with in-place coalescing!
                addr @t0, ptr_has_abs
                a0:32 = mem32[t0]
                addr @t0, ptr_has_rel
                a1:32 = mem32[t0]
                a0 |= a1
                if a0 ~= 0 then
                    addr @t0, in_ring_head
                    a0:32 = mem32[t0]
                    addr @t1, in_ring_tail
                    a1:32 = mem32[t1]
                    // Check if newest unread entry is already IN_POINTER_MOVE -> coalesce in-place!
                    if a0:32 ~= a1:32 then
                        a2 = a0
                        a2 -= 1
                        a2 &= IN_RING_MASK
                        t0 = a2
                        t1 = devt.InputEvent.SIZE
                        t0 *= t1
                        addr @t1, in_ring
                        t0 += t1
                        a3 = mem16[t0 + devt.InputEvent.kind]
                        if a3 == devt.IN_POINTER_MOVE then
                            addr @t1, ptr_dx
                            a3:32 = mem32[t1]
                            a2:32 = mem32[t0 + devt.InputEvent.a]
                            a2:32 += a3:32
                            mem32[t0 + devt.InputEvent.a] = a2:32
                            addr @t1, ptr_dy
                            a3:32 = mem32[t1]
                            a2:32 = mem32[t0 + devt.InputEvent.b]
                            a2:32 += a3:32
                            mem32[t0 + devt.InputEvent.b] = a2:32
                            addr @t1, ptr_has_abs
                            a3:32 = mem32[t1]
                            if a3:32 ~= 0 then
                                addr @t1, ptr_abs_x
                                a2:32 = mem32[t1]
                                mem32[t0 + devt.InputEvent.c] = a2:32
                                addr @t1, ptr_abs_y
                                a2:32 = mem32[t1]
                                mem32[t0 + devt.InputEvent.d] = a2:32
                                a2 = mem16[t0 + devt.InputEvent.flags]
                                a2 |= devt.PTR_F_ABS
                                mem16[t0 + devt.InputEvent.flags] = a2
                            end
                            goto .do_btns
                        end
                    end

                    // Otherwise enqueue new IN_POINTER_MOVE slot (reserve 1 slot for overflow sentinel!)
                    a0 = devt.IN_POINTER_MOVE
                    addr @t1, ptr_has_abs
                    a1:32 = mem32[t1]
                    if a1:32 ~= 0 then
                        a1 = devt.PTR_F_ABS
                    else
                        a1 = 0
                    end
                    a2 = 3                                  // device_id 3 = pointer
                    a3 = 0
                    a4 = IN_RING_CAP - 2
                    invoke input_ring_alloc_slot_locked
                    if r0 == 0 then
                        a0 = 0
                        invoke input_trigger_ovf_locked
                        goto .clear
                    end
                    addr @t1, ptr_dx
                    a1:32 = mem32[t1]
                    mem32[r0 + devt.InputEvent.a] = a1:32
                    addr @t1, ptr_dy
                    a1:32 = mem32[t1]
                    mem32[r0 + devt.InputEvent.b] = a1:32
                    addr @t1, ptr_abs_x
                    a1:32 = mem32[t1]
                    mem32[r0 + devt.InputEvent.c] = a1:32
                    addr @t1, ptr_abs_y
                    a1:32 = mem32[t1]
                    mem32[r0 + devt.InputEvent.d] = a1:32
                end

            .do_btns:
                addr @t0, ptr_btn_cnt
                cnt:32 = mem32[t0]
                i = 0
                while i <u cnt do
                    addr @t0, ptr_btn_code
                    a3 = mem8[t0 + i]                       // 1=left, 2=right, 3=middle
                    addr @t0, ptr_btn_down
                    a1 = mem8[t0 + i]                       // 1=down, 0=up
                    // Update authoritative in_btn_mask
                    if a3 >=u 1 then
                        if a3 <=u 3 then
                            a2 = 1
                            if a3 == 2 then
                                a2 = 2
                            elseif a3 == 3 then
                                a2 = 4
                            end
                            addr @t0, in_btn_mask
                            t1:32 = mem32[t0]
                            if a1 ~= 0 then
                                t1 |= a2
                            else
                                a2 = ~a2
                                t1 &= a2
                            end
                            mem32[t0] = t1:32
                        end
                    end

                    // Enqueue IN_POINTER_BTN
                    a0 = devt.IN_POINTER_BTN
                    if a1 ~= 0 then
                        a1 = devt.KEY_DOWN
                    else
                        a1 = devt.KEY_UP
                    end
                    a2 = 3
                    a4 = IN_RING_CAP - 2
                    invoke input_ring_alloc_slot_locked
                    if r0 == 0 then
                        a0 = 0
                        invoke input_trigger_ovf_locked
                        goto .clear
                    end
                    addr @t1, ptr_abs_x
                    a2:32 = mem32[t1]
                    mem32[r0 + devt.InputEvent.a] = a2:32
                    addr @t1, ptr_abs_y
                    a2:32 = mem32[t1]
                    mem32[r0 + devt.InputEvent.b] = a2:32
                    addr @t1, in_btn_mask
                    a2:32 = mem32[t1]
                    mem32[r0 + devt.InputEvent.c] = a2:32
                    i += 1
                end

                // 3. Wheel delta (if any)
                addr @t0, ptr_wheel
                cnt:32 = mem32[t0]
                if cnt:32 ~= 0 then
                    a0 = devt.IN_POINTER_WHEEL
                    a1 = 0
                    a2 = 3
                    a3 = 0
                    a4 = IN_RING_CAP - 2
                    invoke input_ring_alloc_slot_locked
                    if r0 ~= 0 then
                        a1 = 0
                        a1:32 -= cnt:32
                        t1 = 120
                        a1:32 *= t1:32
                        mem32[r0 + devt.InputEvent.b] = a1:32
                    end
                end

            .clear:
                invoke ptr_reset_frame_locked
            end
            ret
        end

    // dev_poll_input_locked() — drains ALL probed VirtIO-Input devices + x86 PS/2 (kbd + AUX mouse) + xHCI USB HID under dev_lock
    align 4
    contract dev_poll_input_locked
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 272
        stack_net 0
    end
    dev_poll_input_locked:
        do
            let dr @ abi.s0, qva @ abi.s1, cnt @ abi.s2, aidx @ abi.s3, vslot @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                // 1. Drain ALL probed Modern VirtIO-Input devices (keyboard, tablet, mouse in any order!)
                vslot = 0
                while vslot <u MAX_VIN_DEVS do
                    addr @t0, dev_vin_cnt
                    t1:32 = mem32[t0]
                    if vslot >=u t1 then
                        break
                    end
                    addr @t0, dev_vin_devs
                    t0:32 = mem32[t0 + vslot * 4]
                    if t0:32 ~= 0 then
                        invoke dev_slot
                        dr := t0
                        qva = mem64[dr + DevRec.vq + VirtqState.va]
                        aidx:32 = mem32[dr + DevRec.vq + VirtqState.avail_idx]
                        cnt = 0
                        while cnt <u VIRTQ_SIZE do
                            a0 := dr
                            a1 = 0
                            invoke virtio_vq_pop_used
                            movi @t0, 0xffffffff
                            if r0 == t0 then
                                break
                            end
                            a3 := r1                        // ulen (copy r1 before writing a2=rdx!)
                            a2 := r0                        // uid

                            if a2 <u VIRTQ_SIZE then
                                // Re-post descriptor a2 into avail.ring BEFORE invoking helper!
                                t0 = aidx
                                t0 &= (VIRTQ_SIZE - 1)
                                t0 <<= 1
                                t0 += VIRTQ_AVAIL_RING_OFF
                                mem16[qva + t0] = a2
                                aidx += 1
                                aidx &= 0xffff
                                if a3 >=u 8 then
                                    // Non-coherent ARM64 DMA sync: invalidate 8B event slot before reading!
                                    a0 = a2
                                    a0 <<= 3
                                    t1 = mem64[dr + DevRec.scratch_va]
                                    a0 += t1
                                    a1 = 8
                                    a2 = 2
                                    invoke mmio.dma_cache_sync
                                    t0 = mem64[dr + DevRec.vq + VirtqState.va]
                                    t1 = aidx
                                    t1 -= 1
                                    t1 &= (VIRTQ_SIZE - 1)
                                    t1 <<= 1
                                    t1 += VIRTQ_AVAIL_RING_OFF
                                    t0 = mem16[t0 + t1]     // reload uid
                                    t0 <<= 3
                                    t1 = mem64[dr + DevRec.scratch_va]
                                    t0 += t1                // &virtio_input_event { type: u16, code: u16, value: u32 }
                                    a0 = mem16[t0 + 0]      // type
                                    a1 = mem16[t0 + 2]      // code
                                    a3:32 = mem32[t0 + 4]   // value
                                    match a0
                                    when EV_KEY then
                                        if a1 <u 128 then
                                            a0 = 0          // src 0 = VirtIO-Input keyboard
                                            a2 := a3
                                            invoke input_post_evdev_locked
                                        elseif a1 >=u BTN_LEFT then
                                            if a1 <=u BTN_MIDDLE then
                                                addr @t0, ptr_btn_cnt
                                                t1:32 = mem32[t0]
                                                if t1 <u 4 then
                                                    a1 -= BTN_LEFT
                                                    a1 += 1         // 1=left, 2=right, 3=middle
                                                    addr @a2, ptr_btn_code
                                                    mem8[a2 + t1] = a1
                                                    if a3:32 ~= 0 then
                                                        a3 = 1
                                                    else
                                                        a3 = 0
                                                    end
                                                    addr @a2, ptr_btn_down
                                                    mem8[a2 + t1] = a3
                                                    t1 += 1
                                                    mem32[t0] = t1:32
                                                end
                                            end
                                        end
                                    when EV_REL then
                                        match a1
                                        when REL_X then
                                            addr @t0, ptr_dx
                                            t1:32 = mem32[t0]
                                            t1:32 += a3:32
                                            mem32[t0] = t1:32
                                            addr @t0, ptr_has_rel
                                            t1 = 1
                                            mem32[t0] = t1:32
                                        when REL_Y then
                                            addr @t0, ptr_dy
                                            t1:32 = mem32[t0]
                                            t1:32 += a3:32
                                            mem32[t0] = t1:32
                                            addr @t0, ptr_has_rel
                                            t1 = 1
                                            mem32[t0] = t1:32
                                        when REL_WHEEL then
                                            addr @t0, ptr_wheel
                                            t1:32 = mem32[t0]
                                            t1:32 += a3:32
                                            mem32[t0] = t1:32
                                        end
                                    when EV_ABS then
                                        if a1 == ABS_X then
                                            a0 := a3
                                            addr @t0, vin_abs_min_x
                                            a1:32 = mem32[t0 + vslot * 4]
                                            addr @t0, vin_abs_max_x
                                            a2:32 = mem32[t0 + vslot * 4]
                                            invoke input_scale_abs
                                            addr @t0, ptr_abs_x
                                            mem32[t0] = r0:32
                                            addr @t0, ptr_has_abs
                                            t1 = 1
                                            mem32[t0] = t1:32
                                        elseif a1 == ABS_Y then
                                            a0 := a3
                                            addr @t0, vin_abs_min_y
                                            a1:32 = mem32[t0 + vslot * 4]
                                            addr @t0, vin_abs_max_y
                                            a2:32 = mem32[t0 + vslot * 4]
                                            invoke input_scale_abs
                                            addr @t0, ptr_abs_y
                                            mem32[t0] = r0:32
                                            addr @t0, ptr_has_abs
                                            t1 = 1
                                            mem32[t0] = t1:32
                                        end
                                    when EV_SYN then
                                        if a1 == SYN_REPORT then
                                            invoke input_post_ptr_sync_locked
                                        elseif a1 == SYN_DROPPED then
                                            invoke ptr_reset_frame_locked
                                            a0 = 0
                                            a1 = 1
                                            invoke input_inject_sat_locked
                                        end
                                    end
                                end
                            end
                            cnt += 1
                        end
                        if cnt ~= 0 then
                            t0:32 = mem32[dr + DevRec.vq + VirtqState.avail_idx]
                            a2 = aidx
                            a2 -= t0
                            a2 &= 0xffff
                            a0 := dr
                            a1 = 0
                            invoke virtio_vq_commit_kick
                        end
                    end
                    vslot += 1
                end

                // 2. Drain x86 PS/2 i8042 keyboard FIFO (bounded to 32 bytes per poll; no-op on aarch64!)
                addr @t0, ps2_present
                t0:32 = mem32[t0]
                if t0:32 ~= 0 then
                    cnt = 0
                    while cnt <u 32 do
                        a0 = 0
                        a1 = 0
                        if_arch x86
                            xor eax, eax
                            in al, 0x64
                            mov @a0:32, eax
                            cmp al, 0xff
                            je .ps2_gone
                            test al, 1
                            jz .ps2_empty
                            in al, 0x60
                            mov @a1:32, eax
                            jmp .ps2_got
                        .ps2_gone:
                            mov @a0:32, 0xff
                            jmp .ps2_got
                        .ps2_empty:
                            xor @a0:32, @a0:32
                        .ps2_got:
                        elseif_arch aarch64
                            nop
                        end
                        if a0 == 0xff then
                            t1 = 0
                            addr @t0, ps2_present
                            mem32[t0] = t1:32
                            break
                        end
                        if a0 == 0 then
                            break
                        end
                        cnt += 1
                        // Handle AUX (mouse) bytes (status bit 5) as 3-byte PS/2 mouse packets
                        t0 = a0
                        t0 &= 0x20
                        if t0 ~= 0 then
                            addr @t0, ps2_aux_present
                            t0:32 = mem32[t0]
                            if t0:32 == 0 then
                                continue
                            end
                            addr @t0, ps2_aux_idx
                            t1:32 = mem32[t0]
                            if t1:32 == 0 then
                                a2 = a1
                                a2 &= 0x08              // bit 3 must be 1 on PS/2 packet byte 0
                                if a2 == 0 then
                                    continue
                                end
                                addr @a2, ps2_aux_pkt
                                mem8[a2 + 0] = a1
                                t1 = 1
                                mem32[t0] = t1:32
                                continue
                            elseif t1:32 == 1 then
                                addr @a2, ps2_aux_pkt
                                mem8[a2 + 1] = a1
                                t1 = 2
                                mem32[t0] = t1:32
                                continue
                            else
                                addr @a2, ps2_aux_pkt
                                mem8[a2 + 2] = a1
                                t1 = 0
                                mem32[t0] = t1:32
                                dr = mem8[a2 + 0]       // packet byte 0
                                a3 = mem8[a2 + 2]       // raw dy
                                a2 = mem8[a2 + 1]       // raw dx
                                t0 = dr
                                t0 &= 0xc0              // skip motion on X/Y overflow
                                if t0 == 0 then
                                    t0 = dr
                                    t0 &= 0x10          // X sign bit
                                    if t0 ~= 0 then
                                        movi @t0, 0xffffff00
                                        a2 |= t0
                                    end
                                    t0 = dr
                                    t0 &= 0x20          // Y sign bit
                                    if t0 ~= 0 then
                                        movi @t0, 0xffffff00
                                        a3 |= t0
                                    end
                                    // PS/2 Y axis is up-positive -> negate for screen down-positive
                                    t0 = 0
                                    t0:32 -= a3:32
                                    a3:32 := t0:32
                                    t0 = a2
                                    t0 |= a3
                                    if t0:32 ~= 0 then
                                        addr @t0, ptr_dx
                                        t1:32 = mem32[t0]
                                        t1:32 += a2:32
                                        mem32[t0] = t1:32
                                        addr @t0, ptr_dy
                                        t1:32 = mem32[t0]
                                        t1:32 += a3:32
                                        mem32[t0] = t1:32
                                        addr @t0, ptr_has_rel
                                        t1 = 1
                                        mem32[t0] = t1:32
                                    end
                                end
                                // Decode PS/2 buttons (bits 0..2: left, right, middle)
                                a2 = dr
                                a2 &= 7
                                addr @t0, ps2_aux_btn
                                a3:32 = mem32[t0]
                                mem32[t0] = a2:32
                                qva = a2
                                qva ^= a3
                                vslot = 0
                                while vslot <u 3 do
                                    addr @t0, bit32_lut
                                    t0:32 = mem32[t0 + vslot * 4]
                                    t1 = qva
                                    t1 &= t0
                                    if t1 ~= 0 then
                                        addr @a0, ptr_btn_cnt
                                        a1:32 = mem32[a0]
                                        if a1 <u 4 then
                                            a3 = vslot
                                            a3 += 1
                                            addr @t1, ptr_btn_code
                                            mem8[t1 + a1] = a3
                                            t1 = a2
                                            t1 &= t0
                                            if t1 ~= 0 then
                                                t1 = 1
                                            end
                                            addr @a3, ptr_btn_down
                                            mem8[a3 + a1] = t1
                                            a1 += 1
                                            mem32[a0] = a1:32
                                        end
                                    end
                                    vslot += 1
                                end
                                invoke input_post_ptr_sync_locked
                                continue
                            end
                        end
                        // Swallow remaining bytes of 6-byte Pause (0xE1) sequence
                        addr @t0, ps2_e1_rem
                        t1:32 = mem32[t0]
                        if t1:32 ~= 0 then
                            t1:32 -= 1
                            mem32[t0] = t1:32
                            continue
                        end
                        match a1
                        when 0xe1 then
                            t1 = 5
                            mem32[t0] = t1:32
                            continue
                        when 0xe0 then
                            t1 = 1
                            addr @t0, ps2_e0
                            mem32[t0] = t1:32
                            continue
                        when 0x00, 0xfa, 0xfe, 0xaa, 0xff then
                            continue
                        end
                        // Decode make/break
                        a2 = 1                          // DOWN
                        t0 = a1
                        t0 &= 0x80
                        if t0 ~= 0 then
                            a2 = 0                      // UP
                            a1 &= 0x7f
                        end
                        addr @t0, ps2_e0
                        t1:32 = mem32[t0]
                        if t1:32 ~= 0 then
                            t1 = 0
                            mem32[t0] = t1:32
                            // Drop fake-shift sequences (E0 2A / E0 36) so Shift never sticks!
                            if a1 <u 0x60 then
                                addr @t0, ps2_e0_to_evdev_tbl
                                t1 = mem8[t0 + a1]
                                if t1 ~= 0 then
                                    a0 = 1              // src 1 = PS/2 i8042
                                    a1 := t1
                                    invoke input_post_evdev_locked
                                end
                            end
                        else
                            if a1 >=u 1 then
                                if a1 <=u 0x58 then
                                    a0 = 1              // src 1 = PS/2 i8042
                                    invoke input_post_evdev_locked
                                end
                            end
                        end
                    end
                end

                // 3. Drain bare-metal xHCI USB 3.0 HID Boot Keyboard & Boot Mouse reports (bounded to 16 per poll)
                addr @t0, xhci_online
                t0:32 = mem32[t0]
                if t0:32 ~= 0 then
                    addr @t0, hw_drivers_ptr
                    t0 = mem64[t0]
                    if t0 ~= 0 then
                        dr = mem64[t0 + lt.HwDriversTable.xhci_poll_report]
                        if dr ~= 0 then
                            cnt = 0
                            while cnt <u 16 do
                                addr @a0, xhci_rep_buf
                                t0 := dr
                                invoke_ind @t0 // advise:contract lt.cb_hw_xhci_poll_fn
                                if r0 == 0 then
                                    break
                                end
                                if r0 == 1 then
                                    // 8-byte USB HID Boot Keyboard report: byte0=mods, byte2..7=6 usages
                                    addr @qva, xhci_rep_buf
                                    t0 = mem8[qva + 2]
                                    if t0 ~= 1 then         // ignore Phantom/RollOver (0x01)
                                        // Diff modifier bits 0..7 -> HID 0xE0..0xE7
                                        vslot = 0
                                        while vslot <u 8 do
                                            addr @t0, bit32_lut
                                            t1:32 = mem32[t0 + vslot * 4]
                                            a0 = mem8[qva + 0]
                                            addr @a1, xhci_prev_kbd
                                            a1 = mem8[a1 + 0]
                                            a2 = a0
                                            a2 ^= a1
                                            a2 &= t1
                                            if a2 ~= 0 then
                                                a2 = a0
                                                a2 &= t1
                                                if a2 ~= 0 then
                                                    a2 = 1
                                                end
                                                a0 = 2      // src 2 = xHCI USB HID
                                                a1 = vslot
                                                a1 += 0xe0
                                                invoke input_post_hid_locked
                                            end
                                            vslot += 1
                                        end
                                        // Emit key-ups for usages present in prev[2..7] but absent from rep[2..7]
                                        vslot = 2
                                        while vslot <u 8 do
                                            addr @t0, xhci_prev_kbd
                                            a1 = mem8[t0 + vslot]
                                            if a1 >=u 4 then
                                                if a1 <u 224 then
                                                    a3 = 0
                                                    aidx = 2
                                                    while aidx <u 8 do
                                                        t1 = mem8[qva + aidx]
                                                        if t1 == a1 then
                                                            a3 = 1
                                                            break
                                                        end
                                                        aidx += 1
                                                    end
                                                    if a3 == 0 then
                                                        a0 = 2
                                                        a2 = 0
                                                        invoke input_post_hid_locked
                                                    end
                                                end
                                            end
                                            vslot += 1
                                        end
                                        // Emit key-downs for usages present in rep[2..7] but absent from prev[2..7]
                                        vslot = 2
                                        while vslot <u 8 do
                                            a1 = mem8[qva + vslot]
                                            if a1 >=u 4 then
                                                if a1 <u 224 then
                                                    addr @t0, xhci_prev_kbd
                                                    a3 = 0
                                                    aidx = 2
                                                    while aidx <u 8 do
                                                        t1 = mem8[t0 + aidx]
                                                        if t1 == a1 then
                                                            a3 = 1
                                                            break
                                                        end
                                                        aidx += 1
                                                    end
                                                    if a3 == 0 then
                                                        a0 = 2
                                                        a2 = 1
                                                        invoke input_post_hid_locked
                                                    end
                                                end
                                            end
                                            vslot += 1
                                        end
                                        t0 = mem64[qva]
                                        addr @t1, xhci_prev_kbd
                                        mem64[t1] = t0
                                    end
                                elseif r0 == 2 then
                                    // 4-byte USB HID Boot Mouse report: byte0=btns, byte1=dx, byte2=dy, byte3=wheel
                                    addr @qva, xhci_rep_buf
                                    a1 = mem8[qva + 1]
                                    if a1 >=u 128 then
                                        movi @t0, 0xffffff00
                                        a1 |= t0
                                    end
                                    a2 = mem8[qva + 2]
                                    if a2 >=u 128 then
                                        movi @t0, 0xffffff00
                                        a2 |= t0
                                    end
                                    a3 = mem8[qva + 3]
                                    if a3 >=u 128 then
                                        movi @t0, 0xffffff00
                                        a3 |= t0
                                    end
                                    t0 = a1
                                    t0 |= a2
                                    if t0:32 ~= 0 then
                                        addr @t0, ptr_dx
                                        t1:32 = mem32[t0]
                                        t1:32 += a1:32
                                        mem32[t0] = t1:32
                                        addr @t0, ptr_dy
                                        t1:32 = mem32[t0]
                                        t1:32 += a2:32
                                        mem32[t0] = t1:32
                                        addr @t0, ptr_has_rel
                                        t1 = 1
                                        mem32[t0] = t1:32
                                    end
                                    if a3:32 ~= 0 then
                                        addr @t0, ptr_wheel
                                        t1:32 = mem32[t0]
                                        t1:32 += a3:32
                                        mem32[t0] = t1:32
                                    end
                                    // Diff mouse buttons (bits 0..2: left, right, middle)
                                    a2 = mem8[qva + 0]
                                    a2 &= 7
                                    addr @t0, xhci_prev_btn
                                    a3:32 = mem32[t0]
                                    mem32[t0] = a2:32
                                    aidx = a2
                                    aidx ^= a3
                                    vslot = 0
                                    while vslot <u 3 do
                                        addr @t0, bit32_lut
                                        t0:32 = mem32[t0 + vslot * 4]
                                        t1 = aidx
                                        t1 &= t0
                                        if t1 ~= 0 then
                                            addr @a0, ptr_btn_cnt
                                            a1:32 = mem32[a0]
                                            if a1 <u 4 then
                                                a3 = vslot
                                                a3 += 1
                                                addr @t1, ptr_btn_code
                                                mem8[t1 + a1] = a3
                                                t1 = a2
                                                t1 &= t0
                                                if t1 ~= 0 then
                                                    t1 = 1
                                                end
                                                addr @a3, ptr_btn_down
                                                mem8[a3 + a1] = t1
                                                a1 += 1
                                                mem32[a0] = a1:32
                                            end
                                        end
                                        vslot += 1
                                    end
                                    invoke input_post_ptr_sync_locked
                                end
                                cnt += 1
                            end
                        end
                    end
                end
            end
            ret
        end

    // input_inject_sat_locked(arg0=hid_usage, arg1=dropped_cnt) -> ret0=new_epoch
    align 4
    contract input_inject_sat_locked
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 48
        stack_net 0
    end
    input_inject_sat_locked:
        do
            let usage @ abi.arg0, dcnt @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            // Set authoritative key-down bit in 224-bit key_bitmap_words[0..6] (0 lost key-ups!)
            if usage <u 224 then
                t0 = usage
                t0 >>= 5                                // word idx 0..6
                t1 = usage
                t1 &= 31                                // bit idx
                addr @a2, bit32_lut
                a2:32 = mem32[a2 + t1 * 4]
                addr @t1, in_key_bitmap
                r0:32 = mem32[t1 + t0 * 4]
                r0:32 |= a2:32
                mem32[t1 + t0 * 4] = r0:32
            end
            addr @t0, in_epoch
            r0 = mem64[t0]
            r0 += 1
            mem64[t0] = r0
            addr @t0, in_dropped
            t1:32 = mem32[t0]
            t1:32 += dcnt:32
            mem32[t0] = t1:32
            t1 = 1
            addr @t0, in_paused
            mem32[t0] = t1:32
            addr @t0, in_ovf_pending
            mem32[t0] = t1:32
            frame save abi.lr, align 16
                invoke input_enqueue_ovf_locked
                addr @t0, in_epoch
                r0 = mem64[t0]
            end
            ret
        end

    // input_build_snapshot_locked(arg0=dst_48b, arg1=ack_epoch) -> ret0=epoch
    // Peek-only builder; post-copyout ack is handled by input_ack_snapshot_locked!
    align 4
    contract input_build_snapshot_locked
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    input_build_snapshot_locked:
        do
            let dst @ abi.arg0, ack @ abi.arg1, i @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            addr @t0, in_epoch
            t1 = mem64[t0]
            mem64[dst + devt.InputOverflowSnapshot.epoch] = t1
            addr @t0, in_dropped
            t1:32 = mem32[t0]
            mem32[dst + devt.InputOverflowSnapshot.dropped_count] = t1:32
            addr @t0, in_btn_mask
            t1:32 = mem32[t0]
            mem32[dst + devt.InputOverflowSnapshot.btn_mask] = t1:32
            addr @t0, in_mods
            t1:32 = mem32[t0]
            mem32[dst + devt.InputOverflowSnapshot.mods] = t1:32
            i = 0
            addr @t0, in_key_bitmap
            dst += devt.InputOverflowSnapshot.key_bitmap_words
            while i <u 7 do
                t1:32 = mem32[t0 + i * 4]
                mem32[dst + i * 4] = t1:32
                i += 1
            end
            addr @t0, in_epoch
            r0 = mem64[t0]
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
                t1:32 = mem32[r0 + DevRec.kind]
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
                t1:32 = mem32[t0 + DevRec.backend]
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
                t1 = mem64[t0 + DevRec.scratch_va]
                a0 = 0
                mem64[t1 + 0] = a0
                mem64[t1 + 8] = a0
                a0 := t1
                a1 = 64
                a2 = 1
                invoke mmio.dma_cache_sync
                t0 = mem64[stack + frame.dr_s]

                // desc[0]: 12B virtio_net_hdr, desc[1]: Ethernet frame in DmaBuf (Q1 = vq[1])
                a0 = mem64[t0 + DevRec.vq + VirtqState.SIZE + VirtqState.va]
                a1 = 0
                a2 = mem64[t0 + DevRec.scratch_pa]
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
                        a2:32 = mem32[a1 + DevRec.backend]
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
                        a2 = mem64[t0 + DevRec.scratch_pa]
                        a2 += 0x100
                        a2 += a4
                        a0 = mem64[t0 + DevRec.vq + VirtqState.va]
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
