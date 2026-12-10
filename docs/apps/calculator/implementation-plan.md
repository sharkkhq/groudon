# Calculator — Idiomatic Ruby / Emerald Implementation Plan

> **Target Artifact:** `/apps/Calculator.app` (`user/apps/calculator/{app.toml,view.uiml,style.css,main.lua,icon.vex}`)
> **Authoritative Specs:** `docs/apps/calculator/functionality-spec.md`, `docs/apps/calculator/design-spec.md`, `docs/spec/15-milotic-uiml-and-css.md`, `AGENTS.md`
> **Architecture:** Zero-capability (`permissions = []`) Kahlua 5.5 + Milotic UIML + Scoped CSS bundle hosted on shared RO `milotic.exe`, running in its own isolated `Proc` / `VmSpace` / `Job` with only the 4 standard graphical handle slots (`HANDLE_WINDOW`, `HANDLE_FONTS`, `HANDLE_ICONS`, `HANDLE_BUNDLE`).

---

## 1. Delta Audit: Current `user/apps/calculator/` vs. Target Spec

The current implementation in `user/apps/calculator/` was built as a pocket-calculator state machine (`current_input` + `tokens[]`) with a vertically stacked programmer/history layout. Below is the concrete delta against elementary OS 8 Calculator's true design & functionality specifications:

| Area | Current Implementation (`user/apps/calculator/`) | Target Clean-Room Spec (elementary OS 8 + Emerald) | Delta Action |
| :--- | :--- | :--- | :--- |
| **Manifest (`app.toml`)** | `permissions = []`, summary references "programmer mode" | `permissions = []` (zero extra capabilities), concise Pantheon summary | Update `summary` text; keep `permissions = []` |
| **Window Chrome** | `width="312" height="488"`, resizable (shows Maximize button), centered `<mode-buttons items="Basic\|Extended">` in raised `<header-bar>` | Non-resizable (`resizable="false"` → Close-left **only**), `<header-bar class="flat">` with empty `<box slot="center"/>` (hides visible title while preserving logical `"Calculator"`), trailing `document-open-recent-symbolic` History button (initially disabled) + `view-sidebar-end-symbolic` Extended toggle button | Replace `<header-bar>` markup; use programmatic resize `290 ↔ 574 pt` on Extended toggle |
| **Expression Display** | Non-editable `<label id="result-display">` + `<label id="expr-display">` + inline `Copy` / `Clear Tape` buttons | Single right-aligned editable `<text-field id="expr-entry">` spanning Basic Row 0 (`278 × 43 pt`, `20pt`), live `/`→`÷`, `*`→`×`, `,`→`.` normalization, caret & selection editing, `Ctrl+C`/`Ctrl+V`/`Ctrl+X`/`Ctrl+A`/`Ctrl+Z`, auto-focused at launch & after every key click | Replace readout labels with `<text-field>`; remove `Copy`/`Clear Tape` meta buttons |
| **Error Feedback** | Overwrites result label with `"Error"` and blocks input until clear | Full-width Warning InfoBar (`#error-bar`, hidden by default) between HeaderBar and keypad; preserves user's expression untouched for cursor editing; auto-dismisses on any edit, `C`/`Esc`, or valid `=` | Add `#error-bar` `<box class="info-bar warning hidden">` with `dialog-warning-symbolic` + message `<label>` |
| **Basic Keypad** | 4×5 grid with fake `±` key at Row 1 Col 1, ASCII `←` at Row 5 Col 2, muted grey `C`, colored `.key-op` operators, `min-height: 34pt` | Exact 4×5 grid of uniform **`65 × 43 pt`** neutral keycaps (`gap: 6pt`): Row 1 = **`C`** (`.destructive`, Strawberry Red), **`edit-clear-symbolic`** (raised standard keycap, NOT flat), **`%`**, **`÷`**; Rows 2–4 = digits + `×`/`−`/`+` (neutral surface, `17pt` h3 scale); Row 5 = **`0`**, **`.`**, **`ANS`** (initially disabled), **`=`** (`.suggested`, `20pt` h2 scale). **No `±` key.** | Rewrite Basic `<grid>` & CSS rules to exact 1:1 monochrome-first keycap tokens |
| **Extended Panel** | Stacked vertically *above* Basic keypad (cramps window height!), only 8 sci buttons (`sin`, `cos`, `tan`, `pi`, `sqrt`, `x²`, `ln`, `1/x`) + 3-row HEX/BIN/OCT box | Side-by-side 4×6 grid (`278 × 288 pt`) immediately to the **right** of Basic (`6pt` gap), homogeneous `65 × 43 pt` cells aligned row-for-row with Basic Rows 0–5: **Col 0** Memory/Totals (`MS`, `MR`, `M+`, `M−`, `MC`, `GT`), **Cols 1–3** `(`, `)`, `log₁₀` / `xʸ`, `√`, `ln` / `sin`, `sinh`, `sin⁻¹` / `cos`, `cosh`, `cos⁻¹` / `tan`, `tanh`, `tan⁻¹` / `π`, `e`, `x⁻¹`. Optional compact 1-line HEX/OCT/BIN strip cleanly below both grids in Extended mode only (`+30 pt`) | Move Extended panel to right side of horizontal `<box>`; add full 24-button scientific + memory grid & optional 1-row base readout |
| **History UI** | Permanent 46pt strip at top of window; single-string buttons inserting result only | Hidden behind HeaderBar History icon button (disabled until ≥ 1 calculation); opens framed overlay sheet inside `<overlay>` with caption, 2-column scrollable tape (newest-first, live-updating), `Value to insert:` `<radio-button>` (`Expression` / `Result` default), `Clear History` (`.destructive`), `Close`, and `Insert` (`.suggested`) | Replace permanent tape with toggleable `#history-sheet` inside `<overlay>` |
| **Math Engine (`main.lua`)** | 2-pass flat token evaluator (`+ - * /` + parens only); immediate-mode unary buttons; no `%` operator, no `^`, no `E`, no `mod`, no implicit mult, no `asin`/`acos`/`atan`/`sinh`/`cosh`/`tanh`/`log10`/`exp`; no thousands separators; `format_num` uses `tostring(v)` | Full 4-stage pipeline (**Preprocess → Lexer → Shunting-Yard → Postfix RPN Eval + Fixed-9 Formatter**): 5 precedence levels (`%` > `E` > right-assoc `^` > `*`/`×`/`/`/`÷`/`mod` > `+`/`-`/`−`), implicit multiplication (`2(3+4)`, `2π`, `(2+3)(4+5)`), literal & group unary negation (`-.25^2 = 0.0625`, `-(2+3) = -5`, `-pi`), all 14 math functions in pure Kahlua-safe Lua, DBL_EPSILON near-zero clamp, exact 9-decimal rounding + thousands grouping, `ANS`, `MS`/`MR`/`M+`/`M−`/`MC`, `GT`, `Ctrl+Z` undo | Clean-room rewrite of `main.lua` evaluator, formatter, and controller |

---

## 2. Scoped Engine & Asset Prerequisites (Grounded in Codebase Audit)

Auditing `user/lib/milotic/`, `user/milotic/runner_core.hydro`, `user/lib/emerald/protocol.asm`, `assets/emerald/icons/`, and `tools/mkfonts.py` identified **5 small, surgical, reusable platform gaps** that directly affect Calculator fidelity (and benefit every Milotic app):

### P1. Programmatic Window Size Change (`Basic 290pt ↔ Extended 574pt` + InfoBar height)
- **Current state:** `protocol.asm` has `MSG_OPEN` and interactive pointer `MSG_BEGIN_RESIZE`, but no client-initiated programmatic resize message. Without it, a non-resizable `290pt` window cannot expand to `574pt` when Extended mode opens (forcing either permanent empty space or clipping).
- **Idiomatic fix (small, reusable):**
  1. `user/lib/emerald/protocol.asm`: Add `MSG_SET_SIZE = 15` (`Header` with `aux = (width & 0xFFFF) | ((height & 0xFFFF) << 16)` — zero new wire struct needed!).
  2. `user/emerald/porygon/porygon.asm`: Handle `MSG_SET_SIZE` (~25 lines): unpack `(w, h)`, clamp to `[160..display_w]` × `[120..display_h]` and keep top-left within screen bounds, update `win_w`/`win_h`, emit `EVENT_CONFIGURED`. Milotic's existing `apply_configure` + deferred-free RO-VMO pool swap resizes with zero flicker.
  3. `user/milotic/runner_core.hydro` + `user/milotic/milotic.asm`: Add `NAT_UI_SET_WINDOW_SIZE` → Kahlua `ui_set_window_size(w, h)`.

### P2. UTF-8 Fidelity & Right-Aligned `<text-field>` in Milotic
- **Current state (verified in source):**
  - `user/lib/milotic/render.hydro:1173–1192`: `TextField` ignores `st.text_align == TEXT_END` (always draws text, selection highlight, and caret left-aligned from `tx`).
  - `user/lib/milotic/milotic.hydro:1076`: `text_replace_range` filters bytes with `ch >= 32 and ch < 127`, stripping UTF-8 characters (`×`, `÷`, `−`, `π`, `√`).
  - `user/milotic/runner_core.hydro:978`: `buf_append_lua_escaped` strips bytes `>= 127` when passing `EVENT_INPUT`, `EVENT_SUBMIT`, and `on_clipboard_data` strings to Kahlua!
- **Idiomatic fix:**
  1. `runner_core.hydro:978`: Allow UTF-8 continuation/lead bytes (`c >= 128`) in `buf_append_lua_escaped` (while keeping `"` and `\` escaped and control bytes `< 32` filtered).
  2. `milotic.hydro`: Allow `ch >= 128` in `text_replace_range`, and step `Left`/`Right`/`Backspace`/`Delete` across whole UTF-8 codepoints (skip continuation bytes `(b & 0xC0) == 0x80`).
  3. `render.hydro`: When `st.text_align == types.TEXT_END` on `TextField`, compute `total_w_px` and set `base_x = tx + tw - total_w_px` when `total_w_px <= tw` (falling back to right-anchored horizontal scroll when `total_w_px > tw`), aligning text, selection rect, and caret cleanly to the right edge.
  4. `types.hydro:1638`: In `set_text_value`, place `n.caret_pos = n.value.len` (end of string) so `=`, `C`, `GT`, and `Ctrl+Z` leave the caret at the end ready for chaining.

### P3. Caret-Aware Text Editing Bindings for Kahlua (`runner_core.hydro` + `milotic.asm`)
- **Why:** Keypad buttons (`0`–`9`, `×`, `ANS`, `MR`, History Insert), function wrapping (`sin` wrapping selected `2+3` → `sin(2+3)`), and on-screen Backspace (`edit-clear-symbolic`) must respect the live caret & selection inside `<text-field>` without byte-offset drift between Lua and Milotic.
- **Minimal 3-binding addition (reusable across all text apps):**
  - `ui_text_insert(id, str)` — replaces active selection or inserts UTF-8 `str` at caret, advances caret past `str`, focuses `id`, returns updated full value string.
  - `ui_text_wrap(id, prefix, suffix)` — if selection `[lo, hi)` is non-empty, replaces it with `prefix .. sel .. suffix` (caret after `suffix`); otherwise inserts `prefix` at caret; focuses `id`; returns updated full value string.
  - `ui_text_backspace(id)` — deletes active selection or the single UTF-8 codepoint preceding caret; focuses `id`; returns updated full value string.
  - *(Note: `ui_set_value(id, str)` + `ui_focus(id)` already exist for whole-expression replacement on `=`, `C`, `GT`, `x⁻¹`, and `Ctrl+Z`.)*

### P4. Missing Symbolic Icon (`view-sidebar-end-symbolic`)
- **Verified in `assets/emerald/icons/`:**
  - `document-open-recent-symbolic` ✅ present
  - `edit-clear-symbolic` ✅ present
  - `dialog-warning-symbolic` ✅ present
  - `view-sidebar-end-symbolic` ❌ missing (only `pane-show-symbolic` / `pane-hide-symbolic` exist).
- **Idiomatic fix:** Add `assets/emerald/icons/src/symbolic/view-sidebar-end-symbolic.vex` (16×16 Pantheon-matched rounded frame with 25%-opacity right pane, matching upstream elementary OS 8) and rebuild `icons.vpk` via `tools/mkicons.py`.

### P5. Math Glyphs in `fonts.glyf` (`tools/mkfonts.py`)
- **Verified in `tools/mkfonts.py:41–55`:** `×` (U+00D7), `÷` (U+00F7), `¹` (U+00B9), `²` (U+00B2), and `−` (U+2212) are **already present**.
- **Missing 6 codepoints:** `π` (`0x03C0`), `√` (`0x221A`), superscript `⁻` (`0x207B`), superscript `ʸ` (`0x02B8`), subscripts `₀` (`0x2080`) & `₁` (`0x2081`).
- **Idiomatic fix:** Append `[0x02B8, 0x03C0, 0x207B, 0x2080, 0x2081, 0x221A]` to `extras` in `tools/mkfonts.py` and rebuild `assets/emerald/fonts/fonts.glyf` (verify Inter Static TTF contains all 6; if `ʸ` is absent in Inter, fall back label on that single keycap to `x^y` while keeping `π`, `√`, `log₁₀`, `sin⁻¹`, `cos⁻¹`, `tan⁻¹`, `x⁻¹`).

---

## 3. Exact UIML Structure (`user/apps/calculator/view.uiml`)

Strictly uses only Milotic v1 allowlisted tags (`<window>`, `<header-bar>`, `<overlay>`, `<box>`, `<grid>`, `<scroll-view>`, `<text-field>`, `<button>`, `<icon>`, `<label>`, `<radio-button>`) — **zero** Spec 15 amendments needed.

```xml
<window title="Calculator" width="290" height="338" min-width="290" min-height="338" resizable="false">
    <!-- Flat, titleless Pantheon CSD HeaderBar: Close-left only + trailing History & Extended controls -->
    <header-bar class="flat calc-header">
        <box slot="center" class="header-spacer"/>
        <button id="btn-history" slot="end" class="flat header-icon-btn"
                icon="document-open-recent-symbolic" disabled="true"
                tooltip="History (Ctrl+H)" on-click="on_toggle_history"/>
        <button id="btn-extended" slot="end" class="flat header-icon-btn"
                icon="view-sidebar-end-symbolic"
                tooltip="Show extended functionality (Ctrl+E)" on-click="on_toggle_extended"/>
    </header-bar>

    <overlay>
        <box id="calc-shell" class="calc-shell">
            <!-- Full-width Warning InfoBar (hidden by default; auto-dismisses on edit/clear/success) -->
            <box id="error-bar" class="info-bar warning hidden">
                <icon name="dialog-warning-symbolic" size="16"/>
                <label id="error-label" class="info-bar-text"> </label>
            </box>

            <!-- Main Padded Body (6pt outer margins, 6pt gap) -->
            <box class="calc-body">
                <!-- Side-by-side Basic (278pt) + Extended (278pt, hidden initially) -->
                <box class="row keypad-row">
                    <!-- Basic 4-Column Unit (278 x 288 pt) -->
                    <box id="basic-column" class="basic-column">
                        <!-- Row 0: Editable Right-Aligned Expression Well (278 x 43 pt) -->
                        <text-field id="expr-entry" class="expr-entry"
                                    value="" on-input="on_expr_input" on-submit="on_equals"/>

                        <!-- Rows 1..5: Uniform 65 x 43 pt Basic Keypad (278 x 239 pt) -->
                        <grid id="basic-grid" columns="4" gap="6" class="calc-grid">
                            <!-- Row 1 -->
                            <button id="btn-c" class="key-btn destructive" tooltip="Clear entry (Esc)" on-click="on_clear">C</button>
                            <button id="btn-bs" class="key-btn key-icon" icon="edit-clear-symbolic" tooltip="Backspace" on-click="on_backspace"/>
                            <button id="btn-pct" class="key-btn" tooltip="Percentage (%)" on-click="on_key_pct">%</button>
                            <button id="btn-div" class="key-btn key-op" tooltip="Divide (/)" on-click="on_key_div">÷</button>
                            <!-- Row 2 -->
                            <button id="btn-7" class="key-btn" on-click="on_key_7">7</button>
                            <button id="btn-8" class="key-btn" on-click="on_key_8">8</button>
                            <button id="btn-9" class="key-btn" on-click="on_key_9">9</button>
                            <button id="btn-mul" class="key-btn key-op" tooltip="Multiply (*)" on-click="on_key_mul">×</button>
                            <!-- Row 3 -->
                            <button id="btn-4" class="key-btn" on-click="on_key_4">4</button>
                            <button id="btn-5" class="key-btn" on-click="on_key_5">5</button>
                            <button id="btn-6" class="key-btn" on-click="on_key_6">6</button>
                            <button id="btn-sub" class="key-btn key-op" tooltip="Subtract (-)" on-click="on_key_sub">−</button>
                            <!-- Row 4 -->
                            <button id="btn-1" class="key-btn" on-click="on_key_1">1</button>
                            <button id="btn-2" class="key-btn" on-click="on_key_2">2</button>
                            <button id="btn-3" class="key-btn" on-click="on_key_3">3</button>
                            <button id="btn-add" class="key-btn key-op" tooltip="Add (+)" on-click="on_key_add">+</button>
                            <!-- Row 5 -->
                            <button id="btn-0" class="key-btn" on-click="on_key_0">0</button>
                            <button id="btn-dot" class="key-btn" on-click="on_key_dot">.</button>
                            <button id="btn-ans" class="key-btn" disabled="true" tooltip="Insert last result" on-click="on_key_ans">ANS</button>
                            <button id="btn-eq" class="key-btn suggested key-eq" tooltip="Calculate Result (Enter)" on-click="on_equals">=</button>
                        </grid>
                    </box>

                    <!-- Extended 4x6 Scientific & Memory Grid (278 x 288 pt, aligned Row 0..5 with Basic) -->
                    <grid id="extended-grid" columns="4" gap="6" class="calc-grid extended-grid hidden">
                        <!-- Row 0 -->
                        <button id="btn-ms" class="key-btn" tooltip="Set memory value" on-click="on_mem_store">MS</button>
                        <button id="btn-lparen" class="key-btn" tooltip="Start Group" on-click="on_key_lparen">(</button>
                        <button id="btn-rparen" class="key-btn" tooltip="End Group" on-click="on_key_rparen">)</button>
                        <button id="btn-log10" class="key-btn" tooltip="Logarithm Base 10" on-click="on_fn_log10">log₁₀</button>
                        <!-- Row 1 -->
                        <button id="btn-mr" class="key-btn" disabled="true" tooltip="Recall value from memory" on-click="on_mem_recall">MR</button>
                        <button id="btn-pow" class="key-btn" tooltip="Exponent (^)" on-click="on_key_pow">xʸ</button>
                        <button id="btn-sqrt" class="key-btn" tooltip="Root" on-click="on_fn_sqrt">√</button>
                        <button id="btn-ln" class="key-btn" tooltip="Natural Logarithm" on-click="on_fn_ln">ln</button>
                        <!-- Row 2 -->
                        <button id="btn-mplus" class="key-btn" tooltip="Add to stored value" on-click="on_mem_add">M+</button>
                        <button id="btn-sin" class="key-btn" tooltip="Sine (radians)" on-click="on_fn_sin">sin</button>
                        <button id="btn-sinh" class="key-btn" tooltip="Hyperbolic Sine" on-click="on_fn_sinh">sinh</button>
                        <button id="btn-asin" class="key-btn" tooltip="Inverse Sine" on-click="on_fn_asin">sin⁻¹</button>
                        <!-- Row 3 -->
                        <button id="btn-mminus" class="key-btn" tooltip="Subtract from stored value" on-click="on_mem_sub">M−</button>
                        <button id="btn-cos" class="key-btn" tooltip="Cosine (radians)" on-click="on_fn_cos">cos</button>
                        <button id="btn-cosh" class="key-btn" tooltip="Hyperbolic Cosine" on-click="on_fn_cosh">cosh</button>
                        <button id="btn-acos" class="key-btn" tooltip="Inverse Cosine" on-click="on_fn_acos">cos⁻¹</button>
                        <!-- Row 4 -->
                        <button id="btn-mc" class="key-btn" disabled="true" tooltip="Clear memory" on-click="on_mem_clear">MC</button>
                        <button id="btn-tan" class="key-btn" tooltip="Tangent (radians)" on-click="on_fn_tan">tan</button>
                        <button id="btn-tanh" class="key-btn" tooltip="Hyperbolic Tangent" on-click="on_fn_tanh">tanh</button>
                        <button id="btn-atan" class="key-btn" tooltip="Inverse Tangent" on-click="on_fn_atan">tan⁻¹</button>
                        <!-- Row 5 -->
                        <button id="btn-gt" class="key-btn" disabled="true" tooltip="Grand Total" on-click="on_grand_total">GT</button>
                        <button id="btn-pi" class="key-btn" tooltip="Pi" on-click="on_key_pi">π</button>
                        <button id="btn-e" class="key-btn" tooltip="Euler's Number" on-click="on_key_e">e</button>
                        <button id="btn-inv" class="key-btn" tooltip="Reciprocal (1/x)" on-click="on_fn_reciprocal">x⁻¹</button>
                    </grid>
                </box>

                <!-- Optional Compact Single-Line Programmer Readout (Extended Mode ONLY, 24pt tall) -->
                <box id="base-strip" class="row base-strip hidden">
                    <label class="base-tag monospace">HEX</label>
                    <label id="base-hex" class="base-val monospace">0x0</label>
                    <label class="base-tag monospace">OCT</label>
                    <label id="base-oct" class="base-val monospace">0o0</label>
                    <label class="base-tag monospace">BIN</label>
                    <label id="base-bin" class="base-val monospace">0b0</label>
                </box>
            </box>
        </box>

        <!-- Floating History Sheet inside <overlay> (278 x 268 pt; opens below HeaderBar) -->
        <box id="history-sheet" class="history-sheet hidden">
            <label class="history-caption">Insert a previous expression or result into the current calculation.</label>
            <scroll-view id="history-scroll" class="history-frame">
                <list-box id="history-list" class="history-list"/>
            </scroll-view>
            <box class="row history-mode-row">
                <label class="history-mode-label">Value to insert:</label>
                <radio-button id="radio-expr" group="hist-insert" checked="false" on-toggle="on_hist_mode_expr">Expression</radio-button>
                <radio-button id="radio-res" group="hist-insert" checked="true" on-toggle="on_hist_mode_res">Result</radio-button>
            </box>
            <box class="row between history-actions">
                <button id="btn-hist-clear" class="destructive" on-click="on_history_clear">Clear History</button>
                <box class="row tight">
                    <button id="btn-hist-close" on-click="on_history_close">Close</button>
                    <button id="btn-hist-insert" class="suggested" on-click="on_history_insert">Insert</button>
                </box>
            </box>
        </box>
    </overlay>
</window>
```

---

## 4. Exact Window Geometry & Non-Clipping Proof

Every logical dimension is derived deterministically from Milotic's `border-box` layout math (`docs/spec/15-milotic-uiml-and-css.md` §5):

| Mode / State | Horizontal Breakdown (`pt`) | Exact Width | Vertical Breakdown (`pt`) | Exact Height | Margin / Clipping Check |
| :--- | :--- | :---: | :--- | :---: | :--- |
| **Basic (default)** | `6` (L pad) + `278` (`4×65 + 3×6`) + `6` (R pad) | **`290 pt`** | `38` (flat HeaderBar) + `6` (T pad) + `43` (Entry) + `6` (gap) + `239` (`5×43 + 4×6`) + `6` (B pad) | **`338 pt`** | Exact 0pt overflow; all 20 Basic keys are `65 × 43 pt` |
| **Basic + Error InfoBar** | Same (`290 pt`; InfoBar spans full `290 pt`) | **`290 pt`** | `338` + `34` (Warning InfoBar) | **`372 pt`** | InfoBar adds `+34 pt` via `ui_set_window_size(290, 372)`; keypad never compresses |
| **Extended (pure 6-row)** | `6` + `278` (Basic) + `6` (inter-grid gap) + `278` (Extended) + `6` | **`574 pt`** | `38` + `6` + `288` (`6×43 + 5×6`) + `6` | **`338 pt`** | Row 0 (`MS`, `(`, `)`, `log₁₀`) aligns **0px offset** with Row 0 (`expr-entry`); Row 5 (`GT`, `π`, `e`, `x⁻¹`) aligns **0px offset** with Row 5 (`0`, `.`, `ANS`, `=`) |
| **Extended + Base Strip** | `574 pt` (`base-strip` width = `562 pt`: `HEX`/`OCT`/`BIN` in 1 compact row) | **`574 pt`** | `338` + `6` (gap) + `24` (`base-strip`) | **`368 pt`** | Base strip sits strictly *below* the aligned 6-row grid; `0px` distortion to rows 0–5 |
| **Extended + Error InfoBar** | `574 pt` | **`574 pt`** | `368` + `34` (or `338 + 34 = 372`) | **`402 pt`** *(or `372 pt`)* | Zero clipping; `ui_set_window_size` keeps height exact |
| **History Overlay Sheet** | Width `278 pt` (Basic) or `320 pt` (Extended), centered horizontally in `<overlay>` | `278 pt` | `margin-top: 6pt`, `padding: 10pt`, caption `32pt` + list `128pt` + radios `24pt` + buttons `30pt` + `3×8pt` gaps = **`258 pt`** | `258 pt` ≤ `300 pt` body | Fits inside `338 pt` window (`300 pt` below `38 pt` HeaderBar) with `36 pt` spare clearance! |

**CSS Discipline (`user/apps/calculator/style.css`, 100% Spec 15 compliant):**
- Only single-compound and direct-child (`>`) selectors; only allowlisted properties (`display`, `direction`, `gap`, `align`, `justify`, `grow`, `shrink`, `grid-columns`, `width`/`height`/`min-*`/`max-*`, `padding`, `margin`, `overflow`, `background`, `color`, `border`, `border-radius`, `inner-highlight`, `shadow`, `opacity`, `font-family`, `font-size`, `font-weight`, `text-align`, `text-overflow`, `cursor`).
- Semantic tokens only (`@window-bg`, `@view-bg`, `@sidebar-bg`, `@border-subtle`, `@border-strong`, `@inner-highlight`, `@shadow-subtle`, `@shadow-elevated`, `@text-primary`, `@text-secondary`, `@text-disabled`, `@accent-100`..`@accent-900`, `@hover-tint`, `@active-tint`, `@destructive`) so Light/Dark mode and all 8 Aqua accents stay 1:1 automatically.
- Keycap styling:
  - `.calc-header`: `height: 38pt; min-height: 38pt; padding: 0pt 6pt;`
  - `.header-icon-btn`: `width: 28pt; height: 28pt; min-height: 28pt; padding: 4pt; border-radius: 14pt;` (and `.header-icon-btn.toggled` shows recessed `@active-tint` pill when Extended is open).
  - `.expr-entry`: `height: 43pt; min-height: 43pt; padding: 4pt 10pt; font-size: 20pt; font-weight: regular; text-align: end; border-radius: 4pt;`
  - `.key-btn`: `width: 65pt; height: 43pt; min-height: 43pt; padding: 0pt 4pt; font-size: 13pt; font-weight: medium; border-radius: 4pt;` (inherits system.css raised neutral keycap chrome — **including** `#btn-bs` Backspace!).
  - `.key-op`: `font-size: 17pt; font-weight: regular;` (**NO** accent color — monochrome-first parity!).
  - `.key-eq`: `font-size: 20pt; font-weight: semibold;` (combined with `suggested` class).
  - `.info-bar.warning`: `min-height: 34pt; padding: 6pt 10pt; gap: 8pt; direction: row; align: center; background: #FFF394; border-bottom: 1pt rgba(173, 95, 0, 0.25); color: #3D2800;` (plus `.info-bar.warning.dark` toggled from `on_appearance_changed(theme, ...)` for Dark theme Banana 900 wash `#4A3912` + `#FFE16B` text!).

---

## 5. Pure Kahlua 5.5 Math Engine & Controller Design (`user/apps/calculator/main.lua`)

Because Kahlua's freestanding `math` library exposes **only** `abs`, `min`, `max`, `floor`, `ceil`, and Kahlua's built-in `^` (`OP_POW`) truncates exponents to `i64` (verified in `user/kahlua/kahlua/kahlua_vm.hydro:539–551`), `main.lua` owns a self-contained, fuel-safe, IEEE-754 binary64 math & evaluation module:

### 5.1 Pure-Lua Binary64 Math Core (14 Tokens / 13 Ops + `pow` + `fmod`)
1. **Constants:** `PI = 3.1415926535897932`, `TWO_PI = 6.2831853071795864`, `HALF_PI = 1.5707963267948966`, `E_CONST = 2.7182818284590452`, `LN2 = 0.6931471805599453`, `LN10 = 2.3025850929940457`, `DBL_EPS = 2.220446049250313e-16`.
2. **Core primitives (all checking domain & overflow cleanly):**
   - `calc_sqrt(x)`: `x < 0` → domain error; Newton-Raphson seeded by binary-exponent halving (32 iterations → full 53-bit precision).
   - `calc_exp(x)`: `x > 709.78` → overflow error (`"Result is too large."`); `x < -745` → `0`; range reduce `k = floor(x / LN2 + 0.5)`, `r = x - k * LN2`, 16-term Taylor for `exp(r)` × `2^k`.
   - `calc_ln(x)`: `x <= 0` → domain error; scale `m ∈ [√0.5, √2]` tracking `2^k`, 18-term `atanh` series `2*(t + t^3/3 + ...)` + `k * LN2`.
   - `calc_log10(x)`: `calc_ln(x) / LN10`.
   - `calc_pow(a, b)`:
     - Integer exponent fast-path (`b == math.floor(b) and math.abs(b) <= 1024`): binary exponentiation (handles negative bases cleanly: `(-0.25)^2 = 0.0625`, `(-2)^3 = -8`, `0^0 = 1`; `a == 0 and b < 0` → `"Cannot divide by zero."`).
     - Fractional exponent path: `a < 0` → `"Math domain error."`; `a == 0` → `b > 0 and 0 or div0`; else `calc_exp(b * calc_ln(a))`.
   - `calc_fmod(a, b)`: `b == 0` → `"Cannot divide by zero."`; `q = a / b`; `q = (q >= 0) and math.floor(q) or math.ceil(q)`; return `a - q * b`.
   - `calc_sin(x)`, `calc_cos(x)`, `calc_tan(x)`: radians, range-reduced to `[-π, π]`, 14-term Taylor series; `tan` checks `|cos(x)| < 1e-14` → domain error.
   - `calc_sinh(x)`, `calc_cosh(x)`, `calc_tanh(x)`: via `calc_exp` (`|x| > 710` → overflow for `sinh`/`cosh`; `|x| > 20` → `±1` for `tanh`).
   - `calc_atan(x)`: odd symmetry + reciprocal reduction (`|x| > 1` → `HALF_PI - atan(1/x)`) + two half-angle reductions `t = x / (1 + sqrt(1 + x^2))` (`|t| < 0.27`) + 14-term alternating series (`< 1e-15` error).
   - `calc_asin(x)`: `|x| > 1` → domain error; `|x| == 1` → `±HALF_PI`; else `calc_atan(x / calc_sqrt(1 - x * x))`.
   - `calc_acos(x)`: `|x| > 1` → domain error; `HALF_PI - calc_asin(x)`.
   - `clamp_eps(d)`: checks `d ~= d` (domain) and `d == 1/0 or d == -1/0` (overflow); if `math.abs(d) < DBL_EPS` returns `0.0`.

### 5.2 Deterministic 4-Stage Evaluation Pipeline
1. **Stage 1 — Preprocess:** Strip ASCII spaces (`" "`) and thousands separator (`","` in `en_US`); validate non-empty.
2. **Stage 2 — UTF-8 Lexer + Unary Classification + Implicit Multiplication:**
   - Recognizes multi-byte UTF-8 tokens (`×` `\xC3\x97`, `÷` `\xC3\xB7`, `−` `\xE2\x88\x92`, `π` `\xCF\x80`, `√` `\xE2\x88\x9A`) alongside ASCII (`+`, `-`, `*`, `/`, `^`, `%`, `(`, `)`).
   - **Numeric literals:** Supports leading decimal (`.13` → `0.13`); rejects bare `.` or multi-decimal `1.2.3` with `"Invalid number format."`.
   - **Case-sensitive maximal-munch identifiers:**
     - Operators: `mod`, `E`
     - Functions (14 tokens): `sin`, `cos`, `tan`, `sinh`, `cosh`, `tanh`, `asin`, `acos`, `atan`, `log`, `ln`, `exp`, `sqrt`, `√`
     - Constants: `pi`, `π`, `e`
     - Anything else → `"'<id>' is invalid."`; unknown symbol → `"'<ch>' is unknown."`.
   - **Unary minus (`-` / `−`):** Classified unary after `start`, `(` , any `FUNCTION`, or any `OPERATOR` except `%`.
     - If immediately followed by a `NUMBER` literal: fuse sign directly into the number (preserving tested upstream `-.25^2 = 0.0625`, `3456^-0.5`, `14E-2`, `-.2 - -.2 = 0`).
     - If followed by `CONSTANT`, `FUNCTION`, `(`, or another unary `-`: emit unary `NEG` operator (so `-pi = -3.141592654`, `-(2+3) = -5`, `-sin(pi/2) = -1`, `--5 = 5` all work!).
   - **Implicit `*` insertion:** Auto-insert `*` between `prev ∈ { NUMBER, CONSTANT, P_RIGHT, OP("%") }` and `next ∈ { NUMBER, CONSTANT, FUNCTION, P_LEFT }`.
   - **Parenthesis balance & empty `()` check:** Track depth; `< 0` or `~= 0` at EOF → `"Mismatched parenthesis."`; `()` → `"Malformed expression."`.
3. **Stage 3 — Shunting-Yard (5 Operator Precedence Levels + Prefix Functions):**
   - Precedence table:
     - **6 (prefix unary):** `FUNCTION` (`sin`, `√`, …) and unary `NEG` (right-assoc; binds tightly to primary/power so `√423 = 20.566963801`, `√4 + 1 = 3`, `sin(0.123)^2` works cleanly via `sin(0.123)` group before `^`).
     - **5 (postfix, left-assoc):** `%` (`x / 100.0`).
     - **4 (infix, right-assoc):** `E` (`a * 10^b`).
     - **3 (infix, right-assoc):** `^` (`calc_pow(a, b)`).
     - **2 (infix, left-assoc):** `*`/`×`, `/`/`÷`, `mod`.
     - **1 (infix, left-assoc):** `+`, `-`/`−`.
4. **Stage 4 — RPN Evaluation & Fixed-9 Locale Formatter:**
   - Stack underflow or final stack depth `~= 1` → `"Malformed expression."`.
   - Division/mod by zero → `"Cannot divide by zero."`; NaN/invalid domain → `"Math domain error."`; Inf → `"Result is too large."`.
   - **`format_number(v)`** (shared identically by `=`, `MR`, and `GT`):
     - Normalize `-0.0 → 0`, reject non-finite; compute `neg = v < 0`, `av = abs(v)`.
     - If `av >= 1e15`, fallback to clean scientific string; otherwise split `int_part = floor(av)` and `frac_scaled = floor((av - int_part) * 1000000000 + 0.5)` with carry (`if frac_scaled >= 1000000000 then int_part = int_part + 1; frac_scaled = 0 end`).
     - Format `frac_scaled` as 9-digit zero-padded string, strip trailing `'0'`s, omit `.` if empty.
     - Insert thousands separator `,` every 3 digits from right on `int_part`; prepend `-` if `neg` and result `~= "0"`.

### 5.3 Interactive Controller, Memory, Grand Total, History & Shortcuts
- **Real-time `on_expr_input(val)` normalization:**
  - Dismisses `#error-bar` immediately (and resizes window height back if it was showing).
  - If `val` contains `=` (from typing `=` directly in `<text-field>`): strips `=` and invokes `on_equals()` immediately!
  - Normalizes `*` → `×`, `/` → `÷`, `,` → `.` (for single-char typing; preserves pasted multi-char strings or normalizes safely) and refreshes compact HEX/OCT/BIN strip in Extended mode.
- **Evaluation lifecycle (`on_equals()`):**
  - Empty entry → hide error bar, focus `#expr-entry`, no-op.
  - Error → reveal `#error-bar` with message, grow window height `+34pt`, keep expression & caret intact, do NOT push history.
  - Success → if `formatted ~= raw_expr`, prepend `{ expr = raw_expr, result = formatted, value = num }` to `history` (bounded at 64 entries), enable `#btn-history`, `#btn-ans`, `#btn-gt`, live-rebuild `#history-list` if open; set `#expr-entry` to `formatted` (caret at end), hide error bar, update base strip.
- **Function keys & Reciprocal:**
  - `sin`, `cos`, `tan`, `sinh`, `cosh`, `tanh`, `asin`, `acos`, `atan`, `log`, `ln`, `√`: call `ui_text_wrap("expr-entry", fn_tok .. "(", ")")` when selection active, or `ui_text_insert("expr-entry", fn_tok)` when unselected (handled atomically by `ui_text_wrap`).
  - `x⁻¹`: wraps entire current entry `T` as `"1/(" .. T .. ")"` and calls `on_equals()`.
- **Memory Register (`MS`, `MR`, `M+`, `M−`, `MC`) & `GT`:**
  - `MS`: silently evaluate entry (entry text & history unchanged); on success store `memory_val`, set `has_memory = true`, enable `MR` & `MC`; on error show `#error-bar`.
  - `MR`: `ui_text_insert("expr-entry", format_number(memory_val))`.
  - `M+` / `M−`: silently evaluate entry, add/subtract into `memory_val`, enable `MR` & `MC` (clean-room refinement).
  - `MC`: reset `memory_val = 0`, `has_memory = false`, disable `MR` & `MC`.
  - `GT`: clear error bar, sum `item.value` across all `history` entries, `ui_set_value("expr-entry", format_number(sum))`, focus entry (does NOT append to history).
- **History Sheet:**
  - Reverse-chronological rows (`#history-list` inside `<scroll-view>`), each row a 2-column `<box>` (`expr` left-aligned `grow: 1`, `result` right-aligned) supporting click-to-select (`:checked`) and double-click-to-insert.
  - Radio toggle `Expression` vs `Result` (default `Result`).
  - `Insert`: calls `ui_text_insert("expr-entry", chosen_str)`, closes sheet, focuses `#expr-entry`.
  - `Clear History`: clears `history`, disables `#btn-history`, `#btn-ans`, `#btn-gt`, closes sheet, focuses `#expr-entry`.
- **Keyboard Accelerators (`on_key(key, mods)`):**
  - `Escape`: if History sheet is open, close it; otherwise `on_clear()`.
  - `Ctrl+Z`: pop newest item from `history`, restore `item.expr` into `#expr-entry`, disable `History`/`ANS`/`GT` if `history` becomes empty, refresh History sheet if open.
  - `Ctrl+E`: toggle Extended mode.
  - `Ctrl+H`: toggle History sheet (when history non-empty).
  - `Ctrl+Q`: `ui_close()`.
  - `Ctrl+C` / `Ctrl+V` / `Ctrl+X` / `Ctrl+A`: handled natively by focused `<text-field>` (with `Ctrl+C` copying entire entry when nothing is selected — already implemented in `milotic.hydro:1833–1842`!).

---

## 6. Execution Phases (Ordered Implementation Steps)

1. **Step 1 — Engine & Asset Prerequisites (Minimal, Cross-Arch):**
   - Add `MSG_SET_SIZE` (`protocol.asm` → `porygon.asm` → `runner_core.hydro` / `milotic.asm`).
   - Fix UTF-8 passthrough (`runner_core.hydro:978`, `milotic.hydro:1076`), UTF-8 caret stepping, right-aligned `TextField` painting (`render.hydro`), and add `ui_text_insert` / `ui_text_wrap` / `ui_text_backspace`.
   - Add `view-sidebar-end-symbolic.vex` to `assets/emerald/icons/` and 6 math codepoints to `tools/mkfonts.py`; rebuild `icons.vpk` and `fonts.glyf`.
2. **Step 2 — Calculator UIML & Scoped CSS (`user/apps/calculator/{app.toml,view.uiml,style.css}`):**
   - Implement exact flat titleless HeaderBar, Warning InfoBar, `278pt` Basic 4×6 unit (`<text-field>` + 5×4 keypad), side-by-side `278pt` Extended 4×6 grid, compact Extended-only HEX/OCT/BIN strip, and floating `<overlay>` History sheet.
3. **Step 3 — Calculator Math Engine & Controller (`user/apps/calculator/main.lua`):**
   - Implement pure-Lua binary64 math library, 4-stage evaluator, fixed-9 thousands formatter, memory/GT registers, history sheet controller, real-time typing normalization, and keyboard shortcuts.
4. **Step 4 — Standalone Math Test Harness:**
   - Extract or load the pure-Lua math engine under host Lua / Kahlua host test harness to run every case in the Step 6 Math Matrix automatically.
5. **Step 5 — Build, Visual Inspection & Multi-Repo Commit Discipline:**
   - Run `make check`, `make all` (`x86_64` + `aarch64`), boot QEMU and inspect Calculator in Basic Light, Basic Dark, Extended Light, Extended Dark, Error InfoBar, and History Sheet states.
   - Commit & push inside modified `sharkkhq/*` submodules first, then update pointers in root repo.

---

## 7. Step 6 Validation Checklist

### 7.1 Math Engine Verification Matrix (All Must Pass 100%)

#### Core Arithmetic, Precedence, Scientific Notation & Percentage
- [ ] `0+0` → `"0"`
- [ ] `4.23 + 1.11` → `"5.34"`
- [ ] `.13 + .51` → `"0.64"`
- [ ] `25.123 - 234.2` → `"-209.077"`
- [ ] `89 * 56` → `"4,984"` (thousands grouping)
- [ ] `144000 / 12` → `"12,000"`
- [ ] `2 + 2 * 2.2` → `"6.4"`
- [ ] `(2 + 2) * 2.2` → `"8.8"`
- [ ] `2^5` → `"32"`
- [ ] `2^3^2` → `"512"` (right-associative `^`)
- [ ] `723 mod 5` → `"3"`
- [ ] `2%` → `"0.02"`
- [ ] `(2 + 2)% - 0.04` → `"0"`
- [ ] `10 + 5 - 10%` → `"14.9"` (pure scalar `%`, not relative)
- [ ] `10 - 10% + 5` → `"14.9"`
- [ ] `14E-2` → `"0.14"`
- [ ] `1.1E2 - 1E1` → `"100"`

#### Unary Negation & Implicit Multiplication
- [ ] `5 × -2` → `"-10"`
- [ ] `-5 * -2` → `"10"`
- [ ] `-1 / −1` → `"1"` (Unicode U+2212)
- [ ] `-1 / (−1)` → `"1"`
- [ ] `3456^-0.5 * sqrt(3456)` → `"1"` (verifies fractional `calc_pow`, NOT truncated Kahlua `OP_POW`)
- [ ] `-.25^2` → `"0.0625"` (literal negation compatibility)
- [ ] `-.25*.25` → `"-0.0625"`
- [ ] `-.2 - -.2` → `"0"`
- [ ] `2(3+4)` → `"14"`
- [ ] `(2+3)(4+5)` → `"45"`
- [ ] `2π` → `"6.283185307"`
- [ ] `-(2+3)` → `"-5"` (clean-room group negation)
- [ ] `-pi` → `"-3.141592654"` (clean-room constant negation)
- [ ] `50%(200)` → `"100"`

#### Scientific Functions (Radians), Constants & Epsilon Clamping
- [ ] `pi`, `(π)` → `"3.141592654"`
- [ ] `e` → `"2.718281828"`
- [ ] `sqrt(144)` → `"12"`
- [ ] `√423` → `"20.566963801"` (unparenthesized prefix `√`)
- [ ] `√4 + 1` → `"3"`
- [ ] `sin(pi ÷ 2)` → `"1"`
- [ ] `sin(-pi)` → `"0"` (epsilon clamp)
- [ ] `cos(90)` → `"-0.448073616"` (radians)
- [ ] `sinh(2)` → `"3.626860408"`
- [ ] `cosh(2)` → `"3.762195691"`
- [ ] `tanh(1)` → `"0.761594156"` and `tanh(100)` → `"1"` (no overflow)
- [ ] `sin(0.123)^2 + cos(0.123)^2` → `"1"`
- [ ] `tan(0.245) - sin(0.245) / cos(0.245)` → `"0"`
- [ ] `asin(0.532) + acos(0.532)` → `"1.570796327"`
- [ ] `atan(1)` → `"0.785398163"`
- [ ] `exp(ln(2.2))` → `"2.2"`
- [ ] `e^5.25 / exp(5.25)` → `"1"`
- [ ] `10^(log(2.2))` → `"2.2"`

#### Error Recovery, Memory, Grand Total, History & Interactive Flows
- [ ] `2+(2`, `(1+1`, `1+1)`, `)(` → Warning InfoBar `"Mismatched parenthesis."`, expression untouched, no history added.
- [ ] `2+f` → Warning InfoBar `"'f' is invalid."`; `2+@` → `"'@' is unknown."`.
- [ ] `1.2.3`, `.` → Warning InfoBar `"Invalid number format."`.
- [ ] `()`, `2+*3`, `2+` → Warning InfoBar `"Malformed expression."`.
- [ ] `1÷0`, `5 mod 0` → Warning InfoBar `"Cannot divide by zero."`.
- [ ] `√(-1)`, `log(0)`, `ln(-2)`, `asin(2)` → Warning InfoBar `"Math domain error."`.
- [ ] `10^400`, `exp(1000)` → Warning InfoBar `"Result is too large."`.
- [ ] Typing any character or pressing `C`/`Esc` immediately dismisses Warning InfoBar and restores compact height.
- [ ] Typing `/` inserts `÷`; typing `*` inserts `×`; typing `=` evaluates immediately.
- [ ] Selecting `2+3` inside `1+2+3` and clicking `sin` produces `1+sin(2+3)` with caret right after `)`.
- [ ] `√4` → `MS` (enables `MR`, `MC`, entry unchanged) → `C` → `MR` inserts `2` → `3` → `M+` → `C` → `MR` inserts `5` → `MC` disables `MR` & `MC`.
- [ ] Evaluate `2+3` (`5`), then `10×2` (`20`), click `GT` → entry becomes `"25"` (no new history item).
- [ ] Evaluate `2+2` (`4`), press `Ctrl+Z` → entry restores `"2+2"`, and if history is now empty, `History`, `ANS`, `GT` return to disabled.
- [ ] With `"42"` in entry and nothing selected, `Ctrl+C` copies `"42"`; `Ctrl+V` pastes at caret/selection.
- [ ] History sheet opens with newest calculation at top, `Result` radio selected by default, `Insert` splices Expression or Result at caret and closes sheet, `Clear History` empties list and disables `History`/`ANS`/`GT`.

### 7.2 Layout, Visual & Geometry Checks (Zero Clipping)
- [ ] **Window chrome:** Flat titleless `<header-bar>` blends seamlessly into `@window-bg`; Close-left **only** (no Maximize button); `document-open-recent-symbolic` disabled at startup; `view-sidebar-end-symbolic` shows active recessed pill when Extended is open.
- [ ] **Basic mode (`290 × 338 pt`):** All 20 keys (`C`, `⌫`, `%`, `÷`, `0`–`9`, `.`, `ANS`, `=`) measure `65 × 43 pt` with uniform `6pt` gaps; Backspace renders as a raised standard keycap (NOT frameless); `C` is Strawberry Red `.destructive`; `=` is System Accent `.suggested`; operators (`÷`, `×`, `−`, `+`) use neutral keycaps with `17pt` glyphs; no `±` button exists.
- [ ] **Extended mode (`574 × 338 pt` / `368 pt` with base strip):** Basic and Extended 4×6 grids sit side-by-side with `6pt` gap; Row 0 (`MS`, `(`, `)`, `log₁₀`) aligns flush top-and-bottom with the right-aligned expression `<text-field>`; Row 5 (`GT`, `π`, `e`, `x⁻¹`) aligns flush with `0`/`.`/`ANS`/`=`; zero clipped text, borders, or focus rings on perimeter buttons; compact HEX/OCT/BIN strip (if enabled) updates live without distorting the grid.
- [ ] **Error InfoBar & History Sheet:** Revealing `#error-bar` expands height cleanly (`+34pt`) with zero vertical squeeze; opening `#history-sheet` fits completely inside the window viewport with scrollable list and all 3 action buttons unclipped.
- [ ] **Light & Dark + Retina 2×:** Verify crisp rendering in both Light and Dark themes across Aqua accents and 1×/2× scaling.

### 7.3 Build, Capability & Kernel Gates
- [ ] `user/apps/calculator/app.toml` retains `permissions = []` (zero ambient authority).
- [ ] `make check` passes (`kyogre check --contracts --target sysv_x64,aapcs64`, kernel `G0`–`G5` gates green, `0` RWX pages).
- [ ] `make all` builds cleanly for both `x86_64` and `aarch64`.
- [ ] Calculator launches cleanly in QEMU under Emerald (`0%` idle CPU, zero Kahlua fuel errors).
