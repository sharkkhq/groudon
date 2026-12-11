// user/drivers/xhci/xhci.asm — Standalone Dual-Arch Bare-Metal xHCI USB 3.x/2.0 PCIe Microdriver
// Serves INP1 (OP_INFO=1, OP_PING_CMD=2, OP_ENUMERATE=3, OP_MSC_READ=4) over Slot 4 (H_DRV_CLIENT)
// using raw PCIe handle Slot 3 (H_DRV_PCI).
// Drives real xHCI Extended Capabilities (USBLEGSUP BIOS->OS handover, Supported Protocol USB2/USB3),
// 32B/64B Context Size (HCCPARAMS1.CSZ), Scratchpads (up to 1023), Command/Event/Transfer Rings,
// full USB 2.0/3.x Enumeration (std/usb/desc.asm), HID Report Descriptor Parsing (std/usb/hid.asm),
// and USB Mass Storage BOT/SCSI sector reading in slab-pooled pinned DmaBufs with full ARM64 DMA sync.
// Supports live RHO1 handover on Slot 5 (H_DRV_HANDOVER) and standby activation (entry_arg == 100).
// 100% PIC, 0 RWX, --no-simd, --contracts proven on sysv_x64 & aapcs64, 0% idle CPU.

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/sys_types.asm" as st
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/mem.asm" as mem
import "std/hash/crc32c.asm" as crc
import "std/usb/xhci.asm" as usb_xhci
import "std/usb/desc.asm" as usb_desc
import "std/usb/hid.asm" as usb_hid
import "user/lib/system_calls.asm" as usys
import "user/lib/handover.asm" as handover
import "user/lib/driver.asm" as drv

if_arch x86
    bits 64
end

export _start

// ---- xHCI PCI Class & Driver Constants ----
XHCI_PCI_CLASS          = 0x0c0330              // Serial Bus / USB / xHCI
XHCI_IMOD_DEFAULT       = 0x00000100            // 256 * 250 ns = ~64 us moderation

// PORTSC safe RWS preservation mask (preserves PP bit 9 & PIC/ind without writing RW1CS PED or RW1C bits)
PORTSC_PRESERVE_MASK    = 0x0E000200
PORTSC_CHANGE_BITS      = 0x00FE0000            // CSC | PEC | WRC | OCC | PRC | PLC | CEC

// USBLEGSUP / USBLEGCTLSTS bitmasks (xHCI 1.2 §7.1)
USBLEGSUP_BIOS_OWNED    = 1 << 16
USBLEGSUP_OS_OWNED      = 1 << 24
USBLEGCTL_SMI_CLR_MASK  = 0x1FFF0000            // clear legacy SMI enable bits [0..15]
USBLEGCTL_RW1C_BITS     = 0xE0000000            // clear latched SMI status bits [29..31]

// TRB Flags
TRB_FLAG_TC             = 1 << 1                // Link TRB Toggle Cycle
TRB_FLAG_ISP            = 1 << 2                // Interrupt on Short Packet
TRB_FLAG_IOC            = 1 << 5                // Interrupt on Completion
TRB_FLAG_IDT            = 1 << 6                // Immediate Data
TRB_FLAG_DIR_IN         = 1 << 16               // Data/Status Stage Direction = IN

// ---- Ring, Slab & Limit Constants ----
XHCI_RING_TRBS          = 256                   // 256 * 16 B = 4 KiB
XHCI_RING_USABLE        = 255                   // slot 255 is Link TRB
XHCI_MAX_SLOTS_CAP      = 16
XHCI_MAX_PORTS_CAP      = 32
XHCI_MAX_SCRATCHPADS    = 1023
XHCI_MAX_DEVS           = 16
XHCI_MAX_HID_FIELDS     = 64
XHCI_MAX_CFG_BYTES      = 2048
XHCI_MAX_HID_DESC_BYTES = 1024

// Single 68-page (272 KiB) slab DmaBuf: every xHCI object sits inside 1 physical 4 KiB page!
SLAB_PAGE_INPUT_CTX     = 0                     // Shared Input Context (<= 33 * 64 = 2112 B)
SLAB_PAGE_CTRL_BUF      = 1                     // Shared Control/Descriptor/HID bounce (4 KiB)
SLAB_PAGE_BULK_BUF      = 2                     // Shared BOT CBW(+0x000)/CSW(+0x040)/Data(+0x080)
SLAB_DEV_CTX_BASE       = 3                     // Pages 3..18: Device Context for slots 1..16
SLAB_EP0_RING_BASE      = 19                    // Pages 19..34: EP0 Transfer Ring for slots 1..16
SLAB_BULK_IN_BASE       = 35                    // Pages 35..50: Bulk IN Ring for slots 1..16
SLAB_BULK_OUT_BASE      = 51                    // Pages 51..66: Bulk OUT Ring for slots 1..16
SLAB_TOTAL_PAGES        = 68

BULK_CBW_OFF            = 0x000
BULK_CSW_OFF            = 0x040
BULK_DATA_OFF           = 0x080

// BOT (USB Mass Storage Bulk-Only Transport) signatures
BOT_CBW_SIG             = 0x43425355            // "USBC" LE
BOT_CSW_SIG             = 0x53425355            // "USBS" LE
BOT_CBW_SIZE            = 31
BOT_CSW_SIZE            = 13

// HID Usage Flags Summary Bits
HID_FLAG_KBD            = 1 << 0
HID_FLAG_MOUSE          = 1 << 1
HID_FLAG_TABLET         = 1 << 2
HID_FLAG_CONSUMER       = 1 << 3

XHCI_SLEEP_STEP_NS      = 1000000               // 1 ms Port-sleep quantum
XHCI_WAIT_SLICE_NS      = 5000000               // 5 ms IRQ wait slice
XHCI_CMD_TIMEOUT_NS     = 2000000000            // 2 s command/transfer timeout

// ---- INP1: xHCI Microdriver Channel Protocol ----
DRV_XHCI_MAGIC          = 0x31504E49            // "INP1" LE
DRV_XHCI_OP_INFO        = 1
DRV_XHCI_OP_PING_CMD    = 2
DRV_XHCI_OP_ENUMERATE   = 3
DRV_XHCI_OP_MSC_READ    = 4

struct DrvXhciReq, layout=c
    magic:      u32                             // +0x00 DRV_XHCI_MAGIC
    op:         u16                             // +0x04 DRV_XHCI_OP_*
    flags:      u16                             // +0x06 reserved (0)
    seq:        u64                             // +0x08 caller seq (or LBA for OP_MSC_READ)
end
assert DrvXhciReq.SIZE == 16

struct DrvXhciResp, layout=c
    magic:            u32                       // +0x00 DRV_XHCI_MAGIC
    status:           i32                       // +0x04 err.OK or negative error
    max_slots:        u16                       // +0x08 HCSPARAMS1.MaxSlots (capped)
    max_ports:        u16                       // +0x0A HCSPARAMS1.MaxPorts (capped)
    connected_ports:  u16                       // +0x0C live count of PORTSC.CCS==1 ports
    last_cc:          u16                       // +0x0E last xHCI completion code (1=SUCCESS)
    gen:              u32                       // +0x10 driver handover generation / epoch
    noop_completions: u32                       // +0x14 total completed hardware NO-OP Command TRBs
    seq:              u64                       // +0x18 echoed sequence number / LBA
end
assert DrvXhciResp.SIZE == 32

// Inline payload returned after DrvXhciResp for DRV_XHCI_OP_ENUMERATE (32 bytes)
struct DrvXhciEnumSummary, layout=c
    dev_count:        u32                       // +0x00 total enumerated USB devices
    hid_count:        u32                       // +0x04 parsed HID interfaces
    msc_count:        u32                       // +0x08 configured USB Mass Storage BOT devices
    total_hid_fields: u32                       // +0x0C total parsed HID report fields (std/usb/hid)
    msc_blocks:       u64                       // +0x10 block count of first MSC device
    msc_block_bytes:  u32                       // +0x18 block size (512) of first MSC device
    hid_flags:        u32                       // +0x1C HID_FLAG_* bitmask
end
assert DrvXhciEnumSummary.SIZE == 32

// Per-Endpoint Transfer Ring State (16 bytes)
struct XhciRing, layout=c
    page_idx:   u32                             // +0x00 page index within g_slab
    enq_idx:    u32                             // +0x04 producer TRB index (0..254)
    pcs:        u32                             // +0x08 producer cycle state (0 or 1)
    pad:        u32                             // +0x0C
end
assert XhciRing.SIZE == 16

// Enumerated USB Device Record (64 bytes, up to 16 devices)
struct UsbDevRec, layout=c
    slot_id:         u8                         // +0x00 xHCI Device Slot ID (1..16)
    port_id:         u8                         // +0x01 1-based Root Hub port
    speed:           u8                         // +0x02 PORTSC speed (1=FS,2=LS,3=HS,4=SS,5=SSP)
    dev_class:       u8                         // +0x03 bDeviceClass
    vid:             u16                        // +0x04 idVendor
    pid:             u16                        // +0x06 idProduct
    if_class:        u8                         // +0x08 primary interface class
    if_subclass:     u8                         // +0x09 primary interface subclass
    if_proto:        u8                         // +0x0A primary interface protocol
    bulk_in_ep:      u8                         // +0x0B Bulk IN EP number (1..15)
    bulk_out_ep:     u8                         // +0x0C Bulk OUT EP number (1..15)
    int_in_ep:       u8                         // +0x0D Interrupt IN EP number (1..15)
    hid_is_kbd:      u8                         // +0x0E
    hid_is_mouse:    u8                         // +0x0F
    hid_is_tablet:   u8                         // +0x10
    hid_is_consumer: u8                         // +0x11
    config_val:      u8                         // +0x12 active bConfigurationValue
    msc_ready:       u8                         // +0x13 1 if BOT/SCSI ready
    hid_field_count: u32                        // +0x14 parsed HidField count
    bulk_in_mps:     u16                        // +0x18 Bulk IN wMaxPacketSize
    bulk_out_mps:    u16                        // +0x1A Bulk OUT wMaxPacketSize
    msc_block_bytes: u32                        // +0x1C SCSI READ_CAPACITY block size
    msc_blocks:      u64                        // +0x20 SCSI READ_CAPACITY total blocks
    bulk_in_dci:     u8                         // +0x28 Bulk IN Device Context Index
    bulk_out_dci:    u8                         // +0x29 Bulk OUT Device Context Index
    _pad:            u8[22]                     // +0x2A..0x3F
end
assert UsbDevRec.SIZE == 64

// Temporary HID interface list collected during single-device Config Descriptor walk
struct HidIfInfo, layout=c
    iface_num:  u16
    report_len: u16
end
assert HidIfInfo.SIZE == 4

region bss, write, nobits, align=16
    g_port_h:           reserve u64
    g_sleep_port:       reserve u64
    g_has_ho:           reserve u64
    g_pci_bound:        reserve u64
    g_epoch:            reserve u64
    g_reqs:             reserve u64
    g_noop_completions: reserve u64
    g_bar0_va:          reserve u64
    g_bar0_vmo:         reserve u64
    g_bar0_size:        reserve u64
    g_op_base:          reserve u64
    g_rt_base:          reserve u64
    g_ir0_base:         reserve u64
    g_db_base:          reserve u64

    // Core controller rings & tables
    g_dcbaa_vmo:        reserve u64
    g_dcbaa_dma:        reserve u64
    g_dcbaa_va:         reserve u64
    g_dcbaa_iova:       reserve u64
    g_spa_vmo:          reserve u64
    g_spa_dma:          reserve u64
    g_spa_va:           reserve u64
    g_spa_iova:         reserve u64
    g_spa_bytes:        reserve u64
    g_spb_vmo:          reserve u64
    g_spb_dma:          reserve u64
    g_spb_va:           reserve u64
    g_spb_bytes:        reserve u64
    g_cmd_vmo:          reserve u64
    g_cmd_dma:          reserve u64
    g_cmd_va:           reserve u64
    g_cmd_iova:         reserve u64
    g_ev_vmo:           reserve u64
    g_ev_dma:           reserve u64
    g_ev_va:            reserve u64
    g_ev_iova:          reserve u64
    g_erst_vmo:         reserve u64
    g_erst_dma:         reserve u64
    g_erst_va:          reserve u64
    g_erst_iova:        reserve u64

    // Single 68-page slab DmaBuf for all Device/Input Contexts, EP Transfer Rings & Bounce Buffers
    g_slab_vmo:         reserve u64
    g_slab_dma:         reserve u64
    g_slab_va:          reserve u64
    g_slab_iova:        reserve u64[SLAB_TOTAL_PAGES]

    // Hardware capability & ring cursor state
    g_max_slots:        reserve u32
    g_max_ports:        reserve u32
    g_ctx_stride:       reserve u32             // 32 (CSZ=0) or 64 (CSZ=1)
    g_ac64:             reserve u32             // HCCPARAMS1.AC64
    g_cmd_idx:          reserve u32
    g_cmd_pcs:          reserve u32
    g_ev_idx:           reserve u32
    g_ev_ccs:           reserve u32
    g_last_cc:          reserve u32
    g_bot_tag:          reserve u32

    // Supported Protocol table (indexed 1..XHCI_MAX_PORTS_CAP)
    g_port_proto:       reserve u8[XHCI_MAX_PORTS_CAP + 4]
    g_port_slot_type:   reserve u8[XHCI_MAX_PORTS_CAP + 4]

    // Per-slot transfer ring descriptors (indexed 0..XHCI_MAX_SLOTS_CAP)
    g_ep0_rings:        reserve u8[(XHCI_MAX_SLOTS_CAP + 1) * XhciRing.SIZE]
    g_bin_rings:        reserve u8[(XHCI_MAX_SLOTS_CAP + 1) * XhciRing.SIZE]
    g_bout_rings:       reserve u8[(XHCI_MAX_SLOTS_CAP + 1) * XhciRing.SIZE]

    // Enumeration summary & device table
    g_enumerated:       reserve u32
    g_dev_count:        reserve u32
    g_hid_count:        reserve u32
    g_msc_count:        reserve u32
    g_total_hid_fields: reserve u32
    g_hid_flags:        reserve u32
    g_devs:             reserve u8[XHCI_MAX_DEVS * UsbDevRec.SIZE]

    // Scratch buffers for config descriptor walk & HID report field parsing
    g_cfg_copy:         reserve u8[XHCI_MAX_CFG_BYTES]
    g_hid_fields:       reserve u8[XHCI_MAX_HID_FIELDS * usb_hid.HidField.SIZE]
    g_hid_ifs:          reserve u8[8 * HidIfInfo.SIZE]

    // IPC & Handover buffers
    g_ev:               reserve u8[ipc.PortEvent.SIZE]
    g_req_buf:          reserve u8[64]
    g_resp_buf:         reserve u8[640]
    g_ho_msg:           reserve u8[handover.HandoverControlMsg.SIZE]
    g_ho_h:             reserve u64[8]
end

// ============================================================================
// Machine-Checked Function Contracts (--no-simd, dual-arch, PIC)
// ============================================================================

contract xhci_sleep_ns
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract xhci_wr64
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.t0, flags
    stack_max 32
    stack_net 0
end

contract xhci_write_erdp
    inputs    none
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end

contract xhci_ack_irq
    inputs    none
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 96
    stack_net 0
end

contract xhci_ev_pop
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 160
    stack_net 0
end

contract xhci_drain_and_ack_irq
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

contract xhci_wait_event
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 384
    stack_net 0
end

contract xhci_submit_cmd
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 512
    stack_net 0
end

contract xhci_run_noop
    inputs    none
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 576
    stack_net 0
end

contract xhci_count_connected_ports
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.ret0, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end

contract xhci_walk_xecp
    inputs    none
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

contract xhci_slab_ensure
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 320
    stack_net 0
end

contract xhci_ring_init
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 192
    stack_net 0
end

contract xhci_ring_push
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 224
    stack_net 0
end

contract xhci_ctrl_xfer
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 640
    stack_net 0
end

contract xhci_bulk_xfer
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 576
    stack_net 0
end

contract xhci_bot_cmd
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 768
    stack_net 0
end

contract xhci_bot_cmd_retry
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 896
    stack_net 0
end

contract xhci_reset_port
    inputs    abi.arg0
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

contract xhci_parse_hid_iface
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 1600
    stack_net 0
end

contract xhci_config_msc_eps
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 768
    stack_net 0
end

contract xhci_probe_msc
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 1024
    stack_net 0
end

contract xhci_enumerate_device
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 1920
    stack_net 0
end

contract xhci_enumerate_hub
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 2176
    stack_net 0
end

contract xhci_enumerate_all
    inputs    none
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 2304
    stack_net 0
end

contract xhci_msc_read_sector
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 2560
    stack_net 0
end

contract xhci_hw_quiesce
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 192
    stack_net 0
end

contract xhci_hw_init
    inputs    none
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 768
    stack_net 0
end

contract xhci_bind_active
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract xhci_unbind_active
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract xhci_send_ho
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

contract xhci_handle_client
    inputs    none
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 2816
    stack_net 0
end

contract xhci_handle_handover
    inputs    none
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 1024
    stack_net 0
end

contract xhci_wait_activate
    inputs    none
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 1024
    stack_net 0
end

contract _start
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 3072
    stack_net 0
end

region rodata, alloc, align=8
    emit crc.rodata
    emit usb_hid.rodata
end

region text, exec, align=16

    // xhci_sleep_ns(arg0=delta_ns) — tickless 0%-CPU bounded sleep on unbound g_sleep_port
    align 4
    xhci_sleep_ns:
        do
            let dt_s @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, locals(ev: u8[ipc.PortEvent.SIZE]), align 16
                dt_s := a0
                a0 = sc.SYS_CLOCK_MONOTONIC
                a1 = 0
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                a4 := r0
                a4 += dt_s
                a0 = sc.SYS_PORT_WAIT
                addr @t0, g_sleep_port
                a1 = mem64[t0]
                addr_stack @a2, frame.ev
                a3 = 1
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // xhci_wr64(arg0=reg_va, arg1=val64) — xHCI §5.5 low-then-high 32-bit MMIO register write
    align 4
    xhci_wr64:
        do
            let rva @ abi.s0, val @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, align 16
                rva := a0
                val := a1
                invoke drv.mmio_barrier
                mem32[rva + 0] = val:32
                t0 := val
                t0 >>= 32
                mem32[rva + 4] = t0:32
                invoke drv.mmio_barrier
            end
            ret
        end

    // xhci_write_erdp() — writes Interrupter 0 ERDP = (g_ev_iova + g_ev_idx*16) | EHB
    align 4
    xhci_write_erdp:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @t0, g_ir0_base
                a0 = mem64[t0]
                if a0 ~= 0 then
                    a0 += usb_xhci.IR_ERDP
                    addr @t0, g_ev_iova
                    a1 = mem64[t0]
                    addr @t0, g_ev_idx
                    t1:32 = mem32[t0]
                    t1 <<= 4
                    a1 += t1
                    a1 |= usb_xhci.ERDP_EHB
                    invoke xhci_wr64
                end
            end
            ret
        end

    // xhci_ack_irq() — writes ERDP|EHB, clears USBSTS.EINT & IMAN.IP (preserving IE) & acks PCI IRQ
    align 4
    xhci_ack_irq:
        do
            let a0 @ abi.arg0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                invoke xhci_write_erdp
                addr @t0, g_op_base
                t0 = mem64[t0]
                if t0 ~= 0 then
                    t1 = usb_xhci.USBSTS_EINT
                    mem32[t0 + usb_xhci.OP_USBSTS] = t1:32
                    invoke drv.mmio_barrier
                end
                addr @t0, g_ir0_base
                t0 = mem64[t0]
                if t0 ~= 0 then
                    t1:32 = mem32[t0 + usb_xhci.IR_IMAN]
                    t1 |= usb_xhci.IMAN_IP | usb_xhci.IMAN_IE
                    mem32[t0 + usb_xhci.IR_IMAN] = t1:32
                    invoke drv.mmio_barrier
                end
                movi @a0, drv.H_DRV_PCI
                invoke drv.pci_irq_ack
            end
            ret
        end

    // xhci_ev_pop(arg0=out_trb_va) -> ret0=1 if event popped else 0
    align 4
    xhci_ev_pop:
        do
            let out_s @ abi.s0, idx_s @ abi.s1, ccs_s @ abi.s2, trb_s @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                out_s := a0
                addr @t0, g_ev_idx
                idx_s:32 = mem32[t0]
                addr @t0, g_ev_ccs
                ccs_s:32 = mem32[t0]

                a1 := idx_s
                a1 <<= 4
                addr @t0, g_ev_va
                trb_s = mem64[t0]
                trb_s += a1

                addr @t0, g_ev_dma
                a0 = mem64[t0]
                a2 = usb_xhci.Trb.SIZE
                a3 = devt.DMA_SYNC_FOR_CPU
                invoke drv.dmabuf_sync
                invoke drv.mmio_barrier

                a0 := trb_s
                invoke usb_xhci.trb_cycle
                if r0 ~= ccs_s then
                    r0 = 0
                    goto .done
                end

                t1 = mem64[trb_s + usb_xhci.Trb.param]
                mem64[out_s + usb_xhci.Trb.param] = t1
                t1:32 = mem32[trb_s + usb_xhci.Trb.status]
                mem32[out_s + usb_xhci.Trb.status] = t1:32
                t1:32 = mem32[trb_s + usb_xhci.Trb.control]
                mem32[out_s + usb_xhci.Trb.control] = t1:32

                idx_s += 1
                if idx_s >=u XHCI_RING_TRBS then
                    idx_s = 0
                    ccs_s ^= 1
                end
                addr @t0, g_ev_idx
                mem32[t0] = idx_s:32
                addr @t0, g_ev_ccs
                mem32[t0] = ccs_s:32

                invoke xhci_write_erdp
                r0 = 1
            .done:
            end
            ret
        end

    // xhci_drain_and_ack_irq() — drains ready Event Ring TRBs, updates ERDP|EHB, clears EINT/IP & acks IRQ
    align 4
    xhci_drain_and_ack_irq:
        do
            let cnt_s @ abi.s0
            let a0 @ abi.arg0, r0 @ abi.ret0
            frame save abi.lr, abi.s0, locals(ev: usb_xhci.Trb), align 16
                cnt_s = 0
                while cnt_s <u XHCI_RING_TRBS do
                    addr_stack @a0, frame.ev
                    invoke xhci_ev_pop
                    if r0 == 0 then
                        break
                    end
                    cnt_s += 1
                end
                invoke xhci_ack_irq
            end
            ret
        end

    // xhci_wait_event(arg0=want_type, arg1=want_slot_or_0, arg2=out_trb_va, arg3=timeout_ns) -> ret0=err
    // Waits on Event Ring using real PCI IRQ wakeups on g_port_h (when bound) with 0% idle CPU.
    align 4
    xhci_wait_event:
        do
            let wtype_s @ abi.s0, wslot_s @ abi.s1, out_s @ abi.s2, t0_s @ abi.s3, lim_s @ abi.s4, spins @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(pev: u8[ipc.PortEvent.SIZE]), align 16
                wtype_s := a0
                wslot_s := a1
                out_s := a2
                lim_s := a3

                a0 = sc.SYS_CLOCK_MONOTONIC
                a1 = 0
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                t0_s := r0
                spins = 0

                while spins <u 4000 do
                    a0 := out_s
                    invoke xhci_ev_pop
                    if r0 ~= 0 then
                        a0 := out_s
                        invoke usb_xhci.trb_type
                        if r0 == wtype_s then
                            if wslot_s == 0 then
                                invoke xhci_ack_irq
                                r0 = err.OK
                                goto .done
                            end
                            a0 := out_s
                            invoke usb_xhci.trb_slot_id
                            if r0 == wslot_s then
                                invoke xhci_ack_irq
                                r0 = err.OK
                                goto .done
                            end
                        end
                        // Skip asynchronous Port Status Change / unrelated Event TRBs cleanly
                        continue
                    end

                    spins += 1
                    if spins <=u 16 then
                        if_arch x86
                            pause
                        elseif_arch aarch64
                            yield
                        end
                        continue
                    end

                    // Check deadline
                    a0 = sc.SYS_CLOCK_MONOTONIC
                    a1 = 0
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    t0 := r0
                    t0 -= t0_s
                    if t0 >=u lim_s then
                        r0 = err.ERR_TIMED_OUT
                        goto .done
                    end

                    // Wait ticklessly for PCI IRQ wakeup if bound, else bounded sleep on g_sleep_port
                    addr @t1, g_pci_bound
                    t1 = mem64[t1]
                    if t1 ~= 0 then
                        a4 := r0
                        movi @t1, XHCI_WAIT_SLICE_NS
                        a4 += t1
                        a0 = sc.SYS_PORT_WAIT
                        addr @t1, g_port_h
                        a1 = mem64[t1]
                        addr_stack @a2, frame.pev
                        a3 = 1
                        a5 = 0
                        invoke usys.u_syscall5
                        if r1 == err.OK then
                            addr_stack @t0, frame.pev
                            t1 = mem64[t0 + ipc.PortEvent.user_key]
                            if t1 == drv.DRV_KEY_PCI_IRQ then
                                invoke xhci_ack_irq
                            else
                                // Non-IRQ readiness event on g_port_h: sleep 1 ms to avoid spinning
                                movi @a0, XHCI_SLEEP_STEP_NS
                                invoke xhci_sleep_ns
                            end
                        end
                    else
                        movi @a0, XHCI_SLEEP_STEP_NS
                        invoke xhci_sleep_ns
                    end
                end
                r0 = err.ERR_TIMED_OUT
            .done:
            end
            ret
        end

    // xhci_submit_cmd(arg0=param64, arg1=status32, arg2=ctrl_no_cycle32, arg3=out_ev_trb_va) -> (ret0=cc, ret1=err)
    // Enqueues any Command TRB on the Command Ring, rings Host Doorbell 0, waits for Command Completion Event.
    align 4
    xhci_submit_cmd:
        do
            let par_s @ abi.s0, sts_s @ abi.s1, ctl_s @ abi.s2, out_s @ abi.s3, idx_s @ abi.s4, pcs_s @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(ev: usb_xhci.Trb), align 16
                par_s := a0
                sts_s := a1
                ctl_s := a2
                out_s := a3

                addr @t0, g_cmd_idx
                idx_s:32 = mem32[t0]
                addr @t0, g_cmd_pcs
                pcs_s:32 = mem32[t0]

                a1 := idx_s
                a1 <<= 4
                addr @t0, g_cmd_va
                t0 = mem64[t0]
                t0 += a1
                mem64[t0 + usb_xhci.Trb.param] = par_s
                mem32[t0 + usb_xhci.Trb.status] = sts_s:32
                t1 := ctl_s
                t1 |= pcs_s
                mem32[t0 + usb_xhci.Trb.control] = t1:32

                addr @t0, g_cmd_dma
                a0 = mem64[t0]
                a2 = usb_xhci.Trb.SIZE
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke drv.dmabuf_sync

                // Advance Command Ring producer index; update Link TRB at slot 255 & toggle PCS on wrap
                idx_s += 1
                if idx_s >=u XHCI_RING_USABLE then
                    addr @t0, g_cmd_va
                    t0 = mem64[t0]
                    t0 += XHCI_RING_USABLE * usb_xhci.Trb.SIZE
                    addr @t1, g_cmd_iova
                    t1 = mem64[t1]
                    mem64[t0 + usb_xhci.Trb.param] = t1
                    t1 = 0
                    mem32[t0 + usb_xhci.Trb.status] = t1:32
                    t1 = (usb_xhci.TRB_LINK << 10) | TRB_FLAG_TC
                    t1 |= pcs_s
                    mem32[t0 + usb_xhci.Trb.control] = t1:32

                    addr @t0, g_cmd_dma
                    a0 = mem64[t0]
                    a1 = XHCI_RING_USABLE * usb_xhci.Trb.SIZE
                    a2 = usb_xhci.Trb.SIZE
                    a3 = devt.DMA_SYNC_FOR_DEV
                    invoke drv.dmabuf_sync

                    idx_s = 0
                    pcs_s ^= 1
                end
                addr @t0, g_cmd_idx
                mem32[t0] = idx_s:32
                addr @t0, g_cmd_pcs
                mem32[t0] = pcs_s:32

                // Ring Host Controller Command Doorbell 0 (slot 0, target 0)
                invoke drv.mmio_barrier
                addr @t0, g_db_base
                t0 = mem64[t0]
                t1 = 0
                mem32[t0] = t1:32
                invoke drv.mmio_barrier

                // Wait for Command Completion Event (type = 33)
                a0 = usb_xhci.TRB_CMD_COMP_EVT
                a1 = 0
                addr_stack @a2, frame.ev
                movi @a3, XHCI_CMD_TIMEOUT_NS
                invoke xhci_wait_event
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end

                if out_s ~= 0 then
                    t0 = mem64[stack + frame.ev + usb_xhci.Trb.param]
                    mem64[out_s + usb_xhci.Trb.param] = t0
                    t0:32 = mem32[stack + frame.ev + usb_xhci.Trb.status]
                    mem32[out_s + usb_xhci.Trb.status] = t0:32
                    t0:32 = mem32[stack + frame.ev + usb_xhci.Trb.control]
                    mem32[out_s + usb_xhci.Trb.control] = t0:32
                end

                addr_stack @a0, frame.ev
                invoke usb_xhci.trb_cc
                addr @t0, g_last_cc
                mem32[t0] = r0:32
                if r0 == usb_xhci.CC_SUCCESS then
                    r1 = err.OK
                else
                    r1 = err.ERR_IO
                end
            .done:
            end
            ret
        end

    // xhci_run_noop() -> (ret0=cc, ret1=err)
    align 4
    xhci_run_noop:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, align 16
                a0 = 0
                a1 = 0
                a2 = (usb_xhci.TRB_NOOP_CMD << 10)
                a3 = 0
                invoke xhci_submit_cmd
                if r1 == err.OK then
                    addr @t0, g_noop_completions
                    t1 = mem64[t0]
                    t1 += 1
                    mem64[t0] = t1
                end
            end
            ret
        end

    // xhci_count_connected_ports() -> ret0=live count of Root Hub ports with PORTSC.CCS == 1
    align 4
    xhci_count_connected_ports:
        do
            let op_s @ abi.s0, nports @ abi.s1, i_s @ abi.s2, cnt_s @ abi.s3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                addr @t0, g_op_base
                op_s = mem64[t0]
                addr @t0, g_max_ports
                nports:32 = mem32[t0]
                cnt_s = 0
                if op_s ~= 0 then
                    invoke drv.mmio_barrier
                    i_s = 0
                    while i_s <u nports do
                        t0 := i_s
                        t0 <<= 4
                        t0 += usb_xhci.OP_PORTS_BASE
                        t0 += op_s
                        t1:32 = mem32[t0]
                        t1 &= usb_xhci.PORTSC_CCS
                        if t1 ~= 0 then
                            cnt_s += 1
                        end
                        i_s += 1
                    end
                end
                r0 := cnt_s
            end
            ret
        end

    // xhci_walk_xecp() — walks HCCPARAMS1.xECP bounded list:
    //   Cap ID 1 (USBLEGSUP): claims OS ownership, waits ticklessly <= 500 ms for BIOS release, clears SMI enables
    //   Cap ID 2 (Supported Protocol): populates g_port_proto[1..MaxPorts] (2 vs 3) and g_port_slot_type
    align 4
    xhci_walk_xecp:
        do
            let bar_s @ abi.s0, bsz_s @ abi.s1, off_s @ abi.s2, hops_s @ abi.s3, tmp_s @ abi.s4, cnt_s @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                addr @a0, g_port_proto
                a1 = XHCI_MAX_PORTS_CAP + 4
                invoke mem.zero
                addr @a0, g_port_slot_type
                a1 = XHCI_MAX_PORTS_CAP + 4
                invoke mem.zero

                addr @t0, g_bar0_va
                bar_s = mem64[t0]
                addr @t0, g_bar0_size
                bsz_s = mem64[t0]
                if bar_s == 0 then
                    goto .done
                end
                if bsz_s <u 0x20 then
                    goto .done
                end

                invoke drv.mmio_barrier
                t0:32 = mem32[bar_s + usb_xhci.CAP_HCCPARAMS1]
                // AC64 = bit 0
                t1 := t0
                t1 &= 1
                addr @a0, g_ac64
                mem32[a0] = t1:32
                // CSZ = bit 2 -> g_ctx_stride = 64 if CSZ != 0 else 32
                t1 := t0
                t1 &= 4
                if t1 ~= 0 then
                    a1 = 64
                else
                    a1 = 32
                end
                addr @a0, g_ctx_stride
                mem32[a0] = a1:32

                // xECP = bits [31:16] in DWORDs
                off_s := t0
                off_s >>= 16
                off_s &= 0xffff
                off_s <<= 2
                if off_s == 0 then
                    goto .done
                end

                hops_s = 0
                while hops_s <u 64 do
                    t0 := off_s
                    t0 &= 3
                    if t0 ~= 0 then
                        break
                    end
                    t0 := off_s
                    t0 += 4
                    if t0 >u bsz_s then
                        break
                    end

                    invoke drv.mmio_barrier
                    tmp_s:32 = mem32[bar_s + off_s]
                    movi @t1, 0xffffffff
                    if tmp_s:32 == t1:32 then
                        break
                    end

                    t0 := tmp_s
                    t0 &= 0xff                              // Cap ID
                    if t0 == usb_xhci.XECP_LEGACY then
                        // Cap ID 1: USBLEGSUP — set HC_OS_OWNED, wait ticklessly <= 500 ms for BIOS release
                        t1 := tmp_s
                        movi @a0, USBLEGSUP_OS_OWNED
                        t1 |= a0
                        mem32[bar_s + off_s] = t1:32
                        invoke drv.mmio_barrier

                        cnt_s = 500
                        while cnt_s ~= 0 do
                            invoke drv.mmio_barrier
                            t1:32 = mem32[bar_s + off_s]
                            movi @a0, USBLEGSUP_BIOS_OWNED
                            t1 &= a0
                            if t1 == 0 then
                                break
                            end
                            movi @a0, XHCI_SLEEP_STEP_NS
                            invoke xhci_sleep_ns
                            cnt_s -= 1
                        end

                        // Clear legacy SMI enables in USBLEGCTLSTS (+4) and clear RW1C status bits
                        t0 := off_s
                        t0 += 8
                        if t0 <=u bsz_s then
                            a1 := bar_s
                            a1 += off_s
                            t1:32 = mem32[a1 + 4]
                            movi @a0, USBLEGCTL_SMI_CLR_MASK
                            t1 &= a0
                            movi @a0, USBLEGCTL_RW1C_BITS
                            t1 |= a0
                            mem32[a1 + 4] = t1:32
                            invoke drv.mmio_barrier
                        end
                    elseif t0 == usb_xhci.XECP_PROTOCOL then
                        // Cap ID 2: Supported Protocol — record USB2 (2) vs USB3 (3) & slot_type per port
                        t0 := off_s
                        t0 += 16
                        if t0 <=u bsz_s then
                            a0 := tmp_s
                            a0 >>= 24
                            a0 &= 0xff                      // rev_major (2 or 3)
                            a1 := bar_s
                            a1 += off_s
                            t0:32 = mem32[a1 + 8]
                            t1 := t0
                            t1 &= 0xff                      // port_off (1-based)
                            cnt_s := t0
                            cnt_s >>= 8
                            cnt_s &= 0xff                   // port_cnt
                            a1:32 = mem32[a1 + 12]
                            a1 &= 0x1f                      // slot_type

                            while cnt_s ~= 0 do
                                if t1 >=u 1 then
                                    if t1 <=u XHCI_MAX_PORTS_CAP then
                                        addr @t0, g_port_proto
                                        mem8[t0 + t1] = a0
                                        addr @t0, g_port_slot_type
                                        mem8[t0 + t1] = a1
                                    end
                                end
                                t1 += 1
                                cnt_s -= 1
                            end
                        end
                    end

                    // Advance to next extended capability (relative DWORD offset in bits [15:8])
                    t0 := tmp_s
                    t0 >>= 8
                    t0 &= 0xff
                    if t0 == 0 then
                        break
                    end
                    t0 <<= 2
                    off_s += t0
                    hops_s += 1
                end
            .done:
            end
            ret
        end

    // xhci_slab_ensure() -> ret0=err
    // Allocates (once) or zeroes (on RESUME_LOCAL) the single 68-page slab DmaBuf & caches per-page IOVAs.
    align 4
    xhci_slab_ensure:
        do
            let i_s @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, locals(tmp_iova: u64), align 16
                addr @t0, g_slab_va
                a0 = mem64[t0]
                if a0 == 0 then
                    movi @a0, drv.H_DRV_PCI
                    movi @a1, SLAB_TOTAL_PAGES * typ.PAGE_SIZE
                    a2 = devt.DMA_DIR_BIDIR
                    addr @a3, g_slab_vmo
                    addr @a4, g_slab_dma
                    addr_stack @a5, frame.tmp_iova
                    invoke drv.dmabuf_alloc
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    addr @t0, g_slab_va
                    mem64[t0] = r0

                    // Cache exact per-page IOVA for all 68 pages (zero assumption of physical contiguity!)
                    i_s = 0
                    while i_s <u SLAB_TOTAL_PAGES do
                        movi @a0, drv.H_DRV_PCI
                        addr @t0, g_slab_dma
                        a1 = mem64[t0]
                        a2 := i_s
                        invoke drv.dmabuf_page_iova
                        if r1 ~= err.OK then
                            r0 := r1
                            goto .done
                        end
                        addr @t0, g_slab_iova
                        mem64[t0 + i_s * 8] = r0
                        i_s += 1
                    end
                else
                    movi @a1, SLAB_TOTAL_PAGES * typ.PAGE_SIZE
                    invoke mem.zero
                end

                addr @t0, g_slab_dma
                a0 = mem64[t0]
                a1 = 0
                movi @a2, SLAB_TOTAL_PAGES * typ.PAGE_SIZE
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke drv.dmabuf_sync
                r0 = err.OK
            .done:
            end
            ret
        end

    // xhci_ring_init(arg0=ring_ptr, arg1=slab_page_idx)
    // Zeroes the 1-page Transfer Ring in g_slab, writes Link TRB at slot 255, syncs FOR_DEV.
    align 4
    xhci_ring_init:
        do
            let rng_s @ abi.s0, pg_s @ abi.s1, va_s @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                rng_s := a0
                pg_s := a1

                mem32[rng_s + XhciRing.page_idx] = pg_s:32
                t0 = 0
                mem32[rng_s + XhciRing.enq_idx] = t0:32
                t0 = 1
                mem32[rng_s + XhciRing.pcs] = t0:32
                t0 = 0
                mem32[rng_s + XhciRing.pad] = t0:32

                addr @t0, g_slab_va
                va_s = mem64[t0]
                t1 := pg_s
                t1 <<= typ.PAGE_SHIFT
                va_s += t1

                a0 := va_s
                movi @a1, typ.PAGE_SIZE
                invoke mem.zero

                // Link TRB at index 255 pointing back to ring base IOVA with TC=1, C=1
                addr @t0, g_slab_iova
                t1 = mem64[t0 + pg_s * 8]
                t0 := va_s
                t0 += XHCI_RING_USABLE * usb_xhci.Trb.SIZE
                mem64[t0 + usb_xhci.Trb.param] = t1
                t1 = 0
                mem32[t0 + usb_xhci.Trb.status] = t1:32
                t1 = (usb_xhci.TRB_LINK << 10) | TRB_FLAG_TC | 1
                mem32[t0 + usb_xhci.Trb.control] = t1:32

                addr @t0, g_slab_dma
                a0 = mem64[t0]
                a1 := pg_s
                a1 <<= typ.PAGE_SHIFT
                movi @a2, typ.PAGE_SIZE
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke drv.dmabuf_sync
            end
            ret
        end

    // xhci_ring_push(arg0=ring_ptr, arg1=param64, arg2=status32, arg3=ctrl_no_cycle32)
    // Enqueues one TRB on a slab-backed Transfer Ring, handling wrap + Link TRB + DMA sync.
    align 4
    xhci_ring_push:
        do
            let rng_s @ abi.s0, par_s @ abi.s1, sts_s @ abi.s2, ctl_s @ abi.s3, pg_s @ abi.s4, idx_s @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(pcs_v: u64, base_va: u64), align 16
                rng_s := a0
                par_s := a1
                sts_s := a2
                ctl_s := a3

                pg_s:32 = mem32[rng_s + XhciRing.page_idx]
                idx_s:32 = mem32[rng_s + XhciRing.enq_idx]
                t0:32 = mem32[rng_s + XhciRing.pcs]
                mem64[stack + frame.pcs_v] = t0

                addr @t0, g_slab_va
                t0 = mem64[t0]
                t1 := pg_s
                t1 <<= typ.PAGE_SHIFT
                t0 += t1
                mem64[stack + frame.base_va] = t0

                t1 := idx_s
                t1 <<= 4
                t0 += t1
                mem64[t0 + usb_xhci.Trb.param] = par_s
                mem32[t0 + usb_xhci.Trb.status] = sts_s:32
                t1 = mem64[stack + frame.pcs_v]
                t1 |= ctl_s
                mem32[t0 + usb_xhci.Trb.control] = t1:32

                addr @t0, g_slab_dma
                a0 = mem64[t0]
                a1 := pg_s
                a1 <<= typ.PAGE_SHIFT
                t1 := idx_s
                t1 <<= 4
                a1 += t1
                a2 = usb_xhci.Trb.SIZE
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke drv.dmabuf_sync

                idx_s += 1
                if idx_s >=u XHCI_RING_USABLE then
                    t0 = mem64[stack + frame.base_va]
                    t0 += XHCI_RING_USABLE * usb_xhci.Trb.SIZE
                    addr @t1, g_slab_iova
                    t1 = mem64[t1 + pg_s * 8]
                    mem64[t0 + usb_xhci.Trb.param] = t1
                    t1 = 0
                    mem32[t0 + usb_xhci.Trb.status] = t1:32
                    t1 = (usb_xhci.TRB_LINK << 10) | TRB_FLAG_TC
                    a0 = mem64[stack + frame.pcs_v]
                    t1 |= a0
                    mem32[t0 + usb_xhci.Trb.control] = t1:32

                    addr @t0, g_slab_dma
                    a0 = mem64[t0]
                    a1 := pg_s
                    a1 <<= typ.PAGE_SHIFT
                    a1 += XHCI_RING_USABLE * usb_xhci.Trb.SIZE
                    a2 = usb_xhci.Trb.SIZE
                    a3 = devt.DMA_SYNC_FOR_DEV
                    invoke drv.dmabuf_sync

                    idx_s = 0
                    a0 = mem64[stack + frame.pcs_v]
                    a0 ^= 1
                    mem64[stack + frame.pcs_v] = a0
                end

                mem32[rng_s + XhciRing.enq_idx] = idx_s:32
                a0 = mem64[stack + frame.pcs_v]
                mem32[rng_s + XhciRing.pcs] = a0:32
            end
            ret
        end

    // xhci_ctrl_xfer(arg0=slot_id, arg1=setup_u64, arg2=data_len, arg3=dir_in) -> (ret0=actual_bytes, ret1=err)
    // Executes a full Setup -> [Data] -> Status Control Transfer on EP0 using SLAB_PAGE_CTRL_BUF.
    align 4
    xhci_ctrl_xfer:
        do
            let slot_s @ abi.s0, setup_s @ abi.s1, dlen_s @ abi.s2, dir_s @ abi.s3, rng_s @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ev: usb_xhci.Trb), align 16
                slot_s := a0
                setup_s := a1
                dlen_s := a2
                dir_s := a3

                // Locate EP0 XhciRing for slot_id
                addr @rng_s, g_ep0_rings
                t0 := slot_s
                t0 <<= 4                                // * XhciRing.SIZE (16)
                rng_s += t0

                // Sync bounce buffer before transfer
                if dlen_s ~= 0 then
                    addr @t0, g_slab_dma
                    a0 = mem64[t0]
                    movi @a1, SLAB_PAGE_CTRL_BUF * typ.PAGE_SIZE
                    a2 := dlen_s
                    if dir_s ~= 0 then
                        a3 = devt.DMA_SYNC_FOR_CPU
                    else
                        a3 = devt.DMA_SYNC_FOR_DEV
                    end
                    invoke drv.dmabuf_sync
                end

                // 1. Setup Stage TRB: IDT=1, TRT = 0 (no data), 2 (OUT), 3 (IN)
                a0 := rng_s
                a1 := setup_s
                a2 = 8                                  // Transfer Length = 8
                a3 = (usb_xhci.TRB_SETUP << 10) | TRB_FLAG_IDT
                if dlen_s ~= 0 then
                    if dir_s ~= 0 then
                        a3 |= (3 << 16)                 // TRT = IN Data Stage
                    else
                        a3 |= (2 << 16)                 // TRT = OUT Data Stage
                    end
                end
                invoke xhci_ring_push

                // 2. Optional Data Stage TRB
                if dlen_s ~= 0 then
                    a0 := rng_s
                    addr @t0, g_slab_iova
                    a1 = mem64[t0 + SLAB_PAGE_CTRL_BUF * 8]
                    a2 := dlen_s
                    a3 = (usb_xhci.TRB_DATA << 10)
                    if dir_s ~= 0 then
                        a3 |= TRB_FLAG_DIR_IN
                    end
                    invoke xhci_ring_push
                end

                // 3. Status Stage TRB: IOC=1, DIR = 0 if (dlen>0 && dir_in) else 1
                a0 := rng_s
                a1 = 0
                a2 = 0
                a3 = (usb_xhci.TRB_STATUS << 10) | TRB_FLAG_IOC
                if dlen_s == 0 then
                    a3 |= TRB_FLAG_DIR_IN
                elseif dir_s == 0 then
                    a3 |= TRB_FLAG_DIR_IN
                end
                invoke xhci_ring_push

                // Ring Device Doorbell[slot_id] with target = 1 (EP0 DCI)
                invoke drv.mmio_barrier
                addr @t0, g_db_base
                t0 = mem64[t0]
                t1 := slot_s
                t1 <<= 2
                t0 += t1
                t1 = 1
                mem32[t0] = t1:32
                invoke drv.mmio_barrier

                // Wait for Transfer Event TRB (type = 32) for slot_s
                a0 = usb_xhci.TRB_TRANSFER_EVT
                a1 := slot_s
                addr_stack @a2, frame.ev
                movi @a3, XHCI_CMD_TIMEOUT_NS
                invoke xhci_wait_event
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end

                addr_stack @a0, frame.ev
                invoke usb_xhci.trb_cc
                addr @t0, g_last_cc
                mem32[t0] = r0:32
                if r0 ~= usb_xhci.CC_SUCCESS then
                    if r0 ~= usb_xhci.CC_SHORT_PKT then
                        r0 = 0
                        r1 = err.ERR_IO
                        goto .done
                    end
                end

                // Sync bounce buffer FOR_CPU on IN transfer
                if dlen_s ~= 0 then
                    if dir_s ~= 0 then
                        addr @t0, g_slab_dma
                        a0 = mem64[t0]
                        movi @a1, SLAB_PAGE_CTRL_BUF * typ.PAGE_SIZE
                        a2 := dlen_s
                        a3 = devt.DMA_SYNC_FOR_CPU
                        invoke drv.dmabuf_sync
                        invoke drv.mmio_barrier
                    end
                end

                // Actual transferred bytes = dlen_s - residual (clamped)
                t0:32 = mem32[stack + frame.ev + usb_xhci.Trb.status]
                movi @t1, 0x00ffffff
                t0 &= t1
                if t0 <=u dlen_s then
                    r0 := dlen_s
                    r0 -= t0
                else
                    r0 := dlen_s
                end
                r1 = err.OK
            .done:
            end
            ret
        end

    // xhci_bulk_xfer(arg0=slot_id, arg1=dci, arg2=ring_ptr, arg3=bulk_page_off, arg4=len_and_dir) -> (ret0=actual, ret1=err)
    // arg4: bits[31:0] = byte_len, bit 32 = 1 for IN (Bulk IN), 0 for OUT (Bulk OUT).
    // Uses SLAB_PAGE_BULK_BUF + bulk_page_off.
    align 4
    xhci_bulk_xfer:
        do
            let slot_s @ abi.s0, dci_s @ abi.s1, rng_s @ abi.s2, off_s @ abi.s3, len_s @ abi.s4, dir_s @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(ev: usb_xhci.Trb), align 16
                slot_s := a0
                dci_s := a1
                rng_s := a2
                off_s := a3
                len_s := a4
                movi @t0, 0xffffffff
                len_s &= t0
                dir_s := a4
                dir_s >>= 32
                dir_s &= 1

                addr @t0, g_slab_dma
                a0 = mem64[t0]
                movi @a1, SLAB_PAGE_BULK_BUF * typ.PAGE_SIZE
                a1 += off_s
                a2 := len_s
                if dir_s ~= 0 then
                    a3 = devt.DMA_SYNC_FOR_CPU
                else
                    a3 = devt.DMA_SYNC_FOR_DEV
                end
                invoke drv.dmabuf_sync

                // Push Normal TRB (type=1, IOC=1, ISP=1 on IN)
                a0 := rng_s
                addr @t0, g_slab_iova
                a1 = mem64[t0 + SLAB_PAGE_BULK_BUF * 8]
                a1 += off_s
                a2 := len_s
                a3 = (usb_xhci.TRB_NORMAL << 10) | TRB_FLAG_IOC
                if dir_s ~= 0 then
                    a3 |= TRB_FLAG_ISP
                end
                invoke xhci_ring_push

                // Ring Doorbell[slot_id] with target = dci_s
                invoke drv.mmio_barrier
                addr @t0, g_db_base
                t0 = mem64[t0]
                t1 := slot_s
                t1 <<= 2
                t0 += t1
                mem32[t0] = dci_s:32
                invoke drv.mmio_barrier

                // Wait for Transfer Event TRB (type=32) for slot_s
                a0 = usb_xhci.TRB_TRANSFER_EVT
                a1 := slot_s
                addr_stack @a2, frame.ev
                movi @a3, XHCI_CMD_TIMEOUT_NS
                invoke xhci_wait_event
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end

                addr_stack @a0, frame.ev
                invoke usb_xhci.trb_cc
                addr @t0, g_last_cc
                mem32[t0] = r0:32
                if r0 ~= usb_xhci.CC_SUCCESS then
                    if r0 ~= usb_xhci.CC_SHORT_PKT then
                        r0 = 0
                        r1 = err.ERR_IO
                        goto .done
                    end
                end

                if dir_s ~= 0 then
                    addr @t0, g_slab_dma
                    a0 = mem64[t0]
                    movi @a1, SLAB_PAGE_BULK_BUF * typ.PAGE_SIZE
                    a1 += off_s
                    a2 := len_s
                    a3 = devt.DMA_SYNC_FOR_CPU
                    invoke drv.dmabuf_sync
                    invoke drv.mmio_barrier
                end

                t0:32 = mem32[stack + frame.ev + usb_xhci.Trb.status]
                movi @t1, 0x00ffffff
                t0 &= t1
                if t0 <=u len_s then
                    r0 := len_s
                    r0 -= t0
                else
                    r0 := len_s
                end
                r1 = err.OK
            .done:
            end
            ret
        end

    // xhci_bot_cmd(arg0=dev_rec_ptr, arg1=cdb_ptr, arg2=cdb_len, arg3=data_len, arg4=dir_in) -> ret0=err
    // Executes a single USB Mass Storage Bulk-Only Transport transaction: CBW (31B) -> [Data] -> CSW (13B).
    // Returns err.OK (0) on CSW status==0, err.ERR_AGAIN if CSW status==1 (Check Condition), or negative error.
    align 4
    xhci_bot_cmd:
        do
            let dev_s @ abi.s0, cdb_s @ abi.s1, clen_s @ abi.s2, dlen_s @ abi.s3, dir_s @ abi.s4, slot_s @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(tag_v: u64, bulk_va: u64), align 16
                dev_s := a0
                cdb_s := a1
                clen_s := a2
                dlen_s := a3
                dir_s := a4
                slot_s = mem8[dev_s + UsbDevRec.slot_id]

                addr @t0, g_slab_va
                t0 = mem64[t0]
                movi @t1, SLAB_PAGE_BULK_BUF * typ.PAGE_SIZE
                t0 += t1
                mem64[stack + frame.bulk_va] = t0

                // Zero CBW (32B) and CSW (16B) areas
                a0 := t0
                a1 = 0x80
                invoke mem.zero

                // Increment BOT tag
                addr @t0, g_bot_tag
                t1:32 = mem32[t0]
                t1 += 1
                if t1 == 0 then
                    t1 = 1
                end
                mem32[t0] = t1:32
                mem64[stack + frame.tag_v] = t1

                // Populate 31-byte CBW at bulk_va + BULK_CBW_OFF
                t0 = mem64[stack + frame.bulk_va]
                movi @a0, BOT_CBW_SIG
                mem32[t0 + 0] = a0:32                   // dCBWSignature = "USBC"
                mem32[t0 + 4] = t1:32                   // dCBWTag
                mem32[t0 + 8] = dlen_s:32               // dCBWDataTransferLength
                if dir_s ~= 0 then
                    a0 = 0x80
                else
                    a0 = 0
                end
                mem8[t0 + 12] = a0                      // bmCBWFlags
                a0 = 0
                mem8[t0 + 13] = a0                      // bCBWLUN = 0
                mem8[t0 + 14] = clen_s                  // bCBWCBLength
                a0 := t0
                a0 += 15
                a1 := cdb_s
                a2 := clen_s
                invoke mem.copy

                // 1. Send 31-byte CBW on Bulk OUT
                a0 := slot_s
                a1 = mem8[dev_s + UsbDevRec.bulk_out_dci]
                addr @a2, g_bout_rings
                t0 := slot_s
                t0 <<= 4
                a2 += t0
                a3 = BULK_CBW_OFF
                a4 = BOT_CBW_SIZE                       // dir=0 (OUT)
                invoke xhci_bulk_xfer
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end

                // 2. Optional Data Stage
                if dlen_s ~= 0 then
                    a0 := slot_s
                    if dir_s ~= 0 then
                        a1 = mem8[dev_s + UsbDevRec.bulk_in_dci]
                        addr @a2, g_bin_rings
                        t0 := slot_s
                        t0 <<= 4
                        a2 += t0
                        a3 = BULK_DATA_OFF
                        a4 := dlen_s
                        t0 = 1
                        t0 <<= 32
                        a4 |= t0                        // dir=1 (IN)
                    else
                        a1 = mem8[dev_s + UsbDevRec.bulk_out_dci]
                        addr @a2, g_bout_rings
                        t0 := slot_s
                        t0 <<= 4
                        a2 += t0
                        a3 = BULK_DATA_OFF
                        a4 := dlen_s                    // dir=0 (OUT)
                    end
                    invoke xhci_bulk_xfer
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                end

                // 3. Receive 13-byte CSW on Bulk IN
                a0 := slot_s
                a1 = mem8[dev_s + UsbDevRec.bulk_in_dci]
                addr @a2, g_bin_rings
                t0 := slot_s
                t0 <<= 4
                a2 += t0
                a3 = BULK_CSW_OFF
                a4 = BOT_CSW_SIZE
                t0 = 1
                t0 <<= 32
                a4 |= t0                                // dir=1 (IN)
                invoke xhci_bulk_xfer
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end

                // Verify CSW signature ("USBS"), tag, and status
                t0 = mem64[stack + frame.bulk_va]
                t0 += BULK_CSW_OFF
                t1:32 = mem32[t0 + 0]
                movi @a0, BOT_CSW_SIG
                if t1:32 ~= a0:32 then
                    r0 = err.ERR_IO
                    goto .done
                end
                t1:32 = mem32[t0 + 4]
                a0 = mem64[stack + frame.tag_v]
                if t1:32 ~= a0:32 then
                    r0 = err.ERR_IO
                    goto .done
                end
                t1 = mem8[t0 + 12]                      // bCSWStatus
                if t1 == 0 then
                    r0 = err.OK
                elseif t1 == 1 then
                    r0 = err.ERR_AGAIN                  // SCSI Command Failed / Unit Attention
                else
                    r0 = err.ERR_IO
                end
            .done:
            end
            ret
        end

    // xhci_bot_cmd_retry(arg0=dev_rec_ptr, arg1=cdb_ptr, arg2=cdb_len, arg3=data_len, arg4=dir_in) -> ret0=err
    // Runs xhci_bot_cmd; on ERR_AGAIN (Unit Attention), runs SCSI REQUEST SENSE (0x03) and retries once.
    align 4
    xhci_bot_cmd_retry:
        do
            let dev_s @ abi.s0, cdb_s @ abi.s1, clen_s @ abi.s2, dlen_s @ abi.s3, dir_s @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(sense_cdb: u8[16]), align 16
                dev_s := a0
                cdb_s := a1
                clen_s := a2
                dlen_s := a3
                dir_s := a4

                invoke xhci_bot_cmd
                t0 = err.ERR_AGAIN
                if r0 ~= t0 then
                    goto .done
                end

                // Clear Unit Attention via SCSI REQUEST SENSE (0x03, alloc_len=18)
                addr_stack @t0, frame.sense_cdb
                t1 = 0
                mem64[t0 + 0] = t1
                mem64[t0 + 8] = t1
                t1 = 0x03
                mem8[t0 + 0] = t1
                t1 = 18
                mem8[t0 + 4] = t1

                a0 := dev_s
                a1 := t0
                a2 = 6
                a3 = 18
                a4 = 1
                invoke xhci_bot_cmd

                // Retry original SCSI command
                a0 := dev_s
                a1 := cdb_s
                a2 := clen_s
                a3 := dlen_s
                a4 := dir_s
                invoke xhci_bot_cmd
            .done:
            end
            ret
        end

    // xhci_reset_port(arg0=port_id_1based) -> (ret0=speed, ret1=err)
    // USB3: checks PED==1 && PLS==U0 or issues Warm Port Reset (WPR);
    // USB2: issues Port Reset (PR), waits PRC, clears change bits, settles 10 ms.
    align 4
    xhci_reset_port:
        do
            let pid_s @ abi.s0, reg_s @ abi.s1, proto_s @ abi.s2, i_s @ abi.s3
            let a0 @ abi.arg0, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                pid_s := a0
                addr @t0, g_op_base
                reg_s = mem64[t0]
                t1 := pid_s
                t1 -= 1
                t1 <<= 4
                t1 += usb_xhci.OP_PORTS_BASE
                reg_s += t1

                invoke drv.mmio_barrier
                t0:32 = mem32[reg_s]
                t1 := t0
                t1 &= usb_xhci.PORTSC_CCS
                if t1 == 0 then
                    r0 = 0
                    r1 = err.ERR_NOT_FOUND
                    goto .done
                end

                // Clear any latched change bits while preserving PP (never touching PED!)
                movi @t1, PORTSC_PRESERVE_MASK
                t0 &= t1
                movi @t1, PORTSC_CHANGE_BITS
                t0 |= t1
                mem32[reg_s] = t0:32
                invoke drv.mmio_barrier

                addr @t0, g_port_proto
                proto_s = mem8[t0 + pid_s]

                if proto_s == 3 then
                    // USB3 port: check if already enabled in U0 (PED==1 && PLS==0)
                    t0:32 = mem32[reg_s]
                    t1 := t0
                    t1 &= usb_xhci.PORTSC_PED
                    if t1 ~= 0 then
                        t1 := t0
                        t1 &= usb_xhci.PORTSC_PLS_MASK
                        if t1 == 0 then
                            goto .port_ready
                        end
                    end

                    // Issue Warm Port Reset (WPR bit 31)
                    movi @t1, PORTSC_PRESERVE_MASK
                    t0 &= t1
                    movi @t1, usb_xhci.PORTSC_WPR
                    t0 |= t1
                    mem32[reg_s] = t0:32
                    invoke drv.mmio_barrier

                    i_s = 500
                    while i_s ~= 0 do
                        invoke drv.mmio_barrier
                        t0:32 = mem32[reg_s]
                        t1 := t0
                        movi @a0, usb_xhci.PORTSC_WRC | usb_xhci.PORTSC_PRC
                        t1 &= a0
                        if t1 ~= 0 then
                            t1 := t0
                            t1 &= usb_xhci.PORTSC_PR
                            if t1 == 0 then
                                break
                            end
                        end
                        movi @a0, XHCI_SLEEP_STEP_NS
                        invoke xhci_sleep_ns
                        i_s -= 1
                    end
                    if i_s == 0 then
                        r0 = 0
                        r1 = err.ERR_TIMED_OUT
                        goto .done
                    end
                else
                    // USB2 port: issue Port Reset (PR bit 4)
                    t0:32 = mem32[reg_s]
                    movi @t1, PORTSC_PRESERVE_MASK
                    t0 &= t1
                    t0 |= usb_xhci.PORTSC_PR
                    mem32[reg_s] = t0:32
                    invoke drv.mmio_barrier

                    i_s = 500
                    while i_s ~= 0 do
                        invoke drv.mmio_barrier
                        t0:32 = mem32[reg_s]
                        t1 := t0
                        t1 &= usb_xhci.PORTSC_PRC
                        if t1 ~= 0 then
                            t1 := t0
                            t1 &= usb_xhci.PORTSC_PR
                            if t1 == 0 then
                                break
                            end
                        end
                        movi @a0, XHCI_SLEEP_STEP_NS
                        invoke xhci_sleep_ns
                        i_s -= 1
                    end
                    if i_s == 0 then
                        r0 = 0
                        r1 = err.ERR_TIMED_OUT
                        goto .done
                    end
                end

                // Clear PRC/WRC change bits and settle 10 ms (USB 2.0 §7.1.7.3 TRSTRCY)
                t0:32 = mem32[reg_s]
                movi @t1, PORTSC_PRESERVE_MASK
                t0 &= t1
                movi @t1, PORTSC_CHANGE_BITS
                t0 |= t1
                mem32[reg_s] = t0:32
                invoke drv.mmio_barrier

                movi @a0, 10000000
                invoke xhci_sleep_ns

            .port_ready:
                invoke drv.mmio_barrier
                t0:32 = mem32[reg_s]
                t1 := t0
                t1 &= usb_xhci.PORTSC_PED
                if t1 == 0 then
                    r0 = 0
                    r1 = err.ERR_IO
                    goto .done
                end
                r0 := t0
                r0 >>= usb_xhci.PORTSC_SPEED_SHIFT
                r0 &= 0x0f
                r1 = err.OK
            .done:
            end
            ret
        end

    // xhci_parse_hid_iface(arg0=dev_rec_ptr, arg1=slot_id, arg2=iface_num, arg3=report_len) -> ret0=err
    // Fetches HID Report Descriptor (GET_DESCRIPTOR 0x2200) and parses it via std/usb/hid.asm!
    align 4
    xhci_parse_hid_iface:
        do
            let dev_s @ abi.s0, slot_s @ abi.s1, ifn_s @ abi.s2, rlen_s @ abi.s3, cnt_s @ abi.s4, i_s @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(fcnt: u64), align 16
                dev_s := a0
                slot_s := a1
                ifn_s := a2
                rlen_s := a3

                if rlen_s == 0 then
                    rlen_s = 256
                end
                if rlen_s >u XHCI_MAX_HID_DESC_BYTES then
                    rlen_s = XHCI_MAX_HID_DESC_BYTES
                end

                // Build SetupPacket: bmRequestType=0x81, bRequest=6 (GET_DESCRIPTOR), wValue=0x2200, wIndex=ifn, wLength=rlen
                // LE u64: 0x81 | (0x06 << 8) | (0x2200 << 16) | (ifn << 32) | (rlen << 48)
                movi @a1, 0x22000681
                t0 := ifn_s
                t0 &= 0xffff
                t0 <<= 32
                a1 |= t0
                t0 := rlen_s
                t0 &= 0xffff
                t0 <<= 48
                a1 |= t0

                a0 := slot_s
                a2 := rlen_s
                a3 = 1                                  // IN
                invoke xhci_ctrl_xfer
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                if r0 == 0 then
                    r0 = err.ERR_IO
                    goto .done
                end

                // Parse HID Report Descriptor using Sapphire's std/usb/hid.asm!
                a1 := r0                                // actual descriptor byte length
                addr @a0, g_slab_va
                a0 = mem64[a0]
                movi @t0, SLAB_PAGE_CTRL_BUF * typ.PAGE_SIZE
                a0 += t0
                addr @a2, g_hid_fields
                a3 = XHCI_MAX_HID_FIELDS
                addr_stack @a4, frame.fcnt
                invoke usb_hid.parse_report_desc
                if r0 == 0 then
                    r0 = err.ERR_IO
                    goto .done
                end

                cnt_s = mem64[stack + frame.fcnt]
                // Update device & global HID field counts
                t0:32 = mem32[dev_s + UsbDevRec.hid_field_count]
                t0 += cnt_s
                mem32[dev_s + UsbDevRec.hid_field_count] = t0:32

                addr @t0, g_total_hid_fields
                t1:32 = mem32[t0]
                t1 += cnt_s
                mem32[t0] = t1:32

                addr @t0, g_hid_count
                t1:32 = mem32[t0]
                t1 += 1
                mem32[t0] = t1:32

                // Classify parsed HID usages (Keyboard / Relative Mouse / Absolute Tablet / Consumer)
                i_s = 0
                while i_s <u cnt_s do
                    // ptr = g_hid_fields + i_s * 48 (48 = 32 + 16)
                    addr @t0, g_hid_fields
                    t1 := i_s
                    t1 <<= 5
                    t0 += t1
                    t1 := i_s
                    t1 <<= 4
                    t0 += t1

                    a0 = mem8[t0 + usb_hid.HidField.kind]
                    if a0 == usb_hid.KIND_INPUT then
                        a1:32 = mem32[t0 + usb_hid.HidField.flags]
                        t1 := a1
                        t1 &= usb_hid.FLAG_CONSTANT
                        if t1 == 0 then
                            a2 = mem16[t0 + usb_hid.HidField.usage_page]
                            if a2 == usb_hid.PAGE_KEYBOARD then
                                t1 = 1
                                mem8[dev_s + UsbDevRec.hid_is_kbd] = t1
                                addr @t1, g_hid_flags
                                a3:32 = mem32[t1]
                                a3 |= HID_FLAG_KBD
                                mem32[t1] = a3:32
                            elseif a2 == usb_hid.PAGE_GENERIC_DESKTOP then
                                a3:32 = mem32[t0 + usb_hid.HidField.usage_min]
                                t1:32 = mem32[t0 + usb_hid.HidField.usage_max]
                                // Check for X (0x30) or Y (0x31) axis usages
                                if a3 <=u 0x31 then
                                    if t1 >=u 0x30 then
                                        t1 := a1
                                        t1 &= usb_hid.FLAG_RELATIVE
                                        if t1 ~= 0 then
                                            a3 = 1
                                            mem8[dev_s + UsbDevRec.hid_is_mouse] = a3
                                            addr @t1, g_hid_flags
                                            a3:32 = mem32[t1]
                                            a3 |= HID_FLAG_MOUSE
                                            mem32[t1] = a3:32
                                        else
                                            a3 = 1
                                            mem8[dev_s + UsbDevRec.hid_is_tablet] = a3
                                            addr @t1, g_hid_flags
                                            a3:32 = mem32[t1]
                                            a3 |= HID_FLAG_TABLET
                                            mem32[t1] = a3:32
                                        end
                                    end
                                end
                            elseif a2 == usb_hid.PAGE_CONSUMER then
                                t1 = 1
                                mem8[dev_s + UsbDevRec.hid_is_consumer] = t1
                                addr @t1, g_hid_flags
                                a3:32 = mem32[t1]
                                a3 |= HID_FLAG_CONSUMER
                                mem32[t1] = a3:32
                            end
                        end
                    end
                    i_s += 1
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    // xhci_config_msc_eps(arg0=dev_rec_ptr) -> ret0=err
    // Configures Bulk IN & Bulk OUT endpoints via Configure Endpoint (preserving Slot Context!).
    align 4
    xhci_config_msc_eps:
        do
            let dev_s @ abi.s0, slot_s @ abi.s1, stride_s @ abi.s2, in_va @ abi.s3, bi_dci @ abi.s4, bo_dci @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                dev_s := a0
                slot_s = mem8[dev_s + UsbDevRec.slot_id]
                bi_dci = mem8[dev_s + UsbDevRec.bulk_in_dci]
                bo_dci = mem8[dev_s + UsbDevRec.bulk_out_dci]
                addr @t0, g_ctx_stride
                stride_s:32 = mem32[t0]

                // Init Bulk IN & Bulk OUT Transfer Rings in slab
                addr @a0, g_bin_rings
                t0 := slot_s
                t0 <<= 4
                a0 += t0
                a1 := slot_s
                a1 += SLAB_BULK_IN_BASE - 1
                invoke xhci_ring_init

                addr @a0, g_bout_rings
                t0 := slot_s
                t0 <<= 4
                a0 += t0
                a1 := slot_s
                a1 += SLAB_BULK_OUT_BASE - 1
                invoke xhci_ring_init

                // Sync Device Context FOR_CPU to preserve hardware-updated Slot Context
                addr @t0, g_slab_dma
                a0 = mem64[t0]
                a1 := slot_s
                a1 += SLAB_DEV_CTX_BASE - 1
                a1 <<= typ.PAGE_SHIFT
                movi @a2, 2048
                a3 = devt.DMA_SYNC_FOR_CPU
                invoke drv.dmabuf_sync
                invoke drv.mmio_barrier

                // Zero Input Context (SLAB_PAGE_INPUT_CTX = page 0)
                addr @t0, g_slab_va
                in_va = mem64[t0]
                a0 := in_va
                movi @a1, typ.PAGE_SIZE
                invoke mem.zero

                // Input Control Context: add_flags = (1<<0) | (1<<bi_dci) | (1<<bo_dci)
                t0 = 1
                a0 = 1
                a3 := bi_dci
                if_arch x86
                    shl @a0, cl
                elseif_arch aarch64
                    lsl @a0, @a0, @a3
                end
                t0 |= a0
                a0 = 1
                a3 := bo_dci
                if_arch x86
                    shl @a0, cl
                elseif_arch aarch64
                    lsl @a0, @a0, @a3
                end
                t0 |= a0
                mem32[in_va + usb_xhci.InputCtrlCtx.add_flags] = t0:32

                // Copy Slot Context from Device Context[slot] -> Input Context + 1*stride
                a0 := in_va
                a0 += stride_s
                addr @t0, g_slab_va
                a1 = mem64[t0]
                t1 := slot_s
                t1 += SLAB_DEV_CTX_BASE - 1
                t1 <<= typ.PAGE_SHIFT
                a1 += t1
                a2 := stride_s
                invoke mem.copy

                // Update Slot Context.Context Entries = max(bi_dci, bo_dci) in bits [31:27]
                t0 := bi_dci
                if bo_dci >u t0 then
                    t0 := bo_dci
                end
                t0 <<= 27
                a1 := in_va
                a1 += stride_s
                t1:32 = mem32[a1 + usb_xhci.SlotCtx.dw0]
                movi @a0, 0x07ffffff
                t1 &= a0
                t1 |= t0
                mem32[a1 + usb_xhci.SlotCtx.dw0] = t1:32

                // Bulk OUT Endpoint Context at in_va + (bo_dci + 1) * stride
                t0 := bo_dci
                t0 += 1
                t0 *= stride_s
                t0 += in_va
                a0 = mem16[dev_s + UsbDevRec.bulk_out_mps]
                if a0 == 0 then
                    a0 = 64
                end
                a0 <<= 16
                movi @a1, (3 << 1) | (2 << 3)           // CErr=3, EP Type=2 (Bulk OUT)
                a0 |= a1
                mem32[t0 + usb_xhci.EpCtx.dw1] = a0:32
                t1 := slot_s
                t1 += SLAB_BULK_OUT_BASE - 1
                addr @a1, g_slab_iova
                a1 = mem64[a1 + t1 * 8]
                a1 |= 1                                 // DCS = 1
                mem64[t0 + usb_xhci.EpCtx.tr_deq_ptr] = a1
                a1 = 1024
                mem32[t0 + usb_xhci.EpCtx.dw4] = a1:32

                // Bulk IN Endpoint Context at in_va + (bi_dci + 1) * stride
                t0 := bi_dci
                t0 += 1
                t0 *= stride_s
                t0 += in_va
                a0 = mem16[dev_s + UsbDevRec.bulk_in_mps]
                if a0 == 0 then
                    a0 = 64
                end
                a0 <<= 16
                movi @a1, (3 << 1) | (6 << 3)           // CErr=3, EP Type=6 (Bulk IN)
                a0 |= a1
                mem32[t0 + usb_xhci.EpCtx.dw1] = a0:32
                t1 := slot_s
                t1 += SLAB_BULK_IN_BASE - 1
                addr @a1, g_slab_iova
                a1 = mem64[a1 + t1 * 8]
                a1 |= 1                                 // DCS = 1
                mem64[t0 + usb_xhci.EpCtx.tr_deq_ptr] = a1
                a1 = 1024
                mem32[t0 + usb_xhci.EpCtx.dw4] = a1:32

                // Sync Input Context FOR_DEV & submit Configure Endpoint Command (type=12)
                addr @t0, g_slab_dma
                a0 = mem64[t0]
                a1 = 0
                movi @a2, typ.PAGE_SIZE
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke drv.dmabuf_sync

                addr @t0, g_slab_iova
                a0 = mem64[t0 + SLAB_PAGE_INPUT_CTX * 8]
                a1 = 0
                a2 := slot_s
                a2 <<= 24
                a2 |= (usb_xhci.TRB_CONFIG_EP << 10)
                a3 = 0
                invoke xhci_submit_cmd
                r0 := r1
            end
            ret
        end

    // xhci_probe_msc(arg0=dev_rec_ptr) -> ret0=err
    // Configures Bulk endpoints, runs SCSI INQUIRY (0x12) & READ_CAPACITY(10) (0x25) to populate msc_blocks/block_bytes.
    align 4
    xhci_probe_msc:
        do
            let dev_s @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, locals(cdb: u8[16]), align 16
                dev_s := a0

                invoke xhci_config_msc_eps
                if r0 ~= err.OK then
                    goto .done
                end

                // 1. SCSI INQUIRY (0x12, 36 bytes IN)
                addr_stack @t0, frame.cdb
                t1 = 0
                mem64[t0 + 0] = t1
                mem64[t0 + 8] = t1
                t1 = 0x12
                mem8[t0 + 0] = t1
                t1 = 36
                mem8[t0 + 4] = t1

                a0 := dev_s
                a1 := t0
                a2 = 6
                a3 = 36
                a4 = 1
                invoke xhci_bot_cmd_retry
                if r0 ~= err.OK then
                    goto .done
                end

                // 2. SCSI TEST UNIT READY (0x00, 0 bytes — clears power-on Unit Attention cleanly without Data-IN stall!)
                addr_stack @t0, frame.cdb
                t1 = 0
                mem64[t0 + 0] = t1
                mem64[t0 + 8] = t1

                a0 := dev_s
                a1 := t0
                a2 = 6
                a3 = 0
                a4 = 0
                invoke xhci_bot_cmd_retry
                if r0 ~= err.OK then
                    goto .done
                end

                // 3. SCSI READ_CAPACITY(10) (0x25, 8 bytes IN -> BE last_lba:u32, BE block_bytes:u32)
                addr_stack @t0, frame.cdb
                t1 = 0
                mem64[t0 + 0] = t1
                mem64[t0 + 8] = t1
                t1 = 0x25
                mem8[t0 + 0] = t1

                a0 := dev_s
                a1 := t0
                a2 = 10
                a3 = 8
                a4 = 1
                invoke xhci_bot_cmd_retry
                if r0 ~= err.OK then
                    goto .done
                end

                // Parse big-endian READ_CAPACITY(10) response at SLAB_PAGE_BULK_BUF + BULK_DATA_OFF
                addr @t0, g_slab_va
                t0 = mem64[t0]
                movi @t1, (SLAB_PAGE_BULK_BUF * typ.PAGE_SIZE) + BULK_DATA_OFF
                t0 += t1

                // last_lba = bswap32(data[0..3])
                a0 = mem8[t0 + 0]
                a0 <<= 24
                a1 = mem8[t0 + 1]
                a1 <<= 16
                a0 |= a1
                a1 = mem8[t0 + 2]
                a1 <<= 8
                a0 |= a1
                a1 = mem8[t0 + 3]
                a0 |= a1
                a0 += 1                                 // total blocks = last_lba + 1
                mem64[dev_s + UsbDevRec.msc_blocks] = a0

                // block_bytes = bswap32(data[4..7])
                a0 = mem8[t0 + 4]
                a0 <<= 24
                a1 = mem8[t0 + 5]
                a1 <<= 16
                a0 |= a1
                a1 = mem8[t0 + 6]
                a1 <<= 8
                a0 |= a1
                a1 = mem8[t0 + 7]
                a0 |= a1
                mem32[dev_s + UsbDevRec.msc_block_bytes] = a0:32

                t1 = 1
                mem8[dev_s + UsbDevRec.msc_ready] = t1
                addr @t0, g_msc_count
                t1:32 = mem32[t0]
                t1 += 1
                mem32[t0] = t1:32
                r0 = err.OK
            .done:
            end
            ret
        end

    // xhci_enumerate_device(arg0=root_port_id, arg1=speed, arg2=route_str, arg3=tt_info) -> (ret0=dev_rec_ptr, ret1=err)
    // Enables slot, addresses device (direct root port or behind USB Hub via route_str + tt_info),
    // reads Device + Config descriptors via std/usb/desc.asm, sets configuration, parses HID Report Descriptors
    // via std/usb/hid.asm, and probes MSC BOT/SCSI!
    align 4
    xhci_enumerate_device:
        do
            let pid_s @ abi.s0, spd_s @ abi.s1, slot_s @ abi.s2, dev_s @ abi.s3, stride_s @ abi.s4, mps0_s @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(ev: usb_xhci.Trb, it: usb_desc.DescIter, dtype: u64, dptr: u64, dlen: u64, hid_cnt: u64, cur_cls: u64, cur_sub: u64, cur_pro: u64, cur_ifn: u64, cfg_len: u64, i_v: u64, route_v: u64, tt_v: u64), align 16
                pid_s := a0
                spd_s := a1
                mem64[stack + frame.route_v] = a2
                mem64[stack + frame.tt_v] = a3
                dev_s = 0
                addr @t0, g_ctx_stride
                stride_s:32 = mem32[t0]

                // Check device table capacity
                addr @t0, g_dev_count
                t1:32 = mem32[t0]
                if t1 >=u XHCI_MAX_DEVS then
                    r0 = 0
                    r1 = err.ERR_RANGE
                    goto .done
                end

                // Spec-compliant initial EP0 MaxPacketSize: LS/FS=8, HS=64, SS/SSP=512
                if spd_s >=u 4 then
                    mps0_s = 512
                elseif spd_s == 3 then
                    mps0_s = 64
                else
                    mps0_s = 8
                end

                // 1. Enable Slot Command (type=9, slot_type in bits [20:16])
                addr @t0, g_port_slot_type
                a2 = mem8[t0 + pid_s]
                a2 &= 0x1f
                a2 <<= 16
                movi @t1, (usb_xhci.TRB_ENABLE_SLOT << 10)
                a2 |= t1
                a0 = 0
                a1 = 0
                addr_stack @a3, frame.ev
                invoke xhci_submit_cmd
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end

                addr_stack @a0, frame.ev
                invoke usb_xhci.trb_slot_id
                slot_s := r0
                if slot_s == 0 then
                    r0 = 0
                    r1 = err.ERR_IO
                    goto .done
                end
                if slot_s >u XHCI_MAX_SLOTS_CAP then
                    r0 = 0
                    r1 = err.ERR_RANGE
                    goto .done
                end

                // 2. Prepare Device Context[slot] & DCBAA[slot] & EP0 Transfer Ring
                addr @t0, g_slab_va
                a0 = mem64[t0]
                t1 := slot_s
                t1 += SLAB_DEV_CTX_BASE - 1
                t1 <<= typ.PAGE_SHIFT
                a0 += t1
                movi @a1, typ.PAGE_SIZE
                invoke mem.zero

                addr @t0, g_slab_dma
                a0 = mem64[t0]
                a1 := slot_s
                a1 += SLAB_DEV_CTX_BASE - 1
                a1 <<= typ.PAGE_SHIFT
                movi @a2, typ.PAGE_SIZE
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke drv.dmabuf_sync

                // DCBAA[slot_s] = dev_ctx_iova
                t1 := slot_s
                t1 += SLAB_DEV_CTX_BASE - 1
                addr @t0, g_slab_iova
                t1 = mem64[t0 + t1 * 8]
                addr @t0, g_dcbaa_va
                t0 = mem64[t0]
                mem64[t0 + slot_s * 8] = t1

                addr @t0, g_dcbaa_dma
                a0 = mem64[t0]
                a1 = 0
                movi @a2, typ.PAGE_SIZE
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke drv.dmabuf_sync

                // Init EP0 Transfer Ring for slot_s
                addr @a0, g_ep0_rings
                t0 := slot_s
                t0 <<= 4
                a0 += t0
                a1 := slot_s
                a1 += SLAB_EP0_RING_BASE - 1
                invoke xhci_ring_init

                // 3. Build Input Context for Address Device (Add Slot=bit0, EP0=bit1)
                addr @t0, g_slab_va
                a0 = mem64[t0]                          // SLAB_PAGE_INPUT_CTX = page 0
                movi @a1, typ.PAGE_SIZE
                invoke mem.zero

                addr @t0, g_slab_va
                t0 = mem64[t0]
                t1 = 3                                  // add_flags = (1<<0) | (1<<1)
                mem32[t0 + usb_xhci.InputCtrlCtx.add_flags] = t1:32

                // Slot Context at +1*stride: Context Entries=1, Speed=spd_s, Route String, Root Hub Port=pid_s, TT
                a0 := t0
                a0 += stride_s
                t1 := spd_s
                t1 <<= 20
                t1 |= (1 << 27)
                a1 = mem64[stack + frame.route_v]
                movi @a2, 0xfffff
                a1 &= a2
                t1 |= a1
                mem32[a0 + usb_xhci.SlotCtx.dw0] = t1:32
                t1 := pid_s
                t1 <<= 16
                mem32[a0 + usb_xhci.SlotCtx.dw1] = t1:32
                t1 = mem64[stack + frame.tt_v]
                mem32[a0 + usb_xhci.SlotCtx.dw2] = t1:32

                // EP0 Context at +2*stride: CErr=3, EPType=4 (Control), MaxPacketSize=mps0_s, TRDeq=ep0|1
                a0 += stride_s
                t1 := mps0_s
                t1 <<= 16
                movi @a1, (3 << 1) | (4 << 3)
                t1 |= a1
                mem32[a0 + usb_xhci.EpCtx.dw1] = t1:32
                t1 := slot_s
                t1 += SLAB_EP0_RING_BASE - 1
                addr @a1, g_slab_iova
                a1 = mem64[a1 + t1 * 8]
                a1 |= 1                                 // DCS = 1
                mem64[a0 + usb_xhci.EpCtx.tr_deq_ptr] = a1
                a1 = 8                                  // Average TRB Length = 8
                mem32[a0 + usb_xhci.EpCtx.dw4] = a1:32

                addr @t0, g_slab_dma
                a0 = mem64[t0]
                a1 = 0
                movi @a2, typ.PAGE_SIZE
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke drv.dmabuf_sync

                // Submit Address Device (type=11, BSR=0)
                addr @t0, g_slab_iova
                a0 = mem64[t0 + SLAB_PAGE_INPUT_CTX * 8]
                a1 = 0
                a2 := slot_s
                a2 <<= 24
                movi @t1, (usb_xhci.TRB_ADDR_DEV << 10)
                a2 |= t1
                a3 = 0
                invoke xhci_submit_cmd
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end

                // 2 ms address-set recovery settle
                movi @a0, 2000000
                invoke xhci_sleep_ns

                // 4. Read first 8 bytes of Device Descriptor -> Evaluate Context if bMaxPacketSize0 differs
                a0 := slot_s
                movi @a1, 0x0008000001000680            // GET_DESCRIPTOR(Device, len=8)
                a2 = 8
                a3 = 1
                invoke xhci_ctrl_xfer
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end

                addr @t0, g_slab_va
                t0 = mem64[t0]
                movi @t1, SLAB_PAGE_CTRL_BUF * typ.PAGE_SIZE
                t0 += t1
                t1 = mem8[t0 + usb_desc.DeviceDesc.max_pkt0]
                if spd_s >=u 4 then
                    if t1 <=u 12 then
                        a0 = 1
                        a3 := t1
                        if_arch x86
                            shl @a0, cl
                        elseif_arch aarch64
                            lsl @a0, @a0, @a3
                        end
                        t1 := a0
                    end
                end
                if t1 ~= 0 then
                    if t1 ~= mps0_s then
                        mps0_s := t1
                        addr @t0, g_slab_va
                        a0 = mem64[t0]
                        movi @a1, typ.PAGE_SIZE
                        invoke mem.zero
                        addr @t0, g_slab_va
                        t0 = mem64[t0]
                        t1 = 2                          // add_flags = (1<<1) EP0 only
                        mem32[t0 + usb_xhci.InputCtrlCtx.add_flags] = t1:32
                        a0 := t0
                        a0 += stride_s
                        a0 += stride_s
                        t1 := mps0_s
                        t1 <<= 16
                        movi @a1, (3 << 1) | (4 << 3)
                        t1 |= a1
                        mem32[a0 + usb_xhci.EpCtx.dw1] = t1:32

                        addr @t0, g_slab_dma
                        a0 = mem64[t0]
                        a1 = 0
                        movi @a2, typ.PAGE_SIZE
                        a3 = devt.DMA_SYNC_FOR_DEV
                        invoke drv.dmabuf_sync

                        addr @t0, g_slab_iova
                        a0 = mem64[t0 + SLAB_PAGE_INPUT_CTX * 8]
                        a1 = 0
                        a2 := slot_s
                        a2 <<= 24
                        movi @t1, (usb_xhci.TRB_EVAL_CTX << 10)
                        a2 |= t1
                        a3 = 0
                        invoke xhci_submit_cmd
                        if r1 ~= err.OK then
                            r0 = 0
                            goto .done
                        end
                    end
                end

                // 5. Read full 18-byte Device Descriptor
                a0 := slot_s
                movi @a1, 0x0012000001000680            // GET_DESCRIPTOR(Device, len=18)
                a2 = 18
                a3 = 1
                invoke xhci_ctrl_xfer
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end

                // Allocate & populate UsbDevRec in g_devs[g_dev_count]
                addr @t0, g_dev_count
                t1:32 = mem32[t0]
                t1 <<= 6                                // * UsbDevRec.SIZE (64)
                addr @dev_s, g_devs
                dev_s += t1
                a0 := dev_s
                a1 = UsbDevRec.SIZE
                invoke mem.zero

                mem8[dev_s + UsbDevRec.slot_id] = slot_s
                mem8[dev_s + UsbDevRec.port_id] = pid_s
                mem8[dev_s + UsbDevRec.speed] = spd_s

                addr @t0, g_slab_va
                t0 = mem64[t0]
                movi @t1, SLAB_PAGE_CTRL_BUF * typ.PAGE_SIZE
                t0 += t1
                t1 = mem8[t0 + usb_desc.DeviceDesc.dev_class]
                mem8[dev_s + UsbDevRec.dev_class] = t1
                t1 = mem16[t0 + usb_desc.DeviceDesc.vendor_id]
                mem16[dev_s + UsbDevRec.vid] = t1
                t1 = mem16[t0 + usb_desc.DeviceDesc.product_id]
                mem16[dev_s + UsbDevRec.pid] = t1

                // 6. Read 9-byte Configuration Descriptor -> full wTotalLength (up to 2 KiB)
                a0 := slot_s
                movi @a1, 0x0009000002000680            // GET_DESCRIPTOR(Config 0, len=9)
                a2 = 9
                a3 = 1
                invoke xhci_ctrl_xfer
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end

                addr @t0, g_slab_va
                t0 = mem64[t0]
                movi @t1, SLAB_PAGE_CTRL_BUF * typ.PAGE_SIZE
                t0 += t1
                t1 = mem16[t0 + usb_desc.ConfigDesc.total_length]
                if t1 <u 9 then
                    r0 = 0
                    r1 = err.ERR_IO
                    goto .done
                end
                if t1 >u XHCI_MAX_CFG_BYTES then
                    t1 = XHCI_MAX_CFG_BYTES
                end
                mem64[stack + frame.cfg_len] = t1
                a0 = mem8[t0 + usb_desc.ConfigDesc.config_value]
                if a0 == 0 then
                    a0 = 1
                end
                mem8[dev_s + UsbDevRec.config_val] = a0

                // Fetch full Configuration Descriptor chain
                movi @a1, 0x02000680                    // bmReq=0x80, bReq=6, wVal=0x0200, wIdx=0
                t0 := t1
                t0 <<= 48
                a1 |= t0
                a0 := slot_s
                a2 := t1
                a3 = 1
                invoke xhci_ctrl_xfer
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                mem64[stack + frame.cfg_len] = r0

                // Copy config descriptor chain to g_cfg_copy so subsequent control transfers never clobber it
                a2 := r0
                addr @a0, g_cfg_copy
                addr @a1, g_slab_va
                a1 = mem64[a1]
                movi @t0, SLAB_PAGE_CTRL_BUF * typ.PAGE_SIZE
                a1 += t0
                invoke mem.copy

                // 7. Parse ALL interfaces, HID descriptors & endpoints via std/usb/desc.asm!
                t0 = 0
                mem64[stack + frame.hid_cnt] = t0
                mem64[stack + frame.cur_cls] = t0
                mem64[stack + frame.cur_sub] = t0
                mem64[stack + frame.cur_pro] = t0
                mem64[stack + frame.cur_ifn] = t0

                addr_stack @a0, frame.it
                addr @a1, g_cfg_copy
                a2 = mem64[stack + frame.cfg_len]
                invoke usb_desc.iter_init

            .desc_loop:
                addr_stack @a0, frame.it
                addr_stack @a1, frame.dtype
                addr_stack @a2, frame.dptr
                addr_stack @a3, frame.dlen
                invoke usb_desc.iter_next
                if r0 <=s 0 then
                    goto .desc_done
                end

                    t0 = mem8[stack + frame.dtype]
                    a0 = mem64[stack + frame.dptr]
                    a1 = mem8[stack + frame.dlen]

                    if t0 == usb_desc.DESC_INTERFACE then
                        if a1 >=u usb_desc.InterfaceDesc.SIZE then
                            t1 = mem8[a0 + usb_desc.InterfaceDesc.iface_num]
                            mem64[stack + frame.cur_ifn] = t1
                            t1 = mem8[a0 + usb_desc.InterfaceDesc.iface_class]
                            mem64[stack + frame.cur_cls] = t1
                            t0 = mem8[a0 + usb_desc.InterfaceDesc.iface_subclass]
                            mem64[stack + frame.cur_sub] = t0
                            a2 = mem8[a0 + usb_desc.InterfaceDesc.iface_protocol]
                            mem64[stack + frame.cur_pro] = a2

                            // Record first/primary interface class in UsbDevRec
                            a3 = mem8[dev_s + UsbDevRec.if_class]
                            if a3 == 0 then
                                mem8[dev_s + UsbDevRec.if_class] = t1
                                mem8[dev_s + UsbDevRec.if_subclass] = t0
                                mem8[dev_s + UsbDevRec.if_proto] = a2
                            end

                            // If HID interface (class == 0x03), queue for HID Report Descriptor parsing
                            if t1 == 0x03 then
                                t0 = mem64[stack + frame.hid_cnt]
                                if t0 <u 8 then
                                    addr @a3, g_hid_ifs
                                    t1 := t0
                                    t1 <<= 2            // * HidIfInfo.SIZE (4)
                                    a3 += t1
                                    t1 = mem64[stack + frame.cur_ifn]
                                    mem16[a3 + HidIfInfo.iface_num] = t1
                                    t1 = 0
                                    mem16[a3 + HidIfInfo.report_len] = t1
                                    t0 += 1
                                    mem64[stack + frame.hid_cnt] = t0
                                end
                            end
                        end
                    elseif t0 == usb_desc.DESC_HID then
                        if a1 >=u usb_desc.HidDesc.SIZE then
                            t0 = mem64[stack + frame.hid_cnt]
                            if t0 ~= 0 then
                                t0 -= 1
                                addr @a3, g_hid_ifs
                                t1 := t0
                                t1 <<= 2
                                a3 += t1
                                t1 = mem16[a0 + usb_desc.HidDesc.report_desc_len]
                                mem16[a3 + HidIfInfo.report_len] = t1
                            end
                        end
                    elseif t0 == usb_desc.DESC_ENDPOINT then
                        if a1 >=u usb_desc.EndpointDesc.SIZE then
                            t0 = mem8[a0 + usb_desc.EndpointDesc.ep_addr]
                            t1 := t0
                            t1 &= 0x0f                  // ep_num (1..15)
                            a2 = mem8[a0 + usb_desc.EndpointDesc.attributes]
                            a2 &= 3                     // 2=Bulk, 3=Interrupt
                            a3 = mem16[a0 + usb_desc.EndpointDesc.max_pkt_size]
                            a3 &= 0x7ff

                            if t1 ~= 0 then
                                // Check MSC BOT interface (0x08 / 0x06 / 0x50)
                                r0 = mem64[stack + frame.cur_cls]
                                if r0 == 0x08 then
                                    r0 = mem64[stack + frame.cur_sub]
                                    if r0 == 0x06 then
                                        r0 = mem64[stack + frame.cur_pro]
                                        if r0 == 0x50 then
                                            if a2 == 2 then
                                                r0 := t0
                                                r0 &= 0x80
                                                if r0 ~= 0 then
                                                    mem8[dev_s + UsbDevRec.bulk_in_ep] = t1
                                                    mem16[dev_s + UsbDevRec.bulk_in_mps] = a3
                                                    r0 := t1
                                                    r0 <<= 1
                                                    r0 |= 1
                                                    mem8[dev_s + UsbDevRec.bulk_in_dci] = r0
                                                else
                                                    mem8[dev_s + UsbDevRec.bulk_out_ep] = t1
                                                    mem16[dev_s + UsbDevRec.bulk_out_mps] = a3
                                                    r0 := t1
                                                    r0 <<= 1
                                                    mem8[dev_s + UsbDevRec.bulk_out_dci] = r0
                                                end
                                            end
                                        end
                                    end
                                elseif r0 == 0x03 then
                                    if a2 == 3 then
                                        r0 := t0
                                        r0 &= 0x80
                                        if r0 ~= 0 then
                                            mem8[dev_s + UsbDevRec.int_in_ep] = t1
                                        end
                                    end
                                end
                            end
                        end
                    end
                goto .desc_loop
            .desc_done:

                // 8. SET_CONFIGURATION(bConfigurationValue)
                a0 := slot_s
                a1 = mem8[dev_s + UsbDevRec.config_val]
                a1 <<= 16
                movi @t1, (usb_desc.REQ_SET_CONFIGURATION << 8) // bmReq=0x00, bReq=9, wVal=cfg, wIdx=0, wLen=0
                a1 |= t1
                a2 = 0
                a3 = 0
                invoke xhci_ctrl_xfer
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end

                // Commit device record now that device is configured
                addr @t0, g_dev_count
                t1:32 = mem32[t0]
                t1 += 1
                mem32[t0] = t1:32

                // 9. Parse HID Report Descriptor for every HID interface on this device
                t0 = 0
                mem64[stack + frame.i_v] = t0
            .hid_loop:
                t0 = mem64[stack + frame.i_v]
                t1 = mem64[stack + frame.hid_cnt]
                if t0 >=u t1 then
                    goto .hid_done
                end
                addr @a2, g_hid_ifs
                t1 := t0
                t1 <<= 2
                a2 += t1
                a0 := dev_s
                a1 := slot_s
                a3 = mem16[a2 + HidIfInfo.report_len]
                a2 = mem16[a2 + HidIfInfo.iface_num]
                invoke xhci_parse_hid_iface
                t0 = mem64[stack + frame.i_v]
                t0 += 1
                mem64[stack + frame.i_v] = t0
                goto .hid_loop
            .hid_done:

                // 10. Probe USB Mass Storage BOT/SCSI if Bulk IN & Bulk OUT endpoints present
                t0 = mem8[dev_s + UsbDevRec.bulk_in_ep]
                t1 = mem8[dev_s + UsbDevRec.bulk_out_ep]
                if t0 ~= 0 then
                    if t1 ~= 0 then
                        a0 := dev_s
                        invoke xhci_probe_msc
                    end
                end

                r0 := dev_s
                r1 = err.OK
            .done:
            end
            ret
        end

    // xhci_enumerate_hub(arg0=hub_dev_rec_ptr) -> ret0=err
    // Configures xHCI Hub Slot Context (Hub=1, Number of Ports), powers & resets connected USB 2.0 Hub ports,
    // and enumerates downstream child devices via xhci_enumerate_device (route_str = hp, optional HS TT)!
    align 4
    xhci_enumerate_hub:
        do
            let hub_s @ abi.s0, hslot_s @ abi.s1, rport_s @ abi.s2, nports_s @ abi.s3, hp_s @ abi.s4, stride_s @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(hspd: u64, poll_i: u64), align 16
                hub_s := a0
                hslot_s = mem8[hub_s + UsbDevRec.slot_id]
                rport_s = mem8[hub_s + UsbDevRec.port_id]
                t0 = mem8[hub_s + UsbDevRec.speed]
                mem64[stack + frame.hspd] = t0
                addr @t0, g_ctx_stride
                stride_s:32 = mem32[t0]

                // 1. Read USB 2.0 Hub Descriptor (GET_DESCRIPTOR 0x2900, bmReq=0xA0, len=9)
                a0 := hslot_s
                movi @a1, 0x00090000290006a0
                a2 = 9
                a3 = 1
                invoke xhci_ctrl_xfer
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end

                addr @t0, g_slab_va
                t0 = mem64[t0]
                movi @t1, SLAB_PAGE_CTRL_BUF * typ.PAGE_SIZE
                t0 += t1
                nports_s = mem8[t0 + 2]                 // bNbrPorts
                if nports_s == 0 then
                    r0 = err.OK
                    goto .done
                end
                if nports_s >u 8 then
                    nports_s = 8
                end

                // 2. Mark Slot Context as Hub=1 (dw0 bit 26) with Number of Ports (dw1[31:24]) via Configure Endpoint
                addr @t0, g_slab_dma
                a0 = mem64[t0]
                a1 := hslot_s
                a1 += SLAB_DEV_CTX_BASE - 1
                a1 <<= typ.PAGE_SHIFT
                movi @a2, 2048
                a3 = devt.DMA_SYNC_FOR_CPU
                invoke drv.dmabuf_sync
                invoke drv.mmio_barrier

                addr @t0, g_slab_va
                a0 = mem64[t0]
                movi @a1, typ.PAGE_SIZE
                invoke mem.zero

                addr @t0, g_slab_va
                t0 = mem64[t0]
                t1 = 1                                  // add_flags = (1<<0) Slot Context only
                mem32[t0 + usb_xhci.InputCtrlCtx.add_flags] = t1:32

                a0 := t0
                a0 += stride_s
                addr @a1, g_slab_va
                a1 = mem64[a1]
                t1 := hslot_s
                t1 += SLAB_DEV_CTX_BASE - 1
                t1 <<= typ.PAGE_SHIFT
                a1 += t1
                a2 := stride_s
                invoke mem.copy

                addr @a0, g_slab_va
                a0 = mem64[a0]
                a0 += stride_s
                t0:32 = mem32[a0 + usb_xhci.SlotCtx.dw0]
                t0 |= (1 << 26)                         // Hub = 1
                mem32[a0 + usb_xhci.SlotCtx.dw0] = t0:32
                t0:32 = mem32[a0 + usb_xhci.SlotCtx.dw1]
                movi @t1, 0x00ffffff
                t0 &= t1
                t1 := nports_s
                t1 <<= 24
                t0 |= t1
                mem32[a0 + usb_xhci.SlotCtx.dw1] = t0:32

                addr @t0, g_slab_dma
                a0 = mem64[t0]
                a1 = 0
                movi @a2, typ.PAGE_SIZE
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke drv.dmabuf_sync

                addr @t0, g_slab_iova
                a0 = mem64[t0 + SLAB_PAGE_INPUT_CTX * 8]
                a1 = 0
                a2 := hslot_s
                a2 <<= 24
                a2 |= (usb_xhci.TRB_CONFIG_EP << 10)
                a3 = 0
                invoke xhci_submit_cmd

                // 3. Power, probe, reset & enumerate every connected downstream Hub port [1..nports_s]
                hp_s = 1
                while hp_s <=u nports_s do
                    // SET_FEATURE(PORT_POWER=8): bmReq=0x23, bReq=3, wVal=8, wIdx=hp_s, wLen=0
                    a0 := hslot_s
                    movi @a1, 0x00080323
                    t0 := hp_s
                    t0 <<= 32
                    a1 |= t0
                    a2 = 0
                    a3 = 0
                    invoke xhci_ctrl_xfer

                    movi @a0, 5000000                   // 5 ms port power settle
                    invoke xhci_sleep_ns

                    // GET_STATUS(Port): bmReq=0xA3, bReq=0, wVal=0, wIdx=hp_s, wLen=4
                    a0 := hslot_s
                    movi @a1, 0x00040000000000a3
                    t0 := hp_s
                    t0 <<= 32
                    a1 |= t0
                    a2 = 4
                    a3 = 1
                    invoke xhci_ctrl_xfer
                    if r1 ~= err.OK then
                        goto .next_hp
                    end

                    addr @t0, g_slab_va
                    t0 = mem64[t0]
                    movi @t1, SLAB_PAGE_CTRL_BUF * typ.PAGE_SIZE
                    t0 += t1
                    t1 = mem16[t0 + 0]                  // wPortStatus
                    t1 &= 1                             // PORT_CONNECTION
                    if t1 == 0 then
                        goto .next_hp
                    end

                    // SET_FEATURE(PORT_RESET=4): bmReq=0x23, bReq=3, wVal=4, wIdx=hp_s, wLen=0
                    a0 := hslot_s
                    movi @a1, 0x00040323
                    t0 := hp_s
                    t0 <<= 32
                    a1 |= t0
                    a2 = 0
                    a3 = 0
                    invoke xhci_ctrl_xfer
                    if r1 ~= err.OK then
                        goto .next_hp
                    end

                    // Wait up to 200 ms for C_PORT_RESET (wPortChange bit 4) & PORT_RESET == 0
                    t0 = 200
                    mem64[stack + frame.poll_i] = t0
                .rst_poll:
                    t0 = mem64[stack + frame.poll_i]
                    if t0 == 0 then
                        goto .next_hp
                    end
                    t0 -= 1
                    mem64[stack + frame.poll_i] = t0

                    a0 := hslot_s
                    movi @a1, 0x00040000000000a3
                    t0 := hp_s
                    t0 <<= 32
                    a1 |= t0
                    a2 = 4
                    a3 = 1
                    invoke xhci_ctrl_xfer
                    if r1 ~= err.OK then
                        goto .next_hp
                    end

                    addr @t0, g_slab_va
                    t0 = mem64[t0]
                    movi @t1, SLAB_PAGE_CTRL_BUF * typ.PAGE_SIZE
                    t0 += t1
                    a0 = mem16[t0 + 0]                  // wPortStatus
                    a1 = mem16[t0 + 2]                  // wPortChange
                    a1 &= 0x10                          // C_PORT_RESET
                    if a1 ~= 0 then
                        a0 &= 0x10                      // PORT_RESET cleared?
                        if a0 == 0 then
                            goto .rst_done
                        end
                    end
                    movi @a0, XHCI_SLEEP_STEP_NS
                    invoke xhci_sleep_ns
                    goto .rst_poll

                .rst_done:
                    // CLEAR_FEATURE(C_PORT_RESET=20): bmReq=0x23, bReq=1, wVal=20, wIdx=hp_s, wLen=0
                    a0 := hslot_s
                    movi @a1, 0x00140123
                    t0 := hp_s
                    t0 <<= 32
                    a1 |= t0
                    a2 = 0
                    a3 = 0
                    invoke xhci_ctrl_xfer

                    movi @a0, 10000000                  // 10 ms post-reset settle
                    invoke xhci_sleep_ns

                    // Re-read GET_STATUS to check PORT_ENABLE & child speed
                    a0 := hslot_s
                    movi @a1, 0x00040000000000a3
                    t0 := hp_s
                    t0 <<= 32
                    a1 |= t0
                    a2 = 4
                    a3 = 1
                    invoke xhci_ctrl_xfer
                    if r1 ~= err.OK then
                        goto .next_hp
                    end

                    addr @t0, g_slab_va
                    t0 = mem64[t0]
                    movi @t1, SLAB_PAGE_CTRL_BUF * typ.PAGE_SIZE
                    t0 += t1
                    t1 = mem16[t0 + 0]                  // wPortStatus
                    a0 := t1
                    a0 &= 2                             // PORT_ENABLE
                    if a0 == 0 then
                        goto .next_hp
                    end

                    // Decode child speed: bit 9 = LS (2), bit 10 = HS (3), else FS (1)
                    a1 = 1
                    a0 := t1
                    a0 &= 0x0200
                    if a0 ~= 0 then
                        a1 = 2
                    else
                        a0 := t1
                        a0 &= 0x0400
                        if a0 ~= 0 then
                            a1 = 3
                        end
                    end

                    // Set TT Hub Slot & Port if parent hub is HS (3) and child is FS/LS (< 3)
                    a3 = 0
                    t0 = mem64[stack + frame.hspd]
                    if t0 == 3 then
                        if a1 <u 3 then
                            a3 := hp_s
                            a3 <<= 8
                            a3 |= hslot_s
                        end
                    end

                    a0 := rport_s
                    a2 := hp_s                          // depth-1 Route String = hub port [1..15]
                    invoke xhci_enumerate_device

                .next_hp:
                    hp_s += 1
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    // xhci_enumerate_all() -> ret0=err
    // Scans all Root Hub ports [1..g_max_ports] and enumerates every connected USB 2.0/3.x device (including Hubs!).
    align 4
    xhci_enumerate_all:
        do
            let pid_s @ abi.s0, nports_s @ abi.s1, dev_s @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                // Clear previous enumeration state
                t0 = 0
                addr @a0, g_dev_count
                mem32[a0] = t0:32
                addr @a0, g_hid_count
                mem32[a0] = t0:32
                addr @a0, g_msc_count
                mem32[a0] = t0:32
                addr @a0, g_total_hid_fields
                mem32[a0] = t0:32
                addr @a0, g_hid_flags
                mem32[a0] = t0:32
                addr @a0, g_devs
                movi @a1, XHCI_MAX_DEVS * UsbDevRec.SIZE
                invoke mem.zero

                invoke xhci_slab_ensure
                if r0 ~= err.OK then
                    goto .done
                end

                addr @t0, g_max_ports
                nports_s:32 = mem32[t0]
                pid_s = 1
                while pid_s <=u nports_s do
                    a0 := pid_s
                    invoke xhci_reset_port
                    if r1 == err.OK then
                        a1 := r0                        // speed
                        a0 := pid_s                     // root_port_id
                        a2 = 0                          // route_str = 0 (direct root hub port)
                        a3 = 0                          // tt_info = 0
                        invoke xhci_enumerate_device
                        if r1 == err.OK then
                            dev_s := r0
                            t0 = mem8[dev_s + UsbDevRec.dev_class]
                            if t0 == 0x09 then
                                a0 := dev_s
                                invoke xhci_enumerate_hub
                            else
                                t0 = mem8[dev_s + UsbDevRec.if_class]
                                if t0 == 0x09 then
                                    a0 := dev_s
                                    invoke xhci_enumerate_hub
                                end
                            end
                        end
                    end
                    pid_s += 1
                end

                t0 = 1
                addr @a0, g_enumerated
                mem32[a0] = t0:32
                r0 = err.OK
            .done:
            end
            ret
        end

    // xhci_msc_read_sector(arg0=lba, arg1=out_512b_va) -> ret0=err
    // Reads 1 512-byte sector via SCSI READ(10) (0x28) over BOT from the first enumerated MSC device.
    align 4
    xhci_msc_read_sector:
        do
            let lba_s @ abi.s0, dst_s @ abi.s1, i_s @ abi.s2, dev_s @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(cdb: u8[16]), align 16
                lba_s := a0
                dst_s := a1

                // Auto-enumerate if not yet enumerated (e.g., right after RHO1 live handover!)
                addr @t0, g_enumerated
                t1:32 = mem32[t0]
                if t1 == 0 then
                    invoke xhci_enumerate_all
                    if r0 ~= err.OK then
                        goto .done
                    end
                end

                // Find first MSC-ready device
                addr @t0, g_dev_count
                t1:32 = mem32[t0]
                i_s = 0
                dev_s = 0
                while i_s <u t1 do
                    addr @a0, g_devs
                    a1 := i_s
                    a1 <<= 6
                    a0 += a1
                    a1 = mem8[a0 + UsbDevRec.msc_ready]
                    if a1 ~= 0 then
                        dev_s := a0
                        break
                    end
                    i_s += 1
                end
                if dev_s == 0 then
                    r0 = err.ERR_NOT_FOUND
                    goto .done
                end

                // Bounds check LBA against SCSI READ_CAPACITY blocks
                t0 = mem64[dev_s + UsbDevRec.msc_blocks]
                if lba_s >=u t0 then
                    r0 = err.ERR_RANGE
                    goto .done
                end

                // Build 10-byte SCSI READ(10) CDB: 28 00 [LBA32 BE] 00 00 01 00
                addr_stack @t0, frame.cdb
                t1 = 0
                mem64[t0 + 0] = t1
                mem64[t0 + 8] = t1
                t1 = 0x28
                mem8[t0 + 0] = t1
                t1 := lba_s
                t1 >>= 24
                mem8[t0 + 2] = t1
                t1 := lba_s
                t1 >>= 16
                mem8[t0 + 3] = t1
                t1 := lba_s
                t1 >>= 8
                mem8[t0 + 4] = t1
                mem8[t0 + 5] = lba_s
                t1 = 1
                mem8[t0 + 8] = t1                       // transfer length = 1 block

                a0 := dev_s
                a1 := t0
                a2 = 10
                a3 = 512
                a4 = 1                                  // IN
                invoke xhci_bot_cmd_retry
                if r0 ~= err.OK then
                    goto .done
                end

                // Copy 512-byte sector payload to caller destination
                a0 := dst_s
                addr @a1, g_slab_va
                a1 = mem64[a1]
                movi @t0, (SLAB_PAGE_BULK_BUF * typ.PAGE_SIZE) + BULK_DATA_OFF
                a1 += t0
                a2 = 512
                invoke mem.copy
                r0 = err.OK
            .done:
            end
            ret
        end

    // xhci_hw_quiesce() — halts controller (USBCMD.RS = 0) & waits for USBSTS.HCH == 1
    align 4
    xhci_hw_quiesce:
        do
            let op_s @ abi.s0, i_s @ abi.s1
            let a0 @ abi.arg0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @t0, g_op_base
                op_s = mem64[t0]
                if op_s ~= 0 then
                    t0:32 = mem32[op_s + usb_xhci.OP_USBCMD]
                    movi @t1, 0xfffffff8                // clear RS, HCRST, INTE
                    t0 &= t1
                    mem32[op_s + usb_xhci.OP_USBCMD] = t0:32
                    invoke drv.mmio_barrier

                    i_s = 200
                    while i_s ~= 0 do
                        invoke drv.mmio_barrier
                        t0:32 = mem32[op_s + usb_xhci.OP_USBSTS]
                        t0 &= usb_xhci.USBSTS_HCH
                        if t0 ~= 0 then
                            break
                        end
                        movi @a0, XHCI_SLEEP_STEP_NS
                        invoke xhci_sleep_ns
                        i_s -= 1
                    end
                end
            end
            ret
        end

    // xhci_hw_init() -> ret0=err
    align 4
    xhci_hw_init:
        do
            let bar_s @ abi.s0, op_s @ abi.s1, ir0_s @ abi.s2, i_s @ abi.s3, nsp_s @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(tmp_iova: u64), align 16
                // Reset enumeration flag on every controller re-init
                t0 = 0
                addr @t1, g_enumerated
                mem32[t1] = t0:32

                // 1. Verify PCIe class code == 0x0c0330 (xHCI) & claim raw PCIe ownership
                movi @a0, drv.H_DRV_PCI
                a1 = 0x08
                invoke drv.pci_cfg_read32
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                r0 >>= 8
                movi @t0, XHCI_PCI_CLASS
                if r0 ~= t0 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end

                movi @a0, drv.H_DRV_PCI
                invoke drv.pci_claim_raw
                if r0 ~= err.OK then
                    goto .done
                end

                // 2. Map BAR0 UC once
                addr @t0, g_bar0_va
                bar_s = mem64[t0]
                if bar_s == 0 then
                    movi @a0, drv.H_DRV_PCI
                    a1 = 0
                    a2 = 0
                    addr @a3, g_bar0_vmo
                    addr @a4, g_bar0_size
                    invoke drv.pci_map_bar
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    bar_s := r0
                    addr @t0, g_bar0_va
                    mem64[t0] = bar_s
                end

                // 3. Enable PCI MEM_SPACE | BUS_MASTER (and clear INTX_DISABLE on aarch64)
                movi @a0, drv.H_DRV_PCI
                a1 = 0x04
                invoke drv.pci_cfg_read32
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                a2 := r0
                a2 &= 0xffff
                a2 |= 0x06
                t0 = drv.DRV_IS_ARM64
                if t0 ~= 0 then
                    movi @t1, 0xfffffbff
                    a2 &= t1
                end
                movi @a0, drv.H_DRV_PCI
                a1 = 0x04
                invoke drv.pci_cfg_write32
                if r0 ~= err.OK then
                    goto .done
                end

                // 4. Read Capability Registers & Walk HCCPARAMS1.xECP BEFORE issuing HCRST!
                invoke drv.mmio_barrier
                t0 = mem8[bar_s + usb_xhci.CAP_CAPLENGTH]
                if t0 <u 0x20 then
                    r0 = err.ERR_IO
                    goto .done
                end
                op_s := bar_s
                op_s += t0
                addr @t0, g_op_base
                mem64[t0] = op_s

                invoke xhci_walk_xecp

                t0:32 = mem32[bar_s + usb_xhci.CAP_HCSPARAMS1]
                t1 := t0
                t1 &= 0xff                              // MaxSlots
                if t1 == 0 then
                    r0 = err.ERR_IO
                    goto .done
                end
                if t1 >u XHCI_MAX_SLOTS_CAP then
                    t1 = XHCI_MAX_SLOTS_CAP
                end
                addr @a0, g_max_slots
                mem32[a0] = t1:32

                t1 := t0
                t1 >>= 24
                t1 &= 0xff                              // MaxPorts
                if t1 >u XHCI_MAX_PORTS_CAP then
                    t1 = XHCI_MAX_PORTS_CAP
                end
                addr @a0, g_max_ports
                mem32[a0] = t1:32

                // HCSPARAMS2: MaxScratchpadBufs = (([25:21] << 5) | [31:27]), up to 1023
                t0:32 = mem32[bar_s + usb_xhci.CAP_HCSPARAMS2]
                nsp_s := t0
                nsp_s >>= 21
                nsp_s &= 0x1f
                nsp_s <<= 5
                t1 := t0
                t1 >>= 27
                t1 &= 0x1f
                nsp_s |= t1
                if nsp_s >u XHCI_MAX_SCRATCHPADS then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end

                t0:32 = mem32[bar_s + usb_xhci.CAP_DBOFF]
                movi @t1, 0xfffffffc
                t0 &= t1
                if t0 == 0 then
                    r0 = err.ERR_IO
                    goto .done
                end
                t0 += bar_s
                addr @t1, g_db_base
                mem64[t1] = t0

                t0:32 = mem32[bar_s + usb_xhci.CAP_RTSOFF]
                movi @t1, 0xffffffe0
                t0 &= t1
                if t0 == 0 then
                    r0 = err.ERR_IO
                    goto .done
                end
                t0 += bar_s
                addr @t1, g_rt_base
                mem64[t1] = t0
                ir0_s := t0
                ir0_s += usb_xhci.RT_IR0
                addr @t1, g_ir0_base
                mem64[t1] = ir0_s

                // Verify 4 KiB page size support (PAGESIZE bit 0)
                t0:32 = mem32[op_s + usb_xhci.OP_PAGESIZE]
                t0 &= 1
                if t0 == 0 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end

                // 5. Wait USBSTS.CNR == 0 before touching operational registers
                i_s = 500
                while i_s ~= 0 do
                    invoke drv.mmio_barrier
                    t0:32 = mem32[op_s + usb_xhci.OP_USBSTS]
                    t0 &= usb_xhci.USBSTS_CNR
                    if t0 == 0 then
                        break
                    end
                    movi @a0, XHCI_SLEEP_STEP_NS
                    invoke xhci_sleep_ns
                    i_s -= 1
                end
                if i_s == 0 then
                    r0 = err.ERR_TIMED_OUT
                    goto .done
                end

                // 6. Halt controller (USBCMD.RS = 0, wait USBSTS.HCH == 1)
                t0:32 = mem32[op_s + usb_xhci.OP_USBCMD]
                movi @t1, 0xfffffffe
                t0 &= t1
                mem32[op_s + usb_xhci.OP_USBCMD] = t0:32
                invoke drv.mmio_barrier

                i_s = 200
                while i_s ~= 0 do
                    invoke drv.mmio_barrier
                    t0:32 = mem32[op_s + usb_xhci.OP_USBSTS]
                    t0 &= usb_xhci.USBSTS_HCH
                    if t0 ~= 0 then
                        break
                    end
                    movi @a0, XHCI_SLEEP_STEP_NS
                    invoke xhci_sleep_ns
                    i_s -= 1
                end
                if i_s == 0 then
                    r0 = err.ERR_TIMED_OUT
                    goto .done
                end

                // 7. Reset controller (USBCMD.HCRST = 1, wait HCRST == 0 && USBSTS.CNR == 0)
                t0 = usb_xhci.USBCMD_HCRST
                mem32[op_s + usb_xhci.OP_USBCMD] = t0:32
                invoke drv.mmio_barrier

                i_s = 500
                while i_s ~= 0 do
                    invoke drv.mmio_barrier
                    t0:32 = mem32[op_s + usb_xhci.OP_USBCMD]
                    t0 &= usb_xhci.USBCMD_HCRST
                    if t0 == 0 then
                        t1:32 = mem32[op_s + usb_xhci.OP_USBSTS]
                        t1 &= usb_xhci.USBSTS_CNR
                        if t1 == 0 then
                            break
                        end
                    end
                    movi @a0, XHCI_SLEEP_STEP_NS
                    invoke xhci_sleep_ns
                    i_s -= 1
                end
                if i_s == 0 then
                    r0 = err.ERR_TIMED_OUT
                    goto .done
                end

                // 8. Allocate (or zero-reuse) DCBAA, optional Scratchpad (<= 1023), Command Ring, Event Ring, ERST
                addr @t0, g_dcbaa_va
                a0 = mem64[t0]
                if a0 == 0 then
                    movi @a0, drv.H_DRV_PCI
                    movi @a1, typ.PAGE_SIZE
                    a2 = devt.DMA_DIR_BIDIR
                    addr @a3, g_dcbaa_vmo
                    addr @a4, g_dcbaa_dma
                    addr @a5, g_dcbaa_iova
                    invoke drv.dmabuf_alloc
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    addr @t0, g_dcbaa_va
                    mem64[t0] = r0
                else
                    movi @a1, typ.PAGE_SIZE
                    invoke mem.zero
                end

                if nsp_s ~= 0 then
                    addr @t0, g_spa_va
                    a0 = mem64[t0]
                    if a0 == 0 then
                        if nsp_s >u 512 then
                            movi @a1, 2 * typ.PAGE_SIZE
                        else
                            movi @a1, typ.PAGE_SIZE
                        end
                        addr @t0, g_spa_bytes
                        mem64[t0] = a1
                        movi @a0, drv.H_DRV_PCI
                        a2 = devt.DMA_DIR_BIDIR
                        addr @a3, g_spa_vmo
                        addr @a4, g_spa_dma
                        addr @a5, g_spa_iova
                        invoke drv.dmabuf_alloc
                        if r1 ~= err.OK then
                            r0 := r1
                            goto .done
                        end
                        addr @t0, g_spa_va
                        mem64[t0] = r0
                    else
                        addr @t0, g_spa_bytes
                        a1 = mem64[t0]
                        invoke mem.zero
                    end

                    addr @t0, g_spb_va
                    a0 = mem64[t0]
                    if a0 == 0 then
                        a1 := nsp_s
                        a1 <<= typ.PAGE_SHIFT
                        addr @t0, g_spb_bytes
                        mem64[t0] = a1
                        movi @a0, drv.H_DRV_PCI
                        a2 = devt.DMA_DIR_BIDIR
                        addr @a3, g_spb_vmo
                        addr @a4, g_spb_dma
                        addr_stack @a5, frame.tmp_iova
                        invoke drv.dmabuf_alloc
                        if r1 ~= err.OK then
                            r0 := r1
                            goto .done
                        end
                        addr @t0, g_spb_va
                        mem64[t0] = r0
                    else
                        addr @t0, g_spb_bytes
                        a1 = mem64[t0]
                        invoke mem.zero
                    end

                    i_s = 0
                    while i_s <u nsp_s do
                        movi @a0, drv.H_DRV_PCI
                        addr @t0, g_spb_dma
                        a1 = mem64[t0]
                        a2 := i_s
                        invoke drv.dmabuf_page_iova
                        if r1 ~= err.OK then
                            r0 := r1
                            goto .done
                        end
                        addr @t0, g_spa_va
                        t0 = mem64[t0]
                        mem64[t0 + i_s * 8] = r0
                        i_s += 1
                    end

                    addr @t0, g_spb_dma
                    a0 = mem64[t0]
                    a1 = 0
                    addr @t0, g_spb_bytes
                    a2 = mem64[t0]
                    a3 = devt.DMA_SYNC_FOR_DEV
                    invoke drv.dmabuf_sync

                    addr @t0, g_spa_dma
                    a0 = mem64[t0]
                    a1 = 0
                    addr @t0, g_spa_bytes
                    a2 = mem64[t0]
                    a3 = devt.DMA_SYNC_FOR_DEV
                    invoke drv.dmabuf_sync

                    addr @t0, g_dcbaa_va
                    t0 = mem64[t0]
                    addr @t1, g_spa_iova
                    t1 = mem64[t1]
                    mem64[t0 + 0] = t1
                end

                addr @t0, g_dcbaa_dma
                a0 = mem64[t0]
                a1 = 0
                movi @a2, typ.PAGE_SIZE
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke drv.dmabuf_sync

                // Command Ring (256 TRBs, Link TRB at slot 255)
                addr @t0, g_cmd_va
                a0 = mem64[t0]
                if a0 == 0 then
                    movi @a0, drv.H_DRV_PCI
                    movi @a1, typ.PAGE_SIZE
                    a2 = devt.DMA_DIR_BIDIR
                    addr @a3, g_cmd_vmo
                    addr @a4, g_cmd_dma
                    addr @a5, g_cmd_iova
                    invoke drv.dmabuf_alloc
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    addr @t0, g_cmd_va
                    mem64[t0] = r0
                else
                    movi @a1, typ.PAGE_SIZE
                    invoke mem.zero
                end

                addr @t0, g_cmd_va
                t0 = mem64[t0]
                t0 += XHCI_RING_USABLE * usb_xhci.Trb.SIZE
                addr @t1, g_cmd_iova
                t1 = mem64[t1]
                mem64[t0 + usb_xhci.Trb.param] = t1
                t1 = 0
                mem32[t0 + usb_xhci.Trb.status] = t1:32
                t1 = (usb_xhci.TRB_LINK << 10) | TRB_FLAG_TC | 1
                mem32[t0 + usb_xhci.Trb.control] = t1:32

                addr @t0, g_cmd_dma
                a0 = mem64[t0]
                a1 = 0
                movi @a2, typ.PAGE_SIZE
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke drv.dmabuf_sync

                t1 = 0
                addr @t0, g_cmd_idx
                mem32[t0] = t1:32
                t1 = 1
                addr @t0, g_cmd_pcs
                mem32[t0] = t1:32

                // Event Ring (256 TRBs)
                addr @t0, g_ev_va
                a0 = mem64[t0]
                if a0 == 0 then
                    movi @a0, drv.H_DRV_PCI
                    movi @a1, typ.PAGE_SIZE
                    a2 = devt.DMA_DIR_BIDIR
                    addr @a3, g_ev_vmo
                    addr @a4, g_ev_dma
                    addr @a5, g_ev_iova
                    invoke drv.dmabuf_alloc
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    addr @t0, g_ev_va
                    mem64[t0] = r0
                else
                    movi @a1, typ.PAGE_SIZE
                    invoke mem.zero
                end

                addr @t0, g_ev_dma
                a0 = mem64[t0]
                a1 = 0
                movi @a2, typ.PAGE_SIZE
                a3 = devt.DMA_SYNC_FOR_CPU
                invoke drv.dmabuf_sync

                t1 = 0
                addr @t0, g_ev_idx
                mem32[t0] = t1:32
                t1 = 1
                addr @t0, g_ev_ccs
                mem32[t0] = t1:32

                // ERST (1 segment pointing to Event Ring)
                addr @t0, g_erst_va
                a0 = mem64[t0]
                if a0 == 0 then
                    movi @a0, drv.H_DRV_PCI
                    movi @a1, typ.PAGE_SIZE
                    a2 = devt.DMA_DIR_BIDIR
                    addr @a3, g_erst_vmo
                    addr @a4, g_erst_dma
                    addr @a5, g_erst_iova
                    invoke drv.dmabuf_alloc
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    addr @t0, g_erst_va
                    mem64[t0] = r0
                else
                    movi @a1, typ.PAGE_SIZE
                    invoke mem.zero
                end

                addr @t0, g_erst_va
                t0 = mem64[t0]
                addr @t1, g_ev_iova
                t1 = mem64[t1]
                mem64[t0 + usb_xhci.ErstEntry.ring_base] = t1
                t1 = XHCI_RING_TRBS
                mem16[t0 + usb_xhci.ErstEntry.ring_size] = t1
                t1 = 0
                mem16[t0 + usb_xhci.ErstEntry.rsvd0] = t1
                mem32[t0 + usb_xhci.ErstEntry.rsvd1] = t1:32

                addr @t0, g_erst_dma
                a0 = mem64[t0]
                a1 = 0
                a2 = usb_xhci.ErstEntry.SIZE
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke drv.dmabuf_sync

                // 9. Program CONFIG, DCBAAP, CRCR, and Interrupter 0 (ERSTSZ, ERDP, ERSTBA, IMOD=0x100, IMAN)
                addr @t0, g_max_slots
                t0:32 = mem32[t0]
                mem32[op_s + usb_xhci.OP_CONFIG] = t0:32
                invoke drv.mmio_barrier

                a0 := op_s
                a0 += usb_xhci.OP_DCBAAP
                addr @t0, g_dcbaa_iova
                a1 = mem64[t0]
                invoke xhci_wr64

                a0 := op_s
                a0 += usb_xhci.OP_CRCR
                addr @t0, g_cmd_iova
                a1 = mem64[t0]
                a1 |= 1                                 // RCS = 1
                invoke xhci_wr64

                t0 = 1
                mem32[ir0_s + usb_xhci.IR_ERSTSZ] = t0:32
                invoke drv.mmio_barrier

                a0 := ir0_s
                a0 += usb_xhci.IR_ERDP
                addr @t0, g_ev_iova
                a1 = mem64[t0]
                invoke xhci_wr64

                a0 := ir0_s
                a0 += usb_xhci.IR_ERSTBA
                addr @t0, g_erst_iova
                a1 = mem64[t0]
                invoke xhci_wr64

                movi @t0, XHCI_IMOD_DEFAULT             // ~64 us moderation for 0% idle CPU + storm protection
                mem32[ir0_s + usb_xhci.IR_IMOD] = t0:32
                t0 = usb_xhci.IMAN_IE | usb_xhci.IMAN_IP
                mem32[ir0_s + usb_xhci.IR_IMAN] = t0:32
                invoke drv.mmio_barrier

                // 10. Start controller (USBCMD = RS | INTE), wait USBSTS.HCH == 0
                t0 = usb_xhci.USBCMD_RS | usb_xhci.USBCMD_INTE
                mem32[op_s + usb_xhci.OP_USBCMD] = t0:32
                invoke drv.mmio_barrier

                i_s = 200
                while i_s ~= 0 do
                    invoke drv.mmio_barrier
                    t0:32 = mem32[op_s + usb_xhci.OP_USBSTS]
                    t0 &= usb_xhci.USBSTS_HCH
                    if t0 == 0 then
                        break
                    end
                    movi @a0, XHCI_SLEEP_STEP_NS
                    invoke xhci_sleep_ns
                    i_s -= 1
                end
                if i_s == 0 then
                    r0 = err.ERR_TIMED_OUT
                    goto .done
                end

                invoke xhci_ack_irq

                // 11. Self-test live hardware rings with a real xHCI NO-OP Command TRB (type=23 -> CC==1)!
                invoke xhci_run_noop
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    align 4
    xhci_bind_active:
        do
            let pt_s @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, t0 @ abi.t0
            frame save abi.lr, abi.s0, align 16
                addr @t0, g_port_h
                pt_s = mem64[t0]

                a0 := pt_s
                movi @a1, drv.H_DRV_CLIENT
                a2 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                a3 = drv.DRV_KEY_CLIENT
                a4 = 0
                invoke drv.port_bind_sig

                a0 := pt_s
                movi @a1, drv.H_DRV_PCI
                a2 = ipc.SIG_READABLE
                a3 = drv.DRV_KEY_PCI_IRQ
                a4 = 0
                invoke drv.port_bind_sig

                addr @t0, g_pci_bound
                a0 = 1
                mem64[t0] = a0
            end
            ret
        end

    align 4
    xhci_unbind_active:
        do
            let pt_s @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, t0 @ abi.t0
            frame save abi.lr, abi.s0, align 16
                addr @t0, g_pci_bound
                a0 = 0
                mem64[t0] = a0

                addr @t0, g_port_h
                pt_s = mem64[t0]

                a0 := pt_s
                movi @a1, drv.H_DRV_CLIENT
                a2 = 0
                a3 = drv.DRV_KEY_CLIENT
                a4 = ipc.PORT_BIND_UNBIND
                invoke drv.port_bind_sig

                a0 := pt_s
                movi @a1, drv.H_DRV_PCI
                a2 = 0
                a3 = drv.DRV_KEY_PCI_IRQ
                a4 = ipc.PORT_BIND_UNBIND
                invoke drv.port_bind_sig
            end
            ret
        end

    // xhci_send_ho(arg0=op, arg1=epoch, arg2=aux, arg3=opt_vmo_h) -> ret0=err
    align 4
    xhci_send_ho:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, locals(msg: u8[handover.HandoverControlMsg.SIZE], gr: u8[st.HandleGrant.SIZE]), align 16
                addr_stack @t0, frame.msg
                movi @t1, handover.HANDOVER_MAGIC
                mem32[t0 + handover.HandoverControlMsg.magic] = t1:32
                t1 = handover.HANDOVER_VER_MAJOR
                mem16[t0 + handover.HandoverControlMsg.ver_major] = t1
                t1 = handover.HANDOVER_VER_MINOR
                mem16[t0 + handover.HandoverControlMsg.ver_minor] = t1
                mem32[t0 + handover.HandoverControlMsg.op] = a0:32
                t1 = 0
                mem32[t0 + handover.HandoverControlMsg.flags] = t1:32
                mem64[t0 + handover.HandoverControlMsg.epoch] = a1
                mem64[t0 + handover.HandoverControlMsg.aux] = a2

                if a3 ~= 0 then
                    addr_stack @t1, frame.gr
                    mem64[t1 + st.HandleGrant.src_handle] = a3
                    a0 = 0
                    mem32[t1 + st.HandleGrant.dst_slot] = a0:32
                    movi @a0, typ.RIGHT_ALL
                    mem32[t1 + st.HandleGrant.rights_mask] = a0:32
                    a0 = st.GRANT_MOVE
                    mem32[t1 + st.HandleGrant.flags] = a0:32
                    a0 = 0
                    mem32[t1 + st.HandleGrant.pad] = a0:32

                    movi @a0, drv.H_DRV_HANDOVER
                    a1 := t0
                    a2 = handover.HandoverControlMsg.SIZE
                    a3 := t1
                    a4 = 1
                else
                    movi @a0, drv.H_DRV_HANDOVER
                    a1 := t0
                    a2 = handover.HandoverControlMsg.SIZE
                    a3 = 0
                    a4 = 0
                end
                invoke drv.chan_send_msg
            end
            ret
        end

    // xhci_handle_client() -> ret0=1 if message handled, 0 if none pending
    // Speaks INP1: OP_INFO=1 (32B), OP_PING_CMD=2 (32B), OP_ENUMERATE=3 (64B), OP_MSC_READ=4 (32B+512B)
    align 4
    xhci_handle_client:
        do
            let mlen_s @ abi.s0, op_s @ abi.s1, rlen_s @ abi.s2, i_s @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                movi @a0, drv.H_DRV_CLIENT
                addr @a1, g_req_buf
                a2 = 64
                a3 = 0
                a4 = 0
                invoke drv.chan_recv_msg
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end

                mlen_s := r0
                movi @t1, 0xffffffff
                mlen_s &= t1
                if mlen_s <u DrvXhciReq.SIZE then
                    r0 = 1
                    goto .done
                end

                addr @t0, g_req_buf
                t1:32 = mem32[t0 + DrvXhciReq.magic]
                movi @a0, DRV_XHCI_MAGIC
                if t1:32 ~= a0:32 then
                    r0 = 1
                    goto .done
                end

                op_s = mem16[t0 + DrvXhciReq.op]
                rlen_s = DrvXhciResp.SIZE

                addr @a0, g_resp_buf
                a1 = DrvXhciResp.SIZE + DrvXhciEnumSummary.SIZE
                invoke mem.zero
                addr @t0, g_resp_buf
                movi @t1, DRV_XHCI_MAGIC
                mem32[t0 + DrvXhciResp.magic] = t1:32
                addr @t1, g_req_buf
                a0 = mem64[t1 + DrvXhciReq.seq]
                mem64[t0 + DrvXhciResp.seq] = a0
                addr @t1, g_max_slots
                a0:32 = mem32[t1]
                mem16[t0 + DrvXhciResp.max_slots] = a0
                addr @t1, g_max_ports
                a0:32 = mem32[t1]
                mem16[t0 + DrvXhciResp.max_ports] = a0
                addr @t1, g_epoch
                a0 = mem64[t1]
                mem32[t0 + DrvXhciResp.gen] = a0:32

                if op_s == DRV_XHCI_OP_INFO then
                    t1 = err.OK
                    mem32[t0 + DrvXhciResp.status] = t1:32
                elseif op_s == DRV_XHCI_OP_PING_CMD then
                    invoke xhci_run_noop
                    addr @t0, g_resp_buf
                    mem32[t0 + DrvXhciResp.status] = r1:32
                    if r1 == err.OK then
                        addr @t1, g_reqs
                        a0 = mem64[t1]
                        a0 += 1
                        mem64[t1] = a0
                    end
                elseif op_s == DRV_XHCI_OP_ENUMERATE then
                    // Enumerate if not yet enumerated (or flags & 1 forces re-enumerate)
                    addr @t0, g_req_buf
                    t1 = mem16[t0 + DrvXhciReq.flags]
                    t1 &= 1
                    addr @t0, g_enumerated
                    a1:32 = mem32[t0]
                    if a1 == 0 then
                        t1 = 1
                    end
                    if t1 ~= 0 then
                        invoke xhci_enumerate_all
                    else
                        r0 = err.OK
                    end
                    addr @t0, g_resp_buf
                    mem32[t0 + DrvXhciResp.status] = r0:32
                    if r0 == err.OK then
                        addr @t1, g_reqs
                        a0 = mem64[t1]
                        a0 += 1
                        mem64[t1] = a0

                        // Populate DrvXhciEnumSummary inline after DrvXhciResp
                        t0 += DrvXhciResp.SIZE
                        addr @t1, g_dev_count
                        a0:32 = mem32[t1]
                        mem32[t0 + DrvXhciEnumSummary.dev_count] = a0:32
                        addr @t1, g_hid_count
                        a0:32 = mem32[t1]
                        mem32[t0 + DrvXhciEnumSummary.hid_count] = a0:32
                        addr @t1, g_msc_count
                        a0:32 = mem32[t1]
                        mem32[t0 + DrvXhciEnumSummary.msc_count] = a0:32
                        addr @t1, g_total_hid_fields
                        a0:32 = mem32[t1]
                        mem32[t0 + DrvXhciEnumSummary.total_hid_fields] = a0:32
                        addr @t1, g_hid_flags
                        a0:32 = mem32[t1]
                        mem32[t0 + DrvXhciEnumSummary.hid_flags] = a0:32

                        // Find first MSC-ready device to report msc_blocks & msc_block_bytes
                        addr @t1, g_dev_count
                        a1:32 = mem32[t1]
                        i_s = 0
                        while i_s <u a1 do
                            addr @a2, g_devs
                            a3 := i_s
                            a3 <<= 6
                            a2 += a3
                            a3 = mem8[a2 + UsbDevRec.msc_ready]
                            if a3 ~= 0 then
                                a3 = mem64[a2 + UsbDevRec.msc_blocks]
                                mem64[t0 + DrvXhciEnumSummary.msc_blocks] = a3
                                a3:32 = mem32[a2 + UsbDevRec.msc_block_bytes]
                                mem32[t0 + DrvXhciEnumSummary.msc_block_bytes] = a3:32
                                break
                            end
                            i_s += 1
                        end
                        rlen_s = DrvXhciResp.SIZE + DrvXhciEnumSummary.SIZE
                    end
                elseif op_s == DRV_XHCI_OP_MSC_READ then
                    addr @t1, g_req_buf
                    a0 = mem64[t1 + DrvXhciReq.seq]     // seq = LBA
                    addr @a1, g_resp_buf
                    a1 += DrvXhciResp.SIZE
                    invoke xhci_msc_read_sector
                    addr @t0, g_resp_buf
                    mem32[t0 + DrvXhciResp.status] = r0:32
                    if r0 == err.OK then
                        addr @t1, g_reqs
                        a0 = mem64[t1]
                        a0 += 1
                        mem64[t1] = a0
                        rlen_s = DrvXhciResp.SIZE + 512
                    end
                else
                    t1 = err.ERR_UNSUPPORTED
                    mem32[t0 + DrvXhciResp.status] = t1:32
                end

                // Populate live connected port count, last completion code, and total NO-OP completions
                invoke xhci_count_connected_ports
                addr @t0, g_resp_buf
                mem16[t0 + DrvXhciResp.connected_ports] = r0
                addr @t1, g_last_cc
                a0:32 = mem32[t1]
                mem16[t0 + DrvXhciResp.last_cc] = a0
                addr @t1, g_noop_completions
                a0 = mem64[t1]
                mem32[t0 + DrvXhciResp.noop_completions] = a0:32

                movi @a0, drv.H_DRV_CLIENT
                addr @a1, g_resp_buf
                a2 := rlen_s
                a3 = 0
                a4 = 0
                invoke drv.chan_send_msg
                r0 = 1
            .done:
            end
            ret
        end

    // xhci_handle_handover() -> ret0=0 none, 1 handled, 2 retire
    align 4
    xhci_handle_handover:
        do
            let op_s @ abi.s0, ep_s @ abi.s1, aux_s @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                addr @t0, g_has_ho
                t0 = mem64[t0]
                if t0 == 0 then
                    r0 = 0
                    goto .done
                end

                movi @a0, drv.H_DRV_HANDOVER
                addr @a1, g_ho_msg
                a2 = handover.HandoverControlMsg.SIZE
                addr @a3, g_ho_h
                a4 = 8
                invoke drv.chan_recv_msg
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end

                addr @t0, g_ho_msg
                t1:32 = mem32[t0 + handover.HandoverControlMsg.magic]
                movi @a0, handover.HANDOVER_MAGIC
                if t1:32 ~= a0:32 then
                    r0 = 1
                    goto .done
                end

                op_s:32 = mem32[t0 + handover.HandoverControlMsg.op]
                ep_s = mem64[t0 + handover.HandoverControlMsg.epoch]
                aux_s = mem64[t0 + handover.HandoverControlMsg.aux]

                if op_s:32 == handover.HO_OP_PING then
                    a0 = handover.HO_OP_PONG
                    a1 := ep_s
                    a2 := aux_s
                    a3 = 0
                    invoke xhci_send_ho
                    r0 = 1
                    goto .done
                end
                if op_s:32 == handover.HO_OP_RETIRE then
                    r0 = 2
                    goto .done
                end
                if op_s:32 ~= handover.HO_OP_PREPARE then
                    r0 = 1
                    goto .done
                end

                // ---- HO_OP_PREPARE: unbind, halt USBCMD.RS=0, seal HandoverBlob (HO_SVC_DRV_INP) ----
                invoke xhci_unbind_active
                invoke xhci_hw_quiesce

                a0 = handover.HO_SVC_DRV_INP
                a1 := ep_s
                addr @t0, g_reqs
                a2 = mem64[t0]
                addr @t0, g_noop_completions
                a3 = mem64[t0]
                a4 = 0
                invoke drv.handover_seal_blob
                if r1 ~= err.OK then
                    a2 := r1
                    a0 = handover.HO_OP_CHECKPOINT_FAIL
                    a1 := ep_s
                    a3 = 0
                    invoke xhci_send_ho
                    invoke xhci_hw_init
                    invoke xhci_bind_active
                    r0 = 1
                    goto .done
                end

                a3 := r0
                a0 = handover.HO_OP_CHECKPOINT_OK
                a1 := ep_s
                a2 = drv.DRV_HANDOVER_BLOB_BYTES
                invoke xhci_send_ho

            .quiesced_wait:
                movi @a0, drv.H_DRV_HANDOVER
                addr @a1, g_ho_msg
                a2 = handover.HandoverControlMsg.SIZE
                addr @a3, g_ho_h
                a4 = 8
                invoke drv.chan_recv_msg
                t0 = err.ERR_PEER_CLOSED
                if r1 == t0 then
                    r0 = 2
                    goto .done
                end
                if r1 ~= err.OK then
                    a0 = sc.SYS_PORT_WAIT
                    addr @t0, g_port_h
                    a1 = mem64[t0]
                    addr @a2, g_ev
                    a3 = 1
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    goto .quiesced_wait
                end

                addr @t0, g_ho_msg
                t1:32 = mem32[t0 + handover.HandoverControlMsg.magic]
                movi @a0, handover.HANDOVER_MAGIC
                if t1:32 ~= a0:32 then
                    goto .quiesced_wait
                end

                op_s:32 = mem32[t0 + handover.HandoverControlMsg.op]
                ep_s = mem64[t0 + handover.HandoverControlMsg.epoch]
                aux_s = mem64[t0 + handover.HandoverControlMsg.aux]

                if op_s:32 == handover.HO_OP_PING then
                    a0 = handover.HO_OP_PONG
                    a1 := ep_s
                    a2 := aux_s
                    a3 = 0
                    invoke xhci_send_ho
                    goto .quiesced_wait
                end
                if op_s:32 == handover.HO_OP_RETIRE then
                    r0 = 2
                    goto .done
                end
                if op_s:32 == handover.HO_OP_RESUME_LOCAL then
                    invoke xhci_hw_init
                    if r0 ~= err.OK then
                        a2 := r0
                        a0 = handover.HO_OP_CHECKPOINT_FAIL
                        a1 := ep_s
                        a3 = 0
                        invoke xhci_send_ho
                        r0 = 2
                        goto .done
                    end
                    invoke xhci_bind_active
                    a0 = handover.HO_OP_READY
                    a1 := ep_s
                    a2 = 0
                    a3 = 0
                    invoke xhci_send_ho
                    r0 = 1
                    goto .done
                end
                goto .quiesced_wait
            .done:
            end
            ret
        end

    // xhci_wait_activate() -> ret0=err
    align 4
    xhci_wait_activate:
        do
            let ep_s @ abi.s0, hcnt_s @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, locals(pl: u8[drv.DriverHandoverPayload.SIZE]), align 16
            .wait_loop:
                movi @a0, drv.H_DRV_HANDOVER
                addr @a1, g_ho_msg
                a2 = handover.HandoverControlMsg.SIZE
                addr @a3, g_ho_h
                a4 = 8
                invoke drv.chan_recv_msg
                t0 = err.ERR_PEER_CLOSED
                if r1 == t0 then
                    r0 = err.ERR_PEER_CLOSED
                    goto .done
                end
                if r1 ~= err.OK then
                    a0 = sc.SYS_PORT_WAIT
                    addr @t0, g_port_h
                    a1 = mem64[t0]
                    addr @a2, g_ev
                    a3 = 1
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    goto .wait_loop
                end

                hcnt_s := r0
                hcnt_s >>= 32
                addr @t0, g_ho_msg
                t1:32 = mem32[t0 + handover.HandoverControlMsg.magic]
                movi @a0, handover.HANDOVER_MAGIC
                if t1:32 ~= a0:32 then
                    goto .wait_loop
                end

                t1:32 = mem32[t0 + handover.HandoverControlMsg.op]
                ep_s = mem64[t0 + handover.HandoverControlMsg.epoch]
                if t1:32 == handover.HO_OP_PING then
                    a0 = handover.HO_OP_PONG
                    a1 := ep_s
                    a2 = mem64[t0 + handover.HandoverControlMsg.aux]
                    a3 = 0
                    invoke xhci_send_ho
                    goto .wait_loop
                end
                if t1:32 ~= handover.HO_OP_ACTIVATE then
                    goto .wait_loop
                end

                if hcnt_s >=u 1 then
                    addr @t0, g_ho_h
                    a0 = mem64[t0]
                    a1 = handover.HO_SVC_DRV_INP
                    addr_stack @a2, frame.pl
                    invoke drv.handover_read_blob
                    ep_s := r0

                    a0 = sc.SYS_HANDLE_CLOSE
                    addr @t0, g_ho_h
                    a1 = mem64[t0]
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5

                    if ep_s ~= err.OK then
                        a0 = handover.HO_OP_CHECKPOINT_FAIL
                        addr @t0, g_ho_msg
                        a1 = mem64[t0 + handover.HandoverControlMsg.epoch]
                        a2 := ep_s
                        a3 = 0
                        invoke xhci_send_ho
                        r0 := ep_s
                        goto .done
                    end
                    addr_stack @t0, frame.pl
                    a0 = mem64[t0 + drv.DriverHandoverPayload.epoch]
                    addr @t1, g_epoch
                    mem64[t1] = a0
                    a0 = mem64[t0 + drv.DriverHandoverPayload.requests_served]
                    addr @t1, g_reqs
                    mem64[t1] = a0
                    a0 = mem64[t0 + drv.DriverHandoverPayload.aux0]
                    addr @t1, g_noop_completions
                    mem64[t1] = a0
                else
                    addr @t1, g_epoch
                    mem64[t1] = ep_s
                end

                invoke xhci_hw_init
                if r0 ~= err.OK then
                    ep_s := r0
                    a0 = handover.HO_OP_CHECKPOINT_FAIL
                    addr @t0, g_epoch
                    a1 = mem64[t0]
                    a2 := ep_s
                    a3 = 0
                    invoke xhci_send_ho
                    r0 := ep_s
                    goto .done
                end

                invoke xhci_bind_active
                a0 = handover.HO_OP_READY
                addr @t0, g_epoch
                a1 = mem64[t0]
                a2 = 0
                a3 = 0
                invoke xhci_send_ho
                r0 = err.OK
            .done:
            end
            ret
        end

    align 4
    _start:
        do
            let mode_s @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, align 16
                mode_s := a0

                a0 = sc.SYS_PORT_CREATE
                movi @a1, drv.H_DRV_SELF_JOB
                a2 = 32
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .exit_err
                end
                addr @t0, g_port_h
                mem64[t0] = r0

                a0 = sc.SYS_PORT_CREATE
                movi @a1, drv.H_DRV_SELF_JOB
                a2 = 4
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .exit_err
                end
                addr @t0, g_sleep_port
                mem64[t0] = r0

                addr @t0, g_port_h
                a0 = mem64[t0]
                movi @a1, drv.H_DRV_HANDOVER
                a2 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                a3 = drv.DRV_KEY_HANDOVER
                a4 = 0
                invoke drv.port_bind_sig
                if r0 == err.OK then
                    addr @t0, g_has_ho
                    a0 = 1
                    mem64[t0] = a0
                end

                if mode_s == drv.DRV_ENTRY_STANDBY then
                    invoke xhci_wait_activate
                    if r0 ~= err.OK then
                        goto .exit_err
                    end
                else
                    invoke xhci_hw_init
                    if r0 ~= err.OK then
                        goto .exit_err
                    end
                    invoke xhci_bind_active
                end

            .main_loop:
                invoke xhci_handle_handover
                if r0 == 2 then
                    goto .exit_ok
                end
                if r0 == 1 then
                    goto .main_loop
                end

                invoke xhci_handle_client
                if r0 ~= 0 then
                    goto .main_loop
                end

                a0 = sc.SYS_PORT_WAIT
                addr @t0, g_port_h
                a1 = mem64[t0]
                addr @a2, g_ev
                a3 = 1
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, g_ev
                    a0 = mem64[t0 + ipc.PortEvent.user_key]
                    if a0 == drv.DRV_KEY_PCI_IRQ then
                        invoke xhci_drain_and_ack_irq
                    end
                end
                goto .main_loop

            .exit_ok:
                a0 = sc.SYS_PROC_EXIT
                a1 = 0
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                goto .done

            .exit_err:
                a0 = sc.SYS_PROC_EXIT
                a1 = 1
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            .done:
            end
            ret
        end

    emit drv.text
    emit handover.text
    emit crc.text
    emit usb_xhci.text
    emit usb_desc.text
    emit usb_hid.text
    emit usys.text
    emit mem.text
end
