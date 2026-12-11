// src/l3_core/core.asm — L3 Core: Jobs, Procs, Threads, Handles, VmObj, VmSpace, Futex, Job-Fair SMP Sched & EXE1 Loader
// Spec: docs/spec/01-architecture-and-objects.md, 03-memory-and-vmm.md, 04-arch-hal-traps-and-scheduling.md, 05-syscall-abi-ports-and-ipc.md, 11-gex-executable-format.md

import "std/atomic.asm" as atom
import "std/mem.asm" as smem
import "exe/abi/exe.asm" as gex_abi
import "exe/exe.asm" as sgex
import "l0/errors.asm" as err
import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/trap_types.asm" as tt
import "l0/lock_types.asm" as lt
import "l0/sys_types.asm" as st
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/platform_types.asm" as pt
import "l1/mmio.asm" as mmio
import "l1/platform.asm" as plat
import "l1/cpu.asm" as cpu_hal
import "l1/traps.asm" as traps
import "l1/timer.asm" as timer
import "l1/tlb.asm" as tlb
import "l1/uaccess.asm" as uacc
import "l1/lock.asm" as lck
import "l1/fpu.asm" as fpu_hal
import "l1/context.asm" as ctx_hal
import "l1/serial.asm" as serial
import "l2/pmm.asm" as pmm
import "l2/vmm.asm" as vmm
import "l2/syspage.asm" as sysp
import "l2/port_ring_math.asm" as rmath

if_arch x86
    CORE_ARCH_ID      = 1
    CORE_EXE_ARCH     = gex_abi.EXE_ARCH_X64
    CORE_TLB_VEC      = tt.VEC_TLB_SHOOTDOWN_X64
    CORE_RESCHED_VEC  = tt.VEC_RESCHED_X64
    CORE_PROCHALT_VEC = tt.VEC_PROC_HALT_X64
    CORE_USER_L4_END  = 256
    CORE_HUGE_MASK    = 0x80
    CORE_HUGE_VAL     = 0x80
elseif_arch aarch64
    CORE_ARCH_ID      = 2
    CORE_EXE_ARCH     = gex_abi.EXE_ARCH_ARM64
    CORE_TLB_VEC      = tt.SGI_TLB_SHOOTDOWN_A64
    CORE_RESCHED_VEC  = tt.SGI_RESCHED_A64
    CORE_PROCHALT_VEC = tt.SGI_PROC_HALT_A64
    CORE_USER_L4_END  = 512
    CORE_HUGE_MASK    = 2
    CORE_HUGE_VAL     = 0
end

CORE_PT_ADDR_MASK  = 0x0000fffffffff000
VMO_MAX_PAGES      = 131072                 // 512 MiB max single VmObj (order-8 PA array = 1 MiB)
REAP_MAX_SPACES    = 16
REAP_MAX_VMOS      = 64
PROC_VMSPACE_NONE  = 0xffffffff             // Detached/no VmSpace sentinel (NEVER 0 = PID 1!)
USER_CANONICAL_END = 0x0000800000000000     // Exclusive canonical lower-half upper bound
VM_FLAGS_KNOWN     = mm.VM_FIXED | mm.VM_RESERVE_ONLY | mm.VM_GUARD_LOW | mm.VM_GUARD_HIGH | mm.VM_HUGE_HINT | mm.VM_HUGE_REQUIRE | mm.VM_SHARED | mm.VM_POPULATE
CHILD_SELF_JOB_RIGHTS = typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_INSPECT | typ.RIGHT_DUP | typ.RIGHT_SPAWN

USER_PIC_BASE      = 0x0000000000400000
USER_STACK_TOP     = 0x0000000020000000
USER_DEFAULT_STACK = 262144
USER_NEXT_VA_INIT  = 0x0000000040000000
EXE_MAX_IMAGE_BYTES = 4194304               // 4 MiB max mapped segment payload (seg_payload_end)
EXE_MAX_FILE_BYTES  = 33554432              // 32 MiB max total EXE1 file_bytes including unmapped DEP0/SRC0 tail
SPAWN_INTERNAL_VMO  = 1 << 30               // Internal-only flag: spawn zero-copy directly from sealed image VmObj
CORE_MAX_CPUS      = 64
SCHED_MIN_SLICE_NS = 50000                  // 50 us minimum timer slice clamp
SCHED_MAX_IDLE_NS  = 1000000000             // 1 s maximum BSP tickless idle timer clamp
SCHED_AFFINITY_NS  = 250000                 // 0.25 ms home_cpu cache affinity bias window
HANDLE_SLOT_SHIFT  = 7                      // 1 << 7 == 128 == st.MAX_HANDLES_PER_PROC
assert (1 << HANDLE_SLOT_SHIFT) == st.MAX_HANDLES_PER_PROC
assert st.MAX_VMSPACES <= 254               // ARMv8.0 8-bit ASID 1..254 safety
assert ipc.ChanEndRec.SIZE == ipc.StreamEndRec.SIZE
assert ipc.ChanEndRec.in_use == ipc.StreamEndRec.in_use
assert ipc.ChanEndRec.ref_count == ipc.StreamEndRec.ref_count
assert ipc.ChanEndRec.max_msgs == ipc.StreamEndRec.cap_bytes
assert ipc.ChanEndRec.head == ipc.StreamEndRec.head
assert ipc.ChanEndRec.tail == ipc.StreamEndRec.tail
assert ipc.ChanEndRec.slots_va == ipc.StreamEndRec.ring_va
CONSOLE_STREAM_IDX = 1

// Kernel-private attached SPSC ring state (64B, parallel to ports_pool[MAX_PORTS])
struct PortRingState, layout=c
    attached:         u32                   // +0x00  0=copy mode, 1=mapped SPSC ring attached
    sq_busy:          u32                   // +0x04  1 while SQ doorbell is draining
    sq_owner_proc_id: u64                   // +0x08  monotonic ProcObj.id (immune to slot reuse!)
    sq_cap:           u16                   // +0x10  32
    sq_mask:          u16                   // +0x12  31
    cq_cap:           u16                   // +0x14  32
    cq_mask:          u16                   // +0x16  31
    sq_tail:          u32                   // +0x18  kernel shadow SQ tail
    seen_sq_head:     u32                   // +0x1C  last validated monotonic SQ user head
    cq_head:          u32                   // +0x20  kernel shadow CQ head
    seen_cq_tail:     u32                   // +0x24  last validated monotonic CQ user tail
    sq_vmo_idx:       u32                   // +0x28  pinned SQ VmObj index
    cq_vmo_idx:       u32                   // +0x2C  pinned CQ VmObj index
    sq_page0_va:      u64                   // +0x30  HHDM VA of SQ page 0
    cq_page0_va:      u64                   // +0x38  HHDM VA of CQ page 0
end
assert PortRingState.SIZE == 64

// Cache-line-padded per-CPU lock-free SeqLock telemetry (64B, zero false sharing)
struct CpuTelemLine, layout=c
    seq:      u32                           // +0x00 odd = writer active, even = consistent snapshot
    _pad0:    u32                           // +0x04
    busy_ns:  u64                           // +0x08
    switches: u64                           // +0x10
    syscalls: u64                           // +0x18
    irqs:     u64                           // +0x20
    _pad1:    u8[24]                        // +0x28 full 64B cache line (zero false sharing!)
end
assert CpuTelemLine.SIZE == 64
assert CpuTelemLine.seq == 0

region bss, nobits, align=64
    core_lock:          reserve u8[lt.SpinLock.SIZE]
    ipc_lock:           reserve u8[lt.SpinLock.SIZE]
    futex_lock:         reserve u8[lt.SpinLock.SIZE]
    sched_lock:         reserve u8[lt.SpinLock.SIZE]
    core_tlb_lock:      reserve u8[lt.SpinLock.SIZE]
    core_tlb_busy:      reserve u64
    core_tlb_req:       reserve u8[lt.TlbShootdownReq.SIZE]

    core_online_cpus:   reserve u64
    core_next_id:       reserve u64
    core_kstack_slot:   reserve u64
    core_next_asid:     reserve u64
    core_sched_active:  reserve u32
    core_pid1_exit:     reserve u64
    dev_cb_ptr:         reserve u64
    dev_teardown_any:   reserve u64
    dev_teardown_pending: reserve u8[st.MAX_PROCS]
    align 8
    core_reap_busy:     reserve u64
    core_reap_needed:   reserve u64
    sched_min_job_vruntime: reserve u64
    reap_sp_idx:        reserve u32[REAP_MAX_SPACES]
    reap_sp_asid:       reserve u32[REAP_MAX_SPACES]
    reap_sp_root:       reserve u64[REAP_MAX_SPACES]
    reap_vm_idx:        reserve u32[REAP_MAX_VMOS]

    cpu_idle_tid:       reserve u32[CORE_MAX_CPUS]
    cpu_cur_tid:        reserve u32[CORE_MAX_CPUS]
    cpu_last_ts:        reserve u64[CORE_MAX_CPUS]
    cpu_sched_irq:      reserve u64[CORE_MAX_CPUS]
    align 64
    cpu_telem:          reserve u8[CORE_MAX_CPUS * CpuTelemLine.SIZE]

    jobs_pool:          reserve u8[st.MAX_JOBS * st.JobObj.SIZE]
    procs_pool:         reserve u8[st.MAX_PROCS * st.ProcObj.SIZE]
    threads_pool:       reserve u8[st.MAX_THREADS * st.ThreadObj.SIZE]
    align 16
    fpu_pool:           reserve u8[st.MAX_THREADS * st.FPU_STATE_BYTES]
    vmobjs_pool:        reserve u8[st.MAX_VMOBJS * st.VmObjRec.SIZE]
    vmspaces_pool:      reserve u8[st.MAX_VMSPACES * st.VmSpaceRec.SIZE]
    vmas_pool:          reserve u8[st.MAX_VMSPACES * st.MAX_VMAS_PER_SPACE * st.VmaNode.SIZE]
    handles_pool:       reserve u8[st.MAX_PROCS * st.MAX_HANDLES_PER_PROC * st.HandleEntry.SIZE]
    ports_pool:         reserve u8[ipc.MAX_PORTS * ipc.PortObj.SIZE]
    port_rings_pool:    reserve u8[ipc.MAX_PORTS * PortRingState.SIZE]
    binds_pool:         reserve u8[ipc.MAX_PORT_BINDS * ipc.PortBindRec.SIZE]
    timers_pool:        reserve u8[ipc.MAX_PORT_TIMERS * ipc.PortTimerRec.SIZE]
    chans_pool:         reserve u8[ipc.MAX_CHAN_PAIRS * 2 * ipc.ChanEndRec.SIZE]
    streams_pool:       reserve u8[ipc.MAX_STREAM_PAIRS * 2 * ipc.StreamEndRec.SIZE]

    // Scratch buffers protected by core_lock (never on 16 KiB kernel stack!)
    gex_policy_buf:     reserve u8[sgex.ExePolicy.SIZE]
    gex_info_buf:       reserve u8[sgex.ExeInfo.SIZE]
    console_rx_buf:     reserve u8[256]
    console_rx_head:    reserve u32
    console_rx_tail:    reserve u32
end

region text
    // ---- Compact Leaf Pool-Slot, Lock & Utility Helpers ----
    // Pool-slot leaf helpers take index in abi.t0, return pointer in abi.t0, and clobber ONLY {abi.t0, abi.t1, flags}
    // (preserving all abi.arg0..arg5 and abi.ret0..ret1 registers on both sysv_x64 and aapcs64!).
    align 4
    contract proc_slot
        inputs    abi.t0
        outputs   abi.t0
        clobbers  abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    proc_slot:
        do
            let t0 @ abi.t0, t1 @ abi.t1
            movi @t1, st.ProcObj.SIZE
            t0 *= t1
            addr @t1, procs_pool
            t0 += t1
            ret
        end

    align 4
    contract thread_slot
        inputs    abi.t0
        outputs   abi.t0
        clobbers  abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    thread_slot:
        do
            let t0 @ abi.t0, t1 @ abi.t1
            movi @t1, st.ThreadObj.SIZE
            t0 *= t1
            addr @t1, threads_pool
            t0 += t1
            ret
        end

    align 4
    contract job_slot
        inputs    abi.t0
        outputs   abi.t0
        clobbers  abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    job_slot:
        do
            let t0 @ abi.t0, t1 @ abi.t1
            movi @t1, st.JobObj.SIZE
            t0 *= t1
            addr @t1, jobs_pool
            t0 += t1
            ret
        end

    align 4
    contract vmo_slot
        inputs    abi.t0
        outputs   abi.t0
        clobbers  abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    vmo_slot:
        do
            let t0 @ abi.t0, t1 @ abi.t1
            t0 <<= 6
            addr @t1, vmobjs_pool
            t0 += t1
            ret
        end

    align 4
    contract space_slot
        inputs    abi.t0
        outputs   abi.t0
        clobbers  abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    space_slot:
        do
            let t0 @ abi.t0, t1 @ abi.t1
            t0 <<= 6
            addr @t1, vmspaces_pool
            t0 += t1
            ret
        end

    align 4
    contract port_slot
        inputs    abi.t0
        outputs   abi.t0
        clobbers  abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    port_slot:
        do
            let t0 @ abi.t0, t1 @ abi.t1
            t0 <<= 6
            addr @t1, ports_pool
            t0 += t1
            ret
        end

    align 4
    contract port_ring_slot
        inputs    abi.t0
        outputs   abi.t0
        clobbers  abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    port_ring_slot:
        do
            let t0 @ abi.t0, t1 @ abi.t1
            t0 <<= 6
            addr @t1, port_rings_pool
            t0 += t1
            ret
        end

    align 4
    contract stream_slot
        inputs    abi.t0
        outputs   abi.t0
        clobbers  abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    stream_slot:
        do
            let t0 @ abi.t0, t1 @ abi.t1
            movi @t1, ipc.StreamEndRec.SIZE
            t0 *= t1
            addr @t1, streams_pool
            t0 += t1
            ret
        end

    align 4
    contract chan_slot
        inputs    abi.t0
        outputs   abi.t0
        clobbers  abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    chan_slot:
        do
            let t0 @ abi.t0, t1 @ abi.t1
            movi @t1, ipc.ChanEndRec.SIZE
            t0 *= t1
            addr @t1, chans_pool
            t0 += t1
            ret
        end

    align 4
    contract bind_slot
        inputs    abi.t0
        outputs   abi.t0
        clobbers  abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    bind_slot:
        do
            let t0 @ abi.t0, t1 @ abi.t1
            movi @t1, ipc.PortBindRec.SIZE
            t0 *= t1
            addr @t1, binds_pool
            t0 += t1
            ret
        end

    // vma_ptr(arg0=space_idx, arg1=vma_idx) -> ret0=&VmaNode
    align 4
    contract vma_ptr
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    vma_ptr:
        do
            let sp_i @ abi.arg0, vi @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            r0 := sp_i
            movi @t0, st.MAX_VMAS_PER_SPACE * st.VmaNode.SIZE
            r0 *= t0
            addr @t0, vmas_pool
            r0 += t0
            t0 := vi
            movi @t1, st.VmaNode.SIZE
            t0 *= t1
            r0 += t0
            ret
        end

    // core_lock_take(cpu) -> ret0=saved_irq
    align 4
    contract core_lock_take
        inputs    cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 48
        stack_net 0
    end
    core_lock_take:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1
            addr @a0, core_lock
            a1 = lt.LOCK_RANK_JOB
            tail_invoke lck.lock_take
        end

    // core_lock_release(arg0=saved_irq, cpu)
    align 4
    contract core_lock_release
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, flags
        stack_max 48
        stack_net 0
    end
    core_lock_release:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            a1 := a0
            addr @a0, core_lock
            a2 = lt.LOCK_RANK_JOB
            tail_invoke lck.lock_release
        end

    // core_lock_resolve_cur(arg0=h, arg1=req_kind, arg2=req_rights, arg3=out_saved_ptr, cpu) -> (ret0=obj_idx, ret1=err, t0=pidx)
    // Takes core_lock(1) and resolves `h` in current Proc. On error, releases core_lock(1) automatically and returns (0, err).
    // On OK, leaves core_lock(1) held, stores saved_irq into [out_saved_ptr], and returns (obj_idx, OK, t0=pidx).
    align 4
    contract core_lock_resolve_cur
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0, abi.ret1, abi.t0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 112
        stack_net 0
    end
    core_lock_resolve_cur:
        do
            let in_h @ abi.arg0, in_k @ abi.arg1, in_r @ abi.arg2, in_out @ abi.arg3
            let h @ abi.s0, rk @ abi.s1, rr @ abi.s2, out_p @ abi.s3, pidx @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                h = in_h
                rk = in_k
                rr = in_r
                out_p = in_out
                invoke core_cur_proc_idx
                pidx := r0
                invoke core_lock_take
                mem64[out_p] = r0

                a0 := pidx
                a1 := h
                a2 := rk
                a3 := rr
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    h := r1
                    a0 = mem64[out_p]
                    invoke core_lock_release
                    r0 = 0
                    r1 := h
                end
                t0 := pidx
            end
            ret
        end

    // core_lock_resolve_any_cur(arg0=h, arg1=req_kind, arg2=any_rights_mask, arg3=out_saved_ptr, cpu) -> (ret0=obj_idx, ret1=err, t0=pidx)
    // Takes core_lock(1), resolves `h` in current Proc, and requires (entry.rights & any_rights_mask) != 0.
    // On error, releases core_lock(1) automatically and returns (0, err). On OK, leaves core_lock(1) held.
    align 4
    contract core_lock_resolve_any_cur
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0, abi.ret1, abi.t0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 112
        stack_net 0
    end
    core_lock_resolve_any_cur:
        do
            let in_h @ abi.arg0, in_k @ abi.arg1, in_any @ abi.arg2, in_out @ abi.arg3
            let h @ abi.s0, rk @ abi.s1, rany @ abi.s2, out_p @ abi.s3, pidx @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                h = in_h
                rk = in_k
                rany = in_any
                out_p = in_out
                invoke core_cur_proc_idx
                pidx := r0
                invoke core_lock_take
                mem64[out_p] = r0

                a0 := pidx
                a1 := h
                a2 := rk
                a3 = 0
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    h := r1
                    a0 = mem64[out_p]
                    invoke core_lock_release
                    r0 = 0
                    r1 := h
                    t0 := pidx
                    goto .done
                end
                rk := r0                                // save obj_idx
                a0 := pidx
                a1 = h
                a1 &= 0xffff
                invoke handle_slot_ptr
                t0:32 = mem32[r0 + st.HandleEntry.rights]
                t0 &= rany
                if t0 == 0 then
                    a0 = mem64[out_p]
                    invoke core_lock_release
                    r0 = 0
                    r1 = err.ERR_ACCESS
                    t0 := pidx
                    goto .done
                end
                r0 := rk
                r1 = err.OK
                t0 := pidx
            .done:
            end
            ret
        end

    // ipc_lock_take(cpu) -> ret0=saved_irq
    align 4
    contract ipc_lock_take
        inputs    cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 48
        stack_net 0
    end
    ipc_lock_take:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1
            addr @a0, ipc_lock
            a1 = lt.LOCK_RANK_PORT
            tail_invoke lck.lock_take
        end

    // ipc_lock_release(arg0=saved_irq, cpu)
    align 4
    contract ipc_lock_release
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, flags
        stack_max 48
        stack_net 0
    end
    ipc_lock_release:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            a1 := a0
            addr @a0, ipc_lock
            a2 = lt.LOCK_RANK_PORT
            tail_invoke lck.lock_release
        end

    // bytes_to_buddy_order(arg0=bytes) -> (ret0=order, ret1=alloc_bytes)
    align 4
    contract bytes_to_buddy_order
        inputs    abi.arg0
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.ret0, abi.ret1, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    bytes_to_buddy_order:
        do
            let need @ abi.arg0, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            t0 := need
            r0 = 0
            r1 = typ.PAGE_SIZE
            while r1 <u t0 do
                r0 += 1
                r1 <<= 1
            end
            ret
        end

    // mod_u32(arg0=val, arg1=cap) -> ret0=(val % cap)
    align 4
    contract mod_u32
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    mod_u32:
        do
            let val @ abi.arg0, cap @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0
            if_arch x86
                mov eax, @val:32
                mov @t0:32, @cap:32
                xor edx, edx
                div @t0:32
                mov @r0:32, edx
            elseif_arch aarch64
                udiv @t0:32, @val:32, @cap:32
                msub @r0:32, @t0:32, @cap:32, @val:32
            end
            ret
        end

    // handle_invalidate_entry(arg0=ent_ptr) — clear obj_kind and saturate-bump generation
    align 4
    contract handle_invalidate_entry
        inputs    abi.arg0
        outputs   none
        clobbers  abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    handle_invalidate_entry:
        do
            let ent @ abi.arg0, t0 @ abi.t0, t1 @ abi.t1
            t0 = 0
            mem16[ent + st.HandleEntry.obj_kind] = t0
            t0:32 = mem32[ent + st.HandleEntry.gen]
            movi @t1, 0xffffffff
            if t0:32 <u t1:32 then
                t0:32 += 1
                mem32[ent + st.HandleEntry.gen] = t0:32
            end
            ret
        end

    // core_vmo_unmap_ref_locked(arg0=vmo_idx, arg1=prot) -> ret0=vmo_id (0 if none/invalid)
    // Caller holds core_lock(1). Decrements map_count, write_maps (if VM_PROT_WRITE), and ref_count on VmObjRec.
    align 4
    contract core_vmo_unmap_ref_locked
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    core_vmo_unmap_ref_locked:
        do
            let vidx @ abi.arg0, prot @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if vidx >=u st.MAX_VMOBJS then
                r0 = 0
                ret
            end
            t0 := vidx
            t0 <<= 6
            addr @t1, vmobjs_pool
            t0 += t1
            r0 = mem64[t0 + st.VmObjRec.id]
            t1:32 = mem32[t0 + st.VmObjRec.map_count]
            if t1:32 ~= 0 then
                t1:32 -= 1
                mem32[t0 + st.VmObjRec.map_count] = t1:32
            end
            t1:32 = mem32[t0 + st.VmObjRec.ref_count]
            if t1:32 ~= 0 then
                t1:32 -= 1
                mem32[t0 + st.VmObjRec.ref_count] = t1:32
            end
            t1 := prot
            t1 &= mm.VM_PROT_WRITE
            if t1 ~= 0 then
                t1:32 = mem32[t0 + st.VmObjRec.write_maps]
                if t1:32 ~= 0 then
                    t1:32 -= 1
                    mem32[t0 + st.VmObjRec.write_maps] = t1:32
                end
            end
            ret
        end

    // core_vmo_destroy_fresh_locked(arg0=vmo_idx, cpu) — caller holds core_lock(1)
    // Immediately frees an unmapped, unsealed brand-new VmObjRec (e.g. mid-syscall rollback on OOM / ERR_QUOTA).
    align 4
    contract core_vmo_destroy_fresh_locked
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 224
        stack_net 0
    end
    core_vmo_destroy_fresh_locked:
        do
            let in_v @ abi.arg0
            let vp @ abi.s0, npages @ abi.s1, arr_va @ abi.s2, jidx @ abi.s3, i @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if in_v >=u st.MAX_VMOBJS then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                t0 = in_v
                invoke vmo_slot
                vp := t0
                npages = mem64[vp + st.VmObjRec.page_count]
                arr_va = mem64[vp + st.VmObjRec.pages_pa_va]
                jidx:32 = mem32[vp + st.VmObjRec.owner_job_idx]

                t0 = mem16[vp + st.VmObjRec.kind]
                if t0 ~= mm.VMO_KIND_MMIO then
                    // Free every backing page
                    i = 0
                    while i <u npages do
                        a0 = mem64[arr_va + i * 8]
                        if a0 ~= 0 then
                            a1 = 0
                            invoke pmm.pmm_free_order
                        end
                        i += 1
                    end

                    // Free PA array
                    a0 := npages
                    a0 <<= 3
                    invoke bytes_to_buddy_order
                    a1 := r0
                    movi @t0, typ.RUBY_HHDM_BASE
                    a0 = arr_va
                    a0 -= t0
                    invoke pmm.pmm_free_order

                    // Uncharge owning Job
                    a0 := jidx
                    a1 = npages
                    a1 <<= typ.PAGE_SHIFT
                    invoke core_job_uncharge_locked
                end

                // Drop owning Job ref_count
                a0 := jidx
                invoke job_ref_dec_locked

                t0 = 0
                mem32[vp + st.VmObjRec.in_use] = t0:32
                mem32[vp + st.VmObjRec.ref_count] = t0:32
                mem32[vp + st.VmObjRec.map_count] = t0:32
                mem32[vp + st.VmObjRec.write_maps] = t0:32
                mem16[vp + st.VmObjRec.kind] = t0
                mem16[vp + st.VmObjRec.flags] = t0
                mem64[vp + st.VmObjRec.id] = t0
                mem64[vp + st.VmObjRec.pages_pa_va] = t0
                mem64[vp + st.VmObjRec.page_count] = t0
                mem64[vp + st.VmObjRec.size_bytes] = t0
            end
            ret
        end

    // job_ref_dec_locked(arg0=job_idx) — caller holds core_lock(1)
    align 4
    contract job_ref_dec_locked
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    job_ref_dec_locked:
        do
            let jidx @ abi.arg0, p @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if jidx <u st.MAX_JOBS then
                p := jidx
                movi @t0, st.JobObj.SIZE
                p *= t0
                addr @t0, jobs_pool
                p += t0
                t1:32 = mem32[p + st.JobObj.ref_count]
                if t1:32 ~= 0 then
                    t1:32 -= 1
                    mem32[p + st.JobObj.ref_count] = t1:32
                end
            end
            ret
        end

    // core_proc_terminate_locked(arg0=pidx, arg1=abrupt, cpu) — caller holds core_lock(1)
    // Marks all threads of pidx DEAD (under sched_lock(7)!), closes all handles, and notifies Ports bound to (OBJ_PROC, pidx).
    align 4
    contract core_proc_terminate_locked
        inputs    abi.arg0, abi.arg1, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 544
        stack_net 0
    end
    core_proc_terminate_locked:
        do
            let in_p @ abi.arg0, in_ab @ abi.arg1
            let pidx @ abi.s0, ab @ abi.s1, s_irq @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                pidx = in_p
                ab = in_ab
                addr @a0, sched_lock
                a1 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_take
                s_irq := r0
                a0 = 0
                while a0 <u st.MAX_THREADS do
                    t0 = a0
                    invoke thread_slot
                    t1:32 = mem32[t0 + st.ThreadObj.in_use]
                    if t1:32 ~= 0 then
                        t1:32 = mem32[t0 + st.ThreadObj.proc_idx]
                        if t1:32 == pidx:32 then
                            t1 = st.THREAD_DEAD
                            mem32[t0 + st.ThreadObj.state] = t1:32
                        end
                    end
                    a0 += 1
                end
                addr @a0, sched_lock
                a1 := s_irq
                a2 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_release

                a0 := pidx
                a1 := ab
                invoke core_proc_close_all_handles_locked
                addr @t0, core_reap_needed
                t1 = 1
                mem64[t0] = t1
                a0 = typ.OBJ_PROC
                a1 := pidx
                a2 = ipc.SIG_PROC_TERMINATED
                invoke core_ipc_notify_locked
            end
            ret
        end

    // ---- Helper: core_ensure_pt_pages(arg0=min_needed, arg1=allow_reserve, cpu) -> ret0=OK or ERR_OOM ----
    align 4
    contract core_ensure_pt_pages
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 224
        stack_net 0
    end
    core_ensure_pt_pages:
        do
            let in_need @ abi.arg0, in_resv @ abi.arg1
            let need @ abi.s0, resv @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1
            frame save abi.lr, abi.s0, abi.s1, align 16
                need = in_need
                resv = in_resv
                invoke vmm.vmm_pt_cache_count
                while r0 <u need do
                    a0 = 0
                    a1 := resv
                    invoke pmm.pmm_alloc_order
                    if r1 ~= err.OK then
                        r0 = err.ERR_OOM
                        goto .done
                    end
                    a0 := r0
                    invoke vmm.vmm_supply_pt_page
                    invoke vmm.vmm_pt_cache_count
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    // ---- Helper: core_tlb_shootdown_all(cpu) — global TLB shootdown across all online CPUs ----
    // MUST NOT be called while holding an IRQ-masked spinlock!
    align 4
    contract core_tlb_shootdown_all
        inputs    cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 128
        stack_net 0
    end
    core_tlb_shootdown_all:
        do
            let saved @ abi.s0, gen @ abi.s1, tbl @ abi.s2, ncpu @ abi.s3, i @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                // Pin calling thread to current CPU across entire shootdown protocol (IRQs stay enabled for IPIs!)
                t0:32 = mem32[cpu + tt.CpuLocal.preempt_count]
                t0:32 += 1
                mem32[cpu + tt.CpuLocal.preempt_count] = t0:32

                addr @t0, core_online_cpus
                ncpu = mem64[t0]
                if ncpu <=u 1 then
                    invoke tlb.tlb_flush_all
                    goto .done
                end

                // Acquire IRQ-enabled sender gate (never mask IRQs here so concurrent shootdown IPIs service cleanly!)
            .wait_gate:
                addr @a0, core_tlb_busy
                a1 = 1
                invoke atom.exchange_u64
                if r0 ~= 0 then
                    invoke atom.spin_hint
                    goto .wait_gate
                end

                // Perform local flush on the exact pinned CPU that records self-ack & broadcasts IPI!
                invoke tlb.tlb_flush_all

                addr @a0, core_tlb_req
                invoke traps.traps_set_tlb_req

                addr @t0, core_tlb_req
                gen = mem64[t0 + lt.TlbShootdownReq.gen]
                gen += 1
                t1 = lt.TLB_OP_ALL
                mem64[t0 + lt.TlbShootdownReq.op] = t1
                t1 = 0
                mem64[t0 + lt.TlbShootdownReq.va] = t1
                mem64[t0 + lt.TlbShootdownReq.pages] = t1
                a0 = t0
                a0 += lt.TlbShootdownReq.gen
                a1 := gen
                invoke atom.store_release_u64

                // Record own CPU ack
                mem64[cpu + tt.CpuLocal.tlb_gen] = gen

                // Broadcast TLB shootdown IPI to all other CPUs
                a0 = CORE_TLB_VEC
                invoke timer.timer_send_ipi_all_others

                // Wait for every online peer CPU (0..MAX_CPUS-1) to ack gen (safe under partial SMP bringup!)
                invoke cpu_hal.cpu_get_table
                tbl := r0
                saved:32 = mem32[cpu + tt.CpuLocal.cpu_id]
                i = 0
                while i <u tt.MAX_CPUS do
                    if i ~= saved then
                        t0 = i
                        t0 <<= 8
                        t0 += tbl
                        t1:32 = mem32[t0 + tt.CpuLocal.online_flags]
                        t1:32 &= tt.CPU_FLAG_ONLINE
                        if t1:32 ~= 0 then
                        .wait_peer_ack:
                            a0 = i
                            a0 <<= 8
                            a0 += tbl
                            a0 += tt.CpuLocal.tlb_gen
                            invoke atom.load_acquire_u64
                            if r0 <u gen then
                                invoke atom.spin_hint
                                goto .wait_peer_ack
                            end
                        end
                    end
                    i += 1
                end

                addr @a0, core_tlb_busy
                a1 = 0
                invoke atom.store_release_u64
            .done:
                t0:32 = mem32[cpu + tt.CpuLocal.preempt_count]
                t0:32 -= 1
                mem32[cpu + tt.CpuLocal.preempt_count] = t0:32
            end
            ret
        end

    // ---- core_init(arg0=online_cpus, cpu) — initialize all L3 object pools, idle threads & root Job ----
    align 4
    contract core_init
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    core_init:
        do
            let ncpu @ abi.s0, i @ abi.s1, p @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                ncpu = a0
                if ncpu == 0 then
                    ncpu = 1
                end
                if ncpu >u CORE_MAX_CPUS then
                    ncpu = CORE_MAX_CPUS
                end

                addr @a0, core_lock
                invoke lck.lock_init
                addr @a0, ipc_lock
                invoke lck.lock_init
                addr @a0, futex_lock
                invoke lck.lock_init
                addr @a0, sched_lock
                invoke lck.lock_init
                addr @a0, core_tlb_lock
                invoke lck.lock_init

                addr @t0, core_online_cpus
                mem64[t0] = ncpu

                // Seed core_tlb_req.gen strictly past any boot smp_stress tlb_gen so runtime shootdowns NEVER reuse boot acks!
                invoke cpu_hal.cpu_get_table
                p := r0
                i = 0
                a1 = 0
                while i <u ncpu do
                    t0 = i
                    t0 <<= 8
                    t0 += p
                    t1 = mem64[t0 + tt.CpuLocal.tlb_gen]
                    if t1 >u a1 then
                        a1 := t1
                    end
                    i += 1
                end
                addr @t0, core_tlb_req
                mem64[t0 + lt.TlbShootdownReq.gen] = a1

                addr @t0, core_next_id
                t1 = 1
                mem64[t0] = t1
                addr @t0, core_kstack_slot
                t1 = CORE_MAX_CPUS
                mem64[t0] = t1
                addr @t0, core_next_asid
                t1 = 1
                mem64[t0] = t1
                addr @t0, core_sched_active
                t1 = 0
                mem32[t0] = t1:32
                addr @t0, core_reap_needed
                mem64[t0] = t1
                addr @t0, sched_min_job_vruntime
                mem64[t0] = t1

                // Initialize Root Job (index 0): live physical RAM ceiling, weight=100, all CPUs permitted
                invoke pmm.pmm_get_total_pages
                t0 := r0
                t0 <<= typ.PAGE_SHIFT
                if t0 == 0 then
                    movi @t0, 0x0000000100000000
                end
                addr @p, jobs_pool
                mem64[p + st.JobObj.mem_limit] = t0
                t0 = 1
                mem64[p + st.JobObj.id] = t0
                t0 = -1
                mem32[p + st.JobObj.parent_idx] = t0:32
                t0 = 1
                mem32[p + st.JobObj.in_use] = t0:32
                t0 = 0
                mem64[p + st.JobObj.mem_committed] = t0
                t0 = st.BASE_WEIGHT
                mem32[p + st.JobObj.cpu_weight] = t0:32
                movi @t0, 0xffffffffffffffff
                mem64[p + st.JobObj.cpu_mask] = t0
                t0 = 1
                mem32[p + st.JobObj.ref_count] = t0:32

                // Initialize per-CPU idle threads (thread indices 0..ncpu-1)
                i = 0
                while i <u ncpu do
                    t0 = i
                    invoke thread_slot
                    p := t0

                    t0 = i
                    t0 += 1
                    mem64[p + st.ThreadObj.id] = t0
                    t0 = 0
                    mem32[p + st.ThreadObj.proc_idx] = t0:32
                    mem32[p + st.ThreadObj.job_idx] = t0:32
                    t0 = st.THREAD_RUNNING
                    mem32[p + st.ThreadObj.state] = t0:32
                    mem32[p + st.ThreadObj.home_cpu] = i:32
                    t0 = 0
                    mem32[p + st.ThreadObj.is_user] = t0:32
                    t0 = 1
                    mem32[p + st.ThreadObj.in_use] = t0:32
                    mem32[p + st.ThreadObj.on_cpu] = t0:32

                    // Bind cpu_idle_tid[i] = i, cpu_cur_tid[i] = i
                    addr @t0, cpu_idle_tid
                    mem32[t0 + i * 4] = i:32
                    addr @t0, cpu_cur_tid
                    mem32[t0 + i * 4] = i:32

                    // Capture initial kstack_top from CpuLocal[i] & clear tickless deadline
                    a0 := i
                    invoke cpu_hal.cpu_get_local
                    t0 = mem64[r0 + tt.CpuLocal.kstack_top]
                    mem64[p + st.ThreadObj.kstack_top] = t0
                    t0 = 0
                    mem64[r0 + tt.CpuLocal.next_deadline_ns] = t0

                    i += 1
                end
            end
            ret
        end

    // ---- Handle Table Primitives (caller holds core_lock or operates during init) ----
    // handle_slot_ptr(arg0=proc_idx, arg1=slot) -> ret0=&HandleEntry
    align 4
    contract handle_slot_ptr
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    handle_slot_ptr:
        do
            let pidx @ abi.arg0, slot @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0
            r0 := pidx
            r0 <<= HANDLE_SLOT_SHIFT                    // * MAX_HANDLES_PER_PROC slots
            r0 += slot
            r0 <<= 4                                    // * 16 bytes
            addr @t0, handles_pool
            r0 += t0
            ret
        end

    // core_handle_alloc_locked(arg0=proc_idx, arg1=obj_kind, arg2=obj_idx, arg3=rights) -> (ret0=handle, ret1=err)
    align 4
    contract core_handle_alloc_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 32
        stack_net 0
    end
    core_handle_alloc_locked:
        do
            let in_pidx @ abi.arg0, in_kind @ abi.arg1, oidx @ abi.arg2, rights @ abi.arg3
            let pidx @ abi.s0, kind @ abi.arg5, slot @ abi.arg4
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, align 16
                pidx = in_pidx
                kind = in_kind
                slot = 0
                while slot <u st.MAX_HANDLES_PER_PROC do
                    a0 := pidx
                    a1 := slot
                    invoke handle_slot_ptr
                    t0 := r0

                    t1 = mem16[t0 + st.HandleEntry.obj_kind]
                    if t1 == 0 then
                        t1:32 = mem32[t0 + st.HandleEntry.gen]
                        if t1:32 == 0 then
                            t1:32 = 1
                            mem32[t0 + st.HandleEntry.gen] = t1:32
                        end
                        movi @a0, 0xffffffff
                        if t1:32 <u a0:32 then
                            mem16[t0 + st.HandleEntry.obj_kind] = kind
                            mem16[t0 + st.HandleEntry.obj_idx] = oidx
                            mem32[t0 + st.HandleEntry.rights] = rights:32
                            r0 = t1
                            r0 <<= 16
                            r0 |= slot
                            r1 = err.OK
                            goto .done
                        end
                    end
                    slot += 1
                end
                r0 = 0
                r1 = err.ERR_QUOTA
            .done:
            end
            ret
        end

    // core_handle_alloc_at_locked(arg0=proc_idx, arg1=slot, arg2=obj_kind, arg3=obj_idx, arg4=rights) -> (ret0=handle, ret1=err)
    align 4
    contract core_handle_alloc_at_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 16
        stack_net 0
    end
    core_handle_alloc_at_locked:
        do
            let pidx @ abi.arg0, slot @ abi.arg1, kind @ abi.arg2, oidx @ abi.arg3, rights @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if slot >=u st.MAX_HANDLES_PER_PROC then
                r0 = 0
                r1 = err.ERR_RANGE
                ret
            end
            frame save abi.lr, align 16
                invoke handle_slot_ptr
                t0 := r0

                t1:32 = mem32[t0 + st.HandleEntry.gen]
                if t1:32 == 0 then
                    t1:32 = 1
                    mem32[t0 + st.HandleEntry.gen] = t1:32
                end
                mem16[t0 + st.HandleEntry.obj_kind] = kind
                mem16[t0 + st.HandleEntry.obj_idx] = oidx
                mem32[t0 + st.HandleEntry.rights] = rights:32
                r0 = t1
                r0 <<= 16
                r0 |= slot
                r1 = err.OK
            end
            ret
        end

    // core_handle_resolve_locked(arg0=proc_idx, arg1=handle, arg2=req_kind [0=any], arg3=req_rights) -> (ret0=obj_idx, ret1=err)
    align 4
    contract core_handle_resolve_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 16
        stack_net 0
    end
    core_handle_resolve_locked:
        do
            let pidx @ abi.arg0, h @ abi.arg1, rkind @ abi.arg2, rrights @ abi.arg3
            let exp_gen @ abi.arg4, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if h == 0 then
                goto .bad_pre
            end
            t0 = h
            t0 &= 0xffff                                // slot
            if t0 >=u st.MAX_HANDLES_PER_PROC then
                goto .bad_pre
            end
            exp_gen = h
            exp_gen >>= 16                              // expected gen
            if exp_gen == 0 then
            .bad_pre:
                r0 = 0
                r1 = err.ERR_BAD_HANDLE
                ret
            end
            frame save abi.lr, align 16
                h := t0                                 // arg1 = slot
                invoke handle_slot_ptr
                t1 := r0                                // t1 = *HandleEntry

                t0 = mem16[t1 + st.HandleEntry.obj_kind]
                if t0 == 0 then
                    goto .bad_h
                end
                r0:32 = mem32[t1 + st.HandleEntry.gen]
                if r0:32 ~= exp_gen:32 then
                .bad_h:
                    r1 = err.ERR_BAD_HANDLE
                    goto .err
                end
                if rkind ~= 0 then
                    if t0 ~= rkind then
                        r1 = err.ERR_INVAL
                        goto .err
                    end
                end
                t0:32 = mem32[t1 + st.HandleEntry.rights]
                t0 &= rrights
                if t0 ~= rrights then
                    r1 = err.ERR_ACCESS
                .err:
                    r0 = 0
                    goto .done
                end
                r0 = mem16[t1 + st.HandleEntry.obj_idx]
                r1 = err.OK
            .done:
            end
            ret
        end

    // ---- Job Quota & Hierarchy Operations (caller holds core_lock) ----
    // core_job_charge_locked(arg0=job_idx, arg1=bytes) -> ret0=OK or ERR_QUOTA
    // Two-pass ancestor walk: checks EVERY ancestor before mutating ANY.
    align 4
    contract core_job_charge_locked
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    core_job_charge_locked:
        do
            let jidx @ abi.arg0, bytes @ abi.arg1
            let cur @ abi.arg2, base @ abi.arg3, sum @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            addr @base, jobs_pool
            // Pass 1: verify all ancestors have headroom and are active
            cur := jidx
            while cur <u st.MAX_JOBS do
                t0 = cur
                movi @t1, st.JobObj.SIZE
                t0 *= t1
                t0 += base
                t1:32 = mem32[t0 + st.JobObj.in_use]
                if t1:32 ~= 1 then
                    r0 = err.ERR_CANCELED
                    ret
                end
                t1 = mem64[t0 + st.JobObj.mem_committed]
                sum = t1
                sum += bytes
                if sum <u t1 then                        // overflow
                    r0 = err.ERR_QUOTA
                    ret
                end
                t1 = mem64[t0 + st.JobObj.mem_limit]
                if sum >u t1 then
                    r0 = err.ERR_QUOTA
                    ret
                end
                t1:32 = mem32[t0 + st.JobObj.parent_idx]
                cur = t1
            end

            // Pass 2: commit charge to all ancestors
            cur := jidx
            while cur <u st.MAX_JOBS do
                t0 = cur
                movi @t1, st.JobObj.SIZE
                t0 *= t1
                t0 += base
                t1 = mem64[t0 + st.JobObj.mem_committed]
                t1 += bytes
                mem64[t0 + st.JobObj.mem_committed] = t1
                t1:32 = mem32[t0 + st.JobObj.parent_idx]
                cur = t1
            end
            r0 = err.OK
            ret
        end

    // core_job_uncharge_locked(arg0=job_idx, arg1=bytes)
    align 4
    contract core_job_uncharge_locked
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    core_job_uncharge_locked:
        do
            let cur @ abi.arg0, bytes @ abi.arg1, base @ abi.arg2
            let t0 @ abi.t0, t1 @ abi.t1
            addr @base, jobs_pool
            while cur <u st.MAX_JOBS do
                t0 = cur
                movi @t1, st.JobObj.SIZE
                t0 *= t1
                t0 += base
                t1 = mem64[t0 + st.JobObj.mem_committed]
                if t1 >=u bytes then
                    t1 -= bytes
                else
                    t1 = 0
                end
                mem64[t0 + st.JobObj.mem_committed] = t1
                t1:32 = mem32[t0 + st.JobObj.parent_idx]
                cur = t1
            end
            ret
        end

    // ---- core_vmo_create_locked(arg0=job_idx, arg1=size_bytes, arg2=allow_reserve, cpu) -> (ret0=vmo_idx, ret1=err) ----
    // Dual-Gate Zero-Overcommit: Job ancestor quota + physical zeroed pages with 100% rollback on failure.
    align 4
    contract core_vmo_create_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    core_vmo_create_locked:
        do
            let in_jidx @ abi.arg0, in_sz @ abi.arg1, in_resv @ abi.arg2
            let jidx @ abi.s0, npages @ abi.s1, vidx @ abi.s2, arr_pa @ abi.s3, alloc_i @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            // Validate size: nonzero, page-aligned, <= 2048 pages (8 MiB: order-0/1/2 PA table)
            if in_sz == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            t0 = in_sz
            t0 &= typ.PAGE_OFFSET_MASK
            if t0 ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            t0 = in_sz
            t0 >>= typ.PAGE_SHIFT
            movi @t1, VMO_MAX_PAGES
            if t0 >u t1 then
                r0 = 0
                r1 = err.ERR_OOM
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(resv_s: u64), align 16
                jidx = in_jidx
                npages = t0
                mem64[stack + frame.resv_s] = in_resv
                alloc_i = 0

                // Find free VmObj slot
                vidx = 0
                while vidx <u st.MAX_VMOBJS do
                    t0 = vidx
                    invoke vmo_slot
                    t1:32 = mem32[t0 + st.VmObjRec.in_use]
                    if t1:32 == 0 then
                        goto .got_vslot
                    end
                    vidx += 1
                end
                r0 = 0
                r1 = err.ERR_QUOTA
                goto .done

            .got_vslot:
                // Gate 1: Job-tree memory quota admission (backing bytes)
                a0 := jidx
                a1 = npages
                a1 <<= typ.PAGE_SHIFT
                invoke core_job_charge_locked
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end

                // Gate 2a: Allocate PA array (dynamic buddy order 0..8 -> up to 512 MiB VmObj)
                a0 := npages
                a0 <<= 3
                    invoke bytes_to_buddy_order
                if r0 ~= 0 then
                    a0 := r0
                    a1 = mem64[stack + frame.resv_s]
                    invoke pmm.pmm_alloc_order
                else
                    a0 = mem64[stack + frame.resv_s]
                    invoke pmm.pmm_alloc_zero_page
                end
                if r1 ~= err.OK then
                    a0 := jidx
                    a1 = npages
                    a1 <<= typ.PAGE_SHIFT
                    invoke core_job_uncharge_locked
                    r0 = 0
                    r1 = err.ERR_OOM
                    goto .done
                end
                arr_pa := r0

                // Gate 2b: Allocate & zero EVERY backing page upfront (zero overcommit!)
                while alloc_i <u npages do
                    a0 = 0                              // NEVER dip into kernel recovery reserve for VMO backing!
                    invoke pmm.pmm_alloc_zero_page
                    if r1 ~= err.OK then
                        goto .rollback
                    end
                    movi @t0, typ.RUBY_HHDM_BASE
                    t0 += arr_pa
                    mem64[t0 + alloc_i * 8] = r0
                    alloc_i += 1
                end

                // Publish VmObjRec
                t0 = vidx
                invoke vmo_slot
                addr @a0, core_next_id
                a1 = mem64[a0]
                a1 += 1
                mem64[a0] = a1
                mem64[t0 + st.VmObjRec.id] = a1
                mem32[t0 + st.VmObjRec.owner_job_idx] = jidx:32
                a0 = mm.VMO_KIND_ANON
                mem16[t0 + st.VmObjRec.kind] = a0
                a0 = 0
                mem16[t0 + st.VmObjRec.flags] = a0
                a0 = npages
                a0 <<= typ.PAGE_SHIFT
                mem64[t0 + st.VmObjRec.size_bytes] = a0
                mem64[t0 + st.VmObjRec.page_count] = npages
                movi @a0, typ.RUBY_HHDM_BASE
                a0 += arr_pa
                mem64[t0 + st.VmObjRec.pages_pa_va] = a0
                a0 = 0
                mem32[t0 + st.VmObjRec.map_count] = a0:32
                mem32[t0 + st.VmObjRec.write_maps] = a0:32
                a0 = 1
                mem32[t0 + st.VmObjRec.ref_count] = a0:32
                mem32[t0 + st.VmObjRec.in_use] = a0:32

                // Hold owning Job reference until VmObj is reaped & uncharged!
                t0 = jidx
                invoke job_slot
                a0:32 = mem32[t0 + st.JobObj.ref_count]
                a0:32 += 1
                mem32[t0 + st.JobObj.ref_count] = a0:32

                r0 := vidx
                r1 = err.OK
                goto .done

            .rollback:
                // Atomic rollback: free every already-allocated backing page + PA table + uncharge Job!
                while alloc_i ~= 0 do
                    alloc_i -= 1
                    movi @t0, typ.RUBY_HHDM_BASE
                    t0 += arr_pa
                    a0 = mem64[t0 + alloc_i * 8]
                    a1 = 0
                    invoke pmm.pmm_free_order
                end
                a0 := npages
                a0 <<= 3
                    invoke bytes_to_buddy_order
                a1 := r0
                a0 := arr_pa
                invoke pmm.pmm_free_order
                a0 := jidx
                a1 = npages
                a1 <<= typ.PAGE_SHIFT
                invoke core_job_uncharge_locked
                r0 = 0
                r1 = err.ERR_OOM
            .done:
            end
            ret
        end

    // ---- core_vmo_create_mmio_locked(arg0=job_idx, arg1=bar_pa, arg2=size_bytes, arg3=flags) -> (ret0=vmo_idx, ret1=err) ----
    // Kernel-only MMIO VmObj constructor: 0 PMM pages allocated, 0 Job RAM charged; stores bar_pa directly in pages_pa_va!
    align 4
    contract core_vmo_create_mmio_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    core_vmo_create_mmio_locked:
        do
            let in_jidx @ abi.arg0, in_pa @ abi.arg1, in_sz @ abi.arg2, in_flg @ abi.arg3
            let jidx @ abi.s0, bpa @ abi.s1, bsz @ abi.s2, bflg @ abi.s3, vidx @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if in_jidx >=u st.MAX_JOBS then
                goto .early_inval
            end
            if in_pa == 0 then
                goto .early_inval
            end
            if in_sz == 0 then
                goto .early_inval
            end
            t0 = in_pa
            t0 |= in_sz
            t0 &= typ.PAGE_OFFSET_MASK
            if t0 ~= 0 then
                goto .early_inval
            end
            movi @t1, 0x10000000                        // 256 MiB max single MMIO BAR VmObj
            if in_sz >u t1 then
                goto .early_inval
            end
            t0 = in_pa
            t0 += in_sz
            if t0 <u in_pa then
                goto .early_inval
            end
            t0 -= 1
            t0 >>= 48
            if t0 ~= 0 then
            .early_inval:
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                jidx = in_jidx
                bpa = in_pa
                bsz = in_sz
                bflg = in_flg
                bflg &= mm.VMO_F_MMIO_WC

                t0 = jidx
                invoke job_slot
                t1:32 = mem32[t0 + st.JobObj.in_use]
                if t1:32 == 0 then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end

                vidx = 0
                while vidx <u st.MAX_VMOBJS do
                    t0 = vidx
                    invoke vmo_slot
                    t1:32 = mem32[t0 + st.VmObjRec.in_use]
                    if t1:32 == 0 then
                        goto .got_slot
                    end
                    vidx += 1
                end
                r0 = 0
                r1 = err.ERR_QUOTA
                goto .done

            .got_slot:
                t0 = vidx
                invoke vmo_slot
                addr @a0, core_next_id
                a1 = mem64[a0]
                a1 += 1
                mem64[a0] = a1
                mem64[t0 + st.VmObjRec.id] = a1
                mem32[t0 + st.VmObjRec.owner_job_idx] = jidx:32
                a0 = mm.VMO_KIND_MMIO
                mem16[t0 + st.VmObjRec.kind] = a0
                mem16[t0 + st.VmObjRec.flags] = bflg
                mem64[t0 + st.VmObjRec.size_bytes] = bsz
                a0 = bsz
                a0 >>= typ.PAGE_SHIFT
                mem64[t0 + st.VmObjRec.page_count] = a0
                mem64[t0 + st.VmObjRec.pages_pa_va] = bpa
                a0 = 0
                mem32[t0 + st.VmObjRec.map_count] = a0:32
                mem32[t0 + st.VmObjRec.write_maps] = a0:32
                a0 = 1
                mem32[t0 + st.VmObjRec.ref_count] = a0:32
                mem32[t0 + st.VmObjRec.in_use] = a0:32

                t0 = jidx
                invoke job_slot
                a0:32 = mem32[t0 + st.JobObj.ref_count]
                a0:32 += 1
                mem32[t0 + st.JobObj.ref_count] = a0:32

                r0 := vidx
                r1 = err.OK
            .done:
            end
            ret
        end

    // ---- core_vmo_write_bytes_locked(arg0=vmo_idx, arg1=vmo_off, arg2=src_va, arg3=len) ----
    // Copies kernel buffer into a VmObj's physical backing frames via HHDM (used for GEX loading / initrd).
    align 4
    contract core_vmo_write_bytes_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    core_vmo_write_bytes_locked:
        do
            let vidx @ abi.arg0, off @ abi.arg1, src @ abi.arg2, rem @ abi.arg3
            let arr @ abi.arg4, dst @ abi.arg5, t0 @ abi.t0, t1 @ abi.t1

            t0 = vidx
            t0 <<= 6
            addr @t1, vmobjs_pool
            t0 += t1
            arr = mem64[t0 + st.VmObjRec.pages_pa_va]

            while rem ~= 0 do
                t0 = off
                t0 >>= typ.PAGE_SHIFT
                dst = mem64[arr + t0 * 8]
                movi @t1, typ.RUBY_HHDM_BASE
                dst += t1
                t1 = off
                t1 &= typ.PAGE_OFFSET_MASK
                dst += t1
                t0 = mem8[src]
                mem8[dst] = t0
                src += 1
                off += 1
                rem -= 1
            end
            ret
        end

    // ---- core_vmo_seal_exec_locked(arg0=vmo_idx, arg1=seal_flag_bit, cpu) -> ret0=OK or ERR_BUSY/ERR_OOM/ERR_ACCESS ----
    // Downgrades HHDM alias of every backing page to RO+NX (and runs ARM I-cache sync when VMO_F_SEALED_EXEC).
    // Caller must invoke core_tlb_shootdown_all AFTER releasing core_lock!
    align 4
    contract core_vmo_seal_exec_locked
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 320
        stack_net 0
    end
    core_vmo_seal_exec_locked:
        do
            let in_vidx @ abi.arg0, in_sbit @ abi.arg1
            let vrec @ abi.s0, arr @ abi.s1, npg @ abi.s2, i @ abi.s3, sbit @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                sbit = in_sbit
                t0 = in_vidx
                invoke vmo_slot
                vrec := t0

                t0 = mem16[vrec + st.VmObjRec.kind]
                if t0 == mm.VMO_KIND_MMIO then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                t0:32 = mem32[vrec + st.VmObjRec.write_maps]
                if t0:32 ~= 0 then
                    r0 = err.ERR_BUSY
                    goto .done
                end
                t0 = mem16[vrec + st.VmObjRec.flags]
                t1 = t0
                t1 &= sbit
                if t1 ~= 0 then
                    r0 = err.OK
                    goto .done
                end
                t1 = t0
                t1 &= mm.VMO_F_SEALED_EXEC | mm.VMO_F_SEALED_RO
                if t1 ~= 0 then
                    r0 = err.ERR_ACCESS
                    goto .done
                end

                arr = mem64[vrec + st.VmObjRec.pages_pa_va]
                npg = mem64[vrec + st.VmObjRec.page_count]
                i = 0
                while i <u npg do
                    // Ensure PT cache has >= 2 pages in case vmm_hhdm_set_ro splits a 2 MiB HHDM huge page!
                    a0 = 2
                    a1 = 1
                    invoke core_ensure_pt_pages
                    if r0 ~= err.OK then
                        goto .seal_rollback
                    end
                    a0 = mem64[arr + i * 8]
                    a1 = 1
                    invoke vmm.vmm_hhdm_set_ro
                    if r0 ~= err.OK then
                        goto .seal_rollback
                    end
                    if sbit == mm.VMO_F_SEALED_EXEC then
                        movi @a0, typ.RUBY_HHDM_BASE
                        t0 = mem64[arr + i * 8]
                        a0 += t0
                        a1 = typ.PAGE_SIZE
                        invoke fpu_hal.icache_sync_range
                    end
                    i += 1
                end

                t0 = mem16[vrec + st.VmObjRec.flags]
                t0 |= sbit
                mem16[vrec + st.VmObjRec.flags] = t0
                r0 = err.OK
                goto .done

            .seal_rollback:
                // Roll back any already-sealed HHDM pages 0..i-1 so partial OOM never leaves orphaned RO pages!
                vrec := r0                              // save error code in vrec (dead after rollback)
                while i ~= 0 do
                    i -= 1
                    a0 = mem64[arr + i * 8]
                    a1 = 0
                    invoke vmm.vmm_hhdm_set_ro
                end
                r0 := vrec
            .done:
            end
            ret
        end

    // ---- core_vmspace_create_locked(arg0=job_idx, cpu) -> (ret0=space_idx, ret1=err) ----
    // Allocates user page-table root, clones upper half (x64), and maps RubySysPage RO+NX at SYSPAGE_VA!
    align 4
    contract core_vmspace_create_locked
        inputs    abi.arg0, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 320
        stack_net 0
    end
    core_vmspace_create_locked:
        do
            let in_jidx @ abi.arg0
            let jidx @ abi.s0, sidx @ abi.s1, root_pa @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                jidx = in_jidx
                sidx = 0
                while sidx <u st.MAX_VMSPACES do
                    t0 = sidx
                    invoke space_slot
                    t1:32 = mem32[t0 + st.VmSpaceRec.in_use]
                    if t1:32 == 0 then
                        goto .got_sp
                    end
                    sidx += 1
                end
                r0 = 0
                r1 = err.ERR_QUOTA
                goto .done

            .got_sp:
                a0 = 16
                a1 = 0
                invoke core_ensure_pt_pages
                if r0 ~= err.OK then
                    r0 = 0
                    r1 = err.ERR_OOM
                    goto .done
                end
                a0 = 0
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 = 0
                    r1 = err.ERR_OOM
                    goto .done
                end
                root_pa := r0

                a0 := root_pa
                invoke vmm.vmm_create_user_root

                // Map read-only RubySysPage at SYSPAGE_VA (0x0000_7FFF_FFFF_0000)
                invoke sysp.syspage_get_pa
                if r0 ~= 0 then
                    a2 := r0
                    a0 := root_pa
                    movi @a1, typ.SYSPAGE_VA
                    a3 = mm.VM_PROT_READ
                    invoke vmm.vmm_map_user_page
                    if r0 ~= err.OK then
                        a0 := root_pa
                        a1 = 0
                        invoke pmm.pmm_free_order
                        r0 = 0
                        r1 = err.ERR_OOM
                        goto .done
                    end
                end

                // Populate VmSpaceRec
                t0 = sidx
                invoke space_slot
                addr @a0, core_next_id
                a1 = mem64[a0]
                a1 += 1
                mem64[a0] = a1
                mem64[t0 + st.VmSpaceRec.id] = a1
                mem64[t0 + st.VmSpaceRec.root_pa] = root_pa
                // Assign unique 1:1 slot ASID (1..MAX_VMSPACES) so live spaces NEVER collide on arm64!
                a1 = sidx
                a1 += 1
                mem32[t0 + st.VmSpaceRec.asid] = a1:32
                a0 = 0
                mem32[t0 + st.VmSpaceRec.vma_count] = a0:32
                a0 = 1
                mem64[t0 + st.VmSpaceRec.map_gen] = a0
                movi @a0, USER_NEXT_VA_INIT
                mem64[t0 + st.VmSpaceRec.next_va] = a0
                mem32[t0 + st.VmSpaceRec.owner_job_idx] = jidx:32
                a0 = 1
                mem32[t0 + st.VmSpaceRec.ref_count] = a0:32
                mem32[t0 + st.VmSpaceRec.in_use] = a0:32

                // Hold owning Job reference until VmSpace is reaped!
                t0 = jidx
                invoke job_slot
                a0:32 = mem32[t0 + st.JobObj.ref_count]
                a0:32 += 1
                mem32[t0 + st.JobObj.ref_count] = a0:32

                r0 := sidx
                r1 = err.OK
            .done:
            end
            ret
        end

    // ---- core_vma_check_overlap_locked(arg0=space_idx, arg1=resv_start, arg2=resv_end) -> ret0=1 if overlap, 0 if clean ----
    align 4
    contract core_vma_check_overlap_locked
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    core_vma_check_overlap_locked:
        do
            let sidx @ abi.arg0, s_va @ abi.arg1, e_va @ abi.arg2
            let base @ abi.arg3, cnt @ abi.arg4, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            t0 = sidx
            t0 <<= 6
            addr @t1, vmspaces_pool
            t0 += t1
            cnt:32 = mem32[t0 + st.VmSpaceRec.vma_count]

            base = sidx
            movi @t1, st.MAX_VMAS_PER_SPACE * st.VmaNode.SIZE
            base *= t1
            addr @t0, vmas_pool
            base += t0

            while cnt ~= 0 do
                t0 = mem64[base + st.VmaNode.resv_start]
                t1 = mem64[base + st.VmaNode.resv_end]
                if s_va <u t1 then
                    if e_va >u t0 then
                        r0 = 1
                        ret
                    end
                end
                base += st.VmaNode.SIZE
                cnt -= 1
            end
            r0 = 0
            ret
        end

    // ---- core_vm_map_locked(arg0=space_idx, arg1=hint_va, arg2=vmo_idx [0xFFFFFFFF=reserve], arg3=vmo_off, arg4=len, arg5=prot_and_flags, cpu) -> (ret0=usable_va, ret1=err) ----
    // prot_and_flags packs: low 32 bits = prot (VM_PROT_*), high 32 bits = map flags (VM_GUARD_*, VM_MAP_FIXED)
    // core_vm_map_vmo_pages_locked(arg0=root_pa, arg1=u_va, arg2=vmo_idx, arg3=vmo_page_off, arg4=u_len, arg5=prot, cpu) -> ret0=OK or ERR_OOM
    // Ensures PT cache headroom and maps all pages of [vmo_page_off .. +u_len>>12) at u_va, rolling back cleanly on OOM.
    align 4
    contract core_vm_map_vmo_pages_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 384
        stack_net 0
    end
    core_vm_map_vmo_pages_locked:
        do
            let in_root @ abi.arg0, in_va @ abi.arg1, in_vmo @ abi.arg2, in_poff @ abi.arg3, in_len @ abi.arg4, in_prot @ abi.arg5
            let root @ abi.s0, uva @ abi.s1, npgs @ abi.s2, prot @ abi.s3, i @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(pa_arr: u64, poff: u64, vkind: u64, mattr: u64), align 16
                root = in_root
                uva = in_va
                npgs = in_len
                npgs >>= typ.PAGE_SHIFT
                prot = in_prot
                mem64[stack + frame.poff] = in_poff

                t0 = in_vmo
                invoke vmo_slot
                a0 = mem64[t0 + st.VmObjRec.pages_pa_va]
                mem64[stack + frame.pa_arr] = a0
                a0 = mem16[t0 + st.VmObjRec.kind]
                mem64[stack + frame.vkind] = a0
                a1 = typ.MEM_ATTR_WB
                if a0 == mm.VMO_KIND_MMIO then
                    a0 = mem16[t0 + st.VmObjRec.flags]
                    a0 &= mm.VMO_F_MMIO_WC
                    if a0 ~= 0 then
                        a1 = typ.MEM_ATTR_WC
                    else
                        a1 = typ.MEM_ATTR_UC
                    end
                end
                mem64[stack + frame.mattr] = a1

                a0 = in_len
                a0 >>= 20
                a0 += 16
                a1 = 0
                invoke core_ensure_pt_pages
                if r0 ~= err.OK then
                    r0 = err.ERR_OOM
                    goto .done
                end

                i = 0
                while i <u npgs do
                    a0 = mem64[stack + frame.pa_arr]
                    a1 = mem64[stack + frame.poff]
                    a1 += i
                    t0 = mem64[stack + frame.vkind]
                    if t0 == mm.VMO_KIND_MMIO then
                        a1 <<= typ.PAGE_SHIFT
                        a2 = a0
                        a2 += a1                        // direct BAR PA + (poff + i) * 4096
                    else
                        a2 = mem64[a0 + a1 * 8]         // backing RAM PA
                    end
                    a0 := root
                    a1 = i
                    a1 <<= typ.PAGE_SHIFT
                    a1 += uva
                    a3 := prot
                    a4 = mem64[stack + frame.mattr]
                    invoke vmm.vmm_map_user_page_attr
                    if r0 ~= err.OK then
                        prot := r0                      // preserve exact VMM error across rollback
                        while i ~= 0 do
                            i -= 1
                            a0 := root
                            a1 = i
                            a1 <<= typ.PAGE_SHIFT
                            a1 += uva
                            invoke vmm.vmm_unmap_user_page
                        end
                        r0 := prot
                        goto .done
                    end
                    i += 1
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    align 4
    contract core_vm_map_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 512
        stack_net 0
    end
    core_vm_map_locked:
        do
            let in_sp @ abi.arg0, in_hint @ abi.arg1, in_vmo @ abi.arg2, in_off @ abi.arg3, in_len @ abi.arg4, in_pf @ abi.arg5
            let sidx @ abi.s0, u_va @ abi.s1, vidx @ abi.s2, u_len @ abi.s3, prot @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(vmo_off: u64, mflags: u64, resv_start: u64, resv_end: u64, root_pa: u64, hint_s: u64), align 16

                sidx = in_sp
                vidx = in_vmo
                u_len = in_len
                mem64[stack + frame.hint_s] = in_hint
                mem64[stack + frame.vmo_off] = in_off
                prot = in_pf
                movi @t0, 0xffffffff
                prot &= t0
                t0 = in_pf
                t0 >>= 32
                mem64[stack + frame.mflags] = t0
                t1 = t0
                t1 &= ~VM_FLAGS_KNOWN
                if t1 ~= 0 then
                    goto .err_inval
                end

                // Validate alignment & nonzero length
                if u_len == 0 then
                    goto .err_inval
                end
                t0 = u_len
                t0 |= in_hint
                t0 |= in_off
                t0 &= typ.PAGE_OFFSET_MASK
                if t0 ~= 0 then
                    goto .err_inval
                end

                // Check VMA slot availability
                t0 = sidx
                invoke space_slot
                t1:32 = mem32[t0 + st.VmSpaceRec.vma_count]
                if t1:32 >=u st.MAX_VMAS_PER_SPACE then
                    r1 = err.ERR_QUOTA
                    goto .err_ret
                end
                t1 = mem64[t0 + st.VmSpaceRec.root_pa]
                mem64[stack + frame.root_pa] = t1

                // If not reserve-only, validate strict W^X, known prot bits, VmObj bounds (wrap-safe!), & sealed exec policy
                movi @t1, 0xffffffff
                if vidx ~= t1 then
                    t1 = prot
                    t1 &= ~(mm.VM_PROT_READ | mm.VM_PROT_WRITE | mm.VM_PROT_EXEC)
                    if t1 ~= 0 then
                        goto .err_inval
                    end
                    t1 = prot
                    t1 &= mm.VM_PROT_WRITE | mm.VM_PROT_EXEC
                    if t1 == mm.VM_PROT_WRITE | mm.VM_PROT_EXEC then
                        goto .err_inval
                    end
                    if prot == 0 then
                        goto .err_inval
                    end
                    t0 = vidx
                    invoke vmo_slot
                    a0 = mem64[t0 + st.VmObjRec.size_bytes]
                    a1 = mem64[stack + frame.vmo_off]
                    a2 = a1
                    a2 += u_len
                    if a2 <u a1 then
                        goto .err_range
                    end
                    if a2 >u a0 then
                        goto .err_range
                    end
                    t1 = mem16[t0 + st.VmObjRec.flags]
                    a0 = prot
                    a0 &= mm.VM_PROT_EXEC
                    if a0 ~= 0 then
                        a1 = mem16[t0 + st.VmObjRec.kind]
                        if a1 == mm.VMO_KIND_MMIO then
                            goto .err_inval
                        end
                        a1 = t1
                        a1 &= mm.VMO_F_SEALED_EXEC
                        if a1 == 0 then
                            goto .err_access
                        end
                    end
                    a0 = prot
                    a0 &= mm.VM_PROT_WRITE
                    if a0 ~= 0 then
                        a1 = t1
                        a1 &= mm.VMO_F_SEALED_EXEC | mm.VMO_F_SEALED_RO
                        if a1 ~= 0 then
                            goto .err_access
                        end
                    end
                end

                // Compute usable VA + guard pages (VM_GUARD_LOW / VM_GUARD_HIGH) with full wrap/underflow checks
                a0 = 0                                  // guard_lo
                a1 = 0                                  // guard_hi
                t0 = mem64[stack + frame.mflags]
                t1 = t0
                t1 &= mm.VM_GUARD_LOW
                if t1 ~= 0 then
                    a0 = typ.PAGE_SIZE
                end
                t1 = t0
                t1 &= mm.VM_GUARD_HIGH
                if t1 ~= 0 then
                    a1 = typ.PAGE_SIZE
                end

                t0 = mem64[stack + frame.hint_s]
                if t0 ~= 0 then
                    u_va := t0
                else
                    t0 = sidx
                    invoke space_slot
                    t1 = mem64[t0 + st.VmSpaceRec.next_va]
                    u_va = t1
                    u_va += a0                          // leave room for low guard
                    if u_va <u t1 then
                        goto .err_range
                    end
                end

                if u_va <u a0 then
                    goto .err_range
                end
                t0 = u_va
                t0 -= a0
                if t0 >u u_va then
                    goto .err_range
                end
                mem64[stack + frame.resv_start] = t0

                t1 = u_va
                t1 += u_len
                if t1 <u u_va then
                    goto .err_range
                end
                a2 = t1
                t1 += a1
                if t1 <u a2 then
                    goto .err_range
                end
                mem64[stack + frame.resv_end] = t1

                // Bounds: [USER_NULL_GUARD_END, USER_SPACE_END)
                movi @a2, typ.USER_NULL_GUARD_END
                if t0 <u a2 then
                    goto .err_range
                end
                movi @a2, typ.USER_SPACE_END
                if t1 >u a2 then
                    goto .err_range
                end

                // Reject overlap with existing VMAs
                a0 := sidx
                a1 = mem64[stack + frame.resv_start]
                a2 = mem64[stack + frame.resv_end]
                invoke core_vma_check_overlap_locked
                if r0 ~= 0 then
                    r1 = err.ERR_EXISTS
                    goto .err_ret
                end

                // If VmObj-backed, ensure PT cache headroom & map all pages (rollback on OOM!)
                movi @t1, 0xffffffff
                if vidx ~= t1 then
                    a0 = mem64[stack + frame.root_pa]
                    a1 := u_va
                    a2 := vidx
                    a3 = mem64[stack + frame.vmo_off]
                    a3 >>= typ.PAGE_SHIFT
                    a4 := u_len
                    a5 := prot
                    invoke core_vm_map_vmo_pages_locked
                    if r0 ~= err.OK then
                        r1 = err.ERR_OOM
                        goto .err_ret
                    end

                    // Update VmObj ref_count, map_count & write_maps
                    t0 = vidx
                    invoke vmo_slot
                    t1:32 = mem32[t0 + st.VmObjRec.ref_count]
                    t1:32 += 1
                    mem32[t0 + st.VmObjRec.ref_count] = t1:32
                    t1:32 = mem32[t0 + st.VmObjRec.map_count]
                    t1:32 += 1
                    mem32[t0 + st.VmObjRec.map_count] = t1:32
                    a0 = prot
                    a0 &= mm.VM_PROT_WRITE
                    if a0 ~= 0 then
                        t1:32 = mem32[t0 + st.VmObjRec.write_maps]
                        t1:32 += 1
                        mem32[t0 + st.VmObjRec.write_maps] = t1:32
                    end
                end

                // Append VmaNode to VmSpace
                t0 = sidx
                invoke space_slot
                a0:32 = mem32[t0 + st.VmSpaceRec.vma_count]
                a1 = a0
                a1 += 1
                mem32[t0 + st.VmSpaceRec.vma_count] = a1:32
                a1 = mem64[t0 + st.VmSpaceRec.map_gen]
                a1 += 1
                mem64[t0 + st.VmSpaceRec.map_gen] = a1
                // Advance bump cursor past resv_end + 1 page cushion if unhinted
                a1 = mem64[stack + frame.hint_s]
                if a1 == 0 then
                    a1 = mem64[stack + frame.resv_end]
                    a2 = typ.PAGE_SIZE
                    a1 += a2
                    mem64[t0 + st.VmSpaceRec.next_va] = a1
                end

                a1 := a0
                a0 := sidx
                invoke vma_ptr
                t0 := r0

                a1 = mem64[stack + frame.resv_start]
                mem64[t0 + st.VmaNode.resv_start] = a1
                a1 = mem64[stack + frame.resv_end]
                mem64[t0 + st.VmaNode.resv_end] = a1
                mem64[t0 + st.VmaNode.usable_start] = u_va
                a1 = u_va
                a1 += u_len
                mem64[t0 + st.VmaNode.usable_end] = a1
                mem32[t0 + st.VmaNode.vmo_idx] = vidx:32
                mem32[t0 + st.VmaNode.prot] = prot:32
                a1 = mem64[stack + frame.vmo_off]
                mem64[t0 + st.VmaNode.vmo_off] = a1

                r0 := u_va
                r1 = err.OK
                goto .done
            .err_inval:
                r1 = err.ERR_INVAL
                goto .err_ret
            .err_range:
                r1 = err.ERR_RANGE
                goto .err_ret
            .err_access:
                r1 = err.ERR_ACCESS
            .err_ret:
                r0 = 0
            .done:
            end
            ret
        end

    // ---- core_vm_classify_fault_locked(arg0=space_idx, arg1=fault_addr, arg2=default_reason) -> ret0=classified_reason ----
    align 4
    contract core_vm_classify_fault_locked
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    core_vm_classify_fault_locked:
        do
            let sidx @ abi.arg0, faddr @ abi.arg1, def_r @ abi.arg2
            let base @ abi.arg3, cnt @ abi.arg4, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            t0 = sidx
            t0 <<= 6
            addr @t1, vmspaces_pool
            t0 += t1
            cnt:32 = mem32[t0 + st.VmSpaceRec.vma_count]

            base = sidx
            movi @t1, st.MAX_VMAS_PER_SPACE * st.VmaNode.SIZE
            base *= t1
            addr @t0, vmas_pool
            base += t0

            while cnt ~= 0 do
                t0 = mem64[base + st.VmaNode.resv_start]
                t1 = mem64[base + st.VmaNode.resv_end]
                if faddr >=u t0 then
                    if faddr <u t1 then
                        // Inside VMA reserved span: check guard pages vs reserve-only!
                        t0 = mem64[base + st.VmaNode.usable_start]
                        t1 = mem64[base + st.VmaNode.usable_end]
                        if faddr <u t0 then
                            r0 = tt.FAULT_GUARD_PAGE
                            ret
                        end
                        if faddr >=u t1 then
                            r0 = tt.FAULT_GUARD_PAGE
                            ret
                        end
                        t0:32 = mem32[base + st.VmaNode.vmo_idx]
                        movi @t1, 0xffffffff
                        if t0:32 == t1:32 then
                            r0 = tt.FAULT_PAGE_UNCOMMITTED
                            ret
                        end
                        r0 := def_r
                        ret
                    end
                end
                base += st.VmaNode.SIZE
                cnt -= 1
            end
            r0 := def_r
            ret
        end

    // ---- core_vm_resolve_futex_locked(arg0=space_idx, arg1=user_va) -> (ret0=vmo_id [0=unmapped], ret1=obj_off) ----
    align 4
    contract core_vm_resolve_futex_locked
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    core_vm_resolve_futex_locked:
        do
            let sidx @ abi.arg0, va @ abi.arg1
            let base @ abi.arg2, cnt @ abi.arg3, vi @ abi.arg4, off @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            t0 = sidx
            t0 <<= 6
            addr @t1, vmspaces_pool
            t0 += t1
            cnt:32 = mem32[t0 + st.VmSpaceRec.vma_count]

            base = sidx
            movi @t1, st.MAX_VMAS_PER_SPACE * st.VmaNode.SIZE
            base *= t1
            addr @t0, vmas_pool
            base += t0

            while cnt ~= 0 do
                t0 = mem64[base + st.VmaNode.usable_start]
                t1 = mem64[base + st.VmaNode.usable_end]
                if va >=u t0 then
                    if va <u t1 then
                        vi:32 = mem32[base + st.VmaNode.vmo_idx]
                        movi @t1, 0xffffffff
                        if vi:32 == t1:32 then
                            r0 = 0
                            r1 = 0
                            ret
                        end
                        // Compute off first while base & va are untouched, then load vmo_id into r0!
                        off = mem64[base + st.VmaNode.vmo_off]
                        off += va
                        off -= t0
                        vi <<= 6
                        addr @t1, vmobjs_pool
                        vi += t1
                        t0 = mem16[vi + st.VmObjRec.kind]
                        if t0 == mm.VMO_KIND_MMIO then
                            r0 = 0
                            r1 = err.ERR_INVAL
                            ret
                        end
                        r0 = mem64[vi + st.VmObjRec.id]
                        r1 := off
                        ret
                    end
                end
                base += st.VmaNode.SIZE
                cnt -= 1
            end
            r0 = 0
            r1 = 0
            ret
        end

    // ---- Scheduler Core: Job-Fair Preemptive SMP Selection, Tickless Idle & Context Switch ----
    // core_sched_wake_thread_locked(arg0=tid) — caller holds sched_lock(7)!
    // Clamps waking sleeper Job's vruntime against (sched_min_job_vruntime - QUANTUM_NS) when the Job has no other
    // RUNNING/RUNNABLE threads, then marks thread THREAD_RUNNABLE.
    align 4
    contract core_sched_wake_thread_locked
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.t0, abi.t1, flags
        stack_max 32
        stack_net 0
    end
    core_sched_wake_thread_locked:
        do
            let tid @ abi.arg0, tptr @ abi.arg1, jidx @ abi.arg2, i @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, align 16
                t0 = tid
                invoke thread_slot
                tptr := t0
                jidx:32 = mem32[tptr + st.ThreadObj.job_idx]

                // Scan for any OTHER RUNNING/RUNNABLE user thread in the same Job
                i = 0
                while i <u st.MAX_THREADS do
                    if i ~= tid then
                        t0 = i
                        invoke thread_slot
                        t1:32 = mem32[t0 + st.ThreadObj.in_use]
                        if t1:32 ~= 0 then
                            t1:32 = mem32[t0 + st.ThreadObj.is_user]
                            if t1:32 ~= 0 then
                                t1:32 = mem32[t0 + st.ThreadObj.job_idx]
                                if t1:32 == jidx:32 then
                                    t1:32 = mem32[t0 + st.ThreadObj.state]
                                    if t1:32 == st.THREAD_RUNNING then
                                        goto .mark_runnable
                                    end
                                    if t1:32 == st.THREAD_RUNNABLE then
                                        goto .mark_runnable
                                    end
                                end
                            end
                        end
                    end
                    i += 1
                end

                // Waking Job has no other active threads: prevent sleeper starvation by clamping Job.vruntime!
                if jidx:32 <u st.MAX_JOBS then
                    addr @t0, sched_min_job_vruntime
                    i = mem64[t0]
                    movi @t1, st.QUANTUM_NS
                    if i >u t1 then
                        i -= t1
                        t0 = jidx
                        invoke job_slot
                        t1 = mem64[t0 + st.JobObj.vruntime]
                        if t1 <u i then
                            mem64[t0 + st.JobObj.vruntime] = i
                        end
                    end
                end

            .mark_runnable:
                t1 = st.THREAD_RUNNABLE
                mem32[tptr + st.ThreadObj.state] = t1:32
            end
            ret
        end

    // core_notify_deadline_armed(arg0=deadline_ns, cpu) — caller holds NO spinlocks!
    // Wakes tickless-sleeping BSP (CPU 0) when a new PortTimer or timed futex/port_wait deadline is armed.
    align 4
    contract core_notify_deadline_armed
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, flags
        stack_max 48
        stack_net 0
    end
    core_notify_deadline_armed:
        do
            let dline @ abi.arg0, t0 @ abi.t0
            frame save abi.lr, align 16
                if dline ~= 0 then
                    t0:32 = mem32[cpu + tt.CpuLocal.cpu_id]
                    if t0:32 ~= 0 then
                        dline = CORE_RESCHED_VEC
                        invoke timer.timer_send_ipi_all_others
                    else
                        t0 = mem64[cpu + tt.CpuLocal.next_deadline_ns]
                        if t0 == 0 then
                            t0:32 = mem32[cpu + tt.CpuLocal.need_resched]
                            t0:32 += 1
                            mem32[cpu + tt.CpuLocal.need_resched] = t0:32
                        elseif dline <u t0 then
                            t0:32 = mem32[cpu + tt.CpuLocal.need_resched]
                            t0:32 += 1
                            mem32[cpu + tt.CpuLocal.need_resched] = t0:32
                        end
                    end
                end
            end
            ret
        end

    // core_sched_finish_switch(arg0=saved_irq, cpu) — releases sched_lock with caller's OWN saved IRQ state
    align 4
    contract core_sched_finish_switch
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    core_sched_finish_switch:
        do
            let in_irq @ abi.arg0, a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            frame save abi.lr, align 16
                a1 := in_irq
                addr @a0, sched_lock
                a2 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_release
            end
            ret
        end

    // core_user_thread_trampoline() — first execution frame for every new Ring-3/EL0 user thread
    align 4
if_arch x86
    contract core_user_thread_trampoline
        inputs    cpu
        outputs   none
        clobbers  rax, rbx, rcx, rdx, rsi, rdi, rbp, r8, r9, r10, r11, r12, r13, r14, r15, flags
        stack_max 192
        stack_net 0
        raw_entry
    end
elseif_arch aarch64
    contract core_user_thread_trampoline
        inputs    cpu
        outputs   none
        clobbers  x0, x1, x2, x3, x4, x5, x6, x7, x8, x9, x10, x11, x12, x13, x14, x15, x16, x17, x18, x19, x20, x21, x22, x23, x24, x25, x26, x27, x28, x29, x30, flags
        stack_max 192
        stack_net 0
        raw_entry
    end
end
    core_user_thread_trampoline:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, t0 @ abi.t0, t1 @ abi.t1
            // Release sched_lock held across sched_switch_ctx (IF=0 until enter_user_first iretq/eret!)
            a0 = 0
            invoke core_sched_finish_switch
            // Clear outer core_sched_resched() preempt_count guard before entering Ring-3/EL0
            t0 = 0
            mem32[cpu + tt.CpuLocal.preempt_count] = t0:32
            t0:32 = mem32[cpu + tt.CpuLocal.cpu_id]
            addr @t1, cpu_cur_tid
            t0:32 = mem32[t1 + t0 * 4]
            movi @t1, st.ThreadObj.SIZE
            t0 *= t1
            addr @t1, threads_pool
            t0 += t1
            a0 = mem64[t0 + st.ThreadObj.user_pc]
            a1 = mem64[t0 + st.ThreadObj.user_sp]
            a2 = mem64[t0 + st.ThreadObj.user_arg0]
            a3 = mem64[t0 + st.ThreadObj.user_tls]
            tail_invoke ctx_hal.enter_user_first
        end

    // core_sched_resched(cpu) — bill elapsed Job CPU-ns, expire deadlines, pick Job-fair next thread, arm tickless timer & switch!
    // Matches cb_sched_tick_fn contract cleanly so traps.asm calls it directly via advise:contract!
    align 4
if_arch aarch64
    contract core_sched_resched
        inputs    cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
        stack_max 432
        stack_net 0
    end
elseif_arch x86
    contract core_sched_resched
        inputs    cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 432
        stack_net 0
    end
end
    core_sched_resched:
        do
            let cid @ abi.s0, prev_tid @ abi.s1, next_tid @ abi.s2, now_ns @ abi.s3, best_jvr @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(prev_ptr: u64, next_ptr: u64, best_tvr: u64, cpu_bit: u64, saved_irq: u64, earliest_dl: u64, min_jvr: u64, best_home: u64), align 16

            .resched_top:
                // Skip if scheduler not yet started (during M1/M3 early boot)
                addr @t0, core_sched_active
                t0:32 = mem32[t0]
                if t0:32 == 0 then
                    goto .early_done
                end

                // Guard against IRQ-driven re-entry into core_sched_resched() while polling timers/waiters
                t0:32 = mem32[cpu + tt.CpuLocal.preempt_count]
                t0:32 += 1
                mem32[cpu + tt.CpuLocal.preempt_count] = t0:32

                // Clear need_resched BEFORE polling timers/waiters so any concurrent RESCHED IPI arriving
                // after core_ipc_poll_timers stays visible to the idle loop (closes lost-deadline IPI race!).
                t0 = 0
                mem32[cpu + tt.CpuLocal.need_resched] = t0:32

                invoke timer.timer_now_ns
                now_ns := r0

                // Expire any armed Port timers BEFORE taking futex_lock/sched_lock (strict lock order: 5 < 6 < 7!)
                // Returns ret0 = earliest remaining PortTimerRec deadline_ns (or 0 if none armed).
                a0 := now_ns
                invoke core_ipc_poll_timers
                mem64[stack + frame.earliest_dl] = r0

                // Expire blocked futex/port-wait deadlines under futex_lock(6) -> sched_lock(7) (eliminates futex/sched race!)
                addr @a0, futex_lock
                a1 = lt.LOCK_RANK_WAITQUEUE
                invoke lck.lock_take
                mem64[stack + frame.saved_irq] = r0

                addr @a0, sched_lock
                a1 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_take
                mem64[stack + frame.prev_ptr] = r0      // reuse dead local for inner sched_lock saved_irq

                cid = 0                                 // thread loop index during deadline expiry
                prev_tid = 0                            // any_expired flag
                while cid <u st.MAX_THREADS do
                    t0 = cid
                    invoke thread_slot
                    t1:32 = mem32[t0 + st.ThreadObj.state]
                    if t1:32 == st.THREAD_BLOCKED then
                        t1 = mem64[t0 + st.ThreadObj.wake_deadline]
                        if t1 ~= 0 then
                            if now_ns >=u t1 then
                                t1 = 0
                                mem64[t0 + st.ThreadObj.wake_deadline] = t1
                                mem64[t0 + st.ThreadObj.futex_vmo_id] = t1
                                mem32[t0 + st.ThreadObj.port_wait_idx] = t1:32
                                t1 = err.ERR_TIMED_OUT
                                mem32[t0 + st.ThreadObj.futex_result] = t1:32
                                a0 := cid
                                invoke core_sched_wake_thread_locked
                                prev_tid = 1
                            end
                        end
                    end
                    cid += 1
                end

                addr @a0, sched_lock
                a1 = mem64[stack + frame.prev_ptr]
                a2 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_release

                addr @a0, futex_lock
                a1 = mem64[stack + frame.saved_irq]
                a2 = lt.LOCK_RANK_WAITQUEUE
                invoke lck.lock_release

                // Broadcast RESCHED IPI if any timed sleepers woke so tickless-sleeping CPUs pick them up immediately!
                if prev_tid ~= 0 then
                    a0 = CORE_RESCHED_VEC
                    invoke timer.timer_send_ipi_all_others
                end

                addr @a0, sched_lock
                a1 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_take
                mem64[stack + frame.saved_irq] = r0
                cid:32 = mem32[cpu + tt.CpuLocal.cpu_id]

                // 1. Bill elapsed CPU-ns to outgoing thread & its Job (weighted vruntime!)
                addr @t0, cpu_cur_tid
                prev_tid:32 = mem32[t0 + cid * 4]
                t0 = prev_tid
                invoke thread_slot
                a0 := t0
                mem64[stack + frame.prev_ptr] = a0

                addr @t0, cpu_last_ts
                t1 = mem64[t0 + cid * 8]
                mem64[t0 + cid * 8] = now_ns
                if t1 ~= 0 then
                    if now_ns >u t1 then
                        a1 = now_ns
                        a1 -= t1                        // delta_ns
                        t0:32 = mem32[a0 + st.ThreadObj.is_user]
                        if t0:32 ~= 0 then
                            t0 = mem64[a0 + st.ThreadObj.cpu_ns]
                            t0 += a1
                            mem64[a0 + st.ThreadObj.cpu_ns] = t0
                            addr @t0, cpu_idle_tid
                            t0:32 = mem32[t0 + cid * 4]
                            if prev_tid:32 ~= t0:32 then
                                if cid <u CORE_MAX_CPUS then
                                    addr @a2, cpu_telem
                                    t0 = cid
                                    t0 <<= 6                    // * CpuTelemLine.SIZE (64)
                                    a2 += t0
                                    a3:32 = mem32[a2 + CpuTelemLine.seq]
                                    a3:32 += 1
                                    mem32[a2 + CpuTelemLine.seq] = a3:32
                                    if_arch aarch64
                                        dmb ishst
                                    elseif_arch x86
                                    end
                                    t1 = mem64[a2 + CpuTelemLine.busy_ns]
                                    t1 += a1
                                    mem64[a2 + CpuTelemLine.busy_ns] = t1
                                    a3:32 += 1
                                    if_arch aarch64
                                        stlr @a3:32, [@a2]
                                    elseif_arch x86
                                        mov dword [@a2], @a3:32
                                    end
                                end
                            end
                            t0 = mem64[a0 + st.ThreadObj.vruntime]
                            t0 += a1
                            mem64[a0 + st.ThreadObj.vruntime] = t0

                            t0:32 = mem32[a0 + st.ThreadObj.job_idx]
                            invoke job_slot
                            a2 = mem64[t0 + st.JobObj.cpu_ns_total]
                            a2 += a1
                            mem64[t0 + st.JobObj.cpu_ns_total] = a2

                            // job.vruntime += (delta_ns * BASE_WEIGHT) / job.cpu_weight
                            a2:32 = mem32[t0 + st.JobObj.cpu_weight]
                            if a2 == 0 then
                                a2 = st.BASE_WEIGHT
                            end
                            a3 = a1
                            movi @t1, st.BASE_WEIGHT
                            a3 *= t1
                            if_arch x86
                                mov rcx, @a2
                                mov rax, @a3
                                xor edx, edx
                                div rcx
                                mov @a3, rax
                            elseif_arch aarch64
                                udiv @a3, @a3, @a2
                            end
                            if a3 == 0 then
                                a3 = 1
                            end
                            a2 = mem64[t0 + st.JobObj.vruntime]
                            a2 += a3
                            mem64[t0 + st.JobObj.vruntime] = a2
                        end
                    end
                end

                // If outgoing thread was RUNNING (not BLOCKED/DEAD), make it RUNNABLE again
                t0:32 = mem32[a0 + st.ThreadObj.state]
                if t0:32 == st.THREAD_RUNNING then
                    t1:32 = mem32[a0 + st.ThreadObj.is_user]
                    if t1:32 ~= 0 then
                        t1 = st.THREAD_RUNNABLE
                        mem32[a0 + st.ThreadObj.state] = t1:32
                    end
                end

                // 3. Two-level Job-fair selection + nearest blocked deadline + min active Job vruntime + home_cpu affinity
                if_arch x86
                    mov @t0, 1
                    mov rcx, @cid
                    shl @t0, cl
                elseif_arch aarch64
                    mov @t0, 1
                    lsl @t0, @t0, @cid
                end
                mem64[stack + frame.cpu_bit] = t0
                addr @t0, cpu_idle_tid
                next_tid:32 = mem32[t0 + cid * 4]
                movi @best_jvr, 0xffffffffffffffff
                mem64[stack + frame.best_tvr] = best_jvr
                mem64[stack + frame.min_jvr] = best_jvr
                t0 = 0
                mem64[stack + frame.best_home] = t0

                // Once PID 1 (overseer) has terminated, select idle_tid & clear earliest_dl so BSP exits promptly!
                addr @t0, procs_pool
                t0 += st.ProcObj.SIZE
                t1:32 = mem32[t0 + st.ProcObj.state]
                if t1:32 ~= st.PROC_ALIVE then
                    t0 = 0
                    mem64[stack + frame.earliest_dl] = t0
                    a0 = st.MAX_THREADS                 // skip runnable scan -> stay on idle_tid!
                else
                    a0 = 0
                end
                while a0 <u st.MAX_THREADS do
                    t0 = a0
                    invoke thread_slot
                    t1:32 = mem32[t0 + st.ThreadObj.state]
                    if t1:32 == st.THREAD_BLOCKED then
                        a1 = mem64[t0 + st.ThreadObj.wake_deadline]
                        if a1 ~= 0 then
                            a2 = mem64[stack + frame.earliest_dl]
                            if a2 == 0 then
                                mem64[stack + frame.earliest_dl] = a1
                            elseif a1 <u a2 then
                                mem64[stack + frame.earliest_dl] = a1
                            end
                        end
                        goto .next_scan
                    end
                    a3:32 = mem32[t0 + st.ThreadObj.is_user]
                    if a3:32 == 0 then
                        goto .next_scan
                    end
                    if t1:32 ~= st.THREAD_RUNNABLE then
                        if t1:32 ~= st.THREAD_RUNNING then
                            goto .next_scan
                        end
                    end
                    // Resolve owning JobObj & track minimum active/runnable Job vruntime (sleeper clamp floor)
                    a2:32 = mem32[t0 + st.ThreadObj.job_idx]
                    movi @a3, st.JobObj.SIZE
                    a2 *= a3
                    addr @a3, jobs_pool
                    a2 += a3
                    a1 = mem64[a2 + st.JobObj.vruntime]
                    a3 = mem64[stack + frame.min_jvr]
                    if a1 <u a3 then
                        mem64[stack + frame.min_jvr] = a1
                    end
                    if t1:32 ~= st.THREAD_RUNNABLE then
                        goto .next_scan
                    end
                    // Never pick a thread still active on another CPU's stack!
                    if a0 ~= prev_tid then
                        t1:32 = mem32[t0 + st.ThreadObj.on_cpu]
                        if t1:32 ~= 0 then
                            goto .next_scan
                        end
                    end
                    // Check thread & job CPU affinity mask
                    a3 = mem64[t0 + st.ThreadObj.cpu_mask]
                    t1 = mem64[a2 + st.JobObj.cpu_mask]
                    a3 &= t1
                    t1 = mem64[stack + frame.cpu_bit]
                    a3 &= t1
                    if a3 == 0 then
                        goto .next_scan
                    end
                    // Compare Job vruntime first, then intra-Job thread vruntime with 0.25 ms home_cpu cache affinity!
                    a3 = mem64[t0 + st.ThreadObj.vruntime]
                    t1:32 = mem32[t0 + st.ThreadObj.home_cpu]
                    if t1:32 == cid:32 then
                        t1 = 1
                    else
                        t1 = 0
                    end
                    if a1 <u best_jvr then
                        best_jvr := a1
                        mem64[stack + frame.best_tvr] = a3
                        mem64[stack + frame.best_home] = t1
                        next_tid := a0
                    elseif a1 == best_jvr then
                        a2 = mem64[stack + frame.best_tvr]
                        a1 = mem64[stack + frame.best_home]
                        if t1 == a1 then
                            if a3 <u a2 then
                                mem64[stack + frame.best_tvr] = a3
                                mem64[stack + frame.best_home] = t1
                                next_tid := a0
                            end
                        elseif t1 ~= 0 then
                            // Candidate is cache-hot on cid: prefer if tvr <= best_tvr + SCHED_AFFINITY_NS
                            if a3 <=u a2 then
                                mem64[stack + frame.best_tvr] = a3
                                mem64[stack + frame.best_home] = t1
                                next_tid := a0
                            else
                                a1 = a3
                                a1 -= a2
                                movi @t0, SCHED_AFFINITY_NS
                                if a1 <=u t0 then
                                    mem64[stack + frame.best_tvr] = a3
                                    mem64[stack + frame.best_home] = t1
                                    next_tid := a0
                                end
                            end
                        else
                            // Current best is cache-hot on cid: candidate must lead by > SCHED_AFFINITY_NS
                            if a3 <u a2 then
                                a1 = a2
                                a1 -= a3
                                movi @t0, SCHED_AFFINITY_NS
                                if a1 >u t0 then
                                    mem64[stack + frame.best_tvr] = a3
                                    mem64[stack + frame.best_home] = t1
                                    next_tid := a0
                                end
                            end
                        end
                    end
                .next_scan:
                    a0 += 1
                end

                // Advance monotonic sched_min_job_vruntime floor from active/runnable Jobs
                a1 = mem64[stack + frame.min_jvr]
                movi @t0, 0xffffffffffffffff
                if a1 ~= t0 then
                    addr @t0, sched_min_job_vruntime
                    t1 = mem64[t0]
                    if a1 >u t1 then
                        mem64[t0] = a1
                    end
                end

                // Mark chosen next thread RUNNING
                t0 = next_tid
                invoke thread_slot
                a0 := t0
                mem64[stack + frame.next_ptr] = a0
                t0 = st.THREAD_RUNNING
                mem32[a0 + st.ThreadObj.state] = t0:32
                mem32[a0 + st.ThreadObj.home_cpu] = cid:32
                addr @t0, cpu_cur_tid
                mem32[t0 + cid * 4] = next_tid:32

                // Tickless one-shot timer arming: exact nearest-deadline for user/BSP, disarmed (0% CPU!) on idle
                t0:32 = mem32[a0 + st.ThreadObj.is_user]
                if t0:32 ~= 0 then
                    movi @a0, st.QUANTUM_NS
                    a1 = mem64[stack + frame.earliest_dl]
                    if a1 ~= 0 then
                        if a1 <=u now_ns then
                            movi @a0, SCHED_MIN_SLICE_NS
                        else
                            a1 -= now_ns
                            if a1 <u a0 then
                                a0 := a1
                            end
                        end
                    end
                    t0 = now_ns
                    t0 += a0
                    mem64[cpu + tt.CpuLocal.next_deadline_ns] = t0
                    invoke timer.timer_arm_oneshot_ns
                else
                    if cid ~= 0 then
                        // APs sleep completely disarmed until woken by RESCHED IPI!
                        t0 = 0
                        mem64[cpu + tt.CpuLocal.next_deadline_ns] = t0
                        invoke timer.timer_disarm
                    else
                        // BSP owns global timer wakeups while idle: disarm if no deadlines, else exact delta!
                        a1 = mem64[stack + frame.earliest_dl]
                        if a1 == 0 then
                            t0 = 0
                            mem64[cpu + tt.CpuLocal.next_deadline_ns] = t0
                            invoke timer.timer_disarm
                        else
                            if a1 >u now_ns then
                                a0 := a1
                                a0 -= now_ns
                                movi @t0, SCHED_MAX_IDLE_NS
                                if a0 >u t0 then
                                    a0 := t0
                                end
                            else
                                movi @a0, SCHED_MIN_SLICE_NS
                            end
                            t0 = now_ns
                            t0 += a0
                            mem64[cpu + tt.CpuLocal.next_deadline_ns] = t0
                            invoke timer.timer_arm_oneshot_ns
                        end
                    end
                end

                // If same thread wins, just release sched_lock and return!
                if next_tid == prev_tid then
                    a0 = mem64[stack + frame.saved_irq]
                    invoke core_sched_finish_switch
                    goto .done
                end

                // Record real per-CPU context switch count via lock-free SeqLock (IRQs masked under sched_lock)
                if cid <u CORE_MAX_CPUS then
                    addr @a0, cpu_telem
                    t0 = cid
                    t0 <<= 6                            // * CpuTelemLine.SIZE (64)
                    a0 += t0
                    a1:32 = mem32[a0 + CpuTelemLine.seq]
                    a1:32 += 1
                    mem32[a0 + CpuTelemLine.seq] = a1:32
                    if_arch aarch64
                        dmb ishst
                    elseif_arch x86
                    end
                    t1 = mem64[a0 + CpuTelemLine.switches]
                    t1 += 1
                    mem64[a0 + CpuTelemLine.switches] = t1
                    a1:32 += 1
                    if_arch aarch64
                        stlr @a1:32, [@a0]
                    elseif_arch x86
                        mov dword [@a0], @a1:32
                    end
                end

                // 4. Mark prev off-CPU and next on-CPU under sched_lock (held across sched_switch_ctx!)
                a1 = mem64[stack + frame.prev_ptr]
                t0 = 0
                mem32[a1 + st.ThreadObj.on_cpu] = t0:32
                a2 = mem64[stack + frame.next_ptr]
                t0 = 1
                mem32[a2 + st.ThreadObj.on_cpu] = t0:32

                // Eager FPU save (prev) -> VmSpace root switch -> Eager FPU restore (next) -> sched_switch_ctx
                t0:32 = mem32[a1 + st.ThreadObj.is_user]
                if t0:32 ~= 0 then
                    a0 = mem64[a1 + st.ThreadObj.fpu_va]
                    invoke fpu_hal.fpu_save
                end

                a2 = mem64[stack + frame.next_ptr]
                t0:32 = mem32[a2 + st.ThreadObj.is_user]
                if t0:32 ~= 0 then
                    t0:32 = mem32[a2 + st.ThreadObj.proc_idx]
                    invoke proc_slot
                    t0:32 = mem32[t0 + st.ProcObj.vmspace_idx]
                    invoke space_slot
                    a0 = mem64[t0 + st.VmSpaceRec.root_pa]
                    a1:32 = mem32[t0 + st.VmSpaceRec.asid]
                    invoke tlb.tlb_switch_user_root

                    a2 = mem64[stack + frame.next_ptr]
                    a0 = mem64[a2 + st.ThreadObj.fpu_va]
                    invoke fpu_hal.fpu_restore
                else
                    // Switching from user thread to kernel/idle: detach user CR3 / disable TTBR0 so VmSpace can quiesce!
                    a1 = mem64[stack + frame.prev_ptr]
                    t0:32 = mem32[a1 + st.ThreadObj.is_user]
                    if t0:32 ~= 0 then
                        invoke vmm.vmm_get_idle_root_pa
                        a0 := r0
                        a1 = 0
                        invoke tlb.tlb_switch_user_root
                    end
                end

                // Context switch with sched_lock HELD; resumed side / trampoline calls core_sched_finish_switch!
                a0 = mem64[stack + frame.prev_ptr]
                a0 += st.ThreadObj.saved_sp
                a2 = mem64[stack + frame.next_ptr]
                a1 = mem64[a2 + st.ThreadObj.saved_sp]
                a3 = mem64[a2 + st.ThreadObj.user_tls]
                a2 = mem64[a2 + st.ThreadObj.kstack_top]
                if_arch x86
                    call ctx_hal.sched_switch_ctx
                elseif_arch aarch64
                    stp x24, x25, [sp, -48]!
                    stp x26, x27, [sp, 16]
                    str x29, [sp, 32]
                    bl ctx_hal.sched_switch_ctx
                    ldr x29, [sp, 32]
                    ldp x26, x27, [sp, 16]
                    ldp x24, x25, [sp], 48
                end

                a0 = mem64[stack + frame.saved_irq]
                invoke core_sched_finish_switch
            .done:
                t0:32 = mem32[cpu + tt.CpuLocal.preempt_count]
                if t0:32 ~= 0 then
                    t0:32 -= 1
                    mem32[cpu + tt.CpuLocal.preempt_count] = t0:32
                end
                if t0:32 == 0 then
                    t1:32 = mem32[cpu + tt.CpuLocal.need_resched]
                    if t1:32 ~= 0 then
                        goto .resched_top
                    end
                end
            .early_done:
            end
            ret
        end

    // ---- core_ap_sched_enter(cpu) — AP tickless scheduler idle loop (verified cb_sched_tick_fn callback!) ----
    align 4
if_arch aarch64
    contract core_ap_sched_enter
        inputs    cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
        stack_max 464
        stack_net 0
    end
elseif_arch x86
    contract core_ap_sched_enter
        inputs    cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 464
        stack_net 0
    end
end
    core_ap_sched_enter:
        do
            let t0 @ abi.t0
            frame save abi.lr, align 16
                invoke cpu_hal.irq_enable
                invoke timer.timer_disarm
                t0 = 0
                mem64[cpu + tt.CpuLocal.next_deadline_ns] = t0
            .ap_sched_loop:
                addr @t0, core_sched_active
                t0:32 = mem32[t0]
                if t0:32 == 0 then
                    goto .ap_sched_done
                end
                invoke core_sched_resched
                // Atomic lost-wakeup-free tickless idle check: mask IRQs BEFORE checking pending work!
                invoke cpu_hal.irq_disable
                addr @t0, core_sched_active
                t0:32 = mem32[t0]
                if t0:32 == 0 then
                    invoke cpu_hal.irq_enable
                    goto .ap_sched_done
                end
                t0:32 = mem32[cpu + tt.CpuLocal.need_resched]
                if t0:32 ~= 0 then
                    invoke cpu_hal.irq_enable
                    goto .ap_sched_loop
                end
                invoke timer.timer_wait_irq_from_masked
                goto .ap_sched_loop
            .ap_sched_done:
                invoke timer.timer_disarm
                t0 = 0
                mem64[cpu + tt.CpuLocal.next_deadline_ns] = t0
            end
            ret
        end

    // ---- core_bsp_run_until_pid1_exits(cpu) -> (ret0=pid1_state, ret1=pid1_exit_code) ----
    align 4
if_arch aarch64
    contract core_bsp_run_until_pid1_exits
        inputs    cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
        stack_max 576
        stack_net 0
    end
elseif_arch x86
    contract core_bsp_run_until_pid1_exits
        inputs    cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 576
        stack_net 0
    end
end
    core_bsp_run_until_pid1_exits:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @t0, core_sched_active
                t1 = 1
                mem32[t0] = t1:32

                invoke cpu_hal.irq_enable
                a0 = CORE_RESCHED_VEC
                invoke timer.timer_send_ipi_all_others

            .bsp_loop:
                // Check PID 1 (procs_pool[1]) state
                addr @t0, procs_pool
                t0 += st.ProcObj.SIZE
                t1:32 = mem32[t0 + st.ProcObj.state]
                if t1:32 ~= st.PROC_ALIVE then
                    goto .pid1_done
                end

                // Drain pending device teardowns & deferred reaping ONLY when flagged (0% idle CPU!)
                addr @a0, core_reap_needed
                a1 = 0
                invoke atom.exchange_u64
                addr @t0, dev_teardown_any
                t1 = mem64[t0]
                r0 |= t1
                if r0 ~= 0 then
                    invoke core_drain_dev_teardowns
                end

                invoke core_sched_resched

                // Atomic lost-wakeup-free tickless idle check: disable IRQs BEFORE checking pending work!
                invoke cpu_hal.irq_disable
                addr @t0, procs_pool
                t0 += st.ProcObj.SIZE
                t1:32 = mem32[t0 + st.ProcObj.state]
                if t1:32 ~= st.PROC_ALIVE then
                    invoke cpu_hal.irq_enable
                    goto .pid1_done
                end
                addr @t0, dev_teardown_any
                t1 = mem64[t0]
                addr @t0, core_reap_needed
                r0 = mem64[t0]
                t1 |= r0
                if t1 ~= 0 then
                    invoke cpu_hal.irq_enable
                    goto .bsp_loop
                end
                t1:32 = mem32[cpu + tt.CpuLocal.need_resched]
                if t1:32 ~= 0 then
                    invoke cpu_hal.irq_enable
                    goto .bsp_loop
                end
                // Nothing pending: atomically enable IRQs & halt with ZERO lost-wakeup window!
                invoke timer.timer_wait_irq_from_masked
                // Drain any deferred dev_irq_pending / UART RX after real hardware IRQ or IPI wakeup (still 0% idle CPU!)
                invoke core_call_dev_poll
                goto .bsp_loop

            .pid1_done:
                // Stop scheduler, disarm local timer, and wake idle APs so they return cleanly to M3 idle loop
                addr @t0, core_sched_active
                r0 = 0
                mem32[t0] = r0:32
                invoke timer.timer_disarm
                t0 = 0
                mem64[cpu + tt.CpuLocal.next_deadline_ns] = t0
                a0 = CORE_RESCHED_VEC
                invoke timer.timer_send_ipi_all_others

                addr @t0, procs_pool
                t0 += st.ProcObj.SIZE
                r0:32 = mem32[t0 + st.ProcObj.state]
                addr @t0, core_pid1_exit
                r1 = mem64[t0]
            end
            ret
        end

    // ---- core_cur_proc_idx(cpu) -> ret0=proc_idx of currently executing thread ----
    align 4
    contract core_cur_proc_idx
        inputs    cpu
        outputs   abi.ret0
        clobbers  abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    core_cur_proc_idx:
        do
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            t0:32 = mem32[cpu + tt.CpuLocal.cpu_id]
            addr @t1, cpu_cur_tid
            t0:32 = mem32[t1 + t0 * 4]
            movi @t1, st.ThreadObj.SIZE
            t0 *= t1
            addr @t1, threads_pool
            t0 += t1
            r0:32 = mem32[t0 + st.ThreadObj.proc_idx]
            ret
        end

    // ---- core_handle_user_fault(arg0=reason, arg1=fault_addr, arg2=pc, arg3=sp, arg4=arch_code, cpu) ----
    // Matches cb_user_fault_fn! Latches first-writer-wins 64B FaultRecord, kills sibling threads, reschedules!
    align 4
if_arch aarch64
    contract core_handle_user_fault
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
        stack_max 640
        stack_net 0
    end
elseif_arch x86
    contract core_handle_user_fault
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 640
        stack_net 0
    end
end
    core_handle_user_fault:
        do
            let in_r @ abi.arg0, in_fa @ abi.arg1, in_pc @ abi.arg2, in_sp @ abi.arg3, in_ac @ abi.arg4
            let reason @ abi.s0, faddr @ abi.s1, pidx @ abi.s2, tid @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(pc_s: u64, sp_s: u64, ac_s: u64, ts_s: u64), align 16
                reason = in_r
                faddr = in_fa
                mem64[stack + frame.pc_s] = in_pc
                mem64[stack + frame.sp_s] = in_sp
                mem64[stack + frame.ac_s] = in_ac

                invoke timer.timer_now_ns
                mem64[stack + frame.ts_s] = r0

                t0:32 = mem32[cpu + tt.CpuLocal.cpu_id]
                addr @t1, cpu_cur_tid
                tid:32 = mem32[t1 + t0 * 4]
                t0 = tid
                invoke thread_slot
                pidx:32 = mem32[t0 + st.ThreadObj.proc_idx]

                invoke core_lock_take
                saved := r0

                // Classify fault against VmSpace VMAs (detects FAULT_STACK_GUARD & FAULT_PAGE_UNCOMMITTED!)
                t0 = pidx
                invoke proc_slot
                a0:32 = mem32[t0 + st.ProcObj.vmspace_idx]
                if a0:32 <u st.MAX_VMSPACES then
                    a1 := faddr
                    a2 := reason
                    invoke core_vm_classify_fault_locked
                    reason := r0
                end

                // First-writer-wins atomic FaultRecord latch
                t0 = pidx
                invoke proc_slot
                t1:32 = mem32[t0 + st.ProcObj.fault_latched]
                if t1:32 == 0 then
                    t1 = 1
                    mem32[t0 + st.ProcObj.fault_latched] = t1:32
                    a0 = t0
                    a0 += st.ProcObj.fault_rec
                    mem32[a0 + tt.FaultRecord.reason] = reason:32
                    t1 = 0
                    mem32[a0 + tt.FaultRecord.exit_status] = t1:32
                    mem64[a0 + tt.FaultRecord.fault_addr] = faddr
                    t1 = mem64[stack + frame.pc_s]
                    mem64[a0 + tt.FaultRecord.pc] = t1
                    t1 = mem64[stack + frame.sp_s]
                    mem64[a0 + tt.FaultRecord.sp] = t1
                    a1 := t0
                    t0 = tid
                    invoke thread_slot
                    t1 = mem64[t0 + st.ThreadObj.id]
                    t0 := a1
                    mem64[a0 + tt.FaultRecord.thread_id] = t1
                    t1 = mem64[stack + frame.ac_s]
                    mem64[a0 + tt.FaultRecord.arch_code] = t1
                    t1 = mem64[stack + frame.ts_s]
                    mem64[a0 + tt.FaultRecord.timestamp_ns] = t1
                    t1 = 0
                    mem64[a0 + tt.FaultRecord.reserved] = t1
                end

                t1 = st.PROC_FAULTED
                mem32[t0 + st.ProcObj.state] = t1:32

                a0 := pidx
                a1 = 1                                  // abrupt fault -> STREAM_ABORT on open streams
                invoke core_proc_terminate_locked
                addr @t0, dev_teardown_pending
                t1 = 1
                mem8[t0 + pidx] = t1
                addr @t0, dev_teardown_any
                mem64[t0] = t1

                a0 := saved
                invoke core_lock_release

                // Broadcast non-halting PROC_HALT IPI so running siblings drop off other CPUs
                a0 = CORE_PROCHALT_VEC
                invoke timer.timer_send_ipi_all_others

                // Reschedule away from this dead thread cleanly (never halts CPU!)
                invoke core_sched_resched
            end
            ret
        end

    // ---- core_thread_alloc_locked(arg0=proc_idx, arg1=pc, arg2=sp, arg3=arg0_val, arg4=tls, arg5=start_runnable, cpu) -> (ret0=tid, ret1=err) ----
    align 4
    contract core_thread_alloc_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 512
        stack_net 0
    end
    core_thread_alloc_locked:
        do
            let in_pidx @ abi.arg0, in_pc @ abi.arg1, in_sp @ abi.arg2, in_uarg @ abi.arg3, in_tls @ abi.arg4, in_run @ abi.arg5
            let pidx @ abi.s0, tid @ abi.s1, kslot @ abi.s2, ktop @ abi.s3, jidx @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(pc_s: u64, sp_s: u64, ua_s: u64, tls_s: u64, run_s: u64, pas: u8[32], alloc_n: u64), align 16
                pidx = in_pidx
                mem64[stack + frame.pc_s] = in_pc
                mem64[stack + frame.sp_s] = in_sp
                mem64[stack + frame.ua_s] = in_uarg
                mem64[stack + frame.tls_s] = in_tls
                mem64[stack + frame.run_s] = in_run

                // Find free ThreadObj slot (skip idle slots 0..online_cpus-1)
                addr @t0, core_online_cpus
                tid = mem64[t0]
                while tid <u st.MAX_THREADS do
                    t0 = tid
                    invoke thread_slot
                    t1:32 = mem32[t0 + st.ThreadObj.in_use]
                    if t1:32 == 0 then
                        goto .got_t
                    end
                    tid += 1
                end
                r0 = 0
                r1 = err.ERR_QUOTA
                goto .done

            .got_t:
                // Reuse permanently bound 16 KiB guarded kstack on recycled ThreadObj slot (0 shootdowns!)
                t0 = tid
                invoke thread_slot
                ktop = mem64[t0 + st.ThreadObj.kstack_top]
                if ktop ~= 0 then
                    kslot:32 = mem32[t0 + st.ThreadObj.kstack_slot]
                    goto .have_kstack
                end

                // First-time slot use: allocate 4 physical pages + VM_GUARD_BOTH 16 KiB kernel stack!
                a0 = 8
                a1 = 1
                invoke core_ensure_pt_pages
                if r0 ~= err.OK then
                    r0 = 0
                    r1 = err.ERR_OOM
                    goto .done
                end
                t0 = 0
                mem64[stack + frame.alloc_n] = t0
                while t0 <u 4 do
                    a0 = 1
                    invoke pmm.pmm_alloc_zero_page
                    if r1 ~= err.OK then
                        goto .err_free_pas
                    end
                    t0 = mem64[stack + frame.alloc_n]
                    addr_stack @t1, frame.pas
                    mem64[t1 + t0 * 8] = r0
                    t0 += 1
                    mem64[stack + frame.alloc_n] = t0
                end

                addr @t0, core_kstack_slot
                kslot = mem64[t0]
                t1 = kslot
                t1 += 1
                mem64[t0] = t1

                a0 := kslot
                addr_stack @t1, frame.pas
                a1 = mem64[t1 + 0]
                a2 = mem64[t1 + 8]
                a3 = mem64[t1 + 16]
                a4 = mem64[t1 + 24]
                invoke vmm.vmm_map_kstack_slot
                if r1 ~= err.OK then
                    goto .err_free_pas
                end
                ktop := r0

            .have_kstack:
                // Fetch owning Job index from ProcObj
                t0 = pidx
                invoke proc_slot
                jidx:32 = mem32[t0 + st.ProcObj.job_idx]

                // Initialize ThreadObj + FPU state + initial sched_switch_ctx frame
                t0 = tid
                invoke thread_slot

                addr @a0, core_next_id
                a1 = mem64[a0]
                a1 += 1
                mem64[a0] = a1
                mem64[t0 + st.ThreadObj.id] = a1
                mem32[t0 + st.ThreadObj.proc_idx] = pidx:32
                mem32[t0 + st.ThreadObj.job_idx] = jidx:32
                mem32[t0 + st.ThreadObj.kstack_slot] = kslot:32
                mem64[t0 + st.ThreadObj.kstack_top] = ktop

                a0 := ktop
                addr @a1, core_user_thread_trampoline
                invoke ctx_hal.sched_prepare_kstack
                // Recompute t0 (clobbered by sched_prepare_kstack!)
                t0 = tid
                invoke thread_slot
                mem64[t0 + st.ThreadObj.saved_sp] = r0

                a0 = mem64[stack + frame.pc_s]
                mem64[t0 + st.ThreadObj.user_pc] = a0
                a0 = mem64[stack + frame.sp_s]
                mem64[t0 + st.ThreadObj.user_sp] = a0
                a0 = mem64[stack + frame.ua_s]
                mem64[t0 + st.ThreadObj.user_arg0] = a0
                a0 = mem64[stack + frame.tls_s]
                mem64[t0 + st.ThreadObj.user_tls] = a0

                // Wire 16B-aligned FPU save buffer & initialize architectural default MXCSR/FCW
                a0 = tid
                movi @t1, st.FPU_STATE_BYTES
                a0 *= t1
                addr @a1, fpu_pool
                a0 += a1
                mem64[t0 + st.ThreadObj.fpu_va] = a0
                invoke fpu_hal.fpu_init_state

                // Recompute t0 (clobbered by fpu_init_state)
                t0 = tid
                invoke thread_slot

                a0 = 0
                mem64[t0 + st.ThreadObj.vruntime] = a0
                mem64[t0 + st.ThreadObj.cpu_ns] = a0
                mem64[t0 + st.ThreadObj.wake_deadline] = a0
                mem64[t0 + st.ThreadObj.futex_vmo_id] = a0
                movi @a0, 0xffffffffffffffff
                mem64[t0 + st.ThreadObj.cpu_mask] = a0
                // Publish ThreadObj visible to SMP scheduler under sched_lock(7)!
                // Initialize new thread vruntime to minimum vruntime of live siblings in its Job (anti-starvation!)
                addr @a0, sched_lock
                a1 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_take
                mem64[stack + frame.alloc_n] = r0       // reuse dead local for sched saved_irq

                movi @a1, 0xffffffffffffffff            // min_sibling_tvr
                a0 = 0
                while a0 <u st.MAX_THREADS do
                    if a0 ~= tid then
                        t0 = a0
                        invoke thread_slot
                        t1:32 = mem32[t0 + st.ThreadObj.in_use]
                        if t1:32 ~= 0 then
                            t1:32 = mem32[t0 + st.ThreadObj.is_user]
                            if t1:32 ~= 0 then
                                t1:32 = mem32[t0 + st.ThreadObj.job_idx]
                                if t1:32 == jidx:32 then
                                    t1:32 = mem32[t0 + st.ThreadObj.state]
                                    if t1:32 ~= st.THREAD_DEAD then
                                        t1 = mem64[t0 + st.ThreadObj.vruntime]
                                        if t1 <u a1 then
                                            a1 := t1
                                        end
                                    end
                                end
                            end
                        end
                    end
                    a0 += 1
                end
                movi @t0, 0xffffffffffffffff
                if a1 == t0 then
                    a1 = 0
                end

                t0 = tid
                invoke thread_slot
                mem64[t0 + st.ThreadObj.vruntime] = a1
                a0 = 1
                mem32[t0 + st.ThreadObj.is_user] = a0:32
                mem32[t0 + st.ThreadObj.in_use] = a0:32
                a0 = 0
                mem32[t0 + st.ThreadObj.on_cpu] = a0:32

                a0 = mem64[stack + frame.run_s]
                if a0 ~= 0 then
                    a0 := tid
                    invoke core_sched_wake_thread_locked
                else
                    a0 = st.THREAD_BLOCKED
                    mem32[t0 + st.ThreadObj.state] = a0:32
                end

                addr @a0, sched_lock
                a1 = mem64[stack + frame.alloc_n]
                a2 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_release

                // Increment ProcObj.live_threads
                t0 = pidx
                invoke proc_slot
                a0:32 = mem32[t0 + st.ProcObj.live_threads]
                a0:32 += 1
                mem32[t0 + st.ProcObj.live_threads] = a0:32

                r0 := tid
                r1 = err.OK
                goto .done

            .err_free_pas:
                t0 = mem64[stack + frame.alloc_n]
                while t0 ~= 0 do
                    t0 -= 1
                    mem64[stack + frame.alloc_n] = t0
                    addr_stack @t1, frame.pas
                    a0 = mem64[t1 + t0 * 8]
                    a1 = 0
                    invoke pmm.pmm_free_order
                    t0 = mem64[stack + frame.alloc_n]
                end
                r0 = 0
                r1 = err.ERR_OOM
            .done:
            end
            ret
        end

    // ---- core_vmo_copy_from_vmo_locked(arg0=dst_vmo, arg1=src_vmo, arg2=src_off, arg3=len) ----
    // Copies `len` bytes from page-aligned `src_off` in `src_vmo` to offset 0 in `dst_vmo` (8-byte word fast path).
    align 4
    contract core_vmo_copy_from_vmo_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    core_vmo_copy_from_vmo_locked:
        do
            let in_dst @ abi.arg0, in_src @ abi.arg1, in_off @ abi.arg2, in_len @ abi.arg3
            let dst_arr @ abi.s0, src_arr @ abi.s1, src_pg @ abi.s2, rem @ abi.s3, dst_pg @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                src_pg = in_off
                src_pg >>= typ.PAGE_SHIFT
                rem = in_len
                dst_pg = 0

                t0 = in_dst
                invoke vmo_slot
                dst_arr = mem64[t0 + st.VmObjRec.pages_pa_va]

                t0 = in_src
                invoke vmo_slot
                src_arr = mem64[t0 + st.VmObjRec.pages_pa_va]

                movi @a3, typ.RUBY_HHDM_BASE
                movi @a4, typ.PAGE_SIZE
                while rem ~= 0 do
                    a0 = mem64[dst_arr + dst_pg * 8]
                    a0 += a3
                    t0 = src_pg
                    t0 += dst_pg
                    a1 = mem64[src_arr + t0 * 8]
                    a1 += a3
                    if rem >=u a4 then
                        a2 = 0
                        while a2 <u a4 do
                            t0 = mem64[a1 + a2]
                            mem64[a0 + a2] = t0
                            a2 += 8
                        end
                        rem -= a4
                    else
                        a2 = 0
                        while a2 <u rem do
                            t0 = mem8[a1 + a2]
                            mem8[a0 + a2] = t0
                            a2 += 1
                        end
                        rem = 0
                    end
                    dst_pg += 1
                end
            end
            ret
        end

    // ---- core_validate_rel0_vmo_locked(arg0=img_vmo, arg1=hdr_va, arg2=info_ptr) -> ret0=EXE_OK or EXE_ERR_INVAL ----
    // Validates REL0 directly from `img_vmo` backing pages (0 temp allocation; supports file_bytes up to 32 MiB!).
    align 4
    contract core_validate_rel0_vmo_locked
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 128
        stack_net 0
    end
    core_validate_rel0_vmo_locked:
        do
            let in_vmo @ abi.arg0, in_hdr @ abi.arg1, in_info @ abi.arg2
            let pa_arr @ abi.s0, cnt @ abi.s1, idx @ abi.s2, seg_i @ abi.s3, hhdm @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            t0:32 = mem32[in_info + sgex.ExeInfo.rel0_off]
            if t0:32 == 0 then
                r0 = gex_abi.EXE_OK
                ret
            end
            t1:32 = mem32[in_info + sgex.ExeInfo.rel0_size]
            if t1:32 == 0 then
                movi @r0, gex_abi.EXE_ERR_INVAL
                ret
            end
            a3 = t1
            a3 &= 7
            if a3 ~= 0 then
                movi @r0, gex_abi.EXE_ERR_INVAL
                ret
            end
            movi @a3, gex_abi.EXE_CAP_REL0
            if t1 >u a3 then
                movi @r0, gex_abi.EXE_ERR_INVAL
                ret
            end
            a3 = t0
            a3 += t1
            if a3 <u t0 then
                movi @r0, gex_abi.EXE_ERR_INVAL
                ret
            end
            a4 = mem64[in_info + sgex.ExeInfo.file_bytes]
            if a3 >u a4 then
                movi @r0, gex_abi.EXE_ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(hdr_s: u64, rel_off: u64, prev_rva: u64, scnt: u64), align 16
                mem64[stack + frame.hdr_s] = in_hdr
                mem64[stack + frame.rel_off] = t0
                cnt = t1
                cnt >>= 3
                t0 = mem8[in_info + sgex.ExeInfo.seg_count]
                mem64[stack + frame.scnt] = t0
                t0 = in_vmo
                invoke vmo_slot
                pa_arr = mem64[t0 + st.VmObjRec.pages_pa_va]
                movi @hhdm, typ.RUBY_HHDM_BASE
                idx = 0
                seg_i = 0

                while idx <u cnt do
                    a0 = idx
                    a0 <<= 3
                    a1 = mem64[stack + frame.rel_off]
                    a0 += a1
                    a1 = a0
                    a1 >>= typ.PAGE_SHIFT
                    a2 = mem64[pa_arr + a1 * 8]
                    a2 += hhdm
                    a0 &= typ.PAGE_OFFSET_MASK
                    a4 = mem64[a2 + a0]             // rva (8-byte aligned -> never crosses page!)

                    t0 = a4
                    t0 &= 7
                    if t0 ~= 0 then
                        movi @r0, gex_abi.EXE_ERR_INVAL
                        goto .done
                    end
                    if idx ~= 0 then
                        t0 = mem64[stack + frame.prev_rva]
                        if a4 <=u t0 then
                            movi @r0, gex_abi.EXE_ERR_INVAL
                            goto .done
                        end
                    end
                    mem64[stack + frame.prev_rva] = a4
                    a5 = a4
                    a5 += 8
                    if a5 <u a4 then
                        movi @r0, gex_abi.EXE_ERR_INVAL
                        goto .done
                    end

                    // Advance monotone segment cursor until seg.vaddr_rva + seg.file_size > rva
                    t0 = 0
                    while seg_i <u 16 do
                        t1 = mem64[stack + frame.scnt]
                        if seg_i >=u t1 then
                            break
                        end
                        a0 = seg_i
                        a0 <<= 5
                        a1 = mem64[stack + frame.hdr_s]
                        a0 += a1
                        a0 += gex_abi.ExeHeader.SIZE
                        a1 = mem64[a0 + gex_abi.ExeSegment.vaddr_rva]
                        a2:32 = mem32[a0 + gex_abi.ExeSegment.file_size]
                        a3 = a1
                        a3 += a2
                        if a4 >=u a3 then
                            seg_i += 1
                            continue
                        end
                        if a4 <u a1 then
                            break
                        end
                        if a5 >u a3 then
                            break
                        end
                        a1 = mem8[a0 + gex_abi.ExeSegment.kind]
                        if a1 == gex_abi.SEG_RO_REL then
                            t0 = 1
                        elseif a1 == gex_abi.SEG_RW then
                            t0 = 1
                        end
                        break
                    end
                    if t0 == 0 then
                        movi @r0, gex_abi.EXE_ERR_INVAL
                        goto .done
                    end
                    idx += 1
                end
                r0 = gex_abi.EXE_OK
            .done:
            end
            ret
        end

    // ---- core_apply_rel0_seg_locked(arg0=dst_vmo, arg1=seg_va, arg2=seg_file_end, arg3=load_bias, arg4=src, arg5=is_vmo) ----
    // Applies all validated REL0 u64 RVAs falling in [seg_va, seg_file_end) to private `dst_vmo` (`*(u64*)slot += load_bias`).
    align 4
    contract core_apply_rel0_seg_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.t0, abi.t1, flags
        stack_max 128
        stack_net 0
    end
    core_apply_rel0_seg_locked:
        do
            let in_dst @ abi.arg0, in_sva @ abi.arg1, in_send @ abi.arg2, in_bias @ abi.arg3, in_src @ abi.arg4, in_vmo @ abi.arg5
            let dst_arr @ abi.s0, src_base @ abi.s1, cnt @ abi.s2, idx @ abi.s3, hhdm @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, t0 @ abi.t0, t1 @ abi.t1

            if in_bias == 0 then
                ret
            end
            addr @t0, gex_info_buf
            t1:32 = mem32[t0 + sgex.ExeInfo.rel0_size]
            if t1:32 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(seg_va: u64, seg_end: u64, bias: u64, is_vmo: u64, rel_off: u64), align 16
                mem64[stack + frame.seg_va] = in_sva
                mem64[stack + frame.seg_end] = in_send
                mem64[stack + frame.bias] = in_bias
                mem64[stack + frame.is_vmo] = in_vmo
                a1:32 = mem32[t0 + sgex.ExeInfo.rel0_off]
                mem64[stack + frame.rel_off] = a1
                cnt = t1
                cnt >>= 3

                t0 = in_dst
                invoke vmo_slot
                dst_arr = mem64[t0 + st.VmObjRec.pages_pa_va]

                if in_vmo ~= 0 then
                    t0 = in_src
                    invoke vmo_slot
                    src_base = mem64[t0 + st.VmObjRec.pages_pa_va]
                else
                    src_base = in_src
                end
                movi @hhdm, typ.RUBY_HHDM_BASE
                idx = 0

                while idx <u cnt do
                    a0 = idx
                    a0 <<= 3
                    a1 = mem64[stack + frame.rel_off]
                    a0 += a1
                    t0 = mem64[stack + frame.is_vmo]
                    if t0 ~= 0 then
                        a1 = a0
                        a1 >>= typ.PAGE_SHIFT
                        a2 = mem64[src_base + a1 * 8]
                        a2 += hhdm
                        a0 &= typ.PAGE_OFFSET_MASK
                        a3 = mem64[a2 + a0]
                    else
                        a3 = mem64[src_base + a0]
                    end

                    a0 = mem64[stack + frame.seg_va]
                    if a3 <u a0 then
                        idx += 1
                        continue
                    end
                    a1 = mem64[stack + frame.seg_end]
                    if a3 >=u a1 then
                        break                       // REL0 RVAs are strictly ascending!
                    end

                    a3 -= a0                        // seg_off (8B-aligned)
                    a1 = a3
                    a1 >>= typ.PAGE_SHIFT
                    a2 = mem64[dst_arr + a1 * 8]
                    a2 += hhdm
                    a3 &= typ.PAGE_OFFSET_MASK
                    a2 += a3
                    t0 = mem64[a2]
                    t1 = mem64[stack + frame.bias]
                    t0 += t1
                    mem64[a2] = t0
                    idx += 1
                end
            end
            ret
        end

    // ---- core_spawn_from_gex_buf(arg0=job_idx, arg1=gex_va, arg2=gex_len, arg3=entry_arg, arg4=stack_bytes, arg5=flags, cpu) -> (ret0=proc_idx, ret1=err) ----
    // Spawns EXE_KIND_USER from a contiguous kernel buffer (e.g., PID 1 overseer from initrd).
    align 4
    contract core_spawn_from_gex_buf
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 1280
        stack_net 0
    end
    core_spawn_from_gex_buf:
        do
            let in_flg @ abi.arg5, t0 @ abi.t0
            movi @t0, ~SPAWN_INTERNAL_VMO
            in_flg &= t0
            tail_invoke core_spawn_exe_common
        end

    // ---- core_spawn_from_vmo(arg0=job_idx, arg1=img_vmo_idx, arg2=file_bytes, arg3=entry_arg, arg4=stack_bytes, arg5=flags, cpu) -> (ret0=proc_idx, ret1=err) ----
    // Spawns EXE_KIND_USER directly from a caller-pinned VMO_F_SEALED_EXEC image VmObj:
    // zero-copy maps SEG_RX/SEG_RO, skips unmapped DEP0/SRC0 tails (up to 32 MiB), relocates REL0 into SEG_RO_REL/SEG_RW & seals SEG_RO_REL RO!
    align 4
    contract core_spawn_from_vmo
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 1280
        stack_net 0
    end
    core_spawn_from_vmo:
        do
            let in_flg @ abi.arg5, t0 @ abi.t0
            movi @t0, SPAWN_INTERNAL_VMO
            in_flg |= t0
            tail_invoke core_spawn_exe_common
        end

    // ---- core_spawn_exe_common(arg0=job_idx, arg1=src_buf_or_vmo, arg2=file_bytes, arg3=entry_arg, arg4=stack_bytes, arg5=flags, cpu) -> (ret0=proc_idx, ret1=err) ----
    align 4
    contract core_spawn_exe_common
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 1280
        stack_net 0
    end
    core_spawn_exe_common:
        do
            let in_jidx @ abi.arg0, in_buf @ abi.arg1, in_len @ abi.arg2, in_earg @ abi.arg3, in_stk @ abi.arg4, in_flg @ abi.arg5
            let jidx @ abi.s0, gbuf @ abi.s1, sidx @ abi.s2, pidx @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(glen: u64, earg: u64, stk_sz: u64, sflags: u64, is_vmo: u64, hdr_va: u64, load_bias: u64, tmp_p0_va: u64, tmp_p0_ord: u64, seg_i: u64, seg_cnt: u64, seg_ptr: u64, vmo_i: u64, entry_va: u64, stk_va: u64, need_tlb: u64, need_reap: u64), align 16
                jidx = in_jidx
                gbuf = in_buf
                mem64[stack + frame.glen] = in_len
                mem64[stack + frame.earg] = in_earg
                if in_stk == 0 then
                    movi @in_stk, USER_DEFAULT_STACK
                end
                // Align stack up to 4 KiB
                t0 = typ.PAGE_OFFSET_MASK
                in_stk += t0
                movi @t0, typ.PAGE_MASK
                in_stk &= t0
                mem64[stack + frame.stk_sz] = in_stk
                movi @t0, SPAWN_INTERNAL_VMO
                t1 = in_flg
                t1 &= t0
                if t1 ~= 0 then
                    t1 = 1
                end
                mem64[stack + frame.is_vmo] = t1
                t0 = ~t0
                in_flg &= t0
                mem64[stack + frame.sflags] = in_flg
                t0 = 0
                mem64[stack + frame.need_tlb] = t0
                mem64[stack + frame.need_reap] = t0

                invoke core_lock_take
                saved := r0

                // 1. Validate EXE1 USER image (CRC32C + W^X + segment bounds + entry_rva + REL0!)
                addr @a2, gex_policy_buf
                t0 = CORE_EXE_ARCH
                mem8[a2 + sgex.ExePolicy.expected_arch] = t0
                t0 = gex_abi.EXE_KIND_USER
                mem8[a2 + sgex.ExePolicy.expected_kind] = t0
                t0 = typ.PAGE_SHIFT
                mem8[a2 + sgex.ExePolicy.host_page_shift] = t0
                t0 = 0
                mem8[a2 + sgex.ExePolicy._pad0] = t0
                mem64[a2 + sgex.ExePolicy.host_isa_mask] = t0

                t1 = mem64[stack + frame.is_vmo]
                if t1 == 0 then
                    // Contiguous buffer path: validate header + segments + REL0 in one shot via sgex.validate!
                    t0 = sgex.EXE_VAL_F_CHECK_REL0
                    mem32[a2 + sgex.ExePolicy.flags] = t0:32
                    mem64[stack + frame.hdr_va] = gbuf
                    a0 := gbuf
                    a1 = mem64[stack + frame.glen]
                    addr @a3, gex_info_buf
                    invoke sgex.validate
                    if r0 ~= 0 then
                        r1 = err.ERR_INVAL
                        r0 = 0
                        goto .unlock_ret
                    end
                else
                    // Zero-copy VMO path: validate Page 0 (0 alloc for 4 KiB granule!) + seg_payload_end cap + per-page REL0!
                    mem32[a2 + sgex.ExePolicy.flags] = t0:32
                    t0 = gbuf
                    invoke vmo_slot
                    a4 = mem64[t0 + st.VmObjRec.pages_pa_va]
                    a5 = mem64[t0 + st.VmObjRec.size_bytes]
                    a0 = mem64[a4 + 0]
                    movi @t1, typ.RUBY_HHDM_BASE
                    a0 += t1                            // page0_va
                    mem64[stack + frame.hdr_va] = a0
                    mem64[stack + frame.tmp_p0_va] = a0
                    t0 = 0xff
                    mem64[stack + frame.tmp_p0_ord] = t0

                    t0 = mem8[a0 + gex_abi.ExeHeader.page_shift]
                    if t0 == 12 then
                        // Standard 4 KiB granule: Page 0 is contiguous, zero temp allocation!
                    elseif t0 == 14 then
                        goto .alloc_big_p0
                    elseif t0 == 16 then
                    .alloc_big_p0:
                        a1 = t0
                        a1 -= 12                        // buddy order (2 for 16 KiB, 4 for 64 KiB)
                        mem64[stack + frame.tmp_p0_ord] = a1
                        a3 = typ.PAGE_SIZE
                        if_arch x86
                            mov rcx, @a1
                            shl @a3, cl
                        elseif_arch aarch64
                            lsl @a3, @a3, @a1
                        end
                        t1 = mem64[stack + frame.glen]
                        if t1 <u a3 then
                            r1 = err.ERR_INVAL
                            r0 = 0
                            goto .unlock_ret
                        end
                        if a5 <u a3 then
                            r1 = err.ERR_INVAL
                            r0 = 0
                            goto .unlock_ret
                        end
                        a0 := a1
                        a1 = 0
                        invoke pmm.pmm_alloc_order
                        if r1 ~= err.OK then
                            r0 = 0
                            goto .unlock_ret
                        end
                        movi @t1, typ.RUBY_HHDM_BASE
                        r0 += t1
                        mem64[stack + frame.tmp_p0_va] = r0
                        // Copy [0 .. pg_sz) pages from image_vmo into contiguous temp Page 0 buffer
                        t0 = gbuf
                        invoke vmo_slot
                        a4 = mem64[t0 + st.VmObjRec.pages_pa_va]
                        a1 = mem64[stack + frame.tmp_p0_ord]
                        a3 = 1
                        if_arch x86
                            mov rcx, @a1
                            shl @a3, cl
                        elseif_arch aarch64
                            lsl @a3, @a3, @a1
                        end                             // a3 = page count (4 or 16)
                        a5 = 0
                        movi @a2, typ.PAGE_SIZE
                        while a5 <u a3 do
                            a0 = mem64[a4 + a5 * 8]
                            movi @t1, typ.RUBY_HHDM_BASE
                            a0 += t1
                            a1 = a5
                            a1 <<= typ.PAGE_SHIFT
                            t1 = mem64[stack + frame.tmp_p0_va]
                            a1 += t1
                            t0 = 0
                            while t0 <u a2 do
                                t1 = mem64[a0 + t0]
                                mem64[a1 + t0] = t1
                                t0 += 8
                            end
                            a5 += 1
                        end
                    else
                        r1 = err.ERR_INVAL
                        r0 = 0
                        goto .unlock_ret
                    end

                    a0 = mem64[stack + frame.tmp_p0_va]
                    a1 = mem64[stack + frame.glen]
                    addr @a2, gex_policy_buf
                    addr @a3, gex_info_buf
                    invoke sgex.validate
                    pidx := r0                          // save validation status in callee-saved s3 across optional free
                    a1 = mem64[stack + frame.tmp_p0_ord]
                    if a1 ~= 0xff then
                        a0 = mem64[stack + frame.tmp_p0_va]
                        movi @t0, typ.RUBY_HHDM_BASE
                        a0 -= t0
                        invoke pmm.pmm_free_order
                    end
                    if pidx ~= 0 then
                        r1 = err.ERR_INVAL
                        r0 = 0
                        goto .unlock_ret
                    end

                    // Enforce mapped segment payload cap (unmapped DEP0/SRC0 tails after seg_payload_end are exempt up to 32 MiB!)
                    addr @t0, gex_info_buf
                    t1 = mem64[t0 + sgex.ExeInfo.seg_payload_end]
                    movi @a0, EXE_MAX_IMAGE_BYTES
                    if t1 >u a0 then
                        r1 = err.ERR_RANGE
                        r0 = 0
                        goto .unlock_ret
                    end

                    // Validate REL0 directly from image_vmo pages (0 temp allocation!)
                    a0 := gbuf
                    a1 = mem64[stack + frame.hdr_va]
                    addr @a2, gex_info_buf
                    invoke core_validate_rel0_vmo_locked
                    if r0 ~= 0 then
                        r1 = err.ERR_INVAL
                        r0 = 0
                        goto .unlock_ret
                    end
                end

                addr @t0, gex_info_buf
                t1 = mem64[t0 + sgex.ExeInfo.entry_rva]
                movi @a0, USER_PIC_BASE
                t1 += a0
                mem64[stack + frame.entry_va] = t1
                t1 = mem64[t0 + sgex.ExeInfo.image_base]
                a0 -= t1                                // load_bias = USER_PIC_BASE - hdr.image_base
                mem64[stack + frame.load_bias] = a0
                t1 = mem8[t0 + sgex.ExeInfo.seg_count]
                mem64[stack + frame.seg_cnt] = t1

                // 2. Allocate free ProcObj slot (slot 1 = PID 1 overseer, 2..MAX_PROCS-1 = children)
                pidx = 1
                while pidx <u st.MAX_PROCS do
                    t0 = pidx
                    invoke proc_slot
                    t1:32 = mem32[t0 + st.ProcObj.state]
                    if t1:32 == st.PROC_UNUSED then
                        goto .got_proc
                    end
                    pidx += 1
                end
                r0 = 0
                r1 = err.ERR_QUOTA
                goto .unlock_ret

            .got_proc:
                // 3. Create VmSpace (with RubySysPage mapped RO+NX at SYSPAGE_VA)
                a0 := jidx
                invoke core_vmspace_create_locked
                if r1 ~= err.OK then
                    r0 = 0
                    goto .unlock_ret
                end
                sidx := r0

                // 4. Load & map every EXE1 segment strictly W^X (zero-copy SEG_RX/SEG_RO from sealed VMO; REL0 + RO-seal SEG_RO_REL!)
                t0 = 0
                mem64[stack + frame.seg_i] = t0
                t1 = mem64[stack + frame.seg_cnt]
                while t0 <u t1 do
                    a0 = mem64[stack + frame.hdr_va]
                    a1 := t0
                    invoke sgex.segment
                    mem64[stack + frame.seg_ptr] = r0

                    // Zero-copy fast path for SEG_RX / SEG_RO when spawning from sealed image_vmo!
                    t0 = mem64[stack + frame.is_vmo]
                    if t0 ~= 0 then
                        t1 = mem8[r0 + gex_abi.ExeSegment.kind]
                        if t1 == gex_abi.SEG_RX then
                            a5 = mm.VM_PROT_READ | mm.VM_PROT_EXEC
                            goto .zc_map_seg
                        elseif t1 == gex_abi.SEG_RO then
                            a5 = mm.VM_PROT_READ
                        .zc_map_seg:
                            a2 = mem64[stack + frame.seg_ptr]
                            a1 = mem64[a2 + gex_abi.ExeSegment.vaddr_rva]
                            movi @t1, USER_PIC_BASE
                            a1 += t1
                            a3 = mem64[a2 + gex_abi.ExeSegment.file_off]
                            a4 = mem64[a2 + gex_abi.ExeSegment.mem_size]
                            a2 := gbuf
                            a0 := sidx
                            invoke core_vm_map_locked
                            if r1 ~= err.OK then
                                goto .rb_space
                            end
                            goto .next_seg
                        end
                    end

                    // Private segment VMO path (SEG_RO_REL, SEG_RW, or buffer-backed SEG_RX/SEG_RO)
                    a2 = mem64[stack + frame.seg_ptr]
                    a1 = mem64[a2 + gex_abi.ExeSegment.mem_size]
                    a0 := jidx
                    a2 = 0
                    invoke core_vmo_create_locked
                    if r1 ~= err.OK then
                        goto .rb_space
                    end
                    mem64[stack + frame.vmo_i] = r0

                    // Copy file_size bytes into private VmObj (remainder stays zeroed for .bss!)
                    a2 = mem64[stack + frame.seg_ptr]
                    a3:32 = mem32[a2 + gex_abi.ExeSegment.file_size]
                    if a3 ~= 0 then
                        t0 = mem64[stack + frame.is_vmo]
                        if t0 ~= 0 then
                            a0 = mem64[stack + frame.vmo_i]
                            a1 := gbuf
                            a2 = mem64[a2 + gex_abi.ExeSegment.file_off]
                            invoke core_vmo_copy_from_vmo_locked
                        else
                            a0 = mem64[stack + frame.vmo_i]
                            a1 = 0
                            t1 = mem64[a2 + gex_abi.ExeSegment.file_off]
                            a2 = gbuf
                            a2 += t1
                            invoke core_vmo_write_bytes_locked
                        end
                    end

                    // Apply REL0 relocations to SEG_RO_REL / SEG_RW BEFORE sealing SEG_RO_REL read-only!
                    a2 = mem64[stack + frame.seg_ptr]
                    t1 = mem8[a2 + gex_abi.ExeSegment.kind]
                    if t1 == gex_abi.SEG_RO_REL then
                        goto .do_rel0
                    elseif t1 == gex_abi.SEG_RW then
                    .do_rel0:
                        a1 = mem64[a2 + gex_abi.ExeSegment.vaddr_rva]
                        t0:32 = mem32[a2 + gex_abi.ExeSegment.file_size]
                        a2 = a1
                        a2 += t0
                        a0 = mem64[stack + frame.vmo_i]
                        a3 = mem64[stack + frame.load_bias]
                        a4 := gbuf
                        a5 = mem64[stack + frame.is_vmo]
                        invoke core_apply_rel0_seg_locked
                    end

                    // Seal SEG_RX (EXEC) / SEG_RO_REL (RO) and choose strict W^X protection
                    a2 = mem64[stack + frame.seg_ptr]
                    t1 = mem8[a2 + gex_abi.ExeSegment.kind]
                    if t1 == gex_abi.SEG_RX then
                        a0 = mem64[stack + frame.vmo_i]
                        a1 = mm.VMO_F_SEALED_EXEC
                        invoke core_vmo_seal_exec_locked
                        if r0 ~= err.OK then
                            r1 := r0
                            goto .rb_vmo_space
                        end
                        t0 = 1
                        mem64[stack + frame.need_tlb] = t0
                        a5 = mm.VM_PROT_READ | mm.VM_PROT_EXEC
                    elseif t1 == gex_abi.SEG_RO_REL then
                        a0 = mem64[stack + frame.vmo_i]
                        a1 = mm.VMO_F_SEALED_RO
                        invoke core_vmo_seal_exec_locked
                        if r0 ~= err.OK then
                            r1 := r0
                            goto .rb_vmo_space
                        end
                        t0 = 1
                        mem64[stack + frame.need_tlb] = t0
                        a5 = mm.VM_PROT_READ
                    elseif t1 == gex_abi.SEG_RW then
                        a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                    else
                        a5 = mm.VM_PROT_READ
                    end

                    a2 = mem64[stack + frame.seg_ptr]
                    a1 = mem64[a2 + gex_abi.ExeSegment.vaddr_rva]
                    movi @t1, USER_PIC_BASE
                    a1 += t1
                    a4 = mem64[a2 + gex_abi.ExeSegment.mem_size]
                    a0 := sidx
                    a2 = mem64[stack + frame.vmo_i]
                    a3 = 0
                    invoke core_vm_map_locked
                    if r1 ~= err.OK then
                        goto .rb_vmo_space
                    end
                    // Drop loader's transient VMO ref (VMA now holds the sole ref!)
                    t0 = mem64[stack + frame.vmo_i]
                    invoke vmo_slot
                    t1:32 = mem32[t0 + st.VmObjRec.ref_count]
                    if t1:32 ~= 0 then
                        t1:32 -= 1
                        mem32[t0 + st.VmObjRec.ref_count] = t1:32
                    end

                .next_seg:
                    t0 = mem64[stack + frame.seg_i]
                    t0 += 1
                    mem64[stack + frame.seg_i] = t0
                    t1 = mem64[stack + frame.seg_cnt]
                end

                // 5. Allocate & map VM_GUARD_BOTH user stack!
                a0 := jidx
                a1 = mem64[stack + frame.stk_sz]
                a2 = 0
                invoke core_vmo_create_locked
                if r1 ~= err.OK then
                    goto .rb_space
                end
                a2 := r0
                mem64[stack + frame.vmo_i] = r0
                movi @a1, USER_STACK_TOP
                a4 = mem64[stack + frame.stk_sz]
                a1 -= a4
                mem64[stack + frame.stk_va] = a1
                a0 := sidx
                a3 = 0
                movi @a5, mm.VM_PROT_READ | mm.VM_PROT_WRITE | (mm.VM_GUARD_BOTH << 32)
                invoke core_vm_map_locked
                if r1 ~= err.OK then
                    goto .rb_vmo_space
                end
                // Drop loader's transient stack VMO ref (stack VMA now holds the sole ref!)
                t0 = mem64[stack + frame.vmo_i]
                invoke vmo_slot
                t1:32 = mem32[t0 + st.VmObjRec.ref_count]
                if t1:32 ~= 0 then
                    t1:32 -= 1
                    mem32[t0 + st.VmObjRec.ref_count] = t1:32
                end

                // 6. Populate ProcObj + default self handles (slot 0=Proc, slot 1=VmSpace, slot 2=Job)
                t0 = pidx
                invoke proc_slot
                mem64[t0 + st.ProcObj.id] = pidx
                mem32[t0 + st.ProcObj.job_idx] = jidx:32
                mem32[t0 + st.ProcObj.vmspace_idx] = sidx:32
                a0 = mem64[stack + frame.sflags]
                a0 &= st.SPAWN_SUSPENDED
                if a0 ~= 0 then
                    a1 = st.PROC_SUSPENDED
                else
                    a1 = st.PROC_ALIVE
                end
                mem32[t0 + st.ProcObj.state] = a1:32
                a1 = 0
                mem32[t0 + st.ProcObj.live_threads] = a1:32
                mem32[t0 + st.ProcObj.fault_latched] = a1:32
                mem32[t0 + st.ProcObj.pad0] = a1:32     // exec_reaped = 0
                a1 = 2                                  // 1 alive ref + 1 self Slot 0 handle!
                mem32[t0 + st.ProcObj.ref_count] = a1:32

                // Zero diagnostic ProcObj.name (prevents stale slot reuse) and label PID 1 "overseer"
                a0 := t0
                a0 += st.ProcObj.name
                a1 = 40
                invoke smem.zero
                if pidx == 1 then
                    t0 = pidx
                    invoke proc_slot
                    a0 := t0
                    a0 += st.ProcObj.name
                    a1 = 0x6f                           // 'o'
                    mem8[a0 + 0] = a1
                    a1 = 0x76                           // 'v'
                    mem8[a0 + 1] = a1
                    a1 = 0x65                           // 'e'
                    mem8[a0 + 2] = a1
                    a1 = 0x72                           // 'r'
                    mem8[a0 + 3] = a1
                    a1 = 0x73                           // 's'
                    mem8[a0 + 4] = a1
                    a1 = 0x65                           // 'e'
                    mem8[a0 + 5] = a1
                    mem8[a0 + 6] = a1                   // 'e'
                    a1 = 0x72                           // 'r'
                    mem8[a0 + 7] = a1
                end

                // Account self-handle refs for Slot 1 (VmSpace +1) and ProcObj + Slot 2 (Job +2)!
                t0 = sidx
                invoke space_slot
                a1:32 = mem32[t0 + st.VmSpaceRec.ref_count]
                a1:32 += 1
                mem32[t0 + st.VmSpaceRec.ref_count] = a1:32

                t0 = jidx
                invoke job_slot
                a1:32 = mem32[t0 + st.JobObj.ref_count]
                a1:32 += 2
                mem32[t0 + st.JobObj.ref_count] = a1:32

                // Zero Proc handle table slots for this fresh process
                a0 = pidx
                a0 <<= HANDLE_SLOT_SHIFT
                a0 <<= 4
                addr @a1, handles_pool
                a0 += a1
                movi @a1, st.MAX_HANDLES_PER_PROC * st.HandleEntry.SIZE
                invoke smem.zero

                a0 := pidx
                a1 = 0
                a2 = typ.OBJ_PROC
                a3 := pidx
                movi @a4, typ.RIGHT_ALL
                invoke core_handle_alloc_at_locked

                a0 := pidx
                a1 = 1
                a2 = typ.OBJ_VMSPACE
                a3 := sidx
                movi @a4, typ.RIGHT_ALL
                invoke core_handle_alloc_at_locked

                // PID 1 (overseer) gets RIGHT_ALL on Slot 2 (Root Job); spawned children get least-privilege
                // CHILD_SELF_JOB_RIGHTS (no RIGHT_KILL, no RIGHT_CONTROL on shared parent Job!).
                a0 := pidx
                a1 = 2
                a2 = typ.OBJ_JOB
                a3 := jidx
                if pidx == 1 then
                    movi @a4, typ.RIGHT_ALL
                else
                    movi @a4, CHILD_SELF_JOB_RIGHTS
                end
                invoke core_handle_alloc_at_locked

                // 7. Create main user thread (initial SP = USER_STACK_TOP - 16, 16B aligned)
                a0 := pidx
                a1 = mem64[stack + frame.entry_va]
                movi @a2, USER_STACK_TOP
                a2 -= 16
                a3 = mem64[stack + frame.earg]
                a4 = 0
                a5 = mem64[stack + frame.sflags]
                a5 &= st.SPAWN_SUSPENDED
                if a5 == 0 then
                    a5 = 1
                else
                    a5 = 0
                end
                invoke core_thread_alloc_locked
                if r1 ~= err.OK then
                    // Roll back ProcObj (closes Slots 0..2, marks PROC_EXITED so reaper reclaims VmSpace + VMOs!)
                    mem64[stack + frame.vmo_i] = r1     // save err
                    t0 = pidx
                    invoke proc_slot
                    a0 = st.PROC_EXITED
                    mem32[t0 + st.ProcObj.state] = a0:32
                    a0 := pidx
                    a1 = 1
                    invoke core_proc_close_all_handles_locked
                    t0 = 1
                    mem64[stack + frame.need_reap] = t0
                    r0 = 0
                    r1 = mem64[stack + frame.vmo_i]
                    goto .unlock_ret
                end
                t0 = pidx
                invoke proc_slot
                mem32[t0 + st.ProcObj.main_tid] = r0:32

                r0 := pidx
                r1 = err.OK
                goto .unlock_ret

            .rb_vmo_space:
                // Drop transient unmapped VMO ref before dropping VmSpace ref!
                t0 = mem64[stack + frame.vmo_i]
                invoke vmo_slot
                t1:32 = mem32[t0 + st.VmObjRec.ref_count]
                if t1:32 ~= 0 then
                    t1:32 -= 1
                    mem32[t0 + st.VmObjRec.ref_count] = t1:32
                end
            .rb_space:
                t0 = sidx
                invoke space_slot
                t1:32 = mem32[t0 + st.VmSpaceRec.ref_count]
                if t1:32 ~= 0 then
                    t1:32 -= 1
                    mem32[t0 + st.VmSpaceRec.ref_count] = t1:32
                end
                t0 = 1
                mem64[stack + frame.need_reap] = t0
                r0 = 0

            .unlock_ret:
                // Save return tuple across unlock, optional global TLB shootdown, and rollback reap!
                pidx := r0
                sidx := r1
                a0 := saved
                invoke core_lock_release

                t0 = mem64[stack + frame.need_tlb]
                if t0 ~= 0 then
                    invoke core_tlb_shootdown_all
                end
                t0 = mem64[stack + frame.need_reap]
                if t0 ~= 0 then
                    invoke core_reap_step
                end
                r0 := pidx
                r1 := sidx
            end
            ret
        end

    // ---- core_grant_pid1_boot_handles(arg0=child_gex_va, arg1=child_gex_len, arg2=initrd_va, arg3=initrd_len, cpu) -> ret0=OK or err ----
    // Pre-wires PID 1 (overseer) Slot 3 = sealed child GEX, Slot 4 = Console Stream, Slot 5 = RO initrd VmObj!
    align 4
    contract core_grant_pid1_boot_handles
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 448
        stack_net 0
    end
    core_grant_pid1_boot_handles:
        do
            let in_va @ abi.arg0, in_len @ abi.arg1, in_iva @ abi.arg2, in_ilen @ abi.arg3
            let gva @ abi.s0, glen @ abi.s1, saved @ abi.s2, res @ abi.s3, vidx @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(iva: u64, ilen: u64, pass: u64), align 16
                gva = in_va
                glen = in_len
                mem64[stack + frame.iva] = in_iva
                mem64[stack + frame.ilen] = in_ilen
                res = err.OK

                invoke core_lock_take
                saved := r0

                // Slot 4: Full-Duplex Console ByteStream handle (OBJ_BYTE_STREAM, CONSOLE_STREAM_IDX)
                a0 = 1
                a1 = 4
                a2 = typ.OBJ_BYTE_STREAM
                a3 = CONSOLE_STREAM_IDX
                movi @a4, typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_WAIT | typ.RIGHT_DUP | typ.RIGHT_TRANSFER | typ.RIGHT_INSPECT
                invoke core_handle_alloc_at_locked

                // Pass 0 -> Slot 3 (sealed exec child GEX); Pass 1 -> Slot 5 (VMO_KIND_FILE_RO GRD1 initrd)
                t0 = 0
                mem64[stack + frame.pass] = t0
                while t0 <u 2 do
                    if t0 == 1 then
                        gva = mem64[stack + frame.iva]
                        glen = mem64[stack + frame.ilen]
                    end
                    if gva ~= 0 then
                        if glen ~= 0 then
                            a1 = glen
                            t0 = typ.PAGE_OFFSET_MASK
                            a1 += t0
                            movi @t0, typ.PAGE_MASK
                            a1 &= t0
                            a0 = 0                      // charge to Root Job
                            a2 = 0
                            invoke core_vmo_create_locked
                            if r1 ~= err.OK then
                                t0 = mem64[stack + frame.pass]
                                if t0 == 0 then
                                    res := r1
                                    goto .rel
                                end
                            else
                                vidx := r0
                                a0 := vidx
                                a1 = 0
                                a2 := gva
                                a3 := glen
                                invoke core_vmo_write_bytes_locked
                                t0 = mem64[stack + frame.pass]
                                if t0 == 0 then
                                    a0 := vidx
                                    a1 = mm.VMO_F_SEALED_EXEC
                                    invoke core_vmo_seal_exec_locked
                                    if r0 ~= err.OK then
                                        res := r0
                                        goto .rel
                                    end
                                    a1 = 3
                                    movi @a4, typ.RIGHT_READ | typ.RIGHT_EXEC | typ.RIGHT_MAP | typ.RIGHT_DUP | typ.RIGHT_TRANSFER | typ.RIGHT_INSPECT
                                else
                                    t0 = vidx
                                    invoke vmo_slot
                                    a0 = mm.VMO_KIND_FILE_RO
                                    mem16[t0 + st.VmObjRec.kind] = a0
                                    a1 = 5
                                    movi @a4, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT | typ.RIGHT_DUP | typ.RIGHT_TRANSFER
                                end
                                a0 = 1
                                a2 = typ.OBJ_VMOBJ
                                a3 := vidx
                                invoke core_handle_alloc_at_locked
                            end
                        end
                    end
                    t0 = mem64[stack + frame.pass]
                    t0 += 1
                    mem64[stack + frame.pass] = t0
                end

            .rel:
                a0 := saved
                invoke core_lock_release
                invoke core_tlb_shootdown_all
                r0 := res
            end
            ret
        end

    // ---- Syscall Service Entrypoints (called from L5 src/l5_sys/syscall.asm) ----

    // core_sys_handle_close(arg0=handle, cpu) -> (ret0=0, ret1=err)
    align 4
    contract core_sys_handle_close
        inputs    abi.arg0, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 512
        stack_net 0
    end
    core_sys_handle_close:
        do
            let in_h @ abi.arg0
            let h @ abi.s0, pidx @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, locals(saved: u64), align 16
                h = in_h
                a1 = 0
                a2 = 0
                addr_stack @a3, frame.saved
                invoke core_lock_resolve_cur
                if r1 ~= err.OK then
                    goto .done
                end
                pidx := t0
                a1 = h
                a1 &= 0xffff
                a0 := pidx
                invoke handle_slot_ptr
                a0 := r0                                // *HandleEntry
                a3 = mem16[a0 + st.HandleEntry.obj_kind]
                a1 = mem16[a0 + st.HandleEntry.obj_idx]
                invoke handle_invalidate_entry
                a0 := a3
                a2 = 0                                  // normal close
                invoke core_obj_ref_dec_locked
                a0 = mem64[stack + frame.saved]
                invoke core_lock_release
                // Flag deferred reaper & wake tickless BSP once (0 -> 1 edge) so closed objects reclaim promptly!
                addr @a0, core_reap_needed
                a1 = 1
                invoke atom.exchange_u64
                if r0 == 0 then
                    a0 = CORE_RESCHED_VEC
                    invoke timer.timer_send_ipi_all_others
                end
                r0 = 0
                r1 = err.OK
            .done:
            end
            ret
        end

    // core_sys_handle_dup(arg0=handle, arg1=rights_mask, cpu) -> (ret0=new_handle, ret1=err)
    align 4
    contract core_sys_handle_dup
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 480
        stack_net 0
    end
    core_sys_handle_dup:
        do
            let in_h @ abi.arg0, in_rm @ abi.arg1
            let h @ abi.s0, rmask @ abi.s1, pidx @ abi.s2, out_h @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(saved: u64), align 16
                h = in_h
                rmask = in_rm
                out_h = 0
                a1 = 0
                a2 = typ.RIGHT_DUP
                addr_stack @a3, frame.saved
                invoke core_lock_resolve_cur
                if r1 ~= err.OK then
                    goto .done
                end
                pidx := t0
                a1 = h
                a1 &= 0xffff
                a0 := pidx
                invoke handle_slot_ptr
                // Reject rights escalation (rmask must be subset of old rights -> ERR_INVAL per M5 error matrix!)
                t0:32 = mem32[r0 + st.HandleEntry.rights]
                t1 = rmask
                t1 &= t0
                if t1 ~= rmask then
                    r1 = err.ERR_INVAL
                    goto .rel
                end
                a1 = mem16[r0 + st.HandleEntry.obj_kind]
                a2 = mem16[r0 + st.HandleEntry.obj_idx]
                a0 := pidx
                a3 := rmask
                invoke core_handle_alloc_locked
                out_h := r0
                if r1 == err.OK then
                    a1 = h
                    a1 &= 0xffff
                    a0 := pidx
                    invoke handle_slot_ptr
                    a2 := r0
                    a0 = mem16[a2 + st.HandleEntry.obj_kind]
                    a1 = mem16[a2 + st.HandleEntry.obj_idx]
                    invoke core_obj_ref_inc_locked
                    r1 = err.OK
                end
            .rel:
                h := r1
                a0 = mem64[stack + frame.saved]
                invoke core_lock_release
                r0 := out_h
                r1 := h
            .done:
            end
            ret
        end

    // core_sys_handle_inspect(arg0=handle, cpu) -> (ret0=kind|(rights<<16), ret1=err)
    align 4
    contract core_sys_handle_inspect
        inputs    abi.arg0, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 192
        stack_net 0
    end
    core_sys_handle_inspect:
        do
            let in_h @ abi.arg0
            let h @ abi.s0, out_v @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, locals(saved: u64), align 16
                h = in_h
                a1 = 0
                a2 = typ.RIGHT_INSPECT
                addr_stack @a3, frame.saved
                invoke core_lock_resolve_cur
                if r1 ~= err.OK then
                    goto .done
                end
                a0 := t0
                a1 = h
                a1 &= 0xffff
                invoke handle_slot_ptr
                t0 = mem16[r0 + st.HandleEntry.obj_kind]
                t1:32 = mem32[r0 + st.HandleEntry.rights]
                t1 <<= 16
                out_v = t0
                out_v |= t1
                a0 = mem64[stack + frame.saved]
                invoke core_lock_release
                r0 := out_v
                r1 = err.OK
            .done:
            end
            ret
        end

    // core_sys_job_create(arg0=parent_job_handle, cpu) -> (ret0=new_job_handle, ret1=err)
    align 4
    contract core_sys_job_create
        inputs    abi.arg0, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 544
        stack_net 0
    end
    core_sys_job_create:
        do
            let in_ph @ abi.arg0
            let ph @ abi.s0, pidx @ abi.s1, saved @ abi.s2, out_h @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(saved: u64), align 16
                ph = in_ph
                out_h = 0
                invoke core_drain_dev_teardowns
                a0 := ph
                a1 = typ.OBJ_JOB
                movi @a2, typ.RIGHT_SPAWN | typ.RIGHT_CONTROL
                addr_stack @a3, frame.saved
                invoke core_lock_resolve_any_cur
                if r1 ~= err.OK then
                    goto .done
                end
                pidx := t0
                a1 := r0                                // parent_job_idx

                // Reject creating a child Job under an already-killed parent Job (in_use != 1)!
                t0 := a1
                invoke job_slot
                t1:32 = mem32[t0 + st.JobObj.in_use]
                if t1:32 ~= 1 then
                    res = err.ERR_CANCELED
                    goto .rel
                end

                // Find free JobObj slot
                a2 = 1
                while a2 <u st.MAX_JOBS do
                    t0 = a2
                    invoke job_slot
                    t1:32 = mem32[t0 + st.JobObj.in_use]
                    if t1:32 == 0 then
                        goto .got_j
                    end
                    a2 += 1
                end
                res = err.ERR_QUOTA
                goto .rel

            .got_j:
                // Copy limits from parent job and initialize vruntime to parent's vruntime (no burst credit)
                a0 := t0                                // child ptr
                t0 := a1
                invoke job_slot
                a3 := t0                                // parent ptr
                t0 := a0                                // child ptr
                saved := a1                             // save parent_job_idx across handle_alloc rollback
                ph := a2                                // save child_job_idx across handle_alloc rollback

                addr @t1, core_next_id
                r0 = mem64[t1]
                r0 += 1
                mem64[t1] = r0
                mem64[t0 + st.JobObj.id] = r0
                mem32[t0 + st.JobObj.parent_idx] = a1:32
                t1 = 1
                mem32[t0 + st.JobObj.in_use] = t1:32
                t1 = mem64[a3 + st.JobObj.mem_limit]
                mem64[t0 + st.JobObj.mem_limit] = t1
                t1 = 0
                mem64[t0 + st.JobObj.mem_committed] = t1
                mem64[t0 + st.JobObj.cpu_ns_total] = t1
                t1:32 = mem32[a3 + st.JobObj.cpu_weight]
                mem32[t0 + st.JobObj.cpu_weight] = t1:32
                t1 = mem64[a3 + st.JobObj.cpu_mask]
                mem64[t0 + st.JobObj.cpu_mask] = t1
                t1 = mem64[a3 + st.JobObj.vruntime]
                mem64[t0 + st.JobObj.vruntime] = t1
                t1 = 1
                mem32[t0 + st.JobObj.ref_count] = t1:32

                // Child Job holds +1 reference on parent Job until child Job is reaped!
                t1:32 = mem32[a3 + st.JobObj.ref_count]
                t1:32 += 1
                mem32[a3 + st.JobObj.ref_count] = t1:32

                a0 := pidx
                a1 = typ.OBJ_JOB
                // a2 = new job_idx
                movi @a3, typ.RIGHT_ALL
                invoke core_handle_alloc_locked
                out_h := r0
                res := r1
                if res ~= err.OK then
                    // Roll back newly created JobObj + parent Job ref_count on handle table exhaustion!
                    a0 := saved
                    invoke job_ref_dec_locked
                    t0 := ph
                    invoke job_slot
                    t1 = 0
                    mem32[t0 + st.JobObj.in_use] = t1:32
                    mem64[t0 + st.JobObj.id] = t1
                    mem32[t0 + st.JobObj.ref_count] = t1:32
                    mem32[t0 + st.JobObj.parent_idx] = t1:32
                end

            .rel:
                a0 = mem64[stack + frame.saved]
                invoke core_lock_release
                r0 := out_h
                r1 := res
            .done:
            end
            ret
        end

    // core_sys_job_set_quota(arg0=job_handle, arg1=quota_desc_user_va, cpu) -> (ret0=0, ret1=err)
    align 4
    contract core_sys_job_set_quota
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
    core_sys_job_set_quota:
        do
            let in_jh @ abi.arg0, in_uva @ abi.arg1
            let jh @ abi.s0, res @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, locals(saved: u64, qbuf: u8[st.JobQuotaDesc.SIZE]), align 16
                jh = in_jh

                // Copy JobQuotaDesc from user safely
                addr_stack @a0, frame.qbuf
                a1 := in_uva
                a2 = st.JobQuotaDesc.SIZE
                invoke uacc.copy_from_user
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end

                a0 := jh
                a1 = typ.OBJ_JOB
                a2 = typ.RIGHT_CONTROL
                addr_stack @a3, frame.saved
                invoke core_lock_resolve_cur
                if r1 ~= err.OK then
                    goto .done
                end

                t0 = r0
                invoke job_slot
                a3 := t0                                // target *JobObj

                // Atomic validate-before-mutate: monotonic tightening against parent Job for mem_limit, cpu_weight & cpu_mask!
                addr_stack @a0, frame.qbuf
                a1 = mem64[a0 + st.JobQuotaDesc.flags]
                if a1 ~= 0 then
                    res = err.ERR_INVAL
                    goto .rel
                end

                // Look up parent Job pointer (0 if Root Job)
                a2:32 = mem32[a3 + st.JobObj.parent_idx]
                if a2 <u st.MAX_JOBS then
                    t0 := a2
                    invoke job_slot
                    a2 := t0                            // parent *JobObj
                else
                    a2 = 0
                end

                a1 = mem64[a0 + st.JobQuotaDesc.mem_limit]
                if a1 ~= 0 then
                    if a2 ~= 0 then
                        t1 = mem64[a2 + st.JobObj.mem_limit]
                        if a1 >u t1 then
                            res = err.ERR_ACCESS
                            goto .rel
                        end
                    end
                end

                a1:32 = mem32[a0 + st.JobQuotaDesc.cpu_weight]
                if a1:32 ~= 0 then
                    movi @t1, 10000
                    if a1:32 >u t1:32 then
                        res = err.ERR_INVAL
                        goto .rel
                    end
                    if a2 ~= 0 then
                        t1:32 = mem32[a2 + st.JobObj.cpu_weight]
                        if t1:32 ~= 0 then
                            if a1:32 >u t1:32 then
                                res = err.ERR_ACCESS
                                goto .rel
                            end
                        end
                    end
                end

                a1 = mem64[a0 + st.JobQuotaDesc.cpu_mask]
                if a1 ~= 0 then
                    if a2 ~= 0 then
                        t1 = mem64[a2 + st.JobObj.cpu_mask]
                        t1 = ~t1
                        t1 &= a1
                        if t1 ~= 0 then
                            res = err.ERR_ACCESS
                            goto .rel
                        end
                    end
                end

                // All checks passed -> commit updates atomically!
                a1 = mem64[a0 + st.JobQuotaDesc.mem_limit]
                if a1 ~= 0 then
                    mem64[a3 + st.JobObj.mem_limit] = a1
                end
                a1:32 = mem32[a0 + st.JobQuotaDesc.cpu_weight]
                if a1:32 ~= 0 then
                    mem32[a3 + st.JobObj.cpu_weight] = a1:32
                end
                a1 = mem64[a0 + st.JobQuotaDesc.cpu_mask]
                if a1 ~= 0 then
                    mem64[a3 + st.JobObj.cpu_mask] = a1
                end
                res = err.OK
            .rel:
                a0 = mem64[stack + frame.saved]
                invoke core_lock_release
                r0 = 0
                r1 := res
            .done:
            end
            ret
        end

    // core_sys_job_kill(arg0=job_handle, cpu) -> (ret0=0, ret1=err)
    align 4
if_arch aarch64
    contract core_sys_job_kill
        inputs    abi.arg0, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
        stack_max 640
        stack_net 0
    end
elseif_arch x86
    contract core_sys_job_kill
        inputs    abi.arg0, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 640
        stack_net 0
    end
end
    core_sys_job_kill:
        do
            let in_jh @ abi.arg0
            let jidx @ abi.s0, res @ abi.s1, cur_p @ abi.s2, self_k @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(saved: u64, s_irq: u64), align 16
                self_k = 0
                a1 = typ.OBJ_JOB
                movi @a2, typ.RIGHT_KILL | typ.RIGHT_CONTROL
                addr_stack @a3, frame.saved
                invoke core_lock_resolve_any_cur
                if r1 ~= err.OK then
                    goto .done
                end
                cur_p := t0
                jidx := r0

                // Mark target Job & recursive subtree as killed (in_use=2, fixed-point over MAX_JOBS, zero 64-bit cap!)
                t0 = jidx
                invoke job_slot
                t1 = 2
                mem32[t0 + st.JobObj.in_use] = t1:32

                a4 = 1
                while a4 ~= 0 do
                    a4 = 0
                    a0 = 1
                    while a0 <u st.MAX_JOBS do
                        t0 = a0
                        invoke job_slot
                        t1:32 = mem32[t0 + st.JobObj.in_use]
                        if t1:32 == 1 then
                            a1:32 = mem32[t0 + st.JobObj.parent_idx]
                            if a1:32 <u st.MAX_JOBS then
                                a2 := t0
                                t0 := a1
                                invoke job_slot
                                t1:32 = mem32[t0 + st.JobObj.in_use]
                                if t1:32 == 2 then
                                    t1 = 2
                                    mem32[a2 + st.JobObj.in_use] = t1:32
                                    a4 = 1
                                end
                            end
                        end
                        a0 += 1
                    end
                end

                // Kill ALL PROC_ALIVE and PROC_SUSPENDED procs belonging to any killed Job (in_use==2),
                // latch FAULT_KILLED, close handles abruptly, and queue L4 device teardown!
                a0 = 1
                while a0 <u st.MAX_PROCS do
                    t0 = a0
                    invoke proc_slot
                    t1:32 = mem32[t0 + st.ProcObj.state]
                    match t1
                    when st.PROC_ALIVE, st.PROC_SUSPENDED then
                        a1:32 = mem32[t0 + st.ProcObj.job_idx]
                        if a1:32 <u st.MAX_JOBS then
                            a2 := t0
                            t0 := a1
                            invoke job_slot
                            t1:32 = mem32[t0 + st.JobObj.in_use]
                            if t1:32 == 2 then
                                res := a0               // preserve proc_idx across smem.zero/close/notify
                                t1:32 = mem32[a2 + st.ProcObj.fault_latched]
                                if t1:32 == 0 then
                                    t1 = 1
                                    mem32[a2 + st.ProcObj.fault_latched] = t1:32
                                    a0 = a2
                                    a0 += st.ProcObj.fault_rec
                                    a1 = 64
                                    invoke smem.zero
                                    t1 = tt.FAULT_KILLED
                                    mem32[r0 + tt.FaultRecord.reason] = t1:32
                                    t0 := res
                                    invoke proc_slot
                                    a2 := t0
                                end
                                t1 = st.PROC_FAULTED
                                mem32[a2 + st.ProcObj.state] = t1:32
                                if res == cur_p then
                                    self_k = 1
                                end
                                addr @t0, dev_teardown_pending
                                t1 = 1
                                mem8[t0 + res] = t1
                                addr @t0, dev_teardown_any
                                mem64[t0] = t1
                                addr @t0, core_reap_needed
                                mem64[t0] = t1
                                a0 := res
                                a1 = 1
                                invoke core_proc_close_all_handles_locked
                                a0 = typ.OBJ_PROC
                                a1 := res
                                a2 = ipc.SIG_PROC_TERMINATED
                                invoke core_ipc_notify_locked
                                a0 := res
                            end
                        end
                    end
                    a0 += 1
                end

                // Mark all threads belonging to any killed Job THREAD_DEAD under sched_lock(7)!
                addr @a0, sched_lock
                a1 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_take
                mem64[stack + frame.s_irq] = r0

                a0 = 0
                while a0 <u st.MAX_THREADS do
                    t0 = a0
                    invoke thread_slot
                    t1:32 = mem32[t0 + st.ThreadObj.in_use]
                    if t1:32 ~= 0 then
                        a1:32 = mem32[t0 + st.ThreadObj.job_idx]
                        if a1:32 <u st.MAX_JOBS then
                            a2 := t0
                            t0 := a1
                            invoke job_slot
                            t1:32 = mem32[t0 + st.JobObj.in_use]
                            if t1:32 == 2 then
                                t1 = st.THREAD_DEAD
                                mem32[a2 + st.ThreadObj.state] = t1:32
                            end
                        end
                    end
                    a0 += 1
                end

                addr @a0, sched_lock
                a1 = mem64[stack + frame.s_irq]
                a2 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_release
                res = err.OK
            .rel:
                a0 = mem64[stack + frame.saved]
                invoke core_lock_release
                // Send PROC_HALT IPI BEFORE device teardown so killed user threads stop immediately!
                a0 = CORE_PROCHALT_VEC
                invoke timer.timer_send_ipi_all_others
                if res == err.OK then
                    invoke core_drain_dev_teardowns
                end
                if self_k ~= 0 then
                    invoke core_sched_resched
                end
                r0 = 0
                r1 := res
            .done:
            end
            ret
        end

    // core_sys_vmo_create(arg0=job_handle, arg1=size_bytes, arg2=flags, cpu) -> (ret0=vmo_handle, ret1=err)
    align 4
    contract core_sys_vmo_create
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 352
        stack_net 0
    end
    core_sys_vmo_create:
        do
            let in_jh @ abi.arg0, in_sz @ abi.arg1, in_flg @ abi.arg2
            let sz @ abi.s0, pidx @ abi.s1, out_h @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            if in_flg ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(saved: u64), align 16
                sz = in_sz
                out_h = 0
                a1 = typ.OBJ_JOB
                a2 = 0
                addr_stack @a3, frame.saved
                invoke core_lock_resolve_cur
                if r1 ~= err.OK then
                    goto .done
                end
                pidx := t0

                a0 := r0
                a1 := sz
                a2 = 0                                  // NEVER use kernel recovery reserve!
                invoke core_vmo_create_locked
                if r1 ~= err.OK then
                    goto .rel
                end
                sz := r0                                // save vidx for rollback on handle_alloc failure!

                a2 := r0
                a0 := pidx
                a1 = typ.OBJ_VMOBJ
                movi @a3, typ.RIGHT_ALL
                invoke core_handle_alloc_locked
                out_h := r0
                if r1 ~= err.OK then
                    pidx := r1                          // preserve err across destroy
                    a0 := sz
                    invoke core_vmo_destroy_fresh_locked
                    r1 := pidx
                end
            .rel:
                sz := r1
                a0 = mem64[stack + frame.saved]
                invoke core_lock_release
                r0 := out_h
                r1 := sz
            .done:
            end
            ret
        end

    // core_sys_vmo_seal_exec(arg0=vmo_handle, arg1=flags, cpu) -> (ret0=0, ret1=err)
    // flags=0 -> VMO_F_SEALED_EXEC (immutable + exec); flags=VMO_SEAL_FLAG_READ_ONLY -> VMO_F_SEALED_RO (immutable, NX).
    align 4
    contract core_sys_vmo_seal_exec
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 384
        stack_net 0
    end
    core_sys_vmo_seal_exec:
        do
            let in_flg @ abi.arg1
            let res @ abi.s0, sbit @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1

            if in_flg ~= 0 then
                if in_flg ~= mm.VMO_SEAL_FLAG_READ_ONLY then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    ret
                end
            end

            frame save abi.lr, abi.s0, abi.s1, locals(saved: u64), align 16
                if in_flg == 0 then
                    sbit = mm.VMO_F_SEALED_EXEC
                else
                    sbit = mm.VMO_F_SEALED_RO
                end
                a1 = typ.OBJ_VMOBJ
                a2 = typ.RIGHT_WRITE
                addr_stack @a3, frame.saved
                invoke core_lock_resolve_cur
                if r1 ~= err.OK then
                    goto .done
                end
                a0 := r0
                a1 := sbit
                invoke core_vmo_seal_exec_locked
                res := r0
                a0 = mem64[stack + frame.saved]
                invoke core_lock_release
                if res == err.OK then
                    invoke core_tlb_shootdown_all
                end
                r0 = 0
                r1 := res
            .done:
            end
            ret
        end

    // core_sys_vm_reserve(arg0=space_h, arg1=hint_va, arg2=len, arg3=flags, cpu) -> (ret0=va, ret1=err)
    align 4
    contract core_sys_vm_reserve
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 576
        stack_net 0
    end
    core_sys_vm_reserve:
        do
            let in_sh @ abi.arg0, in_hint @ abi.arg1, in_len @ abi.arg2, in_flg @ abi.arg3
            let hint @ abi.s0, ulen @ abi.s1, flg @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            // Reject unknown flag bits, zero length, or hint+len wraparound upfront!
            t0 = in_flg
            t0 &= ~VM_FLAGS_KNOWN
            if t0 ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if in_len == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if in_hint ~= 0 then
                t0 = in_hint
                t0 += in_len
                if t0 <u in_hint then
                    r0 = 0
                    r1 = err.ERR_RANGE
                    ret
                end
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(saved: u64), align 16
                hint = in_hint
                ulen = in_len
                flg = in_flg
                a1 = typ.OBJ_VMSPACE
                a2 = typ.RIGHT_MAP
                addr_stack @a3, frame.saved
                invoke core_lock_resolve_cur
                if r1 ~= err.OK then
                    goto .done
                end

                a0 := r0
                a1 := hint
                movi @a2, 0xffffffff                    // reserve-only VMA
                a3 = 0
                a4 := ulen
                a5 = flg
                a5 <<= 32
                invoke core_vm_map_locked
                hint := r0
                ulen := r1
                a0 = mem64[stack + frame.saved]
                invoke core_lock_release
                r0 := hint
                r1 := ulen
            .done:
            end
            ret
        end

    // core_sys_vm_commit(arg0=space_h, arg1=va, arg2=len, arg3=prot, cpu) -> (ret0=0, ret1=err)
    // Commits zero-overcommit anonymous pages into an existing reserve-only VMA at [va, va+len).
    align 4
    contract core_sys_vm_commit
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 480
        stack_net 0
    end
    core_sys_vm_commit:
        do
            let in_sh @ abi.arg0, in_va @ abi.arg1, in_len @ abi.arg2, in_prot @ abi.arg3
            let sidx @ abi.s0, uva @ abi.s1, ulen @ abi.s2, prot @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(sh_s: u64, vma_p: u64, vmo_i: u64, root_pa: u64, res_s: u64, pidx_s: u64), align 16
                mem64[stack + frame.sh_s] = in_sh
                uva = in_va
                ulen = in_len
                prot = in_prot
                t0 = err.ERR_NOT_FOUND
                mem64[stack + frame.res_s] = t0

                // Validate prot (nonzero, no unknown bits, NO VM_PROT_EXEC on fresh unsealed anon memory!) & alignment/wrap
                if prot == 0 then
                    goto .err_inval
                end
                t0 = prot
                t0 &= ~(mm.VM_PROT_READ | mm.VM_PROT_WRITE | mm.VM_PROT_EXEC)
                if t0 ~= 0 then
                    goto .err_inval
                end
                t0 = prot
                t0 &= mm.VM_PROT_EXEC
                if t0 ~= 0 then
                    r0 = 0
                    r1 = err.ERR_ACCESS
                    goto .done
                end
                if ulen == 0 then
                    goto .err_inval
                end
                t0 = uva
                t0 |= ulen
                t0 &= typ.PAGE_OFFSET_MASK
                if t0 ~= 0 then
                .err_inval:
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end
                t0 = uva
                t0 += ulen
                if t0 <u uva then
                    r0 = 0
                    r1 = err.ERR_RANGE
                    goto .done
                end

                a0 = mem64[stack + frame.sh_s]
                a1 = typ.OBJ_VMSPACE
                a2 = typ.RIGHT_MAP
                addr_stack @a3, frame.pidx_s
                invoke core_lock_resolve_cur
                if r1 ~= err.OK then
                    goto .done
                end
                saved = mem64[stack + frame.pidx_s]
                sidx := r0

                t0 = sidx
                invoke space_slot
                a0 = mem64[t0 + st.VmSpaceRec.root_pa]
                mem64[stack + frame.root_pa] = a0
                a0 := sidx
                a1 = 0
                invoke vma_ptr
                a2 := r0
                t0 = sidx
                invoke space_slot
                a1:32 = mem32[t0 + st.VmSpaceRec.vma_count]
                t0 := a2
                a3 = 0
                while a3 <u a1 do
                    t1 = mem64[t0 + st.VmaNode.usable_start]
                    if t1 == uva then
                        t1 = mem64[t0 + st.VmaNode.usable_end]
                        t1 -= uva
                        if t1 == ulen then
                            a0:32 = mem32[t0 + st.VmaNode.vmo_idx]
                            movi @t1, 0xffffffff
                            if a0:32 == t1:32 then
                                mem64[stack + frame.vma_p] = t0
                                goto .do_commit
                            end
                        end
                    end
                    t0 += st.VmaNode.SIZE
                    a3 += 1
                end
                goto .rel

            .do_commit:
                t0 = sidx
                invoke space_slot
                a0:32 = mem32[t0 + st.VmSpaceRec.owner_job_idx]
                a1 := ulen
                a2 = 0
                invoke core_vmo_create_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.res_s] = r1
                    goto .rel
                end
                mem64[stack + frame.vmo_i] = r0

                a2 := r0
                a0 = mem64[stack + frame.root_pa]
                a1 := uva
                a3 = 0
                a4 := ulen
                a5 := prot
                invoke core_vm_map_vmo_pages_locked
                if r0 ~= err.OK then
                    mem64[stack + frame.res_s] = r0
                    a0 = mem64[stack + frame.vmo_i]
                    invoke core_vmo_destroy_fresh_locked
                    goto .rel
                end

                // Update VmObjRec.map_count, write_maps (if writable), VmaNode, and VmSpaceRec.map_gen!
                t0 = mem64[stack + frame.vmo_i]
                invoke vmo_slot
                a0:32 = mem32[t0 + st.VmObjRec.map_count]
                a0:32 += 1
                mem32[t0 + st.VmObjRec.map_count] = a0:32
                a0 = prot
                a0 &= mm.VM_PROT_WRITE
                if a0 ~= 0 then
                    a0:32 = mem32[t0 + st.VmObjRec.write_maps]
                    a0:32 += 1
                    mem32[t0 + st.VmObjRec.write_maps] = a0:32
                end

                t0 = sidx
                invoke space_slot
                a0 = mem64[t0 + st.VmSpaceRec.map_gen]
                a0 += 1
                mem64[t0 + st.VmSpaceRec.map_gen] = a0

                t0 = mem64[stack + frame.vma_p]
                a0 = mem64[stack + frame.vmo_i]
                mem32[t0 + st.VmaNode.vmo_idx] = a0:32
                mem32[t0 + st.VmaNode.prot] = prot:32
                t0 = err.OK
                mem64[stack + frame.res_s] = t0
            .rel:
                a0 := saved
                invoke core_lock_release
                r0 = 0
                r1 = mem64[stack + frame.res_s]
            .done:
            end
            ret
        end

    // core_sys_vm_map(arg0=space_h, arg1=hint_va, arg2=vmo_h, arg3=vmo_off, arg4=len, arg5=prot|(flags<<32), cpu) -> (ret0=va, ret1=err)
    align 4
    contract core_sys_vm_map
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 624
        stack_net 0
    end
    core_sys_vm_map:
        do
            let in_sh @ abi.arg0, in_hint @ abi.arg1, in_vh @ abi.arg2, in_off @ abi.arg3, in_len @ abi.arg4, in_pf @ abi.arg5
            let pidx @ abi.s0, sidx @ abi.s1, vidx @ abi.s2, saved @ abi.s3, out_va @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(sh_s: u64, hint_s: u64, vh_s: u64, off_s: u64, len_s: u64, pf_s: u64), align 16
                mem64[stack + frame.sh_s] = in_sh
                mem64[stack + frame.hint_s] = in_hint
                mem64[stack + frame.vh_s] = in_vh
                mem64[stack + frame.off_s] = in_off
                mem64[stack + frame.len_s] = in_len
                mem64[stack + frame.pf_s] = in_pf
                out_va = 0

                invoke core_cur_proc_idx
                pidx := r0

                invoke core_lock_take
                saved := r0

                a0 := pidx
                a1 = mem64[stack + frame.sh_s]
                a2 = typ.OBJ_VMSPACE
                a3 = typ.RIGHT_MAP
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    goto .rel
                end
                sidx := r0

                a0 := pidx
                a1 = mem64[stack + frame.vh_s]
                a2 = typ.OBJ_VMOBJ
                a3 = typ.RIGHT_MAP
                a4 = mem64[stack + frame.pf_s]
                a5 = a4
                a5 &= mm.VM_PROT_READ
                if a5 ~= 0 then
                    a3 |= typ.RIGHT_READ
                end
                a5 = a4
                a5 &= mm.VM_PROT_WRITE
                if a5 ~= 0 then
                    a3 |= typ.RIGHT_WRITE
                end
                a5 = a4
                a5 &= mm.VM_PROT_EXEC
                if a5 ~= 0 then
                    a3 |= typ.RIGHT_EXEC
                end
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    goto .rel
                end
                vidx := r0
                // Enforce VMO_KIND_FILE_RO immutability (never writable!)
                a4 = mem64[stack + frame.pf_s]
                a4 &= mm.VM_PROT_WRITE
                if a4 ~= 0 then
                    t0 = vidx
                    invoke vmo_slot
                    a5 = mem16[t0 + st.VmObjRec.kind]
                    if a5 == mm.VMO_KIND_FILE_RO then
                        r1 = err.ERR_ACCESS
                        goto .rel
                    end
                end

                a0 := sidx
                a1 = mem64[stack + frame.hint_s]
                a2 := vidx
                a3 = mem64[stack + frame.off_s]
                a4 = mem64[stack + frame.len_s]
                a5 = mem64[stack + frame.pf_s]
                invoke core_vm_map_locked
                out_va := r0
            .rel:
                sidx := r1
                a0 := saved
                invoke core_lock_release
                r0 := out_va
                r1 := sidx
            end
            ret
        end

    // core_sys_vm_unmap(arg0=space_h, arg1=va, arg2=len, cpu) -> (ret0=0, ret1=err)
    // Unmaps VMA pages, cancels futex waiters on that mapping with ERR_FAULT, and shoots down TLBs across SMP!
    align 4
    contract core_sys_vm_unmap
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 320
        stack_net 0
    end
    core_sys_vm_unmap:
        do
            let in_sh @ abi.arg0, in_va @ abi.arg1, in_len @ abi.arg2
            let sh @ abi.s0, uva @ abi.s1, ulen @ abi.s2, saved @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(sidx: u64, root_pa: u64, sp_id: u64, vmo_id: u64, pidx_s: u64, f_irq: u64, s_irq: u64), align 16
                sh = in_sh
                uva = in_va
                ulen = in_len
                if ulen == 0 then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end
                t0 = uva
                t0 |= ulen
                t0 &= typ.PAGE_OFFSET_MASK
                if t0 ~= 0 then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end
                t0 = uva
                t0 += ulen
                if t0 <u uva then
                    r0 = 0
                    r1 = err.ERR_RANGE
                    goto .done
                end
                res = err.ERR_NOT_FOUND
                a0 := sh
                a1 = typ.OBJ_VMSPACE
                a2 = typ.RIGHT_MAP
                addr_stack @a3, frame.pidx_s
                invoke core_lock_resolve_cur
                if r1 ~= err.OK then
                    goto .done
                end
                saved = mem64[stack + frame.pidx_s]
                mem64[stack + frame.sidx] = r0

                t0 = r0
                invoke space_slot
                a0 = mem64[t0 + st.VmSpaceRec.root_pa]
                mem64[stack + frame.root_pa] = a0
                a0 = mem64[t0 + st.VmSpaceRec.id]
                mem64[stack + frame.sp_id] = a0

                // Find VMA starting at uva
                a0 = mem64[stack + frame.sidx]
                a1 = 0
                invoke vma_ptr
                a2 := r0
                t0 = mem64[stack + frame.sidx]
                invoke space_slot
                a1:32 = mem32[t0 + st.VmSpaceRec.vma_count]
                t0 := a2
                a3 = 0
                while a3 <u a1 do
                    t1 = mem64[t0 + st.VmaNode.usable_start]
                    if t1 == uva then
                        goto .found_vma
                    end
                    t0 += st.VmaNode.SIZE
                    a3 += 1
                end
                goto .rel

            .found_vma:
                // Save VmObj ID & decrement map_count / write_maps / ref_count
                a2 := t0                                // preserve *VmaNode across core_vmo_unmap_ref_locked
                a0:32 = mem32[t0 + st.VmaNode.vmo_idx]
                a1:32 = mem32[t0 + st.VmaNode.prot]
                invoke core_vmo_unmap_ref_locked
                mem64[stack + frame.vmo_id] = r0
                t0 := a2

                // Unmap every page in [usable_start, usable_end) using callee-saved uva/ulen
                uva = mem64[t0 + st.VmaNode.usable_start]
                ulen = mem64[t0 + st.VmaNode.usable_end]
                sh = a3                                 // save VMA slot idx
                while uva <u ulen do
                    a0 = mem64[stack + frame.root_pa]
                    a1 := uva
                    invoke vmm.vmm_unmap_user_page
                    t1 = typ.PAGE_SIZE
                    uva += t1
                end

                // Remove VMA by swapping last entry into slot `sh` & bump map_gen
                t0 = mem64[stack + frame.sidx]
                invoke space_slot
                a1:32 = mem32[t0 + st.VmSpaceRec.vma_count]
                a1:32 -= 1
                mem32[t0 + st.VmSpaceRec.vma_count] = a1:32
                a2 = mem64[t0 + st.VmSpaceRec.map_gen]
                a2 += 1
                mem64[t0 + st.VmSpaceRec.map_gen] = a2

                if sh <u a1 then
                    a0 = mem64[stack + frame.sidx]
                    invoke vma_ptr
                    a2 := r0                            // src = &vmas[last]
                    a0 = mem64[stack + frame.sidx]
                    a1 := sh
                    invoke vma_ptr                      // dst = &vmas[sh]
                    a0 := r0
                    a1 := a2
                    a2 = st.VmaNode.SIZE
                    invoke smem.copy
                end

                // Cancel any futex waiters parked in this VmSpace on this VmObj with ERR_FAULT (futex_lock(6) -> sched_lock(7))!
                a1 = mem64[stack + frame.vmo_id]
                if a1 ~= 0 then
                    addr @a0, futex_lock
                    a1 = lt.LOCK_RANK_WAITQUEUE
                    invoke lck.lock_take
                    mem64[stack + frame.f_irq] = r0
                    addr @a0, sched_lock
                    a1 = lt.LOCK_RANK_RUNQUEUE
                    invoke lck.lock_take
                    mem64[stack + frame.s_irq] = r0
                    sh = 0
                    while sh <u st.MAX_THREADS do
                        t0 = sh
                        invoke thread_slot
                        t1:32 = mem32[t0 + st.ThreadObj.state]
                        if t1:32 == st.THREAD_BLOCKED then
                            t1 = mem64[t0 + st.ThreadObj.futex_space_id]
                            a2 = mem64[stack + frame.sp_id]
                            if t1 == a2 then
                                t1 = mem64[t0 + st.ThreadObj.futex_vmo_id]
                                a2 = mem64[stack + frame.vmo_id]
                                if t1 == a2 then
                                    t1 = 0
                                    mem64[t0 + st.ThreadObj.futex_vmo_id] = t1
                                    mem64[t0 + st.ThreadObj.wake_deadline] = t1
                                    t1 = err.ERR_FAULT
                                    mem32[t0 + st.ThreadObj.futex_result] = t1:32
                                    a0 := sh
                                    invoke core_sched_wake_thread_locked
                                end
                            end
                        end
                        sh += 1
                    end
                    addr @a0, sched_lock
                    a1 = mem64[stack + frame.s_irq]
                    a2 = lt.LOCK_RANK_RUNQUEUE
                    invoke lck.lock_release
                    addr @a0, futex_lock
                    a1 = mem64[stack + frame.f_irq]
                    a2 = lt.LOCK_RANK_WAITQUEUE
                    invoke lck.lock_release
                end

                res = err.OK
            .rel:
                a0 := saved
                invoke core_lock_release
                if res == err.OK then
                    invoke core_tlb_shootdown_all
                    a0 = CORE_RESCHED_VEC
                    invoke timer.timer_send_ipi_all_others
                end
                r0 = 0
                r1 := res
            .done:
            end
            ret
        end

    // core_sys_proc_spawn(arg0=job_h, arg1=img_vmo_h, arg2=desc_user_va, cpu) -> (ret0=proc_h, ret1=err)
    // Uses stack-local ProcSpawnDesc (64B) + private per-call 4 KiB PMM page for HandleGrant[] (zero global scratch SMP hijack!).
    align 4
    contract core_sys_proc_spawn
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 1600
        stack_net 0
    end
    core_sys_proc_spawn:
        do
            let in_jh @ abi.arg0, in_vh @ abi.arg1, in_desc @ abi.arg2
            let caller_p @ abi.s0, jidx @ abi.s1, vidx @ abi.s2, child_p @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(jh_s: u64, vh_s: u64, desc_va: u64, gbuf_va: u64, gbuf_len: u64, gbuf_ord: u64, out_h: u64, grants_n: u64, err_s: u64, grants_pa: u64, s_irq: u64, desc: u8[st.ProcSpawnDesc.SIZE], pname: u8[40]), align 16
                mem64[stack + frame.jh_s] = in_jh
                mem64[stack + frame.vh_s] = in_vh
                mem64[stack + frame.desc_va] = in_desc
                t0 = 0
                mem64[stack + frame.out_h] = t0
                mem64[stack + frame.grants_n] = t0
                mem64[stack + frame.grants_pa] = t0

                // Reclaim any dead Procs/Threads/VmSpaces/VmObjs before checking pool quota!
                invoke core_drain_dev_teardowns

                invoke core_cur_proc_idx
                caller_p := r0

                // Snapshot ProcSpawnDesc (64 bytes) onto local stack frame & HandleGrant[] into private PMM page!
                addr_stack @a0, frame.desc
                a1 = mem64[stack + frame.desc_va]
                a2 = st.ProcSpawnDesc.SIZE
                invoke uacc.copy_from_user
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end
                addr_stack @t0, frame.desc
                t1:32 = mem32[t0 + st.ProcSpawnDesc.grants_len]
                if t1:32 >u 64 then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end
                mem64[stack + frame.grants_n] = t1
                // Snapshot optional diagnostic process name from ProcSpawnDesc before taking core_lock
                addr_stack @a0, frame.pname
                a1 = 40
                invoke smem.zero
                addr_stack @t0, frame.desc
                a1 = mem64[t0 + st.ProcSpawnDesc.name_ptr]
                a2:32 = mem32[t0 + st.ProcSpawnDesc.name_len]
                if a2:32 >u 64 then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end
                if a1 ~= 0 then
                    if a2:32 ~= 0 then
                        if a2:32 >u 39 then
                            a2 = 39
                        end
                        addr_stack @a0, frame.pname
                        invoke uacc.copy_from_user
                        if r0 ~= err.OK then
                            r1 := r0
                            r0 = 0
                            goto .done
                        end
                    end
                end
                t1 = mem64[stack + frame.grants_n]
                if t1 ~= 0 then
                    a0 = 0
                    a1 = 0
                    invoke pmm.pmm_alloc_order
                    if r1 ~= err.OK then
                        r0 = 0
                        r1 = err.ERR_OOM
                        goto .done
                    end
                    mem64[stack + frame.grants_pa] = r0
                    movi @t0, typ.RUBY_HHDM_BASE
                    a0 := r0
                    a0 += t0
                    addr_stack @t0, frame.desc
                    a1 = mem64[t0 + st.ProcSpawnDesc.grants_ptr]
                    a2 = mem64[stack + frame.grants_n]
                    movi @t1, st.HandleGrant.SIZE
                    a2 *= t1
                    invoke uacc.copy_from_user
                    if r0 ~= err.OK then
                        mem64[stack + frame.err_s] = r0
                        goto .free_grants_err
                    end
                end

                // Resolve Job (RIGHT_SPAWN | RIGHT_CONTROL, active in_use==1) + sealed image VmObj
                invoke core_lock_take
                saved := r0

                a0 := caller_p
                a1 = mem64[stack + frame.jh_s]
                a2 = typ.OBJ_JOB
                a3 = 0
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.err_s] = r1
                    goto .unlock_fail
                end
                jidx := r0
                // Check caller holds RIGHT_SPAWN or RIGHT_CONTROL on target Job
                a0 := caller_p
                a1 = mem64[stack + frame.jh_s]
                a1 &= 0xffff
                invoke handle_slot_ptr
                t0:32 = mem32[r0 + st.HandleEntry.rights]
                movi @t1, typ.RIGHT_SPAWN | typ.RIGHT_CONTROL
                t0 &= t1
                if t0 == 0 then
                    a0 = err.ERR_ACCESS
                    mem64[stack + frame.err_s] = a0
                    goto .unlock_fail
                end
                t0 = jidx
                invoke job_slot
                t1:32 = mem32[t0 + st.JobObj.in_use]
                if t1:32 ~= 1 then
                    a0 = err.ERR_CANCELED
                    mem64[stack + frame.err_s] = a0
                    goto .unlock_fail
                end

                a0 := caller_p
                a1 = mem64[stack + frame.vh_s]
                a2 = typ.OBJ_VMOBJ
                a3 = typ.RIGHT_READ | typ.RIGHT_EXEC
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.err_s] = r1
                    goto .unlock_fail
                end
                vidx := r0

                // Verify VmObj is sealed for execution!
                t0 = vidx
                invoke vmo_slot
                t1 = mem16[t0 + st.VmObjRec.flags]
                t1 &= mm.VMO_F_SEALED_EXEC
                if t1 == 0 then
                    a0 = err.ERR_ACCESS
                    mem64[stack + frame.err_s] = a0
                    goto .unlock_fail
                end

                // Read logical EXE1 file_bytes from sealed header page 0 (+0x30) without copying unmapped tail!
                a0 = mem64[t0 + st.VmObjRec.pages_pa_va]
                a1 = mem64[a0 + 0]
                movi @t1, typ.RUBY_HHDM_BASE
                a1 += t1
                a2 = mem64[a1 + gex_abi.ExeHeader.file_bytes]
                a3 = mem64[t0 + st.VmObjRec.size_bytes]
                if a2 <u 64 then
                    a0 = err.ERR_INVAL
                    mem64[stack + frame.err_s] = a0
                    goto .unlock_fail
                end
                movi @t1, EXE_MAX_FILE_BYTES            // 32 MiB cap on total EXE1 file_bytes (seg_payload_end capped at 4 MiB!)
                if a2 >u t1 then
                    a0 = err.ERR_RANGE
                    mem64[stack + frame.err_s] = a0
                    goto .unlock_fail
                end
                if a2 >u a3 then
                    a0 = err.ERR_INVAL
                    mem64[stack + frame.err_s] = a0
                    goto .unlock_fail
                end
                mem64[stack + frame.gbuf_len] = a2

                // Pin sealed image VmObj across lock drop so concurrent close cannot reap it mid-spawn!
                t1:32 = mem32[t0 + st.VmObjRec.ref_count]
                t1:32 += 1
                mem32[t0 + st.VmObjRec.ref_count] = t1:32

                // Release core_lock before core_spawn_from_vmo (which acquires core_lock & runs TLB shootdown!)
                a0 := saved
                invoke core_lock_release

                addr_stack @t0, frame.desc
                a0 := jidx
                a1 := vidx
                a2 = mem64[stack + frame.gbuf_len]
                a3 = mem64[t0 + st.ProcSpawnDesc.entry_arg]
                a4 = mem64[t0 + st.ProcSpawnDesc.stack_bytes]
                a5 = st.SPAWN_SUSPENDED                 // hold child suspended until HandleGrant[] finishes!
                invoke core_spawn_from_vmo
                child_p := r0
                mem64[stack + frame.err_s] = r1

                // Re-acquire core_lock, unpin image VmObj, and proceed to atomic HandleGrant[] if spawn succeeded!
                invoke core_lock_take
                saved := r0

                t0 = vidx
                invoke vmo_slot
                a0:32 = mem32[t0 + st.VmObjRec.ref_count]
                if a0:32 ~= 0 then
                    a0:32 -= 1
                    mem32[t0 + st.VmObjRec.ref_count] = a0:32
                end

                t0 = mem64[stack + frame.err_s]
                if t0 ~= err.OK then
                    child_p := a0                       // save post-unpin ref_count in callee-saved s3 across unlock
                    a0 := saved
                    invoke core_lock_release
                    if child_p:32 == 0 then
                        invoke core_reap_step
                    end
                    goto .free_grants_err
                end

                // Two-pass atomic HandleGrant[] validation + install under core_lock!

                // Pass 1: Validate EVERY HandleGrant before mutating ANY caller or child handle!
                a5 = 0
                t1 = mem64[stack + frame.grants_n]
                while a5 <u t1 do
                    t0 = a5
                    movi @t1, st.HandleGrant.SIZE
                    t0 *= t1
                    a0 = mem64[stack + frame.grants_pa]
                    movi @t1, typ.RUBY_HHDM_BASE
                    a0 += t1
                    t0 += a0
                    mem64[stack + frame.gbuf_va] = t0   // &grants[a5]

                    // Check pad == 0 and no unknown flag bits
                    a0:32 = mem32[t0 + st.HandleGrant.pad]
                    if a0:32 ~= 0 then
                        a0 = err.ERR_INVAL
                        mem64[stack + frame.err_s] = a0
                        goto .rb_child_unlock
                    end
                    a0:32 = mem32[t0 + st.HandleGrant.flags]
                    a0 &= ~st.GRANT_MOVE
                    if a0 ~= 0 then
                        a0 = err.ERR_INVAL
                        mem64[stack + frame.err_s] = a0
                        goto .rb_child_unlock
                    end

                    // Check dst_slot < MAX_HANDLES_PER_PROC and NOT already occupied (blocks overwriting Slots 0..2!)
                    a1:32 = mem32[t0 + st.HandleGrant.dst_slot]
                    if a1:32 >=u st.MAX_HANDLES_PER_PROC then
                        a0 = err.ERR_RANGE
                        mem64[stack + frame.err_s] = a0
                        goto .rb_child_unlock
                    end
                    a0 := child_p
                    invoke handle_slot_ptr
                    t1 = mem16[r0 + st.HandleEntry.obj_kind]
                    if t1 ~= 0 then
                        a0 = err.ERR_EXISTS
                        mem64[stack + frame.err_s] = a0
                        goto .rb_child_unlock
                    end

                    // Check duplicate dst_slot (and duplicate GRANT_MOVE src_handle) against earlier grants 0..a5-1
                    a4 = 0
                    while a4 <u a5 do
                        t0 = a4
                        movi @t1, st.HandleGrant.SIZE
                        t0 *= t1
                        a0 = mem64[stack + frame.grants_pa]
                        movi @t1, typ.RUBY_HHDM_BASE
                        a0 += t1
                        t0 += a0                        // &grants[a4]
                        a2 = mem64[stack + frame.gbuf_va] // &grants[a5]
                        a0:32 = mem32[t0 + st.HandleGrant.dst_slot]
                        a1:32 = mem32[a2 + st.HandleGrant.dst_slot]
                        if a0:32 == a1:32 then
                            a0 = err.ERR_EXISTS
                            mem64[stack + frame.err_s] = a0
                            goto .rb_child_unlock
                        end
                        a0:32 = mem32[t0 + st.HandleGrant.flags]
                        a1:32 = mem32[a2 + st.HandleGrant.flags]
                        a0 |= a1
                        a0 &= st.GRANT_MOVE
                        if a0 ~= 0 then
                            a0 = mem64[t0 + st.HandleGrant.src_handle]
                            a1 = mem64[a2 + st.HandleGrant.src_handle]
                            a0 &= 0xffff
                            a1 &= 0xffff
                            if a0 == a1 then
                                a0 = err.ERR_INVAL
                                mem64[stack + frame.err_s] = a0
                                goto .rb_child_unlock
                            end
                        end
                        a4 += 1
                    end

                    // Validate src_handle in caller_p: requires RIGHT_TRANSFER (plus RIGHT_DUP if not GRANT_MOVE!)
                    t0 = mem64[stack + frame.gbuf_va]
                    a3 = typ.RIGHT_TRANSFER
                    a0:32 = mem32[t0 + st.HandleGrant.flags]
                    a0 &= st.GRANT_MOVE
                    if a0 == 0 then
                        a3 |= typ.RIGHT_DUP
                    end
                    a0 := caller_p
                    a1 = mem64[t0 + st.HandleGrant.src_handle]
                    a2 = 0
                    invoke core_handle_resolve_locked
                    if r1 ~= err.OK then
                        mem64[stack + frame.err_s] = r1
                        goto .rb_child_unlock
                    end

                    a5 += 1
                    t1 = mem64[stack + frame.grants_n]
                end

                // Allocate caller's OBJ_PROC handle BEFORE applying moves so Pass 2 is 100% infallible!
                a0 := caller_p
                a1 = typ.OBJ_PROC
                a2 := child_p
                movi @a3, typ.RIGHT_ALL
                invoke core_handle_alloc_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.err_s] = r1
                    goto .rb_child_unlock
                end
                mem64[stack + frame.out_h] = r0
                t0 = err.OK
                mem64[stack + frame.err_s] = t0
                // Caller's new OBJ_PROC handle holds +1 reference on child_p!
                t0 = child_p
                invoke proc_slot
                t1:32 = mem32[t0 + st.ProcObj.ref_count]
                t1:32 += 1
                mem32[t0 + st.ProcObj.ref_count] = t1:32

                // Pass 2: Install all validated HandleGrant[] entries into child_p!
                a5 = 0
                t1 = mem64[stack + frame.grants_n]
                while a5 <u t1 do
                    t0 = a5
                    movi @t1, st.HandleGrant.SIZE
                    t0 *= t1
                    a0 = mem64[stack + frame.grants_pa]
                    movi @t1, typ.RUBY_HHDM_BASE
                    a0 += t1
                    t0 += a0
                    mem64[stack + frame.gbuf_va] = t0   // &grants[a5]
                    a0 := caller_p
                    a1 = mem64[t0 + st.HandleGrant.src_handle]
                    a1 &= 0xffff
                    invoke handle_slot_ptr
                    mem64[stack + frame.gbuf_len] = r0  // src *HandleEntry
                    t0 = mem64[stack + frame.gbuf_va]
                    a2 = mem16[r0 + st.HandleEntry.obj_kind]
                    a3 = mem16[r0 + st.HandleEntry.obj_idx]
                    a4:32 = mem32[r0 + st.HandleEntry.rights]
                    t1:32 = mem32[t0 + st.HandleGrant.rights_mask]
                    a4 &= t1
                    a0 := child_p
                    a1:32 = mem32[t0 + st.HandleGrant.dst_slot]
                    invoke core_handle_alloc_at_locked
                    t0 = mem64[stack + frame.gbuf_va]
                    t1:32 = mem32[t0 + st.HandleGrant.flags]
                    t1 &= st.GRANT_MOVE
                    a2 = mem64[stack + frame.gbuf_len]
                    if t1 ~= 0 then
                        a0 := a2
                        invoke handle_invalidate_entry
                    else
                        a0 = mem16[a2 + st.HandleEntry.obj_kind]
                        a1 = mem16[a2 + st.HandleEntry.obj_idx]
                        invoke core_obj_ref_inc_locked
                    end
                    a5 += 1
                    t1 = mem64[stack + frame.grants_n]
                end

                // Copy snapshotted diagnostic process name into child ProcObj.name
                t0 = child_p
                invoke proc_slot
                a0 := t0
                a0 += st.ProcObj.name
                addr_stack @a1, frame.pname
                a2 = 40
                invoke smem.copy

                // Publish child runnable ONLY AFTER all HandleGrant[] entries are installed (under sched_lock(7)!)
                addr_stack @t0, frame.desc
                t1:32 = mem32[t0 + st.ProcSpawnDesc.flags]
                t1 &= st.SPAWN_SUSPENDED
                if t1 == 0 then
                    t0 = child_p
                    invoke proc_slot
                    t1 = st.PROC_ALIVE
                    mem32[t0 + st.ProcObj.state] = t1:32
                    vidx:32 = mem32[t0 + st.ProcObj.main_tid]
                    addr @a0, sched_lock
                    a1 = lt.LOCK_RANK_RUNQUEUE
                    invoke lck.lock_take
                    mem64[stack + frame.s_irq] = r0
                    a0 := vidx
                    invoke core_sched_wake_thread_locked
                    addr @a0, sched_lock
                    a1 = mem64[stack + frame.s_irq]
                    a2 = lt.LOCK_RANK_RUNQUEUE
                    invoke lck.lock_release
                end

                a0 := saved
                invoke core_lock_release

                a0 = CORE_RESCHED_VEC
                invoke timer.timer_send_ipi_all_others

                a0 = mem64[stack + frame.grants_pa]
                if a0 ~= 0 then
                    a1 = 0
                    invoke pmm.pmm_free_order
                end
                r0 = mem64[stack + frame.out_h]
                r1 = mem64[stack + frame.err_s]
                goto .done

            .rb_child_unlock:
                // Roll back suspended child_p cleanly: mark PROC_EXITED, terminate threads & close Slots 0..2!
                t0 = child_p
                invoke proc_slot
                t1 = st.PROC_EXITED
                mem32[t0 + st.ProcObj.state] = t1:32
                a0 := child_p
                a1 = 1
                invoke core_proc_terminate_locked
                a0 := saved
                invoke core_lock_release
                invoke core_reap_step
                goto .free_grants_err

            .unlock_fail:
                a0 := saved
                invoke core_lock_release
            .free_grants_err:
                a0 = mem64[stack + frame.grants_pa]
                if a0 ~= 0 then
                    a1 = 0
                    invoke pmm.pmm_free_order
                end
                r0 = 0
                r1 = mem64[stack + frame.err_s]
            .done:
            end
            ret
        end

    // core_sys_proc_start(arg0=proc_h, cpu) -> (ret0=0, ret1=err)
    align 4
    contract core_sys_proc_start
        inputs    abi.arg0, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 192
        stack_net 0
    end
    core_sys_proc_start:
        do
            let res @ abi.s0, mtid @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, locals(saved: u64, s_irq: u64), align 16
                a1 = typ.OBJ_PROC
                a2 = typ.RIGHT_CONTROL
                addr_stack @a3, frame.saved
                invoke core_lock_resolve_cur
                if r1 ~= err.OK then
                    goto .done
                end
                t0 = r0
                invoke proc_slot
                t1:32 = mem32[t0 + st.ProcObj.state]
                if t1:32 ~= st.PROC_SUSPENDED then
                    res = err.ERR_INVAL
                else
                    t1 = st.PROC_ALIVE
                    mem32[t0 + st.ProcObj.state] = t1:32
                    mtid:32 = mem32[t0 + st.ProcObj.main_tid]
                    addr @a0, sched_lock
                    a1 = lt.LOCK_RANK_RUNQUEUE
                    invoke lck.lock_take
                    mem64[stack + frame.s_irq] = r0
                    t0 := mtid
                    invoke thread_slot
                    // Guard against stale/dead main_tid before marking RUNNABLE
                    a1:32 = mem32[t0 + st.ThreadObj.in_use]
                    if a1:32 ~= 0 then
                        a1:32 = mem32[t0 + st.ThreadObj.state]
                        if a1:32 == st.THREAD_BLOCKED then
                            a0 := mtid
                            invoke core_sched_wake_thread_locked
                        end
                    end
                    addr @a0, sched_lock
                    a1 = mem64[stack + frame.s_irq]
                    a2 = lt.LOCK_RANK_RUNQUEUE
                    invoke lck.lock_release
                    res = err.OK
                end
                a0 = mem64[stack + frame.saved]
                invoke core_lock_release
                if res == err.OK then
                    a0 = CORE_RESCHED_VEC
                    invoke timer.timer_send_ipi_all_others
                end
                r0 = 0
                r1 := res
            .done:
            end
            ret
        end

    // core_sys_proc_get_vmspace(arg0=proc_h, cpu) -> (ret0=vmspace_h, ret1=err)
    align 4
    contract core_sys_proc_get_vmspace
        inputs    abi.arg0, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 192
        stack_net 0
    end
    core_sys_proc_get_vmspace:
        do
            let sidx @ abi.s0, out_h @ abi.s1, res @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(saved: u64), align 16
                out_h = 0
                a1 = typ.OBJ_PROC
                a2 = typ.RIGHT_CONTROL
                addr_stack @a3, frame.saved
                invoke core_lock_resolve_cur
                if r1 ~= err.OK then
                    goto .done
                end
                a1 := t0                                // caller pidx
                t0 = r0
                invoke proc_slot
                // Reject dead/exited/faulted or detached-VmSpace processes (closes PID 1 VmSpace escape!)
                t1:32 = mem32[t0 + st.ProcObj.state]
                match t1
                when st.PROC_ALIVE, st.PROC_SUSPENDED then
                else
                    res = err.ERR_INVAL
                    goto .rel
                end
                a2:32 = mem32[t0 + st.ProcObj.vmspace_idx]
                if a2:32 >=u st.MAX_VMSPACES then
                    res = err.ERR_INVAL
                    goto .rel
                end
                sidx := a2
                t0 := sidx
                invoke space_slot
                t1:32 = mem32[t0 + st.VmSpaceRec.in_use]
                if t1:32 ~= 1 then
                    res = err.ERR_INVAL
                    goto .rel
                end
                a0 := a1
                a1 = typ.OBJ_VMSPACE
                a2 := sidx
                movi @a3, typ.RIGHT_ALL
                invoke core_handle_alloc_locked
                out_h := r0
                res := r1
                if res == err.OK then
                    t0 = sidx
                    invoke space_slot
                    t1:32 = mem32[t0 + st.VmSpaceRec.ref_count]
                    t1:32 += 1
                    mem32[t0 + st.VmSpaceRec.ref_count] = t1:32
                end
            .rel:
                a0 = mem64[stack + frame.saved]
                invoke core_lock_release
                r0 := out_h
                r1 := res
            .done:
            end
            ret
        end

    // core_sys_proc_exit(arg0=exit_code, cpu) -> reschedules away
    align 4
if_arch aarch64
    contract core_sys_proc_exit
        inputs    abi.arg0, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
        stack_max 640
        stack_net 0
    end
elseif_arch x86
    contract core_sys_proc_exit
        inputs    abi.arg0, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 640
        stack_net 0
    end
end
    core_sys_proc_exit:
        do
            let in_code @ abi.arg0
            let code @ abi.s0, pidx @ abi.s1, saved @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                code = in_code
                invoke core_cur_proc_idx
                pidx := r0

                invoke core_lock_take
                saved := r0

                if pidx == 1 then
                    addr @t0, core_pid1_exit
                    mem64[t0] = code
                end

                t0 = pidx
                invoke proc_slot
                // Latch immutable clean-exit FaultRecord (FAULT_NONE + exit_status) if not already latched
                t1:32 = mem32[t0 + st.ProcObj.fault_latched]
                if t1:32 == 0 then
                    t1 = 1
                    mem32[t0 + st.ProcObj.fault_latched] = t1:32
                    a0 = t0
                    a0 += st.ProcObj.fault_rec
                    a1 = 64
                    invoke smem.zero
                    t1 = tt.FAULT_NONE
                    mem32[r0 + tt.FaultRecord.reason] = t1:32
                    mem32[r0 + tt.FaultRecord.exit_status] = code:32
                end
                t1 = st.PROC_EXITED
                mem32[t0 + st.ProcObj.state] = t1:32

                a0 := pidx
                a1 = 0                                  // clean exit
                invoke core_proc_terminate_locked

                a0 := saved
                invoke core_lock_release

                a0 := pidx
                invoke core_call_dev_teardown

                a0 = CORE_PROCHALT_VEC
                invoke timer.timer_send_ipi_all_others
                invoke core_sched_resched
                r0 = 0
                r1 = err.OK
            end
            ret
        end

    // core_sys_proc_kill(arg0=proc_h, cpu) -> (ret0=0, ret1=err)
    align 4
if_arch aarch64
    contract core_sys_proc_kill
        inputs    abi.arg0, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
        stack_max 640
        stack_net 0
    end
elseif_arch x86
    contract core_sys_proc_kill
        inputs    abi.arg0, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 640
        stack_net 0
    end
end
    core_sys_proc_kill:
        do
            let target @ abi.s0, cur_p @ abi.s1, did_kill @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(saved: u64), align 16
                did_kill = 0
                a1 = typ.OBJ_PROC
                movi @a2, typ.RIGHT_KILL | typ.RIGHT_CONTROL
                addr_stack @a3, frame.saved
                invoke core_lock_resolve_any_cur
                if r1 ~= err.OK then
                    goto .done
                end
                cur_p := t0
                target := r0

                t0 = target
                invoke proc_slot
                t1:32 = mem32[t0 + st.ProcObj.state]
                match t1
                when st.PROC_ALIVE, st.PROC_SUSPENDED then
                    did_kill = 1
                    t1:32 = mem32[t0 + st.ProcObj.fault_latched]
                    if t1:32 == 0 then
                        t1 = 1
                        mem32[t0 + st.ProcObj.fault_latched] = t1:32
                        a0 = t0
                        a0 += st.ProcObj.fault_rec
                        a1 = 64
                        invoke smem.zero
                        t1 = tt.FAULT_KILLED
                        mem32[r0 + tt.FaultRecord.reason] = t1:32
                        t0 = target
                        invoke proc_slot
                    end
                    t1 = st.PROC_FAULTED
                    mem32[t0 + st.ProcObj.state] = t1:32

                    a0 := target
                    a1 = 1                              // abrupt proc_kill -> STREAM_ABORT!
                    invoke core_proc_terminate_locked
                end
                a0 = mem64[stack + frame.saved]
                invoke core_lock_release
                if did_kill ~= 0 then
                    // Send PROC_HALT IPI BEFORE device teardown so target threads stop immediately!
                    a0 = CORE_PROCHALT_VEC
                    invoke timer.timer_send_ipi_all_others
                    a0 := target
                    invoke core_call_dev_teardown
                    if target == cur_p then
                        invoke core_sched_resched
                    end
                end
                r0 = 0
                r1 = err.OK
            .done:
            end
            ret
        end

    // core_sys_proc_fault_info(arg0=proc_h, arg1=out_user_va, cpu) -> (ret0=64, ret1=err)
    // Non-destructive! Returns ERR_AGAIN while ALIVE, 64B zeroed (FAULT_NONE) if EXITED, immutable 64B FaultRecord if FAULTED.
    align 4
    contract core_sys_proc_fault_info
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 256
        stack_net 0
    end
    core_sys_proc_fault_info:
        do
            let in_ph @ abi.arg0, in_uva @ abi.arg1
            let uva @ abi.s0, res @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, locals(saved: u64, fbuf: u8[64]), align 16
                uva = in_uva
                a1 = typ.OBJ_PROC
                a2 = typ.RIGHT_INSPECT
                addr_stack @a3, frame.saved
                invoke core_lock_resolve_cur
                if r1 ~= err.OK then
                    goto .done
                end

                t0 = r0
                invoke proc_slot
                t1:32 = mem32[t0 + st.ProcObj.state]
                match t1
                when st.PROC_ALIVE, st.PROC_SUSPENDED then
                    res = err.ERR_AGAIN
                else
                    // Snapshot immutable 64B FaultRecord (both clean PROC_EXITED w/ exit_status & PROC_FAULTED!)
                    addr_stack @a0, frame.fbuf
                    a1 = t0
                    a1 += st.ProcObj.fault_rec
                    a2 = 64
                    invoke smem.copy
                    res = err.OK
                end
                a0 = mem64[stack + frame.saved]
                invoke core_lock_release

                if res ~= err.OK then
                    r0 = 0
                    r1 := res
                    goto .done
                end
                a0 := uva
                addr_stack @a1, frame.fbuf
                a2 = 64
                invoke uacc.copy_to_user
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end
                r0 = 64
                r1 = err.OK
            .done:
            end
            ret
        end

    // core_sys_thread_create(arg0=proc_h, arg1=pc, arg2=sp, arg3=arg0_val, arg4=tls, cpu) -> (ret0=tid_id, ret1=err)
    align 4
    contract core_sys_thread_create
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 640
        stack_net 0
    end
    core_sys_thread_create:
        do
            let in_ph @ abi.arg0, in_pc @ abi.arg1, in_sp @ abi.arg2, in_ua @ abi.arg3, in_tls @ abi.arg4
            let pidx @ abi.s0, saved @ abi.s1, out_tid @ abi.s2, res @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            // Validate user PC, 16B-aligned user SP, and canonical lower-half TLS BEFORE touching kernel state (blocks Ring-0 #GP!)
            movi @t0, typ.USER_NULL_GUARD_END
            if in_pc <u t0 then
                goto .err_inval_pre
            end
            if in_sp <u t0 then
                goto .err_inval_pre
            end
            movi @t0, typ.USER_SPACE_END
            if in_pc >=u t0 then
                goto .err_inval_pre
            end
            if in_sp >u t0 then
                goto .err_inval_pre
            end
            movi @t0, USER_CANONICAL_END
            if in_tls >=u t0 then
            .err_inval_pre:
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(ph_s: u64, pc_s: u64, sp_s: u64, ua_s: u64, tls_s: u64), align 16
                mem64[stack + frame.ph_s] = in_ph
                mem64[stack + frame.pc_s] = in_pc
                mem64[stack + frame.sp_s] = in_sp
                mem64[stack + frame.ua_s] = in_ua
                mem64[stack + frame.tls_s] = in_tls
                out_tid = 0

                invoke core_cur_proc_idx
                pidx := r0

                invoke core_lock_take
                saved := r0

                a0 := pidx
                a1 = mem64[stack + frame.ph_s]
                a2 = typ.OBJ_PROC
                a3 = typ.RIGHT_CONTROL
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    res := r1
                    goto .rel
                end

                // Reject dead/exited/faulted or VmSpace-detached target ProcObj!
                a0 := r0
                t0 := r0
                invoke proc_slot
                a1:32 = mem32[t0 + st.ProcObj.state]
                match a1
                when st.PROC_ALIVE, st.PROC_SUSPENDED then
                else
                    res = err.ERR_INVAL
                    goto .rel
                end
                a1:32 = mem32[t0 + st.ProcObj.vmspace_idx]
                if a1:32 >=u st.MAX_VMSPACES then
                    res = err.ERR_INVAL
                    goto .rel
                end

                a1 = mem64[stack + frame.pc_s]
                a2 = mem64[stack + frame.sp_s]
                a3 = mem64[stack + frame.ua_s]
                a4 = mem64[stack + frame.tls_s]
                a5 = 1
                invoke core_thread_alloc_locked
                out_tid := r0
                res := r1
            .rel:
                a0 := saved
                invoke core_lock_release
                if res == err.OK then
                    a0 = CORE_RESCHED_VEC
                    invoke timer.timer_send_ipi_all_others
                end
                r0 := out_tid
                r1 := res
            end
            ret
        end

    // core_sys_thread_exit(cpu) — marks current thread DEAD under sched_lock; exits Process if last live thread!
    align 4
if_arch aarch64
    contract core_sys_thread_exit
        inputs    cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
        stack_max 640
        stack_net 0
    end
elseif_arch x86
    contract core_sys_thread_exit
        inputs    cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 640
        stack_net 0
    end
end
    core_sys_thread_exit:
        do
            let pidx @ abi.s0, c_irq @ abi.s1, s_irq @ abi.s2, last_t @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                last_t = 0
                invoke core_lock_take
                c_irq := r0

                addr @a0, sched_lock
                a1 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_take
                s_irq := r0

                t0:32 = mem32[cpu + tt.CpuLocal.cpu_id]
                addr @t1, cpu_cur_tid
                t0:32 = mem32[t1 + t0 * 4]
                invoke thread_slot
                pidx:32 = mem32[t0 + st.ThreadObj.proc_idx]
                t1 = st.THREAD_DEAD
                mem32[t0 + st.ThreadObj.state] = t1:32

                // Check if any OTHER live thread remains in `pidx`
                last_t = 1
                a0 = 0
                while a0 <u st.MAX_THREADS do
                    t0 = a0
                    invoke thread_slot
                    t1:32 = mem32[t0 + st.ThreadObj.in_use]
                    if t1:32 ~= 0 then
                        t1:32 = mem32[t0 + st.ThreadObj.proc_idx]
                        if t1:32 == pidx:32 then
                            t1:32 = mem32[t0 + st.ThreadObj.state]
                            if t1:32 ~= st.THREAD_DEAD then
                                last_t = 0
                                break
                            end
                        end
                    end
                    a0 += 1
                end

                addr @a0, sched_lock
                a1 := s_irq
                a2 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_release

                // If no live threads remain in pidx, cleanly transition ProcObj -> PROC_EXITED!
                if last_t ~= 0 then
                    if pidx == 1 then
                        addr @t0, core_pid1_exit
                        t1 = 0
                        mem64[t0] = t1
                    end
                    t0 = pidx
                    invoke proc_slot
                    t1:32 = mem32[t0 + st.ProcObj.state]
                    if t1:32 == st.PROC_ALIVE then
                        t1:32 = mem32[t0 + st.ProcObj.fault_latched]
                        if t1:32 == 0 then
                            t1 = 1
                            mem32[t0 + st.ProcObj.fault_latched] = t1:32
                            a0 = t0
                            a0 += st.ProcObj.fault_rec
                            a1 = 64
                            invoke smem.zero
                            t1 = tt.FAULT_NONE
                            mem32[r0 + tt.FaultRecord.reason] = t1:32
                            t0 = pidx
                            invoke proc_slot
                        end
                        t1 = st.PROC_EXITED
                        mem32[t0 + st.ProcObj.state] = t1:32
                        a0 := pidx
                        a1 = 0                          // clean exit
                        invoke core_proc_terminate_locked
                    else
                        last_t = 0
                    end
                end

                addr @t0, core_reap_needed
                t1 = 1
                mem64[t0] = t1

                a0 := c_irq
                invoke core_lock_release

                if last_t ~= 0 then
                    a0 := pidx
                    invoke core_call_dev_teardown
                end

                // Wake tickless BSP to reap dead thread (and detect PID 1 last-thread exit promptly!)
                a0 = CORE_RESCHED_VEC
                invoke timer.timer_send_ipi_all_others

                invoke core_sched_resched
                r0 = 0
                r1 = err.OK
            end
            ret
        end

    // core_sys_futex_wait(arg0=user_va, arg1=expected_u32, arg2=deadline_ns, cpu) -> (ret0=0, ret1=err)
    align 4
if_arch aarch64
    contract core_sys_futex_wait
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
        stack_max 544
        stack_net 0
    end
elseif_arch x86
    contract core_sys_futex_wait
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 544
        stack_net 0
    end
end
    core_sys_futex_wait:
        do
            let in_va @ abi.arg0, in_exp @ abi.arg1, in_dl @ abi.arg2
            let uva @ abi.s0, exp @ abi.s1, dline @ abi.s2, vmo_id @ abi.s3, obj_off @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            t0 = in_va
            t0 &= 3
            if t0 ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(c_irq: u64, f_irq: u64, s_irq: u64, sp_id: u64, tid_s: u64, pidx_s: u64), align 16
                uva = in_va
                exp = in_exp
                dline = in_dl

                // Check already-expired deadline before taking locks
                if dline ~= 0 then
                    invoke timer.timer_now_ns
                    if r0 >=u dline then
                        r0 = 0
                        r1 = err.ERR_TIMED_OUT
                        goto .done
                    end
                end

                // Hold core_lock(1) -> futex_lock(6) -> sched_lock(7) across resolve + uaccess_read_u32 + park!
                // Eliminates concurrent vm_unmap/remap TOCTOU AND futex_lock vs sched_lock race completely!
                invoke core_cur_proc_idx
                mem64[stack + frame.pidx_s] = r0

                invoke core_lock_take
                mem64[stack + frame.c_irq] = r0

                t0 = mem64[stack + frame.pidx_s]
                invoke proc_slot
                a0:32 = mem32[t0 + st.ProcObj.vmspace_idx]
                if a0:32 >=u st.MAX_VMSPACES then
                    a0 = mem64[stack + frame.c_irq]
                    invoke core_lock_release
                    r0 = 0
                    r1 = err.ERR_FAULT
                    goto .done
                end
                t0 = a0
                invoke space_slot
                t1 = mem64[t0 + st.VmSpaceRec.id]
                mem64[stack + frame.sp_id] = t1

                a1 := uva
                invoke core_vm_resolve_futex_locked
                vmo_id := r0
                obj_off := r1

                if vmo_id == 0 then
                    a0 = mem64[stack + frame.c_irq]
                    invoke core_lock_release
                    r0 = 0
                    t0 = err.ERR_INVAL
                    if obj_off == t0 then
                        r1 = err.ERR_INVAL
                    else
                        r1 = err.ERR_FAULT
                    end
                    goto .done
                end

                addr @a0, futex_lock
                a1 = lt.LOCK_RANK_WAITQUEUE
                invoke lck.lock_take
                mem64[stack + frame.f_irq] = r0

                a0 := uva
                invoke uacc.uaccess_read_u32
                if r1 ~= err.OK then
                    addr @a0, futex_lock
                    a1 = mem64[stack + frame.f_irq]
                    a2 = lt.LOCK_RANK_WAITQUEUE
                    invoke lck.lock_release
                    a0 = mem64[stack + frame.c_irq]
                    invoke core_lock_release
                    r0 = 0
                    r1 = err.ERR_FAULT
                    goto .done
                end
                if r0:32 ~= exp:32 then
                    addr @a0, futex_lock
                    a1 = mem64[stack + frame.f_irq]
                    a2 = lt.LOCK_RANK_WAITQUEUE
                    invoke lck.lock_release
                    a0 = mem64[stack + frame.c_irq]
                    invoke core_lock_release
                    r0 = 0
                    r1 = err.ERR_AGAIN
                    goto .done
                end

                // Park current thread on (vmo_id, obj_off) under futex_lock(6) -> sched_lock(7)
                addr @a0, sched_lock
                a1 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_take
                mem64[stack + frame.s_irq] = r0

                t0:32 = mem32[cpu + tt.CpuLocal.cpu_id]
                addr @t1, cpu_cur_tid
                t0:32 = mem32[t1 + t0 * 4]
                mem64[stack + frame.tid_s] = t0
                invoke thread_slot
                mem64[t0 + st.ThreadObj.futex_vmo_id] = vmo_id
                mem64[t0 + st.ThreadObj.futex_off] = obj_off
                t1 = mem64[stack + frame.sp_id]
                mem64[t0 + st.ThreadObj.futex_space_id] = t1
                mem64[t0 + st.ThreadObj.wake_deadline] = dline
                t1 = err.ERR_AGAIN
                mem32[t0 + st.ThreadObj.futex_result] = t1:32
                t1 = st.THREAD_BLOCKED
                mem32[t0 + st.ThreadObj.state] = t1:32

                addr @a0, sched_lock
                a1 = mem64[stack + frame.s_irq]
                a2 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_release

                addr @a0, futex_lock
                a1 = mem64[stack + frame.f_irq]
                a2 = lt.LOCK_RANK_WAITQUEUE
                invoke lck.lock_release

                a0 = mem64[stack + frame.c_irq]
                invoke core_lock_release

                // Wake tickless BSP if a timed futex deadline was armed on an AP!
                if dline ~= 0 then
                    a0 := dline
                    invoke core_notify_deadline_armed
                end

                // Yield CPU until woken by futex_wake / timeout / vm_unmap!
                invoke core_sched_resched

                // Return wake result (sign-extended i32)
                t0 = mem64[stack + frame.tid_s]
                invoke thread_slot
                r1:32 = mem32[t0 + st.ThreadObj.futex_result]
                r1 = sext32(r1)
                r0 = 0
            .done:
            end
            ret
        end

    // core_sys_futex_wake(arg0=user_va, arg1=max_wake, cpu) -> (ret0=woken_count, ret1=err)
    align 4
    contract core_sys_futex_wake
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 192
        stack_net 0
    end
    core_sys_futex_wake:
        do
            let in_va @ abi.arg0, in_max @ abi.arg1
            let uva @ abi.s0, maxw @ abi.s1, vmo_id @ abi.s2, obj_off @ abi.s3, woken @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            t0 = in_va
            t0 &= 3
            if t0 ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(saved: u64, s_irq: u64, pidx_s: u64), align 16
                uva = in_va
                maxw = in_max
                woken = 0

                invoke core_cur_proc_idx
                mem64[stack + frame.pidx_s] = r0

                invoke core_lock_take
                mem64[stack + frame.saved] = r0

                t0 = mem64[stack + frame.pidx_s]
                invoke proc_slot
                a0:32 = mem32[t0 + st.ProcObj.vmspace_idx]
                if a0:32 >=u st.MAX_VMSPACES then
                    vmo_id = 0
                    obj_off = 0
                else
                    a1 := uva
                    invoke core_vm_resolve_futex_locked
                    vmo_id := r0
                    obj_off := r1
                end

                a0 = mem64[stack + frame.saved]
                invoke core_lock_release

                if vmo_id == 0 then
                    r0 = 0
                    t0 = err.ERR_INVAL
                    if obj_off == t0 then
                        r1 = err.ERR_INVAL
                    else
                        r1 = err.ERR_FAULT
                    end
                    goto .done
                end

                addr @a0, futex_lock
                a1 = lt.LOCK_RANK_WAITQUEUE
                invoke lck.lock_take
                mem64[stack + frame.saved] = r0

                addr @a0, sched_lock
                a1 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_take
                mem64[stack + frame.s_irq] = r0

                // uva (s0) is dead after VMA resolution: reuse as thread index across core_sched_wake_thread_locked!
                uva = 0
                while uva <u st.MAX_THREADS do
                    if woken >=u maxw then
                        goto .wake_done
                    end
                    t0 = uva
                    invoke thread_slot
                    t1:32 = mem32[t0 + st.ThreadObj.state]
                    if t1:32 == st.THREAD_BLOCKED then
                        t1 = mem64[t0 + st.ThreadObj.futex_vmo_id]
                        if t1 == vmo_id then
                            t1 = mem64[t0 + st.ThreadObj.futex_off]
                            if t1 == obj_off then
                                t1 = 0
                                mem64[t0 + st.ThreadObj.futex_vmo_id] = t1
                                mem64[t0 + st.ThreadObj.wake_deadline] = t1
                                t1 = err.OK
                                mem32[t0 + st.ThreadObj.futex_result] = t1:32
                                a0 := uva
                                invoke core_sched_wake_thread_locked
                                woken += 1
                            end
                        end
                    end
                    uva += 1
                end
            .wake_done:
                addr @a0, sched_lock
                a1 = mem64[stack + frame.s_irq]
                a2 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_release

                addr @a0, futex_lock
                a1 = mem64[stack + frame.saved]
                a2 = lt.LOCK_RANK_WAITQUEUE
                invoke lck.lock_release

                if woken ~= 0 then
                    a0 = CORE_RESCHED_VEC
                    invoke timer.timer_send_ipi_all_others
                end
                r0 := woken
                r1 = err.OK
            .done:
            end
            ret
        end

    // =========================================================================
    // M5 IPC Engine: Ports, Timers, Coalescing Bindings, ChannelEnd & ByteStream
    // Strict Lock Order: core_lock(1) -> ipc_lock(5) -> futex_lock(6) -> sched_lock(7) -> pmm_lock(8)
    // =========================================================================

    // core_port_wake_waiters_ipc_locked(arg0=port_idx, cpu) — caller holds ipc_lock(5)
    // Wakes all threads parked on port_idx (clamping sleeper Job vruntime) and broadcasts RESCHED IPI if any woke!
    align 4
    contract core_port_wake_waiters_ipc_locked
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    core_port_wake_waiters_ipc_locked:
        do
            let in_pi @ abi.arg0
            let pi @ abi.s0, saved @ abi.s1, ti @ abi.s2, woken @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                pi = in_pi
                pi += 1                                 // port_wait_idx = port_idx + 1
                woken = 0

                addr @a0, sched_lock
                a1 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_take
                saved := r0

                ti = 0
                while ti <u st.MAX_THREADS do
                    t0 = ti
                    invoke thread_slot
                    t1:32 = mem32[t0 + st.ThreadObj.state]
                    if t1:32 == st.THREAD_BLOCKED then
                        t1:32 = mem32[t0 + st.ThreadObj.port_wait_idx]
                        if t1:32 == pi:32 then
                            t1 = 0
                            mem32[t0 + st.ThreadObj.port_wait_idx] = t1:32
                            mem64[t0 + st.ThreadObj.wake_deadline] = t1
                            a0 := ti
                            invoke core_sched_wake_thread_locked
                            woken = 1
                        end
                    end
                    ti += 1
                end

                addr @a0, sched_lock
                a1 := saved
                a2 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_release

                if woken ~= 0 then
                    t0:32 = mem32[cpu + tt.CpuLocal.need_resched]
                    t0:32 += 1
                    mem32[cpu + tt.CpuLocal.need_resched] = t0:32
                    a0 = CORE_RESCHED_VEC
                    invoke timer.timer_send_ipi_all_others
                end
            end
            ret
        end

    // core_port_push_ev_ipc_locked(arg0=port_idx, arg1=ev_src_ptr, arg2=consume_resv) -> ret0=cq_slot_idx
    // Caller holds ipc_lock(5) and guarantees (cq_head - cq_tail) < cq_cap!
    align 4
    contract core_port_push_ev_ipc_locked
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 48
        stack_net 0
    end
    core_port_push_ev_ipc_locked:
        do
            let in_pidx @ abi.arg0, in_src @ abi.arg1, in_cr @ abi.arg2
            let pidx @ abi.s0, src @ abi.s1, cresv @ abi.s2, slot @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                pidx = in_pidx
                src = in_src
                cresv = in_cr

                t0 = pidx
                invoke port_ring_slot
                t1:32 = mem32[t0 + PortRingState.attached]
                if t1:32 ~= 0 then
                    // Mapped SPSC CQ ring mode: write 64B event at cq_page0_va + 128 + ((cq_head & mask) << 6)!
                    slot:32 = mem32[t0 + PortRingState.cq_head]
                    t1 = mem16[t0 + PortRingState.cq_mask]
                    a0 = slot
                    a0 &= t1
                    a0 <<= 6
                    a0 += ipc.PortRingHeader.SIZE
                    t1 = mem64[t0 + PortRingState.cq_page0_va]
                    a0 += t1
                    a1 := src
                    a2 = ipc.PortEvent.SIZE
                    invoke smem.copy

                    slot:32 += 1
                    t0 = pidx
                    invoke port_ring_slot
                    mem32[t0 + PortRingState.cq_head] = slot:32
                    invoke mmio.wmb
                    t1 = mem64[t0 + PortRingState.cq_page0_va]
                    mem32[t1 + ipc.PortRingHeader.head] = slot:32
                    t0 = pidx
                    invoke port_slot
                else
                    t0 = pidx
                    invoke port_slot
                    a0:32 = mem32[t0 + ipc.PortObj.cq_head]
                    a1:32 = mem32[t0 + ipc.PortObj.cq_cap]
                    invoke mod_u32
                    slot := r0

                    t0 = pidx
                    invoke port_slot
                    t1 = mem64[t0 + ipc.PortObj.cq_va]
                    a0 = slot
                    a0 <<= 6
                    a0 += t1
                    a1 := src
                    a2 = ipc.PortEvent.SIZE
                    invoke smem.copy

                    t0 = pidx
                    invoke port_slot
                    t1:32 = mem32[t0 + ipc.PortObj.cq_head]
                    t1:32 += 1
                    mem32[t0 + ipc.PortObj.cq_head] = t1:32
                end

                if cresv ~= 0 then
                    t1:32 = mem32[t0 + ipc.PortObj.cq_reserved]
                    if t1:32 ~= 0 then
                        t1:32 -= 1
                        mem32[t0 + ipc.PortObj.cq_reserved] = t1:32
                    end
                end
                r0 := slot
            end
            ret
        end

    // core_port_cq_check_ipc_locked(arg0=port_idx, arg1=need) -> ret0=OK, ERR_AGAIN, or ERR_INVAL
    // Unified CQ headroom check calling Hydro pilot `rmath.ring_validate_cq_tail` & `rmath.ring_cq_can_reserve`!
    align 4
    contract core_port_cq_check_ipc_locked
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 160
        stack_net 0
    end
    core_port_cq_check_ipc_locked:
        do
            let p @ abi.s0, pr @ abi.s1, need @ abi.s2, ut @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                need = a1
                t0 = a0
                invoke port_slot
                p := t0
                t0 = a0
                invoke port_ring_slot
                pr := t0

                t0:32 = mem32[pr + PortRingState.attached]
                if t0:32 ~= 0 then
                    t1 = mem64[pr + PortRingState.cq_page0_va]
                    ut:32 = mem32[t1 + ipc.PortRingHeader.tail]
                    invoke mmio.rmb
                    a0 := ut
                    a1:32 = mem32[pr + PortRingState.seen_cq_tail]
                    a2:32 = mem32[pr + PortRingState.cq_head]
                    invoke rmath.ring_validate_cq_tail
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    mem32[pr + PortRingState.seen_cq_tail] = ut:32
                    a0 := r0                            // in_flight
                    a1:32 = mem32[p + ipc.PortObj.cq_reserved]
                    a2 := need
                    a3 = mem16[pr + PortRingState.cq_cap]
                    invoke rmath.ring_cq_can_reserve
                    goto .done
                end

                // Copy-mode Port CQ headroom via Hydro `rmath.ring_cq_can_reserve`!
                a0:32 = mem32[p + ipc.PortObj.cq_head]
                a1:32 = mem32[p + ipc.PortObj.cq_tail]
                a0:32 -= a1:32
                a1:32 = mem32[p + ipc.PortObj.cq_reserved]
                a2 := need
                a3:32 = mem32[p + ipc.PortObj.cq_cap]
                invoke rmath.ring_cq_can_reserve
            .done:
            end
            ret
        end

    // core_console_poll_rx_ipc_locked(cpu) — caller holds ipc_lock(5); drains hardware UART RX into console_rx_buf & signals SIG_READABLE!
    align 4
    contract core_console_poll_rx_ipc_locked
        inputs    cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    core_console_poll_rx_ipc_locked:
        do
            let got @ abi.s0, bch @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                got = 0
            .rx_drain:
                invoke serial.try_read_byte
                if r1 == 0 then
                    goto .rx_done
                end
                bch := r0
                addr @t0, console_rx_head
                a0:32 = mem32[t0]
                addr @t1, console_rx_tail
                a1:32 = mem32[t1]
                a2 = a0
                a2 -= a1
                if a2 <u 256 then
                    a1 = a0
                    a1 &= 255
                    addr @t1, console_rx_buf
                    mem8[t1 + a1] = bch
                    a0:32 += 1
                    mem32[t0] = a0:32
                    got = 1
                end
                goto .rx_drain
            .rx_done:
                if got ~= 0 then
                    a0 = typ.OBJ_BYTE_STREAM
                    a1 = CONSOLE_STREAM_IDX
                    a2 = ipc.SIG_READABLE
                    invoke core_port_notify_ipc_locked
                end
            end
            ret
        end

    // core_port_notify_ipc_locked(arg0=target_kind, arg1=target_idx, arg2=sig_mask, cpu) — caller holds ipc_lock(5)
    align 4
    contract core_port_notify_ipc_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 224
        stack_net 0
    end
    core_port_notify_ipc_locked:
        do
            let in_k @ abi.arg0, in_idx @ abi.arg1, in_sig @ abi.arg2
            let tk @ abi.s0, tidx @ abi.s1, sig @ abi.s2, bi @ abi.s3, bptr @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ev: u8[64]), align 16
                tk = in_k
                tidx = in_idx
                sig = in_sig
                bi = 0
                while bi <u ipc.MAX_PORT_BINDS do
                    t0 = bi
                    invoke bind_slot
                    bptr := t0

                    t0:32 = mem32[bptr + ipc.PortBindRec.in_use]
                    if t0:32 == 0 then
                        goto .nb
                    end
                    t0 = mem16[bptr + ipc.PortBindRec.target_kind]
                    if t0 ~= tk then
                        goto .nb
                    end
                    t0 = mem16[bptr + ipc.PortBindRec.target_idx]
                    if t0 ~= tidx then
                        goto .nb
                    end
                    t0:32 = mem32[bptr + ipc.PortBindRec.signals]
                    t0 &= sig
                    if t0 == 0 then
                        goto .nb
                    end

                    // Matched binding! Coalesce if already enqueued, else convert pre-reserved credit into PORT_EV_READY!
                    t1:32 = mem32[bptr + ipc.PortBindRec.enqueued]
                    if t1:32 ~= 0 then
                        a1 := t0                        // preserve matched signals across port_slot
                        t0:32 = mem32[bptr + ipc.PortBindRec.port_idx]
                        invoke port_slot
                        a0 = mem64[t0 + ipc.PortObj.cq_va]
                        t0 := a1
                        a1:32 = mem32[bptr + ipc.PortBindRec.cq_slot_idx]
                        a1 <<= 6
                        a0 += a1
                        t1 = mem64[a0 + ipc.PortEvent.result0]
                        t1 |= t0
                        mem64[a0 + ipc.PortEvent.result0] = t1
                        t1 = mem16[a0 + ipc.PortEvent.flags]
                        t1 |= ipc.EV_F_COALESCED
                        a2 = t0
                        a2 &= ipc.SIG_PEER_CLOSED
                        if a2 ~= 0 then
                            t1 |= ipc.EV_F_PEER_CLOSED
                        end
                        mem16[a0 + ipc.PortEvent.flags] = t1
                    else
                        // Build 64B PORT_EV_READY on stack
                        addr_stack @a0, frame.ev
                        a1 = ipc.PortEvent.SIZE
                        invoke smem.zero
                        a1 := r0
                        t1 = mem64[bptr + ipc.PortBindRec.user_key]
                        mem64[a1 + ipc.PortEvent.user_key] = t1
                        t1 = ipc.PORT_EV_READY
                        mem16[a1 + ipc.PortEvent.kind] = t1
                        t1 = 0
                        a2 = t0
                        a2 &= ipc.SIG_PEER_CLOSED
                        if a2 ~= 0 then
                            t1 |= ipc.EV_F_PEER_CLOSED
                        end
                        mem16[a1 + ipc.PortEvent.flags] = t1
                        mem64[a1 + ipc.PortEvent.result0] = t0

                        a0:32 = mem32[bptr + ipc.PortBindRec.port_idx]
                        a2 = 1                          // consume binding's pre-reserved CQ credit!
                        invoke core_port_push_ev_ipc_locked
                        mem32[bptr + ipc.PortBindRec.cq_slot_idx] = r0:32
                        t1 = 1
                        mem32[bptr + ipc.PortBindRec.enqueued] = t1:32
                    end

                    a0:32 = mem32[bptr + ipc.PortBindRec.port_idx]
                    invoke core_port_wake_waiters_ipc_locked
                .nb:
                    bi += 1
                end
            end
            ret
        end

    // core_ipc_notify_locked(arg0=target_kind, arg1=target_idx, arg2=sig_mask, cpu)
    // Safe to call while holding core_lock(1) (acquires ipc_lock(5) -> sched_lock(7)).
    align 4
    contract core_ipc_notify_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 288
        stack_net 0
    end
    core_ipc_notify_locked:
        do
            let in_k @ abi.arg0, in_idx @ abi.arg1, in_sig @ abi.arg2
            let tk @ abi.s0, tidx @ abi.s1, sig @ abi.s2, saved @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                tk = in_k
                tidx = in_idx
                sig = in_sig

                invoke ipc_lock_take
                saved := r0

                a0 := tk
                a1 := tidx
                a2 := sig
                invoke core_port_notify_ipc_locked

                a0 := saved
                invoke ipc_lock_release
            end
            ret
        end

    // core_console_rx_irq(cpu) — serialized UART RX ISR handler:
    // Holds ipc_lock(5) across serial_ack_rx_irq + FIFO drain so PL011 IMSC=0/0x50
    // updates can never race across SMP cores and bytes drain immediately into RAM.
    align 4
    contract core_console_rx_irq
        inputs    cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 320
        stack_net 0
    end
    core_console_rx_irq:
        do
            let saved @ abi.s0
            let a0 @ abi.arg0, r0 @ abi.ret0

            frame save abi.lr, abi.s0, align 16
                invoke ipc_lock_take
                saved := r0

                invoke serial.serial_ack_rx_irq
                invoke core_console_poll_rx_ipc_locked

                a0 := saved
                invoke ipc_lock_release
            end
            ret
        end

    // core_port_post_timer_ev_ipc_locked(arg0=port_idx, arg1=user_key, arg2=req_id, arg3=status, arg4=result0, arg5=consume_resv, cpu)
    // Caller holds ipc_lock(5). Zeroes a 64B PortEvent, fills PORT_EV_TIMER fields, pushes to CQ & wakes waiters.
    align 4
    contract core_port_post_timer_ev_ipc_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 224
        stack_net 0
    end
    core_port_post_timer_ev_ipc_locked:
        do
            let in_pt @ abi.arg0, in_key @ abi.arg1, in_req @ abi.arg2, in_st @ abi.arg3, in_res0 @ abi.arg4, in_cr @ abi.arg5
            let pt @ abi.s0, key @ abi.s1, req @ abi.s2, st_v @ abi.s3, res0 @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(cr: u64, ev: u8[64]), align 16
                pt = in_pt
                key = in_key
                req = in_req
                st_v = in_st
                res0 = in_res0
                mem64[stack + frame.cr] = in_cr

                addr_stack @a0, frame.ev
                a1 = ipc.PortEvent.SIZE
                invoke smem.zero

                addr_stack @a1, frame.ev
                mem64[a1 + ipc.PortEvent.user_key] = key
                mem64[a1 + ipc.PortEvent.req_id] = req
                t0 = ipc.PORT_EV_TIMER
                mem16[a1 + ipc.PortEvent.kind] = t0
                mem32[a1 + ipc.PortEvent.status] = st_v:32
                mem64[a1 + ipc.PortEvent.result0] = res0

                a0 := pt
                a2 = mem64[stack + frame.cr]
                invoke core_port_push_ev_ipc_locked
                a0 := pt
                invoke core_port_wake_waiters_ipc_locked
            end
            ret
        end

    // core_ipc_poll_timers(arg0=now_ns, cpu) -> ret0=earliest_remaining_deadline_ns (or 0 if none armed)
    // Expires armed PortTimers under ipc_lock(5) BEFORE sched_lock(7) and returns earliest remaining deadline!
    align 4
    contract core_ipc_poll_timers
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 288
        stack_net 0
    end
    core_ipc_poll_timers:
        do
            let in_now @ abi.arg0
            let now @ abi.s0, saved @ abi.s1, ti @ abi.s2, tptr @ abi.s3, earliest @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                now = in_now
                earliest = 0

                invoke ipc_lock_take
                saved := r0

                ti = 0
                while ti <u ipc.MAX_PORT_TIMERS do
                    tptr = ti
                    movi @t0, ipc.PortTimerRec.SIZE
                    tptr *= t0
                    addr @t0, timers_pool
                    tptr += t0

                    t0:32 = mem32[tptr + ipc.PortTimerRec.in_use]
                    if t0:32 == 1 then
                        t0 = mem64[tptr + ipc.PortTimerRec.deadline_ns]
                        if now >=u t0 then
                            // Atomically claim timer (wins race vs port_cancel -> emits exactly 1 OK event!)
                            t1 = 0
                            mem32[tptr + ipc.PortTimerRec.in_use] = t1:32
                            a0:32 = mem32[tptr + ipc.PortTimerRec.port_idx]
                            a1 = mem64[tptr + ipc.PortTimerRec.user_key]
                            a2 = mem64[tptr + ipc.PortTimerRec.req_id]
                            a3 = err.OK
                            a4 := now
                            a5 = 1                      // consume timer's pre-reserved CQ credit!
                            invoke core_port_post_timer_ev_ipc_locked
                        else
                            if earliest == 0 then
                                earliest := t0
                            elseif t0 <u earliest then
                                earliest := t0
                            end
                        end
                    end
                    ti += 1
                end

                a0 := saved
                invoke ipc_lock_release
                r0 := earliest
            end
            ret
        end

    // ipc_clear_binds_for_obj_locked(arg0=target_kind, arg1=target_idx) — caller holds ipc_lock(5)
    // Clears all PortBindRec targeting (target_kind, target_idx) and refunds idle CQ credits.
    align 4
    contract ipc_clear_binds_for_obj_locked
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 32
        stack_net 0
    end
    ipc_clear_binds_for_obj_locked:
        do
            let in_k @ abi.arg0, in_idx @ abi.arg1
            let tk @ abi.s0, tidx @ abi.s1, bi @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                tk = in_k
                tidx = in_idx
                bi = 0
                while bi <u ipc.MAX_PORT_BINDS do
                    t0 = bi
                    invoke bind_slot
                    a1 := t0
                    a2:32 = mem32[a1 + ipc.PortBindRec.in_use]
                    if a2:32 ~= 0 then
                        a2 = mem16[a1 + ipc.PortBindRec.target_kind]
                        if a2 == tk then
                            a2 = mem16[a1 + ipc.PortBindRec.target_idx]
                            if a2 == tidx then
                                t0 = 0
                                mem32[a1 + ipc.PortBindRec.in_use] = t0:32
                                a2:32 = mem32[a1 + ipc.PortBindRec.enqueued]
                                mem32[a1 + ipc.PortBindRec.enqueued] = t0:32
                                mem32[a1 + ipc.PortBindRec.signals] = t0:32
                                if a2:32 == 0 then
                                    t0:32 = mem32[a1 + ipc.PortBindRec.port_idx]
                                    invoke port_slot
                                    t1:32 = mem32[t0 + ipc.PortObj.cq_reserved]
                                    if t1:32 ~= 0 then
                                        t1:32 -= 1
                                        mem32[t0 + ipc.PortObj.cq_reserved] = t1:32
                                    end
                                end
                            end
                        end
                    end
                    bi += 1
                end
            end
            ret
        end

    // core_obj_ref_ptr(arg0=obj_kind, arg1=obj_idx) -> (ret0=&ref_count or 0, ret1=needs_ipc_lock)
    align 4
    contract core_obj_ref_ptr
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 16
        stack_net 0
    end
    core_obj_ref_ptr:
        do
            let in_k @ abi.arg0, in_idx @ abi.arg1
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, align 16
                t0 := in_idx
                r1 = 0
                match in_k
                when typ.OBJ_PROC then
                    invoke proc_slot
                    r0 := t0
                    r0 += st.ProcObj.ref_count
                when typ.OBJ_JOB then
                    invoke job_slot
                    r0 := t0
                    r0 += st.JobObj.ref_count
                when typ.OBJ_VMSPACE then
                    invoke space_slot
                    r0 := t0
                    r0 += st.VmSpaceRec.ref_count
                when typ.OBJ_VMOBJ then
                    invoke vmo_slot
                    r0 := t0
                    r0 += st.VmObjRec.ref_count
                when typ.OBJ_PORT then
                    invoke port_slot
                    r0 := t0
                    r0 += ipc.PortObj.ref_count
                    r1 = 1
                when typ.OBJ_CHANNEL_END then
                    invoke chan_slot
                    r0 := t0
                    r0 += ipc.ChanEndRec.ref_count
                    r1 = 1
                when typ.OBJ_BYTE_STREAM then
                    if t0 >=u 2 then
                        invoke stream_slot
                        r0 := t0
                        r0 += ipc.StreamEndRec.ref_count
                        r1 = 1
                    else
                        r0 = 0
                    end
                else
                    r0 = 0
                end
            end
            ret
        end

    // core_obj_ref_inc_locked(arg0=obj_kind, arg1=obj_idx, cpu) — caller holds core_lock(1)
    align 4
    contract core_obj_ref_inc_locked
        inputs    abi.arg0, abi.arg1, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 384
        stack_net 0
    end
    core_obj_ref_inc_locked:
        do
            let in_k @ abi.arg0, in_idx @ abi.arg1
            let rptr @ abi.s0, saved @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, align 16
                if in_k == typ.OBJ_DEVICE then
                    goto .dev_inc
                end
                if in_k == typ.OBJ_DMABUF then
                .dev_inc:
                    addr @t0, dev_cb_ptr
                    t1 = mem64[t0]
                    if t1 ~= 0 then
                        t0 = mem64[t1 + 16]
                        if t0 ~= 0 then
                            a2 := in_idx
                            a1 := in_k
                            a0 = 0
                            invoke_ind @t0 // advise:contract lt.cb_dev_handle_fn
                        end
                    end
                    goto .done
                end
                invoke core_obj_ref_ptr
                if r0 ~= 0 then
                    rptr := r0
                    if r1 == 0 then
                        t0:32 = mem32[rptr]
                        t0:32 += 1
                        mem32[rptr] = t0:32
                    else
                        invoke ipc_lock_take
                        saved := r0
                        t0:32 = mem32[rptr]
                        t0:32 += 1
                        mem32[rptr] = t0:32
                        a0 := saved
                        invoke ipc_lock_release
                    end
                end
            .done:
            end
            ret
        end

    // core_ipc_reap_zero_refs_locked(cpu) — caller holds core_lock(1), NO ipc_lock held!
    // Non-recursive fixed-point teardown of all 0-ref Ports (unpinning slot-0 VmObjs too!),
    // 0-ref ByteStream pairs (freeing ring_va + uncharging Job), and 0-ref ChannelEnds
    // (draining unread ChanMsgSlots: freeing data_pa + ref-dec moved handles + freeing slots_va + uncharging Job).
    align 4
    contract core_ipc_reap_zero_refs_locked
        inputs    cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 416
        stack_net 0
    end
    core_ipc_reap_zero_refs_locked:
        do
            let idx @ abi.s0, prog @ abi.s1, saved @ abi.s2, aux0 @ abi.s3, aux1 @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(j_i: u64, ord: u64, pa0: u64, pa1: u64), align 16
                prog = 1
                while prog ~= 0 do
                    prog = 0

                    // ---- Pass A: Reap 0-ref Ports ----
                    idx = 0
                    while idx <u ipc.MAX_PORTS do
                        invoke ipc_lock_take
                        saved := r0

                        t0 = idx
                        invoke port_slot
                        t1:32 = mem32[t0 + ipc.PortObj.in_use]
                        if t1:32 == 1 then
                            t1:32 = mem32[t0 + ipc.PortObj.ref_count]
                            if t1:32 == 0 then
                                t1 = 0
                                mem32[t0 + ipc.PortObj.in_use] = t1:32
                                a0:32 = mem32[t0 + ipc.PortObj.owner_job_idx]
                                mem64[stack + frame.j_i] = a0
                                a0 = mem64[t0 + ipc.PortObj.cq_va]
                                movi @t1, typ.RUBY_HHDM_BASE
                                a0 -= t1
                                mem64[stack + frame.pa0] = a0
                                t1 = 0
                                mem64[t0 + ipc.PortObj.cq_va] = t1

                                // Wake any sleeper parked on this dying Port so it re-resolves -> ERR_BAD_HANDLE!
                                a0 := idx
                                invoke core_port_wake_waiters_ipc_locked

                                // Clear all PortBindRec & PortTimerRec targeting this Port
                                a0 = 0
                                while a0 <u ipc.MAX_PORT_BINDS do
                                    t0 = a0
                                    invoke bind_slot
                                    a2:32 = mem32[t0 + ipc.PortBindRec.in_use]
                                    if a2:32 ~= 0 then
                                        a2:32 = mem32[t0 + ipc.PortBindRec.port_idx]
                                        if a2:32 == idx:32 then
                                            t1 = 0
                                            mem32[t0 + ipc.PortBindRec.in_use] = t1:32
                                        end
                                    end
                                    a0 += 1
                                end
                                a0 = 0
                                t1 = 0
                                while a0 <u ipc.MAX_PORT_TIMERS do
                                    a1 = a0
                                    movi @a2, ipc.PortTimerRec.SIZE
                                    a1 *= a2
                                    addr @a2, timers_pool
                                    a1 += a2
                                    a2:32 = mem32[a1 + ipc.PortTimerRec.in_use]
                                    if a2:32 ~= 0 then
                                        a2:32 = mem32[a1 + ipc.PortTimerRec.port_idx]
                                        if a2:32 == idx:32 then
                                            mem32[a1 + ipc.PortTimerRec.in_use] = t1:32
                                        end
                                    end
                                    a0 += 1
                                end

                                // Detach attached SPSC rings using explicit `attached` boolean (works even when vmo_idx == 0!)
                                t0 = idx
                                invoke port_ring_slot
                                aux0:32 = mem32[t0 + PortRingState.attached]
                                if aux0:32 ~= 0 then
                                    a0:32 = mem32[t0 + PortRingState.sq_vmo_idx]
                                    mem64[stack + frame.ord] = a0
                                    a0:32 = mem32[t0 + PortRingState.cq_vmo_idx]
                                    mem64[stack + frame.pa1] = a0
                                    a0 := t0
                                    a1 = PortRingState.SIZE
                                    invoke smem.zero
                                end

                                a0 := saved
                                invoke ipc_lock_release

                                // Unpin SQ & CQ VmObjs (including slot 0!) under core_lock(1)
                                if aux0:32 ~= 0 then
                                    a1 = 0
                                    while a1 <u 2 do
                                        if a1 == 0 then
                                            t0 = mem64[stack + frame.ord]
                                        else
                                            t0 = mem64[stack + frame.pa1]
                                        end
                                        if t0 <u st.MAX_VMOBJS then
                                            invoke vmo_slot
                                            a0 = mem16[t0 + st.VmObjRec.flags]
                                            a0 &= ~mm.VMO_F_RING_PINNED
                                            mem16[t0 + st.VmObjRec.flags] = a0
                                            a0:32 = mem32[t0 + st.VmObjRec.write_maps]
                                            if a0:32 ~= 0 then
                                                a0:32 -= 1
                                                mem32[t0 + st.VmObjRec.write_maps] = a0:32
                                            end
                                            a0:32 = mem32[t0 + st.VmObjRec.ref_count]
                                            if a0:32 ~= 0 then
                                                a0:32 -= 1
                                                mem32[t0 + st.VmObjRec.ref_count] = a0:32
                                            end
                                        end
                                        a1 += 1
                                    end
                                end
                                a0 = mem64[stack + frame.pa0]
                                if a0 ~= 0 then
                                    a1 = 0
                                    invoke pmm.pmm_free_order
                                end
                                a0 = mem64[stack + frame.j_i]
                                a1 = typ.PAGE_SIZE
                                invoke core_job_uncharge_locked
                                prog = 1
                                goto .next_port
                            end
                        end
                        a0 := saved
                        invoke ipc_lock_release
                    .next_port:
                        idx += 1
                    end

                    // ---- Pass B: Reap 0-ref ByteStream pairs (pair 1..MAX_STREAM_PAIRS-1) ----
                    idx = 1
                    while idx <u ipc.MAX_STREAM_PAIRS do
                        invoke ipc_lock_take
                        saved := r0

                        a0 = idx
                        a0 <<= 1
                        t0 := a0
                        invoke stream_slot
                        aux0 := t0                      // e0 *StreamEndRec
                        t1:32 = mem32[aux0 + ipc.StreamEndRec.in_use]
                        if t1:32 == 1 then
                            t1:32 = mem32[aux0 + ipc.StreamEndRec.ref_count]
                            if t1:32 == 0 then
                                a1 = a0
                                a1 += 1
                                t0 := a1
                                invoke stream_slot
                                aux1 := t0              // e1 *StreamEndRec
                                t1:32 = mem32[aux1 + ipc.StreamEndRec.ref_count]
                                if t1:32 == 0 then
                                    a2:32 = mem32[aux0 + ipc.StreamEndRec.owner_job_idx]
                                    mem64[stack + frame.j_i] = a2
                                    a2:32 = mem32[aux0 + ipc.StreamEndRec.ring_order]
                                    mem64[stack + frame.ord] = a2
                                    movi @t1, typ.RUBY_HHDM_BASE
                                    a2 = mem64[aux0 + ipc.StreamEndRec.ring_va]
                                    if a2 ~= 0 then
                                        a2 -= t1
                                    end
                                    mem64[stack + frame.pa0] = a2
                                    a2 = mem64[aux1 + ipc.StreamEndRec.ring_va]
                                    if a2 ~= 0 then
                                        a2 -= t1
                                    end
                                    mem64[stack + frame.pa1] = a2
                                    t1 = 0
                                    mem32[aux0 + ipc.StreamEndRec.in_use] = t1:32
                                    mem32[aux1 + ipc.StreamEndRec.in_use] = t1:32
                                    mem64[aux0 + ipc.StreamEndRec.ring_va] = t1
                                    mem64[aux1 + ipc.StreamEndRec.ring_va] = t1
                                    a1 := a0
                                    a0 = typ.OBJ_BYTE_STREAM
                                    invoke ipc_clear_binds_for_obj_locked
                                    a1 = idx
                                    a1 <<= 1
                                    a1 += 1
                                    a0 = typ.OBJ_BYTE_STREAM
                                    invoke ipc_clear_binds_for_obj_locked

                                    a0 := saved
                                    invoke ipc_lock_release

                                    a0 = mem64[stack + frame.pa0]
                                    if a0 ~= 0 then
                                        a1 = mem64[stack + frame.ord]
                                        invoke pmm.pmm_free_order
                                    end
                                    a0 = mem64[stack + frame.pa1]
                                    if a0 ~= 0 then
                                        a1 = mem64[stack + frame.ord]
                                        invoke pmm.pmm_free_order
                                    end
                                    // Uncharge 2 * (4096 << ord) from owning Job!
                                    a1 = typ.PAGE_SIZE
                                    t0 = mem64[stack + frame.ord]
                                    if_arch x86
                                        mov rcx, @t0
                                        shl @a1, cl
                                    elseif_arch aarch64
                                        lsl @a1, @a1, @t0
                                    end
                                    a1 <<= 1
                                    a0 = mem64[stack + frame.j_i]
                                    invoke core_job_uncharge_locked
                                    prog = 1
                                    goto .next_stream
                                end
                            end
                        end
                        a0 := saved
                        invoke ipc_lock_release
                    .next_stream:
                        idx += 1
                    end

                    // ---- Pass C: Drain unread ChanMsgSlots on ANY 0-ref ChannelEnd (frees data_pa + ref-decs h_meta[]) ----
                    idx = 0
                    while idx <u ipc.MAX_CHAN_PAIRS * 2 do
                        t0 = idx
                        invoke chan_slot
                        aux0 := t0
                        t1:32 = mem32[aux0 + ipc.ChanEndRec.in_use]
                        if t1:32 == 1 then
                            t1:32 = mem32[aux0 + ipc.ChanEndRec.ref_count]
                            if t1:32 == 0 then
                                a0:32 = mem32[aux0 + ipc.ChanEndRec.tail]
                                a1:32 = mem32[aux0 + ipc.ChanEndRec.head]
                                if a0:32 ~= a1:32 then
                                    // Compute head unread ChanMsgSlot pointer (exclusive under core_lock since ref_count==0!)
                                    a1:32 = mem32[aux0 + ipc.ChanEndRec.max_msgs]
                                    invoke mod_u32
                                    movi @t1, ipc.ChanMsgSlot.SIZE
                                    r0 *= t1
                                    aux1 = mem64[aux0 + ipc.ChanEndRec.slots_va]
                                    aux1 += r0          // aux1 = *ChanMsgSlot

                                    // Free payload data_pa (if any)
                                    a0 = mem64[aux1 + ipc.ChanMsgSlot.data_pa]
                                    if a0 ~= 0 then
                                        t1 = 0
                                        mem64[aux1 + ipc.ChanMsgSlot.data_pa] = t1
                                        a1 = 0
                                        invoke pmm.pmm_free_order
                                    end

                                    // Decrement ref_count on every moved handle in h_meta[0..handles_len-1] (non-recursive!)
                                    a0:32 = mem32[aux1 + ipc.ChanMsgSlot.handles_len]
                                    mem64[stack + frame.ord] = a0
                                    t1 = 0
                                    mem64[stack + frame.pa1] = t1
                                    while t1 <u a0 do
                                        t0 = aux1
                                        t0 += ipc.ChanMsgSlot.h_meta
                                        t0 = mem64[t0 + t1 * 8]
                                        mem64[stack + frame.pa0] = t0
                                        a0 = t0
                                        a0 &= 0xffff    // obj_kind
                                        a1 = t0
                                        a1 >>= 16
                                        a1 &= 0xffff    // obj_idx
                                        if a0 == typ.OBJ_DEVICE then
                                            goto .reap_dev_h
                                        end
                                        if a0 == typ.OBJ_DMABUF then
                                        .reap_dev_h:
                                            // ONLY core_lock(1) held (NO ipc_lock(5)!): strict 1 -> 2 lock order!
                                            addr @t0, dev_cb_ptr
                                            t1 = mem64[t0]
                                            if t1 ~= 0 then
                                                t0 = mem64[t1 + 16]
                                                if t0 ~= 0 then
                                                    a2 := a1
                                                    a1 := a0
                                                    a0 = 1
                                                    invoke_ind @t0 // advise:contract lt.cb_dev_handle_fn
                                                    a1 = r0
                                                    a1 >>= 32
                                                    a0 := r0
                                                    movi @t1, 0xffffffff
                                                    a0 &= t1
                                                    if a0 <u st.MAX_VMOBJS then
                                                        t0 := a0
                                                        invoke vmo_slot
                                                        if a1 ~= 0 then
                                                            t1:32 = mem32[t0 + st.VmObjRec.write_maps]
                                                            if t1:32 ~= 0 then
                                                                t1:32 -= 1
                                                                mem32[t0 + st.VmObjRec.write_maps] = t1:32
                                                            end
                                                        end
                                                        t1:32 = mem32[t0 + st.VmObjRec.ref_count]
                                                        if t1:32 ~= 0 then
                                                            t1:32 -= 1
                                                            mem32[t0 + st.VmObjRec.ref_count] = t1:32
                                                        end
                                                    end
                                                end
                                            end
                                            goto .reap_next_h
                                        end
                                        invoke core_obj_ref_ptr
                                        if r0 ~= 0 then
                                            if r1 == 0 then
                                                t0:32 = mem32[r0]
                                                if t0:32 ~= 0 then
                                                    t0:32 -= 1
                                                    mem32[r0] = t0:32
                                                end
                                            else
                                                mem64[stack + frame.j_i] = r0
                                                invoke ipc_lock_take
                                                saved := r0
                                                r0 = mem64[stack + frame.j_i]
                                                t0:32 = mem32[r0]
                                                if t0:32 ~= 0 then
                                                    t0:32 -= 1
                                                    mem32[r0] = t0:32
                                                    if t0:32 == 0 then
                                                        t0 = mem64[stack + frame.pa0]
                                                        a0 = t0
                                                        a0 &= 0xffff
                                                        a1 = t0
                                                        a1 >>= 16
                                                        a1 &= 0xffff
                                                        if a0 == typ.OBJ_CHANNEL_END then
                                                            a1 ^= 1
                                                            t0 := a1
                                                            invoke chan_slot
                                                            t1:32 = mem32[t0 + ipc.ChanEndRec.ref_count]
                                                            if t1:32 ~= 0 then
                                                                t1 = 1
                                                                mem32[t0 + ipc.ChanEndRec.peer_closed] = t1:32
                                                                a2 = ipc.SIG_PEER_CLOSED | ipc.SIG_READABLE
                                                                invoke core_port_notify_ipc_locked
                                                            end
                                                            a0 = typ.OBJ_CHANNEL_END
                                                            a1 = mem64[stack + frame.pa0]
                                                            a1 >>= 16
                                                            a1 &= 0xffff
                                                            invoke ipc_clear_binds_for_obj_locked
                                                        elseif a0 == typ.OBJ_BYTE_STREAM then
                                                            a1 ^= 1
                                                            t0 := a1
                                                            invoke stream_slot
                                                            t1:32 = mem32[t0 + ipc.StreamEndRec.ref_count]
                                                            if t1:32 ~= 0 then
                                                                t1 = 1
                                                                mem32[t0 + ipc.StreamEndRec.peer_closed] = t1:32
                                                                a2 = ipc.SIG_PEER_CLOSED | ipc.SIG_READABLE | ipc.SIG_WRITABLE
                                                                invoke core_port_notify_ipc_locked
                                                            end
                                                            a0 = typ.OBJ_BYTE_STREAM
                                                            a1 = mem64[stack + frame.pa0]
                                                            a1 >>= 16
                                                            a1 &= 0xffff
                                                            invoke ipc_clear_binds_for_obj_locked
                                                        end
                                                    end
                                                end
                                                a0 := saved
                                                invoke ipc_lock_release
                                            end
                                        end
                                    .reap_next_h:
                                        t1 = mem64[stack + frame.pa1]
                                        t1 += 1
                                        mem64[stack + frame.pa1] = t1
                                        a0 = mem64[stack + frame.ord]
                                    end

                                    // Advance tail under ipc_lock(5)
                                    invoke ipc_lock_take
                                    saved := r0
                                    t1:32 = mem32[aux0 + ipc.ChanEndRec.tail]
                                    t1:32 += 1
                                    mem32[aux0 + ipc.ChanEndRec.tail] = t1:32
                                    a0 := saved
                                    invoke ipc_lock_release
                                    prog = 1
                                end
                            end
                        end
                        idx += 1
                    end

                    // ---- Pass D: Reap 0-ref ChannelEnd pairs whose queues are empty ----
                    idx = 0
                    while idx <u ipc.MAX_CHAN_PAIRS do
                        invoke ipc_lock_take
                        saved := r0

                        a0 = idx
                        a0 <<= 1
                        t0 := a0
                        invoke chan_slot
                        aux0 := t0
                        t1:32 = mem32[aux0 + ipc.ChanEndRec.in_use]
                        if t1:32 == 1 then
                            t1:32 = mem32[aux0 + ipc.ChanEndRec.ref_count]
                            if t1:32 == 0 then
                                a1 = a0
                                a1 += 1
                                t0 := a1
                                invoke chan_slot
                                aux1 := t0
                                t1:32 = mem32[aux1 + ipc.ChanEndRec.ref_count]
                                if t1:32 == 0 then
                                    a2:32 = mem32[aux0 + ipc.ChanEndRec.tail]
                                    a3:32 = mem32[aux0 + ipc.ChanEndRec.head]
                                    if a2:32 == a3:32 then
                                        a2:32 = mem32[aux1 + ipc.ChanEndRec.tail]
                                        a3:32 = mem32[aux1 + ipc.ChanEndRec.head]
                                        if a2:32 == a3:32 then
                                            a2:32 = mem32[aux0 + ipc.ChanEndRec.owner_job_idx]
                                            mem64[stack + frame.j_i] = a2
                                            a2:32 = mem32[aux0 + ipc.ChanEndRec.slots_order]
                                            mem64[stack + frame.ord] = a2
                                            movi @t1, typ.RUBY_HHDM_BASE
                                            a2 = mem64[aux0 + ipc.ChanEndRec.slots_va]
                                            if a2 ~= 0 then
                                                a2 -= t1
                                            end
                                            mem64[stack + frame.pa0] = a2
                                            a2 = mem64[aux1 + ipc.ChanEndRec.slots_va]
                                            if a2 ~= 0 then
                                                a2 -= t1
                                            end
                                            mem64[stack + frame.pa1] = a2
                                            t1 = 0
                                            mem32[aux0 + ipc.ChanEndRec.in_use] = t1:32
                                            mem32[aux1 + ipc.ChanEndRec.in_use] = t1:32
                                            mem64[aux0 + ipc.ChanEndRec.slots_va] = t1
                                            mem64[aux1 + ipc.ChanEndRec.slots_va] = t1
                                            a1 := a0
                                            a0 = typ.OBJ_CHANNEL_END
                                            invoke ipc_clear_binds_for_obj_locked
                                            a1 = idx
                                            a1 <<= 1
                                            a1 += 1
                                            a0 = typ.OBJ_CHANNEL_END
                                            invoke ipc_clear_binds_for_obj_locked

                                            a0 := saved
                                            invoke ipc_lock_release

                                            a0 = mem64[stack + frame.pa0]
                                            if a0 ~= 0 then
                                                a1 = mem64[stack + frame.ord]
                                                invoke pmm.pmm_free_order
                                            end
                                            a0 = mem64[stack + frame.pa1]
                                            if a0 ~= 0 then
                                                a1 = mem64[stack + frame.ord]
                                                invoke pmm.pmm_free_order
                                            end
                                            a1 = typ.PAGE_SIZE
                                            t0 = mem64[stack + frame.ord]
                                            if_arch x86
                                                mov rcx, @t0
                                                shl @a1, cl
                                            elseif_arch aarch64
                                                lsl @a1, @a1, @t0
                                            end
                                            a1 <<= 1
                                            a0 = mem64[stack + frame.j_i]
                                            invoke core_job_uncharge_locked
                                            prog = 1
                                            goto .next_chan
                                        end
                                    end
                                end
                            end
                        end
                        a0 := saved
                        invoke ipc_lock_release
                    .next_chan:
                        idx += 1
                    end
                end
            end
            ret
        end

    // core_obj_ref_dec_locked(arg0=obj_kind, arg1=obj_idx, arg2=abrupt, cpu) — caller holds core_lock(1)
    // On last handle drop for ChannelEnd / ByteStream, sets peer.peer_closed = 1 (and aborted = 1 if abrupt!)
    // and runs non-recursive core_ipc_reap_zero_refs_locked to free PMM pages, moved handles, and Job quota!
    align 4
    contract core_obj_ref_dec_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 416
        stack_net 0
    end
    core_obj_ref_dec_locked:
        do
            let in_k @ abi.arg0, in_idx @ abi.arg1, in_ab @ abi.arg2
            let ok @ abi.s0, oidx @ abi.s1, saved @ abi.s2, ab @ abi.s3, need_reap @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                ok = in_k
                oidx = in_idx
                ab = in_ab
                need_reap = 0

                if ok == typ.OBJ_DEVICE then
                    goto .dev_dec
                end
                if ok == typ.OBJ_DMABUF then
                .dev_dec:
                    addr @t0, dev_cb_ptr
                    t1 = mem64[t0]
                    if t1 ~= 0 then
                        t0 = mem64[t1 + 16]
                        if t0 ~= 0 then
                            a0 = 1
                            a1 := ok
                            a2 := oidx
                            invoke_ind @t0 // advise:contract lt.cb_dev_handle_fn
                            a1 = r0
                            a1 >>= 32
                            a0 := r0
                            movi @t1, 0xffffffff
                            a0 &= t1
                            if a0 <u st.MAX_VMOBJS then
                                t0 := a0
                                invoke vmo_slot
                                if a1 ~= 0 then
                                    t1:32 = mem32[t0 + st.VmObjRec.write_maps]
                                    if t1:32 ~= 0 then
                                        t1:32 -= 1
                                        mem32[t0 + st.VmObjRec.write_maps] = t1:32
                                    end
                                end
                                t1:32 = mem32[t0 + st.VmObjRec.ref_count]
                                if t1:32 ~= 0 then
                                    t1:32 -= 1
                                    mem32[t0 + st.VmObjRec.ref_count] = t1:32
                                end
                            end
                        end
                    end
                    goto .done
                end

                invoke core_obj_ref_ptr
                if r0 == 0 then
                    goto .done
                end
                if r1 == 0 then
                    // Fast path: core_lock-owned objects (Proc, Job, VmSpace, VmObj); actual destruction deferred to reaper!
                    t1:32 = mem32[r0]
                    if t1:32 ~= 0 then
                        t1:32 -= 1
                        mem32[r0] = t1:32
                    end
                    goto .done
                end

                invoke ipc_lock_take
                saved := r0

                match ok
                when typ.OBJ_PORT then
                    t0 = oidx
                    invoke port_slot
                    t1:32 = mem32[t0 + ipc.PortObj.ref_count]
                    if t1:32 ~= 0 then
                        t1:32 -= 1
                        mem32[t0 + ipc.PortObj.ref_count] = t1:32
                        if t1:32 == 0 then
                            need_reap = 1
                        end
                    end
                when typ.OBJ_CHANNEL_END, typ.OBJ_BYTE_STREAM then
                    t0 = oidx
                    if ok == typ.OBJ_CHANNEL_END then
                        invoke chan_slot
                    else
                        invoke stream_slot
                    end
                    t1:32 = mem32[t0 + ipc.ChanEndRec.ref_count]
                    if t1:32 ~= 0 then
                        t1:32 -= 1
                        mem32[t0 + ipc.ChanEndRec.ref_count] = t1:32
                        if t1:32 == 0 then
                            a1 = oidx
                            a1 ^= 1
                            t0 := a1
                            if ok == typ.OBJ_CHANNEL_END then
                                invoke chan_slot
                            else
                                invoke stream_slot
                            end
                            t1:32 = mem32[t0 + ipc.ChanEndRec.ref_count]
                            if t1:32 == 0 then
                                need_reap = 1
                            else
                                t1 = 1
                                if ok == typ.OBJ_CHANNEL_END then
                                    mem32[t0 + ipc.ChanEndRec.peer_closed] = t1:32
                                    a2 = ipc.SIG_PEER_CLOSED | ipc.SIG_READABLE
                                    need_reap = 1       // drain unread queue on dead end immediately!
                                else
                                    mem32[t0 + ipc.StreamEndRec.peer_closed] = t1:32
                                    if ab ~= 0 then
                                        t1:32 = mem32[t0 + ipc.StreamEndRec.shut_flags]
                                        t1:32 |= ipc.STREAM_ABORT
                                        mem32[t0 + ipc.StreamEndRec.shut_flags] = t1:32
                                    end
                                    a2 = ipc.SIG_PEER_CLOSED | ipc.SIG_READABLE | ipc.SIG_WRITABLE
                                end
                                a0 := ok
                                invoke core_port_notify_ipc_locked
                            end
                            a0 := ok
                            a1 := oidx
                            invoke ipc_clear_binds_for_obj_locked
                        end
                    end
                end

                a0 := saved
                invoke ipc_lock_release
            .done:
                t0 := need_reap
            end
            if t0 ~= 0 then
                tail_invoke core_ipc_reap_zero_refs_locked
            end
            ret
        end

    // core_proc_close_all_handles_locked(arg0=proc_idx, arg1=abrupt, cpu) — caller holds core_lock(1)
    align 4
    contract core_proc_close_all_handles_locked
        inputs    abi.arg0, abi.arg1, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 480
        stack_net 0
    end
    core_proc_close_all_handles_locked:
        do
            let in_p @ abi.arg0, in_ab @ abi.arg1
            let pidx @ abi.s0, slot @ abi.s1, ab @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                pidx = in_p
                ab = in_ab
                slot = 0
                while slot <u st.MAX_HANDLES_PER_PROC do
                    a0 := pidx
                    a1 := slot
                    invoke handle_slot_ptr
                    t1 := r0
                    a0 = mem16[t1 + st.HandleEntry.obj_kind]
                    if a0 ~= 0 then
                        a1 = mem16[t1 + st.HandleEntry.obj_idx]
                        t0 = 0
                        mem16[t1 + st.HandleEntry.obj_kind] = t0
                        a2 := ab
                        invoke core_obj_ref_dec_locked
                    end
                    slot += 1
                end
            end
            ret
        end

    // ---- Port Syscalls (0x30..0x35) ----

    // core_sys_port_create(arg0=job_h, arg1=cq_cap, arg2=flags, cpu) -> (ret0=port_h, ret1=err)
    align 4
    contract core_sys_port_create
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 544
        stack_net 0
    end
    core_sys_port_create:
        do
            let in_jh @ abi.arg0, in_cap @ abi.arg1, in_flg @ abi.arg2
            let jh @ abi.s0, cap @ abi.s1, pidx @ abi.s2, saved @ abi.s3, out_h @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if in_flg ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if in_cap == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if in_cap >u ipc.PORT_MAX_CQ then
                r0 = 0
                r1 = err.ERR_RANGE
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(jidx: u64, pt_i: u64, cq_pa: u64, res: u64, ipc_sv: u64), align 16
                jh = in_jh
                cap = in_cap
                out_h = 0
                a0 := jh
                a1 = typ.OBJ_JOB
                a2 = 0
                addr_stack @a3, frame.ipc_sv
                invoke core_lock_resolve_cur
                if r1 ~= err.OK then
                    goto .done
                end
                pidx := t0
                saved = mem64[stack + frame.ipc_sv]
                mem64[stack + frame.jidx] = r0

                // Charge 4 KiB CQ page to Job & allocate zeroed PMM page (allow_reserve = 0!)
                a0 := r0
                a1 = typ.PAGE_SIZE
                invoke core_job_charge_locked
                if r0 ~= err.OK then
                    mem64[stack + frame.res] = r0
                    goto .rel
                end
                a0 = 0
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    a0 = mem64[stack + frame.jidx]
                    a1 = typ.PAGE_SIZE
                    invoke core_job_uncharge_locked
                    t0 = err.ERR_OOM
                    mem64[stack + frame.res] = t0
                    goto .rel
                end
                mem64[stack + frame.cq_pa] = r0

                // Find free PortObj slot under ipc_lock(5)
                invoke ipc_lock_take
                mem64[stack + frame.ipc_sv] = r0

                a0 = 0
                while a0 <u ipc.MAX_PORTS do
                    t0 = a0
                    invoke port_slot
                    a2:32 = mem32[t0 + ipc.PortObj.in_use]
                    if a2:32 == 0 then
                        goto .got_pt
                    end
                    a0 += 1
                end
                // Pool exhausted -> unlock ipc_lock, rollback PMM + Job charge!
                a0 = mem64[stack + frame.ipc_sv]
                invoke ipc_lock_release
                a0 = mem64[stack + frame.cq_pa]
                a1 = 0
                invoke pmm.pmm_free_order
                a0 = mem64[stack + frame.jidx]
                a1 = typ.PAGE_SIZE
                invoke core_job_uncharge_locked
                t0 = err.ERR_QUOTA
                mem64[stack + frame.res] = t0
                goto .rel

            .got_pt:
                mem64[stack + frame.pt_i] = a0
                addr @a2, core_next_id
                a3 = mem64[a2]
                a3 += 1
                mem64[a2] = a3
                mem64[t0 + ipc.PortObj.id] = a3
                a2 = 1
                mem32[t0 + ipc.PortObj.in_use] = a2:32
                a2 = mem64[stack + frame.jidx]
                mem32[t0 + ipc.PortObj.owner_job_idx] = a2:32
                mem32[t0 + ipc.PortObj.cq_cap] = cap:32
                a2 = 0
                mem32[t0 + ipc.PortObj.cq_head] = a2:32
                mem32[t0 + ipc.PortObj.cq_tail] = a2:32
                mem32[t0 + ipc.PortObj.cq_reserved] = a2:32
                mem32[t0 + ipc.PortObj.waiter_count] = a2:32
                movi @a2, typ.RUBY_HHDM_BASE
                a3 = mem64[stack + frame.cq_pa]
                a2 += a3
                mem64[t0 + ipc.PortObj.cq_va] = a2
                a2 = 1
                mem64[t0 + ipc.PortObj.next_req_id] = a2
                mem32[t0 + ipc.PortObj.ref_count] = a2:32
                // Zero parallel PortRingState[pt_i]
                t0 = mem64[stack + frame.pt_i]
                invoke port_ring_slot
                a0 := t0
                a1 = PortRingState.SIZE
                invoke smem.zero

                a0 = mem64[stack + frame.ipc_sv]
                invoke ipc_lock_release

                a0 := pidx
                a1 = typ.OBJ_PORT
                a2 = mem64[stack + frame.pt_i]
                movi @a3, typ.RIGHT_ALL
                invoke core_handle_alloc_locked
                out_h := r0
                mem64[stack + frame.res] = r1
                if r1 ~= err.OK then
                    // Roll back newly created PortObj + CQ page + Job charge on handle table exhaustion!
                    a0 = typ.OBJ_PORT
                    a1 = mem64[stack + frame.pt_i]
                    a2 = 0
                    invoke core_obj_ref_dec_locked
                end

            .rel:
                a0 := saved
                invoke core_lock_release
                r0 := out_h
                r1 = mem64[stack + frame.res]
            .done:
            end
            ret
        end

    // core_sys_port_bind(arg0=port_h, arg1=target_h, arg2=signals, arg3=user_key, arg4=flags, cpu) -> (ret0=0, ret1=err)
    // flags=0: atomic reserve + register + live level sample so exit-before-bind / data-before-bind is NEVER missed (B4 #1)!
    // flags=PORT_BIND_UNBIND (requires signals==0): idempotently removes matching bindings & refunds idle CQ credits!
    align 4
    contract core_sys_port_bind
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 464
        stack_net 0
    end
    core_sys_port_bind:
        do
            let in_ph @ abi.arg0, in_th @ abi.arg1, in_sig @ abi.arg2, in_key @ abi.arg3, in_flg @ abi.arg4
            let pidx @ abi.s0, pt_i @ abi.s1, tk @ abi.s2, tidx @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if in_flg == 0 then
                if in_sig == 0 then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    ret
                end
            elseif in_flg == ipc.PORT_BIND_UNBIND then
                if in_sig ~= 0 then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    ret
                end
            else
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ph_s: u64, th_s: u64, sig_s: u64, key_s: u64, flg_s: u64, ipc_s: u64, res: u64), align 16
                mem64[stack + frame.ph_s] = in_ph
                mem64[stack + frame.th_s] = in_th
                mem64[stack + frame.sig_s] = in_sig
                mem64[stack + frame.key_s] = in_key
                mem64[stack + frame.flg_s] = in_flg

                invoke core_cur_proc_idx
                pidx := r0

                invoke core_lock_take
                saved := r0

                a0 := pidx
                a1 = mem64[stack + frame.ph_s]
                a2 = typ.OBJ_PORT
                a3 = typ.RIGHT_WRITE
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.res] = r1
                    goto .rel_core
                end
                pt_i := r0

                a0 := pidx
                a1 = mem64[stack + frame.th_s]
                a2 = 0
                a3 = typ.RIGHT_WAIT
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.res] = r1
                    goto .rel_core
                end
                tidx := r0

                a0 := pidx
                a1 = mem64[stack + frame.th_s]
                a1 &= 0xffff
                invoke handle_slot_ptr
                tk = mem16[r0 + st.HandleEntry.obj_kind]

                // Acquire ipc_lock(5) while STILL holding core_lock(1) for atomic bind/unbind + level sample!
                invoke ipc_lock_take
                mem64[stack + frame.ipc_s] = r0

                // PORT_BIND_UNBIND: idempotently remove every matching PortBindRec and refund idle CQ credits!
                a0 = mem64[stack + frame.flg_s]
                if a0 == ipc.PORT_BIND_UNBIND then
                    a2 = 0
                    while a2 <u ipc.MAX_PORT_BINDS do
                        t0 = a2
                        invoke bind_slot
                        a0 := t0
                        a1:32 = mem32[a0 + ipc.PortBindRec.in_use]
                        if a1:32 ~= 0 then
                            a1:32 = mem32[a0 + ipc.PortBindRec.port_idx]
                            if a1:32 == pt_i:32 then
                                a1 = mem16[a0 + ipc.PortBindRec.target_kind]
                                if a1 == tk then
                                    a1 = mem16[a0 + ipc.PortBindRec.target_idx]
                                    if a1 == tidx then
                                        t0 = 0
                                        mem32[a0 + ipc.PortBindRec.in_use] = t0:32
                                        a1:32 = mem32[a0 + ipc.PortBindRec.enqueued]
                                        mem32[a0 + ipc.PortBindRec.enqueued] = t0:32
                                        mem32[a0 + ipc.PortBindRec.signals] = t0:32
                                        if a1:32 == 0 then
                                            t0 = pt_i
                                            invoke port_slot
                                            t1:32 = mem32[t0 + ipc.PortObj.cq_reserved]
                                            if t1:32 ~= 0 then
                                                t1:32 -= 1
                                                mem32[t0 + ipc.PortObj.cq_reserved] = t1:32
                                            end
                                        end
                                    end
                                end
                            end
                        end
                        a2 += 1
                    end
                    t0 = err.OK
                    mem64[stack + frame.res] = t0
                    goto .rel_ipc
                end

                // Reserve 1 CQ credit upfront (B4 #3: zero-drop admission; ring-aware!)
                a0 := pt_i
                a1 = 1
                invoke core_port_cq_check_ipc_locked
                if r0 ~= err.OK then
                    mem64[stack + frame.res] = r0
                    goto .rel_ipc
                end
                t0 = pt_i
                invoke port_slot

                // Find free PortBindRec slot
                a2 = 0
                while a2 <u ipc.MAX_PORT_BINDS do
                    a3 := t0
                    t0 = a2
                    invoke bind_slot
                    a0 := t0
                    t0 := a3
                    a1:32 = mem32[a0 + ipc.PortBindRec.in_use]
                    if a1:32 == 0 then
                        goto .got_b
                    end
                    a2 += 1
                end
                t0 = err.ERR_QUOTA
                mem64[stack + frame.res] = t0
                goto .rel_ipc

            .got_b:
                // Commit reservation + register binding
                a1:32 = mem32[t0 + ipc.PortObj.cq_reserved]
                a1:32 += 1
                mem32[t0 + ipc.PortObj.cq_reserved] = a1:32

                mem32[a0 + ipc.PortBindRec.port_idx] = pt_i:32
                mem16[a0 + ipc.PortBindRec.target_kind] = tk
                mem16[a0 + ipc.PortBindRec.target_idx] = tidx
                a1 = mem64[stack + frame.sig_s]
                mem32[a0 + ipc.PortBindRec.signals] = a1:32
                a1 = mem64[stack + frame.key_s]
                mem64[a0 + ipc.PortBindRec.user_key] = a1
                a1 = 0
                mem32[a0 + ipc.PortBindRec.enqueued] = a1:32
                mem32[a0 + ipc.PortBindRec.pending_mask] = a1:32
                a1 = 1
                mem32[a0 + ipc.PortBindRec.in_use] = a1:32

                // Atomic live level-check under core_lock(1) + ipc_lock(5)!
                a2 = 0                                  // live_sig_mask
                match tk
                when typ.OBJ_PROC then
                    t0 = tidx
                    invoke proc_slot
                    t1:32 = mem32[t0 + st.ProcObj.state]
                    match t1
                    when st.PROC_EXITED, st.PROC_FAULTED then
                        a2 |= ipc.SIG_PROC_TERMINATED
                    end
                when typ.OBJ_CHANNEL_END then
                    t0 = tidx
                    invoke chan_slot
                    a0:32 = mem32[t0 + ipc.ChanEndRec.head]
                    a1:32 = mem32[t0 + ipc.ChanEndRec.tail]
                    if a0:32 ~= a1:32 then
                        a2 |= ipc.SIG_READABLE
                    end
                    a0:32 = mem32[t0 + ipc.ChanEndRec.peer_closed]
                    if a0:32 ~= 0 then
                        a2 |= ipc.SIG_PEER_CLOSED
                    else
                        // Check peer writable room
                        t0 = tidx
                        t0 ^= 1
                        invoke chan_slot
                        a0:32 = mem32[t0 + ipc.ChanEndRec.head]
                        a1:32 = mem32[t0 + ipc.ChanEndRec.tail]
                        a0 -= a1
                        a1:32 = mem32[t0 + ipc.ChanEndRec.max_msgs]
                        if a0 <u a1 then
                            a2 |= ipc.SIG_WRITABLE
                        end
                    end
                when typ.OBJ_BYTE_STREAM then
                    if tidx == CONSOLE_STREAM_IDX then
                        invoke core_console_poll_rx_ipc_locked
                        a2 = ipc.SIG_WRITABLE
                        addr @t0, console_rx_head
                        a0:32 = mem32[t0]
                        addr @t0, console_rx_tail
                        a1:32 = mem32[t0]
                        if a0:32 ~= a1:32 then
                            a2 |= ipc.SIG_READABLE
                        end
                    elseif tidx >=u 2 then
                        t0 = tidx
                        invoke stream_slot
                        a0:32 = mem32[t0 + ipc.StreamEndRec.head]
                        a1:32 = mem32[t0 + ipc.StreamEndRec.tail]
                        if a0:32 ~= a1:32 then
                            a2 |= ipc.SIG_READABLE
                        end
                        a0:32 = mem32[t0 + ipc.StreamEndRec.peer_closed]
                        if a0:32 ~= 0 then
                            t1 = ipc.SIG_PEER_CLOSED | ipc.SIG_READABLE
                            a2 |= t1
                        else
                            t0 = tidx
                            t0 ^= 1
                            invoke stream_slot
                            a0:32 = mem32[t0 + ipc.StreamEndRec.head]
                            a1:32 = mem32[t0 + ipc.StreamEndRec.tail]
                            a0 -= a1
                            a1:32 = mem32[t0 + ipc.StreamEndRec.cap_bytes]
                            if a0 <u a1 then
                                a2 |= ipc.SIG_WRITABLE
                            end
                            a0:32 = mem32[t0 + ipc.StreamEndRec.shut_flags]
                            a1 = a0
                            t1 = ipc.STREAM_SHUT_WR | ipc.STREAM_ABORT
                            a1 &= t1
                            if a1 ~= 0 then
                                t1 = ipc.SIG_PEER_CLOSED | ipc.SIG_READABLE
                                a2 |= t1
                            end
                        end
                    end
                end

                if a2 ~= 0 then
                    a0 := tk
                    a1 := tidx
                    invoke core_port_notify_ipc_locked
                end
                t0 = err.OK
                mem64[stack + frame.res] = t0

            .rel_ipc:
                a0 = mem64[stack + frame.ipc_s]
                invoke ipc_lock_release
            .rel_core:
                a0 := saved
                invoke core_lock_release
                r0 = 0
                r1 = mem64[stack + frame.res]
            end
            ret
        end

    // core_sys_port_timer(arg0=port_h, arg1=deadline_ns, arg2=user_key, arg3=flags, cpu) -> (ret0=req_id, ret1=err)
    // Reserves 1 CQ credit upfront (returns ERR_AGAIN if Port saturated!), allocates unique req_id.
    align 4
    contract core_sys_port_timer
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 576
        stack_net 0
    end
    core_sys_port_timer:
        do
            let in_ph @ abi.arg0, in_dl @ abi.arg1, in_key @ abi.arg2, in_flg @ abi.arg3
            let ph @ abi.s0, dline @ abi.s1, key @ abi.s2, pt_i @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            if in_flg ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(req_s: u64, res: u64, now_s: u64, armed_s: u64), align 16
                ph = in_ph
                dline = in_dl
                key = in_key
                t0 = 0
                mem64[stack + frame.req_s] = t0
                mem64[stack + frame.armed_s] = t0

                invoke timer.timer_now_ns
                mem64[stack + frame.now_s] = r0

                a0 := ph
                a1 = typ.OBJ_PORT
                a2 = typ.RIGHT_WRITE
                invoke core_handle_resolve_pin_cur
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                pt_i := r0

                // Acquire ipc_lock(5): check CQ headroom (queued + reserved < cap) & arm or immediately fire!
                invoke ipc_lock_take
                saved := r0

                a0 := pt_i
                a1 = 1
                invoke core_port_cq_check_ipc_locked
                if r0 ~= err.OK then
                    mem64[stack + frame.res] = r0
                    goto .rel_ipc
                end
                t0 = pt_i
                invoke port_slot

                // Allocate unique nonzero req_id on this Port
                a2 = mem64[t0 + ipc.PortObj.next_req_id]
                a3 = a2
                a3 += 1
                if a3 == 0 then
                    a3 = 1
                end
                mem64[t0 + ipc.PortObj.next_req_id] = a3
                mem64[stack + frame.req_s] = a2

                // If deadline already elapsed, emit PORT_EV_TIMER immediately (no timer slot needed)!
                a4 = mem64[stack + frame.now_s]
                if a4 >=u dline then
                    a0 := pt_i
                    a1 := key
                    a3 = err.OK
                    a5 = 0                              // direct push (didn't increment cq_reserved)
                    invoke core_port_post_timer_ev_ipc_locked
                    t0 = err.OK
                    mem64[stack + frame.res] = t0
                    goto .rel_ipc
                end

                // Reserve 1 CQ credit & allocate PortTimerRec slot
                a0 = 0
                while a0 <u ipc.MAX_PORT_TIMERS do
                    a1 = a0
                    movi @a3, ipc.PortTimerRec.SIZE
                    a1 *= a3
                    addr @a3, timers_pool
                    a1 += a3
                    a3:32 = mem32[a1 + ipc.PortTimerRec.in_use]
                    if a3:32 == 0 then
                        goto .got_tmr
                    end
                    a0 += 1
                end
                t0 = err.ERR_QUOTA
                mem64[stack + frame.res] = t0
                t0 = 0
                mem64[stack + frame.req_s] = t0
                goto .rel_ipc

            .got_tmr:
                a3:32 = mem32[t0 + ipc.PortObj.cq_reserved]
                a3:32 += 1
                mem32[t0 + ipc.PortObj.cq_reserved] = a3:32

                mem32[a1 + ipc.PortTimerRec.port_idx] = pt_i:32
                mem64[a1 + ipc.PortTimerRec.req_id] = a2
                mem64[a1 + ipc.PortTimerRec.user_key] = key
                mem64[a1 + ipc.PortTimerRec.deadline_ns] = dline
                a3 = 1
                mem32[a1 + ipc.PortTimerRec.in_use] = a3:32
                mem64[stack + frame.armed_s] = a3
                t0 = err.OK
                mem64[stack + frame.res] = t0

            .rel_ipc:
                a0 := saved
                invoke ipc_lock_release
                a0 = typ.OBJ_PORT
                a1 := pt_i
                invoke core_obj_unpin_cur
                t0 = mem64[stack + frame.armed_s]
                if t0 ~= 0 then
                    a0 := dline
                    invoke core_notify_deadline_armed
                end
                r0 = mem64[stack + frame.req_s]
                r1 = mem64[stack + frame.res]
            .done:
            end
            ret
        end

    // core_sys_port_cancel(arg0=port_h, arg1=req_id, arg2=flags, cpu) -> (ret0=0, ret1=OK or ERR_NOT_FOUND)
    // Races cleanly under ipc_lock(5) with core_ipc_poll_timers -> guarantees EXACTLY ONE terminal PortEvent (B4 #2)!
    align 4
    contract core_sys_port_cancel
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 576
        stack_net 0
    end
    core_sys_port_cancel:
        do
            let in_ph @ abi.arg0, in_req @ abi.arg1, in_flg @ abi.arg2
            let ph @ abi.s0, req @ abi.s1, pt_i @ abi.s2, saved @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if in_flg ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if in_req == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                ph = in_ph
                req = in_req

                a0 := ph
                a1 = typ.OBJ_PORT
                a2 = typ.RIGHT_WRITE
                invoke core_handle_resolve_pin_cur
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                pt_i := r0

                invoke ipc_lock_take
                saved := r0

                res = err.ERR_NOT_FOUND
                a0 = 0
                while a0 <u ipc.MAX_PORT_TIMERS do
                    t0 = a0
                    movi @t1, ipc.PortTimerRec.SIZE
                    t0 *= t1
                    addr @t1, timers_pool
                    t0 += t1
                    t1:32 = mem32[t0 + ipc.PortTimerRec.in_use]
                    if t1:32 == 1 then
                        t1:32 = mem32[t0 + ipc.PortTimerRec.port_idx]
                        if t1:32 == pt_i:32 then
                            t1 = mem64[t0 + ipc.PortTimerRec.req_id]
                            if t1 == req then
                                // Cancel won! Claim timer & push single ERR_CANCELED PortEvent consuming its credit!
                                t1 = 0
                                mem32[t0 + ipc.PortTimerRec.in_use] = t1:32
                                a0 := pt_i
                                a1 = mem64[t0 + ipc.PortTimerRec.user_key]
                                a2 := req
                                a3 = err.ERR_CANCELED
                                a4 = 0
                                a5 = 1                  // consume pre-reserved credit!
                                invoke core_port_post_timer_ev_ipc_locked
                                res = err.OK
                                goto .rel_ipc
                            end
                        end
                    end
                    a0 += 1
                end

            .rel_ipc:
                a0 := saved
                invoke ipc_lock_release
                a0 = typ.OBJ_PORT
                a1 := pt_i
                invoke core_obj_unpin_cur

                if res == err.OK then
                    a0 = CORE_RESCHED_VEC
                    invoke timer.timer_send_ipi_all_others
                end
                r0 = 0
                r1 := res
            .done:
            end
            ret
        end

    // core_sys_port_ring_attach(arg0=port_h, arg1=sq_vmo_h, arg2=cq_vmo_h, arg3=flags, cpu) -> (ret0=0, ret1=err)
    // Spec 05 §5.2: Attaches hardened 1-page (32-entry) SPSC SQ/CQ VmObj rings to Port; snapshots geometry privately!
    align 4
    contract core_sys_port_ring_attach
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 320
        stack_net 0
    end
    core_sys_port_ring_attach:
        do
            let in_ph @ abi.arg0, in_sqh @ abi.arg1, in_cqh @ abi.arg2, in_flg @ abi.arg3
            let pidx @ abi.s0, pt_i @ abi.s1, sq_i @ abi.s2, cq_i @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if in_flg ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ph: u64, sqh: u64, cqh: u64, c_irq: u64, i_irq: u64, sq_va: u64, cq_va: u64), align 16
                mem64[stack + frame.ph] = in_ph
                mem64[stack + frame.sqh] = in_sqh
                mem64[stack + frame.cqh] = in_cqh

                invoke core_lock_take
                mem64[stack + frame.c_irq] = r0

                invoke core_cur_proc_idx
                pidx := r0

                // 1. Resolve port_h (RIGHT_CONTROL), sq_vmo_h (R|W), cq_vmo_h (R|W)
                a0 := pidx
                a1 = mem64[stack + frame.ph]
                a2 = typ.OBJ_PORT
                movi @a3, typ.RIGHT_CONTROL
                invoke core_handle_resolve_locked
                pt_i := r0
                res := r1
                if res ~= err.OK then
                    goto .rel_core
                end
                a0 := pidx
                a1 = mem64[stack + frame.sqh]
                a2 = typ.OBJ_VMOBJ
                a3 = typ.RIGHT_READ | typ.RIGHT_WRITE
                invoke core_handle_resolve_locked
                sq_i := r0
                res := r1
                if res ~= err.OK then
                    goto .rel_core
                end
                a0 := pidx
                a1 = mem64[stack + frame.cqh]
                a2 = typ.OBJ_VMOBJ
                a3 = typ.RIGHT_READ | typ.RIGHT_WRITE
                invoke core_handle_resolve_locked
                cq_i := r0
                res := r1
                if res ~= err.OK then
                    goto .rel_core
                end
                if sq_i == cq_i then
                    res = err.ERR_INVAL
                    goto .rel_core
                end

                // 2. Validate both VmObjs: anon, >= 4096 B, unsealed, not already ring-pinned!
                a0 = 0
                while a0 <u 2 do
                    if a0 == 0 then
                        t0 = sq_i
                    else
                        t0 = cq_i
                    end
                    invoke vmo_slot
                    a1 = mem16[t0 + st.VmObjRec.kind]
                    if a1 ~= mm.VMO_KIND_ANON then
                        goto .err_inval_core
                    end
                    a1 = mem64[t0 + st.VmObjRec.page_count]
                    if a1 == 0 then
                        goto .err_inval_core
                    end
                    a1 = mem16[t0 + st.VmObjRec.flags]
                    a2 = a1
                    a2 &= mm.VMO_F_SEALED_EXEC | mm.VMO_F_SEALED_RO
                    if a2 ~= 0 then
                        goto .err_inval_core
                    end
                    a2 = a1
                    a2 &= mm.VMO_F_RING_PINNED
                    if a2 ~= 0 then
                        res = err.ERR_BUSY
                        goto .rel_core
                    end
                    a1 = mem64[t0 + st.VmObjRec.pages_pa_va]
                    a1 = mem64[a1]                      // page 0 PA
                    movi @t1, typ.RUBY_HHDM_BASE
                    a1 += t1
                    if a0 == 0 then
                        mem64[stack + frame.sq_va] = a1
                    else
                        mem64[stack + frame.cq_va] = a1
                    end
                    a0 += 1
                end

                // 3. Acquire ipc_lock(5): check Port clean (unattached, cap==32, empty CQ, 0 reserved, 0 binds, 0 waiters)
                invoke ipc_lock_take
                mem64[stack + frame.i_irq] = r0

                t0 = pt_i
                invoke port_ring_slot
                a3 := t0                                // a3 = &port_rings_pool[pt_i]
                t0 = pt_i
                invoke port_slot                        // t0 = &ports_pool[pt_i]

                a0:32 = mem32[a3 + PortRingState.attached]
                if a0:32 ~= 0 then
                    goto .err_busy_ipc
                end
                a0:32 = mem32[t0 + ipc.PortObj.cq_cap]
                if a0:32 ~= ipc.PORT_RING_CAP then
                    res = err.ERR_INVAL
                    goto .rel_ipc
                end
                a0:32 = mem32[t0 + ipc.PortObj.cq_head]
                a1:32 = mem32[t0 + ipc.PortObj.cq_tail]
                if a0:32 ~= a1:32 then
                    goto .err_busy_ipc
                end
                a0:32 = mem32[t0 + ipc.PortObj.cq_reserved]
                if a0:32 ~= 0 then
                    goto .err_busy_ipc
                end
                // Reject if any active PortBindRec targets this Port
                a0 = 0
                while a0 <u ipc.MAX_PORT_BINDS do
                    t0 = a0
                    invoke bind_slot
                    a2:32 = mem32[t0 + ipc.PortBindRec.in_use]
                    if a2:32 ~= 0 then
                        a2:32 = mem32[t0 + ipc.PortBindRec.port_idx]
                        if a2:32 == pt_i:32 then
                            goto .err_busy_ipc
                        end
                    end
                    a0 += 1
                end
                // Reject if any thread is parked on this Port
                a0 = 1
                a2 = pt_i
                a2 += 1
                while a0 <u st.MAX_THREADS do
                    t0 = a0
                    invoke thread_slot
                    t1:32 = mem32[t0 + st.ThreadObj.port_wait_idx]
                    if t1:32 == a2:32 then
                        goto .err_busy_ipc
                    end
                    a0 += 1
                end

                // 4. Commit: pin both VmObjs (kernel-writer lease blocks vmobj_seal_exec & double-attach!)
                a5 = 0
                while a5 <u 2 do
                    if a5 == 0 then
                        t0 = sq_i
                        a0 = mem64[stack + frame.sq_va]
                    else
                        t0 = cq_i
                        a0 = mem64[stack + frame.cq_va]
                    end
                    invoke vmo_slot
                    a2 = mem16[t0 + st.VmObjRec.flags]
                    a2 |= mm.VMO_F_RING_PINNED
                    mem16[t0 + st.VmObjRec.flags] = a2
                    a2:32 = mem32[t0 + st.VmObjRec.write_maps]
                    a2:32 += 1
                    mem32[t0 + st.VmObjRec.write_maps] = a2:32
                    a2:32 = mem32[t0 + st.VmObjRec.ref_count]
                    a2:32 += 1
                    mem32[t0 + st.VmObjRec.ref_count] = a2:32

                    // Zero & initialize 128-byte PortRingHeader in page 0
                    a1 = ipc.PortRingHeader.SIZE
                    invoke smem.zero
                    t1 = ipc.PORT_RING_MASK
                    mem32[r0 + ipc.PortRingHeader.ring_mask] = t1:32
                    t1 = 64
                    mem32[r0 + ipc.PortRingHeader.entry_size] = t1:32
                    movi @t1, ipc.PORT_RING_MAGIC
                    mem32[r0 + ipc.PortRingHeader.magic] = t1:32
                    t1 = ipc.PORT_RING_VERSION
                    mem32[r0 + ipc.PortRingHeader.version] = t1:32
                    a5 += 1
                end

                // Snapshot immutable geometry & monotonic ProcObj.id into kernel-private PortRingState!
                t0 = pt_i
                invoke port_ring_slot
                a0 := t0
                a1 = PortRingState.SIZE
                invoke smem.zero
                a3 := r0
                t1 = 1
                mem32[a3 + PortRingState.attached] = t1:32
                t0 = pidx
                invoke proc_slot
                t1 = mem64[t0 + st.ProcObj.id]
                mem64[a3 + PortRingState.sq_owner_proc_id] = t1
                t1 = ipc.PORT_RING_CAP
                mem16[a3 + PortRingState.sq_cap] = t1
                mem16[a3 + PortRingState.cq_cap] = t1
                t1 = ipc.PORT_RING_MASK
                mem16[a3 + PortRingState.sq_mask] = t1
                mem16[a3 + PortRingState.cq_mask] = t1
                mem32[a3 + PortRingState.sq_vmo_idx] = sq_i:32
                mem32[a3 + PortRingState.cq_vmo_idx] = cq_i:32
                t1 = mem64[stack + frame.sq_va]
                mem64[a3 + PortRingState.sq_page0_va] = t1
                t1 = mem64[stack + frame.cq_va]
                mem64[a3 + PortRingState.cq_page0_va] = t1
                res = err.OK
                goto .rel_ipc

            .err_busy_ipc:
                res = err.ERR_BUSY
            .rel_ipc:
                a0 = mem64[stack + frame.i_irq]
                invoke ipc_lock_release
                goto .rel_core

            .err_inval_core:
                res = err.ERR_INVAL
            .rel_core:
                a0 = mem64[stack + frame.c_irq]
                invoke core_lock_release
                r0 = 0
                r1 := res
            end
            ret
        end

    // core_sys_port_wait(arg0=port_h, arg1=out_ptr, arg2=max_events, arg3=deadline_ns, cpu) -> (ret0=drained, ret1=err)
    // Race-free blocking predicate loop: re-resolves & pins Port handle on every wakeup (zero close/recycle UAF!),
    // drains copy-mode events atomically under ipc_lock(5) (zero multi-waiter dup race & zero lost events on ERR_FAULT!),
    // and drops temporary pin before parking (zero refcount leak if waiter is killed!).
    align 4
if_arch aarch64
    contract core_sys_port_wait
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
        stack_max 832
        stack_net 0
    end
elseif_arch x86
    contract core_sys_port_wait
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 832
        stack_net 0
    end
end
    core_sys_port_wait:
        do
            let in_ph @ abi.arg0, in_out @ abi.arg1, in_max @ abi.arg2, in_dl @ abi.arg3
            let out_va @ abi.s0, max_ev @ abi.s1, dline @ abi.s2, pt_i @ abi.s3, drained @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ph_s: u64, saved: u64, s_irq: u64, res: u64, slot_s: u64, ev: u8[64]), align 16
                mem64[stack + frame.ph_s] = in_ph
                out_va = in_out
                max_ev = in_max
                if max_ev >u ipc.PORT_MAX_CQ then
                    max_ev = ipc.PORT_MAX_CQ
                end
                dline = in_dl
                drained = 0

            .pw_loop:
                // Poll any elapsed timers & device RX queues before checking CQ!
                invoke timer.timer_now_ns
                a0 := r0
                invoke core_ipc_poll_timers
                invoke core_call_dev_poll

                // Re-resolve & pin Port handle on EVERY loop iteration (immune to handle close/slot recycle across sleep!)
                a0 = mem64[stack + frame.ph_s]
                a1 = typ.OBJ_PORT
                a2 = typ.RIGHT_WAIT
                invoke core_handle_resolve_pin_cur
                if r1 ~= err.OK then
                    if drained ~= 0 then
                        r0 := drained
                        r1 = err.OK
                    else
                        r0 = 0
                    end
                    goto .done
                end
                pt_i := r0

                invoke ipc_lock_take
                mem64[stack + frame.saved] = r0

                // Single Active Drain Mode check (Spec 05 §5.2): attached CQ ring vs copy-mode!
                t0 = pt_i
                invoke port_ring_slot
                a0:32 = mem32[t0 + PortRingState.attached]
                if a0:32 ~= 0 then
                    if out_va ~= 0 then
                        t0 = err.ERR_BUSY
                        goto .pw_err_rel
                    end
                    if max_ev ~= 0 then
                        t0 = err.ERR_INVAL
                        goto .pw_err_rel
                    end
                    t1 = mem64[t0 + PortRingState.cq_page0_va]
                    a0:32 = mem32[t1 + ipc.PortRingHeader.tail]
                    invoke mmio.rmb
                    mem64[stack + frame.slot_s] = a0    // save user_cq_tail
                    a1:32 = mem32[t0 + PortRingState.seen_cq_tail]
                    a2:32 = mem32[t0 + PortRingState.cq_head]
                    invoke rmath.ring_validate_cq_tail
                    if r1 ~= err.OK then
                        t0 = err.ERR_INVAL
                        goto .pw_err_rel
                    end
                    mem64[stack + frame.res] = r0       // save avail BEFORE overwriting a0 (x0 on arm64!)
                    t0 = pt_i
                    invoke port_ring_slot
                    a0 = mem64[stack + frame.slot_s]
                    mem32[t0 + PortRingState.seen_cq_tail] = a0:32
                    t0 = mem64[stack + frame.res]
                    if t0 ~= 0 then
                        a0 = mem64[stack + frame.saved]
                        invoke ipc_lock_release
                        a0 = typ.OBJ_PORT
                        a1 := pt_i
                        invoke core_obj_unpin_cur
                        r0 = mem64[stack + frame.res]
                        r1 = err.OK
                        goto .done
                    end
                    goto .pw_empty_check
                end
                if out_va == 0 then
                    t0 = err.ERR_INVAL
                    goto .pw_err_rel
                end
                if max_ev == 0 then
                    t0 = err.ERR_INVAL
                .pw_err_rel:
                    mem64[stack + frame.res] = t0
                    a0 = mem64[stack + frame.saved]
                    invoke ipc_lock_release
                    a0 = typ.OBJ_PORT
                    a1 := pt_i
                    invoke core_obj_unpin_cur
                    r0 = 0
                    r1 = mem64[stack + frame.res]
                    goto .done
                end

                // Copy-mode atomic drain under ipc_lock(5): snapshot -> copy_to_user -> advance cq_tail atomically!
                // Eliminates multi-waiter duplicate-event race AND preserves all events on ERR_FAULT!
                t0 = err.OK
                mem64[stack + frame.res] = t0
                while drained <u max_ev do
                    t0 = pt_i
                    invoke port_slot
                    a0:32 = mem32[t0 + ipc.PortObj.cq_head]
                    a1:32 = mem32[t0 + ipc.PortObj.cq_tail]
                    if a0:32 == a1:32 then
                        break
                    end
                    a0 := a1
                    a1:32 = mem32[t0 + ipc.PortObj.cq_cap]
                    invoke mod_u32
                    mem64[stack + frame.slot_s] = r0
                    t0 = pt_i
                    invoke port_slot
                    a1 = mem64[stack + frame.slot_s]
                    a1 <<= 6
                    t0 = mem64[t0 + ipc.PortObj.cq_va]
                    a1 += t0                            // src = &cq[slot]
                    addr_stack @a0, frame.ev
                    a2 = ipc.PortEvent.SIZE
                    invoke smem.copy

                    a0 = drained
                    a0 <<= 6
                    a0 += out_va
                    addr_stack @a1, frame.ev
                    a2 = 64
                    invoke uacc.copy_to_user
                    if r0 ~= err.OK then
                        t0 = err.ERR_FAULT
                        mem64[stack + frame.res] = t0
                        break
                    end

                    // Copyout succeeded -> atomically advance cq_tail & restore persistent binding reservation if PORT_EV_READY!
                    t0 = pt_i
                    invoke port_slot
                    a1:32 = mem32[t0 + ipc.PortObj.cq_tail]
                    a1:32 += 1
                    mem32[t0 + ipc.PortObj.cq_tail] = a1:32

                    addr_stack @a2, frame.ev
                    a3 = mem16[a2 + ipc.PortEvent.kind]
                    if a3 == ipc.PORT_EV_READY then
                        a0 = 0
                        while a0 <u ipc.MAX_PORT_BINDS do
                            a1 := t0
                            t0 = a0
                            invoke bind_slot
                            a2 := t0
                            t0 := a1
                            a3:32 = mem32[a2 + ipc.PortBindRec.in_use]
                            if a3:32 ~= 0 then
                                a3:32 = mem32[a2 + ipc.PortBindRec.enqueued]
                                if a3:32 ~= 0 then
                                    a3:32 = mem32[a2 + ipc.PortBindRec.port_idx]
                                    if a3:32 == pt_i:32 then
                                        a3:32 = mem32[a2 + ipc.PortBindRec.cq_slot_idx]
                                        t1 = mem64[stack + frame.slot_s]
                                        if a3:32 == t1:32 then
                                            t1 = 0
                                            mem32[a2 + ipc.PortBindRec.enqueued] = t1:32
                                            t1:32 = mem32[t0 + ipc.PortObj.cq_reserved]
                                            t1:32 += 1
                                            mem32[t0 + ipc.PortObj.cq_reserved] = t1:32
                                            break
                                        end
                                    end
                                end
                            end
                            a0 += 1
                        end
                    end
                    drained += 1
                end

                // If we drained >= 1 event OR hit ERR_FAULT on first event, unlock, unpin, and return!
                t0 = mem64[stack + frame.res]
                if drained ~= 0 then
                    a0 = mem64[stack + frame.saved]
                    invoke ipc_lock_release
                    a0 = typ.OBJ_PORT
                    a1 := pt_i
                    invoke core_obj_unpin_cur
                    r0 := drained
                    r1 = err.OK
                    goto .done
                end
                if t0 ~= err.OK then
                    a0 = mem64[stack + frame.saved]
                    invoke ipc_lock_release
                    a0 = typ.OBJ_PORT
                    a1 := pt_i
                    invoke core_obj_unpin_cur
                    r0 = 0
                    r1 = mem64[stack + frame.res]
                    goto .done
                end

                // CQ empty: check deadline expiry (deadline_ns == 0 -> infinite)
            .pw_empty_check:
                if dline ~= 0 then
                    invoke timer.timer_now_ns
                    if r0 >=u dline then
                        a0 = mem64[stack + frame.saved]
                        invoke ipc_lock_release
                        a0 = typ.OBJ_PORT
                        a1 := pt_i
                        invoke core_obj_unpin_cur
                        r0 = 0
                        r1 = err.ERR_TIMED_OUT
                        goto .done
                    end
                end

                // Drop temporary pin under ipc_lock(5) BEFORE parking so a killed waiter NEVER leaks PortObj.ref_count!
                // If ref_count <= 1, all user handles were already closed -> tear down cleanly via unpin & return ERR_BAD_HANDLE!
                t0 = pt_i
                invoke port_slot
                a0:32 = mem32[t0 + ipc.PortObj.ref_count]
                if a0:32 <=u 1 then
                    a0 = mem64[stack + frame.saved]
                    invoke ipc_lock_release
                    a0 = typ.OBJ_PORT
                    a1 := pt_i
                    invoke core_obj_unpin_cur
                    r0 = 0
                    r1 = err.ERR_BAD_HANDLE
                    goto .done
                end
                a0:32 -= 1
                mem32[t0 + ipc.PortObj.ref_count] = a0:32

                // Atomically park current thread on port_idx under ipc_lock(5) -> sched_lock(7) (zero lost wakeups!)
                addr @a0, sched_lock
                a1 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_take
                mem64[stack + frame.s_irq] = r0

                t0:32 = mem32[cpu + tt.CpuLocal.cpu_id]
                addr @t1, cpu_cur_tid
                t0:32 = mem32[t1 + t0 * 4]
                invoke thread_slot
                t1 = pt_i
                t1 += 1
                mem32[t0 + st.ThreadObj.port_wait_idx] = t1:32
                mem64[t0 + st.ThreadObj.wake_deadline] = dline
                t1 = st.THREAD_BLOCKED
                mem32[t0 + st.ThreadObj.state] = t1:32

                addr @a0, sched_lock
                a1 = mem64[stack + frame.s_irq]
                a2 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_release

                a0 = mem64[stack + frame.saved]
                invoke ipc_lock_release

                // Wake tickless BSP if a timed port_wait deadline was armed on an AP!
                if dline ~= 0 then
                    a0 := dline
                    invoke core_notify_deadline_armed
                end

                invoke core_sched_resched
                goto .pw_loop
            .done:
            end
            ret
        end

    // ---- ChannelEnd Syscalls (0x40..0x42): Atomic Move-on-Enqueue & ERR_RANGE Preserve ----

    // core_sys_chan_create(arg0=job_h, arg1=max_msgs, arg2=flags, arg3=out_ends_ptr, cpu) -> (ret0=0, ret1=err)
    // core_ipc_pair_create(arg0=job_h, arg1=ring_bytes, arg2=cap_or_max, arg3=out_va, arg4=obj_kind, cpu) -> (ret0=0, ret1=err)
    // Shared buddy-order sizing, Job quota charge, dual PMM ring alloc+rollback, IPC pair init, dual handle install & copyout.
    align 4
    contract core_ipc_pair_create
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 576
        stack_net 0
    end
    core_ipc_pair_create:
        do
            let in_jh @ abi.arg0, in_rbytes @ abi.arg1, in_cap @ abi.arg2, in_out @ abi.arg3, in_kind @ abi.arg4
            let jh @ abi.s0, cap @ abi.s1, out_va @ abi.s2, pidx @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(kind: u64, jidx: u64, ord: u64, alloc_b: u64, pa0: u64, pa1: u64, e0: u64, ipc_sv: u64, res: u64, pair_h: u8[16]), align 16
                jh = in_jh
                cap = in_cap
                out_va = in_out
                mem64[stack + frame.kind] = in_kind

                a0 := in_rbytes
                invoke bytes_to_buddy_order
                mem64[stack + frame.ord] = r0
                mem64[stack + frame.alloc_b] = r1

                a0 := jh
                a1 = typ.OBJ_JOB
                a2 = 0
                addr_stack @a3, frame.ipc_sv
                invoke core_lock_resolve_cur
                if r1 ~= err.OK then
                    goto .done
                end
                pidx := t0
                saved = mem64[stack + frame.ipc_sv]
                mem64[stack + frame.jidx] = r0

                // Charge 2 * alloc_bytes to Job & allocate both rings (allow_reserve = 0!)
                a0 := r0
                a1 = mem64[stack + frame.alloc_b]
                a1 <<= 1
                invoke core_job_charge_locked
                if r0 ~= err.OK then
                    mem64[stack + frame.res] = r0
                    goto .rel_core
                end

                a0 = mem64[stack + frame.ord]
                a1 = 0
                invoke pmm.pmm_alloc_order
                if r1 ~= err.OK then
                    goto .err_uncharge
                end
                mem64[stack + frame.pa0] = r0

                a0 = mem64[stack + frame.ord]
                a1 = 0
                invoke pmm.pmm_alloc_order
                if r1 ~= err.OK then
                    a0 = mem64[stack + frame.pa0]
                    a1 = mem64[stack + frame.ord]
                    invoke pmm.pmm_free_order
                    goto .err_uncharge
                end
                mem64[stack + frame.pa1] = r0

                // Allocate ChannelEnd or ByteStream pair under ipc_lock(5)
                invoke ipc_lock_take
                mem64[stack + frame.ipc_sv] = r0

                t1 = mem64[stack + frame.kind]
                if t1 == typ.OBJ_CHANNEL_END then
                    a2 = 0
                    while a2 <u ipc.MAX_CHAN_PAIRS do
                        t0 = a2
                        t0 <<= 1
                        invoke chan_slot
                        a3:32 = mem32[t0 + ipc.ChanEndRec.in_use]
                        if a3:32 == 0 then
                            r0 := t0
                            goto .got_pair
                        end
                        a2 += 1
                    end
                else
                    // pair 0 reserved for early console!
                    a2 = 1
                    while a2 <u ipc.MAX_STREAM_PAIRS do
                        t0 = a2
                        t0 <<= 1
                        invoke stream_slot
                        a3:32 = mem32[t0 + ipc.StreamEndRec.in_use]
                        if a3:32 == 0 then
                            r0 := t0
                            goto .got_pair
                        end
                        a2 += 1
                    end
                end

                a0 = mem64[stack + frame.ipc_sv]
                invoke ipc_lock_release
                a0 = mem64[stack + frame.pa0]
                a1 = mem64[stack + frame.ord]
                invoke pmm.pmm_free_order
                a0 = mem64[stack + frame.pa1]
                a1 = mem64[stack + frame.ord]
                invoke pmm.pmm_free_order
                t0 = err.ERR_QUOTA
                mem64[stack + frame.res] = t0
                goto .err_uncharge_keep

            .got_pair:
                a2 <<= 1
                mem64[stack + frame.e0] = a2
                a2 = 0
                while a2 <u 2 do
                    if a2 == 0 then
                        a1 = mem64[stack + frame.pa0]
                    else
                        a1 = mem64[stack + frame.pa1]
                    end
                    movi @a3, typ.RUBY_HHDM_BASE
                    a1 += a3                            // ring/slots HHDM VA
                    // Common ChanEndRec/StreamEndRec header (+0x00..+0x17 & +0x20)
                    t0 = mem64[stack + frame.jidx]
                    mem32[r0 + ipc.ChanEndRec.owner_job_idx] = t0:32
                    a3 = 1
                    mem32[r0 + ipc.ChanEndRec.in_use] = a3:32
                    mem32[r0 + ipc.ChanEndRec.ref_count] = a3:32
                    mem32[r0 + ipc.ChanEndRec.max_msgs] = cap:32
                    a3 = 0
                    mem32[r0 + ipc.ChanEndRec.head] = a3:32
                    mem32[r0 + ipc.ChanEndRec.tail] = a3:32
                    mem64[r0 + ipc.ChanEndRec.slots_va] = a1
                    t1 = mem64[stack + frame.kind]
                    if t1 == typ.OBJ_CHANNEL_END then
                        mem32[r0 + ipc.ChanEndRec.peer_closed] = a3:32
                        a3 = mem64[stack + frame.ord]
                        mem32[r0 + ipc.ChanEndRec.slots_order] = a3:32
                    else
                        mem32[r0 + ipc.StreamEndRec.shut_flags] = a3:32
                        mem32[r0 + ipc.StreamEndRec.peer_closed] = a3:32
                        a3 = mem64[stack + frame.ord]
                        mem32[r0 + ipc.StreamEndRec.ring_order] = a3:32
                        a3 = mem64[stack + frame.alloc_b]
                        a3 -= 1
                        mem32[r0 + ipc.StreamEndRec.ring_mask] = a3:32
                    end
                    r0 += ipc.ChanEndRec.SIZE
                    a2 += 1
                end

                a0 = mem64[stack + frame.ipc_sv]
                invoke ipc_lock_release

                // Allocate 2 handles in caller's Proc (roll back pair + handles on ANY failure!)
                a0 := pidx
                a1 = mem64[stack + frame.kind]
                a2 = mem64[stack + frame.e0]
                movi @a3, typ.RIGHT_ALL
                invoke core_handle_alloc_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.res] = r1
                    goto .rb_pair_ends
                end
                addr_stack @t0, frame.pair_h
                mem64[t0 + 0] = r0

                a0 := pidx
                a1 = mem64[stack + frame.kind]
                a2 = mem64[stack + frame.e0]
                a2 += 1
                movi @a3, typ.RIGHT_ALL
                invoke core_handle_alloc_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.res] = r1
                    // Invalidate first installed handle before rolling back both ends!
                    addr_stack @t0, frame.pair_h
                    a1 = mem64[t0 + 0]
                    a1 &= 0xffff
                    a0 := pidx
                    invoke handle_slot_ptr
                    a0 := r0
                    invoke handle_invalidate_entry
                    goto .rb_pair_ends
                end
                addr_stack @t0, frame.pair_h
                mem64[t0 + 8] = r0
                t0 = err.OK
                mem64[stack + frame.res] = t0
                goto .rel_core

            .rb_pair_ends:
                a0 = mem64[stack + frame.kind]
                a1 = mem64[stack + frame.e0]
                a2 = 0
                invoke core_obj_ref_dec_locked
                a0 = mem64[stack + frame.kind]
                a1 = mem64[stack + frame.e0]
                a1 += 1
                a2 = 0
                invoke core_obj_ref_dec_locked
                goto .rel_core

            .err_uncharge:
                t0 = err.ERR_OOM
                mem64[stack + frame.res] = t0
            .err_uncharge_keep:
                a0 = mem64[stack + frame.jidx]
                a1 = mem64[stack + frame.alloc_b]
                a1 <<= 1
                invoke core_job_uncharge_locked

            .rel_core:
                a0 := saved
                invoke core_lock_release

                t0 = mem64[stack + frame.res]
                if t0 ~= err.OK then
                    r0 = 0
                    r1 := t0
                    goto .done
                end
                a0 := out_va
                addr_stack @a1, frame.pair_h
                a2 = 16
                invoke uacc.copy_to_user
                if r0 ~= err.OK then
                    // Copyout faulted -> atomically roll back both installed handles & IPC ends (zero leak!)
                    mem64[stack + frame.res] = r0
                    invoke core_lock_take
                    saved := r0
                    addr_stack @t0, frame.pair_h
                    a1 = mem64[t0 + 0]
                    a1 &= 0xffff
                    a0 := pidx
                    invoke handle_slot_ptr
                    a0 := r0
                    invoke handle_invalidate_entry
                    addr_stack @t0, frame.pair_h
                    a1 = mem64[t0 + 8]
                    a1 &= 0xffff
                    a0 := pidx
                    invoke handle_slot_ptr
                    a0 := r0
                    invoke handle_invalidate_entry
                    a0 = mem64[stack + frame.kind]
                    a1 = mem64[stack + frame.e0]
                    a2 = 0
                    invoke core_obj_ref_dec_locked
                    a0 = mem64[stack + frame.kind]
                    a1 = mem64[stack + frame.e0]
                    a1 += 1
                    a2 = 0
                    invoke core_obj_ref_dec_locked
                    a0 := saved
                    invoke core_lock_release
                    r0 = 0
                    r1 = mem64[stack + frame.res]
                    goto .done
                end
                r0 = 0
                r1 = err.OK
            .done:
            end
            ret
        end

    align 4
    contract core_sys_chan_create
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 608
        stack_net 0
    end
    core_sys_chan_create:
        do
            let in_jh @ abi.arg0, in_max @ abi.arg1, in_flg @ abi.arg2, in_out @ abi.arg3
            let a1 @ abi.arg1, a2 @ abi.arg2, a4 @ abi.arg4, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            if in_flg ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if in_max == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if in_max >u ipc.CHAN_MAX_DEPTH then
                r0 = 0
                r1 = err.ERR_RANGE
                ret
            end
            a2 := in_max
            movi @t0, ipc.ChanMsgSlot.SIZE
            a1 *= t0
            a4 = typ.OBJ_CHANNEL_END
            tail_invoke core_ipc_pair_create
        end

    // core_sys_chan_send(arg0=chan_h, arg1=msg_desc_ptr, cpu) -> (ret0=0, ret1=err)
    // Atomic move-on-enqueue: requires GRANT_MOVE, unique source slots, RIGHT_TRANSFER, no rights amplification.
    // ERR_AGAIN / ERR_FAULT / ERR_INVAL / ERR_PEER_CLOSED leaves EVERY sender handle intact!
    align 4
    contract core_sys_chan_send
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 768
        stack_net 0
    end
    core_sys_chan_send:
        do
            let in_ch @ abi.arg0, in_desc @ abi.arg1
            let ch_h @ abi.s0, pidx @ abi.s1, peer_i @ abi.s2, saved @ abi.s3, data_pa @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(desc: u8[32], grants: u8[192], ipc_s: u64, res: u64, blen: u64, hlen: u64, hmeta: u8[64]), align 16
                ch_h = in_ch
                data_pa = 0
                invoke core_cur_proc_idx
                pidx := r0

                // Snapshot 32B ChanMsgDesc
                addr_stack @a0, frame.desc
                a1 := in_desc
                a2 = ipc.ChanMsgDesc.SIZE
                invoke uacc.copy_from_user
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end

                addr_stack @t0, frame.desc
                t1:32 = mem32[t0 + ipc.ChanMsgDesc.flags]
                if t1:32 ~= 0 then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end
                a0:32 = mem32[t0 + ipc.ChanMsgDesc.bytes_len]
                a1:32 = mem32[t0 + ipc.ChanMsgDesc.handles_len]
                movi @t1, ipc.CHAN_MAX_MSG_BYTES
                if a0 >u t1 then
                    r0 = 0
                    r1 = err.ERR_RANGE
                    goto .done
                end
                if a1 >u ipc.CHAN_MAX_MSG_HANDLES then
                    r0 = 0
                    r1 = err.ERR_RANGE
                    goto .done
                end
                mem64[stack + frame.blen] = a0
                mem64[stack + frame.hlen] = a1

                // Snapshot HandleGrant[hlen] into stack local (zero shared scratch!)
                if a1 ~= 0 then
                    a2 = a1
                    movi @t1, st.HandleGrant.SIZE
                    a2 *= t1
                    a1 = mem64[t0 + ipc.ChanMsgDesc.handles_ptr]
                    addr_stack @a0, frame.grants
                    invoke uacc.copy_from_user
                    if r0 ~= err.OK then
                        r1 := r0
                        r0 = 0
                        goto .done
                    end
                end

                // Pre-allocate payload page & copy user bytes BEFORE acquiring locks (zero lock hold across copy_from_user!)
                a0 = mem64[stack + frame.blen]
                if a0 ~= 0 then
                    a0 = 0
                    invoke pmm.pmm_alloc_zero_page
                    if r1 ~= err.OK then
                        r0 = 0
                        r1 = err.ERR_OOM
                        goto .done
                    end
                    data_pa := r0
                    movi @a0, typ.RUBY_HHDM_BASE
                    a0 += data_pa
                    addr_stack @t0, frame.desc
                    a1 = mem64[t0 + ipc.ChanMsgDesc.bytes_ptr]
                    a2 = mem64[stack + frame.blen]
                    invoke uacc.copy_from_user
                    if r0 ~= err.OK then
                        a0 := data_pa
                        a1 = 0
                        invoke pmm.pmm_free_order
                        r0 = 0
                        r1 = err.ERR_FAULT
                        goto .done
                    end
                end

                // Acquire core_lock(1) -> ipc_lock(5) for atomic validate + move + enqueue!
                invoke core_lock_take
                saved := r0

                a0 := pidx
                a1 := ch_h
                a2 = typ.OBJ_CHANNEL_END
                a3 = typ.RIGHT_WRITE
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    t0 := r1
                    goto .rel_core_set
                end
                peer_i = r0
                peer_i ^= 1

                // Pass 1: Validate EVERY HandleGrant (GRANT_MOVE required, unique slots, RIGHT_TRANSFER, no amplification!)
                a0 = 0
                t1 = mem64[stack + frame.hlen]
                while a0 <u t1 do
                    addr_stack @a2, frame.grants
                    a3 = a0
                    movi @t0, st.HandleGrant.SIZE
                    a3 *= t0
                    a2 += a3
                    t0:32 = mem32[a2 + st.HandleGrant.flags]
                    if t0:32 ~= st.GRANT_MOVE then
                        goto .err_inval_core
                    end
                    // Check duplicate src_handle against earlier entries 0..a0-1
                    mem64[stack + frame.res] = a0
                    a3 = 0
                    while a3 <u a0 do
                        addr_stack @t0, frame.grants
                        a1 = a3
                        movi @t1, st.HandleGrant.SIZE
                        a1 *= t1
                        t0 += a1
                        t0 = mem64[t0 + st.HandleGrant.src_handle]
                        t1 = mem64[a2 + st.HandleGrant.src_handle]
                        t0 &= 0xffff
                        t1 &= 0xffff
                        if t0 == t1 then
                            goto .err_inval_core
                        end
                        a3 += 1
                    end
                    a1 = mem64[a2 + st.HandleGrant.src_handle]
                    a0 := pidx
                    a2 = 0
                    a3 = typ.RIGHT_TRANSFER
                    invoke core_handle_resolve_locked
                    if r1 ~= err.OK then
                        t0 := r1
                        goto .rel_core_set
                    end
                    // Inspect slot for kind/idx/rights & check no amplification (a2 preserved across handle_slot_ptr!)
                    a0 = mem64[stack + frame.res]
                    addr_stack @a2, frame.grants
                    a3 = a0
                    movi @t0, st.HandleGrant.SIZE
                    a3 *= t0
                    a2 += a3
                    a1 = mem64[a2 + st.HandleGrant.src_handle]
                    a1 &= 0xffff
                    a0 := pidx
                    invoke handle_slot_ptr
                    a1 := r0                            // *HandleEntry
                    t0:32 = mem32[a1 + st.HandleEntry.rights]
                    t1:32 = mem32[a2 + st.HandleGrant.rights_mask]
                    a3 = t1
                    a3 &= t0
                    if a3 ~= t1 then
                        goto .err_inval_core
                    end
                    // Pack h_meta[a0] = obj_kind | (obj_idx << 16) | (rights_mask << 32)
                    a0 = mem64[stack + frame.res]
                    a3 = mem16[a1 + st.HandleEntry.obj_kind]
                    t0 = mem16[a1 + st.HandleEntry.obj_idx]
                    t0 <<= 16
                    a3 |= t0
                    t1 <<= 32
                    a3 |= t1
                    addr_stack @t0, frame.hmeta
                    mem64[t0 + a0 * 8] = a3

                    a0 += 1
                    t1 = mem64[stack + frame.hlen]
                end

                // Acquire ipc_lock(5) and verify peer is open & queue has space!
                invoke ipc_lock_take
                mem64[stack + frame.ipc_s] = r0

                t0 = peer_i
                invoke chan_slot

                a0:32 = mem32[t0 + ipc.ChanEndRec.ref_count]
                if a0:32 == 0 then
                    t0 = err.ERR_PEER_CLOSED
                    goto .rel_ipc_set
                end
                a0:32 = mem32[t0 + ipc.ChanEndRec.head]
                a1:32 = mem32[t0 + ipc.ChanEndRec.tail]
                a0 -= a1
                a2:32 = mem32[t0 + ipc.ChanEndRec.max_msgs]
                if a0 >=u a2 then
                    t0 = err.ERR_AGAIN
                    goto .rel_ipc_set
                end

                // Commit! Write ChanMsgSlot into peer.slots_va[(head % max_msgs) * 96]
                a3 := t0                                // preserve &chans_pool[peer_i] across mod_u32
                a0:32 = mem32[t0 + ipc.ChanEndRec.head]
                a1 := a2
                invoke mod_u32
                t0 := a3
                a0 := r0
                movi @t1, ipc.ChanMsgSlot.SIZE
                a0 *= t1
                a1 = mem64[t0 + ipc.ChanEndRec.slots_va]
                a0 += a1                                // slot_ptr
                a1 = mem64[stack + frame.blen]
                mem32[a0 + ipc.ChanMsgSlot.bytes_len] = a1:32
                a1 = mem64[stack + frame.hlen]
                mem32[a0 + ipc.ChanMsgSlot.handles_len] = a1:32
                mem64[a0 + ipc.ChanMsgSlot.data_pa] = data_pa
                a2 = 0
                a0 += ipc.ChanMsgSlot.h_meta
                while a2 <u a1 do
                    addr_stack @a3, frame.hmeta
                    t1 = mem64[a3 + a2 * 8]
                    mem64[a0 + a2 * 8] = t1
                    a2 += 1
                end
                a1:32 = mem32[t0 + ipc.ChanEndRec.head]
                a1:32 += 1
                mem32[t0 + ipc.ChanEndRec.head] = a1:32
                data_pa = 0                             // ownership transferred to queue!

                // Pass 2: Atomically clear sender handle slots & advance generations (move-on-enqueue!)
                a0 = 0
                t1 = mem64[stack + frame.hlen]
                while a0 <u t1 do
                    addr_stack @a2, frame.grants
                    a3 = a0
                    movi @t0, st.HandleGrant.SIZE
                    a3 *= t0
                    a2 += a3
                    a1 = mem64[a2 + st.HandleGrant.src_handle]
                    a1 &= 0xffff
                    mem64[stack + frame.res] = a0
                    a0 := pidx
                    invoke handle_slot_ptr
                    a0 := r0
                    invoke handle_invalidate_entry
                    a0 = mem64[stack + frame.res]
                    a0 += 1
                    t1 = mem64[stack + frame.hlen]
                end

                // Notify Ports bound to peer with SIG_READABLE!
                a0 = typ.OBJ_CHANNEL_END
                a1 := peer_i
                a2 = ipc.SIG_READABLE
                invoke core_port_notify_ipc_locked
                t0 = err.OK

            .rel_ipc_set:
                mem64[stack + frame.res] = t0
                a0 = mem64[stack + frame.ipc_s]
                invoke ipc_lock_release
                goto .rel_core_err

            .err_inval_core:
                t0 = err.ERR_INVAL
            .rel_core_set:
                mem64[stack + frame.res] = t0
            .rel_core_err:
                a0 := saved
                invoke core_lock_release

                if data_pa ~= 0 then
                    a0 := data_pa
                    a1 = 0
                    invoke pmm.pmm_free_order
                end
                t0 = mem64[stack + frame.res]
                if t0 == err.OK then
                    a0 = CORE_RESCHED_VEC
                    invoke timer.timer_send_ipi_all_others
                end
                r0 = 0
                r1 = mem64[stack + frame.res]
            .done:
            end
            ret
        end

    // core_sys_chan_recv(arg0=chan_h, arg1=msg_desc_ptr, cpu) -> (ret0=bytes|(handles<<32), ret1=err)
    // ERR_RANGE / ERR_FAULT leaves head message queued untouched! Drains queued messages before ERR_PEER_CLOSED!
    align 4
    contract core_sys_chan_recv
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 640
        stack_net 0
    end
    core_sys_chan_recv:
        do
            let in_ch @ abi.arg0, in_desc @ abi.arg1
            let ch_h @ abi.s0, pidx @ abi.s1, end_i @ abi.s2, saved @ abi.s3, slot_p @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(desc: u8[32], out_h: u8[64], ipc_s: u64, res: u64, out_v: u64, data_pa: u64, hcnt: u64), align 16
                ch_h = in_ch
                t0 = 0
                mem64[stack + frame.out_v] = t0
                mem64[stack + frame.data_pa] = t0
                invoke core_cur_proc_idx
                pidx := r0

                addr_stack @a0, frame.desc
                a1 := in_desc
                a2 = ipc.ChanMsgDesc.SIZE
                invoke uacc.copy_from_user
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end

                a0 := ch_h
                a1 = typ.OBJ_CHANNEL_END
                a2 = typ.RIGHT_READ
                addr_stack @a3, frame.ipc_s
                invoke core_lock_resolve_cur
                if r1 ~= err.OK then
                    goto .done
                end
                pidx := t0
                saved = mem64[stack + frame.ipc_s]
                end_i := r0

                invoke ipc_lock_take
                mem64[stack + frame.ipc_s] = r0

                t0 = end_i
                invoke chan_slot

                a0:32 = mem32[t0 + ipc.ChanEndRec.head]
                a1:32 = mem32[t0 + ipc.ChanEndRec.tail]
                if a0:32 == a1:32 then
                    a2:32 = mem32[t0 + ipc.ChanEndRec.peer_closed]
                    if a2:32 ~= 0 then
                        t1 = err.ERR_PEER_CLOSED
                    else
                        t1 = err.ERR_AGAIN
                    end
                    mem64[stack + frame.res] = t1
                    goto .rel_ipc
                end

                // Inspect head ChanMsgSlot without dequeuing yet!
                slot_p := t0                            // preserve &chans_pool[self_i] across mod_u32
                a0 := a1
                a1:32 = mem32[t0 + ipc.ChanEndRec.max_msgs]
                invoke mod_u32
                a1 := r0
                movi @t1, ipc.ChanMsgSlot.SIZE
                a1 *= t1
                t0 := slot_p
                slot_p = mem64[t0 + ipc.ChanEndRec.slots_va]
                slot_p += a1

                // Capacity check (ERR_RANGE leaves head queued!)
                addr_stack @a2, frame.desc
                a0:32 = mem32[slot_p + ipc.ChanMsgSlot.bytes_len]
                a1:32 = mem32[a2 + ipc.ChanMsgDesc.bytes_len]
                if a0 >u a1 then
                    t1 = err.ERR_RANGE
                    mem64[stack + frame.res] = t1
                    goto .rel_ipc
                end
                a0:32 = mem32[slot_p + ipc.ChanMsgSlot.handles_len]
                a1:32 = mem32[a2 + ipc.ChanMsgDesc.handles_len]
                if a0 >u a1 then
                    t1 = err.ERR_RANGE
                    mem64[stack + frame.res] = t1
                    goto .rel_ipc
                end
                mem64[stack + frame.hcnt] = a0

                // Copy payload bytes to user (on ERR_FAULT, leave head queued!)
                a2 = mem32[slot_p + ipc.ChanMsgSlot.bytes_len]
                if a2 ~= 0 then
                    addr_stack @a3, frame.desc
                    a0 = mem64[a3 + ipc.ChanMsgDesc.bytes_ptr]
                    movi @a1, typ.RUBY_HHDM_BASE
                    a3 = mem64[slot_p + ipc.ChanMsgSlot.data_pa]
                    a1 += a3
                    invoke uacc.copy_to_user
                    if r0 ~= err.OK then
                        mem64[stack + frame.res] = r0
                        goto .rel_ipc
                    end
                end

                // Pre-verify free handle capacity in receiver's table BEFORE installing ANY moved handle!
                t1 = mem64[stack + frame.hcnt]
                if t1 ~= 0 then
                    a2 = 0                              // free slot count
                    a3 = 0                              // slot index
                    while a3 <u st.MAX_HANDLES_PER_PROC do
                        a0 := pidx
                        a1 := a3
                        invoke handle_slot_ptr
                        t0 = mem16[r0 + st.HandleEntry.obj_kind]
                        if t0 == 0 then
                            t0:32 = mem32[r0 + st.HandleEntry.gen]
                            movi @a0, 0xffffffff
                            if t0:32 <u a0:32 then
                                a2 += 1
                                if a2 >=u t1 then
                                    break
                                end
                            end
                        end
                        a3 += 1
                    end
                    if a2 <u t1 then
                        t0 = err.ERR_QUOTA
                        mem64[stack + frame.res] = t0
                        goto .rel_ipc
                    end
                end

                // Install moved capabilities into receiver's handle table (rolling back on ANY error or copyout fault!)
                a3 = 0
                t1 = mem64[stack + frame.hcnt]
                while a3 <u t1 do
                    t0 = slot_p
                    t0 += ipc.ChanMsgSlot.h_meta
                    t0 = mem64[t0 + a3 * 8]
                    a1 = t0
                    a1 &= 0xffff                        // obj_kind
                    a2 = t0
                    a2 >>= 16
                    a2 &= 0xffff                        // obj_idx
                    t0 >>= 32                           // rights
                    mem64[stack + frame.res] = a3
                    a0 := pidx
                    a3 := t0
                    invoke core_handle_alloc_locked
                    if r1 ~= err.OK then
                        t0 = mem64[stack + frame.res]   // installed_n
                        mem64[stack + frame.res] = r1
                        a2 := t0
                        goto .rb_installed
                    end
                    a3 = mem64[stack + frame.res]
                    addr_stack @t0, frame.out_h
                    mem64[t0 + a3 * 8] = r0
                    a3 += 1
                    t1 = mem64[stack + frame.hcnt]
                end

                // Copy installed handle tokens to user desc.handles_ptr
                a2 = mem64[stack + frame.hcnt]
                if a2 ~= 0 then
                    a2 <<= 3
                    addr_stack @a3, frame.desc
                    a0 = mem64[a3 + ipc.ChanMsgDesc.handles_ptr]
                    addr_stack @a1, frame.out_h
                    invoke uacc.copy_to_user
                    if r0 ~= err.OK then
                        mem64[stack + frame.res] = r0
                        a2 = mem64[stack + frame.hcnt]  // roll back ALL installed handles!
                        goto .rb_installed
                    end
                end
                goto .commit_recv

            .rb_installed:
                // Roll back `a2` tentative handles (message stays queued, so object refs remain owned by ChanMsgSlot!)
                a3 = 0
                while a3 <u a2 do
                    addr_stack @t0, frame.out_h
                    a1 = mem64[t0 + a3 * 8]
                    a1 &= 0xffff
                    a0 := pidx
                    invoke handle_slot_ptr
                    a0 := r0
                    invoke handle_invalidate_entry
                    a3 += 1
                end
                goto .rel_ipc

            .commit_recv:

                // Commit dequeue & notify peer with SIG_WRITABLE!
                a0 = mem64[slot_p + ipc.ChanMsgSlot.data_pa]
                mem64[stack + frame.data_pa] = a0
                a0:32 = mem32[slot_p + ipc.ChanMsgSlot.bytes_len]
                a1 = mem64[stack + frame.hcnt]
                a1 <<= 32
                a0 |= a1
                mem64[stack + frame.out_v] = a0

                t0 = end_i
                invoke chan_slot
                a1:32 = mem32[t0 + ipc.ChanEndRec.tail]
                a1:32 += 1
                mem32[t0 + ipc.ChanEndRec.tail] = a1:32

                a0 = typ.OBJ_CHANNEL_END
                a1 = end_i
                a1 ^= 1
                a2 = ipc.SIG_WRITABLE
                invoke core_port_notify_ipc_locked
                t0 = err.OK
                mem64[stack + frame.res] = t0

            .rel_ipc:
                a0 = mem64[stack + frame.ipc_s]
                invoke ipc_lock_release
            .rel_core:
                a0 := saved
                invoke core_lock_release

                a0 = mem64[stack + frame.data_pa]
                if a0 ~= 0 then
                    a1 = 0
                    invoke pmm.pmm_free_order
                end
                t0 = mem64[stack + frame.res]
                if t0 == err.OK then
                    a0 = CORE_RESCHED_VEC
                    invoke timer.timer_send_ipi_all_others
                end
                r0 = mem64[stack + frame.out_v]
                r1 = mem64[stack + frame.res]
            .done:
            end
            ret
        end

    // ---- ByteStream Syscalls (0x43..0x46): Full-Duplex Bidirectional Rings + Half-Close / Abort ----

    // core_sys_stream_create(arg0=job_h, arg1=cap_bytes, arg2=flags, arg3=out_ends_ptr, cpu) -> (ret0=0, ret1=err)
    align 4
    contract core_sys_stream_create
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 608
        stack_net 0
    end
    core_sys_stream_create:
        do
            let in_jh @ abi.arg0, in_cap @ abi.arg1, in_flg @ abi.arg2, in_out @ abi.arg3
            let a2 @ abi.arg2, a4 @ abi.arg4, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            if in_flg ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if in_cap == 0 then
                movi @in_cap, ipc.STREAM_DEFAULT_CAP
            end
            movi @t0, ipc.STREAM_MIN_CAP
            if in_cap <u t0 then
                r0 = 0
                r1 = err.ERR_RANGE
                ret
            end
            movi @t0, ipc.STREAM_MAX_CAP
            if in_cap >u t0 then
                r0 = 0
                r1 = err.ERR_RANGE
                ret
            end
            a2 := in_cap
            a4 = typ.OBJ_BYTE_STREAM
            tail_invoke core_ipc_pair_create
        end

    // core_stream_ring_xfer(arg0=rec_ptr, arg1=user_buf, arg2=len, arg3=is_write) -> ret0=OK or ERR_FAULT
    // Performs 1- or 2-chunk wrap-around user copy on StreamEndRec ring and commits head (write) or tail (read).
    align 4
    contract core_stream_ring_xfer
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 160
        stack_net 0
    end
    core_stream_ring_xfer:
        do
            let in_rec @ abi.arg0, in_buf @ abi.arg1, in_len @ abi.arg2, in_wr @ abi.arg3
            let rec @ abi.s0, ubuf @ abi.s1, ulen @ abi.s2, is_wr @ abi.s3, c1 @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                rec = in_rec
                ubuf = in_buf
                ulen = in_len
                is_wr = in_wr

                if is_wr ~= 0 then
                    t0:32 = mem32[rec + ipc.StreamEndRec.head]
                else
                    t0:32 = mem32[rec + ipc.StreamEndRec.tail]
                end
                t1:32 = mem32[rec + ipc.StreamEndRec.ring_mask]
                t0 &= t1                                // ring offset
                c1 = t1
                c1 += 1
                c1 -= t0                                // contig bytes until wrap
                if c1 >u ulen then
                    c1 := ulen
                end

                // Chunk 1: [ring_va + t0, c1) <-> [ubuf, c1)
                t1 = mem64[rec + ipc.StreamEndRec.ring_va]
                t1 += t0
                a2 := c1
                if is_wr ~= 0 then
                    a0 := t1
                    a1 := ubuf
                    invoke uacc.copy_from_user
                else
                    a0 := ubuf
                    a1 := t1
                    invoke uacc.copy_to_user
                end
                if r0 ~= err.OK then
                    goto .done
                end

                // Chunk 2 (if wrapped): [ring_va, ulen - c1) <-> [ubuf + c1, ulen - c1)
                a2 = ulen
                a2 -= c1
                if a2 ~= 0 then
                    t0 = mem64[rec + ipc.StreamEndRec.ring_va]
                    t1 = ubuf
                    t1 += c1
                    if is_wr ~= 0 then
                        a0 := t0
                        a1 := t1
                        invoke uacc.copy_from_user
                    else
                        a0 := t1
                        a1 := t0
                        invoke uacc.copy_to_user
                    end
                    if r0 ~= err.OK then
                        goto .done
                    end
                end

                if is_wr ~= 0 then
                    t0:32 = mem32[rec + ipc.StreamEndRec.head]
                    t0:32 += ulen:32
                    mem32[rec + ipc.StreamEndRec.head] = t0:32
                else
                    t0:32 = mem32[rec + ipc.StreamEndRec.tail]
                    t0:32 += ulen:32
                    mem32[rec + ipc.StreamEndRec.tail] = t0:32
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    // core_sys_stream_write(arg0=stream_h, arg1=user_buf, arg2=len, cpu) -> (ret0=written, ret1=err)
    // Supports BOTH Early Console Stream (idx=1, per-call stack buffer!) AND bidirectional ByteStream pairs (idx>=2)!
    align 4
    contract core_sys_stream_write
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 832
        stack_net 0
    end
    core_sys_stream_write:
        do
            let in_sh @ abi.arg0, in_buf @ abi.arg1, in_len @ abi.arg2
            let ubuf @ abi.s0, ulen @ abi.s1, idx @ abi.s2, saved @ abi.s3, wr @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(sh_s: u64, res: u64, sbuf: u8[256]), align 16
                mem64[stack + frame.sh_s] = in_sh
                ubuf = in_buf
                ulen = in_len
                wr = 0

                a0 = mem64[stack + frame.sh_s]
                a1 = typ.OBJ_BYTE_STREAM
                a2 = typ.RIGHT_WRITE
                invoke core_handle_resolve_pin_cur
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                idx := r0

                // Early Serial Console Stream (idx == 1)
                if idx == CONSOLE_STREAM_IDX then
                    if ulen == 0 then
                        r0 = 0
                        r1 = err.OK
                        goto .done
                    end
                    if ulen >u 255 then
                        ulen = 255
                    end
                    addr_stack @a0, frame.sbuf
                    a1 := ubuf
                    a2 := ulen
                    invoke uacc.copy_from_user
                    if r0 ~= err.OK then
                        r1 := r0
                        r0 = 0
                        goto .done
                    end
                    addr_stack @a0, frame.sbuf
                    t0 = 0
                    mem8[a0 + ulen] = t0
                    invoke ipc_lock_take
                    saved := r0
                    addr_stack @a0, frame.sbuf
                    invoke serial.write_cstr
                    a0 := saved
                    invoke ipc_lock_release
                    r0 := ulen
                    r1 = err.OK
                    goto .done
                end

                // Bidirectional ByteStream ring write into peer (idx ^ 1)
                invoke ipc_lock_take
                saved := r0

                t0 = idx
                invoke stream_slot

                a0:32 = mem32[t0 + ipc.StreamEndRec.shut_flags]
                t1 = ipc.STREAM_SHUT_WR | ipc.STREAM_ABORT
                a0 &= t1
                if a0 ~= 0 then
                    goto .err_peer
                end
                a0:32 = mem32[t0 + ipc.StreamEndRec.peer_closed]
                if a0:32 ~= 0 then
                    goto .err_peer
                end

                t0 = idx
                t0 ^= 1
                invoke stream_slot
                a1 := t0                                // peer end

                a0:32 = mem32[a1 + ipc.StreamEndRec.shut_flags]
                a0 &= ipc.STREAM_SHUT_RD | ipc.STREAM_ABORT
                if a0 ~= 0 then
                    goto .err_peer
                end
                if ulen == 0 then
                    t0 = err.OK
                    goto .rel_ipc_set
                end

                // Compute available space in peer's incoming ring
                a0:32 = mem32[a1 + ipc.StreamEndRec.head]
                a2:32 = mem32[a1 + ipc.StreamEndRec.tail]
                a0 -= a2                                // used
                a3:32 = mem32[a1 + ipc.StreamEndRec.cap_bytes]
                if a0 >=u a3 then
                    t0 = err.ERR_AGAIN
                    goto .rel_ipc_set
                end
                a3 -= a0                                // avail
                if ulen >u a3 then
                    ulen := a3
                end

                a0 := a1
                a1 := ubuf
                a2 := ulen
                a3 = 1                                  // write into peer ring
                invoke core_stream_ring_xfer
                if r0 ~= err.OK then
                    t0 := r0
                    goto .rel_ipc_set
                end
                wr := ulen

                a0 = typ.OBJ_BYTE_STREAM
                a1 = idx
                a1 ^= 1
                a2 = ipc.SIG_READABLE
                invoke core_port_notify_ipc_locked
                t0 = err.OK
                goto .rel_ipc_set

            .err_peer:
                t0 = err.ERR_PEER_CLOSED
            .rel_ipc_set:
                mem64[stack + frame.res] = t0
            .rel_ipc:
                a0 := saved
                invoke ipc_lock_release
                a0 = typ.OBJ_BYTE_STREAM
                a1 := idx
                invoke core_obj_unpin_cur
                if wr ~= 0 then
                    a0 = CORE_RESCHED_VEC
                    invoke timer.timer_send_ipi_all_others
                end
                r0 := wr
                r1 = mem64[stack + frame.res]
            .done:
            end
            ret
        end

    // core_sys_stream_read(arg0=stream_h, arg1=user_buf, arg2=len, cpu) -> (ret0=read_bytes, ret1=err)
    // Returns (0, OK) on clean EOF after draining, ERR_AGAIN if empty & open, ERR_PEER_CLOSED on STREAM_ABORT!
    // Uses per-call stack buffer `sbuf[256]` for console RX (zero global scratch buffer SMP race!).
    align 4
    contract core_sys_stream_read
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 832
        stack_net 0
    end
    core_sys_stream_read:
        do
            let in_sh @ abi.arg0, in_buf @ abi.arg1, in_len @ abi.arg2
            let ubuf @ abi.s0, ulen @ abi.s1, idx @ abi.s2, saved @ abi.s3, rd @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(sh_s: u64, res: u64, sbuf: u8[256]), align 16
                mem64[stack + frame.sh_s] = in_sh
                ubuf = in_buf
                ulen = in_len
                rd = 0

                a0 = mem64[stack + frame.sh_s]
                a1 = typ.OBJ_BYTE_STREAM
                a2 = typ.RIGHT_READ
                invoke core_handle_resolve_pin_cur
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                idx := r0
                if idx == CONSOLE_STREAM_IDX then
                    if ulen == 0 then
                        r0 = 0
                        r1 = err.OK
                        goto .done
                    end
                    if ulen >u 256 then
                        ulen = 256
                    end
                    invoke ipc_lock_take
                    saved := r0
                    invoke core_console_poll_rx_ipc_locked
                    addr @t0, console_rx_head
                    a0:32 = mem32[t0]
                    addr @t0, console_rx_tail
                    a1:32 = mem32[t0]
                    rd = 0
                    while a1:32 ~= a0:32 do
                        if rd >=u ulen then
                            break
                        end
                        a2 = a1
                        a2 &= 255
                        addr @t1, console_rx_buf
                        t1 = mem8[t1 + a2]
                        addr_stack @a3, frame.sbuf
                        mem8[a3 + rd] = t1
                        a1:32 += 1
                        rd += 1
                    end
                    mem32[t0] = a1:32
                    a0 := saved
                    invoke ipc_lock_release
                    if rd == 0 then
                        r0 = 0
                        r1 = err.ERR_AGAIN
                        goto .done
                    end
                    a0 := ubuf
                    addr_stack @a1, frame.sbuf
                    a2 := rd
                    invoke uacc.copy_to_user
                    if r0 ~= err.OK then
                        r0 = 0
                        r1 = err.ERR_FAULT
                    else
                        r0 := rd
                        r1 = err.OK
                    end
                    goto .done
                end
                if idx <u 2 then
                    r0 = 0
                    r1 = err.ERR_UNSUPPORTED
                    goto .done
                end

                invoke ipc_lock_take
                saved := r0

                t0 = idx
                invoke stream_slot
                a3 := t0                                // self end
                t0 = idx
                t0 ^= 1
                invoke stream_slot
                a1 := t0                                // peer end
                t0 := a3                                // self end

                // STREAM_ABORT takes precedence over unread bytes & clean EOF!
                a0:32 = mem32[t0 + ipc.StreamEndRec.shut_flags]
                a2:32 = mem32[a1 + ipc.StreamEndRec.shut_flags]
                a0 |= a2
                a0 &= ipc.STREAM_ABORT
                if a0 ~= 0 then
                    t0 = err.ERR_PEER_CLOSED
                    goto .rel_ipc_set
                end
                a0:32 = mem32[t0 + ipc.StreamEndRec.shut_flags]
                a0 &= ipc.STREAM_SHUT_RD
                if a0 ~= 0 then
                    t0 = err.OK
                    goto .rel_ipc_set
                end

                // Check buffered bytes in self incoming ring
                a0:32 = mem32[t0 + ipc.StreamEndRec.head]
                a2:32 = mem32[t0 + ipc.StreamEndRec.tail]
                a0 -= a2                                // avail
                if a0 == 0 then
                    a2:32 = mem32[t0 + ipc.StreamEndRec.peer_closed]
                    if a2:32 ~= 0 then
                        t0 = err.OK                     // clean EOF!
                    else
                        a2:32 = mem32[a1 + ipc.StreamEndRec.shut_flags]
                        a2 &= ipc.STREAM_SHUT_WR
                        if a2 ~= 0 then
                            t0 = err.OK                 // peer half-closed WR -> clean EOF!
                        else
                            t0 = err.ERR_AGAIN
                        end
                    end
                    goto .rel_ipc_set
                end
                if ulen == 0 then
                    t0 = err.OK
                    goto .rel_ipc_set
                end
                if ulen >u a0 then
                    ulen := a0
                end

                a0 := t0
                a1 := ubuf
                a2 := ulen
                a3 = 0                                  // read from self ring
                invoke core_stream_ring_xfer
                if r0 ~= err.OK then
                    t0 := r0
                    goto .rel_ipc_set
                end
                rd := ulen

                a0 = typ.OBJ_BYTE_STREAM
                a1 = idx
                a1 ^= 1
                a2 = ipc.SIG_WRITABLE
                invoke core_port_notify_ipc_locked
                t0 = err.OK

            .rel_ipc_set:
                mem64[stack + frame.res] = t0
            .rel_ipc:
                a0 := saved
                invoke ipc_lock_release
                a0 = typ.OBJ_BYTE_STREAM
                a1 := idx
                invoke core_obj_unpin_cur
                if rd ~= 0 then
                    a0 = CORE_RESCHED_VEC
                    invoke timer.timer_send_ipi_all_others
                end
                r0 := rd
                r1 = mem64[stack + frame.res]
            .done:
            end
            ret
        end

    // core_sys_stream_half_close(arg0=stream_h, arg1=flags, cpu) -> (ret0=0, ret1=err)
    // Requires RIGHT_WRITE or RIGHT_CONTROL on ByteStream handle (never req_rights=0!).
    align 4
    contract core_sys_stream_half_close
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.volatile_gp, flags
        stack_max 576
        stack_net 0
    end
    core_sys_stream_half_close:
        do
            let in_sh @ abi.arg0, in_flg @ abi.arg1
            let sh @ abi.s0, flg @ abi.s1, idx @ abi.s2, saved @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if in_flg == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            t0 = in_flg
            t0 &= ~(ipc.STREAM_SHUT_WR | ipc.STREAM_SHUT_RD | ipc.STREAM_ABORT)
            if t0 ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(c_irq: u64), align 16
                sh = in_sh
                flg = in_flg

                a0 := sh
                a1 = typ.OBJ_BYTE_STREAM
                movi @a2, typ.RIGHT_WRITE | typ.RIGHT_CONTROL
                addr_stack @a3, frame.c_irq
                invoke core_lock_resolve_any_cur
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                idx := r0
                if idx <u 2 then
                    a0 = mem64[stack + frame.c_irq]
                    invoke core_lock_release
                    r0 = 0
                    r1 = err.ERR_UNSUPPORTED
                    goto .done
                end
                // Pin temporary reference under core_lock(1) before releasing!
                a0 = typ.OBJ_BYTE_STREAM
                a1 := idx
                invoke core_obj_ref_inc_locked
                a0 = mem64[stack + frame.c_irq]
                invoke core_lock_release

                invoke ipc_lock_take
                saved := r0

                t0 = idx
                invoke stream_slot
                t1:32 = mem32[t0 + ipc.StreamEndRec.shut_flags]
                t1 |= flg
                mem32[t0 + ipc.StreamEndRec.shut_flags] = t1:32

                // Notify peer Port bindings!
                a0 = typ.OBJ_BYTE_STREAM
                a1 = idx
                a1 ^= 1
                a2 = ipc.SIG_PEER_CLOSED | ipc.SIG_READABLE | ipc.SIG_WRITABLE
                invoke core_port_notify_ipc_locked

                a0 := saved
                invoke ipc_lock_release

                a0 = typ.OBJ_BYTE_STREAM
                a1 := idx
                invoke core_obj_unpin_cur

                a0 = CORE_RESCHED_VEC
                invoke timer.timer_send_ipi_all_others
                r0 = 0
                r1 = err.OK
            .done:
            end
            ret
        end

    // core_get_job_cpu_ns(arg0=job_idx) -> ret0=cpu_ns_total (diagnostic helper for M4 Job-fair verification)
    align 4
    contract core_get_job_cpu_ns
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.arg0, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    core_get_job_cpu_ns:
        do
            let jidx @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0
            r0 := jidx
            movi @t0, st.JobObj.SIZE
            r0 *= t0
            addr @t0, jobs_pool
            r0 += t0
            r0 = mem64[r0 + st.JobObj.cpu_ns_total]
            ret
        end

    // ---- Read-Only System, Per-CPU & Process Telemetry Helpers (DEV_KIND_TELEMETRY) ----

    // core_note_syscall(cpu) — lock-free per-CPU SeqLock increment of current CPU's syscall counter.
    // Saves/masks local IRQs around the SeqLock update so same-CPU IRQs cannot nest in the odd-seq window
    // and cross-CPU migration cannot happen between reading cpu_id and updating cpu_telem[cid].
    align 4
    contract core_note_syscall
        inputs    cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, abi.t1, flags
        stack_max 8
        stack_net 0
    end
    core_note_syscall:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, saved @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1

            if_arch x86
                pushfq
                pop @saved
                cli
            elseif_arch aarch64
                mrs @saved, daif
                msr daifset, 2
            end

            t0:32 = mem32[cpu + tt.CpuLocal.cpu_id]
            if t0 <u CORE_MAX_CPUS then
                addr @a0, cpu_telem
                t0 <<= 6                                // * CpuTelemLine.SIZE (64)
                a0 += t0

                a1:32 = mem32[a0 + CpuTelemLine.seq]
                a1:32 += 1
                mem32[a0 + CpuTelemLine.seq] = a1:32
                if_arch aarch64
                    dmb ishst
                elseif_arch x86
                end
                t1 = mem64[a0 + CpuTelemLine.syscalls]
                t1 += 1
                mem64[a0 + CpuTelemLine.syscalls] = t1
                a1:32 += 1
                if_arch aarch64
                    stlr @a1:32, [@a0]
                elseif_arch x86
                    mov dword [@a0], @a1:32
                end
            end

            if_arch x86
                test @saved, (1 << 9)                   // RFLAGS.IF
                jz .sc_keep_masked
                sti
            .sc_keep_masked:
            elseif_arch aarch64
                msr daif, @saved
            end
            ret
        end

    // core_note_irq(cpu) — lock-free per-CPU SeqLock increment of current CPU's hardware IRQ counter.
    // Runs in hardware IRQ context with local IRQs already masked (IF=0 / DAIF.I=1).
    align 4
    contract core_note_irq
        inputs    cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    core_note_irq:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0, t1 @ abi.t1
            t0:32 = mem32[cpu + tt.CpuLocal.cpu_id]
            if t0 >=u CORE_MAX_CPUS then
                ret
            end
            addr @a0, cpu_telem
            t0 <<= 6                                    // * CpuTelemLine.SIZE (64)
            a0 += t0

            a1:32 = mem32[a0 + CpuTelemLine.seq]
            a1:32 += 1
            mem32[a0 + CpuTelemLine.seq] = a1:32
            if_arch aarch64
                dmb ishst
            elseif_arch x86
            end
            t1 = mem64[a0 + CpuTelemLine.irqs]
            t1 += 1
            mem64[a0 + CpuTelemLine.irqs] = t1
            a1:32 += 1
            if_arch aarch64
                stlr @a1:32, [@a0]
            elseif_arch x86
                mov dword [@a0], @a1:32
            end
            ret
        end

    // core_read_cpu_telem_snapshot(arg0=cid, arg1=out_cpu_telem_va)
    // Lock-free SeqLock snapshot reader for cpu_telem[cid] -> 32B CpuTelemetry at out_cpu_telem_va.
    // Bounded to 64 retries (falling back to the last read) so it can never livelock.
    align 4
    contract core_read_cpu_telem_snapshot
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    core_read_cpu_telem_snapshot:
        do
            let line @ abi.arg0, out @ abi.arg1, seq1 @ abi.arg2, seq2 @ abi.arg3, retries @ abi.arg4
            let t0 @ abi.t0, t1 @ abi.t1

            if line >=u CORE_MAX_CPUS then
                t0 = 0
                mem64[out + devt.CpuTelemetry.busy_ns] = t0
                mem64[out + devt.CpuTelemetry.switches] = t0
                mem64[out + devt.CpuTelemetry.syscalls] = t0
                mem64[out + devt.CpuTelemetry.irqs] = t0
                ret
            end

            t0 := line
            t0 <<= 6                                    // * CpuTelemLine.SIZE (64)
            addr @line, cpu_telem
            line += t0

            retries = 64
        .retry:
            if_arch aarch64
                ldar @seq1:32, [@line]
            elseif_arch x86
                mov @seq1:32, dword [@line]
            end
            t0 = seq1
            t0 &= 1
            if t0 ~= 0 then
                if retries >u 1 then
                    retries -= 1
                    if_arch x86
                        pause
                    elseif_arch aarch64
                        yield
                    end
                    goto .retry
                end
            end

            t0 = mem64[line + CpuTelemLine.busy_ns]
            t1 = mem64[line + CpuTelemLine.switches]
            mem64[out + devt.CpuTelemetry.busy_ns] = t0
            mem64[out + devt.CpuTelemetry.switches] = t1
            t0 = mem64[line + CpuTelemLine.syscalls]
            t1 = mem64[line + CpuTelemLine.irqs]
            mem64[out + devt.CpuTelemetry.syscalls] = t0
            mem64[out + devt.CpuTelemetry.irqs] = t1

            if_arch aarch64
                dmb ishld
            elseif_arch x86
            end
            seq2:32 = mem32[line + CpuTelemLine.seq]

            t0 = seq1
            t0 &= 1
            if t0 == 0 then
                if seq1:32 == seq2:32 then
                    ret
                end
            end

            retries -= 1
            if retries ~= 0 then
                if_arch x86
                    pause
                elseif_arch aarch64
                    yield
                end
                goto .retry
            end
            ret
        end

    // core_fill_sys_telemetry(arg0=out_va, cpu) -> ret0=err
    // Populates kernel-side fields of a 168-byte SysTelemetry struct at kernel buffer `out_va`.
    align 4
    contract core_fill_sys_telemetry
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    core_fill_sys_telemetry:
        do
            let in_out @ abi.arg0
            let out @ abi.s0, i @ abi.s1, c1 @ abi.s2, c2 @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if in_out == 0 then
                r0 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(cpu_tmp: u8[32], ncpus: u64), align 16
                out = in_out
                a0 := out
                movi @a1, devt.SysTelemetry.SIZE
                invoke smem.zero

                invoke timer.timer_now_ns
                mem64[out + devt.SysTelemetry.uptime_ns] = r0

                addr @t0, core_online_cpus
                t1 = mem64[t0]
                if t1 == 0 then
                    t1 = 1
                end
                if t1 >u CORE_MAX_CPUS then
                    t1 = CORE_MAX_CPUS
                end
                mem32[out + devt.SysTelemetry.cpu_count] = t1:32
                mem64[stack + frame.ncpus] = t1

                t0 = CORE_ARCH_ID
                mem32[out + devt.SysTelemetry.arch_id] = t0:32

                invoke pmm.pmm_get_total_pages
                mem64[out + devt.SysTelemetry.mem_total_pages] = r0

                invoke pmm.pmm_stats
                mem64[out + devt.SysTelemetry.mem_free_pages] = r0
                mem64[out + devt.SysTelemetry.mem_admiss_pages] = r1

                invoke plat.plat_get_info
                t0:32 = mem32[r0 + pt.PlatformInfo.iommu_flags]
                mem32[out + devt.SysTelemetry.iommu_flags] = t0:32

                // Snapshot live kernel object pools under core_lock (rank LOCK_RANK_JOB)
                invoke core_lock_take
                saved := r0

                // 1. Live Jobs & committed user memory
                i = 0
                c1 = 0
                c2 = 0
                while i <u st.MAX_JOBS do
                    t0 = i
                    invoke job_slot
                    t1:32 = mem32[t0 + st.JobObj.in_use]
                    if t1:32 == 1 then
                        c1 += 1
                        t1 = mem64[t0 + st.JobObj.mem_committed]
                        c2 += t1
                    end
                    i += 1
                end
                mem32[out + devt.SysTelemetry.job_count] = c1:32
                mem64[out + devt.SysTelemetry.mem_user_bytes] = c2

                // 2. Live VmObjs & summed VMO bytes
                i = 0
                c1 = 0
                c2 = 0
                while i <u st.MAX_VMOBJS do
                    t0 = i
                    invoke vmo_slot
                    t1:32 = mem32[t0 + st.VmObjRec.in_use]
                    if t1:32 ~= 0 then
                        c1 += 1
                        t1 = mem64[t0 + st.VmObjRec.size_bytes]
                        c2 += t1
                    end
                    i += 1
                end
                mem32[out + devt.SysTelemetry.vmo_count] = c1:32
                mem64[out + devt.SysTelemetry.mem_vmo_bytes] = c2

                // 3. Active Procs & occupied handle slots
                i = 0
                c1 = 0
                c2 = 0
                while i <u st.MAX_PROCS do
                    t0 = i
                    invoke proc_slot
                    t1:32 = mem32[t0 + st.ProcObj.state]
                    if t1:32 == st.PROC_ALIVE then
                        c1 += 1
                        a2 = 0
                        while a2 <u st.MAX_HANDLES_PER_PROC do
                            a0 := i
                            a1 := a2
                            invoke handle_slot_ptr
                            t1 = mem16[r0 + st.HandleEntry.obj_kind]
                            if t1 ~= 0 then
                                c2 += 1
                            end
                            a2 += 1
                        end
                    end
                    i += 1
                end
                mem32[out + devt.SysTelemetry.proc_count] = c1:32
                mem32[out + devt.SysTelemetry.handle_count] = c2:32

                // 4. Live non-idle user Threads (total, runnable/running, blocked)
                i = 0
                c1 = 0
                c2 = 0
                a2 = 0
                while i <u st.MAX_THREADS do
                    t0 = i
                    invoke thread_slot
                    t1:32 = mem32[t0 + st.ThreadObj.in_use]
                    if t1:32 ~= 0 then
                        t1:32 = mem32[t0 + st.ThreadObj.is_user]
                        if t1:32 ~= 0 then
                            t1:32 = mem32[t0 + st.ThreadObj.state]
                            if t1:32 ~= st.THREAD_DEAD then
                                if t1:32 ~= st.THREAD_UNUSED then
                                    c1 += 1
                                    if t1:32 == st.THREAD_RUNNING then
                                        c2 += 1
                                    elseif t1:32 == st.THREAD_RUNNABLE then
                                        c2 += 1
                                    elseif t1:32 == st.THREAD_BLOCKED then
                                        a2 += 1
                                    end
                                end
                            end
                        end
                    end
                    i += 1
                end
                mem32[out + devt.SysTelemetry.thread_count] = c1:32
                mem32[out + devt.SysTelemetry.runnable_threads] = c2:32
                mem32[out + devt.SysTelemetry.blocked_threads] = a2:32

                a0 := saved
                invoke core_lock_release

                // 5. Sum per-CPU switches, syscalls & IRQs from lock-free SeqLock snapshots (ZERO locks!)
                i = 0
                c1 = 0                                  // ctx_switches
                c2 = 0                                  // syscalls_total
                saved = 0                               // irqs_total
                while i <u CORE_MAX_CPUS do
                    t0 = mem64[stack + frame.ncpus]
                    if i >=u t0 then
                        break
                    end
                    a0 := i
                    addr_stack @a1, frame.cpu_tmp
                    invoke core_read_cpu_telem_snapshot
                    addr_stack @t0, frame.cpu_tmp
                    t1 = mem64[t0 + devt.CpuTelemetry.switches]
                    c1 += t1
                    t1 = mem64[t0 + devt.CpuTelemetry.syscalls]
                    c2 += t1
                    t1 = mem64[t0 + devt.CpuTelemetry.irqs]
                    saved += t1
                    i += 1
                end
                mem64[out + devt.SysTelemetry.ctx_switches] = c1
                mem64[out + devt.SysTelemetry.syscalls_total] = c2
                mem64[out + devt.SysTelemetry.irqs_total] = saved

                r0 = err.OK
            end
            ret
        end

    // core_fill_cpu_telemetry(arg0=out_va, arg1=max_cpus, cpu) -> ret0=count
    // Populates up to min(core_online_cpus, max_cpus, CORE_MAX_CPUS) CpuTelemetry (32 B) structs
    // into kernel buffer `out_va` via lock-free SeqLock snapshots (ZERO locks!).
    align 4
    contract core_fill_cpu_telemetry
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    core_fill_cpu_telemetry:
        do
            let in_out @ abi.arg0, in_max @ abi.arg1
            let out @ abi.s0, n @ abi.s1, cid @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if in_out == 0 then
                r0 = 0
                ret
            end
            if in_max == 0 then
                r0 = 0
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                out = in_out
                n = in_max

                addr @t0, core_online_cpus
                t1 = mem64[t0]
                if t1 == 0 then
                    t1 = 1
                end
                if t1 >u CORE_MAX_CPUS then
                    t1 = CORE_MAX_CPUS
                end
                if n >u t1 then
                    n := t1
                end

                cid = 0
                while cid <u n do
                    a0 := cid
                    t0 := cid
                    t0 <<= 5                            // * CpuTelemetry.SIZE (32)
                    a1 := out
                    a1 += t0
                    invoke core_read_cpu_telem_snapshot
                    cid += 1
                end

                r0 := n
            end
            ret
        end

    // core_fill_proc_telemetry(arg0=out_va, arg1=max_procs, cpu) -> ret0=count
    // Populates up to min(max_procs, TELEM_MAX_PROCS) ProcTelemetry (88 B) structs into kernel buffer `out_va`.
    align 4
    contract core_fill_proc_telemetry
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
    core_fill_proc_telemetry:
        do
            let in_out @ abi.arg0, in_max @ abi.arg1
            let out @ abi.s0, max_p @ abi.s1, pidx @ abi.s2, cnt @ abi.s3, dst @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if in_out == 0 then
                r0 = 0
                ret
            end
            if in_max == 0 then
                r0 = 0
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(saved: u64, job_mem: u64, sp_i: u64, vma_n: u64), align 16
                out = in_out
                max_p = in_max
                if max_p >u devt.TELEM_MAX_PROCS then
                    max_p = devt.TELEM_MAX_PROCS
                end

                invoke core_lock_take
                mem64[stack + frame.saved] = r0

                pidx = 0
                cnt = 0
                while pidx <u st.MAX_PROCS do
                    if cnt >=u max_p then
                        break
                    end
                    t0 = pidx
                    invoke proc_slot
                    t1:32 = mem32[t0 + st.ProcObj.state]
                    if t1:32 ~= st.PROC_ALIVE then
                        pidx += 1
                        continue
                    end

                    // Compute dst = out + cnt * ProcTelemetry.SIZE and zero it
                    dst = cnt
                    movi @t1, devt.ProcTelemetry.SIZE
                    dst *= t1
                    dst += out
                    a0 := dst
                    a1 = devt.ProcTelemetry.SIZE
                    invoke smem.zero

                    t0 = pidx
                    invoke proc_slot
                    a0 = mem64[t0 + st.ProcObj.id]
                    mem64[dst + devt.ProcTelemetry.pid] = a0
                    a0:32 = mem32[t0 + st.ProcObj.live_threads]
                    mem32[dst + devt.ProcTelemetry.threads] = a0:32
                    a1:32 = mem32[t0 + st.ProcObj.vmspace_idx]
                    mem64[stack + frame.sp_i] = a1
                    a2:32 = mem32[t0 + st.ProcObj.job_idx]

                    t1 = 0
                    mem64[stack + frame.job_mem] = t1
                    if a2:32 <u st.MAX_JOBS then
                        t0 := a2
                        invoke job_slot
                        a0 = mem64[t0 + st.JobObj.id]
                        mem64[dst + devt.ProcTelemetry.job_id] = a0
                        a0 = mem64[t0 + st.JobObj.mem_limit]
                        mem64[dst + devt.ProcTelemetry.job_mem_limit] = a0
                        a0 = mem64[t0 + st.JobObj.mem_committed]
                        mem64[stack + frame.job_mem] = a0
                    end

                    // Sum ThreadObj.cpu_ns and check whether any live thread is RUNNING/RUNNABLE
                    a1 = 0
                    a2 = 0
                    a3 = 0
                    while a1 <u st.MAX_THREADS do
                        t0 := a1
                        invoke thread_slot
                        t1:32 = mem32[t0 + st.ThreadObj.in_use]
                        if t1:32 ~= 0 then
                            t1:32 = mem32[t0 + st.ThreadObj.is_user]
                            if t1:32 ~= 0 then
                                t1:32 = mem32[t0 + st.ThreadObj.proc_idx]
                                if t1:32 == pidx:32 then
                                    t1 = mem64[t0 + st.ThreadObj.cpu_ns]
                                    a2 += t1
                                    t1:32 = mem32[t0 + st.ThreadObj.state]
                                    if t1:32 == st.THREAD_RUNNING then
                                        a3 = devt.PROC_STAT_F_RUNNING
                                    elseif t1:32 == st.THREAD_RUNNABLE then
                                        a3 = devt.PROC_STAT_F_RUNNING
                                    end
                                end
                            end
                        end
                        a1 += 1
                    end
                    mem64[dst + devt.ProcTelemetry.cpu_ns] = a2
                    t0 = st.PROC_ALIVE
                    t0 <<= 8
                    t0 |= a3
                    mem32[dst + devt.ProcTelemetry.state_flags] = t0:32

                    // Sum mapped VMA bytes across VmSpace (falling back to Job.mem_committed if 0)
                    a2 = 0
                    a3 = 0
                    a1 = mem64[stack + frame.sp_i]
                    if a1 <u st.MAX_VMSPACES then
                        t0 := a1
                        invoke space_slot
                        a3:32 = mem32[t0 + st.VmSpaceRec.vma_count]
                        if a3 >u st.MAX_VMAS_PER_SPACE then
                            a3 = st.MAX_VMAS_PER_SPACE
                        end
                        mem64[stack + frame.vma_n] = a3
                        a4 = 0
                        while a4 <u a3 do
                            a0 = mem64[stack + frame.sp_i]
                            a1 := a4
                            invoke vma_ptr
                            t0:32 = mem32[r0 + st.VmaNode.vmo_idx]
                            movi @t1, 0xffffffff
                            if t0:32 ~= t1:32 then
                                t0 = mem64[r0 + st.VmaNode.usable_start]
                                t1 = mem64[r0 + st.VmaNode.usable_end]
                                if t1 >u t0 then
                                    t1 -= t0
                                    a2 += t1
                                end
                            end
                            a4 += 1
                            a3 = mem64[stack + frame.vma_n]
                        end
                    end
                    if a2 == 0 then
                        a2 = mem64[stack + frame.job_mem]
                    end
                    mem32[dst + devt.ProcTelemetry.vma_count] = a3:32
                    mem64[dst + devt.ProcTelemetry.mem_bytes] = a2

                    // Count occupied HandleEntry slots in this process
                    a2 = 0
                    a3 = 0
                    while a3 <u st.MAX_HANDLES_PER_PROC do
                        a0 := pidx
                        a1 := a3
                        invoke handle_slot_ptr
                        t1 = mem16[r0 + st.HandleEntry.obj_kind]
                        if t1 ~= 0 then
                            a2 += 1
                        end
                        a3 += 1
                    end
                    mem32[dst + devt.ProcTelemetry.handles] = a2:32

                    // Copy up to 31 bytes of ProcObj.name + NUL terminator
                    t0 = pidx
                    invoke proc_slot
                    a1 := t0
                    a1 += st.ProcObj.name
                    a0 := dst
                    a0 += devt.ProcTelemetry.name
                    a2 = 0
                    while a2 <u 31 do
                        t0 = mem8[a1 + a2]
                        if t0 == 0 then
                            break
                        end
                        mem8[a0 + a2] = t0
                        a2 += 1
                    end
                    t0 = 0
                    mem8[a0 + a2] = t0

                    cnt += 1
                    pidx += 1
                end

                a0 = mem64[stack + frame.saved]
                invoke core_lock_release
                r0 := cnt
            end
            ret
        end

    // ---- L3 -> L4 Thin Bridge Primitives & Verified Device Callback Dispatch ----

    // core_set_dev_callbacks(arg0=tbl_ptr) — L5 registers [teardown_fn, poll_fn] table at boot
    align 4
    contract core_set_dev_callbacks
        inputs    abi.arg0
        outputs   none
        clobbers  abi.t0
        stack_max 0
        stack_net 0
    end
    core_set_dev_callbacks:
        do
            let ptr @ abi.arg0, t0 @ abi.t0
            addr @t0, dev_cb_ptr
            mem64[t0] = ptr
            ret
        end

    // core_call_dev_teardown(arg0=proc_idx, cpu) — invoke registered L4 teardown callback (outside core_lock!)
    align 4
    contract core_call_dev_teardown
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 416
        stack_net 0
    end
    core_call_dev_teardown:
        do
            let pidx @ abi.arg0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @t0, dev_cb_ptr
                t1 = mem64[t0]
                if t1 ~= 0 then
                    t0 = mem64[t1 + 0]
                    if t0 ~= 0 then
                        invoke_ind @t0 // advise:contract lt.cb_dev_teardown_fn
                    end
                end
            end
            ret
        end

    // core_destroy_user_root(arg0=root_pa, cpu) — Frees all private user PT pages bottom-up (NEVER touches kernel upper half!)
    align 4
    contract core_destroy_user_root
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    core_destroy_user_root:
        do
            let in_root @ abi.arg0
            let rpa @ abi.s0, i4 @ abi.s1, l3 @ abi.s2, i3 @ abi.s3, l2 @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0, t1 @ abi.t1

            if in_root == 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(i2: u64), align 16
                rpa = in_root
                i4 = 0
                while i4 <u CORE_USER_L4_END do
                    movi @t0, typ.RUBY_HHDM_BASE
                    t0 += rpa
                    t1 = mem64[t0 + i4 * 8]
                    t0 = t1
                    t0 &= 1
                    if t0 ~= 0 then
                        movi @t0, CORE_PT_ADDR_MASK
                        l3 = t1
                        l3 &= t0
                        i3 = 0
                        while i3 <u 512 do
                            movi @t0, typ.RUBY_HHDM_BASE
                            t0 += l3
                            t1 = mem64[t0 + i3 * 8]
                            t0 = t1
                            t0 &= 1
                            if t0 ~= 0 then
                                movi @t0, CORE_PT_ADDR_MASK
                                l2 = t1
                                l2 &= t0
                                t0 = 0
                                mem64[stack + frame.i2] = t0
                                while t0 <u 512 do
                                    movi @a0, typ.RUBY_HHDM_BASE
                                    a0 += l2
                                    t1 = mem64[a0 + t0 * 8]
                                    a0 = t1
                                    a0 &= 1
                                    if a0 ~= 0 then
                                        a0 = t1
                                        a0 &= CORE_HUGE_MASK
                                        if a0 ~= CORE_HUGE_VAL then
                                            movi @a0, CORE_PT_ADDR_MASK
                                            a0 &= t1
                                            a1 = 0
                                            invoke pmm.pmm_free_order
                                        end
                                    end
                                    t0 = mem64[stack + frame.i2]
                                    t0 += 1
                                    mem64[stack + frame.i2] = t0
                                end
                                a0 := l2
                                a1 = 0
                                invoke pmm.pmm_free_order
                            end
                            i3 += 1
                        end
                        a0 := l3
                        a1 = 0
                        invoke pmm.pmm_free_order
                    end
                    i4 += 1
                end
                a0 := rpa
                a1 = 0
                invoke pmm.pmm_free_order
            end
            ret
        end

    // core_reap_step(cpu) — Single-instance two-phase SMP deferred reaper (NO spinlocks held by caller!)
    // Safely recycles ThreadObj (keeping bound kstacks), ProcObj (preserving FaultRecord while ref_count>0),
    // VmSpace (after idle root detach & ASID flush), VmObj (HHDM unseal + batched global TLB shootdown + PMM free),
    // and JobObj (iterative parent cascade once ref_count==0 && mem_committed==0 && runnable_cnt==0).
    // reap_jobs_cascade_locked() — leaf-first iterative JobObj cascade (never Root Job 0); caller holds core_lock(1)
    align 4
    contract reap_jobs_cascade_locked
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.ret0, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    reap_jobs_cascade_locked:
        do
            let i @ abi.s0, j @ abi.s1, p @ abi.s2, prog @ abi.s3
            let a0 @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                j = 0
                prog = 1
                while prog ~= 0 do
                    if j >=u st.MAX_JOBS then
                        break
                    end
                    prog = 0
                    i = 1
                    while i <u st.MAX_JOBS do
                        t0 = i
                        invoke job_slot
                        p := t0
                        t0:32 = mem32[p + st.JobObj.in_use]
                        if t0:32 ~= 0 then
                            t0:32 = mem32[p + st.JobObj.ref_count]
                            if t0:32 == 0 then
                                t0 = mem64[p + st.JobObj.mem_committed]
                                if t0 == 0 then
                                    t0:32 = mem32[p + st.JobObj.runnable_cnt]
                                    if t0:32 == 0 then
                                        a0:32 = mem32[p + st.JobObj.parent_idx]
                                        invoke job_ref_dec_locked
                                        t0 = 0
                                        mem32[p + st.JobObj.in_use] = t0:32
                                        mem64[p + st.JobObj.id] = t0
                                        mem32[p + st.JobObj.parent_idx] = t0:32
                                        prog = 1
                                    end
                                end
                            end
                        end
                        i += 1
                    end
                    j += 1
                end
            end
            ret
        end

    align 4
    contract core_reap_step
        inputs    cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 352
        stack_net 0
    end
    core_reap_step:
        do
            let i @ abi.s0, j @ abi.s1, saved @ abi.s2, sp_n @ abi.s3, vm_n @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(need_sd: u64, sub_sv: u64, p_ptr: u64), align 16
                // Non-blocking single-instance gate (guards BSS batch arrays & prevents redundant SMP work)
                addr @a0, core_reap_busy
                a1 = 1
                invoke atom.exchange_u64
                if r0 ~= 0 then
                    goto .busy_ret
                end
                sp_n = 0
                vm_n = 0
                t0 = 0
                mem64[stack + frame.need_sd] = t0

                // ==== PHASE 1: Scan & detach under core_lock(1) ====
                invoke core_lock_take
                saved := r0

                // 1A. Reap THREAD_DEAD threads under sched_lock (proves core_sched_finish_switch completed!)
                addr @a0, sched_lock
                a1 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_take
                mem64[stack + frame.sub_sv] = r0

                addr @t0, core_online_cpus
                i = mem64[t0]                           // skip idle slots 0..online_cpus-1
                while i <u st.MAX_THREADS do
                    t0 = i
                    invoke thread_slot
                    a0:32 = mem32[t0 + st.ThreadObj.in_use]
                    if a0:32 ~= 0 then
                        a0:32 = mem32[t0 + st.ThreadObj.state]
                        if a0:32 == st.THREAD_DEAD then
                            a0:32 = mem32[t0 + st.ThreadObj.on_cpu]
                            if a0:32 == 0 then
                                // Verify no CPU still lists tid as cpu_cur_tid[*]
                                a1 = 0
                                a2 = 0
                                addr @t1, core_online_cpus
                                a3 = mem64[t1]
                                while a1 <u a3 do
                                    addr @t1, cpu_cur_tid
                                    t1:32 = mem32[t1 + a1 * 4]
                                    if t1:32 == i:32 then
                                        a2 = 1
                                        break
                                    end
                                    a1 += 1
                                end
                                if a2 == 0 then
                                    mem64[stack + frame.p_ptr] = t0
                                    t0:32 = mem32[t0 + st.ThreadObj.proc_idx]
                                    invoke proc_slot
                                    j := t0
                                    t0 = mem64[stack + frame.p_ptr]
                                    a2:32 = mem32[j + st.ProcObj.state]
                                    if a2:32 ~= st.PROC_SUSPENDED then
                                        a2:32 = mem32[j + st.ProcObj.live_threads]
                                        if a2:32 ~= 0 then
                                            a2:32 -= 1
                                            mem32[j + st.ProcObj.live_threads] = a2:32
                                        end
                                        // Recycle ThreadObj slot while preserving permanently bound kstack_top & kstack_slot!
                                        t1 = 0
                                        mem32[t0 + st.ThreadObj.in_use] = t1:32
                                        mem32[t0 + st.ThreadObj.state] = t1:32
                                        mem32[t0 + st.ThreadObj.proc_idx] = t1:32
                                        mem32[t0 + st.ThreadObj.job_idx] = t1:32
                                        mem64[t0 + st.ThreadObj.wake_deadline] = t1
                                        mem64[t0 + st.ThreadObj.futex_vmo_id] = t1
                                        mem64[t0 + st.ThreadObj.futex_space_id] = t1
                                        mem32[t0 + st.ThreadObj.port_wait_idx] = t1:32
                                    end
                                end
                            end
                        end
                    end
                    i += 1
                end

                addr @a0, sched_lock
                a1 = mem64[stack + frame.sub_sv]
                a2 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_release

                // 1B & 1C. Detach execution resources & reclaim terminal ProcObjs (NEVER PID 1!)
                i = 2
                while i <u st.MAX_PROCS do
                    t0 = i
                    invoke proc_slot
                    mem64[stack + frame.p_ptr] = t0
                    a0:32 = mem32[t0 + st.ProcObj.state]
                    match a0
                    when st.PROC_EXITED, st.PROC_FAULTED then
                    else
                        goto .next_proc
                    end

                    // Ensure no pending or in-progress L4 device teardown for pidx `i`!
                    addr @t1, dev_teardown_pending
                    a0 = mem8[t1 + i]
                    if a0 ~= 0 then
                        goto .next_proc
                    end

                    // 1B: Detach VmSpace & drop alive ref once ZERO threads remain for pidx `i`
                    a0:32 = mem32[t0 + st.ProcObj.pad0]
                    if a0:32 == 0 then
                        j = 0
                        a2 = 0
                        while j <u st.MAX_THREADS do
                            t0 = j
                            invoke thread_slot
                            a3:32 = mem32[t0 + st.ThreadObj.in_use]
                            if a3:32 ~= 0 then
                                a3:32 = mem32[t0 + st.ThreadObj.proc_idx]
                                if a3:32 == i:32 then
                                    a2 = 1
                                    break
                                end
                            end
                            j += 1
                        end
                        if a2 ~= 0 then
                            goto .next_proc
                        end
                        // All threads of pidx `i` are completely reaped & off-CPU!
                        t0 = mem64[stack + frame.p_ptr]
                        a0 = 1
                        mem32[t0 + st.ProcObj.pad0] = a0:32
                        a1:32 = mem32[t0 + st.ProcObj.vmspace_idx]
                        movi @a0, PROC_VMSPACE_NONE
                        mem32[t0 + st.ProcObj.vmspace_idx] = a0:32
                        if a1:32 <u st.MAX_VMSPACES then
                            t0 := a1
                            invoke space_slot
                            a2:32 = mem32[t0 + st.VmSpaceRec.ref_count]
                            if a2:32 ~= 0 then
                                a2:32 -= 1
                                mem32[t0 + st.VmSpaceRec.ref_count] = a2:32
                            end
                            t0 = mem64[stack + frame.p_ptr]
                        end
                        // Drop ProcObj's alive execution ref (if overseer holds k_proc_h, FaultRecord stays readable!)
                        a2:32 = mem32[t0 + st.ProcObj.ref_count]
                        if a2:32 ~= 0 then
                            a2:32 -= 1
                            mem32[t0 + st.ProcObj.ref_count] = a2:32
                        end
                    end

                    // 1C: Reclaim ProcObj slot ONLY once exec detached (pad0==1) AND ref_count == 0!
                    t0 = mem64[stack + frame.p_ptr]
                    a0:32 = mem32[t0 + st.ProcObj.ref_count]
                    if a0:32 == 0 then
                        // Clear any PortBindRec targeting (OBJ_PROC, i) under ipc_lock(5)!
                        invoke ipc_lock_take
                        mem64[stack + frame.sub_sv] = r0
                        a0 = typ.OBJ_PROC
                        a1 := i
                        invoke ipc_clear_binds_for_obj_locked
                        a0 = mem64[stack + frame.sub_sv]
                        invoke ipc_lock_release

                        // Drop ProcObj's Job ref and mark ProcObj slot PROC_UNUSED!
                        t0 = mem64[stack + frame.p_ptr]
                        a0:32 = mem32[t0 + st.ProcObj.job_idx]
                        invoke job_ref_dec_locked
                        t0 = mem64[stack + frame.p_ptr]
                        a0 = 0
                        mem32[t0 + st.ProcObj.state] = a0:32
                        mem64[t0 + st.ProcObj.id] = a0
                        mem32[t0 + st.ProcObj.pad0] = a0:32
                        mem32[t0 + st.ProcObj.fault_latched] = a0:32
                        mem32[t0 + st.ProcObj.job_idx] = a0:32
                        movi @a0, PROC_VMSPACE_NONE
                        mem32[t0 + st.ProcObj.vmspace_idx] = a0:32
                    end

                .next_proc:
                    i += 1
                end

                // 1D. Collect dead VmSpaces (in_use==1 && ref_count==0), detaching VMAs & dropping VmObj refs!
                i = 0
                while i <u st.MAX_VMSPACES do
                    if sp_n >=u REAP_MAX_SPACES then
                        break
                    end
                    t0 = i
                    invoke space_slot
                    a0:32 = mem32[t0 + st.VmSpaceRec.in_use]
                    if a0:32 == 1 then
                        a0:32 = mem32[t0 + st.VmSpaceRec.ref_count]
                        if a0:32 == 0 then
                            a0 = 2                      // reaping
                            mem32[t0 + st.VmSpaceRec.in_use] = a0:32
                            a1:32 = mem32[t0 + st.VmSpaceRec.vma_count]
                            a0 = 0
                            mem32[t0 + st.VmSpaceRec.vma_count] = a0:32
                            mem64[stack + frame.p_ptr] = t0
                            mem64[stack + frame.sub_sv] = a1

                            // Drop every VMA's VmObj map_count, write_maps & ref_count!
                            j = 0
                            while j <u a1 do
                                a0 := i
                                a1 := j
                                invoke vma_ptr
                                a2 := r0
                                a0:32 = mem32[a2 + st.VmaNode.vmo_idx]
                                a1:32 = mem32[a2 + st.VmaNode.prot]
                                invoke core_vmo_unmap_ref_locked
                                a1 = mem64[stack + frame.sub_sv]
                                j += 1
                            end

                            // Stash for Phase 2 off-lock ASID flush + PT reclamation
                            t0 = mem64[stack + frame.p_ptr]
                            addr @t1, reap_sp_idx
                            mem32[t1 + sp_n * 4] = i:32
                            a0:32 = mem32[t0 + st.VmSpaceRec.asid]
                            addr @t1, reap_sp_asid
                            mem32[t1 + sp_n * 4] = a0:32
                            a0 = mem64[t0 + st.VmSpaceRec.root_pa]
                            addr @t1, reap_sp_root
                            mem64[t1 + sp_n * 8] = a0
                            sp_n += 1
                        end
                    end
                    i += 1
                end

                // 1E. Collect dead VmObjs (in_use==1 && ref_count==0 && map_count==0 && !RING_PINNED)!
                i = 0
                while i <u st.MAX_VMOBJS do
                    if vm_n >=u REAP_MAX_VMOS then
                        break
                    end
                    t0 = i
                    invoke vmo_slot
                    a0:32 = mem32[t0 + st.VmObjRec.in_use]
                    if a0:32 == 1 then
                        a0:32 = mem32[t0 + st.VmObjRec.ref_count]
                        if a0:32 == 0 then
                            a0:32 = mem32[t0 + st.VmObjRec.map_count]
                            if a0:32 == 0 then
                                a0 = mem16[t0 + st.VmObjRec.flags]
                                a1 = a0
                                a1 &= mm.VMO_F_RING_PINNED
                                if a1 == 0 then
                                    a1 = 2              // reaping
                                    mem32[t0 + st.VmObjRec.in_use] = a1:32
                                    mem64[stack + frame.p_ptr] = t0
                                    // If VMO_F_SEALED_EXEC or VMO_F_SEALED_RO (non-MMIO): restore HHDM RW+NX BEFORE global shootdown + PMM free!
                                    a2 = mem16[t0 + st.VmObjRec.kind]
                                    a1 = a0
                                    a1 &= mm.VMO_F_SEALED_EXEC | mm.VMO_F_SEALED_RO
                                    if a2 == mm.VMO_KIND_MMIO then
                                        a1 = 0
                                    end
                                    if a1 ~= 0 then
                                        j = 0
                                        a2 = mem64[t0 + st.VmObjRec.page_count]
                                        while j <u a2 do
                                            t0 = mem64[stack + frame.p_ptr]
                                            t1 = mem64[t0 + st.VmObjRec.pages_pa_va]
                                            a0 = mem64[t1 + j * 8]
                                            a1 = 0      // restore RW+NX!
                                            invoke vmm.vmm_hhdm_set_ro
                                            t0 = mem64[stack + frame.p_ptr]
                                            a2 = mem64[t0 + st.VmObjRec.page_count]
                                            j += 1
                                        end
                                        t1 = 1
                                        mem64[stack + frame.need_sd] = t1
                                    end
                                    addr @t1, reap_vm_idx
                                    mem32[t1 + vm_n * 4] = i:32
                                    vm_n += 1
                                end
                            end
                        end
                    end
                    i += 1
                end

                // 1F. Reap dead JobObjs (leaf-first iterative cascade, never Root Job 0!)
                invoke reap_jobs_cascade_locked

                a0 := saved
                invoke core_lock_release

                // ==== PHASE 2: Off-lock batched TLB shootdown + PT & PMM page freeing ====
                t0 = mem64[stack + frame.need_sd]
                if t0 ~= 0 then
                    invoke core_tlb_shootdown_all
                end

                i = 0
                while i <u sp_n do
                    addr @t0, reap_sp_asid
                    a0:32 = mem32[t0 + i * 4]
                    invoke tlb.tlb_flush_user_asid
                    addr @t0, reap_sp_root
                    a0 = mem64[t0 + i * 8]
                    invoke core_destroy_user_root
                    i += 1
                end

                i = 0
                while i <u vm_n do
                    addr @t0, reap_vm_idx
                    t0:32 = mem32[t0 + i * 4]
                    invoke vmo_slot
                    mem64[stack + frame.p_ptr] = t0
                    a0 = mem16[t0 + st.VmObjRec.kind]
                    if a0 ~= mm.VMO_KIND_MMIO then
                        a2 = mem64[t0 + st.VmObjRec.page_count]
                        j = 0
                        while j <u a2 do
                            t0 = mem64[stack + frame.p_ptr]
                            t1 = mem64[t0 + st.VmObjRec.pages_pa_va]
                            a0 = mem64[t1 + j * 8]
                            a1 = 0
                            invoke pmm.pmm_free_order   // safely skips pinned/quarantined frames!
                            t0 = mem64[stack + frame.p_ptr]
                            a2 = mem64[t0 + st.VmObjRec.page_count]
                            j += 1
                        end
                        t0 = mem64[stack + frame.p_ptr]
                        a0 = mem64[t0 + st.VmObjRec.page_count]
                        a0 <<= 3
                        invoke bytes_to_buddy_order
                        a1 := r0
                        t0 = mem64[stack + frame.p_ptr]
                        a0 = mem64[t0 + st.VmObjRec.pages_pa_va]
                        movi @t1, typ.RUBY_HHDM_BASE
                        a0 -= t1
                        invoke pmm.pmm_free_order
                    end
                    i += 1
                end

                // ==== PHASE 3: Finalize slots, uncharge Jobs & run final Job cascade ====
                t0 = sp_n
                t0 |= vm_n
                if t0 ~= 0 then
                    invoke core_lock_take
                    saved := r0

                    i = 0
                    while i <u sp_n do
                        addr @t0, reap_sp_idx
                        t0:32 = mem32[t0 + i * 4]
                        invoke space_slot
                        mem64[stack + frame.p_ptr] = t0
                        a0:32 = mem32[t0 + st.VmSpaceRec.owner_job_idx]
                        invoke job_ref_dec_locked
                        t0 = mem64[stack + frame.p_ptr]
                        a0 = 0
                        mem32[t0 + st.VmSpaceRec.in_use] = a0:32
                        mem64[t0 + st.VmSpaceRec.root_pa] = a0
                        mem64[t0 + st.VmSpaceRec.id] = a0
                        i += 1
                    end

                    i = 0
                    while i <u vm_n do
                        addr @t0, reap_vm_idx
                        t0:32 = mem32[t0 + i * 4]
                        invoke vmo_slot
                        mem64[stack + frame.p_ptr] = t0
                        a0 = mem16[t0 + st.VmObjRec.kind]
                        if a0 ~= mm.VMO_KIND_MMIO then
                            a0:32 = mem32[t0 + st.VmObjRec.owner_job_idx]
                            a1 = mem64[t0 + st.VmObjRec.size_bytes]
                            invoke core_job_uncharge_locked
                        end
                        t0 = mem64[stack + frame.p_ptr]
                        a0:32 = mem32[t0 + st.VmObjRec.owner_job_idx]
                        invoke job_ref_dec_locked
                        t0 = mem64[stack + frame.p_ptr]
                        a0 = 0
                        mem32[t0 + st.VmObjRec.in_use] = a0:32
                        mem64[t0 + st.VmObjRec.id] = a0
                        mem64[t0 + st.VmObjRec.pages_pa_va] = a0
                        mem16[t0 + st.VmObjRec.kind] = a0
                        mem16[t0 + st.VmObjRec.flags] = a0
                        i += 1
                    end

                    // Final Job cascade now that VmSpaces/VmObjs have uncharged & dropped Job refs!
                    invoke reap_jobs_cascade_locked

                    a0 := saved
                    invoke core_lock_release
                end

                addr @a0, core_reap_busy
                a1 = 0
                invoke atom.store_release_u64
            .busy_ret:
            end
            ret
        end

    // core_drain_dev_teardowns(cpu) — claim pending per-proc teardowns, invoke L4 teardown, then run deferred reaper!
    align 4
    contract core_drain_dev_teardowns
        inputs    cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 480
        stack_net 0
    end
    core_drain_dev_teardowns:
        do
            let i @ abi.s0, saved @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @a0, dev_teardown_any
                a1 = mem64[a0]
                if a1 ~= 0 then
                .drain_next:
                    invoke core_lock_take
                    saved := r0

                    addr @t0, dev_teardown_pending
                    i = 0
                    while i <u st.MAX_PROCS do
                        t1 = mem8[t0 + i]
                        if t1 == 1 then
                            t1 = 2
                            mem8[t0 + i] = t1
                            goto .got_one
                        end
                        i += 1
                    end
                    addr @t0, dev_teardown_any
                    t1 = 0
                    mem64[t0] = t1
                    a0 := saved
                    invoke core_lock_release
                    goto .reap

                .got_one:
                    a0 := saved
                    invoke core_lock_release

                    a0 := i
                    invoke core_call_dev_teardown

                    invoke core_lock_take
                    saved := r0
                    addr @t0, dev_teardown_pending
                    t1 = 0
                    mem8[t0 + i] = t1
                    a0 := saved
                    invoke core_lock_release
                    goto .drain_next
                end
            .reap:
                invoke core_reap_step
            end
            ret
        end

    // core_call_dev_poll(cpu) — drain pending teardowns + invoke registered L4 device poll callback
    align 4
    contract core_call_dev_poll
        inputs    cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 512
        stack_net 0
    end
    core_call_dev_poll:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, locals(sv: u64), align 16
                invoke core_drain_dev_teardowns
                // Poll hardware UART RX under ipc_lock(5) so Port waiters on H_CONSOLE wake promptly!
                invoke ipc_lock_take
                mem64[stack + frame.sv] = r0
                invoke core_console_poll_rx_ipc_locked
                a0 = mem64[stack + frame.sv]
                invoke ipc_lock_release
                addr @t0, dev_cb_ptr
                t1 = mem64[t0]
                if t1 ~= 0 then
                    t0 = mem64[t1 + 8]
                    if t0 ~= 0 then
                        invoke_ind @t0 // advise:contract lt.cb_dev_poll_fn
                    end
                end
            end
            ret
        end

    // core_cur_proc_job_idx(cpu) -> (ret0=proc_idx, ret1=job_idx)
    align 4
    contract core_cur_proc_job_idx
        inputs    cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 32
        stack_net 0
    end
    core_cur_proc_job_idx:
        do
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                invoke core_cur_proc_idx
                t0 = r0
                invoke proc_slot
                r1:32 = mem32[t0 + st.ProcObj.job_idx]
            end
            ret
        end

    // core_handle_resolve_cur(arg0=h, arg1=req_kind, arg2=req_rights, cpu) -> (ret0=obj_idx, ret1=err)
    align 4
    contract core_handle_resolve_cur
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
    core_handle_resolve_cur:
        do
            let in_h @ abi.arg0, in_k @ abi.arg1, in_r @ abi.arg2
            let h @ abi.s0, rk @ abi.s1, rr @ abi.s2, saved @ abi.s3, oidx @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(err_s: u64), align 16
                h = in_h
                rk = in_k
                rr = in_r
                invoke core_lock_take
                saved := r0

                invoke core_cur_proc_idx
                a0 := r0
                a1 := h
                a2 := rk
                a3 := rr
                invoke core_handle_resolve_locked
                oidx := r0
                mem64[stack + frame.err_s] = r1

                a0 := saved
                invoke core_lock_release
                r0 := oidx
                r1 = mem64[stack + frame.err_s]
            end
            ret
        end

    // core_handle_resolve_pin_cur(arg0=h, arg1=req_kind, arg2=req_rights, cpu) -> (ret0=obj_idx, ret1=err)
    // Atomically resolves `h` in current Proc AND increments the target object's ref_count under core_lock(1),
    // closing the handle-resolve-vs-close TOCTOU window completely! Caller MUST pair OK return with core_obj_unpin_cur.
    align 4
    contract core_handle_resolve_pin_cur
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 480
        stack_net 0
    end
    core_handle_resolve_pin_cur:
        do
            let in_h @ abi.arg0, in_k @ abi.arg1, in_r @ abi.arg2
            let h @ abi.s0, rk @ abi.s1, rr @ abi.s2, saved @ abi.s3, oidx @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(err_s: u64), align 16
                h = in_h
                rk = in_k
                rr = in_r
                invoke core_lock_take
                saved := r0

                invoke core_cur_proc_idx
                a0 := r0
                a1 := h
                a2 := rk
                a3 := rr
                invoke core_handle_resolve_locked
                oidx := r0
                mem64[stack + frame.err_s] = r1
                if r1 == err.OK then
                    a0 := rk
                    a1 := oidx
                    invoke core_obj_ref_inc_locked
                end

                a0 := saved
                invoke core_lock_release
                r0 := oidx
                r1 = mem64[stack + frame.err_s]
            end
            ret
        end

    // core_obj_unpin_cur(arg0=obj_kind, arg1=obj_idx, cpu)
    // Releases a temporary syscall reference acquired by core_handle_resolve_pin_cur (tears down cleanly if last ref!).
    align 4
    contract core_obj_unpin_cur
        inputs    abi.arg0, abi.arg1, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 480
        stack_net 0
    end
    core_obj_unpin_cur:
        do
            let in_k @ abi.arg0, in_i @ abi.arg1
            let ok @ abi.s0, oi @ abi.s1, saved @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                ok = in_k
                oi = in_i
                invoke core_lock_take
                saved := r0
                a0 := ok
                a1 := oi
                a2 = 0
                invoke core_obj_ref_dec_locked
                a0 := saved
                invoke core_lock_release
            end
            ret
        end

    // core_handle_alloc_cur(arg0=obj_kind, arg1=obj_idx, arg2=rights, cpu) -> (ret0=handle, ret1=err)
    align 4
    contract core_handle_alloc_cur
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
    core_handle_alloc_cur:
        do
            let in_k @ abi.arg0, in_i @ abi.arg1, in_r @ abi.arg2
            let ok @ abi.s0, oi @ abi.s1, rt @ abi.s2, saved @ abi.s3, out_h @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(err_s: u64), align 16
                ok = in_k
                oi = in_i
                rt = in_r
                invoke core_lock_take
                saved := r0

                invoke core_cur_proc_idx
                a0 := r0
                a1 := ok
                a2 := oi
                a3 := rt
                invoke core_handle_alloc_locked
                out_h := r0
                mem64[stack + frame.err_s] = r1

                a0 := saved
                invoke core_lock_release
                r0 := out_h
                r1 = mem64[stack + frame.err_s]
            end
            ret
        end

    // core_vmo_inspect(arg0=vmo_idx) -> (ret0=pages_pa_va, ret1=page_count)
    align 4
    contract core_vmo_inspect
        inputs    abi.arg0
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.ret0, abi.ret1, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    core_vmo_inspect:
        do
            let vidx @ abi.arg0, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            if vidx >=u st.MAX_VMOBJS then
                r0 = 0
                r1 = 0
                ret
            end
            t0 = vidx
            t0 <<= 6
            addr @r0, vmobjs_pool
            t0 += r0
            r0 = mem64[t0 + st.VmObjRec.pages_pa_va]
            r1 = mem64[t0 + st.VmObjRec.page_count]
            ret
        end

    // core_vmo_flags(arg0=vmo_idx) -> (ret0=flags, ret1=kind)
    align 4
    contract core_vmo_flags
        inputs    abi.arg0
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.ret0, abi.ret1, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    core_vmo_flags:
        do
            let vidx @ abi.arg0, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            if vidx >=u st.MAX_VMOBJS then
                r0 = 0
                r1 = 0
                ret
            end
            t0 = vidx
            t0 <<= 6
            addr @r0, vmobjs_pool
            t0 += r0
            r0 = mem16[t0 + st.VmObjRec.flags]
            r1 = mem16[t0 + st.VmObjRec.kind]
            ret
        end

    // core_grant_mmio_vmo(arg0=pidx, arg1=bar_pa, arg2=size_bytes, arg3=flags, cpu) -> (ret0=handle, ret1=err)
    // L4 helper: creates a kernel-only VMO_KIND_MMIO and mints a non-executable handle into pidx's handle table.
    // Caller MUST NOT hold dev_lock(2) (strict lock order: core(1) < dev(2))!
    align 4
    contract core_grant_mmio_vmo
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 320
        stack_net 0
    end
    core_grant_mmio_vmo:
        do
            let in_pidx @ abi.arg0, in_pa @ abi.arg1, in_sz @ abi.arg2, in_flg @ abi.arg3
            let pidx @ abi.s0, bpa @ abi.s1, bsz @ abi.s2, bflg @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if in_pidx >=u st.MAX_PROCS then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(out_h: u64, res_e: u64, vidx: u64), align 16
                pidx = in_pidx
                bpa = in_pa
                bsz = in_sz
                bflg = in_flg
                t0 = 0
                mem64[stack + frame.out_h] = t0

                invoke core_lock_take
                saved := r0

                t0 = pidx
                invoke proc_slot
                t1:32 = mem32[t0 + st.ProcObj.state]
                if t1:32 ~= st.PROC_ALIVE then
                    t1 = err.ERR_ACCESS
                    mem64[stack + frame.res_e] = t1
                    goto .rel
                end
                a0:32 = mem32[t0 + st.ProcObj.job_idx]
                a1 := bpa
                a2 := bsz
                a3 := bflg
                invoke core_vmo_create_mmio_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.res_e] = r1
                    goto .rel
                end
                mem64[stack + frame.vidx] = r0

                // Mint non-executable MMIO handle: READ | WRITE | MAP | INSPECT (NEVER RIGHT_EXEC!)
                a0 := pidx
                a1 = typ.OBJ_VMOBJ
                a2 = mem64[stack + frame.vidx]
                movi @a3, typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_MAP | typ.RIGHT_INSPECT
                invoke core_handle_alloc_locked
                mem64[stack + frame.out_h] = r0
                mem64[stack + frame.res_e] = r1
                if r1 ~= err.OK then
                    a0 = mem64[stack + frame.vidx]
                    invoke core_vmo_destroy_fresh_locked
                end
            .rel:
                a0 := saved
                invoke core_lock_release
                r0 = mem64[stack + frame.out_h]
                r1 = mem64[stack + frame.res_e]
            end
            ret
        end

    // core_vmo_ref_inc(arg0=vmo_idx, cpu) — L4 helper: takes core_lock(1), increments VmObjRec.ref_count!
    // Caller MUST NOT hold dev_lock(2)!
    align 4
    contract core_vmo_ref_inc
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    core_vmo_ref_inc:
        do
            let in_v @ abi.arg0, vidx @ abi.s0, saved @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if in_v >=u st.MAX_VMOBJS then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, align 16
                vidx = in_v
                invoke core_lock_take
                saved := r0

                t0 = vidx
                invoke vmo_slot
                t1:32 = mem32[t0 + st.VmObjRec.in_use]
                if t1:32 == 1 then
                    t1:32 = mem32[t0 + st.VmObjRec.ref_count]
                    t1:32 += 1
                    mem32[t0 + st.VmObjRec.ref_count] = t1:32
                end

                a0 := saved
                invoke core_lock_release
            end
            ret
        end

    // core_vmo_ref_dec(arg0=vmo_idx, cpu) — L4 helper: takes core_lock(1), decrements VmObjRec.ref_count!
    // Caller MUST NOT hold dev_lock(2)!
    align 4
    contract core_vmo_ref_dec
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    core_vmo_ref_dec:
        do
            let in_v @ abi.arg0, vidx @ abi.s0, saved @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if in_v >=u st.MAX_VMOBJS then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, align 16
                vidx = in_v
                invoke core_lock_take
                saved := r0

                t0 = vidx
                invoke vmo_slot
                t1:32 = mem32[t0 + st.VmObjRec.ref_count]
                if t1:32 ~= 0 then
                    t1:32 -= 1
                    mem32[t0 + st.VmObjRec.ref_count] = t1:32
                end

                a0 := saved
                invoke core_lock_release
            end
            ret
        end

    // core_vmo_write_pin_inc(arg0=vmo_idx, cpu) -> ret0=OK or ERR_ACCESS/ERR_BUSY/ERR_BAD_HANDLE
    // Atomically verifies VmObj is active and not sealed/FILE_RO under core_lock(1), then increments write_maps!
    // Caller MUST NOT hold dev_lock(2)!
    align 4
    contract core_vmo_write_pin_inc
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    core_vmo_write_pin_inc:
        do
            let in_v @ abi.arg0, vidx @ abi.s0, saved @ abi.s1, res @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if in_v >=u st.MAX_VMOBJS then
                r0 = err.ERR_BAD_HANDLE
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                vidx = in_v
                res = err.ERR_BAD_HANDLE
                invoke core_lock_take
                saved := r0

                t0 = vidx
                invoke vmo_slot
                t1:32 = mem32[t0 + st.VmObjRec.in_use]
                if t1:32 == 1 then
                    a0 = mem16[t0 + st.VmObjRec.flags]
                    a0 &= mm.VMO_F_SEALED_EXEC | mm.VMO_F_SEALED_RO
                    a1 = mem16[t0 + st.VmObjRec.kind]
                    if a0 ~= 0 then
                        res = err.ERR_ACCESS
                    elseif a1 == mm.VMO_KIND_FILE_RO then
                        res = err.ERR_ACCESS
                    elseif a1 == mm.VMO_KIND_MMIO then
                        res = err.ERR_INVAL
                    else
                        t1:32 = mem32[t0 + st.VmObjRec.write_maps]
                        movi @a0, 0xffffffff
                        if t1:32 == a0:32 then
                            res = err.ERR_BUSY
                        else
                            t1:32 += 1
                            mem32[t0 + st.VmObjRec.write_maps] = t1:32
                            res = err.OK
                        end
                    end
                end

                a0 := saved
                invoke core_lock_release
                r0 := res
            end
            ret
        end

    // core_vmo_write_pin_dec(arg0=vmo_idx, cpu) — L4 helper: takes core_lock(1), decrements VmObjRec.write_maps!
    // Caller MUST NOT hold dev_lock(2)!
    align 4
    contract core_vmo_write_pin_dec
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    core_vmo_write_pin_dec:
        do
            let in_v @ abi.arg0, vidx @ abi.s0, saved @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if in_v >=u st.MAX_VMOBJS then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, align 16
                vidx = in_v
                invoke core_lock_take
                saved := r0

                t0 = vidx
                invoke vmo_slot
                t1:32 = mem32[t0 + st.VmObjRec.write_maps]
                if t1:32 ~= 0 then
                    t1:32 -= 1
                    mem32[t0 + st.VmObjRec.write_maps] = t1:32
                end

                a0 := saved
                invoke core_lock_release
            end
            ret
        end

    // core_port_reserve_credits(arg0=port_idx, arg1=credits, arg2=caller_req_id, cpu) -> (ret0=req_id, ret1=err)
    // Atomically validates CQ headroom (copy-mode or mapped SPSC ring!) & reserves credits under ipc_lock!
    align 4
    contract core_port_reserve_credits
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    core_port_reserve_credits:
        do
            let in_p @ abi.arg0, in_cr @ abi.arg1, in_rid @ abi.arg2
            let pidx @ abi.s0, cr @ abi.s1, rid @ abi.s2, saved @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                pidx = in_p
                cr = in_cr
                rid = in_rid

                invoke ipc_lock_take
                saved := r0

                a0 := pidx
                a1 := cr
                invoke core_port_cq_check_ipc_locked
                res := r0
                if res ~= err.OK then
                    rid = 0
                else
                    t0 = pidx
                    invoke port_slot
                    a1:32 = mem32[t0 + ipc.PortObj.cq_reserved]
                    a1:32 += cr:32
                    mem32[t0 + ipc.PortObj.cq_reserved] = a1:32
                    if rid == 0 then
                        rid = mem64[t0 + ipc.PortObj.next_req_id]
                        rid += 1
                        mem64[t0 + ipc.PortObj.next_req_id] = rid
                    end
                end

                a0 := saved
                invoke ipc_lock_release
                r0 := rid
                r1 := res
            end
            ret
        end

    // core_port_sq_begin(arg0=port_idx, arg1=out_u64x3, cpu) -> (ret0=pending, ret1=err)
    // Validates ownership (ProcObj.id), serializes same-Proc kickers (sq_busy), validates monotonic sq.head via Hydro!
    // On OK, writes out_u64x3[0]=sq_page0_va, [1]=sq_tail, [2]=sq_mask.
    align 4
    contract core_port_sq_begin
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    core_port_sq_begin:
        do
            let pidx @ abi.s0, outp @ abi.s1, saved @ abi.s2, pend @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(uhead: u64, cur_pid: u64), align 16
                pidx = a0
                outp = a1
                pend = 0
                invoke core_cur_proc_idx
                t0 := r0
                invoke proc_slot
                t0 = mem64[t0 + st.ProcObj.id]
                mem64[stack + frame.cur_pid] = t0

                invoke ipc_lock_take
                saved := r0

                t0 = pidx
                invoke port_ring_slot
                a0:32 = mem32[t0 + PortRingState.attached]
                if a0:32 == 0 then
                    res = err.ERR_INVAL
                    goto .rel
                end
                a0 = mem64[t0 + PortRingState.sq_owner_proc_id]
                t1 = mem64[stack + frame.cur_pid]
                if a0 ~= t1 then
                    res = err.ERR_ACCESS
                    goto .rel
                end
                a0:32 = mem32[t0 + PortRingState.sq_busy]
                if a0:32 ~= 0 then
                    res = err.ERR_BUSY
                    goto .rel
                end
                t1 = mem64[t0 + PortRingState.sq_page0_va]
                a0:32 = mem32[t1 + ipc.PortRingHeader.head]
                invoke mmio.rmb
                mem64[stack + frame.uhead] = a0
                a1:32 = mem32[t0 + PortRingState.seen_sq_head]
                a2:32 = mem32[t0 + PortRingState.sq_tail]
                a3 = mem16[t0 + PortRingState.sq_cap]
                invoke rmath.ring_validate_sq_head
                pend := r0
                res := r1
                if res == err.OK then
                    t0 = pidx
                    invoke port_ring_slot
                    t1 = mem64[stack + frame.uhead]
                    mem32[t0 + PortRingState.seen_sq_head] = t1:32
                    if pend ~= 0 then
                        t1 = 1
                        mem32[t0 + PortRingState.sq_busy] = t1:32
                        t1 = mem64[t0 + PortRingState.sq_page0_va]
                        mem64[outp + 0] = t1
                        t1:32 = mem32[t0 + PortRingState.sq_tail]
                        mem64[outp + 8] = t1
                        t1 = mem16[t0 + PortRingState.sq_mask]
                        mem64[outp + 16] = t1
                    end
                end
            .rel:
                a0 := saved
                invoke ipc_lock_release
                r0 := pend
                r1 := res
            end
            ret
        end

    // core_port_sq_end(arg0=port_idx, arg1=new_sq_tail, cpu)
    // Publishes consumer sq.tail with full release ordering (dmb ish on aarch64!) and clears sq_busy.
    align 4
    contract core_port_sq_end
        inputs    abi.arg0, abi.arg1, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    core_port_sq_end:
        do
            let pidx @ abi.s0, ntail @ abi.s1, saved @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                pidx = a0
                ntail = a1
                invoke ipc_lock_take
                saved := r0

                t0 = pidx
                invoke port_ring_slot
                mem32[t0 + PortRingState.sq_tail] = ntail:32
                invoke mmio.mb
                t1 = mem64[t0 + PortRingState.sq_page0_va]
                mem32[t1 + ipc.PortRingHeader.tail] = ntail:32
                t1 = 0
                mem32[t0 + PortRingState.sq_busy] = t1:32

                a0 := saved
                invoke ipc_lock_release
            end
            ret
        end

    // core_port_post_reserved_ev(arg0=port_idx, arg1=ev_ptr, arg2=consume_resv, cpu)
    // Posts a 64B PortEvent into port_idx under ipc_lock, consumes 1 credit if consume_resv!=0, wakes waiters!
    align 4
    contract core_port_post_reserved_ev
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
    core_port_post_reserved_ev:
        do
            let in_p @ abi.arg0, in_ev @ abi.arg1, in_cr @ abi.arg2
            let pidx @ abi.s0, evp @ abi.s1, cr @ abi.s2, saved @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                pidx = in_p
                evp = in_ev
                cr = in_cr

                invoke ipc_lock_take
                saved := r0

                a0 := pidx
                a1 := evp
                a2 := cr
                invoke core_port_push_ev_ipc_locked
                a0 := pidx
                invoke core_port_wake_waiters_ipc_locked

                a0 := saved
                invoke ipc_lock_release
            end
            ret
        end

    // core_port_notify_dev(arg0=obj_kind, arg1=obj_idx, arg2=sig_mask, cpu) — L4 device readiness signal
    align 4
    contract core_port_notify_dev
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 304
        stack_net 0
    end
    core_port_notify_dev:
        do
            frame save abi.lr, align 16
                invoke core_ipc_notify_locked
            end
            ret
        end

    // ============================================================================
    // Wave 3 In-Kernel Verification Suite (--ktest=update)
    // ============================================================================

    // core_test_setup_pid1_env(arg0=out_h3_ptr, cpu) -> ret0=err
    // Initializes fresh core state with a live PID 1 Proc + real VmSpace, switches current thread to PID 1,
    // and writes [job_h, space_h, root_pa] into out_h3_ptr so real PID-1 syscalls can be tested in ktest.
    align 4
    contract core_test_setup_pid1_env
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 384
        stack_net 0
    end
    core_test_setup_pid1_env:
        do
            let in_out @ abi.arg0
            let outp @ abi.s0, sidx @ abi.s1, root_pa @ abi.s2, saved @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                outp = in_out
                res = err.OK
                a0 = 1
                invoke core_init

                invoke core_lock_take
                saved := r0

                a0 = 0
                invoke core_vmspace_create_locked
                if r1 ~= err.OK then
                    res := r1
                    goto .rel
                end
                sidx := r0
                t0 = sidx
                invoke space_slot
                root_pa = mem64[t0 + st.VmSpaceRec.root_pa]

                t0 = 1
                invoke proc_slot
                t1 = 2
                mem64[t0 + st.ProcObj.id] = t1
                t1 = 0
                mem32[t0 + st.ProcObj.job_idx] = t1:32
                mem32[t0 + st.ProcObj.vmspace_idx] = sidx:32
                t1 = st.PROC_ALIVE
                mem32[t0 + st.ProcObj.state] = t1:32
                t1 = 1
                mem32[t0 + st.ProcObj.ref_count] = t1:32

                // Bind current thread (tid 0) to PID 1
                t0 = 0
                invoke thread_slot
                t1 = 1
                mem32[t0 + st.ThreadObj.proc_idx] = t1:32

                a0 = 1
                a1 = typ.OBJ_JOB
                a2 = 0
                movi @a3, typ.RIGHT_ALL
                invoke core_handle_alloc_locked
                if r1 ~= err.OK then
                    res := r1
                    goto .rel
                end
                mem64[outp + 0] = r0

                a0 = 1
                a1 = typ.OBJ_VMSPACE
                a2 := sidx
                movi @a3, typ.RIGHT_ALL
                invoke core_handle_alloc_locked
                if r1 ~= err.OK then
                    res := r1
                    goto .rel
                end
                mem64[outp + 8] = r0
                mem64[outp + 16] = root_pa
            .rel:
                a0 := saved
                invoke core_lock_release
                r0 := res
            end
            ret
        end

    // core_test_setup_env(arg0=out_h3_ptr, cpu) -> ret0=err
    // Initializes fresh core state, installs Root Job handle & a real ChannelEnd pair (0,1) in Proc 0.
    // Writes [job_h, ch0_h, ch1_h] to out_h3_ptr.
    align 4
    contract core_test_setup_env
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 384
        stack_net 0
    end
    core_test_setup_env:
        do
            let in_out @ abi.arg0
            let outp @ abi.s0, pa0 @ abi.s1, pa1 @ abi.s2, saved @ abi.s3, ipc_sv @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                outp = in_out
                a0 = 1
                invoke core_init

                // Zero Proc 0 handle table
                addr @a0, handles_pool
                movi @a1, st.MAX_HANDLES_PER_PROC * st.HandleEntry.SIZE
                invoke smem.zero

                // Allocate 2 PMM pages for ChannelEnd pair 0 slots
                a0 = 0
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                pa0 := r0
                a0 = 0
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    a0 := pa0
                    a1 = 0
                    invoke pmm.pmm_free_order
                    r0 = err.ERR_OOM
                    goto .done
                end
                pa1 := r0

                invoke core_lock_take
                saved := r0

                // Charge 2 pages to Root Job 0 so teardown uncharge is exact
                a0 = 0
                movi @a1, typ.PAGE_SIZE * 2
                invoke core_job_charge_locked

                invoke ipc_lock_take
                ipc_sv := r0

                movi @a3, typ.RUBY_HHDM_BASE
                t0 = 0
                invoke chan_slot
                a0 = 0
                mem32[t0 + ipc.ChanEndRec.owner_job_idx] = a0:32
                a1 = 1
                mem32[t0 + ipc.ChanEndRec.in_use] = a1:32
                mem32[t0 + ipc.ChanEndRec.ref_count] = a1:32
                a1 = 16
                mem32[t0 + ipc.ChanEndRec.max_msgs] = a1:32
                mem32[t0 + ipc.ChanEndRec.head] = a0:32
                mem32[t0 + ipc.ChanEndRec.tail] = a0:32
                mem32[t0 + ipc.ChanEndRec.peer_closed] = a0:32
                mem32[t0 + ipc.ChanEndRec.slots_order] = a0:32
                a1 = pa0
                a1 += a3
                mem64[t0 + ipc.ChanEndRec.slots_va] = a1

                t0 = 1
                invoke chan_slot
                a0 = 0
                mem32[t0 + ipc.ChanEndRec.owner_job_idx] = a0:32
                a1 = 1
                mem32[t0 + ipc.ChanEndRec.in_use] = a1:32
                mem32[t0 + ipc.ChanEndRec.ref_count] = a1:32
                a1 = 16
                mem32[t0 + ipc.ChanEndRec.max_msgs] = a1:32
                mem32[t0 + ipc.ChanEndRec.head] = a0:32
                mem32[t0 + ipc.ChanEndRec.tail] = a0:32
                mem32[t0 + ipc.ChanEndRec.peer_closed] = a0:32
                mem32[t0 + ipc.ChanEndRec.slots_order] = a0:32
                a1 = pa1
                a1 += a3
                mem64[t0 + ipc.ChanEndRec.slots_va] = a1

                a0 := ipc_sv
                invoke ipc_lock_release

                // Install Job 0 handle + ChannelEnd 0 & 1 handles in Proc 0
                a0 = 0
                a1 = typ.OBJ_JOB
                a2 = 0
                movi @a3, typ.RIGHT_ALL
                invoke core_handle_alloc_locked
                mem64[outp + 0] = r0

                a0 = 0
                a1 = typ.OBJ_CHANNEL_END
                a2 = 0
                movi @a3, typ.RIGHT_ALL
                invoke core_handle_alloc_locked
                mem64[outp + 8] = r0

                a0 = 0
                a1 = typ.OBJ_CHANNEL_END
                a2 = 1
                movi @a3, typ.RIGHT_ALL
                invoke core_handle_alloc_locked
                mem64[outp + 16] = r0

                a0 := saved
                invoke core_lock_release
                r0 = err.OK
            .done:
            end
            ret
        end

    // core_test_chan_send_u64(arg0=sender_end, arg1=val_u64, cpu) -> ret0=err
    align 4
    contract core_test_chan_send_u64
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 352
        stack_net 0
    end
    core_test_chan_send_u64:
        do
            let in_end @ abi.arg0, in_val @ abi.arg1
            let peer @ abi.s0, val @ abi.s1, dpa @ abi.s2, saved @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                peer = in_end
                peer ^= 1
                val = in_val

                a0 = 0
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 = err.ERR_OOM
                    goto .done
                end
                dpa := r0
                movi @t0, typ.RUBY_HHDM_BASE
                t0 += dpa
                mem64[t0 + 0] = val

                invoke ipc_lock_take
                saved := r0

                t0 = peer
                invoke chan_slot
                a0:32 = mem32[t0 + ipc.ChanEndRec.head]
                a1:32 = mem32[t0 + ipc.ChanEndRec.max_msgs]
                invoke mod_u32
                a0 := r0
                movi @t1, ipc.ChanMsgSlot.SIZE
                a0 *= t1
                t0 = peer
                invoke chan_slot
                a1 = mem64[t0 + ipc.ChanEndRec.slots_va]
                a1 += a0
                a0 = 8
                mem32[a1 + ipc.ChanMsgSlot.bytes_len] = a0:32
                a0 = 0
                mem32[a1 + ipc.ChanMsgSlot.handles_len] = a0:32
                mem64[a1 + ipc.ChanMsgSlot.data_pa] = dpa

                a0:32 = mem32[t0 + ipc.ChanEndRec.head]
                a0:32 += 1
                mem32[t0 + ipc.ChanEndRec.head] = a0:32

                a0 = typ.OBJ_CHANNEL_END
                a1 := peer
                a2 = ipc.SIG_READABLE
                invoke core_port_notify_ipc_locked

                a0 := saved
                invoke ipc_lock_release
                r0 = err.OK
            .done:
            end
            ret
        end

    // core_test_chan_recv_u64(arg0=recv_end, cpu) -> (ret0=val_u64, ret1=err)
    align 4
    contract core_test_chan_recv_u64
        inputs    abi.arg0, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 224
        stack_net 0
    end
    core_test_chan_recv_u64:
        do
            let in_end @ abi.arg0
            let rend @ abi.s0, val @ abi.s1, dpa @ abi.s2, saved @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                rend = in_end
                invoke ipc_lock_take
                saved := r0

                t0 = rend
                invoke chan_slot
                a0:32 = mem32[t0 + ipc.ChanEndRec.head]
                a1:32 = mem32[t0 + ipc.ChanEndRec.tail]
                if a0:32 == a1:32 then
                    a0 := saved
                    invoke ipc_lock_release
                    r0 = 0
                    r1 = err.ERR_AGAIN
                    goto .done
                end
                a0 := a1
                a1:32 = mem32[t0 + ipc.ChanEndRec.max_msgs]
                invoke mod_u32
                a0 := r0
                movi @t1, ipc.ChanMsgSlot.SIZE
                a0 *= t1
                t0 = rend
                invoke chan_slot
                a1 = mem64[t0 + ipc.ChanEndRec.slots_va]
                a1 += a0
                dpa = mem64[a1 + ipc.ChanMsgSlot.data_pa]
                movi @t1, typ.RUBY_HHDM_BASE
                t1 += dpa
                val = mem64[t1 + 0]
                a0:32 = mem32[t0 + ipc.ChanEndRec.tail]
                a0:32 += 1
                mem32[t0 + ipc.ChanEndRec.tail] = a0:32

                a0 := saved
                invoke ipc_lock_release

                if dpa ~= 0 then
                    a0 := dpa
                    a1 = 0
                    invoke pmm.pmm_free_order
                end
                r0 := val
                r1 = err.OK
            .done:
            end
            ret
        end

    // core_test_port_pop_ev(arg0=port_idx, arg1=out_ev64, cpu) -> ret0=1_popped_or_0_empty
    // Drains 1 event from copy-mode Port CQ with the exact same binding-credit restoration logic as core_sys_port_wait!
    align 4
    contract core_test_port_pop_ev
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
    core_test_port_pop_ev:
        do
            let in_pt @ abi.arg0, in_out @ abi.arg1
            let pt_i @ abi.s0, outp @ abi.s1, slot @ abi.s2, saved @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                pt_i = in_pt
                outp = in_out
                invoke ipc_lock_take
                saved := r0

                t0 = pt_i
                invoke port_slot
                a0:32 = mem32[t0 + ipc.PortObj.cq_head]
                a1:32 = mem32[t0 + ipc.PortObj.cq_tail]
                if a0:32 == a1:32 then
                    a0 := saved
                    invoke ipc_lock_release
                    r0 = 0
                    goto .done
                end
                a0 := a1
                a1:32 = mem32[t0 + ipc.PortObj.cq_cap]
                invoke mod_u32
                slot := r0

                t0 = pt_i
                invoke port_slot
                a1 = slot
                a1 <<= 6
                t1 = mem64[t0 + ipc.PortObj.cq_va]
                a1 += t1
                a0 := outp
                a2 = ipc.PortEvent.SIZE
                invoke smem.copy

                t0 = pt_i
                invoke port_slot
                a1:32 = mem32[t0 + ipc.PortObj.cq_tail]
                a1:32 += 1
                mem32[t0 + ipc.PortObj.cq_tail] = a1:32

                a3 = mem16[outp + ipc.PortEvent.kind]
                if a3 == ipc.PORT_EV_READY then
                    a0 = 0
                    while a0 <u ipc.MAX_PORT_BINDS do
                        a1 := t0
                        t0 = a0
                        invoke bind_slot
                        a2 := t0
                        t0 := a1
                        a3:32 = mem32[a2 + ipc.PortBindRec.in_use]
                        if a3:32 ~= 0 then
                            a3:32 = mem32[a2 + ipc.PortBindRec.enqueued]
                            if a3:32 ~= 0 then
                                a3:32 = mem32[a2 + ipc.PortBindRec.port_idx]
                                if a3:32 == pt_i:32 then
                                    a3:32 = mem32[a2 + ipc.PortBindRec.cq_slot_idx]
                                    if a3:32 == slot:32 then
                                        t1 = 0
                                        mem32[a2 + ipc.PortBindRec.enqueued] = t1:32
                                        t1:32 = mem32[t0 + ipc.PortObj.cq_reserved]
                                        t1:32 += 1
                                        mem32[t0 + ipc.PortObj.cq_reserved] = t1:32
                                        break
                                    end
                                end
                            end
                        end
                        a0 += 1
                    end
                end

                a0 := saved
                invoke ipc_lock_release
                r0 = 1
            .done:
            end
            ret
        end

    // core_test_update_port_unbind(cpu) -> ret0=OK or err
    // Proves PORT_BIND_UNBIND negative guards, exact cq_reserved accounting (idle & enqueued),
    // zero wakeups on unbound port, and clean re-bind + drain on second port!
    align 4
    contract core_test_update_port_unbind
        inputs    cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 768
        stack_net 0
    end
    core_test_update_port_unbind:
        do
            let p1h @ abi.s0, p2h @ abi.s1, ch1h @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(hs: u8[24], ev: u8[64]), align 16
                addr_stack @a0, frame.hs
                invoke core_test_setup_env
                if r0 ~= err.OK then
                    goto .done
                end
                addr_stack @t0, frame.hs
                ch1h = mem64[t0 + 16]

                // Create Port 1 (idx 0) and Port 2 (idx 1) via real core_sys_port_create
                a0 = mem64[t0 + 0]
                a1 = 16
                a2 = 0
                invoke core_sys_port_create
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                p1h := r0

                addr_stack @t0, frame.hs
                a0 = mem64[t0 + 0]
                a1 = 16
                a2 = 0
                invoke core_sys_port_create
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                p2h := r0

                // 1. Negative checks: flags=0,sig=0 -> ERR_INVAL; flags=UNBIND,sig!=0 -> ERR_INVAL; flags=2 -> ERR_INVAL
                a0 := p1h
                a1 := ch1h
                a2 = 0
                a3 = 0
                a4 = 0
                invoke core_sys_port_bind
                t0 = err.ERR_INVAL
                if r1 ~= t0 then
                    r0 = err.ERR_FAULT
                    goto .done
                end

                a0 := p1h
                a1 := ch1h
                a2 = ipc.SIG_READABLE
                a3 = 0
                a4 = ipc.PORT_BIND_UNBIND
                invoke core_sys_port_bind
                t0 = err.ERR_INVAL
                if r1 ~= t0 then
                    r0 = err.ERR_FAULT
                    goto .done
                end

                a0 := p1h
                a1 := ch1h
                a2 = 0
                a3 = 0
                a4 = 2
                invoke core_sys_port_bind
                t0 = err.ERR_INVAL
                if r1 ~= t0 then
                    r0 = err.ERR_FAULT
                    goto .done
                end

                // 2. Idempotent unbind when not yet bound -> OK, cq_reserved == 0
                a0 := p1h
                a1 := ch1h
                a2 = 0
                a3 = 0
                a4 = ipc.PORT_BIND_UNBIND
                invoke core_sys_port_bind
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                t0 = 0
                invoke port_slot
                t1:32 = mem32[t0 + ipc.PortObj.cq_reserved]
                if t1:32 ~= 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                // 3. Bind ch1 to Port 1 -> verify cq_reserved == 1 -> unbind -> verify cq_reserved == 0!
                a0 := p1h
                a1 := ch1h
                a2 = ipc.SIG_READABLE
                movi @a3, 0x1111
                a4 = 0
                invoke core_sys_port_bind
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                t0 = 0
                invoke port_slot
                t1:32 = mem32[t0 + ipc.PortObj.cq_reserved]
                if t1:32 ~= 1 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                a0 := p1h
                a1 := ch1h
                a2 = 0
                a3 = 0
                a4 = ipc.PORT_BIND_UNBIND
                invoke core_sys_port_bind
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                t0 = 0
                invoke port_slot
                t1:32 = mem32[t0 + ipc.PortObj.cq_reserved]
                if t1:32 ~= 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                // 4. Send message on peer ch0 -> verify Port 1 is NOT woken (cq_head == cq_tail, cq_reserved == 0)!
                a0 = 0
                movi @a1, 0xCAFEBABE12345678
                invoke core_test_chan_send_u64
                if r0 ~= err.OK then
                    goto .done
                end
                t0 = 0
                invoke port_slot
                a0:32 = mem32[t0 + ipc.PortObj.cq_head]
                a1:32 = mem32[t0 + ipc.PortObj.cq_tail]
                if a0:32 ~= a1:32 then
                    r0 = err.ERR_BUSY
                    goto .done
                end
                a0:32 = mem32[t0 + ipc.PortObj.cq_reserved]
                if a0:32 ~= 0 then
                    r0 = err.ERR_BUSY
                    goto .done
                end

                // 5. Re-bind ch1 to Port 2 -> live level-check immediately enqueues PORT_EV_READY (enqueued==1, cq_reserved==0)!
                a0 := p2h
                a1 := ch1h
                a2 = ipc.SIG_READABLE
                movi @a3, 0x2222
                a4 = 0
                invoke core_sys_port_bind
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end

                // Unbind WHILE enqueued==1 -> cq_reserved must stay 0 (no underflow), and draining event must NOT re-add credit!
                a0 := p2h
                a1 := ch1h
                a2 = 0
                a3 = 0
                a4 = ipc.PORT_BIND_UNBIND
                invoke core_sys_port_bind
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                t0 = 1
                invoke port_slot
                t1:32 = mem32[t0 + ipc.PortObj.cq_reserved]
                if t1:32 ~= 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                // Drain event from Port 2 & verify PORT_EV_READY + SIG_READABLE + cq_reserved stays 0!
                a0 = 1
                addr_stack @a1, frame.ev
                invoke core_test_port_pop_ev
                if r0 ~= 1 then
                    r0 = err.ERR_NOT_FOUND
                    goto .done
                end
                addr_stack @t0, frame.ev
                a0 = mem16[t0 + ipc.PortEvent.kind]
                if a0 ~= ipc.PORT_EV_READY then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                a0 = mem64[t0 + ipc.PortEvent.user_key]
                movi @t1, 0x2222
                if a0 ~= t1 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                a0 = mem64[t0 + ipc.PortEvent.result0]
                a0 &= ipc.SIG_READABLE
                if a0 == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                t0 = 1
                invoke port_slot
                t1:32 = mem32[t0 + ipc.PortObj.cq_reserved]
                if t1:32 ~= 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                // Drain queued message from ch1 and verify exact payload
                a0 = 1
                invoke core_test_chan_recv_u64
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                movi @t0, 0xCAFEBABE12345678
                if r0 ~= t0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                // Close handles & reap cleanly
                a0 := p1h
                invoke core_sys_handle_close
                a0 := p2h
                invoke core_sys_handle_close
                addr_stack @t0, frame.hs
                a0 = mem64[t0 + 8]
                invoke core_sys_handle_close
                a0 := ch1h
                invoke core_sys_handle_close
                invoke core_reap_step
                r0 = err.OK
            .done:
            end
            ret
        end

    // core_test_update_channel_escrow(cpu) -> ret0=OK or err
    // Proves supervisor-escrowed ChannelEnd (dup ref_count==2 -> close active copy -> ref_count==1):
    // peer does NOT get SIG_PEER_CLOSED, unread message survives intact, and new service binding escrowed end drains it!
    align 4
    contract core_test_update_channel_escrow
        inputs    cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 768
        stack_net 0
    end
    core_test_update_channel_escrow:
        do
            let pcli_h @ abi.s0, pnew_h @ abi.s1, ch0h @ abi.s2, ch1h @ abi.s3, escr_h @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(hs: u8[24], ev: u8[64]), align 16
                addr_stack @a0, frame.hs
                invoke core_test_setup_env
                if r0 ~= err.OK then
                    goto .done
                end
                addr_stack @t0, frame.hs
                ch0h = mem64[t0 + 8]
                ch1h = mem64[t0 + 16]

                // Create client monitor port (idx 0) and new service port (idx 1)
                a0 = mem64[t0 + 0]
                a1 = 16
                a2 = 0
                invoke core_sys_port_create
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                pcli_h := r0

                addr_stack @t0, frame.hs
                a0 = mem64[t0 + 0]
                a1 = 16
                a2 = 0
                invoke core_sys_port_create
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                pnew_h := r0

                // 1. Supervisor dups server end -> ref_count must be 2!
                a0 := ch1h
                movi @a1, typ.RIGHT_ALL
                invoke core_sys_handle_dup
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                escr_h := r0

                t0 = 1
                invoke chan_slot
                t1:32 = mem32[t0 + ipc.ChanEndRec.ref_count]
                if t1:32 ~= 2 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                // 2. Bind client end to pcli_h watching SIG_PEER_CLOSED, and enqueue unread request to server end
                a0 := pcli_h
                a1 := ch0h
                a2 = ipc.SIG_PEER_CLOSED
                movi @a3, 0x3333
                a4 = 0
                invoke core_sys_port_bind
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end

                a0 = 0
                movi @a1, 0xDEAD10CCFEEDFACE
                invoke core_test_chan_send_u64
                if r0 ~= err.OK then
                    goto .done
                end

                // 3. Close active service handle ch1h -> ref_count drops to 1, peer_closed MUST remain 0, pcli MUST stay quiet!
                a0 := ch1h
                invoke core_sys_handle_close
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end

                t0 = 1
                invoke chan_slot
                t1:32 = mem32[t0 + ipc.ChanEndRec.ref_count]
                if t1:32 ~= 1 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                a0:32 = mem32[t0 + ipc.ChanEndRec.head]
                a1:32 = mem32[t0 + ipc.ChanEndRec.tail]
                a0:32 -= a1:32
                if a0:32 ~= 1 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                t0 = 0
                invoke chan_slot
                t1:32 = mem32[t0 + ipc.ChanEndRec.peer_closed]
                if t1:32 ~= 0 then
                    r0 = err.ERR_PEER_CLOSED
                    goto .done
                end

                a0 = 0
                addr_stack @a1, frame.ev
                invoke core_test_port_pop_ev
                if r0 ~= 0 then
                    r0 = err.ERR_PEER_CLOSED
                    goto .done
                end

                // 4. Replacement service binds escrowed handle to pnew_h -> receives SIG_READABLE & drains message!
                a0 := pnew_h
                a1 := escr_h
                a2 = ipc.SIG_READABLE
                movi @a3, 0x4444
                a4 = 0
                invoke core_sys_port_bind
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end

                a0 = 1
                addr_stack @a1, frame.ev
                invoke core_test_port_pop_ev
                if r0 ~= 1 then
                    r0 = err.ERR_NOT_FOUND
                    goto .done
                end
                addr_stack @t0, frame.ev
                a0 = mem64[t0 + ipc.PortEvent.result0]
                a0 &= ipc.SIG_READABLE
                if a0 == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                a0 = 1
                invoke core_test_chan_recv_u64
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                movi @t0, 0xDEAD10CCFEEDFACE
                if r0 ~= t0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                // 5. Closing the final escrowed handle MUST now set peer_closed==1 and notify pcli_h!
                a0 := escr_h
                invoke core_sys_handle_close
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                t0 = 0
                invoke chan_slot
                t1:32 = mem32[t0 + ipc.ChanEndRec.peer_closed]
                if t1:32 ~= 1 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                a0 = 0
                addr_stack @a1, frame.ev
                invoke core_test_port_pop_ev
                if r0 ~= 1 then
                    r0 = err.ERR_NOT_FOUND
                    goto .done
                end
                addr_stack @t0, frame.ev
                a0 = mem64[t0 + ipc.PortEvent.result0]
                a0 &= ipc.SIG_PEER_CLOSED
                if a0 == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                // Clean up remaining handles & reap
                a0 := ch0h
                invoke core_sys_handle_close
                a0 := pcli_h
                invoke core_sys_handle_close
                a0 := pnew_h
                invoke core_sys_handle_close
                invoke core_reap_step
                r0 = err.OK
            .done:
            end
            ret
        end

    // core_test_update_vmo_spawn_rel0(arg0=boot_va, cpu) -> ret0=OK or err
    // Proves:
    //   1. >4 MiB EXE1 (5 MiB with unmapped DEP0 tail + REL0 past 4 MiB) spawns zero-copy from sealed image_vmo!
    //   2. SEG_RX and SEG_RO share image_vmo directly (VmaNode.vmo_idx == img_vmo, vmo_off == seg.file_off, map_count == 2)!
    //   3. REL0 relocates SEG_RO_REL & SEG_RW by load_bias (= USER_PIC_BASE), seals SEG_RO_REL VMO_F_SEALED_RO, zeroes .bss!
    //   4. vmm_audit_wx_and_hhdm passes (0 RWX pages, HHDM RO+NX verified)!
    //   5. Negative: REL0 targeting SEG_RX -> ERR_INVAL; seg_payload_end > 4 MiB -> ERR_RANGE!
    align 4
    contract core_test_update_vmo_spawn_rel0
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 1440
        stack_net 0
    end
    core_test_update_vmo_spawn_rel0:
        do
            let in_boot @ abi.arg0
            let boot @ abi.s0, img_v @ abi.s1, p0_va @ abi.s2, child_p @ abi.s3, sidx @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(saved: u64, res: u64), align 16
                boot = in_boot
                a0 = 1
                invoke core_init
                // Reserve PID 1 slot (core_reap_step never reaps PID 1) so spawned child gets pidx=2!
                t0 = 1
                invoke proc_slot
                t1 = st.PROC_ALIVE
                mem32[t0 + st.ProcObj.state] = t1:32

                // 1. Allocate 5 MiB (5242880 B > 4 MiB EXE_MAX_IMAGE_BYTES!) image VmObj under core_lock
                invoke core_lock_take
                mem64[stack + frame.saved] = r0

                a0 = 0
                movi @a1, 5242880                       // 5 MiB (1280 pages)
                a2 = 0
                invoke core_vmo_create_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.res] = r1
                    a0 = mem64[stack + frame.saved]
                    invoke core_lock_release
                    r0 = mem64[stack + frame.res]
                    goto .done
                end
                img_v := r0

                t0 = img_v
                invoke vmo_slot
                a4 = mem64[t0 + st.VmObjRec.pages_pa_va]
                movi @a5, typ.RUBY_HHDM_BASE
                p0_va = mem64[a4 + 0]
                p0_va += a5

                // Populate Page 0 ExeHeader (64B)
                movi @t0:32, gex_abi.EXE_MAGIC
                mem32[p0_va + gex_abi.ExeHeader.magic] = t0:32
                t0 = CORE_EXE_ARCH
                mem8[p0_va + gex_abi.ExeHeader.arch] = t0
                t0 = gex_abi.EXE_KIND_USER
                mem8[p0_va + gex_abi.ExeHeader.kind] = t0
                t0 = 12
                mem8[p0_va + gex_abi.ExeHeader.page_shift] = t0
                t0 = 4
                mem8[p0_va + gex_abi.ExeHeader.seg_count] = t0
                t0 = 2
                mem8[p0_va + gex_abi.ExeHeader.ext_count] = t0
                t0:32 = gex_abi.EXE_F_PIC
                mem32[p0_va + gex_abi.ExeHeader.flags] = t0:32
                movi @t0:32, gex_abi.EXE_ABI_V1
                mem32[p0_va + gex_abi.ExeHeader.abi_version] = t0:32
                movi @t0, 0x5000                        // image_span = 20 KiB (RX+RO+RO_REL+RW 2pg)
                mem64[p0_va + gex_abi.ExeHeader.image_span] = t0
                movi @t0, 5242880                       // file_bytes = 5 MiB!
                mem64[p0_va + gex_abi.ExeHeader.file_bytes] = t0

                // Seg 0: SEG_RX @ rva=0x0000, mem=0x1000, foff=0x1000, fsz=0x1000
                a0 = p0_va
                a0 += 64
                movi @t0, 0x1000
                mem64[a0 + gex_abi.ExeSegment.mem_size] = t0
                mem64[a0 + gex_abi.ExeSegment.file_off] = t0
                mem32[a0 + gex_abi.ExeSegment.file_size] = t0:32
                t1 = gex_abi.SEG_RX
                mem8[a0 + gex_abi.ExeSegment.kind] = t1

                // Seg 1: SEG_RO @ rva=0x1000, mem=0x1000, foff=0x2000, fsz=0x1000
                a0 += 32
                mem64[a0 + gex_abi.ExeSegment.vaddr_rva] = t0
                mem64[a0 + gex_abi.ExeSegment.mem_size] = t0
                movi @t1, 0x2000
                mem64[a0 + gex_abi.ExeSegment.file_off] = t1
                mem32[a0 + gex_abi.ExeSegment.file_size] = t0:32
                t1 = gex_abi.SEG_RO
                mem8[a0 + gex_abi.ExeSegment.kind] = t1

                // Seg 2: SEG_RO_REL @ rva=0x2000, mem=0x1000, foff=0x3000, fsz=0x1000
                a0 += 32
                movi @t1, 0x2000
                mem64[a0 + gex_abi.ExeSegment.vaddr_rva] = t1
                mem64[a0 + gex_abi.ExeSegment.mem_size] = t0
                movi @t1, 0x3000
                mem64[a0 + gex_abi.ExeSegment.file_off] = t1
                mem32[a0 + gex_abi.ExeSegment.file_size] = t0:32
                t1 = gex_abi.SEG_RO_REL
                mem8[a0 + gex_abi.ExeSegment.kind] = t1

                // Seg 3: SEG_RW @ rva=0x3000, mem=0x2000 (1 page init + 1 page .bss!), foff=0x4000, fsz=0x1000
                a0 += 32
                movi @t1, 0x3000
                mem64[a0 + gex_abi.ExeSegment.vaddr_rva] = t1
                movi @t1, 0x2000
                mem64[a0 + gex_abi.ExeSegment.mem_size] = t1
                movi @t1, 0x4000
                mem64[a0 + gex_abi.ExeSegment.file_off] = t1
                mem32[a0 + gex_abi.ExeSegment.file_size] = t0:32
                t1 = gex_abi.SEG_RW
                mem8[a0 + gex_abi.ExeSegment.kind] = t1

                // Ext 0: REL0 (tag 0x304C4552) at file_off=0x480000 (4.5 MiB — past 4 MiB!), size=16
                a0 += 32
                movi @t0:32, gex_abi.EXE_EXT_REL0
                mem32[a0 + gex_abi.ExeExt.tag] = t0:32
                movi @t0:32, 0x480000
                mem32[a0 + gex_abi.ExeExt.file_off] = t0:32
                t0:32 = 16
                mem32[a0 + gex_abi.ExeExt.size] = t0:32

                // Ext 1: DEP0 (tag 0x30504544 > REL0!) at file_off=0x5000, size=0x470000 (~4.4 MiB unmapped tail!)
                a0 += 16
                movi @t0:32, gex_abi.EXE_EXT_DEP0
                mem32[a0 + gex_abi.ExeExt.tag] = t0:32
                movi @t0:32, 0x5000
                mem32[a0 + gex_abi.ExeExt.file_off] = t0:32
                movi @t0:32, 0x470000
                mem32[a0 + gex_abi.ExeExt.size] = t0:32

                // Write initial relocatable u64s in SEG_RO_REL (page 3 +0x10) & SEG_RW (page 4 +0x20)
                a1 = mem64[a4 + 3 * 8]
                a1 += a5
                movi @t0, 0x1234
                mem64[a1 + 0x10] = t0

                a1 = mem64[a4 + 4 * 8]
                a1 += a5
                movi @t0, 0x5678
                mem64[a1 + 0x20] = t0

                // Write 2 REL0 entries at file_off 0x480000 (page index 0x480 = 1152)
                movi @t0, 1152 * 8
                a1 = mem64[a4 + t0]
                a1 += a5
                movi @t0, 0x2010
                mem64[a1 + 0] = t0
                movi @t0, 0x3020
                mem64[a1 + 8] = t0

                // Compute & store header_crc32c (meta_end = 64 + 4*32 + 2*16 = 224)
                a0 := p0_va
                a1 = 224
                invoke sgex.header_crc32c
                mem32[p0_va + gex_abi.ExeHeader.header_crc32c] = r0:32

                // Seal img_v VMO_F_SEALED_EXEC & release core_lock + TLB shootdown
                a0 := img_v
                a1 = mm.VMO_F_SEALED_EXEC
                invoke core_vmo_seal_exec_locked
                mem64[stack + frame.res] = r0
                a0 = mem64[stack + frame.saved]
                invoke core_lock_release
                t0 = mem64[stack + frame.res]
                if t0 ~= err.OK then
                    r0 := t0
                    goto .done
                end
                invoke core_tlb_shootdown_all

                // 2. Spawn directly from sealed 5 MiB image_vmo!
                a0 = 0
                a1 := img_v
                movi @a2, 5242880
                a3 = 0
                movi @a4, 65536
                a5 = st.SPAWN_SUSPENDED
                invoke core_spawn_from_vmo
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                child_p := r0

                // 3. Verify VMAs, zero-copy sharing, REL0 relocation & VMO_F_SEALED_RO!
                t0 = child_p
                invoke proc_slot
                sidx:32 = mem32[t0 + st.ProcObj.vmspace_idx]

                // VMA 0 (SEG_RX): vmo_idx == img_v, vmo_off == 0x1000, prot == R|X
                a0 := sidx
                a1 = 0
                invoke vma_ptr
                a1:32 = mem32[r0 + st.VmaNode.vmo_idx]
                if a1:32 ~= img_v:32 then
                    r0 = err.ERR_INVAL
                    goto .cleanup_fail
                end
                a1 = mem64[r0 + st.VmaNode.vmo_off]
                movi @t0, 0x1000
                if a1 ~= t0 then
                    r0 = err.ERR_INVAL
                    goto .cleanup_fail
                end
                a1:32 = mem32[r0 + st.VmaNode.prot]
                if a1:32 ~= (mm.VM_PROT_READ | mm.VM_PROT_EXEC) then
                    r0 = err.ERR_INVAL
                    goto .cleanup_fail
                end

                // VMA 1 (SEG_RO): vmo_idx == img_v, vmo_off == 0x2000, prot == R
                a0 := sidx
                a1 = 1
                invoke vma_ptr
                a1:32 = mem32[r0 + st.VmaNode.vmo_idx]
                if a1:32 ~= img_v:32 then
                    r0 = err.ERR_INVAL
                    goto .cleanup_fail
                end
                a1 = mem64[r0 + st.VmaNode.vmo_off]
                movi @t0, 0x2000
                if a1 ~= t0 then
                    r0 = err.ERR_INVAL
                    goto .cleanup_fail
                end
                a1:32 = mem32[r0 + st.VmaNode.prot]
                if a1:32 ~= mm.VM_PROT_READ then
                    r0 = err.ERR_INVAL
                    goto .cleanup_fail
                end

                // Check img_v map_count == 2 and ref_count == 3 (1 owner + 2 zero-copy VMAs)!
                t0 = img_v
                invoke vmo_slot
                a0:32 = mem32[t0 + st.VmObjRec.map_count]
                if a0:32 ~= 2 then
                    r0 = err.ERR_INVAL
                    goto .cleanup_fail
                end
                a0:32 = mem32[t0 + st.VmObjRec.ref_count]
                if a0:32 ~= 3 then
                    r0 = err.ERR_INVAL
                    goto .cleanup_fail
                end

                // VMA 2 (SEG_RO_REL): private VMO, VMO_F_SEALED_RO set, prot == R, slot +0x10 == USER_PIC_BASE + 0x1234!
                a0 := sidx
                a1 = 2
                invoke vma_ptr
                a1:32 = mem32[r0 + st.VmaNode.vmo_idx]
                if a1:32 == img_v:32 then
                    r0 = err.ERR_INVAL
                    goto .cleanup_fail
                end
                a2:32 = mem32[r0 + st.VmaNode.prot]
                if a2:32 ~= mm.VM_PROT_READ then
                    r0 = err.ERR_INVAL
                    goto .cleanup_fail
                end
                t0 := a1
                invoke vmo_slot
                a2 = mem16[t0 + st.VmObjRec.flags]
                a2 &= mm.VMO_F_SEALED_RO
                if a2 == 0 then
                    r0 = err.ERR_ACCESS
                    goto .cleanup_fail
                end
                a2 = mem64[t0 + st.VmObjRec.pages_pa_va]
                a2 = mem64[a2 + 0]
                movi @t1, typ.RUBY_HHDM_BASE
                a2 += t1
                a3 = mem64[a2 + 0x10]
                movi @t1, USER_PIC_BASE + 0x1234
                if a3 ~= t1 then
                    r0 = err.ERR_INVAL
                    goto .cleanup_fail
                end

                // VMA 3 (SEG_RW): private VMO, prot == R|W, slot +0x20 == USER_PIC_BASE + 0x5678, page 1 (.bss) == 0!
                a0 := sidx
                a1 = 3
                invoke vma_ptr
                a1:32 = mem32[r0 + st.VmaNode.vmo_idx]
                if a1:32 == img_v:32 then
                    r0 = err.ERR_INVAL
                    goto .cleanup_fail
                end
                a2:32 = mem32[r0 + st.VmaNode.prot]
                if a2:32 ~= (mm.VM_PROT_READ | mm.VM_PROT_WRITE) then
                    r0 = err.ERR_INVAL
                    goto .cleanup_fail
                end
                t0 := a1
                invoke vmo_slot
                a2 = mem64[t0 + st.VmObjRec.pages_pa_va]
                a3 = mem64[a2 + 0]
                movi @t1, typ.RUBY_HHDM_BASE
                a3 += t1
                a0 = mem64[a3 + 0x20]
                movi @a1, USER_PIC_BASE + 0x5678
                if a0 ~= a1 then
                    r0 = err.ERR_INVAL
                    goto .cleanup_fail
                end
                a3 = mem64[a2 + 8]
                a3 += t1
                a0 = mem64[a3 + 0]
                if a0 ~= 0 then
                    r0 = err.ERR_INVAL
                    goto .cleanup_fail
                end

                // 4. Live G3 W^X + HHDM RO+NX audit (0 RWX pages!)
                a0 := boot
                invoke vmm.vmm_audit_wx_and_hhdm
                if r0 ~= err.OK then
                    goto .cleanup_fail
                end

                // Reap child_p and verify img_v.map_count returns to 0!
                invoke core_lock_take
                mem64[stack + frame.saved] = r0
                t0 = child_p
                invoke proc_slot
                t1 = st.PROC_EXITED
                mem32[t0 + st.ProcObj.state] = t1:32
                a0 := child_p
                a1 = 0
                invoke core_proc_terminate_locked
                a0 = mem64[stack + frame.saved]
                invoke core_lock_release
                invoke core_reap_step

                t0 = img_v
                invoke vmo_slot
                a0:32 = mem32[t0 + st.VmObjRec.map_count]
                if a0:32 ~= 0 then
                    r0 = err.ERR_BUSY
                    goto .done
                end

                // Release img_v before negative tests to keep peak RAM low
                invoke core_lock_take
                mem64[stack + frame.saved] = r0
                t0 = img_v
                invoke vmo_slot
                a0:32 = mem32[t0 + st.VmObjRec.ref_count]
                if a0:32 ~= 0 then
                    a0:32 -= 1
                    mem32[t0 + st.VmObjRec.ref_count] = a0:32
                end
                a0 = mem64[stack + frame.saved]
                invoke core_lock_release
                invoke core_reap_step

                // 5. Negative Test A: REL0 targeting SEG_RX MUST be rejected with ERR_INVAL!
                invoke core_lock_take
                mem64[stack + frame.saved] = r0
                a0 = 0
                movi @a1, 16384
                a2 = 0
                invoke core_vmo_create_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.res] = r1
                    a0 = mem64[stack + frame.saved]
                    invoke core_lock_release
                    r0 = mem64[stack + frame.res]
                    goto .done
                end
                img_v := r0
                t0 = img_v
                invoke vmo_slot
                a4 = mem64[t0 + st.VmObjRec.pages_pa_va]
                movi @a5, typ.RUBY_HHDM_BASE
                p0_va = mem64[a4 + 0]
                p0_va += a5
                movi @t0:32, gex_abi.EXE_MAGIC
                mem32[p0_va + gex_abi.ExeHeader.magic] = t0:32
                t0 = CORE_EXE_ARCH
                mem8[p0_va + gex_abi.ExeHeader.arch] = t0
                t0 = gex_abi.EXE_KIND_USER
                mem8[p0_va + gex_abi.ExeHeader.kind] = t0
                t0 = 12
                mem8[p0_va + gex_abi.ExeHeader.page_shift] = t0
                t0 = 1
                mem8[p0_va + gex_abi.ExeHeader.seg_count] = t0
                t0 = 1
                mem8[p0_va + gex_abi.ExeHeader.ext_count] = t0
                t0:32 = gex_abi.EXE_F_PIC
                mem32[p0_va + gex_abi.ExeHeader.flags] = t0:32
                movi @t0:32, gex_abi.EXE_ABI_V1
                mem32[p0_va + gex_abi.ExeHeader.abi_version] = t0:32
                movi @t0, 0x1000
                mem64[p0_va + gex_abi.ExeHeader.image_span] = t0
                movi @t0, 16384
                mem64[p0_va + gex_abi.ExeHeader.file_bytes] = t0
                // Seg 0: SEG_RX @ 0x0000..0x1000 (file_off=0x1000)
                a0 = p0_va
                a0 += 64
                movi @t0, 0x1000
                mem64[a0 + gex_abi.ExeSegment.mem_size] = t0
                mem64[a0 + gex_abi.ExeSegment.file_off] = t0
                mem32[a0 + gex_abi.ExeSegment.file_size] = t0:32
                t1 = gex_abi.SEG_RX
                mem8[a0 + gex_abi.ExeSegment.kind] = t1
                // Ext 0: REL0 @ 0x2000, size=8 -> illegal RVA 0x0010 inside SEG_RX!
                a0 += 32
                movi @t0:32, gex_abi.EXE_EXT_REL0
                mem32[a0 + gex_abi.ExeExt.tag] = t0:32
                movi @t0:32, 0x2000
                mem32[a0 + gex_abi.ExeExt.file_off] = t0:32
                t0:32 = 8
                mem32[a0 + gex_abi.ExeExt.size] = t0:32
                a1 = mem64[a4 + 2 * 8]
                a1 += a5
                t0 = 0x10
                mem64[a1 + 0] = t0
                a0 := p0_va
                a1 = 112                                // 64 + 32 + 16
                invoke sgex.header_crc32c
                mem32[p0_va + gex_abi.ExeHeader.header_crc32c] = r0:32
                a0 := img_v
                a1 = mm.VMO_F_SEALED_EXEC
                invoke core_vmo_seal_exec_locked
                a0 = mem64[stack + frame.saved]
                invoke core_lock_release
                invoke core_tlb_shootdown_all

                a0 = 0
                a1 := img_v
                movi @a2, 16384
                a3 = 0
                movi @a4, 65536
                a5 = st.SPAWN_SUSPENDED
                invoke core_spawn_from_vmo
                mem64[stack + frame.res] = r1

                invoke core_lock_take
                mem64[stack + frame.saved] = r0
                t0 = img_v
                invoke vmo_slot
                a0:32 = mem32[t0 + st.VmObjRec.ref_count]
                if a0:32 ~= 0 then
                    a0:32 -= 1
                    mem32[t0 + st.VmObjRec.ref_count] = a0:32
                end
                a0 = mem64[stack + frame.saved]
                invoke core_lock_release
                invoke core_reap_step

                t0 = mem64[stack + frame.res]
                t1 = err.ERR_INVAL
                if t0 ~= t1 then
                    r0 = err.ERR_FAULT
                    goto .done
                end

                // 6. Negative Test B: seg_payload_end > 4 MiB MUST be rejected with ERR_RANGE!
                invoke core_lock_take
                mem64[stack + frame.saved] = r0
                a0 = 0
                movi @a1, 0x402000                      // 4 MiB + 8 KiB
                a2 = 0
                invoke core_vmo_create_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.res] = r1
                    a0 = mem64[stack + frame.saved]
                    invoke core_lock_release
                    r0 = mem64[stack + frame.res]
                    goto .done
                end
                img_v := r0
                t0 = img_v
                invoke vmo_slot
                a4 = mem64[t0 + st.VmObjRec.pages_pa_va]
                movi @a5, typ.RUBY_HHDM_BASE
                p0_va = mem64[a4 + 0]
                p0_va += a5
                movi @t0:32, gex_abi.EXE_MAGIC
                mem32[p0_va + gex_abi.ExeHeader.magic] = t0:32
                t0 = CORE_EXE_ARCH
                mem8[p0_va + gex_abi.ExeHeader.arch] = t0
                t0 = gex_abi.EXE_KIND_USER
                mem8[p0_va + gex_abi.ExeHeader.kind] = t0
                t0 = 12
                mem8[p0_va + gex_abi.ExeHeader.page_shift] = t0
                t0 = 2
                mem8[p0_va + gex_abi.ExeHeader.seg_count] = t0
                t0 = 0
                mem8[p0_va + gex_abi.ExeHeader.ext_count] = t0
                t0:32 = gex_abi.EXE_F_PIC
                mem32[p0_va + gex_abi.ExeHeader.flags] = t0:32
                movi @t0:32, gex_abi.EXE_ABI_V1
                mem32[p0_va + gex_abi.ExeHeader.abi_version] = t0:32
                movi @t0, 0x401000
                mem64[p0_va + gex_abi.ExeHeader.image_span] = t0
                movi @t0, 0x402000
                mem64[p0_va + gex_abi.ExeHeader.file_bytes] = t0
                // Seg 0: SEG_RX 4 KiB @ foff=0x1000
                a0 = p0_va
                a0 += 64
                movi @t0, 0x1000
                mem64[a0 + gex_abi.ExeSegment.mem_size] = t0
                mem64[a0 + gex_abi.ExeSegment.file_off] = t0
                mem32[a0 + gex_abi.ExeSegment.file_size] = t0:32
                t1 = gex_abi.SEG_RX
                mem8[a0 + gex_abi.ExeSegment.kind] = t1
                // Seg 1: SEG_RO 4 MiB @ foff=0x2000 -> seg_payload_end = 0x402000 > EXE_MAX_IMAGE_BYTES!
                a0 += 32
                mem64[a0 + gex_abi.ExeSegment.vaddr_rva] = t0
                movi @t1, 0x400000
                mem64[a0 + gex_abi.ExeSegment.mem_size] = t1
                mem32[a0 + gex_abi.ExeSegment.file_size] = t1:32
                movi @t1, 0x2000
                mem64[a0 + gex_abi.ExeSegment.file_off] = t1
                t1 = gex_abi.SEG_RO
                mem8[a0 + gex_abi.ExeSegment.kind] = t1
                a0 := p0_va
                a1 = 128                                // 64 + 2*32
                invoke sgex.header_crc32c
                mem32[p0_va + gex_abi.ExeHeader.header_crc32c] = r0:32
                a0 := img_v
                a1 = mm.VMO_F_SEALED_EXEC
                invoke core_vmo_seal_exec_locked
                a0 = mem64[stack + frame.saved]
                invoke core_lock_release
                invoke core_tlb_shootdown_all

                a0 = 0
                a1 := img_v
                movi @a2, 0x402000
                a3 = 0
                movi @a4, 65536
                a5 = st.SPAWN_SUSPENDED
                invoke core_spawn_from_vmo
                mem64[stack + frame.res] = r1

                invoke core_lock_take
                mem64[stack + frame.saved] = r0
                t0 = img_v
                invoke vmo_slot
                a0:32 = mem32[t0 + st.VmObjRec.ref_count]
                if a0:32 ~= 0 then
                    a0:32 -= 1
                    mem32[t0 + st.VmObjRec.ref_count] = a0:32
                end
                a0 = mem64[stack + frame.saved]
                invoke core_lock_release
                invoke core_reap_step

                t0 = mem64[stack + frame.res]
                t1 = err.ERR_RANGE
                if t0 ~= t1 then
                    r0 = err.ERR_FAULT
                    goto .done
                end

                r0 = err.OK
                goto .done

            .cleanup_fail:
                mem64[stack + frame.res] = r0
                invoke core_lock_take
                mem64[stack + frame.saved] = r0
                t0 = child_p
                invoke proc_slot
                t1 = st.PROC_EXITED
                mem32[t0 + st.ProcObj.state] = t1:32
                a0 := child_p
                a1 = 0
                invoke core_proc_terminate_locked
                t0 = img_v
                invoke vmo_slot
                a0:32 = mem32[t0 + st.VmObjRec.ref_count]
                if a0:32 ~= 0 then
                    a0:32 -= 1
                    mem32[t0 + st.VmObjRec.ref_count] = a0:32
                end
                a0 = mem64[stack + frame.saved]
                invoke core_lock_release
                invoke core_reap_step
                r0 = mem64[stack + frame.res]
            .done:
            end
            ret
        end
end
