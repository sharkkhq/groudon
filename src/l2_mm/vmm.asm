// src/l2_mm/vmm.asm — L2 MM: Canonical 4-level W^X VMM, RAM-only HHDM, VM_GUARD_BOTH & G3 PTE auditor
// Spec: docs/spec/03-memory-and-vmm.md §1–§5, 09-bringup-milestones-and-verification.md §1

import "std/mem.asm" as mem
import "l0/errors.asm" as err
import "l0/types.asm" as typ
import "l0/boot_info.asm" as bi
import "l0/mm_types.asm" as mm
import "l0/lock_types.asm" as lt
import "l1/tlb.asm" as tlb
import "l1/lock.asm" as lck

if_arch x86
    VMM_RX_LEAF     = (1 << 0) | (1 << 8)                                 // P | G
    VMM_RX_NG_LEAF  = (1 << 0)                                            // P (non-global RX, for AP tramp)
    VMM_RO_NX_LEAF  = (1 << 0) | (1 << 8) | (1 << 63)                     // P | G | NX
    VMM_RO_NG_LEAF  = (1 << 0) | (1 << 63)                                // P | NX (non-global RO, for fw/temp)
    VMM_RW_NX_LEAF  = (1 << 0) | (1 << 1) | (1 << 8) | (1 << 63)          // P | W | G | NX
    VMM_UC_LEAF     = (1 << 0) | (1 << 1) | (1 << 4) | (1 << 63)          // P | W | PCD(PAT2=UC) | NX
    VMM_WC_LEAF     = (1 << 0) | (1 << 1) | (1 << 3) | (1 << 63)          // P | W | PWT(PAT1=WC) | NX
    VMM_USER_TABLE  = (1 << 0) | (1 << 1) | (1 << 2)                      // P | W | U/S
    VMM_USER_RX     = (1 << 0) | (1 << 2)                                 // P | U/S (nG, exec)
    VMM_USER_RO     = (1 << 0) | (1 << 2) | (1 << 63)                     // P | U/S | NX (nG)
    VMM_USER_RW     = (1 << 0) | (1 << 1) | (1 << 2) | (1 << 63)          // P | W | U/S | NX (nG)
    VMM_USER_RO_UC  = (1 << 0) | (1 << 2) | (1 << 4) | (1 << 63)          // P | U/S | PCD(PAT2=UC) | NX
    VMM_USER_RW_UC  = (1 << 0) | (1 << 1) | (1 << 2) | (1 << 4) | (1 << 63) // P | W | U/S | PCD(PAT2=UC) | NX
    VMM_USER_RO_WC  = (1 << 0) | (1 << 2) | (1 << 3) | (1 << 63)          // P | U/S | PWT(PAT1=WC) | NX
    VMM_USER_RW_WC  = (1 << 0) | (1 << 1) | (1 << 2) | (1 << 3) | (1 << 63) // P | W | U/S | PWT(PAT1=WC) | NX
    L4_KERN_START   = 256
    L4_HHDM_START   = 272
    L4_HHDM_END     = 400
    VMM_HAS_PML4_0  = 1
    VMM_HUGE_MASK   = 0x80
    VMM_HUGE_VAL    = 0x80
    VMM_SPLIT_AND   = 0xfff0000000000f7f
    VMM_SPLIT_OR    = 0
    VMM_NEEDS_BBM   = 0
elseif_arch aarch64
    // Attr0=WB(0<<2), Attr1=NC/WC(1<<2), Attr2=Device/UC(2<<2), AP_RW=0<<6, AP_RO=2<<6, SH_IS=3<<8, AF=1<<10, PXN=1<<53, UXN=1<<54, PAGE=3
    VMM_RX_LEAF     = 3 | (2 << 6) | (3 << 8) | (1 << 10) | (1 << 54)
    VMM_RX_NG_LEAF  = VMM_RX_LEAF
    VMM_RO_NX_LEAF  = 3 | (2 << 6) | (3 << 8) | (1 << 10) | (1 << 53) | (1 << 54)
    VMM_RO_NG_LEAF  = VMM_RO_NX_LEAF
    VMM_RW_NX_LEAF  = 3 | (0 << 6) | (3 << 8) | (1 << 10) | (1 << 53) | (1 << 54)
    VMM_UC_LEAF     = 3 | (2 << 2) | (0 << 6) | (1 << 10) | (1 << 53) | (1 << 54)
    VMM_WC_LEAF     = 3 | (1 << 2) | (0 << 6) | (3 << 8) | (1 << 10) | (1 << 53) | (1 << 54)
    VMM_USER_TABLE  = 3
    VMM_USER_RX     = 3 | (3 << 6) | (3 << 8) | (1 << 10) | (1 << 11) | (1 << 53)
    VMM_USER_RO     = 3 | (3 << 6) | (3 << 8) | (1 << 10) | (1 << 11) | (1 << 53) | (1 << 54)
    VMM_USER_RW     = 3 | (1 << 6) | (3 << 8) | (1 << 10) | (1 << 11) | (1 << 53) | (1 << 54)
    VMM_USER_RO_UC  = 3 | (2 << 2) | (3 << 6) | (1 << 10) | (1 << 11) | (1 << 53) | (1 << 54)
    VMM_USER_RW_UC  = 3 | (2 << 2) | (1 << 6) | (1 << 10) | (1 << 11) | (1 << 53) | (1 << 54)
    VMM_USER_RO_WC  = 3 | (1 << 2) | (3 << 6) | (3 << 8) | (1 << 10) | (1 << 11) | (1 << 53) | (1 << 54)
    VMM_USER_RW_WC  = 3 | (1 << 2) | (1 << 6) | (3 << 8) | (1 << 10) | (1 << 11) | (1 << 53) | (1 << 54)
    L4_KERN_START   = 0
    L4_HHDM_START   = 272
    L4_HHDM_END     = 400
    VMM_HAS_PML4_0  = 0
    VMM_HUGE_MASK   = 2
    VMM_HUGE_VAL    = 0
    VMM_SPLIT_AND   = 0xfff0000000000fff
    VMM_SPLIT_OR    = 2
    VMM_NEEDS_BBM   = 1
end

VMM_KERN_TABLE      = 3
VMM_ADDR_MASK       = 0x0000fffffffff000
VMM_HUGE_ADDR_MASK  = 0x0000ffffffe00000
VMM_PT_CACHE_CAP    = 2048

region bss, nobits, align=16
    vmm_lock:           reserve u8[lt.SpinLock.SIZE]
    vmm_kern_root_pa:   reserve u64
    vmm_bump_cur:       reserve u64
    vmm_bump_end:       reserve u64
    vmm_mmio_cursor:    reserve u64
    vmm_fw_cursor:      reserve u64
    vmm_rx_pages:       reserve u64
    vmm_ro_pages:       reserve u64
    vmm_pt_cache:       reserve u64[VMM_PT_CACHE_CAP]
    vmm_pt_cache_len:   reserve u64
end

region text
    // vmm_alloc_pt_page() -> ret0=zeroed 4 KiB PA (or 0 on OOM)
    // Draws from supplied runtime PT cache first, else boot bump window (during vmm_init_kernel).
    align 4
    contract vmm_alloc_pt_page
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, flags
        stack_max 16
        stack_net 0
    end
    vmm_alloc_pt_page:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, n @ abi.arg2, va @ abi.arg3
            let pa @ abi.ret0, t0 @ abi.t0

            addr @a1, vmm_pt_cache_len
            n = mem64[a1]
            if n ~= 0 then
                n -= 1
                mem64[a1] = n
                addr @a1, vmm_pt_cache
                pa = mem64[a1 + n * 8]
            else
                addr @a1, vmm_bump_cur
                pa = mem64[a1]
                addr @va, vmm_bump_end
                n = mem64[va]
                if pa >=u n then
                    pa = 0
                    ret
                end
                t0 = typ.PAGE_SIZE
                va = pa
                va += t0
                if va >u n then
                    pa = 0
                    ret
                end
                mem64[a1] = va
            end

            // Zero 4 KiB page via HHDM using std/mem.zero (returns dst = hhdm + pa)
            frame save abi.lr, align 16
                movi @t0, typ.RUBY_HHDM_BASE
                a0 := pa
                a0 += t0
                a1 = typ.PAGE_SIZE
                invoke mem.zero
                movi @t0, typ.RUBY_HHDM_BASE
                pa -= t0
            end
            ret
        end

    // vmm_supply_pt_page(arg0=pa, cpu) -> ret0=OK(0), ERR_AGAIN if cache full, or ERR_INVAL
    // Takes vmm_lock to eliminate SMP races on vmm_pt_cache / vmm_pt_cache_len.
    align 4
    contract vmm_supply_pt_page
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    vmm_supply_pt_page:
        do
            let in_pa @ abi.arg0
            let pa @ abi.s0, saved @ abi.s1, res @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            t0 = in_pa
            t0 &= typ.PAGE_OFFSET_MASK
            if t0 ~= 0 then
                r0 = err.ERR_INVAL
                ret
            end
            t0 = in_pa
            t0 >>= 48
            if t0 ~= 0 then
                r0 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                pa = in_pa
                addr @a0, vmm_lock
                a1 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_take
                saved := r0

                addr @t0, vmm_pt_cache_len
                t1 = mem64[t0]
                if t1 >=u VMM_PT_CACHE_CAP then
                    res = err.ERR_AGAIN
                else
                    addr @a0, vmm_pt_cache
                    mem64[a0 + t1 * 8] = pa
                    t1 += 1
                    mem64[t0] = t1
                    res = err.OK
                end

                addr @a0, vmm_lock
                a1 := saved
                a2 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_release
                r0 := res
            end
            ret
        end

    // vmm_ensure_table(arg0=tbl_pa, arg1=idx, arg2=tbl_flags, arg3=va_for_bbm) -> ret0=child_pa (or 0 on OOM)
    // Shared across kernel (VMM_KERN_TABLE) and user (VMM_USER_TABLE) page tables.
    // Safely splits an existing 2 MiB huge/block leaf into 512 equivalent 4 KiB leaves before publishing L2 table pointer
    // (using ARMv8 Break-Before-Make + TLBI VAAE1IS on live aarch64 splits!).
    align 4
    contract vmm_ensure_table
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    vmm_ensure_table:
        do
            let tbl_pa @ abi.arg0, idx @ abi.arg1, tflg @ abi.arg2, in_bbm_va @ abi.arg3
            let s_tbl @ abi.s0, s_idx @ abi.s1, s_flg @ abi.s2, s_raw @ abi.s3, s_ent @ abi.s4
            let va @ abi.arg3, raw @ abi.arg4, ent @ abi.ret0, m @ abi.t0, t1 @ abi.t1

            movi @t1, typ.RUBY_HHDM_BASE
            t1 += tbl_pa
            raw = mem64[t1 + idx * 8]
            m = raw
            m &= 1
            if m ~= 0 then
                // Distinguish an existing child table from a 2 MiB huge/block leaf
                m = raw
                m &= VMM_HUGE_MASK
                if m ~= VMM_HUGE_VAL then
                    movi @m, VMM_ADDR_MASK
                    ent = raw
                    ent &= m
                    ret
                end
                // Split 2 MiB huge/block leaf into 512 equivalent 4 KiB leaves before publishing L2 table pointer
                frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(bbm_va: u64), align 16
                    s_tbl = tbl_pa
                    s_idx = idx
                    s_flg = tflg
                    s_raw = raw
                    mem64[stack + frame.bbm_va] = in_bbm_va
                    invoke vmm_alloc_pt_page
                    s_ent := ent
                    if s_ent ~= 0 then
                        movi @m, VMM_HUGE_ADDR_MASK
                        tbl_pa = s_raw
                        tbl_pa &= m                     // 2 MiB aligned physical base (clears x86_64 bit 12 PAT)
                        movi @raw, VMM_SPLIT_AND
                        raw &= s_raw
                        movi @m, VMM_SPLIT_OR
                        raw |= m
                        if_arch x86
                            test @s_raw, (1 << 12)      // Preserve x86_64 2 MiB PAT (bit 12) -> 4 KiB PAT (bit 7)
                            jz .x64_split_nopat
                            or @raw, 0x80
                        .x64_split_nopat:
                        elseif_arch aarch64
                        end
                        movi @va, typ.RUBY_HHDM_BASE
                        va += s_ent
                        idx = 0
                        while idx <u 512 do
                            m = tbl_pa
                            m |= raw
                            mem64[va + idx * 8] = m
                            movi @m, typ.PAGE_SIZE
                            tbl_pa += m
                            idx += 1
                        end
                        movi @va, typ.RUBY_HHDM_BASE
                        va += s_tbl
                        if_arch x86
                            sfence
                        elseif_arch aarch64
                            dsb ishst
                        end
                        t1 = VMM_NEEDS_BBM
                        if t1 ~= 0 then
                            // ARMv8 Break-Before-Make (BBM) for live 2 MiB -> 4 KiB L2 table replacement
                            raw = mem64[stack + frame.bbm_va]
                            if raw ~= 0 then
                                // Guard against self-unmapping the L2 table page if it shared the same 2 MiB HHDM block
                                movi @t1, 0xffffffffffe00000
                                m = va
                                m &= t1
                                t1 &= raw
                                if m ~= t1 then
                                    m = 0
                                    mem64[va + s_idx * 8] = m
                                    if_arch aarch64
                                        dsb ishst
                                        ubfx @m, @raw, 12, 44
                                        tlbi vaae1is, @m
                                        dsb ish
                                        isb
                                    elseif_arch x86
                                    end
                                    m = s_ent
                                    m |= s_flg
                                    mem64[va + s_idx * 8] = m
                                    if_arch aarch64
                                        dsb ishst
                                        isb
                                    elseif_arch x86
                                    end
                                else
                                    m = s_ent
                                    m |= s_flg
                                    mem64[va + s_idx * 8] = m
                                    if_arch aarch64
                                        dsb ishst
                                        ubfx @m, @raw, 12, 44
                                        tlbi vaae1is, @m
                                        dsb ish
                                        isb
                                    elseif_arch x86
                                    end
                                end
                            else
                                m = s_ent
                                m |= s_flg
                                mem64[va + s_idx * 8] = m
                                if_arch aarch64
                                    dsb ishst
                                    isb
                                elseif_arch x86
                                end
                            end
                        else
                            m = s_ent
                            m |= s_flg
                            mem64[va + s_idx * 8] = m
                        end
                    end
                    ent := s_ent
                end
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                s_tbl = tbl_pa
                s_idx = idx
                s_flg = tflg
                invoke vmm_alloc_pt_page
                if ent ~= 0 then
                    movi @va, typ.RUBY_HHDM_BASE
                    va += s_tbl
                    m = ent
                    m |= s_flg
                    mem64[va + s_idx * 8] = m
                end
            end
            ret
        end

    // vmm_map_raw(arg0=root_pa, arg1=va, arg2=pa, arg3=len, arg4=page_flags) -> ret0=OK(0) or ERR_OOM
    align 4
    contract vmm_map_raw
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 176
        stack_net 0
    end
    vmm_map_raw:
        do
            let in_root @ abi.arg0, in_va @ abi.arg1, in_pa @ abi.arg2, in_len @ abi.arg3, in_flg @ abi.arg4
            let root @ abi.s0, va @ abi.s1, pa @ abi.s2, rem @ abi.s3, flg @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, tbl_va @ abi.arg2, l2_pa @ abi.arg5, r0 @ abi.ret0, m @ abi.t0, ent @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                root = in_root
                va = in_va
                pa = in_pa
                rem = in_len
                flg = in_flg

                while rem ~= 0 do
                    // Walk L4 -> L3 -> L2
                    a0 := root
                    a1 = va
                    a1 >>= 39
                    a1 &= 0x1ff
                    a2 = VMM_KERN_TABLE
                    a3 := va
                    invoke vmm_ensure_table
                    if r0 == 0 then
                        r0 = err.ERR_OOM
                        goto .done
                    end
                    a0 := r0
                    a1 = va
                    a1 >>= 30
                    a1 &= 0x1ff
                    a2 = VMM_KERN_TABLE
                    a3 := va
                    invoke vmm_ensure_table
                    if r0 == 0 then
                        r0 = err.ERR_OOM
                        goto .done
                    end
                    l2_pa := r0

                    // Try 2 MiB leaf when aligned & rem >= 2 MiB & slot empty (x86_64 only;
                    // on aarch64 VMM_NEEDS_BBM != 0 maps at 4 KiB granularity like Linux rodata=full
                    // so runtime vmm_hhdm_set_ro never performs a live SMP 2 MiB -> 4 KiB BBM split).
                    a1 = va
                    a1 >>= 21
                    a1 &= 0x1ff
                    m = VMM_NEEDS_BBM
                    if m == 0 then
                        movi @m, 0x1fffff
                        a0 = va
                        a0 |= pa
                        a0 &= m
                        if a0 == 0 then
                            movi @m, 0x200000
                            if rem >=u m then
                                movi @tbl_va, typ.RUBY_HHDM_BASE
                                tbl_va += l2_pa
                                ent = mem64[tbl_va + a1 * 8]
                                ent &= 1
                                if ent == 0 then
                                    ent = flg
                                    if_arch x86
                                        or @ent, 0x80
                                    elseif_arch aarch64
                                        and @ent, @ent, -3
                                    end
                                    ent |= pa
                                    mem64[tbl_va + a1 * 8] = ent
                                    va += m
                                    pa += m
                                    rem -= m
                                    continue
                                end
                            end
                        end
                    end

                    // Descend L2 -> L1 & install 4 KiB leaf
                    a0 := l2_pa
                    a2 = VMM_KERN_TABLE
                    a3 := va
                    invoke vmm_ensure_table
                    if r0 == 0 then
                        r0 = err.ERR_OOM
                        goto .done
                    end
                    movi @tbl_va, typ.RUBY_HHDM_BASE
                    tbl_va += r0
                    a1 = va
                    a1 >>= 12
                    a1 &= 0x1ff
                    movi @m, VMM_ADDR_MASK
                    ent = pa
                    ent &= m
                    ent |= flg
                    mem64[tbl_va + a1 * 8] = ent
                    m = typ.PAGE_SIZE
                    va += m
                    pa += m
                    if rem <=u m then
                        rem = 0
                    else
                        rem -= m
                    end
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    // vmm_walk_4l(arg0=root_pa, arg1=va) -> (ret0=leaf_pte_va [0 if unmapped], ret1=is_2m_leaf)
    // Shared 4-level page-table walker for vmm_is_mapped_4k, vmm_unmap_page, and vmm_unmap_user_page.
    align 4
    contract vmm_walk_4l
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    vmm_walk_4l:
        do
            let tbl @ abi.arg0, va_cur @ abi.arg1, hhdm @ abi.arg2, amask @ abi.arg3
            let lvl @ abi.arg4, idx @ abi.arg5, ent @ abi.t0, tmp @ abi.t1
            let r0 @ abi.ret0, r1 @ abi.ret1

            movi @hhdm, typ.RUBY_HHDM_BASE
            movi @amask, VMM_ADDR_MASK
            tbl += hhdm
            va_cur <<= 16
            lvl = 0
            while lvl <u 4 do
                idx = va_cur
                idx >>= 55
                va_cur <<= 9
                idx <<= 3
                tbl += idx
                ent = mem64[tbl]
                tmp = ent
                tmp &= 1
                if tmp == 0 then
                    r0 = 0
                    r1 = 0
                    ret
                end
                if lvl == 3 then
                    r0 := tbl
                    r1 = 0
                    ret
                end
                if lvl == 2 then
                    tmp = ent
                    tmp &= VMM_HUGE_MASK
                    if tmp == VMM_HUGE_VAL then
                        r0 := tbl
                        r1 = 1
                        ret
                    end
                end
                tbl = ent
                tbl &= amask
                tbl += hhdm
                lvl += 1
            end
            r0 = 0
            r1 = 0
            ret
        end

    // vmm_is_mapped_4k(arg0=root_pa, arg1=va) -> ret0=1 if leaf mapped else 0
    align 4
    contract vmm_is_mapped_4k
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 16
        stack_net 0
    end
    vmm_is_mapped_4k:
        do
            let r0 @ abi.ret0
            frame save abi.lr, align 16
                invoke vmm_walk_4l
                if r0 ~= 0 then
                    r0 = 1
                end
            end
            ret
        end

    // vmm_validate_leaf(arg0=va, arg1=pa, arg2=prot, arg3=mem_attr, arg4=is_user) -> (ret0=leaf_flags, ret1=err)
    // Shared alignment + PA < 2^48 + strict W^X + canonical/domain VA bounds + exact prot/attr validation.
    align 4
    contract vmm_validate_leaf
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
        outputs   abi.ret0, abi.ret1
        clobbers  abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    vmm_validate_leaf:
        do
            let va @ abi.arg0, pa @ abi.arg1, prot @ abi.arg2, attr @ abi.arg3, is_user @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            t0 = va
            t0 |= pa
            t0 &= typ.PAGE_OFFSET_MASK
            if t0 ~= 0 then
                goto .inval
            end
            // Reject physical addresses >= (1 << 48)
            t0 = pa
            t0 >>= 48
            if t0 ~= 0 then
                goto .inval
            end
            // Reject zero prot, unknown prot bits, or W|X
            if prot == 0 then
                goto .inval
            end
            t0 = prot
            t0 &= ~(mm.VM_PROT_READ | mm.VM_PROT_WRITE | mm.VM_PROT_EXEC)
            if t0 ~= 0 then
                goto .inval
            end
            t0 = prot
            t0 &= mm.VM_PROT_WRITE | mm.VM_PROT_EXEC
            if t0 == mm.VM_PROT_WRITE | mm.VM_PROT_EXEC then
                goto .inval
            end

            if is_user ~= 0 then
                // Reject kernel/non-canonical VA and null-guard VA
                movi @t0, typ.USER_NULL_GUARD_END
                if va <u t0 then
                    goto .inval
                end
                movi @t0, typ.SYSPAGE_VA
                if va == t0 then
                    if prot ~= mm.VM_PROT_READ then
                        goto .inval
                    end
                    if attr ~= typ.MEM_ATTR_WB then
                        goto .inval
                    end
                else
                    movi @t0, typ.USER_SPACE_END
                    if va >=u t0 then
                        goto .inval
                    end
                end
                if attr >u typ.MEM_ATTR_UC then
                    goto .inval
                end
                if attr == typ.MEM_ATTR_UC then
                    if prot == mm.VM_PROT_READ | mm.VM_PROT_WRITE then
                        movi @t1, VMM_USER_RW_UC
                    elseif prot == mm.VM_PROT_READ then
                        movi @t1, VMM_USER_RO_UC
                    else
                        goto .inval
                    end
                elseif attr == typ.MEM_ATTR_WC then
                    if prot == mm.VM_PROT_READ | mm.VM_PROT_WRITE then
                        movi @t1, VMM_USER_RW_WC
                    elseif prot == mm.VM_PROT_READ then
                        movi @t1, VMM_USER_RO_WC
                    else
                        goto .inval
                    end
                elseif prot == mm.VM_PROT_READ | mm.VM_PROT_EXEC then
                    movi @t1, VMM_USER_RX
                elseif prot == mm.VM_PROT_READ | mm.VM_PROT_WRITE then
                    movi @t1, VMM_USER_RW
                elseif prot == mm.VM_PROT_READ then
                    movi @t1, VMM_USER_RO
                else
                    goto .inval
                end
            else
                // Reject user or non-canonical VA passed to kernel vmm_map_page (must be canonical higher-half)
                movi @t0, 0xffff800000000000
                if va <u t0 then
                    goto .inval
                end
                if attr >u typ.MEM_ATTR_UC then
                    goto .inval
                end
                if attr == typ.MEM_ATTR_UC then
                    if prot == mm.VM_PROT_READ | mm.VM_PROT_WRITE then
                        movi @t1, VMM_UC_LEAF
                    elseif prot == mm.VM_PROT_READ then
                        movi @t1, VMM_UC_LEAF
                    else
                        goto .inval
                    end
                elseif attr == typ.MEM_ATTR_WC then
                    if prot == mm.VM_PROT_READ | mm.VM_PROT_WRITE then
                        movi @t1, VMM_WC_LEAF
                    elseif prot == mm.VM_PROT_READ then
                        movi @t1, VMM_WC_LEAF
                    else
                        goto .inval
                    end
                elseif prot == mm.VM_PROT_READ | mm.VM_PROT_EXEC then
                    movi @t1, VMM_RX_LEAF
                elseif prot == mm.VM_PROT_READ | mm.VM_PROT_WRITE then
                    movi @t1, VMM_RW_NX_LEAF
                elseif prot == mm.VM_PROT_READ then
                    movi @t1, VMM_RO_NX_LEAF
                else
                    goto .inval
                end
            end
            r0 := t1
            r1 = err.OK
            ret
        .inval:
            r0 = 0
            r1 = err.ERR_INVAL
            ret
        end

    // vmm_init_kernel(arg0=boot_va, arg1=bump_base, arg2=bump_end, arg3=rx_bytes, arg4=ro_bytes)
    // Builds canonical 4-level kernel page tables:
    //   - RAM-only HHDM (< 64 TiB), with RO+NX HHDM aliases for kernel RX/RO pages
    //   - Strict W^X kernel image at 0xffffffff80000000
    //   - Pre-allocated upper-half L3 PDPT roots on x86_64 (PML4[256..511])
    //   - Sparse PageFrame[] at 0xffffd00000000000 covering only Direct-Mappable RAM spans
    //   - Early UART fixmap at 0xffffc80000000000 (if MMIO UART)
    //   - Unmaps 1-page boot identity trampoline via tlb_switch_kernel_root
    // Returns (ret0=bump_used_end, ret1=err)
    align 4
    contract vmm_init_kernel
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 320
        stack_net 0
    end
    vmm_init_kernel:
        do
            let in_boot @ abi.arg0, in_bb @ abi.arg1, in_be @ abi.arg2
            let in_rx @ abi.arg3, in_ro @ abi.arg4
            let boot @ abi.s0, root @ abi.s1, cur @ abi.s2, cnt @ abi.s3, kphys @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(rx_sz: u64, ro_sz: u64, rw_sz: u64, pf_va: u64, pf_end: u64), align 16
                boot = in_boot
                mem64[stack + frame.rx_sz] = in_rx
                mem64[stack + frame.ro_sz] = in_ro

                // Save rx/ro page counts for live G3 PTE alias auditor
                addr @t0, vmm_rx_pages
                t1 = in_rx
                t1 >>= typ.PAGE_SHIFT
                mem64[t0] = t1
                addr @t0, vmm_ro_pages
                t1 = in_ro
                t1 >>= typ.PAGE_SHIFT
                mem64[t0] = t1

                // Initialize VMM lock, bump window, MMIO cursor, and temp firmware RO cursor
                addr @a0, vmm_lock
                invoke lck.lock_init
                addr @t0, vmm_bump_cur
                mem64[t0] = in_bb
                addr @t0, vmm_bump_end
                mem64[t0] = in_be
                addr @t0, vmm_pt_cache_len
                t1 = 0
                mem64[t0] = t1
                movi @t1, typ.RUBY_MMIO_BASE
                a0 = typ.PAGE_SIZE
                t1 += a0
                addr @t0, vmm_mmio_cursor
                mem64[t0] = t1
                movi @t1, typ.RUBY_VMALLOC_BASE
                addr @t0, vmm_fw_cursor
                mem64[t0] = t1

                // Allocate canonical L4 root
                invoke vmm_alloc_pt_page
                if r0 == 0 then
                    r1 = err.ERR_OOM
                    goto .done
                end
                root := r0
                addr @t0, vmm_kern_root_pa
                mem64[t0] = root

                // On x86_64: pre-allocate & pin all 256 upper-half L3 PDPT roots (PML4[256..511])
                // (prevents cross-process PML4 sync races per spec 03 §1)
                t0 = VMM_HAS_PML4_0
                if t0 ~= 0 then
                    cnt = 256
                    while cnt <u 512 do
                        a0 := root
                        a1 := cnt
                        a2 = VMM_KERN_TABLE
                        a3 = 0
                        invoke vmm_ensure_table
                        if r0 == 0 then
                            r1 = err.ERR_OOM
                            goto .done
                        end
                        cnt += 1
                    end
                end

                // 1. Map RAM-only HHDM for USABLE(1), ACPI_RECLAIM(3), BOOT_RECLAIM(6) as RW+NX
                cur = mem64[boot + bi.RubyBootInfo.mmap_phys]
                movi @t0, typ.RUBY_HHDM_BASE
                cur += t0
                cnt:32 = mem32[boot + bi.RubyBootInfo.mmap_count]

                while cnt ~= 0 do
                    t0:32 = mem32[cur + bi.RubyMemRegion.kind]
                    match t0
                    when bi.MEM_REGION_USABLE, bi.MEM_REGION_ACPI_RECLAIM, bi.MEM_REGION_BOOT_RECLAIM then
                        a2 = mem64[cur + bi.RubyMemRegion.base]
                        a3 = mem64[cur + bi.RubyMemRegion.len]
                        a1 = a2
                        movi @t0, typ.PAGE_MASK
                        a2 &= t0
                        a3 += a1
                        a3 += typ.PAGE_OFFSET_MASK
                        a3 &= t0
                        a3 -= a2
                        movi @a1, typ.RUBY_HHDM_BASE
                        a1 += a2
                        a0 := root
                        movi @a4, VMM_RW_NX_LEAF
                        invoke vmm_map_raw
                        if r0 ~= err.OK then
                            goto .map_err
                        end
                    end
                    cur += bi.RubyMemRegion.SIZE
                    cnt -= 1
                end

                // 2. Map Strict W^X Kernel Image (RX, RO+NX, RW+NX) + W^X-safe HHDM kernel aliases
                kphys = mem64[boot + bi.RubyBootInfo.kernel_phys_base]
                t0 = mem64[boot + bi.RubyBootInfo.kernel_size]
                t1 = mem64[stack + frame.rx_sz]
                t0 -= t1
                t1 = mem64[stack + frame.ro_sz]
                t0 -= t1
                mem64[stack + frame.rw_sz] = t0

                // SEG_RX: higher-half RX + HHDM RO+NX
                a0 := root
                movi @a1, typ.RUBY_KERNEL_VBASE
                a2 := kphys
                a3 = mem64[stack + frame.rx_sz]
                movi @a4, VMM_RX_LEAF
                invoke vmm_map_raw
                if r0 ~= err.OK then
                    goto .map_err
                end
                a0 := root
                movi @a1, typ.RUBY_HHDM_BASE
                a1 += kphys
                a2 := kphys
                a3 = mem64[stack + frame.rx_sz]
                movi @a4, VMM_RO_NX_LEAF
                invoke vmm_map_raw
                if r0 ~= err.OK then
                    goto .map_err
                end

                // SEG_RO: higher-half RO+NX + HHDM RO+NX
                t0 = mem64[stack + frame.rx_sz]
                a0 := root
                movi @a1, typ.RUBY_KERNEL_VBASE
                a1 += t0
                a2 = kphys
                a2 += t0
                a3 = mem64[stack + frame.ro_sz]
                movi @a4, VMM_RO_NX_LEAF
                invoke vmm_map_raw
                if r0 ~= err.OK then
                    goto .map_err
                end
                t0 = mem64[stack + frame.rx_sz]
                a0 := root
                a2 = kphys
                a2 += t0
                movi @a1, typ.RUBY_HHDM_BASE
                a1 += a2
                a3 = mem64[stack + frame.ro_sz]
                movi @a4, VMM_RO_NX_LEAF
                invoke vmm_map_raw
                if r0 ~= err.OK then
                    goto .map_err
                end

                // SEG_RW: higher-half RW+NX + HHDM RW+NX
                t0 = mem64[stack + frame.rx_sz]
                t1 = mem64[stack + frame.ro_sz]
                t0 += t1
                a0 := root
                movi @a1, typ.RUBY_KERNEL_VBASE
                a1 += t0
                a2 = kphys
                a2 += t0
                a3 = mem64[stack + frame.rw_sz]
                movi @a4, VMM_RW_NX_LEAF
                invoke vmm_map_raw
                if r0 ~= err.OK then
                    goto .map_err
                end
                t0 = mem64[stack + frame.rx_sz]
                t1 = mem64[stack + frame.ro_sz]
                t0 += t1
                a0 := root
                a2 = kphys
                a2 += t0
                movi @a1, typ.RUBY_HHDM_BASE
                a1 += a2
                a3 = mem64[stack + frame.rw_sz]
                movi @a4, VMM_RW_NX_LEAF
                invoke vmm_map_raw
                if r0 ~= err.OK then
                    goto .map_err
                end

                // 3. Preserve early MMIO UART fixmap at RUBY_EARLY_UART_VA (Device/UC) if needed
                t0:32 = mem32[boot + bi.RubyBootInfo.uart_kind]
                match t0
                when bi.UART_KIND_PL011, bi.UART_KIND_NS16550_MMIO then
                    a0 := root
                    movi @a1, typ.RUBY_EARLY_UART_VA
                    a2 = mem64[boot + bi.RubyBootInfo.uart_addr]
                    movi @t0, typ.PAGE_MASK
                    a2 &= t0
                    a3 = typ.PAGE_SIZE
                    movi @a4, VMM_UC_LEAF
                    invoke vmm_map_raw
                    if r0 ~= err.OK then
                        goto .map_err
                    end
                end

                // 4. Map sparse PageFrame[] at 0xffffd00000000000 ONLY for Direct-Mappable RAM spans
                cur = mem64[boot + bi.RubyBootInfo.mmap_phys]
                movi @t0, typ.RUBY_HHDM_BASE
                cur += t0
                cnt:32 = mem32[boot + bi.RubyBootInfo.mmap_count]

                while cnt ~= 0 do
                    t0:32 = mem32[cur + bi.RubyMemRegion.kind]
                    match t0
                    when bi.MEM_REGION_USABLE, bi.MEM_REGION_ACPI_RECLAIM, bi.MEM_REGION_BOOT_RECLAIM, bi.MEM_REGION_KERNEL_IMAGE then
                        a0 = mem64[cur + bi.RubyMemRegion.base]
                        a1 = mem64[cur + bi.RubyMemRegion.len]
                        a1 += a0
                        // Compute PageFrame VA range [pf_va, pf_end) rounded to 4 KiB pages
                        a0 >>= typ.PAGE_SHIFT
                        a0 <<= 5                            // * 32
                        movi @t0, typ.RUBY_PAGEFRAME_BASE
                        a0 += t0
                        movi @t1, typ.PAGE_MASK
                        a0 &= t1
                        mem64[stack + frame.pf_va] = a0

                        a1 += typ.PAGE_OFFSET_MASK
                        a1 >>= typ.PAGE_SHIFT
                        a1 <<= 5
                        a1 += t0
                        a1 += typ.PAGE_OFFSET_MASK
                        a1 &= t1
                        mem64[stack + frame.pf_end] = a1

                        while a0 <u a1 do
                            a0 := root
                            a1 = mem64[stack + frame.pf_va]
                            invoke vmm_is_mapped_4k
                            if r0 == 0 then
                                invoke vmm_alloc_pt_page
                                if r0 == 0 then
                                    r1 = err.ERR_OOM
                                    goto .done
                                end
                                a2 := r0
                                a0 := root
                                a1 = mem64[stack + frame.pf_va]
                                a3 = typ.PAGE_SIZE
                                movi @a4, VMM_RW_NX_LEAF
                                invoke vmm_map_raw
                                if r0 ~= err.OK then
                                    goto .map_err
                                end
                            end
                            a0 = mem64[stack + frame.pf_va]
                            t0 = typ.PAGE_SIZE
                            a0 += t0
                            mem64[stack + frame.pf_va] = a0
                            a1 = mem64[stack + frame.pf_end]
                        end
                    end
                    cur += bi.RubyMemRegion.SIZE
                    cnt -= 1
                end

                // 5. Atomically activate canonical kernel page tables & unmap boot identity trampoline!
                a0 := root
                invoke tlb.tlb_switch_kernel_root

                // Freeze bump allocator (subsequent PT allocs come strictly from PMM via vmm_supply_pt_page)
                addr @t0, vmm_bump_cur
                r0 = mem64[t0]
                addr @t0, vmm_bump_end
                mem64[t0] = r0
                r1 = err.OK
                goto .done
            .map_err:
                r1 := r0
                r0 = 0
            .done:
            end
            ret
        end

    // vmm_get_kern_root_pa() -> ret0=vmm_kern_root_pa
    align 4
    contract vmm_get_kern_root_pa
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.ret0
        stack_max 0
        stack_net 0
    end
    vmm_get_kern_root_pa:
        do
            let p @ abi.arg0, r0 @ abi.ret0
            addr @p, vmm_kern_root_pa
            r0 = mem64[p]
            ret
        end

    // vmm_get_idle_root_pa() -> ret0=vmm_kern_root_pa (x86_64) or 0 (aarch64 EPD0=1)
    align 4
    contract vmm_get_idle_root_pa
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.ret0
        stack_max 0
        stack_net 0
    end
    vmm_get_idle_root_pa:
        do
            let p @ abi.arg0, r0 @ abi.ret0
            if_arch x86
                lea @p, [rip + vmm_kern_root_pa]
                mov @r0, [@p]
            elseif_arch aarch64
                mov @r0, 0
            end
            ret
        end

    // vmm_map_page(arg0=va, arg1=pa, arg2=prot, arg3=mem_attr, cpu) -> ret0=OK(0) or ERR_INVAL/ERR_OOM
    // Strict W^X: rejects VM_PROT_WRITE | VM_PROT_EXEC with ERR_INVAL before touching any PTE!
    align 4
    contract vmm_map_page
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    vmm_map_page:
        do
            let in_va @ abi.arg0, in_pa @ abi.arg1
            let va @ abi.s0, pa @ abi.s1, flg @ abi.s2, saved @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                va = in_va
                pa = in_pa
                a4 = 0
                invoke vmm_validate_leaf
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                flg := r0

                addr @a0, vmm_lock
                a1 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_take
                saved := r0

                addr @t0, vmm_kern_root_pa
                a0 = mem64[t0]
                a1 := va
                a2 := pa
                a3 = typ.PAGE_SIZE
                a4 := flg
                invoke vmm_map_raw
                res := r0
                if res == err.OK then
                    a0 := va
                    invoke tlb.tlb_flush_page
                end

                addr @a0, vmm_lock
                a1 := saved
                a2 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_release
                r0 := res
            .done:
            end
            ret
        end

    // vmm_unmap_page(arg0=va, cpu) -> ret0=OK(0) or ERR_OOM
    // Clears a 4 KiB PTE in vmm_kern_root_pa (splitting a 2 MiB leaf safely if encountered) and flushes local TLB.
    align 4
    contract vmm_unmap_page
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 176
        stack_net 0
    end
    vmm_unmap_page:
        do
            let in_va @ abi.arg0
            let va @ abi.s0, saved @ abi.s1, res @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                va = in_va
                res = err.OK
                addr @a0, vmm_lock
                a1 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_take
                saved := r0

                addr @a0, vmm_kern_root_pa
                a0 = mem64[a0]
                a1 := va
                invoke vmm_walk_4l
                if r0 ~= 0 then
                    if r1 == 0 then
                        t0 = 0
                        mem64[r0] = t0
                        a0 := va
                        invoke tlb.tlb_flush_page
                    else
                        // Encountered 2 MiB leaf at r0 (&L2[idx]): split into 512 4 KiB leaves (with BBM) & clear target 4 KiB PTE
                        movi @t0, typ.RUBY_HHDM_BASE
                        a0 := r0
                        a0 -= t0
                        movi @t0, typ.PAGE_MASK
                        a0 &= t0                        // l2_pa
                        a1 = va
                        a1 >>= 21
                        a1 &= 0x1ff                     // l2_idx
                        a2 = VMM_KERN_TABLE
                        a3 := va
                        invoke vmm_ensure_table
                        if r0 == 0 then
                            res = err.ERR_OOM
                        else
                            movi @t0, typ.RUBY_HHDM_BASE
                            t0 += r0
                            t1 = va
                            t1 >>= 12
                            t1 &= 0x1ff
                            a2 = 0
                            mem64[t0 + t1 * 8] = a2
                            a0 := va
                            invoke tlb.tlb_flush_page
                        end
                    end
                end

                addr @a0, vmm_lock
                a1 := saved
                a2 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_release
                r0 := res
            end
            ret
        end

    // vmm_map_cursor(arg0=cursor_ptr, arg1=pa, arg2=len, arg3=leaf_flags, arg4=limit_va, cpu) -> (ret0=va, ret1=err)
    // Shared bump-cursor mapper for vmm_map_fw_ro & vmm_map_mmio with wraparound & upper-bound enforcement.
    align 4
    contract vmm_map_cursor
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 272
        stack_net 0
    end
    vmm_map_cursor:
        do
            let in_cur @ abi.arg0, in_pa @ abi.arg1, in_len @ abi.arg2, in_flg @ abi.arg3, in_lim @ abi.arg4
            let pa @ abi.s0, alen @ abi.s1, va_base @ abi.s2, off @ abi.s3, flg @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(cur_p: u64, saved: u64, lim: u64), align 16
                mem64[stack + frame.cur_p] = in_cur
                mem64[stack + frame.lim] = in_lim
                flg = in_flg
                off = in_pa
                off &= typ.PAGE_OFFSET_MASK
                movi @t0, typ.PAGE_MASK
                pa = in_pa
                pa &= t0
                alen = in_len
                alen += off
                if alen <u in_len then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end
                t1 = alen
                alen += typ.PAGE_OFFSET_MASK
                if alen <u t1 then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end
                alen &= t0
                if alen == 0 then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end

                addr @a0, vmm_lock
                a1 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_take
                mem64[stack + frame.saved] = r0

                t0 = mem64[stack + frame.cur_p]
                va_base = mem64[t0]
                a0 = va_base
                a0 += alen
                t1 = mem64[stack + frame.lim]
                if a0 <u va_base then
                    pa = err.ERR_OOM
                    goto .rel
                end
                if a0 >=u t1 then
                    pa = err.ERR_OOM
                    goto .rel
                end
                mem64[t0] = a0

                addr @t0, vmm_kern_root_pa
                a0 = mem64[t0]
                a1 := va_base
                a2 := pa
                a3 := alen
                a4 := flg
                invoke vmm_map_raw
                pa := r0

            .rel:
                addr @a0, vmm_lock
                a1 = mem64[stack + frame.saved]
                a2 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_release

                if pa ~= err.OK then
                    r0 = 0
                    r1 := pa
                else
                    r0 = va_base
                    r0 += off
                    r1 = err.OK
                end
            .done:
            end
            ret
        end

    // vmm_map_fw_ro(arg0=pa, arg1=len, cpu) -> (ret0=va, ret1=err)
    // Temporarily maps firmware tables (even in PVH RESERVED / ACPI_NVS) as RO+NX outside HHDM.
    align 4
    contract vmm_map_fw_ro
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 288
        stack_net 0
    end
    vmm_map_fw_ro:
        do
            let in_pa @ abi.arg0, in_len @ abi.arg1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1

            if in_len == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            frame save abi.lr, align 16
                a2 := in_len
                a1 := in_pa
                addr @a0, vmm_fw_cursor
                movi @a3, VMM_RO_NG_LEAF
                movi @a4, typ.RUBY_KSTACK_BASE
                invoke vmm_map_cursor
            end
            ret
        end

    // vmm_unmap_fw_ro(arg0=va, arg1=len, cpu) — unmaps pages previously mapped by vmm_map_fw_ro
    align 4
    contract vmm_unmap_fw_ro
        inputs    abi.arg0, abi.arg1, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 224
        stack_net 0
    end
    vmm_unmap_fw_ro:
        do
            let in_va @ abi.arg0, in_len @ abi.arg1
            let cur @ abi.s0, end_va @ abi.s1, a0 @ abi.arg0, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, align 16
                movi @t0, typ.PAGE_MASK
                cur = in_va
                cur &= t0
                end_va = in_va
                end_va += in_len
                end_va += typ.PAGE_OFFSET_MASK
                end_va &= t0
                while cur <u end_va do
                    a0 := cur
                    invoke vmm_unmap_page
                    t0 = typ.PAGE_SIZE
                    cur += t0
                end
            end
            ret
        end

    // vmm_map_low_tramp(arg0=pa, cpu) -> ret0=OK(0) or ERR_OOM
    // Maps 1 identity page VA=pa -> PA=pa as non-global RX for x86_64 AP SIPI bootstrap (clears on teardown!).
    align 4
    contract vmm_map_low_tramp
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    vmm_map_low_tramp:
        do
            let in_pa @ abi.arg0
            let pa @ abi.s0, saved @ abi.s1, res @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                pa = in_pa
                addr @a0, vmm_lock
                a1 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_take
                saved := r0

                addr @t0, vmm_kern_root_pa
                a0 = mem64[t0]
                a1 := pa
                a2 := pa
                a3 = typ.PAGE_SIZE
                movi @a4, VMM_RX_NG_LEAF
                invoke vmm_map_raw
                res := r0
                if res == err.OK then
                    a0 := pa
                    invoke tlb.tlb_flush_page
                end

                addr @a0, vmm_lock
                a1 := saved
                a2 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_release
                r0 := res
            end
            ret
        end

    // vmm_unmap_low_tramp(cpu) — clears PML4[0] on x86_64 & reloads CR3 so G3 audit sees PML4[0] == 0
    align 4
    contract vmm_unmap_low_tramp
        inputs    cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    vmm_unmap_low_tramp:
        do
            let saved @ abi.s0, a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, align 16
                addr @a0, vmm_lock
                a1 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_take
                saved := r0

                t0 = VMM_HAS_PML4_0
                if t0 ~= 0 then
                    addr @a0, vmm_kern_root_pa
                    a1 = mem64[a0]
                    movi @t0, typ.RUBY_HHDM_BASE
                    a0 = a1
                    a0 += t0
                    t0 = 0
                    mem64[a0] = t0                          // Clear PML4[0] completely
                    a0 := a1
                    invoke tlb.tlb_switch_kernel_root
                end

                addr @a0, vmm_lock
                a1 := saved
                a2 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_release
            end
            ret
        end

    // vmm_map_mmio(arg0=pa, arg1=len, arg2=mem_attr, cpu) -> (ret0=va, ret1=err)
    align 4
    contract vmm_map_mmio
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 288
        stack_net 0
    end
    vmm_map_mmio:
        do
            let in_pa @ abi.arg0, in_len @ abi.arg1, in_attr @ abi.arg2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1

            if in_len == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if in_attr == typ.MEM_ATTR_WB then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, align 16
                if in_attr == typ.MEM_ATTR_WC then
                    movi @a3, VMM_WC_LEAF
                else
                    movi @a3, VMM_UC_LEAF
                end
                a2 := in_len
                a1 := in_pa
                addr @a0, vmm_mmio_cursor
                movi @a4, typ.RUBY_PAGEFRAME_BASE
                invoke vmm_map_cursor
            end
            ret
        end

    // vmm_map_kstack_slot(arg0=slot_idx, arg1=pa0, arg2=pa1, arg3=pa2, arg4=pa3, cpu) -> (ret0=stack_top_va, ret1=err)
    // Maps 16 KiB RW+NX stack inside 64 KiB VM_GUARD_BOTH slot (4 KiB low guard + 16 KiB stack + 44 KiB high guard).
    align 4
    contract vmm_map_kstack_slot
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 320
        stack_net 0
    end
    vmm_map_kstack_slot:
        do
            let in_slot @ abi.arg0, in_p0 @ abi.arg1, in_p1 @ abi.arg2, in_p2 @ abi.arg3, in_p3 @ abi.arg4
            let base_va @ abi.s0, i @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, locals(pas: u64[4]), align 16
                mem64[stack + frame.pas + 0] = in_p0
                mem64[stack + frame.pas + 8] = in_p1
                mem64[stack + frame.pas + 16] = in_p2
                mem64[stack + frame.pas + 24] = in_p3

                // base_va = RUBY_KSTACK_BASE + slot_idx * 64 KiB + 4 KiB (skipping bottom 4 KiB guard)
                movi @base_va, typ.RUBY_KSTACK_BASE
                t0 = in_slot
                t0 <<= 16
                base_va += t0
                t0 = mm.KSTACK_GUARD_LOW_BYTES
                base_va += t0

                // Map 4 pages RW+NX
                i = 0
                while i <u 4 do
                    a0 := base_va
                    addr_stack @t0, frame.pas
                    a1 = mem64[t0 + i * 8]
                    a2 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                    a3 = typ.MEM_ATTR_WB
                    invoke vmm_map_page
                    if r0 ~= err.OK then
                        r1 := r0
                        r0 = 0
                        goto .done
                    end
                    t0 = typ.PAGE_SIZE
                    base_va += t0
                    i += 1
                end
                r0 := base_va
                r1 = err.OK
            .done:
            end
            ret
        end

    // vmm_check_ram_range(arg0=boot_va, arg1=pa, arg2=len) -> ret0=1 if ENTIRE [pa, pa+len) is covered by Direct-Mappable RAM else 0
    align 4
    contract vmm_check_ram_pa
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    vmm_check_ram_pa:
        do
            let boot @ abi.arg0, pa @ abi.arg1, end_pa @ abi.arg2, cur @ abi.arg3
            let cnt @ abi.arg4, ebase @ abi.arg5, r0 @ abi.ret0, t0 @ abi.t0

            end_pa += pa
            cur = mem64[boot + bi.RubyBootInfo.mmap_phys]
            movi @t0, typ.RUBY_HHDM_BASE
            cur += t0
            cnt:32 = mem32[boot + bi.RubyBootInfo.mmap_count]

            // Sorted mmap: advance pa across contiguous Direct-Mappable RAM entries until pa >= end_pa
            while cnt ~= 0 do
                t0:32 = mem32[cur + bi.RubyMemRegion.kind]
                match t0
                when bi.MEM_REGION_USABLE, bi.MEM_REGION_ACPI_RECLAIM, bi.MEM_REGION_BOOT_RECLAIM, bi.MEM_REGION_KERNEL_IMAGE then
                    ebase = mem64[cur + bi.RubyMemRegion.base]
                    t0 = mem64[cur + bi.RubyMemRegion.len]
                    t0 += ebase
                    movi @r0, typ.PAGE_MASK
                    ebase &= r0
                    t0 += typ.PAGE_OFFSET_MASK
                    t0 &= r0
                    if pa >=u ebase then
                        if pa <u t0 then
                            pa = t0
                            if pa >=u end_pa then
                                r0 = 1
                                ret
                            end
                        end
                    end
                end
                cur += bi.RubyMemRegion.SIZE
                cnt -= 1
            end
            r0 = 0
            ret
        end

    // vmm_audit_wx_and_hhdm(arg0=boot_va) -> ret0=OK(0) or ERR_INVAL
    // Live G3 runtime PTE walker over active kernel root:
    //   1. Zero W&&X leaves anywhere in kernel/user tables
    //   2. Zero non-RAM PAs mapped inside HHDM [0xffff880000000000, 0xffffc80000000000)
    //   3. Kernel RX/RO HHDM aliases are strictly non-writable (RO+NX)
    //   4. Boot 1-page identity trampoline (PML4[0] on x86_64) is unmapped
    align 4
    contract vmm_audit_wx_and_hhdm
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
    vmm_audit_wx_and_hhdm:
        do
            let in_boot @ abi.arg0
            let boot @ abi.s0, hhdm @ abi.s1, l4_va @ abi.s2, i4 @ abi.s3, i3 @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, ent @ abi.arg2, l3_va @ abi.arg3
            let l2_va @ abi.arg4, l1_va @ abi.arg5, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(i2: u64, i1: u64, l3_s: u64, l2_s: u64, l1_s: u64, k_rxro_lo: u64, k_rxro_hi: u64), align 16
                boot = in_boot
                movi @hhdm, typ.RUBY_HHDM_BASE

                // Compute kernel RX+RO PA range [kphys, kphys + (rx_pages + ro_pages) * 4K)
                a0 = mem64[boot + bi.RubyBootInfo.kernel_phys_base]
                mem64[stack + frame.k_rxro_lo] = a0
                addr @t0, vmm_rx_pages
                a1 = mem64[t0]
                addr @t0, vmm_ro_pages
                t1 = mem64[t0]
                a1 += t1
                a1 <<= typ.PAGE_SHIFT
                a0 += a1
                mem64[stack + frame.k_rxro_hi] = a0

                invoke tlb.tlb_read_kernel_root
                l4_va = r0
                l4_va += hhdm

                // Check x86_64 identity trampoline PML4[0] is unmapped
                if_arch x86
                    mov @ent, qword [@l4_va]
                    test @ent, 1
                    jnz .audit_fail_x64
                    jmp .l4_start
                .audit_fail_x64:
                    mov @r0, err.ERR_INVAL
                    jmp .done_raw
                .l4_start:
                elseif_arch aarch64
                end

                // Walk upper-half kernel L4 entries (256..511 on x86_64 PML4; 0..511 on aarch64 TTBR1_EL1)
                i4 = L4_KERN_START
                while i4 <u 512 do
                    ent = mem64[l4_va + i4 * 8]
                    t0 = ent
                    t0 &= 1
                    if t0 == 0 then
                        goto .next_i4
                    end
                    movi @t0, VMM_ADDR_MASK
                    l3_va = ent
                    l3_va &= t0
                    l3_va += hhdm
                    mem64[stack + frame.l3_s] = l3_va

                    i3 = 0
                    while i3 <u 512 do
                        l3_va = mem64[stack + frame.l3_s]
                        ent = mem64[l3_va + i3 * 8]
                        t0 = ent
                        t0 &= 1
                        if t0 == 0 then
                            goto .next_i3
                        end
                        movi @t0, VMM_ADDR_MASK
                        l2_va = ent
                        l2_va &= t0
                        l2_va += hhdm
                        mem64[stack + frame.l2_s] = l2_va

                        t0 = 0
                        mem64[stack + frame.i2] = t0
                        while t0 <u 512 do
                            l2_va = mem64[stack + frame.l2_s]
                            ent = mem64[l2_va + t0 * 8]
                            t1 = ent
                            t1 &= 1
                            if t1 == 0 then
                                goto .next_i2
                            end
                            // Check if L2 entry is a 2 MiB leaf
                            t1 = ent
                            t1 &= VMM_HUGE_MASK
                            if t1 == VMM_HUGE_VAL then
                                // Check W&&X on 2 MiB leaf
                                if_arch x86
                                    test @ent, 2
                                    jz .wx2m_ok
                                    bt @ent, 63
                                    jc .wx2m_ok
                                    mov @r0, err.ERR_INVAL
                                    jmp .done_raw
                                .wx2m_ok:
                                elseif_arch aarch64
                                    tst @ent, (2 << 6)  // AP[2]=1 -> RO
                                    b.ne .wx2m_ok
                                    tst @ent, (1 << 53) // PXN=1 -> NX
                                    b.ne .wx2m_ok
                                    mov @r0, err.ERR_INVAL
                                    b .done_raw
                                .wx2m_ok:
                                end
                                // If inside HHDM (L4_HHDM_START..L4_HHDM_END), verify ENTIRE 2 MiB leaf is Direct-Mappable RAM
                                if i4 >=u L4_HHDM_START then
                                    if i4 <u L4_HHDM_END then
                                        movi @t1, VMM_HUGE_ADDR_MASK
                                        a1 = ent
                                        a1 &= t1
                                        movi @ent, 0x200000
                                        a0 := boot
                                        invoke vmm_check_ram_pa
                                        if r0 == 0 then
                                            r0 = err.ERR_INVAL
                                            goto .done
                                        end
                                    end
                                end
                                goto .next_i2
                            end

                            // L2 table -> walk L1[0..511]
                            movi @t1, VMM_ADDR_MASK
                            l1_va = ent
                            l1_va &= t1
                            l1_va += hhdm
                            mem64[stack + frame.l1_s] = l1_va
                            t1 = 0
                            mem64[stack + frame.i1] = t1
                            while t1 <u 512 do
                                l1_va = mem64[stack + frame.l1_s]
                                ent = mem64[l1_va + t1 * 8]
                                a0 = ent
                                a0 &= 1
                                if a0 == 0 then
                                    goto .next_i1
                                end
                                // Check W&&X on 4 KiB leaf
                                if_arch x86
                                    test @ent, 2
                                    jz .wx4k_ok
                                    bt @ent, 63
                                    jc .wx4k_ok
                                    mov @r0, err.ERR_INVAL
                                    jmp .done_raw
                                .wx4k_ok:
                                elseif_arch aarch64
                                    tst @ent, (2 << 6)
                                    b.ne .wx4k_ok
                                    tst @ent, (1 << 53)
                                    b.ne .wx4k_ok
                                    mov @r0, err.ERR_INVAL
                                    b .done_raw
                                .wx4k_ok:
                                end
                                // If inside HHDM (L4_HHDM_START..L4_HHDM_END), check RAM-only AND RO alias for kernel RX/RO
                                if i4 >=u L4_HHDM_START then
                                    if i4 <u L4_HHDM_END then
                                        movi @t0, VMM_ADDR_MASK
                                        a1 = ent
                                        a1 &= t0
                                        // Check kernel RX/RO alias is strictly RO!
                                        t0 = mem64[stack + frame.k_rxro_lo]
                                        if a1 >=u t0 then
                                            t0 = mem64[stack + frame.k_rxro_hi]
                                            if a1 <u t0 then
                                                if_arch x86
                                                    test @ent, 2
                                                    jz .alias_ok
                                                    mov @r0, err.ERR_INVAL
                                                    jmp .done_raw
                                                .alias_ok:
                                                elseif_arch aarch64
                                                    tst @ent, (2 << 6)
                                                    b.ne .alias_ok
                                                    mov @r0, err.ERR_INVAL
                                                    b .done_raw
                                                .alias_ok:
                                                end
                                            end
                                        end
                                        ent = typ.PAGE_SIZE
                                        a0 := boot
                                        invoke vmm_check_ram_pa
                                        if r0 == 0 then
                                            r0 = err.ERR_INVAL
                                            goto .done
                                        end
                                    end
                                end
                            .next_i1:
                                t1 = mem64[stack + frame.i1]
                                t1 += 1
                                mem64[stack + frame.i1] = t1
                            end
                        .next_i2:
                            t0 = mem64[stack + frame.i2]
                            t0 += 1
                            mem64[stack + frame.i2] = t0
                        end
                    .next_i3:
                        i3 += 1
                    end
                .next_i4:
                    i4 += 1
                end
                r0 = err.OK
            .done:
            .done_raw:
            end
            ret
        end

    // vmm_pt_cache_count() -> ret0=cached PT page count
    align 4
    contract vmm_pt_cache_count
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.ret0
        stack_max 0
        stack_net 0
    end
    vmm_pt_cache_count:
        do
            let p @ abi.arg0, r0 @ abi.ret0
            addr @p, vmm_pt_cache_len
            r0 = mem64[p]
            ret
        end

    // vmm_create_user_root(arg0=root_pa, cpu) -> ret0=OK(0)
    // Zeroes 4 KiB user root and on x86_64 clones canonical upper-half PML4[256..511].
    align 4
    contract vmm_create_user_root
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 32
        stack_net 0
    end
    vmm_create_user_root:
        do
            let in_root @ abi.arg0, dst @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, align 16
                movi @dst, typ.RUBY_HHDM_BASE
                dst += in_root
                a0 := dst
                a1 = typ.PAGE_SIZE
                invoke mem.zero

                t0 = VMM_HAS_PML4_0
                if t0 ~= 0 then
                    a0 = dst
                    a0 += 2048
                    addr @t0, vmm_kern_root_pa
                    a1 = mem64[t0]
                    movi @t0, typ.RUBY_HHDM_BASE
                    a1 += t0
                    a1 += 2048
                    a2 = 2048
                    invoke mem.copy
                end
                r0 = err.OK
            end
            ret
        end

    // vmm_map_user_page_attr(arg0=root_pa, arg1=va, arg2=pa, arg3=prot, arg4=mem_attr, cpu) -> ret0=OK or ERR_INVAL/ERR_OOM
    // Strict W^X + user-canonical enforcement + nG=1 + PXN=1 + U/S on every level; rejects VM_PROT_EXEC on UC/WC!
    align 4
    contract vmm_map_user_page_attr
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    vmm_map_user_page_attr:
        do
            let in_root @ abi.arg0, in_va @ abi.arg1, in_pa @ abi.arg2, in_prot @ abi.arg3, in_attr @ abi.arg4
            let tbl @ abi.s0, va @ abi.s1, pa @ abi.s2, flg @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(va_cur: u64, lvl: u64), align 16
                tbl = in_root
                va = in_va
                pa = in_pa
                a0 := in_va
                a1 := in_pa
                a2 := in_prot
                a3 := in_attr
                a4 = 1
                invoke vmm_validate_leaf
                if r1 ~= err.OK then
                    r0 := r1
                    goto .u_done
                end
                flg := r0

                addr @a0, vmm_lock
                a1 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_take
                saved := r0

                t0 = va
                t0 <<= 16
                mem64[stack + frame.va_cur] = t0
                t0 = 0
                mem64[stack + frame.lvl] = t0
                while t0 <u 3 do
                    a0 := tbl
                    a1 = mem64[stack + frame.va_cur]
                    t1 = a1
                    t1 <<= 9
                    mem64[stack + frame.va_cur] = t1
                    a1 >>= 55
                    a2 = VMM_USER_TABLE
                    a3 := va
                    invoke vmm_ensure_table
                    if r0 == 0 then
                        r0 = err.ERR_OOM
                        goto .u_rel
                    end
                    tbl := r0
                    t0 = mem64[stack + frame.lvl]
                    t0 += 1
                    mem64[stack + frame.lvl] = t0
                end
                movi @t0, typ.RUBY_HHDM_BASE
                t0 += tbl
                t1 = va
                t1 >>= 12
                t1 &= 0x1ff
                movi @a3, VMM_ADDR_MASK
                a2 = pa
                a2 &= a3
                a2 |= flg
                mem64[t0 + t1 * 8] = a2
                if_arch aarch64
                    dsb ishst
                elseif_arch x86
                end
                r0 = err.OK
            .u_rel:
                pa := r0
                addr @a0, vmm_lock
                a1 := saved
                a2 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_release
                r0 := pa
            .u_done:
            end
            ret
        end

    // vmm_map_user_page(arg0=root_pa, arg1=va, arg2=pa, arg3=prot, cpu) -> ret0=OK or ERR_INVAL/ERR_OOM
    // Delegates to vmm_map_user_page_attr with MEM_ATTR_WB.
    align 4
    contract vmm_map_user_page
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 288
        stack_net 0
    end
    vmm_map_user_page:
        do
            let a4 @ abi.arg4
            frame save abi.lr, align 16
                a4 = typ.MEM_ATTR_WB
                invoke vmm_map_user_page_attr
            end
            ret
        end

    // vmm_unmap_user_page(arg0=root_pa, arg1=va, cpu) -> ret0=old_pa (0 if not mapped)
    align 4
    contract vmm_unmap_user_page
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 128
        stack_net 0
    end
    vmm_unmap_user_page:
        do
            let in_root @ abi.arg0, in_va @ abi.arg1
            let root @ abi.s0, va @ abi.s1, saved @ abi.s2, old_pa @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                root = in_root
                va = in_va
                old_pa = 0

                addr @a0, vmm_lock
                a1 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_take
                saved := r0

                a0 := root
                a1 := va
                invoke vmm_walk_4l
                if r0 ~= 0 then
                    if r1 == 0 then
                        old_pa = mem64[r0]
                        movi @t0, VMM_ADDR_MASK
                        old_pa &= t0
                        t0 = 0
                        mem64[r0] = t0
                        a0 := va
                        invoke tlb.tlb_flush_page
                    end
                end

                addr @a0, vmm_lock
                a1 := saved
                a2 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_release
                r0 := old_pa
            end
            ret
        end

    // vmm_hhdm_set_ro(arg0=pa, arg1=make_ro, cpu) -> ret0=OK(0)
    // Downgrades HHDM alias of `pa` to RO+NX when sealing a VmObj for exec (make_ro=1),
    // or restores RW+NX on teardown (make_ro=0). Caller triggers global TLB shootdown.
    align 4
    contract vmm_hhdm_set_ro
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    vmm_hhdm_set_ro:
        do
            let in_pa @ abi.arg0, in_ro @ abi.arg1
            let pa @ abi.s0, flg @ abi.s1, saved @ abi.s2, res @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                pa = in_pa
                if in_ro ~= 0 then
                    movi @flg, VMM_RO_NX_LEAF
                else
                    movi @flg, VMM_RW_NX_LEAF
                end

                addr @a0, vmm_lock
                a1 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_take
                saved := r0

                addr @t0, vmm_kern_root_pa
                a0 = mem64[t0]
                movi @a1, typ.RUBY_HHDM_BASE
                a1 += pa
                a2 := pa
                a3 = typ.PAGE_SIZE
                a4 := flg
                invoke vmm_map_raw
                res := r0
                if res == err.OK then
                    movi @a0, typ.RUBY_HHDM_BASE
                    a0 += pa
                    invoke tlb.tlb_flush_page
                end

                addr @a0, vmm_lock
                a1 := saved
                a2 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_release
                r0 := res
            end
            ret
        end
end
