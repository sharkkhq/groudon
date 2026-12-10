# Monitor (`Monitor.app`) — Visual & UX Design Specification

**Document Type:** Clean-Room Visual & Interaction Design Specification  
**Target Application:** `/apps/Monitor.app` (Emerald Desktop / Milotic UI Framework — UIML + Scoped CSS + Kahlua/Hydro)  
**Visual Benchmark:** elementary OS 8 (Pantheon) System Monitor — 1:1 visual craft, proportions, typography, and direct-manipulation ergonomics, adapted natively for Ruby OS (`Job` / `Proc` / capability handles, zero POSIX/systemd cruft)  
**Normative Companion Specs:** `docs/spec/01-architecture-and-objects.md`, `docs/spec/13-vex-vector-format.md`, `docs/spec/14-emerald-architecture.md`, `docs/spec/15-milotic-uiml-and-css.md`  
**Status:** Authoritative Design Reference

---

## 1. Design Philosophy & Visual Identity

**Monitor** gives users an immediate, calm, high-legibility view into running applications, Ruby `Job`/`Proc` isolation boundaries, and live system resource utilization—without visual clutter or dark-hacker dashboard noise:

- **Calm Pantheon precision:** Crisp `1 px` borders, subtle card elevation, generous `6 / 12 / 24 pt` HIG spacing, and monochrome-first tabular numerals so numbers never jitter between refresh ticks.
- **Purposeful semantic color:** Resource categories carry distinct, WCAG-calibrated color identities (**Aqua Blue** for CPU, **Mint / Green** for Memory, **Orange / Purple** for Storage & I/O, **Strawberry Red** solely for destructive termination and critical load `> 90%`). All chrome selection, focus rings, and interactive accents follow the user's active desktop Aqua accent ramp.
- **Native Ruby mental model:** Instead of Linux/POSIX concepts (`UID`, `nice`, `systemd` journals, raw file descriptors), Monitor speaks Ruby natively—surfacing `.app` bundles, `Job` quotas, capability handle counts, `VmObj` memory attribution, and W^X / DMA security invariants in plain English.
- **Zero idle waste:** Live sampling runs on a configurable `Port` timer (default `2 s`, paused automatically when the window is hidden or occluded on an inactive workspace) and repaints only dirty numeric/meter damage regions.

---

## 2. Window Geometry, Chrome & HeaderBar Design

### 2.1 Window Dimensions & Chrome Constraints

All measurements are expressed in logical points (`pt`), scaled uniformly by Porygon's Q16.16 Retina factor (`100% / 125% / 150% / 200% / 300%`).

| Property | Value | Notes |
| :--- | :--- | :--- |
| **Default window size** | `800 × 640 pt` | Matches elementary OS 8 Monitor default footprint; width, height, maximized state, and active tab persist in `/settings/desktop.toml`. |
| **Minimum window size** | `640 × 460 pt` | Hard floor preventing HeaderBar overlap (Search + `ModeButtons` + Menu) and guaranteeing clean 1-column fallback on the System card grid. |
| **Window corner radius** | `6 pt` outer mask | Porygon pure-CSD rounded window clip with `1 px` translucent outer border and multi-layer elevation shadow (`0 pt` when maximized or tiled). |
| **App icon** | `utilities-system-monitor` | Full-color VEX v1 bundle icon (`/apps/Monitor.app/icon.vex`), used in Pelipper dock, Wingull launcher, and Multitasking View. |
| **CSD HeaderBar height** | `44 pt` | Raised Pantheon top bar with subtle vertical gradient (`@header-bg-top` → `@header-bg-bottom`), `1 px` top inner highlight, and `1 px` `@border-subtle` bottom hairline. |
| **Window controls** | Close (`×`) **far left**; Maximize (`□`) **far right** | Strict 1:1 Pantheon CSD placement (`8 pt` outer margin, `6 pt` inter-control gap; no Minimize button). |
| **Bottom Summary Statusbar** | `30 pt` height (`Processes` view only) | Raised-border footer bar displaying live CPU, Memory, Storage/Swap, and GPU telemetry; slides smoothly away when viewing `System`. |

### 2.2 Window Layout Overview

```text
┌──────────────────────────────────────────────────────────────────────────────┐
│ [×]  [ 🔍 Search process name or PID ]   [ Processes | System ]      [⚙] [□] │  44 pt CSD HeaderBar
├───────────────────────────────────────────────────┬──────────────────────────┤  1 px hairline
│ Process / Application ▲      CPU    Memory    PID │ [48pt] Files.app     [R] │
├───────────────────────────────────────────────────┤        /apps/Files.app   │
│ [24] Files                  1.2%  38.4 MiB     14 │  PID 14 · Job: emerald   │
│      Job: emerald · 6 caps                        │  THR 2  · 6 Handles      │
│ ▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓ │ ──────────────────────── │
│ [24] Terminal               4.8%  24.1 MiB     19 │  CPU 4.8%    RAM 24.1 MiB│
│      Job: emerald · 5 caps                        │  [▁▂▃▄▃▂]    [▃▃▃▃▃▃]    │
│ ▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓ │ ──────────────────────── │
│ [24] Porygon                6.1%  64.0 MiB      9 │  Read/Write & Handles    │
│      System Compositor · 12 caps                  │  ↑ 12.4 MiB  ↓ 1.8 MiB   │
│                                                   │  [ Handle / Object List ]│
│                                                   │ ──────────────────────── │
│                                                   │ [Shut Down…] [End Proc…] │
├───────────────────────────────────────────────────┴──────────────────────────┤  1 px hairline
│  ⛭ 14%    ▤ 38%    ⌸ 33%    ◈ 6%                                      [ℹ]   │  30 pt Statusbar
└──────────────────────────────────────────────────────────────────────────────┘
```

### 2.3 HeaderBar Control Anatomy (Left → Right)

All HeaderBar controls align vertically to center (`align: center`) with `6 pt` horizontal inter-control gaps and `8 pt` outer window-edge padding. The empty horizontal spans flanking the centered `ModeButtons` act as window drag handles.

| Region | Order | Control | Tag / Widget | Dimensions & Icon | Behavior & States |
| :--- | :---: | :--- | :--- | :--- | :--- |
| **Start** | 1 | **Window Close** | CSD `<button class="flat">` | `28 × 28 pt` hit target, `16 pt` `window-close-symbolic` | Standard Pantheon close-left; dims in `:backdrop`. |
| **Start** | 2 | **Process Search Field** | `<search-field>` | `width: 210 pt` (`min: 150 pt` at `640 pt` window width), `height: 28 pt`, `border-radius: 4 pt`, leading `16 pt` `edit-find-symbolic`, trailing `edit-clear-symbolic` when non-empty | Placeholder: `"Search process name or PID"`. Visible only in **`Processes`** view (collapses cleanly via width/opacity transition when switching to **`System`**). Pressing `Ctrl+F` focuses and clears. Typing any printable key while `Processes` is active automatically captures input into the search field. |
| **Center** | 3 | **View Mode Switcher** | `<mode-buttons>` | Two homogeneous segments (`min-width: 96 pt` each, `height: 28 pt`, `border-radius: 4 pt` outer capsule, `1 px` shared center divider) | Switches `<stack>` between **`Processes`** and **`System`** with a smooth horizontal slide (`160 ms ease-out`, instant under reduced motion). Active segment renders recessed/elevated per theme with crisp primary foreground ink. Keyboard shortcuts: `Ctrl+1` (`Processes`), `Ctrl+2` (`System`). |
| **End** | 4 | **Settings Menu** | `<button class="flat">` → `<popover>` | `28 × 28 pt` hit target, `16–20 pt` `open-menu-symbolic` (gear icon) | Tooltip: `"Settings"` + muted `"F10"`. Opens the Settings Popover anchored directly below the gear button (`position: bottom`). |
| **End** | 5 | **Window Maximize / Restore** | CSD `<button class="flat">` | `28 × 28 pt` hit target, `16 pt` `window-maximize-symbolic` / `window-restore-symbolic` | Far-right Pantheon CSD convention. |

> **Architectural Scope Note (`Processes` | `System`):** Upstream `stsdc/monitor` includes a third `Logs` tab tied to `systemd-journald`. Ruby deliberately refuses systemd and journald; therefore Emerald's `Monitor.app` keeps the `ModeButtons` switcher strictly focused on **`Processes`** and **`System`**, giving both views generous visual breathing room and zero dead tabs.

### 2.4 Settings Popover (`open-menu-symbolic`)

Anchored below the trailing gear button (`width: 264 pt`, `padding: 12 pt`, `border-radius: 8 pt`, `1 px @border-popover`, soft elevation shadow):

| Section | Control | Visual Spec & Interaction |
| :--- | :--- | :--- |
| **Refresh Interval** | Label `"Update frequency"` (`13 pt` Medium) + stepped `<slider>` (`1`..`5` s) | Discrete snap ticks labeled below in `11 pt` `@text-secondary` tabular numerals: `1s`, `2s` *(default)*, `3s`, `4s`, `5s`. Takes effect **immediately** on release (updating Monitor's `Port` timer deadline live—no restart required). |
| **Divider** | `1 px` `@border-subtle` horizontal rule | `margin: 12 pt 0`. |
| **Display Preferences** | Two full-width toggle rows (`32 pt` height, label left, `<switch>` right) | 1. **Smooth resource charts** (default `on`; switches sparklines between smooth curves and crisp polyline steps).<br>2. **Show system & kernel jobs** (default `on`; when off, filters `Processes` to user-launched `/apps/*.app` instances only). |
| **Divider** | `1 px` `@border-subtle` horizontal rule | `margin: 12 pt 0`. |
| **Panel Integration** | Toggle row **"Show in top panel"** (`<switch>`, default `off`) + indented conditional `<check-box>` group (`padding-start: 12 pt`, `gap: 6 pt`, shown only when toggled on) | Exposes optional Wingull compact telemetry badges: `CPU percentage`, `Memory percentage`, `Storage I/O`, `Network throughput`. |

---

## 3. Processes / Applications View & Detail Drawer

### 3.1 Split-Pane Architecture

Below the HeaderBar, the **`Processes`** stack page uses a horizontal `<split-pane>` divided by a `1 px` `@border-subtle` vertical hairline (with a `6 pt` invisible drag hit slop centered on the divider):

| Pane | Default Width | Min Width | Max Width | Resize Behavior |
| :--- | :---: | :---: | :---: | :--- |
| **Leading — Process Table** | `480 pt` (remainder) | `340 pt` | Flexible | Absorbs all window resize delta (`grow: 1`). |
| **Trailing — Process Inspector Drawer** | `320 pt` | `280 pt` | `420 pt` | Fixed width during window resize; width & open/closed state persisted. Can be collapsed completely via the `Info` toggle button (`Ctrl+I`) or `Escape` when focused, expanding the table to full `800 pt` width. |

> **Narrow Window Behavior (`640–699 pt`):** When the window is resized below `700 pt` while the inspector drawer is open, the drawer narrows smoothly down to `280 pt`, keeping `>= 360 pt` for the Process Table (hiding the `PID` column below `420 pt` table width while keeping `Process / Application`, `CPU`, and `Memory` legible).

### 3.2 Process Table Visual Design

#### Column Structure & Sortable Headers

The table opens with a sticky **`28 pt`** header strip (`background: @table-header-bg`, `border-bottom: 1 px @border-subtle`). Clicking any column header sorts ascending/descending; the active sort column header promotes its label to `@text-primary` and renders a `12 pt` sort indicator chevron (`pan-down-symbolic` descending / `pan-up-symbolic` ascending, `4 pt` gap after label). Default sort on launch: **CPU descending** (tie-broken by Memory descending, then Name ascending).

| Column | Header Label | Width | Alignment | Content Format |
| :--- | :--- | :---: | :---: | :--- |
| **1** | `Process` *(or `Application`)* | `grow: 1`, `min-width: 200 pt` | Left (`start`) | Two-line composite cell: `24 × 24 pt` app/process VEX icon (`10 pt` trailing gap) + vertical text stack (`2 pt` gap): **Line 1:** `13 pt` SemiBold (`600`) display name (e.g., `Files`, `Terminal`, `Porygon`, `Overseer`), end-ellipsized (`…`). **Line 2:** `11 pt` Regular (`400`) `@text-secondary` subtext showing scope/capability summary (e.g., `PID 14 · Job: emerald · 6 handles` or `PID 1 · System Init · Protected`). |
| **2** | `CPU` | `72 pt` | **Right (`end`)** | `13 pt` Regular/Medium `tabular-nums`, formatted `0.0%`–`100%` (values `>= 75%` tint to `@status-warning-text`; values `>= 90%` tint to `@status-critical-text`). |
| **3** | `Memory` | `92 pt` | **Right (`end`)** | `13 pt` Regular `tabular-nums`, IEC binary units (`420 KiB`, `38.4 MiB`, `1.24 GiB`), representing committed private + attributed `VmObj` working set. |
| **4** | `PID` | `64 pt` | **Right (`end`)** | `12 pt` `Roboto Mono` (`tabular-nums`), `@text-secondary` (promotes to `@selected-fg` when selected). |

#### Row Geometry, Zebra Striping & Interactive States

| Property / State | Visual Specification |
| :--- | :--- |
| **Row height** | **`44 pt`** uniform fixed height (`padding: 6 pt 12 pt`), enabling O(1) virtualized scrolling and zero layout reflow during live updates. |
| **Cell horizontal padding** | `12 pt` outer leading/trailing edge; `8 pt` between adjacent numeric columns. |
| **Alternating rows (Zebra)** | Even rows: `@table-row-even` (`#FFFFFF` Light / `#2A2C30` Dark). Odd rows: `@table-row-odd` (`#F5F6F8` Light / `#25272B` Dark). Zero heavy horizontal gridlines—subtle alternating fill preserves elementary's clean visual calm. |
| **Hover (unselected)** | `@hover-tint` (`rgba(0, 0, 0, 0.045)` Light / `rgba(255, 255, 255, 0.06)` Dark), smooth `80 ms` feedback. |
| **Selected (window focused)** | Solid active accent fill **`@accent-500`** (`#3689E6` default Blue) with pure **`#FFFFFF`** primary ink and **`rgba(255, 255, 255, 0.82)`** secondary subtext (for **Yellow** accent, ink switches automatically to `#2B1F00` and `rgba(43, 31, 0, 0.78)` to guarantee `>= 4.5:1` contrast). Mouse selection and keyboard focus selection share the exact same accent highlight so there is never visual ambiguity. |
| **Selected (`:backdrop` unfocused)** | Muted neutral selection fill (`rgba(0, 0, 0, 0.10)` Light / `rgba(255, 255, 255, 0.12)` Dark) with `@text-primary` and `@text-secondary` ink. |
| **Protected / System badge** | Non-terminable core processes (`overseer`, kernel worker threads) append a subtle `12 pt` `security-high-symbolic` glyph (`@text-muted`) next to their subtext so users recognize critical system boundaries at a glance. |
| **Empty Search State** | Centered inside the table viewport: `48 pt` `edit-find-symbolic` (`@text-muted`), `16 pt` SemiBold `"No Matching Processes"`, `12 pt` `@text-secondary` `"Try searching by application name, job name, or PID."` |

### 3.3 Process Detail Inspector Drawer (`ProcessInfoView`)

Selecting any row populates the trailing Inspector Drawer (`padding: 12 pt`, scrollable middle body with pinned header and pinned bottom action bar, `background: @surface-inspector`):

#### A. Inspector Header (`ProcessInfoHeader`)
- **Leading Icon + State Badge (`<overlay>`):**
  - `48 × 48 pt` full-color `.app` VEX icon (fallback `application-x-executable`).
  - Bottom-start floating state pill (`border-radius: 99 pt`, `height: 18 pt`, `padding: 0 6 pt`, `10 pt` Bold `tabular-nums`, crisp white ink):
    - **`R`** (Running / Runnable): Aqua Blue (`#3689E6`)
    - **`W`** (Waiting on `Port` / Idle): Graphite (`#667885`)
    - **`B`** (Blocked on I/O or IPC): Mint (`#28BCA3`)
    - **`S`** (Suspended / Stopped): Orange (`#F37329`)
    - **`Z`** (Exiting / Reaping): Strawberry Red (`#C6262E`)
  - Hovering the state pill displays a plain-English tooltip explaining the process execution state.
- **Title & Command Path (`gap: 2 pt`):**
  - `H2` (`16 pt` Bold, `@text-primary`, end-ellipsized): Friendly `.app` or service name (e.g., `Files`).
  - Secondary subtitle (`11 pt` `Roboto Mono`, `@text-secondary`, selectable, end-ellipsized): Executable or bundle path (e.g., `/apps/Files.app (milotic.exe)`).
- **Compact Metadata Pill Row (`wrap: wrap`, `gap: 6 pt`, `margin-top: 8 pt`):**
  - Modeled on elementary's `LabelRoundy` pattern: a small `10 pt` uppercase muted caption stacked above a `20 pt`-tall rounded pill (`border-radius: 10 pt`, `padding: 0 8 pt`, `11 pt` SemiBold `tabular-nums`, selectable text):
    - **`PID`** (`14`)
    - **`JOB`** (`emerald` — neutral pill for user apps; Banana/Orange tinted pill for desktop session services; Strawberry Red pill for PID 1 `overseer` / kernel)
    - **`THREADS`** (`2`)
    - **`HANDLES`** (`6`)
    - **`RUNTIME`** (`Kahlua` / `Hydro` / `Kyogre`)

#### B. Live Process Telemetry (CPU & Memory)
Separated from the header by a `1 px @border-subtle` horizontal rule (`margin: 12 pt 0`):
- **2-column `<grid>` (`gap: 12 pt`):**
  - **Column 0 — Process CPU:** Header `CPU` (`11 pt` Bold `@text-secondary`) + right-aligned tabular value (`4.8%`, `13 pt` SemiBold `@text-primary`), above a `56 pt`-tall framed `<canvas>` sparkline (rounded `6 pt`, `1 px @border-subtle`, **Aqua Blue** stroke + `20%` tinted area fill, 60-sample rolling window).
  - **Column 1 — Process Memory:** Header `Memory` (`11 pt` Bold `@text-secondary`) + right-aligned tabular value (`38.4 MiB`, `13 pt` SemiBold `@text-primary`), above a `56 pt`-tall framed `<canvas>` sparkline (**Mint / Green** stroke + `20%` tinted area fill) plus a compact `4 pt` **Job Quota Bar** below when the owning `Job` has a memory cap (e.g., `38.4 MiB of 256 MiB quota`).

#### C. I/O Counters & Capability Handles List
- **I/O Summary Row (2-column `<grid>`, `gap: 12 pt`, `margin-top: 12 pt`):**
  - **Storage I/O:** `11 pt` Bold heading `"Storage I/O"`, followed by `go-up-symbolic` (`14 pt`, **Purple**) Read total and `go-down-symbolic` (`14 pt`, **Orange**) Write total in `12 pt` `tabular-nums`.
  - **IPC / Ports:** `11 pt` Bold heading `"IPC & Faults"`, followed by tabular counters for `Messages/s` and `Page Faults`.
- **Capability Handles & Open Objects (`margin-top: 12 pt`, `grow: 1`):**
  - Section heading: `"Capability Handles"` (`11 pt` Bold `@text-secondary`) + count pill.
  - Scrollable `<list-box>` (`max-height: 200 pt`, `border: 1 px @border-subtle`, `border-radius: 6 pt`, `background: @surface-well`):
    - Each row (`28 pt` height, `padding: 4 pt 8 pt`, `1 px` subtle bottom divider):
      - `14 pt` symbolic object icon (`VmObj`, `Port`, `ChannelEnd`, `Dir`, `File`, `Device`).
      - Monospace slot/object label (`11 pt` `Roboto Mono`, `@text-primary`, e.g., `Slot 3 · H_APP_WINDOW (ChannelEnd)` or `Slot 4 · fonts.glyf (VmObj)`).
      - Trailing rights pill (`10 pt` SemiBold, muted neutral, e.g., `RO`, `RW`, `IPC`).

#### D. Protected Process InfoBar & Action Bar
- **Protected Banner (conditional):** When a protected process (`overseer`, kernel `Proc`, or Monitor itself) is selected, a compact inline info strip (`background: @infobar-info-bg`, `border-radius: 6 pt`, `padding: 8 pt 10 pt`, `dialog-information-symbolic` + `11 pt` copy `"System service protected by capability policy."`) appears above the action bar.
- **Pinned Bottom Action Bar (`padding-top: 12 pt`, `border-top: 1 px @border-subtle`, horizontal flex `justify: end`, `gap: 6 pt`):**
  - **`Shut Down…`** — Standard raised neutral `<button>` (`height: 30 pt`, `padding: 0 12 pt`, tooltip `"Ask process to close cleanly · Ctrl+E"`). Requests graceful close via the app's window/session `ChannelEnd`.
  - **`End Process…`** — Semantic **`.destructive`** `<button>` (`height: 30 pt`, `padding: 0 12 pt`, Strawberry Red `#C6262E` Light / `#ED5353` Dark with high-contrast text, tooltip `"Force terminate process immediately · Ctrl+K"`). Terminates the target `Proc` / child `Job` and triggers deterministic DMA/IOMMU teardown.
  - Both buttons become `:disabled` (`opacity: 0.42`) when the selected process is protected or no row is selected.

#### E. Confirmation Dialogs (Forgiving Apple / Pantheon HIG)
Both termination actions present a clean modal `<dialog>` (`width: 420 pt`, `padding: 24 pt`, `border-radius: 8 pt`):
- **Shut Down Dialog:** `48 pt` `system-shutdown` icon with `16 pt` `dialog-question` badge; primary `H2` copy `"Ask “<App Name>” to shut down?"`; secondary `12 pt` `@text-secondary` copy `"The application will be asked to save state and close cleanly. Unresponsive processes may not quit."`; right-aligned `Cancel` (default focus on `Escape`) + `.suggested` **`Shut Down`**.
- **End Process (Force Quit) Dialog:** `48 pt` `computer-fail` icon with `16 pt` `process-stop` badge; primary `H2` copy `"Force “<App Name>” to end immediately?"`; secondary `12 pt` `@text-secondary` copy `"Any unsaved work will be lost. Use Shut Down first unless the process is unresponsive."`; right-aligned `Cancel` + `.destructive` **`End Process`**.

### 3.4 Bottom Summary Statusbar (`Processes` View Only)

Spanning the full bottom edge (`height: 30 pt`, `padding: 0 12 pt`, `background: @statusbar-bg`, `border-top: 1 px @border-subtle`):
- **Start (Left) telemetry group (`gap: 16 pt`, `align: center`):**
  1. `cpu-symbolic` (`16 pt`, tinted Aqua Blue) + `12 pt` `tabular-nums` (`14%`, tooltip `"2.85 GHz · 8 Cores"`).
  2. `ram-symbolic` (`16 pt`, tinted Mint/Green) + `12 pt` `tabular-nums` (`38%`, tooltip `"6.1 GiB / 16.0 GiB"`).
  3. `drive-harddisk-symbolic` (`16 pt`, tinted Orange) + `12 pt` `tabular-nums` (`33%`, tooltip `"42.8 GiB / 128.0 GiB"`).
  4. `gpu-symbolic` (`16 pt`, tinted Purple) + `12 pt` `tabular-nums` (`6%`, hidden cleanly when hardware GPU telemetry is unavailable).
- **End (Right) inspector toggle (`align: center`):**
  - Flat toggle button **`Info`** (`height: 22 pt`, `padding: 0 8 pt`, `14 pt` `view-sidebar-end-symbolic` + `11 pt` Medium `"Info"`, tooltip `"Show or hide process details · Ctrl+I"`). Displays recessed active state when the Process Inspector Drawer is expanded.

---

## 4. System / Resources View Design

Switching `<mode-buttons>` to **`System`** hides the HeaderBar search field and bottom statusbar, revealing a clean, vertically scrollable elementary **Card Grid** (`padding: 12 pt`, `gap: 12 pt`, centered inside a `max-width: 1040 pt` clamp when maximized).

### 4.1 Responsive Card Grid Geometry

```text
┌──────────────────────────────────────────────────────────────────────────────┐
│ [×]                                      [ Processes | System ]      [⚙] [□] │
├──────────────────────────────────────────────────────────────────────────────┤
│ ┌────────────────────────────────────┐ ┌───────────────────────────────────┐ │
│ │ ⛭ Processor   [i]            24%  │ │ ▤ Memory                    38%   │ │
│ │   AMD Ryzen / ARM64 · 8 Cores      │ │   6.1 GiB / 16.0 GiB              │ │
│ │   ████████░░░░░░░░░░░░░░░░░░░░░░   │ │   ████████████░░░░░░░░░░░░░░░░░   │ │
│ │   [ Live Aqua Blue Area Chart  ]   │ │   [ Live Mint/Green Area Chart ]  │ │
│ │   C0 ██░░ 22%   C1 ████ 48%        │ │   Used     6.1 GiB  Shared 1.2 GiB│ │
│ │   C2 █░░░ 11%   C3 ██████ 79% ⚠   │ │   Avail    9.9 GiB  Kernel 412 MiB│ │
│ │   C4 ██░░ 19%   C5 █░░░  9%        │ │   Total   16.0 GiB  DMA     64 MiB│ │
│ │   C6 ███░ 34%   C7 █░░░ 14%        │ │                                   │ │
│ │   Freq: 2.85 GHz  Temp: 46 °C      │ │                                   │ │
│ └────────────────────────────────────┘ └───────────────────────────────────┘ │
│ ┌────────────────────────────────────┐ ┌───────────────────────────────────┐ │
│ │ ⌸ Storage                    33%   │ │ 🖥 Hardware & Security            │ │
│ │   ┌──────────────────────────────┐ │ │   OS        Ruby OS (x86_64)      │ │
│ │   │ System NVMe · /dev/nvme0     │ │ │   Display   2560×1440 @ 200%      │ │
│ │   │ 42.8 GiB / 128.0 GiB         │ │ │   W^X       ● Enforced (0 RWX)    │ │
│ │   │ ██████████░░░░░░░░░░░░░░░░░░ │ │ │   Sandbox   ● Capability Isolated │ │
│ │   └──────────────────────────────┘ │ │   IOMMU     ● Active DMA Fencing  │ │
│ │   Write 18.4 MiB/s  Read 64.2 MiB/s│ │   Workloads 6 Jobs · 14 Procs     │ │
│ │   [ Live Orange/Purple I/O Bar ]   │ │   Network   ↓ 1.2 Mb/s ↑ 140 Kb/s │ │
│ └────────────────────────────────────┘ └───────────────────────────────────┘ │
└──────────────────────────────────────────────────────────────────────────────┘
```

- **2-Column Layout (`window width >= 720 pt`):** `<grid>` with `grid-columns: repeat(2, 1fr)`, `gap: 12 pt`. Top row pairs **Processor (CPU)** and **Memory**; second row pairs **Storage** and **Hardware & Security** (with an optional full-width **Graphics / Accelerator** card appended below if discrete/RDNA GPU telemetry is present).
- **1-Column Fallback (`window width 640–719 pt`):** Smoothly reflows to `grid-columns: 1fr` with `12 pt` vertical spacing so zero labels truncate or collide.
- **Card Container Styling (`.resource-card`):**
  - `background: @card-bg` (`#FFFFFF` Light / `#2D3035` Dark)
  - `border: 1 px @border-card`
  - `border-radius: 8 pt`
  - `padding: 16 pt` (`12 pt` top/bottom internal vertical rhythm)
  - `box-shadow`: `0 1 pt 2 pt rgba(0, 0, 0, 0.06), 0 1 pt 0 inset @inner-highlight` (Light) / `0 2 pt 4 pt rgba(0, 0, 0, 0.28), 0 1 pt 0 inset @inner-highlight` (Dark).

### 4.2 Card 1 — Processor (CPU) — Aqua Blue

| Element | Visual & UX Specification |
| :--- | :--- |
| **Header Row** | Leading `20 pt` `cpu-symbolic` (tinted **Aqua Blue 500/300**) + `H3` title **`Processor`** (`14 pt` SemiBold) + compact circular `22 × 22 pt` **`dialog-information-symbolic`** popover button (`6 pt` after title) + muted `11 pt` hardware subtitle below (e.g., `x86_64 · 8 Cores`). Trailing monochrome **`24 pt` Medium `tabular-nums`** aggregate utilization readout (e.g., `24%`). |
| **Primary Meter Bar** | Full-width `8 pt`-tall rounded progress track (`border-radius: 4 pt`, `@meter-track-bg`) with smooth **Aqua Blue** fill (`linear-gradient(horizontal, @cpu-fill-start, @cpu-fill-end)` — `#3689E6` → `#64BAFF` Light; `#3689E6` → `#8CD5FF` Dark). |
| **Live History Sparkline** | `84 pt`-tall framed `<canvas>` (`border: 1 px @border-subtle`, `border-radius: 6 pt`, `@chart-bg`) with subtle `25% / 50% / 75%` horizontal dashed hairlines and Aqua Blue smooth line (`1.5 pt` stroke) + `18%` vertical translucent area fill. |
| **Per-Core Compact Bars** | Section micro-header `"Cores"` (`10 pt` Bold uppercase `@text-muted`) above a tight 2-column `<grid>` (`gap: 6 pt 12 pt`; switches to 4-column when `> 8` cores and card width `>= 420 pt`). Each core row (`18 pt` height) aligns horizontally: **`C0`** (`24 pt` width, `11 pt` `Roboto Mono` `@text-secondary`) + **`5 pt`-tall horizontal mini meter bar** (`grow: 1`, rounded `3 pt`) + **`22%`** (`34 pt` width, right-aligned `11 pt` `tabular-nums` `@text-primary`).<br>**Load Threshold Tinting (matches upstream elementary Monitor):**<br>• `0–75%`: **Aqua Blue** (`#3689E6` Light / `#64BAFF` Dark)<br>• `76–85%`: **Yellow / Banana** (`#D48E15` Light / `#FFE16B` Dark)<br>• `86–90%`: **Orange** (`#F37329` Light / `#FFA154` Dark)<br>• `> 90%`: **Strawberry Red** (`#C6262E` Light / `#ED5353` Dark) |
| **Footer Telemetry Pills** | Horizontal row (`gap: 12 pt`, `margin-top: 8 pt`) of compact `LabelRoundy` pills: **Frequency** (`2.85 GHz`), **Temperature** (`46 °C`, omitted if sensor absent), and **Uptime / Load**. |
| **CPU Info Popover** | Anchored to the circular `i` button (`width: 380 pt`, `height: 290 pt`, `padding: 12 pt`): centered `<mode-buttons>` switching **`General`** (Vendor, Model, Architecture, L1i/L1d/L2/L3 caches, Address Sizes) \| **`Features`** (wrapped monospace pill badges for ISA extensions: `AVX2`, `AES`, `NEON`, `SMAP`, `SMEP`) \| **`Security`** (hardware mitigations & isolation status). |

### 4.3 Card 2 — Memory — Mint / Green

| Element | Visual & UX Specification |
| :--- | :--- |
| **Header Row** | Leading `20 pt` `ram-symbolic` (tinted **Mint / Green**) + `H3` title **`Memory`** (`14 pt` SemiBold) + muted `11 pt` subtitle (`6.1 GiB of 16.0 GiB`). Trailing monochrome **`24 pt` Medium `tabular-nums`** percentage readout (`38%`). |
| **Segmented Utilization Bar** | Full-width `8 pt`-tall rounded bar (`border-radius: 4 pt`, `@meter-track-bg`) divided into crisp contiguous fill segments (`1 px` card-colored hairline seam between non-zero segments):<br>• **Active App / Job Memory:** **Mint / Green 500** (`#28BCA3` or `#68B723` Light / `#43D6B5` or `#9BDB4D` Dark)<br>• **Shared `VmObj` (Fonts, Icons, Code):** **Mint / Green 300** (`#43D6B5` / `#9BDB4D` at `70%` opacity)<br>• **Kernel / Pinned DMA:** **Graphite 300** (`#667885` Light / `#95A3AB` Dark)<br>At `>= 90%` committed memory, the active fill transitions smoothly to Orange/Strawberry warning tones. |
| **Live History Sparkline** | `84 pt`-tall framed `<canvas>` matching the CPU card's height and gridlines, plotted in **Mint / Green** (`#28BCA3` / `#68B723` stroke, `18%` fill) so the top row aligns edge-to-edge horizontally. |
| **Compact Breakdown Grid** | 2-column × 3-row `<grid>` (`gap: 8 pt 16 pt`, `margin-top: 8 pt`) displaying monochrome `tabular-nums` values (`13 pt` SemiBold) beneath `10 pt` `@text-secondary` captions with `6 pt` circular color legend dots where applicable: **Used**, **Available**, **Total**, **Shared `VmObj`**, **Kernel / Slab**, and **DMA Pinned** (plus **Swap** only if a paging device is explicitly mounted). |

### 4.4 Card 3 — Storage & I/O — Orange / Purple

| Element | Visual & UX Specification |
| :--- | :--- |
| **Header Row** | Leading `20 pt` `drive-harddisk-symbolic` (tinted **Orange 500/300**) + `H3` title **`Storage`** (`14 pt` SemiBold) + muted `11 pt` subtitle (`1 Volume Mounted` or aggregate capacity). Trailing monochrome **`24 pt` Medium `tabular-nums`** primary volume usage (`33%`). |
| **Drive Sub-Cards** | Vertically stacked inset sub-cards (`gap: 8 pt`, `padding: 10 pt 12 pt`, `border-radius: 6 pt`, `background: @surface-well`, `border: 1 px @border-subtle`)—one per detected block device/volume:<br>• **Top row:** Device/Volume name (`13 pt` SemiBold, e.g., `System Disk`) left; usage fraction (`42.8 / 128.0 GiB`, `11 pt` `tabular-nums` `@text-secondary`) right.<br>• **Middle row:** Muted device path & transport badge (`nvme0n1 · NVMe` or `vda · VirtIO-Blk`, `11 pt` `Roboto Mono` `@text-muted`; shows `"Not mounted"` if unmounted).<br>• **Capacity Meter:** Full-width `6 pt`-tall rounded bar filled in **Orange** (`#F37329` Light / `#FFA154` Dark; steps to Strawberry Red `#C6262E` / `#ED5353` at `>= 90%` full). |
| **Live Throughput Strip** | Horizontal row (`gap: 12 pt`, `margin-top: 10 pt`) of color-coded `LabelRoundy` pills:<br>• **Write** pill tinted **Orange** (`@pill-orange-bg` + `@pill-orange-fg`), e.g., `18.4 MiB/s`<br>• **Read** pill tinted **Purple** (`@pill-purple-bg` + `@pill-purple-fg`), e.g., `64.2 MiB/s`<br>Followed by a compact `48 pt`-tall dual-series throughput `<canvas>` (Orange Write curve + Purple Read curve) or dual proportional activity meters. |

### 4.5 Card 4 — Hardware, Network & Security Specs — Monochrome & Semantic Status

| Element | Visual & UX Specification |
| :--- | :--- |
| **Header Row** | Leading `20 pt` `computer-symbolic` (tinted `@text-secondary`) + `H3` title **`Hardware & Security`** (`14 pt` SemiBold) + muted `11 pt` subtitle (`Ruby Bare-Metal Host`). |
| **Structured Spec Rows** | Clean key-value `<list-box>` (zero outer box border, `1 px @border-hairline` between rows, `28 pt` minimum row height, `padding: 4 pt 0`):<br>• **Operating System:** `Ruby OS` · `<arch>` (`x86_64` / `aarch64`)<br>• **Display & Scale:** `2560 × 1440 @ 200% (Retina Q16.16)`<br>• **Graphics Backend:** `VirtIO-GPU` / `UEFI GOP` / `RDNA`<br>• **Network (`network.exe`):** Inline compact tabular readout `↓ 1.2 Mb/s` (**Aqua Blue** glyph) · `↑ 140 Kb/s` (**Purple** glyph), or `"Offline"` muted.<br>• **Active Isolation:** `6 Jobs · 14 Procs · 84 Handles` (monochrome `tabular-nums`)<br>• **W^X Memory Protection:** Compact Green status pill (`emblem-enabled-symbolic` + `Enforced · 0 RWX Pages`)<br>• **Capability Sandbox:** Compact Green status pill (`security-high-symbolic` + `Active · Least Privilege`)<br>• **DMA / IOMMU Fencing:** Compact Green pill (`Active`) or neutral Graphite pill (`Software / VirtIO`) |

> **Optional Discrete GPU Card:** When a supported hardware GPU/accelerator exposes utilization, VRAM, and temperature telemetry, a fifth full-width `.resource-card` (**`Graphics`**) renders below Row 2 using the exact same card grammar (Purple primary fill `#A56DE2` / `#CD9EF7`, monochrome `24 pt` utilization readout, VRAM bar, and Temperature pill).

---

## 5. Light & Dark Theme Color Tokens & Contrast Guarantees

All styling binds exclusively to Milotic semantic tokens (`@token` in `system.css` + Monitor's local `style.css`). Hardcoded single-theme hex colors are forbidden in layout rules. Every text token guarantees **`>= 4.5:1` WCAG AA** contrast against its parent surface; every meter bar, badge border, and active icon guarantees **`>= 3.0:1`** non-text contrast.

### 5.1 Surfaces, Chrome & Neutral Typography

| Semantic Token | Light Mode | Dark Mode | Role & Contrast Notes |
| :--- | :---: | :---: | :--- |
| `@window-bg` | `#FAFAFA` | `#24262A` | Main window & System card grid canvas |
| `@header-bg-top` | `#F5F5F5` | `#34373D` | CSD HeaderBar top gradient stop |
| `@header-bg-bottom` | `#E8E8E8` | `#2C2F34` | CSD HeaderBar bottom gradient stop |
| `@statusbar-bg` | `#F0F0F0` | `#2B2E33` | Bottom summary statusbar (`Processes` view) |
| `@card-bg` | `#FFFFFF` | `#2E3137` | System resource cards & popover containers |
| `@surface-inspector` | `#F6F7F9` | `#282B30` | Trailing Process Inspector drawer background |
| `@surface-well` | `#F2F3F5` | `#212327` | Inset drive sub-cards, handle list, search entry well |
| `@table-row-even` | `#FFFFFF` | `#2A2D32` | Process table even rows |
| `@table-row-odd` | `#F5F6F8` | `#25282D` | Process table odd zebra rows |
| `@chart-bg` | `#FBFBFB` | `#202226` | Sparkline / graph interior surface |
| `@meter-track-bg` | `rgba(0, 0, 0, 0.08)` | `rgba(255, 255, 255, 0.11)` | Progress & per-core bar recessed track |
| `@border-subtle` | `rgba(0, 0, 0, 0.14)` | `rgba(0, 0, 0, 0.42)` | Hairline dividers, HeaderBar bottom, split seam |
| `@border-card` | `rgba(0, 0, 0, 0.12)` | `rgba(255, 255, 255, 0.09)` | Crisp `1 px` card & popover outline |
| `@inner-highlight` | `rgba(255, 255, 255, 0.75)` | `rgba(255, 255, 255, 0.06)` | `1 px` top specular bevel on HeaderBar & cards |
| `@text-primary` | `#262626` (`14.7:1`) | `#F2F3F5` (`13.2:1`) | Headings, process names, primary tabular readouts |
| `@text-secondary` | `#555761` (`7.1:1`) | `#A8ADB8` (`6.8:1`) | Subtext, column headers, units, spec keys |
| `@text-muted` | `#6E717A` (`4.8:1`) | `#858B96` (`4.6:1`) | Placeholders, section micro-labels, inactive icons |
| `@text-backdrop` | `#7E8087` | `#767B85` | HeaderBar text & controls when window is unfocused |

### 5.2 Semantic Resource Accents & Thresholds

| Resource / Semantic Role | Light Mode Fill / Stroke | Dark Mode Fill / Stroke | Light Pill Surface / Ink | Dark Pill Surface / Ink |
| :--- | :---: | :---: | :---: | :---: |
| **CPU — Aqua Blue** | `#3689E6` (`Blue 500`, `3.6:1` UI) | `#64BAFF` (`Blue 300`, `7.8:1` UI) | `rgba(54,137,230,0.14)` / `#0D52BF` (`6.8:1`) | `rgba(100,186,255,0.20)` / `#8CD5FF` (`8.9:1`) |
| **Memory — Mint / Green** | `#28BCA3` (`Mint 500`) / `#4E9A16` (`Green`) | `#43D6B5` (`Mint 300`) / `#9BDB4D` (`Green 300`) | `rgba(40,188,163,0.15)` / `#006B5E` (`5.9:1`) | `rgba(67,214,181,0.20)` / `#89FFDD` (`10.4:1`) |
| **Storage / Write — Orange** | `#D95B16` (`Orange 550`, `3.7:1` UI) | `#FFA154` (`Orange 300`, `8.1:1` UI) | `rgba(243,115,41,0.15)` / `#A62100` (`6.4:1`) | `rgba(255,161,84,0.20)` / `#FFC27D` (`9.2:1`) |
| **Storage Read / GPU — Purple** | `#8E52D1` (`Purple 550`, `4.8:1` UI) | `#CD9EF7` (`Purple 300`, `7.9:1` UI) | `rgba(165,109,226,0.15)` / `#5E2B97` (`7.3:1`) | `rgba(205,158,247,0.20)` / `#E4C6FA` (`10.1:1`) |
| **Load Warning (`76–85%`)** | `#C47F0A` (`Yellow 700`) | `#FFE16B` (`Yellow 300`) | `rgba(249,196,64,0.26)` / `#7A4600` (`6.7:1`) | `rgba(255,225,107,0.20)` / `#FFF394` (`11.2:1`) |
| **High Load (`86–90%`)** | `#D95B16` (`Orange 550`) | `#FFA154` (`Orange 300`) | `rgba(243,115,41,0.22)` / `#9E2600` (`6.8:1`) | `rgba(255,161,84,0.22)` / `#FFC27D` (`9.2:1`) |
| **Critical (`> 90%`) / `.destructive`** | `#C6262E` (`Red 500`, `5.2:1` w/ `#FFF`) | `#ED5353` (`Red 300`, `#1F0505` or `#C6262E` button w/ `#FFF`) | `rgba(198,38,46,0.15)` / `#A10705` (`6.9:1`) | `rgba(237,83,83,0.22)` / `#FF8C82` (`6.7:1`) |
| **Security OK (`W^X`, `Sandbox`)** | `#3A9104` (`Green 700`) | `#9BDB4D` (`Green 300`) | `rgba(104,183,35,0.15)` / `#206B00` (`6.5:1`) | `rgba(155,219,77,0.20)` / `#D1FF82` (`11.8:1`) |

> **Active Desktop Accent Binding:** Table row selection, search focus rings, slider active tracks, toggle switches, and `.suggested` dialog buttons strictly follow the active desktop Aqua accent (`Blue`, `Purple`, `Pink`, `Red`, `Orange`, `Yellow`, `Green`, `Graphite`), switching cleanly in a single damage-rect repaint whenever the user updates Appearance in `Settings.app`.

---

## 6. Typography Scale & Spacing Rhythm

### 6.1 Typography Scale (`Inter` + `Roboto Mono` via `fonts.glyf`)

Every live numeric value (percentages, bytes, GHz, temperatures, PIDs, thread/handle counts) **must** enable **`tabular-nums`** (`font-variant-numeric: tabular-nums`) so digits maintain fixed advance width and never shimmer horizontally during live refresh.

| Role | Typeface | Size | Weight | Line Height | Color Token | Usage |
| :--- | :--- | :---: | :---: | :---: | :--- | :--- |
| **Hero Metric** | Inter (`tnum`) | `24 pt` | Medium (`500`) | `28 pt` | `@text-primary` | Card top-right primary readouts (`24%`, `38%`, `33%`) |
| **Inspector Title (`H2`)** | Inter | `16 pt` | Bold (`700`) | `20 pt` | `@text-primary` | Selected process/app name in Inspector Header & Dialog titles |
| **Card Title (`H3`)** | Inter | `14 pt` | SemiBold (`600`) | `18 pt` | `@text-primary` | Resource card headers (`Processor`, `Memory`, `Storage`, `Hardware & Security`) |
| **Primary Row / Control** | Inter | `13 pt` | SemiBold (`600`) / Regular (`400`) | `17 pt` | `@text-primary` | Process names (`600`), table numeric columns (`400 tnum`), HeaderBar `ModeButtons`, push buttons, dialog body |
| **Secondary / Statusbar** | Inter (`tnum`) | `12 pt` | Regular (`400`) / Medium (`500`) | `16 pt` | `@text-primary` / `@text-secondary` | Bottom statusbar percentages, drive capacity lines, spec values, popover options |
| **Muted Subtext / Headers** | Inter | `11 pt` | SemiBold (`600`) / Regular (`400`) | `15 pt` | `@text-secondary` | Table column headers (`600`), process capability/PID subtext (`400`), per-core `%` (`tnum`), card subtitles |
| **Micro Captions & Pills** | Inter (`tnum`) | `10 pt` | Bold (`700`) / SemiBold (`600`) | `13 pt` | `@text-muted` / pill ink | `LabelRoundy` captions (`PID`, `JOB`, `THREADS`), state badge (`R`), capability rights (`RO`, `RW`), slider tick marks |
| **Technical Monospace** | Roboto Mono | `11–12 pt` | Regular (`400`) | `15 pt` | `@text-secondary` | PID column, core indices (`C0`–`C7`), bundle/executable paths, capability handle slot rows, ISA feature tags |

### 6.2 `6 / 12 / 24 pt` HIG Spacing Rhythm

| Step | Value | Canonical Usage in `Monitor.app` |
| :--- | :---: | :--- |
| **Micro** | `3–4 pt` | Icon-to-label gap inside pills/status badges; line gap between primary row title and muted subtext; inner button radius (`4 pt`). |
| **Half (`HALF`)** | `6 pt` | Inter-control gap in HeaderBar and Action Bar; per-core vertical row gap; `LabelRoundy` pill wrap gap; table row vertical padding; window corner radius (`6 pt`). |
| **Single (`SINGLE`)** | `12 pt` | Outer System grid margin; inter-card grid gap; Inspector Drawer outer padding; horizontal table cell padding; section separator vertical margins; popover inner padding. |
| **Card Inner** | `16 pt` | Resource card interior padding (`padding: 16 pt`) giving large `24 pt` hero metrics visual poise. |
| **Double (`DOUBLE`)** | `24 pt` | Modal confirmation dialog outer padding; vertical separation between major empty-state blocks. |

---

## 7. Icon Inventory (VEX v1 / `icons.vpk`)

All icons resolve from the shared read-only `icons.vpk` (`H_APP_ICONS`) pack compiled from upstream `elementary/icons`, plus Monitor's bundled `icon.vex`. Monochrome `-symbolic` icons are tinted dynamically by Milotic/VEX at render time.

| Icon Name | Style | Logical Size(s) | Surface / Tint Role | Where Used |
| :--- | :---: | :---: | :--- | :--- |
| `utilities-system-monitor` | Full-color VEX | `48 / 64 pt` | App identity | `/apps/Monitor.app/icon.vex`, Pelipper dock, launcher |
| `window-close-symbolic` | Symbolic | `16 pt` | `@text-primary` / `@text-backdrop` | HeaderBar far-left Close button |
| `window-maximize-symbolic` | Symbolic | `16 pt` | `@text-primary` / `@text-backdrop` | HeaderBar far-right Maximize button |
| `window-restore-symbolic` | Symbolic | `16 pt` | `@text-primary` / `@text-backdrop` | HeaderBar far-right Restore button (when maximized) |
| `edit-find-symbolic` | Symbolic | `16 pt` | `@text-muted` (`48 pt` in empty state) | HeaderBar search entry leading icon; empty search state |
| `edit-clear-symbolic` | Symbolic | `16 pt` | `@text-secondary` | HeaderBar search entry trailing clear button |
| `open-menu-symbolic` | Symbolic | `16–20 pt` | `@text-primary` | HeaderBar trailing Settings popover trigger |
| `view-sidebar-end-symbolic` | Symbolic | `14–16 pt` | `@text-primary` / `@accent-500` active | Bottom statusbar `Info` inspector drawer toggle |
| `pan-up-symbolic` / `pan-down-symbolic` | Symbolic | `12 pt` | `@text-primary` | Active sortable column header direction chevron |
| `cpu-symbolic` | Symbolic | `16 / 20 pt` | Aqua Blue (`#3689E6` / `#64BAFF`) | Statusbar CPU readout; System `Processor` card header |
| `ram-symbolic` | Symbolic | `16 / 20 pt` | Mint/Green (`#28BCA3` / `#43D6B5`) | Statusbar Memory readout; System `Memory` card header |
| `drive-harddisk-symbolic` | Symbolic | `16 / 20 pt` | Orange (`#D95B16` / `#FFA154`) | Statusbar Storage readout; System `Storage` card header |
| `swap-symbolic` | Symbolic | `16 pt` | `@text-secondary` | Conditional Swap readout (when paging is active) |
| `gpu-symbolic` | Symbolic | `16 / 20 pt` | Purple (`#8E52D1` / `#CD9EF7`) | Optional Statusbar & System `Graphics` card header |
| `computer-symbolic` | Symbolic | `20 pt` | `@text-secondary` | System `Hardware & Security` card header |
| `network-transmit-receive-symbolic` | Symbolic | `16 pt` | `@text-secondary` | Network throughput row in Hardware & Security card |
| `dialog-information-symbolic` | Symbolic | `16 pt` | `@text-secondary` | CPU Info popover circular button; protected-process InfoBar |
| `go-up-symbolic` | Symbolic | `14 pt` | Purple (`#8E52D1` / `#CD9EF7`) | Process & Storage Read I/O indicator |
| `go-down-symbolic` | Symbolic | `14 pt` | Orange (`#D95B16` / `#FFA154`) | Process & Storage Write I/O indicator |
| `security-high-symbolic` | Symbolic | `12 / 14 pt` | `@text-muted` / Green security pill | Protected system process indicator; Capability Sandbox row |
| `emblem-enabled-symbolic` | Symbolic | `14 pt` | Green (`#3A9104` / `#9BDB4D`) | W^X & IOMMU active security status badges |
| `application-x-executable` | Full-color VEX | `24 / 48 pt` | Fallback app icon | Generic processes without a `.app` bundle `icon.vex` |
| `system-run-symbolic` | Symbolic | `14 pt` | `@text-secondary` | Capability Handle list rows (`Port` / `ChannelEnd` / `VmObj`) |
| `system-shutdown` + `dialog-question` | Full-color + badge | `48 pt` + `16 pt` | Dialog hero icon | `Shut Down` confirmation modal dialog |
| `computer-fail` + `process-stop` | Full-color + badge | `48 pt` + `16 pt` | Dialog hero icon | `End Process` (Force Quit) confirmation modal dialog |

---

## 8. Keyboard Navigation, Direct Manipulation & Accessibility

| Shortcut / Input | Scope | Behavior |
| :--- | :--- | :--- |
| `Ctrl+1` / `Ctrl+2` | Global window | Switch directly between **`Processes`** and **`System`** views. |
| `Ctrl+F` | Global window | Switch to **`Processes`** (if needed), clear query, and focus `<search-field>`. |
| Any printable key | `Processes` view (table focused) | Captures keystroke into `<search-field>` for instant type-to-filter. |
| `Escape` | Search focused / Inspector open | First clears & blurs active search query; if search is empty and Inspector is open, collapses Inspector drawer. |
| `Up` / `Down` / `Home` / `End` | Process Table | Moves selection smoothly with keyboard focus ring; Inspector updates live on selection change. |
| `Ctrl+I` | `Processes` view | Toggles Process Inspector Drawer visibility. |
| `Ctrl+E` | `Processes` view | Opens **`Shut Down…`** confirmation dialog for selected non-protected process. |
| `Ctrl+K` | `Processes` view | Opens **`End Process…`** confirmation dialog for selected non-protected process. |
| `F10` | Global window | Opens or dismisses the Settings popover. |
| `Ctrl+Q` | Global window | Closes Monitor cleanly (persisting window size, split position, active tab, and refresh interval). |

**Reduced Motion & High Contrast:**
- When `reduce_motion = true` in `/settings/desktop.toml`, view slide transitions, inspector reveal, and meter fill interpolations snap instantaneously (`0 ms`).
- Every color-coded status (CPU load thresholds, security badges, Write vs. Read I/O) pairs color with explicit text, icon shape, or numeric readout—never relying on hue alone.

---

## 9. Milotic Implementation Alignment & Capability Footprint

- **UIML Compliance (`docs/spec/15-milotic-uiml-and-css.md`):** Monitor composes strictly from the 24 finite UIML tags (`<window>`, `<header-bar>`, `<mode-buttons>`, `<search-field>`, `<stack>`, `<split-pane>`, `<scroll-view>`, `<list-box>`, `<grid>`, `<box>`, `<overlay>`, `<button>`, `<switch>`, `<check-box>`, `<slider>`, `<label>`, `<progress-bar>`, `<icon>`, `<canvas>`) and the 26 allowed scoped CSS properties (`box-sizing: border-box`, zero descendant selectors, zero `:nth-child()`—alternating rows assign an explicit `.row-odd` class in controller binding).
- **Bundle & Least-Privilege Grants (`/apps/Monitor.app/app.toml`):**
  - Default slots: `H_APP_WINDOW`, `H_APP_FONTS` (RO), `H_APP_ICONS` (RO), `H_APP_BUNDLE` (RO).
  - Declared extra capabilities: `system_telemetry` (read-only kernel/job snapshot query) and `job_control` (scoped graceful-close / terminate requests limited to user-session child `Job`s—never ambient root).
- **Damage-Only Repaint Budget:** On each timer tick (`1–5 s`), Monitor updates only changed text cells, progress fractions, and rolling `<canvas>` sparkline strips, submitting minimal dirty rectangles over `IO_OP_PRESENT` with zero per-tick heap allocations.
