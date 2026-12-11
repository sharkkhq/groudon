// user/tools/pack/cli/pack_host.asm — Standalone Host CLI Executable (`build/pack-tool`)
// Zero libc, zero Python, strict W^X ELF64 (Linux sysv_x64/aapcs64) & Mach-O 64-bit (macOS darwin_a64).
// Build: ../sapphire/sapphire build --target <sysv_x64|aapcs64|darwin_a64> -I . -o build/pack-tool user/tools/pack/cli/pack_host.asm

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

IN_CAP           = 64 * 1024 * 1024
OUT_CAP          = 64 * 1024 * 1024
SCRATCH_CAP      = 4 * 1024 * 1024
POOL_CAP         = 64 * 1024 * 1024
MEMBERS_BYTES    = 32768
WALK_BYTES       = 32768
ARENA_HDR_SIZE   = 0x4000
ARENA_TOTAL_SIZE = ARENA_HDR_SIZE + MEMBERS_BYTES + WALK_BYTES + IN_CAP + OUT_CAP + SCRATCH_CAP + POOL_CAP

if_abi darwin_a64
ehdr:
    emit mo_exe.hdr_minimal(entry=_start, base=ehdr, text_end=file_end, file_end=file_end, uuid0=0x6b636170, uuid1=0x6c6f6f74, uuid2=0x7261645f, uuid3=0x34366177)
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
        mem64[bufs + cli.CliBuffers.members_buf] = cur
        movi @t0, grd1.MAX_MEMBERS
        mem64[bufs + cli.CliBuffers.members_cap] = t0
        movi @t0, MEMBERS_BYTES
        cur += t0
        mem64[bufs + cli.CliBuffers.walk_buf] = cur
        movi @t0, cli.WALK_CAP
        mem64[bufs + cli.CliBuffers.walk_cap] = t0
        movi @t0, WALK_BYTES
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
        cur += t0
        mem64[bufs + cli.CliBuffers.pool_buf] = cur
        movi @t0, POOL_CAP
        mem64[bufs + cli.CliBuffers.pool_cap] = t0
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
        mem64[bufs + cli.CliBuffers.members_buf] = cur
        movi @t0, grd1.MAX_MEMBERS
        mem64[bufs + cli.CliBuffers.members_cap] = t0
        movi @t0, MEMBERS_BYTES
        cur += t0
        mem64[bufs + cli.CliBuffers.walk_buf] = cur
        movi @t0, cli.WALK_CAP
        mem64[bufs + cli.CliBuffers.walk_cap] = t0
        movi @t0, WALK_BYTES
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
        cur += t0
        mem64[bufs + cli.CliBuffers.pool_buf] = cur
        movi @t0, POOL_CAP
        mem64[bufs + cli.CliBuffers.pool_cap] = t0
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
    lea rax, [rip + pool_buf]
    mov qword [rdx + cli.CliBuffers.pool_buf], rax
    mov qword [rdx + cli.CliBuffers.pool_cap], POOL_CAP
    lea rax, [rip + members_buf]
    mov qword [rdx + cli.CliBuffers.members_buf], rax
    mov qword [rdx + cli.CliBuffers.members_cap], grd1.MAX_MEMBERS
    lea rax, [rip + walk_buf]
    mov qword [rdx + cli.CliBuffers.walk_buf], rax
    mov qword [rdx + cli.CliBuffers.walk_cap], cli.WALK_CAP

    call cli.run_cli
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
members_buf = cli_bufs + 4096
walk_buf    = members_buf + MEMBERS_BYTES
in_buf      = walk_buf + WALK_BYTES
out_buf     = in_buf + IN_CAP
scratch_buf = out_buf + OUT_CAP
pool_buf    = scratch_buf + SCRATCH_CAP
mem_end     = pool_buf + POOL_CAP
end
