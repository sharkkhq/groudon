# Monitor (`Monitor.app`) — Idiomatic Ruby / Emerald Implementation Plan

> **Status:** Ready for Implementation  
> **Target Component:** `user/apps/monitor/{app.toml,view.uiml,style.css,main.lua}` → `/apps/Monitor.app`  
> **Optional Shared Enabler:** `user/lib/milotic/{layout.hydro,render.hydro}` (minimal `<split-pane>` collapse + `<progress-bar>` tint support)  
> **Normative References:** `AGENTS.md`, `docs/spec/15-milotic-uiml-and-css.md`, `docs/apps/monitor/functionality-spec.md`, `docs/apps/monitor/design-spec.md`, `user/milotic/runner_core.hydro`

---

## 1. Architectural Alignment & Explicit Refusal Boundary

`Monitor.app` runs as an independently isolated **Kahlua 5.5** application (`1 MiB` isolated heap, fuel-metered callbacks, own `Proc` / `VmSpace` / `Job` / handle table) hosted on the shared read-only `milotic.exe` runner.

### Authorized Native Host Surface (Zero New Syscalls Required)
All telemetry, discovery, and UI interactions bind strictly to existing `user/milotic/runner_core.hydro` / `user/milotic/milotic.asm` natives:
- **Hardware & Appearance Telemetry:** `ui_sys_info()` (`cores`, `ram_mib`, `arch`, `version`, `summary`, `theme`, `accent`, `scale_q16`) + live `on_appearance_changed(theme, accent, scale_q16)` push callback.
- **Real GFS Copy-on-Write Storage & App Discovery:** `fs_volume_info()` (`files`, `dirs`, `used_bytes`, `used_blocks`, `block_bytes`) + recursive bounded `ui_list_dir(path)` (`{ name, is_dir, size, is_app }`).
- **Session App Execution & Shell UX:** `ui_launch_app(path)`, `ui_show_menu(x, y, items, cb)`, `ui_show_dialog(spec)`, `ui_show_toast(msg)`, `ui_clipboard_copy(text)`, `ui_focus(id_or_nil)`, `ui_scroll_to(id, y)`, `ui_close()`.
- **Tree Mutation:** `ui_set_text`, `ui_set_value`, `ui_set_checked`, `ui_set_icon`, `ui_set_disabled`, `ui_set_tooltip`, `ui_add_class`, `ui_remove_class`, `ui_set_active`, `ui_clear`, `ui_add`.
- **Capability Footprint (`app.toml`):** Strictly unchanged least-privilege grants — Slots 0–6 (`Proc`, `VmSpace`, `Job`, `H_APP_WINDOW`, `H_APP_FONTS` RO, `H_APP_ICONS` RO, `H_APP_BUNDLE` RO) plus declared `permissions = ["system_settings", "storage_folder"]`.

### Explicit Refusals (What We Will Never Implement)
1. **No Linux/POSIX/systemd cruft:** Zero `/proc` parsing, zero `systemd-journald` **Logs** tab, zero `lm-sensors`, zero D-Bus / Wingpanel daemon coupling, zero `UID` / `SIGTERM` / `fork()` assumptions.
2. **No fabricated telemetry (Honesty Invariant):** Zero synthetic CPU `%`, zero fake RAM usage percentages, zero dummy sparkline sine waves, zero invented PIDs. Every numeric value comes directly from `RubySysPage` (`ui_sys_info()`), real GFS metadata (`fs_volume_info()` + `ui_list_dir()`), or discovered `/apps/*.app` bundles.
3. **No Spec 15 browser creep:** Zero new UIML tags outside the 24 finite tags, zero CSS properties outside the 26 allowlisted properties (no `font-variant-numeric`, no `@media`, no `:nth-child()`, no descendant selectors).

---

## 2. Delta Analysis vs. Current `user/apps/monitor/`

| Area | Current Implementation (`user/apps/monitor/`) | Target Implementation (Pantheon 1:1 + Ruby Native) |
| :--- | :--- | :--- |
| **Window Geometry** | `760 × 520` (`min 620 × 420`) | **`800 × 640`** (`min 640 × 460`, `id="monitor-window"`) |
| **HeaderBar** | 3 tabs (`Resources\|Applications\|System`), labeled `Refresh` button, no search, no menu | **2-mode Pantheon HeaderBar**: start-packed `<search-field>` (visible in `Processes` only, `Ctrl+F`), centered `<mode-buttons>` (`Processes\|System`), trailing flat `view-refresh-symbolic` (`F5`) + `open-menu-symbolic` (`F10`) menu |
| **Processes / Apps View** | Single-column unsearchable card stack with no sorting, no selection, and no inspector | **`<split-pane>` workspace**: sortable 3-column table (`Name`, `Runtime`, `Capabilities`) with `24pt` VEX icons + live search + zebra rows + clickable selection feeding a **`300pt` Inspector Drawer** (`48pt` icon, identifier, isolation model, exact capability pills, bundle size, pinned `.suggested` `Launch` bar) + bottom **`30pt` summary statusbar** with `Info` (`Ctrl+I`) toggle |
| **System / Resources View** | Split redundantly across Tab 1 (`Resources`) and Tab 3 (`System`) with no per-directory GFS breakdown | **Single cohesive 2-column Pantheon card grid**: **Processor**, **Memory**, **GFS Copy-on-Write Storage** (color-coded Orange/Aqua capacity bar, exact used/free blocks, `/apps`·`/home`·`/settings` breakdown), and **Kernel & Desktop Stack** (6 core layers + green security invariant badges) |
| **Theming & Numerics** | Static `@accent-bg` security pills; proportional Inter numbers | Full **Light/Dark WCAG AA (`>= 4.5:1`)** via Milotic dynamic tokens + `.theme-dark` class synced in `on_appearance_changed`; tabular alignment via `font-family: mono` (Roboto Mono) |
| **Keyboard Shortcuts** | Only `f5`, `r`, `1`, `2`, `3` | Full matrix: `1`/`2` (`Ctrl+1`/`Ctrl+2`), `Ctrl+F`, `Ctrl+I`, `F5`/`Ctrl+R`, `F10`, `Up`/`Down`/`Home`/`End`, `Enter`, `Esc`, `Ctrl+Q` |

---

## 3. Minimal Shared Milotic Enablers (`user/lib/milotic/`)

Inspection of `user/lib/milotic/{layout.hydro,render.hydro}` revealed two tiny, general-purpose improvements (~12 lines total) needed to deliver exact Pantheon fidelity without hacks:

1. **Collapsible `<split-pane>` child (`user/lib/milotic/layout.hydro` + `render.hydro`):**
   - Currently `arrange_split_pane` always allocates `split` to child 0 and `iw - split - 1` to child 1 even when child 1 has `.hidden` (`display: none`), and `render.hydro` unconditionally draws the 1px vertical divider.
   - **Fix:** In `arrange_split_pane` (row & column modes), if `c1 >= 0` and `types.node_const(tree, c1).style.display == types.DISPLAY_NONE`, call `assign_rect(tree, c0, ix, iy, iw, ih)` and `hide_subtree(tree, c1)` and return. In `render.hydro` (`Tag.SplitPane`), skip drawing the 1px divider if either child has `DISPLAY_NONE`.
   - **Result:** Toggling `.hidden` on `#inspector-pane` via `Ctrl+I` or the statusbar `Info` button expands the process table to full `800pt` cleanly and restores the `300pt` drawer on re-open.
2. **Color-coded `<progress-bar>` fill tint (`user/lib/milotic/render.hydro`, lines 1293–1306):**
   - Currently `Tag.ProgressBar` hardcodes `accent300` → `accent500` for its fill bar.
   - **Fix (optional 6-line refinement):** If `st.bg_top != 0` on a `ProgressBar` node, use `st.bg_top` / `st.bg_bottom` for the progress fill gradient (e.g., Orange `#D95B16` → `#F37329` Light / `#F37329` → `#FFA154` Dark on `.gfs-bar-orange`, switching to Aqua `@accent-300` → `@accent-500` or default when unset). If `st.bg_top == 0`, keep existing `accent300` → `accent500` Aqua default unchanged.

*(Note: Zero changes to `user/milotic/runner_core.hydro`, `user/milotic/milotic.asm`, or kernel syscalls are required.)*

---

## 4. Detailed Component Design

### 4.1 Window Chrome & 2-Mode HeaderBar (`view.uiml`)

```xml
<window id="monitor-window" title="System Monitor" width="800" height="640" min-width="640" min-height="460">
    <header-bar>
        <search-field id="proc-search" slot="start" class="header-search"
                      value="" placeholder="Search apps or capabilities..."
                      on-input="on_search_input" on-submit="on_search_submit"/>
        <mode-buttons id="mon-tabs" slot="center" items="Processes|System"
                      selected="0" on-change="on_tab_change"/>
        <button id="btn-refresh" slot="end" class="flat tool-btn"
                icon="view-refresh-symbolic" tooltip="Refresh Telemetry (F5)"
                on-click="on_refresh"/>
        <button id="btn-menu" slot="end" class="flat tool-btn"
                icon="open-menu-symbolic" tooltip="Monitor Menu (F10)"
                on-click="on_open_menu"/>
    </header-bar>
```

- **Start Search Field (`#proc-search`):** `width: 210pt`, `height: 28pt`. Visible when `Processes` (`idx == 0`) is active; receives `.hidden` immediately when switching to `System` (`idx == 1`). Query string persists in Lua state across tab switches and clears on `Esc`.
- **Center `<mode-buttons>` (`#mon-tabs`):** Strictly **`Processes|System`**. Selecting `0` activates `view-processes`, removes `.hidden` from `#proc-search` and `#proc-statusbar`; selecting `1` activates `view-system` and hides both cleanly.
- **Trailing Menu (`#btn-menu` → `ui_show_menu(9999, 44, items, "on_menu_action")`):**
  - `Refresh Telemetry` (`view-refresh-symbolic`, accel `F5`)
  - `Toggle Inspector Drawer` (`pane-hide-symbolic` / `pane-show-symbolic`, accel `Ctrl+I`)
  - Separator (`"-"`)
  - `Sort by Name` / `Sort by Runtime` / `Sort by Capabilities`
  - Separator (`"-"`)
  - `Copy System Summary` (`edit-copy-symbolic` / `dialog-information-symbolic` → `ui_clipboard_copy`)
  - `About System Monitor` (`dialog-information-symbolic` → `ui_show_dialog` summarizing Ruby OS & W^X posture)

### 4.2 View 1: Processes / Applications (`#view-processes`)

Wrapped in a vertical `<box id="view-processes" class="proc-page">`:

1. **`<split-pane id="proc-split" position="500">` (`grow: 1`):**
   - **Leading Pane (`#proc-table-pane`, `grow: 1`, `background: @view-bg`):**
     - **Sticky `28pt` Column Header Strip (`.table-header`):**
       - `<button id="sort-name" class="flat col-hdr col-name" on-click="on_sort_name">Name ▲</button>` (`grow: 1`)
       - `<button id="sort-runtime" class="flat col-hdr col-runtime" on-click="on_sort_runtime">Runtime</button>` (`width: 112pt`)
       - `<button id="sort-caps" class="flat col-hdr col-caps" on-click="on_sort_caps">Capabilities</button>` (`width: 128pt`)
       - Active sort button carries `.sort-active` (`color: @text-primary`, `font-weight: semibold`) with `▲` (asc) or `▼` (desc). Default: `Name` ascending.
     - **Scrollable Table Viewport (`<scroll-view id="proc-scroll" class="view">`):**
       - **Empty Search State (`#proc-empty`, `.hidden` by default):** Centered `48pt` `edit-find-symbolic` + `"No Matching Applications"` (`15pt` SemiBold) + `"No bundles match your search query."` (`caption`) + `<button on-click="on_clear_search">Clear Search</button>`.
       - **Row List (`<list-box id="proc-list" class="proc-list"/>`):** Dynamically populated via `ui_clear` + `ui_add` with fixed-height `44pt` rows (`.proc-row.row-even` / `.proc-row.row-odd`, plus `.row-selected` on active row; clicking fires `on_select_row`, double-clicking fires `on_launch_row`, right-clicking fires `on_row_context_menu`):
         - **Col 1 (`Name`, `grow: 1`):** `24pt` VEX icon (`icons.vpk`) + vertical stack of friendly bundle title (`13pt` SemiBold, e.g., `Files`, `Terminal`, `System Monitor`) and dim subtext (`11pt` monospace, e.g., `/apps/Files.app · 18 KiB`).
         - **Col 2 (`Runtime`, `112pt`):** Compact runtime pill (`Kahlua 5.5` or `Native EXE1`).
         - **Col 3 (`Capabilities`, `128pt`):** Monospace-aligned count & posture summary (`Least Priv` / `1 extra cap` / `2 extra caps`, with full list in tooltip and Inspector Drawer).
   - **Trailing Pane — `300pt` Inspector Drawer (`#inspector-pane`, `background: @sidebar-bg`):**
     - **Scrollable Body (`<scroll-view id="inspector-scroll" class="inspector-scroll">`):**
       - **Header Row:** `48pt` VEX icon (`#insp-icon`) + title (`#insp-name`, `16pt` Bold) + monospace path (`#insp-path`, `11pt` `@text-secondary`).
       - **Identity Pills (`wrap: wrap`, `gap: 6pt`):**
         - `IDENTIFIER` (`#insp-id`, e.g., `ruby.files`, monospace)
         - `RUNTIME` (`#insp-runtime`, `Kahlua 5.5` / `Native EXE1`)
         - `BUNDLE SIZE` (`#insp-size`, tabular IEC bytes from `ui_list_dir("/apps")` or `Launcher` if unmounted)
       - **1pt Separator**
       - **Isolation Model Block:** `ISOLATION MODEL` micro-heading + concise plain-English summary (`#insp-isolation`, e.g., `"Independent Proc, VmSpace, Job quota & 1 MiB Kahlua heap; shares only immutable RO milotic.exe code pages (0 RWX)."`).
       - **1pt Separator**
       - **Granted Capabilities Section:** `GRANTED CAPABILITIES` micro-heading + `#insp-caps-list` container populated with clean pill rows:
         - Baseline Slots 3–6 pills (`H_APP_WINDOW`, `H_APP_FONTS (RO)`, `H_APP_ICONS (RO)`, `H_APP_BUNDLE (RO)`) styled neutrally.
         - Declared optional `app.toml` capability pills (`system_settings`, `storage_folder`, `console_stream`) styled with `.cap-pill-extra` (`@accent-bg` / `@accent-text`), or a single verified green pill `Least Privilege (Zero Extra Grants)` when `permissions = []`.
     - **Pinned Bottom Action Bar (`.inspector-footer`, `border-top: 1pt @border-subtle`, `padding: 10pt 12pt`):**
       - `<button id="btn-copy-path" class="compact-btn" on-click="on_copy_selected_path">Copy Path</button>`
       - `<button id="btn-launch-selected" class="suggested launch-btn" icon="system-run-symbolic" on-click="on_launch_selected">Launch</button>`

2. **Bottom `30pt` Summary Statusbar (`#proc-statusbar`, `height: 30pt`, visible only in `Processes` view):**
   - **Start Telemetry Strip (`gap: 14pt`, monospace tabular numbers, 100% real data):**
     - `computer-symbolic` (`14pt`) + `<label id="sb-cpu" class="sb-val mono-num">4 Cores · x86_64</label>`
     - `applications-system-symbolic` (`14pt`) + `<label id="sb-ram" class="sb-val mono-num">256 MiB</label>`
     - `drive-harddisk-symbolic` (`14pt`) + `<label id="sb-gfs" class="sb-val mono-num">GFS 0.0%</label>`
     - `application-x-executable-symbolic` (`14pt`) + `<label id="sb-apps" class="sb-val mono-num">9 Apps</label>`
   - **End Drawer Toggle:**
     - `<button id="btn-toggle-info" class="flat info-toggle-btn" icon="pane-hide-symbolic" tooltip="Show or Hide Inspector Drawer (Ctrl+I)" on-click="on_toggle_inspector">Info</button>` (switches icon between `pane-hide-symbolic` and `pane-show-symbolic`, adds `.info-active` when open).

### 4.3 View 2: System / Resources (`#view-system`)

Inside `<scroll-view id="view-system">` → `<box class="sys-content">` → `<grid columns="2" gap="12" class="sys-grid">`:

1. **Card 1 — Processor (Top-Left):**
   - Header: `computer-symbolic` (`20pt`) + `Processor` (`14pt` SemiBold) + subtitle `Job-Fair SMP Scheduler` + trailing arch badge (`#cpu-arch-badge`: `x86_64` / `aarch64`).
   - Hero readout: `#cpu-cores-val` (`22pt` Bold `mono-num`, e.g., `4 Cores`) + caption `Online SMP CPUs`.
   - 2×2 Metadata Tiles (`.meta-tile`):
     - `ARCHITECTURE` (`#cpu-arch-val`)
     - `IDLE POSTURE` (`Port-Blocked · 0%`)
     - `DISPLAY SCALE` (`#cpu-scale-val`, Q16.16 live `1.0x`–`3.0x`)
     - `SCHEDULER` (`Job-Fair SMP`)
   - Footer caption `#cpu-summary` (`Live RubySysPage • ...`).

2. **Card 2 — Memory (Top-Right):**
   - Header: `applications-system-symbolic` (`20pt`) + `Memory` (`14pt` SemiBold) + subtitle `Strict W^X VmSpace Paging` + trailing badge `#ram-badge` (`256 MiB`).
   - Hero readout: `#ram-val` (`22pt` Bold `mono-num`, e.g., `256 MiB`) + caption `#ram-frames-lbl` (`65,536 × 4 KiB frames`, tabular).
   - 2×2 Metadata Tiles (`.meta-tile`):
     - `PAGE SECURITY` (`0 RWX Pages`)
     - `ISOLATION` (`Per-App VmSpace`)
     - `SHARED CODE` (`RO milotic.exe`)
     - `ADMISSION` (`Zero Overcommit`)
   - Footer caption `#ram-summary`.

3. **Card 3 — GFS Copy-on-Write Storage (Bottom-Left):**
   - Header: `drive-harddisk-symbolic` (`20pt`) + `GFS Storage` (`14pt` SemiBold) + subtitle `#gfs-subtitle` (`Scanned / · /apps · /home · /settings`) + trailing badge `#gfs-blocks-badge` (`4 KiB Blocks`).
   - Capacity header row: `#gfs-usage-text` (`<bytes> across <N> blocks`) + right-aligned tabular `#gfs-pct-text` (`12.4% of 16 MiB`).
   - **Color-Coded Capacity Bar:** `<progress-bar id="gfs-bar" class="gfs-bar-orange" fraction="0.05"/>` (renders Orange capacity fill with §3.2 enabler, or clean Aqua accent fallback; exact `0..1000` permille value via `ui_set_value`).
   - 3-column Structural Stats Grid (`.stat-tile`):
     - `FILES` (`#gfs-files-val`, `mono-num`)
     - `DIRECTORIES` (`#gfs-dirs-val`, `mono-num`)
     - `USED / FREE BLKS` (`#gfs-blocks-val`, `mono-num`, e.g., `512 / 3584`)
   - **Per-Directory Breakdown List (`#gfs-dir-breakdown`):** Computed in the same single recursive BFS `ui_list_dir` pass (zero extra syscalls) by attributing every visited file to its top-level root (`/apps`, `/home`, `/settings`, and `/` or `/.trash` when non-empty). Displays compact rows (`folder-symbolic` `14pt` + directory name + right-aligned monospace `<files> files · <bytes>`).

4. **Card 4 — Kernel & Desktop Stack (Bottom-Right):**
   - Header: `<vector src="icon.vex" width="28" height="28"/>` + `Kernel & Desktop Stack` (`14pt` SemiBold) + `#sys-banner-line` (`Ruby OS 0.1.0`) + trailing `#os-ver-badge`.
   - Compact 6-row architecture reference (`.stack-row`, `1pt @border-subtle` dividers):
     - **Ruby Kernel** — `Monolithic Kyogre .asm (<= 30K LOC)` · badge `L0–L5 DAG`
     - **`overseer`** — `PID 1 hardware & capability supervisor` · badge `PID 1`
     - **Porygon** — `Pure-CSD compositor, 2-credit pacing` · badge `Kyogre .asm`
     - **Milotic** — `Spec 15 UIML (24 tags) & CSS (26 props)` · badge `Hydro`
     - **Kahlua 5.5** — `Fuel-metered Lua 5.5, 1 MiB app heap` · badge `Isolated`
     - **VEX v1** — `12-bit linear-light vector & VPK2 icons` · badge `Linear-Light`
   - **Verified Green Security Invariant Badges (`.sec-badge-row`, wrapped):**
     - `object-select-symbolic` (`14pt`) + `0 RWX Pages`
     - `object-select-symbolic` (`14pt`) + `Stack <= 12 KiB`
     - `object-select-symbolic` (`14pt`) + `Zero Ambient Root`
     - `object-select-symbolic` (`14pt`) + `Isolated Per-App Jobs`

---

## 5. Verified Icon Map, Light/Dark WCAG AA Tokens & Keyboard Matrix

### 5.1 Verified `icons.vpk` Inventory (Zero Missing Icons)
Every icon referenced in `view.uiml` and `main.lua` is verified present in `assets/emerald/icons/{SOURCES.txt,aliases.toml}`:
- **HeaderBar & Controls:** `view-refresh-symbolic`, `open-menu-symbolic`, `edit-find-symbolic`, `pane-hide-symbolic`, `pane-show-symbolic`, `system-run-symbolic`, `dialog-information-symbolic` (`info-symbolic`).
- **System Cards & Statusbar:** `computer-symbolic`, `applications-system-symbolic` (`preferences-system-symbolic`), `drive-harddisk-symbolic`, `application-x-executable-symbolic`, `folder-symbolic`, `object-select-symbolic` (`emblem-ok-symbolic`), `security-high-symbolic`, plus Monitor's bundled `icon.vex`.
- **App Bundle Row Icons (`24pt` table / `48pt` inspector):** `accessories-calculator`, `utilities-terminal`, `accessories-text-editor`, `system-file-manager`, `preferences-system`, `multimedia-photo-viewer`, `utilities-system-monitor`, `applications-development`, `preferences-desktop`, fallback `application-x-executable`.

### 5.2 Light/Dark Theme Contrast & Tabular Numerics (`style.css`)
- **Dynamic Milotic Tokens Only:** Surfaces use `@window-bg`, `@view-bg`, `@sidebar-bg`, `@header-bg-top`, `@header-bg-bottom`, `@border-subtle`, `@border-strong`, `@inner-highlight`, `@hover-tint`, `@active-tint`, `@shadow-subtle`, `@text-primary`, `@text-secondary`, `@accent-500`, `@accent-bg`, `@accent-text`, `@accent-border`.
- **Semantic Green & Orange WCAG AA Pairing:** Because Spec 15 forbids `@media`, `main.lua` listens to `on_appearance_changed(theme, accent, scale_q16)` (and checks `ui_sys_info().theme` on startup) to toggle `.theme-dark` on `#monitor-window`:
  - **Green Security Pills (`.sec-pill`):**
    - Light: `background: rgba(58, 145, 4, 0.14)`, `border: 1pt rgba(58, 145, 4, 0.36)`, `color: #206B00` (`6.5:1` on `#FFFFFF`).
    - Dark (`.sec-pill-dark` / toggled class on pill nodes): `background: rgba(155, 219, 77, 0.20)`, `border: 1pt rgba(155, 219, 77, 0.45)`, `color: #D1FF82` (`11.8:1` on `#272727`).
  - **Orange GFS Capacity Bar (`.gfs-bar-orange`):** Light `#D95B16` → `#F37329` (`3.7:1` UI contrast) / Dark `#F37329` → `#FFA154` (`8.1:1` UI contrast), defaulting seamlessly to Aqua `@accent-300` → `@accent-500` if unstyled.
  - **Selected Table Row (`.proc-row.row-selected`):** Uses `@accent-bg` + `border: 1pt @accent-border` + `@accent-text` (already guaranteed `>= 4.5:1` across all 8 Aqua accents including Yellow in both Light and Dark modes by `css.hydro`!).
- **Tabular Numerics (Spec 15 Compliant):** `.mono-num { font-family: mono; text-align: end; }` ensures fixed-width digit columns for cores, MiB, frames, block counts, directory sizes, and percentages without adding any non-Spec-15 CSS property.

### 5.3 Keyboard Shortcuts & Focus Precedence (`main.lua`)
Milotic consumes printable keys while `#proc-search` has focus and forwards shortcuts + navigation via `on_key(key, mods)` (`MOD_SHIFT = 1`, `MOD_CTRL = 4`, `MOD_ALT = 8`):

| Shortcut | Behavior |
| :--- | :--- |
| **`1`** / **`Ctrl+1`** | Switch to **`Processes`** view (`mon-tabs` = `0`, show `#proc-search` & `#proc-statusbar`). |
| **`2`** / **`Ctrl+2`** | Switch to **`System`** view (`mon-tabs` = `1`, hide `#proc-search` & `#proc-statusbar`). |
| **`Ctrl+F`** | Switch to `Processes` if on `System`, then call `ui_focus("proc-search")`. |
| **`Ctrl+I`** | Toggle `300pt` Inspector Drawer visibility (`.hidden` on `#inspector-pane`, sync `Info` button icon/state). |
| **`F5`** / **`Ctrl+R`** | Full telemetry + GFS + `/apps` refresh, preserving current search filter & selected app; show `"Telemetry refreshed"` toast. |
| **`F10`** | Open Monitor Menu (`ui_show_menu`). |
| **`Up` / `Down` / `Home` / `End`** | Move selected row in `Processes` table and update Inspector Drawer immediately. |
| **`Enter`** | Launch currently selected `.app` bundle when in `Processes` view (outside search input). |
| **`Esc`** | 1) If search query is non-empty, clear query (`ui_set_value("proc-search", "")`), re-render full table, and `ui_focus(nil)`; 2) Else if Inspector Drawer is open, collapse it cleanly. |
| **`Ctrl+Q`** | Cleanly exit via `ui_close()`. |

---

## 6. Controller Architecture & Implementation Sequence

### Step-by-Step Build Order
1. **Step 1 — Minimal Milotic Shared Enablers (`user/lib/milotic/`):**
   - Update `layout.hydro` (`arrange_split_pane`) and `render.hydro` (`Tag.SplitPane`) to collapse cleanly when child 1 has `DISPLAY_NONE`.
   - Optionally add 6-line `st.bg_top` fill override on `Tag.ProgressBar` in `render.hydro` for the Orange GFS storage bar.
   - Rebuild Milotic `.asm` artifacts via Hydro compiler and verify `x86_64` + `aarch64`.
2. **Step 2 — App Catalog & Metadata Registry (`user/apps/monitor/main.lua`):**
   - Maintain a clean metadata table for known Emerald `/apps/*.app` bundles (`identifier`, `display_name`, `runtime_label`, `isolation_desc`, `extra_caps`, `icon`) enriched at runtime by live `ui_list_dir("/apps")` file sizes and discovery of any user-dropped third-party `.app` bundles (defaulting gracefully to `Kahlua 5.5`, `ruby.app.<slug>`, `Least Privilege`).
   - Add deterministic single-pass BFS GFS scanner that computes both volume totals (`files`, `dirs`, `used_blocks`, `free_blocks`) and per-root breakdowns (`/apps`, `/home`, `/settings`, `/`, `/.trash`).
   - Add pure Lua sorting (`name`, `runtime`, `caps`, asc/desc), case-insensitive substring filtering, stable selection tracking by bundle key, and Inspector Drawer population.
3. **Step 3 — Declarative Markup (`user/apps/monitor/view.uiml`):**
   - Implement the `800×640` window, 2-mode HeaderBar (`Processes|System`, start `<search-field>`, trailing `view-refresh-symbolic` + `open-menu-symbolic`), `<split-pane>` table + `300pt` Inspector Drawer, `30pt` statusbar, and 2-column System card grid.
   - Keep live node count well below `runner_core.hydro`'s `NODE_CAP = 1024` (~180 static nodes + ~9–32 rows × 7 nodes = `< 420` total nodes).
4. **Step 4 — Scoped Pantheon Stylesheet (`user/apps/monitor/style.css`):**
   - Implement strict Spec 15 CSS rules (zero descendant combinators, zero `:nth-child()`, <= 120 rules well under `RULE_CAP = 1024`) covering zebra rows, inspector drawer typography/pills, `30pt` statusbar, 2-column System cards, Orange capacity bar, green security pills (Light + Dark classes), and `.mono-num` tabular alignment.
5. **Step 5 — Wire Interactive Events & Keyboard Shortcuts (`user/apps/monitor/main.lua`):**
   - Wire `on_tab_change`, `on_search_input`, `on_search_submit`, `on_clear_search`, `on_sort_name`/`runtime`/`caps`, `on_select_row`, `on_launch_row`, `on_launch_selected`, `on_row_context_menu`, `on_toggle_inspector`, `on_open_menu`, `on_menu_action`, `on_appearance_changed`, and `on_key`.
6. **Step 6 — Execute Validation Checklist & Multi-Repo Commit.**

*(Future Tier 1/2 Readiness: When `port_timer` periodic ticks and kernel `SYSINFO_*` / `proc_list()` bindings land in `milotic.exe`, the exact same 2-mode HeaderBar, `<split-pane>` table, `300pt` Inspector Drawer, `30pt` statusbar, and 2-column System cards accept live CPU/Memory rows and sparkline `<canvas>` strips with zero layout redesign.)*

---

## 7. Step 6 Validation Checklist

Every item below MUST be executed and verified green before marking the milestone complete:

### A. Build, Contracts & Dual-Arch Gates
- [ ] `make check` passes cleanly (`G0`–`G5` kernel gates: `<= 30,000 LOC`, `stack_max <= 12 KiB`, `0` RWX pages, acyclic `L0`–`L5` DAG).
- [ ] `make all` succeeds cleanly for **both `x86_64` and `aarch64`** (including `milotic.exe`, `Monitor.app` GRD1 bundle packing, and disk image generation).
- [ ] Zero UIML parse errors or Spec 15 CSS diagnostics at load time (`runner.diag` clean; live nodes `< 1024`, compiled rules `< 1024`).
- [ ] `user/apps/monitor/app.toml` retains minimal least-privilege grants (`permissions = ["system_settings", "storage_folder"]`) with zero ambient root.

### B. Functional & Interactive Verification (QEMU / Desktop Session)
- [ ] **2-Mode HeaderBar:** Launches on `Processes` tab at `800×640`; start `<search-field>` is visible on `Processes` and hidden cleanly on `System`; trailing `view-refresh-symbolic` and `open-menu-symbolic` buttons work.
- [ ] **Live Search (`Ctrl+F`):** Typing filters rows live across name, runtime, and capabilities; non-matching query renders the centered `"No Matching Applications"` empty state with working `Clear Search` button; `Esc` clears search and blurs focus.
- [ ] **Sortable Table:** Clicking `Name`, `Runtime`, and `Capabilities` headers sorts ascending/descending with visible `▲`/`▼` indicator while preserving the selected bundle.
- [ ] **300pt Inspector Drawer & `Info` Toggle (`Ctrl+I`):** Clicking any row populates the `48pt` icon, bundle identifier, runtime isolation description, exact capability pills (Slots 3–6 + optional `app.toml` grants), and real bundle byte size; clicking `.suggested` `Launch` spawns the `.app` and shows a toast; pressing `Ctrl+I` or clicking statusbar `Info` collapses the drawer cleanly so the table spans 100% width and restores it cleanly on second press.
- [ ] **Bottom `30pt` Statusbar:** Displays honest live Cores/Arch, total RAM MiB, GFS `%`, and App count on `Processes`; hides cleanly when switching to `System`.
- [ ] **System / Resources 2-Column Grid:** Renders **Processor** (cores, arch, `Port-Blocked`, live Retina scale), **Memory** (MiB, exact 4 KiB frames, `0 RWX Pages`, `Per-App VmSpace`), **GFS Storage** (Orange/Aqua capacity bar, exact used/free blocks, real `/apps` · `/home` · `/settings` byte & file breakdown), and **Kernel & Desktop Stack** (6 architecture layers + 4 green security invariant badges).
- [ ] **Menu & Refresh (`F5` / `F10`):** `F5` and HeaderBar refresh button re-query `ui_sys_info()`, `fs_volume_info()`, and `ui_list_dir()` and display `"Telemetry refreshed"`; `open-menu-symbolic` menu actions (`Refresh`, `Toggle Inspector`, `Sort`, `Copy System Summary`, `About`) all function without errors.
- [ ] **Keyboard Matrix:** `1`/`2` (ignored while typing in search), `Ctrl+1`/`Ctrl+2`, `Ctrl+F`, `Ctrl+I`, `F5`/`Ctrl+R`, `F10`, `Up`/`Down`/`Home`/`End`, `Enter`, `Esc`, and `Ctrl+Q` all behave deterministically.

### C. Visual, Accessibility & Honesty Verification
- [ ] **Light & Dark Modes + Aqua Accents:** Switch Light ↔ Dark and cycle Aqua accents in `Settings.app`; verify `on_appearance_changed` live-updates contrast (`>= 4.5:1` WCAG AA text on selected rows, green security pills, orange capacity bar, statusbar, and inspector).
- [ ] **Tabular Alignment & Geometry:** Verify all numeric columns, block counts, frame counts, and directory sizes align cleanly in monospace with zero clipping at both `800×640` default and `640×460` minimum resize, plus `:backdrop` dimming and `100%` / `150%` / `200%` live Q16.16 Retina scaling.
- [ ] **Honesty Audit:** Confirm zero fabricated CPU `%`, zero fake RAM `%`, zero Linux `/proc` or `systemd` strings anywhere in the UI or source.
- [ ] **Resource & Fuel Hygiene:** Rapid search typing, repeated `F5` refreshes, and switching tabs/selections cause zero Kahlua fuel exhaustion, zero arena overflows, and 0% idle CPU (`Port`-blocked wait loop).

### D. Multi-Repo Git Hygiene
- [ ] Commit and push submodule changes inside `user/lib/milotic` (if modified) and `user/apps/monitor` FIRST, then commit and push updated submodule pointers + `docs/apps/monitor/implementation-plan.md` in the root repository to `sharkkhq/ruby` (`origin`).
