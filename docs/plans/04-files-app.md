# Plan 04 — Genuine Elementary `Files.app` (Full Feature Parity)

**Target:** `user/apps/files/` → `/apps/Files.app` (`runtime = "kahlua"`, `permissions = ["storage_folder", "app_launch"]`)  
**Visual Reference:** elementary OS 8 `io.elementary.files` (Pantheon Files) + macOS Finder direct-manipulation ergonomics  
**Dependencies:** Plan 08 (Milotic dynamic nodes, double-click, right-click, `ui.set_icon`, GFS file ops), Plan 03 (context menus, `MessageDialog`, clipboard).

---

## 1. Current Gaps vs. Genuine Elementary Files

Today's `Files.app` is a 20-row static list with a plain text label path bar and read-only browsing. Genuine elementary Files is one of the defining apps of the desktop. Here is everything we will build cleanly from first principles:

---

## 2. Window Chrome & Navigation (`HeaderBar` + `TabBar`)

1. **HeaderBar (38 pt, split cleanly across sidebar + view):**
   - **Start:** Linked navigation buttons (`go-previous-symbolic`, `go-next-symbolic`, `go-up-symbolic`, disabled cleanly when history is at start/end/root) + **View Switcher `ModeButtons`**:
     - `view-grid-symbolic` (**Icon Grid**)
     - `view-list-symbolic` (**List View**)
     - `view-dual-symbolic` (**Miller Columns** — signature Pantheon Files view!)
   - **Center — Interactive Breadcrumb PathBar:**
     - Displays clickable path segments (`Ruby HD` › `apps` › `Settings.app`) styled as linked recessed pills; clicking any crumb navigates straight to that directory!
     - Clicking the open area to the right of the crumbs (or pressing `Ctrl+L`) switches the PathBar into an editable `<text-field>` with path completion; `Enter` navigates, `Esc` restores breadcrumbs!
     - Typing while focused on the file view opens an inline search filter (`edit-find-symbolic` / `Ctrl+F`) matching filenames live.
   - **End:** Menu button (`open-menu-symbolic`) opening a `ROLE_POPOVER` with: *New Folder…* (`Ctrl+Shift+N`), *Show Hidden Files* (`Ctrl+H` `<switch>`), *Icon Size* slider, *Sort By* (`Name`, `Size`, `Type`), and *Open Terminal Here*.
2. **Dynamic TabBar (below HeaderBar when >1 tab or via `Ctrl+T`):**
   - Each tab maintains its own `path`, `history[]`, `view_mode`, and `selection`.
   - `+` (`tab-new-symbolic`) button, per-tab close `×`, middle-click close, `Ctrl+T` / `Ctrl+W` / `Ctrl+Tab`.

---

## 3. Left Sidebar (`SplitPane`, resizable 160–280 pt)

Structured into collapsible elementary sections:
- **Bookmarks / Personal:**
  - `Home` (`/home`, `user-home-symbolic`)
  - `Applications` (`/apps`, `application-x-executable-symbolic`)
  - `Documents` (`/home/Documents`, `folder-documents-symbolic`)
  - `Settings` (`/settings`, `preferences-system-symbolic`)
  - `Trash` (`/.trash`, `user-trash-symbolic`)
- **Devices:**
  - `Ruby HD` (`/`, `drive-harddisk-symbolic`) with a live thin Aqua usage bar underneath showing exact used / total GFS blocks!

---

## 4. Three Real Views (Dynamic Arena-Backed — Zero Static `row-0..19` Cap!)

Powered by Milotic's dynamic node creation (`Plan 08`), supporting arbitrary directory sizes cleanly with smooth `ScrollView` scrolling:

1. **Icon Grid View (`FlowGrid` / `<grid>`):**
   - 48 pt full-color **VEX v1** icons with centered 2-line wrapped Inter labels and rounded Aqua selection plates.
   - **True `.app` Bundle Icon Rendering:** For any `*.app` bundle in `/apps/`, `Files.app` inspects the bundle's own `icon.vex` (displaying its real app icon and clean display name like `"Showcase"` instead of a generic file icon!).
   - **Rich MIME Icon Mapping** (using our complete 1,280-entry hard-forked `icons.vpk`!):
     - Directories → `folder` (or `folder-documents` / `folder-download`)
     - `.lua` / `.hydro` / `.asm` → `text-x-script` / `application-javascript`
     - `.toml` / `.md` / `.txt` → `text-x-generic`
     - `.vex` → `image-x-generic` / `applications-graphics`
     - `.png` → `image-x-generic`
     - `.exe` → `application-x-executable`
2. **List View:**
   - Clickable column headers (`Name ▲`, `Size`, `Type`) toggling ascending/descending sort (directories always grouped first).
   - 20 pt VEX icon + boldable filename + right-aligned human size (`44 KiB`, `1.3 MiB`) + plain-English kind (`Application`, `Folder`, `Lua Script`, `VEX Graphic`, `TOML Config`).
   - Full keyboard navigation (`Up`/`Down`, `Enter` to open, `Backspace` to go up, `F2` to rename, `Delete` to move to Trash).
3. **Miller Columns View:**
   - Horizontal scrollable columns: selecting a directory opens its contents in the next column to the right; selecting a file opens a crisp **Preview & Metadata column** on the far right (large 64 pt VEX icon or live `.vex` preview, filename, exact byte size, kind, and quick `Open` / `Open in Code` buttons!).

---

## 5. Real File Actions, `.app` Launch & Drag-and-Drop

- **Double-Click (or Single-Click option per elementary default!):**
  - Folder → opens directory (or next column in Miller view).
  - `.app` bundle → launches app cleanly via Emerald (`SHELL_LAUNCH_APP`)!
  - `.lua` / `.toml` / `.txt` / `.vex` / `.uiml` / `.css` → opens in `Code.app`!
  - `.png` → opens in `ImageViewer.app`!
- **Real Atomic GFS CoW Mutations** (exposed cleanly via Milotic's `storage_folder` capability when granted):
  - **New Folder** (`Ctrl+Shift+N`) with inline naming or dialog.
  - **Rename** (`F2` or context menu).
  - **Copy / Cut / Paste** files across folders (`Ctrl+C`/`X`/`V`).
  - **Move to Trash** (`Delete`) & **Empty Trash** (with `MessageDialog` confirmation) + **Restore from Trash**!
  - **Drag-and-Drop**: Drag a `.app` out of `/apps` onto Pelipper Dock to pin it; drag a file onto a sidebar folder to move it; drag a `.lua` file onto `Code.app` to open it!
  - **Properties Dialog**: Clean modal showing 48 pt icon, name, path, exact size in bytes, kind, and for `.app` bundles, its parsed `app.toml` summary & declared permissions!

---

## 6. Verification Gates

1. `python3 tools/mkapp.py user/apps/files -o build/apps/Files.app` passes strict validation.
2. Live QEMU E2E test:
   - Opens `Files.app`, navigates to `/apps`, verifies all `.app` bundles render with their real bundle icons.
   - Switches between **Icon Grid**, **List View**, and **Miller Columns** cleanly.
   - Creates a new folder (`test_dir`), renames it (`renamed_dir`), navigates via clickable breadcrumb crumbs, opens a second tab (`Ctrl+T`), double-clicks `Showcase.app` to launch it, and deletes `renamed_dir` via confirmation dialog (verifying 0 GFS block leaks across reboot!).
3. Visual `screendump` inspection of Icon Grid, List View, Miller Columns, and context menu in both Light and Dark styles.
