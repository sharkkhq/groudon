# Code.app — Idiomatic Ruby / Emerald Implementation Plan

**Target Component:** `/apps/Code.app` (`user/apps/code/{code_core.hydro, code.asm, app.toml, icon.vex}`)  
**Authoritative References:** `AGENTS.md`, `docs/apps/code/functionality-spec.md`, `docs/apps/code/design-spec.md`, `docs/spec/13-vex-vector-format.md`, `user/lib/emerald/{protocol,client}.asm`  
**Architecture:** Pure **Hydro** editor/UI core (`code_core.hydro` → portable `code_core.asm`) + thin **Kyogre `.asm`** host (`code.asm` → dual-arch `x86_64` + `aarch64` `GEX1` binary `main.exe`).  
**Non-Negotiable Invariants:** Zero GTK / GtkSourceView / libgit2 / POSIX / D-Bus cruft; zero heap (`malloc`) allocations; 0% idle CPU (`SYS_PORT_WAIT` blocking loop); damage-only RO-VMO `present_damage`; strict W^X (`0` RWX pages); dual-arch `kyogre check --contracts --target sysv_x64,aapcs64` proofs; strict least-privilege handles (Slots `0..6` + `storage_folder` Slot `7`).

---

## 1. Current Baseline & High-Impact Delta Matrix

The existing `user/apps/code/` implementation already delivers a strong native foundation: 6-tab editing (`32 KiB` per tab in static BSS), chunked GFS CoW save/load (`resolve_parent_dir`, `gfs_load_path`, `gfs_save_file`), undo/redo groups, inline Find/Replace, inline Open/Save-As path bar, unsaved-changes confirmation banner, right-click editor menu, overlay vertical scrollbar, 7-language basic highlighting, and transactional `_gfx_vec_render` VEX preview.

The table below isolates every concrete delta required to reach 1:1 elementary OS 8 Code craft and Ruby's Live VEX v1 workflow:

| Subsystem | Current State (`code_core.hydro` / `code.asm`) | Target Upgrade (Delta) |
| :--- | :--- | :--- |
| **HeaderBar** | `38 pt`; `[Close][Sidebar] — 1-line title — [Reload][Preview][Save][Max]`; Preview always shown; no Open/New/Find/Settings menu. | Authentic **`44 pt`** Pantheon CSD HeaderBar: `[Close][Sidebar][Open][New][Save]` \| **2-line centered** filename (`•`) + folder subtitle \| `[Preview (only .vex)][Find][Settings ⚙][Max]`. |
| **Format & Settings Popover** | None. Only follows system Light/Dark (`st.theme`) with fixed `13 ppem` mono font. | Anchored `248 pt` popover: **Zoom `− \| 100% \| +`** (`7–72 pt`, `Ctrl+-/0/+` & `Ctrl+Wheel`), **Follow System Style** toggle, **4 circular color scheme swatches** (**elementary Light**, **Solarized Light**, **elementary Dark**, **Solarized Dark**), quick editor switches (*Line Width Guide 80*, *Smart Cut/Copy*, *Reload / Save As*). |
| **TabBar & Seamless Merge** | `30 pt`; active tab uses `#FFFFFF`/`#1E1E1E` + 2px bottom accent stripe; `×` on right; `+` after tabs; no closed-tab history. | **`32 pt`** Pantheon TabBar: **active tab background merges seamlessly with active scheme `canvas_bg`** (zero bottom border), leading `+`, leading `×` / modified `•` per tab, trailing **Closed Tabs** (`document-open-recent-symbolic`) history popover + **`Ctrl+Shift+T`** restore (16-entry MRU ring). |
| **Empty State (`WelcomeView`)** | Closing last tab resets slot 0 to `untitled.lua`; `tab_count` is never `0`. | Closing last tab transitions cleanly to **`tab_count == 0`** (`WelcomeView`): hides TabBar/FindBar/Preview, centers `"No Files Open"` with 3 `48 pt` VEX action tiles (**New File**, **Open File**, **Browse Sidebar**), accepts `EVENT_DROP`. |
| **Smart Editing Engine** | Basic arrows, `Home`/`End` col 0/EOL, selection-only Cut/Copy, fixed 4-space Tab, 32-slot undo ring. | **Smart Home/End**, **Smart Cut/Copy** (whole-line when no selection, 1 KiB clipboard-safe guard), **Duplicate Line/Sel (`Ctrl+D`)**, **Move Line(s) Up/Down (`Alt+Up/Down`)**, **Comment Toggle (`Ctrl+/`, `Ctrl+M`)**, **Matching Bracket highlight + jump (`Ctrl+Shift+I`)**, **Go To Line (`Ctrl+I`)**, `Ctrl+N`/`Ctrl+G`/`Ctrl+Tab`/`Ctrl+Left|Right`, `Tab`/`Shift+Tab` indent/unindent, `UNDO_CAP = 64`. |
| **StatusBar (`26 pt`)** | `24 pt` non-interactive concatenated string (`Ln, Col \| Lang \| UTF-8 · LF`). | Interactive **`26 pt` StatusBar** with hoverable pills: **`Ln, Col`** (clicks open Go To Line), **`4 Spaces`** toggle (`4 Spaces` / `2 Spaces` / `4 Tabs`), **`Language`** badge picker (all 7 langs + Plain Text), **`UTF-8 · LF/CRLF`**, right-aligned status / VEX diagnostic LED. |
| **Live VEX v1 Preview** | Always-on checkerboard only; diagnostic text printed in footer but not clickable; no error underline in editor; fixed 42% width. | **`28 pt` preview header with 3-segment backdrop switcher** (`Checkerboard` \| `Light` \| `Dark` with matching `current` tint), `canvas W×H` caption, **clickable Spec 13 `Ln:Col` error jump** + red gutter error dot & underline in editor, resizable right splitter (`180–420 pt`). |
| **Syntax Palettes & 7-Lang Lexer** | 2 generic Light/Dark themes (6 token colors); VEX lexer misses `//` comments, `@ref`, and Spec 13 opcodes. | Exact **elementary Light / Solarized Light / elementary Dark / Solarized Dark** palettes (12 semantic token roles + bracket/search/margin/error colors) mapped cleanly across `.lua`, `.hydro`, `.asm`, `.toml`, `.uiml`, `.css`, `.vex`. |
| **Host (`code.asm`)** | `EVENT_CLOSE_REQUESTED` exits immediately bypassing unsaved prompt; `EVENT_DROP` ignored; missing formal `contract` blocks on local routines; `min_height = 280`. | Route `EVENT_CLOSE_REQUESTED` through `core.request_close_window`; handle `EVENT_DROP` (kind `2` file path) to open dropped files; update window geometry (`850×550`, min `450×400`); add dual-arch `contract` blocks to all `code.asm` routines. |

---

## 2. Bounded Memory & State Struct Deltas (Zero Heap, Static BSS)

All new state lives inside `core.State` / `core.TabDoc` and static BSS in `code.asm`. No dynamic allocation is introduced.

### 2.1 New Constants (`code_core.hydro`)

```text
HEADER_HEIGHT_PT     = 44       // Upgraded from 38 pt (Pantheon 44 pt HeaderBar)
TABBAR_HEIGHT_PT     = 32       // Upgraded from 30 pt
STATUS_HEIGHT_PT     = 26       // Upgraded from 24 pt
UNDO_CAP             = 64       // Upgraded from 32 (6 * 64 * 144 B = 55,296 B static BSS)
CLOSED_HISTORY_CAP   = 16       // MRU closed file paths for Ctrl+Shift+T & Closed Tabs popover
MONO_PT_DEFAULT      = 10       // 100% zoom baseline (clamped 7..72 pt)
PREVIEW_DEF_PT       = 260      // Resizable 180..420 pt
```

### 2.2 Enumerations & Compact Struct Additions

- **Color Scheme IDs (`scheme_id: u8`):**
  - `SCHEME_ELEM_LIGHT = 0`, `SCHEME_SOLAR_LIGHT = 1`, `SCHEME_ELEM_DARK = 2`, `SCHEME_SOLAR_DARK = 3`.
- **Overlay / Popover Mutual Exclusion (`popover_mode: u8`):**
  - Single state byte guarantees at most one transient overlay is open at a time (and `Esc` / outside click / focus loss dismisses it deterministically):
  - `POP_NONE = 0`, `POP_SETTINGS = 1`, `POP_CLOSED_TABS = 2`, `POP_GOTO_LINE = 3`, `POP_LANG_PICKER = 4`, `POP_INDENT = 5`, `POP_CTX_MENU = 6`.
- **`ClosedTabEntry` (68 bytes, `const assert(sizeof(ClosedTabEntry) == 68)`):**
  - `path_len: u32`, `path: [64]u8` (ring of 16 entries = `1,088 B` inside `State`).
- **Additions to `TabDoc`:**
  - `vex_diag_err: u32`, `vex_diag_line: u32`, `vex_diag_col: u32` — persisted from last transactional `_gfx_vec_render` so clicking the preview diagnostic footer or painting the gutter error marker requires zero re-parsing.
  - `vex_canvas_w: u16`, `vex_canvas_h: u16` — parsed quickly from `canvas W H` line for preview caption (`canvas 64×64`).
  - `eol_crlf: u8`, `indent_spaces: u8` (default `1`), `indent_width: u8` (default `4`), `preview_wanted: u8` (per-tab VEX preview memory).
- **Additions to `State`:**
  - Appearance & Zoom: `follow_system_style: u8` (default `1`), `scheme_override: u8` (`0..3`), `mono_pt: u8` (default `10`, range `7..72`), `show_margin_80: u8` (default `0`), `smart_cut_copy: u8` (default `1`).
  - Popover & Input: `popover_mode: u8`, `popover_hover: i8`, `goto_len: u8`, `goto_buf: [16]u8`.
  - Closed-tab history: `closed_count: u8`, `closed_tabs: [16]ClosedTabEntry`.
  - Live VEX Preview: `preview_backdrop: u8` (`0=Checkerboard`, `1=Light`, `2=Dark`), `preview_w_pt: i32` (default `260`), `preview_drag: u8`, `preview_footer_hot: u8`.
  - Bracket match cache (recomputed on caret move): `bracket_pos_a: i32`, `bracket_pos_b: i32`, `bracket_mismatch: u8`.
  - Hover tracking: `status_hover: u8` (`0=none`, `1=lncol`, `2=indent`, `3=lang`, `4=eol`), `welcome_hover: i8` (`-1`, `0..2`).
  - Header subtitle buffer: `subtitle_len: u32`, `subtitle: [64]u8`.

Total `State` + BSS delta is `< 34 KiB` (well within the `~2.6 MiB` existing static BSS footprint dominated by `vec_scratch[2 MiB]`).

---

## 3. Exact Theme & 7-Language Syntax Palette Specification

Expand `ThemeColors` with full semantic roles and implement `resolve_theme(st, tc)`:
- When `st.follow_system_style != 0`: `THEME_LIGHT → SCHEME_ELEM_LIGHT`, `THEME_DARK → SCHEME_ELEM_DARK`.
- When `st.follow_system_style == 0`: use `st.scheme_override` and set `tc.dark = 1` for Dark schemes (`2`, `3`), `0` for Light schemes (`0`, `1`) so window chrome polarity always matches the selected syntax scheme.

### 3.1 Exact ARGB Hex Values (`ThemeColors`)

| Field (`ThemeColors`) | `SCHEME_ELEM_LIGHT` | `SCHEME_SOLAR_LIGHT` | `SCHEME_ELEM_DARK` | `SCHEME_SOLAR_DARK` |
| :--- | :---: | :---: | :---: | :---: |
| `canvas_bg` & **`tab_act_bg`** *(merge!)* | `0xFFF7EFE1` | `0xFFFDF6E3` | `0xFF212730` | `0xFF002B36` |
| `canvas_fg` | `0xFF555761` | `0xFF657B83` | `0xFFD4D4D4` | `0xFF839496` |
| `cur_line_bg` | `0xFFF3E7D3` | `0xFFEEE8D5` | `0xFF2A3441` | `0xFF073642` |
| `gutter_bg` | `0xFFF3E7D3` | `0xFFEEE8D5` | `0xFF1D2125` | `0xFF073642` |
| `gutter_sep` | `0xFFE5D6BD` | `0xFFDED7C2` | `0xFF15191E` | `0xFF0B3F4D` |
| `gutter_fg` / `gutter_act` | `0xFF7E8087` / `0xFF555761` | `0xFF93A1A1` / `0xFF586E75` | `0xFF667885` / `0xFFD4D4D4` | `0xFF586E75` / `0xFF93A1A1` |
| `tab_bar_bg` / `tab_in_bg` | `0xFFE4E4E4` / `0xFFDFDFDF` | `0xFFE4E4E4` / `0xFFDFDFDF` | `0xFF191D23` / `0xFF1F242B` | `0xFF191D23` / `0xFF1F242B` |
| `caret_fg` | `0xFF555761` | `0xFF586E75` | `0xFFD4D4D4` | `0xFF93A1A1` |
| `sel_bg` *(straight-alpha blend)* | `0x473689E6` *(28% accent)* | `0x42268BD2` *(26%)* | `0x5764BAFF` *(34% accent)* | `0x52268BD2` *(32%)* |
| `search_bg` / `search_act_bg` | `0x66D48E15` / `0xFFCC3B02` | `0x66B58900` / `0xFFCB4B16` | `0x55FFE16B` / `0xFFFFA154` | `0x55B58900` / `0xFFCB4B16` |
| `bracket_bg` / `bracket_err_fg` | `0x55ABACAE` / `0xFFC6262E` | `0xFFEEE8D5` / `0xFFDC322F` | `0x44D4D4D4` / `0xFFED5353` | `0xFF586E75` / `0xFFDC322F` |
| `margin_line` | `0xFFE0CFB2` | `0xFFDCD5BE` | `0xFF354050` | `0xFF124857` |
| `tok_comment` | `0xFF7E8087` | `0xFF93A1A1` | `0xFF667885` | `0xFF586E75` |
| `tok_keyword` | `0xFFCC3B02` | `0xFF859900` | `0xFFFFA154` | `0xFF859900` |
| `tok_string` | `0xFF0E9A83` | `0xFF2AA198` | `0xFF28BCA3` | `0xFF2AA198` |
| `tok_number` | `0xFF0E9A83` | `0xFFD33682` | `0xFF28BCA3` | `0xFFD33682` |
| `tok_type` | `0xFFD48E15` | `0xFFB58900` | `0xFFFFE16B` | `0xFFB58900` |
| `tok_ident` *(functions/calls)* | `0xFF3689E6` | `0xFF268BD2` | `0xFF64BAFF` | `0xFF268BD2` |
| `tok_operator` | `0xFF68B723` | `0xFF657B83` | `0xFF9BDB4D` | `0xFF839496` |
| `tok_tag` | `0xFF0E9A83` | `0xFF268BD2` | `0xFF28BCA3` | `0xFF268BD2` |
| `tok_prop` *(attrs/preproc/`@ref`)* | `0xFFA56DE2` | `0xFF6C71C4` | `0xFFCD9EF7` | `0xFF6C71C4` |
| `tok_error` | `0xFFC6262E` | `0xFFDC322F` | `0xFFED5353` | `0xFFDC322F` |

*(Note: `sel_bg` dynamically takes the live Porygon Aqua accent RGB from `_gfx_accent_shade(st.accent, SHADE_500)` for elementary Light/Dark so changing Emerald Accent in Settings.app immediately reflects in Code selections.)*

### 3.2 7-Language Lexer Upgrades (`paint_code_line`)

1. **VEX v1 (`.vex`, Spec 13 alignment):**
   - Recognize `//` as authoritative line comment (keep `# ` fallback for legacy sample lines while treating `#RRGGBB`/`#RRGGBBAA` strictly as `tok_number`).
   - Recognize `@identifier` references as `tok_prop`.
   - Split VEX keywords cleanly: structural (`vex`, `canvas`, `linear`, `radial`, `stop`, `end`, `push`, `pop`, `clip`, `path`) → `tok_keyword`; shape/path primitives (`rect`, `roundrect`, `circle`, `ellipse`, `line`, `polyline`, `polygon`, `move`, `quad`, `cubic`, `arc`, `close`, `M/L/H/V/Q/C/A/Z`) → `tok_type`; paint/style/transform (`fill`, `stroke`, `width`, `stroke_width`, `cap`, `line_cap`, `join`, `line_join`, `miter`, `dash`, `rule`, `opacity`, `blend`, `translate`, `scale`, `rotate`, `matrix`, `blur`, `shadow`, `space`) → `tok_prop`; `current`/`none` → `tok_number`.
2. **Hydro (`.hydro`) & Kyogre ASM (`.asm`):**
   - Hydro: keywords → `tok_keyword`; primitive types (`u8..u64`, `i8..i64`, `bool`, `usize`) → `tok_type`; `const`/`contract`/`extern`/`export`/`import`/`region` → `tok_prop`; identifiers followed by `(` → `tok_ident`.
   - ASM: control/instructions (`do`, `end`, `if`, `while`, `frame`, `let`, `ret`, `invoke`, `tail_invoke`, `goto`, `movi`, `addr`, `addr_stack`) → `tok_keyword`; `struct`, `enum`, `abi.*` → `tok_type`; directives (`import`, `export`, `contract`, `assert`, `region`, `emit`, `reserve`, `inputs`, `outputs`, `clobbers`, `stack_max`, `stack_net`) → `tok_prop`.
3. **Lua (`.lua`):**
   - Add inline `--[[...]]` comment scan; builtins (`ui`, `table`, `math`, `string`, `print`, `pairs`, `ipairs`) → `tok_type`; `:method` and `ident(` → `tok_ident`; `true`/`false`/`nil` → `tok_number`.
4. **TOML (`.toml`), UIML (`.uiml`), Scoped CSS (`.css`):**
   - TOML: `[section]` → `tok_type`, keys before `=` → `tok_prop`, booleans/numbers → `tok_number`, `#` → `tok_comment`.
   - UIML: `<Tag>`/`</Tag>` → `tok_tag`, attributes before `=` → `tok_prop`, `on_*` event bindings → `tok_keyword`, `<!-- ... -->` → `tok_comment`.
   - CSS: `@define-color` / `!important` → `tok_keyword`, `.class` / `#id` / `:pseudo` selectors (before `{`) → `tok_type`, property names before `:` → `tok_prop`, `#hex` / numbers / `pt`/`px`/`%` after `:` → `tok_number`, `/* ... */` → `tok_comment`.

---

## 4. Phased Implementation Plan (Steps 1–5)

### Step 1 — 44 pt Pantheon HeaderBar, 4-Scheme Palette Engine & Format/Settings Popover
**Files:** `user/apps/code/code_core.hydro`, `user/apps/code/code.asm`

1. **HeaderBar Layout (`HEADER_HEIGHT_PT = 44`):**
   - Update `CTRL_*` enum to: `CTRL_CLOSE`, `CTRL_SIDEBAR`, `CTRL_OPEN`, `CTRL_NEW`, `CTRL_SAVE`, `CTRL_PREVIEW`, `CTRL_FIND`, `CTRL_MENU`, `CTRL_MAXIMIZE`.
   - Start group (`6 pt` edge, `28×28 pt` targets, `4 pt` gap):
     - `Close` (`window-close-symbolic`), `Sidebar` (`panel-left-symbolic`, depressed pill when `sidebar_open == 1`), `Open` (`document-open-symbolic`, opens `path_bar_mode = 1`), `New` (`document-new-symbolic`, calls `open_scratch_tab`), `Save` (`document-save-symbolic`, muted/insensitive when `tab_count == 0`, `modified == 0`, or `read_only != 0`; Accent suggested fill when `modified != 0`).
   - Center 2-line title stack (`rebuild_title` + `rebuild_subtitle`):
     - When `tab_count == 0`: single-line `"Code"` (`FACE_SANS_BOLD`, `13 pt`), Porygon title `"Code"`.
     - When `tab_count > 0`: line 1 = `<name>` + trailing ` •` if modified (`FACE_SANS_BOLD`, `13 pt`); line 2 = parent directory of `tab.path` (e.g., `/apps/Code.app`, `/settings`, or `Scratch` if untitled) in `FACE_SANS_REGULAR` `11 pt` muted. Porygon window title = `<name> — Code`.
   - End group (right-to-left):
     - `Maximize/Restore` (`window-maximize-symbolic` / `window-restore-symbolic`), `Settings Menu` (`open-menu-symbolic`, toggles `POP_SETTINGS`), `Find` (`edit-find-symbolic`, depressed when `find_mode != 0`, toggles Find bar), and **conditional** `Preview` (`view-dual-symbolic` + `"Preview"` compact pill when `log_w >= 640`, icon-only below `640 pt`) rendered & hit-tested **only** when `tab_count > 0 && cur_tab(st).lang == LANG_VEX`.
2. **4-Scheme Palette Engine (`resolve_theme`):**
   - Implement the exact 4-scheme matrix from §3.1 and upgrade `paint_code_line` across all 7 languages (§3.2).
   - Add optional column-80 right-margin hairline (`show_margin_80 == 1`) in `paint_body`.
3. **Format & Settings Popover (`paint_settings_popover`, `hit_settings_popover`):**
   - Anchored at `(log_w - 256, HEADER_HEIGHT_PT + 4)`, `248 pt` wide, rendered with `_gfx_draw_shadow` + `1 px` crisp border.
   - Row 1: Linked 3-segment **Zoom capsule** `[ − | <pct>% | + ]` (`pct = mono_pt * 10`, e.g. `100%` at `10 pt`). Add `apply_zoom(st, delta_pt, fonts)` helper (clamped `7..72 pt`, recomputes `mono_ppem_q6`, calls `_gfx_line_metrics`, updates `cell_w_px`, `cell_h_px`, `visible_lines`, sets `dirty_full = 1`).
   - Bind `Ctrl++`/`Ctrl+=`, `Ctrl+-`, `Ctrl+0`, and `Ctrl + POINTER_SCROLL` to `apply_zoom` (pass `fonts` pointer from `code.asm` or recompute on next `render_frame` via `res.fonts` when `st.font_metrics_dirty == 1` — keeping `on_key` / `on_pointer` signatures unchanged!).
   - Row 2: **Follow System Style** switch row (`follow_system_style`).
   - Row 3: **4 Circular Color Scheme Swatches** (`24×24 pt` circles: `#f7efe1`, `#fdf6e3`, `#212730`, `#002b36`, centered `8 pt` fg indicator dot, `2 px` `@accent_500` ring on active scheme). Clicking any swatch sets `follow_system_style = 0`, `scheme_override = id`, `dirty_full = 1`.
   - Row 4: Quick switches (*Show Line Width Guide (80)*, *Smart Cut/Copy Lines*) + quick actions (*Save As…* `Ctrl+Shift+S`, *Reload File* `Ctrl+R`).

### Step 2 — Seamless Active Tab Merge, `WelcomeView` (0 Tabs) & Closed Tabs Restore (`Ctrl+Shift+T`)
**Files:** `user/apps/code/code_core.hydro`, `user/apps/code/code.asm`

1. **Seamless `32 pt` TabBar (`paint_tab_bar`, `hit_tab_bar`):**
   - Hide TabBar completely when `tab_count == 0`.
   - Leading `30×32 pt` `+` button (`list-add-symbolic`) at `x0 = sidebar_cur_w_pt(st)`.
   - Tabs placed at `x0 + 30 .. log_w - 30` (`min 96 pt`, `preferred 160 pt`, `max 220 pt`).
   - **Active tab merge:** fill full `32 pt` height with `tc.tab_act_bg` (`== tc.canvas_bg`) and **omit** the bottom hairline under the active tab so it merges seamlessly into the editor well below.
   - Inverted Pantheon tab anatomy: leading `18×18 pt` close/modified slot (shows `6 pt` `@accent_500` dot when modified and not hovered; swaps to `window-close-symbolic` on hover or when clean), middle-clipped label, trailing `emblem-readonly-symbolic` when `read_only != 0`. Support middle-click (`button == 3`) on any tab to close.
   - Trailing `30×32 pt` **Closed Tabs** button (`document-open-recent-symbolic`, dimmed when `closed_count == 0`, opens `POP_CLOSED_TABS` listing up to 16 MRU closed paths).
2. **Closed Tabs MRU Ring & `Ctrl+Shift+T`:**
   - Add `push_closed_tab(st, path, plen)` invoked inside `force_close_tab_index` for any non-scratch tab (`path_len > 0` and not `untitled-*`), deduplicating existing entries and placing MRU at index `0`.
   - Add `ACTION_REOPEN_CLOSED` (or reuse `ACTION_OPEN_PATH` by copying popped entry into `path_bar_buf`!) so `Ctrl+Shift+T` and clicking any row in `POP_CLOSED_TABS` reopens the file from GFS with zero new wire protocol or duplicate loader code in `code.asm`.
3. **`WelcomeView` (`tab_count == 0`):**
   - Update `force_close_tab_index`: when `tab_count == 1`, set `tab_count = 0`, `active_tab = 0`, `preview_open = 0`, `find_mode = 0`, `popover_mode = POP_NONE`, call `rebuild_title(st)` → `"Code"`.
   - Guard every `cur_tab(st)` consumer (`on_key`, `on_pointer`, `paint_body`, `paint_status`) with `if st.tab_count == 0 then ... end` so zero out-of-bounds tab access is possible.
   - Add `paint_welcome(st, surf_dst, res, tc)` centered over `@surface_content` (`#FFFFFF` Light / `#1E1E1E` Dark):
     - Heading: `"No Files Open"` (`24 pt` Semibold) + `"Open a file to begin editing."` (`14 pt` Regular muted).
     - 3 hoverable `340 × 64 pt` tiles (`border-radius: 6 pt`) with `48 pt` VEX icons (`document-new`, `document-open`, `folder-open` / `open-project`):
       1. **New File** → `open_scratch_tab(st)`
       2. **Open File** → `open_path_bar(st, 1)`
       3. **Browse Sidebar** → `st.sidebar_open = 1; st.dirty_full = 1`
   - Wire `EVENT_DROP` in `code.asm` (`kind == 2`, payload = UTF-8 path) → `gfs_load_path(path, len, 1)` + `flush_frame`, immediately transitioning out of `WelcomeView` into the dropped file's tab.

### Step 3 — Smart Editing Engine Upgrades (All Atomic Single-Undo Groups)
**Files:** `user/apps/code/code_core.hydro`, `user/apps/code/code.asm`

Add missing HID constants (`HID_KEY_G = 0x0A`, `HID_KEY_I = 0x0C`, `HID_KEY_K = 0x0E`, `HID_KEY_M = 0x10`, `HID_KEY_N = 0x11`, `HID_MINUS = 0x2D`, `HID_EQUAL = 0x2E`, `HID_SLASH = 0x38`, `HID_0 = 0x27`, `HID_F9 = 0x42`, `HID_BACKSLASH = 0x31`) and `has_alt: bool = (mods & (devt.MOD_ALT as u32)) ~= 0`.

1. **Smart Home / End (`smart_home`, `smart_end`):**
   - `Home`: compute `first_nonws` (first byte on `cursor_line` that is neither `' '` nor `'\t'`). If `cursor_pos == ls` or `cursor_pos > first_nonws`, jump to `first_nonws`; if already at `first_nonws`, jump to `ls` (col 0). Preserves `sel_anchor` when `Shift` held.
   - `End`: toggle between `line_end_pos` and last non-whitespace byte when trailing whitespace exists; preserves `sel_anchor` when `Shift` held.
2. **Smart Cut / Copy (`smart_cut_copy == 1`):**
   - Update `selection_length` / `copy_selection` / `cut_delete_selection` with a helper `effective_copy_range(st, out_s, out_e)`:
     - If `sel_bounds` is non-empty, return `[s, e)`.
     - Else if `st.smart_cut_copy != 0`, return whole current line `[line_starts[ln], next_line_start)` (including trailing `\n`, or `[ls, text_len)` on last line).
   - Because `code.asm` already calls `core.selection_length` → checks `<= 1024 B` before destructive Cut → calls `core.copy_selection` → `window.clipboard_set` → `core.cut_delete_selection`, Smart Cut/Copy works end-to-end with zero risk of truncating a >1 KiB line on Cut!
3. **Duplicate Line / Selection (`Ctrl+D`, `duplicate_line_or_sel`):**
   - No selection: copy `[ls .. le]` plus leading `\n`, insert at `le`, advance `cursor_pos` to same column on duplicated line.
   - Single-line selection (`s` and `e` on same line): insert slice `[s..e)` at `e`, preserve selection `[s..e)`.
   - Multi-line selection: expand to `[first_ls .. last_le]`, insert `\n` + block at `last_le`, preserve selection.
   - Entire edit tagged with one `group_id` (and bump `UNDO_CAP = 64` so larger line ops undo cleanly).
4. **Move Line(s) Up / Down (`Alt+Up` / `Alt+Down`, `move_lines`):**
   - Identify line range `[ln_first .. ln_last]` covered by caret/selection.
   - Up (`ln_first > 0`): detach line `ln_first - 1`, delete it, re-insert after `ln_last` (handling EOF newline parity), shift `cursor_pos` & `sel_anchor` by `-prev_line_bytes`.
   - Down (`ln_last + 1 < line_count`): detach line `ln_last + 1`, delete it, re-insert before `ln_first`, shift `cursor_pos` & `sel_anchor` by `+next_line_bytes`.
   - Wrapped in a single atomic `group_id`.
5. **Comment Toggle (`Ctrl+/` and `Ctrl+M`, `toggle_comment`):**
   - Line prefix lookup by `tab.lang`: `LANG_LUA → "--"`, `LANG_HYDRO | LANG_ASM | LANG_VEX → "//"`, `LANG_TOML → "#"`; block delimiters for `LANG_UIML` (`<!-- ` / ` -->`) and `LANG_CSS` (`/* ` / ` */`); no-op on `LANG_PLAIN`.
   - Scan `[ln_first .. ln_last]` to compute `all_commented` and `min_indent` across non-empty lines.
   - Edit lines bottom-to-top (preserving earlier offsets!) in a single `group_id`: uncomment by stripping `<prefix> ` (or `<prefix>`), or comment by inserting `<prefix> ` at `ls + min_indent`.
6. **Matching Bracket Highlight & Jump (`update_bracket_match`, `Ctrl+Shift+I`):**
   - Helper checks byte at `cursor_pos` then `cursor_pos - 1` for `( ) [ ] { }` (plus `< >` when `lang == LANG_UIML`).
   - Bounded depth-tracking scan (up to `4096` bytes forward/backward, skipping quoted string runs on the same line) sets `(bracket_pos_a, bracket_pos_b, bracket_mismatch)`.
   - `paint_body` renders a crisp `2 pt` rounded pill (`tc.bracket_bg`, or `tc.bracket_err_fg` border on mismatch) behind both positions before drawing code glyphs.
   - `Ctrl+Shift+I` moves `cursor_pos` directly to `bracket_pos_b` (when matched) and calls `ensure_cursor_visible`.
7. **Go To Line (`Ctrl+I`, `open_goto_popover`, `commit_goto_line`):**
   - Opens compact bottom-anchored popover above the StatusBar `Ln, Col` pill (`POP_GOTO_LINE`), pre-filled with `<line>.<col>`.
   - Parses `<line>`, `<line>:<col>`, or `<line>.<col>` (1-based, clamped to `[1..line_count]` and `[1..line_len+1]`), sets `cursor_pos = sel_anchor`, centers target line in viewport (`scroll_line = target - visible_lines/2`), closes popover, and refocuses editor.
8. **Ergonomic Alignment Shortcuts:**
   - `Ctrl+N` (alongside `Ctrl+T`) → New Scratch Tab; `Ctrl+G` / `Ctrl+Shift+G` → Find Next/Prev; `Ctrl+Tab` / `Ctrl+Shift+Tab` → Next/Prev Tab; `Ctrl+Left` / `Ctrl+Right` (with optional `Shift`) → word navigation; `Tab` / `Shift+Tab` → multi-line indent/unindent honoring `tab.indent_spaces` & `tab.indent_width`; `F9` / `Ctrl+\` (alongside `Ctrl+B`) → Toggle Sidebar; `Ctrl+Shift+P` (alongside `Ctrl+P`) → Toggle VEX Preview.

### Step 4 — Upgraded 26 pt StatusBar & Live VEX v1 Preview UX
**Files:** `user/apps/code/code_core.hydro`

1. **Interactive `26 pt` StatusBar (`STATUS_HEIGHT_PT = 26`, `paint_status`, `hit_status_bar`):**
   - When `tab_count == 0`: render only subtle right-aligned transient status (e.g. `"Ready"`).
   - When `tab_count > 0`: render left-aligned interactive pills separated by `1 px` half-height hairlines (`@border_subtle`) with hover fill (`@row_hover_bg`) and depressed active tint when its popover is open:
     - **Pill 1 — Cursor & Selection:** `Ln <L>, Col <C>` (when selection active, append ` · <N> chars` or ` · <K> lines`). Click → opens `POP_GOTO_LINE`.
     - **Pill 2 — Indentation:** `4 Spaces` / `2 Spaces` / `4 Tabs` (`tab.indent_spaces`, `tab.indent_width`). Click → cycles `4 Spaces → 2 Spaces → 4 Tabs` (or opens `POP_INDENT` with *Spaces vs Tabs* + *Width 2/4/8*).
     - **Pill 3 — Language Badge:** `Lua` / `Hydro` / `Kyogre ASM` / `TOML` / `UIML` / `CSS` / `VEX v1` / `Plain Text`. Click → opens `POP_LANG_PICKER` (8 radio rows) immediately updating `tab.lang`, syntax colors, and HeaderBar `Preview` button visibility.
     - **Pill 4 — Encoding & EOL:** `UTF-8 · LF` (or `UTF-8 · CRLF` detected on load).
     - **Right Trail — Diagnostics / Transient Status:** Shows live VEX status LED + `"Valid VEX v1"` / `"VEX Error Ln N:C"` when editing `.vex`, or transient status (`"Saved startup.lua"`, `"Read-Only"`, `"Undo"`).
2. **Live VEX v1 Preview Upgrades (`paint_vex_preview`, `on_pointer`):**
   - **Mini-header (`28 pt`):** `"VEX v1 PREVIEW"` left-aligned + **3-segment backdrop toggle** `[ ▤ | ☀ | ☾ ]` right-aligned (`preview_backdrop = 0 | 1 | 2`):
     - `0` (*Checkerboard*): `8 pt` alternating checkerboard + `rspec.tint_argb = tc.canvas_fg`.
     - `1` (*Light*): `#FFFFFF` solid stage + `rspec.tint_argb = 0xFF222222`.
     - `2` (*Dark*): `#1E1E1E` solid stage + `rspec.tint_argb = 0xFFF2F2F2`.
   - **Resizable Right Splitter:** `6 pt` hit-target at `x = ed_right` (`CURSOR_EW_RESIZE`), clamping `preview_w_pt` in `180..420 pt` (and `<= 45%` of center+right width).
   - **Canvas Caption:** Quick single-pass scan of active buffer for `canvas <W> <H>` renders muted `11 pt` monospace `"canvas W×H"` `8 pt` below the preview card.
   - **Clickable Spec 13 `Ln:Col` Error Jump & Editor Sync:**
     - Persist `_gfx_vec_render` return code + `diag.line` + `diag.column` into `tab.vex_diag_err/line/col`.
     - Clicking the `28 pt` preview diagnostic footer when `vex_diag_err != 0 && vex_diag_line > 0` jumps directly to `(vex_diag_line - 1, vex_diag_col - 1)`, centers the line in viewport, and sets `st.dirty_body = 1`.
     - When `tab.lang == LANG_VEX && tab.vex_diag_err != 0 && tab.vex_diag_line > 0`, `paint_body` draws a `6 pt` Strawberry red (`tc.tok_error`) diagnostic dot in the gutter margin of that line and a `2 px` red underline across the line's non-whitespace span.

### Step 5 — Host Polish & Contract Hygiene (`user/apps/code/code.asm`)
**Files:** `user/apps/code/code.asm`, `Makefile` (optional W^X check hook on `Code.app`)

1. **Safe Window Close (`EVENT_CLOSE_REQUESTED`):**
   - Replace immediate `window.close` at `code.asm:1742` with `invoke core.on_close_requested` (wrapping `request_close_window`): only close if clean; otherwise reveal the unsaved-changes confirmation banner and `flush_frame`.
2. **Drag-and-Drop File Opening (`EVENT_DROP`):**
   - Handle `kind == proto.EVENT_DROP` in `handle_window_event`: when `DropEvent.kind == 2` (file) and `payload_len > 0`, invoke `gfs_load_path(bufp + proto.DropEvent.SIZE, payload_len, 1)` + `flush_frame`.
3. **Window Geometry Alignment:**
   - Update `OpenRequest` defaults in `_start` to `width = 850`, `height = 550`, `min_width = 450`, `min_height = 400` per `design-spec.md §1.1`.
4. **Formal Dual-Arch Contracts in `code.asm`:**
   - Add explicit `contract` declarations (`inputs`, `outputs`, `clobbers`, `stack_max`, `stack_net 0`) for every local helper in `code.asm` (`free_vmo`, `map_asset_vmo`, `init_assets`, `init_storage`, `scan_dir_to_tree`, `populate_file_tree`, `resolve_parent_dir`, `gfs_load_path`, `gfs_load_active`, `gfs_save_file`, `ensure_pool_size`, `flush_frame`, `do_reload`, `sync_cursor`, `open_tree_file`, `open_path_file`, `dispatch_outcome`, `handle_window_event`) so `kyogre check --contracts --target sysv_x64,aapcs64` proves every call site end-to-end.

---

## 5. Risk & Constraint Guardrails

- **Hydro Register / Stack Discipline:** Keep local stack buffers compact (`<= 128 B` per function) and avoid deep call chains inside `paint_body` so generated portable `.asm` stays well within `stack_max` budgets on both `sysv_x64` and `aapcs64`.
- **VEX Scratch Headroom (`2 MiB`):** Keep `max_card <= 480 px` physical pixels at 2× Retina so `vector.render` never exhausts `vec_scratch[VEC_SCRATCH_BYTES]`.
- **1 KiB Inline Clipboard Guard:** `window.clipboard_set` (`user/lib/emerald/client.asm:506`) caps inline transfers at `1024 B`. Smart Cut (`Ctrl+X` with no selection) MUST route through the existing `sel_len > 1024` check in `code.asm` so lines `> 1024 B` are never destructively deleted before copying.
- **No Duplication:** Never reimplement font rasterization, color ramps, SDF boxes, shadows, or VEX parsing inside `code_core.hydro`; delegate strictly to `user/lib/gfx/{math,color,surface,blur_shadow,font,vector}.asm` and `std/gfx/blit.asm`.

---

## 6. Step 6 Validation Checklist

No step is complete until **every** item below passes with real command output:

### 6.1 Static, Dual-Arch Contract & W^X Gates
- [ ] **Hydro compilation clean:**
  ```sh
  .kyogre-pinned/hydro compile -t portable -I . user/apps/code/code_core.hydro -o user/apps/code/code_core.asm
  ```
- [ ] **Dual-arch machine-checked contracts (`sysv_x64` + `aapcs64`):**
  ```sh
  .kyogre-pinned/kyogre check --contracts --target sysv_x64,aapcs64 user/apps/code/code.asm
  ```
- [ ] **Dual-arch `GEX1` + `.app` bundle builds:**
  ```sh
  make build/x64/code.exe build/arm64/code.exe build/x64/apps/Code.app build/arm64/apps/Code.app
  ```
- [ ] **Strict W^X verification (`0` RWX segments/pages on both architectures):**
  ```sh
  python3 tools/ci/check_gex_wx.py --arch x86_64 --kind user build/x64/code.exe
  python3 tools/ci/check_gex_wx.py --arch aarch64 --kind user build/arm64/code.exe
  ```
- [ ] **Full repository & kernel G0–G5 regression gate:**
  ```sh
  make check && make all
  ```

### 6.2 Functional & Visual Verification (QEMU Emerald Desktop — `make test-emerald` & `make run-gui`)
- [ ] **HeaderBar (`44 pt`):** Close, Sidebar toggle, Open, New, Save (dimmed when clean, accented when modified), centered 2-line title + folder subtitle, conditional `Preview` pill (visible ONLY on `.vex` tabs), Find toggle, Settings gear, Maximize.
- [ ] **Format & Settings Popover:** Zoom `− / 100% / +` + `Ctrl+-`/`Ctrl+0`/`Ctrl++` + `Ctrl+Wheel` smoothly resize code (`7..72 pt`); Follow System Style toggle switches Light/Dark live; all 4 swatches (**elementary Light**, **Solarized Light**, **elementary Dark**, **Solarized Dark**) immediately recolor chrome + canvas + syntax tokens.
- [ ] **TabBar & `WelcomeView`:** Active tab background merges seamlessly with active scheme canvas (`#f7efe1`, `#fdf6e3`, `#212730`, `#002b36`) with zero bottom seam; closing last tab reveals centered `WelcomeView` (`New File`, `Open File`, `Browse Sidebar`); `Ctrl+Shift+T` and trailing Closed Tabs popover restore closed files.
- [ ] **Smart Editing (single-step `Ctrl+Z` / `Ctrl+Shift+Z` verified for each):**
  - [ ] Smart `Home` / `End` toggles first non-whitespace ↔ col 0.
  - [ ] Smart `Ctrl+C` / `Ctrl+X` copies/cuts full line when no selection (and refuses destructive cut if line `> 1024 B`).
  - [ ] `Ctrl+D` duplicates line (no sel), inline slice (1-line sel), or line block (multi-line sel).
  - [ ] `Alt+Up` / `Alt+Down` moves current line or selected block cleanly.
  - [ ] `Ctrl+/` toggles language-aware comments across `.lua`, `.hydro`, `.asm`, `.toml`, `.uiml`, `.css`, `.vex`.
  - [ ] Matching `()` / `[]` / `{}` highlight live; `Ctrl+Shift+I` jumps to paired bracket.
  - [ ] `Ctrl+I` and clicking `Ln, Col` in StatusBar open Go To Line and jump/center cleanly.
- [ ] **StatusBar (`26 pt`):** `Ln, Col` jump, `4 Spaces` toggle, `Language` switcher (switching a scratch tab to `VEX v1` reveals HeaderBar `Preview`), `UTF-8 · LF`, and right diagnostic/status readout.
- [ ] **Live VEX v1 Preview:** Opening `icon.vex` auto-reveals preview; backdrop switcher (`Checkerboard` | `Light` | `Dark`) updates stage and `current` symbolic tint; introducing a syntax error shows exact Spec 13 `Ln:Col` without crashing or clearing valid state; clicking the error footer jumps caret to `Ln:Col` and underlines the offending line in the editor.
- [ ] **GFS Persistence, Safety & Resource Hygiene:** CoW Save (`Ctrl+S`), Save As (`Ctrl+Shift+S`), Reload (`Ctrl+R`), unsaved-changes guard on both tab close and compositor `EVENT_CLOSE_REQUESTED`, `1.0×` & `2.0×` Retina live scaling without clipping, and `0%` idle CPU while blocked in `SYS_PORT_WAIT`.

### 6.3 Multi-Repo Commit & Push Discipline (`AGENTS.md §6`)
- [ ] Commit and push inside `user/apps/code` (`sharkkhq/code`) first.
- [ ] Commit and push updated submodule pointer + `docs/apps/code/implementation-plan.md` in root repo to `sharkkhq/ruby` (`origin`).
