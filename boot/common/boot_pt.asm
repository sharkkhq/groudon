// boot/common/boot_pt.asm — Portable 4-level (48-bit, 4 KiB / 2 MiB) W^X page-table builder
// Shared identically across x86_64 and aarch64 boot adapters (M0 direct shims & M2 UEFI).

import "std/abi/gex.asm" as gex
import "std/mem.asm" as mem
import "l0/types.asm" as typ
import "l0/boot_info.asm" as bi

if_arch x86
    PT_RX_LEAF      = (1 << 0) | (1 << 8)
    PT_RO_NX_LEAF   = (1 << 0) | (1 << 8) | (1 << 63)
    PT_RW_NX_LEAF   = (1 << 0) | (1 << 1) | (1 << 8) | (1 << 63)
    PT_TRAMP_LEAF   = (1 << 0)
    PT_DEV_LEAF     = (1 << 0) | (1 << 1) | (1 << 4) | (1 << 63)
    PT_LEAF_2M_MASK = 0x81
    PT_LEAF_2M_VAL  = 0x81
    PT_SPLIT_AND    = 0xffffffffffe00f7f
    PT_SPLIT_X64    = 1
    BOOT_DUAL_ROOT  = 0
elseif_arch aarch64
    PT_RX_LEAF      = 3 | (2 << 6) | (3 << 8) | (1 << 10) | (1 << 54)
    PT_RO_NX_LEAF   = 3 | (2 << 6) | (3 << 8) | (1 << 10) | (1 << 53) | (1 << 54)
    PT_RW_NX_LEAF   = 3 | (0 << 6) | (3 << 8) | (1 << 10) | (1 << 53) | (1 << 54)
    PT_TRAMP_LEAF   = PT_RX_LEAF
    PT_DEV_LEAF     = 3 | (2 << 2) | (0 << 6) | (1 << 10) | (1 << 53) | (1 << 54)
    PT_LEAF_2M_MASK = 3
    PT_LEAF_2M_VAL  = 1
    PT_SPLIT_AND    = 0xffffffffffe00fff
    PT_SPLIT_X64    = 0
    BOOT_DUAL_ROOT  = 1
end

PT_ADDR_MASK = 0x0000fffffffff000

struct PtPool
    cur:  u64
    endp: u64
end
assert PtPool.SIZE == 16

region text
    // pt_alloc_page(arg0=pool_ptr) -> ret0=zeroed 4 KiB PA (or 0 on OOM)
    align 4
    contract pt_alloc_page
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, flags
        stack_max 16
        stack_net 0
    end
    pt_alloc_page:
        do
            let pool @ abi.arg0, cur @ abi.arg1, endp @ abi.arg2, p @ abi.ret0, psz @ abi.arg3
            cur = mem64[pool + PtPool.cur]
            endp = mem64[pool + PtPool.endp]
            if cur >=u endp then
                p = 0
                ret
            end
            psz = typ.PAGE_SIZE
            endp = cur
            endp += psz
            mem64[pool + PtPool.cur] = endp
            frame save abi.lr, align 16
                pool := cur
                cur = typ.PAGE_SIZE
                invoke mem.zero
            end
            ret
        end

    // pt_ensure_table(arg0=pool, arg1=tbl, arg2=idx) -> ret0=child_pa (or 0)
    // Allocates a child table if empty, or splits an existing 2 MiB huge/block leaf into
    // 512 x 4 KiB entries preserving physical base and attributes.
    align 4
    contract pt_ensure_table
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, flags
        stack_max 64
        stack_net 0
    end
    pt_ensure_table:
        do
            let pool @ abi.arg0, tbl @ abi.arg1, idx @ abi.arg2
            let s_tbl @ abi.s0, s_idx @ abi.s1, s_old @ abi.s2
            let ent @ abi.ret0, m @ abi.t0, tmp @ abi.arg3, step @ abi.arg4
            tmp = mem64[tbl + idx * 8]
            m = tmp
            m &= 1
            if m ~= 0 then
                movi @step, PT_LEAF_2M_MASK
                m = tmp
                m &= step
                if m ~= PT_LEAF_2M_VAL then
                    movi @m, PT_ADDR_MASK
                    ent = tmp
                    ent &= m
                    ret
                end
            else
                tmp = 0
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                s_tbl = tbl
                s_idx = idx
                s_old = tmp
                invoke pt_alloc_page
                if ent ~= 0 then
                    if s_old ~= 0 then
                        // Split existing 2 MiB huge/block leaf into 512 x 4 KiB entries
                        m = PT_SPLIT_X64
                        if m ~= 0 then
                            m = s_old
                            m &= 0x1000
                            movi @tmp, PT_SPLIT_AND
                            s_old &= tmp
                            if m ~= 0 then
                                s_old |= 0x80
                            end
                        else
                            movi @tmp, PT_SPLIT_AND
                            s_old &= tmp
                            s_old |= 2
                        end
                        tbl := ent
                        idx = 512
                        step = typ.PAGE_SIZE
                        while idx ~= 0 do
                            mem64[tbl] = s_old
                            s_old += step
                            tbl += 8
                            idx -= 1
                        end
                    end
                    m = ent
                    m |= 3
                    mem64[s_tbl + s_idx * 8] = m
                end
            end
            ret
        end

    // pt_map_range(arg0=pool, arg1=root_pa, arg2=va, arg3=pa, arg4=len, arg5=page_flags) -> ret0=0 (OK) or 1 (OOM)
    // Maps 2 MiB leaves when va/pa/rem are 2 MiB aligned and slot is empty or already a 2 MiB leaf,
    // else splits any existing 2 MiB leaf and maps 4 KiB leaves.
    align 4
    contract pt_map_range
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 144
        stack_net 0
    end
    pt_map_range:
        do
            let in_pool @ abi.arg0, in_root @ abi.arg1, in_va @ abi.arg2
            let in_pa @ abi.arg3, in_len @ abi.arg4, in_flg @ abi.arg5
            let pool @ abi.s0, root @ abi.s1, va @ abi.s2, pa @ abi.s3, rem @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, m @ abi.t0, ent @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(flg: u64), align 16
                pool = in_pool
                root = in_root
                va = in_va
                pa = in_pa
                rem = in_len
                mem64[stack + frame.flg] = in_flg

                while rem ~= 0 do
                    a0 := pool
                    a1 := root
                    a2 = va
                    a2 >>= 39
                    a2 &= 0x1ff
                    invoke pt_ensure_table
                    if r0 == 0 then
                        r0 = 1
                        goto .done
                    end
                    a1 := r0
                    a0 := pool
                    a2 = va
                    a2 >>= 30
                    a2 &= 0x1ff
                    invoke pt_ensure_table
                    if r0 == 0 then
                        r0 = 1
                        goto .done
                    end
                    a1 := r0
                    a2 = va
                    a2 >>= 21
                    a2 &= 0x1ff
                    movi @m, 0x1fffff
                    a0 = va
                    a0 |= pa
                    a0 &= m
                    if a0 == 0 then
                        movi @m, 0x200000
                        if rem >=u m then
                            ent = mem64[a1 + a2 * 8]
                            a0 = ent
                            a0 &= 1
                            if a0 == 0 then
                                goto .write_2m_leaf
                            end
                            movi @a0, PT_LEAF_2M_MASK
                            a0 &= ent
                            if a0 == PT_LEAF_2M_VAL then
                                goto .write_2m_leaf
                            end
                            goto .map_4k
                        .write_2m_leaf:
                            ent = mem64[stack + frame.flg]
                            if_arch x86
                                or @ent, 0x80
                            elseif_arch aarch64
                                and @ent, @ent, -3
                            end
                            ent |= pa
                            mem64[a1 + a2 * 8] = ent
                            va += m
                            pa += m
                            rem -= m
                            continue
                        end
                    end
                .map_4k:
                    a0 := pool
                    invoke pt_ensure_table
                    if r0 == 0 then
                        r0 = 1
                        goto .done
                    end
                    a2 = va
                    a2 >>= 12
                    a2 &= 0x1ff
                    movi @m, PT_ADDR_MASK
                    ent = pa
                    ent &= m
                    m = mem64[stack + frame.flg]
                    ent |= m
                    mem64[r0 + a2 * 8] = ent
                    m = typ.PAGE_SIZE
                    va += m
                    pa += m
                    if rem <=u m then
                        rem = 0
                    else
                        rem -= m
                    end
                end
                r0 = 0
            .done:
            end
            ret
        end

    // pt_build_boot_tables(arg0=pool, arg1=mmap, arg2=cnt, arg3=gex_ptr, arg4=kphys, arg5=tramp_pa)
    // Allocates root PT(s), maps RAM-only HHDM, W^X kernel + RO/NX aliases, and 1-page identity trampoline.
    // Returns (ret0=root_hi [PML4 / TTBR1], ret1=root_lo [PML4 / TTBR0]), or (0, 0) on OOM.
    align 4
    contract pt_build_boot_tables
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    pt_build_boot_tables:
        do
            let in_pool @ abi.arg0, in_mmap @ abi.arg1, in_cnt @ abi.arg2
            let in_gex @ abi.arg3, in_kphys @ abi.arg4, in_tramp @ abi.arg5
            let pool @ abi.s0, root_hi @ abi.s1, cur @ abi.s2, rem @ abi.s3, hhdm @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let a4 @ abi.arg4, a5 @ abi.arg5, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(gex_p: u64, kphys: u64, tramp: u64, root_lo: u64, seg_pa: u64, seg_len: u64, hflg: u64), align 16
                pool = in_pool
                cur = in_mmap
                rem = in_cnt
                mem64[stack + frame.gex_p] = in_gex
                mem64[stack + frame.kphys] = in_kphys
                mem64[stack + frame.tramp] = in_tramp
                movi @hhdm, typ.RUBY_HHDM_BASE

                a0 := pool
                invoke pt_alloc_page
                if r0 == 0 then
                    r1 = 0
                    goto .done
                end
                root_hi := r0
                mem64[stack + frame.root_lo] = r0
                a0 = BOOT_DUAL_ROOT
                if a0 ~= 0 then
                    a0 := pool
                    invoke pt_alloc_page
                    if r0 == 0 then
                        r1 = 0
                        goto .done
                    end
                    mem64[stack + frame.root_lo] = r0
                end

                // 1. RAM-only HHDM (USABLE, ACPI_RECLAIM, BOOT_RECLAIM; kernel mapped below)
                while rem ~= 0 do
                    t0:32 = mem32[cur + bi.RubyMemRegion.kind]
                    match t0
                    when bi.MEM_REGION_USABLE, bi.MEM_REGION_ACPI_RECLAIM, bi.MEM_REGION_BOOT_RECLAIM then
                        a0 := pool
                        a1 := root_hi
                        a3 = mem64[cur + bi.RubyMemRegion.base]
                        a4 = mem64[cur + bi.RubyMemRegion.len]
                        a2 = a3
                        movi @t0, typ.PAGE_MASK
                        a3 &= t0
                        a4 += a2
                        a4 += typ.PAGE_OFFSET_MASK
                        a4 &= t0
                        a4 -= a3
                        a2 = a3
                        a2 += hhdm
                        movi @a5, PT_RW_NX_LEAF
                        invoke pt_map_range
                        if r0 ~= 0 then
                            goto .oom
                        end
                    end
                    cur += bi.RubyMemRegion.SIZE
                    rem -= 1
                end

                // 2. Strict W^X higher-half kernel + W^X-safe HHDM aliases
                cur = mem64[stack + frame.gex_p]
                rem = mem8[cur + gex.GexHeader.seg_count]
                cur += gex.GexHeader.SIZE
                while rem ~= 0 do
                    a3 = mem64[cur + gex.GexSegment.vaddr_rva]
                    movi @a2, typ.RUBY_KERNEL_VBASE
                    a2 += a3
                    t0 = mem64[stack + frame.kphys]
                    a3 += t0
                    a4 = mem64[cur + gex.GexSegment.mem_size]
                    mem64[stack + frame.seg_pa] = a3
                    mem64[stack + frame.seg_len] = a4
                    t0 = mem8[cur + gex.GexSegment.kind]
                    match t0
                    when gex.SEG_RX then
                        movi @a5, PT_RX_LEAF
                        movi @t1, PT_RO_NX_LEAF
                    when gex.SEG_RW then
                        movi @a5, PT_RW_NX_LEAF
                        movi @t1, PT_RW_NX_LEAF
                    else
                        movi @a5, PT_RO_NX_LEAF
                        movi @t1, PT_RO_NX_LEAF
                    end
                    mem64[stack + frame.hflg] = t1
                    a0 := pool
                    a1 := root_hi
                    invoke pt_map_range
                    if r0 ~= 0 then
                        goto .oom
                    end
                    a0 := pool
                    a1 := root_hi
                    a3 = mem64[stack + frame.seg_pa]
                    a2 = a3
                    a2 += hhdm
                    a4 = mem64[stack + frame.seg_len]
                    a5 = mem64[stack + frame.hflg]
                    invoke pt_map_range
                    if r0 ~= 0 then
                        goto .oom
                    end
                    cur += gex.GexSegment.SIZE
                    rem -= 1
                end

                // 3. Single 4 KiB identity handoff trampoline (RX)
                a0 := pool
                a1 = mem64[stack + frame.root_lo]
                a2 = mem64[stack + frame.tramp]
                a3 := a2
                a4 = typ.PAGE_SIZE
                movi @a5, PT_TRAMP_LEAF
                invoke pt_map_range
                if r0 ~= 0 then
                    goto .oom
                end

                r0 := root_hi
                r1 = mem64[stack + frame.root_lo]
                goto .done
            .oom:
                r0 = 0
                r1 = 0
            .done:
            end
            ret
        end

    // boot_finalize_info(arg0=boot_info, arg1=kphys, arg2=ksize, arg3=mmap_phys, arg4=mmap_cnt)
    align 4
    contract boot_finalize_info
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
        outputs   none
        clobbers  abi.t0, flags
        stack_max 0
        stack_net 0
    end
    boot_finalize_info:
        do
            let info @ abi.arg0, kphys @ abi.arg1, ksize @ abi.arg2, mphys @ abi.arg3, mcnt @ abi.arg4
            let t0 @ abi.t0
            movi @t0, bi.RUBY_BOOT_MAGIC
            mem64[info + bi.RubyBootInfo.magic] = t0
            t0 = bi.RUBY_BOOT_VERSION
            mem32[info + bi.RubyBootInfo.version] = t0:32
            t0 = bi.RubyBootInfo.SIZE
            mem32[info + bi.RubyBootInfo.size] = t0:32
            movi @t0, typ.RUBY_HHDM_BASE
            mem64[info + bi.RubyBootInfo.hhdm_base] = t0
            mem64[info + bi.RubyBootInfo.kernel_phys_base] = kphys
            movi @t0, typ.RUBY_KERNEL_VBASE
            mem64[info + bi.RubyBootInfo.kernel_virt_base] = t0
            mem64[info + bi.RubyBootInfo.kernel_size] = ksize
            mem64[info + bi.RubyBootInfo.mmap_phys] = mphys
            mem32[info + bi.RubyBootInfo.mmap_count] = mcnt:32
            t0 = bi.RubyMemRegion.SIZE
            mem32[info + bi.RubyBootInfo.mmap_entry_size] = t0:32
            ret
        end

    // boot_inject_fault(arg0=boot_info_pa, arg1=boot_va, arg2=mmap_pa, arg3=fault_id) -> ret0=boot_va
    align 4
    contract boot_inject_fault
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0
        clobbers  abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    boot_inject_fault:
        do
            let info @ abi.arg0, bva @ abi.arg1, mmap @ abi.arg2, fid @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0
            match fid
            when 1 then
                movi @t0, 0xdeadbeef
                mem64[info + bi.RubyBootInfo.magic] = t0
            when 2 then
                t0 = 99
                mem32[info + bi.RubyBootInfo.version] = t0:32
            when 3 then
                t0 = mem64[mmap + bi.RubyMemRegion.base]
                mem64[mmap + bi.RubyMemRegion.SIZE + bi.RubyMemRegion.base] = t0
            when 4 then
                movi @t0, typ.RUBY_HHDM_LIMIT
                mem64[mmap + bi.RubyMemRegion.base] = t0
                t0 = typ.PAGE_SIZE
                mem64[mmap + bi.RubyMemRegion.len] = t0
                t0 = bi.MEM_REGION_USABLE
                mem32[mmap + bi.RubyMemRegion.kind] = t0:32
            when 5 then
                t0 = 0
                mem64[info + bi.RubyBootInfo.rsdp_phys] = t0
                mem64[info + bi.RubyBootInfo.dtb_phys] = t0
            when 6 then
                r0 = 0x1000
                ret
            end
            r0 := bva
            ret
        end
end
