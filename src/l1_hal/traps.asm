// src/l1_hal/traps.asm — L1 HAL: IDT / VBAR_EL1, naked trap/IRQ stubs & ExFixupTable dispatch
// Spec: docs/spec/04-arch-hal-traps-and-scheduling.md §1–§2

import "l0/types.asm" as typ
import "l0/trap_types.asm" as tt
import "l0/lock_types.asm" as lt
import "l0/sys_types.asm" as st

region rodata, align=8
if_arch x86
    kpanic_s_hdr: byte "\n[KPANIC] vec=", 0
    kpanic_s_err: byte " err=", 0
    kpanic_s_rip: byte " rip=", 0
    kpanic_s_cr2: byte " cr2=", 0
    kpanic_s_cpu: byte " cpu=", 0
    kpanic_s_nl:  byte "\n", 0
    align 8
    // Table of (handler: qword, vec: dword, ist: dword) wired by traps_init_bsp
    x64_idt_gates:
        qword x64_exc_db
        dword 1, 0
        qword x64_exc_nmi
        dword 2, 2
        qword x64_exc_bp
        dword 3, 0
        qword x64_exc_of
        dword 4, 0
        qword x64_exc_br
        dword 5, 0
        qword x64_exc_ud
        dword 6, 0
        qword x64_exc_nm
        dword 7, 0
        qword x64_exc_df
        dword 8, 1
        qword x64_exc_ts
        dword 10, 0
        qword x64_exc_np
        dword 11, 0
        qword x64_exc_ss
        dword 12, 0
        qword x64_exc_gp
        dword 13, 0
        qword x64_exc_pf
        dword 14, 0
        qword x64_exc_mf
        dword 16, 0
        qword x64_exc_ac
        dword 17, 0
        qword x64_exc_mc
        dword 18, 3
        qword x64_exc_xf
        dword 19, 0
        qword x64_exc_cp
        dword 21, 0
        qword x64_exc_vc
        dword 29, 0
        qword x64_exc_sx
        dword 30, 0
        qword x64_irq_timer
        dword tt.VEC_TIMER_X64, 0
        qword x64_irq_tlb
        dword tt.VEC_TLB_SHOOTDOWN_X64, 0
        qword x64_irq_resched
        dword tt.VEC_RESCHED_X64, 0
        qword x64_irq_proc_halt
        dword tt.VEC_PROC_HALT_X64, 0
        qword x64_irq_panic_halt
        dword tt.VEC_PANIC_HALT_X64, 0
        qword x64_irq_spurious
        dword tt.VEC_SPURIOUS_X64, 0
    x64_idt_gates_end:
elseif_arch aarch64
    kpanic_a64_hdr:   byte "\n[KPANIC] a64 ec=", 0
    kpanic_a64_fatal: byte "\n[RUBY-A64-FATAL]", 0
    kpanic_a64_esr:   byte " esr=", 0
    kpanic_a64_far:   byte " far=", 0
    kpanic_a64_elr:   byte " elr=", 0
    kpanic_a64_spsr:  byte " spsr=", 0
    kpanic_a64_cpu:   byte " cpu=", 0
    kpanic_a64_nl:    byte "\n", 0
end
end

region bss, nobits, align=16
    fixup_tbl_ptr:   reserve u64
    fixup_tbl_cnt:   reserve u64
    fixup_hit_count: reserve u64
    last_fault_addr: reserve u64
    last_fault_pc:   reserve u64
    timer_eoi_va:    reserve u64
    tlb_req_ptr:     reserve u64
    trap_cb_ptr:     reserve u64
if_arch x86
    idt_table:       reserve u8[256 * 16]
    idtr_kern:       reserve u8[16]
end
end

region text
    // traps_set_callbacks(arg0=cb_tbl_ptr) — register verified L3/L5 TrapCallbacks table
    align 4
    contract traps_set_callbacks
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg1
        stack_max 0
        stack_net 0
    end
    traps_set_callbacks:
        do
            let ptr @ abi.arg0, p @ abi.arg1
            addr @p, trap_cb_ptr
            mem64[p] = ptr
            ret
        end

    // traps_init_syscall() — program IA32_EFER.SCE, STAR, LSTAR, FMASK on x86_64 (no-op on arm64)
    // Must be called on BSP and every AP before entering Ring 3.
    align 4
    contract traps_init_syscall
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, flags
        stack_max 0
        stack_net 0
    end
    traps_init_syscall:
        do
            if_arch x86
                // Enable IA32_EFER.SCE (bit 0) preserving NXE (bit 11) and LME (bit 8)
                mov ecx, 0xc0000080
                rdmsr
                or eax, 1
                wrmsr
                // IA32_STAR: [63:48]=0x13 (0x10|3 -> sysretq SS=0x1B, CS=0x23 on BOTH AMD & Intel), [47:32]=0x08 (syscall CS=0x08, SS=0x10)
                mov ecx, 0xc0000081
                xor eax, eax
                mov edx, 0x00130008
                wrmsr
                // IA32_LSTAR = x64_syscall_entry
                mov ecx, 0xc0000082
                lea rax, [rel x64_syscall_entry]
                mov rdx, rax
                shr rdx, 32
                wrmsr
                // IA32_FMASK: clear IF|DF|TF|AC|NT|IOPL (0x47700)
                mov ecx, 0xc0000084
                mov eax, 0x00047700
                xor edx, edx
                wrmsr
            elseif_arch aarch64
            end
            ret
        end
    // traps_set_timer_eoi_va(arg0=lapic_base_va) — configure x86_64 LAPIC MMIO base for EOI
    align 4
    contract traps_set_timer_eoi_va
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg1
        stack_max 0
        stack_net 0
    end
    traps_set_timer_eoi_va:
        do
            let va @ abi.arg0, p @ abi.arg1
            addr @p, timer_eoi_va
            mem64[p] = va
            ret
        end

    // traps_set_tlb_req(arg0=tlb_req_ptr) — register shared TlbShootdownReq mailbox pointer
    align 4
    contract traps_set_tlb_req
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg1
        stack_max 0
        stack_net 0
    end
    traps_set_tlb_req:
        do
            let ptr @ abi.arg0, p @ abi.arg1
            addr @p, tlb_req_ptr
            mem64[p] = ptr
            ret
        end

    // traps_load_ap() — load already-initialized shared IDT / VBAR_EL1 on secondary AP
    align 4
    contract traps_load_ap
        inputs    none
        outputs   none
        clobbers  abi.arg0, flags
        stack_max 0
        stack_net 0
    end
    traps_load_ap:
        do
            if_arch x86
                lea rdi, [rel idtr_kern]
                lidt [rdi]
            elseif_arch aarch64
                adrp x0, a64_vbar_table
                add x0, x0, (a64_vbar_table & 0xfff)
                msr vbar_el1, x0
                isb
            end
            ret
        end

    // traps_get_fixup_hits() -> (ret0=fixup_hit_count, ret1=last_fault_addr)
    align 4
    contract traps_get_fixup_hits
        inputs    none
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.ret0, abi.ret1
        stack_max 0
        stack_net 0
    end
    traps_get_fixup_hits:
        do
            let r0 @ abi.ret0, r1 @ abi.ret1
            addr @r1, last_fault_addr
            r1 = mem64[r1]
            addr @r0, fixup_hit_count
            r0 = mem64[r0]
            ret
        end

    // trap_dispatch(arg0=tf_ptr, cpu) — portable exception/IRQ dispatcher
    align 4
if_arch aarch64
    contract trap_dispatch
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
        stack_max 896
        stack_net 0
    end
elseif_arch x86
    contract trap_dispatch
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 896
        stack_net 0
    end
end
    trap_dispatch:
        do
            let tf @ abi.arg0, tbl @ abi.arg1, lo @ abi.arg2, hi @ abi.arg3
            let mid @ abi.arg4, pc @ abi.arg5, t0 @ abi.t0, t1 @ abi.t1, r0 @ abi.ret0

            // Distinguish IRQ vs Exception
            if_arch x86
                mov @t0, qword [@tf + tt.TrapFrameX64.flags]
            elseif_arch aarch64
                ldr @t0:32, [@tf, tt.TrapFrameArm64.flags]
            end

            if t0:32 == tt.TRAP_KIND_IRQ then
                // Increment irq_depth (0->1), irq_count, tick_count
                t1:32 = mem32[cpu + tt.CpuLocal.irq_depth]
                t1:32 += 1
                mem32[cpu + tt.CpuLocal.irq_depth] = t1:32
                t1 = mem64[cpu + tt.CpuLocal.irq_count]
                t1 += 1
                mem64[cpu + tt.CpuLocal.irq_count] = t1

                if_arch x86
                    mov @t0, qword [@tf + tt.TrapFrameX64.vector]
                    cmp @t0, tt.VEC_TIMER_X64
                    jne .x64_chk_tlb
                    inc qword [@cpu + tt.CpuLocal.tick_count]
                    inc dword [@cpu + tt.CpuLocal.need_resched]
                    jmp .x64_irq_eoi
                .x64_chk_tlb:
                    cmp @t0, tt.VEC_TLB_SHOOTDOWN_X64
                    jne .x64_chk_resched
                    lea @tbl, [rel tlb_req_ptr]
                    mov @tbl, qword [@tbl]
                    test @tbl, @tbl
                    jz .x64_irq_eoi
                    mov @lo, qword [@tbl + lt.TlbShootdownReq.gen]
                    mov @hi, qword [@tbl + lt.TlbShootdownReq.op]
                    cmp @hi, lt.TLB_OP_PAGE
                    jne .x64_tlb_all
                    mov @pc, qword [@tbl + lt.TlbShootdownReq.va]
                    mov @mid, qword [@tbl + lt.TlbShootdownReq.pages]
                .x64_tlb_pg:
                    test @mid, @mid
                    jz .x64_tlb_ack
                    invlpg [@pc]
                    add @pc, typ.PAGE_SIZE
                    dec @mid
                    jmp .x64_tlb_pg
                .x64_tlb_all:
                    mov @pc, cr4
                    test @pc, 0x80
                    jz .x64_tlb_cr3
                    mov @mid, @pc
                    and @mid, ~0x80
                    mov cr4, @mid
                    mov cr4, @pc
                    jmp .x64_tlb_ack
                .x64_tlb_cr3:
                    mov @pc, cr3
                    mov cr3, @pc
                .x64_tlb_ack:
                    mov qword [@cpu + tt.CpuLocal.tlb_gen], @lo
                    jmp .x64_irq_eoi
                .x64_chk_resched:
                    cmp @t0, tt.VEC_RESCHED_X64
                    je .x64_mark_resched
                    cmp @t0, tt.VEC_PROC_HALT_X64
                    jne .x64_chk_halt
                .x64_mark_resched:
                    inc dword [@cpu + tt.CpuLocal.need_resched]
                    jmp .x64_irq_eoi
                .x64_chk_halt:
                    cmp @t0, tt.VEC_PANIC_HALT_X64
                    jne .x64_chk_ext
                .x64_do_halt:
                    mov ecx, 0x1b
                    rdmsr
                    test eax, (1 << 10)
                    jz .x64_halt_xapic
                    mov ecx, 0x80b
                    xor eax, eax
                    xor edx, edx
                    wrmsr
                    jmp .x64_halt_spin
                .x64_halt_xapic:
                    lea @tbl, [rel timer_eoi_va]
                    mov @tbl, qword [@tbl]
                    test @tbl, @tbl
                    jz .x64_halt_spin
                    mov dword [@tbl + 0xb0], 0
                .x64_halt_spin:
                    cli
                    hlt
                    jmp .x64_halt_spin
                .x64_chk_ext:
                    cmp @t0, tt.VEC_EXT_BASE_X64
                    jb .x64_irq_eoi
                    cmp @t0, tt.VEC_EXT_MAX_X64
                    ja .x64_irq_eoi
                    lea @tbl, [rel trap_cb_ptr]
                    mov @tbl, qword [@tbl]
                    test @tbl, @tbl
                    jz .x64_irq_eoi
                    mov @t1, qword [@tbl + lt.TrapCallbacks.on_ext_irq]
                    test @t1, @t1
                    jz .x64_irq_eoi
                    mov rdi, @t0                        // arg0 = external IRQ vector (48..127)
                    push rbp
                    call @t1 // advise:contract lt.cb_ext_irq_fn
                    pop rbp
                .x64_irq_eoi:
                    mov ecx, 0x1b
                    rdmsr
                    test eax, (1 << 10)
                    jz .x64_eoi_xapic
                    mov ecx, 0x80b
                    xor eax, eax
                    xor edx, edx
                    wrmsr
                    jmp .x64_irq_done
                .x64_eoi_xapic:
                    lea @tbl, [rel timer_eoi_va]
                    mov @tbl, qword [@tbl]
                    test @tbl, @tbl
                    jz .x64_irq_done
                    mov dword [@tbl + 0xb0], 0          // LAPIC EOI
                .x64_irq_done:
                elseif_arch aarch64
                    ldr @t0:32, [@tf, tt.TrapFrameArm64.irq_id]
                    cmp @t0:32, 1020
                    b.lo .a64_valid_irq
                    cmp @t0:32, 1024
                    b.lo .a64_irq_done                  // spurious INTID 1020..1023 only (preserve LPIs >= 8192)
                .a64_valid_irq:
                    cmp @t0:32, tt.PPI_VTIMER_A64
                    b.ne .a64_chk_tlb
                    ldr @t1, [@cpu, tt.CpuLocal.tick_count]
                    add @t1, @t1, 1
                    str @t1, [@cpu, tt.CpuLocal.tick_count]
                    ldr @t1:32, [@cpu, tt.CpuLocal.need_resched]
                    add @t1:32, @t1:32, 1
                    str @t1:32, [@cpu, tt.CpuLocal.need_resched]
                    // Disarm & mask virtual timer PPI before EOI to prevent IRQ storm (ENABLE=0, IMASK=1)
                    mov @t1, 2
                    msr cntv_ctl_el0, @t1
                    isb
                    b .a64_irq_eoi
                .a64_chk_tlb:
                    cmp @t0:32, tt.SGI_TLB_SHOOTDOWN_A64
                    b.ne .a64_chk_resched
                    adrp @tbl, tlb_req_ptr
                    add @tbl, @tbl, (tlb_req_ptr & 0xfff)
                    ldr @tbl, [@tbl]
                    cbz @tbl, .a64_irq_eoi
                    ldar @lo, [@tbl]                    // acquire req.gen
                    isb                                 // synchronize sender's tlbi ...is
                    add @hi, @cpu, tt.CpuLocal.tlb_gen
                    stlr @lo, [@hi]                     // release ack cpu.tlb_gen
                    b .a64_irq_eoi
                .a64_chk_resched:
                    cmp @t0:32, tt.SGI_RESCHED_A64
                    b.eq .a64_mark_resched
                    cmp @t0:32, tt.SGI_PROC_HALT_A64
                    b.ne .a64_chk_halt
                .a64_mark_resched:
                    ldr @t1:32, [@cpu, tt.CpuLocal.need_resched]
                    add @t1:32, @t1:32, 1
                    str @t1:32, [@cpu, tt.CpuLocal.need_resched]
                    b .a64_irq_eoi
                .a64_chk_halt:
                    cmp @t0:32, tt.SGI_PANIC_HALT_A64
                    b.ne .a64_chk_ext
                .a64_do_halt:
                    msr icc_eoir1_el1, @t0
                    isb
                    msr daifset, 0xf
                .a64_halt_spin:
                    wfi
                    b .a64_halt_spin
                .a64_chk_ext:
                    cmp @t0:32, 32
                    b.lo .a64_irq_eoi
                    cmp @t0:32, 1020
                    b.hs .a64_irq_eoi
                    adrp @tbl, trap_cb_ptr
                    add @tbl, @tbl, (trap_cb_ptr & 0xfff)
                    ldr @tbl, [@tbl]
                    cbz @tbl, .a64_irq_eoi
                    ldr @t1, [@tbl, lt.TrapCallbacks.on_ext_irq]
                    cbz @t1, .a64_irq_eoi
                    stp @t0, x30, [sp, -16]!
                    mov x0, @t0                         // arg0 = SPI INTID (32..1019)
                    blr @t1 // advise:contract lt.cb_ext_irq_fn
                    ldp @t0, x30, [sp], 16
                .a64_irq_eoi:
                    msr icc_eoir1_el1, @t0
                    isb
                .a64_irq_done:
                end

                t1:32 = mem32[cpu + tt.CpuLocal.irq_depth]
                t1:32 -= 1
                mem32[cpu + tt.CpuLocal.irq_depth] = t1:32

                // Post-EOI safe preemption check (only when preempt_count == 0 and need_resched != 0)
                t1:32 = mem32[cpu + tt.CpuLocal.preempt_count]
                if t1:32 == 0 then
                    t1:32 = mem32[cpu + tt.CpuLocal.need_resched]
                    if t1:32 ~= 0 then
                        addr @tbl, trap_cb_ptr
                        tbl = mem64[tbl]
                        if tbl ~= 0 then
                            t0 = mem64[tbl + lt.TrapCallbacks.on_sched_tick]
                            if t0 ~= 0 then
                                if_arch x86
                                    push rbp
                                    call @t0 // advise:contract lt.cb_sched_tick_fn
                                    pop rbp
                                elseif_arch aarch64
                                    stp x29, x30, [sp, -16]!
                                    blr @t0 // advise:contract lt.cb_sched_tick_fn
                                    ldp x29, x30, [sp], 16
                                end
                            end
                        end
                    end
                end
                ret
            end

            // Check for user-mode (Ring 3 / EL0) synchronous exception -> route to on_user_fault callback!
            // Never route emergency IST vectors (NMI=2, #DF=8, #MC=18) to user fault handler.
            t0 = 0
            if_arch x86
                mov @t1, qword [@tf + tt.TrapFrameX64.vector]
                cmp @t1, 2
                je .not_user_exc
                cmp @t1, 8
                je .not_user_exc
                cmp @t1, 18
                je .not_user_exc
                mov @t1, qword [@tf + tt.TrapFrameX64.cs]
                and @t1, 3
                cmp @t1, 3
                jne .not_user_exc
                mov @t0, 1
            .not_user_exc:
            elseif_arch aarch64
                ldr @t1, [@tf, tt.TrapFrameArm64.spsr_el1]
                and @t1, @t1, 0xf
                cbnz @t1, .not_user_exc
                mov @t0, 1
            .not_user_exc:
            end
            if t0 ~= 0 then
                addr @tbl, trap_cb_ptr
                tbl = mem64[tbl]
                if tbl ~= 0 then
                    t1 = mem64[tbl + lt.TrapCallbacks.on_user_fault]
                    if t1 ~= 0 then
                        if_arch x86
                            // Translate x86_64 vector -> FaultRecord.reason
                            mov r9, @tf
                            mov rax, qword [r9 + tt.TrapFrameX64.vector]
                            mov rdi, tt.FAULT_GENERAL
                            cmp rax, 14
                            jne .u_not_pf
                            mov rdi, tt.FAULT_PAGE_UNMAPPED
                            test qword [r9 + tt.TrapFrameX64.err_code], 1
                            jz .u_got_reason
                            mov rdi, tt.FAULT_PAGE_PERM
                            jmp .u_got_reason
                        .u_not_pf:
                            cmp rax, 6
                            jne .u_not_ud
                            mov rdi, tt.FAULT_ILLEGAL_INSN
                            jmp .u_got_reason
                        .u_not_ud:
                            cmp rax, 0
                            je .u_arith
                            cmp rax, 4
                            je .u_arith
                            cmp rax, 16
                            je .u_arith
                            cmp rax, 19
                            jne .u_not_ar
                        .u_arith:
                            mov rdi, tt.FAULT_ARITH
                            jmp .u_got_reason
                        .u_not_ar:
                            cmp rax, 17
                            jne .u_got_reason
                            mov rdi, tt.FAULT_ALIGN
                        .u_got_reason:
                            mov rsi, qword [r9 + tt.TrapFrameX64.cr2]
                            mov rdx, qword [r9 + tt.TrapFrameX64.rip]
                            mov rcx, qword [r9 + tt.TrapFrameX64.rsp]
                            mov r8, rax
                            shl r8, 32
                            or r8, qword [r9 + tt.TrapFrameX64.err_code]
                            push rbp
                            call @t1 // advise:contract lt.cb_user_fault_fn
                            pop rbp
                            ret
                        elseif_arch aarch64
                            mov x5, @tf
                            ldr x4, [x5, tt.TrapFrameArm64.esr_el1]
                            lsr x9, x4, 26
                            mov x0, tt.FAULT_GENERAL
                            cmp x9, 0x24                    // Data Abort from EL0
                            b.eq .a64_u_abrt
                            cmp x9, 0x20                    // Insn Abort from EL0
                            b.ne .a64_u_not_ab
                        .a64_u_abrt:
                            and x9, x4, 0x3f
                            and x9, x9, 0x3c
                            mov x0, tt.FAULT_PAGE_UNMAPPED
                            cmp x9, 0x0c                    // Permission fault (0x0c..0x0f)
                            b.ne .a64_u_got
                            mov x0, tt.FAULT_PAGE_PERM
                            b .a64_u_got
                        .a64_u_not_ab:
                            cmp x9, 0x00
                            b.ne .a64_u_not_ill
                            mov x0, tt.FAULT_ILLEGAL_INSN
                            b .a64_u_got
                        .a64_u_not_ill:
                            cmp x9, 0x22
                            b.eq .a64_u_al
                            cmp x9, 0x26
                            b.ne .a64_u_got
                        .a64_u_al:
                            mov x0, tt.FAULT_ALIGN
                        .a64_u_got:
                            ldr x1, [x5, tt.TrapFrameArm64.far_el1]
                            ldr x2, [x5, tt.TrapFrameArm64.elr_el1]
                            ldr x3, [x5, tt.TrapFrameArm64.sp_el0]
                            stp x29, x30, [sp, -16]!
                            blr @t1 // advise:contract lt.cb_user_fault_fn
                            ldp x29, x30, [sp], 16
                            ret
                        end
                    end
                end
            end

            // Synchronous kernel exception: extract fault PC
            if_arch x86
                mov @pc, qword [@tf + tt.TrapFrameX64.rip]
            elseif_arch aarch64
                ldr @pc, [@tf, tt.TrapFrameArm64.elr_el1]
            end

            // Binary-search static sorted ExFixupTable[0..fixup_tbl_cnt)
            addr @t0, fixup_tbl_ptr
            tbl = mem64[t0]
            addr @t0, fixup_tbl_cnt
            hi = mem64[t0]
            lo = 0

            while lo <u hi do
                mid = hi
                mid -= lo
                mid >>= 1
                mid += lo
                t0 = mid
                t0 <<= 4                                // * ExFixupEntry.SIZE (16)
                t0 += tbl
                t1 = mem64[t0 + tt.ExFixupEntry.fault_pc]
                if t1 == pc then
                    // Matched audited user-access / probe PC! Record telemetry and redirect.
                    t1 = mem64[t0 + tt.ExFixupEntry.fixup_pc]
                    addr @lo, last_fault_pc
                    mem64[lo] = pc
                    if_arch x86
                        mov @hi, qword [@tf + tt.TrapFrameX64.cr2]
                    elseif_arch aarch64
                        ldr @hi, [@tf, tt.TrapFrameArm64.far_el1]
                    end
                    addr @lo, last_fault_addr
                    mem64[lo] = hi
                    addr @lo, fixup_hit_count
                    hi = mem64[lo]
                    hi += 1
                    mem64[lo] = hi

                    if_arch x86
                        mov qword [@tf + tt.TrapFrameX64.rip], @t1
                        // Clear saved RFLAGS.AC (bit 18) so iretq cannot leak AC=1 after fault
                        mov @lo, qword [@tf + tt.TrapFrameX64.rflags]
                        and @lo, ~(1 << 18)
                        mov qword [@tf + tt.TrapFrameX64.rflags], @lo
                    elseif_arch aarch64
                        str @t1, [@tf, tt.TrapFrameArm64.elr_el1]
                    end
                    ret
                elseif t1 <u pc then
                    lo = mid
                    lo += 1
                else
                    hi = mid
                end
            end

            // Unhandled fatal kernel exception: broadcast PANIC_HALT IPI, emit crash line, exit QEMU (x64), halt
            if_arch x86
                cli
                mov r9, @tf
                // Best-effort non-blocking PANIC_HALT IPI to all peer CPUs if LAPIC is active (x2APIC or xAPIC)
                lea rax, [rel timer_eoi_va]
                mov rax, qword [rax]
                test rax, rax
                jz .x64_panic_no_ipi
                mov r10, rax
                mov ecx, 0x1b                           // IA32_APIC_BASE
                rdmsr
                test eax, (1 << 10)                     // x2APIC EXTD bit
                jz .x64_panic_xapic
                mfence
                lfence
                mov ecx, 0x830                          // IA32_X2APIC_ICR
                xor edx, edx
                mov eax, (0x000c4000 | tt.VEC_PANIC_HALT_X64)
                wrmsr
                jmp .x64_panic_no_ipi
            .x64_panic_xapic:
                mov ecx, 10000
            .x64_panic_icr_wait:
                test dword [r10 + 0x300], (1 << 12)
                jz .x64_panic_icr_send
                pause
                dec ecx
                jnz .x64_panic_icr_wait
            .x64_panic_icr_send:
                mov dword [r10 + 0x300], 0x000c4000 | tt.VEC_PANIC_HALT_X64
            .x64_panic_no_ipi:
                // Print "[KPANIC] vec=... err=... rip=... cr2=... cpu=..."
                lea rsi, [rel kpanic_s_hdr]
                mov r8, qword [r9 + tt.TrapFrameX64.vector]
                call x64_panic_kv
                lea rsi, [rel kpanic_s_err]
                mov r8, qword [r9 + tt.TrapFrameX64.err_code]
                call x64_panic_kv
                lea rsi, [rel kpanic_s_rip]
                mov r8, qword [r9 + tt.TrapFrameX64.rip]
                call x64_panic_kv
                lea rsi, [rel kpanic_s_cr2]
                mov r8, qword [r9 + tt.TrapFrameX64.cr2]
                call x64_panic_kv
                lea rsi, [rel kpanic_s_cpu]
                xor r8d, r8d
                test r15, r15
                jz .x64_panic_cpu_ok
                mov r8d, dword [r15 + tt.CpuLocal.cpu_id]
            .x64_panic_cpu_ok:
                call x64_panic_kv
                lea rsi, [rel kpanic_s_nl]
                call x64_panic_cstr
                mov al, typ.KTEST_EXIT_PANIC
                mov dx, 0xf4
                out dx, al
            .panic_x64:
                hlt
                jmp .panic_x64
            elseif_arch aarch64
                msr daifset, 0xf
                mov x5, @tf
                // Best-effort non-blocking PANIC_HALT SGI to peer CPUs if GICv3 is active
                adrp x10, timer_eoi_va
                add x10, x10, (timer_eoi_va & 0xfff)
                ldr x10, [x10]
                cbz x10, .a64_panic_no_ipi
                mrs x10, icc_sre_el1
                tst x10, 1
                b.eq .a64_panic_no_ipi
                mov x10, (tt.SGI_PANIC_HALT_A64 << 24)
                orr x10, x10, (1 << 40)
                dsb ishst
                msr icc_sgi1r_el1, x10
                isb
            .a64_panic_no_ipi:
                // Probe early UART fixmap via AT S1E1W before emitting panic line (never recurse on UART_KIND_NONE!)
                movz x10, 0x0000
                movk x10, 0xc800, lsl 32
                movk x10, 0xffff, lsl 48
                at s1e1w, x10
                isb
                mrs x10, s3_0_c7_c4_0                   // PAR_EL1
                tst x10, 1
                b.ne .panic_a64
                stp x29, x30, [sp, -16]!
                adrp x0, kpanic_a64_hdr
                add x0, x0, (kpanic_a64_hdr & 0xfff)
                ldr x1, [x5, tt.TrapFrameArm64.esr_el1]
                lsr x1, x1, 26
                bl a64_panic_kv
                adrp x0, kpanic_a64_esr
                add x0, x0, (kpanic_a64_esr & 0xfff)
                ldr x1, [x5, tt.TrapFrameArm64.esr_el1]
                bl a64_panic_kv
                adrp x0, kpanic_a64_far
                add x0, x0, (kpanic_a64_far & 0xfff)
                ldr x1, [x5, tt.TrapFrameArm64.far_el1]
                bl a64_panic_kv
                adrp x0, kpanic_a64_elr
                add x0, x0, (kpanic_a64_elr & 0xfff)
                ldr x1, [x5, tt.TrapFrameArm64.elr_el1]
                bl a64_panic_kv
                adrp x0, kpanic_a64_cpu
                add x0, x0, (kpanic_a64_cpu & 0xfff)
                mov x1, 0
                cbz x28, .a64_panic_cpu_ok
                ldr w1, [x28, tt.CpuLocal.cpu_id]
            .a64_panic_cpu_ok:
                bl a64_panic_kv
                adrp x0, kpanic_a64_nl
                add x0, x0, (kpanic_a64_nl & 0xfff)
                bl a64_panic_cstr
                ldp x29, x30, [sp], 16
            .panic_a64:
                wfi
                b .panic_a64
            end
        end

if_arch x86
    // Raw lock-free COM1 (0x3F8) panic helpers (0-byte stack, bounded wait, safe inside any fatal exception!)
    align 4
    contract x64_panic_cstr
        inputs    abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, flags
        stack_max 0
        stack_net 0
    end
    x64_panic_cstr:
        mov dx, 0x3fd
    .pc_loop:
        mov al, byte [rsi]
        test al, al
        jz .pc_done
        mov edi, 100000
    .pc_wait:
        in al, dx
        cmp al, 0xff
        je .pc_done
        test al, 0x20
        jnz .pc_send
        dec edi
        jnz .pc_wait
        jmp .pc_done
    .pc_send:
        mov dx, 0x3f8
        mov al, byte [rsi]
        out dx, al
        mov dx, 0x3fd
        inc rsi
        jmp .pc_loop
    .pc_done:
        ret

    align 4
    contract x64_panic_kv
        inputs    abi.arg1, abi.arg4
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, flags
        stack_max 16
        stack_net 0
    end
    x64_panic_kv:
        call x64_panic_cstr
        mov ecx, 16
    .ph_loop:
        rol r8, 4
        mov r10, r8
        and r10, 0x0f
        add r10b, 48
        cmp r10b, 58
        jb .ph_out
        add r10b, 7
    .ph_out:
        mov dx, 0x3fd
        mov edi, 100000
    .ph_wait:
        in al, dx
        cmp al, 0xff
        je .ph_done
        test al, 0x20
        jnz .ph_send
        dec edi
        jnz .ph_wait
        jmp .ph_done
    .ph_send:
        mov dx, 0x3f8
        mov al, r10b
        out dx, al
        dec ecx
        jnz .ph_loop
    .ph_done:
        ret

    // ---- x86_64 Naked Exception & IRQ Entry Stubs ----
    // Common frame layout matches TrapFrameX64 (192 bytes) exactly.
    align 16
    contract x64_trap_common
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, cpu, flags
        stack_max 1152
        stack_net -24
        naked
    end
    x64_trap_common:
        // Hardware pushed ss/rsp/rflags/cs/rip (+ err_code), stub pushed vector + flags (0=EXC, 1=IRQ)
        cld
        sub rsp, 8                                      // slot for cr2 (TrapFrameX64.cr2)
        push rdi
        push rsi
        push rdx
        push rcx
        push rax
        push r8
        push r9
        push r10
        push r11
        push rbx
        push rbp
        push r12
        push r13
        push r14
        push r15                                        // save interrupted r15 BEFORE reloading cpu
        // Gate clac on CR4.SMAP (bit 21) so non-SMAP CPUs (-cpu qemu64) never #UD triple-fault!
        mov rax, cr4
        test rax, (1 << 21)
        jz .skip_clac
        clac
    .skip_clac:
        // Swap GS if interrupted CPL == 3 (fast path, zero MSR reads) OR if a CPL == 0 exception
        // (e.g. #GP on iretq, NMI, #DF, #MC) landed inside a user-GS swapgs transition window.
        // Kernel GS is always canonical higher-half (bit 63 == 1); user GS is always lower-half (bit 63 == 0).
        // Callee-saved rbx tracks: bit 0 = did_swap, bit 1 = was_pinned_cpu (CPL0 & saved r15 == entry CpuLocal).
        xor ebx, ebx
        test qword [rsp + tt.TrapFrameX64.cs], 3
        jnz .do_swap_in
        cmp qword [rsp + tt.TrapFrameX64.flags], tt.TRAP_KIND_IRQ
        je .gs_ready                                    // maskable CPL0 IRQ (IF=1) cannot land in IF=0 swapgs window
        mov ecx, 0xc0000101                             // IA32_GS_BASE
        rdmsr
        test edx, edx                                   // bit 63 == 1 -> already kernel GS
        js .gs_ready
    .do_swap_in:
        swapgs
        mov ebx, 1
    .gs_ready:
        // Populate cr2 if #PF (vector == 14), else 0
        xor eax, eax
        cmp qword [rsp + tt.TrapFrameX64.vector], 14
        jne .no_cr2
        mov rax, cr2
    .no_cr2:
        mov qword [rsp + tt.TrapFrameX64.cr2], rax
        // Mandatory IRQ/trap reload invariant: unconditionally reload r15 from gs:[0]
        mov r15, qword [gs:0] // advise:ignore pin-clobber
        // Record whether interrupted CPL0 code held pinned CpuLocal in r15 (for SMP migration refresh)
        test ebx, 1
        jnz .not_pinned_kern
        cmp qword [rsp + tt.TrapFrameX64.r15], r15
        jne .not_pinned_kern
        or ebx, 2
    .not_pinned_kern:
        mov rdi, rsp                                    // arg0 = *TrapFrameX64 (16-byte aligned)
        call trap_dispatch
        // Close unmasked-IRQ window across r15 refresh and swapgs; iretq (iretq restores caller IF)
        cli
        // Refresh saved r15 to current CPU's CpuLocal ONLY if interrupted CPL0 code held pinned CpuLocal
        // (handles SMP kernel thread migration while preserving temporarily poisoned/spilled r15 verbatim!)
        test ebx, 2
        jz .skip_r15_refresh
        mov rax, qword [gs:0]
        mov qword [rsp + tt.TrapFrameX64.r15], rax
    .skip_r15_refresh:
        // Stash did_swap (bit 0 of callee-saved rbx) into dead cr2 slot before restoring GPRs
        mov qword [rsp + tt.TrapFrameX64.cr2], rbx
        pop r15 // advise:ignore pin-clobber
        pop r14
        pop r13
        pop r12
        pop rbp
        pop rbx
        pop r11
        pop r10
        pop r9
        pop r8
        pop rax
        pop rcx
        pop rdx
        pop rsi
        pop rdi
        test qword [rsp], 1                             // bit 0 = did_swap from dead cr2 slot
        jz .kern_ret
        add rsp, 32                                     // discard cr2, flags, vector, err_code
        swapgs
        iretq
    .kern_ret:
        add rsp, 32                                     // discard cr2, flags, vector, err_code
        iretq

    // ---- x86_64 SYSCALL / SYSRETQ Fast Path ----
    // Entry: rax=sys_num, rdi/rsi/rdx/r10/r8/r9=arg0..5, rcx=user RIP, r11=user RFLAGS, IF=0 (FMASK)
    align 16
    contract x64_syscall_entry
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, cpu, flags
        stack_max 2048
        stack_net 0
        naked
    end
    x64_syscall_entry:
        swapgs
        mov qword [gs:tt.CpuLocal.scratch_rsp], rsp     // save user RSP
        mov rsp, qword [gs:tt.CpuLocal.kstack_top] // advise:stack-reset

        // Build complete 192-byte TrapFrameX64 on thread kernel stack (16B aligned)
        push 0x1b                                       // ss (udata64 | 3)
        push qword [gs:tt.CpuLocal.scratch_rsp]         // user rsp (safely saved per-thread!)
        push r11                                        // user rflags
        push 0x23                                       // cs (ucode64 | 3)
        push rcx                                        // user rip
        push 0                                          // err_code
        push 0x100                                      // vector = 0x100 (syscall)
        push tt.TRAP_KIND_SYSCALL                       // flags
        push 0                                          // cr2
        push rdi
        push rsi
        push rdx
        push rcx
        push rax
        push r8
        push r9
        push r10
        push r11
        push rbx
        push rbp
        push r12
        push r13
        push r14
        push r15

        // Mandatory reload of pinned r15 = &CpuLocal[cpu_id]; enable IRQs during syscall handling
        mov r15, qword [gs:tt.CpuLocal.self_va] // advise:ignore pin-clobber
        inc qword [r15 + tt.CpuLocal.syscall_count]
        sti

        // Dispatch via verified callback on_syscall(arg0=sys_num, arg1=tf_ptr, cpu) -> (ret0, ret1)
        lea r11, [rel trap_cb_ptr]
        mov r11, qword [r11]
        test r11, r11
        jz .x64_sys_nosys
        mov r11, qword [r11 + lt.TrapCallbacks.on_syscall]
        test r11, r11
        jz .x64_sys_nosys
        mov rdi, qword [rsp + tt.TrapFrameX64.rax]
        mov rsi, rsp
        call r11 // advise:contract lt.cb_syscall_fn
        mov qword [rsp + tt.TrapFrameX64.rax], rax
        mov qword [rsp + tt.TrapFrameX64.rdx], rdx
        jmp .x64_sys_exit

    .x64_sys_nosys:
        xor eax, eax
        mov qword [rsp + tt.TrapFrameX64.rax], rax
        mov rax, -16                                    // ERR_UNSUPPORTED
        mov qword [rsp + tt.TrapFrameX64.rdx], rax

    .x64_sys_exit:
        cli
        // Check deferred reschedule before returning to Ring 3
        cmp dword [r15 + tt.CpuLocal.need_resched], 0
        je .x64_sys_canon
        lea r11, [rel trap_cb_ptr]
        mov r11, qword [r11]
        test r11, r11
        jz .x64_sys_canon
        mov r11, qword [r11 + lt.TrapCallbacks.on_resched]
        test r11, r11
        jz .x64_sys_canon
        call r11 // advise:contract lt.cb_sched_tick_fn
        cli

    .x64_sys_canon:
        // Validate canonical lower-half user RIP (rcx) and user RSP (CVE-2012-0217 defense!)
        mov rcx, qword [rsp + tt.TrapFrameX64.rip]
        mov r10, rcx
        shr r10, 47
        test r10, r10
        jnz .x64_sys_badret
        mov r10, qword [rsp + tt.TrapFrameX64.rsp]
        shr r10, 47
        test r10, r10
        jnz .x64_sys_badret

        // Sanitize returned RFLAGS in r11: IF=1, bit1=1, clear IOPL/NT/TF/DF/AC
        mov r11, qword [rsp + tt.TrapFrameX64.rflags]
        and r11, ~0x00047700
        or r11, 0x0202
        mov qword [rsp + tt.TrapFrameX64.r11], r11
        mov qword [rsp + tt.TrapFrameX64.rcx], rcx

        pop r15 // advise:ignore pin-clobber
        pop r14
        pop r13
        pop r12
        pop rbp
        pop rbx
        pop r11
        pop r10
        pop r9
        pop r8
        pop rax
        pop rcx
        pop rdx
        pop rsi
        pop rdi
        // Restore user RSP (offset 0xB0 - 0x78 = 56)
        mov rsp, qword [rsp + 56] // advise:stack-reset 0
        swapgs
        sysretq

    .x64_sys_badret:
        // Non-canonical return target -> route to on_user_fault with FAULT_GENERAL
        lea r11, [rel trap_cb_ptr]
        mov r11, qword [r11]
        test r11, r11
        jz .x64_sys_halt
        mov r11, qword [r11 + lt.TrapCallbacks.on_user_fault]
        test r11, r11
        jz .x64_sys_halt
        mov edi, tt.FAULT_GENERAL
        xor esi, esi
        mov rdx, qword [rsp + tt.TrapFrameX64.rip]
        mov rcx, qword [rsp + tt.TrapFrameX64.rsp]
        xor r8d, r8d
        call r11 // advise:contract lt.cb_user_fault_fn
    .x64_sys_halt:
        hlt
        jmp .x64_sys_halt

    // Per-vector minimal entry trampolines (pushed: err_code [if synthetic], vector, flags)
    align 16
    x64_exc_noerr:
        push 0                                          // synthetic err_code
        push 0                                          // vector=0 (#DE / generic)
        push tt.TRAP_KIND_EXC
        jmp x64_trap_common

    align 16
    x64_exc_db:
        push 0
        push 1                                          // vector=1 (#DB)
        push tt.TRAP_KIND_EXC
        jmp x64_trap_common

    align 16
    x64_exc_bp:
        push 0
        push 3                                          // vector=3 (#BP)
        push tt.TRAP_KIND_EXC
        jmp x64_trap_common

    align 16
    x64_exc_of:
        push 0
        push 4                                          // vector=4 (#OF)
        push tt.TRAP_KIND_EXC
        jmp x64_trap_common

    align 16
    x64_exc_br:
        push 0
        push 5                                          // vector=5 (#BR)
        push tt.TRAP_KIND_EXC
        jmp x64_trap_common

    align 16
    x64_exc_ud:
        push 0
        push 6
        push tt.TRAP_KIND_EXC
        jmp x64_trap_common

    align 16
    x64_exc_nm:
        push 0
        push 7                                          // vector=7 (#NM)
        push tt.TRAP_KIND_EXC
        jmp x64_trap_common

    align 16
    x64_exc_ts:
        push 10                                         // hardware already pushed err_code
        push tt.TRAP_KIND_EXC
        jmp x64_trap_common

    align 16
    x64_exc_np:
        push 11                                         // hardware already pushed err_code
        push tt.TRAP_KIND_EXC
        jmp x64_trap_common

    align 16
    x64_exc_ss:
        push 12                                         // hardware already pushed err_code
        push tt.TRAP_KIND_EXC
        jmp x64_trap_common

    align 16
    x64_exc_mf:
        push 0
        push 16                                         // vector=16 (#MF)
        push tt.TRAP_KIND_EXC
        jmp x64_trap_common

    align 16
    x64_exc_ac:
        push 17                                         // hardware already pushed err_code
        push tt.TRAP_KIND_EXC
        jmp x64_trap_common

    align 16
    x64_exc_xf:
        push 0
        push 19
        push tt.TRAP_KIND_EXC
        jmp x64_trap_common

    align 16
    x64_exc_cp:
        push 21                                         // vector=21 (#CP), hardware already pushed err_code
        push tt.TRAP_KIND_EXC
        jmp x64_trap_common

    align 16
    x64_exc_vc:
        push 29                                         // vector=29 (#VC), hardware already pushed err_code
        push tt.TRAP_KIND_EXC
        jmp x64_trap_common

    align 16
    x64_exc_sx:
        push 30                                         // vector=30 (#SX), hardware already pushed err_code
        push tt.TRAP_KIND_EXC
        jmp x64_trap_common

    align 16
    x64_exc_nmi:
        push 0
        push 2
        push tt.TRAP_KIND_EXC
        jmp x64_trap_common

    align 16
    x64_exc_df:
        push 8                                          // hardware already pushed err_code
        push tt.TRAP_KIND_EXC
        jmp x64_trap_common

    align 16
    x64_exc_gp:
        push 13
        push tt.TRAP_KIND_EXC
        jmp x64_trap_common

    align 16
    x64_exc_pf:
        push 14
        push tt.TRAP_KIND_EXC
        jmp x64_trap_common

    align 16
    x64_exc_mc:
        push 0
        push 18
        push tt.TRAP_KIND_EXC
        jmp x64_trap_common

    align 16
    x64_irq_timer:
        push 0
        push tt.VEC_TIMER_X64
        push tt.TRAP_KIND_IRQ
        jmp x64_trap_common

    align 16
    x64_irq_tlb:
        push 0
        push tt.VEC_TLB_SHOOTDOWN_X64
        push tt.TRAP_KIND_IRQ
        jmp x64_trap_common

    align 16
    x64_irq_resched:
        push 0
        push tt.VEC_RESCHED_X64
        push tt.TRAP_KIND_IRQ
        jmp x64_trap_common

    align 16
    x64_irq_proc_halt:
        push 0
        push tt.VEC_PROC_HALT_X64
        push tt.TRAP_KIND_IRQ
        jmp x64_trap_common

    align 16
    x64_irq_panic_halt:
        push 0
        push tt.VEC_PANIC_HALT_X64
        push tt.TRAP_KIND_IRQ
        jmp x64_trap_common

    align 16
    x64_irq_spurious:
        iretq

    align 16
    x64_irq_ext_common:
        push tt.TRAP_KIND_IRQ
        jmp x64_trap_common

    // 80 external device IRQ stubs (VEC_EXT_BASE_X64=48 .. VEC_EXT_MAX_X64=127), fixed 16-byte stride
    align 16
    x64_irq_ext_stubs:
        push 0
        push 48
        jmp x64_irq_ext_common
        align 16
        push 0
        push 49
        jmp x64_irq_ext_common
        align 16
        push 0
        push 50
        jmp x64_irq_ext_common
        align 16
        push 0
        push 51
        jmp x64_irq_ext_common
        align 16
        push 0
        push 52
        jmp x64_irq_ext_common
        align 16
        push 0
        push 53
        jmp x64_irq_ext_common
        align 16
        push 0
        push 54
        jmp x64_irq_ext_common
        align 16
        push 0
        push 55
        jmp x64_irq_ext_common
        align 16
        push 0
        push 56
        jmp x64_irq_ext_common
        align 16
        push 0
        push 57
        jmp x64_irq_ext_common
        align 16
        push 0
        push 58
        jmp x64_irq_ext_common
        align 16
        push 0
        push 59
        jmp x64_irq_ext_common
        align 16
        push 0
        push 60
        jmp x64_irq_ext_common
        align 16
        push 0
        push 61
        jmp x64_irq_ext_common
        align 16
        push 0
        push 62
        jmp x64_irq_ext_common
        align 16
        push 0
        push 63
        jmp x64_irq_ext_common
        align 16
        push 0
        push 64
        jmp x64_irq_ext_common
        align 16
        push 0
        push 65
        jmp x64_irq_ext_common
        align 16
        push 0
        push 66
        jmp x64_irq_ext_common
        align 16
        push 0
        push 67
        jmp x64_irq_ext_common
        align 16
        push 0
        push 68
        jmp x64_irq_ext_common
        align 16
        push 0
        push 69
        jmp x64_irq_ext_common
        align 16
        push 0
        push 70
        jmp x64_irq_ext_common
        align 16
        push 0
        push 71
        jmp x64_irq_ext_common
        align 16
        push 0
        push 72
        jmp x64_irq_ext_common
        align 16
        push 0
        push 73
        jmp x64_irq_ext_common
        align 16
        push 0
        push 74
        jmp x64_irq_ext_common
        align 16
        push 0
        push 75
        jmp x64_irq_ext_common
        align 16
        push 0
        push 76
        jmp x64_irq_ext_common
        align 16
        push 0
        push 77
        jmp x64_irq_ext_common
        align 16
        push 0
        push 78
        jmp x64_irq_ext_common
        align 16
        push 0
        push 79
        jmp x64_irq_ext_common
        align 16
        push 0
        push 80
        jmp x64_irq_ext_common
        align 16
        push 0
        push 81
        jmp x64_irq_ext_common
        align 16
        push 0
        push 82
        jmp x64_irq_ext_common
        align 16
        push 0
        push 83
        jmp x64_irq_ext_common
        align 16
        push 0
        push 84
        jmp x64_irq_ext_common
        align 16
        push 0
        push 85
        jmp x64_irq_ext_common
        align 16
        push 0
        push 86
        jmp x64_irq_ext_common
        align 16
        push 0
        push 87
        jmp x64_irq_ext_common
        align 16
        push 0
        push 88
        jmp x64_irq_ext_common
        align 16
        push 0
        push 89
        jmp x64_irq_ext_common
        align 16
        push 0
        push 90
        jmp x64_irq_ext_common
        align 16
        push 0
        push 91
        jmp x64_irq_ext_common
        align 16
        push 0
        push 92
        jmp x64_irq_ext_common
        align 16
        push 0
        push 93
        jmp x64_irq_ext_common
        align 16
        push 0
        push 94
        jmp x64_irq_ext_common
        align 16
        push 0
        push 95
        jmp x64_irq_ext_common
        align 16
        push 0
        push 96
        jmp x64_irq_ext_common
        align 16
        push 0
        push 97
        jmp x64_irq_ext_common
        align 16
        push 0
        push 98
        jmp x64_irq_ext_common
        align 16
        push 0
        push 99
        jmp x64_irq_ext_common
        align 16
        push 0
        push 100
        jmp x64_irq_ext_common
        align 16
        push 0
        push 101
        jmp x64_irq_ext_common
        align 16
        push 0
        push 102
        jmp x64_irq_ext_common
        align 16
        push 0
        push 103
        jmp x64_irq_ext_common
        align 16
        push 0
        push 104
        jmp x64_irq_ext_common
        align 16
        push 0
        push 105
        jmp x64_irq_ext_common
        align 16
        push 0
        push 106
        jmp x64_irq_ext_common
        align 16
        push 0
        push 107
        jmp x64_irq_ext_common
        align 16
        push 0
        push 108
        jmp x64_irq_ext_common
        align 16
        push 0
        push 109
        jmp x64_irq_ext_common
        align 16
        push 0
        push 110
        jmp x64_irq_ext_common
        align 16
        push 0
        push 111
        jmp x64_irq_ext_common
        align 16
        push 0
        push 112
        jmp x64_irq_ext_common
        align 16
        push 0
        push 113
        jmp x64_irq_ext_common
        align 16
        push 0
        push 114
        jmp x64_irq_ext_common
        align 16
        push 0
        push 115
        jmp x64_irq_ext_common
        align 16
        push 0
        push 116
        jmp x64_irq_ext_common
        align 16
        push 0
        push 117
        jmp x64_irq_ext_common
        align 16
        push 0
        push 118
        jmp x64_irq_ext_common
        align 16
        push 0
        push 119
        jmp x64_irq_ext_common
        align 16
        push 0
        push 120
        jmp x64_irq_ext_common
        align 16
        push 0
        push 121
        jmp x64_irq_ext_common
        align 16
        push 0
        push 122
        jmp x64_irq_ext_common
        align 16
        push 0
        push 123
        jmp x64_irq_ext_common
        align 16
        push 0
        push 124
        jmp x64_irq_ext_common
        align 16
        push 0
        push 125
        jmp x64_irq_ext_common
        align 16
        push 0
        push 126
        jmp x64_irq_ext_common
        align 16
        push 0
        push 127
        jmp x64_irq_ext_common
        align 16
    assert ($ - x64_irq_ext_stubs) == ((tt.VEC_EXT_MAX_X64 - tt.VEC_EXT_BASE_X64 + 1) * 16)

    // x64_set_idt_gate(arg0=vec, arg1=handler_va, arg2=ist_idx)
    align 4
    contract x64_set_idt_gate
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    x64_set_idt_gate:
        do
            let vec @ abi.arg0, hnd @ abi.arg1, ist @ abi.arg2
            let dst @ abi.arg3, tmp @ abi.t0
            addr @dst, idt_table
            vec <<= 4
            dst += vec
            // offset[15:0]
            mem16[dst + 0] = hnd
            // selector = 0x08 (kcode64)
            tmp = 0x08
            mem16[dst + 2] = tmp
            // ist[2:0]
            mem8[dst + 4] = ist
            // type_attr = 0x8E (Present, DPL=0, 64-bit Interrupt Gate -> clears IF on entry)
            tmp = 0x8e
            mem8[dst + 5] = tmp
            // offset[31:16]
            tmp = hnd
            tmp >>= 16
            mem16[dst + 6] = tmp
            // offset[63:32]
            tmp = hnd
            tmp >>= 32
            mem32[dst + 8] = tmp:32
            tmp = 0
            mem32[dst + 12] = tmp:32
            ret
        end

elseif_arch aarch64
    // Raw lock-free early-UART (PL011 at RUBY_EARLY_UART_VA) panic helpers with bounded wait (preserves x5=tf)
    align 4
    contract a64_panic_cstr
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg2, abi.arg3, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    a64_panic_cstr:
        movz x2, 0x0000
        movk x2, 0xc800, lsl 32
        movk x2, 0xffff, lsl 48                         // typ.RUBY_EARLY_UART_VA
    .a64_pc_loop:
        ldrb w3, [x0], 1
        cbz w3, .a64_pc_done
        movz w9, 0x86a0
        movk w9, 0x0001, lsl 16                         // 100,000 spin timeout
    .a64_pc_wait:
        ldr w10, [x2, 0x18]                             // PL011_FR
        dmb oshld
        cmn w10, 1                                      // 0xffffffff -> absent UART
        b.eq .a64_pc_done
        tst w10, 0x20                                   // PL011_FR_TXFF
        b.eq .a64_pc_send
        subs w9, w9, 1
        b.ne .a64_pc_wait
        b .a64_pc_done
    .a64_pc_send:
        dmb oshst
        str w3, [x2, 0]                                 // PL011_DR
        b .a64_pc_loop
    .a64_pc_done:
        ret

    align 4
    contract a64_panic_kv
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.t0, abi.t1, flags
        stack_max 16
        stack_net 0
    end
    a64_panic_kv:
        stp x29, x30, [sp, -16]!
        bl a64_panic_cstr
        movz x2, 0x0000
        movk x2, 0xc800, lsl 32
        movk x2, 0xffff, lsl 48                         // typ.RUBY_EARLY_UART_VA
        mov w4, 16
    .a64_ph_loop:
        lsr x3, x1, 60
        lsl x1, x1, 4
        add w3, w3, 48
        cmp w3, 58
        b.lo .a64_ph_out
        add w3, w3, 7
    .a64_ph_out:
        movz w9, 0x86a0
        movk w9, 0x0001, lsl 16                         // 100,000 spin timeout
    .a64_ph_wait:
        ldr w10, [x2, 0x18]
        dmb oshld
        cmn w10, 1
        b.eq .a64_ph_done
        tst w10, 0x20
        b.eq .a64_ph_send
        subs w9, w9, 1
        b.ne .a64_ph_wait
        b .a64_ph_done
    .a64_ph_send:
        dmb oshst
        str w3, [x2, 0]
        subs w4, w4, 1
        b.ne .a64_ph_loop
    .a64_ph_done:
        ldp x29, x30, [sp], 16
        ret

    // ---- AArch64 2048-byte Aligned VBAR_EL1 Vector Table (16 x 128 B slots) ----
    align 2048
    a64_vbar_table:
        // Current EL with SP0 (4 x 128B: forbidden -> fatal)
        b a64_vec_fatal
        align 128
        b a64_vec_fatal
        align 128
        b a64_vec_fatal
        align 128
        b a64_vec_fatal
        align 128
        // Current EL with SPx: Sync (+0x200), IRQ (+0x280), FIQ (+0x300), SError (+0x380)
        b a64_vec_spx_sync
        align 128
        b a64_vec_spx_irq
        align 128
        b a64_vec_fatal
        align 128
        b a64_vec_fatal
        align 128
        // Lower EL AArch64 (4 x 128B: EL0 Sync +0x400 -> a64_vec_spx_sync, EL0 IRQ +0x480 -> a64_vec_spx_irq)
        b a64_vec_spx_sync
        align 128
        b a64_vec_spx_irq
        align 128
        b a64_vec_fatal
        align 128
        b a64_vec_fatal
        align 128
        // Lower EL AArch32 (4 x 128B: forbidden -> fatal)
        b a64_vec_fatal
        align 128
        b a64_vec_fatal
        align 128
        b a64_vec_fatal
        align 128
        b a64_vec_fatal
        align 128

    assert ($ - a64_vbar_table) == 2048

    align 4
    contract a64_vec_spx_sync
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, cpu, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
        stack_max 2304
        stack_net 0
        naked
    end
    a64_vec_spx_sync:
        sub sp, sp, tt.TrapFrameArm64.SIZE
        stp x0, x1, [sp, 0]
        stp x2, x3, [sp, 16]
        stp x4, x5, [sp, 32]
        stp x6, x7, [sp, 48]
        stp x8, x9, [sp, 64]
        stp x10, x11, [sp, 80]
        stp x12, x13, [sp, 96]
        stp x14, x15, [sp, 112]
        stp x16, x17, [sp, 128]
        stp x18, x19, [sp, 144]
        stp x20, x21, [sp, 160]
        stp x22, x23, [sp, 176]
        stp x24, x25, [sp, 192]
        stp x26, x27, [sp, 208]
        stp x28, x29, [sp, 224]
        str x30, [sp, 240]
        mrs x0, sp_el0
        mrs x1, elr_el1
        mrs x2, spsr_el1
        mrs x3, esr_el1
        mrs x4, far_el1
        stp x0, x1, [sp, tt.TrapFrameArm64.sp_el0]
        stp x2, x3, [sp, tt.TrapFrameArm64.spsr_el1]
        str x4, [sp, tt.TrapFrameArm64.far_el1]
        str wzr, [sp, tt.TrapFrameArm64.irq_id]
        mrs x28, tpidr_el1 // advise:ignore pin-clobber
        str x28, [sp, tt.TrapFrameArm64.pad]

        // If EL0 (spsr_el1 & 0xF == 0) AND ESR_EL1.EC == 0x15 (SVC64) with imm16 == 0 -> syscall fast path
        tst x2, 0xf
        b.ne .a64_sync_exc
        lsr x9, x3, 26
        cmp x9, 0x15
        b.ne .a64_sync_exc
        and x9, x3, 0xffff
        cbnz x9, .a64_sync_exc
        mov w0, tt.TRAP_KIND_SYSCALL
        str w0, [sp, tt.TrapFrameArm64.flags]
        ldr x9, [x28, tt.CpuLocal.syscall_count]
        add x9, x9, 1
        str x9, [x28, tt.CpuLocal.syscall_count]
        msr daifclr, 0x2                                // unmask IRQs during syscall

        adrp x9, trap_cb_ptr
        add x9, x9, (trap_cb_ptr & 0xfff)
        ldr x9, [x9]
        cbz x9, .a64_sys_nosys
        ldr x9, [x9, lt.TrapCallbacks.on_syscall]
        cbz x9, .a64_sys_nosys
        ldr x0, [sp, 64]                                // x8 = sys_num
        mov x1, sp                                      // tf_ptr
        blr x9 // advise:contract lt.cb_syscall_fn
        stp x0, x1, [sp, 0]                             // return tuple (ret0=x0, ret1=x1)
        b .a64_el0_ret

    .a64_sys_nosys:
        mov x0, 0
        mov x1, -16
        stp x0, x1, [sp, 0]
        b .a64_el0_ret

    .a64_sync_exc:
        mov w0, tt.TRAP_KIND_EXC
        str w0, [sp, tt.TrapFrameArm64.flags]
        mov x0, sp
        bl trap_dispatch
    .a64_el0_ret:
        msr daifset, 0xf
        ldr x2, [sp, tt.TrapFrameArm64.spsr_el1]
        tst x2, 0xf
        b.ne a64_trap_ret
        ldr w9, [x28, tt.CpuLocal.need_resched]
        cbz w9, a64_trap_ret
        adrp x9, trap_cb_ptr
        add x9, x9, (trap_cb_ptr & 0xfff)
        ldr x9, [x9]
        cbz x9, a64_trap_ret
        ldr x9, [x9, lt.TrapCallbacks.on_resched]
        cbz x9, a64_trap_ret
        blr x9 // advise:contract lt.cb_sched_tick_fn
        msr daifset, 0xf
        b a64_trap_ret

    align 4
    contract a64_vec_spx_irq
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, cpu, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
        stack_max 1280
        stack_net 0
        naked
    end
    a64_vec_spx_irq:
        sub sp, sp, tt.TrapFrameArm64.SIZE
        stp x0, x1, [sp, 0]
        stp x2, x3, [sp, 16]
        stp x4, x5, [sp, 32]
        stp x6, x7, [sp, 48]
        stp x8, x9, [sp, 64]
        stp x10, x11, [sp, 80]
        stp x12, x13, [sp, 96]
        stp x14, x15, [sp, 112]
        stp x16, x17, [sp, 128]
        stp x18, x19, [sp, 144]
        stp x20, x21, [sp, 160]
        stp x22, x23, [sp, 176]
        stp x24, x25, [sp, 192]
        stp x26, x27, [sp, 208]
        stp x28, x29, [sp, 224]
        str x30, [sp, 240]
        mrs x0, sp_el0
        mrs x1, elr_el1
        mrs x2, spsr_el1
        stp x0, x1, [sp, tt.TrapFrameArm64.sp_el0]
        str x2, [sp, tt.TrapFrameArm64.spsr_el1]
        mrs x0, icc_iar1_el1
        str w0, [sp, tt.TrapFrameArm64.irq_id]
        mov w1, tt.TRAP_KIND_IRQ
        str w1, [sp, tt.TrapFrameArm64.flags]
        mrs x28, tpidr_el1 // advise:ignore pin-clobber
        str x28, [sp, tt.TrapFrameArm64.pad]
        mov x0, sp
        bl trap_dispatch
    a64_trap_ret:
        msr daifset, 0xf                                // close unmasked-IRQ window before restoring ELR/SPSR/SP_EL0 & eret
        ldp x0, x1, [sp, tt.TrapFrameArm64.sp_el0]
        ldr x2, [sp, tt.TrapFrameArm64.spsr_el1]
        msr sp_el0, x0
        msr elr_el1, x1
        msr spsr_el1, x2
        // If returning to EL1 (spsr[3:0] != 0), reload target CPU's CpuLocal into saved x28 ONLY if
        // interrupted x28 was the entry CpuLocal (preserving temporarily poisoned/spilled x28!).
        tst x2, 0xf
        b.eq .a64_ret_el0
        ldr x0, [sp, 224]
        ldr x1, [sp, tt.TrapFrameArm64.pad]
        cmp x0, x1
        b.ne .a64_ret_el0
        mrs x0, tpidr_el1
        str x0, [sp, 224]
    .a64_ret_el0:
        ldp x0, x1, [sp, 0]
        ldp x2, x3, [sp, 16]
        ldp x4, x5, [sp, 32]
        ldp x6, x7, [sp, 48]
        ldp x8, x9, [sp, 64]
        ldp x10, x11, [sp, 80]
        ldp x12, x13, [sp, 96]
        ldp x14, x15, [sp, 112]
        ldp x16, x17, [sp, 128]
        ldp x18, x19, [sp, 144]
        ldp x20, x21, [sp, 160]
        ldp x22, x23, [sp, 176]
        ldp x24, x25, [sp, 192]
        ldp x26, x27, [sp, 208]
        ldp x28, x29, [sp, 224] // advise:ignore pin-clobber
        ldr x30, [sp, 240]
        add sp, sp, tt.TrapFrameArm64.SIZE
        eret

    align 4
    contract a64_vec_fatal
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.t0, abi.t1, abi.lr, flags
        stack_max 32
        stack_net 0
        noreturn
        naked
    end
    a64_vec_fatal:
        msr daifset, 0xf
        // Probe early UART fixmap via AT S1E1W before emitting diagnostic line (never fault recursively!)
        movz x10, 0x0000
        movk x10, 0xc800, lsl 32
        movk x10, 0xffff, lsl 48
        at s1e1w, x10
        isb
        mrs x10, s3_0_c7_c4_0                           // PAR_EL1
        tst x10, 1
        b.ne .f_loop
        // Always emit header (a64_panic_cstr uses 0 bytes of stack)
        adrp x0, kpanic_a64_fatal
        add x0, x0, (kpanic_a64_fatal & 0xfff)
        bl a64_panic_cstr
        // Verify SP_EL1 is 16-byte aligned and writable before calling a64_panic_kv (16 B stack)
        mov x10, sp
        tst x10, 15
        b.ne .f_nl
        sub x10, x10, 16
        at s1e1w, x10
        isb
        mrs x10, s3_0_c7_c4_0                           // PAR_EL1
        tst x10, 1
        b.ne .f_nl
        adrp x0, kpanic_a64_esr
        add x0, x0, (kpanic_a64_esr & 0xfff)
        mrs x1, esr_el1
        bl a64_panic_kv
        adrp x0, kpanic_a64_far
        add x0, x0, (kpanic_a64_far & 0xfff)
        mrs x1, far_el1
        bl a64_panic_kv
        adrp x0, kpanic_a64_elr
        add x0, x0, (kpanic_a64_elr & 0xfff)
        mrs x1, elr_el1
        bl a64_panic_kv
        adrp x0, kpanic_a64_spsr
        add x0, x0, (kpanic_a64_spsr & 0xfff)
        mrs x1, spsr_el1
        bl a64_panic_kv
    .f_nl:
        adrp x0, kpanic_a64_nl
        add x0, x0, (kpanic_a64_nl & 0xfff)
        bl a64_panic_cstr
    .f_loop:
        wfi
        b .f_loop
end

    // traps_init_bsp(arg0=fixup_tbl_ptr, arg1=fixup_tbl_cnt) — install IDT / VBAR_EL1 (IRQs remain masked)
    align 4
    contract traps_init_bsp
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, flags
        stack_max 48
        stack_net 0
    end
    traps_init_bsp:
        do
            let in_tbl @ abi.arg0, in_cnt @ abi.arg1
            let p @ abi.arg2, vec @ abi.s0, hnd @ abi.arg1, ist @ abi.arg2
            let a0 @ abi.arg0

            frame save abi.lr, abi.s0, align 16
                addr @p, fixup_tbl_ptr
                mem64[p] = in_tbl
                addr @p, fixup_tbl_cnt
                mem64[p] = in_cnt

                if_arch x86
                    // Fill all 256 IDT gates with default no-err handler
                    xor ebx, ebx
                .fill_idt:
                    mov rdi, rbx
                    lea rsi, [rel x64_exc_noerr]
                    xor edx, edx
                    call x64_set_idt_gate
                    inc rbx
                    cmp rbx, 256
                    jb .fill_idt

                    // Wire architectural exceptions (IST1=#DF, IST2=NMI, IST3=#MC), timer, IPIs & spurious IRQ
                    lea rbx, [rel x64_idt_gates]
                .wire_idt:
                    lea rax, [rel x64_idt_gates_end]
                    cmp rbx, rax
                    jae .wire_done
                    mov edi, dword [rbx + 8]
                    mov rsi, qword [rbx + 0]
                    mov edx, dword [rbx + 12]
                    call x64_set_idt_gate
                    add rbx, 16
                    jmp .wire_idt
                .wire_done:

                    // Wire external device IRQ vectors 48..127 (80 x 16-byte stubs at x64_irq_ext_stubs)
                    mov rbx, tt.VEC_EXT_BASE_X64
                .wire_ext:
                    mov rdi, rbx
                    mov rax, rbx
                    sub rax, tt.VEC_EXT_BASE_X64
                    shl rax, 4
                    lea rsi, [rel x64_irq_ext_stubs]
                    add rsi, rax
                    xor edx, edx
                    call x64_set_idt_gate
                    inc rbx
                    cmp rbx, tt.VEC_EXT_MAX_X64
                    jbe .wire_ext

                    // Load IDTR (256 * 16 - 1 = 4095)
                    lea rax, [rel idtr_kern]
                    mov word [rax], 4095
                    lea rcx, [rel idt_table]
                    mov qword [rax + 2], rcx
                    lidt [rax]
                elseif_arch aarch64
                    bl traps_load_ap
                end
            end
            ret
        end
end
