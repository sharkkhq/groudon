// user/tools/gpack/core/check_all.asm — Dual-Arch Contract & --no-simd Proof Gate for gpack Core Library
import "std/hash/crc32c.asm" as crc32c
import "std/enc/codec.asm" as codec
import "std/compress/deflate.asm" as deflate
import "std/gfx/png.asm" as png
import "std/gfx/blit.asm" as blit
import "std/toml.asm" as toml
import "exe/exe.asm" as sgex
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color
import "user/lib/gfx/surface.asm" as surface
import "user/lib/gfx/blur_shadow.asm" as effects
import "user/lib/gfx/font.asm" as font
import "user/vex/vector.asm" as vec
import "user/lib/milotic/types.asm" as mtypes
import "user/lib/milotic/uiml.asm" as muiml
import "user/lib/milotic/css.asm" as mcss
import "user/tools/gpack/core/grd1.asm" as grd1
import "user/tools/gpack/core/gex_bridge.asm" as gexb
import "user/tools/gpack/core/app_bundle.asm" as bundle
import "user/tools/gpack/core/ipc_proto.asm" as proto

org 0x100000

emit crc32c.text
emit codec.text
emit deflate.text
emit png.text
emit blit.text
emit toml.text
emit sgex.text
emit math.text
emit color.text
emit surface.text
emit effects.text
emit font.text
emit vec.text
emit mtypes.text
emit muiml.text
emit mcss.text
emit grd1.text
emit gexb.text
emit bundle.text

align 8
emit crc32c.rodata
emit codec.rodata
emit deflate.rodata
emit png.rodata
emit math.rodata
emit color.rodata
emit vec.rodata
emit mtypes.rodata
emit muiml.rodata
emit mcss.rodata
emit bundle.rodata
