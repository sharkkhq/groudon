# Plan 08 — Milotic Ergonomics: Dynamic Tree, Popovers, Selection & Extended Kahlua Bindings

**Target:** `user/lib/milotic/*.hydro`, `user/milotic/{runner_core.hydro,milotic.asm}`, `assets/emerald/styles/system.css`, `docs/spec/15-milotic-uiml-and-css.md` (strictly keeping Spec 15 finite!)  
**Role:** Wave A foundational enabler that eliminates boilerplate across `Files.app`, `Settings.app`, `Onboarding.app`, `Calculator.app`, `Monitor.app`, and `ImageViewer.app` with **zero duplication**.

---

## 1. Dynamic Node Management for Kahlua & Hydro Apps

Right now `Files.app` had to hardcode 20 static `row-0..19` blocks in `view.uiml` because Kahlua only exposed `ui_set_text` / `ui_add_class` on pre-declared IDs. Milotic's Hydro core (`mtypes.add_node`, `mtypes.clear_children`) ALREADY exists — we just need to expose clean, bounded, namespace-local bindings to Kahlua (`user/milotic/runner_core.hydro`):

- **`ui.clear(parent_id)`** — removes all children of a container (`<list-box>`, `<grid>`, `<box>`) in O(1) arena reuse and marks dirty.
- **`ui.add(parent_id, spec_table)`** — creates a typed Spec 15 node (`tag`, `id`, `class`, `text`, `icon`, `size`, `checked`, `value`, `on_click`, `on_double_click`, `on_context_menu`) directly inside `parent_id` using the bounded node arena!
- **`ui.set_icon(node_id, icon_name)`** — updates an `<icon>` node's VEX icon name dynamically (needed for MIME icons & `.app` bundle icons!).
- **`ui.set_vector_from_bundle(node_id, bundle_path)`** — loads a `.app`'s own `icon.vex` from a read-only GFS bundle into a `<vector>` node!
- **`ui.set_disabled(node_id, bool)`** — toggles `:disabled` state cleanly (e.g. Back/Forward buttons at history bounds!).
- **`ui.set_tooltip(node_id, text)`** — attaches a hover tooltip string to any widget!

*(Zero changes to Spec 15's 24-tag / 26-property finite surface — uses the exact existing arena and node structs!)*

---

## 2. Rich Input Events & Direct-Manipulation Ergonomics

1. **Double-Click Detection (`on-double-click`):**
   - Track `(last_click_node, last_click_ns, last_click_x, last_click_y)` in `milotic.hydro`; two left-clicks on the same node within `400 ms` and `<= 4 pt` emit `EVENT_DOUBLE_CLICK` (unlocks double-click open in `Files.app`, double-click word select in `<text-field>`, double-click HeaderBar maximize!).
2. **Right-Click Context Menu Hook (`on-context-menu`):**
   - Secondary button (`button == 2`) press/release on any node emits `EVENT_CONTEXT_MENU` with `(node_id, x_pt, y_pt)` so apps open a crisp `ROLE_POPOVER` menu via `ui.show_menu(x, y, items)`!
3. **Keyboard Accelerators (`on-key`):**
   - Standard focus-independent window shortcuts (`Ctrl+T`, `Ctrl+W`, `Ctrl+F`, `Ctrl+L`, `Ctrl+S`, `Ctrl+Shift+N`, `F2`, `Delete`, `Enter`, `Esc`, `Up/Down/Left/Right`) delivered cleanly to Kahlua `on_key(key_name, mods)` when no text field consumes them.
4. **Full `<text-field>` & `<search-field>` Editing:**
   - Caret positioning (click + Left/Right/Home/End), selection range (`Shift+Arrows`, `Ctrl+A`, double-click word), Backspace/Delete, and clipboard integration (`Ctrl+C`, `Ctrl+X`, `Ctrl+V` via Porygon's focus-gated clipboard!).
5. **Interactive `ScrollView` & `SplitPane` Dragging:**
   - Render elementary thin overlay scrollbar thumb inside `<scroll-view>` when content height > viewport height; support both wheel scroll AND dragging the scrollbar thumb!
   - Support dragging the 4pt divider handle of `<split-pane>` live (automatically requesting `cursor-ew-resize` via `MSG_SET_CURSOR`!).
6. **Automatic CSS `cursor` Reporting:**
   - On `on_pointer_move`, Milotic reports the hovered node's resolved `cursor` style (or resize-edge cursor) to `milotic.asm`, which sends `MSG_SET_CURSOR` only when the cursor shape actually changes!

---

## 3. Clean Scoped Capabilities for Kahlua Apps (Zero Ambient Authority)

Strictly gated by the app's Slot 7 capability handle (approved from `app.toml`):
- **When `storage_folder` (`OBJ_DIR` on Slot 7) is granted (`Files.app`, `ImageViewer.app`):**
  - `fs.list(path)` — directory listing with `(name, is_dir, size, is_app)` (plus reads `app.toml` name for `*.app` bundles!).
  - `fs.mkdir(path)`, `fs.rename(old_path, new_path)`, `fs.delete(path)`, `fs.copy(src_path, dst_path)` — atomic CoW GFS transactions (`SYS_FS_TX_BEGIN/STAGE/COMMIT`).
  - `fs.volume_info()` — returns `(used_blocks, total_blocks, block_bytes)` for `Ruby HD` sidebar capacity bar!
- **When `app_launch` / `system_settings` (`ChannelEnd` on Slot 7) is granted (`Files.app`, `Settings.app`, `Onboarding.app`, `Monitor.app`):**
  - `shell.launch_app(path)` — sends `SHELL_LAUNCH_APP` cleanly through `emerald.exe`.
  - `shell.open_with(app_path, file_path)` — launches target app (e.g. `Code.app`) with an explicit attenuated file handle!
  - `shell.set_appearance(opts)` — updates Light/Dark, Aqua accent, scale, dock intellihide, Night Light, hot corners, or `onboarding_complete`!
  - `shell.notify(title, body, icon)` — posts a desktop notification to Wingull's notification bus!

---

## 4. Popover Menu & `MessageDialog` Helpers (`user/lib/milotic/overlays.hydro`)

- `ui.show_menu(x_pt, y_pt, items_table)` — opens a `ROLE_POPOVER` menu surface (or cleanly clamped overlay menu) with icons, shortcuts, separators, and click callbacks.
- `ui.show_dialog(spec_table)` — opens a centered elementary `MessageDialog` (`icon`, `title`, `body`, `cancel_label`, `confirm_label`, `destructive = true/false`, `on_confirm`).
- `ui.show_toast(message)` — already implemented; polish subtle rounded pill shadow & crisp typography.

---

## 5. Verification Gates

1. Extended `user/tests/milotic_host_test.asm` proves: dynamic `add`/`clear`/`set_icon`, double-click timing & distance threshold, right-click `EVENT_CONTEXT_MENU`, `<text-field>` selection + clipboard edit, `<scroll-view>` scrollbar geometry, `<split-pane>` drag resizing, and popover menu hit-testing.
2. Dual-arch `build/{x64,arm64}/milotic.exe` passes `check_gex_wx.py` (`0` RWX pages) and `kyogre check --contracts`.
3. Existing `Showcase.app`, `Settings.app`, `Files.app`, and `make test-emerald` stay 100% green throughout.
