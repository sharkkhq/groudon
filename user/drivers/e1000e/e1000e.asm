// user/drivers/e1000e/e1000e.asm — Standalone Dual-Arch Bare-Metal Intel e1000e PCIe Microdriver
// Serves NET1 over Slot 4 (H_DRV_CLIENT) using raw PCIe handle Slot 3 (H_DRV_PCI).
// Drop-in interchangeable with virtio-net.exe!
// Drives 32-entry legacy RX & TX descriptor rings + packet buffers in pinned DmaBufs with full ARM64 DMA sync.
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
import "user/lib/system_calls.asm" as usys
import "user/lib/handover.asm" as handover
import "user/lib/driver.asm" as drv

if_arch x86
    bits 64
end

export _start

// ---- Intel e1000e PCI IDs & MMIO Register Offsets ----
PCI_VENDOR_INTEL        = 0x8086
E1000_DEV_UNSUPPORTED   = 0
E1000_DEV_CLASS_82574   = 1                     // 82574L / 82583V (IVAR at 0x00E4, SPI EERD, PHYADD=1)
E1000_DEV_CLASS_PCH     = 2                     // 82577/82579/I217/I218/I219 (FEXTNVM7 at 0x00E4, no EERD, PHYADD=2)

E1000_REG_CTRL          = 0x0000
E1000_REG_STATUS        = 0x0008
E1000_REG_EECD          = 0x0010
E1000_REG_EERD          = 0x0014
E1000_REG_CTRL_EXT      = 0x0018
E1000_REG_MDIC          = 0x0020
E1000_REG_ICR           = 0x00c0
E1000_REG_ITR           = 0x00c4
E1000_REG_IMS           = 0x00d0
E1000_REG_IMC           = 0x00d8
E1000_REG_IVAR          = 0x00e4                // 82574L/82583V ONLY (FEXTNVM7 on PCH!)
E1000_REG_RCTL          = 0x0100
E1000_REG_TCTL          = 0x0400
E1000_REG_TIPG          = 0x0410
E1000_REG_EXTCNF_CTRL   = 0x0f00
E1000_REG_RDBAL         = 0x2800
E1000_REG_RDBAH         = 0x2804
E1000_REG_RDLEN         = 0x2808
E1000_REG_RDH           = 0x2810
E1000_REG_RDT           = 0x2818
E1000_REG_TDBAL         = 0x3800
E1000_REG_TDBAH         = 0x3804
E1000_REG_TDLEN         = 0x3808
E1000_REG_TDH           = 0x3810
E1000_REG_TDT           = 0x3818
E1000_REG_RXCSUM        = 0x5000
E1000_REG_MTA           = 0x5200
E1000_REG_RAL0          = 0x5400
E1000_REG_RAH0          = 0x5404

// ---- Register Bitfields ----
E1000_CTRL_GIO_DIS      = 1 << 2                // GIO Master Disable (drain PCIe DMA before RST)
E1000_CTRL_SLU          = 1 << 6
E1000_CTRL_RST          = 1 << 26
E1000_CTRL_KEEP_MASK    = 0x7fffff73            // clear GIO_DIS(2), LRST(3), ILOS(7), PHY_RST(31)
E1000_STATUS_FD         = 1 << 0                // Full Duplex
E1000_STATUS_LU         = 1 << 1                // Link Up
E1000_STATUS_GIO_EN     = 1 << 19               // GIO Master Enable Status (0 = drained)
E1000_EECD_AUTO_RD      = 1 << 9                // NVM Auto-Read Done
E1000_CTRL_EXT_NO_IAME  = 0xf7ffffff            // clear IAME(27)
E1000_CTRL_EXT_DRV_LOAD = 1 << 28               // OS driver loaded (Intel ME/AMT coexistence)
E1000_CTRL_EXT_NO_DRVL  = 0xefffffff            // clear DRV_LOAD(28)
E1000_EXTCNF_SWFLAG     = 1 << 5                // SW semaphore for ME/AMT reset & PHY MDIO
E1000_EXTCNF_NO_SWFLAG  = 0xffffffdf            // clear SWFLAG(5)
E1000_MDIC_OP_WRITE     = 1 << 26
E1000_MDIC_OP_READ      = 2 << 26
E1000_MDIC_READY        = 1 << 28
E1000_MDIC_ERROR        = 1 << 30
E1000_PHY_REG_BMCR      = 0
E1000_BMCR_NO_PDOWN     = 0xf7ff                // clear PDOWN(11)
E1000_BMCR_AN_RESTART   = 0x1200                // AN_EN(12) | RESTART_AN(9)
E1000_EERD_START        = 1 << 0
E1000_EERD_DONE         = 1 << 1
E1000_ICR_LSC           = 1 << 2                // Link Status Change
E1000_ITR_INIT          = 500                   // ~128 us interrupt moderation (500 * 256 ns)
E1000_RXCSUM_INIT       = (1 << 8) | (1 << 9)   // IPOFLD | TUOFLD
E1000_IVAR_INIT         = 0x00080808            // RxQ0/TxQ0/Other -> vec 0 valid (82574L/82583V ONLY)
E1000_IMS_PCH_MASK      = (1 << 7) | (1 << 4) | (1 << 2) | (1 << 0)
E1000_IMS_82574_MASK    = (1 << 24) | (1 << 22) | (1 << 20) | (1 << 7) | (1 << 4) | (1 << 2) | (1 << 0)
E1000_RCTL_INIT         = (1 << 1) | (1 << 15) | (1 << 26)              // EN | BAM | SECRC
E1000_TCTL_COLD_MASK    = 0xffc00fff            // clear COLD[21:12]
E1000_TCTL_COLD_FD      = 0x3f << 12            // Full-duplex collision distance
E1000_TCTL_COLD_HD      = 0x1ff << 12           // Half-duplex collision distance
E1000_TCTL_INIT         = (1 << 1) | (1 << 3) | (0x0f << 4) | (0x3f << 12) // EN | PSP | CT | COLD_FD
E1000_TIPG_INIT         = 0x0060200a
E1000_RAH_AV            = 1 << 31

// ---- Ring & Buffer Sizing ----
E1000_NRX               = 32
E1000_NTX               = 32
E1000_RING_MASK         = 31
E1000_RING_BYTES        = 512                   // 32 * 16 B
E1000_BUF_SIZE          = 2048
E1000_BUF_PAGES         = 16                    // 16 * 4 KiB = 64 KiB = 32 * 2 KiB slots
E1000_BUF_POOL_BYTES    = 65536
E1000_MIN_FRAME         = 14
E1000_MAX_FRAME         = 1518
E1000_MTA_DWORDS        = 128

E1000_TXD_CMD_SEND      = (1 << 0) | (1 << 1) | (1 << 3)                // EOP | IFCS | RS
E1000_DESC_STAT_DD      = 1 << 0
E1000_DESC_STAT_EOP     = 1 << 1

E1000_SLEEP_STEP_NS     = 1000000               // 1 ms Port-sleep quantum
E1000_TX_TIMEOUT_NS     = 1000000000            // 1 s TX completion timeout
NET_MSG_MAX             = 2048

// ---- Legacy RX Descriptor (16 bytes) ----
struct E1000RxDesc, layout=c
    addr:       u64                             // +0x00
    length:     u16                             // +0x08
    checksum:   u16                             // +0x0A
    status:     u8                              // +0x0C bit 0=DD, bit 1=EOP
    errors:     u8                              // +0x0D
    special:    u16                             // +0x0E
end
assert E1000RxDesc.SIZE == 16

// ---- Legacy TX Descriptor (16 bytes) ----
struct E1000TxDesc, layout=c
    addr:       u64                             // +0x00
    length:     u16                             // +0x08
    cso:        u8                              // +0x0A
    cmd:        u8                              // +0x0B EOP | IFCS | RS
    status:     u8                              // +0x0C bit 0=DD
    css:        u8                              // +0x0D
    special:    u16                             // +0x0E
end
assert E1000TxDesc.SIZE == 16

region bss, write, nobits, align=16
    g_port_h:       reserve u64
    g_sleep_port:   reserve u64
    g_has_ho:       reserve u64
    g_epoch:        reserve u64
    g_reqs:         reserve u64
    g_bar0_va:      reserve u64
    g_bar0_vmo:     reserve u64
    g_bar0_size:    reserve u64
    g_mac:          reserve u8[8]
    g_rxr_vmo:      reserve u64
    g_rxr_dma:      reserve u64
    g_rxr_va:       reserve u64
    g_rxr_iova:     reserve u64
    g_txr_vmo:      reserve u64
    g_txr_dma:      reserve u64
    g_txr_va:       reserve u64
    g_txr_iova:     reserve u64
    g_rxb_vmo:      reserve u64
    g_rxb_dma:      reserve u64
    g_rxb_va:       reserve u64
    g_txb_vmo:      reserve u64
    g_txb_dma:      reserve u64
    g_txb_va:       reserve u64
    g_rx_iova:      reserve u64[E1000_NRX]
    g_tx_iova:      reserve u64[E1000_NTX]
    g_rx_cur:       reserve u32
    g_tx_tail:      reserve u32
    g_dev_id:       reserve u32
    g_is_82574:     reserve u32
    g_link_up:      reserve u32
    g_pad_link:     reserve u32
    g_tx_hangs:     reserve u64
    g_ev:           reserve u8[ipc.PortEvent.SIZE]
    g_req_buf:      reserve u8[NET_MSG_MAX]
    g_resp_buf:     reserve u8[NET_MSG_MAX]
    g_ho_msg:       reserve u8[handover.HandoverControlMsg.SIZE]
    g_ho_h:         reserve u64[8]
end

contract e1000_classify_dev_id
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.ret0, abi.t0, flags
    stack_max 0
    stack_net 0
end

contract e1000_sleep_ns
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract e1000_rd32
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.ret0, abi.t0, flags
    stack_max 16
    stack_net 0
end

contract e1000_wr32
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.t0, flags
    stack_max 16
    stack_net 0
end

contract e1000_swflag_acquire
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 192
    stack_net 0
end

contract e1000_swflag_release
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.ret0, abi.t0, flags
    stack_max 48
    stack_net 0
end

contract e1000_gio_master_disable
    inputs    none
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 192
    stack_net 0
end

contract e1000_mdic_read
    inputs    abi.arg0
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

contract e1000_mdic_write
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

contract e1000_update_link
    inputs    none
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.ret0, abi.t0, abi.t1, flags
    stack_max 48
    stack_net 0
end

contract e1000_eerd_read
    inputs    abi.arg0
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end

contract e1000_ack_irq
    inputs    none
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract e1000_hw_quiesce
    inputs    none
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

contract e1000_hw_init
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 576
    stack_net 0
end

contract e1000_bind_active
    inputs    none
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract e1000_unbind_active
    inputs    none
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract e1000_send_ho
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

contract e1000_tx_frame
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 768
    stack_net 0
end

contract e1000_rx_poll
    inputs    abi.arg0
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 320
    stack_net 0
end

contract e1000_handle_client
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 960
    stack_net 0
end

contract e1000_handle_handover
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 1024
    stack_net 0
end

contract e1000_wait_activate
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 1024
    stack_net 0
end

contract _start
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 1280
    stack_net 0
end

region rodata, alloc, align=8
    emit crc.rodata
end

region text, exec, align=16

    // e1000_classify_dev_id(arg0=dev_id) -> ret0 (0=unsupported, 1=82574L/82583V, 2=PCH 82577/82579/I217/I218/I219)
    align 4
    e1000_classify_dev_id:
        do
            let dev @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0

            // 82574L / 82574LA / 82583V (discrete PCIe with IVAR at 0x00E4, SPI EERD, PHYADD=1)
            movi @t0, 0x10d3
            if dev == t0 then
                goto .cls_82574
            end
            movi @t0, 0x10f6
            if dev == t0 then
                goto .cls_82574
            end
            movi @t0, 0x150c
            if dev == t0 then
                goto .cls_82574
            end

            // 82577LM / 82579LM / 82579V
            movi @t0, 0x10ea
            if dev == t0 then
                goto .cls_pch
            end
            movi @t0, 0x1502
            if dev == t0 then
                goto .cls_pch
            end
            movi @t0, 0x1503
            if dev == t0 then
                goto .cls_pch
            end

            // I217-LM / I217-V
            movi @t0, 0x153a
            if dev == t0 then
                goto .cls_pch
            end
            movi @t0, 0x153b
            if dev == t0 then
                goto .cls_pch
            end

            // I218 (0x1559, 0x155A, 0x15A0..0x15A3)
            movi @t0, 0x1559
            if dev == t0 then
                goto .cls_pch
            end
            movi @t0, 0x155a
            if dev == t0 then
                goto .cls_pch
            end
            movi @t0, 0x15a0
            if dev >=u t0 then
                movi @t0, 0x15a3
                if dev <=u t0 then
                    goto .cls_pch
                end
            end

            // I219 gens 1-24: 0x156F, 0x1570, 0x15B7..0x15BE, 0x15D6..0x15D8, 0x15E3
            movi @t0, 0x156f
            if dev == t0 then
                goto .cls_pch
            end
            movi @t0, 0x1570
            if dev == t0 then
                goto .cls_pch
            end
            movi @t0, 0x15b7
            if dev >=u t0 then
                movi @t0, 0x15be
                if dev <=u t0 then
                    goto .cls_pch
                end
            end
            movi @t0, 0x15d6
            if dev >=u t0 then
                movi @t0, 0x15d8
                if dev <=u t0 then
                    goto .cls_pch
                end
            end
            movi @t0, 0x15e3
            if dev == t0 then
                goto .cls_pch
            end

            // I219 Comet/Ice/Tiger/Alder/Raptor/Meteor/Arrow Lake:
            // 0x0D4C..0x0D4F, 0x0D53, 0x0D55, 0x15F4, 0x15F5, 0x15F9..0x15FC,
            // 0x1A1C..0x1A1F, 0x0DC5..0x0DC8, 0x550A..0x550D
            movi @t0, 0x0d4c
            if dev >=u t0 then
                movi @t0, 0x0d4f
                if dev <=u t0 then
                    goto .cls_pch
                end
            end
            movi @t0, 0x0d53
            if dev == t0 then
                goto .cls_pch
            end
            movi @t0, 0x0d55
            if dev == t0 then
                goto .cls_pch
            end
            movi @t0, 0x15f4
            if dev == t0 then
                goto .cls_pch
            end
            movi @t0, 0x15f5
            if dev == t0 then
                goto .cls_pch
            end
            movi @t0, 0x15f9
            if dev >=u t0 then
                movi @t0, 0x15fc
                if dev <=u t0 then
                    goto .cls_pch
                end
            end
            movi @t0, 0x1a1c
            if dev >=u t0 then
                movi @t0, 0x1a1f
                if dev <=u t0 then
                    goto .cls_pch
                end
            end
            movi @t0, 0x0dc5
            if dev >=u t0 then
                movi @t0, 0x0dc8
                if dev <=u t0 then
                    goto .cls_pch
                end
            end
            movi @t0, 0x550a
            if dev >=u t0 then
                movi @t0, 0x550d
                if dev <=u t0 then
                    goto .cls_pch
                end
            end

            r0 = E1000_DEV_UNSUPPORTED
            ret
        .cls_82574:
            r0 = E1000_DEV_CLASS_82574
            ret
        .cls_pch:
            r0 = E1000_DEV_CLASS_PCH
            ret
        end

    // e1000_sleep_ns(arg0=delta_ns) — tickless 0%-CPU bounded sleep on unbound g_sleep_port
    align 4
    e1000_sleep_ns:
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

    // e1000_rd32(arg0=reg_off) -> ret0=u32
    align 4
    e1000_rd32:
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

    // e1000_wr32(arg0=reg_off, arg1=val32)
    align 4
    e1000_wr32:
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

    // e1000_swflag_acquire() -> ret0 (1 if EXTCNF_CTRL.SWFLAG acquired, 0 on graceful timeout/unimplemented)
    align 4
    e1000_swflag_acquire:
        do
            let tries @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, align 16
                tries = 20
                while tries ~= 0 do
                    movi @a0, E1000_REG_EXTCNF_CTRL
                    invoke e1000_rd32
                    movi @t1, 0xffffffff
                    if r0 == t1 then
                        r0 = 0
                        goto .done
                    end
                    t0 := r0
                    t0 &= E1000_EXTCNF_SWFLAG
                    if t0 == 0 then
                        a1 := r0
                        a1 |= E1000_EXTCNF_SWFLAG
                        movi @a0, E1000_REG_EXTCNF_CTRL
                        invoke e1000_wr32

                        movi @a0, E1000_REG_EXTCNF_CTRL
                        invoke e1000_rd32
                        r0 &= E1000_EXTCNF_SWFLAG
                        if r0 ~= 0 then
                            r0 = 1
                            goto .done
                        end
                    end
                    movi @a0, E1000_SLEEP_STEP_NS
                    invoke e1000_sleep_ns
                    tries -= 1
                end
                r0 = 0
            .done:
            end
            ret
        end

    // e1000_swflag_release(arg0=held) — releases EXTCNF_CTRL.SWFLAG if previously acquired
    align 4
    e1000_swflag_release:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, align 16
                if a0 == 0 then
                    goto .done
                end
                movi @a0, E1000_REG_EXTCNF_CTRL
                invoke e1000_rd32
                movi @t0, E1000_EXTCNF_NO_SWFLAG
                a1 := r0
                a1 &= t0
                movi @a0, E1000_REG_EXTCNF_CTRL
                invoke e1000_wr32
            .done:
            end
            ret
        end

    // e1000_gio_master_disable() — drains PCIe DMA via CTRL.GIO_MASTER_DISABLE & STATUS.GIO_EN == 0 (max 100 ms)
    align 4
    e1000_gio_master_disable:
        do
            let i_s @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, align 16
                a0 = E1000_REG_CTRL
                invoke e1000_rd32
                a1 := r0
                a1 |= E1000_CTRL_GIO_DIS
                a0 = E1000_REG_CTRL
                invoke e1000_wr32

                i_s = 100
                while i_s ~= 0 do
                    a0 = E1000_REG_STATUS
                    invoke e1000_rd32
                    movi @t0, E1000_STATUS_GIO_EN
                    r0 &= t0
                    if r0 == 0 then
                        break
                    end
                    movi @a0, E1000_SLEEP_STEP_NS
                    invoke e1000_sleep_ns
                    i_s -= 1
                end
            end
            ret
        end

    // e1000_mdic_read(arg0=reg_addr) -> (ret0=u16_data, ret1=err)
    // Bounded PHY MDIO read (PHYADD=1 on 82574L/82583V, PHYADD=2 on PCH I217/I218/I219) under SWFLAG.
    align 4
    e1000_mdic_read:
        do
            let reg_s @ abi.s0, sw_s @ abi.s1, polls @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                reg_s := a0
                reg_s &= 0x1f
                invoke e1000_swflag_acquire
                sw_s := r0

                addr @t0, g_is_82574
                t1:32 = mem32[t0]
                if t1:32 ~= 0 then
                    t0 = 1
                else
                    t0 = 2
                end
                t0 <<= 21
                a1 := reg_s
                a1 <<= 16
                a1 |= t0
                movi @t1, E1000_MDIC_OP_READ
                a1 |= t1
                a0 = E1000_REG_MDIC
                invoke e1000_wr32

                polls = 0
                while polls <u 192 do
                    a0 = E1000_REG_MDIC
                    invoke e1000_rd32
                    t0 := r0
                    movi @t1, E1000_MDIC_READY
                    t0 &= t1
                    if t0 ~= 0 then
                        reg_s := r0
                        a0 := sw_s
                        invoke e1000_swflag_release
                        t0 := reg_s
                        movi @t1, E1000_MDIC_ERROR
                        t0 &= t1
                        if t0 ~= 0 then
                            r0 = 0
                            r1 = err.ERR_IO
                            goto .done
                        end
                        r0 := reg_s
                        r0 &= 0xffff
                        r1 = err.OK
                        goto .done
                    end
                    polls += 1
                    if polls <=u 128 then
                        if_arch x86
                            pause
                        elseif_arch aarch64
                            yield
                        end
                    else
                        movi @a0, E1000_SLEEP_STEP_NS
                        invoke e1000_sleep_ns
                    end
                end

                a0 := sw_s
                invoke e1000_swflag_release
                r0 = 0
                r1 = err.ERR_TIMED_OUT
            .done:
            end
            ret
        end

    // e1000_mdic_write(arg0=reg_addr, arg1=val16) -> ret0=err
    // Bounded PHY MDIO write (PHYADD=1 on 82574L/82583V, PHYADD=2 on PCH I217/I218/I219) under SWFLAG.
    align 4
    e1000_mdic_write:
        do
            let reg_s @ abi.s0, val_s @ abi.s1, sw_s @ abi.s2, polls @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                reg_s := a0
                reg_s &= 0x1f
                val_s := a1
                val_s &= 0xffff
                invoke e1000_swflag_acquire
                sw_s := r0

                addr @t0, g_is_82574
                t1:32 = mem32[t0]
                if t1:32 ~= 0 then
                    t0 = 1
                else
                    t0 = 2
                end
                t0 <<= 21
                a1 := reg_s
                a1 <<= 16
                a1 |= t0
                a1 |= val_s
                movi @t1, E1000_MDIC_OP_WRITE
                a1 |= t1
                a0 = E1000_REG_MDIC
                invoke e1000_wr32

                polls = 0
                while polls <u 192 do
                    a0 = E1000_REG_MDIC
                    invoke e1000_rd32
                    t0 := r0
                    movi @t1, E1000_MDIC_READY
                    t0 &= t1
                    if t0 ~= 0 then
                        reg_s := r0
                        a0 := sw_s
                        invoke e1000_swflag_release
                        t0 := reg_s
                        movi @t1, E1000_MDIC_ERROR
                        t0 &= t1
                        if t0 ~= 0 then
                            r0 = err.ERR_IO
                            goto .done
                        end
                        r0 = err.OK
                        goto .done
                    end
                    polls += 1
                    if polls <=u 128 then
                        if_arch x86
                            pause
                        elseif_arch aarch64
                            yield
                        end
                    else
                        movi @a0, E1000_SLEEP_STEP_NS
                        invoke e1000_sleep_ns
                    end
                end

                a0 := sw_s
                invoke e1000_swflag_release
                r0 = err.ERR_TIMED_OUT
            .done:
            end
            ret
        end

    // e1000_update_link() — refreshes cached g_link_up from STATUS and adjusts TCTL.COLD (FD 0x3F vs HD 0x1FF)
    align 4
    e1000_update_link:
        do
            let fd_s @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, align 16
                a0 = E1000_REG_STATUS
                invoke e1000_rd32
                fd_s := r0
                fd_s &= E1000_STATUS_FD
                r0 >>= 1
                r0 &= 1
                addr @t0, g_link_up
                mem32[t0] = r0:32

                a0 = E1000_REG_TCTL
                invoke e1000_rd32
                movi @t0, E1000_TCTL_COLD_MASK
                a1 := r0
                a1 &= t0
                if fd_s ~= 0 then
                    movi @t1, E1000_TCTL_COLD_FD
                    a1 |= t1
                else
                    movi @t1, E1000_TCTL_COLD_HD
                    a1 |= t1
                end
                a0 = E1000_REG_TCTL
                invoke e1000_wr32
            end
            ret
        end

    // e1000_eerd_read(arg0=word_addr) -> (ret0=u16, ret1=err)
    align 4
    e1000_eerd_read:
        do
            let polls @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, align 16
                a1 := a0
                a1 <<= 2
                a1 |= E1000_EERD_START
                a0 = E1000_REG_EERD
                invoke e1000_wr32

                movi @polls, 20000
                while polls ~= 0 do
                    a0 = E1000_REG_EERD
                    invoke e1000_rd32
                    t0 := r0
                    t0 &= E1000_EERD_DONE
                    if t0 ~= 0 then
                        r0 >>= 16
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

    // e1000_ack_irq() — reads ICR, handles LSC link/duplex updates, and acks kernel IRQ mask
    align 4
    e1000_ack_irq:
        do
            let a0 @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, align 16
                addr @t0, g_bar0_va
                t0 = mem64[t0]
                if t0 ~= 0 then
                    a0 = E1000_REG_ICR
                    invoke e1000_rd32
                    r0 &= E1000_ICR_LSC
                    if r0 ~= 0 then
                        invoke e1000_update_link
                    end
                end
                movi @a0, drv.H_DRV_PCI
                invoke drv.pci_irq_ack
            end
            ret
        end

    // e1000_hw_quiesce() — disables RCTL/TCTL, drains GIO DMA, resets CTRL.RST under SWFLAG, clears DRV_LOAD
    align 4
    e1000_hw_quiesce:
        do
            let i_s @ abi.s0, sw_s @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @t0, g_bar0_va
                t0 = mem64[t0]
                if t0 == 0 then
                    goto .done
                end

                a0 = E1000_REG_IMC
                movi @a1, 0xffffffff
                invoke e1000_wr32

                a0 = E1000_REG_RCTL
                a1 = 0
                invoke e1000_wr32

                a0 = E1000_REG_TCTL
                a1 = 0
                invoke e1000_wr32

                a0 = E1000_REG_ICR
                invoke e1000_rd32

                // Clear CTRL_EXT.DRV_LOAD so Intel ME/AMT sees clean OS release
                a0 = E1000_REG_CTRL_EXT
                invoke e1000_rd32
                movi @t0, E1000_CTRL_EXT_NO_DRVL
                a1 := r0
                a1 &= t0
                a0 = E1000_REG_CTRL_EXT
                invoke e1000_wr32

                // Drain PCIe DMA via GIO_MASTER_DISABLE before reset
                invoke e1000_gio_master_disable

                invoke e1000_swflag_acquire
                sw_s := r0

                a0 = E1000_REG_CTRL
                invoke e1000_rd32
                a1 := r0
                movi @t0, E1000_CTRL_RST
                a1 |= t0
                a0 = E1000_REG_CTRL
                invoke e1000_wr32

                movi @a0, E1000_SLEEP_STEP_NS
                invoke e1000_sleep_ns

                i_s = 100
                while i_s ~= 0 do
                    a0 = E1000_REG_CTRL
                    invoke e1000_rd32
                    movi @t0, E1000_CTRL_RST
                    r0 &= t0
                    if r0 == 0 then
                        break
                    end
                    movi @a0, E1000_SLEEP_STEP_NS
                    invoke e1000_sleep_ns
                    i_s -= 1
                end

                i_s = 20
                while i_s ~= 0 do
                    a0 = E1000_REG_EECD
                    invoke e1000_rd32
                    movi @t0, E1000_EECD_AUTO_RD
                    r0 &= t0
                    if r0 ~= 0 then
                        break
                    end
                    movi @a0, E1000_SLEEP_STEP_NS
                    invoke e1000_sleep_ns
                    i_s -= 1
                end

                a0 := sw_s
                invoke e1000_swflag_release

                a0 = E1000_REG_CTRL_EXT
                invoke e1000_rd32
                movi @t0, E1000_CTRL_EXT_NO_DRVL
                a1 := r0
                a1 &= t0
                a0 = E1000_REG_CTRL_EXT
                invoke e1000_wr32

                a0 = E1000_REG_IMC
                movi @a1, 0xffffffff
                invoke e1000_wr32
                a0 = E1000_REG_ICR
                invoke e1000_rd32
            .done:
            end
            ret
        end

    // e1000_hw_init() -> ret0=err
    align 4
    e1000_hw_init:
        do
            let i_s @ abi.s0, mac_lo @ abi.s1, mac_hi @ abi.s2, rva @ abi.s3, sw_s @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(w1_s: u64, w2_s: u64, tmp_iova: u64), align 16
                // 1. Validate Intel e1000e PCI vendor/device ID (~52 IDs: 82574L/82583V + PCH 82577/82579/I217/I218/I219)
                movi @a0, drv.H_DRV_PCI
                a1 = 0x00
                invoke drv.pci_cfg_read32
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                t0 := r0
                t0 &= 0xffff
                movi @t1, PCI_VENDOR_INTEL
                if t0 ~= t1 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end
                a0 := r0
                a0 >>= 16
                a0 &= 0xffff
                addr @t0, g_dev_id
                mem32[t0] = a0:32
                invoke e1000_classify_dev_id
                if r0 == E1000_DEV_UNSUPPORTED then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end
                t1 = 0
                if r0 == E1000_DEV_CLASS_82574 then
                    t1 = 1
                end
                addr @t0, g_is_82574
                mem32[t0] = t1:32

                movi @a0, drv.H_DRV_PCI
                invoke drv.pci_claim_raw
                if r0 ~= err.OK then
                    goto .done
                end

                // 2. Map BAR0 UC once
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

                // 4. Mask interrupts, disable RX/TX, drain GIO master DMA, acquire SWFLAG, reset CTRL.RST, await EECD.AUTO_RD
                a0 = E1000_REG_IMC
                movi @a1, 0xffffffff
                invoke e1000_wr32
                a0 = E1000_REG_RCTL
                a1 = 0
                invoke e1000_wr32
                a0 = E1000_REG_TCTL
                a1 = 0
                invoke e1000_wr32
                a0 = E1000_REG_ICR
                invoke e1000_rd32

                invoke e1000_gio_master_disable

                invoke e1000_swflag_acquire
                sw_s := r0

                a0 = E1000_REG_CTRL
                invoke e1000_rd32
                a1 := r0
                movi @t0, E1000_CTRL_RST
                a1 |= t0
                a0 = E1000_REG_CTRL
                invoke e1000_wr32

                movi @a0, E1000_SLEEP_STEP_NS
                invoke e1000_sleep_ns

                i_s = 100
                while i_s ~= 0 do
                    a0 = E1000_REG_CTRL
                    invoke e1000_rd32
                    movi @t0, E1000_CTRL_RST
                    r0 &= t0
                    if r0 == 0 then
                        break
                    end
                    movi @a0, E1000_SLEEP_STEP_NS
                    invoke e1000_sleep_ns
                    i_s -= 1
                end
                if i_s == 0 then
                    a0 := sw_s
                    invoke e1000_swflag_release
                    r0 = err.ERR_TIMED_OUT
                    goto .done
                end

                // Wait for NVM auto-read (EECD.AUTO_RD) before reading RAL0/RAH0
                i_s = 20
                while i_s ~= 0 do
                    a0 = E1000_REG_EECD
                    invoke e1000_rd32
                    movi @t0, E1000_EECD_AUTO_RD
                    r0 &= t0
                    if r0 ~= 0 then
                        break
                    end
                    movi @a0, E1000_SLEEP_STEP_NS
                    invoke e1000_sleep_ns
                    i_s -= 1
                end

                a0 := sw_s
                invoke e1000_swflag_release

                a0 = E1000_REG_IMC
                movi @a1, 0xffffffff
                invoke e1000_wr32
                a0 = E1000_REG_ICR
                invoke e1000_rd32

                // 5. Set Link Up (CTRL.SLU) & clear GIO_DIS / LRST / ILOS / PHY_RST; wake PHY via MDIO if link down
                a0 = E1000_REG_CTRL
                invoke e1000_rd32
                movi @t0, E1000_CTRL_KEEP_MASK
                r0 &= t0
                r0 |= E1000_CTRL_SLU
                a1 := r0
                a0 = E1000_REG_CTRL
                invoke e1000_wr32

                a0 = E1000_REG_STATUS
                invoke e1000_rd32
                r0 &= E1000_STATUS_LU
                if r0 == 0 then
                    a0 = E1000_PHY_REG_BMCR
                    invoke e1000_mdic_read
                    if r1 == err.OK then
                        a1 := r0
                        movi @t0, E1000_BMCR_NO_PDOWN
                        a1 &= t0
                        movi @t0, E1000_BMCR_AN_RESTART
                        a1 |= t0
                        a0 = E1000_PHY_REG_BMCR
                        invoke e1000_mdic_write
                    end
                end

                // 6. Read 6-byte hardware MAC from RAL0/RAH0 (EERD fallback ONLY on 82574L/82583V!)
                movi @a0, E1000_REG_RAL0
                invoke e1000_rd32
                mac_lo := r0
                movi @a0, E1000_REG_RAH0
                invoke e1000_rd32
                mac_hi := r0
                mac_hi &= 0xffff

                t0 := mac_lo
                t0 |= mac_hi
                if t0 ~= 0 then
                    movi @t1, 0xffffffff
                    if mac_lo ~= t1 then
                        goto .mac_ready
                    end
                    movi @t1, 0xffff
                    if mac_hi ~= t1 then
                        goto .mac_ready
                    end
                end

                // Never touch EERD (+0x0014) on PCH I217/I218/I219 where no SPI EEPROM exists
                addr @t0, g_is_82574
                t1:32 = mem32[t0]
                if t1:32 == 0 then
                    r0 = err.ERR_IO
                    goto .done
                end

                a0 = 0
                invoke e1000_eerd_read
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                mac_lo := r0
                a0 = 1
                invoke e1000_eerd_read
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                mem64[stack + frame.w1_s] = r0
                a0 = 2
                invoke e1000_eerd_read
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                mem64[stack + frame.w2_s] = r0

                t0 = mem64[stack + frame.w1_s]
                t0 <<= 16
                mac_lo |= t0
                mac_hi = mem64[stack + frame.w2_s]

                movi @a0, E1000_REG_RAL0
                a1 := mac_lo
                invoke e1000_wr32

            .mac_ready:
                movi @a0, E1000_REG_RAH0
                a1 := mac_hi
                movi @t0, E1000_RAH_AV
                a1 |= t0
                invoke e1000_wr32

                addr @t0, g_mac
                mem32[t0 + 0] = mac_lo:32
                mem16[t0 + 4] = mac_hi

                // 7. Clear Multicast Table Array (128 dwords at MTA +0x5200)
                i_s = 0
                while i_s <u E1000_MTA_DWORDS do
                    movi @a0, E1000_REG_MTA
                    t0 := i_s
                    t0 <<= 2
                    a0 += t0
                    a1 = 0
                    invoke e1000_wr32
                    i_s += 1
                end

                // 8. Allocate (or zero-reuse) RX ring (4 KiB), TX ring (4 KiB), RX pool (64 KiB), TX pool (64 KiB)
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
                    movi @a1, E1000_BUF_POOL_BYTES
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

                    // Resolve all 16 physical page IOVAs into 32 x 2 KiB RX buffer slots
                    i_s = 0
                    while i_s <u E1000_BUF_PAGES do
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
                        a0 += E1000_BUF_SIZE
                        t0 += 1
                        mem64[t1 + t0 * 8] = a0
                        i_s += 1
                    end
                else
                    movi @a1, E1000_BUF_POOL_BYTES
                    invoke mem.zero
                end

                addr @t0, g_txb_va
                a0 = mem64[t0]
                if a0 == 0 then
                    movi @a0, drv.H_DRV_PCI
                    movi @a1, E1000_BUF_POOL_BYTES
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

                    i_s = 0
                    while i_s <u E1000_BUF_PAGES do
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
                        a0 += E1000_BUF_SIZE
                        t0 += 1
                        mem64[t1 + t0 * 8] = a0
                        i_s += 1
                    end
                else
                    movi @a1, E1000_BUF_POOL_BYTES
                    invoke mem.zero
                end

                // Populate all 32 RX descriptors & sync RX buffers + rings FOR_DEV
                addr @t0, g_rxb_dma
                a0 = mem64[t0]
                a1 = 0
                movi @a2, E1000_BUF_POOL_BYTES
                a3 = devt.DMA_SYNC_FOR_CPU
                invoke drv.dmabuf_sync

                addr @t0, g_rxr_va
                rva = mem64[t0]
                i_s = 0
                while i_s <u E1000_NRX do
                    addr @t0, g_rx_iova
                    t1 = mem64[t0 + i_s * 8]
                    t0 := i_s
                    t0 <<= 4
                    t0 += rva
                    mem64[t0 + E1000RxDesc.addr] = t1
                    a0 = 0
                    mem64[t0 + 8] = a0
                    i_s += 1
                end

                addr @t0, g_rxr_dma
                a0 = mem64[t0]
                a1 = 0
                a2 = E1000_RING_BYTES
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke drv.dmabuf_sync

                addr @t0, g_txr_dma
                a0 = mem64[t0]
                a1 = 0
                a2 = E1000_RING_BYTES
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke drv.dmabuf_sync

                // 9. Enable RXCSUM (IPOFLD | TUOFLD) & program RX ring registers (RDBAL/H, RDLEN, RDH=0, RDT=0 -> RCTL -> RDT=31)
                movi @a0, E1000_REG_RXCSUM
                movi @a1, E1000_RXCSUM_INIT
                invoke e1000_wr32

                addr @t0, g_rxr_iova
                rva = mem64[t0]
                movi @a0, E1000_REG_RDBAL
                a1 := rva
                movi @t0, 0xffffffff
                a1 &= t0
                invoke e1000_wr32
                movi @a0, E1000_REG_RDBAH
                a1 := rva
                a1 >>= 32
                invoke e1000_wr32
                movi @a0, E1000_REG_RDLEN
                a1 = E1000_RING_BYTES
                invoke e1000_wr32
                movi @a0, E1000_REG_RDH
                a1 = 0
                invoke e1000_wr32
                movi @a0, E1000_REG_RDT
                a1 = 0
                invoke e1000_wr32
                a0 = E1000_REG_RCTL
                movi @a1, E1000_RCTL_INIT
                invoke e1000_wr32
                movi @a0, E1000_REG_RDT
                a1 = E1000_NRX - 1
                invoke e1000_wr32

                // 10. Program TX ring registers (TDBAL/H, TDLEN, TDH=0, TDT=0, TIPG, TCTL) & sync link/duplex COLD
                addr @t0, g_txr_iova
                rva = mem64[t0]
                movi @a0, E1000_REG_TDBAL
                a1 := rva
                movi @t0, 0xffffffff
                a1 &= t0
                invoke e1000_wr32
                movi @a0, E1000_REG_TDBAH
                a1 := rva
                a1 >>= 32
                invoke e1000_wr32
                movi @a0, E1000_REG_TDLEN
                a1 = E1000_RING_BYTES
                invoke e1000_wr32
                movi @a0, E1000_REG_TDH
                a1 = 0
                invoke e1000_wr32
                movi @a0, E1000_REG_TDT
                a1 = 0
                invoke e1000_wr32
                a0 = E1000_REG_TIPG
                movi @a1, E1000_TIPG_INIT
                invoke e1000_wr32
                a0 = E1000_REG_TCTL
                movi @a1, E1000_TCTL_INIT
                invoke e1000_wr32
                invoke e1000_update_link

                t0 = 0
                addr @t1, g_rx_cur
                mem32[t1] = t0:32
                addr @t1, g_tx_tail
                mem32[t1] = t0:32

                // 11. Set CTRL_EXT (IAME=0 | DRV_LOAD=1), program ITR (~128 us), gate IVAR (+0x00E4) to 82574L/82583V ONLY
                a0 = E1000_REG_CTRL_EXT
                invoke e1000_rd32
                movi @t0, E1000_CTRL_EXT_NO_IAME
                r0 &= t0
                movi @t0, E1000_CTRL_EXT_DRV_LOAD
                r0 |= t0
                a1 := r0
                a0 = E1000_REG_CTRL_EXT
                invoke e1000_wr32

                a0 = E1000_REG_ITR
                movi @a1, E1000_ITR_INIT
                invoke e1000_wr32

                addr @t0, g_is_82574
                t1:32 = mem32[t0]
                if t1:32 ~= 0 then
                    a0 = E1000_REG_IVAR
                    movi @a1, E1000_IVAR_INIT
                    invoke e1000_wr32
                end

                a0 = E1000_REG_ICR
                invoke e1000_rd32

                addr @t0, g_is_82574
                t1:32 = mem32[t0]
                if t1:32 ~= 0 then
                    movi @a1, E1000_IMS_82574_MASK
                else
                    movi @a1, E1000_IMS_PCH_MASK
                end
                a0 = E1000_REG_IMS
                invoke e1000_wr32

                invoke e1000_ack_irq
                r0 = err.OK
            .done:
            end
            ret
        end

    align 4
    e1000_bind_active:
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
    e1000_unbind_active:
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

    // e1000_send_ho(arg0=op, arg1=epoch, arg2=aux, arg3=opt_vmo_h) -> ret0=err
    align 4
    e1000_send_ho:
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

    // e1000_tx_frame(arg0=frame_va, arg1=frame_len) -> ret0=err
    align 4
    e1000_tx_frame:
        do
            let idx_s @ abi.s0, flen_s @ abi.s1, desc_s @ abi.s2, t0_s @ abi.s3, spins @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                flen_s := a1
                addr @t0, g_tx_tail
                idx_s:32 = mem32[t0]
                idx_s &= E1000_RING_MASK

                // Copy frame into TX staging buffer slot idx_s * 2048 & sync FOR_DEV
                t0 := idx_s
                t0 <<= 11
                addr @t1, g_txb_va
                a1 := a0                                // src = frame_va
                a0 = mem64[t1]
                a0 += t0                                // dst = g_txb_va + idx*2048
                a2 := flen_s
                invoke mem.copy

                addr @t0, g_txb_dma
                a0 = mem64[t0]
                a1 := idx_s
                a1 <<= 11
                a2 := flen_s
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke drv.dmabuf_sync

                // Populate legacy TX descriptor & sync TX ring FOR_DEV
                addr @t0, g_txr_va
                desc_s = mem64[t0]
                t1 := idx_s
                t1 <<= 4
                desc_s += t1
                addr @t0, g_tx_iova
                t1 = mem64[t0 + idx_s * 8]
                mem64[desc_s + E1000TxDesc.addr] = t1
                mem16[desc_s + E1000TxDesc.length] = flen_s
                t0 = 0
                mem8[desc_s + E1000TxDesc.cso] = t0
                t1 = E1000_TXD_CMD_SEND
                mem8[desc_s + E1000TxDesc.cmd] = t1
                mem8[desc_s + E1000TxDesc.status] = t0
                mem8[desc_s + E1000TxDesc.css] = t0
                mem16[desc_s + E1000TxDesc.special] = t0

                addr @t0, g_txr_dma
                a0 = mem64[t0]
                a1 = 0
                a2 = E1000_RING_BYTES
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke drv.dmabuf_sync
                invoke drv.mmio_barrier

                // Advance TDT to kick hardware DMA
                a1 := idx_s
                a1 += 1
                a1 &= E1000_RING_MASK
                addr @t0, g_tx_tail
                mem32[t0] = a1:32
                movi @a0, E1000_REG_TDT
                invoke e1000_wr32

                // Wait for Descriptor Done (DD) with ARM64 DMA sync FOR_CPU & Port-sleep fallback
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
                    a2 = E1000_RING_BYTES
                    a3 = devt.DMA_SYNC_FOR_CPU
                    invoke drv.dmabuf_sync
                    invoke drv.mmio_barrier

                    t0 = mem8[desc_s + E1000TxDesc.status]
                    t0 &= E1000_DESC_STAT_DD
                    if t0 ~= 0 then
                        invoke e1000_ack_irq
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
                        movi @t1, E1000_TX_TIMEOUT_NS
                        if t0 >=u t1 then
                            goto .tx_timeout
                        end
                        movi @a0, E1000_SLEEP_STEP_NS
                        invoke e1000_sleep_ns
                    end
                end
            .tx_timeout:
                // TX hang recovery: if link is still up, count hang & cleanly soft-reset + re-init rings
                a0 = E1000_REG_STATUS
                invoke e1000_rd32
                r0 &= E1000_STATUS_LU
                if r0 ~= 0 then
                    addr @t0, g_tx_hangs
                    t1 = mem64[t0]
                    t1 += 1
                    mem64[t0] = t1
                    invoke e1000_hw_quiesce
                    invoke e1000_hw_init
                end
                r0 = err.ERR_TIMED_OUT
            .done:
            end
            ret
        end

    // e1000_rx_poll(arg0=out_frame_va) -> (ret0=rx_len, ret1=err)
    align 4
    e1000_rx_poll:
        do
            let out_s @ abi.s0, idx_s @ abi.s1, desc_s @ abi.s2, rlen_s @ abi.s3, tries @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                out_s := a0
                tries = E1000_NRX

                while tries ~= 0 do
                    addr @t0, g_rxr_dma
                    a0 = mem64[t0]
                    a1 = 0
                    a2 = E1000_RING_BYTES
                    a3 = devt.DMA_SYNC_FOR_CPU
                    invoke drv.dmabuf_sync
                    invoke drv.mmio_barrier

                    addr @t0, g_rx_cur
                    idx_s:32 = mem32[t0]
                    idx_s &= E1000_RING_MASK
                    addr @t0, g_rxr_va
                    desc_s = mem64[t0]
                    t1 := idx_s
                    t1 <<= 4
                    desc_s += t1

                    t0 = mem8[desc_s + E1000RxDesc.status]
                    t1 := t0
                    t1 &= E1000_DESC_STAT_DD
                    if t1 == 0 then
                        r0 = 0
                        r1 = err.ERR_AGAIN
                        goto .done
                    end

                    t1 := t0
                    t1 &= E1000_DESC_STAT_EOP
                    if t1 ~= 0 then
                        t1 = mem8[desc_s + E1000RxDesc.errors]
                        if t1 == 0 then
                            goto .valid_rx
                        end
                    end

                    // Recycle bad/fragmented descriptor
                    t0 = 0
                    mem16[desc_s + E1000RxDesc.length] = t0
                    mem8[desc_s + E1000RxDesc.status] = t0
                    mem8[desc_s + E1000RxDesc.errors] = t0
                    addr @t0, g_rxr_dma
                    a0 = mem64[t0]
                    a1 = 0
                    a2 = E1000_RING_BYTES
                    a3 = devt.DMA_SYNC_FOR_DEV
                    invoke drv.dmabuf_sync

                    t1 := idx_s
                    t1 += 1
                    t1 &= E1000_RING_MASK
                    addr @t0, g_rx_cur
                    mem32[t0] = t1:32
                    movi @a0, E1000_REG_RDT
                    a1 := idx_s
                    invoke e1000_wr32
                    tries -= 1
                end
                r0 = 0
                r1 = err.ERR_AGAIN
                goto .done

            .valid_rx:
                rlen_s = mem16[desc_s + E1000RxDesc.length]
                if rlen_s >u E1000_MAX_FRAME then
                    rlen_s = E1000_MAX_FRAME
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

                // Recycle descriptor & advance RDT
                t0 = 0
                mem16[desc_s + E1000RxDesc.length] = t0
                mem8[desc_s + E1000RxDesc.status] = t0
                mem8[desc_s + E1000RxDesc.errors] = t0
                addr @t0, g_rxr_dma
                a0 = mem64[t0]
                a1 = 0
                a2 = E1000_RING_BYTES
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke drv.dmabuf_sync

                t1 := idx_s
                t1 += 1
                t1 &= E1000_RING_MASK
                addr @t0, g_rx_cur
                mem32[t0] = t1:32
                movi @a0, E1000_REG_RDT
                a1 := idx_s
                invoke e1000_wr32
                invoke e1000_ack_irq

                r0 := rlen_s
                r1 = err.OK
            .done:
            end
            ret
        end

    // e1000_handle_client() -> ret0=1 if message handled, 0 if none pending
    // Speaks the EXACT SAME NET1 wire protocol as virtio-net.exe!
    align 4
    e1000_handle_client:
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
                movi @t1, 0xffffffff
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

                // Live hardware link status from STATUS.LU (bit 1) & refresh cached g_link_up
                a0 = E1000_REG_STATUS
                invoke e1000_rd32
                r0 >>= 1
                r0 &= 1
                addr @t0, g_link_up
                mem32[t0] = r0:32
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
                    if flen_s <u E1000_MIN_FRAME then
                        t1 = err.ERR_INVAL
                        mem32[t0 + drv.DrvNetResp.status] = t1:32
                    elseif flen_s >u E1000_MAX_FRAME then
                        t1 = err.ERR_RANGE
                        mem32[t0 + drv.DrvNetResp.status] = t1:32
                    elseif mlen_s <u a0 then
                        t1 = err.ERR_INVAL
                        mem32[t0 + drv.DrvNetResp.status] = t1:32
                    else
                        addr @a0, g_req_buf
                        a0 += drv.DrvNetReq.SIZE
                        a1 := flen_s
                        invoke e1000_tx_frame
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
                    invoke e1000_rx_poll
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

    // e1000_handle_handover() -> ret0=0 none, 1 handled, 2 retire
    align 4
    e1000_handle_handover:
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
                    invoke e1000_send_ho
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

                // ---- HO_OP_PREPARE: unbind, disable RCTL/TCTL + CTRL.RST quiesce, seal HandoverBlob ----
                invoke e1000_unbind_active
                invoke e1000_hw_quiesce

                a0 = handover.HO_SVC_DRV_NET
                a1 := ep_s
                addr @t0, g_reqs
                a2 = mem64[t0]
                addr @t0, g_mac
                a3 = mem64[t0]
                addr @t0, g_tx_hangs
                a4 = mem64[t0]
                invoke drv.handover_seal_blob
                if r1 ~= err.OK then
                    a2 := r1
                    a0 = handover.HO_OP_CHECKPOINT_FAIL
                    a1 := ep_s
                    a3 = 0
                    invoke e1000_send_ho
                    invoke e1000_hw_init
                    invoke e1000_bind_active
                    r0 = 1
                    goto .done
                end

                a3 := r0
                a0 = handover.HO_OP_CHECKPOINT_OK
                a1 := ep_s
                a2 = drv.DRV_HANDOVER_BLOB_BYTES
                invoke e1000_send_ho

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
                    invoke e1000_send_ho
                    goto .quiesced_wait
                end
                if op_s:32 == handover.HO_OP_RETIRE then
                    r0 = 2
                    goto .done
                end
                if op_s:32 == handover.HO_OP_RESUME_LOCAL then
                    invoke e1000_hw_init
                    if r0 ~= err.OK then
                        a2 := r0
                        a0 = handover.HO_OP_CHECKPOINT_FAIL
                        a1 := ep_s
                        a3 = 0
                        invoke e1000_send_ho
                        r0 = 2
                        goto .done
                    end
                    invoke e1000_bind_active
                    a0 = handover.HO_OP_READY
                    a1 := ep_s
                    a2 = 0
                    a3 = 0
                    invoke e1000_send_ho
                    r0 = 1
                    goto .done
                end
                goto .quiesced_wait
            .done:
            end
            ret
        end

    // e1000_wait_activate() -> ret0=err
    align 4
    e1000_wait_activate:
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
                    invoke e1000_send_ho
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
                        invoke e1000_send_ho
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
                    a0 = mem64[t0 + drv.DriverHandoverPayload.aux1]
                    addr @t1, g_tx_hangs
                    mem64[t1] = a0
                else
                    addr @t1, g_epoch
                    mem64[t1] = ep_s
                end

                invoke e1000_hw_init
                if r0 ~= err.OK then
                    ep_s := r0
                    a0 = handover.HO_OP_CHECKPOINT_FAIL
                    addr @t0, g_epoch
                    a1 = mem64[t0]
                    a2 := ep_s
                    a3 = 0
                    invoke e1000_send_ho
                    r0 := ep_s
                    goto .done
                end

                invoke e1000_bind_active
                a0 = handover.HO_OP_READY
                addr @t0, g_epoch
                a1 = mem64[t0]
                a2 = 0
                a3 = 0
                invoke e1000_send_ho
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
                    invoke e1000_wait_activate
                    if r0 ~= err.OK then
                        goto .exit_err
                    end
                else
                    invoke e1000_hw_init
                    if r0 ~= err.OK then
                        goto .exit_err
                    end
                    invoke e1000_bind_active
                end

            .main_loop:
                invoke e1000_handle_handover
                if r0 == 2 then
                    goto .exit_ok
                end
                if r0 == 1 then
                    goto .main_loop
                end

                invoke e1000_handle_client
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
                        invoke e1000_ack_irq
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
