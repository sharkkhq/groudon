# Calculator — Visual & UX Design Specification

> **Clean-room visual and interaction specification** for Emerald's Calculator (`/apps/Calculator.app`), targeting 1:1 fidelity with elementary OS 8 (Pantheon Calculator) ergonomics, typography, spatial rhythm, and Light/Dark visual harmony on Milotic (UIML + Scoped CSS + Kahlua).

---

## 1. Design Philosophy & Visual Identity

Calculator is a compact, tactile utility designed for instant arithmetic and clean scientific expansion without visual bloat:

- **Monochrome-first keycap discipline:** Numeric keys, arithmetic operators, and scientific functions share one calm, uniform raised keycap surface. Only **two** semantic accents appear in the entire keypad: **Destructive Red** on `C` and **System Accent (`.suggested-action`)** on `=`.
- **Zero wasted chrome:** A flat, titleless CSD `HeaderBar` merges seamlessly into the window body, keeping the footprint tight and immediately readable.
- **Instant keyboard + pointer parity:** The expression display holds focus on launch and after every button click or mode toggle; typing, selecting, copying, pasting, and clicking keys work together seamlessly.
- **Dynamic system accent:** While Calculator's app icon and store branding use Mint 500 (`#28bca3`), all in-window highlights (entry focus ring, `=` suggested key, History list selection, and `Insert` action) follow the user's active desktop accent ramp (`Blue`, `Purple`, `Pink`, `Red`, `Orange`, `Yellow`, `Green`, `Graphite`).

---

## 2. Window Geometry, Sizing & Chrome

### 2.1 Footprint & Non-Resizable Layout

The window is **non-resizable** (`resizable = false`). Its dimensions are derived deterministically from a strict `65 × 43 pt` keycap grid with uniform `6 pt` spacing and `6 pt` outer margins, expanding smoothly in width when Extended Mode is toggled open.

| Metric | Basic Mode | Extended Mode | Notes |
| :--- | :---: | :---: | :--- |
| **Resizable** | No | No | Fixed compact utility window; animates width on mode toggle |
| **Window corner radius** | `6 pt` | `6 pt` | Standard CSD rounded window corners with 1px translucent border |
| **HeaderBar height** | `36–38 pt` | `36–38 pt` | Compact `default-decoration` + `flat` CSD bar |
| **Outer content margins** | `6 pt` all sides | `6 pt` all sides | Left, right, top, bottom padding around the keypad container |
| **Grid column & row gap** | `6 pt` | `6 pt` | Identical horizontal and vertical spacing everywhere |
| **Inter-panel gap (Basic ↔ Extended)** | — | `6 pt` | Seamless continuation of the 6 pt grid rhythm |
| **Button cell size** | `65 × 43 pt` | `65 × 43 pt` | Uniform across all Basic and Extended keys |
| **Row count & homogeneity** | 6 rows (homogeneous) | 6 rows (homogeneous) | Display row (Row 0) matches keycap row height so Row 0 of Extended aligns edge-for-edge |
| **Basic grid width** | `278 pt` | `278 pt` | `(4 × 65) + (3 × 6)` |
| **Extended grid width** | `0 pt` | `278 pt` | `(4 × 65) + (3 × 6)` |
| **Total window width** | **`290 pt`** | **`574 pt`** | Basic: `278 + 12`; Extended: `278 + 6 + 278 + 12` |
| **Grid height (6 rows)** | `288 pt` | `288 pt` | `(6 × 43) + (5 × 6)` (up to ~`300 pt` if H2 display font sets homogeneous row height to `45 pt`) |
| **Total window height (default)** | **`~338 pt`** | **`~338 pt`** | HeaderBar (`38`) + margins (`12`) + grid (`288`) |
| **Total window height (with error InfoBar)** | **`~376 pt`** | **`~376 pt`** | Warning InfoBar (`~38 pt`) slides smoothly down below HeaderBar |

### 2.2 Multi-Window & Session Persistence

- **Multiple windows:** Launching Calculator again or choosing **New Window** opens an independent window instance.
- **Saved state:**
  - `extended-shown` (boolean, default `false`): Persists whether the Extended panel opens expanded or collapsed.
  - `entry-content` (string, default `""`): Restored only for the primary (first) window, subject to desktop privacy settings.
  - `decimal-places` (integer, default `5` in schema; display evaluation formats up to 9 significant fractional digits with trailing zeros stripped).

---

## 3. Flat HeaderBar Specification

The HeaderBar uses elementary's **`flat`** and **`default-decoration`** styling:
- **Background:** Seamless with the window body — no bottom divider line, no header gradient shift.
- **Title text:** Visually omitted (empty title widget). The logical title `"Calculator"` is exposed only to the window manager (Multitasking View, dock tooltip, accessibility).
- **Drag handle:** The empty span between the Close button and the right-hand controls serves as a window drag region.
- **Window buttons:** **Close-left only** (no Maximize button because the window is non-resizable; no Minimize button per Pantheon HIG).

### HeaderBar Controls (Left → Right)

| Position | Control | Widget Type | Symbolic Icon (`16×16 pt`) | Tooltip | Initial / Dynamic State |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Left (Start)** | Close Window | CSD Window Button | `window-close-symbolic` | `"Close"` | Always enabled |
| **Right (Inner)** | History | Flat Icon Button | `document-open-recent-symbolic` (counter-clockwise clock) | `"History"` | **Disabled (dimmed)** when history is empty; enabled once ≥ 1 calculation is recorded |
| **Right (Outer)** | Extended Mode | Flat Toggle Button | `view-sidebar-end-symbolic` (rounded window frame with 25%-opacity shaded right sidebar pane) | Collapsed: `"Show extended functionality"`<br>Expanded: `"Hide extended functionality"` | Displays subtle recessed circular/rounded-pill highlight when active (`checked`); toggling immediately returns focus and cursor position to the expression entry |

```text
┌───────────────────────────────────────────────────┐
│  ✕                                      ⟲   [◫]  │  ← Flat CSD HeaderBar (36–38 pt)
├───────────────────────────────────────────────────┤
```

---

## 4. Expression Display Area & Inline Error Feedback

### 4.1 Expression Display Well

Positioned in **Row 0 of the Basic grid**, spanning columns `0..3` (`278 pt` wide × `43 pt` minimum height, filling the homogeneous row height).

- **Extended Mode width behavior:** When Extended Mode expands, the expression display **remains 4 columns wide (`278 pt`) directly above the Basic keypad** — it does **not** stretch across all 8 columns. Row 0 of the Extended panel (`MS`, `(`, `)`, `log₁₀`) sits immediately to its right, aligned top-to-top and bottom-to-bottom with the display well.
- **Recessed well appearance:**
  - Elevated inset look: pure white (`#ffffff`) surface in Light mode, deep charcoal well (`#1c1c1c`) in Dark mode.
  - Corner radius: `3–4 pt`.
  - Subtle inner top shadow (`inset 0 1px 2px rgba(0, 0, 0, 0.08)` Light / `rgba(0, 0, 0, 0.35)` Dark) to read clearly as an editable recessed input field rather than a raised button.
  - Focused state: crisp `1 px` solid system-accent border + `2–3 px` soft translucent accent halo (`rgba(accent, 0.25)`), matching elementary's focused entry style.
- **Typography & alignment:**
  - **Horizontal alignment:** Strictly **right-aligned** (`xalign = 1` / `text-align: right`).
  - **Scale & weight:** Elementary `h2` scale — **`20–22 pt`** (`~1.5rem`), regular/light weight (`400`), Inter / system sans-serif with **`font-variant-numeric: tabular-nums lining-nums`** so digits never jitter horizontally while editing or cycling results.
  - **Horizontal padding:** `8–10 pt` right/left inner padding so the text caret (`|`) never touches the right border.
  - **Horizontal overflow:** Scrolls smoothly horizontally when expressions exceed `278 pt`; never wraps to two lines and never enlarges window height.
- **Direct editing & input normalization:**
  - Full caret movement, mouse/keyboard text selection, `Ctrl+C` (copies selection, or entire entry if nothing is selected), `Ctrl+V` (pastes at cursor / replaces selection), `Ctrl+Z` (pops previous expression from history into the entry), and `Escape` (clears entry).
  - Real-time symbol substitution while typing:
    - `/` → `÷`
    - `*` → `×`
    - `.` or `,` → active locale decimal separator (radix character).
  - Formatted evaluation output:
    - Rounded to 9 decimal places with trailing fractional zeros and dangling radix character stripped.
    - Locale thousands separators inserted into the integer part (e.g., `4,984`, `12,000`).

### 4.2 Inline Warning InfoBar

- **Placement:** Stacked in the root vertical container **between the flat HeaderBar and the 6 pt padded keypad container**, spanning the full current window width (`290 pt` in Basic mode, `574 pt` in Extended mode).
- **Visibility:** Hidden (`revealed = false`, `height: 0`) by default. Slides open smoothly when an evaluation, memory store/add/subtract, or scanning error occurs.
- **Appearance:**
  - Warning semantic banner (`message_type = WARNING`): warm Banana tint background, subtle bottom hairline separator, centered or start-aligned single-line plain-English text (`12–13 pt`, medium contrast), **no close button**.
  - Auto-dismisses immediately on any edit to the expression entry, on Clear (`C` / `Escape`), or on a successful evaluation.
- **Standard error messages:**
  - `"Mismatched parenthesis."`
  - `"Content of parentheses is mismatched."`
  - `"'<token>' is invalid."`
  - `"'<char>' is unknown."`

---

## 5. Basic 4-Column Button Grid

Below the expression entry (Row 0), the Basic keypad forms a **4-column × 5-row** grid of uniform `65 × 43 pt` keys with `6 pt` row and column gaps.

### 5.1 Wireframe (Basic Mode — `290 × 338 pt`)

```text
┌───────────────────────────────────────────────────────┐
│  ✕                                          ⟲    ◫   │
│  ┌─────────────────────────────────────────────────┐  │
│  │                                               | │  │  Row 0: Entry (4 cols)
│  └─────────────────────────────────────────────────┘  │
│  ┌──────────┐ ┌──────────┐ ┌──────────┐ ┌──────────┐  │
│  │    C     │ │    ⌫     │ │    %     │ │    ÷     │  │  Row 1: Clear/Edit/Op
│  └──────────┘ └──────────┘ └──────────┘ └──────────┘  │
│  ┌──────────┐ ┌──────────┐ ┌──────────┐ ┌──────────┐  │
│  │    7     │ │    8     │ │    9     │ │    ×     │  │  Row 2
│  └──────────┘ └──────────┘ └──────────┘ └──────────┘  │
│  ┌──────────┐ ┌──────────┐ ┌──────────┐ ┌──────────┐  │
│  │    4     │ │    5     │ │    6     │ │    −     │  │  Row 3
│  └──────────┘ └──────────┘ └──────────┘ └──────────┘  │
│  ┌──────────┐ ┌──────────┐ ┌──────────┐ ┌──────────┐  │
│  │    1     │ │    2     │ │    3     │ │    +     │  │  Row 4
│  └──────────┘ └──────────┘ └──────────┘ └──────────┘  │
│  ┌──────────┐ ┌──────────┐ ┌──────────┐ ┌──────────┐  │
│  │    0     │ │    .     │ │   ANS    │ │    =     │  │  Row 5
│  └──────────┘ └──────────┘ └──────────┘ └──────────┘  │
└───────────────────────────────────────────────────────┘
```

> **Parity note regarding `±` (sign toggle):** Upstream elementary OS 8 Calculator deliberately **does not include a `±` button** in the Basic grid. Negative values are typed directly with the minus key (`−`), which the expression scanner recognizes as unary negation at the start of an expression or immediately following an operator, function, or `(`. Row 1 uses `C`, Backspace icon, `%`, `÷`, and Row 5 uses `0`, `.`, `ANS`, `=`.

### 5.2 Complete Basic Key Matrix

| Row | Col | Label / Icon | Unicode / Asset | Style Class | Typography | Tooltip | Behavior & Sensitivity |
| :-: | :-: | :--- | :--- | :--- | :--- | :--- | :--- |
| 1 | 0 | **`C`** | `C` | `.destructive-action` | Body (`13–14 pt`, medium, white) | `"Clear entry"` + `Escape` accel | Clears entry, resets cursor to 0, dismisses error InfoBar |
| 1 | 1 | **Backspace icon** | `edit-clear-symbolic` (`16×16 pt`) | Standard keycap *(explicitly NOT frameless `.image-button`)* | Centered symbolic icon | `"Backspace"` | Deletes character immediately preceding caret |
| 1 | 2 | **`%`** | `%` (U+0025) | Standard keycap | Body (`13–14 pt`, regular) | `"Percentage"` | Inserts `%` (postfix divide-by-100 operator) |
| 1 | 3 | **`÷`** | `÷` (U+00F7) | Standard keycap + `h3` | `h3` (`16–18 pt`, regular/medium) | `"Divide"` | Inserts `÷` |
| 2 | 0 | **`7`** | `7` | Standard keycap | Body (`13–14 pt`, tabular) | — | Inserts `7` |
| 2 | 1 | **`8`** | `8` | Standard keycap | Body (`13–14 pt`, tabular) | — | Inserts `8` |
| 2 | 2 | **`9`** | `9` | Standard keycap | Body (`13–14 pt`, tabular) | — | Inserts `9` |
| 2 | 3 | **`×`** | `×` (U+00D7) | Standard keycap + `h3` | `h3` (`16–18 pt`, regular/medium) | `"Multiply"` | Inserts `×` |
| 3 | 0 | **`4`** | `4` | Standard keycap | Body (`13–14 pt`, tabular) | — | Inserts `4` |
| 3 | 1 | **`5`** | `5` | Standard keycap | Body (`13–14 pt`, tabular) | — | Inserts `5` |
| 3 | 2 | **`6`** | `6` | Standard keycap | Body (`13–14 pt`, tabular) | — | Inserts `6` |
| 3 | 3 | **`−`** | `−` (U+2212) | Standard keycap + `h3` | `h3` (`16–18 pt`, regular/medium) | `"Subtract"` | Inserts `-` / `−` |
| 4 | 0 | **`1`** | `1` | Standard keycap | Body (`13–14 pt`, tabular) | — | Inserts `1` |
| 4 | 1 | **`2`** | `2` | Standard keycap | Body (`13–14 pt`, tabular) | — | Inserts `2` |
| 4 | 2 | **`3`** | `3` | Standard keycap | Body (`13–14 pt`, tabular) | — | Inserts `3` |
| 4 | 3 | **`+`** | `+` (U+002B) | Standard keycap + `h3` | `h3` (`16–18 pt`, regular/medium) | `"Add"` | Inserts `+` |
| 5 | 0 | **`0`** | `0` | Standard keycap | Body (`13–14 pt`, tabular) | — | Inserts `0` |
| 5 | 1 | **`.`** | Locale radix (`.` / `,`) | Standard keycap | Body (`13–14 pt`, tabular) | — | Inserts locale decimal character |
| 5 | 2 | **`ANS`** | `ANS` | Standard keycap | Body (`13–14 pt`, uppercase) | `"Insert last result"` | **Disabled until history non-empty**; inserts most recent result at cursor |
| 5 | 3 | **`=`** | `=` (U+003D) | `.suggested-action` + `h2` | `h2` (`20–22 pt`, medium/bold) | `"Calculate Result"` | Evaluates expression, appends to history, updates entry & enables `History`, `ANS`, `GT` |

### 5.3 Visual Distinction Between Key Roles

1. **Numeric & Utility Keys (`0`–`9`, `.`, `%`, Backspace, `ANS`):** Raised neutral keycap with subtle vertical sheen, 1px hairline border, 1px inner top highlight, and 1px bottom drop shadow. Backspace keeps full keycap chrome (never bare/frameless).
2. **Binary Operator Column (`÷`, `×`, `−`, `+`):** Identical neutral keycap surface to prevent rainbow clutter, visually distinguished purely by **`h3` typographic scale** (`~16–18 pt` crisp mathematical symbols) and dedicated right-hand column alignment.
3. **Clear Key (`C`):** High-contrast **Strawberry Red `.destructive-action`** fill with white label and crimson border — provides immediate spatial anchoring at top-left of the keypad so destructive clear is unmistakable.
4. **Equals Key (`=`):** **System-Accent `.suggested-action`** surface with **`h2` typographic scale** (`~20–22 pt`) — uses elementary OS 8's soft translucent accent tint + crisp accent hairline border + deep high-contrast accent glyph in Light mode, and rich accent surface + bright foreground in Dark mode.
5. **Disabled Keys (`ANS`, `MR`, `MC`, `GT` when inactive):** Flat muted surface (no gradient, no drop shadow), softened border, ~42% opacity foreground text.

---

## 6. Extended (Scientific & Memory) Panel Layout

### 6.1 Side-by-Side Expansion & Overflow Discipline

- **Position:** Placed immediately to the **right** of the Basic grid inside a horizontal slide revealer (`slide-left` reveal transition) with `margin-start: 6 pt`.
- **No clipping of focus outlines:** The revealer container **must** use `overflow: visible` once expanded (or maintain sufficient clip margin) so keyboard focus outlines around perimeter Extended buttons (`MS`, `log₁₀`, `GT`, `x⁻¹`) are never cropped.
- **Row alignment:** Contains 6 homogeneous rows matching Rows `0..5` of the Basic grid, so `MS` / `(` / `)` / `log₁₀` sit cleanly beside the expression display well, and `GT` / `π` / `e` / `x⁻¹` align flush with `0` / `.` / `ANS` / `=`.

### 6.2 Wireframe (Extended Mode — `574 × 338 pt`)

```text
┌────────────────────────────────────────────────────────────────────────────────────────────────────────┐
│  ✕                                                                                          ⟲   (◫)   │
│  ┌───────────────────────────────────────────────┐  ┌─────────┐ ┌─────────┐ ┌─────────┐ ┌─────────┐   │
│  │                                             | │  │   MS    │ │    (    │ │    )    │ │  log₁₀  │   │  Row 0
│  └───────────────────────────────────────────────┘  └─────────┘ └─────────┘ └─────────┘ └─────────┘   │
│  ┌─────────┐ ┌─────────┐ ┌─────────┐ ┌─────────┐    ┌─────────┐ ┌─────────┐ ┌─────────┐ ┌─────────┐   │
│  │    C    │ │    ⌫    │ │    %    │ │    ÷    │    │   MR    │ │   xʸ    │ │    √    │ │   ln    │   │  Row 1
│  └─────────┘ └─────────┘ └─────────┘ └─────────┘    └─────────┘ └─────────┘ └─────────┘ └─────────┘   │
│  ┌─────────┐ ┌─────────┐ ┌─────────┐ ┌─────────┐    ┌─────────┐ ┌─────────┐ ┌─────────┐ ┌─────────┐   │
│  │    7    │ │    8    │ │    9    │ │    ×    │    │   M+    │ │   sin   │ │  sinh   │ │  sin⁻¹  │   │  Row 2
│  └─────────┘ └─────────┘ └─────────┘ └─────────┘    └─────────┘ └─────────┘ └─────────┘ └─────────┘   │
│  ┌─────────┐ ┌─────────┐ ┌─────────┐ ┌─────────┐    ┌─────────┐ ┌─────────┐ ┌─────────┐ ┌─────────┐   │
│  │    4    │ │    5    │ │    6    │ │    −    │    │   M−    │ │   cos   │ │  cosh   │ │  cos⁻¹  │   │  Row 3
│  └─────────┘ └─────────┘ └─────────┘ └─────────┘    └─────────┘ └─────────┘ └─────────┘ └─────────┘   │
│  ┌─────────┐ ┌─────────┐ ┌─────────┐ ┌─────────┐    ┌─────────┐ ┌─────────┐ ┌─────────┐ ┌─────────┐   │
│  │    1    │ │    2    │ │    3    │ │    +    │    │   MC    │ │   tan   │ │  tanh   │ │  tan⁻¹  │   │  Row 4
│  └─────────┘ └─────────┘ └─────────┘ └─────────┘    └─────────┘ └─────────┘ └─────────┘ └─────────┘   │
│  ┌─────────┐ ┌─────────┐ ┌─────────┐ ┌─────────┐    ┌─────────┐ ┌─────────┐ ┌─────────┐ ┌─────────┐   │
│  │    0    │ │    .    │ │   ANS   │ │    =    │    │   GT    │ │    π    │ │    e    │ │   x⁻¹   │   │  Row 5
│  └─────────┘ └─────────┘ └─────────┘ └─────────┘    └─────────┘ └─────────┘ └─────────┘ └─────────┘   │
└────────────────────────────────────────────────────────────────────────────────────────────────────────┘
```

### 6.3 Complete Extended Key Matrix & Functional Grouping

All 24 Extended keys use the standard `65 × 43 pt` neutral keycap styling and regular UI typography (`13–14 pt`), with proper superscript/subscript formatting (`~70%` font size, offset baseline without expanding row height).

| Row | Col 0 (Memory & Total) | Col 1 (Group / Power / Trig / Const) | Col 2 (Group / Root / Hyp / Const) | Col 3 (Log / Inv Trig / Reciprocal) |
| :-: | :--- | :--- | :--- | :--- |
| **0** | **`MS`** — *"Set memory value"*<br>Evaluates current entry and stores in memory; enables `MR` and `MC` | **`(`** — *"Start Group"*<br>Inserts `(` | **`)`** — *"End Group"*<br>Inserts `)` | **`log₁₀`** (`log` + sub `10`) — *"Logarithm Base 10"*<br>Function `log` |
| **1** | **`MR`** — *"Recall value from memory"*<br>**Initially disabled**; inserts formatted memory value | **`xʸ`** (`x` + sup `y`) — *"Exponent"*<br>Inserts `^` | **`√`** (U+221A) — *"Root"*<br>Function `√` | **`ln`** — *"Natural Logarithm"*<br>Function `ln` |
| **2** | **`M+`** — *"Add to stored value"*<br>Silently evaluates entry and adds to memory | **`sin`** — *"Sine"*<br>Function `sin` | **`sinh`** — *"Hyperbolic Sine"*<br>Function `sinh` | **`sin⁻¹`** (`sin` + sup `-1`) — *"Inverse Sine"*<br>Function `asin` |
| **3** | **`M−`** (`M` + U+2212) — *"Subtract from stored value"*<br>Silently evaluates entry and subtracts from memory | **`cos`** — *"Cosine"*<br>Function `cos` | **`cosh`** — *"Hyperbolic Cosine"*<br>Function `cosh` | **`cos⁻¹`** (`cos` + sup `-1`) — *"Inverse Cosine"*<br>Function `acos` |
| **4** | **`MC`** — *"Clear memory"*<br>**Initially disabled**; resets memory to `0` and disables `MR` & `MC` | **`tan`** — *"Tangent"*<br>Function `tan` | **`tanh`** — *"Hyperbolic Tangent"*<br>Function `tanh` | **`tan⁻¹`** (`tan` + sup `-1`) — *"Inverse Tangent"*<br>Function `atan` |
| **5** | **`GT`** — *"Grand Total"*<br>**Initially disabled**; clears entry and inserts sum of all history results | **`π`** (U+03C0) — *"Pi"*<br>Inserts `π` | **`e`** — *"Euler's Number"*<br>Inserts `e` | **`x⁻¹`** (`x` + sup `-1`) — *"Reciprocal"*<br>Wraps entry in `1/(…)` and evaluates immediately |

### 6.4 Functional Interaction Details

- **Selection-aware function wrapping:** Clicking any function key (`√`, `log₁₀`, `ln`, `sin`, `sinh`, `sin⁻¹`, `cos`, `cosh`, `cos⁻¹`, `tan`, `tanh`, `tan⁻¹`):
  - If text is selected in the entry, replaces the selection with `<fn>(<selected>)` and places the caret right after `)`.
  - If nothing is selected, inserts `<fn>` at the caret.
- **Logical visual grouping:**
  - **Column 0** acts as a dedicated vertical **Memory & Totals rail** (`MS`, `MR`, `M+`, `M−`, `MC`, `GT`).
  - **Rows 0–1 (Cols 1–3)** pair **Grouping** (`(`, `)`) and **Powers/Roots** (`xʸ`, `√`) alongside **Logarithms** (`log₁₀`, `ln`).
  - **Rows 2–4 (Cols 1–3)** form a clean **3×3 Trigonometry matrix** ordered left-to-right as *standard → hyperbolic → inverse* and top-to-bottom as *sin → cos → tan*.
  - **Row 5 (Cols 1–3)** anchors **Mathematical Constants** (`π`, `e`) beside **Reciprocal** (`x⁻¹`).
- **Trig units:** Radians (matching standard mathematical evaluator behavior; e.g., `sin(π ÷ 2) = 1`, `atan(1) = 0.785398163`).

---

## 7. History UI Specification

### 7.1 Structure & Layout

Upstream elementary OS 8 presents History in a compact transient dialog (`History`, non-deletable titlebar, `transient_for` the parent Calculator window). On Milotic/Emerald, this may be presented either as a faithful **transient modal sheet/dialog** or as a **compact popover anchored directly beneath the HeaderBar History button** — both must preserve the exact 3-zone structure, proportions, and controls below:

```text
┌─────────────────────────────────────────────────────┐
│  Insert a previous expression or result into the    │  ← Wrapped caption (12 pt margin)
│  current calculation.                               │
│                                                     │
│  ┌───────────────────────────────────────────────┐  │
│  │  89 × 56                              4,984   │  │  ← Framed 2-col scrollable list
│  │  sin(π ÷ 2)                               1   │  │    (min height 125 pt, h3 scale,
│  │  (2 + 2) × 2.2                          8.8   │  │     newest entry at top)
│  │                                               │  │
│  └───────────────────────────────────────────────┘  │
│                                                     │
│       Value to insert:  ○ Expression   ● Result     │  ← Radio choice (Result default)
│                                                     │
│  [ Clear History ]              [ Close ] [ Insert ]│  ← Action bar (12 pt spacing)
└─────────────────────────────────────────────────────┘
```

### 7.2 Exact Metrics & Controls

| Zone | Element | Geometry & Styling | Behavior |
| :--- | :--- | :--- | :--- |
| **Container** | Dialog / Popover body | Min width `~305 pt` (`200 + 75` list columns + `24 pt` margins + borders); `12 pt` outer margins; `12 pt` row & column gaps | Transient to parent window; `Escape` dismisses |
| **Zone 1** | Description caption | Left-aligned, word-wrapped, regular body text (`13 pt`) | Copy: `"Insert a previous expression or result into the current calculation."` |
| **Zone 2** | Scrollable History List | Bordered inset frame (`1 px` hairline border, `3–4 pt` radius), `min-height: 125 pt`, vertical scrolling, **no column headers**, `h3` typography (`15–16 pt`, tabular figures) | Reverse-chronological (newest calculation prepended at index 0). Live-updates if left open while calculating. Two columns:<br>• **Col 0 (Expression):** `min-width: 200 pt`, left-aligned<br>• **Col 1 (Result):** `min-width: 75 pt`, right-aligned (or clean tabular column) |
| **Zone 3** | Insert-mode selector | Single horizontal row: right-aligned label `"Value to insert:"`, radio `"Expression"`, radio `"Result"` (**active by default**) | Selects whether clicking **Insert** copies Col 0 (Expression) or Col 1 (Result) |
| **Zone 4** | Action Bar | Three buttons with `6–12 pt` spacing:<br>1. **`Clear History`** — `.destructive-action` (left)<br>2. **`Close`** — standard neutral button (right)<br>3. **`Insert`** — `.suggested-action` (rightmost) | • **Clear History:** Empties history list, disables `ANS`, `GT`, and HeaderBar `History` button, dismisses UI<br>• **Close:** Dismisses without modifying entry<br>• **Insert:** Inserts selected row's Result or Expression at entry cursor, restores entry focus, dismisses UI |

---

## 8. Light & Dark Theme Token Harmony

All colors bind to Emerald's calibrated elementary Light/Dark semantic tokens and Aqua accent ramps (`100 / 300 / 500 / 700 / 900`) — zero hardcoded single-theme hex literals in component rules.

### 8.1 Surface, Border & Text Tokens

| Element | Light Theme | Dark Theme |
| :--- | :--- | :--- |
| **Window & Flat HeaderBar background** | `#fafafa` (Silver 100 / `--surface-bg`) | `#272727` (`--surface-bg`) |
| **Window outer border** | `rgba(0, 0, 0, 0.20)` (`1 px`) | `rgba(0, 0, 0, 0.65)` + `inset 0 0 0 1px rgba(255, 255, 255, 0.06)` |
| **Expression entry background** | `#ffffff` (`--input-bg`) | `#1c1c1c` (`--input-bg`) |
| **Expression entry border (idle)** | `rgba(0, 0, 0, 0.22)` (`1 px`) | `rgba(0, 0, 0, 0.50)` (`1 px`) |
| **Expression entry border (focused)** | `1 px` `--accent-500` + `0 0 0 2px rgba(accent-500, 0.25)` | `1 px` `--accent-500` + `0 0 0 2px rgba(accent-500, 0.35)` |
| **Primary text & digits** | `#333333` (`--text-primary`) | `#f0f0f0` (`--text-primary`) |
| **Disabled text (`ANS`, `MR`, `MC`, `GT`, History icon)** | `rgba(51, 51, 51, 0.40)` (`--text-disabled`) | `rgba(240, 240, 240, 0.35)` (`--text-disabled`) |
| **Standard keycap background** | Linear gradient `#fefefe` → `#f4f4f4` | Linear gradient `#3a3a3a` → `#333333` |
| **Standard keycap border** | `rgba(0, 0, 0, 0.20)` (`1 px`) | `rgba(0, 0, 0, 0.45)` (`1 px`) |
| **Standard keycap highlights/shadow** | `inset 0 1px 0 rgba(255, 255, 255, 0.85)`, `0 1px 1px rgba(0, 0, 0, 0.06)` | `inset 0 1px 0 rgba(255, 255, 255, 0.07)`, `0 1px 1px rgba(0, 0, 0, 0.25)` |
| **Disabled keycap background** | `#efefef` (flat, no drop shadow) | `#2e2e2e` (flat, no drop shadow) |
| **`.destructive-action` (`C`, `Clear History`)** | Gradient `#d4353d` → `#c6262e` (Strawberry 500), border `#a10705`, text `#ffffff` | Gradient `#c6262e` → `#a81d24`, border `#7a0000`, text `#ffffff` |
| **`.suggested-action` (`=`, `Insert`)** | Soft tinted accent wash (`--accent-100` / `rgba(accent-500, 0.20)`), border `rgba(accent-700, 0.45)`, glyph `--accent-900` (e.g., deep Blueberry `#002e99`) | Translucent accent fill (`rgba(accent-500, 0.32)` or calibrated `--accent-500`), border `rgba(accent-300, 0.55)`, glyph `#ffffff` |
| **Warning InfoBar** | Background `#fff394` (Banana 100), border-bottom `rgba(173, 95, 0, 0.25)`, text `#3d2800` | Background `#4a3912` (Banana 900 wash), border-bottom `rgba(249, 196, 64, 0.25)`, text `#ffe16b` |
| **HeaderBar icons (enabled)** | `#333333` / `#555761` | `#e0e0e0` |
| **HeaderBar icons (disabled)** | `rgba(51, 51, 51, 0.35)` | `rgba(224, 224, 224, 0.30)` |

### 8.2 Interactive Feedback States (Hover, Active, Toggled, Focus)

| State | Standard Keycap | `.destructive-action` (`C`) | `.suggested-action` (`=`) | HeaderBar Icon Button |
| :--- | :--- | :--- | :--- | :--- |
| **Hover** | Subtle brightness lift (`#ffffff` → `#f8f8f8` Light; `#424242` → `#3b3b3b` Dark), border +5% contrast | Slightly brighter crimson (`#de3f47` Light; `#d12d35` Dark) | Accent tint deepens ~+6% opacity; border sharpens | Translucent circular/rounded fill (`rgba(0,0,0,0.06)` Light; `rgba(255,255,255,0.08)` Dark) |
| **Active / Pressed** | Outer shadow removed; recessed fill (`#e8e8e8` Light; `#2b2b2b` Dark) + `inset 0 1px 2px rgba(0,0,0,0.14)` | Darker pressed crimson (`#a10705`) + inner top shadow | Deeper accent tint + inner top shadow | Slightly deeper fill (`rgba(0,0,0,0.12)` Light; `rgba(255,255,255,0.15)` Dark) |
| **Toggled ON (`Extended`)** | — | — | — | Persistent circular/rounded recessed pill (`rgba(0,0,0,0.10)` Light; `rgba(255,255,255,0.14)` Dark) around `view-sidebar-end-symbolic` |
| **Keyboard Focus (`:focus-visible`)** | `2 px` solid `--accent-500` ring with `1 px` outer halo; never clipped by grid/revealer edges | `2 px` solid `--accent-500` ring offset by `1 px` | `2 px` solid `--accent-500` ring | `2 px` solid `--accent-500` ring around button bounds |

- **Release-inside tracking:** Pressing a key highlights its Active state; dragging the pointer outside the key's bounding box before releasing cancels activation cleanly without inserting a character.

---

## 9. Keyboard Shortcuts & Evaluation UX Contract

| Shortcut | Action |
| :--- | :--- |
| `0`–`9`, `.`, `,`, `+`, `-`, `*`, `/`, `(`, `)`, `%`, `^` | Direct expression input (with `*` → `×`, `/` → `÷`, `.`/`,` → locale radix) |
| `Enter` / `Return` / Keypad `Enter` | Evaluate expression (`=`) |
| `Escape` | Clear entry (`C`) and dismiss warning InfoBar |
| `Backspace` | Delete character before cursor |
| `Ctrl+Z` | Undo last calculation (restores previous expression from history stack) |
| `Ctrl+C` | Copy selected text, or full entry text when no selection exists |
| `Ctrl+V` | Paste clipboard text at cursor (replacing active selection) |
| `Ctrl+Q` | Quit Calculator |

### Expression Evaluator Highlights

- **Operator precedence:** Postfix `%` (highest) > scientific notation `E` > right-associative exponent `^` > left-associative `*`/`×`, `/`/`÷`, `mod` > left-associative `+`, `-`/`−`.
- **Implicit multiplication:** Automatically inserted between a number or `)` and an adjacent function, constant, `(`, or number (e.g., `2π`, `3(4+5)`, `(1+2)(3+4)`).
- **Leading decimals:** `.5` automatically normalizes to `0.5`; `-.25^2` evaluates cleanly as `0.0625`.
- **Constants & functions:** `π`/`pi`, `e`, `sin`, `cos`, `tan`, `sinh`, `cosh`, `tanh`, `asin`, `acos`, `atan`, `log` (base 10), `ln` (natural), `exp`, `sqrt`/`√`.

---

## 10. Milotic Implementation Notes (Emerald Alignment)

- **Bundle structure:** `/apps/Calculator.app` containing `app.toml`, `icon.vex` (Mint 500 calculator icon), `view.uiml`, `style.css`, and `main.lua` (hosted on shared `milotic.exe` with least-privilege default handles only — no extra hardware or filesystem grants required beyond optional `/settings` preference persistence).
- **UIML structure:**
  - `Window` (`resizable="false"`, `title="Calculator"`)
    - `HeaderBar` (`class="flat default-decoration"`, close-left only, right-end `IconButton` for History + `ToggleButton` for Extended)
    - `VBox` (root content)
      - `InfoBar` (`class="warning"`, conditionally revealed)
      - `HBox` (`padding: 6px`)
        - `Grid` (`id="basic-grid"`, 4 columns × 6 homogeneous rows, `gap: 6px`, Row 0 = `Entry` spanning 4 cols)
        - `Revealer` (`id="extended-revealer"`, `overflow: visible`, `margin-left: 6px` when open) → `Grid` (`id="extended-grid"`, 4 columns × 6 homogeneous rows, `gap: 6px`)
- **Zero-allocation steady state:** Fixed 44-key widget tree (20 Basic + 24 Extended) plus bounded history ring buffer; zero idle CPU (`Port`-blocked event loop); damage-rect redraws on button hover/press and cursor blink only.
