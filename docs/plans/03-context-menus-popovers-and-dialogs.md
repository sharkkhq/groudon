# Plan 03 — Systemwide Context Menus, Dock Tooltips, Clipboard & Native Dialogs

**Target:** `user/lib/emerald/protocol.asm`, `user/emerald/porygon/`, `user/emerald/pelipper/`, `user/lib/milotic/`, `user/milotic/`  
**Visual Reference:** elementary OS 8 GtkPopoverMenu / Granite.MessageDialog + Apple HIG menu ergonomics  
**Dependencies:** Plan 06 (Porygon `ROLE_POPOVER` & `ROLE_DIALOG` support), Plan 08 (Milotic menu/dialog API).

---

## 1. Real Out-of-Window `ROLE_POPOVER` Menus & Tooltips

Currently, dropdowns are drawn inside the parent surface's bounds. To support real context menus, headerbar overflow menus, and dock tooltips anywhere on screen (including near window edges!):
- **Protocol v1 (`OpenRequest` with `ROLE_POPOVER`):**
  - `parent_id` identifies the owning window/panel; `(anchor, exclusive_zone)` encodes `(anchor_x_pt, anchor_y_pt)` in parent-local logical points.
  - Porygon translates to global screen space, **clamps cleanly inside screen bounds** (flipping upward/leftward automatically if near bottom/right edge!), renders above panels/windows with elementary's crisp 1px border + soft elevation shadow, and sends `EVENT_CLOSE_REQUESTED` on any click outside or `Esc` press.
- **Milotic Menu & Tooltip Builder (`user/lib/milotic/overlays.hydro`):**
  - Shared single implementation for all popovers: menu item rows (optional left symbolic icon, plain-English label, right keyboard accelerator hint like `Ctrl+S`, disabled state, horizontal hairline separators, destructive red tint, hover Aqua highlight pill, Up/Down/Enter keyboard nav!).
  - Floating **Tooltips** (`ROLE_POPOVER`, `FLAG_NO_SHADOW` clear, dark translucent pill `rgba(26,26,26,0.92)` with crisp white 12pt Inter text, appears after 450ms hover delay, zero input grab).

---

## 2. Systemwide Context Menus (Right-Click Everywhere)

1. **Desktop Background Context Menu** (right-click empty wallpaper in Porygon → opens menu via Emerald/Wingull):
   - *Change Wallpaper…* (opens `Settings.app → Desktop`)
   - *Display Settings…* (opens `Settings.app → Displays`)
   - separator
   - *Open Terminal*
   - *Open Files*
2. **Window HeaderBar Context Menu** (right-click any CSD `HeaderBar` in Milotic, Terminal, or Code):
   - *Maximize* / *Unmaximize*
   - *Minimize*
   - separator
   - *Move to Workspace Left* / *Move to Workspace Right* (via `MSG_REQUEST_STATE` workspace actions)
   - separator
   - *Close* (`Alt+F4`)
3. **Pelipper Dock Context Menus & Hover Tooltips:**
   - Hovering any Pelipper Dock icon shows a crisp floating **tooltip pill** (`Terminal`, `Files`, `System Settings`, `Code`, `Showcase`, `Multitasking View`) centered above the icon!
   - Right-clicking any Pelipper Dock icon opens a crisp elementary popover menu above the dock:
     - *New Window* (launches another isolated instance!)
     - *Keep in Dock* / *Remove from Dock* (updates `/settings/desktop.toml` pinned list!)
     - separator
     - *Close Window* (when running)
4. **In-App Context Menus:**
   - **Files.app:** Right-click file/folder → *Open*, *Open in Code*, *Rename…*, *Duplicate*, *Delete…*, *Properties…*; right-click empty view → *New Folder…*, *Open Terminal Here*, *Refresh*.
   - **Code.app & Terminal.app & `<text-field>`:** *Cut*, *Copy*, *Paste*, *Select All*.

---

## 3. Capability-Safe System Clipboard

- **Design (Zero Ambient Snooping):**
  - A small bounded clipboard buffer (`64 KiB` UTF-8 text) lives inside Porygon (or Emerald), strictly gated by **active input focus**:
  - `MSG_CLIPBOARD_SET` (`Header` + UTF-8 bytes) — accepted **only** from the currently focused surface!
  - `MSG_CLIPBOARD_GET` → `EVENT_CLIPBOARD_DATA` — delivered **only** to the currently focused surface on explicit user paste (`Ctrl+V` / context-menu Paste)! Background apps can NEVER read or sniff the clipboard.
- Wired once into `user/lib/emerald/client.asm`, Milotic `<text-field>`/`<search-field>`, `Terminal.app` (`Ctrl+Shift+C`/`V`), and `Code.app` (`Ctrl+C`/`X`/`V`).

---

## 4. Native Elementary `MessageDialog` & File Chooser (`ROLE_DIALOG`)

- **`MessageDialog` (Granite HIG 1:1):**
  - Centered over parent window (`ROLE_DIALOG`, subtle dim backdrop scrim behind parent in Porygon).
  - Left 48pt full-color VEX icon (`dialog-warning`, `dialog-question`, `dialog-error`, `dialog-information`), right column with bold `title-2` primary question + regular secondary explanation.
  - Bottom right-aligned button row (`6 pt` gap): secondary `Cancel` + primary `.suggested` or `.destructive` verb button (never vague `"OK"`/`"Yes"` — plain-English action verbs like `"Shut Down"`, `"Delete Folder"`, `"Save Changes"` per Apple & elementary HIG!).
- **Reusable File Chooser Dialog (`Open File…` / `Save As…`):**
  - Uses the exact same Milotic directory list component as `Files.app` (zero duplication!) with a filename `<text-field>` and `Cancel` / `Open` (or `Save`) suggested button, returning an explicit file path/handle to `Code.app`, `Settings.app`, or `ImageViewer.app`.

---

## 5. Verification Gates

1. Protocol v1 contracts (`MSG_CLIPBOARD_SET/GET`, `ROLE_POPOVER` anchoring) proven on `sysv_x64` & `aapcs64`.
2. Host tests verify popover edge-clamping, menu keyboard navigation, and clipboard focus-gating (unfocused client `MSG_CLIPBOARD_GET` is rejected!).
3. Live QEMU E2E tests verify: right-click wallpaper menu, right-click Dock menu (pin/unpin), Dock hover tooltip, HeaderBar right-click menu, clipboard copy from `Code.app` → paste into `Terminal.app`, and `MessageDialog` confirmation flow.
