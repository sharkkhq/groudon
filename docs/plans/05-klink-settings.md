# Plan 05 — Genuine Elementary `Settings.app` (`Klink` Full Plug Suite)

**Target:** `user/apps/klink/` → `/apps/Settings.app` (`runtime = "kahlua"`, `permissions = ["system_settings"]`)  
**Visual Reference:** elementary OS 8 `switchboard` (System Settings)  
**Dependencies:** Plan 02 (Wingull settings sync), Plan 06 (Porygon hot corners / Night Light / input prefs), Plan 08 (Milotic dynamic UI + search).

---

## 1. Home Hub & Search (`Switchboard` 1:1)

- **HeaderBar:**
  - Home view: centered `"System Settings"` + right `<search-field>` (`"Search Settings"`) that filters plugs AND individual settings keywords (typing `"dark"`, `"accent"`, `"scale"`, `"hot corner"`, `"repeat"`, or `"ram"` highlights/lists matching plugs immediately!).
  - Plug view: left pointed `<back-button label="All Settings"/>`, centered plug title (`Desktop`, `Displays`, `Applications`, etc.).
- **Categorized Home Grid** (48 pt full-color VEX v1 icons from our hard-forked `icons.vpk`, 3 columns at 780 pt width):
  - **Personal:** *Desktop* (`preferences-desktop`), *Notifications* (`preferences-system-notifications` / `notification-symbolic`), *Applications* (`preferences-desktop-default-applications` / `applications-other`)
  - **Hardware:** *Displays* (`preferences-desktop-display`), *Keyboard* (`preferences-desktop-keyboard` / `input-keyboard`), *Mouse & Touchpad* (`input-mouse`), *Power* (`preferences-system-power` / `battery-full`)
  - **Network & System:** *Network* (`preferences-system-network`), *Date & Time* (`preferences-system-time`), *System* (`computer`)

---

## 2. Complete Plug Designs (All Persisted to `/settings/*.toml`)

1. **Desktop Plug** (sub-tabs via `ModeButtons`: **Wallpaper** | **Appearance** | **Dock & Panel** | **Multitasking**):
   - *Wallpaper:* Live visual thumbnail cards of bundled wallpapers (`Default Day`, `Default Night`, plus any `.png` in `/wallpapers/`), fill mode (`Zoom`, `Centered`), and `"Import Wallpaper…"` button using File Chooser.
   - *Appearance:* Elementary visual Light/Dark preview cards, all **8 Aqua-named Accent Color circles** (`Blue`..`Graphite`) with names & live swatch rings, text size (`Default` / `Large`), and `"Follow wallpaper"` toggle.
   - *Dock & Panel:* Pelipper icon size slider (`36..56 pt`), Dock visibility (`Intellihide` / `Always Show` / `Auto-hide`), Show Workspace Switcher toggle, Wingull dynamic transparency toggle.
   - *Multitasking:* Interactive 4-corner screen diagram configuring **Hot Corners** (Top-Left, Top-Right, Bottom-Left, Bottom-Right → `Do Nothing`, `Multitasking View`, `Applications Menu`, `Maximize Window`).
2. **Displays Plug:**
   - Visual proportional monitor frame showing live physical resolution (`1024×768`, `1920×1080`, etc.) and output name (`VirtIO-GPU` / `UEFI GOP`).
   - Live Q16.16 Retina Scale (`100%`, `125%`, `150%`, `200%`), **Night Light** switch + warmth slider.
3. **Keyboard Plug:**
   - **Layout & Typing:** Key repeat enable switch, Repeat Delay slider, Repeat Speed slider.
   - **Shortcuts:** Clean two-column elementary shortcut reference (`Super` → Applications, `Super+S` → Multitasking View, `Super+Left/Right` → Workspaces, `Super+1..9` → Dock apps, `Alt+Tab` → Switch Windows, `Alt+F4` → Close Window, `Ctrl+Alt+T` → Open Terminal).
4. **Mouse & Touchpad Plug:**
   - Primary button (`Left` / `Right`), Pointer Speed slider, Natural Scrolling switch, Double-click speed.
5. **Notifications Plug:**
   - Global **Do Not Disturb** switch (synced live with Wingull Notifications indicator!) + notification preview bubble test button + per-app notification toggles.
6. **Network Plug:**
   - Live wired VirtIO-Net interface card: status badge (`Connected` / `Offline`), IPv4 address, gateway, DNS, and live TX/RX telemetry from `network.exe`.
7. **Applications Plug (Capability Transparency!):**
   - **Default Apps:** Terminal (`Terminal.app`), Text Editor (`Code.app`), File Manager (`Files.app`).
   - **Installed `.app` Permissions Inspector:** Scans `/apps/*.app`, shows each app's real icon, version/identifier, runtime (`Native EXE` vs `Isolated Kahlua`), and exact `app.toml` permissions (`console_stream`, `storage_folder`, `system_settings`, or `"Sandboxed — Zero Extra Capabilities"`) — showcasing Ruby's capability security model directly to the user!
8. **Date & Time Plug:**
   - Time format `ModeButtons` (`12-Hour` | `24-Hour`), Show Date in Panel switch, Show Weekday switch, live uptime clock.
9. **System Plug (About Ruby OS):**
   - Crisp OS crest + `"Ruby OS 0.1.0 — Emerald Desktop"`.
   - Live hardware spec rows from read-only `RubySysPage` + GFS volume stats: Processor (`N-Core x86_64` / `ARM64`), Memory (`512 MiB`), Graphics (`Porygon Pure-CSD / Linear-Light 12-bit`), Storage (`Ruby HD — GFS CoW` with live used/free bar).
   - Actions: `"Run Onboarding Again…"`, `"Open System Monitor…"`, and `"Restart / Shut Down…"`.

---

## 3. Verification Gates

1. `python3 tools/mkapp.py user/apps/klink -o build/apps/Settings.app` passes strict validation.
2. Live QEMU E2E checks: search filters plugs live; Desktop appearance/accent/dock settings persist cleanly to `/settings/desktop.toml` and survive reboot; Applications plug accurately displays every installed `/apps/*.app` and its permissions; System plug displays exact live `RubySysPage` CPU/RAM values.
3. Visual `screendump` inspection of Home grid, Desktop plug, Displays plug, Applications plug, and System plug.
