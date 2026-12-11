// user/drivers/virtio_blk/virtio_blk.asm — Standalone Dual-Arch Bare-Metal VirtIO-Blk Microdriver
// Serves GBLK001 over Slot 4 (H_DRV_CLIENT) using raw PCIe handle Slot 3 (H_DRV_PCI).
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

BLK_IO_STATUS_OFF = 0x40
BLK_IO_DATA_OFF   = 0x200
BLK_MSG_MAX       = 640

region bss, write, nobits, align=16
    g_port_h:       reserve u64
    g_has_ho:       reserve u64
    g_epoch:        reserve u64
    g_reqs:         reserve u64
    g_cap_sectors:  reserve u64
    g_io_vmo:       reserve u64
    g_io_dma:       reserve u64
    g_io_va:        reserve u64
    g_io_iova:      reserve u64
    g_caps:         reserve u8[drv.VirtioPciCaps.SIZE]
    g_vq0:          reserve u8[drv.VirtioQueue.SIZE]
    g_ev:           reserve u8[ipc.PortEvent.SIZE]
    g_req_buf:      reserve u8[BLK_MSG_MAX]
    g_resp_buf:     reserve u8[BLK_MSG_MAX]
    g_ho_msg:       reserve u8[handover.HandoverControlMsg.SIZE]
    g_ho_h:         reserve u64[8]
end

contract blk_hw_init
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 512
    stack_net 0
end

contract blk_bind_active
    inputs    none
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract blk_unbind_active
    inputs    none
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract blk_send_ho
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

contract blk_do_io
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 448
    stack_net 0
end

contract blk_handle_client
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 640
    stack_net 0
end

contract blk_handle_handover
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 896
    stack_net 0
end

contract blk_wait_activate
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

    // blk_hw_init() -> ret0=err
    align 4
    blk_hw_init:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, align 16
                // 1. Claim raw ownership of VirtIO-Blk PCIe function
                movi @a0, drv.H_DRV_PCI
                invoke drv.pci_claim_raw
                if r0 ~= err.OK then
                    goto .done
                end

                // 2. Discover Modern VirtIO 1.x PCI capabilities once
                addr @t0, g_caps
                a0 = mem64[t0 + drv.VirtioPciCaps.common_va]
                if a0 == 0 then
                    movi @a0, drv.H_DRV_PCI
                    addr @a1, g_caps
                    invoke drv.virtio_discover_caps
                    if r0 ~= err.OK then
                        goto .done
                    end
                end

                // 3. Reset & negotiate VIRTIO_F_VERSION_1 + VIRTIO_BLK_F_FLUSH (bit 9)
                movi @a0, drv.H_DRV_PCI
                addr @a1, g_caps
                a2 = (1 << 9)
                invoke drv.virtio_reset_and_init
                if r0 ~= err.OK then
                    goto .done
                end

                // 4. Read 64-bit capacity_sectors from DEVICE_CFG (+0x00 lo32, +0x04 hi32)
                addr @t0, g_caps
                t0 = mem64[t0 + drv.VirtioPciCaps.devcfg_va]
                if t0 == 0 then
                    r0 = err.ERR_NOT_FOUND
                    goto .done
                end
                a0:32 = mem32[t0 + 0]
                t1:32 = mem32[t0 + 4]
                t1 <<= 32
                a0 |= t1
                addr @t0, g_cap_sectors
                mem64[t0] = a0

                // 5. Setup Queue 0 in pinned 1-page DmaBuf
                movi @a0, drv.H_DRV_PCI
                addr @a1, g_caps
                a2 = 0
                addr @a3, g_vq0
                invoke drv.virtio_setup_queue
                if r0 ~= err.OK then
                    goto .done
                end

                // 6. Allocate 1-page I/O DmaBuf (hdr@+0x00, status@+0x40, data@+0x200) once
                addr @t0, g_io_va
                a0 = mem64[t0]
                if a0 == 0 then
                    movi @a0, drv.H_DRV_PCI
                    movi @a1, typ.PAGE_SIZE
                    a2 = devt.DMA_DIR_BIDIR
                    addr @a3, g_io_vmo
                    addr @a4, g_io_dma
                    addr @a5, g_io_iova
                    invoke drv.dmabuf_alloc
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    addr @t0, g_io_va
                    mem64[t0] = r0
                end

                // 7. Bring device live & unmask IRQ
                addr @a0, g_caps
                invoke drv.virtio_driver_ok
                movi @a0, drv.H_DRV_PCI
                addr @a1, g_caps
                invoke drv.virtio_ack_isr
                r0 = err.OK
            .done:
            end
            ret
        end

    align 4
    blk_bind_active:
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
    blk_unbind_active:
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

    // blk_send_ho(arg0=op, arg1=epoch, arg2=aux, arg3=opt_vmo_h) -> ret0=err
    align 4
    blk_send_ho:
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

    // blk_do_io(arg0=vblk_type(0=IN,1=OUT,4=FLUSH), arg1=lba) -> ret0=err
    // Submits 3-descriptor chain (or 2-descriptor chain for FLUSH) on Q0 with full DmaBuf sync.
    align 4
    blk_do_io:
        do
            let vtype_s @ abi.s0, lba_s @ abi.s1, iova_s @ abi.s2, qva_s @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                vtype_s := a0
                lba_s := a1
                addr @t0, g_io_iova
                iova_s = mem64[t0]
                addr @t0, g_vq0
                qva_s = mem64[t0 + drv.VirtioQueue.va]

                // Build 16B VirtioBlkReqHdr at +0x00 and 0xFF status sentinel at +0x40
                addr @t0, g_io_va
                t0 = mem64[t0]
                mem32[t0 + 0] = vtype_s:32
                t1 = 0
                mem32[t0 + 4] = t1:32
                mem64[t0 + 8] = lba_s
                t1 = 0xff
                mem8[t0 + BLK_IO_STATUS_OFF] = t1

                // Sync header + data FOR_DEV, then clean/invalidate status & read target
                addr @t0, g_io_dma
                a0 = mem64[t0]
                a1 = 0
                a2 = 1024
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke drv.dmabuf_sync

                addr @t0, g_io_dma
                a0 = mem64[t0]
                a1 = BLK_IO_STATUS_OFF
                a2 = 64
                a3 = devt.DMA_SYNC_FOR_CPU
                invoke drv.dmabuf_sync

                if vtype_s == drv.VIRTIO_BLK_T_IN then
                    addr @t0, g_io_dma
                    a0 = mem64[t0]
                    a1 = BLK_IO_DATA_OFF
                    a2 = devt.BLOCK_SECTOR_BYTES
                    a3 = devt.DMA_SYNC_FOR_CPU
                    invoke drv.dmabuf_sync
                end

                // desc[0]: 16B header (device-readable, NEXT -> 1)
                a0 := qva_s
                a1 = 0
                a2 := iova_s
                a3 = 16
                a4 = drv.VIRTQ_DESC_F_NEXT
                a5 = 1
                invoke drv.virtio_desc_set

                if vtype_s == drv.VIRTIO_BLK_T_FLUSH then
                    // desc[1]: 1B status (device-writable)
                    a0 := qva_s
                    a1 = 1
                    a2 := iova_s
                    a2 += BLK_IO_STATUS_OFF
                    a3 = 1
                    a4 = drv.VIRTQ_DESC_F_WRITE
                    a5 = 0
                    invoke drv.virtio_desc_set
                else
                    // desc[1]: 512B sector buffer (WRITE flag for READ, device-read for WRITE, NEXT -> 2)
                    a0 := qva_s
                    a1 = 1
                    a2 := iova_s
                    a2 += BLK_IO_DATA_OFF
                    a3 = devt.BLOCK_SECTOR_BYTES
                    a4 = drv.VIRTQ_DESC_F_NEXT
                    if vtype_s == drv.VIRTIO_BLK_T_IN then
                        a4 |= drv.VIRTQ_DESC_F_WRITE
                    end
                    a5 = 2
                    invoke drv.virtio_desc_set

                    // desc[2]: 1B status (device-writable)
                    a0 := qva_s
                    a1 = 2
                    a2 := iova_s
                    a2 += BLK_IO_STATUS_OFF
                    a3 = 1
                    a4 = drv.VIRTQ_DESC_F_WRITE
                    a5 = 0
                    invoke drv.virtio_desc_set
                end

                // Kick Q0 & wait on PCI IRQ via Port
                addr @a0, g_caps
                addr @a1, g_vq0
                a2 = 0
                invoke drv.virtio_kick

                movi @a0, drv.H_DRV_PCI
                addr @t0, g_port_h
                a1 = mem64[t0]
                addr @a2, g_caps
                addr @a3, g_vq0
                invoke drv.virtio_wait_used
                if r0 ~= err.OK then
                    goto .done
                end

                // Sync status + read buffer FOR_CPU for non-coherent ARM64 DMA
                addr @t0, g_io_dma
                a0 = mem64[t0]
                a1 = 0
                a2 = 1024
                a3 = devt.DMA_SYNC_FOR_CPU
                invoke drv.dmabuf_sync

                addr @t0, g_io_va
                t0 = mem64[t0]
                t1 = mem8[t0 + BLK_IO_STATUS_OFF]
                if t1 ~= 0 then
                    r0 = err.ERR_IO
                else
                    r0 = err.OK
                end
            .done:
            end
            ret
        end

    // blk_handle_client() -> ret0=1 if message handled, 0 if none pending
    align 4
    blk_handle_client:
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

                // Prepare response header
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
                        a0 = drv.VIRTIO_BLK_T_IN
                        a1 := lba_s
                        invoke blk_do_io
                        addr @t0, g_resp_buf
                        mem32[t0 + drv.DrvBlkResp.status] = r0:32
                        if r0 == err.OK then
                            a0 := t0
                            a0 += drv.DrvBlkResp.SIZE
                            addr @t1, g_io_va
                            a1 = mem64[t1]
                            a1 += BLK_IO_DATA_OFF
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
                        addr @t1, g_io_va
                        a0 = mem64[t1]
                        a0 += BLK_IO_DATA_OFF
                        addr @a1, g_req_buf
                        a1 += drv.DrvBlkReq.SIZE
                        a2 = devt.BLOCK_SECTOR_BYTES
                        invoke mem.copy

                        a0 = drv.VIRTIO_BLK_T_OUT
                        a1 := lba_s
                        invoke blk_do_io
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
                    a0 = drv.VIRTIO_BLK_T_FLUSH
                    a1 = 0
                    invoke blk_do_io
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

    // blk_handle_handover() -> ret0=0 none, 1 handled, 2 retire
    align 4
    blk_handle_handover:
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
                    invoke blk_send_ho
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

                // ---- HO_OP_PREPARE: unbind, flush & quiesce VirtIO-Blk, seal HandoverBlob ----
                invoke blk_unbind_active
                a0 = drv.VIRTIO_BLK_T_FLUSH
                a1 = 0
                invoke blk_do_io
                addr @a0, g_caps
                invoke drv.virtio_quiesce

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
                    invoke blk_send_ho
                    invoke blk_hw_init
                    invoke blk_bind_active
                    r0 = 1
                    goto .done
                end

                a3 := r0
                a0 = handover.HO_OP_CHECKPOINT_OK
                a1 := ep_s
                a2 = drv.DRV_HANDOVER_BLOB_BYTES
                invoke blk_send_ho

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
                    invoke blk_send_ho
                    goto .quiesced_wait
                end
                if op_s:32 == handover.HO_OP_RETIRE then
                    r0 = 2
                    goto .done
                end
                if op_s:32 == handover.HO_OP_RESUME_LOCAL then
                    invoke blk_hw_init
                    if r0 ~= err.OK then
                        a2 := r0
                        a0 = handover.HO_OP_CHECKPOINT_FAIL
                        a1 := ep_s
                        a3 = 0
                        invoke blk_send_ho
                        r0 = 2
                        goto .done
                    end
                    invoke blk_bind_active
                    a0 = handover.HO_OP_READY
                    a1 := ep_s
                    a2 = 0
                    a3 = 0
                    invoke blk_send_ho
                    r0 = 1
                    goto .done
                end
                goto .quiesced_wait
            .done:
            end
            ret
        end

    // blk_wait_activate() -> ret0=err
    align 4
    blk_wait_activate:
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
                    invoke blk_send_ho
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
                        invoke blk_send_ho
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

                invoke blk_hw_init
                if r0 ~= err.OK then
                    ep_s := r0
                    a0 = handover.HO_OP_CHECKPOINT_FAIL
                    addr @t0, g_epoch
                    a1 = mem64[t0]
                    a2 := ep_s
                    a3 = 0
                    invoke blk_send_ho
                    r0 := ep_s
                    goto .done
                end

                invoke blk_bind_active
                a0 = handover.HO_OP_READY
                addr @t0, g_epoch
                a1 = mem64[t0]
                a2 = 0
                a3 = 0
                invoke blk_send_ho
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

                a0 := r0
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
                    invoke blk_wait_activate
                    if r0 ~= err.OK then
                        goto .exit_err
                    end
                else
                    invoke blk_hw_init
                    if r0 ~= err.OK then
                        goto .exit_err
                    end
                    invoke blk_bind_active
                end

            .main_loop:
                invoke blk_handle_handover
                if r0 == 2 then
                    goto .exit_ok
                end
                if r0 == 1 then
                    goto .main_loop
                end

                invoke blk_handle_client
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
                        addr @a1, g_caps
                        invoke drv.virtio_ack_isr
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
