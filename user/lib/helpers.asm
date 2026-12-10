// user/lib/helpers.asm — Frozen Dual-Arch Userspace Runtime Spine for Hydro & Kyogre (.asm)
// Provides Hydro-callable (`extern "asm"`) Ruby syscalls, Lua 5.5 safe floor div/mod,
// scalar IEEE-754 f64 arithmetic (SSE2 x86_64 / FP aarch64), and memory primitives.
// Zero-byte-on-import (`region text, exec, align=16 ... end`; emit from binary spine).

import "l0/types.asm" as typ
import "l0/syspage.asm" as spg
import "l0/syscalls.asm" as sc
import "user/lib/system_calls.asm" as usys

if_arch x86
    bits 64
end

region text, exec, align=16
    // g_sys5(a0=sys_num, a1=arg0, a2=arg1, a3=arg2, a4=arg3, a5=arg4) -> (ret0=val, ret1=err)
    // Also supports 0..5 syscall args cleanly from Hydro via out-pointer wrapper g_sys_call!
    align 4
    g_sys_call:
        // Hydro-friendly: (a0=sys_num, a1=arg0, a2=arg1, a3=arg2, a4=arg3, a5=err_out_ptr) -> ret0=val
        do
            let err_p @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1
            frame save abi.lr, abi.s0, align 16
                err_p = a5
                a5 = 0
                invoke usys.u_syscall5
                if err_p ~= 0 then
                    mem64[err_p] = r1
                end
            end
            ret
        end

    // g_sys_call5(a0=sys_num, a1=args_u64x5_ptr, a2=err_out_ptr) -> ret0=val
    // Passes all 5 Ruby syscall args from a u64[5] array!
    align 4
    g_sys_call5:
        do
            let err_p @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, align 16
                err_p = a2
                t0 := a1
                a1 = mem64[t0 + 0]
                a2 = mem64[t0 + 8]
                a3 = mem64[t0 + 16]
                a4 = mem64[t0 + 24]
                a5 = mem64[t0 + 32]
                invoke usys.u_syscall5
                if err_p ~= 0 then
                    mem64[err_p] = r1
                end
            end
            ret
        end

    // g_vm_map(a0=space_h, a1=hint, a2=vmo_h, a3=off, a4=len, a5=prot_flags) -> ret0=va (0 on err)
    align 4
    g_vm_map:
        do
            let r0 @ abi.ret0, r1 @ abi.ret1
            frame save abi.lr, align 16
                invoke usys.u_sys_vm_map
                if r1 ~= 0 then
                    r0 = 0
                end
            end
            ret
        end

    // g_clock_mono() -> ret0=monotonic_ns
    align 4
    g_clock_mono:
        do
            frame save abi.lr, align 16
                invoke usys.u_clock_monotonic
            end
            ret
        end

    // ---- Integer Division / Modulo & Lua 5.5 Floor Division / Modulo ----
    // g_idiv_i64(a0=a, a1=b) -> ret0=trunc(a/b) (returns 0 if b==0; wraps INT64_MIN/-1 -> INT64_MIN)
    align 4
    g_idiv_i64:
        if_arch x86
            test rsi, rsi
            jz .div_zero_x64
            mov rax, rdi
            mov rcx, 0x8000000000000000
            cmp rax, rcx
            jne .div_do_x64
            cmp rsi, -1
            je .div_min_x64
        .div_do_x64:
            cqo
            idiv rsi
            ret
        .div_min_x64:
            ret
        .div_zero_x64:
            xor eax, eax
            ret
        elseif_arch aarch64
            cbz x1, .div_zero_a64
            sdiv x0, x0, x1
            ret
        .div_zero_a64:
            mov x0, #0
            ret
        end

    // g_imod_i64(a0=a, a1=b) -> ret0=trunc_rem(a%b) (0 if b==0 or INT64_MIN/-1)
    align 4
    g_imod_i64:
        if_arch x86
            test rsi, rsi
            jz .mod_zero_x64
            mov rax, rdi
            mov rcx, 0x8000000000000000
            cmp rax, rcx
            jne .mod_do_x64
            cmp rsi, -1
            je .mod_zero_x64
        .mod_do_x64:
            cqo
            idiv rsi
            mov rax, rdx
            ret
        .mod_zero_x64:
            xor eax, eax
            ret
        elseif_arch aarch64
            cbz x1, .mod_zero_a64
            sdiv x2, x0, x1
            msub x0, x2, x1, x0
            ret
        .mod_zero_a64:
            mov x0, #0
            ret
        end

    // g_udiv_u64(a0=a, a1=b) -> ret0=a/b (unsigned; 0 if b==0)
    align 4
    g_udiv_u64:
        if_arch x86
            test rsi, rsi
            jz .udiv_zero_x64
            mov rax, rdi
            xor edx, edx
            div rsi
            ret
        .udiv_zero_x64:
            xor eax, eax
            ret
        elseif_arch aarch64
            cbz x1, .udiv_zero_a64
            udiv x0, x0, x1
            ret
        .udiv_zero_a64:
            mov x0, #0
            ret
        end

    // g_umod_u64(a0=a, a1=b) -> ret0=a%b (unsigned; 0 if b==0)
    align 4
    g_umod_u64:
        if_arch x86
            test rsi, rsi
            jz .umod_zero_x64
            mov rax, rdi
            xor edx, edx
            div rsi
            mov rax, rdx
            ret
        .umod_zero_x64:
            xor eax, eax
            ret
        elseif_arch aarch64
            cbz x1, .umod_zero_a64
            udiv x2, x0, x1
            msub x0, x2, x1, x0
            ret
        .umod_zero_a64:
            mov x0, #0
            ret
        end

    // g_floor_div_i64(a0=a, a1=b) -> ret0=floor(a/b) (Lua 5.5 `//`, caller checks b!=0)
    align 4
    g_floor_div_i64:
        if_arch x86
            test rsi, rsi
            jz .fdiv_zero_x64
            mov rax, rdi
            mov rcx, 0x8000000000000000
            cmp rax, rcx
            jne .fdiv_do_x64
            cmp rsi, -1
            je .fdiv_done_x64
        .fdiv_do_x64:
            cqo
            idiv rsi
            test rdx, rdx
            jz .fdiv_done_x64
            mov rcx, rdx
            xor rcx, rsi
            jns .fdiv_done_x64
            dec rax
        .fdiv_done_x64:
            ret
        .fdiv_zero_x64:
            xor eax, eax
            ret
        elseif_arch aarch64
            cbz x1, .fdiv_zero_a64
            sdiv x2, x0, x1
            msub x3, x2, x1, x0
            cbz x3, .fdiv_done_a64
            eor x4, x3, x1
            tbnz x4, #63, .fdiv_adj_a64
            mov x0, x2
            ret
        .fdiv_adj_a64:
            sub x0, x2, #1
            ret
        .fdiv_done_a64:
            mov x0, x2
            ret
        .fdiv_zero_a64:
            mov x0, #0
            ret
        end

    // g_floor_mod_i64(a0=a, a1=b) -> ret0=a - floor(a/b)*b (Lua 5.5 `%`, caller checks b!=0)
    align 4
    g_floor_mod_i64:
        if_arch x86
            test rsi, rsi
            jz .fmod_zero_x64
            mov rax, rdi
            mov rcx, 0x8000000000000000
            cmp rax, rcx
            jne .fmod_do_x64
            cmp rsi, -1
            je .fmod_zero_x64
        .fmod_do_x64:
            cqo
            idiv rsi
            mov rax, rdx
            test rax, rax
            jz .fmod_done_x64
            mov rcx, rax
            xor rcx, rsi
            jns .fmod_done_x64
            add rax, rsi
        .fmod_done_x64:
            ret
        .fmod_zero_x64:
            xor eax, eax
            ret
        elseif_arch aarch64
            cbz x1, .fmod_zero_a64
            sdiv x2, x0, x1
            msub x3, x2, x1, x0
            cbz x3, .fmod_done_a64
            eor x4, x3, x1
            tbnz x4, #63, .fmod_adj_a64
            mov x0, x3
            ret
        .fmod_adj_a64:
            add x0, x3, x1
            ret
        .fmod_done_a64:
            mov x0, x3
            ret
        .fmod_zero_a64:
            mov x0, #0
            ret
        end

    // ---- Scalar IEEE-754 f64 Bit-Passed Helpers (u64 bit patterns -> u64 bit pattern!) ----
    align 4
    g_f64_add:
        if_arch x86
            movq xmm0, rdi
            movq xmm1, rsi
            addsd xmm0, xmm1
            movq rax, xmm0
            ret
        elseif_arch aarch64
            fmov d0, x0
            fmov d1, x1
            fadd d0, d0, d1
            fmov x0, d0
            ret
        end

    align 4
    g_f64_sub:
        if_arch x86
            movq xmm0, rdi
            movq xmm1, rsi
            subsd xmm0, xmm1
            movq rax, xmm0
            ret
        elseif_arch aarch64
            fmov d0, x0
            fmov d1, x1
            fsub d0, d0, d1
            fmov x0, d0
            ret
        end

    align 4
    g_f64_mul:
        if_arch x86
            movq xmm0, rdi
            movq xmm1, rsi
            mulsd xmm0, xmm1
            movq rax, xmm0
            ret
        elseif_arch aarch64
            fmov d0, x0
            fmov d1, x1
            fmul d0, d0, d1
            fmov x0, d0
            ret
        end

    align 4
    g_f64_div:
        if_arch x86
            movq xmm0, rdi
            movq xmm1, rsi
            divsd xmm0, xmm1
            movq rax, xmm0
            ret
        elseif_arch aarch64
            fmov d0, x0
            fmov d1, x1
            fdiv d0, d0, d1
            fmov x0, d0
            ret
        end

    align 4
    g_i64_to_f64:
        if_arch x86
            cvtsi2sd xmm0, rdi
            movq rax, xmm0
            ret
        elseif_arch aarch64
            scvtf d0, x0
            fmov x0, d0
            ret
        end

    align 4
    g_f64_to_i64:
        if_arch x86
            movq xmm0, rdi
            cvttsd2si rax, xmm0
            ret
        elseif_arch aarch64
            fmov d0, x0
            fcvtzs x0, d0
            ret
        end

    // g_f64_cmp(a0=bits_a, a1=bits_b) -> ret0: -1 (a<b), 0 (a==b), 1 (a>b), 2 (NaN/unordered)
    align 4
    g_f64_cmp:
        if_arch x86
            movq xmm0, rdi
            movq xmm1, rsi
            ucomisd xmm0, xmm1
            jp .fcmp_nan_x64
            jb .fcmp_lt_x64
            ja .fcmp_gt_x64
            xor eax, eax
            ret
        .fcmp_lt_x64:
            mov rax, -1
            ret
        .fcmp_gt_x64:
            mov eax, 1
            ret
        .fcmp_nan_x64:
            mov eax, 2
            ret
        elseif_arch aarch64
            fmov d0, x0
            fmov d1, x1
            fcmp d0, d1
            b.vs .fcmp_nan_a64
            b.lt .fcmp_lt_a64
            b.gt .fcmp_gt_a64
            mov x0, #0
            ret
        .fcmp_lt_a64:
            mov x0, #-1
            ret
        .fcmp_gt_a64:
            mov x0, #1
            ret
        .fcmp_nan_a64:
            mov x0, #2
            ret
        end

    // ---- Memory Utilities ----
    align 4
    g_memcpy:
        do
            let dst @ abi.arg0, src @ abi.arg1, n @ abi.arg2, r0 @ abi.ret0, i @ abi.t0, b @ abi.t1
            i = 0
            while i <u n do
                b = mem8[src + i]
                mem8[dst + i] = b
                i += 1
            end
            r0 := dst
            ret
        end

    align 4
    g_memset:
        do
            let dst @ abi.arg0, val @ abi.arg1, n @ abi.arg2, r0 @ abi.ret0, i @ abi.t0
            i = 0
            while i <u n do
                mem8[dst + i] = val
                i += 1
            end
            r0 := dst
            ret
        end

    align 4
    g_memcmp:
        do
            let a @ abi.arg0, b @ abi.arg1, n @ abi.arg2, r0 @ abi.ret0, i @ abi.t0, x @ abi.t1, y @ abi.arg3
            i = 0
            while i <u n do
                x = mem8[a + i]
                y = mem8[b + i]
                if x ~= y then
                    if x <u y then
                        r0 = -1
                    else
                        r0 = 1
                    end
                    ret
                end
                i += 1
            end
            r0 = 0
            ret
        end

    emit usys.text
end
