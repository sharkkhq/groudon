// user/lib/system_calls.asm — Dual-Arch Userspace Syscall Stubs & RubySysPage SeqLock Reader
// Spec: docs/spec/05-syscall-abi-ports-and-ipc.md §1–§4 (zero-byte-on-import, 100% PIC)

import "l0/types.asm" as typ
import "l0/syscalls.asm" as sc
import "l0/syspage.asm" as spg
import "l0/errors.asm" as err

if_arch x86
    bits 64
end

contract u_syscall5
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 0
    stack_net 0
end

contract u_sys_vm_map
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 0
    stack_net 0
end

contract u_clock_realtime
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 0
    stack_net 0
end

if_arch x86
    contract u_clock_monotonic
        outputs   abi.ret0, abi.ret1
        clobbers  rax, rcx, rdx, rsi, rdi, r8, r9, r10, r11, flags
        stack_max 16
        stack_net 0
    end
elseif_arch aarch64
    contract u_clock_monotonic
        outputs   abi.ret0, abi.ret1
        clobbers  x0, x1, x2, x3, x4, x5, x6, x7, x8, x9, x10, x11, x12, flags
        stack_max 0
        stack_net 0
    end
end

region text, align=16
    // u_syscall5(arg0=sys_num, arg1=a0, arg2=a1, arg3=a2, arg4=a3, arg5=a4) -> (ret0=val, ret1=err)
    // Note: for 6-arg SYS_VM_MAP, see u_sys_vm_map below.
    align 4
    u_syscall5:
if_arch x86
        mov rax, rdi                            // sys_num
        mov rdi, rsi                            // a0
        mov rsi, rdx                            // a1
        mov rdx, rcx                            // a2
        mov r10, r8                             // a3 (wire ABI: r10!)
        mov r8, r9                              // a4
        xor r9d, r9d                            // a5 = 0
        syscall
        ret
elseif_arch aarch64
        mov x8, x0                              // sys_num (x8 is caller-saved in AAPCS64)
        mov x0, x1                              // a0
        mov x1, x2                              // a1
        mov x2, x3                              // a2
        mov x3, x4                              // a3
        mov x4, x5                              // a4
        mov x5, 0                               // a5 = 0
        svc 0
        ret
end

    // u_sys_vm_map(arg0=space_h, arg1=hint, arg2=vmo_h, arg3=off, arg4=len, arg5=prot|(flags<<32)) -> (ret0=va, ret1=err)
    align 4
    u_sys_vm_map:
if_arch x86
        mov r10, rcx                            // a3 = off (wire ABI: r10!)
end
        sys_trap sc.SYS_VM_MAP
        ret

    // u_clock_realtime() -> (ret0=unix_ns_utc, ret1=err)
    // Returns Unix epoch nanoseconds UTC, or (0, err) if RTC is invalid/unavailable.
    align 4
    u_clock_realtime:
if_arch x86
        xor edx, edx
elseif_arch aarch64
        mov x0, 0
        mov x1, 0
end
        sys_trap sc.SYS_CLOCK_REALTIME
        ret

    // u_clock_monotonic() -> (ret0=ns, ret1=used_syspage_fastpath)
    // Reads RubySysPage SeqLock clock at SYSPAGE_VA (0x0000_7FFF_FFFF_0000); falls back to SYS_CLOCK_MONOTONIC.
    align 4
    u_clock_monotonic:
if_arch x86
        push rbx
        mov r9, typ.SYSPAGE_VA
        mov r10, spg.SYSPAGE_MAGIC
        cmp qword [r9 + spg.RubySysPage.magic], r10
        jne .x64_fallback
        test dword [r9 + spg.RubySysPage.clock_flags], spg.SYSPAGE_CLOCK_USERSPACE_SAFE
        jz .x64_fallback
    .x64_seq_retry:
        mov r8d, dword [r9 + spg.RubySysPage.clock_seq]
        test r8d, 1
        jnz .x64_seq_retry
        lfence
        mov rsi, qword [r9 + spg.RubySysPage.tsc_or_cnt_base]
        mov rdi, qword [r9 + spg.RubySysPage.mono_base_ns]
        mov ebx, dword [r9 + spg.RubySysPage.clock_mult]
        mov ecx, dword [r9 + spg.RubySysPage.clock_shift]
        rdtsc
        shl rdx, 32
        or rax, rdx
        lfence
        cmp r8d, dword [r9 + spg.RubySysPage.clock_seq]
        jne .x64_seq_retry
        // delta = max(0, tsc - tsc_base); ns = mono_base + ((delta * mult) >> shift)
        sub rax, rsi
        jnb .x64_pos
        xor eax, eax
    .x64_pos:
        mul rbx                                 // rdx:rax = delta * mult (128-bit!)
        shrd rax, rdx, cl
        add rax, rdi
        mov edx, 1
        pop rbx
        ret
    .x64_fallback:
        pop rbx
        sys_trap sc.SYS_CLOCK_MONOTONIC
        xor edx, edx
        ret
elseif_arch aarch64
        mov x9, 0x00007fffffffffff
        and x9, x9, -65536                      // SYSPAGE_VA = 0x00007fffffff0000
        ldr w10, [x9, spg.RubySysPage.clock_flags]
        tst w10, spg.SYSPAGE_CLOCK_USERSPACE_SAFE
        b.eq .a64_fallback
    .a64_seq_retry:
        add x10, x9, spg.RubySysPage.clock_seq
        ldar w11, [x10]
        tst w11, 1
        b.ne .a64_seq_retry
        ldp x2, x3, [x9, spg.RubySysPage.tsc_or_cnt_base]
        ldp w4, w5, [x9, spg.RubySysPage.clock_mult]
        isb
        mrs x0, cntvct_el0
        dmb ishld
        ldr w12, [x9, spg.RubySysPage.clock_seq]
        cmp w11, w12
        b.ne .a64_seq_retry
        subs x0, x0, x2
        csel x0, xzr, x0, lo
        mul x1, x0, x4
        umulh x6, x0, x4
        lsr x1, x1, x5
        mov x7, 64
        sub x7, x7, x5
        lsl x6, x6, x7
        orr x0, x1, x6
        add x0, x0, x3
        mov x1, 1
        ret
    .a64_fallback:
        sys_trap sc.SYS_CLOCK_MONOTONIC
        mov x1, 0
        ret
end
end
