# Emerald Onboarding — Visual & UX Design Specification

**Status:** Authoritative Design Spec (Clean-Room)  
**Target Stack:** Emerald Desktop / Porygon CSD / Milotic (UIML + Scoped CSS) / VEX v1  
**Visual Standard:** 1:1 Pantheon / elementary OS 8 visual craft with Apple HIG ergonomics and Emerald Aqua accent ramps  

---

## 1. Design Goals & Architectural Principles

Onboarding is the first graphical window a user meets on a fresh Emerald desktop session (and optionally in a concise *"What's New"* mode after major system upgrades when unseen feature steps exist). Its visual demeanor must feel **calm, welcoming, unhurried, and unmistakably native**:

- **Focused Single-Task Card:** One clear decision per step, centered on the desktop with generous whitespace so the user is never confronted by dense forms or technical jargon.
- **Live Direct Manipulation:** Choosing a visual style (`Default` / `Dark` / `Sunset to Sunrise`) or an Aqua accent color updates the Onboarding window and desktop shell immediately—no "Apply" button required.
- **Forgiving, Reversible Navigation:** Every step can be revisited via `Previous`, skipped safely from the welcome screen via `Skip All`, or revisited later in System Settings (`Klink`).
- **Fixed Card Geometry:** All pages share an identical window footprint so transitioning between steps never causes jarring window resizes or jumping button positions.
- **Crisp Vector Precision:** All hero artwork, miniature desktop previews, medallions, and symbolic glyphs are rendered via VEX v1 at live Q16.16 Retina scale factors.

---

## 2. Window Proportions, Chrome & Vertical Rhythm

### 2.1 Window Geometry & Placement

| Property | Value | Notes |
| :--- | :--- | :--- |
| **Window Class** | Centered Utility / Setup Card (`CSD`) | Non-resizable top-level surface (`min == max == default`). |
| **Logical Size** | **`480pt × 504pt`** | Fixed across all pages to prevent height jitter during slide transitions. Fits cleanly on displays down to `800 × 600` (and `>= 491pt` compact viewports). |
| **Placement** | Centered in primary work area | `x = (workarea_w - 480) / 2`, `y = (workarea_h - 504) / 2`. |
| **Corner Radius** | `12pt` | All four corners rounded uniformly. |
| **Perimeter Border** | `1px` crisp stroke | Light: `rgba(0, 0, 0, 0.14)` · Dark: `rgba(255, 255, 255, 0.12)` outer + `1px` top specular inset. |
| **Window Shadow** | Layered ambient + contact shadow | Focused: `0 18pt 42pt rgba(0,0,0,0.22), 0 4pt 10pt rgba(0,0,0,0.14)` (deepened in Dark mode). |
| **Resizable / Maximizable** | `false` / `false` | No resize edges, no maximize button, no fullscreen toggle. |
| **Accessible Title** | `"Set up Emerald"` (or `"Welcome"`) | Exposed to Porygon, Pelipper dock tooltip, and assistive tech; not drawn visibly inside the HeaderBar. |

### 2.2 Flat Borderless CSD HeaderBar

Onboarding uses a **flat, borderless, single-control HeaderBar** that blends invisibly into the window canvas:

- **Height:** `36pt`.
- **Surface Fill:** `transparent` (inherits `--surface-window` directly).
- **Bottom Divider / Shadow:** **None** (`border-bottom: none; box-shadow: none`).
- **Left Control Slot (Close-Left Only):**
  - Contains **only** the standard CSD Close button (`×` symbolic glyph, `12pt` icon inside a `24pt × 24pt` circular/rounded hit target, centered vertically at `y = 6pt`, inset `12pt` from the left window edge).
  - Resting state: `transparent` background, `--text-tertiary` glyph.
  - Hover state: circular subtle wash (`rgba(0,0,0,0.06)` Light / `rgba(255,255,255,0.08)` Dark), `--text-primary` glyph.
  - Pressed state: `rgba(0,0,0,0.11)` Light / `rgba(255,255,255,0.14)` Dark with release-inside tracking.
  - Action: Safely dismisses Onboarding without losing any preferences already toggled during the session.
- **Center & Right Slots:** Completely empty. No title text, no minimize button, no maximize button, no overflow menu.
- **Drag Region:** The entire `36pt` strip outside the Close button (`x = 40pt .. 480pt`) acts as the CSD window-move drag region.

### 2.3 Inner Padding, Content Clamp & Vertical Rhythm

All internal spacing adheres strictly to the **6pt / 12pt Pantheon HIG rhythm**:

```text
+----------------------------------------------------------------------+  y = 0
|  [×]                   (Flat Borderless HeaderBar, 36pt)             |
+----------------------------------------------------------------------+  y = 36
|                           12pt top air                               |  (48pt optical top margin)
|   <-- 56pt -->  +------------------------------------+  <-- 56pt --> |
|                 |       [ 64pt–80pt Hero Icon ]      |               |
|                 |              12pt gap              |               |
|                 |           Title-1 Heading          |               |
|                 |               6pt gap              |               |
|                 |   Calm centered 2-line secondary   |               |
|                 |     description (max 368pt wide)   |               |
|                 |                                    |               |
|                 |              24pt gap              |               |
|                 |                                    |               |
|                 |     Interactive Content Stage      |               |
|                 |  (flex: 1, vertically & horiz.     |               |
|                 |   centered within 368pt clamp)     |               |
|                 |                                    |               |
|                 +------------------------------------+               |
|                          24pt bottom air                             |
+----------------------------------------------------------------------+  y = 444 (1px hairline)
|  18pt [ Skip All / Previous ]   • ━━ • • •   [ Next / Get Started ]  |  60pt Persistent Footer
+----------------------------------------------------------------------+  y = 504
```

| Layout Metric | Measurement | Rationale |
| :--- | :--- | :--- |
| **Content Column Clamp** | **`368pt` max width** | Horizontally centered inside the `480pt` window (`56pt` side breathing room), guaranteeing comfortable line lengths and balanced card grids. |
| **Minimum Horizontal Padding** | `24pt` left / right | Safety floor if viewport shrinks on narrow screens. |
| **Hero Top Clearance** | `12pt` below `36pt` HeaderBar (`48pt` from window top) | Eliminates visual dead-band while keeping the Close button clearly detached from the hero art. |
| **Hero Icon → Heading Gap** | `12pt` (`SINGLE`) | Tightly binds emblem and title into one optical unit. |
| **Heading → Description Gap** | `6pt` (`HALF`) | Keeps primary and secondary copy cohesive. |
| **Hero Block → Interactive Stage Gap** | `24pt` (`DOUBLE`) | Clean separation between editorial context and interactive controls. |
| **Interactive Stage Alignment** | `flex: 1`, `align: center`, `justify: center` | Centers sparse controls (e.g., Night Light switch) gracefully while letting richer stages (Style, Housekeeping) fill the vertical cavity evenly. |
| **Interactive Stage → Footer Hairline** | `24pt` minimum bottom clearance | Guarantees controls never crowd the action bar divider. |
| **Persistent Action Bar Height** | `60pt` (`1px` top hairline + `12pt` top/bottom + `34pt` control row + `18pt` left/right padding) | Anchors navigation at an unwavering pixel coordinate on every page. |

---

## 3. Page Hero Structure

Every Onboarding page opens with the exact same centered three-part hero stack (`HeaderArea`):

### 3.1 Hero Vector Illustration & Badge (`64pt`–`96pt`)

| Variant | Outer Footprint | Artwork Spec | Usage |
| :--- | :--- | :--- | :--- |
| **Standard Feature Icon** | **`64pt × 64pt`** | Full-color VEX v1 vector illustration centered horizontally. | Style (`preferences-desktop-theme`), Night Light (`night-light`), Housekeeping (`preferences-system-privacy-housekeeping`), Updates (`system-software-update`), Guest/Advisory pages. |
| **Badged Hero Icon** | **`64pt × 64pt`** base + **`32pt × 32pt`** overlay badge | Secondary `32pt` full-color VEX badge anchored to the bottom-right corner (`align: end / end`) over the `64pt` base emblem. | Returning *"What's New"* Welcome mode (OS emblem + update badge). |
| **Welcome OS Wallpaper Tile** | **`64pt × 64pt`** outer (`56pt × 56pt` tile + `4pt` halo margin; optional **`72pt`** hero variant) | Rounded squircle (`12pt` corner radius) displaying the active default wallpaper behind a translucent vertical Aqua accent tint (`25%` light tint top → `50%` mid accent bottom), framed by a `1px` chromatic-dark border (`HSL(accent_h, 5%, 45%)` Light / `15%` Dark), 4-side specular glass inner bevel (`30%` top, `7%` sides, `20%` bottom), layered soft drop shadow, and a centered **`48pt`** crisp white symbolic OS mark with a subtle 2-stop icon drop shadow. | First-run `Welcome!` page. Live-updates its tint and chromatic shadow as the user changes accent color! |
| **Completion Medallion** | **`80pt × 80pt`** (permitted range `72pt`–`96pt`) | Celebratory circular green completion badge with soft ambient halo (fully specified in §4.5). | Final `Ready to Go` page. |

### 3.2 `title-1` Bold Heading

| Token / Property | Specification |
| :--- | :--- |
| **Font Family** | `Inter` |
| **Font Size** | **`24pt`** (`title-1` / `H1`) |
| **Font Weight** | **`700`** (Bold) |
| **Line Height** | `29pt` (`1.20`) |
| **Letter Spacing** | `-0.02em` |
| **Alignment** | Horizontally centered (`text-align: center`), single line preferred (max 2 lines for long localizations). |
| **Color** | `--text-primary` (`#202124` Light / `#F5F6F8` Dark; contrast `>= 13:1`). |
| **Copy Style** | Short, friendly, plain English (`Welcome!`, `Choose Your Look`, `Night Light`, `Housekeeping`, `Automatic Updates`, `Ready to Go`). |

### 3.3 Calm Centered 2-Line Secondary Copy

| Token / Property | Specification |
| :--- | :--- |
| **Font Family** | `Inter` |
| **Font Size** | **`13pt`** |
| **Font Weight** | **`400`** (Regular) |
| **Line Height** | `19pt` (`1.46`) |
| **Max Line Width** | **`356pt`** (inside the `368pt` clamp, targeting ~46–56 characters per line so copy wraps cleanly into **2 balanced lines**). |
| **Alignment** | Horizontally centered (`text-align: center`, balanced wrapping when supported). |
| **Color** | `--text-secondary` (`#555761` Light / `#B6BAC4` Dark; guaranteed `>= 6.0:1` WCAG AA contrast). |
| **Tone** | Calm, reassuring, benefit-focused. Explains *why* the setting helps without jargon or alarmism. |

---

## 4. Interactive Visual Widgets & Page Catalog

### 4.1 Desktop Style Preview Cards (`Choose Your Look`)

The Style page presents desktop appearance choices as a horizontal radio group of tactile miniature desktop cards, followed `24pt` below by the Aqua Accent Swatch row.

#### Card Row Layout
- **2-Card Mode (`Default` + `Dark`):** Horizontal row, `gap: 16pt`, centered. Each miniature preview viewport is `138pt × 96pt` (`1.4375:1` ratio) inside a `154pt`-wide radio card.
- **3-Card Mode (`Default` + `Dark` + `Sunset to Sunrise` — canonical):** Horizontal row, `gap: 10pt`, centered inside the `368pt` clamp. Each radio card is **`116pt` wide** (`3 × 116 + 2 × 10 = 368pt`):
  - Card container padding: `6pt` top/left/right, `8pt` bottom.
  - Inner miniature desktop viewport: **`104pt × 72pt`** (`1.444:1` ratio, scaled cleanly from the `86 × 64` reference scene with `6pt` inner corner radius).
  - Label below viewport: `6pt` vertical gap, `12pt` `Inter` centered (`Default`, `Dark`, `Sunset to Sunrise`; allows 2-line wrap on long localized strings with uniform card height via equal-height flex alignment).

#### Exact Miniature Desktop Scene Proportions (`86 × 64` Normalized Reference Grid)

Every miniature desktop preview composites **five exact proportional layers** inside its clipped rounded viewport (`border-radius: 6pt`):

| Layer | Normalized Rect (`x, y, w, h` on `86 × 64` grid) | `% of Viewport` | Default (Light) Styling | Dark Styling |
| :--- | :--- | :--- | :--- | :--- |
| **1. Wallpaper Backdrop** | `(0, 0, 86, 64)` | `100% × 100%` | User's current wallpaper (`cover`), fallback `#FFFFFF` + subtle `10%` top-to-bottom Aqua accent tint (`--accent-300` → `--accent-500`). | User's current wallpaper (`cover`) dimmed by a `45%` translucent black scrim (`rgba(0,0,0,0.45)`); fallback `#272727` + `10%` Aqua tint. |
| **2. Background Window** (upper-left) | `(3.9, 13.2, 32, 22)`, `rx = 1.5` | `37.2% × 34.4%` | Dark-chrome window fill `#4D4D4D` (demonstrating depth), `1px` outer stroke `#000` at `75%`, `1px` white top bevel at `15%`, dual drop shadow (`20%` ambient + `50%` contact). | Identical dark-chrome window `#4D4D4D`, `1px` `#000` at `75%`, `15%` white top bevel, deeper contact shadow. |
| **3. Foreground Window** (mid-left, staggered `+10, +10`) | `(13.9, 23.2, 32, 22)`, `rx = 1.5` | `37.2% × 34.4%` | Crisp light window fill **`#FAFAFA`**, `1px` outer border `#000` at `15%`, full-opacity white inner top highlight, soft `10%` drop shadow. | Dark window fill **`#4D4D4D`**, `1px` outer border `#000` at `75%`, `15%` white inner bevel, dual shadow (`20%` + `50%`). |
| **4. Top-Right Panel Indicator & Popover** | Indicator bell at `(71.5, 1.5, 5, 6)`; Popover body `(54.5, 12.5, 27, 29)`, `rx = 2`, upward caret apex `(73.5, 9.5)` | `31.4% × 45.3%` | Indicator `#ABACAE`; Popover fill `#FAFAFA` at `95%`, `1px` border `#000` at `15%`, white inner bevel, `15%` shadow. | Indicator `#ABACAE`; Popover fill `#4D4D4D`, `1px` border `#000` at `75%`, `15%` white inner bevel, `30%` shadow. |
| **5. Floating Dock (Pelipper)** | `(17.0, 53.0, 52, 8)`, `rx = 1.5` (`3pt` above bottom edge) | `60.5% × 12.5%` | Frosted translucent **`#FAFAFA`** at `60%`, `1px` outer stroke `#000` at `10%`, `30%` white inner specular rim. | Frosted translucent **`#444444`** at `60%`, `1px` outer stroke `#000` at `70%`, `15%` white inner specular rim. |

- **`Sunset to Sunrise` Split Card:** Renders the exact same 5-layer scene divided along a **`120deg` diagonal plane** passing through the viewport center (`x = 50%`, bottom-left `(28%, 100%)` to top-right `(71%, 0%)`): upper-left half displays the **Default (Light)** scene & bright wallpaper; lower-right half displays the **Dark** scene & `45%` dimmed wallpaper.

#### Card Interactive States & Active Aqua Outline

| State | Outer Card Border & Ring | Card Surface | Label Typography |
| :--- | :--- | :--- | :--- |
| **Unselected (Rest)** | `1px solid var(--border-subtle)` + soft `0 1pt 2pt rgba(0,0,0,0.05)` | `--surface-card` (`border-radius: 9pt`) | `12pt` Regular (`400`), `--text-primary` |
| **Hover** | `1px solid var(--border-strong)` | `--surface-card-hover` | `12pt` Regular (`400`), `--text-primary` |
| **Active / Selected** | **`2pt solid var(--accent-ring)`** + outer soft Aqua glow **`0 0 0 3pt var(--accent-glow)`** (`22%` opacity) | `--surface-card` tinted with `4%` `--accent-500` | `12pt` SemiBold (`600`), `--text-primary` (or `--accent-text`) |
| **Keyboard Focus** | Preserves selection outline; adds `2pt solid var(--focus-ring)` with `2pt` outward offset | Same as rest/selected | Same as rest/selected |

*(On `Yellow` accent in Light mode, `--accent-ring` uses `#D49600` (`Yellow 600`) so the active card border achieves `>= 3.0:1` non-text contrast against `#FAFAFA`.)*

---

### 4.2 Circular Aqua Accent Swatches (`Choose Your Look`)

Positioned `24pt` below the Style preview cards, centered horizontally inside the `368pt` clamp.

#### Swatch Geometry & Spacing
- **Canonical Palette (8 Emerald Aqua Accents):** Ordered chromatically left-to-right:
  1. `Blue` (Default)
  2. `Purple`
  3. `Pink`
  4. `Red`
  5. `Orange`
  6. `Yellow`
  7. `Green`
  8. `Graphite`
  *(Optional 9th slot: `Automatic` — wallpaper-derived accent represented by a subtle multi-hue conic/split disc with tooltip `"Automatic based on wallpaper"`.)*
- **Disc Diameter:** **`24pt × 24pt`** circle (`border-radius: 999pt`).
- **Hit Target:** **`30pt × 30pt`** (`3pt` invisible padding around each disc, ensuring comfortable pointer/touch acquisition).
- **Spacing Between Discs:** **`12pt`** edge-to-edge (`gap: 6pt` between `30pt` hit targets). Total row width for 8 swatches: `8 × 24 + 7 × 12 = 276pt` (leaves `46pt` clean margin on each side of the `368pt` clamp; with 9 swatches: `9 × 24 + 8 × 10 = 296pt`).
- **Tactile Swatch Surface:**
  - Vertical linear gradient from `--swatch-300` (top) to `--swatch-500` (bottom).
  - `1px` inset outer border using `--swatch-700` at `45%` opacity (Light) or `rgba(255,255,255,0.18)` + `rgba(0,0,0,0.45)` outer rim (Dark), guaranteeing high-luminance swatches (`Yellow`) never wash out into Light surfaces and low-luminance swatches (`Graphite`) stay legible on Dark surfaces.
  - `1px` top inner specular arc (`rgba(255, 255, 255, 0.35)`).

#### Active Swatch Indicator & Yellow Contrast Rule
- **Selected State:**
  1. **Inner Center Dot:** A crisp **`8pt × 8pt`** solid circle centered mathematically inside the `24pt` disc (`x = 8pt, y = 8pt`).
  2. **Outer Selection Ring:** A **`2pt` solid ring** in `--swatch-ring` separated from the `24pt` disc by a **`2pt` gap** matching `--surface-window` (total outer diameter `32pt`).
- **Hover State (Unselected):** Scales subtly to `1.08×` (`120ms` ease-out) with a `1pt` translucent outer preview halo (`25%` swatch color) and plain-English tooltip (`Blue`, `Purple`, `Pink`, `Red`, `Orange`, `Yellow`, `Green`, `Graphite`).
- **Mandatory Contrast Rule for `Yellow` (Luminance-Adaptive Foreground):**
  - Standard swatches (`Blue`, `Purple`, `Pink`, `Red`, `Orange`, `Green`, `Graphite`) render a **pure white inner dot (`#FFFFFF`)** with a soft `0 1pt 2pt rgba(0, 0, 0, 0.28)` drop shadow.
  - **`Yellow` (`#F9C440`, relative luminance `L ≈ 0.59`) MUST NOT use a white inner dot** (contrast `~1.6:1`, unreadable). Instead, `Yellow` renders a **deep espresso/amber-black inner dot (`#2B1F00`)** with a subtle `0 1pt 0 rgba(255, 255, 255, 0.35)` emboss highlight, yielding **`>= 9.4:1` contrast**!
  - The same luminance-adaptive rule (`L > 0.42 → dark ink #2B1F00`) governs `.suggested` button text, checked checkbox checkmarks, and active switch glyphs globally whenever `Yellow` is active.

---

### 4.3 Grouped Link Card (`Welcome!`)

Positioned inside the interactive stage on the opening `Welcome!` page (`width: 368pt` full clamp width):

- **Card Container:** `--surface-card`, `border-radius: 8pt`, `1px solid var(--border-subtle)`, subtle `0 1pt 2pt rgba(0,0,0,0.04)` shadow, `overflow: hidden`.
- **Internal Dividers:** `1px solid var(--divider-hairline)` spanning full width (or inset `40pt` from left edge aligned to label start) between adjacent rows.
- **Row Anatomy (`4 rows`, `min-height: 42pt`, `padding: 10pt 14pt`, `gap: 12pt`):**
  1. **Leading Icon:** `16pt × 16pt` symbolic VEX icon tinted with a semantic Aqua color (`Green` for *Basics Guide*, `Blue` for *Get Help*, `Graphite` for *System Overview*, `Pink` for *Community & Feedback*).
  2. **Label:** `13pt` `Inter` Medium (`500`), `--text-primary`, left-aligned, `flex: 1`.
  3. **Trailing Affordance:** `14pt × 14pt` muted external-link or chevron symbolic glyph (`--text-tertiary`).
- **Interaction:** Whole row is clickable (`role="link"`). Hover applies `--row-hover`; press applies `--row-active`.

---

### 4.4 Settings Controls & Preference Rows (`Night Light`, `Housekeeping`, `Automatic Updates`)

#### A. Switch Row + Deep-Link (`Night Light`)
- **Primary Toggle Card:** Single-row rounded card (`width: 368pt`, `min-height: 52pt`, `padding: 12pt 16pt`, `border-radius: 8pt`, `--surface-card`, `1px solid var(--border-subtle)`).
  - **Left:** `13pt` Medium (`500`) label `"Night Light"` + optional `11.5pt` muted caption `"Sunset to sunrise"` (`--text-secondary`).
  - **Right:** Pantheon Pill `Switch`:
    - Track: **`44pt × 24pt`**, `border-radius: 12pt`.
    - Off track: `--switch-off` (`#D4D6DC` Light / `#454852` Dark) with `1px` inner border.
    - On track: `--accent-500` (with `--yellow-500` `#F9C440` + `#2B1F00` subtle indicator bar/border on `Yellow` for contrast).
    - Thumb: **`20pt × 20pt`** `#FFFFFF` circle (`2pt` inset from track edge), `1px` subtle rim + `0 1pt 3pt rgba(0,0,0,0.22)` shadow; glides smoothly across `20pt` travel over `160ms`.
    - Entire card row toggles the switch on click, with proper label-to-switch accessibility binding.
- **Secondary Action Link:** Centered `12pt` below the card: `"Adjust schedule and temperature…"` (`12.5pt` Medium, `--accent-text`, underline on hover/focus; opens `Settings.app` → Displays → Night Light).

#### B. Sectioned Checkbox Rows (`Housekeeping`)
- **Section Subheader:** Left-aligned `12pt` SemiBold (`600`) `"Automatically Delete"`, `--text-secondary`, `margin-bottom: 6pt` above the grouped card.
- **Grouped Card (`width: 368pt`, `border-radius: 8pt`, `1px solid var(--border-subtle)`, hairline row dividers):**
  - 4 full-row clickable checkbox rows (`min-height: 44pt`, `padding: 10pt 14pt`, `gap: 12pt`):
    1. **Checkbox Control:** `18pt × 18pt` rounded square (`border-radius: 4pt`).
       - Unchecked: `--surface-input`, `1px solid var(--border-control)`.
       - Checked: `--accent-500` fill, `1px solid var(--accent-700)`, centered `11pt` bold checkmark glyph (`#FFFFFF`; **`#2B1F00` on Yellow**!).
    2. **Category Icon:** `24pt × 24pt` full-color VEX icon (`Downloaded files`, `Old temporary files`, `Screenshot files`, `Trashed files`).
    3. **Label:** `13pt` Regular (`400`), `--text-primary`, `flex: 1`.
- **Dynamic Description:** Hero secondary copy binds directly to the configured retention age (e.g., *"Old files can be automatically deleted after 30 days to save space and help protect your privacy."*).

#### C. Rich Two-Line Preference Cards (`Automatic Updates`)
- Two stacked cards (`width: 368pt`, `gap: 10pt`, `border-radius: 8pt`, `padding: 12pt 14pt`, `--surface-card`, `1px solid var(--border-subtle)`):
  - **Horizontal layout (`gap: 12pt`, vertically centered):**
    1. `18pt × 18pt` Checkbox (or right-aligned `44pt × 24pt` Switch).
    2. `32pt × 32pt` full-color VEX icon (Apps / Operating System).
    3. Vertical text stack (`gap: 2pt`): `13pt` SemiBold (`600`) primary title + `11.5pt` Regular (`400`) `--text-secondary` explanation wrapping cleanly up to 2 lines.

#### D. Advisory Bullet List (`Guest Session` / `Early Access` — Conditional Pages)
- Shown only in temporary guest sessions or pre-release development builds.
- 3 stacked informational rows (`width: 348pt`, `gap: 12pt` vertical, `10pt` horizontal gap):
  - `16pt × 16pt` symbolic VEX icon tinted semantically (`Orange`, `Yellow` darkened for Light contrast, `Green`), aligned to top of first text line.
  - `13pt` Regular (`400`) wrapping text (`--text-primary`).

---

### 4.5 Completion Medallion & Orientation Card (`Ready to Go`)

The final page rewards completion with a serene, crisp visual crescendo:

#### Completion Medallion (`80pt × 80pt` Hero Graphic)
- **Ambient Halo:** Soft radial glow behind the disc (`104pt × 104pt`, `Green-300` at `16%` opacity Light / `22%` opacity Dark, fading smoothly to `0%` at radius edge).
- **Medallion Disc (`80pt × 80pt` circle, `border-radius: 999pt`):**
  - Fill: Smooth top-to-bottom vertical gradient from **`#9BDB4D`** (`Green-300`) to **`#68B723`** (`Green-500`).
  - Outer Perimeter Border: `1px` solid **`rgba(32, 107, 0, 0.50)`** (`Green-700` tone) for crisp edge definition on Light and Dark backgrounds.
  - Inner Specular Bevel: `1px` inset ring fading from `rgba(255, 255, 255, 0.50)` at top → `0.15` mid → `0.30` bottom.
  - Subtle Top Gloss: Soft diagonal upper highlight (`rgba(255, 255, 255, 0.16)`) across the upper third.
- **Checkmark Glyph:**
  - Bold geometric checkmark centered optically inside the `80pt` disc (`~38pt` bounding width, `7pt` stroke thickness with smooth rounded caps and miter-free rounded vertex).
  - Fill: **`#FFFFFF`** (`#F5FAED` crisp bright white) with a subtle `0 2pt 3pt rgba(32, 107, 0, 0.30)` drop shadow for dimensional lift.

#### Settings Discovery Card (`Ready to Go` Body)
- Grouped informational card (`width: 368pt`, `border-radius: 8pt`, `--surface-card`, `1px solid var(--border-subtle)`, `1px` internal hairlines, non-clickable `selection-mode: none`):
  - 3 orientation rows (`padding: 10pt 14pt`, `gap: 12pt`, `16pt` `--text-secondary` symbolic VEX icon + `12.5pt` wrapping `--text-primary` text):
    1. *Applications menu icon:* `"From the Applications menu or by searching for specific settings"`
    2. *Quick Settings icon:* `"From the Quick Settings menu in the top bar"`
    3. *Pointer click icon:* `"By secondary-clicking on the desktop wallpaper"`

---

## 5. Persistent Bottom Action Bar

The footer remains pinned to the bottom `60pt` of the `480pt × 504pt` window across every step, ensuring zero spatial drift while stepping forward or backward.

```text
------------------------------------------------------------------------  1px --divider-hairline
  18pt  [   Skip All   ]          ●━━  •  •  •  •          [   Next   ]  18pt
        <-- 104pt min -->     <-- True Center Slot -->     <-- 104pt min -->
```

### 5.1 Structure & Geometry

| Region | Specification |
| :--- | :--- |
| **Top Hairline Divider** | Full-bleed `1px` horizontal line (`--divider-hairline`: `rgba(0, 0, 0, 0.08)` Light / `rgba(255, 255, 255, 0.08)` Dark). |
| **Footer Surface** | `60pt` height (`padding: 13pt 18pt`). Background `--surface-footer` (`#F5F5F7` subtle step or seamless `#FAFAFA` Light; `#26282C` or seamless `#2B2D32` Dark), clipped to bottom `12pt` window corner radii. |
| **3-Slot CenterBox** | `start` (Left Button), `center` (Pagination Dots), `end` (Right Button). The CenterBox guarantees pagination dots stay anchored to `x = 240pt` (exact window center) regardless of localized button label widths. |
| **Button Size Group** | Left and Right buttons share a uniform minimum width (`min-width: 104pt`, expanding symmetrically if a localized string requires wider padding) and identical height (`34pt`, `border-radius: 6pt`, `padding: 0 16pt`). |

### 5.2 Left Action Button (`Skip All` / `Previous`)

| Page Context | Label | Action & Shortcut |
| :--- | :--- | :--- |
| **First Page (`index == 0`)** | **`Skip All`** | Marks remaining pages viewed and jumps smoothly to `Ready to Go` (or closes Onboarding on repeated click). |
| **All Subsequent Pages (`index > 0`)** | **`Previous`** | Slides backward to `index - 1`. Keyboard shortcut: `Alt + Left`. |

- **Visual Styling (Secondary Raised Button):**
  - Light mode: vertical gradient `#FFFFFF` → `#F4F4F6`, `1px solid rgba(0, 0, 0, 0.18)`, `1px` top inner white highlight, shadow `0 1pt 2pt rgba(0, 0, 0, 0.06)`, text `--text-primary` `13pt` Medium (`500`).
  - Dark mode: vertical gradient `#3A3D44` → `#33363C`, `1px solid rgba(0, 0, 0, 0.55)`, `1px` top inner `rgba(255, 255, 255, 0.08)` highlight, text `--text-primary` `13pt` Medium (`500`).
  - Hover: subtle brighten/darken lift; Active/Pressed: slight inset shadow, no outer shadow; release-inside button tracking.

### 5.3 Centered Pagination Dots (Active Accent Pill vs Inactive Dots)

| Element | Dimensions & Geometry | Light Mode Fill | Dark Mode Fill |
| :--- | :--- | :--- | :--- |
| **Inactive Dot** | **`6pt × 6pt`** circle (`border-radius: 3pt`) | `rgba(0, 0, 0, 0.18)` | `rgba(255, 255, 255, 0.22)` |
| **Active Accent Pill** | **`18pt × 6pt`** horizontal capsule (`border-radius: 3pt`) | `--accent-pill-light` (`--accent-500`; `#C98800` for `Yellow` to exceed `3.0:1` UI contrast) | `--accent-pill-dark` (`--accent-300` / `--accent-500` meeting `>= 3.0:1` on dark footer) |
| **Dot Spacing** | **`6pt`** horizontal gap between adjacent indicators | — | — |
| **Interactive Behavior** | Clicking a previously visited dot may optionally jump directly to that step (hover expands opacity to `0.38`); unvisited future dots remain non-interactive to preserve linear clarity. | — | — |
| **Animation** | Width smoothly interpolates `6pt ↔ 18pt` (`200ms cubic-bezier(0.2, 0.8, 0.2, 1)`) synchronized with the `240ms` horizontal page slide. Disabled under `prefers-reduced-motion`. | — | — |

### 5.4 Right Action Button (`Next` / `Get Started` `.suggested`)

| Page Context | Label | Action & Focus Behavior |
| :--- | :--- | :--- |
| **Pages `0 .. N-2`** | **`Next`** | Advances to `index + 1` (marks current page viewed). Receives default initial focus when a page finishes entering so keyboard users can step through cleanly without interrupting screen readers. |
| **Final Page (`index == N-1`)** | **`Get Started`** | Marks Onboarding complete and closes the window cleanly into the desktop session. |

- **Visual Styling (`.suggested` Primary Accent Button):**
  - Fill: Crisp vertical Aqua gradient from `--accent-400` (top) to `--accent-500` (bottom).
  - Border: `1px solid var(--accent-700)` (`rgba` blend in Dark mode for smooth depth).
  - Specular Rim: `inset 0 1px 0 rgba(255, 255, 255, 0.30)` (Light) / `0.22` (Dark).
  - Shadow: `0 1pt 3pt var(--accent-shadow)` (`28%` `--accent-700`).
  - Typography: `13pt` `Inter` SemiBold (`600`), color `--accent-on-fill` (**`#FFFFFF`** for 7 accents; **`#2B1F00`** for `Yellow`, guaranteed `>= 4.5:1` / `>= 7.5:1`!).
  - Hover: Lightens top stop by `+6%` luminance; slight shadow lift.
  - Active/Pressed: Shifts fill to `--accent-600` / `--accent-700` with `inset 0 1pt 2pt rgba(0,0,0,0.20)`, drops outer shadow.

---

## 6. Light & Dark Theme Token System

### 6.1 Neutral Surface, Border & Typography Tokens

| Semantic Token | Light Theme Value | Dark Theme Value | Usage & Contrast Target |
| :--- | :--- | :--- | :--- |
| `--surface-window` | `#FAFAFA` | `#2B2D32` | Main window canvas and transparent HeaderBar backdrop. |
| `--surface-card` | `#FFFFFF` | `#34373D` | Grouped link lists, preview card frames, settings rows. |
| `--surface-card-hover` | `#F5F6F8` | `#3C4047` | Hover fill on interactive cards and list rows. |
| `--surface-row-active` | `#ECEEF2` | `#444851` | Active press state on clickable list rows. |
| `--surface-footer` | `#F5F5F7` | `#26282C` | Persistent `60pt` bottom action bar surface. |
| `--surface-input` | `#FFFFFF` | `#25272C` | Unchecked checkbox interiors. |
| `--divider-hairline` | `rgba(0, 0, 0, 0.08)` | `rgba(255, 255, 255, 0.08)` | Footer top divider and internal card row separators. |
| `--border-subtle` | `rgba(0, 0, 0, 0.12)` | `rgba(255, 255, 255, 0.10)` | Card container perimeters. |
| `--border-strong` | `rgba(0, 0, 0, 0.24)` | `rgba(255, 255, 255, 0.22)` | Hovered cards and unchecked checkbox borders. |
| `--border-window` | `rgba(0, 0, 0, 0.16)` | `rgba(0, 0, 0, 0.65)` | Outer CSD window perimeter stroke (plus `1px` `rgba(255,255,255,0.10)` inner rim in Dark). |
| `--switch-off` | `#CFD2D9` | `#4A4E58` | Off-state Switch pill track (`>= 3:1` thumb/track edge). |
| `--text-primary` | `#202124` (`15.6:1` on `#FAFAFA`) | `#F4F5F7` (`13.2:1` on `#2B2D32`) | `title-1` headings, primary row labels, button labels. |
| `--text-secondary` | `#555761` (`6.9:1` on `#FAFAFA`) | `#B6BAC4` (`7.3:1` on `#2B2D32`) | Hero secondary 2-line copy, row captions, subheaders. |
| `--text-tertiary` | `#6E717C` (`4.7:1` on `#FAFAFA`) | `#9196A3` (`4.8:1` on `#2B2D32`) | Trailing symbolic chevrons, Close glyph resting state. |

### 6.2 Calibrated Aqua Accent Matrix (`100 / 300 / 500 / 700 / 900`)

All 8 canonical Emerald Aqua accents expose calibrated shade stops plus explicit Light/Dark foreground and UI-contrast overrides:

| Aqua Accent | `100` (Tint) | `300` (Light Stop) | `500` (Primary Fill) | `700` (Border / Deep) | `900` (Ink) | `.suggested` Text & Contrast | Swatch Active Dot | Light Link Text (`>= 4.5:1` on `#FAFAFA`) | Dark Link Text (`>= 4.5:1` on `#2B2D32`) | Light Pill / Ring (`>= 3:1`) |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Blue** | `#8CD5FF` | `#64BAFF` | `#3689E6` | `#0D52BF` | `#002E99` | `#FFFFFF` (`3.6:1` bold / `>= 4.5:1` with `#2678D4` lower stop) | `#FFFFFF` | `#0D52BF` (`7.1:1`) | `#64BAFF` (`6.8:1`) | `#3689E6` (`3.6:1`) |
| **Purple** | `#E4C6FA` | `#CD9EF7` | `#A56DE2` | `#7239B3` | `#452981` | `#FFFFFF` (`4.6:1` using `#8E52D1` lower stop) | `#FFFFFF` | `#7239B3` (`6.7:1`) | `#CD9EF7` (`6.4:1`) | `#8E52D1` (`4.7:1`) |
| **Pink** | `#FF92C2` | `#F4679D` | `#DE3E80` | `#BC245D` | `#910E38` | `#FFFFFF` (`4.5:1`) | `#FFFFFF` | `#BC245D` (`5.9:1`) | `#FF8CB8` (`6.6:1`) | `#DE3E80` (`4.4:1`) |
| **Red** | `#FF8C82` | `#ED5353` | `#C6262E` | `#A10705` | `#7A0000` | `#FFFFFF` (`5.4:1`) | `#FFFFFF` | `#A10705` (`7.5:1`) | `#FF7A70` (`5.6:1`) | `#C6262E` (`5.3:1`) |
| **Orange** | `#FFC27D` | `#FFA154` | `#F37329` | `#CC3B02` | `#A62100` | `#FFFFFF` (`4.6:1` using `#D95814` lower stop) | `#FFFFFF` | `#B83600` (`6.1:1`) | `#FFA154` (`6.9:1`) | `#D95814` (`3.8:1`) |
| **Yellow** | `#FFF394` | `#FFE16B` | `#F9C440` | `#D48E15` | `#2B1F00` | **`#2B1F00` (`9.4:1`)** | **`#2B1F00` (`9.4:1`)** | **`#8A5A00` (`5.8:1`)** | `#FFE16B` (`10.8:1`) | **`#C98800` (`3.1:1`)** |
| **Green** | `#D1FF82` | `#9BDB4D` | `#68B723` | `#3A9104` | `#206B00` | `#FFFFFF` (`4.6:1` using `#4B9614` lower stop) | `#FFFFFF` | `#2E7D00` (`5.2:1`) | `#9BDB4D` (`8.2:1`) | `#4B9614` (`3.6:1`) |
| **Graphite** | `#D4D4D4` | `#ABACAE` | `#667885` | `#485A6C` | `#273445` | `#FFFFFF` (`4.6:1`) | `#FFFFFF` | `#485A6C` (`6.9:1`) | `#B4C2CC` (`7.7:1`) | `#667885` (`4.4:1`) |

> **Engineering Invariant (Button Gradient Contrast Calibration):**  
> For `.suggested` buttons on accents whose raw `500` stop sits near `3.5:1`–`4.0:1` with white text (`Blue`, `Orange`, `Green`, `Purple`), the `.suggested` button surface uses a slightly deepened vertical ramp (`500` → `600`, or `450` → `650`) so `13pt` SemiBold `#FFFFFF` button copy strictly achieves **`>= 4.5:1` WCAG AA** across the entire label bounding box. For **`Yellow`**, the `.suggested` button always switches foreground ink to **`#2B1F00`** (achieving `>= 9.0:1`) and deepens its border to `#B87800` so the button stays crisp against `#FAFAFA` and `#2B2D32` alike.

---

## 7. Accessibility, Input & Motion Contract

### 7.1 Contrast & Visual Legibility Floors
- **Body & Secondary Copy:** Minimum **`4.5:1`** contrast ratio (WCAG AA) in both Light and Dark themes.
- **Headings (`title-1` 24pt Bold):** Minimum **`7.0:1`** (exceeding WCAG AAA).
- **Non-Text UI Affordances (Active Card Outline, Pagination Pill, Switch Tracks, Checked Checkboxes, Focus Rings):** Minimum **`3.0:1`** contrast against adjacent surfaces.
- **High-Contrast Preference:** When system high-contrast is enabled, all `--border-subtle` and `--divider-hairline` tokens step up to `>= 3.0:1` opacity, and unselected desktop preview cards receive a crisp `1.5pt` outline.

### 7.2 Keyboard Navigation & Focus Management
- **Initial Page Focus:** On each page transition, focus is placed cleanly on the primary `Next` / `Get Started` button (so pressing `Enter` steps smoothly through defaults) *before* page activation completes, avoiding screen-reader interruption.
- **Tab Order:** Strictly top-to-bottom, left-to-right:
  1. Interactive controls inside the page stage (e.g., Link list → or Style Radio Group → Accent Swatch Radio Group → or Switch + Link).
  2. Footer `Skip All` / `Previous` button.
  3. Footer `Next` / `Get Started` button.
  4. HeaderBar `Close` button (last in cycle or reachable via `Shift+Tab` from content, preventing accidental dismissal on first Tab press).
- **Radio Groups (Style Cards & Accent Swatches):** Exposed with `role="radiogroup"` and `role="radio"`. `Tab` enters the currently selected item as a single tab stop; `ArrowLeft` / `ArrowRight` move and select immediately; `Home` / `End` jump to first/last option.
- **Focus Indicator:** Visible `2pt solid var(--focus-ring)` (`--accent-500` in Light, `--accent-300` in Dark; `#8A5A00` Light / `#FFE16B` Dark on `Yellow`) with a `2pt` outward offset so it never collides with the active card border or swatch ring. Shown on keyboard traversal (`:focus-visible`).

### 7.3 Motion & Reduced-Motion Fallbacks
- **Page Transition:** Horizontal directional slide (`240ms cubic-bezier(0.2, 0.8, 0.2, 1)`):
  - `Next`: outgoing page translates `0 → -24pt` + opacity `1 → 0`; incoming page translates `+24pt → 0` + opacity `0 → 1`.
  - `Previous`: mirrored direction (`+24pt` out, `-24pt` in).
  - Persistent HeaderBar and Footer stay completely stationary during transitions.
- **Theme Live-Switch Crossfade:** Switching `Default ↔ Dark` or clicking an Aqua swatch cross-fades surface and accent tokens over `140ms ease-out` (instant when reduced motion is active).
- **`prefers-reduced-motion`:** Disables horizontal slide displacement and swatch hover scaling; uses a clean `90ms` opacity cross-fade (or immediate swap).

---

## 8. Flow Logic, Persistence & Emerald Integration

### 8.1 Canonical Step Sequence
Pages are assembled dynamically at startup from unseen step IDs recorded in `/settings/desktop.toml` (`[onboarding] viewed = [...]`):

1. **`welcome`** — `Welcome!` (or `What's New` with update badge if `finish` was previously viewed and new steps were added).
2. **`guest`** *(conditional)* — Shown only in temporary guest sessions.
3. **`early-access`** *(conditional)* — Shown only on pre-release development builds.
4. **`style`** — `Choose Your Look` (Desktop style preview cards + 8 Aqua accent swatches).
5. **`night-light`** — `Night Light` (Enable toggle + deep-link to Settings → Displays).
6. **`housekeeping`** *(skipped in guest sessions)* — `Housekeeping` (4 automatic cleanup folder checkboxes).
7. **`updates`** *(skipped in guest sessions)* — `Automatic Updates` (Apps + OS update toggles).
8. **`finish`** — `Ready to Go` (Completion medallion + 3 Settings discovery tips).

If no unseen feature steps remain (only `welcome` + `finish` would exist), Onboarding exits silently before mapping a window so returning users are never nagged.

### 8.2 Persistence & Least-Privilege Scope
- **Live Persistence:** Every control writes immediately to Emerald's `/settings/desktop.toml` (via granted `system_settings` capability declared in `app.toml`).
- **Viewed Tracking:** A step ID is appended to `[onboarding].viewed` as soon as the page is shown (or for all remaining steps when `Skip All` is activated).
- **Zero Duplication:** All icons load from the shared read-only `icons.vpk` (`H_APP_ICONS`), typography (`Inter`) loads from shared `fonts.glyf` (`H_APP_FONTS`), and Onboarding runs as an isolated Milotic Kahlua `.app` bundle (`/apps/Welcome.app`) sharing only the immutable `milotic.exe` runtime image.
