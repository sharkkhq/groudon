# Files.app — Idiomatic Ruby / Emerald Implementation Plan

**Target Bundle:** `user/apps/files/` → `/apps/Files.app` (`view.uiml`, `style.css`, `main.lua`, `app.toml`, `icon.vex`)  
**Runtime:** Shared read-only `milotic.exe` (isolated per-instance `Proc`, `VmSpace`, `Job`, 1 MiB Kahlua 5.5 heap)  
**Authoritative Inputs:** `docs/apps/files/functionality-spec.md`, `docs/apps/files/design-spec.md`, `docs/spec/15-milotic-uiml-and-css.md`, `AGENTS.md`, `user/milotic/runner_core.hydro`

---

## 1. Idiomatic Ruby & Emerald Architecture

> **"Userspace owns the work; the kernel owns the grants. Abstract notation, never machine behavior."**

Files.app delivers 1:1 elementary OS 8 (Pantheon) visual craft, proportions, and direct-manipulation ergonomics while remaining strictly native to Ruby and Emerald:

- **Strict Milotic Spec 15 Envelope:** Built exclusively from the **24 UIML tags** and **26 Scoped CSS properties** layered over `assets/emerald/styles/system.css` (automatic Light/Dark + 8 Aqua 5-shade accent ramps via Porygon `ConfigureEvent`).
- **Least-Privilege Capabilities:** Runs with standard graphical slots (`H_APP_WINDOW`, `H_APP_FONTS` RO, `H_APP_ICONS` RO, `H_APP_BUNDLE` RO) plus scoped `storage_folder` (`app.toml` should drop `system_settings` unless Files explicitly writes desktop wallpaper/prefs, since theme/accent/scale arrive automatically over `H_APP_WINDOW`).
- **Atomic GFS CoW Storage:** All mutations (`fs_mkdir`, `fs_rename`, `fs_delete`, `fs_copy`) commit through GFS copy-on-write transactions. Live previews use `ui_load_media` (`.png`, `.vex`, `.vexb`, and GRD1 `.app` `icon.vex`).
- **Verified `icons.vpk` Assets:** Uses only symbolic and full-color VEX v1 icons verified in `assets/emerald/icons/` (including `selection-checked`, `selection-add`, `selection-remove`, `user-trash-full-symbolic`, `pan-end-symbolic`, `pan-down-symbolic`, `go-home-symbolic`, `go-jump-symbolic`, `list-add-symbolic`, `document-open-recent-symbolic`, `edit-undo-symbolic`, `edit-redo-symbolic`, `zoom-in-symbolic`, `zoom-out-symbolic`, `zoom-original-symbolic`, `emblem-readonly-symbolic`, `folder-*-symbolic`).

### Explicit Anti-Cruft Refusal Ledger (What Files.app Refuses from Upstream Linux/GTK)

| Upstream elementary/GTK Concept | Ruby / Emerald Stance |
| :--- | :--- |
| `pkexec` / ambient root / `admin://` / POSIX `chmod`/`chown` / `rwxrwxrwx` octal matrix | **Refused.** Ruby has capability handles, not ambient root or POSIX mode bits. Properties replaces *Permissions* with a **Storage & Capabilities** tab (GFS object kind, inode/CoW revision, bundle isolation, volume usage). |
| GVfs / GIO / FUSE / `smb://`, `sftp://`, `ftp://`, `afp://`, `dav://`, `mtp://`, `gphoto2://`, `network://`, *Connect Server…* bar | **Refused.** Canonical local GFS paths (`/`, `/home`, `/apps`, `/settings`, `/.trash`) only. No fake Network section or dead Connect Server footer until a real capability-scoped network mount service exists. |
| D-Bus / Contractor `.contract` / XDG `.desktop` / MIME database / Zeitgeist `recent://` / CloudProviders / Email portal | **Refused.** `/apps/*.app` GRD1 bundles are self-contained and launched directly via `ui_launch_app`. *Open in Terminal* / *Open in Code* invoke `/apps/Terminal.app` and `/apps/Code.app` directly. |
| Browser/GTK CSS quirks (`::before`/`::after`, `:not()`, `calc()`, keyframes, custom Cairo 45° breadcrumb polygons) | **Refused.** Breadcrumb separators use `pan-end-symbolic` (`12pt`); hover/checked/focus states use Spec 15 single-compound & `>` selectors only. |
| Shared single-instance daemon (`Gtk.Application`) | **Refused.** Every Files window runs in its own isolated `Proc`/`VmSpace`/`Job` sharing only the sealed RO `milotic.exe` image. |

---

## 2. Exact Kahlua Binding Baseline (`user/milotic/runner_core.hydro`)

All core features in Phases 1–3 build cleanly on the **32 bindings already registered** in `user/milotic/milotic.asm`:

- **DOM & State:** `ui_set_text`, `ui_set_value`, `ui_set_checked`, `ui_add_class`, `ui_remove_class`, `ui_set_active`, `ui_clear`, `ui_add`, `ui_set_icon`, `ui_set_disabled`, `ui_set_tooltip`, `ui_focus`, `ui_scroll_to`, `ui_close`.
- **Overlays & Desktop:** `ui_show_toast`, `ui_show_menu` (≤ 16 items, `separator`/`disabled`/`destructive`/`accel`), `ui_show_dialog`, `ui_clipboard_copy`, `ui_clipboard_paste`, `ui_launch_app`, `ui_notify`, `ui_sys_info`, `ui_load_media`.
- **GFS CoW Storage:** `ui_list_dir` (returns `{ name, is_dir, size, is_app }`, ≤ 64 entries), `fs_mkdir`, `fs_rename`, `fs_delete`, `fs_copy`, `fs_volume_info`.
- **Keyboard Accelerators:** `on_key(key, mods)` with `SHIFT=1`, `CTRL=4`, `ALT=8`, `SUPER=16` and keys `a..z`, `0..9`, `enter`, `escape`, `backspace`, `tab`, `space`, `-`, `=`, `+`, `.`, `/`, `*`, `f1..f12`, `home`, `end`, `delete`, `up`, `down`, `left`, `right`.

---

## 3. Delta Audit: Current `user/apps/files/` vs. Specs

| Surface | Current Implementation (`view.uiml` / `style.css` / `main.lua`) | Gap vs. Design & Functionality Specs | Concrete Plan |
| :--- | :--- | :--- | :--- |
| **Window & HeaderBar** | `960×600` (`min 680×420`), `42pt` bar; Back/Forward in `.linked` bordered box; no gap after View Switcher; separate `btn-search` in `slot="end"`; `btn-path-edit` icon inside bar. | Spec: `1000×680` (`min 500×300`), `46pt` bar; flat `24pt` Back/Forward with right-click history menu; `20pt` trailing gap after View Switcher; unified LocationBar with Refresh (`view-refresh-symbolic`), Navigate (`go-jump-symbolic`), Clear (`edit-clear-symbolic`). | Update window dims & HeaderBar rhythm; make Back/Forward flat + `on-context-menu` history jump menu (≤ 10 entries); unify LocationBar action button; add `20pt` margin-end on `mode-buttons`. |
| **LocationBar** | Click-to-edit `<text-field>`, basic `<search-field>`, root crumb text `"Ruby HD"` with no icons, no crumb right-click, no `~`/`..`/Tab completion, current-dir-only search. | Spec: `30pt` recessed well, leading symbolic icons per special folder, `pan-end-symbolic` chevrons, clickable trailing empty space (`≥ 16pt`, I-beam cursor), crumb right-click (New Tab + sibling folders), `~` & `..` resolution, `Tab` dir completion, `Ctrl+Up` strip segment, non-`/` text → Search, recursive BFS search + popover. | Rebuild LocationBar with icon-bearing crumbs, trailing spacer hit zone, crumb context menu with siblings, `~`/`..`/Tab autocomplete in `main.lua`, and depth-limited BFS search results list inside `<overlay>` (with "In This Folder" & "Below This Folder" sections). |
| **AppMenu** | Flat 8-item `ui_show_menu` (New Folder, New Tab, Hidden, Sort, Refresh, Terminal). | Spec: Pantheon popover with linked Zoom (`-` / `100%` / `+`), linked Undo/Redo with dynamic tooltips, switches (*Double-click to Navigate*, *Sort Folders before Files*), checkboxes (*Hidden Files*, *File Preview*). | Implement declarative Pantheon AppMenu `<box>` card inside `<overlay>` using real `<button>`, `<switch>`, `<check-box>` (zero runner changes, full Spec 15 fidelity). |
| **TabBar** | Placed **above** `<split-pane>` (spanned over Sidebar); hidden at 1 tab; `+` on right; close `×` on right; no Closed Tabs restore; no disambiguation; no tab context menu. | Spec: `32pt` bar inside **right pane only**; leading `+` (`list-add-symbolic`); tabs with leading `12pt` `×`; trailing Closed Tabs button (`document-open-recent-symbolic`); active tab attaches seamlessly to content well; pairwise basename disambiguation; tab context menu; last-tab close resets to `/home`. | Move `tab-bar` into `#files-pane`; enforce `32pt` geometry & bottom-attached active tab; add `closed_tabs` stack (≤ 10 deduplicated) + restore menu; implement pairwise disambiguation & tab context menu (*Duplicate*, *Close Right*, *Close Other*, *Close*). |
| **Sidebar** | `196pt` split; static headings (`BOOKMARKS`, `DEVICES`); static Trash icon; separate bottom `.disk-usage-card`; no user bookmarks; no collapse. | Spec: `191pt` split (`min 96pt`); collapsible `Bookmarks` & `Storage` sections with hover-revealed `pan-down`/`pan-end` chevrons; user bookmarks (`Ctrl+D`, rename `F2`, remove); dynamic `user-trash` / `user-trash-full`; inline `3pt` disk usage bar inside `Ruby HD` row with 90%/95% thresholds & tooltip. | Make section headers clickable with `:hover` chevron opacity (`0` → `1`); add user bookmarks list + context menus; sync Trash empty/full icon; embed `3pt` `<progress-bar>` inside `place-root` row and remove `.disk-usage-card`. |
| **Icon Grid** | Fixed 5 cols, fixed `48pt` icons, single-select only, full-tile accent fill, no zoom, no selection badges, no hidden/cut opacity, no color tags. | Spec: 6 zoom levels (`48`/`64`[default]/`96`/`128`/`192`/`256pt`), dynamic columns & proportional gap, tight `5pt` filename selection pill, top-start `selection-checked`/`selection-add` badge, hidden `0.75` / cut `0.50` opacity, 10 color-tag pills, single-click folder default. | Add zoom table + CSS grid classes (`.grid-z48`..`.grid-z256`); move to multi-selection set; render top-start selection badge button + tight `.grid-label-pill`; add `.entry-hidden`, `.entry-cut`, and `.tag-*` swatch classes; honor `singleclick_select`. |
| **List View** | 3 columns (`Name`, `Size`, `Type`), `26pt` header, fixed `20pt` icon / `30pt` row, folders show `"—"`, Unicode sort arrows, hardcoded folders-first. | Spec: `28pt` header with 4 columns (**Filename**, **Size**, **Type**, **Revision/Modified**), zoomable `16..64pt` icons (`32pt` default / `40pt` row), folder child counts (`"Empty"` / `"N items"`), dotfile-last Name collation, toggleable *Sort Folders before Files*. | Add 4th column (`Revision` / `Format`, right-aligned `120pt`), list zoom classes (`.list-z16`..`.list-z64`), folder child-count cache, dotfile-last natural comparator, and `pan-up`/`pan-down` sort header icons. |
| **Miller Columns** | 3 fixed columns with header bars; `18pt` icons; identical parent/current selection tint; `64pt` inspector with 3 buttons. | Spec: Headerless multi-column horizontal flow (`240–276pt` cols, zoomable `16–48pt` icons, folder `pan-end-symbolic` chevron); vivid active vs. muted ancestor selection tint; right `DetailsColumn` with large card preview (`≤ 256pt`), 2-col metadata table, `Properties…` button; `Right`/`Left`/`Backspace` column nav. | Strip column headers; add ancestor vs. active row CSS classes; implement `Left`/`Right`/`Backspace` column drill/truncate; upgrade right pane to Design §5.3 `DetailsColumn` (togglable via AppMenu) with large `.card` media preview and clean metadata grid. |
| **File Ops, Undo & Dialogs** | Single-item prompt bar (`mkdir`/`rename`), file-only Duplicate, no Cut/Copy/Paste, no conflict dialog, no Undo/Redo, single-line string Properties dialog. | Spec: Cut/Copy/Paste/Paste-into-Folder, recursive folder copy/trash/delete, Conflict Resolution dialog, 10-step Undo/Redo stack, inline rename (stem-focused) + multi-item Bulk Rename dialog, rich 2-tab Properties dialog. | Implement in-app file clipboard + recursive GFS BFS copy/delete/trash; add 10-entry Undo/Redo stack; add declarative `<overlay>` modals for **Conflict Resolution**, **Bulk Rename** (`Keep`/`Replace`/`Modify` + prefix/suffix + live validation), and **Properties** (`General` \| `Storage & Capabilities`). |
| **Empty, Hidden & Trash States** | Permanent `24pt` bottom status bar; generic empty text; no hidden-only override; no Trash Action Bar; no not-found recovery. | Spec: Floating bottom-right `OverlayBar` pill (hidden when empty or Miller `DetailsColumn` active); Trash top Action Bar (*Restore All/Selected* + destructive *Empty the Trash/Delete Selected*); `"This folder only contains hidden files"` + `[ Show ]` button; `"This Folder Does Not Exist"` + `[ Create ]` button. | Replace docked status bar with floating status pill; add docked Trash Action Bar when in `/.trash`; detect hidden-only folders with per-folder `show_hidden_override`; add Directory-Not-Found recovery state preserving Back history. |

---

## 4. Phased Implementation Plan

### Wave 1 — Window Chrome, LocationBar, 32pt TabBar & Collapsible Sidebar
**Files touched:** `user/apps/files/view.uiml`, `user/apps/files/style.css`, `user/apps/files/main.lua`, `user/apps/files/app.toml`

1. **Window & HeaderBar (`view.uiml`, `style.css`):**
   - Set `<window width="1000" height="680" min-width="500" min-height="300">`.
   - Style `header-bar` at `height: 46pt; padding: 0pt 8pt; gap: 6pt;`.
   - Convert `#btn-back` and `#btn-forward` to flat buttons (`class="flat nav-btn"`, `on-context-menu="on_back_history_menu"` / `"on_forward_history_menu"`).
   - Add `.view-switcher { margin: 0pt 20pt 0pt 6pt; }` on `#view-switcher`.
   - Remove standalone `#btn-search` from `slot="end"`; keep `#btn-menu` (`open-menu-symbolic`) toggling the declarative AppMenu popover.
2. **Unified 3-Mode Recessed LocationBar (`view.uiml`, `style.css`, `main.lua`):**
   - `#location-bar` (`height: 30pt`, `min-width: 160pt`, `grow: 1`, recessed `@view-bg`, `1pt @border-subtle`, `border-radius: 4pt`).
   - **Breadcrumb mode:** `#crumb-list` renders leading special-folder icon (`16pt`: `go-home-symbolic`, `drive-harddisk-symbolic`, `user-trash-symbolic`, `folder-documents-symbolic`, `folder-download-symbolic`, etc.) + segment buttons (`on-click`, `on-context-menu="on_crumb_context"`) separated by `12pt` `pan-end-symbolic` icons + clickable `#crumb-spacer` (`grow: 1`, `min-width: 16pt`, `cursor: text`, tooltip `"Search or Type Path"`) + `#btn-loc-refresh` (`view-refresh-symbolic`).
   - **Path-Edit mode:** `#path-input` (`Ctrl+L` or click `#crumb-spacer`) + trailing `#btn-loc-go` (`go-jump-symbolic`). Sanitize `~` → `/home`, `.` / `..`, collapse `//`. On `Tab` (in `on_key` when `location_mode == "edit"`), query parent via `ui_list_dir` and complete longest common directory prefix; on `Ctrl+Up`, strip last segment; if text loses `/` and is non-empty, transition cleanly to Search mode.
   - **Search mode:** `#search-input` (`Ctrl+F`) + trailing `#btn-loc-clear` (`edit-clear-symbolic`). Live filter current directory plus bounded BFS (depth ≤ 3, ≤ 10 matches/group) populating `#search-popover` inside `<overlay>` with **In This Folder** and **Below This Folder** headers; `Up`/`Down`/`Enter`/`Escape` navigate and open results.
3. **32pt Right-Pane TabBar (`view.uiml`, `style.css`, `main.lua`):**
   - Move `#tab-bar` inside `#files-pane` (above `#view-stack`).
   - Layout: leading `#btn-new-tab` (`list-add-symbolic`) → `#tab-list` (non-expanding tabs `120–220pt`, leading `12pt` `window-close-symbolic` button + centered ellipsized title, `on-context-menu="on_tab_context"`) → trailing `#btn-closed-tabs` (`document-open-recent-symbolic`, opens `ui_show_menu` of up to 10 closed paths).
   - Active tab removes bottom border and fills `@view-bg` to attach flush with the view well.
   - Add `disambiguate_tab_labels()` (pairwise basename comparison prepending parent segments) and safe last-tab close (pushes to `closed_tabs`, navigates tab 1 to `/home`).
4. **Sidebar Polish (`view.uiml`, `style.css`, `main.lua`):**
   - Set `<split-pane id="main-split" position="191">`.
   - Replace static headings with collapsible `#hdr-bookmarks` and `#hdr-storage` rows (`11pt` Bold + right-aligned `pan-down-symbolic`/`pan-end-symbolic` chevron whose CSS defaults to `opacity: 0` and `.sidebar-section-hdr:hover > icon { opacity: 1; }`).
   - Add dynamic `user_bookmarks` section between `Home` and `Trash` (`Ctrl+D` appends; right-click offers *Open*, *Open in New Tab*, *Rename*, *Remove*).
   - Update Trash icon (`user-trash-symbolic` vs `user-trash-full-symbolic`) on startup and after any Trash mutation; right-click offers *Empty Trash…*.
   - Embed the slim `3pt` `<progress-bar id="disk-usage-bar">` directly beneath the `"File System"` / `"Ruby HD"` label inside `#place-root`, apply `.usage-warn` (≥ 90%) / `.usage-crit` (≥ 95%), set multi-line capacity tooltip via `ui_set_tooltip`, and delete `.disk-usage-card`.

### Wave 2 — Directory Views Polish (Icon Grid, List View, Miller Columns + DetailsColumn)
**Files touched:** `user/apps/files/view.uiml`, `user/apps/files/style.css`, `user/apps/files/main.lua`

1. **Unified Multi-Selection, Visual States & Color Tags (`main.lua`, `style.css`):**
   - Upgrade `tab.selected_idx` to `tab.selected` (map `idx → true`), `tab.anchor_idx`, and `tab.cursor_idx`.
   - Implement `singleclick_select` preference (default `false`: single-click on folder opens when ≤ 1 item selected; clicking selection badge always toggles selection without navigating).
   - Add CSS classes: `.entry-hidden { opacity: 0.75; }`, `.entry-cut { opacity: 0.50; }`, and 10 elementary color-tag pill classes (`.tag-blue` `#64BAFF`, `.tag-mint` `#43D6B5`, `.tag-green` `#9BDB4D`, `.tag-yellow` `#FFE16B`, `.tag-orange` `#FFC27D`, `.tag-red` `#FF8C82`, `.tag-pink` `#F4679D`, `.tag-purple` `#CD9EF7`, `.tag-brown` `#A3907C`, `.tag-slate` `#95A3AB`) with WCAG-contrasting text colors. Store tags in a `color_tags[full_path]` table and expose via item context menu → *Tag Color…*.
2. **Icon Grid View (`Ctrl+1`):**
   - Implement 6 zoom levels (`48`, **`64`** default, `96`, `128`, `192`, `256` pt) mapped to CSS grid classes (`.grid-z48`..`.grid-z256`) setting `grid-columns` (`6`..`2`) and proportional `gap` (`14pt`..`40pt`).
   - Tile anatomy: compact top-start selection badge button (`selection-checked` when selected, `selection-add` in hover/multi-select) + centered icon (`zoom_size`) + tight rounded filename pill (`.grid-label-pill`, `border-radius: 5pt`, fills `@accent-500` with white text when selected, or tag swatch color).
3. **List View (`Ctrl+2`):**
   - `28pt` header bar with 4 sortable columns: **Filename** (`grow: 1`, `min-width: 180pt`), **Size** (`width: 92pt`, right-aligned), **Type** (`width: 144pt`, left-aligned), **Revision** (`width: 112pt`, right-aligned, showing GFS CoW status / `Gen #N`).
   - 5 zoom levels (`16`, `24`, **`32`** default, `48`, `64` pt icons; `28..72pt` row height via `.list-z16`..`.list-z64`).
   - Populate folder sizes via cached child counts (`"Empty"`, `"1 item"`, `"N items"`, respecting `show_hidden`).
   - Upgrade comparator: optional `sort_directories_first` (default `true`, stays folders-first even when reversed), dotfiles sort after regular names in Name sort, folders compare by item count in Size sort.
4. **Miller Columns View (`Ctrl+3`) & `DetailsColumn`:**
   - Remove `.miller-col-header` strips; style headerless columns (`240–276pt` width, `1pt` vertical `@border-subtle` dividers) with 4 zoom levels (`16`, `24`, **`32`** default, `48` pt).
   - Distinguish focused column selection (`.miller-row-active`, `@accent-bg` + `@accent-border`) from ancestor breadcrumb selection (`.miller-row-ancestor`, neutral subtle wash).
   - Retain subtle muted `12pt` `pan-end-symbolic` chevron on folder rows.
   - Implement `Right` (drill into folder / focus child column), `Left` (focus parent column & clear preview), and `Backspace` (truncate column or go up from root).
   - Upgrade right pane into Design §5.3 **`DetailsColumn`** (controlled by AppMenu *File Preview (Column View)*): `.card`-framed preview stage (`192×192pt` `<vector id="inspector-media">` for PNG/VEX/`.app`, or `64pt` fallback icon) + 2-column metadata grid (right-aligned muted keys, left-aligned values: `Name`, `Size`, `Type`, `Resolution`, `Revision`, `Location`) + footer row with `Properties…` button (and `Launch`/`Open`).

### Wave 3 — File Operations, Undo/Redo, Overlays, AppMenu & Complete Shortcuts
**Files touched:** `user/apps/files/view.uiml`, `user/apps/files/style.css`, `user/apps/files/main.lua`

1. **Declarative Pantheon AppMenu Popover (`<overlay>`):**
   - Anchored top-right below `#btn-menu` (`width: 264pt`, `.card` elevation):
     - Linked Zoom row: `[zoom-out-symbolic]` | `<pct>%` | `[zoom-in-symbolic]` (buttons disable at active view's min/max zoom).
     - Linked Undo/Redo row: `[edit-undo-symbolic]` | `[edit-redo-symbolic]` with dynamic tooltips (`"Undo Rename"`, `"No operation to undo"`).
     - Separator + `<switch>` rows: **Double-click to Navigate**, **Sort Folders before Files**.
     - Separator + `H4` **"Show in View"** + `<check-box>` rows: **Hidden Files** (`Ctrl+H`), **File Preview (Column View)**.
2. **Clipboard, Recursive GFS Ops & Conflict Resolution:**
   - File clipboard state (`copy` / `cut` + multi-path list), supporting `Ctrl+C`, `Ctrl+X`, `Ctrl+V`, `Ctrl+Shift+V` (paste into single selected folder). `Ctrl+C` in `/.trash` warns and converts to `cut`.
   - Implement bounded BFS `fs_copy_recursive(src, dst)` and `fs_delete_recursive(path)` so **folders** as well as files can be Duplicated, Copied, Moved, and Moved to `/.trash` cleanly.
   - Same-folder copy automatically duplicates as `<stem> (copy)<ext>`, `<stem> (copy 2)<ext>` (handling compound `.tar.*` extensions).
   - **Conflict Resolution Overlay Card:** Triggered on cross-folder name collision with Original vs. Incoming size/type summary, **Skip**, **Replace** (destructive), **Rename** (inline `<text-field>` with suggested unique name), **Cancel**, and *Apply to all* `<check-box>`.
3. **10-Step Undo / Redo Stack (`Ctrl+Z` / `Ctrl+Shift+Z`):**
   - Tracks `mkdir`, `rename`, `copy`, `move`, `trash` (storing `orig_dir` + `trash_name`), and `restore`.
   - New mutations clear Redo; *Empty Trash* purges Trash-dependent Undo entries.
4. **Inline Rename (`F2`), New Folder/File & Bulk Rename (`>= 2` selected):**
   - Single-item rename validates blank/unchanged/invalid `/` names, detects collisions before `fs_rename`, pushes Undo, re-sorts, and re-selects.
   - `Ctrl+Shift+N` immediately allocates unique `"untitled folder"` (or `"untitled folder N"`) via `fs_mkdir` and opens rename prompt on it.
   - **Bulk Rename Overlay Card** (`F2` with ≥ 2 selected): Basename `<mode-buttons>` (`Keep` | `Replace` | `Modify`), optional Prefix/Suffix controls (Fixed Text or Number Sequence with Start & Digits), live scrollable `old → new` preview with `VALID`/`UNCHANGED`/`CONFLICT` status badges, and **Rename** button disabled while any conflict exists.
5. **Properties Overlay Dialog (`Alt+Enter`):**
   - Declarative modal card inside `<overlay>` (`width: 400pt`): `48×48pt` icon + editable filename `<text-field>` (single item) or multi-selection summary, `<mode-buttons>` (**General** | **Storage & Capabilities**), aligned key-value rows (including async/cached recursive folder item count & total size, image/VEX resolution, clickable Location), and `Device Usage` bar for folders/root.
6. **Trash Action Bar, Floating Status Pill, Empty/Hidden-Only/Not-Found States & Full Keyboard Map:**
   - Docked **Trash Action Bar** at top of `#files-pane` in `/.trash`: **Restore All** / **Restore Selected** (restores to remembered original directory or `/home`, prompting to recreate if missing) + destructive **Empty the Trash** / **Delete Selected**.
   - **Floating Status `OverlayBar`:** Compact pill showing single-item / multi-selection summary; hidden when selection is empty or Miller `DetailsColumn` is showing a single file.
   - **Empty / Hidden-Only / Not-Found:**
     - Hidden-only folder displays `"This folder only contains hidden files"` + **`[ Show ]`** button setting per-folder `show_hidden_override`.
     - Missing path (`ui_list_dir(target) == nil`) renders `"This Folder Does Not Exist"` + **`[ Create ]`** button, disables `#view-switcher`, and preserves Back history.
   - Wire all Spec §6 shortcuts reachable via `on_key` (`Ctrl+T/W/Shift+K/Tab/Shift+Tab`, `Alt+Left/Right/Up/Down/Home/T//`, `Ctrl+L/F/R/H/A/Shift+A/C/X/V/Shift+V/Z/Shift+Z/D/Shift+N`, `Ctrl+1/2/3/+/-/=/0`, `F2`, `F5`, `Delete`, `Shift+Delete`, `Space`, `Enter`, `Shift+Enter`, `Alt+Enter`, `Shift+Arrows`, `Home`/`End`).

### Wave 4 — Optional Minimal Milotic Runner Enhancements (Strictly Justified)
Only apply these tiny, Spec 15–compliant runner additions if desired after Waves 1–3 are green (none block Waves 1–3):

| Change | Location | Size | Justification |
| :--- | :--- | :---: | :--- |
| **1. Marshal `ino` & `generation` in `ui_list_dir`** | `user/milotic/milotic.asm` + `user/milotic/runner_core.hydro` | ~20 LOC | `os_list_dir` already reads `DirEntry.ino` and `FileStat` (`generation`) via `SYS_FILE_STAT` — **zero extra syscalls**. Populates List View's 4th column (`Gen #N`) and Properties with authentic GFS CoW metadata. |
| **2. Map `page_up` (`0x4B`) & `page_down` (`0x4E`) in `hid_key_name`** | `user/milotic/runner_core.hydro` | ~8 LOC | Completes `Ctrl+Page_Up` / `Ctrl+Page_Down` tab switching from Func §6.1. |
| **3. `<overlay>` edge/center placement via `align`/`justify`** | `user/lib/milotic/layout.hydro` | ~12 LOC | Lets `<overlay>` children dock bottom-right (floating `OverlayBar` pill), top-right (AppMenu popover), or dead-center (Properties / Bulk Rename / Conflict cards) using existing Spec 15 `align`/`justify` properties (zero new tags or CSS properties). |
| **4. Icon alias `view-column-symbolic`** | `assets/emerald/icons/aliases.toml` | 1 line | `"view-column-symbolic" = "view-dual-symbolic"` (zero extra VEX bytes; exact spec icon name parity). |

---

## 5. Resource & Build Guardrails

- **Live Node Budget (`NODE_CAP = 1024` in `runner_core.hydro`):** Keep inactive views cleared (`ui_clear` on switch/render). With ≤ 64 entries (`MAX_DIR_ENTRIES = 64`), budget ≤ 5 nodes per item (~320 nodes max) + ~180 static chrome/overlay nodes = **~500 live nodes** (safe 2× headroom under `1024`).
- **Kahlua Callback Fuel (`KAHLUA_CALLBACK_FUEL = 500,000`):** Bound recursive BFS (search, folder deep-count, volume scan) to `max_dirs = 32`, `max_depth = 3` per callback so every event finishes well under fuel budget with zero stalls.
- **Overlay Menu Cap (`MAX_MENU_ITEMS = 16`):** Keep every `ui_show_menu` call (Back/Forward history, Closed Tabs, Crumb siblings, Item/Background/Sidebar/Tab context menus) strictly `<= 16` entries including separators.
- **Dual-Arch & Multi-Repo Discipline:** Verify both `x86_64` and `aarch64` builds cleanly; commit/push inside `user/apps/files` (and any touched submodule) before updating root repo pointers.

---

## 6. Step 6 Validation Checklist

Run real build and verification checks before marking complete:
- `make check` (kernel contracts + `G0`–`G5` gates)
- `make all` (full `x86_64` + `aarch64` builds, including `milotic.exe` and `/apps/Files.app` GRD1 bundle)
- Boot Emerald in QEMU (or host visual/offscreen harness) and verify every item below in **both Light and Dark modes** (plus at least two Aqua accents, e.g. Blue & Purple).

### 6.1 Functional Verification
- [ ] **Navigation & History:** Back/Forward buttons enable/disable accurately; right-clicking Back/Forward opens history jump menu and jumps `N` steps; `Alt+Left/Right/Up/Home/T//` all navigate cleanly.
- [ ] **LocationBar 3-Mode State Machine:** Clicking trailing empty space or `Ctrl+L` enters Path-Edit; `~`, `..`, duplicate slashes resolve properly; `Tab` completes subdirectory prefixes; `Ctrl+Up` strips segment; `Escape` restores breadcrumbs; `Ctrl+F` searches current folder + descendants (`<= 3` depth) and `Enter` navigates to match; right-clicking a crumb opens sibling jump menu.
- [ ] **Tabs & Closed Tabs:** `Ctrl+T` opens new tab; `Ctrl+W` closes tab and pushes to Closed Tabs; closing last tab resets to `/home`; Closed Tabs button reopens recently closed path; duplicate basenames disambiguate (`a/src` vs `b/src`); Tab context menu (*Duplicate*, *Close Right*, *Close Other*, *Close*) works.
- [ ] **Sidebar:** `Bookmarks` and `Storage` collapse/expand cleanly; `Ctrl+D` adds/deduplicates user bookmark; bookmark rename (`F2`) & remove work; Trash icon flips between empty and full (`user-trash-symbolic` ↔ `user-trash-full-symbolic`); `Ruby HD` displays live usage bar + free/used tooltip.
- [ ] **3 Views & Zoom:** `Ctrl+1/2/3` switch Grid/List/Miller cleanly; `Ctrl++`/`Ctrl+-`/`Ctrl+0` and AppMenu `- | % | +` step through each view's zoom table and disable at bounds; Grid shows selection badges + tight label pills + color tags; List shows 4 columns with folder child counts + dotfile-last sorting; Miller drills with single-click/arrows and shows `DetailsColumn` preview (PNG, VEX, `.app` icon) + metadata.
- [ ] **Selection & Single-Click Mode:** `Ctrl+A`, `Ctrl+Shift+A`, `Shift+Arrows`, badge clicks, and `Escape` work consistently; AppMenu *Double-click to Navigate* toggles single-click vs. double-click folder opening live.
- [ ] **File Operations & Undo/Redo:** `Ctrl+Shift+N` creates unique folder & enters rename; `F2` renames 1 item or opens Bulk Rename for ≥ 2 items (blocking invalid/conflicting names); `Ctrl+C`/`Ctrl+X`/`Ctrl+V`/`Ctrl+Shift+V` work for both files and folders (cut renders at 50% opacity; same-folder copy duplicates; cross-folder collision opens Conflict dialog); `Ctrl+Z` / `Ctrl+Shift+Z` undo/redo up to 10 steps and update AppMenu tooltips.
- [ ] **Trash, Properties & Edge States:** `Delete` moves files/folders to `/.trash`; `Shift+Delete` permanently deletes with destructive confirmation; Trash Action Bar restores to original parent or empties Trash (purging Trash undo entries); `Alt+Enter` opens 2-tab Properties dialog; hidden-only folder displays `"This folder only contains hidden files"` + `[ Show ]` override; nonexistent path displays `"This Folder Does Not Exist"` + `[ Create ]` while preserving Back.

### 6.2 Pixel, Geometry & Visual Craft Checks
- [ ] **Window & HeaderBar:** Default `1000×680 pt`, min `500×300 pt`; HeaderBar `46 pt` tall with `1 px` bottom hairline; flat Back/Forward buttons; `20 pt` clear gap between View Switcher and recessed `30 pt` LocationBar; zero overlapping text or clipped icons at `500 pt` minimum width.
- [ ] **Split Pane & TabBar Alignment:** Sidebar default `191 pt` with crisp `1 px` vertical hairline; `32 pt` TabBar spans **right pane only** (never crosses over Sidebar); active tab seamlessly merges with `@view-bg` below (no double bottom border); leading `+` and trailing Closed Tabs buttons align cleanly.
- [ ] **Sidebar Craft:** Section chevrons are invisible at rest (`opacity: 0`) and appear cleanly on hover; `3 pt` pill usage bar sits directly below `Ruby HD` text with icon vertically centered beside both lines; no bottom `.disk-usage-card` box.
- [ ] **Icon Grid Geometry:** Default `64 pt` icons in balanced columns (`12 pt` outer canvas padding); selected tile wraps filename tightly in a `5 pt` rounded pill (not a full-tile box); top-start selection badge sits cleanly over icon corner; color tags maintain WCAG text contrast in both Light and Dark themes.
- [ ] **List & Miller Alignment:** List header `28 pt`, `Size` and `Revision` columns right-aligned with zero horizontal jitter or overlap; Miller columns have no redundant header strips, crisp `1 px` vertical dividers, distinct active (vivid accent) vs. ancestor (muted grey) row highlights, and `DetailsColumn` preview framed in a clean `.card`.
- [ ] **Floating Status Pill & Modals:** Floating bottom-right status pill hides cleanly when nothing is selected or when Miller `DetailsColumn` is active; AppMenu, Properties, Bulk Rename, and Conflict overlays render with `6 pt` radius, elevated shadows, crisp `1 px` hairlines, and zero text clipping in Light, Dark, and `2×` Retina scaling.
