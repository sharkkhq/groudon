# 15 — Milotic UIML & Scoped CSS Specification (v1)

**Status:** Normative specification, v1.0 (finite scope — anti-browser-creep gate)  
**Scope:** Declarative UI layout markup (**UIML**, `.uiml`) and scoped styling (**CSS**, `.css`) for **Milotic** (`user/lib/milotic/`).

---

## 1. Purpose & Anti-Browser-Creep Invariant

Milotic exists to build crisp, native-feeling desktop applications in Emerald — with **1:1 elementary/Pantheon defaults** and clean expressive freedom for bespoke layouts and custom CSDs — **without ever growing into a web browser engine**.

Any feature outside the finite tables in Sections 2–5 is **forbidden by default**. Adding a new tag, selector combinator, or CSS property requires an explicit amendment to this specification and a written justification against Section 7 (Refusal Ledger).

---

## 2. UIML (`.uiml`) — Finite Grammar & Rules

UIML is strict, UTF-8, well-formed element markup parsed in **one linear pass** into Milotic's fixed-budget node arena (zero backtracking, zero tag-soup recovery, zero SGML/DTD/XML namespaces).

```ebnf
document   = ws, element, ws, EOF ;
element    = "<", tag, { ws1, attr }, ws, "/>"
           | "<", tag, { ws1, attr }, ws, ">", { child }, "</", tag, ">" ;
child      = element | text_run ;      (* text_run allowed ONLY inside leaf text tags *)
attr       = ident, "=", "\"", attr_chars, "\"" ;
tag        = lower, { lower | digit | "-" } ;
ident      = lower, { lower | digit | "-" } ;
```

### Strict UIML Invariants
1. **No tag-soup recovery:** Unclosed tags, mismatched end tags, unquoted attributes, duplicate attributes, BOMs, or bare CR are immediate parse errors with line/column diagnostics.
2. **No mixed inline/block content:** Text content is permitted **only** inside designated text-bearing leaf tags (`<label>`, `<button>`, `<back-button>`, `<check-box>`, `<radio-button>`). Container elements accept child elements only.
3. **Entities limited to 5:** `&amp;`, `&lt;`, `&gt;`, `&quot;`, `&apos;`. No DTDs, CDATA, processing instructions, or arbitrary HTML named entities.
4. **Comments:** `<!-- … -->` (non-nested), stripped during tokenization.
5. **Event bindings:** Declarative plain-English event attributes (`on-click`, `on-change`, `on-toggle`, `on-input`, `on-submit`, `on-drop`, `on-close`) name a function registered by the app's Kahlua (`main.lua`) or Hydro controller. **No inline executable code in `.uiml` attributes.**

---

## 3. Finite UIML Tag Set (24 Tags Total)

Every tag has a single, unambiguous role. Unknown tags are parse errors.

### 3.1 Top-Level & Window Chrome (3)
| Tag | Role |
| :--- | :--- |
| `<window>` | Root CSD window (`title`, `width`, `height`, `min-width`, `min-height`, `resizable`, `frameless`) |
| `<header-bar>` | Pantheon CSD HeaderBar (`slot="start\|center\|end"`, close-left / maximize-right, drag-move & resize) |
| `<back-button>` | Pantheon pointed back-navigation button (`label`, `on-click`) |

### 3.2 Layout Containers (7)
| Tag | Role |
| :--- | :--- |
| `<box>` | Generic styled Flex container (default `display: flex`, `direction: column`) |
| `<grid>` | Explicit 2D Grid container (`columns`, `rows`, `gap`) |
| `<split-pane>` | Resizable two-child horizontal or vertical pane (supports split `<header-bar>`s) |
| `<stack>` | Single-visible-child view switcher (`active` child `id`) |
| `<scroll-view>` | Clipped scrollable viewport with overlay scrollbars |
| `<list-box>` | Vertical selectable row list (sidebars, settings rows, file lists) |
| `<overlay>` | Base child + floating overlay children (`<toast>`, badges) |

### 3.3 Interactive Controls (9)
| Tag | Role |
| :--- | :--- |
| `<button>` | Push, flat tool, suggested, destructive, or linked button (`icon`, `on-click`) |
| `<mode-buttons>` | Pantheon segmented control (`items`, `selected`, `on-change`) |
| `<switch>` | Elementary pill toggle switch (`checked`, `on-toggle`) |
| `<check-box>` | Checkbox (`checked`, `mixed`, `on-toggle`) |
| `<radio-button>` | Radio button (`group`, `checked`, `on-toggle`) |
| `<text-field>` | Single-line editable text entry (`value`, `placeholder`, `on-input`, `on-submit`) |
| `<search-field>` | Search entry with symbolic search/clear icons (`value`, `placeholder`, `on-input`) |
| `<slider>` | Continuous or stepped slider (`min`, `max`, `value`, `on-change`) |
| `<spin-button>` | Numeric stepper field (`min`, `max`, `step`, `value`, `on-change`) |

### 3.4 Display, Media & Transient Overlays (5)
| Tag | Role |
| :--- | :--- |
| `<label>` | Styled wrapped or single-line text leaf (rendered via `FontService`) |
| `<progress-bar>` | Determinate or indeterminate progress bar (`fraction`) |
| `<icon>` | System symbolic or full-color icon from `icons.vpk` (`name`, `size`) |
| `<vector>` | Direct VEX v1 artwork from the `.app` bundle (`src`, `width`, `height`) |
| `<canvas>` | Raw client pixel buffer / custom drawing hook (`width`, `height`) |

*(Transient `<popover>`, `<toast>`, and `<dialog>` surfaces are created either declaratively inside `<overlay>` or via Milotic API calls such as `win:show_popover(...)` / `win:show_toast(...)` / `win:show_dialog(...)`, backed by `role.popover` surfaces in Porygon.)*

---

## 4. Scoped CSS (`.css`) — Finite Selector & Token Grammar

Milotic loads `system.css` (1:1 elementary OS 8 Light/Dark + 8 Aqua-named 5-shade accent ramps) once at startup, optionally layered with an `.app`'s local `style.css`. Rules compile into a **flat, integer-indexed style table** at load time — zero runtime string matching per frame.

### 4.1 Semantic Tokens & 12-Bit Linear-Light True Color
```css
@color accent        #3689E6;
@color window-bg     #FAFAFA;
@color border-subtle rgba(0, 0, 0, 0.39); /* physical linear transmittance -> #C8C8C8 over #FAFAFA */
```
All Milotic fills, `padding-box` borders, 4-sided bevels, gradients, shadows, icons, and text composite in **12-bit linear light** (`IEC 61966-2-1`, `user/lib/gfx/color.asm`). Alpha values represent physical linear transmittance ($\alpha_{\text{lin}} = 1 - (1 - \alpha_{\text{sRGB}})^{2.2}$ for dark occluders) rather than gamma-warped sRGB opacity. Apps should always prefer built-in semantic tokens (`@window-bg`, `@view-bg`, `@sidebar-bg`, `@header-bg`, `@tab-well-bg`, `@tab-hover-bg`, `@border-subtle`, `@border-strong`, `@inner-highlight`, `@entry-inset-shadow`, `@catch-light`, `@hover-tint`, `@active-tint`, `@shadow-subtle`, `@shadow-elevated`, `@accent`, `@accent-strong` [opaque `SHADE_700` Light / `SHADE_300` Dark], `@accent-border`, `@accent-text`, `@accent-bg`, `@accent-focus`, `@accent-on-fill`, `@destructive-*`, `@warning-*`), which resolve dynamically against active Light/Dark mode and active Aqua accent (`Blue`, `Purple`, `Pink`, `Red`, `Orange`, `Yellow`, `Green`, `Graphite`).

### 4.2 Finite Selector Grammar
Only **single-compound** and **direct-child (`>`)** selectors are permitted:

```ebnf
selector = compound, [ ws, ">", ws, compound ] ;
compound = ( tag | "*" ), { ".", ident }, [ "#", ident ], { ":", state }
         | ".", ident, { ".", ident }, [ "#", ident ], { ":", state }
         | "#", ident, { ":", state } ;
state    = "hover" | "active" | "focus" | "checked" | "disabled" | "backdrop" | "first" | "last" ;
```

**Explicitly forbidden selectors:** descendant whitespace combinators (`a b`), sibling combinators (`+`, `~`), attribute selectors (`[attr=…]`), `:nth-child()`, `:not()`, `:has()`, `::before`/`::after` pseudo-elements, and `@media`/`@supports` rules.

---

## 5. Finite CSS Property Allowlist (26 Properties Total)

Every element uses **`box-sizing: border-box`** unconditionally. Coordinates and lengths are logical points (`pt`) or percentages (`%`) scaled by Porygon's Q16.16 Retina factor.

### 5.1 Layout Properties (12)
| Property | Allowed Values |
| :--- | :--- |
| `display` | `flex` \| `grid` \| `none` |
| `direction` | `row` \| `column` |
| `wrap` | `nowrap` \| `wrap` |
| `gap` | `<pt>` \| `<row-pt> <col-pt>` |
| `align` | `start` \| `center` \| `end` \| `stretch` |
| `justify` | `start` \| `center` \| `end` \| `between` \| `around` |
| `grow` | non-negative integer / fixed ratio (`0`..`16`) |
| `shrink` | `0` \| `1` |
| `grid-columns` | `repeat(<n>, 1fr)` \| explicit `<pt\|fr>` tracks (max 16) |
| `width`, `height` | `auto` \| `<pt>` \| `<pct>%` (plus `min-width`, `min-height`, `max-width`, `max-height`) |
| `padding`, `margin` | `1`..`4` `<pt>` values (margins NEVER collapse) |
| `overflow` | `visible` \| `clip` \| `scroll` |

### 5.2 Visual & Typography Properties (14)
| Property | Allowed Values |
| :--- | :--- |
| `background` | `none` \| `<color>` \| `linear-gradient(vertical\|horizontal, <color>, <color>)` |
| `color` | `<color>` \| `@token` |
| `border` | `none` \| `<pt> <color>` (optional per-side `border-top/bottom/left/right`) |
| `border-radius` | `1`..`4` `<pt>` values |
| `inner-highlight` | `none` \| `<pt> <color>` (Pantheon 4-sided specular bevel for bright colors or recessed inset rim for dark colors) |
| `shadow` | `none` \| `<dx> <dy> <blur> <color>` (up to 2 stacked linear-light layers; `blur=0pt` renders crisp offset catch-lights/bevels in full RGB) |
| `backdrop-blur` | `none` \| `<pt>` (layer/popover surfaces only) |
| `opacity` | `0.0`..`1.0` |
| `font-family` | `sans` (Inter) \| `mono` (Roboto Mono) |
| `font-size` | `<pt>` (`8`..`72`) |
| `font-weight` | `regular` (400) \| `medium` (500) \| `semibold` (600) \| `bold` (700) |
| `text-align` | `start` \| `center` \| `end` |
| `text-overflow` | `clip` \| `ellipsis` \| `wrap` |
| `cursor` | `default` \| `pointer` \| `text` \| `move` \| `resize-ew` \| `resize-ns` \| `resize-nwse` \| `resize-nesw` \| `grab` \| `grabbing` \| `crosshair` \| `copy` \| `not-allowed` \| `wait` \| `progress` \| `help` \| `alias` \| `cell` \| `context-menu` \| `no-drop` \| `all-scroll` \| `vertical-text` \| `zoom-in` \| `zoom-out` |

---

## 6. Bounded Resource Profile

Checked before allocation on every `.uiml` / `.css` load:

| Resource | Hard Maximum |
| :--- | ---: |
| `.uiml` source bytes / `.css` source bytes | `256 KiB` / `128 KiB` |
| Live nodes per window | `4,096` |
| Tree nesting depth | `32` |
| Compiled CSS rules per app | `1,024` |
| Classes per node | `8` |
| Layout passes per frame | `2` phases (`4` linear `O(N)` sweeps: horizontal `measure_w → assign_w`, then height-for-width `measure_h → arrange_h`; `O(1)` stack, zero iterative reflow loops) |

---

## 7. Explicit Refusal Ledger (What Milotic Will Never Become)

1. **No HTML5 compatibility or Web DOM:** No `innerHTML`, `document`, `window.location`, tag-soup recovery, `<script>`, `<iframe>`, `<form>` HTTP submission, or `<table>` layout.
2. **No CSS Box-Model Quirks:** No `content-box`, no collapsing margins, no floats/clearfix, no inline-vs-block flow interleaving, no `z-index` stacking-context trees, no CSS animations/keyframes engine (animations live in explicit bounded transitions only), no `@font-face` network loads, no `calc()` expression parser.
3. **No Ambient Resource Loading:** `.uiml` and `.css` can reference **only** system icon names (`icons.vpk`) and paths inside the app's own read-only `H_APP_BUNDLE`. Zero filesystem traversal and zero network URLs.
