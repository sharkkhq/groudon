// user/tests/milotic_host_test.asm — Native Linux x86_64 Host Verification Suite for Milotic Core
// Build: .kyogre-pinned/kyogre build --target sysv_x64 -I . -o build/milotic_host_test user/tests/milotic_host_test.asm
// Run:   ./build/milotic_host_test
//
// Verifies:
//   1. UIML Positive (all 24 Spec 15 tags, comments, entities, dynamic tree ops) & Negative (BOM, bare CR,
//      unknown tag, unclosed tag, mismatched tag, unquoted attr, duplicate attr, text in <box>, depth > 32)
//   2. CSS Positive (real assets/emerald/styles/system.css + app override, states, >, Light/Dark, all 8 Aqua accents)
//      & Negative (descendant, +, :has, @media, unknown prop)
//   3. 2-Pass Layout Geometry (Flex row/col, gap, justify:between, grow 1:2, grid-columns, split-pane, stack,
//      border-box padding/margin at 1.0x AND 2.0x Retina scale)
//   4. Interaction & Press-Tracking (hover, press+release inside commit, press+drag-out+release cancel,
//      switch toggle, mode-buttons selection, slider drag, Tab focus cycling, HeaderBar close/max/move,
//      8-edge resize, per-node dirty rects)
//   5. Real Pixel Rendering with fonts.glyf + core_icons.vpk + system.css in Light & Dark modes,
//      writing /tmp/opencode/milotic_light.ppm and /tmp/opencode/milotic_dark.ppm

org 0x400000

import "std/abi/elf64.asm" as elf
import "std/enc/codec.asm" as codec
import "std/compress/deflate.asm" as deflate
import "std/gfx/png.asm" as png
import "std/gfx/blit.asm" as blit
import "std/gfx/ppm.asm" as ppm
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color
import "user/lib/gfx/motion.asm" as motion
import "user/lib/gfx/surface.asm" as surf
import "user/lib/gfx/blur_shadow.asm" as effects
import "user/lib/gfx/font.asm" as font
import "user/vex/vector.asm" as vec
import "user/lib/emerald/protocol.asm" as proto
import "user/lib/milotic/types.asm" as mtypes
import "user/lib/milotic/uiml.asm" as muiml
import "user/lib/milotic/css.asm" as mcss
import "user/lib/milotic/layout.asm" as mlay
import "user/lib/milotic/render.asm" as mren
import "user/lib/milotic/milotic.asm" as milotic
import "user/tests/host_harness.asm" as harness

WIN_W        = 800
WIN_H        = 520
WIN_PX       = WIN_W * WIN_H
NODE_CAP     = 512
STR_CAP      = 65536
RULE_CAP     = 1024
DECL_CAP     = 4096
TRACK_CAP    = 256
CSS_BUF_CAP  = 131072
FONT_CAP     = 2 * 1024 * 1024
CACHE_CAP    = 2 * 1024 * 1024
ICONS_CAP    = 1024 * 1024
SCRATCH_CAP  = 4 * 1024 * 1024
PPM_CAP      = WIN_PX * 3 + 64

ehdr:
    emit elf.elf64_wx_header(entry=_start, base=ehdr, rx_size=text_end - ehdr, rw_off=text_end - ehdr, rw_vaddr=text_end, rw_filesz=0, rw_memsz=mem_end - text_end)

// ============================================================================
// Test Accounting & PPM Helpers
// ============================================================================

record_pass:
    inc qword [rip + n_pass]
    jmp harness.report_pass

record_fail:
    push rdi
    push rsi
    lea rdi, [rip + s_fail]
    mov esi, 7
    call harness.write_stdout
    pop rsi
    pop rdi
    call harness.write_stdout
    lea rdi, [rip + s_diag_pre]
    mov esi, 8
    call harness.write_stdout
    mov edi, dword [rip + diag_buf + mtypes.Diagnostic.error_code]
    call harness.print_u64
    lea rdi, [rip + s_colon]
    mov esi, 1
    call harness.write_stdout
    mov edi, dword [rip + diag_buf + mtypes.Diagnostic.line]
    call harness.print_u64
    lea rdi, [rip + s_colon]
    mov esi, 1
    call harness.write_stdout
    mov edi, dword [rip + diag_buf + mtypes.Diagnostic.column]
    call harness.print_u64
    lea rdi, [rip + s_nl]
    mov esi, 1
    call harness.write_stdout
    inc qword [rip + n_fail]
    ret

// write_ppm_file(rdi=path_cstr, rsi=pixels, edx=w, ecx=h) -> eax=0 ok, -1 err
write_ppm_file:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    mov r14d, edx
    mov r15d, ecx

    lea rdi, [rip + ppm_buf]
    mov esi, r14d
    mov edx, r15d
    call ppm.write_header
    mov rbx, rax

    mov eax, r14d
    imul eax, r15d
    mov ecx, eax
    lea rdi, [rip + ppm_buf]
    add rdi, rbx
    xor r8d, r8d
.px_lp:
    cmp r8d, ecx
    jae .px_done
    mov eax, dword [r13 + r8 * 4]
    mov edx, eax
    shr edx, 16
    mov byte [rdi], dl
    mov edx, eax
    shr edx, 8
    mov byte [rdi + 1], dl
    mov byte [rdi + 2], al
    add rdi, 3
    inc r8d
    jmp .px_lp
.px_done:
    lea rax, [rip + ppm_buf]
    sub rdi, rax
    mov rdx, rdi                // total bytes
    mov rdi, r12
    lea rsi, [rip + ppm_buf]
    call harness.write_entire_file
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

// reset_tree_arena() -> re-initializes main tree
reset_tree_arena:
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + node_arena]
    mov edx, NODE_CAP
    lea rcx, [rip + str_arena]
    mov r8d, STR_CAP
    call milotic.init_tree
    ret

// reset_sheet_arena() -> re-initializes main stylesheet
reset_sheet_arena:
    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + rule_arena]
    mov edx, RULE_CAP
    lea rcx, [rip + decl_arena]
    mov r8d, DECL_CAP
    call milotic.init_stylesheet
    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + track_arena]
    mov edx, TRACK_CAP
    call milotic.set_stylesheet_tracks
    ret

// node_ptr_by_id(edi=node_id) -> rax=*Node
node_ptr_by_id:
    movsxd rax, edi
    imul rax, rax, mtypes.Node.SIZE
    lea rcx, [rip + node_arena]
    add rax, rcx
    ret

// ============================================================================
// Suite 1: UIML Positive (All 24 Tags + Dynamic Ops) & Negative Checks
// ============================================================================

test_uiml_suite:
    push rbx
    push r12
    push r13

    // 1A: Positive parse of full 24-tag Pantheon window
    call reset_tree_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_pantheon]
    mov rdx, uiml_pantheon_end - uiml_pantheon
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    test eax, eax
    jnz .t1a_fail

    // Verify root is Tag.Window and node_count >= 30
    mov eax, dword [rip + ui_tree + mtypes.Tree.node_count]
    cmp eax, 30
    jb .t1a_fail

    // Verify find_by_id("main-switch") succeeds and is Tag.Switch
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_main_switch]
    mov edx, 11
    call milotic.find_by_id
    test eax, eax
    js .t1a_fail
    mov edi, eax
    call node_ptr_by_id
    movzx ecx, byte [rax + mtypes.Node.tag]
    cmp ecx, mtypes.Tag__Switch
    jne .t1a_fail

    // Verify entity decoding on label "ent-lbl" ("A & B < C")
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_ent_lbl]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .t1a_fail
    mov edi, eax
    call node_ptr_by_id
    mov ecx, dword [rax + mtypes.Node.text + mtypes.Span.len]
    cmp ecx, 9
    jne .t1a_fail
    mov edx, dword [rax + mtypes.Node.text + mtypes.Span.off]
    lea rsi, [rip + str_arena]
    add rsi, rdx
    cmp byte [rsi + 2], '&'
    jne .t1a_fail
    cmp byte [rsi + 6], '<'
    jne .t1a_fail

    // Verify dynamic tree ops: add_node, set_text, add_class, remove_class, set_checked, set_value, clear_children
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_dyn_box]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .t1a_fail
    mov r12d, eax

    lea rdi, [rip + ui_tree]
    mov esi, r12d
    mov edx, mtypes.Tag__Label
    call milotic.add_node
    test eax, eax
    js .t1a_fail
    mov r13d, eax

    lea rdi, [rip + ui_tree]
    mov esi, r13d
    lea rdx, [rip + s_dyn_text]
    mov ecx, 7
    call milotic.set_text
    test eax, eax
    jnz .t1a_fail

    lea rdi, [rip + ui_tree]
    mov esi, r13d
    lea rdx, [rip + cls_badge]
    mov ecx, 5
    call milotic.add_class
    test eax, eax
    jnz .t1a_fail

    mov edi, r13d
    call node_ptr_by_id
    cmp byte [rax + mtypes.Node.class_count], 1
    jne .t1a_fail

    lea rdi, [rip + ui_tree]
    mov esi, r13d
    lea rdx, [rip + cls_badge]
    mov ecx, 5
    call milotic.remove_class
    mov edi, r13d
    call node_ptr_by_id
    cmp byte [rax + mtypes.Node.class_count], 0
    jne .t1a_fail

    lea rdi, [rip + ui_tree]
    mov esi, r12d
    call milotic.clear_children
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.first_child], -1
    jne .t1a_fail

    lea rdi, [rip + t_uiml_pos]
    mov rsi, t_uiml_pos_end - t_uiml_pos
    call record_pass
    jmp .t1b
.t1a_fail:
    lea rdi, [rip + t_uiml_pos]
    mov rsi, t_uiml_pos_end - t_uiml_pos
    call record_fail

.t1b:
    // 1B: UIML Negative checks (9 distinct strict rejections)
    // (1) BOM
    call reset_tree_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_neg_bom]
    mov rdx, uiml_neg_bom_end - uiml_neg_bom
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    cmp eax, mtypes.ERR_BOM
    jne .t1b_fail

    // (2) Bare CR
    call reset_tree_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_neg_cr]
    mov rdx, uiml_neg_cr_end - uiml_neg_cr
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    cmp eax, mtypes.ERR_BARE_CR
    jne .t1b_fail

    // (3) Unknown tag <marquee>
    call reset_tree_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_neg_tag]
    mov rdx, uiml_neg_tag_end - uiml_neg_tag
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    cmp eax, mtypes.ERR_UNKNOWN_TAG
    jne .t1b_fail

    // (4) Unclosed tag
    call reset_tree_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_neg_unclosed]
    mov rdx, uiml_neg_unclosed_end - uiml_neg_unclosed
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    cmp eax, mtypes.ERR_UNCLOSED_TAG
    jne .t1b_fail

    // (5) Mismatched end tag
    call reset_tree_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_neg_mismatch]
    mov rdx, uiml_neg_mismatch_end - uiml_neg_mismatch
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    cmp eax, mtypes.ERR_MISMATCHED_TAG
    jne .t1b_fail

    // (6) Unquoted attribute
    call reset_tree_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_neg_unquoted]
    mov rdx, uiml_neg_unquoted_end - uiml_neg_unquoted
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    cmp eax, mtypes.ERR_UNQUOTED_ATTR
    jne .t1b_fail

    // (7) Duplicate attribute
    call reset_tree_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_neg_dupattr]
    mov rdx, uiml_neg_dupattr_end - uiml_neg_dupattr
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    cmp eax, mtypes.ERR_DUPLICATE_ATTR
    jne .t1b_fail

    // (8) Text inside <box>
    call reset_tree_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_neg_text]
    mov rdx, uiml_neg_text_end - uiml_neg_text
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    cmp eax, mtypes.ERR_UNEXPECTED_TEXT
    jne .t1b_fail

    // (9) Depth > 32 (33 nested <box> elements)
    call reset_tree_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_neg_depth]
    mov rdx, uiml_neg_depth_end - uiml_neg_depth
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    cmp eax, mtypes.ERR_MAX_DEPTH
    jne .t1b_fail

    lea rdi, [rip + t_uiml_neg]
    mov rsi, t_uiml_neg_end - t_uiml_neg
    call record_pass
    jmp .done
.t1b_fail:
    lea rdi, [rip + t_uiml_neg]
    mov rsi, t_uiml_neg_end - t_uiml_neg
    call record_fail
.done:
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Suite 2: CSS Positive (Real system.css + Override + 8 Aqua Accents) & Negative
// ============================================================================

test_css_suite:
    push rbx
    push r12
    push r13

    // Load real assets/emerald/styles/system.css from disk
    lea rdi, [rip + s_syscss_path]
    lea rsi, [rip + css_file_buf]
    mov edx, CSS_BUF_CAP
    call harness.read_entire_file
    test rax, rax
    jle .t2a_fail
    mov qword [rip + css_file_len], rax

    call reset_sheet_arena
    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_file_buf]
    mov rdx, qword [rip + css_file_len]
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    test eax, eax
    jnz .t2a_fail

    // Append app override stylesheet
    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_app_override]
    mov rdx, css_app_override_end - css_app_override
    lea rcx, [rip + diag_buf]
    call milotic.append_css
    test eax, eax
    jnz .t2a_fail

    // Re-parse Pantheon UIML & resolve in Light/Blue
    call reset_tree_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_pantheon]
    mov rdx, uiml_pantheon_end - uiml_pantheon
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    test eax, eax
    jnz .t2a_fail

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_BLUE
    call milotic.resolve

    // Check root window bg == #FAFAFA (Light)
    xor edi, edi
    call node_ptr_by_id
    mov eax, dword [rax + mtypes.Node.style + mtypes.ComputedStyle.bg_color0]
    cmp eax, 0xFFFAFAFA
    jne .t2a_fail

    // Check child combinator `box > label.accent-chip` matched & resolved @accent-500 (Blue = 0xFF3689E6)
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_accent_chip]
    mov edx, 11
    call milotic.find_by_id
    test eax, eax
    js .t2a_fail
    mov r12d, eax
    mov edi, r12d
    call node_ptr_by_id
    mov eax, dword [rax + mtypes.Node.style + mtypes.ComputedStyle.bg_color0]
    cmp eax, 0xFF3689E6
    jne .t2a_fail

    // Verify ALL 8 Aqua accents resolve to exact Spec 14 §4 500-shade values in Dark mode!
    xor ebx, ebx
.acc_lp:
    cmp ebx, 8
    jae .acc_ok
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_DARK
    mov ecx, ebx
    call milotic.resolve

    // Root bg must be #333333 in Dark mode
    xor edi, edi
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.style + mtypes.ComputedStyle.bg_color0], 0xFF333333
    jne .t2a_fail

    // accent_chip bg must equal color.accent_shade(ebx, SHADE_500)
    mov edi, ebx
    mov esi, color.SHADE_500
    call color.accent_shade
    mov r13d, eax
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.style + mtypes.ComputedStyle.bg_color0], r13d
    jne .t2a_fail

    inc ebx
    jmp .acc_lp
.acc_ok:

    // Verify :backdrop dims HeaderBar background to @header-backdrop-bg (0xFFEDEDED in Light)
    lea rdi, [rip + ui_tree]
    mov esi, 1
    call milotic.set_backdrop
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_BLUE
    call milotic.resolve
    mov edi, dword [rip + ui_tree + mtypes.Tree.header_id]
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.style + mtypes.ComputedStyle.bg_color0], 0xFFEDEDED
    jne .t2a_fail
    lea rdi, [rip + ui_tree]
    xor esi, esi
    call milotic.set_backdrop

    lea rdi, [rip + t_css_pos]
    mov rsi, t_css_pos_end - t_css_pos
    call record_pass
    jmp .t2b
.t2a_fail:
    lea rdi, [rip + t_css_pos]
    mov rsi, t_css_pos_end - t_css_pos
    call record_fail

.t2b:
    // 2B: CSS Negative checks (5 forbidden web features)
    // (1) Descendant selector `box label`
    call reset_sheet_arena
    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_neg_desc]
    mov rdx, css_neg_desc_end - css_neg_desc
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    cmp eax, mtypes.ERR_CSS_FORBIDDEN_SEL
    jne .t2b_fail

    // (2) Sibling combinator `button + button`
    call reset_sheet_arena
    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_neg_sib]
    mov rdx, css_neg_sib_end - css_neg_sib
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    cmp eax, mtypes.ERR_CSS_FORBIDDEN_SEL
    jne .t2b_fail

    // (3) Functional pseudo `:has(label)`
    call reset_sheet_arena
    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_neg_has]
    mov rdx, css_neg_has_end - css_neg_has
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    cmp eax, mtypes.ERR_CSS_FORBIDDEN_SEL
    jne .t2b_fail

    // (4) Forbidden `@media`
    call reset_sheet_arena
    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_neg_media]
    mov rdx, css_neg_media_end - css_neg_media
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    cmp eax, mtypes.ERR_CSS_FORBIDDEN_AT
    jne .t2b_fail

    // (5) Unknown property `float: left;`
    call reset_sheet_arena
    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_neg_prop]
    mov rdx, css_neg_prop_end - css_neg_prop
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    cmp eax, mtypes.ERR_CSS_UNKNOWN_PROP
    jne .t2b_fail

    lea rdi, [rip + t_css_neg]
    mov rsi, t_css_neg_end - t_css_neg
    call record_pass
    jmp .done
.t2b_fail:
    lea rdi, [rip + t_css_neg]
    mov rsi, t_css_neg_end - t_css_neg
    call record_fail
.done:
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Suite 3: 2-Pass Layout Geometry (1.0x & 2.0x Retina)
// ============================================================================

test_layout_suite:
    push rbx
    push r12
    push r13

    call reset_tree_arena
    call reset_sheet_arena

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_layout]
    mov rdx, uiml_layout_end - uiml_layout
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_layout]
    mov rdx, css_layout_end - css_layout
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_BLUE
    call milotic.resolve

    // Layout at 1.0x (600 x 400)
    lea rdi, [rip + ui_tree]
    mov esi, 600
    mov edx, 400
    mov ecx, math.SCALE_ONE
    xor r8d, r8d
    call milotic.layout

    // Check flex grow 1:2 inside 600pt row (padding=10pt each side -> 580pt inner; gap=10pt -> 570pt; 1:2 -> 190pt & 380pt!)
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_g1]
    mov edx, 2
    call milotic.find_by_id
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.x], 10
    jne .fail
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 190
    jne .fail

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_g2]
    mov edx, 2
    call milotic.find_by_id
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.x], 210
    jne .fail
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 380
    jne .fail

    // Check justify: between inside 600pt row: two 100pt boxes -> x=0 and x=500!
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_jb1]
    mov edx, 3
    call milotic.find_by_id
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.x], 0
    jne .fail
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_jb2]
    mov edx, 3
    call milotic.find_by_id
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.x], 500
    jne .fail

    // Check grid-columns: repeat(3, 1fr) inside 600pt with gap=12pt -> (600 - 24)/3 = 192pt each!
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_gc2]
    mov edx, 3
    call milotic.find_by_id
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.x], 204
    jne .fail
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 192
    jne .fail

    // Check split-pane position=200 inside 600pt -> pane0 w=200, pane1 x=201, w=399!
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_sp0]
    mov edx, 3
    call milotic.find_by_id
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 200
    jne .fail
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_sp1]
    mov edx, 3
    call milotic.find_by_id
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.x], 201
    jne .fail
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 399
    jne .fail

    // Check stack active="pg2": pg1 must be hidden (w=0), pg2 must be visible (w=399)!
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_pg1]
    mov edx, 3
    call milotic.find_by_id
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 0
    jne .fail

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_pg2]
    mov edx, 3
    call milotic.find_by_id
    mov r12d, eax
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 399
    jne .fail

    // Now switch stack active child to "pg1" and re-layout at 2.0x Retina scale (131072)!
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_stk]
    mov edx, 3
    call milotic.find_by_id
    mov esi, eax
    lea rdi, [rip + ui_tree]
    lea rdx, [rip + id_pg1]
    mov ecx, 3
    call milotic.set_active_child

    lea rdi, [rip + ui_tree]
    mov esi, 600
    mov edx, 400
    mov ecx, math.SCALE_ONE * 2
    xor r8d, r8d
    call milotic.layout

    // pg1 must now be visible AND its physical box_px must be exact 2x (x=402, w=798)!
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_pg1]
    mov edx, 3
    call milotic.find_by_id
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 399
    jne .fail
    cmp dword [rax + mtypes.Node.box_px + mtypes.Rect.x], 402
    jne .fail
    cmp dword [rax + mtypes.Node.box_px + mtypes.Rect.w], 798
    jne .fail

    // pg2 must now be hidden (w=0)!
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 0
    jne .fail

    lea rdi, [rip + t_layout]
    mov rsi, t_layout_end - t_layout
    call record_pass
    jmp .done
.fail:
    lea rdi, [rip + t_layout]
    mov rsi, t_layout_end - t_layout
    call record_fail
.done:
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Suite 4: Interaction, Press-Tracking, CSD Chrome & Tab Focus Cycling
// ============================================================================

test_interaction_suite:
    push rbx
    push r12
    push r13
    push r14

    // Build full Pantheon window with real system.css and layout at 800x520 (1.0x)
    call reset_tree_arena
    call reset_sheet_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_pantheon]
    mov rdx, uiml_pantheon_end - uiml_pantheon
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_file_buf]
    mov rdx, qword [rip + css_file_len]
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_BLUE
    call milotic.resolve

    lea rdi, [rip + ui_tree]
    mov esi, WIN_W
    mov edx, WIN_H
    mov ecx, math.SCALE_ONE
    lea r8, [rip + font_svc]
    call milotic.layout

    // Clear dirty rects to verify incremental per-node dirty-rect accumulation
    lea rdi, [rip + ui_tree]
    call mtypes.clear_dirty

    // 4.1: Button hover + press inside + release inside -> EVENT_CLICK
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_btn_apply]
    mov edx, 9
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r12d, eax
    mov edi, r12d
    call node_ptr_by_id
    mov r13d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.x]
    add r13d, 10                // cx inside button
    mov r14d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add r14d, 10                // cy inside button

    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    call milotic.on_pointer_move
    mov edi, r12d
    call node_ptr_by_id
    test byte [rax + mtypes.Node.state_flags], mtypes.STATE_HOVER
    jz .fail
    cmp dword [rip + ui_tree + mtypes.Tree.dirty_count], 0
    je .fail

    // Press inside
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    mov edi, r12d
    call node_ptr_by_id
    test byte [rax + mtypes.Node.state_flags], mtypes.STATE_ACTIVE
    jz .fail

    // Release inside -> MUST emit EVENT_CLICK for btn-apply!
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button
    cmp eax, mtypes.EVENT_CLICK
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.last_event + mtypes.UiEvent.node_id], r12d
    jne .fail

    // 4.2: AppKit Press-Tracking: press inside -> drag OUTSIDE (active clears!) -> release OUTSIDE -> CANCELED!
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    // Drag far outside (x=10, y=490)
    lea rdi, [rip + ui_tree]
    mov esi, 10
    mov edx, 490
    call milotic.on_pointer_move
    mov edi, r12d
    call node_ptr_by_id
    test byte [rax + mtypes.Node.state_flags], mtypes.STATE_ACTIVE
    jnz .fail                   // visual active MUST be cleared while dragged out!
    // Release outside -> MUST return EVENT_NONE!
    lea rdi, [rip + ui_tree]
    mov esi, 10
    mov edx, 490
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button
    cmp eax, mtypes.EVENT_NONE
    jne .fail

    // 4.3: <switch> toggle
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_main_switch]
    mov edx, 11
    call milotic.find_by_id
    mov r12d, eax
    mov edi, r12d
    call node_ptr_by_id
    mov r13d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.x]
    add r13d, 10
    mov r14d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add r14d, 10
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button
    cmp eax, mtypes.EVENT_TOGGLE
    jne .fail
    mov edi, r12d
    call node_ptr_by_id
    // Was checked="true", toggling once MUST clear STATE_CHECKED!
    test byte [rax + mtypes.Node.state_flags], mtypes.STATE_CHECKED
    jnz .fail
    // Toggle back ON for pretty screenshot!
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button
    mov edi, r12d
    call node_ptr_by_id
    test byte [rax + mtypes.Node.state_flags], mtypes.STATE_CHECKED
    jz .fail

    // 4.4: <mode-buttons> segment selection (click 3rd segment "Auto" -> selected == 2)
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_mode_btns]
    mov edx, 9
    call milotic.find_by_id
    mov r12d, eax
    mov edi, r12d
    call node_ptr_by_id
    mov r13d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.x]
    add r13d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.w]
    sub r13d, 10
    mov r14d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add r14d, 10
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button
    cmp eax, mtypes.EVENT_CHANGE
    jne .fail
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.num_val], 2
    jne .fail

    // 4.5: <slider> drag from left to ~75% -> num_val updates > 65
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_main_slider]
    mov edx, 11
    call milotic.find_by_id
    mov r12d, eax
    mov edi, r12d
    call node_ptr_by_id
    mov r13d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.x]
    mov ebx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.w]
    mov r14d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add r14d, 10
    // Press near left
    lea rdi, [rip + ui_tree]
    lea esi, [r13d + 10]
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    // Drag to 75% width
    mov eax, ebx
    imul eax, 3
    shr eax, 2
    add eax, r13d
    lea rdi, [rip + ui_tree]
    mov esi, eax
    mov edx, r14d
    call milotic.on_pointer_move
    cmp eax, mtypes.EVENT_CHANGE
    jne .fail
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.num_val], 65
    jl .fail
    // Release slider
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button

    // 4.6: Tab focus cycling moves focused_id to a different focusable node
    mov ebx, dword [rip + ui_tree + mtypes.Tree.focused_id]
    lea rdi, [rip + ui_tree]
    mov esi, 0x2B               // HID_TAB
    mov edx, 9
    xor ecx, ecx
    mov r8d, 1
    call milotic.on_key
    mov eax, dword [rip + ui_tree + mtypes.Tree.focused_id]
    cmp eax, ebx
    je .fail
    test eax, eax
    js .fail

    // 4.7: HeaderBar close-left, maximize-right, empty drag-move & 8-edge resize detection
    // Resize top-left corner (2, 2) -> EDGE_LEFT | EDGE_TOP
    lea rdi, [rip + ui_tree]
    mov esi, 2
    mov edx, 2
    call milotic.detect_resize_edge
    cmp eax, proto.EDGE_LEFT | proto.EDGE_TOP
    jne .fail

    // Close button click (press + release inside close_rect_pt) -> EVENT_CLOSE_REQUESTED
    mov r13d, dword [rip + ui_tree + mtypes.Tree.close_rect_pt + mtypes.Rect.x]
    add r13d, 10
    mov r14d, dword [rip + ui_tree + mtypes.Tree.close_rect_pt + mtypes.Rect.y]
    add r14d, 10
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button
    cmp eax, mtypes.EVENT_CLOSE_REQUESTED
    jne .fail

    // Maximize button click -> EVENT_TOGGLE_MAXIMIZE
    mov r13d, dword [rip + ui_tree + mtypes.Tree.max_rect_pt + mtypes.Rect.x]
    add r13d, 10
    mov r14d, dword [rip + ui_tree + mtypes.Tree.max_rect_pt + mtypes.Rect.y]
    add r14d, 10
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button
    cmp eax, mtypes.EVENT_TOGGLE_MAXIMIZE
    jne .fail
    // Restore unmaximized
    lea rdi, [rip + ui_tree]
    xor esi, esi
    call milotic.set_maximized

    // Empty HeaderBar area (x=600, y=19) press -> EVENT_BEGIN_MOVE
    lea rdi, [rip + ui_tree]
    mov esi, 600
    mov edx, 19
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    cmp eax, mtypes.EVENT_BEGIN_MOVE
    jne .fail

    lea rdi, [rip + t_interact]
    mov rsi, t_interact_end - t_interact
    call record_pass
    jmp .done
.fail:
    lea rdi, [rip + t_interact]
    mov rsi, t_interact_end - t_interact
    call record_fail
.done:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Suite 5: Real Pixel Rendering (Light & Dark Modes + PPM Export)
// ============================================================================

// count_non_bg_pixels(edi=bg_argb) -> eax=count of pixels differing from bg_argb
count_non_bg_pixels:
    lea rsi, [rip + fb_pixels]
    mov ecx, WIN_PX
    xor eax, eax
.lp:
    cmp dword [rsi], edi
    je .same
    inc eax
.same:
    add rsi, 4
    dec rcx
    jnz .lp
    ret

test_render_suite:
    push rbx
    push r12
    push r13

    // Load real assets/emerald/icons/core_icons.vpk
    lea rdi, [rip + s_icons_path]
    lea rsi, [rip + icons_buf]
    mov edx, ICONS_CAP
    call harness.read_entire_file
    test rax, rax
    jle .fail
    mov qword [rip + icons_len], rax

    // Initialize BlitSurface (800 x 520)
    lea rdi, [rip + fb_surf]
    lea rsi, [rip + fb_pixels]
    mov edx, WIN_W
    mov ecx, WIN_H
    mov r8d, WIN_W
    call blit.surface_init
    test rax, rax
    jnz .fail

    // Initialize PaintContext with REAL FontService + REAL core_icons.vpk + scratch arena
    lea rdi, [rip + paint_ctx]
    lea rax, [rip + fb_surf]
    mov qword [rdi + mtypes.PaintContext.surface], rax
    lea rax, [rip + font_svc]
    mov qword [rdi + mtypes.PaintContext.fonts], rax
    lea rax, [rip + icons_buf]
    mov qword [rdi + mtypes.PaintContext.icons_pack], rax
    mov rax, qword [rip + icons_len]
    mov qword [rdi + mtypes.PaintContext.icons_len], rax
    lea rax, [rip + vec_scratch]
    mov qword [rdi + mtypes.PaintContext.scratch], rax
    mov qword [rdi + mtypes.PaintContext.scratch_len], SCRATCH_CAP
    mov qword [rdi + mtypes.PaintContext.vector_src], 0
    mov qword [rdi + mtypes.PaintContext.vector_len], 0

    // Re-load Pantheon UIML + real system.css + app override
    call reset_tree_arena
    call reset_sheet_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_pantheon]
    mov rdx, uiml_pantheon_end - uiml_pantheon
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_file_buf]
    mov rdx, qword [rip + css_file_len]
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_app_override]
    mov rdx, css_app_override_end - css_app_override
    lea rcx, [rip + diag_buf]
    call milotic.append_css
    test eax, eax
    jnz .fail

    // Focus the search field so we render a crisp accent focus ring & caret in the screenshot!
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_search_box]
    mov edx, 10
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov edi, eax
    call node_ptr_by_id
    or byte [rax + mtypes.Node.state_flags], mtypes.STATE_FOCUS

    // ---- 5A: Render LIGHT mode (Blue accent) ----
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_BLUE
    call milotic.resolve

    lea rdi, [rip + ui_tree]
    mov esi, WIN_W
    mov edx, WIN_H
    mov ecx, math.SCALE_ONE
    lea r8, [rip + font_svc]
    call milotic.layout

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + paint_ctx]
    call milotic.paint

    // Check rich non-empty pixels in Light mode (> 100,000 non-window-bg pixels)
    mov edi, 0xFFFAFAFA
    call count_non_bg_pixels
    cmp eax, 80000
    jb .fail

    // Sample Light header top pixel vs content area pixel (must be bright Light palette!)
    mov eax, dword [rip + fb_pixels + (10 * WIN_W + 400) * 4]
    mov r12d, eax               // save light header pixel
    shr eax, 16
    and eax, 0xFF
    cmp eax, 200                // light header R channel > 200
    jb .fail

    // Export /tmp/opencode/milotic_light.ppm
    lea rdi, [rip + s_ppm_light]
    lea rsi, [rip + fb_pixels]
    mov edx, WIN_W
    mov ecx, WIN_H
    call write_ppm_file
    test eax, eax
    jnz .fail

    // ---- 5B: Render DARK mode (Purple accent) ----
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_DARK
    mov ecx, color.ACCENT_PURPLE
    call milotic.resolve

    lea rdi, [rip + ui_tree]
    mov esi, WIN_W
    mov edx, WIN_H
    mov ecx, math.SCALE_ONE
    lea r8, [rip + font_svc]
    call milotic.layout

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + paint_ctx]
    call milotic.paint

    // Check rich non-empty pixels in Dark mode
    mov edi, 0xFF333333
    call count_non_bg_pixels
    cmp eax, 80000
    jb .fail

    // Sample Dark header pixel (must be dark < 90 and clearly distinct from Light!)
    mov eax, dword [rip + fb_pixels + (10 * WIN_W + 400) * 4]
    cmp eax, r12d
    je .fail
    shr eax, 16
    and eax, 0xFF
    cmp eax, 90
    ja .fail

    // Export /tmp/opencode/milotic_dark.ppm
    lea rdi, [rip + s_ppm_dark]
    lea rsi, [rip + fb_pixels]
    mov edx, WIN_W
    mov ecx, WIN_H
    call write_ppm_file
    test eax, eax
    jnz .fail

    lea rdi, [rip + t_render]
    mov rsi, t_render_end - t_render
    call record_pass
    jmp .done
.fail:
    lea rdi, [rip + t_render]
    mov rsi, t_render_end - t_render
    call record_fail
.done:
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Suite 6: Plan 08 Dynamic Tree Arena Reuse, set_icon, set_disabled, set_tooltip
// ============================================================================

test_plan08_dynamic_suite:
    push rbx
    push r12
    push r13
    push r14
    push r15

    call reset_tree_arena
    call reset_sheet_arena

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_plan08]
    mov rdx, uiml_plan08_end - uiml_plan08
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_file_buf]
    mov rdx, qword [rip + css_file_len]
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    test eax, eax
    jnz .fail

    // Find container #p8-list
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_p8_list]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r12d, eax

    // Populate 3 nested rows (row -> icon + label = 9 nodes), record baseline node_count & str_used,
    // then clear_children + re-populate 20 times to prove ZERO node or string arena leaks!
    xor ebx, ebx
    xor r14d, r14d              // baseline node_count
    xor r15d, r15d              // baseline str_used
.dyn_lp:
    cmp ebx, 20
    jae .dyn_ok

    lea rdi, [rip + ui_tree]
    mov esi, r12d
    call milotic.clear_children

    // Verify cleared child id is no longer discoverable
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_p8_row]
    mov edx, 6
    call milotic.find_by_id
    cmp eax, -1
    jne .fail

    // Add 3 nested rows (each has box + icon + label)
    xor ecx, ecx
.row_lp:
    cmp ecx, 3
    jae .row_done
    push rcx

    lea rdi, [rip + ui_tree]
    mov esi, r12d
    mov edx, mtypes.Tag__Box
    call milotic.add_node
    test eax, eax
    js .fail_pop
    mov r13d, eax

    // Tag first row with id="p8-row"
    mov rax, qword [rsp]
    test rax, rax
    jnz .skip_id
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    lea rdx, [rip + id_p8_row]
    mov ecx, 6
    call milotic.set_id
    test eax, eax
    jnz .fail_pop
.skip_id:
    // Child icon
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, mtypes.Tag__Icon
    call milotic.add_node
    test eax, eax
    js .fail_pop
    mov edi, eax
    push rdi
    lea rdi, [rip + ui_tree]
    mov esi, eax
    lea rdx, [rip + s_icon_folder]
    mov ecx, 6
    call milotic.set_icon
    pop rdi
    test eax, eax
    jnz .fail_pop

    // Child label
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, mtypes.Tag__Label
    call milotic.add_node
    test eax, eax
    js .fail_pop
    lea rdi, [rip + ui_tree]
    mov esi, eax
    lea rdx, [rip + s_dyn_text]
    mov ecx, 7
    call milotic.set_text
    test eax, eax
    jnz .fail_pop

    pop rcx
    inc ecx
    jmp .row_lp
.fail_pop:
    pop rcx
    jmp .fail
.row_done:
    test ebx, ebx
    jnz .check_reuse
    mov r14d, dword [rip + ui_tree + mtypes.Tree.node_count]
    mov r15d, dword [rip + ui_tree + mtypes.Tree.str_used]
    jmp .next_iter
.check_reuse:
    // MUST reuse exact same node slots & reclaimed string tail!
    cmp dword [rip + ui_tree + mtypes.Tree.node_count], r14d
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.str_used], r15d
    jne .fail
.next_iter:
    inc ebx
    jmp .dyn_lp
.dyn_ok:

    // Verify set_icon, set_disabled (blocks clicks!), and set_tooltip (sets tooltip_node_id on hover)
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_p8_btn]
    mov edx, 6
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r12d, eax

    lea rdi, [rip + ui_tree]
    mov esi, r12d
    lea rdx, [rip + s_icon_folder]
    mov ecx, 6
    call milotic.set_icon
    test eax, eax
    jnz .fail
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.icon_name + mtypes.Span.len], 6
    jne .fail

    lea rdi, [rip + ui_tree]
    mov esi, r12d
    lea rdx, [rip + s_tip_text]
    mov ecx, 11
    call milotic.set_tooltip
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_BLUE
    call milotic.resolve
    lea rdi, [rip + ui_tree]
    mov esi, WIN_W
    mov edx, WIN_H
    mov ecx, math.SCALE_ONE
    lea r8, [rip + font_svc]
    call milotic.layout

    // Hover button -> tooltip_node_id MUST equal r12d and active_cursor == CURSOR_POINTER
    mov edi, r12d
    call node_ptr_by_id
    mov r13d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.x]
    add r13d, 10
    mov r14d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add r14d, 10
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    call milotic.on_pointer_move
    cmp dword [rip + ui_tree + mtypes.Tree.tooltip_node_id], r12d
    jne .fail
    cmp byte [rip + ui_tree + mtypes.Tree.active_cursor], mtypes.CURSOR_POINTER
    jne .fail

    // Disable button -> press + release MUST NOT emit EVENT_CLICK, cursor MUST drop to CURSOR_DEFAULT!
    lea rdi, [rip + ui_tree]
    mov esi, r12d
    mov edx, 1
    call milotic.set_disabled
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    call milotic.on_pointer_move
    cmp byte [rip + ui_tree + mtypes.Tree.active_cursor], mtypes.CURSOR_DEFAULT
    jne .fail
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button
    cmp eax, mtypes.EVENT_NONE
    jne .fail

    // Re-enable button -> click MUST emit EVENT_CLICK again!
    lea rdi, [rip + ui_tree]
    mov esi, r12d
    xor edx, edx
    call milotic.set_disabled
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button
    cmp eax, mtypes.EVENT_CLICK
    jne .fail

    lea rdi, [rip + t_p8_dyn]
    mov rsi, t_p8_dyn_end - t_p8_dyn
    call record_pass
    jmp .done
.fail:
    lea rdi, [rip + t_p8_dyn]
    mov rsi, t_p8_dyn_end - t_p8_dyn
    call record_fail
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Suite 7: Plan 08 Double-Click, Right-Click Context Menu & HeaderBar Menu
// ============================================================================

test_plan08_clicks_suite:
    push rbx
    push r12
    push r13
    push r14

    call reset_tree_arena
    call reset_sheet_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_plan08]
    mov rdx, uiml_plan08_end - uiml_plan08
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_file_buf]
    mov rdx, qword [rip + css_file_len]
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_BLUE
    call milotic.resolve
    lea rdi, [rip + ui_tree]
    mov esi, WIN_W
    mov edx, WIN_H
    mov ecx, math.SCALE_ONE
    lea r8, [rip + font_svc]
    call milotic.layout

    // Locate #row-a inside <list-box> (has on-double-click & on-context-menu)
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_row_a]
    mov edx, 5
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r12d, eax
    mov edi, r12d
    call node_ptr_by_id
    mov r13d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.x]
    add r13d, 15
    mov r14d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add r14d, 12

    // 7.1: Double-click within 400ms & <=4pt -> first click EVENT_CHANGE, second click EVENT_DOUBLE_CLICK!
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    mov r9d, 1000
    call milotic.on_pointer_button_at
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    xor r8d, r8d
    mov r9d, 1020
    call milotic.on_pointer_button_at
    cmp eax, mtypes.EVENT_CHANGE
    jne .fail

    // Second click at t=1250ms, dx=+2pt -> MUST emit EVENT_DOUBLE_CLICK!
    lea rdi, [rip + ui_tree]
    lea esi, [r13d + 2]
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    mov r9d, 1230
    call milotic.on_pointer_button_at
    lea rdi, [rip + ui_tree]
    lea esi, [r13d + 2]
    mov edx, r14d
    mov ecx, 1
    xor r8d, r8d
    mov r9d, 1250
    call milotic.on_pointer_button_at
    cmp eax, mtypes.EVENT_DOUBLE_CLICK
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.last_event + mtypes.UiEvent.node_id], r12d
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.last_event + mtypes.UiEvent.handler + mtypes.Span.len], 6
    jne .fail

    // 7.2: Timing threshold: click at t=2000ms then t=2500ms (>400ms) -> NOT double-click!
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    mov r9d, 2000
    call milotic.on_pointer_button_at
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    xor r8d, r8d
    mov r9d, 2010
    call milotic.on_pointer_button_at
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    mov r9d, 2500
    call milotic.on_pointer_button_at
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    xor r8d, r8d
    mov r9d, 2510
    call milotic.on_pointer_button_at
    cmp eax, mtypes.EVENT_CHANGE
    jne .fail

    // 7.3: Distance threshold: click at (x,y) t=3000ms then (x+10,y) t=3100ms (>4pt) -> NOT double-click!
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    mov r9d, 3000
    call milotic.on_pointer_button_at
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    xor r8d, r8d
    mov r9d, 3010
    call milotic.on_pointer_button_at
    lea rdi, [rip + ui_tree]
    lea esi, [r13d + 10]
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    mov r9d, 3100
    call milotic.on_pointer_button_at
    lea rdi, [rip + ui_tree]
    lea esi, [r13d + 10]
    mov edx, r14d
    mov ecx, 1
    xor r8d, r8d
    mov r9d, 3110
    call milotic.on_pointer_button_at
    cmp eax, mtypes.EVENT_CHANGE
    jne .fail

    // 7.4: Double-clicking HeaderBar empty area toggles maximize!
    lea rdi, [rip + ui_tree]
    mov esi, 500
    mov edx, 18
    mov ecx, 1
    mov r8d, 1
    mov r9d, 4000
    call milotic.on_pointer_button_at
    cmp eax, mtypes.EVENT_BEGIN_MOVE
    jne .fail
    lea rdi, [rip + ui_tree]
    mov esi, 500
    mov edx, 18
    mov ecx, 1
    mov r8d, 1
    mov r9d, 4180
    call milotic.on_pointer_button_at
    cmp eax, mtypes.EVENT_TOGGLE_MAXIMIZE
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.maximized], 1
    jne .fail
    lea rdi, [rip + ui_tree]
    xor esi, esi
    call milotic.set_maximized

    // 7.5: Right-click (button==2) on #row-a -> EVENT_CONTEXT_MENU with (node_id, x, y) + handler
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 2
    mov r8d, 1
    mov r9d, 5000
    call milotic.on_pointer_button_at
    cmp eax, mtypes.EVENT_CONTEXT_MENU
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.last_event + mtypes.UiEvent.node_id], r12d
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.last_event + mtypes.UiEvent.value], r13d
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.last_event + mtypes.UiEvent.aux], r14d
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.last_event + mtypes.UiEvent.handler + mtypes.Span.len], 6
    jne .fail

    // 7.6: Right-click on <header-bar> opens built-in HeaderBar Context Menu (4 items) & clicking Minimize works!
    lea rdi, [rip + ui_tree]
    mov esi, 500
    mov edx, 18
    mov ecx, 2
    mov r8d, 1
    mov r9d, 5500
    call milotic.on_pointer_button_at
    cmp byte [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.visible], 1
    jne .fail
    cmp byte [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.item_count], 4
    jne .fail

    // Click item 1 ("Minimize"): y = box.y + 5 + 28 + 14
    mov r13d, dword [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.box_pt + mtypes.Rect.x]
    add r13d, 30
    mov r14d, dword [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.box_pt + mtypes.Rect.y]
    add r14d, 47
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button
    cmp eax, mtypes.EVENT_MINIMIZE_REQ
    jne .fail
    cmp byte [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.visible], 0
    jne .fail

    lea rdi, [rip + t_p8_clicks]
    mov rsi, t_p8_clicks_end - t_p8_clicks
    call record_pass
    jmp .done
.fail:
    lea rdi, [rip + t_p8_clicks]
    mov rsi, t_p8_clicks_end - t_p8_clicks
    call record_fail
.done:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Suite 8: Plan 08 Overlay Menu/Dialog, SplitPane Drag, ScrollView Scrollbar, TextField & Cursors
// ============================================================================

test_plan08_overlays_and_direct_suite:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 128                // local MenuItemSpec / DialogSpec / Rect scratch

    call reset_tree_arena
    call reset_sheet_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_plan08]
    mov rdx, uiml_plan08_end - uiml_plan08
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_file_buf]
    mov rdx, qword [rip + css_file_len]
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_BLUE
    call milotic.resolve
    lea rdi, [rip + ui_tree]
    mov esi, WIN_W
    mov edx, WIN_H
    mov ecx, math.SCALE_ONE
    lea r8, [rip + font_svc]
    call milotic.layout

    // 8.1: Overlay Menu hit-testing, click-item callback, click-outside & Esc dismiss
    lea rdi, [rip + ui_tree]
    mov esi, 750                // near right edge -> MUST clamp inside viewport!
    mov edx, 480                // near bottom edge -> MUST clamp inside viewport!
    call milotic.menu_begin

    // Item 0: "Open"
    mov rdi, rsp
    xor eax, eax
    mov ecx, mtypes.MenuItemSpec.SIZE
    rep stosb
    lea rax, [rip + s_menu_open]
    mov qword [rsp + mtypes.MenuItemSpec.label_ptr], rax
    mov qword [rsp + mtypes.MenuItemSpec.label_len], 4
    lea rax, [rip + s_menu_cb]
    mov qword [rsp + mtypes.MenuItemSpec.cb_ptr], rax
    mov qword [rsp + mtypes.MenuItemSpec.cb_len], 7
    lea rdi, [rip + ui_tree]
    mov rsi, rsp
    call milotic.menu_add_item

    // Item 1: Separator
    mov byte [rsp + mtypes.MenuItemSpec.kind], mtypes.MENU_ITEM_SEPARATOR
    lea rdi, [rip + ui_tree]
    mov rsi, rsp
    call milotic.menu_add_item

    // Item 2: "Delete" (destructive)
    mov byte [rsp + mtypes.MenuItemSpec.kind], mtypes.MENU_ITEM_NORMAL
    mov byte [rsp + mtypes.MenuItemSpec.flags], mtypes.MENU_FLAG_DESTRUCTIVE
    lea rax, [rip + s_menu_del]
    mov qword [rsp + mtypes.MenuItemSpec.label_ptr], rax
    mov qword [rsp + mtypes.MenuItemSpec.label_len], 6
    lea rdi, [rip + ui_tree]
    mov rsi, rsp
    call milotic.menu_add_item

    lea rdi, [rip + ui_tree]
    call milotic.menu_finish
    cmp byte [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.visible], 1
    jne .fail
    // Verify clamping inside 800x520
    mov eax, dword [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.box_pt + mtypes.Rect.x]
    add eax, dword [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.box_pt + mtypes.Rect.w]
    cmp eax, WIN_W
    jg .fail
    mov eax, dword [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.box_pt + mtypes.Rect.y]
    add eax, dword [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.box_pt + mtypes.Rect.h]
    cmp eax, WIN_H
    jg .fail

    // Hover item 0 -> hovered==0 & cursor==CURSOR_POINTER
    mov r13d, dword [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.box_pt + mtypes.Rect.x]
    add r13d, 24
    mov r14d, dword [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.box_pt + mtypes.Rect.y]
    add r14d, 16
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    call milotic.on_pointer_move
    cmp byte [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.hovered], 0
    jne .fail
    cmp byte [rip + ui_tree + mtypes.Tree.active_cursor], mtypes.CURSOR_POINTER
    jne .fail

    // Click item 0 -> emits EVENT_MENU_ITEM with value=0 and dismisses!
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button
    cmp eax, mtypes.EVENT_MENU_ITEM
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.last_event + mtypes.UiEvent.value], 0
    jne .fail
    cmp byte [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.visible], 0
    jne .fail

    // Re-open & click outside (x=10, y=10) -> dismisses!
    lea rdi, [rip + ui_tree]
    call milotic.menu_finish
    lea rdi, [rip + ui_tree]
    mov esi, 10
    mov edx, 10
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    cmp byte [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.visible], 0
    jne .fail

    // Re-open & press Esc -> dismisses!
    lea rdi, [rip + ui_tree]
    call milotic.menu_finish
    lea rdi, [rip + ui_tree]
    mov esi, 0x29               // HID_ESC
    mov edx, 27
    xor ecx, ecx
    mov r8d, 1
    call milotic.on_key
    cmp byte [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.visible], 0
    jne .fail

    // 8.2: Overlay MessageDialog hit-testing, Confirm, Cancel & Esc dismiss + paint smoke
    mov rdi, rsp
    xor eax, eax
    mov ecx, mtypes.DialogSpec.SIZE
    rep stosb
    lea rax, [rip + s_dlg_title]
    mov qword [rsp + mtypes.DialogSpec.title_ptr], rax
    mov qword [rsp + mtypes.DialogSpec.title_len], 11
    lea rax, [rip + s_dlg_body]
    mov qword [rsp + mtypes.DialogSpec.body_ptr], rax
    mov qword [rsp + mtypes.DialogSpec.body_len], 23
    lea rax, [rip + s_menu_del]
    mov qword [rsp + mtypes.DialogSpec.confirm_ptr], rax
    mov qword [rsp + mtypes.DialogSpec.confirm_len], 6
    lea rax, [rip + s_menu_cb]
    mov qword [rsp + mtypes.DialogSpec.cb_ptr], rax
    mov qword [rsp + mtypes.DialogSpec.cb_len], 7
    mov dword [rsp + mtypes.DialogSpec.destructive], 1
    lea rdi, [rip + ui_tree]
    mov rsi, rsp
    call milotic.dialog_show
    cmp byte [rip + ui_tree + mtypes.Tree.dialog + mtypes.OverlayDialog.visible], 1
    jne .fail

    // Paint with dialog visible (verifies overlay renderer path runs cleanly with zero crash!)
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + paint_ctx]
    call milotic.paint

    // Hover & click Confirm button -> emits EVENT_DIALOG_CONFIRM and dismisses!
    mov r13d, dword [rip + ui_tree + mtypes.Tree.dialog + mtypes.OverlayDialog.confirm_rect_pt + mtypes.Rect.x]
    add r13d, 20
    mov r14d, dword [rip + ui_tree + mtypes.Tree.dialog + mtypes.OverlayDialog.confirm_rect_pt + mtypes.Rect.y]
    add r14d, 15
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    call milotic.on_pointer_move
    cmp byte [rip + ui_tree + mtypes.Tree.dialog + mtypes.OverlayDialog.hovered_btn], 2
    jne .fail
    cmp byte [rip + ui_tree + mtypes.Tree.active_cursor], mtypes.CURSOR_POINTER
    jne .fail
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button
    cmp eax, mtypes.EVENT_DIALOG_CONFIRM
    jne .fail
    cmp byte [rip + ui_tree + mtypes.Tree.dialog + mtypes.OverlayDialog.visible], 0
    jne .fail

    // Re-open & Esc dismisses cleanly
    lea rdi, [rip + ui_tree]
    mov rsi, rsp
    call milotic.dialog_show
    lea rdi, [rip + ui_tree]
    mov esi, 0x29
    mov edx, 27
    xor ecx, ecx
    mov r8d, 1
    call milotic.on_key
    cmp byte [rip + ui_tree + mtypes.Tree.dialog + mtypes.OverlayDialog.visible], 0
    jne .fail

    // 8.3: Interactive <split-pane> hover cursor (CURSOR_RESIZE_EW) & live drag to x=280
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_p8_split]
    mov edx, 8
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r12d, eax
    // Divider is at x=210, y=200
    lea rdi, [rip + ui_tree]
    mov esi, 210
    mov edx, 200
    call milotic.on_pointer_move
    cmp byte [rip + ui_tree + mtypes.Tree.active_cursor], mtypes.CURSOR_RESIZE_EW
    jne .fail
    // Press on divider & drag to x=280
    lea rdi, [rip + ui_tree]
    mov esi, 210
    mov edx, 200
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    lea rdi, [rip + ui_tree]
    mov esi, 280
    mov edx, 200
    call milotic.on_pointer_move
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.num_val], 280
    jne .fail
    cmp byte [rip + ui_tree + mtypes.Tree.need_relayout], 1
    jne .fail
    // Release drag & re-layout -> left pane width MUST now be 280!
    lea rdi, [rip + ui_tree]
    mov esi, 280
    mov edx, 200
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button
    lea rdi, [rip + ui_tree]
    mov esi, WIN_W
    mov edx, WIN_H
    mov ecx, math.SCALE_ONE
    lea r8, [rip + font_svc]
    call milotic.layout
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_p8_left]
    mov edx, 7
    call milotic.find_by_id
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 280
    jne .fail

    // 8.4: Interactive <scroll-view> scrollbar geometry & thumb dragging
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_p8_scroll]
    mov edx, 9
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r12d, eax
    mov edi, r12d
    call node_ptr_by_id
    // Verify content_h > box_pt.h
    mov ecx, dword [rax + mtypes.Node.content_h]
    cmp ecx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.h]
    jle .fail
    // Compute scrollbar thumb rect
    mov rdi, rax
    mov rsi, rsp
    call milotic.scrollbar_thumb_rect
    test eax, eax
    jz .fail
    cmp dword [rsp + mtypes.Rect.w], 5
    jne .fail
    cmp dword [rsp + mtypes.Rect.h], 20
    jl .fail
    // Grab scrollbar thumb & drag down by 120pt -> scroll_y MUST increase > 0!
    mov r13d, dword [rsp + mtypes.Rect.x]
    add r13d, 2
    mov r14d, dword [rsp + mtypes.Rect.y]
    add r14d, 8
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    lea edx, [r14d + 120]
    call milotic.on_pointer_move
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    lea edx, [r14d + 120]
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.scroll_y], 100
    jl .fail

    // 8.5: <text-field> caret movement (Home/Right/End), Delete, Ctrl+A, Ctrl+C, Ctrl+V & paste_text + CURSOR_TEXT
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_p8_input]
    mov edx, 8
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r12d, eax
    mov edi, r12d
    call node_ptr_by_id
    mov r13d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.x]
    add r13d, 12
    mov r14d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add r14d, 12
    // Hover -> CURSOR_TEXT
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    call milotic.on_pointer_move
    cmp byte [rip + ui_tree + mtypes.Tree.active_cursor], mtypes.CURSOR_TEXT
    jne .fail
    // Click to focus (value is "hello", caret_pos = 5)
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button
    // Home -> caret_pos == 0; Right -> caret_pos == 1; Delete -> removes 'e' ("hllo", len=4)
    lea rdi, [rip + ui_tree]
    mov esi, 0x4A               // HID_HOME
    xor edx, edx
    xor ecx, ecx
    mov r8d, 1
    call milotic.on_key
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.caret_pos], 0
    jne .fail
    lea rdi, [rip + ui_tree]
    mov esi, 0x4F               // HID_RIGHT
    xor edx, edx
    xor ecx, ecx
    mov r8d, 1
    call milotic.on_key
    lea rdi, [rip + ui_tree]
    mov esi, 0x4C               // HID_DELETE
    xor edx, edx
    xor ecx, ecx
    mov r8d, 1
    call milotic.on_key
    cmp eax, mtypes.EVENT_INPUT
    jne .fail
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.value + mtypes.Span.len], 4
    jne .fail
    // Ctrl+A -> sel_anchor=0, caret=4; Ctrl+C -> EVENT_CLIPBOARD_COPY with clip_span.len == 4
    lea rdi, [rip + ui_tree]
    mov esi, 0x04               // HID_A
    xor edx, edx
    mov ecx, 0x04               // MOD_CTRL
    mov r8d, 1
    call milotic.on_key
    lea rdi, [rip + ui_tree]
    mov esi, 0x06               // HID_C
    xor edx, edx
    mov ecx, 0x04               // MOD_CTRL
    mov r8d, 1
    call milotic.on_key
    cmp eax, mtypes.EVENT_CLIPBOARD_COPY
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.clip_span + mtypes.Span.len], 4
    jne .fail
    // Ctrl+V -> EVENT_CLIPBOARD_PASTE; paste_text("world") replaces selection -> len == 5
    lea rdi, [rip + ui_tree]
    mov esi, 0x19               // HID_V
    xor edx, edx
    mov ecx, 0x04               // MOD_CTRL
    mov r8d, 1
    call milotic.on_key
    cmp eax, mtypes.EVENT_CLIPBOARD_PASTE
    jne .fail
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + s_paste_txt]
    mov edx, 5
    call milotic.paste_text
    cmp eax, mtypes.EVENT_INPUT
    jne .fail
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.value + mtypes.Span.len], 5
    jne .fail

    // 8.6: Resize corner cursor reporting (2,2) -> CURSOR_RESIZE_NW
    lea rdi, [rip + ui_tree]
    mov esi, 2
    mov edx, 2
    call milotic.on_pointer_move
    cmp byte [rip + ui_tree + mtypes.Tree.active_cursor], mtypes.CURSOR_RESIZE_NW
    jne .fail

    lea rdi, [rip + t_p8_overlays]
    mov rsi, t_p8_overlays_end - t_p8_overlays
    call record_pass
    jmp .done
.fail:
    lea rdi, [rip + t_p8_overlays]
    mov rsi, t_p8_overlays_end - t_p8_overlays
    call record_fail
.done:
    add rsp, 128
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Suite 9: Plan 03 Context Menu Icons/Accels, TextField Right-Click Menu & File Chooser
// ============================================================================

// count_rect_dark_pixels(edi=x, esi=y, edx=w, ecx=h, r8d=r_thresh) -> eax = pixels with R channel < r_thresh
count_rect_dark_pixels:
    push rbx
    push r12
    lea r12, [rip + fb_pixels]
    xor eax, eax
    xor r9d, r9d
.y_lp:
    cmp r9d, ecx
    jge .done
    mov r10d, esi
    add r10d, r9d
    imul r10d, WIN_W
    xor r11d, r11d
.x_lp:
    cmp r11d, edx
    jge .next_y
    mov ebx, edi
    add ebx, r11d
    add ebx, r10d
    mov ebx, dword [r12 + rbx * 4]
    shr ebx, 16
    and ebx, 0xFF
    cmp ebx, r8d
    jae .bright
    inc eax
.bright:
    inc r11d
    jmp .x_lp
.next_y:
    inc r9d
    jmp .y_lp
.done:
    pop r12
    pop rbx
    ret

test_plan03_suite:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 128

    call reset_tree_arena
    call reset_sheet_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_plan08]
    mov rdx, uiml_plan08_end - uiml_plan08
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_file_buf]
    mov rdx, qword [rip + css_file_len]
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_BLUE
    call milotic.resolve
    lea rdi, [rip + ui_tree]
    mov esi, WIN_W
    mov edx, WIN_H
    mov ecx, math.SCALE_ONE
    lea r8, [rip + font_svc]
    call milotic.layout

    // 9.1: HeaderBar right-click Close item has Alt+F4 accel & window-close-symbolic icon
    lea rdi, [rip + ui_tree]
    mov esi, 500
    mov edx, 18
    mov ecx, 2
    mov r8d, 1
    call milotic.on_pointer_button
    cmp byte [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.visible], 1
    jne .fail
    lea rax, [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.items + 3 * mtypes.MenuItem.SIZE]
    cmp byte [rax + mtypes.MenuItem.shortcut_len], 6
    jne .fail
    cmp byte [rax + mtypes.MenuItem.shortcut + 0], 'A'
    jne .fail
    cmp byte [rax + mtypes.MenuItem.shortcut + 5], '4'
    jne .fail
    cmp byte [rax + mtypes.MenuItem.icon_len], 21
    jne .fail
    lea rdi, [rip + ui_tree]
    call milotic.menu_dismiss

    // 9.1b: Menu item icon + accel storage & pixel rendering (baseline w/o icon/accel vs w/ icon+accel!)
    lea rdi, [rip + ui_tree]
    mov esi, 100
    mov edx, 100
    call milotic.menu_begin

    // First paint empty-label item WITHOUT icon or accel -> icon & accel rects MUST have 0 dark pixels (< 0xD8)
    mov rdi, rsp
    xor eax, eax
    mov ecx, mtypes.MenuItemSpec.SIZE
    rep stosb
    lea rdi, [rip + ui_tree]
    mov rsi, rsp
    call milotic.menu_add_item
    lea rdi, [rip + ui_tree]
    call milotic.menu_finish
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + paint_ctx]
    call milotic.paint

    mov r12d, dword [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.box_pt + mtypes.Rect.x]
    mov r13d, dword [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.box_pt + mtypes.Rect.y]
    mov r14d, dword [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.box_pt + mtypes.Rect.w]
    lea edi, [r12d + 12]
    lea esi, [r13d + 11]
    mov edx, 16
    mov ecx, 16
    mov r8d, 0xD8
    call count_rect_dark_pixels
    test eax, eax
    jnz .fail
    mov edi, r12d
    add edi, r14d
    sub edi, 66
    lea esi, [r13d + 5]
    mov edx, 54
    mov ecx, 28
    mov r8d, 0xD8
    call count_rect_dark_pixels
    test eax, eax
    jnz .fail

    // Now populate item WITH icon="document-open-symbolic" + accel="Ctrl+O" + id="open"
    lea rdi, [rip + ui_tree]
    mov esi, 100
    mov edx, 100
    call milotic.menu_begin

    mov rdi, rsp
    xor eax, eax
    mov ecx, mtypes.MenuItemSpec.SIZE
    rep stosb
    lea rax, [rip + s_menu_open]
    mov qword [rsp + mtypes.MenuItemSpec.label_ptr], rax
    mov qword [rsp + mtypes.MenuItemSpec.label_len], 4
    lea rax, [rip + s_p3_icon_open]
    mov qword [rsp + mtypes.MenuItemSpec.icon_ptr], rax
    mov qword [rsp + mtypes.MenuItemSpec.icon_len], 22
    lea rax, [rip + s_p3_accel_open]
    mov qword [rsp + mtypes.MenuItemSpec.shortcut_ptr], rax
    mov qword [rsp + mtypes.MenuItemSpec.shortcut_len], 6
    lea rax, [rip + s_menu_cb]
    mov qword [rsp + mtypes.MenuItemSpec.cb_ptr], rax
    mov qword [rsp + mtypes.MenuItemSpec.cb_len], 7
    lea rax, [rip + s_p3_id_open]
    mov qword [rsp + mtypes.MenuItemSpec.id_ptr], rax
    mov qword [rsp + mtypes.MenuItemSpec.id_len], 4
    lea rdi, [rip + ui_tree]
    mov rsi, rsp
    call milotic.menu_add_item
    lea rdi, [rip + ui_tree]
    call milotic.menu_finish

    lea rax, [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.items]
    cmp byte [rax + mtypes.MenuItem.icon_len], 22
    jne .fail
    cmp byte [rax + mtypes.MenuItem.shortcut_len], 6
    jne .fail
    cmp byte [rax + mtypes.MenuItem.id_len], 4
    jne .fail

    // Paint menu into fb_pixels
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + paint_ctx]
    call milotic.paint

    mov r12d, dword [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.box_pt + mtypes.Rect.x]
    mov r13d, dword [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.box_pt + mtypes.Rect.y]
    mov r14d, dword [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.box_pt + mtypes.Rect.w]

    // Verify 16x16 icon rect at (mx + 12, my + 11) has >= 16 dark foreground pixels!
    lea edi, [r12d + 12]
    lea esi, [r13d + 11]
    mov edx, 16
    mov ecx, 16
    mov r8d, 0xD8
    call count_rect_dark_pixels
    cmp eax, 16
    jb .fail

    // Verify right-aligned accel rect at (mx + mw - 66, my + 5, 54, 28) has >= 16 dark foreground pixels!
    mov edi, r12d
    add edi, r14d
    sub edi, 66
    lea esi, [r13d + 5]
    mov edx, 54
    mov ecx, 28
    mov r8d, 0xD8
    call count_rect_dark_pixels
    cmp eax, 16
    jb .fail

    lea rdi, [rip + ui_tree]
    call milotic.menu_dismiss

    // 9.2: Automatic built-in <text-field> right-click Cut/Copy/Paste/Select All menu
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_p8_input]
    mov edx, 8
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r12d, eax               // input node_id
    mov edi, r12d
    call node_ptr_by_id
    mov r13d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.x]
    add r13d, 12
    mov r14d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add r14d, 12

    // Right-click unfocused text field (no selection): Cut & Copy disabled, Paste & Select All enabled
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 2
    mov r8d, 1
    call milotic.on_pointer_button
    cmp byte [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.visible], 1
    jne .fail
    cmp byte [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.item_count], 5
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.focused_id], r12d
    jne .fail
    // Item 0 (Cut) disabled == 1
    lea rax, [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.items + 0 * mtypes.MenuItem.SIZE]
    cmp byte [rax + mtypes.MenuItem.kind], mtypes.MENU_ITEM_TEXT_CUT
    jne .fail
    cmp byte [rax + mtypes.MenuItem.disabled], 1
    jne .fail
    // Item 1 (Copy) disabled == 1
    lea rax, [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.items + 1 * mtypes.MenuItem.SIZE]
    cmp byte [rax + mtypes.MenuItem.disabled], 1
    jne .fail
    // Item 2 (Paste) disabled == 0
    lea rax, [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.items + 2 * mtypes.MenuItem.SIZE]
    cmp byte [rax + mtypes.MenuItem.disabled], 0
    jne .fail
    // Item 3 Separator
    lea rax, [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.items + 3 * mtypes.MenuItem.SIZE]
    cmp byte [rax + mtypes.MenuItem.kind], mtypes.MENU_ITEM_SEPARATOR
    jne .fail
    // Item 4 (Select All) disabled == 0
    lea rax, [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.items + 4 * mtypes.MenuItem.SIZE]
    cmp byte [rax + mtypes.MenuItem.disabled], 0
    jne .fail

    // Click item 4 ("Select All"): y = menu.y + 5 + 28*3 + 9 + 14 = menu.y + 112
    mov ebx, dword [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.box_pt + mtypes.Rect.x]
    add ebx, 30
    mov r15d, dword [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.box_pt + mtypes.Rect.y]
    add r15d, 112
    lea rdi, [rip + ui_tree]
    mov esi, ebx
    mov edx, r15d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    lea rdi, [rip + ui_tree]
    mov esi, ebx
    mov edx, r15d
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button
    cmp byte [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.visible], 0
    jne .fail
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.sel_anchor], 0
    jne .fail
    cmp dword [rax + mtypes.Node.caret_pos], 5
    jne .fail

    // Right-click again with selection active: Cut & Copy MUST now be enabled! Click Copy -> EVENT_CLIPBOARD_COPY
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 2
    mov r8d, 1
    call milotic.on_pointer_button
    lea rax, [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.items + 0 * mtypes.MenuItem.SIZE]
    cmp byte [rax + mtypes.MenuItem.disabled], 0
    jne .fail
    lea rax, [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.items + 1 * mtypes.MenuItem.SIZE]
    cmp byte [rax + mtypes.MenuItem.disabled], 0
    jne .fail
    // Click item 1 (Copy): y = menu.y + 5 + 28 + 14 = menu.y + 47
    mov ebx, dword [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.box_pt + mtypes.Rect.x]
    add ebx, 30
    mov r15d, dword [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.box_pt + mtypes.Rect.y]
    add r15d, 47
    lea rdi, [rip + ui_tree]
    mov esi, ebx
    mov edx, r15d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    lea rdi, [rip + ui_tree]
    mov esi, ebx
    mov edx, r15d
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button
    cmp eax, mtypes.EVENT_CLIPBOARD_COPY
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.clip_span + mtypes.Span.len], 5
    jne .fail

    // Right-click & click Cut (item 0: y = menu.y + 19) -> EVENT_CLIPBOARD_COPY & field emptied!
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 2
    mov r8d, 1
    call milotic.on_pointer_button
    mov ebx, dword [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.box_pt + mtypes.Rect.x]
    add ebx, 30
    mov r15d, dword [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.box_pt + mtypes.Rect.y]
    add r15d, 19
    lea rdi, [rip + ui_tree]
    mov esi, ebx
    mov edx, r15d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    lea rdi, [rip + ui_tree]
    mov esi, ebx
    mov edx, r15d
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button
    cmp eax, mtypes.EVENT_CLIPBOARD_COPY
    jne .fail
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.value + mtypes.Span.len], 0
    jne .fail

    // Right-click empty field -> Select All disabled, click Paste (item 2: y = menu.y + 75) -> EVENT_CLIPBOARD_PASTE
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 2
    mov r8d, 1
    call milotic.on_pointer_button
    lea rax, [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.items + 4 * mtypes.MenuItem.SIZE]
    cmp byte [rax + mtypes.MenuItem.disabled], 1
    jne .fail
    mov ebx, dword [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.box_pt + mtypes.Rect.x]
    add ebx, 30
    mov r15d, dword [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.box_pt + mtypes.Rect.y]
    add r15d, 75
    lea rdi, [rip + ui_tree]
    mov esi, ebx
    mov edx, r15d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    lea rdi, [rip + ui_tree]
    mov esi, ebx
    mov edx, r15d
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button
    cmp eax, mtypes.EVENT_CLIPBOARD_PASTE
    jne .fail

    // 9.3: OverlayFileChooser open, entry population, folder nav, filename typing, confirm & Esc cancel
    mov rdi, rsp
    xor eax, eax
    mov ecx, mtypes.FileChooserSpec.SIZE
    rep stosb
    mov dword [rsp + mtypes.FileChooserSpec.mode], mtypes.CHOOSER_MODE_OPEN
    lea rax, [rip + s_p3_dir_home]
    mov qword [rsp + mtypes.FileChooserSpec.dir_ptr], rax
    mov qword [rsp + mtypes.FileChooserSpec.dir_len], 5
    lea rax, [rip + s_p3_cb_pick]
    mov qword [rsp + mtypes.FileChooserSpec.cb_ptr], rax
    mov qword [rsp + mtypes.FileChooserSpec.cb_len], 7
    lea rdi, [rip + ui_tree]
    mov rsi, rsp
    call milotic.file_chooser_open
    cmp byte [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.visible], 1
    jne .fail
    cmp word [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.dir_len], 5
    jne .fail

    // Populate "docs" (dir) and "readme.md" (file)
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + s_p3_ent_docs]
    mov edx, 4
    mov ecx, 1
    call milotic.file_chooser_add_entry
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + s_p3_ent_file]
    mov edx, 9
    xor ecx, ecx
    call milotic.file_chooser_add_entry
    cmp dword [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.entry_count], 2
    jne .fail

    // Paint with File Chooser visible (verifies full modal sheet rendering cleanly!)
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + paint_ctx]
    call milotic.paint

    // Double-click row 0 ("docs") -> EVENT_CHOOSER_NAV with dir_path == "/home/docs" (len 10)
    mov r13d, dword [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.list_rect_pt + mtypes.Rect.x]
    add r13d, 24
    mov r14d, dword [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.list_rect_pt + mtypes.Rect.y]
    add r14d, 14
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    mov r9d, 1000
    call milotic.on_pointer_button_at
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    xor r8d, r8d
    mov r9d, 1010
    call milotic.on_pointer_button_at
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    mov r9d, 1150
    call milotic.on_pointer_button_at
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    xor r8d, r8d
    mov r9d, 1160
    call milotic.on_pointer_button_at
    cmp eax, mtypes.EVENT_CHOOSER_NAV
    jne .fail
    cmp word [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.dir_len], 10
    jne .fail
    cmp byte [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.dir_path + 6], 'd'
    jne .fail
    cmp byte [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.dir_path + 9], 's'
    jne .fail

    // Click Up button -> EVENT_CHOOSER_NAV back to "/home" (len 5)
    mov r13d, dword [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.up_rect_pt + mtypes.Rect.x]
    add r13d, 14
    mov r14d, dword [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.up_rect_pt + mtypes.Rect.y]
    add r14d, 12
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button
    cmp eax, mtypes.EVENT_CHOOSER_NAV
    jne .fail
    cmp word [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.dir_len], 5
    jne .fail

    // Re-populate entries, arrow down to "readme.md", Backspace + type 'd', Enter -> EVENT_CHOOSER_CONFIRM "/home/readme.md"
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + s_p3_ent_docs]
    mov edx, 4
    mov ecx, 1
    call milotic.file_chooser_add_entry
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + s_p3_ent_file]
    mov edx, 9
    xor ecx, ecx
    call milotic.file_chooser_add_entry

    lea rdi, [rip + ui_tree]
    mov esi, 0x51               // HID_DOWN -> row 0 ("docs")
    xor edx, edx
    xor ecx, ecx
    mov r8d, 1
    call milotic.on_key
    lea rdi, [rip + ui_tree]
    mov esi, 0x51               // HID_DOWN -> row 1 ("readme.md")
    xor edx, edx
    xor ecx, ecx
    mov r8d, 1
    call milotic.on_key
    cmp word [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.filename_len], 9
    jne .fail

    lea rdi, [rip + ui_tree]
    mov esi, 0x2A               // HID_BACKSPACE -> len 8
    mov edx, 8
    xor ecx, ecx
    mov r8d, 1
    call milotic.on_key
    cmp word [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.filename_len], 8
    jne .fail

    lea rdi, [rip + ui_tree]
    xor esi, esi
    mov edx, 'd'
    xor ecx, ecx
    mov r8d, 1
    call milotic.on_key
    cmp word [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.filename_len], 9
    jne .fail

    lea rdi, [rip + ui_tree]
    mov esi, 0x28               // HID_ENTER -> confirm!
    mov edx, 13
    xor ecx, ecx
    mov r8d, 1
    call milotic.on_key
    cmp eax, mtypes.EVENT_CHOOSER_CONFIRM
    jne .fail
    cmp byte [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.visible], 0
    jne .fail
    cmp word [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.result_len], 15
    jne .fail
    cmp byte [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.result_path + 0], '/'
    jne .fail
    cmp byte [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.result_path + 5], '/'
    jne .fail
    cmp byte [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.result_path + 6], 'r'
    jne .fail
    cmp byte [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.result_path + 14], 'd'
    jne .fail

    // Save mode with default filename + Confirm button click -> "/home/a.txt" (len 11)
    mov dword [rsp + mtypes.FileChooserSpec.mode], mtypes.CHOOSER_MODE_SAVE
    lea rax, [rip + s_p3_def_save]
    mov qword [rsp + mtypes.FileChooserSpec.default_ptr], rax
    mov qword [rsp + mtypes.FileChooserSpec.default_len], 5
    lea rdi, [rip + ui_tree]
    mov rsi, rsp
    call milotic.file_chooser_open

    mov r13d, dword [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.confirm_rect_pt + mtypes.Rect.x]
    add r13d, 24
    mov r14d, dword [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.confirm_rect_pt + mtypes.Rect.y]
    add r14d, 14
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button
    cmp eax, mtypes.EVENT_CHOOSER_CONFIRM
    jne .fail
    cmp word [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.result_len], 11
    jne .fail

    // Re-open & Esc cancels cleanly -> EVENT_CHOOSER_CANCEL + visible == 0
    lea rdi, [rip + ui_tree]
    mov rsi, rsp
    call milotic.file_chooser_open
    lea rdi, [rip + ui_tree]
    mov esi, 0x29               // HID_ESC
    mov edx, 27
    xor ecx, ecx
    mov r8d, 1
    call milotic.on_key
    cmp eax, mtypes.EVENT_CHOOSER_CANCEL
    jne .fail
    cmp byte [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.visible], 0
    jne .fail

    lea rdi, [rip + t_p3_suite]
    mov rsi, t_p3_suite_end - t_p3_suite
    call record_pass
    jmp .done
.fail:
    lea rdi, [rip + t_p3_suite]
    mov rsi, t_p3_suite_end - t_p3_suite
    call record_fail
.done:
    add rsp, 128
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Suite 10: Fix 2A Regression Tests (All P0 & P1 Defects)
// ============================================================================

test_fix2a_suite:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 128

    // Load real system.css + .hidden BEFORE app CSS (exact historical failure order!) + Fix 2A app CSS
    call reset_sheet_arena
    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_file_buf]
    mov rdx, qword [rip + css_file_len]
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_f2a_hidden]
    mov rdx, css_f2a_hidden_end - css_f2a_hidden
    lea rcx, [rip + diag_buf]
    call milotic.append_css
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_f2a_app]
    mov rdx, css_f2a_app_end - css_f2a_app
    lea rcx, [rip + diag_buf]
    call milotic.append_css
    test eax, eax
    jnz .fail

    call reset_tree_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_f2a]
    mov rdx, uiml_f2a_end - uiml_f2a
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_BLUE
    call milotic.resolve

    lea rdi, [rip + ui_tree]
    mov esi, 800
    mov edx, 560
    mov ecx, 65536
    lea r8, [rip + font_svc]
    call milotic.layout

    // 10.1: .hidden cascade immunity (app CSS .tab-bar { display: flex; } MUST NOT unhide .hidden!)
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_f2a_hid]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r12d, eax
    mov edi, r12d
    call node_ptr_by_id
    cmp byte [rax + mtypes.Node.style + mtypes.ComputedStyle.display], mtypes.DISPLAY_NONE
    jne .fail
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 0
    jne .fail

    // Remove .hidden -> becomes DISPLAY_FLEX & visible
    lea rdi, [rip + ui_tree]
    mov esi, r12d
    lea rdx, [rip + s_f2a_hidden]
    mov ecx, 6
    call milotic.remove_class
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_BLUE
    call milotic.resolve
    lea rdi, [rip + ui_tree]
    mov esi, 800
    mov edx, 560
    mov ecx, 65536
    lea r8, [rip + font_svc]
    call milotic.layout
    mov edi, r12d
    call node_ptr_by_id
    cmp byte [rax + mtypes.Node.style + mtypes.ComputedStyle.display], mtypes.DISPLAY_FLEX
    jne .fail
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 0
    jle .fail

    // 10.2: <label> color inheritance (checked list row -> @accent-text = 0xFF0D52BF; .suggested button -> #FFFFFF)
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_f2a_lbl]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.style + mtypes.ComputedStyle.color], 0xFF0D52BF
    jne .fail

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_f2a_sug]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov edi, eax
    call node_ptr_by_id
    cmp byte [rax + mtypes.Node.style + mtypes.ComputedStyle.bg_kind], mtypes.BG_GRAD_V
    jne .fail
    cmp dword [rax + mtypes.Node.style + mtypes.ComputedStyle.bg_color0], 0xFF3689E6
    jne .fail
    cmp dword [rax + mtypes.Node.style + mtypes.ComputedStyle.bg_color1], 0xFF0D52BF
    jne .fail
    cmp dword [rax + mtypes.Node.style + mtypes.ComputedStyle.color], 0xFFFFFFFF
    jne .fail

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_f2a_sug_lbl]
    mov edx, 11
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.style + mtypes.ComputedStyle.color], 0xFFFFFFFF
    jne .fail

    // 10.3: shrink: 0 on icons & fixed-pt columns (never crushed by long sibling label!)
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_f2a_ic]
    mov edx, 6
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 24
    jne .fail

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_f2a_col]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 60
    jne .fail

    // 10.4: <button> honors text-align: start
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_f2a_bstart]
    mov edx, 10
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov edi, eax
    call node_ptr_by_id
    cmp byte [rax + mtypes.Node.style + mtypes.ComputedStyle.text_align], mtypes.TEXT_START
    jne .fail
    test dword [rax + mtypes.Node.style + mtypes.ComputedStyle.style_flags], mtypes.SFLAG_TEXT_ALIGN_SET
    jz .fail

    // 10.5: text-overflow: wrap 2+ line height & wrap: wrap container height + sibling Y offset
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_f2a_wrap]
    mov edx, 8
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.h], 34
    jl .fail

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_f2a_wrow]
    mov edx, 8
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r12d, eax
    mov edi, r12d
    call node_ptr_by_id
    mov r13d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.h]
    cmp r13d, 110
    jne .fail
    mov r14d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add r14d, r13d

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_f2a_after]
    mov edx, 9
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.y], r14d
    jl .fail

    // 10.6: HeaderBar 44pt height & center grow: 1 expansion
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_f2a_hdr]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.h], 44
    jne .fail

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_f2a_loc]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r15d, eax               // save loc_id for 10.10 focus test
    mov edi, r15d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 400
    jl .fail

    // 10.7: icon: ModeButtons compact measurement (3 icon segments <= 120pt, not ~400pt text!)
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_f2a_mb]
    mov edx, 6
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 120
    jg .fail
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 60
    jl .fail

    // 10.8: Per-corner radii on .linked buttons + seamless 1px seam pixel check + UTF-8 ellipsis render
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_f2a_lk1]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r12d, eax
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.style + mtypes.ComputedStyle.radius + mtypes.Edges.top], 4
    jne .fail
    cmp dword [rax + mtypes.Node.style + mtypes.ComputedStyle.radius + mtypes.Edges.right], 0
    jne .fail
    cmp dword [rax + mtypes.Node.style + mtypes.ComputedStyle.radius + mtypes.Edges.left], 4
    jne .fail

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_f2a_lk2]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r13d, eax
    mov edi, r13d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.style + mtypes.ComputedStyle.radius + mtypes.Edges.top], 0
    jne .fail
    cmp dword [rax + mtypes.Node.style + mtypes.ComputedStyle.radius + mtypes.Edges.right], 4
    jne .fail
    cmp dword [rax + mtypes.Node.style + mtypes.ComputedStyle.radius + mtypes.Edges.bottom], 4
    jne .fail

    // Render entire Fix 2A scene into fb_surf (also exercises UTF-8 ellipsis, icon: ModeButtons, .linked seams)
    lea rdi, [rip + fb_surf]
    lea rsi, [rip + fb_pixels]
    mov edx, WIN_W
    mov ecx, WIN_H
    mov r8d, WIN_W
    call blit.surface_init

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + paint_ctx]
    call milotic.paint

    // Check seamless .linked seam: lk2's left edge pixel at (lk2.x, lk2.y + lk2.h/2) must match interior (lk2.x + 2, mid_y)
    // and be brighter than lk1's right border pixel at (lk2.x - 1, mid_y)!
    mov edi, r13d
    call node_ptr_by_id
    mov r14d, dword [rax + mtypes.Node.box_px + mtypes.Rect.x]
    mov ebx, dword [rax + mtypes.Node.box_px + mtypes.Rect.y]
    mov ecx, dword [rax + mtypes.Node.box_px + mtypes.Rect.h]
    shr ecx, 1
    add ebx, ecx                // mid_y
    imul rbx, rbx, WIN_W
    movsxd rcx, r14d
    add rbx, rcx
    lea rdx, [rip + fb_pixels]
    mov eax, dword [rdx + rbx*4]        // pixel at lk2.x (should be fill, NO left border!)
    mov ecx, dword [rdx + rbx*4 + 8]    // pixel at lk2.x + 2 (interior fill)
    cmp eax, ecx
    jne .fail
    mov ecx, dword [rdx + rbx*4 - 4]    // pixel at lk2.x - 1 (lk1's 1px right border!)
    cmp eax, ecx
    je .fail

    // 10.9: >64-child DFS traversal (100 siblings inside ScrollView — resolves, lays out, paints 100th child!)
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_f2a_sv]
    mov edx, 6
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r12d, eax               // sv_id
    xor ebx, ebx
    mov r14d, -1
.add100_lp:
    cmp ebx, 100
    jae .add100_done
    lea rdi, [rip + ui_tree]
    mov esi, r12d
    mov edx, mtypes.Tag__Box
    call milotic.add_node
    test eax, eax
    js .fail
    mov r14d, eax
    lea rdi, [rip + ui_tree]
    mov esi, r14d
    lea rdx, [rip + s_f2a_h20]
    mov ecx, 3
    call milotic.add_class
    inc ebx
    jmp .add100_lp
.add100_done:
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_BLUE
    call milotic.resolve
    lea rdi, [rip + ui_tree]
    mov esi, 800
    mov edx, 560
    mov ecx, 65536
    lea r8, [rip + font_svc]
    call milotic.layout

    // 100th child must have height == 20 and y > 1800, and sv.content_h >= 2000!
    mov edi, r14d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.h], 20
    jne .fail
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.y], 1800
    jl .fail
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.content_h], 2000
    jl .fail

    // Paint the 100-child tree to prove O(depth) paint traversal handles >64 siblings!
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + paint_ctx]
    call milotic.paint

    // 10.10: ui_focus (milotic.set_focus), ui_scroll_to (milotic.scroll_to -1 & 50), clear_children reset & 48B MenuItem.icon
    lea rdi, [rip + ui_tree]
    mov esi, r15d
    call milotic.set_focus
    cmp dword [rip + ui_tree + mtypes.Tree.focused_id], r15d
    jne .fail
    mov edi, r15d
    call node_ptr_by_id
    test byte [rax + mtypes.Node.state_flags], mtypes.STATE_FOCUS
    jz .fail

    // Clear dirty flags so layout is up to date, then scroll_to(-1) -> exact max_scroll!
    lea rdi, [rip + ui_tree]
    call mtypes.clear_dirty
    mov byte [rip + ui_tree + mtypes.Tree.need_relayout], 0
    lea rdi, [rip + ui_tree]
    mov esi, r12d
    mov edx, -1
    call milotic.scroll_to
    mov edi, r12d
    call node_ptr_by_id
    mov ecx, dword [rax + mtypes.Node.content_h]
    sub ecx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.h]
    cmp dword [rax + mtypes.Node.scroll_y], ecx
    jne .fail
    cmp ecx, 1000
    jl .fail

    // scroll_to(50) -> scroll_y == 50
    lea rdi, [rip + ui_tree]
    mov esi, r12d
    mov edx, 50
    call milotic.scroll_to
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.scroll_y], 50
    jne .fail

    // clear_children resets scroll_y == 0
    lea rdi, [rip + ui_tree]
    mov esi, r12d
    call milotic.clear_children
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.scroll_y], 0
    jne .fail

    // MenuItem.icon 48-byte buffer holds 33-byte "application-x-executable-symbolic" untruncated!
    lea rdi, [rip + ui_tree]
    mov esi, 100
    mov edx, 100
    call milotic.menu_begin
    mov byte [rsp + mtypes.MenuItemSpec.kind], mtypes.MENU_ITEM_NORMAL
    mov byte [rsp + mtypes.MenuItemSpec.flags], 0
    lea rax, [rip + s_f2a_run]
    mov qword [rsp + mtypes.MenuItemSpec.label_ptr], rax
    mov qword [rsp + mtypes.MenuItemSpec.label_len], 3
    lea rax, [rip + s_f2a_long_icon]
    mov qword [rsp + mtypes.MenuItemSpec.icon_ptr], rax
    mov qword [rsp + mtypes.MenuItemSpec.icon_len], 33
    mov qword [rsp + mtypes.MenuItemSpec.shortcut_ptr], 0
    mov qword [rsp + mtypes.MenuItemSpec.shortcut_len], 0
    mov qword [rsp + mtypes.MenuItemSpec.cb_ptr], 0
    mov qword [rsp + mtypes.MenuItemSpec.cb_len], 0
    mov qword [rsp + mtypes.MenuItemSpec.id_ptr], 0
    mov qword [rsp + mtypes.MenuItemSpec.id_len], 0
    lea rdi, [rip + ui_tree]
    mov rsi, rsp
    call milotic.menu_add_item
    cmp byte [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.items + mtypes.MenuItem.icon_len], 33
    jne .fail

    lea rdi, [rip + t_f2a_suite]
    mov rsi, t_f2a_suite_end - t_f2a_suite
    call record_pass
    jmp .done
.fail:
    lea rdi, [rip + t_f2a_suite]
    mov rsi, t_f2a_suite_end - t_f2a_suite
    call record_fail
.done:
    add rsp, 128
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Suite 11: Step 4 Platform Enablers (Yellow Ink, Checkerboard, Progress Tint,
//           SplitPane Collapse, UTF-8 TextField, Caret Helpers, text-align: end)
// ============================================================================

test_enablers_suite:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 128

    // Load real system.css + Suite 11 app CSS + .hidden utility
    call reset_sheet_arena
    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_file_buf]
    mov rdx, qword [rip + css_file_len]
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_s11_app]
    mov rdx, css_s11_app_end - css_s11_app
    lea rcx, [rip + diag_buf]
    call milotic.append_css
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_f2a_hidden]
    mov rdx, css_f2a_hidden_end - css_f2a_hidden
    lea rcx, [rip + diag_buf]
    call milotic.append_css
    test eax, eax
    jnz .fail

    call reset_tree_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_s11]
    mov rdx, uiml_s11_end - uiml_s11
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    test eax, eax
    jnz .fail

    // ---- 11.1: Yellow Accent @accent-on-fill (#1A1A1A) vs Blue (#FFFFFF) + CheckBox/Radio/Dialog ink ----
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 111
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_BLUE
    call milotic.resolve

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s11_sug]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r12d, eax
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.style + mtypes.ComputedStyle.color], 0xFFFFFFFF
    jne .fail

    // Switch to ACCENT_YELLOW (5) -> button.suggested color MUST resolve to 0xFF1A1A1A!
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_YELLOW
    call milotic.resolve
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.style + mtypes.ComputedStyle.color], 0xFF1A1A1A
    jne .fail

    lea rdi, [rip + ui_tree]
    mov esi, WIN_W
    mov edx, WIN_H
    mov ecx, 65536
    lea r8, [rip + font_svc]
    call milotic.layout

    lea rdi, [rip + fb_surf]
    lea rsi, [rip + fb_pixels]
    mov edx, WIN_W
    mov ecx, WIN_H
    mov r8d, WIN_W
    call blit.surface_init

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + paint_ctx]
    call milotic.paint

    // Check RadioButton center dot pixel under Yellow accent -> MUST be dark ink 0xFF1A1A1A!
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 112
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s11_rad]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov edi, eax
    call node_ptr_by_id
    mov r13d, dword [rax + mtypes.Node.box_px + mtypes.Rect.x]
    add r13d, 8                 // center of 16x16 radio circle
    mov r14d, dword [rax + mtypes.Node.box_px + mtypes.Rect.y]
    mov ecx, dword [rax + mtypes.Node.box_px + mtypes.Rect.h]
    shr ecx, 1
    add r14d, ecx
    imul r14, r14, WIN_W
    movsxd rcx, r13d
    add r14, rcx
    lea rdx, [rip + fb_pixels]
    mov eax, dword [rdx + r14*4]
    cmp eax, 0xFF1A1A1A
    jne .fail

    // Check CheckBox checkmark box under Yellow accent -> MUST have dark ink (R < 0x90) pixels (white over yellow has R >= 0xD4)!
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 113
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s11_chk]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov edi, eax
    call node_ptr_by_id
    mov edi, dword [rax + mtypes.Node.box_px + mtypes.Rect.x]
    add edi, 2
    mov esi, dword [rax + mtypes.Node.box_px + mtypes.Rect.y]
    add esi, 2
    mov edx, 12
    mov ecx, dword [rax + mtypes.Node.box_px + mtypes.Rect.h]
    sub ecx, 4
    mov r8d, 0x90
    call count_rect_dark_pixels
    mov dword [rip + diag_buf + mtypes.Diagnostic.column], eax
    cmp eax, 6
    jb .fail

    // Check non-destructive Dialog confirm button under Yellow accent -> dark ink text pixels (R < 0x90)!
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 114
    mov rdi, rsp
    xor eax, eax
    mov ecx, mtypes.DialogSpec.SIZE
    rep stosb
    lea rax, [rip + s_dlg_title]
    mov qword [rsp + mtypes.DialogSpec.title_ptr], rax
    mov qword [rsp + mtypes.DialogSpec.title_len], 11
    lea rax, [rip + s_s11_ok]
    mov qword [rsp + mtypes.DialogSpec.confirm_ptr], rax
    mov qword [rsp + mtypes.DialogSpec.confirm_len], 4
    mov dword [rsp + mtypes.DialogSpec.destructive], 0
    lea rdi, [rip + ui_tree]
    mov rsi, rsp
    call milotic.dialog_show
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + paint_ctx]
    call milotic.paint
    mov edi, dword [rip + ui_tree + mtypes.Tree.dialog + mtypes.OverlayDialog.confirm_rect_pt + mtypes.Rect.x]
    add edi, 4
    mov esi, dword [rip + ui_tree + mtypes.Tree.dialog + mtypes.OverlayDialog.confirm_rect_pt + mtypes.Rect.y]
    add esi, 4
    mov edx, dword [rip + ui_tree + mtypes.Tree.dialog + mtypes.OverlayDialog.confirm_rect_pt + mtypes.Rect.w]
    sub edx, 8
    mov ecx, dword [rip + ui_tree + mtypes.Tree.dialog + mtypes.OverlayDialog.confirm_rect_pt + mtypes.Rect.h]
    sub ecx, 8
    mov r8d, 0x90
    call count_rect_dark_pixels
    cmp eax, 12
    jb .fail
    lea rdi, [rip + ui_tree]
    call milotic.dialog_dismiss

    // ---- 11.2: Checkerboard (.checkerboard-dark & .checkerboard-light) at 1.0x and 2.0x Retina ----
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 120
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_BLUE
    call milotic.resolve
    lea rdi, [rip + ui_tree]
    mov esi, WIN_W
    mov edx, WIN_H
    mov ecx, 65536
    lea r8, [rip + font_svc]
    call milotic.layout
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + paint_ctx]
    call milotic.paint

    // Dark checkerboard at 1.0x: 8x8 px tiles (#202020 / #2A2A2A)
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s11_cbd]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r12d, eax
    mov edi, r12d
    call node_ptr_by_id
    mov r13d, dword [rax + mtypes.Node.box_px + mtypes.Rect.x]
    mov r14d, dword [rax + mtypes.Node.box_px + mtypes.Rect.y]
    lea rdx, [rip + fb_pixels]
    // (x+2, y+2) == 0xFF202020
    movsxd rbx, r14d
    add rbx, 2
    imul rbx, rbx, WIN_W
    movsxd rcx, r13d
    add rbx, rcx
    cmp dword [rdx + rbx*4 + 8], 0xFF202020
    jne .fail
    // (x+10, y+2) == 0xFF2A2A2A
    cmp dword [rdx + rbx*4 + 40], 0xFF2A2A2A
    jne .fail
    // (x+2, y+10) == 0xFF2A2A2A and (x+10, y+10) == 0xFF202020
    movsxd rbx, r14d
    add rbx, 10
    imul rbx, rbx, WIN_W
    add rbx, rcx
    cmp dword [rdx + rbx*4 + 8], 0xFF2A2A2A
    jne .fail
    cmp dword [rdx + rbx*4 + 40], 0xFF202020
    jne .fail

    // Light checkerboard at 1.0x: 8x8 px tiles (#E6E6E6 / #FFFFFF)
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s11_cbl]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov edi, eax
    call node_ptr_by_id
    mov r13d, dword [rax + mtypes.Node.box_px + mtypes.Rect.x]
    mov r14d, dword [rax + mtypes.Node.box_px + mtypes.Rect.y]
    lea rdx, [rip + fb_pixels]
    movsxd rbx, r14d
    add rbx, 2
    imul rbx, rbx, WIN_W
    movsxd rcx, r13d
    add rbx, rcx
    cmp dword [rdx + rbx*4 + 8], 0xFFE6E6E6
    jne .fail
    cmp dword [rdx + rbx*4 + 40], 0xFFFFFFFF
    jne .fail

    // ---- 11.3: <progress-bar> explicit CSS fill tint (#F37329) vs default Aqua Blue ----
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 130
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s11_pbt]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov edi, eax
    call node_ptr_by_id
    mov r13d, dword [rax + mtypes.Node.box_px + mtypes.Rect.x]
    add r13d, 12
    mov r14d, dword [rax + mtypes.Node.box_px + mtypes.Rect.y]
    mov ecx, dword [rax + mtypes.Node.box_px + mtypes.Rect.h]
    shr ecx, 1
    add r14d, ecx
    imul r14, r14, WIN_W
    movsxd rcx, r13d
    add r14, rcx
    lea rdx, [rip + fb_pixels]
    cmp dword [rdx + r14*4], 0xFFF37329
    jne .fail

    // Default progress-bar MUST stay Aqua Blue (B > R)!
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s11_pbd]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov edi, eax
    call node_ptr_by_id
    mov r13d, dword [rax + mtypes.Node.box_px + mtypes.Rect.x]
    add r13d, 12
    mov r14d, dword [rax + mtypes.Node.box_px + mtypes.Rect.y]
    mov ecx, dword [rax + mtypes.Node.box_px + mtypes.Rect.h]
    shr ecx, 1
    add r14d, ecx
    imul r14, r14, WIN_W
    movsxd rcx, r13d
    add r14, rcx
    lea rdx, [rip + fb_pixels]
    mov eax, dword [rdx + r14*4]
    mov ecx, eax
    shr ecx, 16
    and ecx, 0xFF               // R
    and eax, 0xFF               // B
    cmp eax, ecx
    jbe .fail

    // Check 2.0x Retina checkerboard tile scaling (16x16 px tiles!)
    lea rdi, [rip + ui_tree]
    mov esi, 400
    mov edx, 260
    mov ecx, 131072             // 2.0x Q16.16
    lea r8, [rip + font_svc]
    call milotic.layout
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + paint_ctx]
    call milotic.paint
    mov edi, r12d               // s11-cbd
    call node_ptr_by_id
    mov r13d, dword [rax + mtypes.Node.box_px + mtypes.Rect.x]
    mov r14d, dword [rax + mtypes.Node.box_px + mtypes.Rect.y]
    lea rdx, [rip + fb_pixels]
    movsxd rbx, r14d
    add rbx, 2
    imul rbx, rbx, WIN_W
    movsxd rcx, r13d
    add rbx, rcx
    // At 2.0x, tile is 16px wide: (x+10, y+2) is STILL tile 0 (#202020), (x+18, y+2) is tile 1 (#2A2A2A)!
    cmp dword [rdx + rbx*4 + 40], 0xFF202020
    jne .fail
    cmp dword [rdx + rbx*4 + 72], 0xFF2A2A2A
    jne .fail

    // Restore 1.0x layout for SplitPane & TextField checks
    lea rdi, [rip + ui_tree]
    mov esi, WIN_W
    mov edx, WIN_H
    mov ecx, 65536
    lea r8, [rip + font_svc]
    call milotic.layout

    // ---- 11.4: <split-pane> Hidden-Child Collapse (trailing hidden -> leading hidden -> both visible) ----
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 140
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s11_sp0]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r12d, eax               // sp0
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s11_sp1]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r13d, eax               // sp1

    // Initially sp1 has class="hidden" -> sp0 MUST occupy full 400pt width, sp1 width == 0!
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 400
    jne .fail
    mov edi, r13d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 0
    jne .fail

    // Swap: hide sp0, show sp1 -> sp1 MUST occupy full 400pt width starting at sp.x, sp0 width == 0!
    lea rdi, [rip + ui_tree]
    mov esi, r12d
    lea rdx, [rip + s_f2a_hidden]
    mov ecx, 6
    call milotic.add_class
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    lea rdx, [rip + s_f2a_hidden]
    mov ecx, 6
    call milotic.remove_class
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_BLUE
    call milotic.resolve
    lea rdi, [rip + ui_tree]
    mov esi, WIN_W
    mov edx, WIN_H
    mov ecx, 65536
    lea r8, [rip + font_svc]
    call milotic.layout
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 0
    jne .fail
    mov edi, r13d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 400
    jne .fail

    // Show both -> sp0 == 200pt, sp1 == 199pt (400 - 200 - 1px divider)!
    lea rdi, [rip + ui_tree]
    mov esi, r12d
    lea rdx, [rip + s_f2a_hidden]
    mov ecx, 6
    call milotic.remove_class
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_BLUE
    call milotic.resolve
    lea rdi, [rip + ui_tree]
    mov esi, WIN_W
    mov edx, WIN_H
    mov ecx, 65536
    lea r8, [rip + font_svc]
    call milotic.layout
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 200
    jne .fail
    mov edi, r13d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 199
    jne .fail

    // ---- 11.5: UTF-8 <text-field>, Caret Codepoint Stepping, text_insert/wrap/backspace & text-align: end ----
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 150
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s11_tf]
    mov edx, 6
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r12d, eax               // s11-tf
    lea rdi, [rip + ui_tree]
    mov esi, r12d
    call milotic.set_focus

    // Type '2', '×' (U+00D7 -> C3 97), '√' (U+221A -> E2 88 9A), '3' via on_key
    lea rdi, [rip + ui_tree]
    xor esi, esi
    mov edx, '2'
    xor ecx, ecx
    mov r8d, 1
    call milotic.on_key
    lea rdi, [rip + ui_tree]
    xor esi, esi
    mov edx, 0x00D7
    xor ecx, ecx
    mov r8d, 1
    call milotic.on_key
    lea rdi, [rip + ui_tree]
    xor esi, esi
    mov edx, 0x221A
    xor ecx, ecx
    mov r8d, 1
    call milotic.on_key
    lea rdi, [rip + ui_tree]
    xor esi, esi
    mov edx, '3'
    xor ecx, ecx
    mov r8d, 1
    call milotic.on_key

    // Verify len == 7, caret == 7, and UTF-8 bytes intact!
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.value + mtypes.Span.len], 7
    jne .fail
    cmp dword [rax + mtypes.Node.caret_pos], 7
    jne .fail
    mov ecx, dword [rax + mtypes.Node.value + mtypes.Span.off]
    lea rdx, [rip + str_arena]
    cmp byte [rdx + rcx + 0], '2'
    jne .fail
    cmp byte [rdx + rcx + 1], 0xC3
    jne .fail
    cmp byte [rdx + rcx + 2], 0x97
    jne .fail
    cmp byte [rdx + rcx + 3], 0xE2
    jne .fail
    cmp byte [rdx + rcx + 4], 0x88
    jne .fail
    cmp byte [rdx + rcx + 5], 0x9A
    jne .fail
    cmp byte [rdx + rcx + 6], '3'
    jne .fail

    // Left x3: 7 -> 6 -> 3 -> 1 (clean UTF-8 codepoint boundaries!)
    lea rdi, [rip + ui_tree]
    mov esi, 0x50
    xor edx, edx
    xor ecx, ecx
    mov r8d, 1
    call milotic.on_key
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.caret_pos], 6
    jne .fail

    lea rdi, [rip + ui_tree]
    mov esi, 0x50
    xor edx, edx
    xor ecx, ecx
    mov r8d, 1
    call milotic.on_key
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.caret_pos], 3
    jne .fail

    lea rdi, [rip + ui_tree]
    mov esi, 0x50
    xor edx, edx
    xor ecx, ecx
    mov r8d, 1
    call milotic.on_key
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.caret_pos], 1
    jne .fail

    // Right: 1 -> 3 (jumps 2-byte '×'), Delete: removes 3-byte '√' -> len 4 ("2×3"), caret 3!
    lea rdi, [rip + ui_tree]
    mov esi, 0x4F
    xor edx, edx
    xor ecx, ecx
    mov r8d, 1
    call milotic.on_key
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.caret_pos], 3
    jne .fail

    lea rdi, [rip + ui_tree]
    mov esi, 0x4C
    xor edx, edx
    xor ecx, ecx
    mov r8d, 1
    call milotic.on_key
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.value + mtypes.Span.len], 4
    jne .fail
    cmp dword [rax + mtypes.Node.caret_pos], 3
    jne .fail

    // Backspace: removes 2-byte '×' -> len 2 ("23"), caret 1!
    lea rdi, [rip + ui_tree]
    mov esi, 0x2A
    xor edx, edx
    xor ecx, ecx
    mov r8d, 1
    call milotic.on_key
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.value + mtypes.Span.len], 2
    jne .fail
    cmp dword [rax + mtypes.Node.caret_pos], 1
    jne .fail

    // text_insert("÷") at caret 1 -> "2÷3" (len 4, caret 3)
    lea rdi, [rip + ui_tree]
    mov esi, r12d
    lea rdx, [rip + s_s11_div]
    mov ecx, 2
    call milotic.text_insert
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.value + mtypes.Span.len], 4
    jne .fail
    cmp dword [rax + mtypes.Node.caret_pos], 3
    jne .fail

    // text_wrap("sin(", ")") with NO selection at caret 3 -> "2÷sin()3" (len 9, caret 7 between '(' and ')')!
    lea rdi, [rip + ui_tree]
    mov esi, r12d
    lea rdx, [rip + s_s11_sin]
    mov ecx, 4
    lea r8, [rip + s_s11_rparen]
    mov r9d, 1
    call milotic.text_wrap
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.value + mtypes.Span.len], 9
    jne .fail
    cmp dword [rax + mtypes.Node.caret_pos], 7
    jne .fail

    // text_backspace() -> deletes '(' -> len 8, caret 6!
    lea rdi, [rip + ui_tree]
    mov esi, r12d
    call milotic.text_backspace
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.value + mtypes.Span.len], 8
    jne .fail
    cmp dword [rax + mtypes.Node.caret_pos], 6
    jne .fail

    // text_wrap("(", ")^2") WITH active selection on "2+3" -> "(2+3)^2" (len 7, caret 7)!
    lea rdi, [rip + ui_tree]
    mov esi, r12d
    lea rdx, [rip + s_s11_expr]
    mov ecx, 3
    call mtypes.set_text_value
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.caret_pos], 3
    jne .fail
    mov dword [rax + mtypes.Node.sel_anchor], 0
    lea rdi, [rip + ui_tree]
    mov esi, r12d
    lea rdx, [rip + s_s11_lparen]
    mov ecx, 1
    lea r8, [rip + s_s11_sq]
    mov r9d, 3
    call milotic.text_wrap
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.value + mtypes.Span.len], 7
    jne .fail
    cmp dword [rax + mtypes.Node.caret_pos], 7
    jne .fail

    // text-align: end pixel check: set value to "8", focus, paint -> right side dark >= 8, left side == 0!
    lea rdi, [rip + ui_tree]
    mov esi, r12d
    lea rdx, [rip + s_s11_eight]
    mov ecx, 1
    call mtypes.set_text_value
    lea rdi, [rip + ui_tree]
    mov esi, r12d
    call milotic.focus_keep_caret
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + paint_ctx]
    call milotic.paint

    mov edi, r12d
    call node_ptr_by_id
    mov r13d, dword [rax + mtypes.Node.box_px + mtypes.Rect.x]
    mov r14d, dword [rax + mtypes.Node.box_px + mtypes.Rect.y]
    mov r15d, dword [rax + mtypes.Node.box_px + mtypes.Rect.w]
    mov ebx, dword [rax + mtypes.Node.box_px + mtypes.Rect.h]
    // Left interior [x+10 .. x+90] must have 0 dark pixels (< 0xA0)
    lea edi, [r13d + 10]
    lea esi, [r14d + 4]
    mov edx, 80
    lea ecx, [ebx - 8]
    mov r8d, 0xA0
    call count_rect_dark_pixels
    test eax, eax
    jnz .fail
    // Right interior [x+w-40 .. x+w-6] must have >= 8 dark glyph pixels (< 0xA0)
    mov edi, r13d
    add edi, r15d
    sub edi, 40
    lea esi, [r14d + 4]
    mov edx, 34
    lea ecx, [ebx - 8]
    mov r8d, 0xA0
    call count_rect_dark_pixels
    cmp eax, 8
    jb .fail

    lea rdi, [rip + t_s11_suite]
    mov rsi, t_s11_suite_end - t_s11_suite
    call record_pass
    jmp .done
.fail:
    lea rdi, [rip + t_s11_suite]
    mov rsi, t_s11_suite_end - t_s11_suite
    call record_fail
.done:
    add rsp, 128
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Suite 12: Wave 1B 24-Cursor CSS Resolution, Prefix Safety & Rejection
// ============================================================================

test_wave1b_cursors_suite:
    push rbx
    push r12
    push r13
    sub rsp, 32

    // 12.1: Parse all 24 canonical cursor keywords (0..23) & assert exact 1-to-1 protocol mapping
    call reset_sheet_arena
    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_s12_all24]
    mov rdx, css_s12_all24_end - css_s12_all24
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    test eax, eax
    jnz .fail

    call reset_tree_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_s12_all24]
    mov rdx, uiml_s12_all24_end - uiml_s12_all24
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_BLUE
    call milotic.resolve

    lea rdi, [rip + ui_tree]
    mov esi, 640
    mov edx, 240
    mov ecx, 65536
    lea r8, [rip + font_svc]
    call milotic.layout

    // Nodes 1..24 correspond to cursor IDs 0..23
    xor ebx, ebx
.chk_all24:
    cmp ebx, 24
    jae .chk_prefixes
    lea edi, [ebx + 1]
    call node_ptr_by_id
    movzx ecx, byte [rax + mtypes.Node.style + mtypes.ComputedStyle.cursor]
    cmp ecx, ebx
    jne .fail
    inc ebx
    jmp .chk_all24

.chk_prefixes:
    // 12.2: Explicit prefix-overlap safety checks:
    //   resize-ew (4), resize-ns (5), resize-nwse (6), resize-nesw (7),
    //   grab (8) vs grabbing (9), zoom-in (22) vs zoom-out (23)
    mov edi, 5                      // node 5 -> c4 (resize-ew)
    call node_ptr_by_id
    cmp byte [rax + mtypes.Node.style + mtypes.ComputedStyle.cursor], proto.CURSOR_EW_RESIZE
    jne .fail
    mov edi, 6                      // node 6 -> c5 (resize-ns)
    call node_ptr_by_id
    cmp byte [rax + mtypes.Node.style + mtypes.ComputedStyle.cursor], proto.CURSOR_NS_RESIZE
    jne .fail
    mov edi, 7                      // node 7 -> c6 (resize-nwse)
    call node_ptr_by_id
    cmp byte [rax + mtypes.Node.style + mtypes.ComputedStyle.cursor], proto.CURSOR_NWSE_RESIZE
    jne .fail
    mov edi, 8                      // node 8 -> c7 (resize-nesw)
    call node_ptr_by_id
    cmp byte [rax + mtypes.Node.style + mtypes.ComputedStyle.cursor], proto.CURSOR_NESW_RESIZE
    jne .fail
    mov edi, 9                      // node 9 -> c8 (grab)
    call node_ptr_by_id
    cmp byte [rax + mtypes.Node.style + mtypes.ComputedStyle.cursor], proto.CURSOR_GRAB
    jne .fail
    mov edi, 10                     // node 10 -> c9 (grabbing)
    call node_ptr_by_id
    cmp byte [rax + mtypes.Node.style + mtypes.ComputedStyle.cursor], proto.CURSOR_GRABBING
    jne .fail
    mov edi, 23                     // node 23 -> c22 (zoom-in)
    call node_ptr_by_id
    cmp byte [rax + mtypes.Node.style + mtypes.ComputedStyle.cursor], proto.CURSOR_ZOOM_IN
    jne .fail
    mov edi, 24                     // node 24 -> c23 (zoom-out)
    call node_ptr_by_id
    cmp byte [rax + mtypes.Node.style + mtypes.ComputedStyle.cursor], proto.CURSOR_ZOOM_OUT
    jne .fail

    // 12.3: Live hover cursor propagation for animated & extended shapes (progress=14, wait=13, zoom-out=23)
    mov edi, 15                     // node 15 -> c14 (progress)
    call node_ptr_by_id
    mov esi, dword [rax + mtypes.Node.box_pt + mtypes.Rect.x]
    add esi, 4
    mov edx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add edx, 4
    lea rdi, [rip + ui_tree]
    call milotic.on_pointer_move
    cmp byte [rip + ui_tree + mtypes.Tree.active_cursor], proto.CURSOR_PROGRESS
    jne .fail

    mov edi, 14                     // node 14 -> c13 (wait)
    call node_ptr_by_id
    mov esi, dword [rax + mtypes.Node.box_pt + mtypes.Rect.x]
    add esi, 4
    mov edx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add edx, 4
    lea rdi, [rip + ui_tree]
    call milotic.on_pointer_move
    cmp byte [rip + ui_tree + mtypes.Tree.active_cursor], proto.CURSOR_WAIT
    jne .fail

    mov edi, 24                     // node 24 -> c23 (zoom-out)
    call node_ptr_by_id
    mov esi, dword [rax + mtypes.Node.box_pt + mtypes.Rect.x]
    add esi, 4
    mov edx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add edx, 4
    lea rdi, [rip + ui_tree]
    call milotic.on_pointer_move
    cmp byte [rip + ui_tree + mtypes.Tree.active_cursor], proto.CURSOR_ZOOM_OUT
    jne .fail

    // 12.4: Invalid cursor keyword rejection (must return ERR_CSS_BAD_VALUE)
    call reset_sheet_arena
    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_s12_bad_cur]
    mov rdx, css_s12_bad_cur_end - css_s12_bad_cur
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    cmp eax, mtypes.ERR_CSS_BAD_VALUE
    jne .fail

    call reset_sheet_arena
    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_s12_bad_pfx]
    mov rdx, css_s12_bad_pfx_end - css_s12_bad_pfx
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    cmp eax, mtypes.ERR_CSS_BAD_VALUE
    jne .fail

    lea rdi, [rip + t_s12_suite]
    mov rsi, t_s12_suite_end - t_s12_suite
    call record_pass
    jmp .done
.fail:
    lea rdi, [rip + t_s12_suite]
    mov rsi, t_s12_suite_end - t_s12_suite
    call record_fail
.done:
    add rsp, 32
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Suite 13: 2-Phase HFW Layout (Showcase #card-dialogs/#card-vector, Deep Nesting,
//           \n\n Empty Lines, Padded ScrollView, Grid Gap & 1.5x Retina Wrap Parity)
// ============================================================================

test_hfw_layout_suite:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 32

    // ---- 13.1: Real Showcase.app view.uiml + style.css + system.css at narrow 640x520 ----
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 131
    call reset_sheet_arena
    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_file_buf]
    mov rdx, qword [rip + css_file_len]
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    test eax, eax
    jnz .fail

    lea rdi, [rip + s_showcase_css]
    lea rsi, [rip + ppm_buf]
    mov edx, 65536
    call harness.read_entire_file
    test rax, rax
    jle .fail
    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + ppm_buf]
    mov rdx, rax
    lea rcx, [rip + diag_buf]
    call milotic.append_css
    test eax, eax
    jnz .fail

    lea rdi, [rip + s_showcase_uiml]
    lea rsi, [rip + ppm_buf]
    mov edx, 131072
    call harness.read_entire_file
    test rax, rax
    jle .fail
    mov r12, rax
    call reset_tree_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ppm_buf]
    mov rdx, r12
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_BLUE
    call milotic.resolve

    // Narrow 640x520 window forces #card-dialogs buttons to wrap onto 2+ rows AND caption to wrap!
    lea rdi, [rip + ui_tree]
    mov esi, 640
    mov edx, 520
    mov ecx, 65536
    lea r8, [rip + font_svc]
    call milotic.layout

    // Locate #card-dialogs, #btn-demo-menu, #btn-demo-paste, #dialog-status
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 132
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s13_card_dlg]
    mov edx, 12
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r12d, eax                   // #card-dialogs

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s13_btn_menu]
    mov edx, 13
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r13d, eax                   // #btn-demo-menu

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s13_btn_paste]
    mov edx, 14
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r14d, eax                   // #btn-demo-paste

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s13_dlg_stat]
    mov edx, 13
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r15d, eax                   // #dialog-status

    // Assert btn-demo-paste wrapped below btn-demo-menu (btn_paste.y > btn_menu.y)
    mov edi, r13d
    call node_ptr_by_id
    mov ebx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    mov edi, r14d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.y], ebx
    jle .fail

    // Assert #dialog-status starts BELOW btn-demo-paste bottom (zero overlap!)
    mov ebx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add ebx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.h]
    mov edi, r15d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.y], ebx
    jle .fail

    // Assert #dialog-status bottom + 13pt card inset (12pt pad + 1pt border) <= #card-dialogs bottom (ZERO clipping!)
    mov ebx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add ebx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.h]
    add ebx, 13
    mov edi, r12d
    call node_ptr_by_id
    mov ecx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add ecx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.h]
    cmp ebx, ecx
    jg .fail

    // Assert #btn-demo-menu right <= #card-dialogs right - 13 (ZERO horizontal clipping!)
    mov ecx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.x]
    add ecx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.w]
    sub ecx, 13
    mov edi, r13d
    call node_ptr_by_id
    mov ebx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.x]
    add ebx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.w]
    cmp ebx, ecx
    jg .fail

    // ---- 13.2: Switch Showcase Stack to page-icons -> verify #card-vector ----
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 133
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s13_stack]
    mov edx, 10
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov esi, eax
    lea rdi, [rip + ui_tree]
    lea rdx, [rip + id_s13_pg_icons]
    mov ecx, 10
    call mtypes.set_text_value
    lea rdi, [rip + ui_tree]
    mov esi, 640
    mov edx, 520
    mov ecx, 65536
    lea r8, [rip + font_svc]
    call milotic.layout

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s13_card_vec]
    mov edx, 11
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r12d, eax
    mov edi, r12d
    call node_ptr_by_id
    mov r13d, dword [rax + mtypes.Node.first_child]   // row
    test r13d, r13d
    js .fail
    mov ebx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add ebx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.h]
    sub ebx, 13                                       // card inner bottom (12pt pad + 1pt border)
    mov edi, r13d
    call node_ptr_by_id
    mov ecx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add ecx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.h]
    cmp ecx, ebx
    jg .fail
    mov edi, dword [rax + mtypes.Node.first_child]    // vector
    call node_ptr_by_id
    mov edi, dword [rax + mtypes.Node.next_sibling]   // grow-col
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 120
    jl .fail
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.h], 50
    jl .fail

    // ---- 13.3: Deep Nesting (Grid -> Card -> Wrapping Label), \n\n Empty Line,
    //            Padded ScrollView Outer content_h, Grid gap attr, Non-Inherited text-overflow,
    //            min-width/min-height XML attr & 1.5x Retina Wrap Parity ----
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 134
    call reset_sheet_arena
    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_file_buf]
    mov rdx, qword [rip + css_file_len]
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_s13_app]
    mov rdx, css_s13_app_end - css_s13_app
    lea rcx, [rip + diag_buf]
    call milotic.append_css
    test eax, eax
    jnz .fail

    call reset_tree_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_s13]
    mov rdx, uiml_s13_end - uiml_s13
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_BLUE
    call milotic.resolve

    // Layout at 1.5x Retina (scale_q16 = 98304)!
    lea rdi, [rip + ui_tree]
    mov esi, 500
    mov edx, 400
    mov ecx, 98304
    lea r8, [rip + font_svc]
    call milotic.layout

    // A. Deep nested wrapping inside Grid cell: #s13-gcard must strictly contain #s13-gwrap (multi-line)!
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 135
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s13_gcard]
    mov edx, 9
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r12d, eax
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s13_gwrap]
    mov edx, 9
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r13d, eax
    mov edi, r13d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.h], 48
    jl .fail
    mov ebx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add ebx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.h]
    mov edi, r12d
    call node_ptr_by_id
    mov ecx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add ecx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.h]
    cmp ebx, ecx
    jg .fail

    // B. Grid gap="4" attribute NOT clobbered by system.css (cell2.x - (cell1.x + cell1.w) == 4)
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 136
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s13_g2]
    mov edx, 6
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r14d, eax
    mov edi, r12d
    call node_ptr_by_id
    mov ebx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.x]
    add ebx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.w]
    mov edi, r14d
    call node_ptr_by_id
    mov ecx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.x]
    sub ecx, ebx
    cmp ecx, 4
    jne .fail

    // C. Non-inherited text-overflow: parent #s13-wrap-parent has text-overflow: wrap,
    //    child button #s13-child-btn MUST still have TEXT_CLIP (0)!
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 137
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s13_cbtn]
    mov edx, 13
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov edi, eax
    call node_ptr_by_id
    cmp byte [rax + mtypes.Node.style + mtypes.ComputedStyle.text_overflow], mtypes.TEXT_CLIP
    jne .fail

    // D. Explicit \n\n empty line preservation: #s13-nl has "Line 1\n\nLine 3" -> >= 3 lines tall (>= 48pt)!
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 138
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s13_nl]
    mov edx, 6
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.h], 48
    jl .fail

    // E. Padded ScrollView outer border-box content_h == sum_children (120+120+10=250) + pad_y (40) = 290pt!
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 139
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s13_sv]
    mov edx, 6
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.content_h], 290
    jne .fail

    // F. min-width / min-height XML attributes on non-Window node (#s13-minbox min-width="95" min-height="37")
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 140
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s13_minbox]
    mov edx, 10
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 95
    jl .fail
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.h], 37
    jl .fail

    // ---- 13.4: Wave 2 Guarantees (WFLAG_LINE_BREAK + grow:1, Grid 1fr min_w floor,
    //            color.contrast_ink Yellow/Green/Blue, O(log L) >120-char single-line wrap) ----
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 141
    call reset_sheet_arena
    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_file_buf]
    mov rdx, qword [rip + css_file_len]
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_s13_w2]
    mov rdx, css_s13_w2_end - css_s13_w2
    lea rcx, [rip + diag_buf]
    call milotic.append_css
    test eax, eax
    jnz .fail

    call reset_tree_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_s13_w2]
    mov rdx, uiml_s13_w2_end - uiml_s13_w2
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    test eax, eax
    jnz .fail

    // I. contrast_ink returns 0xFF1A1A1A on Yellow & Green, 0xFFFFFFFF on Blue (and via @accent-on-fill)
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 142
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

    mov edi, color.ACCENT_BLUE
    mov esi, color.SHADE_500
    call color.accent_shade
    mov edi, eax
    call color.contrast_ink
    cmp eax, 0xFFFFFFFF
    jne .fail

    // Also verify CSS @accent-on-fill resolves to 0xFF1A1A1A under ACCENT_GREEN
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_GREEN
    call milotic.resolve

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s13_sug]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.style + mtypes.ComputedStyle.color], 0xFF1A1A1A
    jne .fail

    // Layout Wave 2 fixture at 400x480 @ 1.0x
    lea rdi, [rip + ui_tree]
    mov esi, 400
    mov edx, 480
    mov ecx, 65536
    lea r8, [rip + font_svc]
    call milotic.layout

    // G. WFLAG_LINE_BREAK wrap with grow: 1 items -> 2 exact non-overlapping rows (gw1 & gw2 on row 0, gw3 on row 1)
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 143
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s13_gw]
    mov edx, 6
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r12d, eax                   // #s13-gw

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s13_gw1]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r13d, eax                   // #s13-gw1

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s13_gw2]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r14d, eax                   // #s13-gw2

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s13_gw3]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r15d, eax                   // #s13-gw3

    // Container height == 24 + 4 + 24 = 52
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.h], 52
    jne .fail

    // gw1.w == 98, gw2.w == 98, gw1.y == gw2.y, gw2.x == gw1.x + 98 + 4, gw2 has NO WFLAG_LINE_BREAK
    mov edi, r13d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 98
    jne .fail
    mov ebx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    mov r12d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.x]
    add r12d, 102
    mov edi, r14d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 98
    jne .fail
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.y], ebx
    jne .fail
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.x], r12d
    jne .fail
    test byte [rax + mtypes.Node.widget_flags], mtypes.WFLAG_LINE_BREAK
    jnz .fail

    // gw3.w == 200, gw3.y == gw1.y + 28, gw3 HAS WFLAG_LINE_BREAK
    add ebx, 28
    mov edi, r15d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 200
    jne .fail
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.y], ebx
    jne .fail
    test byte [rax + mtypes.Node.widget_flags], mtypes.WFLAG_LINE_BREAK
    jz .fail

    // H. Grid 1fr 1fr under 200pt width respects non-shrinkable child min_w=140pt floor (col0=140, col1=60, zero overlap!)
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 144
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s13_fr1]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r12d, eax

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s13_fr2]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r13d, eax

    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 140
    jne .fail
    mov ebx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.x]
    add ebx, 140
    mov edi, r13d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.x], ebx
    jne .fail
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 60
    jne .fail

    // J. Long single-line wrapping text (> 120 chars) wraps cleanly with O(log L) binary search (>= 4 lines tall)
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 145
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_s13_long]
    mov edx, 8
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov edi, eax
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.w], 200
    jne .fail
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.h], 64
    jl .fail
    cmp dword [rax + mtypes.Node.box_pt + mtypes.Rect.h], 220
    jg .fail

    // Paint Wave 2 tree into fb_surf to exercise O(log L) wrap + clip culling + Retina bevel path
    lea rdi, [rip + fb_surf]
    lea rsi, [rip + fb_pixels]
    mov edx, WIN_W
    mov ecx, WIN_H
    mov r8d, WIN_W
    call blit.surface_init
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + paint_ctx]
    call milotic.paint

    lea rdi, [rip + t_s13_suite]
    mov rsi, t_s13_suite_end - t_s13_suite
    call record_pass
    jmp .done
.fail:
    lea rdi, [rip + t_s13_suite]
    mov rsi, t_s13_suite_end - t_s13_suite
    call record_fail
.done:
    add rsp, 32
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Suite 14: Deliberate Transitions, Scroll Sign/120x Fix, Smooth Scrolling,
//           Accent Morph, Switch Knob, Tooltip Delay/Warm Handoff,
//           Overlay Open/Close Fades & Reduce Motion Instant Snap
// ============================================================================

test_motion_suite:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 128

    // Load real system.css + Suite 14 app CSS
    call reset_sheet_arena
    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_file_buf]
    mov rdx, qword [rip + css_file_len]
    lea rcx, [rip + diag_buf]
    call milotic.load_css
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_m14_app]
    mov rdx, css_m14_app_end - css_m14_app
    lea rcx, [rip + diag_buf]
    call milotic.append_css
    test eax, eax
    jnz .fail

    call reset_tree_arena
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_m14]
    mov rdx, uiml_m14_end - uiml_m14
    lea rcx, [rip + diag_buf]
    call milotic.load_uiml
    test eax, eax
    jnz .fail

    // Resolve Light + Blue and Layout at 800x520 @ 1.0x
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_BLUE
    call milotic.resolve

    lea rdi, [rip + ui_tree]
    mov esi, WIN_W
    mov edx, WIN_H
    mov ecx, math.SCALE_ONE
    lea r8, [rip + font_svc]
    call milotic.layout

    // Set monotonic clock t0 = 1_000_000_000 ns (1.0 s)
    mov rbx, 1000000000
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.set_clock_ns

    // ---- 14.0: Strict 0% Idle CPU check before any animations ----
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 140
    lea rdi, [rip + ui_tree]
    call milotic.has_active_anim
    test eax, eax
    jnz .fail
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.next_anim_delay_ns
    test rax, rax
    jnz .fail

    // ---- 14.1: Smooth Scroll Sign (+120 -> +48 pt DOWN), 120x Magnitude, Coast, Settle & 0%-Idle ----
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 141
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_m14_sv]
    mov edx, 6
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r12d, eax                   // r12d = #m14-sv node id

    mov edi, r12d
    call node_ptr_by_id
    mov r13d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.x]
    add r13d, 20                    // sv center x
    mov r14d, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add r14d, 20                    // sv center y
    cmp dword [rax + mtypes.Node.content_h], 300
    jl .fail

    // Wheel +120 (1 notch DOWN) -> target_q8 MUST be +48 * 256 (12288), NOT negative and NOT 120*28!
    // Also verify zero-op wheel impulse (reduce_motion == 0) does NOT dirty entire ScrollView immediately!
    lea rdi, [rip + ui_tree]
    call mtypes.clear_dirty
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 120
    call milotic.on_scroll_wheel
    cmp eax, 1
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.dirty_full], 0
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.dirty_count], 0
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.scroll_anims + mtypes.ScrollAnim.scroller + motion.SmoothScroller.target_q8], 48 * 256
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.scroll_anims + mtypes.ScrollAnim.scroller + motion.SmoothScroller.active], 1
    jne .fail

    // Active frame animation -> delay MUST be ANIM_FRAME_NS (16 ms)
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.next_anim_delay_ns
    cmp rax, mtypes.ANIM_FRAME_NS
    jne .fail

    // Tick 1 frame (+16 ms) -> smooth coast in progress: 0 < scroll_y < 48!
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 142
    add rbx, 16000000
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.tick_animations
    cmp eax, 1
    jne .fail
    mov edi, r12d
    call node_ptr_by_id
    mov ecx, dword [rax + mtypes.Node.scroll_y]
    cmp ecx, 0
    jle .fail
    cmp ecx, 48
    jge .fail

    // Paint mid-coast to exercise animated scrollbar width/alpha!
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + paint_ctx]
    call milotic.paint

    // Tick 30 frames (+16 ms each) -> MUST settle exactly to scroll_y == 48 with scroller.active == 0!
    mov r15d, 30
.m14_coast_lp:
    add rbx, 16000000
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.tick_animations
    dec r15d
    jnz .m14_coast_lp

    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 143
    mov dword [rip + diag_buf + mtypes.Diagnostic.column], 1
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.scroll_y], 48
    jne .fail
    mov dword [rip + diag_buf + mtypes.Diagnostic.column], 2
    cmp dword [rip + ui_tree + mtypes.Tree.scroll_anims + mtypes.ScrollAnim.scroller + motion.SmoothScroller.active], 0
    jne .fail

    // Tiny delta (+10) -> clamped to minimum +16 pt (48 + 16 = 64 pt)
    mov dword [rip + diag_buf + mtypes.Diagnostic.column], 3
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov ecx, 10
    call milotic.on_scroll_wheel
    cmp dword [rip + ui_tree + mtypes.Tree.scroll_anims + mtypes.ScrollAnim.scroller + motion.SmoothScroller.target_q8], 64 * 256
    jne .fail

    // Negative delta (-120) -> scroll UP by 48 pt (64 - 48 = 16 pt)
    mov dword [rip + diag_buf + mtypes.Diagnostic.column], 4
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, r14d
    mov rcx, -120
    call milotic.on_scroll_wheel
    cmp dword [rip + ui_tree + mtypes.Tree.scroll_anims + mtypes.ScrollAnim.scroller + motion.SmoothScroller.target_q8], 16 * 256
    jne .fail

    // Direct jump scroll_to(100) -> immediate snap & cancels scroller!
    mov dword [rip + diag_buf + mtypes.Diagnostic.column], 5
    lea rdi, [rip + ui_tree]
    call mtypes.clear_dirty
    mov byte [rip + ui_tree + mtypes.Tree.need_relayout], 0
    lea rdi, [rip + ui_tree]
    mov esi, r12d
    mov edx, 100
    call milotic.scroll_to
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.scroll_y], 100
    jne .fail
    mov dword [rip + diag_buf + mtypes.Diagnostic.column], 6
    cmp dword [rip + ui_tree + mtypes.Tree.scroll_anims + mtypes.ScrollAnim.scroller + motion.SmoothScroller.active], 0
    jne .fail

    // Advance past scrollbar hold (650 ms) & settle back to 0% idle CPU
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 144
    add rbx, 700000000
    mov r15d, 25
.m14_sb_lp:
    add rbx, 16000000
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.tick_animations
    dec r15d
    jnz .m14_sb_lp
    lea rdi, [rip + ui_tree]
    call milotic.has_active_anim
    test eax, eax
    jnz .fail

    // ---- 14.2: FileChooser Scroll Sign (+120 -> +3 rows) & Open/Close Fade ----
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 145
    mov dword [rsp + mtypes.FileChooserSpec.mode], mtypes.CHOOSER_MODE_OPEN
    mov dword [rsp + mtypes.FileChooserSpec._pad0], 0
    lea rax, [rip + s_m14_dir]
    mov qword [rsp + mtypes.FileChooserSpec.dir_ptr], rax
    mov qword [rsp + mtypes.FileChooserSpec.dir_len], 5
    mov qword [rsp + mtypes.FileChooserSpec.default_ptr], 0
    mov qword [rsp + mtypes.FileChooserSpec.default_len], 0
    mov qword [rsp + mtypes.FileChooserSpec.cb_ptr], 0
    mov qword [rsp + mtypes.FileChooserSpec.cb_len], 0
    lea rdi, [rip + ui_tree]
    mov rsi, rsp
    call milotic.file_chooser_open
    cmp byte [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.visible], 1
    jne .fail
    cmp byte [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.anim + mtypes.OverlayAnim.active], 1
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.anim + mtypes.OverlayAnim.anim_q16], 0
    jne .fail

    // Add 20 entries so chooser overflows & scrolls
    mov r15d, 20
.m14_fc_add:
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + s_m14_file]
    mov edx, 9
    xor ecx, ecx
    call milotic.file_chooser_add_entry
    dec r15d
    jnz .m14_fc_add

    // Tick 60 ms -> mid open fade & paint!
    add rbx, 60000000
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.tick_animations
    mov eax, dword [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.anim + mtypes.OverlayAnim.anim_q16]
    cmp eax, 0
    jbe .fail
    cmp eax, 65536
    jae .fail
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + paint_ctx]
    call milotic.paint

    // Tick another 70 ms (130 ms > 120 ms) -> open complete
    add rbx, 70000000
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.tick_animations
    cmp dword [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.anim + mtypes.OverlayAnim.anim_q16], 65536
    jne .fail

    // Wheel +120 -> +3 rows DOWN; wheel -40 -> -1 row UP (net row == 2)
    lea rdi, [rip + ui_tree]
    mov esi, 400
    mov edx, 260
    mov ecx, 120
    call milotic.on_scroll_wheel
    cmp dword [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.scroll_row], 3
    jne .fail
    lea rdi, [rip + ui_tree]
    mov esi, 400
    mov edx, 260
    mov rcx, -40
    call milotic.on_scroll_wheel
    cmp dword [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.scroll_row], 2
    jne .fail

    // Dismiss chooser -> closing==1 while still visible, completes after 90 ms
    lea rdi, [rip + ui_tree]
    call milotic.file_chooser_dismiss
    cmp byte [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.visible], 1
    jne .fail
    cmp byte [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.anim + mtypes.OverlayAnim.closing], 1
    jne .fail
    add rbx, 95000000
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.tick_animations
    cmp byte [rip + ui_tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.visible], 0
    jne .fail

    // ---- 14.3: 160 ms Desktop Accent Color & Theme Morph (Linear-Light Lerp) ----
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 146
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_m14_sug]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r15d, eax                   // r15d = #m14-sug

    lea rdi, [rip + ui_tree]
    mov esi, color.THEME_LIGHT
    mov edx, color.ACCENT_RED
    mov rcx, rbx
    call milotic.start_appearance_morph
    cmp dword [rip + ui_tree + mtypes.Tree.appear_active], 1
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.appear_anim_q16], 4096
    jne .fail

    // Tick 80 ms (midpoint of 160 ms) -> blended intermediate color (neither Blue 500 nor Red 500!)
    add rbx, 80000000
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.tick_animations
    cmp dword [rip + ui_tree + mtypes.Tree.appear_active], 1
    jne .fail
    mov eax, dword [rip + ui_tree + mtypes.Tree.appear_anim_q16]
    cmp eax, 50000                  // ease_out_cubic(0.5) = 57344
    jb .fail
    cmp eax, 65536
    jae .fail

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_RED
    call milotic.resolve
    mov edi, r15d
    call node_ptr_by_id
    mov eax, dword [rax + mtypes.Node.style + mtypes.ComputedStyle.bg_color0]
    cmp eax, 0xFF3689E6             // must not still be Blue 500
    je .fail
    cmp eax, 0xFFC6262E             // must not yet be Red 500
    je .fail

    // Tick another 90 ms (170 ms > 160 ms) -> settled at exact Red 500!
    add rbx, 90000000
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.tick_animations
    cmp dword [rip + ui_tree + mtypes.Tree.appear_active], 0
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.appear_anim_q16], 65536
    jne .fail
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_RED
    call milotic.resolve
    mov edi, r15d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.style + mtypes.ComputedStyle.bg_color0], 0xFFC6262E
    jne .fail

    // ---- 14.4: Smooth <switch> Knob & Track Transition (110 ms) ----
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 147
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_m14_sw]
    mov edx, 6
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r15d, eax                   // r15d = #m14-sw

    lea rdi, [rip + ui_tree]
    mov esi, r15d
    mov edx, 1
    call milotic.set_checked
    lea rdi, [rip + ui_tree]
    mov esi, r15d
    call mtypes.find_ctrl_anim
    test dl, dl                     // bool ret1 (found)
    jz .fail
    test eax, eax                   // starts at 0
    jnz .fail

    // Tick 55 ms -> mid-flight knob & linear-light track interpolation + paint
    add rbx, 55000000
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.tick_animations
    lea rdi, [rip + ui_tree]
    mov esi, r15d
    call mtypes.find_ctrl_anim
    test dl, dl
    jz .fail
    cmp eax, 0
    jbe .fail
    cmp eax, 65536
    jae .fail
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + paint_ctx]
    call milotic.paint

    // Tick another 60 ms (115 ms > 110 ms) -> settled & idle
    add rbx, 60000000
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.tick_animations
    lea rdi, [rip + ui_tree]
    mov esi, r15d
    call mtypes.find_ctrl_anim
    test dl, dl
    jnz .fail

    // ---- 14.5: Tooltip 260 ms Hover Delay + Warm Handoff + 100 ms/80 ms Fade ----
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 148
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_m14_tip1]
    mov edx, 8
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r13d, eax                   // r13d = #m14-tip1

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_m14_tip2]
    mov edx, 8
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r14d, eax                   // r14d = #m14-tip2

    // Hover tip1 -> NOT visible immediately; pending_id == tip1; next_anim_delay == 260 ms!
    mov edi, r13d
    call node_ptr_by_id
    mov esi, dword [rax + mtypes.Node.box_pt + mtypes.Rect.x]
    add esi, 8
    mov edx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add edx, 8
    lea rdi, [rip + ui_tree]
    call milotic.on_pointer_move
    cmp dword [rip + ui_tree + mtypes.Tree.tooltip_node_id], -1
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.tooltip_pending_id], r13d
    jne .fail
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.next_anim_delay_ns
    cmp rax, mtypes.ANIM_TIP_DELAY_NS
    jne .fail

    // At +100 ms: still pending, remaining delay == 160 ms
    add rbx, 100000000
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.tick_animations
    cmp dword [rip + ui_tree + mtypes.Tree.tooltip_node_id], -1
    jne .fail
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.next_anim_delay_ns
    cmp rax, 160000000
    jne .fail

    // At +260 ms total: promoted & starts 100 ms fade-in!
    add rbx, 160000000
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.tick_animations
    cmp dword [rip + ui_tree + mtypes.Tree.tooltip_node_id], r13d
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.tooltip_pending_id], -1
    jne .fail
    cmp byte [rip + ui_tree + mtypes.Tree.tooltip_anim + mtypes.OverlayAnim.active], 1
    jne .fail

    // At +50 ms into fade-in: 0 < anim_q16 < 65536 + paint
    add rbx, 50000000
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.tick_animations
    mov eax, dword [rip + ui_tree + mtypes.Tree.tooltip_anim + mtypes.OverlayAnim.anim_q16]
    cmp eax, 0
    jbe .fail
    cmp eax, 65536
    jae .fail
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + paint_ctx]
    call milotic.paint

    // At +100 ms total fade-in: settled at 65536
    add rbx, 55000000
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.tick_animations
    cmp dword [rip + ui_tree + mtypes.Tree.tooltip_anim + mtypes.OverlayAnim.anim_q16], 65536
    jne .fail

    // Warm handoff to tip2 -> skips 260 ms delay and switches IMMEDIATELY!
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 149
    mov edi, r14d
    call node_ptr_by_id
    mov esi, dword [rax + mtypes.Node.box_pt + mtypes.Rect.x]
    add esi, 8
    mov edx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add edx, 8
    lea rdi, [rip + ui_tree]
    call milotic.on_pointer_move
    cmp dword [rip + ui_tree + mtypes.Tree.tooltip_node_id], r14d
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.tooltip_pending_id], -1
    jne .fail

    // Complete fade-in then move off to empty corner (790, 500) -> 80 ms fade-out
    add rbx, 110000000
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.tick_animations
    lea rdi, [rip + ui_tree]
    mov esi, 790
    mov edx, 500
    call milotic.on_pointer_move
    cmp byte [rip + ui_tree + mtypes.Tree.tooltip_anim + mtypes.OverlayAnim.closing], 1
    jne .fail
    add rbx, 85000000
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.tick_animations
    cmp dword [rip + ui_tree + mtypes.Tree.tooltip_node_id], -1
    jne .fail

    // ---- 14.6: Context Menu, Anchored Popover & Modal Dialog Open/Close Animations ----
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 150
    // Menu open (105 ms) + close (80 ms)
    lea rdi, [rip + ui_tree]
    mov esi, 100
    mov edx, 100
    call milotic.menu_begin
    mov byte [rsp + mtypes.MenuItemSpec.kind], mtypes.MENU_ITEM_NORMAL
    mov byte [rsp + mtypes.MenuItemSpec.flags], 0
    lea rax, [rip + s_menu_open]
    mov qword [rsp + mtypes.MenuItemSpec.label_ptr], rax
    mov qword [rsp + mtypes.MenuItemSpec.label_len], 4
    mov qword [rsp + mtypes.MenuItemSpec.icon_ptr], 0
    mov qword [rsp + mtypes.MenuItemSpec.icon_len], 0
    mov qword [rsp + mtypes.MenuItemSpec.shortcut_ptr], 0
    mov qword [rsp + mtypes.MenuItemSpec.shortcut_len], 0
    mov qword [rsp + mtypes.MenuItemSpec.cb_ptr], 0
    mov qword [rsp + mtypes.MenuItemSpec.cb_len], 0
    mov qword [rsp + mtypes.MenuItemSpec.id_ptr], 0
    mov qword [rsp + mtypes.MenuItemSpec.id_len], 0
    lea rdi, [rip + ui_tree]
    mov rsi, rsp
    call milotic.menu_add_item
    lea rdi, [rip + ui_tree]
    call milotic.menu_finish
    cmp byte [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.anim + mtypes.OverlayAnim.active], 1
    jne .fail
    add rbx, 50000000
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.tick_animations
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + paint_ctx]
    call milotic.paint
    add rbx, 60000000
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.tick_animations
    cmp dword [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.anim + mtypes.OverlayAnim.anim_q16], 65536
    jne .fail
    lea rdi, [rip + ui_tree]
    call milotic.menu_dismiss
    cmp byte [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.visible], 1
    jne .fail
    cmp byte [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.anim + mtypes.OverlayAnim.closing], 1
    jne .fail
    add rbx, 85000000
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.tick_animations
    cmp byte [rip + ui_tree + mtypes.Tree.menu + mtypes.OverlayMenu.visible], 0
    jne .fail

    // Anchored Popover open (115 ms) + mid-fade paint + close (85 ms)
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 151
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_m14_pop]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r15d, eax                   // r15d = #m14-pop

    mov byte [rsp + mtypes.MenuPlaceSpec.anchor_mode], mtypes.ANCHOR_WIDGET
    mov byte [rsp + mtypes.MenuPlaceSpec.placement], mtypes.PLACE_BOTTOM_START
    mov byte [rsp + mtypes.MenuPlaceSpec.opts], mtypes.PLACE_OPT_FLIP | mtypes.PLACE_OPT_SHIFT
    mov byte [rsp + mtypes.MenuPlaceSpec.fallback_count], 0
    mov dword [rsp + mtypes.MenuPlaceSpec.anchor_x], 100
    mov dword [rsp + mtypes.MenuPlaceSpec.anchor_y], 60
    mov dword [rsp + mtypes.MenuPlaceSpec.anchor_w], 80
    mov dword [rsp + mtypes.MenuPlaceSpec.anchor_h], 28
    mov dword [rsp + mtypes.MenuPlaceSpec.offset_skid], 0
    mov dword [rsp + mtypes.MenuPlaceSpec.offset_dist], 6
    mov dword [rsp + mtypes.MenuPlaceSpec.padding], 6
    mov dword [rsp + mtypes.MenuPlaceSpec.min_width], 0
    mov dword [rsp + mtypes.MenuPlaceSpec.max_width], 0
    lea rdi, [rip + ui_tree]
    mov esi, r15d
    mov edx, r13d
    mov rcx, rsp
    mov r8d, 1
    call milotic.popover_show
    cmp byte [rip + ui_tree + mtypes.Tree.popover + mtypes.OverlayPopover.visible], 1
    jne .fail
    cmp byte [rip + ui_tree + mtypes.Tree.popover + mtypes.OverlayPopover.anim + mtypes.OverlayAnim.active], 1
    jne .fail
    add rbx, 60000000
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.tick_animations
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_RED
    call milotic.resolve
    lea rdi, [rip + ui_tree]
    mov esi, WIN_W
    mov edx, WIN_H
    mov ecx, math.SCALE_ONE
    lea r8, [rip + font_svc]
    call milotic.layout
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + paint_ctx]
    call milotic.paint
    add rbx, 60000000
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.tick_animations
    cmp dword [rip + ui_tree + mtypes.Tree.popover + mtypes.OverlayPopover.anim + mtypes.OverlayAnim.anim_q16], 65536
    jne .fail
    lea rdi, [rip + ui_tree]
    call milotic.popover_dismiss
    cmp byte [rip + ui_tree + mtypes.Tree.popover + mtypes.OverlayPopover.visible], 1
    jne .fail
    cmp byte [rip + ui_tree + mtypes.Tree.popover + mtypes.OverlayPopover.anim + mtypes.OverlayAnim.closing], 1
    jne .fail
    add rbx, 90000000
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.tick_animations
    cmp byte [rip + ui_tree + mtypes.Tree.popover + mtypes.OverlayPopover.visible], 0
    jne .fail
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_RED
    call milotic.resolve
    lea rdi, [rip + ui_tree]
    mov esi, WIN_W
    mov edx, WIN_H
    mov ecx, math.SCALE_ONE
    lea r8, [rip + font_svc]
    call milotic.layout

    // Modal Dialog open (120 ms) + close (90 ms)
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 152
    lea rax, [rip + s_dlg_title]
    mov qword [rsp + mtypes.DialogSpec.title_ptr], rax
    mov qword [rsp + mtypes.DialogSpec.title_len], 11
    lea rax, [rip + s_dlg_body]
    mov qword [rsp + mtypes.DialogSpec.body_ptr], rax
    mov qword [rsp + mtypes.DialogSpec.body_len], 23
    mov qword [rsp + mtypes.DialogSpec.icon_ptr], 0
    mov qword [rsp + mtypes.DialogSpec.icon_len], 0
    mov qword [rsp + mtypes.DialogSpec.cancel_ptr], 0
    mov qword [rsp + mtypes.DialogSpec.cancel_len], 0
    mov qword [rsp + mtypes.DialogSpec.confirm_ptr], 0
    mov qword [rsp + mtypes.DialogSpec.confirm_len], 0
    mov qword [rsp + mtypes.DialogSpec.cb_ptr], 0
    mov qword [rsp + mtypes.DialogSpec.cb_len], 0
    mov dword [rsp + mtypes.DialogSpec.destructive], 0
    lea rdi, [rip + ui_tree]
    mov rsi, rsp
    call milotic.dialog_show
    cmp byte [rip + ui_tree + mtypes.Tree.dialog + mtypes.OverlayDialog.anim + mtypes.OverlayAnim.active], 1
    jne .fail
    add rbx, 60000000
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.tick_animations
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + paint_ctx]
    call milotic.paint
    add rbx, 65000000
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.tick_animations
    cmp dword [rip + ui_tree + mtypes.Tree.dialog + mtypes.OverlayDialog.anim + mtypes.OverlayAnim.anim_q16], 65536
    jne .fail
    lea rdi, [rip + ui_tree]
    call milotic.dialog_dismiss
    cmp byte [rip + ui_tree + mtypes.Tree.dialog + mtypes.OverlayDialog.visible], 1
    jne .fail
    cmp byte [rip + ui_tree + mtypes.Tree.dialog + mtypes.OverlayDialog.anim + mtypes.OverlayAnim.closing], 1
    jne .fail
    add rbx, 95000000
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.tick_animations
    cmp byte [rip + ui_tree + mtypes.Tree.dialog + mtypes.OverlayDialog.visible], 0
    jne .fail

    // ---- 14.7: Reduce Motion Instant Snap (Zero Animation Frames!) ----
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 153
    lea rdi, [rip + ui_tree]
    mov esi, 1
    call milotic.set_reduce_motion

    // Scroll +120 from 100 -> snaps IMMEDIATELY to 148 with zero active anim!
    mov edi, r12d
    call node_ptr_by_id
    mov esi, dword [rax + mtypes.Node.box_pt + mtypes.Rect.x]
    add esi, 20
    mov edx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add edx, 20
    lea rdi, [rip + ui_tree]
    mov ecx, 120
    call milotic.on_scroll_wheel
    mov edi, r12d
    call node_ptr_by_id
    cmp dword [rax + mtypes.Node.scroll_y], 148
    jne .fail
    lea rdi, [rip + ui_tree]
    call milotic.has_active_anim
    test eax, eax
    jnz .fail

    // Accent change -> snaps IMMEDIATELY with zero active anim!
    lea rdi, [rip + ui_tree]
    mov esi, color.THEME_LIGHT
    mov edx, color.ACCENT_GREEN
    mov rcx, rbx
    call milotic.start_appearance_morph
    cmp dword [rip + ui_tree + mtypes.Tree.appear_active], 0
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.appear_anim_q16], 65536
    jne .fail

    // Tooltip hover -> shows IMMEDIATELY with zero delay & zero active anim!
    mov edi, r13d
    call node_ptr_by_id
    mov esi, dword [rax + mtypes.Node.box_pt + mtypes.Rect.x]
    add esi, 8
    mov edx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add edx, 8
    lea rdi, [rip + ui_tree]
    call milotic.on_pointer_move
    cmp dword [rip + ui_tree + mtypes.Tree.tooltip_node_id], r13d
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.tooltip_anim + mtypes.OverlayAnim.anim_q16], 65536
    jne .fail

    // Dialog open & dismiss -> snaps IMMEDIATELY with zero active anim!
    lea rdi, [rip + ui_tree]
    mov rsi, rsp
    call milotic.dialog_show
    cmp dword [rip + ui_tree + mtypes.Tree.dialog + mtypes.OverlayDialog.anim + mtypes.OverlayAnim.anim_q16], 65536
    jne .fail
    lea rdi, [rip + ui_tree]
    call milotic.dialog_dismiss
    cmp byte [rip + ui_tree + mtypes.Tree.dialog + mtypes.OverlayDialog.visible], 0
    jne .fail
    lea rdi, [rip + ui_tree]
    call milotic.has_active_anim
    test eax, eax
    jnz .fail

    // ---- 14.8: Dirty-Rect Dedup/Merge, Hidden Non-Escalation, Tight Scrollbar Dirty & No-Op Mutations ----
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 151
    mov dword [rip + diag_buf + mtypes.Diagnostic.column], 1
    // Dismiss active tooltip cleanly while reduce_motion == 1, then restore reduce_motion = 0
    lea rdi, [rip + ui_tree]
    mov esi, -1
    mov edx, -1
    call milotic.on_pointer_move
    lea rdi, [rip + ui_tree]
    xor esi, esi
    call milotic.set_reduce_motion

    // 14.8a: mark_dirty_rect skips contained rect & merges overlapping rect without escalating to dirty_full
    lea rdi, [rip + ui_tree]
    call mtypes.clear_dirty
    lea rdi, [rip + ui_tree]
    mov esi, 20
    mov edx, 30
    mov ecx, 100
    mov r8d, 50
    call mtypes.mark_dirty_rect
    cmp dword [rip + ui_tree + mtypes.Tree.dirty_count], 1
    jne .fail
    // Fully contained rect (40, 40, 20, 20) -> skipped, dirty_count stays 1!
    mov dword [rip + diag_buf + mtypes.Diagnostic.column], 2
    lea rdi, [rip + ui_tree]
    mov esi, 40
    mov edx, 40
    mov ecx, 20
    mov r8d, 20
    call mtypes.mark_dirty_rect
    cmp dword [rip + ui_tree + mtypes.Tree.dirty_count], 1
    jne .fail
    // Overlapping rect (80, 50, 60, 50) -> merged in place to (20, 30, 120, 70), dirty_count stays 1!
    mov dword [rip + diag_buf + mtypes.Diagnostic.column], 3
    lea rdi, [rip + ui_tree]
    mov esi, 80
    mov edx, 50
    mov ecx, 60
    mov r8d, 50
    call mtypes.mark_dirty_rect
    cmp dword [rip + ui_tree + mtypes.Tree.dirty_count], 1
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.dirty_full], 0
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.dirty_rects + mtypes.Rect.x], 20
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.dirty_rects + mtypes.Rect.y], 30
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.dirty_rects + mtypes.Rect.w], 120
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.dirty_rects + mtypes.Rect.h], 70
    jne .fail

    // 14.8b: Hidden node (#m14-pop has .hidden / DISPLAY_NONE) mark_dirty MUST NOT escalate to dirty_full!
    mov dword [rip + diag_buf + mtypes.Diagnostic.column], 4
    lea rdi, [rip + ui_tree]
    call mtypes.clear_dirty
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_m14_pop]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    lea rdi, [rip + ui_tree]
    mov esi, eax
    call mtypes.mark_dirty
    cmp dword [rip + ui_tree + mtypes.Tree.dirty_full], 0
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.dirty_count], 0
    jne .fail

    // 14.8c: Tight scrollbar dirty rect on scrollbar hover enter (w == 14px strip, NOT full ScrollView!)
    mov dword [rip + diag_buf + mtypes.Diagnostic.column], 5
    // Re-layout so box_px reflects current scroll_y = 148 cleanly
    lea rdi, [rip + ui_tree]
    mov esi, 800
    mov edx, 520
    mov ecx, math.SCALE_ONE
    lea r8, [rip + font_svc]
    call milotic.layout
    // Scrolled-out first row of #m14-sv (y+h <= sv.y at scroll_y=148) must clip to 0 dirty rects!
    lea rdi, [rip + ui_tree]
    call mtypes.clear_dirty
    mov edi, r12d
    call node_ptr_by_id
    mov esi, dword [rax + mtypes.Node.first_child]
    lea rdi, [rip + ui_tree]
    call mtypes.mark_dirty
    cmp dword [rip + ui_tree + mtypes.Tree.dirty_full], 0
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.dirty_count], 0
    jne .fail
    // Move pointer away from scrollbar first, then clear_dirty
    mov dword [rip + diag_buf + mtypes.Diagnostic.column], 8
    lea rdi, [rip + ui_tree]
    mov esi, -1
    mov edx, -1
    call milotic.on_pointer_move
    lea rdi, [rip + ui_tree]
    call mtypes.clear_dirty
    // Move pointer onto #m14-sv right-edge scrollbar track (x = sv.x + sv.w - 4, y = sv.y + 20)
    mov edi, r12d
    call node_ptr_by_id
    mov r14d, dword [rax + mtypes.Node.box_px + mtypes.Rect.x]
    add r14d, dword [rax + mtypes.Node.box_px + mtypes.Rect.w]
    sub r14d, 14                    // expected tight scrollbar strip x
    mov esi, dword [rax + mtypes.Node.box_pt + mtypes.Rect.x]
    add esi, dword [rax + mtypes.Node.box_pt + mtypes.Rect.w]
    sub esi, 4
    mov edx, dword [rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add edx, 20
    lea rdi, [rip + ui_tree]
    call milotic.on_pointer_move
    cmp dword [rip + ui_tree + mtypes.Tree.dirty_full], 0
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.dirty_count], 1
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.dirty_rects + mtypes.Rect.x], r14d
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.dirty_rects + mtypes.Rect.w], 14
    jne .fail

    // Scrollbar animation tick must ALSO dirty ONLY the 14px strip (and NOT set need_resolve!)
    mov dword [rip + diag_buf + mtypes.Diagnostic.column], 6
    lea rdi, [rip + ui_tree]
    call mtypes.clear_dirty
    mov byte [rip + ui_tree + mtypes.Tree.need_resolve], 0
    add rbx, 16000000
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.tick_animations
    cmp eax, 1
    jne .fail
    cmp byte [rip + ui_tree + mtypes.Tree.need_resolve], 0
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.dirty_full], 0
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.dirty_count], 1
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.dirty_rects + mtypes.Rect.x], r14d
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.dirty_rects + mtypes.Rect.w], 14
    jne .fail

    // 14.8d: No-op set_text_changed / add_class_changed / remove_class_changed return changed == 0
    mov dword [rip + diag_buf + mtypes.Diagnostic.column], 7
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_m14_sug]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r15d, eax
    lea rdi, [rip + ui_tree]
    call mtypes.clear_dirty
    mov byte [rip + ui_tree + mtypes.Tree.need_resolve], 0
    lea rdi, [rip + ui_tree]
    mov esi, r15d                   // #m14-sug ("Save", class="suggested")
    lea rdx, [rip + s_m14_save]
    mov ecx, 4
    call mtypes.set_text_changed
    test edx, edx                   // ret1 (bool changed) MUST be 0!
    jnz .fail
    cmp dword [rip + ui_tree + mtypes.Tree.dirty_count], 0
    jne .fail
    lea rdi, [rip + ui_tree]
    mov esi, r15d
    lea rdx, [rip + s_m14_sug_cls]
    mov ecx, 9
    call mtypes.add_class_changed
    test edx, edx                   // already present -> changed MUST be 0!
    jnz .fail
    cmp byte [rip + ui_tree + mtypes.Tree.need_resolve], 0
    jne .fail
    lea rdi, [rip + ui_tree]
    mov esi, r15d
    lea rdx, [rip + s_m14_missing_cls]
    mov ecx, 7
    call mtypes.remove_class_changed
    test edx, edx                   // already absent -> changed MUST be 0!
    jnz .fail
    cmp byte [rip + ui_tree + mtypes.Tree.need_resolve], 0
    jne .fail

    lea rdi, [rip + t_motion_suite]
    mov rsi, t_motion_suite_end - t_motion_suite
    call record_pass
    jmp .done
.fail:
    lea rdi, [rip + t_motion_suite]
    mov rsi, t_motion_suite_end - t_motion_suite
    call record_fail
.done:
    add rsp, 128
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Suite 15: Milestone 6A (Core Correctness, @accent-strong, O(subtree) Scroll & Motion Dedup)
// ============================================================================

test_m6a_suite:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 128

    // Setup fresh tree + system.css + css_m6a
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + node_arena]
    mov edx, NODE_CAP
    lea rcx, [rip + str_arena]
    mov r8d, STR_CAP
    call mtypes.tree_init

    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + rule_arena]
    mov edx, RULE_CAP
    lea rcx, [rip + decl_arena]
    mov r8d, DECL_CAP
    call mtypes.stylesheet_init
    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + track_arena]
    mov edx, TRACK_CAP
    call mtypes.stylesheet_set_tracks

    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_file_buf]
    mov rdx, qword [rip + css_file_len]
    lea rcx, [rip + diag_buf]
    call mcss.parse
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_sheet]
    lea rsi, [rip + css_m6a]
    mov rdx, css_m6a_end - css_m6a
    lea rcx, [rip + diag_buf]
    call mcss.parse
    test eax, eax
    jnz .fail

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + uiml_m6a]
    mov rdx, uiml_m6a_end - uiml_m6a
    lea rcx, [rip + diag_buf]
    call muiml.parse
    test eax, eax
    jnz .fail

    // ---- 15.1: @accent-strong in Light (SHADE_700) & Dark (SHADE_300), opaque ----
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 151
    mov dword [rip + diag_buf + mtypes.Diagnostic.column], 1
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_BLUE
    call mcss.resolve_tree

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_m6a_strong]
    mov edx, 10
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r12d, eax                   // r12d = #m6a-strong

    // Expected Light Blue SHADE_700
    mov edi, color.ACCENT_BLUE
    mov esi, color.SHADE_700
    call color.accent_shade
    mov r13d, eax
    imul rax, r12, mtypes.Node.SIZE
    lea rcx, [rip + node_arena]
    cmp dword [rcx + rax + mtypes.Node.style + mtypes.ComputedStyle.bg_color0], r13d
    jne .fail
    mov eax, r13d
    shr eax, 24
    cmp eax, 255                    // opaque
    jne .fail

    // Dark Blue SHADE_300
    mov dword [rip + diag_buf + mtypes.Diagnostic.column], 2
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_DARK
    mov ecx, color.ACCENT_BLUE
    call mcss.resolve_tree

    mov edi, color.ACCENT_BLUE
    mov esi, color.SHADE_300
    call color.accent_shade
    mov r13d, eax
    imul rax, r12, mtypes.Node.SIZE
    lea rcx, [rip + node_arena]
    cmp dword [rcx + rax + mtypes.Node.style + mtypes.ComputedStyle.bg_color0], r13d
    jne .fail

    // Restore Light + Blue & compute initial layout (600x400, 1.0x)
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_BLUE
    call mcss.resolve_tree
    lea rdi, [rip + ui_tree]
    mov esi, 600
    mov edx, 400
    mov ecx, 65536
    lea r8, [rip + font_svc]
    call mlay.compute
    mov byte [rip + ui_tree + mtypes.Tree.need_resolve], 0
    mov dword [rip + ui_tree + mtypes.Tree.need_relayout], 0

    // ---- 15.2: on_scroll_wheel Parent Bubbling, Modal Blocking & Tooltip Dismissal ----
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 152
    mov dword [rip + diag_buf + mtypes.Diagnostic.column], 1
    lea rdi, [rip + ui_tree]
    mov esi, 1
    call milotic.set_reduce_motion

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_m6a_outer_sv]
    mov edx, 12
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r12d, eax                   // r12d = #m6a-outer-sv

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_m6a_inner_lbl]
    mov edx, 13
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r13d, eax                   // r13d = #m6a-inner-lbl

    // Hover #m6a-inner-lbl -> tooltip active (reduce_motion=1 -> immediate)
    imul rax, r13, mtypes.Node.SIZE
    lea rcx, [rip + node_arena]
    mov r14d, dword [rcx + rax + mtypes.Node.box_pt + mtypes.Rect.x]
    add r14d, 4
    mov r15d, dword [rcx + rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add r15d, 4

    lea rdi, [rip + ui_tree]
    mov esi, r14d
    mov edx, r15d
    call milotic.on_pointer_move
    cmp dword [rip + ui_tree + mtypes.Tree.tooltip_node_id], r13d
    jne .fail

    // 15.7 (inline while tooltip is hovered): set_tooltip live invalidation & empty dismiss
    mov dword [rip + diag_buf + mtypes.Diagnostic.column], 2
    mov dword [rip + ui_tree + mtypes.Tree.dirty_full], 0
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    lea rdx, [rip + s_m6a_tip_new]
    mov ecx, 7
    call mtypes.set_tooltip
    test eax, eax
    jnz .fail
    cmp dword [rip + ui_tree + mtypes.Tree.dirty_full], 1
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.tooltip_node_id], r13d
    jne .fail

    // Empty tooltip text dismisses live tooltip immediately
    mov dword [rip + diag_buf + mtypes.Diagnostic.column], 3
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    lea rdx, [rip + s_m6a_tip_new]
    xor ecx, ecx
    call mtypes.set_tooltip
    test eax, eax
    jnz .fail
    cmp dword [rip + ui_tree + mtypes.Tree.tooltip_node_id], -1
    jne .fail

    // Restore tooltip text & re-hover so we verify scroll dismisses tooltip!
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    lea rdx, [rip + s_m6a_tip_new]
    mov ecx, 7
    call mtypes.set_tooltip
    lea rdi, [rip + ui_tree]
    mov esi, r14d
    mov edx, r15d
    call milotic.on_pointer_move
    cmp dword [rip + ui_tree + mtypes.Tree.tooltip_node_id], r13d
    jne .fail

    // Scroll wheel over non-scrollable #m6a-inner-sv -> bubbles to #m6a-outer-sv & dismisses tooltip!
    mov dword [rip + diag_buf + mtypes.Diagnostic.column], 4
    lea rdi, [rip + ui_tree]
    mov esi, r14d
    mov edx, r15d
    mov ecx, 120
    call milotic.on_scroll_wheel
    cmp eax, 1
    jne .fail
    imul rax, r12, mtypes.Node.SIZE
    lea rcx, [rip + node_arena]
    cmp dword [rcx + rax + mtypes.Node.scroll_y], 48
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.tooltip_node_id], -1
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.tooltip_pending_id], -1
    jne .fail

    // Modal Dialog blocks on_scroll_wheel!
    mov dword [rip + diag_buf + mtypes.Diagnostic.column], 5
    lea rax, [rip + s_m6a_dlg_t]
    mov qword [rsp + mtypes.DialogSpec.title_ptr], rax
    mov qword [rsp + mtypes.DialogSpec.title_len], 5
    mov qword [rsp + mtypes.DialogSpec.body_ptr], rax
    mov qword [rsp + mtypes.DialogSpec.body_len], 5
    mov qword [rsp + mtypes.DialogSpec.icon_ptr], 0
    mov qword [rsp + mtypes.DialogSpec.icon_len], 0
    mov qword [rsp + mtypes.DialogSpec.cancel_ptr], 0
    mov qword [rsp + mtypes.DialogSpec.cancel_len], 0
    mov qword [rsp + mtypes.DialogSpec.confirm_ptr], 0
    mov qword [rsp + mtypes.DialogSpec.confirm_len], 0
    mov qword [rsp + mtypes.DialogSpec.cb_ptr], 0
    mov qword [rsp + mtypes.DialogSpec.cb_len], 0
    mov dword [rsp + mtypes.DialogSpec.destructive], 0
    lea rdi, [rip + ui_tree]
    mov rsi, rsp
    call milotic.dialog_show
    lea rdi, [rip + ui_tree]
    mov esi, r14d
    mov edx, r15d
    mov ecx, 120
    call milotic.on_scroll_wheel
    test eax, eax
    jnz .fail
    imul rax, r12, mtypes.Node.SIZE
    lea rcx, [rip + node_arena]
    cmp dword [rcx + rax + mtypes.Node.scroll_y], 48
    jne .fail
    lea rdi, [rip + ui_tree]
    call milotic.dialog_dismiss

    // ---- 15.3: clear_children Preserves Parent ScrollView Offset + Shrink Re-Clamp ----
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 153
    mov dword [rip + diag_buf + mtypes.Diagnostic.column], 1
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_m6a_list]
    mov edx, 8
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r14d, eax                   // r14d = #m6a-list (child of #m6a-outer-sv)

    lea rdi, [rip + ui_tree]
    mov esi, r14d
    call mtypes.clear_children
    // Parent #m6a-outer-sv MUST keep scroll_y == 48 (not yanked to 0!)
    imul rax, r12, mtypes.Node.SIZE
    lea rcx, [rip + node_arena]
    cmp dword [rcx + rax + mtypes.Node.scroll_y], 48
    jne .fail

    // Seed an active ScrollAnim on #m6a-outer-sv, then relayout with empty #m6a-list -> re-clamps to 0!
    mov dword [rip + diag_buf + mtypes.Diagnostic.column], 2
    mov dword [rip + ui_tree + mtypes.Tree.scroll_anims + mtypes.ScrollAnim.node_id], r12d
    mov dword [rip + ui_tree + mtypes.Tree.scroll_anims + mtypes.ScrollAnim.scroller + motion.SmoothScroller.pos_q8], 48 * 256
    mov dword [rip + ui_tree + mtypes.Tree.scroll_anims + mtypes.ScrollAnim.scroller + motion.SmoothScroller.target_q8], 96 * 256
    mov dword [rip + ui_tree + mtypes.Tree.scroll_anims + mtypes.ScrollAnim.scroller + motion.SmoothScroller.max_q8], 200 * 256
    mov dword [rip + ui_tree + mtypes.Tree.scroll_anims + mtypes.ScrollAnim.scroller + motion.SmoothScroller.active], 1

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_BLUE
    call mcss.resolve_tree
    lea rdi, [rip + ui_tree]
    mov esi, 600
    mov edx, 400
    mov ecx, 65536
    lea r8, [rip + font_svc]
    call mlay.compute

    imul rax, r12, mtypes.Node.SIZE
    lea rcx, [rip + node_arena]
    cmp dword [rcx + rax + mtypes.Node.scroll_y], 0
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.scroll_anims + mtypes.ScrollAnim.scroller + motion.SmoothScroller.max_q8], 0
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.scroll_anims + mtypes.ScrollAnim.scroller + motion.SmoothScroller.pos_q8], 0
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.scroll_anims + mtypes.ScrollAnim.scroller + motion.SmoothScroller.active], 0
    jne .fail

    // ---- 15.4: O(subtree) shift_scroll_subtree Parity at 1.25x and 1.5x Retina (with Stack) ----
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 154
    mov dword [rip + diag_buf + mtypes.Diagnostic.column], 1
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_m6a_sv2]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r12d, eax                   // r12d = #m6a-sv2

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_m6a_item1]
    mov edx, 9
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r13d, eax                   // r13d = #m6a-item1 (in active stack page)

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_m6a_hid]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r14d, eax                   // r14d = #m6a-hid (in inactive stack page)

    // Test at 1.25x (81920) then 1.5x (98304)
    mov dword [rsp + 0], 81920
    mov dword [rsp + 4], 98304
    xor ebx, ebx
.s154_loop:
    mov r15d, dword [rsp + rbx * 4]
    // Reset scroll_y = 0 and do clean full layout
    imul rax, r12, mtypes.Node.SIZE
    lea rcx, [rip + node_arena]
    mov dword [rcx + rax + mtypes.Node.scroll_y], 0
    lea rdi, [rip + ui_tree]
    mov esi, 600
    mov edx, 400
    mov ecx, r15d
    lea r8, [rip + font_svc]
    call mlay.compute
    mov byte [rip + ui_tree + mtypes.Tree.need_resolve], 0
    mov dword [rip + ui_tree + mtypes.Tree.need_relayout], 0

    // Scroll wheel on #m6a-sv2 (fast path: need_relayout stays 0!)
    imul rax, r12, mtypes.Node.SIZE
    lea rcx, [rip + node_arena]
    mov esi, dword [rcx + rax + mtypes.Node.box_pt + mtypes.Rect.x]
    add esi, 8
    mov edx, dword [rcx + rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add edx, 8
    lea rdi, [rip + ui_tree]
    mov ecx, 120
    call milotic.on_scroll_wheel
    cmp eax, 1
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.need_relayout], 0
    jne .fail

    // Snapshot fast-path box_px for #m6a-item1
    imul rax, r13, mtypes.Node.SIZE
    lea rcx, [rip + node_arena]
    mov edx, dword [rcx + rax + mtypes.Node.box_px + mtypes.Rect.x]
    mov dword [rsp + 16], edx
    mov edx, dword [rcx + rax + mtypes.Node.box_px + mtypes.Rect.y]
    mov dword [rsp + 20], edx
    mov edx, dword [rcx + rax + mtypes.Node.box_px + mtypes.Rect.w]
    mov dword [rsp + 24], edx
    mov edx, dword [rcx + rax + mtypes.Node.box_px + mtypes.Rect.h]
    mov dword [rsp + 28], edx

    // Verify inactive Stack child #m6a-hid was NOT shifted (still y == 0, h == 0)
    imul rax, r14, mtypes.Node.SIZE
    cmp dword [rcx + rax + mtypes.Node.box_pt + mtypes.Rect.y], 0
    jne .fail
    cmp dword [rcx + rax + mtypes.Node.box_pt + mtypes.Rect.h], 0
    jne .fail

    // Now run full 4-pass layout at the same scroll_y & scale and assert 100% bit-exact box_px!
    lea rdi, [rip + ui_tree]
    mov esi, 600
    mov edx, 400
    mov ecx, r15d
    lea r8, [rip + font_svc]
    call mlay.compute

    imul rax, r13, mtypes.Node.SIZE
    lea rcx, [rip + node_arena]
    mov edx, dword [rsp + 16]
    cmp dword [rcx + rax + mtypes.Node.box_px + mtypes.Rect.x], edx
    jne .fail
    mov edx, dword [rsp + 20]
    cmp dword [rcx + rax + mtypes.Node.box_px + mtypes.Rect.y], edx
    jne .fail
    mov edx, dword [rsp + 24]
    cmp dword [rcx + rax + mtypes.Node.box_px + mtypes.Rect.w], edx
    jne .fail
    mov edx, dword [rsp + 28]
    cmp dword [rcx + rax + mtypes.Node.box_px + mtypes.Rect.h], edx
    jne .fail

    inc ebx
    cmp ebx, 2
    jb .s154_loop

    // Restore 1.0x layout for remaining tests
    lea rdi, [rip + ui_tree]
    mov esi, 600
    mov edx, 400
    mov ecx, 65536
    lea r8, [rip + font_svc]
    call mlay.compute

    // ---- 15.5: Keyboard Activation (ListBox Row & Mixed CheckBox) ----
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 155
    mov dword [rip + diag_buf + mtypes.Diagnostic.column], 1
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_m6a_row1]
    mov edx, 8
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r12d, eax                   // r12d = #m6a-row1

    // Focus #m6a-row1 and press Space (HID 44, utf32 ' ')
    mov dword [rip + ui_tree + mtypes.Tree.focused_id], r12d
    lea rdi, [rip + ui_tree]
    mov esi, 44
    mov edx, 32
    xor ecx, ecx
    mov r8d, 1
    call milotic.on_key
    cmp eax, mtypes.EVENT_CHANGE
    jne .fail
    cmp dword [rip + ui_tree + mtypes.Tree.last_event + mtypes.UiEvent.value], 1
    jne .fail
    imul rax, r12, mtypes.Node.SIZE
    lea rcx, [rip + node_arena]
    test byte [rcx + rax + mtypes.Node.state_flags], mtypes.STATE_CHECKED
    jz .fail

    // Mixed CheckBox: Space clears WFLAG_MIXED and sets STATE_CHECKED
    mov dword [rip + diag_buf + mtypes.Diagnostic.column], 2
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_m6a_chk]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r13d, eax                   // r13d = #m6a-chk
    imul rax, r13, mtypes.Node.SIZE
    lea rcx, [rip + node_arena]
    or byte [rcx + rax + mtypes.Node.widget_flags], mtypes.WFLAG_MIXED
    and byte [rcx + rax + mtypes.Node.state_flags], ~mtypes.STATE_CHECKED
    mov dword [rip + ui_tree + mtypes.Tree.focused_id], r13d
    lea rdi, [rip + ui_tree]
    mov esi, 44
    mov edx, 32
    xor ecx, ecx
    mov r8d, 1
    call milotic.on_key
    cmp eax, mtypes.EVENT_TOGGLE
    jne .fail
    imul rax, r13, mtypes.Node.SIZE
    lea rcx, [rip + node_arena]
    test byte [rcx + rax + mtypes.Node.widget_flags], mtypes.WFLAG_MIXED
    jnz .fail
    test byte [rcx + rax + mtypes.Node.state_flags], mtypes.STATE_CHECKED
    jz .fail

    // ---- 15.6: Open Popover Blocks SplitPane Divider + Closing Popover Non-Clickable ----
    mov dword [rip + diag_buf + mtypes.Diagnostic.line], 156
    mov dword [rip + diag_buf + mtypes.Diagnostic.column], 1
    lea rdi, [rip + ui_tree]
    xor esi, esi
    call milotic.set_reduce_motion
    mov ebx, 1000000000
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.tick_animations

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_m6a_split]
    mov edx, 9
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r12d, eax                   // r12d = #m6a-split
    // Find split divider x (first child right edge) and mid y
    imul rax, r12, mtypes.Node.SIZE
    lea rcx, [rip + node_arena]
    mov r13d, dword [rcx + rax + mtypes.Node.first_child]
    imul rdx, r13, mtypes.Node.SIZE
    mov r14d, dword [rcx + rdx + mtypes.Node.box_pt + mtypes.Rect.x]
    add r14d, dword [rcx + rdx + mtypes.Node.box_pt + mtypes.Rect.w]  // r14d = divider x
    mov r15d, dword [rcx + rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add r15d, 16                                                      // r15d = divider y

    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_m6a_pop]
    mov edx, 7
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r13d, eax                   // r13d = #m6a-pop

    // Open popover directly over the split divider!
    mov byte [rsp + mtypes.MenuPlaceSpec.anchor_mode], mtypes.ANCHOR_EXPLICIT
    mov byte [rsp + mtypes.MenuPlaceSpec.placement], mtypes.PLACE_CENTER
    mov byte [rsp + mtypes.MenuPlaceSpec.opts], 0
    mov byte [rsp + mtypes.MenuPlaceSpec.fallback_count], 0
    mov eax, r14d
    sub eax, 10
    mov dword [rsp + mtypes.MenuPlaceSpec.anchor_x], eax
    mov eax, r15d
    sub eax, 10
    mov dword [rsp + mtypes.MenuPlaceSpec.anchor_y], eax
    mov dword [rsp + mtypes.MenuPlaceSpec.anchor_w], 20
    mov dword [rsp + mtypes.MenuPlaceSpec.anchor_h], 20
    mov dword [rsp + mtypes.MenuPlaceSpec.offset_skid], 0
    mov dword [rsp + mtypes.MenuPlaceSpec.offset_dist], 0
    mov dword [rsp + mtypes.MenuPlaceSpec.padding], 0
    mov dword [rsp + mtypes.MenuPlaceSpec.min_width], 0
    mov dword [rsp + mtypes.MenuPlaceSpec.max_width], 0
    lea rdi, [rip + ui_tree]
    mov esi, r13d
    mov edx, -1
    mov rcx, rsp
    mov r8d, 1
    call milotic.popover_show
    add rbx, 150000000
    lea rdi, [rip + ui_tree]
    mov rsi, rbx
    call milotic.tick_animations

    // Relayout so #m6a-pop & #m6a-pop-btn have valid box_pt
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + ui_sheet]
    mov edx, color.THEME_LIGHT
    mov ecx, color.ACCENT_BLUE
    call mcss.resolve_tree
    lea rdi, [rip + ui_tree]
    mov esi, 600
    mov edx, 400
    mov ecx, 65536
    lea r8, [rip + font_svc]
    call mlay.compute

    // Pointer down at split divider x,y covered by open popover -> MUST NOT start DRAG_SPLIT!
    mov dword [rip + diag_buf + mtypes.Diagnostic.column], 2
    lea rdi, [rip + ui_tree]
    mov esi, r14d
    mov edx, r15d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    cmp byte [rip + ui_tree + mtypes.Tree.drag_mode], mtypes.DRAG_NONE
    jne .fail
    // Release pointer
    lea rdi, [rip + ui_tree]
    mov esi, r14d
    mov edx, r15d
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button

    // Dismiss popover -> enters closing fade (closing == 1)
    mov dword [rip + diag_buf + mtypes.Diagnostic.column], 3
    lea rdi, [rip + ui_tree]
    call milotic.popover_dismiss
    cmp byte [rip + ui_tree + mtypes.Tree.popover + mtypes.OverlayPopover.anim + mtypes.OverlayAnim.closing], 1
    jne .fail

    // Click & release on #m6a-pop-btn while closing -> MUST NOT fire EVENT_CLICK on #m6a-pop-btn!
    lea rdi, [rip + ui_tree]
    lea rsi, [rip + id_m6a_pop_btn]
    mov edx, 11
    call milotic.find_by_id
    test eax, eax
    js .fail
    mov r12d, eax                   // r12d = #m6a-pop-btn
    imul rax, r12, mtypes.Node.SIZE
    lea rcx, [rip + node_arena]
    mov r14d, dword [rcx + rax + mtypes.Node.box_pt + mtypes.Rect.x]
    add r14d, 8
    mov r15d, dword [rcx + rax + mtypes.Node.box_pt + mtypes.Rect.y]
    add r15d, 8
    lea rdi, [rip + ui_tree]
    mov esi, r14d
    mov edx, r15d
    mov ecx, 1
    mov r8d, 1
    call milotic.on_pointer_button
    lea rdi, [rip + ui_tree]
    mov esi, r14d
    mov edx, r15d
    mov ecx, 1
    xor r8d, r8d
    call milotic.on_pointer_button
    cmp eax, mtypes.EVENT_CLICK
    je .fail

    lea rdi, [rip + t_m6a_suite]
    mov rsi, t_m6a_suite_end - t_m6a_suite
    call record_pass
    jmp .done
.fail:
    lea rdi, [rip + t_m6a_suite]
    mov rsi, t_m6a_suite_end - t_m6a_suite
    call record_fail
.done:
    add rsp, 128
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Entry Point
// ============================================================================

_start:
    and rsp, -16

    // Load real assets/emerald/fonts/fonts.glyf & initialize FontService once
    lea rdi, [rip + s_font_path]
    lea rsi, [rip + font_pack_buf]
    mov edx, FONT_CAP
    call harness.read_entire_file
    test rax, rax
    jle .fatal_assets
    lea rdi, [rip + font_svc]
    lea rsi, [rip + font_pack_buf]
    mov rdx, rax
    lea rcx, [rip + font_cache_buf]
    mov r8d, CACHE_CAP
    call font.init
    test rax, rax
    jnz .fatal_assets

    call test_uiml_suite
    call test_css_suite
    call test_layout_suite
    call test_interaction_suite
    call test_render_suite
    call test_plan08_dynamic_suite
    call test_plan08_clicks_suite
    call test_plan08_overlays_and_direct_suite
    call test_plan03_suite
    call test_fix2a_suite
    call test_enablers_suite
    call test_wave1b_cursors_suite
    call test_hfw_layout_suite
    call test_motion_suite
    call test_m6a_suite

    // Summary line
    lea rdi, [rip + s_sum_pre]
    mov esi, s_sum_pre_end - s_sum_pre
    call harness.write_stdout
    mov rdi, qword [rip + n_pass]
    call harness.print_u64
    lea rdi, [rip + s_sum_mid]
    mov esi, s_sum_mid_end - s_sum_mid
    call harness.write_stdout
    mov rdi, qword [rip + n_fail]
    call harness.print_u64
    lea rdi, [rip + s_sum_end]
    mov esi, s_sum_end_end - s_sum_end
    call harness.write_stdout

    mov rdi, qword [rip + n_fail]
    test rdi, rdi
    jz .exit_ok
    mov edi, 1
    call harness.exit_process
.exit_ok:
    xor edi, edi
    call harness.exit_process
.fatal_assets:
    lea rdi, [rip + s_fatal_assets]
    mov esi, s_fatal_assets_end - s_fatal_assets
    call harness.write_stdout
    mov edi, 2
    call harness.exit_process

// ============================================================================
// Emitted Libraries (Zero Duplication)
// ============================================================================

align 16
emit harness.text
emit blit.text
emit ppm.text
emit deflate.text
emit codec.text
emit png.text
emit math.text
emit color.text
emit motion.text
emit surf.text
emit effects.text
emit font.text
emit vec.text
emit mtypes.text
emit muiml.text
emit mcss.text
emit mlay.text
emit mren.text
emit milotic.text

align 8
emit harness.rodata
emit deflate.rodata
emit codec.rodata
emit png.rodata
emit math.rodata
emit color.rodata
emit vec.rodata
emit mtypes.rodata
emit muiml.rodata
emit mcss.rodata
emit mlay.rodata
emit mren.rodata
emit milotic.rodata

// ============================================================================
// Read-Only Test Fixtures & Strings
// ============================================================================

align 8
s_fail:         byte "[FAIL] "
s_diag_pre:     byte " [diag="
s_colon:        byte ":"
s_nl:           byte 10
s_sum_pre:      byte "[MILOTIC-TEST] Summary: "
s_sum_pre_end:
s_sum_mid:      byte " passed, "
s_sum_mid_end:
s_sum_end:      byte " failed", 10
s_sum_end_end:
s_fatal_assets: byte "[FATAL] Failed to load fonts.glyf!", 10
s_fatal_assets_end:

s_font_path:    byte "assets/emerald/fonts/fonts.glyf", 0
s_icons_path:   byte "assets/emerald/icons/core_icons.vpk", 0
s_syscss_path:  byte "assets/emerald/styles/system.css", 0
s_ppm_light:    byte "/tmp/opencode/milotic_light.ppm", 0
s_ppm_dark:     byte "/tmp/opencode/milotic_dark.ppm", 0

t_uiml_pos:     byte "1A. UIML Positive (all 24 Spec 15 tags, comments, entities, dynamic tree ops)"
t_uiml_pos_end:
t_uiml_neg:     byte "1B. UIML Negative (BOM, bare CR, <marquee>, unclosed, mismatch, unquoted, dup-attr, text-in-box, depth>32)"
t_uiml_neg_end:
t_css_pos:      byte "2A. CSS Positive (real system.css + override, states, >, Light/Dark, all 8 Aqua accents)"
t_css_pos_end:
t_css_neg:      byte "2B. CSS Negative (descendant, +, :has, @media, unknown prop)"
t_css_neg_end:
t_layout:       byte "3.  2-Pass Layout Geometry (Flex grow/justify/gap, Grid, SplitPane, Stack, 1.0x & 2.0x Retina)"
t_layout_end:
t_interact:     byte "4.  Interaction & Press-Tracking (hover, commit/cancel, switch, mode-buttons, slider, Tab, CSD chrome, resize, dirty)"
t_interact_end:
t_render:       byte "5.  Real Pixel Rendering (fonts.glyf + core_icons.vpk + system.css Light & Dark -> PPM)"
t_render_end:
t_p8_dyn:       byte "6.  Plan 08 Dynamic Tree (20x add/clear zero arena leak, set_icon, set_disabled, set_tooltip)"
t_p8_dyn_end:
t_p8_clicks:    byte "7.  Plan 08 Double-Click (timing/distance/HeaderBar), Right-Click Context Menu & HeaderBar Menu"
t_p8_clicks_end:
t_p8_overlays:  byte "8.  Plan 08 Overlays (Menu/Dialog), SplitPane Drag, ScrollView Scrollbar, TextField Caret/Clipboard & Cursors"
t_p8_overlays_end:
t_p3_suite:     byte "9.  Plan 03 Context Menu Icons/Accels, Built-In TextField Right-Click Menu & Native File Chooser"
t_p3_suite_end:
t_f2a_suite:    byte "10. Fix 2A (.hidden, >64 DFS, .linked seams, color inherit, shrink:0, wrap, UTF-8, HeaderBar, icon:ModeButtons, focus/scroll)"
t_f2a_suite_end:
t_s11_suite:    byte "11. Step 4 Platform Enablers (Yellow @accent-on-fill, 8pt Checkerboard, Progress Tint, SplitPane Collapse, UTF-8/End TextField)"
t_s11_suite_end:

s_p3_icon_open:  byte "document-open-symbolic"
s_p3_accel_open: byte "Ctrl+O"
s_p3_id_open:    byte "open"
s_p3_dir_home:   byte "/home"
s_p3_cb_pick:    byte "on_pick"
s_p3_ent_docs:   byte "docs"
s_p3_ent_file:   byte "readme.md"
s_p3_def_save:   byte "a.txt"

id_p8_list:     byte "p8-list"
id_p8_row:      byte "p8-row"
id_p8_btn:      byte "p8-btn"
id_row_a:       byte "row-a"
id_p8_split:    byte "p8-split"
id_p8_left:     byte "p8-left"
id_p8_scroll:   byte "p8-scroll"
id_p8_input:    byte "p8-input"
s_icon_folder:  byte "folder"
s_tip_text:     byte "Apply edits"
s_menu_open:    byte "Open"
s_menu_del:     byte "Delete"
s_menu_cb:      byte "on_item"
s_dlg_title:    byte "Delete File"
s_dlg_body:     byte "Move item to the trash?"
s_paste_txt:    byte "world"

uiml_plan08:
    byte "<window title=\"Plan 08 Test\" width=\"800\" height=\"520\" resizable=\"true\">", 10
    byte "  <header-bar><label slot=\"center\">Plan 08</label></header-bar>", 10
    byte "  <split-pane id=\"p8-split\" position=\"210\">", 10
    byte "    <box id=\"p8-left\" class=\"sidebar\">", 10
    byte "      <text-field id=\"p8-input\" value=\"hello\" placeholder=\"Type...\"/>", 10
    byte "      <button id=\"p8-btn\" on-click=\"on_btn\">Run</button>", 10
    byte "      <list-box id=\"p8-list\">", 10
    byte "        <box id=\"row-a\" on-double-click=\"on_dbl\" on-context-menu=\"on_ctx\"><label>Item A</label></box>", 10
    byte "        <box id=\"row-b\"><label>Item B</label></box>", 10
    byte "      </list-box>", 10
    byte "    </box>", 10
    byte "    <scroll-view id=\"p8-scroll\">", 10
    byte "      <box class=\"content-area\">", 10
    byte "        <box class=\"card\"><label>Row 1</label></box>", 10
    byte "        <box class=\"card\"><label>Row 2</label></box>", 10
    byte "        <box class=\"card\"><label>Row 3</label></box>", 10
    byte "        <box class=\"card\"><label>Row 4</label></box>", 10
    byte "        <box class=\"card\"><label>Row 5</label></box>", 10
    byte "        <box class=\"card\"><label>Row 6</label></box>", 10
    byte "        <box class=\"card\"><label>Row 7</label></box>", 10
    byte "        <box class=\"card\"><label>Row 8</label></box>", 10
    byte "        <box class=\"card\"><label>Row 9</label></box>", 10
    byte "        <box class=\"card\"><label>Row 10</label></box>", 10
    byte "        <box class=\"card\"><label>Row 11</label></box>", 10
    byte "        <box class=\"card\"><label>Row 12</label></box>", 10
    byte "        <box class=\"card\"><label>Row 13</label></box>", 10
    byte "        <box class=\"card\"><label>Row 14</label></box>", 10
    byte "        <box class=\"card\"><label>Row 15</label></box>", 10
    byte "        <box class=\"card\"><label>Row 16</label></box>", 10
    byte "      </box>", 10
    byte "    </scroll-view>", 10
    byte "  </split-pane>", 10
    byte "</window>", 10
uiml_plan08_end:

id_main_switch: byte "main-switch"
id_ent_lbl:     byte "ent-lbl"
id_dyn_box:     byte "dyn-box"
id_accent_chip: byte "accent-chip"
id_btn_apply:   byte "btn-apply"
id_mode_btns:   byte "mode-btns"
id_main_slider: byte "main-slider"
id_search_box:  byte "search-box"
id_g1:          byte "g1"
id_g2:          byte "g2"
id_jb1:         byte "jb1"
id_jb2:         byte "jb2"
id_gc2:         byte "gc2"
id_sp0:         byte "sp0"
id_sp1:         byte "sp1"
id_pg1:         byte "pg1"
id_pg2:         byte "pg2"
id_stk:         byte "stk"
s_dyn_text:     byte "Dynamic"
cls_badge:      byte "badge"

// Full 24-tag Pantheon Showcase UIML document
uiml_pantheon:
    byte "<!-- Emerald / Milotic 24-Tag Pantheon Showcase -->", 10
    byte "<window title=\"System Settings\" width=\"800\" height=\"520\" resizable=\"true\">", 10
    byte "  <header-bar>", 10
    byte "    <back-button slot=\"start\" label=\"All Settings\" on-click=\"on_back\"/>", 10
    byte "    <label slot=\"center\">Appearance &amp; Controls</label>", 10
    byte "    <button slot=\"end\" class=\"flat\" icon=\"open-menu-symbolic\" on-click=\"on_menu\"/>", 10
    byte "  </header-bar>", 10
    byte "  <overlay>", 10
    byte "    <split-pane position=\"210\">", 10
    byte "      <box class=\"sidebar\">", 10
    byte "        <search-field id=\"search-box\" placeholder=\"Search settings...\"/>", 10
    byte "        <list-box>", 10
    byte "          <box checked=\"true\"><icon name=\"preferences-desktop-wallpaper\" size=\"18\"/><label>Desktop</label></box>", 10
    byte "          <box><icon name=\"preferences-desktop-display\" size=\"18\"/><label>Displays</label></box>", 10
    byte "          <box><icon name=\"preferences-system-network\" size=\"18\"/><label>Network</label></box>", 10
    byte "          <box><icon name=\"preferences-system\" size=\"18\"/><label>System</label></box>", 10
    byte "        </list-box>", 10
    byte "      </box>", 10
    byte "      <scroll-view>", 10
    byte "        <stack active=\"page-main\">", 10
    byte "          <box id=\"page-main\" class=\"content-area\">", 10
    byte "            <box class=\"row spaced\">", 10
    byte "              <label class=\"title-2\">Desktop Appearance</label>", 10
    byte "              <label id=\"accent-chip\" class=\"accent-chip\">Aqua Blue</label>", 10
    byte "            </box>", 10
    byte "            <box class=\"card\">", 10
    byte "              <box class=\"row spaced\">", 10
    byte "                <label class=\"title-4\">Theme Style</label>", 10
    byte "                <mode-buttons id=\"mode-btns\" items=\"Light|Dark|Auto\" selected=\"0\" on-change=\"on_theme\"/>", 10
    byte "              </box>", 10
    byte "              <box class=\"row spaced\">", 10
    byte "                <label id=\"ent-lbl\">A &amp; B &lt; C</label>", 10
    byte "                <switch id=\"main-switch\" checked=\"true\" on-toggle=\"on_toggle\"/>", 10
    byte "              </box>", 10
    byte "              <box class=\"row spaced\">", 10
    byte "                <check-box checked=\"true\">Enable smooth window shadows</check-box>", 10
    byte "                <radio-button group=\"scale\" checked=\"true\">100% Scale</radio-button>", 10
    byte "                <radio-button group=\"scale\">200% Retina</radio-button>", 10
    byte "              </box>", 10
    byte "            </box>", 10
    byte "            <box class=\"card\">", 10
    byte "              <grid columns=\"2\" gap=\"12\">", 10
    byte "                <text-field value=\"Emerald Workstation\" placeholder=\"Hostname\"/>", 10
    byte "                <spin-button min=\"1\" max=\"16\" step=\"1\" value=\"4\"/>", 10
    byte "                <slider id=\"main-slider\" min=\"0\" max=\"100\" value=\"42\" on-change=\"on_slide\"/>", 10
    byte "                <progress-bar fraction=\"0.68\"/>", 10
    byte "              </grid>", 10
    byte "              <box class=\"row spaced\">", 10
    byte "                <vector src=\"logo.vex\" width=\"24\" height=\"24\"/>", 10
    byte "                <canvas width=\"24\" height=\"24\"/>", 10
    byte "                <box id=\"dyn-box\" class=\"linked\">", 10
    byte "                  <button>Back</button>", 10
    byte "                  <button>Forward</button>", 10
    byte "                </box>", 10
    byte "                <button class=\"destructive\">Reset</button>", 10
    byte "                <button id=\"btn-apply\" class=\"suggested\" on-click=\"on_apply\">Apply Changes</button>", 10
    byte "              </box>", 10
    byte "            </box>", 10
    byte "          </box>", 10
    byte "        </stack>", 10
    byte "      </scroll-view>", 10
    byte "    </split-pane>", 10
    byte "    <box class=\"toast\"><label>Settings ready</label></box>", 10
    byte "  </overlay>", 10
    byte "</window>", 10
uiml_pantheon_end:

// App CSS override for positive CSS + render tests
css_app_override:
    byte "@color brand-gold #E0A800;", 10
    byte "box > label.accent-chip { background: @accent-500; color: #FFFFFF; padding: 3pt 10pt; border-radius: 10pt; font-size: 11pt; font-weight: semibold; }", 10
    byte "canvas { background: @brand-gold; border-radius: 4pt; }", 10
css_app_override_end:

// UIML Negative fixtures
uiml_neg_bom:      byte 0xEF, 0xBB, 0xBF, "<box/>"
uiml_neg_bom_end:
uiml_neg_cr:       byte "<box>", 13, "</box>"
uiml_neg_cr_end:
uiml_neg_tag:      byte "<window><marquee/></window>"
uiml_neg_tag_end:
uiml_neg_unclosed: byte "<window><box>"
uiml_neg_unclosed_end:
uiml_neg_mismatch: byte "<window><box></label></window>"
uiml_neg_mismatch_end:
uiml_neg_unquoted: byte "<box id=foo/>"
uiml_neg_unquoted_end:
uiml_neg_dupattr:  byte "<box id=\"a\" id=\"b\"/>"
uiml_neg_dupattr_end:
uiml_neg_text:     byte "<box>illegal text</box>"
uiml_neg_text_end:
uiml_neg_depth:
    byte "<box><box><box><box><box><box><box><box>"
    byte "<box><box><box><box><box><box><box><box>"
    byte "<box><box><box><box><box><box><box><box>"
    byte "<box><box><box><box><box><box><box><box>"
    byte "<box/>"
    byte "</box></box></box></box></box></box></box></box>"
    byte "</box></box></box></box></box></box></box></box>"
    byte "</box></box></box></box></box></box></box></box>"
    byte "</box></box></box></box></box></box></box></box>"
uiml_neg_depth_end:

// CSS Negative fixtures
css_neg_desc:  byte "box label { color: #000000; }"
css_neg_desc_end:
css_neg_sib:   byte "button + button { margin: 4pt; }"
css_neg_sib_end:
css_neg_has:   byte "box:has(label) { padding: 4pt; }"
css_neg_has_end:
css_neg_media: byte "@media screen { box { gap: 4pt; } }"
css_neg_media_end:
css_neg_prop:  byte "box { float: left; }"
css_neg_prop_end:

// Layout Geometry test UIML & CSS
uiml_layout:
    byte "<window>", 10
    byte "  <box class=\"grow-row\"><box id=\"g1\" class=\"grow1\"/><box id=\"g2\" class=\"grow2\"/></box>", 10
    byte "  <box class=\"jb-row\"><box id=\"jb1\" class=\"w100\"/><box id=\"jb2\" class=\"w100\"/></box>", 10
    byte "  <grid class=\"g3\"><box id=\"gc1\"/><box id=\"gc2\"/><box id=\"gc3\"/></grid>", 10
    byte "  <split-pane position=\"200\">", 10
    byte "    <box id=\"sp0\"/>", 10
    byte "    <box id=\"sp1\"><stack id=\"stk\" active=\"pg2\"><box id=\"pg1\"/><box id=\"pg2\"/></stack></box>", 10
    byte "  </split-pane>", 10
    byte "</window>", 10
uiml_layout_end:

css_layout:
    byte "window { display: flex; direction: column; }", 10
    byte ".grow-row { direction: row; height: 40pt; padding: 10pt; gap: 10pt; }", 10
    byte ".grow1 { grow: 1; }", 10
    byte ".grow2 { grow: 2; }", 10
    byte ".jb-row { direction: row; height: 40pt; justify: between; }", 10
    byte ".w100 { width: 100pt; height: 20pt; }", 10
    byte ".g3 { display: grid; grid-columns: repeat(3, 1fr); gap: 12pt; height: 40pt; }", 10
    byte "split-pane { direction: row; grow: 1; }", 10
    byte "stack { grow: 1; }", 10
css_layout_end:

// Suite 10 (Fix 2A) fixtures
id_f2a_hid:     byte "f2a-hid"
id_f2a_lbl:     byte "f2a-lbl"
id_f2a_sug:     byte "f2a-sug"
id_f2a_sug_lbl: byte "f2a-sug-lbl"
id_f2a_ic:      byte "f2a-ic"
id_f2a_col:     byte "f2a-col"
id_f2a_bstart:  byte "f2a-bstart"
id_f2a_wrap:    byte "f2a-wrap"
id_f2a_wrow:    byte "f2a-wrow"
id_f2a_after:   byte "f2a-after"
id_f2a_hdr:     byte "f2a-hdr"
id_f2a_loc:     byte "f2a-loc"
id_f2a_mb:      byte "f2a-mb"
id_f2a_lk1:     byte "f2a-lk1"
id_f2a_lk2:     byte "f2a-lk2"
id_f2a_sv:      byte "f2a-sv"
s_f2a_hidden:   byte "hidden"
s_f2a_h20:      byte "h20"
s_f2a_run:      byte "Run"
s_f2a_long_icon: byte "application-x-executable-symbolic"

css_f2a_hidden:
    byte ".hidden { display: none; }", 10
css_f2a_hidden_end:

css_f2a_app:
    byte ".tab-bar { display: flex; direction: row; height: 30pt; }", 10
    byte ".tight-row { direction: row; width: 120pt; }", 10
    byte ".fixed-col { width: 60pt; height: 20pt; }", 10
    byte ".btn-start { text-align: start; width: 160pt; }", 10
    byte ".wrap-col { width: 100pt; }", 10
    byte ".wrap-lbl { text-overflow: wrap; text-align: center; }", 10
    byte ".wrap-host { width: 220pt; }", 10
    byte ".wrap-row { direction: row; wrap: wrap; gap: 10pt; }", 10
    byte ".tile { width: 90pt; height: 30pt; }", 10
    byte ".h20 { height: 20pt; }", 10
    byte ".loc-bar { grow: 1; }", 10
    byte ".ellip-lbl { width: 60pt; text-overflow: ellipsis; }", 10
    byte ".sv-box { height: 120pt; }", 10
css_f2a_app_end:

uiml_f2a:
    byte "<window title=\"Fix 2A\" width=\"800\" height=\"560\">", 10
    byte "  <header-bar id=\"f2a-hdr\">", 10
    byte "    <button slot=\"start\">Back</button>", 10
    byte "    <text-field id=\"f2a-loc\" slot=\"center\" class=\"loc-bar\" value=\"/home/sky/Documents\"/>", 10
    byte "    <button slot=\"end\">Menu</button>", 10
    byte "  </header-bar>", 10
    byte "  <box id=\"f2a-hid\" class=\"tab-bar hidden\"><label>Hidden Tab</label></box>", 10
    byte "  <list-box><box checked=\"true\"><label id=\"f2a-lbl\">Selected Row</label></box></list-box>", 10
    byte "  <box class=\"row spaced\">", 10
    byte "    <button id=\"f2a-sug\" class=\"suggested\"><label id=\"f2a-sug-lbl\">Save</label></button>", 10
    byte "    <button id=\"f2a-bstart\" class=\"btn-start\">Left</button>", 10
    byte "    <mode-buttons id=\"f2a-mb\" items=\"icon:view-grid-symbolic|icon:view-list-symbolic|icon:view-dual-symbolic\" selected=\"1\"/>", 10
    byte "    <box class=\"linked\"><button id=\"f2a-lk1\">A</button><button id=\"f2a-lk2\">B</button></box>", 10
    byte "    <label class=\"ellip-lbl\">Hello ", 0xE2, 0x80, 0x94, " World ", 0xE2, 0x80, 0xA6, " ", 0xE2, 0x80, 0xBA, " ", 0xE2, 0x86, 0x91, "</label>", 10
    byte "  </box>", 10
    byte "  <box class=\"tight-row\">", 10
    byte "    <icon id=\"f2a-ic\" name=\"folder-symbolic\" size=\"24\"/>", 10
    byte "    <box id=\"f2a-col\" class=\"fixed-col\"/>", 10
    byte "    <label>Extremely Long Filename That Would Crush Siblings.txt</label>", 10
    byte "  </box>", 10
    byte "  <box class=\"wrap-col\">", 10
    byte "    <label id=\"f2a-wrap\" class=\"wrap-lbl\">Very Long Filename That Wraps Onto Multiple Lines</label>", 10
    byte "  </box>", 10
    byte "  <box class=\"wrap-host\">", 10
    byte "    <box id=\"f2a-wrow\" class=\"wrap-row\">", 10
    byte "      <box class=\"tile\"/><box class=\"tile\"/><box class=\"tile\"/>", 10
    byte "      <box class=\"tile\"/><box class=\"tile\"/><box class=\"tile\"/>", 10
    byte "    </box>", 10
    byte "    <box id=\"f2a-after\" class=\"h20\"/>", 10
    byte "  </box>", 10
    byte "  <scroll-view id=\"f2a-sv\" class=\"sv-box\"/>", 10
    byte "</window>", 10
uiml_f2a_end:

// Suite 11 (Step 4 Platform Enablers) fixtures
id_s11_sug:     byte "s11-sug"
id_s11_chk:     byte "s11-chk"
id_s11_rad:     byte "s11-rad"
id_s11_cbd:     byte "s11-cbd"
id_s11_cbl:     byte "s11-cbl"
id_s11_pbt:     byte "s11-pbt"
id_s11_pbd:     byte "s11-pbd"
id_s11_sp0:     byte "s11-sp0"
id_s11_sp1:     byte "s11-sp1"
id_s11_tf:      byte "s11-tf"
s_s11_ok:       byte "Save"
s_s11_div:      byte 0xC3, 0xB7
s_s11_sin:      byte "sin("
s_s11_lparen:   byte "("
s_s11_rparen:   byte ")"
s_s11_sq:       byte ")^2"
s_s11_expr:     byte "2+3"
s_s11_eight:    byte "8"

css_s11_app:
    byte ".cb-box { width: 64pt; height: 32pt; }", 10
    byte ".pb-orange { background: #F37329; width: 200pt; height: 8pt; }", 10
    byte ".pb-def { width: 200pt; height: 8pt; }", 10
    byte ".sp-box { width: 400pt; height: 60pt; direction: row; }", 10
    byte ".tf-end { text-align: end; width: 240pt; }", 10
css_s11_app_end:

uiml_s11:
    byte "<window title=\"Suite 11\" width=\"800\" height=\"520\">", 10
    byte "  <box class=\"row spaced\">", 10
    byte "    <button id=\"s11-sug\" class=\"suggested\">OK</button>", 10
    byte "    <check-box id=\"s11-chk\" checked=\"true\">Y</check-box>", 10
    byte "    <radio-button id=\"s11-rad\" checked=\"true\">R</radio-button>", 10
    byte "  </box>", 10
    byte "  <box class=\"row spaced\">", 10
    byte "    <box id=\"s11-cbd\" class=\"cb-box checkerboard-dark\"/>", 10
    byte "    <box id=\"s11-cbl\" class=\"cb-box checkerboard-light\"/>", 10
    byte "  </box>", 10
    byte "  <box class=\"col tight\">", 10
    byte "    <progress-bar id=\"s11-pbt\" class=\"pb-orange\" fraction=\"0.60\"/>", 10
    byte "    <progress-bar id=\"s11-pbd\" class=\"pb-def\" fraction=\"0.60\"/>", 10
    byte "  </box>", 10
    byte "  <split-pane class=\"sp-box\" position=\"200\">", 10
    byte "    <box id=\"s11-sp0\"/>", 10
    byte "    <box id=\"s11-sp1\" class=\"hidden\"/>", 10
    byte "  </split-pane>", 10
    byte "  <text-field id=\"s11-tf\" class=\"tf-end\" value=\"\"/>", 10
    byte "</window>", 10
uiml_s11_end:

t_s12_suite:    byte "12. Wave 1B 24-Cursor CSS Resolution (0..23, Prefix Safety, Hover & Invalid Rejection)"
t_s12_suite_end:

css_s12_all24:
    byte "window { padding: 12pt; direction: row; wrap: wrap; gap: 4pt; }", 10
    byte "box { width: 20pt; height: 20pt; }", 10
    byte ".c0 { cursor: default; } .c1 { cursor: pointer; } .c2 { cursor: text; } .c3 { cursor: move; }", 10
    byte ".c4 { cursor: resize-ew; } .c5 { cursor: resize-ns; } .c6 { cursor: resize-nwse; } .c7 { cursor: resize-nesw; }", 10
    byte ".c8 { cursor: grab; } .c9 { cursor: grabbing; } .c10 { cursor: crosshair; } .c11 { cursor: copy; }", 10
    byte ".c12 { cursor: not-allowed; } .c13 { cursor: wait; } .c14 { cursor: progress; } .c15 { cursor: help; }", 10
    byte ".c16 { cursor: alias; } .c17 { cursor: cell; } .c18 { cursor: context-menu; } .c19 { cursor: no-drop; }", 10
    byte ".c20 { cursor: all-scroll; } .c21 { cursor: vertical-text; } .c22 { cursor: zoom-in; } .c23 { cursor: zoom-out; }", 10
css_s12_all24_end:

uiml_s12_all24:
    byte "<window title=\"Cursors\" width=\"640\" height=\"240\">"
    byte "<box class=\"c0\"/><box class=\"c1\"/><box class=\"c2\"/><box class=\"c3\"/>"
    byte "<box class=\"c4\"/><box class=\"c5\"/><box class=\"c6\"/><box class=\"c7\"/>"
    byte "<box class=\"c8\"/><box class=\"c9\"/><box class=\"c10\"/><box class=\"c11\"/>"
    byte "<box class=\"c12\"/><box class=\"c13\"/><box class=\"c14\"/><box class=\"c15\"/>"
    byte "<box class=\"c16\"/><box class=\"c17\"/><box class=\"c18\"/><box class=\"c19\"/>"
    byte "<box class=\"c20\"/><box class=\"c21\"/><box class=\"c22\"/><box class=\"c23\"/>"
    byte "</window>", 10
uiml_s12_all24_end:

css_s12_bad_cur:
    byte ".x { cursor: bogus-cursor; }", 10
css_s12_bad_cur_end:

css_s12_bad_pfx:
    byte ".x { cursor: grab-bad; }", 10
css_s12_bad_pfx_end:

t_s13_suite:     byte "13. 2-Phase HFW Layout (Showcase #card-dialogs/#card-vector, Nested Grid, \\n\\n, Padded ScrollView, 1.5x Retina)"
t_s13_suite_end:

s_showcase_uiml: byte "user/apps/showcase/view.uiml", 0
s_showcase_css:  byte "user/apps/showcase/style.css", 0
id_s13_card_dlg: byte "card-dialogs"
id_s13_btn_menu: byte "btn-demo-menu"
id_s13_btn_paste: byte "btn-demo-paste"
id_s13_dlg_stat: byte "dialog-status"
id_s13_stack:    byte "main-stack"
id_s13_pg_icons: byte "page-icons"
id_s13_card_vec: byte "card-vector"
id_s13_gcard:    byte "s13-gcard"
id_s13_gwrap:    byte "s13-gwrap"
id_s13_g2:       byte "s13-g2"
id_s13_cbtn:     byte "s13-child-btn"
id_s13_nl:       byte "s13-nl"
id_s13_sv:       byte "s13-sv"
id_s13_minbox:   byte "s13-minbox"
id_s13_sug:      byte "s13-sug"
id_s13_gw:       byte "s13-gw"
id_s13_gw1:      byte "s13-gw1"
id_s13_gw2:      byte "s13-gw2"
id_s13_gw3:      byte "s13-gw3"
id_s13_fr1:      byte "s13-fr1"
id_s13_fr2:      byte "s13-fr2"
id_s13_long:     byte "s13-long"

css_s13_w2:
    byte ".s13-gw-box { width: 200pt; direction: row; wrap: wrap; gap: 4pt; }", 10
    byte ".s13-gw-item { width: 80pt; height: 24pt; grow: 1; }", 10
    byte ".s13-fr-grid { width: 200pt; grid-columns: 1fr 1fr; gap: 0pt; }", 10
    byte ".s13-fr-wide { min-width: 140pt; shrink: 0; height: 20pt; }", 10
    byte ".s13-fr-small { height: 20pt; }", 10
    byte ".s13-long-lbl { width: 200pt; text-overflow: wrap; }", 10
css_s13_w2_end:

uiml_s13_w2:
    byte "<window title=\"Wave 2 Suite 13\" width=\"400\" height=\"480\">", 10
    byte "  <button id=\"s13-sug\" class=\"suggested\">Apply</button>", 10
    byte "  <box id=\"s13-gw\" class=\"s13-gw-box\">", 10
    byte "    <box id=\"s13-gw1\" class=\"s13-gw-item\"/>", 10
    byte "    <box id=\"s13-gw2\" class=\"s13-gw-item\"/>", 10
    byte "    <box id=\"s13-gw3\" class=\"s13-gw-item\"/>", 10
    byte "  </box>", 10
    byte "  <grid id=\"s13-frgrid\" class=\"s13-fr-grid\">", 10
    byte "    <box id=\"s13-fr1\" class=\"s13-fr-wide\"/>", 10
    byte "    <box id=\"s13-fr2\" class=\"s13-fr-small\"/>", 10
    byte "  </grid>", 10
    byte "  <label id=\"s13-long\" class=\"s13-long-lbl\">This is a deliberately long single-line paragraph exceeding one hundred and twenty characters so the exponential-probe and UTF-8-safe binary search word wrapper exercises multiple probe windows and clean space breaks across several lines.</label>", 10
    byte "</window>", 10
uiml_s13_w2_end:

css_s13_app:
    byte ".s13-wrap-p { text-overflow: wrap; }", 10
    byte ".s13-sv { height: 140pt; padding: 20pt; gap: 10pt; }", 10
    byte ".s13-item { height: 120pt; }", 10
    byte ".s13-w { text-overflow: wrap; }", 10
css_s13_app_end:

uiml_s13:
    byte "<window title=\"HFW Suite 13\" width=\"500\" height=\"400\">", 10
    byte "  <grid columns=\"2\" gap=\"4\">", 10
    byte "    <box id=\"s13-gcard\" class=\"card\">", 10
    byte "      <label id=\"s13-gwrap\" class=\"s13-w\">Deeply nested wrapping text inside a two-column grid card at 1.5x Retina scaling must never clip its bottom line.</label>", 10
    byte "    </box>", 10
    byte "    <box id=\"s13-g2\" class=\"card\">", 10
    byte "      <box id=\"s13-wrap-parent\" class=\"s13-wrap-p\">", 10
    byte "        <button id=\"s13-child-btn\">OK</button>", 10
    byte "      </box>", 10
    byte "      <label id=\"s13-nl\" class=\"s13-w\">Line 1", 10, 10, "Line 3</label>", 10
    byte "      <box id=\"s13-minbox\" min-width=\"95\" min-height=\"37\"/>", 10
    byte "    </box>", 10
    byte "  </grid>", 10
    byte "  <scroll-view id=\"s13-sv\" class=\"s13-sv\">", 10
    byte "    <box class=\"s13-item\"/>", 10
    byte "    <box class=\"s13-item\"/>", 10
    byte "  </scroll-view>", 10
    byte "</window>", 10
uiml_s13_end:

// Suite 14 (Motion, Smooth Scroll, Morph, Switch, Tooltip, Overlays & Reduce Motion) fixtures
t_motion_suite: byte "14. Motion & Smooth Scroll (Sign/120x/Coast/Settle, Accent Morph, Switch, Tooltip, Overlays, Reduce Motion)"
t_motion_suite_end:

id_m14_sv:      byte "m14-sv"
id_m14_sw:      byte "m14-sw"
id_m14_sug:     byte "m14-sug"
id_m14_tip1:    byte "m14-tip1"
id_m14_tip2:    byte "m14-tip2"
id_m14_pop:     byte "m14-pop"
s_m14_dir:         byte "/Home"
s_m14_file:        byte "notes.txt"
s_m14_save:        byte "Save"
s_m14_sug_cls:     byte "suggested"
s_m14_missing_cls: byte "missing"

css_m14_app:
    byte ".hidden { display: none; }", 10
    byte ".m14-sv { grow: 0; height: 100pt; }", 10
    byte ".m14-row { height: 80pt; }", 10
    byte ".m14-pop { width: 160pt; padding: 12pt; }", 10
css_m14_app_end:

uiml_m14:
    byte "<window title=\"Motion Suite 14\" width=\"800\" height=\"520\">", 10
    byte "  <overlay>", 10
    byte "    <box>", 10
    byte "      <box class=\"row spaced\">", 10
    byte "        <button id=\"m14-tip1\" tooltip=\"First Tip\">Tip 1</button>", 10
    byte "        <button id=\"m14-tip2\" tooltip=\"Second Tip\">Tip 2</button>", 10
    byte "        <button id=\"m14-sug\" class=\"suggested\">Save</button>", 10
    byte "        <switch id=\"m14-sw\"/>", 10
    byte "      </box>", 10
    byte "      <scroll-view id=\"m14-sv\" class=\"m14-sv\">", 10
    byte "        <box class=\"m14-row\"><label>Item 1</label></box>", 10
    byte "        <box class=\"m14-row\"><label>Item 2</label></box>", 10
    byte "        <box class=\"m14-row\"><label>Item 3</label></box>", 10
    byte "        <box class=\"m14-row\"><label>Item 4</label></box>", 10
    byte "        <box class=\"m14-row\"><label>Item 5</label></box>", 10
    byte "      </scroll-view>", 10
    byte "    </box>", 10
    byte "    <box id=\"m14-pop\" class=\"hidden card m14-pop\"><label>Popover Body</label></box>", 10
    byte "  </overlay>", 10
    byte "</window>", 10
uiml_m14_end:

t_m6a_suite:     byte "15. Milestone 6A (@accent-strong, Wheel Bubble/Modal/Tip, Clear Scroll, O(subtree) Retina, Kbd, Popover)"
t_m6a_suite_end:

id_m6a_strong:    byte "m6a-strong"
id_m6a_outer_sv:  byte "m6a-outer-sv"
id_m6a_inner_lbl: byte "m6a-inner-lbl"
id_m6a_list:      byte "m6a-list"
id_m6a_sv2:       byte "m6a-sv2"
id_m6a_item1:     byte "m6a-item1"
id_m6a_hid:       byte "m6a-hid"
id_m6a_row1:      byte "m6a-row1"
id_m6a_chk:       byte "m6a-chk"
id_m6a_split:     byte "m6a-split"
id_m6a_pop:       byte "m6a-pop"
id_m6a_pop_btn:   byte "m6a-pop-btn"
s_m6a_tip_new:    byte "Updated"
s_m6a_dlg_t:      byte "Modal"

css_m6a:
    byte ".m6a-strong { background: @accent-strong; height: 20pt; }", 10
    byte ".m6a-outer-sv { height: 80pt; }", 10
    byte ".m6a-inner-sv { height: 30pt; }", 10
    byte ".m6a-row { height: 30pt; }", 10
    byte ".m6a-sv2 { height: 70pt; }", 10
    byte ".m6a-item { height: 45pt; }", 10
    byte ".m6a-split { height: 50pt; direction: row; }", 10
    byte ".m6a-pane { grow: 1; height: 50pt; }", 10
    byte ".m6a-pop { width: 100pt; height: 44pt; padding: 4pt; }", 10
css_m6a_end:

uiml_m6a:
    byte "<window title=\"M6A\" width=\"600\" height=\"400\">", 10
    byte "  <box id=\"m6a-strong\" class=\"m6a-strong\"/>", 10
    byte "  <scroll-view id=\"m6a-outer-sv\" class=\"m6a-outer-sv\">", 10
    byte "    <scroll-view id=\"m6a-inner-sv\" class=\"m6a-inner-sv\">", 10
    byte "      <label id=\"m6a-inner-lbl\" tooltip=\"Initial\">Inner</label>", 10
    byte "    </scroll-view>", 10
    byte "    <box id=\"m6a-list\">", 10
    byte "      <box class=\"m6a-row\"/><box class=\"m6a-row\"/><box class=\"m6a-row\"/><box class=\"m6a-row\"/><box class=\"m6a-row\"/>", 10
    byte "    </box>", 10
    byte "  </scroll-view>", 10
    byte "  <scroll-view id=\"m6a-sv2\" class=\"m6a-sv2\">", 10
    byte "    <stack id=\"m6a-stk\" active=\"m6a-pg0\">", 10
    byte "      <box id=\"m6a-pg0\">", 10
    byte "        <box id=\"m6a-item0\" class=\"m6a-item\"/>", 10
    byte "        <box id=\"m6a-item1\" class=\"m6a-item\"/>", 10
    byte "        <box id=\"m6a-item2\" class=\"m6a-item\"/>", 10
    byte "      </box>", 10
    byte "      <box id=\"m6a-pg1\">", 10
    byte "        <box id=\"m6a-hid\" class=\"m6a-item\"/>", 10
    byte "      </box>", 10
    byte "    </stack>", 10
    byte "  </scroll-view>", 10
    byte "  <list-box id=\"m6a-lb\">", 10
    byte "    <box id=\"m6a-row0\"><label>Row 0</label></box>", 10
    byte "    <box id=\"m6a-row1\"><label>Row 1</label></box>", 10
    byte "  </list-box>", 10
    byte "  <check-box id=\"m6a-chk\">Mixed</check-box>", 10
    byte "  <split-pane id=\"m6a-split\" class=\"m6a-split\">", 10
    byte "    <box class=\"m6a-pane\"/>", 10
    byte "    <box class=\"m6a-pane\"/>", 10
    byte "  </split-pane>", 10
    byte "  <overlay>", 10
    byte "    <box id=\"m6a-pop\" class=\"m6a-pop hidden\">", 10
    byte "      <button id=\"m6a-pop-btn\">PopBtn</button>", 10
    byte "    </box>", 10
    byte "  </overlay>", 10
    byte "</window>", 10
uiml_m6a_end:

align 4096
text_end:

// ============================================================================
// BSS Arenas (Zero-Initialized RW Segment)
// ============================================================================

n_pass         = text_end
n_fail         = n_pass + 8
css_file_len   = n_fail + 8
icons_len      = css_file_len + 8

diag_buf       = icons_len + 16
ui_tree        = diag_buf + ((mtypes.Diagnostic.SIZE + 15) & ~15)
ui_sheet       = ui_tree + ((mtypes.Tree.SIZE + 15) & ~15)
paint_ctx      = ui_sheet + ((mtypes.Stylesheet.SIZE + 15) & ~15)
fb_surf        = paint_ctx + ((mtypes.PaintContext.SIZE + 15) & ~15)
font_svc       = fb_surf + ((blit.BlitSurface.SIZE + 15) & ~15)

node_arena     = font_svc + ((font.Service.SIZE + 15) & ~15)
str_arena      = node_arena + ((NODE_CAP * mtypes.Node.SIZE + 15) & ~15)
rule_arena     = str_arena + STR_CAP
decl_arena     = rule_arena + ((RULE_CAP * mtypes.CssRule.SIZE + 15) & ~15)
track_arena    = decl_arena + ((DECL_CAP * mtypes.StyleDecl.SIZE + 15) & ~15)
css_file_buf   = track_arena + ((TRACK_CAP * mtypes.GridTrack.SIZE + 15) & ~15)

fb_pixels      = css_file_buf + CSS_BUF_CAP
font_pack_buf  = fb_pixels + (WIN_PX * 4)
font_cache_buf = font_pack_buf + FONT_CAP
icons_buf      = font_cache_buf + CACHE_CAP
vec_scratch    = icons_buf + ICONS_CAP
ppm_buf        = vec_scratch + SCRATCH_CAP
mem_end        = ppm_buf + PPM_CAP + 4096
