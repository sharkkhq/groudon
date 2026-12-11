// user/tools/gimg/cli/gimg_host.asm — Standalone Host CLI Executable (`build/gimg-tool`)
// Supports Linux (sysv_x64, aapcs64) ELF64 and macOS Apple Silicon (darwin_a64) Mach-O 64-bit.
// Build: ../sapphire/sapphire build --target <sysv_x64|aapcs64|darwin_a64> -I . -o build/gimg-tool user/tools/gimg/cli/gimg_host.asm

if_abi darwin_a64
    org 0x100000000
    import "std/macho64_exe.asm" as mo_exe
    import "std/abi/darwin.asm" as dsys
else
    org 0x400000
    import "std/abi/elf64.asm" as elf
end
import "std/compress/deflate.asm" as deflate
import "std/gfx/png.asm" as png
import "std/gfx/qoi.asm" as qoi
import "user/lib/gfx/jpeg.asm" as jpeg
import "user/tools/gimg/core/image_ops.asm" as img
import "user/tools/gimg/cli/host_io.asm" as io
import "user/tools/gimg/cli/cli_core.asm" as cli

IN_CAP           = 32 * 1024 * 1024         // 32 MiB max input image file
OUT_CAP          = 96 * 1024 * 1024         // 96 MiB max encoded output (covers worst-case 4096x4096 QOI/PNG)
SCRATCH_CAP      = 168 * 1024 * 1024        // 168 MiB scratch (64 MiB RGBA8 + 104 MiB codec scratch for up to 32 MiB 4096x4096 PNG)
ARENA_HDR_SIZE   = 0x4000                   // 16 KiB header page holding CliBuffers
ARENA_TOTAL_SIZE = ARENA_HDR_SIZE + IN_CAP + OUT_CAP + SCRATCH_CAP

if_abi darwin_a64
ehdr:
    emit mo_exe.hdr_minimal(entry=_start, base=ehdr, text_end=file_end, file_end=file_end, uuid0=0x676d6967, uuid1=0x6c6f6f74, uuid2=0x7261645f, uuid3=0x34366177)
else
ehdr:
    emit elf.elf64_wx_header(entry=_start, base=ehdr, rx_size=text_end - ehdr, rw_off=text_end - ehdr, rw_vaddr=text_end, rw_filesz=0, rw_memsz=mem_end - text_end)
end

align 4
_start:
if_abi darwin_a64
    // macOS ARM64 LC_MAIN entry: x0 = argc, x1 = argv
    mov x19, x0
    mov x20, x1

    mov x0, 0
    movz x1, (ARENA_TOTAL_SIZE & 0xffff)
    movk x1, ((ARENA_TOTAL_SIZE >> 16) & 0xffff), lsl 16
    mov x2, dsys.PROT_READ | dsys.PROT_WRITE
    mov x3, dsys.MAP_PRIV_ANON
    mov x4, -1
    mov x5, 0
    mov x16, dsys.SYS_MMAP
    svc 0x80
    b.cs .oom

    do
        let base @ abi.ret0, bufs @ abi.arg2, cur @ abi.arg3, t0 @ abi.t0
        bufs := base
        cur := bufs
        movi @t0, ARENA_HDR_SIZE
        cur += t0
        mem64[bufs + cli.CliBuffers.in_buf] = cur
        movi @t0, IN_CAP
        mem64[bufs + cli.CliBuffers.in_cap] = t0
        cur += t0
        mem64[bufs + cli.CliBuffers.out_buf] = cur
        movi @t0, OUT_CAP
        mem64[bufs + cli.CliBuffers.out_cap] = t0
        cur += t0
        mem64[bufs + cli.CliBuffers.scratch_buf] = cur
        movi @t0, SCRATCH_CAP
        mem64[bufs + cli.CliBuffers.scratch_cap] = t0
    end

    mov x0, x19
    mov x1, x20
    bl cli.run_cli
    b io.exit_process
.oom:
    mov x0, 1
    b io.exit_process
elseif_arch aarch64
    // Linux AArch64 initial stack: [sp] = argc, [sp+8] = argv[0]
    ldr x19, [sp]
    add x20, sp, 8

    do
        let bufs @ abi.arg2, cur @ abi.arg3, t0 @ abi.t0
        addr @bufs, text_end
        cur := bufs
        movi @t0, 4096
        cur += t0
        mem64[bufs + cli.CliBuffers.in_buf] = cur
        movi @t0, IN_CAP
        mem64[bufs + cli.CliBuffers.in_cap] = t0
        cur += t0
        mem64[bufs + cli.CliBuffers.out_buf] = cur
        movi @t0, OUT_CAP
        mem64[bufs + cli.CliBuffers.out_cap] = t0
        cur += t0
        mem64[bufs + cli.CliBuffers.scratch_buf] = cur
        movi @t0, SCRATCH_CAP
        mem64[bufs + cli.CliBuffers.scratch_cap] = t0
    end

    mov x0, x19
    mov x1, x20
    bl cli.run_cli
    b io.exit_process
else
    // Linux x86_64 initial stack: [rsp] = argc, [rsp+8] = argv[0], rsp is 16-byte aligned
    mov rdi, qword [rsp]
    lea rsi, [rsp + 8]
    and rsp, -16

    lea rdx, [rip + cli_bufs]
    lea rax, [rip + in_buf]
    mov qword [rdx + cli.CliBuffers.in_buf], rax
    mov qword [rdx + cli.CliBuffers.in_cap], IN_CAP
    lea rax, [rip + out_buf]
    mov qword [rdx + cli.CliBuffers.out_buf], rax
    mov qword [rdx + cli.CliBuffers.out_cap], OUT_CAP
    lea rax, [rip + scratch_buf]
    mov qword [rdx + cli.CliBuffers.scratch_buf], rax
    mov qword [rdx + cli.CliBuffers.scratch_cap], SCRATCH_CAP

    call cli.run_cli
    mov rdi, rax
    call io.exit_process
end

// ============================================================================
// Emitted Freestanding Code & Read-Only Data
// ============================================================================

emit deflate.text
emit png.text
emit qoi.text
emit jpeg.text
emit img.text
emit io.text
emit cli.text

align 8
emit deflate.rodata
emit png.rodata
emit cli.rodata

if_abi darwin_a64
align 0x4000
file_end:
else
align 4096
text_end:

// ============================================================================
// BSS (RW, nobits — demand-paged lazily by Linux)
// ============================================================================

cli_bufs    = text_end
in_buf      = cli_bufs + 4096
out_buf     = in_buf + IN_CAP
scratch_buf = out_buf + OUT_CAP
mem_end     = scratch_buf + SCRATCH_CAP
end
