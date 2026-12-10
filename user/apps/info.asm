// user/apps/info.asm — Standalone Disk-Backed System Info App (100% PIC, Dual-Arch)
// NOT bundled in initrd! Executed from disk via `run /System/Commands/info.exe`.
// Confined strictly to Slot 4 (pane console) and Slot 5 (pane control) inside a 4 MiB Job.

import "l0/syscalls.asm" as sc
import "user/lib/system_calls.asm" as usys
import "user/lib/helpers.asm" as uuser
import "user/lib/console.asm" as ucon

if_arch x86
    bits 64
end

export _start

region rodata, alloc, align=8
    if_arch x86
        msg_hdr:  byte "Ruby 0.1.0\nArchitecture: x86_64\nUptime: ", 0
    elseif_arch aarch64
        msg_hdr:  byte "Ruby 0.1.0\nArchitecture: aarch64\nUptime: ", 0
    end
    msg_tail:     byte " ms\nIsolation: 4 MiB memory limit (no disk or device access)\n", 0
end

region bss, write, nobits, align=16
    num_buf:      reserve u8[32]
end

region text, exec, align=16

    align 4
    _start:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1
            let r0 @ abi.ret0

            // 1. Print header
            addr @a0, msg_hdr
            invoke ucon.con_write_cstr

            // 2. Read monotonic clock & format milliseconds
            a0 = sc.SYS_CLOCK_MONOTONIC
            invoke usys.u_syscall5
            a0 := r0
            movi @a1, 1000000
            invoke uuser.g_udiv_u64
            a0 := r0
            addr @a1, num_buf
            invoke ucon.u64_to_dec
            a1 := r0
            addr @a0, num_buf
            invoke ucon.con_write_all

            // 3. Print tail & exit cleanly
            addr @a0, msg_tail
            invoke ucon.con_write_cstr

            a0 = sc.SYS_PROC_EXIT
            a1 = 0
            invoke usys.u_syscall5
        .spin:
            a0 = sc.SYS_THREAD_YIELD
            invoke usys.u_syscall5
            goto .spin
        end

    emit ucon.text
    emit uuser.text
end
