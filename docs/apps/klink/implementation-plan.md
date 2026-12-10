# Klink (`/apps/Settings.app`) — Idiomatic Ruby & Emerald Implementation Plan

> **Status:** Authoritative Delta-Driven Implementation Plan  
> **Target Bundle:** `user/apps/klink/` → `/apps/Settings.app` (`runtime = "kahlua"`, Milotic UIML v1 + Scoped CSS v1 + Kahlua Lua 5.5)  
> **Normative References:** `AGENTS.md`, `docs/apps/klink/functionality-spec.md`, `docs/apps/klink/design-spec.md`, `docs/spec/15-milotic-uiml-and-css.md`, `user/milotic/runner_core.hydro`

---

## 1. Architectural Posture & Anti-Cruft Contract

Klink runs as an isolated Kahlua 5.5 `.app` process hosted on the shared read-only `milotic.exe` runner (`Own Proc`, `Own VmSpace`, `Own Job` quota, 1 MiB Kahlua heap, 2.5 MiB Milotic arena with `NODE_CAP = 1024` and `RULE_CAP = 1024`). It holds only the base graphical handles (Slots 3–6: `H_APP_WINDOW`, `H_APP_FONTS` RO, `H_APP_ICONS` RO, `H_APP_BUNDLE` RO) plus the two capabilities explicitly declared in `user/apps/klink/app.toml`: `system_settings` and `storage_folder`.

### 1.1 Native Ruby/Emerald State & Reactivity Backbone

| Concern | Idiomatic Ruby / Emerald Mechanism |
| :--- | :--- |
| **Live State Read** | `ui_sys_info()` (`NAT_UI_SYS_INFO`, `runner_core.hydro:1680`) returning `RubySysPage` hardware (`cores`, `ram_mib`, `arch`, `version`, `summary`) + live compositor/session state (`theme`, `accent`, `scale_q16`, `night_light`, `hot_corners`, `dock_intellihide`, `clock_24h`, `dnd_enabled`). |
| **Bi-Directional Live Sync** | `on_appearance_changed(theme, accent, scale_q16)` (dispatched on Porygon `ConfigureEvent` deltas) and `on_prefs_changed()` (dispatched when Emerald broadcasts `SHELL_SET_PREFS` from Wingull/Pelipper/Onboarding). |
| **Atomic Persistence** | `ui_set_appearance(theme, accent, scale_q16)` → `SHELL_SET_APPEARANCE` and `ui_set_prefs(night_light, hot_corners, dock_intellihide, onboarding_done, clock_24h, dnd_enabled)` → `SHELL_SET_PREFS`, persisted atomically by `emerald.exe` into `/settings/desktop.toml` via shared `std/toml.asm`. |
| **Storage & App Discovery** | `ui_list_dir("/apps")` and `fs_volume_info()` directly over scoped GFS handles — zero central app registry. |
| **System Actions & Overlays** | `ui_notify(...)` (`SHELL_NOTIFY`), `ui_launch_app(...)`, `ui_show_dialog(...)`, `ui_show_file_chooser(...)`, `ui_show_toast(...)`, `ui_close()`. |
| **Theming & Contrast** | Strict Milotic `@token` resolution in `style.css` (`user/lib/milotic/css.hydro` + `user/lib/gfx/color.asm` 12-bit linear-light compositing) across Light/Dark + 8 Aqua 5-shade ramps. |

### 1.2 Explicit Anti-Cruft Refusal Table

Klink **must never** introduce or emulate legacy Linux/POSIX desktop daemon sprawl:

| Refused Legacy Cruft | Idiomatic Ruby / Emerald Replacement |
| :--- | :--- |
| `systemd-timedated`, `hostnamed`, `logind` | Direct `RubySysPage` read-only telemetry, Emerald session prefs (`/settings/desktop.toml`), and explicit Overseer/Emerald power actions. |
| `NetworkManager` / `D-Bus` / `ModemManager` | Userspace `network.exe` over `NetQueue` and human-readable `/settings/network.toml`. |
| `Polkit` / ambient root elevation | Explicit least-privilege handle grants declared in `app.toml` and visible in Klink's Applications Capability Inspector. |
| `GVfs` / XDG `.desktop` crawls / `dconf` / `GSettings` | Direct `/apps/*.app` directory scanning (`ui_list_dir`) and single-parser `std/toml.asm` TOML config files. |
| `PulseAudio` / `PipeWire` / `Flatpak portals` / `fwupd` / `PackageKit` / `IBus` | Scoped native services only when present in Ruby; never fabricate fake daemon IPC or browser-like UIML/CSS extensions outside `docs/spec/15-milotic-uiml-and-css.md`. |

---

## 2. Delta Audit: Current `user/apps/klink/` vs. Specs

The current implementation (`view.uiml` 702 lines, `style.css` 520 lines, `main.lua` 821 lines) already ships a working 9-plug shell with live appearance/prefs sync, `ui_sys_info()`, `fs_volume_info()`, and `ui_list_dir("/apps")`. Below are the exact visual, structural, and behavioral deltas required to reach full spec alignment.

### 2.1 Window Geometry, Clamps & Global Keyboard Ergonomics

| Area | Current State (`user/apps/klink/`) | Target Delta (`design-spec.md` & `functionality-spec.md`) |
| :--- | :--- | :--- |
| **Window size** | `view.uiml:1` sets `width="800" height="560" min-width="640" min-height="440"`. | Update to `width="830" height="520" min-width="640" min-height="500"`. |
| **Content width clamps** | `.content-area` expands unconstrained when window is maximized. | Add centered `.home-clamp` (`max-width: 800pt`) on Home Hub and `.page-clamp` (`max-width: 600pt`) inside plug detail views. |
| **Search submit (`Enter`)** | `<search-field>` binds only `on-input="on_search_input"`; pressing `Enter` does nothing. | Bind `on-submit="on_search_submit"` (already emitted by `milotic.hydro:1858` on `HID_ENTER`) to launch the top-ranked search match directly into its plug + sub-tab and clear search. |
| **Keyboard navigation (`on_key`)** | `main.lua:812` handles only `escape` when `active_page ~= "page-home"`. | Implement deterministic key handling in `on_key(key, mods)` (`MOD_CTRL = 0x04`, `MOD_ALT = 0x08`): (1) `Esc` on `page-home` with non-empty query clears `#settings-search` (`ui_set_value("settings-search", "")`) and restores Category Grid; (2) `Esc` or `Alt+Left` inside a plug returns to Home; (3) `Ctrl+Q` calls `ui_close()`. |
| **Re-entrancy & sync guards** | `sync_appearance_from_desktop()` calls `ui_set_*` directly; safe today because `ui_set_*` does not re-emit Lua events, but local state mutations should stay strictly non-re-entrant. | Keep a clean `is_syncing` guard around all `apply_*_ui` updates from `on_appearance_changed` / `on_prefs_changed` so external Wingull toggles never echo writes back to Emerald. |

### 2.2 Home Hub & Live Search Rich-List

| Area | Current State | Target Delta |
| :--- | :--- | :--- |
| **Category layout** | **3 categories** in `view.uiml:21-100`: `Personal`, `Hardware`, `Network & System`. | Split into **4 canonical categories** (`24pt` vertical gap): **Personal** (Desktop, Notifications, Applications), **Hardware** (Displays, Keyboard, Mouse & Touchpad), **Network** (Network), **System** (Date & Time, System). |
| **Icon names** | Uses `preferences-desktop-applications` (`icons.vpk` verified present) and `preferences-desktop-peripherals` (`icons.vpk` verified present). | Retain verified `icons.vpk` names (`preferences-desktop`, `preferences-system-notifications`, `preferences-desktop-applications`, `preferences-desktop-display`, `preferences-desktop-keyboard`, `preferences-desktop-peripherals`, `preferences-system-network`, `preferences-system-time`, `computer`) — zero missing VEX icons. |
| **Live search UX** | `apply_search_filter()` only hides/shows top-level grid tiles via flat keyword substrings. No breadcrumbs, no sub-tab targeting, no ranking. | Switch `#home-view-stack` (or toggle `.hidden`) between `#home-grid` (empty query) and `#home-search-results` (non-empty query):<br>• Index every plug + sub-tab + individual setting (`{ title, breadcrumb, keywords, icon, page, tab_idx, stack_id, tab_id }`, e.g., `Dark style` / `Desktop → Appearance → Dark style`).<br>• Rank prefix matches on `title` first, then substring matches, then alphabetical.<br>• Render clickable `.search-result-row` entries dynamically via `ui_clear` + `ui_add` (`32pt` plug icon, bold/primary leaf title, dimmed `Plug → Section → Setting` breadcrumb, top row marked `.search-result-top` so `Enter` target is unmistakable).<br>• Empty query hit state displays `"No Results for “<query>”"` + `"Try changing search terms."`. |

### 2.3 Per-Plug Deltas (All 9 Plugs)

#### Plug 1 — Desktop (`page-desktop`)
- **Current gaps:**
  1. `dtab-appearance`: Light & Dark miniature preview cards render only a single mini window (`view.uiml:121-147`) and omit the **Dim Wallpaper With Dark Style** toggle and **Text & Motion** card (`Text Size`, `Reduce Motion`, `Always Show Scrollbars`).
  2. `dtab-multitasking`: **Wire-protocol bug in `main.lua:591-624`** — `on_hot_corners_toggle` and `cycle_corner` pass scalar `0` or `1` to `ui_set_prefs(-1, 1, ...)`, whereas Porygon (`user/emerald/porygon/input.asm:2070`) and `protocol.asm:322` expect a **packed 4×`u8` bitfield** (`TL | (TR << 8) | (BL << 16) | (BR << 24)`, with `1 = Multitasking View`). Also, the 4 corners are plain `<button>`s rather than a visual 4-corner display diagram with corner accent glow cards.
  3. `dtab-wallpaper`: Hardcoded to 2 gradient cards whose clicks just call `select_theme(0/1)` (conflating wallpaper with Light/Dark theme), no `/wallpapers/` directory scan, no checkmark badge on active tile, no `"Import Photo…"` file chooser action, and no Solid Color tile option.
  4. `dtab-dock`: Only `dock_intellihide` persists via `ui_set_prefs`; `dock-size`, `dock-ws`, and `panel-trans` only update local text without clearly indicating session-preview status (until `PrefsRequest` extends in Phase 2).
- **Target implementation:**
  - **Appearance:** Upgrade miniature preview cards to elementary 1:1 composition (2 overlapping mini windows + frosted Pelipper dock + Wingull bar + Dim Wallpaper scrim class on `#thumb-dark`), keep all **8 Aqua swatches** (`Blue`, `Purple`, `Pink`, `Red`, `Orange`, `Yellow`, `Green`, `Graphite`) with accessible contrast dots & live badge, and add a compact `Accessibility & Motion` card (`Reduce Motion`, `Always Show Scrollbars`, `Dim Wallpaper With Dark Style`, cleanly badged where session-local).
  - **Wallpaper:** Render framed thumbnail gallery with active `4pt @accent` ring + checkmark badge, scan `/wallpapers` via `ui_list_dir` (falling back cleanly to bundled `Default Day` / `Default Night` + `Solid Color`), support `Zoom | Centered | Spanned` fill mode, and wire bottom `"Import Photo…"` to `ui_show_file_chooser(...)`.
  - **Dock & Panel:** Keep live `dock_intellihide` (`ui_set_prefs`) with clear mode semantics (`Never` vs `Intellihide` / `Auto-hide`), `Dock Icon Size` slider (`36..56 pt`), `Show Workspace Switcher`, and `Wingull Dynamic Transparency` (honestly badged `Session Preview` where compositor wire keys await Phase 2).
  - **Multitasking (Hot Corners):** Replace flat buttons with a **framed 2×2 visual 4-corner monitor diagram** (`.hotcorner-diagram` with 4 corner cards showing corner indicator pips + action cycle buttons) and **fix bitfield packing/unpacking**:
    - Pack `packed = tl | (tr << 8) | (bl << 16) | (br << 24)` on every corner edit/toggle; unpack all 4 bytes in `apply_hot_corners_ui(val)` so `ui_sys_info().hot_corners` round-trips cleanly across close/reopen and reboot!

#### Plug 2 — Displays (`page-displays`)
- **Current gaps:**
  1. Single vertical page rather than top `<mode-buttons>` (`Displays | Night Light`).
  2. Monitor frame is a dark bezel rather than a proportional elementary monitor arrangement canvas card with primary-display star indicator and color-coded identity border.
  3. **HIG defect:** Warmth slider (`#sl-night-warmth`) remains interactive when Night Light switch is OFF (`main.lua:430`), and warmth formula (`5600 - val * 32` K over `20..100`) lacks `"More Warm"` / `"Less Warm"` endpoint hints and warm-amber track styling.
- **Target implementation:**
  - Add top `<mode-buttons id="displays-tabs" items="Displays|Night Light"/>` + `<stack id="displays-stack"/>`.
  - **Displays tab:** Proportional color-coded Blueberry monitor card (`VirtIO-GPU / UEFI GOP`, primary star badge, live scale readout) + bottom bar with `Retina Scale` (`100% | 125% | 150% | 200%`), `Mirror Display` switch (disabled when 1 monitor is connected), and `Detect Displays` button (re-queries `ui_sys_info()`).
  - **Night Light tab:** Master toggle + warm-amber styled warmth slider (`20..100` mapped to `1500 K..5500 K` readout with `"More Warm"` / `"Less Warm"` labels); immediately call `ui_set_disabled("sl-night-warmth", not night_light_enabled)` whenever Night Light is toggled or synced from Wingull.

#### Plug 3 — Keyboard (`page-keyboard`)
- **Current gaps:** Single page; no **Layout** tab or live typing test field; shortcuts are a flat 8-item grid without category organization or `Ctrl+Alt+T` / `Super+Q` coverage.
- **Target implementation:**
  - Add top `<mode-buttons id="keyboard-tabs" items="Layout|Behavior|Shortcuts"/>` + `<stack id="keyboard-stack"/>`.
  - **Layout tab:** Active keyboard layout card (`English (US)` — Porygon HID seat), modifier summary (`Switch layout`, `Compose key`, `⌘ key behavior: Applications Menu`, `Caps Lock behavior: Default`), plus live `<text-field id="kb-layout-test" placeholder="Type to test your layout…"/>`.
  - **Behavior tab:** Key Repeat switch + Delay (`150..800 ms`) & Interval/Speed (`10..60 chars/s`) sliders (disabling sliders when off), Cursor Blinking + Sticky/Bounce/Slow Keys rows (marked `Session Preview` until Porygon seat prefs land), plus `<text-field id="kb-behavior-test" placeholder="Type to test your settings…"/>`.
  - **Shortcuts tab:** Clean 2-column shortcuts table organized by category (`Windows`, `Workspaces`, `Applications`, `System`) with crisp `.keycap` badges covering every real Emerald/Porygon binding (`Super`, `Super+S`, `Super+Left / Right`, `Super+Up / Down`, `Super+1..9`, `Alt+Tab`, `Alt+F4`, `Ctrl+Alt+T`, `Ctrl+Shift+C / V`).

#### Plug 4 — Mouse & Touchpad (`page-mouse`)
- **Current gaps:** Single minimal card stack with only 4 controls; missing Touchpad tapping/scroll options and Gestures reference.
- **Target implementation:**
  - Add top `<mode-buttons id="mouse-tabs" items="Clicking|Mouse|Touchpad &amp; Gestures"/>` + `<stack id="mouse-stack"/>`.
  - **Clicking:** Primary Button (`Left | Right`), Double-Click Speed (`200..700 ms`, default `400 ms`), Middle Click Paste switch.
  - **Mouse:** Pointer Speed slider (`1..10` with `Slow / Default / Fast` readout), Pointer Acceleration (`Hardware default | None | Adaptive`), Natural Scrolling switch.
  - **Touchpad & Gestures:** Tap to click + chained `Double-tap to drag` (disabled when Tap to click is off via `ui_set_disabled`), Scroll Method (`Two-finger | Edge`), Ignore while typing, and 3/4-finger workspace/Multitasking gesture summary. Clearly badge controls that are session-local previews until Porygon input prefs wire up in Phase 2.

#### Plug 5 — Notifications (`page-notifications`)
- **Current gaps:**
  1. Missing the signature purple **`Do Not Disturb is active` inline InfoBar banner** (`design-spec.md §4.5`: `#8C53CB`, white text, `notification-disabled-symbolic`).
  2. Hardcoded 3-app switch list (`System Settings`, `Files`, `Terminal`) with empty `on_app_notif_toggle` and no Bubbles / Sounds / Notification Center per-app cards or live status summaries.
- **Target implementation:**
  - **Global DND Banner (`#dnd-banner`):** Hidden when DND is OFF; revealed immediately in `apply_dnd_ui()` whenever DND is enabled either from Klink or externally from Wingull Quick Settings.
  - **Global DND Switch + Test Notification Card:** Retain bidirectional `ui_set_prefs(..., dnd_enabled)` sync and `"Send Test Notification"` (`ui_notify(...)`).
  - **Per-App Cards (`#notif-apps-list`):** Populate dynamically from `/apps/*.app` (with fallback catalog), showing per-app `Bubbles`, `Sounds`, and `Notification Center` controls + compact visual style preview tiles (Light/Dark token-reactive) and live summary subtitles (`"Bubbles, Notification Center"` / `"Disabled"`).

#### Plug 6 — Network (`page-network`)
- **Current gaps:** Single static card; lacks structured interface header (`48pt` icon + `H2` title + status pill) and live TX/RX telemetry row.
- **Target implementation:**
  - Upgrade to elementary `SettingsPage` Wired card (`48pt` `network-wired` icon, `Wired Ethernet — virtio-net0`, green semantic `Connected` pill, monospace `IPv4 Address`, `Subnet Mask`, `Default Gateway`, `DNS Resolver`, `Traffic (↑ Sent / ↓ Received)` row, and `network.exe` over `NetQueue` + TLS 1.3 + Zero Ambient Sockets capability summary).
  - Keep read-only badge explicit until `ui_net_info()` bridges live `network.exe` stats in Phase 2.

#### Plug 7 — Applications (`page-applications`)
- **Current gaps:**
  1. Defaults card displays static labels rather than selectable default slots.
  2. Installed `/apps/*.app` list displays a single badge per row without exposing the 4 mandatory base sandbox slots (`H_APP_WINDOW`, `H_APP_FONTS`, `H_APP_ICONS`, `H_APP_BUNDLE`) or a dedicated per-app Capability Transparency Inspector detail view.
- **Target implementation:**
  - Add top `<mode-buttons id="apps-tabs" items="Defaults|Installed Apps &amp; Capabilities"/>` + `<stack id="apps-stack"/>`.
  - **Defaults tab:** 2-column homogeneous grid (`Terminal`, `Text Editor`, `File Manager`, `Image Viewer`, `System Monitor`) displaying real VEX icons and active bundle names.
  - **Installed Apps & Capabilities tab:** Live scan of `/apps/*.app` (`ui_list_dir("/apps")`) with refresh button and count badge. Clicking any app row opens/updates an inline **Capability Transparency Inspector card** showing:
    - Bundle name, size (`format_bytes`), and runtime pill (`Native EXE` vs `Isolated Kahlua — Own Proc & VmSpace`).
    - **Base Least-Privilege Grants (Always Enforced):** `Window Surface (Slot 3)`, `System Fonts RO (Slot 4)`, `System Icons RO (Slot 5)`, `Own App Bundle RO (Slot 6)`.
    - **Declared Extra Capabilities (`app.toml`):** Explicit chips for `system_settings`, `storage_folder`, `console_stream`, or green **"Sandboxed — Zero Extra Capabilities"** pill.

#### Plug 8 — Date & Time (`page-datetime`)
- **Current gaps:**
  1. Missing `SettingsPage` header (`48pt` `preferences-system-time` icon + live clock format readout).
  2. **HIG defect:** Unchecking `Show Date in Panel` (`sw-show-date`) does **not** disable `Show Day of Week` (`sw-show-weekday`).
  3. Missing `Show Week Numbers` toggle and Time Zone / RTC synchronization status card.
- **Target implementation:**
  - Wrap inside `.page-clamp` (`max-width: 600pt`) with `SettingsPage` header.
  - Keep live-synced `12-Hour | 24-Hour` `<mode-buttons>` (`ui_set_prefs(..., clock_24h, -1)` + `on_prefs_changed` sync with Wingull).
  - Enforce `ui_set_disabled("sw-show-weekday", not checked)` inside `on_show_date_toggle(checked)`.
  - Add `Show Week Numbers` switch and concise `Time Zone & Clock Source` card (`UTC · Bare-metal RTC / Monotonic Clock`).

#### Plug 9 — System (`page-system`)
- **Current gaps:**
  1. Single vertical page rather than `Operating System | Hardware` tabs.
  2. Missing **`Restore Default Settings…`** button with forgiving Pantheon confirmation modal (`ui_show_dialog`).
  3. Storage bar uses hardcoded `16.0 MiB` constant without surfacing `used_bytes` cleanly when `fs_volume_info()` returns live stats.
- **Target implementation:**
  - Add top `<mode-buttons id="system-tabs" items="Operating System|Hardware"/>` + `<stack id="system-stack"/>`.
  - **Operating System tab:** Circular accent-tinted OS crest + `"Ruby OS 0.1.0 — Emerald Desktop"` + live kernel/arch summary from `ui_sys_info()`, System Status card (`"Your system is up to date"`), Quick Actions (`Run Welcome Onboarding…` → `ui_set_prefs(-1,-1,-1,0,-1,-1)` + `ui_launch_app("/apps/Onboarding.app")`; `Open System Monitor…` → `ui_launch_app("/apps/Monitor.app")`), and **`Restore Default Settings…`** wired to `ui_show_dialog(...)` (destructive confirmation → atomically resets theme `0`, accent `0`, scale `65536`, `night_light = 0`, `hot_corners = 0`, `dock_intellihide = 1`, `clock_24h = 1`, `dnd_enabled = 0`).
  - **Hardware tab:** Two-column hero (`computer` VEX icon + live `RubySysPage` Architecture, Processor cores, Memory MiB, Graphics `Porygon Pure-CSD · 12-bit Linear-Light`, and GFS CoW Storage `<progress-bar>` populated from `fs_volume_info()`).

---

## 3. Bounded Resource & Spec-15 Compliance Budget

All Phase 1 changes live strictly inside `user/apps/klink/{view.uiml,style.css,main.lua}` and obey `docs/spec/15-milotic-uiml-and-css.md` and `user/milotic/runner_core.hydro`:

| Constraint | Hard Cap (`runner_core.hydro` / Spec 15) | Klink Target Budget |
| :--- | ---: | ---: |
| Live UIML nodes (including dynamic search & app rows) | `1,024` (`NODE_CAP` in `runner_core.hydro:42`) | `<= 620` static + `<= 80` dynamic (`< 700` total) |
| Compiled CSS rules (`system.css` + `style.css`) | `1,024` (`RULE_CAP`) | `<= 320` combined rules |
| UIML tags & CSS properties | Strictly the 24 tags / 26 properties in Spec 15 | 0 new tags, 0 forbidden selectors (`a b`, `+`, `:not()`, `::before`) |
| Hardcoded chrome hex colors | Forbidden (except swatch/preview artwork & semantic status pills) | 100% `@token` chrome, text, borders, cards, and hover/active states |
| Kahlua callback fuel | `500,000` instructions (`KAHLUA_CALLBACK_FUEL`) | O(N) search over ~65 indexed items (`< 15,000` instructions per keystroke) |

---

## 4. Phased Delivery Plan

### Phase 1 — Pure Klink Upgrade (`user/apps/klink/{view.uiml,style.css,main.lua}`)
Zero kernel, protocol, or runner changes required:
1. **Shell & Search:** Resize window to `830×520` (`min-height: 500`), add `.home-clamp` (`800pt`) / `.page-clamp` (`600pt`), split Home Hub into **4 categories** (`Personal`, `Hardware`, `Network`, `System`), build deep `Plug → Section → Setting` search rich-list with `Enter` top-match launch (`on-submit`), `Esc` clear/back, `Alt+Left` back, and `Ctrl+Q` quit.
2. **Desktop & Displays:** Upgrade Light/Dark miniature previews, fix **4-corner `hot_corners` `u32` bitfield packing/unpacking** + visual 4-corner diagram, upgrade Wallpaper gallery (`ui_list_dir("/wallpapers")` + `ui_show_file_chooser`), split Displays into `Displays | Night Light` tabs with dependent `ui_set_disabled` on warmth slider.
3. **Input, Notifications & Network:** Add `Layout | Behavior | Shortcuts` tabs + test entries in Keyboard, `Clicking | Mouse | Touchpad & Gestures` tabs in Mouse & Touchpad, add purple live-synced DND InfoBar banner + per-app notification cards in Notifications, and polish Wired `virtio-net0` card in Network.
4. **Applications, Date & Time, System:** Add `Defaults | Installed Apps & Capabilities` tabs with interactive Capability Transparency Inspector in Applications, add `SettingsPage` header + dependent `sw-show-weekday` disable in Date & Time, and split System into `Operating System | Hardware` with forgiving `"Restore Default Settings…"` modal (`ui_show_dialog`).

### Phase 2 — Optional Emerald / Milotic Runner Extensions (Follow-Up Wave)
Only after Phase 1 is verified green:
1. Extend `PrefsRequest` (`user/lib/emerald/protocol.asm`) + `/settings/desktop.toml` (`session_core.hydro`) for `dock_icon_size`, `panel_translucency`, `show_date`, `show_weekday`, and `reduce_motion`.
2. Expose live `network.exe` IP/TX/RX telemetry via a scoped `ui_net_info()` host binding in `runner_core.hydro`.
3. Parse real `app.toml` metadata from `/apps/*.app` inside `runner_core.hydro` (via `std/toml.asm`) so Klink's Applications Capability Inspector requires zero static `known_apps` fallback entries.
4. Wire `settings://<path>` deep-link URI argument forwarding from Emerald/Wingull Quick Settings into Klink's `on_open_uri(uri)` Lua hook.

---

## 5. Step 6 Validation Checklist

Every item below must pass with real command output and visual inspection before claiming completion:

### 5.1 Static, Bundle & Dual-Arch Build Gates
- [ ] `python3 tools/mkapp.py user/apps/klink -o build/apps/Settings.app` succeeds with zero UIML/CSS parse warnings and valid `app.toml`.
- [ ] `make check` passes (`kyogre check --contracts --target sysv_x64,aapcs64`, kernel `G0`–`G5` gates intact).
- [ ] `make all` builds cleanly for both `x86_64` and `aarch64` with `0` RWX pages.
- [ ] Verify static + dynamic node count stays strictly `< 1,024` (`NODE_CAP`) even with full search results or `/apps` list populated.

### 5.2 Window Geometry, Home Hub & Live Search Checks
- [ ] Window opens at `830 × 520 pt` (`min 640 × 500 pt`) with close-left / maximize-right CSD chrome and centered `"System Settings"` title.
- [ ] Home Hub displays **4 distinct categories** in exact order: `Personal` (3), `Hardware` (3), `Network` (1), `System` (2), clamped to `800 pt`, with frameless VEX icon tiles.
- [ ] Typing `"warm"`, `"accent"`, `"corner"`, `"dnd"`, `"clock"`, or `"ram"` replaces the grid with ranked rich-list results showing `Plug → Section → Setting` breadcrumbs.
- [ ] Pressing **`Enter`** in `Search Settings` immediately opens the top-ranked match directly on its target sub-tab (e.g., `"night"` → Displays → Night Light; `"corner"` → Desktop → Multitasking) and clears the search field.
- [ ] Pressing **`Esc`** while a search query is active clears the query and restores the 4-category Home grid; pressing **`Esc`** or **`Alt+Left`** inside any plug returns to Home; **`Ctrl+Q`** closes Klink cleanly.
- [ ] Nonsense query (e.g. `"zzzz"`) shows `"No Results for “zzzz”"` placeholder cleanly.

### 5.3 All 9 Plugs Functional & Visual Verification
- [ ] **Desktop:** Light/Dark miniature preview cards switch live across Klink + Porygon + Wingull + Pelipper; all 8 Aqua swatches re-tint live; Hot Corners 4-corner diagram packs/unpacks `TL|TR<<8|BL<<16|BR<<24` faithfully; Wallpaper tab scans `/wallpapers` and `"Import Photo…"` opens File Chooser.
- [ ] **Displays:** `Displays | Night Light` tabs switch cleanly; Retina Scale (`100%`–`200%`) resizes live; turning Night Light OFF immediately disables the warmth slider (`ui_set_disabled`), and turning it ON re-enables it and applies Porygon warmth tint.
- [ ] **Keyboard:** `Layout | Behavior | Shortcuts` tabs render cleanly; typing works in both test `<text-field>`s; Key Repeat toggle disables/enables delay & speed sliders; 2-column shortcuts show crisp `.keycap` badges.
- [ ] **Mouse & Touchpad:** `Clicking | Mouse | Touchpad & Gestures` tabs render cleanly; Tap to click disables/enables chained Double-tap drag.
- [ ] **Notifications:** Enabling DND reveals the purple `#8C53CB` `"Do Not Disturb is active"` banner immediately; `"Send Test Notification"` emits live `SHELL_NOTIFY` banner to Wingull when DND is off and is suppressed when DND is on; per-app cards update live status summaries.
- [ ] **Network:** Wired `virtio-net0` card renders cleanly with `network.exe` over `NetQueue` details and `Connected` semantic badge.
- [ ] **Applications:** `Defaults | Installed Apps & Capabilities` tabs render cleanly; `/apps/*.app` live scan populates every installed bundle; clicking an app inspects its 4 base sandbox slots + declared `app.toml` permissions (`Sandboxed` vs elevated).
- [ ] **Date & Time:** `12-Hour | 24-Hour` toggles Wingull clock live; unchecking `Show Date in Panel` immediately disables `Show Day of Week`.
- [ ] **System:** `Operating System | Hardware` tabs display live `RubySysPage` CPU/RAM/arch and `fs_volume_info()` GFS CoW storage bar; `"Run Welcome Onboarding…"` launches `Onboarding.app`; `"Open System Monitor…"` launches `Monitor.app`; `"Restore Default Settings…"` shows forgiving confirmation dialog and resets `/settings/desktop.toml` defaults on confirm.

### 5.4 Real-Time Bi-Directional Sync & Persistence Matrix (QEMU E2E)
- [ ] **Live Wingull → Klink Sync (while Klink stays open):**
  - Toggle **Dark Style** in Wingull Quick Settings → Klink repaints Dark immediately, Desktop → Appearance highlights Dark card (`on_appearance_changed`).
  - Toggle **Night Light** in Wingull → Displays → Night Light switch & warmth slider sensitivity update immediately (`on_prefs_changed`).
  - Toggle **Do Not Disturb** in Wingull → Notifications switch flips AND purple DND banner slides in/out immediately (`on_prefs_changed`).
  - Toggle **12h/24h Clock** externally → Date & Time `mode-buttons` and preview text update immediately (`on_prefs_changed`).
- [ ] **Close / Reopen Persistence:** Change Theme (`Dark`), Accent (`Purple`), Scale (`125%`), Night Light (`60`), Hot Corners (`BL=1`), Dock Intellihide (`false`), Clock (`12-Hour`), and DND (`true`) in Klink → close Klink (`Ctrl+Q`) → reopen `/apps/Settings.app` → every control initializes to the exact saved values via `ui_sys_info()`.
- [ ] **Reboot Persistence (`/settings/desktop.toml`):** Reboot QEMU → reopen `/apps/Settings.app` → verify all saved values survived via GFS `/settings/desktop.toml`.
- [ ] **Visual `screendump` Inspection (Light + Dark Themes):** Inspect captured frames for zero text clipping, zero overlapping controls, crisp 1px borders, WCAG contrast on all 8 Aqua accents, and clean framing at `830×520` and maximized geometry.
