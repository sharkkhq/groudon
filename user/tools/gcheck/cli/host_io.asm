// user/tools/gcheck/cli/host_io.asm — Multi-OS Zero-Libc Syscall I/O & Subprocess Adapter for gcheck
// 0 bytes emitted on import, contract-proven on sysv_x64, aapcs64 & darwin_a64.

if_abi darwin_a64
    import "std/abi/darwin.asm" as dsys
    DAR_STDOUT      = 1
    DAR_EIO         = 5
    DAR_E2BIG       = 7
    DAR_EINVAL      = 22
    DAR_F_SETFD     = 2
    DAR_FD_CLOEXEC  = 1
    DAR_O_DIRECTORY = 0x00100000
    DAR_O_NOFOLLOW  = 0x00000100
    DAR_O_CLOEXEC   = 0x01000000
else
    import "std/abi/linux.asm" as sys
end

// hydro: function write_fd(fd: u64, ptr: *const u8, len: u64): i64
contract write_fd
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 64
    stack_net 0
end

// hydro: function read_entire_file(path: *const u8, dst: *u8, cap: u64): i64
contract read_entire_file
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

// hydro: function read_file_at(dirfd: i64, name: *const u8, dst: *u8, cap: u64): i64
contract read_file_at
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

// hydro: function open_dir_at(dirfd: i64, path: *const u8, nofollow: u64): i64
contract open_dir_at
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 64
    stack_net 0
end

// hydro: function getdents64(dirfd: i64, buf: *u8, cap: u64): i64
contract getdents64
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 32
    stack_net 0
end

// hydro: function close_fd(fd: i64)
contract close_fd
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 32
    stack_net 0
end

// hydro: function spawn_capture(exe: *const u8, argv: *const u64, envp: *const u64, dst: *u8, cap: u64, out_wstatus: *i32): i64
contract spawn_capture
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 512
    stack_net 0
end

// hydro: function clock_monotonic_ns(): u64
contract clock_monotonic_ns
    inputs    none
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 64
    stack_net 0
end

contract exit_process
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 0
    noreturn
end

region text, align=16

if_abi darwin_a64

    align 4
    write_fd:
        frame save x19, x20, x21, x22, align 16
            mov x19, x0                     // fd
            mov x20, x1                     // cur
            mov x21, x2                     // rem
            mov x22, x2                     // tot
        .wfd_loop:
            cbz x21, .wfd_ok
            mov x0, x19
            mov x1, x20
            mov x2, x21
            mov x16, dsys.SYS_WRITE
            svc 0x80
            b.cs .wfd_err
            cbz x0, .wfd_eio
            add x20, x20, x0
            sub x21, x21, x0
            b .wfd_loop
        .wfd_eio:
            mov x0, -DAR_EIO
            b .wfd_done
        .wfd_err:
            cmp x0, dsys.EINTR
            b.eq .wfd_loop
            neg x0, x0
            b .wfd_done
        .wfd_ok:
            mov x0, x22
        .wfd_done:
        end
        ret

    // read_entire_file(path, dst, cap) -> bytes read, or -1 on error / non-regular / truncation
    // Opens with O_RDONLY | O_NONBLOCK | O_CLOEXEC and enforces fstat64 S_IFREG so FIFOs/devices fail immediately.
    // Always probes 1 byte after filling `cap` so oversized files fail instead of silently truncating.
    align 4
    read_entire_file:
        frame save x19, x20, x21, x22, locals(st: u8[dsys.STAT64_SIZE], probe: u8), align 16
            mov x20, x1                     // dst
            mov x21, x2                     // cap
            mov x1, x0                      // path
            mov x0, dsys.AT_FDCWD
            movi x2, dsys.O_RDONLY | dsys.O_NONBLOCK | DAR_O_CLOEXEC
            mov x3, 0
            mov x16, dsys.SYS_OPENAT
            svc 0x80
            b.cs .ref_fail
            mov x19, x0                     // fd

            add x1, sp, frame.st
            mov x16, dsys.SYS_FSTAT64
            svc 0x80
            b.cs .ref_close_err
            ldrh w9, [sp, frame.st + dsys.STAT64_OFF_MODE]
            and w9, w9, dsys.S_IFMT
            cmp w9, dsys.S_IFREG
            b.ne .ref_close_err

            mov x22, 0                      // total
        .ref_rd_loop:
            cmp x22, x21
            b.hs .ref_probe
            mov x0, x19
            add x1, x20, x22
            sub x2, x21, x22
            mov x16, dsys.SYS_READ
            svc 0x80
            b.cs .ref_rd_err
            cbz x0, .ref_close_ok
            add x22, x22, x0
            b .ref_rd_loop
        .ref_rd_err:
            cmp x0, dsys.EINTR
            b.eq .ref_rd_loop
            b .ref_close_err

        .ref_probe:
            mov x0, x19
            add x1, sp, frame.probe
            mov x2, 1
            mov x16, dsys.SYS_READ
            svc 0x80
            b.cs .ref_probe_err
            cbz x0, .ref_close_ok
            b .ref_close_err
        .ref_probe_err:
            cmp x0, dsys.EINTR
            b.eq .ref_probe

        .ref_close_err:
            mov x0, x19
            mov x16, dsys.SYS_CLOSE
            svc 0x80
        .ref_fail:
            mov x0, -1
            b .ref_done

        .ref_close_ok:
            mov x0, x19
            mov x16, dsys.SYS_CLOSE
            svc 0x80
            mov x0, x22
        .ref_done:
        end
        ret

    // read_file_at(dirfd, name, dst, cap) -> bytes read, or -1 on error / non-regular / truncation
    // Translates Linux AT_FDCWD (-100) to Darwin AT_FDCWD (-2), opens with O_RDONLY | O_NONBLOCK | O_CLOEXEC,
    // and enforces fstat64 S_IFREG.
    align 4
    read_file_at:
        frame save x19, x20, x21, x22, locals(st: u8[dsys.STAT64_SIZE], probe: u8), align 16
            mov x20, x2                     // dst
            mov x21, x3                     // cap
            cmn x0, 100
            b.ne .rfa_fd_ok
            mov x0, dsys.AT_FDCWD
        .rfa_fd_ok:
            movi x2, dsys.O_RDONLY | dsys.O_NONBLOCK | DAR_O_CLOEXEC
            mov x3, 0
            mov x16, dsys.SYS_OPENAT
            svc 0x80
            b.cs .rfa_fail
            mov x19, x0                     // fd

            add x1, sp, frame.st
            mov x16, dsys.SYS_FSTAT64
            svc 0x80
            b.cs .rfa_close_err
            ldrh w9, [sp, frame.st + dsys.STAT64_OFF_MODE]
            and w9, w9, dsys.S_IFMT
            cmp w9, dsys.S_IFREG
            b.ne .rfa_close_err

            mov x22, 0                      // total
        .rfa_rd_loop:
            cmp x22, x21
            b.hs .rfa_probe
            mov x0, x19
            add x1, x20, x22
            sub x2, x21, x22
            mov x16, dsys.SYS_READ
            svc 0x80
            b.cs .rfa_rd_err
            cbz x0, .rfa_close_ok
            add x22, x22, x0
            b .rfa_rd_loop
        .rfa_rd_err:
            cmp x0, dsys.EINTR
            b.eq .rfa_rd_loop
            b .rfa_close_err

        .rfa_probe:
            mov x0, x19
            add x1, sp, frame.probe
            mov x2, 1
            mov x16, dsys.SYS_READ
            svc 0x80
            b.cs .rfa_probe_err
            cbz x0, .rfa_close_ok
            b .rfa_close_err
        .rfa_probe_err:
            cmp x0, dsys.EINTR
            b.eq .rfa_probe

        .rfa_close_err:
            mov x0, x19
            mov x16, dsys.SYS_CLOSE
            svc 0x80
        .rfa_fail:
            mov x0, -1
            b .rfa_done

        .rfa_close_ok:
            mov x0, x19
            mov x16, dsys.SYS_CLOSE
            svc 0x80
            mov x0, x22
        .rfa_done:
        end
        ret

    // open_dir_at(dirfd, path, nofollow) -> fd >= 0 or negative errno
    // Translates Linux AT_FDCWD (-100) to Darwin AT_FDCWD (-2);
    // always sets O_RDONLY | O_DIRECTORY | O_CLOEXEC; sets O_NOFOLLOW when nofollow != 0.
    align 4
    open_dir_at:
        cmn x0, 100
        b.ne .oda_fd_ok
        mov x0, dsys.AT_FDCWD
    .oda_fd_ok:
        mov x9, x2
        movi x2, dsys.O_RDONLY | DAR_O_DIRECTORY | DAR_O_CLOEXEC
        cbz x9, .oda_flags_ok
        orr x2, x2, DAR_O_NOFOLLOW
    .oda_flags_ok:
        mov x3, 0
        mov x16, dsys.SYS_OPENAT
        svc 0x80
        b.cc .oda_ok
        neg x0, x0
    .oda_ok:
        ret

    // getdents64(dirfd, buf, cap) -> bytes read (0=EOF) or negative errno
    // Calls XNU SYS_GETDIRENTRIES64 and normalizes BSD dirent64 entries in-place
    // to Linux linux_dirent64 layout (+16 reclen, +18 d_type, +19 d_name[]).
    align 4
    getdents64:
        frame locals(basep: u64, saved_buf: u64), align 16
            str xzr, [sp, frame.basep]
            str x1, [sp, frame.saved_buf]
            add x3, sp, frame.basep
            mov x16, dsys.SYS_GETDIRENTRIES64
            svc 0x80
            b.cc .gd_ok
            neg x0, x0
            b .gd_done
        .gd_ok:
            cmp x0, 0
            b.le .gd_done
            mov x9, x0                      // nread (preserved as return value)
            ldr x1, [sp, frame.saved_buf]   // buf
            mov x2, 0                       // off
        .gd_loop:
            cmp x2, x9
            b.hs .gd_ret
            sub x10, x9, x2
            cmp x10, 22
            b.lo .gd_ret
            add x3, x1, x2                  // entry ptr
            ldrh w4, [x3, dsys.DIRENT64_OFF_RECLEN]
            cmp w4, 22
            b.lo .gd_ret
            add x10, x2, x4
            cmp x10, x9
            b.hi .gd_ret
            ldrh w5, [x3, dsys.DIRENT64_OFF_NAMLEN]
            ldrb w6, [x3, dsys.DIRENT64_OFF_TYPE]
            sub w10, w4, 22                 // max safe namlen so 19 + namlen < reclen
            cmp w5, w10
            csel w5, w10, w5, hi
            strb w6, [x3, 18]               // linux d_type at +18
            mov x7, 0
        .gd_copy:
            cmp x7, x5
            b.hs .gd_copy_done
            add x11, x3, x7
            ldrb w10, [x11, dsys.DIRENT64_OFF_NAME]
            strb w10, [x11, 19]
            add x7, x7, 1
            b .gd_copy
        .gd_copy_done:
            add x11, x3, x5
            strb wzr, [x11, 19]
            add x2, x2, x4
            b .gd_loop
        .gd_ret:
            mov x0, x9
        .gd_done:
        end
        ret

    align 4
    close_fd:
        cmp x0, 0
        b.lt .cf_done
        mov x16, dsys.SYS_CLOSE
        svc 0x80
    .cf_done:
        ret

    // spawn_capture(exe, argv, envp, dst, cap, out_wstatus) -> bytes_captured or negative errno
    // Spawns child via XNU SYS_PIPE + SYS_FORK + SYS_DUP2 + SYS_EXECVE + SYS_WAIT4.
    // Captures stdout into dst[0..cap) (returns -E2BIG if output exceeds cap, never silently truncates);
    // child stderr inherits parent stderr so toolchain diagnostics surface directly.
    align 4
    spawn_capture:
        cmp x4, 0
        b.ge .sc_cap_ok
        mov x0, -DAR_EINVAL
        ret
    .sc_cap_ok:
        frame save x19, x20, x21, x22, x23, x24, locals(exe_p: u64, argv_p: u64, envp_p: u64, wstat_out_p: u64, null_env: u64, wstat: i32, drain: u8[256]), align 16
            str x0, [sp, frame.exe_p]
            str x1, [sp, frame.argv_p]
            str xzr, [sp, frame.null_env]
            cbnz x2, .sc_env_ok
            add x2, sp, frame.null_env
        .sc_env_ok:
            str x2, [sp, frame.envp_p]
            mov x19, x3                     // dst (buf_s)
            mov x20, x4                     // cap (cap_s)
            str x5, [sp, frame.wstat_out_p]

            // XNU SYS_PIPE returns (x0 = read_fd, x1 = write_fd) in registers
            mov x16, dsys.SYS_PIPE
            svc 0x80
            b.cc .sc_pipe_ok
            neg x0, x0
            b .sc_done
        .sc_pipe_ok:
            mov x22, x0                     // pipe_r
            mov x21, x1                     // pipe_w

            // Set FD_CLOEXEC on both pipe endpoints
            mov x0, x22
            mov x1, DAR_F_SETFD
            mov x2, DAR_FD_CLOEXEC
            mov x16, dsys.SYS_FCNTL
            svc 0x80
            mov x0, x21
            mov x1, DAR_F_SETFD
            mov x2, DAR_FD_CLOEXEC
            mov x16, dsys.SYS_FCNTL
            svc 0x80

            // XNU SYS_FORK: child gets x1 != 0; parent gets x1 == 0, x0 = child_pid
            mov x16, dsys.SYS_FORK
            svc 0x80
            b.cs .sc_fork_err
            cbnz x1, .sc_child

            // ---- Parent process ----
            mov x23, x0                     // child pid
            mov x0, x21                     // close pipe_w
            mov x16, dsys.SYS_CLOSE
            svc 0x80

            mov x21, 0                      // total
            mov x24, 0                      // read_err
        .sc_rd_loop:
            cmp x21, x20
            b.hs .sc_drain_loop
            mov x0, x22
            add x1, x19, x21
            sub x2, x20, x21
            mov x16, dsys.SYS_READ
            svc 0x80
            b.cs .sc_rd_err
            cbz x0, .sc_close_pipe
            add x21, x21, x0
            b .sc_rd_loop
        .sc_rd_err:
            cmp x0, dsys.EINTR
            b.eq .sc_rd_loop
            neg x24, x0
            b .sc_close_pipe

            // Probe + drain any excess bytes beyond cap_s (fail with -E2BIG instead of truncating)
        .sc_drain_loop:
            mov x0, x22
            add x1, sp, frame.drain
            mov x2, 256
            mov x16, dsys.SYS_READ
            svc 0x80
            b.cs .sc_drain_err
            cbz x0, .sc_close_pipe
            mov x24, -DAR_E2BIG
            b .sc_drain_loop
        .sc_drain_err:
            cmp x0, dsys.EINTR
            b.eq .sc_drain_loop
            cbnz x24, .sc_close_pipe
            neg x24, x0

        .sc_close_pipe:
            mov x0, x22
            mov x16, dsys.SYS_CLOSE
            svc 0x80

            str wzr, [sp, frame.wstat]
        .sc_wait_loop:
            mov x0, x23
            add x1, sp, frame.wstat
            mov x2, 0
            mov x3, 0
            mov x16, dsys.SYS_WAIT4
            svc 0x80
            b.cc .sc_wait_ok
            cmp x0, dsys.EINTR
            b.eq .sc_wait_loop
            neg x0, x0
            b .sc_wait_done
        .sc_wait_ok:
            ldr x9, [sp, frame.wstat_out_p]
            cbz x9, .sc_wait_done
            ldr w10, [sp, frame.wstat]
            str w10, [x9]
        .sc_wait_done:
            cmp x24, 0
            b.ge .sc_ret_ok
            mov x0, x24
            b .sc_done
        .sc_ret_ok:
            cmp x0, 0
            b.lt .sc_done
            mov x0, x21
            b .sc_done

        .sc_fork_err:
            neg x24, x0
            mov x0, x22
            mov x16, dsys.SYS_CLOSE
            svc 0x80
            mov x0, x21
            mov x16, dsys.SYS_CLOSE
            svc 0x80
            mov x0, x24
            b .sc_done

        .sc_child:
            // ---- Child process ----
            mov x0, x22                     // close pipe_r
            mov x16, dsys.SYS_CLOSE
            svc 0x80

            cmp x21, DAR_STDOUT
            b.ne .sc_child_dup2
            mov x0, DAR_STDOUT
            mov x1, DAR_F_SETFD
            mov x2, 0
            mov x16, dsys.SYS_FCNTL
            svc 0x80
            b.cs .sc_child_fail
            b .sc_child_exec

        .sc_child_dup2:
            mov x0, x21
            mov x1, DAR_STDOUT
            mov x16, dsys.SYS_DUP2
            svc 0x80
            b.cs .sc_child_fail
            mov x0, x21
            mov x16, dsys.SYS_CLOSE
            svc 0x80

        .sc_child_exec:
            ldr x0, [sp, frame.exe_p]
            ldr x1, [sp, frame.argv_p]
            ldr x2, [sp, frame.envp_p]
            mov x16, dsys.SYS_EXECVE
            svc 0x80

        .sc_child_fail:
            mov x0, 127
            mov x16, dsys.SYS_EXIT
            svc 0x80

        .sc_done:
        end
        ret

    align 4
    clock_monotonic_ns:
        mrs x0, cntvct_el0
        mrs x1, cntfrq_el0
        cbz x1, .clk_zero
        movi x2, 1000000000
        udiv x3, x0, x1                     // q = ticks / freq
        msub x4, x3, x1, x0                 // r = ticks - q * freq
        mul x3, x3, x2                      // q * 1e9
        mul x4, x4, x2                      // r * 1e9
        udiv x4, x4, x1                     // (r * 1e9) / freq
        add x0, x3, x4
        ret
    .clk_zero:
        mov x0, 0
        ret

    align 4
    exit_process:
        mov x16, dsys.SYS_EXIT
        svc 0x80

else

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
                    sys_trap sys.SYS_WRITE
                    if r0 >s 0 then
                        cur += r0
                        rem -= r0
                    elseif r0 == 0 then
                        r0 = -sys.EIO
                        goto .done
                    else
                        t0 = -sys.EINTR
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

    // read_entire_file(path, dst, cap) -> bytes read, or -1 on error / non-regular / truncation
    // Opens with O_RDONLY | O_NONBLOCK | O_CLOEXEC and enforces fstat S_IFREG so FIFOs/devices fail immediately.
    // Always probes 1 byte after filling `cap` so oversized files fail instead of silently truncating.
    align 4
    read_entire_file:
        do
            let fd @ abi.s0, dst @ abi.s1, cap @ abi.s2, total @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.s0, abi.s1, abi.s2, abi.s3, locals(st: u8[sys.LinuxStat.SIZE], probe: u8), align 16
                dst := a1
                cap := a2
                a1 := a0
                a0 = sys.AT_FDCWD
                movi @a2, sys.O_RDONLY | sys.O_NONBLOCK | sys.O_CLOEXEC
                a3 = 0
                if_arch x86
                    mov r10, @a3
                elseif_arch aarch64
                end
                sys_trap sys.SYS_OPENAT
                if r0 <s 0 then
                    r0 = -1
                    goto .done
                end
                fd := r0

                a0 := fd
                addr_stack @a1, frame.st
                sys_trap sys.SYS_FSTAT
                if r0 <s 0 then
                    goto .close_err
                end
                addr_stack @t0, frame.st
                t1:32 = mem32[t0 + sys.LinuxStat.st_mode]
                movi @t0, sys.S_IFMT
                t1 &= t0
                movi @t0, sys.S_IFREG
                if t1 ~= t0 then
                    goto .close_err
                end

                total = 0

                while total <u cap do
                    a0 := fd
                    a1 := dst
                    a1 += total
                    a2 := cap
                    a2 -= total
                    sys_trap sys.SYS_READ
                    if r0 <s 0 then
                        t0 = -sys.EINTR
                        if r0 ~= t0 then
                            goto .close_err
                        end
                    elseif r0 == 0 then
                        goto .close_ok
                    else
                        total += r0
                    end
                end

            .probe:
                a0 := fd
                addr_stack @a1, frame.probe
                a2 = 1
                sys_trap sys.SYS_READ
                if r0 == 0 then
                    goto .close_ok
                elseif r0 >s 0 then
                    goto .close_err
                else
                    t0 = -sys.EINTR
                    if r0 == t0 then
                        goto .probe
                    end
                    goto .close_err
                end

            .close_err:
                a0 := fd
                sys_trap sys.SYS_CLOSE
                r0 = -1
                goto .done

            .close_ok:
                a0 := fd
                sys_trap sys.SYS_CLOSE
                r0 := total
            .done:
            end
            ret
        end

    // read_file_at(dirfd, name, dst, cap) -> bytes read, or -1 on error / non-regular / truncation
    // Opens with O_RDONLY | O_NONBLOCK | O_CLOEXEC (follows regular-file symlinks) and enforces fstat S_IFREG.
    align 4
    read_file_at:
        do
            let fd @ abi.s0, dst @ abi.s1, cap @ abi.s2, total @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.s0, abi.s1, abi.s2, abi.s3, locals(st: u8[sys.LinuxStat.SIZE], probe: u8), align 16
                dst := a2
                cap := a3
                movi @a2, sys.O_RDONLY | sys.O_NONBLOCK | sys.O_CLOEXEC
                a3 = 0
                if_arch x86
                    mov r10, @a3
                elseif_arch aarch64
                end
                sys_trap sys.SYS_OPENAT
                if r0 <s 0 then
                    r0 = -1
                    goto .done
                end
                fd := r0

                a0 := fd
                addr_stack @a1, frame.st
                sys_trap sys.SYS_FSTAT
                if r0 <s 0 then
                    goto .close_err
                end
                addr_stack @t0, frame.st
                t1:32 = mem32[t0 + sys.LinuxStat.st_mode]
                movi @t0, sys.S_IFMT
                t1 &= t0
                movi @t0, sys.S_IFREG
                if t1 ~= t0 then
                    goto .close_err
                end

                total = 0
                while total <u cap do
                    a0 := fd
                    a1 := dst
                    a1 += total
                    a2 := cap
                    a2 -= total
                    sys_trap sys.SYS_READ
                    if r0 <s 0 then
                        t0 = -sys.EINTR
                        if r0 ~= t0 then
                            goto .close_err
                        end
                    elseif r0 == 0 then
                        goto .close_ok
                    else
                        total += r0
                    end
                end

            .probe:
                a0 := fd
                addr_stack @a1, frame.probe
                a2 = 1
                sys_trap sys.SYS_READ
                if r0 == 0 then
                    goto .close_ok
                elseif r0 >s 0 then
                    goto .close_err
                else
                    t0 = -sys.EINTR
                    if r0 == t0 then
                        goto .probe
                    end
                    goto .close_err
                end

            .close_err:
                a0 := fd
                sys_trap sys.SYS_CLOSE
                r0 = -1
                goto .done

            .close_ok:
                a0 := fd
                sys_trap sys.SYS_CLOSE
                r0 := total
            .done:
            end
            ret
        end

    // open_dir_at(dirfd, path, nofollow) -> fd >= 0 or negative errno
    // Always sets O_RDONLY | O_DIRECTORY | O_CLOEXEC; sets O_NOFOLLOW when nofollow != 0.
    align 4
    open_dir_at:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0
            t0 := a2
            movi @a2, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC
            if t0 ~= 0 then
                movi @t0, sys.O_NOFOLLOW
                a2 |= t0
            end
            a3 = 0
            if_arch x86
                mov r10, @a3
            elseif_arch aarch64
            end
            sys_trap sys.SYS_OPENAT
            ret
        end

    align 4
    getdents64:
        do
            sys_trap sys.SYS_GETDENTS64
            ret
        end

    align 4
    close_fd:
        do
            let a0 @ abi.arg0
            if a0 >=s 0 then
                sys_trap sys.SYS_CLOSE
            end
            ret
        end

    // spawn_capture(exe, argv, envp, dst, cap, out_wstatus) -> bytes_captured or negative errno
    // Spawns child via SYS_PIPE2 + SYS_CLONE(SIGCHLD) + SYS_DUP3 + SYS_EXECVE + SYS_WAIT4.
    // Captures stdout into dst[0..cap) (returns -E2BIG if output exceeds cap, never silently truncates);
    // child stderr inherits parent stderr so toolchain diagnostics surface directly.
    align 4
    spawn_capture:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let res @ abi.ret0
            let t0 @ abi.t0, t1 @ abi.t1
            let buf_s @ abi.s0, cap_s @ abi.s1, total @ abi.s2, pipe_r @ abi.s3, pid @ abi.s4, read_err @ abi.s5

            if a4 <s 0 then
                res = -sys.EINVAL
                ret
            end

            frame save abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(exe_p: u64, argv_p: u64, envp_p: u64, wstat_out_p: u64, null_env: u64, pipefds: i32[2], wstat: i32, drain: u8[256]), align 16
                mem64[stack + frame.exe_p] = a0
                mem64[stack + frame.argv_p] = a1
                t0 = 0
                mem64[stack + frame.null_env] = t0
                if a2 == 0 then
                    addr_stack @a2, frame.null_env
                end
                mem64[stack + frame.envp_p] = a2
                buf_s := a3
                cap_s := a4
                mem64[stack + frame.wstat_out_p] = a5

                addr_stack @a0, frame.pipefds
                movi @a1, sys.O_CLOEXEC
                sys_trap sys.SYS_PIPE2
                if res <s 0 then
                    goto .done
                end

                pipe_r:32 = mem32[stack + frame.pipefds]
                total:32 = mem32[stack + frame.pipefds + 4]

                // Fork child via SYS_CLONE(SIGCHLD, 0, 0, 0, 0)
                if_arch x86
                    mov edi, sys.SIGCHLD
                    xor esi, esi
                    xor edx, edx
                    xor r10d, r10d
                    xor r8d, r8d
                    sys_trap sys.SYS_CLONE
                elseif_arch aarch64
                    mov x0, sys.SIGCHLD
                    mov x1, 0
                    mov x2, 0
                    mov x3, 0
                    mov x4, 0
                    sys_trap sys.SYS_CLONE
                end

                if res <s 0 then
                    read_err := res
                    a0 := pipe_r
                    sys_trap sys.SYS_CLOSE
                    a0 := total
                    sys_trap sys.SYS_CLOSE
                    res := read_err
                    goto .done
                elseif res == 0 then
                    // ---- Child process ----
                    a0 := pipe_r
                    sys_trap sys.SYS_CLOSE

                    if total == sys.STDOUT then
                        a0 = sys.STDOUT
                        a1 = sys.F_SETFD
                        a2 = 0
                        sys_trap sys.SYS_FCNTL
                        if res <s 0 then
                            a0 = 127
                            sys_trap sys.SYS_EXIT_GROUP
                        end
                    else
                        a0 := total
                        a1 = sys.STDOUT
                        a2 = 0
                        sys_trap sys.SYS_DUP3
                        if res <s 0 then
                            a0 = 127
                            sys_trap sys.SYS_EXIT_GROUP
                        end
                        a0 := total
                        sys_trap sys.SYS_CLOSE
                    end

                    a0 = mem64[stack + frame.exe_p]
                    a1 = mem64[stack + frame.argv_p]
                    a2 = mem64[stack + frame.envp_p]
                    sys_trap sys.SYS_EXECVE

                    a0 = 127
                    sys_trap sys.SYS_EXIT_GROUP
                else
                    // ---- Parent process ----
                    pid := res
                    a0 := total
                    sys_trap sys.SYS_CLOSE

                    total = 0
                    read_err = 0

                    while total <u cap_s do
                        a0 := pipe_r
                        a1 := buf_s
                        a1 += total
                        a2 := cap_s
                        a2 -= total
                        sys_trap sys.SYS_READ
                        if res >s 0 then
                            total += res
                        elseif res == 0 then
                            goto .close_pipe
                        else
                            movi @t0, -sys.EINTR
                            if res ~= t0 then
                                read_err := res
                                goto .close_pipe
                            end
                        end
                    end

                    // Probe + drain any excess bytes beyond cap_s (fail with -E2BIG instead of truncating)
                .drain_loop:
                    a0 := pipe_r
                    addr_stack @a1, frame.drain
                    a2 = 256
                    sys_trap sys.SYS_READ
                    if res >s 0 then
                        movi @read_err, -sys.E2BIG
                        goto .drain_loop
                    elseif res <s 0 then
                        movi @t0, -sys.EINTR
                        if res == t0 then
                            goto .drain_loop
                        end
                        if read_err == 0 then
                            read_err := res
                        end
                    end

                .close_pipe:
                    a0 := pipe_r
                    sys_trap sys.SYS_CLOSE

                    // Reap child via SYS_WAIT4(pid, &wstat, 0, 0), retrying on -EINTR
                    t0 = 0
                    mem32[stack + frame.wstat] = t0:32
                .wait_loop:
                    a0 := pid
                    addr_stack @a1, frame.wstat
                    a2 = 0
                    if_arch x86
                        xor r10d, r10d
                    elseif_arch aarch64
                        mov x3, 0
                    end
                    sys_trap sys.SYS_WAIT4
                    movi @t0, -sys.EINTR
                    if res == t0 then
                        goto .wait_loop
                    end

                    if res >=s 0 then
                        t0 = mem64[stack + frame.wstat_out_p]
                        if t0 ~= 0 then
                            t1:32 = mem32[stack + frame.wstat]
                            mem32[t0] = t1:32
                        end
                    end

                    if read_err <s 0 then
                        res := read_err
                    elseif res >=s 0 then
                        res := total
                    end
                end
            .done:
            end
            ret
        end

    align 4
    clock_monotonic_ns:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame locals(ts_sec: u64, ts_nsec: u64), align 16
                a0 = sys.CLOCK_MONOTONIC
                addr_stack @a1, frame.ts_sec
                sys_trap sys.SYS_CLOCK_GETTIME
                if r0 <s 0 then
                    r0 = 0
                else
                    t0 = mem64[stack + frame.ts_sec]
                    movi @t1, 1000000000
                    t0 *= t1
                    t1 = mem64[stack + frame.ts_nsec]
                    t0 += t1
                    r0 := t0
                end
            end
            ret
        end

    align 4
    exit_process:
        do
            sys_trap sys.SYS_EXIT_GROUP
        end

end
end
