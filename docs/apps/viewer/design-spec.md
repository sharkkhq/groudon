# ImageViewer (`ImageViewer.app`) — Visual & UX Design Specification

**Document Type:** Clean-Room Visual & Interaction Design Specification  
**Target Application:** `/apps/ImageViewer.app` (`runtime = "kahlua"`, Milotic UIML + Scoped CSS + `gfx` / VEX v1 rasterizer)  
**Visual Benchmark:** elementary OS 8 (Pantheon) Direct Photo Viewer — dark-first neutral studio chrome, effortless zoom/pan, unobtrusive overlay controls, and crisp metadata inspection  
**Normative Companion Specs:** `docs/spec/13-vex-vector-format.md`, `docs/spec/14-emerald-architecture.md`, `docs/spec/15-milotic-uiml-and-css.md`  
**Status:** Authoritative Design Reference

---

## 1. Design Philosophy & Dark-First Media Aesthetic

`ImageViewer.app` is Emerald's dedicated, single-document viewer for raster images (`PNG`, `JPEG`, `BMP`) and native **VEX v1** vector graphics (`.vex`, `.vexb`). It deliberately separates fast, color-accurate image inspection from photo-library management or destructive editing:

- **Dark-First Neutral Studio Chrome:** Following elementary's media-viewer discipline (`prefer_dark_theme`), `ImageViewer.app` defaults to a strictly **achromatic dark surround** (`#1A1A1A` canvas, `#222222` chrome) even when the desktop is in Light Mode. Neutral gray (`R = G = B`, zero blue or warm tint) prevents simultaneous-contrast color shift and keeps bright white chrome from overpowering photographic highlights or vector artwork.
- **Image Is the Hero:** At rest, chrome stays minimal and low-contrast; when zoomed or in Fullscreen, controls recede cleanly. Importantly, the **image canvas never dims in `:backdrop` (unfocused) state**, so a user comparing artwork side-by-side with `Code.app` or `Settings.app` always sees true color and brightness.
- **First-Class VEX v1 & Transparency Support:** Transparent PNGs and `.vex` / `.vexb` files display a subtle, image-bounded dark checkerboard backdrop (with instant backdrop switching for dark-on-transparent artwork). Vectors re-rasterize analytically in linear light at the exact physical Q16.16 Retina resolution for any zoom level.
- **Zero-Friction Direct Manipulation:** Drag-and-drop any image anywhere onto the window to open it, scroll-zoom anchored under the cursor, drag to pan when zoomed, double-click for Fullscreen, and step seamlessly through sibling images in the same folder.

---

## 2. Window Geometry, Sizing & Chrome

### 2.1 Window Dimensions & Porygon CSD Constraints

All dimensions are expressed in logical points (`pt`), scaled uniformly by Porygon's live Q16.16 Retina factor. Each opened image launches an independent window instance (isolated `Proc`, `VmSpace`, and capability set).

| Metric | Value | Notes |
| :--- | :--- | :--- |
| **Default window size** | `1000 × 680 pt` | Matches elementary direct-viewer baseline; persisted on clean exit when not maximized/tiled |
| **Minimum window size** | `540 × 380 pt` | Prevents HeaderBar title/control collision and preserves usable bottom toolbar controls |
| **Window corner radius** | `6 pt` outer clip | Standard Porygon CSD rounded corners (`0 pt` when maximized, tiled, or fullscreen) |
| **Window outer border** | `1 px` crisp translucent frame | `rgba(255, 255, 255, 0.10)` outer rim + Porygon ambient shadow against desktop wallpaper |
| **HeaderBar height** | `40 pt` | Compact dark neutral CSD bar with `1 px` top inner highlight and `1 px` bottom hairline |
| **Bottom Toolbar height** | `38 pt` | Flush dark neutral `ActionBar` in windowed mode; transforms into floating `.overlay-toolbar` pill in Fullscreen |
| **Window buttons** | Close-left (`×`), Maximize-right (`□`) | Strict 1:1 Pantheon CSD placement (`8 pt` edge padding, `6 pt` control spacing) |
| **App icon** | `multimedia-photo-viewer` (`icon.vex`) | Used in Pelipper dock, Wingull launcher, and Multitasking View |

### 2.2 Master Window Wireframe (Windowed Mode — `1000 × 680 pt`)

```text
┌──────────────────────────────────────────────────────────────────────────────┐
│ [×] [📂]           sunset-ridge.png   1920 × 1080 · 100%       [ⓘ] [⚙] [□] │  40 pt Dark HeaderBar
├──────────────────────────────────────────────────────────────────────────────┤  1 px hairline
│                                                                              │
│                                                                              │
│                      ┌────────────────────────────────┐                      │
│                      │                                │                      │
│                      │         Centered Image         │                      │  #1A1A1A Studio Canvas
│                      │      (or Checkerboard Box      │                      │  (16–24 pt fit gutter)
│                      │       for Alpha / VEX)         │                      │
│                      │                                │                      │
│                      └────────────────────────────────┘                      │
│                                                                              │
│                                 ╭───────────╮                                │
│                                 │   100%    │  ← Transient Zoom HUD Pill     │
│                                 ╰───────────╯                                │
├──────────────────────────────────────────────────────────────────────────────┤  1 px hairline
│ [◀] [▶]  3 / 18  │  [↺] [↻] [⛶]         [−] [ Fit | 100% ] ───●─── [+]     │  38 pt Bottom Toolbar
└──────────────────────────────────────────────────────────────────────────────┘
```

### 2.3 Fullscreen Mode (`F11` or Double-Click Canvas)

Entering Fullscreen hides the CSD HeaderBar and docked bottom bar, expanding the `#121212` / `#1A1A1A` canvas edge-to-edge across the active monitor:

```text
┌──────────────────────────────────────────────────────────────────────────────┐
│                                                                              │
│                                                                              │
│                       Full-Bleed Edge-to-Edge Image                          │
│                                                                              │
│                                                                              │
│         ╭──────────────────────────────────────────────────────────╮         │
│         │ [◀] [▶]  3 / 18 │ [−] [ Fit | 100% ] [+] │ [ⓘ] [📌] [⤢] │         │  Floating Overlay Pill
│         ╰──────────────────────────────────────────────────────────╯         │  (12 pt bottom margin)
└──────────────────────────────────────────────────────────────────────────────┘
```

- **Overlay Toolbar Styling (`.overlay-toolbar`):** Centered horizontally at the bottom (`margin: 12 pt`), translucent dark neutral pill (`rgba(34, 34, 34, 0.90)` with `backdrop-blur: 12 pt`, `border-radius: 6 pt`, `1 px` outer dark/light crisp frame, and subtle `1 px` top/side inner highlight).
- **Auto-Dismiss Behavior:** Appears on entering Fullscreen (as an immediate affordance) and whenever the pointer moves or a toolbar key is pressed. Automatically crossfades out after **`2000 ms`** of pointer inactivity alongside hiding the mouse cursor over the canvas.
- **Pin Toggle (`view-pin-symbolic`):** Toggling Pin active keeps the overlay toolbar visible indefinitely and suspends auto-dismiss until unpinned.
- **Exit Fullscreen:** Click Leave Fullscreen (`window-restore-symbolic`), press `Escape` or `F11`, or double-click the canvas.

---

## 3. HeaderBar & Bottom / Overlay Toolbar Anatomy

### 3.1 Dark Neutral CSD HeaderBar (`40 pt`)

The HeaderBar uses a calm, nearly flat dark neutral surface (`#222222` → `#1F1F1F` subtle top-to-bottom gradient) with a crisp `1 px` top inner highlight (`rgba(255, 255, 255, 0.05)`) and `1 px` bottom hairline (`rgba(0, 0, 0, 0.55)`). All unused span acts as a Porygon window drag region.

| Region | Order | Control | Widget Type | Symbolic Icon (`16 pt`) | Shortcut / Tooltip | Dynamic State |
| :--- | :---: | :--- | :--- | :--- | :--- | :--- |
| **Start** | 1 | Close Window | CSD Window Button | `window-close-symbolic` | `"Close"` (`Ctrl+W` / `Esc` in direct mode optional; `Ctrl+Q` quits) | Always enabled |
| **Start** | 2 | Open Image | Flat Icon Button | `document-open-symbolic` | `"Open Image…"` (`Ctrl+O`) | Always enabled; opens native file chooser filtered to supported raster & VEX formats |
| **Center** | 3 | Title & Metadata Badge | Horizontal Flex Cluster (`gap: 8 pt`) | — | Filename tooltip shows full path | **Filename:** `13 pt` SemiBold `#F0F0F0`, middle-ellipsized (`…`).<br>**Dimensions & Zoom Badge:** compact subtle pill (`11 pt` Inter tabular-nums `#A8A8A8`, `background: rgba(255,255,255,0.06)`, `border-radius: 4 pt`, `padding: 2 pt 6 pt`), e.g. `1920 × 1080 · 100%` or `128 × 128 · VEX · Fit`. Hidden in Empty/Welcome state (HeaderBar simply shows `"Image Viewer"`). |
| **End** | 4 | Image Properties (Info) | Flat Toggle Button | `dialog-information-symbolic` | `"Image Properties"` (`I` / `Ctrl+I`) | Checked recessed state while Info Popover is open; disabled (`0.35` opacity) when no image is loaded |
| **End** | 5 | Actions & Wallpaper Menu | Flat Menu Button | `open-menu-symbolic` (or `view-more-symbolic`) | `"Image Actions"` (`F10`) | Opens anchored Actions popover (Section 3.3); items requiring an image disable cleanly in Welcome state |
| **End** | 6 | Maximize / Restore | CSD Window Button | `window-maximize-symbolic` / `window-restore-symbolic` | `"Maximize"` / `"Restore"` | Always enabled |

**Responsive Narrow-Width Behavior (`width < 680 pt`):**
- The Dimensions & Zoom badge in the HeaderBar collapses to zoom-only (`100%` / `Fit`) below `640 pt`, and hides completely below `580 pt` so the filename always retains at least `160 pt` of legible middle-ellipsized width.

### 3.2 Bottom Toolbar (`38 pt`, Windowed) & Overlay Bar (Fullscreen)

In windowed mode, the bottom toolbar docks flush along the bottom edge of the window (`background: #222222`, `border-top: 1 px solid rgba(0, 0, 0, 0.55)`, `inner-highlight: 1 px rgba(255, 255, 255, 0.04)`, horizontal padding `8 pt`, inter-control gap `4 pt`). It is **hidden** during the Empty/Welcome state so the Welcome view stays serene and uncluttered.

| Region | Order | Control | Symbolic Icon (`16 pt`) | Shortcut / Tooltip | States & Notes |
| :--- | :---: | :--- | :--- | :--- | :--- |
| **Start** | 1 | Previous Image | `go-previous-symbolic` | `"Previous Image"` (`Left`, `BackSpace`) | Disabled (`0.35` opacity) if folder has ≤ 1 image (or at first item if wrap disabled) |
| **Start** | 2 | Next Image | `go-next-symbolic` | `"Next Image"` (`Right`, `Space`) | Disabled if folder has ≤ 1 image |
| **Start** | 3 | Sibling Counter | — (Text leaf) | e.g. `3 / 18` | `11 pt` tabular-nums `#9A9A9A`, `margin-left: 4 pt`; hidden when only 1 image exists in directory |
| **Start** | 4 | Divider | `1 px × 18 pt` vertical hairline | — | `rgba(255, 255, 255, 0.10)`, `margin: 0 6 pt` |
| **Start** | 5 | Rotate Counter-Clockwise | `object-rotate-left-symbolic` | `"Rotate Left"` (`Ctrl+Shift+R`) | Non-destructive view rotation (`-90°`); instant re-layout |
| **Start** | 6 | Rotate Clockwise | `object-rotate-right-symbolic` | `"Rotate Right"` (`Ctrl+R`) | Non-destructive view rotation (`+90°`) |
| **Start** | 7 | Fullscreen Toggle | `view-fullscreen-symbolic` | `"Fullscreen"` (`F11`) | Replaced by `view-pin-symbolic` + `window-restore-symbolic` inside Fullscreen overlay bar |
| **End** | 8 | Zoom Out | `zoom-out-symbolic` | `"Zoom Out"` (`Ctrl+-`, `-`) | Steps down zoom curve; disabled at minimum zoom (`10%`) |
| **End** | 9 | Linked Zoom Snap (`Fit` / `100%`) | `zoom-fit-best-symbolic` + `"Fit"` / `"100%"` | **`Fit`** (`Ctrl+0`, `F`)<br>**`100%`** (`Ctrl+1`, `1`) | Linked 2-segment capsule (`height: 26 pt`, `border-radius: 4 pt`, `1 px` border). Active segment shows recessed highlight + crisp `#FFFFFF` label (`11 pt` Medium tabular-nums). Shows active state on `Fit` when fitted, or on `100%` when at exact 1:1 scale; neither checked at arbitrary custom zoom. |
| **End** | 10 | Zoom Slider | `<slider>` (`128 pt` wide) | `"Adjust Zoom"` (`Ctrl+Scroll`) | Continuous logarithmic zoom mapping (`10%` – `800%` raster / `1600%` VEX). Active trough uses `@accent`; collapses cleanly (`display: none`) when window width `< 680 pt` (and omitted in compact Fullscreen pill). |
| **End** | 11 | Zoom In | `zoom-in-symbolic` | `"Zoom In"` (`Ctrl++`, `+`) | Steps up zoom curve; disabled at max zoom (`800%` raster / `1600%` VEX) |

### 3.3 Actions & Wallpaper Menu Popover

Anchored below the HeaderBar Actions button (`open-menu-symbolic`), `220 pt` wide, dark elevated popover surface (`#2A2A2A`, `1 px rgba(255,255,255,0.10)` border, `6 pt` radius, `6 pt` vertical padding):

```text
╭──────────────────────────────╮
│  🖼  Set as Wallpaper         │  → Requires desktop wallpaper grant / IPC to Emerald
│──────────────────────────────│
│  📋  Copy Image       Ctrl+C  │  → Copies rendered pixel buffer to clipboard
│  📄  Copy File Path           │  → Copies canonical path to clipboard
│  📁  Show in Files            │  → Opens parent folder with file selected
│──────────────────────────────│
│  Backdrop                     │  ← Section label (11 pt Bold, #8A8A8A)
│  [ Dark ▦ | Light ▦ | ◼ | ◻ ]│  ← 4-segment <mode-buttons> for alpha/VEX inspection
│──────────────────────────────│
│  ↺  Reset View         Ctrl+0 │  → Resets rotation (0°) and zoom to Fit/100%
│  ⛶  Fullscreen           F11  │
│  ◐  Follow System Theme  (○)  │  ← Compact switch (default OFF = Dark Studio)
╰──────────────────────────────╯
```

- **Set as Wallpaper:** Enabled for raster images (`PNG`, `JPEG`, `BMP`) and rasterized VEX graphics. Invokes Emerald's wallpaper update path (updating `/settings/desktop.toml` and notifying Porygon) and confirms with a brief non-blocking bottom-center `<toast>` (`"Wallpaper updated"` + `"Undo"` action, `3500 ms`).
- **Canvas Context Menu (Right-Click):** Mirrors the core image actions (`Set as Wallpaper`, `Copy Image`, `Show in Files`, `Rotate Left / Right`, `Image Properties`, `Fullscreen`) for direct pointer ergonomics.

---

## 4. Canvas & Transparency Presentation

### 4.1 Framing, Alignment & Scaling Semantics

The image viewport fills all remaining space between the HeaderBar and Bottom Toolbar with a flat, strictly neutral **`#1A1A1A`** studio backdrop (`#121212` in Fullscreen).

1. **Centered Presentation:** Both horizontal and vertical axes center the rendered image cleanly (`x = floor((canvas_w - draw_w) / 2)`, `y = floor((canvas_h - draw_h) / 2)`).
2. **Fit Mode Gutter:** In windowed **Fit** mode, the viewport reserves a **`20 pt`** breathing gutter on all four edges (`16 pt` when window width `< 680 pt`) so photographs never collide awkwardly with the HeaderBar or bottom divider. In Fullscreen or zoomed-in pan mode, gutter reduces to `0 pt` so content extends edge-to-edge.
3. **Never Blur Small Raster Images on Open (`scale_up_to_viewport = false`):**
   - If a raster image's physical dimensions exceed the fitted viewport bounds, it opens in **Fit** mode scaled cleanly to fit within the gutter.
   - If a raster image is **smaller** than the fitted viewport (e.g., a `256 × 256` icon or `400 × 300` screenshot), it opens at **`100%` (1:1 crisp pixel mapping)** rather than blurry upscaling. Pressing `Fit` explicitly still scales to fill if requested.
4. **VEX v1 Vector Crispness:**
   - Because `.vex` and `.vexb` files are resolution-independent analytic vectors (`docs/spec/13-vex-vector-format.md`), they open fitted cleanly to a comfortable preview size (defaulting to Fit up to `400%` of native `canvas W × H`, or `100%` if native canvas is large) and **re-rasterize cleanly via `user/lib/gfx/vector*.asm`** in linear light at the exact physical Q16.16 Retina target size on every settled zoom level (`10%` – `1600%`).
   - During rapid interactive slider drag or scroll-zoom, the viewer blits a fast scaled preview of the cached bitmap for 60 fps responsiveness, then immediately schedules a crisp high-quality linear-light / analytic vector settle pass within `60 ms` of input idle.
5. **Raster Magnification Pixel Inspection:**
   - Zoom `10% – 399%`: High-quality linear-light bilinear/box filtering (zero dark gamma fringes).
   - Zoom `>= 400%` (up to `800%`): Automatic crisp **nearest-neighbor** pixel rendering so designers and developers can inspect exact pixel edges.

### 4.2 Transparency Checkerboard Backdrop (Alpha PNGs & VEX)

Whenever an image has an alpha channel (`has_alpha == true`, including transparent PNGs and all VEX v1 vectors):

- **Bounded to Image Frame Only:** The checkerboard is rendered **strictly inside the exact rendered bounding rectangle of the image** — never across the entire window canvas — so the user immediately perceives the true artboard bounds and margins of transparent icons or vectors.
- **Subtle Dark Default Tile Grid:**
  - Tile size: **`8 × 8 pt`** logical squares (stays constant in logical `pt` across zoom levels so tiles never strobe or alias when zooming!).
  - Dark Checkerboard (default): **`#202020`** and **`#2A2A2A`** (subtle `10`-step luminance delta — clearly signals transparency without visual vibration or distracting from translucent shadows/anti-aliasing).
  - Light Checkerboard (selectable in Actions menu): **`#DFDFDF`** and **`#EFEFEF`** (essential for inspecting dark-stroke `.vex` symbolic icons or dark-ink transparent PNGs).
  - Solid Dark (`#1A1A1A`) and Solid Light (`#F5F5F5`) options allow clean silhouette evaluation without pattern noise.
- **Image-Bound Hairline:** Transparent artboards receive a subtle `1 px` outer boundary hairline (`rgba(255, 255, 255, 0.12)` on Dark canvas / `rgba(0, 0, 0, 0.12)` on Light canvas) so completely transparent margins remain clearly delimited.

### 4.3 Framing & Elevation for Opaque Photos

For opaque raster images (`has_alpha == false`, e.g., JPEG photographs, opaque PNG/BMP screenshots):

- **Crisp Edge Keyline:** `1 px` subtle outer keyline (`rgba(255, 255, 255, 0.08)` on Dark canvas; `rgba(0, 0, 0, 0.14)` on Light canvas) so dark-edged night photography does not bleed invisibly into the `#1A1A1A` surround.
- **Grounded Elevation Shadow:** Soft, centered drop shadow beneath the image rectangle (`0 4 pt 18 pt rgba(0, 0, 0, 0.45)` in Dark mode; `0 3 pt 14 pt rgba(0, 0, 0, 0.18)` in Light mode), automatically omitted when zoomed larger than the viewport or in Fullscreen edge-to-edge presentation.
- **Zero Artificial Rounding:** Image corners stay strictly **`0 pt` (square)** so edge pixels of photographs and UI screenshots are never cropped or masked.

### 4.4 Smooth Zoom Indicator Pill & Pan Ergonomics

Whenever zoom changes (via `Ctrl+Scroll`, pinch, `+`/`-`, `Fit`/`100%`, or Zoom Slider), a compact floating **Zoom HUD Pill** appears inside the canvas `<overlay>`:

- **Placement:** Horizontally centered, `16 pt` above the bottom edge of the canvas (just above the bottom toolbar in windowed mode, or `68 pt` above the bottom edge when the Fullscreen overlay toolbar is visible).
- **Visual Spec:**
  - Pill capsule: `height: 28 pt`, `padding: 0 12 pt`, `border-radius: 14 pt` (full pill).
  - Surface: `rgba(24, 24, 24, 0.88)` with `backdrop-blur: 10 pt`, `border: 1 px solid rgba(255, 255, 255, 0.14)`, `shadow: 0 2 pt 10 pt rgba(0, 0, 0, 0.45)`.
  - Typography: `12 pt` Medium Inter (`#F5F5F5`), **`tabular-nums`**.
  - Copy format:
    - Standard zoom: **`150%`**
    - Fitted state: **`Fit · 42%`**
    - Exact 1:1: **`100%`**
    - High-mag pixel inspection: **`400% · Crisp`**
    - Vector zoom: **`400% · Vector`**
- **Timing:** Instant fade-in (`80 ms`), stays visible while interacting + **`900 ms`** hold after last zoom event, smooth fade-out (`220 ms`). Pointer-transparent (`hit-test: none`) so it never blocks dragging or clicking.
- **Cursor-Anchored Zoom & Panning:**
  - `Ctrl+Scroll` zooms smoothly around the exact image pixel beneath the cursor (mirroring upstream `EditingHostPage` cursor-relative viewport math) so the inspected detail never drifts out of view.
  - When zoomed larger than the viewport, cursor over the canvas changes to `move` (open/closed hand), and primary-button drag pans smoothly at 1:1 pointer velocity. Arrow keys pan by `64 pt` increments when zoomed, and switch Prev/Next images when at Fit/unpanned scale.

---

## 5. Info / Properties Panel & Empty / Welcome State

### 5.1 Image Properties Popover (`dialog-information-symbolic`)

Clicking the Info toggle button (`dialog-information-symbolic`) or pressing `I` / `Ctrl+I` opens an anchored **Properties Popover** directly below the button (keeping the viewing canvas uninterrupted and single-pane). Pressing `Escape` or `I` again closes it cleanly.

- **Geometry:** Width **`300 pt`**, max height **`440 pt`** (internally scrollable via `<scroll-view>` if long EXIF metadata is present), `border-radius: 6 pt`, outer `padding: 12 pt`, section gap `12 pt`.
- **Surface:** Dark elevated `#282828` with `1 px rgba(255, 255, 255, 0.10)` border, `1 px rgba(255, 255, 255, 0.05)` top inner highlight, and `0 6 pt 20 pt rgba(0, 0, 0, 0.50)` shadow.

```text
╭──────────────────────────────────────────╮
│  sunset-ridge.png               [ PNG ]  │  ← 13 pt Bold + Format Pill
│  3840 × 2160 · 8.3 MP · 2.4 MB          │  ← 11 pt tabular-nums secondary
├──────────────────────────────────────────┤
│   Location:  /home/user/Pictures/Trips/  │  ← 2-col grid (gap: 6 pt)
│   Modified:  Dec 9, 2026 at 4:18 PM      │    Right-aligned muted keys
│      Color:  sRGB · 8-bit · Opaque       │    Left-aligned selectable values
├──────────────────────────────────────────┤
│  Fujifilm X-T5                           │  ← Shown only when EXIF present
│  [◎ f/2.8]   [⌖ 35 mm]   [⏱ 1/250 s]    │  ← Compact FlowBox EXIF badges
│  [ISO 160]   [± 0.0 EV]  [⚡ Did not fire]│    (16 pt symbolic icon + value)
├──────────────────────────────────────────┤
│  VEX Vector                              │  ← Shown only for .vex / .vexb
│     Canvas:  128 × 128 pt (v1 Text)      │
│   Elements:  14 shapes · 2 gradients     │
│   Symbolic:  Yes (uses current tint)     │
╰──────────────────────────────────────────╯
```

- **Typography & Alignment (mirroring upstream `Properties.vala` + `BasicProperties.vala`):**
  - **Header Block:** Filename (`13 pt` Bold `#F2F2F2`, `wrap`, selectable) paired with a compact uppercase format chip (`PNG`, `JPEG`, `BMP`, `VEX`, `VEXB` — `10 pt` Bold Roboto Mono, `padding: 2 pt 5 pt`, `border-radius: 3 pt`, `background: rgba(255, 255, 255, 0.08)`). Summary line directly below (`11 pt` Regular `#A3A3A3`, tabular-nums): `<W> × <H> · <MP> · <FileSize>` (for VEX: `<W> × <H> pt · Vector · <FileSize>`).
  - **Key-Value Grid:** 2 columns (`grid-columns: 84pt 1fr`, `gap: 4pt 8pt`).
    - Keys: `11 pt` Regular `#8E8E8E`, right-aligned (`text-align: end`), non-selectable.
    - Values: `12 pt` Regular `#E6E6E6`, left-aligned (`text-align: start`), selectable (`text-overflow: wrap` or middle-ellipsized path with click-to-copy affordance). Empty fields are **omitted completely** (never display `"Unknown"` or `"N/A"` clutter).
  - **EXIF Badge Grid (when EXIF exists):** Camera Make & Model line (`12 pt` Medium `#E6E6E6`), followed by a wrapping 2–3 column row of compact icon-value chips (`gap: 8 pt 12 pt`, `16 pt` symbolic icon `#9A9A9A` + `11 pt` `#E0E0E0` label with hover tooltip):
    - `aperture-symbolic` (Aperture)
    - `focal-length-symbolic` (Focal Length)
    - `exposure-symbolic` (Exposure)
    - `iso-symbolic` (ISO)
    - `exposure-bias-symbolic` (Exposure Bias)
    - `flash-symbolic` (Flash)
  - **VEX v1 Inspector Block (when viewing `.vex` / `.vexb`):** Shows native `canvas W × H`, encoding (`VEX v1 Text` vs `VEXB v1 Binary`), operation/gradient count, and whether `current` symbolic tinting is used (offering an inline dark/light/accent tint preview toggle right in the popover!).

### 5.2 Empty / Welcome State Visual Design

Displayed when `ImageViewer.app` is launched without a file argument (for example, from Wingull Applications or Pelipper dock). Modeled directly on elementary's calm, centered `Granite.Widgets.Welcome` pattern adapted to the dark studio canvas:

```text
┌──────────────────────────────────────────────────────────────────────────────┐
│ [×] [📂]                      Image Viewer                         [⚙] [□]  │  40 pt Dark HeaderBar
├──────────────────────────────────────────────────────────────────────────────┤
│                                                                              │
│                                    ┌──┐                                      │
│                                    │🖼│  (64 × 64 pt VEX icon)               │
│                                    └──┘                                      │
│                               No Image Open                                  │  22 pt Light #F0F0F0
│              Open an image file or drop one onto this window.                │  13 pt Regular #9E9E9E
│                                                                              │
│                      [PNG]  [JPEG]  [BMP]  [VEX]                             │  10 pt Mono chips
│                                                                              │
│            ╭──────────────────────────────────────────────────╮              │
│            │  📂  Open Image…                                 │  ← Hover row │
│            │      Choose a photo or VEX graphic to view.      │              │
│            ╰──────────────────────────────────────────────────╯              │
│            ╭──────────────────────────────────────────────────╮              │
│            │  ◷   Open Last Viewed                            │  ← Conditional│
│            │      sunset-ridge.png                            │              │
│            ╰──────────────────────────────────────────────────╯              │
│                                                                              │
└──────────────────────────────────────────────────────────────────────────────┘
```

- **Layout:** Vertically and horizontally centered column inside `#1A1A1A` canvas (`max-width: 420 pt`, `padding: 24 pt`). Bottom toolbar is hidden.
- **Hero Icon:** `64 × 64 pt` `multimedia-photo-viewer` or `image-x-generic` icon at `0.85` opacity.
- **Copy Hierarchy:**
  - Title: **`No Image Open`** (`22 pt` Regular/Light Inter, `#F0F0F0`, centered).
  - Subtitle: **`Open an image file or drop one onto this window.`** (`13 pt` Regular Inter, `#9E9E9E`, centered, `margin-top: 4 pt`).
  - Format Chips: Subtle inline row (`gap: 6 pt`, `margin-top: 12 pt`) of `PNG`, `JPEG`, `BMP`, `VEX` badges (`10 pt` Roboto Mono, `#888888`, `background: rgba(255, 255, 255, 0.05)`, `border: 1 px rgba(255, 255, 255, 0.08)`, `border-radius: 4 pt`, `padding: 2 pt 6 pt`).
- **Welcome Action Rows (`margin-top: 20 pt`, `gap: 6 pt`):**
  - Classic elementary frameless action rows (`padding: 10 pt 12 pt`, `border-radius: 6 pt`, transparent at rest, `background: rgba(255, 255, 255, 0.06)` + `1 px rgba(255, 255, 255, 0.10)` border on `:hover`, accent focus ring on keyboard `:focus`).
  - Leading `32 × 32 pt` icon (`document-open`, `document-open-recent`) + vertical text stack (`13 pt` SemiBold `#F0F0F0` title + `11 pt` Regular `#9E9E9E` description).
  - **Open Last Viewed** appears only when a valid recent file exists in session history.

### 5.3 Drag-and-Drop Overlay & Unreadable File Error State

- **Drag-and-Drop Hover Feedback:** Dragging any file over the Welcome view or an open image displays a crisp inset drop cue inside the canvas: `2 px` solid `@accent` inner border (`margin: 12 pt`, `border-radius: 8 pt`), soft dark scrim (`rgba(26, 26, 26, 0.65)`), and a centered pill (`"Drop to view image"` with `image-x-generic-symbolic` icon). Dropping immediately opens the image and refreshes the sibling folder list.
- **Unreadable / Corrupt / Unsupported File State:** If an opened file is missing, damaged, or unsupported, the canvas renders a calm centered alert layout (`48 × 48 pt` `dialog-warning` icon, `18 pt` Medium title `"Unable to Open Image"`, concise plain-English reason e.g. `"“archive.raw” uses an unsupported format."` or `"This VEX file contains a syntax error on line 14."`, and a secondary **`Open Another Image…`** button).

---

## 6. Light / Dark Palette & Contrast Rules

### 6.1 Primary Palette — Dark Neutral Studio Mode (Default)

Even when Emerald's global theme is Light Mode, `ImageViewer.app` opens in **Dark Neutral Studio Mode** so image chroma and luminance are evaluated against a true neutral surround. Every surface token is strictly achromatic (`R = G = B`):

| Semantic Token | Dark Studio Default | Optional Light Mode Override | Contrast / Role |
| :--- | :---: | :---: | :--- |
| `@canvas-bg` | `#1A1A1A` | `#E8E8E8` | Primary image surround (strictly neutral gray) |
| `@canvas-fullscreen` | `#121212` | `#121212` | Fullscreen always stays deep dark for zero glare |
| `@chrome-bg` | `#222222` | `#F2F2F2` | HeaderBar & Bottom Toolbar base |
| `@chrome-bg-bottom` | `#1F1F1F` | `#EAEAEA` | Subtle bottom stop of HeaderBar gradient |
| `@chrome-backdrop` | `#1E1E1E` | `#F5F5F5` | Unfocused window chrome (canvas stays `#1A1A1A`!) |
| `@popover-bg` | `#282828` | `#FFFFFF` | Info Popover & Actions Menu surface |
| `@overlay-pill-bg` | `rgba(34, 34, 34, 0.90)` | `rgba(34, 34, 34, 0.90)` | Fullscreen `.overlay-toolbar` & Zoom HUD pill |
| `@control-bg` | `#2D2D2D` | `#FAFAFA` | Linked Fit/100% capsule & raised controls |
| `@control-hover` | `rgba(255, 255, 255, 0.08)` | `rgba(0, 0, 0, 0.06)` | Flat toolbar button hover fill |
| `@control-active` | `rgba(255, 255, 255, 0.14)` | `rgba(0, 0, 0, 0.12)` | Depressed / checked toggle fill |
| `@border-hairline` | `rgba(0, 0, 0, 0.55)` | `rgba(0, 0, 0, 0.15)` | HeaderBar / Bottom Toolbar `1 px` separator |
| `@border-subtle` | `rgba(255, 255, 255, 0.10)` | `rgba(0, 0, 0, 0.14)` | Popover, badge, & linked-button borders |
| `@inner-highlight` | `rgba(255, 255, 255, 0.05)` | `rgba(255, 255, 255, 0.70)` | Signature elementary `1 px` top crisp bevel |
| `@text-primary` | `#F0F0F0` | `#1A1A1A` | Filenames, active labels, headings (`>= 13.8:1` on `#222222`) |
| `@text-secondary` | `#A3A3A3` | `#555555` | Dimensions, metadata values, descriptions (`>= 6.1:1` on `#222222`) |
| `@text-muted` | `#8A8A8A` | `#666666` | Metadata keys, sibling counters (`>= 4.6:1` on `#282828`) |
| `@text-backdrop` | `rgba(240, 240, 240, 0.55)` | `rgba(26, 26, 26, 0.50)` | Unfocused HeaderBar chrome only |
| `@checker-a` / `@checker-b` | `#202020` / `#2A2A2A` | `#DFDFDF` / `#EFEFEF` | Alpha / VEX image-bounded `8 × 8 pt` checkerboard |
| `@accent` | Active Aqua Accent (`300`/`500`) | Active Aqua Accent (`500`/`700`) | Focus rings, slider active fill, drag-drop border, active menu |

### 6.2 Contrast & Accessibility Invariants

1. **WCAG AA Compliance Everywhere:**
   - Primary text (`#F0F0F0` on `#222222` / `#1A1A1A` / `#282828`) achieves **`13.0:1 – 15.2:1`** contrast (AAA).
   - Secondary labels & symbolic icons (`#A3A3A3` on `#222222`) achieve **`>= 6.1:1`** (AA+).
   - Metadata key labels (`#8A8A8A` on `#282828`) achieve **`>= 4.5:1`** (AA).
   - Disabled toolbar controls render at **`0.35` opacity** with non-interactive cursor and keyboard skip.
2. **Dynamic Aqua Accent Harmony:** Interactive highlights (keyboard focus ring `2 px` `@accent`, zoom slider active track, drop-zone border, checked toggle accent dot) follow the user's active desktop accent ramp (`Blue`, `Purple`, `Pink`, `Red`, `Orange`, `Yellow`, `Green`, `Graphite`). On Dark Studio surfaces, high-luminance `300` / `500` ramp stops are chosen automatically so focus indicators maintain **`>= 3:1`** contrast against `#222222`.
3. **Unfocused Canvas Stability:** When `ImageViewer.app` loses window focus (`:backdrop`), HeaderBar title and icons soften to `0.55` opacity, but **`@canvas-bg` and the rendered image buffer remain at full `1.0` opacity and exact color fidelity**.

---

## 7. Interaction, Keyboard & Motion Rhythm

### 7.1 Keyboard Shortcuts

| Action | Primary Shortcut | Alternate |
| :--- | :--- | :--- |
| Open Image | `Ctrl+O` | — |
| Previous / Next Image | `Left` / `Right` | `BackSpace` / `Space` (when not zoomed) |
| First / Last Image in Folder | `Home` / `End` | — |
| Zoom In / Zoom Out | `Ctrl++` / `Ctrl+-` | `+` / `-` |
| Zoom to Fit | `Ctrl+0` | `F` |
| Zoom to Actual Size (`100%`) | `Ctrl+1` | `1` |
| Zoom to `200%` | `Ctrl+2` | `2` |
| Rotate Clockwise / Left | `Ctrl+R` / `Ctrl+Shift+R` | — |
| Toggle Image Properties (Info) | `I` | `Ctrl+I` |
| Toggle Fullscreen | `F11` | Double-click canvas (`Escape` exits) |
| Copy Image | `Ctrl+C` | — |
| Pan Zoomed Canvas | `Arrow Keys` (`64 pt` step) | Pointer drag |
| Close Window | `Ctrl+W` / `Ctrl+Q` | `Escape` (exits Fullscreen or Info popover first) |

### 7.2 Bounded Motion & Resource Budget

- **Prev/Next image transition:** Instantaneous decode swap with subtle `100 ms` crossfade (`0 ms` when rapid key-repeat is held).
- **Zoom HUD Pill:** `80 ms` fade-in, `900 ms` hold, `220 ms` fade-out.
- **Fullscreen Overlay Toolbar:** `150 ms` crossfade-in on pointer move, `2000 ms` idle hold, `250 ms` crossfade-out.
- **Zero Idle CPU:** Fully `Port`-blocked event loop; timers run only during active HUD/overlay dismissal or debounced high-quality zoom settle (`60 ms`). Damage-only redraws via Porygon `IO_OP_PRESENT`.

---

## 8. Milotic UIML & Scoped CSS Blueprint

The entire layout uses strictly the **24 UIML tags** and **26 scoped CSS properties** frozen in `docs/spec/15-milotic-uiml-and-css.md` — zero browser-creep features.

### 8.1 UIML Structure (`view.uiml` Skeleton)

```xml
<window title="Image Viewer" width="1000" height="680" min-width="540" min-height="380" resizable="true">
  <box id="root" class="viewer-root">
    <header-bar id="header" class="viewer-header">
      <button slot="start" id="open-btn" class="flat" icon="document-open-symbolic" on-click="on_open" />

      <box slot="center" id="title-cluster" class="title-cluster">
        <label id="title-filename" class="title-filename">Image Viewer</label>
        <label id="title-badge" class="title-badge">1920 × 1080 · 100%</label>
      </box>

      <button slot="end" id="info-btn" class="flat" icon="dialog-information-symbolic" on-click="on_toggle_info" />
      <button slot="end" id="menu-btn" class="flat" icon="open-menu-symbolic" on-click="on_toggle_menu" />
    </header-bar>

    <overlay id="stage-overlay" class="stage-overlay">
      <stack id="content-stack" active="welcome-view" class="content-stack">
        <!-- Empty / Welcome State -->
        <box id="welcome-view" class="welcome-view">
          <icon name="multimedia-photo-viewer" size="64" class="welcome-icon" />
          <label class="welcome-title">No Image Open</label>
          <label class="welcome-subtitle">Open an image file or drop one onto this window.</label>
          <box class="format-chips">
            <label class="format-chip">PNG</label>
            <label class="format-chip">JPEG</label>
            <label class="format-chip">BMP</label>
            <label class="format-chip">VEX</label>
          </box>
          <box class="welcome-actions">
            <button id="welcome-open" class="welcome-row" icon="document-open" on-click="on_open">Open Image…</button>
            <button id="welcome-recent" class="welcome-row" icon="document-open-recent" on-click="on_open_recent">Open Last Viewed</button>
          </box>
        </box>

        <!-- Image Canvas State -->
        <canvas id="image-canvas" class="image-canvas" />

        <!-- Unreadable / Error State -->
        <box id="error-view" class="welcome-view">
          <icon name="dialog-warning" size="48" />
          <label class="welcome-title">Unable to Open Image</label>
          <label id="error-reason" class="welcome-subtitle">The selected file could not be decoded.</label>
          <button class="error-retry" on-click="on_open">Open Another Image…</button>
        </box>
      </stack>

      <!-- Transient Zoom HUD Pill -->
      <box id="zoom-hud" class="zoom-hud">
        <label id="zoom-hud-label" class="zoom-hud-label">100%</label>
      </box>

      <!-- Drag-and-Drop Overlay Cue (toggled visible during file drag) -->
      <box id="drop-cue" class="drop-cue">
        <label class="drop-cue-pill">Drop to view image</label>
      </box>
    </overlay>

    <!-- Bottom ActionBar (hidden in Welcome/Error & transformed to overlay in Fullscreen) -->
    <box id="bottom-bar" class="bottom-bar">
      <box class="toolbar-group">
        <button id="prev-btn" class="flat" icon="go-previous-symbolic" on-click="on_prev" />
        <button id="next-btn" class="flat" icon="go-next-symbolic" on-click="on_next" />
        <label id="sibling-counter" class="sibling-counter">1 / 1</label>
        <box class="toolbar-divider" />
        <button id="rotate-left-btn" class="flat" icon="object-rotate-left-symbolic" on-click="on_rotate_left" />
        <button id="rotate-right-btn" class="flat" icon="object-rotate-right-symbolic" on-click="on_rotate_right" />
        <button id="fullscreen-btn" class="flat" icon="view-fullscreen-symbolic" on-click="on_toggle_fullscreen" />
      </box>

      <box class="toolbar-group">
        <button id="zoom-out-btn" class="flat" icon="zoom-out-symbolic" on-click="on_zoom_out" />
        <mode-buttons id="zoom-snap" items="Fit,100%" selected="0" on-change="on_zoom_snap" />
        <slider id="zoom-slider" class="zoom-slider" min="0" max="100" value="50" on-change="on_zoom_slide" />
        <button id="zoom-in-btn" class="flat" icon="zoom-in-symbolic" on-click="on_zoom_in" />
      </box>
    </box>
  </box>
</window>
```

### 8.2 Scoped CSS Tokens (`style.css` Core Rules)

```css
@color canvas-bg       #1A1A1A;
@color chrome-bg       #222222;
@color chrome-bg-bot   #1F1F1F;
@color popover-bg      #282828;
@color pill-bg         rgba(34, 34, 34, 0.90);
@color border-dark     rgba(0, 0, 0, 0.55);
@color border-subtle   rgba(255, 255, 255, 0.10);
@color inner-edge      rgba(255, 255, 255, 0.05);
@color text-primary    #F0F0F0;
@color text-secondary  #A3A3A3;
@color text-muted      #8A8A8A;

.viewer-root {
  display: flex;
  direction: column;
  background: @canvas-bg;
  color: @text-primary;
}

.viewer-header {
  height: 40pt;
  padding: 0 8pt;
  background: linear-gradient(vertical, @chrome-bg, @chrome-bg-bot);
  border-bottom: 1pt @border-dark;
  inner-highlight: 1pt @inner-edge;
}

.title-cluster {
  display: flex;
  direction: row;
  align: center;
  gap: 8pt;
}

.title-filename {
  font-family: sans;
  font-size: 13pt;
  font-weight: semibold;
  color: @text-primary;
  text-overflow: ellipsis;
}

.title-badge {
  font-family: sans;
  font-size: 11pt;
  font-weight: medium;
  color: @text-secondary;
  background: rgba(255, 255, 255, 0.06);
  border-radius: 4pt;
  padding: 2pt 6pt;
}

.stage-overlay {
  grow: 1;
  background: @canvas-bg;
}

.bottom-bar {
  display: flex;
  direction: row;
  align: center;
  justify: between;
  height: 38pt;
  padding: 0 8pt;
  background: @chrome-bg;
  border-top: 1pt @border-dark;
  inner-highlight: 1pt @inner-edge;
}

.overlay-toolbar {
  background: @pill-bg;
  backdrop-blur: 12pt;
  border: 1pt @border-subtle;
  border-radius: 6pt;
  inner-highlight: 1pt @inner-edge;
  shadow: 0 4pt 16pt rgba(0, 0, 0, 0.50);
  padding: 4pt 8pt;
  margin: 12pt;
}

.zoom-slider {
  width: 128pt;
}

.zoom-hud {
  background: rgba(24, 24, 24, 0.88);
  backdrop-blur: 10pt;
  border: 1pt rgba(255, 255, 255, 0.14);
  border-radius: 14pt;
  shadow: 0 2pt 10pt rgba(0, 0, 0, 0.45);
  padding: 4pt 12pt;
}

.zoom-hud-label {
  font-family: sans;
  font-size: 12pt;
  font-weight: medium;
  color: #F5F5F5;
}

.welcome-view {
  display: flex;
  direction: column;
  align: center;
  justify: center;
  gap: 6pt;
  padding: 24pt;
}

.welcome-title {
  font-size: 22pt;
  font-weight: regular;
  color: @text-primary;
  text-align: center;
}

.welcome-subtitle {
  font-size: 13pt;
  font-weight: regular;
  color: @text-secondary;
  text-align: center;
}

.format-chip {
  font-family: mono;
  font-size: 10pt;
  color: @text-muted;
  background: rgba(255, 255, 255, 0.05);
  border: 1pt rgba(255, 255, 255, 0.08);
  border-radius: 4pt;
  padding: 2pt 6pt;
}
```
