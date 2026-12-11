// src/l0_abi/dev_types.asm — L0 ABI: Devices, DmaBuf, BlockVolume, Display, Input & Net (0 bytes emitted)
DEV_KIND_BLK                 = 1
DEV_KIND_NET                 = 2
DEV_KIND_RNG                 = 3
DEV_KIND_DISPLAY             = 4
DEV_KIND_INPUT               = 5
DEV_KIND_PCI_RAW             = 6
DEV_OP_MODESET_TEST             = 0x01
DEV_OP_MODESET_COMMIT           = 0x02
DEV_OP_PRESENT_IMPORT_BACKING   = 0x03
DEV_OP_PRESENT_RELEASE_BACKING  = 0x04
DEV_OP_INPUT_SNAPSHOT        = 0x04
DEV_OP_RNG_READ              = 0x05
DEV_OP_NET_MAC               = 0x06
DEV_OP_INPUT_READ            = 0x07
DEV_OP_DISPLAY_EDID          = 0x08         // arg0 = user_buf_va, arg1 = cap -> (edid_bytes_copied, OK)
// 0x10..0x13 retired (legacy in-kernel GFS ops removed; served by userspace storage.exe)
DEV_OP_BLK_SCOPE             = 0x14
DEV_OP_QUERY_RESET_CAPS      = 0x15         // query PCI_RESET_CAP_* bitmask for OBJ_DEVICE
DEV_OP_QUIESCE_RESET         = 0x16         // PID-1 privileged: bump lease_epoch, run reset ladder & re-init (or quarantine on timeout)
DEV_OP_PCI_CFG_READ          = 0x20         // arg0 = reg_off (4B-aligned < 4096) -> (val32, OK)
DEV_OP_PCI_CFG_WRITE         = 0x21         // arg0 = (val32 << 32) | reg_off (mediated PCI config write)
DEV_OP_PCI_BAR_INFO          = 0x22         // arg0 = bar_idx (0..5), arg1 = 0:size / 1:flags -> (val, OK) or ERR_NOT_FOUND
DEV_OP_PCI_MAP_BAR           = 0x23         // arg0 = bar_idx (0..5), arg1 = flags (bit0=WC_HINT) -> (vmo_handle, OK)
DEV_OP_PCI_IRQ_ACK           = 0x24         // unmask level-triggered INTx/SPI after userspace clears ISR -> (irq_count, OK)
DEV_OP_DMABUF_IOVA           = 0x25         // arg0 = dmabuf_h, arg1 = page_index -> (iova_pa, OK)
DEV_OP_PCI_CLAIM_RAW         = 0x26         // detach kernel driver on BDF, quiesce/reset & claim exclusive raw ownership
DEV_OP_PCI_MAP_BAR_RANGE     = 0x27         // arg0 = bar_idx | (flags << 8), arg1 = page-aligned offset, arg2 = page-aligned len -> (vmo_handle, OK)
DEV_OP_DMABUF_GET_SG         = 0x28         // arg0 = dmabuf_h, arg1 = user_out_va, arg2 = max_entries -> (entry_count, OK)
DEV_OP_FI_WEDGE              = 0x80         // arg: 0=off, 1=slow, 2=permanent (B5)
// 0x81 retired (legacy in-kernel FI_GFS_CUT removed)
DEV_OP_FI_INPUT_SAT          = 0x82         // arg: saturate input ring (B1)
PCI_RESET_CAP_SOFT           = 1 << 0       // device-native soft reset (VirtIO STATUS=0, NVMe CC.EN=0, xHCI HCRST, e1000e CTRL.RST)
PCI_RESET_CAP_FLR            = 1 << 1       // PCIe Cap ID 0x10, DevCap bit 28 (FLR_CAP)
PCI_RESET_CAP_PM_D3          = 1 << 2       // PCI PM Cap ID 0x01, PMCSR bit 3 (No_Soft_Reset == 0)
PCI_RESET_CAP_PCI            = 1 << 3       // PCIe-backed device with valid BDF
DMA_DIR_TO_DEV               = 1 << 0
DMA_DIR_FROM_DEV             = 1 << 1
DMA_DIR_BIDIR                = 3
DMA_SYNC_FOR_DEV             = 1 << 0
DMA_SYNC_FOR_CPU             = 1 << 1
BLOCK_SECTOR_BYTES           = 512
BLOCK_F_FUA                  = 1 << 0
BLOCK_F_ATOMIC               = 1 << 1
BLOCK_CQ_MEDIA               = 1 << 0
FMT_ARGB8888_PREMUL          = 1
FMT_XRGB8888                 = 2
PRESENT_MAILBOX              = 1 << 0
PRESENT_REQUIRE_DIRECT       = 1 << 1
PF_STATUS_LATCHED            = 1
PF_STATUS_DROPPED            = 2
PF_STATUS_FAILED             = 3
PF_TIME_VALID                = 1 << 0
PF_SEQ_VALID                 = 1 << 1
PF_DIRECT_SCANOUT            = 1 << 2
REL_F_CACHE_SYNC             = 1 << 0
REL_F_ENDPOINT_LOST          = 1 << 1
IN_KEY                       = 1
IN_TEXT                      = 2
IN_POINTER_MOVE              = 3
IN_POINTER_BTN               = 4
IN_POINTER_WHEEL             = 5
IN_OVERFLOW_RESET            = 8
PTR_F_ABS                    = 1 << 0
DISP_MAX_PAGES               = 16360            // max pages in 256 KiB VirtIO-GPU attach buffer (32+16360*16=0x3FEA0 < 0x3FF00; covers up to 5K 5120x2880!)
DISP_GPU_ATT_RESP_OFF        = 0x3FF00
KEY_DOWN                     = 1 << 0
KEY_UP                       = 1 << 1
KEY_REPEAT                   = 1 << 2
MOD_SHIFT                    = 1 << 0
MOD_CAPS                     = 1 << 1
MOD_CTRL                     = 1 << 2
MOD_ALT                      = 1 << 3
MOD_SUPER                    = 1 << 4
HID_PAGE_KEYBOARD            = 0x07

// ---- Frozen Wire Structs ----
struct DevInfo, layout=c
    kind:        u32                        // +0x00 DEV_KIND_*
    flags:       u32                        // +0x04
    cap_bytes:   u64                        // +0x08 blk bytes / fb size / net mtu
    block_bytes: u32                        // +0x10 sector bytes / fb width
    aux0:        u32                        // +0x14 fb height / queue count
    aux1:        u32                        // +0x18 fb pitch / mac_lo32
    aux2:        u32                        // +0x1C fb bpp / mac_hi16
    lease_epoch: u64                        // +0x20 current lease epoch
    vendor_dev:  u32                        // +0x28 (dev_id << 16) | vendor_id
    bdf:         u32                        // +0x2C PCI BDF
    reserved:    u8[16]                     // +0x30
end
assert DevInfo.SIZE == 64

struct Surface, layout=c
    backing_id:   u64                       // +0x00
    byte_offset:  u64                       // +0x08
    width:        u32                       // +0x10
    height:       u32                       // +0x14
    stride_bytes: u32                       // +0x18
    format:       u16                       // +0x1C FMT_*
    flags:        u16                       // +0x1E
end
assert Surface.SIZE == 32

struct PresentReq, layout=c
    backing_id:     u64                     // +0x00 (Surface inline)
    byte_offset:    u64                     // +0x08
    width:          u32                     // +0x10
    height:         u32                     // +0x14
    stride_bytes:   u32                     // +0x18
    format:         u16                     // +0x1C
    surf_flags:     u16                     // +0x1E
    present_id:     u64                     // +0x20
    damage_ptr:     u64                     // +0x28
    damage_count:   u32                     // +0x30
    flags:          u32                     // +0x34 PRESENT_*
    target_time_ns: u64                     // +0x38
end
assert PresentReq.SIZE == 64

struct RectU32, layout=c
    x:             u32                      // +0x00
    y:             u32                      // +0x04
    w:             u32                      // +0x08
    h:             u32                      // +0x0C
end
assert RectU32.SIZE == 16

struct PresentationFeedback, layout=c
    present_id:    u64                      // +0x00
    latch_time_ns: u64                      // +0x08
    refresh_seq:   u64                      // +0x10
    status:        u32                      // +0x18 PF_STATUS_*
    flags:         u32                      // +0x1C PF_*
end
assert PresentationFeedback.SIZE == 32

struct BufferRelease, layout=c
    present_id:    u64                      // +0x00
    backing_id:    u64                      // +0x08
    release_flags: u32                      // +0x10 REL_F_*
    pad:           u32                      // +0x14
end
assert BufferRelease.SIZE == 24

struct InputEvent, layout=c
    timestamp_ns: u64                       // +0x00
    seq:          u64                       // +0x08
    kind:         u16                       // +0x10 IN_*
    flags:        u16                       // +0x12
    mods:         u32                       // +0x14
    device_id:    u32                       // +0x18
    code:         u32                       // +0x1C
    a:            i32                       // +0x20
    b:            i32                       // +0x24
    c:            i32                       // +0x28
    d:            i32                       // +0x2C
end
assert InputEvent.SIZE == 48

struct InputOverflowSnapshot, layout=c
    epoch:            u64                   // +0x00
    dropped_count:    u32                   // +0x08
    btn_mask:         u32                   // +0x0C
    mods:             u32                   // +0x10
    key_bitmap_words: u32[7]                // +0x14
end
assert InputOverflowSnapshot.SIZE == 48

struct DmaSgEntry, layout=c
    iova:             u64                   // +0x00 device-visible IOVA (or identity host PA)
    len:              u64                   // +0x08 contiguous byte length
end
assert DmaSgEntry.SIZE == 16
