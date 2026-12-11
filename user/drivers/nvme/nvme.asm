// user/drivers/nvme/nvme.asm — Standalone Dual-Arch Bare-Metal NVMe PCIe Microdriver
// Serves GBLK001 over Slot 4 (H_DRV_CLIENT) using raw PCIe handle Slot 3 (H_DRV_PCI).
// Drop-in interchangeable with virtio-blk.exe!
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

// ---- NVMe Controller MMIO Register Offsets (BAR0) ----
NVME_PCI_CLASS          = 0x010802              // Mass Storage / Non-Volatile Memory / NVMe
NVME_REG_CAP            = 0x0000
NVME_REG_INTMS          = 0x000c
NVME_REG_CC             = 0x0014
NVME_REG_CSTS           = 0x001c
NVME_REG_AQA            = 0x0024
NVME_REG_ASQ            = 0x0028
NVME_REG_ASQ_HI         = 0x002c
NVME_REG_ACQ            = 0x0030
NVME_REG_ACQ_HI         = 0x0034
NVME_REG_DBS            = 0x1000

// ---- NVMe CC / CSTS Bitfields ----
NVME_CC_EN              = 1 << 0
NVME_CC_ENABLE_VAL      = 0x00460001            // EN=1 | CSS=0 | MPS=0 (4KiB) | AMS=0 | SHN=0 | IOSQES=6 | IOCQES=4
NVME_CSTS_RDY           = 1 << 0
NVME_CSTS_CFS           = 1 << 1

// ---- NVMe Queue Geometry & Opcodes ----
NVME_QUEUE_DEPTH        = 64
NVME_AQA_VAL            = 0x003f003f            // ((63 << 16) | 63)

NVME_ADMIN_CREATE_IOSQ  = 0x01
NVME_ADMIN_CREATE_IOCQ  = 0x05
NVME_ADMIN_IDENTIFY     = 0x06

NVME_NVM_FLUSH          = 0x00
NVME_NVM_WRITE          = 0x01
NVME_NVM_READ           = 0x02

NVME_CNS_NS             = 0
NVME_NS_NSZE_OFF        = 0x0000
NVME_NS_FLBAS_OFF       = 0x001a
NVME_NS_LBAF0_OFF       = 0x0080

// ---- Timeouts (ns) ----
NVME_TIMEOUT_UNIT_NS    = 500000000             // 500 ms per CAP.TO unit
NVME_TIMEOUT_MIN_NS     = 2000000000            // 2 s minimum ready timeout
NVME_TIMEOUT_MAX_NS     = 5000000000            // 5 s cap on ready timeout
NVME_TIMEOUT_CMD_NS     = 5000000000            // 5 s command timeout
NVME_TIMEOUT_QUIESCE_NS = 1000000000            // 1 s disable timeout on handover
NVME_SLEEP_STEP_NS      = 1000000               // 1 ms Port-sleep quantum

BLK_MSG_MAX             = 640

// ---- NVMe Submission Queue Entry (64 bytes) ----
struct NvmeSqe, layout=c
    opcode:   u8                                // +0x00
    flags:    u8                                // +0x01
    cid:      u16                               // +0x02
    nsid:     u32                               // +0x04
    rsvd2:    u64                               // +0x08
    mptr:     u64                               // +0x10
    prp1:     u64                               // +0x18
    prp2:     u64                               // +0x20
    cdw10:    u32                               // +0x28
    cdw11:    u32                               // +0x2C
    cdw12:    u32                               // +0x30
    cdw13:    u32                               // +0x34
    cdw14:    u32                               // +0x38
    cdw15:    u32                               // +0x3C
end
assert NvmeSqe.SIZE == 64

// ---- NVMe Completion Queue Entry (16 bytes) ----
struct NvmeCqe, layout=c
    dw0:      u32                               // +0x00
    dw1:      u32                               // +0x04
    sq_head:  u16                               // +0x08
    sq_id:    u16                               // +0x0A
    cid:      u16                               // +0x0C
    status:   u16                               // +0x0E  bit 0 = Phase, bits 15:1 = Status
end
assert NvmeCqe.SIZE == 16

// ---- Per-Queue Pair Runtime State (96 bytes) ----
struct NvmeQueue, layout=c
    sq_vmo:   u64                               // +0x00
    sq_dma:   u64                               // +0x08
    sq_va:    u64                               // +0x10
    sq_iova:  u64                               // +0x18
    cq_vmo:   u64                               // +0x20
    cq_dma:   u64                               // +0x28
    cq_va:    u64                               // +0x30
    cq_iova:  u64                               // +0x38
    qid:      u32                               // +0x40
    depth:    u32                               // +0x44
    sq_tail:  u32                               // +0x48
    cq_head:  u32                               // +0x4C
    cq_phase: u32                               // +0x50
    next_cid: u32                               // +0x54
    pad:      u64                               // +0x58
end
assert NvmeQueue.SIZE == 96

region bss, write, nobits, align=16
    g_port_h:       reserve u64
    g_sleep_port:   reserve u64
    g_has_ho:       reserve u64
    g_epoch:        reserve u64
    g_reqs:         reserve u64
    g_bar0_va:      reserve u64
    g_bar0_vmo:     reserve u64
    g_bar0_size:    reserve u64
    g_cap_sectors:  reserve u64
    g_dstrd_bytes:  reserve u32
    g_lba_shift:    reserve u32
    g_data_vmo:     reserve u64
    g_data_dma:     reserve u64
    g_data_va:      reserve u64
    g_data_iova:    reserve u64
    g_admin_q:      reserve u8[NvmeQueue.SIZE]
    g_io_q:         reserve u8[NvmeQueue.SIZE]
    g_ev:           reserve u8[ipc.PortEvent.SIZE]
    g_req_buf:      reserve u8[BLK_MSG_MAX]
    g_resp_buf:     reserve u8[BLK_MSG_MAX]
    g_ho_msg:       reserve u8[handover.HandoverControlMsg.SIZE]
    g_ho_h:         reserve u64[8]
end

contract nvme_sleep_ns
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract nvme_wait_csts_rdy
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

contract nvme_alloc_queue
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 320
    stack_net 0
end

contract nvme_prepare_sqe
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.ret0, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract nvme_commit_and_wait
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 320
    stack_net 0
end

contract nvme_hw_quiesce
    inputs    none
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 320
    stack_net 0
end

contract nvme_hw_init
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 576
    stack_net 0
end

contract nvme_bind_active
    inputs    none
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract nvme_unbind_active
    inputs    none
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract nvme_send_ho
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

contract nvme_do_nvm_io
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 448
    stack_net 0
end

contract nvme_handle_client
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 640
    stack_net 0
end

contract nvme_handle_handover
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 960
    stack_net 0
end

contract nvme_wait_activate
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 960
    stack_net 0
end

contract _start
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 1088
    stack_net 0
end

region rodata, alloc, align=8
    emit crc.rodata
end

region text, exec, align=16

    // nvme_sleep_ns(arg0=delta_ns) — tickless 0%-CPU bounded sleep on unbound g_sleep_port
    align 4
    nvme_sleep_ns:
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

    // nvme_wait_csts_rdy(arg0=want_rdy(0|1), arg1=timeout_ns) -> ret0=err
    align 4
    nvme_wait_csts_rdy:
        do
            let want_s @ abi.s0, lim_s @ abi.s1, bar_s @ abi.s2, t0_s @ abi.s3, spins @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                want_s := a0
                lim_s := a1
                addr @t0, g_bar0_va
                bar_s = mem64[t0]

                a0 = sc.SYS_CLOCK_MONOTONIC
                a1 = 0
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                t0_s := r0
                spins = 0

                while spins <u 4095 do
                    invoke drv.mmio_barrier
                    t0:32 = mem32[bar_s + NVME_REG_CSTS]
                    movi @t1, 0xffffffff
                    if t0:32 == t1:32 then
                        r0 = err.ERR_DEVICE_LOST
                        goto .done
                    end
                    if want_s ~= 0 then
                        t1 := t0
                        t1 &= NVME_CSTS_CFS
                        if t1 ~= 0 then
                            r0 = err.ERR_IO
                            goto .done
                        end
                    end
                    t0 &= NVME_CSTS_RDY
                    if t0 == want_s then
                        r0 = err.OK
                        goto .done
                    end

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

                    spins += 1
                    if spins <=u 8 then
                        if_arch x86
                            pause
                        elseif_arch aarch64
                            yield
                        end
                    else
                        movi @a0, NVME_SLEEP_STEP_NS
                        invoke nvme_sleep_ns
                    end
                end
                r0 = err.ERR_TIMED_OUT
            .done:
            end
            ret
        end

    // nvme_alloc_queue(arg0=q_ptr, arg1=qid, arg2=depth) -> ret0=err
    // Allocates (or reuses & zeroes on RESUME_LOCAL) pinned 1-page SQ and CQ DmaBufs.
    align 4
    nvme_alloc_queue:
        do
            let q_s @ abi.s0, qid_s @ abi.s1, dep_s @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                q_s := a0
                qid_s := a1
                dep_s := a2

                t0 = mem64[q_s + NvmeQueue.sq_va]
                if t0 == 0 then
                    movi @a0, drv.H_DRV_PCI
                    movi @a1, typ.PAGE_SIZE
                    a2 = devt.DMA_DIR_BIDIR
                    a3 := q_s
                    a3 += NvmeQueue.sq_vmo
                    a4 := q_s
                    a4 += NvmeQueue.sq_dma
                    a5 := q_s
                    a5 += NvmeQueue.sq_iova
                    invoke drv.dmabuf_alloc
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    mem64[q_s + NvmeQueue.sq_va] = r0
                else
                    a0 := t0
                    movi @a1, typ.PAGE_SIZE
                    invoke mem.zero
                end

                a0 = mem64[q_s + NvmeQueue.sq_dma]
                a1 = 0
                movi @a2, typ.PAGE_SIZE
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke drv.dmabuf_sync

                t0 = mem64[q_s + NvmeQueue.cq_va]
                if t0 == 0 then
                    movi @a0, drv.H_DRV_PCI
                    movi @a1, typ.PAGE_SIZE
                    a2 = devt.DMA_DIR_BIDIR
                    a3 := q_s
                    a3 += NvmeQueue.cq_vmo
                    a4 := q_s
                    a4 += NvmeQueue.cq_dma
                    a5 := q_s
                    a5 += NvmeQueue.cq_iova
                    invoke drv.dmabuf_alloc
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    mem64[q_s + NvmeQueue.cq_va] = r0
                else
                    a0 := t0
                    movi @a1, typ.PAGE_SIZE
                    invoke mem.zero
                end

                // Flush zeroes & invalidate CQ before controller DMA
                a0 = mem64[q_s + NvmeQueue.cq_dma]
                a1 = 0
                movi @a2, typ.PAGE_SIZE
                a3 = devt.DMA_SYNC_FOR_CPU
                invoke drv.dmabuf_sync

                mem32[q_s + NvmeQueue.qid] = qid_s:32
                mem32[q_s + NvmeQueue.depth] = dep_s:32
                t0 = 0
                mem32[q_s + NvmeQueue.sq_tail] = t0:32
                mem32[q_s + NvmeQueue.cq_head] = t0:32
                mem32[q_s + NvmeQueue.next_cid] = t0:32
                t0 = 1
                mem32[q_s + NvmeQueue.cq_phase] = t0:32
                r0 = err.OK
            .done:
            end
            ret
        end

    // nvme_prepare_sqe(arg0=q_ptr) -> ret0=sqe_va (zeroed 64B slot)
    align 4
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

    // nvme_commit_and_wait(arg0=q_ptr) -> ret0=err
    // Assigns CID, syncs SQE FOR_DEV, rings SQyTDBL, waits for matching CQE phase & CID with
    // explicit ARM64 DMA sync FOR_CPU, rings CQyHDBL, and checks NVMe status field == 0.
    align 4
    nvme_commit_and_wait:
        do
            let q_s @ abi.s0, cid_s @ abi.s1, t0_s @ abi.s2, spins @ abi.s3, cqe_va @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(st_s: u64, bar_s: u64), align 16
                q_s := a0
                addr @t0, g_bar0_va
                t0 = mem64[t0]
                mem64[stack + frame.bar_s] = t0

                // 1. Assign monotonic non-zero 16-bit CID
                cid_s:32 = mem32[q_s + NvmeQueue.next_cid]
                cid_s += 1
                cid_s &= 0xffff
                if cid_s == 0 then
                    cid_s = 1
                end
                mem32[q_s + NvmeQueue.next_cid] = cid_s:32

                t0:32 = mem32[q_s + NvmeQueue.sq_tail]
                t1 := t0
                t1 <<= 6
                a1 := t1                                // byte offset inside SQ page
                t0 = mem64[q_s + NvmeQueue.sq_va]
                t0 += t1
                mem16[t0 + NvmeSqe.cid] = cid_s

                // 2. Sync SQE to device PoC before doorbell
                a0 = mem64[q_s + NvmeQueue.sq_dma]
                a2 = NvmeSqe.SIZE
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke drv.dmabuf_sync
                invoke drv.mmio_barrier

                // 3. Advance sq_tail & ring SQyTDBL = bar0 + 0x1000 + (2 * qid) * dstrd_bytes
                t0:32 = mem32[q_s + NvmeQueue.sq_tail]
                t0 += 1
                t1:32 = mem32[q_s + NvmeQueue.depth]
                if t0 >=u t1 then
                    t0 = 0
                end
                mem32[q_s + NvmeQueue.sq_tail] = t0:32

                a1 := t0                                // new sq_tail
                t0:32 = mem32[q_s + NvmeQueue.qid]
                t0 <<= 1
                addr @t1, g_dstrd_bytes
                t1:32 = mem32[t1]
                t0 *= t1
                a0 = mem64[stack + frame.bar_s]
                movi @t1, NVME_REG_DBS
                a0 += t1
                a0 += t0
                mem32[a0] = a1:32
                invoke drv.mmio_barrier

                // 4. Wait for completion CQE on CQ head (immediate check, brief yield, then 1ms Port sleep)
                a0 = sc.SYS_CLOCK_MONOTONIC
                a1 = 0
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                t0_s := r0
                spins = 0

                while spins <u 4095 do
                    t0:32 = mem32[q_s + NvmeQueue.cq_head]
                    t0 <<= 4
                    a1 := t0                            // byte offset inside CQ page
                    cqe_va = mem64[q_s + NvmeQueue.cq_va]
                    cqe_va += t0

                    a0 = mem64[q_s + NvmeQueue.cq_dma]
                    a2 = NvmeCqe.SIZE
                    a3 = devt.DMA_SYNC_FOR_CPU
                    invoke drv.dmabuf_sync
                    invoke drv.mmio_barrier

                    t0 = mem16[cqe_va + NvmeCqe.status]
                    mem64[stack + frame.st_s] = t0
                    t0 &= 1
                    t1:32 = mem32[q_s + NvmeQueue.cq_phase]
                    if t0 == t1 then
                        t1 = mem16[cqe_va + NvmeCqe.cid]
                        t1 <<= 16
                        t0 = mem64[stack + frame.st_s]
                        t0 |= t1
                        mem64[stack + frame.st_s] = t0

                        // Advance CQ head & toggle phase on wrap
                        t0:32 = mem32[q_s + NvmeQueue.cq_head]
                        t0 += 1
                        a2:32 = mem32[q_s + NvmeQueue.depth]
                        if t0 >=u a2 then
                            t0 = 0
                            a2:32 = mem32[q_s + NvmeQueue.cq_phase]
                            a2 ^= 1
                            mem32[q_s + NvmeQueue.cq_phase] = a2:32
                        end
                        mem32[q_s + NvmeQueue.cq_head] = t0:32

                        // Ring CQyHDBL = bar0 + 0x1000 + (2 * qid + 1) * dstrd_bytes
                        a1 := t0
                        t0:32 = mem32[q_s + NvmeQueue.qid]
                        t0 <<= 1
                        t0 += 1
                        addr @a2, g_dstrd_bytes
                        a2:32 = mem32[a2]
                        t0 *= a2
                        a0 = mem64[stack + frame.bar_s]
                        movi @a2, NVME_REG_DBS
                        a0 += a2
                        a0 += t0
                        mem32[a0] = a1:32
                        invoke drv.mmio_barrier

                        // Match submitted CID & verify NVMe Status Field == 0
                        t0 = mem64[stack + frame.st_s]
                        t1 := t0
                        t1 >>= 16
                        t1 &= 0xffff
                        if t1 == cid_s then
                            t0 >>= 1
                            t0 &= 0x7ff
                            if t0 == 0 then
                                r0 = err.OK
                            else
                                r0 = err.ERR_IO
                            end
                            goto .done
                        end
                        continue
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
                        movi @t1, NVME_TIMEOUT_CMD_NS
                        if t0 >=u t1 then
                            r0 = err.ERR_TIMED_OUT
                            goto .done
                        end
                        movi @a0, NVME_SLEEP_STEP_NS
                        invoke nvme_sleep_ns
                    end
                end
                r0 = err.ERR_TIMED_OUT
            .done:
            end
            ret
        end

    // nvme_hw_quiesce() — clean NVMe controller disable (CC.EN = 0, wait CSTS.RDY = 0)
    align 4
    nvme_hw_quiesce:
        do
            let bar_s @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, align 16
                addr @t0, g_bar0_va
                bar_s = mem64[t0]
                if bar_s ~= 0 then
                    t0:32 = mem32[bar_s + NVME_REG_CC]
                    movi @t1, 0xffffffff
                    if t0:32 ~= t1:32 then
                        t1 := t0
                        t1 &= NVME_CC_EN
                        if t1 ~= 0 then
                            t0 &= ~NVME_CC_EN
                            mem32[bar_s + NVME_REG_CC] = t0:32
                            invoke drv.mmio_barrier
                        end
                        a0 = 0
                        movi @a1, NVME_TIMEOUT_QUIESCE_NS
                        invoke nvme_wait_csts_rdy
                    end
                end
            end
            ret
        end

    // nvme_hw_init() -> ret0=err
    align 4
    nvme_hw_init:
        do
            let bar_s @ abi.s0, io_depth @ abi.s1, to_ns @ abi.s2, sqe @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(cap_lo: u64, cap_hi: u64), align 16
                // 1. Verify PCIe class code == 0x010802 (NVMe) & claim raw PCIe ownership
                movi @a0, drv.H_DRV_PCI
                a1 = 0x08
                invoke drv.pci_cfg_read32
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                r0 >>= 8
                movi @t0, NVME_PCI_CLASS
                if r0 ~= t0 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end

                movi @a0, drv.H_DRV_PCI
                invoke drv.pci_claim_raw
                if r0 ~= err.OK then
                    goto .done
                end

                // 2. Map BAR0 UC once (reused cleanly on HO_OP_RESUME_LOCAL)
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

                // 3. Enable PCI MEM_SPACE | BUS_MASTER (0x06)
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
                movi @a0, drv.H_DRV_PCI
                a1 = 0x04
                invoke drv.pci_cfg_write32
                if r0 ~= err.OK then
                    goto .done
                end

                // 4. Read 64-bit CAP (+0x00) as two 32-bit MMIO reads
                invoke drv.mmio_barrier
                t0:32 = mem32[bar_s + NVME_REG_CAP]
                t1:32 = mem32[bar_s + NVME_REG_CAP + 4]
                mem64[stack + frame.cap_lo] = t0
                mem64[stack + frame.cap_hi] = t1

                movi @a0, 0xffffffff
                if t0:32 == a0:32 then
                    if t1:32 == a0:32 then
                        r0 = err.ERR_DEVICE_LOST
                        goto .done
                    end
                end

                // Validate MPSMIN ([51:48] = cap_hi[19:16]) == 0 (4 KiB host page size)
                a0 := t1
                a0 >>= 16
                a0 &= 0xf
                if a0 ~= 0 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end

                // Extract MQES ([15:0], 0-based): require >= 1, cap I/O depth at 64
                a0 := t0
                a0 &= 0xffff
                if a0 == 0 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end
                io_depth := a0
                io_depth += 1
                if io_depth >u NVME_QUEUE_DEPTH then
                    io_depth = NVME_QUEUE_DEPTH
                end

                // Extract CAP.TO ([31:24], 500 ms units), clamp to [2 s, 5 s]
                a0 := t0
                a0 >>= 24
                a0 &= 0xff
                movi @a1, NVME_TIMEOUT_UNIT_NS
                to_ns := a0
                to_ns *= a1
                movi @a0, NVME_TIMEOUT_MIN_NS
                if to_ns <u a0 then
                    to_ns := a0
                end
                movi @a0, NVME_TIMEOUT_MAX_NS
                if to_ns >u a0 then
                    to_ns := a0
                end

                // Extract CAP.DSTRD ([35:32] = cap_hi[3:0]), doorbell stride = 4 << DSTRD
                a0 := t1
                a0 &= 0xf
                a1 = 4
                while a0 ~= 0 do
                    a1 <<= 1
                    a0 -= 1
                end
                addr @t0, g_dstrd_bytes
                mem32[t0] = a1:32

                // 5. Disable controller (CC.EN = 0) & wait for CSTS.RDY = 0
                t0:32 = mem32[bar_s + NVME_REG_CC]
                t1 := t0
                t1 &= NVME_CC_EN
                if t1 ~= 0 then
                    t0 &= ~NVME_CC_EN
                    mem32[bar_s + NVME_REG_CC] = t0:32
                    invoke drv.mmio_barrier
                end
                a0 = 0
                a1 := to_ns
                invoke nvme_wait_csts_rdy
                if r0 ~= err.OK then
                    goto .done
                end

                // 6. Allocate (or zero-reuse) Admin SQ/CQ, I/O SQ1/CQ1, and 4 KiB Identify/Data DmaBuf
                addr @a0, g_admin_q
                a1 = 0
                a2 = NVME_QUEUE_DEPTH
                invoke nvme_alloc_queue
                if r0 ~= err.OK then
                    goto .done
                end

                addr @a0, g_io_q
                a1 = 1
                a2 := io_depth
                invoke nvme_alloc_queue
                if r0 ~= err.OK then
                    goto .done
                end

                addr @t0, g_data_va
                a0 = mem64[t0]
                if a0 == 0 then
                    movi @a0, drv.H_DRV_PCI
                    movi @a1, typ.PAGE_SIZE
                    a2 = devt.DMA_DIR_BIDIR
                    addr @a3, g_data_vmo
                    addr @a4, g_data_dma
                    addr @a5, g_data_iova
                    invoke drv.dmabuf_alloc
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    addr @t0, g_data_va
                    mem64[t0] = r0
                else
                    movi @a1, typ.PAGE_SIZE
                    invoke mem.zero
                end

                // 7. Program AQA, ASQ, ACQ
                movi @t0, NVME_AQA_VAL
                mem32[bar_s + NVME_REG_AQA] = t0:32

                addr @t1, g_admin_q
                t0 = mem64[t1 + NvmeQueue.sq_iova]
                mem32[bar_s + NVME_REG_ASQ] = t0:32
                t0 >>= 32
                mem32[bar_s + NVME_REG_ASQ_HI] = t0:32

                t0 = mem64[t1 + NvmeQueue.cq_iova]
                mem32[bar_s + NVME_REG_ACQ] = t0:32
                t0 >>= 32
                mem32[bar_s + NVME_REG_ACQ_HI] = t0:32
                invoke drv.mmio_barrier

                // 8. Enable controller (CC = 0x00460001) & wait for CSTS.RDY = 1
                movi @t0, NVME_CC_ENABLE_VAL
                mem32[bar_s + NVME_REG_CC] = t0:32
                invoke drv.mmio_barrier

                a0 = NVME_CSTS_RDY
                a1 := to_ns
                invoke nvme_wait_csts_rdy
                if r0 ~= err.OK then
                    goto .done
                end

                // Mask pin interrupts via INTMS (completions drained synchronously with Port sleep)
                movi @t0, 0xffffffff
                mem32[bar_s + NVME_REG_INTMS] = t0:32
                invoke drv.mmio_barrier

                // 9. Admin IDENTIFY NAMESPACE 1 (opcode=0x06, NSID=1, CNS=0)
                addr @t0, g_data_dma
                a0 = mem64[t0]
                a1 = 0
                movi @a2, typ.PAGE_SIZE
                a3 = devt.DMA_SYNC_FOR_CPU
                invoke drv.dmabuf_sync

                addr @a0, g_admin_q
                invoke nvme_prepare_sqe
                sqe := r0
                t0 = NVME_ADMIN_IDENTIFY
                mem8[sqe + NvmeSqe.opcode] = t0
                t0 = 1
                mem32[sqe + NvmeSqe.nsid] = t0:32
                addr @t0, g_data_iova
                t0 = mem64[t0]
                mem64[sqe + NvmeSqe.prp1] = t0
                t0 = NVME_CNS_NS
                mem32[sqe + NvmeSqe.cdw10] = t0:32

                addr @a0, g_admin_q
                invoke nvme_commit_and_wait
                if r0 ~= err.OK then
                    goto .done
                end

                addr @t0, g_data_dma
                a0 = mem64[t0]
                a1 = 0
                movi @a2, typ.PAGE_SIZE
                a3 = devt.DMA_SYNC_FOR_CPU
                invoke drv.dmabuf_sync

                // Parse NSZE (+0x00), FLBAS (+0x1A), LBAF[flbas].LBADS (+0x80 + flbas*4 + 2)
                addr @t0, g_data_va
                t0 = mem64[t0]
                a0 = mem64[t0 + NVME_NS_NSZE_OFF]
                if a0 == 0 then
                    r0 = err.ERR_NOT_FOUND
                    goto .done
                end
                t1 = mem8[t0 + NVME_NS_FLBAS_OFF]
                t1 &= 0x0f
                t1 <<= 2
                t1 += NVME_NS_LBAF0_OFF + 2
                t1 = mem8[t0 + t1]
                if t1 <u 9 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end
                if t1 >u 12 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end
                addr @a1, g_lba_shift
                mem32[a1] = t1:32

                t1 -= 9
                while t1 ~= 0 do
                    a1 := a0
                    a1 >>= 63
                    if a1 ~= 0 then
                        r0 = err.ERR_RANGE
                        goto .done
                    end
                    a0 <<= 1
                    t1 -= 1
                end
                addr @t0, g_cap_sectors
                mem64[t0] = a0

                // 10. Admin CREATE I/O CQ 1 (opcode=0x05, CDW10=((io_depth-1)<<16)|1, CDW11=1)
                addr @a0, g_admin_q
                invoke nvme_prepare_sqe
                sqe := r0
                t0 = NVME_ADMIN_CREATE_IOCQ
                mem8[sqe + NvmeSqe.opcode] = t0
                addr @t0, g_io_q
                t0 = mem64[t0 + NvmeQueue.cq_iova]
                mem64[sqe + NvmeSqe.prp1] = t0
                t0 := io_depth
                t0 -= 1
                t0 <<= 16
                t0 |= 1
                mem32[sqe + NvmeSqe.cdw10] = t0:32
                t0 = 1                                  // PC=1, IEN=0
                mem32[sqe + NvmeSqe.cdw11] = t0:32

                addr @a0, g_admin_q
                invoke nvme_commit_and_wait
                if r0 ~= err.OK then
                    goto .done
                end

                // 11. Admin CREATE I/O SQ 1 (opcode=0x01, CDW10=((io_depth-1)<<16)|1, CDW11=(1<<16)|1)
                addr @a0, g_admin_q
                invoke nvme_prepare_sqe
                sqe := r0
                t0 = NVME_ADMIN_CREATE_IOSQ
                mem8[sqe + NvmeSqe.opcode] = t0
                addr @t0, g_io_q
                t0 = mem64[t0 + NvmeQueue.sq_iova]
                mem64[sqe + NvmeSqe.prp1] = t0
                t0 := io_depth
                t0 -= 1
                t0 <<= 16
                t0 |= 1
                mem32[sqe + NvmeSqe.cdw10] = t0:32
                movi @t0, 0x00010001                    // CQID=1, PC=1
                mem32[sqe + NvmeSqe.cdw11] = t0:32

                addr @a0, g_admin_q
                invoke nvme_commit_and_wait
                if r0 ~= err.OK then
                    goto .done
                end

                movi @a0, drv.H_DRV_PCI
                invoke drv.pci_irq_ack
                r0 = err.OK
            .done:
            end
            ret
        end

    align 4
    nvme_bind_active:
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
    nvme_unbind_active:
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

    // nvme_send_ho(arg0=op, arg1=epoch, arg2=aux, arg3=opt_vmo_h) -> ret0=err
    align 4
    nvme_send_ho:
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

    // nvme_do_nvm_io(arg0=nvm_opcode(FLUSH=0,WRITE=1,READ=2), arg1=lba_512) -> ret0=err
    // Executes 512B READ/WRITE (handling LBADS 9..12 cleanly) or FLUSH on I/O Queue 1 with full DMA sync.
    align 4
    nvme_do_nvm_io:
        do
            let opc_s @ abi.s0, slba_s @ abi.s1, sqe_s @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                opc_s := a0
                slba_s := a1

                if opc_s == NVME_NVM_FLUSH then
                    addr @a0, g_io_q
                    invoke nvme_prepare_sqe
                    sqe_s := r0
                    t0 = NVME_NVM_FLUSH
                    mem8[sqe_s + NvmeSqe.opcode] = t0
                    t0 = 1
                    mem32[sqe_s + NvmeSqe.nsid] = t0:32
                    addr @a0, g_io_q
                    invoke nvme_commit_and_wait
                    goto .done
                end

                // Require 512B native block alignment for extra_shift = g_lba_shift - 9
                addr @t0, g_lba_shift
                t0:32 = mem32[t0]
                t0 -= 9
                while t0 ~= 0 do
                    t1 := slba_s
                    t1 &= 1
                    if t1 ~= 0 then
                        r0 = err.ERR_INVAL
                        goto .done
                    end
                    slba_s >>= 1
                    t0 -= 1
                end

                // Pre-DMA cache sync on g_data_dma
                addr @t0, g_data_dma
                a0 = mem64[t0]
                a1 = 0
                movi @a2, typ.PAGE_SIZE
                if opc_s == NVME_NVM_WRITE then
                    a3 = devt.DMA_SYNC_FOR_DEV
                else
                    a3 = devt.DMA_SYNC_FOR_CPU
                end
                invoke drv.dmabuf_sync

                // Populate I/O SQ 1 SQE (1 native block, NLB=0)
                addr @a0, g_io_q
                invoke nvme_prepare_sqe
                sqe_s := r0
                mem8[sqe_s + NvmeSqe.opcode] = opc_s
                t0 = 1
                mem32[sqe_s + NvmeSqe.nsid] = t0:32
                addr @t0, g_data_iova
                t0 = mem64[t0]
                mem64[sqe_s + NvmeSqe.prp1] = t0
                mem32[sqe_s + NvmeSqe.cdw10] = slba_s:32
                t0 := slba_s
                t0 >>= 32
                mem32[sqe_s + NvmeSqe.cdw11] = t0:32
                t0 = 0                                  // 0-based NLB = 0 -> 1 block
                mem32[sqe_s + NvmeSqe.cdw12] = t0:32

                addr @a0, g_io_q
                invoke nvme_commit_and_wait
                if r0 ~= err.OK then
                    goto .done
                end

                if opc_s == NVME_NVM_READ then
                    addr @t0, g_data_dma
                    a0 = mem64[t0]
                    a1 = 0
                    movi @a2, typ.PAGE_SIZE
                    a3 = devt.DMA_SYNC_FOR_CPU
                    invoke drv.dmabuf_sync
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    // nvme_handle_client() -> ret0=1 if message handled, 0 if none pending
    // Speaks the EXACT SAME GBLK001 wire protocol as virtio-blk.exe!
    align 4
    nvme_handle_client:
        do
            let mlen_s @ abi.s0, op_s @ abi.s1, lba_s @ abi.s2, rlen_s @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                movi @a0, drv.H_DRV_CLIENT
                addr @a1, g_req_buf
                a2 = BLK_MSG_MAX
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
                if mlen_s <u drv.DrvBlkReq.SIZE then
                    r0 = 1
                    goto .done
                end

                addr @t0, g_req_buf
                t1:32 = mem32[t0 + drv.DrvBlkReq.magic]
                movi @a0, drv.DRV_BLK_MAGIC
                if t1:32 ~= a0:32 then
                    r0 = 1
                    goto .done
                end

                op_s = mem16[t0 + drv.DrvBlkReq.op]
                lba_s = mem64[t0 + drv.DrvBlkReq.lba]
                rlen_s = drv.DrvBlkResp.SIZE

                addr @a0, g_resp_buf
                a1 = drv.DrvBlkResp.SIZE
                invoke mem.zero
                addr @t0, g_resp_buf
                movi @t1, drv.DRV_BLK_MAGIC
                mem32[t0 + drv.DrvBlkResp.magic] = t1:32
                addr @t1, g_req_buf
                a0 = mem64[t1 + drv.DrvBlkReq.seq]
                mem64[t0 + drv.DrvBlkResp.seq] = a0
                addr @t1, g_epoch
                a0 = mem64[t1]
                mem32[t0 + drv.DrvBlkResp.gen] = a0:32
                addr @t1, g_cap_sectors
                a0 = mem64[t1]
                mem64[t0 + drv.DrvBlkResp.cap_sectors] = a0

                if op_s == drv.DRV_BLK_OP_INFO then
                    t1 = err.OK
                    mem32[t0 + drv.DrvBlkResp.status] = t1:32
                elseif op_s == drv.DRV_BLK_OP_READ then
                    addr @t1, g_cap_sectors
                    t1 = mem64[t1]
                    if lba_s >=u t1 then
                        t1 = err.ERR_RANGE
                        mem32[t0 + drv.DrvBlkResp.status] = t1:32
                    else
                        a0 = NVME_NVM_READ
                        a1 := lba_s
                        invoke nvme_do_nvm_io
                        addr @t0, g_resp_buf
                        mem32[t0 + drv.DrvBlkResp.status] = r0:32
                        if r0 == err.OK then
                            a0 := t0
                            a0 += drv.DrvBlkResp.SIZE
                            addr @t1, g_data_va
                            a1 = mem64[t1]
                            a2 = devt.BLOCK_SECTOR_BYTES
                            invoke mem.copy

                            addr @t0, g_resp_buf
                            t1 = devt.BLOCK_SECTOR_BYTES
                            mem32[t0 + drv.DrvBlkResp.out_bytes] = t1:32
                            rlen_s = drv.DrvBlkResp.SIZE + devt.BLOCK_SECTOR_BYTES

                            addr @t0, g_reqs
                            t1 = mem64[t0]
                            t1 += 1
                            mem64[t0] = t1
                        end
                    end
                elseif op_s == drv.DRV_BLK_OP_WRITE then
                    addr @t1, g_cap_sectors
                    t1 = mem64[t1]
                    if mlen_s <u (drv.DrvBlkReq.SIZE + devt.BLOCK_SECTOR_BYTES) then
                        t1 = err.ERR_INVAL
                        mem32[t0 + drv.DrvBlkResp.status] = t1:32
                    elseif lba_s >=u t1 then
                        t1 = err.ERR_RANGE
                        mem32[t0 + drv.DrvBlkResp.status] = t1:32
                    else
                        addr @t1, g_data_va
                        a0 = mem64[t1]
                        addr @a1, g_req_buf
                        a1 += drv.DrvBlkReq.SIZE
                        a2 = devt.BLOCK_SECTOR_BYTES
                        invoke mem.copy

                        a0 = NVME_NVM_WRITE
                        a1 := lba_s
                        invoke nvme_do_nvm_io
                        addr @t0, g_resp_buf
                        mem32[t0 + drv.DrvBlkResp.status] = r0:32
                        if r0 == err.OK then
                            addr @t0, g_reqs
                            t1 = mem64[t0]
                            t1 += 1
                            mem64[t0] = t1
                        end
                    end
                elseif op_s == drv.DRV_BLK_OP_FLUSH then
                    a0 = NVME_NVM_FLUSH
                    a1 = 0
                    invoke nvme_do_nvm_io
                    addr @t0, g_resp_buf
                    mem32[t0 + drv.DrvBlkResp.status] = r0:32
                    if r0 == err.OK then
                        addr @t0, g_reqs
                        t1 = mem64[t0]
                        t1 += 1
                        mem64[t0] = t1
                    end
                else
                    t1 = err.ERR_UNSUPPORTED
                    mem32[t0 + drv.DrvBlkResp.status] = t1:32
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

    // nvme_handle_handover() -> ret0=0 none, 1 handled, 2 retire
    align 4
    nvme_handle_handover:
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
                    invoke nvme_send_ho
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

                // ---- HO_OP_PREPARE: unbind, flush, disable NVMe (CC.EN=0 -> CSTS.RDY=0), seal HandoverBlob ----
                invoke nvme_unbind_active
                a0 = NVME_NVM_FLUSH
                a1 = 0
                invoke nvme_do_nvm_io
                invoke nvme_hw_quiesce

                a0 = handover.HO_SVC_DRV_BLK
                a1 := ep_s
                addr @t0, g_reqs
                a2 = mem64[t0]
                addr @t0, g_cap_sectors
                a3 = mem64[t0]
                a4 = 0
                invoke drv.handover_seal_blob
                if r1 ~= err.OK then
                    a2 := r1
                    a0 = handover.HO_OP_CHECKPOINT_FAIL
                    a1 := ep_s
                    a3 = 0
                    invoke nvme_send_ho
                    invoke nvme_hw_init
                    invoke nvme_bind_active
                    r0 = 1
                    goto .done
                end

                a3 := r0
                a0 = handover.HO_OP_CHECKPOINT_OK
                a1 := ep_s
                a2 = drv.DRV_HANDOVER_BLOB_BYTES
                invoke nvme_send_ho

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
                    invoke nvme_send_ho
                    goto .quiesced_wait
                end
                if op_s:32 == handover.HO_OP_RETIRE then
                    r0 = 2
                    goto .done
                end
                if op_s:32 == handover.HO_OP_RESUME_LOCAL then
                    invoke nvme_hw_init
                    if r0 ~= err.OK then
                        a2 := r0
                        a0 = handover.HO_OP_CHECKPOINT_FAIL
                        a1 := ep_s
                        a3 = 0
                        invoke nvme_send_ho
                        r0 = 2
                        goto .done
                    end
                    invoke nvme_bind_active
                    a0 = handover.HO_OP_READY
                    a1 := ep_s
                    a2 = 0
                    a3 = 0
                    invoke nvme_send_ho
                    r0 = 1
                    goto .done
                end
                goto .quiesced_wait
            .done:
            end
            ret
        end

    // nvme_wait_activate() -> ret0=err
    align 4
    nvme_wait_activate:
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
                    invoke nvme_send_ho
                    goto .wait_loop
                end
                if t1:32 ~= handover.HO_OP_ACTIVATE then
                    goto .wait_loop
                end

                if hcnt_s >=u 1 then
                    addr @t0, g_ho_h
                    a0 = mem64[t0]
                    a1 = handover.HO_SVC_DRV_BLK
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
                        invoke nvme_send_ho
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

                invoke nvme_hw_init
                if r0 ~= err.OK then
                    ep_s := r0
                    a0 = handover.HO_OP_CHECKPOINT_FAIL
                    addr @t0, g_epoch
                    a1 = mem64[t0]
                    a2 := ep_s
                    a3 = 0
                    invoke nvme_send_ho
                    r0 := ep_s
                    goto .done
                end

                invoke nvme_bind_active
                a0 = handover.HO_OP_READY
                addr @t0, g_epoch
                a1 = mem64[t0]
                a2 = 0
                a3 = 0
                invoke nvme_send_ho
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

                // Create main event Port (0% idle CPU) & unbound sleep Port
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
                    invoke nvme_wait_activate
                    if r0 ~= err.OK then
                        goto .exit_err
                    end
                else
                    invoke nvme_hw_init
                    if r0 ~= err.OK then
                        goto .exit_err
                    end
                    invoke nvme_bind_active
                end

            .main_loop:
                invoke nvme_handle_handover
                if r0 == 2 then
                    goto .exit_ok
                end
                if r0 == 1 then
                    goto .main_loop
                end

                invoke nvme_handle_client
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
                        movi @a0, drv.H_DRV_PCI
                        invoke drv.pci_irq_ack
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
