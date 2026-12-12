// src/l3_core/iommu.asm — L3 CORE: Hardware IOMMU DMA Translation & Per-Device IOVA Isolation
// Backends: Intel VT-d (x86_64, DMAR DRHD) and ARM SMMUv3 (aarch64, FDT/IORT).
// Provides strict non-identity IOVA spaces (0x1000_0000+) for DEV_KIND_PCI_RAW microdrivers while
// keeping kernel-managed PCIe devices on hardware passthrough/bypass until claimed.

import "std/mem.asm" as mem
import "std/atomic.asm" as atom
import "std/ds/freelist.asm" as fl
import "l0/errors.asm" as err
import "l0/types.asm" as typ
import "l0/lock_types.asm" as lt
import "l0/platform_types.asm" as pt
import "l1/mmio.asm" as mmio
import "l1/lock.asm" as lck
import "l1/serial.asm" as serial
import "l1/boot_tui.asm" as btui
import "l2/pmm.asm" as pmm
import "l2/vmm.asm" as vmm

// ---- Public IOMMU Constants ----
IOMMU_NONE          = 0
IOMMU_KIND_VTD      = 1
IOMMU_KIND_SMMUV3   = 2

IOMMU_MAX_DOMAINS   = 64                    // domain IDs 1..64 (0 reserved/invalid)
IOMMU_MAX_EXTENTS   = 64                    // 64 coalescing extents per domain (64 * 16 B = 1 KiB/domain)
IOMMU_IOVA_BASE     = 0x10000000            // 256 MiB: deliberately non-identity IOVA start
IOMMU_IOVA_MAX      = 0x7000000000          // 448 GiB (< 512 GiB: fits both 39-bit 3-level & 48-bit 4-level!)

IOMMU_PROT_READ     = 1 << 0
IOMMU_PROT_WRITE    = 1 << 1
IOMMU_PROT_RW       = 3

IOMMU_ADDR_MASK     = 0x0000fffffffff000
IOMMU_SPIN_LIMIT    = 2000000

// ---- Intel VT-d Register Offsets & Bits (x86_64) ----
VTD_VER_REG         = 0x00
VTD_CAP_REG         = 0x08
VTD_ECAP_REG        = 0x10
VTD_GCMD_REG        = 0x18
VTD_GSTS_REG        = 0x1C
VTD_RTADDR_REG      = 0x20
VTD_CCMD_REG        = 0x28
VTD_FSTS_REG        = 0x34

VTD_GCMD_TE         = 0x80000000            // Translation Enable (bit 31)
VTD_GCMD_SRTP       = 0x40000000            // Set Root Table Pointer (bit 30)
VTD_GCMD_WBF        = 0x08000000            // Write Buffer Flush (bit 27)
VTD_GSTS_PERSIST    = 0x86800000            // TES | QIES | IRES | CFIS (mask out one-shot bits!)
VTD_CCMD_GLOBAL     = 0xA000000000000000    // ICC(63) | CIRG=01 Global(61)
VTD_IOTLB_GLOBAL    = 0x9003000000000000    // IVT(63) | IIRG=01 Global(60) | DR(49) | DW(48)
VTD_IOTLB_DOMAIN    = 0xA003000000000000    // IVT(63) | IIRG=10 Domain(61) | DR(49) | DW(48)

// ---- ARM SMMUv3 Register Offsets & Bits (aarch64) ----
SMMU_MMIO_SIZE      = 0x20000
SMMU_IDR0           = 0x00
SMMU_IDR1           = 0x04
SMMU_IDR5           = 0x14
SMMU_CR0            = 0x20
SMMU_CR0ACK         = 0x24
SMMU_CR1            = 0x28
SMMU_CR2            = 0x2C
SMMU_GERROR         = 0x60
SMMU_GERRORN        = 0x64
SMMU_STRTAB_BASE    = 0x80
SMMU_STRTAB_CFG     = 0x88
SMMU_CMDQ_BASE      = 0x90
SMMU_CMDQ_PROD      = 0x98
SMMU_CMDQ_CONS      = 0x9C
SMMU_EVENTQ_BASE    = 0xA0
SMMU_EVENTQ_PROD    = 0xA8
SMMU_EVENTQ_CONS    = 0xAC

SMMU_CR0_SMMUEN     = 1 << 0
SMMU_CR0_EVENTQEN   = 1 << 2
SMMU_CR0_CMDQEN     = 1 << 3
SMMU_CR1_DEFAULT    = 0x0D75                // WB/IS for tables and queues
SMMU_CR2_DEFAULT    = 0x06                  // PTM=1 | RECINVSID=1
SMMU_BASE_RA        = 0x4000000000000000    // bit 62: Read-Allocate
SMMU_STE_BYPASS_DW0 = 0x09                  // V=1 | Config=0b100 (Bypass)
SMMU_STE_S1_DW1     = 0x000000D6            // S1CSH=3 | S1COR=1 | S1CIR=1 | S1DSS=2 (S1STALLD=0 per IDR0.STALL_MODEL=0b01; CD.S=0 terminates!)
SMMU_CD_DW0_BASE    = 0x00006208C0003510    // A(46)|R(45)|AA64(41)|AFFD(35)|V(31)|EPD1(30)|SH0=3|OR0=1|IR0=1|T0SZ=16
SMMU_PTE_BASE       = 0x0060000000000F03    // UXN(54)|PXN(53)|nG(11)|AF(10)|SH_IS(9:8)|PAGE(1:0)
SMMU_PTE_AP_RO      = 0x80                  // AP[2:1]=10 (EL1 Read-Only)

SMMU_CMD_CFGI_STE   = 0x03
SMMU_CMD_CFGI_ALL   = 0x04
SMMU_CMD_CFGI_CD    = 0x05
SMMU_CMD_TLBI_ALL   = 0x10
SMMU_CMD_TLBI_ASID  = 0x11
SMMU_CMD_TLBI_VA    = 0x12
SMMU_CMD_SYNC       = 0x46

// ---- Per-Domain Isolation Descriptor (72 bytes) ----
struct IommuDomain, layout=c
    in_use:        u32                      // +0x00 1 if allocated
    domain_id:     u32                      // +0x04 hardware DID / ASID (1..64)
    bdf:           u32                      // +0x08 attached PCIe BDF (bus<<8)|(dev<<3)|func
    pending_count: u32                      // +0x0C count of coalesced pending-free IOVA extents
    root_pt_pa:    u64                      // +0x10 4 KiB physical root PT (VT-d SLPT / SMMUv3 S1 L0)
    mapped_pages:  u64                      // +0x18 count of mapped 4 KiB pages
    pt_pages:      u64                      // +0x20 count of allocated PT pages (including root)
    iova_fl:       u8[fl.FreeList.SIZE]     // +0x28 per-domain coalescing IOVA FreeList (32 B)
end
assert IommuDomain.SIZE == 72
assert IommuDomain.pending_count == 12
assert IommuDomain.iova_fl == 40

region rodata
    str_vtd_ok:     byte "[IOMMU] Intel VT-d active base=", 0
    str_vtd_cap:    byte " cap=", 0
    str_vtd_ecap:   byte " ecap=", 0
    str_vtd_aw:     byte " aw=", 0
    str_smmu_ok:    byte "[IOMMU] ARM SMMUv3 active base=", 0
    str_smmu_idr0:  byte " idr0=", 0
    str_smmu_idr1:  byte " idr1=", 0
    str_smmu_idr5:  byte " idr5=", 0
    str_nl:         byte "\n", 0
end

region bss, nobits, align=64
    iommu_lock:         reserve u8[lt.SpinLock.SIZE]
    iommu_kind:         reserve u32
    iommu_active:       reserve u32
    iommu_mmio_va:      reserve u64

    // Intel VT-d state
    vtd_cap:            reserve u64
    vtd_ecap:           reserve u64
    vtd_iotlb_off:      reserve u64
    vtd_fro_off:        reserve u64
    vtd_nfr:            reserve u32
    vtd_aw:             reserve u32
    vtd_levels:         reserve u32
    vtd_coherent:       reserve u32         // ECAP.C (bit 0): 1 = coherent page-table walk, 0 = clflush required
    vtd_root_tbl_pa:    reserve u64
    vtd_pt_ctx_pa:      reserve u64

    // ARM SMMUv3 state
    smmu_idr0:          reserve u32
    smmu_idr1:          reserve u32
    smmu_idr5:          reserve u32
    smmu_oas:           reserve u32
    smmu_st_2lvl:       reserve u32
    smmu_st_log2:       reserve u32
    smmu_cmdq_log2:     reserve u32
    smmu_eventq_log2:   reserve u32
    smmu_strtab_pa:     reserve u64
    smmu_l2_bypass_pa:  reserve u64
    smmu_cmdq_pa:       reserve u64
    smmu_eventq_pa:     reserve u64
    smmu_cd_pool_pa:    reserve u64
    smmu_cmdq_prod:     reserve u32
    smmu_cmdq_wrap:     reserve u32         // (1 << (cmdq_log2 + 1)) - 1
    smmu_cmdq_mask:     reserve u32         // (1 << cmdq_log2) - 1
    smmu_evq_wrap:      reserve u32         // (1 << (eventq_log2 + 1)) - 1
    smmu_fault_total:   reserve u64         // cumulative drained Event Queue + GERROR count

    // Serialized PT-tree walk scratchpad (protected by iommu_lock; keeps destroy stack <= 208 B!)
    iommu_walk_pa:      reserve u64[4]
    iommu_walk_idx:     reserve u32[4]

    // Isolated hardware domains (1..IOMMU_MAX_DOMAINS) + per-domain coalescing IOVA FreeList & pending extents
    iommu_domains:      reserve u8[IOMMU_MAX_DOMAINS * IommuDomain.SIZE]
    iommu_extents:      reserve u8[IOMMU_MAX_DOMAINS * IOMMU_MAX_EXTENTS * fl.Extent.SIZE]
    iommu_pending:      reserve u8[IOMMU_MAX_DOMAINS * IOMMU_MAX_EXTENTS * fl.Extent.SIZE]
end

region text
    // iommu_domain_slot(t0=dom_id [1..64]) -> t0=IommuDomain* (0 if out of range)
    align 4
    contract iommu_domain_slot
        inputs    abi.t0
        outputs   abi.t0
        clobbers  abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    iommu_domain_slot:
        do
            let t0 @ abi.t0, t1 @ abi.t1
            if t0 == 0 then
                t0 = 0
                ret
            end
            if t0 >u IOMMU_MAX_DOMAINS then
                t0 = 0
                ret
            end
            t0 -= 1
            t1 = IommuDomain.SIZE
            t0 *= t1
            addr @t1, iommu_domains
            t0 += t1
            ret
        end

    // iommu_domain_extents(t0=dom_id [1..64]) -> t0=Extent* (0 if out of range)
    align 4
    contract iommu_domain_extents
        inputs    abi.t0
        outputs   abi.t0
        clobbers  abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    iommu_domain_extents:
        do
            let t0 @ abi.t0, t1 @ abi.t1
            if t0 == 0 then
                t0 = 0
                ret
            end
            if t0 >u IOMMU_MAX_DOMAINS then
                t0 = 0
                ret
            end
            t0 -= 1
            t0 <<= 10                       // IOMMU_MAX_EXTENTS(64) * Extent.SIZE(16) = 1024
            addr @t1, iommu_extents
            t0 += t1
            ret
        end

    // iommu_domain_pending(t0=dom_id [1..64]) -> t0=Extent* (0 if out of range)
    align 4
    contract iommu_domain_pending
        inputs    abi.t0
        outputs   abi.t0
        clobbers  abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    iommu_domain_pending:
        do
            let t0 @ abi.t0, t1 @ abi.t1
            if t0 == 0 then
                t0 = 0
                ret
            end
            if t0 >u IOMMU_MAX_DOMAINS then
                t0 = 0
                ret
            end
            t0 -= 1
            t0 <<= 10                       // IOMMU_MAX_EXTENTS(64) * Extent.SIZE(16) = 1024
            addr @t1, iommu_pending
            t0 += t1
            ret
        end

    // iommu_sync_table_range(arg0=va, arg1=len) — ensures hardware IOMMU walker sees table writes
    // x86_64: clflush+mfence via mmio.cache_clean_range when ECAP.C==0 (non-coherent), else mfence
    // aarch64: dc cvac + dsb sy via mmio.cache_clean_range
    align 4
    contract iommu_sync_table_range
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.t0, abi.t1, flags
        stack_max 16
        stack_net 0
    end
    iommu_sync_table_range:
if_arch x86
        do
            let t0 @ abi.t0
            frame save abi.lr, align 16
                addr @t0, vtd_coherent
                t0:32 = mem32[t0]
                if t0:32 == 0 then
                    invoke mmio.cache_clean_range
                else
                    invoke mmio.mb
                end
            end
            ret
        end
elseif_arch aarch64
        do
            frame save abi.lr, align 16
                invoke mmio.cache_clean_range
            end
            ret
        end
end

    // iommu_fl_free_locked(arg0=fl_ptr, arg1=base, arg2=size) -> ret0=ok(1/0)
    // Wraps std/ds/freelist.free while preserving extra aapcs64 volatile regs outside standard kernel clobbers.
    align 4
    contract iommu_fl_free_locked
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 160
        stack_net 0
    end
    iommu_fl_free_locked:
if_arch x86
        do
            frame save abi.lr, align 16
                invoke fl.free
            end
            ret
        end
elseif_arch aarch64
        sub sp, sp, 96
        stp x30, x6,  [sp, 0]
        stp x7,  x8,  [sp, 16]
        stp x11, x12, [sp, 32]
        stp x13, x14, [sp, 48]
        stp x15, x16, [sp, 64]
        str x17,      [sp, 80]
        bl fl.free
        ldr x17,      [sp, 80]
        ldp x15, x16, [sp, 64]
        ldp x13, x14, [sp, 48]
        ldp x11, x12, [sp, 32]
        ldp x7,  x8,  [sp, 16]
        ldp x30, x6,  [sp, 0]
        add sp, sp, 96
        ret
end

    // iommu_fl_alloc_locked(arg0=fl_ptr, arg1=size, arg2=align, arg3=max_addr) -> (ret0=base, ret1=ok)
    // Wraps std/ds/freelist.alloc while preserving extra aapcs64 volatile regs outside standard kernel clobbers.
    align 4
    contract iommu_fl_alloc_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
    iommu_fl_alloc_locked:
if_arch x86
        do
            frame save abi.lr, align 16
                invoke fl.alloc
            end
            ret
        end
elseif_arch aarch64
        sub sp, sp, 96
        stp x30, x6,  [sp, 0]
        stp x7,  x8,  [sp, 16]
        stp x11, x12, [sp, 32]
        stp x13, x14, [sp, 48]
        stp x15, x16, [sp, 64]
        str x17,      [sp, 80]
        bl fl.alloc
        ldr x17,      [sp, 80]
        ldp x15, x16, [sp, 64]
        ldp x13, x14, [sp, 48]
        ldp x11, x12, [sp, 32]
        ldp x7,  x8,  [sp, 16]
        ldp x30, x6,  [sp, 0]
        add sp, sp, 96
        ret
end

    // iommu_pending_push_locked(arg0=drec, arg1=base, arg2=size) — coalesces freed IOVA into pending buffer
    // Keeps iommu_domain_unmap within 144 B / narrow clobbers on both x86_64 and aarch64.
    align 4
    contract iommu_pending_push_locked
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.t0, abi.t1, flags
        stack_max 48
        stack_net 0
    end
    iommu_pending_push_locked:
        do
            let drec @ abi.arg0, base @ abi.arg1, size @ abi.arg2, end_a @ abi.arg3
            let arr @ abi.s0, cnt @ abi.s1, idx @ abi.s2, ep @ abi.s3
            let t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                if size == 0 then
                    goto .done
                end
                end_a = base
                end_a += size
                if end_a <=u base then
                    goto .done
                end
                t0:32 = mem32[drec + IommuDomain.domain_id]
                invoke iommu_domain_pending
                if t0 == 0 then
                    goto .done
                end
                arr := t0
                cnt:32 = mem32[drec + IommuDomain.pending_count]

                // Try to coalesce with an existing pending extent (left-adjacent or right-adjacent)
                idx = 0
                while idx <u cnt do
                    ep = idx
                    ep <<= 4
                    ep += arr
                    t0 = mem64[ep + fl.Extent.base]
                    t1 = mem64[ep + fl.Extent.size]
                    t0 += t1
                    if t0 == base then
                        // Extend entry rightward: [ep.base, ep.size + size)
                        t1 += size
                        mem64[ep + fl.Extent.size] = t1
                        goto .done
                    end
                    t0 = mem64[ep + fl.Extent.base]
                    if end_a == t0 then
                        // Extend entry leftward: [base, ep.size + size)
                        t1 += size
                        mem64[ep + fl.Extent.base] = base
                        mem64[ep + fl.Extent.size] = t1
                        goto .done
                    end
                    idx += 1
                end

                // Append new pending extent if space remains
                if cnt <u IOMMU_MAX_EXTENTS then
                    ep = cnt
                    ep <<= 4
                    ep += arr
                    mem64[ep + fl.Extent.base] = base
                    mem64[ep + fl.Extent.size] = size
                    cnt += 1
                    mem32[drec + IommuDomain.pending_count] = cnt:32
                end
            .done:
            end
            ret
        end

    // iommu_drain_pending_locked(arg0=drec) — flushes all pending-free IOVA extents into drec.iova_fl via fl.free
    align 4
    contract iommu_drain_pending_locked
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 208
        stack_net 0
    end
    iommu_drain_pending_locked:
        do
            let in_drec @ abi.arg0
            let drec @ abi.s0, arr @ abi.s1, cnt @ abi.s2, idx @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                drec = in_drec
                cnt:32 = mem32[drec + IommuDomain.pending_count]
                if cnt == 0 then
                    goto .done
                end
                t0:32 = mem32[drec + IommuDomain.domain_id]
                invoke iommu_domain_pending
                if t0 == 0 then
                    t0 = 0
                    mem32[drec + IommuDomain.pending_count] = t0:32
                    goto .done
                end
                arr := t0
                idx = 0
                while idx <u cnt do
                    t0 = idx
                    t0 <<= 4
                    t0 += arr
                    a0 = drec
                    a0 += IommuDomain.iova_fl
                    a1 = mem64[t0 + fl.Extent.base]
                    a2 = mem64[t0 + fl.Extent.size]
                    invoke iommu_fl_free_locked
                    idx += 1
                end
                t0 = 0
                mem32[drec + IommuDomain.pending_count] = t0:32
            .done:
            end
            ret
        end

    // iommu_is_active() -> ret0=0 (none), 1 (Intel VT-d), 2 (ARM SMMUv3)
    align 4
    contract iommu_is_active
        inputs    none
        outputs   abi.ret0
        clobbers  abi.ret0, abi.t0
        stack_max 0
        stack_net 0
    end
    iommu_is_active:
        do
            let r0 @ abi.ret0, t0 @ abi.t0
            addr @t0, iommu_active
            r0:32 = mem32[t0]
            ret
        end

    // =========================================================================
    // Architecture Hardware Backends (x86_64 Intel VT-d / aarch64 ARM SMMUv3)
    // =========================================================================

if_arch x86
    // iommu_hw_pt_levels() -> ret0=3 or 4
    align 4
    contract iommu_hw_pt_levels
        inputs    none
        outputs   abi.ret0
        clobbers  abi.ret0, abi.t0
        stack_max 0
        stack_net 0
    end
    iommu_hw_pt_levels:
        do
            let r0 @ abi.ret0, t0 @ abi.t0
            addr @t0, vtd_levels
            r0:32 = mem32[t0]
            ret
        end

    // vtd_wbf_if_needed() — flushes VT-d write buffer if CAP.RWBF (bit 4) is set
    align 4
    contract vtd_wbf_if_needed
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 32
        stack_net 0
    end
    vtd_wbf_if_needed:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @t0, vtd_cap
                t0 = mem64[t0]
                t0 &= 0x10
                if t0 ~= 0 then
                    addr @t0, iommu_mmio_va
                    t1 = mem64[t0]
                    a0 = t1
                    a0 += VTD_GSTS_REG
                    invoke mmio.mmio_read32
                    a1 := r0
                    movi @t0, VTD_GSTS_PERSIST
                    a1 &= t0
                    movi @t0, VTD_GCMD_WBF
                    a1 |= t0
                    a0 = t1
                    a0 += VTD_GCMD_REG
                    invoke mmio.mmio_write32
                    movi @a2, IOMMU_SPIN_LIMIT
                    while a2 ~= 0 do
                        a0 = t1
                        a0 += VTD_GSTS_REG
                        invoke mmio.mmio_read32
                        movi @t0, VTD_GCMD_WBF
                        r0 &= t0
                        if r0 == 0 then
                            break
                        end
                        invoke atom.spin_hint
                        a2 -= 1
                    end
                end
            end
            ret
        end

    // vtd_flush_context_global() — synchronous global Context-Cache invalidation
    align 4
    contract vtd_flush_context_global
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 48
        stack_net 0
    end
    vtd_flush_context_global:
        do
            let base @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, abi.s0, align 16
                invoke vtd_wbf_if_needed
                addr @t0, iommu_mmio_va
                base = mem64[t0]
                a0 = base
                a0 += VTD_CCMD_REG
                movi @a1, VTD_CCMD_GLOBAL
                invoke mmio.mmio_write64
                movi @a2, IOMMU_SPIN_LIMIT
                while a2 ~= 0 do
                    a0 = base
                    a0 += VTD_CCMD_REG
                    invoke mmio.mmio_read64
                    r0 >>= 63
                    if r0 == 0 then
                        break
                    end
                    invoke atom.spin_hint
                    a2 -= 1
                end
            end
            ret
        end

    // iommu_hw_flush_dom_locked(arg0=dom_id [0=global, 1..16=domain-selective])
    align 4
    contract iommu_hw_flush_dom_locked
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    iommu_hw_flush_dom_locked:
        do
            let in_dom @ abi.arg0
            let reg @ abi.s0, dom @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, align 16
                dom = in_dom
                invoke vtd_wbf_if_needed
                addr @t0, iommu_mmio_va
                reg = mem64[t0]
                addr @t0, vtd_iotlb_off
                t0 = mem64[t0]
                reg += t0
                reg += 8                            // IOTLB_REG = IRO*16 + 8
                if dom == 0 then
                    movi @a1, VTD_IOTLB_GLOBAL
                else
                    movi @a1, VTD_IOTLB_DOMAIN
                    t0 = dom
                    t0 &= 0xffff
                    t0 <<= 32
                    a1 |= t0
                end
                a0 := reg
                invoke mmio.mmio_write64
                movi @a2, IOMMU_SPIN_LIMIT
                while a2 ~= 0 do
                    a0 := reg
                    invoke mmio.mmio_read64
                    r0 >>= 63
                    if r0 == 0 then
                        break
                    end
                    invoke atom.spin_hint
                    a2 -= 1
                end
            end
            ret
        end

    // iommu_hw_flush_va_locked(arg0=dom_id, arg1=iova)
    align 4
    contract iommu_hw_flush_va_locked
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 80
        stack_net 0
    end
    iommu_hw_flush_va_locked:
        do
            frame save abi.lr, align 16
                invoke iommu_hw_flush_dom_locked
            end
            ret
        end

    // iommu_hw_write_leaf_noflush_locked(arg0=leaf_va, arg1=pa, arg2=prot_rw) — writes VT-d leaf PTE + cache clean (no IOTLB flush)
    align 4
    contract iommu_hw_write_leaf_noflush_locked
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.t0, abi.t1, flags
        stack_max 32
        stack_net 0
    end
    iommu_hw_write_leaf_noflush_locked:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                t0 = a1                             // pa
                t1 = a2
                t1 &= 3                             // bit0=R, bit1=W
                t0 |= t1
                mem64[a0] = t0
                a1 = 8
                invoke iommu_sync_table_range
            end
            ret
        end

    // iommu_hw_write_leaf_locked(arg0=dom_id, arg1=iova, arg2=leaf_va, arg3=pa, arg4=prot_rw)
    align 4
    contract iommu_hw_write_leaf_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    iommu_hw_write_leaf_locked:
        do
            let dom @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            frame save abi.lr, abi.s0, align 16
                dom = a0
                a0 := a2
                a1 := a3
                a2 := a4
                invoke iommu_hw_write_leaf_noflush_locked
                a0 := dom
                invoke iommu_hw_flush_dom_locked
            end
            ret
        end

    // iommu_hw_init(arg0=plat_info_ptr, cpu) -> ret0=err
    align 4
    contract iommu_hw_init
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 448
        stack_net 0
    end
    iommu_hw_init:
        do
            let in_plat @ abi.arg0
            let ipa @ abi.s0, base @ abi.s1, cap @ abi.s2, ecap @ abi.s3, i @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(rt_pa: u64, pt_pa: u64, b0_pa: u64, aw_v: u64), align 16
                t0:32 = mem32[in_plat + pt.PlatformInfo.iommu_flags]
                movi @t1, pt.PLAT_F_IOMMU_VTD
                t0 &= t1
                if t0 == 0 then
                    r0 = err.OK
                    goto .done
                end
                ipa = mem64[in_plat + pt.PlatformInfo.iommu_base]
                if ipa == 0 then
                    r0 = err.OK
                    goto .done
                end

                // 1. Map 4 KiB VT-d register frame (MEM_ATTR_UC)
                a0 := ipa
                a1 = typ.PAGE_SIZE
                a2 = typ.MEM_ATTR_UC
                invoke vmm.vmm_map_mmio
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                base := r0
                addr @t0, iommu_mmio_va
                mem64[t0] = base

                // 2. Probe CAP_REG (+0x08) and ECAP_REG (+0x10)
                a0 = base
                a0 += VTD_CAP_REG
                invoke mmio.mmio_read64
                cap := r0
                addr @t0, vtd_cap
                mem64[t0] = cap

                a0 = base
                a0 += VTD_ECAP_REG
                invoke mmio.mmio_read64
                ecap := r0
                addr @t0, vtd_ecap
                mem64[t0] = ecap

                // Record ECAP.C (bit 0: Page-walk Coherency; 0 = non-coherent -> clflush required on table writes)
                t0 = ecap
                t0 &= 1
                addr @t1, vtd_coherent
                mem32[t1] = t0:32

                // Require ECAP.PT (bit 6: Pass-Through) so kernel-owned PCI devices bypass cleanly
                t0 = ecap
                t0 &= (1 << 6)
                if t0 == 0 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end

                // Check SAGAW [12:8]: bit 10 = 4-level 48-bit (AW=2), bit 9 = 3-level 39-bit (AW=1)
                t0 = cap
                t0 &= (1 << 10)
                if t0 ~= 0 then
                    t1 = 2
                    addr @t0, vtd_aw
                    mem32[t0] = t1:32
                    t1 = 4
                    addr @t0, vtd_levels
                    mem32[t0] = t1:32
                    t1 = 48
                    mem64[stack + frame.aw_v] = t1
                else
                    t0 = cap
                    t0 &= (1 << 9)
                    if t0 == 0 then
                        r0 = err.ERR_UNSUPPORTED
                        goto .done
                    end
                    t1 = 1
                    addr @t0, vtd_aw
                    mem32[t0] = t1:32
                    t1 = 3
                    addr @t0, vtd_levels
                    mem32[t0] = t1:32
                    t1 = 39
                    mem64[stack + frame.aw_v] = t1
                end

                // Compute IRO*16 (IOTLB offset), FRO*16 & NFR+1 (Fault-Recording Registers)
                t0 = ecap
                t0 >>= 8
                t0 &= 0x3ff
                t0 <<= 4
                addr @t1, vtd_iotlb_off
                mem64[t1] = t0

                t0 = cap
                t0 >>= 24
                t0 &= 0x3ff
                t0 <<= 4
                addr @t1, vtd_fro_off
                mem64[t1] = t0

                t0 = cap
                t0 >>= 40
                t0 &= 0xff
                t0 += 1
                addr @t1, vtd_nfr
                mem32[t1] = t0:32

                // 3. Allocate Root Table (4 KiB), shared Passthrough Context Table (4 KiB), & private Bus 0 Context Table (4 KiB)
                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                mem64[stack + frame.rt_pa] = r0
                addr @t0, vtd_root_tbl_pa
                mem64[t0] = r0

                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                mem64[stack + frame.pt_pa] = r0
                addr @t0, vtd_pt_ctx_pa
                mem64[t0] = r0

                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                mem64[stack + frame.b0_pa] = r0

                // Fill shared Passthrough Context Table & private Bus 0 Context Table: all 256 entries -> T=0b10 (PT), P=1, AW=vtd_aw
                addr @t0, vtd_aw
                a2:32 = mem32[t0]
                movi @t0, typ.RUBY_HHDM_BASE
                a0 = mem64[stack + frame.pt_pa]
                a0 += t0
                a1 = mem64[stack + frame.b0_pa]
                a1 += t0
                i = 0
                while i <u 256 do
                    t1 = 0x09                       // P=1 | T=0b10 (Untranslated Pass-Through)
                    mem64[a0 + 0] = t1
                    mem64[a0 + 8] = a2              // AW = vtd_aw, DID = 0
                    mem64[a1 + 0] = t1
                    mem64[a1 + 8] = a2
                    a0 += 16
                    a1 += 16
                    i += 1
                end

                // Fill Root Table: bus 0 -> private Bus 0 Context Table, buses 1..255 -> shared Passthrough Context Table
                movi @t0, typ.RUBY_HHDM_BASE
                a0 = mem64[stack + frame.rt_pa]
                a0 += t0
                t1 = mem64[stack + frame.b0_pa]
                t1 |= 1                             // P=1
                mem64[a0 + 0] = t1
                t1 = 0
                mem64[a0 + 8] = t1
                a0 += 16

                a1 = mem64[stack + frame.pt_pa]
                a1 |= 1                             // P=1
                i = 1
                while i <u 256 do
                    mem64[a0 + 0] = a1
                    t1 = 0
                    mem64[a0 + 8] = t1
                    a0 += 16
                    i += 1
                end
                // Clean Root & Context Tables to memory for non-coherent VT-d (ECAP.C==0) + full barrier
                movi @t0, typ.RUBY_HHDM_BASE
                a0 = mem64[stack + frame.pt_pa]
                a0 += t0
                a1 = typ.PAGE_SIZE
                invoke iommu_sync_table_range
                movi @t0, typ.RUBY_HHDM_BASE
                a0 = mem64[stack + frame.b0_pa]
                a0 += t0
                a1 = typ.PAGE_SIZE
                invoke iommu_sync_table_range
                movi @t0, typ.RUBY_HHDM_BASE
                a0 = mem64[stack + frame.rt_pa]
                a0 += t0
                a1 = typ.PAGE_SIZE
                invoke iommu_sync_table_range

                // 4. Write RTADDR_REG = root_tbl_pa, assert GCMD_SRTP, poll GSTS_RTPS
                a0 = base
                a0 += VTD_RTADDR_REG
                a1 = mem64[stack + frame.rt_pa]
                invoke mmio.mmio_write64

                a0 = base
                a0 += VTD_GSTS_REG
                invoke mmio.mmio_read32
                a1 := r0
                movi @t0, VTD_GSTS_PERSIST
                a1 &= t0
                movi @t0, VTD_GCMD_SRTP
                a1 |= t0
                a0 = base
                a0 += VTD_GCMD_REG
                invoke mmio.mmio_write32

                movi @i, IOMMU_SPIN_LIMIT
                while i ~= 0 do
                    a0 = base
                    a0 += VTD_GSTS_REG
                    invoke mmio.mmio_read32
                    movi @t0, VTD_GCMD_SRTP
                    r0 &= t0
                    if r0 ~= 0 then
                        break
                    end
                    invoke atom.spin_hint
                    i -= 1
                end
                if i == 0 then
                    r0 = err.ERR_TIMED_OUT
                    goto .done
                end

                // 5. Global Context-Cache & IOTLB Invalidation BEFORE Translation Enable
                invoke vtd_flush_context_global
                a0 = 0
                invoke iommu_hw_flush_dom_locked

                // 6. Enable DMA Translation (GCMD_TE) and poll GSTS_TES!
                a0 = base
                a0 += VTD_GSTS_REG
                invoke mmio.mmio_read32
                a1 := r0
                movi @t0, VTD_GSTS_PERSIST
                a1 &= t0
                movi @t0, VTD_GCMD_TE
                a1 |= t0
                a0 = base
                a0 += VTD_GCMD_REG
                invoke mmio.mmio_write32

                movi @i, IOMMU_SPIN_LIMIT
                while i ~= 0 do
                    a0 = base
                    a0 += VTD_GSTS_REG
                    invoke mmio.mmio_read32
                    movi @t0, VTD_GCMD_TE
                    r0 &= t0
                    if r0 ~= 0 then
                        break
                    end
                    invoke atom.spin_hint
                    i -= 1
                end
                if i == 0 then
                    r0 = err.ERR_TIMED_OUT
                    goto .done
                end

                // Publish active state & emit telemetry
                t0 = IOMMU_KIND_VTD
                addr @t1, iommu_kind
                mem32[t1] = t0:32
                addr @t1, iommu_active
                mem32[t1] = t0:32

                invoke btui.btui_is_verbose
                if r0 ~= 0 then
                    addr @a0, str_vtd_ok
                    invoke serial.write_cstr
                    a0 := ipa
                    invoke serial.write_hex64
                    addr @a0, str_vtd_cap
                    invoke serial.write_cstr
                    a0 := cap
                    invoke serial.write_hex64
                    addr @a0, str_vtd_ecap
                    invoke serial.write_cstr
                    a0 := ecap
                    invoke serial.write_hex64
                    addr @a0, str_vtd_aw
                    invoke serial.write_cstr
                    a0 = mem64[stack + frame.aw_v]
                    invoke serial.write_i64_dec
                    addr @a0, str_nl
                    invoke serial.write_cstr
                end

                r0 = err.OK
            .done:
            end
            ret
        end

    // iommu_hw_attach_locked(arg0=dom_id, arg1=bdf, arg2=root_pt_pa, cpu) -> ret0=err
    align 4
    contract iommu_hw_attach_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    iommu_hw_attach_locked:
        do
            let in_dom @ abi.arg0, in_bdf @ abi.arg1, in_rpa @ abi.arg2
            let dom_id @ abi.s0, bdf @ abi.s1, rpa @ abi.s2, ctx_pa @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                dom_id = in_dom
                bdf = in_bdf
                rpa = in_rpa

                a1 = bdf
                a1 >>= 8
                a1 &= 0xff
                a1 <<= 4                            // bus * 16 (Root Entry offset)
                addr @t0, vtd_root_tbl_pa
                t0 = mem64[t0]
                movi @t1, typ.RUBY_HHDM_BASE
                t0 += t1
                ctx_pa = mem64[t0 + a1]             // Root Entry lo
                movi @t1, IOMMU_ADDR_MASK
                ctx_pa &= t1
                addr @t1, vtd_pt_ctx_pa
                t1 = mem64[t1]
                if ctx_pa == t1 then
                    // Split shared passthrough table into private per-bus Context Table
                    a0 = 1
                    invoke pmm.pmm_alloc_zero_page
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    ctx_pa := r0
                    movi @t0, typ.RUBY_HHDM_BASE
                    a0 := ctx_pa
                    a0 += t0
                    addr @t1, vtd_pt_ctx_pa
                    a1 = mem64[t1]
                    a1 += t0
                    a2 = typ.PAGE_SIZE
                    invoke mem.copy
                    movi @t0, typ.RUBY_HHDM_BASE
                    a0 := ctx_pa
                    a0 += t0
                    a1 = typ.PAGE_SIZE
                    invoke iommu_sync_table_range
                    // Update Root Entry[bus] to private Context Table
                    a1 = bdf
                    a1 >>= 8
                    a1 &= 0xff
                    a1 <<= 4
                    addr @t0, vtd_root_tbl_pa
                    t0 = mem64[t0]
                    movi @t1, typ.RUBY_HHDM_BASE
                    t0 += t1
                    t1 = ctx_pa
                    t1 |= 1
                    mem64[t0 + a1] = t1
                    a0 = t0
                    a0 += a1
                    a1 = 16
                    invoke iommu_sync_table_range
                end

                // Write isolated Context Entry[devfn]: T=0b00, P=1, SLPTPTR=rpa, DID=dom_id, AW=vtd_aw
                movi @t0, typ.RUBY_HHDM_BASE
                a2 := ctx_pa
                a2 += t0                            // Context Table VA
                t0 = bdf
                t0 &= 0xff
                t0 <<= 4                            // devfn * 16
                a2 += t0                            // Context Entry VA
                a0 = rpa
                a0 |= 1                             // P=1 | T=0b00 (Untranslated SLPT)
                a1 = dom_id
                a1 <<= 8                            // DID [23:8]
                addr @t1, vtd_aw
                t1:32 = mem32[t1]
                a1 |= t1                            // AW [2:0]
                mem64[a2 + 0] = a0
                mem64[a2 + 8] = a1
                a0 := a2
                a1 = 16
                invoke iommu_sync_table_range
                invoke vtd_flush_context_global
                a0 := dom_id
                invoke iommu_hw_flush_dom_locked
                r0 = err.OK
            .done:
            end
            ret
        end

    // iommu_hw_detach_locked(arg0=dom_id, arg1=bdf) — clears Context Entry (P=0) + flushes Context & IOTLB
    align 4
    contract iommu_hw_detach_locked
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    iommu_hw_detach_locked:
        do
            let in_dom @ abi.arg0, in_bdf @ abi.arg1
            let dom_id @ abi.s0, bdf @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, align 16
                dom_id = in_dom
                bdf = in_bdf
                a1 = bdf
                a1 >>= 8
                a1 &= 0xff
                a1 <<= 4
                addr @t0, vtd_root_tbl_pa
                t0 = mem64[t0]
                movi @t1, typ.RUBY_HHDM_BASE
                t0 += t1
                a2 = mem64[t0 + a1]
                movi @t1, IOMMU_ADDR_MASK
                a2 &= t1
                addr @t1, vtd_pt_ctx_pa
                t1 = mem64[t1]
                if a2 ~= 0 then
                    if a2 ~= t1 then
                        movi @t0, typ.RUBY_HHDM_BASE
                        a2 += t0
                        t0 = bdf
                        t0 &= 0xff
                        t0 <<= 4
                        a2 += t0
                        t1 = 0
                        mem64[a2 + 0] = t1
                        mem64[a2 + 8] = t1
                        a0 := a2
                        a1 = 16
                        invoke iommu_sync_table_range
                    end
                end
                invoke vtd_flush_context_global
                a0 := dom_id
                invoke iommu_hw_flush_dom_locked
            end
            ret
        end

    // iommu_hw_fault_count() -> ret0=u64
    align 4
    contract iommu_hw_fault_count
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.ret0, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    iommu_hw_fault_count:
        do
            let base @ abi.s0, cnt @ abi.s1, i @ abi.s2, nfr @ abi.s3
            let a0 @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                cnt = 0
                addr @t0, iommu_mmio_va
                base = mem64[t0]
                if base == 0 then
                    goto .done
                end
                addr @t0, vtd_nfr
                nfr:32 = mem32[t0]
                if nfr >u 16 then
                    nfr = 16
                end
                addr @t0, vtd_fro_off
                t1 = mem64[t0]
                i = 0
                while i <u nfr do
                    a0 = base
                    a0 += t1
                    t0 = i
                    t0 <<= 4
                    a0 += t0
                    a0 += 8                         // high qword contains F bit [63]
                    invoke mmio.mmio_read64
                    r0 >>= 63
                    if r0 ~= 0 then
                        cnt += 1
                    end
                    i += 1
                end
                a0 = base
                a0 += VTD_FSTS_REG
                invoke mmio.mmio_read32
                r0 &= 3                             // PFO | PPF
                if r0 ~= 0 then
                    if cnt == 0 then
                        cnt = 1
                    end
                end
            .done:
                r0 := cnt
            end
            ret
        end

elseif_arch aarch64
    // iommu_hw_pt_levels() -> ret0=4
    align 4
    contract iommu_hw_pt_levels
        inputs    none
        outputs   abi.ret0
        clobbers  abi.ret0
        stack_max 0
        stack_net 0
    end
    iommu_hw_pt_levels:
        do
            let r0 @ abi.ret0
            r0 = 4
            ret
        end

    // smmu_cmdq_push_locked(arg0=dw0, arg1=dw1) — enqueues 16-byte SMMUv3 command & rings CMDQ_PROD
    align 4
    contract smmu_cmdq_push_locked
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 48
        stack_net 0
    end
    smmu_cmdq_push_locked:
        do
            let in_dw0 @ abi.arg0, in_dw1 @ abi.arg1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @t0, smmu_cmdq_prod
                t1:32 = mem32[t0]
                addr @t0, smmu_cmdq_mask
                a2:32 = mem32[t0]
                a2 &= t1                            // slot = prod & mask
                a2 <<= 4                            // slot * 16
                addr @t0, smmu_cmdq_pa
                t0 = mem64[t0]
                movi @t1, typ.RUBY_HHDM_BASE
                t0 += t1
                t0 += a2                            // entry_va
                mem64[t0 + 0] = in_dw0
                mem64[t0 + 8] = in_dw1
                a0 := t0
                a1 = 16
                a2 = 1                              // FOR_DEV (clean to PoC + dsb sy)
                invoke mmio.dma_cache_sync

                // prod = (prod + 1) & wrap_mask
                addr @t0, smmu_cmdq_prod
                a1:32 = mem32[t0]
                a1 += 1
                addr @t1, smmu_cmdq_wrap
                t1:32 = mem32[t1]
                a1 &= t1
                mem32[t0] = a1:32

                addr @t0, iommu_mmio_va
                a0 = mem64[t0]
                a0 += SMMU_CMDQ_PROD
                invoke mmio.mmio_write32
            end
            ret
        end

    // smmu_cmdq_sync_locked() — pushes CMD_SYNC and waits synchronously for CMDQ_CONS == CMDQ_PROD
    align 4
    contract smmu_cmdq_sync_locked
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 80
        stack_net 0
    end
    smmu_cmdq_sync_locked:
        do
            let base @ abi.s0, want @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                a0 = SMMU_CMD_SYNC
                a1 = 0
                invoke smmu_cmdq_push_locked
                addr @t0, iommu_mmio_va
                base = mem64[t0]
                addr @t0, smmu_cmdq_prod
                want:32 = mem32[t0]
                movi @a2, IOMMU_SPIN_LIMIT
                while a2 ~= 0 do
                    a0 = base
                    a0 += SMMU_CMDQ_CONS
                    invoke mmio.mmio_read32
                    addr @t0, smmu_cmdq_wrap
                    t1:32 = mem32[t0]
                    r0 &= t1
                    if r0:32 == want:32 then
                        break
                    end
                    invoke atom.spin_hint
                    a2 -= 1
                end
            end
            ret
        end

    // iommu_hw_flush_dom_locked(arg0=dom_id) — ASID-selective TLB invalidation + CMD_SYNC
    align 4
    contract iommu_hw_flush_dom_locked
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    iommu_hw_flush_dom_locked:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0
            frame save abi.lr, align 16
                a0 <<= 48
                t0 = SMMU_CMD_TLBI_ASID
                a0 |= t0
                a1 = 0
                invoke smmu_cmdq_push_locked
                invoke smmu_cmdq_sync_locked
            end
            ret
        end

    // iommu_hw_flush_va_locked(arg0=dom_id, arg1=iova) — VA+ASID-selective TLB invalidation + CMD_SYNC
    align 4
    contract iommu_hw_flush_va_locked
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    iommu_hw_flush_va_locked:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0
            frame save abi.lr, align 16
                a0 <<= 48
                t0 = SMMU_CMD_TLBI_VA
                a0 |= t0
                a1 |= 1                             // Leaf=1
                invoke smmu_cmdq_push_locked
                invoke smmu_cmdq_sync_locked
            end
            ret
        end

    // iommu_hw_write_leaf_noflush_locked(arg0=leaf_va, arg1=pa, arg2=prot_rw) — writes SMMUv3 Stage-1 leaf PTE + cache clean (no TLBI)
    align 4
    contract iommu_hw_write_leaf_noflush_locked
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.t0, abi.t1, flags
        stack_max 32
        stack_net 0
    end
    iommu_hw_write_leaf_noflush_locked:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                movi @t0, SMMU_PTE_BASE
                t0 |= a1                            // pa
                t1 = a2
                t1 &= IOMMU_PROT_WRITE
                if t1 == 0 then
                    t0 |= SMMU_PTE_AP_RO            // Read-Only if WRITE not requested
                end
                mem64[a0] = t0
                a1 = 8
                invoke iommu_sync_table_range
            end
            ret
        end

    // iommu_hw_write_leaf_locked(arg0=dom_id, arg1=iova, arg2=leaf_va, arg3=pa, arg4=prot_rw)
    align 4
    contract iommu_hw_write_leaf_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 128
        stack_net 0
    end
    iommu_hw_write_leaf_locked:
        do
            let dom @ abi.s0, iova @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            frame save abi.lr, abi.s0, abi.s1, align 16
                dom = a0
                iova = a1
                a0 := a2
                a1 := a3
                a2 := a4
                invoke iommu_hw_write_leaf_noflush_locked
                a0 := dom
                a1 := iova
                invoke iommu_hw_flush_va_locked
            end
            ret
        end

    // iommu_hw_init(arg0=plat_info_ptr, cpu) -> ret0=err
    align 4
    contract iommu_hw_init
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 448
        stack_net 0
    end
    iommu_hw_init:
        do
            let in_plat @ abi.arg0
            let ipa @ abi.s0, base @ abi.s1, idr0 @ abi.s2, idr1 @ abi.s3, i @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(idr5_s: u64, st_pa: u64, bp_pa: u64, b0_pa: u64), align 16
                t0:32 = mem32[in_plat + pt.PlatformInfo.iommu_flags]
                movi @t1, pt.PLAT_F_IOMMU_SMMUV3
                t0 &= t1
                if t0 == 0 then
                    r0 = err.OK
                    goto .done
                end
                ipa = mem64[in_plat + pt.PlatformInfo.iommu_base]
                if ipa == 0 then
                    r0 = err.OK
                    goto .done
                end

                // 1. Map 128 KiB SMMUv3 register window (MEM_ATTR_UC)
                a0 := ipa
                movi @a1, SMMU_MMIO_SIZE
                a2 = typ.MEM_ATTR_UC
                invoke vmm.vmm_map_mmio
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                base := r0
                addr @t0, iommu_mmio_va
                mem64[t0] = base

                // 2. Read IDR0, IDR1, IDR5 and verify Stage-1 AArch64 support
                a0 = base
                a0 += SMMU_IDR0
                invoke mmio.mmio_read32
                idr0 := r0
                addr @t0, smmu_idr0
                mem32[t0] = idr0:32

                a0 = base
                a0 += SMMU_IDR1
                invoke mmio.mmio_read32
                idr1 := r0
                addr @t0, smmu_idr1
                mem32[t0] = idr1:32

                a0 = base
                a0 += SMMU_IDR5
                invoke mmio.mmio_read32
                mem64[stack + frame.idr5_s] = r0
                addr @t0, smmu_idr5
                mem32[t0] = r0:32

                // Require S1P (IDR0 bit 1) and AArch64 TTF (IDR0 bit 3)
                t0 = idr0
                t1 = (1 << 1) | (1 << 3)
                t0 &= t1
                if t0 ~= t1 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end

                // Clamp OAS = min(IDR5[2:0], 5) (5 = 48-bit IPS)
                t0 = mem64[stack + frame.idr5_s]
                t0 &= 7
                if t0 >u 5 then
                    t0 = 5
                end
                addr @t1, smmu_oas
                mem32[t1] = t0:32

                // 3. Disable SMMU before reconfiguring queues & stream table
                a0 = base
                a0 += SMMU_CR0
                a1 = 0
                invoke mmio.mmio_write32
                movi @i, IOMMU_SPIN_LIMIT
                while i ~= 0 do
                    a0 = base
                    a0 += SMMU_CR0ACK
                    invoke mmio.mmio_read32
                    if r0 == 0 then
                        break
                    end
                    invoke atom.spin_hint
                    i -= 1
                end
                if i == 0 then
                    r0 = err.ERR_TIMED_OUT
                    goto .done
                end

                // Program CR1 (WB/IS tables & queues) and CR2 (PTM | RECINVSID)
                a0 = base
                a0 += SMMU_CR1
                movi @a1, SMMU_CR1_DEFAULT
                invoke mmio.mmio_write32

                a0 = base
                a0 += SMMU_CR2
                a1 = SMMU_CR2_DEFAULT
                invoke mmio.mmio_write32

                // 4. Allocate CD pool (4 KiB), Command Queue (4 KiB), & Event Queue (4 KiB)
                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                addr @t0, smmu_cd_pool_pa
                mem64[t0] = r0
                movi @t0, typ.RUBY_HHDM_BASE
                a0 := r0
                a0 += t0
                a1 = typ.PAGE_SIZE
                a2 = 1
                invoke mmio.dma_cache_sync

                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                addr @t0, smmu_cmdq_pa
                mem64[t0] = r0
                movi @t0, typ.RUBY_HHDM_BASE
                a0 := r0
                a0 += t0
                a1 = typ.PAGE_SIZE
                a2 = 1
                invoke mmio.dma_cache_sync

                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                addr @t0, smmu_eventq_pa
                mem64[t0] = r0
                movi @t0, typ.RUBY_HHDM_BASE
                a0 := r0
                a0 += t0
                a1 = typ.PAGE_SIZE
                a2 = 1
                invoke mmio.dma_cache_sync

                // Compute CMDQ & EVENTQ log2 sizes clamped to 4 KiB pages (cmdq<=8, eventq<=7)
                t0 = idr1
                t0 >>= 21
                t0 &= 0x1f
                if t0 >u 8 then
                    t0 = 8
                end
                addr @t1, smmu_cmdq_log2
                mem32[t1] = t0:32
                a1 = 1
                i := t0
                while i ~= 0 do
                    a1 <<= 1
                    i -= 1
                end
                t1 = a1
                t1 -= 1
                addr @t0, smmu_cmdq_mask
                mem32[t0] = t1:32
                a1 <<= 1
                a1 -= 1
                addr @t0, smmu_cmdq_wrap
                mem32[t0] = a1:32

                t0 = idr1
                t0 >>= 16
                t0 &= 0x1f
                if t0 >u 7 then
                    t0 = 7
                end
                addr @t1, smmu_eventq_log2
                mem32[t1] = t0:32
                a1 = 2
                i := t0
                while i ~= 0 do
                    a1 <<= 1
                    i -= 1
                end
                a1 -= 1
                addr @t0, smmu_evq_wrap
                mem32[t0] = a1:32

                // 5. Allocate Stream Table (2-level covering 65536 BDFs if supported, else linear 256 STEs)
                t0 = idr0
                t0 >>= 27
                t0 &= 3                             // ST_LEVEL
                t1 = idr1
                t1 &= 0x3f                          // SIDSIZE
                if t0 ~= 0 then
                    if t1 >=u 16 then
                        // 2-level Stream Table: FMT=1, SPLIT=6 (64 STEs/4KiB L2), LOG2SIZE=16 (1024 L1STDs = 8KiB)
                        a0 = 1                      // order=1 -> 8 KiB naturally 8 KiB aligned
                        a1 = 1
                        invoke pmm.pmm_alloc_order
                        if r1 ~= err.OK then
                            r0 := r1
                            goto .done
                        end
                        mem64[stack + frame.st_pa] = r0
                        addr @t0, smmu_strtab_pa
                        mem64[t0] = r0
                        movi @t0, typ.RUBY_HHDM_BASE
                        a0 := r0
                        a0 += t0
                        movi @a1, 8192
                        invoke mem.zero

                        a0 = 1
                        invoke pmm.pmm_alloc_zero_page
                        if r1 ~= err.OK then
                            r0 := r1
                            goto .done
                        end
                        mem64[stack + frame.bp_pa] = r0
                        addr @t0, smmu_l2_bypass_pa
                        mem64[t0] = r0

                        // Pre-allocate L1[0] private L2 table (BDF 0..63) so bus-0 domain cycles leak 0 PMM pages!
                        a0 = 1
                        invoke pmm.pmm_alloc_zero_page
                        if r1 ~= err.OK then
                            r0 := r1
                            goto .done
                        end
                        mem64[stack + frame.b0_pa] = r0

                        // Fill both 64-entry L2 tables with Bypass STEs (V=1, Config=0b100)
                        movi @t0, typ.RUBY_HHDM_BASE
                        a0 = mem64[stack + frame.bp_pa]
                        a0 += t0
                        a1 = mem64[stack + frame.b0_pa]
                        a1 += t0
                        i = 0
                        while i <u 64 do
                            t1 = SMMU_STE_BYPASS_DW0
                            mem64[a0] = t1
                            mem64[a1] = t1
                            a0 += 64
                            a1 += 64
                            i += 1
                        end
                        movi @t0, typ.RUBY_HHDM_BASE
                        a0 = mem64[stack + frame.bp_pa]
                        a0 += t0
                        a1 = typ.PAGE_SIZE
                        a2 = 1
                        invoke mmio.dma_cache_sync
                        movi @t0, typ.RUBY_HHDM_BASE
                        a0 = mem64[stack + frame.b0_pa]
                        a0 += t0
                        a1 = typ.PAGE_SIZE
                        a2 = 1
                        invoke mmio.dma_cache_sync

                        // Fill 1024 L1STDs: L1[0] -> b0_pa|7, L1[1..1023] -> bp_pa|7 (Span=7 => 64 STEs)
                        movi @t0, typ.RUBY_HHDM_BASE
                        a0 = mem64[stack + frame.st_pa]
                        a0 += t0
                        t1 = mem64[stack + frame.b0_pa]
                        t1 |= 7
                        mem64[a0 + 0] = t1
                        a1 = mem64[stack + frame.bp_pa]
                        a1 |= 7
                        i = 1
                        while i <u 1024 do
                            mem64[a0 + i * 8] = a1
                            i += 1
                        end
                        movi @a1, 8192
                        a2 = 1
                        invoke mmio.dma_cache_sync

                        t0 = 1
                        addr @t1, smmu_st_2lvl
                        mem32[t1] = t0:32
                        t0 = 16
                        addr @t1, smmu_st_log2
                        mem32[t1] = t0:32

                        a0 = base
                        a0 += SMMU_STRTAB_CFG
                        movi @a1, (1 << 16) | (6 << 6) | 16
                        invoke mmio.mmio_write32
                        goto .strtab_done
                    end
                end

                // Linear Stream Table fallback: LOG2SIZE = min(8, SIDSIZE) -> up to 256 STEs (16 KiB)
                if t1 >u 8 then
                    t1 = 8
                end
                addr @t0, smmu_st_log2
                mem32[t0] = t1:32
                t0 = 0
                addr @t1, smmu_st_2lvl
                mem32[t1] = t0:32

                a0 = 2                              // order=2 -> 16 KiB naturally 16 KiB aligned
                a1 = 1
                invoke pmm.pmm_alloc_order
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                mem64[stack + frame.st_pa] = r0
                addr @t0, smmu_strtab_pa
                mem64[t0] = r0
                movi @t0, typ.RUBY_HHDM_BASE
                a0 := r0
                a0 += t0
                movi @a1, 16384
                invoke mem.zero
                movi @t0, typ.RUBY_HHDM_BASE
                a0 = mem64[stack + frame.st_pa]
                a0 += t0
                i = 0
                while i <u 256 do
                    t1 = SMMU_STE_BYPASS_DW0
                    mem64[a0] = t1
                    a0 += 64
                    i += 1
                end
                movi @t0, typ.RUBY_HHDM_BASE
                a0 = mem64[stack + frame.st_pa]
                a0 += t0
                movi @a1, 16384
                a2 = 1
                invoke mmio.dma_cache_sync

                a0 = base
                a0 += SMMU_STRTAB_CFG
                addr @t0, smmu_st_log2
                a1:32 = mem32[t0]
                invoke mmio.mmio_write32

            .strtab_done:
                // 6. Program STRTAB_BASE, CMDQ_BASE/PROD/CONS, EVENTQ_BASE/PROD/CONS
                a0 = base
                a0 += SMMU_STRTAB_BASE
                a1 = mem64[stack + frame.st_pa]
                movi @t0, SMMU_BASE_RA
                a1 |= t0
                invoke mmio.mmio_write64

                a0 = base
                a0 += SMMU_CMDQ_BASE
                addr @t0, smmu_cmdq_pa
                a1 = mem64[t0]
                addr @t0, smmu_cmdq_log2
                t0:32 = mem32[t0]
                a1 |= t0
                movi @t0, SMMU_BASE_RA
                a1 |= t0
                invoke mmio.mmio_write64

                t0 = 0
                addr @t1, smmu_cmdq_prod
                mem32[t1] = t0:32
                a0 = base
                a0 += SMMU_CMDQ_PROD
                a1 = 0
                invoke mmio.mmio_write32
                a0 = base
                a0 += SMMU_CMDQ_CONS
                a1 = 0
                invoke mmio.mmio_write32

                a0 = base
                a0 += SMMU_EVENTQ_BASE
                addr @t0, smmu_eventq_pa
                a1 = mem64[t0]
                addr @t0, smmu_eventq_log2
                t0:32 = mem32[t0]
                a1 |= t0
                movi @t0, SMMU_BASE_RA
                a1 |= t0
                invoke mmio.mmio_write64

                a0 = base
                a0 += SMMU_EVENTQ_PROD
                a1 = 0
                invoke mmio.mmio_write32
                a0 = base
                a0 += SMMU_EVENTQ_CONS
                a1 = 0
                invoke mmio.mmio_write32

                // 7. Enable CMDQ & EVENTQ, flush all STE/TLB caches, then enable SMMUEN!
                a0 = base
                a0 += SMMU_CR0
                a1 = SMMU_CR0_CMDQEN | SMMU_CR0_EVENTQEN
                invoke mmio.mmio_write32
                movi @i, IOMMU_SPIN_LIMIT
                while i ~= 0 do
                    a0 = base
                    a0 += SMMU_CR0ACK
                    invoke mmio.mmio_read32
                    if r0 == (SMMU_CR0_CMDQEN | SMMU_CR0_EVENTQEN) then
                        break
                    end
                    invoke atom.spin_hint
                    i -= 1
                end
                if i == 0 then
                    r0 = err.ERR_TIMED_OUT
                    goto .done
                end

                a0 = SMMU_CMD_CFGI_ALL
                a1 = 31                             // Range=31 -> invalidate all STEs
                invoke smmu_cmdq_push_locked
                a0 = SMMU_CMD_TLBI_ALL
                a1 = 0
                invoke smmu_cmdq_push_locked
                invoke smmu_cmdq_sync_locked

                a0 = base
                a0 += SMMU_CR0
                a1 = SMMU_CR0_SMMUEN | SMMU_CR0_CMDQEN | SMMU_CR0_EVENTQEN
                invoke mmio.mmio_write32
                movi @i, IOMMU_SPIN_LIMIT
                while i ~= 0 do
                    a0 = base
                    a0 += SMMU_CR0ACK
                    invoke mmio.mmio_read32
                    if r0 == (SMMU_CR0_SMMUEN | SMMU_CR0_CMDQEN | SMMU_CR0_EVENTQEN) then
                        break
                    end
                    invoke atom.spin_hint
                    i -= 1
                end
                if i == 0 then
                    r0 = err.ERR_TIMED_OUT
                    goto .done
                end

                // Publish active state & emit telemetry
                t0 = IOMMU_KIND_SMMUV3
                addr @t1, iommu_kind
                mem32[t1] = t0:32
                addr @t1, iommu_active
                mem32[t1] = t0:32

                invoke btui.btui_is_verbose
                if r0 ~= 0 then
                    addr @a0, str_smmu_ok
                    invoke serial.write_cstr
                    a0 := ipa
                    invoke serial.write_hex64
                    addr @a0, str_smmu_idr0
                    invoke serial.write_cstr
                    a0 := idr0
                    invoke serial.write_hex64
                    addr @a0, str_smmu_idr1
                    invoke serial.write_cstr
                    a0 := idr1
                    invoke serial.write_hex64
                    addr @a0, str_smmu_idr5
                    invoke serial.write_cstr
                    a0 = mem64[stack + frame.idr5_s]
                    invoke serial.write_hex64
                    addr @a0, str_nl
                    invoke serial.write_cstr
                end

                r0 = err.OK
            .done:
            end
            ret
        end

    // iommu_hw_attach_locked(arg0=dom_id, arg1=bdf, arg2=root_pt_pa, cpu) -> ret0=err
    align 4
    contract iommu_hw_attach_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    iommu_hw_attach_locked:
        do
            let in_dom @ abi.arg0, in_bdf @ abi.arg1, in_rpa @ abi.arg2
            let dom_id @ abi.s0, bdf @ abi.s1, rpa @ abi.s2, cd_pa @ abi.s3, l2_pa @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                dom_id = in_dom
                bdf = in_bdf
                rpa = in_rpa

                addr @t0, smmu_st_2lvl
                t0:32 = mem32[t0]
                if t0:32 == 0 then
                    if bdf >=u 256 then
                        r0 = err.ERR_RANGE
                        goto .done
                    end
                else
                    movi @t1, 65536
                    if bdf >=u t1 then
                        r0 = err.ERR_RANGE
                        goto .done
                    end
                end

                // 1. Populate 64-byte Context Descriptor CD[dom_id - 1]
                t0 = dom_id
                t0 -= 1
                t0 <<= 6
                addr @t1, smmu_cd_pool_pa
                cd_pa = mem64[t1]
                cd_pa += t0
                movi @t1, typ.RUBY_HHDM_BASE
                a0 := cd_pa
                a0 += t1
                movi @t0, SMMU_CD_DW0_BASE
                addr @t1, smmu_oas
                t1:32 = mem32[t1]
                t1 <<= 32                           // IPS [34:32]
                t0 |= t1
                t1 = dom_id
                t1 <<= 48                           // ASID [63:48]
                t0 |= t1
                mem64[a0 + 0] = t0
                mem64[a0 + 8] = rpa                 // TTB0 = root_pt_pa
                t0 = 0
                mem64[a0 + 16] = t0                 // TTB1 = 0
                t0 = 0xff                           // MAIR Attr0 = Normal WB RA WA
                mem64[a0 + 24] = t0
                t0 = 0
                mem64[a0 + 32] = t0
                mem64[a0 + 40] = t0
                mem64[a0 + 48] = t0
                mem64[a0 + 56] = t0
                a1 = 64
                a2 = 1
                invoke mmio.dma_cache_sync

                // 2. Locate STE VA (splitting shared L2 bypass table if needed in 2-level mode)
                addr @t0, smmu_st_2lvl
                t0:32 = mem32[t0]
                if t0:32 ~= 0 then
                    a1 = bdf
                    a1 >>= 6                        // l1_idx = bdf / 64
                    addr @t0, smmu_strtab_pa
                    t0 = mem64[t0]
                    movi @t1, typ.RUBY_HHDM_BASE
                    t0 += t1
                    l2_pa = mem64[t0 + a1 * 8]
                    movi @t1, IOMMU_ADDR_MASK
                    l2_pa &= t1
                    addr @t1, smmu_l2_bypass_pa
                    t1 = mem64[t1]
                    if l2_pa == t1 then
                        a0 = 1
                        invoke pmm.pmm_alloc_zero_page
                        if r1 ~= err.OK then
                            r0 := r1
                            goto .done
                        end
                        l2_pa := r0
                        movi @t0, typ.RUBY_HHDM_BASE
                        a0 := l2_pa
                        a0 += t0
                        addr @t1, smmu_l2_bypass_pa
                        a1 = mem64[t1]
                        a1 += t0
                        a2 = typ.PAGE_SIZE
                        invoke mem.copy
                        movi @t0, typ.RUBY_HHDM_BASE
                        a0 := l2_pa
                        a0 += t0
                        a1 = typ.PAGE_SIZE
                        a2 = 1
                        invoke mmio.dma_cache_sync
                        a1 = bdf
                        a1 >>= 6
                        addr @t0, smmu_strtab_pa
                        t0 = mem64[t0]
                        movi @t1, typ.RUBY_HHDM_BASE
                        t0 += t1
                        t1 = l2_pa
                        t1 |= 7
                        mem64[t0 + a1 * 8] = t1
                        a0 = t0
                        a1 <<= 3
                        a0 += a1
                        a1 = 8
                        a2 = 1
                        invoke mmio.dma_cache_sync
                    end
                    movi @t0, typ.RUBY_HHDM_BASE
                    a0 := l2_pa
                    a0 += t0
                    t0 = bdf
                    t0 &= 0x3f
                    t0 <<= 6
                    a0 += t0
                else
                    addr @t0, smmu_strtab_pa
                    a0 = mem64[t0]
                    movi @t1, typ.RUBY_HHDM_BASE
                    a0 += t1
                    t0 = bdf
                    t0 <<= 6
                    a0 += t0
                end

                // 3. Write Stage-1 Translate STE: dw1..dw7 first, then dw0 = (cd_pa & ~0x3F) | 0x0B
                movi @t0, SMMU_STE_S1_DW1
                mem64[a0 + 8] = t0
                t0 = 0
                mem64[a0 + 16] = t0
                mem64[a0 + 24] = t0
                mem64[a0 + 32] = t0
                mem64[a0 + 40] = t0
                mem64[a0 + 48] = t0
                mem64[a0 + 56] = t0
                a1 := cd_pa
                t0 = 0x0b                           // V=1 | Config=0b101 (Stage-1 Translate)
                a1 |= t0
                mem64[a0 + 0] = a1
                a1 = 64
                a2 = 1
                invoke mmio.dma_cache_sync

                // 4. Invalidate STE, CD, and ASID TLB + synchronous CMD_SYNC
                a0 = bdf
                a0 <<= 32
                t0 = SMMU_CMD_CFGI_STE
                a0 |= t0
                a1 = 0
                invoke smmu_cmdq_push_locked
                a0 = bdf
                a0 <<= 32
                t0 = SMMU_CMD_CFGI_CD
                a0 |= t0
                a1 = 1
                invoke smmu_cmdq_push_locked
                a0 = dom_id
                a0 <<= 48
                t0 = SMMU_CMD_TLBI_ASID
                a0 |= t0
                a1 = 0
                invoke smmu_cmdq_push_locked
                invoke smmu_cmdq_sync_locked
                r0 = err.OK
            .done:
            end
            ret
        end

    // iommu_hw_detach_locked(arg0=dom_id, arg1=bdf) — clears STE & CD + flushes STE/CD/ASID synchronously
    align 4
    contract iommu_hw_detach_locked
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 112
        stack_net 0
    end
    iommu_hw_detach_locked:
        do
            let in_dom @ abi.arg0, in_bdf @ abi.arg1
            let dom_id @ abi.s0, bdf @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, align 16
                dom_id = in_dom
                bdf = in_bdf

                // 1. Clear STE[bdf] -> V=0 (blocked)
                addr @t0, smmu_st_2lvl
                t0:32 = mem32[t0]
                if t0:32 ~= 0 then
                    a1 = bdf
                    a1 >>= 6
                    addr @t0, smmu_strtab_pa
                    t0 = mem64[t0]
                    movi @t1, typ.RUBY_HHDM_BASE
                    t0 += t1
                    a2 = mem64[t0 + a1 * 8]
                    movi @t1, IOMMU_ADDR_MASK
                    a2 &= t1
                    addr @t1, smmu_l2_bypass_pa
                    t1 = mem64[t1]
                    if a2 ~= 0 then
                        if a2 ~= t1 then
                            movi @t0, typ.RUBY_HHDM_BASE
                            a0 := a2
                            a0 += t0
                            t0 = bdf
                            t0 &= 0x3f
                            t0 <<= 6
                            a0 += t0
                            t1 = 0
                            mem64[a0 + 0] = t1
                            mem64[a0 + 8] = t1
                            a1 = 64
                            a2 = 1
                            invoke mmio.dma_cache_sync
                        end
                    end
                else
                    addr @t0, smmu_strtab_pa
                    a0 = mem64[t0]
                    movi @t1, typ.RUBY_HHDM_BASE
                    a0 += t1
                    t0 = bdf
                    t0 <<= 6
                    a0 += t0
                    t1 = 0
                    mem64[a0 + 0] = t1
                    mem64[a0 + 8] = t1
                    a1 = 64
                    a2 = 1
                    invoke mmio.dma_cache_sync
                end

                // 2. Clear CD[dom_id - 1]
                t0 = dom_id
                t0 -= 1
                t0 <<= 6
                addr @t1, smmu_cd_pool_pa
                a0 = mem64[t1]
                a0 += t0
                movi @t1, typ.RUBY_HHDM_BASE
                a0 += t1
                t1 = 0
                mem64[a0 + 0] = t1
                mem64[a0 + 8] = t1
                a1 = 64
                a2 = 1
                invoke mmio.dma_cache_sync

                // 3. Flush STE, CD, and ASID TLB synchronously
                a0 = bdf
                a0 <<= 32
                t0 = SMMU_CMD_CFGI_STE
                a0 |= t0
                a1 = 0
                invoke smmu_cmdq_push_locked
                a0 = bdf
                a0 <<= 32
                t0 = SMMU_CMD_CFGI_CD
                a0 |= t0
                a1 = 1
                invoke smmu_cmdq_push_locked
                a0 = dom_id
                a0 <<= 48
                t0 = SMMU_CMD_TLBI_ASID
                a0 |= t0
                a1 = 0
                invoke smmu_cmdq_push_locked
                invoke smmu_cmdq_sync_locked
            end
            ret
        end

    // iommu_hw_fault_count() -> ret0=u64
    // Drains SMMUv3 Event Queue (advancing EVENTQ_CONS + OVACKFLG) and acknowledges GERROR mismatches via GERRORN
    // so the Event Queue and Global Error logic never stall permanently.
    align 4
    contract iommu_hw_fault_count
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.ret0, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    iommu_hw_fault_count:
        do
            let base @ abi.s0, cnt @ abi.s1, pval @ abi.s2, cval @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                cnt = 0
                addr @t0, iommu_mmio_va
                base = mem64[t0]
                if base == 0 then
                    goto .done
                end
                // 1. Drain Event Queue: count unread events + OVFLG overflow and advance EVENTQ_CONS cleanly
                a0 = base
                a0 += SMMU_EVENTQ_PROD
                invoke mmio.mmio_read32
                pval := r0
                a0 = base
                a0 += SMMU_EVENTQ_CONS
                invoke mmio.mmio_read32
                cval := r0
                addr @t0, smmu_evq_wrap
                t1:32 = mem32[t0]
                t0 = pval
                t0 -= cval
                t0 &= t1
                movi @a0, 0x80000000                // OVFLG (bit 31) mask
                a1 = pval
                a1 ^= cval
                a1 &= a0                            // OVFLG (bit 31) mismatch?
                if t0 ~= 0 then
                    cnt += t0
                elseif a1 ~= 0 then
                    cnt += 1
                end
                if cnt ~= 0 then
                    // Advance EVENTQ_CONS to PROD (preserving wrap + OVACKFLG bit 31)
                    a1 = t1
                    a1 |= a0
                    a1 &= pval
                    a0 = base
                    a0 += SMMU_EVENTQ_CONS
                    invoke mmio.mmio_write32
                end

                // 2. Check GERROR ^ GERRORN and acknowledge active global errors via GERRORN = GERROR
                a0 = base
                a0 += SMMU_GERROR
                invoke mmio.mmio_read32
                pval := r0
                a0 = base
                a0 += SMMU_GERRORN
                invoke mmio.mmio_read32
                t0 = pval
                t0 ^= r0
                if t0 ~= 0 then
                    cnt += 1
                    a0 = base
                    a0 += SMMU_GERRORN
                    a1 := pval
                    invoke mmio.mmio_write32
                end

                // Accumulate drained faults so cumulative fault telemetry is never lost after drain
                addr @t0, smmu_fault_total
                t1 = mem64[t0]
                if cnt ~= 0 then
                    t1 += cnt
                    mem64[t0] = t1
                end
                cnt := t1
            .done:
                r0 := cnt
            end
            ret
        end
end

    // =========================================================================
    // Public Portable IOMMU API
    // =========================================================================

    // iommu_init(arg0=plat_info_ptr, cpu) -> ret0=err
    // Probes firmware-discovered IOMMU unit (DMAR VT-d on x86_64, FDT/IORT SMMUv3 on aarch64).
    // Returns OK with iommu_active=0 when no hardware IOMMU is present on the platform.
    align 4
    contract iommu_init
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 480
        stack_net 0
    end
    iommu_init:
        do
            let in_plat @ abi.arg0
            let pinfo @ abi.s0
            let a0 @ abi.arg0, r0 @ abi.ret0

            frame save abi.lr, abi.s0, align 16
                pinfo = in_plat
                addr @a0, iommu_lock
                invoke lck.lock_init

                if pinfo == 0 then
                    r0 = err.OK
                    goto .done
                end
                a0 := pinfo
                invoke iommu_hw_init
            .done:
            end
            ret
        end

    // iommu_domain_alloc(arg0=bdf, cpu) -> (ret0=dom_id, ret1=err)
    // Allocates an isolated DMA domain with an empty root PT, attaches BDF in hardware, and flushes caches.
    align 4
    contract iommu_domain_alloc
        inputs    abi.arg0, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 352
        stack_net 0
    end
    iommu_domain_alloc:
        do
            let in_bdf @ abi.arg0
            let bdf @ abi.s0, saved @ abi.s1, dom_id @ abi.s2, drec @ abi.s3, rpa @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(err_s: u64), align 16
                bdf = in_bdf
                addr @t0, iommu_active
                t0:32 = mem32[t0]
                if t0:32 == 0 then
                    r0 = 0
                    r1 = err.ERR_UNSUPPORTED
                    goto .done
                end

                addr @a0, iommu_lock
                a1 = lt.LOCK_RANK_VMOBJ
                invoke lck.lock_take
                saved := r0

                // Find free domain slot (1..IOMMU_MAX_DOMAINS)
                dom_id = 1
                while dom_id <=u IOMMU_MAX_DOMAINS do
                    t0 := dom_id
                    invoke iommu_domain_slot
                    drec := t0
                    t1:32 = mem32[drec + IommuDomain.in_use]
                    if t1:32 == 0 then
                        goto .got_slot
                    end
                    dom_id += 1
                end
                t0 = err.ERR_OOM
                mem64[stack + frame.err_s] = t0
                dom_id = 0
                goto .rel

            .got_slot:
                // Allocate zeroed 4 KiB root page table
                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    mem64[stack + frame.err_s] = r1
                    dom_id = 0
                    goto .rel
                end
                rpa := r0
                movi @t0, typ.RUBY_HHDM_BASE
                a0 := rpa
                a0 += t0
                a1 = typ.PAGE_SIZE
                invoke iommu_sync_table_range

                // Attach BDF to isolated domain in hardware
                a0 := dom_id
                a1 := bdf
                a2 := rpa
                invoke iommu_hw_attach_locked
                if r0 ~= err.OK then
                    mem64[stack + frame.err_s] = r0
                    a0 := rpa
                    a1 = 0
                    invoke pmm.pmm_free_order
                    dom_id = 0
                    goto .rel
                end

                // Publish IommuDomain record & initialize per-domain coalescing IOVA FreeList [IOMMU_IOVA_BASE .. IOMMU_IOVA_MAX)
                t0 = 1
                mem32[drec + IommuDomain.in_use] = t0:32
                mem32[drec + IommuDomain.domain_id] = dom_id:32
                mem32[drec + IommuDomain.bdf] = bdf:32
                t0 = 0
                mem32[drec + IommuDomain.pending_count] = t0:32
                mem64[drec + IommuDomain.root_pt_pa] = rpa
                mem64[drec + IommuDomain.mapped_pages] = t0
                t0 = 1
                mem64[drec + IommuDomain.pt_pages] = t0

                t0 := dom_id
                invoke iommu_domain_extents
                a0 = drec
                a0 += IommuDomain.iova_fl
                a1 := t0
                a2 = IOMMU_MAX_EXTENTS
                invoke fl.init

                a0 = drec
                a0 += IommuDomain.iova_fl
                movi @a1, IOMMU_IOVA_BASE
                movi @a2, IOMMU_IOVA_MAX - IOMMU_IOVA_BASE
                invoke iommu_fl_free_locked

                t0 = err.OK
                mem64[stack + frame.err_s] = t0

            .rel:
                addr @a0, iommu_lock
                a1 := saved
                a2 = lt.LOCK_RANK_VMOBJ
                invoke lck.lock_release
                r0 := dom_id
                r1 = mem64[stack + frame.err_s]
            .done:
            end
            ret
        end

    // iommu_domain_alloc_iova(arg0=dom_id, arg1=page_count, cpu) -> (ret0=base_iova, ret1=err)
    // Allocates a page-aligned contiguous non-identity IOVA range (>= 0x1000_0000) via per-domain FreeList.
    align 4
    contract iommu_domain_alloc_iova
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    iommu_domain_alloc_iova:
        do
            let in_dom @ abi.arg0, in_np @ abi.arg1
            let dom_id @ abi.s0, np @ abi.s1, saved @ abi.s2, base_v @ abi.s3, err_v @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                dom_id = in_dom
                np = in_np
                base_v = 0
                err_v = err.ERR_INVAL
                if np == 0 then
                    goto .done
                end
                movi @t0, 0x100000
                if np >u t0 then
                    err_v = err.ERR_RANGE
                    goto .done
                end

                addr @a0, iommu_lock
                a1 = lt.LOCK_RANK_VMOBJ
                invoke lck.lock_take
                saved := r0

                t0 := dom_id
                invoke iommu_domain_slot
                if t0 == 0 then
                    err_v = err.ERR_INVAL
                    goto .rel
                end
                t1:32 = mem32[t0 + IommuDomain.in_use]
                if t1:32 == 0 then
                    err_v = err.ERR_NOT_FOUND
                    goto .rel
                end

                // Drain any pending coalesced unmaps into FreeList before allocating
                dom_id := t0                        // reuse s0 to hold drec
                a0 := dom_id
                invoke iommu_drain_pending_locked

                a0 = dom_id
                a0 += IommuDomain.iova_fl
                a1 = np
                a1 <<= typ.PAGE_SHIFT
                a2 = typ.PAGE_SIZE
                movi @a3, IOMMU_IOVA_MAX
                invoke iommu_fl_alloc_locked
                if r1 == 0 then
                    err_v = err.ERR_OOM
                    goto .rel
                end
                base_v := r0
                err_v = err.OK

            .rel:
                addr @a0, iommu_lock
                a1 := saved
                a2 = lt.LOCK_RANK_VMOBJ
                invoke lck.lock_release
            .done:
                r0 := base_v
                r1 := err_v
            end
            ret
        end

    // iommu_domain_free_iova(arg0=dom_id, arg1=base_iova, arg2=page_count, cpu) -> ret0=err
    // Returns a page-aligned contiguous IOVA range back to dom_id's coalescing FreeList.
    align 4
    contract iommu_domain_free_iova
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    iommu_domain_free_iova:
        do
            let in_dom @ abi.arg0, in_iova @ abi.arg1, in_np @ abi.arg2
            let dom_id @ abi.s0, iova @ abi.s1, nbytes @ abi.s2, saved @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                dom_id = in_dom
                iova = in_iova
                res = err.ERR_INVAL

                if in_np == 0 then
                    goto .done
                end
                movi @t0, 0x100000
                if in_np >u t0 then
                    res = err.ERR_RANGE
                    goto .done
                end
                t0 = iova
                t0 &= typ.PAGE_OFFSET_MASK
                if t0 ~= 0 then
                    goto .done
                end
                movi @t0, IOMMU_IOVA_BASE
                if iova <u t0 then
                    res = err.ERR_RANGE
                    goto .done
                end
                nbytes = in_np
                nbytes <<= typ.PAGE_SHIFT
                t0 = iova
                t0 += nbytes
                if t0 <=u iova then
                    res = err.ERR_RANGE
                    goto .done
                end
                movi @t1, IOMMU_IOVA_MAX
                if t0 >u t1 then
                    res = err.ERR_RANGE
                    goto .done
                end

                addr @a0, iommu_lock
                a1 = lt.LOCK_RANK_VMOBJ
                invoke lck.lock_take
                saved := r0

                t0 := dom_id
                invoke iommu_domain_slot
                if t0 == 0 then
                    res = err.ERR_INVAL
                    goto .rel
                end
                t1:32 = mem32[t0 + IommuDomain.in_use]
                if t1:32 == 0 then
                    res = err.ERR_NOT_FOUND
                    goto .rel
                end

                dom_id := t0                        // reuse s0 to hold drec
                a0 := dom_id
                invoke iommu_drain_pending_locked

                a0 = dom_id
                a0 += IommuDomain.iova_fl
                a1 := iova
                a2 := nbytes
                invoke iommu_fl_free_locked
                res = err.OK

            .rel:
                addr @a0, iommu_lock
                a1 := saved
                a2 = lt.LOCK_RANK_VMOBJ
                invoke lck.lock_release
            .done:
                r0 := res
            end
            ret
        end

    // iommu_ensure_pt_locked(arg0=tbl_pa, arg1=idx, arg2=drec, cpu) -> (ret0=child_pa, ret1=err)
    // Walks one page-table level, allocating & syncing a zeroed child PT page if absent.
    align 4
    contract iommu_ensure_pt_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 224
        stack_net 0
    end
    iommu_ensure_pt_locked:
        do
            let in_tpa @ abi.arg0, in_idx @ abi.arg1, in_drec @ abi.arg2
            let ent_va @ abi.s0, drec @ abi.s1, child_pa @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                drec = in_drec
                movi @t0, typ.RUBY_HHDM_BASE
                ent_va = in_tpa
                ent_va += t0
                t1 = in_idx
                t1 &= 0x1ff
                t1 <<= 3
                ent_va += t1

                t0 = mem64[ent_va]
                t1 = t0
                t1 &= 3
                if t1 ~= 0 then
                    movi @t1, IOMMU_ADDR_MASK
                    r0 = t0
                    r0 &= t1
                    r1 = err.OK
                    goto .done
                end

                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                child_pa := r0
                movi @t0, typ.RUBY_HHDM_BASE
                a0 := child_pa
                a0 += t0
                a1 = typ.PAGE_SIZE
                invoke iommu_sync_table_range

                // Install non-leaf table descriptor (both VT-d R|W and ARM64 Table bits == 0x3!)
                t0 = child_pa
                t0 |= 3
                mem64[ent_va] = t0
                a0 := ent_va
                a1 = 8
                invoke iommu_sync_table_range

                t0 = mem64[drec + IommuDomain.pt_pages]
                t0 += 1
                mem64[drec + IommuDomain.pt_pages] = t0

                r0 := child_pa
                r1 = err.OK
            .done:
            end
            ret
        end

    // iommu_walk_ensure_leaf_locked(arg0=drec, arg1=iova, cpu) -> (ret0=leaf_va, ret1=err)
    // Walks page-table levels (3-level or 4-level), allocating missing directories, and returns leaf PTE VA.
    align 4
    contract iommu_walk_ensure_leaf_locked
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    iommu_walk_ensure_leaf_locked:
        do
            let in_drec @ abi.arg0, in_iova @ abi.arg1
            let drec @ abi.s0, iova @ abi.s1, cur_pa @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                drec = in_drec
                iova = in_iova
                cur_pa = mem64[drec + IommuDomain.root_pt_pa]

                // Walk top level (L4 / L0 [47:39]) when 4-level page table is active
                invoke iommu_hw_pt_levels
                if r0 == 4 then
                    a0 := cur_pa
                    a1 = iova
                    a1 >>= 39
                    a1 &= 0x1ff
                    a2 := drec
                    invoke iommu_ensure_pt_locked
                    if r1 ~= err.OK then
                        r0 = 0
                        goto .done
                    end
                    cur_pa := r0
                end

                // Walk L3 / L1 [38:30]
                a0 := cur_pa
                a1 = iova
                a1 >>= 30
                a1 &= 0x1ff
                a2 := drec
                invoke iommu_ensure_pt_locked
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                cur_pa := r0

                // Walk L2 [29:21]
                a0 := cur_pa
                a1 = iova
                a1 >>= 21
                a1 &= 0x1ff
                a2 := drec
                invoke iommu_ensure_pt_locked
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                cur_pa := r0

                // Compute leaf PTE VA at L1 / L3 [20:12]
                movi @t0, typ.RUBY_HHDM_BASE
                r0 := cur_pa
                r0 += t0
                t1 = iova
                t1 >>= 12
                t1 &= 0x1ff
                t1 <<= 3
                r0 += t1
                r1 = err.OK
            .done:
            end
            ret
        end

    // iommu_walk_clear_leaf_locked(arg0=drec, arg1=iova) -> ret0=was_mapped(1/0)
    // Walks PT without allocating; if a leaf PTE is present, clears it, cleans cache, and decrements mapped_pages.
    align 4
    contract iommu_walk_clear_leaf_locked
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 48
        stack_net 0
    end
    iommu_walk_clear_leaf_locked:
        do
            let in_drec @ abi.arg0, in_iova @ abi.arg1
            let drec @ abi.s0, iova @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, align 16
                drec = in_drec
                iova = in_iova

                invoke iommu_hw_pt_levels
                t1 := r0
                a0 = mem64[drec + IommuDomain.root_pt_pa]
                movi @a2, typ.RUBY_HHDM_BASE

                if t1 == 4 then
                    a1 = iova
                    a1 >>= 39
                    a1 &= 0x1ff
                    t0 = a0
                    t0 += a2
                    t0 = mem64[t0 + a1 * 8]
                    t1 = t0
                    t1 &= 3
                    if t1 == 0 then
                        r0 = 0
                        goto .done
                    end
                    movi @t1, IOMMU_ADDR_MASK
                    a0 = t0
                    a0 &= t1
                end

                // Walk L3 / L1 [38:30]
                a1 = iova
                a1 >>= 30
                a1 &= 0x1ff
                t0 = a0
                t0 += a2
                t0 = mem64[t0 + a1 * 8]
                t1 = t0
                t1 &= 3
                if t1 == 0 then
                    r0 = 0
                    goto .done
                end
                movi @t1, IOMMU_ADDR_MASK
                a0 = t0
                a0 &= t1

                // Walk L2 [29:21]
                a1 = iova
                a1 >>= 21
                a1 &= 0x1ff
                t0 = a0
                t0 += a2
                t0 = mem64[t0 + a1 * 8]
                t1 = t0
                t1 &= 3
                if t1 == 0 then
                    r0 = 0
                    goto .done
                end
                movi @t1, IOMMU_ADDR_MASK
                a0 = t0
                a0 &= t1

                // Clear leaf PTE at L1 / L3 [20:12]
                a1 = iova
                a1 >>= 12
                a1 &= 0x1ff
                a0 += a2
                a1 <<= 3
                a0 += a1                            // leaf_va
                t0 = mem64[a0]
                if t0 == 0 then
                    r0 = 0
                    goto .done
                end
                t0 = 0
                mem64[a0] = t0
                a1 = 8
                invoke iommu_sync_table_range
                t0 = mem64[drec + IommuDomain.mapped_pages]
                if t0 ~= 0 then
                    t0 -= 1
                    mem64[drec + IommuDomain.mapped_pages] = t0
                end
                r0 = 1
            .done:
            end
            ret
        end

    // iommu_domain_map(arg0=dom_id, arg1=iova, arg2=pa, arg3=prot_rw, cpu) -> ret0=err
    // Maps one 4 KiB page into dom_id's VT-d SLPT or SMMUv3 Stage-1 PT with strict R/W permissions.
    align 4
    contract iommu_domain_map
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 352
        stack_net 0
    end
    iommu_domain_map:
        do
            let in_dom @ abi.arg0, in_iova @ abi.arg1, in_pa @ abi.arg2, in_prot @ abi.arg3
            let dom_id @ abi.s0, iova @ abi.s1, pa @ abi.s2, drec @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(prot_s: u64, saved: u64, res_s: u64), align 16
                dom_id = in_dom
                iova = in_iova
                pa = in_pa
                mem64[stack + frame.prot_s] = in_prot

                // Validate alignment, bounds, and prot_rw (1..3)
                t0 = iova
                t0 |= pa
                t0 &= typ.PAGE_OFFSET_MASK
                if t0 ~= 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                movi @t0, IOMMU_IOVA_MAX
                if iova >=u t0 then
                    r0 = err.ERR_RANGE
                    goto .done
                end
                t0 = in_prot
                if t0 == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                if t0 >u IOMMU_PROT_RW then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                addr @a0, iommu_lock
                a1 = lt.LOCK_RANK_VMOBJ
                invoke lck.lock_take
                mem64[stack + frame.saved] = r0

                t0 := dom_id
                invoke iommu_domain_slot
                if t0 == 0 then
                    t1 = err.ERR_INVAL
                    mem64[stack + frame.res_s] = t1
                    goto .rel
                end
                drec := t0
                t1:32 = mem32[drec + IommuDomain.in_use]
                if t1:32 == 0 then
                    t1 = err.ERR_NOT_FOUND
                    mem64[stack + frame.res_s] = t1
                    goto .rel
                end

                a0 := drec
                a1 := iova
                invoke iommu_walk_ensure_leaf_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.res_s] = r1
                    goto .rel
                end
                a2 := r0                            // leaf_va

                t0 = mem64[a2]
                if t0 == 0 then
                    t1 = mem64[drec + IommuDomain.mapped_pages]
                    t1 += 1
                    mem64[drec + IommuDomain.mapped_pages] = t1
                end

                a0 := dom_id
                a1 := iova
                a3 := pa
                a4 = mem64[stack + frame.prot_s]
                invoke iommu_hw_write_leaf_locked

                t0 = err.OK
                mem64[stack + frame.res_s] = t0

            .rel:
                addr @a0, iommu_lock
                a1 = mem64[stack + frame.saved]
                a2 = lt.LOCK_RANK_VMOBJ
                invoke lck.lock_release
                r0 = mem64[stack + frame.res_s]
            .done:
            end
            ret
        end

    // iommu_domain_map_range(arg0=dom_id, arg1=base_iova, arg2=pas_ptr, arg3=page_count, arg4=prot_rw, cpu) -> ret0=err
    // Maps a contiguous range of page_count 4 KiB pages under one lock and flushes IOTLB ONCE at the end!
    align 4
    contract iommu_domain_map_range
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 384
        stack_net 0
    end
    iommu_domain_map_range:
        do
            let in_dom @ abi.arg0, in_iova @ abi.arg1, in_pas @ abi.arg2, in_np @ abi.arg3, in_prot @ abi.arg4
            let dom_id @ abi.s0, base_iova @ abi.s1, pas @ abi.s2, np @ abi.s3, idx @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(prot_s: u64, drec_s: u64, saved: u64, res_s: u64), align 16
                dom_id = in_dom
                base_iova = in_iova
                pas = in_pas
                np = in_np
                mem64[stack + frame.prot_s] = in_prot

                if np == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                movi @t0, 0x100000
                if np >u t0 then
                    r0 = err.ERR_RANGE
                    goto .done
                end
                if pas == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                t0 = base_iova
                t0 &= typ.PAGE_OFFSET_MASK
                if t0 ~= 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                t0 = np
                t0 <<= typ.PAGE_SHIFT
                t1 = base_iova
                t1 += t0
                if t1 <=u base_iova then
                    r0 = err.ERR_RANGE
                    goto .done
                end
                movi @t0, IOMMU_IOVA_MAX
                if t1 >u t0 then
                    r0 = err.ERR_RANGE
                    goto .done
                end
                t0 = in_prot
                if t0 == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                if t0 >u IOMMU_PROT_RW then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                addr @a0, iommu_lock
                a1 = lt.LOCK_RANK_VMOBJ
                invoke lck.lock_take
                mem64[stack + frame.saved] = r0

                t0 := dom_id
                invoke iommu_domain_slot
                if t0 == 0 then
                    t1 = err.ERR_INVAL
                    mem64[stack + frame.res_s] = t1
                    goto .rel
                end
                mem64[stack + frame.drec_s] = t0
                t1:32 = mem32[t0 + IommuDomain.in_use]
                if t1:32 == 0 then
                    t1 = err.ERR_NOT_FOUND
                    mem64[stack + frame.res_s] = t1
                    goto .rel
                end

                idx = 0
                while idx <u np do
                    t0 = mem64[pas + idx * 8]
                    t1 = t0
                    t1 &= typ.PAGE_OFFSET_MASK
                    if t1 ~= 0 then
                        t1 = err.ERR_INVAL
                        mem64[stack + frame.res_s] = t1
                        goto .rollback
                    end

                    a0 = mem64[stack + frame.drec_s]
                    a1 = idx
                    a1 <<= typ.PAGE_SHIFT
                    a1 += base_iova
                    invoke iommu_walk_ensure_leaf_locked
                    if r1 ~= err.OK then
                        mem64[stack + frame.res_s] = r1
                        goto .rollback
                    end
                    a0 := r0                        // leaf_va
                    t0 = mem64[a0]
                    if t0 == 0 then
                        t0 = mem64[stack + frame.drec_s]
                        t1 = mem64[t0 + IommuDomain.mapped_pages]
                        t1 += 1
                        mem64[t0 + IommuDomain.mapped_pages] = t1
                    end
                    a1 = mem64[pas + idx * 8]
                    a2 = mem64[stack + frame.prot_s]
                    invoke iommu_hw_write_leaf_noflush_locked
                    idx += 1
                end

                // Single batched hardware IOTLB invalidation for the entire mapped range!
                a0 := dom_id
                invoke iommu_hw_flush_dom_locked
                t0 = err.OK
                mem64[stack + frame.res_s] = t0
                goto .rel

            .rollback:
                while idx ~= 0 do
                    idx -= 1
                    a0 = mem64[stack + frame.drec_s]
                    a1 = idx
                    a1 <<= typ.PAGE_SHIFT
                    a1 += base_iova
                    invoke iommu_walk_clear_leaf_locked
                end
                a0 := dom_id
                invoke iommu_hw_flush_dom_locked

            .rel:
                addr @a0, iommu_lock
                a1 = mem64[stack + frame.saved]
                a2 = lt.LOCK_RANK_VMOBJ
                invoke lck.lock_release
                r0 = mem64[stack + frame.res_s]
            .done:
            end
            ret
        end

    // iommu_domain_unmap(arg0=dom_id, arg1=iova, cpu) -> ret0=err
    // Clears leaf PTE + synchronous hardware IOTLB flush + enqueues freed IOVA for FreeList reclamation.
    // Never clobbers abi.arg5 & keeps stack_max <= 144 B (safe under dmabuf_unpin_all_locked / cb_dev_handle_fn!).
    align 4
    contract iommu_domain_unmap
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 144
        stack_net 0
    end
    iommu_domain_unmap:
        do
            let in_dom @ abi.arg0, in_iova @ abi.arg1
            let dom_id @ abi.s0, iova @ abi.s1, saved @ abi.s2, drec @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                dom_id = in_dom
                iova = in_iova
                res = err.ERR_INVAL

                t0 = iova
                t0 &= typ.PAGE_OFFSET_MASK
                if t0 ~= 0 then
                    goto .done
                end
                movi @t0, IOMMU_IOVA_MAX
                if iova >=u t0 then
                    res = err.ERR_RANGE
                    goto .done
                end

                addr @a0, iommu_lock
                a1 = lt.LOCK_RANK_VMOBJ
                invoke lck.lock_take
                saved := r0

                t0 := dom_id
                invoke iommu_domain_slot
                if t0 == 0 then
                    res = err.ERR_INVAL
                    goto .rel
                end
                drec := t0
                t1:32 = mem32[drec + IommuDomain.in_use]
                if t1:32 == 0 then
                    res = err.ERR_NOT_FOUND
                    goto .rel
                end

                a0 := drec
                a1 := iova
                invoke iommu_walk_clear_leaf_locked
                res := r0                           // remember was_mapped across IOTLB flush

                a0 := dom_id
                a1 := iova
                invoke iommu_hw_flush_va_locked

                // Return reclaimed IOVA page into coalescing pending buffer (drained on next alloc/free)
                if res ~= 0 then
                    movi @t0, IOMMU_IOVA_BASE
                    if iova >=u t0 then
                        a0 := drec
                        a1 := iova
                        a2 = typ.PAGE_SIZE
                        invoke iommu_pending_push_locked
                    end
                end
                res = err.OK

            .rel:
                addr @a0, iommu_lock
                a1 := saved
                a2 = lt.LOCK_RANK_VMOBJ
                invoke lck.lock_release
            .done:
                r0 := res
            end
            ret
        end

    // iommu_domain_unmap_range(arg0=dom_id, arg1=base_iova, arg2=page_count, cpu) -> ret0=err
    // Unmaps a contiguous range of page_count pages, flushes IOTLB ONCE, and frees the IOVA range via FreeList!
    align 4
    contract iommu_domain_unmap_range
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 288
        stack_net 0
    end
    iommu_domain_unmap_range:
        do
            let in_dom @ abi.arg0, in_iova @ abi.arg1, in_np @ abi.arg2
            let dom_id @ abi.s0, base_iova @ abi.s1, np @ abi.s2, drec @ abi.s3, idx @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(saved: u64, res_s: u64), align 16
                dom_id = in_dom
                base_iova = in_iova
                np = in_np

                if np == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                movi @t0, 0x100000
                if np >u t0 then
                    r0 = err.ERR_RANGE
                    goto .done
                end
                t0 = base_iova
                t0 &= typ.PAGE_OFFSET_MASK
                if t0 ~= 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                t0 = np
                t0 <<= typ.PAGE_SHIFT
                t1 = base_iova
                t1 += t0
                if t1 <=u base_iova then
                    r0 = err.ERR_RANGE
                    goto .done
                end
                movi @t0, IOMMU_IOVA_MAX
                if t1 >u t0 then
                    r0 = err.ERR_RANGE
                    goto .done
                end

                addr @a0, iommu_lock
                a1 = lt.LOCK_RANK_VMOBJ
                invoke lck.lock_take
                mem64[stack + frame.saved] = r0

                t0 := dom_id
                invoke iommu_domain_slot
                if t0 == 0 then
                    t1 = err.ERR_INVAL
                    mem64[stack + frame.res_s] = t1
                    goto .rel
                end
                drec := t0
                t1:32 = mem32[drec + IommuDomain.in_use]
                if t1:32 == 0 then
                    t1 = err.ERR_NOT_FOUND
                    mem64[stack + frame.res_s] = t1
                    goto .rel
                end

                // Clear all leaf PTEs in range without per-page IOTLB flushes
                idx = 0
                while idx <u np do
                    a0 := drec
                    a1 = idx
                    a1 <<= typ.PAGE_SHIFT
                    a1 += base_iova
                    invoke iommu_walk_clear_leaf_locked
                    idx += 1
                end

                // Single batched hardware IOTLB invalidation for the entire unmapped range!
                a0 := dom_id
                invoke iommu_hw_flush_dom_locked

                // Return the contiguous IOVA range to the domain FreeList
                movi @t0, IOMMU_IOVA_BASE
                if base_iova >=u t0 then
                    a0 := drec
                    invoke iommu_drain_pending_locked
                    a0 = drec
                    a0 += IommuDomain.iova_fl
                    a1 := base_iova
                    a2 = np
                    a2 <<= typ.PAGE_SHIFT
                    invoke iommu_fl_free_locked
                end

                t0 = err.OK
                mem64[stack + frame.res_s] = t0

            .rel:
                addr @a0, iommu_lock
                a1 = mem64[stack + frame.saved]
                a2 = lt.LOCK_RANK_VMOBJ
                invoke lck.lock_release
                r0 = mem64[stack + frame.res_s]
            .done:
            end
            ret
        end

    // iommu_domain_flush(arg0=dom_id, cpu) -> ret0=err
    // Performs synchronous hardware IOTLB flush for dom_id (e.g. during device quiesce/reset).
    align 4
    contract iommu_domain_flush
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 128
        stack_net 0
    end
    iommu_domain_flush:
        do
            let in_dom @ abi.arg0
            let dom_id @ abi.s0, saved @ abi.s1, res @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                dom_id = in_dom
                res = err.OK
                addr @t0, iommu_active
                t0:32 = mem32[t0]
                if t0:32 == 0 then
                    goto .done
                end
                addr @a0, iommu_lock
                a1 = lt.LOCK_RANK_VMOBJ
                invoke lck.lock_take
                saved := r0

                t0 := dom_id
                invoke iommu_domain_slot
                if t0 == 0 then
                    res = err.ERR_INVAL
                else
                    t1:32 = mem32[t0 + IommuDomain.in_use]
                    if t1:32 == 0 then
                        res = err.ERR_NOT_FOUND
                    else
                        a0 := dom_id
                        invoke iommu_hw_flush_dom_locked
                    end
                end

                addr @a0, iommu_lock
                a1 := saved
                a2 = lt.LOCK_RANK_VMOBJ
                invoke lck.lock_release
            .done:
                r0 := res
            end
            ret
        end

    // iommu_domain_destroy(arg0=dom_id, cpu) -> ret0=err
    // Detaches BDF (blocks further DMA), flushes Context/STE + IOTLB, and frees ALL domain PT pages!
    // Preserves abi.arg5 & keeps stack_max <= 208 B so cb_dev_handle_fn (320 B) stays strictly proven!
    align 4
    contract iommu_domain_destroy
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
        stack_max 208
        stack_net 0
    end
    iommu_domain_destroy:
        do
            let in_dom @ abi.arg0
            let dom_id @ abi.s0, saved @ abi.s1, drec @ abi.s2, lvl @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.arg5, align 16
                dom_id = in_dom

                addr @t0, iommu_active
                t0:32 = mem32[t0]
                if t0:32 == 0 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end

                addr @a0, iommu_lock
                a1 = lt.LOCK_RANK_VMOBJ
                invoke lck.lock_take
                saved := r0

                t0 := dom_id
                invoke iommu_domain_slot
                if t0 == 0 then
                    r0 = err.ERR_INVAL
                    goto .rel
                end
                drec := t0
                t1:32 = mem32[drec + IommuDomain.in_use]
                if t1:32 == 0 then
                    r0 = err.ERR_NOT_FOUND
                    goto .rel
                end

                // 1. Detach BDF -> blocked entry (P=0 / V=0) & flush hardware caches
                a0 := dom_id
                a1:32 = mem32[drec + IommuDomain.bdf]
                invoke iommu_hw_detach_locked

                // 2. Iterative post-order DFS over PT tree using .bss scratchpad: frees ALL PT pages & root PT!
                a0 = mem64[drec + IommuDomain.root_pt_pa]
                if a0 ~= 0 then
                    addr @a2, iommu_walk_pa
                    addr @a3, iommu_walk_idx
                    mem64[a2 + 0] = a0
                    t0 = 0
                    mem32[a3 + 0] = t0:32
                    lvl = 0
                .walk_loop:
                    // Re-materialize .bss pointers after pmm_free_order clobbers a2/a3/a4!
                    invoke iommu_hw_pt_levels
                    a4 := r0
                    a4 -= 1                         // leaf depth: 2 (3-level) or 3 (4-level)
                    addr @a2, iommu_walk_pa
                    addr @a3, iommu_walk_idx

                    t0:32 = mem32[a3 + lvl * 4]
                    if lvl == a4 then
                        // At leaf PT level: entries point to user DMA buffers, so free this PT page directly
                        a0 = mem64[a2 + lvl * 8]
                        a1 = 0
                        invoke pmm.pmm_free_order
                        if lvl == 0 then
                            goto .walk_done
                        end
                        lvl -= 1
                        goto .walk_loop
                    elseif t0 >=u 512 then
                        // Finished scanning all 512 entries of this directory page: free it
                        a0 = mem64[a2 + lvl * 8]
                        a1 = 0
                        invoke pmm.pmm_free_order
                        if lvl == 0 then
                            goto .walk_done
                        end
                        lvl -= 1
                        goto .walk_loop
                    else
                        // Advance index & descend if child PT entry is present
                        t1 = t0
                        t1 += 1
                        mem32[a3 + lvl * 4] = t1:32
                        a0 = mem64[a2 + lvl * 8]
                        movi @t1, typ.RUBY_HHDM_BASE
                        a0 += t1
                        t0 = mem64[a0 + t0 * 8]
                        t1 = t0
                        t1 &= 3
                        if t1 ~= 0 then
                            movi @t1, IOMMU_ADDR_MASK
                            t0 &= t1
                            lvl += 1
                            mem64[a2 + lvl * 8] = t0
                            t1 = 0
                            mem32[a3 + lvl * 4] = t1:32
                        end
                        goto .walk_loop
                    end
                .walk_done:
                end

                // 3. Clear domain slot (including FreeList & pending count)
                t0 = 0
                mem32[drec + IommuDomain.in_use] = t0:32
                mem32[drec + IommuDomain.domain_id] = t0:32
                mem32[drec + IommuDomain.bdf] = t0:32
                mem32[drec + IommuDomain.pending_count] = t0:32
                mem64[drec + IommuDomain.root_pt_pa] = t0
                mem64[drec + IommuDomain.mapped_pages] = t0
                mem64[drec + IommuDomain.pt_pages] = t0
                mem64[drec + IommuDomain.iova_fl + 0] = t0
                mem64[drec + IommuDomain.iova_fl + 8] = t0
                mem64[drec + IommuDomain.iova_fl + 16] = t0
                mem64[drec + IommuDomain.iova_fl + 24] = t0
                r0 = err.OK

            .rel:
                // Preserve r0 across lock_release in lvl (s3)
                lvl := r0
                addr @a0, iommu_lock
                a1 := saved
                a2 = lt.LOCK_RANK_VMOBJ
                invoke lck.lock_release
                r0 := lvl
            .done:
            end
            ret
        end

    // iommu_get_fault_count() -> ret0=hardware fault/event count
    align 4
    contract iommu_get_fault_count
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.ret0, abi.t0, abi.t1, flags
        stack_max 80
        stack_net 0
    end
    iommu_get_fault_count:
        do
            let r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, align 16
                addr @t0, iommu_active
                t0:32 = mem32[t0]
                if t0:32 == 0 then
                    r0 = 0
                    goto .done
                end
                invoke iommu_hw_fault_count
            .done:
            end
            ret
        end
end
