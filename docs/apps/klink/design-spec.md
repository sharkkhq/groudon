# Klink (`Settings.app`) — Visual & UX Design Specification

**Target Artifact:** `user/apps/klink/` → `/apps/Settings.app` (`runtime = "kahlua"`, Milotic UIML + scoped CSS)  
**Design Baseline:** Clean-room specification modeled on elementary OS 8 System Settings (`Switchboard`) and its 9 core settings plugs, adapted natively for Ruby OS, Emerald, Porygon, Wingull, Pelipper, VEX v1, and Milotic.  
**Normative Companion Specs:** `docs/spec/13-vex-vector-format.md`, `docs/spec/14-emerald-architecture.md`, `docs/spec/15-milotic-uiml-and-css.md`, `docs/plans/05-klink-settings.md`.

---

## 1. Window Geometry & HeaderBar States

### 1.1 Window Dimensions & Chrome Invariants

Klink is a pure Client-Side Decorated (CSD) single-window application managed by Porygon. All measurements are expressed in logical points (`pt`), scaled uniformly by Porygon's Q16.16 Retina factor.

| Property | Value | Notes |
| :--- | :--- | :--- |
| **Default size** | `830 × 520 pt` | Matches elementary OS 8 default geometry; persists across sessions in `/settings/desktop.toml` (`window_width`, `window_height`, `window_maximized`). |
| **Minimum size** | `640 × 500 pt` | Prevents horizontal scrollbars and guarantees 2-column fallback on the Home Hub and clean split-pane layout inside plugs. |
| **HeaderBar height** | `38 pt` (standard CSD bar) | Subtle top-to-bottom vertical gradient (`@header-bg-top` → `@header-bg-bottom`) with `1 pt` `@border-subtle` bottom hairline and `1 pt` `@inner-highlight` top bevel. Flat-chrome plugs use a flush header surface (`@window-bg` / `@sidebar-bg`) with no hard separator until scrolled. |
| **Window controls** | Close (`×`) on **far left**; Maximize (`□`) on **far right** | Strict 1:1 elementary/Pantheon CSD placement (`8 pt` outer margin, `6 pt` inter-control spacing). |
| **Corner radius** | `8 pt` outer window clip | Rendered by Porygon with `1 pt` translucent crisp border and soft ambient drop shadow. |
| **Content clamps** | Home Hub: `800 pt` max width; Plug `SettingsPage`: `600 pt` max width | Centered horizontally inside the viewport so forms never stretch into unreadable ultra-wide lines when maximized. |

### 1.2 Navigation Architecture & HeaderBar States

Klink operates as a two-level navigation stack (`Home Hub` → `Active Plug`) with smooth horizontal slide / crossfade transitions (disabled when deep-linked directly to a plug via `settings://<path>`).

#### State A — Home Hub HeaderBar
```text
┌──────────────────────────────────────────────────────────────────────────────┐
│ [×]                       System Settings          [ 🔍 Search Settings ] [□]│
└──────────────────────────────────────────────────────────────────────────────┘
```
- **Start (Left):** Close button (`×`).
- **Center:** Centered bold window title `"System Settings"` (`13 pt` SemiBold, `@text-primary`; transitions to `@text-backdrop` when unfocused).
- **End (Right):** `<search-field>` (`placeholder="Search Settings"`, width `196 pt`, `min-width: 150 pt`, height `26 pt`, pill/rounded `6 pt` radius, leading `edit-find-symbolic` icon, trailing clear button when non-empty) followed by Maximize button (`□`).
- **Keyboard ergonomics:**
  - Typing any printable character anywhere on the Home Hub automatically focuses `<search-field>` and appends the keystroke.
  - `Down Arrow` moves focus from `<search-field>` into the search results list.
  - `Enter` immediately activates the top matching search result.
  - `Escape` clears the search query and returns to the categorized Home Grid.
  - `Ctrl+Q` closes Settings cleanly.

#### State B — Plug HeaderBar (Top-Tabbed or Single-Page Plugs)
Used by **Displays**, **Keyboard**, **Date & Time**, and **System**.
```text
┌──────────────────────────────────────────────────────────────────────────────┐
│ [×] ‹ All Settings │      [ Displays | Night Light | Filters ]            [□]│
└──────────────────────────────────────────────────────────────────────────────┘
```
- **Start (Left):** Close button (`×`) + Pantheon pointed `<back-button label="All Settings"/>` (left-pointing chevron contour, `6 pt` gap from Close button). Clicking or pressing `Alt+Left` pops back to the Home Hub.
- **Center:**
  - For single-view plugs (**Date & Time**): centered bold plug title (`"Date & Time"`).
  - For top-tabbed plugs (**Displays**, **Keyboard**, **System**): centered `<mode-buttons>` segmented control whose buttons share a uniform horizontal width (`SizeGroup` equivalent, `1 pt @border-subtle`, `6 pt` outer radius, active segment highlighted with `@accent-bg` / elevated surface).
- **End (Right):** Maximize button (`□`).

#### State C — Split-Pane HeaderBar (Sidebar-Driven Plugs)
Used by **Desktop** (optional sidebar or top-tabbed mode), **Mouse & Touchpad**, **Notifications**, **Network**, and **Applications**.
```text
┌─────────────────────────┬────────────────────────────────────────────────────┐
│ [×] ‹ All Settings  [🔍]│                                                 [□]│
│ ─────────────────────── │  [48pt]  Section Title                  (Switch)   │
│  Sidebar List (200pt)   │          Concise explanatory subtitle              │
```
- **Left Pane Header (`>= 200 pt`, `@sidebar-bg`):** Contains Close (`×`), pointed `<back-button label="All Settings"/>`, and an optional right-aligned symbolic search toggle button (`edit-find-symbolic`, used in **Notifications** and **Applications**) that slides down an inline `Search Apps` `<search-field>` (`6 pt` all-around margin).
- **Right Pane Header (`@window-bg`):** Seamless flat top bar containing the centered `600 pt`-clamped `SettingsPage` header (48 pt icon + H2 title + secondary description + optional activation `<switch>`) and the far-right Maximize button (`□`).
- **Split Divider:** `1 pt` crisp `@border-subtle` vertical separator; sidebar width is user-resizable (`min 200 pt`, `max 300 pt`, default `220 pt`) and persisted.

---

## 2. Home Hub Visual Design

The Home Hub presents every installed plug in a calm, scannable, low-chrome icon grid—zero card boxes around individual tiles and zero visual clutter.

### 2.1 Category Structure & Section Headers

Plugs are grouped into **4 canonical categories** stacked vertically inside an `800 pt`-clamped scroll container (`12 pt` outer padding, `24 pt` vertical gap between category sections):

| Order | Category Header | Canonical Klink Plugs | Upstream Switchboard Equivalent |
| :--- | :--- | :--- | :--- |
| 1 | **Personal** | Desktop, Notifications, Applications | `Personal` |
| 2 | **Hardware** | Displays, Keyboard, Mouse & Touchpad | `Hardware` |
| 3 | **Network** | Network | `Network & Wireless` |
| 4 | **System** | Date & Time, System | `Administration` |

- **Category Header Style:** `12 pt` Bold (`H4` / section heading rhythm), `@text-secondary`, left-aligned (`margin: 4pt 0 0 2pt`), `6 pt` vertical gap between the heading and its tile grid.
- **Empty Category Rule:** If a category contains zero visible plugs, both its header and grid collapse completely (`display: none`).

### 2.2 Frameless Icon + Title Tiles

Each plug tile is an interactive horizontal row (`FlowBoxChild` / Grid cell) with **no resting border, no background fill, and no drop shadow**:

| Metric / Property | Value |
| :--- | :--- |
| **Layout** | Horizontal flex row (`align: center`, `justify: start`, `gap: 10 pt` — upstream `HALF` = `6 pt` to `10 pt` visual balance) |
| **Icon** | `48 × 48 pt` full-color VEX v1 vector icon loaded from shared RO `icons.vpk` |
| **Title Label** | `13 pt` Regular, `@text-primary`, left-aligned (`xalign: 0`), `wrap: word-char` (max 2 lines), optional subtle 1-line subtitle (`11 pt`, `@text-secondary`) only if enabled in narrow/list layouts; standard elementary Home Hub shows crisp icon + plug name with full description in hover tooltip |
| **Tile Geometry** | `padding: 8–10 pt`, `min-height: 64–68 pt`, `border-radius: 8 pt`, uniform column width across all categories via shared horizontal `SizeGroup` |
| **Grid Columns** | `3` columns at default `780–830 pt` width; `2` columns below `680 pt`; up to `5` columns when maximized (`column-spacing: 12 pt`, `row-spacing: 12 pt`) |
| **Activation** | Single-click activates immediately (release-inside tracking); alphabetical ordering within each category (or canonical HIG priority order) |

#### Canonical Plug Icon Registry (VEX v1 / `icons.vpk`)
| Plug | Category | Canonical Icon Name | Tooltip / Subtitle |
| :--- | :--- | :--- | :--- |
| **Desktop** | Personal | `preferences-desktop` | Configure wallpaper, appearance, dock, and hot corners |
| **Notifications** | Personal | `preferences-system-notifications` | Configure notification bubbles, sounds, and Do Not Disturb |
| **Applications** | Personal | `preferences-desktop-default-applications` | Manage default apps, startup apps, and app capabilities |
| **Displays** | Hardware | `preferences-desktop-display` | Configure resolution, Retina scale, and Night Light |
| **Keyboard** | Hardware | `preferences-desktop-keyboard` | Configure key repeat, layouts, and shortcuts |
| **Mouse & Touchpad** | Hardware | `input-mouse` (`preferences-desktop-peripherals`) | Configure pointer speed, clicking, and scrolling |
| **Network** | Network | `preferences-system-network` | Manage network interfaces, IP settings, and traffic |
| **Date & Time** | System | `preferences-system-time` | Configure clock format, panel date, and time zone |
| **System** | System | `computer` (`application-x-firmware`) | View operating system, hardware specs, and power actions |

#### Tile Interactive States
| State | Background | Border | Notes |
| :--- | :--- | :--- | :--- |
| **Resting** | `transparent` | `none` | Pure frameless icon + title on `@window-bg`. |
| **Hover** | `@hover-tint` | `none` | Instant subtle tint (`rgba(0,0,0,0.06)` Light / `rgba(255,255,255,0.08)` Dark). |
| **Active / Pressed** | `@active-tint` | `none` | Deeper press confirmation (`rgba(0,0,0,0.12)` Light / `rgba(255,255,255,0.14)` Dark). |
| **Keyboard Focus** | `@hover-tint` | `1 pt @accent-border` | Crisp focus ring without shifting layout (`box-sizing: border-box`). |

### 2.3 Live Search Filter View

As soon as `<search-field>` contains 1 or more characters, the `800 pt`-clamped content area crossfades from the categorized grid to the **Search Results Rich List**:

- **Index Scope:** Matches both top-level plug names (`Desktop`) and deep setting paths (`Desktop → Appearance → Accent Color`, `Displays → Night Light → Color temperature`, `System → Hardware → Memory`).
- **Row Anatomy (`rich-list`, `border-radius: 3 pt`, `padding: 8 pt 12 pt`):**
  - **Col 0 (row-span 2):** `32 pt` plug VEX icon (`12 pt` gap to text).
  - **Col 1, Row 0:** Leaf setting title (`13 pt`, `@text-primary`) with the matched query substring styled **Bold**.
  - **Col 1, Row 1:** Full breadcrumb path (`11 pt`, `@text-secondary`, middle-ellipsized, e.g. `Desktop → Multitasking → Hot Corners`) with matched substring styled **Bold**.
- **Ranking:** Case-insensitive substring match; prefix matches sort before mid-string matches, then lexicographically.
- **Activation:** Clicking a row (or pressing `Enter`) clears the search bar, navigates to the target plug, and switches directly to the target sub-tab/section.
- **Empty Search State:** Centered placeholder with `48 pt` `edit-find-symbolic` icon, `18 pt` Light/Regular title `"No Results for “<query>”"`, and `12 pt` `@text-secondary` description `"Try changing search terms."`.

---

## 3. Shared Switchboard Plug Layout Grammar

Every plug in Klink composes from a small, strictly consistent set of elementary OS 8 structural patterns.

### 3.1 Spacing & Typography Rhythm (`6 pt / 12 pt / 24 pt`)

| Token / Unit | Size | Canonical Usage |
| :--- | :--- | :--- |
| **Micro** (`0.25 rem`) | `3 pt` | Label-to-subtitle gap, compact list row internal gap, progress bar top offset. |
| **Half** (`0.5 rem`) | `6 pt` | Related control gap (radio items, checkbox stacks, inline icon+label, action-bar button spacing). |
| **Standard** (`1 rem`) | `12 pt` | `SettingsPage` outer padding, 2-column form column gap, horizontal switch row gap, card internal padding. |
| **Section Break** (`1.5 rem`) | `18 pt` | Gap before major sub-headings inside a single form (`Accent Color`, `Dim Wallpaper`, accessibility card). |
| **Double** (`2 rem`) | `24 pt` | Gap between distinct settings groups, icon-size radio group spacing, primary category separation. |

| Text Role | Font & Size | Weight | Color |
| :--- | :--- | :--- | :--- |
| **Page Title (`H2`)** | Inter `18–20 pt` | Regular / Medium | `@text-primary` |
| **Sidebar / Card Title (`H3`)** | Inter `13 pt` | SemiBold / Medium | `@text-primary` |
| **Section Heading (`HeaderLabel` / `H4`)** | Inter `12–13 pt` | Bold | `@text-primary` (or `@text-secondary` on Home Hub) |
| **Body & Form Labels** | Inter `12–13 pt` | Regular | `@text-primary` |
| **Secondary / Hint (`dim-label`, `small`)** | Inter `11 pt` | Regular | `@text-secondary` |
| **Monospace Telemetry** | Roboto Mono `11–12 pt` | Regular | `@text-primary` / `@text-secondary` |

### 3.2 `SettingsPage` Structural Anatomy

Every detail view inside a plug inherits this exact vertical stack:
1. **Header Area (`600 pt` clamped, `padding: 12 pt`):**
   - Left: `48 × 48 pt` plug/section icon (or `48 pt` circular avatar/crest).
   - Middle (`grow: 1`): `H2` title + optional wrapped `secondary-text` description (`11 pt`, `@text-secondary`).
   - Right (optional, when `activatable = true`): vertically aligned activation `<switch>` (`32 × 18 pt` pill track) that gates the page's controls.
2. **Scrollable Content Area (`600 pt` clamped, `padding: 12 pt`):**
   - When scrolled past `y = 0`, displays a subtle `1 pt @border-subtle` + `3 pt` soft gradient undershoot shadow beneath the header area.
3. **Optional Bottom `ActionBar` (`padding: 12 pt`, `gap: 6 pt`):**
   - Transparent background (or raised hairline bar in framed lists).
   - Start-aligned and end-aligned button groups with uniform button width per group. Primary commit action uses `.suggested-action` (`@accent-500` fill, white text).

### 3.3 2-Column Form Rhythm & Switch Rows

Two complementary form alignments are used depending on control complexity:
- **Classic 2-Column Grid (aligned key-value controls):**
  - **Column 0:** Right-aligned (`halign: end`) field labels ending in a colon (`Delay:`, `Interval:`, `Three fingers:`, `Time format:`), uniform column width via shared `SizeGroup`.
  - **Column 1 (`grow: 1`):** Expanding interactive control (`<slider>`, `<combo-box>`, `<mode-buttons>`, `<text-field>`), separated by `12 pt` column spacing and `6–12 pt` row spacing.
- **Full-Width Header + Trailing Switch Row:**
  - **Left (`grow: 1`):** Bold `HeaderLabel` + optional muted 1–2 line `secondary-text` explanation.
  - **Right (`valign: center`):** Trailing `<switch>` (`12 pt` gap).
  - Used for self-contained boolean preferences (`Panel Translucency`, `Natural Scrolling`, `Night Light`, `Sticky Keys`, `Do Not Disturb`).

### 3.4 `StackSwitcher` / `<mode-buttons>` & Visual Choice Cards

- **Top-Level `<mode-buttons>`:** Linked horizontal pill strip (`border-radius: 6 pt`, `1 pt @border-subtle`, `@button-bg-top → @button-bg-bottom`), all tabs forced to equal width, active tab highlighted with recessed/accented styling.
- **Visual Radio Cards (`.image-button` check-buttons):** Bordered `card` tiles (`@view-bg`, `1 pt @border-subtle`, `8 pt` radius, `12 pt` spacing) containing a crisp preview graphic or `32 pt` symbolic icon above a centered caption. Selected state displays a `2–3 pt` `@accent` outer ring (or `4 pt @accent` ring on wallpaper thumbnails).

### 3.5 Rounded Card Lists (`.card` / `.boxed-list`)

Grouped multi-row settings (e.g., Accessibility toggles in Desktop, Permissions rows in Applications, Software/Link rows in System, Shortcut tables in Keyboard) are enclosed in a rounded card container:
- **Surface:** `@view-bg` (`#FFFFFF` Light / `#272727` Dark).
- **Outline:** `1 pt @border-subtle`, `border-radius: 8 pt`, `shadow: 0 1 pt 2 pt @shadow-subtle`.
- **Rows:** `padding: 10–12 pt`, separated by `1 pt @border-subtle` horizontal hairlines (`show_separators = true`), never double-bordered at top/bottom edges.

### 3.6 Status Pills, Emblems & InfoBars

- **Sidebar Status Emblems:** `12–16 pt` semantic badge overlaid at the bottom-right corner of a `32 pt` sidebar icon (`SettingsSidebarRow`), paired with a concise `secondary-text` status line underneath the row title:
  - `SUCCESS` (`emblem-enabled`, Green `#68B723`) — e.g., `Connected`, `Enabled`
  - `OFFLINE` (`emblem-disabled`, Graphite `#7E8087`) — e.g., `Disconnected`, `Disabled`
  - `WARNING` (`emblem-warning`, Orange/Yellow `#F9C440`) — e.g., `Limited Connectivity`, `Cable Unplugged`
  - `ERROR` (`emblem-error`, Red `#C6262E`) — e.g., `Failed`, `Unavailable`
- **Inline Status Pills:** Compact `border-radius: 12 pt` badges (`padding: 2 pt 8 pt`, `11 pt` SemiBold) tinted with `15%–22%` semantic background + high-contrast foreground text (e.g., `Connected`, `Offline`, `Native EXE`, `Isolated Kahlua`, `Sandboxed`).
- **Contextual `InfoBar` Banner:** Full-width rounded frame (`border-radius: 6 pt`, `padding: 12 pt`, `margin-bottom: 18–24 pt`) revealed via smooth slide animation when a global override is active (e.g., purple `#8B53C8` Do Not Disturb banner in Notifications).

### 3.7 Empty / Placeholder States

When a list has zero items (no Wi-Fi APs, no Startup apps, no cable plugged in, no search hits):
- Vertically & horizontally centered stack (`max-width: 420 pt`, `gap: 8 pt`):
  - Optional `48 pt` muted/symbolic VEX icon.
  - `18 pt` Regular title (`@text-primary`, centered).
  - `12 pt` Regular wrapped explanation (`@text-secondary`, centered, max 3 lines).
  - Optional secondary/suggested action button below (`12 pt` top margin).

---

## 4. Per-Plug Visual Layouts (All 9 Plugs)

All persistent settings are stored in human-readable TOML under `/settings/*.toml` (`/settings/desktop.toml`, `/settings/input.toml`, `/settings/network.toml`, etc.) and propagate live to Porygon, Wingull, Pelipper, and open Milotic windows.

---

### 4.1 Desktop (`preferences-desktop` — Personal)

**Navigation Pattern:** Split-pane sidebar (upstream) or centered 4-tab `<mode-buttons>` (**Appearance** | **Wallpaper** | **Dock & Panel** | **Multitasking**) — Klink supports either cleanly, with the 5th upstream sub-view (**Text**) integrated into Appearance or as a dedicated sidebar item.

#### Sub-View 1: Appearance (`preferences-desktop-theme`)
- **Header:** `"Appearance"` + subtitle `"Apps may follow these preferences, but can choose their own accents or style."`
- **Style Preview Cards (2-column horizontal row, `12 pt` gap):**
  - Two interactive visual `DesktopPreview` cards (`min-height: 96 pt`, `border-radius: 8 pt`) labeled **Default (Light)** and **Dark**.
  - Each miniature preview renders the active wallpaper backdrop, two overlapping mini app windows (`40 × 32 pt`, light front `#FAFAFA` + dark back `#444444` in Default; both `#444444` in Dark), a frosted mini Pelipper dock (`5 em × 0.6 em`) along the bottom, and a miniature notification center glyph at top-right.
  - Active card gets an `@accent` selection ring.
- **Dim Wallpaper Toggle:** Full-width switch row (`margin-top: 18 pt`): `"Dim Wallpaper With Dark Style"` (applies `30%` black scrim over the Dark preview live).
- **Dark Style Schedule (`margin-top: 12 pt`):** `HeaderLabel("Schedule")` + vertical radio group (`3 pt` gap):
  - `Disabled`
  - `Sunset to Sunrise`
  - `Manual` — inline `From: [TimePicker]` `To: [TimePicker]` (`6 pt` gap; insensitive unless Manual is selected).
- **Accent Color (`margin-top: 18 pt`):**
  - `HeaderLabel("Accent Color")` + horizontal wrap row (`6 pt` gap) of circular `24 × 24 pt` swatch radio buttons (`border-radius: 50%`, `1 pt` inner border, crisp checkmark/ring when selected) for all **8 Aqua-named accents** (`Blue`, `Purple`, `Pink`, `Red`, `Orange`, `Yellow`, `Green`, `Graphite`) plus an optional `"Follow wallpaper"` automatic swatch/toggle.
  - Clicking any circle live-updates `@accent-*` tokens across the entire Emerald desktop immediately.
- **Text & Motion Card (`margin-top: 18 pt`, `.card` rounded list with hairlines):**
  - **Text Size:** Segmented `<mode-buttons>` (`Default` | `Large`) or `0.75×..1.50×` scale slider with tick marks at `1.0` and `1.25`.
  - **Reduce Motion:** Switch row (`"Disable animations in the window manager and some other interface elements."`).
  - **Always Show Scrollbars:** Switch row (`"Scrollbars will take up space, even when not in use."`).

#### Sub-View 2: Wallpaper (`preferences-desktop-wallpaper`)
- **Framed Gallery Container (`.card` / `Gtk.Frame`):**
  - **Scrollable Thumbnail Grid:** Up to `3–5` columns, `8 pt` cell margin, `border-radius: 9 pt`, `min-height: 112–128 pt` 16:10 thumbnail cards for bundled wallpapers (`Default Day`, `Default Night`, solid color tile, plus any `.png` in `/wallpapers/`).
  - **Selected State:** `4 pt @accent` outer ring + top-right `20 × 20 pt` circular accent checkmark badge.
  - **Drag-and-Drop:** Dropping an image file onto the gallery imports it directly into `/wallpapers/`.
  - **Bottom Attached ActionBar (`padding: 6 pt`, `gap: 12 pt`, flat hairline top border):**
    - Left: `"Import Wallpaper…"` button (opens File Chooser).
    - Right: Fill-mode selector (`Zoom` | `Centered` | `Spanned`) + Solid background color button (visible when solid color tile is active).

#### Sub-View 3: Dock & Panel (`preferences-desktop`)
- **Dock Icon Size:** `HeaderLabel("Dock Icon Size")` + either 3 visual icon-scale radio buttons (`Small 32 pt`, `Default 48 pt`, `Large 64 pt`, `24 pt` horizontal gap) OR continuous Pelipper icon size slider (`36..56 pt` with `Small / Default / Large` tick marks).
- **Hide Dock (`6 pt` vertical radio stack):**
  - `HeaderLabel("Hide Dock")`
  - Radio options: `Never` (Always Show) · `When the focused window is maximized` · `When any window overlaps the dock` (Intellihide) · `When not being used` (Auto-hide).
- **Workspace Switcher & Panel Switches (`12 pt` vertical gap):**
  - `"Show Workspace Switcher in Dock"` + trailing `<switch>`.
  - `"Panel Translucency"` (`"Automatically transparent or opaque based on the wallpaper"`) + trailing `<switch>` (synced live with Wingull).
  - `"Scroll on Panel to Switch Workspaces"` + trailing `<switch>`.

#### Sub-View 4: Multitasking (`preferences-desktop-workspaces`)
- **Hot Corners Diagram & Controls:**
  - `HeaderLabel("When the pointer enters a display corner")` (`margin-bottom: 6 pt`).
  - Interactive 4-corner display diagram (2×2 framed screen preview or 4 aligned `HotcornerControl` rows, `column-spacing: 12 pt`, `row-spacing: 6 pt`):
    - Each corner badge (`.card.hotcorner.{topleft|topright|bottomleft|bottomright}`, `min-height: 42 pt`, `padding: 12 pt`) renders a `48 × 48 pt` soft radial `@accent` glow anchored in its exact corner (`-24 pt` offset) over a `10% @accent` tinted surface.
    - Paired `<combo-box>` per corner (`Top Left`, `Top Right`, `Bottom Left`, `Bottom Right`) with choices: `Do Nothing`, `Multitasking View`, `Applications Menu`, `Maximize Window`, `Show All Windows`, `Custom Command`.
- **Fullscreen Hot Corners Switch (`margin-top: 12 pt`):** `"Activate Hot Corners in fullscreen"` (`"May interfere with fullscreen video games, for example"`).
- **Dynamic Workspaces:** `HeaderLabel("Move windows to a new workspace")` + horizontal checkboxes (`12 pt` gap): `When entering fullscreen`, `When maximizing`.

---

### 4.2 Displays (`preferences-desktop-display` — Hardware)

**Navigation Pattern:** Centered `<mode-buttons>` in flat HeaderBar: **Displays** | **Night Light** | **Filters** (Filters optional when compositor color-matrix filters are enabled).

#### Sub-View 1: Displays
- **Proportional Monitor Canvas (`DisplaysOverlay`, expands vertically, separated by `1 pt` top hairline):**
  - Renders each connected output (`VirtIO-GPU`, `UEFI GOP`, HDMI/DP) as a draggable, proportionally scaled rounded monitor frame (`border-radius: 4 pt`, `padding: 6 pt`).
  - Color-coded monitor identity fills (Display 0 = Blue `100` @ 75% fill + `500` border + `900` text; Display 1 = Red; Display 2 = Orange; Display 3 = Yellow; Display 4 = Green; Display 5 = Purple).
  - Inside each monitor frame:
    - Top-left: Primary Display star toggle (`starred-symbolic` / `non-starred-symbolic`, circular flat icon button).
    - Center: Bold display name + live physical resolution (`VirtIO-GPU — 1920×1080`) + rotation indicator.
    - Top-right: Settings gear popover button (`open-menu-symbolic`) for per-display Resolution, Refresh Rate, Rotation (`Normal`, `90°`, `180°`, `270°`), and `"Use This Display"` toggle.
- **Bottom ActionBar (`padding: 6 pt`, `gap: 6 pt`):**
  - **Left:**
    - `Scaling factor:` selector (`100% (1×)`, `125%`, `150%`, `200% (2×)` — live Q16.16 Retina scale in Porygon).
    - `Mirror Display:` `<switch>` (insensitive when only 1 display is connected).
    - `Rotation Lock:` `<switch>` (shown only if accelerometer hardware is present).
  - **Right:** Uniform-width `"Detect Displays"` button + `.suggested-action` `"Apply"` button (sensitive only when pending geometry changes exist; triggers a 15-second keep/revert confirmation dialog for resolution changes).

#### Sub-View 2: Night Light
- **600 pt Clamped Vertical Stack (`24 pt` section spacing, `12 pt` outer margins):**
  - **Enable & Warmth Grid (`column-spacing: 12 pt`):**
    - Row 0: `HeaderLabel("Night Light")` (`"Making the colors of your display warmer may help prevent eye strain and sleeplessness"`) + trailing `<switch>`.
    - Row 1 (full-width, `margin-top: 12 pt`): Inverted temperature slider (`1500 K` to `6000 K`, default mark at `4500 K`) with warm-amber gradient track (`.warmth`), bottom tick labels `"More Warm"` (left) and `"Less Warm"` (right).
  - **Schedule Group (`6 pt` spacing; insensitive when Night Light is off):**
    - `HeaderLabel("Schedule")`
    - Radio 1: `"Sunset to Sunrise"`
    - Radio 2: `"Manual"` with inline `From: [TimePicker]` `To: [TimePicker]`.

#### Sub-View 3: Filters (Color Vision Assistance)
- `HeaderLabel("Color Deficiency Assistance")` with explanatory subtitle.
- Radio list (`6 pt` gap): `None`, `Red/Green (Protanopia)` + 3 reference color circles (`Green`, `Orange`, `Red`), `Red/Green — High Contrast`, `Green/Red (Deuteranopia)` + 3 reference circles (`Teal`, `Purple`, `Pink`), `Green/Red — High Contrast`, `Blue/Yellow (Tritanopia)` + 2 reference circles (`Yellow`, `Blue`).
- Each swatch circle is `21 × 21 pt` (`1.75 em`, `border-radius: 50%`, `1 pt` subtle border, `6 pt` left margin).
- Strength slider (`0.15` to `1.00`, labels `"Less Assistance"` / `"More Assistance"`).

---

### 4.3 Keyboard (`preferences-desktop-keyboard` — Hardware)

**Navigation Pattern:** Centered `<mode-buttons>` in flat HeaderBar: **Layout** | **Behavior** | **Shortcuts** (plus optional **Input Method** when IME engines are installed).

#### Sub-View 1: Layout
- **2-Pane Horizontal Layout (`12 pt` margins & spacing):**
  - **Left Column:** Framed active keyboard layouts list (`.card`) with bottom `+` / `−` / Move Up / Move Down mini-toolbar and visual keyboard map preview button.
  - **Right Column (2-column aligned form, right-aligned labels + expanding dropdowns):**
    - `Switch layout:` (`Disabled`, `Alt + Shift`, `Alt + Space`, `Caps Lock`, `Ctrl + Shift`, etc.)
    - `Compose key:` (`Disabled`, `Right Alt`, `Caps Lock`, `Menu`, `Right Ctrl`, `Right ⌘`)
    - `⌘ key behavior:` (`Applications Menu`, `Multitasking View`, `Disabled`)
    - `Caps Lock behavior:` (`Default`, `Disabled`, `as Ctrl`, `as Escape`, `as Backspace`, `Swap with Ctrl`)
- **Bottom Test Input:** Full-width `<text-field placeholder="Type to test your layout…"/>`.

#### Sub-View 2: Behavior (`600 pt` Clamped Vertical Stack)
- **Repeat Keys Section (2-column grid, `12 pt` column gap):**
  - Header row: `HeaderLabel("Repeat Keys")` + trailing `<switch>`.
  - `Delay:` right-aligned label + horizontal slider (`100..900 ms`, default tick mark at `500 ms`).
  - `Interval:` right-aligned label + horizontal slider (`10..70 ms`, tick marks at `30 ms` and `50 ms`).
  - While dragging a slider, a dark floating pill readout (`@BLACK_700` @ 90%, `3 pt` radius, white `10 pt` text) appears cleanly over the thumb and fades out on release.
- **Cursor Blinking Section:**
  - Header row: `HeaderLabel("Cursor Blinking")` + trailing `<switch>`.
  - `Speed:` slider (`100..2500 ms`, mark at `1200 ms`) and `Duration:` slider (`1..29 s`, marks at `10 s` and `20 s`).
- **Accessibility Switch Rows (`12 pt` gap):**
  - `"Show On-screen Keyboard"` + trailing `<switch>`.
  - `"Sticky Keys"` (`"Use ⌘, Alt, Ctrl, or Shift keys in sequence"`) + trailing `<switch>`.
  - `"Slow Keys"` / `"Bounce Keys"` toggles when enabled.

#### Sub-View 3: Shortcuts
- **Dual-Frame Split (`12 pt` outer margins, `12 pt` gap):**
  - **Left Category Frame (`~180 pt`, `.rich-list` inside `.card`):** `Windows`, `Workspaces`, `Screenshots`, `Applications`, `Media`, `Accessibility`, `System`, `Custom`.
  - **Right Keybindings Frame (`grow: 1`, scrollable `.card`):** Crisp two-column table:
    - Left column: Plain-English action name (`Open Applications`, `Multitasking View`, `Switch Workspaces`, `Switch Windows`, `Close Window`, `Open Terminal`, `Launch Dock Apps 1–9`).
    - Right column: Right-aligned keycap badges (`Super`, `Super+S`, `Super+Left/Right`, `Alt+Tab`, `Alt+F4`, `Ctrl+Alt+T`, `Super+1..9`), rendered in monospace/semibold chips (`@trough-bg`, `1 pt @border-subtle`, `4 pt` radius, `padding: 2 pt 6 pt`). Clicking a row enters key-capture mode (`"Press new shortcut…"` / `Backspace` clears).

---

### 4.4 Mouse & Touchpad (`input-mouse` — Hardware)

**Navigation Pattern:** Split-pane sidebar (`200 pt` min) with two section headers:
- **Behavior:** `Clicking` (`mouse-touchpad-clicking`), `Pointing` (`mouse-touchpad-pointing`), `Gestures` (`mouse-touchpad-gestures`)
- **Devices:** `Mouse` (`input-mouse`), `Touchpad` (`input-touchpad`) *(plus `Pointing Stick` only if hardware detected)*

#### Clicking Page
- **Primary Button:** `HeaderLabel("Primary Button")` + two visual `image-button` radio cards (`24 pt` gap) showing `32 pt` `mouse-left-symbolic` (`Left`) and `mouse-right-symbolic` (`Right`).
- **Double-click Speed:** `HeaderLabel("Double-click Speed")` + subtitle + horizontal slider (`100..1000 ms`, default mark at `400 ms`).
- **Long-press Secondary Click:** Switch header row + `0.5..3.0 s` slider paired with `10`-char numeric spin control (mark at `1.2 s`).
- **Dwell Click:** Switch header row + delay slider (`0.5..3.0 s`, mark at `1.2 s`) + spin control.
- **Middle Click Paste:** Switch header row.

#### Mouse Page
- **Pointer Speed:** `HeaderLabel("Pointer Speed")` + slider (`-1.0..+1.0`, ticks `"Slower"`, center `0`, `"Faster"`).
- **Pointer Acceleration:** `HeaderLabel("Pointer Acceleration")` + vertical radio stack (`6 pt` gap): `Hardware default`, `None` (flat), `Adaptive`.
- **Natural Scrolling (`margin-top: 12 pt`):** `HeaderLabel("Natural Scrolling")` (`"Scrolling moves the content, not the view"`) + trailing `<switch>`.

#### Touchpad Page
- **Pointer Speed:** Identical `Slower / Faster` slider rhythm.
- **Physical Secondary Clicking:** Two visual `32 pt` symbolic cards (`12 pt` gap): `Multitouch` (`touchpad-click-multitouch-symbolic`) and `Areas` (`touchpad-click-areas-symbolic`).
- **Tapping (`6 pt` vertical checkboxes):** `Tap to click`, `Double-tap and move to drag`, `Continue dragging if the finger is only lifted briefly`.
- **Scroll Method:** Two visual `32 pt` symbolic cards: `Two-finger` and `Edge`, followed by `Natural Scrolling` and `Disable while typing` switches.

#### Pointing & Gestures Pages
- **Pointing:** `Cursor Size` visual radio row (`Small 24 pt`, `Medium 32 pt`, `Large 48 pt`, `24 pt` gap) + `Control Pointer Using Keypad` switch & speed slider.
- **Gestures:** Two-column aligned form (`6 pt` col gap, `12 pt` row gap) grouped under `Swipe Horizontally` and `Swipe Vertically` (`Three fingers:` / `Four fingers:` dropdowns → `Do nothing`, `Switch to workspace`, `Move active window to workspace`, `Cycle windows`, `Multitasking View`, `Toggle maximized`).

---

### 4.5 Notifications (`preferences-system-notifications` — Personal)

**Navigation Pattern:** Split-pane sidebar (`200 pt` min) + `SettingsPage` detail view.

#### Sidebar
- **Top HeaderBar:** `<back-button label="All Settings"/>` + right-aligned `edit-find-symbolic` toggle revealing inline `Search Apps` entry (`6 pt` margins).
- **App List:** Scrollable single-select list of installed notification-capable apps (`32 pt` app icon + app name + subtle summary line such as `Bubbles, Sounds` or `Off`).
- **Pinned Raised Bottom Bar (`ActionBar`, `padding: 6 pt`, top `1 pt @border-subtle`):**
  - Left: `"Do Not Disturb"` (`font-weight: 500`, `6 pt` margin).
  - Right: Global **Do Not Disturb** `<switch>` (synced bidirectionally in real time with Wingull's top-bar Notifications indicator).

#### App Settings Detail Page (`600 pt` clamp)
- **Header:** Selected app's `48 pt` icon + app display name (`H2`).
- **Do Not Disturb Active Banner (`InfoBar`, slides open when global DND is ON):**
  - Deep purple gradient/solid surface (`mix(#A56DE2, #7239B3, 0.5)` ≈ `#8C53CB`), crisp white text, `notification-disabled-symbolic` icon, `margin-bottom: 24 pt`:
  - Title: `"Do Not Disturb is active"`
  - Body: `"Bubbles will be hidden and sounds will be silenced. System notifications, such as volume and display brightness, will be unaffected."`
- **3 Visual Notification Option Blocks (`SettingsOption`, `12 pt` column gap):**
  1. **Bubbles:** `HeaderLabel("Bubbles")` + subtitle (`"Bubbles appear in the top right corner of the display and disappear automatically."`) + trailing `<switch>`, above a `112 × 80 pt` rounded mini-desktop preview card (`.card.bubbles`) illustrating a top-right notification toast above the mini dock (`margin-top: 12 pt`, `margin-bottom: 24 pt`).
  2. **Sounds:** `HeaderLabel("Sounds")` + subtitle + trailing `<switch>`, above a `112 × 80 pt` card showing a centered `32 pt` `audio-volume-high-symbolic` glyph over `@accent` tint.
  3. **Notification Center:** `HeaderLabel("Notification Center")` + subtitle + trailing `<switch>`, above a `112 × 80 pt` card illustrating the Wingull Notification Center dropdown sheet.
- **Footer Action (Klink addition):** `"Send Test Notification"` secondary button in bottom `ActionBar` so users can immediately verify bubble rendering and DND suppression.
- **Empty State:** If zero apps register notifications, shows centered `Granite.Placeholder` (`dialog-information` icon, `"Apps with configurable notifications will appear here once installed."`).

---

### 4.6 Network (`preferences-system-network` — Network)

**Navigation Pattern:** Split-pane sidebar (`200 pt` min) with two section headers + `SettingsPage` detail view.

#### Sidebar
- **Section `Devices`:**
  - Wired interface row (`network-wired`, title `"Wired"` or interface name e.g. `VirtIO-Net`, status emblem `emblem-enabled` / `emblem-disabled`, secondary status `"Connected"` / `"Cable Unplugged"` / `"Disconnected"`).
  - Wireless interface rows (`network-wireless`, when Wi-Fi hardware exists).
- **Section `Virtual`:**
  - `Proxy` (`preferences-system-network`, status `"Disabled"` / `"Enabled (manual)"`).
  - `VPN` (when configured).
- **Pinned Raised Bottom Bar:** `"Airplane Mode"` toggle row (`SwitchModelButton`).

#### Wired Interface Detail Page (`activatable = true`)
- **Header:** `48 pt` `network-wired` icon + `"Wired"` (`H2`) + inline status pill (`Connected` in green tint or `Offline` in neutral tint) + right-aligned interface enable `<switch>`.
- **When Cable Unplugged / Offline:** Centered placeholder (`"This Wired Network is Unavailable"` / `"A network cable is not plugged in or may be broken"`).
- **When Connected (`InfoBox` inside `600 pt` clamp):**
  - **Address & Telemetry Card (`.card`, clean key-value rows):**
    - `IP Address` (selectable monospace value, e.g. `10.0.2.15`)
    - `IPv6 Addresses` (shown when present)
    - `Subnet Mask` (`255.255.255.0`)
    - `Router / Gateway` (`10.0.2.2`)
    - `DNS` (`10.0.2.3`)
  - **Live TX/RX Telemetry Row (`margin-top: 12 pt`, centered horizontal row, `6 pt` gap):**
    - `go-up-symbolic` + live Sent bytes/rate (from `network.exe`) · `go-down-symbolic` + live Received bytes/rate.
  - **Connection Behavior Switches (`margin-top: 24 pt` / `12 pt`):**
    - `"Reduce background data usage"` + descriptive subtitle + `<switch>`.
    - `"Automatically connect"` + `<switch>`.
- **Bottom ActionBar:** Right-aligned `"Advanced Settings…"` button (static IPv4 / DHCP / custom DNS sheet).

#### Proxy Detail Page (`activatable = true`)
- Header activation `<switch>` + centered `<mode-buttons>` (`Configuration` | `Exceptions`), `12 pt` gap; Configuration holds Manual/Auto URL fields, Exceptions holds ignored host list.

---

### 4.7 Applications (`preferences-desktop-default-applications` — Personal)

**Navigation Pattern:** Split-pane sidebar (`200 pt` min) combining system-wide app views at the top and every discovered `/apps/*.app` bundle beneath a divider/section header.

#### Sidebar
- **Top HeaderBar:** `<back-button label="All Settings"/>` + right-aligned `edit-find-symbolic` toggle revealing `Search Apps` filter.
- **Top System Entries:**
  - `Defaults` (`preferences-system`)
  - `Startup` (`preferences-desktop-startup`)
- **Installed Apps Section (live scan of `/apps/*.app`, zero central registry):**
  - Each row shows the app's own `32 pt` `icon.vex` + display name from `app.toml` + subtle runtime badge/subtitle (`Native EXE` or `Isolated Kahlua`).

#### Sub-View 1: Defaults
- **2-Column Homogeneous Flow Grid (`column-spacing: 24 pt`, `row-spacing: 12 pt`, max 2 children per line):**
  - Each cell (`6 pt` vertical stack): `HeaderLabel` + expanding `AppChooserButton` showing the chosen app's `16–24 pt` icon and name.
  - Canonical Ruby slots: **Terminal** (`Terminal.app`), **Text Editor** (`Code.app`), **File Manager** (`Files.app`), plus extensible slots (`Web Browser`, `Image Viewer`, `Email Client`, `Calendar`, `Music Player`, `Video Player`, `PDF Viewer`) as apps are dropped into `/apps/`.

#### Sub-View 2: Startup
- **Framed Rich List (`.card`)** with drag-and-drop `.app` support:
  - Each row: `32 pt` app icon + app name + description + trailing enable `<switch>` + subtle remove icon button on hover.
  - Empty state: `"Launch Apps on Startup"` / `"Add apps to the Startup list by clicking the button in the toolbar below."`
  - Attached flat bottom `ActionBar`: left-aligned `application-add-symbolic` + `"Add Startup App…"` button.

#### Sub-View 3: Installed `.app` Permissions & Capability Inspector (Ruby Signature View)
Selecting any `.app` in the sidebar opens its `SettingsPage` (`600 pt` clamp):
- **Header:** App's `48 pt` `icon.vex` + App Name (`H2`) + secondary line with bundle ID, version, and runtime pill (`Native EXE` or `Isolated Kahlua — Own Proc & VmSpace`).
- **Base Sandbox Summary Pill / Card (`.card.boxed-list`):**
  - Always displays the strict least-privilege baseline granted to every graphical `.app`:
    - `Window Surface` (`H_APP_WINDOW`), `System Fonts (Read-Only)`, `System Icons (Read-Only)`, `Own App Bundle (Read-Only)`.
  - If the app requests zero extra capabilities in `app.toml`, displays a crisp green status card: **"Sandboxed — Zero Extra Capabilities"**.
- **Declared Extra Capabilities (`HeaderLabel("Advanced System Access")` + explanatory subtitle + `.card.boxed-list`):**
  - Lists every extra capability declared in `app.toml` (`console_stream`, `storage_folder`, `shell_control`, `system_settings`, `network_client`) with a `24 pt` symbolic icon, plain-English title, scope description, and grant status / toggle switch.
- **Footer:** Right-aligned `"Reset to Defaults"` button (`halign: end`).

---

### 4.8 Date & Time (`preferences-system-time` — System)

**Navigation Pattern:** Single centered `SettingsPage` (`600 pt` clamp) inside a flat HeaderBar with `<back-button label="All Settings"/>` and centered `"Date & Time"` title.

#### Vertical Content Stack (`12 pt` / `24 pt` section rhythm)
1. **Header Area:** `48 pt` `preferences-system-time` icon + `"Date & Time"` (`H2`) + live monotonic clock & system uptime readout (`11 pt` monospace `@text-secondary`, e.g. `Wed, Dec 9 · 14:32:05 · Up 00:42:18`).
2. **Appearance Section (`HeaderLabel("Appearance")`):**
   - 2-column row: `Time format:` label + `<mode-buttons>` (`12-Hour (AM/PM)` | `24-Hour`).
   - Switch row: `"Show Date in Panel"` + trailing `<switch>` (live Wingull top-bar sync).
   - Switch row: `"Show Weekday in Panel"` + trailing `<switch>`.
   - Switch row: `"Show Week Numbers"` (for Wingull Calendar popover) + trailing `<switch>`.
3. **Time Zone Section (`HeaderLabel("Time Zone")`):**
   - Radio 1: `Based on location` (`24 pt` location icon + `"Automatically updates the time zone when activated"` dim hint).
   - Radio 2: Manual `TimeZoneGrid` (Region + City dropdowns with UTC offset badge, e.g. `UTC+00:00`).
4. **Date & Time Synchronization Section (`HeaderLabel("Date & Time")`):**
   - Radio 1: `Set automatically` (NTP / RTC sync).
   - Radio 2: Manual inline homogeneous box (`12 pt` gap): `[TimePicker]` `[DatePicker]` (insensitive when automatic mode is active).

---

### 4.9 System (`computer` / `application-x-firmware` — System)

**Navigation Pattern:** Centered `<mode-buttons>` in flat HeaderBar: **Operating System** | **Hardware** *(plus **Firmware** / **Drivers** when supported by host platform)*.

#### Sub-View 1: Operating System (`600 pt` clamp)
- **OS Identity Banner (Horizontal row, `16 pt` gap):**
  - **OS Crest (`48 × 48 pt` circular badge, `.logo`):** Accent gradient disc (`@accent-500 @ 25%` → `@accent-700 @ 75%`), `100%` border-radius, crisp inner specular highlights (`inset 0 2pt @highlight @ 30%`, `inset 0 0 0 1pt black @ 70%`), centered `42 pt` white symbolic Ruby OS crest with subtle drop shadow.
  - **Identity Text Stack:**
    - `H2` title: **`Ruby OS`** `0.1.0` — `Emerald Desktop` (`selectable: true`).
    - Small dim subtitle: Kernel build string from `RubySysPage` (e.g., `Ruby Kernel 0.1.0 (x86_64 / Pure-CSD Linear-Light)`).
- **System Status / Updates Card (`.card`, `padding: 12 pt`):**
  - Left `32 pt` status icon (`software-update-available` / `emblem-default`), title (`"Your system is up to date"`), dim description, optional progress bar revealer, and right-aligned action button (`Check for Updates` / `Download`).
- **Quick Actions & Resources Card (`.card.boxed-list`, clickable rows with `go-next-symbolic` trailing chevrons, `padding: 10 pt 12 pt`):**
  - `"Run Onboarding Again…"` (re-launches first-run Emerald setup experience).
  - `"Open System Monitor…"` (inspect live `Proc` / `Job` / `VmSpace` telemetry).
  - `"Restore Default Settings…"` (opens forgiving confirmation dialog before resetting `/settings/desktop.toml`).
- **Session & Power ActionBar (Bottom bar or aligned action row):**
  - Right-aligned `"Restart / Shut Down…"` button opening the forgiving Pantheon power confirmation dialog.

#### Sub-View 2: Hardware (`600 pt` clamp)
- **Two-Column Horizontal Hero Layout (`32 pt` horizontal gap, vertically centered):**
  - **Left:** `128 × 128 pt` platform / device artwork (`computer` VEX icon or OEM emblem, adapts automatically between Light and Dark themes).
  - **Right (`6 pt` vertical stack, `details_box`):**
    - **Device Name (`H2` inline editable `<text-field>`):** Shows current hostname; displays `document-save-symbolic` on edit, `process-completed-symbolic` on save, or `changes-prevent-symbolic` if read-only.
    - **Live Hardware Telemetry Rows (populated directly from read-only `RubySysPage` + GFS volume stats, `margin-top: 12 pt`):**
      - **Processor:** e.g. `4-Core x86_64` / `4-Core ARM64` (live core count + architecture).
      - **Memory:** e.g. `512 MiB memory` (live physical RAM total & in-use summary).
      - **Graphics:** `Porygon Pure-CSD · Linear-Light 12-bit (VirtIO-GPU / UEFI GOP)`.
      - **Storage:** `Ruby HD — GFS Copy-on-Write` with a live capacity `<progress-bar>` (`@accent-300` / pink-accent filled segment over `@border-subtle` trough) showing exact used / available MiB.

---

## 5. Light & Dark Theme Token Rules & Contrast Invariants

Klink **never** hard-codes raw hex colors for chrome, text, borders, or backgrounds in `user/apps/klink/style.css`. Every surface and ink resolves dynamically through Milotic's compile-time-indexed `@token` table (`user/lib/milotic/css.hydro`) backed by `user/lib/gfx/color.asm` (12-bit linear-light IEC 61966-2-1 compositing).

### 5.1 Neutral Surface, Chrome & Ink Tokens

| Semantic Token | Light Theme (sRGB / ARGB) | Dark Theme (sRGB / ARGB) | Usage |
| :--- | :--- | :--- | :--- |
| `@window-bg` | `#FAFAFA` (`SILVER_100`) | `#333333` (`BLACK_500`) | Main window canvas, Home Hub backdrop, flat plug pages |
| `@view-bg` | `#FFFFFF` | `#272727` | `.card` / `.boxed-list` surfaces, text inputs, gallery frames |
| `@sidebar-bg` | `#F2F2F2` | `#2D2D2D` | Split-pane `SettingsSidebar` surface |
| `@header-bg` | `#ECECEC` | `#383838` | Solid fallback CSD HeaderBar |
| `@header-bg-top` | `#F5F5F5` | `#3E3E3E` | HeaderBar vertical gradient top stop |
| `@header-bg-bottom` | `#E5E5E5` | `#323232` | HeaderBar vertical gradient bottom stop |
| `@header-backdrop-bg` | `#F4F4F4` | `#333333` | Unfocused window HeaderBar |
| `@button-bg-top` | `#FFFFFF` | `#454545` | Standard button & `<mode-buttons>` top gradient |
| `@button-bg-bottom` | `#F0F0F0` | `#3A3A3A` | Standard button bottom gradient |
| `@button-hover-top` | `#FFFFFF` | `#4F4F4F` | Hovered button top stop |
| `@button-hover-bottom` | `#F7F7F7` | `#434343` | Hovered button bottom stop |
| `@button-active-bg` | `#DFDFDF` | `#2B2B2B` | Pressed button / recessed active segment |
| `@trough-bg` | `#DCDCDC` | `#1E1E1E` | Slider tracks, OFF switch tracks, progress troughs |
| `@text-primary` | `#262626` | `#F0F0F0` | Headings, body labels, active tile names |
| `@text-secondary` | `#666666` (`BLACK_100`) | `#B0B0B0` | Section hints, subtitles, breadcrumbs, dim telemetry |
| `@text-backdrop` | `#7A7A7A` | `#8F8F8F` | Window title & header text when window is unfocused |
| `@text-disabled` | `#9A9A9A` | `#6B6B6B` | Insensitive labels and disabled controls |
| `@border-subtle` | `rgba(0, 0, 0, 0.18)` (`0x2E000000`) | `rgba(0, 0, 0, 0.45)` (`0x73000000`) | Card outlines, hairline dividers, input borders |
| `@border-strong` | `rgba(0, 0, 0, 0.28)` (`0x47000000`) | `rgba(0, 0, 0, 0.65)` (`0xA6000000`) | Focused controls, window outer frame |
| `@inner-highlight` | `rgba(255, 255, 255, 0.80)` (`0xCCFFFFFF`) | `rgba(255, 255, 255, 0.09)` (`0x17FFFFFF`) | Elementary crisp `1 pt` top inner bevel on buttons/bars |
| `@hover-tint` | `rgba(0, 0, 0, 0.06)` (`0x10000000`) | `rgba(255, 255, 255, 0.08)` (`0x14FFFFFF`) | Frameless Home Hub tile & list row hover fill |
| `@active-tint` | `rgba(0, 0, 0, 0.12)` (`0x1F000000`) | `rgba(255, 255, 255, 0.14)` (`0x24FFFFFF`) | Pressed tile & list row fill |
| `@shadow-subtle` | `rgba(0, 0, 0, 0.08)` (`0x14000000`) | `rgba(0, 0, 0, 0.22)` (`0x38000000`) | Resting button & card elevation shadow |
| `@shadow-elevated` | `rgba(0, 0, 0, 0.24)` (`0x3D000000`) | `rgba(0, 0, 0, 0.45)` (`0x73000000`) | Popovers, menus, floating slider value pill |
| `@toast-bg` / `@toast-text` | `rgba(34,34,34,0.92)` / `#FFFFFF` | `rgba(24,24,24,0.94)` / `#FFFFFF` | Transient feedback toasts |

### 5.2 Aqua-Named 5-Shade Accent Ramps (`user/lib/gfx/color.asm`)

All 8 Aqua accents provide calibrated `100 / 300 / 500 / 700 / 900` stops so Light and Dark themes achieve guaranteed legibility without manual per-accent CSS overrides:

| Accent Name | `100` (Dark Ink / Tint) | `300` (Dark Fill / Ring) | `500` (Primary Swatch) | `700` (Light Ink / Border) | `900` (Deep Contrast) |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Blue** *(default)* | `#8CD5FF` | `#64BAFF` | `#3689E6` | `#0D52BF` | `#002E99` |
| **Purple** | `#E4C6FA` | `#CD9EF7` | `#A56DE2` | `#7239B3` | `#452981` |
| **Pink** | `#FE9AB8` | `#F4679D` | `#DE3E80` | `#BC245D` | `#910E38` |
| **Red** *(also `@destructive`)* | `#FF8C82` | `#ED5353` | `#C6262E` | `#A10705` | `#7A0000` |
| **Orange** | `#FFC27D` | `#FFA154` | `#F37329` | `#CC3B02` | `#A62100` |
| **Yellow** | `#FFF394` | `#FFE16B` | `#F9C440` | `#D48E15` | `#AD5F00` |
| **Green** | `#D1FF82` | `#9BDB4D` | `#68B723` | `#3A9104` | `#206B00` |
| **Graphite** | `#95A3AB` | `#667885` | `#485A6C` | `#273445` | `#0E141F` |

#### Dynamic Accent Token Resolution
| Semantic Token | Light Theme Resolution | Dark Theme Resolution |
| :--- | :--- | :--- |
| `@accent` / `@accent-500` | Active `SHADE_500` | Active `SHADE_500` |
| `@accent-text` | Active `SHADE_700` | Active `SHADE_100` |
| `@accent-bg` | Active `SHADE_500` @ `15%` alpha (`0x26`) | Active `SHADE_300` @ `22%` alpha (`0x38`) |
| `@accent-border` | Active `SHADE_700` @ `72%` alpha (`0xB8`) | Active `SHADE_300` @ `80%` alpha (`0xCC`) |
| `@accent-focus` | Active `SHADE_500` @ `50%` alpha (`0x80`) | Active `SHADE_500` @ `50%` alpha (`0x80`) |
| `@destructive-text` | Red `SHADE_700` (`#A10705`) | Red `SHADE_100` (`#FF8C82`) |

### 5.3 Contrast & Rendering Invariants

1. **Primary Text Contrast (`>= 10:1`):**
   - Light: `#262626` on `#FAFAFA` = **14.3:1**; on `#FFFFFF` = **15.0:1**.
   - Dark: `#F0F0F0` on `#333333` = **11.1:1**; on `#272727` = **13.0:1**.
2. **Secondary Text Contrast (`>= 4.5:1` WCAG AA):**
   - Light: `#666666` on `#FAFAFA` = **5.5:1**; on `#F2F2F2` = **5.1:1**.
   - Dark: `#B0B0B0` on `#333333` = **5.8:1**; on `#2D2D2D` = **6.5:1**.
3. **Accent Text Legibility Across All 8 Ramps:**
   - Never place `SHADE_500` text directly on Light or Dark neutral surfaces (e.g., Yellow `#F9C440` on `#FAFAFA` fails AA). Always use `@accent-text` (`SHADE_700` in Light, `SHADE_100` in Dark) for colored links, badges, and selected labels.
   - For solid `.suggested-action` buttons filled with `@accent-500`, choose white (`#FFFFFF`) foreground ink for Blue/Purple/Pink/Red/Orange/Green/Graphite and deep contrast (`SHADE_900` / `#262626`) when **Yellow** is active to preserve `>= 4.5:1` contrast.
4. **Dark-Mode Bevel & Border Inversion:**
   - Light mode relies on crisp `rgba(0,0,0,0.18)` outer strokes + bright `80%` white top inner highlights (`@inner-highlight`).
   - Dark mode deepens outer strokes to `45%–65%` black and attenuates top inner highlights to `9%` white (`0x17FFFFFF`) so buttons and cards retain tactile Pantheon depth without chalky white outlines.
5. **Linear-Light 12-Bit Compositing & Live Theme Swapping:**
   - All anti-aliased VEX icons, rounded borders, focus rings, and translucent tints composite in 12-bit linear-light (`color.asm`), preventing dark fringing around light text on dark cards or warm Night Light surfaces.
   - Switching Light/Dark mode or any Aqua accent inside the **Desktop → Appearance** plug re-resolves Milotic's style table and repaints Klink immediately in a single damage-rect frame with zero flicker or restart.
