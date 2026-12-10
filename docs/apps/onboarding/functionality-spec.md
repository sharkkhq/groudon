# Onboarding ("Welcome") — Clean-Room Functionality Specification

**Target Ecosystem:** Ruby OS / Emerald Desktop (Milotic + Kahlua)  
**Reference Baseline:** elementary OS 8 Onboarding (`v8.1.0`)  
**Status:** Authoritative Functional Specification

---

## 1. Overview & Architectural Identity

Onboarding (user-facing name: **Welcome**) is the first-run and post-upgrade guided setup assistant for the desktop session. Its purpose is to introduce the operating system, expose high-impact personal preferences with **immediate live preview**, surface important session notices (such as pre-release or ephemeral sessions), and orient the user toward System Settings and installed applications—without acting as an OS installer, user-account creator, or heavy tutorial.

### 1.1 Upstream vs. Ruby / Emerald Component Mapping

| Concern | Upstream elementary OS 8 (`v8.1.0`) | Ruby / Emerald Architecture |
| :--- | :--- | :--- |
| **Bundle / Artifact** | `/usr/bin/io.elementary.onboarding` + `.desktop` (`NoDisplay=true`) | `/apps/Welcome.app` (`app.toml` with `hidden = true`, `icon.vex`, `view.uiml`, `style.css`, `main.lua`) hosted on shared `milotic.exe` |
| **Auto-Launch Trigger** | `/etc/xdg/autostart/io.elementary.onboarding.desktop` (`OnlyShowIn=Pantheon`) | **Emerald** (`emerald.exe`) session startup sequence checks `/settings/desktop.toml` or spawns `/apps/Welcome.app` once per session |
| **Completion State** | GSettings `io.elementary.onboarding` key `viewed` (`string[]`) | `/settings/desktop.toml` `[onboarding]` table (`viewed = [...]`) parsed/written via `std/toml.asm` |
| **Live Settings Backend** | GSettings + `elementary-settings-daemon` + `gnome-settings-daemon` | Emerald settings service persisting `/settings/desktop.toml` and broadcasting live updates to **Porygon**, **Wingull**, **Pelipper**, and active **Milotic** clients |
| **Settings App Deep-Links** | `settings://display/night-light`, `settings://accounts/online` | Scoped launch of **Klink** (`/apps/Settings.app`) with target pane argument (e.g., `displays/night-light`) |
| **Apps Discovery** | AppCenter (`io.elementary.appcenter`) + Flathub sideloading | `/apps/*.app` drag-and-drop bundle workflow + **Showcase** (`/apps/Showcase.app`) / **Files** (`/apps/Files.app` at `/apps/`) |
| **Vector Assets** | SVG overlays (`appearance-*.svg`, symbolic icons) | **VEX v1** (`.vex`) thumbnails and icons from shared `icons.vpk` |
| **Window Placement** | Pantheon Wayland extended behavior (`make_centered()`) | **Porygon** compositor centered dialog placement on the active output |
| **Capabilities** | Ambient user session + D-Bus | Least-privilege Slots 3–6 (`H_APP_WINDOW`, `H_APP_FONTS` RO, `H_APP_ICONS` RO, `H_APP_BUNDLE` RO) + explicit `system_settings` and scoped `shell_control` grants in `app.toml` |

### 1.2 Window Geometry, Chrome & Single-Instance Semantics

- **Single-Instance Application:** Launching Onboarding while an instance is already running activates and focuses the existing window rather than spawning a second wizard window.
- **Window Dimensions:**
  - Default window width: `470 pt` (scaled via Q16.16 Retina factor in Porygon).
  - Height: adapts naturally to the tallest active step without vertical scrolling; minimum display length recommendation `>= 491 pt`.
  - Inner content column is horizontally clamped to `275 pt` maximum width, centered inside the window with generous breathing room (`16 pt` side/bottom padding, `32 pt` top padding).
- **Window Chrome & Framing:**
  - Dialog-style presentation centered on the primary display upon realization.
  - Accessible window title: `"Set up <OS Name>"` (sourced from OS metadata, e.g., `"Set up Ruby"`).
  - Upstream elementary OS 8 hides the titlebar completely and sets `deletable = false` (no close `×` button in the chrome) to prevent accidental dismissal before choosing `Skip All` or completing the wizard.
  - Ruby/Emerald adopts the same uncluttered frameless dialog surface (`HeaderBar` chrome hidden or borderless drag surface with optional CSD close `×` governed by Section 2.5). Users may drag the window by empty header background space.

---

## 2. First-Run Trigger, Re-Launch Lifecycle & Completion Persistence

### 2.1 Core Persistence Model: Per-Screen `viewed` Ledger

Onboarding does **not** track completion with a single boolean (`completed = true`). Instead, it persists an ordered set of **viewed screen identifiers** (`viewed: string[]`, default empty `[]`).

```toml
# /settings/desktop.toml
[onboarding]
viewed = ["welcome", "style", "night-light", "display-dock", "apps", "finish"]
```

**Why per-screen tracking matters:**
1. **Incremental Upgrade Discovery ("What's New" Mode):** When a future OS update introduces a new Onboarding step (e.g., a newly implemented feature screen `"housekeeping"` or `"updates"`), existing users already have `"finish"` and earlier step IDs in `viewed`, but lack the new step ID. On their next login, Onboarding automatically launches showing **only** the Welcome screen in **"What's New"** mode, the new step(s), and the Finish screen.
2. **Crash / Interruption Resilience:** Because each screen records its own identifier only when actually displayed (`shown`), an interrupted session cleanly resumes from the unviewed screens on the next login rather than repeating already-configured screens or silently losing unvisited ones.

### 2.2 Startup Eligibility & Auto-Launch Decision Flow

On every graphical session login, Emerald invokes `/apps/Welcome.app` in **standard (non-interactive) mode**. Onboarding executes the following deterministic eligibility pipeline before presenting any window:

```
Session Login / Launch
  │
  ├─► [1] Account / Service-User Guard
  │       Is this a non-interactive system/service UID (upstream: uid < MIN_UID
  │       and not a "guest-*" session)?
  │       └─ YES ──► Exit silently (status 0, no window).
  │
  ├─► [2] Launch Mode Detection
  │       Is this a manual / diagnostic preview launch (upstream: stdin is a TTY;
  │       Ruby: `--preview` / `--reset-view` flag or interactive Terminal launch)?
  │       ├─ YES ──► Preview Mode:
  │       │            • Ignore persisted `viewed` list (treat as `[]`).
  │       │            • Include conditional session preview views (e.g., Guest).
  │       │            • Disable persistence writes (`mark_viewed` is a no-op).
  │       └─ NO  ──► Normal Session Mode:
  │                    • Load `viewed` list from `/settings/desktop.toml`.
  │                    • Persistence writes enabled.
  │
  ├─► [3] Build Ordered Page List (`pages`)
  │       1. Append `Welcome` (in "What's New" mode iff `"finish"` ∈ `viewed`).
  │       2. Conditionally append each eligible feature/notice step (see Section 3.1).
  │
  ├─► [4] Zero-Feature-Pages Bailout
  │       Is `pages.length == 1` (i.e., ONLY `Welcome` is present, zero feature views)?
  │       └─ YES ──► Exit silently (status 0, no window shown).
  │
  ├─► [5] Pre-Release "What's New" Suppression
  │       If `early_access == true` AND `"welcome"` ∈ `viewed` AND `pages.length == 2`
  │       (meaning the ONLY screen besides `Welcome` is the recurring pre-release warning):
  │       └─ YES ──► Remove `Welcome` from the active stack so the user sees only
  │                  `Early Access` -> `Finish` without a misleading "What's New" page.
  │
  ├─► [6] Append `Finish` ("Ready to Go")
  │       Append `Finish` as the final step in `pages`.
  │
  └─► [7] Present Window
          Center window on active display, focus initial primary button, emit `shown`
          for the initial page (recording its ID in `viewed`).
```

### 2.3 Re-Launch Behavior

| Launch Scenario | Observed Behavior | Persistence Effect |
| :--- | :--- | :--- |
| **First-ever login** (`viewed = []`) | Auto-launches with `"Welcome!"` title, all applicable feature steps, and `"Ready to Go"`. | Records each page ID as the user visits it (or all IDs on `Skip All`). |
| **Subsequent normal login** (all applicable steps + `"finish"` in `viewed`) | `pages.length == 1` before appending Finish → **quits immediately** with zero visible window or flicker. | No writes. |
| **Post-OS-upgrade login** (new step ID introduced; `"finish"` already in `viewed`) | Auto-launches with `"What’s New"` title + update badge, ONLY the newly introduced step(s), and `"Ready to Go"`. | Appends the new step ID(s) to `viewed` as visited. |
| **Pre-release / nightly build login** (after prior completion) | Always displays `Early Access` notice + `Finish` (suppressing `Welcome` / `"What's New"` when no other new pages exist). | `early-access` is never suppressed by `viewed`. |
| **Ephemeral / Guest session login** | Starts with empty session state, shows `Guest Session` notice and skips persistent-storage-only steps (Housekeeping, Online Accounts, Updates). Replaces any separate legacy guest-warning dialog. | Session state is discarded on logout. |
| **Manual re-launch from Terminal / Diagnostic Preview** (`--preview` or TTY stdin) | Ignores `viewed`, displays full set of eligible pages (including conditional preview pages) for QA/testing. | Read-only for `viewed` (live system setting toggles still apply immediately unless `--dry-run` is explicitly added). |
| **Explicit "Run Welcome Again" action** (e.g., invoked with `--relaunch` from Klink or Applications) | Clears or ignores `viewed` and runs the wizard for the user to re-tune preferences. | Updates `viewed` upon completion so it does not auto-launch again on the next login. |

### 2.4 When `mark_viewed` Executes

- Every page calls `mark_viewed(page.id)` on its **`shown`** lifecycle event—that is, **after** the page transition completes and the page is visible to the user (not merely when constructed).
- `mark_viewed(id)` performs an idempotent append:
  1. If running in Preview Mode (TTY / `--preview`), return immediately without writing.
  2. Read current `viewed` list.
  3. If `id` is not already in `viewed`, append `id` and atomically flush `/settings/desktop.toml`.

### 2.5 Exit, Skip & Dismissal Outcomes Matrix

| Trigger | Where Available | Immediate Navigation Effect | Persistence (`viewed`) Effect | Next Login Behavior |
| :--- | :--- | :--- | :--- | :--- |
| **`Skip All`** button | `Welcome` page (left button) | Marks **every** page in the current `pages` list as viewed, then immediately jumps (pushes) directly to `Finish` ("Ready to Go"). | **All** active page IDs (including skipped intermediate pages and `"finish"`) are persisted to `viewed`. | Will **not** auto-launch again unless a future OS update adds a brand-new step ID. |
| **`Get Started`** button | `Finish` page (right primary button) | Calls `next`; since no next page exists, cleanly closes the window and exits the process. | Every visited page (including `"finish"`, recorded on `shown`) is already persisted. | Will **not** auto-launch again (assuming all steps were visited or skipped via `Skip All`). |
| **Window Close (`×` / `Alt+F4` / compositor close)** | Upstream: `×` button hidden (`deletable = false`); `Alt+F4` or external close closes window. Ruby: optional CSD `×` or `Alt+F4`. | Closes the window and exits cleanly without altering any already-applied live settings. | **Only** pages that already reached `shown` are persisted; unvisited pages remain **absent** from `viewed`. | **Resumes** on next login, presenting `Welcome` + remaining unviewed step(s) + `Finish`. |
| **`Esc` key** | Any page (Ruby keyboard enhancement; see Section 3.5) | On `Finish`: equivalent to `Get Started` (closes cleanly). On earlier pages: defers/closes cleanly (same as Window Close) so accidental `Esc` never silently loses unconfigured steps. | Preserves only pages already `shown`; does **not** mark unvisited pages as viewed. | On `Finish`: complete (no re-launch). On earlier pages: resumes remaining unviewed steps on next login. |
| **Process crash / power loss** | Any time | Session continues normally; Onboarding is an isolated process (`Proc`/`VmSpace`). | Atomic TOML writes ensure already-viewed pages and any toggled live settings are preserved without corruption. | Resumes unviewed steps on next login. |

> **Design Rationale on `Skip All` → `Finish`:** Clicking `Skip All` intentionally transitions to `Finish` rather than abruptly vanishing. This fulfills two HIG goals: (1) the user still sees where to find System Settings later, and (2) the user has a forgiving one-click undo (`Back` returns to `Welcome` before closing, although in upstream `mark_viewed()` already ran—in Ruby, if the user clicks `Back` from `Finish` after `Skip All` and steps forward through pages, all controls still work normally).

---

## 3. Wizard Page Flow & Navigation State Machine

### 3.1 Complete Upstream elementary OS 8 Step Catalog & Ruby Mapping

Pages are assembled in the **exact order** below. Each step has a stable machine identifier (`view_name`), an inclusion predicate, and a Ruby/Emerald disposition.

| # | Upstream View (`view_name`) | Upstream Inclusion Predicate | Purpose in elementary OS 8 | Ruby / Emerald Disposition |
| :-: | :--- | :--- | :--- | :--- |
| 1 | **Welcome / What's New** (`welcome`) | Always added first (suppressed only if `early_access && "welcome" ∈ viewed && pages_before_finish == 2`) | Brand greeting or upgrade notice + 4 documentation/community link rows | **Adopt** (adapted links to Ruby docs/help or local Getting Started guide) |
| 2 | **Guest Session** (`guest`) | `username.starts_with("guest-")` OR TTY preview | Warns that temporary session files & settings reset on logout | **Adapt (Conditional)** — show only in live/ephemeral boot mode or `--preview` |
| 3 | **Early Access Build** (`early-access`) | Pre-release repo detected (`daily` in APT sources); **never** suppressed by `viewed` | Warns pre-release users about missing features, non-upgradability, and Feedback app | **Adapt (Conditional)** — driven by OS build channel (`dev` / `nightly` in boot/OS metadata); omitted on stable builds |
| 4 | **Choose Your Look** (`style`) | `"style" ∉ viewed` AND system uses elementary stylesheet | Live Light / Dark / Sunset-to-Sunrise cards (with live wallpaper) + Accent color swatch row | **Adopt (Core)** — Light / Dark / Sunset-to-Sunrise + 8 canonical **Aqua** accents (`Blue`, `Purple`, `Pink`, `Red`, `Orange`, `Yellow`, `Green`, `Graphite`, optional `Automatic`) |
| 5 | **Night Light** (`night-light`) | `"night-light" ∉ viewed` | Live Night Light toggle + deep-link to Displays → Night Light settings | **Adopt (Core)** — live Porygon display color-temperature toggle + deep-link to Klink Displays pane |
| — | **Display & Dock** (`display-dock`) | *(Ruby / Emerald addition)* `"display-dock" ∉ viewed` | *(Not a separate step in upstream OS 8)* | **Extend (Core)** — live Retina **Display Scale** selector (`100%` / `125%` / `150%` / `200%` Q16.16) + **Pelipper Dock** visibility mode (`Always Visible` / `Intellihide` / `Auto-hide`) |
| 6 | **Housekeeping** (`housekeeping`) | `"housekeeping" ∉ viewed` AND NOT `guest_session` | 4 checkboxes for auto-deleting old Downloads, Temp, Screenshots, Trash after `N` days | **Defer / Conditional** — include once Emerald housekeeping policy is active; omit until then (automatically surfaces via "What's New" once added) |
| 7 | **Online Accounts** (`onlineaccounts`) | `"onlineaccounts" ∉ viewed` AND NOT `guest_session` | Deep-link to `settings://accounts/online` for Mail/Calendar/Tasks sync | **Defer / Omit** — no GNOME Online Accounts daemon in bare-metal Ruby |
| 8 | **Get Some Apps** (`appcenter`) | `io.elementary.appcenter` in `PATH` AND `"appcenter" ∉ viewed` | Launch AppCenter or open Flathub for Flatpak sideloading | **Adapt (`apps`)** — explain drag-and-drop `/apps/*.app` bundles; quick-launch **Showcase** (`/apps/Showcase.app`) or **Files** (`/apps/`) |
| 9 | **Automatic Updates** (`updates`) | `"updates" ∉ viewed` AND NOT `guest_session` | 2 checkboxes: automatic updates for AppCenter apps & Operating System | **Defer / Conditional** — gate on presence of a Ruby OTA update service |
| 10 | **Ready to Go** (`finish`) | Always appended last (if wizard did not bail out at 0 feature views) | Completion message + 3 System Settings discovery tips + `Get Started` button | **Adopt + Enhance** — keep 3 Settings discovery tips + add direct quick actions (Open **Settings**, Open **Showcase**, or **`Get Started`** straight to desktop) |

### 3.2 Canonical Ruby / Emerald First-Run Sequence (Default Stable Boot)

On a fresh stable Ruby desktop boot, the active wizard sequence is a crisp, zero-bloat **6-step flow**:

1. **`welcome`** — Welcome! (Overview & Getting Started links)
2. **`style`** — Choose Your Look (Light / Dark / Sunset to Sunrise + Aqua Accent Color)
3. **`night-light`** — Night Light (Warm evening display tint + Klink Displays link)
4. **`display-dock`** — Display & Dock (Live Retina Display Scale + Pelipper Dock Auto-hide / Intellihide)
5. **`apps`** — Your Apps (Drag-and-drop `/apps/*.app` bundles + launch Showcase / Files)
6. **`finish`** — Ready to Go (Where to find Settings + Quick Actions + `Get Started`)

*(Conditional steps `guest`, `early-access`, `housekeeping`, and `updates` slot cleanly into their canonical relative positions whenever enabled by boot mode or OS capability, without breaking step IDs or `viewed` compatibility.)*

### 3.3 Navigation State Machine

Onboarding models its flow as an ordered page list `P = [p_0, p_1, ..., p_{n-1}]` (where `p_0 = welcome` unless suppressed, and `p_{n-1} = finish`) combined with a **navigation history stack** `S` (initially `[p_0]`):

```
                    ┌─────────────────────────────────────────────────────┐
                    │                  [ Welcome (p_0) ]                  │
                    │  Left: "Skip All"           Right: "Next" (primary) │
                    └───────┬──────────────────────────┬──────────────────┘
                            │                          │
                  Skip All  │                          │ Next / Right / Enter
          (mark all viewed) │                          ▼
                            │           ┌──────────────────────────────┐
                            │           │   Feature Step p_k           │
                            │           │   (1 <= k <= n-2)            │◄──┐
                            │           │ Left: "Back"  Right: "Next"  │   │ Back / Left
                            │           └──────┬───────────────┬───────┘   │ (k > 1)
                            │                  │               │           │
                            │    Back / Left   │               │ Next      │
                            │    (when k == 1) │               │ (k < n-2)─┘
                            │         │        │               │
                            │         ▼        │               │ Next (k == n-2)
                            │   (pop to p_0)   │               │
                            ▼                  │               ▼
                    ┌──────────────────────────┴──────────────────────────┐
                    │                 [ Finish (p_{n-1}) ]                │
                    │  Left: "Back"         Right: "Get Started" (primary)│
                    └───────┬──────────────────────────┬──────────────────┘
                            │                          │
                   Back     │                          │ Get Started / Enter
                 (pop stack)│                          ▼
                            ▼                ┌──────────────────┐
                  Previous stack top         │  Window Closed   │
              (p_{n-2}, or p_0 if via        │  Exit Status 0   │
                 Skip All jump)              └──────────────────┘
```

#### Transition Rules Table

| Current State | Input / Action | Guard | Next State | Side Effects |
| :--- | :--- | :--- | :--- | :--- |
| `p_0` (`Welcome`) | `win.next` (`Next`) | `n > 1` | Push `p_1` (slide left) | Focus `p_1.next_button` on `showing`; `mark_viewed(p_1)` on `shown` |
| `p_0` (`Welcome`) | `win.skip` (`Skip All`) | Always | Push `p_{n-1}` (`Finish`, slide left) | Call `mark_viewed(p_i)` for **all** `0 <= i < n`; focus `Get Started` |
| `p_k` (`1 <= k <= n-2`) | `win.next` (`Next`) | Always | Push `p_{k+1}` (slide left) | Focus `p_{k+1}.next_button` on `showing`; `mark_viewed(p_{k+1})` on `shown` |
| `p_k` (`1 <= k <= n-1`) | `win.back` (`Back`) | `S.length > 1` | Pop top of `S` (slide right to previous top) | Focus restored page's primary action button on `showing` |
| `p_{n-1}` (`Finish`) | `win.next` (`Get Started`) | `next_page == null` | **Terminal (Close)** | Close window cleanly; process exits with code `0` |
| Any `p_k` | Direct Step-Dot Click (`target = j`) | `j != k` (Ruby interactive dots; see §3.4) | Jump to `p_j` (slide left if `j > k`, slide right if `j < k`) | Synchronize stack `S` to `[p_0, ..., p_j]`; call `mark_viewed(p_j)` on `shown` (intermediate skipped pages `k < i < j` are **not** marked viewed unless visited or `Skip All` was pressed) |
| Any `p_k` | Trackpad / Touch Horizontal Swipe | Back swipe (`S.length > 1`) or Forward swipe (`k < n-1`) | Pop `S` (back) or Push `p_{k+1}` (forward) | Matches `win.back` / `win.next` |
| Any `p_k` | Window Close / `Esc` | `k == n-1` vs `k < n-1` | **Terminal (Close)** | Keep only already-`shown` pages in `viewed`; exit code `0` |

### 3.4 Shared Page Layout Anatomy & Progress Indicator

Every page inherits one uniform layout structure so the window never jumps or shifts controls horizontally during transitions:

```
┌───────────────────────────────────────────────┐
│                 [64×64 Icon]                  │  ← Header Area
│                    (32×32 optional badge)     │    (overlay at bottom-right)
│                                               │
│                  Page Title                   │  ← H1, centered, bold
│         Centered explanatory subtitle         │  ← Secondary text, wrapped
│                                               │
│  ┌─────────────────────────────────────────┐  │
│  │                                         │  │  ← Content Area (`custom_bin`)
│  │        Step-specific interactive        │  │    Centered inside 275pt clamp
│  │        cards, toggles, or links         │  │    (expands vertically)
│  │                                         │  │
│  └─────────────────────────────────────────┘  │
│                                               │
│ ┌──────────┐   ●  ●  ○  ○  ○  ○   ┌─────────┐ │  ← Action Bar (pinned bottom)
│ │   Back   │   (or LevelBar)      │  Next   │ │    Start & End buttons share
│ └──────────┘                      └─────────┘ │    a SizeGroup (identical W×H)
└───────────────────────────────────────────────┘
```

#### Action Bar Rules
- **Symmetric Sizing:** Start button (`Skip All` / `Back`) and End button (`Next` / `Get Started`) share a unified width+height size group so the center progress indicator remains dead-center regardless of button label length or translation.
- **Primary Emphasis:** The End button (`Next` / `Get Started`) always carries the **suggested-action** (Aqua accent) visual style and is the default focus target when a page enters (`showing`).
- **Start Button Labeling:**
  - `Welcome` page (`p_0`): `"Skip All"` → `win.skip`.
  - All other pages (`p_1..p_{n-1}`): `"Back"` → `win.back`.
  - If `Welcome` was suppressed (the pre-release-only edge case where `Early Access` is `p_0`), the first page has no prior page to pop to, so `Back` is hidden or disabled on that first page.

#### Progress Indicator & Pagination Dot Clicking
- **Upstream elementary OS 8 Behavior:** Uses a **non-interactive continuous progress bar** (`Gtk.LevelBar`) centered between the Back and Next buttons:
  - Range: `0` to `N` (where `N = pages.length`).
  - Current value: `pos + 1` (1-based index of the current page, so `Welcome` fills `1/N` and `Finish` fills `N/N`).
  - Styling offsets: `HIGH` at `N - 1`, `FULL` at `N` (allows final-step accent/completion tint).
  - Clicking the bar does nothing in upstream 8.1.0.
- **Ruby / Emerald Specification (Interactive Pagination Dots / Segmented Stepper):**
  - Ruby may render either upstream's clean continuous progress bar OR a row of **clickable pagination dots** (one dot per page `0..N-1`, active dot rendered as a wider Aqua-accented pill or filled circle, visited dots subtly tinted, unvisited dots muted neutral, hover ring on pointer focus).
  - **When clickable pagination dots are enabled, clicking dot `j` MUST obey these exact semantics:**
    1. **No-op on current step:** Clicking `j == current_index` does nothing.
    2. **Directional animation:** If `j > current_index`, slide forward (right-to-left); if `j < current_index`, slide backward (left-to-right).
    3. **Deterministic Back-stack reconstruction:** Rebuild navigation stack `S = [p_0, p_1, ..., p_j]` so clicking `Back` afterward always steps cleanly to `p_{j-1}` (no confusing jumps or circular loops).
    4. **Accurate `viewed` tracking:** Only `p_j` (upon `shown`) is recorded in `viewed`. Any intermediate pages between `current_index` and `j` that were jumped over are **not** silently marked viewed—preserving the guarantee that `Skip All` is the only action that marks unvisited screens as viewed.
    5. **Accessibility:** Each dot exposes role `TAB` or `BUTTON` with accessible label `"Step <j+1> of <N>: <Page Title>"` and `aria-current="step"` / `SELECTED` state on the active dot, plus tooltip showing `<Page Title>`.

### 3.5 Keyboard Navigation & Focus Arbitration

Upstream elementary OS 8 relies on GTK4/Adwaita defaults (`Tab` focus chain, `Enter`/`Space` activating focused `Next`, `Alt+Left` back navigation, and radio-group arrow keys) without custom top-level `Left`/`Right`/`Esc` bindings. Ruby/Emerald defines a complete, conflict-free keyboard contract:

| Key / Chord | Focus Context | Required Behavior |
| :--- | :--- | :--- |
| **`Enter`** | Focus on `Next` / `Get Started` / any button / link row | Activates the focused button or link row. |
| **`Enter`** | Focus on a non-activating preference control (radio card, accent swatch, switch, checkbox) or page background | Advances wizard (`win.next` → next step, or closes on `Finish`). |
| **`Space`** | Focus on checkbox, toggle switch, radio card, accent swatch, button, or pagination dot | Toggles or activates the focused control (never advances the wizard unless focus is on `Next`/`Get Started`). |
| **`Right`** | Focus inside a horizontal radio group (Style cards, Accent swatches, Display Scale segmented control) or pagination dots | Moves selection/focus to the **next item within the group** (wrapping or clamping per standard HIG). Does **not** switch wizard pages. |
| **`Right`** | Focus elsewhere (page background, vertical list, buttons) | Advances to the next wizard step (`win.next`), except on `Finish` where it is a no-op (prevents accidental exit on repeated Right-arrow presses). |
| **`Left`** | Focus inside a horizontal radio group or pagination dots | Moves selection/focus to the **previous item within the group**. Does **not** switch wizard pages. |
| **`Left`** | Focus elsewhere | Navigates to the previous wizard step (`win.back`), no-op on `p_0` (`Welcome`). |
| **`Alt+Right`** | Any focus context | Always advances to next step (`win.next`, no-op on `Finish`). |
| **`Alt+Left`** / **`Backspace`** (when not in text input) | Any focus context | Always navigates to previous step (`win.back`, no-op on `p_0`). |
| **`Esc`** | On `Finish` page | Closes Onboarding cleanly (equivalent to `Get Started`). |
| **`Esc`** | On any earlier page (`p_0..p_{n-2}`) | Defers & closes Onboarding cleanly (preserving only already-`shown` pages in `viewed`; unvisited pages will resume on next login). |
| **`Tab` / `Shift+Tab`** | Any page | Cycles focus strictly through visible controls on the active page in visual order: Content controls → Start button (`Skip All` / `Back`) → Pagination dots (if interactive) → End button (`Next` / `Get Started`). Off-screen pages in the navigation stack MUST be excluded from tab focus (`can_focus = false` while hidden). |

#### Focus & Screen-Reader Invariants
- **Initial Focus on Page Enter:** Immediately when a page begins entering (`showing`), programmatically move keyboard focus to the primary End button (`Next` or `Get Started`). This allows rapid keyboard-only walkthrough via `Enter` and prevents screen readers from interrupting the page title/description announcement.
- **Accessible Labels:** Every page publishes `accessible-label = title` and `accessible-description = description`. Every icon-only control (style cards, accent swatches, housekeeping checkboxes, pagination dots) carries an explicit human-readable accessible label and role (`RADIO`, `CHECKBOX`, `SWITCH`, `LINK`, or `BUTTON`).

---

## 4. Step-by-Step Functional Specification

### 4.1 Step 1 — Welcome / What's New (`welcome`)

- **Modes:**
  - **First-Run Mode** (`"finish" ∉ viewed`):
    - Title: `"Welcome!"`
    - Badge: None.
  - **What's New Mode** (`"finish" ∈ viewed`):
    - Title: `"What’s New"`
    - Badge: `"system-software-update"` (`32×32` overlay at bottom-right of hero icon).
- **Description:** `"Continue to set up some useful features. Visit the links below for more help with getting started."`
- **Dynamic Brand Hero Icon:**
  - Base icon: OS logo (`distributor-logo` / Ruby emblem).
  - When a monochrome symbolic OS logo (`<logo>-symbolic`) and the default desktop wallpaper exist, Onboarding composites a `56×56 pt` rounded-square app-icon badge (`12 pt` / `0.75rem` radius, crisp `1 px` chromatic border, subtle elevation shadow + inner highlight) layering: (1) the default wallpaper, (2) a vertical Aqua-accent tint gradient, and (3) the centered `48×48 pt` white symbolic OS logo. The border tint adapts automatically between Light and Dark styles.
- **Content Area:** A rounded card list (`show_separators = true`, non-selectable rows) of 4 external/help link rows. Each row has a `16×16` color-accented icon on the left, a left-aligned label, and a trailing external-link indicator (`external-link-symbolic`), with accessible role `LINK`.
  1. **Basics Guide** (`Green` icon `text-x-generic-symbolic`) → OS documentation URL (or local Ruby Basics guide).
  2. **Get Help** (`Blue` icon `help-contents-symbolic`) → OS support URL / help hub.
  3. **Our Website** (`Graphite` icon `view-reader-symbolic`) → OS homepage URL.
  4. **Get Involved** (`Pink` icon `face-heart-symbolic`) → Community / contribution URL.
  - Activating a row opens the target URI in the default handler without closing Onboarding.
- **Action Bar:** Left = `"Skip All"` (`win.skip`), Right = `"Next"` (`win.next`).

### 4.2 Step 2 — Guest / Ephemeral Session (`guest`, Conditional)

- **Inclusion:** Only in ephemeral/guest sessions or diagnostic preview mode.
- **Icon:** `avatar-default`.
- **Title:** `"Guest Session"` (or `"Temporary Session"` on live media).
- **Description:** `"This temporary session will be reset when you log out."`
- **Content Area:** Three icon-prefixed informational rows (non-interactive):
  1. `user-trash-symbolic` (`Orange`): `"All data created during this session will be deleted"`
  2. `preferences-system-symbolic` (`Yellow`): `"Settings will be reset to defaults"`
  3. `drive-removable-media-symbolic` (`Green`): `"Save files on an external device to access them later"`
- **System Integration:** Supersedes any standalone guest-warning popup dialog at login.

### 4.3 Step 3 — Early Access / Development Build (`early-access`, Conditional)

- **Inclusion:** Only on pre-release / nightly / development builds. **Always shown on every login** of such builds (bypasses `viewed` filtering).
- **Icon:** `applications-development`.
- **Title:** `"Early Access Build"`.
- **Description:** `"Only use this pre-release version of <OS Name> on devices dedicated for development."`
- **Content Area:** Three icon-prefixed informational rows:
  1. `software-update-available-symbolic` (`Orange`): `"You will not be able to upgrade to a stable release"`
  2. `dialog-warning-symbolic` (`Yellow`): `"Some features may be missing or incomplete"`
  3. `bug-symbolic` (`Green`): `"Report issues using the Feedback app"` (or Ruby issue tracker notice).

### 4.4 Step 4 — Choose Your Look (`style`)

- **Inclusion:** `"style" ∉ viewed` (and system uses the native Pantheon/Milotic theme).
- **Icon:** `preferences-desktop-theme`.
- **Title:** `"Choose Your Look"`.
- **Description:** `"Make it your own by choosing a visual style and accent color. Apps may override these with their own look."`
- **Content Area (two vertically spaced control groups):**
  1. **Visual Style Radio Cards** (3 side-by-side selectable cards, accessible role `RADIO`, accessible label `"Style"` + option name):
     - Each card displays a `92×64 pt` miniature desktop preview (`card` surface with `86×64 pt` vector window chrome overlay) above a centered label:
       - **Default (Light):** Miniature light desktop windows over the user's **current live desktop wallpaper** (fallback: white surface with subtle 10% Aqua-accent gradient).
       - **Dark:** Miniature dark desktop windows over the current live wallpaper darkened with a 45% black scrim (fallback: `BLACK-400` with 10% Aqua-accent gradient).
       - **Sunset to Sunrise:** Miniature diagonally split (120° light upper-left / dark lower-right) desktop preview over the current wallpaper with a 120° half-darkened scrim (fallback: 120° white/dark split with accent tint).
     - Selecting any card **immediately** updates the live desktop color scheme and Onboarding's own theme (see Section 5.2).
  2. **Accent Color Swatch Row** (horizontal centered row of circular radio buttons, accessible role `RADIO`, tooltip = color name):
     - **Upstream OS 8 palette (12 swatches):** Blue, Mint (`teal`), Green, Yellow, Orange, Red, Pink, Purple, Brown, Gray, Latte, plus Automatic (`"Automatic based on wallpaper"`).
     - **Ruby / Emerald canonical palette (8 Aqua accents + optional Automatic):**
       `Blue`, `Purple`, `Pink`, `Red`, `Orange`, `Yellow`, `Green`, `Graphite` (and optionally `Automatic` when wallpaper color extraction is active).
     - Clicking any swatch **immediately** updates the system accent color across Onboarding's own `Next` button, active progress indicator, hero logo tint, Porygon focus accents, Wingull, Pelipper, and all running Milotic apps.

### 4.5 Step 5 — Night Light (`night-light`)

- **Inclusion:** `"night-light" ∉ viewed`.
- **Icon:** `night-light`.
- **Title:** `"Night Light"`.
- **Description:** `"Make the colors of your display warmer at night to help prevent eye strain and sleeplessness."`
- **Content Area:**
  - Centered horizontal toggle row: right-aligned label `"Night Light:"` (mnemonic-linked to the switch) + left-aligned live toggle switch.
  - Centered deep-link button below: `"Adjust schedule and temperature…"` → launches **Klink** (`/apps/Settings.app`) directly to the **Displays → Night Light** pane (upstream: `settings://display/night-light`). Onboarding remains open in the background so the user can return and finish.
- **Live Binding:** Bidirectional sync with `night_light_enabled`. Toggling immediately enables/disables the warm display color-temperature pipeline in Porygon.

### 4.6 Step 6 — Display & Dock (`display-dock`, Ruby / Emerald Live Ergonomics Step)

- **Inclusion:** `"display-dock" ∉ viewed`.
- **Icon:** `preferences-desktop-display` (or `preferences-desktop-workspace`).
- **Title:** `"Display & Dock"`.
- **Description:** `"Adjust screen scaling for comfortable reading and choose how the dock behaves while you work."`
- **Content Area (two concise live-bound controls):**
  1. **Display Scale Selector:**
     - Segmented radio control (or labeled scale chips) offering safe Q16.16 scale factors supported by the active display resolution (e.g., `100%`, `125%`, `150%`, `200%`; factors that would shrink logical desktop below minimum usable dimensions `800×600` are disabled/omitted).
     - Selecting a scale factor **immediately** applies live Retina Q16.16 scaling via Porygon and re-centers Onboarding on the active output.
  2. **Dock Behavior Selector (Pelipper):**
     - Segmented radio or switch control for Pelipper dock visibility:
       - **Always Visible** (`mode = "always"`)
       - **Smart Hide (Intellihide)** (`mode = "intellihide"` — hides only when a window overlaps the dock)
       - **Auto-hide** (`mode = "autohide"` — hides until pointer approaches screen edge)
     - Optional simplified toggle if only binary auto-hide is exposed: `"Automatically hide the dock"` (`intellihide` vs. `always`).
     - Selecting a mode **immediately** notifies Pelipper so the user sees the dock animate live behind/below the wizard.
  - Deep-link below: `"More display and desktop settings…"` → launches **Klink** (`/apps/Settings.app`) to the **Displays** or **Desktop** pane.

### 4.7 Step 7 — Housekeeping (`housekeeping`, Upstream / Conditional in Ruby)

- **Inclusion:** `"housekeeping" ∉ viewed` AND NOT `guest_session` (in Ruby: also gated on housekeeping service availability).
- **Icon:** `preferences-system-privacy-housekeeping`.
- **Title:** `"Housekeeping"`.
- **Dynamic Description:** Bound live (read-only) to `old_files_age` (days), pluralized properly:
  - `1`: `"Old files can be automatically deleted after 1 day to save space and help protect your privacy."`
  - `N`: `"Old files can be automatically deleted after <N> days to save space and help protect your privacy."`
- **Content Area:** Section heading `"Automatically Delete"` followed by 4 icon-prefixed checkboxes (each `24×24` icon + label, bidirectionally bound):
  1. `folder-download` — `"Downloaded files"` ↔ `cleanup_downloads_folder`
  2. `folder` — `"Old temporary files"` ↔ `cleanup_temp_folder`
  3. `folder-screenshots-icon` — `"Screenshot files"` ↔ `cleanup_screenshots_folder`
  4. `user-trash-full` — `"Trashed files"` ↔ `cleanup_trash_folder`

### 4.8 Step 8 — Online Accounts (`onlineaccounts`, Upstream / Deferred in Ruby)

- **Inclusion (Upstream):** `"onlineaccounts" ∉ viewed` AND NOT `guest_session`.
- **Icon:** `io.elementary.settings.onlineaccounts`.
- **Title:** `"Online Accounts"`.
- **Description:** `"Use Mail, Calendar, and Tasks with an existing online account to sync emails, events, and tasks with this device."`
- **Content Area:** Single deep-link button `"Connect Online Accounts…"` → `settings://accounts/online`.
- **Ruby Status:** Omitted until an online-account sync service exists.

### 4.9 Step 9 — Get Some Apps (`apps` / Upstream `appcenter`)

- **Inclusion:**
  - Upstream: `io.elementary.appcenter` executable present in `PATH` AND `"appcenter" ∉ viewed`.
  - Ruby: `"apps" ∉ viewed`.
- **Icon:** `system-software-install` (or `/apps/` bundle icon).
- **Title:** `"Get Some Apps"` (Ruby: `"Apps & Bundles"` or `"Explore Apps"`).
- **Upstream Content Area:** Two large horizontal icon+text launch buttons:
  1. AppCenter icon + `"Get apps made for elementary OS and reviewed by elementary on AppCenter"` → launches AppCenter.
  2. Sideload icon + `"Sideload apps from alternative app stores like Flathub"` → opens `https://flathub.org`.
- **Ruby / Emerald Adapted Content Area:**
  - Description: `"Apps are self-contained .app bundles. Drop any .app into your Apps folder to install it, or drag it onto the dock to pin it."`
  - Two large horizontal icon+text action buttons:
    1. **Showcase** (`/apps/Showcase.app` icon) + `"Explore built-in apps and UI components in Showcase"` → launches `/apps/Showcase.app`.
    2. **Apps Folder** (`system-file-manager` icon) + `"Browse installed .app bundles in Files"` → launches `/apps/Files.app` opened at `/apps/`.
  - Clicking either action launches the target app in its own isolated `Proc` without prematurely closing Onboarding.

### 4.10 Step 10 — Automatic Updates (`updates`, Upstream / Deferred in Ruby)

- **Inclusion (Upstream):** `"updates" ∉ viewed` AND NOT `guest_session`.
- **Icon:** `system-software-update`.
- **Title:** `"Automatic Updates"`.
- **Description:** `"Updates can be automatically installed when your device is connected to the Internet."`
- **Content Area:** Two rich checkboxes (large icon + bold title + muted secondary description, bidirectionally bound):
  1. AppCenter icon — `"Free & Purchased Apps"` / `"Apps being tried for free will not update automatically"` ↔ `appcenter.automatic_updates`.
  2. Settings icon — `"Operating System"` / `"Will be installed when you choose to restart this device"` ↔ `system_update.automatic_updates`.
- **Ruby Status:** Conditionally gated on the presence of an OTA update service; omitted until implemented.

### 4.11 Step 11 — Ready to Go (`finish`)

- **Inclusion:** Always appended as the final step whenever Onboarding presents a window.
- **Icon:** `process-completed`.
- **Title:** `"Ready to Go"`.
- **Description:** `"Enjoy using <OS Name>! You can always visit System Settings to set up hardware or change your preferences."`
- **Content Area:** See Section 6 (combines upstream's 3 Settings-discovery tips with Ruby's interactive quick actions).
- **Action Bar:** Left = `"Back"` (`win.back`), Right = `"Get Started"` (`win.next`, primary accent button).

---

## 5. Real-Time System Integration & Live Preview Specification

A defining principle of elementary OS Onboarding—carried directly into Ruby/Emerald—is **instantaneous direct manipulation**: there is **no "Apply" or "Save" button**. Every setting control reflects the live system state on open and persists/applies changes immediately on user interaction.

### 5.1 Read-On-Open Hydration & Bidirectional Sync

1. **Initial Hydration:** When each view initializes (before first paint), it queries the current live values from `/settings/desktop.toml` (via Emerald's settings interface) and initializes every radio card, accent swatch, switch, scale chip, and checkbox to match reality.
   - Example: If the user previously enabled Dark style or Night Light via Wingull Quick Settings before launching Onboarding, `StyleView` opens with `"Dark"` selected and `NightLightView` opens with the switch ON.
2. **External Change Reflection:** While Onboarding is open, if the user toggles Dark mode, Night Light, or Dock Auto-hide externally (e.g., via Wingull Quick Settings or Klink), Onboarding subscribes to Emerald's settings-change notifications and updates its own controls in real time without triggering a write loop.
3. **Radio-Group Write Guard (Bug Prevention):** When switching between mutually exclusive radio buttons (Style cards, Accent swatches, Display Scale, Dock mode), handlers MUST fire writes **only** when `button.active == true` (and when the new value differs from the current persisted value). This prevents double-writes during deselection of the previously active radio button.

### 5.2 Live Settings Binding Contract

| Control | Canonical `/settings/desktop.toml` Key(s) | Allowed Values | Immediate Live Effect |
| :--- | :--- | :--- | :--- |
| **Visual Style — Default (Light)** | `[appearance]` `color_scheme`, `dark_schedule` | `color_scheme = "light"`, `dark_schedule = "disabled"` | Emerald broadcasts theme change; Porygon, Wingull, Pelipper, and Onboarding switch immediately to Light palette. |
| **Visual Style — Dark** | `[appearance]` `color_scheme`, `dark_schedule` | `color_scheme = "dark"`, `dark_schedule = "disabled"` | Immediate switch to Dark palette across entire desktop and Onboarding itself. |
| **Visual Style — Sunset to Sunrise** | `[appearance]` `color_scheme`, `dark_schedule` | `color_scheme = "auto"`, `dark_schedule = "sunset-to-sunrise"` | Emerald evaluates local solar schedule immediately and applies Light or Dark accordingly; schedules next transition. |
| **Aqua Accent Color** | `[appearance]` `accent_color` | `"blue"`, `"purple"`, `"pink"`, `"red"`, `"orange"`, `"yellow"`, `"green"`, `"graphite"` (optional `"automatic"`) | Immediate broadcast of calibrated `100/300/500/700/900` Light/Dark ramp; Onboarding's `Next` button, active progress pill/bar, focus rings, and hero logo gradient re-tint live. |
| **Desktop Preview Wallpaper** | `[appearance]` `wallpaper` (read-only in Onboarding) | File path to active wallpaper | `StyleView` cards composite the active wallpaper dynamically behind the Light, Dark (45% black scrim), and Scheduled (120° split scrim) miniature desktop overlays. Falls back cleanly to accent-tinted solid surfaces if no wallpaper file exists. |
| **Night Light Toggle** | `[display]` `night_light_enabled` | `true` / `false` | Porygon immediately applies or smoothly crossfades the warm color-temperature LUT/matrix on active outputs. |
| **Display Scale** | `[display]` `scale_q16` (or `scale_percent`) | Q16.16 fixed-point factor (`1.0`, `1.25`, `1.5`, `2.0` within display bounds) | Porygon updates output scale immediately; Milotic re-rasterizes vector/text buffers sharply at the new DPI; Onboarding stays centered and legible. |
| **Dock Auto-Hide / Intellihide** | `[dock]` `hide_mode` | `"always"`, `"intellihide"`, `"autohide"` | Pelipper immediately updates its hide policy and plays its slide animation if triggered. |
| **Housekeeping Toggles** *(conditional)* | `[housekeeping]` `cleanup_downloads`, `cleanup_temp`, `cleanup_screenshots`, `cleanup_trash`, `old_files_age_days` | Booleans + positive integer days | Immediately persisted for Emerald housekeeping schedule; `old_files_age_days` dynamically updates the step's subtitle. |

### 5.3 Persistence Atomicity & Performance Budgets

- Every setting mutation writes to a temporary file and atomically renames over `/settings/desktop.toml` (via Emerald's settings service so concurrent writers never corrupt TOML).
- Onboarding runs an event-driven `Port`-blocked loop consuming **0% idle CPU**, using damage-only redraws during page slide transitions and live theme switches.

---

## 6. Final "Ready to Go" Quick Actions & Post-Wizard Handoff

### 6.1 Upstream elementary OS 8.1.0 FinishView Behavior

In upstream `v8.1.0`, `FinishView` ("Ready to Go") renders a rounded card list with 3 non-interactive informational rows teaching the user how to reach System Settings after Onboarding closes:
1. **`start-here-symbolic`:** `"From the Applications menu or by searching for specific settings"`
2. **`quick-settings-symbolic`:** `"From the Quick Settings menu or by middle-clicking toggle buttons"`
3. **`clicking-symbolic`:** `"By secondary-clicking on the wallpaper"`

Its action bar provides `Back` on the left and `Get Started` (primary accent) on the right, which closes Onboarding straight to the desktop.

### 6.2 Ruby / Emerald Quick Actions & Discovery Card

Ruby retains the clear desktop-orientation tips (mapped cleanly to **Wingull** Applications menu/search, **Wingull** Quick Settings, and wallpaper secondary-click) **and** makes the Finish screen immediately actionable with optional quick-launch handoff actions:

1. **System Settings Discovery Tips Card** (concise 3-row reference card):
   - Wingull Applications menu & search (`start-here-symbolic`)
   - Wingull Quick Settings menu (`quick-settings-symbolic`)
   - Secondary-clicking on the desktop wallpaper (`clicking-symbolic`)
2. **Optional Quick-Action Row / Buttons** (secondary buttons above the bottom action bar, or clickable action rows):
   - **Open System Settings** (`preferences-system-symbolic`) → Launches **Klink** (`/apps/Settings.app`) and closes Onboarding cleanly (handoff to Settings).
   - **Explore Apps / Showcase** (`system-software-install` / `Showcase.app` icon) → Launches **Showcase** (`/apps/Showcase.app`, or AppCenter if installed) and closes Onboarding cleanly (handoff to App Discovery).
3. **Primary Completion Button — `Get Started`** (bottom-right suggested button):
   - Dismisses Onboarding cleanly and returns focus directly to the **Emerald** desktop (wallpaper, **Wingull** top bar, and **Pelipper** dock).

### 6.3 Launch-Handoff Window Rules (Intermediate vs. Final Step)

| Action Location | Example Action | Does Onboarding Close Automatically? | Rationale |
| :--- | :--- | :--- | :--- |
| **Intermediate Steps** (`Welcome`, `Night Light`, `Display & Dock`, `Apps`) | Opening a documentation URL, clicking `"Adjust schedule and temperature…"`, launching `Showcase.app` from `Apps` | **No** — Onboarding stays open (yields focus to launched app). | The user is mid-wizard and still has remaining setup steps to complete or skip. |
| **Final Step** (`Finish`) — Quick Actions | Clicking `"Open System Settings"` or `"Explore Showcase"` on `Ready to Go` | **Yes** — launches target app via Emerald, then cleanly closes Onboarding (`finish` is already marked viewed on `shown`). | The user has finished the wizard and explicitly chosen their next destination. |
| **Final Step** (`Finish`) — `Get Started` | Clicking `"Get Started"` or pressing `Enter` / `Esc` | **Yes** — closes Onboarding cleanly, leaving the user on the desktop. | Standard completion exit. |

---

## 7. Verification & Acceptance Criteria

An implementation of Onboarding for Ruby/Emerald satisfies this specification when all of the following behaviors are verified:

1. **First-Run Auto-Launch & Silent Re-Login Skip:**
   - With `viewed = []`, session startup centers and presents Onboarding starting at `"Welcome!"`.
   - After completing via `Get Started`, a subsequent session login exits silently with zero visible window or frame flash.
2. **Incremental "What's New" Upgrade Trigger:**
   - When `viewed` contains `"finish"` and prior page IDs, introducing one new step ID causes Onboarding to auto-launch titled `"What’s New"` (with update badge), display **only** the new step(s) plus `Ready to Go`, and never re-show previously viewed steps.
3. **`Skip All` Semantics:**
   - Activating `Skip All` on `Welcome` marks every active step (including `"finish"`) in `viewed` and jumps directly to `Ready to Go`.
   - Clicking `Back` from `Ready to Go` returns cleanly to `Welcome`.
   - Next session login does not auto-launch Onboarding.
4. **Partial Close / Defer & Resume:**
   - Closing Onboarding on Step 2 (via `Esc`, `Alt+F4`, or CSD `×`) persists only Steps 1–2 in `viewed` and leaves Steps 3..N unviewed.
   - Next session login resumes cleanly with `Welcome` + Steps 3..N + `Ready to Go`.
5. **Preview / Diagnostic Mode Isolation:**
   - Launching with `--preview` (or from an interactive TTY) shows all views regardless of `viewed` and performs zero mutations to `[onboarding].viewed`.
6. **Live System Integration & Hydration:**
   - Changing Light / Dark / Sunset-to-Sunrise, any Aqua accent color, Night Light, Display Scale, or Dock Auto-hide updates the live desktop AND Onboarding's own UI immediately without clicking an "Apply" button.
   - Closing and re-opening Onboarding (e.g., via `--preview`) displays every control pre-set to the current live system values.
   - Radio-group selection emits exactly one settings write (no deselection clobber).
7. **Navigation, Pagination Dots & Keyboard Arbitration:**
   - `Next`, `Back`, `Skip All`, `Get Started`, and interactive pagination dot clicks maintain a consistent back stack and accurate per-page `viewed` persistence.
   - `Left`/`Right` inside horizontal radio groups change the radio selection without accidentally flipping wizard pages; `Left`/`Right` outside radio groups (and `Alt+Left`/`Alt+Right` everywhere) step backward/forward.
   - `Enter` advances from the auto-focused primary button; `Tab` never leaks focus to off-screen pages; every interactive widget has an accessible role and label.
8. **Final Handoff:**
   - Clicking `Open System Settings` or `Explore Showcase` on `Ready to Go` spawns the respective `.app` in its own isolated process and closes Onboarding cleanly; clicking `Get Started` closes straight to the desktop.
