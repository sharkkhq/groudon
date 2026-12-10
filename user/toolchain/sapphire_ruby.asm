// user/toolchain/sapphire_ruby.asm — Native Ruby OS EXE1 Self-Hosted Sapphire Compiler (`sapphire.exe`)
// Assembles into a 100% PIC, 0-RWX EXE1 executable (--emit exe) on sysv_x64 and aapcs64.
// Reuses upstream Sapphire compiler modules directly via `-I /home/sky/Projects/kyogre/src`.
//
// Sandbox Capability Handle-Slot Contract (zero ambient filesystem access, zero signing keys):
//   Slot 0: Self Proc              ((1 << 16) | 0)
//   Slot 1: Self VmSpace           ((1 << 16) | 1)
//   Slot 2: Self Job               ((1 << 16) | 2)
//   Slot 3: H_TC_STD_DIR           RO GeodeFS ChannelEnd anchored to /System/Toolchain/std
//   Slot 4: H_TC_SRC_DIR           RO GeodeFS ChannelEnd anchored to source root (or H_PANE_CONSOLE fallback)
//   Slot 5: H_TC_OUT_DIR           RW GeodeFS ChannelEnd anchored to staging output dir
//   Slot 6: H_TC_CONSOLE           OBJ_BYTE_STREAM for stdout/stderr diagnostics
//   Slot 7: H_TC_ARGS_VMO          RO OBJ_VMOBJ: u64 argc + packed NUL-terminated UTF-8 strings (<= 16 KiB)
//                                  Fallback if Slot 7 absent: ["sapphire", "version"]

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "user/lib/system_calls.asm" as usys
import "user/lib/storage.asm" as storage
import "user/gfs/protocol/storage_protocol.asm" as sproto

if_arch x86
	bits 64
end

pin state @ sysv_x64:r15, aapcs64:x28
export _start

import "std/gpu/shader_ir.asm" as shir
import "std/gpu/adreno/ir3.asm" as gpu_ir3
import "std/gpu/spirv.asm" as gpu_spv
import "std/gpu/amd/rdna.asm" as gpu_rdna
import "std/gpu/apple/msl.asm" as gpu_msl
import "std/crypto/blake3.asm" as blake3
import "exe/abi/exe.asm" as exe
import "exe/exe.asm" as exefmt
import "std/hash/crc32c.asm" as crc
import "std/compress/lz4.asm" as lz4

region text, exec, align=16
_start:
	do
		let a0 @ abi.arg0, a1 @ abi.arg1
		let r0 @ abi.ret0, r1 @ abi.ret1
		let t0 @ abi.t0, t1 @ abi.t1

		// Discover inherited capability handles (Slots 3..7) via SYS_HANDLE_INSPECT
		invoke sys.init_ruby_sandbox

		// Allocate initial zeroed 1 MiB bump slab via Ruby VmObj + SYS_VM_MAP (zero-overcommit)
		movi @a0, sapphire.ARENA_SLAB_INIT
		invoke sys.mmap_anon

		// Pin State at base of initial slab
		if_arch aarch64
			mov x28, @r0		// advise:ignore pin-clobber
		elseif_arch x86
			mov r15, @r0		// advise:ignore pin-clobber
		end
		movi @t0, sapphire.ST_SIZE
		t0 += r0
		mem64[state + sapphire.ST_ARENA_CUR] = t0
		movi @t1, sapphire.ARENA_SLAB_INIT
		t1 += r0
		mem64[state + sapphire.ST_ARENA_END] = t1
		t0 = -1
		mem64[state + sapphire.ST_EVAL_REGION] = t0

		// Pre-bind logical "std" root when H_TC_STD_DIR capability is present
		addr @t0, g_std_dir_h
		t0 = mem64[t0]
		if t0 ~= 0 then
			addr.near @t1, str_logical_std
			mem64[state + sapphire.ST_STD_DIR] = t1
		end

		// Allocate growable output buffer via Ruby VmObj and tmp buffer from arena
		movi @a0, sapphire.OUT_INIT_CAP
		invoke sys.mmap_anon
		mem64[state + sapphire.ST_OUT_BUF] = r0
		mem64[state + sapphire.ST_OUT_MMAP] = r0
		movi @t0, sapphire.OUT_INIT_CAP
		mem64[state + sapphire.ST_OUT_CAP] = t0
		movi @a0, 4096
		invoke sys.alloc
		mem64[state + sapphire.ST_TMP_BUF] = r0

		// Parse argument block from H_TC_ARGS_VMO (or fallback to ["sapphire", "version"])
		invoke sys.load_ruby_args
		a0 := r0
		a1 := r1
		invoke sapphire.host_main
		a0 = 0
		tail_invoke sys.exit
	end

str_logical_std: byte "std", 0

align 4
emit usys.text
align 4
emit storage.text
align 4
include once "sapphire_os_ruby.asm" as sys
include once "sapphire_os_ruby.asm" as sapphire
align 4
include once "cli.asm"
align 4
include once "toml.asm"
align 4
include once "lexer.asm"
align 4
include once "expr.asm"
align 4
include once "core.asm"
align 4
include once "core_emit.asm"
align 4
include once "core_gc.asm"
align 4
include once "core_decl.asm"
align 4
include once "core_abi.asm"
align 4
include once "shader.asm" as shdr
emit gpu_ir3.text
emit gpu_spv.text
emit gpu_rdna.text
emit gpu_msl.text
emit blake3.text
emit lz4.text
emit crc.rodata
emit crc.text
emit exefmt.text
emit exefmt.text_dep0
align 4
include once "exe_ops.asm"
align 4
include once "ext.asm"
align 4
include once "frames.asm"
align 4
include once "ieee.asm"
align 4
include once "a64_enc.asm"
align 4
include once "a64_simd.asm"
align 4
include once "a64_dis.asm"
align 4
include once "x86_enc.asm"
align 4
include once "x86_simd.asm"
align 4
include once "x86_x87.asm"
align 4
include once "x86_dis.asm"
align 4
include once "elf64_obj.asm"
align 4
include once "exe_emit.asm"
align 4
include once "debug_info.asm"
align 4
include once "advise.asm"
align 4
include once "advise_contracts.asm"
align 4
include once "advise_rules.asm"
align 4
include once "advise_intent.asm"
align 4
include once "advise_fix.asm"
align 4
include once "advise_fmt.asm"
align 4
include once "advise_lint.asm"
end

region bss, write, nobits, align=16
g_std_dir_h:
	reserve u64[1], align=8
g_src_dir_h:
	reserve u64[1], align=8
g_out_dir_h:
	reserve u64[1], align=8
g_console_h:
	reserve u64[1], align=8
g_args_vmo_h:
	reserve u64[1], align=8
g_storage_port:
	reserve u64[1], align=8
g_vma_table:
	// 64 entries x 24 bytes (va: u64, size: u64, vmo_h: u64) matching MAX_VMAS_PER_SPACE
	reserve u64[192], align=8
end
