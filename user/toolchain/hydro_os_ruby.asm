// user/toolchain/hydro_os_ruby.asm — Ruby-Native Capability-Handle OS Seam for Hydro (`hydro.exe`)
// Portable across sysv_x64 and aapcs64. Zero POSIX paths, zero `/proc/self/exe`, zero ambient traversal.
// Implements the upstream Hydro `sys` OS seam directly on Ruby kernel syscalls + `user/lib/storage.asm`.

// ---- Ruby Sandbox Handle-Slot Contract ----
H_SELF_PROC   = (1 << 16) | 0
H_SELF_SPACE  = (1 << 16) | 1
H_SELF_JOB    = (1 << 16) | 2
H_TC_STD_DIR  = (1 << 16) | 3
H_TC_SRC_DIR  = (1 << 16) | 4
H_TC_OUT_DIR  = (1 << 16) | 5
H_TC_CONSOLE  = (1 << 16) | 6
H_TC_ARGS_VMO = (1 << 16) | 7

VMA_TABLE_CAP       = 64
VMA_ENTRY_BYTES     = 24        // (va: u64, size: u64, vmo_h: u64)
ARGS_VMO_MAX_BYTES  = 16384
ARGS_MAX_COUNT      = 256
CON_WRITE_CHUNK_MAX = 4096
CON_WRITE_MAX_RETRY = 1024
READ_MMAP_THRESHOLD = 16384
MAX_READ_FILE_BYTES = 268435456 // 256 MiB sanity cap

// ---- Function Contracts ----

contract init_ruby_sandbox
	inputs    none
	outputs   none
	clobbers  abi.volatile_gp, flags
	stack_max 128
	stack_net 0
end

contract load_ruby_args
	inputs    state
	outputs   abi.ret0, abi.ret1
	clobbers  abi.volatile_gp, flags
	stack_net 0
end

contract _resolve_cap_path
	inputs    abi.arg0, abi.arg1
	outputs   abi.ret0, abi.ret1
	clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.t0, abi.t1, flags
	stack_max 0
	stack_net 0
end

contract _open_ro_object
	inputs    abi.arg0, abi.arg1
	outputs   abi.ret0, abi.ret1
	clobbers  abi.volatile_gp, flags
	stack_net 0
end

contract _ensure_parent_dirs
	inputs    abi.arg0, abi.arg1, abi.arg2
	outputs   abi.ret0
	clobbers  abi.volatile_gp, flags
	stack_net 0
end

contract exit
	inputs    abi.arg0
	clobbers  abi.syscall_clobbers
	noreturn
end

contract mmap_anon
	inputs    abi.arg0
	outputs   abi.ret0
	clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.t0, abi.t1, flags
	stack_max 160
	stack_net 0
end

contract munmap_anon
	inputs    abi.arg0, abi.arg1
	clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
	stack_max 64
	stack_net 0
end

contract init_tables
	inputs    state
	clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
	stack_max 256
	stack_net 0
end

contract alloc
	inputs    abi.arg0, state
	outputs   abi.ret0
	clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.t0, abi.t1, flags
	stack_max 224
	stack_net 0
end

contract write_fd
	inputs    abi.arg0, abi.arg1, abi.arg2
	clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
	stack_max 64
	stack_net 0
end

contract write_cstr
	inputs    abi.arg0, abi.arg1
	clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
	stack_max 96
	stack_net 0
end

contract write_u64_fd
	inputs    abi.arg0, abi.arg1
	clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
	stack_max 128
	stack_net 0
end

contract read_file
	inputs    abi.arg0, state
	outputs   abi.ret0, abi.ret1
	clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.t0, abi.t1, flags
	stack_net 0
end

contract write_file
	inputs    abi.arg0, abi.arg1, abi.arg2
	outputs   abi.ret0
	clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.t0, abi.t1, flags
	stack_net 0
end

contract file_exists
	inputs    abi.arg0
	outputs   abi.ret0
	clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.t0, abi.t1, flags
	stack_net 0
end

contract readlink_exe
	inputs    abi.arg0, abi.arg1
	outputs   abi.ret0
	clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.t0, abi.t1, flags
	stack_max 48
	stack_net 0
end

contract strlen
	inputs    abi.arg0
	outputs   abi.ret0
	clobbers  abi.arg1, abi.arg2, abi.arg3, abi.t1, flags
	stack_max 0
	stack_net 0
end

contract streq_slice
	inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
	outputs   abi.ret0
	clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg4, abi.arg5, flags
	stack_max 0
	stack_net 0
end

contract streq_cstr
	inputs    abi.arg0, abi.arg1, abi.arg2
	outputs   abi.ret0
	clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.t0, flags
	stack_max 0
	stack_net 0
end

contract diag_err
	inputs    abi.arg0, abi.arg1, state
	clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
	stack_max 176
	stack_net 0
end

contract grow_out
	inputs    abi.arg0, state
	clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
	stack_max 256
	stack_net 0
end

contract out_bytes
	inputs    abi.arg0, abi.arg1, state
	clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
	stack_max 320
	stack_net 0
end

contract out_cstr
	inputs    abi.arg0, state
	clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
	stack_max 384
	stack_net 0
end

contract out_ch
	inputs    abi.arg0, state
	clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
	stack_max 320
	stack_net 0
end

contract out_u64
	inputs    abi.arg0, state
	clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
	stack_max 384
	stack_net 0
end

contract out_i64
	inputs    abi.arg0, state
	clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
	stack_max 416
	stack_net 0
end

contract out_nl
	inputs    state
	clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
	stack_max 320
	stack_net 0
end

// ---- Sandbox Capability Discovery & Argument Block Loader ----

align 4
// init_ruby_sandbox() — Probes Slots 3..7 via SYS_HANDLE_INSPECT.
// Supports both confined toolchain ABI (Slots 3..7) and interactive shell fallback (Slot 4 = H_PANE_CONSOLE).
init_ruby_sandbox:
	do
		let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
		let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
		frame save abi.lr, align 16
			// Slot 3: H_TC_STD_DIR (OBJ_CHANNEL_END)
			a0 = sc.SYS_HANDLE_INSPECT
			movi @a1, H_TC_STD_DIR
			a2 = 0
			a3 = 0
			a4 = 0
			a5 = 0
			invoke usys.u_syscall5
			if r1 == err.OK then
				r0 &= 0xffff
				if r0 == typ.OBJ_CHANNEL_END then
					addr @t0, hydro_ruby.g_std_dir_h
					movi @t1, H_TC_STD_DIR
					mem64[t0] = t1
				end
			end

			// Slot 4: H_TC_SRC_DIR (OBJ_CHANNEL_END) or interactive shell H_PANE_CONSOLE (OBJ_BYTE_STREAM)
			a0 = sc.SYS_HANDLE_INSPECT
			movi @a1, H_TC_SRC_DIR
			a2 = 0
			a3 = 0
			a4 = 0
			a5 = 0
			invoke usys.u_syscall5
			if r1 == err.OK then
				r0 &= 0xffff
				if r0 == typ.OBJ_CHANNEL_END then
					addr @t0, hydro_ruby.g_src_dir_h
					movi @t1, H_TC_SRC_DIR
					mem64[t0] = t1
				elseif r0 == typ.OBJ_BYTE_STREAM then
					addr @t0, hydro_ruby.g_console_h
					movi @t1, H_TC_SRC_DIR
					mem64[t0] = t1
				end
			end

			// Slot 5: H_TC_OUT_DIR (OBJ_CHANNEL_END)
			a0 = sc.SYS_HANDLE_INSPECT
			movi @a1, H_TC_OUT_DIR
			a2 = 0
			a3 = 0
			a4 = 0
			a5 = 0
			invoke usys.u_syscall5
			if r1 == err.OK then
				r0 &= 0xffff
				if r0 == typ.OBJ_CHANNEL_END then
					addr @t0, hydro_ruby.g_out_dir_h
					movi @t1, H_TC_OUT_DIR
					mem64[t0] = t1
				end
			end

			// Slot 6: H_TC_CONSOLE (OBJ_BYTE_STREAM; preferred over Slot 4 fallback)
			a0 = sc.SYS_HANDLE_INSPECT
			movi @a1, H_TC_CONSOLE
			a2 = 0
			a3 = 0
			a4 = 0
			a5 = 0
			invoke usys.u_syscall5
			if r1 == err.OK then
				r0 &= 0xffff
				if r0 == typ.OBJ_BYTE_STREAM then
					addr @t0, hydro_ruby.g_console_h
					movi @t1, H_TC_CONSOLE
					mem64[t0] = t1
				end
			end

			// Slot 7: H_TC_ARGS_VMO (OBJ_VMOBJ)
			a0 = sc.SYS_HANDLE_INSPECT
			movi @a1, H_TC_ARGS_VMO
			a2 = 0
			a3 = 0
			a4 = 0
			a5 = 0
			invoke usys.u_syscall5
			if r1 == err.OK then
				r0 &= 0xffff
				if r0 == typ.OBJ_VMOBJ then
					addr @t0, hydro_ruby.g_args_vmo_h
					movi @t1, H_TC_ARGS_VMO
					mem64[t0] = t1
				end
			end
		end
		ret
	end

align 4
// load_ruby_args() -> (ret0=argc, ret1=argv_ptr)
// Reads u64 argc + packed NUL-terminated UTF-8 strings from H_TC_ARGS_VMO (<= 16 KiB).
// Falls back to ["hydro", "version"] when Slot 7 is absent or malformed.
load_ruby_args:
	do
		let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
		let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
		let s_va @ abi.s0, s_mlen @ abi.s1, s_argc @ abi.s2, s_dlen @ abi.s3, s_buf @ abi.s4
		frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(argv_p: u64), align 16
			addr @t0, hydro_ruby.g_args_vmo_h
			t0 = mem64[t0]
			if t0 == 0 then
				goto .fallback
			end

			// Map largest valid page-aligned prefix of H_TC_ARGS_VMO in [16384, 12288, 8192, 4096]
			s_va = 0
			movi @s_mlen, ARGS_VMO_MAX_BYTES
			while s_mlen ~= 0 do
				movi @a0, H_SELF_SPACE
				a1 = 0
				addr @t0, hydro_ruby.g_args_vmo_h
				a2 = mem64[t0]
				a3 = 0
				a4 := s_mlen
				a5 = mm.VM_PROT_READ
				invoke usys.u_sys_vm_map
				if r1 == err.OK then
					s_va := r0
					break
				end
				movi @t0, typ.PAGE_SIZE
				s_mlen -= t0
			end
			if s_va == 0 then
				goto .fallback
			end

			// Validate argc and bounds of all NUL-terminated strings strictly inside [8 .. s_mlen)
			s_argc = mem64[s_va]
			if s_argc == 0 then
				goto .unmap_fallback
			end
			movi @t0, ARGS_MAX_COUNT
			if s_argc >u t0 then
				goto .unmap_fallback
			end

			a0 = 8
			a1 = 0
			while a1 <u s_argc do
				if a0 >=u s_mlen then
					goto .unmap_fallback
				end
				while a0 <u s_mlen do
					t0 = mem8[s_va + a0]
					if t0:32 == 0 then
						break
					end
					a0 += 1
				end
				if a0 >=u s_mlen then
					goto .unmap_fallback
				end
				a0 += 1
				a1 += 1
			end
			s_dlen := a0
			s_dlen -= 8

			// Copy validated string block into arena & construct argv[0..argc]
			a0 := s_dlen
			a0 += 1
			invoke alloc
			s_buf := r0
			a0 = 0
			a1 := s_va
			a1 += 8
			while a0 <u s_dlen do
				t0 = mem8[a1 + a0]
				mem8[s_buf + a0] = t0
				a0 += 1
			end
			t0 = 0
			mem8[s_buf + s_dlen] = t0

			// Unmap H_TC_ARGS_VMO immediately to free VMA slot
			a0 = sc.SYS_VM_UNMAP
			movi @a1, H_SELF_SPACE
			a2 := s_va
			a3 := s_mlen
			a4 = 0
			a5 = 0
			invoke usys.u_syscall5

			a0 := s_argc
			a0 += 1
			a0 <<= 3
			invoke alloc
			mem64[stack + frame.argv_p] = r0

			a0 = 0
			a1 := s_buf
			while a0 <u s_argc do
				t0 = mem64[stack + frame.argv_p]
				t1 := a0
				t1 <<= 3
				mem64[t0 + t1] = a1
				t0 = mem8[a1]
				while t0:32 ~= 0 do
					a1 += 1
					t0 = mem8[a1]
				end
				a1 += 1
				a0 += 1
			end
			t0 = mem64[stack + frame.argv_p]
			t1 := s_argc
			t1 <<= 3
			a0 = 0
			mem64[t0 + t1] = a0

			r0 := s_argc
			r1 = mem64[stack + frame.argv_p]
			goto .done

		.unmap_fallback:
			a0 = sc.SYS_VM_UNMAP
			movi @a1, H_SELF_SPACE
			a2 := s_va
			a3 := s_mlen
			a4 = 0
			a5 = 0
			invoke usys.u_syscall5

		.fallback:
			a0 = 24
			invoke alloc
			addr.near @t0, .s_def_arg0
			mem64[r0] = t0
			addr.near @t0, .s_def_arg1
			mem64[r0 + 8] = t0
			t0 = 0
			mem64[r0 + 16] = t0
			r1 := r0
			r0 = 2
		.done:
		end
		ret
	end
.s_def_arg0: byte "hydro", 0
.s_def_arg1: byte "version", 0

// ---- Capability-Scoped Path Resolver (Zero Ambient Traversal) ----

align 4
// _resolve_cap_path(arg0=path, arg1=is_write) -> ret0=dir_cap (0 on deny), ret1=rel_path
// Strips leading '/' and './', rejects any '..' path component, and routes `std/...` -> H_TC_STD_DIR,
// other reads -> H_TC_SRC_DIR, and writes -> H_TC_OUT_DIR.
_resolve_cap_path:
	do
		let path @ abi.arg0, is_write @ abi.arg1, cur @ abi.arg2, seg_start @ abi.arg3
		let tmp @ abi.t0, cbyte @ abi.t1
		let res_cap @ abi.ret0, res_rel @ abi.ret1
		if path == 0 then
			res_cap = 0
			res_rel = 0
			ret
		end
		// Strip leading '/' and './' prefixes
	.strip_prefix:
		cbyte = mem8[path]
		while cbyte:32 == '/' do
			path += 1
			cbyte = mem8[path]
		end
		if cbyte:32 == '.' then
			tmp = mem8[path + 1]
			if tmp:32 == '/' then
				path += 2
				goto .strip_prefix
			end
		end
		cbyte = mem8[path]
		if cbyte:32 == 0 then
			res_cap = 0
			res_rel = 0
			ret
		end
		// Reject any `..` segment to enforce strict capability confinement
		cur = path
		seg_start = 1
		cbyte = mem8[cur]
		while cbyte:32 ~= 0 do
			if seg_start ~= 0 then
				if cbyte:32 == '.' then
					cbyte = mem8[cur + 1]
					if cbyte:32 == '.' then
						cbyte = mem8[cur + 2]
						if cbyte:32 == 0 then
							res_cap = 0
							res_rel = 0
							ret
						end
						if cbyte:32 == '/' then
							res_cap = 0
							res_rel = 0
							ret
						end
					end
				end
			end
			cbyte = mem8[cur]
			if cbyte:32 == '/' then
				seg_start = 1
			else
				seg_start = 0
			end
			cur += 1
			cbyte = mem8[cur]
		end
		if is_write ~= 0 then
			cbyte := path
			addr @tmp, hydro_ruby.g_out_dir_h
			res_cap = mem64[tmp]
			res_rel := cbyte
			ret
		end
		cbyte = mem8[path]
		if cbyte:32 == 's' then
			cbyte = mem8[path + 1]
			if cbyte:32 == 't' then
				cbyte = mem8[path + 2]
				if cbyte:32 == 'd' then
					cbyte = mem8[path + 3]
					if cbyte:32 == '/' then
						path += 4
						cbyte := path
						addr @tmp, hydro_ruby.g_std_dir_h
						res_cap = mem64[tmp]
						res_rel := cbyte
						ret
					end
				end
			end
		end
		cbyte := path
		addr @tmp, hydro_ruby.g_src_dir_h
		res_cap = mem64[tmp]
		res_rel := cbyte
		ret
	end

align 4
// _open_ro_object(arg0=path_cstr, arg1=out_obj_info_ptr) -> (ret0=channel_h or 0, ret1=status)
// Routes `std/...` strictly to H_TC_STD_DIR; other paths try H_TC_SRC_DIR then fallback to H_TC_OUT_DIR.
_open_ro_object:
	do
		let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
		let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
		let s_ch @ abi.s0, s_rel @ abi.s1, s_rlen @ abi.s2, s_info @ abi.s3, s_is_std @ abi.s4
		frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
			s_info := a1
			a1 = 0
			invoke _resolve_cap_path
			s_ch := r0
			s_rel := r1
			if s_rel == 0 then
				r0 = 0
				r1 = err.ERR_INVAL
				goto .done
			end

			// Record whether this path targeted H_TC_STD_DIR (never fall back to H_TC_OUT_DIR for std/)
			s_is_std = 0
			addr @t0, hydro_ruby.g_std_dir_h
			t0 = mem64[t0]
			if t0 ~= 0 then
				if s_ch == t0 then
					s_is_std = 1
				end
			end

			a0 := s_rel
			invoke strlen
			s_rlen := r0

			if s_ch ~= 0 then
				a0 := s_ch
				addr @a1, hydro_ruby.g_storage_port
				a2 = 0
				a3 := s_rel
				a4 := s_rlen
				a5 := s_info
				invoke storage.open_path
				if r0 == err.OK then
					r0 := s_ch
					r1 = err.OK
					goto .done
				end
			end

			// Optional fallback to H_TC_OUT_DIR for non-std paths (enables staged multi-step pipelines)
			if s_is_std == 0 then
				addr @t0, hydro_ruby.g_out_dir_h
				t0 = mem64[t0]
				if t0 ~= 0 then
					if t0 ~= s_ch then
						s_ch := t0
						a0 := s_ch
						addr @a1, hydro_ruby.g_storage_port
						a2 = 0
						a3 := s_rel
						a4 := s_rlen
						a5 := s_info
						invoke storage.open_path
						if r0 == err.OK then
							r0 := s_ch
							r1 = err.OK
							goto .done
						end
					end
				end
			end

			r0 = 0
			r1 = err.ERR_NOT_FOUND
		.done:
		end
		ret
	end

align 4
// _ensure_parent_dirs(arg0=ch_h, arg1=rel_ptr, arg2=rel_len) -> ret0=err.OK or negative err
_ensure_parent_dirs:
	do
		let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
		let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
		let s_ch @ abi.s0, s_ptr @ abi.s1, s_len @ abi.s2, s_pos @ abi.s3, s_dir @ abi.s4
		frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(slash: u64, info: u8[sproto.ObjectInfo.SIZE]), align 16
			s_ch := a0
			s_ptr := a1
			s_len := a2
			s_pos = 0
			s_dir = 0

		.comp_lp:
			a0 := s_pos
			while a0 <u s_len do
				t0 = mem8[s_ptr + a0]
				if t0:32 == '/' then
					break
				end
				a0 += 1
			end
			if a0 >=u s_len then
				r0 = err.OK
				goto .done
			end
			mem64[stack + frame.slash] = a0
			a4 := a0
			a4 -= s_pos
			if a4 ~= 0 then
				a0 := s_ch
				addr @a1, hydro_ruby.g_storage_port
				a2 := s_dir
				a3 := s_ptr
				a3 += s_pos
				addr_stack @a5, frame.info
				invoke storage.open_path
				if r0 == err.OK then
					addr_stack @t0, frame.info
					t0 = mem16[t0 + sproto.ObjectInfo.kind]
					if t0 ~= sproto.OBJECT_KIND_DIRECTORY then
						r0 = err.ERR_EXISTS
						goto .done
					end
					addr_stack @t0, frame.info
					s_dir = mem64[t0 + sproto.ObjectInfo.object_id]
				else
					movi @t0, err.ERR_NOT_FOUND
					if r0 ~= t0 then
						goto .done
					end
					a0 := s_ch
					addr @a1, hydro_ruby.g_storage_port
					a2 := s_dir
					a3 = sproto.OBJECT_KIND_DIRECTORY
					a4 := s_ptr
					a4 += s_pos
					a5 = mem64[stack + frame.slash]
					a5 -= s_pos
					invoke storage.create_object
					if r1 ~= err.OK then
						r0 := r1
						goto .done
					end
					s_dir := r0
				end
			end
			s_pos = mem64[stack + frame.slash]
			s_pos += 1
			goto .comp_lp
		.done:
		end
		ret
	end

// ---- Process & Zero-Overcommit Memory Slabs ----

align 4
// exit(arg0=code) [noreturn]
exit:
	do
		sys_trap sc.SYS_PROC_EXIT
	.halt:
		goto .halt
	end

align 4
// mmap_anon(arg0=bytes) -> ret0=zeroed PAGE_SIZE-aligned anonymous RW mapping via Ruby VmObj
mmap_anon:
	do
		let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
		let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
		let s_sz @ abi.s0, s_vmo @ abi.s1, s_va @ abi.s2
		frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(saved_x8: u64), align 16
			if_arch aarch64
				str x8, [sp, frame.saved_x8]
			elseif_arch x86
			end
			s_sz := a0
			if s_sz == 0 then
				movi @s_sz, typ.PAGE_SIZE
			else
				movi @t0, typ.PAGE_OFFSET_MASK
				t0 += s_sz
				if t0 <u s_sz then
					goto .oom
				end
				s_sz := t0
				movi @t0, typ.PAGE_MASK
				s_sz &= t0
			end

			movi @a0, H_SELF_JOB
			a1 := s_sz
			a2 = 0
			sys_trap sc.SYS_VMOBJ_CREATE
			if r1 ~= err.OK then
				goto .oom
			end
			s_vmo := r0

			movi @a0, H_SELF_SPACE
			a1 = 0
			a2 := s_vmo
			a3 = 0
			a4 := s_sz
			a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
			if_arch x86
				mov r10, rcx
			elseif_arch aarch64
			end
			sys_trap sc.SYS_VM_MAP
			if r1 ~= err.OK then
				a0 := s_vmo
				sys_trap sc.SYS_HANDLE_CLOSE
				goto .oom
			end
			if r0 == 0 then
				a0 := s_vmo
				sys_trap sc.SYS_HANDLE_CLOSE
				goto .oom
			end
			s_va := r0

			// Record (va, size, vmo_h) in g_vma_table so munmap_anon can cleanly unmap + close vmo_h
			addr @a0, hydro_ruby.g_vma_table
			a1 = 0
			while a1 <u VMA_TABLE_CAP do
				t0 = mem64[a0]
				if t0 == 0 then
					mem64[a0] = s_va
					mem64[a0 + 8] = s_sz
					mem64[a0 + 16] = s_vmo
					break
				end
				a0 += VMA_ENTRY_BYTES
				a1 += 1
			end

			r0 := s_va
			if_arch aarch64
				ldr x8, [sp, frame.saved_x8]
			elseif_arch x86
			end
			goto .ret
		.oom:
			if_arch aarch64
				ldr x8, [sp, frame.saved_x8]
			elseif_arch x86
			end
			a0 = 2
			addr.near @a1, .s_mmap_oom
			invoke write_cstr
			a0 = 2
			invoke exit
		.ret:
		end
		ret
	end
.s_mmap_oom: byte "fatal: out of memory (ruby vm_map failed)\n", 0

align 4
// munmap_anon(arg0=ptr, arg1=bytes)
munmap_anon:
	do
		let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
		let t0 @ abi.t0
		let s_p @ abi.s0, s_sz @ abi.s1, s_vmo @ abi.s2
		frame save abi.s0, abi.s1, abi.s2, locals(saved_x8: u64), align 16
			if_arch aarch64
				str x8, [sp, frame.saved_x8]
			elseif_arch x86
			end
			s_p := a0
			s_sz := a1
			s_vmo = 0
			if s_p == 0 then
				goto .done
			end
			if s_sz == 0 then
				goto .done
			end

			// Look up tracked (va, size, vmo_h)
			addr @a0, hydro_ruby.g_vma_table
			a1 = 0
			while a1 <u VMA_TABLE_CAP do
				t0 = mem64[a0]
				if t0 == s_p then
					s_sz = mem64[a0 + 8]
					s_vmo = mem64[a0 + 16]
					t0 = 0
					mem64[a0] = t0
					mem64[a0 + 8] = t0
					mem64[a0 + 16] = t0
					goto .do_unmap
				end
				a0 += VMA_ENTRY_BYTES
				a1 += 1
			end

			// Fallback page alignment if not in table
			movi @t0, typ.PAGE_OFFSET_MASK
			s_sz += t0
			movi @t0, typ.PAGE_MASK
			s_sz &= t0

		.do_unmap:
			movi @a0, H_SELF_SPACE
			a1 := s_p
			a2 := s_sz
			sys_trap sc.SYS_VM_UNMAP

			if s_vmo ~= 0 then
				a0 := s_vmo
				sys_trap sc.SYS_HANDLE_CLOSE
			end
		.done:
			if_arch aarch64
				ldr x8, [sp, frame.saved_x8]
			elseif_arch x86
			end
		end
		ret
	end

align 4
// init_tables() — portable initialization of dynamically growing compiler tables
init_tables:
	do
		let a0 @ abi.arg0, r0 @ abi.ret0
		let t0 @ abi.t0
		let s_dir @ abi.s0
		frame save abi.lr, abi.s0, align 16
			movi @a0, defs.OUT_INIT_CAP
			invoke mmap_anon
			mem64[state + defs.State.out_buf] = r0
			movi @t0, defs.OUT_INIT_CAP
			mem64[state + defs.State.out_cap] = t0
			t0 = 0
			mem64[state + defs.State.out_len] = t0

			movi @a0, defs.TOK_INIT_CAP * defs.Token.SIZE
			invoke mmap_anon
			mem64[state + defs.State.toks] = r0
			movi @t0, defs.TOK_INIT_CAP
			mem64[state + defs.State.tok_cap] = t0

			movi @a0, defs.DIR_INIT_CAP * 8
			invoke alloc
			s_dir := r0
			mem64[state + defs.State.nodes] = s_dir
			movi @t0, defs.DIR_INIT_CAP
			mem64[state + defs.State.node_page_cap] = t0
			movi @a0, defs.NODE_PAGE_BYTES
			invoke mmap_anon
			mem64[s_dir] = r0
			movi @t0, defs.NODE_PAGE_CNT
			mem64[state + defs.State.node_cap] = t0
			t0 = 1
			mem64[state + defs.State.node_cnt] = t0

			movi @a0, defs.DIR_INIT_CAP * 8
			invoke alloc
			s_dir := r0
			mem64[state + defs.State.types] = s_dir
			movi @t0, defs.DIR_INIT_CAP
			mem64[state + defs.State.type_page_cap] = t0
			movi @a0, defs.TYPE_PAGE_BYTES
			invoke mmap_anon
			mem64[s_dir] = r0
			movi @t0, defs.TYPE_PAGE_CNT
			mem64[state + defs.State.type_cap] = t0

			movi @a0, defs.DIR_INIT_CAP * 8
			invoke alloc
			s_dir := r0
			mem64[state + defs.State.syms] = s_dir
			movi @t0, defs.DIR_INIT_CAP
			mem64[state + defs.State.sym_page_cap] = t0
			movi @a0, defs.SYM_PAGE_BYTES
			invoke mmap_anon
			mem64[s_dir] = r0
			movi @t0, defs.SYM_PAGE_CNT
			mem64[state + defs.State.sym_cap] = t0
			t0 = 1
			mem64[state + defs.State.sym_cnt] = t0

			movi @a0, defs.SYM_HT_BUCKETS * 8
			invoke alloc
			mem64[state + defs.State.sym_ht] = r0
			movi @a0, defs.SCOPE_INIT_CAP * 8
			invoke alloc
			mem64[state + defs.State.scope_starts] = r0
			movi @t0, defs.SCOPE_INIT_CAP
			mem64[state + defs.State.scope_cap] = t0
		end
		ret
	end

align 4
// alloc(arg0=bytes) -> ret0=zeroed 8-byte aligned pointer (chains mmap slabs on demand)
alloc:
	do
		let sz @ abi.arg0, cur @ abi.arg1, next @ abi.arg2, endp @ abi.arg3
		let res @ abi.ret0
		let t0 @ abi.t0
		let s_sz @ abi.s0, s_slab @ abi.s1
		sz += 7
		sz &= ~7
		if sz == 0 then
			sz = 8
		end
		cur = mem64[state + defs.State.arena_cur]
		next = cur
		next += sz
		endp = mem64[state + defs.State.arena_end]
		if next >=u cur then
			if next <=u endp then
				mem64[state + defs.State.arena_cur] = next
				res = cur
				ret
			end
		end
		frame save abi.lr, abi.s0, abi.s1, align 16
			s_sz := sz
			movi @t0, 0x7fffffffffffffff
			if s_sz >=u t0 then
				sz = 2
				addr.near @cur, .s_oom
				invoke write_cstr
				sz = 2
				invoke exit
			end
			movi @s_slab, defs.ARENA_SLAB_MIN
			movi @t0, 0x4000
			t0 += s_sz
			if t0 <u s_sz then
				sz = 2
				addr.near @cur, .s_oom
				invoke write_cstr
				sz = 2
				invoke exit
			end
			if t0 >u s_slab then
				s_slab := t0
			end
			movi @t0, 0x3fff
			s_slab += t0
			movi @t0, ~0x3fff
			s_slab &= t0
			sz := s_slab
			invoke mmap_anon
			cur := res
			cur += s_sz
			endp := res
			endp += s_slab
			mem64[state + defs.State.arena_cur] = cur
			mem64[state + defs.State.arena_end] = endp
		end
		ret
	end
.s_oom: byte "fatal: out of arena memory\n", 0

// ---- Console & GeodeFS Capability-Scoped I/O ----

align 4
// write_fd(arg0=fd, arg1=buf, arg2=len)
// Writes stdout/stderr diagnostics to H_TC_CONSOLE (or Slot 4 fallback) via SYS_STREAM_WRITE.
write_fd:
	do
		let cap @ abi.s0, buf @ abi.s1, rem @ abi.s2, retries @ abi.s3, chunk @ abi.s4
		let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
		let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
		frame save abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(saved_x8: u64), align 16
			if_arch aarch64
				str x8, [sp, frame.saved_x8]
			elseif_arch x86
			end
			buf := a1
			rem := a2
			addr @t0, hydro_ruby.g_console_h
			cap = mem64[t0]
			if cap == 0 then
				goto .done
			end
			retries = 0
			while rem ~= 0 do
				chunk := rem
				movi @t0, CON_WRITE_CHUNK_MAX
				if chunk >u t0 then
					chunk := t0
				end
				a0 := cap
				a1 := buf
				a2 := chunk
				sys_trap sc.SYS_STREAM_WRITE
				if r1 == err.OK then
					if r0 == 0 then
						break
					end
					buf += r0
					rem -= r0
					retries = 0
				else
					movi @t0, err.ERR_AGAIN
					if r1 == t0 then
						retries += 1
						movi @t0, CON_WRITE_MAX_RETRY
						if retries >u t0 then
							break
						end
						sys_trap sc.SYS_THREAD_YIELD
					else
						break
					end
				end
			end
		.done:
			if_arch aarch64
				ldr x8, [sp, frame.saved_x8]
			elseif_arch x86
			end
		end
		ret
	end

// strlen(arg0=cstr) -> ret0=len (aligned 64-bit SWAR word-at-a-time scan)
strlen:
	do
		let start @ abi.arg0, cursor @ abi.arg1, chunk @ abi.arg2, tmp @ abi.arg3
		let mask @ abi.t1, res @ abi.ret0
		cursor := start
		tmp := cursor
		tmp &= 7
		while tmp ~= 0 do
			chunk = mem8[cursor]
			if chunk:32 == 0 then
				cursor -= start
				res := cursor
				ret
			end
			cursor += 1
			tmp := cursor
			tmp &= 7
		end
		movi @mask, 0x0101010101010101
	.word_loop:
		chunk = mem64[cursor]
		tmp := chunk
		tmp -= mask
		chunk = ~chunk
		tmp &= chunk
		chunk := mask
		chunk <<= 7
		tmp &= chunk
		if tmp == 0 then
			cursor += 8
			goto .word_loop
		end
		chunk = mem8[cursor]
		while chunk:32 ~= 0 do
			cursor += 1
			chunk = mem8[cursor]
		end
		cursor -= start
		res := cursor
		ret
	end

// write_cstr(arg0=fd, arg1=cstr)
write_cstr:
	do
		let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, res @ abi.ret0
		let fd @ abi.s0, str_p @ abi.s1
		frame save abi.lr, abi.s0, abi.s1, align 16
			fd = a0
			str_p = a1
			a0 = str_p
			invoke strlen
			a2 = res
			a0 = fd
			a1 = str_p
			invoke write_fd
		end
		ret
	end

// write_u64_fd(arg0=fd, arg1=u64 val)
write_u64_fd:
	do
		let fd @ abi.s0
		let a0 @ abi.arg0, val @ abi.arg1, rem @ abi.arg2
		let ptr @ abi.arg4, end_p @ abi.arg5, q @ abi.ret0
		let ten @ abi.t0
		assert_distinct val, q
		assert_distinct val, rem
		assert_distinct ten, q
		assert_distinct ten, rem
		assert_distinct ptr, q
		assert_distinct ptr, rem
		assert_distinct end_p, q
		assert_distinct end_p, rem
		frame save abi.lr, abi.s0, locals(buf: u8[33]), align 16
			fd = a0
			addr_stack @ptr, frame.buf + 32
			end_p = ptr
			ten = 10
			repeat
				if_arch aarch64
					udiv @q, @val, @ten
					msub @rem, @q, @ten, @val
				elseif_arch x86
					mov rax, @val
					xor edx, edx
					div @ten
				end
				rem:32 += '0'
				ptr -= 1
				mem8[ptr] = rem
				val = q
			until val == 0
			a0 = fd
			val = ptr
			end_p -= ptr
			rem = end_p
			invoke write_fd
		end
		ret
	end

align 4
// read_file(arg0=path) -> ret0=buf (NUL-terminated, 0 on error), ret1=len
// Reads via GeodeFS capability handle (map_file_as_memory fast path for >= 16 KiB, read_file_bytes fallback).
read_file:
	do
		let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
		let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
		let s_ch @ abi.s0, s_fid @ abi.s1, s_sz @ abi.s2, s_buf @ abi.s3, s_aln @ abi.s4
		frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(sv_a64: u64[10], vmo_h: u64, mva: u64, info: u8[sproto.ObjectInfo.SIZE]), align 16
			if_arch aarch64
				stp x6, x7, [sp, frame.sv_a64]
				stp x8, x11, [sp, frame.sv_a64 + 16]
				stp x12, x13, [sp, frame.sv_a64 + 32]
				stp x14, x15, [sp, frame.sv_a64 + 48]
				stp x16, x17, [sp, frame.sv_a64 + 64]
			elseif_arch x86
			end
			addr_stack @a1, frame.info
			invoke _open_ro_object
			if r0 == 0 then
				r0 = 0
				r1 = 0
				goto .done
			end
			s_ch := r0
			addr_stack @t0, frame.info
			t1 = mem16[t0 + sproto.ObjectInfo.kind]
			if t1 ~= sproto.OBJECT_KIND_FILE then
				r0 = 0
				r1 = 0
				goto .done
			end
			s_fid = mem64[t0 + sproto.ObjectInfo.object_id]
			s_sz = mem64[t0 + sproto.ObjectInfo.size_bytes]
			movi @t0, MAX_READ_FILE_BYTES
			if s_sz >u t0 then
				r0 = 0
				r1 = 0
				goto .done
			end

			a0 := s_sz
			a0 += 1
			invoke alloc
			s_buf := r0

			if s_sz == 0 then
				t0 = 0
				mem8[s_buf] = t0
				r0 := s_buf
				r1 = 0
				goto .done
			end

			// Fast path for >= 16 KiB files: map_file_as_memory -> RO VMO memcpy -> unmap + close
			movi @t0, READ_MMAP_THRESHOLD
			if s_sz >=u t0 then
				t0 = 0
				mem64[stack + frame.vmo_h] = t0
				a0 := s_ch
				addr @a1, hydro_ruby.g_storage_port
				a2 := s_fid
				addr_stack @a3, frame.vmo_h
				invoke storage.map_file_as_memory
				if r0 == err.OK then
					t0 = mem64[stack + frame.vmo_h]
					if t0 ~= 0 then
						movi @t1, typ.PAGE_OFFSET_MASK
						s_aln := s_sz
						s_aln += t1
						movi @t1, typ.PAGE_MASK
						s_aln &= t1

						movi @a0, H_SELF_SPACE
						a1 = 0
						a2 := t0
						a3 = 0
						a4 := s_aln
						a5 = mm.VM_PROT_READ
						invoke usys.u_sys_vm_map
						if r1 == err.OK then
							mem64[stack + frame.mva] = r0
							a1 := r0
							a0 := s_buf
							a2 := s_sz
							while a2 >=u 8 do
								t0 = mem64[a1]
								mem64[a0] = t0
								a0 += 8
								a1 += 8
								a2 -= 8
							end
							while a2 ~= 0 do
								t0 = mem8[a1]
								mem8[a0] = t0
								a0 += 1
								a1 += 1
								a2 -= 1
							end
							a0 = sc.SYS_VM_UNMAP
							movi @a1, H_SELF_SPACE
							a2 = mem64[stack + frame.mva]
							a3 := s_aln
							a4 = 0
							a5 = 0
							invoke usys.u_syscall5

							a0 = sc.SYS_HANDLE_CLOSE
							a1 = mem64[stack + frame.vmo_h]
							a2 = 0
							a3 = 0
							a4 = 0
							a5 = 0
							invoke usys.u_syscall5

							t0 = 0
							mem8[s_buf + s_sz] = t0
							r0 := s_buf
							r1 := s_sz
							goto .done
						end
						a0 = sc.SYS_HANDLE_CLOSE
						a1 = mem64[stack + frame.vmo_h]
						a2 = 0
						a3 = 0
						a4 = 0
						a5 = 0
						invoke usys.u_syscall5
					end
				end
			end

			// Standard chunked read via storage.read_file_bytes
			a0 := s_ch
			addr @a1, hydro_ruby.g_storage_port
			a2 := s_fid
			a3 = 0
			a4 := s_buf
			a5 := s_sz
			invoke storage.read_file_bytes
			if r1 ~= err.OK then
				r0 = 0
				r1 = 0
				goto .done
			end
			t0 = 0
			mem8[s_buf + r0] = t0
			r1 := r0
			r0 := s_buf
		.done:
			if_arch aarch64
				ldp x16, x17, [sp, frame.sv_a64 + 64]
				ldp x14, x15, [sp, frame.sv_a64 + 48]
				ldp x12, x13, [sp, frame.sv_a64 + 32]
				ldp x8, x11, [sp, frame.sv_a64 + 16]
				ldp x6, x7, [sp, frame.sv_a64]
			elseif_arch x86
			end
		end
		ret
	end

align 4
// write_file(arg0=path, arg1=buf, arg2=len) -> ret0=1 on success, 0 on failure
// Atomically writes output file to H_TC_OUT_DIR via storage.write_path_atomic.
write_file:
	do
		let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
		let r0 @ abi.ret0, r1 @ abi.ret1
		let s_ch @ abi.s0, s_rel @ abi.s1, s_rlen @ abi.s2, s_buf @ abi.s3, s_len @ abi.s4
		frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(sv_regs: u64[12]), align 16
			if_arch aarch64
				stp x4, x5, [sp, frame.sv_regs]
				stp x6, x7, [sp, frame.sv_regs + 16]
				stp x8, x11, [sp, frame.sv_regs + 32]
				stp x12, x13, [sp, frame.sv_regs + 48]
				stp x14, x15, [sp, frame.sv_regs + 64]
				stp x16, x17, [sp, frame.sv_regs + 80]
			elseif_arch x86
				mov [rsp + frame.sv_regs], r8
				mov [rsp + frame.sv_regs + 8], r9
			end
			s_buf := a1
			s_len := a2
			a1 = 1
			invoke _resolve_cap_path
			if r0 == 0 then
				r0 = 0
				goto .done
			end
			s_ch := r0
			s_rel := r1

			a0 := s_rel
			invoke strlen
			s_rlen := r0
			if s_rlen == 0 then
				r0 = 0
				goto .done
			end

			a0 := s_ch
			a1 := s_rel
			a2 := s_rlen
			invoke _ensure_parent_dirs
			if r0 ~= err.OK then
				r0 = 0
				goto .done
			end

			a0 := s_ch
			addr @a1, hydro_ruby.g_storage_port
			a2 := s_rel
			a3 := s_rlen
			a4 := s_buf
			a5 := s_len
			invoke storage.write_path_atomic
			if r0 == err.OK then
				r0 = 1
			else
				r0 = 0
			end
		.done:
			if_arch aarch64
				ldp x16, x17, [sp, frame.sv_regs + 80]
				ldp x14, x15, [sp, frame.sv_regs + 64]
				ldp x12, x13, [sp, frame.sv_regs + 48]
				ldp x8, x11, [sp, frame.sv_regs + 32]
				ldp x6, x7, [sp, frame.sv_regs + 16]
				ldp x4, x5, [sp, frame.sv_regs]
			elseif_arch x86
				mov r9, [rsp + frame.sv_regs + 8]
				mov r8, [rsp + frame.sv_regs]
			end
		end
		ret
	end

align 4
// file_exists(arg0=path) -> ret0=1 if exists within capability dir, 0 otherwise
file_exists:
	do
		let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0
		frame save abi.lr, locals(sv_regs: u64[12], info: u8[sproto.ObjectInfo.SIZE]), align 16
			if_arch aarch64
				stp x4, x5, [sp, frame.sv_regs]
				stp x6, x7, [sp, frame.sv_regs + 16]
				stp x8, x11, [sp, frame.sv_regs + 32]
				stp x12, x13, [sp, frame.sv_regs + 48]
				stp x14, x15, [sp, frame.sv_regs + 64]
				stp x16, x17, [sp, frame.sv_regs + 80]
			elseif_arch x86
				mov [rsp + frame.sv_regs], r8
				mov [rsp + frame.sv_regs + 8], r9
			end
			addr_stack @a1, frame.info
			invoke _open_ro_object
			if r0 ~= 0 then
				r0 = 1
			else
				r0 = 0
			end
			if_arch aarch64
				ldp x16, x17, [sp, frame.sv_regs + 80]
				ldp x14, x15, [sp, frame.sv_regs + 64]
				ldp x12, x13, [sp, frame.sv_regs + 48]
				ldp x8, x11, [sp, frame.sv_regs + 32]
				ldp x6, x7, [sp, frame.sv_regs + 16]
				ldp x4, x5, [sp, frame.sv_regs]
			elseif_arch x86
				mov r9, [rsp + frame.sv_regs + 8]
				mov r8, [rsp + frame.sv_regs]
			end
		end
		ret
	end

// readlink_exe(arg0=buf, arg1=cap) -> ret0=0 (disabled on Ruby: no `/proc/self/exe` probing)
readlink_exe:
	do
		let res @ abi.ret0
		res = 0
		ret
	end

// ---- String Comparisons ----

// streq_slice(arg0=p1, arg1=l1, arg2=p2, arg3=l2) -> ret0=1 if equal, 0 otherwise
streq_slice:
	do
		let p1 @ abi.arg0, l1 @ abi.arg1, p2 @ abi.arg2, l2 @ abi.arg3
		let lhs @ abi.arg4, rhs @ abi.arg5, res @ abi.ret0
		if l1 ~= l2 then
			res = 0
			ret
		end
		if l1 == 0 then
			res = 1
			ret
		end
		if p1 == p2 then
			res = 1
			ret
		end
		while l1 >=u 8 do
			lhs = mem64[p1]
			rhs = mem64[p2]
			if lhs ~= rhs then
				res = 0
				ret
			end
			p1 += 8
			p2 += 8
			l1 -= 8
		end
		if l1 >=u 4 then
			lhs:32 = mem32[p1]
			rhs:32 = mem32[p2]
			if lhs:32 ~= rhs:32 then
				res = 0
				ret
			end
			p1 += 4
			p2 += 4
			l1 -= 4
		end
		while l1 ~= 0 do
			lhs = mem8[p1]
			rhs = mem8[p2]
			if lhs:32 ~= rhs:32 then
				res = 0
				ret
			end
			p1 += 1
			p2 += 1
			l1 -= 1
		end
		res = 1
		ret
	end

// streq_cstr(arg0=p1, arg1=l1, arg2=cstr) -> ret0=1 if equal, 0 otherwise
streq_cstr:
	do
		let p1 @ abi.arg0, l1 @ abi.arg1, cstr_p @ abi.arg2
		let lhs @ abi.arg3, rhs @ abi.arg4, tmp @ abi.t0, res @ abi.ret0
		if l1 >=u 8 then
			tmp := cstr_p
			tmp &= 7
			while tmp ~= 0 do
				lhs = mem8[p1]
				rhs = mem8[cstr_p]
				if lhs:32 ~= rhs:32 then
					res = 0
					ret
				end
				if rhs:32 == 0 then
					res = 0
					ret
				end
				p1 += 1
				cstr_p += 1
				l1 -= 1
				if l1 <u 8 then
					break
				end
				tmp := cstr_p
				tmp &= 7
			end
			while l1 >=u 8 do
				lhs = mem64[p1]
				rhs = mem64[cstr_p]
				if lhs ~= rhs then
					res = 0
					ret
				end
				movi @tmp, 0x0101010101010101
				lhs -= tmp
				rhs = ~rhs
				lhs &= rhs
				tmp <<= 7
				lhs &= tmp
				if lhs ~= 0 then
					res = 0
					ret
				end
				p1 += 8
				cstr_p += 8
				l1 -= 8
			end
		end
		while l1 ~= 0 do
			lhs = mem8[p1]
			rhs = mem8[cstr_p]
			if lhs:32 ~= rhs:32 then
				res = 0
				ret
			end
			if rhs:32 == 0 then
				res = 0
				ret
			end
			p1 += 1
			cstr_p += 1
			l1 -= 1
		end
		rhs = mem8[cstr_p]
		if rhs:32 == 0 then
			res = 1
		else
			res = 0
		end
		ret
	end

// ---- Diagnostics ----

// diag_err(arg0=line, arg1=msg_cstr)
diag_err:
	do
		let line @ abi.s0, msg @ abi.s1, src_p @ abi.s2
		let a0 @ abi.arg0, a1 @ abi.arg1, errs @ abi.arg2
		frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
			line = a0
			msg = a1
			errs = mem64[state + defs.State.err_cnt]
			errs += 1
			mem64[state + defs.State.err_cnt] = errs
			src_p = mem64[state + defs.State.src_path]
			if src_p ~= 0 then
				a0 = 2
				a1 = src_p
				invoke write_cstr
				a0 = 2
				addr.near @a1, .s_colon
				invoke write_cstr
				a0 = 2
				a1 = line
				invoke write_u64_fd
				a0 = 2
				addr.near @a1, .s_col_err
				invoke write_cstr
			else
				a0 = 2
				addr.near @a1, .s_err
				invoke write_cstr
			end
			a0 = 2
			a1 = msg
			invoke write_cstr
			a0 = 2
			addr.near @a1, .s_nl
			invoke write_cstr
		end
		ret
	end
.s_colon:   byte ":", 0
.s_col_err: byte ": error: ", 0
.s_err:     byte "error: ", 0
.s_nl:      byte "\n", 0

// ---- Output Buffer Writers ----

align 4
// grow_out(arg0=additional_bytes_needed)
grow_out:
	do
		let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0
		let t0 @ abi.t0
		let s_old @ abi.s0, s_ocap @ abi.s1, s_len @ abi.s2, s_ncap @ abi.s3, s_new @ abi.s4
		frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
			s_old = mem64[state + defs.State.out_buf]
			s_ocap = mem64[state + defs.State.out_cap]
			s_len = mem64[state + defs.State.out_len]
			t0 := s_len
			t0 += a0
			if t0 <u s_len then
				goto .ovf
			end
			s_ncap := s_ocap
			if s_ncap == 0 then
				movi @s_ncap, defs.OUT_INIT_CAP
			end
			while s_ncap <u t0 do
				a1 := s_ncap
				a1 <<= 1
				if a1 <=u s_ncap then
					goto .ovf
				end
				s_ncap := a1
			end
			a0 := s_ncap
			invoke mmap_anon
			s_new := r0
			a0 := s_new
			a1 := s_old
			a2 := s_len
			while a2 >=u 8 do
				t0 = mem64[a1]
				mem64[a0] = t0
				a0 += 8
				a1 += 8
				a2 -= 8
			end
			while a2 ~= 0 do
				t0 = mem8[a1]
				mem8[a0] = t0
				a0 += 1
				a1 += 1
				a2 -= 1
			end
			mem64[state + defs.State.out_buf] = s_new
			mem64[state + defs.State.out_cap] = s_ncap
			a0 := s_old
			a1 := s_ocap
			invoke munmap_anon
			goto .ret
		.ovf:
			a0 = 2
			addr.near @a1, .s_out_ovf
			invoke write_cstr
			a0 = 2
			invoke exit
		.ret:
		end
		ret
	end
.s_out_ovf: byte "fatal: output buffer overflow\n", 0

align 4
// out_bytes(arg0=buf, arg1=len)
out_bytes:
	do
		let src @ abi.arg0, cnt @ abi.arg1, dst @ abi.arg2, cur @ abi.arg3
		let cap @ abi.arg4, end_len @ abi.arg5
		let s_src @ abi.s0, s_cnt @ abi.s1
		dst = mem64[state + defs.State.out_buf]
		cur = mem64[state + defs.State.out_len]
		cap = mem64[state + defs.State.out_cap]
		end_len = cur
		end_len += cnt
		if end_len >=u cur then
			if end_len <=u cap then
				dst += cur
				while cnt >=u 8 do
					cap = mem64[src]
					mem64[dst] = cap
					src += 8
					dst += 8
					cnt -= 8
				end
				while cnt ~= 0 do
					cap = mem8[src]
					mem8[dst] = cap
					src += 1
					dst += 1
					cnt -= 1
				end
				mem64[state + defs.State.out_len] = end_len
				ret
			end
		end
		frame save abi.lr, abi.s0, abi.s1, align 16
			s_src := src
			s_cnt := cnt
			src := s_cnt
			invoke grow_out
			dst = mem64[state + defs.State.out_buf]
			cur = mem64[state + defs.State.out_len]
			end_len := cur
			end_len += s_cnt
			dst += cur
			src := s_src
			cnt := s_cnt
			while cnt >=u 8 do
				cap = mem64[src]
				mem64[dst] = cap
				src += 8
				dst += 8
				cnt -= 8
			end
			while cnt ~= 0 do
				cap = mem8[src]
				mem8[dst] = cap
				src += 1
				dst += 1
				cnt -= 1
			end
			mem64[state + defs.State.out_len] = end_len
		end
		ret
	end

// out_cstr(arg0=cstr)
out_cstr:
	do
		let src @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0
		let dst @ abi.arg2, len @ abi.arg3, cap @ abi.arg4, bval @ abi.arg5
		let s_src @ abi.s0
		bval = mem8[src]
		if bval:32 == 0 then
			ret
		end
		dst = mem64[state + defs.State.out_buf]
		len = mem64[state + defs.State.out_len]
		cap = mem64[state + defs.State.out_cap]
		repeat
			if len >=u cap then
				goto .slow
			end
			mem8[dst + len] = bval
			len += 1
			src += 1
			bval = mem8[src]
		until bval:32 == 0
		mem64[state + defs.State.out_len] = len
		ret
	.slow:
		mem64[state + defs.State.out_len] = len
		frame save abi.lr, abi.s0, align 16
			s_src := src
			invoke strlen
			a1 := r0
			src := s_src
			invoke out_bytes
		end
		ret
	end

// out_ch(arg0=ch)
out_ch:
	do
		let bval @ abi.arg0, buf @ abi.arg1, len @ abi.arg2, cap @ abi.arg3
		let s_ch @ abi.s0
		buf = mem64[state + defs.State.out_buf]
		len = mem64[state + defs.State.out_len]
		cap = mem64[state + defs.State.out_cap]
		if len <u cap then
			mem8[buf + len] = bval
			len += 1
			mem64[state + defs.State.out_len] = len
			ret
		end
		frame save abi.lr, abi.s0, align 16
			s_ch := bval
			bval = 1
			invoke grow_out
			buf = mem64[state + defs.State.out_buf]
			len = mem64[state + defs.State.out_len]
			mem8[buf + len] = s_ch
			len += 1
			mem64[state + defs.State.out_len] = len
		end
		ret
	end

// out_u64(arg0=val)
out_u64:
	do
		let a0 @ abi.arg0, val @ abi.arg1, rem @ abi.arg2, cap @ abi.arg3
		let ptr @ abi.arg4, end_p @ abi.arg5, q @ abi.ret0
		let ten @ abi.t0
		assert_distinct val, q
		assert_distinct val, rem
		assert_distinct ten, q
		assert_distinct ten, rem
		assert_distinct ptr, q
		assert_distinct ptr, rem
		assert_distinct end_p, q
		assert_distinct end_p, rem
		if a0 <u 10 then
			val = mem64[state + defs.State.out_buf]
			rem = mem64[state + defs.State.out_len]
			cap = mem64[state + defs.State.out_cap]
			if rem <u cap then
				a0:32 += '0'
				mem8[val + rem] = a0
				rem += 1
				mem64[state + defs.State.out_len] = rem
				ret
			end
		end
		frame save abi.lr, locals(buf: u8[33]), align 16
			val = a0
			addr_stack @ptr, frame.buf + 32
			end_p = ptr
			ten = 10
			repeat
				if_arch aarch64
					udiv @q, @val, @ten
					msub @rem, @q, @ten, @val
				elseif_arch x86
					mov rax, @val
					xor edx, edx
					div @ten
				end
				rem:32 += '0'
				ptr -= 1
				mem8[ptr] = rem
				val = q
			until val == 0
			a0 = ptr
			end_p -= ptr
			val = end_p
			invoke out_bytes
		end
		ret
	end

// out_i64(arg0=val)
out_i64:
	do
		let a0 @ abi.arg0, val @ abi.s0
		frame save abi.lr, abi.s0, align 16
			val = a0
			if val <s 0 then
				a0:32 = '-'
				invoke out_ch
				val = -val
			end
			a0 = val
			invoke out_u64
		end
		ret
	end

// out_nl()
out_nl:
	do
		let a0 @ abi.arg0
		a0:32 = 10
		tail_invoke out_ch
	end
