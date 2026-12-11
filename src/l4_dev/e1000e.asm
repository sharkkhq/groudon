// src/l4_dev/e1000e.asm — L4 DEV: Bare-Metal Intel e1000e (82574L 8086:10D3) PCIe Gigabit NIC
// Dual-arch (x86_64 + aarch64), non-coherent DMA cache maintenance, legacy 32-entry RX/TX rings.

import "std/mem.asm" as smem
import "l0/errors.asm" as err
import "l0/types.asm" as typ
import "l0/dev_types.asm" as devt
import "l1/mmio.asm" as mmio
import "l1/timer.asm" as timer
import "l2/pmm.asm" as pmm

// ---- Intel 82574L / 82583V / PCH e1000e MMIO Register Offsets ----
E1000_REG_CTRL          = 0x0000
E1000_REG_STATUS        = 0x0008
E1000_REG_EECD          = 0x0010
E1000_REG_EERD          = 0x0014
E1000_REG_CTRL_EXT      = 0x0018
E1000_REG_ICR           = 0x00c0
E1000_REG_ITR           = 0x00c4
E1000_REG_IMS           = 0x00d0
E1000_REG_IMC           = 0x00d8
E1000_REG_IVAR          = 0x00e4            // 82574L/82583V ONLY (FEXTNVM7 on PCH!)
E1000_REG_RCTL          = 0x0100
E1000_REG_TCTL          = 0x0400
E1000_REG_TIPG          = 0x0410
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

// ---- Register Bit Definitions ----
E1000_CTRL_GIO_DIS      = 1 << 2            // GIO Master Disable (drain PCIe DMA before RST)
E1000_CTRL_LRST         = 1 << 3
E1000_CTRL_SLU          = 1 << 6
E1000_CTRL_ILOS         = 1 << 7
E1000_CTRL_RST          = 1 << 26
E1000_CTRL_PHY_RST      = 1 << 31
E1000_CTRL_CLR_MASK     = (1 << 2) | (1 << 3) | (1 << 7) | (1 << 31)
E1000_CTRL_KEEP_MASK    = 0x7fffff73        // ~E1000_CTRL_CLR_MASK & 0xffffffff
E1000_CTRL_EXT_NO_IAME  = 0xf7ffffff        // clear bit 27 (IAME = 0)
E1000_CTRL_EXT_DRV_LOAD = 1 << 28           // signal Intel ME/AMT that OS driver owns NIC

E1000_STATUS_FD         = 1 << 0
E1000_STATUS_LU         = 1 << 1
E1000_STATUS_GIO_EN     = 1 << 19           // GIO Master Enable Status (0 = drained)

E1000_EECD_AUTO_RD      = 1 << 9            // NVM auto-read complete
E1000_EECD_FLASH_DET    = 1 << 19           // ICH/PCH Flash NVM detected (0 on 82574L/82583V)
E1000_EECD_SEC1VAL      = 1 << 22           // ICH/PCH Flash Sector 1 valid (0 on 82574L/82583V)
E1000_EECD_PCH_MASK     = (1 << 19) | (1 << 22)

E1000_EERD_START        = 1 << 0
E1000_EERD_DONE         = 1 << 1

// Interrupt moderation (~128 us: 500 * 256 ns) and RX IP/TCP/UDP checksum offload
E1000_ITR_INIT          = 500
E1000_RXCSUM_INIT       = (1 << 8) | (1 << 9)   // IPOFLD | TUOFLD

// 82574L IVAR (+0x00E4): RxQ0->vec0 valid (0x08), TxQ0->vec0 valid (0x08<<8), Other->vec0 valid (0x08<<16)
E1000_IVAR_INIT         = 0x00080808

E1000_IMS_TXDW          = 1 << 0
E1000_IMS_LSC           = 1 << 2
E1000_IMS_RXDMT0        = 1 << 4
E1000_IMS_RXT0          = 1 << 7
E1000_IMS_RXQ0          = 1 << 20
E1000_IMS_TXQ0          = 1 << 22
E1000_IMS_OTHER         = 1 << 24
E1000_IMS_PCH_MASK      = (1 << 7) | (1 << 4) | (1 << 2) | (1 << 0)
E1000_IMS_82574_MASK    = (1 << 24) | (1 << 22) | (1 << 20) | (1 << 7) | (1 << 4) | (1 << 2) | (1 << 0)

E1000_RCTL_EN           = 1 << 1
E1000_RCTL_BAM          = 1 << 15
E1000_RCTL_SECRC        = 1 << 26
E1000_RCTL_INIT         = (1 << 1) | (1 << 15) | (1 << 26)

E1000_TCTL_EN           = 1 << 1
E1000_TCTL_PSP          = 1 << 3
E1000_TCTL_CT           = 0x0f << 4
E1000_TCTL_COLD_FD      = 0x3f << 12
E1000_TCTL_COLD_HD      = 0x1ff << 12
E1000_TCTL_BASE         = (1 << 1) | (1 << 3) | (0x0f << 4)
E1000_TIPG_INIT         = 0x0060200a

E1000_RAH_AV            = 1 << 31

// ---- Descriptor Ring Geometry & Limits ----
E1000_NRX               = 32
E1000_NTX               = 32
E1000_RING_MASK         = 31
E1000_BUF_SIZE          = 2048
E1000_BUF_PAGES         = 16                // 16 x 4 KiB = 32 x 2 KiB buffers
E1000_MIN_FRAME         = 14
E1000_MAX_FRAME         = 1518
E1000_MTA_DWORDS        = 128

E1000_TXD_CMD_EOP       = 1 << 0
E1000_TXD_CMD_IFCS      = 1 << 1
E1000_TXD_CMD_RS        = 1 << 3
E1000_TXD_CMD_SEND      = (1 << 0) | (1 << 1) | (1 << 3)
E1000_DESC_STAT_DD      = 1 << 0
E1000_DESC_STAT_EOP     = 1 << 1

E1000_RST_TIMEOUT_US    = 100000            // 100 ms max reset wait
E1000_EERD_POLL_MAX     = 20000
E1000_TX_WAIT_LOOPS     = 5000              // 5000 x 10 us = 50 ms max TX wait

// ---- Legacy RX Descriptor (16 bytes) ----
struct E1000RxDesc, layout=c
    addr:       u64                         // +0x00 buffer physical address
    length:     u16                         // +0x08 received byte count
    checksum:   u16                         // +0x0A
    status:     u8                          // +0x0C bit0 = DD, bit1 = EOP
    errors:     u8                          // +0x0D
    special:    u16                         // +0x0E
end
assert E1000RxDesc.SIZE == 16

// ---- Legacy TX Descriptor (16 bytes) ----
struct E1000TxDesc, layout=c
    addr:       u64                         // +0x00 buffer physical address
    length:     u16                         // +0x08 transmit byte count
    cso:        u8                          // +0x0A
    cmd:        u8                          // +0x0B EOP | IFCS | RS
    status:     u8                          // +0x0C bit0 = DD
    css:        u8                          // +0x0D
    special:    u16                         // +0x0E
end
assert E1000TxDesc.SIZE == 16

region bss, nobits, align=64
    e1000_bar0_va:      reserve u64
    e1000_rx_ring_pa:   reserve u64
    e1000_rx_ring_va:   reserve u64
    e1000_tx_ring_pa:   reserve u64
    e1000_tx_ring_va:   reserve u64
    e1000_rx_buf_pa:    reserve u64[E1000_NRX]
    e1000_tx_buf_pa:    reserve u64[E1000_NTX]
    e1000_rx_cur:       reserve u32
    e1000_tx_tail:      reserve u32
    e1000_online:       reserve u32
    e1000_is_82574:     reserve u32
    e1000_mac:          reserve u8[8]
end

region text
    // e1000e_eerd_read(arg0=bar0_va, arg1=word_addr) -> (ret0=u16_word, ret1=err)
    align 4
    contract e1000e_eerd_read
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 32
        stack_net 0
    end
    e1000e_eerd_read:
        do
            let in_bar @ abi.arg0, in_addr @ abi.arg1
            let bar @ abi.s0, polls @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, align 16
                bar = in_bar
                a0 = bar
                a0 += E1000_REG_EERD
                a1 := in_addr
                a1 <<= 2
                a1 |= E1000_EERD_START
                invoke mmio.mmio_write32

                polls = E1000_EERD_POLL_MAX
                while polls ~= 0 do
                    a0 = bar
                    a0 += E1000_REG_EERD
                    invoke mmio.mmio_read32
                    t0 = r0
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

    // e1000e_probe(arg0=bar0_va, cpu) -> ret0=err
    // Brings up an Intel 82574L / e1000e PCIe NIC at mapped MMIO `bar0_va`.
    align 4
    contract e1000e_probe
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 384
        stack_net 0
    end
    e1000e_probe:
        do
            let in_bar @ abi.arg0
            let bar @ abi.s0, i @ abi.s1, ring_va @ abi.s2, pa @ abi.s3, mac_lo @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(w1_s: u64, w2_s: u64), align 16
                if in_bar == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                bar = in_bar

                addr @t0, e1000_online
                t1 = 0
                mem32[t0] = t1:32
                addr @t0, e1000_bar0_va
                mem64[t0] = bar

                // 1. Mask all interrupts, disable RX/TX, and drain PCIe GIO master DMA
                a0 = bar
                a0 += E1000_REG_IMC
                movi @a1, 0xffffffff
                invoke mmio.mmio_write32
                a0 = bar
                a0 += E1000_REG_RCTL
                a1 = 0
                invoke mmio.mmio_write32
                a0 = bar
                a0 += E1000_REG_TCTL
                a1 = 0
                invoke mmio.mmio_write32
                a0 = bar
                a0 += E1000_REG_ICR
                invoke mmio.mmio_read32

                // GIO Master Disable handshake: set CTRL.GIO_MASTER_DISABLE & poll STATUS.GIO_EN == 0 (max 100 ms)
                a0 = bar
                a0 += E1000_REG_CTRL
                invoke mmio.mmio_read32
                a1 := r0
                a1 |= E1000_CTRL_GIO_DIS
                a0 = bar
                a0 += E1000_REG_CTRL
                invoke mmio.mmio_write32

                i = 100
                while i ~= 0 do
                    a0 = bar
                    a0 += E1000_REG_STATUS
                    invoke mmio.mmio_read32
                    movi @t0, E1000_STATUS_GIO_EN
                    r0 &= t0
                    if r0 == 0 then
                        break
                    end
                    a0 = 1000
                    invoke timer.timer_busy_wait_us
                    i -= 1
                end

                // 2. Software reset (CTRL_RST), wait 1 ms, poll CTRL_RST == 0
                a0 = bar
                a0 += E1000_REG_CTRL
                invoke mmio.mmio_read32
                a1 := r0
                movi @t0, E1000_CTRL_RST
                a1 |= t0
                a0 = bar
                a0 += E1000_REG_CTRL
                invoke mmio.mmio_write32

                a0 = 1000
                invoke timer.timer_busy_wait_us

                i = 100
                while i ~= 0 do
                    a0 = bar
                    a0 += E1000_REG_CTRL
                    invoke mmio.mmio_read32
                    movi @t0, E1000_CTRL_RST
                    r0 &= t0
                    if r0 == 0 then
                        break
                    end
                    a0 = 1000
                    invoke timer.timer_busy_wait_us
                    i -= 1
                end
                if i == 0 then
                    r0 = err.ERR_TIMED_OUT
                    goto .done
                end

                // Wait for NVM auto-read completion (EECD.AUTO_RD, bounded 20 ms) before reading RAL0/RAH0
                i = 20
                while i ~= 0 do
                    a0 = bar
                    a0 += E1000_REG_EECD
                    invoke mmio.mmio_read32
                    movi @t0, E1000_EECD_AUTO_RD
                    r0 &= t0
                    if r0 ~= 0 then
                        break
                    end
                    a0 = 1000
                    invoke timer.timer_busy_wait_us
                    i -= 1
                end

                // Classify 82574L/82583V vs Intel PCH (82577/82579/I217/I218/I219) without touching FEXTNVM7:
                // On PCH, EECD has FLASH_DETECTED(19)/SEC1VAL(22) set and 0x00E4 is NVM-loaded FEXTNVM7;
                // on 82574L/82583V, EECD bits 31:16 are reserved 0 and IVAR(0x00E4) resets to 0 after CTRL.RST.
                t1 = 0
                a0 = bar
                a0 += E1000_REG_EECD
                invoke mmio.mmio_read32
                movi @t0, E1000_EECD_PCH_MASK
                r0 &= t0
                if r0 == 0 then
                    a0 = bar
                    a0 += E1000_REG_IVAR
                    invoke mmio.mmio_read32
                    if r0 == 0 then
                        t1 = 1
                    end
                end
                addr @t0, e1000_is_82574
                mem32[t0] = t1:32

                // Re-mask interrupts & clear ICR after reset
                a0 = bar
                a0 += E1000_REG_IMC
                movi @a1, 0xffffffff
                invoke mmio.mmio_write32
                a0 = bar
                a0 += E1000_REG_ICR
                invoke mmio.mmio_read32

                // 3. Set Link Up (CTRL_SLU) & clear GIO_DIS / LRST / ILOS / PHY_RST
                a0 = bar
                a0 += E1000_REG_CTRL
                invoke mmio.mmio_read32
                movi @t0, E1000_CTRL_KEEP_MASK
                r0 &= t0
                r0 |= E1000_CTRL_SLU
                a1 := r0
                a0 = bar
                a0 += E1000_REG_CTRL
                invoke mmio.mmio_write32

                // 4. Probe 6-byte MAC address: try RAL0/RAH0 first, fallback to EERD words 0..2 (82574L/82583V ONLY)
                movi @a0, E1000_REG_RAL0
                a0 += bar
                invoke mmio.mmio_read32
                mac_lo := r0
                movi @a0, E1000_REG_RAH0
                a0 += bar
                invoke mmio.mmio_read32
                pa = r0
                pa &= 0xffff

                // Valid MAC check: non-zero and not 0xFFFFFFFFFFFF
                t0 = mac_lo
                t0 |= pa
                if t0 ~= 0 then
                    movi @t1, 0xffffffff
                    if mac_lo ~= t1 then
                        goto .mac_from_rar
                    end
                    movi @t1, 0xffff
                    if pa ~= t1 then
                        goto .mac_from_rar
                    end
                end

                // Never touch EERD (+0x0014) on PCH I217/I218/I219 where no SPI EEPROM exists
                addr @t0, e1000_is_82574
                t1:32 = mem32[t0]
                if t1:32 == 0 then
                    r0 = err.ERR_IO
                    goto .done
                end

                // Fallback: read EEPROM words 0, 1, 2 via EERD and write back RAL0 / RAH0 | AV
                a0 := bar
                a1 = 0
                invoke e1000e_eerd_read
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                mac_lo := r0
                a0 := bar
                a1 = 1
                invoke e1000e_eerd_read
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                mem64[stack + frame.w1_s] = r0
                a0 := bar
                a1 = 2
                invoke e1000e_eerd_read
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                mem64[stack + frame.w2_s] = r0

                t0 = mem64[stack + frame.w1_s]
                t0 <<= 16
                mac_lo |= t0                        // mac_lo = ral0 = word0 | (word1 << 16)
                pa = mem64[stack + frame.w2_s]      // pa = rah0_lo16 = word2

                movi @a0, E1000_REG_RAL0
                a0 += bar
                a1 := mac_lo
                invoke mmio.mmio_write32

            .mac_from_rar:
                // Ensure RAH0 Address Valid bit (bit 31) is set
                movi @a0, E1000_REG_RAH0
                a0 += bar
                a1 = pa
                movi @t0, E1000_RAH_AV
                a1 |= t0
                invoke mmio.mmio_write32

                // Store 6-byte MAC in e1000_mac[0..5]
                addr @t0, e1000_mac
                mem32[t0 + 0] = mac_lo:32
                mem16[t0 + 4] = pa

                // 5. Clear Multicast Table Array (MTA +0x5200..+0x53FC, 128 dwords)
                i = 0
                while i <u E1000_MTA_DWORDS do
                    movi @a0, E1000_REG_MTA
                    a0 += bar
                    t0 = i
                    t0 <<= 2
                    a0 += t0
                    a1 = 0
                    invoke mmio.mmio_write32
                    i += 1
                end

                // 6. Allocate RX & TX descriptor rings (4 KiB each, zeroed) using HHDM WB VA + explicit DMA cache sync
                // Avoids ARM64 mismatched memory-type alias (WB HHDM vs UC MMIO on the same PMM physical page).
                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                pa := r0
                movi @ring_va, typ.RUBY_HHDM_BASE
                ring_va += pa
                addr @t0, e1000_rx_ring_pa
                mem64[t0] = pa
                addr @t0, e1000_rx_ring_va
                mem64[t0] = ring_va

                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                pa := r0
                movi @t1, typ.RUBY_HHDM_BASE
                t1 += pa
                addr @t0, e1000_tx_ring_pa
                mem64[t0] = pa
                addr @t0, e1000_tx_ring_va
                mem64[t0] = t1
                a0 := t1
                a1 = typ.PAGE_SIZE
                a2 = devt.DMA_SYNC_FOR_CPU
                invoke mmio.dma_cache_sync

                // 7. Allocate 16 x 4 KiB pages for 32 x 2 KiB RX buffers and populate HHDM WB RX ring
                i = 0
                while i <u E1000_BUF_PAGES do
                    a0 = 1
                    invoke pmm.pmm_alloc_zero_page
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    pa := r0
                    // Flush zeros & invalidate RX buffer page before controller DMA
                    movi @a0, typ.RUBY_HHDM_BASE
                    a0 += pa
                    a1 = typ.PAGE_SIZE
                    a2 = devt.DMA_SYNC_FOR_CPU
                    invoke mmio.dma_cache_sync

                    // Slot (i*2) = pa, Slot (i*2 + 1) = pa + 2048
                    t0 = i
                    t0 <<= 1
                    addr @t1, e1000_rx_buf_pa
                    mem64[t1 + t0 * 8] = pa
                    a0 = pa
                    a0 += E1000_BUF_SIZE
                    a1 = t0
                    a1 += 1
                    mem64[t1 + a1 * 8] = a0

                    // Populate RX descriptors (i*2) and (i*2 + 1) via HHDM WB ring VA
                    t0 <<= 4                        // (i*2) * 16
                    t0 += ring_va
                    mem64[t0 + E1000RxDesc.addr] = pa
                    t1 = 0
                    mem8[t0 + E1000RxDesc.status] = t1
                    t0 += E1000RxDesc.SIZE
                    mem64[t0 + E1000RxDesc.addr] = a0
                    mem8[t0 + E1000RxDesc.status] = t1

                    i += 1
                end

                // Flush & invalidate RX descriptor ring to PoC before publishing RDBAL/RDT
                a0 := ring_va
                a1 = typ.PAGE_SIZE
                a2 = devt.DMA_SYNC_FOR_CPU
                invoke mmio.dma_cache_sync

                // 8. Allocate 16 x 4 KiB pages for 32 x 2 KiB TX staging buffers
                i = 0
                while i <u E1000_BUF_PAGES do
                    a0 = 1
                    invoke pmm.pmm_alloc_zero_page
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    pa := r0
                    t0 = i
                    t0 <<= 1
                    addr @t1, e1000_tx_buf_pa
                    mem64[t1 + t0 * 8] = pa
                    a0 = pa
                    a0 += E1000_BUF_SIZE
                    a1 = t0
                    a1 += 1
                    mem64[t1 + a1 * 8] = a0
                    i += 1
                end

                // Order TX ring setup before publishing TDBAL/TDT
                invoke mmio.wmb

                // 9. Program RX ring registers (RDBAL/H, RDLEN, RDH=0, RDT=0 -> RCTL -> RDT=31)
                addr @t0, e1000_rx_ring_pa
                pa = mem64[t0]
                movi @a0, E1000_REG_RDBAL
                a0 += bar
                a1 = pa
                movi @t0, 0xffffffff
                a1 &= t0
                invoke mmio.mmio_write32
                movi @a0, E1000_REG_RDBAH
                a0 += bar
                a1 = pa
                a1 >>= 32
                invoke mmio.mmio_write32
                movi @a0, E1000_REG_RDLEN
                a0 += bar
                a1 = E1000_NRX * E1000RxDesc.SIZE
                invoke mmio.mmio_write32
                movi @a0, E1000_REG_RDH
                a0 += bar
                a1 = 0
                invoke mmio.mmio_write32
                movi @a0, E1000_REG_RDT
                a0 += bar
                a1 = 0
                invoke mmio.mmio_write32

                // Enable RX IP/TCP/UDP checksum offload (RXCSUM +0x5000)
                movi @a0, E1000_REG_RXCSUM
                a0 += bar
                movi @a1, E1000_RXCSUM_INIT
                invoke mmio.mmio_write32

                a0 = bar
                a0 += E1000_REG_RCTL
                movi @a1, E1000_RCTL_INIT
                invoke mmio.mmio_write32

                movi @a0, E1000_REG_RDT
                a0 += bar
                a1 = E1000_NRX - 1
                invoke mmio.mmio_write32

                // 10. Program TX ring registers (TDBAL/H, TDLEN, TDH=0, TDT=0, TIPG, duplex-aware TCTL)
                addr @t0, e1000_tx_ring_pa
                pa = mem64[t0]
                movi @a0, E1000_REG_TDBAL
                a0 += bar
                a1 = pa
                movi @t0, 0xffffffff
                a1 &= t0
                invoke mmio.mmio_write32
                movi @a0, E1000_REG_TDBAH
                a0 += bar
                a1 = pa
                a1 >>= 32
                invoke mmio.mmio_write32
                movi @a0, E1000_REG_TDLEN
                a0 += bar
                a1 = E1000_NTX * E1000TxDesc.SIZE
                invoke mmio.mmio_write32
                movi @a0, E1000_REG_TDH
                a0 += bar
                a1 = 0
                invoke mmio.mmio_write32
                movi @a0, E1000_REG_TDT
                a0 += bar
                a1 = 0
                invoke mmio.mmio_write32
                a0 = bar
                a0 += E1000_REG_TIPG
                movi @a1, E1000_TIPG_INIT
                invoke mmio.mmio_write32

                a0 = bar
                a0 += E1000_REG_STATUS
                invoke mmio.mmio_read32
                r0 &= E1000_STATUS_FD
                movi @a1, E1000_TCTL_BASE
                if r0 ~= 0 then
                    movi @t0, E1000_TCTL_COLD_FD
                    a1 |= t0
                else
                    movi @t0, E1000_TCTL_COLD_HD
                    a1 |= t0
                end
                a0 = bar
                a0 += E1000_REG_TCTL
                invoke mmio.mmio_write32

                // Reset software ring cursors
                t1 = 0
                addr @t0, e1000_rx_cur
                mem32[t0] = t1:32
                addr @t0, e1000_tx_tail
                mem32[t0] = t1:32

                // 11. Set CTRL_EXT.DRV_LOAD & IAME=0, program ITR (~128 us), gate IVAR (+0x00E4) to 82574L/82583V ONLY
                a0 = bar
                a0 += E1000_REG_CTRL_EXT
                invoke mmio.mmio_read32
                movi @t0, E1000_CTRL_EXT_NO_IAME
                r0 &= t0
                movi @t0, E1000_CTRL_EXT_DRV_LOAD
                r0 |= t0
                a1 := r0
                a0 = bar
                a0 += E1000_REG_CTRL_EXT
                invoke mmio.mmio_write32

                a0 = bar
                a0 += E1000_REG_ITR
                movi @a1, E1000_ITR_INIT
                invoke mmio.mmio_write32

                addr @t0, e1000_is_82574
                t1:32 = mem32[t0]
                if t1:32 ~= 0 then
                    a0 = bar
                    a0 += E1000_REG_IVAR
                    movi @a1, E1000_IVAR_INIT
                    invoke mmio.mmio_write32
                end

                a0 = bar
                a0 += E1000_REG_ICR
                invoke mmio.mmio_read32

                addr @t0, e1000_is_82574
                t1:32 = mem32[t0]
                if t1:32 ~= 0 then
                    movi @a1, E1000_IMS_82574_MASK
                else
                    movi @a1, E1000_IMS_PCH_MASK
                end
                a0 = bar
                a0 += E1000_REG_IMS
                invoke mmio.mmio_write32

                // Mark NIC online
                t1 = 1
                addr @t0, e1000_online
                mem32[t0] = t1:32
                r0 = err.OK
            .done:
            end
            ret
        end

    // e1000e_is_online() -> ret0 (1 if online, 0 otherwise)
    align 4
    contract e1000e_is_online
        inputs    none
        outputs   abi.ret0
        clobbers  abi.ret0, abi.t0
        stack_max 0
        stack_net 0
    end
    e1000e_is_online:
        do
            let r0 @ abi.ret0, t0 @ abi.t0
            addr @t0, e1000_online
            r0:32 = mem32[t0]
            ret
        end

    // e1000e_get_mac(arg0=out_6b_va) — copies 6-byte hardware MAC address to out_6b_va
    align 4
    contract e1000e_get_mac
        inputs    abi.arg0
        outputs   none
        clobbers  abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    e1000e_get_mac:
        do
            let dst @ abi.arg0, src @ abi.t0, v @ abi.t1
            if dst == 0 then
                ret
            end
            addr @src, e1000_mac
            v:32 = mem32[src + 0]
            mem32[dst + 0] = v:32
            v = mem16[src + 4]
            mem16[dst + 4] = v
            ret
        end

    // e1000e_link_up() -> ret0 (1 if STATUS.LU == 1, else 0)
    align 4
    contract e1000e_link_up
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.ret0, abi.t0, flags
        stack_max 16
        stack_net 0
    end
    e1000e_link_up:
        do
            let a0 @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, align 16
                addr @t0, e1000_online
                r0:32 = mem32[t0]
                if r0:32 == 0 then
                    r0 = 0
                    goto .done
                end
                addr @t0, e1000_bar0_va
                a0 = mem64[t0]
                a0 += E1000_REG_STATUS
                invoke mmio.mmio_read32
                r0 >>= 1
                r0 &= 1
            .done:
            end
            ret
        end

    // e1000e_tx(arg0=frame_va, arg1=frame_len) -> ret0=err
    // Stages Ethernet frame into next TX slot, triggers TDT, and awaits DD with bounded timeout.
    align 4
    contract e1000e_tx
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 128
        stack_net 0
    end
    e1000e_tx:
        do
            let in_va @ abi.arg0, in_len @ abi.arg1
            let idx @ abi.s0, flen @ abi.s1, desc @ abi.s2, buf_pa @ abi.s3, polls @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                addr @t0, e1000_online
                t1:32 = mem32[t0]
                if t1:32 == 0 then
                    r0 = err.ERR_DEVICE_LOST
                    goto .done
                end
                if in_va == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                if in_len <u E1000_MIN_FRAME then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                if in_len >u E1000_MAX_FRAME then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                flen = in_len
                addr @t0, e1000_tx_tail
                idx:32 = mem32[t0]
                idx &= E1000_RING_MASK

                // Copy frame into DMA-safe contiguous TX staging buffer & sync FOR_DEV
                addr @t0, e1000_tx_buf_pa
                buf_pa = mem64[t0 + idx * 8]
                movi @a0, typ.RUBY_HHDM_BASE
                a0 += buf_pa
                a1 := in_va
                a2 := flen
                invoke smem.copy

                movi @a0, typ.RUBY_HHDM_BASE
                a0 += buf_pa
                a1 := flen
                a2 = devt.DMA_SYNC_FOR_DEV
                invoke mmio.dma_cache_sync

                // Populate legacy TX descriptor via HHDM WB ring VA & clean to PoC before ringing TDT
                addr @t0, e1000_tx_ring_va
                desc = mem64[t0]
                t1 = idx
                t1 <<= 4
                desc += t1
                mem64[desc + E1000TxDesc.addr] = buf_pa
                mem16[desc + E1000TxDesc.length] = flen
                t0 = 0
                mem8[desc + E1000TxDesc.cso] = t0
                t1 = E1000_TXD_CMD_SEND
                mem8[desc + E1000TxDesc.cmd] = t1
                mem8[desc + E1000TxDesc.status] = t0
                mem8[desc + E1000TxDesc.css] = t0
                mem16[desc + E1000TxDesc.special] = t0
                a0 := desc
                a1 = E1000TxDesc.SIZE
                a2 = devt.DMA_SYNC_FOR_DEV
                invoke mmio.dma_cache_sync

                // Advance TDT to kick hardware DMA
                a1 = idx
                a1 += 1
                a1 &= E1000_RING_MASK
                addr @t0, e1000_tx_tail
                mem32[t0] = a1:32
                addr @t0, e1000_bar0_va
                movi @a0, E1000_REG_TDT
                t0 = mem64[t0]
                a0 += t0
                invoke mmio.mmio_write32

                // Wait for Descriptor Done (DD) with bounded timeout (~50 ms max)
                polls = E1000_TX_WAIT_LOOPS
                while polls ~= 0 do
                    a0 := desc
                    a1 = E1000TxDesc.SIZE
                    a2 = devt.DMA_SYNC_FOR_CPU
                    invoke mmio.dma_cache_sync
                    t0 = mem8[desc + E1000TxDesc.status]
                    t0 &= E1000_DESC_STAT_DD
                    if t0 ~= 0 then
                        r0 = err.OK
                        goto .done
                    end
                    a0 = 10
                    invoke timer.timer_busy_wait_us
                    polls -= 1
                end
                r0 = err.ERR_TIMED_OUT
            .done:
            end
            ret
        end

    // e1000e_rx_pop(arg0=out_va, arg1=max_len) -> (ret0=rx_len, ret1=err)
    // Pops one completed Ethernet frame from the RX ring, recycles descriptor, advances RDT.
    align 4
    contract e1000e_rx_pop
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    e1000e_rx_pop:
        do
            let in_out @ abi.arg0, in_max @ abi.arg1
            let out_va @ abi.s0, max_l @ abi.s1, idx @ abi.s2, desc @ abi.s3, rx_len @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                addr @t0, e1000_online
                t1:32 = mem32[t0]
                if t1:32 == 0 then
                    r0 = 0
                    r1 = err.ERR_DEVICE_LOST
                    goto .done
                end
                if in_out == 0 then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end
                if in_max == 0 then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end

                out_va = in_out
                max_l = in_max

                // Bounded scan across up to E1000_NRX descriptors, dropping CRC-errored or fragmented frames
                rx_len = E1000_NRX
                while rx_len ~= 0 do
                    addr @t0, e1000_rx_cur
                    idx:32 = mem32[t0]
                    idx &= E1000_RING_MASK

                    addr @t0, e1000_rx_ring_va
                    desc = mem64[t0]
                    t1 = idx
                    t1 <<= 4
                    desc += t1

                    a0 := desc
                    a1 = E1000RxDesc.SIZE
                    a2 = devt.DMA_SYNC_FOR_CPU
                    invoke mmio.dma_cache_sync
                    t0 = mem8[desc + E1000RxDesc.status]
                    t1 = t0
                    t1 &= E1000_DESC_STAT_DD
                    if t1 == 0 then
                        r0 = 0
                        r1 = err.ERR_AGAIN
                        goto .done
                    end

                    // Require EOP (bit 1) set AND errors == 0; otherwise recycle descriptor and try next
                    t1 = t0
                    t1 &= E1000_DESC_STAT_EOP
                    if t1 ~= 0 then
                        t1 = mem8[desc + E1000RxDesc.errors]
                        if t1 == 0 then
                            goto .valid_rx
                        end
                    end

                    // Drop bad/fragmented descriptor, recycle ownership to hardware, advance RDT
                    t0 = 0
                    mem16[desc + E1000RxDesc.length] = t0
                    mem8[desc + E1000RxDesc.status] = t0
                    mem8[desc + E1000RxDesc.errors] = t0
                    a0 := desc
                    a1 = E1000RxDesc.SIZE
                    a2 = devt.DMA_SYNC_FOR_DEV
                    invoke mmio.dma_cache_sync

                    t1 = idx
                    t1 += 1
                    t1 &= E1000_RING_MASK
                    addr @t0, e1000_rx_cur
                    mem32[t0] = t1:32

                    addr @t0, e1000_bar0_va
                    movi @a0, E1000_REG_RDT
                    t0 = mem64[t0]
                    a0 += t0
                    a1 := idx
                    invoke mmio.mmio_write32

                    rx_len -= 1
                end
                r0 = 0
                r1 = err.ERR_AGAIN
                goto .done

            .valid_rx:
                // Clamp DMA-reported length against both buffer size and caller buffer
                rx_len = mem16[desc + E1000RxDesc.length]
                if rx_len >u E1000_BUF_SIZE then
                    rx_len = E1000_BUF_SIZE
                end
                if rx_len >u max_l then
                    rx_len = max_l
                end

                if rx_len ~= 0 then
                    addr @t0, e1000_rx_buf_pa
                    a0 = mem64[t0 + idx * 8]
                    movi @t1, typ.RUBY_HHDM_BASE
                    a0 += t1
                    a1 := rx_len
                    a2 = devt.DMA_SYNC_FOR_CPU
                    invoke mmio.dma_cache_sync

                    addr @t0, e1000_rx_buf_pa
                    a1 = mem64[t0 + idx * 8]
                    movi @t1, typ.RUBY_HHDM_BASE
                    a1 += t1
                    a0 := out_va
                    a2 := rx_len
                    invoke smem.copy
                end

                // Clear descriptor status/errors/length and flush to PoC before returning ownership to hardware
                t0 = 0
                mem16[desc + E1000RxDesc.length] = t0
                mem8[desc + E1000RxDesc.status] = t0
                mem8[desc + E1000RxDesc.errors] = t0
                a0 := desc
                a1 = E1000RxDesc.SIZE
                a2 = devt.DMA_SYNC_FOR_DEV
                invoke mmio.dma_cache_sync

                // Advance software cursor & publish recycled slot `idx` to RDT
                t1 = idx
                t1 += 1
                t1 &= E1000_RING_MASK
                addr @t0, e1000_rx_cur
                mem32[t0] = t1:32

                addr @t0, e1000_bar0_va
                movi @a0, E1000_REG_RDT
                t0 = mem64[t0]
                a0 += t0
                a1 := idx
                invoke mmio.mmio_write32

                r0 := rx_len
                r1 = err.OK
            .done:
            end
            ret
        end

    // e1000e_handle_irq() -> ret0=icr
    // Reads ICR (+0x00C0) to acknowledge hardware interrupt causes and returns raw ICR value.
    align 4
    contract e1000e_handle_irq
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.ret0, abi.t0, flags
        stack_max 16
        stack_net 0
    end
    e1000e_handle_irq:
        do
            let a0 @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, align 16
                addr @t0, e1000_online
                r0:32 = mem32[t0]
                if r0:32 == 0 then
                    r0 = 0
                    goto .done
                end
                addr @t0, e1000_bar0_va
                a0 = mem64[t0]
                a0 += E1000_REG_ICR
                invoke mmio.mmio_read32
            .done:
            end
            ret
        end
end
