# elementary OS 8 Code — Clean-Room Functionality Specification

This specification documents the complete user-facing behavior, interaction rules, state machines, views, menus, preferences, keyboard shortcuts, and edge cases of the elementary OS 8 **Code** editor (`io.elementary.code`), written in an implementation-independent form suitable for clean-room reimplementation as Ruby's native `Code.app` (`user/apps/code/`), including Ruby's native **VEX v1 Live Preview** extension.

---

## 1. Application, Window & Panel Architecture

### 1.1 Single-Instance Model & Command-Line Invocation
- Code operates as a single-instance desktop application. Launching it again forwards command-line arguments to the existing primary instance.
- **Administrative restriction (upstream Linux):** Running directly as root without an explicit elevated session (`PKEXEC_UID`) is rejected. *(On Ruby, ambient root does not exist; `Code.app` runs strictly under its `app.toml` capability grants — `storage_folder` plus the four standard graphical slots.)*
- **Command-line / invocation options:**
  - `-v` / `--version`: prints application version and exits.
  - `-t` / `--new-tab`: opens a new empty scratch document tab in the active window.
  - `-n` / `--new-window`: opens a new top-level window (additional windows do **not** restore previously opened session documents).
  - `-g` / `--go-to <RANGE>`: opens a single target file and selects/focuses a specified range using the grammar `<START_LINE>[.<START_COL>][-<END_LINE>[.<END_COL>]]` (1-based line and column indices). Overrides the saved cursor position for that file during session restore.
  - `[FILE…]`: zero or more file or folder paths/URIs.
    - Folders are added to the **Projects Sidebar**.
    - Files are opened as document tabs (or focused if already open in the target window).
    - When invoked with no arguments and no restored documents, the window displays the **Welcome / Empty State** (§6.1).

### 1.2 Window Layout & Geometry Persistence
- **Minimum size:** `450 × 400` px. **Default size:** `850 × 550` px.
- **Top-level layout (horizontal split):**
  1. **Left Pane — Collapsible Projects Sidebar** (default visible, persisted width `hp1-size`, default `125 px`; minimum usable width maintained via paned constraints):
     - **Sidebar HeaderBar (CSD, flat style):** hosts the **Active Project Chooser** dropdown button (`ChooseProjectButton`) plus the leading window close control (joined with the main HeaderBar via a shared header group and vertical size group).
     - **Sidebar Content Stack:** displays the Project Folder Tree (`Folders`); if multiple sidebar panes exist, a compact switcher appears above the stack.
     - **Sidebar Bottom Action Bar (inline toolbar):** `Manage project folders…` menu button (`Collapse All`, `Keep Sorted`).
  2. **Right Pane — Main Editor Column:**
     - **Main HeaderBar (CSD):**
       - Start (left in LTR): `Open` (`document-open`), `Save` (`document-save` — **hidden automatically when Autosave is enabled**), `Save As` (`document-save-as`), `Restore / Revert` (`document-revert`).
       - Center (custom title): **FormatBar** (3-segment linked pill showing Indentation, Document Language, and `Line.Column` — hidden when no documents are open).
       - End (right in LTR): optional `Share` menu button (hidden when empty), optional Ruby `Preview` toggle button (visible when editing a `.vex` document, §5.4), and the **Application Menu** button (`open-menu`) opening the quick-settings popover (§6.3).
     - **Vertical Split Pane (`vp`):**
       - Top child (`content_stack`, minimum width `200 px`): switches between **WelcomeView** (0 open tabs) and the **Editor Grid**:
         - Slide-down **Search & Replace Bar** (revealed above the tab strip).
         - **DocumentView:** always-visible **Tab Bar** (`+` New Tab button at start, non-expanding inverted tabs, `Closed Tabs` history button at end) stacked above the **Tab View** hosting each open `Document`.
         - Inside each `Document`: horizontal split hosting `[Editor ScrolledWindow + optional Minimap]` on the left, and an optional right split pane for **Symbol Outline** (upstream C/Vala) or **Live VEX v1 Preview** (Ruby `.vex` documents).
       - Bottom child: collapsible **Integrated Terminal Pane** (default hidden, persisted split height `vp-size`).
- **Persistence (first window only):**
  - On quit, saves `window-state` (`Normal`, `Maximized`, `Fullscreen`), `window-size` (when `Normal`), sidebar split position (`hp1-size`), terminal split position (`vp-size`), panel visibility flags (`sidebar-visible`, `outline-visible`, `terminal-visible`), right outline width (`outline-width`, default `160 px`), opened folders (`opened-folders`), opened files with per-file cursor offsets (`opened-files`), and last focused document URI (`focused-document`).
  - Session document persistence respects system privacy (`remember-recent-files`).
  - Secondary windows may toggle panels independently without overwriting the primary window's persisted panel state.
- **Color scheme synchronization:**
  - When `follow-system-style` is `true` (default), dynamically tracks the system light/dark preference and switches between `elementary-light` and `elementary-dark`.
  - When `follow-system-style` is `false`, uses the user-selected `style-scheme` (`elementary-highcontrast-light`, `elementary-light`, or `elementary-dark`) and matching window dark/light chrome.
  - The active tab's background color (`tab_base_color`) dynamically tracks the active editor color scheme's text background so the active tab visually merges into the editing canvas.

---

## 2. Project Sidebar & Multi-Tab Document Lifecycle

### 2.1 Projects Sidebar Tree
- **Opening Folders / Projects:**
  - Triggered via `Ctrl+Shift+O`, Welcome View → *Open Folder*, Project Chooser → *Open Folder…*, CLI folder argument, or dragging a folder onto the Sidebar.
  - Folders are mounted as top-level `ProjectFolderItem` roots in the tree and persisted in `opened-folders`.
  - **Active Project Chooser** (top of sidebar): shows the active project name (or `No Project Selected`), a searchable filter entry, a list of open projects, and actions to *Open Folder…* or *Clone Git Repository…* (upstream).
- **Tree Behavior & Sorting:**
  - **Single-click activation:** clicking a text file opens (or focuses) it in a document tab; clicking a non-text/binary file launches it with the system default handler (or prompts in-editor if opened directly).
  - **Lazy expansion:** subfolders load children asynchronously on first expansion and monitor directory changes live. If a project root folder is deleted externally, it is automatically closed from the sidebar.
  - **Ordering:** folders always sort before files, each sorted alphabetically. Top-level project folders optionally stay alphabetically sorted when `Keep Sorted` (`order-folders`, default `true`) is enabled.
  - **Auto-reveal on startup:** after restoring the previous session, the tree expands to highlight the active focused document's path.
  - **Tooltips:** show the file/folder path with `$HOME` abbreviated as `~`.
  - **Version control indicators (optional/upstream Git):** project roots display the active branch name beneath the folder name (italicized for detached HEAD); modified/untracked files show symbolic emblems (`emblem-git-modified-symbolic`, `emblem-git-new-symbolic`), and ignored entries are visually de-emphasized.
- **Inline Creation & Renaming:**
  - Creating a new file or subfolder from a folder's context menu inserts an inline editable row immediately under that folder; committing creates the file/directory on disk and refreshes the tree.
  - **Rename safety guard:** renaming a file in the sidebar is **disabled** if any open window currently holds that file in a `locked` or unsaved (`!saved`) state, preventing buffer/path desynchronization.

### 2.2 Multi-Tab Operations & Naming
Each tab wraps an independent `Document` owning its own text buffer, undo stack, cursor/selection, language override, scroll state, read-only lock, and optional right-hand split (Outline / VEX Preview).

| Operation | Trigger | Behavior |
| :--- | :--- | :--- |
| **New Scratch Document** | `Ctrl+N` (upstream), `Ctrl+T` (Ruby alias), or Tab Bar `+` button | Creates an untitled temporary scratch document (backed in the app's private `unsaved/` data folder with a timestamped name, displayed as **New Document**), opens it in a new tab at the end, and focuses the editor. |
| **New from Clipboard** | Internal/error recovery action | Creates a new scratch document pre-populated with current clipboard text. |
| **Open File** | `Ctrl+O`, HeaderBar `Open` button, Welcome View, or file drop onto Tab Bar / Welcome View | Opens a native File Chooser (filters: *All files*, *Text files*). If a selected file is already open in the window, focuses its existing tab instead of creating a duplicate. |
| **Duplicate Tab** | `Ctrl+Shift+K` or Tab context menu → *Duplicate Tab* | Creates a new scratch document immediately to the right of the target tab, copying its buffer text, syntax language, and original file extension. |
| **Switch Tabs** | Click tab, `Ctrl+Tab` / `Ctrl+Page_Down` (Next), `Ctrl+Shift+Tab` / `Ctrl+Page_Up` (Previous) | Wraps around at first/last tab, focuses the target editor, updates FormatBar, SearchBar binding, and `focused-document`. |
| **Reorder Tabs** | Drag tab horizontally within the Tab Bar | Reorders `docs` list, activates the dragged tab, and updates persisted `opened-files` order. |
| **Move Tab to New Window** | `Ctrl+Alt+N`, Tab menu → *Open in New Window*, or dragging a tab out of the Tab Bar | Spawns a new `MainWindow` (without restoring session docs) and transfers the tab into it. Tabs can also be dragged between existing Code windows. |
| **Close Tab** | `Ctrl+W`, middle-click tab, tab `×` button, or Tab menu → *Close Tab* | Runs the close/save guard (§2.4). On close, records the file path into the **Closed Tabs** history menu and updates `opened-files`. If 0 tabs remain, switches `content_stack` to **WelcomeView**. |
| **Close Tabs to the Right** | Tab menu → *Close Tabs to the Right* | Closes every tab after the target tab. Disabled on the rightmost tab. |
| **Close Other Tabs** | Tab menu → *Close Other Tabs* or `Ctrl+Shift+W` | Closes all tabs except the target/current tab. Disabled when only 1 tab exists. |
| **Project Bulk Tab Actions** | Project context menu (`Ctrl+Shift+H` Hide, `Ctrl+Shift+R` Restore) | *Close N Open Documents*, *Hide N Open Documents* (stashes and closes project tabs), or *Restore N Hidden Documents*. |
| **Restore Closed Tab** | Tab Bar trailing **Closed Tabs** (`document-open-recent-symbolic`) menu | Displays up to **20** most recently closed file paths (deduplicated, MRU at top). Selecting an entry reopens the file, removes it from the menu, and hides the menu model once empty. |

#### Tab Naming, Disambiguation & Indicators
- **Scratch documents:** tab title is `New Document` (tooltip: `New Document`).
- **Saved documents:** default tab title is the file's basename; tooltip shows the full path with `$HOME` replaced by `~` (or `Cannot save this document to <path>` when locked).
- **Same-basename disambiguation:** whenever a non-temporary document is added or removed, all non-temporary open tabs are compared pairwise. If two tabs share the same basename from different directories, parent path segments are prepended until every colliding tab title is unique (e.g. `foo/main.hydro` vs `bar/main.hydro`).
- **Modified indicator:** when a document has unsaved edits (`!saved`) and either `autosave` is `false` or the document is `locked`, the tab title displays an unsaved marker (upstream: `* ` prefix; Ruby may render `* ` or a subtle dot `•` per Pantheon tab convention). Reverting edits back to `last_save_content` clears the marker automatically.
- **Loading & Read-Only indicators:** while loading asynchronously, the tab displays a loading spinner and blocks editing. When a document is `locked` (read-only / unwritable / external conflict unresolved), the tab displays `emblem-readonly-symbolic`.

### 2.3 Saving, Auto-Save, Save As & Revert
- **Auto-Save (`autosave`, default `true`):**
  - While enabled, the HeaderBar `Save` button is hidden.
  - Any buffer edit schedules a **1,000 ms** debounced save (restarting on further keystrokes).
  - Losing editor focus (`is-focus == false`) triggers an immediate save (and strips trailing whitespace if enabled).
  - Auto-save is suppressed while a document is `locked`, still loading, or while an inline completion popup is open.
- **Manual Save (`Ctrl+S`):**
  - Forces an immediate save of the active document (disabled when `locked` or no document is open).
  - If `strip-trailing-on-save` is `true`, strips trailing spaces/tabs across lines on forced save (excluding **Plain Text**, **Markdown**, and **YAML**).
  - On failure (e.g., permission denied or I/O error), sets `locked = true` and prompts the user to **Save Duplicate…** elsewhere or **Ignore**.
- **Save As (`Ctrl+Shift+S`):**
  - Always permitted even on `locked` or temporary scratch documents.
  - Opens a native Save dialog with overwrite confirmation, pre-set to the last visited folder (or Home).
  - On success: updates the document's file path, clears `locked`, deletes the old temporary scratch file (if it was temporary) and old `~` backup, re-runs syntax language detection from the new filename, and resets modified state. If cancelled or failed, restores the previous file path and lock state cleanly.
- **Session Backup File (`<path>~`):**
  - On the first successful save of a writable document, creates a single backup copy (`<path>~`) if one does not already exist; deletes `<path>~` cleanly when the document closes (or when renamed via Save As).
- **Revert / Restore (`Ctrl+Shift+R` or HeaderBar `Restore` button):**
  - Enabled whenever the current buffer text differs from `original_content` (snapshot taken at initial open).
  - Prompts a confirmation dialog (*"Are You Sure You Want to Restore This File?"* — *"Restoring a file will undo all changes made since opening it"* with **Don't Restore** and destructive **Restore Anyway**).
  - Accepting replaces buffer text with `original_content` as an undoable action and refreshes Symbol Outline / VEX Preview.

### 2.4 Close Tab & Application Quit Unsaved-Changes Guard
When closing a tab (or quitting a window, which iterates every open tab in order and cancels the quit if any tab aborts):
1. **Still loading:** cancels async load and closes immediately.
2. **Writable + `autosave == true` + unsaved:** automatically saves before closing; aborts close only if save fails.
3. **App quitting + writable temporary scratch file:**
   - If the scratch file is **empty**, deletes the temporary file silently and closes.
   - If the scratch file is **non-empty**, saves it to the `unsaved/` directory so it will be restored on next launch (no modal prompt interrupts app quit).
4. **Closing a single tab (not app quit) with unsaved edits, OR closing a non-empty scratch tab, OR closing a modified `locked` tab:**
   - Focuses the tab and displays the **Unsaved Changes Confirmation Dialog**:
     - Primary text: `Save changes to “<name>” before closing?`
     - Secondary text: `If you don't save, changes will be permanently lost.`
     - Buttons: **Close Without Saving** (destructive; deletes temporary file if scratch), **Cancel** (aborts close/quit), **Save** (default; executes `Save As` if temporary or `locked`, otherwise `Save`, and closes only if saving succeeds).

### 2.5 External File-Change Detection & Reload Handling
Whenever a non-temporary document regains focus or is about to save, Code inspects the backing file on disk:

| Disk Condition | Local Buffer State | Behavior |
| :--- | :--- | :--- |
| **File deleted / moved / unmounted** | Unmodified | Automatically closes the tab without prompting. |
| **File deleted / moved / unmounted** | Modified (unsaved changes) | Sets `locked = true` and prompts: `“<name>” can't be saved here. Save a duplicate somewhere else?` (distinguishing unmounted location vs deleted/renamed/moved) with **Ignore** and **Save Duplicate…** (suggested). |
| **File became read-only (no write permission)** | Modified | Sets `locked = true` and prompts **Save Duplicate…** or **Ignore**. |
| **File content changed externally** | Matches `last_save_content` (no local edits) | Silently reloads the external content into the buffer, updates `last_save_content`, clears modified state, and refreshes Outline / VEX Preview. |
| **File content changed externally** | Diverges from `last_save_content` (local edits exist) | Sets `locked = true` and presents the **External Modification Conflict** prompt (upstream: modal dialog; Ruby: inline non-blocking top **Reload Banner** or conflict dialog) with four resolutions: **Continue / Ignore** (keeps document locked until resolved), **Reload** (destructive — loads external content, clears modified state, unlocks), **Overwrite** (destructive — unlocks and forces saving local buffer over disk file), and **Save Document Elsewhere** (suggested — opens `Save As` and unlocks on success). |

---

## 3. Text Editing Engine

### 3.1 Cursor Movement & Selection
- **Pointer selection:**
  - Click places insertion cursor; click-and-drag selects character range (auto-scrolling near viewport edges).
  - Double-click selects the word under the pointer; dragging after double-click extends selection by whole words.
  - Triple-click selects the entire logical line (including newline); dragging extends by whole lines.
  - `Shift+Click` extends selection from anchor to clicked position.
- **Keyboard navigation & selection:**
  - `Arrow` keys move by character/visual line; `Ctrl+Left/Right` moves by word; `PageUp/PageDown` scrolls by viewport page; `Ctrl+Home/End` jumps to buffer start/end.
  - Holding `Shift` with any navigation key extends/contracts the selection range.
  - **Smart Home/End (`AFTER`):** pressing `Home` moves first to column 0, and pressing `Home` again moves to the first non-whitespace character on the line (and analogously `End` handles trailing whitespace).
  - `Ctrl+A`: selects the entire document buffer.
- **Current-line & bracket highlights:**
  - The active cursor line is subtly highlighted (`highlight_current_line = true`).
  - When `highlight-matching-brackets` is `true` (default), placing the cursor adjacent to `( )`, `[ ]`, `{ }`, or `< >` highlights the matching delimiter.
  - `Ctrl+Shift+I` (**Go to Matching Bracket**) jumps the cursor directly to the matching bracket.
- **Selection-change throttling:** selection-dependent UI updates (e.g., highlight-word-selection, search bar syncing) throttle to `400 ms` to avoid jitter while dragging.

### 3.2 Undo / Redo & Grouped Atomic Actions
- `Ctrl+Z` (**Undo**) and `Ctrl+Shift+Z` (**Redo**).
- Initial file load and silent external reloads are wrapped in non-undoable actions so `Ctrl+Z` cannot undo opening a file into an empty buffer.
- Multi-edit commands (Smart Cut, Comment Toggle, Sort Lines, Clear Line, Duplicate, Replace All) are wrapped in single atomic user-action groups so one `Ctrl+Z` reverts the entire operation cleanly.
- Undo/Redo action sensitivity updates dynamically after every buffer mutation and focus switch.

### 3.3 Clipboard & Smart Cut/Copy
- Standard clipboard bindings: `Ctrl+C` (Copy), `Ctrl+X` (Cut), `Ctrl+V` (Paste).
- **Smart Cut/Copy (`smart-cut-copy`, default `true`):**
  - When **no text is selected**, `Ctrl+C` copies the **entire current line** (including its trailing newline) to the clipboard.
  - When **no text is selected**, `Ctrl+X` copies the entire current line to the clipboard and deletes it in a single undoable action.
  - When a selection exists (or `smart-cut-copy` is `false`), Copy/Cut operates strictly on the selected range.

### 3.4 Indentation, Tabs/Spaces & Line Editing Operations
- **Indentation settings:**
  - `auto-indent` (default `true`): pressing `Enter` copies the leading whitespace of the current line onto the new line.
  - `spaces-instead-of-tabs` (default `true`): `Tab` inserts spaces up to the next tab stop; `false` inserts literal `\t`.
  - `indent-width` (default `4`, UI range `2–16` in FormatBar / `1–24` in Preferences): display width of tabs and number of spaces inserted per indent level.
  - `smart-backspace` (`true`): pressing `Backspace` inside leading indentation deletes back to the previous indent stop rather than one space at a time.
  - `Tab` / `Shift+Tab` with a multi-line selection indents / unindents all selected lines.
  - **EditorConfig override:** if a project `.editorconfig` specifies indent style or width for the current file, those controls in the FormatBar become read-only and display an info banner (*"Some settings set by EditorConfig file"*).
- **Duplicate (`Ctrl+D`):**
  - **No selection:** duplicates the entire current line onto a new line immediately below.
  - **Single-line selection:** inserts a duplicate of the selected slice inline immediately after the selection, preserving the original selection bounds.
  - **Multi-line selection:** expands to cover all touched complete lines, inserts a duplicate block immediately below, and preserves the original selection bounds.
- **Move Line Up / Down (`Alt+Up` / `Alt+Down`):**
  - Swaps the current line (or all lines spanned by the active selection) one line upward or downward while keeping the cursor/selection attached to the moved text.
- **Clear / Delete Line (`Ctrl+K`):**
  - If text is selected, deletes the selection and clears the remaining contents of the current line.
  - If no selection exists, clears the current line's contents (keeping the empty line); pressing `Ctrl+K` on an already-empty line removes the line and its newline entirely.
- **Sort Selected Lines (`F5`):**
  - Enabled when a selection spans at least 2 lines. Expands to full lines, sorts them lexicographically using locale-aware collation, preserves EOF newline parity, and commits as a single undoable action.
- **Case Conversion:**
  - `Ctrl+L`: converts selected text to lowercase.
  - `Ctrl+U`: converts selected text to uppercase.
- **Toggle Comment (`Ctrl+/` or `Ctrl+M`):**
  - Uses the active language's line-comment prefix (preferred, e.g., `//`, `--`, `#`) or block-comment delimiters (fallback, e.g., `/* … */`, `<!-- … -->`). Disabled for languages without comment metadata (e.g., Plain Text).
  - Operates on the current line (if no selection) or all lines intersecting the selection.
  - **Toggle rule:** if **every** non-empty line in the target range is already commented, **uncomments** all of them (removing `<prefix> ` or `<prefix>`, and matching block end delimiter). If **any** non-empty line is uncommented, **comments** all non-empty lines by inserting `<prefix> ` at the **minimum common leading indentation column** across the selected lines.
  - Wrapped in a single undoable user action.
- **Navigation Marks (Bookmarks):**
  - `Alt+=` toggles a visual bookmark in the left gutter on the current line.
  - `Alt+Left` / `Alt+Right` jump to the previous/next marked line.

### 3.5 Scrolling, Wrapping, Whitespace & Gutter
- **Line Numbers:** displayed in the left gutter (`show_line_numbers = true`, alongside navigation-mark and optional git-diff gutter columns).
- **Line Wrapping (`line-wrap`, default `true`):**
  - `true`: wraps at word boundaries (`WORD`), suppressing horizontal scrollbar.
  - `false`: disables wrapping and enables horizontal scrolling for long lines.
- **Right Margin / Line Width Guide:** optional vertical guide line (`show-right-margin`, default `false`) at column `right-margin-position` (default `80`, range `1–250`).
- **Bottom Overscroll Margin:** dynamically computes bottom padding equal to `viewport_height - (3 × line_height)` (throttled `400 ms` on resize) so the final lines of a file can be scrolled comfortably near the top of the viewport.
- **Minimap (`show-mini-map`, default `false`):** optional narrow right-edge code overview rendered at miniature block scale; when enabled, replaces the standard vertical scrollbar.
- **Whitespace Rendering (`draw-spaces`):**
  - `None`: hides non-selected whitespace markers (still shows trailing whitespace markers if selection mode active).
  - `Current Line` / `For Selection` (default): draws space/tab glyphs inside the active selection and on trailing spaces (plus the current line in `Current Line` mode).
  - `All`: draws visible symbols for all spaces and tabs across the entire document.

### 3.6 Non-Text, Large, Corrupt & Read-Only File Handling
- **Non-text file guard:** before loading, checks whether the file's MIME/content type derives from `text/plain` or `application/x-zerosize` (empty files are always accepted). For binary/non-text files, displays an inline alert view (`"<name> Is Not a Text File"` — *"Code will not load this type of file."*) with a **Load Anyway** button that forces loading.
- **Large / slow file load guard (`5 s` timeout):** loads asynchronously into an off-screen buffer before committing to the view. If loading exceeds `5 seconds`, displays an inline progress/alert view (`"Loading File “<name>” Is Taking a Long Time"`) with a **Cancel Loading** button that aborts the load and closes the tab. The tab remains in `loading` state until idle post-layout completes so large-file formatting never drops keystrokes.
- **Unreadable / corrupt file error view:** if loading fails (e.g., invalid encoding or missing read permission), displays an inline error view (`"Cannot read text in file “<name>”"`). If partial content was decoded, offers **Show Anyway**, which opens the recovered content in a new scratch tab and closes the failed tab.
- **Read-only (`locked`) files:** a file without write permission can still be viewed and edited in memory, but displays `emblem-readonly-symbolic` on the tab, disables `Save`, suppresses `autosave`, shows the unsaved marker on modification, and requires `Save As…` to persist edits.

---

## 4. Find & Replace (`Ctrl+F` / `Ctrl+H` / `Ctrl+R`)

### 4.1 SearchBar Layout & Activation
- **Reveal:** slides down smoothly above the Tab Bar via a Revealer.
- **Shortcuts:**
  - `Ctrl+F` (or HeaderBar Menu → *Find on Page…*): reveals the SearchBar, pre-fills the search entry with the active editor selection (first line only if multi-line; never overwrites if the search entry already has focus), focuses and selects all text in the search entry, and runs an immediate incremental search.
  - `Ctrl+R` (upstream) / `Ctrl+H` (Ruby standard alias): reveals the SearchBar, pre-fills from selection, and focuses the **Replace With** entry.
  - `Esc` (anywhere in window while SearchBar is open): hides the SearchBar, clears the search entry (clearing match highlights), and restores focus to the active editor.
- **Two linked groups (responsive `FlowBox`, max 2 items per row so Replace wraps cleanly onto a second line in narrow windows):**
  1. **Find Group:** `Find` search entry (clickable magnifying glass icon triggers Next) + `Down` button (Search Next) + `Up` button (Search Previous) + **Search Options** dropdown button displaying the live match counter (`N of M` or `no results`) and a down-chevron `▾`.
  2. **Replace Group:** `Replace With` entry (edit icon) + `Replace` button + `Replace all` button.

### 4.2 Incremental Search, Navigation & Match Counter
- **Incremental highlighting:** typing in `Find` highlights all matches in the active buffer immediately and updates the match counter debounced at `100 ms` (`"<current> of <total>"` or `"no results"`). Switching tabs rebinds the SearchBar seamlessly to the newly active document's buffer.
- **Error feedback:** if a search finds zero matches, the `Find` entry applies the `.error` visual state and swaps its leading icon to `dialog-error-symbolic`; finding a match restores normal styling and `edit-find-symbolic`.
- **Navigation:**
  - **Next match:** `Enter` or `Down` (in SearchBar), primary search icon click, or `Ctrl+G` (anywhere in window). Searches forward from the end of the current selection.
  - **Previous match:** `Shift+Enter` or `Up` (in SearchBar), or `Ctrl+Shift+G` (anywhere in window). Searches backward from the start of the current selection.
  - **Scroll context padding:** jumping to a match selects it and scrolls **3 lines** beyond the match in the search direction so surrounding context stays visible.
  - **Boundary button state:** when `Cyclic Search` is OFF, the Next button disables when no match follows the selection and the Previous button disables when no match precedes it. When `Cyclic Search` is ON, both stay enabled whenever `count > 0` and wrap around EOF/BOF seamlessly.

### 4.3 Search Options Popover
Opened via the `N of M ▾` button; all options persist in settings and immediately re-evaluate matches:
1. **Cyclic Search** (`cyclic-search`, default `false`): wrap search around end/start of document.
2. **Case Sensitive** (`case-sensitive-search`, default `Mixed Case`):
   - `Never`: always case-insensitive.
   - `Mixed Case` (smart case): case-insensitive if the query is all-lowercase or all-uppercase; automatically switches to case-sensitive as soon as the query mixes uppercase and lowercase characters.
   - `Always`: strictly case-sensitive.
3. **Match Whole Words** (`wholeword-search`, default `false`): restricts matches to word boundaries.
4. **Use Regular Expressions** (`regex-search`, default `false`): treats the query as a regular expression. *(In upstream GtkSourceView, enabling Regex disables Cyclic Search, Match Whole Words, and Case Sensitive controls; clean-room engines may mirror this or note any extended regex flag support explicitly.)*

### 4.4 Replace & Replace All
- **Replace (`Enter` in `Replace With` or `Replace` button):** enabled only when a valid occurrence is matched (`location > 0`). Replaces the current/next occurrence at the cursor with the replacement text and updates match counts.
- **Replace all (`Replace all` button):** enabled whenever `count > 0`. Temporarily suspends per-edit autosave/change handlers while replacing every match in the buffer as a single batch, then re-enables handlers and refreshes the match counter.

### 4.5 Find in Project / Folder (`Ctrl+Shift+F`)
- Triggered via `Ctrl+Shift+F`, App Menu → *Find in Project…*, or Sidebar Folder context menu → *Find in Folder…*.
- Targets the current document's project root (or the active project path, falling back to single-document Find if no project is open).
- Displays a search dialog showing the active search flags (case sensitivity, whole-word, regex) and requires a search term of at least **3 characters**.
- Scans matching project files and annotates matching files in the sidebar with match-count badges (cleared when the SearchBar query changes).

---

## 5. Syntax Highlighting, FormatBar & Ruby Live VEX v1 Preview

### 5.1 Language Detection & Syntax Highlighting
- **Automatic detection:** on open and after `Save As`, detects the document language from the file extension, special basenames (e.g., `CMakeLists.txt`, `Makefile`, `app.toml`), and MIME/content type.
- **Toggle:** `syntax-highlighting` setting (default `true`) globally enables/disables token coloring without losing the detected language association.
- **Color schemes:** built-in elementary schemes:
  - `elementary-light` (warm paper light background, calibrated elementary palette)
  - `elementary-dark` (slate dark background)
  - `elementary-highcontrast-light` (pure white high-contrast background)
- **Ruby Priority Language Set:** `Code.app` provides first-class clean-room tokenizers for all Ruby ecosystem languages alongside general text formats:
  - **Lua / Kahlua** (`.lua`)
  - **Hydro** (`.hydro`)
  - **Kyogre Assembly** (`.asm`)
  - **TOML** (`.toml`)
  - **UIML** (`.uiml`)
  - **Scoped CSS** (`.css`)
  - **VEX v1** (`.vex`) — keywords (`vex`, `canvas`, `linear`, `radial`, `stop`, `end`, `fill`, `stroke`, `width`, `cap`, `join`, `miter`, `dash`, `rule`, `opacity`, `blend`, `push`, `pop`, `translate`, `scale`, `rotate`, `matrix`, `clip`, `rect`, `roundrect`, `circle`, `ellipse`, `line`, `polyline`, `polygon`, `path`, `move`, `quad`, `cubic`, `arc`, `close`, `blur`, `shadow`, `space`, `current`, `none`), `#RRGGBB`/`#RRGGBBAA` color literals, `@identifier` references, Q32.16 numeric literals, and `//` comments.
  - **Markdown** (`.md`), **JSON** (`.json`), **Shell/Plain Text** (`.txt`).

### 5.2 HeaderBar FormatBar (Status & Quick-Format Controls)
Displayed centered in the HeaderBar whenever at least one document is open (hidden on WelcomeView). Comprises **3 homogeneous linked segments**:
1. **Indentation Segment** (`format-indent-more-symbolic`, e.g., `4 Spaces` or `4 Tabs`):
   - Opens a popover containing:
     - Optional **EditorConfig info bar** (*"Some settings set by EditorConfig file"*) when overridden.
     - **Automatic Indentation** switch (`auto-indent`).
     - **Insert Spaces Instead Of Tabs** switch (`spaces-instead-of-tabs`, disabled if locked by EditorConfig).
     - **Tab width** spinbutton (`2–16`, disabled if locked by EditorConfig).
2. **Document Language Segment** (`application-x-class-file-symbolic`, e.g., `VEX v1`, `Hydro`, `Lua`, `Plain Text`):
   - Opens a popover with a live **Filter languages** search entry and a scrollable alphabetically sorted radio list of all supported languages plus **Plain Text**. Selecting a language immediately updates the current document's tokenizer (and activates/deactivates VEX Preview availability).
3. **Line & Column Segment** (`view-continuous-symbolic`, formatted `LINE.COL`, 1-based, e.g., `14.8`):
   - Updates live on cursor movement.
   - Clicking (or pressing `Ctrl+I`) opens a popover with a **Go To Line:** entry pre-filled with the current `LINE.COL`.
   - Accepts `<line>`, `<line>.<col>`, or `<line>:<col>` (`:` normalized to `.`); pressing `Enter` jumps and scrolls directly to that position and returns focus to the editor.

### 5.3 Right-Side Symbol Outline (Upstream Reference)
- Toggled via `Alt+\` or App Menu → right panel toggle (`outline-visible`, persisted width `outline-width` default `160 px`).
- Displays a structured symbol tree for supported languages, re-parsed on load, save, revert, and external reload. Clicking a symbol jumps to its definition line.

### 5.4 Ruby Extension — Live VEX v1 Preview Split Pane
When editing any `.vex` file (or any document whose selected language is **VEX v1**), `Code.app` unlocks Ruby's native **Live VEX v1 Preview** (specified against `docs/spec/13-vex-vector-format.md`):
- **Activation & Layout:**
  - A **Preview** toggle button appears in the HeaderBar (and via `Ctrl+Shift+P`) whenever the active document is a `.vex` source file. By default, opening a `.vex` file may open the preview split automatically (or remember the last preview toggle state).
  - Opens a resizable right-hand split pane inside the active `Document` (sharing the right-split slot cleanly so each `.vex` tab owns its own independent preview state).
- **Live Transactional Rendering:**
  - On every buffer change (keystroke, paste, undo/redo, revert, external reload), `Code.app` passes the active UTF-8 buffer directly to `user/lib/gfx/vector.asm` (`vector.render_text`) into an isolated off-screen staging buffer.
  - **Zero partial publication / zero crash guarantee:** per VEX v1 Spec §10, malformed UTF-8, missing `vex 1` / `canvas`, unknown opcodes, unbalanced `end`/`push`/`pop`, duplicate or undefined `@name` references, singular matrices, or out-of-range Q32.16 values fail transactionally without touching the displayed staging surface.
  - When valid, the newly rendered staging surface is atomically published onto a crisp transparency checkerboard canvas centered in the preview pane (respecting Q16.16 Retina display scaling and linear-light premultiplied compositing).
- **Preview Controls & Diagnostics Strip:**
  - **Top/Bottom Preview Toolbar:**
    - Displays parsed logical canvas size (e.g., `128 × 128`), zoom selector (`Fit` / `100%` / `200%` / `400%`), background toggle (`Checkerboard` / `Light` / `Dark`), and a **Symbolic Tint** toggle (when the source uses `current` paint, previews it tinted with the active Light/Dark foreground or Aqua accent color).
  - **Diagnostics Status Bar:**
    - When valid: shows a subtle green `OK` badge with canvas dimensions and render time / command count.
    - When invalid: retains the **last valid rendered frame** dimmed behind a subtle diagnostic indicator (never flashes blank while typing a new command) and displays the exact Spec 13 **line and column error** (e.g., `Line 14, Col 5: unknown command 'circl'` or `Line 22, Col 1: unbalanced 'end'`).
    - Clicking the diagnostic message jumps the editor cursor directly to that `(line, column)` and underlines the offending token with `error_tag`.

---

## 6. Empty State, Context Menus & Preferences

### 6.1 Welcome / Empty State (`WelcomeView`)
Displayed whenever `0` document tabs are open in a window (HeaderBar FormatBar is hidden; Save, Save As, Revert, Undo, Redo, Find, Replace, and Go To Line actions are disabled):
- **Header:** Title `No Files Open`, subtitle `Open a file to begin editing.`
- **Action list (3 items):**
  1. **New File** (`document-new`) — *"Create a new empty file."* (activates New Tab).
  2. **Open File** (`document-open`) — *"Open a saved file."* (activates Open File chooser).
  3. **Open Folder** (`open-project`) — *"Add a project folder to the sidebar."* (activates Open Project folder chooser).
- **Drag-and-Drop:** dropping one or more text files (or folders on Ruby) onto the Welcome View opens them immediately and transitions into the editor view.

### 6.2 Context Menus

#### Editor (`SourceView`) Right-Click Menu
| Section | Items | Enablement / Notes |
| :--- | :--- | :--- |
| **Standard Edit** | *Cut*, *Copy*, *Paste*, *Delete*, *Select All* | Standard clipboard & selection rules (Smart Cut/Copy applies when triggered via keyboard). |
| **Code Actions** | *Sort Lines* (`F5`) | Enabled only when text is selected. |
| | *Mark Line* (`Alt+=`) | Toggles navigation mark on cursor line. |
| | *Previous Mark* / *Next Mark* | Enabled only when the buffer has `>= 1` navigation marks. |
| | *Toggle Comment* (`Ctrl+/`) | Enabled only when active language defines line or block comment delimiters. |
| | *Goto Matching Bracket* (`Ctrl+Shift+I`) | Jumps to matching delimiter if adjacent to cursor. |

#### Tab Bar Right-Click Menu
- **Section 1:** *Open in New Window*, *Duplicate Tab*.
- **Section 2:** *Close Tabs to the Right* (disabled on rightmost tab), *Close Other Tabs* (disabled if only 1 tab open), *Close Tab*.

#### Sidebar Right-Click Menus
- **File Item (`FileItem`):**
  - *Open In ▸* (*New Window* [for text files], associated apps, *Other Application…*)
  - *Other Actions ▸* (system extensions/contracts, if any)
  - *Rename* (disabled if file is locked or unsaved in any open window)
  - *Move to Trash*
- **Subfolder Item (`FolderItem`):**
  - *Open In ▸* (*Terminal Pane*, associated apps, *Other Application…*)
  - *Other Actions ▸* (if any)
  - *New ▸* (*Folder*, *Empty File*, *Templates ▸* [if user templates exist])
  - *Rename*, *Move to Trash*
  - *Find in Folder…*
- **Project Root Folder (`ProjectFolderItem`):**
  - *Set as Active Project* (if Git repo) **or** *Open in Terminal Pane* (if plain folder, opens at project's default build dir)
  - *Open In ▸* (*Terminal Pane*, associated apps, *Other Application…*)
  - *New ▸* (*Folder*, *Empty File*, *Templates ▸*)
  - *Branch Actions…* (`Ctrl+B`, if Git repo)
  - *Close Folder*, *Close Other Folders* (enabled when `> 1` project folders are open)
  - *Close N Open Document(s)*, *Hide N Open Document(s)* (`Ctrl+Shift+H`), *Restore N Hidden Document(s)* (`Ctrl+Shift+R`)
  - *Find in Folder…*

### 6.3 Application Menu Popover (HeaderBar `open-menu`)
Quick-access popover anchored to the trailing end of the main HeaderBar:
1. **Font Size Zoom (linked 3-button row):**
   - `Zoom Out` (`-`, `Ctrl+-`) | `100%` reset button (displays `font_size_pt × 10%`, `Ctrl+0`) | `Zoom In` (`+`, `Ctrl++` / `Ctrl+=`).
   - Clamped to **`7 pt` – `72 pt`** in `1 pt` steps. Zooming while `use-system-font` is `true` switches `use-system-font` to `false` starting from the current system monospace font and size. Also triggered via `Ctrl + Mouse Wheel` (vertical scroll threshold `1.0`). When the bottom Terminal pane has focus, zoom shortcuts scale the terminal font (`0.5×–2.0×`) instead.
2. **Find Actions (linked 2-button row):**
   - `Find on Page…` (`edit-find-on-page-symbolic`, toggle synced with SearchBar visibility) | `Find in Project…` (`edit-find-symbolic`).
3. **Separator**
4. **Appearance & Color Scheme:**
   - `Follow System Style` switch (`follow-system-style`, default `true`).
   - When `Follow System Style` is **OFF**, reveals a row of 3 circular color-scheme radio swatches styled with each scheme's actual background/foreground colors:
     1. **High Contrast Light** (`elementary-highcontrast-light`, white)
     2. **Elementary Light** (`elementary-light`, warm light)
     3. **Elementary Dark** (`elementary-dark`, dark)
5. **Panel Visibility Toggles (linked 3-button row):**
   - Left Projects Sidebar (`panel-left-symbolic`, `F9` / `Ctrl+\`) | Bottom Terminal Pane (`panel-bottom-symbolic`, `Ctrl+Alt+T`) | Right Symbol Outline (`panel-right-symbolic`, `Alt+\`).
6. **Separator**
7. **Preferences** button — opens the Preferences dialog (or expands inline Preferences controls on Ruby).

### 6.4 Preferences Dialog (Full Settings Reference)
Organized into tabs (**Behavior**, **Interface**, and upstream **Extensions**):

| Tab | Section | Setting | Schema Key | Default & Range |
| :--- | :--- | :--- | :--- | :--- |
| **Behavior** | **General** | Save files when changed | `autosave` | `true` |
| | | Strip trailing whitespace on save *(except Plain Text, Markdown, YAML)* | `strip-trailing-on-save` | `false` |
| | | Smart cut/copy lines | `smart-cut-copy` | `true` |
| | **Indentation** | Automatic indentation | `auto-indent` | `true` |
| | | Insert spaces instead of tabs | `spaces-instead-of-tabs` | `true` |
| | | Indentation width | `indent-width` | `4` (`2–16` schema/FormatBar; `1–24` dialog) |
| | **Projects** | Default build directory | `default-build-directory` | `""` (placeholder `.`) |
| **Interface** | **Editor** | Highlight matching brackets | `highlight-matching-brackets` | `true` |
| | | Syntax highlighting | `syntax-highlighting` | `true` |
| | | Whitespace visible when not selected | `draw-spaces` | `For Selection` (`None` / `Current Line` / `All`) |
| | | Mini Map | `show-mini-map` | `false` |
| | | Wrap lines | `line-wrap` | `true` |
| | | Line width guide (Right Margin) | `show-right-margin` | `false` |
| | | Line width guide column | `right-margin-position` | `80` (`1–250`, active only when guide is ON) |
| | | Line numbers *(always ON in upstream; optional toggle on Ruby)* | `show-line-numbers` | `true` |
| | **Font** | Use system font (`<system monospace>`) | `use-system-font` | `true` |
| | | Preferred monospace font & size | `font` | System monospace (`Roboto Mono 10` on Ruby) |

---

## 7. Complete Keyboard Shortcuts Reference

### 7.1 Files, Windows & Tabs
| Shortcut | Action | Notes |
| :--- | :--- | :--- |
| `Ctrl+N` / `Ctrl+T` | New Scratch Document / New Tab | `Ctrl+N` is upstream canonical; `Ctrl+T` supported as Ruby ergonomic alias. |
| `Ctrl+O` | Open File… | Opens native file chooser. |
| `Ctrl+Shift+O` | Open Project Folder… | Adds folder to left Projects Sidebar. |
| `Ctrl+S` | Save | Manual save (disabled when locked or no doc open). |
| `Ctrl+Shift+S` | Save As… | Save to a new location (always enabled when doc open). |
| `Ctrl+Shift+R` | Restore / Revert File *(or Restore Hidden Project Docs)* | Reverts active doc to initial open state (with confirmation). |
| `Ctrl+W` | Close Tab | Runs unsaved-changes guard if needed. |
| `Ctrl+Shift+W` | Close Other Tabs | Closes all tabs except active tab. |
| `Ctrl+Shift+K` | Duplicate Tab | Creates scratch copy next to active tab. |
| `Ctrl+Tab` / `Ctrl+Page_Down` | Next Tab | Wraps from last tab to first. |
| `Ctrl+Shift+Tab` / `Ctrl+Page_Up` | Previous Tab | Wraps from first tab to last. |
| `Ctrl+Alt+N` | Move Tab to New Window | Transfers active tab into a fresh window. |
| `Ctrl+Shift+H` | Hide Active Project Documents | Stashes open tabs belonging to active project. |
| `Ctrl+F4` | Close Window | Prompts for any unsaved documents in the window. |
| `Ctrl+Q` | Quit Application | Checks unsaved documents across all windows. |

### 7.2 Text Editing, Selection & Code Navigation
| Shortcut | Action | Notes |
| :--- | :--- | :--- |
| `Ctrl+Z` | Undo | Single atomic step per grouped operation. |
| `Ctrl+Shift+Z` | Redo | Re-applies undone edit. |
| `Ctrl+C` | Copy | Copies selection, or whole current line if `smart-cut-copy` is ON. |
| `Ctrl+X` | Cut | Cuts selection, or whole current line if `smart-cut-copy` is ON. |
| `Ctrl+V` | Paste | Inserts clipboard text at cursor/replacing selection. |
| `Ctrl+A` | Select All | Selects entire active buffer. |
| `Shift+Arrows` / `Ctrl+Shift+Left/Right` | Extend Selection (Char/Line / Word) | Standard directional selection. |
| `Home` / `End` | Smart Line Start / End | Toggles between column 0 and first non-whitespace (`AFTER`). |
| `Tab` / `Shift+Tab` | Indent / Unindent | Respects `spaces-instead-of-tabs` and `indent-width`. |
| `Ctrl+D` | Duplicate Line / Selection | Inline for single-line selection; full line(s) below otherwise. |
| `Alt+Up` / `Alt+Down` | Move Line(s) Up / Down | Moves current line or selected line block. |
| `Ctrl+K` | Clear / Delete Line | Clears current line; removes line if already empty. |
| `Ctrl+/` or `Ctrl+M` | Toggle Comment | Language-aware line/block comment toggle. |
| `Ctrl+L` / `Ctrl+U` | Convert Selection to Lowercase / Uppercase | Operates on active selection. |
| `F5` | Sort Selected Lines | Alphabetical locale-aware sort (`>= 2` selected lines). |
| `Ctrl+I` | Go To Line (`Line.Col`) | Opens FormatBar line-jump popover. |
| `Ctrl+Shift+I` | Go To Matching Bracket | Jumps to paired `( )`, `[ ]`, `{ }`, `< >`. |
| `Alt+=` | Toggle Navigation Mark | Adds/removes gutter mark on current line. |
| `Alt+Left` / `Alt+Right` | Previous / Next Navigation Mark | Jumps between marked lines in current buffer. |

### 7.3 Find & Replace
| Shortcut | Action | Notes |
| :--- | :--- | :--- |
| `Ctrl+F` | Find on Page | Reveals SearchBar, seeds from selection, focuses Find entry. |
| `Ctrl+R` / `Ctrl+H` | Find & Replace | Reveals SearchBar and focuses Replace entry (`Ctrl+R` upstream; `Ctrl+H` Ruby alias). |
| `Ctrl+G` / `Enter` / `Down` | Find Next | `Enter`/`Down` when SearchBar focused; `Ctrl+G` window-wide. |
| `Ctrl+Shift+G` / `Shift+Enter` / `Up` | Find Previous | `Shift+Enter`/`Up` when SearchBar focused; `Ctrl+Shift+G` window-wide. |
| `Enter` *(in Replace entry)* | Replace Current Match | Replaces active match and advances. |
| `Esc` | Dismiss SearchBar | Hides SearchBar, clears highlights, refocuses editor. |
| `Ctrl+Shift+F` | Find in Project / Folder… | Opens global project search dialog (`>= 3` chars). |

### 7.4 Panels, View & Zoom
| Shortcut | Action | Notes |
| :--- | :--- | :--- |
| `F9` / `Ctrl+\` | Toggle Projects Sidebar | Shows/hides left folder tree. |
| `Ctrl+Alt+Left` | Focus Projects Sidebar | Moves keyboard focus to sidebar tree (reveals if hidden). |
| `Ctrl+Alt+Right` | Focus Active Document | Moves keyboard focus back to active editor. |
| `Ctrl+Alt+T` | Toggle Terminal Pane | Shows/hides bottom integrated terminal. |
| `Ctrl+Alt+Shift+T` | Open Current Project in Terminal Pane | Opens terminal pane at active project's build directory. |
| `Alt+\` | Toggle Symbol Outline | Shows/hides right symbol outline pane. |
| `Ctrl+Shift+P` | Toggle Live VEX v1 Preview *(Ruby)* | Shows/hides right live preview split when editing `.vex`. |
| `Ctrl+B` | Git Branch Actions… *(upstream)* | Opens branch checkout/create dialog for active repo. |
| `Ctrl++` / `Ctrl+=` / `Ctrl+KP_Add` / `Ctrl+WheelUp` | Zoom In (`+1 pt`, max `72 pt`) | Scales editor font (or terminal font when terminal focused). |
| `Ctrl+-` / `Ctrl+KP_Subtract` / `Ctrl+WheelDown` | Zoom Out (`-1 pt`, min `7 pt`) | Scales editor font (or terminal font when terminal focused). |
| `Ctrl+0` / `Ctrl+KP_0` | Reset Zoom (`100%`) | Restores system default monospace size. |
| `F11` | Toggle Fullscreen | Toggles window fullscreen mode. |
