// user/tools/gcheck/tests/gcheck_host_test.asm — Native Host Test Suite (`build/gcheck_host_test`)
// Supports Linux (sysv_x64, aapcs64) ELF64 and macOS Apple Silicon (darwin_a64) Mach-O 64-bit.
// Build: ../sapphire/sapphire build --target <sysv_x64|aapcs64|darwin_a64> -I . -o build/gcheck_host_test user/tools/gcheck/tests/gcheck_host_test.asm

if_abi darwin_a64
    org 0x100000000
    import "std/macho64_exe.asm" as mo_exe
    import "std/abi/darwin.asm" as dsys
else
    org 0x400000
    import "std/abi/elf64.asm" as elf
end
import "std/hash/crc32c.asm" as crc32c
import "user/tools/gcheck/core/check_bins.asm" as bins
import "user/tools/gcheck/core/lint_and_g1.asm" as lg1
import "user/tools/gcheck/cli/host_io.asm" as io
import "user/tools/gcheck/cli/cli_core.asm" as cli
import "user/tools/gcheck/tests/test_io.asm" as tio
import "user/tools/gcheck/tests/test_core.asm" as tests

IN_CAP            = 16 * 1024 * 1024
IN2_CAP           = 16 * 1024 * 1024
SCRATCH_CAP       = 4 * 1024 * 1024
DARWIN_ARENA_HDR  = 0x4000
DARWIN_ARENA_SIZE = DARWIN_ARENA_HDR + IN_CAP + IN2_CAP + SCRATCH_CAP

if_abi darwin_a64
ehdr:
    emit mo_exe.hdr_minimal(entry=_start, base=ehdr, text_end=file_end, file_end=file_end, uuid0=0x63686367, uuid1=0x74736574, uuid2=0x7261645f, uuid3=0x34366177)
else
ehdr:
    emit elf.elf64_wx_header(entry=_start, base=ehdr, rx_size=text_end - ehdr, rw_off=text_end - ehdr, rw_vaddr=text_end, rw_filesz=0, rw_memsz=mem_end - text_end)
end

align 4
_start:
if_abi darwin_a64
    // Darwin LC_MAIN entry: x0 = argc, x1 = argv, x2 = envp
    mov x21, x2

    mov x0, 0
    movi x1, DARWIN_ARENA_SIZE
    mov x2, dsys.PROT_READ | dsys.PROT_WRITE
    mov x3, dsys.MAP_PRIV_ANON
    mov x4, -1
    mov x5, 0
    mov x16, dsys.SYS_MMAP
    svc 0x80
    b.cs .oom

    // Populate CliBuffers at base of zeroed mmap arena (x0)
    add x3, x0, DARWIN_ARENA_HDR
    str x3, [x0, cli.CliBuffers.in_buf]
    movi x4, IN_CAP
    str x4, [x0, cli.CliBuffers.in_cap]
    add x3, x3, x4
    str x3, [x0, cli.CliBuffers.in2_buf]
    movi x4, IN2_CAP
    str x4, [x0, cli.CliBuffers.in2_cap]
    add x3, x3, x4
    str x3, [x0, cli.CliBuffers.scratch_buf]
    movi x4, SCRATCH_CAP
    str x4, [x0, cli.CliBuffers.scratch_cap]
    str x21, [x0, cli.CliBuffers.envp]

    bl tests.run_all_tests
    b io.exit_process
.oom:
    mov x0, 1
    b io.exit_process
elseif_arch aarch64
    // Linux AArch64 initial stack: [sp] = argc, [sp+8] = argv[0], ..., [sp+8+argc*8] = NULL, envp = next
    ldr x1, [sp]
    add x2, sp, 8
    add x3, x2, x1, lsl 3
    add x3, x3, 8

    movi x0, test_bufs
    movi x4, in_buf
    str x4, [x0, cli.CliBuffers.in_buf]
    movi x4, IN_CAP
    str x4, [x0, cli.CliBuffers.in_cap]
    movi x4, in2_buf
    str x4, [x0, cli.CliBuffers.in2_buf]
    movi x4, IN2_CAP
    str x4, [x0, cli.CliBuffers.in2_cap]
    movi x4, scratch_buf
    str x4, [x0, cli.CliBuffers.scratch_buf]
    movi x4, SCRATCH_CAP
    str x4, [x0, cli.CliBuffers.scratch_cap]
    str x3, [x0, cli.CliBuffers.envp]

    bl tests.run_all_tests
    b io.exit_process
else
    mov rdi, qword [rsp]
    lea rsi, [rsp + 8]
    lea rcx, [rsi + rdi * 8 + 8]
    and rsp, -16

    lea rdi, [rip + test_bufs]
    lea rax, [rip + in_buf]
    mov qword [rdi + cli.CliBuffers.in_buf], rax
    mov qword [rdi + cli.CliBuffers.in_cap], IN_CAP
    lea rax, [rip + in2_buf]
    mov qword [rdi + cli.CliBuffers.in2_buf], rax
    mov qword [rdi + cli.CliBuffers.in2_cap], IN2_CAP
    lea rax, [rip + scratch_buf]
    mov qword [rdi + cli.CliBuffers.scratch_buf], rax
    mov qword [rdi + cli.CliBuffers.scratch_cap], SCRATCH_CAP
    mov qword [rdi + cli.CliBuffers.envp], rcx

    call tests.run_all_tests
    mov rdi, rax
    call io.exit_process
end

// ============================================================================
// Emitted Freestanding Code & Read-Only Data
// ============================================================================

emit crc32c.text
emit bins.text
emit lg1.text
emit io.text
emit cli.text
emit tio.text
emit tests.text

align 8
emit crc32c.rodata
emit bins.rodata
emit lg1.rodata
emit cli.rodata
emit tests.rodata

if_abi darwin_a64
align 0x4000
file_end:
else
align 4096
text_end:

// ============================================================================
// BSS (RW, nobits — demand-paged lazily by Linux)
// ============================================================================

test_bufs   = text_end
in_buf      = test_bufs + 4096
in2_buf     = in_buf + IN_CAP
scratch_buf = in2_buf + IN2_CAP
mem_end     = scratch_buf + SCRATCH_CAP
end
