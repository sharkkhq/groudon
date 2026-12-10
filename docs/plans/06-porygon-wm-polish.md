# Plan 06 — Porygon WM Polish, Smooth Animations, 24 VEX Cursors & Drag-and-Drop

**Target:** `user/lib/emerald/protocol.asm`, `user/lib/emerald/client.asm`, `user/emerald/porygon/*.asm` (100% pure dual-arch Kyogre `.asm`!)  
**Visual Reference:** elementary OS 8 `gala` window manager & compositor  
**Dependencies:** None — foundational Kyogre `.asm` Wave A task!

---

## 1. Current State & Target Polish

`porygon.exe` already passes `210/210` dual-arch contracts and `9/9` live QEMU E2E scenarios. This plan adds the signature visual smoothness, cursor fidelity, keyboard workflows, and drag-and-drop transport that make elementary's Gala feel effortless:

---

## 2. Dynamic VEX Vector Cursors (All 24 Hard-Forked Cursors!)

We already have all 24 scalable elementary cursors in `assets/emerald/icons/src/color/cursor-*.vex` (`default`, `pointer`, `text`, `move`, `ew-resize`, `ns-resize`, `nwse-resize`, `nesw-resize`, `grab`, `grabbing`, `crosshair`, `not-allowed`, `wait`, `copy`, `alias`, etc.)!
- **Protocol v1 addition:** `MSG_SET_CURSOR` (`Header`, `aux = CURSOR_*` enum `0..15`).
- **Porygon implementation (`compose.asm`):**
  - Pre-renders or lazily caches up to 8 active cursor sprites from `core_icons.vpk` / `icons.vpk` at current `scale_q16` (invalidated automatically on scale change!), with exact hotspot `(hx, hy)` per cursor kind (e.g. `(0,0)` for arrow, `(12,12)` for text I-beam & resize arrows).
  - Switches cursor automatically during interactive move (`cursor-grabbing`), 8-edge resize (`ew`/`ns`/`nwse`/`nesw-resize`), drag-and-drop (`cursor-copy` / `cursor-not-allowed`), or client-requested cursor (`MSG_SET_CURSOR`).

---

## 3. Smooth Monotonic-Clock Animations (Zero Idle CPU!)

- **Animation Engine (`user/emerald/porygon/anim.asm`, pure Kyogre `.asm`):**
  - Fixed pool of `16` active `AnimTrack` slots (`target_slot`, `prop`, `start_val`, `end_val`, `start_ns`, `duration_ns`, `ease_out_cubic` pure-integer Q16 curve).
  - Arms a **16 ms `SYS_PORT_TIMER` (`KEY_ANIM_TIMER`) ONLY while `active_anim_count > 0`** — guarantees strict 0% idle CPU when still!
  - Smoothly animates:
    1. **Window Open:** subtle scale `0.94 → 1.0` + alpha `0 → 255` over `140 ms`.
    2. **Window Minimize / Restore:** slide toward Pelipper dock over `160 ms`.
    3. **Workspace Switch (`Super+Left/Right`):** horizontal slide `±screen_w → 0` over `180 ms`.
    4. **Multitasking View (`Super+S`):** smooth zoom into/out of overview grid (`180 ms`).
    5. **Wingull Opacity Crossfade:** smooth `160 ms` transition between transparent and opaque `#000000` on maximize/unmaximize.
    6. **Pelipper Intellihide Slide:** smooth vertical slide out/in (`160 ms`) + bottom-edge pressure reveal when pointer hits `y >= scr_h - 2`!

---

## 4. Gala Window Management Features

1. **Visual Edge-Snap / Tile Preview Ghost:**
   - While dragging a window via `MSG_BEGIN_MOVE`, moving pointer near the left edge (`x <= 8`), right edge (`x >= scr_w - 8`), or top edge (`y <= work_y + 6`) displays a translucent **Aqua-accented rounded snap-preview rectangle** (`surface.draw_bordered_box`) showing the exact target half-tile or maximized frame; releasing commits the snap cleanly!
2. **`Alt+Tab` / `Super+Tab` Window Switcher Overlay:**
   - Holding `Alt` + pressing `Tab` displays a centered frosted-glass switcher pill (`effects.blur_box_separable` + `surface.draw_bordered_box`) showing running window tiles with Aqua focus highlight + titles; releasing `Alt` activates & raises the selected window!
3. **Configurable Hot Corners & Global Shortcuts:**
   - Default bottom-left corner `(x <= 4, y >= scr_h - 4)` triggers Multitasking View (with 250 ms cooldown); configurable via `SHELL_SET_HOT_CORNERS` from `Settings.app`.
   - `Super+1..9`: focuses or launches pinned dock app `1..9` (forwarded to Pelipper/Emerald).
   - `Super+Up`: toggle maximize; `Super+Down`: restore/minimize; `Alt+F4`: `EVENT_CLOSE_REQUESTED`; `Ctrl+Alt+T`: launch `Terminal.app`!
4. **Night Light Warmth Filter:**
   - `SHELL_SET_NIGHT_LIGHT(strength_0_100)`: applies an ultra-fast integer per-channel blue/green warmth curve during final scanout compose (or LUT table) with zero extra memory!

---

## 5. Full `ROLE_POPOVER`, `ROLE_DIALOG`, Clipboard & Inter-Process Drag-and-Drop

1. **`ROLE_POPOVER` Screen Clamping & Grab:** Anchors relative to `parent_id`, automatically flips/clamps inside `[0..scr_w, 0..scr_h)`, dismisses on outside click or `Esc`.
2. **`ROLE_DIALOG` Modal Scrim:** Centers dialog over `parent_id`, draws subtle translucent dark scrim over parent window, routes input strictly to dialog until closed.
3. **Focus-Gated Clipboard (`MSG_CLIPBOARD_SET` / `MSG_CLIPBOARD_GET` → `EVENT_CLIPBOARD_DATA`):** Bounded 64 KiB buffer in Porygon; rejects unfocused clients cleanly!
4. **True Drag-and-Drop (`MSG_BEGIN_DRAG` → `EVENT_DROP`):**
   - Strictly serial-validated against live `press_serial` (just like `MSG_BEGIN_MOVE`!).
   - Accepts optional payload bytes (e.g. `"/apps/Showcase.app"`) + optional attenuated RO file/bundle handle; renders subtle drag badge under `cursor-copy`; on release over another surface, delivers `EVENT_DROP` with surface-local Q24.8 coords + payload/handle!

---

## 6. Verification Gates

1. `kyogre check --no-simd --emit gex --target sysv_x64,aapcs64 --contracts user/emerald/porygon/porygon.asm` — 100% contracts PROVEN on both architectures!
2. Dual-arch W^X `GEX1` (`build/{x64,arm64}/porygon.exe`) passes `check_gex_wx.py`.
3. Extended `tools/ci/test_porygon_e2e.py` proves: dynamic cursor switching (`cursor-ew-resize` on resize), snap-preview ghost + edge-tile commit, `Alt+Tab` switcher overlay, focus-gated clipboard (focused succeeds, unfocused rejected!), `ROLE_POPOVER` screen clamping, and `MSG_BEGIN_DRAG` → `EVENT_DROP` handoff between two isolated clients!
