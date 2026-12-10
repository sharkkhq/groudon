# Plan 07 — `Terminal.app`, `Code.app` Polish & Core Elementary Micro-Apps

**Target:** `user/apps/terminal/`, `user/apps/code/`, plus new Kahlua `.app` bundles `user/apps/calculator/`, `user/apps/monitor/`, `user/apps/viewer/`  
**Visual Reference:** elementary OS 8 Terminal, Code, Calculator, Photos/Image Viewer, and System Monitor  
**Dependencies:** Plan 03 (clipboard, context menus, `MessageDialog`, File Chooser), Plan 08 (Milotic dynamic nodes & text selection).

---

## 1. `Terminal.app` Upgrades (Genuine Elementary Terminal)

Building on our existing contract-proven `user/apps/terminal/` (`245/245` contracts):
1. **Multi-Tab HeaderBar:**
   - `+` (`tab-new-symbolic`) button on HeaderBar left (next to close `×`) + horizontal elementary tab strip (active tab highlighted, per-tab close `×`, OSC title per tab, `Ctrl+Shift+T` new tab, `Ctrl+Shift+W` close tab, `Ctrl+PageUp/PageDown` switch tab).
   - Each tab maintains its own VT500 screen grid + scrollback buffer (initial tab attached to `HANDLE_SHELL_IO`; additional tabs spawn isolated shell panes or Kahlua REPLs cleanly).
2. **Scrollback Ring (512 lines):**
   - Ring buffer of scrolled-off rows; mouse wheel (`POINTER_SCROLL`) & `Shift+PageUp/PageDown` scroll smoothly with a subtle translucent right-edge overlay scrollbar; typing snaps back to bottom.
3. **Text Selection, Clipboard & Right-Click Menu:**
   - Click-drag highlights cells in active Aqua accent tint; double-click selects word; `Ctrl+Shift+C` / `Ctrl+Shift+V` uses Porygon's focus-gated clipboard; right-click opens elementary context menu (*Copy*, *Paste*, *Select All*, *Clear Scrollback*, *New Tab*).
4. **Search Bar (`Ctrl+Shift+F`) & Theme Menu (`open-menu-symbolic`):**
   - Slide-down search bar highlighting matches in scrollback.
   - HeaderBar gear/menu popover: **Color Scheme** (`Elementary Dark`, `Solarized Light`, `Solarized Dark`, `High Contrast`) + **Font Size** (`-` / `100%` / `+`, also `Ctrl+`/`Ctrl-`/`Ctrl+0`).

---

## 2. `Code.app` Upgrades (Genuine Elementary Code)

Building on our existing contract-proven `user/apps/code/` (`248/248` contracts):
1. **Collapsible Project File Sidebar + Multi-Tab Editor:**
   - Left `SplitPane` file tree browsing GFS (`/`, `/apps`, `/settings`, `startup.lua`), click file to open in a tab (`Ctrl+T` new scratch file, `Ctrl+W` close tab, modified dot indicator `•`, unsaved-changes `MessageDialog` on close!).
   - `Open…` (`Ctrl+O`) and `Save As…` (`Ctrl+Shift+S`) via native File Chooser.
2. **Editing Ergonomics:**
   - Text selection (mouse drag + `Shift+Arrows` + `Ctrl+A`), **Undo / Redo** ring (`Ctrl+Z` / `Ctrl+Shift+Z`), **Clipboard** (`Ctrl+C` / `Ctrl+X` / `Ctrl+V`), **Find & Replace bar** (`Ctrl+F` / `Ctrl+H`).
3. **Multi-Language Syntax Highlighting:**
   - Clean tokenizer highlighting **Lua / Kahlua**, **Hydro**, **Kyogre `.asm`**, **TOML**, **UIML**, **CSS**, and **VEX v1**!
4. **Live VEX v1 Preview Split Pane (Ruby Superpower!):**
   - When editing any `.vex` file (such as an icon from our `elementary/icons` hard fork or a custom `.app` icon!), a HeaderBar toggle (`Preview`) splits the right pane and renders the buffer **live on every keystroke** using `user/lib/gfx/vector.asm` (showing exact Spec 13 line/column diagnostics in the status bar if malformed — transactional zero-crash preview!).

---

## 3. Core Elementary Micro-Apps (Kahlua + UIML + CSS — 20–45 KiB each!)

Each built as an isolated, zero-ambient-capability `.app` bundle on `milotic.exe`:

1. **`Calculator.app`** (`user/apps/calculator/`, `permissions = []`):
   - Authentic compact elementary Calculator (`300 × 420 pt`): crisp Inter display readout, scrollable expression history tape, 4-column tactile button grid (`C`, `÷`, `×`, `⌫`, digits, `.`, `±`, `.suggested` `=`), full keyboard input, and expandable **Extended / Programmer** mode (`hex`/`bin`/bitwise/trig powered directly by Kahlua 5.5!).
2. **`Monitor.app`** (`user/apps/monitor/`, `permissions = ["system_settings"]`):
   - Clean elementary System Monitor: HeaderBar `ModeButtons` (`Resources` | `System`), live CPU/RAM usage gauges & memory breakdown from `RubySysPage` (`ui_sys_info()`), GFS storage usage bar, and live session process summary!
3. **`ImageViewer.app`** (`user/apps/viewer/`, `permissions = ["storage_folder", "system_settings"]`):
   - Opens `.png` images and `.vex` vector graphics (via `Open…` or launched from `Files.app`), dark-by-default elementary viewer chrome, zoom (`-` / `Fit` / `100%` / `+`), pan drag, dimensions & format badge in HeaderBar, and **"Set as Wallpaper"** button!

---

## 4. Verification Gates

1. Dual-arch W^X `GEX1` builds & contracts pass for updated `terminal.exe` and `code.exe`.
2. `tools/mkapp.py --verify` passes on all 5 bundles (`Terminal.app`, `Code.app`, `Calculator.app`, `Monitor.app`, `ImageViewer.app`).
3. Live QEMU E2E tests verify: Terminal scrollback + copy/paste + tabs; Code multi-tab + find/replace + live `.vex` preview; Calculator arithmetic (`12 * 3 + 6 = 42`); Monitor live hardware stats; ImageViewer rendering a `.vex` icon & PNG wallpaper.
