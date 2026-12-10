// src/l4_dev/initrd.asm — L4 DEV: Bounded GRD1 Initrd Archive Reader
// Spec: docs/spec/09-bringup-milestones-and-verification.md §3, 12-overseer-bare-metal-init.md

import "l0/errors.asm" as err
import "l0/types.asm" as typ
import "l0/sys_types.asm" as st

region bss, nobits, align=16
    initrd_base_va: reserve u64
    initrd_size:    reserve u64
    initrd_count:   reserve u64
end

region text
    // initrd_attach(arg0=initrd_phys, arg1=initrd_len) -> ret0=OK(0) or ERR_INVAL/ERR_NOT_FOUND
    // Validates GRD1 header, entry table bounds, and 4 KiB payload offsets via HHDM.
    align 4
    contract initrd_attach
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    initrd_attach:
        do
            let pa @ abi.arg0, len @ abi.arg1
            let va @ abi.arg2, cnt @ abi.arg3, i @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if pa == 0 then
                r0 = err.ERR_NOT_FOUND
                ret
            end
            if len <u st.Grd1Header.SIZE then
                goto .inval
            end

            movi @va, typ.RUBY_HHDM_BASE
            va += pa

            t0:32 = mem32[va + st.Grd1Header.magic]
            movi @t1, st.GRD1_MAGIC
            if t0:32 ~= t1:32 then
                goto .inval
            end
            t0:32 = mem32[va + st.Grd1Header.version]
            if t0:32 ~= 1 then
                goto .inval
            end
            t0 = mem64[va + st.Grd1Header.total_bytes]
            if t0 >u len then
                goto .inval
            end
            cnt:32 = mem32[va + st.Grd1Header.entry_count]
            if cnt == 0 then
                goto .inval
            end
            // Ensure entry table fits inside archive (guards cnt * Grd1Entry.SIZE)
            t0 = cnt
            movi @t1, st.Grd1Entry.SIZE
            t0 *= t1
            t0 += st.Grd1Header.SIZE
            if t0 >u len then
                goto .inval
            end

            // Validate every entry's offset & size bounds
            t0 = va
            t0 += st.Grd1Header.SIZE
            i = 0
            while i <u cnt do
                t1 = mem64[t0 + st.Grd1Entry.data_off]
                r0 = t1
                r0 &= typ.PAGE_OFFSET_MASK
                if r0 ~= 0 then
                    goto .inval
                end
                r0 = mem64[t0 + st.Grd1Entry.data_size]
                if t1 >u len then
                    goto .inval
                end
                t1 += r0
                if t1 >u len then
                    goto .inval
                end
                t0 += st.Grd1Entry.SIZE
                i += 1
            end

            addr @t0, initrd_base_va
            mem64[t0] = va
            addr @t0, initrd_size
            mem64[t0] = len
            addr @t0, initrd_count
            mem64[t0] = cnt
            r0 = err.OK
            ret
        .inval:
            r0 = err.ERR_INVAL
            ret
        end

    // initrd_find(arg0=name_cstr) -> (ret0=data_va [0 if not found], ret1=data_size)
    align 4
    contract initrd_find
        inputs    abi.arg0
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    initrd_find:
        do
            let name @ abi.arg0, base @ abi.arg1, cnt @ abi.arg2, i @ abi.arg3
            let ent @ abi.arg4, j @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, initrd_base_va
            base = mem64[t0]
            addr @t0, initrd_count
            cnt = mem64[t0]
            if base == 0 then
                goto .miss
            end

            ent = base
            ent += st.Grd1Header.SIZE
            i = 0
            while i <u cnt do
                j = 0
                while j <u 32 do
                    t0 = mem8[ent + j]
                    t1 = mem8[name + j]
                    if t0 ~= t1 then
                        goto .next
                    end
                    if t0 == 0 then
                        r0 = mem64[ent + st.Grd1Entry.data_off]
                        r0 += base
                        r1 = mem64[ent + st.Grd1Entry.data_size]
                        ret
                    end
                    j += 1
                end
            .next:
                ent += st.Grd1Entry.SIZE
                i += 1
            end

        .miss:
            r0 = 0
            r1 = 0
            ret
        end
end
