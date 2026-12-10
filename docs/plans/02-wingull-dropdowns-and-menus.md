# Plan 02 — Wingull Full Indicator Dropdowns, Dynamic Launcher & Notifications

**Target:** `user/emerald/wingull/`, `user/emerald/session/`  
**Visual Reference:** elementary OS 8 `wingpanel`, `applications-menu`, `wingpanel-indicator-datetime`, `wingpanel-indicator-network`, `wingpanel-indicator-notifications`, `wingpanel-indicator-quick-settings`  
**Dependencies:** Plan 06 (Porygon `ROLE_POPOVER` screen clamping & smooth opacity crossfade).

---

## 1. Current Gaps in Wingull

Right now `wingull.exe` implements a transparent/opaque top bar with a hardcoded 6-app Launcher grid and a basic Quick Settings card. To match elementary OS 8's Wingpanel 1:1, we need:
1. **Dynamic `.app` discovery** in Applications Menu (no hardcoded app list!) + **Grid / Category views** + **pagination** + **keyboard navigation**.
2. **Center Date & Time Calendar dropdown** (real month calendar grid + clock settings).
3. **Separate, authentic right-side indicator dropdowns** with crisp upward popover carets and **hover-scrubbing** between open Wingull menus:
   - **Network** indicator dropdown (live `network.exe` status)
   - **Notifications** indicator dropdown + **Do Not Disturb** toggle + lightweight notification bus
   - **Quick Settings & Session** dropdown (Dark Style, 8 Aqua Accents, 4 Scale pills, Night Light / Brightness slider, Lock / Restart Session / Shut Down confirmation).

---

## 2. Left — Applications Menu (`Applications`, `Super` key)

- **Dynamic Discovery:** `emerald.exe` scans `/apps/*.app` on startup (and on demand when `/apps` changes), extracts `(name, summary, category, path, icon_name)` from each bundle's `app.toml` (and bundle `icon.vex`), and pushes a compact `SHELL_APP_CATALOG` snapshot to Wingull & Pelipper. Dropping a new `.app` into `/apps/` automatically adds it to Applications!
- **Popover Geometry (`460 × 440 pt`, anchored top-left with 8pt caret):**
  - Top row: View switcher `ModeButtons` (`view-grid-symbolic` Grid | `view-list-symbolic` Categories) + live `<search-field>` (`"Search Apps"`, auto-focused on open).
  - **Grid View:** 3×4 or 4×3 full-color 48pt VEX icon grid with crisp Inter labels, hover highlight pill, and bottom pagination dots when >12 apps exist.
  - **Category View:** Left category sidebar (`All`, `Accessories`, `Development`, `Graphics`, `Internet`, `System`) + right scrollable app list with icon, bold name, and dimmed summary.
  - **Search View:** Instant live filtering across name + summary + category; **Up/Down/Left/Right** moves selection highlight; **Enter** launches selected app; **Esc** closes menu.
  - **Drag-to-Dock:** Dragging any app icon out of Applications onto Pelipper pins it!

---

## 3. Center — Date & Time Calendar Popover (`Dec 8  12:00`)

- **Top Bar Formatting:** Respects 12h / 24h setting from `/settings/desktop.toml`, displays weekday + date + time (`Tue, Dec 8  14:32`), updates strictly on minute boundary via `SYS_PORT_TIMER` (0% idle CPU).
- **Popover Geometry (`300 × 340 pt`, centered under clock with top caret):**
  - Header: `<` previous month, bold **`December 2026`**, `>` next month, and subtle `Today` pill button.
  - 7-column weekday header (`Su Mo Tu We Th Fr Sa`) + full pure-integer Gregorian month calendar grid (exact day-of-week & leap-year math in Hydro!).
  - Current date highlighted in an Aqua-accented rounded pill; clickable day selection.
  - Divider + compact **System Uptime & Session** card (or scheduled reminders from `/settings/events.toml`).
  - Bottom footer link: `Date & Time Settings…` (launches `Settings.app` directly to System/Date!).

---

## 4. Right — Modular Indicator Dropdowns

Every right-side symbolic icon (`24 pt` clickable hit zone with subtle rounded pill highlight when active) opens its own popover; moving the pointer horizontally across indicator icons while any Wingull popover is open smoothly switches to that indicator's popover (macOS/elementary menu scrubbing):

1. **Network Indicator (`network-wired-symbolic` / `network-offline-symbolic`):**
   - Popover (`280 × 210 pt`):
     - Header row: `Wired Connection` + live status dot (Green = Connected, Grey = Disconnected) + Airplane/Offline `<switch>`.
     - Live details card queried via lightweight status ping to `network.exe` (or `emerald` status cache): IPv4 address, Gateway, DNS, Interface `virtio-net0`.
     - Divider + `Network Settings…` button (opens `Settings.app` → Network).
2. **Notifications Indicator (`notification-symbolic` / `notification-disabled-symbolic` / `notification-new-symbolic`):**
   - Lightweight **Notification Bus** in `emerald.exe` (`SHELL_NOTIFY`: `app_name`, `icon_name`, `title`, `body`, `urgency`, bounded ring of 16 recent notifications):
     - Shows a crisp transient elementary notification bubble (top-right below Wingull, auto-dismisses after 5s, suppressed when Do Not Disturb is active!).
   - Popover (`320 × 300 pt`):
     - Top row: `Do Not Disturb` `<switch>` (swaps top-bar icon to `notification-disabled-symbolic`).
     - List of recent notifications (each with app icon, title, body, individual `×` dismiss) or clean centered `"No Notifications"` empty state with dimmed bell icon.
     - Footer: `Clear All` + `Notification Settings…`.
3. **Quick Settings & Session Indicator (`system-shutdown-symbolic` + quick controls):**
   - Popover (`290 × 320 pt`):
     - **Dark Style** `<switch>`
     - **Accent Color** (all 8 Aqua swatches with active white inner ring + tooltip name)
     - **Display Scale** (`100%`, `125%`, `150%`, `200%`)
     - **Night Light** `<switch>` (applies subtle warm color tint in Porygon!)
     - Divider + session row: `System Settings…`, `Restart Session`, and Red **`Shut Down…`** (triggers elementary confirmation `MessageDialog` before powering off, with immediate power-off option for automated CI!).

---

## 5. Verification Gates

1. Dual-arch W^X `GEX1` build passes (`build/{x64,arm64}/wingull.exe`).
2. Live QEMU E2E checks:
   - Applications Launcher dynamically lists all `.app` bundles from `/apps/`, switches Grid ↔ Category view, filters via live keyboard typing (`"code"` → Enter launches `Code.app`).
   - Clicking center clock opens Calendar popover showing accurate month grid + prev/next month navigation.
   - Clicking Network, Notifications (Do Not Disturb toggle + live notification arrival & Clear All), and Quick Settings popovers renders each cleanly with hover-scrubbing between them.
3. Visual `screendump` inspection of all 4 Wingull dropdowns in both Light and Dark themes.
