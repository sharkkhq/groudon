// user/tools/gpack/tests/gpack_host_test.asm — Native Linux x86_64 Host Test Suite (`build/gpack_host_test`)
// Build: .kyogre-pinned/kyogre build --target sysv_x64 -I . -o build/gpack_host_test user/tools/gpack/tests/gpack_host_test.asm

org 0x400000

import "std/abi/elf64.asm" as elf
import "std/hash/crc32c.asm" as crc32c
import "std/enc/codec.asm" as codec
import "std/compress/deflate.asm" as deflate
import "std/gfx/png.asm" as png
import "std/gfx/blit.asm" as blit
import "std/toml.asm" as toml
import "std/gex.asm" as sgex
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color
import "user/lib/gfx/surface.asm" as surface
import "user/lib/gfx/blur_shadow.asm" as effects
import "user/lib/gfx/font.asm" as font
import "user/vex/vector.asm" as vec
import "user/lib/milotic/types.asm" as mtypes
import "user/lib/milotic/uiml.asm" as muiml
import "user/lib/milotic/css.asm" as mcss
import "user/tools/gpack/core/grd1.asm" as grd1
import "user/tools/gpack/core/gex_bridge.asm" as gexb
import "user/tools/gpack/core/app_bundle.asm" as bundle
import "user/tools/gpack/cli/host_io.asm" as io
import "user/tools/gpack/cli/cli_core.asm" as cli
import "user/tools/gpack/tests/test_core.asm" as tests

IN_CAP      = 16 * 1024 * 1024
OUT_CAP     = 16 * 1024 * 1024
OUT2_CAP    = 16 * 1024 * 1024
SCRATCH_CAP = 4 * 1024 * 1024
POOL_CAP    = 16 * 1024 * 1024

ehdr:
    emit elf.elf64_wx_header(entry=_start, base=ehdr, rx_size=text_end - ehdr, rw_off=text_end - ehdr, rw_vaddr=text_end, rw_filesz=0, rw_memsz=mem_end - text_end)

_start:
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

align 4096
text_end:

// ============================================================================
// BSS (RW, nobits — demand-paged lazily by Linux)
// ============================================================================

test_bufs   = text_end
members_buf = test_bufs + 4096
walk_buf    = members_buf + 32768
in_buf      = walk_buf + 32768
out_buf     = in_buf + IN_CAP
out2_buf    = out_buf + OUT_CAP
scratch_buf = out2_buf + OUT2_CAP
pool_buf    = scratch_buf + SCRATCH_CAP
mem_end     = pool_buf + POOL_CAP
