# 13 — VEX v1: Native Vector Exchange Format

**Status:** Normative specification, v1.1 (backwards-compatible animation & metadata extension)  
**Scope:** Standalone static and declaratively animated vector graphics; authoritative text and optional binary encoding  
**Implementation:** Pure dual-arch Kyogre assembly (`user/vex/vector*.asm`, standalone `sharkkhq/vex` repo); Emerald / Milotic / Porygon are the primary targets

---

## 1. Purpose

VEX (Vector Exchange) describes ordered graphical operations rather than a document object model. It is intended for application icons, symbolic UI icons, animated cursors and status spinners, illustrations, interface graphics, diagrams, and scalable assets. A human can author a `.vex` file and a renderer can execute it directly; offline compilation to binary `.vexb` is optional, never a prerequisite for rendering.

The format prioritizes compact readable text, bounded resource usage, deterministic pure-integer numeric semantics, fast sequential decoding, and a shared CPU/GPU rendering model. It supports bounded declarative frame sequences and pure-integer parametric transforms (Section 13), while deliberately refusing application layout, interactive behavior, scripting, expression evaluators, networking, font shaping, or an arbitrary filter graph language.

The words MUST, MUST NOT, SHOULD, and MAY denote requirements, prohibitions, recommendations, and optional behavior respectively.

---

## 2. Representation and Execution Model

| Representation | Purpose |
| :--- | :--- |
| `.vex` | Authoritative UTF-8 text; directly renderable at runtime |
| `.vexb` | Optional deterministic binary encoding of identical logical operations |
| `.vpk` | Content-addressed packed asset archive (`VPK2`) for system icon distribution |
| `.svg` | External interchange format, imported offline subject to supported features |

Both text and binary MUST decode to the exact same logical operations. No graphical capability may require offline binary compilation. A renderer MAY retain decoded geometry, cache masks, or compile GPU work internally. No DOM, expression evaluator, CSS cascade, or external resource resolver is required.

Execution is sequential in painter order. A renderer validates operations as they arrive, and MUST NOT publish a partial image on failure. It MAY render into a staging surface before atomic publication. Reusable definitions are local, declared before use, and strictly acyclic.

---

## 3. Example

```text
vex 1
canvas 128 128

linear sky 0 0 0 128
    stop 0 #87CEEB
    stop 1 #2459A8
end

fill @sky
roundrect 0 0 128 128 24

fill #FFFFFF
circle 64 48 20

fill #284060
path
    move 20 108
    line 48 72
    line 64 90
    line 92 56
    line 108 108
    close
end
```

The canvas is transparent until painted. Coordinates increase rightward and downward. An exact target pixel size is supplied by the caller; by default the canvas is uniformly scaled to fit, centered, with transparent letterboxing. An explicit caller stretch mode MAY map axes independently. Clipping to the target bounds is mandatory.

Symbolic icon rendering MAY supply a single caller tint color (`tint_argb`), replacing `current` paint references (or applying symbolic foreground tinting) at render time without modifying the vector source.

---

## 4. Lexical Grammar

The source MUST be UTF-8, with ASCII syntax outside comments. A UTF-8 BOM is not permitted. LF and CRLF are accepted; bare CR is rejected. Spaces and tabs separate tokens. Each command occupies one logical line; blank lines and indentation are insignificant. `//` begins a comment through the end of the line, only at a token boundary. Colors use `#`, which is not a comment delimiter. Keywords are case-sensitive. No implicit line continuation or comma separators exist.

```ebnf
file       = blanks, "vex", space, "1", eol,
             blanks, "canvas", space, number, space, number, eol,
             { blank | statement }, EOF ;
identifier = letter, { letter | digit | "_" | "-" | "." } ;
reference  = "@", identifier ;
number     = [ "-" ], digit, { digit }, [ ".", digit, { digit } ] ;
color      = "#", hex, hex, hex, hex, hex, hex, [ hex, hex ] ;
space      = ( " " | TAB ), { " " | TAB } ;
eol        = LF | CRLF | EOF ;
```

Identifiers are ASCII and at most 63 bytes; names are case-sensitive. Numeric tokens have at most 10 integer digits and 6 fractional digits, with no leading plus, exponent, NaN, infinity, percentages, or units. Leading zeros and negative zero are accepted. Out-of-domain values MUST be rejected, never silently clamped. Hex colors are sRGB `#RRGGBB` or `#RRGGBBAA` (alpha last), with case-insensitive hex digits. A paint is a color, a gradient reference `@name`, `current` (for symbolic tinting), or `none`.

---

## 5. Numeric and Coordinate Model

The reference scalar representation is signed **Q32.16** stored in a signed 64-bit integer (48 significant bits); decimal conversion rounds to nearest, ties to even. Intermediate arithmetic MUST be sufficiently wide to prevent overflow (e.g., 128-bit integer products); overflow is an error. Unit intervals and colors are exact rational inputs before conversion. Angles use degrees, clockwise in y-down space. Rotation and ellipse calculations use pure-integer CORDIC or lookup tables; **zero runtime floating-point unit is required**.

The CTM maps local geometry into canvas coordinates. With column vectors, `matrix a b c d e f` denotes `(a*x + c*y + e, b*x + d*y + f)`. Transform operations postmultiply the CTM; the canvas-to-device mapping is applied after it. Geometry and stroke outlines are transformed together; stroke width is in local units. Singular transforms are rejected. Negative scale is permitted. Coordinates or bounds outside the permitted transformed range are rejected even when clipped.

---

## 6. Core Command Reference

Arguments are mandatory unless explicitly marked optional. A command without a block consumes one line. A block begins with its header and ends with an `end` line (except path closure, which is `close`). Geometry commands immediately paint using current fill then current stroke. The default state is black fill, no stroke, width 1, butt cap, miter join, miter limit 4, solid dash, nonzero winding, opacity 1, identity CTM, source-over, and full target clip.

| Command | Meaning |
| :--- | :--- |
| `fill PAINT` | Set fill paint (`#hex`, `@gradient`, `current`, or `none`) |
| `stroke PAINT` | Set stroke paint |
| `width N` | Positive stroke width |
| `cap butt\|round\|square` | Open contour endpoints |
| `join miter\|round\|bevel` | Stroke joins |
| `miter N` | Miter ratio, at least 1 |
| `dash none` or `dash OFFSET N N ...` | Even, positive dash lengths; offset wraps modulo sum |
| `winding nonzero\|evenodd` | Fill rule |
| `opacity N` | Per-paint alpha multiplier, `0` through `1` |
| `rect X Y W H` | Axis-aligned rectangle, positive dimensions |
| `roundrect X Y W H R` | Circular corner radius, `0` to half smaller dimension |
| `circle X Y R` | Center and positive radius |
| `ellipse X Y RX RY` | Center and positive radii |
| `polygon X Y X Y ...` | Closed polygon, at least three vertices |
| `path` … `end` | Path block (Section 6.1) |
| `translate X Y` | Append translation |
| `rotate DEGREES` | Append rotation about local origin |
| `scale X Y` | Append nonzero scale factors |
| `matrix A B C D E F` | Append affine transform |
| `push` / `pop` | Save/restore full drawing state |

`push` and `pop` MUST balance within each lexical drawing block. Miter joins exceeding the limit fall back to bevel. Dashes restart at each contour. Zero-length path segments have no stroke contribution except an isolated zero-length open contour with round or square cap, which draws a centered cap shape.

### 6.1. Path Commands

A path must begin with `move`; subsequent moves begin new contours. After `close`, a new contour requires `move`. Open contours close implicitly for filling only. The path has no side effects until its terminating `end`.

| Long | Short | Arguments |
| :--- | :--- | :--- |
| `move` | `M` | `X Y` |
| `line` | `L` | `X Y` |
| `quad` | `Q` | `CX CY X Y` |
| `cubic` | `C` | `C1X C1Y C2X C2Y X Y` |
| `arc` | `A` | `RX RY ROT LARGE SWEEP X Y` |
| `close` | `Z` | none |

Uppercase short commands accept repeated complete argument tuples on the same line, except `M` and `Z`. Lowercase `m l q c a` are relative variants (initial current point is `0,0`). Long commands are absolute and take one tuple. Arc flags are literal `0` or `1` with SVG endpoint elliptical arc semantics; identical endpoints contribute no segment; zero radius degenerates to a line; negative radius is invalid.

---

## 7. Paints

Gradients are declared once, before use, at document top level. Names are unique across all definitions. Stops are ordered nondecreasing, at least two, with first offset `0` and last offset `1`. Equal offsets form hard transitions; the last stop at an exact offset wins. Outside the domain, pad with endpoint colors. Gradient coordinates are local to the painted shape's CTM. Stops interpolate **premultiplied linear-light RGBA** by default; optional `space srgb` as the first line inside a gradient block selects interpolation in premultiplied encoded sRGB, converted to linear light before compositing.

```text
linear ocean 0 0 0 128
    stop 0 #1976D2
    stop 1 #001C48
end
radial glow 64 64 48
    stop 0 #FFFFFFFF
    stop 1 #FFFFFF00
end
conic wheel 64 64 0
    stop 0 #FF0000
    stop 0.5 #0000FF
    stop 1 #FF0000
end
```

---

## 8. Clipping, Layers, and Reuse

- `clip nonzero|evenodd` … `end` accepts path commands only, transforms at declaration, freezes in device space, and intersects the existing clip. `unclip` restores the immediately preceding clip and cannot cross a `push` or lexical block boundary.
- `layer X Y W H ALPHA` … `end` creates an isolated transparent surface bounded by the transformed rectangle, intersected with the target. Layer alpha multiplies the completed surface once. State changes do not escape the block.
- `define NAME` … `end` declares a top-level reusable drawing block; `draw @NAME` replays it with caller state and restores caller state afterward. Definitions may refer only to earlier definitions and gradients; recursion is forbidden.

---

## 9. Extended Static Profile (Effects & Embedded Rasters)

| Command | Semantics |
| :--- | :--- |
| `squircle X Y W H R` | Superelliptic rounded rectangle (`(abs(x)/R)^4 + (abs(y)/R)^4 = 1`) |
| `shadow DX DY R COLOR` | Persistent drop shadow (`shadow none` disables) |
| `blur R` | Persistent separable box blur (`blur 0` disables) |
| `blend MODE` | `source-over`, `multiply`, or `screen` |
| `mask X Y W H` … `content` … `end` | Alpha-mask block composited over content block |
| `image @NAME X Y W H` | Draw declared embedded PNG raster into local rectangle |
| `raster NAME png` … `end` | Embedded RFC 4648 base64 static PNG (validated before allocation) |

Blur uses a separable 2D box filter with integer device-pixel radius `ceil(R * s)` where `s` is the largest singular value of the local-to-device linear transform. Shadow translates unblurred combined shape alpha by the transformed `(DX, DY)`, filters with the same box kernel, tints by `COLOR`, and paints behind the shape.

---

## 10. Linear-Light Rendering Semantics

All compositing operates in **premultiplied linear-light RGBA** (sharing the 12-bit IEC 61966-2-1 sRGB ↔ linear LUT with `FontService` in `user/lib/gfx/color.asm`):

```text
A_out = A_src + A_dst * (1 - A_src)
C_out = C_src + C_dst * (1 - A_src)
```

Alpha, masks, and coverage remain strictly linear. Coverage uses exact analytic signed-area scanline rasterization with curve flattening deviation `<= 1/16` device pixel. Output converts unassociated linear RGB back to encoded sRGB (or hands premultiplied linear pixels directly to Porygon).

---

## 11. Resource Profile & Untrusted Input

Limits MUST be checked with overflow-safe arithmetic before allocation or dispatch:

| Resource | Baseline Maximum |
| :--- | ---: |
| Source bytes | 16 MiB |
| Logical line bytes | 1 MiB |
| Canvas width / height | 65,536 units each, positive |
| Absolute local / transformed coordinate | 1,048,576 units |
| Absolute CTM linear coefficient | 4,096 |
| Target dimension / pixels | 8,192 px per axis / 16,777,216 px |
| State, clip, layer, definition expansion depth | 32 combined |
| Named definitions (all types combined) | 4,096 |
| Gradient stops / Dash entries | 256 / 32 |
| Expanded drawing commands / path segments | 1,000,000 / 2,000,000 |
| Blur radius (after transform) | 128 device px |
| Cumulative decoded raster pixels | 16,777,216 |
| Live intermediate surface bytes / retained geometry | 128 MiB / 64 MiB |
| Raster work units per render | 268,435,456 |
| Animation frames per document (`MAX_FRAMES`) | 256 |
| Frame delay / `duration` range | 16 ms to 3,600,000 ms |
| Cumulative frame duration | 3,600,000 ms |
| Finite repeat count (`loop N`) | 1 to 10,000 |

No network access, external URIs, XML entities, scripting, recursive definitions, or runtime fonts. Malformed UTF-8, unknown opcodes, duplicate names, invalid references, unbalanced blocks, and out-of-range values MUST fail transactionally with line/column or binary-offset diagnostics and zero partial publication.

---

## 12. SVG Interchange Policy

SVG is strictly an offline interchange format (`user/vex/tools/svg_to_vex.py`), never a runtime dependency. Offline importers resolve SVG transforms/CSS into `.vex` / `.vexb`, preserve authored size variants and source licenses (e.g., upstream `elementary/icons` GPL-3.0 external data pack), and report unsupported SVG features explicitly rather than silently dropping visuals.

---

## 13. Animation & Cursor Metadata

All animation and metadata constructs are **100% backwards-compatible** with static VEX v1 documents. A static document contains no `frame` blocks and no `*_to` parametric commands, reports `frame_count = 1` and `total_duration_ms = 0`, and renders identically through `vector.render` and `vector.render_at(..., 0, FRAME_AUTO)`.

### 13.1. Top-Level Metadata Commands

Optional metadata declarations MAY appear at document top level (after `canvas W H` and before any drawing command or `frame` block). Metadata declarations MAY NOT appear inside `frame`, `layer`, `define`, `mask`, or `push`/`pop` blocks, and each metadata keyword MUST NOT be duplicated (`ERR_SYNTAX`).

| Command | Arguments & Domain | Semantics |
| :--- | :--- | :--- |
| `hotspot X Y` | Q32.16 canvas coordinates in `[-1048576, 1048576]` (default `0 0`) | Cursor/anchor hotspot in canvas coordinates; sets `DOC_FLAG_HAS_HOTSPOT`. |
| `loop MODE` | `infinite` (default), `once`, `pingpong`, or integer `1..10000` | Playback repeat policy (`LOOP_INFINITE=0`, `LOOP_ONCE=1`, `LOOP_PINGPONG=2`, `LOOP_COUNT=3`). |
| `duration MS` | Integer milliseconds in `[16, 3600000]` | Explicit cycle duration for continuous parametric `*_to` transforms. |

### 13.2. Discrete Frame Sequences (`frame DELAY_MS` … `end`)

```text
vex 1
canvas 24 24
hotspot 4 4
loop infinite

define ring
    stroke #3689E6
    width 2
    circle 12 12 8
end

frame 40
    draw @ring
    fill #3689E6
    circle 12 4 2
end

frame 40
    draw @ring
    fill #3689E6
    circle 20 12 2
end
```

- `frame DELAY_MS` … `end` is valid at document top level ONLY; nesting `frame` inside `frame`, `layer`, `define`, `mask`, `push`, or an open `clip` MUST fail (`ERR_SYNTAX` / `ERR_UNBALANCED`).
- `DELAY_MS` MUST be an integer in `[16, 3600000]` (`ERR_RANGE` if out of domain, `ERR_SYNTAX` if non-integer).
- A document MAY contain at most `MAX_FRAMES = 256` frames, and cumulative frame duration `sum(DELAY_MS)` MUST NOT exceed `3,600,000` ms (`ERR_LIMIT`).
- Top-level `define`, `linear`, `radial`, `conic`, `raster`, `hotspot`, `loop`, and `duration` declarations are shared across all frames.
- Each `frame` block starts with a fresh default `DrawState` (Section 6). All `push`/`pop` and `clip`/`unclip` pairs MUST balance within the frame (`ERR_UNBALANCED`).
- **Transactional Full-Document Validation:** `vector.validate`, `vector.render`, and `vector.render_at` MUST parse and validate **every** frame in the document while rasterizing only the selected target frame. A syntax, range, reference, or balance error in any non-active frame MUST fail the entire render transactionally with zero surface modification.

#### Discrete Frame Timing Resolution (`frame_at`)

For a document with `N >= 1` discrete frames having delays `d[0..N-1]` and total cycle `S = sum(d[i])`:

- **`LOOP_INFINITE`:** `t = time_ms % S`. Select frame `i` where `acc <= t < acc + d[i]`; `next_change_ms = (acc + d[i]) - t`, `finished = 0`.
- **`LOOP_ONCE`:** Equivalent to `LOOP_COUNT` with repeat count `R = 1`.
- **`LOOP_COUNT (R)`:** Total playback span `P = (u64)R * (u64)S`. If `time_ms >= P`, select final frame `N - 1` with `delay_ms = d[N - 1]`, `next_change_ms = 0xFFFFFFFF`, `finished = 1`. Otherwise resolve `t = time_ms % S` as in `LOOP_INFINITE` (`finished = 0`).
- **`LOOP_PINGPONG`:** Non-repeating bounce sequence `0, 1, ..., N-1, N-2, ..., 1` (so endpoints do not double-hold). For `N <= 2`, resolves identically to `LOOP_INFINITE`. For `N >= 3`, `period = S + sum(d[1..N-2])`, `t = time_ms % period`; if `t < S`, walk forward `0..N-1`, else walk reverse `N-2..1` using `t - S`; `next_change_ms` is the exact ms remaining in the active frame, `finished = 0`.

For documents with 0 `frame` blocks: `frame_index = 0`, `delay_ms = 0`, `next_change_ms = 0xFFFFFFFF`, and `finished = 1` for static documents (or for continuous-only documents when `LOOP_ONCE` / `LOOP_COUNT` has reached `time_ms >= R * dur`).

### 13.3. Pure-Integer Continuous Parametric Transforms (`*_to`)

Continuous parametric transforms evaluate linearly using normalized integer phase `phase_q16 ∈ [0, 65536]` derived from `time_ms`, effective cycle duration `dur` (explicit `duration MS` if present, else sum of frame delays if `> 0`, else `1000` ms), and `loop` mode:

- **`LOOP_INFINITE`:** `t = time_ms % dur`, `phase_q16 = (t << 16) / dur`
- **`LOOP_ONCE`:** `t = min(time_ms, dur)`, `phase_q16 = (t << 16) / dur`
- **`LOOP_PINGPONG`:** `period = 2 * dur`, `t = time_ms % period`, `t' = (t <= dur) ? t : (period - t)`, `phase_q16 = (t' << 16) / dur`
- **`LOOP_COUNT (R)`:** if `time_ms >= (u64)R * (u64)dur` then `phase_q16 = 65536`, else `t = time_ms % dur`, `phase_q16 = (t << 16) / dur`

Interpolation uses exact signed integer Q32.16 arithmetic (zero FPU/SIMD):

```text
lerp(v0, v1, phase_q16) = v0 + (((v1 - v0) * phase_q16 + 32768) >>> 16)
```

| Command | Semantics |
| :--- | :--- |
| `rotate_to DEG0 DEG1` | Appends `rotate lerp(DEG0, DEG1, phase_q16)` to the CTM. |
| `translate_to X0 Y0 X1 Y1` | Appends `translate lerp(X0, X1, phase_q16) lerp(Y0, Y1, phase_q16)` to the CTM. |
| `scale_to SX0 SY0 SX1 SY1` | Appends `scale lerp(SX0, SX1, phase_q16) lerp(SY0, SY1, phase_q16)`. All four endpoints (`SX0`, `SY0`, `SX1`, `SY1`) MUST be nonzero with `|s| <= 4096` (`ERR_RANGE`), AND the post-lerp scale factors MUST also be nonzero with `|s| <= 4096` (`ERR_RANGE`, catching zero-crossings such as `-1` to `1` at `phase_q16 = 32768`). |
| `opacity_to A0 A1` | Sets `opacity` to `lerp(A0, A1, phase_q16)`; both `A0` and `A1` MUST lie in `[0, 1]` (`ERR_RANGE`). |

When `time_ms = 0` (including legacy `vector.render`), `phase_q16 = 0` and every `*_to` command evaluates to its exact start parameter. When both `frame` blocks and `duration` are present, `DocumentInfo.total_duration_ms` reports the sum of frame delays while `*_to` transforms use the explicit `duration` cycle.

### 13.4. Native Runtime API (`user/vex/vector.asm`)

All existing ABI structs (`PackEntry`, `Diagnostic`, `RenderSpec`) and routines (`pack_find`, `validate`, `render`) remain 100% binary-compatible. Animation-aware callers use:

- **`DocumentInfo` (48 B, align 8):** `canvas_w_q16: i64`, `canvas_h_q16: i64`, `hotspot_x_q16: i64`, `hotspot_y_q16: i64`, `frame_count: u32`, `total_duration_ms: u32`, `loop_mode: u16`, `loop_count: u16`, `flags: u32` (`DOC_FLAG_HAS_HOTSPOT=1`, `DOC_FLAG_ANIM_FRAMES=2`, `DOC_FLAG_ANIM_CONTINUOUS=4`).
- **`FrameTiming` (16 B, align 4):** `frame_index: u32`, `delay_ms: u32`, `next_change_ms: u32`, `finished: u32`.
- **`inspect(spec: *const RenderSpec, out_info: *DocumentInfo) -> err: u64`:** Extracts document metadata. For uncompressed sources `spec.scratch_ptr` may be `0`; when `RENDER_DEFLATE` is set in `spec.flags`, callers MUST provide at least `DEFLATE_SCRATCH_BYTES (8192) + raw_len` bytes (plus 8-byte alignment headroom, minimum `8192 + 64` bytes) in `spec.scratch_ptr/scratch_len`.
- **`frame_at(spec: *const RenderSpec, time_ms: u32, out_timing: *FrameTiming) -> err: u64`:** Resolves active frame index and exact tickless wake delta `next_change_ms` for `time_ms` (same `RENDER_DEFLATE` scratch requirement as `inspect`).
- **`render_at(surface: *BlitSurface, spec: *const RenderSpec, time_ms: u32, frame_idx: u32) -> err: u64`:** Renders transactionally at `time_ms`, selecting frame automatically when `frame_idx == FRAME_AUTO (0xFFFFFFFF)` or explicitly when `0 <= frame_idx < frame_count` (`ERR_RANGE` otherwise). Legacy `render(surface, spec)` delegates directly to `render_at(surface, spec, 0, FRAME_AUTO)`.
