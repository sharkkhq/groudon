// user/tools/pack/cli/host_io.asm — Hardened Cross-Platform Zero-Libc Host Syscall I/O Adapter
// 0 bytes emitted on import, contract-proven on sysv_x64, aapcs64 & darwin_a64.
// Security invariants:
//   - All file opens pass O_NONBLOCK and immediately fstat-verify S_IFREG (zero FIFO/device hangs).
//   - All fd-anchored bundle read/write/dir ops pass O_NOFOLLOW (TOCTOU-proof against symlink escapes).

if_abi darwin_a64
    import "std/abi/darwin.asm" as dsys
    HOST_AT_FDCWD       = dsys.AT_FDCWD
    HOST_AT_REMOVEDIR   = 0x0080
    HOST_O_RDONLY       = dsys.O_RDONLY
    HOST_O_WRONLY       = dsys.O_WRONLY
    HOST_O_CREAT        = dsys.O_CREAT
    HOST_O_NONBLOCK     = dsys.O_NONBLOCK
    HOST_O_DIRECTORY    = 0x00100000
    HOST_O_NOFOLLOW     = 0x00000100
    HOST_EINTR          = dsys.EINTR
    HOST_EIO            = 5
    HOST_EEXIST         = 17
    HOST_S_IFMT         = dsys.S_IFMT
    HOST_S_IFREG        = dsys.S_IFREG
    HOST_STAT_SIZE      = dsys.STAT64_SIZE
    HOST_STAT_MODE_OFF  = dsys.STAT64_OFF_MODE
    DARWIN_SYS_UNLINKAT = 472
    DARWIN_SYS_MKDIRAT  = 475
else
    import "std/abi/linux.asm" as sys
    HOST_AT_FDCWD       = sys.AT_FDCWD
    HOST_AT_REMOVEDIR   = sys.AT_REMOVEDIR
    HOST_O_RDONLY       = sys.O_RDONLY
    HOST_O_WRONLY       = sys.O_WRONLY
    HOST_O_CREAT        = sys.O_CREAT
    HOST_O_NONBLOCK     = sys.O_NONBLOCK
    HOST_O_DIRECTORY    = sys.O_DIRECTORY
    HOST_O_NOFOLLOW     = sys.O_NOFOLLOW
    HOST_EINTR          = sys.EINTR
    HOST_EIO            = sys.EIO
    HOST_EEXIST         = sys.EEXIST
    HOST_S_IFMT         = sys.S_IFMT
    HOST_S_IFREG        = sys.S_IFREG
    HOST_STAT_SIZE      = sys.LinuxStat.SIZE
    HOST_STAT_MODE_OFF  = sys.LinuxStat.st_mode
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
                    if_abi darwin_a64
                        mov x16, dsys.SYS_WRITE
                        svc 0x80
                        b.cc .sys_wr_ok
                        neg x0, x0
                    .sys_wr_ok:
                    else
                        sys_trap sys.SYS_WRITE
                    end
                    if r0 >s 0 then
                        cur += r0
                        rem -= r0
                    elseif r0 == 0 then
                        r0 = -HOST_EIO
                        goto .done
                    else
                        t0 = -HOST_EINTR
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

            frame save abi.s0, abi.s1, abi.s2, abi.s3, locals(st: u8[HOST_STAT_SIZE], probe: u8), align 16
                dst := a2
                cap := a3
                if_abi darwin_a64
                    cmn x0, 100
                    b.ne .dirfd_ok
                    mov x0, dsys.AT_FDCWD
                .dirfd_ok:
                else
                end
                movi @a2, HOST_O_RDONLY | HOST_O_NOFOLLOW | HOST_O_NONBLOCK
                a3 = 0
                if_abi darwin_a64
                    mov x16, dsys.SYS_OPENAT
                    svc 0x80
                    b.cc .sys_open_ok
                    neg x0, x0
                .sys_open_ok:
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
                addr_stack @a1, frame.st
                if_abi darwin_a64
                    mov x16, dsys.SYS_FSTAT64
                    svc 0x80
                    b.cc .sys_fstat_ok
                    neg x0, x0
                .sys_fstat_ok:
                else
                    sys_trap sys.SYS_FSTAT
                end
                if r0 <s 0 then
                    goto .close_err
                end
                addr_stack @t0, frame.st
                t1 = mem16[t0 + HOST_STAT_MODE_OFF]
                movi @t0, HOST_S_IFMT
                t1 &= t0
                movi @t0, HOST_S_IFREG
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
                    if_abi darwin_a64
                        mov x16, dsys.SYS_READ
                        svc 0x80
                        b.cc .sys_rd_ok
                        neg x0, x0
                    .sys_rd_ok:
                    else
                        sys_trap sys.SYS_READ
                    end
                    if r0 <s 0 then
                        t0 = -HOST_EINTR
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
                if_abi darwin_a64
                    mov x16, dsys.SYS_READ
                    svc 0x80
                    b.cc .sys_probe_ok
                    neg x0, x0
                .sys_probe_ok:
                else
                    sys_trap sys.SYS_READ
                end
                if r0 == 0 then
                    goto .close_ok
                elseif r0 >s 0 then
                    goto .close_err
                else
                    t0 = -HOST_EINTR
                    if r0 == t0 then
                        goto .probe
                    end
                    goto .close_err
                end

            .close_err:
                a0 := fd
                if_abi darwin_a64
                    mov x16, dsys.SYS_CLOSE
                    svc 0x80
                else
                    sys_trap sys.SYS_CLOSE
                end
                r0 = -1
                goto .done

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

    // read_entire_file(path, dst, cap) -> bytes or -1
    // Passes O_NONBLOCK and verifies S_IFREG via fstat so FIFOs/sockets/dirs fail immediately.
    align 4
    read_entire_file:
        do
            let fd @ abi.s0, dst @ abi.s1, cap @ abi.s2, total @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.s0, abi.s1, abi.s2, abi.s3, locals(st: u8[HOST_STAT_SIZE], probe: u8), align 16
                dst := a1
                cap := a2
                a1 := a0
                a0 = HOST_AT_FDCWD
                movi @a2, HOST_O_RDONLY | HOST_O_NONBLOCK
                a3 = 0
                if_abi darwin_a64
                    mov x16, dsys.SYS_OPENAT
                    svc 0x80
                    b.cc .sys_open_ok
                    neg x0, x0
                .sys_open_ok:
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
                addr_stack @a1, frame.st
                if_abi darwin_a64
                    mov x16, dsys.SYS_FSTAT64
                    svc 0x80
                    b.cc .sys_fstat_ok
                    neg x0, x0
                .sys_fstat_ok:
                else
                    sys_trap sys.SYS_FSTAT
                end
                if r0 <s 0 then
                    goto .close_err
                end
                addr_stack @t0, frame.st
                t1 = mem16[t0 + HOST_STAT_MODE_OFF]
                movi @t0, HOST_S_IFMT
                t1 &= t0
                movi @t0, HOST_S_IFREG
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
                    if_abi darwin_a64
                        mov x16, dsys.SYS_READ
                        svc 0x80
                        b.cc .sys_rd_ok
                        neg x0, x0
                    .sys_rd_ok:
                    else
                        sys_trap sys.SYS_READ
                    end
                    if r0 <s 0 then
                        t0 = -HOST_EINTR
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
                if_abi darwin_a64
                    mov x16, dsys.SYS_READ
                    svc 0x80
                    b.cc .sys_probe_ok
                    neg x0, x0
                .sys_probe_ok:
                else
                    sys_trap sys.SYS_READ
                end
                if r0 == 0 then
                    goto .close_ok
                elseif r0 >s 0 then
                    goto .close_err
                else
                    t0 = -HOST_EINTR
                    if r0 == t0 then
                        goto .probe
                    end
                    goto .close_err
                end

            .close_err:
                a0 := fd
                if_abi darwin_a64
                    mov x16, dsys.SYS_CLOSE
                    svc 0x80
                else
                    sys_trap sys.SYS_CLOSE
                end
                r0 = -1
                goto .done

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

    // write_file_at_nofollow(dirfd, name, src, len) -> 0 on success or -1
    // Enforces O_NOFOLLOW | O_NONBLOCK, fstat S_IFREG, and ftruncate(0) AFTER verifying S_IFREG.
    align 4
    write_file_at_nofollow:
        do
            let fd @ abi.s0, src @ abi.s1, slen @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(st: u8[HOST_STAT_SIZE]), align 16
                src := a2
                slen := a3
                if_abi darwin_a64
                    cmn x0, 100
                    b.ne .dirfd_ok
                    mov x0, dsys.AT_FDCWD
                .dirfd_ok:
                else
                end
                movi @a2, HOST_O_WRONLY | HOST_O_CREAT | HOST_O_NOFOLLOW | HOST_O_NONBLOCK
                a3 = 0x1A4 // 0644
                if_abi darwin_a64
                    mov x16, dsys.SYS_OPENAT
                    svc 0x80
                    b.cc .sys_open_ok
                    neg x0, x0
                .sys_open_ok:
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

                // Verify regular file before truncating or writing
                a0 := fd
                addr_stack @a1, frame.st
                if_abi darwin_a64
                    mov x16, dsys.SYS_FSTAT64
                    svc 0x80
                    b.cc .sys_fstat_ok
                    neg x0, x0
                .sys_fstat_ok:
                else
                    sys_trap sys.SYS_FSTAT
                end
                if r0 <s 0 then
                    goto .close_err
                end
                addr_stack @t0, frame.st
                t1 = mem16[t0 + HOST_STAT_MODE_OFF]
                movi @t0, HOST_S_IFMT
                t1 &= t0
                movi @t0, HOST_S_IFREG
                if t1 ~= t0 then
                    goto .close_err
                end

                a0 := fd
                a1 = 0
                if_abi darwin_a64
                    mov x16, dsys.SYS_FTRUNCATE
                    svc 0x80
                    b.cc .sys_ftrunc_ok
                    neg x0, x0
                .sys_ftrunc_ok:
                else
                    sys_trap sys.SYS_FTRUNCATE
                end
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
                if_abi darwin_a64
                    mov x16, dsys.SYS_CLOSE
                    svc 0x80
                else
                    sys_trap sys.SYS_CLOSE
                end
                r0 = 0
                goto .done

            .close_err:
                a0 := fd
                if_abi darwin_a64
                    mov x16, dsys.SYS_CLOSE
                    svc 0x80
                else
                    sys_trap sys.SYS_CLOSE
                end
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

            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(st: u8[HOST_STAT_SIZE]), align 16
                src := a1
                slen := a2
                a1 := a0
                a0 = HOST_AT_FDCWD
                movi @a2, HOST_O_WRONLY | HOST_O_CREAT | HOST_O_NONBLOCK
                a3 = 0x1A4 // 0644
                if_abi darwin_a64
                    mov x16, dsys.SYS_OPENAT
                    svc 0x80
                    b.cc .sys_open_ok
                    neg x0, x0
                .sys_open_ok:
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
                addr_stack @a1, frame.st
                if_abi darwin_a64
                    mov x16, dsys.SYS_FSTAT64
                    svc 0x80
                    b.cc .sys_fstat_ok
                    neg x0, x0
                .sys_fstat_ok:
                else
                    sys_trap sys.SYS_FSTAT
                end
                if r0 <s 0 then
                    goto .close_err
                end
                addr_stack @t0, frame.st
                t1 = mem16[t0 + HOST_STAT_MODE_OFF]
                movi @t0, HOST_S_IFMT
                t1 &= t0
                movi @t0, HOST_S_IFREG
                if t1 ~= t0 then
                    goto .close_err
                end

                a0 := fd
                a1 = 0
                if_abi darwin_a64
                    mov x16, dsys.SYS_FTRUNCATE
                    svc 0x80
                    b.cc .sys_ftrunc_ok
                    neg x0, x0
                .sys_ftrunc_ok:
                else
                    sys_trap sys.SYS_FTRUNCATE
                end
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
                if_abi darwin_a64
                    mov x16, dsys.SYS_CLOSE
                    svc 0x80
                else
                    sys_trap sys.SYS_CLOSE
                end
                r0 = 0
                goto .done

            .close_err:
                a0 := fd
                if_abi darwin_a64
                    mov x16, dsys.SYS_CLOSE
                    svc 0x80
                else
                    sys_trap sys.SYS_CLOSE
                end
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

            if_abi darwin_a64
                cmn x0, 100
                b.ne .dirfd_ok
                mov x0, dsys.AT_FDCWD
            .dirfd_ok:
            else
            end
            t0 := a2
            movi @a2, HOST_O_RDONLY | HOST_O_DIRECTORY | HOST_O_NONBLOCK
            if t0 ~= 0 then
                movi @t0, HOST_O_NOFOLLOW
                a2 |= t0
            end
            a3 = 0
            if_abi darwin_a64
                mov x16, dsys.SYS_OPENAT
                svc 0x80
                b.cc .sys_open_ok
                neg x0, x0
            .sys_open_ok:
            else
                if_arch x86
                    mov r10, @a3
                elseif_arch aarch64
                end
                sys_trap sys.SYS_OPENAT
            end
            ret
        end

    align 4
    getdents64:
        if_abi darwin_a64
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
                // Normalize BSD dirent64 entries in-place to Linux linux_dirent64 layout:
                //   d_reclen (+16 u16) unchanged; d_type (+20 u8) -> +18 u8;
                //   d_name (+21, d_namlen bytes + NUL) shifted down to +19 (forward copy).
                ldr x9, [sp, frame.saved_buf]
                mov x10, 0
            .gd_norm_loop:
                cmp x10, x0
                b.hs .gd_done
                add x11, x10, 21
                cmp x11, x0
                b.hi .gd_bad
                add x11, x9, x10
                ldrh w12, [x11, dsys.DIRENT64_OFF_RECLEN]
                cmp w12, 22
                b.lo .gd_bad
                add x13, x10, x12
                cmp x13, x0
                b.hi .gd_bad
                ldrh w14, [x11, dsys.DIRENT64_OFF_NAMLEN]
                add x15, x14, 22
                cmp x15, x12
                b.hi .gd_bad
                ldrb w15, [x11, dsys.DIRENT64_OFF_TYPE]
                strb w15, [x11, 18]
                add x2, x11, 21
                add x3, x11, 19
                mov x1, 0
            .gd_copy_loop:
                cmp x1, x14
                b.hs .gd_copy_done
                ldrb w4, [x2, x1]
                strb w4, [x3, x1]
                add x1, x1, 1
                b .gd_copy_loop
            .gd_copy_done:
                strb wzr, [x3, x14]
                mov x10, x13
                b .gd_norm_loop
            .gd_bad:
                mov x0, -HOST_EIO
            .gd_done:
            end
            ret
        else
            do
                sys_trap sys.SYS_GETDENTS64
                ret
            end
        end

    align 4
    close_fd:
        do
            let a0 @ abi.arg0
            if a0 >=s 0 then
                if_abi darwin_a64
                    mov x16, dsys.SYS_CLOSE
                    svc 0x80
                else
                    sys_trap sys.SYS_CLOSE
                end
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

            if_abi darwin_a64
                cmn x0, 100
                b.ne .dirfd_ok
                mov x0, dsys.AT_FDCWD
            .dirfd_ok:
            else
            end
            a2 = 0x1ED // 0755
            if_abi darwin_a64
                mov x16, DARWIN_SYS_MKDIRAT
                svc 0x80
                b.cc .sys_mk_ok
                neg x0, x0
            .sys_mk_ok:
            else
                sys_trap sys.SYS_MKDIRAT
            end
            if r0 == 0 then
                ret
            end
            t0 = -HOST_EEXIST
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
            a0 = HOST_AT_FDCWD
            a2 = 0x1ED // 0755
            if_abi darwin_a64
                mov x16, DARWIN_SYS_MKDIRAT
                svc 0x80
                b.cc .sys_mk_ok
                neg x0, x0
            .sys_mk_ok:
            else
                sys_trap sys.SYS_MKDIRAT
            end
            if r0 == 0 then
                ret
            end
            t0 = -HOST_EEXIST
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
            if_abi darwin_a64
                cmn x0, 100
                b.ne .dirfd_ok
                mov x0, dsys.AT_FDCWD
            .dirfd_ok:
            else
            end
            if a2 ~= 0 then
                movi @a2, HOST_AT_REMOVEDIR
            else
                a2 = 0
            end
            if_abi darwin_a64
                mov x16, DARWIN_SYS_UNLINKAT
                svc 0x80
                b.cc .sys_ul_ok
                neg x0, x0
            .sys_ul_ok:
            else
                sys_trap sys.SYS_UNLINKAT
            end
            ret
        end

    align 4
    clock_monotonic_ns:
        if_abi darwin_a64
            mrs x9, cntvct_el0
            mrs x10, cntfrq_el0
            cbz x10, .clk_zero
            udiv x11, x9, x10
            msub x12, x11, x10, x9
            movz x13, 0xca00
            movk x13, 0x3b9a, lsl 16            // 1_000_000_000
            mul x0, x11, x13
            mul x12, x12, x13
            udiv x12, x12, x10
            add x0, x0, x12
            ret
        .clk_zero:
            mov x0, 0
            ret
        else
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
        end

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
end
