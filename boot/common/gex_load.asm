// boot/common/gex_load.asm — Portable GEX1 kernel loader & RubyMemRegion normalizer
// Reuses Kyogre's audited freestanding std/gex.asm (zero custom executable header parser).
// Shared across boot/direct/{x86_64_pvh,aarch64_fdt}.asm (M0) and boot/uefi/ (M2).

import "std/abi/gex.asm" as gex
import "std/gex.asm" as sgex
import "std/mem.asm" as mem
import "l0/types.asm" as typ
import "l0/boot_info.asm" as bi

if_arch x86
    GEX_HOST_ARCH = gex.GEX_ARCH_X64
elseif_arch aarch64
    GEX_HOST_ARCH = gex.GEX_ARCH_ARM64
end

BOOT_MMAP_CAP = 1024
// Direct-Mappable RAM kinds: USABLE(1), ACPI_RECLAIM(3), BOOT_RECLAIM(6), KERNEL_IMAGE(7)
DIRECT_RAM_MASK = (1 << 1) | (1 << 3) | (1 << 6) | (1 << 7)

region text
    emit mem.text
    // mmap_kind_prio(arg0=kind) -> ret0=precedence rank (higher wins overlap)
    // KERNEL_IMAGE(8) > FRAMEBUFFER(7) > MMIO(6) > RESERVED(5) > ACPI_NVS(4) > ACPI_RECLAIM(3) > BOOT_RECLAIM(2) > USABLE(1)
    align 4
    contract mmap_kind_prio
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.ret0, flags
        stack_max 0
        stack_net 0
    end
    mmap_kind_prio:
        do
            let k @ abi.arg0, r @ abi.ret0
            match k
            when bi.MEM_REGION_USABLE then
                r = 1
            when bi.MEM_REGION_BOOT_RECLAIM then
                r = 2
            when bi.MEM_REGION_ACPI_RECLAIM then
                r = 3
            when bi.MEM_REGION_ACPI_NVS then
                r = 4
            when bi.MEM_REGION_RESERVED then
                r = 5
            when bi.MEM_REGION_MMIO then
                r = 6
            when bi.MEM_REGION_FRAMEBUFFER then
                r = 7
            when bi.MEM_REGION_KERNEL_IMAGE then
                r = 8
            else
                r = 5
            end
            ret
        end

    // mmap_normalize(arg0=entries_ptr, arg1=count) -> ret0=new_count
    // Clips Direct-Mappable RAM at 64 TiB, sorts ascending, resolves overlaps deterministically by
    // precedence, trims USABLE inward to 4 KiB, and coalesces adjacent identical-kind regions.
    align 4
    contract mmap_normalize
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 160
        stack_net 0
    end
    mmap_normalize:
        do
            let in_arr @ abi.arg0, in_cnt @ abi.arg1
            let arr @ abi.s0, limit @ abi.s1, pmask @ abi.s2, out_n @ abi.s3, idx_i @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, cur @ abi.arg2, dst @ abi.arg3
            let base_v @ abi.arg4, end_v @ abi.arg5, kind @ abi.t0, flg @ abi.t1
            let res @ abi.ret0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(k_base: u64, k_len: u64, k_meta: u64, a_end: u64, b_base: u64, b_end: u64, prio_a: u64, cap_v: u64), align 16
                arr = in_arr
                idx_i = in_cnt
                movi @limit, typ.RUBY_HHDM_LIMIT
                movi @pmask, typ.PAGE_MASK
                a0 = BOOT_MMAP_CAP
                mem64[stack + frame.cap_v] = a0

                // Pass 1: sanitize non-zero non-wrapping entries & clip Direct-Mappable RAM to 64 TiB
                a0 = 0
                out_n = 0
                cur = arr
                dst = arr
                while a0 <u idx_i do
                    base_v = mem64[cur + bi.RubyMemRegion.base]
                    end_v = mem64[cur + bi.RubyMemRegion.len]
                    kind:32 = mem32[cur + bi.RubyMemRegion.kind]
                    flg:32 = mem32[cur + bi.RubyMemRegion.flags]
                    if end_v ~= 0 then
                        end_v += base_v
                        if end_v >u base_v then
                            match kind
                            when bi.MEM_REGION_USABLE, bi.MEM_REGION_ACPI_RECLAIM, bi.MEM_REGION_BOOT_RECLAIM, bi.MEM_REGION_KERNEL_IMAGE then
                                if base_v >=u limit then
                                    goto .skip_entry
                                end
                                if end_v >u limit then
                                    end_v = limit
                                end
                                if kind:32 == bi.MEM_REGION_USABLE then
                                    base_v += typ.PAGE_OFFSET_MASK
                                    base_v &= pmask
                                    end_v &= pmask
                                    if end_v <=u base_v then
                                        goto .skip_entry
                                    end
                                end
                            end
                            end_v -= base_v
                            mem64[dst + bi.RubyMemRegion.base] = base_v
                            mem64[dst + bi.RubyMemRegion.len] = end_v
                            mem32[dst + bi.RubyMemRegion.kind] = kind:32
                            mem32[dst + bi.RubyMemRegion.flags] = flg:32
                            dst += bi.RubyMemRegion.SIZE
                            out_n += 1
                        end
                    end
                .skip_entry:
                    cur += bi.RubyMemRegion.SIZE
                    a0 += 1
                end

                if out_n <=u 1 then
                    res := out_n
                    goto .done
                end

                // Pass 2: insertion sort ascending by base (tie-break: higher precedence first)
                idx_i = 1
                while idx_i <u out_n do
                    cur = idx_i
                    kind = bi.RubyMemRegion.SIZE
                    cur *= kind
                    cur += arr
                    base_v = mem64[cur + bi.RubyMemRegion.base]
                    end_v = mem64[cur + bi.RubyMemRegion.len]
                    flg = mem64[cur + bi.RubyMemRegion.kind]
                    mem64[stack + frame.k_base] = base_v
                    mem64[stack + frame.k_len] = end_v
                    mem64[stack + frame.k_meta] = flg
                    a0:32 = mem32[cur + bi.RubyMemRegion.kind]
                    invoke mmap_kind_prio
                    mem64[stack + frame.prio_a] = res

                    dst = cur
                    while dst >u arr do
                        cur = dst
                        cur -= bi.RubyMemRegion.SIZE
                        end_v = mem64[cur + bi.RubyMemRegion.base]
                        if end_v <u base_v then
                            break
                        end
                        if end_v == base_v then
                            a0:32 = mem32[cur + bi.RubyMemRegion.kind]
                            invoke mmap_kind_prio
                            kind = mem64[stack + frame.prio_a]
                            if res >=u kind then
                                break
                            end
                        end
                        mem64[dst + bi.RubyMemRegion.base] = end_v
                        kind = mem64[cur + bi.RubyMemRegion.len]
                        mem64[dst + bi.RubyMemRegion.len] = kind
                        flg = mem64[cur + bi.RubyMemRegion.kind]
                        mem64[dst + bi.RubyMemRegion.kind] = flg
                        dst = cur
                    end
                    mem64[dst + bi.RubyMemRegion.base] = base_v
                    end_v = mem64[stack + frame.k_len]
                    mem64[dst + bi.RubyMemRegion.len] = end_v
                    flg = mem64[stack + frame.k_meta]
                    mem64[dst + bi.RubyMemRegion.kind] = flg
                    idx_i += 1
                end

                // Pass 3: deterministic overlap resolution by precedence
                idx_i = 0
                while idx_i <u out_n do
                    a1 = idx_i
                    a1 += 1
                    if a1 >=u out_n then
                        break
                    end
                    cur = idx_i
                    kind = bi.RubyMemRegion.SIZE
                    cur *= kind
                    cur += arr
                    dst = cur
                    dst += bi.RubyMemRegion.SIZE

                    base_v = mem64[cur + bi.RubyMemRegion.base]
                    end_v = mem64[cur + bi.RubyMemRegion.len]
                    end_v += base_v
                    kind = mem64[dst + bi.RubyMemRegion.base]
                    if end_v <=u kind then
                        idx_i += 1
                        continue
                    end

                    // Overlap: A = [base_v, end_v) at cur, B = [kind, b_end) at dst
                    mem64[stack + frame.a_end] = end_v
                    mem64[stack + frame.b_base] = kind
                    flg = mem64[dst + bi.RubyMemRegion.len]
                    flg += kind
                    mem64[stack + frame.b_end] = flg

                    a0:32 = mem32[cur + bi.RubyMemRegion.kind]
                    invoke mmap_kind_prio
                    mem64[stack + frame.prio_a] = res
                    a0:32 = mem32[dst + bi.RubyMemRegion.kind]
                    invoke mmap_kind_prio
                    kind = mem64[stack + frame.prio_a]

                    if kind >=u res then
                        // A wins overlap
                        flg = mem64[stack + frame.b_end]
                        end_v = mem64[stack + frame.a_end]
                        if flg <=u end_v then
                            // B completely covered by A -> delete E[idx_i + 1]
                            a1 = idx_i
                            a1 += 1
                            goto .del_at_a1
                        end
                        // Trim B's front to a_end and bubble forward from idx_i + 1
                        mem64[stack + frame.k_base] = end_v
                        flg -= end_v
                        mem64[stack + frame.k_len] = flg
                        flg = mem64[dst + bi.RubyMemRegion.kind]
                        mem64[stack + frame.k_meta] = flg
                        goto .bubble_next
                    end

                    // B strictly outranks A
                    kind = mem64[stack + frame.b_base]
                    if base_v == kind then
                        end_v = mem64[stack + frame.a_end]
                        flg = mem64[stack + frame.b_end]
                        if end_v <=u flg then
                            // A completely covered by B -> delete E[idx_i]
                            a1 := idx_i
                            goto .del_at_a1
                        end
                        // Replace E[idx_i] with B, then bubble trimmed A [b_end, a_end) forward
                        a0 = mem64[cur + bi.RubyMemRegion.kind]
                        mem64[stack + frame.k_meta] = a0
                        mem64[stack + frame.k_base] = flg
                        end_v -= flg
                        mem64[stack + frame.k_len] = end_v

                        a0 = mem64[dst + bi.RubyMemRegion.base]
                        mem64[cur + bi.RubyMemRegion.base] = a0
                        a0 = mem64[dst + bi.RubyMemRegion.len]
                        mem64[cur + bi.RubyMemRegion.len] = a0
                        a0 = mem64[dst + bi.RubyMemRegion.kind]
                        mem64[cur + bi.RubyMemRegion.kind] = a0
                        goto .bubble_next
                    end

                    // A starts strictly before B: truncate A to [base_v, b_base)
                    a0 = kind
                    a0 -= base_v
                    mem64[cur + bi.RubyMemRegion.len] = a0
                    end_v = mem64[stack + frame.a_end]
                    flg = mem64[stack + frame.b_end]
                    if end_v >u flg then
                        a0 = mem64[stack + frame.cap_v]
                        if out_n <u a0 then
                            // Insert A remainder [b_end, a_end) in sorted position in E[idx_i + 1 .. out_n]
                            mem64[stack + frame.k_base] = flg
                            end_v -= flg
                            mem64[stack + frame.k_len] = end_v
                            a0 = mem64[cur + bi.RubyMemRegion.kind]
                            mem64[stack + frame.k_meta] = a0

                            a1 := out_n
                            dst = a1
                            kind = bi.RubyMemRegion.SIZE
                            dst *= kind
                            dst += arr
                            a0 = idx_i
                            a0 += 1
                            while a1 >u a0 do
                                cur = dst
                                cur -= bi.RubyMemRegion.SIZE
                                base_v = mem64[cur + bi.RubyMemRegion.base]
                                if base_v <=u flg then
                                    break
                                end
                                mem64[dst + bi.RubyMemRegion.base] = base_v
                                kind = mem64[cur + bi.RubyMemRegion.len]
                                mem64[dst + bi.RubyMemRegion.len] = kind
                                end_v = mem64[cur + bi.RubyMemRegion.kind]
                                mem64[dst + bi.RubyMemRegion.kind] = end_v
                                dst = cur
                                a1 -= 1
                            end
                            mem64[dst + bi.RubyMemRegion.base] = flg
                            end_v = mem64[stack + frame.k_len]
                            mem64[dst + bi.RubyMemRegion.len] = end_v
                            end_v = mem64[stack + frame.k_meta]
                            mem64[dst + bi.RubyMemRegion.kind] = end_v
                            out_n += 1
                        end
                    end
                    idx_i += 1
                    continue

                .del_at_a1:
                    dst = a1
                    kind = bi.RubyMemRegion.SIZE
                    dst *= kind
                    dst += arr
                    a0 = a1
                    a0 += 1
                    while a0 <u out_n do
                        cur = dst
                        cur += bi.RubyMemRegion.SIZE
                        base_v = mem64[cur + bi.RubyMemRegion.base]
                        mem64[dst + bi.RubyMemRegion.base] = base_v
                        end_v = mem64[cur + bi.RubyMemRegion.len]
                        mem64[dst + bi.RubyMemRegion.len] = end_v
                        flg = mem64[cur + bi.RubyMemRegion.kind]
                        mem64[dst + bi.RubyMemRegion.kind] = flg
                        dst = cur
                        a0 += 1
                    end
                    out_n -= 1
                    continue

                .bubble_next:
                    a1 = idx_i
                    a1 += 1
                    dst = a1
                    kind = bi.RubyMemRegion.SIZE
                    dst *= kind
                    dst += arr
                    base_v = mem64[stack + frame.k_base]
                    a0 = a1
                    a0 += 1
                    while a0 <u out_n do
                        cur = dst
                        cur += bi.RubyMemRegion.SIZE
                        end_v = mem64[cur + bi.RubyMemRegion.base]
                        if end_v >=u base_v then
                            break
                        end
                        mem64[dst + bi.RubyMemRegion.base] = end_v
                        kind = mem64[cur + bi.RubyMemRegion.len]
                        mem64[dst + bi.RubyMemRegion.len] = kind
                        flg = mem64[cur + bi.RubyMemRegion.kind]
                        mem64[dst + bi.RubyMemRegion.kind] = flg
                        dst = cur
                        a0 += 1
                    end
                    mem64[dst + bi.RubyMemRegion.base] = base_v
                    end_v = mem64[stack + frame.k_len]
                    mem64[dst + bi.RubyMemRegion.len] = end_v
                    flg = mem64[stack + frame.k_meta]
                    mem64[dst + bi.RubyMemRegion.kind] = flg
                end

                // Pass 4: inward-trim USABLE to 4 KiB post-split & coalesce adjacent identical-kind regions
                limit = 0
                a1 = 0
                cur = arr
                dst = arr
                while limit <u out_n do
                    base_v = mem64[cur + bi.RubyMemRegion.base]
                    end_v = mem64[cur + bi.RubyMemRegion.len]
                    kind:32 = mem32[cur + bi.RubyMemRegion.kind]
                    flg = mem64[cur + bi.RubyMemRegion.kind]
                    if end_v == 0 then
                        goto .next_coal
                    end
                    if kind:32 == bi.MEM_REGION_USABLE then
                        end_v += base_v
                        base_v += typ.PAGE_OFFSET_MASK
                        base_v &= pmask
                        end_v &= pmask
                        if end_v <=u base_v then
                            goto .next_coal
                        end
                        end_v -= base_v
                    end
                    if a1 ~= 0 then
                        kind = dst
                        kind -= bi.RubyMemRegion.SIZE
                        res = mem64[kind + bi.RubyMemRegion.kind]
                        if res == flg then
                            res = mem64[kind + bi.RubyMemRegion.base]
                            idx_i = mem64[kind + bi.RubyMemRegion.len]
                            res += idx_i
                            if res == base_v then
                                idx_i += end_v
                                mem64[kind + bi.RubyMemRegion.len] = idx_i
                                goto .next_coal
                            end
                        end
                    end
                    mem64[dst + bi.RubyMemRegion.base] = base_v
                    mem64[dst + bi.RubyMemRegion.len] = end_v
                    mem64[dst + bi.RubyMemRegion.kind] = flg
                    dst += bi.RubyMemRegion.SIZE
                    a1 += 1
                .next_coal:
                    cur += bi.RubyMemRegion.SIZE
                    limit += 1
                end
                res := a1
            .done:
            end
            ret
        end

    // mmap_carve(arg0=arr, arg1=cnt, arg2=cap, arg3=carve_base, arg4=carve_len, arg5=carve_kind) -> ret0=new_cnt
    // Outward-aligns [carve_base, carve_base+carve_len) to 4 KiB pages, splits overlaps, appends carved entry, normalizes.
    align 4
    contract mmap_carve
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    mmap_carve:
        do
            let in_arr @ abi.arg0, in_cnt @ abi.arg1, in_cap @ abi.arg2
            let in_cbase @ abi.arg3, in_clen @ abi.arg4, in_ckind @ abi.arg5
            let arr @ abi.s0, cnt @ abi.s1, cap @ abi.s2, cbase @ abi.s3, cend @ abi.s4
            let i @ abi.arg0, cur @ abi.arg1, ebase @ abi.arg2, eend @ abi.arg3
            let tmp @ abi.arg4, dst @ abi.arg5, ekind @ abi.t0, r0 @ abi.ret0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(clen: u64, ckind: u64), align 16
                arr = in_arr
                cnt = in_cnt
                cap = in_cap
                mem64[stack + frame.ckind] = in_ckind
                if in_clen == 0 then
                    r0 := cnt
                    goto .done
                end
                // Page-align [in_cbase, in_cbase + in_clen) outward with overflow checks
                movi @ekind, typ.PAGE_MASK
                cbase = in_cbase
                cbase &= ekind
                cend = in_cbase
                cend += in_clen
                if cend <u in_cbase then
                    r0 := cnt
                    goto .done
                end
                tmp = cend
                cend += typ.PAGE_OFFSET_MASK
                if cend <u tmp then
                    r0 := cnt
                    goto .done
                end
                cend &= ekind
                if cend <=u cbase then
                    r0 := cnt
                    goto .done
                end
                tmp = cend
                tmp -= cbase
                mem64[stack + frame.clen] = tmp

                i = 0
                cur = arr
                while i <u cnt do
                    ebase = mem64[cur + bi.RubyMemRegion.base]
                    eend = mem64[cur + bi.RubyMemRegion.len]
                    if eend == 0 then
                        goto .next_e
                    end
                    eend += ebase
                    if eend <u ebase then
                        goto .next_e
                    end
                    if eend <=u cbase then
                        goto .next_e
                    end
                    if ebase >=u cend then
                        goto .next_e
                    end
                    if ebase >=u cbase then
                        if eend <=u cend then
                            tmp = 0
                            mem64[cur + bi.RubyMemRegion.len] = tmp
                        else
                            mem64[cur + bi.RubyMemRegion.base] = cend
                            tmp = eend
                            tmp -= cend
                            mem64[cur + bi.RubyMemRegion.len] = tmp
                        end
                        goto .next_e
                    end
                    tmp = cbase
                    tmp -= ebase
                    mem64[cur + bi.RubyMemRegion.len] = tmp
                    if eend >u cend then
                        if cnt <u cap then
                            dst = cnt
                            tmp = bi.RubyMemRegion.SIZE
                            dst *= tmp
                            dst += arr
                            mem64[dst + bi.RubyMemRegion.base] = cend
                            tmp = eend
                            tmp -= cend
                            mem64[dst + bi.RubyMemRegion.len] = tmp
                            ekind = mem64[cur + bi.RubyMemRegion.kind]
                            mem64[dst + bi.RubyMemRegion.kind] = ekind
                            cnt += 1
                        end
                    end
                .next_e:
                    cur += bi.RubyMemRegion.SIZE
                    i += 1
                end

                if cnt <u cap then
                    dst = cnt
                    tmp = bi.RubyMemRegion.SIZE
                    dst *= tmp
                    dst += arr
                    mem64[dst + bi.RubyMemRegion.base] = cbase
                    tmp = mem64[stack + frame.clen]
                    mem64[dst + bi.RubyMemRegion.len] = tmp
                    tmp = mem64[stack + frame.ckind]
                    mem32[dst + bi.RubyMemRegion.kind] = tmp:32
                    tmp = 0
                    mem32[dst + bi.RubyMemRegion.flags] = tmp:32
                    cnt += 1
                end

                i := arr
                cur := cnt
                invoke mmap_normalize
            .done:
            end
            ret
        end

    // mmap_find_usable(arg0=arr, arg1=cnt, arg2=min_pa, arg3=size_bytes) -> ret0=aligned PA or 0
    align 4
    contract mmap_find_usable
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    mmap_find_usable:
        do
            let cur @ abi.arg0, cnt @ abi.arg1, min_pa @ abi.arg2, need @ abi.arg3
            let cand @ abi.arg4, eend @ abi.arg5, kind @ abi.t0, res @ abi.ret0

            while cnt ~= 0 do
                kind:32 = mem32[cur + bi.RubyMemRegion.kind]
                if kind:32 == bi.MEM_REGION_USABLE then
                    cand = mem64[cur + bi.RubyMemRegion.base]
                    eend = mem64[cur + bi.RubyMemRegion.len]
                    eend += cand
                    if cand <u min_pa then
                        cand = min_pa
                    end
                    cand += typ.PAGE_OFFSET_MASK
                    kind = ~typ.PAGE_OFFSET_MASK
                    cand &= kind
                    if cand <u eend then
                        kind = eend
                        kind -= cand
                        if kind >=u need then
                            res := cand
                            ret
                        end
                    end
                end
                cur += bi.RubyMemRegion.SIZE
                cnt -= 1
            end
            res = 0
            ret
        end

    // gex_validate_kernel(arg0=gex_ptr, arg1=gex_len, arg2=out_info) -> ret0=GEX_OK(0) or error
    // Shared by both direct shims (via gex_load_kernel) and UEFI loaders (pre-ExitBootServices).
    align 4
    contract gex_validate_kernel
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 896
        stack_net 0
    end
    gex_validate_kernel:
        do
            let in_gex @ abi.arg0, in_len @ abi.arg1, in_info @ abi.arg2
            let info @ abi.s0, a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, locals(pol: sgex.GexPolicy), align 16
                info = in_info
                addr_stack @a2, frame.pol
                t0 = 0
                mem64[a2 + 0] = t0
                mem64[a2 + 8] = t0
                t0 = GEX_HOST_ARCH
                mem8[a2 + sgex.GexPolicy.expected_arch] = t0
                t0 = gex.GEX_KIND_KERNEL
                mem8[a2 + sgex.GexPolicy.expected_kind] = t0
                t0 = typ.PAGE_SHIFT
                mem8[a2 + sgex.GexPolicy.host_page_shift] = t0

                a3 := info
                invoke sgex.validate
                if r0 ~= gex.GEX_OK then
                    goto .done
                end

                t0 = mem64[info + sgex.GexInfo.image_base]
                movi @t1, typ.RUBY_KERNEL_VBASE
                if t0 ~= t1 then
                    r0 = gex.GEX_ERR_INVAL
                    goto .done
                end
                t0:32 = mem32[info + sgex.GexInfo.flags]
                t0:32 &= gex.GEX_F_FIXED
                if t0:32 == 0 then
                    r0 = gex.GEX_ERR_INVAL
                    goto .done
                end
                r0 = gex.GEX_OK
            .done:
            end
            ret
        end

    // gex_copy_segments(arg0=gex_ptr, arg1=info, arg2=kphys)
    // Copies file-backed segments and zeroes trailing .bss [file_size .. mem_size).
    align 4
    contract gex_copy_segments
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    gex_copy_segments:
        do
            let in_gptr @ abi.arg0, in_info @ abi.arg1, in_kphys @ abi.arg2
            let gptr @ abi.s0, kphys @ abi.s1, seg @ abi.s2, n @ abi.s3, dst @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                gptr = in_gptr
                kphys = in_kphys
                n = mem8[in_info + sgex.GexInfo.seg_count]
                seg = gptr
                seg += gex.GexHeader.SIZE
                while n ~= 0 do
                    dst = mem64[seg + gex.GexSegment.vaddr_rva]
                    dst += kphys
                    a2:32 = mem32[seg + gex.GexSegment.file_size]
                    if a2 ~= 0 then
                        a1 = mem64[seg + gex.GexSegment.file_off]
                        a1 += gptr
                        a0 := dst
                        invoke mem.copy
                    end
                    t0:32 = mem32[seg + gex.GexSegment.file_size]
                    a1 = mem64[seg + gex.GexSegment.mem_size]
                    a1 -= t0
                    if a1 ~= 0 then
                        a0 = dst
                        a0 += t0
                        invoke mem.zero
                    end
                    seg += gex.GexSegment.SIZE
                    n -= 1
                end
            end
            ret
        end

    // gex_load_kernel(arg0=gex_ptr, arg1=gex_len, arg2=mmap, arg3=cnt, arg4=out_info, arg5=min_pa)
    // Direct-shim helper: validate, allocate from USABLE mmap, copy segments, carve KERNEL_IMAGE.
    // Returns (ret0=new_mmap_cnt [0 on error], ret1=kernel_phys_base)
    align 4
    contract gex_load_kernel
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 1024
        stack_net 0
    end
    gex_load_kernel:
        do
            let in_gex @ abi.arg0, in_len @ abi.arg1, in_mmap @ abi.arg2
            let in_cnt @ abi.arg3, in_info @ abi.arg4, in_min @ abi.arg5
            let gptr @ abi.s0, mmap @ abi.s1, info @ abi.s2, cnt @ abi.s3, kphys @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let a4 @ abi.arg4, a5 @ abi.arg5, r0 @ abi.ret0, r1 @ abi.ret1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(min_pa: u64, ksize: u64), align 16
                gptr = in_gex
                mmap = in_mmap
                cnt = in_cnt
                info = in_info
                mem64[stack + frame.min_pa] = in_min

                a2 := info
                invoke gex_validate_kernel
                if r0 ~= gex.GEX_OK then
                    r0 = 0
                    r1 = 0
                    goto .done
                end

                a3 = mem64[info + sgex.GexInfo.image_span]
                mem64[stack + frame.ksize] = a3
                a0 := mmap
                a1 := cnt
                a2 = mem64[stack + frame.min_pa]
                invoke mmap_find_usable
                if r0 == 0 then
                    r1 = 0
                    goto .done
                end
                kphys := r0

                a0 := gptr
                a1 := info
                a2 := kphys
                invoke gex_copy_segments

                a0 := mmap
                a1 := cnt
                a2 = BOOT_MMAP_CAP
                a3 := kphys
                a4 = mem64[stack + frame.ksize]
                a5 = bi.MEM_REGION_KERNEL_IMAGE
                invoke mmap_carve
                r1 := kphys
            .done:
            end
            ret
        end
end
