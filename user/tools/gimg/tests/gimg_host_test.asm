// user/tools/gimg/tests/gimg_host_test.asm — Native Host Test Suite (`build/gimg_host_test`)
// Supports Linux (sysv_x64, aapcs64) ELF64 and macOS Apple Silicon (darwin_a64) Mach-O 64-bit.
// Build: ../sapphire/sapphire build --target <sysv_x64|aapcs64|darwin_a64> -I . -o build/gimg_host_test user/tools/gimg/tests/gimg_host_test.asm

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
import "user/tools/gimg/tests/test_core.asm" as tests

IN_CAP           = 16 * 1024 * 1024
OUT_CAP          = 16 * 1024 * 1024
SCRATCH_CAP      = 32 * 1024 * 1024
RGBA1_CAP        = 16 * 1024 * 1024
RGBA2_CAP        = 16 * 1024 * 1024
REF_CAP          = 16 * 1024 * 1024
ARENA_HDR_SIZE   = 0x4000
ARENA_TOTAL_SIZE = ARENA_HDR_SIZE + IN_CAP + OUT_CAP + SCRATCH_CAP + RGBA1_CAP + RGBA2_CAP + REF_CAP

if_abi darwin_a64
ehdr:
    emit mo_exe.hdr_minimal(entry=_start, base=ehdr, text_end=file_end, file_end=file_end, uuid0=0x676d6967, uuid1=0x74736574, uuid2=0x7261645f, uuid3=0x34366177)
else
ehdr:
    emit elf.elf64_wx_header(entry=_start, base=ehdr, rx_size=text_end - ehdr, rw_off=text_end - ehdr, rw_vaddr=text_end, rw_filesz=0, rw_memsz=mem_end - text_end)
end

align 4
_start:
if_abi darwin_a64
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
        let bufs @ abi.arg0, cur @ abi.arg1, t0 @ abi.t0
        cur := bufs
        movi @t0, ARENA_HDR_SIZE
        cur += t0
        mem64[bufs + tests.TestBuffers.in_buf] = cur
        movi @t0, IN_CAP
        mem64[bufs + tests.TestBuffers.in_cap] = t0
        cur += t0
        mem64[bufs + tests.TestBuffers.out_buf] = cur
        movi @t0, OUT_CAP
        mem64[bufs + tests.TestBuffers.out_cap] = t0
        cur += t0
        mem64[bufs + tests.TestBuffers.scratch_buf] = cur
        movi @t0, SCRATCH_CAP
        mem64[bufs + tests.TestBuffers.scratch_cap] = t0
        cur += t0
        mem64[bufs + tests.TestBuffers.rgba1_buf] = cur
        movi @t0, RGBA1_CAP
        mem64[bufs + tests.TestBuffers.rgba1_cap] = t0
        cur += t0
        mem64[bufs + tests.TestBuffers.rgba2_buf] = cur
        movi @t0, RGBA2_CAP
        mem64[bufs + tests.TestBuffers.rgba2_cap] = t0
        cur += t0
        mem64[bufs + tests.TestBuffers.ref_buf] = cur
        movi @t0, REF_CAP
        mem64[bufs + tests.TestBuffers.ref_cap] = t0
    end

    bl tests.run_all_tests
    b io.exit_process
.oom:
    mov x0, 1
    b io.exit_process
elseif_arch aarch64
    do
        let bufs @ abi.arg0, cur @ abi.arg1, t0 @ abi.t0
        addr @bufs, text_end
        cur := bufs
        movi @t0, 4096
        cur += t0
        mem64[bufs + tests.TestBuffers.in_buf] = cur
        movi @t0, IN_CAP
        mem64[bufs + tests.TestBuffers.in_cap] = t0
        cur += t0
        mem64[bufs + tests.TestBuffers.out_buf] = cur
        movi @t0, OUT_CAP
        mem64[bufs + tests.TestBuffers.out_cap] = t0
        cur += t0
        mem64[bufs + tests.TestBuffers.scratch_buf] = cur
        movi @t0, SCRATCH_CAP
        mem64[bufs + tests.TestBuffers.scratch_cap] = t0
        cur += t0
        mem64[bufs + tests.TestBuffers.rgba1_buf] = cur
        movi @t0, RGBA1_CAP
        mem64[bufs + tests.TestBuffers.rgba1_cap] = t0
        cur += t0
        mem64[bufs + tests.TestBuffers.rgba2_buf] = cur
        movi @t0, RGBA2_CAP
        mem64[bufs + tests.TestBuffers.rgba2_cap] = t0
        cur += t0
        mem64[bufs + tests.TestBuffers.ref_buf] = cur
        movi @t0, REF_CAP
        mem64[bufs + tests.TestBuffers.ref_cap] = t0
    end

    bl tests.run_all_tests
    b io.exit_process
else
    and rsp, -16
    lea rdi, [rip + test_bufs]
    lea rax, [rip + in_buf]
    mov qword [rdi + tests.TestBuffers.in_buf], rax
    mov qword [rdi + tests.TestBuffers.in_cap], IN_CAP
    lea rax, [rip + out_buf]
    mov qword [rdi + tests.TestBuffers.out_buf], rax
    mov qword [rdi + tests.TestBuffers.out_cap], OUT_CAP
    lea rax, [rip + scratch_buf]
    mov qword [rdi + tests.TestBuffers.scratch_buf], rax
    mov qword [rdi + tests.TestBuffers.scratch_cap], SCRATCH_CAP
    lea rax, [rip + rgba1_buf]
    mov qword [rdi + tests.TestBuffers.rgba1_buf], rax
    mov qword [rdi + tests.TestBuffers.rgba1_cap], RGBA1_CAP
    lea rax, [rip + rgba2_buf]
    mov qword [rdi + tests.TestBuffers.rgba2_buf], rax
    mov qword [rdi + tests.TestBuffers.rgba2_cap], RGBA2_CAP
    lea rax, [rip + ref_buf]
    mov qword [rdi + tests.TestBuffers.ref_buf], rax
    mov qword [rdi + tests.TestBuffers.ref_cap], REF_CAP

    call tests.run_all_tests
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
emit tests.text

align 8
emit deflate.rodata
emit png.rodata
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
out_buf     = in_buf + IN_CAP
scratch_buf = out_buf + OUT_CAP
rgba1_buf   = scratch_buf + SCRATCH_CAP
rgba2_buf   = rgba1_buf + RGBA1_CAP
ref_buf     = rgba2_buf + RGBA2_CAP
mem_end     = ref_buf + REF_CAP
end
