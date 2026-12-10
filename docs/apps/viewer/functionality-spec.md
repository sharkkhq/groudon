# ImageViewer (`ImageViewer.app`) — Clean-Room Functionality Specification

**Target Ecosystem:** Ruby OS / Emerald Desktop (Milotic + Kahlua)  
**Bundle & Artifact:** `/apps/ImageViewer.app` (`user/apps/viewer/`, identifier `ruby.viewer`)  
**Reference Baseline:** elementary OS 8 Photos (`io.elementary.photos`) — Direct-Viewer mode (`DirectWindow`, `DirectPhotoPage`, `SinglePhotoPage`, `ZoomState`, `EditingHostPage`, `FullScreenWindow`, `BasicProperties`)  
**Status:** Authoritative Clean-Room Functional Specification

---

## 1. Overview & Architectural Identity

**ImageViewer** is Emerald's lightweight, distraction-free, dark-canvas desktop viewer for raster **PNG** images and native **VEX v1** (`.vex` / `.vexb`) vector graphics. It captures the speed, directness, and visual restraint of elementary OS 8 Photos' **direct-viewer mode** while deliberately refusing photo-library database sprawl (no SQLite library database, no camera import queue, no cloud publishing plugins, no destructive photo-retouching suite, and no EXIF/XMP metadata database).

### 1.1 Upstream vs. Ruby / Emerald Component Mapping

| Concern | Upstream elementary OS 8 Photos (Direct Mode) | Ruby / Emerald `ImageViewer.app` |
| :--- | :--- | :--- |
| **Bundle / Runtime** | Monolithic Vala/GTK binary (`io.elementary.photos <file>`) sharing code with full Library app | Standalone `/apps/ImageViewer.app` (`app.toml`, `icon.vex`, `view.uiml`, `style.css`, `main.lua`) hosted on shared read-only `milotic.exe` |
| **Process Isolation** | Single-instance desktop app (direct mode exits/panics on invalid file) | Every `ImageViewer.app` window runs in its own isolated `Proc`, `VmSpace`, `Job` quota, Kahlua heap, and handle table; shares only immutable RO `milotic.exe` code pages |
| **Supported Formats** | JPEG, PNG, TIFF, BMP, GIF, WebP, RAW via GdkPixbuf/libraw | **PNG** (via audited `std/gfx/png.asm` + `std/compress/deflate.asm`), **VEX v1** text (`.vex`) and binary (`.vexb`) via `user/lib/gfx/vector*.asm`, plus `.app` bundle icon inspection (`<bundle>.app/icon.vex`) |
| **Directory Navigation** | `DirectPhotoSourceCollection` non-recursive `DirectoryMonitor` + `DirectViewCollection` filename collation | Scoped non-recursive directory scan of the opened file's parent folder over granted `storage_folder` (`OBJ_DIR`), filtered to supported formats and sorted with natural filename collation |
| **Zoom & Pan Engine** | `ZoomState` (`min_factor = min(fit, 1.0)` .. `max_factor = 10.0`), `SliderAssembly`, pointer-anchored `Ctrl+Scroll`, click-drag pan | Identical logarithmic zoom & pointer-anchored cursor zoom model (`Fit` .. `1000%`), crisp **live vector re-rasterization** for `.vex`/`.vexb` at any scale + Q16.16 Retina scaling |
| **Wallpaper Integration** | `org.freedesktop.portal.Wallpaper` (`Set as Wallpaper`) | Native Emerald wallpaper action: validates `.png`, installs/updates `/settings/desktop.toml` via granted `system_settings` capability, broadcasts live update to Porygon/Wingull/Klink |
| **Source Editing Handoff** | None (raster-only) | **"Open in Code"** action for `.vex` files, launching `/apps/Code.app` with the vector source file |
| **Metadata / Info** | Library-only `BasicProperties` sidebar (omitted from upstream `DirectWindow`) | Dedicated **Image Properties Popover** + compact HeaderBar format/dimension readout directly available in viewer mode |
| **Capabilities** | Ambient filesystem + D-Bus portals | Base Slots 3–6 (`H_APP_WINDOW`, `H_APP_FONTS` RO, `H_APP_ICONS` RO, `H_APP_BUNDLE` RO) + explicit `app.toml` permissions: `storage_folder` (required for browsing/opening files) and `system_settings` (optional; enables `"Set as Desktop Wallpaper"`) |

### 1.2 Clean-Room Improvements Over Upstream Direct Mode

Upstream elementary OS 8 Photos exhibits several direct-mode limitations that `ImageViewer.app` explicitly fixes:
1. **Standalone Empty / Welcome Launch:** Upstream only enters `DirectWindow` when passed a file path on the command line (otherwise it launches the heavy library database). `ImageViewer.app` launches cleanly with **no arguments** into a welcoming empty state with `"Open Image…"` (`Ctrl+O`) and drag-and-drop support.
2. **Graceful Inline Error States (Never Panic):** Upstream calls `panic()` and terminates the process if the initial file is missing, unreadable, or unsupported. `ImageViewer.app` keeps the window open and renders a clear, recoverable inline error state.
3. **Always-Available Properties & Transparency Inspection:** Upstream hides the metadata sidebar in `DirectWindow` and forces a permanent CSS checkerboard behind all canvases. `ImageViewer.app` exposes a dedicated **Properties Popover** (`Ctrl+I`) and a user-controllable **Checkerboard** background toggle (`T`).
4. **Vector-Native Sharpness:** When zooming into a `.vex` / `.vexb` graphic beyond `100%`, `ImageViewer.app` re-rasterizes the vector directly at the effective physical pixel scale instead of magnifying a blurry bitmap.
5. **Non-Destructive Viewer Semantics:** In-viewer rotations and flips are strictly non-destructive view transforms—never silently overwriting source files or triggering unexpected `"Lose changes?"` prompts when simply browsing a folder.

---

## 2. Direct-Viewer Window Lifecycle

### 2.1 Launch Modes & Startup Pipeline

`ImageViewer.app` supports two primary entry modes and accepts optional launch arguments passed by Emerald, `Files.app`, Wingull, or the shell:

| Launch Mode | Invocation Source | Initial Window State |
| :--- | :--- | :--- |
| **Standalone (No File)** | Clicked in Wingull Applications menu, Pelipper dock, or launched without arguments | Opens in **Empty / Welcome State** centered in the dark canvas: symbolic image emblem, plain-English title (`"No Image Open"`), hint (`"Open a PNG or VEX image, or drop a file here"`), and primary suggested button **`Open Image…`** (`Ctrl+O`). If a recent/accessible folder exists (e.g., `/wallpapers` or user's Pictures folder), an optional secondary quick action **`Browse Wallpapers`** may open the File Chooser directly to `/wallpapers`. |
| **Direct File Path** | Double-clicked `.png`, `.vex`, or `.vexb` in `Files.app`, launched with path argument, or dropped onto `ImageViewer.app` icon | Resolves and validates the target file immediately, displays the image scaled to **Fit to Window**, and asynchronously enumerates sibling supported image files in the file's parent directory for Previous/Next navigation. |
| **`.app` Bundle Icon Inspection** | Opened with a `.app` bundle directory path (e.g., `/apps/Calculator.app`) or its `icon.vex` | If the target path is a `.app` bundle directory containing `icon.vex` (or the `icon` field declared in `app.toml`), `ImageViewer.app` resolves and opens `<bundle>/icon.vex` automatically, tagging the Properties popover with the source bundle name (e.g., `Calculator.app → icon.vex`). Sibling navigation scans sibling `.app` icons only if opened from inside the bundle directory; otherwise navigation stays scoped to the target file's actual parent directory. |

### 2.2 Opening Files via File Chooser (`Ctrl+O`) & Drag-and-Drop

- **`Open…` (`Ctrl+O` or HeaderBar `Open` button):**
  - Opens Milotic's shared **File Chooser** dialog (reusing the same directory list component as `Files.app`).
  - **Default folder:** Opens in the parent directory of the currently viewed image; when in the Empty state, opens in the last-opened directory (persisted in viewer state) or the default media folder (`/wallpapers` or user Home).
  - **Default filter:** `"Supported Images (*.png, *.vex, *.vexb)"`, with an `"All Files (*)"` secondary filter so users can inspect misnamed files and receive clean format feedback.
  - **Single-file selection:** Selecting a file and clicking **Open** loads it into the current window, rebuilds the sibling folder list for the new parent directory, resets zoom to `Fit` and view orientation to `0°`, and updates the window title.
  - **Cancel / `Escape`:** Closes the File Chooser with zero state changes to the currently viewed image.
- **Drag-and-Drop onto Window:**
  - Dragging a file or `.app` bundle from `Files.app` onto any part of the `ImageViewer.app` canvas highlights the canvas perimeter with a subtle `@accent` drop ring.
  - Releasing the drop loads the dropped file (or the first dropped file if multiple are dragged) using the exact same pipeline as `Open…`.
  - Dragging from outside onto the canvas while zoomed does not conflict with internal pan drags (internal pointer-down events originate inside the canvas).

### 2.3 Window Geometry, Chrome & Multi-Window Behavior

- **Multi-Window Isolation:** Launching `ImageViewer.app` on another file spawns an independent process/window (`SingleMainWindow = false`) so users can compare two images or icons side-by-side without sharing failure domains.
- **Dark-Canvas Chrome:** Defaults to Emerald's **Dark** surface polarity for both the CSD `HeaderBar` and the viewport backdrop so image colors and contrast are judged accurately without bright glare (respecting system accent color for focus rings and suggested controls).
- **Geometry & Persistence:**
  - **Minimum size:** `480 × 360 pt`.
  - **Default size (first launch):** `900 × 620 pt` (matching elementary OS direct-viewer proportions; scaled via Porygon's Q16.16 Retina factor).
  - **Persistence:** On clean window close, persists `window_width`, `window_height`, `window_maximized`, and `checkerboard_default` under `[viewer]` in `/settings/desktop.toml` (or per-app viewer preferences when `system_settings` is granted; otherwise falls back cleanly to defaults without error). Fullscreen state is never persisted across launches—closing from fullscreen saves the prior normal/maximized geometry.
- **Window Title & HeaderBar Readout:**
  - **Empty state:** Title `"Image Viewer"`, subtitle empty.
  - **Loaded image:** Primary title shows `<filename>` (e.g., `sunset.png` or `icon.vex`); compact secondary badge/subtitle shows `<format> · <W> × <H> · <zoom%>` (e.g., `PNG · 1920 × 1080 · 48%`, or `VEX v1 · 128 × 128 · 100%`). When viewing a `.app` bundle icon, displays `<BundleName>.app — icon.vex`.
  - **Tooltip / Accessibility Title:** `<filename> (<parent_folder>) — Image Viewer` (matching upstream `DirectWindow.update_title` format).
  - **Error state:** Primary title shows `<filename>` (or `"Image Viewer"` if path is missing); badge shows `"Unable to Open"`.
- **Closing the Window:**
  - `Ctrl+Q`, `Ctrl+W`, or CSD Close (`×`) closes the window immediately.
  - **Clean-room `Escape` rule:** Unlike upstream `DirectWindow.key_press_event` (where `Escape` abruptly closes the entire window even outside fullscreen), `Escape` in `ImageViewer.app` follows forgiving HIG priority:
    1. If a popover/menu or dialog is open → close it.
    2. Else if in **Fullscreen** mode → exit Fullscreen back to normal window.
    3. Else if zoomed > Fit → snap zoom back to **Fit to Window** (`Ctrl+0`).
    4. Else → no-op (never unexpectedly kills the window).

### 2.4 Sibling Directory Enumeration & External File Changes

- **Sibling Discovery:** Whenever a valid file `F` in directory `D` is opened:
  1. `F` is decoded and displayed immediately (zero waiting for directory scan).
  2. Directory `D` is enumerated **non-recursively** (top-level entries only, matching upstream `DirectPhotoSourceCollection`).
  3. Hidden dotfiles (leading `.`) are skipped unless `F` itself is a dotfile.
  4. Entries are filtered by supported extensions (case-insensitive `.png`, `.vex`, `.vexb`).
  5. Siblings are ordered deterministically using **natural filename collation** (case-insensitive alphabetical with numeric run comparison, e.g., `img2.png` before `img10.png`, matching upstream `collate_key_for_filename()`).
  6. The current index `i` (1-based) and total count `N` update live in the navigation state (`i / N`).
- **External Deletion / Modification:**
  - If the user navigates to a sibling file that was deleted or modified since enumeration, the viewer attempts to reload it on demand. If the file no longer exists, it removes the missing entry from the in-memory sibling list or shows the inline Missing File error state with working Previous/Next buttons to move to surviving siblings.
  - Pressing **`F5` / `Ctrl+Shift+R`** *(wait — avoid shortcut clash with Rotate CCW! Use **`F5`** for Reload)* reloads the current file from disk and re-scans its parent directory (especially useful while editing a `.vex` in `Code.app`).

---

## 3. Canvas Interaction & Navigation

### 3.1 Image Decoding, Rasterization & Viewport Centering

- **Raster PNGs (`.png`):**
  - Decoded via `std/gfx/png.asm` into linear-light premultiplied RGBA buffers (IEC 61966-2-1 sRGB-to-linear conversion in `user/lib/gfx/color.asm`).
  - Respects PNG `pHYs` metadata only as informational properties; display scaling uses exact pixel dimensions (`W × H`).
  - **Downscaling (zoom < 100%):** High-quality bilinear/box filtering in linear light (fast nearest-neighbor fallback permitted only during live interactive window resize, followed immediately by a high-quality repaint on resize settle, matching upstream `SinglePhotoPage.internal_repaint` + `on_resize_finished`).
  - **Upscaling (zoom > 100%):** Bilinear smoothing up to `200%`; crisp nearest-neighbor pixel-grid rendering at `>= 400%` (or selectable crisp pixel inspection) so pixel art and icons remain sharp when inspected closely.
- **Native Vector Graphics (`.vex` / `.vexb`):**
  - Parsed and validated strictly against `docs/spec/13-vex-vector-format.md` (`vex 1` header, `canvas W H`, bounded resources, Q32.16 coordinates, linear-light analytic rasterizer).
  - **Resolution-Independent Zoom:** Because VEX is vector-authoritative, every static zoom change re-rasterizes the VEX command list directly at `round(canvas_w * zoom_factor * display_scale) × round(canvas_h * zoom_factor * display_scale)` (clamped to the viewport clip rectangle when zoomed beyond viewport size so memory remains strictly bounded!). During continuous slider drag or rapid wheel zoom, a fast preview blit of the last cached raster MAY be shown until the pointer settles (`~60 ms`), then replaced with the crisp re-rasterized vector tile.
  - **Atomicity:** Per VEX v1 spec, rendering occurs into a staging surface; partial or failed renders are never published.
- **Viewport Centering:** Whenever the scaled image width is less than the viewport width, it is centered horizontally; whenever scaled height is less than viewport height, it is centered vertically.

### 3.2 Zoom State Machine & Mathematical Model

`ImageViewer.app` adopts upstream `ZoomState`'s smooth exponential interpolation model with clean-room extensions for vector assets and small images:

- **Effective Dimensions:** Let `(W, H)` be the image's active oriented dimensions (swapped when rotated `90°` or `270°`), and `(V_w, V_h)` be the canvas viewport dimensions in logical points (multiplied by display Retina factor for physical rendering).
- **Named Zoom Modes:**
  1. **`Fit to Window` (Default on open / image switch):**
     - Computes `fit_scale = min(V_w / W, V_h / H)`.
     - **Raster PNG rule (matching upstream `ZoomState.compute_zoom_factors`):** `min_factor = min(fit_scale, 1.0)`. Large images shrink proportionally to fit inside the viewport with zero clipping; small raster images (e.g., a `64 × 64` icon PNG) display at `100%` (`1.0`) centered in the viewport rather than blowing up into blurry blocks.
     - **Vector VEX rule (clean-room enhancement):** Because `.vex` graphics are infinitely crisp and typically authored at compact icon sizes (`16×16` to `128×128`), `Fit to Window` scales `.vex` up cleanly to a comfortable presentation size (up to `min(fit_scale, 4.0)` or viewport fit with `32 pt` breathing margin) while keeping `100% Actual Size` (`Ctrl+1`) available at one click/keystroke for true `1:1` icon inspection.
     - While in `Fit` mode, resizing the window dynamically recomputes `fit_scale` and keeps the image fitted automatically.
  2. **`100% Actual Size` (`Ctrl+1`, `/` / `KP_Divide`):**
     - Sets `zoom_factor = 1.0` (1 image pixel = 1 logical point, or 1:1 physical pixel at `1×` scale; for `.vex`, renders at exact declared `canvas W × H` logical points at full Retina DPI).
     - Preserves the current viewport center ratio (clamped to image bounds).
  3. **`200%` Quick Zoom (`Ctrl+2`):**
     - Snaps directly to `zoom_factor = 2.0` (useful for HiDPI / icon pixel verification; replaces upstream's `Ctrl+2` which misleadingly bound `"Zoom200"` to `max_factor = 1000%`!).
- **Zoom Bounds:**
  - **Minimum zoom:** `min(fit_scale, 0.10)` (never below `10%`, and `Fit` is the canonical floor of the zoom slider when `fit_scale <= 1.0`).
  - **Maximum zoom:** `10.0` (`1000%`, matching upstream `ZoomState.max_factor = 10.0`). For `.vex` vectors, viewport-clipped rasterization allows crisp `1000%` inspection without allocating giant offscreen surfaces.
- **Exponential Interpolation & Step Progression:**
  - Matching upstream `ZoomState`, the zoom slider parameter `t ∈ [0.0, 1.0]` maps exponentially:
    ```
    zoom_factor(t) = min_factor × (max_factor / min_factor)^t
    ```
    giving perceptually uniform zoom speed across the entire range.
  - **Discrete Step Zoom (`Zoom In +` / `Zoom Out −`):**
    - Clicking `+` / `−` or pressing `Ctrl++` / `Ctrl+-` steps along clean perceptual stops (`10%, 15%, 25%, 33%, 50%, 67%, 75%, 100%, 125%, 150%, 200%, 300%, 400%, 600%, 800%, 1000%`), always snapping through `Fit` and `100%` so the user never gets stuck on awkward fractions like `98%` or `103%`.
    - Holding down the toolbar `+` or `−` button repeats steps after a short hold delay (matching upstream `SliderAssembly`).
  - **Sensitivity:**
    - `Zoom In` disables when `zoom_factor >= max_factor` (`1000%`) or no image is loaded.
    - `Zoom Out` disables when `zoom_factor <= min_factor` or no image is loaded.
    - `Fit to Window` is enabled whenever an image is loaded (and shows active/checked visual state when currently in `Fit` mode).
    - `100% Actual Size` is enabled whenever an image is loaded (and shows active/checked state when `zoom_factor == 1.0`).

### 3.3 Pointer-Anchored Mouse-Wheel & Trackpad Zoom

- **`Ctrl + Scroll Up / Down`** (and trackpad pinch-to-zoom where supported by Porygon input):
  - Zooms in/out smoothly **anchored at the pointer cursor** (exact upstream `EditingHostPage.zoom_about_event_cursor_point` algorithm):
    1. Clamp pointer coordinate `(x, y)` to the active image's on-screen viewing rectangle.
    2. Compute the unscaled image pixel `P_iso` currently directly under the cursor.
    3. Compute the new `zoom_factor` (standard wheel notch = `1` step / `Δt = 0.10`; holding **`Ctrl + Alt + Scroll`** uses fine precision `Δt = 0.02`, matching upstream `ZOOM_INCREMENT_SIZE`).
    4. Reposition `viewport_center` so `P_iso` maps back to the exact same screen coordinate `(x, y)`, then clamp `viewport_center` within zoomed image bounds.
    5. Sync the toolbar zoom slider & percentage readout without firing feedback loops.
- **Unmodified Scroll Wheel (No `Ctrl`):**
  - When **zoomed > Fit** (image overflows viewport): vertical scroll pans vertically; `Shift + Scroll` (or horizontal scroll wheel/two-finger horizontal swipe) pans horizontally.
  - When **at Fit** (image fits completely inside viewport): unmodified scroll does **not** accidentally jump images on touchpads (preventing runaway folder skipping); users navigate explicitly via arrow keys, toolbar buttons, or horizontal swipe gestures.

### 3.4 Click-Drag Panning

- **Precondition:** Panning is active **if and only if** the zoomed image overflows the viewport on at least one axis:
  `zoomed_width > viewport_width OR zoomed_height > viewport_height`.
- **Cursor Feedback:**
  - Hovering over the canvas when panning is possible displays the **open-hand / move cursor** (`grab` / `fleur`).
  - Pressing primary mouse button (`Button 1`) starts an interactive pan, switching to the **closed-hand cursor** (`grabbing`), capturing pointer motion, and suspending fullscreen cursor auto-hide.
  - When the entire image fits inside the viewport, the cursor remains the standard default arrow (`default`), and clicking does not start a pan.
- **Drag Physics & Clamping:**
  - Pointer displacement `(Δx, Δy)` shifts `viewport_center` inversely: `center' = (center.x - Δx, center.y - Δy)` (1:1 direct manipulation — the grabbed pixel stays glued to the pointer).
  - `viewport_center` is strictly clamped on each axis:
    - If `zoomed_w > viewport_w`: `center.x ∈ [viewport_w / 2, zoomed_w - viewport_w / 2]`.
    - Else: `center.x = zoomed_w / 2` (remains centered; horizontal drag has zero wobble).
    - Analogously for Y.
  - Releasing `Button 1` commits the final `viewport_center`, triggers a crisp high-quality repaint (and full-resolution VEX tile rasterization if applicable), and restores fullscreen cursor auto-hide.
- **Double-Click on Canvas:**
  - Double-clicking with `Button 1` toggles **Fullscreen** mode (matching upstream `DirectPhotoPage.on_double_click`), preserving the active image and closing any open popover.

### 3.5 Folder Navigation (Previous / Next)

- **Triggers:**
  - Keyboard: `Left` / `BackSpace` / `Page_Up` (Previous), `Right` / `Space` / `Page_Down` (Next), `Home` (First image in folder), `End` (Last image in folder).
  - Pointer: HeaderBar / floating overlay toolbar **Previous** (`go-previous-symbolic`) and **Next** (`go-next-symbolic`) buttons.
  - **Zoomed-in arrow key rule:** When zoomed > Fit, plain `Left`/`Right`/`Up`/`Down` pan the viewport by `10%` of the viewport dimension (or `48 pt` minimum), while `Page_Up` / `Page_Down` (and toolbar Previous/Next buttons) always switch images—OR `Alt+Left`/`Alt+Right` switch images even while zoomed. When at `Fit` (default), `Left`/`Right`/`Space`/`BackSpace` switch images immediately. *(Documented explicitly in §6 Keyboard Shortcuts.)*
- **Boundary & Wrap Behavior:**
  - Folder list is linear `[1 .. N]` sorted by natural filename collation.
  - **No silent wrap-around by default** at endpoints: on image `1`, `Previous` is disabled; on image `N`, `Next` is disabled (preventing disorienting infinite loops in large folders).
  - When `N <= 1`, both `Previous` and `Next` buttons are disabled (`sensitive = false`).
- **Rapid Key-Repeat Debounce & Cancellation:**
  - Holding an arrow key throttles image switches to at most once every `150–200 ms` (matching upstream `SinglePhotoPage`'s `200 ms` gate) and immediately cancels any in-flight decode of the superseded image so navigation stays snappy with zero backlog.
- **State Reset on Switch:**
  - Switching to another image resets zoom to **`Fit to Window`**, resets transient view rotation/flip to identity (`0°`, unflipped), preserves the user's **Checkerboard** toggle preference and **Fullscreen** state, and updates the window title, HeaderBar badge, and Properties popover live.

### 3.6 Non-Destructive Orientation Transforms (Rotate & Flip)

- **Supported View Transforms:**
  - **Rotate Clockwise (`+90°`):** `Ctrl+R`, `]`, or toolbar Rotate Right button (`object-rotate-right-symbolic`).
  - **Rotate Counter-Clockwise (`−90°`):** `Ctrl+Shift+R`, `[`, or `Ctrl+Click` on Rotate button (matching upstream `EditingHostPage.on_ctrl_pressed` alternate-icon affordance).
  - **Flip Horizontal:** `H` or toolbar/menu Flip Horizontal (`object-flip-horizontal-symbolic`).
  - **Flip Vertical:** `V` (or `Shift+H`, or `Ctrl+Click` on Flip button).
  - **Reset View Transform:** `Ctrl+Shift+0` or menu item (enabled only when orientation != identity).
- **Non-Destructive Guarantee:**
  - Transforms alter only the **in-memory display matrix** of the active viewer session (composed in `D4` dihedral group: 4 rotations × 2 flip states = 8 canonical orientations).
  - Source `.png` and `.vex` files on disk are **never** silently overwritten.
  - Dimensions shown in the HeaderBar and Properties popover reflect the rotated aspect (`W × H` swaps on `90°`/`270°` with an optional orientation tag such as `90° CW`), and `Fit to Window` immediately recomputes to fit the newly oriented bounding box cleanly.
  - **Clipboard & Wallpaper consistency:** `Copy Image` (`Ctrl+C`) copies the pixels **as currently viewed** (including active rotation/flip); `"Set as Desktop Wallpaper"` always uses the original `.png` file on disk (displaying a brief note if rotated, or warning that wallpaper uses original file orientation).

### 3.7 Fullscreen Presentation Mode (`F11`)

Matching upstream `FullScreenWindow` with clean-room Emerald polish:
- **Entering Fullscreen:** Triggered via `F11`, double-clicking the canvas, or HeaderBar Fullscreen button (`view-fullscreen-symbolic`).
  - Records the current normal/maximized window geometry before expanding to fill the active display monitor borderlessly (via Porygon fullscreen surface state).
  - Hides the standard CSD HeaderBar; fills the entire screen with pure dark canvas (`#000000` or `@canvas-fullscreen-bg`) behind the image.
  - Recomputes `Fit` scaling to full monitor dimensions if currently in `Fit` mode; preserves active zoom/pan if zoomed in.
- **Floating Auto-Hide Overlay Toolbar:**
  - Centered near the bottom edge (`12 pt` bottom margin), frosted dark pill styling with rounded corners.
  - Controls: `Previous`, `Next`, vertical separator, `Zoom Out`, `Fit`, `100%`, `Zoom In` (with live `%` readout), vertical separator, `Rotate`, `Properties`, `Checkerboard`, vertical separator, **Pin Toolbar** toggle (`view-pin-symbolic`), and **Leave Fullscreen** (`view-restore-symbolic`).
  - **Reveal & Auto-Dismissal (exact upstream timing):**
    - Reveals briefly upon entering fullscreen as a discoverability cue, and whenever the pointer moves.
    - Checked every `500 ms`; automatically crossfades out after **`2 seconds`** of inactivity **unless**:
      - The pointer is currently over the floating toolbar, OR
      - The **Pin Toolbar** toggle is active, OR
      - The Properties popover is currently open.
- **Cursor Auto-Hide:**
  - Over the fullscreen canvas, the pointer cursor automatically hides after **`2 seconds`** of stillness and reappears immediately on any pointer motion.
  - Cursor hiding is suspended while panning (`Button 1` held), hovering the overlay toolbar, or interacting with a popover.
- **Exiting Fullscreen:**
  - `F11`, `Escape`, double-clicking the canvas, or clicking **Leave Fullscreen** restores the prior window geometry, HeaderBar, and active image (including any navigation performed while in fullscreen).

---

## 4. Image Metadata, Properties Popover & Transparency Controls

### 4.1 Always-Visible Compact Readout (HeaderBar / Status Area)

When an image is loaded, the HeaderBar displays minimal, glanceable metadata without cluttering the canvas:
- **Title:** `<filename>` (middle-ellipsized if long; full path in tooltip).
- **Compact Metadata Pill / Subtitle:** `<Format> · <W> × <H> · <Zoom%>` (e.g., `PNG · 1920 × 1080 · Fit (45%)` or `VEX v1 · 128 × 128 · 200%`).
- **Folder Counter (when `N > 1`):** `3 / 14` beside the Previous/Next controls so the user always knows their place in the folder.

### 4.2 Image Properties Popover (`Ctrl+I`)

Triggered by the HeaderBar **Info / Properties** button (`dialog-information-symbolic`) or `Ctrl+I`. Presented as a non-modal floating Milotic popover anchored to the Info button (dismisses on outside click or `Escape`; updates live if the user navigates with Previous/Next while it is open).

#### Fields Displayed

| Section | Field | PNG (`.png`) Value | VEX v1 (`.vex` / `.vexb`) Value |
| :--- | :--- | :--- | :--- |
| **File** | **Name** | Basename (e.g., `wallpaper-day.png`) | Basename (e.g., `icon.vex`, or `Calculator.app / icon.vex`) |
| | **Location** | Parent directory path (middle-ellipsized, selectable/copyable) | Parent directory path |
| | **File Size** | Human-readable + exact bytes (e.g., `1.42 MiB (1,488,920 bytes)`) | Human-readable + exact bytes (e.g., `1.8 KiB (1,842 bytes)`) |
| | **Format** | `PNG` (with color type & bit depth, e.g., `PNG (RGBA, 8-bit)`) | `VEX v1 (Text)` or `VEX v1 (Binary)` |
| **Geometry** | **Dimensions** | Exact pixel dimensions `<W> × <H> px` + aspect ratio (e.g., `1920 × 1080 px (16:9)`) | Declared canvas `<W> × <H>` + rendered physical size at current zoom/DPI |
| | **Transparency** | `Yes (Alpha Channel)` or `No (Opaque)` | `Transparent Canvas` (plus `Symbolic Tintable` if `current` paint is used) |
| | **Vector Summary** | *(omitted)* | Primitive / operation count, gradient count, line count (for `.vex` text) |
| **View** | **Zoom** | Current percentage & mode (e.g., `47% (Fit)` or `100% (Actual Size)`) | Current percentage & mode (e.g., `400% (Vector Crisp)`) |
| | **Orientation** | Shown only if transformed in viewer (e.g., `Rotated 90° CW`, `Flipped H`) | Shown only if transformed in viewer |
| **Backdrop** | **Transparency Grid** | Toggle switch: **`Show Transparency Checkerboard`** (`T`) | Toggle switch: **`Show Transparency Checkerboard`** (`T`) |
| | **Symbolic Tint** *(VEX only)* | *(omitted)* | Shown only when the `.vex` uses `current` paint: segmented selector `Light` / `Dark` / `Accent` to preview symbolic icon tinting live |

### 4.3 Transparency Checkerboard Backdrop (`T`)

- **Behavior:** Toggles a crisp `8 × 8 pt` alternating neutral checkerboard pattern (`#2A2A2A` / `#383838` in dark canvas mode) drawn strictly behind the image's bounding rectangle (never bleeding into the surrounding window gutter, so the image's exact boundary remains unmistakable).
- **Default Policy:**
  - **Opaque PNGs** (RGB / grayscale without `tRNS`/alpha): checkerboard is visually inert; toggle remains available (or subtle indicator notes image is opaque).
  - **Transparent PNGs & VEX v1 graphics:** Defaults to **off** (clean dark canvas) or **on** based on the user's persisted `checkerboard_default` preference; pressing **`T`** or flipping the toggle in the Properties popover / toolbar switches immediately with a damage-only redraw.

---

## 5. Actions, Integrations & Error Handling

### 5.1 `"Set as Desktop Wallpaper"`

- **Availability:**
  - **Enabled** only when:
    1. A valid **raster `.png`** image is currently loaded (not empty, not error state, not `.vex`/`.vexb`), AND
    2. `ImageViewer.app` holds the `system_settings` capability grant (declared in `app.toml`).
  - **Disabled states (with plain-English tooltips):**
    - Viewing a `.vex` / `.vexb`: disabled — tooltip `"Desktop wallpapers must be PNG images"`.
    - Missing `system_settings` permission: hidden or disabled — tooltip `"Requires system settings permission"`.
    - Empty / Error state: disabled.
- **Execution Flow:**
  1. Validates the active `.png` file is still readable and passes PNG header verification.
  2. Copies/registers the image into `/wallpapers/` if it is not already located inside `/wallpapers/` (avoiding overwrite collisions via unique suffixing, matching Klink's wallpaper import behavior), or references it directly if already in `/wallpapers/`.
  3. Updates the wallpaper path in `/settings/desktop.toml` atomically (preserving existing picture fill mode such as `Zoom` unless currently set to `Solid Color`, in which case it switches to `Zoom`).
  4. Broadcasts the settings change live so **Porygon**, **Wingull** (panel translucency recalculation), and **Klink** reflect the new wallpaper immediately.
  5. Displays a non-blocking Milotic **Toast** at the bottom-center of the canvas:
     - Text: `"Desktop wallpaper updated"`
     - Action button: **`Undo`** (restores the previous `/settings/desktop.toml` wallpaper entry if clicked before toast dismissal — forgiving HIG!).

### 5.2 Clipboard & App Handoff Actions

| Action | Trigger | Availability | Behavior |
| :--- | :--- | :--- | :--- |
| **Copy Image** | `Ctrl+C` or Action menu → *Copy Image* | Any loaded `.png` or `.vex`/`.vexb` | Places the currently rendered image (reflecting any active viewer rotation/flip; for `.vex`, rasterized at `100%` or current Retina resolution, plus UTF-8 text source when copying `.vex`) onto Emerald's clipboard and shows brief toast `"Image copied"`. |
| **Copy Metadata / Path** | `Ctrl+Shift+C` or Properties popover button | Any loaded file | Copies a clean plain-text summary (filename, path, format, dimensions, file size) to the clipboard and shows toast `"Image details copied"`. |
| **Open in Code** | `Ctrl+E` or HeaderBar / Action menu → *Open in Code* | Visible & enabled **only for `.vex` text files** (including when a `.vex` fails syntax validation!) | Launches `/apps/Code.app` with the active `.vex` file path so the user can edit the `vex 1` vector source directly. Also offers `F5` reload in `ImageViewer.app` to refresh after saving in Code. |
| **Show in Files** | `Ctrl+Shift+F` or Action menu → *Show in Files* | Any loaded or errored file with a valid parent path | Launches `/apps/Files.app` navigated to the file's parent directory with the file pre-selected (matching upstream `Show in Files`). |

### 5.3 Error States & Recovery

`ImageViewer.app` **never crashes, panics, or shows a blank black canvas** on bad input. Every failure renders a centered, plain-English **Alert / Error View** inside the canvas with a symbolic icon (`image-missing-symbolic` or `dialog-error-symbolic`), bold headline, concise explanation, and concrete recovery actions:

| Failure Condition | Headline | Secondary Detail | Recovery Actions |
| :--- | :--- | :--- | :--- |
| **File Not Found** | `"File Not Found"` | `"<path> does not exist or was moved."` | `Open Another Image…` (`Ctrl+O`); `Previous` / `Next` if sibling list has other files |
| **Permission Denied / Unscoped Path** | `"Cannot Access File"` | `"ImageViewer does not have permission to read <filename>."` | `Open Another Image…` (`Ctrl+O`) |
| **Directory Passed (Non-`.app`)** | `"Folder Selected"` | `"<name> is a folder, not an image file."` | If folder contains supported images: automatically opens the **first** image in that folder! If folder has zero supported images: shows `"No Supported Images in Folder"` + `Open Another Image…` |
| **Unsupported File Format** | `"Unsupported Image Format"` | `"<filename> is not a supported PNG or VEX v1 file."` | `Open Another Image…` (`Ctrl+O`), `Show in Files` |
| **Corrupted / Truncated PNG** | `"Unable to Decode PNG"` | `"<filename> appears damaged or truncated (<specific decoder reason>)."` | `Open Another Image…`, `Retry` (`F5`), `Previous` / `Next` |
| **Invalid VEX v1 Syntax / Limit Exceeded** | `"Invalid VEX v1 Graphic"` | `"<filename> could not be rendered: <line number / validation error, e.g., missing 'vex 1' header or out-of-domain coordinate>."` | **`Open in Code`** (`Ctrl+E`, primary suggested action to fix the syntax!), `Reload` (`F5`), `Open Another Image…` |
| **Empty / Zero-Byte File** | `"Empty File"` | `"<filename> contains no image data (0 bytes)."` | `Open Another Image…`, `Open in Code` (if `.vex`) |

- **Resource-Safety Gate:** Images exceeding safe decoded memory bounds (e.g., decompression bombs or dimensions exceeding the `Job` memory budget) are rejected cleanly during header validation before pixel allocation, displaying `"Image Too Large to Open"` with exact declared dimensions rather than triggering OOM termination.

---

## 6. HeaderBar, Action Menu & Context Menu Organization

### 6.1 CSD HeaderBar Layout

| Region | Controls (Left-to-Right in LTR) |
| :--- | :--- |
| **Start (Left)** | Window Close (`×`), `Open…` button (`document-open-symbolic`), Navigation pill group (`Previous` `‹` \| `Next` `›`, plus subtle `i / N` counter when `N > 1`) |
| **Center** | Window Title (`<filename>`) + compact metadata subtitle (`PNG · 1920 × 1080 · 48%`) |
| **End (Right)** | Zoom pill (`−` \| `Fit` / `%` \| `+` or `100%`), `Properties` (`dialog-information-symbolic`), `Action Menu` (`open-menu-symbolic`), Window Maximize (`□`) |

*(Compact-width responsiveness: below `680 pt` window width, secondary zoom buttons collapse cleanly into the Action Menu / bottom bar while preserving `Open`, `Prev/Next`, title, `Properties`, and `Menu`.)*

### 6.2 Action Menu & Canvas Right-Click Context Menu

- **Action Menu (`open-menu-symbolic` popover):**
  1. `Open Image…` (`Ctrl+O`)
  2. *Separator*
  3. `Zoom to Fit` (`Ctrl+0`), `Actual Size (100%)` (`Ctrl+1`), `Zoom to 200%` (`Ctrl+2`), `Fullscreen` (`F11`)
  4. *Separator*
  5. `Rotate Right` (`Ctrl+R`), `Rotate Left` (`Ctrl+Shift+R`), `Flip Horizontally` (`H`), `Flip Vertically` (`V`), `Reset Orientation` *(shown when transformed)*
  6. *Separator*
  7. `Show Transparency Grid` (`T`, checkable toggle)
  8. `Image Properties` (`Ctrl+I`)
  9. *Separator*
  10. `Copy Image` (`Ctrl+C`), `Copy Image Details` (`Ctrl+Shift+C`)
  11. `Set as Desktop Wallpaper` *(enabled for `.png` with `system_settings`)*
  12. `Open in Code` (`Ctrl+E`) *(shown for `.vex`)*
  13. `Show in Files` (`Ctrl+Shift+F`)
- **Canvas Right-Click Context Menu:**
  - Concise subset tailored to direct manipulation: `Zoom to Fit`, `Actual Size (100%)`, `Fullscreen` \| `Rotate Right`, `Rotate Left`, `Flip Horizontally` \| `Show Transparency Grid` \| `Copy Image`, `Set as Desktop Wallpaper` *(when `.png`)*, `Open in Code` *(when `.vex`)*, `Show in Files`, `Image Properties`.
  - In Fullscreen mode, omits external-window-spawning actions (`Show in Files`, `Open in Code`) or exits fullscreen cleanly before invoking them.

---

## 7. Complete Keyboard Shortcuts Table

All shortcuts are active whenever the canvas has focus (default on launch and after dismissing any popover/dialog) and are suppressed while typing inside the File Chooser text entry.

| Category | Action | Primary Shortcut | Alternate Shortcut(s) | Notes |
| :--- | :--- | :--- | :--- | :--- |
| **File** | Open Image… | `Ctrl+O` | — | Opens Milotic File Chooser |
| | Reload Current Image & Folder | `F5` | — | Re-reads file from disk (great for live `.vex` editing) |
| | Close Window | `Ctrl+W` | `Ctrl+Q` | Closes active `ImageViewer.app` window |
| **Navigation** | Previous Image in Folder | `Left` *(when at Fit)* | `Page_Up`, `BackSpace`, `Alt+Left` | Disabled on first image or when `N <= 1` |
| | Next Image in Folder | `Right` *(when at Fit)* | `Page_Down`, `Space`, `Alt+Right` | Disabled on last image or when `N <= 1` |
| | First Image in Folder | `Home` | — | Jumps to index `1` |
| | Last Image in Folder | `End` | — | Jumps to index `N` |
| **Zoom** | Zoom In | `Ctrl++` | `Ctrl+=`, `+`, `=`, `KP_Add`, `Ctrl+Scroll Up` | Steps up through perceptual zoom stops; `Ctrl+Scroll` anchors at cursor |
| | Zoom Out | `Ctrl+-` | `-`, `KP_Subtract`, `Ctrl+Scroll Down` | Steps down through perceptual zoom stops; `Ctrl+Scroll` anchors at cursor |
| | Fine Zoom (Pointer-Anchored) | `Ctrl+Alt+Scroll` | — | `5×` finer zoom increments (`Δt = 0.02`) |
| | Fit to Window | `Ctrl+0` | `0`, `*`, `KP_Multiply`, `Escape` *(when zoomed)* | Resets pan and re-enables dynamic window-fit |
| | Actual Size (`100%`) | `Ctrl+1` | `1`, `/`, `KP_Divide` | `1:1` pixel / VEX logical canvas size |
| | Zoom to `200%` | `Ctrl+2` | `2` | Quick HiDPI / icon detail inspection |
| **Panning** | Pan Zoomed Image | `Click + Drag` | `Left`/`Right`/`Up`/`Down` *(when zoomed > Fit)*, `Scroll` / `Shift+Scroll` | Active only when zoomed image exceeds viewport |
| **Transforms** | Rotate Clockwise (`+90°`) | `Ctrl+R` | `]` | Non-destructive in-viewer rotation |
| | Rotate Counter-Clockwise (`−90°`) | `Ctrl+Shift+R` | `[` | Non-destructive in-viewer rotation |
| | Flip Horizontally | `H` | — | Non-destructive in-viewer mirror |
| | Flip Vertically | `V` | `Shift+H` | Non-destructive in-viewer vertical flip |
| | Reset Orientation | `Ctrl+Shift+0` | — | Restores `0°` unflipped view |
| **View & Info** | Toggle Fullscreen | `F11` | Double-click canvas | `Escape` also exits Fullscreen |
| | Toggle Image Properties Popover | `Ctrl+I` | `I` | Shows dimensions, format, size, zoom, backdrop |
| | Toggle Transparency Checkerboard | `T` | — | Toggles checkerboard behind transparent images |
| | Dismiss Popover / Exit Fullscreen / Fit | `Escape` | — | Hierarchical forgiving escape (never quits app) |
| **Actions** | Copy Image to Clipboard | `Ctrl+C` | — | Copies rendered view (including orientation) |
| | Copy Image Details / Path | `Ctrl+Shift+C` | — | Copies plain-text metadata summary |
| | Open `.vex` in `Code.app` | `Ctrl+E` | — | Enabled only for `.vex` text files |
| | Show in `Files.app` | `Ctrl+Shift+F` | — | Opens parent folder with file selected |
| | Set as Desktop Wallpaper | — *(Menu / Toolbar)* | — | Enabled for `.png` when `system_settings` is granted; shows Undo toast |

---

## 8. Behavioral Invariants & Verification Checklist

An implementation of `ImageViewer.app` satisfies this specification when all of the following hold:

1. **Zero-Crash Standalone & Error Handling:** Launching with no arguments opens the Empty/Welcome state; launching with a missing, unsupported, truncated PNG, or syntax-invalid `.vex` renders a clear inline error state with working recovery actions (including `Open in Code` for invalid `.vex`) and never crashes or panics.
2. **Dual Format Fidelity:** Renders both `.png` (including alpha transparency and 12-bit linear-light compositing) and `.vex` / `.vexb` (authoritative VEX v1, including `.app` bundle `icon.vex` inspection) with crisp live vector re-rasterization at any zoom level up to `1000%`.
3. **Accurate Zoom & Pan:** `Fit`, `100%`, `200%`, `+`, `−`, and pointer-anchored `Ctrl+Scroll` stay within `[min_zoom, 1000%]`; click-drag panning engages only when zoomed > Fit and strictly clamps edges to the viewport without overscroll void.
4. **Reliable Folder Navigation:** Opening any file discovers supported siblings non-recursively in natural filename order, updates `i / N`, resets zoom/orientation on switch, disables endpoints cleanly, and throttles rapid key-repeat without stale decode flicker.
5. **Non-Destructive Transforms:** Rotating (`Ctrl+R`, `Ctrl+Shift+R`) and flipping (`H`, `V`) never modify disk files, update displayed dimensions and Fit bounds accurately, and reset cleanly on image switch.
6. **Fullscreen Polish:** `F11` / double-click enters borderless fullscreen with an auto-hiding (`2 s`) pinnable bottom overlay toolbar and `2 s` cursor auto-hide; `Escape` / `F11` cleanly restores prior window geometry.
7. **Live Properties & Checkerboard:** Properties popover (`Ctrl+I`) accurately reports filename, path, format, exact pixel/canvas dimensions, file size, zoom percentage, and checkerboard toggle (`T`) with immediate live updates across navigation and zoom changes.
8. **Safe Wallpaper & App Integration:** `"Set as Desktop Wallpaper"` works for `.png` (updating `/settings/desktop.toml` live with an `Undo` toast) and disables cleanly for `.vex` or missing permissions; `"Open in Code"` (`Ctrl+E`) hands `.vex` source directly to `Code.app`; `"Show in Files"` (`Ctrl+Shift+F`) reveals the file in `Files.app`.
9. **Resource & Capability Discipline:** Idles at `0%` CPU (Port-blocked event loop), performs damage-only redraws, operates strictly within Slots 3–6 + declared `app.toml` permissions (`storage_folder`, optional `system_settings`), and maintains full process isolation per open viewer window.
