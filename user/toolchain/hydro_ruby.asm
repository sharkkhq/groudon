// user/toolchain/hydro_ruby.asm — Native Ruby OS EXE1 Hydro Compiler Entrypoint (`hydro.exe`)
// Assembles into a 100% PIC, 0-RWX EXE1 executable (--emit exe) on sysv_x64 and aapcs64.
// Reuses upstream Hydro compiler modules directly via `-I /home/sky/Projects/kyogre/tools/hydro`.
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
//                                  Fallback if Slot 7 absent: ["hydro", "version"]

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "user/lib/system_calls.asm" as usys
import "user/lib/storage.asm" as storage
import "user/gfs/protocol/storage_protocol.asm" as sproto
import "std/crypto/blake3.asm" as blake3

if_arch x86
	bits 64
end

pin state @ sysv_x64:r15, aapcs64:x28
export _start

include once "defs.asm"

region text, exec, align=16
_start:
	do
		let a0 @ abi.arg0, a1 @ abi.arg1
		let r0 @ abi.ret0, r1 @ abi.ret1
		let t0 @ abi.t0, t1 @ abi.t1

		// Discover inherited capability handles (Slots 3..7) via SYS_HANDLE_INSPECT
		invoke sys.init_ruby_sandbox

		// Allocate initial zeroed 1 MiB bump slab via Ruby VmObj + SYS_VM_MAP (zero-overcommit)
		movi @a0, defs.ARENA_SLAB_INIT
		invoke sys.mmap_anon

		// Pin State at base of initial slab
		if_arch aarch64
			mov x28, @r0		// advise:ignore pin-clobber
		elseif_arch x86
			mov r15, @r0		// advise:ignore pin-clobber
		end
		movi @t0, ((defs.State.SIZE + 15) & ~15)
		t0 += r0
		mem64[state + defs.State.arena_cur] = t0
		movi @t1, defs.ARENA_SLAB_INIT
		t1 += r0
		mem64[state + defs.State.arena_end] = t1

		// Pre-bind logical "std" root when H_TC_STD_DIR capability is present
		addr @t0, g_std_dir_h
		t0 = mem64[t0]
		if t0 ~= 0 then
			addr.near @t1, str_logical_std
			mem64[state + defs.State.std_dir] = t1
		end

		invoke sys.init_tables

		// Parse argument block from H_TC_ARGS_VMO (or fallback to ["hydro", "version"])
		invoke sys.load_ruby_args
		a0 := r0
		a1 := r1
		invoke main.host_main
		a0 := r0
		tail_invoke sys.exit
	end

str_logical_std: byte "std", 0

align 4
emit usys.text
align 4
emit storage.text
align 4
include once "hydro_os_ruby.asm" as sys
align 4
include once "lexer.asm"
align 4
include once "parser.asm"
align 4
include once "sema.asm"
align 4
include once "interop.asm"
align 4
include once "shader.asm" as sh
align 4
include once "emit.asm" as codegen
align 4
include once "main.asm"
align 4
emit blake3.text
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
