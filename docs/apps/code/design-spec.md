# Code — Visual & UX Design Specification

**Document Type:** Clean-Room Visual & Interaction Design Specification  
**Target Application:** `/apps/Code.app` (Emerald Desktop / Native Hydro + `user/lib/gfx` & VEX v1)  
**Visual Benchmark:** elementary OS 8 (Pantheon) Code — 1:1 visual craft, proportions, syntax clarity, and keyboard-first ergonomics, extended with Ruby's Live VEX v1 Preview  
**Status:** Authoritative Design Reference

---

## 1. Window Architecture & Layout Proportions

Code uses a calm, distraction-free, multi-pane workspace framed by a Client-Side Decorated (CSD) HeaderBar, a collapsible project tree sidebar on the leading edge, a high-contrast tabbed editor well in the center, an optional trailing split pane for Ruby's Live VEX v1 Preview (or symbol outline), and a crisp bottom StatusBar.

### 1.1 Window Dimensions & Chrome Constraints

| Property | Value | Notes |
| :--- | :--- | :--- |
| **Default window size** | `850 × 550 pt` | Persisted on clean exit (non-maximized, non-tiled); comfortable room for sidebar + 80-col code |
| **Minimum window size** | `450 × 400 pt` | Hard floor; prevents HeaderBar, TabBar, and editor viewport collapse |
| **Window corner radius** | `6 pt` (outer) | Standard Porygon CSD window mask (`0 pt` when maximized or tiled) |
| **App icon** | `icon.vex` (`io.elementary.code`) | Used in Pelipper dock, Wingull launcher, and Multitasking View |
| **CSD HeaderBar height** | `46 pt` | Unified top chrome (`38–46 pt` compact/standard Pantheon rhythm); split visually over sidebar seam when sidebar is open |
| **HeaderBar bottom border** | `1 px` solid hairline | Separates top chrome from TabBar / Welcome view and sidebar tree |
| **Window accessible title** | `<filename> — Code` | Tracks active document; falls back to `Code` when 0 tabs are open |
| **Fullscreen mode (`F11`)** | Chrome hidden / edge-to-edge | Preserves full viewport focus; `F11` restores previous window geometry |

### 1.2 Split-Pane Geometry

Below the HeaderBar, the workspace divides horizontally into up to three panes separated by crisp `1 px` vertical hairline dividers (each carrying a `6 pt` centered invisible drag hit-target that shows the `col-resize` cursor):

| Pane | Default Width | Min Width | Max Width | Resize & Collapse Behavior |
| :--- | :--- | :--- | :--- | :--- |
| **Left Pane — Project Sidebar** | `192 pt` | `120 pt` | `320 pt` (or 38% of window width) | Collapsible (`F9`, `Ctrl+\`, or HeaderBar toggle); fixed width on window resize (`resize = false, shrink = false`); width & visibility persisted |
| **Center Pane — TabBar, Find Bar & Editor Viewport** | Remainder (`~657 pt`) | `280 pt` | Flexible | Absorbs all window resize delta (`resize = true, shrink = true`) |
| **Right Pane — Live VEX v1 Preview (Conditional)** | `260 pt` | `180 pt` | `420 pt` (or 45% of center+right width) | Auto-opens for `.vex` documents; manually toggleable (`Ctrl+Shift+P` / HeaderBar Preview button); fixed width on window resize |

```text
┌──────────────────────────────────────────────────────────────────────────────────────────┐
│ [×] [◧] [📂] [+] [💾]           icon.vex •                       [◫ Preview] [🔍] [⚙] [⤢] │ 46 pt CSD HeaderBar
│                                /apps/Code.app                                            │
├──────────────────┬──────────────────────────────────────────────────┬────────────────────┤ 1 px hairline
│ Projects       ▾ │ [+] [×  code_core.hydro  ] [× • icon.vex  ] [↺]  │ VEX v1 PREVIEW   ◐ │ 32 pt TabBar
├──────────────────┼──────────────────────────────────────────────────┤                    │
│ ▾ Code.app       │ ┌─ Find / Replace Bar (slide-down, optional) ──┐ │  ┌──────────────┐  │
│   📄 app.toml    │ │ [🔍 Find        ][↓][↑][3 of 8 ▾] [Replace…] │ │  │░░░░░░░░░░░░░░│  │
│   📄 code.asm    │ └──────────────────────────────────────────────┘ │  │░░  ┌────┐  ░░│  │
│   📄 icon.vex  ● │  1 │ vex 1                                      ││  │░░  │ <> │  ░░│  │
│ ▾ Settings.app   │  2 │ canvas 64 64                               ││  │░░  └────┘  ░░│  │
│   📄 app.toml    │  3 │ // Code application icon                   ││  │░░░░░░░░░░░░░░│  │
│   📄 view.uiml   │ ▓▓▓│ fill #3689E6                               ││  └──────────────┘  │
│   📄 style.css   │  5 │ roundrect 6 6 52 52 12                     ││                    │
│                  │  6 │ stroke #FFFFFF                             ││                    │
│                  │  7 │ path                                       ││                    │
├──────────────────┤                                                  ├────────────────────┤
│ Manage folders…  │                                                  │ ● Valid (240×240)  │ 28 pt preview footer
├──────────────────┴──────────────────────────────────────────────────┴────────────────────┤ 1 px hairline
│  Ln 4, Col 15   │   Spaces: 4   │   VEX v1    │   UTF-8 · LF            Saved · 64×64    │ 26 pt StatusBar
└──────────────────────────────────────────────────────────────────────────────────────────┘
       192 pt                          remainder                              260 pt
   (120–320 pt)                      (min 280 pt)                         (180–420 pt)
```

---

## 2. HeaderBar & Project Sidebar Visual Design

### 2.1 CSD HeaderBar Control Ordering

All HeaderBar controls are vertically centered (`valign: center`) inside the `46 pt` bar with `6 pt` horizontal window-edge padding and `6 pt` inter-control spacing.

| Region | Order | Control | Icon / Content | Size | Behavior & States |
| :--- | :---: | :--- | :--- | :--- | :--- |
| **Start** | 1 | Window Close | `window-close-symbolic` | `16 pt` glyph (`28×28 pt` target) | Left-aligned Pantheon CSD convention |
| **Start** | 2 | Sidebar Toggle | `panel-left-symbolic` | `16 pt` glyph (`28×28 pt` toggle) | Depressed active pill when sidebar is visible; tooltip `"Show/Hide Projects Sidebar"` (`F9`, `Ctrl+\`) |
| **Start** | 3 | Open File | `document-open-symbolic` | `20–24 pt` toolbar icon | Flat button; opens File Chooser (`Ctrl+O`) |
| **Start** | 4 | New File | `document-new-symbolic` | `20–24 pt` toolbar icon | Flat button; opens new untitled scratch tab (`Ctrl+N`) |
| **Start** | 5 | Save File | `document-save-symbolic` | `20–24 pt` toolbar icon | Flat button (`Ctrl+S`); insensitive (`0.35` opacity) when buffer is unmodified; hidden when *Autosave* is enabled unless document is read-only/unsaved; `Save As…` (`Ctrl+Shift+S`) and `Revert` (`Ctrl+Shift+R`) live in the menu / shortcuts |
| **Center** | 6 | Document Title & Folder Subtitle | 2-line centered stack: Title (`13 pt` Bold) + Subtitle (`11 pt` Regular muted) | `hexpand`, middle-ellipsized | Title displays active filename (with trailing `•` when modified); subtitle displays parent directory / project path (e.g., `/apps/Code.app` or `Scratch`). When 0 tabs are open, shows single-line `"Code"` |
| **End** | 7 | Live VEX Preview Toggle *(Conditional)* | `view-dual-symbolic` + `"Preview"` compact pill (or icon-only below `640 pt`) | `28 pt` height toggle | Shown automatically whenever active tab is `.vex`; depressed accent-tinted state while split preview is open (`Ctrl+Shift+P`) |
| **End** | 8 | Find on Page Toggle | `edit-find-symbolic` | `20–24 pt` toggle button | Depressed active state while Find & Replace bar is revealed (`Ctrl+F` to open, `Escape` to dismiss) |
| **End** | 9 | Format & Settings Menu | `open-menu-symbolic` (gear/menu) | `20–24 pt` toolbar icon | Opens the Format/Settings Popover (§6) anchored below |
| **End** | 10 | Window Maximize / Restore | `window-maximize-symbolic` / `window-restore-symbolic` | `16 pt` glyph (`28×28 pt` target) | Far-right Pantheon CSD convention |

**Backdrop (Unfocused Window) Behavior:** When the window loses focus, HeaderBar background flattens slightly (gradient softens), foreground icons drop to `0.65` opacity, and active toggle fills soften to muted neutral grey.

### 2.2 Collapsible Project Sidebar

The project sidebar matches Pantheon's cool-grey `SourceList` aesthetic (`@surface_sidebar`), providing instant single-click navigation across GFS project trees (`/`, `/apps`, `/settings`, or user-added project folders):

- **Top Project Switcher Strip (`34 pt` height, `1 px` bottom hairline):**
  - Displays active project/folder name (`12 pt` Semibold, middle-ellipsized) with a leading `folder-symbolic` / `git-symbolic` `16 pt` icon and trailing `pan-down-symbolic` chevron.
  - Clicking opens a compact Project Chooser popover with a live `Filter projects` search entry, selectable project rows, a `1 px` divider, and `Open Folder…` (`folder-open-symbolic`, `Ctrl+Shift+O`).
- **Hierarchical File Tree (`SourceList`):**
  - **Row height:** `26 pt` (`24–28 pt` comfortable touch/pointer target).
  - **Indentation:** `14 pt` per nesting level; folders show a `12 pt` disclosure chevron (`pan-end-symbolic` collapsed, `pan-down-symbolic` expanded) rotated smoothly over `120 ms`.
  - **Row anatomy:** `[indent] [chevron 12pt] [file/folder icon 16pt] [6pt gap] [filename 12.5pt, right-ellipsized] [optional trailing badge]`.
  - **Active project root:** Bold `12.5 pt` header row; inactive project roots render in Regular weight.
  - **Emblems & Badges:**
    - Modified open file: subtle `6 pt` accent dot on the trailing edge.
    - Search match count (after *Find in Project*): rounded `16 pt` high pill badge (`11 pt` Semibold tabular digits, muted neutral fill).
    - Git/VCS status (when applicable): symbolic emblem (`emblem-git-modified-symbolic` amber, `emblem-git-new-symbolic` green).
  - **Row states:** Hover (`@row_hover_bg`), Selected / Active Document (`@sidebar_selected_bg`, `border-radius: 4 pt` with `4 pt` horizontal row inset or full-bleed subtle highlight).
  - **Interaction:** Single-click on a file opens or focuses its tab; single-click on a folder toggles expansion; drag-and-drop of a folder onto the sidebar adds it as a project root.
- **Pinned Sidebar Footer (`30 pt` height, `1 px` top hairline, inline toolbar style):**
  - Left-aligned flat menu button `"Manage project folders…"` opening a popup with **Collapse All** and **Keep Sorted** toggle.

---

## 3. Document TabBar & Editor Viewport

### 3.1 Document TabBar

Positioned directly beneath the HeaderBar across the center pane (hidden when 0 tabs are open and the Welcome view is displayed; always visible once 1 or more documents are open).

| Property | Value | Notes |
| :--- | :--- | :--- |
| **TabBar strip height** | `32 pt` | Crisp Pantheon `Hdy.TabBar` height; `1 px` bottom border under inactive regions |
| **TabBar well background** | `@tabbar_bg` | Recessed cool neutral well behind inactive tabs |
| **Leading action widget** | `+` (`list-add-symbolic`, `16 pt`) | `30 × 30 pt` flat icon button; creates a new untitled scratch tab (`Ctrl+N`) |
| **Trailing action widget** | `document-open-recent-symbolic` (`16 pt`) | `30 × 30 pt` flat menu button; lists up to 20 recently closed tabs for one-click restore (`Ctrl+Shift+T`) |
| **Tab width constraints** | `min: 96 pt`, `preferred: 160 pt`, `max: 220 pt` | Non-expanding (`expand_tabs = false`) so tabs stay tidy; horizontal scroll/overflow fade when tabs exceed strip width |
| **Tab label typography** | `12 pt` Inter Medium (active) / Regular (inactive) | Single-line, middle-ellipsized when constrained; tooltip shows full GFS path |
| **Tab corner treatment** | Square flush join to viewport (`0 pt` bottom corners) | Separated from adjacent tabs by crisp `1 px` vertical hairlines (`@border_subtle`) |

#### Active vs. Inactive Tab Styling (Seamless Canvas Merge)

Following elementary OS 8 Code's signature inline-tab craft, the **active tab's background dynamically inherits the active syntax color scheme's editor canvas background (`@editor_bg`)**:
- **elementary Light:** Active tab fills `#f7efe1` (warm latte canvas) with `#555761` ink and zero bottom border, flowing seamlessly into the editor canvas below.
- **Solarized Light:** Active tab fills `#fdf6e3` with `#586e75` ink.
- **elementary Dark:** Active tab fills `#212730` with `#d4d4d4` ink.
- **Solarized Dark:** Active tab fills `#002b36` with `#93a1a1` ink.
- **Inactive tabs:** Sit recessed in `@tabbar_bg` (`#e4e4e4` Light / `#191d23` Dark) with muted secondary ink (`0.72` opacity); hovering lifts the tab slightly (`@row_hover_bg`).

#### Modified Dot `•`, Close `×` & State Indicators

Each tab uses elementary's inverted left-close layout (matching Files and Code's `Hdy.TabBar` with `inverted = true`):

| Element | Position | Visual Specification | Interaction |
| :--- | :--- | :--- | :--- |
| **Close Button `×`** | Leading edge (`6 pt` from tab left, `18 × 18 pt` target) | `window-close-symbolic` (`12 pt` glyph), subtle circular hover fill (`rgba(0,0,0,0.08)` Light / `rgba(255,255,255,0.12)` Dark) | Always visible on active tab; fades in on hover for inactive tabs; middle-click anywhere on tab also closes |
| **Modified Indicator `•`** | Occupies leading status slot (swaps to `×` on hover) OR sits `5 pt` leading of filename | Solid `6 pt` circle (`border-radius: 999 pt`) in active `@accent_500` (e.g., `#3689e6` Light / `#64baff` Dark) | Appears immediately when buffer diverges from disk; clears on save or undo back to clean point; closing a modified tab prompts an elementary confirmation `MessageDialog` (*Save*, *Close Without Saving*, *Cancel*) |
| **Read-Only Emblem** | Trailing edge (`6 pt` from tab right) | `emblem-readonly-symbolic` (`12 pt`, muted `0.65` opacity) | Shown for read-only files or files exceeding buffer write limit (`> 32 KiB` in native scratch mode) |
| **Drag-and-Drop Reorder** | Entire tab | Floating translucent tab ghost with `120 ms` spring slide for neighbors | Supports reordering tabs within the bar and dropping files onto the TabBar to open new tabs |

### 3.2 Editor Viewport Anatomy

#### Line-Number Gutter
- **Default width:** `46 pt` (fits 1–999 cleanly with `8 pt` left padding and `10 pt` right padding before the `1 px` vertical separator). Automatically widens by `1 ch` when line counts reach 4+ digits (`1000+`).
- **Optional Gutter Sub-Lanes** (left to right):
  1. **NavMark Lane (`16 pt`, optional):** Renders bookmark/navigation pin icons (`NavMarkGutterRenderer`) toggled via `Alt+=` and jumped via `Alt+Left`/`Alt+Right`.
  2. **Line Number Column (primary):** Right-aligned tabular monospace numerals (`92%` of editor font size, e.g., `9.2 pt` at `10 pt` body), muted gutter foreground (`@gutter_fg`), active cursor line number promoted to primary ink (`@gutter_active`, Medium weight).
  3. **Diff / Diagnostic Stripe (`4–5 pt` flush against right gutter seam):** Solid vertical status bar per line (`added` green, `changed` amber, `removed` red, or VEX/syntax diagnostic error dot).
- **Separator:** Crisp `1 px` vertical hairline (`@gutter_border`) dividing the gutter surface (`@gutter_bg`) from the code canvas (`@editor_bg`).
- **Click Interaction:** Clicking a line number selects the entire line; dragging vertically across the gutter selects a contiguous range of lines.

#### Code Canvas, Caret & Highlights
- **Inner text margins:** `10 pt` leading padding (from gutter divider), `6 pt` top/bottom breathing room.
- **Current-Line Highlight:** Full-width horizontal band across the active line (and optionally matching line-number row) filled with `@current_line_bg`. Disabled cleanly while a multi-line selection is active so selection contrast dominates.
- **Caret (Text Cursor):** `1.5–2 px` vertical bar in `@cursor_fg`, full line height, crisp `530 ms` on / `530 ms` off blink cycle (pauses solid during active typing and arrow navigation).
- **Text Selection Highlight:**
  - *Focused editor:* Active Aqua accent wash (`@accent_500` at `28%` alpha on Light schemes / `34%` alpha on Dark schemes) so syntax token colors remain crisp and legible through the selection, with `border-radius: 2 pt` at line start/end caps.
  - *Unfocused editor (e.g., focus in Find bar or Sidebar):* Neutral translucent grey wash (`rgba(0,0,0,0.12)` Light / `rgba(255,255,255,0.14)` Dark).
- **Search-Match Highlights:**
  - *All matches:* Rounded `2 pt` pill fill in scheme `@search_match_bg` (warm yellow/amber) with high-contrast dark ink (`@search_match_fg`).
  - *Current / Active match:* Stronger saturated orange/amber fill (`#f37329` / `#cb4b16`) with pure white ink and a crisp `1 px` outer ring so the user's eye locks instantly onto the active match while stepping with `Ctrl+G` / `Enter`.
- **Bracket Matching:**
  - *Matched pair:* `2 pt` rounded box fill (`@bracket_match_bg`) with contrasting glyph (`@bracket_match_fg`) or subtle `1 px` outline around both opening and closing delimiters `()`, `[]`, `{}`.
  - *Unmatched bracket:* Strawberry red foreground (`@error_fg`) over muted highlight fill (`@bracket_mismatch_bg`).
- **Diagnostic Underlines:**
  - *Error:* `2 px` wavy underline in Strawberry red (`#c6262e` Light / `#ed5353` Dark).
  - *Warning:* `2 px` wavy underline in Lime/Amber (`#218c21` / `#d48e15`).
- **Visible Whitespace Markers:** Drawn in `@draw_spaces_fg` (muted gutter ink at `45%` opacity): centered dot `·` for spaces, slim right arrow `→` for tabs. Configurable mode: *For Selection* (default, plus trailing whitespace), *Current Line*, or *All*.

#### Right-Margin Guide (Line Width Guide)
- Off by default; toggled via Settings popover or Preferences (`default column: 80`, configurable `1–250`).
- Rendered as a crisp `1 px` vertical hairline at `x = text_pad_x + (margin_col × monospace_advance)` in `@right_margin_line`, with an optional whisper-soft `3%` tint wash extending to the right edge of the canvas so lines crossing column 80 stand out effortlessly without visual clutter.

#### Horizontal & Vertical Overlay Scrollbars
- **Style:** Pantheon auto-hiding floating overlay scrollbars (zero permanent gutter reservation, never shifting code width).
- **Vertical scrollbar:** Pinned `2 pt` from the trailing edge of the editor viewport. Resting thumb width `4 pt` (`rgba(0,0,0,0.28)` Light / `rgba(255,255,255,0.28)` Dark, `border-radius: 999 pt`, minimum thumb length `32 pt`); expands smoothly (`120 ms`) to `8 pt` on hover/drag (`0.52` opacity) over a faint translucent track; fades out after `800 ms` of scroll inactivity.
- **Horizontal scrollbar:** Pinned `2 pt` from the bottom edge of the editor viewport; appears **only** when *Wrap Long Lines* is OFF and at least one line exceeds viewport width. Same `4 pt → 8 pt` floating pill geometry.

#### Monospace Typography & Line Height
- **Primary Typeface:** `Roboto Mono` (Ruby bundled system monospace face, `font.FACE_MONO`), with optional user font override in Preferences.
- **Default Size:** `10 pt` (`13.33 px` at `1.0×` scale, scaled cleanly via Q16.16 live Retina scaling on HiDPI displays).
- **Zoom Range:** `7 pt` minimum to `72 pt` maximum (`Ctrl++` / `Ctrl+-` / `Ctrl+0` reset to `100%`, plus `Ctrl+MouseWheel`).
- **Line Height:** `1.45×` font em-size (`~19–20 pt` line box at default `10 pt` font) to guarantee generous vertical breathing room for descenders, wavy underlines, and rapid vertical scanning.
- **Tab Advance:** Strictly aligned to `tab_width × monospace_advance` (`default: 4`, range `2–16`).

---

## 4. Syntax Highlighting Color Palettes

Code ships four curated first-class color schemes — **elementary Light** (default in Light desktop mode), **Solarized Light**, **elementary Dark** (default in Dark desktop mode), and **Solarized Dark** — plus **elementary High Contrast Light** for high-visibility accessibility.

### 4.1 Complete Palette Role Matrix (Exact Hex Values)

| Semantic Role | elementary Light *(Default Light)* | Solarized Light | elementary Dark *(Default Dark)* | Solarized Dark |
| :--- | :---: | :---: | :---: | :---: |
| **Editor Background** (`text` bg) | `#f7efe1` | `#fdf6e3` | `#212730` | `#002b36` |
| **Primary Foreground** (`text` fg) | `#555761` | `#657b83` | `#d4d4d4` | `#839496` |
| **Current Line Highlight** | `#f3e7d3` | `#eee8d5` | `#2a3441` | `#073642` |
| **Gutter Background** | `#f3e7d3` | `#eee8d5` | `#1d2125` | `#073642` |
| **Gutter Border** (`1 px`) | `#e5d6bd` | `#ded7c2` | `#15191e` | `#0b3f4d` |
| **Gutter Line Numbers** (muted) | `#7e8087` | `#93a1a1` | `#667885` | `#586e75` |
| **Gutter Active Line Number** | `#555761` | `#586e75` | `#d4d4d4` | `#93a1a1` |
| **Cursor / Caret** | `#555761` | `#586e75` | `#d4d4d4` | `#93a1a1` |
| **Selection Background** | `@accent_500` @ 28% (`#3689e647`) | `@accent_500` @ 26% (`#268bd242`) | `@accent_500` @ 34% (`#64baff57`) | `@accent_500` @ 32% (`#268bd252`) |
| **Search Match** (bg / fg) | `#d48e15` / `#efdfc4` | `#b58900` / `#fdf6e3` | `#ffe16b` / `#0e141f` | `#b58900` / `#002b36` |
| **Active Search Match** (bg / fg) | `#cc3b02` / `#ffffff` | `#cb4b16` / `#ffffff` | `#ffa154` / `#0e141f` | `#cb4b16` / `#ffffff` |
| **Bracket Match** (bg / fg) | `#abacae` / `#efdfc4` | `#eee8d5` / `#cb4b16` | `#d4d4d4` / `#0e141f` | `#586e75` / `#fdf6e3` |
| **Bracket Mismatch** (bg / fg) | `#abacae` / `#c6262e` | `#eee8d5` / `#dc322f` | `#667885` / `#ed5353` | `#073642` / `#dc322f` |
| **Right-Margin Guide** (`1 px` / wash) | `#e0cfb2` / `#f1e2ca` | `#dcd5be` / `#eee8d5` | `#354050` / `#2a3441` | `#124857` / `#073642` |
| **Whitespace Markers** (`·`, `→`) | `#7e8087` (45% α) | `#93a1a1` (50% α) | `#667885` (50% α) | `#586e75` (55% α) |
| **Comments** (`def:comment`) | `#7e8087` *(italic doc)* | `#93a1a1` *(italic)* | `#667885` *(italic doc)* | `#586e75` *(italic)* |
| **Keywords / Statements** (`def:statement`) | `#cc3b02` (Orange 700) | `#859900` (Green) | `#ffa154` (Orange 300) | `#859900` (Green) |
| **Strings** (`def:constant` / `string`) | `#0e9a83` (Mint 700) | `#2aa198` (Cyan) | `#28bca3` (Mint 500) | `#2aa198` (Cyan) |
| **Numbers & Constants** (`def:constant`) | `#0e9a83` (Mint 700) | `#d33682` (Magenta) | `#28bca3` (Mint 500) | `#d33682` (Magenta) |
| **Special Chars / Escapes** | `#68b723` (Lime 500) | `#cb4b16` (Orange) | `#9bdb4d` (Lime 300) | `#cb4b16` (Orange) |
| **Types & Structs** (`def:type`) | `#d48e15` (Banana 700) | `#b58900` (Yellow) | `#ffe16b` (Banana 300) | `#b58900` (Yellow) |
| **Identifiers & Functions** (`def:identifier`) | `#3689e6` (Blueberry 500) | `#268bd2` (Blue) | `#64baff` (Blueberry 300) | `#268bd2` (Blue) |
| **Operators** (`def:operator`) | `#68b723` (Lime 500) | `#657b83` (Base00) | `#9bdb4d` (Lime 300) | `#839496` (Base0) |
| **Tags / Markup Elements** (`xml:tags`) | `#0e9a83` (Mint 700) | `#268bd2` (Blue) | `#28bca3` (Mint 500) | `#268bd2` (Blue) |
| **Properties / Attributes / Preprocessor** | `#a56de2` (Grape 500) | `#6c71c4` (Violet) | `#cd9ef7` (Grape 300) | `#6c71c4` (Violet) |
| **Notes / Annotations** (`def:note`) | `#bc245d` **Bold** | `#d33682` **Bold** | `#f4679d` **Bold** | `#d33682` **Bold** |
| **Errors** (`def:error`) | `#c6262e` **Bold** | `#dc322f` **Bold** | `#ed5353` **Bold** | `#dc322f` **Bold** |
| **Diff Gutter: Added / Changed / Removed** | `#68b723` / `#d48e15` / `#c6262e` | `#859900` / `#b58900` / `#dc322f` | `#9bdb4d` / `#ffe16b` / `#ed5353` | `#859900` / `#b58900` / `#dc322f` |

> **Accessibility Bonus — elementary High Contrast Light:** Background `#fafafa`, Foreground `#000000`, Current Line `#d4d4d4`, Gutter `#eaeaea` / `#1a1a1a`, Comments `#0d52bf` (italic), Keywords `#804b00` (bold), Statements `#cc3b02`, Strings `#bc245d`, Constants `#007367`, Types `#206b00` (bold), Identifiers `#0d52bf` (bold), Preprocessor/Attributes `#452981`, Errors `#a10705` (bold).

### 4.2 Ruby 7-Language Semantic Token Mapping

All seven native Ruby languages share one deterministic tokenizer mapping onto the palette roles above:

| Language | File Extension(s) | Keywords / Statements | Types / Tags | Properties / Preprocessor | Constants / Numbers / Strings | Comments |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Lua / Kahlua** | `.lua` | `local`, `function`, `if`, `then`, `end`, `return`, `for`, `while` | Built-in modules (`ui`, `table`, `math`) | Metamethods, `:method` | `"..."`, `'...'`, `[[...]]`, digits, `true`/`false`/`nil` | `--`, `--[[...]]` |
| **Hydro** | `.hydro` | `export`, `function`, `struct`, `if`, `while`, `return`, `import`, `asm` | `u8`, `u32`, `u64`, `i32`, `bool`, `*const` | `const`, `contract` | `"..."`, `'c'`, `0x…`, decimal literals | `//` |
| **Kyogre ASM** | `.asm` | `do`, `end`, `if`, `while`, `frame`, `let`, `ret`, `call`, `mov`, `add` | `struct`, `enum`, `abi.*`, register names | `import`, `export`, `contract`, `assert`, `section` | `"..."`, `0x…`, numeric immediates | `;` / `//` |
| **TOML** | `.toml` | `true`, `false` | `[section]` headers | Keys (`name =`, `permissions =`) | `"..."`, `'...'`, integers, arrays | `#` |
| **UIML** | `.uiml` | Event bindings (`on_click`) | Tags (`<Window>`, `<HeaderBar>`, `<Box>`, `<Button>`) | Attributes (`id=`, `class=`, `spacing=`) | Quoted attribute strings | `<!-- ... -->` |
| **CSS** | `.css` | `@define-color`, `!important` | Element & class selectors (`.suggested`, `:hover`) | CSS properties (`padding`, `background-color`, `border-radius`) | `#hex`, `rgba()`, `pt`/`px` numbers, strings | `/* ... */` |
| **VEX v1** | `.vex` | `vex`, `canvas`, `path`, `end`, `linear`, `radial`, `stop`, `group`, `clip` | Shape primitives (`rect`, `roundrect`, `circle`, `ellipse`, `line`, `move`, `cubic`, `close`) | Paint & stroke ops (`fill`, `stroke`, `stroke_width`, `opacity`, `transform`), `@ref` | `#RRGGBB`, `#RRGGBBAA`, `current`, `none`, Q32.16 coordinates | `//` |

---

## 5. Find & Replace Bar Anatomy

The Find & Replace bar slides smoothly down (`150 ms` ease-out reveal) at the top of the editor pane (immediately above the TabBar / editor canvas) when triggered via `Ctrl+F`, `Ctrl+H` / `Ctrl+R`, or the HeaderBar Find button. Pressing `Escape` dismisses the bar, clears transient search highlights, and returns focus to the editor caret.

### 5.1 Responsive Layout (`FlowBox` Two-Capsule Geometry)

- **Wide Window (`>= 720 pt` center pane):** Search capsule and Replace capsule sit side-by-side on a single `38 pt` row (`column_spacing: 6 pt`, `3 pt` vertical margin, `6 pt` horizontal outer margins, `1 px` bottom hairline).
- **Compact Window (`< 720 pt` center pane):** Capsules wrap cleanly into two stacked `34 pt` rows (`70 pt` total height) so neither text entry collapses below `140 pt`.

```text
Wide mode (38 pt height):
┌────────────────────────────────────────────────────────────────────────────────────────┐
│ [🔍 Find…                ][↓][↑][ 3 of 12 ▾ ]   [✎ Replace With…    ][Replace][All][×]│
└────────────────────────────────────────────────────────────────────────────────────────┘

Compact mode (70 pt height):
┌──────────────────────────────────────────────────────────┐
│ [🔍 Find…                            ][↓][↑][ 3 of 12 ▾ ]│
│ [✎ Replace With…                ][Replace][Replace All]  │
└──────────────────────────────────────────────────────────┘
```

### 5.2 Control Specification

1. **Search Linked Capsule (`height: 28 pt`, `border-radius: 4 pt` outer ends):**
   - **Find Entry (`hexpand: true`):** Leading `edit-find-symbolic` icon (clicking triggers Find Next), `"Find"` placeholder, trailing inline clear `×` icon when non-empty. Focusing auto-selects existing query; opening Find with editor text selected seeds the entry automatically.
   - **Next Match (`go-down-symbolic`, `28 × 28 pt`):** Jumps forward (`Enter`, `Down`, or `Ctrl+G`).
   - **Previous Match (`go-up-symbolic`, `28 × 28 pt`):** Jumps backward (`Shift+Enter`, `Up`, or `Ctrl+Shift+G`).
   - **Match Counter & Search Options Menu Button:** Displays compact tabular status (`"No Results"` muted, or `"3 of 12"` in `11 pt` small label) + `pan-down-symbolic` chevron. Clicking opens the **Search Options Popover**:
     - *Cyclic Search* (wrap around EOF/BOF) — switch row.
     - *Case Sensitive* — inline selector (`Never` | `Mixed Case` *(default — Smart Case)* | `Always`).
     - *Match Whole Words* — switch row.
     - *Use Regular Expressions* — switch row (when enabled, disables Cyclic, Case Sensitive, and Whole Words rows per upstream behavior).
   - **No-Match / Invalid-Regex Feedback:** Entry border shifts to subtle Strawberry `#c6262e` / `#ed5353` tint with `"No Results"` or `"Invalid Regex"` status text.
2. **Replace Linked Capsule (`height: 28 pt`, `border-radius: 4 pt` outer ends):**
   - **Replace Entry (`hexpand: true`):** Leading `document-edit-symbolic` icon, `"Replace With"` placeholder; pressing `Enter` replaces the current match and advances to the next.
   - **`Replace` Button:** Replaces active occurrence (insensitive when 0 matches).
   - **`Replace All` Button:** Replaces all occurrences in one atomic undo group (insensitive when 0 matches).
   - **Dismiss Button (`window-close-symbolic`, flat `26 × 26 pt`):** Closes Find & Replace bar (equivalent to `Escape`).

---

## 6. Welcome Screen Visual Design (0 Tabs Open)

When no documents are open, the TabBar and Find bar hide completely and the center pane renders a calm, centered Pantheon `Welcome` view over `@surface_content`.

```text
┌──────────────────────────────────────────────────────────────────────────────┐
│                                                                              │
│                               No Files Open                                  │  24 pt Semibold (@text_primary)
│                        Open a file to begin editing.                         │  14 pt Regular (@text_secondary)
│                                                                              │
│                    ┌────────────────────────────────────┐                    │
│                    │ [📄+]  New File                    │                    │  48 pt icon + 2-line text
│                    │        Create a new empty file.    │                    │  hover pill (radius 6 pt)
│                    └────────────────────────────────────┘                    │
│                    ┌────────────────────────────────────┐                    │
│                    │ [📂 ]  Open File                   │                    │
│                    │        Open a saved file.          │                    │
│                    └────────────────────────────────────┘                    │
│                    ┌────────────────────────────────────┐                    │
│                    │ [📁+]  Open Folder                 │                    │
│                    │        Add a project folder…       │                    │
│                    └────────────────────────────────────┘                    │
│                                                                              │
└──────────────────────────────────────────────────────────────────────────────┘
```

- **Vertical centering:** Flex-centered inside the viewport with `24 pt` minimum outer padding.
- **Heading Stack:**
  - Title: `"No Files Open"` (`24 pt` Inter Semibold, `@text_primary`).
  - Subtitle: `"Open a file to begin editing."` (`14 pt` Inter Regular, `@text_secondary`, `6 pt` below title).
- **Action Button Stack (`24 pt` below subtitle, `6 pt` vertical gap between rows, max width `360 pt`):**
  - Each action row is a flat full-width clickable tile (`padding: 10 pt 14 pt`, `border-radius: 6 pt`, hover background `@row_hover_bg`, active press tint):
    1. **`document-new` (`48 pt` full-color VEX icon)** — **New File** (`14 pt` Semibold) / `"Create a new empty file."` (`12 pt` secondary).
    2. **`document-open` (`48 pt` full-color VEX icon)** — **Open File** (`14 pt` Semibold) / `"Open a saved file."` (`12 pt` secondary).
    3. **`open-project` (`48 pt` full-color VEX icon)** — **Open Folder** (`14 pt` Semibold) / `"Add a project folder to the sidebar."` (`12 pt` secondary).
- **Drag-and-Drop Affordance:** Dropping one or more text files onto the Welcome screen highlights the pane with a `2 px` dashed `@accent_500` inset frame (`12 pt` margin, `8 pt` radius) and immediately opens each dropped file as a tab.

---

## 7. Bottom StatusBar & Format Popovers

Pinned to the bottom edge of the window (`26 pt` height, `1 px` top hairline border `@border_subtle`, recessed surface `@surface_statusbar`), the StatusBar exposes Code's document formatting controls cleanly without crowding the HeaderBar.

```text
┌────────────────────────────────────────────────────────────────────────────────────────┐
│ [ ⏚ Ln 42, Col 18 ▾ ] │ [ ⇥ Spaces: 4 ▾ ] │ [ {} Hydro ▾ ] │ UTF-8 · LF    Saved 14:22 │
└────────────────────────────────────────────────────────────────────────────────────────┘
```

### 7.1 StatusBar Segments (Left to Right)

| Segment | Alignment | Typography & Icon | Popover / Interaction |
| :--- | :--- | :--- | :--- |
| **Cursor & Selection (`Ln 42, Col 18`)** | Left | `11.5 pt` tabular sans (`view-continuous-symbolic` `12 pt` optional). When selection active, appends `· 3 lines, 84 chars` | Click or `Ctrl+I` opens **Go To Line Popover** (`12 pt` padding, `"Go To Line:"` label + `100 pt` entry accepting `line` or `line:col` / `line.col`; `Enter` jumps & focuses editor) |
| **Indentation (`Spaces: 4` / `Tabs: 4`)** | Left | `11.5 pt` Regular (`format-indent-more-symbolic` `12 pt`) | Click opens **Indentation Popover**: optional EditorConfig override info banner, *Automatic Indentation* switch, *Insert Spaces Instead of Tabs* switch, and *Tab Width* stepper (`2–16`) |
| **Language (`Hydro`, `VEX v1`, …)** | Left | `11.5 pt` Regular (`application-x-class-file-symbolic` `12 pt`) | Click opens **Language Popover** (`max-height: 350 pt`): `"Filter languages"` live `SearchEntry` (`12 pt` margins) + scrollable radio list (*Plain Text* + all 7 Ruby languages sorted alphabetically) |
| **Encoding & Line Ending (`UTF-8 · LF`)** | Left | `11.5 pt` muted `@text_secondary` | Displays active encoding (`UTF-8`) and detected line endings (`LF` / `CRLF`); click offers quick `LF ↔ CRLF` conversion for active buffer |
| **Transient Status / Diagnostics** | Right | `11.5 pt` `@text_secondary` (`12 pt` trailing inset) | Displays concise plain-English feedback (`"Ready"`, `"Saved"`, `"Undo"`, `"Read-only (file > 32 KiB)"`, or live VEX validation summary with status dot) |

- **Interactive Segment Styling:** Flat hoverable pills (`height: 20 pt`, `padding: 0 8 pt`, `border-radius: 3 pt`, `1 px` vertical hairline dividers at `50%` height between segments); hover fills with `@row_hover_bg`, open popover holds depressed active tint.
- **Empty State (0 tabs open):** Left document segments hide cleanly, leaving only subtle right-aligned `"Ready"` status or hiding the bar cleanly when no tabs exist.

---

## 8. Format & Settings Popover (HeaderBar Menu)

Anchored directly beneath the HeaderBar `open-menu-symbolic` button (`width: 248 pt`, `border-radius: 6 pt`, `1 px` crisp border, soft elevation shadow `0 4px 14px`), combining upstream elementary Code's instant visual controls with clean editor toggles:

```text
┌─────────────────────────────────────┐
│   [  −  │   100%   │  +  ]          │  Zoom segmented capsule (12 pt margins)
│   [ 🔍 Page  │  🔎 Project ]        │  Find segmented capsule (12 pt margins)
├─────────────────────────────────────┤
│   Follow System Style         [●──] │  SwitchModelButton
│     (●)   ( )   ( )   ( )   ( )     │  Revealed when Follow System = OFF:
│     eLit  sLit  eDrk  sDrk  HiC     │  24 pt circular color-scheme swatches
│   [ ◧  │   ⬓   │   ◨ ]              │  Panels capsule (Sidebar / Term / Preview)
├─────────────────────────────────────┤
│   Wrap Long Lines             [──●] │  SwitchModelButton
│   Show Line Width Guide (80)  [●──] │  SwitchModelButton
│   Save Files When Changed     [──●] │  SwitchModelButton
├─────────────────────────────────────┤
│   Preferences…                      │  Opens modal Preferences dialog
└─────────────────────────────────────┘
```

1. **Zoom Control Row:** Homogeneous 3-segment linked capsule (`height: 28 pt`, `margin: 12 pt 12 pt 6 pt 12 pt`):
   - `zoom-out-symbolic` (`Ctrl+-`), dynamic percentage label `100%` (`Ctrl+0` resets to `10 pt`), `zoom-in-symbolic` (`Ctrl++`).
2. **Find Action Row:** Homogeneous 2-segment linked capsule (`height: 28 pt`, `margin: 0 12 pt 12 pt 12 pt`):
   - `find-on-page-symbolic` (toggle Find on Page `Ctrl+F`) | `edit-find-symbolic` (Find in Project `Ctrl+Shift+F`).
3. **Color Scheme Section:**
   - **Follow System Style** toggle (`SwitchModelButton`). When ON, automatically tracks Emerald Light (`elementary Light`) / Dark (`elementary Dark`).
   - When OFF, a smooth `Revealer` exposes circular **Color Scheme Swatch Radio Buttons** (`24 × 24 pt` circles, `10 pt` internal dot/check in scheme foreground, `1 px` subtle border, `2 px` `@accent_500` ring when selected, tooltip showing scheme name):
     - **elementary Light** (`#f7efe1` fill / `#555761` check)
     - **Solarized Light** (`#fdf6e3` fill / `#657b83` check)
     - **elementary Dark** (`#212730` fill / `#d4d4d4` check)
     - **Solarized Dark** (`#002b36` fill / `#839496` check)
     - **High Contrast** (`#fafafa` fill / `#000000` check)
4. **Panels Segmented Toggle Row:** Homogeneous 3-segment linked capsule (`margin: 6 pt 12 pt`):
   - Left Sidebar (`panel-left-symbolic`, `F9` / `Ctrl+\`), Bottom Terminal (`panel-bottom-symbolic`, `Ctrl+Alt+T`), Right Preview / Outline (`panel-right-symbolic`, `Alt+\` / `Ctrl+Shift+P`).
5. **Quick Editor Switches:** *Wrap Long Lines*, *Show Line Width Guide (80)*, and *Save Files When Changed (Autosave)*.
6. **Preferences… Row:** Full-width `ModelButton` opening the modal **Preferences** dialog (2-tab `ModeButtons` switcher: **Behavior** — General/Autosave/Strip Trailing Whitespace/Smart Cut-Copy, Indentation, Projects — and **Editor** — Bracket Highlighting, Syntax Highlighting, Whitespace Mode, Mini Map, Line Wrap, Line Width Guide Column, Monospace Font Picker).

---

## 9. Right-Click Context Menus

All context menus follow Milotic / Pantheon menu geometry: `min-width: 180 pt`, `border-radius: 6 pt`, `6 pt` vertical container padding, `28 pt` row height, `10 pt` horizontal row padding, right-aligned muted keyboard shortcut hints (`11 pt`, `0.55` opacity), and `9 pt` separator rows (`1 px` centered hairline).

### 9.1 Editor Viewport Context Menu

| Section | Item Label | Shortcut | Enabled Condition |
| :--- | :--- | :---: | :--- |
| **Clipboard** | Undo | `Ctrl+Z` | Undo stack non-empty |
| | Redo | `Ctrl+Shift+Z` | Redo stack non-empty |
| *— sep —* | Cut | `Ctrl+X` | Selection active (or always if Smart Cut/Copy enabled) |
| | Copy | `Ctrl+C` | Selection active (or always if Smart Cut/Copy enabled) |
| | Paste | `Ctrl+V` | Clipboard contains UTF-8 text & buffer writable |
| | Delete | `Del` | Selection active & buffer writable |
| | Select All | `Ctrl+A` | Buffer non-empty |
| *— sep —* | Toggle Comment | `Ctrl+/` | Active language defines comment syntax |
| | Duplicate Line / Selection | `Ctrl+D` | Buffer writable |
| | Sort Selected Lines | `F5` | Multi-line selection active |
| | Go to Matching Bracket | `Ctrl+M` | Caret adjacent to `()`, `[]`, or `{}` |
| *— sep —* | Mark Line | `Alt+=` | Always |
| | Previous Mark / Next Mark | `Alt+Left` / `Alt+Right` | Document has >= 1 nav mark |

### 9.2 Tab Context Menu

| Section | Item Label | Shortcut |
| :--- | :--- | :---: |
| **Window** | Open in New Window | `Ctrl+Alt+N` |
| | Duplicate Tab | `Ctrl+Shift+K` |
| *— sep —* | Close Tabs to the Right | — |
| | Close Other Tabs | `Ctrl+Shift+W` |
| | Close Tab | `Ctrl+W` |

### 9.3 Project Sidebar Context Menus

- **File Row:** *Open in New Window*, *Open In…* submenu, `—`, *Rename…* (`F2`), *Delete* (destructive red hover text).
- **Subfolder Row:** *New* submenu (*New File*, *New Folder*), `—`, *Find in Folder…*, *Open in Terminal*, `—`, *Rename…* (`F2`), *Delete*.
- **Project Root Row:** *Set as Active Project*, *Find in Project…* (`Ctrl+Shift+F`), `—`, *Hide / Restore Project Documents*, *Close Project Documents*, `—`, *Close Folder*, *Close Other Folders*.

---

## 10. Ruby's Live VEX v1 Preview Split Card

A signature Ruby capability built directly on `user/lib/gfx/vector.asm` (`docs/spec/13-vex-vector-format.md`): whenever a developer edits any `.vex` vector asset (application icons, symbolic UI icons, illustrations), Code renders a live, zero-latency, transactional preview right beside the source buffer on every keystroke.

### 10.1 Activation & Split Layout

- **Auto-Reveal:** Opening or switching to a `.vex` tab automatically opens the trailing Live VEX v1 Preview pane (and highlights the HeaderBar `Preview` toggle button). Switching to a non-`.vex` tab cleanly collapses the pane while preserving the user's preferred preview state per `.vex` tab.
- **Pane Geometry:** Default `260 pt` width (`min: 180 pt`, `max: 420 pt` or 45% of available editor width), docked to the right of the editor viewport and separated by a `1 px` vertical hairline (`@gutter_border`, `6 pt` drag hit-target).
- **Surface:** Cool recessed `@surface_sidebar` backdrop (`#f3f3f3` Light / `#1d2125` Dark) so the centered preview card reads as a crisp physical inspection stage.

```text
┌──────────────────────────────┐
│ VEX v1 LIVE PREVIEW   [▤|☀|☾]│  28 pt mini-header (11 pt Semibold tracked uppercase + backdrop mode)
│                              │
│     ┌──────────────────┐     │
│     │░░░░░░░░░░░░░░░░░░│     │  Square Preview Card:
│     │░░░  ╭──────╮  ░░░│     │  • 64–240 pt logical (capped 480 px @ 2× Retina)
│     │░░░  │  <>  │  ░░░│     │  • 8 pt transparency checkerboard
│     │░░░  ╰──────╯  ░░░│     │  • Live transactional vector.asm render
│     │░░░░░░░░░░░░░░░░░░│     │  • 1 px rounded border (radius 4 pt):
│     └──────────────────┘     │    neutral when valid, #ed5353 ring on error
│         canvas 64×64         │  11 pt muted metadata caption (8 pt below card)
│                              │
├──────────────────────────────┤  1 px hairline
│ ● Valid VEX v1 (240×240)     │  28 pt diagnostic footer (Lime LED = valid / Strawberry LED = error)
└──────────────────────────────┘
```

### 10.2 Visual & Transactional Details

1. **Mini-Header (`28 pt` height, `12 pt` horizontal padding):**
   - Left: `"VEX v1 LIVE PREVIEW"` in `11 pt` Inter Semibold (`letter-spacing: 0.04 em`, `@text_secondary`).
   - Right: Compact 3-segment backdrop toggle (`Checkerboard` default | `Light Card #ffffff` | `Dark Card #1e1e1e`) so icon authors can immediately verify legibility and symbolic `current` foreground tinting on both Light and Dark Emerald surfaces.
2. **Centered Preview Stage Card:**
   - **Sizing:** `card_size = clamp(min(pane_w - 28 pt, avail_h - 36 pt), 64 pt, 240 pt)`, capped at `480 px` physical pixels on HiDPI displays to stay strictly inside the bounded `2 MiB` VEX scratch arena.
   - **Checkerboard Backdrop:** Alternating `8 pt` squares (`#f0f0f0` / `#dcdcdc` in Light mode; `#2a2a2d` / `#1e1e21` in Dark mode), clipped strictly to the `4 pt` card corner radius.
   - **Vector Execution:** Invokes `user/lib/gfx/vector.asm` (`_gfx_vec_render`) directly against the active tab's in-memory UTF-8 text buffer with `tint_argb = @editor_fg` (or `#222222` / `#f2f2f2` matching the chosen Light/Dark backdrop toggle) so `current` symbolic icons render authentically.
   - **Transactional Atomicity (Zero-Crash Guarantee):** Per Spec 13 §2, malformed source never paints a half-rendered image or crashes the editor. On error, the card holds a clean empty checkerboard (or optionally the last valid frame at `30%` ghost opacity) framed by a `1 px` Strawberry red `#ed5353` border.
   - **Canvas Caption (`8 pt` below card):** Compact `11 pt` tabular monospace readout of the declared `canvas W×H` viewBox (e.g., `canvas 64×64 · 14 ops`).
3. **Diagnostic Status Footer (`28 pt` height, `1 px` top hairline):**
   - Leading `8 pt` circular status indicator (`border-radius: 999 pt`):
     - **Valid:** Lime `#68b723` dot + `"Valid VEX v1 (240×240)"` in `@text_primary`.
     - **Error:** Strawberry `#ed5353` dot + exact Spec 13 diagnostic category (`"Syntax error"`, `"Range error"`, `"Limit exceeded"`, `"Unbalanced block"`, `"Invalid ref"`) + `"Line N, Col M"` in `11.5 pt` Semibold.
   - **Click-to-Jump & Editor Sync:** Clicking an error diagnostic in the footer immediately moves the editor caret to `(Line N, Col M)` and centers that line in the viewport; meanwhile, the editor highlights the offending line with a subtle error gutter dot and wavy red underline until fixed.

---

## 11. Typography, Spacing Rhythm & Chrome Token Mapping

### 11.1 UI Type Scale

| Role | Family | Size | Weight | Line Height | Usage |
| :--- | :--- | :---: | :---: | :---: | :--- |
| **Welcome Title (`H1`)** | Inter | `24 pt` | Semibold (600) | `1.25` | `"No Files Open"` empty state heading |
| **Welcome Subtitle / Action Title** | Inter | `14 pt` | Regular / Semibold | `1.35` | Welcome description & action titles |
| **HeaderBar Document Title** | Inter | `13 pt` | Bold (700) | `1.15` | Active filename in centered HeaderBar |
| **Sidebar / Menu / Dialog Body** | Inter | `12.5 pt` | Regular (400) | `1.35` | Sidebar tree items, context menus, popovers |
| **Tab Label** | Inter | `12 pt` | Medium (500) / Regular | `1.2` | Active / inactive document tab titles |
| **StatusBar & Badges** | Inter | `11.5 pt` | Regular / Semibold | `1.2` | `Ln/Col`, `Spaces: 4`, Language, Encoding, search counts |
| **Subtitle / Section Micro-Header** | Inter | `11 pt` | Regular / Semibold | `1.15` | HeaderBar folder path, `"VEX v1 LIVE PREVIEW"`, shortcut hints |
| **Code Editor Body** | Roboto Mono | `10 pt` *(7–72 pt)* | Regular (400) | `1.45` | Source text canvas & tabular line numbers (`9.2 pt`) |

### 11.2 Spacing Rhythm

- **Micro (`3–4 pt`):** Find bar vertical margins (`3 pt`), button/entry radius (`4 pt`), inline badge padding (`4 pt`), gutter diff stripe (`4–5 pt`).
- **Base (`6 pt`):** HeaderBar outer & inter-control spacing (`6 pt`), Welcome action row gap (`6 pt`), icon-to-label gap (`6 pt`), menu vertical container padding (`6 pt`).
- **Section (`12 pt`):** Popover outer margins (`12 pt`), Preferences section spacing (`12 pt`), editor leading text padding (`10–12 pt`), VEX preview header padding (`12 pt`).
- **Major (`24 pt`):** Welcome title-to-actions gap (`24 pt`), Preferences category group gap (`24 pt`).

### 11.3 Chrome Light vs. Dark Token Mapping

UI chrome follows Emerald's Light/Dark theme (or the chosen color scheme's dark/light polarity when *Follow System Style* is OFF), honoring the user's selected Aqua accent (`Blue` default `#3689e6` / `#64baff`, plus `Purple`, `Pink`, `Red`, `Orange`, `Yellow`, `Green`, `Graphite`):

| Semantic Chrome Token | Light Mode Value | Dark Mode Value | Usage |
| :--- | :--- | :--- | :--- |
| `@surface_headerbar` | `#ececec` → `#e2e2e2` gradient (`#f2f2f2` backdrop) | `#323232` → `#2b2b2b` gradient (`#2e2e2e` backdrop) | Unified CSD HeaderBar |
| `@surface_sidebar` | `#f3f3f3` | `#24282e` | Project Sidebar & VEX Preview Pane backdrop |
| `@surface_content` | `#ffffff` | `#1e1e1e` | Welcome View canvas |
| `@tabbar_bg` | `#e4e4e4` | `#191d23` | Recessed Document TabBar well |
| `@surface_findbar` | `#ececec` | `#282c33` | Slide-down Find & Replace bar |
| `@surface_statusbar` | `#ededed` | `#23272e` | Bottom `26 pt` StatusBar |
| `@surface_popover` | `#ffffff` (`0 4px 12px rgba(0,0,0,0.16)`) | `#303030` (`0 4px 14px rgba(0,0,0,0.45)`) | Settings menu, Format popovers, Context menus |
| `@border_subtle` | `rgba(0, 0, 0, 0.14)` | `rgba(0, 0, 0, 0.48)` + `rgba(255,255,255,0.05)` inner | HeaderBar, SplitPane, TabBar, StatusBar hairlines |
| `@border_control` | `rgba(0, 0, 0, 0.22)` | `rgba(0, 0, 0, 0.55)` | Entry wells, linked segmented controls, preview card frame |
| `@text_primary` | `#222222` | `#f2f2f2` | Window title, active labels, menu items |
| `@text_secondary` | `#555753` (`rgba(0,0,0,0.68)`) | `#b4b4b4` (`rgba(255,255,255,0.68)`) | Folder subtitle, inactive tabs, StatusBar metadata, preview header |
| `@row_hover_bg` | `rgba(0, 0, 0, 0.045)` | `rgba(255, 255, 255, 0.06)` | Hover on sidebar rows, tabs, Welcome tiles, StatusBar pills |
| `@sidebar_selected_bg` | `rgba(0, 0, 0, 0.08)` | `rgba(255, 255, 255, 0.10)` | Active file row in Project Sidebar |
| `@checkerboard_a / _b` | `#f0f0f0` / `#dcdcdc` (`8 pt` squares) | `#2a2a2d` / `#1e1e21` (`8 pt` squares) | Live VEX v1 Preview transparency stage |

---

## 12. Complete Symbolic & Color Icon Inventory

| Surface | Icon Name | Size | Style |
| :--- | :--- | :---: | :--- |
| **Window Chrome** | `window-close-symbolic`, `window-maximize-symbolic`, `window-restore-symbolic` | `16 pt` | Symbolic |
| **HeaderBar Actions** | `panel-left-symbolic`, `document-open-symbolic`, `document-new-symbolic`, `document-save-symbolic`, `document-save-as-symbolic`, `document-revert-symbolic`, `view-dual-symbolic`, `edit-find-symbolic`, `open-menu-symbolic` | `16–24 pt` | Symbolic |
| **TabBar** | `list-add-symbolic`, `window-close-symbolic`, `document-open-recent-symbolic`, `emblem-readonly-symbolic` | `12–16 pt` | Symbolic |
| **Project Sidebar** | `folder-symbolic`, `folder-open-symbolic`, `text-x-generic-symbolic`, `git-symbolic`, `pan-end-symbolic`, `pan-down-symbolic`, `emblem-git-modified-symbolic`, `emblem-git-new-symbolic` | `12–16 pt` | Symbolic |
| **Find & Replace Bar** | `edit-find-symbolic`, `go-down-symbolic`, `go-up-symbolic`, `pan-down-symbolic`, `document-edit-symbolic`, `edit-clear-symbolic`, `window-close-symbolic` | `14–16 pt` | Symbolic |
| **Settings & Format Popovers** | `zoom-out-symbolic`, `zoom-in-symbolic`, `find-on-page-symbolic`, `edit-find-symbolic`, `panel-left-symbolic`, `panel-bottom-symbolic`, `panel-right-symbolic`, `format-indent-more-symbolic`, `application-x-class-file-symbolic`, `view-continuous-symbolic` | `12–16 pt` | Symbolic |
| **Welcome View** | `document-new`, `document-open`, `open-project` | `48 pt` | Full-color VEX |
| **Live VEX Preview** | `image-x-generic-symbolic`, `weather-clear-symbolic` (Light backdrop), `weather-clear-night-symbolic` (Dark backdrop) | `14 pt` | Symbolic |
