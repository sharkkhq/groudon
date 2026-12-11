// user/tools/pack/tests/pack_host_test.asm — Native Host Test Suite (`build/pack_host_test`)
// Supports Linux (sysv_x64, aapcs64) ELF64 and macOS Apple Silicon (darwin_a64) Mach-O 64-bit.
// Build: ../sapphire/sapphire build --target <sysv_x64|aapcs64|darwin_a64> -I . -o build/pack_host_test user/tools/pack/tests/pack_host_test.asm

if_abi darwin_a64
    org 0x100000000
    import "std/macho64_exe.asm" as mo_exe
    import "std/abi/darwin.asm" as dsys
else
    org 0x400000
    import "std/abi/elf64.asm" as elf
end
import "std/hash/crc32c.asm" as crc32c
import "std/enc/codec.asm" as codec
import "std/compress/deflate.asm" as deflate
import "std/gfx/png.asm" as png
import "std/gfx/blit.asm" as blit
import "std/toml.asm" as toml
import "exe/exe.asm" as sgex
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color
import "user/lib/gfx/surface.asm" as surface
import "user/lib/gfx/blur_shadow.asm" as effects
import "user/lib/gfx/font.asm" as font
import "user/vex/vector.asm" as vec
import "user/lib/milotic/types.asm" as mtypes
import "user/lib/milotic/uiml.asm" as muiml
import "user/lib/milotic/css.asm" as mcss
import "user/tools/pack/core/grd1.asm" as grd1
import "user/tools/pack/core/gex_bridge.asm" as gexb
import "user/tools/pack/core/app_bundle.asm" as bundle
import "user/tools/pack/cli/host_io.asm" as io
import "user/tools/pack/cli/cli_core.asm" as cli
import "user/tools/pack/tests/test_core.asm" as tests

IN_CAP           = 16 * 1024 * 1024
OUT_CAP          = 16 * 1024 * 1024
OUT2_CAP         = 16 * 1024 * 1024
SCRATCH_CAP      = 4 * 1024 * 1024
POOL_CAP         = 16 * 1024 * 1024
MEMBERS_BYTES    = 32768
WALK_BYTES       = 32768
ARENA_HDR_SIZE   = 0x4000
ARENA_TOTAL_SIZE = ARENA_HDR_SIZE + MEMBERS_BYTES + WALK_BYTES + IN_CAP + OUT_CAP + OUT2_CAP + SCRATCH_CAP + POOL_CAP

if_abi darwin_a64
ehdr:
    emit mo_exe.hdr_minimal(entry=_start, base=ehdr, text_end=file_end, file_end=file_end, uuid0=0x6b636170, uuid1=0x74736574, uuid2=0x7261645f, uuid3=0x34366177)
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
        mem64[bufs + tests.TestBuffers.members_buf] = cur
        movi @t0, grd1.MAX_MEMBERS
        mem64[bufs + tests.TestBuffers.members_cap] = t0
        movi @t0, MEMBERS_BYTES
        cur += t0
        mem64[bufs + tests.TestBuffers.walk_buf] = cur
        movi @t0, cli.WALK_CAP
        mem64[bufs + tests.TestBuffers.walk_cap] = t0
        movi @t0, WALK_BYTES
        cur += t0
        mem64[bufs + tests.TestBuffers.in_buf] = cur
        movi @t0, IN_CAP
        mem64[bufs + tests.TestBuffers.in_cap] = t0
        cur += t0
        mem64[bufs + tests.TestBuffers.out_buf] = cur
        movi @t0, OUT_CAP
        mem64[bufs + tests.TestBuffers.out_cap] = t0
        cur += t0
        mem64[bufs + tests.TestBuffers.out2_buf] = cur
        movi @t0, OUT2_CAP
        mem64[bufs + tests.TestBuffers.out2_cap] = t0
        cur += t0
        mem64[bufs + tests.TestBuffers.scratch_buf] = cur
        movi @t0, SCRATCH_CAP
        mem64[bufs + tests.TestBuffers.scratch_cap] = t0
        cur += t0
        mem64[bufs + tests.TestBuffers.pool_buf] = cur
        movi @t0, POOL_CAP
        mem64[bufs + tests.TestBuffers.pool_cap] = t0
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
        mem64[bufs + tests.TestBuffers.members_buf] = cur
        movi @t0, grd1.MAX_MEMBERS
        mem64[bufs + tests.TestBuffers.members_cap] = t0
        movi @t0, MEMBERS_BYTES
        cur += t0
        mem64[bufs + tests.TestBuffers.walk_buf] = cur
        movi @t0, cli.WALK_CAP
        mem64[bufs + tests.TestBuffers.walk_cap] = t0
        movi @t0, WALK_BYTES
        cur += t0
        mem64[bufs + tests.TestBuffers.in_buf] = cur
        movi @t0, IN_CAP
        mem64[bufs + tests.TestBuffers.in_cap] = t0
        cur += t0
        mem64[bufs + tests.TestBuffers.out_buf] = cur
        movi @t0, OUT_CAP
        mem64[bufs + tests.TestBuffers.out_cap] = t0
        cur += t0
        mem64[bufs + tests.TestBuffers.out2_buf] = cur
        movi @t0, OUT2_CAP
        mem64[bufs + tests.TestBuffers.out2_cap] = t0
        cur += t0
        mem64[bufs + tests.TestBuffers.scratch_buf] = cur
        movi @t0, SCRATCH_CAP
        mem64[bufs + tests.TestBuffers.scratch_cap] = t0
        cur += t0
        mem64[bufs + tests.TestBuffers.pool_buf] = cur
        movi @t0, POOL_CAP
        mem64[bufs + tests.TestBuffers.pool_cap] = t0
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
    lea rax, [rip + out2_buf]
    mov qword [rdi + tests.TestBuffers.out2_buf], rax
    mov qword [rdi + tests.TestBuffers.out2_cap], OUT2_CAP
    lea rax, [rip + scratch_buf]
    mov qword [rdi + tests.TestBuffers.scratch_buf], rax
    mov qword [rdi + tests.TestBuffers.scratch_cap], SCRATCH_CAP
    lea rax, [rip + pool_buf]
    mov qword [rdi + tests.TestBuffers.pool_buf], rax
    mov qword [rdi + tests.TestBuffers.pool_cap], POOL_CAP
    lea rax, [rip + members_buf]
    mov qword [rdi + tests.TestBuffers.members_buf], rax
    mov qword [rdi + tests.TestBuffers.members_cap], grd1.MAX_MEMBERS
    lea rax, [rip + walk_buf]
    mov qword [rdi + tests.TestBuffers.walk_buf], rax
    mov qword [rdi + tests.TestBuffers.walk_cap], cli.WALK_CAP

    call tests.run_all_tests
    mov rdi, rax
    call io.exit_process
end

// ============================================================================
// Emitted Freestanding Code & Read-Only Data
// ============================================================================

emit crc32c.text
emit codec.text
emit deflate.text
emit png.text
emit blit.text
emit toml.text
emit sgex.text
emit math.text
emit color.text
emit surface.text
emit effects.text
emit font.text
emit vec.text
emit mtypes.text
emit muiml.text
emit mcss.text
emit grd1.text
emit gexb.text
emit bundle.text
emit io.text
emit cli.text
emit tests.text

align 8
emit crc32c.rodata
emit codec.rodata
emit deflate.rodata
emit png.rodata
emit math.rodata
emit color.rodata
emit vec.rodata
emit mtypes.rodata
emit muiml.rodata
emit mcss.rodata
emit bundle.rodata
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
members_buf = test_bufs + 4096
walk_buf    = members_buf + MEMBERS_BYTES
in_buf      = walk_buf + WALK_BYTES
out_buf     = in_buf + IN_CAP
out2_buf    = out_buf + OUT_CAP
scratch_buf = out2_buf + OUT2_CAP
pool_buf    = scratch_buf + SCRATCH_CAP
mem_end     = pool_buf + POOL_CAP
end
