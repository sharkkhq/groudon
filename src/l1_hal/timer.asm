// src/l1_hal/timer.asm — L1 HAL: Firmware-probed LAPIC/x2APIC+HPET (x86_64) & GICv3+CNTV (aarch64)
// Spec: docs/spec/04-arch-hal-traps-and-scheduling.md §2, 09-bringup-milestones-and-verification.md §3

import "l0/errors.asm" as err
import "l0/trap_types.asm" as tt
import "l0/platform_types.asm" as pt

Q35_HPET_PA     = 0xfed00000
VIRT_GICD_PA    = 0x08000000
VIRT_GICR_PA    = 0x080a0000
HW_SPIN_TIMEOUT = 1000000

region bss, nobits, align=16
    timer_cfg_ctrl_pa:  reserve u64             // Firmware-probed LAPIC / GICD PA
    timer_cfg_aux_pa:   reserve u64             // Firmware-probed HPET / GICR PA
    timer_ctrl_va:      reserve u64             // LAPIC VA (x64) or GICD VA (a64)
    timer_aux_va:       reserve u64             // HPET VA (x64) or BSP GICR VA (a64)
    timer_ticks_per_ms: reserve u64             // Calibrated LAPIC ticks/ms (x64) or CNTFRQ/1000 (a64)
    hpet_period_fs:     reserve u64             // Exact HPET femtoseconds per tick (x64)
    hpet_mult_s24:      reserve u64             // Exact fixed-point (period_fs << 24) / 1_000_000 (x64)
    hpet_last_64:       reserve u64             // Lock-free 64-bit wrap accumulator for 32-bit HPET (x64)
    timer_x2apic_en:    reserve u32             // 1 if x86_64 x2APIC (IA32_APIC_BASE[10]) is active
    timer_hpet_32bit:   reserve u32             // 1 if HPET GCAP_ID.COUNT_SIZE_CAP (bit 13) == 0
    tsc_cal_base:       reserve u64             // Cached Invariant TSC base from unified HPET window
    tsc_cal_mono_ns:    reserve u64             // Cached monotonic ns base from unified HPET window
    tsc_cal_mult:       reserve u64             // Cached (dns << 24) / dtsc multiplier
    tsc_cal_shift:      reserve u64             // Cached shift (24)
    tsc_cal_valid:      reserve u32             // 1 if unified timer_init calibrated Invariant TSC
    tsc_cal_pad:        reserve u32
end

region text
    // timer_configure_platform(arg0=plat_info_ptr)
    // Populates timer physical bases from firmware-probed PlatformInfo and detects x2APIC mode on x86_64.
    align 4
    contract timer_configure_platform
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    timer_configure_platform:
        do
            let pinfo @ abi.arg0, t0 @ abi.t0, t1 @ abi.t1
            if pinfo == 0 then
                ret
            end
            if_arch x86
                mov rax, qword [@pinfo + pt.PlatformInfo.lapic_pa]
                lea @t0, [rel timer_cfg_ctrl_pa]
                mov qword [@t0], rax
                mov rax, qword [@pinfo + pt.PlatformInfo.hpet_pa]
                lea @t0, [rel timer_cfg_aux_pa]
                mov qword [@t0], rax
                // Detect x2APIC mode via IA32_APIC_BASE[10] (EXTD)
                mov ecx, 0x1b
                rdmsr
                test eax, (1 << 10)
                jz .cfg_no_x2
                lea @t0, [rel timer_x2apic_en]
                mov dword [@t0], 1
                mov @t1, qword [@pinfo + pt.PlatformInfo.flags]
                or @t1, pt.PLAT_F_X2APIC
                mov qword [@pinfo + pt.PlatformInfo.flags], @t1
                ret
            .cfg_no_x2:
                lea @t0, [rel timer_x2apic_en]
                mov dword [@t0], 0
            elseif_arch aarch64
                ldr @t1, [@pinfo, pt.PlatformInfo.gicd_pa]
                adrp @t0, timer_cfg_ctrl_pa
                add @t0, @t0, (timer_cfg_ctrl_pa & 0xfff)
                str @t1, [@t0]
                ldr @t1, [@pinfo, pt.PlatformInfo.gicr_pa]
                adrp @t0, timer_cfg_aux_pa
                add @t0, @t0, (timer_cfg_aux_pa & 0xfff)
                str @t1, [@t0]
            end
            ret
        end

    // timer_hw_addrs() -> (ret0=ctrl_pa, ret1=aux_pa)
    // Returns firmware-probed physical MMIO bases for L5 to map via vmm_map_mmio(MEM_ATTR_UC) before timer_init.
    align 4
    contract timer_hw_addrs
        inputs    none
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg3, abi.ret0, abi.ret1, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    timer_hw_addrs:
        do
            if_arch x86
                lea r10, [rel timer_cfg_ctrl_pa]
                mov rax, qword [r10]
                test rax, rax
                jnz .x64_ctrl_ok
                mov ecx, 0x1b                           // IA32_APIC_BASE fallback
                rdmsr
                shl rdx, 32
                or rax, rdx
                mov r10, 0x000ffffffffff000
                and rax, r10                            // ret0 = LAPIC PA
            .x64_ctrl_ok:
                lea r10, [rel timer_cfg_aux_pa]
                mov rdx, qword [r10]
                test rdx, rdx
                jnz .x64_aux_ok
                mov edx, Q35_HPET_PA                    // fallback only if ACPI HPET absent
            .x64_aux_ok:
            elseif_arch aarch64
                adrp x9, timer_cfg_ctrl_pa
                add x9, x9, (timer_cfg_ctrl_pa & 0xfff)
                ldr x0, [x9]
                cbnz x0, .a64_ctrl_ok
                mov x0, VIRT_GICD_PA                    // fallback only if ACPI/FDT omitted GICD
            .a64_ctrl_ok:
                adrp x9, timer_cfg_aux_pa
                add x9, x9, (timer_cfg_aux_pa & 0xfff)
                ldr x1, [x9]
                cbnz x1, .a64_aux_ok
                mov x1, VIRT_GICR_PA                    // fallback only if ACPI/FDT omitted GICR
            .a64_aux_ok:
            end
            ret
        end

if_arch x86
    // x64_hpet_read_ticks(rdi=hpet_va) -> rax=64-bit monotonic HPET counter (handles 32-bit wrap safely)
    align 4
    contract x64_hpet_read_ticks
        inputs    rdi
        outputs   rax
        clobbers  rsi, rdx, rax, r10, r11, flags
        stack_max 0
        stack_net 0
    end
    x64_hpet_read_ticks:
        mov rax, qword [rdi + 0xf0]
        lea r10, [rel timer_hpet_32bit]
        cmp dword [r10], 0
        je .hpet_64_ret
        mov eax, eax                                    // zero-extend 32-bit counter
        mov rsi, rax                                    // rsi = cur_lo
        lea r10, [rel hpet_last_64]
    .hpet_cas:
        mov rax, qword [r10]                            // old_64 = (hi << 32) | old_lo
        mov edx, esi                                    // cur_lo
        sub edx, eax                                    // diff = (cur_lo - old_lo) & 0xffffffff
        jz .hpet_64_ret                                 // equal -> return old_64
        test edx, 0x80000000                            // diff >= 2^31 -> stale pre-wrap or behind SMP read
        jnz .hpet_64_ret                                // return old_64 without advancing high 32 bits
        mov r11, rax
        add r11, rdx                                    // new_64 = old_64 + diff (adds 1<<32 iff cur_lo < old_lo && diff < 2^31)
        lock cmpxchg qword [r10], r11
        jne .hpet_cas
        mov rax, r11
    .hpet_64_ret:
        ret
end

    // timer_init(arg0=ctrl_va, arg1=aux_va) -> ret0=OK(0) or ERR_IO
    align 4
    contract timer_init
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
        stack_max 32
        stack_net 0
    end
    timer_init:
        do
            let ctrl @ abi.arg0, aux @ abi.arg1, p @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1, r0 @ abi.ret0

            addr @p, timer_ctrl_va
            mem64[p] = ctrl
            addr @p, timer_aux_va
            mem64[p] = aux

            if_arch x86
                // 1. Mask legacy 8259 PIC completely so no spurious legacy IRQs fire
                mov al, 0xff
                out 0xa1, al
                out 0x21, al

                // 2. Detect live x2APIC state (IA32_APIC_BASE[10] EXTD) and enable LAPIC + mask LINT0/LINT1/ERR
                mov ecx, 0x1b
                rdmsr
                test eax, (1 << 10)
                jz .init_xapic
                lea @p, [rel timer_x2apic_en]
                mov dword [@p], 1
                xor edx, edx
                xor eax, eax
                mov ecx, 0x808                          // x2APIC TPR = 0
                wrmsr
                mov eax, 0x1ff
                mov ecx, 0x80f                          // x2APIC SVR = APIC enable | spurious 0xff
                wrmsr
                mov eax, 0x10000
                mov ecx, 0x835                          // x2APIC LVT LINT0 masked
                wrmsr
                mov ecx, 0x836                          // x2APIC LVT LINT1 masked
                wrmsr
                mov ecx, 0x837                          // x2APIC LVT Error masked
                wrmsr
                jmp .init_hpet
            .init_xapic:
                lea @p, [rel timer_x2apic_en]
                mov dword [@p], 0
                mov dword [@ctrl + 0x80], 0             // TPR = 0
                mov dword [@ctrl + 0xf0], 0x1ff         // SVR = 0x100 | 0xff
                mov dword [@ctrl + 0x350], 0x10000      // LVT LINT0 masked
                mov dword [@ctrl + 0x360], 0x10000      // LVT LINT1 masked
                mov dword [@ctrl + 0x370], 0x10000      // LVT Error masked

            .init_hpet:
                // 3. Read HPET GCAP_ID: bit 13 COUNT_SIZE_CAP (64-bit vs 32-bit) & bits 63..32 period (fs/tick)
                mov rax, qword [@aux + 0x00]
                mov ecx, 1
                test eax, (1 << 13)
                jz .hpet_is_32
                xor ecx, ecx
            .hpet_is_32:
                lea @p, [rel timer_hpet_32bit]
                mov dword [@p], ecx
                lea @p, [rel hpet_last_64]
                mov qword [@p], 0

                shr rax, 32                             // period_fs
                test rax, rax
                jz .x64_err
                cmp rax, 0x05f5e100                     // HPET spec max <= 10^8 fs (100 ns)
                ja .x64_err
                lea @p, [rel hpet_period_fs]
                mov qword [@p], rax
                mov r10, rax                            // r10 = period_fs

                // Exact fixed-point mult = (period_fs << 24) / 1_000_000 (sub-ppb accuracy!)
                shl rax, 24
                xor edx, edx
                mov rcx, 1000000
                div rcx
                test rax, rax
                jnz .mult_ok
                mov eax, 1
            .mult_ok:
                lea @p, [rel hpet_mult_s24]
                mov qword [@p], rax

                // Enable HPET main counter (GEN_CONF bit 0)
                mov rax, qword [@aux + 0x10]
                or rax, 1
                mov qword [@aux + 0x10], rax
                // Seed 32-bit HPET accumulator with live counter so warm-reboot counters >= 2^31 never stall
                lea @p, [rel timer_hpet_32bit]
                cmp dword [@p], 0
                je .hpet_seed_done
                mov eax, dword [@aux + 0xf0]
                lea @p, [rel hpet_last_64]
                mov qword [@p], rax
            .hpet_seed_done:

                // 4. Calibrate LAPIC timer (DIV=16, LVT masked) AND Invariant TSC simultaneously
                //    over a single exact 2 ms HPET window (2e12 / period_fs ticks = 28k..200k ticks)
                lea @p, [rel tsc_cal_valid]
                mov dword [@p], 0

                lea @p, [rel timer_x2apic_en]
                cmp dword [@p], 0
                jne .cal_start_x2
                mov dword [@ctrl + 0x3e0], 0x3          // DIV = 16
                mov dword [@ctrl + 0x320], 0x10000      // LVT_TIMER masked
                jmp .cal_check_tsc
            .cal_start_x2:
                xor edx, edx
                mov eax, 0x3
                mov ecx, 0x83e                          // x2APIC DCR = DIV 16
                wrmsr
                mov eax, 0x10000
                mov ecx, 0x832                          // x2APIC LVT_TIMER masked
                wrmsr

            .cal_check_tsc:
                push rbx
                push rbp
                // Check Invariant TSC (CPUID 0x80000007 EDX bit 8) -> ebp = 1 if supported
                mov eax, 0x80000000
                cpuid
                cmp eax, 0x80000007
                jb .cal_no_inv_tsc
                mov eax, 0x80000007
                cpuid
                test edx, (1 << 8)
                jz .cal_no_inv_tsc
                mov ebp, 1
                jmp .cal_prep_hpet
            .cal_no_inv_tsc:
                xor ebp, ebp

            .cal_prep_hpet:
                mov r8, qword [@aux + 0xf0]             // hpet start (if 32-bit, mask low 32)
                lea @p, [rel timer_hpet_32bit]
                cmp dword [@p], 0
                je .cal_start_64
                mov r8d, r8d
            .cal_start_64:
                lfence
                rdtsc
                shl rdx, 32
                or rax, rdx
                mov rbx, rax                            // rbx = tsc_start

                // target delta = 2_000_000_000_000 fs / period_fs (exact!)
                lea @p, [rel hpet_period_fs]
                mov r10, qword [@p]
                mov rax, 2000000000000
                xor edx, edx
                div r10                                 // rax = hpet ticks for 2 ms
                mov r11, rax                            // r11 = delta_ticks

                lea @p, [rel timer_x2apic_en]
                cmp dword [@p], 0
                jne .cal_kick_x2
                mov dword [@ctrl + 0x380], 0xffffffff
                jmp .cal_wait
            .cal_kick_x2:
                xor edx, edx
                mov eax, 0xffffffff
                mov ecx, 0x838                          // x2APIC ICR = 0xffffffff
                wrmsr

            .cal_wait:
                mov rax, qword [@aux + 0xf0]
                lea @p, [rel timer_hpet_32bit]
                cmp dword [@p], 0
                je .cal_cmp_64
                sub eax, r8d                            // wrap-safe unsigned 32-bit delta
                mov eax, eax
                cmp rax, r11
                jb .cal_wait
                jmp .cal_got_end
            .cal_cmp_64:
                sub rax, r8
                cmp rax, r11
                jb .cal_wait

            .cal_got_end:
                mov r11, rax                            // r11 = actual dhpet
                lfence
                rdtsc
                shl rdx, 32
                or rax, rdx
                mov r10, rax                            // r10 = tsc_end
                sub r10, rbx                            // r10 = dtsc
                mov rbx, rax                            // rbx = tsc_end

                // Read LAPIC CCR & stop countdown
                lea @p, [rel timer_x2apic_en]
                cmp dword [@p], 0
                jne .cal_stop_x2
                mov eax, dword [@ctrl + 0x390]          // LAPIC current count
                mov dword [@ctrl + 0x380], 0            // stop countdown
                jmp .cal_compute
            .cal_stop_x2:
                mov ecx, 0x839                          // x2APIC CCR
                rdmsr                                   // eax = current count
                mov ecx, eax
                xor eax, eax
                xor edx, edx
                push rcx
                mov ecx, 0x838                          // x2APIC ICR = 0
                wrmsr
                pop rax

            .cal_compute:
                mov ecx, 0xffffffff
                sub ecx, eax                            // elapsed LAPIC ticks in 2 ms
                mov eax, ecx
                shr eax, 1                              // ticks_per_ms = elapsed / 2
                test rax, rax
                jnz .cal_ok
                mov eax, 1000
            .cal_ok:
                lea @p, [rel timer_ticks_per_ms]
                mov qword [@p], rax

                // Cache Invariant TSC calibration from this same 2 ms HPET window (0 ms extra boot spin!)
                test ebp, ebp
                jz .cal_tsc_done
                test r10, r10
                jz .cal_tsc_done
                // dns = (dhpet * hpet_mult_s24) >> 24
                mov rax, r11
                lea @p, [rel hpet_mult_s24]
                mov rcx, qword [@p]
                mul rcx
                shrd rax, rdx, 24                       // rax = dns
                test rax, rax
                jz .cal_tsc_done
                // mult = (dns << 24) / dtsc (#DE guarded)
                mov rdx, rax
                shl rax, 24
                shr rdx, 40
                cmp rdx, r10
                jae .cal_tsc_done
                div r10                                 // rax = clock_mult
                test rax, rax
                jz .cal_tsc_done
                mov r10, rax                            // save clock_mult in r10
                // mono_base_ns = ((hpet_start + dhpet) * hpet_mult_s24) >> 24
                mov rax, r8
                add rax, r11                            // hpet_end_64
                mul rcx
                shrd rax, rdx, 24                       // rax = mono_base_ns
                lea @p, [rel tsc_cal_base]
                mov qword [@p], rbx
                lea @p, [rel tsc_cal_mono_ns]
                mov qword [@p], rax
                lea @p, [rel tsc_cal_mult]
                mov qword [@p], r10
                lea @p, [rel tsc_cal_shift]
                mov qword [@p], 24
                lea @p, [rel tsc_cal_valid]
                mov dword [@p], 1
            .cal_tsc_done:
                pop rbp
                pop rbx

                // Arm LVT_TIMER in one-shot mode on VEC_TIMER_X64 (32), unmasked
                lea @p, [rel timer_x2apic_en]
                cmp dword [@p], 0
                jne .cal_lvt_x2
                mov dword [@ctrl + 0x320], tt.VEC_TIMER_X64
                jmp .cal_ret_ok
            .cal_lvt_x2:
                xor edx, edx
                mov eax, tt.VEC_TIMER_X64
                mov ecx, 0x832
                wrmsr
            .cal_ret_ok:
                xor eax, eax
                jmp .x64_done
            .x64_err:
                mov rax, err.ERR_IO
            .x64_done:
            elseif_arch aarch64
                // 1. Enable GICD (ARE_NS | EnableGrp1NS) and wait for GICD_CTLR.RWP (bit 31) with timeout
                mov w9, 0x12
                str w9, [@ctrl, 0]
                dmb oshst
                movz w10, (HW_SPIN_TIMEOUT & 0xffff)
                movk w10, (HW_SPIN_TIMEOUT >> 16), lsl 16
            .wait_rwp:
                ldr w9, [@ctrl, 0]
                dmb oshld
                tst w9, (1 << 31)
                b.eq .rwp_done
                subs w10, w10, 1
                b.ne .wait_rwp
            .rwp_done:
                // 2. Wake BSP GICR, enable SGIs 0..3 + PPI 27, program priorities, init GICv3 ICC & mask CNTV
                str x30, [sp, -16]!
                mov x0, @aux
                bl a64_init_gicr_cpu
                ldr x30, [sp], 16
                // 3. Guard CNTFRQ_EL0 == 0 and cache ticks_per_ms = max(1, CNTFRQ_EL0 / 1000)
                mrs x9, cntfrq_el0
                cbz x9, .a64_err
                mov x10, 1000
                udiv x9, x9, x10
                cbnz x9, .a64_tpm_ok
                mov x9, 1
            .a64_tpm_ok:
                adrp x10, timer_ticks_per_ms
                add x10, x10, (timer_ticks_per_ms & 0xfff)
                str x9, [x10]
                mov x0, 0
                ret
            .a64_err:
                mov x0, err.ERR_IO
            end
            ret
        end

    // timer_now_ns() -> ret0=monotonic nanoseconds
    align 4
    contract timer_now_ns
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 16
        stack_net 0
    end
    timer_now_ns:
        do
            if_arch x86
                lea rdi, [rel timer_aux_va]
                mov rdi, qword [rdi]
                call x64_hpet_read_ticks                // rax = exact 64-bit HPET ticks
                lea rsi, [rel hpet_mult_s24]
                mov r10, qword [rsi]
                xor edx, edx
                mul r10                                 // rdx:rax = ticks * mult_s24
                shrd rax, rdx, 24                       // rax = (ticks * mult_s24) >> 24
            elseif_arch aarch64
                isb
                mrs x0, cntvct_el0
                mrs x1, cntfrq_el0
                cbz x1, .a64_now_zero
                // (cnt / freq) * 1e9 + ((cnt % freq) * 1e9) / freq
                udiv x2, x0, x1
                msub x9, x2, x1, x0
                movz x10, 0xca00
                movk x10, 0x3b9a, lsl 16                // 1_000_000_000
                mul x2, x2, x10
                mul x9, x9, x10
                udiv x9, x9, x1
                add x0, x2, x9
                ret
            .a64_now_zero:
                mov x0, 0
            end
            ret
        end

    // timer_arm_oneshot_ms(arg0=ms) — arm local one-shot timer for `ms` milliseconds
    align 4
    contract timer_arm_oneshot_ms
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, flags
        stack_max 16
        stack_net 0
    end
    timer_arm_oneshot_ms:
        do
            let ms @ abi.arg0, tpm @ abi.arg1, base @ abi.arg2, tmp @ abi.t0
            addr @base, timer_ticks_per_ms
            tpm = mem64[base]
            if_arch x86
                push rax
                push rcx
                mov rax, @ms
                mul @tpm                                // rdx:rax = ms * tpm
                test rdx, rdx
                jnz .ms_clamp_max
                mov @tmp, 0xffffffff
                cmp rax, @tmp
                jbe .ms_chk_zero
            .ms_clamp_max:
                mov eax, 0xffffffff
                jmp .ms_write
            .ms_chk_zero:
                test eax, eax
                jnz .ms_write
                mov eax, 1
            .ms_write:
                lea @base, [rel timer_x2apic_en]
                cmp dword [@base], 0
                jne .ms_x2
                lea @base, [rel timer_ctrl_va]
                mov @base, qword [@base]
                mov dword [@base + 0x320], tt.VEC_TIMER_X64 // unmask LVT_TIMER (one-shot)
                mov dword [@base + 0x380], eax          // LAPIC_INIT_CNT
                jmp .ms_done
            .ms_x2:
                mov r10d, eax
                xor edx, edx
                mov eax, tt.VEC_TIMER_X64
                mov ecx, 0x832                          // x2APIC LVT_TIMER unmasked
                wrmsr
                mov eax, r10d
                mov ecx, 0x838                          // x2APIC ICR
                wrmsr
            .ms_done:
                pop rcx
                pop rax
            elseif_arch aarch64
                umulh @base, @ms, @tpm
                cbz @base, .a64_ms_mul
                movz @ms, 0xffff
                movk @ms, 0xffff, lsl 16
                movk @ms, 0xffff, lsl 32                // safe clamped delta
                b .a64_ms_arm
            .a64_ms_mul:
                mul @ms, @ms, @tpm
                cbnz @ms, .a64_ms_arm
                mov @ms, 1
            .a64_ms_arm:
                isb
                mrs @tmp, cntvct_el0
                add @tmp, @tmp, @ms
                msr cntv_cval_el0, @tmp
                mov @tmp, 1                             // ENABLE=1, IMASK=0
                msr cntv_ctl_el0, @tmp
                isb
            end
            ret
        end

    // timer_arm_oneshot_ns(arg0=ns) — nanosecond-granular local one-shot timer (min 1 tick, overflow-proof!)
    align 4
    contract timer_arm_oneshot_ns
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 16
        stack_net 0
    end
    timer_arm_oneshot_ns:
        do
            let ns @ abi.arg0, tpm @ abi.arg1, base @ abi.arg2, tmp @ abi.t0
            addr @base, timer_ticks_per_ms
            tpm = mem64[base]
            if_arch x86
                // ticks = (ns * ticks_per_ms + 999_999) / 1_000_000 (clamped [1, 0xFFFFFFFF], #DE-proof!)
                test @tpm, @tpm
                jz .x64_ns_one
                mov rax, @ns
                mul @tpm                                // rdx:rax = ns * tpm
                add rax, 999999
                adc rdx, 0
                mov @tmp, 1000000
                cmp rdx, @tmp                           // guard #DE: if rdx >= 1_000_000, quotient >= 2^64 > 0xFFFFFFFF
                jae .x64_ns_max
                div @tmp
                test rax, rax
                jnz .x64_ns_nz
            .x64_ns_one:
                mov eax, 1
                jmp .x64_ns_ok
            .x64_ns_nz:
                mov @tmp, 0xffffffff
                cmp rax, @tmp
                jbe .x64_ns_ok
            .x64_ns_max:
                mov eax, 0xffffffff
            .x64_ns_ok:
                lea @base, [rel timer_x2apic_en]
                cmp dword [@base], 0
                jne .x64_ns_x2
                lea @base, [rel timer_ctrl_va]
                mov @base, qword [@base]
                mov dword [@base + 0x320], tt.VEC_TIMER_X64
                mov dword [@base + 0x380], eax
                ret
            .x64_ns_x2:
                push rcx
                mov r10d, eax
                xor edx, edx
                mov eax, tt.VEC_TIMER_X64
                mov ecx, 0x832                          // x2APIC LVT_TIMER unmasked
                wrmsr
                mov eax, r10d
                mov ecx, 0x838                          // x2APIC ICR
                wrmsr
                pop rcx
            elseif_arch aarch64
                // Overflow-proof ticks = (ns * ticks_per_ms + 999_999) / 1_000_000 (minimum 1)
                cbz @tpm, .a64_ns_one
                movz x10, 0x4240
                movk x10, 0x000f, lsl 16                // x10 = 1_000_000
                umulh x9, @ns, @tpm
                cbnz x9, .a64_ns_large
                mul x9, @ns, @tpm
                movz x1, 0x423f
                movk x1, 0x000f, lsl 16                 // 999_999
                adds x9, x9, x1
                b.cs .a64_ns_large
                udiv x9, x9, x10
                cbnz x9, .a64_ns_nz
            .a64_ns_one:
                mov x9, 1
                b .a64_ns_nz
            .a64_ns_large:
                // Divide ns by 1_000_000 first to avoid 64-bit multiply wraparound
                udiv x2, @ns, x10
                umulh x9, x2, @tpm
                cbz x9, .a64_ns_lmul
                movz x9, 0xffff
                movk x9, 0xffff, lsl 16
                movk x9, 0xffff, lsl 32                 // clamped safe large tick delta
                b .a64_ns_nz
            .a64_ns_lmul:
                mul x9, x2, @tpm
                cbnz x9, .a64_ns_nz
                mov x9, 1
            .a64_ns_nz:
                isb
                mrs x10, cntvct_el0
                add x10, x10, x9
                msr cntv_cval_el0, x10
                mov x10, 1
                msr cntv_ctl_el0, x10
                isb
            end
            ret
        end

    // timer_calibrate_syspage(arg0=out_cal_u64x4) -> ret0=flags (SYSPAGE_CLOCK_USERSPACE_SAFE or 0)
    // Writes [tsc_or_cnt_base, mono_base_ns, clock_mult, clock_shift] to out_cal_u64x4 (4 u64s).
    align 4
    contract timer_calibrate_syspage
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    timer_calibrate_syspage:
        do
            let out @ abi.arg0
            if_arch x86
                // Fast path: reuse unified 2 ms HPET+TSC hardware calibration from timer_init (0 ms extra spin!)
                lea r10, [rel tsc_cal_valid]
                cmp dword [r10], 0
                je .x64_cal_live
                lea r10, [rel tsc_cal_base]
                mov rax, qword [r10]
                mov qword [@out + 0], rax
                lea r10, [rel tsc_cal_mono_ns]
                mov rax, qword [r10]
                mov qword [@out + 8], rax
                lea r10, [rel tsc_cal_mult]
                mov rax, qword [r10]
                mov qword [@out + 16], rax
                lea r10, [rel tsc_cal_shift]
                mov rax, qword [r10]
                mov qword [@out + 24], rax
                mov eax, 1                              // SYSPAGE_CLOCK_USERSPACE_SAFE
                ret
            .x64_cal_live:
                push rbx
                push rbp
                mov r8, @out
                // Check Invariant TSC (CPUID 0x80000007 EDX bit 8)
                mov eax, 0x80000000
                cpuid
                cmp eax, 0x80000007
                jb .x64_cal_no
                mov eax, 0x80000007
                cpuid
                test edx, (1 << 8)
                jz .x64_cal_no

                // Verify HPET period_fs is valid before calibration
                lea r10, [rel hpet_period_fs]
                mov r10, qword [r10]
                test r10, r10
                jz .x64_cal_no

                lea r9, [rel timer_aux_va]
                mov r9, qword [r9]
                mov rdi, r9
                call x64_hpet_read_ticks
                mov rbp, rax                            // rbp = hpet_start (preserved across calls!)
                lfence
                rdtsc
                shl rdx, 32
                or rax, rdx
                mov rbx, rax                            // rbx = tsc_start
                // Target ticks for exact 2 ms = 2_000_000_000_000 fs / period_fs
                lea r10, [rel hpet_period_fs]
                mov r10, qword [r10]
                mov rax, 2000000000000
                xor edx, edx
                div r10
                add rax, rbp
                mov rcx, rax                            // hpet_target
            .x64_cal_wait:
                push rcx
                mov rdi, r9
                call x64_hpet_read_ticks
                pop rcx
                cmp rax, rcx
                jb .x64_cal_wait
                mov rsi, rax                            // hpet_end
                lfence
                rdtsc
                shl rdx, 32
                or rax, rdx
                sub rax, rbx                            // dtsc
                test rax, rax
                jz .x64_cal_no
                mov rcx, rax                            // rcx = dtsc

                // Exact dns = ((hpet_end - hpet_start) * hpet_mult_s24) >> 24
                sub rsi, rbp                            // dhpet
                mov rax, rsi
                lea r10, [rel hpet_mult_s24]
                mov r10, qword [r10]
                mul r10
                shrd rax, rdx, 24                       // rax = dns
                test rax, rax
                jz .x64_cal_no
                mov rsi, rax

                // mult = (dns << 24) / dtsc, shift = 24 (#DE overflow guarded!)
                mov rdx, rsi
                shl rax, 24
                shr rdx, 40
                cmp rdx, rcx
                jae .x64_cal_no
                div rcx
                test rax, rax
                jz .x64_cal_no
                mov rbx, rax                            // save clock_mult in rbx

                // Record exact monotonic snapshot at end of calibration
                mov rdi, r9
                call x64_hpet_read_ticks
                lea r10, [rel hpet_mult_s24]
                mov r10, qword [r10]
                xor edx, edx
                mul r10
                shrd rax, rdx, 24
                mov r11, rax                            // mono_base_ns
                lfence
                rdtsc
                shl rdx, 32
                or rax, rdx
                mov qword [r8 + 0], rax                 // tsc_base
                mov qword [r8 + 8], r11                 // mono_base_ns
                mov qword [r8 + 16], rbx                // clock_mult
                mov qword [r8 + 24], 24                 // clock_shift
                pop rbp
                pop rbx
                mov eax, 1                              // SYSPAGE_CLOCK_USERSPACE_SAFE
                ret
            .x64_cal_no:
                pop rbp
                pop rbx
                xor eax, eax
                ret
            elseif_arch aarch64
                // Enable EL0 virtual counter access (CNTKCTL_EL1.EL0VCTEN = bit 1)
                mrs x9, cntkctl_el1
                orr x9, x9, 2
                msr cntkctl_el1, x9
                isb
                mrs x1, cntfrq_el0
                cbz x1, .a64_cal_no
                // mult = (1_000_000_000 << 24) / cntfrq_el0, shift = 24
                movz x2, 0xca00
                movk x2, 0x3b9a, lsl 16                 // 1_000_000_000
                lsl x2, x2, 24
                udiv x3, x2, x1                         // clock_mult
                isb
                mrs x4, cntvct_el0                      // cnt_base
                // mono_base_ns = (cnt_base / freq) * 1e9 + ((cnt_base % freq) * 1e9) / freq
                udiv x5, x4, x1
                msub x9, x5, x1, x4
                movz x10, 0xca00
                movk x10, 0x3b9a, lsl 16
                mul x5, x5, x10
                mul x9, x9, x10
                udiv x9, x9, x1
                add x5, x5, x9
                str x4, [x0, 0]                         // cnt_base
                str x5, [x0, 8]                         // mono_base_ns
                str x3, [x0, 16]                        // clock_mult
                mov x9, 24
                str x9, [x0, 24]                        // clock_shift
                mov x0, 1                               // SYSPAGE_CLOCK_USERSPACE_SAFE
                ret
            .a64_cal_no:
                mov x0, 0
                ret
            end
        end

    // timer_wait_irq() — put CPU in low-power halt until next interrupt fires
    align 4
    contract timer_wait_irq
        inputs    none
        outputs   none
        clobbers  flags
        stack_max 0
        stack_net 0
    end
    timer_wait_irq:
        do
            if_arch x86
                hlt
            elseif_arch aarch64
                wfi
            end
            ret
        end

    // timer_disarm() — completely disarm & mask local one-shot timer (true 0% idle CPU!)
    align 4
    contract timer_disarm
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.ret0, abi.t0, flags
        stack_max 16
        stack_net 0
    end
    timer_disarm:
        do
            if_arch x86
                lea r10, [rel timer_x2apic_en]
                cmp dword [r10], 0
                jne .disarm_x2
                lea r10, [rel timer_ctrl_va]
                mov r10, qword [r10]
                test r10, r10
                jz .disarm_done
                mov dword [r10 + 0x380], 0              // LAPIC TIMER_ICR = 0
                mov dword [r10 + 0x320], (0x10000 | tt.VEC_TIMER_X64)
                ret
            .disarm_x2:
                push rcx
                push rdx
                xor eax, eax
                xor edx, edx
                mov ecx, 0x838                          // x2APIC TIMER_ICR = 0
                wrmsr
                mov eax, (0x10000 | tt.VEC_TIMER_X64)
                mov ecx, 0x832                          // x2APIC LVT_TIMER masked
                wrmsr
                pop rdx
                pop rcx
            .disarm_done:
            elseif_arch aarch64
                mov x9, 2                               // ENABLE=0, IMASK=1
                msr cntv_ctl_el0, x9
                isb
            end
            ret
        end

    // timer_wait_irq_from_masked() — atomically sleep from IRQ-masked state with zero lost-wakeup window
    align 4
    contract timer_wait_irq_from_masked
        inputs    none
        outputs   none
        clobbers  flags
        stack_max 0
        stack_net 0
    end
    timer_wait_irq_from_masked:
        do
            if_arch x86
                sti
                hlt
            elseif_arch aarch64
                dsb sy
                wfi
                msr daifclr, 2
                isb
            end
            ret
        end

    // timer_eoi() — acknowledge local interrupt controller EOI (x2APIC MSR 0x80B or xAPIC MMIO +0xB0)
    align 4
    contract timer_eoi
        inputs    none
        outputs   none
        clobbers  abi.t0, flags
        stack_max 32
        stack_net 0
    end
    timer_eoi:
        do
            if_arch x86
                lea r10, [rel timer_x2apic_en]
                cmp dword [r10], 0
                jne .eoi_x2
                lea r10, [rel timer_ctrl_va]
                mov r10, qword [r10]
                test r10, r10
                jz .eoi_done
                mov dword [r10 + 0xb0], 0
                ret
            .eoi_x2:
                push rax
                push rcx
                push rdx
                xor eax, eax
                xor edx, edx
                mov ecx, 0x80b                          // x2APIC EOI MSR
                wrmsr
                pop rdx
                pop rcx
                pop rax
            .eoi_done:
            elseif_arch aarch64
            end
            ret
        end

    // timer_read_hw_id() -> ret0=live hardware CPU ID (LAPIC/x2APIC ID on x86_64, MPIDR_EL1 & 0xff00ffffff on aarch64)
    align 4
    contract timer_read_hw_id
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.ret0, abi.t0, flags
        stack_max 16
        stack_net 0
    end
    timer_read_hw_id:
        do
            if_arch x86
                lea r10, [rel timer_x2apic_en]
                cmp dword [r10], 0
                jne .id_x2apic
                lea rdi, [rel timer_ctrl_va]
                mov rdi, qword [rdi]
                mov eax, dword [rdi + 0x20]             // xAPIC LAPIC ID register
                shr eax, 24
                ret
            .id_x2apic:
                push rcx
                push rdx
                mov ecx, 0x802                          // x2APIC full 32-bit APIC ID MSR
                rdmsr
                pop rdx
                pop rcx
                mov eax, eax
            elseif_arch aarch64
                mrs x0, mpidr_el1
                movz x9, 0xffff
                movk x9, 0x00ff, lsl 16
                movk x9, 0x00ff, lsl 32
                and x0, x0, x9
            end
            ret
        end

    // timer_init_ap(arg0=gicr_va [arm64 only]) — enable AP local interrupt controller (LAPIC/x2APIC / GICR + ICC)
    align 4
    contract timer_init_ap
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.t0, abi.t1, flags
        stack_max 32
        stack_net 0
    end
    timer_init_ap:
        do
            if_arch x86
                lea rsi, [rel timer_x2apic_en]
                cmp dword [rsi], 0
                jne .ap_x2apic
                lea rsi, [rel timer_ctrl_va]
                mov rsi, qword [rsi]
                mov dword [rsi + 0x80], 0               // TPR = 0
                mov dword [rsi + 0xf0], 0x1ff           // SVR = APIC enable | spurious 0xff
                mov dword [rsi + 0x350], 0x10000        // LVT LINT0 masked
                mov dword [rsi + 0x360], 0x10000        // LVT LINT1 masked
                mov dword [rsi + 0x370], 0x10000        // LVT Error masked
                mov dword [rsi + 0x3e0], 0x3            // DIV = 16
                mov dword [rsi + 0x320], tt.VEC_TIMER_X64
                mov dword [rsi + 0x380], 0              // stopped until armed
                ret
            .ap_x2apic:
                push rax
                push rcx
                push rdx
                xor edx, edx
                xor eax, eax
                mov ecx, 0x808                          // TPR = 0
                wrmsr
                mov eax, 0x1ff
                mov ecx, 0x80f                          // SVR = APIC enable | spurious 0xff
                wrmsr
                mov eax, 0x10000
                mov ecx, 0x835                          // LVT LINT0 masked
                wrmsr
                mov ecx, 0x836                          // LVT LINT1 masked
                wrmsr
                mov ecx, 0x837                          // LVT Error masked
                wrmsr
                mov eax, 0x3
                mov ecx, 0x83e                          // DCR = DIV 16
                wrmsr
                mov eax, tt.VEC_TIMER_X64
                mov ecx, 0x832                          // LVT Timer
                wrmsr
                xor eax, eax
                mov ecx, 0x838                          // ICR = 0
                wrmsr
                pop rdx
                pop rcx
                pop rax
                ret
            elseif_arch aarch64
                b a64_init_gicr_cpu
            end
        end

    // a64_find_gicr_for_mpidr(arg0=gicr_base_va, arg1=gicr_size, arg2=mpidr) -> ret0=frame_va (0 if not found)
    // Walks GICR_TYPER (+0x08) matching Aff3.Aff2.Aff1.Aff0, honoring VLPIS (bit 1 -> 256 KiB stride) & Last (bit 4).
    align 4
    contract a64_find_gicr_for_mpidr
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    a64_find_gicr_for_mpidr:
        do
            if_arch x86
                xor eax, eax
                ret
            elseif_arch aarch64
                cbz x0, .gicr_nf
                cbz x1, .gicr_nf
                // Pack MPIDR (Aff3[39:32], Aff2[23:16], Aff1[15:8], Aff0[7:0]) -> GICR_TYPER[63:32]
                movz x9, 0xffff
                movk x9, 0x00ff, lsl 16                 // 0x00ffffff
                and x10, x2, x9
                lsr x9, x2, 8
                and x9, x9, 0xff000000
                orr x2, x10, x9                         // x2 = target 32-bit affinity
                add x1, x0, x1                          // x1 = end_va
            .gicr_walk:
                add x9, x0, 0x20000                     // require at least 128 KiB remaining
                cmp x9, x1
                b.hi .gicr_nf
                ldr x9, [x0, 8]                         // GICR_TYPER
                dmb oshld
                mov x10, 0x20000                        // default 128 KiB (GICv3)
                tst x9, 2                               // VLPIS (bit 1): 256 KiB frame (GICv4)
                b.eq .gicr_s_ok
                mov x10, 0x40000
            .gicr_s_ok:
                add x10, x0, x10                        // next_va = cur + stride
                cmp x10, x1
                b.hi .gicr_nf
                lsr x9, x9, 32                          // GICR_TYPER.Affinity_Value
                cmp x9, x2
                b.eq .gicr_found
                ldr x9, [x0, 8]
                tst x9, 16                              // Last (bit 4)
                b.ne .gicr_nf
                mov x0, x10
                b .gicr_walk
            .gicr_found:
                ret
            .gicr_nf:
                mov x0, 0
                ret
            end
        end

if_arch aarch64
    // a64_init_gicr_cpu(x0=gicr_va) — wake GICR, enable SGIs 0..3 + PPI 27, set priorities & init GICv3 ICC
    align 4
    contract a64_init_gicr_cpu
        inputs    x0
        outputs   none
        clobbers  x9, x10, flags
        stack_max 0
        stack_net 0
    end
    a64_init_gicr_cpu:
        cbz x0, .a64_gicr_done
        ldr w9, [x0, 0x14]
        bic w9, w9, 2
        str w9, [x0, 0x14]
        dmb oshst
        movz w10, (HW_SPIN_TIMEOUT & 0xffff)
        movk w10, (HW_SPIN_TIMEOUT >> 16), lsl 16
    .wake_gicr:
        ldr w9, [x0, 0x14]
        dmb oshld
        tst w9, 4
        b.eq .gicr_awake
        subs w10, w10, 1
        b.ne .wake_gicr
    .gicr_awake:
        add x10, x0, 0x10000                            // SGI_base frame
        // Clear GICR_IGRPMODR0 (+0xD00) so SGIs/PPIs are Non-Secure Group 1
        str wzr, [x10, 0xd00]
        ldr w9, [x10, 0x80]
        orr w9, w9, 0x0f                                // SGIs 0..3
        orr w9, w9, (1 << tt.PPI_VTIMER_A64)
        str w9, [x10, 0x80]                             // GICR_IGROUPR0
        mov w9, 0x0f
        orr w9, w9, (1 << tt.PPI_VTIMER_A64)
        str w9, [x10, 0x100]                            // GICR_ISENABLER0
        mov w9, 0x80808080
        str w9, [x10, 0x400]                            // GICR_IPRIORITYR0 (SGIs 0..3)
        str w9, [x10, 0x418]                            // GICR_IPRIORITYR6 (PPIs 24..27 -> PPI 27 = 0x80!)
        dmb oshst
        // Program GICv3 ICC_*_EL1 whenever GICv3 is active (GICD + GICR mapped).
        // Do NOT gate on ID_AA64PFR0_EL1.GIC: Apple M1-M4 HVF reports GIC == 0 even with GICv3.
        adrp x9, timer_ctrl_va
        add x9, x9, (timer_ctrl_va & 0xfff)
        ldr x9, [x9]
        cbz x9, .a64_mask_cntv
        mov x9, 1
        msr icc_sre_el1, x9
        isb
        mov x9, 0xff
        msr icc_pmr_el1, x9
        msr icc_bpr1_el1, xzr
        mov x9, 1
        msr icc_igrpen1_el1, x9
        isb
    .a64_mask_cntv:
        mov x9, 2                                       // ENABLE=0, IMASK=1 (matches timer_disarm)
        msr cntv_ctl_el0, x9
        isb
    .a64_gicr_done:
        ret
end

    // timer_busy_wait_us(arg0=microseconds) — precise monotonic busy wait (HPET / CNTVCT_EL0)
    align 4
    contract timer_busy_wait_us
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 48
        stack_net 0
    end
    timer_busy_wait_us:
        do
            let us @ abi.arg0, target @ abi.s0, r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, abi.s0, align 16
                t0 = 1000
                target = us
                target *= t0
                invoke timer_now_ns
                target += r0
            .wait_us:
                invoke timer_now_ns
                if r0 <u target then
                    goto .wait_us
                end
            end
            ret
        end

if_arch x86
    // x64_lapic_send_icr(edi=dest_lapic_id, esi=icr_lo, r10d=write_dest) — x2APIC MSR 0x830 or bounded xAPIC MMIO
    align 4
    contract x64_lapic_send_icr
        inputs    rdi, rsi, r10
        outputs   none
        clobbers  rsi, rdx, r10, flags
        stack_max 16
        stack_net 0
    end
    x64_lapic_send_icr:
        lea rdx, [rel timer_x2apic_en]
        cmp dword [rdx], 0
        jne .icr_x2apic
        lea rdx, [rel timer_ctrl_va]
        mov rdx, qword [rdx]
        push rcx
        mov ecx, HW_SPIN_TIMEOUT
    .wait1:
        test dword [rdx + 0x300], (1 << 12)
        jz .icr_idle1
        pause
        dec ecx
        jnz .wait1
    .icr_idle1:
        test r10d, r10d
        jz .no_dest
        mov r10d, edi
        shl r10d, 24
        mov dword [rdx + 0x310], r10d
    .no_dest:
        mov dword [rdx + 0x300], esi
        mov ecx, HW_SPIN_TIMEOUT
    .wait2:
        test dword [rdx + 0x300], (1 << 12)
        jz .icr_done
        pause
        dec ecx
        jnz .wait2
    .icr_done:
        pop rcx
        ret
    .icr_x2apic:
        push rax
        push rcx
        mfence
        lfence                                          // serializing fence before x2APIC ICR WRMSR
        mov eax, esi                                    // icr_lo
        xor edx, edx
        test r10d, r10d
        jz .x2_write
        mov edx, edi                                    // full 32-bit x2APIC destination ID
    .x2_write:
        mov ecx, 0x830                                  // IA32_X2APIC_ICR
        wrmsr
        pop rcx
        pop rax
        ret
end

    // timer_send_init(arg0=target_lapic_id) — x86_64 LAPIC INIT IPI (no-op on aarch64)
    align 4
    contract timer_send_init
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg1, abi.arg2, abi.t0, flags
        stack_max 16
        stack_net 0
    end
    timer_send_init:
        do
            if_arch x86
                mov esi, 0x00004500                     // INIT, Assert, Edge
                mov r10d, 1
                jmp x64_lapic_send_icr
            elseif_arch aarch64
                ret
            end
        end

    // timer_send_sipi(arg0=target_lapic_id, arg1=vector_page) — x86_64 LAPIC Startup IPI (no-op on aarch64)
    align 4
    contract timer_send_sipi
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg1, abi.arg2, abi.t0, flags
        stack_max 16
        stack_net 0
    end
    timer_send_sipi:
        do
            if_arch x86
                and esi, 0xff
                or esi, 0x00004600                      // SIPI, Assert, Edge
                mov r10d, 1
                jmp x64_lapic_send_icr
            elseif_arch aarch64
                ret
            end
        end

    // timer_send_ipi_all_others(arg0=vec_or_sgi) — broadcast IPI to all online CPUs except self
    align 4
    contract timer_send_ipi_all_others
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg1, abi.arg2, abi.t0, flags
        stack_max 16
        stack_net 0
    end
    timer_send_ipi_all_others:
        do
            if_arch x86
                mov esi, edi
                and esi, 0xff
                or esi, 0x000c4000                      // All Excluding Self | Assert | Fixed
                xor r10d, r10d
                jmp x64_lapic_send_icr
            elseif_arch aarch64
                // ICC_SGI1R_EL1: IRM=1 (bit 40 = all except self), INTID in [27:24]
                and x9, x0, 0xf
                lsl x9, x9, 24
                orr x9, x9, (1 << 40)
                dsb ishst
                msr icc_sgi1r_el1, x9
                isb
                ret
            end
        end
end
