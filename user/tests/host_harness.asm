// user/tests/host_harness.asm — Shared Host Test Harness (0 bytes emitted on import)
// Multi-OS & Dual-Arch (`sysv_x64`, `aapcs64`, `darwin_a64`), portable `do`, `--no-simd`, `contract`-proven.
//
// Plain-English API (`import "user/tests/host_harness.asm" as harness`):
//   harness.write_fd(fd, ptr, len) -> i64 (bytes written or -errno)
//   harness.write_stdout(ptr, len)
//   harness.print_cstr(cstr)
//   harness.print_u64(val)
//   harness.exit_process(code)                     [noreturn]
//   harness.read_entire_file(path, dst, cap) -> i64 (bytes read or -1)
//   harness.write_entire_file(path, src, len) -> i64 (0 ok or -1)
//   harness.report_pass(name_ptr, name_len)        prints "[PASS] <name>\n"
//   harness.report_fail(name_ptr, name_len)        prints "[FAIL] <name>\n"
//
// Caller emits `emit harness.text` and `emit harness.rodata`.

if_abi darwin_a64
    import "std/abi/darwin.asm" as dsys
    OS_STDOUT    = 1
    OS_AT_FDCWD  = dsys.AT_FDCWD
    OS_O_RDONLY  = dsys.O_RDONLY
    OS_O_WRCREAT = dsys.O_WRCREAT
    OS_EIO       = 5
    OS_EINTR     = dsys.EINTR
else
    import "std/abi/linux.asm" as sys
    OS_STDOUT    = sys.STDOUT
    OS_AT_FDCWD  = sys.AT_FDCWD
    OS_O_RDONLY  = sys.O_RDONLY
    OS_O_WRCREAT = sys.O_WRCREAT
    OS_EIO       = sys.EIO
    OS_EINTR     = sys.EINTR
end

// ============================================================================
// Machine-Checked Dual-Arch Routine Contracts
// ============================================================================

contract write_fd
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 64
    stack_net 0
end

contract write_stdout
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 64
    stack_net 0
end

contract print_cstr
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 64
    stack_net 0
end

contract print_u64
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 160
    stack_net 0
end

contract exit_process
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 0
    noreturn
end

contract read_entire_file
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 64
    stack_net 0
end

contract write_entire_file
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract report_pass
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract report_fail
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

// ============================================================================
// Read-Only Data
// ============================================================================

region rodata, align=8
    str_pass_prefix: byte "[PASS] "
    str_fail_prefix: byte "[FAIL] "
    str_newline:     byte "\n"
end

// ============================================================================
// Executable Code
// ============================================================================

region text, align=16

    // write_fd(fd, ptr, len) -> total bytes written or -errno (-EIO on zero progress)
    align 4
    write_fd:
        do
            let fd @ abi.s0, cur @ abi.s1, rem @ abi.s2, tot @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.s0, abi.s1, abi.s2, abi.s3, align 16
                fd := a0
                cur := a1
                rem := a2
                tot := a2
                while rem ~= 0 do
                    a0 := fd
                    a1 := cur
                    a2 := rem
                    if_abi darwin_a64
                        mov x16, dsys.SYS_WRITE
                        svc 0x80
                        b.cc .wfd_ok
                        neg x0, x0
                    .wfd_ok:
                    else
                        sys_trap sys.SYS_WRITE
                    end
                    if r0 >s 0 then
                        cur += r0
                        rem -= r0
                    elseif r0 == 0 then
                        r0 = -OS_EIO
                        goto .done
                    else
                        t0 = -OS_EINTR
                        if r0 ~= t0 then
                            goto .done
                        end
                    end
                end
                r0 := tot
            .done:
            end
            ret
        end

    // write_stdout(ptr, len)
    align 4
    write_stdout:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            a2 := a1
            a1 := a0
            a0 = OS_STDOUT
            tail_invoke write_fd
        end

    // print_cstr(cstr)
    align 4
    print_cstr:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0
            if a0 == 0 then
                ret
            end
            a1 = 0
            t0 = mem8[a0]
            while t0 ~= 0 do
                a1 += 1
                t0 = mem8[a0 + a1]
            end
            if a1 == 0 then
                ret
            end
            tail_invoke write_stdout
        end

    // print_u64(val)
    align 4
    print_u64:
        do
            let val @ abi.s0, pos @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, locals(buf: u8[32]), align 16
                val := a0
                pos = 32
                if val == 0 then
                    pos -= 1
                    addr_stack @t0, frame.buf
                    t1 = '0'
                    mem8[t0 + pos] = t1
                else
                    while val ~= 0 do
                        if_arch x86
                            mov rax, @val
                            xor edx, edx
                            mov r8d, 10
                            div r8
                            mov @val, rax
                            mov @t1, rdx
                        elseif_arch aarch64
                            mov x1, 10
                            udiv x2, @val, x1
                            msub @t1, x2, x1, @val
                            mov @val, x2
                        end
                        t1 += '0'
                        pos -= 1
                        addr_stack @t0, frame.buf
                        mem8[t0 + pos] = t1
                    end
                end
                addr_stack @a0, frame.buf
                a0 += pos
                a1 = 32
                a1 -= pos
                invoke write_stdout
            end
            ret
        end

    // exit_process(code) [noreturn]
    align 4
    exit_process:
        do
            if_abi darwin_a64
                mov x16, dsys.SYS_EXIT
                svc 0x80
            else
                sys_trap sys.SYS_EXIT_GROUP
            end
        end

    // read_entire_file(path_cstr, dst_buf, max_cap) -> bytes_read or -1
    align 4
    read_entire_file:
        do
            let fd @ abi.s0, dst @ abi.s1, cap @ abi.s2, total @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.s0, abi.s1, abi.s2, abi.s3, align 16
                dst := a1
                cap := a2
                a1 := a0
                a0 = OS_AT_FDCWD
                a2 = OS_O_RDONLY
                a3 = 0
                if_abi darwin_a64
                    mov x16, dsys.SYS_OPENAT
                    svc 0x80
                    b.cc .ref_open_ok
                    neg x0, x0
                .ref_open_ok:
                else
                    if_arch x86
                        mov r10, @a3
                    elseif_arch aarch64
                    end
                    sys_trap sys.SYS_OPENAT
                end
                if r0 <s 0 then
                    r0 = -1
                    goto .done
                end
                fd := r0
                total = 0

                while total <u cap do
                    a0 := fd
                    a1 := dst
                    a1 += total
                    a2 := cap
                    a2 -= total
                    if_abi darwin_a64
                        mov x16, dsys.SYS_READ
                        svc 0x80
                        b.cc .ref_rd_ok
                        neg x0, x0
                    .ref_rd_ok:
                    else
                        sys_trap sys.SYS_READ
                    end
                    if r0 <s 0 then
                        t0 = -OS_EINTR
                        if r0 ~= t0 then
                            a0 := fd
                            if_abi darwin_a64
                                mov x16, dsys.SYS_CLOSE
                                svc 0x80
                            else
                                sys_trap sys.SYS_CLOSE
                            end
                            r0 = -1
                            goto .done
                        end
                    elseif r0 == 0 then
                        goto .close_ok
                    else
                        total += r0
                    end
                end

            .close_ok:
                a0 := fd
                if_abi darwin_a64
                    mov x16, dsys.SYS_CLOSE
                    svc 0x80
                else
                    sys_trap sys.SYS_CLOSE
                end
                r0 := total
            .done:
            end
            ret
        end

    // write_entire_file(path_cstr, src_buf, len) -> 0 ok or -1
    align 4
    write_entire_file:
        do
            let fd @ abi.s0, src @ abi.s1, slen @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                src := a1
                slen := a2
                a1 := a0
                a0 = OS_AT_FDCWD
                movi @a2, OS_O_WRCREAT
                a3 = 0x1A4                      // 0644
                if_abi darwin_a64
                    mov x16, dsys.SYS_OPENAT
                    svc 0x80
                    b.cc .wef_open_ok
                    neg x0, x0
                .wef_open_ok:
                else
                    if_arch x86
                        mov r10, @a3
                    elseif_arch aarch64
                    end
                    sys_trap sys.SYS_OPENAT
                end
                if r0 <s 0 then
                    r0 = -1
                    goto .done
                end
                fd := r0

                a0 := fd
                a1 := src
                a2 := slen
                invoke write_fd
                src := r0

                a0 := fd
                if_abi darwin_a64
                    mov x16, dsys.SYS_CLOSE
                    svc 0x80
                else
                    sys_trap sys.SYS_CLOSE
                end
                if src <s 0 then
                    r0 = -1
                else
                    r0 = 0
                end
            .done:
            end
            ret
        end

    // report_pass(name_ptr, name_len)
    align 4
    report_pass:
        do
            let np @ abi.s0, nl @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1

            frame save abi.lr, abi.s0, abi.s1, align 16
                np := a0
                nl := a1
                addr @a0, str_pass_prefix
                a1 = 7
                invoke write_stdout
                a0 := np
                a1 := nl
                invoke write_stdout
                addr @a0, str_newline
                a1 = 1
                invoke write_stdout
            end
            ret
        end

    // report_fail(name_ptr, name_len)
    align 4
    report_fail:
        do
            let np @ abi.s0, nl @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1

            frame save abi.lr, abi.s0, abi.s1, align 16
                np := a0
                nl := a1
                addr @a0, str_fail_prefix
                a1 = 7
                invoke write_stdout
                a0 := np
                a1 := nl
                invoke write_stdout
                addr @a0, str_newline
                a1 = 1
                invoke write_stdout
            end
            ret
        end
end
