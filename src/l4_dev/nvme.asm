// src/l4_dev/nvme.asm — L4 DEV: Bare-Metal Dual-Arch NVMe PCIe Block Driver
// Implements NVMe 1.4/2.0 Controller Bringup, Admin & I/O Queues, PRP1/PRP2/PRP-List Scatter-Gather,
// ARM64 Non-Coherent DMA Cache Coherency, FLUSH, and DATASET MANAGEMENT (Deallocate).
// G5 Acyclic DAG: imports ONLY l0/*, l1/*, l2/*; zero bytes emitted outside region blocks.

import "l0/errors.asm" as err
import "l0/types.asm" as typ
import "l0/dev_types.asm" as devt
import "l1/mmio.asm" as mmio
import "l1/timer.asm" as timer
import "l2/pmm.asm" as pmm

// ---- NVMe Controller MMIO Register Offsets (BAR0) ----
NVME_REG_CAP           = 0x0000
NVME_REG_VS            = 0x0008
NVME_REG_INTMS         = 0x000c
NVME_REG_INTMC         = 0x0010
NVME_REG_CC            = 0x0014
NVME_REG_CSTS          = 0x001c
NVME_REG_AQA           = 0x0024
NVME_REG_ASQ           = 0x0028
NVME_REG_ASQ_HI        = 0x002c
NVME_REG_ACQ           = 0x0030
NVME_REG_ACQ_HI        = 0x0034
NVME_REG_DBS           = 0x1000

// ---- NVMe CC / CSTS Bitfields ----
NVME_CC_EN             = 1 << 0
// EN(1) | CSS(0<<4) | MPS(0<<7) | AMS(0<<11) | SHN(0<<14) | IOSQES(6<<16) | IOCQES(4<<20)
NVME_CC_ENABLE_VAL     = 0x00460001
NVME_CSTS_RDY          = 1 << 0
NVME_CSTS_CFS          = 1 << 1

// ---- NVMe Queue Geometry & Limits ----
NVME_QUEUE_DEPTH       = 64
NVME_AQA_VAL           = 0x003f003f             // ((63 << 16) | 63)
NVME_MAX_PRP_ENTRIES   = 512                    // 4 KiB page / 8 B per PRP entry
NVME_MAX_XFER_BYTES    = 512 * 4096             // 2 MiB max per single PRP-list command
NVME_MAX_SECTORS_512   = 0x0040000000000000     // 2^54 sectors (prevents << 9 u64 wrap)

// ---- NVMe Admin & NVM Command Opcodes ----
NVME_ADMIN_CREATE_IOSQ = 0x01
NVME_ADMIN_CREATE_IOCQ = 0x05
NVME_ADMIN_IDENTIFY    = 0x06

NVME_NVM_FLUSH         = 0x00
NVME_NVM_WRITE         = 0x01
NVME_NVM_READ          = 0x02
NVME_NVM_DSM           = 0x09

// ---- Identify & Dataset Management Constants ----
NVME_CNS_NS            = 0
NVME_CNS_CTRL          = 1
NVME_IDENT_MDTS_OFF    = 0x004d
NVME_IDENT_ONCS_OFF    = 0x0208
NVME_ONCS_DSM          = 1 << 2
NVME_NS_NSZE_OFF       = 0x0000
NVME_NS_FLBAS_OFF      = 0x001a
NVME_NS_LBAF0_OFF      = 0x0080
NVME_DSM_AD            = 1 << 2                 // Attribute: Deallocate

// ---- Bounded Wait Timeouts (nanoseconds) ----
NVME_TIMEOUT_UNIT_NS   = 500000000              // 500 ms per CAP.TO unit
NVME_TIMEOUT_MIN_NS    = 2000000000             // 2 s minimum ready timeout
NVME_TIMEOUT_MAX_NS    = 5000000000             // 5 s cap on ready timeout
NVME_TIMEOUT_CMD_NS    = 5000000000             // 5 s command completion timeout
NVME_TIMEOUT_CLEAN_NS  = 500000000              // 500 ms controller disable wait on cleanup

// ---- NVMe Submission Queue Entry (64 bytes) ----
struct NvmeSqe, layout=c
    opcode:   u8                                // +0x00  CDW0[7:0]
    flags:    u8                                // +0x01  CDW0[15:8] (PSDT=00 PRP)
    cid:      u16                               // +0x02  CDW0[31:16] Command Identifier
    nsid:     u32                               // +0x04  CDW1 Namespace Identifier
    rsvd2:    u64                               // +0x08  CDW2..3 Reserved
    mptr:     u64                               // +0x10  CDW4..5 Metadata Pointer
    prp1:     u64                               // +0x18  CDW6..7 PRP Entry 1
    prp2:     u64                               // +0x20  CDW8..9 PRP Entry 2
    cdw10:    u32                               // +0x28  CDW10
    cdw11:    u32                               // +0x2C  CDW11
    cdw12:    u32                               // +0x30  CDW12
    cdw13:    u32                               // +0x34  CDW13
    cdw14:    u32                               // +0x38  CDW14
    cdw15:    u32                               // +0x3C  CDW15
end
assert NvmeSqe.SIZE == 64

// ---- NVMe Completion Queue Entry (16 bytes) ----
struct NvmeCqe, layout=c
    dw0:      u32                               // +0x00  Command Specific
    dw1:      u32                               // +0x04  Reserved
    sq_head:  u16                               // +0x08  SQ Head Pointer
    sq_id:    u16                               // +0x0A  SQ Identifier
    cid:      u16                               // +0x0C  Command Identifier
    status:   u16                               // +0x0E  bit 0 = Phase Tag (P), bits 15:1 = Status Field
end
assert NvmeCqe.SIZE == 16

// ---- NVMe Dataset Management Range Definition (16 bytes) ----
struct NvmeDsmRange, layout=c
    context_attr: u32                           // +0x00  Context Attributes (0)
    nlb:          u32                           // +0x04  Length in logical blocks (1-based)
    slba:         u64                           // +0x08  Starting LBA
end
assert NvmeDsmRange.SIZE == 16

// ---- Per-Queue Pair Runtime State (64 bytes, 1 cache line) ----
struct NvmeQueue, layout=c
    sq_pa:    u64                               // +0x00  Submission Queue PA
    sq_va:    u64                               // +0x08  Submission Queue HHDM VA
    cq_pa:    u64                               // +0x10  Completion Queue PA
    cq_va:    u64                               // +0x18  Completion Queue HHDM VA
    qid:      u32                               // +0x20  0 = Admin, 1 = I/O
    depth:    u32                               // +0x24  Entries in queue (2..64)
    sq_tail:  u32                               // +0x28  Next SQ slot index
    cq_head:  u32                               // +0x2C  Next CQ slot index
    cq_phase: u32                               // +0x30  Expected CQ Phase bit (1 initially)
    next_cid: u32                               // +0x34  Monotonic Command ID counter
    pad:      u64                               // +0x38
end
assert NvmeQueue.SIZE == 64

region bss, nobits, align=64
    nvme_admin_q:        reserve u8[NvmeQueue.SIZE]
    nvme_io_q:           reserve u8[NvmeQueue.SIZE]
    nvme_bar0_va:        reserve u64            // BAR0 UC MMIO virtual base
    nvme_ident_pa:       reserve u64            // 4 KiB Identify / DSM scratch page PA
    nvme_ident_va:       reserve u64            // 4 KiB Identify / DSM scratch page HHDM VA
    nvme_prp_pa:         reserve u64            // 4 KiB PRP2 list page PA
    nvme_prp_va:         reserve u64            // 4 KiB PRP2 list page HHDM VA
    nvme_cap_sectors:    reserve u64            // Namespace 1 capacity in 512-byte sectors
    nvme_max_xfer_bytes: reserve u64            // Max bytes per single I/O command (<= 2 MiB & MDTS)
    nvme_dstrd:          reserve u32            // Raw CAP.DSTRD [3:0]
    nvme_dstrd_bytes:    reserve u32            // Doorbell stride in bytes = 4 << DSTRD
    nvme_lba_shift:      reserve u32            // Active LBADS (9..12)
    nvme_oncs:           reserve u32            // Identify Controller ONCS capability bits
    nvme_online:         reserve u32            // 1 when controller & I/O Q1 are online
    nvme_pad:            reserve u32
end

region text
    // ---- Internal: nvme_wait_csts_rdy(arg0=bar0_va, arg1=want_rdy, arg2=timeout_ns) -> ret0=err ----
    // Polls CSTS.RDY until it matches want_rdy (0 or 1), checking CSTS.CFS fatal bit when enabling.
    align 4
    contract nvme_wait_csts_rdy
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    nvme_wait_csts_rdy:
        do
            let in_bar @ abi.arg0, in_want @ abi.arg1, in_to @ abi.arg2
            let bar @ abi.s0, want @ abi.s1, t_start @ abi.s2, t_lim @ abi.s3, spins @ abi.s4
            let a0 @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                bar = in_bar
                want = in_want
                t_lim = in_to
                invoke timer.timer_now_ns
                t_start := r0
                spins = 0

                while spins >=u 0 do
                    a0 = bar
                    a0 += NVME_REG_CSTS
                    invoke mmio.mmio_read32
                    movi @t0, 0xffffffff
                    if r0 == t0 then
                        r0 = err.ERR_DEVICE_LOST
                        goto .done
                    end
                    if want ~= 0 then
                        t0 = r0
                        t0 &= NVME_CSTS_CFS
                        if t0 ~= 0 then
                            r0 = err.ERR_IO
                            goto .done
                        end
                    end
                    t0 = r0
                    t0 &= NVME_CSTS_RDY
                    if t0 == want then
                        r0 = err.OK
                        goto .done
                    end
                    spins += 1
                    movi @t0, 0xffffffff
                    if spins >=u t0 then
                        r0 = err.ERR_TIMED_OUT
                        goto .done
                    end
                    t0 = spins
                    t0 &= 63
                    if t0 == 0 then
                        invoke timer.timer_now_ns
                        t1 = r0
                        t1 -= t_start
                        if t1 >=u t_lim then
                            r0 = err.ERR_TIMED_OUT
                            goto .done
                        end
                    end
                    if_arch x86
                        pause
                    elseif_arch aarch64
                        yield
                    end
                end
                r0 = err.ERR_TIMED_OUT
            .done:
            end
            ret
        end

    // ---- Internal: nvme_prepare_sqe(arg0=queue_ptr) -> ret0=sqe_va ----
    // Zeroes the next 64-byte SQ slot at q.sq_va + q.sq_tail * 64 and returns its VA.
    align 4
    contract nvme_prepare_sqe
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.arg0, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    nvme_prepare_sqe:
        do
            let q @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            t0:32 = mem32[q + NvmeQueue.sq_tail]
            t0 <<= 6
            r0 = mem64[q + NvmeQueue.sq_va]
            r0 += t0
            t1 = 0
            mem64[r0 + 0x00] = t1
            mem64[r0 + 0x08] = t1
            mem64[r0 + 0x10] = t1
            mem64[r0 + 0x18] = t1
            mem64[r0 + 0x20] = t1
            mem64[r0 + 0x28] = t1
            mem64[r0 + 0x30] = t1
            mem64[r0 + 0x38] = t1
            ret
        end

    // ---- Internal: nvme_commit_and_wait(arg0=queue_ptr) -> ret0=err ----
    // Assigns CID, syncs SQE to device, rings SQ Tail Doorbell, polls CQ with DMA sync & phase check,
    // rings CQ Head Doorbell, and verifies matching CID and zero NVMe Status Field.
    align 4
    contract nvme_commit_and_wait
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 112
        stack_net 0
    end
    nvme_commit_and_wait:
        do
            let in_q @ abi.arg0
            let q @ abi.s0, cid @ abi.s1, t_start @ abi.s2, spins @ abi.s3, cqe_va @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(st_s: u64, bar_s: u64), align 16
                q = in_q
                addr @t0, nvme_bar0_va
                t0 = mem64[t0]
                mem64[stack + frame.bar_s] = t0

                // 1. Assign non-zero 16-bit CID into current SQ slot
                cid:32 = mem32[q + NvmeQueue.next_cid]
                cid += 1
                cid &= 0xffff
                if cid == 0 then
                    cid = 1
                end
                mem32[q + NvmeQueue.next_cid] = cid:32

                t0:32 = mem32[q + NvmeQueue.sq_tail]
                t1 = t0
                t1 <<= 6
                a0 = mem64[q + NvmeQueue.sq_va]
                a0 += t1
                mem16[a0 + NvmeSqe.cid] = cid

                // 2. Clean SQE cache line to PoC before ringing doorbell (ARM64 DMA coherency)
                a1 = NvmeSqe.SIZE
                a2 = devt.DMA_SYNC_FOR_DEV
                invoke mmio.dma_cache_sync

                // 3. Advance sq_tail modulo depth and ring SQyTDBL
                t0:32 = mem32[q + NvmeQueue.sq_tail]
                t0 += 1
                t1:32 = mem32[q + NvmeQueue.depth]
                if t0 >=u t1 then
                    t0 = 0
                end
                mem32[q + NvmeQueue.sq_tail] = t0:32

                a1 := t0                                // new sq_tail
                t0:32 = mem32[q + NvmeQueue.qid]
                t0 <<= 1                                // 2 * qid
                addr @t1, nvme_dstrd_bytes
                t1:32 = mem32[t1]
                t0 *= t1                                // (2 * qid) * dstrd_bytes
                a0 = mem64[stack + frame.bar_s]
                movi @t1, NVME_REG_DBS
                a0 += t1
                a0 += t0
                invoke mmio.mmio_write32

                // 4. Poll CQ head until matching phase & CID arrive or bounded timeout expires
                invoke timer.timer_now_ns
                t_start := r0
                spins = 0

                while spins >=u 0 do
                    t0:32 = mem32[q + NvmeQueue.cq_head]
                    t0 <<= 4                            // cq_head * 16
                    cqe_va = mem64[q + NvmeQueue.cq_va]
                    cqe_va += t0

                    a0 := cqe_va
                    a1 = NvmeCqe.SIZE
                    a2 = devt.DMA_SYNC_FOR_CPU
                    invoke mmio.dma_cache_sync

                    t0 = mem16[cqe_va + NvmeCqe.status]
                    mem64[stack + frame.st_s] = t0
                    t0 &= 1
                    t1:32 = mem32[q + NvmeQueue.cq_phase]
                    if t0 == t1 then
                        // Valid completion arrived: read CID, advance CQ head, toggle phase on wrap, ring CQyHDBL
                        t1 = mem16[cqe_va + NvmeCqe.cid]
                        t1 <<= 16
                        t0 = mem64[stack + frame.st_s]
                        t0 |= t1
                        mem64[stack + frame.st_s] = t0

                        t0:32 = mem32[q + NvmeQueue.cq_head]
                        t0 += 1
                        a2:32 = mem32[q + NvmeQueue.depth]
                        if t0 >=u a2 then
                            t0 = 0
                            a2:32 = mem32[q + NvmeQueue.cq_phase]
                            a2 ^= 1
                            mem32[q + NvmeQueue.cq_phase] = a2:32
                        end
                        mem32[q + NvmeQueue.cq_head] = t0:32

                        a1 := t0                        // new cq_head
                        t0:32 = mem32[q + NvmeQueue.qid]
                        t0 <<= 1
                        t0 += 1                         // 2 * qid + 1
                        addr @a2, nvme_dstrd_bytes
                        a2:32 = mem32[a2]
                        t0 *= a2                        // (2 * qid + 1) * dstrd_bytes
                        a0 = mem64[stack + frame.bar_s]
                        movi @a2, NVME_REG_DBS
                        a0 += a2
                        a0 += t0
                        invoke mmio.mmio_write32

                        // Check if this CQE matches our submitted CID
                        t0 = mem64[stack + frame.st_s]
                        t1 = t0
                        t1 >>= 16
                        t1 &= 0xffff
                        if t1 == cid then
                            // Check Status Field: SCT[10:8] and SC[7:0] = (status >> 1) & 0x7FF
                            t0 >>= 1
                            t0 &= 0x7ff
                            if t0 == 0 then
                                r0 = err.OK
                            else
                                r0 = err.ERR_IO
                            end
                            goto .done
                        end
                        // Unexpected/stale CID consumed; continue waiting for our CID
                        continue
                    end

                    spins += 1
                    movi @t0, 0xffffffff
                    if spins >=u t0 then
                        r0 = err.ERR_TIMED_OUT
                        goto .done
                    end
                    t0 = spins
                    t0 &= 63
                    if t0 == 0 then
                        invoke timer.timer_now_ns
                        t1 = r0
                        t1 -= t_start
                        movi @t0, NVME_TIMEOUT_CMD_NS
                        if t1 >=u t0 then
                            r0 = err.ERR_TIMED_OUT
                            goto .done
                        end
                    end
                    if_arch x86
                        pause
                    elseif_arch aarch64
                        yield
                    end
                end
                r0 = err.ERR_TIMED_OUT
            .done:
            end
            ret
        end

    // ---- Internal: nvme_sync_pages(arg0=pages_pa_ptr, arg1=start_page, arg2=page_off, arg3=byte_len, arg4=dir) ----
    // Performs DMA cache maintenance across a scatter-gather slice of physical pages via HHDM.
    align 4
    contract nvme_sync_pages
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    nvme_sync_pages:
        do
            let in_arr @ abi.arg0, in_pg @ abi.arg1, in_off @ abi.arg2, in_len @ abi.arg3, in_dir @ abi.arg4
            let arr @ abi.s0, pg @ abi.s1, off @ abi.s2, rem @ abi.s3, dir @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                arr = in_arr
                pg = in_pg
                off = in_off
                rem = in_len
                dir = in_dir

                while rem ~= 0 do
                    t0 = typ.PAGE_SIZE
                    t0 -= off
                    if rem <u t0 then
                        a1 := rem
                    else
                        a1 := t0
                    end
                    t1 = mem64[arr + pg * 8]
                    movi @t0, typ.RUBY_HHDM_LIMIT
                    if t1 <u t0 then
                        movi @a0, typ.RUBY_HHDM_BASE
                        a0 += t1
                        a0 += off
                        a2 := dir
                        // Preserve step in t1 across dma_cache_sync? dma_cache_sync clobbers a0, a1, t0, flags only!
                        t1 := a1
                        invoke mmio.dma_cache_sync
                        rem -= t1
                    else
                        rem -= a1
                    end
                    pg += 1
                    off = 0
                end
            end
            ret
        end

    // ---- Internal: nvme_probe_cleanup(cpu) ----
    // Disables CC.EN, waits briefly for CSTS.RDY == 0 so DMA halts, and frees any allocated PMM pages.
    align 4
    contract nvme_probe_cleanup
        inputs    cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 224
        stack_net 0
    end
    nvme_probe_cleanup:
        do
            let bar @ abi.s0, q @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @t0, nvme_online
                a0 = 0
                mem32[t0] = a0:32
                addr @t0, nvme_cap_sectors
                mem64[t0] = a0

                addr @t0, nvme_bar0_va
                bar = mem64[t0]
                if bar ~= 0 then
                    a0 = bar
                    a0 += NVME_REG_CC
                    invoke mmio.mmio_read32
                    movi @t0, 0xffffffff
                    if r0 ~= t0 then
                        t0 = r0
                        t0 &= NVME_CC_EN
                        if t0 ~= 0 then
                            a1 = r0
                            a1 &= ~NVME_CC_EN
                            a0 = bar
                            a0 += NVME_REG_CC
                            invoke mmio.mmio_write32
                        end
                        a0 := bar
                        a1 = 0
                        movi @a2, NVME_TIMEOUT_CLEAN_NS
                        invoke nvme_wait_csts_rdy
                    end
                end

                // Free all allocated 4 KiB pages cleanly
                addr @q, nvme_admin_q
                a0 = mem64[q + NvmeQueue.sq_pa]
                if a0 ~= 0 then
                    a1 = 0
                    invoke pmm.pmm_free_order
                    t0 = 0
                    mem64[q + NvmeQueue.sq_pa] = t0
                    mem64[q + NvmeQueue.sq_va] = t0
                end
                a0 = mem64[q + NvmeQueue.cq_pa]
                if a0 ~= 0 then
                    a1 = 0
                    invoke pmm.pmm_free_order
                    t0 = 0
                    mem64[q + NvmeQueue.cq_pa] = t0
                    mem64[q + NvmeQueue.cq_va] = t0
                end

                addr @q, nvme_io_q
                a0 = mem64[q + NvmeQueue.sq_pa]
                if a0 ~= 0 then
                    a1 = 0
                    invoke pmm.pmm_free_order
                    t0 = 0
                    mem64[q + NvmeQueue.sq_pa] = t0
                    mem64[q + NvmeQueue.sq_va] = t0
                end
                a0 = mem64[q + NvmeQueue.cq_pa]
                if a0 ~= 0 then
                    a1 = 0
                    invoke pmm.pmm_free_order
                    t0 = 0
                    mem64[q + NvmeQueue.cq_pa] = t0
                    mem64[q + NvmeQueue.cq_va] = t0
                end

                addr @q, nvme_ident_pa
                a0 = mem64[q]
                if a0 ~= 0 then
                    a1 = 0
                    invoke pmm.pmm_free_order
                    t0 = 0
                    mem64[q] = t0
                    addr @q, nvme_ident_va
                    mem64[q] = t0
                end

                addr @q, nvme_prp_pa
                a0 = mem64[q]
                if a0 ~= 0 then
                    a1 = 0
                    invoke pmm.pmm_free_order
                    t0 = 0
                    mem64[q] = t0
                    addr @q, nvme_prp_va
                    mem64[q] = t0
                end

                t0 = 0
                addr @q, nvme_bar0_va
                mem64[q] = t0
            end
            ret
        end

    // ---- nvme_probe(arg0=bar0_va, cpu) -> (ret0=cap_sectors_512, ret1=err) ----
    // Brings up an NVMe PCIe controller from cold/warm state, identifies Controller & Namespace 1,
    // creates I/O CQ 1 and I/O SQ 1, and marks the driver online.
    align 4
    contract nvme_probe
        inputs    abi.arg0, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 320
        stack_net 0
    end
    nvme_probe:
        do
            let in_bar @ abi.arg0
            let bar @ abi.s0, q @ abi.s1, sqe @ abi.s2, io_depth @ abi.s3, to_ns @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(err_s: u64, cap_lo: u64, cap_hi: u64), align 16
                bar = in_bar
                if bar == 0 then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .ret_raw
                end
                addr @t0, nvme_online
                t0:32 = mem32[t0]
                if t0:32 ~= 0 then
                    r0 = 0
                    r1 = err.ERR_BUSY
                    goto .ret_raw
                end

                // 1. Read 64-bit CAP (+0x00) as two 32-bit MMIO reads (universally safe on PCIe bridges)
                a0 := bar
                invoke mmio.mmio_read32
                mem64[stack + frame.cap_lo] = r0
                a0 = bar
                a0 += 4
                invoke mmio.mmio_read32
                mem64[stack + frame.cap_hi] = r0

                movi @t0, 0xffffffff
                t1 = mem64[stack + frame.cap_lo]
                if t1 == t0 then
                    if r0 == t0 then
                        r0 = 0
                        r1 = err.ERR_DEVICE_LOST
                        goto .ret_raw
                    end
                end

                // Validate MPSMIN ([51:48] = cap_hi[19:16]) == 0 (4 KiB host page size required)
                t0 = r0
                t0 >>= 16
                t0 &= 0xf
                if t0 ~= 0 then
                    r0 = 0
                    r1 = err.ERR_UNSUPPORTED
                    goto .ret_raw
                end

                // Extract MQES ([15:0] = cap_lo[15:0], 0-based): require >= 1, cap I/O queue depth at 64
                t0 = mem64[stack + frame.cap_lo]
                t0 &= 0xffff
                if t0 == 0 then
                    r0 = 0
                    r1 = err.ERR_UNSUPPORTED
                    goto .ret_raw
                end
                io_depth = t0
                io_depth += 1
                if io_depth >u NVME_QUEUE_DEPTH then
                    io_depth = NVME_QUEUE_DEPTH
                end

                // Extract TO ([31:24] = cap_lo[31:24], 500 ms units), clamp to [2 s, 5 s]
                t0 = mem64[stack + frame.cap_lo]
                t0 >>= 24
                t0 &= 0xff
                movi @t1, NVME_TIMEOUT_UNIT_NS
                to_ns = t0
                to_ns *= t1
                movi @t0, NVME_TIMEOUT_MIN_NS
                if to_ns <u t0 then
                    to_ns := t0
                end
                movi @t0, NVME_TIMEOUT_MAX_NS
                if to_ns >u t0 then
                    to_ns := t0
                end

                // Extract DSTRD ([35:32] = cap_hi[3:0]), compute doorbell stride = 4 << DSTRD
                t0 = mem64[stack + frame.cap_hi]
                t0 &= 0xf
                addr @t1, nvme_dstrd
                mem32[t1] = t0:32
                t1 = 4
                while t0 ~= 0 do
                    t1 <<= 1
                    t0 -= 1
                end
                addr @t0, nvme_dstrd_bytes
                mem32[t0] = t1:32

                addr @t0, nvme_bar0_va
                mem64[t0] = bar

                // 2. Disable controller (clear CC.EN) and wait for CSTS.RDY == 0
                a0 = bar
                a0 += NVME_REG_CC
                invoke mmio.mmio_read32
                t0 = r0
                t0 &= NVME_CC_EN
                if t0 ~= 0 then
                    a1 = r0
                    a1 &= ~NVME_CC_EN
                    a0 = bar
                    a0 += NVME_REG_CC
                    invoke mmio.mmio_write32
                end
                a0 := bar
                a1 = 0
                a2 := to_ns
                invoke nvme_wait_csts_rdy
                if r0 ~= err.OK then
                    mem64[stack + frame.err_s] = r0
                    goto .fail
                end

                // 3. Allocate 6 zeroed 4 KiB PMM pages: Admin SQ/CQ, I/O SQ/CQ, Identify scratch, PRP2 list
                addr @q, nvme_admin_q
                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    mem64[stack + frame.err_s] = r1
                    goto .fail
                end
                mem64[q + NvmeQueue.sq_pa] = r0
                movi @t0, typ.RUBY_HHDM_BASE
                t0 += r0
                mem64[q + NvmeQueue.sq_va] = t0

                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    mem64[stack + frame.err_s] = r1
                    goto .fail
                end
                mem64[q + NvmeQueue.cq_pa] = r0
                movi @t0, typ.RUBY_HHDM_BASE
                t0 += r0
                mem64[q + NvmeQueue.cq_va] = t0
                a0 := t0
                a1 = typ.PAGE_SIZE
                a2 = devt.DMA_SYNC_FOR_CPU              // flush zeros & invalidate cache before controller DMA
                invoke mmio.dma_cache_sync

                t0 = 0
                mem32[q + NvmeQueue.qid] = t0:32
                t1 = NVME_QUEUE_DEPTH
                mem32[q + NvmeQueue.depth] = t1:32
                mem32[q + NvmeQueue.sq_tail] = t0:32
                mem32[q + NvmeQueue.cq_head] = t0:32
                t1 = 1
                mem32[q + NvmeQueue.cq_phase] = t1:32
                mem32[q + NvmeQueue.next_cid] = t0:32

                addr @q, nvme_io_q
                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    mem64[stack + frame.err_s] = r1
                    goto .fail
                end
                mem64[q + NvmeQueue.sq_pa] = r0
                movi @t0, typ.RUBY_HHDM_BASE
                t0 += r0
                mem64[q + NvmeQueue.sq_va] = t0

                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    mem64[stack + frame.err_s] = r1
                    goto .fail
                end
                mem64[q + NvmeQueue.cq_pa] = r0
                movi @t0, typ.RUBY_HHDM_BASE
                t0 += r0
                mem64[q + NvmeQueue.cq_va] = t0
                a0 := t0
                a1 = typ.PAGE_SIZE
                a2 = devt.DMA_SYNC_FOR_CPU
                invoke mmio.dma_cache_sync

                t1 = 1
                mem32[q + NvmeQueue.qid] = t1:32
                mem32[q + NvmeQueue.depth] = io_depth:32
                t0 = 0
                mem32[q + NvmeQueue.sq_tail] = t0:32
                mem32[q + NvmeQueue.cq_head] = t0:32
                mem32[q + NvmeQueue.cq_phase] = t1:32
                mem32[q + NvmeQueue.next_cid] = t0:32

                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    mem64[stack + frame.err_s] = r1
                    goto .fail
                end
                addr @t0, nvme_ident_pa
                mem64[t0] = r0
                movi @t1, typ.RUBY_HHDM_BASE
                t1 += r0
                addr @t0, nvme_ident_va
                mem64[t0] = t1

                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    mem64[stack + frame.err_s] = r1
                    goto .fail
                end
                addr @t0, nvme_prp_pa
                mem64[t0] = r0
                movi @t1, typ.RUBY_HHDM_BASE
                t1 += r0
                addr @t0, nvme_prp_va
                mem64[t0] = t1

                // 4. Program AQA (+0x24), ASQ (+0x28), ACQ (+0x30)
                a0 = bar
                a0 += NVME_REG_AQA
                movi @a1, NVME_AQA_VAL
                invoke mmio.mmio_write32

                addr @q, nvme_admin_q
                t0 = mem64[q + NvmeQueue.sq_pa]
                a0 = bar
                a0 += NVME_REG_ASQ
                a1 = t0
                movi @t1, 0xffffffff
                a1 &= t1
                invoke mmio.mmio_write32
                t0 = mem64[q + NvmeQueue.sq_pa]
                a0 = bar
                a0 += NVME_REG_ASQ_HI
                a1 = t0
                a1 >>= 32
                invoke mmio.mmio_write32

                t0 = mem64[q + NvmeQueue.cq_pa]
                a0 = bar
                a0 += NVME_REG_ACQ
                a1 = t0
                movi @t1, 0xffffffff
                a1 &= t1
                invoke mmio.mmio_write32
                t0 = mem64[q + NvmeQueue.cq_pa]
                a0 = bar
                a0 += NVME_REG_ACQ_HI
                a1 = t0
                a1 >>= 32
                invoke mmio.mmio_write32

                // 5. Enable controller (CC = 0x00460001) and wait for CSTS.RDY == 1 (checking CFS!)
                a0 = bar
                a0 += NVME_REG_CC
                movi @a1, NVME_CC_ENABLE_VAL
                invoke mmio.mmio_write32

                a0 := bar
                a1 = NVME_CSTS_RDY
                a2 := to_ns
                invoke nvme_wait_csts_rdy
                if r0 ~= err.OK then
                    mem64[stack + frame.err_s] = r0
                    goto .fail
                end

                // 5b. Mask all NVMe pin interrupts via INTMS (+0x0C); I/O ops synchronously poll CQ under dev_lock
                a0 = bar
                a0 += NVME_REG_INTMS
                movi @a1, 0xffffffff
                invoke mmio.mmio_write32

                // 6. Admin IDENTIFY CONTROLLER (opcode=0x06, CNS=1)
                addr @t0, nvme_ident_va
                a0 = mem64[t0]
                a1 = typ.PAGE_SIZE
                a2 = devt.DMA_SYNC_FOR_CPU
                invoke mmio.dma_cache_sync

                addr @q, nvme_admin_q
                a0 := q
                invoke nvme_prepare_sqe
                sqe := r0
                t0 = NVME_ADMIN_IDENTIFY
                mem8[sqe + NvmeSqe.opcode] = t0
                addr @t0, nvme_ident_pa
                t0 = mem64[t0]
                mem64[sqe + NvmeSqe.prp1] = t0
                t0 = NVME_CNS_CTRL
                mem32[sqe + NvmeSqe.cdw10] = t0:32

                a0 := q
                invoke nvme_commit_and_wait
                if r0 ~= err.OK then
                    mem64[stack + frame.err_s] = r0
                    goto .fail
                end

                addr @t0, nvme_ident_va
                a0 = mem64[t0]
                a1 = typ.PAGE_SIZE
                a2 = devt.DMA_SYNC_FOR_CPU
                invoke mmio.dma_cache_sync

                // Extract MDTS (+0x4D) & ONCS (+0x208) from Identify Controller data
                addr @t0, nvme_ident_va
                t0 = mem64[t0]
                t1 = mem16[t0 + NVME_IDENT_ONCS_OFF]
                addr @a0, nvme_oncs
                mem32[a0] = t1:32

                t1 = mem8[t0 + NVME_IDENT_MDTS_OFF]
                movi @a0, NVME_MAX_XFER_BYTES
                if t1 ~= 0 then
                    if t1 <u 9 then
                        a0 = typ.PAGE_SIZE
                        while t1 ~= 0 do
                            a0 <<= 1
                            t1 -= 1
                        end
                    end
                end
                addr @t0, nvme_max_xfer_bytes
                mem64[t0] = a0

                // 7. Admin IDENTIFY NAMESPACE 1 (opcode=0x06, NSID=1, CNS=0)
                addr @t0, nvme_ident_va
                a0 = mem64[t0]
                a1 = typ.PAGE_SIZE
                a2 = devt.DMA_SYNC_FOR_CPU
                invoke mmio.dma_cache_sync

                a0 := q
                invoke nvme_prepare_sqe
                sqe := r0
                t0 = NVME_ADMIN_IDENTIFY
                mem8[sqe + NvmeSqe.opcode] = t0
                t0 = 1
                mem32[sqe + NvmeSqe.nsid] = t0:32
                addr @t0, nvme_ident_pa
                t0 = mem64[t0]
                mem64[sqe + NvmeSqe.prp1] = t0
                t0 = NVME_CNS_NS
                mem32[sqe + NvmeSqe.cdw10] = t0:32

                a0 := q
                invoke nvme_commit_and_wait
                if r0 ~= err.OK then
                    mem64[stack + frame.err_s] = r0
                    goto .fail
                end

                addr @t0, nvme_ident_va
                a0 = mem64[t0]
                a1 = typ.PAGE_SIZE
                a2 = devt.DMA_SYNC_FOR_CPU
                invoke mmio.dma_cache_sync

                // Parse NSZE (+0x00), FLBAS (+0x1A bits [3:0]), LBAF[flbas].LBADS (+0x80 + flbas*4 + 2)
                addr @t0, nvme_ident_va
                t0 = mem64[t0]
                a0 = mem64[t0 + NVME_NS_NSZE_OFF]       // NSZE
                if a0 == 0 then
                    t1 = err.ERR_NOT_FOUND
                    mem64[stack + frame.err_s] = t1
                    goto .fail
                end
                t1 = mem8[t0 + NVME_NS_FLBAS_OFF]
                t1 &= 0x0f
                t1 <<= 2
                t1 += NVME_NS_LBAF0_OFF
                t1 += 2
                t1 = mem8[t0 + t1]                      // LBADS
                if t1 <u 9 then
                    t1 = err.ERR_UNSUPPORTED
                    mem64[stack + frame.err_s] = t1
                    goto .fail
                end
                if t1 >u 12 then
                    t1 = err.ERR_UNSUPPORTED
                    mem64[stack + frame.err_s] = t1
                    goto .fail
                end
                addr @a1, nvme_lba_shift
                mem32[a1] = t1:32

                // Compute cap_sectors_512 = NSZE << (lbads - 9) with overflow guard
                t1 -= 9
                while t1 ~= 0 do
                    a1 = a0
                    a1 >>= 63
                    if a1 ~= 0 then
                        t0 = err.ERR_RANGE
                        mem64[stack + frame.err_s] = t0
                        goto .fail
                    end
                    a0 <<= 1
                    t1 -= 1
                end
                addr @t0, nvme_cap_sectors
                mem64[t0] = a0

                // 8. Admin CREATE I/O CQ 1 (opcode=0x05, CDW10=((io_depth-1)<<16)|1, CDW11=0x01: PC=1, IEN=0)
                a0 := q
                invoke nvme_prepare_sqe
                sqe := r0
                t0 = NVME_ADMIN_CREATE_IOCQ
                mem8[sqe + NvmeSqe.opcode] = t0
                addr @t0, nvme_io_q
                t0 = mem64[t0 + NvmeQueue.cq_pa]
                mem64[sqe + NvmeSqe.prp1] = t0
                t0 = io_depth
                t0 -= 1
                t0 <<= 16
                t0 |= 1
                mem32[sqe + NvmeSqe.cdw10] = t0:32
                t0 = 0x00000001                         // PC=1, IEN=0 (polled completion under dev_lock)
                mem32[sqe + NvmeSqe.cdw11] = t0:32

                a0 := q
                invoke nvme_commit_and_wait
                if r0 ~= err.OK then
                    mem64[stack + frame.err_s] = r0
                    goto .fail
                end

                // 9. Admin CREATE I/O SQ 1 (opcode=0x01, CDW10=((io_depth-1)<<16)|1, CDW11=(1<<16)|0x01)
                a0 := q
                invoke nvme_prepare_sqe
                sqe := r0
                t0 = NVME_ADMIN_CREATE_IOSQ
                mem8[sqe + NvmeSqe.opcode] = t0
                addr @t0, nvme_io_q
                t0 = mem64[t0 + NvmeQueue.sq_pa]
                mem64[sqe + NvmeSqe.prp1] = t0
                t0 = io_depth
                t0 -= 1
                t0 <<= 16
                t0 |= 1
                mem32[sqe + NvmeSqe.cdw10] = t0:32
                movi @t0, 0x00010001                    // CQID=1, PC=1
                mem32[sqe + NvmeSqe.cdw11] = t0:32

                a0 := q
                invoke nvme_commit_and_wait
                if r0 ~= err.OK then
                    mem64[stack + frame.err_s] = r0
                    goto .fail
                end

                // 10. Controller and I/O Queue 1 are fully online
                addr @t0, nvme_online
                t1 = 1
                mem32[t0] = t1:32
                addr @t0, nvme_cap_sectors
                r0 = mem64[t0]
                r1 = err.OK
                goto .ret_raw

            .fail:
                invoke nvme_probe_cleanup
                r0 = 0
                r1 = mem64[stack + frame.err_s]
            .ret_raw:
            end
            ret
        end

    // ---- nvme_rw(arg0=is_write, arg1=lba_512, arg2=nsectors_512, arg3=pages_pa_ptr, arg4=start_page, arg5=page_off) -> ret0=err ----
    // Submits NVMe I/O READ (0x02) or WRITE (0x01) on I/O SQ 1 with PRP1 / PRP2 / PRP-List scatter-gather,
    // automatic MDTS/2 MiB chunking, strict LBA format alignment validation, and ARM64 DMA cache sync.
    align 4
    contract nvme_rw
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    nvme_rw:
        do
            let in_wr @ abi.arg0, in_lba @ abi.arg1, in_nsec @ abi.arg2
            let in_arr @ abi.arg3, in_pg @ abi.arg4, in_off @ abi.arg5
            let arr @ abi.s0, cur_pg @ abi.s1, cur_off @ abi.s2, rem_b @ abi.s3, cur_slba @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(wr_s: u64, cbytes: u64, cnlb: u64, prp1_s: u64, prp2_s: u64), align 16
                // Save in_wr (abi.arg0) immediately before any scratch use of a0
                mem64[stack + frame.wr_s] = in_wr

                // 1. Online & parameter validation
                addr @t0, nvme_online
                t0:32 = mem32[t0]
                if t0:32 == 0 then
                    r0 = err.ERR_DEVICE_LOST
                    goto .done
                end
                if in_nsec == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                if in_arr == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                movi @t0, typ.PAGE_SIZE
                if in_off >=u t0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                t0 = in_off
                t0 &= 3                                 // NVMe PRP1 requires 4-byte dword alignment
                if t0 ~= 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                movi @t0, NVME_MAX_SECTORS_512
                if in_nsec >u t0 then
                    r0 = err.ERR_RANGE
                    goto .done
                end

                // Overflow-safe capacity bounds check: lba_512 + nsectors_512 <= nvme_cap_sectors
                addr @t0, nvme_cap_sectors
                t0 = mem64[t0]
                if in_lba >u t0 then
                    r0 = err.ERR_RANGE
                    goto .done
                end
                t1 = t0
                t1 -= in_lba
                if in_nsec >u t1 then
                    r0 = err.ERR_RANGE
                    goto .done
                end

                // Translate 512B LBA/count to controller LBA format (LBADS 9..12)
                addr @t0, nvme_lba_shift
                t0:32 = mem32[t0]
                t0 -= 9                                 // extra_shift (0..3)
                cur_slba = in_lba
                t1 = in_nsec
                while t0 ~= 0 do
                    a0 = cur_slba
                    a0 &= 1
                    if a0 ~= 0 then
                        r0 = err.ERR_INVAL              // LBA misaligned to controller block size
                        goto .done
                    end
                    a0 = t1
                    a0 &= 1
                    if a0 ~= 0 then
                        r0 = err.ERR_INVAL              // sector count misaligned to controller block size
                        goto .done
                    end
                    cur_slba >>= 1
                    t1 >>= 1
                    t0 -= 1
                end

                arr = in_arr
                cur_pg = in_pg
                cur_off = in_off
                rem_b = in_nsec
                rem_b <<= 9                             // total byte length

                // 2. Chunked I/O loop respecting both PRP2 list capacity (2 MiB) and controller MDTS
                while rem_b ~= 0 do
                    addr @t0, nvme_max_xfer_bytes
                    t0 = mem64[t0]
                    if rem_b <=u t0 then
                        t1 := rem_b
                    else
                        t1 := t0
                    end
                    mem64[stack + frame.cbytes] = t1

                    // Compute chunk logical block count: cnlb = cbytes >> lba_shift
                    a0 = t1
                    a0 >>= 9
                    addr @t0, nvme_lba_shift
                    t0:32 = mem32[t0]
                    t0 -= 9
                    while t0 ~= 0 do
                        a0 >>= 1
                        t0 -= 1
                    end
                    mem64[stack + frame.cnlb] = a0

                    // Build PRP1 = pages_pa[cur_pg] + cur_off
                    t0 = mem64[arr + cur_pg * 8]
                    if t0 == 0 then
                        r0 = err.ERR_INVAL
                        goto .done
                    end
                    t1 = t0
                    t1 &= typ.PAGE_OFFSET_MASK
                    if t1 ~= 0 then
                        r0 = err.ERR_INVAL
                        goto .done
                    end
                    t0 += cur_off
                    mem64[stack + frame.prp1_s] = t0

                    // Compute remaining bytes after PRP1: after = cbytes - min(cbytes, 4096 - cur_off)
                    t0 = typ.PAGE_SIZE
                    t0 -= cur_off
                    t1 = mem64[stack + frame.cbytes]
                    if t1 <=u t0 then
                        t1 = 0
                    else
                        t1 -= t0
                    end

                    // Build PRP2 (0, direct 2nd page PA, or PRP2 List PA)
                    movi @a0, typ.PAGE_SIZE
                    if t1 == 0 then
                        t0 = 0
                        mem64[stack + frame.prp2_s] = t0
                    elseif t1 <=u a0 then
                        a0 = cur_pg
                        a0 += 1
                        t0 = mem64[arr + a0 * 8]
                        if t0 == 0 then
                            r0 = err.ERR_INVAL
                            goto .done
                        end
                        a1 = t0
                        a1 &= typ.PAGE_OFFSET_MASK
                        if a1 ~= 0 then
                            r0 = err.ERR_INVAL
                            goto .done
                        end
                        mem64[stack + frame.prp2_s] = t0
                    else
                        // Multi-page PRP2 List: n_entries = (after + 4095) >> 12 (2..512)
                        a1 = t1
                        a1 += typ.PAGE_OFFSET_MASK
                        a1 >>= typ.PAGE_SHIFT
                        if a1 >u NVME_MAX_PRP_ENTRIES then
                            r0 = err.ERR_RANGE
                            goto .done
                        end
                        addr @a2, nvme_prp_va
                        a2 = mem64[a2]
                        a3 = 0                          // k = 0 .. n_entries - 1
                        while a3 <u a1 do
                            a4 = cur_pg
                            a4 += 1
                            a4 += a3
                            t0 = mem64[arr + a4 * 8]
                            if t0 == 0 then
                                r0 = err.ERR_INVAL
                                goto .done
                            end
                            t1 = t0
                            t1 &= typ.PAGE_OFFSET_MASK
                            if t1 ~= 0 then
                                r0 = err.ERR_INVAL
                                goto .done
                            end
                            mem64[a2 + a3 * 8] = t0
                            a3 += 1
                        end
                        // Sync populated PRP2 list entries to PoC before doorbell
                        a0 := a2
                        a1 <<= 3                        // n_entries * 8 bytes
                        a2 = devt.DMA_SYNC_FOR_DEV
                        invoke mmio.dma_cache_sync

                        addr @t0, nvme_prp_pa
                        t0 = mem64[t0]
                        mem64[stack + frame.prp2_s] = t0
                    end

                    // Sync data pages before I/O submission (FOR_DEV on write, FOR_CPU clean+inv on read)
                    a0 := arr
                    a1 := cur_pg
                    a2 := cur_off
                    a3 = mem64[stack + frame.cbytes]
                    t0 = mem64[stack + frame.wr_s]
                    if t0 ~= 0 then
                        a4 = devt.DMA_SYNC_FOR_DEV
                    else
                        a4 = devt.DMA_SYNC_FOR_CPU
                    end
                    invoke nvme_sync_pages

                    // Populate SQE on I/O SQ 1
                    addr @a0, nvme_io_q
                    invoke nvme_prepare_sqe
                    t0 = mem64[stack + frame.wr_s]
                    if t0 ~= 0 then
                        t1 = NVME_NVM_WRITE
                    else
                        t1 = NVME_NVM_READ
                    end
                    mem8[r0 + NvmeSqe.opcode] = t1
                    t1 = 1
                    mem32[r0 + NvmeSqe.nsid] = t1:32
                    t1 = mem64[stack + frame.prp1_s]
                    mem64[r0 + NvmeSqe.prp1] = t1
                    t1 = mem64[stack + frame.prp2_s]
                    mem64[r0 + NvmeSqe.prp2] = t1
                    mem32[r0 + NvmeSqe.cdw10] = cur_slba:32
                    t1 = cur_slba
                    t1 >>= 32
                    mem32[r0 + NvmeSqe.cdw11] = t1:32
                    t1 = mem64[stack + frame.cnlb]
                    t1 -= 1                             // 0-based NLB in CDW12[15:0]
                    t1 &= 0xffff
                    mem32[r0 + NvmeSqe.cdw12] = t1:32

                    // Submit on I/O SQ 1 and await completion on I/O CQ 1
                    addr @a0, nvme_io_q
                    invoke nvme_commit_and_wait
                    if r0 ~= err.OK then
                        goto .done
                    end

                    // On READ completion, invalidate CPU cache lines so caller sees fresh DMA bytes
                    t0 = mem64[stack + frame.wr_s]
                    if t0 == 0 then
                        a0 := arr
                        a1 := cur_pg
                        a2 := cur_off
                        a3 = mem64[stack + frame.cbytes]
                        a4 = devt.DMA_SYNC_FOR_CPU
                        invoke nvme_sync_pages
                    end

                    // Advance cursors for next chunk (if any)
                    t0 = mem64[stack + frame.cbytes]
                    rem_b -= t0
                    t1 = mem64[stack + frame.cnlb]
                    cur_slba += t1
                    t0 += cur_off
                    t1 = t0
                    t1 >>= typ.PAGE_SHIFT
                    cur_pg += t1
                    cur_off = t0
                    cur_off &= typ.PAGE_OFFSET_MASK
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    // ---- nvme_flush() -> ret0=err ----
    // Submits NVMe I/O FLUSH (0x00, NSID=1) on I/O SQ 1 and awaits completion.
    align 4
    contract nvme_flush
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 144
        stack_net 0
    end
    nvme_flush:
        do
            let a0 @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, align 16
                addr @t0, nvme_online
                t0:32 = mem32[t0]
                if t0:32 == 0 then
                    r0 = err.ERR_DEVICE_LOST
                    goto .done
                end

                addr @a0, nvme_io_q
                invoke nvme_prepare_sqe
                t0 = NVME_NVM_FLUSH
                mem8[r0 + NvmeSqe.opcode] = t0
                t0 = 1
                mem32[r0 + NvmeSqe.nsid] = t0:32

                addr @a0, nvme_io_q
                invoke nvme_commit_and_wait
            .done:
            end
            ret
        end

    // ---- nvme_discard(arg0=lba_512, arg1=nsectors_512) -> ret0=err ----
    // Submits NVMe I/O DATASET MANAGEMENT (0x09, NSID=1, 1 range, AD=Deallocate) on I/O SQ 1.
    align 4
    contract nvme_discard
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 176
        stack_net 0
    end
    nvme_discard:
        do
            let in_lba @ abi.arg0, in_nsec @ abi.arg1
            let slba @ abi.s0, nlb @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @t0, nvme_online
                t0:32 = mem32[t0]
                if t0:32 == 0 then
                    r0 = err.ERR_DEVICE_LOST
                    goto .done
                end
                if in_nsec == 0 then
                    r0 = err.OK
                    goto .done
                end

                // Overflow-safe capacity bounds check
                addr @t0, nvme_cap_sectors
                t0 = mem64[t0]
                if in_lba >u t0 then
                    r0 = err.ERR_RANGE
                    goto .done
                end
                t1 = t0
                t1 -= in_lba
                if in_nsec >u t1 then
                    r0 = err.ERR_RANGE
                    goto .done
                end

                // Translate 512B LBA/count to controller LBA format
                addr @t0, nvme_lba_shift
                t0:32 = mem32[t0]
                t0 -= 9
                slba = in_lba
                nlb = in_nsec
                while t0 ~= 0 do
                    t1 = slba
                    t1 &= 1
                    if t1 ~= 0 then
                        r0 = err.ERR_INVAL
                        goto .done
                    end
                    t1 = nlb
                    t1 &= 1
                    if t1 ~= 0 then
                        r0 = err.ERR_INVAL
                        goto .done
                    end
                    slba >>= 1
                    nlb >>= 1
                    t0 -= 1
                end

                movi @t0, 0xffffffff
                if nlb >u t0 then
                    r0 = err.ERR_RANGE
                    goto .done
                end

                // Advisory no-op if controller does not advertise ONCS.DSM (bit 2)
                addr @t0, nvme_oncs
                t0:32 = mem32[t0]
                t0 &= NVME_ONCS_DSM
                if t0 == 0 then
                    r0 = err.OK
                    goto .done
                end

                // Populate 16-byte NvmeDsmRange [context_attr=0, nlb, slba] in scratch page
                addr @t0, nvme_ident_va
                a0 = mem64[t0]
                t1 = 0
                mem32[a0 + NvmeDsmRange.context_attr] = t1:32
                mem32[a0 + NvmeDsmRange.nlb] = nlb:32
                mem64[a0 + NvmeDsmRange.slba] = slba
                a1 = NvmeDsmRange.SIZE
                a2 = devt.DMA_SYNC_FOR_DEV
                invoke mmio.dma_cache_sync

                // Populate DSM SQE on I/O SQ 1
                addr @a0, nvme_io_q
                invoke nvme_prepare_sqe
                t0 = NVME_NVM_DSM
                mem8[r0 + NvmeSqe.opcode] = t0
                t0 = 1
                mem32[r0 + NvmeSqe.nsid] = t0:32
                addr @t0, nvme_ident_pa
                t0 = mem64[t0]
                mem64[r0 + NvmeSqe.prp1] = t0
                t0 = 0                                  // NR = 0 (1 range)
                mem32[r0 + NvmeSqe.cdw10] = t0:32
                t0 = NVME_DSM_AD                        // AD = Deallocate (0x04)
                mem32[r0 + NvmeSqe.cdw11] = t0:32

                addr @a0, nvme_io_q
                invoke nvme_commit_and_wait
            .done:
            end
            ret
        end

    // ---- nvme_is_online() -> ret0 (1 if online, 0 otherwise) ----
    align 4
    contract nvme_is_online
        inputs    none
        outputs   abi.ret0
        clobbers  abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    nvme_is_online:
        do
            let r0 @ abi.ret0, t0 @ abi.t0
            addr @t0, nvme_online
            r0:32 = mem32[t0]
            ret
        end

    // ---- nvme_cap_sectors_get() -> ret0 (capacity in 512-byte sectors, 0 if offline) ----
    align 4
    contract nvme_cap_sectors_get
        inputs    none
        outputs   abi.ret0
        clobbers  abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    nvme_cap_sectors_get:
        do
            let r0 @ abi.ret0, t0 @ abi.t0
            addr @t0, nvme_cap_sectors
            r0 = mem64[t0]
            ret
        end

    // ---- nvme_handle_irq() -> ret0 (1 if pending completion on I/O CQ 1 or Admin CQ 0, 0 otherwise) ----
    // Non-destructively inspects CQ phase bits with DMA cache sync (safe under IRQ/polled overlap).
    align 4
    contract nvme_handle_irq
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    nvme_handle_irq:
        do
            let q @ abi.s0, cqe_va @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, align 16
                // Immediately silence any spurious/unsolicited NVMe pin interrupt before EOI
                addr @t0, nvme_bar0_va
                a0 = mem64[t0]
                if a0 ~= 0 then
                    a0 += NVME_REG_INTMS
                    movi @a1, 0xffffffff
                    invoke mmio.mmio_write32
                end

                addr @t0, nvme_online
                t0:32 = mem32[t0]
                if t0:32 == 0 then
                    r0 = 0
                    goto .done
                end

                // Check I/O CQ 1 head entry phase tag
                addr @q, nvme_io_q
                t0:32 = mem32[q + NvmeQueue.cq_head]
                t0 <<= 4
                cqe_va = mem64[q + NvmeQueue.cq_va]
                cqe_va += t0
                a0 := cqe_va
                a1 = NvmeCqe.SIZE
                a2 = devt.DMA_SYNC_FOR_CPU
                invoke mmio.dma_cache_sync
                t0 = mem16[cqe_va + NvmeCqe.status]
                t0 &= 1
                t1:32 = mem32[q + NvmeQueue.cq_phase]
                if t0 == t1 then
                    r0 = 1
                    goto .done
                end

                // Check Admin CQ 0 head entry phase tag
                addr @q, nvme_admin_q
                t0:32 = mem32[q + NvmeQueue.cq_head]
                t0 <<= 4
                cqe_va = mem64[q + NvmeQueue.cq_va]
                cqe_va += t0
                a0 := cqe_va
                a1 = NvmeCqe.SIZE
                a2 = devt.DMA_SYNC_FOR_CPU
                invoke mmio.dma_cache_sync
                t0 = mem16[cqe_va + NvmeCqe.status]
                t0 &= 1
                t1:32 = mem32[q + NvmeQueue.cq_phase]
                if t0 == t1 then
                    r0 = 1
                else
                    r0 = 0
                end
            .done:
            end
            ret
        end
end
