# Klink (`/apps/Settings.app`) — Functionality Specification

> **Status:** Authoritative Clean-Room Functional Specification
> **Target Component:** Klink (`user/apps/klink/` → `/apps/Settings.app`), running on Milotic (UIML + CSS + Kahlua) under the Emerald desktop session and Porygon compositor.
> **Behavioral Baseline:** 1:1 user-facing functional parity with elementary OS 8 System Settings (Switchboard) and its 9 core settings panes, adapted cleanly to Ruby's capability model and TOML configuration architecture.

---

## Table of Contents

1. [Design Principles & HIG Invariants](#1-design-principles--hig-invariants)
2. [Shell Architecture, Navigation & Search](#2-shell-architecture-navigation--search)
3. [Real-Time State Reactivity & Persistence](#3-real-time-state-reactivity--persistence)
4. [Per-Plug Functional Specifications](#4-per-plug-functional-specifications)
   - 4.1 [Desktop](#41-desktop)
   - 4.2 [Displays](#42-displays)
   - 4.3 [Keyboard](#43-keyboard)
   - 4.4 [Mouse & Touchpad](#44-mouse--touchpad)
   - 4.5 [Notifications](#45-notifications)
   - 4.6 [Network](#46-network)
   - 4.7 [Applications](#47-applications)
   - 4.8 [Date & Time](#48-date--time)
   - 4.9 [System](#49-system)
5. [Deep-Link URI Routing Table](#5-deep-link-uri-routing-table)
6. [Complete Search Index Matrix](#6-complete-search-index-matrix)

---

## 1. Design Principles & HIG Invariants

1. **Instant Apply Everywhere (No "Apply" or "Save" Buttons):**
   - Every toggle, radio button, dropdown, font/color picker, and slider takes effect immediately and persists automatically to disk (`/settings/desktop.toml`, `/settings/network.toml`, or the relevant subsystem service).
   - **Explicit Safety Exceptions:**
     - **Display layout, resolution, rotation, and mirroring** stage edits on the visual arrangement canvas and require an explicit **Apply** click (with automatic revert safety if unconfirmed) so an incompatible mode cannot leave the screen unusable.
     - **Device Name (Hostname)** edits commit on `Enter` or clicking the inline save icon inside the text field, avoiding partial-string hostname mutations while typing.
     - **Destructive Actions** (restoring factory defaults, resetting proxy configuration, restarting into firmware setup) require a forgiving confirmation modal with a clearly styled destructive confirmation button and a `Cancel` action.
2. **Direct Manipulation & Forgiving Recovery:**
   - Wallpapers and startup `.app` bundles can be imported via drag-and-drop directly onto their list/grid surfaces.
   - Deleting a user wallpaper is non-destructive until confirmed: it removes the tile immediately and presents an in-view `Undo` toast, committing trash only on toast dismissal, a subsequent deletion, or leaving the pane.
3. **Zero Shared Failure Domains, Single-Instance Ergonomics:**
   - Klink runs as a single logical Settings window (`settings://` URI handler). Launching Settings again or activating a `settings://…` link from Wingull Quick Settings, notifications, or another app raises the existing window and navigates directly to the requested plug and subsection.
4. **Plain-English Copy & Scannable Structure:**
   - Controls pair concise title labels with optional dimmed explanatory secondary text, follow 6pt/12pt HIG rhythm, and disable dependent controls whenever their parent toggle is off rather than silently ignoring input.

---

## 2. Shell Architecture, Navigation & Search

### 2.1 Window Lifecycle & Geometry Persistence

- **Default Window Size:** `830 × 520` logical pixels (`min-height: 500`, resizable).
- **Persisted Shell State:** Window width, window height, maximized state, and the shared sidebar divider position (`sidebar_position`) across all split-pane plugs (Desktop, Mouse & Touchpad, Notifications, Network, Applications).
- **Window Title:** Dynamically tracks the active page — `"All Settings"` on the Home grid and the plug's display name (e.g., `"Desktop"`, `"Displays"`) when inside a plug.
- **Shutdown Hook:** Closing the window (`Ctrl+Q` or window close button) invokes the active plug's `hidden()` lifecycle hook before exiting so pending tasks (e.g., thumbnail generation cancellation, pending wallpaper trash commits) finalize cleanly.

### 2.2 Home View — Categorized Icon Grid

When opened without a deep link, Klink displays the **All Settings** Home view inside a vertically scrollable, centered container (`max-width: 800px`):

- **Four Fixed Category Sections** (always rendered in this exact order; empty categories are hidden automatically):
  1. **Personal** — *Applications*, *Desktop*, *Notifications*
  2. **Hardware** — *Displays*, *Keyboard*, *Mouse & Touchpad*
  3. **Network & Wireless** — *Network*
  4. **Administration** — *Date & Time*, *System*
- **Sorting Within Categories:** Plug tiles are sorted alphabetically by display name.
- **Grid Layout:** Homogeneous flow grid with up to **5 tiles per row**, `12px` horizontal and vertical spacing. Each tile contains a large icon (`32px`/`48px` crisp VEX) on the left and a left-aligned wrapping label on the right, with the plug's short description as its hover tooltip. All tiles share a uniform horizontal size group.
- **Activation:** Single-click (or keyboard focus + `Enter`/`Space`) opens the plug.
- **Empty State:** If zero plugs are discoverable, the grid is replaced by a warning placeholder (`"No Settings Found"` — `"Install settings plugins and re-launch System Settings."`) and the search box is disabled.

### 2.3 Plug Activation, Navigation Stack & Return Controls

- **Navigation Stack:** Selecting a plug pushes its page onto a two-level (or nested, e.g., Firmware release details) navigation stack with a smooth horizontal slide transition.
  - **Direct Launch Exception:** When Klink is launched directly to a `settings://` URI, the initial transition animation is disabled so the target pane opens instantaneously; subsequent Back navigation re-enables transitions.
- **Plug Lifecycle Hooks:**
  - `shown()` runs whenever a plug becomes the visible top page (e.g., refreshing wallpaper directory contents, re-evaluating notification-capable apps).
  - `hidden()` runs whenever the user navigates away from a plug or closes the window (e.g., cancelling background thumbnail jobs, flushing pending undo-toast deletions).
- **Header Chrome Inside Plugs:**
  - **Split-Pane Plugs** (Desktop, Mouse & Touchpad, Notifications, Network, Applications): Left sidebar header hosts the window close button and the **BackButton** (`← All Settings`); right content pane header displays the active page's large icon, `H2` title, optional description, optional header toggle switch (Network devices / Proxy), and window maximize button.
  - **Top-Switcher Plugs** (Displays, Keyboard, System): Full-width flat header bar with close button + **BackButton** on the left, a centered homogeneous segmented tab switcher (`StackSwitcher`) in the middle, and maximize button on the right.
  - **Single-Page Plugs** (Date & Time): Full-width flat header bar with close button + **BackButton** on the left, no center title, and maximize button on the right, above a centered `SettingsPage` header and scrollable content clamp (`max-width: 600px`).
- **Keyboard & Pointer Back Navigation:**
  - Clicking the **BackButton** (`← All Settings`), pressing **`Alt+Left`**, or pressing a mouse Back button pops the current page back to **All Settings** (or pops a nested subpage first, such as Firmware release details).
  - **`Esc` Precedence (Deterministic):**
    1. If capturing a new keyboard shortcut → cancel capture and restore system shortcuts.
    2. If a modal dialog or popover menu is open → close the modal/popover.
    3. If on Home with non-empty text in `Search Settings` → clear the search text and restore the Category Grid.
    4. If inside a plug's sidebar search (`Notifications`, `Applications`) with an active search bar → clear query and collapse the search bar.
    5. Otherwise, if inside a plug (or nested subpage) → navigate back (`pop` to previous page / **All Settings**).
  - **`Ctrl+Q`:** Quits Klink cleanly from any view.

### 2.4 Live Search Semantics

The Home view HeaderBar centers a `Search Settings` entry (`max-width: 800px`).

- **Type-to-Search Anywhere on Home:** While on **All Settings**, pressing any printable character (with no modifiers or with `Shift`) or the `Down` arrow automatically focuses the search entry and forwards the keystroke so the user never has to click the search box first.
- **Instant View Switching:**
  - Empty query → displays the **Category Grid** (crossfade transition).
  - Non-empty query → immediately switches to the **Search Results List**.
- **Indexed Entries (Shallow + Deep):** On startup, Klink indexes every plug's top-level name *plus* all deep setting paths exposed by each plug in breadcrumb form (`Plug → Section` and `Plug → Section → Setting`), mapped to their destination `settings://` URI and internal subpage/tab identifier.
- **Matching & Ranking:**
  - Case-insensitive substring matching against the leaf setting label (and breadcrumb keywords so typing either `"Dark"` or `"Desktop Dark"` yields accurate results).
  - **Sort Order:** Items whose leaf label *starts with* the query rank first; remaining substring matches follow; ties break alphabetically.
  - Selection resets on each keystroke while keeping the top row primed for `Enter`.
- **Result Row Presentation & Highlighting:**
  - Left: Plug's large icon.
  - Top line: Leaf setting title (e.g., `Dark style`), with every case-insensitive occurrence of the query highlighted in **bold**.
  - Bottom line (small, dimmed, middle-ellipsized): Full breadcrumb path (e.g., `Desktop → Appearance → Dark style`), also with matching substrings highlighted in **bold**.
- **Keyboard Flow:**
  - `Enter` inside the search entry immediately activates the **top visible match**.
  - `Down` arrow moves focus from the search entry into the result list for `Up`/`Down` navigation and `Enter` activation.
  - `Esc` clears the search entry and immediately returns to the Category Grid.
- **Activation Behavior:** Activating a search result resolves its `settings://` path, pushes the target plug, invokes `search_callback(section)` to select the exact tab/sidebar page, and clears the search box so returning Home shows the clean Category Grid.
- **No Results State:** Displays a placeholder with a magnifying-glass icon, title `"No Results for “<query>”"`, and description `"Try changing search terms."`.

### 2.5 Deep-Link URI Resolution (`settings://`)

- Incoming `settings://<path>` URIs strip the `settings://` prefix and any trailing `/`.
- Resolution checks every plug's registered URI map for an exact match.
- **Hierarchical Fallback:** If `<a/b/c>` has no exact match, the shell trims the last path segment and retries `<a/b>`, then `<a>`. If nothing matches, Klink logs a warning and falls back to **All Settings**.

---

## 3. Real-Time State Reactivity & Persistence

### 3.1 Live State Read on Open

- Every control initializes from the authoritative live system state rather than cached UI defaults:
  - Desktop/Shell preferences from `/settings/desktop.toml` and live Emerald/Wingull/Pelipper state.
  - Display topology, modes, scales, Night Light, and color filters from Porygon compositor state.
  - Input device settings, keymaps, and shortcuts from Porygon seat state.
  - Notification rules and Do Not Disturb from the Emerald notification service.
  - Wired/network status, addresses, routes, DNS, and byte counters from `network.exe`.
  - Installed `.app` bundles, MIME/scheme defaults, startup entries, and capability overrides directly from `/apps/*.app` and policy storage.
  - Clock format, timezone, and RTC/NTP state from the system time service.
  - Hardware and OS specs from live kernel/sysinfo queries.

### 3.2 External Change Subscriptions (Bi-Directional Sync)

While Klink is open, it subscribes to live change notifications from the desktop session and services so UI controls update instantaneously without reopening the app:

| External Trigger (Wingull / Pelipper / Hotkeys / Hardware) | Immediate Klink UI Reaction |
| :--- | :--- |
| **Dark Style** toggled in Wingull Quick Settings or by Dark Schedule | Appearance Light/Dark preview card selection updates; Klink's own Milotic theme switches live; Notifications preview cards switch light/dark artwork; System Hardware switches to dark OEM logo if provided. |
| **Accent Color** changed externally or via wallpaper auto-accent | Appearance accent swatch selection updates; Klink's own Milotic accent tokens re-tint immediately. |
| **Wallpaper** changed via Files ("Set as Wallpaper") or another app | Appearance's Light and Dark Desktop Preview cards immediately reload the new image (or solid color) and dimming state; Wallpaper grid updates checked tile on next `shown()` or live notification. |
| **Retina Scale / Monitor Hotplug / Mode Switch** (`Super+P` or cable plug) | Displays canvas rescans monitors, updates active/inactive strip, refreshes floating monitor identity overlays, updates Mirror switch sensitivity (`monitors > 1`) and Scaling Factor selector. |
| **Night Light** toggled or snoozed ("Disabled Until Tomorrow") from Wingull | Night Light switch and dependent sensitivity (slider + schedule) update live. Conversely, any user edit in Night Light (enabling, moving warmth slider, changing schedule/times) automatically clears any active snooze state. |
| **Do Not Disturb** toggled from Wingull Notifications indicator | Notifications sidebar footer switch flips immediately AND the inline `"Do Not Disturb is active"` info banner slides open/closed in the detail pane. |
| **Clock Format** (12h/24h) changed externally | Date & Time `AM/PM` vs `24-hour` radio buttons update; timezone dropdown preview clocks immediately reformat; time pickers update format. |
| **Keyboard Layout / Input Source** switched via hotkey or Wingull indicator | Keyboard Layout active row highlight updates; layout-specific advanced options panel swaps; test entry enables/disables depending on whether XKB layout or IME is active. |
| **Network Cable Plugged/Unplugged, DHCP Lease, or Disconnect** | Sidebar device emblem (Connected/Offline/Warning/Error) and status subtitle update; Wired page swaps between `"Cable unplugged"` placeholder and IP info; IPv4/Subnet/Router/DNS/counters refresh live. |
| **Text Size / Reduce Motion / Scrollbar Mode** changed externally | Text slider + spinbutton and Appearance toggles update immediately. |

### 3.3 Persistence & Debouncing Rules

- **Immediate Atomic Write:** Discrete controls (switches, radios, dropdowns, shortcut updates) commit immediately to their backing store and broadcast the change to Emerald/Porygon/Wingull/Pelipper.
- **Debounced Continuous Sliders:** Expensive global relayout operations — specifically **Desktop → Text → Size** (`text_scaling_factor`) — debounce writes by **300 ms** while dragging so the slider remains responsive without thrashing font caches on every pixel of pointer movement.
- **Non-Re-Entrant Sync Guards:** Whenever an external signal updates a widget (e.g., minute tick updating Date/Time pickers, device state updating Network toggle, loading Wallpaper picture options), internal sync guards prevent echoing redundant writes back to the backend.

---

## 4. Per-Plug Functional Specifications

---

### 4.1 Desktop

- **Category:** Personal (`preferences-desktop`)
- **Description:** *"Configure the dock, hot corners, and change wallpaper"*
- **Layout:** Horizontal split pane with persistent `SettingsSidebar` on the left and `SettingsPage` stack on the right.
- **Subpages (in sidebar order):**
  1. **Appearance** (`preferences-desktop-theme`)
  2. **Wallpaper** (`preferences-desktop-wallpaper`)
  3. **Text** (`preferences-desktop-font`)
  4. **Dock & Panel** (`preferences-desktop`)
  5. **Multitasking** (`preferences-desktop-workspaces`)

#### 4.1.1 Appearance
- **Header Description:** *"Apps may follow these preferences, but can choose their own accents or style."*
- **Color Scheme Preview Cards:**
  - Two side-by-side selectable image-radio cards: **Default** (Light) and **Dark**.
  - Each card renders a live miniature **Desktop Preview** matching the current monitor's aspect ratio: live current wallpaper (or solid color fill), simulated Wingull top bar, floating Pelipper dock, and two overlapping light/dark windows.
  - The Dark preview dynamically applies visual wallpaper dimming when *"Dim Wallpaper With Dark Style"* is enabled.
- **Dim Wallpaper With Dark Style:** Switch row directly below the preview cards; immediately toggles wallpaper darkening when Dark Style is active.
- **Schedule (Automatic Dark Style):** Radio group under `"Schedule"`:
  - `Disabled`
  - `Sunset to Sunrise` (uses local solar schedule)
  - Manual time range radio containing inline `From:` and `To:` time pickers (the time pickers are sensitive only when the manual radio is active; persisted as fractional hours `[0.0, 24.0)`).
- **Accent Color:** Horizontal row of circular radio swatches with tooltips:
  - **Emerald Calibrated Aqua Accents:** `Blue`, `Purple`, `Pink`, `Red`, `Orange`, `Yellow`, `Green`, `Graphite` (matching Ruby's Aqua-named calibrated `100/300/500/700/900` Light/Dark ramps), plus **`Automatic based on wallpaper`** (derives accent from the dominant wallpaper hue).
  - Selecting any swatch updates the entire desktop and Klink's own controls live.
- **Accessibility & Motion Card:** Boxed two-row card with separators:
  - **Reduce Motion** — *"Disable animations in the window manager and some other interface elements."* (Maps to `reduce` vs `no-preference`).
  - **Always Show Scrollbars** — *"Scrollbars will take up space, even when not in use."* (Inverts overlay-scrolling).

#### 4.1.2 Wallpaper
- **Wallpaper Grid:**
  - Framed scrollable grid (`max_columns = 5`), single-click activation, tiles locked to the active monitor's aspect ratio (`256×144` base thumbnail scaled by display scale factor).
  - **Active Indicator:** Selected tile displays a crossfading top-left checkmark badge and checked outline. Clicking a tile applies it immediately as the desktop and lock-screen background.
  - **Ordering:** User-imported wallpapers appear first (sorted newest-first by creation timestamp, then alphabetically by filename), followed by system wallpapers, with the **Solid Color** tile always appended last.
  - **EXIF Artist Tooltip:** If an image contains an `Artist` EXIF tag, hovering displays `"Artist: <name>"`.
  - **Drag-and-Drop Import:** Dropping one or more valid image files onto the grid copies them into the user wallpaper library and inserts them into the grid; invalid file types trigger a system alert beep and are ignored.
  - **Context Menu & Non-Destructive Delete:** Right-click, touch long-press (offset away from the finger), `Shift+F10`, or `Menu` key on a wallpaper opens a popover with **`Remove`** (disabled for read-only system wallpapers and absent on the Solid Color tile).
    - Activating `Remove` hides the tile from the grid immediately and shows an overlay toast: `"Wallpaper Deleted"` with an **`Undo`** action.
    - Clicking `Undo` restores the tile in sorted position.
    - Dismissing the toast, deleting another wallpaper, or leaving the Desktop plug (`hidden()`) permanently trashes the file.
- **Bottom Action Bar (inside frame):**
  - Left: **`Import Photo…`** button opening a multi-select modal file dialog filtered to `image/*` (accept label: `"Import"`, title: `"Import Photos"`).
  - Right:
    - **Picture Mode Dropdown:** `Centered`, `Zoom` (default), `Spanned`. Disabled when the Solid Color tile is active (`picture-options = "none"`). Changing the mode while Solid Color is active restores focus and selection to the previously active photo wallpaper.
    - **Solid Color Picker Button:** Opening and choosing a color updates the Solid Color tile swatch, selects it as active, disables the Picture Mode dropdown, and applies the solid color background immediately.

#### 4.1.3 Text
- **Interface Font:** Family-level font dialog button showing a live preview in the chosen face (default: `Inter`, base size `9pt`); description: *"The default font used throughout the operating system."*
- **Monospace Font:** Family-level font dialog button filtered strictly to monospace families (default: `Roboto Mono`, base size `10pt`); description: *"Used in Code and Terminal for example."*
- **Size (Text Scaling):**
  - Horizontal slider ranging from `0.75` to `1.50` (step `0.05`) with top reference tick marks at `1.0` (default) and `1.25`.
  - Synchronized numeric spinbutton on the right (`step: 0.25`, `2` decimal places).
  - Changes apply live with a **300 ms debounce** while dragging.

#### 4.1.4 Dock & Panel (Pelipper & Wingull)
- **Dock Icon Size:** Three horizontal visual radio buttons depicting scaled dock icon silhouettes:
  - `Small` (`32px`), `Default` (`48px`), `Large` (`64px`).
  - If an external non-standard size is configured, none of the three presets shows active until the user picks one.
- **Hide Dock (Pelipper Intellihide):** Radio group of 5 modes:
  1. `Never`
  2. `When the focused window is maximized`
  3. `When the focused window overlaps the dock`
  4. `When any window overlaps the dock`
  5. `When not being used` (always autohide; reveals on screen-edge pressure)
- **Panel Translucency (Wingull):** Switch row — *"Automatically transparent or opaque based on the wallpaper"*.
- **Panel Scroll (Wingull):** Switch row — *"Scroll on the panel to switch workspaces"*.
- **Show in Panel:** Checkboxes for optional top-bar indicators:
  - `Accessibility` (Quick Settings accessibility submenu visibility)
  - `Caps Lock ⇪`
  - `Num Lock`
- *(Multi-Monitor Note: When multiple displays are active, Pelipper dock display placement follows the primary display or configured display preference in `/settings/desktop.toml`.)*

#### 4.1.5 Multitasking
- **Hot Corners (`"When the pointer enters a display corner"`):**
  - Four rows: `Top Left`, `Top Right`, `Bottom Left`, `Bottom Right`, each paired with a mini monitor-corner diagram card and an action dropdown:
    - `Do nothing`
    - `Multitasking View`
    - `Maximize current window`
    - `Show Applications Menu` *(only offered on the corner matching the Wingull launcher: Top Left in LTR, Top Right in RTL)*
    - `Show all windows`
    - `Switch to previous workspace`
    - `Switch to next workspace`
    - `Switch to new workspace`
    - `Execute custom command`
  - **Custom Command Field:** Selecting `Execute custom command` smoothly slides open (`SLIDE_DOWN`) a text entry with a leading terminal icon below that corner's dropdown; edits persist immediately per corner.
- **Activate Hot Corners in fullscreen:** Switch row — *"May interfere with fullscreen video games, for example"*.
- **Move windows to a new workspace:** Horizontal pair of checkboxes:
  - `When entering fullscreen`
  - `When maximizing`

---

### 4.2 Displays

- **Category:** Hardware (`preferences-desktop-display`)
- **Description:** *"Configure resolution and position of monitors and projectors"*
- **Layout:** Flat HeaderBar with centered homogeneous tab switcher: **Displays**, **Night Light**, **Filters**.

#### 4.2.1 Displays Tab
- **Interactive Monitor Arrangement Canvas:**
  - Displays all connected monitors proportionally scaled to fit the canvas with `24px` margin.
  - Each monitor card receives a distinct color from a 7-color pastel palette (Blueberry, Strawberry, Orange, Banana, Lime, Grape, Cocoa) and shows its human-readable name (or `"Mirrored Display"` when cloned).
  - **Floating Identity Badges:** While the Displays tab is mapped and not mirrored, Porygon shows a matching color-coded corner label overlay on each physical monitor so users can identify physical screens immediately; overlays are destroyed as soon as the user switches tabs or leaves the plug.
  - **Inactive Monitors Strip:** Disabled monitors appear as dimmed `96×96` tiles stacked along the left edge of the canvas and can be re-enabled from their gear menu.
  - **Drag-to-Arrange (Multi-Monitor):**
    - Dragging an active monitor moves it in logical monitor coordinates (disabled when only 1 active display exists).
    - On drag release (or mode/rotation/scale change), layout verification automatically:
      1. Resolves overlaps by pushing colliding displays to the nearest non-overlapping edge.
      2. Snaps adjoining edges and aligns corners within a `50px` threshold.
      3. Normalizes the bounding box origin so the top-leftmost active monitor starts at `(0, 0)`.
      4. Validates **contiguity**: every active monitor must share an edge with another active monitor (no floating gaps, no overlaps). The **`Apply`** button is enabled *only* when the configuration has changed and is contiguous/valid.
- **Per-Monitor Card Controls:**
  - **Top-Left Star Button:** Toggles primary display (`starred-symbolic` tooltip `"Is the primary display"` vs `non-starred-symbolic` tooltip `"Set as primary display"`). Setting a new primary clears the star on all others.
  - **Top-Right Menu Button (`Configure display`):** Opens a bottom-anchored popover containing:
    - **`Use This Display`** switch (disabled on the primary display so the user cannot turn off their only/primary screen).
    - **`Resolution`** dropdown:
      - Filters out modes below `1024 × 768`.
      - Top-level shows native-aspect-ratio, preferred, and current resolutions formatted as `W × H` (sorted largest first).
      - Non-native aspect ratios appear under an **`Other…`** submenu formatted with aspect ratios (e.g., `1600 × 1200 (4∶3)`).
      - Disabled if only one usable resolution exists.
    - **`Screen Rotation`** dropdown: 8 transforms (`Normal`, `90°`, `180°`, `270°`, and flipped variants); immediately updates the card's aspect ratio and label rotation preview.
    - **`Refresh Rate`** dropdown: Deduplicated frequencies for the selected resolution rounded to whole Hz (e.g., `60 Hz`, `120 Hz`, `144 Hz`); disabled when only 1 refresh rate exists.
    - **`Scaling factor`** dropdown *(shown per-monitor when Porygon operates in per-monitor Retina scaling mode)*: Lists supported scales for the active mode formatted as percentages (`100 %`, `125 %`, `150 %`, `200 %`, etc.). Changing resolution resets scale to the mode's preferred scale if the prior scale is unsupported.
    - Turning off `Use This Display` disables all four dropdowns inside that monitor's popover.
- **Bottom Action Bar:**
  - **`Scaling factor:`** dropdown *(shown here when global scaling is enforced)*: `LoDPI (1×)`, `HiDPI (2×)`, `HiDPI (3×)` — applies immediately across all monitors (clamped to the minimum compatible scale across connected monitors).
  - **`Mirror Display:`** switch: Disabled when `monitors <= 1`. Enabling collapses all monitors into one `"Mirrored Display"` virtual card using the highest common current (or available) resolution and minimum compatible scale, and enables `Apply`. Disabling restores individual monitor cards at their preferred modes and saved layout.
  - **`Rotation Lock:`** switch *(shown only on hardware with an accelerometer)*: Immediately toggles automatic screen rotation lock.
  - **`Detect Displays`** button: Re-queries Porygon for connected monitors and rebuilds the canvas.
  - **`Apply`** suggested button: Disabled until valid pending layout/mode changes exist. Commits the persistent display configuration to Porygon (with automatic confirmation/revert protection if display output becomes unusable). On error, presents a modal error dialog (`"Failed to apply display settings"` — `"This can be caused by an invalid configuration."`) with expandable technical details.

#### 4.2.2 Night Light Tab
- **Header & Master Toggle:** `"Night Light"` — *"Making the colors of your display warmer may help prevent eye strain and sleeplessness"* with a right-aligned switch. When OFF, both the temperature slider and the entire Schedule section become insensitive.
- **Color Temperature Slider:**
  - Inverted horizontal warmth slider from **`1500 K`** (left/warmer end, marked `"More Warm"`) to **`6000 K`** (right/cooler end, marked `"Less Warm"`), step `10 K`, with a default reference tick at **`4500 K`**, styled with a warm amber gradient track.
- **Schedule Radio Group:**
  - `Sunset to Sunrise` (automatic solar schedule)
  - Manual schedule radio containing inline `From:` and `To:` time pickers (pickers are sensitive only when manual mode is selected).
- **Snooze Clearing:** Turning Night Light on, moving the temperature slider, switching schedule modes, or changing `From:`/`To:` times automatically clears any active *"Disabled until tomorrow"* snooze set from Wingull.

#### 4.2.3 Filters Tab (Color Vision Accessibility)
- **Color Deficiency Assistance:**
  - Subtitle: *"Each of the circles below should appear as a different color. A filter can be applied to the entire display to help differentiate between colors."*
  - Radio list with diagnostic color swatches:
    - `None`
    - `Red/Green` (`Protanopia`) — green, orange, red swatches
    - `Red/Green — High Contrast` (`Protanopia`)
    - `Green/Red` (`Deuteranopia`) — teal, purple, pink swatches
    - `Green/Red — High Contrast` (`Deuteranopia`)
    - `Blue/Yellow` (`Tritanopia`) — yellow, blue swatches
  - **Assistance Strength Slider:** Range `0.15` (`"Less Assistance"`) to `1.0` (`"More Assistance"`), step `0.01`; insensitive when `None` is selected.
- **Grayscale:**
  - Header & Switch: *"Reducing color can help avoid distractions and alleviate screen addiction"*.
  - **Grayscale Strength Slider:** Range `0.15` (`"More Color"`) to `1.0` (`"Less Color"`), step `0.01`; insensitive when Grayscale is off.

---

### 4.3 Keyboard

- **Category:** Hardware (`preferences-desktop-keyboard`)
- **Description:** *"Configure keyboard behavior, layouts, and shortcuts"*
- **Layout:** Flat HeaderBar with centered homogeneous tab switcher: **Layout**, **Input Method**, **Shortcuts**, **Behavior**.

#### 4.3.1 Layout Tab
- **Configured Layouts Frame:**
  - Rich list of configured keyboard layouts; clicking a row activates that layout immediately.
  - Each row provides inline buttons: **`Remove`**, **`Move up`** (disabled on first item), and **`Move down`** (disabled on last item).
  - Bottom action bar: **`+ Add Keyboard Layout…`** opens a two-step modal dialog (`750 × 450`):
    1. **Input Language** searchable list (`"Search input language"`). Selecting a language slides to:
    2. **Layout Variants** list (`"Default"` always sorted first, remaining variants alphabetical) with a Back button (`← Input Language`), a **`Preview Layout`** button, `Cancel`, and **`Add Layout`** (suggested, enabled once a variant is selected).
- **Modifier & Key Behavior Dropdowns:**
  - **`Switch layout:`** `Disabled`, `Alt + Caps Lock`, `Alt + Shift`, `Alt + Space`, `Both Shift keys together`, `Caps Lock`, `Ctrl + Alt`, `Ctrl + Shift`, `Shift + Caps Lock`.
  - **`Compose key:`** `Disabled`, `Caps Lock`, `Menu`, `Right Alt`, `Right Ctrl`, `Right ⌘`.
  - **`⌘ key behavior:`** `Disabled`, `Applications Menu`, `Multitasking View`, and `Shortcut Overlay` (if available).
  - **`Caps Lock behavior:`** `Default`, `Disabled`, `as Backspace`, `as Ctrl`, `as Escape`, `as Num Lock`, `as ⌘`, `Swap with Ctrl`, `Swap with Escape`.
- **Contextual Layout-Specific Advanced Panel:** Automatically shown below the dropdowns based on the active layout:
  - Layouts supporting 3rd-level characters: `Key to choose 3rd level:` (`Default`, `Caps Lock`, `Left Alt`, `Right Alt`, `Right Ctrl`, `Right ⌘`).
  - 5th-level layouts (e.g., Canadian Multilingual): `Key to choose 3rd level:` + `Key to choose 5th level:` (`Right Alt`, `Right Ctrl`, `Right ⌘`).
  - Japanese layouts: switches for `Kana Lock`, `Nicola F Backspace`, `Hankaku Zenkaku as Escape`.
  - Korean layouts: switch for `Hangul/Hanja keys on Right Alt/Ctrl`.
- **Live Test Entry:** Bottom text field with placeholder `"Type to test your layout"`; automatically becomes insensitive with placeholder `"Input Method is active"` when an IME is active instead of a standard layout.

#### 4.3.2 Input Method Tab
- **Service State Handling:** If the IME service is not running, displays an informational placeholder with a **`Start Input Method Service`** button (or an error placeholder if startup fails).
- **Main View (when active):**
  - Left pane: Configured input method engines list (`<Language> - <Engine Name>`) with `+ Add Engine…` (dialog listing installed engines) and `-` (`Remove`, insensitive when no row selected). Selecting an engine activates it immediately.
  - Right pane:
    - `Switch engines:` dropdown (`Disabled`, `Alt+Space`, `Ctrl+Space`, `Shift+Space`; insensitive when fewer than 2 engines are configured).
    - `Show property panel:` dropdown (`Do not show`, `Auto hide`, `Always show`).
    - `Embed preedit text in application window:` switch.
  - Bottom test entry (`"Type to test your input method"`, insensitive with `"A keyboard layout is active"` when a standard layout is active).

#### 4.3.3 Shortcuts Tab
- **Master-Detail Split Layout:** Left framed category list (`9` categories, first category auto-selected on open) + right framed scrollable list of bindings.
- **Categories & Standard Actions:**
  1. **Windows:** Close, Lower, Maximize, Unmaximize, Toggle Maximized, Hide, Toggle Fullscreen, Toggle on all Workspaces, Toggle always on Top, Cycle Windows, Cycle Windows backwards, Cycle Windows of application, Cycle Windows of application backwards, Tile Left, Tile Right, Window Overview, Show All Windows, Picture in Picture Mode, Move to display above/below/right/left.
  2. **Workspaces:** Multitasking View, Switch left/right/first/new, Switch to workspace 1–9, Cycle workspaces / backwards, Move to workspace 1–9, Move to left/right workspace.
  3. **Screenshots:** Grab the whole screen, Copy the whole screen to clipboard, Grab the current window, Copy the current window to clipboard, Select an area to grab, Copy an area to clipboard.
  4. **Applications:** Email, Home Folder, Music, Terminal, Internet Browser, Launch first–ninth dock item (`1`–`9`).
  5. **Media:** Volume Up, Volume Down, Mute, Play/Pause, Pause, Stop, Previous Track, Next Track, Eject.
  6. **Universal Access:** Decrease Text Size, Increase Text Size, Magnifier Zoom in/out, Toggle On Screen Keyboard, Toggle Screenreader.
  7. **System:** Applications Menu, Lock, Log Out, Cycle display mode.
  8. **Keyboard Layouts:** Switch Keyboard Layout, Switch Keyboard Layout Backwards, Enable Emoji Typing, Enable Unicode Typing.
  9. **Custom:** User-created shortcuts launching any installed `.app`, app quick action, or custom shell command.
- **Shortcut Row Presentation & Rebinding Interaction:**
  - Displays action name on the left, styled keycap badges (e.g., `[⌘]` `[Tab]`) or dimmed `"Disabled"` on the right, and a menu button (`⋯`) offering:
    - **`Set New Shortcut`**
    - **`Reset to Default`** *(insensitive when value matches default; omitted on Custom shortcuts)*
    - **`Disable`** *(destructive style; insensitive when already disabled)*
    - **`Remove`** *(Custom shortcuts only; destructive style; deletes entry immediately)*
  - Clicking directly on the keycap area (or choosing `Set New Shortcut`) enters capture mode:
    - Temporarily inhibits Porygon global shortcuts so system bindings (e.g., `Super+Space`) can be captured cleanly.
    - Replaces keycaps with `"Enter new shortcut…"`.
    - Accepts any key combined with at least one modifier (`Ctrl`, `Alt`, `Shift`, `⌘`), OR designated single-key accelerators (`F2`–`F10`, `F12`, `Menu`, `Print`, media/launch hardware keys; excludes `F1` help and `F11` fullscreen).
    - Pressing `Esc` or clicking away (focus leave) cancels capture and restores global shortcuts without changing the binding.
  - **Global Conflict Detection:** Before saving, Klink checks all categories and custom shortcuts. If already bound, it rejects the change and shows a modal error dialog: `"Unable to set new shortcut due to conflicts"` — `"“<Shortcut>” is already used for “<Category> → <Action>”."`.
- **Adding Custom Shortcuts:** Bottom action bar inside **Custom** has **`+ Add Shortcut`**, opening a modal chooser (`400 × 500`) with a live search box filtering installed `.app` bundles (and their declared desktop actions, displayed as `App → Action` with badged icon) plus a bottom custom command input (`"Type in a custom command"`). Choosing an app or pressing `Enter` on a command appends a new disabled custom shortcut row ready to bind.

#### 4.3.4 Behavior Tab
Centered scrollable column (`max-width: 600px`) of typing & accessibility controls:
- **Show On-screen Keyboard:** Switch row.
- **Cursor Blinking:** Switch row + two sliders (insensitive when switch is off):
  - `Speed:` `100`–`2500 ms` (step `10`, value shown, default mark at `1200`).
  - `Duration:` `1`–`29 s` (step `1`, value shown, marks at `10`, `20`).
- **Repeat Keys:** Switch row + two sliders (insensitive when switch is off):
  - `Delay:` `100`–`900 ms` (step `1`, value shown, default mark at `500`).
  - `Interval:` `10`–`70 ms` (step `1`, value shown, marks at `30`, `50`).
- **Sticky Keys:** Switch row — *"Use ⌘, Alt, Ctrl, or Shift keys in sequence"*.
- **Bounce Keys:** Switch row — *"Ignore fast duplicate keypresses"* + delay slider `0`–`1000 ms` (default mark at `300`, insensitive when off).
- **Slow Keys:** Switch row — *"Don't accept keypresses unless held"* + delay slider `0`–`1000 ms` (default mark at `300`, insensitive when off).
- **Event Alerts:** Subtitle *"Play a sound or flash the screen. Sound Settings…"* (deep link to `settings://sound/output`) and four checkboxes:
  - `Caps Lock ⇪ or Num Lock keys are pressed`
  - `Sticky Keys are pressed` *(insensitive unless Sticky Keys is on)*
  - `Bounce Keys are rejected` *(insensitive unless Bounce Keys is on)*
  - `Slow Keys are rejected` *(insensitive unless Slow Keys is on)*
- **Test Entry:** Bottom text field (`"Type to test your settings"`), intentionally left unfocused on open so its placeholder remains visible.

---

### 4.4 Mouse & Touchpad

- **Category:** Hardware (`preferences-desktop-peripherals`)
- **Description:** *"Configure mouse and touchpad"*
- **Layout:** Horizontal split pane with persistent `SettingsSidebar` divided under two section headers:
  - **Behavior:** *Clicking*, *Pointing*, *Gestures*
  - **Devices:** *Mouse*, *Pointing Stick*, *Touchpad*

#### 4.4.1 Clicking
- **Primary Button:** Visual Left/Right mouse-button icon radio switcher (visual order mirrors in RTL layouts; Left = standard, Right = left-handed).
- **Double-click Speed:** Subtitle *"How quickly two clicks in a row will be treated as a double-click"*; slider `100`–`1000 ms` with default tick at `400 ms`.
- **Dwell Click:** Switch — *"Hold the pointer still to automatically click"* + synchronized slider (`0.5`–`3.0 s`, step `0.1`, mark `1.2`) and spinbutton formatted `"%.1f seconds"` (insensitive when off).
- **Long-press Secondary Click:** Switch — *"Long-press and release the primary button to secondary click"* + synchronized slider (`0.5`–`3.0 s`, step `0.1`, mark `1.2`) and spinbutton formatted `"%.1f seconds"` (insensitive when off).
- **Middle Click Paste:** Switch — *"Middle or three-finger click on an input to paste selected text"*.

#### 4.4.2 Pointing
- **Pointer Size:** Three visual cursor-silhouette radio buttons: `Small` (`24px`), `Medium` (`32px`), `Large` (`48px`).
- **Reveal Pointer:** Switch — *"Pressing the control key will highlight the position of the pointer"*.
- **Control Pointer Using Keypad:** Switch — *"This disables both levels of keys on the numeric keypad"* + speed slider (`0`–`1000`, `"Slower"` / mark `100` / `"Faster"`, insensitive when off).

#### 4.4.3 Gestures
Three multi-finger touchpad gesture sections, each with `Three fingers:` and `Four fingers:` dropdowns:
- **Swipe Horizontally:** `Do nothing`, `Switch to workspace`, `Move active window to workspace`, `Cycle windows`.
- **Swipe Up:** `Do nothing`, `Multitasking View`, `Toggle maximized`.
- **Pinch:** `Do nothing`, `Zoom`.

#### 4.4.4 Mouse
- **Pointer Speed:** Horizontal slider `-1.0` (`"Slower"`) to `+1.0` (`"Faster"`), step `0.1`, center tick at `0`.
- **Pointer Acceleration:** Radio group: `Hardware default`, `None` (flat), `Adaptive`.
- **Natural Scrolling:** Switch — *"Scrolling moves the content, not the view"*.

#### 4.4.5 Pointing Stick
- **Pointer Speed:** Horizontal slider `-1.0` (`"Slower"`) to `+1.0` (`"Faster"`), step `0.1`, center tick at `0`.
- **Pointer Acceleration:** Radio group: `Hardware default`, `None`, `Adaptive`.
- **Scroll Method:** Radio group: `Hardware default`, `None`, `While the middle button is held down`.

#### 4.4.6 Touchpad
- **Pointer Speed:** Horizontal slider `-1.0` (`"Slower"`) to `+1.0` (`"Faster"`), step `0.1`, center tick at `0`.
- **Ignore:** Horizontal checkboxes:
  - `While typing`
  - `When mouse is connected`
- **Tapping:** Vertical checkboxes with chained sensitivity:
  - `Tap to click`
  - `Double-tap and move to drag` *(insensitive unless `Tap to click` is checked)*
  - `Continue dragging if the finger is only lifted briefly` *(insensitive unless both `Tap to click` and `Double-tap and move to drag` are checked)*
- **Physical Secondary Clicking:** Two visual icon radio buttons: `Multitouch` (two-finger click) and `Areas` (bottom-right click zone).
- **Scroll Method:** Two visual icon radio buttons: `Two-finger` and `Edge`. (If scrolling is externally disabled, neither button is active and **Natural Scrolling** becomes insensitive until a scroll method is chosen.)
- **Natural Scrolling:** Switch — *"Scrolling moves the content, not the view"*.

---

### 4.5 Notifications

- **Category:** Personal (`io.elementary.notifications`)
- **Description:** *"Configure notification bubbles, sounds, and notification center"*
- **Empty State:** If zero installed apps declare notification capability, displays a centered placeholder (`"Apps with configurable notifications will appear here once installed."`).
- **Layout:** Horizontal split pane:
  - **Left Sidebar:**
    - Header bar with a trailing **`Search Apps`** toggle button (`edit-find-symbolic`) that slides open a `Search Apps` filter entry and auto-focuses it (collapsing clears the query).
    - Alphabetical list of notification-capable apps (with any generic `"Other"` fallback entry pinned at the bottom). First row is auto-selected on open.
    - Each row displays the app icon, display name, and a live comma-separated status summary underneath (e.g., `"Bubbles, Sounds, Notification Center"` or `"Disabled"` if all three are off).
    - **Pinned Bottom Action Bar:** Global **`Do Not Disturb`** switch, synchronized live with Wingull Quick Settings.
  - **Right Detail Pane (`SettingsPage`):**
    - Page header shows the selected app's icon and display name.
    - **Do Not Disturb Banner:** Inline framed info bar revealed automatically whenever global Do Not Disturb is active:
      - Title: `"Do Not Disturb is active"`
      - Description: *"Bubbles will be hidden and sounds will be silenced. System notifications, such as volume and display brightness, will be unaffected."*
    - **Three Per-App Notification Style Options** (each rendered as a title + subtitle + toggle switch above a rounded preview card whose artwork updates live between Light and Dark styles):
      1. **Bubbles** — *"Bubbles appear in the top right corner of the display and disappear automatically."*
      2. **Sounds** — *"Sounds play once when a new notification arrives."*
      3. **Notification Center** — *"Show missed notifications in Notification Center."*

---

### 4.6 Network

- **Category:** Network & Wireless (`preferences-system-network`)
- **Description:** *"Manage network devices and connectivity"*
- **Layout:** Horizontal split pane:
  - **Left Sidebar:**
    - Two grouped sections:
      1. **Devices** — Physical network interfaces discovered from `network.exe` (e.g., `Wired`, `Wi-Fi`, `Modem`; excludes loopback and virtual bridge/container interfaces). Multiple adapters of the same type display their hardware description; a single wired adapter displays `"Wired"`.
      2. **Virtual** — `Hotspot` (when wireless hardware is present), `VPN`, and `Proxy`.
    - Each row displays its device icon with a corner **status emblem overlay**:
      - Connected / Enabled → green checkmark (`emblem-enabled`)
      - Disconnected / Disabled → gray badge (`emblem-disabled`)
      - Connecting / Preparing / Cable unplugged → amber warning (`emblem-warning`)
      - Failed → red error (`emblem-error`)
      - Subtitle displays the live state (`Connected`, `Disconnected`, `Connecting…`, `Requesting addresses…`, `Checking connection…`, `Disconnecting…`, `Failed to connect`, `Cable unplugged`).
    - On open (when networking is enabled), automatically selects the first actively connected device, falling back to the first row.
    - **Pinned Bottom Action Bar:** **`Airplane Mode`** switch (disables wireless radios when wireless hardware is present).

#### 4.6.1 Wired (Ethernet) Page
- **Header Switch:** Top-right enable/disable toggle connects or disconnects the wired link immediately.
  - Insensitive while transitioning (`PREPARE`, `CONFIG`, `IP_CONFIG`, `IP_CHECK`, `DEACTIVATING`) or when cable is unplugged (`UNAVAILABLE` / `FAILED`).
  - Failed disconnect restores switch state and shows an error dialog (`"Failed To Disconnect"`).
- **Unplugged State (`UNAVAILABLE`):** Replaces connection details with a placeholder: `"This Wired Network is Unavailable"` — `"A network cable is not plugged in or may be broken"`.
- **Connected / Available Details** (slides open smoothly when switch is active):
  - **IP Address:** Selectable IPv4 address (e.g., `10.0.2.15`, or `Unknown`).
  - **IPv6 Addresses:** Selectable vertical list of `address/prefix` entries (section hidden if no IPv6 configuration is active).
  - **Subnet Mask:** Selectable dotted-quad mask (e.g., `255.255.255.0`).
  - **Router:** Selectable default gateway IPv4 address.
  - **DNS:** Selectable comma-separated DNS server addresses.
  - **Traffic Activity:** Centered `↑ Sent` and `↓ Received` formatted byte counters updating live.
  - **Reduce background data usage:** Switch — *"While connected to this network, background tasks like automatic updates will be paused."* (marks connection metered).
  - **Automatically connect:** Switch controlling auto-activation on link up / boot.
- **Bottom Action Bar:** **`Advanced Settings…`** button (sensitive when a connection profile exists) to configure static IPv4 / custom gateway / custom DNS / DHCP in `/settings/network.toml`.

#### 4.6.2 Proxy Page (Virtual)
- **Header Switch:** Toggles system proxy between `Disabled` (`none`) and `Enabled` (`auto` / `manual`); disables configuration tabs while off.
- **Sub-tabs:** `Configuration` and `Exceptions` (host/CIDR bypass list).
  - **Configuration:**
    - `Automatic proxy configuration` radio + PAC URL entry (`"URL to configuration script"`, sensitive only when automatic selected).
    - `Manual proxy configuration` radio + `HTTP Proxy`, `HTTPS Proxy`, `FTP Proxy`, `SOCKS Host` rows (each with host entry + port spinbutton `0–65535`) and `Use this proxy server for all protocols` checkbox (syncs HTTP host/port to all other protocols and disables their individual inputs).
    - **`Reset Settings`** button with destructive confirmation modal (`"Are you sure you want to reset all Proxy settings?"`).

#### 4.6.3 Additional Interfaces (When Present)
- **Wi-Fi / Hotspot / VPN / Modem:** Follow the same `SettingsPage` contract with a header enable switch, live sidebar emblem/status sync, connection list/info, and advanced settings action when supported by installed hardware/drivers.

---

### 4.7 Applications

- **Category:** Personal (`io.elementary.settings.applications`)
- **Description:** *"Manage default apps, startup apps, and app permissions"*
- **Layout:** Horizontal split pane:
  - **Left Sidebar:**
    - Header bar with trailing **`Search Apps`** toggle button (also supports type-to-filter when sidebar has focus, automatically revealing the search bar when typing; clearing or collapsing restores all rows).
    - Two grouped sections:
      - **System:** `Defaults`, `Startup` *(hidden while an app search filter is active)*.
      - **Apps:** Alphabetical list of installed `/apps/*.app` bundles displaying each app's icon and name.

#### 4.7.1 Defaults
- Two-column homogeneous grid of **10 default application selectors**:
  1. `Web Browser` (`http`, `https`, `text/html`, `application/xhtml+xml`)
  2. `Music Player` (`audio/*`, playlists)
  3. `Email Client` (`mailto`)
  4. `Image Viewer` (`image/*`, RAW formats)
  5. `Calendar` (`text/calendar`)
  6. `Text Editor` (`text/plain`, source/markup types)
  7. `Video Player` (`video/*`)
  8. `File Browser` (`inode/directory`)
  9. `Maps` (`geo`)
  10. `PDF Viewer` (`application/pdf`)
- Each selector is a dropdown displaying app icon + name for all installed `.app` bundles claiming support for that category; insensitive if no capable apps are installed.
- Selecting an app immediately updates default associations for every MIME type and URI scheme in that family.

#### 4.7.2 Startup
- Framed scrollable list of apps configured to launch automatically when Emerald starts, sorted alphabetically, with a per-row enable/disable switch.
- **Empty State:** `"Launch Apps on Startup"` — *"Add apps to the Startup list by clicking the icon in the toolbar below."*
- **Adding Startup Apps:**
  - Drag-and-drop `.app` bundles directly onto the list.
  - Bottom action bar **`+ Add Startup App…`** button opens a searchable modal app + custom command chooser.
- **Live Sync:** Watches the startup configuration directory/manifest so externally added or deleted startup items appear/disappear immediately.

#### 4.7.3 Per-App Permissions & Capabilities
Selecting any app under **Apps** opens its dedicated `SettingsPage` (header displays the app's icon, display name, and description from `app.toml`). Every row is clickable across its full width to toggle its switch, saving user overrides immediately.

- **Runtime Permissions Card** *(section hidden if the app has no dynamic runtime permissions)*:
  - `Background Activity` — *"Perform tasks and use system resources while its window is closed."*
  - `Location Services` — *"Determine the location of this device."*
  - `Notifications` — *"Send notification bubbles that may play sound and appear in Notification Center."*
  - `Screenshot` — *"Take pictures of the display without asking first."*
  - `Wallpaper` — *"Set the wallpaper on the desktop and lock screen."*
- **Advanced System Access Card** (*"Access to system features can be restricted to make apps more secure, but some apps may not function properly without it"*):
  - Maps cleanly onto Ruby's least-privilege capability grants declared in `app.toml` (base graphical grants — Window, Fonts RO, Icons RO, Bundle RO — remain always granted; optional elevated grants are individually toggleable):
    - `Home Folder` / `Storage Folder` (`storage_folder`) — *"Including all documents, downloads, music, pictures, videos, and any hidden folders."*
    - `System Folders` — *"Including everyone's Home folders, but not including system internals."*
    - `Devices` — *"Manage all connected devices, such as webcams, microphones, and USB devices."*
    - `Network` — *"Connect to the Internet and local networks."*
    - `Bluetooth` — *"Manage Bluetooth devices including pairing, unpairing, and discovery."*
    - `Printing` — *"Manage printers and see the print queue."*
    - `Console Stream / Secure Shell` (`console_stream`) — *"Access terminal streams or connect to other devices via SSH."*
    - `GPU Acceleration` — *"Accelerate graphical output."*
    - `Shell Control / System Settings` (`shell_control`, `system_settings`) — shown for privileged system apps when declared in `app.toml`.
- **`Reset to Defaults` Button:** Bottom-right button that restores all overrides for the selected app back to its `app.toml` manifest defaults; insensitive whenever current grants already match defaults.

---

### 4.8 Date & Time

- **Category:** Administration (`preferences-system-time`)
- **Description:** *"Configure date, time, and select time zone"*
- **Layout:** Single centered `SettingsPage` (`max-width: 600px`) with a flat HeaderBar containing the BackButton.

#### Controls & Interactions
1. **Appearance Section:**
   - **`Time format:`** Radio pair — **`AM/PM`** (`12h`) vs **`24-hour`** (`24h`). Toggling immediately updates the system clock setting, Wingull top bar clock, user session profile, and live preview clocks inside the Time Zone dropdown.
   - **`Show in Panel:`** Horizontal checkboxes controlling the Wingull top bar clock:
     - `Date`
     - `Day of the week` *(automatically becomes insensitive whenever `Date` is unchecked)*
     - `Seconds`
   - **`Show Week Numbers`** switch — *"e.g. in Calendar and the Date & Time Panel indicator"*.
2. **Time Zone Section:**
   - **`Based on location`** radio with location icon (accent-highlighted when active) and subtitle *"Automatically updates the time zone when activated"*.
   - **Manual Time Zone** radio containing a searchable dropdown of all IANA time zones sorted alphabetically:
     - Dropdown is insensitive while `Based on location` is active.
     - Each item displays `"<Region, City> (UTC ±H:MM)"` on the left (using typographic minus `−` and plain `"UTC"` for offset 0) and the live current time in that zone using tabular numerals on the right.
     - Substring search filters across formatted city/region names; selecting an entry commits the system timezone immediately and refreshes displayed local time.
3. **Date & Time Section:**
   - **`Set automatically`** radio (NTP synchronization; automatically insensitive if NTP is unavailable on the system).
   - **Manual Date & Time** radio containing equal-width **`TimePicker`** and **`DatePicker`** controls (insensitive while `Set automatically` is active).
   - **Live Minute Tick:** A minute-aligned background timer automatically advances the pickers at every minute boundary while open, guarded so automatic clock ticks never trigger manual clock-set writes. Editing either picker applies the delta immediately to the system clock.

---

### 4.9 System

- **Category:** Administration (`application-x-firmware`)
- **Description:** *"View operating system and hardware information"*
- **Layout:** Flat HeaderBar with centered homogeneous tab switcher: **Operating System**, **Hardware**, **Firmware**, **Drivers**.

#### 4.9.1 Operating System Tab
- **OS Identity Header:** Circular/badged OS logo (`48px`), bold OS name & version (e.g., **`Ruby OS` `0.1`**), optional platform subtitle, and selectable kernel & architecture string (e.g., `Ruby Kernel 0.1 (x86_64)` / `(aarch64)`).
- **System Updates Card** (boxed two-row card):
  - **Row 1 — Status & Action:** Icon, status title, progress bar (when downloading), description/relative timestamp, optional `"Learn More…"` link (opens package details list or error details dialog), and context-sensitive action button:
    - `Up To Date` → `"Last checked <relative time>"` + **`Refresh`**
    - `Checking for Updates` → live status text
    - `Updates Available` → `"<N> updates available (<size>)"` (urgent icon if security updates present) + **`Download`** (suggested) + **`Learn More…`**
    - `Downloading Updates` → progress bar + `"<downloaded> of <total>"` + **`Cancel`**
    - `Restart to install pending updates` → `"Updates have been downloaded. A restart is required to finish installing them."`
    - `Error` → `"Failed to download updates"` + **`Refresh`** + **`Learn More…`**
  - **Row 2 — `Automatic Updates`:** Switch — *"Updates will be automatically downloaded. They will be installed when this device is restarted."*
- **Resources & Onboarding Links Card:** Boxed list of clickable rows with tinted leading icons and trailing external-link/action indicators:
  - `Basics Guide` (or launch interactive Onboarding tour)
  - `Get Help`
  - `Our Website`
  - `Get Involved`
- **Bottom Action Bar:**
  - Left: **`Restore Default Settings`** button.
    - Opens a modal confirmation dialog:
      - Title: `"System Settings Will Be Restored to The Factory Defaults"`
      - Body: *"All system settings and data will be reset to the default values. Personal data, such as music and pictures, will be unaffected."*
      - Actions: `Cancel` and destructive **`Restore Settings`**.
    - Confirming atomically resets all desktop, compositor, dock, top bar, notification, and settings schemas in `/settings/desktop.toml` to factory defaults and broadcasts the update live.
  - Right: **`Send Feedback`** button (opens Feedback app if installed, or issue tracker URL).

#### 4.9.2 Hardware Tab
Centered horizontal layout (`128px` device/OEM icon on the left, selectable details column on the right):
- **Device Icon / OEM Logo:** Uses system chassis icon (`computer`, laptop, etc.) or OEM logo (automatically switching to the dark logo variant when Dark Style is active).
- **Editable Device Name (Hostname):**
  - Styled as an `H2` text field initialized to the pretty hostname (falling back to static hostname).
  - If the user lacks permission to change the device name, the field is insensitive with a trailing padlock icon (`"You do not have permission to change the device name"`).
  - While edited (differs from saved name), displays a trailing save icon (`"Update device name"`).
  - Pressing `Enter` or clicking the save icon shows a spinning progress icon, derives a clean ASCII static hostname (alphanumeric + single hyphens), saves both pretty and static hostnames, and displays a completion checkmark (`"Device name saved"`).
- **OEM Info *(optional)*:** Manufacturer name, bold product name, product version, and `"Manufacturer Website"` link when OEM metadata is present.
- **Hardware Specifications (all text selectable, middle-ellipsized):**
  - **Processor:** Cleaned vendor/model string prefixed with core topology (`Dual-Core …`, `Quad-Core …`, `Hexa-Core …`, or `<N> × …`).
  - **Graphics:** Cleaned primary GPU name (plus a second line for a discrete secondary GPU on dual-GPU hardware; falls back to `"Unknown Graphics"`).
  - **Memory:** Total installed RAM formatted in layperson-friendly decimal-labeled units (`16 GB memory`, binary base-1024 calculation).
  - **Storage:** Total non-removable internal drive capacity with detected bus/media type (`512 GB storage (NVMe SSD)`, `(SATA SSD)`, `(eMMC)`, `(HDD)`, or `<size> storage`).

#### 4.9.3 Firmware Tab
- **Header Description:** *"Firmware updates provided by device manufacturers can improve performance and fix critical security issues."*
- **Device List & Release Drill-Down:**
  - Framed scrollable list grouped under **`<N> Updates Available`** (sorted first) and **`Up to Date`**, alphabetical within each group.
  - Clicking a device pushes a nested **Firmware Release Detail** subpage inside the frame showing version changelog and an update button.
  - Updating displays an in-frame progress placeholder (`"“<Device>” is being updated"` — *"Do not unplug the device during the update."*), handles manual update-mode instructions dialogs when required, and prompts with a `Restart` or `Shut Down` confirmation dialog when offline flashing is required.
  - Empty/unavailable states show clean placeholders (`"Checking for Updates"`, `"Firmware Updates Are Not Available"`, or `"The Firmware Service Is Not Available"`).
- **Bottom Action Bar:** **`Restart to Firmware Setup…`** button *(shown only when UEFI firmware setup reboot is supported)*. Opens a destructive confirmation dialog (`"Restart to firmware setup"` — *"This will close all open applications, restart this device, and open the firmware setup screen."* with `Cancel` / destructive `Restart`), showing an error dialog if scheduling fails.

#### 4.9.4 Drivers Tab
- **Header Description:** *"Broadcom® Wi-Fi adapters, NVIDIA® graphics, and some virtual machines may not function properly without additional drivers."*
- **State Views:**
  - `Up to Date`: Positive placeholder (`"No drivers available"` — *"This device doesn't need any additional drivers."*).
  - `Checking`: Placeholder (`"Checking for Drivers"`).
  - `Available`: Scrollable list grouped by hardware device name, with radio-selectable driver rows and inline installation trigger.
  - `Installing`: Progress placeholder (`"Installing <driver>…"`).
  - `Error`: Error placeholder (`"Failed to install driver"`) with **`Refresh`** and **`Learn More…`** (technical error details dialog) buttons.

---

## 5. Deep-Link URI Routing Table

All URIs use the `settings://` scheme with hierarchical prefix fallback:

| URI Path | Target Plug | Target Subpage / Tab |
| :--- | :--- | :--- |
| `settings://desktop` | Desktop | Default (`Appearance`) |
| `settings://desktop/appearance` | Desktop | Appearance |
| `settings://desktop/appearance/wallpaper` *(alias: `desktop/wallpaper`)* | Desktop | Wallpaper |
| `settings://desktop/text` | Desktop | Text |
| `settings://desktop/dock` | Desktop | Dock & Panel |
| `settings://desktop/multitasking` *(alias: `desktop/hot-corners`)* | Desktop | Multitasking |
| `settings://display` | Displays | Displays |
| `settings://display/night-light` | Displays | Night Light |
| `settings://display/filters` | Displays | Filters |
| `settings://input/keyboard` *(or `input/keyboard/layout`)* | Keyboard | Layout |
| `settings://input/keyboard/inputmethod` | Keyboard | Input Method |
| `settings://input/keyboard/shortcuts` | Keyboard | Shortcuts |
| `settings://input/keyboard/shortcuts/custom` | Keyboard | Shortcuts → Custom category |
| `settings://input/keyboard/behavior` | Keyboard | Behavior |
| `settings://input/pointer` *(or `input/pointer/clicking`, `input/mouse`)* | Mouse & Touchpad | Clicking |
| `settings://input/pointer/pointing` | Mouse & Touchpad | Pointing |
| `settings://input/pointer/gestures` | Mouse & Touchpad | Gestures |
| `settings://input/pointer/mouse` | Mouse & Touchpad | Mouse |
| `settings://input/pointer/pointingstick` | Mouse & Touchpad | Pointing Stick |
| `settings://input/pointer/touch` *(alias: `input/touch`)* | Mouse & Touchpad | Touchpad |
| `settings://notifications` | Notifications | Default (first app) |
| `settings://network` | Network | Active / first interface |
| `settings://applications` *(or `applications/defaults`)* | Applications | Defaults |
| `settings://applications/startup` | Applications | Startup |
| `settings://applications/permissions` | Applications | Permissions |
| `settings://time` *(alias: `date`)* | Date & Time | Main view |
| `settings://about` *(or `about/os`)* | System | Operating System |
| `settings://about/hardware` | System | Hardware |
| `settings://about/firmware` | System | Firmware |
| `settings://about/drivers` | System | Drivers |

---

## 6. Complete Search Index Matrix

Every plug indexes its own top-level name plus all deep breadcrumb keywords below so typing any term on **All Settings** jumps directly to the matching tab or sidebar page:

| Plug | Indexed Deep Search Breadcrumbs | Target Subpage |
| :--- | :--- | :--- |
| **Desktop** | `Appearance`, `Appearance → Dark style`, `Appearance → Dim Wallpaper With Dark Style`, `Appearance → Accent Color`, `Appearance → Always Show Scrollbars`, `Appearance → Reduce Motion`, `Appearance → Window animations` | Appearance |
| | `Wallpaper` | Wallpaper |
| | `Text`, `Text → Size`, `Text → Dyslexia-friendly` | Text |
| | `Dock & Panel`, `Dock & Panel → Hide Mode`, `Dock & Panel → Icon Size`, `Dock & Panel → Pressure reveal`, `Dock & Panel → Display`, `Dock & Panel → Panel translucency`, `Dock & Panel → Scroll on the panel to switch workspaces` | Dock & Panel |
| | `Multitasking`, `Multitasking → Hot Corners`, `Multitasking → Activate Hot Corners in fullscreen`, `Multitasking → Move windows to a new workspace` | Multitasking |
| **Displays** | `Screen Resolution`, `Primary display`, `Screen mirroring`, `Screen Rotation`, `Scaling factor`, `Rotation lock` *(if accelerometer present)* | Displays |
| | `Night Light`, `Night Light → Schedule`, `Night Light → Color temperature` | Night Light |
| | `Filters → Color Blindness`, `Filters → Color Vision Deficiency`, `Filters → Grayscale`, `Filters → Monochrome` | Filters |
| **Keyboard** | `Layout`, `Layout → Switch layout`, `Layout → Compose Key`, `Layout → ⌘ key behavior`, `Layout → Caps Lock behavior` | Layout |
| | `Input Method`, `Input Method → Switch engines`, `Input Method → Show candidate window`, `Input Method → Embed preedit text in application window` | Input Method |
| | `Shortcuts` | Shortcuts |
| | `Behavior`, `Behavior → Show On-screen Keyboard`, `Behavior → Bounce Keys`, `Behavior → Cursor Blinking`, `Behavior → Repeat Keys`, `Behavior → Slow Keys`, `Behavior → Sticky Keys` | Behavior |
| **Mouse & Touchpad** | `Clicking`, `Double-click Speed`, `Dwell Click`, `Primary Button`, `Long-press Secondary Click`, `Middle Click Paste` | Clicking |
| | `Pointing`, `Pointer Size`, `Reveal Pointer`, `Control Pointer Using Keypad` | Pointing |
| | `Gestures`, `Gestures → Multitasking View`, `Gestures → Switch Workspaces`, `Gestures → Maximize Window` | Gestures |
| | `Mouse`, `Mouse → Pointer Speed`, `Mouse → Pointer Acceleration`, `Mouse → Natural Scrolling` | Mouse |
| | `Pointing Stick`, `TrackPoint`, `Pointing Stick → Pointer Speed`, `Pointing Stick → Pointer Acceleration`, `Pointing Stick → Scroll Method` | Pointing Stick |
| | `Touchpad`, `Touchpad → Pointer Speed`, `Touchpad → Tap to click`, `Touchpad → Double-tap and move to drag`, `Touchpad → Physical Secondary Clicking`, `Touchpad → Scroll Method`, `Touchpad → Natural Scrolling`, `Touchpad → Ignore while typing`, `Touchpad → Ignore when mouse is connected` | Touchpad |
| **Notifications** | `Do Not Disturb`, `Notifications Center`, `Sound`, `Bubbles` | Main View |
| **Network** | `Ethernet`, `LAN`, `Wireless`, `Wi-Fi`, `WLAN`, `Proxy`, `Airplane Mode`, `IP Address`, `Hotspot`, `VPN` | Main View |
| **Applications** | `Default Apps`, `Default → Web Browser`, `Default → Email Client`, `Default → Calendar`, `Default → Video Player`, `Default → Music Player`, `Default → Text Editor`, `Default → Image Viewer`, `Default → File Browser` | Defaults |
| | `Startup` | Startup |
| | `Permissions`, `Sandboxing`, `Confinement` | Permissions |
| **Date & Time** | `Time Format`, `Time Zone`, `Network Time`, `Show Week Numbers` | Main View |
| **System** | `Operating System`, `Operating System → Automatic Updates`, `Operating System → Basics Guide`, `Operating System → Get Help`, `Operating System → Get Involved or Sponsor Us`, `Operating System → Get Support`, `Operating System → Our Website`, `Operating System → Report a Problem`, `Operating System → Restore Default Settings`, `Operating System → Send Feedback` | Operating System |
| | `Hardware`, `Hardware → Device name`, `Hardware → Host name`, `About This Device` | Hardware |
| | `Firmware`, `Firmware → Restart to Firmware Setup…` | Firmware |
| | `Drivers` | Drivers |
