# 14 — Emerald Desktop Architecture, Protocol v1, Milotic UI & `.app` Bundles

**Status:** Normative specification, v1.0  
**Scope:** Bare-metal graphical desktop, pure-CSD compositor (**Porygon**), client UI framework (**Milotic** — UIML + CSS + Kahlua), standalone shell (**Wingull** + **Pelipper**), and self-contained `.app` bundles.

---

## 1. Architectural Thesis & Refusal Ledger

Emerald rebuilds Ruby's desktop from first principles with **1:1 elementary / Pantheon visual craft**, **Apple HIG direct-manipulation ergonomics**, and **Ruby capability isolation**:

| Refused Legacy Cruft | Emerald Native Architecture |
| :--- | :--- |
| Monolithic compositor with baked-in apps & server-side widgets (`DRAW_OP_WIDGET`) | Pure-CSD **Porygon** compositor in Kyogre `.asm` + client-side **Milotic** framework in Hydro/Kahlua |
| Catch-all PID 1 desktop/settings/registry logic (systemd anti-pattern) | Razor-thin **`overseer.exe`** (PID 1) delegating desktop lifecycle to a separate **`emerald.exe`** session `Job` |
| Scattered `/usr/bin`, `/usr/share/icons`, `.desktop` registries, package managers | Self-contained **`.app` bundles** (`/Applications/<Name>.app`) — drag-and-drop install, uninstall, and Dock pinning |
| Full web browser DOM / HTML5 tag-soup / legacy CSS quirks | **UIML** (strict zero-quirks markup) + scoped **Flex/Grid CSS** (`border-box` only, zero floats/collapsing margins) |
| Cryptic C-style APIs, duplicated per-app asset copies, ambient FS/display access | Plain-English APIs, shared read-only `fonts.glyf` / `icons.vpk` `VmObj`s, explicit `app.toml` capability grants |
| Ad-hoc config syntaxes & INI files | **Human-readable TOML everywhere** (`boot.toml`, `app.toml`, `desktop.toml`, `network.toml`) via `std/toml.asm` |

---

## 2. Service Topology & Single Responsibility

```text
overseer.exe (PID 1, Kyogre .asm) — reads /boot.toml, opens raw hardware once
  ├── network.exe     (Job: NIC + RNG)           — userspace TCP/IP
  ├── shell.exe       (Job: console stream)      — interactive shell & Kahlua REPL
  └── emerald.exe     (Job: display + input + /Applications + /Settings) — desktop session
        ├── porygon.exe   (Kyogre .asm)          — compositor, WM, workspaces, tiling, shadows, Layer-Shell
        ├── wingull.exe   (Hydro + Milotic)      — top panel (dynamic transparency, Launcher, Calendar, Quick Settings)
        ├── pelipper.exe  (Hydro + Milotic)      — floating frosted dock, drag-drop pins, Workspace Switcher
        └── /Applications/*.app (Hydro or Kahlua+UIML) — Terminal.app, Files.app, Settings.app (Klink), Code.app, Showcase.app
```

- If `emerald.exe` crashes, `overseer.exe` and `network.exe` remain unaffected and `overseer` cleanly restarts the session.
- PID 1 `overseer` never parses `.app` bundles, desktop themes, or icon packs.

---

## 3. Language Stratum & Kyogre Ergonomics

1. **Sapphire Assembly (`.asm`) — Foundation (`sysv_x64` + `aapcs64`, 100% PIC, W^X `EXE1`):**
   - `user/overseer/overseer.asm`
   - `user/lib/gfx/`: `math.asm` (Q16.16 Retina + Q32.16 CORDIC), `color.asm` (12-bit linear-light sRGB LUT + Aqua accent ramps), `surface.asm` (clipped ARGB8888, 16× AA SDF rounded boxes, crisp 1px translucent borders, destination-anchored Retina blitter), `blur_shadow.asm` (separable backdrop blur & multi-layer elevation shadows), `font.asm` (`GLYF` outline + MTSDF + linear gamma), `user/vex/vector.asm` (VEX v1 parser + linear-light analytic rasterizer).
   - `user/lib/emerald/`: `protocol.asm` (frozen wire structs, 0 bytes emitted), `client.asm` (double-buffered RO-VMO surface pool, damage commit, event pump).
   - `user/emerald/porygon/`: compositor, WM, workspaces, tiling, Multitasking View, animations.
2. **Hydro (`.hydro` → portable `.asm`) — Framework & Hot-Path Services:**
   - `user/lib/milotic/`: UIML parser, scoped Flex/Grid CSS engine, retained Styled Box Tree, Pantheon standard components, drag-and-drop, and `milotic.exe` Kahlua host runner.
   - `emerald.exe`, `wingull.exe`, `pelipper.exe`, `Terminal.app`, `Code.app`.
3. **Kahlua (Lua 5.5) + UIML + CSS — General & Ergonomic `.app` Bundles:**
   - `Settings.app` (`Klink`), `Files.app`, `Showcase.app`, and user/third-party apps.

All assembly MUST use Kyogre's structured ergonomics (`do … end`, `frame save … locals(…)`, `let … @ abi.*`, `struct … layout=c`, `assert`, `contract`, `kyogre check --contracts`). No C-style abbreviations, no C-style module-name prefixing (`surface.draw_rounded_box` and `header:add_button(...)`, never `surface_draw_rounded_box` or `header_bar_add_button`), and no duplicated helpers.

---

## 4. Visual Identity (1:1 elementary/Pantheon) & Aqua-Named Accents

- **Chrome & Spacing:** CSD `HeaderBar` (close `×` on left, maximize/unmaximize on right, split `Paned` headers, `BackButton`), 6pt/12pt HIG rhythm, **end-to-end 12-bit linear-light true-color compositing** across `surface.asm`, `blur_shadow.asm`, `font.asm`, VEX v1, and Porygon (including `blur_backdrop_linear` frosted glass and linear-light RGB shadows), `padding-box` translucent 1px outer borders + 4-sided inner specular bevels / recessed inset rims, outer bottom catch-lights, AA rounded corners, multi-layer elevation shadows, `:backdrop` unfocused dimming.
- **Wingull (28pt Top Panel):** Transparent over wallpaper with drop-shadowed white labels/icons; transitions smoothly to solid `#000000` when any window is maximized on the active workspace.
- **Pelipper (Floating Dock):** Translucent frosted glass pill above the bottom edge, 1px highlight rim, full-color VEX icons, running indicator dots, tooltips, vertical divider + Multitasking View button, intellihide on overlap.
- **Typography:** **Inter** (Regular, Medium, SemiBold, Bold — SIL OFL 1.1) + **Roboto Mono**, compiled into `fonts.glyf`, rendered by Kyogre `FontService` with grayscale AA default on translucent chrome (optional 3× RGB LCD on opaque text surfaces) across live **Q16.16 Retina scaling** (`100% / 125% / 150% / 200% / 300%`).
- **Iconography:** Upstream **`elementary/icons`** compiled into VEX v1 external pack (`icons.vpk`, GPL-3.0 artwork data pack strictly separate from MIT `.exe` binaries), supporting both full-color icons and runtime-tinted monochrome symbolic icons.
- **Aqua-Named Accent Palette (5-Shade Light/Dark Contrast Ramps):**

| Name | `100` | `300` | `500` (Base) | `700` | `900` |
| :--- | :---: | :---: | :---: | :---: | :---: |
| **Blue** *(default)* | `#8CD5FF` | `#64BAFF` | `#3689E6` | `#0D52BF` | `#002E99` |
| **Purple** | `#E4C6FA` | `#CD9EF7` | `#A56DE2` | `#7239B3` | `#452981` |
| **Pink** | `#FE9AB8` | `#F4679D` | `#DE3E80` | `#BC245D` | `#910E38` |
| **Red** | `#FF8C82` | `#ED5353` | `#C6262E` | `#A10705` | `#7A0000` |
| **Orange** | `#FFC27D` | `#FFA154` | `#F37329` | `#CC3B02` | `#A62100` |
| **Yellow** | `#FFF394` | `#FFE16B` | `#F9C440` | `#D48E15` | `#AD5F00` |
| **Green** | `#D1FF82` | `#9BDB4D` | `#68B723` | `#3A9104` | `#206B00` |
| **Graphite** | `#95A3AB` | `#667885` | `#485A6C` | `#273445` | `#0E141F` |

---

## 5. `.app` Bundle Format & Handle ABI

Every application is a self-contained `.app` bundle under `/Applications/<Name>.app`:

```toml
# /Applications/Showcase.app/app.toml
name = "Showcase"
identifier = "ruby.showcase"
summary = "Milotic UI kit, UIML, CSS, and VEX showcase"
category = "Development"
runtime = "kahlua"          # "kahlua" (shared milotic.exe runner) or "exe" (native main.exe)
entry = "main.lua"
view = "view.uiml"
style = "style.css"
icon = "icon.vex"
permissions = []            # optional: "console_stream", "storage_folder", "system_settings"
```

### Process Isolation vs. Shared Runtime Code
- Every `.app` instance — including every Kahlua `.app` — MUST run in its **own independent `Proc`, `VmSpace`, `Job` memory/handle quota, Kahlua heap, and capability table**.
- For `runtime = "kahlua"`, `emerald.exe` spawns a fresh process from the **shared, immutable, sealed read-only `milotic.exe` executable `VmObj`** while passing only that app's own bundle and approved handles. Runtime code pages are shared cleanly in physical memory with **zero** shared failure domains, state, or capabilities.

### Standard Graphical App Handle Slots (Zero Ambient Authority)
- **Slot 0:** Self `Proc`
- **Slot 1:** Self `VmSpace`
- **Slot 2:** Self `Job`
- **Slot 3 (`H_APP_WINDOW`):** Private `ChannelEnd` to `porygon.exe`
- **Slot 4 (`H_APP_FONTS`):** Read-only `VmObj` of `fonts.glyf`
- **Slot 5 (`H_APP_ICONS`):** Read-only `VmObj` of `icons.vpk`
- **Slot 6 (`H_APP_BUNDLE`):** Read-only `VmObj` / `Dir` of the app's own `.app` bundle
- **Slot 7+:** Only explicit capabilities approved from `app.toml` (`console_stream`, `storage_folder`, `shell_control`, `system_settings`).

---

## 6. Emerald Protocol v1 Summary

Pure-CSD surface protocol (zero retained draw-list or server-widget opcodes; namespace-local plain-English names under `emerald` / `window` / `shell`):
- **Surface Roles:** `role.window` (toplevel CSD), `role.panel` (top/bottom/overlay layer with exclusive zone & backdrop blur), `role.popover` (anchored transient menu/popover/tooltip with pointer grab).
- **Client → Porygon (`window.*`):** `open`, `attach_buffers` (RO `VmObj` via `GRANT_MOVE`), `present_damage` (buffer slot + `config_serial` + up to 16 inline `DamageRect`s), `begin_move` (serial-validated), `begin_resize` (8-edge mask + serial), `request_state` (minimize / maximize / restore), `begin_drag` (drag-and-drop payload), `set_title`, `close`.
- **Porygon → Client (`event.*`):** `configured` (logical w/h, `scale_q16`, native backing w/h, theme, accent, states), `focus`, `pointer` (Q24.8 local coords + `press_serial`), `key` (HID + UTF-32 + modifiers), `drop` (coordinates + explicit capability handle), `frame_shown`, `buffer_released`, `close_requested`.
- **Privileged `shell` Channel (Wingull / Pelipper / Klink only):** window list snapshots, workspace switch, Multitasking View toggle, `has_maximized` flag, activate/minimize/close window, theme/accent/scale updates.

---

## 7. Milotic Framework (UIML + Scoped CSS + Kahlua)

The finite, authoritative UIML grammar, tag set, selector syntax, CSS property allowlist, layout semantics, and refusal ledger are frozen in **`docs/spec/15-milotic-uiml-and-css.md`** to prevent browser-engine feature creep.

- **UIML (`.uiml`):** Strict well-formed markup parsed in one linear pass into a bounded node arena.
- **Scoped CSS (`.css`):** Finite Flexbox/Grid + visual property allowlist over `border-box` boxes with `@color` semantic tokens and `:backdrop` / interaction states.
- **Kahlua Host (`milotic.exe`):** Runs each `.app`'s `main.lua` in its own isolated `Proc`/`Job` with fuel-metered callbacks, zero-copy strings, and namespace-local/method bindings (`view:find("theme")`, `node:set_text(...)`, `node:add_class(...)`, `win:show_toast(...)`).

---

## 8. Phased Delivery Roadmap

- **Phase 0:** Codify `AGENTS.md` + Specs 13 & 14; rename `supervisor` → `overseer` + `boot.toml`; drop Catalina stack, old UI kit, old assets, and legacy vector format; keep kernel & headless CI 100% green.
- **Phase 1:** Pure Kyogre `.asm` rendering foundation (`user/lib/gfx/`) including **VEX v1**, Inter + Roboto Mono `FontService`, upstream `elementary/icons` compiler (`VPK2`), and `pack` bundle tool.
- **Phase 2:** Pure Kyogre `.asm` Emerald Protocol v1 & **Porygon** compositor (VirtIO-GPU + OVMF UEFI GOP, workspaces, tiling, Multitasking View, live Retina scaling, CSD smoke suite).
- **Phase 3:** Hydro **Milotic** framework (UIML parser, Flex/Grid CSS engine, 1:1 elementary stylesheet, standard components, Kahlua runner) + **`Showcase.app`**.
- **Phase 4:** Standalone Hydro shell processes (**`wingull.exe`** & **`pelipper.exe`**) + **`emerald.exe`** session coordinator.
- **Phase 5:** Standalone core `.app` suite (**`Terminal.app`**, **`Settings.app`** / Klink, **`Files.app`**, **`Code.app`**) + drag-and-drop `.app` discovery in `overseer` → `emerald`.
- **Phase 6:** Full E2E verification, dual-arch (`x86_64` + `aarch64`) W^X `EXE1` proofs, and QMP `screendump` visual validation.
