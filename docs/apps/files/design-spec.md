# Files — Visual & UX Design Specification

**Document Type:** Clean-Room Visual & Interaction Design Specification  
**Target Application:** `/apps/Files.app` (Emerald Desktop / Milotic UI Framework)  
**Visual Benchmark:** elementary OS 8 (Pantheon) Files — 1:1 visual craft, proportions, typography, and direct-manipulation ergonomics  
**Status:** Authoritative Design Reference

---

## 1. Window Architecture & Layout Proportions

Files uses a single-window, split-pane spatial layout anchored by a unified Client-Side Decorated (CSD) HeaderBar, a cool-grey navigation Sidebar on the leading edge, and a high-contrast content well on the trailing edge housing a Dynamic TabBar and the active directory view.

### 1.1 Window Dimensions & Chrome Constraints

| Property | Value | Notes |
| :--- | :--- | :--- |
| **Default window size** | `1000 × 680 pt` | Persisted on clean exit (non-maximized, non-tiled) |
| **Minimum window size** | `500 × 300 pt` | Hard floor; prevents HeaderBar and split-pane collapse |
| **Window corner radius** | `6 pt` (outer) | Standard Porygon CSD window mask (`0 pt` when maximized/tiled) |
| **App icon** | `system-file-manager` | Used in dock, window switcher, and launcher |
| **HeaderBar title text** | Hidden (empty title) | Window accessible title tracks active tab name (with `(as Administrator)` suffix if elevated) |
| **CSD HeaderBar height** | `46 pt` | Single unified top bar spanning full window width |
| **HeaderBar bottom border** | `1 px` solid hairline | Separates chrome from both Sidebar and TabBar below |

### 1.2 Split-Pane Geometry

Below the unified HeaderBar, the window splits horizontally into two panes separated by a crisp `1 px` vertical hairline divider (with a `6 pt` invisible drag hit slop centered on the seam):

| Pane | Default Width | Min Width | Max Width | Resize Behavior |
| :--- | :--- | :--- | :--- | :--- |
| **Left Pane — Sidebar** | `191 pt` | `96 pt` | `320 pt` (or 40% of window width) | Fixed width during window resize (`resize = false, shrink = false`); width persisted across sessions |
| **Right Pane — Tab & View Stack** | `808 pt` (remainder) | `300 pt` | Flexible | Absorbs all window resize delta (`resize = true, shrink = true`) |

```
┌──────────────────────────────────────────────────────────────────────────────┐
│ [×]  [←] [→]  [⊞|≡|◫]     [ ⌂ › demo                             ↻ ]  [⚙] [⤢] │  46 pt Unified HeaderBar
├────────────────┬─────────────────────────────────────────────────────────────┤  1 px hairline
│ Bookmarks      │ [+] [×  demo          ]                                 [↺] │  32 pt TabBar (right pane only)
│  ⌂ Home        ├─────────────────────────────────────────────────────────────┤  1 px hairline
│  ◷ Recent      │                                                             │
│  ▤ Documents   │                                                             │
│  ♪ Music       │                   Active Directory View                     │
│  ▣ Pictures    │            (Icon Grid / List / Miller Columns)              │
│  ▤ Videos      │                                                             │
│  ↓ Downloads   │                                                             │
│  🗑 Trash       │                                                             │
│                │                                                             │
│ Storage        │                                                             │
│  ⌸ File System │                                                             │
│    ▬▬▬▬▬▬▬     │                                                             │
│  ⌸ 125 GB …  ⏏ │                                                             │
│                │                                                             │
│ Network        │                                                             │
│  🌐 Entire Net │                                                             │
├────────────────┤                                                             │
│ 🖥 Connect…    │                                  [ Floating Status Pill ]   │
└────────────────┴─────────────────────────────────────────────────────────────┘
      191 pt                                remainder
  (min 96 pt)                            (min 300 pt)
```

### 1.3 Unified HeaderBar Control Ordering

All HeaderBar controls are vertically centered (`valign: center`) within the `46 pt` bar with `6 pt` horizontal padding at window edges and `6 pt` standard inter-control spacing unless explicitly noted.

| Region | Order | Control | Icon / Content | Size | Spacing / Notes |
| :--- | :---: | :--- | :--- | :--- | :--- |
| **Start** | 1 | Window Close | `window-close-symbolic` | `16 pt` glyph (`28×28 pt` target) | Left-aligned Pantheon CSD convention |
| **Start** | 2 | Navigate Back | `go-previous-symbolic` | `24 pt` toolbar icon | Flat style; long-press (`300 ms`) or right-click opens history menu |
| **Start** | 3 | Navigate Forward | `go-next-symbolic` | `24 pt` toolbar icon | Flat style; paired adjacent to Back |
| **Start** | 4 | View Mode Switcher | Linked 3-button segmented control (`view-grid-symbolic`, `view-list-symbolic`, `view-column-symbolic`) | `16 pt` icons in `28 pt` height buttons | `margin-end: 20 pt` separating view controls from LocationBar |
| **Center (Expanding)** | 5 | LocationBar | Recessed breadcrumb / path / search entry | `min-width: 100 pt`, `height: 30 pt`, fills remaining width | `margin-start: 3 pt`; expands horizontally (`hexpand: true`) |
| **Center (Conditional)** | 6 | Admin Warning Badge | `dialog-warning` | `24 pt` color icon | Hidden by default; slides right into view when URI scheme is `admin:/` |
| **End** | 7 | Application Menu | `open-menu` (gear icon) | `24 pt` toolbar icon | Opens `AppMenu` popover anchored below |
| **End** | 8 | Window Maximize / Restore | `window-maximize-symbolic` / `window-restore-symbolic` | `16 pt` glyph (`28×28 pt` target) | Far-right Pantheon CSD convention |

**RTL Mirroring:** In right-to-left locales, the entire HeaderBar mirrors horizontally; Back/Forward swap `<Alt>Right` and `<Alt>Left` accelerators and glyph direction; sidebar docks on the right edge.

---

## 2. HeaderBar & LocationBar Visual Anatomy

### 2.1 History Navigation Buttons (Back / Forward)

- **Visual style:** Borderless flat icon buttons (`flat`) at rest, displaying `24 pt` (`LARGE_TOOLBAR`) symbolic arrows (`go-previous-symbolic`, `go-next-symbolic`).
- **States:**
  - *Default (enabled):* Icon at primary chrome foreground (`@fg_chrome`).
  - *Hover:* Subtle translucent rounded fill (`border-radius: 4 pt`, 6% neutral tint).
  - *Active / History Menu Open:* Depressed toggle state with recessed darker tint and hairline inner border; remains visually active until the attached history popup menu closes.
  - *Disabled (empty history stack):* Icon opacity reduced to `0.35`, non-interactive.
- **Interaction:** Short primary click navigates 1 step back/forward. Secondary click (right-click) or `300 ms` long press opens a dropdown menu listing visited paths (sanitized human-readable paths) to jump `N` steps in one click. Tooltips include keyboard shortcuts (`Previous` + `Alt+Left`, `Next` + `Alt+Right`).

### 2.2 View Mode Switcher (`ModeButtons`)

- **Container:** Three horizontally linked toggle buttons (`linked` group) forming a single segmented capsule:
  - Outer corners: `border-radius: 4 pt` on leading edge of first button and trailing edge of third button; `0 pt` on interior edges.
  - Shared `1 px` vertical inner dividers (no double borders).
  - Height: `28–30 pt`; each segment `30–32 pt` wide.
- **Exact Symbolic Icons & Accelerators:**
  1. **Grid View:** `view-grid-symbolic` (`16 pt`), tooltip `"View as Grid"` (`Ctrl+1`).
  2. **List View:** `view-list-symbolic` (`16 pt`), tooltip `"View as List"` (`Ctrl+2`).
  3. **Miller Columns:** `view-column-symbolic` (`16 pt`), tooltip `"View in Columns"` (`Ctrl+3`).
- **States:**
  - *Inactive segment:* Subtle light raised gradient surface (Light) / elevated slate (Dark) with `1 px` border and muted-to-primary icon.
  - *Active segment:* Recessed/depressed neutral fill (slightly darker than inactive segment, subtle top inner shadow) with crisp full-contrast icon.
  - *Disabled:* Entire switcher becomes insensitive when viewing non-folder error states (e.g., Directory Not Found).

### 2.3 Recessed LocationBar

The LocationBar is a unified, dual-purpose recessed entry well (`height: 30 pt`, `border-radius: 4 pt`, `1 px` crisp border with subtle `1 px` top inset shadow) that seamlessly transitions between **Breadcrumb Mode**, **Path-Edit Mode**, and **Search Mode**.

#### A. Breadcrumb Mode (Default Unfocused State)

- **Geometry & Layout:**
  - Breadcrumbs flow from the leading edge inside the entry frame, reserving at least `16 pt` of empty clickable text-input tail plus a `32 pt` secondary icon zone on the trailing edge.
  - Each breadcrumb segment contains an optional `16 pt` symbolic icon (`3 pt` horizontal margin on each side) + single-line label (`13 pt` Regular, middle-ellipsized `…` when constrained) + inner horizontal padding (`6 pt`).
  - **Chevron Separators:** Adjacent segments are separated by a full-height, thin `1 px` diagonal chevron (`>` in LTR, `<` in RTL) whose horizontal span equals `height / 2` (`~15 pt`), rendered as a 45°-rotated hairline frame clipped cleanly within the entry height.
  - **Home Directory Presentation:** When viewing the user's Home directory and unfocused, the bar either hides breadcrumbs to display the subtle `"Search or Type Path"` placeholder (strict upstream behavior) or displays a single compact `go-home-symbolic` + username/Home pill before the editable tail. Navigating into any subfolder reveals the full breadcrumb chain.
- **Root, Protocol & Special Folder Symbolic Icons (`16 pt`):**
  - Home: `go-home-symbolic`
  - Root / `/media`: `drive-harddisk-symbolic`
  - Documents: `folder-documents-symbolic`
  - Downloads: `folder-download-symbolic`
  - Music: `folder-music-symbolic`
  - Pictures: `folder-pictures-symbolic`
  - Videos: `folder-videos-symbolic`
  - Templates: `folder-templates-symbolic`
  - Public: `folder-publicshare-symbolic`
  - Trash: `user-trash-symbolic`
  - Recent: `document-open-recent-symbolic`
  - Network: `network-workgroup-symbolic`
  - SMB share: `network-server-symbolic`
  - Remote (`sftp`, `ftp`, `dav`, `davs`, `afp`): `folder-remote-symbolic`
  - Removable media / MTP: `media-removable-symbolic`
  - Camera (`gphoto2`): `camera-photo-symbolic`
  - Phone (`afc`): `phone-symbolic`
- **Adaptive Width & Shrink Policy:**
  - First segment (root/protocol/special anchor) never truncates.
  - When total natural width exceeds available bar width, intermediate ancestor segments shrink proportionally down to a minimum of `12 pt` each (showing icon or clipped start + middle ellipsis).
  - Only after all intermediate segments reach `12 pt` does the final (current directory) segment shrink, down to a minimum of `48 pt` (`4 × 12 pt`).
- **Animations & States:**
  - *Path depth change:* Newly appended or removed breadcrumb segments slide smoothly horizontally over `200 ms` with a cubic ease-out curve (`1 + (t - 1)^3`), clipped cleanly along the preceding chevron diagonal.
  - *Hover over segment:* Pointer cursor stays default arrow; tooltip reads `"Go to <folder>"`. Hovering empty trailing area switches cursor to I-beam (`text`) with tooltip `"Search or Type Path"`.
  - *Pressed / Drag-over segment:* Segment polygon (clipped between its leading and trailing chevrons) fills with an active depressed highlight, enabling drag-and-drop of files directly onto any ancestor folder in the breadcrumb trail.
  - *Window backdrop (unfocused window):* Breadcrumb icons fade to `50%` opacity and border contrast softens.
  - *Trailing Action Icon:* Displays `view-refresh-symbolic` (`16 pt`), clickable to reload the current directory (`F5` / `Ctrl+R`, tooltip `"Reload this folder"`).

#### B. Path-Edit / Navigate Mode (`Ctrl+L` or Click Trailing Area)

- Breadcrumbs vanish; the full current path is populated as editable text with caret at end.
- **Focus Ring:** Border transitions to `@accent_500` with a soft `2 px` outer focus glow (`alpha(@accent_500, 0.25)`).
- **Inline Autocomplete:** Typing a directory prefix renders the best matching completion suffix inline immediately after the caret in muted `@text_placeholder` color; pressing `Tab` accepts the completion.
- **Trailing Action Icon:** Switches to `go-jump-symbolic` (`16 pt`, tooltip `"Navigate to <path>"`). Pressing `Enter` navigates; `Escape` cancels and restores breadcrumbs.

#### C. Search Mode (`Ctrl+F`, Direct Typing in View, or Typing Non-Path Text)

- Entering any printable non-space character while the file view is focused (or typing text without `/` or `:` in the LocationBar) automatically activates Search Mode.
- **Leading Primary Icon:** `edit-find-symbolic` (`16 pt`) appears at the leading edge inside the entry (`5–6 pt` gap before text).
- **Empty Placeholder:** `"Search or Type Path"` in `@text_placeholder`.
- **Trailing Secondary Icon:**
  - While search query is executing: animated spinning `process-working-symbolic` (`16 pt`, tooltip `"Searching…"`).
  - When query is non-empty and idle: `edit-clear-symbolic` (`16 pt`) clear button to reset the query (or `Escape` to cancel search and return focus to the directory view).
- **Search Results Popover (`completion-popup`):**
  - Anchored directly below the LocationBar, matching its width (min `320 pt`), vertically scrollable with no horizontal scrollbar.
  - Results grouped under non-selectable bold muted section headers (`12 pt` Bold, `@text_placeholder`):
    1. **In This Folder** (direct children; first match auto-focuses in view)
    2. **Below This Folder** (recursive up to depth 5)
    3. **Bookmarks**
    4. **Recent** (if history enabled)
  - Within each group: prefix matches precede substring matches, capped at `10` items followed by a bold `"More Results …"` row if truncated.
  - Result rows: `12 pt` left indentation, `16 pt` item icon, middle-ellipsized filename (`hexpand: true`), and trailing muted relative path (`6 pt` horizontal padding, middle-ellipsized). `Up`/`Down` highlights results and focuses matching files in the view after a `300 ms` debounce; `Enter` opens/navigates; `Escape` closes.

### 2.4 Application Menu Popover (`AppMenu`)

Anchored beneath the `open-menu` gear button (`min-width: 250 pt`, `border-radius: 6 pt`, elevated popover shadow, `margin-bottom: 6 pt`):

| Section | Visual Anatomy & Geometry | Controls / Labels |
| :--- | :--- | :--- |
| **1. Zoom Controls** | Linked homogeneous 3-button row (`margin: 12 12 6 12 pt`) | `[zoom-out-symbolic]` (`Ctrl+-`) \| `"100%"` dynamic ratio (`Ctrl+0`) \| `[zoom-in-symbolic]` (`Ctrl++`). Out/In disable at view min/max limits. |
| **2. Undo / Redo** | Linked homogeneous 2-button row (`margin: 0 12 12 12 pt`) | `[edit-undo-symbolic]` (`Ctrl+Z`) \| `[edit-redo-symbolic]` (`Ctrl+Shift+Z`). Tooltips dynamically describe next undo/redo operation or `"No operation to undo"`. |
| *Separator* | `1 px` hairline (`margin-bottom: 3 pt`) | — |
| **3. Behavior Switches** | 3 full-width `SwitchModelButton` rows (label left, pill toggle switch right; `padding: 6 12 pt`) | 1. **Double-click to Navigate** *(muted subtitle: "Double-click on a folder opens it, single-click selects it")*<br>2. **Sort Folders before Files**<br>3. **Restore Tabs from Last Time** |
| *Separator* | `1 px` hairline (`margin: 3 0 pt`) | — |
| **4. Show in View** | `H4` bold section label (`"Show in View"`) + 4 checkbox menu rows (`14×14 pt` check box left, label right) | 1. `☐` **Hidden Files** + right-aligned keycap badges `Ctrl` `H`<br>2. `☑` **Local Thumbnails**<br>3. `☑` **Remote Thumbnails**<br>4. `☑` **File Preview (Column View)** |
| *Separator* | `1 px` hairline (`margin: 3 0 pt`) | — |
| **5. Date & Time Format** | `H4` bold section label (`"Date & Time Format"`) + 4 radio menu rows (`14×14 pt` radio circle left, label right) | `○` **ISO** · `○` **Locale** · `◉` **Informal** *(default)* · `○` **Compact** |

---

## 3. Dynamic TabBar Visual Design

The TabBar sits directly below the HeaderBar and spans **only the right content pane** (aligned flush to the right of the sidebar vertical divider), preserving clear visual hierarchy between persistent sidebar navigation and per-tab folder views.

### 3.1 Geometry & Bar Anatomy

| Property | Specification |
| :--- | :--- |
| **Bar height** | `32 pt` |
| **Bar background (track)** | Recessed cool chrome (`@tabbar_bg`) darker than the content well, with a `1 px` bottom hairline (`@border_subtle`) |
| **Leading action button** | `+` New Tab (`list-add-symbolic`, `16 pt`, `30×32 pt` flat hit target, tooltip `"New Tab"` + `Ctrl+T`) |
| **Trailing action button** | Closed Tabs history menu (`document-open-recent-symbolic`, `16 pt`, `30×32 pt` flat hit target, tooltip `"Closed Tabs"`; lists sanitized recently closed paths to reopen) |
| **Tab sizing** | Non-expanding (`expand_tabs = false`): `min-width: 120 pt`, `preferred-width: 180 pt`, `max-width: 220 pt`; horizontally scrollable if tabs overflow |
| **Tab attachment (`inverted`)** | Active tab attaches seamlessly downward into the content well (no bottom border beneath the active tab, matching content well background `@surface_content`) |

### 3.2 Active vs. Inactive Tab Contrast & States

| Element | Active Tab | Inactive Tab | Inactive Hover |
| :--- | :--- | :--- | :--- |
| **Surface fill** | `@surface_content` (pure white in Light; dark content slate in Dark), `1 px` top/side border, continuous into view below | Transparent over `@tabbar_bg` (or subtle recessed tint), `1 px` trailing vertical separator | Subtle lift (`rgba(0,0,0,0.04)` Light / `rgba(255,255,255,0.05)` Dark) |
| **Label typography** | `12.5–13 pt` Medium, centered, `@text_primary`, end-ellipsized | `12.5–13 pt` Regular, centered, `@text_secondary` | `@text_primary` |
| **Close button (`×`)** | `window-close-symbolic` (`12 pt` glyph in `18×18 pt` circular hover plate) on leading (left) edge, `margin-start: 6 pt` | Visible on hover (or subtle `0.45` opacity at rest on touch/desktop), full contrast on hover | Circular `rgba(0,0,0,0.08)` Light / `rgba(255,255,255,0.10)` Dark hover halo |
| **Loading state** | Leading `14 pt` spinner replaces/precedes title while directory enumerates | Same | Same |

- **Title Disambiguation:** Tabs display the folder basename (e.g., `src`). When two or more open tabs share the same basename from different paths, both tabs automatically expand to the shortest disambiguating path suffix (e.g., `app-a/src` and `app-b/src`).
- **Tab Context Menu:** Right-clicking any tab opens:
  - `Open in New Window` (`Ctrl+Alt+N`)
  - `Duplicate Tab` (`Ctrl+Shift+K`)
  - *(separator)*
  - `Close Tabs to the Right` *(disabled on rightmost tab)*
  - `Close Other Tabs` *(disabled when 1 tab)*
  - `Close Tab` (`Ctrl+W`)
- **Drag & Tear-off:** Tabs support drag-reordering along the strip and dragging out of the bar to tear off into a new Files window.

### 3.3 Single-Tab Visibility Policy

- **Dynamic Mode (Recommended Default for Emerald / Milotic):** When `tab_count == 1`, the TabBar collapses smoothly (`height: 0 pt`, `150 ms` ease-out) so single-folder browsing maximizes vertical content space; pressing `Ctrl+T` or opening a folder in a new tab immediately reveals the `32 pt` TabBar with both tabs, the `+` button, and the Closed Tabs history button.
- **Persistent Bar Option (Upstream Parity):** Upstream elementary OS 8 sets `autohide = false`, keeping the `32 pt` TabBar visible even with 1 tab so `+` and Closed Tabs remain persistently clickable. Implementations may expose this as a preference or follow Dynamic Mode when `tab_count == 1` and no closed-tab history is pending.

---

## 4. Sidebar Visual Design

The Sidebar provides persistent one-click access to personal places, bookmarks, mounted/removable storage volumes, and network locations.

### 4.1 Surface, Hierarchy & Section Headers

- **Background Surface:** Cool-grey secondary surface (`@surface_sidebar`), visually distinct from the pure-white (Light) or deep-charcoal (Dark) content well, bounded on its trailing edge by a `1 px` solid `@border_subtle` vertical hairline.
- **Scroll Behavior:** Vertically scrollable (`hscrollbar: NEVER`, overlay vertical scrollbar only when overflowing).
- **Three Collapsible Sections** (expanded state persisted independently in settings):
  1. **Bookmarks** *(tooltip: "Common places plus saved folders and files")*
  2. **Storage** *(tooltip: "Internal and connected storage devices")* — *also labelled `DEVICES` in uppercase HIG variants; canonical Ruby Files uses `BOOKMARKS` / `DEVICES` / `NETWORK` or elementary `H4` title-case `Bookmarks` / `Storage` / `Network` per Section 4.1.1*
  3. **Network** *(tooltip: "Devices and places available via a network"; hidden when running as Administrator)*

#### 4.1.1 Section Header (`SidebarExpander`) Anatomy

| Property | Specification |
| :--- | :--- |
| **Height & Padding** | `26–28 pt` height; `padding: 0 6 pt` (`0.583rem`); `margin-top: 8 pt` above Storage and Network |
| **Typography** | `11 pt` SemiBold/Bold (`Granite H4`), `@text_secondary` (muted cool grey). Uppercase micro-tracking (`letter-spacing: 0.04em`: `BOOKMARKS`, `DEVICES`, `NETWORK`) is permitted for high-scannability Milotic sidebars, or exact elementary sentence-case bold (`Bookmarks`, `Storage`, `Network`) |
| **Disclosure Chevron** | Right-aligned `pan-end-symbolic` (`12–14 pt`) |
| **Chevron States & Motion** | Rest: `opacity: 0` (clean uncluttered sidebar).<br>Hover: fades to `opacity: 1` over `100 ms`.<br>Expanded (`:checked`): rotates `90°` clockwise over `250 ms cubic-bezier(0.4, 0, 0.2, 1)`; collapses back to `0°` over `200 ms` |

### 4.2 Sidebar Rows & Icons

- **Row Geometry:**
  - Standard place/bookmark/network row height: `28–30 pt`.
  - Mounted storage row height (with usage bar): `34–36 pt`.
  - Inner layout: horizontal grid with `6 pt` column spacing (`column_spacing: 6`), `padding: 4 pt 10 pt` (inside row content grid so drag-and-drop hit regions remain unbroken across edges).
  - Icon cell: `16 × 16 pt` (`IconSize.MENU`), vertically centered across row (spanning 2 rows in storage rows so the icon centers beside label + usage bar).
  - Label: `13 pt` Regular, left-aligned (`xalign: 0`), single line with end ellipsis (`…`).
- **Default Items & Icon Names (`16 pt`):**
  - *Bookmarks (pinned top):* **Home** (`user-home` / `go-home-symbolic`, `Alt+Home`), **Recent** (`document-open-recent` / `document-open-recent-symbolic`, `Alt+R`).
  - *Bookmarks (user-reorderable middle):* **Documents** (`folder-documents` / `folder-documents-symbolic`), **Music** (`folder-music` / `folder-music-symbolic`), **Pictures** (`folder-pictures` / `folder-pictures-symbolic`), **Videos** (`folder-videos` / `folder-videos-symbolic`), **Downloads** (`folder-download` / `folder-download-symbolic`), plus custom pinned folders.
  - *Bookmarks (pinned bottom):* **Trash** (`user-trash` or `user-trash-full` / `user-trash-symbolic`, `Alt+T`; hidden in admin mode).
  - *Storage:* **File System** (`drive-harddisk-system` / `drive-harddisk-symbolic`, `Alt+/`), mounted & unmounted volumes/drives (sorted by mountable type).
  - *Network:* **Entire Network** (`network-workgroup` / `network-workgroup-symbolic`, `Alt+N`), active remote mounts (`smb`, `ftp`, `sftp`, `afp`, `dav`, `davs`).
- **Row Interaction States:**
  - *Hover:* Subtle neutral wash (`rgba(0,0,0,0.04)` Light / `rgba(255,255,255,0.05)` Dark), `border-radius: 5 pt` (inset `4 pt` horizontal margin) or full-bleed subtle highlight.
  - *Selected (active location):* Rounded selection highlight (`border-radius: 5 pt`, `@sidebar_selected_bg`) with medium-weight primary text; remains cleanly legible without overpowering the main view selection.
  - *Drag-and-Drop onto Row:* Dropping files onto a folder/Trash row adds an accent `highlight` ring around the row (`2 px` `@accent_500`). Dragging a bookmark row (50% semi-transparent drag ghost) or dragging a folder between bookmarks reveals a sliding `1 px` accent insertion separator (`margin-top: 12 pt`) below the hovered row.
  - *Context Menu:* `Open`, `Open in New Tab`, `Open in New Window`, plus `Remove` / `Rename` (`F2`, inline `Gtk.Entry` swap) for user bookmarks, `Permanently Delete Trash` for Trash, and `Unmount` / `Eject` / `Properties` for storage devices.

### 4.3 Storage Device Usage Bar & Eject Affordance

Every mounted volume row in **Storage** (including `File System`) renders an inline disk-usage micro-bar tucked directly underneath the volume label:

| Property | Specification |
| :--- | :--- |
| **Placement** | Column 1, Row 1 of `icon_label_grid` (flush with left edge of volume name; icon stays centered across both rows) |
| **Height** | `3 px` (`min-height: 3px`), `border-radius: 1.5 px` pill ends, flat style |
| **Empty Track Fill** | `alpha(@text_primary, 0.20)` |
| **Fill Thresholds (Inverted LevelBar)** | `0% – 90%` (normal): `alpha(@text_primary, 0.60)` (reverts to `0.20` in window backdrop)<br>`90% – 95%` (warning): `@status_warning` (Banana/Orange)<br>`95% – 100%` (critical): `@status_error` (Strawberry Red) |
| **Hover Tooltip** | Line 1: Sanitized mount path (or `"<Name> (Not mounted)"`)<br>Line 2: `"<X> free"`<br>Line 3: `weight: 600`, `size: smaller`, `alpha: 75%` — `"<Y> used of <Z>"` |
| **Eject / Unmount Button** | Trailing `media-eject-symbolic` (`16 pt`, zero padding, `margin-start: 6 pt`), revealed with `SLIDE_LEFT` only when `can_unmount` is true; crossfades to a `16 pt` spinner while mounting/ejecting |

### 4.4 Pinned Sidebar Footer (`Connect Server…`)

- Docked permanently at the bottom of the Sidebar (outside the scroll viewport), separated above by a `1 px` horizontal `@border_subtle` hairline.
- Height: `34–36 pt`; flat `ActionBar` containing one full-width flat button (`hexpand: true`) with `network-server-symbolic` (`16 pt`) + `6 pt` gap + `"Connect Server…"` (`13 pt` Regular, tooltip `Alt+C`). Hidden in admin mode.

---

## 5. Three Views Visual Anatomy

All three views share the crisp `@surface_content` well, kinetic overlay scrolling, unified keyboard/selection semantics, drag-and-drop visual states, and consistent file-state treatments:
- **Cut files (on clipboard):** Icon rendered at `50%` opacity.
- **Hidden files (dotfiles when visible):** Icon rendered at `75%` opacity and subtly darkened.
- **Image thumbnails:** Rendered inside a `card`-elevated container with a `checkerboard` transparency backdrop and crisp `1 px` edge shadow.
- **Selection Helper Badges (`IconRenderer`):** Floating circular selection affordance at the **top-start** corner of the icon (`16 pt` badge for icons `<= 48 pt`; `24 pt` badge for icons `>= 64 pt`, overlapping the icon corner by `max(12, badge_size / 2) pt`):
  - Hover (unselected): `selection-add` (`+` badge)
  - Selected (idle): `selection-checked` (accent blue circle with white checkmark)
  - Selected + Hover: `selection-remove` (`−` badge)

---

### 5.1 Icon Grid View (`ViewMode.ICON`)

#### Geometry & Zoom Scale Table

Icon Grid uses dynamic zoom levels (`NORMAL` through `LARGEST`), where spacing and tile width follow exact proportional scaling formulas:
- `column_spacing = row_spacing = floor(icon_size × (0.40 - zoom_level × 0.03))`
- `item_width = floor(icon_size × (2.50 - zoom_level × 0.20))`
- `label_pad = 5 + floor(icon_size / 40)` (horizontal pill padding on each side)

| Zoom Level | Enum Index | Percentage (vs Default) | Icon Size | Tile Width (`item_width`) | Grid Gap (`col` & `row`) | Selection Badge |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| `NORMAL` *(Min / Compact)* | 3 | `75%` | `48 pt` | `91 pt` | `14 pt` | `16 pt` |
| **`LARGE` *(Default)*** | **4** | **`100%`** | **`64 pt`** | **`108 pt`** | **`17 pt`** | **`24 pt`** |
| `LARGER` | 5 | `150%` | `96 pt` | `144 pt` | `24 pt` | `24 pt` |
| `HUGE` | 6 | `200%` | `128 pt` | `166 pt` | `28 pt` | `24 pt` |
| `HUGER` | 7 | `300%` | `192 pt` | `211 pt` | `36 pt` | `24 pt` |
| `LARGEST` *(Max)* | 8 | `400%` | `256 pt` | `230 pt` | `40 pt` | `24 pt` |

*(Note: For compact high-density desktops where `48 pt` is preferred as `100%`, `NORMAL` (`48 pt` icon, `91–96 pt` tile, `14–16 pt` gap) serves as the compact baseline and `LARGE` (`64 pt`) as the standard elementary default.)*

- **Outer Canvas Margins:** `12 pt` uniform margin around the grid flow area (`columns = -1`, auto-reflows columns to viewport width).

#### Tile Anatomy & Label Wrapping

```
         ┌──────────────────────┐
         │  (✓)                 │  ← 16/24 pt selection badge (top-start)
         │     ┌──────────┐     │
         │     │  64×64   │     │  ← Centered full-color icon / thumbnail
         │     │   Icon   │ [🔒]│  ← 16 pt emblems stacked bottom-end
         │     └──────────┘     │
         │  ┌────────────────┐  │  ← 5 pt gap below icon
         │  │   Document     │  │  ← Centered label (13 pt), word-char wrap
         │  │   Archive.tar… │  │    2-line rhythm (up to 5 lines max), end ellipsis
         │  └────────────────┘  │  ← 5 px rounded selection/color-tag pill
         └──────────────────────┘
                  108 pt
```

- **Label Wrapping:** Centered (`xalign: 0.5`, `Pango.Alignment.CENTER`), `word-char` wrap mode with **auto-hyphenation disabled**, standard 2-line visual rhythm (expanding up to `5` lines maximum before end-ellipsizing `…`), `wrap_width = item_width - 2 × label_pad`.
- **Emblems:** Up to `zoom_level + 1` emblems (`16 pt`, e.g., `emblem-readonly`, `emblem-symbolic-link`, `emblem-unreadable`, git status) stacked vertically upward from the bottom-end corner of the icon.
- **Hover & Selection Plate:**
  - *Hover:* Icon subtly brightens (`lighten`), top-start `selection-add` badge appears. No harsh full-tile rectangle border.
  - *Selected:* Label wraps tightly in a pill (`border-radius: 5 pt`, width = `text_width + 2 × label_pad`, height = `text_height + label_pad`) filled with `@accent_selected_bg` and contrasting text; icon displays `selection-checked` badge.
  - *Color-Tagged:* Label pill renders in the assigned tag swatch color with automatically computed WCAG-contrasting foreground text (dark text on bright swatches, white text on saturated dark swatches).
  - *Drag Target (Folder):* Hovered target folder switches icon to `*-drag-accept` variant with prelit glow.
  - *Marquee Selection:* Dragging on blank canvas or padding draws a translucent `@accent_500` (`15%` fill, `1 px` `70%` border) rubber-band rectangle.

---

### 5.2 List View (`ViewMode.LIST`)

#### Column Header Bar

- **Height:** `28 pt`
- **Surface:** Subtle header tint (`@list_header_bg`), `1 px` bottom hairline (`@border_subtle`), `1 px` vertical column dividers between columns.
- **Typography:** `12 pt` SemiBold (`@text_secondary`), `6–8 pt` horizontal cell padding. Active sort column displays a right-aligned sort direction chevron (`pan-down-symbolic` descending / `pan-up-symbolic` ascending). Clicking toggles sort column & direction.

#### Column Specification & Alignments

| # | Column Title | Alignment | Sizing & Width | Content & Cell Anatomy |
| :---: | :--- | :--- | :--- | :--- |
| **1** | **Filename** | Left (`0.0`) | `expand: true`, `resizable: true`, `min-width: 180 pt` | Disclosure expander triangle (`12 pt`, folders only; click or `→`/`←` expands child rows inline with `16 pt` depth indent; collapsed children unload after `2 s`) + `IconRenderer` (`lpad: 6 pt`) + `TextRenderer` (single line, `yalign: 0.5`, end-ellipsized, `5 px` color-tag pill) + `EmblemRenderer` (`16 pt` symbolic emblems right-aligned inside column with `12 pt` right margin) |
| **2** | **Size** | **Right (`1.0`)** | `expand: false`, `min-width: 24 pt` (auto-fits ~`80–96 pt`) | Tabular numerals (`tnum`); formatted byte size (`220 bytes`, `5.6 kB`, `9.0 MB`) for files; `"Empty"` or `"N item(s)"` for folders |
| **3** | **Type** | Left (`0.0`) | `expand: false`, `min-width: 24 pt` (auto-fits ~`130–160 pt`) | Human-readable MIME description (`Folder`, `Plain text document`, `JPEG image`) |
| **4** | **Modified** | **Right (`1.0`)** | `expand: false`, `min-width: 24 pt` (auto-fits ~`120–150 pt`) | Tabular numerals (`tnum`); formatted per user's `Date & Time Format` setting (default Informal: `"Today at 11:18"`, `"22 Dec 2025"`) |

#### Row Heights & Icon Zoom Scale

| Zoom Level | Icon Size | Row Height | Selection Badge |
| :--- | :---: | :---: | :---: |
| `SMALLEST` *(Min)* | `16 pt` | `28 pt` | `16 pt` |
| `SMALLER` | `24 pt` | `32 pt` | `16 pt` |
| **`SMALL` *(Upstream Default)*** | **`32 pt`** | **`40 pt`** | **`16 pt`** |
| `NORMAL` | `48 pt` | `56 pt` | `16 pt` |
| `LARGE` *(Max)* | `64 pt` | `72 pt` | `24 pt` |

#### Hover, Selection & Hit-Testing Ergonomics

- **Row Styling:** Clean white/dark uniform rows (no heavy zebra stripes; relies on generous vertical rhythm and clear alignment). Subtle hover wash (`@row_hover_bg`) across the full row; selected rows highlight full-width in `@selection_row_bg` (accent blue wash in focused view; neutral cool grey in unfocused/backdrop view) with `selection-checked` badge at top-start of the file icon.
- **Forgiving Click Zones:** Clicking on the icon or actual rendered filename text selects/activates the item; clicking on blank whitespace to the right of a short filename or anywhere in the `Size`, `Type`, or `Modified` columns deselects and initiates rubber-band marquee drag selection.

---

### 5.3 Miller Columns View (`ViewMode.MILLER_COLUMNS`)

Miller Columns arranges nested directory levels side-by-side inside a horizontally scrollable strip (`hscrollbar: AUTOMATIC`, `vscrollbar: NEVER`), with an optional **Preview & Metadata Column** docked to the far right when a single file is selected.

#### Column Geometry & Dividers

| Property | Specification |
| :--- | :--- |
| **Preferred column width** | `180 pt` base + `icon_size` (`32 pt` default) + `64 pt` padding = **`276 pt`** default |
| **Icon zoom range** | `SMALLEST` (`16 pt`), `SMALLER` (`24 pt`), **`SMALL` (`32 pt`, default)**, `NORMAL` (`48 pt`) |
| **Column dividers** | Crisp `1 px` vertical `@border_subtle` hairline between adjacent columns; acts as a draggable `Gtk.Paned` resize handle (`6 pt` hit target) |
| **Trailing end gap** | `120 pt` blank buffer (`END_GAP`) past the rightmost column so users can drag the final column wider |
| **Auto-scroll motion** | When drilling down or switching columns, horizontal scroll smoothly glides (`60 fps` sine ease-out) to keep the active column fully inside the viewport |

#### Column Row Anatomy & States

- **Headerless single-column list** (`headers_visible: false`, `show_expanders: false`):
  - Leading `IconRenderer` (`lpad: 6 pt`, default `32 pt` icon, zoomable `16–48 pt`, with top-start selection helper badge).
  - Middle `TextRenderer` (single line, left-aligned, vertically centered, end-ellipsized `…`).
  - Trailing indicators (`12 pt` right margin):
    - `EmblemRenderer`: `16 pt` symbolic emblems (`emblem-readonly-symbolic`, `emblem-symbolic-link-symbolic`, etc.).
    - **Folder disclosure chevron** *(Ruby/Emerald HIG refinement)*: subtle muted `pan-end-symbolic` (`12 pt`, `@text_tertiary`) at the far right of every folder row, immediately signaling drillable hierarchy without crowding emblems.
- **Active vs. Ancestor Column Selection Contrast:**
  - *Active (focused) column selection:* Vivid accent selection highlight (`@selection_row_bg`, e.g., soft Aqua Blue tint) + `selection-checked` blue badge.
  - *Inactive ancestor column selection (breadcrumb trail):* Muted neutral grey highlight (`@selection_unfocused_bg`) preserving clear visual tracing of the active path without competing against the focused column.
- **Navigation Ergonomics:**
  - Single-clicking a folder opens its contents in a new column to the right (after `300 ms` double-click disambiguation).
  - Double-clicking a folder re-roots the Miller Columns view at that folder.
  - `Right` arrow drills into the selected folder column; `Left` arrow moves focus one column left; `Backspace` truncates the current column (or navigates up from root).

#### Rightmost Preview & Metadata Column (`DetailsColumn`)

Shown automatically (after a `200 ms` selection debounce) when **File Preview (Column View)** is enabled and a single non-folder file is selected. While active, the floating bottom `OverlayBar` is hidden to prevent duplicate metadata.

```
┌─────────────────────────────────────────┐
│             12 pt padding               │
│   ┌─────────────────────────────────┐   │
│   │                                 │   │
│   │     Preview Stage (≤512×512)    │   │  ← card shadow + checkerboard
│   │     (Image / PDF / Text / Icon) │   │    (or 48–64 pt fallback icon)
│   │                                 │   │
│   └─────────────────────────────────┘   │
│                 12 pt                   │
│       Name:  Photo of Valley.jpg        │  ← Key: right-aligned, muted
│       Size:  9.0 MB                     │    Value: left-aligned, selectable
│    Created:  22 Feb 2026                │    (6 pt col gap, 6 pt row gap)
│   Modified:  22 Dec 2025                │
│ Media type:  image/jpeg                 │
│ Resolution:  7952 × 5304 px             │
│                 12 pt                   │
│                       [ Properties… ]   │  ← Right-aligned action button
└─────────────────────────────────────────┘
        preferred width: 560 pt
     (shrinks gracefully when narrow)
```

| Zone | Specification |
| :--- | :--- |
| **Pane container** | Trailing pane separated by a `1 px` vertical hairline; preferred width `560 pt` (`512 pt` preview + `2 × 24 pt` horizontal margin), shrinkable down to `260 pt` in narrow windows; vertically scrollable (`hscrollbar: NEVER`). Inner container: vertical box, `12 pt` spacing, `12 pt` margins on all sides. |
| **Preview stage** | Readable files `<= 2 MiB`:<br>• **Image:** Aspect-preserved preview scaled up to `512 × 512 pt` (clamped to column width), framed with `card` elevation shadow and `checkerboard` transparency grid.<br>• **PDF:** First page rendered on crisp white canvas up to `512 × 512 pt`.<br>• **Plain text:** Read-only scrollable text preview (`12 pt` inner margins, max `512 × 512 pt`).<br>• **Other / Fallback:** Centered `48 pt` (or `64 pt` at 2×) file-type icon. |
| **Metadata table** | 2-column grid (`column_spacing: 6 pt`, `row_spacing: 6 pt`).<br>• **Keys:** Right-aligned (`halign: end`, `margin-start: 12 pt`), `12.5 pt` Regular, `@text_secondary`.<br>• **Values:** Left-aligned (`halign: start`), `12.5 pt` Regular, `@text_primary`, selectable, wraps up to `2` lines with end ellipsis, tabular numerals (`tnum`).<br>• **Rows (in order):** `Name:`, `Size:`, `Created:` *(when available)*, `Modified:`, `Deleted:` *(Trash only)*, `Media type:`, `Resolution:` *(images only, `W × H px`, async `"Loading…"`)*, `Target:` *(symlinks only)*, `Original Location:` *(Trash only, clickable URI)*. |
| **Footer actions** | Right-aligned (`halign: end`) standard push button: `"Properties…"` (opens `PropertiesWindow` for the selected file). |

---

## 6. Empty States, Inline Rename, Contextual Bars & Dialogs

### 6.1 Empty & Error States

#### Inline Canvas Overlays (Pass-Through)

Rendered centered (`halign: center, valign: center`) inside the directory view overlay with pointer pass-through enabled so right-click background actions (e.g., *New Folder*, *Paste*) continue working seamlessly:

| Condition | Typography | Copy & Controls |
| :--- | :--- | :--- |
| **Empty Folder** | `H2` (`20–24 pt` Light, `@text_tertiary`, wrapped, centered) | `"This Folder does not contain any files"` |
| **Empty Trash** | `H2` | `"Trash does not contain any files"` |
| **Empty Recent** | `H2` | `"There Are No Recent Files"` |
| **Access Denied** | `H2` | `"Access Denied"` |
| **Only Hidden Files** | `H2` + `24 pt` gap + centered push button | `"This folder only contains hidden files"` + `[ Show ]` button (toggles per-folder hidden override) |

#### Full-Pane Welcome Views (`Granite.Welcome`)

Used when a location cannot be browsed at all (HeaderBar View Switcher disabled):

- **Folder Does Not Exist (`DirectoryNotFound`):**
  - Title (`H1`, `24 pt` Light): `"This Folder Does Not Exist"`
  - Subtitle (`14 pt`, `@text_secondary`): `"The folder \"<name>\" can't be found."`
  - Action row: `32 pt` `folder-new` icon + bold `"Create"` + muted `"Create the folder \"<name>\""`.
- **Privacy Mode Enabled (`PrivacyModeOn` in Recent):**
  - Title: `"Privacy mode is on"`
  - Subtitle: `"No recent files are remembered"`
  - Action row: `32 pt` `preferences-system-privacy` icon + bold `"Change security settings"` + muted `"Open the system security and privacy settings app"`.

### 6.2 Contextual Bars & Floating Overlays

- **Trash Action Bar:** Docked at the top of the content well when browsing `trash:///` (`flat` bar, `1 px` bottom hairline). Right-aligned equal-width button pair (`margin: 4 pt 0 3 pt 0`, `6 pt` gap):
  - Secondary neutral button: `"Restore All"` (when no selection) / `"Restore Selected"` (when items selected).
  - Destructive action button (`@status_error` fill, white text): `"Empty the Trash"` / `"Delete Selected"`. Both buttons disable when Trash is empty.
- **Floating Status `OverlayBar`:** Compact rounded pill (`border-radius: 4 pt`, `padding: 3 8 pt`, `12 pt` tabular numerals, `@overlay_bg` with `1 px` `@border_subtle`) anchored at the bottom-right corner of the content well (automatically dodges to bottom-left when the pointer hovers near it). Appears after a `200 ms` debounce:
  - *Single file:* `"<name> - <type> (<size>)"` — or for images once dimensions load: `"<type> (<size> — W × H)"`.
  - *Single folder:* `"<name> - <type>"` immediately, with an inline `14 pt` spinner; after `1000 ms` deep-count updates to `"<name> - <type> (X sub-folders, Y files) - Z used"`.
  - *Multiple items:* `"N files selected (<total size>)"`, `"N folders selected"`, or `"N folders and M files selected"`.
- **File Operation Progress Card (`ProgressInfoWidget`):** Displayed in a non-blocking progress dialog/popover for long copies/moves/deletes. `50 ch` tabular-numeral bold status line, `Gtk.ProgressBar` (`hexpand: true`, `6 pt` gap) + flat `process-stop-symbolic` (`16 pt`) cancel button, and smaller `11.5 pt` tabular-numeral details line underneath.

### 6.3 Inline Rename, Bulk Rename & Context Menu

#### Single-Item Inline Rename (`F2` or Context Menu `"Rename…"`)

- **Behavior:** Freezes view updates and locks scrolling while editing. Automatically pre-selects only the filename stem (excluding extension) for regular files, and the entire name for folders.
- **Icon Grid Editor (`MultiLineEditableLabel`):** Centered, word-char wrapped inline text editor framed by a crisp `1 px` `@text_primary` / `@accent_500` border box matching `wrap_width`.
- **List / Miller Columns Editor (`SingleLineEditableLabel`):** Left-aligned inline single-line text entry replacing the filename cell.
- **Sidebar Bookmark Editor:** Swaps the row's label stack in place to a single-line text entry.
- **Key Bindings:** `Enter` commits (strips leading/trailing spaces, ignores blank/unchanged); `Escape` cancels (`Up`/`Down` also cancel in List/Column views); `Ctrl+Z` restores original filename.

#### Bulk Rename Dialog (`F2` with 2+ Items Selected)

- Modal `Granite.Dialog` titled `"Bulk Rename"`, with bottom-right `"Cancel"` and `@accent_500` suggested-action `"Rename"` buttons.
- Top toolbar: `[+ Add Prefix…]` menu button (Number Sequence, Creation Date, Fixed Text), `Basename:` linked 3-way toggle (`Keep` | `Replace` | `Modify`), and `[+ Add Suffix…]` menu button.
- Scrollable before/after preview list showing original filename → live computed target filename with conflict/invalid-name indicators.

#### File Context Menu & Color Tag Picker

- Standard right-click menu on items groups actions with `1 px` separators:
  1. `Open in <Default App>` (`Enter`), `Open with ▸` submenu
  2. `Cut` (`Ctrl+X`), `Copy` (`Ctrl+C`), `Copy as Link` (`Ctrl+Shift+C`), `Paste` / `Paste into Folder` (`Ctrl+Shift+V`), `Select All` (`Ctrl+A`), `Invert Selection` (`Ctrl+Shift+A`)
  3. `Move to Trash` (`Delete`) or destructive `Delete` (`Shift+Delete`), `Rename…` (`F2`), `Add to Bookmarks` (`Ctrl+D`)
  4. `Properties` (`Alt+Enter`)
  5. **Color Tag Row** (`nohover` menu item): horizontal grid (`column_spacing: 3 pt`, `margin-start: 3 pt`) of `11` circular `14–16 pt` swatch buttons:
     - Slot 0 (`none`): neutral ring with `close-symbolic` (`14×14 pt`) to clear tag.
     - Slots 1–10: `Blue` (`#64baff`), `Mint` (`#43d6b5`), `Green` (`#9bdb4d`), `Yellow` (`#ffe16b`), `Orange` (`#ffc27d`), `Red` (`#ff8c82`), `Pink` (`#f4679d`), `Purple` (`#cd9ef7`), `Brown` (`#a3907c`), `Slate` (`#95a3ab`). Active tag displays a white/contrasting checkmark dot inside the circle.

### 6.4 Properties Dialog Layout (`PropertiesWindow` & `VolumePropertiesWindow`)

`PropertiesWindow` is a clean, compact `Granite.Dialog` (`min-width: 220 pt`, typical content width `380–420 pt`, outer margins `0 12 12 12 pt`, main grid `column_spacing: 12 pt`, `row_spacing: 6 pt`).

```
┌───────────────────────────────────────────────────┐
│  ┌──────┐                                         │
│  │ 48px │  [ document-report.pdf               ]  │  ← 48×48 icon (+≤3 emblems)
│  │ Icon │    (H2 editable entry / label)          │    + H2 title/entry
│  └──────┘                                         │
│         [    General    |  Permissions  ]         │  ← Homogeneous StackSwitcher
│                                                   │
│  Info                                             │  ← H4 bold section header
│         Size:  2.4 MB                             │
│         Type:  PDF document                       │
│      Created:  2026-02-22 14:05                   │  ← ISO detailed timestamp
│     Modified:  2026-03-01 09:30                   │
│   Media type:  application/pdf                    │
│     Location:  /home/user/Documents               │  ← Clickable link (32ch mid-ellip)
│    Open with:  [ ▤ Document Viewer            ▾ ] │  ← App icon + name combo
│                                                   │
│  Device Usage  (folders & volumes only)           │
│  ████████████████████░░░░░░░░░░░░░░░░░░░░░░░░░░░  │  ← Inverted LevelBar
│  142.8 GB free out of 256.0 GB                    │
│                                                   │
│                                       [  Close  ] │  ← Dialog action area
└───────────────────────────────────────────────────┘
```

#### Header & Tab Switcher

- **Header Row (Row 0):**
  - Leading cell: `48 × 48 pt` file/volume icon with an overlay stack of up to `3` bottom-end `16 pt` emblems (`emblem-readonly`, `emblem-symbolic-link`, etc.).
  - Trailing cell (`hexpand: true`, `margin_top: 6 pt`, `valign: center`, `H2` typography):
    - Single writable file: editable `Gtk.Entry` (pre-selecting filename stem on open; commits on `Enter` or focus-out).
    - Single read-only file or multiple files: selectable `Gtk.Label` (e.g., `"2 folders and 5 files"`).
- **Tab Switcher (Row 1, `margin_top: 12 pt`):** Linked homogeneous 2-tab `StackSwitcher` switching between **General** and **Permissions**. (`VolumePropertiesWindow`, titled `"Disk Properties"`, omits the switcher and shows only the General pane with `Location:`, `Format:`, and `Device Usage`.)

#### General Tab (`info_grid`: `column_spacing: 6 pt`, `row_spacing: 6 pt`)

- Section header: `"Info"` (`H4` bold).
- Key-value rows (keys right-aligned with `margin_start: 12 pt`; values left-aligned, selectable, up to 2 lines with end-ellipsis):
  - `Size:` (inline spinner during async folder deep-count; appends `16 pt` `help-info-symbolic` icon with bold warning tooltip if unreadable files exist)
  - `Type:` (single item or common type)
  - `Contains:` (shown when selection contains only non-empty folders)
  - `Created:` / `Modified:` / `Deleted:` *(ISO detailed format)*
  - `Media type:` (MIME string)
  - `Resolution:` *(images only, `W × H px`)*
  - `Location:` *(clickable URI link, `max-width: 32 ch`, middle-ellipsized)*
  - `Target:` *(symlinks only)*
  - `Original Location:` *(Trash items only, clickable URI)*
  - `Open with:` *(non-folder files with default handler; ComboBox showing `16 pt` app icon + app name, ending with `"Other Application…"`)*
- **Device Usage Section** (shown for directories, mount points, root filesystem, and `VolumePropertiesWindow`):
  - `"Device Usage"` `H4` header + full-width inverted `LevelBar` (`0–60%` normal, `60–90%` warning, `90–100%` critical) + `"<X> free out of <Y>"` caption (or `Capacity` / `Available` / `Used: Unknown` fallback rows if stats are unavailable).

#### Permissions Tab (`perm_grid`: `column_spacing: 6 pt`, `row_spacing: 6 pt`)

- **Ownership Rows:** `Owner:` and `Group:` right-aligned keys paired with ComboBoxes (when editable) or left-aligned labels (when read-only); `margin_bottom: 12 pt` below Group row.
- **Permission Matrix Card:** Elevated `boxed-list` (`border-radius: 6 pt`, `box-shadow: 0 1px 3px rgba(0,0,0,0.10)`, `1 px` horizontal row dividers `@menu_separator`, row `min-height: 32 pt`, row `padding: 6 pt`) containing 3 non-selectable `PermissionButton` rows:
  - **Owner** · **Group** · **Everyone** (labels width-synchronized via horizontal SizeGroup, `margin: 0 6 pt`).
  - Each row has 3 expanding toggle buttons (`column_spacing: 6 pt`, `margin: 3 0 pt`) displaying `16 pt` symbolic state icons:
    - Read: `permission-read-symbolic` (active) / `permission-read-prevent-symbolic` (off)
    - Write: `permission-write-symbolic` (active) / `permission-write-prevent-symbolic` (off)
    - Execute: `permission-execute-symbolic` (active) / `permission-execute-prevent-symbolic` (off)
- **Raw Mode Row:** Left-aligned monospace symbolic string (e.g., `-rw-r--r--`) paired with a `3`-character numeric octal `Gtk.Entry` (e.g., `644`), bidirectionally synchronized (`60 ms` debounce) with the toggle matrix.
- **Footer:** Standard dialog action bar with right-aligned `"Close"` button.

---

## 7. Typography & Spacing Rhythm

Files adheres strictly to the elementary 6pt / 12pt HIG grid and Inter / Roboto Mono type scale.

### 7.1 Type Scale

| Role | Font Family | Size | Weight | Line Height | Features / Notes |
| :--- | :--- | :---: | :---: | :---: | :--- |
| **Empty / Welcome Title (`H1`/`H2`)** | Inter | `20–24 pt` | Light (`300`) | `1.25` | Muted tertiary ink on canvas empty states |
| **Properties Header Title (`H2`)** | Inter | `16–18 pt` | Bold (`700`) | `1.25` | File/folder/volume display name |
| **Section Header (`H4`)** | Inter | `11 pt` | Bold (`700`) | `1.3` | Sidebar sections (`Bookmarks`/`Storage`/`Network`), AppMenu & Properties groups |
| **Primary UI / Filename / Sidebar Row** | Inter | `13 pt` | Regular (`400`) | `1.3` | Grid labels, List/Column names, LocationBar breadcrumbs, Menu items |
| **Active Tab / Column Header** | Inter | `12 pt` | SemiBold (`600`) | `1.25` | List view headers, active TabBar label |
| **Metadata / Secondary / Status Pill** | Inter | `12 pt` | Regular (`400`) | `1.3` | Size, Type, Modified, OverlayBar, DetailsColumn keys/values (`font-variant-numeric: tabular-nums`) |
| **Caption / Keycap Badge / Tooltip Sub** | Inter | `11 pt` | Medium (`500`) | `1.2` | `Ctrl` `H` keycaps, storage tooltip capacity line |
| **Permissions / Path Monospace** | Roboto Mono | `12 pt` | Regular (`400`) | `1.3` | Symbolic POSIX mode string (`-rwxr-xr-x`), octal code, text previews |

### 7.2 Spacing Rhythm

- **Micro (`3–4 pt`):** Breadcrumb icon margin (`3 pt`), color tag dot spacing (`3 pt`), menu separator vertical breathing (`3 pt`), permission toggle vertical margin (`3 pt`).
- **Base (`6 pt`):** Icon-to-label gap in sidebar rows and buttons (`6 pt`), grid row/column spacing in Properties and DetailsColumn (`6 pt`), HeaderBar standard inter-control gap (`6 pt`), boxed-list row padding (`6 pt`).
- **Section (`12 pt`):** Dialog outer margins (`12 pt`), AppMenu button row margins (`12 pt`), DetailsColumn outer margins and section spacing (`12 pt`), Properties header-to-switcher gap (`12 pt`), EmblemRenderer trailing margin (`12 pt`).
- **Major (`20–24 pt`):** ViewSwitcher trailing margin before LocationBar (`20 pt`), DetailsColumn horizontal preview margin (`24 pt`), Hidden-files empty state label-to-button gap (`24 pt`).

---

## 8. Light vs. Dark Theme Token Mapping

All colors map cleanly to semantic Milotic / Pantheon visual tokens, honoring the user's selected Aqua accent ramp (`Blue` default; also `Purple`, `Pink`, `Red`, `Orange`, `Yellow`, `Green`, `Graphite` via `100 / 300 / 500 / 700 / 900` calibrated ramps).

| Semantic Token | Light Mode Value | Dark Mode Value | Usage |
| :--- | :--- | :--- | :--- |
| `@surface_headerbar` | `#ececec` → `#e2e2e2` subtle vertical gradient (`#f2f2f2` backdrop) | `#323232` → `#2b2b2b` subtle vertical gradient (`#2e2e2e` backdrop) | Unified CSD HeaderBar |
| `@surface_sidebar` | `#f3f3f3` (cool light grey) | `#282828` (cool dark slate) | Left navigation sidebar & bottom Connect Server bar |
| `@surface_content` | `#ffffff` (pure crisp white) | `#1e1e1e` (deep matte charcoal) | Icon Grid, List View, Miller Columns, DetailsColumn, Active Tab |
| `@tabbar_bg` | `#e4e4e4` | `#242424` | Recessed TabBar well behind inactive tabs |
| `@list_header_bg` | `#f7f7f7` | `#262626` | List View column header bar |
| `@locationbar_bg` | `#ffffff` (inset `1 px` top shadow `rgba(0,0,0,0.06)`) | `#232323` (inset `1 px` top shadow `rgba(0,0,0,0.28)`) | Recessed LocationBar entry well |
| `@surface_popover` | `#ffffff` (`box-shadow: 0 4px 12px rgba(0,0,0,0.16)`) | `#303030` (`box-shadow: 0 4px 14px rgba(0,0,0,0.45)`) | AppMenu, SearchResults, Context Menus |
| `@surface_card` | `#ffffff` (`box-shadow: 0 1px 3px rgba(0,0,0,0.12)`) | `#2c2c2c` (`box-shadow: 0 1px 3px rgba(0,0,0,0.35)`) | Image thumbnail frames, DetailsColumn preview card, Permissions boxed-list |
| `@overlay_bg` | `rgba(245, 245, 245, 0.94)` | `rgba(42, 42, 42, 0.94)` | Floating bottom-right status `OverlayBar` |
| `@border_subtle` | `rgba(0, 0, 0, 0.14)` | `rgba(0, 0, 0, 0.45)` + inner `rgba(255, 255, 255, 0.06)` highlight | Hairlines: HeaderBar bottom, Sidebar/Column vertical dividers, TabBar border |
| `@border_control` | `rgba(0, 0, 0, 0.22)` | `rgba(0, 0, 0, 0.55)` | LocationBar frame, ViewSwitcher buttons, push buttons |
| `@menu_separator` | `rgba(0, 0, 0, 0.10)` | `rgba(255, 255, 255, 0.10)` | AppMenu & Permissions boxed-list row dividers |
| `@text_primary` | `#222222` | `#f2f2f2` | Filenames, active labels, active tab, metadata values |
| `@text_secondary` | `#555753` (`rgba(0,0,0,0.68)`) | `#b4b4b4` (`rgba(255,255,255,0.68)`) | Sidebar headers, metadata keys, inactive tabs, column headers |
| `@text_tertiary` | `rgba(0, 0, 0, 0.45)` | `rgba(255, 255, 255, 0.42)` | Empty-folder `H2` copy, folder disclosure chevrons, disabled controls |
| `@text_placeholder` | `rgba(0, 0, 0, 0.50)` | `rgba(255, 255, 255, 0.45)` | `"Search or Type Path"`, inline completion ghost text, SearchResults category headers |
| `@accent_500` *(Blue default)* | `#3689e6` | `#64baff` | Focus rings, active switches, checkboxes, suggested actions, selection badge fill |
| `@accent_selected_bg` | `#3689e6` (Icon Grid pill, white ink) / `rgba(54, 137, 230, 0.18)` (List/Miller row wash) | `#3689e6` (Icon Grid pill, white ink) / `rgba(100, 186, 255, 0.22)` (List/Miller row wash) | Selected item fill in active view |
| `@selection_unfocused_bg` | `rgba(0, 0, 0, 0.09)` | `rgba(255, 255, 255, 0.10)` | Ancestor Miller column selection & backdrop window selection |
| `@sidebar_selected_bg` | `rgba(0, 0, 0, 0.08)` | `rgba(255, 255, 255, 0.10)` | Selected Sidebar place/device row |
| `@row_hover_bg` | `rgba(0, 0, 0, 0.04)` | `rgba(255, 255, 255, 0.05)` | Hover highlight on Sidebar rows, List/Miller rows, inactive tabs |
| `@levelbar_fill_normal` | `rgba(34, 34, 34, 0.60)` (`0.20` backdrop) | `rgba(242, 242, 242, 0.60)` (`0.20` backdrop) | Sidebar storage usage bar (`0–90%`) |
| `@levelbar_track` | `rgba(34, 34, 34, 0.20)` | `rgba(242, 242, 242, 0.20)` | Sidebar storage usage empty track |
| `@status_warning` | `#f37329` (Orange 500) | `#ffa154` (Orange 300) | Storage usage `90–95%` (sidebar) / `60–90%` (Properties) |
| `@status_error` | `#c6262e` (Strawberry 500) | `#ed5353` (Strawberry 300) | Storage usage `>= 95%`, destructive actions (`Empty the Trash`, `Delete`) |
| `@checkerboard_a / _b` | `#ffffff` / `#e8e8e8` (`8 pt` squares) | `#2a2a2a` / `#202020` (`8 pt` squares) | Image transparency backdrop in thumbnails & DetailsColumn |

---

## 9. Complete Symbolic & Full-Color Icon Inventory

| Surface | Icon Name | Size | Style |
| :--- | :--- | :---: | :--- |
| Window chrome | `window-close-symbolic`, `window-maximize-symbolic`, `window-restore-symbolic` | `16 pt` | Symbolic |
| HeaderBar nav & menu | `go-previous-symbolic`, `go-next-symbolic`, `open-menu`, `dialog-warning` | `24 pt` | Symbolic (`open-menu` / `dialog-warning` color or symbolic) |
| View switcher | `view-grid-symbolic`, `view-list-symbolic`, `view-column-symbolic` | `16 pt` | Symbolic |
| LocationBar actions | `view-refresh-symbolic`, `go-jump-symbolic`, `edit-find-symbolic`, `process-working-symbolic`, `edit-clear-symbolic` | `16 pt` | Symbolic |
| LocationBar roots/places | `go-home-symbolic`, `drive-harddisk-symbolic`, `folder-documents-symbolic`, `folder-download-symbolic`, `folder-music-symbolic`, `folder-pictures-symbolic`, `folder-videos-symbolic`, `folder-templates-symbolic`, `folder-publicshare-symbolic`, `user-trash-symbolic`, `document-open-recent-symbolic`, `network-workgroup-symbolic`, `network-server-symbolic`, `folder-remote-symbolic`, `media-removable-symbolic`, `camera-photo-symbolic`, `phone-symbolic` | `16 pt` | Symbolic |
| TabBar | `list-add-symbolic`, `window-close-symbolic`, `document-open-recent-symbolic` | `12–16 pt` | Symbolic |
| AppMenu | `zoom-out-symbolic`, `zoom-in-symbolic`, `edit-undo-symbolic`, `edit-redo-symbolic` | `16 pt` | Symbolic |
| Sidebar | `pan-end-symbolic`, `media-eject-symbolic`, `network-server-symbolic`, plus `user-home`, `document-open-recent`, `folder-*`, `user-trash`, `user-trash-full`, `drive-harddisk-system`, `network-workgroup` | `16 pt` | Symbolic chrome + 16pt place/device icons |
| View selection & emblems | `selection-add`, `selection-checked`, `selection-remove` (`16`/`24 pt`), `emblem-readonly-symbolic`, `emblem-symbolic-link-symbolic`, `emblem-unreadable-symbolic`, `pan-end-symbolic` | `16 / 24 pt` | Badges & Symbolic |
| Properties & Dialogs | `permission-read-symbolic`, `permission-read-prevent-symbolic`, `permission-write-symbolic`, `permission-write-prevent-symbolic`, `permission-execute-symbolic`, `permission-execute-prevent-symbolic`, `help-info-symbolic`, `process-stop-symbolic`, `folder-new`, `preferences-system-privacy`, `close-symbolic` | `14–32 pt` | Symbolic / Action |
