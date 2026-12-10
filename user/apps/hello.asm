// user/apps/hello.asm — Standalone Disk-Backed GeodeFS GEX1 Demo App (100% PIC, Dual-Arch)
// NOT bundled in initrd! Executed directly from GeodeFS disk via `run /System/Commands/hello.exe`.
// Confined identically to builtin pane apps: ONLY Slots 0..2, Slot 4 (H_PANE_CONSOLE), Slot 5 (H_PANE_CTL)
// inside a bounded 4 MiB child Job. Prints greeting + handle confinement self-audit and exits cleanly.

import "l0/types.asm" as typ
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "user/lib/system_calls.asm" as usys
import "user/lib/helpers.asm" as uuser
import "user/lib/console.asm" as ucon

if_arch x86
    bits 64
end

export _start

region rodata, alloc, align=8
    if_arch x86
        msg_banner: byte "[hello.exe] Hello from /System/Commands/hello.exe! (arch=x86_64, read-only code, 4 MiB limit)\n", 0
    elseif_arch aarch64
        msg_banner: byte "[hello.exe] Hello from /System/Commands/hello.exe! (arch=aarch64, read-only code, 4 MiB limit)\n", 0
    end
    msg_audit:      byte "[hello.exe] confinement s3=? s4=? s5=? s6=? s7=?\n", 0
end

region bss, write, nobits, align=16
    audit_buf:      reserve u8[64]
end

region text, exec, align=16

    // inspect_slot_char(arg0=slot_idx) -> ret0 = ASCII tag ('-', 'S', 'C', 'D', 'F', '?')
    align 4
    inspect_slot_char:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, align 16
                a1 := a0
                movi @t0, 1 << 16
                a1 |= t0                        // gen=1 | slot_idx
                a0 = sc.SYS_HANDLE_INSPECT
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = '-'
                else
                    // r0 low 16 bits = obj_kind
                    r0 &= 0xffff
                    if r0 == typ.OBJ_BYTE_STREAM then
                        r0 = 'S'
                    elseif r0 == typ.OBJ_CHANNEL_END then
                        r0 = 'C'
                    elseif r0 == typ.OBJ_DIR then
                        r0 = 'D'
                    elseif r0 == typ.OBJ_FILE then
                        r0 = 'F'
                    else
                        r0 = '?'
                    end
                end
            end
            ret
        end

    align 4
    _start:
        do
            let i @ abi.s0, n @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            // 1. Write banner
            addr @a0, msg_banner
            invoke ucon.con_write_cstr

            // 2. Copy audit template & fill slots 3..7 ('?' at offsets 27, 32, 37, 42, 47)
            addr @t0, msg_audit
            addr @t1, audit_buf
            n = 0
            while n <u 63 do
                a0 = mem8[t0 + n]
                mem8[t1 + n] = a0
                if a0 == 0 then
                    break
                end
                n += 1
            end

            i = 0
            while i <u 5 do
                a0 = i
                a0 += 3
                invoke inspect_slot_char
                // Offset = 27 + i * 5
                t0 = i
                t1 = 5
                t0 *= t1
                t0 += 27
                addr @t1, audit_buf
                mem8[t1 + t0] = r0
                i += 1
            end

            addr @a0, audit_buf
            a1 := n
            invoke ucon.con_write_all

            // 3. Exit cleanly (status 0) so shell drains output & reclaims child Job!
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
