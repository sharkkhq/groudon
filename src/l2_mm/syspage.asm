// src/l2_mm/syspage.asm — L2 MM: RubySysPage RO Clock & Topology Page (SeqLock Publisher)
// Spec: docs/spec/05-syscall-abi-ports-and-ipc.md §4

import "std/atomic.asm" as atom
import "l0/types.asm" as typ
import "l0/syspage.asm" as spg
import "l1/timer.asm" as timer

if_arch x86
    SYSPAGE_ARCH_ID = 1
elseif_arch aarch64
    SYSPAGE_ARCH_ID = 2
end

region bss, nobits, align=16
    syspage_pa:      reserve u64
    syspage_cal_tmp: reserve u64[4]
end

region text
    // syspage_init(arg0=zeroed_page_pa, arg1=cpu_count, arg2=cpu_features, arg3=mem_total_bytes) -> ret0=clock_flags
    // Populates immutable Cache Line 0 and SeqLock-guarded Cache Line 1 on the dedicated 4 KiB SysPage.
    align 4
    contract syspage_init
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 112
        stack_net 0
    end
    syspage_init:
        do
            let in_pa @ abi.arg0, in_cpus @ abi.arg1, in_feat @ abi.arg2, in_mem @ abi.arg3
            let va @ abi.s0, cflags @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @t0, syspage_pa
                mem64[t0] = in_pa

                movi @va, typ.RUBY_HHDM_BASE
                va += in_pa

                // Cache Line 0: immutable boot & topology metadata
                movi @t0, spg.SYSPAGE_MAGIC
                mem64[va + spg.RubySysPage.magic] = t0
                t0 = spg.SYSPAGE_ABI_VERSION
                mem32[va + spg.RubySysPage.abi_version] = t0:32
                t0 = SYSPAGE_ARCH_ID
                mem32[va + spg.RubySysPage.arch_id] = t0:32
                t0 = typ.PAGE_SIZE
                mem32[va + spg.RubySysPage.page_size] = t0:32
                t0 = typ.PAGE_SHIFT
                mem32[va + spg.RubySysPage.page_shift] = t0:32
                mem32[va + spg.RubySysPage.cpu_count] = in_cpus:32
                mem64[va + spg.RubySysPage.cpu_features] = in_feat
                mem64[va + spg.RubySysPage.mem_total_bytes] = in_mem

                // Calibrate fast-path userspace clock (TSC / CNTVCT)
                addr @a0, syspage_cal_tmp
                invoke timer.timer_calibrate_syspage
                cflags := r0

                // Cache Line 1: SeqLock publication (odd -> release -> write fields -> release -> even)
                a0 = va
                a0 += spg.RubySysPage.clock_seq
                a1 = 1
                invoke atom.store_release_u32

                mem32[va + spg.RubySysPage.clock_flags] = cflags:32
                if cflags ~= 0 then
                    addr @t0, syspage_cal_tmp
                    t1 = mem64[t0 + 0]
                    mem64[va + spg.RubySysPage.tsc_or_cnt_base] = t1
                    t1 = mem64[t0 + 8]
                    mem64[va + spg.RubySysPage.mono_base_ns] = t1
                    t1 = mem64[t0 + 16]
                    mem32[va + spg.RubySysPage.clock_mult] = t1:32
                    t1 = mem64[t0 + 24]
                    mem32[va + spg.RubySysPage.clock_shift] = t1:32
                end

                a0 = va
                a0 += spg.RubySysPage.clock_seq
                a1 = 2
                invoke atom.store_release_u32

                r0 := cflags
            end
            ret
        end

    // syspage_set_boot_flags(arg0=flags) — publishes SYSPAGE_BOOT_* flags into RubySysPage.boot_flags
    align 4
    contract syspage_set_boot_flags
        inputs    abi.arg0
        outputs   none
        clobbers  abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    syspage_set_boot_flags:
        do
            let flg @ abi.arg0, t0 @ abi.t0, t1 @ abi.t1
            addr @t0, syspage_pa
            t0 = mem64[t0]
            if t0 ~= 0 then
                movi @t1, typ.RUBY_HHDM_BASE
                t0 += t1
                mem32[t0 + spg.RubySysPage.boot_flags] = flg:32
            end
            ret
        end

    // syspage_get_pa() -> ret0=syspage_pa (0 if uninitialized)
    align 4
    contract syspage_get_pa
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.ret0
        stack_max 0
        stack_net 0
    end
    syspage_get_pa:
        do
            let p @ abi.arg0, r0 @ abi.ret0
            addr @p, syspage_pa
            r0 = mem64[p]
            ret
        end
end
