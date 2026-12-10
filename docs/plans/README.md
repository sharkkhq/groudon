# Emerald Feature & Polish Plans — 1:1 elementary OS 8 Parity

With the clean-break vertical slice of **Emerald** (`overseer`, `emerald`, `porygon`, `milotic`, `wingull`, `pelipper`, `Terminal.app`, `Code.app`, `Files.app`, `Settings.app`, `Showcase.app`, **VEX v1** with 100% of `elementary/icons`, and **Inter + Roboto Mono** `FontService`) live and verified on both VirtIO-GPU and OVMF UEFI GOP, this directory holds **8 individual, thorough engineering plans** covering every remaining feature and visual/interaction detail needed for true 1:1 elementary OS 8 parity.

Every plan strictly obeys **`AGENTS.md`** and **Specs 13–15**:
- Kyogre `.asm` for foundational layers (`user/lib/gfx/`, `user/lib/emerald/`, `user/emerald/porygon/`).
- Hydro for Milotic framework, shell services (`emerald`, `wingull`, `pelipper`), and hot-path apps (`Terminal.app`, `Code.app`).
- Kahlua (Lua 5.5) + UIML + scoped CSS for general `.app` bundles (each running in its own isolated `Proc`/`Job` over shared RO `milotic.exe`).
- Human-readable TOML for all config; self-contained `.app` bundles with drag-and-drop; Aqua-named 5-shade accent palette; plain-English namespace-local APIs with zero duplication.

---

## Plan Index & Execution Waves

| Plan | File | Owner Layer | Depends On | Swarm Wave |
| :---: | :--- | :--- | :---: | :---: |
| **08** | [Milotic Ergonomics, Dynamic Tree, Menus & Clipboard](08-milotic-ergonomics.md) | Hydro (`user/lib/milotic/`, `user/milotic/`) | — | **Wave A** |
| **06** | [Porygon WM Polish, Animations, 24 VEX Cursors & Drag-Drop](06-porygon-wm-polish.md) | Kyogre `.asm` (`user/emerald/porygon/`, `user/lib/emerald/`) | — | **Wave A** |
| **02** | [Wingull Full Indicator Dropdowns, Dynamic Launcher & Notifications](02-wingull-dropdowns-and-menus.md) | Hydro (`user/emerald/wingull/`, `session/`) | 06 (popovers) | **Wave A/B** |
| **03** | [Systemwide Context Menus, Dock Tooltips, Clipboard & Native Dialogs](03-context-menus-popovers-and-dialogs.md) | Kyogre `.asm` + Hydro (`porygon`, `pelipper`, `milotic`) | 06, 08 | **Wave B** |
| **01** | [First-Run Onboarding (`Onboarding.app`)](01-onboarding.md) | Kahlua + UIML + CSS (`user/apps/onboarding/`) | 08 | **Wave B** |
| **04** | [Genuine Elementary `Files.app` (Breadcrumbs, 3 Views, Tabs, GFS Ops)](04-files-app.md) | Kahlua + UIML + CSS (`user/apps/files/`) | 03, 08 | **Wave C** |
| **05** | [Genuine Elementary `Settings.app` (`Klink` Full Plug Suite)](05-klink-settings.md) | Kahlua + UIML + CSS (`user/apps/klink/`) | 02, 06, 08 | **Wave C** |
| **07** | [`Terminal.app`, `Code.app` Polish & Core Micro-Apps](07-terminal-and-code-polish.md) | Hydro + Kahlua (`terminal`, `code`, `calculator`, `monitor`, `viewer`) | 03, 08 | **Wave C** |

---

## Recommended Swarm Strategy

1. **Wave A (Foundation Unblockers — parallel, disjoint):** Execute **Plan 08** (Milotic dynamic nodes, double-click/right-click, text selection, cursors, popovers) + **Plan 06** (Porygon animations, 24 VEX dynamic cursors, Alt+Tab, snap ghosts, drag-and-drop, clipboard channel, `ROLE_POPOVER` screen clamping) + **Plan 02** (Wingull Calendar dropdown, Network dropdown, Notifications/DND dropdown, dynamic `/apps/*.app` Launcher with Grid/Category views).
2. **Wave B (Systemwide Polish & First-Run — parallel, disjoint):** Execute **Plan 03** (Desktop/HeaderBar/Dock context menus, Pelipper hover tooltips, HIG `MessageDialog` + File Chooser) + **Plan 01** (`Onboarding.app` first-run wizard wired into `desktop.toml`).
3. **Wave C (Flagship Applications — parallel, disjoint):** Execute **Plan 04** (`Files.app` overhaul) + **Plan 05** (`Settings.app` / Klink full 8-plug overhaul) + **Plan 07** (`Terminal.app` tabs/scrollback/selection, `Code.app` multi-tab/find-replace/live-VEX preview, plus `Calculator.app`, `Monitor.app`, `ImageViewer.app`).
