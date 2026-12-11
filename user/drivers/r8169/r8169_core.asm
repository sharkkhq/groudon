// user/drivers/r8169/r8169_core.asm — Shared Dual-Arch Realtek RTL8111/8168/8125/8126 C+ Hardware Engine
// Covers RTL8168 legacy (PHYAR), RTL8168g/h (GPHY_OCP), RTL8125/B/D (2.5GbE), and RTL8126A (5GbE).
// Dependencies: l0/errors.asm, std/mem.asm, std/hash/crc32.asm.
// Emits 0 bytes on import; zero hidden mutable globals; 100% PIC, --no-simd, --contracts proven.
// Callers emitting `r8169_core.text` must also emit `crc32.rodata`, `crc32.text`, and `mem.text`.

module_version 1, 0, 0

import "l0/errors.asm" as err
import "std/mem.asm" as mem
import "std/hash/crc32.asm" as crc32

if_arch x86
    bits 64
end

// ============================================================================
// Supported Realtek PCI IDs (Vendor 0x10EC)
// ============================================================================

PCI_VENDOR_REALTEK      = 0x10ec

// 100M / 1GbE RTL8111/8168/8169 family
PCI_DEV_RTL8168         = 0x8168
PCI_DEV_RTL8161         = 0x8161
PCI_DEV_RTL8162         = 0x8162
PCI_DEV_RTL8169         = 0x8169
PCI_DEV_RTL8167         = 0x8167
PCI_DEV_RTL8136         = 0x8136
PCI_DEV_RTL2600         = 0x2600

// 2.5GbE RTL8125/8125B/8125D / Killer E3000
PCI_DEV_RTL8125         = 0x8125
PCI_DEV_KILLER_E3000    = 0x3000

// 5GbE RTL8126A / Killer E5000
PCI_DEV_RTL8126         = 0x8126
PCI_DEV_KILLER_E5000    = 0x5000

// ============================================================================
// Hardware Generation Classification (from TxConfig XID)
// ============================================================================

RTL_GEN_UNKNOWN         = 0
RTL_GEN_8168_LEGACY     = 1                     // XID < 0x4C0: PHYAR 0x60, 16-bit IMR/ISR, TPPoll 0x38
RTL_GEN_8168_OCP        = 2                     // 0x4C0 <= XID < 0x600: GPHY_OCP 0xB8, 16-bit IMR/ISR, TPPoll 0x38
RTL_GEN_8125            = 3                     // XID 0x609/0x641/0x688: GPHY_OCP, 32-bit IMR0/ISR0, TPPoll 0x90, 2.5G
RTL_GEN_8126            = 4                     // XID 0x649/0x64A: GPHY_OCP, 32-bit IMR0/ISR0, TPPoll 0x90, 5G

XID_MASK                = 0x0fcf
XID_SHIFT               = 20
XID_OCP_MIN             = 0x04c0
XID_8125_MIN            = 0x0600
XID_8125A               = 0x0609
XID_8125B               = 0x0641
XID_8125D               = 0x0688
XID_8126A_1             = 0x0649
XID_8126A_2             = 0x064a

// ============================================================================
// Realtek MMIO Register Offsets & Bitfields
// ============================================================================

REG_MAC0                = 0x0000                // u32 MAC bytes 0..3
REG_MAC4                = 0x0004                // u16 MAC bytes 4..5
REG_MAR0                = 0x0008                // u32 Multicast filter word 0
REG_MAR4                = 0x000c                // u32 Multicast filter word 1
REG_TNPDS_LO            = 0x0020                // u32 TX Normal Priority Desc Start Addr lo (256B aligned)
REG_TNPDS_HI            = 0x0024                // u32 TX Normal Priority Desc Start Addr hi
REG_CHIP_CMD            = 0x0037                // u8  Command register
REG_TPPOLL              = 0x0038                // u8  RTL8168 TX Priority Polling
REG_IMR0_8125           = 0x0038                // u32 RTL8125/8126 Interrupt Mask 0
REG_IMR_8168            = 0x003c                // u16 RTL8168 Interrupt Mask
REG_ISR0_8125           = 0x003c                // u32 RTL8125/8126 Interrupt Status 0 (W1C)
REG_ISR_8168            = 0x003e                // u16 RTL8168 Interrupt Status (W1C)
REG_TX_CONFIG           = 0x0040                // u32 TX Config + hardware XID
REG_RX_CONFIG           = 0x0044                // u32 RX Config
REG_CFG9346             = 0x0050                // u8  93C46 Command / Config Lock
REG_PHYAR               = 0x0060                // u32 Legacy PHY Access Register
REG_PHY_STATUS          = 0x006c                // u8 (8168) / u32 (8125/8126) PHY link & speed
REG_TPPOLL_8125         = 0x0090                // u16 RTL8125/8126 TX Polling
REG_GPHY_OCP            = 0x00b8                // u32 GPHY OCP Access Register (8168g/h, 8125, 8126)
REG_RX_MAX_SIZE         = 0x00da                // u16 Max RX Packet Size
REG_CPLUS_CMD           = 0x00e0                // u16 C+ Command Register
REG_INTR_MITIGATE       = 0x00e2                // u16 Interrupt Mitigation
REG_RDSAR_LO            = 0x00e4                // u32 RX Desc Start Addr lo (256B aligned)
REG_RDSAR_HI            = 0x00e8                // u32 RX Desc Start Addr hi
REG_MAX_TX_PKT_SIZE     = 0x00ec                // u8  Max TX Packet Size (128B units)

// ChipCmd bits
CMD_TX_ENABLE           = 1 << 2                // 0x04
CMD_RX_ENABLE           = 1 << 3                // 0x08
CMD_RESET               = 1 << 4                // 0x10

// TPPoll bits
TPPOLL_NPQ_8168         = 0x40
TPPOLL_NPQ_8125         = 0x0001

// Cfg9346 lock/unlock
CFG9346_LOCK            = 0x00
CFG9346_UNLOCK          = 0xc0

// TxConfig & RxConfig init masks
TX_IFG_NORMAL           = 0x03000000            // 96-bit standard IEEE 802.3 IFG
TX_MXDMA_UNLIMITED      = 0x00000700            // Unlimited DMA burst
TX_CONFIG_INIT          = TX_IFG_NORMAL | TX_MXDMA_UNLIMITED

RX_APM                  = 1 << 1                // Accept Physical Match
RX_AM                   = 1 << 2                // Accept Multicast
RX_AB                   = 1 << 3                // Accept Broadcast
RX_MXDMA_UNLIMITED      = 0x00000700            // Unlimited DMA burst
RX_FIFO_NONE            = 0x0000e000            // Store-and-forward (no FIFO threshold)
RX_CONFIG_INIT          = RX_APM | RX_AM | RX_AB | RX_MXDMA_UNLIMITED | RX_FIFO_NONE

// CPlusCmd, MaxTxPacketSize, IntrMitigate
CPLUS_RX_CHKSUM         = 1 << 5                // 0x0020
MAX_TX_PKT_8168         = 0x3b
MAX_TX_PKT_8125         = 0x3f
INTR_MITIGATE_8168      = 0x5151
INTR_MITIGATE_8125      = 0x0000

// Interrupt bits (IMR/ISR)
IRQ_RX_OK               = 1 << 0
IRQ_RX_ERR              = 1 << 1
IRQ_TX_OK               = 1 << 2
IRQ_TX_ERR              = 1 << 3
IRQ_RX_DU               = 1 << 4
IRQ_LINK_CHG            = 1 << 5
IRQ_RX_FOVW             = 1 << 6
IRQ_MASK_DEFAULT        = IRQ_RX_OK | IRQ_RX_ERR | IRQ_TX_OK | IRQ_TX_ERR | IRQ_RX_DU | IRQ_LINK_CHG | IRQ_RX_FOVW

// PHY access & standard MII registers
PHYAR_WRITE_FLAG        = 0x80000000
GPHY_OCP_WRITE_FLAG     = 0x80000000
GPHY_OCP_MII_BASE       = 0xa400
GPHY_OCP_AN_10G_CTRL    = 0xa5d4                // RTL8125/8126 2.5G/5G autoneg advertise
GPHY_ADV_2500M          = 1 << 7                // 0x0080
GPHY_ADV_5000M          = 1 << 8                // 0x0100

MII_REG_BMCR            = 0
MII_REG_BMSR            = 1
MII_REG_ADVERTISE       = 4
MII_REG_CTRL1000        = 9

BMCR_ANRESTART          = 1 << 9                // 0x0200
BMCR_PDOWN              = 1 << 11               // 0x0800
BMCR_ANENABLE           = 1 << 12               // 0x1000
ADVERTISE_10_100_FULL   = 0x01e1                // 10/100 half+full + CSMA
CTRL1000_ADV_FULL       = 0x0200                // 1000BASE-T full duplex

// PHYstatus bits (0x6C)
PHY_ST_FULL_DUP         = 1 << 0
PHY_ST_LINK_UP          = 1 << 1
PHY_ST_10M              = 1 << 2
PHY_ST_100M             = 1 << 3
PHY_ST_1000M            = 1 << 4
PHY_ST_2500M            = 1 << 10               // RTL8125/8126
PHY_ST_5000M            = 1 << 12               // RTL8126A

// ============================================================================
// C+ Descriptor Engine Constants & Wire Structs
// ============================================================================

RTL_NRX                 = 64
RTL_NTX                 = 64
RTL_RING_MASK           = 63
RTL_RING_BYTES          = 1024                  // 64 * 16 bytes (256B aligned)
RTL_RING_ALIGN_MASK     = 0xff                  // Hardware requires 256-byte aligned RDSAR/TNPDS
RTL_BUF_SIZE            = 2048
RTL_BUF_PAGES           = 32                    // 32 * 4 KiB = 128 KiB = 64 * 2 KiB slots
RTL_BUF_POOL_BYTES      = 131072
RTL_MIN_FRAME           = 14
RTL_MAX_FRAME           = 1518
RTL_FCS_BYTES           = 4
RTL_MIN_RAW_RX_BYTES    = 18                    // 14B Ethernet header + 4B FCS

DESC_OWN                = 1 << 31               // 0x80000000
DESC_EOR                = 1 << 30               // 0x40000000 (End Of Ring on index 63)
DESC_FS                 = 1 << 29               // 0x20000000 (First Segment)
DESC_LS                 = 1 << 28               // 0x10000000 (Last Segment)
DESC_FS_LS              = DESC_FS | DESC_LS
DESC_RX_RES             = 1 << 21               // 0x00200000 (Receive Error Summary)
DESC_RX_PROTO_SHIFT     = 17                    // bits 18:17: 0=non-IP, 1=TCP/IP, 2=UDP/IP, 3=IP
DESC_RX_IPF             = 1 << 16               // IPv4 checksum failure
DESC_RX_UDPF            = 1 << 15               // UDP checksum failure
DESC_RX_TCPF            = 1 << 14               // TCP checksum failure
DESC_RX_LEN_MASK        = 0x3fff

// TX C+ v2 checksum offload flags (written to RtlDesc.opts2)
TX_V2_IPCS              = 1 << 29
TX_V2_UDPCS             = 1 << 30
TX_V2_TCPCS             = 1 << 31

// RX checksum inspection summary (stored in RtlState.last_rx_csum)
RX_CSUM_NONE            = 0
RX_CSUM_GOOD            = 1
RX_CSUM_BAD_IP          = 2
RX_CSUM_BAD_L4          = 3

// DMA sync buffer selectors & directions (matching l0/dev_types.asm)
RTL_DMA_RX_RING         = 0
RTL_DMA_TX_RING         = 1
RTL_DMA_RX_BUF          = 2
RTL_DMA_TX_BUF          = 3
RTL_SYNC_FOR_DEV        = 1
RTL_SYNC_FOR_CPU        = 2

// Timing constants
RTL_SLEEP_STEP_NS       = 1000000               // 1 ms sleep quantum
RTL_TX_TIMEOUT_NS       = 1000000000            // 1 s TX completion timeout
RTL_RESET_POLLS         = 100
RTL_PHY_POLLS           = 2000

// ---- 16-Byte Realtek C+ Descriptor ----
struct RtlDesc, layout=c
    opts1:  u32                                 // +0x00 OWN | EOR | FS | LS | flags | length
    opts2:  u32                                 // +0x04 VLAN / checksum offload
    addr:   u64                                 // +0x08 64-bit DMA buffer address
end
assert RtlDesc.SIZE == 16

// ---- Platform I/O & DMA Callback Vtable (80 bytes) ----
struct RtlOps, layout=c
    read8:      u64                             // +0x00 (io_ctx, reg_off) -> u8
    read16:     u64                             // +0x08 (io_ctx, reg_off) -> u16
    read32:     u64                             // +0x10 (io_ctx, reg_off) -> u32
    write8:     u64                             // +0x18 (io_ctx, reg_off, val8)
    write16:    u64                             // +0x20 (io_ctx, reg_off, val16)
    write32:    u64                             // +0x28 (io_ctx, reg_off, val32)
    sleep_ns:   u64                             // +0x30 (io_ctx, delta_ns)
    clock_ns:   u64                             // +0x38 (io_ctx) -> u64 monotonic ns
    dma_sync:   u64                             // +0x40 (io_ctx, buf_kind, off, len, dir)
    barrier:    u64                             // +0x48 (io_ctx)
end
assert RtlOps.SIZE == 80

// ---- Caller-Owned Realtek Controller State (152 bytes) ----
struct RtlState, layout=c
    ops:             u64                        // +0x00 const RtlOps*
    io_ctx:          u64                        // +0x08 opaque context passed to all callbacks
    rx_ring_va:      u64                        // +0x10 VA of 64 * 16B RX descriptors
    rx_ring_iova:    u64                        // +0x18 256B-aligned IOVA of RX descriptors
    tx_ring_va:      u64                        // +0x20 VA of 64 * 16B TX descriptors
    tx_ring_iova:    u64                        // +0x28 256B-aligned IOVA of TX descriptors
    rx_buf_va:       u64                        // +0x30 VA of 64 * 2048B RX packet buffers
    tx_buf_va:       u64                        // +0x38 VA of 64 * 2048B TX packet buffers
    rx_buf_iova_ptr: u64                        // +0x40 const u64[64]* per-slot RX IOVAs
    tx_buf_iova_ptr: u64                        // +0x48 const u64[64]* per-slot TX IOVAs
    xid:             u32                        // +0x50 (TxConfig >> 20) & 0xFCF
    gen:             u32                        // +0x54 RTL_GEN_*
    rx_cur:          u32                        // +0x58 next RX descriptor index (0..63)
    tx_cur:          u32                        // +0x5C next TX descriptor index (0..63)
    mac:             u8[8]                      // +0x60 6-byte hardware MAC + 2B zero pad
    last_rx_csum:    u32                        // +0x68 RX_CSUM_* of most recent valid RX frame
    last_rx_opts1:   u32                        // +0x6C raw opts1 of most recent valid RX frame
    rx_packets:      u64                        // +0x70 valid RX frames delivered
    tx_packets:      u64                        // +0x78 completed TX frames
    rx_errors:       u64                        // +0x80 dropped & recycled RX error frames
    rx_csum_good:    u64                        // +0x88 RX frames with good HW IP/L4 checksum
    rx_csum_errors:  u64                        // +0x90 RX frames with HW IP/L4 checksum error
end
assert RtlState.SIZE == 152

// ============================================================================
// Typed Callback Contracts & Public Engine Contracts
// ============================================================================

contract cb_read
    callback
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract cb_write
    callback
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract cb_sleep
    callback
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 192
    stack_net 0
end

contract cb_clock
    callback
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract cb_dma_sync
    callback
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract cb_barrier
    callback
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 64
    stack_net 0
end

contract _op_rd8
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 160
    stack_net 0
end

contract _op_rd16
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 160
    stack_net 0
end

contract _op_rd32
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 160
    stack_net 0
end

contract _op_wr8
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 160
    stack_net 0
end

contract _op_wr16
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 160
    stack_net 0
end

contract _op_wr32
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 160
    stack_net 0
end

contract _op_sleep
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 224
    stack_net 0
end

contract _op_clock
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 160
    stack_net 0
end

contract _op_dma_sync
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 160
    stack_net 0
end

contract _op_barrier
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 96
    stack_net 0
end

contract is_supported_device
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 0
    stack_net 0
end

contract classify_xid
    inputs    abi.arg0
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, flags
    stack_max 0
    stack_net 0
end

contract mcast_hash_bit
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 64
    stack_net 0
end

contract set_multicast
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 320
    stack_net 0
end

contract phy_ocp_read
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract phy_ocp_write
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract phy_read
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, flags
    stack_max 320
    stack_net 0
end

contract phy_write
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 320
    stack_net 0
end

contract mask_irqs
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract ack_irqs
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract read_link_speed
    inputs    abi.arg0
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract init_device
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 576
    stack_net 0
end

contract tx_frame
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 512
    stack_net 0
end

contract rx_poll
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, flags
    stack_max 448
    stack_net 0
end

contract quiesce_device
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 384
    stack_net 0
end

// ============================================================================
// Portable Dual-Arch Core Implementation (region text)
// ============================================================================

region text, align=16

    // ---- Internal Vtable Dispatch Helpers ----
    // All receive state* in arg0, transform arg0 -> state.io_ctx, and call ops.*

    align 4
    _op_rd8:
        do
            let st @ abi.arg0, ops @ abi.t0, fn_p @ abi.t1
            frame save abi.lr, align 16
                ops = mem64[st + RtlState.ops]
                fn_p = mem64[ops + RtlOps.read8]
                st = mem64[st + RtlState.io_ctx]
                if_arch x86_64
                    call r11                    // advise:contract cb_read
                elseif_arch aarch64
                    blr x10                     // advise:contract cb_read
                end
            end
            ret
        end

    align 4
    _op_rd16:
        do
            let st @ abi.arg0, ops @ abi.t0, fn_p @ abi.t1
            frame save abi.lr, align 16
                ops = mem64[st + RtlState.ops]
                fn_p = mem64[ops + RtlOps.read16]
                st = mem64[st + RtlState.io_ctx]
                if_arch x86_64
                    call r11                    // advise:contract cb_read
                elseif_arch aarch64
                    blr x10                     // advise:contract cb_read
                end
            end
            ret
        end

    align 4
    _op_rd32:
        do
            let st @ abi.arg0, ops @ abi.t0, fn_p @ abi.t1
            frame save abi.lr, align 16
                ops = mem64[st + RtlState.ops]
                fn_p = mem64[ops + RtlOps.read32]
                st = mem64[st + RtlState.io_ctx]
                if_arch x86_64
                    call r11                    // advise:contract cb_read
                elseif_arch aarch64
                    blr x10                     // advise:contract cb_read
                end
            end
            ret
        end

    align 4
    _op_wr8:
        do
            let st @ abi.arg0, ops @ abi.t0, fn_p @ abi.t1
            frame save abi.lr, align 16
                ops = mem64[st + RtlState.ops]
                fn_p = mem64[ops + RtlOps.write8]
                st = mem64[st + RtlState.io_ctx]
                if_arch x86_64
                    call r11                    // advise:contract cb_write
                elseif_arch aarch64
                    blr x10                     // advise:contract cb_write
                end
            end
            ret
        end

    align 4
    _op_wr16:
        do
            let st @ abi.arg0, ops @ abi.t0, fn_p @ abi.t1
            frame save abi.lr, align 16
                ops = mem64[st + RtlState.ops]
                fn_p = mem64[ops + RtlOps.write16]
                st = mem64[st + RtlState.io_ctx]
                if_arch x86_64
                    call r11                    // advise:contract cb_write
                elseif_arch aarch64
                    blr x10                     // advise:contract cb_write
                end
            end
            ret
        end

    align 4
    _op_wr32:
        do
            let st @ abi.arg0, ops @ abi.t0, fn_p @ abi.t1
            frame save abi.lr, align 16
                ops = mem64[st + RtlState.ops]
                fn_p = mem64[ops + RtlOps.write32]
                st = mem64[st + RtlState.io_ctx]
                if_arch x86_64
                    call r11                    // advise:contract cb_write
                elseif_arch aarch64
                    blr x10                     // advise:contract cb_write
                end
            end
            ret
        end

    align 4
    _op_sleep:
        do
            let st @ abi.arg0, ops @ abi.t0, fn_p @ abi.t1
            frame save abi.lr, align 16
                ops = mem64[st + RtlState.ops]
                fn_p = mem64[ops + RtlOps.sleep_ns]
                if fn_p ~= 0 then
                    st = mem64[st + RtlState.io_ctx]
                    if_arch x86_64
                        call r11                // advise:contract cb_sleep
                    elseif_arch aarch64
                        blr x10                 // advise:contract cb_sleep
                    end
                end
            end
            ret
        end

    align 4
    _op_clock:
        do
            let st @ abi.arg0, ops @ abi.t0, fn_p @ abi.t1, r0 @ abi.ret0
            frame save abi.lr, align 16
                ops = mem64[st + RtlState.ops]
                fn_p = mem64[ops + RtlOps.clock_ns]
                if fn_p ~= 0 then
                    st = mem64[st + RtlState.io_ctx]
                    if_arch x86_64
                        call r11                // advise:contract cb_clock
                    elseif_arch aarch64
                        blr x10                 // advise:contract cb_clock
                    end
                else
                    r0 = 0
                end
            end
            ret
        end

    align 4
    _op_dma_sync:
        do
            let st @ abi.arg0, ops @ abi.t0, fn_p @ abi.t1
            frame save abi.lr, align 16
                ops = mem64[st + RtlState.ops]
                fn_p = mem64[ops + RtlOps.dma_sync]
                if fn_p ~= 0 then
                    st = mem64[st + RtlState.io_ctx]
                    if_arch x86_64
                        call r11                // advise:contract cb_dma_sync
                    elseif_arch aarch64
                        blr x10                 // advise:contract cb_dma_sync
                    end
                end
            end
            ret
        end

    align 4
    _op_barrier:
        do
            let st @ abi.arg0, ops @ abi.t0, fn_p @ abi.t1
            frame save abi.lr, align 16
                ops = mem64[st + RtlState.ops]
                fn_p = mem64[ops + RtlOps.barrier]
                if fn_p ~= 0 then
                    st = mem64[st + RtlState.io_ctx]
                    if_arch x86_64
                        call r11                // advise:contract cb_barrier
                    elseif_arch aarch64
                        blr x10                 // advise:contract cb_barrier
                    end
                end
            end
            ret
        end

    // ---- 1. is_supported_device(arg0=vendor_id, arg1=device_id) -> ret0=1 if supported else 0 ----
    align 4
    is_supported_device:
        do
            let ven @ abi.arg0, dev @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0
            ven &= 0xffff
            dev &= 0xffff
            movi @t0, PCI_VENDOR_REALTEK
            if ven ~= t0 then
                r0 = 0
                ret
            end
            // 100M / 1GbE RTL8111/8168/8169
            movi @t0, PCI_DEV_RTL8168
            if dev == t0 then
                r0 = 1
                ret
            end
            movi @t0, PCI_DEV_RTL8161
            if dev == t0 then
                r0 = 1
                ret
            end
            movi @t0, PCI_DEV_RTL8162
            if dev == t0 then
                r0 = 1
                ret
            end
            movi @t0, PCI_DEV_RTL8169
            if dev == t0 then
                r0 = 1
                ret
            end
            movi @t0, PCI_DEV_RTL8167
            if dev == t0 then
                r0 = 1
                ret
            end
            movi @t0, PCI_DEV_RTL8136
            if dev == t0 then
                r0 = 1
                ret
            end
            movi @t0, PCI_DEV_RTL2600
            if dev == t0 then
                r0 = 1
                ret
            end
            // 2.5GbE RTL8125/8125B/8125D / Killer E3000
            movi @t0, PCI_DEV_RTL8125
            if dev == t0 then
                r0 = 1
                ret
            end
            movi @t0, PCI_DEV_KILLER_E3000
            if dev == t0 then
                r0 = 1
                ret
            end
            // 5GbE RTL8126A / Killer E5000
            movi @t0, PCI_DEV_RTL8126
            if dev == t0 then
                r0 = 1
                ret
            end
            movi @t0, PCI_DEV_KILLER_E5000
            if dev == t0 then
                r0 = 1
                ret
            end
            r0 = 0
            ret
        end

    // ---- 2. classify_xid(arg0=tx_config_u32) -> (ret0=gen, ret1=xid) ----
    // Extracts xid = (tx_config >> 20) & 0xFCF and classifies chip generation.
    align 4
    classify_xid:
        do
            let txcfg @ abi.arg0, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            movi @t0, 0xffffffff
            txcfg &= t0
            if txcfg == t0 then
                r0 = RTL_GEN_UNKNOWN
                r1 = 0
                ret
            end
            r1 := txcfg
            r1 >>= XID_SHIFT
            movi @t0, XID_MASK
            r1 &= t0

            movi @t0, XID_8126A_1
            if r1 == t0 then
                r0 = RTL_GEN_8126
                ret
            end
            movi @t0, XID_8126A_2
            if r1 == t0 then
                r0 = RTL_GEN_8126
                ret
            end
            movi @t0, XID_8125_MIN
            if r1 >=u t0 then
                r0 = RTL_GEN_8125
                ret
            end
            movi @t0, XID_OCP_MIN
            if r1 >=u t0 then
                r0 = RTL_GEN_8168_OCP
                ret
            end
            r0 = RTL_GEN_8168_LEGACY
            ret
        end

    // ---- 3. mcast_hash_bit(arg0=mac_ptr) -> ret0=bit_idx (0..63) ----
    // Computes IEEE 802.3 Ethernet CRC32 6-bit multicast hash using std/hash/crc32.asm.
    // Because std/hash/crc32 computes reflected CRC32 (poly 0xEDB88320, final ~crc),
    // the non-reflected wire LFSR top 6 bits equal bitrev6((~crc32_hash) & 0x3F).
    align 4
    mcast_hash_bit:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                a1 = 6
                invoke crc32.hash
                r0:32 = ~r0:32
                t0 := r0
                t0 &= 0x3f                      // low 6 bits of un-inverted reflected LFSR
                // Reverse 6 bits: bit i -> bit (5 - i)
                r0 = 0
                a1 = 6
                while a1 ~= 0 do
                    r0 <<= 1
                    t1 := t0
                    t1 &= 1
                    r0 |= t1
                    t0 >>= 1
                    a1 -= 1
                end
            end
            ret
        end

    // ---- 4. set_multicast(arg0=state*, arg1=mac_list_ptr, arg2=count) ----
    // Builds 64-bit multicast hash mask and writes MAR0/MAR4 with Realtek PCIe byte-swap.
    // Pass count=0 for empty filter, count=0xFFFFFFFF for all-multicast.
    align 4
    set_multicast:
        do
            let st_s @ abi.s0, list_s @ abi.s1, cnt_s @ abi.s2, lo_s @ abi.s3, hi_s @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                st_s := a0
                list_s := a1
                cnt_s := a2
                lo_s = 0
                hi_s = 0

                movi @t0, 0xffffffff
                if cnt_s == t0 then
                    lo_s := t0
                    hi_s := t0
                elseif list_s ~= 0 then
                    while cnt_s ~= 0 do
                        a0 := list_s
                        invoke mcast_hash_bit
                        if r0 <u 32 then
                            t0 = 1
                            while r0 ~= 0 do
                                t0 <<= 1
                                r0 -= 1
                            end
                            lo_s |= t0
                        else
                            r0 -= 32
                            t0 = 1
                            while r0 ~= 0 do
                                t0 <<= 1
                                r0 -= 1
                            end
                            hi_s |= t0
                        end
                        list_s += 6
                        cnt_s -= 1
                    end
                end

                // Realtek PCIe NICs expect MAR0 = bswap32(hi32), MAR4 = bswap32(lo32)
                // Byte-swap hi_s -> a2
                a2 = 0
                t0 := hi_s
                t0 &= 0xff
                t0 <<= 24
                a2 |= t0
                t0 := hi_s
                t0 >>= 8
                t0 &= 0xff
                t0 <<= 16
                a2 |= t0
                t0 := hi_s
                t0 >>= 16
                t0 &= 0xff
                t0 <<= 8
                a2 |= t0
                t0 := hi_s
                t0 >>= 24
                t0 &= 0xff
                a2 |= t0

                a0 := st_s
                a1 = REG_MAR0
                invoke _op_wr32

                // Byte-swap lo_s -> a2
                a2 = 0
                t0 := lo_s
                t0 &= 0xff
                t0 <<= 24
                a2 |= t0
                t0 := lo_s
                t0 >>= 8
                t0 &= 0xff
                t0 <<= 16
                a2 |= t0
                t0 := lo_s
                t0 >>= 16
                t0 &= 0xff
                t0 <<= 8
                a2 |= t0
                t0 := lo_s
                t0 >>= 24
                t0 &= 0xff
                a2 |= t0

                a0 := st_s
                a1 = REG_MAR4
                invoke _op_wr32
            end
            ret
        end

    // ---- 5. phy_ocp_read(arg0=state*, arg1=ocp_addr) -> (ret0=val16, ret1=err) ----
    // GPHY_OCP (0xB8) read: write (ocp_addr & 0xFFFE) << 15, poll bit 31 set.
    align 4
    phy_ocp_read:
        do
            let st_s @ abi.s0, polls @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, align 16
                st_s := a0
                a2 := a1
                movi @t0, 0xfffe
                a2 &= t0
                a2 <<= 15
                a0 := st_s
                a1 = REG_GPHY_OCP
                invoke _op_wr32

                movi @polls, RTL_PHY_POLLS
                while polls ~= 0 do
                    a0 := st_s
                    a1 = REG_GPHY_OCP
                    invoke _op_rd32
                    movi @t0, GPHY_OCP_WRITE_FLAG
                    t0 &= r0
                    if t0 ~= 0 then
                        r0 &= 0xffff
                        r1 = err.OK
                        goto .done
                    end
                    polls -= 1
                end
                r0 = 0
                r1 = err.ERR_TIMED_OUT
            .done:
            end
            ret
        end

    // ---- 6. phy_ocp_write(arg0=state*, arg1=ocp_addr, arg2=val16) -> ret0=err ----
    // GPHY_OCP (0xB8) write: write 0x80000000 | ((ocp_addr & 0xFFFE) << 15) | val16, poll bit 31 clear.
    align 4
    phy_ocp_write:
        do
            let st_s @ abi.s0, polls @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, align 16
                st_s := a0
                t1 := a1
                movi @t0, 0xfffe
                t1 &= t0
                t1 <<= 15
                a2 &= 0xffff
                a2 |= t1
                movi @t0, GPHY_OCP_WRITE_FLAG
                a2 |= t0
                a0 := st_s
                a1 = REG_GPHY_OCP
                invoke _op_wr32

                movi @polls, RTL_PHY_POLLS
                while polls ~= 0 do
                    a0 := st_s
                    a1 = REG_GPHY_OCP
                    invoke _op_rd32
                    movi @t0, GPHY_OCP_WRITE_FLAG
                    t0 &= r0
                    if t0 == 0 then
                        r0 = err.OK
                        goto .done
                    end
                    polls -= 1
                end
                r0 = err.ERR_TIMED_OUT
            .done:
            end
            ret
        end

    // ---- 7. phy_read(arg0=state*, arg1=mii_reg) -> (ret0=val16, ret1=err) ----
    // Dispatches PHYAR (0x60) for RTL8168 legacy vs GPHY_OCP (0xB8, 0xA400 + 2*reg) for OCP/8125/8126.
    align 4
    phy_read:
        do
            let st_s @ abi.s0, polls @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, align 16
                st_s := a0
                t0:32 = mem32[st_s + RtlState.gen]
                if t0:32 ~= RTL_GEN_8168_LEGACY then
                    a1 &= 0x1f
                    a1 <<= 1
                    movi @t0, GPHY_OCP_MII_BASE
                    a1 += t0
                    a0 := st_s
                    invoke phy_ocp_read
                    goto .done
                end

                // Legacy PHYAR (0x60): write (reg << 16), poll bit 31 set
                a2 := a1
                a2 &= 0x1f
                a2 <<= 16
                a0 := st_s
                a1 = REG_PHYAR
                invoke _op_wr32

                movi @polls, RTL_PHY_POLLS
                while polls ~= 0 do
                    a0 := st_s
                    a1 = REG_PHYAR
                    invoke _op_rd32
                    movi @t0, PHYAR_WRITE_FLAG
                    t0 &= r0
                    if t0 ~= 0 then
                        r0 &= 0xffff
                        r1 = err.OK
                        goto .done
                    end
                    polls -= 1
                end
                r0 = 0
                r1 = err.ERR_TIMED_OUT
            .done:
            end
            ret
        end

    // ---- 8. phy_write(arg0=state*, arg1=mii_reg, arg2=val16) -> ret0=err ----
    // Dispatches PHYAR (0x60) for RTL8168 legacy vs GPHY_OCP (0xB8, 0xA400 + 2*reg) for OCP/8125/8126.
    align 4
    phy_write:
        do
            let st_s @ abi.s0, polls @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, align 16
                st_s := a0
                t0:32 = mem32[st_s + RtlState.gen]
                if t0:32 ~= RTL_GEN_8168_LEGACY then
                    a1 &= 0x1f
                    a1 <<= 1
                    movi @t0, GPHY_OCP_MII_BASE
                    a1 += t0
                    a0 := st_s
                    invoke phy_ocp_write
                    goto .done
                end

                // Legacy PHYAR (0x60): write 0x80000000 | (reg << 16) | val16, poll bit 31 clear
                t1 := a1
                t1 &= 0x1f
                t1 <<= 16
                a2 &= 0xffff
                a2 |= t1
                movi @t0, PHYAR_WRITE_FLAG
                a2 |= t0
                a0 := st_s
                a1 = REG_PHYAR
                invoke _op_wr32

                movi @polls, RTL_PHY_POLLS
                while polls ~= 0 do
                    a0 := st_s
                    a1 = REG_PHYAR
                    invoke _op_rd32
                    movi @t0, PHYAR_WRITE_FLAG
                    t0 &= r0
                    if t0 == 0 then
                        r0 = err.OK
                        goto .done
                    end
                    polls -= 1
                end
                r0 = err.ERR_TIMED_OUT
            .done:
            end
            ret
        end

    // ---- 9. mask_irqs(arg0=state*) ----
    // Masks hardware interrupts cleanly for both 16-bit (8168) and 32-bit (8125/8126) IMR layouts.
    align 4
    mask_irqs:
        do
            let st_s @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0
            frame save abi.lr, abi.s0, align 16
                st_s := a0
                t0:32 = mem32[st_s + RtlState.gen]
                if t0:32 >=u RTL_GEN_8125 then
                    a0 := st_s
                    a1 = REG_IMR0_8125
                    a2 = 0
                    invoke _op_wr32
                elseif t0:32 ~= RTL_GEN_UNKNOWN then
                    a0 := st_s
                    a1 = REG_IMR_8168
                    a2 = 0
                    invoke _op_wr16
                else
                    // Before generation known, zero both safely
                    a0 := st_s
                    a1 = REG_IMR_8168
                    a2 = 0
                    invoke _op_wr16
                    a0 := st_s
                    a1 = REG_IMR0_8125
                    a2 = 0
                    invoke _op_wr32
                end
            end
            ret
        end

    // ---- 10. ack_irqs(arg0=state*) -> ret0=isr_status ----
    // Reads & clears ISR (16-bit 0x3E on 8168; 32-bit 0x3C on 8125/8126).
    align 4
    ack_irqs:
        do
            let st_s @ abi.s0, isr_s @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, align 16
                st_s := a0
                t0:32 = mem32[st_s + RtlState.gen]
                if t0:32 >=u RTL_GEN_8125 then
                    a0 := st_s
                    a1 = REG_ISR0_8125
                    invoke _op_rd32
                    isr_s := r0
                    if isr_s ~= 0 then
                        a0 := st_s
                        a1 = REG_ISR0_8125
                        a2 := isr_s
                        invoke _op_wr32
                    end
                else
                    a0 := st_s
                    a1 = REG_ISR_8168
                    invoke _op_rd16
                    isr_s := r0
                    isr_s &= 0xffff
                    if isr_s ~= 0 then
                        a0 := st_s
                        a1 = REG_ISR_8168
                        a2 := isr_s
                        invoke _op_wr16
                    end
                end
                r0 := isr_s
            end
            ret
        end

    // ---- 11. read_link_speed(arg0=state*) -> (ret0=link_up(0/1), ret1=speed_mbps) ----
    // Reads PHYstatus (0x6C) and decodes link state and 10/100/1000/2500/5000 Mbps speed.
    align 4
    read_link_speed:
        do
            let st_s @ abi.s0, raw_s @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, align 16
                st_s := a0
                t0:32 = mem32[st_s + RtlState.gen]
                if t0:32 >=u RTL_GEN_8125 then
                    a0 := st_s
                    a1 = REG_PHY_STATUS
                    invoke _op_rd32
                    raw_s := r0
                else
                    a0 := st_s
                    a1 = REG_PHY_STATUS
                    invoke _op_rd8
                    raw_s := r0
                    raw_s &= 0xff
                end

                t0 := raw_s
                t0 &= PHY_ST_LINK_UP
                if t0 == 0 then
                    r0 = 0
                    r1 = 0
                    goto .done
                end

                r0 = 1
                movi @t0, PHY_ST_5000M
                t0 &= raw_s
                if t0 ~= 0 then
                    movi @r1, 5000
                    goto .done
                end
                movi @t0, PHY_ST_2500M
                t0 &= raw_s
                if t0 ~= 0 then
                    movi @r1, 2500
                    goto .done
                end
                t0 := raw_s
                t0 &= PHY_ST_1000M
                if t0 ~= 0 then
                    movi @r1, 1000
                    goto .done
                end
                t0 := raw_s
                t0 &= PHY_ST_100M
                if t0 ~= 0 then
                    r1 = 100
                    goto .done
                end
                t0 := raw_s
                t0 &= PHY_ST_10M
                if t0 ~= 0 then
                    r1 = 10
                    goto .done
                end
                r1 = 0
            .done:
            end
            ret
        end

    // ---- 12. init_device(arg0=state*) -> ret0=err ----
    // Full real-silicon initialization for RTL8168 legacy/OCP, RTL8125/B/D, and RTL8126A.
    align 4
    init_device:
        do
            let st_s @ abi.s0, i_s @ abi.s1, gen_s @ abi.s2, rva_s @ abi.s3, iova_p @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                st_s := a0
                if st_s == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                // 0. Validate caller-provided ring pointers and strict 256-byte hardware alignment
                t0 = mem64[st_s + RtlState.ops]
                if t0 == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                t0 = mem64[st_s + RtlState.rx_ring_va]
                if t0 == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                t0 = mem64[st_s + RtlState.tx_ring_va]
                if t0 == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                t0 = mem64[st_s + RtlState.rx_ring_iova]
                t1 = mem64[st_s + RtlState.tx_ring_iova]
                t0 |= t1
                t0 &= RTL_RING_ALIGN_MASK
                if t0 ~= 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                // 1. Identify chip generation via TxConfig (0x40) XID
                a0 := st_s
                a1 = REG_TX_CONFIG
                invoke _op_rd32
                a0 := r0
                invoke classify_xid
                if r0 == RTL_GEN_UNKNOWN then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end
                gen_s := r0
                mem32[st_s + RtlState.gen] = r0:32
                mem32[st_s + RtlState.xid] = r1:32

                // 2. Mask all IRQs, clear ISR, stop RX/TX, and perform ChipCmd soft reset
                a0 := st_s
                invoke mask_irqs
                a0 := st_s
                invoke ack_irqs

                a0 := st_s
                a1 = REG_RX_CONFIG
                a2 = 0
                invoke _op_wr32

                a0 := st_s
                a1 = REG_CHIP_CMD
                a2 = 0
                invoke _op_wr8

                a0 := st_s
                a1 = REG_CHIP_CMD
                a2 = CMD_RESET
                invoke _op_wr8

                i_s = RTL_RESET_POLLS
                while i_s ~= 0 do
                    a0 := st_s
                    a1 = REG_CHIP_CMD
                    invoke _op_rd8
                    r0 &= CMD_RESET
                    if r0 == 0 then
                        break
                    end
                    a0 := st_s
                    movi @a1, RTL_SLEEP_STEP_NS
                    invoke _op_sleep
                    i_s -= 1
                end
                if i_s == 0 then
                    r0 = err.ERR_TIMED_OUT
                    goto .done
                end

                a0 := st_s
                invoke mask_irqs
                a0 := st_s
                invoke ack_irqs

                // 3. Read 6-byte hardware MAC from MAC0 (0x00) & MAC4 (0x04)
                a0 := st_s
                a1 = REG_MAC0
                invoke _op_rd32
                mem32[st_s + RtlState.mac] = r0:32
                a0 := st_s
                a1 = REG_MAC4
                invoke _op_rd16
                mem16[st_s + RtlState.mac + 4] = r0
                t0 = 0
                mem16[st_s + RtlState.mac + 6] = t0

                // 4. Initialize 64 RX descriptors (OWN | (EOR if 63) | 2048) & 64 TX descriptors
                a0 := st_s
                a1 = RTL_DMA_RX_BUF
                a2 = 0
                movi @a3, RTL_BUF_POOL_BYTES
                a4 = RTL_SYNC_FOR_CPU
                invoke _op_dma_sync

                rva_s = mem64[st_s + RtlState.rx_ring_va]
                iova_p = mem64[st_s + RtlState.rx_buf_iova_ptr]
                i_s = 0
                while i_s <u RTL_NRX do
                    t0 := i_s
                    t0 <<= 4
                    t0 += rva_s
                    t1 = mem64[iova_p + i_s * 8]
                    mem64[t0 + RtlDesc.addr] = t1
                    a0 = 0
                    mem32[t0 + RtlDesc.opts2] = a0:32
                    movi @a1, DESC_OWN | RTL_BUF_SIZE
                    if i_s == RTL_RING_MASK then
                        movi @a2, DESC_EOR
                        a1 |= a2
                    end
                    mem32[t0 + RtlDesc.opts1] = a1:32
                    i_s += 1
                end

                rva_s = mem64[st_s + RtlState.tx_ring_va]
                iova_p = mem64[st_s + RtlState.tx_buf_iova_ptr]
                i_s = 0
                while i_s <u RTL_NTX do
                    t0 := i_s
                    t0 <<= 4
                    t0 += rva_s
                    t1 = mem64[iova_p + i_s * 8]
                    mem64[t0 + RtlDesc.addr] = t1
                    a0 = 0
                    mem32[t0 + RtlDesc.opts2] = a0:32
                    a1 = 0
                    if i_s == RTL_RING_MASK then
                        movi @a1, DESC_EOR
                    end
                    mem32[t0 + RtlDesc.opts1] = a1:32
                    i_s += 1
                end

                a0 := st_s
                a1 = RTL_DMA_RX_RING
                a2 = 0
                movi @a3, RTL_RING_BYTES
                a4 = RTL_SYNC_FOR_DEV
                invoke _op_dma_sync

                a0 := st_s
                a1 = RTL_DMA_TX_RING
                a2 = 0
                movi @a3, RTL_RING_BYTES
                a4 = RTL_SYNC_FOR_DEV
                invoke _op_dma_sync

                a0 := st_s
                invoke _op_barrier

                t0 = 0
                mem32[st_s + RtlState.rx_cur] = t0:32
                mem32[st_s + RtlState.tx_cur] = t0:32
                mem32[st_s + RtlState.last_rx_csum] = t0:32
                mem32[st_s + RtlState.last_rx_opts1] = t0:32

                // 5. Unlock Cfg9346 (0x50 = 0xC0) and program C+ engine registers
                a0 := st_s
                a1 = REG_CFG9346
                a2 = CFG9346_UNLOCK
                invoke _op_wr8

                // RMW CPlusCmd (0xE0 |= RxChkSum)
                a0 := st_s
                a1 = REG_CPLUS_CMD
                invoke _op_rd16
                a2 := r0
                a2 |= CPLUS_RX_CHKSUM
                a0 := st_s
                a1 = REG_CPLUS_CMD
                invoke _op_wr16

                // RxMaxSize (0xDA = 2048)
                a0 := st_s
                a1 = REG_RX_MAX_SIZE
                movi @a2, RTL_BUF_SIZE
                invoke _op_wr16

                // MaxTxPacketSize (0xEC = 0x3B on 8168 / 0x3F on 8125/8126)
                a0 := st_s
                a1 = REG_MAX_TX_PKT_SIZE
                if gen_s >=u RTL_GEN_8125 then
                    a2 = MAX_TX_PKT_8125
                else
                    a2 = MAX_TX_PKT_8168
                end
                invoke _op_wr8

                // 64-bit RDSAR (0xE4 lo then 0xE8 hi)
                rva_s = mem64[st_s + RtlState.rx_ring_iova]
                a0 := st_s
                a1 = REG_RDSAR_LO
                a2 := rva_s
                movi @t0, 0xffffffff
                a2 &= t0
                invoke _op_wr32

                a0 := st_s
                a1 = REG_RDSAR_HI
                a2 := rva_s
                a2 >>= 32
                invoke _op_wr32

                // 64-bit TNPDS (0x20 lo then 0x24 hi)
                rva_s = mem64[st_s + RtlState.tx_ring_iova]
                a0 := st_s
                a1 = REG_TNPDS_LO
                a2 := rva_s
                movi @t0, 0xffffffff
                a2 &= t0
                invoke _op_wr32

                a0 := st_s
                a1 = REG_TNPDS_HI
                a2 := rva_s
                a2 >>= 32
                invoke _op_wr32

                // TxConfig (0x40 = IFG_NORMAL | MXDMA_UNLIMITED)
                a0 := st_s
                a1 = REG_TX_CONFIG
                movi @a2, TX_CONFIG_INIT
                invoke _op_wr32

                // Program initial MAR0/MAR4 multicast filter (zero filter; caller can update via set_multicast)
                a0 := st_s
                a1 = 0
                a2 = 0
                invoke set_multicast

                // IntrMitigate (0xE2)
                a0 := st_s
                a1 = REG_INTR_MITIGATE
                if gen_s >=u RTL_GEN_8125 then
                    a2 = INTR_MITIGATE_8125
                else
                    movi @a2, INTR_MITIGATE_8168
                end
                invoke _op_wr16

                // Lock Cfg9346 (0x50 = 0x00)
                a0 := st_s
                a1 = REG_CFG9346
                a2 = CFG9346_LOCK
                invoke _op_wr8

                // 6. PHY bring-up: clear BMCR.PDOWN & enable 1G / 2.5G / 5G autonegotiation
                a0 := st_s
                a1 = MII_REG_BMCR
                invoke phy_read
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                rva_s := r0
                movi @t0, 0xf7ff                // ~BMCR_PDOWN
                rva_s &= t0
                a0 := st_s
                a1 = MII_REG_BMCR
                a2 := rva_s
                invoke phy_write
                if r0 ~= err.OK then
                    goto .done
                end

                // Advertise 10/100 + 1000BASE-T
                a0 := st_s
                a1 = MII_REG_ADVERTISE
                invoke phy_read
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                a2 := r0
                movi @t0, ADVERTISE_10_100_FULL
                a2 |= t0
                a0 := st_s
                a1 = MII_REG_ADVERTISE
                invoke phy_write
                if r0 ~= err.OK then
                    goto .done
                end

                a0 := st_s
                a1 = MII_REG_CTRL1000
                invoke phy_read
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                a2 := r0
                movi @t0, CTRL1000_ADV_FULL
                a2 |= t0
                a0 := st_s
                a1 = MII_REG_CTRL1000
                invoke phy_write
                if r0 ~= err.OK then
                    goto .done
                end

                // Advertise 2.5G on RTL8125 and 2.5G + 5G on RTL8126 via GPHY OCP 0xA5D4
                if gen_s >=u RTL_GEN_8125 then
                    a0 := st_s
                    movi @a1, GPHY_OCP_AN_10G_CTRL
                    invoke phy_ocp_read
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    a2 := r0
                    if gen_s == RTL_GEN_8126 then
                        movi @t0, GPHY_ADV_2500M | GPHY_ADV_5000M
                    else
                        movi @t0, GPHY_ADV_2500M
                    end
                    a2 |= t0
                    a0 := st_s
                    movi @a1, GPHY_OCP_AN_10G_CTRL
                    invoke phy_ocp_write
                    if r0 ~= err.OK then
                        goto .done
                    end
                end

                // Enable & restart autonegotiation
                a2 := rva_s
                movi @t0, BMCR_ANENABLE | BMCR_ANRESTART
                a2 |= t0
                a0 := st_s
                a1 = MII_REG_BMCR
                invoke phy_write
                if r0 ~= err.OK then
                    goto .done
                end

                // 7. Enable TX + RX in ChipCmd (0x37 = 0x0C) & configure RxConfig (0x44)
                a0 := st_s
                a1 = REG_CHIP_CMD
                a2 = CMD_TX_ENABLE | CMD_RX_ENABLE
                invoke _op_wr8

                a0 := st_s
                a1 = REG_RX_CONFIG
                movi @a2, RX_CONFIG_INIT
                invoke _op_wr32

                // 8. Clear stale ISR & unmask IRQs
                a0 := st_s
                invoke ack_irqs

                if gen_s >=u RTL_GEN_8125 then
                    a0 := st_s
                    a1 = REG_IMR0_8125
                    a2 = IRQ_MASK_DEFAULT
                    invoke _op_wr32
                else
                    a0 := st_s
                    a1 = REG_IMR_8168
                    a2 = IRQ_MASK_DEFAULT
                    invoke _op_wr16
                end

                r0 = err.OK
            .done:
            end
            ret
        end

    // ---- 13. tx_frame(arg0=state*, arg1=frame_ptr, arg2=frame_len, arg3=opts2_csum_flags) -> ret0=err ----
    // Copies frame into TX slot, programs C+ TX descriptor (with EOR on slot 63), rings TPPoll, waits OWN==0.
    align 4
    tx_frame:
        do
            let st_s @ abi.s0, idx_s @ abi.s1, flen_s @ abi.s2, desc_s @ abi.s3, csum_s @ abi.s4, t0_s @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(spins: u64, src_p: u64), align 16
                st_s := a0
                mem64[stack + frame.src_p] = a1
                flen_s := a2
                csum_s := a3

                if flen_s <u RTL_MIN_FRAME then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                movi @t0, RTL_MAX_FRAME
                if flen_s >u t0 then
                    r0 = err.ERR_RANGE
                    goto .done
                end

                idx_s:32 = mem32[st_s + RtlState.tx_cur]
                idx_s &= RTL_RING_MASK

                // Copy frame into TX buffer slot idx_s * 2048
                a0 = mem64[st_s + RtlState.tx_buf_va]
                t0 := idx_s
                t0 <<= 11
                a0 += t0
                a1 = mem64[stack + frame.src_p]
                a2 := flen_s
                invoke mem.copy

                // Sync TX packet buffer FOR_DEV
                a0 := st_s
                a1 = RTL_DMA_TX_BUF
                a2 := idx_s
                a2 <<= 11
                a3 := flen_s
                a4 = RTL_SYNC_FOR_DEV
                invoke _op_dma_sync

                // Populate descriptor addr & opts2 first, sync FOR_DEV
                desc_s = mem64[st_s + RtlState.tx_ring_va]
                t0 := idx_s
                t0 <<= 4
                desc_s += t0

                t1 = mem64[st_s + RtlState.tx_buf_iova_ptr]
                t0 = mem64[t1 + idx_s * 8]
                mem64[desc_s + RtlDesc.addr] = t0
                mem32[desc_s + RtlDesc.opts2] = csum_s:32

                a0 := st_s
                a1 = RTL_DMA_TX_RING
                a2 = 0
                movi @a3, RTL_RING_BYTES
                a4 = RTL_SYNC_FOR_DEV
                invoke _op_dma_sync
                a0 := st_s
                invoke _op_barrier

                // Publish opts1 with OWN | FS | LS | (EOR if idx==63) | flen
                movi @t0, DESC_OWN | DESC_FS_LS
                t0 |= flen_s
                if idx_s == RTL_RING_MASK then
                    movi @t1, DESC_EOR
                    t0 |= t1
                end
                mem32[desc_s + RtlDesc.opts1] = t0:32

                a0 := st_s
                a1 = RTL_DMA_TX_RING
                a2 = 0
                movi @a3, RTL_RING_BYTES
                a4 = RTL_SYNC_FOR_DEV
                invoke _op_dma_sync
                a0 := st_s
                invoke _op_barrier

                // Advance tx_cur = (idx_s + 1) & 63
                t0 := idx_s
                t0 += 1
                t0 &= RTL_RING_MASK
                mem32[st_s + RtlState.tx_cur] = t0:32

                // Ring generation-specific TX doorbell (TPPoll 0x38 vs TPPoll_8125 0x90)
                t0:32 = mem32[st_s + RtlState.gen]
                if t0:32 >=u RTL_GEN_8125 then
                    a0 := st_s
                    a1 = REG_TPPOLL_8125
                    a2 = TPPOLL_NPQ_8125
                    invoke _op_wr16
                else
                    a0 := st_s
                    a1 = REG_TPPOLL
                    a2 = TPPOLL_NPQ_8168
                    invoke _op_wr8
                end

                // Wait for hardware to clear OWN bit (bounded by monotonic clock + Port-sleep)
                a0 := st_s
                invoke _op_clock
                t0_s := r0
                t0 = 0
                mem64[stack + frame.spins] = t0

                while t0 <u 1000 do
                    a0 := st_s
                    a1 = RTL_DMA_TX_RING
                    a2 = 0
                    movi @a3, RTL_RING_BYTES
                    a4 = RTL_SYNC_FOR_CPU
                    invoke _op_dma_sync
                    a0 := st_s
                    invoke _op_barrier

                    t0:32 = mem32[desc_s + RtlDesc.opts1]
                    movi @t1, DESC_OWN
                    t0 &= t1
                    if t0 == 0 then
                        t0 = mem64[st_s + RtlState.tx_packets]
                        t0 += 1
                        mem64[st_s + RtlState.tx_packets] = t0
                        r0 = err.OK
                        goto .done
                    end

                    t0 = mem64[stack + frame.spins]
                    t0 += 1
                    mem64[stack + frame.spins] = t0
                    if t0 <=u 16 then
                        if_arch x86
                            pause
                        elseif_arch aarch64
                            yield
                        end
                    else
                        a0 := st_s
                        invoke _op_clock
                        t0 := r0
                        t0 -= t0_s
                        movi @t1, RTL_TX_TIMEOUT_NS
                        if t0 >=u t1 then
                            r0 = err.ERR_TIMED_OUT
                            goto .done
                        end
                        a0 := st_s
                        movi @a1, RTL_SLEEP_STEP_NS
                        invoke _op_sleep
                    end
                    t0 = mem64[stack + frame.spins]
                end
                r0 = err.ERR_TIMED_OUT
            .done:
            end
            ret
        end

    // ---- 14. rx_poll(arg0=state*, arg1=out_frame_ptr) -> (ret0=frame_len, ret1=err) ----
    // Polls current RX descriptor; drops & recycles error/fragmented/runt frames without wedging ring;
    // strips 4-byte FCS, inspects HW checksum offload status, copies frame, and refills OWN|(EOR)|2048.
    align 4
    rx_poll:
        do
            let st_s @ abi.s0, out_s @ abi.s1, idx_s @ abi.s2, desc_s @ abi.s3, opts1_s @ abi.s4, tries_s @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(rlen: u64), align 16
                st_s := a0
                out_s := a1
                tries_s = RTL_NRX

                while tries_s ~= 0 do
                    a0 := st_s
                    a1 = RTL_DMA_RX_RING
                    a2 = 0
                    movi @a3, RTL_RING_BYTES
                    a4 = RTL_SYNC_FOR_CPU
                    invoke _op_dma_sync
                    a0 := st_s
                    invoke _op_barrier

                    idx_s:32 = mem32[st_s + RtlState.rx_cur]
                    idx_s &= RTL_RING_MASK
                    desc_s = mem64[st_s + RtlState.rx_ring_va]
                    t0 := idx_s
                    t0 <<= 4
                    desc_s += t0

                    opts1_s:32 = mem32[desc_s + RtlDesc.opts1]
                    movi @t0, DESC_OWN
                    t0 &= opts1_s
                    if t0 ~= 0 then
                        r0 = 0
                        r1 = err.ERR_AGAIN
                        goto .done
                    end

                    // Validate FS | LS present and RxRES (1<<21) == 0
                    movi @t0, DESC_FS_LS
                    t1 := opts1_s
                    t1 &= t0
                    if t1 == t0 then
                        movi @t0, DESC_RX_RES
                        t1 := opts1_s
                        t1 &= t0
                        if t1 == 0 then
                            t0 := opts1_s
                            t0 &= DESC_RX_LEN_MASK
                            if t0 >=u RTL_MIN_RAW_RX_BYTES then
                                goto .valid_rx
                            end
                        end
                    end

                    // Error / fragmented / runt frame: count error, refill descriptor, advance rx_cur
                    t0 = mem64[st_s + RtlState.rx_errors]
                    t0 += 1
                    mem64[st_s + RtlState.rx_errors] = t0

                    t1 = mem64[st_s + RtlState.rx_buf_iova_ptr]
                    t0 = mem64[t1 + idx_s * 8]
                    mem64[desc_s + RtlDesc.addr] = t0
                    t0 = 0
                    mem32[desc_s + RtlDesc.opts2] = t0:32
                    movi @t0, DESC_OWN | RTL_BUF_SIZE
                    if idx_s == RTL_RING_MASK then
                        movi @t1, DESC_EOR
                        t0 |= t1
                    end
                    mem32[desc_s + RtlDesc.opts1] = t0:32

                    a0 := st_s
                    a1 = RTL_DMA_RX_RING
                    a2 = 0
                    movi @a3, RTL_RING_BYTES
                    a4 = RTL_SYNC_FOR_DEV
                    invoke _op_dma_sync
                    a0 := st_s
                    invoke _op_barrier

                    t0 := idx_s
                    t0 += 1
                    t0 &= RTL_RING_MASK
                    mem32[st_s + RtlState.rx_cur] = t0:32
                    tries_s -= 1
                end
                r0 = 0
                r1 = err.ERR_AGAIN
                goto .done

            .valid_rx:
                // Extract length & strip 4-byte FCS
                t0 := opts1_s
                t0 &= DESC_RX_LEN_MASK
                t0 -= RTL_FCS_BYTES
                movi @t1, RTL_MAX_FRAME
                if t0 >u t1 then
                    t0 := t1
                end
                mem64[stack + frame.rlen] = t0

                // Inspect HW checksum offload status (ProtoID bits 18:17, IPF=16, UDPF=15, TCPF=14)
                mem32[st_s + RtlState.last_rx_opts1] = opts1_s:32
                t0 := opts1_s
                t0 >>= DESC_RX_PROTO_SHIFT
                t0 &= 3
                if t0 == 0 then
                    t1 = RX_CSUM_NONE
                    mem32[st_s + RtlState.last_rx_csum] = t1:32
                else
                    movi @t1, DESC_RX_IPF
                    t1 &= opts1_s
                    if t1 ~= 0 then
                        t1 = RX_CSUM_BAD_IP
                        mem32[st_s + RtlState.last_rx_csum] = t1:32
                        t1 = mem64[st_s + RtlState.rx_csum_errors]
                        t1 += 1
                        mem64[st_s + RtlState.rx_csum_errors] = t1
                    elseif t0 == 1 then
                        // TCP/IP
                        movi @t1, DESC_RX_TCPF
                        t1 &= opts1_s
                        if t1 ~= 0 then
                            t1 = RX_CSUM_BAD_L4
                            mem32[st_s + RtlState.last_rx_csum] = t1:32
                            t1 = mem64[st_s + RtlState.rx_csum_errors]
                            t1 += 1
                            mem64[st_s + RtlState.rx_csum_errors] = t1
                        else
                            t1 = RX_CSUM_GOOD
                            mem32[st_s + RtlState.last_rx_csum] = t1:32
                            t1 = mem64[st_s + RtlState.rx_csum_good]
                            t1 += 1
                            mem64[st_s + RtlState.rx_csum_good] = t1
                        end
                    elseif t0 == 2 then
                        // UDP/IP
                        movi @t1, DESC_RX_UDPF
                        t1 &= opts1_s
                        if t1 ~= 0 then
                            t1 = RX_CSUM_BAD_L4
                            mem32[st_s + RtlState.last_rx_csum] = t1:32
                            t1 = mem64[st_s + RtlState.rx_csum_errors]
                            t1 += 1
                            mem64[st_s + RtlState.rx_csum_errors] = t1
                        else
                            t1 = RX_CSUM_GOOD
                            mem32[st_s + RtlState.last_rx_csum] = t1:32
                            t1 = mem64[st_s + RtlState.rx_csum_good]
                            t1 += 1
                            mem64[st_s + RtlState.rx_csum_good] = t1
                        end
                    else
                        // Other IPv4/IPv6 with valid IP checksum
                        t1 = RX_CSUM_GOOD
                        mem32[st_s + RtlState.last_rx_csum] = t1:32
                        t1 = mem64[st_s + RtlState.rx_csum_good]
                        t1 += 1
                        mem64[st_s + RtlState.rx_csum_good] = t1
                    end
                end

                // Sync RX packet buffer FOR_CPU & copy frame to caller
                a0 := st_s
                a1 = RTL_DMA_RX_BUF
                a2 := idx_s
                a2 <<= 11
                a3 = mem64[stack + frame.rlen]
                a4 = RTL_SYNC_FOR_CPU
                invoke _op_dma_sync

                a0 := out_s
                a1 = mem64[st_s + RtlState.rx_buf_va]
                t0 := idx_s
                t0 <<= 11
                a1 += t0
                a2 = mem64[stack + frame.rlen]
                invoke mem.copy

                // Refill RX descriptor with OWN | (EOR if last) | 2048 & sync FOR_DEV
                t1 = mem64[st_s + RtlState.rx_buf_iova_ptr]
                t0 = mem64[t1 + idx_s * 8]
                mem64[desc_s + RtlDesc.addr] = t0
                t0 = 0
                mem32[desc_s + RtlDesc.opts2] = t0:32
                movi @t0, DESC_OWN | RTL_BUF_SIZE
                if idx_s == RTL_RING_MASK then
                    movi @t1, DESC_EOR
                    t0 |= t1
                end
                mem32[desc_s + RtlDesc.opts1] = t0:32

                a0 := st_s
                a1 = RTL_DMA_RX_RING
                a2 = 0
                movi @a3, RTL_RING_BYTES
                a4 = RTL_SYNC_FOR_DEV
                invoke _op_dma_sync
                a0 := st_s
                invoke _op_barrier

                // Advance rx_cur & count valid packet
                t0 := idx_s
                t0 += 1
                t0 &= RTL_RING_MASK
                mem32[st_s + RtlState.rx_cur] = t0:32

                t0 = mem64[st_s + RtlState.rx_packets]
                t0 += 1
                mem64[st_s + RtlState.rx_packets] = t0

                r0 = mem64[stack + frame.rlen]
                r1 = err.OK
            .done:
            end
            ret
        end

    // ---- 15. quiesce_device(arg0=state*) ----
    // Masks IRQs, halts RX/TX, issues CmdReset soft reset, and clears ISR.
    align 4
    quiesce_device:
        do
            let st_s @ abi.s0, i_s @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0

            frame save abi.lr, abi.s0, abi.s1, align 16
                st_s := a0
                if st_s == 0 then
                    goto .done
                end

                a0 := st_s
                invoke mask_irqs
                a0 := st_s
                invoke ack_irqs

                a0 := st_s
                a1 = REG_RX_CONFIG
                a2 = 0
                invoke _op_wr32

                a0 := st_s
                a1 = REG_CHIP_CMD
                a2 = 0
                invoke _op_wr8

                a0 := st_s
                a1 = REG_CHIP_CMD
                a2 = CMD_RESET
                invoke _op_wr8

                i_s = RTL_RESET_POLLS
                while i_s ~= 0 do
                    a0 := st_s
                    a1 = REG_CHIP_CMD
                    invoke _op_rd8
                    r0 &= CMD_RESET
                    if r0 == 0 then
                        break
                    end
                    a0 := st_s
                    movi @a1, RTL_SLEEP_STEP_NS
                    invoke _op_sleep
                    i_s -= 1
                end

                a0 := st_s
                invoke mask_irqs
                a0 := st_s
                invoke ack_irqs
            .done:
            end
            ret
        end
end
