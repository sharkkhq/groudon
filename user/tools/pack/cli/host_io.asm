// user/tools/pack/cli/host_io.asm — Hardened Dual-Arch Zero-Libc Linux Syscall I/O Adapter
// 0 bytes emitted on import, contract-proven on sysv_x64 & aapcs64.
// Security invariants:
//   - All file opens pass O_NONBLOCK and immediately fstat-verify S_IFREG (zero FIFO/device hangs).
//   - All fd-anchored bundle read/write/dir ops pass O_NOFOLLOW (TOCTOU-proof against symlink escapes).

import "std/abi/linux.asm" as sys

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

// hydro: function read_file_at_nofollow(dirfd: i64, name: *const u8, dst: *u8, cap: u64): i64
contract read_file_at_nofollow
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

// hydro: function write_entire_file(path: *const u8, src: *const u8, len: u64): i64
contract write_entire_file
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 288
    stack_net 0
end

// hydro: function write_file_at_nofollow(dirfd: i64, name: *const u8, src: *const u8, len: u64): i64
contract write_file_at_nofollow
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 288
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

// hydro: function mkdir_at(dirfd: i64, name: *const u8): i64
contract mkdir_at
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 64
    stack_net 0
end

// hydro: function mkdir_one(path: *const u8): i64
contract mkdir_one
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 64
    stack_net 0
end

// hydro: function unlink_at(dirfd: i64, name: *const u8, is_dir: u64): i64
contract unlink_at
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 32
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

    // read_file_at_nofollow(dirfd, name, dst, cap) -> bytes or -1
    // Enforces O_NOFOLLOW | O_NONBLOCK and fstat S_IFREG so symlinks/FIFOs/dirs never block or escape.
    align 4
    read_file_at_nofollow:
        do
            let fd @ abi.s0, dst @ abi.s1, cap @ abi.s2, total @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.s0, abi.s1, abi.s2, abi.s3, locals(st: u8[sys.LinuxStat.SIZE], probe: u8), align 16
                dst := a2
                cap := a3
                movi @a2, sys.O_RDONLY | sys.O_NOFOLLOW | sys.O_NONBLOCK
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

    // read_entire_file(path, dst, cap) -> bytes or -1
    // Passes O_NONBLOCK and verifies S_IFREG via fstat so FIFOs/sockets/dirs fail immediately.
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
                movi @a2, sys.O_RDONLY | sys.O_NONBLOCK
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

    // write_file_at_nofollow(dirfd, name, src, len) -> 0 on success or -1
    // Enforces O_NOFOLLOW | O_NONBLOCK, fstat S_IFREG, and ftruncate(0) AFTER verifying S_IFREG.
    align 4
    write_file_at_nofollow:
        do
            let fd @ abi.s0, src @ abi.s1, slen @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(st: u8[sys.LinuxStat.SIZE]), align 16
                src := a2
                slen := a3
                movi @a2, sys.O_WRONLY | sys.O_CREAT | sys.O_NOFOLLOW | sys.O_NONBLOCK
                a3 = 0x1A4 // 0644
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

                // Verify regular file before truncating or writing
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

                a0 := fd
                a1 = 0
                sys_trap sys.SYS_FTRUNCATE
                if r0 <s 0 then
                    goto .close_err
                end

                a0 := fd
                a1 := src
                a2 := slen
                invoke write_fd
                if r0 <s 0 then
                    goto .close_err
                end

                a0 := fd
                sys_trap sys.SYS_CLOSE
                r0 = 0
                goto .done

            .close_err:
                a0 := fd
                sys_trap sys.SYS_CLOSE
                r0 = -1
            .done:
            end
            ret
        end

    // write_entire_file(path, src, len) -> 0 on success or -1 (O_NONBLOCK + S_IFREG + ftruncate)
    align 4
    write_entire_file:
        do
            let fd @ abi.s0, src @ abi.s1, slen @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(st: u8[sys.LinuxStat.SIZE]), align 16
                src := a1
                slen := a2
                a1 := a0
                a0 = sys.AT_FDCWD
                movi @a2, sys.O_WRONLY | sys.O_CREAT | sys.O_NONBLOCK
                a3 = 0x1A4 // 0644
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

                a0 := fd
                a1 = 0
                sys_trap sys.SYS_FTRUNCATE
                if r0 <s 0 then
                    goto .close_err
                end

                a0 := fd
                a1 := src
                a2 := slen
                invoke write_fd
                if r0 <s 0 then
                    goto .close_err
                end

                a0 := fd
                sys_trap sys.SYS_CLOSE
                r0 = 0
                goto .done

            .close_err:
                a0 := fd
                sys_trap sys.SYS_CLOSE
                r0 = -1
            .done:
            end
            ret
        end

    // open_dir_at(dirfd, path, nofollow) -> fd >= 0 or negative errno
    align 4
    open_dir_at:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0

            t0 := a2
            movi @a2, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_NONBLOCK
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

    // mkdir_at(dirfd, name) -> 0 on success or -EEXIST, else -1
    // Callers MUST follow with open_dir_at(dirfd, name, nofollow=1) to verify real directory.
    align 4
    mkdir_at:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0

            a2 = 0x1ED // 0755
            sys_trap sys.SYS_MKDIRAT
            if r0 == 0 then
                ret
            end
            t0 = -sys.EEXIST
            if r0 == t0 then
                r0 = 0
                ret
            end
            r0 = -1
            ret
        end

    // mkdir_one(path) -> 0 on success or -EEXIST, else -1
    align 4
    mkdir_one:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0

            a1 := a0
            a0 = sys.AT_FDCWD
            a2 = 0x1ED // 0755
            sys_trap sys.SYS_MKDIRAT
            if r0 == 0 then
                ret
            end
            t0 = -sys.EEXIST
            if r0 == t0 then
                r0 = 0
                ret
            end
            r0 = -1
            ret
        end

    align 4
    unlink_at:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            if a2 ~= 0 then
                movi @a2, sys.AT_REMOVEDIR
            else
                a2 = 0
            end
            sys_trap sys.SYS_UNLINKAT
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
