// user/drivers/igb/igb.asm — Standalone Dual-Arch Bare-Metal Intel igb / igc PCIe Microdriver
// Supports Intel 82576 / I350 / I210 / I211 (1GbE igb) and I225 / I226 (2.5GbE igc) NICs.
// Serves NET1 over Slot 4 (H_DRV_CLIENT) using raw PCIe handle Slot 3 (H_DRV_PCI).
// Drives 64-entry 16-byte Advanced RX & TX descriptor rings + 2 KiB packet buffers in pinned DmaBufs
// with IOMMU-safe per-page IOVA mapping and full ARM64 DMA cache synchronization.
// Supports dual-mode interrupts (MSI-X on x86_64, GIC SPI INTx on aarch64) and live RHO1 handover
// on Slot 5 (H_DRV_HANDOVER) including standby activation (entry_arg == 100).
// 100% PIC, 0 RWX, --no-simd, --contracts proven on sysv_x64 & aapcs64, 0% idle CPU.

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/sys_types.asm" as st
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/abi/pci.asm" as pci
import "std/mem.asm" as mem
import "std/hash/crc32c.asm" as crc
import "user/lib/system_calls.asm" as usys
import "user/lib/handover.asm" as handover
import "user/lib/driver.asm" as drv

if_arch x86
    bits 64
end

export _start

// ============================================================================
// Intel igb / igc PCI Vendor & Device Identifiers
// ============================================================================
PCI_VENDOR_INTEL        = 0x8086

// 82576 (1GbE, including QEMU -device igb 0x10C9)
DEV_82576_COPPER        = 0x10C9
DEV_82576_FIBER         = 0x10E6
DEV_82576_SERDES        = 0x10E7
DEV_82576_QUAD_COPPER   = 0x10E8
DEV_82576_NS            = 0x150A
DEV_82576_SERDES_QUAD   = 0x150D
DEV_82576_NS_SERDES     = 0x1518
DEV_82576_QUAD_ET2      = 0x1526

// I350 (1GbE): 0x1521..0x1524
DEV_I350_MIN            = 0x1521
DEV_I350_MAX            = 0x1524

// I210 / I211 (1GbE)
DEV_I210_COPPER         = 0x1533
DEV_I210_RANGE_MIN      = 0x1536
DEV_I210_RANGE_MAX      = 0x1539
DEV_I210_COPPER_FLASHL  = 0x157B
DEV_I210_SERDES_FLASHL  = 0x157C

// I225 (2.5GbE igc)
DEV_I225_LM             = 0x15F2
DEV_I225_V              = 0x15F3
DEV_I225_IT             = 0x0D9F
DEV_I225_K              = 0x3100
DEV_I225_K2             = 0x3101
DEV_I225_LMVP           = 0x5502
DEV_I225_V2             = 0x5503
DEV_I225_BLANK_NVM      = 0x15F7
DEV_I225_I              = 0x15F8

// I226 (2.5GbE igc)
DEV_I226_MIN            = 0x125B
DEV_I226_MAX            = 0x125F
DEV_I226_K              = 0x5504
DEV_I226_IT2            = 0x5505

// ============================================================================
// MMIO Register Offsets (BAR0)
// ============================================================================
REG_CTRL                = 0x0000
REG_STATUS              = 0x0008
REG_EECD                = 0x0010
REG_EERD                = 0x0014
REG_CTRL_EXT            = 0x0018
REG_MDIC                = 0x0020
REG_RCTL                = 0x0100
REG_TCTL                = 0x0400
REG_TIPG                = 0x0410

// Interrupt Control & Extended MSI-X Registers
REG_ICR                 = 0x1500
REG_IMS                 = 0x1508
REG_IMC                 = 0x150C
REG_GPIE                = 0x1514
REG_EIMS                = 0x1524
REG_EIMC                = 0x1528
REG_EIAC                = 0x152C
REG_EICR                = 0x1580
REG_EITR0               = 0x1680
REG_IVAR0               = 0x1700
REG_IVAR_MISC           = 0x1740

// Packet Buffer Sizing (I225/I226 igc)
REG_RXPBSIZE            = 0x2404
REG_TXPBSIZE            = 0x3404

// Receive Filtering, Offload, MAC & Software/Firmware Sync
REG_RXCSUM              = 0x5000
REG_RLPML               = 0x5004
REG_MTA                 = 0x5200
REG_RAL0                = 0x5400
REG_RAH0                = 0x5404
REG_MRQC                = 0x5818
REG_SWSM                = 0x5B50
REG_SW_FW_SYNC          = 0x5B5C

// RX Queue 0 (0xC000) & TX Queue 0 (0xE000)
REG_RDBAL0              = 0xC000
REG_RDBAH0              = 0xC004
REG_RDLEN0              = 0xC008
REG_SRRCTL0             = 0xC00C
REG_RDH0                = 0xC010
REG_RDT0                = 0xC018
REG_RXDCTL0             = 0xC028

REG_TDBAL0              = 0xE000
REG_TDBAH0              = 0xE004
REG_TDLEN0              = 0xE008
REG_TDH0                = 0xE010
REG_TDT0                = 0xE018
REG_TXDCTL0             = 0xE028

// ============================================================================
// Register Bitfields & Hardware Constants
// ============================================================================
CTRL_GIO_MASTER_DIS     = 1 << 2
CTRL_SLU                = 1 << 6
CTRL_RST                = 1 << 26
CTRL_KEEP_MASK          = 0x7FFFFF73            // clear GIO_MASTER_DIS(2), LRST(3), ILOS(7), PHY_RST(31)

STATUS_LU               = 1 << 1
STATUS_SPEED_SHIFT      = 6
STATUS_SPEED_MASK       = 0x3
STATUS_SPEED_2500       = 1 << 10               // I225/I226 2.5 Gbps link indicator
STATUS_GIO_MASTER_EN    = 1 << 19

EECD_AUTO_RD            = 1 << 9
EERD_START              = 1 << 0
EERD_DONE               = 1 << 1

CTRL_EXT_DRV_LOAD       = 1 << 28
CTRL_EXT_DRV_LOAD_CLR   = 0xEFFFFFFF

// MDIC & SW_FW_SYNC PHY Access
SWSM_SWESMBI            = 1 << 1
SWFW_SW_PHY_SM          = 1 << 1
SWFW_FW_PHY_SM          = 1 << 17
SWFW_PHY_MASK           = SWFW_SW_PHY_SM | SWFW_FW_PHY_SM
MDIC_PHYADD_1           = 1 << 21
MDIC_OP_WRITE           = 1 << 26
MDIC_OP_READ            = 2 << 26
MDIC_READY              = 1 << 28
MDIC_ERROR              = 1 << 30
PHY_REG_BMCR            = 0
PHY_REG_BMSR            = 1
BMCR_AUTONEG_1000_FD    = 0x1340                // AN_ENABLE(12) | RESTART_AN(9) | FD(8) | 1000M(6)

// RX / TX Control & Queue Configuration
SRRCTL_INIT             = 2 | (1 << 25) | (1 << 31)                     // 2 KiB | Adv One-Buf | DROP_EN
RXDCTL_ENABLE           = 1 << 25
RXDCTL_INIT             = RXDCTL_ENABLE | 32 | (8 << 8) | (1 << 16)
TXDCTL_ENABLE           = 1 << 25
TXDCTL_INIT             = TXDCTL_ENABLE | 32 | (1 << 8) | (1 << 16)
RCTL_INIT               = (1 << 1) | (1 << 15) | (1 << 26)              // EN | BAM | SECRC
RLPML_INIT              = 1522
RXCSUM_INIT             = (1 << 8) | (1 << 9)                           // IPOFLD | TUOFLD
TCTL_INIT               = (1 << 1) | (1 << 3) | (0x0F << 4) | (0x3F << 12) // EN | PSP | CT | COLD
TIPG_INIT               = 0x00602008
RAH_AV                  = 1 << 31

// I225 / I226 Packet Buffer Sizing
IGC_RXPBSIZE_INIT       = 0x00000022            // 34 KiB RX PB
IGC_TXPBSIZE_INIT       = 0x00104114            // 20 KiB Q0 + 4/4/4 KiB Q1..Q3 = 32 KiB TX PB

// Dual-Mode Interrupt Configuration
GPIE_MSIX_INIT          = 0xD0000010            // MSIX_MODE | NSICR | EIAME | PBA_SUPPORT
IVAR_Q0_VEC0            = 0x00008080            // RxQ0/TxQ0 -> vec 0 valid
EITR_INIT               = (488 << 2) | (1 << 31)
EIMS_VEC0_OTHER         = 0x80000001
IMS_INTX_MASK           = (1 << 0) | (1 << 2) | (1 << 4) | (1 << 6) | (1 << 7) // TXDW | LSC | RXDMT0 | RXO | RXT0

// Ring & Buffer Sizing (64 Advanced Descriptors x 2 KiB Packet Buffers)
NRX                     = 64
NTX                     = 64
RING_MASK               = 63
RING_BYTES              = 1024                  // 64 * 16 B (fits in 1 page)
BUF_SIZE                = 2048
BUF_PAGES               = 32                    // 32 * 4 KiB = 128 KiB = 64 * 2 KiB
BUF_POOL_BYTES          = 131072
MIN_FRAME               = 14
MAX_FRAME               = 1518
MTA_DWORDS              = 128

// Advanced Descriptor Flags
TXD_ADV_CMD_FLAGS       = (3 << 20) | (1 << 24) | (1 << 25) | (1 << 27) | (1 << 29) // DTYP=3 | EOP | IFCS | RS | DEXT
DESC_STAT_DD            = 1 << 0
DESC_STAT_EOP           = 1 << 1
RXD_ERR_RXE             = 0x80000000

SLEEP_STEP_NS           = 1000000               // 1 ms Port-sleep quantum
RESET_WAIT_NS           = 2000000               // 2 ms post-reset settle (>= 1 ms)
LINK_POLL_STEP_NS       = 5000000               // 5 ms post-reset link-up wait quantum
TX_TIMEOUT_NS           = 1000000000            // 1 s TX completion timeout
NET_MSG_MAX             = 2048

// ============================================================================
// 16-Byte Advanced Descriptor Structures (Compile-Time Size Proofs)
// ============================================================================
struct AdvRxReadDesc, layout=c
    pkt_addr:       u64                         // +0x00 packet buffer IOVA
    hdr_addr:       u64                         // +0x08 header buffer IOVA (0 in 1-buf mode)
end
assert AdvRxReadDesc.SIZE == 16

struct AdvRxWbDesc, layout=c
    rss_pkt_info:   u32                         // +0x00 RSS type / packet type
    rss_hash:       u32                         // +0x04 RSS hash
    status_error:   u32                         // +0x08 bit 0=DD, bit 1=EOP, bit 31=RXE
    length:         u16                         // +0x0C packet byte length
    vlan:           u16                         // +0x0E VLAN tag
end
assert AdvRxWbDesc.SIZE == 16

struct AdvTxDataDesc, layout=c
    buffer_addr:    u64                         // +0x00 packet buffer IOVA
    cmd_type_len:   u32                         // +0x08 (len & 0xFFFF) | DTYP=3 | EOP | IFCS | RS | DEXT
    olinfo_status:  u32                         // +0x0C write: (len << 14), wb: bit 0=DD
end
assert AdvTxDataDesc.SIZE == 16

// ============================================================================
// Driver BSS State
// ============================================================================
region bss, write, nobits, align=16
    g_port_h:           reserve u64
    g_sleep_port:       reserve u64
    g_has_handover:     reserve u64
    g_epoch:            reserve u64
    g_reqs:             reserve u64
    g_dev_id:           reserve u64
    g_is_igc:           reserve u64
    g_msix_mode:        reserve u64
    g_link_speed_mbps:  reserve u64
    g_phy_bmsr:         reserve u64
    g_bar0_va:          reserve u64
    g_bar0_vmo:         reserve u64
    g_bar0_size:        reserve u64
    g_mac:              reserve u8[8]
    g_rxr_vmo:          reserve u64
    g_rxr_dma:          reserve u64
    g_rxr_va:           reserve u64
    g_rxr_iova:         reserve u64
    g_txr_vmo:          reserve u64
    g_txr_dma:          reserve u64
    g_txr_va:           reserve u64
    g_txr_iova:         reserve u64
    g_rxb_vmo:          reserve u64
    g_rxb_dma:          reserve u64
    g_rxb_va:           reserve u64
    g_txb_vmo:          reserve u64
    g_txb_dma:          reserve u64
    g_txb_va:           reserve u64
    g_rx_iova:          reserve u64[NRX]
    g_tx_iova:          reserve u64[NTX]
    g_rx_cur:           reserve u32
    g_tx_tail:          reserve u32
    g_ev:               reserve u8[ipc.PortEvent.SIZE]
    g_req_buf:          reserve u8[NET_MSG_MAX]
    g_resp_buf:         reserve u8[NET_MSG_MAX]
    g_ho_msg:           reserve u8[handover.HandoverControlMsg.SIZE]
    g_ho_h:             reserve u64[8]
end

// ============================================================================
// Machine-Checked Function Contracts (--no-simd, dual-arch)
// ============================================================================
contract sleep_ns
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract read_reg32
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.ret0, abi.t0, flags
    stack_max 16
    stack_net 0
end

contract write_reg32
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.t0, flags
    stack_max 16
    stack_net 0
end

contract classify_device_id
    inputs    abi.arg0
    outputs   abi.ret0, abi.ret1
    clobbers  abi.ret0, abi.ret1, abi.t0, flags
    stack_max 0
    stack_net 0
end

contract read_eeprom_word
    inputs    abi.arg0
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end

contract phy_sem_acquire
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.ret0, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end

contract phy_sem_release
    inputs    none
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.ret0, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end

contract phy_read
    inputs    abi.arg0
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 128
    stack_net 0
end

contract phy_write
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.ret0, abi.t0, abi.t1, flags
    stack_max 128
    stack_net 0
end

contract read_link_status
    inputs    none
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end

contract ack_irq
    inputs    none
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 64
    stack_net 0
end

contract hardware_quiesce
    inputs    none
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 192
    stack_net 0
end

contract hardware_init
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 512
    stack_net 0
end

contract bind_active_handles
    inputs    none
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract unbind_active_handles
    inputs    none
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract send_handover_msg
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

contract transmit_frame
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 320
    stack_net 0
end

contract poll_receive
    inputs    abi.arg0
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

contract handle_client_request
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 576
    stack_net 0
end

contract handle_handover_control
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 896
    stack_net 0
end

contract wait_for_activate
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 896
    stack_net 0
end

contract _start
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 1024
    stack_net 0
end

region rodata, alloc, align=8
    emit crc.rodata
end

region text, exec, align=16

    // sleep_ns(arg0=delta_ns) — tickless 0%-CPU bounded sleep on unbound g_sleep_port
    align 4
    sleep_ns:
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

    // read_reg32(arg0=reg_off) -> ret0=u32
    align 4
    read_reg32:
        do
            let a0 @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, align 16
                addr @t0, g_bar0_va
                t0 = mem64[t0]
                t0 += a0
                invoke drv.mmio_barrier
                r0:32 = mem32[t0]
                invoke drv.mmio_barrier
            end
            ret
        end

    // write_reg32(arg0=reg_off, arg1=val32)
    align 4
    write_reg32:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0
            frame save abi.lr, align 16
                addr @t0, g_bar0_va
                t0 = mem64[t0]
                t0 += a0
                invoke drv.mmio_barrier
                mem32[t0] = a1:32
                invoke drv.mmio_barrier
            end
            ret
        end

    // classify_device_id(arg0=dev_id) -> (ret0=supported, ret1=is_igc)
    align 4
    classify_device_id:
        do
            let dev @ abi.arg0, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            // 82576 family (igb)
            movi @t0, DEV_82576_COPPER
            if dev == t0 then
                goto .igb
            end
            movi @t0, DEV_82576_FIBER
            if dev == t0 then
                goto .igb
            end
            movi @t0, DEV_82576_SERDES
            if dev == t0 then
                goto .igb
            end
            movi @t0, DEV_82576_QUAD_COPPER
            if dev == t0 then
                goto .igb
            end
            movi @t0, DEV_82576_NS
            if dev == t0 then
                goto .igb
            end
            movi @t0, DEV_82576_SERDES_QUAD
            if dev == t0 then
                goto .igb
            end
            movi @t0, DEV_82576_NS_SERDES
            if dev == t0 then
                goto .igb
            end
            movi @t0, DEV_82576_QUAD_ET2
            if dev == t0 then
                goto .igb
            end

            // I350 family: 0x1521..0x1524 (igb)
            movi @t0, DEV_I350_MIN
            if dev >=u t0 then
                movi @t0, DEV_I350_MAX
                if dev <=u t0 then
                    goto .igb
                end
            end

            // I210 / I211 family (igb)
            movi @t0, DEV_I210_COPPER
            if dev == t0 then
                goto .igb
            end
            movi @t0, DEV_I210_RANGE_MIN
            if dev >=u t0 then
                movi @t0, DEV_I210_RANGE_MAX
                if dev <=u t0 then
                    goto .igb
                end
            end
            movi @t0, DEV_I210_COPPER_FLASHL
            if dev == t0 then
                goto .igb
            end
            movi @t0, DEV_I210_SERDES_FLASHL
            if dev == t0 then
                goto .igb
            end

            // I225 family (2.5GbE igc)
            movi @t0, DEV_I225_LM
            if dev == t0 then
                goto .igc
            end
            movi @t0, DEV_I225_V
            if dev == t0 then
                goto .igc
            end
            movi @t0, DEV_I225_IT
            if dev == t0 then
                goto .igc
            end
            movi @t0, DEV_I225_K
            if dev == t0 then
                goto .igc
            end
            movi @t0, DEV_I225_K2
            if dev == t0 then
                goto .igc
            end
            movi @t0, DEV_I225_LMVP
            if dev == t0 then
                goto .igc
            end
            movi @t0, DEV_I225_V2
            if dev == t0 then
                goto .igc
            end
            movi @t0, DEV_I225_BLANK_NVM
            if dev == t0 then
                goto .igc
            end
            movi @t0, DEV_I225_I
            if dev == t0 then
                goto .igc
            end

            // I226 family: 0x125B..0x125F, 0x5504, 0x5505 (2.5GbE igc)
            movi @t0, DEV_I226_MIN
            if dev >=u t0 then
                movi @t0, DEV_I226_MAX
                if dev <=u t0 then
                    goto .igc
                end
            end
            movi @t0, DEV_I226_K
            if dev == t0 then
                goto .igc
            end
            movi @t0, DEV_I226_IT2
            if dev == t0 then
                goto .igc
            end

            r0 = 0
            r1 = 0
            ret

        .igb:
            r0 = 1
            r1 = 0
            ret

        .igc:
            r0 = 1
            r1 = 1
            ret
        end

    // read_eeprom_word(arg0=word_addr) -> (ret0=u16, ret1=err)
    align 4
    read_eeprom_word:
        do
            let polls @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, align 16
                a1 := a0
                a1 <<= 2
                a1 |= EERD_START
                a0 = REG_EERD
                invoke write_reg32

                movi @polls, 20000
                while polls ~= 0 do
                    a0 = REG_EERD
                    invoke read_reg32
                    t0 := r0
                    t0 &= EERD_DONE
                    if t0 ~= 0 then
                        r0 >>= 16
                        r0 &= 0xFFFF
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

    // phy_sem_acquire() -> ret0=1 if SW_FW_SYNC PHY semaphore acquired, 0 if timed out (non-fatal on virtual PHYs)
    align 4
    phy_sem_acquire:
        do
            let tries @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, align 16
                // Try acquiring SWSM.SWESMBI (bit 1) with bounded polls
                tries = 100
                while tries ~= 0 do
                    movi @a0, REG_SWSM
                    invoke read_reg32
                    a1 := r0
                    a1 |= SWSM_SWESMBI
                    movi @a0, REG_SWSM
                    invoke write_reg32
                    movi @a0, REG_SWSM
                    invoke read_reg32
                    r0 &= SWSM_SWESMBI
                    if r0 ~= 0 then
                        break
                    end
                    tries -= 1
                end
                if tries == 0 then
                    r0 = 0
                    goto .done
                end

                // Check SW_FW_SYNC for SW/FW PHY ownership
                movi @a0, REG_SW_FW_SYNC
                invoke read_reg32
                t0 := r0
                movi @t1, SWFW_PHY_MASK
                t0 &= t1
                if t0 == 0 then
                    a1 := r0
                    a1 |= SWFW_SW_PHY_SM
                    movi @a0, REG_SW_FW_SYNC
                    invoke write_reg32
                    tries = 1
                else
                    tries = 0
                end

                // Release SWSM.SWESMBI
                movi @a0, REG_SWSM
                invoke read_reg32
                movi @t0, 0xFFFFFFFD
                a1 := r0
                a1 &= t0
                movi @a0, REG_SWSM
                invoke write_reg32

                r0 := tries
            .done:
            end
            ret
        end

    // phy_sem_release() — releases SW_FW_SYNC.SW_PHY_SM
    align 4
    phy_sem_release:
        do
            let tries @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, align 16
                tries = 100
                while tries ~= 0 do
                    movi @a0, REG_SWSM
                    invoke read_reg32
                    a1 := r0
                    a1 |= SWSM_SWESMBI
                    movi @a0, REG_SWSM
                    invoke write_reg32
                    movi @a0, REG_SWSM
                    invoke read_reg32
                    r0 &= SWSM_SWESMBI
                    if r0 ~= 0 then
                        break
                    end
                    tries -= 1
                end

                movi @a0, REG_SW_FW_SYNC
                invoke read_reg32
                movi @t0, 0xFFFFFFFD
                a1 := r0
                a1 &= t0
                movi @a0, REG_SW_FW_SYNC
                invoke write_reg32

                movi @a0, REG_SWSM
                invoke read_reg32
                movi @t0, 0xFFFFFFFD
                a1 := r0
                a1 &= t0
                movi @a0, REG_SWSM
                invoke write_reg32
            end
            ret
        end

    // phy_read(arg0=phy_reg) -> (ret0=val16, ret1=err) — SW_FW_SYNC + MDIC PHYADD=1 read
    align 4
    phy_read:
        do
            let reg_s @ abi.s0, held_s @ abi.s1, polls @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                reg_s := a0
                reg_s &= 0x1F

                invoke phy_sem_acquire
                held_s := r0

                a1 := reg_s
                a1 <<= 16
                movi @t0, MDIC_OP_READ | MDIC_PHYADD_1
                a1 |= t0
                a0 = REG_MDIC
                invoke write_reg32

                movi @polls, 10000
                while polls ~= 0 do
                    a0 = REG_MDIC
                    invoke read_reg32
                    t0 := r0
                    movi @t1, MDIC_READY
                    t0 &= t1
                    if t0 ~= 0 then
                        t0 := r0
                        movi @t1, MDIC_ERROR
                        t0 &= t1
                        if t0 ~= 0 then
                            reg_s = 0
                            polls = err.ERR_IO
                        else
                            reg_s := r0
                            reg_s &= 0xFFFF
                            polls = err.OK
                        end
                        goto .release
                    end
                    polls -= 1
                end
                reg_s = 0
                polls = err.ERR_TIMED_OUT

            .release:
                if held_s ~= 0 then
                    invoke phy_sem_release
                end
                r0 := reg_s
                r1 := polls
            end
            ret
        end

    // phy_write(arg0=phy_reg, arg1=val16) -> ret0=err — SW_FW_SYNC + MDIC PHYADD=1 write
    align 4
    phy_write:
        do
            let reg_s @ abi.s0, val_s @ abi.s1, held_s @ abi.s2, polls @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                reg_s := a0
                reg_s &= 0x1F
                val_s := a1
                val_s &= 0xFFFF

                invoke phy_sem_acquire
                held_s := r0

                a1 := reg_s
                a1 <<= 16
                a1 |= val_s
                movi @t0, MDIC_OP_WRITE | MDIC_PHYADD_1
                a1 |= t0
                a0 = REG_MDIC
                invoke write_reg32

                movi @polls, 10000
                while polls ~= 0 do
                    a0 = REG_MDIC
                    invoke read_reg32
                    t0 := r0
                    movi @t1, MDIC_READY
                    t0 &= t1
                    if t0 ~= 0 then
                        t0 := r0
                        movi @t1, MDIC_ERROR
                        t0 &= t1
                        if t0 ~= 0 then
                            polls = err.ERR_IO
                        else
                            polls = err.OK
                        end
                        goto .release
                    end
                    polls -= 1
                end
                polls = err.ERR_TIMED_OUT

            .release:
                if held_s ~= 0 then
                    invoke phy_sem_release
                end
                r0 := polls
            end
            ret
        end

    // read_link_status() -> (ret0=link_up, ret1=speed_mbps)
    // Detects 10/100/1000 Mbps via STATUS[7:6] and 2500 Mbps via STATUS bit 10 on I225/I226 (igc).
    align 4
    read_link_status:
        do
            let a0 @ abi.arg0, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, align 16
                a0 = REG_STATUS
                invoke read_reg32
                t0 := r0
                t0 &= STATUS_LU
                if t0 == 0 then
                    r0 = 0
                    r1 = 0
                    addr @t0, g_link_speed_mbps
                    mem64[t0] = r1
                    goto .done
                end

                // Check I225/I226 2.5G link speed (STATUS bit 10)
                addr @t0, g_is_igc
                t0 = mem64[t0]
                if t0 ~= 0 then
                    t1 := r0
                    movi @t0, STATUS_SPEED_2500
                    t1 &= t0
                    if t1 ~= 0 then
                        r0 = 1
                        movi @r1, 2500
                        addr @t0, g_link_speed_mbps
                        mem64[t0] = r1
                        goto .done
                    end
                end

                t1 := r0
                t1 >>= STATUS_SPEED_SHIFT
                t1 &= STATUS_SPEED_MASK
                if t1 == 0 then
                    r1 = 10
                elseif t1 == 1 then
                    r1 = 100
                else
                    movi @r1, 1000
                end
                r0 = 1
                addr @t0, g_link_speed_mbps
                mem64[t0] = r1
            .done:
            end
            ret
        end

    // ack_irq() — clears MSI-X EICR + re-arms EIMS (x86_64) or clears legacy ICR (aarch64), then acks kernel IRQ
    align 4
    ack_irq:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0
            frame save abi.lr, align 16
                addr @t0, g_bar0_va
                t0 = mem64[t0]
                if t0 ~= 0 then
                    addr @t0, g_msix_mode
                    t0 = mem64[t0]
                    if t0 ~= 0 then
                        movi @a0, REG_EICR
                        invoke read_reg32
                        movi @a0, REG_EIMS
                        movi @a1, EIMS_VEC0_OTHER
                        invoke write_reg32
                    else
                        movi @a0, REG_ICR
                        invoke read_reg32
                    end
                end
                movi @a0, drv.H_DRV_PCI
                invoke drv.pci_irq_ack
            end
            ret
        end

    // hardware_quiesce() — masks IMC/EIMC, disables queues/RX/TX, clears DRV_LOAD, GIO master disable, CTRL.RST
    align 4
    hardware_quiesce:
        do
            let i_s @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, align 16
                addr @t0, g_bar0_va
                t0 = mem64[t0]
                if t0 == 0 then
                    goto .done
                end

                // Mask all legacy & extended interrupts
                movi @a0, REG_IMC
                movi @a1, 0xFFFFFFFF
                invoke write_reg32
                movi @a0, REG_EIMC
                movi @a1, 0xFFFFFFFF
                invoke write_reg32

                // Disable RX/TX engines and queues
                a0 = REG_RCTL
                a1 = 0
                invoke write_reg32
                a0 = REG_TCTL
                a1 = 0
                invoke write_reg32
                movi @a0, REG_RXDCTL0
                a1 = 0
                invoke write_reg32
                movi @a0, REG_TXDCTL0
                a1 = 0
                invoke write_reg32

                // Clear pending causes
                movi @a0, REG_ICR
                invoke read_reg32
                movi @a0, REG_EICR
                invoke read_reg32

                // Clear CTRL_EXT.DRV_LOAD before reset/handover
                a0 = REG_CTRL_EXT
                invoke read_reg32
                movi @t0, CTRL_EXT_DRV_LOAD_CLR
                a1 := r0
                a1 &= t0
                a0 = REG_CTRL_EXT
                invoke write_reg32

                // GIO Master Disable handshake: CTRL |= (1<<2), poll STATUS.GIO_MASTER_EN (1<<19) == 0
                a0 = REG_CTRL
                invoke read_reg32
                a1 := r0
                a1 |= CTRL_GIO_MASTER_DIS
                a0 = REG_CTRL
                invoke write_reg32

                i_s = 100
                while i_s ~= 0 do
                    a0 = REG_STATUS
                    invoke read_reg32
                    movi @t0, STATUS_GIO_MASTER_EN
                    r0 &= t0
                    if r0 == 0 then
                        break
                    end
                    movi @a0, SLEEP_STEP_NS
                    invoke sleep_ns
                    i_s -= 1
                end

                // Issue CTRL.RST (1<<26) & wait >= 1 ms
                a0 = REG_CTRL
                invoke read_reg32
                a1 := r0
                movi @t0, CTRL_RST
                a1 |= t0
                a0 = REG_CTRL
                invoke write_reg32

                movi @a0, RESET_WAIT_NS
                invoke sleep_ns

                i_s = 100
                while i_s ~= 0 do
                    a0 = REG_CTRL
                    invoke read_reg32
                    movi @t0, CTRL_RST
                    r0 &= t0
                    if r0 == 0 then
                        break
                    end
                    movi @a0, SLEEP_STEP_NS
                    invoke sleep_ns
                    i_s -= 1
                end

                // Ensure CTRL_EXT.DRV_LOAD stays cleared & interrupts stay masked
                a0 = REG_CTRL_EXT
                invoke read_reg32
                movi @t0, CTRL_EXT_DRV_LOAD_CLR
                a1 := r0
                a1 &= t0
                a0 = REG_CTRL_EXT
                invoke write_reg32

                movi @a0, REG_IMC
                movi @a1, 0xFFFFFFFF
                invoke write_reg32
                movi @a0, REG_EIMC
                movi @a1, 0xFFFFFFFF
                invoke write_reg32
                movi @a0, REG_ICR
                invoke read_reg32
                movi @a0, REG_EICR
                invoke read_reg32
            .done:
            end
            ret
        end

    // hardware_init() -> ret0=err
    align 4
    hardware_init:
        do
            let i_s @ abi.s0, mac_lo @ abi.s1, mac_hi @ abi.s2, rva @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(w1_s: u64, w2_s: u64, tmp_iova: u64), align 16
                // 1. Validate Intel igb/igc PCI vendor & device ID, then claim raw PCIe ownership
                movi @a0, drv.H_DRV_PCI
                a1 = pci.CFG_VENDOR_ID
                invoke drv.pci_cfg_read32
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                t0 := r0
                t0 &= 0xFFFF
                movi @t1, PCI_VENDOR_INTEL
                if t0 ~= t1 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end
                a0 := r0
                a0 >>= 16
                a0 &= 0xFFFF
                addr @t0, g_dev_id
                mem64[t0] = a0
                invoke classify_device_id
                if r0 == 0 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end
                addr @t0, g_is_igc
                mem64[t0] = r1

                movi @a0, drv.H_DRV_PCI
                invoke drv.pci_claim_raw
                if r0 ~= err.OK then
                    goto .done
                end

                // 2. Map BAR0 UC MMIO once
                addr @t0, g_bar0_va
                t0 = mem64[t0]
                if t0 == 0 then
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
                    addr @t0, g_bar0_va
                    mem64[t0] = r0
                end

                // 3. Enable PCI MEM_SPACE | BUS_MASTER (preserving MSI-X INTX_DISABLE on x86_64; clearing on aarch64)
                movi @a0, drv.H_DRV_PCI
                a1 = pci.CFG_COMMAND
                invoke drv.pci_cfg_read32
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                a2 := r0
                a2 &= 0xFFFF
                a2 |= pci.CMD_MEM_SPACE | pci.CMD_BUS_MASTER
                t0 = drv.DRV_IS_ARM64
                if t0 ~= 0 then
                    movi @t1, 0xFFFFFBFF
                    a2 &= t1
                end
                movi @a0, drv.H_DRV_PCI
                a1 = pci.CFG_COMMAND
                invoke drv.pci_cfg_write32
                if r0 ~= err.OK then
                    goto .done
                end

                // Inspect PCI Command bit 10 (INTX_DISABLE) to select MSI-X vs Legacy INTx interrupt mode
                movi @a0, drv.H_DRV_PCI
                a1 = pci.CFG_COMMAND
                invoke drv.pci_cfg_read32
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                r0 &= pci.CMD_INTX_DISABLE
                addr @t0, g_msix_mode
                if r0 ~= 0 then
                    t1 = 1
                else
                    t1 = 0
                end
                mem64[t0] = t1

                // 4. Mask all interrupts, stop RX/TX, GIO_MASTER_DISABLE handshake, CTRL.RST & EECD.AUTO_RD
                movi @a0, REG_IMC
                movi @a1, 0xFFFFFFFF
                invoke write_reg32
                movi @a0, REG_EIMC
                movi @a1, 0xFFFFFFFF
                invoke write_reg32
                movi @a0, REG_ICR
                invoke read_reg32
                movi @a0, REG_EICR
                invoke read_reg32

                a0 = REG_RCTL
                a1 = 0
                invoke write_reg32
                a0 = REG_TCTL
                a1 = 0
                invoke write_reg32

                // GIO Master Disable handshake
                a0 = REG_CTRL
                invoke read_reg32
                a1 := r0
                a1 |= CTRL_GIO_MASTER_DIS
                a0 = REG_CTRL
                invoke write_reg32

                i_s = 100
                while i_s ~= 0 do
                    a0 = REG_STATUS
                    invoke read_reg32
                    movi @t0, STATUS_GIO_MASTER_EN
                    r0 &= t0
                    if r0 == 0 then
                        break
                    end
                    movi @a0, SLEEP_STEP_NS
                    invoke sleep_ns
                    i_s -= 1
                end

                // Issue global software reset CTRL.RST (1<<26)
                a0 = REG_CTRL
                invoke read_reg32
                a1 := r0
                movi @t0, CTRL_RST
                a1 |= t0
                a0 = REG_CTRL
                invoke write_reg32

                movi @a0, RESET_WAIT_NS
                invoke sleep_ns

                // Wait for CTRL.RST == 0
                i_s = 100
                while i_s ~= 0 do
                    a0 = REG_CTRL
                    invoke read_reg32
                    movi @t0, CTRL_RST
                    r0 &= t0
                    if r0 == 0 then
                        break
                    end
                    movi @a0, SLEEP_STEP_NS
                    invoke sleep_ns
                    i_s -= 1
                end
                if i_s == 0 then
                    r0 = err.ERR_TIMED_OUT
                    goto .done
                end

                // Wait for EECD.AUTO_RD (1<<9) == 1 (bounded; non-fatal for flashless variants)
                i_s = 50
                while i_s ~= 0 do
                    a0 = REG_EECD
                    invoke read_reg32
                    movi @t0, EECD_AUTO_RD
                    r0 &= t0
                    if r0 ~= 0 then
                        break
                    end
                    movi @a0, SLEEP_STEP_NS
                    invoke sleep_ns
                    i_s -= 1
                end

                // Re-mask interrupts after reset
                movi @a0, REG_IMC
                movi @a1, 0xFFFFFFFF
                invoke write_reg32
                movi @a0, REG_EIMC
                movi @a1, 0xFFFFFFFF
                invoke write_reg32
                movi @a0, REG_ICR
                invoke read_reg32
                movi @a0, REG_EICR
                invoke read_reg32

                // 5. Assert CTRL_EXT.DRV_LOAD (1<<28) & CTRL.SLU (1<<6)
                a0 = REG_CTRL_EXT
                invoke read_reg32
                a1 := r0
                movi @t0, CTRL_EXT_DRV_LOAD
                a1 |= t0
                a0 = REG_CTRL_EXT
                invoke write_reg32

                a0 = REG_CTRL
                invoke read_reg32
                movi @t0, CTRL_KEEP_MASK
                r0 &= t0
                r0 |= CTRL_SLU
                a1 := r0
                a0 = REG_CTRL
                invoke write_reg32

                // 6. Read hardware MAC from RAL0/RAH0 (with EERD fallback), program RAL0 & RAH0 | AV
                movi @a0, REG_RAL0
                invoke read_reg32
                mac_lo := r0
                movi @a0, REG_RAH0
                invoke read_reg32
                mac_hi := r0
                mac_hi &= 0xFFFF

                t0 := mac_lo
                t0 |= mac_hi
                if t0 ~= 0 then
                    movi @t1, 0xFFFFFFFF
                    if mac_lo ~= t1 then
                        goto .mac_ready
                    end
                    movi @t1, 0xFFFF
                    if mac_hi ~= t1 then
                        goto .mac_ready
                    end
                end

                a0 = 0
                invoke read_eeprom_word
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                mac_lo := r0
                a0 = 1
                invoke read_eeprom_word
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                mem64[stack + frame.w1_s] = r0
                a0 = 2
                invoke read_eeprom_word
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                mem64[stack + frame.w2_s] = r0

                t0 = mem64[stack + frame.w1_s]
                t0 <<= 16
                mac_lo |= t0
                mac_hi = mem64[stack + frame.w2_s]

            .mac_ready:
                movi @a0, REG_RAL0
                a1 := mac_lo
                invoke write_reg32
                movi @a0, REG_RAH0
                a1 := mac_hi
                movi @t0, RAH_AV
                a1 |= t0
                invoke write_reg32

                addr @t0, g_mac
                mem32[t0 + 0] = mac_lo:32
                mem16[t0 + 4] = mac_hi

                // 7. Clear Multicast Table Array (128 dwords at 0x5200)
                i_s = 0
                while i_s <u MTA_DWORDS do
                    movi @a0, REG_MTA
                    t0 := i_s
                    t0 <<= 2
                    a0 += t0
                    a1 = 0
                    invoke write_reg32
                    i_s += 1
                end

                // 8. Configure I225 / I226 (igc) packet buffer sizing & single-queue MRQC
                addr @t0, g_is_igc
                t0 = mem64[t0]
                if t0 ~= 0 then
                    movi @a0, REG_RXPBSIZE
                    movi @a1, IGC_RXPBSIZE_INIT
                    invoke write_reg32
                    movi @a0, REG_TXPBSIZE
                    movi @a1, IGC_TXPBSIZE_INIT
                    invoke write_reg32
                    movi @a0, REG_MRQC
                    a1 = 0
                    invoke write_reg32
                end

                // 9. Non-fatal PHY BMSR probe + BMCR auto-negotiation kick via SW_FW_SYNC + MDIC (PHYADD=1)
                a0 = PHY_REG_BMSR
                invoke phy_read
                if r1 == err.OK then
                    addr @t0, g_phy_bmsr
                    mem64[t0] = r0
                end
                a0 = PHY_REG_BMCR
                movi @a1, BMCR_AUTONEG_1000_FD
                invoke phy_write

                // 10. Allocate (or zero-reuse on RESUME_LOCAL) IOMMU-safe DMA rings & 128 KiB packet pools
                addr @t0, g_rxr_va
                a0 = mem64[t0]
                if a0 == 0 then
                    movi @a0, drv.H_DRV_PCI
                    movi @a1, typ.PAGE_SIZE
                    a2 = devt.DMA_DIR_BIDIR
                    addr @a3, g_rxr_vmo
                    addr @a4, g_rxr_dma
                    addr @a5, g_rxr_iova
                    invoke drv.dmabuf_alloc
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    addr @t0, g_rxr_va
                    mem64[t0] = r0
                else
                    movi @a1, typ.PAGE_SIZE
                    invoke mem.zero
                end

                addr @t0, g_txr_va
                a0 = mem64[t0]
                if a0 == 0 then
                    movi @a0, drv.H_DRV_PCI
                    movi @a1, typ.PAGE_SIZE
                    a2 = devt.DMA_DIR_BIDIR
                    addr @a3, g_txr_vmo
                    addr @a4, g_txr_dma
                    addr @a5, g_txr_iova
                    invoke drv.dmabuf_alloc
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    addr @t0, g_txr_va
                    mem64[t0] = r0
                else
                    movi @a1, typ.PAGE_SIZE
                    invoke mem.zero
                end

                addr @t0, g_rxb_va
                a0 = mem64[t0]
                if a0 == 0 then
                    movi @a0, drv.H_DRV_PCI
                    movi @a1, BUF_POOL_BYTES
                    a2 = devt.DMA_DIR_FROM_DEV
                    addr @a3, g_rxb_vmo
                    addr @a4, g_rxb_dma
                    addr_stack @a5, frame.tmp_iova
                    invoke drv.dmabuf_alloc
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    addr @t0, g_rxb_va
                    mem64[t0] = r0

                    // Resolve all 32 physical/IOMMU page IOVAs into 64 x 2 KiB RX slots
                    i_s = 0
                    while i_s <u BUF_PAGES do
                        movi @a0, drv.H_DRV_PCI
                        addr @t0, g_rxb_dma
                        a1 = mem64[t0]
                        a2 := i_s
                        invoke drv.dmabuf_page_iova
                        if r1 ~= err.OK then
                            r0 := r1
                            goto .done
                        end
                        t0 := i_s
                        t0 <<= 1
                        addr @t1, g_rx_iova
                        mem64[t1 + t0 * 8] = r0
                        a0 := r0
                        a0 += BUF_SIZE
                        t0 += 1
                        mem64[t1 + t0 * 8] = a0
                        i_s += 1
                    end
                else
                    movi @a1, BUF_POOL_BYTES
                    invoke mem.zero
                end

                addr @t0, g_txb_va
                a0 = mem64[t0]
                if a0 == 0 then
                    movi @a0, drv.H_DRV_PCI
                    movi @a1, BUF_POOL_BYTES
                    a2 = devt.DMA_DIR_TO_DEV
                    addr @a3, g_txb_vmo
                    addr @a4, g_txb_dma
                    addr_stack @a5, frame.tmp_iova
                    invoke drv.dmabuf_alloc
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    addr @t0, g_txb_va
                    mem64[t0] = r0

                    // Resolve all 32 physical/IOMMU page IOVAs into 64 x 2 KiB TX slots
                    i_s = 0
                    while i_s <u BUF_PAGES do
                        movi @a0, drv.H_DRV_PCI
                        addr @t0, g_txb_dma
                        a1 = mem64[t0]
                        a2 := i_s
                        invoke drv.dmabuf_page_iova
                        if r1 ~= err.OK then
                            r0 := r1
                            goto .done
                        end
                        t0 := i_s
                        t0 <<= 1
                        addr @t1, g_tx_iova
                        mem64[t1 + t0 * 8] = r0
                        a0 := r0
                        a0 += BUF_SIZE
                        t0 += 1
                        mem64[t1 + t0 * 8] = a0
                        i_s += 1
                    end
                else
                    movi @a1, BUF_POOL_BYTES
                    invoke mem.zero
                end

                // Populate all 64 Advanced RX descriptors (Read format: pkt_addr=iova, hdr_addr=0)
                addr @t0, g_rxb_dma
                a0 = mem64[t0]
                a1 = 0
                movi @a2, BUF_POOL_BYTES
                a3 = devt.DMA_SYNC_FOR_CPU
                invoke drv.dmabuf_sync

                addr @t0, g_rxr_va
                rva = mem64[t0]
                i_s = 0
                while i_s <u NRX do
                    addr @t0, g_rx_iova
                    t1 = mem64[t0 + i_s * 8]
                    t0 := i_s
                    t0 <<= 4
                    t0 += rva
                    mem64[t0 + AdvRxReadDesc.pkt_addr] = t1
                    a0 = 0
                    mem64[t0 + AdvRxReadDesc.hdr_addr] = a0
                    i_s += 1
                end

                addr @t0, g_rxr_dma
                a0 = mem64[t0]
                a1 = 0
                a2 = RING_BYTES
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke drv.dmabuf_sync

                addr @t0, g_txr_dma
                a0 = mem64[t0]
                a1 = 0
                a2 = RING_BYTES
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke drv.dmabuf_sync

                // 11. Program RX Queue 0 (0xC000): RDBAL/H, RDLEN, SRRCTL, RDH=0, RDT=0, RXDCTL -> poll ENABLE -> RLPML/RXCSUM/RCTL -> RDT=63
                addr @t0, g_rxr_iova
                rva = mem64[t0]
                movi @a0, REG_RDBAL0
                a1 := rva
                movi @t0, 0xFFFFFFFF
                a1 &= t0
                invoke write_reg32
                movi @a0, REG_RDBAH0
                a1 := rva
                a1 >>= 32
                invoke write_reg32
                movi @a0, REG_RDLEN0
                a1 = RING_BYTES
                invoke write_reg32
                movi @a0, REG_SRRCTL0
                movi @a1, SRRCTL_INIT
                invoke write_reg32
                movi @a0, REG_RDH0
                a1 = 0
                invoke write_reg32
                movi @a0, REG_RDT0
                a1 = 0
                invoke write_reg32

                movi @a0, REG_RXDCTL0
                movi @a1, RXDCTL_INIT
                invoke write_reg32

                i_s = 100
                while i_s ~= 0 do
                    movi @a0, REG_RXDCTL0
                    invoke read_reg32
                    movi @t0, RXDCTL_ENABLE
                    r0 &= t0
                    if r0 ~= 0 then
                        break
                    end
                    movi @a0, SLEEP_STEP_NS
                    invoke sleep_ns
                    i_s -= 1
                end
                if i_s == 0 then
                    r0 = err.ERR_TIMED_OUT
                    goto .done
                end

                movi @a0, REG_RLPML
                movi @a1, RLPML_INIT
                invoke write_reg32
                movi @a0, REG_RXCSUM
                movi @a1, RXCSUM_INIT
                invoke write_reg32
                a0 = REG_RCTL
                movi @a1, RCTL_INIT
                invoke write_reg32
                movi @a0, REG_RDT0
                a1 = NRX - 1
                invoke write_reg32

                // 12. Program TX Queue 0 (0xE000): TDBAL/H, TDLEN, TDH=0, TDT=0, TIPG, TXDCTL -> poll ENABLE -> TCTL
                addr @t0, g_txr_iova
                rva = mem64[t0]
                movi @a0, REG_TDBAL0
                a1 := rva
                movi @t0, 0xFFFFFFFF
                a1 &= t0
                invoke write_reg32
                movi @a0, REG_TDBAH0
                a1 := rva
                a1 >>= 32
                invoke write_reg32
                movi @a0, REG_TDLEN0
                a1 = RING_BYTES
                invoke write_reg32
                movi @a0, REG_TDH0
                a1 = 0
                invoke write_reg32
                movi @a0, REG_TDT0
                a1 = 0
                invoke write_reg32
                a0 = REG_TIPG
                movi @a1, TIPG_INIT
                invoke write_reg32

                movi @a0, REG_TXDCTL0
                movi @a1, TXDCTL_INIT
                invoke write_reg32

                i_s = 100
                while i_s ~= 0 do
                    movi @a0, REG_TXDCTL0
                    invoke read_reg32
                    movi @t0, TXDCTL_ENABLE
                    r0 &= t0
                    if r0 ~= 0 then
                        break
                    end
                    movi @a0, SLEEP_STEP_NS
                    invoke sleep_ns
                    i_s -= 1
                end
                if i_s == 0 then
                    r0 = err.ERR_TIMED_OUT
                    goto .done
                end

                a0 = REG_TCTL
                movi @a1, TCTL_INIT
                invoke write_reg32

                t0 = 0
                addr @t1, g_rx_cur
                mem32[t1] = t0:32
                addr @t1, g_tx_tail
                mem32[t1] = t0:32

                // 13. Dual-mode interrupt setup: MSI-X on x86_64 (INTX_DISABLE=1) or Legacy INTx on aarch64 (INTX_DISABLE=0)
                addr @t0, g_msix_mode
                t0 = mem64[t0]
                if t0 ~= 0 then
                    movi @a0, REG_GPIE
                    movi @a1, GPIE_MSIX_INIT
                    invoke write_reg32
                    movi @a0, REG_IVAR0
                    movi @a1, IVAR_Q0_VEC0
                    invoke write_reg32
                    movi @a0, REG_IVAR_MISC
                    movi @a1, IVAR_Q0_VEC0
                    invoke write_reg32
                    movi @a0, REG_EITR0
                    movi @a1, EITR_INIT
                    invoke write_reg32
                    movi @a0, REG_EIAC
                    a1 = 1
                    invoke write_reg32
                    movi @a0, REG_EICR
                    invoke read_reg32
                    movi @a0, REG_EIMS
                    movi @a1, EIMS_VEC0_OTHER
                    invoke write_reg32
                else
                    movi @a0, REG_GPIE
                    a1 = 0
                    invoke write_reg32
                    movi @a0, REG_EITR0
                    movi @a1, EITR_INIT
                    invoke write_reg32
                    movi @a0, REG_ICR
                    invoke read_reg32
                    movi @a0, REG_IMS
                    movi @a1, IMS_INTX_MASK
                    invoke write_reg32
                end

                invoke ack_irq

                // Wait (bounded, tickless, non-fatal if unplugged) for post-reset PHY link-up (STATUS.LU)
                i_s = 200
                while i_s ~= 0 do
                    invoke read_link_status
                    if r0 ~= 0 then
                        break
                    end
                    movi @a0, LINK_POLL_STEP_NS
                    invoke sleep_ns
                    i_s -= 1
                end

                r0 = err.OK
            .done:
            end
            ret
        end

    align 4
    bind_active_handles:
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
            end
            ret
        end

    align 4
    unbind_active_handles:
        do
            let pt_s @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, t0 @ abi.t0
            frame save abi.lr, abi.s0, align 16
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

    // send_handover_msg(arg0=op, arg1=epoch, arg2=aux, arg3=opt_vmo_h) -> ret0=err
    align 4
    send_handover_msg:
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

    // transmit_frame(arg0=frame_va, arg1=frame_len) -> ret0=err
    // Populates 16-byte Advanced TX Data Descriptor, rings TDT0, waits for DD (bit 0 at +0x0C).
    align 4
    transmit_frame:
        do
            let idx_s @ abi.s0, flen_s @ abi.s1, desc_s @ abi.s2, t0_s @ abi.s3, spins @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                flen_s := a1
                addr @t0, g_tx_tail
                idx_s:32 = mem32[t0]
                idx_s &= RING_MASK

                // Copy frame into TX staging buffer slot idx_s * 2048 & sync FOR_DEV
                t0 := idx_s
                t0 <<= 11
                addr @t1, g_txb_va
                a1 := a0                                // src = frame_va
                a0 = mem64[t1]
                a0 += t0                                // dst = g_txb_va + idx * 2048
                a2 := flen_s
                invoke mem.copy

                addr @t0, g_txb_dma
                a0 = mem64[t0]
                a1 := idx_s
                a1 <<= 11
                a2 := flen_s
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke drv.dmabuf_sync

                // Populate 16-byte Advanced TX Data Descriptor
                addr @t0, g_txr_va
                desc_s = mem64[t0]
                t1 := idx_s
                t1 <<= 4
                desc_s += t1
                addr @t0, g_tx_iova
                t1 = mem64[t0 + idx_s * 8]
                mem64[desc_s + AdvTxDataDesc.buffer_addr] = t1

                t0 := flen_s
                t0 &= 0xFFFF
                movi @t1, TXD_ADV_CMD_FLAGS
                t0 |= t1
                mem32[desc_s + AdvTxDataDesc.cmd_type_len] = t0:32

                t0 := flen_s
                t0 <<= 14
                mem32[desc_s + AdvTxDataDesc.olinfo_status] = t0:32

                addr @t0, g_txr_dma
                a0 = mem64[t0]
                a1 = 0
                a2 = RING_BYTES
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke drv.dmabuf_sync
                invoke drv.mmio_barrier

                // Advance TDT0 to trigger hardware DMA
                a1 := idx_s
                a1 += 1
                a1 &= RING_MASK
                addr @t0, g_tx_tail
                mem32[t0] = a1:32
                movi @a0, REG_TDT0
                invoke write_reg32

                // Wait for DD (bit 0 at +0x0C) with ARM64 DMA sync FOR_CPU & tickless Port-sleep fallback
                a0 = sc.SYS_CLOCK_MONOTONIC
                a1 = 0
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                t0_s := r0
                spins = 0

                while spins <u 1000 do
                    addr @t0, g_txr_dma
                    a0 = mem64[t0]
                    a1 = 0
                    a2 = RING_BYTES
                    a3 = devt.DMA_SYNC_FOR_CPU
                    invoke drv.dmabuf_sync
                    invoke drv.mmio_barrier

                    t0:32 = mem32[desc_s + AdvTxDataDesc.olinfo_status]
                    t0 &= DESC_STAT_DD
                    if t0 ~= 0 then
                        invoke ack_irq
                        r0 = err.OK
                        goto .done
                    end

                    spins += 1
                    if spins <=u 16 then
                        if_arch x86
                            pause
                        elseif_arch aarch64
                            yield
                        end
                    else
                        a0 = sc.SYS_CLOCK_MONOTONIC
                        a1 = 0
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                        t0 := r0
                        t0 -= t0_s
                        movi @t1, TX_TIMEOUT_NS
                        if t0 >=u t1 then
                            r0 = err.ERR_TIMED_OUT
                            goto .done
                        end
                        movi @a0, SLEEP_STEP_NS
                        invoke sleep_ns
                    end
                end
                r0 = err.ERR_TIMED_OUT
            .done:
            end
            ret
        end

    // poll_receive(arg0=out_frame_va) -> (ret0=rx_len, ret1=err)
    // Inspects 16-byte Advanced RX Write-Back Descriptor, copies frame, refills pkt_addr/hdr_addr & advances RDT0.
    align 4
    poll_receive:
        do
            let out_s @ abi.s0, idx_s @ abi.s1, desc_s @ abi.s2, rlen_s @ abi.s3, tries @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                out_s := a0
                tries = NRX

                while tries ~= 0 do
                    addr @t0, g_rxr_dma
                    a0 = mem64[t0]
                    a1 = 0
                    a2 = RING_BYTES
                    a3 = devt.DMA_SYNC_FOR_CPU
                    invoke drv.dmabuf_sync
                    invoke drv.mmio_barrier

                    addr @t0, g_rx_cur
                    idx_s:32 = mem32[t0]
                    idx_s &= RING_MASK
                    addr @t0, g_rxr_va
                    desc_s = mem64[t0]
                    t1 := idx_s
                    t1 <<= 4
                    desc_s += t1

                    t0:32 = mem32[desc_s + AdvRxWbDesc.status_error]
                    t1 := t0
                    t1 &= DESC_STAT_DD
                    if t1 == 0 then
                        r0 = 0
                        r1 = err.ERR_AGAIN
                        goto .done
                    end

                    // Verify EOP (bit 1) set and RXE (bit 31) clear
                    t1 := t0
                    t1 &= DESC_STAT_EOP
                    if t1 ~= 0 then
                        t1 := t0
                        movi @a0, RXD_ERR_RXE
                        t1 &= a0
                        if t1 == 0 then
                            goto .valid_rx
                        end
                    end

                    // Recycle bad/fragmented descriptor: restore pkt_addr & zero hdr_addr
                    addr @t0, g_rx_iova
                    t1 = mem64[t0 + idx_s * 8]
                    mem64[desc_s + AdvRxReadDesc.pkt_addr] = t1
                    t0 = 0
                    mem64[desc_s + AdvRxReadDesc.hdr_addr] = t0
                    addr @t0, g_rxr_dma
                    a0 = mem64[t0]
                    a1 = 0
                    a2 = RING_BYTES
                    a3 = devt.DMA_SYNC_FOR_DEV
                    invoke drv.dmabuf_sync

                    t1 := idx_s
                    t1 += 1
                    t1 &= RING_MASK
                    addr @t0, g_rx_cur
                    mem32[t0] = t1:32
                    movi @a0, REG_RDT0
                    a1 := idx_s
                    invoke write_reg32
                    tries -= 1
                end
                r0 = 0
                r1 = err.ERR_AGAIN
                goto .done

            .valid_rx:
                rlen_s = mem16[desc_s + AdvRxWbDesc.length]
                if rlen_s >u MAX_FRAME then
                    rlen_s = MAX_FRAME
                end
                if rlen_s ~= 0 then
                    addr @t0, g_rxb_dma
                    a0 = mem64[t0]
                    a1 := idx_s
                    a1 <<= 11
                    a2 := rlen_s
                    a3 = devt.DMA_SYNC_FOR_CPU
                    invoke drv.dmabuf_sync

                    a0 := out_s
                    addr @t0, g_rxb_va
                    a1 = mem64[t0]
                    t1 := idx_s
                    t1 <<= 11
                    a1 += t1
                    a2 := rlen_s
                    invoke mem.copy
                end

                // Refill Advanced RX Read descriptor (+0x00=rx_iova, +0x08=0), sync FOR_DEV, advance RDT0
                addr @t0, g_rx_iova
                t1 = mem64[t0 + idx_s * 8]
                mem64[desc_s + AdvRxReadDesc.pkt_addr] = t1
                t0 = 0
                mem64[desc_s + AdvRxReadDesc.hdr_addr] = t0
                addr @t0, g_rxr_dma
                a0 = mem64[t0]
                a1 = 0
                a2 = RING_BYTES
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke drv.dmabuf_sync

                t1 := idx_s
                t1 += 1
                t1 &= RING_MASK
                addr @t0, g_rx_cur
                mem32[t0] = t1:32
                movi @a0, REG_RDT0
                a1 := idx_s
                invoke write_reg32
                invoke ack_irq

                r0 := rlen_s
                r1 = err.OK
            .done:
            end
            ret
        end

    // handle_client_request() -> ret0=1 if message handled, 0 if none pending
    // Speaks the exact NET1 wire protocol (INFO / TX / RX_POLL) interchangeable with e1000e & virtio-net.
    align 4
    handle_client_request:
        do
            let mlen_s @ abi.s0, op_s @ abi.s1, flen_s @ abi.s2, rlen_s @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                movi @a0, drv.H_DRV_CLIENT
                addr @a1, g_req_buf
                a2 = NET_MSG_MAX
                a3 = 0
                a4 = 0
                invoke drv.chan_recv_msg
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end

                mlen_s := r0
                movi @t1, 0xFFFFFFFF
                mlen_s &= t1
                if mlen_s <u drv.DrvNetReq.SIZE then
                    r0 = 1
                    goto .done
                end

                addr @t0, g_req_buf
                t1:32 = mem32[t0 + drv.DrvNetReq.magic]
                movi @a0, drv.DRV_NET_MAGIC
                if t1:32 ~= a0:32 then
                    r0 = 1
                    goto .done
                end

                op_s = mem16[t0 + drv.DrvNetReq.op]
                flen_s = mem16[t0 + drv.DrvNetReq.frame_len]
                rlen_s = drv.DrvNetResp.SIZE

                addr @a0, g_resp_buf
                a1 = drv.DrvNetResp.SIZE
                invoke mem.zero
                addr @t0, g_resp_buf
                movi @t1, drv.DRV_NET_MAGIC
                mem32[t0 + drv.DrvNetResp.magic] = t1:32
                addr @t1, g_req_buf
                a0 = mem64[t1 + drv.DrvNetReq.seq]
                mem64[t0 + drv.DrvNetResp.seq] = a0
                addr @t1, g_epoch
                a0 = mem64[t1]
                mem32[t0 + drv.DrvNetResp.reserved] = a0:32

                // Live link status & speed (10/100/1000/2500 Mbps)
                invoke read_link_status
                addr @t0, g_resp_buf
                mem16[t0 + drv.DrvNetResp.link_up] = r0

                a0 := t0
                a0 += drv.DrvNetResp.mac
                addr @a1, g_mac
                a2 = 6
                invoke mem.copy

                addr @t0, g_resp_buf
                if op_s == drv.DRV_NET_OP_INFO then
                    t1 = err.OK
                    mem32[t0 + drv.DrvNetResp.status] = t1:32
                elseif op_s == drv.DRV_NET_OP_TX then
                    a0 := flen_s
                    a0 += drv.DrvNetReq.SIZE
                    if flen_s <u MIN_FRAME then
                        t1 = err.ERR_INVAL
                        mem32[t0 + drv.DrvNetResp.status] = t1:32
                    elseif flen_s >u MAX_FRAME then
                        t1 = err.ERR_RANGE
                        mem32[t0 + drv.DrvNetResp.status] = t1:32
                    elseif mlen_s <u a0 then
                        t1 = err.ERR_INVAL
                        mem32[t0 + drv.DrvNetResp.status] = t1:32
                    else
                        addr @a0, g_req_buf
                        a0 += drv.DrvNetReq.SIZE
                        a1 := flen_s
                        invoke transmit_frame
                        addr @t0, g_resp_buf
                        mem32[t0 + drv.DrvNetResp.status] = r0:32
                        if r0 == err.OK then
                            mem32[t0 + drv.DrvNetResp.frame_len] = flen_s:32
                            addr @t1, g_reqs
                            a0 = mem64[t1]
                            a0 += 1
                            mem64[t1] = a0
                        end
                    end
                elseif op_s == drv.DRV_NET_OP_RX_POLL then
                    addr @a0, g_resp_buf
                    a0 += drv.DrvNetResp.SIZE
                    invoke poll_receive
                    addr @t0, g_resp_buf
                    mem32[t0 + drv.DrvNetResp.status] = r1:32
                    if r1 == err.OK then
                        mem32[t0 + drv.DrvNetResp.frame_len] = r0:32
                        rlen_s = drv.DrvNetResp.SIZE
                        rlen_s += r0
                    end
                else
                    t1 = err.ERR_UNSUPPORTED
                    mem32[t0 + drv.DrvNetResp.status] = t1:32
                end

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

    // handle_handover_control() -> ret0=0 none, 1 handled, 2 retire
    align 4
    handle_handover_control:
        do
            let op_s @ abi.s0, ep_s @ abi.s1, aux_s @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                addr @t0, g_has_handover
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
                    invoke send_handover_msg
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

                // ---- HO_OP_PREPARE: unbind, quiesce hardware (clear DRV_LOAD + GIO disable + RST), seal blob ----
                invoke unbind_active_handles
                invoke hardware_quiesce

                a0 = handover.HO_SVC_DRV_NET
                a1 := ep_s
                addr @t0, g_reqs
                a2 = mem64[t0]
                addr @t0, g_mac
                a3 = mem64[t0]
                addr @t0, g_link_speed_mbps
                a4 = mem64[t0]
                invoke drv.handover_seal_blob
                if r1 ~= err.OK then
                    a2 := r1
                    a0 = handover.HO_OP_CHECKPOINT_FAIL
                    a1 := ep_s
                    a3 = 0
                    invoke send_handover_msg
                    invoke hardware_init
                    invoke bind_active_handles
                    r0 = 1
                    goto .done
                end

                a3 := r0
                a0 = handover.HO_OP_CHECKPOINT_OK
                a1 := ep_s
                a2 = drv.DRV_HANDOVER_BLOB_BYTES
                invoke send_handover_msg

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
                    invoke send_handover_msg
                    goto .quiesced_wait
                end
                if op_s:32 == handover.HO_OP_RETIRE then
                    r0 = 2
                    goto .done
                end
                if op_s:32 == handover.HO_OP_RESUME_LOCAL then
                    invoke hardware_init
                    if r0 ~= err.OK then
                        a2 := r0
                        a0 = handover.HO_OP_CHECKPOINT_FAIL
                        a1 := ep_s
                        a3 = 0
                        invoke send_handover_msg
                        r0 = 2
                        goto .done
                    end
                    invoke bind_active_handles
                    a0 = handover.HO_OP_READY
                    a1 := ep_s
                    a2 = 0
                    a3 = 0
                    invoke send_handover_msg
                    r0 = 1
                    goto .done
                end
                goto .quiesced_wait
            .done:
            end
            ret
        end

    // wait_for_activate() -> ret0=err
    align 4
    wait_for_activate:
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
                    invoke send_handover_msg
                    goto .wait_loop
                end
                if t1:32 ~= handover.HO_OP_ACTIVATE then
                    goto .wait_loop
                end

                if hcnt_s >=u 1 then
                    addr @t0, g_ho_h
                    a0 = mem64[t0]
                    a1 = handover.HO_SVC_DRV_NET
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
                        invoke send_handover_msg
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
                else
                    addr @t1, g_epoch
                    mem64[t1] = ep_s
                end

                invoke hardware_init
                if r0 ~= err.OK then
                    ep_s := r0
                    a0 = handover.HO_OP_CHECKPOINT_FAIL
                    addr @t0, g_epoch
                    a1 = mem64[t0]
                    a2 := ep_s
                    a3 = 0
                    invoke send_handover_msg
                    r0 := ep_s
                    goto .done
                end

                invoke bind_active_handles
                a0 = handover.HO_OP_READY
                addr @t0, g_epoch
                a1 = mem64[t0]
                a2 = 0
                a3 = 0
                invoke send_handover_msg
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
                    addr @t0, g_has_handover
                    a0 = 1
                    mem64[t0] = a0
                end

                if mode_s == drv.DRV_ENTRY_STANDBY then
                    invoke wait_for_activate
                    if r0 ~= err.OK then
                        goto .exit_err
                    end
                else
                    invoke hardware_init
                    if r0 ~= err.OK then
                        goto .exit_err
                    end
                    invoke bind_active_handles
                end

            .main_loop:
                invoke handle_handover_control
                if r0 == 2 then
                    goto .exit_ok
                end
                if r0 == 1 then
                    goto .main_loop
                end

                invoke handle_client_request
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
                        invoke ack_irq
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
    emit usys.text
    emit mem.text
end
