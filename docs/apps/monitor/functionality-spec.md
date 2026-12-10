# Monitor (`/apps/Monitor.app`) — Clean-Room Functionality Specification

> **Status:** Authoritative Clean-Room Functional Specification
> **Target Component:** `Monitor.app` (`user/apps/monitor/` → `/apps/Monitor.app`), running on **Milotic** (Spec 15 UIML + Scoped CSS + Kahlua 5.5) under the **Emerald** desktop session and **Porygon** pure-CSD compositor.
> **Behavioral Baseline:** Clean-room functional parity with elementary Pantheon System Monitor (`io.elementary.monitor` / `stsdc/monitor`), adapted to Ruby's capability-gated kernel objects (`Job`, `Proc`, `Thread`, `VmSpace`, `VmObj`, `Port`, `GFS`) and zero-POSIX / zero-systemd architecture.
> **Clean-Room Note:** Where upstream carries Linux/GTK quirks (e.g., requiring an application restart to change the refresh interval or chart line smoothing, coupling panel indicators over D-Bus, reading `/proc` directly, or embedding a `systemd-journald` Logs tab), this specification records the behavioral intent and defines the clean, native Emerald requirement.

---

## Table of Contents

1. [Overview, Scope & Architectural Alignment](#1-overview-scope--architectural-alignment)
2. [Window Architecture, Navigation & Lifecycle](#2-window-architecture-navigation--lifecycle)
3. [Refresh Cadence, Live Search & Preferences Popover](#3-refresh-cadence-live-search--preferences-popover)
4. [Processes & Applications View](#4-processes--applications-view)
5. [System & Resources View](#5-system--resources-view)
6. [Wingull Top-Panel Indicator & Background Mode](#6-wingull-top-panel-indicator--background-mode)
7. [Keyboard Shortcuts & Focus Precedence](#7-keyboard-shortcuts--focus-precedence)
8. [Empty, Search, Permission & Error States](#8-empty-search-permission--error-states)
9. [Telemetry Capability Tiers & Graceful Degradation](#9-telemetry-capability-tiers--graceful-degradation)
10. [State Persistence & Configuration Schema](#10-state-persistence--configuration-schema)

---

## 1. Overview, Scope & Architectural Alignment

**Monitor** (`System Monitor`, `/apps/Monitor.app`) is Emerald's interactive system telemetry, process/application inspection, and resource diagnostics utility. It answers four everyday user questions in plain English:

1. **What is running right now?** — A live, searchable, sortable table of running processes and isolated `.app` bundles, paired with a detailed per-process inspector (CPU/memory sparklines, memory & I/O breakdown, open handles/files/capabilities) and safe lifecycle controls (`Shut Down…`, `Force Quit…`, `Launch`).
2. **How are hardware and storage resources being used?** — Real-time visualizations and structural breakdowns for Processor (overall + per-core telemetry), Memory (physical, private `VmObj`, shared RO `VmObj`, DMA-pinned, zero-overcommit headroom), GFS Copy-on-Write Storage (capacity, allocated/free blocks, directory breakdown, R/W throughput), Network, and Graphics.
3. **What hardware and security guarantees is this machine running under?** — A concise System & Hardware summary reporting CPU architecture (`x86_64` / `aarch64`), core topology, kernel version, monotonic uptime, core Emerald stack, and active Ruby kernel security invariants (`0 RWX Pages`, `stack_max <= 12 KiB`, `Zero Ambient Root`, `Isolated Per-App Jobs`).
4. **How is the system behaving in the background?** — Optional lightweight summary telemetry surfaced in the **Wingull** top panel when enabled by the user.

### Clean-Room Adaptations from Upstream (`stsdc/monitor`)

| Upstream Linux / Pantheon Concept | Emerald / Ruby Native Equivalent |
| :--- | :--- |
| `/proc/<pid>/*`, `libgtop`, POSIX `UID`, `SIGTERM`/`SIGKILL` | Capability-gated kernel `handle_inspect(SYSINFO_*)`, `RubySysPage`, Emerald session process snapshots, polite close (`event.close_requested` / `"stop"` control message) and `proc_kill` / `job_kill` (`RIGHT_KILL`) |
| `systemd-journald` **Logs** tab | **Omitted from v1 core navigation** (Ruby has no `systemd` or ambient journal daemon). Fault diagnostics belong to per-process `FaultRecord` inspection or a dedicated future Event/Fault viewer. |
| Wingpanel plugin communicating over D-Bus | Scoped Emerald panel telemetry channel to **Wingull** (`wingull.exe`); zero D-Bus dependency |
| GSettings / dconf (`io.elementary.monitor.settings`) | Human-readable TOML settings persisted via Emerald settings storage (`/settings/monitor.toml` or `[monitor]` section in `/settings/desktop.toml`) |
| Update frequency & smooth-lines changes marked *"Requires restart"* | **Instant Apply:** Re-arms the `Port` timer (`port_timer`) and re-renders charts immediately without restarting the application |
| Flatpak / `.desktop` matching heuristics | Authoritative `/apps/*.app` bundle discovery and `app.toml` metadata (`name`, `identifier`, `icon`, `runtime`, `permissions`) |

### Capability & Isolation Contract
- `Monitor.app` runs in its own isolated `Proc`, `VmSpace`, `Job`, and handle table hosted on the shared read-only `milotic.exe` runner.
- Standard slots (`Slot 0..6`): self `Proc`/`VmSpace`/`Job`, `H_APP_WINDOW`, `H_APP_FONTS`, `H_APP_ICONS`, `H_APP_BUNDLE`.
- Declared optional permissions in `app.toml`:
  - `system_settings` — reading/writing Monitor preferences, querying session telemetry, launching apps, and toggling the Wingull indicator.
  - `storage_folder` — scanning mounted GFS directories and reading `/apps/*.app` bundles.
  - `process_inspect` / `shell_control` *(when granted by session policy)* — inspecting live process/job snapshots, handle tables, and issuing polite shutdown or `RIGHT_KILL` termination requests for session-owned applications.

---

## 2. Window Architecture, Navigation & Lifecycle

### 2.1 Single-Instance Model & Background Hold
- **Single logical window:** Launching `Monitor.app` while an instance is already running raises and focuses the existing window rather than spawning a duplicate monitor window.
- **Close behavior:**
  - When **Show in panel** (`indicator_enabled`) is **off** (default): clicking the window close button (`×`) or pressing `Ctrl+Q` terminates the `Monitor.app` process cleanly and releases all timers and handles.
  - When **Show in panel** is **on**: clicking the window close button (`×`) hides the main window to the background while keeping periodic telemetry updates active for the Wingull indicator. Pressing **`Ctrl+Q`** or choosing **Quit Monitor** from the Wingull indicator popover terminates the process completely and hides the Wingull indicator.
- **Start in background:** When invoked with background start enabled (either via user preference `start_in_background == true` when `indicator_enabled == true`, or session startup flag), `Monitor.app` initializes telemetry and registers its Wingull indicator without presenting the main window until the user clicks **Show Monitor** or launches `Monitor.app` interactively.

### 2.2 Window Geometry & Layout Chrome
- **Default size:** `800 × 640` logical pt (`min-width: 620`, `min-height: 420`, user-resizable).
- **Theme reactivity:** Dynamically follows Emerald Light/Dark style, active Aqua accent palette, `:backdrop` unfocused dimming, and live Porygon Q16.16 Retina scaling (`100%`–`300%`) without restart.
- **Vertical Window Structure (top to bottom):**
  1. **CSD HeaderBar (`<header-bar>`):**
     - **Start (left in LTR):**
       - Window Close (`×`) button.
       - Collapsible **Search Field** (`<search-field>`, placeholder `"Search process name or PID"`), revealed smoothly when the active view supports filtering (`Processes`) and hidden cleanly when on `System`.
     - **Center:**
       - Segmented **View Switcher** (`<mode-buttons>`): **`Processes`** | **`System`** (see §2.3 for view naming & optional `Resources` / `System` layout).
     - **End (right in LTR):**
       - **Refresh** icon/tool button (`view-refresh-symbolic`, tooltip `"Refresh Telemetry — F5"`) triggering an immediate out-of-band sample.
       - **Preferences / Settings** menu button (`open-menu`, tooltip `"Settings — F10"`) opening the Preferences Popover (§3.3).
       - Window Maximize / Restore button.
  2. **Primary View Stack (`<stack>`):**
     - Smooth horizontal slide transition between top-level views (respecting system animations-enabled setting).
     - Hosts the active page inside an `<overlay>` so transient in-app `<toast>` notifications (e.g., `"Telemetry refreshed"`, `"Launching /apps/Files.app"`, `"Sent shut down request to Terminal"`) appear above content without shifting layout.
  3. **Bottom Status Bar (conditional):**
     - Raised bottom action bar visible **only** while the **Processes** view is active; automatically hidden when switching to **System** (where full-size resource cards already display those metrics).
     - Displays compact inline summary readouts packed start-to-end:
       - **CPU:** `cpu-symbolic` icon + `<N>%` (tabular numeral, fixed min-width 4 chars); hover tooltip shows live frequency (`X.XX GHz`) or core count when frequency is static.
       - **Memory:** `ram-symbolic` icon + `<N>%`; hover tooltip shows `<used> / <total>` in binary IEC units (`MiB` / `GiB`).
       - **Swap / VMO:** `swap-symbolic` icon + `<N>%` (or `N/A` when swap is absent / zero-overcommit mode); hover tooltip shows `<used> / <total>` or `"Swap disabled (zero-overcommit)"`.
       - **GPU:** `gpu-symbolic` icon + `<N>%` (hidden or `N/A` when no live GPU utilization counter is exposed).
     - Initial state prior to first completed sample: displays `"Calculating…"` (or `"—"` on static-only telemetry tiers).

### 2.3 Top-Level View Navigation
- **Primary Two-View Pantheon Switcher (Target Specification):**
  1. **`Processes`** — Live running processes & isolated `.app` instances (with installed `/apps/*.app` launch capability), sortable table, and side-by-side detail inspector.
  2. **`System`** — Live hardware resources (CPU, Memory, GFS Storage, Network, Graphics) and System/Hardware/Security summary.
- **View Persistence:** The active top-level view (`opened_view`) is persisted on change and restored when `Monitor.app` is reopened.
- **Note on Three-Tab Staging (`Resources` | `Applications` | `System`):** In Tier 0 bring-up builds where live process tables are not yet populated by kernel counters, `System` may separate `Resources` (CPU, Memory, GFS Storage, Security Invariants) from static `System` (OS & Core Architecture Stack) alongside `Applications` (installed `/apps/*.app` catalog). As live process telemetry lands, the top-level switcher converges to the canonical **`Processes`** | **`System`** structure (keeping the Core Architecture & Security summary integrated at the bottom or dedicated Hardware Summary card of **`System`**) so users never hunt across redundant tabs.

---

## 3. Refresh Cadence, Live Search & Preferences Popover

### 3.1 Refresh Cadence & 0% Idle CPU Contract
- **Timer-driven sampling:** Periodic telemetry sampling uses a single monotonic `Port` timer (`port_timer`) aligned to the configured `update_interval_sec` (`1`–`5` seconds, default **`2` seconds**). Between ticks, `Monitor.app` blocks on `port_wait`, consuming **0% idle CPU**.
- **Pause/throttle when unfocused or hidden:**
  - If the main window is hidden **and** the Wingull panel indicator is disabled, periodic sampling stops completely.
  - If the main window is hidden **and** the Wingull panel indicator is enabled, only the lightweight resource metrics required by enabled Wingull indicators are sampled (skipping full process table diffing, open-handle queries, and GFS directory scans).
- **Manual Refresh (`F5`, `Ctrl+R`, or HeaderBar Refresh button):**
  - Immediately executes a full telemetry sample (hardware, GFS storage, process/app list, and currently selected process details), resets the periodic timer phase so a duplicate tick does not fire milliseconds later, and shows a brief non-blocking toast (`"Telemetry refreshed"`).
  - Debounced to at most once per `250 ms` to prevent key-repeat storms.
- **First-sample delta guard:** Rate-based metrics (CPU %, per-core %, per-process CPU %, Storage read/write B/s, Network up/down b/s) require two samples (`t₀`, `t₁`) to compute a valid delta. On the initial tick `t₀`, rate counters initialize their baseline and display `0%` or `"—"` rather than a bogus spike from boot-cumulative totals.

### 3.2 Live Search & Filtering (`Ctrl+F`)
- **Visibility:** The HeaderBar search field is revealed when **`Processes`** is active and smoothly hidden when **`System`** is active. Switching from `Processes` to `System` preserves the search query in memory so returning to `Processes` restores the user's filter seamlessly (or clearing via `Esc` resets it).
- **Activation triggers:**
  - Clicking the search field.
  - Pressing **`Ctrl+F`**: focuses the search field, clears any prior query (matching upstream `Monitor` behavior) *or* selects existing text for instant overwrite (clean-room recommendation: select-all if non-empty so the user can either type to replace immediately or press `Right`/`Backspace` to refine, while clicking the clear `×` icon or pressing `Esc` clears immediately).
  - **Type-to-search (key capture):** While **`Processes`** is active and no modal dialog or text control has focus, typing any printable non-modifier character automatically focuses the search field and inserts that character.
- **Matching rules:**
  - Case-insensitive substring match (`OR` across fields) against:
    1. **Display Name** (e.g., `"Files"`, `"Terminal"`, `"porygon.exe"`).
    2. **Command / Bundle Path** (e.g., `"/apps/Files.app"`, `"milotic.exe"`).
    3. **PID or Job ID** formatted as decimal string (e.g., `"14"`, `"job:3"`).
  - Leading/trailing whitespace is trimmed; an empty query shows all entries.
- **Selection preservation:**
  - While filtering narrows rows, if the previously selected process remains visible, it stays selected.
  - If the previously selected process is filtered out and at least one matching row exists, selection moves cleanly to the first visible matching row.
  - If zero rows match, selection clears, the process table displays the empty search state (§8.2), and the detail inspector hides or displays a neutral placeholder.

### 3.3 Preferences / Settings Popover (`open-menu` / `F10`)
Anchored to the trailing HeaderBar menu button (`role.popover`), closing on outside click, second button click, or `Esc`. All changes take effect **immediately** and persist automatically:

1. **Update Frequency (`update_interval_sec`):**
   - Label: `"Update frequency"` with stepped horizontal slider (`<slider>`) covering `1s`, `2s`, `3s`, `4s`, `5s` (tick marks labeled `1s`–`5s`, default `2s`).
   - Immediately re-arms the `port_timer` cadence on change (no restart required).
2. **Chart Line Smoothing (`smooth_chart_lines`):**
   - Toggle switch (`<switch>`): `"Draw smooth lines on charts"` (default `true`).
   - Immediately switches live chart rendering between smooth cubic-interpolated curves (`true`) and crisp straight polyline segments (`false`).
3. **Start in Background (`start_in_background`):**
   - Toggle switch (`<switch>`): `"Start in background"` (default `false`).
   - **Dependency rule:** Disabled (`disabled`) whenever **Show in panel** is `false` so the user cannot accidentally strand Monitor running invisibly with no UI affordance to reopen or quit it. Turning **Show in panel** off automatically disables this control (and preserves or resets its effective state cleanly).
4. **Show in Panel (`indicator_enabled`):**
   - Toggle switch (`<switch>`): `"Show in panel"` (default `false`).
   - Controls whether Monitor registers a live telemetry readout group in the **Wingull** top panel.
   - Toggling **Show in panel** `on` smoothly reveals the indented **Panel Indicator Metrics** checklist beneath it; toggling `off` collapses the checklist and immediately removes the Wingull indicator.
5. **Panel Indicator Metrics Checklist (revealed only when `indicator_enabled == true`):**
   Grouped by horizontal separators:
   - **Processor:**
     - `CPU percentage` (default `true`)
     - `CPU frequency` (default `false`)
     - `CPU temperature` (default `true`; auto-disabled with dim caption `"Sensor unavailable"` if no thermal sensor exists)
   - **Memory:**
     - `RAM percentage` (default `true`)
   - **Graphics:**
     - `GPU percentage` (default `false`)
     - `VRAM percentage` (default `false`)
     - `GPU temperature` (default `false`)
   - **Network:**
     - `Network download` (default `false`)
     - `Network upload` (default `false`)

---

## 4. Processes & Applications View

The **Processes** view uses a horizontal **Split Pane** (`<split-pane>`):
- **Start (left) pane:** Resizable, scrollable **Process / Application Table** (takes primary horizontal space).
- **End (right) pane:** Collapsible **Process Inspector Pane** (fixed/preferred width `~320–360 pt`, `shrink = false`, visible whenever a row is selected; hidden when no row is selected or search yields zero matches).

### 4.1 Tabular Process & Application List
- **Row Sourcing & Resolution:**
  - Live processes are enumerated from the Emerald session / kernel inspection table, filtering out non-schedulable idle placeholders.
  - Each process is matched against `/apps/*.app` bundle metadata (`app.toml` + `icon.vex`) so graphical apps display their friendly name (e.g., **`Files`**, **`Settings`**, **`Terminal`**) and crisp 16pt VEX app icon instead of a raw `milotic.exe` runner name.
  - Native system services (`overseer.exe`, `emerald.exe`, `porygon.exe`, `wingull.exe`, `pelipper.exe`, `network.exe`) display their canonical service name and symbolic system icon (`application-x-executable` or service-specific symbolic icon).
  - Child helper processes belonging to a parent `.app` `Job` inherit the app's icon/grouping context where applicable.
- **Columns (non-reorderable, tabular numeric alignment):**

| Column | Alignment | Width Behavior | Display Format | Default Sort |
| :--- | :---: | :--- | :--- | :--- |
| **Process Name** | Start | Expands (`grow = 1`) | `16 pt` VEX icon + primary display name (middle/end ellipsized) | Ascending (case-insensitive alphabetical) |
| **CPU** | End | Fixed (`~68 pt`) | Integer percentage (`0%`–`100%`, tabular numerals; `"—"` if counter static) | Descending |
| **Memory** | End | Fixed (`~96 pt`) | Private/resident committed RAM formatted in IEC units (`512 KiB`, `14.2 MiB`, `1.1 GiB`; `"—"` if unavailable) | Descending |
| **PID / Job** | End | Fixed (`~80 pt`) | Numeric `PID` (e.g., `12`, tooltip shows `Job #<id>`) | Descending (or Ascending on toggle) |
| **Status / Capabilities** | Start | Fixed (`~128 pt`) | Concise state pill (`Running`, `Idle`, `Blocked`, `Stopped`, `Faulted`) + compact capability/isolation tag (e.g., `Isolated`, `Storage`, `Settings`, `System`) | Ascending by status rank |

- **Column Sorting Behavior:**
  - Clicking any column header sorts by that column (first click uses the column's natural default direction: Ascending for text/status, Descending for CPU/Memory/PID); clicking the active sorted column again reverses direction (`▲` / `▼` indicator).
  - Live periodic updates re-sort dynamically without breaking keyboard focus or dropping the user's currently selected `PID` (selection tracks the `PID` identity, not the row index).
- **Row Selection & Context Menu:**
  - Single-click (or `Up`/`Down` arrow keys) selects a row and immediately populates the right-hand **Process Inspector Pane**.
  - Auto-selects the first row on initial load once rows arrive so the inspector is immediately useful.
  - Right-clicking a row selects it and opens a compact context menu:
    - **`Inspect Details`** (ensures inspector pane is visible and scrolled to top)
    - **`Launch New Instance`** *(shown only when the row corresponds to an `/apps/*.app` bundle)*
    - Separator
    - **`Shut Down…`** (`Ctrl+E`, disabled if outside caller's authority)
    - **`Force Quit…`** (`Ctrl+K`, destructive styling, disabled if outside caller's authority)

### 4.2 Installed Applications Launcher Section (`.app` Integration)
Because Ruby apps are self-contained drag-and-drop `/apps/*.app` bundles with zero central registry:
- When a user views **Processes** (or switches a subtle filter/section toggle between **Running Processes** and **Installed Applications**, or scrolls to the **Installed Apps** section when live kernel process enumeration is unavailable):
  - Every discovered `/apps/*.app` bundle displays its icon, display name, runtime/isolation descriptor (`Kahlua 5.5 • Shared RO milotic.exe • Isolated Job` or `Native EXE1 • Strict W^X`), declared `app.toml` capability summary (`permissions = [...]`), running status indicator (dot + instance count if running), and an inline **`Launch`** button.
  - Clicking **`Launch`** requests Emerald to spawn an independent isolated `Proc`/`VmSpace`/`Job` for `/apps/<Name>.app` and displays a confirmation toast (`"Launching /apps/<Name>.app"`).

### 4.3 Process Inspector Detail Pane
Populated whenever a process/app row is selected, laid out vertically with `12 pt` outer padding:

1. **Permission Error InfoBar (top, hidden by default):**
   - Reveals an inline error banner if inspecting deeper process metadata (such as open handles or I/O stats) returns `ERR_ACCESS` due to capability confinement. Automatically hides when switching to a process within scope.
2. **Inspector Header:**
   - **Icon + State Badge Overlay:** `64 × 64 pt` app/service icon with a compact bottom-start pill overlay displaying the process state code/label (`R` / `Running`, `W` / `Waiting`, `B` / `Blocked`, `S` / `Stopped`, `F` / `Faulted`) and an explanatory plain-English hover tooltip:
     - **Running (`R`):** *"The process has threads actively running or queued on the Job-fair scheduler."*
     - **Waiting (`W`):** *"Blocked on a Port or futex waiting for an event (0% idle CPU)."*
     - **Blocked (`B`):** *"Waiting for an in-flight I/O or DMA completion."*
     - **Stopped (`S`):** *"Suspended before start (`SPAWN_SUSPENDED`) or paused for inspection."*
     - **Faulted (`F`):** *"Halted with a latched `FaultRecord` awaiting supervisor cleanup."*
   - **Identity Block:**
     - `H2` display name (end-ellipsized).
     - Dim secondary line showing full `.app` bundle path or `GEX1` command line (selectable / copyable).
   - **Metadata Pill Row (selectable values):**
     - `PID` (numeric process ID)
     - `JOB` (owning `Job` ID & hierarchy depth)
     - `THR` (active thread count)
     - `RUNTIME` (`Native EXE1` or `Kahlua 5.5`)
     - `SCOPE` badge (`Session` standard tint, `System` / `PID 1` distinct highlight tint with tooltip explaining capability boundary)
3. **Separator (`1 pt` subtle horizontal divider)**
4. **Per-Process CPU & Memory Sparklines (2-column equal grid):**
   - **CPU:** `H4` heading `CPU: <X.X>%` above a `60 pt`-tall rolling area chart (last **30 samples** buffered per process; pre-populated from the process's history buffer when switching rows so the chart is never blank for long-running processes).
   - **Memory:** `H4` heading `RAM: <X.X>%` above a `60 pt`-tall rolling area chart (last **30 samples**).
   - *Graceful degradation:* Hidden or replaced with a concise static summary (`"Live per-process sampling unavailable"`) when inspecting an out-of-scope system process or on Tier 0 static builds.
5. **Memory & I/O Breakdown Grid:**
   - **Memory Breakdown (Ruby `VmSpace` / `Job` accounting):**
     - **Private Committed:** Bytes backed by private anonymous `VmObj`s billed to this `Job`.
     - **Shared RO Code/Assets:** Bytes mapped from immutable shared `VmObj`s (`milotic.exe`, `fonts.glyf`, `icons.vpk`, `VMO_KIND_FILE_RO`).
     - **Job Quota:** `<used> / <limit>` with subtle percentage readout (reflecting Ruby's dual-gate zero-overcommit quota).
     - **DMA Pinned:** Bytes pinned in active `DmaBuf`s (shown when `> 0`, e.g., for `porygon.exe` or `network.exe`).
   - **I/O Statistics:**
     - **Read / Written:** Cumulative read bytes (`go-up-symbolic`) and written bytes (`go-down-symbolic`) formatted in IEC units (`B`, `KiB`, `MiB`, `GiB`).
     - **IPC / Port Activity** *(when exposed)*: Pending/completed `Port` operations or `ChannelEnd` messages.
6. **Open Handles, Files & Capabilities Table:**
   - Scrollable table (`max-height: 250 pt`) titled **`Handles, Files & Capabilities`**.
   - Lists the process's inspected handle table entries and declared `app.toml` capabilities:
     - **Slot / Type:** e.g., `Slot 3 · ChannelEnd`, `Slot 4 · VmObj (RO)`, `Slot 7 · Dir`, `File (RO/RW)`.
     - **Target / Capability:** Plain-English description or confined path (e.g., `H_APP_WINDOW → porygon.exe`, `fonts.glyf (RO)`, `icons.vpk (RO)`, `storage_folder → /home`, `/apps/Files.app/main.lua`).
     - **Rights:** Compact rights summary (`R`, `RW`, `R·EXEC`, `WAIT`, `INSPECT`).
   - **Scroll-stability invariant:** The handles/files list refreshes on **row selection** and on **manual refresh (`F5`)**, rather than rebuilding and resetting scroll position on every 2-second timer tick.
7. **Process Action Bar (bottom, right-aligned, homogeneous button widths):**
   - **`Shut Down…`** (`Ctrl+E`) — standard button, tooltip displays shortcut `Ctrl+E`.
   - **`Force Quit…`** (`Ctrl+K`) — destructive-styled button (Red accent), tooltip displays shortcut `Ctrl+K`.
   - **Authority gating:** Both buttons are hidden or disabled when the selected process is outside `Monitor.app`'s granted `RIGHT_KILL` / session authority (e.g., `overseer.exe` PID 1, kernel jobs, or `Monitor.app` itself — or if selecting `Monitor.app`, `Shut Down…` prompts cleanly to quit Monitor).

### 4.4 Process Termination Confirmation Dialogs
Both actions always require explicit confirmation via a modal `<dialog>` transient to the main window (following Apple HIG forgiving-dialog ergonomics):

1. **Shut Down (Graceful Termination — `Ctrl+E`):**
   - **Icon:** `system-shutdown` with `dialog-question` badge.
   - **Primary Title:** `"Ask “<Application Name>” to shut down?"`
   - **Secondary Body:** `"The application will be asked to finish saving and close cleanly. Unresponsive applications may ignore this request."`
   - **Buttons:** `Cancel` (default/safe on `Esc`), **`Shut Down`** (suggested accent style).
   - **On Confirm:** Sends a polite close request (`event.close_requested` via Emerald/Porygon, or `"stop"` over the service control `ChannelEnd`) and shows a confirmation toast (`"Asked “<Name>” to shut down"`).
2. **Force Quit (Immediate Termination — `Ctrl+K`):**
   - **Icon:** `computer-fail` with `process-stop` badge.
   - **Primary Title:** `"Force “<Application Name>” to quit immediately?"`
   - **Secondary Body:** `"Unsaved work may be lost. Only force quit if shutting down has failed."`
   - **Buttons:** `Cancel` (safe on `Esc`), **`Force Quit`** (destructive red style).
   - **On Confirm:** Invokes capability-gated `proc_kill` (or `job_kill` for an isolated `.app` `Job`), halting all threads, latching `FAULT_KILLED`, triggering nonblocking DMA teardown, removing the row on exit, and showing a toast (`"Force quit “<Name>”"`).
   - **On Permission / Already-Exited Error:** Displays an informative non-modal toast (`"Could not stop “<Name>”: permission denied"` or `"“<Name>” has already exited"`).

---

## 5. System & Resources View

The **System** view is a vertically scrollable stack of full-width resource cards (`12 pt` outer margins and `12 pt` vertical spacing), modeled on Pantheon's `WidgetResource` card anatomy:
- **Header row:** `H3` section title + dim hardware/subsystem description + optional circular **More Info** (`dialog-information`) popover button.
- **Chart / Content area:** Primary rolling live chart (`120 pt` height, subtle horizontal gridlines, hidden axis text clutter, smooth or straight line per Preferences) with a floating translucent summary card (`overlay`) in the top-start corner showing the headline `H2` utilization percentage alongside structured breakdown pills (`LabelRoundy` pattern: small dim uppercase label above selectable rounded value pill).

### 5.1 Processor (CPU) Card
- **Header:** Title **`Processor`**, description showing CPU model string (or `"<Arch> • Job-Fair SMP Scheduler"` when brand string is unavailable), plus circular **`More Info`** (`dialog-information`) popover button.
- **Primary Chart (live tier):**
  - Multi-series stacked area chart with one series per online logical core (`0` to `core_count - 1`), Y-axis fixed at `0 .. 100 × core_count` (tick interval `100`), distinct accessible color ramp per core.
  - **Overlay Card:**
    - Headline **`UTILIZATION`**: `<N>%` (`H2`, tabular).
    - **Per-Core Grid (`THREADS` / `CORES`):** Compact 2-row wrapped grid of fixed-width (`4 char`) rounded pills, one per logical CPU (`  0%` .. `100%`), updated every tick.
    - **Per-Core Load Threshold Styling:**
      - `<= 75%`: neutral pill styling.
      - `> 75%` and `<= 85%`: `.warning` (Yellow/Amber tint).
      - `> 85%` and `<= 90%`: `.strong-warning` (Orange tint).
      - `> 90%`: `.critical` (Red tint).
- **Secondary Mini-Charts Stack (`200 pt` fixed width, trailing side of main chart):**
  - **Frequency Mini-Chart:** Rolling single-series chart with overlaid **`FREQUENCY`** pill (`X.XX GHz` when `>= 1000 MHz`, else `XXX MHz`).
  - **Temperature Mini-Chart:** Rolling single-series chart with overlaid **`TEMPERATURE`** pill (`XX.X °C`); cleanly replaced with static SMP tiles (`IDLE POLICY: Port-Blocked`, `DISPLAY SCALE: X.Xx`) when thermal/frequency sensors are absent.
- **Processor Info Popover (triggered by `dialog-information` button, `400 × 300 pt`):**
  Segmented stack switcher with three tabs:
  1. **`General`:** Architecture (`x86_64` / `aarch64`), Model / Family / Stepping (or ARM Implementer / Part / Revision), Online Cores, Page Granule (`4 KiB` / `16 KiB` / `64 KiB`), Cache hierarchy (`L1 Instruction`, `L1 Data`, `L2`, `L3` with cluster multipliers), Physical/Virtual address widths, Scheduler policy (`Job`-Fair SMP, `4 ms` quantum).
  2. **`Features`:** Scrollable list of active ISA features decoded from `RubySysPage.cpu_features` (each row showing a monospace pill flag on the left + plain-English description on the right, e.g., `avx2`, `aes`, `neon`, `crc32`).
  3. **`Security` (refining upstream `Bugs`):** Active hardware vulnerability mitigations and Ruby architectural invariants (e.g., `NX / XD`, `SMEP/SMAP` or `PXN/PAN`, `W^X Sealed Executables`, `IOMMU/SMMU DMA Isolation`).

### 5.2 Memory & VMO / Swap Card
- **Header:** Title **`Memory`**, subtitle showing total physical RAM and page frame count (e.g., `"256 MiB • 65,536 × 4 KiB frames • Strict W^X"`).
- **Primary Chart (live tier):** Single-series rolling utilization chart (`0%`–`100%`, Green/Lime accent).
- **Overlay Card:**
  - Headline **`UTILIZATION`**: `<N>%` (`H2`).
  - **Breakdown Grid (2 rows × 4 columns of selectable pill tiles, IEC binary units `KiB` / `MiB` / `GiB`):**
    - Column 0: **`Used`** (private committed `VmObj`s) / **`Total`** (total physical RAM)
    - Column 1: **`Shared`** (shared immutable RO `VmObj`s: `milotic.exe`, `fonts.glyf`, `icons.vpk`, `VMO_KIND_FILE_RO`) / **`Buffered`** (I/O & `ByteStream` buffers)
    - Column 2: **`Cached`** (clean file page cache) / **`Locked / DMA`** (pinned `DmaBuf` & kernel frames)
    - Column 3: **`Swap Total`** / **`Swap Used`** (displays `N/A` cleanly when swap is disabled under Ruby's zero-overcommit policy; optionally reports **`Free / Admissible`** headroom alongside).

### 5.3 Storage / Disk Card (GFS Copy-on-Write Volume)
- **Header:** Title **`Storage`**, subtitle showing filesystem identity & scanned roots (e.g., `"GFS Copy-on-Write • Scanned / · /apps · /settings · /home"`), trailing badge showing block size (`4 KiB Blocks`).
- **Volume / Drive Cards Row (horizontal wrapped cards, one per mounted block volume):**
  - Volume / Drive model & device identifier (e.g., `VirtIO-Blk / NVMe · GFS v1`).
  - Capacity summary line: `<used> / <total>` (IEC units) and percentage used (`X.X%`).
  - Flat usage **Level / Progress Bar** (`0%`–`100%`).
  - **GFS Structural Breakdown Tiles (3-column grid):**
    - **`FILES`**: Total discovered files across the volume.
    - **`DIRECTORIES`**: Total discovered directories across the volume.
    - **`BLOCKS (USED / FREE)`**: Allocated CoW blocks (including Superblock 0/1, RootBlock, AllocBlock, indirect blocks, and file data blocks) vs remaining free blocks.
  - **Top-Level Directory Breakdown (expandable or compact summary rows):** Per-root byte & file totals for `/apps`, `/settings`, `/home`, `/.trash`, and root files so users can immediately see where storage space is spent.
  - Unmounted / inaccessible volume state: displays `"Not mounted"` or `"Volume mounted (storage_folder handle unavailable)"` cleanly without crashing.
- **Storage Throughput Chart (live tier):**
  - Dual-series auto-scaling rolling chart (`120 pt` height):
    - Series 0: **`Read`** (Green pill, formatted `<size>/s` in IEC units).
    - Series 1: **`Write`** (Blue pill, formatted `<size>/s` in IEC units).
  - Hidden cleanly on Tier 0 when live block throughput counters are not yet exposed.

### 5.4 Network Card (Conditional on `network.exe` Telemetry)
- **Header:** Title **`Network`**, optional active interface subtitle (e.g., `VirtIO-Net · Up`).
- **Dual-Series Auto-Scaling Rolling Chart:**
  - **`DOWN`** (Blue pill) — formatted bit rate (`b/s`, `Kb/s`, `Mb/s`, `Gb/s`).
  - **`UP`** (Green pill) — formatted bit rate.
- **Exclusion rule:** Loopback and internal tunnel interfaces are excluded from aggregate external bandwidth totals (matching upstream behavior).
- **Graceful absence:** When `network.exe` telemetry is offline or ungranted, collapses to a single compact status row (`"Network telemetry unavailable — service inactive or not granted"`) rather than rendering a flat empty chart.

### 5.5 Graphics & Display Card (Conditional)
- **When hardware GPU utilization/VRAM/thermal counters are exposed:**
  - Matches upstream `SystemGPUView`: `Graphics` header + detected GPU model name, primary Utilization `%` rolling chart, and trailing `200 pt` column with `VRAM` (`%`) and `Temperature` (`°C`) mini-charts.
- **When running on VirtIO-GPU / UEFI GOP without hardware performance counters:**
  - Displays a compact **Display & Compositor** summary tile (active compositor **`Porygon Pure-CSD`**, scanout driver, logical/native resolution, live **Q16.16 Retina Scale**, and 2-credit frame pacing status) without claiming an unsupported `0%` GPU load.

### 5.6 System, Hardware & Kernel Security Summary Card
Positioned cleanly within the **System** view (as the overview/footer card or dedicated Hardware & Security section):
- **OS & Session Banner:** `56 × 56 pt` Ruby/Monitor VEX artwork, title **`Ruby OS & Emerald Desktop`**, version badge (`Ruby <version>`), architecture pill (`x86_64` / `aarch64`), live **Uptime** readout (`Xd Xh Xm Xs` computed from `RubySysPage` monotonic clock / `clock_monotonic()`), and online CPU / RAM summary line.
- **Kernel Security Invariants Card:** Verified green check pills (`object-select-symbolic`):
  - `0 RWX Pages` (strict W^X `GEX1` + alias-safe `vmobj_seal_exec`)
  - `Stack <= 12 KiB` (machine-checked Kyogre `stack_max` contract)
  - `Zero Ambient Root` (12-object capability handle tables, no `fork()` / no POSIX signals)
  - `Isolated Per-App Jobs` (independent `Proc`/`VmSpace`/`Job` quota per `.app`)
  - `Dual-Gate Zero-Overcommit` (upfront `Job` + PMM admission, no OOM killer)
- **Core Architecture Stack Reference:** Scannable key-value rows summarizing the active layers (`Ruby Kernel L0–L5`, `overseer PID 1`, `Porygon Pure-CSD`, `Milotic UI`, `Kahlua 5.5 VM`, `VEX v1`).

---

## 6. Wingull Top-Panel Indicator & Background Mode

When **Show in panel** (`indicator_enabled == true`) is enabled in Preferences:
- `Monitor.app` publishes compact serialized telemetry snapshots on each update tick to **Wingull** (`wingull.exe`) over a scoped Emerald shell channel (zero D-Bus).
- **Session-only visibility:** The indicator appears only inside an active user desktop session (never on lock/greeter screens).
- **Panel Display Groups:** Metrics are grouped cleanly with a leading symbolic icon per subsystem; a group is visible if and only if at least one metric checkbox inside that group is enabled:
  1. **CPU Group (`cpu-symbolic`):** Percentage (`42%`), Frequency (`3.40 GHz`), Temperature (`54 °C`).
  2. **Memory Group (`ram-symbolic`):** Percentage (`38%`).
  3. **Graphics Group (`gpu-symbolic`):** GPU `%`, VRAM `%`, GPU Temperature (`°C`).
  4. **Network Group (`network-symbolic`):** Upload speed, Download speed.
- **Indicator Popover Menu:** Clicking the Wingull monitor indicator opens a compact two-item popover:
  1. **`Show Monitor`** — closes the popover and presents/raises the main `Monitor.app` window.
  2. Separator
  3. **`Quit Monitor`** — terminates `Monitor.app` completely and hides the indicator from Wingull.
- **Crash/Disconnect Cleanup:** If `Monitor.app` exits or crashes unexpectedly, Wingull detects channel peer closure (`ERR_PEER_CLOSED`) and immediately hides the indicator without leaving stale frozen numbers in the top bar.

---

## 7. Keyboard Shortcuts & Focus Precedence

| Shortcut | Scope | Behavior |
| :--- | :--- | :--- |
| **`Ctrl+F`** | Global (switches/reveals on `Processes`) | Reveals and focuses the process search field (selects existing query if non-empty). |
| **`F5`** / **`Ctrl+R`** | Global | Triggers an immediate manual telemetry refresh across hardware, storage, and processes; displays `"Telemetry refreshed"` toast. |
| **`F10`** | Global | Opens or closes the Preferences / Settings popover. |
| **`Ctrl+1`** / **`1`** *(when not typing in search)* | Global | Switches to the first top-level view (`Processes`, or `Resources` in 3-tab Tier 0 layout). |
| **`Ctrl+2`** / **`2`** *(when not typing in search)* | Global | Switches to the second top-level view (`System`, or `Applications` in 3-tab Tier 0 layout). |
| **`Ctrl+3`** / **`3`** *(when not typing in search)* | 3-tab Tier 0 layout only | Switches to the `System` overview tab. |
| **`Ctrl+E`** | `Processes` view (valid owned selection) | Opens the **Shut Down…** confirmation dialog for the selected process. Ignored if no eligible process is selected. |
| **`Ctrl+K`** | `Processes` view (valid owned selection) | Opens the **Force Quit…** confirmation dialog for the selected process. Ignored if no eligible process is selected. |
| **`Up` / `Down` / `Home` / `End`** | Process Table focused | Navigates process rows and updates the Process Inspector immediately. |
| **`Enter`** | Process Table / App Launcher row focused | Focuses inspector or triggers `Launch` when on an installed app row. |
| **`Esc`** | Deterministic precedence | 1. Cancel/close open confirmation `<dialog>`.<br>2. Close open Preferences, More Info, or context `<popover>`.<br>3. Clear non-empty search text and return focus to the Process Table. |
| **`Ctrl+Q`** | Global | Quits `Monitor.app` completely (even when Wingull indicator is enabled, tearing down the indicator cleanly). |

**Typing-focus safeguard:** Unmodified single-key shortcuts (`1`, `2`, `3`, `r`) MUST NOT trigger while the search field has keyboard focus, so typing PIDs like `"123"` or names containing `"r"` always enters text into the search field.

---

## 8. Empty, Search, Permission & Error States

Every exceptional condition presents plain-English, non-alarmist feedback without blank boxes, crashes, or bogus zeros:

### 8.1 Initial Loading / Sampling State
- Before the first telemetry tick completes:
  - Status bar labels display `"Calculating…"`.
  - Numeric table cells and inspector badges display the em-dash sentinel **`—`** (`U+2014`).
  - GFS storage card displays `"Scanning GFS volume…"` with an indeterminate or initial minimal progress bar until directory traversal finishes.

### 8.2 Empty Process Search State
- When the search field is non-empty and zero rows match:
  - The process table area displays a centered placeholder:
    - Symbolic icon: `edit-find-symbolic` (`48 pt`, dimmed)
    - Title: **`No Matching Processes`**
    - Description: **`No processes or applications match “<query>”.`**
    - Action button: **`Clear Search`** (clears query and restores full list).
  - The Process Inspector pane hides cleanly so no stale process details remain visible alongside an empty list.

### 8.3 Permission-Denied & Confinement States
- **Out-of-scope process inspection (`ERR_ACCESS`):**
  - The process still appears in the list with its basic public metadata (name, PID, scope badge) if enumerated, OR displays the inline error InfoBar inside the inspector: `"Detailed handle and I/O inspection requires elevated capability for this process."`
  - `Shut Down…` and `Force Quit…` buttons are disabled/hidden (never shown active only to fail on click).
- **Missing `storage_folder` capability:**
  - GFS Storage card honestly reports `"Volume mounted (storage_folder handle unavailable)"` and `0.0%` without failing.
  - Installed Applications list falls back gracefully to the standard Emerald session app launchers with caption `"Standard Emerald session launchers (grant storage_folder for live /apps directory scan)"`.
- **Missing `system_settings` capability:**
  - Preferences popover shows a dim inline notice `"Settings are read-only in this session"` and applies changes for the current session in memory without crashing.

### 8.4 Process Vanished Mid-Inspection
- If the currently inspected process exits between ticks:
  - Its row is removed cleanly from the table.
  - Selection advances to the nearest remaining row (or hides the inspector if the list is empty).
  - If a `Shut Down…` or `Force Quit…` confirmation dialog is open for a process that has already exited, confirming gracefully dismisses the dialog and shows `"“<Name>” has already exited"` rather than throwing an error.

### 8.5 Unavailable Subsystems / Sensors
- **Swap disabled (`swap_total == 0`):** Displays **`N/A`** in the status bar and Memory card (`Swap Total: N/A`, `Swap Used: N/A`).
- **Missing thermal or frequency sensors:** Omits or dims the unavailable mini-chart/checkbox with `"N/A"` rather than plotting a misleading `0.0 °C` flatline.
- **Unmounted storage drive (`free == 0` and unmounted):** Drive card displays `"Not mounted"` instead of a `100%` full level bar.

---

## 9. Telemetry Capability Tiers & Graceful Degradation

Because Ruby's kernel telemetry ABI (`SYSINFO_*`, per-CPU scheduler counters, and session process enumeration) evolves incrementally across bring-up milestones while `Monitor.app` ships immediately in the desktop image, `Monitor.app` enforces a strict **Honesty Invariant**:

> **Never fabricate synthetic percentages, fake noise waves, or hardcoded dummy processes.** Every number displayed must come from a real kernel, filesystem, or session source; when a live counter is absent, the UI degrades cleanly to honest structural telemetry.

| Subsystem / Feature | **Tier 0 — Static / Snapshot Baseline** *(current `milotic.exe` ABI)* | **Tier 1 — Session-Live Telemetry** *(Emerald + `port_timer`)* | **Tier 2 — Full Kernel Counters** *(`SYSINFO_*` + `RIGHT_INSPECT`/`RIGHT_KILL`)* |
| :--- | :--- | :--- | :--- |
| **Refresh Mechanism** | Manual refresh (`F5` / button) + on-open snapshot | Automatic `port_timer` (`1s`–`5s`, 0% idle CPU) + manual `F5` | Automatic `port_timer` (`1s`–`5s`, 0% idle CPU) + manual `F5` |
| **Processor (CPU)** | Live `RubySysPage` arch (`x86_64`/`aarch64`), online core count, `Port`-blocked idle policy, Retina scale | + Live monotonic uptime (`RubySysPage` SeqLock clock) | + Overall CPU %, per-core utilization pills & stacked area chart, frequency & temperature mini-charts, CPU features popover |
| **Memory** | Live `RubySysPage` total physical MiB, 4 KiB frame count, `0 RWX Pages`, per-app `VmSpace` invariants | + Aggregate session app count & job isolation posture | + Live Used / Shared RO / Cached / Buffered / DMA-Pinned / Admissible Free breakdown + rolling chart + Status Bar `%` |
| **GFS Storage** | Real recursive GFS scan (`ui_list_dir` + `fs_volume_info`): files, directories, allocated/free 4 KiB blocks, scanned roots, usage progress bar | + Top-level directory byte breakdown + periodic re-scan on manual refresh | + Live `BlockVolume` Read/Write B/s dual-series chart + GFS checkpoint generation number |
| **Processes & Apps** | Real `/apps/*.app` bundle discovery with runtime/isolation descriptors & working **`Launch`** buttons (fallback list if `storage_folder` absent) | + Live running desktop `.app` table from Emerald (Name, Icon, PID/Job, Running state), live search (`Ctrl+F`), sorting, inspector header & polite **`Shut Down…`** | + Full kernel process list, live per-process CPU % / RAM % sparklines, private/shared `VmObj` & I/O stats, open handles/files/capabilities table, and **`Force Quit…`** (`proc_kill`/`job_kill`) |
| **Network & GPU** | Omitted cleanly (no fake `0%` charts); Display scale shown in Processor/System summary | + Porygon display resolution/scale summary | + Live `network.exe` UP/DOWN chart & GPU/VRAM/temperature cards when hardware counters exist |
| **Wingull Indicator** | Toggle disabled with tooltip `"Requires live telemetry service"` until Tier 1/2 channel is active | + Live indicator toggle & `Show Monitor` / `Quit Monitor` popover | + Full per-metric Wingull indicator group (CPU/RAM/GPU/Network) |

### Tier Detection Rules
- On startup, `Monitor.app` probes available host capabilities (`ui_sys_info()`, `fs_volume_info()`, optional `proc_list()` / `sys_counters()` / `panel_indicator()` bindings).
- Missing optional bindings return `nil` or `ERR_UNSUPPORTED` rather than failing startup.
- UI cards dynamically show live charts when time-series counters are present and show crisp static structural cards (never empty broken chart canvases) when only snapshot metadata is present.

---

## 10. State Persistence & Configuration Schema

Monitor persists its user-facing shell and telemetry preferences in human-readable TOML (loaded on startup, written immediately on change via atomic GFS transaction):

```toml
# /settings/monitor.toml (or [monitor] table in /settings/desktop.toml)
[window]
width = 800
height = 640
maximized = false
opened_view = "processes"          # "processes" | "system"
inspector_split = 460              # horizontal split-pane divider position (pt)

[telemetry]
update_interval_sec = 2            # integer clamped to 1..5
smooth_chart_lines = true
sort_column = "cpu"                # "name" | "cpu" | "memory" | "pid" | "status"
sort_descending = true

[indicator]
enabled = false                    # "Show in panel"
start_in_background = false        # effective only when enabled == true
show_cpu = true
show_cpu_frequency = false
show_cpu_temperature = true
show_memory = true
show_gpu = false
show_gpu_memory = false
show_gpu_temperature = false
show_network_download = false
show_network_upload = false
```

### Persistence Invariants
- Out-of-range values loaded from disk are safely clamped (`update_interval_sec` clamped to `1..5`; window dimensions clamped to `>= min-width × min-height`).
- Unknown or missing keys fall back to the documented defaults without error.
- Window `(width, height)` is persisted only when the window is neither maximized nor edge-tiled so restoring from maximized returns cleanly to the user's preferred normal geometry.
