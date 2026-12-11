// user/tools/gcheck/tests/test_io.asm — Test-Only Multi-OS Fixture Helpers for gcheck_host_test
// 0 bytes emitted on import, contract-proven on sysv_x64, aapcs64 & darwin_a64.

if_abi darwin_a64
    import "std/abi/darwin.asm" as dsys
    DARWIN_SYS_MKFIFO    = 132
    DARWIN_SYS_UNLINKAT  = 472
    DARWIN_SYS_SYMLINKAT = 474
    DARWIN_SYS_MKDIRAT   = 475
    DARWIN_AT_REMOVEDIR  = 0x0080
    DARWIN_O_CLOEXEC     = 0x01000000
    DARWIN_EIO           = 5
    DARWIN_EEXIST        = 17
    OS_AT_FDCWD          = dsys.AT_FDCWD
    OS_AT_REMOVEDIR      = DARWIN_AT_REMOVEDIR
    OS_O_WRCREAT_CLOEXEC = dsys.O_WRCREAT | DARWIN_O_CLOEXEC
    OS_EIO               = DARWIN_EIO
    OS_EINTR             = dsys.EINTR
    OS_EEXIST            = DARWIN_EEXIST
else
    import "std/abi/linux.asm" as sys
    if_arch aarch64
        SYS_MKNODAT   = 33
        SYS_SYMLINKAT = 36
    elseif_arch x86
        SYS_MKNODAT   = 259
        SYS_SYMLINKAT = 266
    else
        assert 0
    end
    OS_AT_FDCWD          = sys.AT_FDCWD
    OS_AT_REMOVEDIR      = sys.AT_REMOVEDIR
    OS_O_WRCREAT_CLOEXEC = sys.O_WRCREAT | sys.O_CLOEXEC
    OS_EIO               = sys.EIO
    OS_EINTR             = sys.EINTR
    OS_EEXIST            = sys.EEXIST
end

S_IFIFO = 0x1000

// hydro: function mkdir_one(path: *const u8): i64
contract mkdir_one
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 32
    stack_net 0
end

// hydro: function write_file(path: *const u8, src: *const u8, len: u64): i64
contract write_file
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

// hydro: function symlink_one(target: *const u8, linkpath: *const u8): i64
contract symlink_one
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 32
    stack_net 0
end

// hydro: function mkfifo_one(path: *const u8): i64
contract mkfifo_one
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 32
    stack_net 0
end

// hydro: function unlink_one(path: *const u8): i64
contract unlink_one
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 32
    stack_net 0
end

// hydro: function rmdir_one(path: *const u8): i64
contract rmdir_one
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 32
    stack_net 0
end

region text, align=16

    align 4
    mkdir_one:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0
            a1 := a0
            a0 = OS_AT_FDCWD
            a2 = 0x1ED  // 0755
            if_abi darwin_a64
                mov x16, DARWIN_SYS_MKDIRAT
                svc 0x80
                b.cc .mk_ok
                neg x0, x0
            .mk_ok:
            else
                sys_trap sys.SYS_MKDIRAT
            end
            t0 = -OS_EEXIST
            if r0 == t0 then
                r0 = 0
            end
            ret
        end

    align 4
    write_file:
        do
            let fd @ abi.s0, cur @ abi.s1, rem @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.s0, abi.s1, abi.s2, align 16
                cur := a1
                rem := a2
                a1 := a0
                a0 = OS_AT_FDCWD
                movi @a2, OS_O_WRCREAT_CLOEXEC
                a3 = 0x1A4  // 0644
                if_abi darwin_a64
                    mov x16, dsys.SYS_OPENAT
                    svc 0x80
                    b.cc .wf_open_ok
                    neg x0, x0
                .wf_open_ok:
                else
                    if_arch x86
                        mov r10, @a3
                    elseif_arch aarch64
                    end
                    sys_trap sys.SYS_OPENAT
                end
                if r0 <s 0 then
                    goto .done
                end
                fd := r0
                while rem ~= 0 do
                    a0 := fd
                    a1 := cur
                    a2 := rem
                    if_abi darwin_a64
                        mov x16, dsys.SYS_WRITE
                        svc 0x80
                        b.cc .wf_wr_ok
                        neg x0, x0
                    .wf_wr_ok:
                    else
                        sys_trap sys.SYS_WRITE
                    end
                    if r0 >s 0 then
                        cur += r0
                        rem -= r0
                    elseif r0 == 0 then
                        r0 = -OS_EIO
                        goto .close_err
                    else
                        t0 = -OS_EINTR
                        if r0 ~= t0 then
                            goto .close_err
                        end
                    end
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
                cur := r0
                a0 := fd
                if_abi darwin_a64
                    mov x16, dsys.SYS_CLOSE
                    svc 0x80
                else
                    sys_trap sys.SYS_CLOSE
                end
                r0 := cur
            .done:
            end
            ret
        end

    align 4
    symlink_one:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            a2 := a1
            a1 = OS_AT_FDCWD
            if_abi darwin_a64
                mov x16, DARWIN_SYS_SYMLINKAT
                svc 0x80
                b.cc .sym_ok
                neg x0, x0
            .sym_ok:
            else
                sys_trap SYS_SYMLINKAT
            end
            ret
        end

    align 4
    mkfifo_one:
        if_abi darwin_a64
            // macOS XNU: mknod(2) requires root even for S_IFIFO; mkfifo(2) works unprivileged.
            mov x1, 0x180  // 0600
            mov x16, DARWIN_SYS_MKFIFO
            svc 0x80
            b.cc .fifo_ok
            neg x0, x0
        .fifo_ok:
            ret
        else
            do
                let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
                a1 := a0
                a0 = sys.AT_FDCWD
                movi @a2, S_IFIFO | 0x180  // S_IFIFO | 0600
                a3 = 0
                if_arch x86
                    mov r10, @a3
                elseif_arch aarch64
                end
                sys_trap SYS_MKNODAT
                ret
            end
        end

    align 4
    unlink_one:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            a1 := a0
            a0 = OS_AT_FDCWD
            a2 = 0
            if_abi darwin_a64
                mov x16, DARWIN_SYS_UNLINKAT
                svc 0x80
                b.cc .ul_ok
                neg x0, x0
            .ul_ok:
            else
                sys_trap sys.SYS_UNLINKAT
            end
            ret
        end

    align 4
    rmdir_one:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            a1 := a0
            a0 = OS_AT_FDCWD
            a2 = OS_AT_REMOVEDIR
            if_abi darwin_a64
                mov x16, DARWIN_SYS_UNLINKAT
                svc 0x80
                b.cc .rm_ok
                neg x0, x0
            .rm_ok:
            else
                sys_trap sys.SYS_UNLINKAT
            end
            ret
        end
end
