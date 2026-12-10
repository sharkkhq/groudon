// tools/ci/boot_common_check.asm — Dual-target contract + --no-simd gate for shared boot/common/* & boot/uefi/uefi_common.asm
import "std/hash/crc32c.asm" as crc
import "exe/exe.asm" as sgex
import "boot/common/gex_load.asm" as gl
import "boot/common/boot_pt.asm" as bpt
import "boot/uefi/uefi_common.asm" as uefi

org 0x100000
emit crc.text
emit sgex.text
emit gl.text
emit bpt.text
emit uefi.text
align 8
emit crc.rodata
emit uefi.rdata
