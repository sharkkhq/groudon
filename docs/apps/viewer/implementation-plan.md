# ImageViewer (`ImageViewer.app`) — Idiomatic Ruby / Emerald Implementation Plan

**Bundle Path:** `user/apps/viewer/` → `/apps/ImageViewer.app` (`identifier = "ruby.viewer"`)  
**Runtime Stack:** Milotic UIML + Scoped CSS + Kahlua Lua 5.5 (`milotic.exe`)  
**Capabilities:** Base Slots 3–6 (`H_APP_WINDOW`, `H_APP_FONTS` RO, `H_APP_ICONS` RO, `H_APP_BUNDLE` RO) + `permissions = ["storage_folder"]` in `app.toml`  
**Normative References:** `AGENTS.md`, `docs/spec/15-milotic-uiml-and-css.md`, `docs/apps/viewer/functionality-spec.md`, `docs/apps/viewer/design-spec.md`, `user/milotic/runner_core.hydro`

---

## 1. Architectural Posture (Idiomatic Emerald, Zero Cruft)

`ImageViewer.app` is a single-document dark-studio viewer for raster **PNG** images, native **VEX v1** vectors (`.vex` / `.vexb`), and **`.app` bundle icons** (`<bundle>.app` → `icon.vex`). It deliberately refuses Shotwell/SQLite photo libraries, Exiv2 metadata databases, GStreamer/GdkPixbuf wrappers, D-Bus portals, and destructive editing suites:

- **Shared Runtime, Isolated Windows:** Hosted on the shared read-only `milotic.exe` image; each launched viewer window runs in its own isolated `Proc`, `VmSpace`, `Job` quota, Kahlua heap, and handle table.
- **Native Milotic Host Bindings Only:** Uses existing `runner_core.hydro` Kahlua bindings — `ui_load_media`, `ui_show_file_chooser`, `ui_list_dir`, `ui_show_menu`, `ui_set_active`, `ui_set_text`, `ui_set_icon`, `ui_set_disabled`, `ui_set_checked`, `ui_set_value`, `ui_add_class`, `ui_remove_class`, `ui_clipboard_copy`, `ui_launch_app`, `ui_show_toast`, and `ui_close`.
- **Strict Finite UIML & CSS Scope:** Zero new UIML tags, zero new CSS properties or combinators beyond the 24 tags and 26 properties frozen in `docs/spec/15-milotic-uiml-and-css.md`.

---

## 2. Delta Audit: Current Implementation vs. Target Spec

Comparing the current `user/apps/viewer/{app.toml,view.uiml,style.css,main.lua}` against `functionality-spec.md` and `design-spec.md` identifies seven concrete high-impact deltas:

| Area | Current Implementation (`user/apps/viewer/`) | Target Upgrade (Elementary OS 8 Direct-Viewer Parity) |
| :--- | :--- | :--- |
| **Palette & Chrome** | Blue-tinted dark slate (`#252932`/`#1D2026` HeaderBar, `#1F2228`/`#16181C` canvas, `#14161A` footer, bright blue `#64BAFF` pill); `680×520` window. | Strictly **achromatic studio dark** (`R=G=B`): `#222222` → `#1F1F1F` `40pt` HeaderBar, `#1A1A1A` canvas (never dims in `:backdrop`), `#222222` `38pt` bottom ActionBar, neutral `#A3A3A3` badge; `900×620` default (`min 540×380`). |
| **HeaderBar & Bottom ActionBar** | HeaderBar is crowded with Open + Zoom cluster + Prev/Next; bottom `.info-bar` is passive text only; no Info button or Actions menu. | Clean 3-slot HeaderBar (`document-open-symbolic` start; centered filename + `<Format> · <W>×<H> · <Zoom%>` badge; `dialog-information-symbolic` Info toggle + `open-menu-symbolic` Actions menu end) + **`38pt` Bottom ActionBar** (Prev/Next + `i / N` left; checkerboard toggle `T` + linked `− \| Fit \| 100% \| +` zoom cluster right). |
| **Transparency Backdrop** | Artwork sits inside a static rounded `#252932` padded card (`border-radius: 10pt`, `padding: 22pt`) with no transparency inspection. | Square `0pt` artboard frame (`1pt` hairline, zero edge cropping) with crisp **`8×8 pt` image-bounded transparency checkerboard** toggle (`T`) plus `Checkerboard` \| `Dark` \| `Light` selector for dark-ink `.vex` artwork. |
| **Folder Sibling Navigation** | Opening a file via `ui_show_file_chooser` appends 1 entry to a hardcoded 12-item icon demo array and wraps infinitely. | Automatic non-recursive sibling discovery via `ui_list_dir(parent_dir)` filtered to `.png`/`.vex`/`.vexb`/`.app` and sorted with **natural filename collation** (`img2 < img10`); linear `[1..N]` navigation with disabled endpoints; built-in system icon showcase kept separate as an explicit mode. |
| **Properties Inspector** | None (only 3 truncated labels in `.info-bar`). | Toggleable **`280 pt` Image Properties Inspector** (`Ctrl+I` / `I`) showing filename, path (with Copy Path), format, exact pixel/canvas dimensions, file size, zoom level, folder position, and `Checkerboard` \| `Dark` \| `Light` backdrop `<mode-buttons>`. |
| **Empty & Error States** | Boots directly into hardcoded `icon.vex`; unreadable files only flash a toast and leave stale artwork on screen. | `<stack id="stage-stack">` with three clean states: **`page-welcome`** (`No Image Open` + `Open File…` + `Browse System Icons`), **`page-canvas`** (studio viewport), and **`page-error`** (recoverable inline alert with plain-English reason, `Open File…`, `Retry`, and Prev/Next if siblings exist). |
| **Shortcuts & VEX Probing** | Only `Ctrl+O`, `Left`/`Right`, `+`/`-`, `0` (mapped to 100%), `f`. `runner_core.hydro`'s `probe_vex_dims()` only checks `viewbox` and misses VEX v1 `canvas W H`. | Full HIG shortcut set (`Ctrl+O`, `Ctrl+I`, `+`/`-`/`0` Fit/`1` 100%, `Left`/`Right`/`Home`/`End`/`Space`/`BackSpace`, `T`, `F5`, `Ctrl+Shift+C`, `Ctrl+W`/`Ctrl+Q`, forgiving `Esc`) + 15-line `canvas W H` probe fix in `runner_core.hydro`. |

---

## 3. Minimal Shared Runtime Enhancements (2 Surgical Fixes, Zero Spec Creep)

Before editing `user/apps/viewer/`, make two small, bounded improvements in Milotic (`<= 45 LOC` total) that keep `docs/spec/15-milotic-uiml-and-css.md` 100% untouched:

### 3.1 Native `8×8 pt` Checkerboard Backdrop in `user/lib/milotic/render.hydro`
- **Where:** `paint_node_chrome()` right after box background fill (using the exact same `types.has_class_hash()` mechanism already used for `.linked` at line 332).
- **Behavior:**
  - If node carries class `checkerboard-dark`: tile its interior content rect `(ix, iy, iw, ih)` with `tile_px = i32_max(4, types.gfx_scale_q16(8, sc))` alternating `#202020` and `#2A2A2A` squares via `fill_solid_rect`.
  - If node carries class `checkerboard-light`: tile with `#DFDFDF` and `#EFEFEF` squares.
- **Why this is idiomatic:** Zero CSS grammar additions, zero extra nodes per tile, pixel-exact Retina Q16.16 scaling, strictly clipped to `#artwork-frame` bounds behind transparent `.png` and `.vex` artwork.

### 3.2 VEX v1 `canvas W H` Dimension Probing in `user/milotic/runner_core.hydro`
- **Where:** `probe_vex_dims()` (lines 2364–2398).
- **Fix:** Scan the first 128 bytes for the canonical VEX v1 `canvas <w> <h>` directive (`docs/spec/13-vex-vector-format.md`) before falling back to `viewbox x y w h` and default `64 × 64`.
- **Impact:** `ui_load_media` immediately returns exact native canvas dimensions (`24×24`, `48×48`, `64×64`, `128×128`, custom artboards) for every `.vex` file on GFS and every `.app` bundle's `icon.vex`.

---

## 4. Target File-by-File Implementation Plan (`user/apps/viewer/`)

### 4.1 `user/apps/viewer/app.toml`
Keep the minimal capability manifest intact (no ambient grants):
- `identifier = "ruby.viewer"`
- `runtime = "kahlua"`, `entry = "main.lua"`, `view = "view.uiml"`, `style = "style.css"`, `icon = "icon.vex"`
- `permissions = ["storage_folder"]` (grants Slot 7 GFS `Dir` handle for `ui_show_file_chooser`, `ui_list_dir`, and `ui_load_media`).

### 4.2 `user/apps/viewer/view.uiml`
Restructure into a clean 4-part layout using strictly valid finite UIML tags (`<window>`, `<header-bar>`, `<overlay>`, `<box>`, `<stack>`, `<scroll-view>`, `<vector>`, `<icon>`, `<label>`, `<button>`, `<mode-buttons>`):

1. **`<window>`:** `title="Image Viewer" width="900" height="620" min-width="540" min-height="380" resizable="true"`.
2. **`<header-bar class="viewer-header">` (`40 pt`):**
   - `slot="start"`: `<button id="btn-open" class="viewer-icon-btn" icon="document-open-symbolic" tooltip="Open File (Ctrl+O)" on-click="on_open"/>`
   - `slot="center"`: `<box class="header-title-group">` containing `<label id="hdr-title" class="viewer-title">Image Viewer</label>` and `<label id="hdr-badge" class="viewer-badge hidden"> </label>`
   - `slot="end"`: `<box class="row tight">` containing:
     - `<button id="btn-info" class="viewer-icon-btn" icon="dialog-information-symbolic" tooltip="Image Properties (Ctrl+I)" on-click="on_toggle_info"/>`
     - `<button id="btn-menu" class="viewer-icon-btn" icon="open-menu-symbolic" tooltip="Image Actions" on-click="on_open_menu"/>`
3. **Workspace Body inside `<overlay>` → `<box class="viewer-root">`:**
   - `<box class="workspace-row">` (`direction: row; grow: 1`):
     - **`<stack id="stage-stack" active="page-welcome" class="stage-stack">` (`grow: 1`):**
       - **`page-welcome`:** Centered column (`.empty-state`) with `<icon name="multimedia-photo-viewer" size="64"/>`, `"No Image Open"` (`.empty-title`), `"Open a PNG, VEX v1 graphic, or .app icon from storage."` (`.empty-subtitle`), format chips (`PNG`, `VEX`, `.APP`), primary `<button id="btn-welcome-open" class="suggested-action" icon="document-open-symbolic" on-click="on_open">Open File…</button>`, and secondary `<button id="btn-welcome-icons" class="viewer-tool-btn" icon="image-x-generic-symbolic" on-click="on_browse_icons">Browse System Icons</button>`.
       - **`page-canvas`:** `<scroll-view id="canvas-scroll" class="viewer-canvas">` → `<box class="stage-center">` → `<box id="artwork-frame" class="artwork-frame checkerboard-dark">` hosting `<vector id="media-canvas" class="zoom-256 hidden" width="256" height="256"/>`, `<vector id="bundle-artwork" class="zoom-256 hidden" src="icon.vex" width="256" height="256"/>`, and `<icon id="pack-artwork" class="zoom-256 hidden" name="multimedia-photo-viewer" size="256"/>`.
       - **`page-error`:** Centered alert (`.empty-state`) with `<icon name="dialog-warning" size="48"/>`, `<label id="err-title" class="empty-title">Unable to Open File</label>`, `<label id="err-detail" class="empty-subtitle">The selected file could not be decoded.</label>`, and action row (`Open File…`, `Retry`, and `Previous`/`Next` buttons when siblings exist).
     - **`<box id="inspector-drawer" class="inspector-drawer hidden">` (`280 pt` fixed width):**
       - Inspector header (`"Image Properties"` + format chip `#prop-format-pill` + close icon button `window-close-symbolic`).
       - `<scroll-view class="inspector-scroll">` containing compact 2-column metadata rows (`Name`, `Location`, `Format`, `Dimensions`, `File Size`, `Zoom`, `Folder`), a **`Backdrop`** section with `<mode-buttons id="prop-backdrop" items="Checker,Dark,Light" selected="0" on-change="on_backdrop_mode"/>`, and quick actions (`Copy Path`, conditional `Open in Code`, `Show in Files`).
4. **Bottom ActionBar (`<box id="bottom-bar" class="action-bar hidden">`, `38 pt`):**
   - Left cluster: linked Prev/Next (`#btn-prev` `go-previous-symbolic`, `#btn-next` `go-next-symbolic`) + `<label id="nav-counter" class="nav-counter">1 / 1</label>`.
   - Right cluster: checkerboard toggle (`#btn-checker` `view-grid-symbolic`, tooltip `"Toggle Transparency Grid (T)"`, `on-click="on_toggle_checker"`) + vertical hairline divider + linked Zoom capsule (`#btn-zoom-out` `−`, `#btn-zoom-fit` `Fit`, `#btn-zoom-100` `100%`, `#btn-zoom-in` `+`).

### 4.3 `user/apps/viewer/style.css`
Replace the blue-tinted `#252932` theme with strictly achromatic studio tokens and crisp elementary spacing:

- **Achromatic Studio Surfaces (`R = G = B`):**
  - `header-bar.viewer-header`: `height: 40pt`, `background: linear-gradient(vertical, #222222, #1F1F1F)`, `color: #F0F0F0`, `border-bottom: 1pt rgba(0, 0, 0, 0.55)`, `inner-highlight: 1pt rgba(255, 255, 255, 0.05)`.
  - `header-bar.viewer-header:backdrop`: `background: #1E1E1E`, `color: rgba(240, 240, 240, 0.55)`, `inner-highlight: none`.
  - `.viewer-root`, `.stage-stack`, `.viewer-canvas`: flat `#1A1A1A` (never dims on `:backdrop`).
  - `.action-bar`: `height: 38pt`, `padding: 0 10pt`, `background: #222222`, `border-top: 1pt rgba(0, 0, 0, 0.55)`, `inner-highlight: 1pt rgba(255, 255, 255, 0.04)`.
  - `.inspector-drawer`: `width: 280pt`, `background: #242424`, `border-left: 1pt rgba(0, 0, 0, 0.55)`, `padding: 12pt`, `gap: 10pt`.
- **Artboard Framing & Backdrops:**
  - `.artwork-frame`: `padding: 0pt`, `border-radius: 0pt`, `border: 1pt rgba(255, 255, 255, 0.10)`, `shadow: 0pt 4pt 18pt rgba(0, 0, 0, 0.48)`.
  - `.backdrop-checker`: combines with `.checkerboard-dark` (`#202020`/`#2A2A2A` `8×8 pt` tiles painted by `render.hydro`).
  - `.backdrop-dark`: `background: #1A1A1A`.
  - `.backdrop-light`: `background: #EFEFEF`, `border: 1pt rgba(0, 0, 0, 0.16)`.
- **Controls, Badges & Active States:**
  - `.viewer-badge`: `padding: 2pt 7pt`, `border-radius: 4pt`, `background: rgba(255, 255, 255, 0.06)`, `color: #A3A3A3`, `font-size: 11pt`, `font-weight: medium`.
  - `.viewer-icon-btn` & `.viewer-tool-btn`: flat dark neutral hover (`rgba(255, 255, 255, 0.08)`), recessed active/toggled state (`.is-active`: `background: rgba(255, 255, 255, 0.15)`, `color: #FFFFFF`, `border: 1pt rgba(255, 255, 255, 0.18)`).
  - **Discrete Zoom Classes:** Expand ladder to cover smooth stepping from tiny icons to high-res media: `.zoom-32`, `.zoom-48`, `.zoom-64`, `.zoom-96`, `.zoom-128`, `.zoom-192`, `.zoom-256`, `.zoom-384`, `.zoom-512`, `.zoom-640`, `.zoom-768` (aspect-preserved inside `render.hydro` for PNGs and exact Retina Q16.16 re-rasterization for VEX v1).

### 4.4 `user/apps/viewer/main.lua`
Refactor the Kahlua 5.5 controller into clean, single-responsibility sections:

1. **State Model:**
   - `view_mode`: `"welcome"` | `"canvas"` | `"error"`
   - `source_mode`: `"folder"` (real GFS directory via `ui_list_dir`) | `"showcase"` (built-in curated elementary VEX v1 icon showcase)
   - `siblings = {}`, `sibling_idx = 0`, `current_dir = "/home"`, `last_error = { path, title, detail }`
   - `zoom_idx`, `zoom_mode` (`"fit"` | `"100"` | `"custom"`)
   - `inspector_open = false`, `backdrop_mode = 0` (`0 = Checkerboard`, `1 = Dark`, `2 = Light`)

2. **Path & Natural Collation Helpers (Pure Lua, Zero Allocations per Frame):**
   - `parent_dir_of(path)` and `basename_of(path)` and `ext_lower(name)` (returns `"png"`, `"vex"`, `"vexb"`, `"app"`, or `""`).
   - `is_supported_entry(ent, allow_hidden)`: accepts non-dir files matching `.png`, `.vex`, `.vexb`, plus `.app` bundles (`ent.is_app == true`); skips dotfiles unless the opened file starts with `.`.
   - `natural_less(a, b)`: case-insensitive split of digit vs non-digit runs so `slide2.png < slide10.png`, matching elementary's `collate_key_for_filename`.

3. **Automatic Sibling Discovery (`open_gfs_path(path)`):**
   - Attempts `ui_load_media("media-canvas", path)` **first** for instant paint or immediate inline error routing (`show_error_state(path, reason)` — never crashes or leaves stale media).
   - Computes `dir = parent_dir_of(path)` and calls `ui_list_dir(dir)`.
   - Filters supported entries, sorts with `natural_less`, builds `siblings` (`{ path, name, size, ext, is_app }`), and locates `sibling_idx` matching `path` (if `ui_list_dir` returns nil/empty or `path` is outside the 64-entry cap, inserts a 1-item list containing `path` so navigation degrades gracefully).
   - Resets zoom to `"fit"` (`compute_fit_zoom_idx(item)` — `100%` for small raster PNGs, comfortable fit size for large PNGs and crisp VEX vectors), preserves `backdrop_mode` and `inspector_open`, switches `<stack>` to `"page-canvas"`, and refreshes HeaderBar + Bottom ActionBar + Inspector.

4. **Linear Folder Navigation (`step_sibling(delta)`, `jump_sibling(idx)`):**
   - Clamps strictly to `[1, #siblings]` (no silent wrap-around); disables `#btn-prev` at `1` and `#btn-next` at `#siblings` (and both when `#siblings <= 1`).
   - If a sibling fails to decode on step (e.g., deleted or corrupted), displays `page-error` **while keeping `bottom-bar` Prev/Next enabled** so the user can step past broken files cleanly.

5. **Backdrop & Inspector Sync:**
   - `set_backdrop_mode(mode)` updates `#artwork-frame` classes (`checkerboard-dark` vs `backdrop-dark` vs `backdrop-light`), syncs `#prop-backdrop` `<mode-buttons>` via `ui_set_value`, and highlights `#btn-checker` when `mode == 0`.
   - `on_toggle_checker()` (`T` key or bottom bar button) toggles between `0` (Checkerboard) and `1` (Dark) (or returns to `0` from `2` Light).
   - `on_toggle_info()` (`Ctrl+I` / `I`) toggles `.hidden` on `#inspector-drawer` and `.is-active` on `#btn-info`, immediately hydrating all property labels (`#prop-name`, `#prop-path`, `#prop-format`, `#prop-dims`, `#prop-size`, `#prop-zoom`, `#prop-pos`) and toggling visibility of `Open in Code` (shown only when `ext == "vex"`).

6. **Actions Menu (`on_open_menu()`):**
   - Invokes `ui_show_menu(9999, 44, items, "on_menu_action")` (right-clamped below `open-menu-symbolic`, matching `Files.app` pattern) with:
     - `Open File…` (`Ctrl+O`)
     - `-`
     - `Zoom to Fit` (`0`), `Actual Size (100%)` (`1`), `Zoom In` (`+`), `Zoom Out` (`-`)
     - `-`
     - `Toggle Checkerboard` (`T`), `Image Properties` (`Ctrl+I`)
     - `-`
     - `Copy File Path` (`Ctrl+Shift+C`), `Reload File` (`F5`), `Browse System Icons`
     - `-`
     - `Open in Code` *(disabled unless `.vex`)*, `Show in Files`, `Close Window` (`Ctrl+W`)

7. **Complete Keyboard Accelerator Table (`on_key(key, mods)`):**
   Decode `shift = (m % 2) == 1`, `ctrl = (math.floor(m / 4) % 2) == 1`:
   - `Ctrl+O`: `on_open()` (starts `ui_show_file_chooser("open", current_dir, "", "on_file_chosen")`)
   - `Ctrl+I` or `i`: `on_toggle_info()`
   - `Ctrl+W` or `Ctrl+Q`: `ui_close()`
   - `Ctrl+Shift+C`: `on_copy_path()` (`ui_clipboard_copy(current.path)` + toast `"File path copied"`)
   - `+`, `=`: `on_zoom_in()`
   - `-`: `on_zoom_out()`
   - `0`, `f`: `on_zoom_fit()`
   - `1`: `on_zoom_100()`
   - `left`, `backspace`: `on_prev()`
   - `right`, `space`: `on_next()`
   - `home`: `jump_sibling(1)`
   - `end`: `jump_sibling(#siblings)`
   - `t`: `on_toggle_checker()`
   - `f5`: `on_reload()` (re-reads active file and re-scans `current_dir`)
   - `escape`: hierarchical forgiving dismiss — closes Inspector drawer if open; else resets zoom to Fit if zoomed away from Fit; never terminates window.

---

## 5. Execution Sequence

1. **Step 1 — Shared Milotic Fixes:** Add `.checkerboard-dark`/`.checkerboard-light` `8×8 pt` tile painting in `user/lib/milotic/render.hydro` and `canvas W H` parsing in `user/milotic/runner_core.hydro`; regenerate `.asm` via Hydro (`make user` / `make test-milotic`).
2. **Step 2 — Markup & Styling:** Rewrite `user/apps/viewer/view.uiml` and `user/apps/viewer/style.css` with achromatic studio chrome, 3-slot HeaderBar, `<stack>` Welcome/Canvas/Error states, `280 pt` Inspector drawer, and `38 pt` Bottom ActionBar.
3. **Step 3 — Kahlua Controller:** Implement `user/apps/viewer/main.lua` with automatic `ui_list_dir` sibling discovery, natural collation, linear Prev/Next, zoom ladder, checkerboard/backdrop sync, Inspector hydration, Actions menu, inline error recovery, and full shortcuts.
4. **Step 4 — Bundle & Build Verification:** Rebuild `ImageViewer.app` (`tools/mkapp.py`), `milotic.exe`, and full `x86_64` + `aarch64` targets.
5. **Step 5 — Interactive Desktop Verification:** Boot Emerald in QEMU (`make run-gui` / `make test-emerald`) and verify every item in Step 6.
6. **Step 6 — Validation Checklist & Multi-Repo Commit:** Run all gates below, then commit/push modified submodules (`user/lib/milotic`, `user/apps/viewer`) before updating root pointers on `sharkkhq/ruby` (`origin`).

---

## 6. Step 6 Validation Checklist

### 6.1 Build, Spec & Architecture Gates
- [ ] `make check` passes cleanly (kernel `G0`–`G5` gates intact: `<= 30,000 LOC`, `stack_max <= 12 KiB`, `0` RWX pages, acyclic `L0`–`L5` DAG).
- [ ] `make all` builds cleanly for **both `x86_64` and `aarch64`** (including `milotic.exe`, `ImageViewer.app`, initrds, and disk images).
- [ ] `make test-milotic` passes 100% of host UIML/CSS/layout/render tests.
- [ ] **Spec Compliance Audit (`docs/spec/15-milotic-uiml-and-css.md`):** `user/apps/viewer/view.uiml` uses only the 24 frozen UIML tags; `user/apps/viewer/style.css` uses only the 26 frozen CSS properties and single-compound / `>` selectors.
- [ ] **Capability Audit:** `user/apps/viewer/app.toml` declares only `permissions = ["storage_folder"]`; zero ambient filesystem or extra runtime dependencies.

### 6.2 Visual & Dark-Studio Ergonomics
- [ ] Launch `ImageViewer.app` standalone → opens cleanly in **Welcome State** (`No Image Open`, dark `#1A1A1A` canvas, `40 pt` `#222222` HeaderBar, bottom ActionBar hidden, Info button disabled).
- [ ] Unfocused window (`:backdrop`) softens HeaderBar text/icons only; `#1A1A1A` canvas and displayed artwork remain at **100% brightness/opacity**.
- [ ] HeaderBar displays `document-open-symbolic` (left), centered middle-ellipsized filename + compact neutral `<Format> · <W>×<H> · <Zoom%>` badge (center), and `dialog-information-symbolic` + `open-menu-symbolic` (right) with zero text/control collisions down to `540 × 380 pt`.
- [ ] Bottom `38 pt` ActionBar shows linked Prev/Next + `i / N` (left) and checkerboard toggle + linked `− \| Fit \| 100% \| +` zoom cluster (right).
- [ ] Transparent `.png` and `.vex` artwork renders over a crisp, image-bounded `8×8 pt` checkerboard (`#202020`/`#2A2A2A`) with square `0 pt` artboard edges and zero bleeding into surrounding `#1A1A1A` gutter.

### 6.3 Navigation, Inspector, Actions & Error Recovery
- [ ] **File Chooser + Automatic Sibling Discovery:** Press `Ctrl+O` (or click `Open File…`), open a `.png`, `.vex`, or `.app` from `/home` (or `/apps`) → image renders immediately, `ui_list_dir(parent_dir)` populates siblings in natural filename order (`img2 < img10`), and `i / N` updates accurately.
- [ ] **Folder Navigation & Endpoints:** `Left`/`Right`/`Space`/`BackSpace`/`Home`/`End` step smoothly through `[1..N]`; Prev disables at `1`, Next disables at `N`, zoom resets to Fit on switch, and backdrop/inspector state persists.
- [ ] **Zoom & Backdrop Controls:** `+`/`-`/`0` (Fit)/`1` (100%) step cleanly and update HeaderBar badge, Inspector zoom field, and disabled bounds; `T` toggles `8×8` checkerboard immediately; Inspector `<mode-buttons>` switches live among `Checker`, `Dark`, and `Light`.
- [ ] **280 pt Properties Inspector (`Ctrl+I`):** Toggles cleanly beside canvas without losing scroll/zoom state; displays exact filename, path, format (`PNG` / `VEX v1` / `.app`), exact dimensions (verified via `canvas W H` probe on non-64px `.vex` files), formatted + exact byte size, zoom %, and folder index; `Copy Path` populates clipboard and shows toast.
- [ ] **Actions Menu (`open-menu-symbolic`):** Opens anchored menu with all entries wired; `Open in Code` enables for `.vex` files; `Show in Files` launches `Files.app`; `Browse System Icons` switches cleanly to the built-in VEX showcase without corrupting GFS folder state.
- [ ] **Inline Error Recovery:** Opening a non-media/corrupted file (e.g., `.txt` or truncated file) never crashes or panics — transitions `<stack>` to `page-error` with clear plain-English cause, working `Open File…`, `Retry (F5)`, and working Prev/Next sibling escape.
- [ ] **Forgiving `Esc` & Process Discipline:** `Esc` closes Inspector first, else snaps zoom to Fit, never kills the window (`Ctrl+W`/`Ctrl+Q` closes cleanly); opening two `ImageViewer.app` instances runs two independent isolated processes; idle CPU stays at `0%` (`Port`-blocked loop).
