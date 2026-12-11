// src/l3_core/smp_stress.asm — L3 Core: SMP Bring-Up, TLB Shootdown & 4-Core M3 Stress Suite
// Spec: docs/spec/02-boot-and-platform.md §4, 04-arch-hal-traps-and-scheduling.md §1–§5, 09-bringup-milestones-and-verification.md §3
// Plain-English API: smp_bringup_all, smp_online_count, smp_tlb_shootdown, test_smp_*

import "std/atomic.asm" as atom
import "l0/errors.asm" as err
import "l0/types.asm" as typ
import "l0/boot_info.asm" as bi
import "l0/mm_types.asm" as mm
import "l0/trap_types.asm" as tt
import "l0/lock_types.asm" as lt
import "l0/sys_types.asm" as st
import "l0/platform_types.asm" as pt
import "l1/platform.asm" as plat
import "l1/serial.asm" as serial
import "l1/cpu.asm" as cpu_hal
import "l1/traps.asm" as traps
import "l1/timer.asm" as timer
import "l1/tlb.asm" as tlb
import "l1/lock.asm" as lck
import "l1/smp.asm" as smp_hal
import "l1/fpu.asm" as fpu_hal
import "l2/pmm.asm" as pmm
import "l2/vmm.asm" as vmm

if_arch x86
    SMP_IS_ARM64   = 0
    SMP_TLB_VEC    = tt.VEC_TLB_SHOOTDOWN_X64
    SMP_RESCHED_VEC = tt.VEC_RESCHED_X64
elseif_arch aarch64
    SMP_IS_ARM64   = 1
    SMP_TLB_VEC    = tt.SGI_TLB_SHOOTDOWN_A64
    SMP_RESCHED_VEC = tt.SGI_RESCHED_A64
end

SMP_MAX_BOOT_APS   = 63
WORK_LOCK_100K     = 1
WORK_PMM_MAG_100K  = 2
WORK_TLB_READ      = 3
WORK_PIN_TORTURE   = 4
WORK_ENTER_SCHED   = 5

region rodata, align=8
    msg_tramp_unusable:
        byte "[SMP WARN] x86_64 PA 0x8000 not in USABLE mmap; skipping AP bringup\n", 0
end

region bss, nobits, align=64
    smp_online_cnt:     reserve u32
    smp_disc_aps:       reserve u32
    smp_use_hvc:        reserve u32
    smp_pad0:           reserve u32
    smp_bringup_us:     reserve u64
    tlb_shoot_lock:     reserve u8[lt.SpinLock.SIZE]
    align 64
    tlb_shoot_req:      reserve u8[lt.TlbShootdownReq.SIZE]
    align 64
    ap_hw_ids:          reserve u64[tt.MAX_CPUS]
    ap_kstack_tops:     reserve u64[tt.MAX_CPUS]
    ap_priv_vas:        reserve u64[tt.MAX_CPUS]
    ap_ack_flags:       reserve u64[tt.MAX_CPUS]
    // Shared M3 stress orchestration state
    align 64
    ap_work_cmd:        reserve u64
    ap_work_gen:        reserve u64
    ap_work_done:       reserve u32
    ap_work_errs:       reserve u32
    ap_sched_cb:        reserve u64
    stress_lock:        reserve u8[lt.SpinLock.SIZE]
    stress_counter:     reserve u64
    stress_test_va:     reserve u64
    stress_expect_val:  reserve u64
end

region text
    // smp_enter_scheduler(arg0=ap_sched_cb_va) — wake all online APs into M4 scheduler loop
    align 4
    contract smp_enter_scheduler
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.t0, flags
        stack_max 64
        stack_net 0
    end
    smp_enter_scheduler:
        do
            let cb @ abi.arg0, a0 @ abi.arg0, t0 @ abi.t0
            frame save abi.lr, align 16
                addr @t0, ap_sched_cb
                mem64[t0] = cb
                a0 = WORK_ENTER_SCHED
                invoke smp_run_ap_work
            end
            ret
        end

    // smp_online_count() -> ret0=online CPU count (1..MAX_CPUS)
    align 4
    contract smp_online_count
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.ret0, flags
        stack_max 16
        stack_net 0
    end
    smp_online_count:
        do
            let p @ abi.arg0, r0 @ abi.ret0
            frame save abi.lr, align 16
                addr @p, smp_online_cnt
                invoke atom.load_acquire_u32
            end
            ret
        end

    // smp_discovered_count() -> ret0=discovered AP count (excluding BSP)
    align 4
    contract smp_discovered_count
        inputs    none
        outputs   abi.ret0
        clobbers  abi.ret0
        stack_max 0
        stack_net 0
    end
    smp_discovered_count:
        do
            let r0 @ abi.ret0
            addr @r0, smp_disc_aps
            r0:32 = mem32[r0]
            ret
        end

    // smp_tlb_shootdown(arg0=op, arg1=va, arg2=pages, cpu)
    // Serializes senders with IRQs ENABLED (lock_take_preempt) so peers spinning on the lock
    // still service incoming TLB_SHOOTDOWN IPIs (zero AB-BA deadlock!).
    align 4
    contract smp_tlb_shootdown
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 128
        stack_net 0
    end
    smp_tlb_shootdown:
        do
            let in_op @ abi.arg0, in_va @ abi.arg1, in_pgs @ abi.arg2
            let op @ abi.s0, va @ abi.s1, pgs @ abi.s2, target_gen @ abi.s3, online @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                op = in_op
                va = in_va
                pgs = in_pgs
                if pgs == 0 then
                    pgs = 1
                end

                // Fast-path: flush local only when running single-CPU
                addr @a0, smp_online_cnt
                invoke atom.load_acquire_u32
                online := r0
                if online <=u 1 then
                    if op == lt.TLB_OP_PAGE then
                        while pgs ~= 0 do
                            a0 := va
                            invoke tlb.tlb_flush_page
                            t0 = typ.PAGE_SIZE
                            va += t0
                            pgs -= 1
                        end
                    else
                        invoke tlb.tlb_flush_all
                    end
                    goto .done
                end

                // Acquire shootdown lock with IRQs ENABLED
                addr @a0, tlb_shoot_lock
                invoke lck.lock_take_preempt

                // Publish request payload then release-increment generation
                addr @t0, tlb_shoot_req
                mem64[t0 + lt.TlbShootdownReq.op] = op
                mem64[t0 + lt.TlbShootdownReq.va] = va
                mem64[t0 + lt.TlbShootdownReq.pages] = pgs
                target_gen = mem64[t0 + lt.TlbShootdownReq.gen]
                target_gen += 1
                a0 := t0
                a1 := target_gen
                invoke atom.store_release_u64

                // Flush local CPU first (and on aarch64 broadcast inner-shareable TLBI without touching EPD0!)
                if op == lt.TLB_OP_PAGE then
                    while pgs ~= 0 do
                        a0 := va
                        invoke tlb.tlb_flush_page
                        t0 = typ.PAGE_SIZE
                        va += t0
                        pgs -= 1
                    end
                else
                    invoke tlb.tlb_flush_all
                end
                mem64[cpu + tt.CpuLocal.tlb_gen] = target_gen

                // Broadcast TLB_SHOOTDOWN IPI / SGI 0 to all other online CPUs
                a0 = SMP_TLB_VEC
                invoke timer.timer_send_ipi_all_others

                // Wait for every online peer i (0..MAX_CPUS-1) to acknowledge target_gen
                op = 0
                while op <u tt.MAX_CPUS do
                    a0 := op
                    invoke cpu_hal.cpu_get_local
                    va := r0
                    if va ~= cpu then
                        t0:32 = mem32[va + tt.CpuLocal.online_flags]
                        t0:32 &= tt.CPU_FLAG_ONLINE
                        if t0:32 ~= 0 then
                        .wait_ack:
                            a0 = va
                            a0 += tt.CpuLocal.tlb_gen
                            invoke atom.load_acquire_u64
                            if r0 <u target_gen then
                                invoke atom.spin_hint
                                goto .wait_ack
                            end
                        end
                    end
                    op += 1
                end

                addr @a0, tlb_shoot_lock
                invoke lck.lock_release_preempt
            .done:
            end
            ret
        end

    // smp_run_ap_work(arg0=cmd) — dispatch a work phase to all APs (call before BSP does its share)
    align 4
    contract smp_run_ap_work
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.t0, flags
        stack_max 32
        stack_net 0
    end
    smp_run_ap_work:
        do
            let in_cmd @ abi.arg0, a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0
            frame save abi.lr, align 16
                addr @t0, ap_work_cmd
                mem64[t0] = in_cmd
                addr @a0, ap_work_done
                a1 = 0
                invoke atom.store_release_u32
                addr @a0, ap_work_errs
                a1 = 0
                invoke atom.store_release_u32
                addr @a0, ap_work_gen
                a1 = mem64[a0]
                a1 += 1
                invoke atom.store_release_u64
            end
            ret
        end

    // smp_wait_ap_work() -> ret0=ap_work_errs (waits until all online APs finish current phase)
    align 4
    contract smp_wait_ap_work
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.ret0, abi.t0, flags
        stack_max 32
        stack_net 0
    end
    smp_wait_ap_work:
        do
            let need @ abi.s0, a0 @ abi.arg0, r0 @ abi.ret0
            frame save abi.lr, abi.s0, align 16
                addr @a0, smp_online_cnt
                invoke atom.load_acquire_u32
                need := r0
                if need >u 1 then
                    need -= 1
                .wait_w:
                    addr @a0, ap_work_done
                    invoke atom.load_acquire_u32
                    if r0 <u need then
                        invoke atom.spin_hint
                        goto .wait_w
                    end
                end
                addr @a0, ap_work_errs
                invoke atom.load_acquire_u32
            end
            ret
        end

    // smp_do_lock_chunk(arg0=iters, cpu) — increment stress_counter `iters` times under stress_lock
    align 4
    contract smp_do_lock_chunk
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    smp_do_lock_chunk:
        do
            let in_n @ abi.arg0, n @ abi.s0, saved @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, align 16
                n = in_n
                while n ~= 0 do
                    addr @a0, stress_lock
                    a1 = lt.LOCK_RANK_RUNQUEUE
                    invoke lck.lock_take
                    saved := r0
                    addr @t0, stress_counter
                    t1 = mem64[t0]
                    t1 += 1
                    mem64[t0] = t1
                    addr @a0, stress_lock
                    a1 := saved
                    a2 = lt.LOCK_RANK_RUNQUEUE
                    invoke lck.lock_release
                    n -= 1
                end
            end
            ret
        end

    // smp_do_pmm_mag_chunk(arg0=iters, cpu) -> ret0=OK(0) or error
    align 4
    contract smp_do_pmm_mag_chunk
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 224
        stack_net 0
    end
    smp_do_pmm_mag_chunk:
        do
            let in_n @ abi.arg0, n @ abi.s0, pa @ abi.s1, canary @ abi.s2, res @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                n = in_n
                res = err.OK
                canary:32 = mem32[cpu + tt.CpuLocal.cpu_id]
                canary += 0x100
                while n ~= 0 do
                    a0 = 0
                    a1 = 0
                    invoke pmm.pmm_alloc_order
                    if r1 ~= err.OK then
                        res := r1
                        break
                    end
                    pa := r0
                    movi @t0, typ.RUBY_HHDM_BASE
                    t0 += pa
                    t1 = canary
                    t1 ~= n
                    mem64[t0] = t1
                    a0 = mem64[t0]
                    if a0 ~= t1 then
                        res = err.ERR_INVAL
                    end
                    a0 := pa
                    a1 = 0
                    invoke pmm.pmm_free_order
                    if r0 ~= err.OK then
                        res := r0
                        break
                    end
                    n -= 1
                end
                r0 := res
            end
            ret
        end

    // ap_entry_high(arg0=cpu_id) — higher-half AP entry on VM_GUARD_BOTH stack (noreturn)
    align 4
if_arch aarch64
    contract ap_entry_high
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.s0, abi.s1, abi.s2, abi.s3, abi.lr, cpu, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
        stack_max 960
        stack_net 0
        noreturn
        raw_entry
    end
elseif_arch x86
    contract ap_entry_high
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.s0, abi.s1, abi.s2, abi.s3, abi.lr, cpu, flags
        stack_max 960
        stack_net 0
        noreturn
        raw_entry
    end
end
    ap_entry_high:
        do
            let in_cid @ abi.arg0
            let cid @ abi.s0, last_gen @ abi.s1, cmd @ abi.s2, t_err @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            // Ensure 16-byte stack alignment on entry (x86 jmp arrives aligned; arm64 br arrives aligned)
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                cid = in_cid
                last_gen = 0

                // On aarch64 disable temporary low TTBR0 walk (EPD0 = bit 7) immediately
                invoke smp_hal.smp_a64_disable_ttbr0

                // Enable G3 hardware hardening & install per-AP GDT/TSS/IST1..3, GS/TPIDR, r15/x28 pin
                invoke cpu_hal.cpu_enable_hardening
                addr @t0, ap_hw_ids
                a1 = mem64[t0 + cid * 8]
                addr @t0, ap_kstack_tops
                a2 = mem64[t0 + cid * 8]
                addr @t0, ap_priv_vas
                a3 = mem64[t0 + cid * 8]
                a0 := cid
                invoke cpu_hal.cpu_init_ap

                // Load shared IDT / VBAR_EL1, FPU, SYSCALL MSRs, and enable AP LAPIC / GICR+ICC
                invoke traps.traps_load_ap
                invoke fpu_hal.fpu_init_cpu
                invoke traps.traps_init_syscall
                addr @t0, ap_priv_vas
                a0 = mem64[t0 + cid * 8]
                invoke timer.timer_init_ap

                // Publish online status & ack AFTER interrupts can be serviced!
                a0 = cpu
                a0 += tt.CpuLocal.online_flags
                a1 = tt.CPU_FLAG_ONLINE
                invoke atom.store_release_u32

                addr @a0, smp_online_cnt
                a1 = 1
                invoke atom.fetch_add_u32

                addr @a0, ap_ack_flags
                t0 = cid
                t0 <<= 3
                a0 += t0
                a1 = 2
                invoke atom.store_release_u64

                invoke cpu_hal.irq_enable

                // Clean AP work loop (polls ap_work_gen while servicing timers & IPIs)
            .ap_loop:
                addr @a0, ap_work_gen
                invoke atom.load_acquire_u64
                if r0 == last_gen then
                    invoke atom.spin_hint
                    goto .ap_loop
                end
                last_gen := r0
                addr @t0, ap_work_cmd
                cmd = mem64[t0]
                t_err = err.OK

                match cmd
                when WORK_LOCK_100K then
                    movi @a0, 25000
                    invoke smp_do_lock_chunk
                when WORK_PMM_MAG_100K then
                    movi @a0, 25000
                    invoke smp_do_pmm_mag_chunk
                    t_err := r0
                when WORK_TLB_READ then
                    addr @t0, stress_test_va
                    t0 = mem64[t0]
                    t0 = mem64[t0]
                    addr @t1, stress_expect_val
                    t1 = mem64[t1]
                    if t0 ~= t1 then
                        t_err = err.ERR_INVAL
                    end
                when WORK_PIN_TORTURE then
                    a0 = 6
                    movi @a1, 0xdeadbeefcafebabe
                    invoke cpu_hal.cpu_torture_clobber_under_irq
                    t_err := r0
                when WORK_ENTER_SCHED then
                    addr @t0, ap_sched_cb
                    t0 = mem64[t0]
                    if t0 ~= 0 then
                        invoke_ind @t0 // advise:contract lt.cb_sched_tick_fn
                    end
                end

                if t_err ~= err.OK then
                    addr @a0, ap_work_errs
                    a1 = 1
                    invoke atom.fetch_add_u32
                end
                addr @a0, ap_work_done
                a1 = 1
                invoke atom.fetch_add_u32
                goto .ap_loop
            end
        end

    // smp_wait_ap_ack(arg0=cid) — spin-wait up to 100 ms for ap_ack_flags[cid] >= 2
    align 4
    contract smp_wait_ap_ack
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    smp_wait_ap_ack:
        do
            let in_cid @ abi.arg0, flag_p @ abi.s0, deadline @ abi.s1
            let a0 @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @flag_p, ap_ack_flags
                t0 := in_cid
                t0 <<= 3
                flag_p += t0
                invoke timer.timer_now_ns
                movi @t0, 100000000
                deadline := r0
                deadline += t0
                a0 := flag_p
                invoke atom.load_acquire_u64
                while r0 <u 2 do
                    invoke timer.timer_now_ns
                    if r0 >=u deadline then
                        break
                    end
                    invoke atom.spin_hint
                    a0 := flag_p
                    invoke atom.load_acquire_u64
                end
            end
            ret
        end

    // smp_is_page_usable(arg0=boot_va, arg1=pa) -> ret0=1 if [pa, pa+4096) is inside USABLE mmap & outside kernel image
    align 4
    contract smp_is_page_usable
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    smp_is_page_usable:
        do
            let boot @ abi.arg0, pa @ abi.arg1, cur @ abi.arg2, cnt @ abi.arg3, pa_end @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            pa_end = pa
            t0 = typ.PAGE_SIZE
            pa_end += t0
            if pa_end <u pa then
                r0 = 0
                ret
            end

            // Reject if overlapping [kernel_phys_base, kernel_phys_base + kernel_size)
            t0 = mem64[boot + bi.RubyBootInfo.kernel_phys_base]
            t1 = mem64[boot + bi.RubyBootInfo.kernel_size]
            t1 += t0
            if pa <u t1 then
                if pa_end >u t0 then
                    r0 = 0
                    ret
                end
            end

            cur = mem64[boot + bi.RubyBootInfo.mmap_phys]
            movi @t0, typ.RUBY_HHDM_BASE
            cur += t0
            cnt:32 = mem32[boot + bi.RubyBootInfo.mmap_count]
            while cnt ~= 0 do
                t0:32 = mem32[cur + bi.RubyMemRegion.kind]
                if t0:32 == bi.MEM_REGION_USABLE then
                    t0 = mem64[cur + bi.RubyMemRegion.base]
                    t1 = mem64[cur + bi.RubyMemRegion.len]
                    t1 += t0
                    if t1 >=u t0 then
                        if t0 <=u pa then
                            if t1 >=u pa_end then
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

    // smp_map_acpi_full(arg0=tbl_pa, cpu) -> (ret0=va [0 on err], ret1=mapped_len)
    // Maps 1 page first to read exact ACPI table Length (+4), remapping up to 64 KiB if larger than 4 KiB.
    align 4
    contract smp_map_acpi_full
        inputs    abi.arg0, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 352
        stack_net 0
    end
    smp_map_acpi_full:
        do
            let in_pa @ abi.arg0, pa @ abi.s0, va @ abi.s1, tlen @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                pa = in_pa
                if pa == 0 then
                    goto .fail
                end
                a0 := pa
                a1 = typ.PAGE_SIZE
                invoke vmm.vmm_map_fw_ro
                if r1 ~= err.OK then
                    goto .fail
                end
                va := r0
                tlen:32 = mem32[va + 4]
                if tlen <u 36 then
                    goto .unmap_fail
                end
                movi @t0, 65536
                if tlen >u t0 then
                    goto .unmap_fail
                end
                movi @t0, typ.PAGE_SIZE
                if tlen <=u t0 then
                    r0 := va
                    r1 := t0
                    goto .done
                end
                // Table spans > 4 KiB: unmap initial page and remap full length
                a0 := va
                a1 = typ.PAGE_SIZE
                invoke vmm.vmm_unmap_fw_ro
                a0 := pa
                a1 := tlen
                invoke vmm.vmm_map_fw_ro
                if r1 ~= err.OK then
                    goto .fail
                end
                r1 := tlen
                goto .done
            .unmap_fail:
                a0 := va
                a1 = typ.PAGE_SIZE
                invoke vmm.vmm_unmap_fw_ro
            .fail:
                r0 = 0
                r1 = 0
            .done:
            end
            ret
        end

    // smp_bringup_all(arg0=boot_va, cpu) -> ret0=online_cpu_count
    // Discovers secondary CPUs (full-length ACPI MADT via RO+NX fw window; bounds-checked FDT /cpus on arm64),
    // maps firmware-probed GICR frames via MPIDR affinity matching, verifies x86_64 PA 0x8000 is USABLE,
    // starts all APs, and frees temporary bringup pages cleanly.
    align 4
    contract smp_bringup_all
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 704
        stack_net 0
    end
    smp_bringup_all:
        do
            let in_boot @ abi.arg0
            let boot @ abi.s0, bsp_hw @ abi.s1, ap_cnt @ abi.s2, cid @ abi.s3, start_ns @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(rsdp_va: u64, sdt_va: u64, sdt_len: u64, is_xsdt: u64, sdt_cnt: u64, madt_va: u64, madt_len: u64, idx: u64, pas: u8[32], root_pa: u64, gicr_va: u64, gicr_sz: u64, all_acked: u64), align 16
                boot = in_boot
                invoke timer.timer_now_ns
                start_ns := r0

                // Init shootdown mailbox, locks, and BSP online count = 1
                addr @a0, tlb_shoot_lock
                invoke lck.lock_init
                addr @a0, stress_lock
                invoke lck.lock_init
                addr @a0, tlb_shoot_req
                invoke traps.traps_set_tlb_req
                addr @a0, smp_online_cnt
                a1 = 1
                invoke atom.store_release_u32

                // Honor firmware-probed PLAT_F_PSCI_HVC (fallback to boot_info.flags if unprobed)
                invoke plat.plat_get_info
                t1 = mem64[r0 + pt.PlatformInfo.flags]
                t0 = t1
                t0 &= (pt.PLAT_F_ACPI | pt.PLAT_F_DTB)
                if t0 ~= 0 then
                    t1 &= pt.PLAT_F_PSCI_HVC
                else
                    t1 = mem64[boot + bi.RubyBootInfo.flags]
                    t1 &= bi.BOOT_FLAG_PSCI_HVC
                end
                addr @t0, smp_use_hvc
                mem32[t0] = t1:32

                // Read live BSP hardware ID (LAPIC/x2APIC ID / MPIDR) and record in CpuLocal[0].hw_id
                invoke timer.timer_read_hw_id
                bsp_hw := r0
                mem32[cpu + tt.CpuLocal.hw_id] = bsp_hw:32
                addr @t0, ap_hw_ids
                mem64[t0] = bsp_hw
                ap_cnt = 0

                // ---- Step 1: Discover secondary APs ----
                t0 = SMP_IS_ARM64
                if t0 ~= 0 then
                    a0 = mem64[boot + bi.RubyBootInfo.dtb_phys]
                    if a0 ~= 0 then
                        a1 = mem64[boot + bi.RubyBootInfo.dtb_size]
                        if a1 == 0 then
                            // Probe totalsize from first 4 KiB via temporary fw_ro window
                            mem64[stack + frame.rsdp_va] = a0
                            a1 = typ.PAGE_SIZE
                            invoke vmm.vmm_map_fw_ro
                            if r1 == err.OK then
                                mem64[stack + frame.madt_va] = r0
                                a0 := r0
                                a0 += 4
                                invoke smp_hal.fdt_read_be32
                                mem64[stack + frame.madt_len] = r0
                                a0 = mem64[stack + frame.madt_va]
                                a1 = typ.PAGE_SIZE
                                invoke vmm.vmm_unmap_fw_ro
                                a0 = mem64[stack + frame.rsdp_va]
                                a1 = mem64[stack + frame.madt_len]
                            else
                                a1 = 0
                            end
                        end
                        if a1 >=u 40 then
                            movi @t0, smp_hal.FDT_MAX_SIZE
                            if a1 <=u t0 then
                                mem64[stack + frame.madt_len] = a1
                                a0 = mem64[boot + bi.RubyBootInfo.dtb_phys]
                                invoke vmm.vmm_map_fw_ro
                                if r1 == err.OK then
                                    mem64[stack + frame.madt_va] = r0
                                    a0 := r0
                                    a1 := bsp_hw
                                    addr @a2, ap_hw_ids
                                    a2 += 8                 // store APs at ap_hw_ids[1..]
                                    a3 = SMP_MAX_BOOT_APS
                                    invoke smp_hal.smp_parse_fdt_cpus
                                    ap_cnt := r0
                                    a0 = mem64[stack + frame.madt_va]
                                    a1 = mem64[stack + frame.madt_len]
                                    invoke vmm.vmm_unmap_fw_ro
                                    goto .disc_done
                                end
                            end
                        end
                    end
                end

                // ACPI RSDP -> XSDT/RSDT -> MADT ("APIC") mapping full table lengths up to 64 KiB
                a0 = mem64[boot + bi.RubyBootInfo.rsdp_phys]
                if a0 == 0 then
                    goto .disc_done
                end
                a1 = typ.PAGE_SIZE
                invoke vmm.vmm_map_fw_ro
                if r1 ~= err.OK then
                    goto .disc_done
                end
                mem64[stack + frame.rsdp_va] = r0
                a0 := r0
                invoke smp_hal.smp_parse_rsdp
                mem64[stack + frame.sdt_va] = r0            // temporarily hold sdt_pa across unmap
                mem64[stack + frame.is_xsdt] = r1
                a0 = mem64[stack + frame.rsdp_va]
                a1 = typ.PAGE_SIZE
                invoke vmm.vmm_unmap_fw_ro
                a0 = mem64[stack + frame.sdt_va]
                if a0 == 0 then
                    goto .disc_done
                end

                invoke smp_map_acpi_full
                if r0 == 0 then
                    goto .disc_done
                end
                mem64[stack + frame.sdt_va] = r0
                mem64[stack + frame.sdt_len] = r1
                a0 := r0
                a1 = mem64[stack + frame.is_xsdt]
                invoke smp_hal.smp_sdt_entry_count
                mem64[stack + frame.sdt_cnt] = r0
                t0 = 0
                mem64[stack + frame.idx] = t0
                t1 = mem64[stack + frame.sdt_cnt]
                while t0 <u t1 do
                    a0 = mem64[stack + frame.sdt_va]
                    a1 = mem64[stack + frame.is_xsdt]
                    a2 := t0
                    invoke smp_hal.smp_sdt_get_entry
                    if r0 ~= 0 then
                        a0 := r0
                        invoke smp_map_acpi_full
                        if r0 ~= 0 then
                            mem64[stack + frame.madt_va] = r0
                            mem64[stack + frame.madt_len] = r1
                            t0:32 = mem32[r0]
                            movi @t1, 0x43495041            // "APIC"
                            if t0:32 == t1:32 then
                                a0 := r0
                                a1 := bsp_hw
                                addr @a2, ap_hw_ids
                                a2 += 8
                                a3 = SMP_MAX_BOOT_APS
                                invoke smp_hal.smp_parse_madt
                                ap_cnt := r0
                                a0 = mem64[stack + frame.madt_va]
                                a1 = mem64[stack + frame.madt_len]
                                invoke vmm.vmm_unmap_fw_ro
                                break
                            end
                            a0 = mem64[stack + frame.madt_va]
                            a1 = mem64[stack + frame.madt_len]
                            invoke vmm.vmm_unmap_fw_ro
                        end
                    end
                    t0 = mem64[stack + frame.idx]
                    t0 += 1
                    mem64[stack + frame.idx] = t0
                    t1 = mem64[stack + frame.sdt_cnt]
                end
                a0 = mem64[stack + frame.sdt_va]
                a1 = mem64[stack + frame.sdt_len]
                invoke vmm.vmm_unmap_fw_ro

            .disc_done:
                addr @t0, smp_disc_aps
                mem32[t0] = ap_cnt:32
                if ap_cnt == 0 then
                    goto .done_bringup
                end

                // ---- Step 2: Allocate per-AP VM_GUARD_BOTH kstacks & private GDT/TSS/IST (or probed GICR frame) ----
                invoke vmm.vmm_get_kern_root_pa
                mem64[stack + frame.root_pa] = r0

                t0 = SMP_IS_ARM64
                if t0 ~= 0 then
                    // Map firmware-probed GICR discovery window ONCE and locate each AP by MPIDR affinity!
                    invoke plat.plat_get_info
                    t0 := r0
                    a0 = mem64[t0 + pt.PlatformInfo.gicr_pa]
                    a1 = mem64[t0 + pt.PlatformInfo.gicr_size]
                    if a0 == 0 then
                        invoke timer.timer_hw_addrs
                        a0 := r1
                        a1 = 0
                    end
                    if a1 == 0 then
                        a1 = ap_cnt
                        a1 += 1
                        a1 <<= 17                           // (ap_cnt + 1) * 128 KiB fallback
                    end
                    movi @t0, 0x1000000                     // cap at 16 MiB (128 GICv3 / 64 GICv4 CPUs)
                    if a1 >u t0 then
                        a1 := t0
                    end
                    mem64[stack + frame.gicr_sz] = a1
                    a2 = typ.MEM_ATTR_UC
                    invoke vmm.vmm_map_mmio
                    if r1 ~= err.OK then
                        goto .done_bringup
                    end
                    mem64[stack + frame.gicr_va] = r0
                end

                cid = 1
                while cid <=u ap_cnt do
                    // Allocate 4 order-0 pages from kernel reserve for VM_GUARD_BOTH stack slot `cid`
                    t0 = 0
                    mem64[stack + frame.idx] = t0
                    while t0 <u 4 do
                        a0 = 0
                        a1 = 1
                        invoke pmm.pmm_alloc_order
                        if r1 ~= err.OK then
                            goto .done_bringup
                        end
                        t0 = mem64[stack + frame.idx]
                        addr_stack @t1, frame.pas
                        mem64[t1 + t0 * 8] = r0
                        t0 += 1
                        mem64[stack + frame.idx] = t0
                    end

                    a0 := cid
                    addr_stack @t1, frame.pas
                    a1 = mem64[t1 + 0]
                    a2 = mem64[t1 + 8]
                    a3 = mem64[t1 + 16]
                    a4 = mem64[t1 + 24]
                    invoke vmm.vmm_map_kstack_slot
                    if r1 ~= err.OK then
                        goto .done_bringup
                    end
                    addr @t0, ap_kstack_tops
                    mem64[t0 + cid * 8] = r0

                    t0 = SMP_IS_ARM64
                    if t0 == 0 then
                        // x86_64: allocate order-2 (4 contiguous pages = 16 KiB) for per-AP GDT/TSS/IST1..3
                        a0 = 2
                        a1 = 1
                        invoke pmm.pmm_alloc_order
                        if r1 ~= err.OK then
                            goto .done_bringup
                        end
                        movi @t0, typ.RUBY_HHDM_BASE
                        r0 += t0
                        addr @t0, ap_priv_vas
                        mem64[t0 + cid * 8] = r0
                    else
                        // aarch64: match AP's exact redistributor frame by MPIDR via GICR_TYPER walk!
                        a0 = mem64[stack + frame.gicr_va]
                        a1 = mem64[stack + frame.gicr_sz]
                        addr @t0, ap_hw_ids
                        a2 = mem64[t0 + cid * 8]
                        invoke timer.a64_find_gicr_for_mpidr
                        if r0 == 0 then
                            goto .done_bringup
                        end
                        addr @t0, ap_priv_vas
                        mem64[t0 + cid * 8] = r0
                    end
                    cid += 1
                end

                // ---- Step 3: Prepare AP trampoline & start each AP sequentially ----
                t0 = SMP_IS_ARM64
                if t0 == 0 then
                    // Verify PA 0x8000 is strictly inside a MEM_REGION_USABLE span before touching low RAM!
                    a0 := boot
                    movi @a1, smp_hal.AP_TRAMP_PA_X64
                    invoke smp_is_page_usable
                    if r0 == 0 then
                        addr @a0, msg_tramp_unusable
                        invoke serial.write_cstr
                        goto .done_bringup
                    end

                    // Copy 16->32->64 trampoline to HHDM + tramp_pa and map identity VA tramp_pa -> PA tramp_pa RX
                    movi @a0, typ.RUBY_HHDM_BASE + smp_hal.AP_TRAMP_PA_X64
                    invoke smp_hal.smp_copy_x64_trampoline
                    movi @a0, smp_hal.AP_TRAMP_PA_X64
                    invoke vmm.vmm_map_low_tramp
                    if r0 ~= err.OK then
                        goto .done_bringup
                    end

                    // Send INIT IPI to all discovered APs first, then perform ONE Intel-MP-spec 10 ms reset settle wait
                    // (Intel SDM Vol. 3A §11.4.4.1) instead of serializing 10 ms per AP!
                    cid = 1
                    while cid <=u ap_cnt do
                        addr @t1, ap_hw_ids
                        a0 = mem64[t1 + cid * 8]
                        invoke timer.timer_send_init
                        cid += 1
                    end
                    movi @a0, 10000
                    invoke timer.timer_busy_wait_us

                    cid = 1
                    while cid <=u ap_cnt do
                        // Populate ApBootInfo mailbox at HHDM + (tramp_pa + 0x200)
                        movi @t0, typ.RUBY_HHDM_BASE + smp_hal.AP_MBOX_PA_X64
                        mem64[t0 + lt.ApBootInfo.cpu_id] = cid
                        addr @t1, ap_hw_ids
                        a1 = mem64[t1 + cid * 8]
                        mem64[t0 + lt.ApBootInfo.hw_id] = a1
                        a2 = mem64[stack + frame.root_pa]
                        mem64[t0 + lt.ApBootInfo.root_hi_pa] = a2
                        a2 = 0
                        mem64[t0 + lt.ApBootInfo.root_lo_pa] = a2
                        addr @t1, ap_kstack_tops
                        a2 = mem64[t1 + cid * 8]
                        mem64[t0 + lt.ApBootInfo.kstack_top] = a2
                        a0 := cid
                        invoke cpu_hal.cpu_get_local
                        movi @t0, typ.RUBY_HHDM_BASE + smp_hal.AP_MBOX_PA_X64
                        mem64[t0 + lt.ApBootInfo.cpu_local_va] = r0
                        addr @a2, ap_entry_high
                        mem64[t0 + lt.ApBootInfo.entry_va] = a2
                        a2 = 0
                        mem64[t0 + lt.ApBootInfo.ack_flag] = a2
                        invoke atom.fence_release

                        // Clear ap_ack_flags[cid]
                        addr @a0, ap_ack_flags
                        t0 = cid
                        t0 <<= 3
                        a0 += t0
                        a1 = 0
                        invoke atom.store_release_u64

                        // SIPI #1 -> poll ap_ack_flags[cid] >= 2 up to 200 us -> optional SIPI #2 + 100 ms ack wait
                        addr @t1, ap_hw_ids
                        a0 = mem64[t1 + cid * 8]
                        movi @a1, smp_hal.AP_TRAMP_PA_X64 >> 12
                        invoke timer.timer_send_sipi

                        invoke timer.timer_now_ns
                        movi @t0, 200000
                        r0 += t0
                        mem64[stack + frame.madt_va] = r0   // deadline_ns = now + 200 us
                    .poll_sipi:
                        addr @a0, ap_ack_flags
                        t0 = cid
                        t0 <<= 3
                        a0 += t0
                        invoke atom.load_acquire_u64
                        if r0 <u 2 then
                            invoke timer.timer_now_ns
                            t0 = mem64[stack + frame.madt_va]
                            if r0 <u t0 then
                                if_arch x86
                                    pause
                                elseif_arch aarch64
                                    yield
                                end
                                goto .poll_sipi
                            end
                        end

                        addr @a0, ap_ack_flags
                        t0 = cid
                        t0 <<= 3
                        a0 += t0
                        invoke atom.load_acquire_u64
                        if r0 <u 2 then
                            addr @t1, ap_hw_ids
                            a0 = mem64[t1 + cid * 8]
                            movi @a1, smp_hal.AP_TRAMP_PA_X64 >> 12
                            invoke timer.timer_send_sipi
                            // Wait up to 100 ms for AP to report ack_flag == 2 (online + IPI ready)
                            a0 := cid
                            invoke smp_wait_ap_ack
                        end
                        cid += 1
                    end

                    // Teardown: clear PML4[0] = 0 and broadcast global TLB shootdown across all online CPUs!
                    invoke vmm.vmm_unmap_low_tramp
                    a0 = lt.TLB_OP_ALL
                    a1 = 0
                    a2 = 0
                    invoke smp_tlb_shootdown
                else
                    // aarch64: build temporary 4-page identity TTBR0 for ap_trampoline_a64 PA and invoke PSCI CPU_ON
                    invoke smp_hal.smp_a64_tramp_va
                    movi @t0, typ.RUBY_KERNEL_VBASE
                    r0 -= t0
                    t0 = mem64[boot + bi.RubyBootInfo.kernel_phys_base]
                    r0 += t0
                    mem64[stack + frame.madt_va] = r0       // tramp_pa

                    // Allocate & zero 4 pages for identity TTBR0 (L0..L3) + 1 page for ApBootInfo mailbox
                    t0 = 0
                    mem64[stack + frame.idx] = t0
                    while t0 <u 4 do
                        a0 = 1
                        invoke pmm.pmm_alloc_zero_page
                        if r1 ~= err.OK then
                            // Free any already-allocated identity pages before aborting
                            t0 = mem64[stack + frame.idx]
                            while t0 ~= 0 do
                                t0 -= 1
                                mem64[stack + frame.idx] = t0
                                addr_stack @t1, frame.pas
                                a0 = mem64[t1 + t0 * 8]
                                a1 = 0
                                invoke pmm.pmm_free_order
                                t0 = mem64[stack + frame.idx]
                            end
                            goto .done_bringup
                        end
                        t0 = mem64[stack + frame.idx]
                        addr_stack @t1, frame.pas
                        mem64[t1 + t0 * 8] = r0
                        t0 += 1
                        mem64[stack + frame.idx] = t0
                    end
                    a0 = 0
                    a1 = 1
                    invoke pmm.pmm_alloc_order
                    if r1 ~= err.OK then
                        t0 = 4
                        mem64[stack + frame.idx] = t0
                        while t0 ~= 0 do
                            t0 -= 1
                            mem64[stack + frame.idx] = t0
                            addr_stack @t1, frame.pas
                            a0 = mem64[t1 + t0 * 8]
                            a1 = 0
                            invoke pmm.pmm_free_order
                            t0 = mem64[stack + frame.idx]
                        end
                        goto .done_bringup
                    end
                    mem64[stack + frame.rsdp_va] = r0       // mbox_pa

                    // Wire 1 identity RX leaf for tramp_pa across L0..L3
                    movi @t1, typ.RUBY_HHDM_BASE
                    a2 = mem64[stack + frame.madt_va]       // tramp_pa
                    addr_stack @a3, frame.pas
                    a0 = a2
                    a0 >>= 39
                    a0 &= 0x1ff
                    a1 = mem64[a3 + 0]
                    a1 += t1
                    t0 = mem64[a3 + 8]
                    t0 |= 3
                    mem64[a1 + a0 * 8] = t0

                    a0 = a2
                    a0 >>= 30
                    a0 &= 0x1ff
                    a1 = mem64[a3 + 8]
                    a1 += t1
                    t0 = mem64[a3 + 16]
                    t0 |= 3
                    mem64[a1 + a0 * 8] = t0

                    a0 = a2
                    a0 >>= 21
                    a0 &= 0x1ff
                    a1 = mem64[a3 + 16]
                    a1 += t1
                    t0 = mem64[a3 + 24]
                    t0 |= 3
                    mem64[a1 + a0 * 8] = t0

                    a0 = a2
                    a0 >>= 12
                    a0 &= 0x1ff
                    a1 = mem64[a3 + 24]
                    a1 += t1
                    movi @t0, typ.PAGE_MASK
                    a2 &= t0
                    movi @t0, 0x0040000000000783            // UXN | AF | SH_IS | AP_RO | PAGE
                    a2 |= t0
                    mem64[a1 + a0 * 8] = a2

                    // Clean PT pages to PoC for MMU-off APs
                    t0 = 0
                    mem64[stack + frame.idx] = t0
                    while t0 <u 4 do
                        addr_stack @t1, frame.pas
                        a0 = mem64[t1 + t0 * 8]
                        movi @t1, typ.RUBY_HHDM_BASE
                        a0 += t1
                        a1 = typ.PAGE_SIZE
                        invoke smp_hal.smp_a64_clean_poc
                        t0 = mem64[stack + frame.idx]
                        t0 += 1
                        mem64[stack + frame.idx] = t0
                    end

                    t0 = 1
                    mem64[stack + frame.all_acked] = t0
                    cid = 1
                    while cid <=u ap_cnt do
                        movi @t0, typ.RUBY_HHDM_BASE
                        t1 = mem64[stack + frame.rsdp_va]
                        t0 += t1
                        mem64[t0 + lt.ApBootInfo.cpu_id] = cid
                        addr @t1, ap_hw_ids
                        a1 = mem64[t1 + cid * 8]
                        mem64[t0 + lt.ApBootInfo.hw_id] = a1
                        a2 = mem64[stack + frame.root_pa]
                        mem64[t0 + lt.ApBootInfo.root_hi_pa] = a2
                        addr_stack @t1, frame.pas
                        a2 = mem64[t1 + 0]
                        mem64[t0 + lt.ApBootInfo.root_lo_pa] = a2
                        addr @t1, ap_kstack_tops
                        a2 = mem64[t1 + cid * 8]
                        mem64[t0 + lt.ApBootInfo.kstack_top] = a2
                        addr @a2, ap_entry_high
                        mem64[t0 + lt.ApBootInfo.entry_va] = a2
                        a0 := t0
                        a1 = lt.ApBootInfo.SIZE
                        invoke smp_hal.smp_a64_clean_poc

                        addr @a0, ap_ack_flags
                        t0 = cid
                        t0 <<= 3
                        a0 += t0
                        a1 = 0
                        invoke atom.store_release_u64

                        addr @t1, ap_hw_ids
                        a0 = mem64[t1 + cid * 8]
                        a1 = mem64[stack + frame.madt_va]
                        a2 = mem64[stack + frame.rsdp_va]
                        addr @t0, smp_use_hvc
                        a3:32 = mem32[t0]
                        invoke smp_hal.smp_psci_cpu_on
                        if r0 ~= 0 then
                            movi @t0, 0xfffffffc            // PSCI_ALREADY_ON (-4)
                            if r0:32 ~= t0:32 then
                                cid += 1
                                continue
                            end
                        end

                        a0 := cid
                        invoke smp_wait_ap_ack
                        addr @a0, ap_ack_flags
                        t0 = cid
                        t0 <<= 3
                        a0 += t0
                        invoke atom.load_acquire_u64
                        if r0 <u 2 then
                            t0 = 0
                            mem64[stack + frame.all_acked] = t0
                        end
                        cid += 1
                    end

                    // Free the 5 temporary ARM64 AP bringup pages once every AP has entered higher half (EPD0=1)!
                    t0 = mem64[stack + frame.all_acked]
                    if t0 ~= 0 then
                        t0 = 0
                        mem64[stack + frame.idx] = t0
                        while t0 <u 4 do
                            addr_stack @t1, frame.pas
                            a0 = mem64[t1 + t0 * 8]
                            a1 = 0
                            invoke pmm.pmm_free_order
                            t0 = mem64[stack + frame.idx]
                            t0 += 1
                            mem64[stack + frame.idx] = t0
                        end
                        a0 = mem64[stack + frame.rsdp_va]
                        a1 = 0
                        invoke pmm.pmm_free_order
                    end
                end

            .done_bringup:
                invoke timer.timer_now_ns
                r0 -= start_ns
                t0 = 1000
                // rough us via >> 10 (~1.024 us, avoids div)
                r0 >>= 10
                addr @t0, smp_bringup_us
                mem64[t0] = r0
                addr @a0, smp_online_cnt
                invoke atom.load_acquire_u32
            end
            ret
        end

    // ---- M3 Test 1: All 4 CPUs Online <= 500 ms + G3 Audit (PML4[0] == 0) ----
    align 4
    contract test_smp_online_and_g3
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    test_smp_online_and_g3:
        do
            let in_boot @ abi.arg0, boot @ abi.s0, n @ abi.s1
            let a0 @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, align 16
                boot = in_boot
                invoke smp_online_count
                n := r0
                if n <u 4 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                addr @t0, smp_bringup_us
                t0 = mem64[t0]
                movi @a0, 500000                            // <= 500 ms ceiling
                if t0 >u a0 then
                    r0 = err.ERR_TIMED_OUT
                    goto .done
                end
                // Verify G3 W^X, RAM-only HHDM, and PML4[0] == 0 after AP trampoline teardown
                a0 := boot
                invoke vmm.vmm_audit_wx_and_hhdm
            .done:
            end
            ret
        end

    // ---- M3 Test 2: 100k Cross-CPU Ticket SpinLock Stress + Lock-Order Inversion Check ----
    align 4
    contract test_spinlock_100k_and_order
        inputs    cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 160
        stack_net 0
    end
    test_spinlock_100k_and_order:
        do
            let saved @ abi.s0, online @ abi.s1, res @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                invoke smp_online_count
                online := r0
                addr @t0, stress_counter
                a0 = 0
                mem64[t0] = a0

                // Launch 25,000 increments on every AP + 25,000 on BSP = 100,000 total on -smp 4
                a0 = WORK_LOCK_100K
                invoke smp_run_ap_work
                movi @a0, 25000
                invoke smp_do_lock_chunk
                invoke smp_wait_ap_work
                if r0 ~= 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                movi @t0, 25000
                t0 *= online
                addr @a0, stress_counter
                a0 = mem64[a0]
                if a0 ~= t0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                // Verify lock-order verifier rejects rank inversion (hold RUNQUEUE(7), test VMSPACE(3) -> ERR_BUSY)
                addr @a0, stress_lock
                a1 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_take
                saved := r0
                a0 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_check_order_only
                res := r0
                addr @a0, stress_lock
                a1 := saved
                a2 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_release
                t0 = err.ERR_BUSY
                if res ~= t0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    // ---- M3 Test 3: 100k Cross-CPU Per-CPU Page Magazine Stress + Exact Page Conservation ----
    align 4
    contract test_pmm_magazine_smp_100k
        inputs    cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 288
        stack_net 0
    end
    test_pmm_magazine_smp_100k:
        do
            let free0 @ abi.s0, bsp_err @ abi.s1
            let a0 @ abi.arg0, r0 @ abi.ret0

            frame save abi.lr, abi.s0, abi.s1, align 16
                invoke pmm.pmm_stats
                free0 := r0

                a0 = WORK_PMM_MAG_100K
                invoke smp_run_ap_work
                movi @a0, 25000
                invoke smp_do_pmm_mag_chunk
                bsp_err := r0
                invoke smp_wait_ap_work
                if bsp_err ~= err.OK then
                    r0 := bsp_err
                    goto .done
                end
                if r0 ~= 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                // Exact page conservation across buddy + all 4 per-CPU magazines!
                invoke pmm.pmm_stats
                if r0 ~= free0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    // ---- M3 Test 4: Live 4-CPU TLB Shootdown Coherency + RESCHED IPI Delivery ----
    align 4
    contract test_tlb_shootdown_and_resched_ipi
        inputs    cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 320
        stack_net 0
    end
    test_tlb_shootdown_and_resched_ipi:
        do
            let pa_a @ abi.s0, pa_b @ abi.s1, test_va @ abi.s2, res @ abi.s3, online @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                res = err.ERR_INVAL
                invoke smp_online_count
                online := r0
                movi @test_va, typ.RUBY_VMALLOC_BASE + 0x200000
                addr @t0, stress_test_va
                mem64[t0] = test_va

                // Allocate 2 distinct backing pages A (0x1111...) and B (0x2222...)
                a0 = 0
                a1 = 1
                invoke pmm.pmm_alloc_order
                if r1 ~= err.OK then
                    goto .done
                end
                pa_a := r0
                a0 = 0
                a1 = 1
                invoke pmm.pmm_alloc_order
                if r1 ~= err.OK then
                    goto .free_a
                end
                pa_b := r0

                movi @t0, typ.RUBY_HHDM_BASE
                movi @t1, 0x1111222233334444
                mem64[t0 + pa_a] = t1
                movi @t1, 0x5555666677778888
                mem64[t0 + pa_b] = t1

                // 1 & 2. Map test_va -> pa_a (prime TLBs on all 4 CPUs), then remap -> pa_b + TLB_SHOOTDOWN!
                a0 = 0
                while a0 <u 2 do
                    if a0 == 0 then
                        a1 := pa_a
                        movi @t0, 0x1111222233334444
                    else
                        a1 := pa_b
                        movi @t0, 0x5555666677778888
                    end
                    addr @t1, stress_expect_val
                    mem64[t1] = t0
                    res := a0                           // save pass index across calls
                    a0 := test_va
                    a2 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                    a3 = typ.MEM_ATTR_WB
                    invoke vmm.vmm_map_page
                    if r0 ~= err.OK then
                        res = err.ERR_INVAL
                        goto .unmap_out
                    end
                    a0 = lt.TLB_OP_PAGE
                    a1 := test_va
                    a2 = 1
                    invoke smp_tlb_shootdown
                    a0 = WORK_TLB_READ
                    invoke smp_run_ap_work
                    invoke smp_wait_ap_work
                    if r0 ~= 0 then
                        res = err.ERR_INVAL
                        goto .unmap_out
                    end
                    a0 := res
                    a0 += 1
                    res = err.ERR_INVAL
                end

                // 3. Verify RESCHED IPI delivery across all APs
                a0 = SMP_RESCHED_VEC
                invoke timer.timer_send_ipi_all_others
                a0 = 1000
                invoke timer.timer_busy_wait_us
                a1 = 1
                while a1 <u online do
                    a0 := a1
                    invoke cpu_hal.cpu_get_local
                    t1:32 = mem32[r0 + tt.CpuLocal.need_resched]
                    if t1:32 == 0 then
                        goto .unmap_out
                    end
                    a1 += 1
                end
                res = err.OK

            .unmap_out:
                a0 := test_va
                invoke vmm.vmm_unmap_page
                a0 = lt.TLB_OP_PAGE
                a1 := test_va
                a2 = 1
                invoke smp_tlb_shootdown
            .free_both:
                a0 := pa_b
                a1 = 0
                invoke pmm.pmm_free_order
            .free_a:
                a0 := pa_a
                a1 = 0
                invoke pmm.pmm_free_order
            .done:
                r0 := res
            end
            ret
        end

    // ---- M3 Test 5: 4-CPU Deliberate r15/x28 Pin Clobber Under Live IPI & Timer Torture ----
    align 4
    contract test_pin_clobber_under_irq_4cpu
        inputs    cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, cpu, flags
        stack_max 128
        stack_net 0
    end
    test_pin_clobber_under_irq_4cpu:
        do
            let i @ abi.s0, bsp_res @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0

            frame save abi.lr, abi.s0, abi.s1, align 16
                // Launch torture on all 3 APs (each waits for >= 6 IRQs while r15/x28 is poisoned!)
                a0 = WORK_PIN_TORTURE
                invoke smp_run_ap_work

                // Hammer 12 RESCHED IPIs across all APs spaced by 200 us
                i = 12
                while i ~= 0 do
                    a0 = SMP_RESCHED_VEC
                    invoke timer.timer_send_ipi_all_others
                    a0 = 200
                    invoke timer.timer_busy_wait_us
                    i -= 1
                end

                invoke smp_wait_ap_work
                if r0 ~= 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                // Now run the same pin-clobber-under-IRQ torture on BSP using live 1 ms local timer IRQs
                invoke cpu_hal.irq_enable
                a0 = 1
                invoke timer.timer_arm_oneshot_ms
                a0 = 1
                movi @a1, 0xdeadbeefcafebabe
                invoke cpu_hal.cpu_torture_clobber_under_irq
                bsp_res := r0
                invoke cpu_hal.irq_disable
                r0 := bsp_res
            .done:
            end
            ret
        end
end
