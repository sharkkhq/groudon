# Terminal.app — Idiomatic Ruby / Emerald Implementation Plan

**Target Component:** `/apps/Terminal.app` (`user/apps/terminal/` → `sharkkhq/terminal`)  
**Specifications:** `docs/apps/terminal/functionality-spec.md`, `docs/apps/terminal/design-spec.md`, `AGENTS.md`  
**Transport & ABI:** `user/lib/emerald/protocol.asm`, `user/lib/emerald/client.asm`  
**Language Stratum:** Pure Hydro (`terminal_core.hydro` → portable `terminal_core.asm`) + thin Dual-Arch Kyogre assembly host (`terminal.asm`)  
**Invariants:** Dual-arch `sysv_x64` + `aapcs64` parity, machine-checked `--contracts`, 100% PIC, strict W^X (`0` RWX pages), 0% idle CPU (`SYS_PORT_WAIT` + on-demand `SYS_PORT_TIMER`), bounded BSS inside Emerald's `32 MiB` Job quota, zero POSIX/PTY/VTE/C cruft.

---

## 1. Delta Audit Against Current `user/apps/terminal/`

The existing `Terminal.app` (`terminal_core.hydro` + `terminal.asm`) already establishes the right native Ruby foundation:
- Single master `Port` (`SYS_PORT_CREATE`, `SYS_PORT_BIND` for `HANDLE_WINDOW` and optional Slot 7 `HANDLE_SHELL_IO`), double-buffered RO-`VmObj` pool staging with deferred old-pool release, and inline `DamageRect` presentation via `window.present_damage`.
- `std/tui/vt.asm` VT500/UTF-8 state machine with `512`-line scrollback ring per tab, alternate screen (`?47/?1047/?1048/?1049`), `DECCKM` (`?1h/l`), `DECTCEM` (`?25h/l`), Bracketed Paste (`?2004h/l`), `DECSTBM`, `DSR` (`CSI 5n / 6n`), `OSC 0/2` title, word/line selection, inline search, and interactive overlay scrollbar.

### Concrete High-Impact Gaps to Close

| Area | Current Implementation (`terminal_core.hydro` / `terminal.asm`) | Target Upgrade (Specs) |
| :--- | :--- | :--- |
| **Window & Chrome Geometry** | Opens `720×480` (`min 320×200`); `38 pt` HeaderBar with tabs jammed into the center and `+` on the left; no Find button; no TabBar; `PAD_X = 8`, `PAD_Y = 6`. | Default `1024×700` (`min 600×400`); dedicated **`40 pt` HeaderBar** (close-left, strictly centered bold title, conditional `+` when TabBar hidden, Find toggle, Settings popover, maximize-right) + dedicated **`34 pt` TabBar** below it; `PAD_X = 9`, `PAD_Y = 0`. |
| **TabBar & Tab Ergonomics** | Tabs inline in HeaderBar with trailing `×`, `Ctrl+PageUp/Down` only, no closed-tab history, no `Alt` tab switching or badges. | Recessed TabBar track (`#232323` Dark / `#DEDEDE` Light), raised rounded active tab card (`#323232` / `#F7F7F7`), **leading `×`** on each tab, flush-left `+`, trailing **Closed Tabs** MRU popover, **`Alt+1..9`** switching + **`Alt`-hold (`500 ms`) / `Alt+0`** `(1) …` tab index badges. |
| **Color Schemes & ANSI 16/256/RGB** | Wrong BG/FG for Elementary Dark (`#1E1E1E`/`#EAEAEA`) and High Contrast (black-on-white inverted to dark); single hardcoded non-elementary `ansi_16_color` baked into cells at parse time (does not re-theme!). | Exact elementary OS 8 **19-color palettes** (16 ANSI + BG + FG + Cursor `#839496`) for **Elementary Dark**, **Solarized Light**, **Solarized Dark**, and **High Contrast** (light chrome!); tagged `COLOR_ANSI16` inside `Cell` for instant live re-theming; full SGR 16/256/24-bit RGB + Italic/Strike/Conceal. |
| **Settings Popover & Zoom** | `216×166 pt` menu with `Text Size - / % / +` (`9..22 pt` steps) + 4 list rows; no Follow System Style, no circular swatches, no toggles, no cursor selector, no zoom pill. | `300 pt` elementary Settings Popover: linked `- / 100% / +` zoom capsule (`25%–400%`, `10%` step) + transient **`1500 ms` Zoom overlay pill** (`SYS_PORT_TIMER`), **Follow System Style** switch, 4 **circular `28 pt` swatches**, **Cursor Shape** segmented selector (`Block` \| `I-Beam` \| `Underline`), and switches for **Natural Copy/Paste**, **Unsafe Paste Alert**, and **Auto-hide Tab Bar**. |
| **Unsafe Paste Protection** | `EVENT_CLIPBOARD_DATA` writes clipboard bytes straight to shell without validation or `\x1b[201~` sanitization. | Pure-Hydro 3-rule validator (multi-line/chaining, `sudo`/`doas`/`run0`/`pkexec`/`su `, destructive/force flags) + `\x1b[201~` sanitization + in-window elementary safety confirmation sheet (`"Don't Paste"` default vs `.destructive` `"Paste Anyway"` + checkbox). |
| **Clipboard, Output & Cursor** | Only `Ctrl+Shift+C/V`; no `Alt+C` / `Alt+U`; block-only accent cursor; no `DECSCUSR`; 5-item context menu missing `Copy Last Output`, `Clear Screen`, `Reset`. | **Natural Copy/Paste** (`Ctrl+C` copies when selection active, else `0x03`; `Ctrl+V` pastes), **`Alt+C`** Copy Last Output + **`Alt+U`** Scroll to Last Command, **3 cursor shapes** (`Block`/`I-Beam`/`Underline`, focused & unfocused) + `DECSCUSR`, upgraded right-click menu (`Copy`, `Copy Last Output`, `Paste`, `Select All`, `Clear Screen`, `Reset`). |
| **Search Bar** | Slide-down `32 pt` bar without HeaderBar toggle, cyclic wrap toggle, `Ctrl+G`/`Ctrl+Down`, or no-match error tint. | `38 pt` slide-down bar wired to HeaderBar `edit-find-symbolic` toggle, `go-down`/`go-up` + **Cyclic wrap** toggle, `Ctrl+G`/`Ctrl+Down`/`Ctrl+Shift+G`/`Ctrl+Up` (registered only while search is open), Strawberry `.error` tint on `0` matches. |

---

## 2. Memory, Capability & Process Architecture (Zero Bloat)

- **Job Quota Discipline (`32 MiB` bounded Job in `user/emerald/session/emerald.asm`):**
  - Keep `MAX_TABS = 4` (current BSS for `term_cells` + `term_scrollback` + `term_alt_cells` = `4 × 102,400 × 16 B` = `6.25 MiB`), leaving ample headroom for a `1024×700 @ 2×` Retina double-buffered `VmObj` (`22.9 MiB`) inside the `32 MiB` Job limit. `Alt+1..4` select tabs `0..3`, and `Alt+9` always selects `tab_count - 1`.
  - Keep `sizeof(Cell) == 16` (`const assert(sizeof(Cell) == 16)` unchanged) by using a high-byte tag in `fg_argb` / `bg_argb`:
    - `0x00000000`: `COLOR_DEFAULT` (resolved to active scheme `fg` / `bg` at paint time)
    - `0x01000000 | idx` (`0..15`): `COLOR_ANSI16` (resolved dynamically against the active scheme's 16-color ANSI palette at paint time — zero stale colors on theme switch!)
    - `0xFFrrggbb`: literal 24-bit TrueColor or xterm-256 indices `16..255` (cube + grayscale ramp).
- **Capability Slot Discipline (`app.toml` unchanged):**
  - Slot 3 `HANDLE_WINDOW`, Slot 4 `HANDLE_FONTS` (RO), Slot 5 `HANDLE_ICONS` (RO), Slot 6 `HANDLE_BUNDLE` (RO), Slot 7 `HANDLE_SHELL_IO` (optional `ByteStream` via `permissions = ["console_stream"]`).
  - **Tab 0 stays bound to `HANDLE_SHELL_IO`.** Secondary tabs (`1..3`) run as full local VT500 panes in Terminal-only scope (no breaking changes to `emerald.asm`, `shell.exe`, or `overseer.exe`).
  - **Future Multi-Shell Extension (Optional Follow-Up, Out of Terminal-Only Scope):** When multi-shell spawning is desired, add one bounded RPC in `user/lib/emerald/protocol.asm` (`SHELL_SPAWN_CONSOLE = 217`) handled by `user/emerald/session/emerald.asm`: Emerald creates a fresh `ByteStream` pair, launches a child `shell.exe` bound to the server end inside the session Job, and transfers the client end via `GRANT_MOVE` back to `Terminal.app`, which binds it to `KEY_SHELL_BASE + tab_idx` on its existing single master `Port`. Zero PTY/termios/POSIX plumbing required.
- **0% Idle CPU Timers (`terminal.asm`):**
  - Extend `Port` keys on `rt.port_h` with two on-demand one-shot kernel timers (`sc.SYS_PORT_TIMER` / `sc.SYS_PORT_CANCEL`):
    - `KEY_ZOOM_TIMER = 3`: armed for `now_ns + 1_500_000_000` (`1500 ms`) on zoom change; cancelled on tab switch or re-armed on repeated zoom steps.
    - `KEY_ALT_BADGE_TIMER = 4`: armed for `now_ns + 500_000_000` (`500 ms`) on `Left Alt` key-down when `alt_changes_tab != 0 && tab_count > 1`; cancelled on `Alt` release, any other key, or focus loss.
- **Icon Pack Check (`tools/mkicons.py`):**
  - Already in `core_icons.vpk`: `window-close-symbolic`, `window-maximize-symbolic`, `window-restore-symbolic`, `list-add-symbolic`, `edit-find-symbolic`, `edit-clear-symbolic`, `open-menu-symbolic`, `object-select-symbolic`, `dialog-warning`, `go-up-symbolic`, `pan-down-symbolic`, `pan-up-symbolic`, `view-refresh-symbolic`.
  - Add `go-down-symbolic`, `document-open-recent-symbolic`, `zoom-in-symbolic`, `zoom-out-symbolic`, `media-playlist-repeat-symbolic`, and `media-playlist-repeat-disabled-symbolic` to `CORE_ICONS` in `tools/mkicons.py` (where present in `assets/emerald/icons/src`), while keeping clean symbolic/vector fallbacks in `terminal_core.hydro` (`pan-down-symbolic`, `view-refresh-symbolic`, `-`/`+` glyphs) so `Terminal.app` never renders missing boxes.

---

## 3. Phased Implementation Plan (Delta-Focused)

### Phase 1 — Chrome Architecture: Theme-Matched `40 pt` HeaderBar + Dedicated `34 pt` TabBar

**Files:** `user/apps/terminal/terminal.asm`, `user/apps/terminal/terminal_core.hydro`

1. **Window Defaults (`terminal.asm`):**
   - Update `OpenRequest` defaults from `720×480` (`min 320×200`) to `1024×700` (`min 600×400`) matching `design-spec.md §2.1`.
   - Update `core.init` initial dimensions and set `HEADER_HEIGHT_PT = 40`, `TABBAR_HEIGHT_PT = 34`, `SEARCH_HEIGHT_PT = 38`, `PAD_X_PT = 9`, `PAD_Y_PT = 0`.
2. **`40 pt` Compact HeaderBar (`paint_header` & `hit_header_button`):**
   - Strictly centered bold window title (`FACE_SANS_SEMIBOLD`, `13 pt`, clipped between left and right control clusters) showing active tab title (`OSC 0/2` → CWD basename → `"Terminal"`).
   - **Start (left):** `CHROME_CLOSE` (`window-close-symbolic`, `24×24 pt` circular hover/press target).
   - **End (right, inner → outer):**
     1. `CHROME_HDR_NEW_TAB` (`list-add-symbolic`): drawn and hit-tested **only** when `tab_bar_visible(st) == false` (i.e., `st.auto_hide_tab_bar != 0 && st.tab_count == 1`).
     2. `CHROME_FIND` (`edit-find-symbolic`): toggles inline Search bar; displays recessed circular active well whenever `st.search_open != 0`.
     3. `CHROME_MENU` (`open-menu-symbolic`): opens/closes Settings Popover; shows active recessed well while open.
     4. `CHROME_MAXIMIZE` (`window-maximize-symbolic` / `window-restore-symbolic`).
   - Window chrome polarity follows `SchemeColors.is_light`: `#2B2B2B` (focused) / `#262626` (unfocused) in Dark; `#EBEBEB` (focused) / `#F2F2F2` (unfocused) in Light; crisp `1 px` bottom hairline.
3. **Dedicated `34 pt` TabBar (`paint_tab_bar` & `hit_tab_bar`):**
   - Rendered at `y = header_h_px` whenever `tab_bar_visible(st) == true` (`auto_hide_tab_bar == 0 || tab_count > 1`). `viewport_top_px(st)` computes `header_h_px + tabbar_h_px + search_h_px` cleanly.
   - **Track:** Recessed `#232323` (Dark) / `#DEDEDE` (Light) + `1 px` bottom hairline.
   - **Start button (`+`):** Flush-left `34×34 pt` flat button (`CHROME_TAB_ADD`, `list-add-symbolic`).
   - **Compact non-expanding tabs:** `120–220 pt` width; active tab drawn as raised rounded card (`#323232` Dark / `#F7F7F7` Light, `3 pt` vertical inset, `4 pt` corner radius, `1 px` crisp border); inactive tabs transparent with subtle hover wash and faint vertical separator.
   - **Leading close `×`:** Placed on the **left** side of each tab (`22×22 pt` hit target, `window-close-symbolic`), always visible on active tab and revealed on hover for inactive tabs.
   - **Trailing Closed Tabs button:** Flush-right `34×34 pt` button (`CHROME_CLOSED_TABS`, `document-open-recent-symbolic` / fallback `view-refresh-symbolic`), dimmed (`0.35` opacity) when `st.closed_tab_count == 0`. Clicking opens a borderless popover listing up to `8` recently closed tab titles/CWDs (`ClosedTabEntry[8]` MRU stack); selecting an entry reopens a tab and pops that entry.
   - **Tab Switching & Number Badges:**
     - `Alt+1..8` jump to tab `0..7` (if `< tab_count`), `Alt+9` jumps to `tab_count - 1`, `Ctrl+Tab` / `Ctrl+Shift+Tab` + `Ctrl+PageUp/PageDown` wrap around, `Ctrl+Shift+D` duplicates active tab.
     - `Left Alt` key-down starts `KEY_ALT_BADGE_TIMER` (`500 ms`) via `ACTION_ARM_TIMER` (and `Alt+0` reveals immediately): sets `st.show_tab_badges = 1`, prefixing each tab label with `(1) `, `(2) `, … .
     - **Important `on_key` fix:** Inspect `Alt` `KEY_UP` (`(ev.key_flags & KEY_DOWN) == 0`) **before** the non-down early return so releasing `Alt` immediately cancels `KEY_ALT_BADGE_TIMER` and strips badges!

---

### Phase 2 — Exact elementary OS 8 Palettes, SGR Completeness, Settings Popover & `1500 ms` Zoom Overlay

**Files:** `user/apps/terminal/terminal_core.hydro`, `user/apps/terminal/terminal.asm`

1. **Exact 19-Color Palettes & Dynamic Live Re-Theming:**
   - Replace `resolve_scheme` and `ansi_16_color` with scheme-indexed lookup `resolve_ansi16(scheme: u32, idx: u32): u32` using exact elementary OS 8 hex values:
     - **Elementary Dark (`0`, default):** Chrome Dark (`#2B2B2B`/`#262626`, TabBar `#232323`/`#323232`), BG `#2E2E2E`, FG `#A5A5A5`, Cursor `#839496`, ANSI 0–15: `#073642`, `#DC322F`, `#859900`, `#B58900`, `#268BD2`, `#D33682`, `#2AA198`, `#EEE8D5`, **`#5E5C64`**, `#DC322F`, `#586E75`, `#657B83`, `#839496`, `#6C71C4`, `#93A1A1`, `#FDF6E3`.
     - **Solarized Light (`1`):** Chrome Light (`#EBEBEB`/`#F2F2F2`, TabBar `#DEDEDE`/`#F7F7F7`), BG `#FDF6E3`, FG `#586E75`, Cursor `#839496`, ANSI 8 = `#002B36`.
     - **Solarized Dark (`2`):** Chrome Dark (`#2B2B2B`/`#262626`, TabBar `#232323`/`#323232`), BG `#002B36`, FG `#93A1A1`, Cursor `#839496`, ANSI 8 = `#93A1A1`.
     - **High Contrast (`3`):** Chrome Light (`#EBEBEB`/`#F2F2F2`, TabBar `#DEDEDE`/`#F7F7F7`), BG `#FFFFFF`, FG `#333333`, Cursor `#839496`, ANSI 8 = `#002B36`.
   - Store `COLOR_ANSI16 | idx` (`0x01000000 | idx`) in `Cell.fg_argb`/`bg_argb` for SGR `30–37`, `40–47`, `90–97`, `100–107`, and `38;5;0..15` / `48;5;0..15`. Resolve dynamically inside `paint_row` so switching themes re-colors all visible & scrollback cells instantaneously.
   - Keep full xterm-256 (`16–231` 6×6×6 RGB cube, `232–255` grayscale) and 24-bit TrueColor (`38;2;r;g;b` / `48;2;r;g;b` → `0xFFrrggbb`).
   - Add `ATTR_ITALIC` (`1 << 4`), `ATTR_STRIKE` (`1 << 5`), `ATTR_CONCEAL` (`1 << 6`) + SGR off-codes `23`, `28`, `29` (render strikethrough line at `ry + (rh >> 1)`, suppress glyph drawing when concealed).
2. **Follow System Style (`follow_system_style: u8`, default `0`):**
   - When toggled ON, `effective_scheme(st)` maps `st.theme == THEME_LIGHT` → `SCHEME_SOL_LIGHT` and `st.theme == THEME_DARK` → `SCHEME_ELEM_DARK`, automatically updating on Porygon `EVENT_CONFIGURED` theme changes.
3. **Percentage Zoom (`25%–400%`, `10%` step) + Transient `1500 ms` Zoom Overlay Pill:**
   - Replace `st.font_pt` with per-tab `tab.zoom_pct: u32` (default `100`, range `25..400`, step `10`) plus `st.default_zoom_pct` (inherited by new tabs). Compute `mono_ppem_q6 = ((11 * zoom_pct * scale_q16) + 51200) / 102400` (clamped `>= 6 * 64`).
   - Wire `Ctrl++` / `Ctrl+=` / `Ctrl+KP_Add`, `Ctrl+-` / `Ctrl+KP_Subtract`, `Ctrl+0` / `Ctrl+KP_0`, `Ctrl + POINTER_SCROLL`, and Settings Popover `- / 100% / +`.
   - Any zoom change sets `st.zoom_overlay_active = 1`, formats `"Zoom: <N>%"`, and returns `ACTION_RECONFIG_ZOOM` so `terminal.asm` recalculates metrics, arms `KEY_ZOOM_TIMER` (`1500 ms`), and repaints.
   - Render `paint_zoom_overlay`: bottom-right pill (`6 pt` inset, `4 pt` radius, `rgba(30,30,30,0.88)` fill, `1 px` `rgba(255,255,255,0.14)` border, `12 pt` Inter Medium `#FFFFFF`). Hide immediately on `KEY_ZOOM_TIMER` expiry or `switch_tab`.
4. **Upgraded Settings Popover (`300 pt` wide, anchored below `CHROME_MENU`):**
   - **Section 1:** Linked homogeneous 3-button zoom capsule (`−` | `100%` | `+`, `12 pt` side margins).
   - *(1 px hairline)*
   - **Section 2:** `Follow System Style` pill switch + collapsible row of **4 circular `28 pt` color swatches** (`#FFFFFF` High Contrast, `#FDF6E3` Solarized Light, `#2E2E2E` Dark, `#002B36` Solarized Dark — hidden when `Follow System Style` is ON), with `1 px` crisp ring border and contrasting `object-select-symbolic` checkmark (`#333333` / `#586E75` / `#A5A5A5` / `#93A1A1`).
   - *(1 px hairline)*
   - **Section 3:** Segmented **Cursor Shape** control (`Block` \| `I-Beam` \| `Underline`) with Aqua-accented active segment.
   - *(1 px hairline)*
   - **Section 4:** Toggle switch rows (13 pt Medium label + trailing pill switch + 11 pt muted subtitle):
     - **Natural Copy/Paste** — *"Shortcuts don't require Shift; may interfere with CLI apps"*
     - **Unsafe Paste Alert** — *"Warn when pasted text contains multiple or administrative commands"*
     - **Auto-hide Tab Bar** — *"Hide the tab bar when there is only one tab"*

---

### Phase 3 — Unsafe Paste Protection & In-Window Safety Confirmation Sheet

**Files:** `user/apps/terminal/terminal_core.hydro`, `user/apps/terminal/terminal.asm`

1. **Pure-Hydro Paste Staging & Risk Validator (`core.stage_paste`):**
   - Add bounded fields to `State`:
     - `unsafe_paste_alert: u8` (default `1`)
     - `paste_dialog_open: u8`, `paste_risk_mask: u8`, `paste_dialog_hover: i8` (`-1`, `0` = checkbox, `1` = Don't Paste, `2` = Paste Anyway)
     - `paste_pending_len: u32`, `paste_pending_buf: [1024]u8`
   - When `terminal.asm` receives `EVENT_CLIPBOARD_DATA`, instead of writing raw bytes directly to `write_shell_bytes`, it calls `core.stage_paste(st, payload_ptr, payload_len) -> action`:
     - Copies UTF-8 payload into `paste_pending_buf` (stripping any embedded `0x1B "[201~"` sequence when `tab.bracketed_paste != 0` to prevent bracketed-paste breakout).
     - Runs all 3 independent spec heuristics (`functionality-spec.md §4.4`):
       1. `PASTE_RISK_MULTI` (`1 << 0`): contains `\n` at any index `< len - 1` (single trailing `\n` does **not** trigger) OR contains `&`, `|`, or `;`.
       2. `PASTE_RISK_ELEV` (`1 << 1`): contains exact substring `"sudo "`, `"doas "`, `"run0 "`, `"pkexec "`, or `"su "` (trailing space avoids `"suspend"` false positives).
       3. `PASTE_RISK_FORCE` (`1 << 2`): contains exact space/tab/newline-delimited token `-f`, `--force`, `-y`, `--yes`, `--assume-yes`, or `--interactive=never` (avoids `"--yellow"` false positives).
     - If `st.unsafe_paste_alert == 0` or `risk_mask == 0` → returns `ACTION_COMMIT_PASTE` immediately.
     - Otherwise sets `st.paste_dialog_open = 1`, `st.paste_risk_mask = risk_mask`, `st.dirty_full = 1`, and returns `ACTION_REPAINT`.
2. **In-Window Elementary Safety Confirmation Sheet (`paint_unsafe_paste_dialog`):**
   - Rendered atop the surface over a `rgba(0,0,0,0.45)` dim scrim, centered (`min(480 pt, log_w - 32 pt)` wide, `6 pt` radius, elevation shadow, theme-matched surface & `1 px` border):
     - `48×48 pt` `dialog-warning` icon on the top-left.
     - Bold primary heading(s) matching exact spec copy (stacked for every bit set in `paste_risk_mask`).
     - Secondary copy: *"Copying commands into Terminal can be dangerous. Be sure you understand what each part of the pasted text does before continuing."*
     - Recessed monospace preview well (`#262E32` Dark / `#EFEFEF` Light, `4 pt` radius, `1 px` border) displaying up to 4 wrapped/clipped lines of the trimmed payload.
     - Interactive checkbox `[✓] Show paste protection warnings` live-bound to `st.unsafe_paste_alert`.
     - Right-aligned action row (`6 pt` gap):
       - **`Don't Paste`** (neutral default button; `Enter` and `Escape` both safely cancel and clear `paste_pending_len = 0`).
       - **`Paste Anyway`** (`.destructive-action`: Strawberry Red `#C6262E` fill, `#A10705` hover/press, `#FFFFFF` text → closes dialog and returns `ACTION_COMMIT_PASTE`).
3. **Host Commit Path (`terminal.asm`):**
   - `ACTION_COMMIT_PASTE` pulls staged bytes via `core.take_pending_paste(st, clip_buf, 1024)` and writes them (wrapped in `\x1b[200~` … `\x1b[201~` if `active_tab_bracketed_paste != 0`) via `write_shell_bytes`.

---

### Phase 4 — Natural Copy/Paste, Cursor Shapes (`DECSCUSR`), `Alt+C` Copy Last Output & Context Menus

**Files:** `user/apps/terminal/terminal_core.hydro`, `user/apps/terminal/terminal.asm`

1. **Natural Copy/Paste (`natural_copy_paste: u8`, default `1`):**
   - In `on_key` (when `has_ctrl && !has_shift && !has_alt` and search/dialog are closed):
     - `HID_KEY_C`: if `st.natural_copy_paste != 0 && tab.sel_active != 0` → return `ACTION_CLIPBOARD_COPY` (consumes key, keeps shell running); else fall through to `translate_key_mode` (`0x03` / `SIGINT`) and mark `tab.last_key_was_return = 1`.
     - `HID_KEY_V`: if `st.natural_copy_paste != 0` → snap `tab.scroll_offset = 0`, return `ACTION_CLIPBOARD_PASTE` (validated via Phase 3).
   - `Ctrl+Shift+C`, `Ctrl+Shift+V`, and `Ctrl+Shift+A` (Select All) always work regardless of toggle.
2. **Cursor Shape Selector (`Block` | `I-Beam` | `Underline`) + `DECSCUSR`:**
   - Add `st.cursor_shape: u8` (`0` = Block, `1` = I-Beam, `2` = Underline) and per-tab `tab.decscusr_shape: u8` (`0` = inherit, `1` = Block, `2` = I-Beam, `3` = Underline).
   - In `handle_csi`, accept `ev.inter_cnt == 1 && ev.inter == (' ' as u8) && fb == ('q' as u8)`: map `p0 == 0` → inherit, `1|2` → Block, `3|4` → Underline, `5|6` → I-Beam.
   - Update `paint_row` cursor rendering to use `scm.cursor` (`#839496`) rather than accent blue, matching `design-spec.md §4.4`:
     - **Block:** filled `#839496` cell with `scm.bg` glyph when focused; `1 px` hollow `#839496` outline when unfocused.
     - **I-Beam:** solid `2 px` leading vertical bar (`#839496`) when focused; `1 px` dimmed bar when unfocused.
     - **Underline:** solid `2 px` bottom horizontal bar (`#839496`) when focused; `1 px` dimmed bar when unfocused.
3. **`Alt+C` Copy Last Output & `Alt+U` Scroll to Last Command:**
   - Track per-tab virtual lines: `cmd_start_vline: i32`, `cmd_end_vline: i32`, `cmd_resized: u8`, `last_key_was_return: u8`, `scroll_cmd_ready: u8`.
   - Shift `cmd_start_vline` and `cmd_end_vline` down by `1` on scrollback ring eviction in `push_scrollback_row` (clamping/invalidating cleanly at `< 0`).
   - On first printable key or `Up`/`Down` while `tab.last_key_was_return != 0`: record `cmd_start_vline = (sb_count + cursor_y) as i32`, clear `cmd_resized = 0`, `last_key_was_return = 0`.
   - On `Enter`: set `cmd_end_vline = (sb_count + cursor_y) as i32`, `last_key_was_return = 1`, `scroll_cmd_ready = 1`.
   - On `recalc_metrics` when `cols` or `rows` actually change: set `cmd_resized = 1` across tabs.
   - Export `core.copy_last_output(st, out_buf, cap): u32` extracting `[cmd_start_vline .. current_vline - 1]` with trailing `\n`; bind `Alt+C` and Context Menu → *Copy Last Output* to `ACTION_COPY_LAST_OUTPUT`.
   - Bind `Alt+U` to scroll viewport upward to `cmd_end_vline` and clear `scroll_cmd_ready = 0`.
4. **Upgraded Context Menus & Search Bar Polish:**
   - **Terminal Viewport Context Menu (`Right-Click`):**
     - Group 1: `Copy` (`Ctrl+Shift+C`, dimmed if no selection), `Copy Last Output` (`Alt+C`, dimmed if unavailable), `Paste` (`Ctrl+Shift+V`), `Select All` (`Ctrl+Shift+A`).
     - *(1 px hairline separator)*
     - Group 2: `Clear Screen` (`Ctrl+Shift+L` — clears visible viewport keeping scrollback intact), `Reset` (`Ctrl+Shift+K` — performs full VT500 `RIS`, clears screen/modes/alt-screen/selection).
   - **Tab Context Menu (`Right-Click` on any tab in TabBar):**
     - `Duplicate Tab` (`Ctrl+Shift+D`), *(separator)*, `Close Tabs to the Right`, `Close Other Tabs`, `Close Tab` (`Ctrl+Shift+W`).
   - **Inline Search Bar (`38 pt`):**
     - Linked `<search-field>` + `Next` (`go-down-symbolic` / `pan-down-symbolic`) + `Prev` (`go-up-symbolic`) + **Cyclic wrap toggle** (`st.search_cyclic`, default `0`) + trailing `Close` (`window-close-symbolic`).
     - Support `Ctrl+G` / `Ctrl+Down` (Next) and `Ctrl+Shift+G` / `Ctrl+Up` (Prev) **only** while `st.search_open != 0`.
     - Apply `.error` Strawberry border (`#C6262E`) and subtle translucent fill (`rgba(198,38,46,0.12)`) when `st.search_len > 0 && st.search_matches == 0`.
     - Add `Ctrl+Backspace` → `0x1B 0x7F` (delete previous word) in `translate_key_mode`.

---

## 4. Exact Interface Contracts (`terminal_core.hydro` ↔ `terminal.asm`)

Keep the ABI boundary between Hydro and Kyogre minimal, explicit, and zero-allocation:

| New / Updated Export in `terminal_core.hydro` | Purpose |
| :--- | :--- |
| `ACTION_ARM_TIMER = 10` (`aux = (timer_key << 16) \| ms`) | Arms `KEY_ZOOM_TIMER` (`1500 ms`) or `KEY_ALT_BADGE_TIMER` (`500 ms`) via `SYS_PORT_TIMER`. |
| `ACTION_CANCEL_TIMER = 11` (`aux = timer_key`) | Cancels pending timer via `SYS_PORT_CANCEL`. |
| `ACTION_COMMIT_PASTE = 12` | Host reads staged sanitized payload via `core.take_pending_paste` and writes to shell (with bracketed paste if active). |
| `ACTION_COPY_LAST_OUTPUT = 13` | Host reads last command + output via `core.copy_last_output` and calls `window.clipboard_set`. |
| `ACTION_RECONFIG_ZOOM = 14` | Host runs `core.recalc_metrics`, arms `KEY_ZOOM_TIMER` (`1500 ms`), and calls `flush_frame`. |
| `stage_paste(st, ptr, len): u32` | Sanitizes `\x1b[201~`, evaluates 3 unsafe-paste rules, opens safety sheet or returns `ACTION_COMMIT_PASTE`. |
| `take_pending_paste(st, out_buf, cap): u32` | Drains staged paste bytes on safe pass or `"Paste Anyway"` confirmation. |
| `copy_last_output(st, out_buf, cap): u32` | Extracts UTF-8 lines `[cmd_start_vline .. current_vline - 1]` + `\n`. |
| `on_timer(st, timer_key, now_ns): u32` | Handles `KEY_ZOOM_TIMER` (hide pill) and `KEY_ALT_BADGE_TIMER` (show `(1)..(N)` badges); returns `1` if repaint needed. |

*(Every new function in `terminal.asm` MUST declare an explicit `contract` block verified by `kyogre check --contracts --target sysv_x64,aapcs64`.)*

---

## 5. Step 6 Validation Checklist

No wave is green until every check below passes cleanly with zero warnings or skipped architecture gates:

### A. Hydro Compilation & Dual-Arch Static Contract Proofs
- [ ] Recompile portable Hydro core cleanly:
  ```bash
  .kyogre-pinned/hydro compile -t portable -I . user/apps/terminal/terminal_core.hydro -o user/apps/terminal/terminal_core.asm
  ```
- [ ] Prove dual-arch ABI & stack contracts on `terminal.asm` and Emerald client transport:
  ```bash
  .kyogre-pinned/kyogre check --contracts --target sysv_x64,aapcs64 user/lib/emerald/client.asm
  .kyogre-pinned/kyogre check --contracts --target sysv_x64,aapcs64 user/apps/terminal/terminal.asm
  ```
- [ ] Verify kernel `G0`–`G5` gates (`<= 30,000 LOC`, `stack_max <= 12 KiB`, `--no-simd`, `0` RWX pages, acyclic `L0`–`L5` DAG):
  ```bash
  make check
  ```

### B. Dual-Arch GEX1 Build & Strict W^X Verification
- [ ] Build both `x86_64` and `aarch64` `terminal.exe` binaries, `.app` bundles, and full OS images:
  ```bash
  make build/x64/terminal.exe build/arm64/terminal.exe build/x64/apps/Terminal.app build/arm64/apps/Terminal.app
  make all
  ```
- [ ] Assert strict W^X (`0` RWX pages) on both architecture binaries:
  ```bash
  python3 tools/ci/check_gex_wx.py --arch x86_64 --kind user build/x64/terminal.exe
  python3 tools/ci/check_gex_wx.py --arch aarch64 --kind user build/arm64/terminal.exe
  ```
- [ ] Verify `Terminal.app` BSS + `1024×700 @ 2×` backing VmObj stays comfortably within Emerald's `32 MiB` Job quota (`MAX_TABS = 4`, `sizeof(Cell) == 16`).

### C. Host Unit Test Suite (`user/tests/terminal_host_test.asm`)
- [ ] Build and run a dedicated host test exercising `terminal_core.asm` directly on `sysv_x64`:
  - **Palettes & SGR:** Assert exact hex outputs for all 4 schemes (`#2E2E2E`/`#A5A5A5`, `#FDF6E3`/`#586E75`, `#002B36`/`#93A1A1`, `#FFFFFF`/`#333333`, cursor `#839496`), verify switching schemes dynamically re-colors `COLOR_ANSI16` cells without re-parsing, verify 256-color (`38;5;n`) and 24-bit TrueColor (`38;2;r;g;b`) + `DECSCUSR`.
  - **Unsafe Paste Validator:** Assert safe pass for `"ls -la\n"` (trailing newline allowed), `"suspend"`, `"--yellow"`; assert trigger + exact risk mask bits for `"a\nb"`, `"a && b"`, `"a | b"`, `"a; b"`, `"sudo rm -rf /"`, `"doas id"`, `"apt install -y foo"`, `"rm -f x"`, and verify `\x1b[201~` is stripped in bracketed paste mode. Assert `"Don't Paste"` / `Esc` / `Enter` drops payload and `"Paste Anyway"` returns `ACTION_COMMIT_PASTE`.
  - **Natural Copy/Paste & Output:** Assert `Ctrl+C` returns `ACTION_CLIPBOARD_COPY` when selection active (and `0x03` when empty or toggle OFF); assert `Ctrl+V` triggers paste when toggle ON; assert `Alt+C` extracts exact last command output and disables after column resize.
  - **HeaderBar, TabBar, Zoom & Timers:** Assert `40 pt` HeaderBar + `34 pt` TabBar hitboxes, conditional HeaderBar `+` only when `auto_hide_tab_bar == 1 && tab_count == 1`, Closed Tabs MRU push/restore, `Alt+1..9` jumps, `Alt`-hold timer arm/expire/release badge cleanup, and `1500 ms` Zoom pill arm/extend/expire + immediate hide on tab switch.

### D. Live QEMU Desktop E2E & Visual Verification
- [ ] Run Emerald end-to-end suite (`make test-emerald`) confirming `Terminal.app` launches with Tab 0 bound to `HANDLE_SHELL_IO`, renders zero visual corruption, and idles at `0%` CPU.
- [ ] Visually inspect rendered screenshots across **Elementary Dark**, **Solarized Light**, **Solarized Dark**, and **High Contrast**:
  - Compact `40 pt` HeaderBar (centered title, close-left, Find/Settings/Maximize-right, conditional `+`), `34 pt` TabBar (recessed track, rounded active card, leading `×`, `+`, Closed Tabs button, `(1) (2)` badges on `Alt`-hold).
  - Settings Popover (linked zoom capsule, Follow System Style, 4 circular swatches, Cursor Shape selector, switches) + floating bottom-right `"Zoom: 120%"` pill.
  - Unsafe Paste safety sheet (`dialog-warning` icon, monospace payload preview, checkbox, `"Don't Paste"` vs red `"Paste Anyway"`).
  - Right-click context menu (`Copy`, `Copy Last Output`, `Paste`, `Select All`, `Clear Screen`, `Reset`) and slide-down Search bar (including cyclic wrap toggle and no-match error tint).

### E. Multi-Repo Submodule Hygiene
- [ ] Commit and push `user/apps/terminal/` (`sharkkhq/terminal`) first, then commit and push the updated submodule pointer + `docs/apps/terminal/implementation-plan.md` in the root repo to `sharkkhq/ruby` (`origin`).
