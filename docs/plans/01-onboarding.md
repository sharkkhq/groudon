# Plan 01 — First-Run Onboarding (`Onboarding.app`)

**Target:** `user/apps/onboarding/` → `/apps/Onboarding.app` (`runtime = "kahlua"`, `permissions = ["system_settings"]`)  
**Visual Reference:** elementary OS 8 `io.elementary.onboarding`  
**Dependencies:** Plan 08 (Milotic dynamic polish & `<vector>` sizing), `emerald.exe` `/settings/desktop.toml` check.

---

## 1. Purpose & Trigger Lifecycle

On a fresh Ruby disk (or whenever `/settings/desktop.toml` is missing `onboarding_complete = true`), `emerald.exe` launches `Onboarding.app` centered above the desktop right after `Wingull` and `Pelipper` come online. Once completed (or skipped), `Onboarding.app` persists `onboarding_complete = true` along with the user's chosen style, Aqua accent, and Retina scale to `/settings/desktop.toml` via atomic GFS CoW commit so subsequent boots go straight to the desktop. Users can also re-launch `Onboarding.app` anytime from `Settings.app → System` or Wingull's Applications Menu.

---

## 2. Visual Geometry & elementary HIG Layout

- **Window:** Non-resizable centered CSD window (`640 × 500 pt`), flat borderless `HeaderBar` (`class="flat"`) with Close `×` on top-left and no Maximize button.
- **Body Structure (`<stack>`):**
  - Top/center hero area: crisp **64–96 pt VEX v1 artwork** (from `icons.vpk` or bundle-local `.vex` illustrations) + `title-1` Inter Bold heading + calm 2-line secondary copy (max 55 ch line length).
  - Interactive middle control block (when applicable).
  - Persistent bottom action bar (`padding: 16pt`, hairline top divider):
    - Left: `Skip All` (page 1) or `Previous` (pages 2–5) standard button.
    - Center: **5 pagination dots** (active dot uses active Aqua accent pill `14×6 pt`, inactive `6×6 pt` subtle grey).
    - Right: `Next` (pages 1–4) or **`Get Started`** (page 5) `.suggested` button.

---

## 3. Wizard Steps (5 Focused Pages)

1. **Page 1 — Welcome to Ruby OS**
   - Hero VEX emblem (`distributor-logo` / custom Emerald crest `.vex`).
   - Short plain-English introduction explaining the calm desktop: Wingull top bar, Pelipper dock, and self-contained `.app` bundles.
2. **Page 2 — Look & Style**
   - Two large clickable visual preview cards (**Default Light** vs. **Dark Style**) showing mini stylized desktop thumbnails — clicking applies live across the entire desktop immediately via `ui_set_appearance`!
   - Horizontal row of all **8 Aqua-named Accent Color circles** (`Blue`, `Purple`, `Pink`, `Red`, `Orange`, `Yellow`, `Green`, `Graphite`) with active white inner ring + live label readout.
3. **Page 3 — Display & Scale**
   - `preferences-desktop-display` VEX icon + live resolution readout from `ui_sys_info()`.
   - Live Q16.16 Retina scale selector (`100%`, `125%`, `150%`, `200%`) with sample crisp Inter text & vector icon preview that rescales live when clicked!
4. **Page 4 — Drag-and-Drop Apps & Storage**
   - Explains `.app` bundles (drop into `/apps/` to install, drag onto Pelipper to pin, strict least-privilege permissions).
   - Toggle switches: **Auto-hide Dock on maximize** (`dock_intellihide`) and **Show welcome tips** / **Remember open workspace**.
5. **Page 5 — You're All Set**
   - Checkmark / `emblem-ok-symbolic` accented medallion.
   - Quick-launch cards: *Open System Settings*, *Explore Showcase*, or **`Get Started`** (writes `onboarding_complete = true` to `/settings/desktop.toml` and closes cleanly).

---

## 4. Session Integration (`emerald.asm` & `session_core.hydro`)

- Extend `DesktopConfig` in `user/emerald/session/session_core.hydro` with `onboarding_complete: u32` (`onboarding_complete = true` in `/settings/desktop.toml`).
- Add `SHELL_COMPLETE_ONBOARDING` (or persist via `SHELL_SET_APPEARANCE` flags) so `Onboarding.app` commits completion cleanly through `emerald.exe` without needing direct GFS write rights (`permissions = ["system_settings"]` only!).
- Keep `test_emerald_e2e.py` deterministic by either seeding `onboarding_complete = true` for standard desktop tests and adding a dedicated onboarding first-run test pass verifying all 5 pages + persistence across a second boot!

---

## 5. Verification Gates

1. `python3 tools/mkapp.py user/apps/onboarding -o build/apps/Onboarding.app` passes strict UIML, CSS, VEX, and TOML validation.
2. Live QEMU first-boot test (blank `/settings/desktop.toml`): `Onboarding.app` auto-launches, switching to Dark + Green on Page 2 updates Wingull/Pelipper/wallpaper live, clicking `Get Started` writes `/settings/desktop.toml` (`onboarding_complete = true`), and a second boot skips Onboarding cleanly.
3. Visual `screendump` inspection of Pages 1, 2, 3, and 5 in both Light and Dark styles.
