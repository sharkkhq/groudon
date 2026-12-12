// user/tests/gfx_host_test.asm — Native Linux x86_64 Host Verification Suite for user/lib/gfx/*
// Build: .kyogre-pinned/kyogre build --target sysv_x64 -I . -o build/gfx_host_test user/tests/gfx_host_test.asm
// Run:   ./build/gfx_host_test

org 0x400000

import "std/abi/elf64.asm" as elf
import "std/gfx/blit.asm" as blit
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/motion.asm" as motion
import "user/lib/gfx/color.asm" as color
import "user/lib/gfx/surface.asm" as surface
import "user/lib/gfx/blur_shadow.asm" as effects
import "user/tests/host_harness.asm" as harness

CANVAS_W = 64
CANVAS_H = 64

ehdr:
    emit elf.elf64_wx_header(entry=_start, base=ehdr, rx_size=text_end - ehdr, rw_off=text_end - ehdr, rw_vaddr=text_end, rw_filesz=0, rw_memsz=mem_end - text_end)

// ============================================================================
// Test Runner Helpers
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
    mov ecx, CANVAS_W * CANVAS_H
.loop:
    mov dword [rsi], edi
    add rsi, 4
    dec rcx
    jnz .loop
    ret

// init_canvas_surf() -> initializes canvas_surf to 64x64 full clip
init_canvas_surf:
    lea rdi, [rip + canvas_surf]
    lea rsi, [rip + canvas_buf]
    mov edx, CANVAS_W
    mov ecx, CANVAS_H
    mov r8d, CANVAS_W
    call blit.surface_init
    ret

// get_pixel(edi=x, esi=y) -> eax=argb32
get_pixel:
    imul esi, CANVAS_W
    add esi, edi
    lea rdx, [rip + canvas_buf]
    mov eax, dword [rdx + rsi * 4]
    ret

// ============================================================================
// Suite 1: user/lib/gfx/math.asm
// ============================================================================

test_math_div_sqrt:
    push rbx
    // divide_unsigned_32
    mov edi, 100
    mov esi, 7
    call math.divide_unsigned_32
    cmp eax, 14
    jne .fail
    mov edi, 42
    xor esi, esi
    call math.divide_unsigned_32
    test eax, eax
    jnz .fail
    mov edi, 0xFFFFFFFF
    mov esi, 2
    call math.divide_unsigned_32
    cmp eax, 0x7FFFFFFF
    jne .fail

    // divide_signed_32 (negatives, div-by-zero, INT32_MIN/-1)
    mov edi, -100
    mov esi, 7
    call math.divide_signed_32
    cmp rax, -14
    jne .fail
    mov edi, 100
    mov esi, -7
    call math.divide_signed_32
    cmp rax, -14
    jne .fail
    mov edi, -100
    mov esi, -7
    call math.divide_signed_32
    cmp rax, 14
    jne .fail
    mov edi, 0x80000000
    mov esi, -1
    call math.divide_signed_32
    mov rbx, -0x80000000
    cmp rax, rbx
    jne .fail
    mov edi, -5
    xor esi, esi
    call math.divide_signed_32
    test rax, rax
    jnz .fail

    // divide_unsigned_64 & divide_signed_64
    mov rdi, 1000000000000
    mov esi, 3
    call math.divide_unsigned_64
    mov rbx, 333333333333
    cmp rax, rbx
    jne .fail
    mov edi, 99
    xor esi, esi
    call math.divide_unsigned_64
    test rax, rax
    jnz .fail

    mov rdi, -1000000000000
    mov esi, 3
    call math.divide_signed_64
    mov rbx, -333333333333
    cmp rax, rbx
    jne .fail
    mov edi, 1
    shl rdi, 63
    mov rsi, -1
    call math.divide_signed_64
    mov ebx, 1
    shl rbx, 63
    cmp rax, rbx
    jne .fail

    // isqrt_32 & isqrt_64
    xor edi, edi
    call math.isqrt_32
    test eax, eax
    jnz .fail
    mov edi, 15
    call math.isqrt_32
    cmp eax, 3
    jne .fail
    mov edi, 16
    call math.isqrt_32
    cmp eax, 4
    jne .fail
    mov edi, 0xFFFFFFFF
    call math.isqrt_32
    cmp eax, 65535
    jne .fail

    mov rdi, 1000000000000
    call math.isqrt_64
    cmp rax, 1000000
    jne .fail
    mov rdi, 999999999999
    call math.isqrt_64
    cmp rax, 999999
    jne .fail

    lea rdi, [rip + tn_math_div]
    mov rsi, tn_math_div_e - tn_math_div
    call record_pass
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_math_div]
    mov rsi, tn_math_div_e - tn_math_div
    call record_fail
    pop rbx
    ret

test_math_scale_fixed:
    push rbx
    // scale_q16
    mov edi, 100
    mov esi, 98304              // 1.5x
    call math.scale_q16
    cmp rax, 150
    jne .fail
    mov edi, 1
    mov esi, 98304
    call math.scale_q16
    cmp rax, 2
    jne .fail
    mov edi, -1
    mov esi, 98304
    call math.scale_q16
    cmp rax, -2
    jne .fail
    mov edi, -10
    mov esi, 131072             // 2.0x
    call math.scale_q16
    cmp rax, -20
    jne .fail

    // scale_q16_min1
    xor edi, edi
    mov esi, 65536
    call math.scale_q16_min1
    cmp rax, 1
    jne .fail
    mov edi, -5
    mov esi, 65536
    call math.scale_q16_min1
    cmp rax, 1
    jne .fail
    mov edi, 1
    mov esi, 16384              // 0.25x -> rounds to 0, clamped to 1
    call math.scale_q16_min1
    cmp rax, 1
    jne .fail
    mov edi, 10
    mov esi, 131072
    call math.scale_q16_min1
    cmp rax, 20
    jne .fail

    // px_to_pt_q8 & px_to_pt
    mov edi, 150
    mov esi, 98304              // 1.5x -> 100.0 pt = 25600 Q24.8
    call math.px_to_pt_q8
    cmp rax, 25600
    jne .fail
    mov edi, -3
    mov esi, 131072             // 2.0x -> -1.5 pt = -384 Q24.8
    call math.px_to_pt_q8
    cmp rax, -384
    jne .fail
    mov edi, 3
    mov esi, 131072
    call math.px_to_pt
    cmp rax, 2
    jne .fail
    mov edi, -3
    mov esi, 131072
    call math.px_to_pt
    cmp rax, -2
    jne .fail

    // fixed_mul_q16: 1.5 * 2.5 = 3.75 (245760), ovf=0
    mov edi, 98304
    mov esi, 163840
    call math.fixed_mul_q16
    test rdx, rdx
    jnz .fail
    cmp rax, 245760
    jne .fail

    // fixed_mul_q16: -2.0 * 3.0 = -6.0, ovf=0
    mov rdi, -131072
    mov esi, 196608
    call math.fixed_mul_q16
    test rdx, rdx
    jnz .fail
    cmp rax, -393216
    jne .fail

    // fixed_mul_q16: boundary FIXED_MAX * 1.0 -> ok; FIXED_MAX * 2.0 -> overflow!
    mov rdi, math.FIXED_MAX
    mov esi, math.FIXED_ONE
    call math.fixed_mul_q16
    test rdx, rdx
    jnz .fail
    mov rbx, math.FIXED_MAX
    cmp rax, rbx
    jne .fail

    mov rdi, math.FIXED_MAX
    mov esi, 131072
    call math.fixed_mul_q16
    cmp rdx, 1
    jne .fail

    // 128-bit high-word overflow: (1 << 40) * (1 << 40) -> overflow!
    mov edi, 1
    shl rdi, 40
    mov rsi, rdi
    call math.fixed_mul_q16
    cmp rdx, 1
    jne .fail

    // fixed_div_q16: 1.0 / 2.0 = 0.5; -1.0 / 0.5 = -2.0; div-by-0 -> ovf=1; overflow -> ovf=1
    mov edi, 65536
    mov esi, 131072
    call math.fixed_div_q16
    test rdx, rdx
    jnz .fail
    cmp rax, 32768
    jne .fail

    mov rdi, -65536
    mov esi, 32768
    call math.fixed_div_q16
    test rdx, rdx
    jnz .fail
    cmp rax, -131072
    jne .fail

    mov edi, 65536
    xor esi, esi
    call math.fixed_div_q16
    cmp rdx, 1
    jne .fail

    mov rdi, math.FIXED_MAX
    mov esi, 1
    call math.fixed_div_q16
    cmp rdx, 1
    jne .fail

    // read_le16_u, read_le16_s, read_le32_u (unaligned offsets + sign extension)
    lea rdi, [rip + le_test_bytes]
    mov esi, 1
    call math.read_le16_u
    cmp rax, 0xFFFE
    jne .fail

    lea rdi, [rip + le_test_bytes]
    mov esi, 1
    call math.read_le16_s
    cmp rax, -2
    jne .fail

    lea rdi, [rip + le_test_bytes]
    mov esi, 3
    call math.read_le32_u
    mov ebx, 0xDEADBEEF
    cmp rax, rbx
    jne .fail

    lea rdi, [rip + tn_math_scale]
    mov rsi, tn_math_scale_e - tn_math_scale
    call record_pass
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_math_scale]
    mov rsi, tn_math_scale_e - tn_math_scale
    call record_fail
    pop rbx
    ret

// Helper: check_near(rax=got, rdi=expected, rsi=tol) -> ZF=1 if |got - expected| <= tol, else ZF=0
check_near:
    sub rax, rdi
    jge .pos
    neg rax
.pos:
    cmp rax, rsi
    jle .ok
    or eax, 1               // clear ZF
    ret
.ok:
    xor eax, eax            // set ZF
    ret

test_math_trig:
    // sine_degrees_q16 at 0, 30, 45, 90, 180, 270, -90, 450, 30.5, 89.5
    xor rdi, rdi
    call math.sine_degrees_q16
    test rax, rax
    jnz .fail

    mov edi, 30 * 65536
    call math.sine_degrees_q16
    mov edi, 32768
    mov esi, 2
    call check_near
    jnz .fail

    mov edi, 45 * 65536
    call math.sine_degrees_q16
    mov edi, 46341
    mov esi, 2
    call check_near
    jnz .fail

    mov edi, 90 * 65536
    call math.sine_degrees_q16
    cmp rax, 65536
    jne .fail

    mov edi, 180 * 65536
    call math.sine_degrees_q16
    test rax, rax
    jnz .fail

    mov edi, 270 * 65536
    call math.sine_degrees_q16
    cmp rax, -65536
    jne .fail

    mov rdi, -90 * 65536
    call math.sine_degrees_q16
    cmp rax, -65536
    jne .fail

    mov edi, 450 * 65536
    call math.sine_degrees_q16
    cmp rax, 65536
    jne .fail

    // Fractional angles: 30.5 deg -> 33262; 89.5 deg -> 65534 (error <= 2/65536!)
    mov edi, 30 * 65536 + 32768
    call math.sine_degrees_q16
    mov edi, 33262
    mov esi, 2
    call check_near
    jnz .fail

    mov edi, 89 * 65536 + 32768
    call math.sine_degrees_q16
    mov edi, 65534
    mov esi, 2
    call check_near
    jnz .fail

    // cosine_degrees_q16 at 0, 60, 90, 180, -90
    xor edi, edi
    call math.cosine_degrees_q16
    cmp rax, 65536
    jne .fail

    mov edi, 60 * 65536
    call math.cosine_degrees_q16
    mov edi, 32768
    mov esi, 2
    call check_near
    jnz .fail

    mov edi, 90 * 65536
    call math.cosine_degrees_q16
    test rax, rax
    jnz .fail

    mov edi, 180 * 65536
    call math.cosine_degrees_q16
    cmp rax, -65536
    jne .fail

    mov rdi, -90 * 65536
    call math.cosine_degrees_q16
    test rax, rax
    jnz .fail

    // atan2_degrees_q16 across all 4 quadrants + axes (dy, dx)
    xor edi, edi
    mov esi, 10
    call math.atan2_degrees_q16
    test rax, rax
    jnz .fail

    mov edi, 10
    mov esi, 10
    call math.atan2_degrees_q16
    cmp rax, 45 * 65536
    jne .fail

    mov edi, 10
    xor esi, esi
    call math.atan2_degrees_q16
    cmp rax, 90 * 65536
    jne .fail

    mov edi, 10
    mov rsi, -10
    call math.atan2_degrees_q16
    cmp rax, 135 * 65536
    jne .fail

    xor edi, edi
    mov rsi, -10
    call math.atan2_degrees_q16
    cmp rax, 180 * 65536
    jne .fail

    mov rdi, -10
    mov rsi, -10
    call math.atan2_degrees_q16
    cmp rax, 225 * 65536
    jne .fail

    mov rdi, -10
    xor esi, esi
    call math.atan2_degrees_q16
    cmp rax, 270 * 65536
    jne .fail

    mov rdi, -10
    mov esi, 10
    call math.atan2_degrees_q16
    cmp rax, 315 * 65536
    jne .fail

    // Non-diagonal Q1: atan2(1000, 1732) ~= 30.0 deg (1966080 Q16, tol 128)
    mov edi, 1000
    mov esi, 1732
    call math.atan2_degrees_q16
    mov edi, 30 * 65536
    mov esi, 256
    call check_near
    jnz .fail

    // Non-diagonal Q3: atan2(-1000, -1732) ~= 210.0 deg
    mov rdi, -1000
    mov rsi, -1732
    call math.atan2_degrees_q16
    mov edi, 210 * 65536
    mov esi, 256
    call check_near
    jnz .fail

    lea rdi, [rip + tn_math_trig]
    mov rsi, tn_math_trig_e - tn_math_trig
    call record_pass
    ret
.fail:
    lea rdi, [rip + tn_math_trig]
    mov rsi, tn_math_trig_e - tn_math_trig
    call record_fail
    ret

// ============================================================================
// Suite 2: user/lib/gfx/color.asm
// ============================================================================

test_color_roundtrip:
    push rbx
    xor ebx, ebx
.loop:
    cmp ebx, 256
    jae .bounds
    mov edi, ebx
    call color.to_linear12
    mov edi, eax
    call color.from_linear12
    cmp eax, ebx
    jne .fail
    inc ebx
    jmp .loop
.bounds:
    // Endpoint & clamp checks
    xor edi, edi
    call color.to_linear12
    test eax, eax
    jnz .fail
    mov edi, 255
    call color.to_linear12
    cmp eax, 4095
    jne .fail
    mov edi, 999
    call color.to_linear12
    cmp eax, 4095
    jne .fail
    mov edi, 9999
    call color.from_linear12
    cmp eax, 255
    jne .fail

    lea rdi, [rip + tn_color_rt]
    mov rsi, tn_color_rt_e - tn_color_rt
    call record_pass
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_color_rt]
    mov rsi, tn_color_rt_e - tn_color_rt
    call record_fail
    pop rbx
    ret

test_color_accents:
    push rbx
    push r12
    push r13
    lea r12, [rip + expected_accents]
    xor ebx, ebx                // accent 0..7
.acc_loop:
    cmp ebx, 8
    jae .fallback
    xor r13d, r13d              // shade 0..4
.sh_loop:
    cmp r13d, 5
    jae .next_acc
    mov edi, ebx
    mov esi, r13d
    call color.accent_shade
    mov ecx, dword [r12]
    cmp eax, ecx
    jne .fail
    add r12, 4
    inc r13d
    jmp .sh_loop
.next_acc:
    inc ebx
    jmp .acc_loop

.fallback:
    mov edi, 9
    mov esi, 2
    call color.accent_shade
    cmp eax, 0xFF3689E6
    jne .fail
    mov edi, 0
    mov esi, 7
    call color.accent_shade
    cmp eax, 0xFF3689E6
    jne .fail

    lea rdi, [rip + tn_color_acc]
    mov rsi, tn_color_acc_e - tn_color_acc
    call record_pass
    pop r13
    pop r12
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_color_acc]
    mov rsi, tn_color_acc_e - tn_color_acc
    call record_fail
    pop r13
    pop r12
    pop rbx
    ret

test_color_blending:
    // Linear-light midpoint: #FFFFFF over #000000 at 50% (cov=128) MUST be #FFBCBCBC (NOT #808080!)
    mov edi, 0xFF000000
    mov esi, 0xFFFFFFFF
    mov edx, 128
    call color.blend_linear_over
    cmp eax, 0xFFBCBCBC
    jne .fail

    // Coverage 0 -> exact dst; coverage 255 -> exact opaque src
    mov edi, 0xFF112233
    mov esi, 0xFFAABBCC
    xor edx, edx
    call color.blend_linear_over
    cmp eax, 0xFF112233
    jne .fail

    mov edi, 0xFF112233
    mov esi, 0xFFAABBCC
    mov edx, 255
    call color.blend_linear_over
    cmp eax, 0xFFAABBCC
    jne .fail

    // Translucent over transparent preserves RGB with effective alpha
    xor edi, edi
    mov esi, 0xFFFF0000
    mov edx, 128
    call color.blend_linear_over
    cmp eax, 0x80FF0000
    jne .fail

    // Translucent over translucent: 50% white over 50% black -> out_a = 192 (0xC0), linear R=G=B ~= 214 (2/3 linear light!)
    mov edi, 0x80000000
    mov esi, 0x80FFFFFF
    mov edx, 255
    call color.blend_linear_over
    mov ecx, eax
    shr ecx, 24
    cmp ecx, 191
    jb .fail
    cmp ecx, 193
    ja .fail
    and eax, 0xFF
    cmp eax, 210
    jb .fail
    cmp eax, 218
    ja .fail

    // Straight sRGB blend at alpha=128 gives #FF808080
    mov edi, 0xFF000000
    mov esi, 0x00FFFFFF
    mov edx, 128
    call color.blend_straight_over
    cmp eax, 0xFF808080
    jne .fail

    // Linear gradient lerp midpoint black -> white = ~#FFBCBCBC (0xBB..0xBC)
    mov edi, 0xFF000000
    mov esi, 0xFFFFFFFF
    mov edx, 32768
    call color.lerp_linear_rgb
    cmp eax, 0xFFBCBCBC
    jne .fail

    // Premultiplied fade-to-transparent preserves pure white RGB with zero dark halo!
    mov edi, 0xFFFFFFFF
    xor esi, esi
    mov edx, 32768
    call color.lerp_linear_rgb
    mov ecx, eax
    and ecx, 0x00FFFFFF
    cmp ecx, 0x00FFFFFF
    jne .fail
    shr eax, 24
    cmp eax, 127
    jb .fail
    cmp eax, 128
    ja .fail

    lea rdi, [rip + tn_color_blend]
    mov rsi, tn_color_blend_e - tn_color_blend
    call record_pass
    ret
.fail:
    lea rdi, [rip + tn_color_blend]
    mov rsi, tn_color_blend_e - tn_color_blend
    call record_fail
    ret

// ============================================================================
// Suite 3: user/lib/gfx/surface.asm
// ============================================================================

test_surface_bordered_box:
    push rbx
    mov edi, 0xFF202020
    call clear_canvas
    call init_canvas_surf

    // Fill RoundedBoxSpec at (10, 10, 40, 30, radius=6)
    lea rsi, [rip + box_spec]
    mov dword [rsi + surface.RoundedBoxSpec.x], 10
    mov dword [rsi + surface.RoundedBoxSpec.y], 10
    mov dword [rsi + surface.RoundedBoxSpec.width], 40
    mov dword [rsi + surface.RoundedBoxSpec.height], 30
    mov dword [rsi + surface.RoundedBoxSpec.radius_px], 6
    mov dword [rsi + surface.RoundedBoxSpec._pad], 0
    mov dword [rsi + surface.RoundedBoxSpec.fill_top], 0xFFE0E0E0
    mov dword [rsi + surface.RoundedBoxSpec.fill_bottom], 0xFFA0A0A0
    mov dword [rsi + surface.RoundedBoxSpec.border_color], 0xFF101010
    mov dword [rsi + surface.RoundedBoxSpec.highlight_color], 0xFFFFFFFF

    lea rdi, [rip + canvas_surf]
    lea rsi, [rip + box_spec]
    call surface.draw_bordered_box

    // 1. Outer rounded corner pixel (10, 10) must remain untouched background 0xFF202020
    mov edi, 10
    mov esi, 10
    call get_pixel
    cmp eax, 0xFF202020
    jne .fail

    // 1b. Curved corner edge pixel (11, 12) must have AA blend strictly between background and box!
    mov edi, 11
    mov esi, 12
    call get_pixel
    cmp eax, 0xFF202020
    je .fail
    cmp eax, 0xFF101010
    je .fail

    // 2. Top border (30, 10), bottom border (30, 39), left (10, 25), right (49, 25) == 0xFF101010
    mov edi, 30
    mov esi, 10
    call get_pixel
    cmp eax, 0xFF101010
    jne .fail
    mov edi, 30
    mov esi, 39
    call get_pixel
    cmp eax, 0xFF101010
    jne .fail
    mov edi, 10
    mov esi, 25
    call get_pixel
    cmp eax, 0xFF101010
    jne .fail
    mov edi, 49
    mov esi, 25
    call get_pixel
    cmp eax, 0xFF101010
    jne .fail

    // 3. Top inner highlight row (30, 11) == 0xFFFFFFFF
    mov edi, 30
    mov esi, 11
    call get_pixel
    cmp eax, 0xFFFFFFFF
    jne .fail

    // 4. Interior vertical gradient: (30, 14) strictly brighter than (30, 35)
    mov edi, 30
    mov esi, 14
    call get_pixel
    and eax, 0xFF
    mov ebx, eax
    mov edi, 30
    mov esi, 35
    call get_pixel
    and eax, 0xFF
    cmp ebx, eax
    jbe .fail
    cmp eax, 0xA0
    jb .fail
    cmp ebx, 0xE0
    ja .fail

    // 5. Clipping check: set clip to [20, 40) x [20, 30), draw full-canvas rounded box,
    //    verify pixel (5, 5) outside clip stays 0xFF202020!
    lea rdi, [rip + canvas_surf]
    mov esi, 20
    mov edx, 20
    mov ecx, 40
    mov r8d, 30
    call blit.set_clip

    lea rsi, [rip + box_spec]
    mov dword [rsi + surface.RoundedBoxSpec.x], 0
    mov dword [rsi + surface.RoundedBoxSpec.y], 0
    mov dword [rsi + surface.RoundedBoxSpec.width], 64
    mov dword [rsi + surface.RoundedBoxSpec.height], 64
    mov dword [rsi + surface.RoundedBoxSpec.radius_px], 4
    mov dword [rsi + surface.RoundedBoxSpec.fill_top], 0xFFFF0000
    mov dword [rsi + surface.RoundedBoxSpec.fill_bottom], 0xFFFF0000
    lea rdi, [rip + canvas_surf]
    call surface.draw_rounded_box

    mov edi, 5
    mov esi, 5
    call get_pixel
    cmp eax, 0xFF202020
    jne .fail
    mov edi, 25
    mov esi, 25
    call get_pixel
    cmp eax, 0xFFFF0000
    jne .fail

    lea rdi, [rip + tn_surf_box]
    mov rsi, tn_surf_box_e - tn_surf_box
    call record_pass
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_surf_box]
    mov rsi, tn_surf_box_e - tn_surf_box
    call record_fail
    pop rbx
    ret

test_surface_line:
    mov edi, 0xFF000000
    call clear_canvas
    call init_canvas_surf

    // Draw diagonal white line from (4, 4) to (28, 28) in Q4 with thickness 2.0 px (32 Q4)
    // Note: 7th argument argb passed on stack per sysv_x64 ABI!
    sub rsp, 16
    mov dword [rsp], 0xFFFFFFFF
    lea rdi, [rip + canvas_surf]
    mov esi, 4 * 16
    mov edx, 4 * 16
    mov ecx, 28 * 16
    mov r8d, 28 * 16
    mov r9d, 32
    call surface.draw_line_segment
    add rsp, 16

    // Center pixel (16, 16) must be full white 0xFFFFFFFF
    mov edi, 16
    mov esi, 16
    call get_pixel
    cmp eax, 0xFFFFFFFF
    jne .fail

    // Adjacent diagonal AA pixel (17, 15) must have partial coverage (0 < R < 255)
    mov edi, 17
    mov esi, 15
    call get_pixel
    and eax, 0xFF
    test eax, eax
    jz .fail
    cmp eax, 255
    jae .fail

    // Far pixel (4, 28) must remain pure black 0xFF000000
    mov edi, 4
    mov esi, 28
    call get_pixel
    cmp eax, 0xFF000000
    jne .fail

    lea rdi, [rip + tn_surf_line]
    mov rsi, tn_surf_line_e - tn_surf_line
    call record_pass
    ret
.fail:
    lea rdi, [rip + tn_surf_line]
    mov rsi, tn_surf_line_e - tn_surf_line
    call record_fail
    ret

test_surface_blit_retina:
    // Build 4x4 source texture: top-left=red, top-right=green, bottom-left=blue, bottom-right=white (2x2 quadrants)
    lea rdi, [rip + src_tex]
    mov dword [rdi + 0],  0xFFFF0000
    mov dword [rdi + 4],  0xFFFF0000
    mov dword [rdi + 8],  0xFF00FF00
    mov dword [rdi + 12], 0xFF00FF00
    mov dword [rdi + 16], 0xFFFF0000
    mov dword [rdi + 20], 0xFFFF0000
    mov dword [rdi + 24], 0xFF00FF00
    mov dword [rdi + 28], 0xFF00FF00
    mov dword [rdi + 32], 0xFF0000FF
    mov dword [rdi + 36], 0xFF0000FF
    mov dword [rdi + 40], 0xFFFFFFFF
    mov dword [rdi + 44], 0xFFFFFFFF
    mov dword [rdi + 48], 0xFF0000FF
    mov dword [rdi + 52], 0xFF0000FF
    mov dword [rdi + 56], 0xFFFFFFFF
    mov dword [rdi + 60], 0xFFFFFFFF

    mov edi, 0xFF111111
    call clear_canvas
    call init_canvas_surf

    // 1. 1:1 opaque blit at (2, 2)
    lea rsi, [rip + blit_spec]
    lea rax, [rip + src_tex]
    mov qword [rsi + surface.RetinaBlitSpec.src_pixels], rax
    mov dword [rsi + surface.RetinaBlitSpec.src_width], 4
    mov dword [rsi + surface.RetinaBlitSpec.src_height], 4
    mov dword [rsi + surface.RetinaBlitSpec.src_stride_px], 4
    mov dword [rsi + surface.RetinaBlitSpec.dst_x], 2
    mov dword [rsi + surface.RetinaBlitSpec.dst_y], 2
    mov dword [rsi + surface.RetinaBlitSpec.dst_width], 4
    mov dword [rsi + surface.RetinaBlitSpec.dst_height], 4
    mov dword [rsi + surface.RetinaBlitSpec.corner_radius], 0
    mov dword [rsi + surface.RetinaBlitSpec.flags], 0
    lea rdi, [rip + canvas_surf]
    call surface.blit_retina

    mov edi, 2
    mov esi, 2
    call get_pixel
    cmp eax, 0xFFFF0000
    jne .fail
    mov edi, 5
    mov esi, 5
    call get_pixel
    cmp eax, 0xFFFFFFFF
    jne .fail

    // 2. 2x scaled nearest blit (4x4 -> 8x8) at (16, 16)
    lea rsi, [rip + blit_spec]
    mov dword [rsi + surface.RetinaBlitSpec.dst_x], 16
    mov dword [rsi + surface.RetinaBlitSpec.dst_y], 16
    mov dword [rsi + surface.RetinaBlitSpec.dst_width], 8
    mov dword [rsi + surface.RetinaBlitSpec.dst_height], 8
    mov dword [rsi + surface.RetinaBlitSpec.corner_radius], 0
    mov dword [rsi + surface.RetinaBlitSpec.flags], 0
    lea rdi, [rip + canvas_surf]
    call surface.blit_retina

    mov edi, 16
    mov esi, 16
    call get_pixel
    cmp eax, 0xFFFF0000
    jne .fail
    mov edi, 19
    mov esi, 19
    call get_pixel
    cmp eax, 0xFFFF0000
    jne .fail
    mov edi, 20
    mov esi, 16
    call get_pixel
    cmp eax, 0xFF00FF00
    jne .fail
    mov edi, 23
    mov esi, 23
    call get_pixel
    cmp eax, 0xFFFFFFFF
    jne .fail

    // 3. 4x scaled bilinear + AA rounded corner clip (4x4 -> 16x16, r=6) at (32, 32)
    lea rsi, [rip + blit_spec]
    mov dword [rsi + surface.RetinaBlitSpec.dst_x], 32
    mov dword [rsi + surface.RetinaBlitSpec.dst_y], 32
    mov dword [rsi + surface.RetinaBlitSpec.dst_width], 16
    mov dword [rsi + surface.RetinaBlitSpec.dst_height], 16
    mov dword [rsi + surface.RetinaBlitSpec.corner_radius], 6
    mov dword [rsi + surface.RetinaBlitSpec.flags], surface.BLIT_FLAG_BILINEAR
    lea rdi, [rip + canvas_surf]
    call surface.blit_retina

    // Outer corner (32, 32) must remain untouched 0xFF111111
    mov edi, 32
    mov esi, 32
    call get_pixel
    cmp eax, 0xFF111111
    jne .fail
    // Inside bottom-right white quadrant (44, 44) must be white (or bright)
    mov edi, 43
    mov esi, 43
    call get_pixel
    cmp eax, 0xFFFFFFFF
    jne .fail

    lea rdi, [rip + tn_surf_blit]
    mov rsi, tn_surf_blit_e - tn_surf_blit
    call record_pass
    ret
.fail:
    lea rdi, [rip + tn_surf_blit]
    mov rsi, tn_surf_blit_e - tn_surf_blit
    call record_fail
    ret

// ============================================================================
// Suite 4: user/lib/gfx/blur_shadow.asm
// ============================================================================

test_blur_separable:
    push rbx
    push r12
    // 1. Uniform-color preservation across 32x32 with radius=5
    lea rdi, [rip + blur_buf]
    mov ecx, 32 * 32
.u_fill:
    mov dword [rdi], 0xCC804020
    add rdi, 4
    dec rcx
    jnz .u_fill

    lea rdi, [rip + blur_buf]
    mov esi, 32
    mov edx, 32
    mov ecx, 32
    mov r8d, 5
    lea r9, [rip + scratch_buf]
    call effects.blur_box_separable

    lea rdi, [rip + blur_buf]
    mov ecx, 32 * 32
.u_chk:
    cmp dword [rdi], 0xCC804020
    jne .fail
    add rdi, 4
    dec rcx
    jnz .u_chk

    // 2. Impulse response: single white pixel at (16, 16) blurred with radius=2 (5x5 kernel)
    lea rdi, [rip + blur_buf]
    mov ecx, 32 * 32
.z_fill:
    mov dword [rdi], 0
    add rdi, 4
    dec rcx
    jnz .z_fill

    lea rdi, [rip + blur_buf]
    mov dword [rdi + (16 * 32 + 16) * 4], 0xFFFFFFFF

    lea rdi, [rip + blur_buf]
    mov esi, 32
    mov edx, 32
    mov ecx, 32
    mov r8d, 2
    lea r9, [rip + scratch_buf]
    call effects.blur_box_separable

    // Verify every pixel: inside [14..18] x [14..18] == 0x0A0A0A0A, outside == 0
    xor ebx, ebx                // y = 0..31
.imp_y:
    cmp ebx, 32
    jae .imp_ok
    xor r12d, r12d              // x = 0..31
.imp_x:
    cmp r12d, 32
    jae .imp_next_y
    mov eax, ebx
    shl eax, 5
    add eax, r12d
    lea rdx, [rip + blur_buf]
    mov ecx, dword [rdx + rax * 4]
    // Check if 14 <= x <= 18 && 14 <= y <= 18
    cmp r12d, 14
    jb .exp_zero
    cmp r12d, 18
    ja .exp_zero
    cmp ebx, 14
    jb .exp_zero
    cmp ebx, 18
    ja .exp_zero
    cmp ecx, 0x0A0A0A0A
    jne .fail
    jmp .imp_next_x
.exp_zero:
    test ecx, ecx
    jnz .fail
.imp_next_x:
    inc r12d
    jmp .imp_x
.imp_next_y:
    inc ebx
    jmp .imp_y

.imp_ok:
    lea rdi, [rip + tn_blur]
    mov rsi, tn_blur_e - tn_blur
    call record_pass
    pop r12
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_blur]
    mov rsi, tn_blur_e - tn_blur
    call record_fail
    pop r12
    pop rbx
    ret

test_elevation_shadow:
    push rbx
    push r12
    mov edi, 0xFFFFFFFF
    call clear_canvas
    call init_canvas_surf

    // Caster box at (16, 12, 32, 24, r=4, offset_y=4, spread=10, alpha=180)
    // Opaque skip interior: [20, 44) x [16, 32)
    // Shadow bottom edge: y = 12 + 4 + 24 = 40; outer limit y = 50
    lea rsi, [rip + shadow_spec]
    mov dword [rsi + effects.ShadowSpec.x], 16
    mov dword [rsi + effects.ShadowSpec.y], 12
    mov dword [rsi + effects.ShadowSpec.width], 32
    mov dword [rsi + effects.ShadowSpec.height], 24
    mov dword [rsi + effects.ShadowSpec.corner_radius], 4
    mov dword [rsi + effects.ShadowSpec.offset_y], 4
    mov dword [rsi + effects.ShadowSpec.spread], 10
    mov dword [rsi + effects.ShadowSpec.alpha], 180

    lea rdi, [rip + canvas_surf]
    call effects.draw_elevation_shadow

    // 1. Full caster rounded-rect cutout: center, edge strips & corner interior MUST be untouched 0xFFFFFFFF
    //    (prevents dark shadow bleeding behind translucent dock capsules and tooltips)
    mov edi, 32
    mov esi, 24
    call get_pixel
    cmp eax, 0xFFFFFFFF
    jne .fail
    mov edi, 17                 // left edge strip inside caster [16, 48)
    mov esi, 24
    call get_pixel
    cmp eax, 0xFFFFFFFF
    jne .fail
    mov edi, 46                 // right edge strip inside caster
    mov esi, 24
    call get_pixel
    cmp eax, 0xFFFFFFFF
    jne .fail
    mov edi, 32
    mov esi, 13                 // top edge strip inside caster [12, 36)
    call get_pixel
    cmp eax, 0xFFFFFFFF
    jne .fail
    mov edi, 32
    mov esi, 35                 // bottom edge strip inside caster
    call get_pixel
    cmp eax, 0xFFFFFFFF
    jne .fail
    mov edi, 19                 // inside TL rounded corner arc (r=4 around (20, 16))
    mov esi, 15
    call get_pixel
    cmp eax, 0xFFFFFFFF
    jne .fail
    mov edi, 16                 // outside TL rounded corner arc -> MUST receive shadow (< 0xFFFFFFFF)
    mov esi, 12
    call get_pixel
    cmp eax, 0xFFFFFFFF
    je .fail

    // 2. Monotonic falloff below shadow bottom edge (x=32, y=40, 42, 44, 46, 48, 52)
    // Closer to caster -> darker (smaller blue/RGB channel)
    mov edi, 32
    mov esi, 40
    call get_pixel
    and eax, 0xFF
    mov ebx, eax                // y=40 (darkest)
    cmp ebx, 200
    jae .fail                   // must actually darken noticeably

    mov edi, 32
    mov esi, 42
    call get_pixel
    and eax, 0xFF
    cmp eax, ebx
    jbe .fail
    mov ebx, eax

    mov edi, 32
    mov esi, 44
    call get_pixel
    and eax, 0xFF
    cmp eax, ebx
    jbe .fail
    mov ebx, eax

    mov edi, 32
    mov esi, 46
    call get_pixel
    and eax, 0xFF
    cmp eax, ebx
    jbe .fail
    mov ebx, eax

    mov edi, 32
    mov esi, 48
    call get_pixel
    and eax, 0xFF
    cmp eax, ebx
    jbe .fail

    // 3. Outside spread (x=32, y=55) MUST be untouched 0xFFFFFFFF
    mov edi, 32
    mov esi, 55
    call get_pixel
    cmp eax, 0xFFFFFFFF
    jne .fail

    lea rdi, [rip + tn_shadow]
    mov rsi, tn_shadow_e - tn_shadow
    call record_pass
    pop r12
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_shadow]
    mov rsi, tn_shadow_e - tn_shadow
    call record_fail
    pop r12
    pop rbx
    ret

test_surface_padding_box_and_bevel:
    push rbx
    push r12
    // 1. Padding-box border test: #FFFFFF fill on #FAFAFA dst with 0x64000000 (39% linear black) border.
    //    Straight border MUST composite over dst (#FAFAFA -> #C8C8C8, <= 0xC9), NOT over fill (#FFFFFF -> #CDCDCD).
    mov edi, 0xFFFAFAFA
    call clear_canvas
    call init_canvas_surf

    lea rsi, [rip + corner_spec]
    mov dword [rsi + surface.CornerBoxSpec.x], 8
    mov dword [rsi + surface.CornerBoxSpec.y], 8
    mov dword [rsi + surface.CornerBoxSpec.width], 40
    mov dword [rsi + surface.CornerBoxSpec.height], 28
    mov dword [rsi + surface.CornerBoxSpec.radius_tl], 4
    mov dword [rsi + surface.CornerBoxSpec.radius_tr], 4
    mov dword [rsi + surface.CornerBoxSpec.radius_br], 4
    mov dword [rsi + surface.CornerBoxSpec.radius_bl], 4
    mov dword [rsi + surface.CornerBoxSpec.fill_top_argb], 0xFFFFFFFF
    mov dword [rsi + surface.CornerBoxSpec.fill_bottom_argb], 0xFFFFFFFF
    mov dword [rsi + surface.CornerBoxSpec.border_argb], 0x64000000
    mov dword [rsi + surface.CornerBoxSpec.border_width_px], 1
    mov dword [rsi + surface.CornerBoxSpec.border_sides_mask], surface.BORDER_SIDE_ALL
    mov dword [rsi + surface.CornerBoxSpec.inner_highlight_argb], 0

    lea rdi, [rip + canvas_surf]
    call surface.draw_bordered_box_ex

    // Top straight border (28, 8): linear 39% black over #FAFAFA -> ~0xC8 (strictly <= 0xCA, not 0xCD)
    mov edi, 28
    mov esi, 8
    call get_pixel
    and eax, 0xFF
    cmp eax, 0xC6
    jb .fail
    cmp eax, 0xCA
    ja .fail

    // Interior (28, 20) == pure white 0xFFFFFFFF
    mov edi, 28
    mov esi, 20
    call get_pixel
    cmp eax, 0xFFFFFFFF
    jne .fail

    // 2. 4-sided Pantheon outset bevel test on #FFE0E0E0 box with 0xCCFFFFFF highlight:
    //    top (28, 9) > bottom (28, 34) > left/right sides (9, 20) > interior (28, 20 == 0xE0)
    mov edi, 0xFFFAFAFA
    call clear_canvas
    lea rsi, [rip + corner_spec]
    mov dword [rsi + surface.CornerBoxSpec.fill_top_argb], 0xFFE0E0E0
    mov dword [rsi + surface.CornerBoxSpec.fill_bottom_argb], 0xFFE0E0E0
    mov dword [rsi + surface.CornerBoxSpec.border_sides_mask], surface.BORDER_SIDE_ALL | surface.BOX_FLAG_OUTSET_BEVEL
    mov dword [rsi + surface.CornerBoxSpec.inner_highlight_argb], 0xCCFFFFFF
    lea rdi, [rip + canvas_surf]
    call surface.draw_bordered_box_ex

    mov edi, 28
    mov esi, 9                  // top inner bevel
    call get_pixel
    and eax, 0xFF
    mov ebx, eax
    mov edi, 28
    mov esi, 34                 // bottom inner bevel (y=8+28-2=34)
    call get_pixel
    and eax, 0xFF
    mov r12d, eax
    cmp ebx, r12d               // top > bottom
    jbe .fail

    mov edi, 9                  // left inner bevel (x=8+1=9)
    mov esi, 20
    call get_pixel
    and eax, 0xFF
    cmp r12d, eax               // bottom > side
    jbe .fail
    cmp eax, 0xE0               // side > interior 0xE0
    jbe .fail

    // 3. 4-sided recessed inset rim test on #FFFFFFFF entry with 0x38000000 dark rim:
    //    top (28, 9) < side (9, 20) < interior (28, 20 == 0xFF)
    mov edi, 0xFFFAFAFA
    call clear_canvas
    lea rsi, [rip + corner_spec]
    mov dword [rsi + surface.CornerBoxSpec.fill_top_argb], 0xFFFFFFFF
    mov dword [rsi + surface.CornerBoxSpec.fill_bottom_argb], 0xFFFFFFFF
    mov dword [rsi + surface.CornerBoxSpec.border_sides_mask], surface.BORDER_SIDE_ALL | surface.BOX_FLAG_INSET_RIM
    mov dword [rsi + surface.CornerBoxSpec.inner_highlight_argb], 0x38000000
    lea rdi, [rip + canvas_surf]
    call surface.draw_bordered_box_ex

    mov edi, 28
    mov esi, 9                  // top recess
    call get_pixel
    and eax, 0xFF
    mov ebx, eax
    mov edi, 9                  // left recess
    mov esi, 20
    call get_pixel
    and eax, 0xFF
    cmp ebx, eax                // top darker than side
    jae .fail
    cmp eax, 0xFF               // side darker than #FF interior
    jae .fail

    lea rdi, [rip + tn_surf_bevel]
    mov rsi, tn_surf_bevel_e - tn_surf_bevel
    call record_pass
    pop r12
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_surf_bevel]
    mov rsi, tn_surf_bevel_e - tn_surf_bevel
    call record_fail
    pop r12
    pop rbx
    ret

test_linear_blur_and_shadow_ex:
    push rbx
    push r12
    // 1. blur_backdrop_linear: 50/50 red (#FFFF0000) + green (#FF00FF00) vertical stripes
    //    Linear-light blur MUST produce luminous yellow (R, G >= 0xB0), NOT muddy sRGB 0x80!
    lea rdi, [rip + blur_buf]
    xor ebx, ebx
.chk_y:
    cmp ebx, 32
    jae .chk_run
    xor r12d, r12d
.chk_x:
    cmp r12d, 32
    jae .chk_ny
    mov eax, r12d
    and eax, 1
    jz .put_red
    mov ecx, 0xFF00FF00
    jmp .put_px
.put_red:
    mov ecx, 0xFFFF0000
.put_px:
    mov eax, ebx
    shl eax, 5
    add eax, r12d
    mov dword [rdi + rax * 4], ecx
    inc r12d
    jmp .chk_x
.chk_ny:
    inc ebx
    jmp .chk_y

.chk_run:
    lea rdi, [rip + blur_buf]
    mov esi, 32
    mov edx, 32
    mov ecx, 32
    mov r8d, 3                  // 7x7 kernel
    lea r9, [rip + scratch_buf]
    call effects.blur_backdrop_linear

    // Center pixel (16, 16) in 7-wide kernel sees 3 red + 4 green:
    //   Linear: R = 3/7 -> ~0xAE, G = 4/7 -> ~0xC7 (vs muddy sRGB 0x6D / 0x92!)
    lea rdx, [rip + blur_buf]
    mov eax, dword [rdx + (16 * 32 + 16) * 4]
    mov ecx, eax
    shr ecx, 24
    cmp ecx, 0xFF
    jne .fail
    mov ecx, eax
    and ecx, 0xFF
    test ecx, ecx
    jnz .fail
    mov ecx, eax
    shr ecx, 8
    and ecx, 0xFF
    cmp ecx, 0xC0
    jb .fail
    mov ecx, eax
    shr ecx, 16
    and ecx, 0xFF
    cmp ecx, 0xA8
    jb .fail

    // 2. draw_elevation_shadow_ex: crisp white outer catch-light (spread=0, offset_y=1, color=0xFFFFFF, alpha=128)
    mov edi, 0xFF808080
    call clear_canvas
    call init_canvas_surf

    lea rsi, [rip + shadow_ex_spec]
    mov dword [rsi + effects.ShadowSpecEx.x], 16
    mov dword [rsi + effects.ShadowSpecEx.y], 16
    mov dword [rsi + effects.ShadowSpecEx.width], 24
    mov dword [rsi + effects.ShadowSpecEx.height], 16
    mov dword [rsi + effects.ShadowSpecEx.corner_radius], 3
    mov dword [rsi + effects.ShadowSpecEx.offset_y], 1
    mov dword [rsi + effects.ShadowSpecEx.spread], 0
    mov dword [rsi + effects.ShadowSpecEx.alpha], 128
    mov dword [rsi + effects.ShadowSpecEx.offset_x], 0
    mov dword [rsi + effects.ShadowSpecEx.color_rgb], 0x00FFFFFF
    lea rdi, [rip + canvas_surf]
    call effects.draw_elevation_shadow_ex

    // Directly under caster (28, 32) MUST brighten in linear light (> 0xA8)
    mov edi, 28
    mov esi, 32
    call get_pixel
    and eax, 0xFF
    cmp eax, 0xA8
    jb .fail
    // 2px below caster (28, 33) MUST remain untouched 0xFF808080
    mov edi, 28
    mov esi, 33
    call get_pixel
    cmp eax, 0xFF808080
    jne .fail
    // Inside caster (28, 24) MUST remain untouched 0xFF808080
    mov edi, 28
    mov esi, 24
    call get_pixel
    cmp eax, 0xFF808080
    jne .fail

    // 3. draw_elevation_shadow_ex: independent offset_x=3, spread=0, black alpha=128 on #FFFFFF -> #BCBCBC on right only
    mov edi, 0xFFFFFFFF
    call clear_canvas
    lea rsi, [rip + shadow_ex_spec]
    mov dword [rsi + effects.ShadowSpecEx.offset_y], 0
    mov dword [rsi + effects.ShadowSpecEx.offset_x], 3
    mov dword [rsi + effects.ShadowSpecEx.color_rgb], 0x00000000
    lea rdi, [rip + canvas_surf]
    call effects.draw_elevation_shadow_ex

    // Inside caster (28, 24) untouched #FFFFFFFF
    mov edi, 28
    mov esi, 24
    call get_pixel
    cmp eax, 0xFFFFFFFF
    jne .fail
    // Right of caster (40, 24) == linear 50% black over white = 0xFFBCBCBC (0xBB..0xBD)
    mov edi, 40
    mov esi, 24
    call get_pixel
    and eax, 0xFF
    cmp eax, 0xBA
    jb .fail
    cmp eax, 0xBE
    ja .fail
    // Left of caster (15, 24) untouched #FFFFFFFF
    mov edi, 15
    mov esi, 24
    call get_pixel
    cmp eax, 0xFFFFFFFF
    jne .fail

    lea rdi, [rip + tn_shadow_ex]
    mov rsi, tn_shadow_ex_e - tn_shadow_ex
    call record_pass
    pop r12
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_shadow_ex]
    mov rsi, tn_shadow_ex_e - tn_shadow_ex
    call record_fail
    pop r12
    pop rbx
    ret

test_color_milestone_a:
    push rbx
    push r12
    push r13

    // 1. linear_lut_ptrs: verify both LUT base pointers match to_linear12 / from_linear12
    call color.linear_lut_ptrs
    test rax, rax
    jz .fail
    test rdx, rdx
    jz .fail
    mov r12, rax                // srgb_to_linear12 (*const u16)
    mov r13, rdx                // linear12_to_srgb (*const u8)

    movzx eax, word [r12]
    test eax, eax
    jnz .fail
    movzx eax, word [r12 + 255 * 2]
    cmp eax, 4095
    jne .fail
    mov edi, 128
    call color.to_linear12
    movzx ecx, word [r12 + 128 * 2]
    cmp eax, ecx
    jne .fail

    movzx eax, byte [r13]
    test eax, eax
    jnz .fail
    movzx eax, byte [r13 + 4095]
    cmp eax, 255
    jne .fail
    mov edi, 2048
    call color.from_linear12
    movzx ecx, byte [r13 + 2048]
    cmp eax, ecx
    jne .fail

    // 2. contrast_ink: Yellow/Green/Orange -> 0xFF1A1A1A; Blue/Purple/Pink/Red/Graphite -> 0xFFFFFFFF
    mov edi, color.ACCENT_YELLOW
    mov esi, color.SHADE_500
    call color.accent_shade
    mov edi, eax
    call color.contrast_ink
    cmp eax, 0xFF1A1A1A
    jne .fail

    mov edi, color.ACCENT_GREEN
    mov esi, color.SHADE_500
    call color.accent_shade
    mov edi, eax
    call color.contrast_ink
    cmp eax, 0xFF1A1A1A
    jne .fail

    mov edi, color.ACCENT_ORANGE
    mov esi, color.SHADE_500
    call color.accent_shade
    mov edi, eax
    call color.contrast_ink
    cmp eax, 0xFF1A1A1A
    jne .fail

    mov edi, color.ACCENT_BLUE
    mov esi, color.SHADE_500
    call color.accent_shade
    mov edi, eax
    call color.contrast_ink
    cmp eax, 0xFFFFFFFF
    jne .fail

    mov edi, color.ACCENT_PURPLE
    mov esi, color.SHADE_500
    call color.accent_shade
    mov edi, eax
    call color.contrast_ink
    cmp eax, 0xFFFFFFFF
    jne .fail

    mov edi, color.ACCENT_PINK
    mov esi, color.SHADE_500
    call color.accent_shade
    mov edi, eax
    call color.contrast_ink
    cmp eax, 0xFFFFFFFF
    jne .fail

    mov edi, color.ACCENT_RED
    mov esi, color.SHADE_500
    call color.accent_shade
    mov edi, eax
    call color.contrast_ink
    cmp eax, 0xFFFFFFFF
    jne .fail

    mov edi, color.ACCENT_GRAPHITE
    mov esi, color.SHADE_500
    call color.accent_shade
    mov edi, eax
    call color.contrast_ink
    cmp eax, 0xFFFFFFFF
    jne .fail

    mov edi, 0xFF000000
    call color.contrast_ink
    cmp eax, 0xFFFFFFFF
    jne .fail
    mov edi, 0xFFFFFFFF
    call color.contrast_ink
    cmp eax, 0xFF1A1A1A
    jne .fail

    // 3. fill_highlight(theme)
    mov edi, color.THEME_DARK
    call color.fill_highlight
    cmp eax, 0x10B0B0B0
    jne .fail
    mov edi, color.THEME_LIGHT
    call color.fill_highlight
    cmp eax, 0x18FFFFFF
    jne .fail

    // 4. suggested_hover_bottom(c500, c700) == lerp_linear_rgb(c500, c700, 42598)
    mov edi, 0xFF3689E6
    mov esi, 0xFF0D52BF
    call color.suggested_hover_bottom
    mov ebx, eax
    mov edi, 0xFF3689E6
    mov esi, 0xFF0D52BF
    mov edx, 42598
    call color.lerp_linear_rgb
    cmp eax, ebx
    jne .fail
    // B channel strictly between 0xBF and 0xE6
    mov ecx, ebx
    and ecx, 0xFF
    cmp ecx, 0xBF
    jbe .fail
    cmp ecx, 0xE6
    jae .fail

    // 5. dim_for_backdrop(argb, theme): preserves alpha & blends 75% toward theme gray
    mov edi, 0x803689E6
    mov esi, color.THEME_LIGHT
    call color.dim_for_backdrop
    mov ebx, eax
    mov ecx, ebx
    shr ecx, 24
    cmp ecx, 0x80
    jne .fail
    mov edi, 0x803689E6
    mov esi, 0xFF9A9A9A
    mov edx, 49152
    call color.lerp_linear_rgb
    and eax, 0x00FFFFFF
    mov ecx, ebx
    and ecx, 0x00FFFFFF
    cmp eax, ecx
    jne .fail

    mov edi, 0xCC3689E6
    mov esi, color.THEME_DARK
    call color.dim_for_backdrop
    mov r12d, eax
    mov ecx, r12d
    shr ecx, 24
    cmp ecx, 0xCC
    jne .fail
    mov edi, 0xCC3689E6
    mov esi, 0xFF5A5A5A
    mov edx, 49152
    call color.lerp_linear_rgb
    and eax, 0x00FFFFFF
    mov ecx, r12d
    and ecx, 0x00FFFFFF
    cmp eax, ecx
    jne .fail
    // Dark theme dimmed blue must be darker than light theme dimmed blue
    and ebx, 0xFF
    and r12d, 0xFF
    cmp r12d, ebx
    jae .fail

    // 6. Multi-channel blend_linear_over opaque-dst fast path check (distinct R/G/B)
    //    dst = #FF0000FF (pure blue) + src = #80FF0000 (50% pure red) -> R ~= 0xBC, G == 0, B ~= 0xBB
    mov edi, 0xFF0000FF
    mov esi, 0x80FF0000
    mov edx, 255
    call color.blend_linear_over
    mov ecx, eax
    shr ecx, 24
    cmp ecx, 0xFF
    jne .fail
    mov ecx, eax
    shr ecx, 16
    and ecx, 0xFF
    cmp ecx, 0xBA
    jb .fail
    cmp ecx, 0xBE
    ja .fail
    mov ecx, eax
    shr ecx, 8
    and ecx, 0xFF
    test ecx, ecx
    jnz .fail
    mov ecx, eax
    and ecx, 0xFF
    cmp ecx, 0xBA
    jb .fail
    cmp ecx, 0xBE
    ja .fail

    lea rdi, [rip + tn_color_ma]
    mov rsi, tn_color_ma_e - tn_color_ma
    call record_pass
    pop r13
    pop r12
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_color_ma]
    mov rsi, tn_color_ma_e - tn_color_ma
    call record_fail
    pop r13
    pop r12
    pop rbx
    ret

test_surface_retina_bevel:
    push rbx
    push r12
    push r13

    // 1. Retina 2x auto-derived 2px inner bevel (b_w=2, bits 6..9=0 -> bevel_px=2)
    //    Box at (8, 8, 40, 28), r=4, fill=#FFE0E0E0, border=#FF101010 (opaque), hi=0xCCFFFFFF
    mov edi, 0xFFFAFAFA
    call clear_canvas
    call init_canvas_surf

    lea rsi, [rip + corner_spec]
    mov dword [rsi + surface.CornerBoxSpec.x], 8
    mov dword [rsi + surface.CornerBoxSpec.y], 8
    mov dword [rsi + surface.CornerBoxSpec.width], 40
    mov dword [rsi + surface.CornerBoxSpec.height], 28
    mov dword [rsi + surface.CornerBoxSpec.radius_tl], 4
    mov dword [rsi + surface.CornerBoxSpec.radius_tr], 4
    mov dword [rsi + surface.CornerBoxSpec.radius_br], 4
    mov dword [rsi + surface.CornerBoxSpec.radius_bl], 4
    mov dword [rsi + surface.CornerBoxSpec.fill_top_argb], 0xFFE0E0E0
    mov dword [rsi + surface.CornerBoxSpec.fill_bottom_argb], 0xFFE0E0E0
    mov dword [rsi + surface.CornerBoxSpec.border_argb], 0xFF101010
    mov dword [rsi + surface.CornerBoxSpec.border_width_px], 2
    mov dword [rsi + surface.CornerBoxSpec.border_sides_mask], surface.BORDER_SIDE_ALL | surface.BOX_FLAG_OUTSET_BEVEL
    mov dword [rsi + surface.CornerBoxSpec.inner_highlight_argb], 0xCCFFFFFF
    lea rdi, [rip + canvas_surf]
    call surface.draw_bordered_box_ex

    // Outer 2px border on all 4 sides == 0xFF101010
    mov edi, 28
    mov esi, 8                  // ry=0
    call get_pixel
    cmp eax, 0xFF101010
    jne .fail
    mov edi, 28
    mov esi, 9                  // ry=1
    call get_pixel
    cmp eax, 0xFF101010
    jne .fail
    mov edi, 8                  // rx=0, middle row ry=12
    mov esi, 20
    call get_pixel
    cmp eax, 0xFF101010
    jne .fail
    mov edi, 9                  // rx=1, middle row ry=12
    mov esi, 20
    call get_pixel
    cmp eax, 0xFF101010
    jne .fail
    mov edi, 46                 // rx=38, middle row
    mov esi, 20
    call get_pixel
    cmp eax, 0xFF101010
    jne .fail
    mov edi, 47                 // rx=39, middle row
    mov esi, 20
    call get_pixel
    cmp eax, 0xFF101010
    jne .fail
    mov edi, 28
    mov esi, 34                 // ry=26
    call get_pixel
    cmp eax, 0xFF101010
    jne .fail
    mov edi, 28
    mov esi, 35                 // ry=27
    call get_pixel
    cmp eax, 0xFF101010
    jne .fail

    // Top 2px inner bevel: y=10 (ry=2) AND y=11 (ry=3) MUST match and be brighter than interior; y=12 (ry=4) == interior
    mov edi, 28
    mov esi, 10
    call get_pixel
    mov ebx, eax                // top bevel ARGB
    mov edi, 28
    mov esi, 11
    call get_pixel
    cmp eax, ebx
    jne .fail
    mov edi, 28
    mov esi, 12
    call get_pixel
    cmp eax, 0xFFE0E0E0
    jne .fail

    // Bottom 2px inner bevel: y=32 (ry=24) AND y=33 (ry=25) MUST match; y=31 (ry=23) == interior
    mov edi, 28
    mov esi, 32
    call get_pixel
    mov r12d, eax               // bottom bevel ARGB
    mov edi, 28
    mov esi, 33
    call get_pixel
    cmp eax, r12d
    jne .fail
    mov edi, 28
    mov esi, 31
    call get_pixel
    cmp eax, 0xFFE0E0E0
    jne .fail

    // Left & right 2px inner bevel on middle row (y=20, ry=12): x=10,11 and x=44,45 match; x=12,43 == interior
    mov edi, 10
    mov esi, 20
    call get_pixel
    mov r13d, eax               // side bevel ARGB
    mov edi, 11
    mov esi, 20
    call get_pixel
    cmp eax, r13d
    jne .fail
    mov edi, 12
    mov esi, 20
    call get_pixel
    cmp eax, 0xFFE0E0E0
    jne .fail
    mov edi, 44
    mov esi, 20
    call get_pixel
    cmp eax, r13d
    jne .fail
    mov edi, 45
    mov esi, 20
    call get_pixel
    cmp eax, r13d
    jne .fail
    mov edi, 43
    mov esi, 20
    call get_pixel
    cmp eax, 0xFFE0E0E0
    jne .fail

    // Verify bevel luminance ordering: top > bottom > side > interior (0xE0)
    mov eax, ebx
    and eax, 0xFF
    mov ecx, r12d
    and ecx, 0xFF
    cmp eax, ecx
    jbe .fail
    mov eax, r13d
    and eax, 0xFF
    cmp ecx, eax
    jbe .fail
    cmp eax, 0xE0
    jbe .fail

    // Non-overlapping corner priority: (x=11, y=11) == top bevel (not double-blended!)
    mov edi, 11
    mov esi, 11
    call get_pixel
    cmp eax, ebx
    jne .fail
    // Bottom-right inner corner (x=44, y=32) == bottom bevel (not double-blended!)
    mov edi, 44
    mov esi, 32
    call get_pixel
    cmp eax, r12d
    jne .fail

    // 2. Explicit 3px bevel thickness via bits 6..9 (3 << BOX_BEVEL_WIDTH_SHIFT) with b_w=1
    mov edi, 0xFFFAFAFA
    call clear_canvas
    lea rsi, [rip + corner_spec]
    mov dword [rsi + surface.CornerBoxSpec.border_width_px], 1
    mov dword [rsi + surface.CornerBoxSpec.border_sides_mask], surface.BORDER_SIDE_ALL | surface.BOX_FLAG_OUTSET_BEVEL | (3 << surface.BOX_BEVEL_WIDTH_SHIFT)
    lea rdi, [rip + canvas_surf]
    call surface.draw_bordered_box_ex

    // Top bevel covers y=9, 10, 11 (ry=1, 2, 3), and y=12 (ry=4) == interior 0xFFE0E0E0
    mov edi, 28
    mov esi, 9
    call get_pixel
    cmp eax, ebx
    jne .fail
    mov edi, 28
    mov esi, 11
    call get_pixel
    cmp eax, ebx
    jne .fail
    mov edi, 28
    mov esi, 12
    call get_pixel
    cmp eax, 0xFFE0E0E0
    jne .fail

    // 3. Tiny-box guard: 5x5 box with b_w=2 (auto bevel_px=2, 2*b_w+bevel_px = 6 > 5) must not underflow
    mov edi, 0xFFFAFAFA
    call clear_canvas
    lea rsi, [rip + corner_spec]
    mov dword [rsi + surface.CornerBoxSpec.width], 5
    mov dword [rsi + surface.CornerBoxSpec.height], 5
    mov dword [rsi + surface.CornerBoxSpec.radius_tl], 0
    mov dword [rsi + surface.CornerBoxSpec.radius_tr], 0
    mov dword [rsi + surface.CornerBoxSpec.radius_br], 0
    mov dword [rsi + surface.CornerBoxSpec.radius_bl], 0
    mov dword [rsi + surface.CornerBoxSpec.border_width_px], 2
    mov dword [rsi + surface.CornerBoxSpec.border_sides_mask], surface.BORDER_SIDE_ALL | surface.BOX_FLAG_OUTSET_BEVEL
    lea rdi, [rip + canvas_surf]
    call surface.draw_bordered_box_ex

    // Border (8, 8) == 0xFF101010; single center interior pixel (10, 10) gets top bevel (ebx)
    mov edi, 8
    mov esi, 8
    call get_pixel
    cmp eax, 0xFF101010
    jne .fail
    mov edi, 10
    mov esi, 10
    call get_pixel
    cmp eax, ebx
    jne .fail

    lea rdi, [rip + tn_retina_bevel]
    mov rsi, tn_retina_bevel_e - tn_retina_bevel
    call record_pass
    pop r13
    pop r12
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_retina_bevel]
    mov rsi, tn_retina_bevel_e - tn_retina_bevel
    call record_fail
    pop r13
    pop r12
    pop rbx
    ret

test_blit_retina_1to1_linear_rounded:
    push rbx
    // Fill 16x16 white source in blur_buf, blit 1:1 with r=6 opaque onto black canvas
    lea rdi, [rip + blur_buf]
    mov ecx, 16 * 16
.w_fill:
    mov dword [rdi], 0xFFFFFFFF
    add rdi, 4
    dec rcx
    jnz .w_fill

    mov edi, 0xFF000000
    call clear_canvas
    call init_canvas_surf

    lea rsi, [rip + blit_spec]
    lea rax, [rip + blur_buf]
    mov qword [rsi + surface.RetinaBlitSpec.src_pixels], rax
    mov dword [rsi + surface.RetinaBlitSpec.src_width], 16
    mov dword [rsi + surface.RetinaBlitSpec.src_height], 16
    mov dword [rsi + surface.RetinaBlitSpec.src_stride_px], 16
    mov dword [rsi + surface.RetinaBlitSpec.dst_x], 10
    mov dword [rsi + surface.RetinaBlitSpec.dst_y], 10
    mov dword [rsi + surface.RetinaBlitSpec.dst_width], 16
    mov dword [rsi + surface.RetinaBlitSpec.dst_height], 16
    mov dword [rsi + surface.RetinaBlitSpec.corner_radius], 6
    mov dword [rsi + surface.RetinaBlitSpec.flags], 0
    lea rdi, [rip + canvas_surf]
    call surface.blit_retina

    // Outer corner (10, 10) untouched black 0xFF000000
    mov edi, 10
    mov esi, 10
    call get_pixel
    cmp eax, 0xFF000000
    jne .fail
    // Middle interior (18, 18) pure white 0xFFFFFFFF
    mov edi, 18
    mov esi, 18
    call get_pixel
    cmp eax, 0xFFFFFFFF
    jne .fail
    // AA corner arc pixel (11, 12) = local (lx=1, ly=2) on r=6 has ~50% coverage:
    //   Linear-light blend of white over black MUST be much brighter than sRGB (~0xBC vs ~0x80)
    //   Check exact linear-light match with _corner_hits16 coverage (> 0xA0 and < 0xFF)
    mov edi, 11
    mov esi, 12
    call get_pixel
    mov ebx, eax
    shr eax, 24
    cmp eax, 0xFF
    jne .fail
    and ebx, 0xFF
    cmp ebx, 0xA0
    jb .fail
    cmp ebx, 0xFF
    jae .fail

    lea rdi, [rip + tn_blit_lin]
    mov rsi, tn_blit_lin_e - tn_blit_lin
    call record_pass
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_blit_lin]
    mov rsi, tn_blit_lin_e - tn_blit_lin
    call record_fail
    pop rbx
    ret

// ============================================================================
// Suite 5: Motion, Color Motion Helpers, Global-Alpha Blit & Linear Crossfade
// ============================================================================

test_motion_primitives:
    push rbx
    push r12
    push r13

    // 1. Easing exact endpoints, midpoints & clamps
    xor edi, edi
    call motion.ease_out_cubic
    test eax, eax
    jnz .fail
    mov edi, 32768
    call motion.ease_out_cubic
    cmp eax, 57344              // 1 - 0.5^3 = 7/8 = 57344
    jne .fail
    mov edi, 65536
    call motion.ease_out_cubic
    cmp eax, 65536
    jne .fail
    mov edi, 99999
    call motion.ease_out_cubic
    cmp eax, 65536
    jne .fail

    xor edi, edi
    call motion.ease_in_out_cubic
    test eax, eax
    jnz .fail
    mov edi, 32768
    call motion.ease_in_out_cubic
    cmp eax, 32768
    jne .fail
    mov edi, 65536
    call motion.ease_in_out_cubic
    cmp eax, 65536
    jne .fail
    mov edi, 99999
    call motion.ease_in_out_cubic
    cmp eax, 65536
    jne .fail

    xor edi, edi
    call motion.ease_out_quad
    test eax, eax
    jnz .fail
    mov edi, 32768
    call motion.ease_out_quad
    cmp eax, 49152              // 1 - 0.5^2 = 3/4 = 49152
    jne .fail
    mov edi, 65536
    call motion.ease_out_quad
    cmp eax, 65536
    jne .fail
    mov edi, 99999
    call motion.ease_out_quad
    cmp eax, 65536
    jne .fail

    // Monotonicity sweep across 0..65536 (step 256) for all 3 easing curves
    xor ebx, ebx                // prev ease_out_cubic
    xor r12d, r12d              // prev ease_in_out_cubic
    xor r13d, r13d              // t
    push 0                      // [rsp] = prev ease_out_quad
.ease_mono:
    cmp r13d, 65536
    ja .ease_mono_done
    mov edi, r13d
    call motion.ease_out_cubic
    cmp eax, ebx
    jb .ease_mono_fail
    cmp eax, 65536
    ja .ease_mono_fail
    mov ebx, eax

    mov edi, r13d
    call motion.ease_in_out_cubic
    cmp eax, r12d
    jb .ease_mono_fail
    cmp eax, 65536
    ja .ease_mono_fail
    mov r12d, eax

    mov edi, r13d
    call motion.ease_out_quad
    cmp eax, dword [rsp]
    jb .ease_mono_fail
    cmp eax, 65536
    ja .ease_mono_fail
    mov dword [rsp], eax

    add r13d, 256
    jmp .ease_mono
.ease_mono_fail:
    pop rax
    jmp .fail
.ease_mono_done:
    pop rax

    // 2. progress_q16: div-by-0, 0, midpoint, overshoot, huge 64-bit timestamps
    mov edi, 12345
    xor esi, esi
    call motion.progress_q16
    cmp eax, 65536
    jne .fail

    xor edi, edi
    mov esi, 16000000
    call motion.progress_q16
    test eax, eax
    jnz .fail

    mov edi, 8000000
    mov esi, 16000000
    call motion.progress_q16
    cmp eax, 32768
    jne .fail

    mov edi, 20000000
    mov esi, 16000000
    call motion.progress_q16
    cmp eax, 65536
    jne .fail

    // Overflow-safe huge u64 duration (> 2^48)
    mov rdi, 0x4000000000000000
    mov rsi, 0x8000000000000000
    call motion.progress_q16
    cmp eax, 32768
    jne .fail

    // 3. lerp_i32 & lerp_u32
    mov edi, -100
    mov esi, 100
    xor edx, edx
    call motion.lerp_i32
    cmp rax, -100
    jne .fail

    mov edi, -100
    mov esi, 100
    mov edx, 32768
    call motion.lerp_i32
    test rax, rax
    jnz .fail

    mov edi, -100
    mov esi, 100
    mov edx, 99999
    call motion.lerp_i32
    cmp rax, 100
    jne .fail

    mov edi, 100
    mov esi, -100
    mov edx, 32768
    call motion.lerp_i32
    test rax, rax
    jnz .fail

    xor edi, edi
    mov esi, 0xFFFFFFFF
    mov edx, 65536
    call motion.lerp_u32
    cmp eax, 0xFFFFFFFF
    jne .fail

    mov edi, 0xFFFFFFFF
    xor esi, esi
    mov edx, 65536
    call motion.lerp_u32
    test eax, eax
    jnz .fail

    mov edi, 1000
    mov esi, 500
    mov edx, 32768
    call motion.lerp_u32
    cmp eax, 750
    jne .fail

    // 4. step_toward_q16: edges, exact half-life, monotonic positive & negative convergence
    mov edi, 42
    mov esi, 42
    mov edx, 16
    mov ecx, 45
    call motion.step_toward_q16
    cmp rax, 42
    jne .fail

    mov edi, 0
    mov esi, 1000
    mov edx, 16
    xor ecx, ecx                // half_life == 0 -> instant snap
    call motion.step_toward_q16
    cmp rax, 1000
    jne .fail

    mov edi, 100
    mov esi, 1000
    xor edx, edx                // dt == 0 -> unchanged
    mov ecx, 45
    call motion.step_toward_q16
    cmp rax, 100
    jne .fail

    mov edi, 0
    mov esi, 10000
    mov edx, 45                 // dt == half_life -> exact 50% (5000)
    mov ecx, 45
    call motion.step_toward_q16
    cmp rax, 5000
    jne .fail

    // Positive monotonic arrival: 0 -> 5000 in 16ms steps
    xor ebx, ebx                // cur
    xor r12d, r12d              // steps
.step_pos:
    cmp ebx, 5000
    je .step_pos_ok
    cmp r12d, 100
    jae .fail
    mov edi, ebx
    mov esi, 5000
    mov edx, 16
    mov ecx, 45
    call motion.step_toward_q16
    cmp rax, rbx                // must strictly advance
    jle .fail
    cmp rax, 5000               // must never overshoot
    jg .fail
    mov ebx, eax
    inc r12d
    jmp .step_pos
.step_pos_ok:

    // Negative monotonic arrival: 5000 -> -1000 in 16ms steps
    mov rbx, 5000
    xor r12d, r12d
.step_neg:
    cmp rbx, -1000
    je .step_neg_ok
    cmp r12d, 100
    jae .fail
    mov edi, ebx
    mov esi, -1000
    mov edx, 16
    mov ecx, 45
    call motion.step_toward_q16
    cmp rax, rbx                // must strictly decrease
    jge .fail
    cmp rax, -1000              // must never overshoot
    jl .fail
    mov rbx, rax
    inc r12d
    jmp .step_neg
.step_neg_ok:

    // 5. SmoothScroller: init, impulse, monotonic coast + settle, clamp, reduce_motion, jump, set_bounds
    lea rdi, [rip + scroller_state]
    xor esi, esi
    mov edx, 25600
    call motion.scroller_init

    lea rbx, [rip + scroller_state]
    cmp dword [rbx + motion.SmoothScroller.pos_q8], 0
    jne .fail
    cmp dword [rbx + motion.SmoothScroller.target_q8], 0
    jne .fail
    cmp dword [rbx + motion.SmoothScroller.max_q8], 25600
    jne .fail
    cmp dword [rbx + motion.SmoothScroller.active], 0
    jne .fail

    // Impulse +10240 Q8 (40 pt) at t = 1_000_000_000 ns
    mov rdi, rbx
    mov esi, 10240
    mov rdx, 1000000000
    xor ecx, ecx
    call motion.scroller_impulse
    cmp eax, 1
    jne .fail
    cmp dword [rbx + motion.SmoothScroller.target_q8], 10240
    jne .fail
    cmp dword [rbx + motion.SmoothScroller.active], 1
    jne .fail

    // Coast at 60 Hz (16 ms frames) and verify monotonic advance + clean settle (active == 0)
    mov r12, 1000000000         // now_ns
    xor r13d, r13d              // frames
.sc_loop:
    cmp r13d, 60
    jae .fail
    add r12, motion.FRAME_NS
    mov eax, dword [rbx + motion.SmoothScroller.pos_q8]
    push rax
    mov rdi, rbx
    mov rsi, r12
    call motion.scroller_step
    pop rcx
    mov edx, dword [rbx + motion.SmoothScroller.pos_q8]
    cmp edx, ecx
    jle .fail                   // must strictly advance
    cmp edx, 10240
    jg .fail                    // must not overshoot
    inc r13d
    test eax, eax
    jnz .sc_loop

    // Settled cleanly at exact target with active == 0 (0% idle CPU)
    cmp dword [rbx + motion.SmoothScroller.pos_q8], 10240
    jne .fail
    cmp dword [rbx + motion.SmoothScroller.active], 0
    jne .fail

    // Target clamping on impulse overshoot & undershoot
    mov rdi, rbx
    mov esi, 100000
    mov rdx, r12
    xor ecx, ecx
    call motion.scroller_impulse
    cmp dword [rbx + motion.SmoothScroller.target_q8], 25600
    jne .fail

    mov rdi, rbx
    mov esi, -100000
    mov rdx, r12
    xor ecx, ecx
    call motion.scroller_impulse
    cmp dword [rbx + motion.SmoothScroller.target_q8], 0
    jne .fail

    // reduce_motion = 1 snaps immediately with active == 0
    mov rdi, rbx
    mov esi, 5120
    mov rdx, r12
    mov ecx, 1
    call motion.scroller_impulse
    test eax, eax
    jnz .fail
    cmp dword [rbx + motion.SmoothScroller.pos_q8], 5120
    jne .fail
    cmp dword [rbx + motion.SmoothScroller.target_q8], 5120
    jne .fail
    cmp dword [rbx + motion.SmoothScroller.active], 0
    jne .fail

    // scroller_jump clamps to [min, max] and clears active
    mov rdi, rbx
    mov esi, 99999
    call motion.scroller_jump
    cmp dword [rbx + motion.SmoothScroller.pos_q8], 25600
    jne .fail
    cmp dword [rbx + motion.SmoothScroller.target_q8], 25600
    jne .fail
    cmp dword [rbx + motion.SmoothScroller.active], 0
    jne .fail

    // scroller_set_bounds clamps both pos and target
    mov rdi, rbx
    mov esi, 1000
    mov edx, 4000
    call motion.scroller_set_bounds
    cmp dword [rbx + motion.SmoothScroller.pos_q8], 4000
    jne .fail
    cmp dword [rbx + motion.SmoothScroller.target_q8], 4000
    jne .fail
    cmp dword [rbx + motion.SmoothScroller.active], 0
    jne .fail

    lea rdi, [rip + tn_motion]
    mov rsi, tn_motion_e - tn_motion
    call record_pass
    pop r13
    pop r12
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_motion]
    mov rsi, tn_motion_e - tn_motion
    call record_fail
    pop r13
    pop r12
    pop rbx
    ret

test_color_motion_helpers:
    push rbx
    push r12

    // 1. scale_alpha: 0, 128, 255, half-of-half, transparent input
    mov edi, 0xFF3689E6
    xor esi, esi
    call color.scale_alpha
    cmp eax, 0x003689E6
    jne .fail

    mov edi, 0xFF3689E6
    mov esi, 128
    call color.scale_alpha
    cmp eax, 0x803689E6
    jne .fail

    mov edi, 0xFF3689E6
    mov esi, 255
    call color.scale_alpha
    cmp eax, 0xFF3689E6
    jne .fail

    mov edi, 0x80112233
    mov esi, 128
    call color.scale_alpha
    cmp eax, 0x40112233
    jne .fail

    mov edi, 0x00AABBCC
    mov esi, 200
    call color.scale_alpha
    cmp eax, 0x00AABBCC
    jne .fail

    // 2. lerp_accent_shade: endpoints, same-accent fast path, linear-light midpoint
    mov edi, color.ACCENT_BLUE
    mov esi, color.ACCENT_RED
    mov edx, color.SHADE_500
    xor ecx, ecx
    call color.lerp_accent_shade
    cmp eax, 0xFF3689E6         // Blue 500
    jne .fail

    mov edi, color.ACCENT_BLUE
    mov esi, color.ACCENT_RED
    mov edx, color.SHADE_500
    mov ecx, 65536
    call color.lerp_accent_shade
    cmp eax, 0xFFC6262E         // Red 500
    jne .fail

    mov edi, color.ACCENT_GREEN
    mov esi, color.ACCENT_GREEN
    mov edx, color.SHADE_500
    mov ecx, 32768
    call color.lerp_accent_shade
    cmp eax, 0xFF68B723         // Green 500
    jne .fail

    // Midpoint Blue 500 (0xFF3689E6) -> Red 500 (0xFFC6262E) must match lerp_linear_rgb exactly
    mov edi, color.ACCENT_BLUE
    mov esi, color.ACCENT_RED
    mov edx, color.SHADE_500
    mov ecx, 32768
    call color.lerp_accent_shade
    mov ebx, eax

    mov edi, 0xFF3689E6
    mov esi, 0xFFC6262E
    mov edx, 32768
    call color.lerp_linear_rgb
    cmp eax, ebx
    jne .fail

    // Red channel in linear light must be strictly brighter than sRGB midpoint (0x36+0xC6)/2 = 0x7E
    mov eax, ebx
    shr eax, 16
    and eax, 0xFF
    cmp eax, 0x85
    jb .fail

    lea rdi, [rip + tn_color_motion]
    mov rsi, tn_color_motion_e - tn_color_motion
    call record_pass
    pop r12
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_color_motion]
    mov rsi, tn_color_motion_e - tn_color_motion
    call record_fail
    pop r12
    pop rbx
    ret

test_surface_blit_global_alpha:
    // Fill 4x4 opaque white source in src_tex
    lea rdi, [rip + src_tex]
    mov ecx, 16
.ga_fill_w:
    mov dword [rdi], 0xFFFFFFFF
    add rdi, 4
    dec rcx
    jnz .ga_fill_w

    // 1. 0% global alpha -> completely invisible on black canvas
    mov edi, 0xFF000000
    call clear_canvas
    call init_canvas_surf

    lea rsi, [rip + blit_spec]
    lea rax, [rip + src_tex]
    mov qword [rsi + surface.RetinaBlitSpec.src_pixels], rax
    mov dword [rsi + surface.RetinaBlitSpec.src_width], 4
    mov dword [rsi + surface.RetinaBlitSpec.src_height], 4
    mov dword [rsi + surface.RetinaBlitSpec.src_stride_px], 4
    mov dword [rsi + surface.RetinaBlitSpec.dst_x], 4
    mov dword [rsi + surface.RetinaBlitSpec.dst_y], 4
    mov dword [rsi + surface.RetinaBlitSpec.dst_width], 4
    mov dword [rsi + surface.RetinaBlitSpec.dst_height], 4
    mov dword [rsi + surface.RetinaBlitSpec.corner_radius], 0
    mov dword [rsi + surface.RetinaBlitSpec.flags], surface.BLIT_FLAG_GLOBAL_ALPHA
    lea rdi, [rip + canvas_surf]
    call surface.blit_retina

    mov edi, 5
    mov esi, 5
    call get_pixel
    cmp eax, 0xFF000000
    jne .fail

    // 2. 50% (128) global alpha on 1:1 opaque white over black -> exact linear midpoint 0xFFBCBCBC
    lea rsi, [rip + blit_spec]
    mov dword [rsi + surface.RetinaBlitSpec.flags], surface.BLIT_FLAG_GLOBAL_ALPHA | (128 << surface.BLIT_ALPHA_SHIFT)
    lea rdi, [rip + canvas_surf]
    call surface.blit_retina

    mov edi, 5
    mov esi, 5
    call get_pixel
    cmp eax, 0xFFBCBCBC
    jne .fail
    mov edi, 3
    mov esi, 5
    call get_pixel
    cmp eax, 0xFF000000
    jne .fail

    // 3. 100% (255) global alpha -> exact opaque white 0xFFFFFFFF
    lea rsi, [rip + blit_spec]
    mov dword [rsi + surface.RetinaBlitSpec.dst_x], 12
    mov dword [rsi + surface.RetinaBlitSpec.flags], surface.BLIT_FLAG_GLOBAL_ALPHA | (255 << surface.BLIT_ALPHA_SHIFT)
    lea rdi, [rip + canvas_surf]
    call surface.blit_retina

    mov edi, 13
    mov esi, 5
    call get_pixel
    cmp eax, 0xFFFFFFFF
    jne .fail

    // 4. 50% (128) global alpha on 2x bilinear scaled (4x4 -> 8x8) white over black -> 0xFFBCBCBC
    lea rsi, [rip + blit_spec]
    mov dword [rsi + surface.RetinaBlitSpec.dst_x], 24
    mov dword [rsi + surface.RetinaBlitSpec.dst_y], 8
    mov dword [rsi + surface.RetinaBlitSpec.dst_width], 8
    mov dword [rsi + surface.RetinaBlitSpec.dst_height], 8
    mov dword [rsi + surface.RetinaBlitSpec.flags], surface.BLIT_FLAG_BILINEAR | surface.BLIT_FLAG_GLOBAL_ALPHA | (128 << surface.BLIT_ALPHA_SHIFT)
    lea rdi, [rip + canvas_surf]
    call surface.blit_retina

    mov edi, 27
    mov esi, 11
    call get_pixel
    cmp eax, 0xFFBCBCBC
    jne .fail
    mov edi, 23
    mov esi, 11
    call get_pixel
    cmp eax, 0xFF000000
    jne .fail

    // 5. 50% (128) global alpha on 1:1 premultiplied 50% red (0x80800000) over black -> 0xFF400000
    lea rdi, [rip + src_tex]
    mov ecx, 16
.ga_fill_pm:
    mov dword [rdi], 0x80800000
    add rdi, 4
    dec rcx
    jnz .ga_fill_pm

    lea rsi, [rip + blit_spec]
    mov dword [rsi + surface.RetinaBlitSpec.dst_x], 40
    mov dword [rsi + surface.RetinaBlitSpec.dst_y], 8
    mov dword [rsi + surface.RetinaBlitSpec.dst_width], 4
    mov dword [rsi + surface.RetinaBlitSpec.dst_height], 4
    mov dword [rsi + surface.RetinaBlitSpec.flags], surface.BLIT_FLAG_PREMUL | surface.BLIT_FLAG_GLOBAL_ALPHA | (128 << surface.BLIT_ALPHA_SHIFT)
    lea rdi, [rip + canvas_surf]
    call surface.blit_retina

    mov edi, 41
    mov esi, 9
    call get_pixel
    cmp eax, 0xFF400000
    jne .fail

    lea rdi, [rip + tn_blit_ga]
    mov rsi, tn_blit_ga_e - tn_blit_ga
    call record_pass
    ret
.fail:
    lea rdi, [rip + tn_blit_ga]
    mov rsi, tn_blit_ga_e - tn_blit_ga
    call record_fail
    ret

test_surface_crossfade_rect:
    // Fill prev buffer with #000000 and next buffer with #FFFFFF (full 64x64)
    lea rdi, [rip + xfade_prev]
    lea rsi, [rip + xfade_next]
    mov ecx, CANVAS_W * CANVAS_H
.xf_fill:
    mov dword [rdi], 0xFF000000
    mov dword [rsi], 0xFFFFFFFF
    add rdi, 4
    add rsi, 4
    dec rcx
    jnz .xf_fill

    // Put identical pixel #336699 at (16, 16) in both buffers to verify identical-pixel skip
    lea rdi, [rip + xfade_prev]
    mov dword [rdi + (16 * CANVAS_W + 16) * 4], 0xFF336699
    lea rsi, [rip + xfade_next]
    mov dword [rsi + (16 * CANVAS_W + 16) * 4], 0xFF336699

    // 1. alpha = 0 -> exact prev inside rect (8, 8, 24, 24), sentinel outside
    mov edi, 0xFF112233
    call clear_canvas
    call init_canvas_surf

    lea rsi, [rip + xfade_spec]
    lea rax, [rip + xfade_prev]
    mov qword [rsi + surface.CrossfadeRectSpec.prev_pixels], rax
    lea rax, [rip + xfade_next]
    mov qword [rsi + surface.CrossfadeRectSpec.next_pixels], rax
    mov dword [rsi + surface.CrossfadeRectSpec.src_stride_px], CANVAS_W
    mov dword [rsi + surface.CrossfadeRectSpec.x], 8
    mov dword [rsi + surface.CrossfadeRectSpec.y], 8
    mov dword [rsi + surface.CrossfadeRectSpec.width], 24
    mov dword [rsi + surface.CrossfadeRectSpec.height], 24
    mov dword [rsi + surface.CrossfadeRectSpec.alpha_u8], 0
    mov qword [rsi + surface.CrossfadeRectSpec._pad], 0

    lea rdi, [rip + canvas_surf]
    call surface.crossfade_xrgb_rect

    mov edi, 10
    mov esi, 10
    call get_pixel
    cmp eax, 0xFF000000
    jne .fail
    mov edi, 16
    mov esi, 16
    call get_pixel
    cmp eax, 0xFF336699
    jne .fail
    mov edi, 4
    mov esi, 4
    call get_pixel
    cmp eax, 0xFF112233
    jne .fail

    // 2. alpha = 255 -> exact next inside rect
    lea rsi, [rip + xfade_spec]
    mov dword [rsi + surface.CrossfadeRectSpec.alpha_u8], 255
    lea rdi, [rip + canvas_surf]
    call surface.crossfade_xrgb_rect

    mov edi, 10
    mov esi, 10
    call get_pixel
    cmp eax, 0xFFFFFFFF
    jne .fail
    mov edi, 16
    mov esi, 16
    call get_pixel
    cmp eax, 0xFF336699
    jne .fail
    mov edi, 4
    mov esi, 4
    call get_pixel
    cmp eax, 0xFF112233
    jne .fail

    // 3. alpha = 128 -> exact linear-light midpoint #FFBCBCBC between #000000 and #FFFFFF, identical #336699 preserved
    lea rsi, [rip + xfade_spec]
    mov dword [rsi + surface.CrossfadeRectSpec.alpha_u8], 128
    lea rdi, [rip + canvas_surf]
    call surface.crossfade_xrgb_rect

    mov edi, 10
    mov esi, 10
    call get_pixel
    cmp eax, 0xFFBCBCBC
    jne .fail
    mov edi, 16
    mov esi, 16
    call get_pixel
    cmp eax, 0xFF336699
    jne .fail
    mov edi, 4
    mov esi, 4
    call get_pixel
    cmp eax, 0xFF112233
    jne .fail

    // 4. Clipping check: clip [12, 20) x [12, 20), crossfade full canvas at alpha=128
    mov edi, 0xFF445566
    call clear_canvas
    call init_canvas_surf
    lea rdi, [rip + canvas_surf]
    mov esi, 12
    mov edx, 12
    mov ecx, 20
    mov r8d, 20
    call blit.set_clip

    lea rsi, [rip + xfade_spec]
    mov dword [rsi + surface.CrossfadeRectSpec.x], 0
    mov dword [rsi + surface.CrossfadeRectSpec.y], 0
    mov dword [rsi + surface.CrossfadeRectSpec.width], CANVAS_W
    mov dword [rsi + surface.CrossfadeRectSpec.height], CANVAS_H
    mov dword [rsi + surface.CrossfadeRectSpec.alpha_u8], 128
    lea rdi, [rip + canvas_surf]
    call surface.crossfade_xrgb_rect

    // Inside clip (14, 14) == 0xFFBCBCBC; identical (16, 16) == 0xFF336699; outside clip untouched 0xFF445566
    mov edi, 14
    mov esi, 14
    call get_pixel
    cmp eax, 0xFFBCBCBC
    jne .fail
    mov edi, 16
    mov esi, 16
    call get_pixel
    cmp eax, 0xFF336699
    jne .fail
    mov edi, 10
    mov esi, 10
    call get_pixel
    cmp eax, 0xFF445566
    jne .fail
    mov edi, 25
    mov esi, 25
    call get_pixel
    cmp eax, 0xFF445566
    jne .fail

    lea rdi, [rip + tn_crossfade]
    mov rsi, tn_crossfade_e - tn_crossfade
    call record_pass
    ret
.fail:
    lea rdi, [rip + tn_crossfade]
    mov rsi, tn_crossfade_e - tn_crossfade
    call record_fail
    ret

test_motion_wheel_and_scrollbar_geom:
    push rbx
    push r12

    // 1. wheel_delta_q8: zero/invalid, exact notches, fractional min_step clamp, large 64-bit no-overflow
    xor edi, edi
    mov esi, 48
    mov edx, 256
    call motion.wheel_delta_q8
    test eax, eax
    jnz .fail

    mov edi, 120
    xor esi, esi
    mov edx, 256
    call motion.wheel_delta_q8
    test eax, eax
    jnz .fail

    mov edi, 120
    mov esi, -10
    mov edx, 256
    call motion.wheel_delta_q8
    test eax, eax
    jnz .fail

    // +120 * 48 * 256 / 120 = +12288
    mov edi, 120
    mov esi, 48
    mov edx, 256
    call motion.wheel_delta_q8
    cmp eax, 12288
    jne .fail

    // -240 * 48 * 256 / 120 = -24576
    mov edi, -240
    mov esi, 48
    mov edx, 256
    call motion.wheel_delta_q8
    cmp eax, -24576
    jne .fail

    // Tiny positive tick (+1 * 3 * 256 / 120 = 6) clamped to min_step_q8 = 128
    mov edi, 1
    mov esi, 3
    mov edx, 128
    call motion.wheel_delta_q8
    cmp eax, 128
    jne .fail

    // Tiny negative tick (-1 * 3 * 256 / 120 = -6) clamped to -128
    mov edi, -1
    mov esi, 3
    mov edx, 128
    call motion.wheel_delta_q8
    cmp eax, -128
    jne .fail

    // Large product: 10000 * 1000 * 256 / 120 = 21333333 (would overflow 32-bit without 64-bit intermediate!)
    mov edi, 10000
    mov esi, 1000
    xor edx, edx
    call motion.wheel_delta_q8
    cmp eax, 21333333
    jne .fail

    // 2. scrollbar_thumb: normal (inverted=0)
    //    track_pos=10, track_len=200, min_thumb=24, vp=100, content=500 -> thumb_len=40, travel=160, max_q8=102400
    lea rbx, [rip + sb_spec]
    mov dword [rbx + motion.ScrollbarSpec.track_pos], 10
    mov dword [rbx + motion.ScrollbarSpec.track_len], 200
    mov dword [rbx + motion.ScrollbarSpec.min_thumb], 24
    mov dword [rbx + motion.ScrollbarSpec.inverted], 0
    mov dword [rbx + motion.ScrollbarSpec.viewport_len], 100
    mov dword [rbx + motion.ScrollbarSpec.content_len], 500
    mov dword [rbx + motion.ScrollbarSpec.pos_q8], 0
    mov dword [rbx + motion.ScrollbarSpec._pad], 0

    // Top (pos_q8 = 0) -> (10, 40)
    mov rdi, rbx
    call motion.scrollbar_thumb
    cmp eax, 10
    jne .fail
    cmp edx, 40
    jne .fail

    // Mid (pos_q8 = 51200) -> (10 + 80 = 90, 40)
    mov dword [rbx + motion.ScrollbarSpec.pos_q8], 51200
    mov rdi, rbx
    call motion.scrollbar_thumb
    cmp eax, 90
    jne .fail
    cmp edx, 40
    jne .fail

    // Bottom (pos_q8 = 102400) -> (10 + 160 = 170, 40)
    mov dword [rbx + motion.ScrollbarSpec.pos_q8], 102400
    mov rdi, rbx
    call motion.scrollbar_thumb
    cmp eax, 170
    jne .fail
    cmp edx, 40
    jne .fail

    // Overshoot pos_q8 clamps to bottom (170, 40); negative clamps to top (10, 40)
    mov dword [rbx + motion.ScrollbarSpec.pos_q8], 999999
    mov rdi, rbx
    call motion.scrollbar_thumb
    cmp eax, 170
    jne .fail
    mov dword [rbx + motion.ScrollbarSpec.pos_q8], -500
    mov rdi, rbx
    call motion.scrollbar_thumb
    cmp eax, 10
    jne .fail

    // 3. scrollbar_thumb: inverted (inverted=1, Terminal scrollback: 0 = bottom)
    mov dword [rbx + motion.ScrollbarSpec.inverted], 1
    mov dword [rbx + motion.ScrollbarSpec.pos_q8], 0
    mov rdi, rbx
    call motion.scrollbar_thumb
    cmp eax, 170
    jne .fail
    cmp edx, 40
    jne .fail

    mov dword [rbx + motion.ScrollbarSpec.pos_q8], 102400
    mov rdi, rbx
    call motion.scrollbar_thumb
    cmp eax, 10
    jne .fail
    cmp edx, 40
    jne .fail

    // Non-scrollable (content_len <= viewport_len) returns (track_pos, 0)
    mov dword [rbx + motion.ScrollbarSpec.content_len], 100
    mov rdi, rbx
    call motion.scrollbar_thumb
    cmp eax, 10
    jne .fail
    test edx, edx
    jnz .fail

    // min_thumb clamp: vp=10, content=10000 -> raw=0, clamped to min_thumb=24
    mov dword [rbx + motion.ScrollbarSpec.viewport_len], 10
    mov dword [rbx + motion.ScrollbarSpec.content_len], 10000
    mov rdi, rbx
    call motion.scrollbar_thumb
    cmp edx, 24
    jne .fail

    // 4. scrollbar_drag_pos_q8: normal & inverted + drag_offset + clamp
    mov dword [rbx + motion.ScrollbarSpec.viewport_len], 100
    mov dword [rbx + motion.ScrollbarSpec.content_len], 500
    mov dword [rbx + motion.ScrollbarSpec.inverted], 0

    // Normal: pointer=100, drag_offset=10 -> rel = 100 - 10 - 10 = 80 / 160 -> 51200
    mov rdi, rbx
    mov esi, 100
    mov edx, 10
    call motion.scrollbar_drag_pos_q8
    cmp eax, 51200
    jne .fail

    // Normal: pointer=180, drag_offset=10 -> rel=160 -> 102400
    mov rdi, rbx
    mov esi, 180
    mov edx, 10
    call motion.scrollbar_drag_pos_q8
    cmp eax, 102400
    jne .fail

    // Normal: pointer below track -> clamped to 0
    mov rdi, rbx
    mov esi, 0
    mov edx, 10
    call motion.scrollbar_drag_pos_q8
    test eax, eax
    jnz .fail

    // Inverted: pointer=180, drag_offset=10 -> bottom -> 0; pointer=20, drag_offset=10 -> top -> 102400
    mov dword [rbx + motion.ScrollbarSpec.inverted], 1
    mov rdi, rbx
    mov esi, 180
    mov edx, 10
    call motion.scrollbar_drag_pos_q8
    test eax, eax
    jnz .fail

    mov rdi, rbx
    mov esi, 20
    mov edx, 10
    call motion.scrollbar_drag_pos_q8
    cmp eax, 102400
    jne .fail

    lea rdi, [rip + tn_motion_sb_geom]
    mov rsi, tn_motion_sb_geom_e - tn_motion_sb_geom
    call record_pass
    pop r12
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_motion_sb_geom]
    mov rsi, tn_motion_sb_geom_e - tn_motion_sb_geom
    call record_fail
    pop r12
    pop rbx
    ret

test_motion_overlay_scrollbar:
    push rbx
    push r12
    push r13

    lea rbx, [rip + sb_state]
    mov rdi, rbx
    call motion.scrollbar_init
    cmp dword [rbx + motion.OverlayScrollbar.vis_q16], 0
    jne .fail
    cmp dword [rbx + motion.OverlayScrollbar.expand_q16], 0
    jne .fail
    cmp dword [rbx + motion.OverlayScrollbar.flags], 0
    jne .fail

    // Wake at t=1_000_000_000 with hold_ns=200_000_000 (200 ms)
    mov r12, 1000000000
    mov rdi, rbx
    mov rsi, r12
    mov rdx, 200000000
    call motion.scrollbar_wake
    mov eax, dword [rbx + motion.OverlayScrollbar.flags]
    test eax, motion.SB_FLAG_ACTIVE
    jz .fail

    // Step 1 frame while holding (not hovered): vis rises, expand stays 0, returns 1
    add r12, 16000000
    mov rdi, rbx
    xor esi, esi                // hovered=0
    xor edx, edx                // dragging=0
    xor ecx, ecx                // coasting=0
    mov r8, r12
    xor r9d, r9d                // reduce_motion=0
    call motion.scrollbar_step
    cmp eax, 1
    jne .fail
    cmp dword [rbx + motion.OverlayScrollbar.vis_q16], 0
    jbe .fail
    cmp dword [rbx + motion.OverlayScrollbar.expand_q16], 0
    jne .fail

    // Step while hovered & dragging: both vis_q16 and expand_q16 rise; dragging flag set
    add r12, 16000000
    mov rdi, rbx
    mov esi, 1                  // hovered=1
    mov edx, 1                  // dragging=1
    xor ecx, ecx
    mov r8, r12
    xor r9d, r9d
    call motion.scrollbar_step
    cmp dword [rbx + motion.OverlayScrollbar.expand_q16], 0
    jbe .fail
    mov eax, dword [rbx + motion.OverlayScrollbar.flags]
    test eax, motion.SB_FLAG_DRAGGING
    jz .fail

    // Advance past hold_until_ns with hovered=0, dragging=0, coasting=0 -> must settle to 0,0 and active=0
    add r12, 300000000          // past hold deadline
    xor r13d, r13d
.sb_fade:
    cmp r13d, 200
    jge .fail
    add r12, 16000000
    mov rdi, rbx
    xor esi, esi
    xor edx, edx
    xor ecx, ecx
    mov r8, r12
    xor r9d, r9d
    call motion.scrollbar_step
    inc r13d
    test eax, eax
    jnz .sb_fade

    cmp dword [rbx + motion.OverlayScrollbar.vis_q16], 0
    jne .fail
    cmp dword [rbx + motion.OverlayScrollbar.expand_q16], 0
    jne .fail
    mov eax, dword [rbx + motion.OverlayScrollbar.flags]
    test eax, motion.SB_FLAG_ACTIVE
    jnz .fail
    test eax, motion.SB_FLAG_DRAGGING
    jnz .fail

    // reduce_motion=1 snaps immediately to 65536 when hovered and returns 0 (settled)
    add r12, 16000000
    mov rdi, rbx
    mov esi, 1                  // hovered=1
    xor edx, edx
    xor ecx, ecx
    mov r8, r12
    mov r9d, 1                  // reduce_motion=1
    call motion.scrollbar_step
    test eax, eax
    jnz .fail
    cmp dword [rbx + motion.OverlayScrollbar.vis_q16], 65536
    jne .fail
    cmp dword [rbx + motion.OverlayScrollbar.expand_q16], 65536
    jne .fail

    lea rdi, [rip + tn_motion_sb_anim]
    mov rsi, tn_motion_sb_anim_e - tn_motion_sb_anim
    call record_pass
    pop r13
    pop r12
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_motion_sb_anim]
    mov rsi, tn_motion_sb_anim_e - tn_motion_sb_anim
    call record_fail
    pop r13
    pop r12
    pop rbx
    ret

test_motion_tween:
    push rbx
    push r12

    lea rbx, [rip + tween_state]
    mov rdi, rbx
    xor esi, esi
    call motion.tween_init
    cmp dword [rbx + motion.Tween.val_q16], 0
    jne .fail

    mov rdi, rbx
    call motion.tween_alpha_u8
    test eax, eax
    jnz .fail

    // Open tween 0 -> 65536 over 120 ms: must seed val_q16 = 4096
    mov r12, 5000000000
    mov rdi, rbx
    mov esi, 65536
    mov rdx, 120000000
    mov rcx, r12
    xor r8d, r8d
    call motion.tween_set
    cmp dword [rbx + motion.Tween.val_q16], 4096
    jne .fail

    // Step at +60 ms (halfway): val > 4096 and < 65536, returns CHANGED | ACTIVE (5)
    add r12, 60000000
    mov rdi, rbx
    mov rsi, r12
    xor edx, edx
    call motion.tween_step
    cmp eax, motion.TWEEN_STEP_CHANGED | motion.TWEEN_STEP_ACTIVE
    jne .fail
    mov eax, dword [rbx + motion.Tween.val_q16]
    cmp eax, 4096
    jbe .fail
    cmp eax, 65536
    jae .fail

    // Step at +120 ms (end): snaps to 65536, returns CHANGED (1, not active, not finished_close)
    add r12, 60000000
    mov rdi, rbx
    mov rsi, r12
    xor edx, edx
    call motion.tween_step
    cmp eax, motion.TWEEN_STEP_CHANGED
    jne .fail
    cmp dword [rbx + motion.Tween.val_q16], 65536
    jne .fail

    mov rdi, rbx
    call motion.tween_alpha_u8
    cmp eax, 255
    jne .fail

    // Close tween 65536 -> 0 over 90 ms: completion returns CHANGED | FINISHED_CLOSE (3)
    mov rdi, rbx
    xor esi, esi
    mov rdx, 90000000
    mov rcx, r12
    xor r8d, r8d
    call motion.tween_set
    add r12, 90000000
    mov rdi, rbx
    mov rsi, r12
    xor edx, edx
    call motion.tween_step
    cmp eax, motion.TWEEN_STEP_CHANGED | motion.TWEEN_STEP_FINISHED_CLOSE
    jne .fail
    cmp dword [rbx + motion.Tween.val_q16], 0
    jne .fail

    // tween_snap immediately completes an in-flight tween
    mov rdi, rbx
    mov esi, 32768
    mov rdx, 100000000
    mov rcx, r12
    xor r8d, r8d
    call motion.tween_set
    mov rdi, rbx
    call motion.tween_snap
    cmp dword [rbx + motion.Tween.val_q16], 32768
    jne .fail
    cmp dword [rbx + motion.Tween.flags], 0
    jne .fail
    mov rdi, rbx
    call motion.tween_alpha_u8
    cmp eax, 128
    jne .fail

    // reduce_motion = 1 snaps immediately in tween_set
    mov rdi, rbx
    mov esi, 65536
    mov rdx, 120000000
    mov rcx, r12
    mov r8d, 1
    call motion.tween_set
    cmp dword [rbx + motion.Tween.val_q16], 65536
    jne .fail
    cmp dword [rbx + motion.Tween.flags], 0
    jne .fail

    lea rdi, [rip + tn_motion_tween]
    mov rsi, tn_motion_tween_e - tn_motion_tween
    call record_pass
    pop r12
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_motion_tween]
    mov rsi, tn_motion_tween_e - tn_motion_tween
    call record_fail
    pop r12
    pop rbx
    ret

test_motion_appearance_morph:
    push rbx
    push r12

    lea rbx, [rip + morph_state]
    mov rdi, rbx
    xor esi, esi                // THEME_LIGHT
    mov edx, 0                  // ACCENT_BLUE
    call motion.appear_init
    cmp dword [rbx + motion.AppearanceMorph.progress_q16], 65536
    jne .fail
    cmp dword [rbx + motion.AppearanceMorph.active], 0
    jne .fail

    mov rdi, rbx
    call motion.appear_theme_dark_q16
    test eax, eax
    jnz .fail

    // Start Light/Blue -> Dark/Red morph at t=2_000_000_000: returns 1, seeds progress_q16 = 4096
    mov r12, 2000000000
    mov rdi, rbx
    mov esi, 1                  // THEME_DARK
    mov edx, 3                  // ACCENT_RED
    mov rcx, r12
    xor r8d, r8d
    call motion.appear_set
    cmp eax, 1
    jne .fail
    cmp dword [rbx + motion.AppearanceMorph.active], 1
    jne .fail
    cmp dword [rbx + motion.AppearanceMorph.progress_q16], 4096
    jne .fail

    // No-op appear_set with same (Dark, Red) MUST return 0 and NOT abort active morph!
    mov rdi, rbx
    mov esi, 1
    mov edx, 3
    mov rcx, r12
    xor r8d, r8d
    call motion.appear_set
    test eax, eax
    jnz .fail
    cmp dword [rbx + motion.AppearanceMorph.active], 1
    jne .fail
    cmp dword [rbx + motion.AppearanceMorph.progress_q16], 4096
    jne .fail

    // dark_q16 during Light -> Dark equals progress_q16 (4096)
    mov rdi, rbx
    call motion.appear_theme_dark_q16
    cmp eax, 4096
    jne .fail

    // Step at +80 ms (half of 160 ms): returns 1, progress > 4096 and < 65536
    add r12, 80000000
    mov rdi, rbx
    mov rsi, r12
    xor edx, edx
    call motion.appear_step
    cmp eax, 1
    jne .fail
    mov eax, dword [rbx + motion.AppearanceMorph.progress_q16]
    cmp eax, 4096
    jbe .fail
    cmp eax, 65536
    jae .fail

    // Step at +160 ms: finishes, clears active=0, syncs prev_theme/prev_accent, dark_q16 == 65536
    add r12, 80000000
    mov rdi, rbx
    mov rsi, r12
    xor edx, edx
    call motion.appear_step
    cmp eax, 1
    jne .fail
    cmp dword [rbx + motion.AppearanceMorph.active], 0
    jne .fail
    cmp dword [rbx + motion.AppearanceMorph.prev_theme], 1
    jne .fail
    cmp dword [rbx + motion.AppearanceMorph.prev_accent], 3
    jne .fail
    mov rdi, rbx
    call motion.appear_theme_dark_q16
    cmp eax, 65536
    jne .fail

    // Start Dark -> Light morph: dark_q16 starts at 65536 - 4096 = 61440; appear_snap settles to 0
    mov rdi, rbx
    xor esi, esi                // THEME_LIGHT
    mov edx, 3
    mov rcx, r12
    xor r8d, r8d
    call motion.appear_set
    cmp eax, 1
    jne .fail
    mov rdi, rbx
    call motion.appear_theme_dark_q16
    cmp eax, 61440
    jne .fail

    mov rdi, rbx
    call motion.appear_snap
    cmp dword [rbx + motion.AppearanceMorph.active], 0
    jne .fail
    mov rdi, rbx
    call motion.appear_theme_dark_q16
    test eax, eax
    jnz .fail

    lea rdi, [rip + tn_motion_morph]
    mov rsi, tn_motion_morph_e - tn_motion_morph
    call record_pass
    pop r12
    pop rbx
    ret
.fail:
    lea rdi, [rip + tn_motion_morph]
    mov rsi, tn_motion_morph_e - tn_motion_morph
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

    call test_math_div_sqrt
    call test_math_scale_fixed
    call test_math_trig
    call test_color_roundtrip
    call test_color_accents
    call test_color_blending
    call test_surface_bordered_box
    call test_surface_line
    call test_surface_blit_retina
    call test_blur_separable
    call test_elevation_shadow
    call test_surface_padding_box_and_bevel
    call test_linear_blur_and_shadow_ex
    call test_color_milestone_a
    call test_surface_retina_bevel
    call test_blit_retina_1to1_linear_rounded
    call test_motion_primitives
    call test_color_motion_helpers
    call test_surface_blit_global_alpha
    call test_surface_crossfade_rect
    call test_motion_wheel_and_scrollbar_geom
    call test_motion_overlay_scrollbar
    call test_motion_tween
    call test_motion_appearance_morph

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
emit blit.text
emit math.text
emit motion.text
emit color.text
emit surface.text
emit effects.text

align 8
emit harness.rodata
emit math.rodata
emit color.rodata

// ============================================================================
// Test Read-Only Data & Labels
// ============================================================================

align 8
le_test_bytes:
    byte 0xAA, 0xFE, 0xFF, 0xEF, 0xBE, 0xAD, 0xDE, 0x00

expected_accents:
    dword 0xFF8CD5FF, 0xFF64BAFF, 0xFF3689E6, 0xFF0D52BF, 0xFF002E99
    dword 0xFFE4C6FA, 0xFFCD9EF7, 0xFFA56DE2, 0xFF7239B3, 0xFF452981
    dword 0xFFFE9AB8, 0xFFF4679D, 0xFFDE3E80, 0xFFBC245D, 0xFF910E38
    dword 0xFFFF8C82, 0xFFED5353, 0xFFC6262E, 0xFFA10705, 0xFF7A0000
    dword 0xFFFFC27D, 0xFFFFA154, 0xFFF37329, 0xFFCC3B02, 0xFFA62100
    dword 0xFFFFF394, 0xFFFFE16B, 0xFFF9C440, 0xFFD48E15, 0xFFAD5F00
    dword 0xFFD1FF82, 0xFF9BDB4D, 0xFF68B723, 0xFF3A9104, 0xFF206B00
    dword 0xFF95A3AB, 0xFF667885, 0xFF485A6C, 0xFF273445, 0xFF0E141F

s_banner:       byte "=== Emerald Graphics Foundation (user/lib/gfx/*) Host Verification ===\n"
s_banner_e:
s_all_ok:       byte "=== ALL 24 GFX HOST TESTS PASSED ===\n"
s_all_ok_e:
s_some_fail:    byte "=== SOME GFX HOST TESTS FAILED ===\n"
s_some_fail_e:

tn_math_div:    byte "1. math: divide_u32/s32/u64/s64 (edge cases) & isqrt_32/64"
tn_math_div_e:
tn_math_scale:  byte "2. math: scale_q16/min1, px_to_pt/q8, fixed_mul/div_q16 overflow, read_le"
tn_math_scale_e:
tn_math_trig:   byte "3. math: sine/cosine_degrees_q16 (<=2/65536) & atan2_degrees_q16 (4 quadrants)"
tn_math_trig_e:
tn_color_rt:    byte "4. color: sRGB -> linear12 -> sRGB exact round-trip (all 256 values)"
tn_color_rt_e:
tn_color_acc:   byte "5. color: 8 Aqua accents x 5 shades + out-of-range fallback"
tn_color_acc_e:
tn_color_blend: byte "6. color: linear-light midpoint (#BCBCBC), straight blend & premul lerp"
tn_color_blend_e:
tn_surf_box:    byte "7. surface: draw_bordered_box (interior, border, highlight, AA corner, clip)"
tn_surf_box_e:
tn_surf_line:   byte "8. surface: draw_line_segment (16x AA diagonal capsule coverage)"
tn_surf_line_e:
tn_surf_blit:   byte "9. surface: blit_retina (1:1, 2x nearest, 4x bilinear + AA rounded clip)"
tn_surf_blit_e:
tn_blur:        byte "10. blur_shadow: blur_box_separable (uniform preservation & 5x5 impulse)"
tn_blur_e:
tn_shadow:      byte "11. blur_shadow: draw_elevation_shadow (interior skip & monotonic falloff)"
tn_shadow_e:
tn_surf_bevel:  byte "12. surface: padding-box translucent border + 4-sided outset bevel & inset rim"
tn_surf_bevel_e:
tn_shadow_ex:   byte "13. blur_shadow: linear blur_backdrop_linear & linear shadow_ex (RGB/spread=0/dx)"
tn_shadow_ex_e:
tn_color_ma:    byte "14. color: linear_lut_ptrs, contrast_ink, fill_highlight, hover, backdrop dim"
tn_color_ma_e:
tn_retina_bevel: byte "15. surface: Retina 2px/3px inner bevel, corner priority & tiny-box guard"
tn_retina_bevel_e:
tn_blit_lin:    byte "16. surface: blit_retina 1:1 opaque linear-light AA rounded corners"
tn_blit_lin_e:
tn_motion:      byte "17. motion: easing, progress_q16, lerp_i32/u32, step_toward_q16 & SmoothScroller"
tn_motion_e:
tn_color_motion: byte "18. color: scale_alpha & lerp_accent_shade (endpoints & linear-light midpoint)"
tn_color_motion_e:
tn_blit_ga:     byte "19. surface: blit_retina BLIT_FLAG_GLOBAL_ALPHA (0%, 50% 1:1/premul/2x, 100%)"
tn_blit_ga_e:
tn_crossfade:   byte "20. surface: crossfade_xrgb_rect (0/128/255, #BCBCBC midpoint, skip & clip)"
tn_crossfade_e:
tn_motion_sb_geom: byte "21. motion: wheel_delta_q8, scrollbar_thumb (normal & inverted) & drag_pos_q8"
tn_motion_sb_geom_e:
tn_motion_sb_anim: byte "22. motion: OverlayScrollbar wake/step/expand/settle & reduce_motion"
tn_motion_sb_anim_e:
tn_motion_tween: byte "23. motion: Tween open/seed/step/alpha_u8/close/snap & reduce_motion"
tn_motion_tween_e:
tn_motion_morph: byte "24. motion: AppearanceMorph init/set/no-op/step/dark_q16 & snap"
tn_motion_morph_e:

align 4096
text_end:

// ============================================================================
// BSS (RW, nobits)
// ============================================================================

canvas_buf     = text_end
blur_buf       = canvas_buf + CANVAS_W * CANVAS_H * 4
scratch_buf    = blur_buf + 32 * 32 * 4
src_tex        = scratch_buf + 256 * 4
canvas_surf    = src_tex + 16 * 4
box_spec       = canvas_surf + 64
corner_spec    = box_spec + 64
blit_spec      = corner_spec + 64
shadow_spec    = blit_spec + 64
shadow_ex_spec = shadow_spec + 64
scroller_state = shadow_ex_spec + 64
sb_spec        = scroller_state + 64
sb_state       = sb_spec + 64
tween_state    = sb_state + 64
morph_state    = tween_state + 64
xfade_spec     = morph_state + 64
xfade_prev     = xfade_spec + 64
xfade_next     = xfade_prev + CANVAS_W * CANVAS_H * 4
n_pass         = xfade_next + CANVAS_W * CANVAS_H * 4
n_fail         = n_pass + 8
mem_end        = n_fail + 4096
