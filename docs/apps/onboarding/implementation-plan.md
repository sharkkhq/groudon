# Onboarding (`Welcome`) — Idiomatic Ruby / Emerald Implementation Plan

**Target Bundle:** `user/apps/onboarding/` (`/apps/Onboarding.app`, display name `Welcome`, id `ruby.onboarding`)  
**Runtime Stack:** Shared immutable `milotic.exe` (UIML + Scoped CSS v1 + Kahlua Lua 5.5) in an isolated `Proc` / `VmSpace` / `Job`, reading shared RO `fonts.glyf` and `icons.vpk`, with `permissions = ["system_settings"]`  
**Authoritative References:**
- `docs/apps/onboarding/functionality-spec.md`
- `docs/apps/onboarding/design-spec.md`
- `docs/spec/15-milotic-uiml-and-css.md` (finite 24-tag UIML / 26-property CSS v1 contract)
- `AGENTS.md`

---

## 1. Executive Summary & Architectural Alignment

The existing `user/apps/onboarding/` bundle already integrates cleanly with Emerald's live desktop stack (`ui_sys_info`, `ui_set_appearance`, `ui_set_prefs`, `ui_launch_app`, `on_appearance_changed`, `on_prefs_changed`, and `/settings/desktop.toml` via `session_core.hydro`).

This plan specifies a **delta-focused upgrade** that brings Onboarding up to the visual craft and UX ergonomics of `design-spec.md` and `functionality-spec.md` while keeping **100% E2E determinism** in `tools/ci/test_emerald_e2e.py` (Check 0 & Check 9) and strict compliance with Spec 15 (zero browser creep, zero new UIML tags, zero unsupported CSS properties).

### High-Impact Upgrades Over Both Current Code and Upstream elementary OS 8
1. **Centered Hero Proportions & Flat `36pt` Chrome:** Tighten the flat borderless CSD HeaderBar to `36pt` (close-left only, no title/maximize chrome), standardize feature hero icons to `64pt`, keep copy to calm 2-line blocks, and upgrade the completion hero to an **`80pt` celebratory Green medallion** (`#9BDB4D` → `#68B723`).
2. **Tactile Light/Dark Miniature Desktop Cards & `24pt` Aqua Swatches with True Outer Ring:** Add rich 5-layer miniature desktop scenes inside the Light/Dark cards (`2pt` active Aqua outline) and upgrade the 8 swatches to calibrated **`24pt` circular discs** inside `32pt` ring frames (`2pt` outer selection ring + `2pt` gap) — while preserving the exact `40pt` horizontal pitch used by E2E Check 0.
3. **System-Wide Yellow (`#F9C440`) Dark-Ink Contrast (`#2B1F00`):** Fix the real contrast defect in Milotic (`css.hydro`, `system.css`, `render.hydro`) so selecting Aqua **Yellow** switches `.suggested` button text, checked `CheckBox` checkmarks, checked `RadioButton` dots, swatch inner dots, and Light-mode active outlines/pagination pills to WCAG-compliant dark ink (`#2B1F00` / `#C98800`) instead of unreadable white-on-yellow.
4. **Forgiving `Skip All`, `18×6pt` Pagination Pill & Complete Keyboard Arbitration:** `Skip All` persists completion and jumps smoothly to `Ready to Go` (with stack-aware `Previous` back to Page 1), pagination upgrades to `18×6pt` active pill vs `6×6pt` dots, and `on_key` arbitrates `Alt+Left`, `Alt+Right`, `Left`/`Right`, `Backspace`, `Enter`, and `Esc` (defer-without-completing on Pages 1–4 vs complete-and-close on Page 5).
5. **Actionable `Ready to Go` Page 5:** Combine elementary OS 8's **3-row Settings discovery card** (Applications menu/search, Wingull Quick Settings, secondary-click wallpaper) with Emerald's direct **quick-launch cards** (`Open System Settings` → `/apps/Settings.app`, `Explore Showcase` → `/apps/Showcase.app`).

---

## 2. Delta Audit: Current Implementation vs. Target Upgrade

| Area | Current State (`user/apps/onboarding/` + Milotic) | Target Delta (This Wave) | Files Touched |
| :--- | :--- | :--- | :--- |
| **Window Size** | `640×500`, `resizable="false"` (`onb_x0=264, onb_y0=182` on `1024×768`) | **Keep `640×500`, `resizable="false"`** so all Porygon placement & E2E Check 0 click targets remain 100% deterministic (§3). | `view.uiml` (unchanged size) |
| **HeaderBar** | `<header-bar class="flat">` inherits `42pt` height from `system.css` | Override `header-bar.flat { height: 36pt; min-height: 36pt; }` locally (close-left only via `resizable="false"`, empty center box suppresses title). | `style.css` |
| **Hero Artwork** | Page 1: `84pt` `icon.vex`; Pages 3–4: `56pt` icons; Page 5: `72pt` `@accent` circle | Page 1: **`64pt`** `icon.vex`; Pages 3–4: **`64pt`** icons; Page 5: **`80pt`** celebratory Green medallion (`#9BDB4D` → `#68B723`, white `38pt` checkmark). | `view.uiml`, `style.css` |
| **Page 2 Style Cards** | Light/Dark cards (`210pt` wide, `gap: 20pt`), simple single-window thumb | Enrich thumb with subtle background window + foreground window + top-right indicator/popover hint + frosted Pelipper dock; `2pt @accent` active outline (`#C98800` Light Yellow override). | `view.uiml`, `style.css`, `main.lua` |
| **Page 2 Aqua Swatches** | `28pt` flat discs (`gap: 12pt`, pitch `40pt`) with `2pt @text-primary` border directly on disc | **`24pt` circular discs** with calibrated `300→500` vertical Aqua gradients inside `32pt` `.swatch-ring` wrappers (`2pt` gap + `2pt` active outer ring, `gap: 8pt` → **identical `40pt` pitch**!). | `view.uiml`, `style.css`, `main.lua` |
| **Yellow (`idx == 5`) Dark-Ink Contrast** | Swatch dot `#262626` on Page 2 only; **`button.suggested` (`system.css:249`), `CheckBox` (`render.hydro:970`), and `RadioButton` (`render.hydro:1038`) hardcode `#FFFFFF`!** | Add `@accent-on-fill` (`TOK_ACCENT_ON_FILL`) in `css.hydro` (`#2B1F00` on `ACCENT_YELLOW`, `#FFFFFF` otherwise); wire `button.suggested` in `system.css`; fix `CheckBox` & `RadioButton` foreground in `render.hydro`; use `#2B1F00` swatch dot & `#C98800` Light pill/outline in Onboarding. | `user/lib/milotic/css.hydro`, `user/lib/milotic/render.hydro`, `assets/emerald/styles/system.css`, `style.css`, `main.lua` |
| **Page 4 Live Toggles** | `sw-dock` (Pelipper Auto-hide) & `sw-night` (Night Light) already live-bound via `ui_set_prefs` & `on_prefs_changed` | Keep live bidirectional binding; refine card rhythm, crisp `1pt` divider, and `64pt` hero icon; guard redundant writes on no-op syncs. | `view.uiml`, `style.css`, `main.lua` |
| **Page 5 Ready to Go** | Title `"You're All Set"`, 2-line copy, 2 quick-launch buttons; **missing 3-row Settings discovery card** | Rename to **`"Ready to Go"`**, `80pt` Green medallion, add **3-row Settings discovery card** (`view-grid-symbolic`, `preferences-system-symbolic`, `input-mouse-symbolic`), keep **2 quick-launch cards** (`Settings.app`, `Showcase.app`). | `view.uiml`, `style.css` |
| **Bottom Action Bar & Pagination** | `62pt` bar, `dot-active` `16×6pt`, `Skip All` closes immediately | `60pt` bar (`padding: 0pt 18pt`), symmetric `min-width: 108pt` buttons (`min-height: 34pt`), **`18×6pt`** active pill vs **`6×6pt`** dots (`gap: 6pt`), Yellow Light pill `#C98800`. | `style.css`, `main.lua` |
| **`Skip All` Behavior** | Immediately sets `onboarding_done=1` and calls `ui_close()` | Sets `onboarding_done=1` via `ui_set_prefs(-1, -1, -1, 1, -1, -1)` and **jumps smoothly to Page 5 (`Ready to Go`)** with `skipped_from_p1 = true` so `Previous` returns cleanly to Page 1 (forgiving undo). | `main.lua` |
| **Keyboard Arbitration** | `on_key` handles only `right`, `left`, `enter` (ignores `mods` and `escape`) | Arbitrate `Alt+Right` / `Alt+Left` (MOD_ALT=`8`), `Right` / `Left` (no mods), `Backspace`, `Enter`, and `Escape` (`Esc` on Page 5 completes & closes; `Esc` on Pages 1–4 defers & closes without setting `onboarding_done=1`). | `main.lua` |

---

## 3. E2E Determinism & Exact Coordinate Contract (`tools/ci/test_emerald_e2e.py`)

`tools/ci/test_emerald_e2e.py` Check 0 boots a fresh GFS disk at `1024×768` (`work_y = 28`, `dock_clearance = 76`), waits for `Welcome` (`640×500`, `surface_id = 4`, cascade `((4-1)&3)*24 = 72`), and clicks exact window-relative offsets from **`onb_x0 = 264, onb_y0 = 182`** (derived in `user/emerald/porygon/porygon.asm:1367-1398`).

### Strategy: Preserve `640×500` and Keep Every Check 0 Click Dead-Center
By keeping `width="640" height="500"` and maintaining the vertical/horizontal geometry below, **zero changes to `test_emerald_e2e.py` are required** and Check 0 + Check 9 remain 100% deterministic:

| Check 0 Action (`test_emerald_e2e.py`) | Window-Local Click `(x, y)` | Upgraded Target Element & Exact Bounding Box (`640×500`) | Margin to Edge |
| :--- | :---: | :--- | :---: |
| Page 1 → Page 2 (`send_keys(["right"])`) | Key `"right"` (`mods=0`) | `on_key("right", 0)` advances `page-1` → `page-2` | N/A |
| Page 2 Dark style card (line 280) | `(435, 225)` | `#card-dark`: `x = 330..540` (w=`210pt`), `y ≈ 164..310` (h=`146pt`) | `±105pt` X, `≥61pt` Y |
| Page 2 Green accent swatch `idx=6` (line 286) | `(420, 345)` | `#swatch-ring-6` (`32×32pt`, pitch `40pt`, row `x = 164..476`): `x = 404..436`, `y ≈ 326..358` | `±16pt` X, `≥13pt` Y |
| Page 2 Light style card restore (line 298) | `(205, 225)` | `#card-light`: `x = 100..310` (w=`210pt`), `y ≈ 164..310` (h=`146pt`) | `±105pt` X, `≥61pt` Y |
| Page 2 Blue accent swatch `idx=0` (line 303) | `(180, 345)` | `#swatch-ring-0` (`32×32pt`, pitch `40pt`): `x = 164..196`, `y ≈ 326..358` | `±16pt` X, `≥13pt` Y |
| Pages 2→3, 3→4, 4→5 `Next` (lines 309, 317, 325) | `(584, 469)` | `#btn-next` inside `.action-bar` (`y = 440..500`, center `470`): `x = 514..622`, `y = 453..487` | `≥38pt` X, `±16pt` Y |
| Page 5 `Get Started` (line 334) | `(568, 469)` | `#btn-finish` inside `.action-bar`: `x = 514..622`, `y = 453..487` | `≥54pt` X, `±16pt` Y |

**Page 2 Vertical Budget Proof (`y = 36..440`, cavity = `404pt`):**
- Title-1 (`29pt`) + `6pt` gap + Subtitle (`19pt`) = `54pt`
- Gap `14pt` + Style Cards (`104pt` thumb + `8pt` gap + `16pt` label + `18pt` pad = `146pt`) = `160pt`
- Gap `16pt` + Swatch Ring Row (`32pt`) + `6pt` gap + Accent Readout (`16pt`) = `70pt`
- Total Page 2 stack = `284pt` → vertically centered in `36..440` starts at `y = 96pt`:
  - Cards occupy `y = 164..310` (**contains `y = 225`**)
  - Swatch rings occupy `y = 326..358` (**contains `y = 345`**)
- *Coordinate-drift rule:* Do **not** add a `64pt` icon above Page 2's heading without shifting Check 0's `y = 345` swatch clicks down by `+28pt`. Page 2's dual miniature desktop cards serve as the visual hero directly (preserving both optical balance and zero E2E drift).

**Check 9 Persistence Invariant (`test_emerald_e2e.py:508-549`):**
- Clicking `Get Started` invokes `ui_set_prefs(night_light, -1, dock_intellihide, 1, -1, -1)` → `SHELL_SET_PREFS` → `session_core.hydro` persists `onboarding_complete = true` to `/settings/desktop.toml`. Second boot verifies `Onboarding.app` does **not** re-launch.

---

## 4. Concrete File-by-File Implementation Plan

### Step 1 — Milotic Core Yellow-Accent Dark-Ink Contrast (Global Fix)
Fixing Yellow contrast in Milotic rather than hacking around it in Lua keeps Onboarding idiomatic and upgrades every Emerald app (`Settings.app`, `Files.app`, `Showcase.app`, `Onboarding.app`) simultaneously.

1. **`user/lib/milotic/css.hydro`:**
   - Add semantic token constant `const TOK_ACCENT_ON_FILL: u8 = 41`.
   - In `lookup_builtin_token` (`b0 == 'a'`): recognize `"accent-on-fill"` (len `14`) → `TOK_ACCENT_ON_FILL`.
   - In `resolve_builtin_token`:
     ```hydro
     elseif tok_id == TOK_ACCENT_ON_FILL then
         if accent == (color.ACCENT_YELLOW as u32) then
             return 0xFF2B1F00
         end
         return 0xFFFFFFFF
     ```
2. **`assets/emerald/styles/system.css`:**
   - Declare `@color accent-on-fill #FFFFFF;` in the semantic token header.
   - Update `button.suggested`, `button.suggested:hover`, and `button.suggested:active` (lines `247–266`) from `color: #FFFFFF;` to **`color: @accent-on-fill;`**.
3. **`user/lib/milotic/render.hydro`:**
   - In `Tag.CheckBox` (line `970`): compute foreground checkmark tint:
     ```hydro
     local mark_rgb: u32 = 0xFFFFFFFF
     if tree.accent == (color.ACCENT_YELLOW as u32) then
         mark_rgb = 0xFF2B1F00
     end
     local mark_c: u32 = apply_opacity(mark_rgb, op)
     ```
   - In `Tag.RadioButton` (line `1038`): apply the same luminance-adaptive `mark_rgb` (`0xFF2B1F00` for `ACCENT_YELLOW`, `0xFFFFFFFF` otherwise) to `dot.fill_top` / `dot.fill_bottom`.
4. **Regenerate Hydro `.asm` outputs:**
   - Run `hydroc` on modified `user/lib/milotic/{css,render}.hydro` (matching repo build rules) so `css.asm` and `render.asm` stay in sync for both `x86_64` and `aarch64`.

---

### Step 2 — `user/apps/onboarding/view.uiml` Structural Delta
Keep `<window title="Welcome" width="640" height="500" resizable="false">` and `<header-bar class="flat"><box slot="center"/></header-bar>`. Strictly use Spec 15's 24 tags:

1. **Page 1 (`id="page-1"` — Welcome):**
   - Resize `<vector src="icon.vex" width="64" height="64"/>` (down from `84×84` for calmer hero balance).
   - Keep `<label class="title-1 centered">Welcome to Ruby OS</label>` + calm 2-line `.copy-block`.
   - Keep the 3-column `.feature-row` (`Wingull`, `Pelipper`, `.app Bundles`) sized cleanly inside `512pt` (`3 × 156pt + 2 × 12pt = 492pt`).

2. **Page 2 (`id="page-2"` — Choose Your Look):**
   - Heading `"Choose Your Look"` + single calm subtitle `"Pick a light or dark appearance and an Aqua accent color."`
   - Upgrade `.thumb-light` & `.thumb-dark` miniature desktop cards (`#card-light`, `#card-dark`) with richer 5-layer proportional fidelity using pure `<box>` geometry:
     - Top bar (`.thumb-bar`), miniature background-depth window + foreground window with CSD header bar & accent pill (`.thumb-win`), subtle top-right quick-settings popover indicator (`.thumb-pop`), and floating frosted Pelipper dock (`.thumb-dock`).
   - Wrap each of the 8 circular Aqua swatches (`0..7`) in an outer ring container (`#swatch-ring-0`..`#swatch-ring-7`, class `swatch-ring clickable`, `on-click="on_accent_N"`, `tooltip="<Name>"`) containing the `24pt` `.swatch` disc (`#accent-0`..`#accent-7`) and centered `8pt` `.swatch-dot` (`#accent-dot-0`..`#accent-dot-7`, with `swatch-dot-dark` on `#accent-dot-5` for Yellow).
     - Putting `on-click` on `.swatch-ring` expands the pointer hit target cleanly to `32×32pt` while rendering a crisp `2pt` outer ring separated from the `24pt` disc by a `2pt` window-background gap!

3. **Page 3 (`id="page-3"` — Display & Scale):**
   - Upgrade `<icon name="preferences-desktop-display" size="64"/>`.
   - Keep heading `"Display & Scale"`, `#sys-readout` subtitle, `#scale-0..3` (`100%`, `125%`, `150%`, `200%`) buttons, and `.preview-card` with live `#scale-preview-lbl` & `#scale-badge`.

4. **Page 4 (`id="page-4"` — Apps & Ergonomics):**
   - Upgrade `<icon name="system-software-install" size="64"/>`.
   - Keep calm 2-line copy about drag-and-drop `/apps/*.app` bundles and isolated Jobs.
   - Keep `.prefs-card` with live `#sw-dock` (`Auto-hide Dock on Overlap` / Pelipper intellihide) and `#sw-night` (`Night Light`), plus dynamic captions `#dock-pref-desc` and `#night-pref-desc`.

5. **Page 5 (`id="page-5"` — Ready to Go):**
   - Upgrade `#done-medallion` to `80×80pt` celebratory green medallion containing `<icon name="object-select-symbolic" size="38"/>`.
   - Heading: `<label class="title-1 centered">Ready to Go</label>`.
   - Concise subtitle: `<label class="subtitle centered">Preferences saved to /settings/desktop.toml. Revisit them anytime in System Settings:</label>`.
   - **Add 3-row Settings discovery card (`.discovery-card`):** using verified `icons.vpk` icons (`assets/emerald/icons/src/symbolic/`):
     1. `<icon name="view-grid-symbolic" size="16"/>` — `"From the Applications menu or by searching for settings"`
     2. `<icon name="preferences-system-symbolic" size="16"/>` — `"From Quick Settings in the top Wingull bar"`
     3. `<icon name="input-mouse-symbolic" size="16"/>` — `"By secondary-clicking anywhere on the desktop wallpaper"`
   - **Keep 2 quick-launch cards/buttons (`.quick-row`):**
     - `#btn-launch-settings` (`icon="preferences-system-symbolic"`, `"Open System Settings"`) → launches `/apps/Settings.app` & closes Onboarding.
     - `#btn-launch-showcase` (`icon="view-grid-symbolic"`, `"Explore Showcase"`) → launches `/apps/Showcase.app` & closes Onboarding.
   - *Page 5 vertical budget check (`404pt` cavity):* `80pt` medallion + `10pt` gap + `29pt` title + `4pt` + `19pt` subtitle + `12pt` gap + `114pt` 3-row discovery card (`3 × 34pt` rows + `2 × 1pt` hairlines + `10pt` pad) + `12pt` gap + `36pt` quick-launch row = **`316pt` total** → comfortably centered inside `404pt` with `44pt` top/bottom breathing room and zero clipping!

6. **Persistent Bottom Action Bar (`.action-bar`):**
   - Left (`.bar-side-left`): `#btn-skip` (`Skip All`) / `#btn-prev` (`Previous`, initially `hidden`).
   - Center (`.dot-row`): `#dot-1`..`#dot-5` clickable pagination indicators.
   - Right (`.bar-side-right`): `#btn-next` (`.suggested`, `Next`) / `#btn-finish` (`.suggested hidden`, `Get Started`).

---

### Step 3 — `user/apps/onboarding/style.css` Visual Polish Delta
All rules strictly obey Spec 15 §4–§5 (single-compound or `>` selectors, 26 allowed properties, `pt` units):

- **Flat `36pt` HeaderBar:**
  ```css
  header-bar.flat {
      height: 36pt;
      min-height: 36pt;
  }
  ```
- **Wizard Page Rhythm:** `padding: 10pt 36pt 14pt 36pt; gap: 12pt;` (`page-5` uses `gap: 10pt;` via `.wizard-page-finish` to keep the 80pt medallion + discovery card + quick-launch row crisp and balanced).
- **Style Cards (`2pt` Active Aqua Outline + Yellow Light Contrast):**
  - `.style-card-active { border: 2pt @accent; }`
  - `.style-card-active-yellow { border: 2pt #C98800; }` (guarantees `>= 3.1:1` non-text contrast on `#FAFAFA` Light surface when Yellow is selected).
  - Enhanced miniature desktop card layers (`.thumb-windows-row`, `.thumb-win`, `.thumb-pop`, `.thumb-dock`) staying within `186×104pt`.
- **Calibrated `24pt` Circular Aqua Swatches + `32pt` Outer Selection Ring:**
  - `.swatch-row { gap: 8pt; justify: center; align: center; }` (`8 × 32 + 7 × 8 = 312pt`, exact `40pt` pitch!).
  - `.swatch-ring { width: 32pt; height: 32pt; padding: 2pt; border-radius: 16pt; border: 2pt transparent; align: center; justify: center; }`
  - `.swatch-ring:hover { border: 2pt @border-subtle; }`
  - `.swatch-ring-active { border: 2pt @accent; }`
  - `.swatch-ring-active-yellow { border: 2pt #C98800; }`
  - `.swatch { width: 24pt; height: 24pt; border-radius: 12pt; border: 1pt rgba(0, 0, 0, 0.28); inner-highlight: 1pt rgba(255, 255, 255, 0.38); }`
  - Calibrated vertical gradients (`300 → 500` from `user/lib/gfx/color.asm:117-124`):
    - Blue `#64BAFF → #3689E6`, Purple `#CD9EF7 → #A56DE2`, Pink `#F4679D → #DE3E80`, Red `#ED5353 → #C6262E`, Orange `#FFA154 → #F37329`, Yellow `#FFE16B → #F9C440`, Green `#9BDB4D → #68B723`, Graphite `#667885 → #485A6C`.
  - `.swatch-dot { width: 8pt; height: 8pt; border-radius: 4pt; background: #FFFFFF; }`
  - `.swatch-dot-dark { background: #2B1F00; }` (`9.4:1` contrast on Yellow `#F9C440`!).
- **`80pt` Celebratory Green Completion Medallion (Page 5):**
  ```css
  .done-medallion {
      display: flex;
      align: center;
      justify: center;
      width: 80pt;
      height: 80pt;
      border-radius: 40pt;
      background: linear-gradient(vertical, #9BDB4D, #68B723);
      color: #FFFFFF;
      border: 1pt rgba(32, 107, 0, 0.50);
      inner-highlight: 1pt rgba(255, 255, 255, 0.45);
      shadow: 0pt 4pt 14pt rgba(104, 183, 35, 0.30), 0pt 2pt 4pt @shadow-subtle;
  }
  ```
- **3-Row Settings Discovery Card (Page 5):**
  - `.discovery-card { width: 460pt; background: @view-bg; border: 1pt @border-subtle; border-radius: 8pt; inner-highlight: 1pt @inner-highlight; shadow: 0pt 1pt 2pt @shadow-subtle; }`
  - `.discovery-row { display: flex; direction: row; align: center; padding: 8pt 14pt; gap: 12pt; }`
  - `.discovery-divider { height: 1pt; background: @border-subtle; }`
- **Persistent `60pt` Bottom Action Bar & `18×6pt` Active Pill:**
  - `.action-bar { height: 60pt; min-height: 60pt; padding: 0pt 18pt; border-top: 1pt @border-subtle; background: @window-bg; }`
  - `.bar-side-left`, `.bar-side-right`: `min-width: 112pt;`
  - `.action-btn { min-width: 104pt; min-height: 34pt; border-radius: 6pt; }`
  - `.dot-row { gap: 6pt; justify: center; align: center; }`
  - `.dot { width: 6pt; height: 6pt; border-radius: 3pt; background: @border-strong; }`
  - `.dot-active { width: 18pt; height: 6pt; border-radius: 3pt; background: @accent; }`
  - `.dot-active-yellow { background: #C98800; }`

---

### Step 4 — `user/apps/onboarding/main.lua` Controller & Keyboard Arbitration Delta
Keep the controller lean, deterministic, and free of redundant IPC writes:

1. **Forgiving `Skip All` + Back-Stack Semantics:**
   - Maintain `local skipped_from_p1 = false`.
   - `on_skip_all()`:
     ```lua
     ui_set_prefs(-1, -1, -1, 1, -1, -1)  -- persist onboarding_complete = true immediately
     skipped_from_p1 = true
     goto_page(TOTAL_PAGES)               -- jump smoothly to Ready to Go (Page 5)
     ```
   - `on_prev()`:
     - If `current_page == TOTAL_PAGES and skipped_from_p1`, clear `skipped_from_p1 = false` and `goto_page(1)`.
     - Otherwise `goto_page(current_page - 1)`.
   - Any direct forward step (`on_next`, `on_dot_N`) clears `skipped_from_p1 = false`.

2. **Luminance-Adaptive Yellow Helpers:**
   - Add `local function is_light_yellow() return current_theme == 0 and current_accent == 5 end`.
   - Call `refresh_yellow_overrides()` from both `apply_theme_ui`, `apply_accent_ui`, and `update_chrome()`:
     - Toggles `.style-card-active-yellow` on the active style card (`card-light` / `card-dark`).
     - Toggles `.swatch-ring-active` / `.swatch-ring-active-yellow` on `swatch-ring-0..7`.
     - Toggles `.dot-active-yellow` on the currently active pagination pill `dot-1..5`.
     - Remove the old `done-medallion-dark` toggle since Page 5 now uses the dedicated celebratory Green medallion.

3. **Conflict-Free Keyboard Arbitration (`on_key(key, mods)`):**
   - Match Milotic's `MOD_*` bitmask (`user/lib/milotic/milotic.hydro:35-38`): `MOD_SHIFT = 1`, `MOD_CTRL = 4`, `MOD_ALT = 8`, `MOD_SUPER = 16`.
   - Use `local alt = ((mods or 0) & 8) ~= 0` and `local no_mods = ((mods or 0) & 28) == 0` (no Ctrl/Alt/Super):
     - **`Alt+Right`** → `if current_page < TOTAL_PAGES then on_next() end`
     - **`Alt+Left`** → `if current_page > 1 then on_prev() end`
     - **`Backspace`** (`no_mods`) → `if current_page > 1 then on_prev() end`
     - **`Right`** (`no_mods`) → `if current_page < TOTAL_PAGES then on_next() end` *(no-op on Page 5 so repeated Right taps never close unexpectedly; preserves Check 0 Page 1 → Page 2 step!)*
     - **`Left`** (`no_mods`) → `if current_page > 1 then on_prev() end`
     - **`Enter`** (`no_mods`) → `if current_page < TOTAL_PAGES then on_next() else finish_onboarding() end`
     - **`Escape`** (`key == "escape"`) → on Page 5 call `finish_onboarding()` (persists + closes); on Pages 1–4 call `ui_close()` **without** setting `onboarding_done = 1` (defers wizard cleanly while keeping any live theme/scale/dock/night-light toggles already made).

4. **Radio / Toggle Write Guard (Zero Feedback Loops):**
   - In `select_theme(t)`, `select_accent(idx)`, `select_scale(idx)`: return early if the requested value already matches `current_theme` / `current_accent` / `current_scale_idx` (prevents redundant `SHELL_SET_APPEARANCE` IPC and write loops on external `on_appearance_changed` broadcasts).
   - Keep `on_appearance_changed` and `on_prefs_changed` updating UI state only (never emitting writes back to Emerald).

5. **Manifest (`user/apps/onboarding/app.toml`):**
   - **No changes required:** `permissions = ["system_settings"]` already grants live appearance/prefs persistence and `ui_launch_app("/apps/Settings.app")` / `ui_launch_app("/apps/Showcase.app")`.

---

### Step 5 — Explicit Phase 2 Deferrals (Out of Scope for Immediate Wave)
Keeping these cleanly separated prevents scope creep and preserves kernel/session simplicity:
- **Per-Screen `[onboarding] viewed = [...]` Ledger & "What's New" Mode:** Requires adding a string-array key to `user/emerald/session/session_core.hydro` and exposing it to `runner_core.hydro` (while keeping `onboarding_complete` backward-compatible with Check 9).
- **3rd Style Card (`Sunset to Sunrise`):** Defer until Porygon/Emerald supports scheduled solar Light/Dark switching (when added, update Check 0's Page 2 card X-coordinates to 3-column centers).
- **Conditional `guest` / `early-access` / `housekeeping` / `updates` Steps:** Defer until Ruby ships guest sessions, build-channel metadata, housekeeping retention policy, or OTA update service.

---

## 5. Step 6 — Concrete Validation Checklist

Run every check below before declaring the wave complete (never claim green without running real commands):

### A. Build, Static Gates & Spec 15 Compliance
- [ ] Regenerate `user/lib/milotic/{css,render}.asm` with `hydroc` after editing `css.hydro` / `render.hydro`.
- [ ] Run `make check` — verify Kyogre contract checks (`sysv_x64,aapcs64`) and kernel `G0`–`G5` gates (`<= 30,000 LOC`, `stack_max <= 12 KiB`, `--no-simd`, `0` RWX pages, acyclic `L0`–`L5` DAG) pass cleanly.
- [ ] Run `make all` (both **`x86_64`** and **`aarch64`**) — verify clean builds of `milotic.exe`, `Onboarding.app` GFS packaging, and full bootable images with zero UIML/CSS parse errors.
- [ ] Confirm `user/apps/onboarding/{view.uiml,style.css}` uses strictly Spec 15 v1 tags, single-compound/`>` selectors, and allowlisted properties.

### B. Automated QEMU E2E Verification (`tools/ci/test_emerald_e2e.py`)
- [ ] Run `tools/ci/test_emerald_e2e.py` (with screenshot capture enabled) and verify **Check 0** passes end-to-end:
  - Auto-launches `Welcome` (`640×500`) on fresh GFS boot.
  - `Right` key steps Page 1 → Page 2 (`00a_onboarding_p1.png`, `00b_onboarding_p2_light.png`).
  - Clicking Dark style card `(onb_x0+435, onb_y0+225)` emits `[porygon] appearance theme=1`.
  - Clicking Green swatch `(onb_x0+420, onb_y0+345)` emits `[porygon] appearance theme=1 accent=6` (`00c_onboarding_p2_dark.png`).
  - Restoring Light `(onb_x0+205, onb_y0+225)` + Blue `(onb_x0+180, onb_y0+345)` emits `theme=0 accent=0`.
  - Clicking `Next` `(onb_x0+584, onb_y0+469)` steps cleanly through Pages 3, 4, 5 (`00d_onboarding_p3.png`..`00f_onboarding_p5.png`).
  - Clicking `Get Started` `(onb_x0+568, onb_y0+469)` emits `[porygon] prefs ...` and `[porygon] closed Welcome`.
- [ ] Verify **Check 9** passes: rebooting with the same GFS disk skips `Onboarding.app` (`onboarding_complete = true` persisted in `/settings/desktop.toml`).

### C. Visual Inspection & Interactive Acceptance Matrix
- [ ] **Chrome & Layout:** Verify `36pt` flat HeaderBar (close-left only, no maximize/title, draggable), fixed `640×500` footprint with zero layout jump between Pages 1–5, and `60pt` persistent footer with `18×6pt` active pill vs `6×6pt` dots.
- [ ] **Hero & Copy:** Verify `64pt` hero icons on Pages 1, 3, 4, calm 2-line copy, and `80pt` celebratory Green medallion (`#9BDB4D` → `#68B723`, crisp white check) on Page 5 (`Ready to Go`).
- [ ] **Page 2 Cards & Swatches:** Verify miniature Light/Dark desktop previews have `2pt` active Aqua outline, 8 × `24pt` circular Aqua swatches show crisp `2pt` outer ring + `2pt` gap, and live theme/accent updates apply across Onboarding, Wingull, Pelipper, and Porygon immediately.
- [ ] **Yellow (`#F9C440`) Contrast Audit (Light & Dark):** Select Aqua **Yellow** and visually confirm:
  - Swatch inner dot is `#2B1F00` (not white).
  - `Next` / `Get Started` `.suggested` button text is `#2B1F00` (readable, `>= 9:1` contrast).
  - Checked `CheckBox` / `RadioButton` (verified in Showcase/Klink) render `#2B1F00` marks.
  - Light-mode active style card outline, swatch outer ring, and `18×6pt` pagination pill switch to `#C98800` (`>= 3:1` against `#FAFAFA`).
- [ ] **Page 3 & Page 4 Live Controls:** Verify live Q16.16 display scaling (`100%`–`200%`), live Night Light warmth tint in Porygon, live Pelipper Dock Auto-hide toggle, and bidirectional sync when Night Light is toggled externally from Wingull Quick Settings (`on_prefs_changed`).
- [ ] **Page 5 Discovery & Handoff:** Verify all 3 Settings discovery rows (`view-grid-symbolic`, `preferences-system-symbolic`, `input-mouse-symbolic`) render crisply with no vertical clipping; verify `Open System Settings` and `Explore Showcase` launch their respective `.app` bundles in isolated processes and close Onboarding cleanly.
- [ ] **Navigation & Keyboard Arbitration:**
  - `Skip All` on Page 1 persists `onboarding_complete = true` and jumps to Page 5; clicking `Previous` from Page 5 returns to Page 1.
  - `Alt+Right` / `Alt+Left`, `Right` / `Left`, `Backspace`, and `Enter` step cleanly (`Right` is a no-op on Page 5; `Enter` completes on Page 5).
  - `Esc` on Page 2 closes without setting `onboarding_complete = true`; `Esc` on Page 5 persists & closes cleanly.
  - Clicking pagination dots `1..5` jumps directly to the selected step.
- [ ] **Submodule Hygiene (`AGENTS.md §6`):** Commit & push modified submodules (`user/lib/milotic`, `user/apps/onboarding`, etc.) first, then commit & push updated submodule pointers + `assets/emerald/styles/system.css` in the root repo.
