// user/tests/font_host_test.asm — Native Linux x86_64 Host Verification Suite for GLYF v2 (user/lib/gfx/font.asm)
// Build: .kyogre-pinned/kyogre build --target sysv_x64 -I . -o build/font_host_test user/tests/font_host_test.asm
// Run:   ./build/font_host_test

org 0x400000

import "std/abi/elf64.asm" as elf
import "std/hash/crc32c.asm" as crc32c
import "std/gfx/blit.asm" as blit
import "std/compress/deflate.asm" as deflate
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color
import "user/lib/gfx/font.asm" as font
import "user/tests/host_harness.asm" as harness

CANVAS_W    = 512
CANVAS_H    = 256
CANVAS_PX   = CANVAS_W * CANVAS_H
PACK_CAP    = 2 * 1024 * 1024
CACHE_CAP   = 2 * 1024 * 1024
GUARD_WORDS = 1024
GUARD_MAGIC = 0xDEADBEEF

ehdr:
    emit elf.elf64_wx_header(entry=_start, base=ehdr, rx_size=text_end - ehdr, rw_off=text_end - ehdr, rw_vaddr=text_end, rw_filesz=0, rw_memsz=mem_end - text_end)

// ============================================================================
// Test Runner & Canvas Helpers
// ============================================================================

// record_pass(rdi=name, rsi=name_len)
record_pass:
    inc qword [rip + n_pass]
    jmp harness.report_pass

// record_fail(rdi=name, rsi=name_len)
record_fail:
    inc qword [rip + n_fail]
    jmp harness.report_fail

// clear_canvas(edi=argb32)
clear_canvas:
    lea rsi, [rip + canvas_buf]
    mov ecx, CANVAS_PX
.loop:
    mov dword [rsi], edi
    add rsi, 4
    dec rcx
    jnz .loop
    ret

// init_canvas_surf() -> 512x160 full clip
init_canvas_surf:
    lea rdi, [rip + canvas_surf]
    lea rsi, [rip + canvas_buf]
    mov edx, CANVAS_W
    mov ecx, CANVAS_H
    mov r8d, CANVAS_W
    call blit.surface_init
    ret

// fill_guards() -> fill guard_top and guard_bot with GUARD_MAGIC
fill_guards:
    lea rsi, [rip + guard_top]
    mov ecx, GUARD_WORDS
    mov eax, GUARD_MAGIC
.top:
    mov dword [rsi], eax
    add rsi, 4
    dec rcx
    jnz .top
    lea rsi, [rip + guard_bot]
    mov ecx, GUARD_WORDS
.bot:
    mov dword [rsi], eax
    add rsi, 4
    dec rcx
    jnz .bot
    ret

// check_guards() -> eax=1 if untouched, 0 if corrupted
check_guards:
    lea rsi, [rip + guard_top]
    mov ecx, GUARD_WORDS
    mov edx, GUARD_MAGIC
.top:
    cmp dword [rsi], edx
    jne .bad
    add rsi, 4
    dec rcx
    jnz .top
    lea rsi, [rip + guard_bot]
    mov ecx, GUARD_WORDS
.bot:
    cmp dword [rsi], edx
    jne .bad
    add rsi, 4
    dec rcx
    jnz .bot
    mov eax, 1
    ret
.bad:
    xor eax, eax
    ret

// copy_mem(rdi=dst, rsi=src, rdx=len)
copy_mem:
    test rdx, rdx
    jz .done
.lp:
    mov al, byte [rsi]
    mov byte [rdi], al
    inc rsi
    inc rdi
    dec rdx
    jnz .lp
.done:
    ret

// mem_eq(rdi=a, rsi=b, rdx=len) -> eax=1 if equal, 0 else
mem_eq:
    test rdx, rdx
    jz .eq
.lp:
    mov al, byte [rdi]
    cmp al, byte [rsi]
    jne .ne
    inc rdi
    inc rsi
    dec rdx
    jnz .lp
.eq:
    mov eax, 1
    ret
.ne:
    xor eax, eax
    ret

// rehash_mut_pack(rdi=pack_ptr, rsi=pack_len) -> recompute & store valid Castagnoli CRC32C at +16
rehash_mut_pack:
    push rbx
    mov rbx, rdi
    mov dword [rbx + 16], 0
    call crc32c.hash
    mov dword [rbx + 16], eax
    pop rbx
    ret

// count_canvas_pixels(edi=bg_argb, esi=fg_argb)
// Writes: cnt_full (exact fg count), cnt_aa (intermediate AA count), cnt_nongray (R!=B count)
count_canvas_pixels:
    push rbx
    push r12
    push r13
    xor r8d, r8d                // full
    xor r9d, r9d                // aa
    xor r10d, r10d              // non_gray
    lea rbx, [rip + canvas_buf]
    mov ecx, CANVAS_PX
.lp:
    mov eax, dword [rbx]
    cmp eax, edi
    je .next
    cmp eax, esi
    jne .is_aa
    inc r8d
    jmp .next
.is_aa:
    inc r9d
    mov r12d, eax
    shr r12d, 16
    and r12d, 0xFF              // R
    mov r13d, eax
    and r13d, 0xFF              // B
    cmp r12d, r13d
    je .next
    inc r10d
.next:
    add rbx, 4
    dec rcx
    jnz .lp
    mov dword [rip + cnt_full], r8d
    mov dword [rip + cnt_aa], r9d
    mov dword [rip + cnt_nongray], r10d
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Test 1: font.init GLYF v2 validation + CRC32C cross-check + negative tests
// ============================================================================

test_init_validation:
    push rbx
    push r12

    // 1a. Cross-check embedded fixture CRC32C against std/hash/crc32c.asm
    lea rdi, [rip + mut_pack_buf]
    lea rsi, [rip + glyf2_primary_pack]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    call copy_mem
    lea rbx, [rip + mut_pack_buf]
    mov r12d, dword [rbx + 16]          // stored CRC32C
    mov dword [rbx + 16], 0
    mov rdi, rbx
    mov rsi, glyf2_primary_pack_end - glyf2_primary_pack
    call crc32c.hash
    cmp eax, r12d
    jne .fail

    // 1b. Reject null service
    xor edi, edi
    lea rsi, [rip + glyf2_primary_pack]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    lea rcx, [rip + cache_buf]
    mov r8d, CACHE_CAP
    call font.init
    cmp rax, font.ERR_INVALID_ARG
    jne .fail

    // 1c. Reject too-small cache
    lea rdi, [rip + font_svc]
    lea rsi, [rip + glyf2_primary_pack]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    lea rcx, [rip + cache_buf]
    mov r8d, 4096
    call font.init
    cmp rax, font.ERR_CACHE_TOO_SMALL
    jne .fail

    // 1d. Reject truncated pack (16 bytes & len-64)
    lea rdi, [rip + font_svc]
    lea rsi, [rip + glyf2_primary_pack]
    mov edx, 16
    lea rcx, [rip + cache_buf]
    mov r8d, CACHE_CAP
    call font.init
    cmp rax, font.ERR_BAD_PACK
    jne .fail

    lea rdi, [rip + font_svc]
    lea rsi, [rip + glyf2_primary_pack]
    mov rdx, (glyf2_primary_pack_end - glyf2_primary_pack) - 64
    lea rcx, [rip + cache_buf]
    mov r8d, CACHE_CAP
    call font.init
    cmp rax, font.ERR_BAD_PACK
    jne .fail

    // 1e. Reject corrupted magic byte ('G' -> 'X')
    lea rdi, [rip + mut_pack_buf]
    lea rsi, [rip + glyf2_primary_pack]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    call copy_mem
    mov byte [rip + mut_pack_buf], 0x58
    lea rdi, [rip + font_svc]
    lea rsi, [rip + mut_pack_buf]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    lea rcx, [rip + cache_buf]
    mov r8d, CACHE_CAP
    call font.init
    cmp rax, font.ERR_BAD_PACK
    jne .fail

    // 1f. Reject legacy version 1 (clean break!)
    lea rdi, [rip + mut_pack_buf]
    lea rsi, [rip + glyf2_primary_pack]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    call copy_mem
    mov word [rip + mut_pack_buf + 4], 1
    lea rdi, [rip + font_svc]
    lea rsi, [rip + mut_pack_buf]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    lea rcx, [rip + cache_buf]
    mov r8d, CACHE_CAP
    call font.init
    cmp rax, font.ERR_BAD_PACK
    jne .fail

    // 1g. Reject bad CRC32C (1-bit flip in string table with PACK_FLAG_HAS_CRC set!)
    lea rdi, [rip + mut_pack_buf]
    lea rsi, [rip + glyf2_primary_pack]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    call copy_mem
    xor byte [rip + mut_pack_buf + 80], 0x01
    lea rdi, [rip + font_svc]
    lea rsi, [rip + mut_pack_buf]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    lea rcx, [rip + cache_buf]
    mov r8d, CACHE_CAP
    call font.init
    cmp rax, font.ERR_BAD_PACK
    jne .fail

    // 1h. Reject OOB section offset (face 0 cmap_off > face_len, with CRC cleared so structural check catches it!)
    lea rdi, [rip + mut_pack_buf]
    lea rsi, [rip + glyf2_primary_pack]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    call copy_mem
    mov dword [rip + mut_pack_buf + 8], 0       // clear PACK_FLAG_HAS_CRC
    mov dword [rip + mut_pack_buf + 0x70 + 52], 0xFFFF0000
    lea rdi, [rip + font_svc]
    lea rsi, [rip + mut_pack_buf]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    lea rcx, [rip + cache_buf]
    mov r8d, CACHE_CAP
    call font.init
    cmp rax, font.ERR_BAD_PACK
    jne .fail

    // 1i. Valid GLYF v2 primary fixture must succeed (OK = 0)
    lea rdi, [rip + font_svc]
    lea rsi, [rip + glyf2_primary_pack]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    lea rcx, [rip + cache_buf]
    mov r8d, CACHE_CAP
    call font.init
    test rax, rax
    jnz .fail

    // Verify 2 faces loaded, valid=1, cc_ptr == color.contrast_lut_ptr()
    lea rbx, [rip + font_svc]
    cmp dword [rbx + font.Service.valid], 1
    jne .fail
    cmp dword [rbx + font.Service.num_faces], 2
    jne .fail
    call color.contrast_lut_ptr
    cmp qword [rbx + font.Service.cc_ptr], rax
    jne .fail

    lea rdi, [rip + tn_init]
    mov rsi, tn_init_e - tn_init
    call record_pass
    pop r12
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_init]
    mov rsi, tn_init_e - tn_init
    call record_fail
    pop r12
    pop rbx
    ret

// ============================================================================
// Test 2: font.line_metrics, font.face_info, font.resolve_face
// ============================================================================

test_metrics_info_resolve:
    push rbx
    push r12
    push r13
    push r14

    // 2a. line_metrics on both faces at 13pt, 16pt, 48pt
    xor ebx, ebx
.face_loop:
    cmp ebx, 2
    jae .check_invalid_face

    lea rdi, [rip + font_svc]
    mov esi, ebx
    mov edx, 13 * 64
    lea rcx, [rip + line_met]
    call font.line_metrics
    test rax, rax
    jnz .fail
    lea r12, [rip + line_met]
    mov r13d, dword [r12 + font.LineMetrics.ascent_px]
    cmp r13d, 0
    jle .fail
    mov eax, dword [r12 + font.LineMetrics.line_h_px]
    cmp eax, r13d
    jle .fail
    mov eax, dword [r12 + font.LineMetrics.mono_adv]
    cmp eax, 4
    jl .fail

    lea rdi, [rip + font_svc]
    mov esi, ebx
    mov edx, 16 * 64
    lea rcx, [rip + line_met]
    call font.line_metrics
    test rax, rax
    jnz .fail
    mov r14d, dword [r12 + font.LineMetrics.ascent_px]
    cmp r14d, r13d
    jle .fail

    lea rdi, [rip + font_svc]
    mov esi, ebx
    mov edx, 48 * 64
    lea rcx, [rip + line_met]
    call font.line_metrics
    test rax, rax
    jnz .fail
    mov eax, dword [r12 + font.LineMetrics.ascent_px]
    cmp eax, r14d
    jle .fail

    inc ebx
    jmp .face_loop

.check_invalid_face:
    // Out-of-range face (2) must return ERR_INVALID_FACE
    lea rdi, [rip + font_svc]
    mov esi, 2
    mov edx, 16 * 64
    lea rcx, [rip + line_met]
    call font.line_metrics
    cmp rax, font.ERR_INVALID_FACE
    jne .fail

    // 2b. face_info on Face 0 ("TestSans" / "Regular" / "MIT", role=0, wt=400, kf=1, upem=1000, gcnt=11)
    lea rdi, [rip + font_svc]
    xor esi, esi
    lea rdx, [rip + face_inf]
    call font.face_info
    test rax, rax
    jnz .fail

    lea rbx, [rip + face_inf]
    cmp dword [rbx + font.FaceInfo.family_len], 8
    jne .fail
    mov rdi, qword [rbx + font.FaceInfo.family_ptr]
    lea rsi, [rip + exp_fam0]
    mov edx, 8
    call mem_eq
    test eax, eax
    jz .fail

    cmp dword [rbx + font.FaceInfo.style_len], 7
    jne .fail
    mov rdi, qword [rbx + font.FaceInfo.style_ptr]
    lea rsi, [rip + exp_sty0]
    mov edx, 7
    call mem_eq
    test eax, eax
    jz .fail

    cmp dword [rbx + font.FaceInfo.license_len], 3
    jne .fail
    mov rdi, qword [rbx + font.FaceInfo.license_ptr]
    lea rsi, [rip + exp_lic]
    mov edx, 3
    call mem_eq
    test eax, eax
    jz .fail

    cmp dword [rbx + font.FaceInfo.role], font.ROLE_SANS
    jne .fail
    cmp dword [rbx + font.FaceInfo.slant], font.SLANT_UPRIGHT
    jne .fail
    cmp dword [rbx + font.FaceInfo.weight], 400
    jne .fail
    cmp dword [rbx + font.FaceInfo.kern_format], font.KERN_CLASS_MATRIX
    jne .fail
    cmp dword [rbx + font.FaceInfo.upem], 1000
    jne .fail
    cmp dword [rbx + font.FaceInfo.glyph_count], 11
    jne .fail

    // face_info on Face 1 ("TestMono" / "Bold", role=2, wt=700, kf=2, gcnt=9)
    lea rdi, [rip + font_svc]
    mov esi, 1
    lea rdx, [rip + face_inf]
    call font.face_info
    test rax, rax
    jnz .fail
    cmp dword [rbx + font.FaceInfo.role], font.ROLE_MONO
    jne .fail
    cmp dword [rbx + font.FaceInfo.weight], 700
    jne .fail
    cmp dword [rbx + font.FaceInfo.kern_format], font.KERN_SORTED_PAIRS
    jne .fail
    cmp dword [rbx + font.FaceInfo.glyph_count], 9
    jne .fail

    // face_info rejects invalid face
    lea rdi, [rip + font_svc]
    mov esi, 5
    lea rdx, [rip + face_inf]
    call font.face_info
    cmp rax, font.ERR_INVALID_FACE
    jne .fail

    // 2c. resolve_face deterministic nearest-weight matching
    lea rdi, [rip + font_svc]
    mov esi, font.ROLE_SANS
    mov edx, 400
    mov ecx, font.SLANT_UPRIGHT
    call font.resolve_face
    cmp eax, 0
    jne .fail

    lea rdi, [rip + font_svc]
    mov esi, font.ROLE_MONO
    mov edx, 400
    mov ecx, font.SLANT_UPRIGHT
    call font.resolve_face
    cmp eax, 1
    jne .fail

    lea rdi, [rip + font_svc]
    mov esi, font.ROLE_MONO
    mov edx, 700
    mov ecx, font.SLANT_ITALIC
    call font.resolve_face
    cmp eax, 1                  // matches ROLE_MONO upright over ROLE_SANS
    jne .fail

    lea rdi, [rip + tn_metrics]
    mov rsi, tn_metrics_e - tn_metrics
    call record_pass
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_metrics]
    mov rsi, tn_metrics_e - tn_metrics
    call record_fail
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Test 3: font.measure_text (KERN_CLASS_MATRIX, KERN_SORTED_PAIRS, UTF-8 runs, MONO_GRID)
// ============================================================================

test_measure_text:
    push rbx
    push r12
    push r13

    // 3a. Face 0 (KERN_CLASS_MATRIX): "AV" kerning (-120 fu) vs FLAG_NO_KERN
    lea rbx, [rip + draw_params]
    mov dword [rbx + font.DrawParams.face], 0
    mov dword [rbx + font.DrawParams.ppem_q6], 16 * 64
    mov dword [rbx + font.DrawParams.x_q6], 0
    mov dword [rbx + font.DrawParams.base_y], 0
    mov dword [rbx + font.DrawParams.fg_argb], 0xFF000000
    mov dword [rbx + font.DrawParams.flags], 0
    mov dword [rbx + font.DrawParams.cell_w], 0
    mov dword [rbx + font.DrawParams._pad], 0

    lea rdi, [rip + font_svc]
    mov rsi, rbx
    lea rdx, [rip + str_A]
    mov ecx, 1
    call font.measure_text
    mov r12d, eax
    cmp r12d, 0
    jle .fail

    lea rdi, [rip + font_svc]
    mov rsi, rbx
    lea rdx, [rip + str_V]
    mov ecx, 1
    call font.measure_text
    cmp eax, 0
    jle .fail
    add r12d, eax

    lea rdi, [rip + font_svc]
    mov rsi, rbx
    lea rdx, [rip + str_AV]
    mov ecx, 2
    call font.measure_text
    mov r13d, eax
    cmp r13d, 0
    jle .fail
    cmp r13d, r12d
    jge .fail                   // kerned MUST be strictly smaller!

    mov dword [rbx + font.DrawParams.flags], font.FLAG_NO_KERN
    lea rdi, [rip + font_svc]
    mov rsi, rbx
    lea rdx, [rip + str_AV]
    mov ecx, 2
    call font.measure_text
    cmp eax, r13d
    jle .fail
    sub eax, r12d
    cmp eax, -1
    jl .fail
    cmp eax, 1
    jg .fail

    // 3b. Face 1 (KERN_SORTED_PAIRS): "AV" (-80 fu) and "VA" (-60 fu)
    mov dword [rbx + font.DrawParams.face], 1
    mov dword [rbx + font.DrawParams.flags], font.FLAG_NO_KERN
    lea rdi, [rip + font_svc]
    mov rsi, rbx
    lea rdx, [rip + str_AV]
    mov ecx, 2
    call font.measure_text
    mov r12d, eax               // unkerned "AV" (1200 fu)

    mov dword [rbx + font.DrawParams.flags], 0
    lea rdi, [rip + font_svc]
    mov rsi, rbx
    lea rdx, [rip + str_AV]
    mov ecx, 2
    call font.measure_text
    mov r13d, eax               // kerned "AV" (1120 fu)
    cmp r13d, r12d
    jge .fail

    lea rdi, [rip + font_svc]
    mov rsi, rbx
    lea rdx, [rip + str_VA]
    mov ecx, 2
    call font.measure_text      // kerned "VA" (1140 fu): r13d < eax < r12d
    cmp eax, r13d
    jle .fail
    cmp eax, r12d
    jge .fail

    // Monospace equal-width on Face 1: measure("iii") == measure("WWW")
    mov dword [rbx + font.DrawParams.flags], font.FLAG_NO_KERN
    lea rdi, [rip + font_svc]
    mov rsi, rbx
    lea rdx, [rip + str_iii]
    mov ecx, 3
    call font.measure_text
    mov r12d, eax
    cmp r12d, 0
    jle .fail

    lea rdi, [rip + font_svc]
    mov rsi, rbx
    lea rdx, [rip + str_WWW]
    mov ecx, 3
    call font.measure_text
    cmp eax, r12d
    jne .fail

    // 3c. UTF-8 non-ASCII CodepointRuns on Face 0: "× •" (U+00D7 + ' ' + U+2022 = 650+300+460 = 1410 fu)
    mov dword [rbx + font.DrawParams.face], 0
    mov dword [rbx + font.DrawParams.flags], 0
    lea rdi, [rip + font_svc]
    mov rsi, rbx
    lea rdx, [rip + str_utf8_runs]
    mov ecx, str_utf8_runs_e - str_utf8_runs
    call font.measure_text
    // 1410/1000 * 16*64 = 1443 q6 (~22.5 px)
    cmp eax, 20 * 64
    jle .fail
    cmp eax, 25 * 64
    jge .fail

    // 3d. FLAG_MONO_GRID: 3 chars * cell_w(12) * 64 = 2304
    mov dword [rbx + font.DrawParams.flags], font.FLAG_MONO_GRID
    mov dword [rbx + font.DrawParams.cell_w], 12
    lea rdi, [rip + font_svc]
    mov rsi, rbx
    lea rdx, [rip + str_iii]
    mov ecx, 3
    call font.measure_text
    cmp eax, 3 * 12 * 64
    jne .fail

    lea rdi, [rip + tn_measure]
    mov rsi, tn_measure_e - tn_measure
    call record_pass
    pop r13
    pop r12
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_measure]
    mov rsi, tn_measure_e - tn_measure
    call record_fail
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Test 4: Outline-only rasterization at 13pt, 16pt, 48pt, 72pt + implied midpoints + cache
// ============================================================================

test_draw_outline_all_sizes:
    push rbx
    push r12
    push r13

    lea rdi, [rip + font_svc]
    call font.reset_cache

    // 4a. 13pt dark-on-light grayscale AA (curved 'O' & '•' exercise implied midpoints + on-the-fly normals!)
    mov edi, 0xFFF5F5F5
    call clear_canvas
    call init_canvas_surf

    lea rbx, [rip + draw_params]
    mov dword [rbx + font.DrawParams.face], 0
    mov dword [rbx + font.DrawParams.ppem_q6], 13 * 64
    mov dword [rbx + font.DrawParams.x_q6], 12 * 64
    mov dword [rbx + font.DrawParams.base_y], 40
    mov dword [rbx + font.DrawParams.fg_argb], 0xFF1A1A1A
    mov dword [rbx + font.DrawParams.flags], 0
    mov dword [rbx + font.DrawParams.cell_w], 0

    lea rdi, [rip + font_svc]
    mov rsi, rbx
    lea rdx, [rip + str_sample]
    mov ecx, str_sample_e - str_sample
    call font.measure_text
    mov r12d, eax
    add r12d, 12 * 64

    lea rdi, [rip + font_svc]
    lea rsi, [rip + canvas_surf]
    mov rdx, rbx
    lea rcx, [rip + str_sample]
    mov r8d, str_sample_e - str_sample
    call font.draw_text
    cmp eax, r12d
    jne .fail

    mov edi, 0xFFF5F5F5
    mov esi, 0xFF1A1A1A
    call count_canvas_pixels
    cmp dword [rip + cnt_full], 40
    jb .fail
    cmp dword [rip + cnt_aa], 40
    jb .fail
    cmp dword [rip + cnt_nongray], 0
    jne .fail

    // Verify stats: outline_rasts > 0, msdf_rasts == 0
    lea rdi, [rip + font_svc]
    lea rsi, [rip + font_stats]
    call font.stats
    lea r12, [rip + font_stats]
    cmp dword [r12 + font.Stats.outline_rasts], 0
    je .fail
    cmp dword [r12 + font.Stats.msdf_rasts], 0
    jne .fail
    mov r13d, dword [r12 + font.Stats.hits]

    // Second identical draw -> MUST hit coverage cache!
    lea rdi, [rip + font_svc]
    lea rsi, [rip + canvas_surf]
    mov rdx, rbx
    lea rcx, [rip + str_sample]
    mov r8d, str_sample_e - str_sample
    call font.draw_text

    lea rdi, [rip + font_svc]
    lea rsi, [rip + font_stats]
    call font.stats
    mov eax, dword [r12 + font.Stats.hits]
    cmp eax, r13d
    jbe .fail

    // 4b. 16pt light-on-dark grayscale AA
    mov edi, 0xFF1E1E1E
    call clear_canvas
    mov dword [rbx + font.DrawParams.ppem_q6], 16 * 64
    mov dword [rbx + font.DrawParams.fg_argb], 0xFFF0F0F0
    lea rdi, [rip + font_svc]
    lea rsi, [rip + canvas_surf]
    mov rdx, rbx
    lea rcx, [rip + str_sample]
    mov r8d, str_sample_e - str_sample
    call font.draw_text
    mov edi, 0xFF1E1E1E
    mov esi, 0xFFF0F0F0
    call count_canvas_pixels
    cmp dword [rip + cnt_full], 60
    jb .fail
    cmp dword [rip + cnt_aa], 50
    jb .fail
    cmp dword [rip + cnt_nongray], 0
    jne .fail

    // 4c. 48pt display size with msdf_len == 0 (outline-only!)
    mov edi, 0xFFFFFFFF
    call clear_canvas
    mov dword [rbx + font.DrawParams.ppem_q6], 48 * 64
    mov dword [rbx + font.DrawParams.x_q6], 16 * 64
    mov dword [rbx + font.DrawParams.base_y], 80
    mov dword [rbx + font.DrawParams.fg_argb], 0xFF101010
    lea rdi, [rip + font_svc]
    lea rsi, [rip + canvas_surf]
    mov rdx, rbx
    lea rcx, [rip + str_AVO]
    mov r8d, 3
    call font.draw_text
    mov edi, 0xFFFFFFFF
    mov esi, 0xFF101010
    call count_canvas_pixels
    cmp dword [rip + cnt_full], 400
    jb .fail
    cmp dword [rip + cnt_aa], 100
    jb .fail
    cmp dword [rip + cnt_nongray], 0
    jne .fail

    // 4d. 72pt display size with msdf_len == 0 (outline-only, crisp large typography!)
    mov edi, 0xFFFFFFFF
    call clear_canvas
    mov dword [rbx + font.DrawParams.ppem_q6], 72 * 64
    mov dword [rbx + font.DrawParams.x_q6], 16 * 64
    mov dword [rbx + font.DrawParams.base_y], 110
    lea rdi, [rip + font_svc]
    lea rsi, [rip + canvas_surf]
    mov rdx, rbx
    lea rcx, [rip + str_AVO]
    mov r8d, 3
    call font.draw_text
    mov edi, 0xFFFFFFFF
    mov esi, 0xFF101010
    call count_canvas_pixels
    cmp dword [rip + cnt_full], 1200
    jb .fail
    cmp dword [rip + cnt_aa], 200
    jb .fail

    // Confirm msdf_rasts is STILL 0 (all sizes rendered via outlines!)
    lea rdi, [rip + font_svc]
    lea rsi, [rip + font_stats]
    call font.stats
    cmp dword [r12 + font.Stats.msdf_rasts], 0
    jne .fail

    // 4e. Verify 96pt display glyph works even with MIN_CACHE_BYTES (exercises band striping!)
    lea rdi, [rip + small_svc]
    lea rsi, [rip + glyf2_primary_pack]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    lea rcx, [rip + small_cache]
    mov r8d, font.MIN_CACHE_BYTES
    call font.init
    test rax, rax
    jnz .fail

    mov edi, 0xFFFFFFFF
    call clear_canvas
    mov dword [rbx + font.DrawParams.ppem_q6], 96 * 64
    mov dword [rbx + font.DrawParams.x_q6], 16 * 64
    mov dword [rbx + font.DrawParams.base_y], 120
    lea rdi, [rip + small_svc]
    lea rsi, [rip + canvas_surf]
    mov rdx, rbx
    lea rcx, [rip + str_AVO]
    mov r8d, 3
    call font.draw_text
    mov edi, 0xFFFFFFFF
    mov esi, 0xFF101010
    call count_canvas_pixels
    cmp dword [rip + cnt_full], 2000
    jb .fail

    lea rdi, [rip + tn_outline]
    mov rsi, tn_outline_e - tn_outline
    call record_pass
    pop r13
    pop r12
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_outline]
    mov rsi, tn_outline_e - tn_outline
    call record_fail
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Test 5: Opt-in 3x RGB LCD subpixel AA (FLAG_LCD_RGB)
// ============================================================================

test_draw_lcd_rgb:
    push rbx

    mov edi, 0xFFFFFFFF
    call clear_canvas
    call init_canvas_surf

    lea rbx, [rip + draw_params]
    mov dword [rbx + font.DrawParams.face], 0
    mov dword [rbx + font.DrawParams.ppem_q6], 14 * 64
    mov dword [rbx + font.DrawParams.x_q6], 16 * 64
    mov dword [rbx + font.DrawParams.base_y], 48
    mov dword [rbx + font.DrawParams.fg_argb], 0xFF111111
    mov dword [rbx + font.DrawParams.flags], font.FLAG_LCD_RGB
    mov dword [rbx + font.DrawParams.cell_w], 0

    lea rdi, [rip + font_svc]
    lea rsi, [rip + canvas_surf]
    mov rdx, rbx
    lea rcx, [rip + str_sample]
    mov r8d, str_sample_e - str_sample
    call font.draw_text
    cmp eax, 16 * 64
    jle .fail

    mov edi, 0xFFFFFFFF
    mov esi, 0xFF111111
    call count_canvas_pixels
    cmp dword [rip + cnt_full], 30
    jb .fail
    cmp dword [rip + cnt_aa], 40
    jb .fail
    cmp dword [rip + cnt_nongray], 20
    jb .fail

    lea rdi, [rip + tn_lcd]
    mov rsi, tn_lcd_e - tn_lcd
    call record_pass
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_lcd]
    mov rsi, tn_lcd_e - tn_lcd
    call record_fail
    pop rbx
    ret

// ============================================================================
// Test 6: font.set_fallback transparent .notdef fallback (mixed upem 1000 + 2048!)
// ============================================================================

test_set_fallback:
    push rbx
    push r12

    // 6a. Before fallback: U+2713 '✓' is missing in primary Face 0 (.notdef has empty outline!)
    mov edi, 0xFFFFFFFF
    call clear_canvas
    call init_canvas_surf

    lea rbx, [rip + draw_params]
    mov dword [rbx + font.DrawParams.face], 0
    mov dword [rbx + font.DrawParams.ppem_q6], 20 * 64
    mov dword [rbx + font.DrawParams.x_q6], 16 * 64
    mov dword [rbx + font.DrawParams.base_y], 50
    mov dword [rbx + font.DrawParams.fg_argb], 0xFF111111
    mov dword [rbx + font.DrawParams.flags], 0
    mov dword [rbx + font.DrawParams.cell_w], 0

    lea rdi, [rip + font_svc]
    mov rsi, rbx
    lea rdx, [rip + str_check]
    mov ecx, str_check_e - str_check
    call font.measure_text
    mov r12d, eax               // primary .notdef advance (500/1000 * 20*64 = 640)

    lea rdi, [rip + font_svc]
    lea rsi, [rip + canvas_surf]
    mov rdx, rbx
    lea rcx, [rip + str_check]
    mov r8d, str_check_e - str_check
    call font.draw_text

    mov edi, 0xFFFFFFFF
    mov esi, 0xFF111111
    call count_canvas_pixels
    cmp dword [rip + cnt_full], 0
    jne .fail                   // missing glyph had empty .notdef -> 0 pixels drawn!

    // 6b. Reject corrupted fallback pack atomically (must not break primary pack!)
    lea rdi, [rip + mut_pack_buf]
    lea rsi, [rip + glyf2_fallback_pack]
    mov rdx, glyf2_fallback_pack_end - glyf2_fallback_pack
    call copy_mem
    xor byte [rip + mut_pack_buf + 64], 0x80
    lea rdi, [rip + font_svc]
    lea rsi, [rip + mut_pack_buf]
    mov rdx, glyf2_fallback_pack_end - glyf2_fallback_pack
    call font.set_fallback
    cmp rax, font.ERR_BAD_PACK
    jne .fail

    // 6c. Attach valid 2048-upem fallback pack containing U+2713 '✓' & U+2318 '⌘'
    lea rdi, [rip + font_svc]
    lea rsi, [rip + glyf2_fallback_pack]
    mov rdx, glyf2_fallback_pack_end - glyf2_fallback_pack
    call font.set_fallback
    test rax, rax
    jnz .fail

    // Measure '✓' now -> fallback advance (1600/2048 -> ~781/1000 * 20*64 ~= 1000 > 640!)
    lea rdi, [rip + font_svc]
    mov rsi, rbx
    lea rdx, [rip + str_check]
    mov ecx, str_check_e - str_check
    call font.measure_text
    cmp eax, r12d
    jle .fail

    // Draw "A✓⌘" -> renders primary 'A' + fallback '✓' + fallback '⌘' cleanly!
    mov edi, 0xFFFFFFFF
    call clear_canvas
    lea rdi, [rip + font_svc]
    lea rsi, [rip + canvas_surf]
    mov rdx, rbx
    lea rcx, [rip + str_A_check_cmd]
    mov r8d, str_A_check_cmd_e - str_A_check_cmd
    call font.draw_text

    mov edi, 0xFFFFFFFF
    mov esi, 0xFF111111
    call count_canvas_pixels
    cmp dword [rip + cnt_full], 150
    jb .fail

    // Also draw ONLY '✓' and verify fallback glyph renders non-zero pixels!
    mov edi, 0xFFFFFFFF
    call clear_canvas
    lea rdi, [rip + font_svc]
    lea rsi, [rip + canvas_surf]
    mov rdx, rbx
    lea rcx, [rip + str_check]
    mov r8d, str_check_e - str_check
    call font.draw_text

    mov edi, 0xFFFFFFFF
    mov esi, 0xFF111111
    call count_canvas_pixels
    cmp dword [rip + cnt_full], 50
    jb .fail

    // 6d. Detach fallback cleanly (0, 0)
    lea rdi, [rip + font_svc]
    xor esi, esi
    xor edx, edx
    call font.set_fallback
    test rax, rax
    jnz .fail

    lea rdi, [rip + tn_fallback]
    mov rsi, tn_fallback_e - tn_fallback
    call record_pass
    pop r12
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_fallback]
    mov rsi, tn_fallback_e - tn_fallback
    call record_fail
    pop r12
    pop rbx
    ret

// ============================================================================
// Test 7: Clipping & out-of-bounds safety (negative coords, overflow, tight clip)
// ============================================================================

test_clipping_safety:
    push rbx
    push r12
    push r13

    call fill_guards
    mov edi, 0xFF334455
    call clear_canvas
    call init_canvas_surf

    lea rbx, [rip + draw_params]
    mov dword [rbx + font.DrawParams.face], 0
    mov dword [rbx + font.DrawParams.ppem_q6], 48 * 64
    mov dword [rbx + font.DrawParams.fg_argb], 0xFFFFFFFF
    mov dword [rbx + font.DrawParams.flags], 0
    mov dword [rbx + font.DrawParams.cell_w], 0

    // 7a. Top-left negative coordinates
    mov dword [rbx + font.DrawParams.x_q6], -30 * 64
    mov dword [rbx + font.DrawParams.base_y], 12
    lea rdi, [rip + font_svc]
    lea rsi, [rip + canvas_surf]
    mov rdx, rbx
    lea rcx, [rip + str_AVO]
    mov r8d, 3
    call font.draw_text

    // 7b. Bottom-right overflow coordinates
    mov dword [rbx + font.DrawParams.x_q6], (CANVAS_W - 24) * 64
    mov dword [rbx + font.DrawParams.base_y], CANVAS_H + 10
    lea rdi, [rip + font_svc]
    lea rsi, [rip + canvas_surf]
    mov rdx, rbx
    lea rcx, [rip + str_AVO]
    mov r8d, 3
    call font.draw_text

    // 7c. Negative coordinates in LCD RGB mode
    mov dword [rbx + font.DrawParams.ppem_q6], 14 * 64
    mov dword [rbx + font.DrawParams.x_q6], -12 * 64
    mov dword [rbx + font.DrawParams.base_y], 4
    mov dword [rbx + font.DrawParams.flags], font.FLAG_LCD_RGB
    lea rdi, [rip + font_svc]
    lea rsi, [rip + canvas_surf]
    mov rdx, rbx
    lea rcx, [rip + str_sample]
    mov r8d, str_sample_e - str_sample
    call font.draw_text

    call check_guards
    test eax, eax
    jz .fail

    // 7d. Strict sub-rect clip: [32, 128) x [32, 64)
    mov edi, 0xFF223344
    call clear_canvas
    lea rdi, [rip + canvas_surf]
    mov esi, 32
    mov edx, 32
    mov ecx, 128
    mov r8d, 64
    call blit.set_clip

    mov dword [rbx + font.DrawParams.ppem_q6], 20 * 64
    mov dword [rbx + font.DrawParams.x_q6], 0
    mov dword [rbx + font.DrawParams.base_y], 54
    mov dword [rbx + font.DrawParams.flags], 0
    lea rdi, [rip + font_svc]
    lea rsi, [rip + canvas_surf]
    mov rdx, rbx
    lea rcx, [rip + str_sample]
    mov r8d, str_sample_e - str_sample
    call font.draw_text

    xor r12d, r12d
    xor r13d, r13d
    lea rbx, [rip + canvas_buf]
.clip_y:
    cmp r12d, CANVAS_H
    jae .clip_done
    xor ecx, ecx
.clip_x:
    cmp ecx, CANVAS_W
    jae .clip_next_y
    mov eax, dword [rbx]
    add rbx, 4

    cmp ecx, 32
    jb .must_bg
    cmp ecx, 128
    jae .must_bg
    cmp r12d, 32
    jb .must_bg
    cmp r12d, 64
    jae .must_bg
    cmp eax, 0xFF223344
    je .clip_next_x
    inc r13d
    jmp .clip_next_x
.must_bg:
    cmp eax, 0xFF223344
    jne .fail
.clip_next_x:
    inc ecx
    jmp .clip_x
.clip_next_y:
    inc r12d
    jmp .clip_y

.clip_done:
    cmp r13d, 20
    jb .fail
    call check_guards
    test eax, eax
    jz .fail

    lea rdi, [rip + tn_clip]
    mov rsi, tn_clip_e - tn_clip
    call record_pass
    pop r13
    pop r12
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_clip]
    mov rsi, tn_clip_e - tn_clip
    call record_fail
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Test 8: Integration test against assets/emerald/fonts/fonts.glyf (5-face Inter+RobotoMono)
// ============================================================================

test_real_glyf2_pack:
    push rbx
    push r12
    push r13

    lea rdi, [rip + s_opt_pack_path]
    lea rsi, [rip + disk_pack_buf]
    mov edx, PACK_CAP
    call harness.read_entire_file
    test rax, rax
    jle .skip
    mov r12, rax

    // Init real 5-face GLYF v2 pack (with full Castagnoli CRC32C verification!)
    lea rdi, [rip + font_svc]
    lea rsi, [rip + disk_pack_buf]
    mov rdx, r12
    lea rcx, [rip + cache_buf]
    mov r8d, CACHE_CAP
    call font.init
    test rax, rax
    jnz .fail

    lea rbx, [rip + font_svc]
    cmp dword [rbx + font.Service.num_faces], 5
    jne .fail

    // resolve_face: Sans 600 -> 2, Mono 400 -> 4
    lea rdi, [rip + font_svc]
    mov esi, font.ROLE_SANS
    mov edx, 600
    mov ecx, font.SLANT_UPRIGHT
    call font.resolve_face
    cmp eax, font.FACE_SANS_SEMIBOLD
    jne .fail

    lea rdi, [rip + font_svc]
    mov esi, font.ROLE_MONO
    mov edx, 400
    mov ecx, font.SLANT_UPRIGHT
    call font.resolve_face
    cmp eax, font.FACE_MONO_REGULAR
    jne .fail

    // GPOS kerning "AV" < "A" + "V" on Inter Regular (face 0)
    lea rbx, [rip + draw_params]
    mov dword [rbx + font.DrawParams.face], font.FACE_SANS_REGULAR
    mov dword [rbx + font.DrawParams.ppem_q6], 16 * 64
    mov dword [rbx + font.DrawParams.x_q6], 0
    mov dword [rbx + font.DrawParams.base_y], 0
    mov dword [rbx + font.DrawParams.fg_argb], 0xFF101010
    mov dword [rbx + font.DrawParams.flags], 0
    mov dword [rbx + font.DrawParams.cell_w], 0

    lea rdi, [rip + font_svc]
    mov rsi, rbx
    lea rdx, [rip + str_A]
    mov ecx, 1
    call font.measure_text
    mov r13d, eax
    lea rdi, [rip + font_svc]
    mov rsi, rbx
    lea rdx, [rip + str_V]
    mov ecx, 1
    call font.measure_text
    add r13d, eax
    lea rdi, [rip + font_svc]
    mov rsi, rbx
    lea rdx, [rip + str_AV]
    mov ecx, 2
    call font.measure_text
    cmp eax, r13d
    jge .fail

    // Draw real Inter Bold at 72pt (msdf_len == 0 -> exact outlines!)
    mov edi, 0xFFFFFFFF
    call clear_canvas
    call init_canvas_surf
    mov dword [rbx + font.DrawParams.face], font.FACE_SANS_BOLD
    mov dword [rbx + font.DrawParams.ppem_q6], 72 * 64
    mov dword [rbx + font.DrawParams.x_q6], 12 * 64
    mov dword [rbx + font.DrawParams.base_y], 110
    lea rdi, [rip + font_svc]
    lea rsi, [rip + canvas_surf]
    mov rdx, rbx
    lea rcx, [rip + str_emerald]
    mov r8d, str_emerald_e - str_emerald
    call font.draw_text
    mov edi, 0xFFFFFFFF
    mov esi, 0xFF101010
    call count_canvas_pixels
    cmp dword [rip + cnt_full], 2000
    jb .fail
    cmp dword [rip + cnt_aa], 300
    jb .fail

    lea rdi, [rip + tn_real]
    mov rsi, tn_real_e - tn_real
    call record_pass
    pop r13
    pop r12
    pop rbx
    ret
.skip:
    lea rdi, [rip + tn_real_skip]
    mov rsi, tn_real_skip_e - tn_real_skip
    call record_pass
    pop r13
    pop r12
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_real]
    mov rsi, tn_real_e - tn_real
    call record_fail
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Test 9: Atomic font.init + monotonic non-overlapping sections + upfront outline checks
// ============================================================================

test_atomic_init_monotonic_outlines:
    push rbx
    push r12
    push r13

    // 9a. Atomic font.init: set up live Service (primary + fallback), measure & draw "A✓",
    // then invoke failing font.init calls and confirm live Service + fallback stay 100% intact!
    lea rdi, [rip + font_svc]
    lea rsi, [rip + glyf2_primary_pack]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    lea rcx, [rip + cache_buf]
    mov r8d, CACHE_CAP
    call font.init
    test rax, rax
    jnz .fail

    lea rdi, [rip + font_svc]
    lea rsi, [rip + glyf2_fallback_pack]
    mov rdx, glyf2_fallback_pack_end - glyf2_fallback_pack
    call font.set_fallback
    test rax, rax
    jnz .fail

    lea rbx, [rip + draw_params]
    mov dword [rbx + font.DrawParams.face], 0
    mov dword [rbx + font.DrawParams.ppem_q6], 18 * 64
    mov dword [rbx + font.DrawParams.x_q6], 12 * 64
    mov dword [rbx + font.DrawParams.base_y], 48
    mov dword [rbx + font.DrawParams.fg_argb], 0xFF111111
    mov dword [rbx + font.DrawParams.flags], 0
    mov dword [rbx + font.DrawParams.cell_w], 0

    lea rdi, [rip + font_svc]
    mov rsi, rbx
    lea rdx, [rip + str_A_check_cmd]
    mov ecx, str_A_check_cmd_e - str_A_check_cmd
    call font.measure_text
    mov r12d, eax               // baseline measured width

    // Attempt failing font.init calls on live font_svc (small cache, null pack, bad CRC, bad magic)
    lea rdi, [rip + font_svc]
    lea rsi, [rip + glyf2_primary_pack]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    lea rcx, [rip + cache_buf]
    mov r8d, 1024
    call font.init
    cmp rax, font.ERR_CACHE_TOO_SMALL
    jne .fail

    lea rdi, [rip + font_svc]
    xor esi, esi
    mov edx, 100
    lea rcx, [rip + cache_buf]
    mov r8d, CACHE_CAP
    call font.init
    cmp rax, font.ERR_INVALID_ARG
    jne .fail

    lea rdi, [rip + mut_pack_buf]
    lea rsi, [rip + glyf2_primary_pack]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    call copy_mem
    xor byte [rip + mut_pack_buf + 80], 0x01
    lea rdi, [rip + font_svc]
    lea rsi, [rip + mut_pack_buf]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    lea rcx, [rip + cache_buf]
    mov r8d, CACHE_CAP
    call font.init
    cmp rax, font.ERR_BAD_PACK
    jne .fail

    // Live font_svc MUST still be valid, with fallback attached & identical measure/draw!
    lea r13, [rip + font_svc]
    cmp dword [r13 + font.Service.valid], 1
    jne .fail
    cmp dword [r13 + font.Service.fb_valid], 1
    jne .fail
    lea rdi, [rip + font_svc]
    mov rsi, rbx
    lea rdx, [rip + str_A_check_cmd]
    mov ecx, str_A_check_cmd_e - str_A_check_cmd
    call font.measure_text
    cmp eax, r12d
    jne .fail

    mov edi, 0xFFFFFFFF
    call clear_canvas
    call init_canvas_surf
    lea rdi, [rip + font_svc]
    lea rsi, [rip + canvas_surf]
    mov rdx, rbx
    lea rcx, [rip + str_A_check_cmd]
    mov r8d, str_A_check_cmd_e - str_A_check_cmd
    call font.draw_text
    sub eax, 12 * 64
    cmp eax, r12d
    jne .fail
    mov edi, 0xFFFFFFFF
    mov esi, 0xFF111111
    call count_canvas_pixels
    cmp dword [rip + cnt_full], 100
    jb .fail

    // 9b. Monotonic file-level check: Face 1 overlapping Face 0 (with valid CRC32C!) -> ERR_BAD_PACK
    lea rdi, [rip + mut_pack_buf]
    lea rsi, [rip + glyf2_primary_pack]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    call copy_mem
    mov eax, dword [rip + mut_pack_buf + 48]        // face0_off (0x70)
    add eax, 16
    mov dword [rip + mut_pack_buf + 64], eax        // face1_off overlaps face0!
    lea rdi, [rip + mut_pack_buf]
    mov rsi, glyf2_primary_pack_end - glyf2_primary_pack
    call rehash_mut_pack
    lea rdi, [rip + scratch_svc]
    lea rsi, [rip + mut_pack_buf]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    lea rcx, [rip + small_cache]
    mov r8d, font.MIN_CACHE_BYTES
    call font.init
    cmp rax, font.ERR_BAD_PACK
    jne .fail

    // 9c. Monotonic file-level check: Swapped FaceDirEntry[0] <-> FaceDirEntry[1] -> ERR_BAD_PACK
    lea rdi, [rip + mut_pack_buf]
    lea rsi, [rip + glyf2_primary_pack]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    call copy_mem
    mov rax, qword [rip + mut_pack_buf + 48]
    mov rcx, qword [rip + mut_pack_buf + 56]
    mov r8,  qword [rip + mut_pack_buf + 64]
    mov r9,  qword [rip + mut_pack_buf + 72]
    mov qword [rip + mut_pack_buf + 48], r8
    mov qword [rip + mut_pack_buf + 56], r9
    mov qword [rip + mut_pack_buf + 64], rax
    mov qword [rip + mut_pack_buf + 72], rcx
    lea rdi, [rip + mut_pack_buf]
    mov rsi, glyf2_primary_pack_end - glyf2_primary_pack
    call rehash_mut_pack
    lea rdi, [rip + scratch_svc]
    lea rsi, [rip + mut_pack_buf]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    lea rcx, [rip + small_cache]
    mov r8d, font.MIN_CACHE_BYTES
    call font.init
    cmp rax, font.ERR_BAD_PACK
    jne .fail

    // 9d. Monotonic file-level check: Face 0 overlapping string table (face0_off = strings_off + 4 = 0x54) -> ERR_BAD_PACK
    lea rdi, [rip + mut_pack_buf]
    lea rsi, [rip + glyf2_primary_pack]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    call copy_mem
    mov dword [rip + mut_pack_buf + 48], 0x54
    lea rdi, [rip + mut_pack_buf]
    mov rsi, glyf2_primary_pack_end - glyf2_primary_pack
    call rehash_mut_pack
    lea rdi, [rip + scratch_svc]
    lea rsi, [rip + mut_pack_buf]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    lea rcx, [rip + small_cache]
    mov r8d, font.MIN_CACHE_BYTES
    call font.init
    cmp rax, font.ERR_BAD_PACK
    jne .fail

    // 9e. Monotonic face-level check: Face 0 glyphs_off overlapping cmap (glyphs_off = cmap_off + 4) -> ERR_BAD_PACK
    lea rdi, [rip + mut_pack_buf]
    lea rsi, [rip + glyf2_primary_pack]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    call copy_mem
    mov dword [rip + mut_pack_buf + 0x70 + 60], 100     // < cmap_off(96) + cmap_len(284)
    lea rdi, [rip + mut_pack_buf]
    mov rsi, glyf2_primary_pack_end - glyf2_primary_pack
    call rehash_mut_pack
    lea rdi, [rip + scratch_svc]
    lea rsi, [rip + mut_pack_buf]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    lea rcx, [rip + small_cache]
    mov r8d, font.MIN_CACHE_BYTES
    call font.init
    cmp rax, font.ERR_BAD_PACK
    jne .fail

    // 9f. Monotonic face-level check: Face 0 non-monotonic kern_off < outlines_off -> ERR_BAD_PACK
    lea rdi, [rip + mut_pack_buf]
    lea rsi, [rip + glyf2_primary_pack]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    call copy_mem
    mov eax, dword [rip + mut_pack_buf + 0x70 + 60]     // glyphs_off
    mov dword [rip + mut_pack_buf + 0x70 + 76], eax     // kern_off < outlines_off + outlines_len
    lea rdi, [rip + mut_pack_buf]
    mov rsi, glyf2_primary_pack_end - glyf2_primary_pack
    call rehash_mut_pack
    lea rdi, [rip + scratch_svc]
    lea rsi, [rip + mut_pack_buf]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    lea rcx, [rip + small_cache]
    mov r8d, font.MIN_CACHE_BYTES
    call font.init
    cmp rax, font.ERR_BAD_PACK
    jne .fail

    // 9g. Upfront outline validation: contour_count = 65 (> 64) in Face 0 glyph 2 ('A') with valid CRC32C -> ERR_BAD_PACK
    // Face 0 at 0x70, outlines_off at +68 (= 0x284), glyph 2 outline_off = 0 -> file offset = 0x70 + 0x284 = 0x2F4
    lea rdi, [rip + mut_pack_buf]
    lea rsi, [rip + glyf2_primary_pack]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    call copy_mem
    mov word [rip + mut_pack_buf + 0x70 + 0x284], 65
    lea rdi, [rip + mut_pack_buf]
    mov rsi, glyf2_primary_pack_end - glyf2_primary_pack
    call rehash_mut_pack
    lea rdi, [rip + scratch_svc]
    lea rsi, [rip + mut_pack_buf]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    lea rcx, [rip + small_cache]
    mov r8d, font.MIN_CACHE_BYTES
    call font.init
    cmp rax, font.ERR_BAD_PACK
    jne .fail

    // 9h. Upfront outline validation: truncated GlyphEntry.outline_len (= 8) in Face 0 glyph 2 ('A') -> ERR_BAD_PACK
    // Face 0 at 0x70, glyphs_off = 0x17C, glyph 2 at +48, outline_len at +20 -> file offset = 0x70 + 0x17C + 48 + 20 = 0x230
    lea rdi, [rip + mut_pack_buf]
    lea rsi, [rip + glyf2_primary_pack]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    call copy_mem
    mov dword [rip + mut_pack_buf + 0x70 + 0x17C + 48 + 20], 8
    lea rdi, [rip + mut_pack_buf]
    mov rsi, glyf2_primary_pack_end - glyf2_primary_pack
    call rehash_mut_pack
    lea rdi, [rip + scratch_svc]
    lea rsi, [rip + mut_pack_buf]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    lea rcx, [rip + small_cache]
    mov r8d, font.MIN_CACHE_BYTES
    call font.init
    cmp rax, font.ERR_BAD_PACK
    jne .fail

    lea rdi, [rip + tn_atomic_mono]
    mov rsi, tn_atomic_mono_e - tn_atomic_mono
    call record_pass
    pop r13
    pop r12
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_atomic_mono]
    mov rsi, tn_atomic_mono_e - tn_atomic_mono
    call record_fail
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Test 10: resolve_face fallback pack fallthrough (face 16) + 6pt exact advance
// ============================================================================

test_resolve_fallback_and_6pt:
    push rbx
    push r12
    push r13

    // 10a. Init 1-face Sans primary (glyf2_fallback_pack) + 1-face Mono fallback (glyf2_mono_fb_pack)
    lea rdi, [rip + font_svc]
    lea rsi, [rip + glyf2_fallback_pack]
    mov rdx, glyf2_fallback_pack_end - glyf2_fallback_pack
    lea rcx, [rip + cache_buf]
    mov r8d, CACHE_CAP
    call font.init
    test rax, rax
    jnz .fail

    lea rdi, [rip + font_svc]
    lea rsi, [rip + glyf2_mono_fb_pack]
    mov rdx, glyf2_mono_fb_pack_end - glyf2_mono_fb_pack
    call font.set_fallback
    test rax, rax
    jnz .fail

    // resolve_face(ROLE_SANS, 400, UPRIGHT) -> 0 (primary)
    lea rdi, [rip + font_svc]
    mov esi, font.ROLE_SANS
    mov edx, 400
    mov ecx, font.SLANT_UPRIGHT
    call font.resolve_face
    cmp eax, 0
    jne .fail

    // resolve_face(ROLE_MONO, 400, UPRIGHT) -> FACE_FALLBACK_BASE + 0 = 16!
    lea rdi, [rip + font_svc]
    mov esi, font.ROLE_MONO
    mov edx, 400
    mov ecx, font.SLANT_UPRIGHT
    call font.resolve_face
    cmp eax, font.FACE_FALLBACK_BASE
    jne .fail

    // face_info(16) -> "FbMono" (len 6), ROLE_MONO, weight 400
    lea rdi, [rip + font_svc]
    mov esi, font.FACE_FALLBACK_BASE
    lea rdx, [rip + face_inf]
    call font.face_info
    test rax, rax
    jnz .fail
    lea rbx, [rip + face_inf]
    cmp dword [rbx + font.FaceInfo.family_len], 6
    jne .fail
    mov rdi, qword [rbx + font.FaceInfo.family_ptr]
    lea rsi, [rip + exp_fbmono]
    mov edx, 6
    call mem_eq
    test eax, eax
    jz .fail
    cmp dword [rbx + font.FaceInfo.role], font.ROLE_MONO
    jne .fail
    cmp dword [rbx + font.FaceInfo.weight], 400
    jne .fail

    // Out-of-range fallback face (17) -> ERR_INVALID_FACE
    lea rdi, [rip + font_svc]
    mov esi, font.FACE_FALLBACK_BASE + 1
    lea rdx, [rip + face_inf]
    call font.face_info
    cmp rax, font.ERR_INVALID_FACE
    jne .fail

    // line_metrics(16) -> OK; line_metrics(17) -> ERR_INVALID_FACE
    lea rdi, [rip + font_svc]
    mov esi, font.FACE_FALLBACK_BASE
    mov edx, 16 * 64
    lea rcx, [rip + line_met]
    call font.line_metrics
    test rax, rax
    jnz .fail
    lea r12, [rip + line_met]
    cmp dword [r12 + font.LineMetrics.ascent_px], 0
    jle .fail

    lea rdi, [rip + font_svc]
    mov esi, font.FACE_FALLBACK_BASE + 1
    mov edx, 16 * 64
    lea rcx, [rip + line_met]
    call font.line_metrics
    cmp rax, font.ERR_INVALID_FACE
    jne .fail

    // measure_text + draw_text directly on face 16 ("AM")
    mov edi, 0xFFFFFFFF
    call clear_canvas
    call init_canvas_surf
    lea rbx, [rip + draw_params]
    mov dword [rbx + font.DrawParams.face], font.FACE_FALLBACK_BASE
    mov dword [rbx + font.DrawParams.ppem_q6], 20 * 64
    mov dword [rbx + font.DrawParams.x_q6], 10 * 64
    mov dword [rbx + font.DrawParams.base_y], 48
    mov dword [rbx + font.DrawParams.fg_argb], 0xFF101010
    mov dword [rbx + font.DrawParams.flags], 0
    mov dword [rbx + font.DrawParams.cell_w], 0

    lea rdi, [rip + font_svc]
    mov rsi, rbx
    lea rdx, [rip + str_AM]
    mov ecx, 2
    call font.measure_text
    mov r12d, eax
    cmp r12d, 0
    jle .fail

    lea rdi, [rip + font_svc]
    lea rsi, [rip + canvas_surf]
    mov rdx, rbx
    lea rcx, [rip + str_AM]
    mov r8d, 2
    call font.draw_text
    sub eax, 10 * 64
    cmp eax, r12d
    jne .fail
    mov edi, 0xFFFFFFFF
    mov esi, 0xFF101010
    call count_canvas_pixels
    cmp dword [rip + cnt_full], 80
    jb .fail

    // Detach fallback -> face 16 now rejected with ERR_INVALID_FACE
    lea rdi, [rip + font_svc]
    xor esi, esi
    xor edx, edx
    call font.set_fallback
    test rax, rax
    jnz .fail
    lea rdi, [rip + font_svc]
    mov esi, font.FACE_FALLBACK_BASE
    mov edx, 16 * 64
    lea rcx, [rip + line_met]
    call font.line_metrics
    cmp rax, font.ERR_INVALID_FACE
    jne .fail

    // 10b. 6pt (ppem_q6 = 384) exact draw_text end X == x0 + measure_text (Spec 16 §1)
    lea rdi, [rip + font_svc]
    lea rsi, [rip + glyf2_primary_pack]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    lea rcx, [rip + cache_buf]
    mov r8d, CACHE_CAP
    call font.init
    test rax, rax
    jnz .fail

    mov edi, 0xFFFFFFFF
    call clear_canvas
    call init_canvas_surf
    mov dword [rbx + font.DrawParams.face], 0
    mov dword [rbx + font.DrawParams.ppem_q6], 6 * 64   // 384 Q6 = 6pt!
    mov dword [rbx + font.DrawParams.x_q6], 16 * 64
    mov dword [rbx + font.DrawParams.base_y], 32
    mov dword [rbx + font.DrawParams.fg_argb], 0xFF101010
    mov dword [rbx + font.DrawParams.flags], 0

    lea rdi, [rip + font_svc]
    mov rsi, rbx
    lea rdx, [rip + str_sample]
    mov ecx, str_sample_e - str_sample
    call font.measure_text
    mov r12d, eax
    cmp r12d, 0
    jle .fail

    lea rdi, [rip + font_svc]
    lea rsi, [rip + canvas_surf]
    mov rdx, rbx
    lea rcx, [rip + str_sample]
    mov r8d, str_sample_e - str_sample
    call font.draw_text
    sub eax, 16 * 64
    cmp eax, r12d               // MUST match bit-for-bit at 6pt!
    jne .fail
    mov edi, 0xFFFFFFFF
    mov esi, 0xFF101010
    call count_canvas_pixels
    mov eax, dword [rip + cnt_full]
    add eax, dword [rip + cnt_aa]
    cmp eax, 20
    jb .fail

    lea rdi, [rip + tn_fb_6pt]
    mov rsi, tn_fb_6pt_e - tn_fb_6pt
    call record_pass
    pop r13
    pop r12
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_fb_6pt]
    mov rsi, tn_fb_6pt_e - tn_fb_6pt
    call record_fail
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Test 11: Multi-band striping at 200pt curved 'O' (MIN_CACHE_BYTES vs 2 MiB == 0 diff pixels!)
// ============================================================================

test_multiband_200pt_exact:
    push rbx
    push r12

    // Init small_svc with MIN_CACHE_BYTES (64 KiB arena -> forces multi-band striping at 200pt!)
    lea rdi, [rip + small_svc]
    lea rsi, [rip + glyf2_primary_pack]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    lea rcx, [rip + small_cache]
    mov r8d, font.MIN_CACHE_BYTES
    call font.init
    test rax, rax
    jnz .fail

    // Init font_svc with 2 MiB cache (single-band fast path at 200pt!)
    lea rdi, [rip + font_svc]
    lea rsi, [rip + glyf2_primary_pack]
    mov rdx, glyf2_primary_pack_end - glyf2_primary_pack
    lea rcx, [rip + cache_buf]
    mov r8d, CACHE_CAP
    call font.init
    test rax, rax
    jnz .fail

    lea rbx, [rip + draw_params]
    mov dword [rbx + font.DrawParams.face], 0
    mov dword [rbx + font.DrawParams.ppem_q6], 200 * 64
    mov dword [rbx + font.DrawParams.x_q6], 32 * 64
    mov dword [rbx + font.DrawParams.base_y], 190
    mov dword [rbx + font.DrawParams.fg_argb], 0xFF101010
    mov dword [rbx + font.DrawParams.flags], 0
    mov dword [rbx + font.DrawParams.cell_w], 0

    // Render 200pt curved 'O' on MIN_CACHE_BYTES (multi-band) -> copy to ref_canvas_buf
    mov edi, 0xFFFFFFFF
    call clear_canvas
    call init_canvas_surf
    lea rdi, [rip + small_svc]
    lea rsi, [rip + canvas_surf]
    mov rdx, rbx
    lea rcx, [rip + str_O]
    mov r8d, 1
    call font.draw_text

    mov edi, 0xFFFFFFFF
    mov esi, 0xFF101010
    call count_canvas_pixels
    cmp dword [rip + cnt_full], 3000
    jb .fail
    cmp dword [rip + cnt_aa], 300
    jb .fail

    lea rdi, [rip + ref_canvas_buf]
    lea rsi, [rip + canvas_buf]
    mov rdx, CANVAS_PX * 4
    call copy_mem

    // Render identical 200pt curved 'O' on 2 MiB cache (single-band)
    mov edi, 0xFFFFFFFF
    call clear_canvas
    call init_canvas_surf
    lea rdi, [rip + font_svc]
    lea rsi, [rip + canvas_surf]
    mov rdx, rbx
    lea rcx, [rip + str_O]
    mov r8d, 1
    call font.draw_text

    // Verify 0 differing pixels across the entire 512x256 canvas!
    lea rdi, [rip + canvas_buf]
    lea rsi, [rip + ref_canvas_buf]
    mov rdx, CANVAS_PX * 4
    call mem_eq
    test eax, eax
    jz .fail

    lea rdi, [rip + tn_multiband]
    mov rsi, tn_multiband_e - tn_multiband
    call record_pass
    pop r12
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_multiband]
    mov rsi, tn_multiband_e - tn_multiband
    call record_fail
    pop r12
    pop rbx
    ret

// ============================================================================
// Entry Point
// ============================================================================

_start:
    lea rdi, [rip + s_banner]
    mov esi, s_banner_e - s_banner
    call harness.write_stdout

    call test_init_validation
    call test_metrics_info_resolve
    call test_measure_text
    call test_draw_outline_all_sizes
    call test_draw_lcd_rgb
    call test_set_fallback
    call test_clipping_safety
    call test_real_glyf2_pack
    call test_atomic_init_monotonic_outlines
    call test_resolve_fallback_and_6pt
    call test_multiband_200pt_exact

    mov rax, [rip + n_fail]
    test rax, rax
    jnz .exit_fail
    lea rdi, [rip + s_all_ok]
    mov esi, s_all_ok_e - s_all_ok
    call harness.write_stdout
    xor edi, edi
    call harness.exit_process

.exit_fail:
    lea rdi, [rip + s_some_fail]
    mov esi, s_some_fail_e - s_some_fail
    call harness.write_stdout
    mov edi, 1
    call harness.exit_process

// ============================================================================
// Emitted Library Code & Read-Only Data
// ============================================================================

emit harness.text
emit crc32c.text
emit blit.text
emit deflate.text
emit math.text
emit color.text
emit font.text

align 16
emit harness.rodata
emit crc32c.rodata
emit deflate.rodata
emit math.rodata
emit color.rodata

// ============================================================================
// Test Read-Only Data, Strings & Embedded GLYF v2 Fixtures
// ============================================================================

align 8
s_opt_pack_path: byte "assets/emerald/fonts/fonts.glyf", 0
exp_fam0:        byte "TestSans"
exp_sty0:        byte "Regular"
exp_lic:         byte "MIT"
exp_fbmono:      byte "FbMono"
str_A:           byte "A"
str_V:           byte "V"
str_O:           byte "O"
str_AM:          byte "AM"
str_AV:          byte "AV"
str_VA:          byte "VA"
str_AVO:         byte "AVO"
str_iii:         byte "iii"
str_WWW:         byte "WWW"
str_utf8_runs:   byte 0xC3, 0x97, 0x20, 0xE2, 0x80, 0xA2                // "× •"
str_utf8_runs_e:
str_sample:      byte "AVOMH ", 0xC3, 0x97, 0x20, 0xE2, 0x80, 0xA2      // "AVOMH × •"
str_sample_e:
str_check:       byte 0xE2, 0x9C, 0x93                                  // "✓"
str_check_e:
str_A_check_cmd: byte "A", 0xE2, 0x9C, 0x93, 0xE2, 0x8C, 0x98           // "A✓⌘"
str_A_check_cmd_e:
str_emerald:     byte "Emerald"
str_emerald_e:

s_banner:        byte "=== Emerald FontService GLYF v2 (user/lib/gfx/font.asm) Host Verification ===\n"
s_banner_e:
s_all_ok:        byte "=== ALL 11 GLYF v2 FONT HOST TESTS PASSED ===\n"
s_all_ok_e:
s_some_fail:     byte "=== SOME GLYF v2 FONT HOST TESTS FAILED ===\n"
s_some_fail_e:

tn_init:         byte "1. font.init (GLYF v2): CRC32C match + rejects v1/bad magic/bad CRC/OOB/truncated/small cache"
tn_init_e:
tn_metrics:      byte "2. font.line_metrics + face_info + resolve_face: metrics, UTF-8 spans, nearest-weight match"
tn_metrics_e:
tn_measure:      byte "3. font.measure_text: KERN_CLASS_MATRIX, KERN_SORTED_PAIRS, UTF-8 runs, MONO_GRID"
tn_measure_e:
tn_outline:      byte "4. font.draw_text (outline-only 13/16/48/72/96pt): implied midpoints, cache hits, band striping"
tn_outline_e:
tn_lcd:          byte "5. font.draw_text (FLAG_LCD_RGB opt-in): opaque 3x subpixel RGB LCD output"
tn_lcd_e:
tn_fallback:     byte "6. font.set_fallback: atomic reject bad pack + transparent mixed-upem .notdef fallback + detach"
tn_fallback_e:
tn_clip:         byte "7. font.draw_text clipping safety: negative/overflow coords + guard bands + strict clip rect"
tn_clip_e:
tn_real:         byte "8. real GLYF v2 pack (assets/emerald/fonts/fonts.glyf): 5 faces, CRC32C, GPOS kern, 72pt outlines"
tn_real_e:
tn_real_skip:    byte "8. real GLYF v2 pack (assets/emerald/fonts/fonts.glyf): not present (skipped; embedded suite passed)"
tn_real_skip_e:
tn_atomic_mono:  byte "9. atomic font.init + monotonic non-overlapping sections + upfront malformed outline rejection"
tn_atomic_mono_e:
tn_fb_6pt:       byte "10. resolve_face fallback fallthrough (face 16) + 6pt (384 Q6) exact draw/measure match"
tn_fb_6pt_e:
tn_multiband:    byte "11. multi-band 200pt curved 'O' (MIN_CACHE_BYTES vs 2 MiB single-band == 0 diff pixels)"
tn_multiband_e:

// Embedded GLYF v2 Primary Fixture (2 faces: TestSans Regular + TestMono Bold, verified by glyf-tool)
align 8
glyf2_primary_pack:
    byte 0x47, 0x4C, 0x59, 0x46, 0x02, 0x00, 0x02, 0x00, 0x01, 0x00, 0x00, 0x00, 0x44, 0x0A, 0x00, 0x00
    byte 0xB1, 0x8A, 0xD6, 0x9C, 0x30, 0x00, 0x00, 0x00, 0x50, 0x00, 0x00, 0x00, 0x1E, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x70, 0x00, 0x00, 0x00, 0x50, 0x05, 0x00, 0x00, 0x00, 0x00, 0x90, 0x01, 0x02, 0x00, 0x00, 0x00
    byte 0xC0, 0x05, 0x00, 0x00, 0x84, 0x04, 0x00, 0x00, 0x02, 0x00, 0xBC, 0x02, 0x03, 0x00, 0x00, 0x00
    byte 0x54, 0x65, 0x73, 0x74, 0x53, 0x61, 0x6E, 0x73, 0x52, 0x65, 0x67, 0x75, 0x6C, 0x61, 0x72, 0x54
    byte 0x65, 0x73, 0x74, 0x4D, 0x6F, 0x6E, 0x6F, 0x42, 0x6F, 0x6C, 0x64, 0x4D, 0x49, 0x54, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x08, 0x00, 0x07, 0x00, 0x08, 0x00, 0x00, 0x00, 0x1B, 0x00, 0x00, 0x00
    byte 0x03, 0x00, 0x00, 0x00, 0x90, 0x01, 0x00, 0x01, 0xE8, 0x03, 0x20, 0x03, 0x38, 0xFF, 0x64, 0x00
    byte 0x08, 0x02, 0xD0, 0x02, 0x9C, 0xFF, 0x32, 0x00, 0x0E, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0x00
    byte 0x0B, 0x00, 0x00, 0x00, 0x60, 0x00, 0x00, 0x00, 0x1C, 0x01, 0x00, 0x00, 0x7C, 0x01, 0x00, 0x00
    byte 0x08, 0x01, 0x00, 0x00, 0x84, 0x02, 0x00, 0x00, 0xA4, 0x02, 0x00, 0x00, 0x28, 0x05, 0x00, 0x00
    byte 0x28, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x06, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x05, 0x00, 0x00, 0x00, 0x04, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03, 0x00, 0x08, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x07, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x02, 0x00, 0x00, 0x00, 0xD7, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x09, 0x00, 0x00, 0x00
    byte 0x22, 0x20, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x0A, 0x00, 0x00, 0x00, 0xF4, 0x01, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x80, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x2C, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x80, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xBC, 0x02, 0x28, 0x00
    byte 0x3C, 0x00, 0x00, 0x00, 0x80, 0x02, 0xD0, 0x02, 0xF0, 0x00, 0x54, 0x01, 0x00, 0x00, 0x00, 0x00
    byte 0x4C, 0x00, 0x00, 0x00, 0xBC, 0x02, 0x28, 0x00, 0x3C, 0x00, 0x00, 0x00, 0x80, 0x02, 0xD0, 0x02
    byte 0x00, 0x80, 0x00, 0x80, 0x4C, 0x00, 0x00, 0x00, 0x34, 0x00, 0x00, 0x00, 0xF8, 0x02, 0x32, 0x00
    byte 0x32, 0x00, 0x1E, 0x00, 0xC6, 0x02, 0xB2, 0x02, 0x00, 0x80, 0x00, 0x80, 0x80, 0x00, 0x00, 0x00
    byte 0x68, 0x00, 0x00, 0x00, 0x52, 0x03, 0x32, 0x00, 0x3C, 0x00, 0x00, 0x00, 0x16, 0x03, 0xD0, 0x02
    byte 0x00, 0x80, 0x00, 0x80, 0xE8, 0x00, 0x00, 0x00, 0x54, 0x00, 0x00, 0x00, 0xE4, 0x02, 0x32, 0x00
    byte 0x46, 0x00, 0x00, 0x00, 0x9E, 0x02, 0xD0, 0x02, 0x40, 0x01, 0xA4, 0x01, 0x3C, 0x01, 0x00, 0x00
    byte 0x54, 0x00, 0x00, 0x00, 0x18, 0x01, 0x50, 0x00, 0x5A, 0x00, 0x00, 0x00, 0xBE, 0x00, 0xC6, 0x02
    byte 0x00, 0x80, 0x00, 0x80, 0x90, 0x01, 0x00, 0x00, 0x38, 0x00, 0x00, 0x00, 0x98, 0x03, 0x28, 0x00
    byte 0x32, 0x00, 0x00, 0x00, 0x66, 0x03, 0xD0, 0x02, 0x00, 0x80, 0x00, 0x80, 0xC8, 0x01, 0x00, 0x00
    byte 0x6C, 0x00, 0x00, 0x00, 0x8A, 0x02, 0x3C, 0x00, 0x78, 0x00, 0x87, 0x00, 0x12, 0x02, 0x21, 0x02
    byte 0x00, 0x80, 0x00, 0x80, 0x34, 0x02, 0x00, 0x00, 0x38, 0x00, 0x00, 0x00, 0xCC, 0x01, 0x50, 0x00
    byte 0x5A, 0x00, 0xC8, 0x00, 0x72, 0x01, 0xE0, 0x01, 0x00, 0x80, 0x00, 0x80, 0x6C, 0x02, 0x00, 0x00
    byte 0x38, 0x00, 0x00, 0x00, 0x02, 0x00, 0x0B, 0x00, 0x08, 0x00, 0x03, 0x00, 0x3C, 0x00, 0x00, 0x00
    byte 0x01, 0x00, 0x2C, 0x01, 0xD0, 0x02, 0x01, 0x00, 0x90, 0x01, 0xD0, 0x02, 0x01, 0x00, 0x80, 0x02
    byte 0x00, 0x00, 0x01, 0x00, 0x12, 0x02, 0x00, 0x00, 0x01, 0x00, 0xCC, 0x01, 0xF0, 0x00, 0x01, 0x00
    byte 0xF0, 0x00, 0xF0, 0x00, 0x01, 0x00, 0xAA, 0x00, 0x00, 0x00, 0x01, 0x00, 0x0E, 0x01, 0x54, 0x01
    byte 0x01, 0x00, 0xAE, 0x01, 0x54, 0x01, 0x01, 0x00, 0x5E, 0x01, 0x44, 0x02, 0x01, 0x00, 0x00, 0x00
    byte 0x01, 0x00, 0x07, 0x00, 0x07, 0x00, 0x00, 0x00, 0x3C, 0x00, 0xD0, 0x02, 0x01, 0x00, 0xAA, 0x00
    byte 0xD0, 0x02, 0x01, 0x00, 0x5E, 0x01, 0xA0, 0x00, 0x01, 0x00, 0x12, 0x02, 0xD0, 0x02, 0x01, 0x00
    byte 0x80, 0x02, 0xD0, 0x02, 0x01, 0x00, 0x90, 0x01, 0x00, 0x00, 0x01, 0x00, 0x2C, 0x01, 0x00, 0x00
    byte 0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x10, 0x00, 0x08, 0x00, 0x08, 0x00, 0x7C, 0x01, 0xB2, 0x02
    byte 0x00, 0x00, 0xC6, 0x02, 0xB2, 0x02, 0x00, 0x00, 0xC6, 0x02, 0x68, 0x01, 0x00, 0x00, 0xC6, 0x02
    byte 0x1E, 0x00, 0x00, 0x00, 0x7C, 0x01, 0x1E, 0x00, 0x00, 0x00, 0x32, 0x00, 0x1E, 0x00, 0x00, 0x00
    byte 0x32, 0x00, 0x68, 0x01, 0x00, 0x00, 0x32, 0x00, 0xB2, 0x02, 0x00, 0x00, 0xB4, 0x00, 0x30, 0x02
    byte 0x00, 0x00, 0xB4, 0x00, 0x68, 0x01, 0x00, 0x00, 0xB4, 0x00, 0xA0, 0x00, 0x00, 0x00, 0x7C, 0x01
    byte 0xA0, 0x00, 0x00, 0x00, 0x44, 0x02, 0xA0, 0x00, 0x00, 0x00, 0x44, 0x02, 0x68, 0x01, 0x00, 0x00
    byte 0x44, 0x02, 0x30, 0x02, 0x00, 0x00, 0x7C, 0x01, 0x30, 0x02, 0x00, 0x00, 0x03, 0x00, 0x0C, 0x00
    byte 0x04, 0x00, 0x04, 0x00, 0x04, 0x00, 0x00, 0x00, 0x3C, 0x00, 0x00, 0x00, 0x01, 0x00, 0x3C, 0x00
    byte 0xD0, 0x02, 0x01, 0x00, 0xB4, 0x00, 0xD0, 0x02, 0x01, 0x00, 0xB4, 0x00, 0x00, 0x00, 0x01, 0x00
    byte 0x9E, 0x02, 0x00, 0x00, 0x01, 0x00, 0x9E, 0x02, 0xD0, 0x02, 0x01, 0x00, 0x16, 0x03, 0xD0, 0x02
    byte 0x01, 0x00, 0x16, 0x03, 0x00, 0x00, 0x01, 0x00, 0xB4, 0x00, 0x08, 0x02, 0x01, 0x00, 0xB4, 0x00
    byte 0xD0, 0x02, 0x01, 0x00, 0x9E, 0x02, 0xD0, 0x02, 0x01, 0x00, 0x9E, 0x02, 0x08, 0x02, 0x01, 0x00
    byte 0x03, 0x00, 0x0C, 0x00, 0x04, 0x00, 0x04, 0x00, 0x04, 0x00, 0x00, 0x00, 0x46, 0x00, 0x00, 0x00
    byte 0x01, 0x00, 0x46, 0x00, 0xD0, 0x02, 0x01, 0x00, 0xBE, 0x00, 0xD0, 0x02, 0x01, 0x00, 0xBE, 0x00
    byte 0x00, 0x00, 0x01, 0x00, 0x26, 0x02, 0x00, 0x00, 0x01, 0x00, 0x26, 0x02, 0xD0, 0x02, 0x01, 0x00
    byte 0x9E, 0x02, 0xD0, 0x02, 0x01, 0x00, 0x9E, 0x02, 0x00, 0x00, 0x01, 0x00, 0xBE, 0x00, 0x40, 0x01
    byte 0x01, 0x00, 0xBE, 0x00, 0xA4, 0x01, 0x01, 0x00, 0x26, 0x02, 0xA4, 0x01, 0x01, 0x00, 0x26, 0x02
    byte 0x40, 0x01, 0x01, 0x00, 0x02, 0x00, 0x08, 0x00, 0x04, 0x00, 0x04, 0x00, 0x5A, 0x00, 0x00, 0x00
    byte 0x01, 0x00, 0x5A, 0x00, 0x08, 0x02, 0x01, 0x00, 0xBE, 0x00, 0x08, 0x02, 0x01, 0x00, 0xBE, 0x00
    byte 0x00, 0x00, 0x01, 0x00, 0x5A, 0x00, 0x58, 0x02, 0x01, 0x00, 0x5A, 0x00, 0xC6, 0x02, 0x01, 0x00
    byte 0xBE, 0x00, 0xC6, 0x02, 0x01, 0x00, 0xBE, 0x00, 0x58, 0x02, 0x01, 0x00, 0x04, 0x00, 0x10, 0x00
    byte 0x04, 0x00, 0x04, 0x00, 0x04, 0x00, 0x04, 0x00, 0x32, 0x00, 0x00, 0x00, 0x01, 0x00, 0x32, 0x00
    byte 0xD0, 0x02, 0x01, 0x00, 0xAA, 0x00, 0xD0, 0x02, 0x01, 0x00, 0xAA, 0x00, 0x00, 0x00, 0x01, 0x00
    byte 0x90, 0x01, 0x00, 0x00, 0x01, 0x00, 0x90, 0x01, 0xD0, 0x02, 0x01, 0x00, 0x08, 0x02, 0xD0, 0x02
    byte 0x01, 0x00, 0x08, 0x02, 0x00, 0x00, 0x01, 0x00, 0xEE, 0x02, 0x00, 0x00, 0x01, 0x00, 0xEE, 0x02
    byte 0xD0, 0x02, 0x01, 0x00, 0x66, 0x03, 0xD0, 0x02, 0x01, 0x00, 0x66, 0x03, 0x00, 0x00, 0x01, 0x00
    byte 0x32, 0x00, 0x00, 0x00, 0x01, 0x00, 0x32, 0x00, 0x8C, 0x00, 0x01, 0x00, 0x66, 0x03, 0x8C, 0x00
    byte 0x01, 0x00, 0x66, 0x03, 0x00, 0x00, 0x01, 0x00, 0x02, 0x00, 0x08, 0x00, 0x04, 0x00, 0x04, 0x00
    byte 0x78, 0x00, 0x18, 0x01, 0x01, 0x00, 0x78, 0x00, 0x90, 0x01, 0x01, 0x00, 0x12, 0x02, 0x90, 0x01
    byte 0x01, 0x00, 0x12, 0x02, 0x18, 0x01, 0x01, 0x00, 0x09, 0x01, 0x87, 0x00, 0x01, 0x00, 0x09, 0x01
    byte 0x21, 0x02, 0x01, 0x00, 0x81, 0x01, 0x21, 0x02, 0x01, 0x00, 0x81, 0x01, 0x87, 0x00, 0x01, 0x00
    byte 0x01, 0x00, 0x08, 0x00, 0x08, 0x00, 0x00, 0x00, 0xE6, 0x00, 0xE0, 0x01, 0x00, 0x00, 0x72, 0x01
    byte 0xE0, 0x01, 0x00, 0x00, 0x72, 0x01, 0x54, 0x01, 0x00, 0x00, 0x72, 0x01, 0xC8, 0x00, 0x00, 0x00
    byte 0xE6, 0x00, 0xC8, 0x00, 0x00, 0x00, 0x5A, 0x00, 0xC8, 0x00, 0x00, 0x00, 0x5A, 0x00, 0x54, 0x01
    byte 0x00, 0x00, 0x5A, 0x00, 0xE0, 0x01, 0x00, 0x00, 0x02, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x88, 0xFF
    byte 0x0F, 0x00, 0x00, 0x00, 0x08, 0x00, 0x04, 0x00, 0x17, 0x00, 0x00, 0x00, 0x1B, 0x00, 0x00, 0x00
    byte 0x03, 0x00, 0x02, 0x00, 0xBC, 0x02, 0x00, 0x02, 0xE8, 0x03, 0x34, 0x03, 0x24, 0xFF, 0x50, 0x00
    byte 0x08, 0x02, 0xD0, 0x02, 0x9C, 0xFF, 0x32, 0x00, 0x0E, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03, 0x00
    byte 0x09, 0x00, 0x00, 0x00, 0x60, 0x00, 0x00, 0x00, 0x04, 0x01, 0x00, 0x00, 0x64, 0x01, 0x00, 0x00
    byte 0xD8, 0x00, 0x00, 0x00, 0x3C, 0x02, 0x00, 0x00, 0x34, 0x02, 0x00, 0x00, 0x70, 0x04, 0x00, 0x00
    byte 0x14, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x06, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x05, 0x00, 0x00, 0x00, 0x04, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03, 0x00, 0x08, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x07, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x58, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x80, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x58, 0x02, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x80, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x58, 0x02, 0x28, 0x00, 0x3C, 0x00, 0x00, 0x00, 0x80, 0x02, 0xD0, 0x02
    byte 0xF0, 0x00, 0x54, 0x01, 0x00, 0x00, 0x00, 0x00, 0x4C, 0x00, 0x00, 0x00, 0x58, 0x02, 0x28, 0x00
    byte 0x3C, 0x00, 0x00, 0x00, 0x80, 0x02, 0xD0, 0x02, 0x00, 0x80, 0x00, 0x80, 0x4C, 0x00, 0x00, 0x00
    byte 0x34, 0x00, 0x00, 0x00, 0x58, 0x02, 0x32, 0x00, 0x32, 0x00, 0x1E, 0x00, 0xC6, 0x02, 0xB2, 0x02
    byte 0x00, 0x80, 0x00, 0x80, 0x80, 0x00, 0x00, 0x00, 0x68, 0x00, 0x00, 0x00, 0x58, 0x02, 0x32, 0x00
    byte 0x3C, 0x00, 0x00, 0x00, 0x16, 0x03, 0xD0, 0x02, 0x00, 0x80, 0x00, 0x80, 0xE8, 0x00, 0x00, 0x00
    byte 0x54, 0x00, 0x00, 0x00, 0x58, 0x02, 0x32, 0x00, 0x46, 0x00, 0x00, 0x00, 0x9E, 0x02, 0xD0, 0x02
    byte 0x40, 0x01, 0xA4, 0x01, 0x3C, 0x01, 0x00, 0x00, 0x54, 0x00, 0x00, 0x00, 0x58, 0x02, 0x50, 0x00
    byte 0x5A, 0x00, 0x00, 0x00, 0xBE, 0x00, 0xC6, 0x02, 0x00, 0x80, 0x00, 0x80, 0x90, 0x01, 0x00, 0x00
    byte 0x38, 0x00, 0x00, 0x00, 0x58, 0x02, 0x28, 0x00, 0x32, 0x00, 0x00, 0x00, 0x66, 0x03, 0xD0, 0x02
    byte 0x00, 0x80, 0x00, 0x80, 0xC8, 0x01, 0x00, 0x00, 0x6C, 0x00, 0x00, 0x00, 0x02, 0x00, 0x0B, 0x00
    byte 0x08, 0x00, 0x03, 0x00, 0x3C, 0x00, 0x00, 0x00, 0x01, 0x00, 0x2C, 0x01, 0xD0, 0x02, 0x01, 0x00
    byte 0x90, 0x01, 0xD0, 0x02, 0x01, 0x00, 0x80, 0x02, 0x00, 0x00, 0x01, 0x00, 0x12, 0x02, 0x00, 0x00
    byte 0x01, 0x00, 0xCC, 0x01, 0xF0, 0x00, 0x01, 0x00, 0xF0, 0x00, 0xF0, 0x00, 0x01, 0x00, 0xAA, 0x00
    byte 0x00, 0x00, 0x01, 0x00, 0x0E, 0x01, 0x54, 0x01, 0x01, 0x00, 0xAE, 0x01, 0x54, 0x01, 0x01, 0x00
    byte 0x5E, 0x01, 0x44, 0x02, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x07, 0x00, 0x07, 0x00, 0x00, 0x00
    byte 0x3C, 0x00, 0xD0, 0x02, 0x01, 0x00, 0xAA, 0x00, 0xD0, 0x02, 0x01, 0x00, 0x5E, 0x01, 0xA0, 0x00
    byte 0x01, 0x00, 0x12, 0x02, 0xD0, 0x02, 0x01, 0x00, 0x80, 0x02, 0xD0, 0x02, 0x01, 0x00, 0x90, 0x01
    byte 0x00, 0x00, 0x01, 0x00, 0x2C, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x10, 0x00
    byte 0x08, 0x00, 0x08, 0x00, 0x7C, 0x01, 0xB2, 0x02, 0x00, 0x00, 0xC6, 0x02, 0xB2, 0x02, 0x00, 0x00
    byte 0xC6, 0x02, 0x68, 0x01, 0x00, 0x00, 0xC6, 0x02, 0x1E, 0x00, 0x00, 0x00, 0x7C, 0x01, 0x1E, 0x00
    byte 0x00, 0x00, 0x32, 0x00, 0x1E, 0x00, 0x00, 0x00, 0x32, 0x00, 0x68, 0x01, 0x00, 0x00, 0x32, 0x00
    byte 0xB2, 0x02, 0x00, 0x00, 0xB4, 0x00, 0x30, 0x02, 0x00, 0x00, 0xB4, 0x00, 0x68, 0x01, 0x00, 0x00
    byte 0xB4, 0x00, 0xA0, 0x00, 0x00, 0x00, 0x7C, 0x01, 0xA0, 0x00, 0x00, 0x00, 0x44, 0x02, 0xA0, 0x00
    byte 0x00, 0x00, 0x44, 0x02, 0x68, 0x01, 0x00, 0x00, 0x44, 0x02, 0x30, 0x02, 0x00, 0x00, 0x7C, 0x01
    byte 0x30, 0x02, 0x00, 0x00, 0x03, 0x00, 0x0C, 0x00, 0x04, 0x00, 0x04, 0x00, 0x04, 0x00, 0x00, 0x00
    byte 0x3C, 0x00, 0x00, 0x00, 0x01, 0x00, 0x3C, 0x00, 0xD0, 0x02, 0x01, 0x00, 0xB4, 0x00, 0xD0, 0x02
    byte 0x01, 0x00, 0xB4, 0x00, 0x00, 0x00, 0x01, 0x00, 0x9E, 0x02, 0x00, 0x00, 0x01, 0x00, 0x9E, 0x02
    byte 0xD0, 0x02, 0x01, 0x00, 0x16, 0x03, 0xD0, 0x02, 0x01, 0x00, 0x16, 0x03, 0x00, 0x00, 0x01, 0x00
    byte 0xB4, 0x00, 0x08, 0x02, 0x01, 0x00, 0xB4, 0x00, 0xD0, 0x02, 0x01, 0x00, 0x9E, 0x02, 0xD0, 0x02
    byte 0x01, 0x00, 0x9E, 0x02, 0x08, 0x02, 0x01, 0x00, 0x03, 0x00, 0x0C, 0x00, 0x04, 0x00, 0x04, 0x00
    byte 0x04, 0x00, 0x00, 0x00, 0x46, 0x00, 0x00, 0x00, 0x01, 0x00, 0x46, 0x00, 0xD0, 0x02, 0x01, 0x00
    byte 0xBE, 0x00, 0xD0, 0x02, 0x01, 0x00, 0xBE, 0x00, 0x00, 0x00, 0x01, 0x00, 0x26, 0x02, 0x00, 0x00
    byte 0x01, 0x00, 0x26, 0x02, 0xD0, 0x02, 0x01, 0x00, 0x9E, 0x02, 0xD0, 0x02, 0x01, 0x00, 0x9E, 0x02
    byte 0x00, 0x00, 0x01, 0x00, 0xBE, 0x00, 0x40, 0x01, 0x01, 0x00, 0xBE, 0x00, 0xA4, 0x01, 0x01, 0x00
    byte 0x26, 0x02, 0xA4, 0x01, 0x01, 0x00, 0x26, 0x02, 0x40, 0x01, 0x01, 0x00, 0x02, 0x00, 0x08, 0x00
    byte 0x04, 0x00, 0x04, 0x00, 0x5A, 0x00, 0x00, 0x00, 0x01, 0x00, 0x5A, 0x00, 0x08, 0x02, 0x01, 0x00
    byte 0xBE, 0x00, 0x08, 0x02, 0x01, 0x00, 0xBE, 0x00, 0x00, 0x00, 0x01, 0x00, 0x5A, 0x00, 0x58, 0x02
    byte 0x01, 0x00, 0x5A, 0x00, 0xC6, 0x02, 0x01, 0x00, 0xBE, 0x00, 0xC6, 0x02, 0x01, 0x00, 0xBE, 0x00
    byte 0x58, 0x02, 0x01, 0x00, 0x04, 0x00, 0x10, 0x00, 0x04, 0x00, 0x04, 0x00, 0x04, 0x00, 0x04, 0x00
    byte 0x32, 0x00, 0x00, 0x00, 0x01, 0x00, 0x32, 0x00, 0xD0, 0x02, 0x01, 0x00, 0xAA, 0x00, 0xD0, 0x02
    byte 0x01, 0x00, 0xAA, 0x00, 0x00, 0x00, 0x01, 0x00, 0x90, 0x01, 0x00, 0x00, 0x01, 0x00, 0x90, 0x01
    byte 0xD0, 0x02, 0x01, 0x00, 0x08, 0x02, 0xD0, 0x02, 0x01, 0x00, 0x08, 0x02, 0x00, 0x00, 0x01, 0x00
    byte 0xEE, 0x02, 0x00, 0x00, 0x01, 0x00, 0xEE, 0x02, 0xD0, 0x02, 0x01, 0x00, 0x66, 0x03, 0xD0, 0x02
    byte 0x01, 0x00, 0x66, 0x03, 0x00, 0x00, 0x01, 0x00, 0x32, 0x00, 0x00, 0x00, 0x01, 0x00, 0x32, 0x00
    byte 0x8C, 0x00, 0x01, 0x00, 0x66, 0x03, 0x8C, 0x00, 0x01, 0x00, 0x66, 0x03, 0x00, 0x00, 0x01, 0x00
    byte 0x02, 0x00, 0x00, 0x00, 0x02, 0x00, 0x03, 0x00, 0xB0, 0xFF, 0x00, 0x00, 0x03, 0x00, 0x02, 0x00
    byte 0xC4, 0xFF, 0x00, 0x00
glyf2_primary_pack_end:

// Embedded GLYF v2 Fallback Fixture (1 face: FallbackSans Regular, upem=2048, U+2713 '✓' + U+2318 '⌘')
align 8
glyf2_fallback_pack:
    byte 0x47, 0x4C, 0x59, 0x46, 0x02, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0xA0, 0x02, 0x00, 0x00
    byte 0x37, 0x63, 0xC3, 0xE2, 0x30, 0x00, 0x00, 0x00, 0x40, 0x00, 0x00, 0x00, 0x13, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x54, 0x00, 0x00, 0x00, 0x4C, 0x02, 0x00, 0x00, 0x00, 0x00, 0x90, 0x01, 0x00, 0x00, 0x00, 0x00
    byte 0x46, 0x61, 0x6C, 0x6C, 0x62, 0x61, 0x63, 0x6B, 0x53, 0x61, 0x6E, 0x73, 0x52, 0x65, 0x67, 0x75
    byte 0x6C, 0x61, 0x72, 0x00, 0x00, 0x00, 0x00, 0x00, 0x0C, 0x00, 0x07, 0x00, 0x0C, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x90, 0x01, 0x00, 0x00, 0x00, 0x08, 0x08, 0x07
    byte 0x70, 0xFE, 0x00, 0x00, 0x38, 0x04, 0xC8, 0x05, 0x9C, 0xFF, 0x32, 0x00, 0x0E, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x60, 0x00, 0x00, 0x00, 0x1C, 0x01, 0x00, 0x00
    byte 0x7C, 0x01, 0x00, 0x00, 0x48, 0x00, 0x00, 0x00, 0xC4, 0x01, 0x00, 0x00, 0x88, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x18, 0x23, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00
    byte 0x02, 0x00, 0x00, 0x00, 0x13, 0x27, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00
    byte 0x00, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x80, 0x00, 0x80
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x40, 0x06, 0x64, 0x00, 0xA0, 0x00, 0xC8, 0x00
    byte 0xA0, 0x05, 0x78, 0x05, 0x00, 0x80, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00, 0x20, 0x00, 0x00, 0x00
    byte 0x40, 0x06, 0x64, 0x00, 0xB4, 0x00, 0xB4, 0x00, 0x8C, 0x05, 0x8C, 0x05, 0x00, 0x80, 0x00, 0x80
    byte 0x20, 0x00, 0x00, 0x00, 0x68, 0x00, 0x00, 0x00, 0x01, 0x00, 0x04, 0x00, 0x04, 0x00, 0x00, 0x00
    byte 0xA0, 0x00, 0xC8, 0x00, 0x01, 0x00, 0xA0, 0x00, 0x78, 0x05, 0x01, 0x00, 0xA0, 0x05, 0x78, 0x05
    byte 0x01, 0x00, 0xA0, 0x05, 0xC8, 0x00, 0x01, 0x00, 0x02, 0x00, 0x10, 0x00, 0x08, 0x00, 0x08, 0x00
    byte 0x20, 0x03, 0x8C, 0x05, 0x00, 0x00, 0x8C, 0x05, 0x8C, 0x05, 0x00, 0x00, 0x8C, 0x05, 0x20, 0x03
    byte 0x00, 0x00, 0x8C, 0x05, 0xB4, 0x00, 0x00, 0x00, 0x20, 0x03, 0xB4, 0x00, 0x00, 0x00, 0xB4, 0x00
    byte 0xB4, 0x00, 0x00, 0x00, 0xB4, 0x00, 0x20, 0x03, 0x00, 0x00, 0xB4, 0x00, 0x8C, 0x05, 0x00, 0x00
    byte 0xCC, 0x01, 0x74, 0x04, 0x00, 0x00, 0xCC, 0x01, 0x20, 0x03, 0x00, 0x00, 0xCC, 0x01, 0xCC, 0x01
    byte 0x00, 0x00, 0x20, 0x03, 0xCC, 0x01, 0x00, 0x00, 0x74, 0x04, 0xCC, 0x01, 0x00, 0x00, 0x74, 0x04
    byte 0x20, 0x03, 0x00, 0x00, 0x74, 0x04, 0x74, 0x04, 0x00, 0x00, 0x20, 0x03, 0x74, 0x04, 0x00, 0x00
glyf2_fallback_pack_end:

// Embedded GLYF v2 Mono Fallback Fixture (1 face: FbMono Regular, ROLE_MONO, verified by glyf-tool)
align 8
glyf2_mono_fb_pack:
    byte 0x47, 0x4C, 0x59, 0x46, 0x02, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x3C, 0x02, 0x00, 0x00
    byte 0x49, 0xC0, 0x61, 0x84, 0x30, 0x00, 0x00, 0x00, 0x40, 0x00, 0x00, 0x00, 0x0D, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x50, 0x00, 0x00, 0x00, 0xEC, 0x01, 0x00, 0x00, 0x02, 0x00, 0x90, 0x01, 0x01, 0x00, 0x00, 0x00
    byte 0x46, 0x62, 0x4D, 0x6F, 0x6E, 0x6F, 0x52, 0x65, 0x67, 0x75, 0x6C, 0x61, 0x72, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x06, 0x00, 0x07, 0x00, 0x06, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x02, 0x00, 0x90, 0x01, 0x00, 0x00, 0xE8, 0x03, 0x20, 0x03, 0x38, 0xFF, 0x64, 0x00
    byte 0x08, 0x02, 0xD0, 0x02, 0x9C, 0xFF, 0x32, 0x00, 0x0E, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00
    byte 0x03, 0x00, 0x00, 0x00, 0x60, 0x00, 0x00, 0x00, 0x04, 0x01, 0x00, 0x00, 0x64, 0x01, 0x00, 0x00
    byte 0x48, 0x00, 0x00, 0x00, 0xAC, 0x01, 0x00, 0x00, 0x40, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x00, 0x00, 0x00, 0x58, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    byte 0x00, 0x80, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x58, 0x02, 0x32, 0x00
    byte 0x3C, 0x00, 0x00, 0x00, 0x1C, 0x02, 0xBC, 0x02, 0x00, 0x80, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00
    byte 0x20, 0x00, 0x00, 0x00, 0x58, 0x02, 0x32, 0x00, 0x3C, 0x00, 0x00, 0x00, 0x1C, 0x02, 0xBC, 0x02
    byte 0x00, 0x80, 0x00, 0x80, 0x20, 0x00, 0x00, 0x00, 0x20, 0x00, 0x00, 0x00, 0x01, 0x00, 0x04, 0x00
    byte 0x04, 0x00, 0x00, 0x00, 0x3C, 0x00, 0x00, 0x00, 0x01, 0x00, 0x3C, 0x00, 0xBC, 0x02, 0x01, 0x00
    byte 0x1C, 0x02, 0xBC, 0x02, 0x01, 0x00, 0x1C, 0x02, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x04, 0x00
    byte 0x04, 0x00, 0x00, 0x00, 0x3C, 0x00, 0x00, 0x00, 0x01, 0x00, 0x3C, 0x00, 0xBC, 0x02, 0x01, 0x00
    byte 0x1C, 0x02, 0xBC, 0x02, 0x01, 0x00, 0x1C, 0x02, 0x00, 0x00, 0x01, 0x00
glyf2_mono_fb_pack_end:

align 4096
text_end:

// ============================================================================
// BSS (RW, nobits)
// ============================================================================

disk_pack_buf  = text_end
cache_buf      = disk_pack_buf + PACK_CAP
small_cache    = cache_buf + CACHE_CAP
guard_top      = small_cache + font.MIN_CACHE_BYTES
canvas_buf     = guard_top + GUARD_WORDS * 4
guard_bot      = canvas_buf + CANVAS_PX * 4
ref_canvas_buf = guard_bot + GUARD_WORDS * 4
mut_pack_buf   = ref_canvas_buf + CANVAS_PX * 4
font_svc       = mut_pack_buf + 4096
small_svc      = font_svc + ((font.Service.SIZE + 15) & ~15)
scratch_svc    = small_svc + ((font.Service.SIZE + 15) & ~15)
canvas_surf    = scratch_svc + ((font.Service.SIZE + 15) & ~15)
draw_params   = canvas_surf + 64
line_met      = draw_params + 64
face_inf      = line_met + 64
font_stats    = face_inf + 128
cnt_full      = font_stats + 64
cnt_aa        = cnt_full + 8
cnt_nongray   = cnt_aa + 8
n_pass        = cnt_nongray + 8
n_fail        = n_pass + 8
mem_end       = n_fail + 4096
