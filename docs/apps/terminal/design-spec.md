# Terminal — Visual & UX Design Specification

**Document Type:** Clean-Room Visual & Interaction Design Specification  
**Target Application:** `/apps/Terminal.app` (`user/apps/terminal/`, Hydro + Kyogre native VT500 emulator on Emerald / Milotic)  
**Visual Benchmark:** elementary OS 8 (Pantheon) Terminal — 1:1 visual craft, proportions, typography, color harmony, and safety-first ergonomics  
**Status:** Authoritative Design Reference

---

## 1. Design Philosophy & Visual Identity

Terminal pairs distraction-free command-line density with calm, tactile Pantheon craft:

- **Chrome matched to the viewport:** The CSD `HeaderBar` and `TabBar` automatically follow the active color scheme's light/dark polarity (`Elementary Dark` and `Solarized Dark` use dark chrome; `Solarized Light` and `High Contrast` use light chrome; `Follow System Style` pairs desktop Dark → `Elementary Dark` and desktop Light → `Solarized Light`).
- **Zero wasted viewport columns:** Scrollbars float as translucent overlays over the trailing margin rather than reserving permanent gutter space; the search bar and zoom indicator appear transiently and never reflow the character grid.
- **Forgiving by default:** Destructive actions (closing a tab/window with a running foreground process, resetting an active session, or pasting multi-line / administrative / force-flag commands) surface plain-English `MessageDialog` confirmations with safe default focus on the non-destructive action.
- **Direct manipulation everywhere:** Tabs support drag-to-reorder and tear-off into new windows; dropping a folder onto the `+` button opens a new tab at that directory; dropping a file or folder onto an existing tab changes directory (`cd`); dropping files into the terminal canvas inserts shell-quoted paths.

---

## 2. Window Geometry, Sizing & Chrome

### 2.1 Window Dimensions & Grid Derivation

| Property | Value | Notes |
| :--- | :--- | :--- |
| **Default window size** | `1024 × 700 pt` | Persisted on clean exit (`window-width`, `window-height`, `is-maximized`) |
| **Default grid capacity** | `~110–120 cols × 34–38 rows` | At `1024 × 700 pt` with `10–11 pt` Roboto Mono (`100%` zoom) and visible TabBar |
| **Standard VT500 baseline** | `80 × 24` cells | Minimum comfortable layout target (~`660 × 440 pt` at `100%` zoom) |
| **Minimum window size** | `600 × 400 pt` | Hard floor; prevents HeaderBar, Search bar, and TabBar collapse |
| **Window corner radius** | `6 pt` (all four corners) | Standard Porygon CSD mask; `0 pt` when maximized, tiled, or fullscreen |
| **Outer window border** | `1 px` translucent hairline | `rgba(255, 255, 255, 0.08)` inner highlight + `rgba(0, 0, 0, 0.35)` outer stroke in Dark; `rgba(0, 0, 0, 0.18)` in Light |
| **App icon** | `utilities-terminal` | Rendered from `icon.vex` in Wingull, Pelipper, and Multitasking View |
| **Top chrome container** | Raised-border top stack | Combines HeaderBar + TabBar above the terminal viewport with a crisp `1 px` bottom hairline |

### 2.2 Overall Window Wireframe

```text
┌──────────────────────────────────────────────────────────────────────────────┐
│  ×                            terminal: git                    🔍   ⚙   ⤢   │  40–44 pt HeaderBar
├──────────────────────────────────────────────────────────────────────────────┤  1 px hairline
│  + │ ×       terminal       │      ✓ code                                 ⟲  │  34–38 pt TabBar
├──────────────────────────────────────────────────────────────────────────────┤  1 px hairline
│  user@ruby:~/Projects/terminal$ ls                                         ┃ │
│  README.md  app.toml  icon.vex  terminal.asm  terminal_core.hydro          ┃ │  Overlay scrollbar
│  user@ruby:~/Projects/terminal$ █                                          ┃ │  (floats on right,
│                                                                              │   never steals cols)
│                                                                              │
│  ◀ 9 pt                                                             9 pt ▶  │
│                                                           [  Zoom: 120%  ]   │  Transient Zoom pill
└──────────────────────────────────────────────────────────────────────────────┘
```

---

## 3. HeaderBar & TabBar Visual Anatomy

### 3.1 Theme-Matched CSD HeaderBar

The HeaderBar uses elementary's compact `default-decoration` CSD styling (`40–44 pt` height) with strict title centering (`centering_policy = STRICT`).

| Surface Token | Dark Chrome (`Dark` / `Solarized Dark`) | Light Chrome (`Solarized Light` / `High Contrast`) |
| :--- | :--- | :--- |
| **HeaderBar background** | `#2B2B2B` (focused) / `#262626` (unfocused) | `#EBEBEB` (focused) / `#F2F2F2` (unfocused) |
| **HeaderBar bottom hairline** | `rgba(0, 0, 0, 0.45)` (`1 px`) | `rgba(0, 0, 0, 0.14)` (`1 px`) |
| **Title & icon foreground** | `#FFFFFF` (`0.95` focused / `0.55` unfocused) | `#333333` (`0.95` focused / `0.55` unfocused) |
| **Button hover fill** | `rgba(255, 255, 255, 0.08)` (`4 pt` radius) | `rgba(0, 0, 0, 0.06)` (`4 pt` radius) |
| **Toggle active fill (e.g. Find)** | `rgba(255, 255, 255, 0.14)` circular/pill recessed well + subtle inner shadow | `rgba(0, 0, 0, 0.10)` circular/pill recessed well + subtle inner shadow |

#### HeaderBar Control Ordering (Left → Right)

| Region | Order | Control | Symbolic Icon (`16×16 pt`) | Visibility / Dynamic Behavior | Tooltip & Accelerator |
| :--- | :---: | :--- | :--- | :--- | :--- |
| **Start** | 1 | Window Close | `window-close-symbolic` | Always visible (Pantheon close-left CSD rule) | `"Close"` |
| **Center** | 2 | Title / Search Stack | Bold single-line ellipsized label (`13–14 pt`, `600` weight) | Tracks active tab's OSC window title → else active CWD → else `"Terminal"`. Swaps via `SLIDE_UP_DOWN` with inline Search bar when Find is active (see §5). | — |
| **End (innermost)** | 3 | New Tab (Revealer) | `list-add-symbolic` | **Hidden** while TabBar is visible; slides in (`SLIDE_LEFT`) **only** when `Auto-hide Tab Bar` is enabled and `tab_count == 1`. | `"New Tab…"` (`Ctrl+Shift+T`) |
| **End** | 4 | Find Toggle | `edit-find-symbolic` | Toggle button; shows recessed circular active state while search is open. | Closed: `"Find…"` (`Ctrl+Shift+F`)<br>Open: `"Hide find bar"` (`Esc`, `Ctrl+Shift+F`) |
| **End** | 5 | Settings Popover | `open-menu-symbolic` (gear/cog) | Menu button (`can_focus = false`); opens Settings Popover anchored below. | `"Settings"` |
| **End (fullscreen)** | 6 | Exit Fullscreen | `view-restore-symbolic` | Hidden normally; shown only in fullscreen (`F11`) with `margin-start: 12 pt` and window layout reduced to `"close:"`. | `"Exit FullScreen"` (`F11`) |
| **End (outermost)** | 7 | Maximize / Restore | `window-maximize-symbolic` / `window-restore-symbolic` | Hidden in fullscreen; standard Pantheon maximize-right CSD button. | `"Maximize"` / `"Unmaximize"` |

> **Window HeaderBar Context Menu:** Secondary-clicking empty HeaderBar space opens the standard Porygon window menu (*Maximize/Unmaximize*, *Minimize*, workspace moves, *Close*).

---

### 3.2 TabBar Visual Anatomy

Positioned directly below the HeaderBar inside the unified raised-border top chrome (`34–38 pt` height).

| Element | Dark Chrome | Light Chrome | Geometry & Behavior |
| :--- | :--- | :--- | :--- |
| **Tab strip track** | `#232323` (recessed slightly darker than HeaderBar) | `#DEDEDE` (recessed slightly darker than HeaderBar) | Full window width; `1 px` bottom hairline (`rgba(0,0,0,0.45)` Dark / `rgba(0,0,0,0.16)` Light) |
| **Active tab surface** | `#323232` | `#F7F7F7` | Raised card inset `3 pt` vertically, `4 pt` corner radius, crisp `1 px` border (`rgba(255,255,255,0.12)` Dark / `rgba(0,0,0,0.18)` Light); full-contrast label |
| **Inactive tab surface** | Transparent (sits flush on strip track) | Transparent (sits flush on strip track) | Subtle hover wash (`rgba(255,255,255,0.05)` Dark / `rgba(0,0,0,0.04)` Light); `0.72` label opacity; faint `1 px` vertical divider between adjacent inactive tabs |
| **Tab sizing** | Non-expanding compact tabs (`expand_tabs = false`) | Same | Min width `~120 pt`, natural/max width `~220 pt`; horizontal scroll overflow arrows when tabs exceed window width |
| **Tab close button (`×`)** | **Leading (left) side** of tab (`inverted = true`) | Same | `14×14 pt` symbolic `window-close-symbolic` inside `22×22 pt` hit target; always visible on active tab, appears on hover for inactive tabs; subtle circular hover pill |
| **Start action (`+`)** | Flat `list-add-symbolic` button (`34×34 pt`) | Same | Anchored flush-left before first tab. Accepts dropped folder URIs to open a new tab at that directory (`Ctrl+Shift+T`). |
| **End action (Closed Tabs)** | Flat `document-open-recent-symbolic` menu button (`34×34 pt`) | Same | Anchored flush-right. Dimmed (`opacity: 0.35`, non-interactive) when history is empty; stores up to **20** recently closed tab paths (`save-exited-tabs = true`) as a borderless popover list (`has_arrow = false`) that restores tabs in one click. |

#### Tab Labels, Disambiguation & State Indicators

- **Label rules:**
  - When a foreground command is running: displays the program name (e.g., `git`, `vim`, `make`).
  - When idle at shell prompt: displays the basename of the current working directory (e.g., `terminal`, `home`), or `"Terminal"` for `/` or empty paths.
  - **Automatic path disambiguation:** If two or more open tabs share the same directory basename (e.g., `/a/src` and `/b/src`), parent directory segments are prepended progressively until every tab label is unique (`a/src`, `b/src`).
  - Full working directory path is shown as the tab's hover tooltip.
- **Tab State Icons** (placed inline before the tab label on background/inactive tabs; cleared automatically upon selecting the tab and focusing the window):

| State | Trigger | Symbolic Icon (`16×16 pt`) | Visual Accent |
| :--- | :--- | :--- | :--- |
| `NONE` | Idle or active focused tab | None | — |
| `WORKING` | Foreground process active | Optional subtle spinner / none | Clears when process finishes |
| `COMPLETED` | Background tab command exited with status `0` | `process-completed-symbolic` | Lime Green (`#68B723`) circular badge |
| `ERROR` | Background tab command exited non-zero | `process-error-symbolic` | Strawberry Red (`#C6262E`) circular badge |
| `ATTENTION` | Process requested attention (prompt/bell/IPC) | `dialog-question-symbolic` | Accent blue badge + subtle tab attention highlight (`needs_attention = true`) |

- **Quick-Jump Tab Number Badges (`Alt`-hold / `Alt+0`):**
  - Holding `Alt` past the long-press threshold (~`500 ms`) or pressing `Alt+0` prefixes every tab label with its 1-based index: `(1) terminal`, `(2) code`, `(3) docs`.
  - Pressing `Alt+1`..`Alt+8` jumps directly to tabs 1–8; `Alt+9` jumps to the last tab (controlled by `alt-changes-tab`, default `true`). Releasing `Alt` or losing focus removes the prefixes immediately.
- **Auto-Hide Mode:**
  - Setting `tab-bar-behavior`: `Always Show Tabs` (default) vs `Hide When Single Tab`. When hidden on a single tab, the TabBar collapses smoothly to `0 pt` height and the HeaderBar reveals the `+` New Tab button next to the Find icon.

---

## 4. Terminal Viewport Styling

### 4.1 Color Schemes & Exact 16-Color ANSI Palettes

Terminal ships with **four** first-class built-in color schemes (Elementary Dark, Solarized Light, Solarized Dark, and High Contrast) plus a **Custom** palette editor. All color math in Emerald's renderer operates in 12-bit linear light via `user/lib/gfx/`.

> **Upstream Parity Note:** In upstream elementary OS 8 Terminal, the three named presets in `Themes.vala` are `dark`, `solarized-light`, and `high-contrast`, while the `custom` schema defaults (`io.elementary.terminal.gschema.xml`) are **Solarized Dark** (`#002B36` / `#93A1A1`). Exposing **Solarized Dark** directly as a named preset alongside `Elementary Dark`, `Solarized Light`, and `High Contrast` preserves exact upstream hex values while making Solarized Dark one-click accessible.

#### Core Scheme Surfaces & Chrome Coupling

| Scheme | ID | Chrome Polarity | Background | Foreground | Cursor | WCAG Contrast (FG/BG) |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: |
| **Elementary Dark** *(default)* | `dark` | Dark | `#2E2E2E` | `#A5A5A5` | `#839496` | `5.6 : 1` (AA) |
| **Solarized Light** | `solarized-light` | Light | `#FDF6E3` | `#586E75` | `#839496` | `5.0 : 1` (AA) |
| **Solarized Dark** | `solarized-dark` | Dark | `#002B36` | `#93A1A1` | `#839496` | `5.6 : 1` (AA) |
| **High Contrast** | `high-contrast` | Light | `#FFFFFF` | `#333333` | `#839496` | `12.6 : 1` (AAA) |

#### Complete 16-Color ANSI Hex Palettes (Indices `0–15`)

| ANSI Index | Semantic Role | Elementary Dark | Solarized Light | Solarized Dark | High Contrast |
| :---: | :--- | :---: | :---: | :---: | :---: |
| **0** | Black | `#073642` | `#073642` | `#073642` | `#073642` |
| **1** | Red | `#DC322F` | `#DC322F` | `#DC322F` | `#DC322F` |
| **2** | Green | `#859900` | `#859900` | `#859900` | `#859900` |
| **3** | Yellow | `#B58900` | `#B58900` | `#B58900` | `#B58900` |
| **4** | Blue | `#268BD2` | `#268BD2` | `#268BD2` | `#268BD2` |
| **5** | Magenta | `#D33682` | `#D33682` | `#D33682` | `#D33682` |
| **6** | Cyan | `#2AA198` | `#2AA198` | `#2AA198` | `#2AA198` |
| **7** | Light Gray (White) | `#EEE8D5` | `#EEE8D5` | `#EEE8D5` | `#EEE8D5` |
| **8** | Dark Gray (Bright Black) | `#5E5C64` | `#002B36` | `#93A1A1` *(or `#586E75`)* | `#002B36` |
| **9** | Light Red | `#DC322F` | `#DC322F` | `#DC322F` | `#DC322F` |
| **10** | Light Green | `#586E75` | `#586E75` | `#586E75` | `#586E75` |
| **11** | Light Yellow | `#657B83` | `#657B83` | `#657B83` | `#657B83` |
| **12** | Light Blue | `#839496` | `#839496` | `#839496` | `#839496` |
| **13** | Light Magenta | `#6C71C4` | `#6C71C4` | `#6C71C4` | `#6C71C4` |
| **14** | Light Cyan | `#93A1A1` | `#93A1A1` | `#93A1A1` | `#93A1A1` |
| **15** | Bright White | `#FDF6E3` | `#FDF6E3` | `#FDF6E3` | `#FDF6E3` |

- **Extended 256-color & 24-bit TrueColor:** Indices `16–231` follow the standard `6×6×6` color cube; `232–255` follow the 24-step grayscale ramp; SGR `38;2;r;g;b` / `48;2;r;g;b` render full RGB directly.
- **Follow System Style (`follow-system-style`, default `false`):** When enabled, switches automatically between `Elementary Dark` (desktop Dark) and `Solarized Light` (desktop Light) and collapses the manual theme swatches in the Settings Popover.

### 4.2 Subtle Translucency & Window-State Opacity

- **Floating windows:** The window background surface permits alpha (`background-color: transparent` on the outer window container) so custom or subtly translucent terminal backgrounds (e.g., `rgba(46, 46, 46, 0.94)` when configured with alpha `< 1.0`, default `1.0` opaque for built-in presets) composite cleanly over Porygon's wallpaper with optional gentle `backdrop-blur` if translucency is active.
- **Maximized & tiled windows:** When the window enters `.maximized` or `.tiled` state, the outer window container switches immediately to a solid opaque backing (`#000000` in Dark / opaque theme background in Light) so wallpaper bleed never impairs code or log legibility.
- **HeaderBar & TabBar:** Always remain opaque (`@bg_color`) so chrome controls maintain crisp contrast regardless of viewport alpha.

### 4.3 Monospace Typography, Cell Metrics & Zoom

| Parameter | Specification |
| :--- | :--- |
| **Default typeface** | System monospace — **Roboto Mono** (from shared read-only `fonts.glyf` `VmObj`), with optional per-app override (`font` setting) |
| **Base font size (`100%`)** | `10.5–11 pt` logical (`Q16.16` Retina scaled cleanly on HiDPI displays) |
| **Cell dimensions & line-height** | Advance width = exact monospace glyph advance; line-height = `1.15×` em height (ascent + descent + balanced leading), snapped to device pixels so box-drawing glyphs (`─│┌┐└┘├┤┬┴┼`) and block elements (`▀▄█░▒▓`) stitch with zero seams |
| **Viewport inner padding** | **`0 pt` top/bottom, `9 pt` left/right** (`padding: 0 9px` matching upstream `vte-terminal`) |
| **Font weights & attributes** | Regular (`400`), Bold (`700`), Italic/Oblique, Underline (single/double/curly), Strikethrough, Dim (`opacity: 0.65`), Reverse Video |
| **Zoom range & step** | `25%` (`0.25`) to `400%` (`4.00`) in `10%` (`0.10`) increments; persisted per-tab (`tab-zooms`) and as new-tab default (`zoom`) |
| **Zoom triggers** | `Ctrl++` / `Ctrl+=` / `Ctrl+KP_Add`, `Ctrl+-` / `Ctrl+KP_Subtract`, `Ctrl+0` / `Ctrl+KP_0`, `Ctrl+Scroll` (accumulated delta threshold `±0.5`), or Settings Popover `- / 100% / +` controls |
| **Transient Zoom Overlay** | Floating bottom-right pill (`Granite.OverlayBar` style: `rgba(30, 30, 30, 0.88)` fill, `1 px` border, `4 pt` radius, `12 pt` tabular Inter text `"Zoom: 120%"`, `6 pt` margin from bottom-right edge). Appears on any zoom change and auto-hides after **`1500 ms`** or immediately on tab switch. |
| **Pointer & hyperlink ergonomics** | Pointer auto-hides while typing (`pointer_autohide = true`). Detected URIs (`http://`, `https://`, `file://`, `mailto:`, `ssh://`, `git://`, `www.`, etc.) show an underline and `"pointer"` hand cursor on hover; **`Ctrl+Click`** opens the link (suppressed if the click only focused an inactive window or if text is selected). |

### 4.4 Cursor Styles & Focus States

| Setting (`cursor-shape`) | Focused Appearance | Unfocused Appearance | Notes |
| :--- | :--- | :--- | :--- |
| **`Block`** *(default)* | Solid filled cell rectangle in `#839496` (scheme cursor color); character beneath rendered in viewport background color (`#2E2E2E` / `#FDF6E3` / etc.) for crisp contrast | **Hollow `1 px` outline** rectangle in `#839496` with transparent fill; underlying glyph keeps normal cell foreground color | Unfocused outline preserves spatial awareness without stealing focus cue from the active window |
| **`I-Beam`** | Solid `2 px` vertical bar aligned to the leading edge of the cell (`#839496`), full cell height | `1 px` dimmed vertical bar (`opacity: 0.55`), blink paused | Matches text-editor insertion caret |
| **`Underline`** | Solid `2 px` horizontal bar aligned to the bottom baseline of the cell (`#839496`), full cell width | `1 px` dimmed horizontal bar (`opacity: 0.55`), blink paused | Classic hardware terminal underline |

- **Cursor blink:** When blink is enabled, cycles at `530 ms` ON / `530 ms` OFF; resets immediately to solid ON on any keystroke or cursor movement, and holds steady (no blink) whenever the window is unfocused.
- **DECSCUSR escape support:** Programs (e.g., `vim`, `neovim`, shells) can override cursor shape and blink transiently via standard CSI `Ps SP q` sequences, reverting cleanly on reset.

### 4.5 Overlay Scrollbar & Scrollback Ring

- **Scrollback capacity:** Default `1000` lines (`>= 512` lines guaranteed in native `Terminal.app` ring buffer; configurable `-1` for unbounded where memory quota allows).
- **Overlay layout:** Floats inside the trailing `9 pt` viewport gutter; **never** narrows the character grid or triggers `SIGWINCH` / column reflow when appearing or disappearing.
- **Visual states:**
  - *Idle (no recent scroll):* Hidden (`opacity: 0`) when at bottom and inactive, or ultra-subtle `3 pt` rounded pill while scrolled back into history (`2 pt` right inset, `border-radius: 999 px`).
  - *Scrolling (revealed):* `4 pt` wide pill (`rgba(255, 255, 255, 0.36)` on Dark schemes; `rgba(0, 0, 0, 0.30)` on Light schemes), minimum thumb height `28 pt`.
  - *Pointer hover / dragging thumb:* Smoothly expands (`150 ms` ease-out) to `7 pt` wide with increased contrast (`rgba(255, 255, 255, 0.62)` Dark / `rgba(0, 0, 0, 0.52)` Light) over a faint `10 pt` translucent rail (`rgba(255,255,255,0.06)` Dark / `rgba(0,0,0,0.05)` Light).
  - *Auto-fade:* Fades smoothly (`300 ms`) after `~1000 ms` of scroll inactivity.
- **Scroll behavior:** Smooth pixel/line wheel scrolling (`POINTER_SCROLL`), `Shift+PageUp` / `Shift+PageDown`, `Alt+U` ("Scroll to last command"); typing any character snaps the viewport immediately back to the live prompt row.

### 4.6 Selection Highlight Styling

- **Selection gestures:** Single click-drag (character range), double-click (word, respects path/identifier boundaries), triple-click (logical line), `Ctrl+Shift+A` (Select All).
- **Focused selection colors:**
  - *Emerald Aqua accent mode (default):* Active system accent tint (`rgba(accent_500, 0.38)` blended over cell background, e.g., Blue `#3689E6` at `38%`) with crisp high-contrast foreground text (boosted to `#FFFFFF` on dark schemes or `#1A1A1A` on light schemes when needed to guarantee `>= 4.5:1` contrast).
  - *Classic reverse-video parity (VTE default):* Swaps cell foreground and background (`#A5A5A5` fill with `#2E2E2E` text in Elementary Dark; `#586E75` fill with `#FDF6E3` text in Solarized Light).
- **Unfocused window selection:** Desaturates to a calm neutral veil (`rgba(160, 160, 160, 0.24)` Dark / `rgba(100, 100, 100, 0.18)` Light) while preserving the selection range until focus returns.

---

## 5. Search Bar Visual Design

Search is triggered via **`Ctrl+Shift+F`** or the HeaderBar **Find** toggle (`edit-find-symbolic`) and dismissed via **`Escape`**, pressing **`Ctrl+Shift+F`** again, or clicking the **Close** button.

### 5.1 Dual-Layout Parity (HeaderBar Inline vs. Slide-Down Strip)

1. **Upstream elementary OS 8 Inline HeaderBar Swap (Default at `>= 720 pt` width):**
   - The HeaderBar's centered `title_stack` transitions (`SLIDE_UP_DOWN`, `200 ms`) from the bold window title to the linked Search capsule, keeping the window height and terminal row count completely unchanged.
   - The HeaderBar `edit-find-symbolic` toggle remains visibly depressed/active (`Hide find bar` tooltip) as the dismiss affordance.
2. **Slide-Down Search Bar Strip (Below HeaderBar/TabBar — Preferred in Emerald `Terminal.app` & Narrow Widths `< 720 pt`):**
   - A `38 pt` full-width chrome strip slides smoothly downward (`180 ms` ease-out) immediately beneath the TabBar (or HeaderBar if TabBar is hidden), separated from the terminal viewport by a `1 px` hairline.
   - Prevents squeezing controls at the `600 pt` minimum window width, keeps the window title visible, and provides an explicit trailing Close (`×`) button.

```text
Slide-Down Search Bar (below HeaderBar / TabBar, 38 pt height):
┌──────────────────────────────────────────────────────────────────────────────┐
│  ┌─────────────────────────────────────────────┬────┬────┬────┐         [×]  │
│  │  🔍  cleanup                             ⌫  │ ↓  │ ↑  │ ⇄  │              │
│  └─────────────────────────────────────────────┴────┴────┴────┘              │
├──────────────────────────────────────────────────────────────────────────────┤
```

### 5.2 Control Anatomy (Left → Right)

| Control | Widget / Role | Dimensions & Styling | State & Shortcuts |
| :--- | :--- | :--- | :--- |
| **Search Input** | `<search-field>` (leading linked segment) | `hexpand: true`, height `28–30 pt`, `4 pt` left radius (`0 pt` right); leading `edit-find-symbolic` (`16 pt`, `0.6` opacity); placeholder `"Find"`; trailing clear icon (`edit-clear-symbolic`) appears when non-empty; crisp `1 px` Aqua accent border + `2 px` translucent halo when focused | Live case-insensitive incremental search on every keystroke; `Enter` = next match, `Shift+Enter` = previous match, `Esc` = close & return focus to terminal |
| **Next Match** | Linked icon button (`go-down-symbolic`) | `30 × 28–30 pt`, shared `1 px` inner border | Enabled only when query is non-empty; `Ctrl+G` / `Ctrl+Down`; clicking immediately returns keyboard focus to `<search-field>` |
| **Previous Match** | Linked icon button (`go-up-symbolic`) | `30 × 28–30 pt`, shared `1 px` inner border | Enabled only when query is non-empty; `Ctrl+Shift+G` / `Ctrl+Up`; clicking immediately returns keyboard focus to `<search-field>` |
| **Cyclic Wrap Toggle** | Linked toggle button (trailing linked segment) | `30 × 28–30 pt`, `4 pt` right radius; off icon `media-playlist-repeat-disabled-symbolic` (`"Enable cyclic search"`); on icon `media-playlist-repeat-symbolic` (`"Disable cyclic search"`) with recessed active tint | Disabled when query is empty; controls wrap-around at top/bottom of scrollback ring |
| **Close Search** *(slide-down strip)* | Flat icon button (`window-close-symbolic`) | `28 × 28 pt`, `6 pt` gap from linked capsule, flush-right | Clears search highlights, collapses bar, and restores focus to the active terminal |

### 5.3 Search Match Highlight Colors

| Match State | Dark Schemes (`Elementary Dark` / `Solarized Dark`) | Light Schemes (`Solarized Light` / `High Contrast`) | Behavior |
| :--- | :--- | :--- | :--- |
| **Current / Active Match** | High-contrast reverse-video block (`#A5A5A5` bg / `#2E2E2E` fg, or Banana 300 `#FFF394` bg / `#1A1A1A` fg for elevated scan speed) | High-contrast reverse-video block (`#586E75` bg / `#FDF6E3` fg, or Banana 500 `#F9C440` bg / `#1A1A1A` fg) | Viewport smoothly scrolls the active hit into view with vertical context margin |
| **Secondary (All Other) Matches** | Translucent warm amber wash `rgba(249, 196, 64, 0.24)` + subtle `1 px` `rgba(249, 196, 64, 0.50)` outline | Translucent warm amber wash `rgba(249, 196, 64, 0.38)` + subtle `1 px` `rgba(181, 137, 0, 0.45)` outline | Visible simultaneously across viewport rows while search bar is open |
| **No Match Found** | `<search-field>` takes subtle `.error` Strawberry tint (`border-color: #C6262E`, `background: rgba(198, 38, 46, 0.12)`) | Same (`border-color: #C6262E`, `background: rgba(198, 38, 46, 0.08)`) | Clears immediately when query matches or is emptied |

---

## 6. Popover, Context Menu & Dialog Visual Anatomy

All popovers and menus are rendered via Porygon `ROLE_POPOVER` surfaces (edge-clamped cleanly inside screen bounds with `1 px` crisp border and soft elevation shadow), and all modal dialogs use `ROLE_DIALOG` centered over the parent window with a subtle dim backdrop scrim.

### 6.1 HeaderBar Settings Popover (`SettingsPopover`)

Anchored directly beneath the HeaderBar gear (`open-menu-symbolic`) button.

- **Width:** `292–310 pt` (`margin-top: 12 pt`, `margin-bottom: 6 pt`, `6 pt` vertical spacing between sections).
- **Surface:** Follows active window chrome polarity (`#333333` with `1 px` `rgba(255,255,255,0.12)` border in Dark; `#FAFAFA` with `1 px` `rgba(0,0,0,0.16)` border in Light; `6 pt` corner radius).

```text
┌─────────────────────────────────────────────┐
│   ┌───────────┬───────────┬───────────┐     │  12 pt side margins, linked 3-button capsule
│   │     −     │   100%    │     +     │     │  zoom-out | live % reset | zoom-in
│   └───────────┴───────────┴───────────┘     │
├─────────────────────────────────────────────┤  1 px horizontal separator
│  Follow System Style                [ ○── ] │  SwitchModelButton
│                                             │
│     ( ○ )     ( ○ )     ( ✓ )     ( + )     │  Circular color swatches (hidden if Follow ON):
│     High      Sol.      Dark      Custom /  │  #FFFFFF | #FDF6E3 | #2E2E2E | #002B36
│   Contrast    Light               Sol. Dark │
├─────────────────────────────────────────────┤  1 px horizontal separator
│  Natural Copy/Paste                 [ ──● ] │
│  Shortcuts don’t require Shift; may         │  11 pt muted description (0.68 opacity)
│  interfere with CLI apps                    │
│                                             │
│  Unsafe Paste Alert                 [ ──● ] │
│  Warn when pasted text contains multiple    │
│  or administrative commands                 │
│                                             │
│  Event Alerts                       [ ○── ] │
│  Notify for invalid input or multiple       │
│  possible completions (subject to System    │
│  Settings → Sound)                          │
│                                             │
│  Auto-hide Tab Bar                  [ ○── ] │
│  Hide the tab bar when there is only one    │
│  tab                                        │
└─────────────────────────────────────────────┘
```

#### Detailed Popover Controls

1. **Font Size Linked Capsule (`homogeneous: true`, `hexpand: true`, `margin: 0 12pt 6pt 12pt`):**
   - Left: `zoom-out-symbolic` (`"Zoom out"`, `Ctrl+-`).
   - Center: Live zoom label (`"100%"`, tabular numerals, resets to `1.0` on click; `"Default zoom level"`, `Ctrl+0`).
   - Right: `zoom-in-symbolic` (`"Zoom in"`, `Ctrl++` / `Ctrl+=`).
2. **Color Scheme Circular Swatches (inside a smooth `Revealer` bound to `!follow-system-style`):**
   - Evenly spaced horizontal row (`margin: 6pt 0`), centered `28–30 pt` circular radio buttons (`.color-button`, `border-radius: 50%`, `padding: 0.8rem`, `1 px` neutral outer border so white/cream swatches remain crisp on Light chrome and dark swatches remain crisp on Dark chrome):
     - **High Contrast:** fill `#FFFFFF`, checkmark `#333333` (`tooltip: "High Contrast"`)
     - **Solarized Light:** fill `#FDF6E3`, checkmark `#586E75` (`tooltip: "Solarized Light"`)
     - **Dark:** fill `#2E2E2E`, checkmark `#A5A5A5` (`tooltip: "Dark"`)
     - **Solarized Dark / Custom:** fill `#002B36` (or active custom background), foreground icon `#93A1A1` (or active custom foreground). In upstream's 4-swatch layout, the 4th swatch displays `list-add-symbolic` (`+`) when inactive and `check-active-symbolic` (`✓`) when active; activating or re-clicking it closes the popover and presents the **Color Preferences** dialog. *(Emerald may optionally render a 5-swatch row: `High Contrast`, `Solarized Light`, `Dark`, `Solarized Dark`, and `Custom +` while keeping the exact same circular swatch geometry.)*
3. **Toggle Rows (`SwitchModelButton`):**
   - Full-width hover highlight rows (`padding: 6pt 12pt`), primary `13 pt` medium label + trailing pill switch on line 1, wrapped `11 pt` muted secondary description (`opacity: 0.68`) underneath:
     - **Natural Copy/Paste** (default ON): Enables `Ctrl+C` (only when text is selected; otherwise sends `SIGINT`!) and `Ctrl+V` without requiring `Shift`.
     - **Unsafe Paste Alert** (default ON): Gates the Unsafe Paste confirmation dialog.
     - **Event Alerts** (default OFF): Enables audible bell / completion alert sound.
     - **Auto-hide Tab Bar** (default OFF): Hides TabBar when only one tab is open.

---

### 6.2 Color Preferences Dialog (Custom Palette Editor)

Opened when choosing or re-clicking the `Custom` swatch in the Settings Popover. Non-resizable transient `ROLE_DIALOG` titled `"Color Preferences"`.

- **Layout:** Centered grid (`12 pt` outer margins, `12 pt` column gap, `6 pt` row gap):
  - **Row 1 — Window Style:** Right-aligned label `"Window style:"` + Light/Dark `ModeSwitch` (`display-brightness-symbolic` ↔ `weather-clear-night-symbolic`, bound to `prefer-dark-style`).
  - **Row 2 — Section Header:** `"Color Palette"` (`title-3` / `15 pt` bold, `12 pt` top/bottom margin) on left; `"Reset to default"` flat icon button (`edit-clear-all-symbolic`, resets custom colors to Solarized Dark defaults) aligned flush-right.
  - **Rows 3–5 — Core Colors + Live WCAG Contrast Gauge:**
    - `Background:`, `Foreground:`, `Cursor:` right-aligned labels paired with rectangular color swatch buttons (`~44×26 pt`, `4 pt` radius, `1 px` border).
    - Spanning `Background:` and `Foreground:` in Column 2 is a vertical **WCAG Contrast Indicator** bracket (`┐` / `24 pt` status icon / `┘`, mirrored to `┌`/`└` in RTL):
      - Ratio `< 3.0`: `dialog-warning` — tooltip `"Contrast is very low"`
      - Ratio `3.0 – 4.49`: `dialog-warning` — tooltip `"Contrast is low"`
      - Ratio `4.5 – 6.99`: `process-completed` — tooltip `"Contrast is good"`
      - Ratio `>= 7.0`: `process-completed` — tooltip `"Contrast is high"`
  - **Rows 6–13 — 16-Color ANSI Grid (2 columns × 8 rows):**
    - Left column: `Black`, `Red`, `Green`, `Yellow`, `Blue`, `Magenta`, `Cyan`, `Light Gray`.
    - Right column: `Gray`, `Light Red`, `Light Green`, `Light Yellow`, `Light Blue`, `Light Magenta`, `Light Cyan`, `White`.
  - **Footer:** Right-aligned `"Close"` button.

---

### 6.3 Right-Click Context Menus

Both menus are borderless-arrow `ROLE_POPOVER` menus (`has_arrow = false`, `6 pt` corner radius, `4 pt` vertical padding, `28 pt` item height, Aqua hover highlight pill, muted right-aligned keyboard shortcut hints).

#### A. Terminal Viewport Context Menu
Anchored at pointer coordinates (or active cursor cell when invoked via the `Menu` key). When a foreground TUI application owns mouse input, right-click passes through unless intercepted.

| Section | Item Label | Shortcut Hint | Dynamic Enablement & Behavior |
| :---: | :--- | :---: | :--- |
| **1** | **Show in `<App Name>`** | `Ctrl+Shift+E` | Resolves default app for hovered hyperlink, selected path/URI, or active CWD (e.g., `"Show in Files"`, `"Show in Browser"`); disabled if no handler exists |
| — | *Separator* | — | `1 px` horizontal hairline |
| **2** | **Copy** | `Ctrl+Shift+C` | Enabled when text is selected **or** pointer is over a URI (copies URI directly if no selection) |
| **2** | **Copy Last Output** | `Alt+C` | Enabled when output exists since last command prompt and window has not been resized since command start |
| **2** | **Paste** | `Ctrl+Shift+V` | Enabled when focus-gated system clipboard contains UTF-8 text; routes through Unsafe Paste check |
| **2** | **Select All** | `Ctrl+Shift+A` | Always enabled; selects full scrollback + visible screen |
| — | *Separator* | — | `1 px` horizontal hairline |
| **3** | **Clear Screen** | `Ctrl+Shift+L` | Clears viewport (no-op if a foreground process is active) |
| **3** | **Reset** | `Ctrl+Shift+K` | Hard-resets VT500 state (shows Foreground Process warning if a foreground process is active) |

#### B. Tab Context Menu
Anchored below the right-clicked tab in the TabBar.

| Section | Item Label | Shortcut Hint | Enablement |
| :---: | :--- | :---: | :--- |
| **1** | **Open in New Window** | — | Enabled when `tab_count > 1` |
| **1** | **Duplicate Tab** | `Ctrl+Shift+D` | Always enabled (opens adjacent tab at same CWD) |
| — | *Separator* | — | `1 px` horizontal hairline |
| **2** | **Close Tabs to the Right** | — | Enabled when tab is not the rightmost tab |
| **2** | **Close Other Tabs** | — | Enabled when `tab_count > 1` |
| **2** | **Close Tab** | `Ctrl+Shift+W` | Always enabled |
| — | *Separator* | — | `1 px` horizontal hairline |
| **3** | **Reload** | `Ctrl+Shift+R` | Always enabled (resets and returns to tab's CWD; confirms if foreground process active) |

---

### 6.4 Unsafe Paste `MessageDialog`

Triggered whenever `unsafe-paste-alert` is enabled and clipboard/dropped text matches one or more risk heuristics before feeding bytes to the shell.

#### Detection Rules & Exact Primary Headings
Multiple triggered rules are joined with a blank line (`\n\n`) in the primary heading:

| Heuristic Trigger | Exact Primary Heading |
| :--- | :--- |
| Embedded newline (`\n` before last byte) or shell chaining operators (`&`, `\|`, `;`) | `"The pasted text may contain multiple commands"` |
| Privilege escalation prefix (`sudo `, `doas `, `run0 `, `pkexec `, `su `) | `"The pasted text may be trying to gain administrative access"` |
| Confirmation-bypass tokens (`--assume-yes`, `-f`, `--force`, `--interactive=never`, `-y`, `--yes`) | `"The pasted text includes a command to skip warnings and confirmations"` |

#### Visual Anatomy (`~480–520 pt` width, `24 pt` outer padding)

```text
┌────────────────────────────────────────────────────────────────────────┐
│  ⚠   The pasted text may be trying to gain administrative access       │  48×48 pt dialog-warning
│      Copying commands into Terminal can be dangerous. Be sure you      │  16–18 pt bold primary
│      understand what each part of the pasted text does before          │  13 pt regular secondary
│      continuing.                                                       │
│                                                                        │
│      ▾ Details                                                         │  Collapsible expander
│      ┌──────────────────────────────────────────────────────────────┐  │
│      │  sudo rm -rf /*                                              │  │  Recessed monospace well
│      │                                                              │  │  (4 pt radius, scrollable)
│      └──────────────────────────────────────────────────────────────┘  │
│                                                                        │
│      [✓] Show paste protection warnings                                │  Checkbox (unsafe-paste-alert)
│                                                                        │
│                                        [ Don't Paste ]  [ Paste Anyway ]│  6 pt gap, right-aligned
└────────────────────────────────────────────────────────────────────────┘
```

- **Icon:** `48 × 48 pt` full-color `dialog-warning` (Banana yellow triangle with dark crimson exclamation mark), aligned to the top-left with `12–18 pt` horizontal gap to the text column.
- **Secondary body:** `"Copying commands into Terminal can be dangerous. Be sure you understand what each part of the pasted text does before continuing."` (`13 pt` regular, wrapped cleanly).
- **Details preview box:** Collapsible `▾ Details` disclosure containing a recessed dark slate monospace well (`#262E32` in Dark / `#EFEFEF` in Light, `1 px` subtle border, `4 pt` radius, `12 pt` inner padding, max height `~120 pt` with vertical scroll if payload is long) displaying the exact stripped clipboard text.
- **Preference checkbox:** `[✓] Show paste protection warnings` (`12 pt` vertical spacing below details well), live-bound to `unsafe-paste-alert`.
- **Action row (right-aligned, `6 pt` gap):**
  - **Default safe button:** `"Don't Paste"` (standard neutral button; receives initial default response for `Enter` and `Escape`).
  - **Destructive action button:** `"Paste Anyway"` (`.destructive-action` Strawberry Red `#C6262E` fill, `#FFFFFF` medium text, `#A10705` hover/active).

---

### 6.5 Running-Process Warning `MessageDialog` (`ForegroundProcessDialog`)

Modal `ROLE_DIALOG` (`~440–480 pt` width, `24 pt` padding) shown whenever a destructive tab/window action would terminate an active foreground child process (`fg_pid != shell_pid`).

```text
┌────────────────────────────────────────────────────────────────────────┐
│  ⚠   Are you sure you want to close this tab?                          │  48×48 pt dialog-warning
│      There is an active process on this tab. If you continue,          │  16–18 pt bold primary
│      the process will end.                                             │  13 pt regular secondary
│                                                                        │
│                                              [ Cancel ]  [ Close tab ] │  6 pt gap, right-aligned
└────────────────────────────────────────────────────────────────────────┘
```

| Trigger Action | Primary Heading | Secondary Text | Buttons (Safe Default \| `.destructive-action`) |
| :--- | :--- | :--- | :--- |
| **Close Tab** (`×` / `Ctrl+Shift+W`) | `"Are you sure you want to close this tab?"` | `"There is an active process on this tab. If you continue, the process will end."` | `Cancel` \| **`Close tab`** |
| **Close Window** (any tab busy) | `"Are you sure you want to close all foreground processes before closing the window?"` | *(same)* | `Cancel` \| **`Close window`** |
| **Reset Terminal** (`Ctrl+Shift+K`) | `"Are you sure you want to reset the terminal?"` | *(same)* | `Cancel` \| **`Reset`** |
| **Reload Tab** (`Ctrl+Shift+R`) | `"Are you sure you want to reload this tab?"` | *(same)* | `Cancel` \| **`Reload`** |

---

## 7. Keyboard Shortcuts Quick Reference

| Category | Shortcut | Action |
| :--- | :--- | :--- |
| **Windows & Tabs** | `Ctrl+Shift+N` / `Ctrl+Shift+Q` | New Window / Quit all Terminal windows |
| | `Ctrl+Shift+T` / `Ctrl+Shift+D` | New Tab / Duplicate Tab |
| | `Ctrl+Shift+W` / `Ctrl+Shift+R` | Close Tab / Reload Tab (`Ctrl+F5` alias) |
| | `Ctrl+Tab` / `Ctrl+PageDown` | Next Tab (wraps around) |
| | `Ctrl+Shift+Tab` / `Ctrl+PageUp` | Previous Tab (wraps around) |
| | `Ctrl+Alt+Left` / `Ctrl+Alt+Right` | Reorder Active Tab Left / Right |
| | `Alt+1`..`Alt+8` / `Alt+9` | Jump to Tab 1–8 / Last Tab (`alt-changes-tab`) |
| | Hold `Alt` / `Alt+0` | Show `(1)`..`(N)` Tab Index Badges |
| **Search** | `Ctrl+Shift+F` | Toggle Search Bar |
| | `Ctrl+G` / `Ctrl+Down` / `Enter` | Next Search Match (while search active) |
| | `Ctrl+Shift+G` / `Ctrl+Up` / `Shift+Enter` | Previous Search Match (while search active) |
| | `Escape` | Close Search Bar and refocus terminal |
| **Clipboard & Edit** | `Ctrl+Shift+C` (or `Ctrl+C` with selection if Natural ON) | Copy selection (or send `SIGINT` if no selection) |
| | `Ctrl+Shift+V` (or `Ctrl+V` if Natural ON) | Paste (checked by Unsafe Paste Alert) |
| | `Alt+C` / `Ctrl+Shift+A` | Copy Last Output / Select All |
| | `Ctrl+Backspace` | Delete previous word (when no foreground process active) |
| | `Ctrl+Shift+L` / `Ctrl+Shift+K` | Clear Screen / Reset Terminal |
| **View & Navigation** | `Ctrl++` / `Ctrl+-` / `Ctrl+0` | Zoom In (`+10%`) / Zoom Out (`-10%`) / Reset Zoom (`100%`) |
| | `Shift+PageUp` / `Shift+PageDown` | Scrollback Page Up / Page Down |
| | `Alt+U` | Scroll back to last executed command |
| | `F11` | Toggle Fullscreen |

---

## 8. Emerald & Milotic Implementation Alignment

- **Zero-duplication architecture:** `Terminal.app` (`user/apps/terminal/`) runs as a native Hydro + Kyogre `.exe` hot-path application for deterministic VT500 grid rendering and scrollback ring performance, while delegating all popovers, context menus, and `MessageDialog` overlays to Porygon's `ROLE_POPOVER` / `ROLE_DIALOG` protocol and Milotic's shared elementary styling tokens.
- **Capability safety:** Clipboard transfers exclusively use Porygon's focus-gated `MSG_CLIPBOARD_SET` / `MSG_CLIPBOARD_GET` protocol so background applications cannot inspect terminal copy/paste traffic. System fonts (`fonts.glyf`) and symbolic icons (`icons.vpk`) are mapped from read-only shared `VmObj` handles (Slots 4–5).
- **TOML configuration:** All persisted preferences (`window-width`, `window-height`, `is-maximized`, `theme`, `follow-system-style`, `prefer-dark-style`, `palette`, `background`, `foreground`, `cursor-color`, `cursor-shape`, `font`, `zoom`, `scrollback-lines`, `tab-bar-behavior`, `natural-copy-paste`, `unsafe-paste-alert`, `audible-bell`, `alt-changes-tab`, `remember-tabs`, `save-exited-tabs`) are stored in human-readable TOML (`/settings/terminal.toml`) parsed via `std/toml.asm`.
