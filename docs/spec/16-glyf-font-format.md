# 16 — GLYF: Clean, Portable Font Container Specification

**Status:** Normative specification (external name: **GLYF**, file extension `.glyf`, wire header revision `2`)  
**Scope:** Portable, auditable, bounds-checked font container for static single-face and multi-face font packs, with pure-integer rasterization and native Kyogre converters (`sharkkhq/glyf` mounted at `user/glyf/`)  
**Runtime Engine:** Pure dual-arch Kyogre assembly (`user/lib/gfx/font.asm`)  
**Converters & Tooling:** Freestanding dual-arch Kyogre/Hydro (`user/glyf/` → `/System/Commands/glyf.exe` & host `glyf-tool`)

---

## 1. Purpose & Design Philosophy

> **"GLYF is for fonts what VEX is for vector graphics."**

TrueType and OpenType carry 35 years of conflicting legacy tables, big-endian unaligned records, overlapping metrics (`head` vs `hhea` vs `OS/2`), eight `cmap` encodings, recursive compound-glyph trees, two incompatible outline formats (`glyf` quadratic deltas vs `CFF`/`CFF2` PostScript Type 2 stack bytecode), two incompatible kerning formats (`kern` vs 9 `GPOS` lookup subtables), and a Turing-complete hinting bytecode VM (`fpgm`/`prep`/`cvt`) that is a perennial CVE source.

**GLYF** eliminates every one of those gremlins while preserving typographic excellence:
- **Native little-endian**, 4/8-byte aligned structs verified by compile-time `assert` proofs.
- **Zero scripting, zero hinting bytecode VM, zero external dependencies, zero libc.**
- **Outlines are authoritative at every size.** Optional MTSDF tiles accelerate huge display typography when pre-baked, but any `.glyf` converted on the fly with `msdf_len = 0` renders crisply from 6 pt to 256+ pt via exact analytic signed-area integer rasterization.
- **Uniform single-face and multi-face container.** One `.glyf` file can represent either a single typeface (`JetBrainsMono-Regular.glyf`) or a full multi-weight system bundle (`fonts.glyf`, up to `16` faces).
- **Full Unicode codepoint coverage (`U+0000..U+10FFFF`)** with an O(1) ASCII fast path and O(log R) sorted run table for non-ASCII planes.
- **Zero embedded display LUTs.** sRGB↔linear gamma tables belong in `user/lib/gfx/color.asm`, never inside untrusted font files.
- **Transactional security.** Full-file CRC32C integrity check plus strict monotonic section-offset and overflow-safe bounds checking so untrusted user font files can never crash or OOB-read any process.

---

## 2. File Layout Overview

All integers are **little-endian**. Every section offset is relative to the start of the `.glyf` file (byte `0`) and MUST be 4-byte aligned.

```text
+-------------------------------------------------------+  offset 0
| FileHeader (48 bytes)                                 |  magic="GLYF", version=2, CRC32C
+-------------------------------------------------------+  offset 48
| FaceDirEntry[face_count] (16 bytes each)              |  (face_off, face_len, role|weight|slant, flags)
+-------------------------------------------------------+  strings_off (4-byte aligned)
| UTF-8 String Table (strings_len bytes)                |  immutable family/style/license spans
+-------------------------------------------------------+  face_off[0] (4-byte aligned)
| Face 0:                                               |
|   FaceHeader (96 bytes)                               |
|   cmap    (O(1) ASCII[128] + sorted Unicode runs)     |
|   glyphs  (GlyphEntry[glyph_count], 24 bytes each)    |
|   outlines (flat quadratic contours, optional per g)  |
|   kern    (optional: class matrix OR flat pair list)  |
|   msdf    (optional: zlib-compressed MTSDF chunks)    |
+-------------------------------------------------------+
| Face 1 .. Face N-1 ...                                |
+-------------------------------------------------------+  total_bytes
```

---

## 3. Binary Structures (Normative)

### 3.1 `FileHeader` (48 bytes, align 4)

| Offset | Type | Field | Description |
| ---: | :--- | :--- | :--- |
| `+0` | `u8[4]` | `magic` | ASCII `"GLYF"` (`0x46594C47` little-endian) |
| `+4` | `u16` | `version` | Format revision: `2` (GLYF) |
| `+6` | `u16` | `face_count` | Number of faces in container (`1..16`) |
| `+8` | `u32` | `flags` | Bit 0: `PACK_FLAG_HAS_CRC` (CRC32C populated); Bits 1..31: reserved (`0`) |
| `+12` | `u32` | `total_bytes` | Exact total byte length of the `.glyf` file |
| `+16` | `u32` | `crc32c` | Castagnoli CRC32C over bytes `[0..total_bytes)` with `crc32c` field zeroed |
| `+20` | `u32` | `face_dir_off` | Byte offset to `FaceDirEntry[]` (MUST be `48`) |
| `+24` | `u32` | `strings_off` | Byte offset to UTF-8 string table (4-byte aligned) |
| `+28` | `u32` | `strings_len` | Byte length of UTF-8 string table (`<= 65536`) |
| `+32` | `u32[4]` | `reserved` | MUST be `0` |

### 3.2 `FaceDirEntry` (16 bytes, align 4)

| Offset | Type | Field | Description |
| ---: | :--- | :--- | :--- |
| `+0` | `u32` | `face_off` | 4-byte aligned offset to `FaceHeader` |
| `+4` | `u32` | `face_len` | Total byte length of this face payload (`>= 96`) |
| `+8` | `u8` | `role` | `0=sans`, `1=serif`, `2=mono`, `3=display`, `4=symbol` |
| `+9` | `u8` | `slant` | `0=upright`, `1=italic`, `2=oblique` |
| `+10` | `u16` | `weight` | CSS weight `100..900` (e.g. `400`, `500`, `600`, `700`) |
| `+12` | `u32` | `flags` | `FACE_FLAG_MONOSPACE (1<<0)`, `FACE_FLAG_HAS_KERN (1<<1)`, `FACE_FLAG_HAS_MSDF (1<<2)` |

### 3.3 `FaceHeader` (96 bytes, align 4)

All section offsets inside `FaceHeader` are **relative to the start of this face (`face_off`)** and 4-byte aligned.

| Offset | Type | Field | Description |
| ---: | :--- | :--- | :--- |
| `+0` | `u32` | `family_off` | Offset in file string table |
| `+4` | `u16` | `family_len` | UTF-8 byte length of family name (e.g. `"Inter"`) |
| `+6` | `u16` | `style_len` | UTF-8 byte length of style name (e.g. `"SemiBold"`) |
| `+8` | `u32` | `style_off` | Offset in file string table |
| `+12` | `u32` | `license_off` | Offset in file string table (`0` if omitted) |
| `+16` | `u16` | `license_len` | UTF-8 byte length of SPDX/license tag (`0` if omitted) |
| `+18` | `u8` | `role` | Matches `FaceDirEntry.role` |
| `+19` | `u8` | `slant` | Matches `FaceDirEntry.slant` |
| `+20` | `u16` | `weight` | Matches `FaceDirEntry.weight` (`100..900`) |
| `+22` | `u8` | `width_class` | `0=normal`, `1=condensed`, `2=expanded` |
| `+23` | `u8` | `kern_format` | `0=none`, `1=class_matrix`, `2=sorted_pairs` |
| `+24` | `u16` | `upem` | Units per em (`64..16384`) |
| `+26` | `i16` | `ascent` | Typographic ascent (> 0, font units) |
| `+28` | `i16` | `descent` | Typographic descent (<= 0, font units) |
| `+30` | `i16` | `line_gap` | External leading (>= 0, font units) |
| `+32` | `i16` | `x_height` | Lowercase x-height (>= 0, font units) |
| `+34` | `i16` | `cap_height` | Uppercase cap-height (>= 0, font units) |
| `+36` | `i16` | `underline_pos` | Underline offset from baseline (font units) |
| `+38` | `i16` | `underline_thick` | Underline stroke thickness (font units) |
| `+40` | `i16` | `blue_overshoot` | Vertical blue-zone overshoot tolerance (font units) |
| `+42` | `u16` | `msdf_density` | MTSDF texels/em (`0` when `msdf_len == 0`) |
| `+44` | `u16` | `msdf_pxrange` | MTSDF distance range in texels (`0` when `msdf_len == 0`) |
| `+46` | `u16` | `flags` | Mirrors `FaceDirEntry.flags` |
| `+48` | `u32` | `glyph_count` | Number of glyphs (`1..65535`; glyph `0` is `.notdef`) |
| `+52` | `u32` | `cmap_off` | Face-relative offset to `cmap` section |
| `+56` | `u32` | `cmap_len` | Byte length of `cmap` section |
| `+60` | `u32` | `glyphs_off` | Face-relative offset to `GlyphEntry[glyph_count]` |
| `+64` | `u32` | `glyphs_len` | Must equal `glyph_count * 24` |
| `+68` | `u32` | `outlines_off` | Face-relative offset to `outlines` blob |
| `+72` | `u32` | `outlines_len` | Byte length of `outlines` blob |
| `+76` | `u32` | `kern_off` | Face-relative offset to `kern` section (`0` if none) |
| `+80` | `u32` | `kern_len` | Byte length of `kern` section (`0` if none) |
| `+84` | `u32` | `msdf_off` | Face-relative offset to `msdf` section (`0` if omitted) |
| `+88` | `u32` | `msdf_len` | Byte length of `msdf` section (`0` if omitted) |
| `+92` | `u32` | `reserved` | MUST be `0` |

### 3.4 `cmap` Section (Full Unicode, O(1) ASCII + O(log R) Runs)

```text
+0x000: u16 ascii[128]        // 256 B: direct gid for U+0000..U+007F (0 = .notdef)
+0x100: u32 run_count         // number of non-ASCII sorted runs
+0x104: CodepointRun[run_count]  // 12 B each, strictly sorted & non-overlapping
```

`CodepointRun` (12 bytes):
- `cp_start: u32` (+0) — first Unicode scalar (`>= 0x80`, `<= 0x10FFFF`)
- `count: u32` (+4) — consecutive codepoints (`>= 1`)
- `gid_start: u32` (+8) — starting glyph index; codepoint `cp` maps to `gid_start + (cp - cp_start)`

### 3.5 `GlyphEntry` (24 bytes, align 4)

| Offset | Type | Field | Description |
| ---: | :--- | :--- | :--- |
| `+0` | `u16` | `advance_w` | Horizontal advance width (font units) |
| `+2` | `i16` | `lsb` | Left side bearing (font units) |
| `+4` | `i16` | `x0` | Bounding box min X (font units) |
| `+6` | `i16` | `y0` | Bounding box min Y (font units) |
| `+8` | `i16` | `x1` | Bounding box max X (font units) |
| `+10` | `i16` | `y1` | Bounding box max Y (font units) |
| `+12` | `i16` | `hstem0` | Primary interior horizontal stem Y (`-32768` = unused) |
| `+14` | `i16` | `hstem1` | Secondary interior horizontal stem Y (`-32768` = unused) |
| `+16` | `u32` | `outline_off` | Offset inside `outlines` blob (`0` for whitespace/empty glyph) |
| `+20` | `u32` | `outline_len` | Byte length inside `outlines` blob (`0` for empty glyph) |

### 3.6 `outlines` Section (Normalized Quadratic Bézier Contours)

Each non-empty glyph outline at `outlines_off + entry.outline_off` has:
- `u16 contour_count` (`1..64`)
- `u16 total_points` (`3..512`)
- `u16 contour_lens[contour_count]` (each `>= 3`; sum MUST equal `total_points`)
- `u16 pad` (if `contour_count` is odd, pad to 4-byte alignment)
- `OutlinePoint[total_points]` (6 bytes each, packed tightly, OR 8 bytes aligned — **6 bytes**: `i16 x`, `i16 y`, `u8 on_curve` (`0` = off-curve quadratic control point, `1` = on-curve), `u8 flags` (`0`)).

Implied midpoints between two consecutive off-curve points follow standard quadratic B-spline rules (resolved cleanly in one linear pass during rasterization). Outward Q14 vertex normals for optical horizontal stem darkening are computed on-the-fly when a glyph is rasterized into the coverage cache, keeping `.glyf` compact and converters simple.

### 3.7 `kern` Section (Optional)

- **`kern_format = 1` (Class-Pair Matrix — O(1) lookup, ideal for GPOS fonts):**
  - Header (8 B): `u16 num_left_classes`, `u16 num_right_classes`, `u32 reserved`
  - `u8 class_left[glyph_count]` (padded to 4 B)
  - `u8 class_right[glyph_count]` (padded to 4 B)
  - `i16 matrix[num_left_classes * num_right_classes]` (padded to 4 B)
- **`kern_format = 2` (Sorted Pair List — O(log P) lookup, ideal for small fonts):**
  - Header (4 B): `u32 pair_count`
  - `KernPair[pair_count]` (8 B each, sorted by `(left_gid << 16) | right_gid`): `u16 left_gid`, `u16 right_gid`, `i16 delta`, `u16 reserved`

### 3.8 `msdf` Section (Optional Display Acceleration)

When `msdf_len == 0`, the face uses exact analytic signed-area outline rasterization at **all** pixel sizes. When `msdf_len > 0`, it contains an indexed table of per-glyph MTSDF descriptors + zlib-compressed RGBA8 tile chunks (32 KiB chunks) evaluated via Chlumsky `median(R, G, B)` with true-SDF `A` safety gate.

---

## 4. Face Resolution & Fallback Policy

When an application requests `(role, weight, slant)`:
1. Search primary pack for exact `(role, weight, slant)`.
2. Fallback to nearest `weight` with matching `(role, slant)`.
3. Fallback to nearest `weight` with matching `role` (upright).
4. If the primary pack lacks the requested `role` (e.g. a single-face custom Sans `.glyf` loaded while an app requests `mono`) or lacks a requested codepoint (glyph `0` / `.notdef`), `FontService` falls through to its optional **secondary fallback pack** (typically the read-only system `fonts.glyf`).

---

## 5. Resource Limits & Untrusted Input Contract

Every untrusted `.glyf` file MUST pass validation before any glyph is rasterized:
- `total_bytes <= 64 MiB`
- `1 <= face_count <= 16`
- `strings_len <= 64 KiB`
- `64 <= upem <= 16384`
- `1 <= glyph_count <= 65535`
- `contour_count <= 64`, `total_points <= 512` per glyph
- `num_left_classes <= 255`, `num_right_classes <= 255`
- Every section `(off, len)` checked with overflow-safe 64-bit arithmetic against `face_len` and `total_bytes`
- Optional CRC32C verified over the complete file when `PACK_FLAG_HAS_CRC` is set
- Non-conforming files MUST fail atomically with a non-zero error code (`ERR_BAD_PACK` / `ERR_BAD_*`) without mutating caller state.

---

## 6. Native Kyogre Conversion Toolchain (`sharkkhq/glyf`)

External legacy formats (`.ttf`, `.otf`, `.woff`) are strictly **import formats** converted into verified `.glyf` files by the freestanding Kyogre/Hydro `glyf` toolchain (`user/glyf/`):
- **Ruby OS CLI:** `/System/Commands/glyf.exe` (`x86_64` + `aarch64`), invoked directly by users or inside a confined child `Job` by Emerald when installing/selecting arbitrary fonts on demand.
- **Host Build Tool:** `build/glyf-tool` (compiled by `kyogre build --target sysv_x64`), replacing `tools/mkfonts.py` so the OS builds its own font packs with zero Python dependency.
