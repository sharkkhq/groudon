// user/lib/driver.asm — Ruby Bare-Metal Assembly Userspace Microdriver SDK (0 bytes emitted on import)
// Dual-Arch (`sysv_x64` + `aapcs64`), 100% PIC, `--no-simd`, `contract`-proven, pin-safe.
//
// Callers emitting `drv.text` must also emit `usys.text`, `mem.text`, `handover.text`, `crc.rodata`, and `crc.text`.

module_version 1, 0, 0

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/sys_types.asm" as st
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/mem.asm" as mem
import "user/lib/system_calls.asm" as usys
import "user/lib/handover.asm" as handover

if_arch x86
    bits 64
    DRV_IS_ARM64 = 0
elseif_arch aarch64
    DRV_IS_ARM64 = 1
end

// ============================================================================
// Standard Userspace Microdriver Handle Slots & Lifecycle Constants
// ============================================================================

H_DRV_SELF_PROC         = (1 << 16) | 0
H_DRV_SELF_SPACE        = (1 << 16) | 1
H_DRV_SELF_JOB          = (1 << 16) | 2
H_DRV_PCI               = (1 << 16) | 3         // DEV_KIND_PCI_RAW capability handle
H_DRV_CLIENT            = (1 << 16) | 4         // escrowed service protocol OBJ_CHANNEL_END
H_DRV_HANDOVER          = (1 << 16) | 5         // optional RHO1 handover OBJ_CHANNEL_END

DRV_ENTRY_STANDBY       = 100                   // entry_arg for standby handover activation
HO_SVC_DRV_RNG          = handover.HO_SVC_DRV_RNG
HO_SVC_DRV_GPU          = handover.HO_SVC_DRV_GPU
HO_SVC_DRV_USB          = handover.HO_SVC_DRV_USB

// Port correlation keys
DRV_KEY_CLIENT          = 1
DRV_KEY_HANDOVER        = 2
DRV_KEY_PCI_IRQ         = 3

// ============================================================================
// Modern VirtIO 1.x PCI Constants
// ============================================================================

PCI_VENDOR_VIRTIO       = 0x1af4
PCI_DEV_NET_MODERN      = 0x1041
PCI_DEV_BLK_MODERN      = 0x1042
PCI_DEV_RNG_MODERN      = 0x1044

VIRTIO_PCI_CAP_COMMON_CFG = 1
VIRTIO_PCI_CAP_NOTIFY_CFG = 2
VIRTIO_PCI_CAP_ISR_CFG    = 3
VIRTIO_PCI_CAP_DEVICE_CFG = 4

VIRTIO_ST_ACK           = 1
VIRTIO_ST_DRIVER        = 2
VIRTIO_ST_DRIVER_OK     = 4
VIRTIO_ST_FEATURES_OK   = 8

VIRTQ_SIZE              = 64                    // 64 descs: desc@+0x000, avail@+0x400, used@+0x800 (1 page)
VIRTQ_AVAIL_OFF         = 0x400
VIRTQ_AVAIL_IDX_OFF     = 0x402
VIRTQ_AVAIL_RING_OFF    = 0x404
VIRTQ_USED_OFF          = 0x800
VIRTQ_USED_IDX_OFF      = 0x802
VIRTQ_USED_RING_OFF     = 0x804
VIRTQ_DESC_F_NEXT       = 1
VIRTQ_DESC_F_WRITE      = 2

VIRTIO_BLK_T_IN         = 0
VIRTIO_BLK_T_OUT        = 1
VIRTIO_BLK_T_FLUSH      = 4

VIRTIO_NET_HDR_SIZE     = 12

// ============================================================================
// Frozen Driver Channel Wire Protocols (layout=c, Compile-Time Size Proofs)
// ============================================================================

// ---- RNG1: VirtIO-Rng Microdriver Protocol ----
DRV_RNG_MAGIC           = 0x31474E52            // "RNG1" LE
DRV_RNG_OP_INFO         = 1
DRV_RNG_OP_READ         = 2

struct DrvRngReq, layout=c
    magic:      u32                             // +0x00 DRV_RNG_MAGIC
    op:         u16                             // +0x04 DRV_RNG_OP_*
    req_bytes:  u16                             // +0x06 requested bytes (1..56)
    seq:        u64                             // +0x08 caller sequence number
end
assert DrvRngReq.SIZE == 16

struct DrvRngResp, layout=c
    magic:      u32                             // +0x00 DRV_RNG_MAGIC
    status:     i32                             // +0x04 err.OK or negative error
    out_bytes:  u32                             // +0x08 valid bytes in data[]
    gen:        u32                             // +0x0C driver handover generation / epoch
    seq:        u64                             // +0x10 echoed sequence number
    data:       u8[56]                          // +0x18 entropy bytes (or INFO: vendor_dev:u32, bdf:u32, reqs:u64)
end
assert DrvRngResp.SIZE == 80

// ---- BLK1: Block Microdriver Protocol ----
DRV_BLK_MAGIC           = 0x314B4C42            // "BLK1" LE
DRV_BLK_OP_INFO         = 1
DRV_BLK_OP_READ         = 2
DRV_BLK_OP_WRITE        = 3
DRV_BLK_OP_FLUSH        = 4

struct DrvBlkReq, layout=c
    magic:      u32                             // +0x00 DRV_BLK_MAGIC
    op:         u16                             // +0x04 DRV_BLK_OP_*
    flags:      u16                             // +0x06 reserved (0)
    lba:        u64                             // +0x08 512-byte sector index
    count:      u32                             // +0x10 sector count (1 for inline READ/WRITE)
    reserved:   u32                             // +0x14 reserved (0)
    seq:        u64                             // +0x18 caller sequence number
end
assert DrvBlkReq.SIZE == 32

struct DrvBlkResp, layout=c
    magic:      u32                             // +0x00 DRV_BLK_MAGIC
    status:     i32                             // +0x04 err.OK or negative error
    out_bytes:  u32                             // +0x08 inline trailing payload bytes (0 or 512)
    gen:        u32                             // +0x0C driver handover generation / epoch
    seq:        u64                             // +0x10 echoed sequence number
    cap_sectors: u64                            // +0x18 device capacity in 512-byte sectors
end
assert DrvBlkResp.SIZE == 32

// ---- NET1: Network Microdriver Protocol ----
DRV_NET_MAGIC           = 0x3154454E            // "NET1" LE
DRV_NET_OP_INFO         = 1
DRV_NET_OP_TX           = 2
DRV_NET_OP_RX_POLL      = 3

struct DrvNetReq, layout=c
    magic:      u32                             // +0x00 DRV_NET_MAGIC
    op:         u16                             // +0x04 DRV_NET_OP_*
    frame_len:  u16                             // +0x06 inline TX frame length (for TX)
    seq:        u64                             // +0x08 caller sequence number
end
assert DrvNetReq.SIZE == 16

struct DrvNetResp, layout=c
    magic:      u32                             // +0x00 DRV_NET_MAGIC
    status:     i32                             // +0x04 err.OK or negative error
    mac:        u8[6]                           // +0x08 6-byte hardware MAC
    link_up:    u16                             // +0x0E 1 if link active
    frame_len:  u32                             // +0x10 inline RX frame bytes (for RX_POLL) or TX bytes sent
    reserved:   u32                             // +0x14 driver handover generation / epoch
    seq:        u64                             // +0x18 echoed sequence number
end
assert DrvNetResp.SIZE == 32

// ---- Microdriver Handover Payload (32 bytes following HandoverBlobHeader) ----
struct DriverHandoverPayload, layout=c
    epoch:           u64                        // +0x00 handover epoch
    requests_served: u64                        // +0x08 total completed requests across generations
    aux0:            u64                        // +0x10 driver-specific state 0
    aux1:            u64                        // +0x18 driver-specific state 1
end
assert DriverHandoverPayload.SIZE == 32
DRV_HANDOVER_BLOB_BYTES = handover.HandoverBlobHeader.SIZE + DriverHandoverPayload.SIZE
assert DRV_HANDOVER_BLOB_BYTES == 80

// ---- Modern VirtIO 1.x Discovered PCI Capabilities ----
struct VirtioPciCaps, layout=c
    common_va:   u64                            // +0x00 VIRTIO_PCI_CAP_COMMON_CFG VA
    notify_va:   u64                            // +0x08 VIRTIO_PCI_CAP_NOTIFY_CFG VA
    isr_va:      u64                            // +0x10 VIRTIO_PCI_CAP_ISR_CFG VA
    devcfg_va:   u64                            // +0x18 VIRTIO_PCI_CAP_DEVICE_CFG VA
    notify_mult: u32                            // +0x20 notify_off_multiplier
    pad_24:      u32                            // +0x24
    bar_va:      u64[6]                         // +0x28 mapped VA per BAR (0 if unmapped)
    bar_vmo:     u64[6]                         // +0x58 MMIO VmObj handle per BAR
    bar_size:    u64[6]                         // +0x88 mapped byte size per BAR
end
assert VirtioPciCaps.SIZE == 184

// ---- Split Virtqueue State (1-page pinned DmaBuf) ----
struct VirtioQueue, layout=c
    vmo_h:      u64                             // +0x00 backing VmObj handle
    dma_h:      u64                             // +0x08 pinned DmaBuf handle
    va:         u64                             // +0x10 ring user VA
    iova:       u64                             // +0x18 ring page-0 IOVA
    queue_idx:  u16                             // +0x20 VirtIO queue index
    notify_off: u16                             // +0x22 hardware queue_notify_off
    size:       u16                             // +0x24 negotiated queue size (<= 64)
    avail_idx:  u16                             // +0x26 driver avail.idx
    last_used:  u16                             // +0x28 last observed device used.idx
    pad_2a:     u16                             // +0x2A
    pad_2c:     u32                             // +0x2C
end
assert VirtioQueue.SIZE == 48

// ============================================================================
// Machine-Checked Contracts (--no-simd, dual-arch, pin-safe)
// ============================================================================

contract mmio_barrier
    inputs    none
    outputs   none
    clobbers  flags
    stack_max 0
    stack_net 0
end

contract pci_cfg_read32
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 32
    stack_net 0
end

contract pci_cfg_write32
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 32
    stack_net 0
end

contract pci_claim_raw
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 32
    stack_net 0
end

contract pci_irq_ack
    inputs    abi.arg0
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 32
    stack_net 0
end

contract pci_map_bar
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract pci_map_bar_range
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract dmabuf_page_iova
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 32
    stack_net 0
end

contract dmabuf_get_sg
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 32
    stack_net 0
end

contract dmabuf_alloc
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 192
    stack_net 0
end

contract dmabuf_sync
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 32
    stack_net 0
end

contract virtio_discover_caps
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 320
    stack_net 0
end

contract virtio_reset_and_init
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract virtio_setup_queue
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 320
    stack_net 0
end

contract virtio_driver_ok
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.t0, flags
    stack_max 32
    stack_net 0
end

contract virtio_quiesce
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.t0, abi.t1, flags
    stack_max 32
    stack_net 0
end

contract virtio_desc_set
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   none
    clobbers  abi.t0, flags
    stack_max 0
    stack_net 0
end

contract virtio_kick
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract virtio_ack_isr
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 64
    stack_net 0
end

contract virtio_wait_used
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

contract port_bind_sig
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 32
    stack_net 0
end

contract chan_send_msg
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 96
    stack_net 0
end

contract chan_recv_msg
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 96
    stack_net 0
end

contract handover_seal_blob
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

contract handover_read_blob
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

// ============================================================================
// Portable Dual-Arch Implementation (region text)
// ============================================================================

region text, align=16

    // mmio_barrier() — full memory & device ordering barrier (mfence / dsb sy)
    align 4
    mmio_barrier:
        do
            if_arch x86
                mfence
            elseif_arch aarch64
                dsb sy
            end
            ret
        end

    // pci_cfg_read32(arg0=dev_h, arg1=off) -> (ret0=val, ret1=err)
    // Reads 32-bit PCIe config register (4-byte aligned, off < 4096).
    align 4
    pci_cfg_read32:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            t0 := a1
            t0 &= 3
            if t0 ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            movi @t0, 4096
            if a1 >=u t0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            frame save abi.lr, align 16
                a3 := a1
                a1 := a0
                a0 = sc.SYS_DEV_CONTROL
                a2 = devt.DEV_OP_PCI_CFG_READ
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // pci_cfg_write32(arg0=dev_h, arg1=off, arg2=val) -> ret0=err
    align 4
    pci_cfg_write32:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                t0 := a2
                t0 <<= 32
                movi @t1, 0xffffffff
                a1 &= t1
                a3 := a1
                a3 |= t0
                a1 := a0
                a0 = sc.SYS_DEV_CONTROL
                a2 = devt.DEV_OP_PCI_CFG_WRITE
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                r0 := r1
            end
            ret
        end

    // pci_claim_raw(arg0=dev_h) -> ret0=err
    align 4
    pci_claim_raw:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1
            frame save abi.lr, align 16
                a1 := a0
                a0 = sc.SYS_DEV_CONTROL
                a2 = devt.DEV_OP_PCI_CLAIM_RAW
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                r0 := r1
            end
            ret
        end

    // pci_irq_ack(arg0=dev_h) -> (ret0=cnt, ret1=err)
    align 4
    pci_irq_ack:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            frame save abi.lr, align 16
                a1 := a0
                a0 = sc.SYS_DEV_CONTROL
                a2 = devt.DEV_OP_PCI_IRQ_ACK
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // pci_map_bar(arg0=dev_h, arg1=bar_idx, arg2=flags, arg3=out_vmo_p, arg4=out_size_p) -> (ret0=va, ret1=err)
    align 4
    pci_map_bar:
        do
            let dev_s @ abi.s0, bidx_s @ abi.s1, flg_s @ abi.s2, msz_s @ abi.s3, vmo_s @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ovmo_p: u64, osz_p: u64), align 16
                dev_s := a0
                bidx_s := a1
                flg_s := a2
                mem64[stack + frame.ovmo_p] = a3
                mem64[stack + frame.osz_p] = a4

                // 1. Query BAR size via DEV_OP_PCI_BAR_INFO(bar_idx, 0)
                a0 = sc.SYS_DEV_CONTROL
                a1 := dev_s
                a2 = devt.DEV_OP_PCI_BAR_INFO
                a3 := bidx_s
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                if r0 == 0 then
                    r0 = 0
                    r1 = err.ERR_NOT_FOUND
                    goto .done
                end

                // Round up to PAGE_SIZE to match kernel VMO_KIND_MMIO backing size
                msz_s := r0
                movi @t0, typ.PAGE_OFFSET_MASK
                msz_s += t0
                movi @t0, typ.PAGE_MASK
                msz_s &= t0

                // 2. Mint VMO_KIND_MMIO handle via DEV_OP_PCI_MAP_BAR(bar_idx, flags)
                a0 = sc.SYS_DEV_CONTROL
                a1 := dev_s
                a2 = devt.DEV_OP_PCI_MAP_BAR
                a3 := bidx_s
                a4 := flg_s
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                vmo_s := r0

                // 3. Map RW non-exec into self VmSpace
                movi @a0, H_DRV_SELF_SPACE
                a1 = 0
                a2 := vmo_s
                a3 = 0
                a4 := msz_s
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    msz_s := r1
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := vmo_s
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    r0 = 0
                    r1 := msz_s
                    goto .done
                end

                t0 = mem64[stack + frame.ovmo_p]
                if t0 ~= 0 then
                    mem64[t0] = vmo_s
                end
                t0 = mem64[stack + frame.osz_p]
                if t0 ~= 0 then
                    mem64[t0] = msz_s
                end
                r1 = err.OK
            .done:
            end
            ret
        end

    // pci_map_bar_range(arg0=dev_h, arg1=bar_idx, arg2=flags, arg3=off, arg4=len, arg5=out_vmo_p) -> (ret0=va, ret1=err)
    // Maps a page-aligned [off, off+len) window of a PCI MMIO BAR (UC when flags=0, WC when flags=1).
    align 4
    pci_map_bar_range:
        do
            let dev_s @ abi.s0, bidx_s @ abi.s1, flg_s @ abi.s2, off_s @ abi.s3, len_s @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            if a1 >=u 6 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if a2 >u 1 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if a4 == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            t0 := a3
            t0 |= a4
            t0 &= typ.PAGE_OFFSET_MASK
            if t0 ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ovmo_p: u64, vmo_h: u64), align 16
                dev_s := a0
                bidx_s := a1
                flg_s := a2
                off_s := a3
                len_s := a4
                mem64[stack + frame.ovmo_p] = a5

                // 1. Mint ranged VMO_KIND_MMIO handle via DEV_OP_PCI_MAP_BAR_RANGE
                a3 := flg_s
                a3 <<= 8
                a3 |= bidx_s
                a0 = sc.SYS_DEV_CONTROL
                a1 := dev_s
                a2 = devt.DEV_OP_PCI_MAP_BAR_RANGE
                a4 := off_s
                a5 := len_s
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                mem64[stack + frame.vmo_h] = r0

                // 2. Map RW non-exec into self VmSpace
                a2 = mem64[stack + frame.vmo_h]
                movi @a0, H_DRV_SELF_SPACE
                a1 = 0
                a3 = 0
                a4 := len_s
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    flg_s := r1
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 = mem64[stack + frame.vmo_h]
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    r0 = 0
                    r1 := flg_s
                    goto .done
                end

                t0 = mem64[stack + frame.ovmo_p]
                if t0 ~= 0 then
                    a1 = mem64[stack + frame.vmo_h]
                    mem64[t0] = a1
                end
                r1 = err.OK
            .done:
            end
            ret
        end

    // dmabuf_page_iova(arg0=dev_h, arg1=dma_h, arg2=page_idx) -> (ret0=iova, ret1=err)
    align 4
    dmabuf_page_iova:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            frame save abi.lr, align 16
                a4 := a2
                a3 := a1
                a1 := a0
                a0 = sc.SYS_DEV_CONTROL
                a2 = devt.DEV_OP_DMABUF_IOVA
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // dmabuf_get_sg(arg0=dev_h, arg1=dma_h, arg2=out_entries_va, arg3=max_entries) -> (ret0=entry_count, ret1=err)
    // Populates DmaSgEntry[entry_count] (16B each: { iova: u64, len: u64 }) with coalesced DMA runs.
    align 4
    dmabuf_get_sg:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            frame save abi.lr, align 16
                a5 := a3
                a4 := a2
                a3 := a1
                a1 := a0
                a0 = sc.SYS_DEV_CONTROL
                a2 = devt.DEV_OP_DMABUF_GET_SG
                invoke usys.u_syscall5
            end
            ret
        end

    // dmabuf_alloc(arg0=dev_h, arg1=byte_len, arg2=dir, arg3=out_vmo_p, arg4=out_dma_p, arg5=out_iova_p) -> (ret0=va, ret1=err)
    align 4
    dmabuf_alloc:
        do
            let dev_s @ abi.s0, msz_s @ abi.s1, dir_s @ abi.s2, vmo_s @ abi.s3, va_s @ abi.s4, dma_s @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            if a1 == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(ovmo_p: u64, odma_p: u64, oiova_p: u64, err_s: u64), align 16
                dev_s := a0
                msz_s := a1
                dir_s := a2
                mem64[stack + frame.ovmo_p] = a3
                mem64[stack + frame.odma_p] = a4
                mem64[stack + frame.oiova_p] = a5
                vmo_s = 0
                va_s = 0
                dma_s = 0

                // Page-round size with overflow check
                movi @t0, typ.PAGE_OFFSET_MASK
                msz_s += t0
                movi @t0, typ.PAGE_SIZE
                if msz_s <u t0 then
                    r0 = 0
                    r1 = err.ERR_RANGE
                    goto .done
                end
                movi @t0, typ.PAGE_MASK
                msz_s &= t0

                // 1. Allocate anonymous VmObj
                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_DRV_SELF_JOB
                a2 := msz_s
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                vmo_s := r0

                // 2. Map RW non-exec
                movi @a0, H_DRV_SELF_SPACE
                a1 = 0
                a2 := vmo_s
                a3 = 0
                a4 := msz_s
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    mem64[stack + frame.err_s] = r1
                    goto .unwind
                end
                va_s := r0

                // Zero memory before DMA pin
                a0 := va_s
                a1 := msz_s
                invoke mem.zero

                // 3. Pin as DmaBuf bound to dev_h
                a0 = sc.SYS_DMABUF_CREATE
                a1 := vmo_s
                a2 = 0
                a3 := msz_s
                a4 := dir_s
                a5 := dev_s
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.err_s] = r1
                    goto .unwind
                end
                dma_s := r0

                // 4. Query page 0 IOVA
                a0 := dev_s
                a1 := dma_s
                a2 = 0
                invoke dmabuf_page_iova
                if r1 ~= err.OK then
                    mem64[stack + frame.err_s] = r1
                    goto .unwind
                end

                t0 = mem64[stack + frame.ovmo_p]
                if t0 ~= 0 then
                    mem64[t0] = vmo_s
                end
                t0 = mem64[stack + frame.odma_p]
                if t0 ~= 0 then
                    mem64[t0] = dma_s
                end
                t0 = mem64[stack + frame.oiova_p]
                if t0 ~= 0 then
                    mem64[t0] = r0
                end
                r0 := va_s
                r1 = err.OK
                goto .done

            .unwind:
                if dma_s ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := dma_s
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                if va_s ~= 0 then
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, H_DRV_SELF_SPACE
                    a2 := va_s
                    a3 := msz_s
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                if vmo_s ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := vmo_s
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                r0 = 0
                r1 = mem64[stack + frame.err_s]
            .done:
            end
            ret
        end

    // dmabuf_sync(arg0=dma_h, arg1=off, arg2=len, arg3=dir) -> ret0=err
    align 4
    dmabuf_sync:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1
            frame save abi.lr, align 16
                a4 := a3
                a3 := a2
                a2 := a1
                a1 := a0
                a0 = sc.SYS_DMABUF_SYNC
                a5 = 0
                invoke usys.u_syscall5
                r0 := r1
            end
            ret
        end

    // virtio_discover_caps(arg0=dev_h, arg1=caps_ptr) -> ret0=err
    // Walks PCI capability list (bounded 48 hops, cycle-guarded via 64-bit visited bitmask)
    // and maps each unique VirtIO BAR once.
    align 4
    virtio_discover_caps:
        do
            let dev_s @ abi.s0, caps_s @ abi.s1, cap_off @ abi.s2, hops @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(ctype: u64, bar_i: u64, cap_o: u64, next_c: u64, tmp_vmo: u64, tmp_sz: u64, vis: u8[64]), align 16
                dev_s := a0
                caps_s := a1

                a0 := caps_s
                a1 = VirtioPciCaps.SIZE
                invoke mem.zero
                addr_stack @a0, frame.vis
                a1 = 64
                invoke mem.zero

                // Verify PCI Status bit 4 (Capabilities List = reg 0x04 bit 20)
                a0 := dev_s
                a1 = 0x04
                invoke pci_cfg_read32
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                r0 &= (1 << 20)
                if r0 == 0 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end

                // Read Capabilities Pointer at 0x34
                a0 := dev_s
                a1 = 0x34
                invoke pci_cfg_read32
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                cap_off := r0
                cap_off &= 0xfc
                hops = 0

                while cap_off >=u 0x40 do
                    if hops >=u 48 then
                        break
                    end
                    hops += 1

                    // Cycle guard: 64-byte visited table over aligned dword offsets (cap_off >> 2) in [0..63]
                    t0 := cap_off
                    t0 >>= 2
                    addr_stack @t1, frame.vis
                    a0 = mem8[t1 + t0]
                    if a0 ~= 0 then
                        break
                    end
                    a0 = 1
                    mem8[t1 + t0] = a0

                    a0 := dev_s
                    a1 := cap_off
                    invoke pci_cfg_read32
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end

                    // Extract next_cap before inspecting capability
                    t0 := r0
                    t0 >>= 8
                    t0 &= 0xfc
                    mem64[stack + frame.next_c] = t0

                    t0 := r0
                    t0 &= 0xff                          // cap_id
                    if t0 == 0x09 then
                        // VirtIO PCI vendor capability
                        t1 := r0
                        t1 >>= 24
                        t1 &= 0xff                      // cfg_type
                        mem64[stack + frame.ctype] = t1
                        if t1 >=u VIRTIO_PCI_CAP_COMMON_CFG then
                            if t1 <=u VIRTIO_PCI_CAP_DEVICE_CFG then
                                // Read bar at cap_off + 4
                                a0 := dev_s
                                a1 := cap_off
                                a1 += 4
                                invoke pci_cfg_read32
                                if r1 ~= err.OK then
                                    r0 := r1
                                    goto .done
                                end
                                r0 &= 0xff
                                if r0 <u 6 then
                                    mem64[stack + frame.bar_i] = r0

                                    // Read offset inside BAR at cap_off + 8
                                    a0 := dev_s
                                    a1 := cap_off
                                    a1 += 8
                                    invoke pci_cfg_read32
                                    if r1 ~= err.OK then
                                        r0 := r1
                                        goto .done
                                    end
                                    mem64[stack + frame.cap_o] = r0

                                    // Map BAR once if not yet mapped
                                    t1 = mem64[stack + frame.bar_i]
                                    t0 := caps_s
                                    t0 += VirtioPciCaps.bar_va
                                    a0 = mem64[t0 + t1 * 8]
                                    if a0 == 0 then
                                        a0 := dev_s
                                        a1 := t1
                                        a2 = 0
                                        addr_stack @a3, frame.tmp_vmo
                                        addr_stack @a4, frame.tmp_sz
                                        invoke pci_map_bar
                                        if r1 ~= err.OK then
                                            r0 := r1
                                            goto .done
                                        end
                                        t1 = mem64[stack + frame.bar_i]
                                        t0 := caps_s
                                        t0 += VirtioPciCaps.bar_va
                                        mem64[t0 + t1 * 8] = r0
                                        t0 := caps_s
                                        t0 += VirtioPciCaps.bar_vmo
                                        a2 = mem64[stack + frame.tmp_vmo]
                                        mem64[t0 + t1 * 8] = a2
                                        t0 := caps_s
                                        t0 += VirtioPciCaps.bar_size
                                        a2 = mem64[stack + frame.tmp_sz]
                                        mem64[t0 + t1 * 8] = a2
                                        t0 := caps_s
                                        t0 += VirtioPciCaps.bar_va
                                        a0 = mem64[t0 + t1 * 8]
                                    end

                                    // Bounds-check cap_o against mapped BAR size
                                    t1 = mem64[stack + frame.bar_i]
                                    t0 := caps_s
                                    t0 += VirtioPciCaps.bar_size
                                    t0 = mem64[t0 + t1 * 8]
                                    t1 = mem64[stack + frame.cap_o]
                                    if t1 <u t0 then
                                        a0 += t1        // capability MMIO VA
                                        t0 = mem64[stack + frame.ctype]
                                        match t0
                                        when VIRTIO_PCI_CAP_COMMON_CFG then
                                            mem64[caps_s + VirtioPciCaps.common_va] = a0
                                        when VIRTIO_PCI_CAP_NOTIFY_CFG then
                                            mem64[caps_s + VirtioPciCaps.notify_va] = a0
                                            a0 := dev_s
                                            a1 := cap_off
                                            a1 += 16
                                            invoke pci_cfg_read32
                                            if r1 == err.OK then
                                                mem32[caps_s + VirtioPciCaps.notify_mult] = r0:32
                                            end
                                        when VIRTIO_PCI_CAP_ISR_CFG then
                                            mem64[caps_s + VirtioPciCaps.isr_va] = a0
                                        when VIRTIO_PCI_CAP_DEVICE_CFG then
                                            mem64[caps_s + VirtioPciCaps.devcfg_va] = a0
                                        end
                                    end
                                end
                            end
                        end
                    end

                    cap_off = mem64[stack + frame.next_c]
                end

                t0 = mem64[caps_s + VirtioPciCaps.common_va]
                if t0 == 0 then
                    r0 = err.ERR_NOT_FOUND
                    goto .done
                end
                t0 = mem64[caps_s + VirtioPciCaps.notify_va]
                if t0 == 0 then
                    r0 = err.ERR_NOT_FOUND
                    goto .done
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    // virtio_reset_and_init(arg0=dev_h, arg1=caps_ptr, arg2=feat_lo_mask) -> ret0=err
    // Enables PCI MEM|BUS_MASTER (and clears INTX_DISABLE on aarch64), resets VirtIO status,
    // negotiates VIRTIO_F_VERSION_1 + feat_lo_mask, and verifies FEATURES_OK.
    align 4
    virtio_reset_and_init:
        do
            let dev_s @ abi.s0, cva @ abi.s1, feat_m @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                dev_s := a0
                cva = mem64[a1 + VirtioPciCaps.common_va]
                feat_m := a2

                // 1. Enable PCI MEM_SPACE | BUS_MASTER (and clear INTX_DISABLE on aarch64 GIC SPI)
                a0 := dev_s
                a1 = 0x04
                invoke pci_cfg_read32
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                a2 := r0
                a2 &= 0xffff
                a2 |= 0x06
                t0 = DRV_IS_ARM64
                if t0 ~= 0 then
                    movi @t1, 0xfffffbff
                    a2 &= t1
                end
                a0 := dev_s
                a1 = 0x04
                invoke pci_cfg_write32
                if r0 ~= err.OK then
                    goto .done
                end

                // 2. Reset VirtIO device_status (+0x14) = 0 and wait for readback == 0
                t0 = 0
                mem8[cva + 0x14] = t0
                invoke mmio_barrier
                movi @t1, 10000
                while t1 ~= 0 do
                    t0 = mem8[cva + 0x14]
                    if t0 == 0 then
                        break
                    end
                    t1 -= 1
                end

                // 3. ACKNOWLEDGE | DRIVER
                t0 = VIRTIO_ST_ACK | VIRTIO_ST_DRIVER
                mem8[cva + 0x14] = t0
                invoke mmio_barrier

                // 4. Negotiate VIRTIO_F_VERSION_1 (word 1, bit 0)
                t0 = 1
                mem32[cva + 0x00] = t0:32
                invoke mmio_barrier
                t0:32 = mem32[cva + 0x04]
                t0 &= 1
                if t0 == 0 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end
                t0 = 1
                mem32[cva + 0x08] = t0:32
                mem32[cva + 0x0c] = t0:32
                invoke mmio_barrier

                // 5. Negotiate word 0 features masked by feat_lo_mask
                t0 = 0
                mem32[cva + 0x00] = t0:32
                invoke mmio_barrier
                t0:32 = mem32[cva + 0x04]
                t0 &= feat_m
                t1 = 0
                mem32[cva + 0x08] = t1:32
                mem32[cva + 0x0c] = t0:32
                invoke mmio_barrier

                // 6. Set FEATURES_OK and verify bit stays latched
                t0 = VIRTIO_ST_ACK | VIRTIO_ST_DRIVER | VIRTIO_ST_FEATURES_OK
                mem8[cva + 0x14] = t0
                invoke mmio_barrier
                t0 = mem8[cva + 0x14]
                t0 &= VIRTIO_ST_FEATURES_OK
                if t0 == 0 then
                    r0 = err.ERR_IO
                    goto .done
                end

                // 7. On x86_64 MSI-X, set config_msix_vector (+0x10) = NO_VECTOR (0xFFFF)
                t0 = DRV_IS_ARM64
                if t0 == 0 then
                    movi @t1, 0xffff
                    mem16[cva + 0x10] = t1
                    invoke mmio_barrier
                end

                r0 = err.OK
            .done:
            end
            ret
        end

    // virtio_setup_queue(arg0=dev_h, arg1=caps_ptr, arg2=queue_idx, arg3=vq_ptr) -> ret0=err
    // Allocates (or reuses & zeroes on resume) a 1-page split virtqueue DmaBuf and enables the queue.
    align 4
    virtio_setup_queue:
        do
            let dev_s @ abi.s0, cva @ abi.s1, qidx_s @ abi.s2, vq_s @ abi.s3, qsz @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                dev_s := a0
                cva = mem64[a1 + VirtioPciCaps.common_va]
                qidx_s := a2
                vq_s := a3

                // 1. Select queue & check max size
                mem16[cva + 0x16] = qidx_s
                invoke mmio_barrier
                qsz = mem16[cva + 0x18]
                if qsz == 0 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end
                if qsz >u VIRTQ_SIZE then
                    qsz = VIRTQ_SIZE
                end
                mem16[cva + 0x18] = qsz
                invoke mmio_barrier

                // 2. Allocate 1-page DmaBuf if not already allocated (reuse cleanly on RESUME_LOCAL!)
                t0 = mem64[vq_s + VirtioQueue.va]
                if t0 == 0 then
                    a0 := dev_s
                    movi @a1, typ.PAGE_SIZE
                    a2 = devt.DMA_DIR_BIDIR
                    a3 := vq_s
                    a3 += VirtioQueue.vmo_h
                    a4 := vq_s
                    a4 += VirtioQueue.dma_h
                    a5 := vq_s
                    a5 += VirtioQueue.iova
                    invoke dmabuf_alloc
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    mem64[vq_s + VirtioQueue.va] = r0
                else
                    a0 := t0
                    movi @a1, typ.PAGE_SIZE
                    invoke mem.zero
                end

                // Sync zeroed ring to device before programming addresses
                a0 = mem64[vq_s + VirtioQueue.dma_h]
                a1 = 0
                movi @a2, typ.PAGE_SIZE
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke dmabuf_sync
                invoke mmio_barrier

                // 3. Program split 64-bit queue_desc (+0x20), queue_driver (+0x28), queue_device (+0x30)
                t0 = mem64[vq_s + VirtioQueue.iova]
                mem32[cva + 0x20] = t0:32
                t1 := t0
                t1 >>= 32
                mem32[cva + 0x24] = t1:32

                t0 = mem64[vq_s + VirtioQueue.iova]
                t0 += VIRTQ_AVAIL_OFF
                mem32[cva + 0x28] = t0:32
                t1 := t0
                t1 >>= 32
                mem32[cva + 0x2c] = t1:32

                t0 = mem64[vq_s + VirtioQueue.iova]
                t0 += VIRTQ_USED_OFF
                mem32[cva + 0x30] = t0:32
                t1 := t0
                t1 >>= 32
                mem32[cva + 0x34] = t1:32
                invoke mmio_barrier

                // 4. Read queue_notify_off (+0x1E), route MSI-X vector 0 on x86_64, enable queue (+0x1C) = 1
                t0 = mem16[cva + 0x1e]
                mem16[vq_s + VirtioQueue.notify_off] = t0
                t0 = DRV_IS_ARM64
                if t0 == 0 then
                    t1 = 0
                    mem16[cva + 0x1a] = t1
                    invoke mmio_barrier
                end
                t1 = 1
                mem16[cva + 0x1c] = t1
                invoke mmio_barrier

                mem16[vq_s + VirtioQueue.queue_idx] = qidx_s
                mem16[vq_s + VirtioQueue.size] = qsz
                t0 = 0
                mem16[vq_s + VirtioQueue.avail_idx] = t0
                mem16[vq_s + VirtioQueue.last_used] = t0
                r0 = err.OK
            .done:
            end
            ret
        end

    // virtio_driver_ok(arg0=caps_ptr) — asserts DRIVER_OK
    align 4
    virtio_driver_ok:
        do
            let a0 @ abi.arg0, t0 @ abi.t0
            frame save abi.lr, align 16
                t0 = mem64[a0 + VirtioPciCaps.common_va]
                if t0 ~= 0 then
                    a0 = VIRTIO_ST_ACK | VIRTIO_ST_DRIVER | VIRTIO_ST_FEATURES_OK | VIRTIO_ST_DRIVER_OK
                    mem8[t0 + 0x14] = a0
                    invoke mmio_barrier
                end
            end
            ret
        end

    // virtio_quiesce(arg0=caps_ptr) — writes STATUS = 0 and waits for readback == 0
    align 4
    virtio_quiesce:
        do
            let a0 @ abi.arg0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                t0 = mem64[a0 + VirtioPciCaps.common_va]
                if t0 ~= 0 then
                    t1 = 0
                    mem8[t0 + 0x14] = t1
                    invoke mmio_barrier
                    movi @t1, 10000
                    while t1 ~= 0 do
                        a0 = mem8[t0 + 0x14]
                        if a0 == 0 then
                            break
                        end
                        t1 -= 1
                    end
                end
            end
            ret
        end

    // virtio_desc_set(arg0=qva, arg1=idx, arg2=iova, arg3=len, arg4=flags, arg5=next)
    align 4
    virtio_desc_set:
        do
            let qva @ abi.arg0, idx @ abi.arg1, iova @ abi.arg2, len @ abi.arg3, flg @ abi.arg4, nxt @ abi.arg5
            let t0 @ abi.t0
            t0 := idx
            t0 <<= 4
            t0 += qva
            mem64[t0 + 0] = iova
            mem32[t0 + 8] = len:32
            mem16[t0 + 12] = flg
            mem16[t0 + 14] = nxt
            ret
        end

    // virtio_kick(arg0=caps_ptr, arg1=vq_ptr, arg2=head_desc)
    // Publishes head_desc to avail ring, syncs DmaBuf FOR_DEV, updates avail.idx, and kicks notify reg.
    align 4
    virtio_kick:
        do
            let caps_s @ abi.s0, vq_s @ abi.s1, qva @ abi.s2, nidx @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                caps_s := a0
                vq_s := a1
                qva = mem64[vq_s + VirtioQueue.va]

                // slot = avail_idx % size (size is power of 2 <= 64, use modulo loop-free via mask when pow2, or rem)
                t0 = mem16[vq_s + VirtioQueue.avail_idx]
                t1 = mem16[vq_s + VirtioQueue.size]
                t1 -= 1
                nidx := t0
                nidx &= t1
                nidx <<= 1
                nidx += VIRTQ_AVAIL_RING_OFF
                mem16[qva + nidx] = a2

                // Sync descriptors + avail ring entry to PoC before advancing avail.idx
                nidx := t0
                nidx += 1
                a0 = mem64[vq_s + VirtioQueue.dma_h]
                a1 = 0
                movi @a2, VIRTQ_USED_OFF
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke dmabuf_sync
                invoke mmio_barrier

                // Publish avail.idx & sync avail header cache line
                mem16[vq_s + VirtioQueue.avail_idx] = nidx
                mem16[qva + VIRTQ_AVAIL_IDX_OFF] = nidx
                a0 = mem64[vq_s + VirtioQueue.dma_h]
                a1 = VIRTQ_AVAIL_OFF
                a2 = 64
                a3 = devt.DMA_SYNC_FOR_DEV
                invoke dmabuf_sync
                invoke mmio_barrier

                // Kick notify MMIO register: notify_va + notify_off * notify_mult
                t0 = mem16[vq_s + VirtioQueue.notify_off]
                t1:32 = mem32[caps_s + VirtioPciCaps.notify_mult]
                t0 *= t1
                t1 = mem64[caps_s + VirtioPciCaps.notify_va]
                t1 += t0
                t0 = mem16[vq_s + VirtioQueue.queue_idx]
                mem16[t1] = t0
                invoke mmio_barrier
            end
            ret
        end

    // virtio_ack_isr(arg0=dev_h, arg1=caps_ptr) — clears VirtIO ISR register & acks kernel IRQ mask
    align 4
    virtio_ack_isr:
        do
            let dev_s @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0
            frame save abi.lr, abi.s0, align 16
                dev_s := a0
                t0 = mem64[a1 + VirtioPciCaps.isr_va]
                if t0 ~= 0 then
                    a0 = mem8[t0]
                    invoke mmio_barrier
                end
                a0 := dev_s
                invoke pci_irq_ack
            end
            ret
        end

    // virtio_wait_used(arg0=dev_h, arg1=port_h, arg2=caps_ptr, arg3=vq_ptr) -> ret0=err
    // Waits on PCI IRQ via Port + pci_irq_ack (0% idle CPU!), with immediate check if already completed.
    align 4
    virtio_wait_used:
        do
            let dev_s @ abi.s0, pt_s @ abi.s1, caps_s @ abi.s2, vq_s @ abi.s3, tries @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ev: u8[64]), align 16
                dev_s := a0
                pt_s := a1
                caps_s := a2
                vq_s := a3
                tries = 0

                while tries <u 400 do
                    // Sync used ring header FOR_CPU & check used.idx != last_used
                    a0 = mem64[vq_s + VirtioQueue.dma_h]
                    a1 = VIRTQ_USED_OFF
                    a2 = 512
                    a3 = devt.DMA_SYNC_FOR_CPU
                    invoke dmabuf_sync
                    invoke mmio_barrier

                    t0 = mem64[vq_s + VirtioQueue.va]
                    t0 = mem16[t0 + VIRTQ_USED_IDX_OFF]
                    t1 = mem16[vq_s + VirtioQueue.last_used]
                    if t0 ~= t1 then
                        mem16[vq_s + VirtioQueue.last_used] = t0
                        a0 := dev_s
                        a1 := caps_s
                        invoke virtio_ack_isr
                        r0 = err.OK
                        goto .done
                    end

                    // Park on Port until PCI IRQ arrives (5 ms bounded wakeup deadline)
                    a0 = sc.SYS_CLOCK_MONOTONIC
                    a1 = 0
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    movi @t0, 5000000
                    a4 := r0
                    a4 += t0
                    a0 = sc.SYS_PORT_WAIT
                    a1 := pt_s
                    addr_stack @a2, frame.ev
                    a3 = 1
                    a5 = 0
                    invoke usys.u_syscall5

                    // Clear device ISR & unmask level-triggered IRQ if woken
                    a0 := dev_s
                    a1 := caps_s
                    invoke virtio_ack_isr
                    tries += 1
                end

                r0 = err.ERR_TIMED_OUT
            .done:
            end
            ret
        end

    // port_bind_sig(arg0=port_h, arg1=target_h, arg2=signals, arg3=user_key, arg4=flags) -> ret0=err
    align 4
    port_bind_sig:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1
            frame save abi.lr, align 16
                a5 := a4
                a4 := a3
                a3 := a2
                a2 := a1
                a1 := a0
                a0 = sc.SYS_PORT_BIND
                invoke usys.u_syscall5
                r0 := r1
            end
            ret
        end

    // chan_send_msg(arg0=chan_h, arg1=buf_ptr, arg2=buf_len, arg3=grants_ptr, arg4=grants_len) -> ret0=err
    align 4
    chan_send_msg:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, locals(desc: u8[32]), align 16
                addr_stack @t0, frame.desc
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = a1
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = a3
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = a2:32
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = a4:32
                a1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = a1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = a1:32

                a1 := a0
                a0 = sc.SYS_CHAN_SEND
                a2 := t0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                r0 := r1
            end
            ret
        end

    // chan_recv_msg(arg0=chan_h, arg1=buf_ptr, arg2=buf_cap, arg3=h_ptr, arg4=h_cap) -> (ret0=bytes|(hcnt<<32), ret1=err)
    align 4
    chan_recv_msg:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0
            frame save abi.lr, locals(desc: u8[32]), align 16
                addr_stack @t0, frame.desc
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = a1
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = a3
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = a2:32
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = a4:32
                a1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = a1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = a1:32

                a1 := a0
                a0 = sc.SYS_CHAN_RECV
                a2 := t0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // handover_seal_blob(arg0=svc_kind, arg1=epoch, arg2=req_served, arg3=aux0, arg4=aux1) -> (ret0=vmo_h, ret1=err)
    // Allocates a 1-page VmObj, writes HandoverBlobHeader + DriverHandoverPayload, computes Castagnoli CRC32C,
    // unmaps, and seals strictly read-only (VMO_SEAL_FLAG_READ_ONLY).
    align 4
    handover_seal_blob:
        do
            let kind_s @ abi.s0, ep_s @ abi.s1, req_s @ abi.s2, vmo_s @ abi.s3, va_s @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(aux0_s: u64, aux1_s: u64, err_s: u64), align 16
                kind_s := a0
                ep_s := a1
                req_s := a2
                mem64[stack + frame.aux0_s] = a3
                mem64[stack + frame.aux1_s] = a4
                vmo_s = 0
                va_s = 0

                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_DRV_SELF_JOB
                movi @a2, typ.PAGE_SIZE
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                vmo_s := r0

                movi @a0, H_DRV_SELF_SPACE
                a1 = 0
                a2 := vmo_s
                a3 = 0
                movi @a4, typ.PAGE_SIZE
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    mem64[stack + frame.err_s] = r1
                    goto .fail
                end
                va_s := r0

                a0 := va_s
                movi @a1, typ.PAGE_SIZE
                invoke mem.zero

                // Fill HandoverBlobHeader (48 B)
                movi @t0, handover.HANDOVER_BLOB_MAGIC
                mem32[va_s + handover.HandoverBlobHeader.magic] = t0:32
                mem16[va_s + handover.HandoverBlobHeader.service_kind] = kind_s
                t0 = handover.HANDOVER_VER_MAJOR
                mem16[va_s + handover.HandoverBlobHeader.ver_major] = t0
                t0 = handover.HANDOVER_VER_MINOR
                mem16[va_s + handover.HandoverBlobHeader.ver_minor] = t0
                mem64[va_s + handover.HandoverBlobHeader.epoch] = ep_s
                t0 = DriverHandoverPayload.SIZE
                mem64[va_s + handover.HandoverBlobHeader.payload_bytes] = t0
                t0 = 1
                mem32[va_s + handover.HandoverBlobHeader.entry_count] = t0:32

                // Fill DriverHandoverPayload (32 B at +48)
                t0 := va_s
                t0 += handover.HandoverBlobHeader.SIZE
                mem64[t0 + DriverHandoverPayload.epoch] = ep_s
                mem64[t0 + DriverHandoverPayload.requests_served] = req_s
                a0 = mem64[stack + frame.aux0_s]
                mem64[t0 + DriverHandoverPayload.aux0] = a0
                a0 = mem64[stack + frame.aux1_s]
                mem64[t0 + DriverHandoverPayload.aux1] = a0

                // Compute & store Castagnoli CRC32C over full 80-byte blob
                a0 := va_s
                a1 = DRV_HANDOVER_BLOB_BYTES
                invoke handover.compute_blob_crc32c
                mem32[va_s + handover.HandoverBlobHeader.crc32c] = r0:32

                // Unmap before sealing read-only
                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_DRV_SELF_SPACE
                a2 := va_s
                movi @a3, typ.PAGE_SIZE
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                va_s = 0

                a0 = sc.SYS_VMOBJ_SEAL_EXEC
                a1 := vmo_s
                a2 = mm.VMO_SEAL_FLAG_READ_ONLY
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.err_s] = r1
                    goto .fail
                end

                r0 := vmo_s
                r1 = err.OK
                goto .done

            .fail:
                if va_s ~= 0 then
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, H_DRV_SELF_SPACE
                    a2 := va_s
                    movi @a3, typ.PAGE_SIZE
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                if vmo_s ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := vmo_s
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                r0 = 0
                r1 = mem64[stack + frame.err_s]
            .done:
            end
            ret
        end

    // handover_read_blob(arg0=vmo_h, arg1=expected_kind, arg2=out_payload_ptr) -> ret0=err
    // Maps sealed RO HandoverBlob VmObj, verifies header + Castagnoli CRC32C, copies 32B payload, and unmaps.
    align 4
    handover_read_blob:
        do
            let kind_s @ abi.s0, out_s @ abi.s1, va_s @ abi.s2, res_s @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                kind_s := a1
                out_s := a2
                res_s = err.ERR_INVAL

                movi @a1, 0
                a2 := a0
                movi @a0, H_DRV_SELF_SPACE
                a3 = 0
                movi @a4, typ.PAGE_SIZE
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                va_s := r0

                t0:32 = mem32[va_s + handover.HandoverBlobHeader.magic]
                movi @t1, handover.HANDOVER_BLOB_MAGIC
                if t0:32 ~= t1:32 then
                    goto .unmap
                end
                t0 = mem16[va_s + handover.HandoverBlobHeader.ver_major]
                if t0 ~= handover.HANDOVER_VER_MAJOR then
                    res_s = err.ERR_UNSUPPORTED
                    goto .unmap
                end
                t0 = mem16[va_s + handover.HandoverBlobHeader.service_kind]
                if t0 ~= kind_s then
                    goto .unmap
                end
                t0:32 = mem32[va_s + handover.HandoverBlobHeader._pad]
                if t0:32 ~= 0 then
                    goto .unmap
                end
                t0 = mem64[va_s + handover.HandoverBlobHeader.reserved]
                if t0 ~= 0 then
                    goto .unmap
                end
                t0 = mem64[va_s + handover.HandoverBlobHeader.payload_bytes]
                if t0 ~= DriverHandoverPayload.SIZE then
                    res_s = err.ERR_RANGE
                    goto .unmap
                end

                // Verify Castagnoli CRC32C
                a0 := va_s
                a1 = DRV_HANDOVER_BLOB_BYTES
                invoke handover.compute_blob_crc32c
                t0:32 = mem32[va_s + handover.HandoverBlobHeader.crc32c]
                if r0:32 ~= t0:32 then
                    res_s = err.ERR_INVAL
                    goto .unmap
                end

                // Copy verified DriverHandoverPayload
                if out_s ~= 0 then
                    a0 := out_s
                    a1 := va_s
                    a1 += handover.HandoverBlobHeader.SIZE
                    a2 = DriverHandoverPayload.SIZE
                    invoke mem.copy
                end
                res_s = err.OK

            .unmap:
                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_DRV_SELF_SPACE
                a2 := va_s
                movi @a3, typ.PAGE_SIZE
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                r0 := res_s
            .done:
            end
            ret
        end
end
