// user/shell/files.asm — Dual-Arch Storage Protocol v1 Client Adapter (Zero-Byte-On-Import, 100% PIC)
// Communicates with userspace storage.exe over Slot 7 (`fs_root_h`, Storage Protocol v1 ChannelEnd)
// using `user/lib/storage.asm` and a dedicated private Port slot (`fs_port_h`).

import "l0/types.asm" as typ
import "l0/errors.asm" as err
import "std/mem.asm" as mem
import "user/lib/console.asm" as ucon
import "user/lib/storage.asm" as storage
import "user/gfs/protocol/storage_protocol.asm" as sproto

FS_DIR_BUF_BYTES  = 3824

region rodata
    fs_str_dir_suf:  byte "/\n", 0
    fs_str_sz_pre:   byte " (", 0
    fs_str_sz_suf:   byte " B)\n", 0
end

region bss, write, nobits, align=16
    fs_root_h:       reserve u64
    fs_port_h:       reserve u64
    fs_ready:        reserve u64
    fs_dents:        reserve u8[FS_DIR_BUF_BYTES]
    fs_vinfo:        reserve u8[sproto.VolumeInfo.SIZE]
    fs_oinfo:        reserve u8[sproto.ObjectInfo.SIZE]
    fs_cursor:       reserve u8[sproto.DirectoryCursor.SIZE]
    fs_ren_args:     reserve u8[storage.StorageRenameArgs.SIZE]
end

region text, exec, align=16

    // fs_is_ready() -> ret0 = 1 if storage.exe ChannelEnd is mounted & ready, else 0
    align 4
    fs_is_ready:
        do
            let r0 @ abi.ret0, t0 @ abi.t0
            addr @t0, fs_ready
            r0 = mem64[t0]
            ret
        end

    // fs_init(arg0=root_chan_h) -> ret0 = err.OK (0) or negative err
    // Verifies live Storage Protocol v1 connectivity via get_volume_info.
    align 4
    fs_init:
        do
            let chan_h @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                chan_h = a0
                t1 = 0
                addr @t0, fs_ready
                mem64[t0] = t1
                addr @t0, fs_root_h
                mem64[t0] = t1
                addr @t0, fs_port_h
                mem64[t0] = t1

                if chan_h == 0 then
                    r0 = err.ERR_BAD_HANDLE
                    goto .done
                end

                a0 := chan_h
                addr @a1, fs_port_h
                addr @a2, fs_vinfo
                invoke storage.get_volume_info
                if r0 ~= err.OK then
                    goto .done
                end

                addr @t0, fs_root_h
                mem64[t0] = chan_h
                addr @t0, fs_ready
                t1 = 1
                mem64[t0] = t1
                r0 = err.OK
            .done:
            end
            ret
        end

    // fs_validate_path(arg0=ptr, arg1=len) -> ret0 = 1 (valid) or 0 (invalid)
    // Allows arbitrary-length filenames and paths; rejects empty, leading '/', trailing '/',
    // '//', '.' or '..' components, and embedded NUL bytes.
    align 4
    fs_validate_path:
        do
            let ptr @ abi.arg0, plen @ abi.arg1
            let i @ abi.arg2, cstart @ abi.arg3, clen @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if ptr == 0 then
                r0 = 0
                ret
            end
            if plen == 0 then
                r0 = 0
                ret
            end
            // Reject leading '/'
            t0 = mem8[ptr]
            if t0 == '/' then
                r0 = 0
                ret
            end
            // Reject trailing '/'
            t1 = plen
            t1 -= 1
            t0 = mem8[ptr + t1]
            if t0 == '/' then
                r0 = 0
                ret
            end

            i = 0
            cstart = 0
            clen = 0
            while i <u plen do
                t0 = mem8[ptr + i]
                if t0 == 0 then
                    r0 = 0
                    ret
                end
                if t0 == '/' then
                    // Reject '//'
                    if clen == 0 then
                        r0 = 0
                        ret
                    end
                    // Reject '.' and '..'
                    if clen == 1 then
                        t1 = mem8[ptr + cstart]
                        if t1 == '.' then
                            r0 = 0
                            ret
                        end
                    elseif clen == 2 then
                        t1 = mem8[ptr + cstart]
                        if t1 == '.' then
                            t1 = ptr
                            t1 += cstart
                            t1 = mem8[t1 + 1]
                            if t1 == '.' then
                                r0 = 0
                                ret
                            end
                        end
                    end
                    cstart = i
                    cstart += 1
                    clen = 0
                else
                    clen += 1
                end
                i += 1
            end

            // Validate final component
            if clen == 0 then
                r0 = 0
                ret
            end
            if clen == 1 then
                t1 = mem8[ptr + cstart]
                if t1 == '.' then
                    r0 = 0
                    ret
                end
            elseif clen == 2 then
                t1 = mem8[ptr + cstart]
                if t1 == '.' then
                    t1 = ptr
                    t1 += cstart
                    t1 = mem8[t1 + 1]
                    if t1 == '.' then
                        r0 = 0
                        ret
                    end
                end
            end
            r0 = 1
            ret
        end

    // Internal helper: fs_resolve_parent(a0=path_ptr, a1=path_len, a2=out_leaf_ptr, a3=out_leaf_len)
    //   -> (ret0=parent_dir_object_id (0 = session root), ret1=err.OK or negative err)
    align 4
    fs_resolve_parent:
        do
            let p_ptr @ abi.s0, p_len @ abi.s1, out_lp @ abi.s2, out_ll @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                p_ptr := a0
                p_len := a1
                out_lp := a2
                out_ll := a3

                a0 := p_ptr
                a1 := p_len
                invoke storage.split_parent_leaf
                if r0 == 0 then
                    if r1 == 0 then
                        mem64[out_lp] = p_ptr
                        mem64[out_ll] = p_len
                        r0 = 0
                        r1 = err.OK
                        goto .done
                    end
                end

                t0 := p_ptr
                t0 += r1
                mem64[out_lp] = t0
                t0 := p_len
                t0 -= r1
                mem64[out_ll] = t0

                a4 := r0
                addr @t0, fs_root_h
                a0 = mem64[t0]
                addr @a1, fs_port_h
                a2 = 0
                a3 := p_ptr
                addr @a5, fs_oinfo
                invoke storage.open_path
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end
                addr @t0, fs_oinfo
                t1 = mem16[t0 + sproto.ObjectInfo.kind]
                if t1 ~= sproto.OBJECT_KIND_DIRECTORY then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end
                r0 = mem64[t0 + sproto.ObjectInfo.object_id]
                r1 = err.OK
            .done:
            end
            ret
        end

    // Internal helper: fs_append_bytes(a0=dst, a1=wpos, a2=cap, a3=src, a4=slen) -> r0=new_wpos
    align 4
    fs_append_bytes:
        do
            let dst @ abi.arg0, wpos @ abi.arg1, cap @ abi.arg2, src @ abi.arg3, slen @ abi.arg4
            let r0 @ abi.ret0, i @ abi.arg5, t0 @ abi.t0
            i = 0
            while i <u slen do
                if wpos >=u cap then
                    break
                end
                t0 = mem8[src + i]
                mem8[dst + wpos] = t0
                wpos += 1
                i += 1
            end
            r0 := wpos
            ret
        end

    // Internal helper: fs_append_cstr(a0=dst, a1=wpos, a2=cap, a3=cstr) -> r0=new_wpos
    align 4
    fs_append_cstr:
        do
            let dst @ abi.arg0, wpos @ abi.arg1, cap @ abi.arg2, src @ abi.arg3
            let r0 @ abi.ret0, i @ abi.arg4, t0 @ abi.t0
            i = 0
            while wpos <u cap do
                t0 = mem8[src + i]
                if t0 == 0 then
                    break
                end
                mem8[dst + wpos] = t0
                wpos += 1
                i += 1
            end
            r0 := wpos
            ret
        end

    // Internal helper: fs_append_u64(a0=dst, a1=wpos, a2=cap, a3=val) -> r0=new_wpos
    align 4
    fs_append_u64:
        do
            let dst @ abi.s0, wpos @ abi.s1, cap @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(tmp: u8[32]), align 16
                dst := a0
                wpos := a1
                cap := a2
                a0 := a3
                addr_stack @a1, frame.tmp
                invoke ucon.u64_to_dec
                a4 := r0
                a0 := dst
                a1 := wpos
                a2 := cap
                addr_stack @a3, frame.tmp
                invoke fs_append_bytes
            end
            ret
        end

    // fs_list_dir(arg0=folder_ptr, arg1=folder_len, arg2=out_buf, arg3=out_cap) -> (ret0=bytes_written, ret1=err)
    // Paginates arbitrary-size directories and arbitrary-length UTF-8 names via Storage Protocol v1.
    align 4
    fs_list_dir:
        do
            let obuf @ abi.s0, ocap @ abi.s1, dir_id @ abi.s2, wpos @ abi.s3, off @ abi.s4, page_len @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(fp: u64, fl: u64, ilen: u64, ent_p: u64, fsz: u64), align 16
                mem64[stack + frame.fp] = a0
                mem64[stack + frame.fl] = a1
                obuf = a2
                ocap = a3
                wpos = 0
                dir_id = 0

                addr @t0, fs_ready
                t0 = mem64[t0]
                if t0 == 0 then
                    r0 = 0
                    r1 = err.ERR_UNSUPPORTED
                    goto .done
                end

                // Strip optional leading '/' so "/" -> session root (0) and "/notes" -> "notes"
                a0 = mem64[stack + frame.fp]
                a1 = mem64[stack + frame.fl]
                if a1 ~= 0 then
                    t0 = mem8[a0]
                    if t0 == '/' then
                        a0 += 1
                        a1 -= 1
                        mem64[stack + frame.fp] = a0
                        mem64[stack + frame.fl] = a1
                    end
                end
                if a1 ~= 0 then
                    invoke fs_validate_path
                    if r0 == 0 then
                        r0 = 0
                        r1 = err.ERR_INVAL
                        goto .done
                    end
                    addr @t0, fs_root_h
                    a0 = mem64[t0]
                    addr @a1, fs_port_h
                    a2 = 0
                    a3 = mem64[stack + frame.fp]
                    a4 = mem64[stack + frame.fl]
                    addr @a5, fs_oinfo
                    invoke storage.open_path
                    if r0 ~= err.OK then
                        r1 := r0
                        r0 = 0
                        goto .done
                    end
                    addr @t0, fs_oinfo
                    t1 = mem16[t0 + sproto.ObjectInfo.kind]
                    if t1 ~= sproto.OBJECT_KIND_DIRECTORY then
                        r0 = 0
                        r1 = err.ERR_INVAL
                        goto .done
                    end
                    dir_id = mem64[t0 + sproto.ObjectInfo.object_id]
                end

                // Reset pagination cursor to 0
                addr @t0, fs_cursor
                t1 = 0
                mem64[t0 + sproto.DirectoryCursor.primary] = t1
                mem64[t0 + sproto.DirectoryCursor.secondary] = t1

            .page_loop:
                addr @t0, fs_root_h
                a0 = mem64[t0]
                addr @a1, fs_port_h
                a2 := dir_id
                addr @a3, fs_cursor
                addr @a4, fs_dents
                movi @a5, FS_DIR_BUF_BYTES
                invoke storage.list_directory
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                page_len := r0
                if page_len == 0 then
                    goto .list_done
                end

                off = 0
            .ent_loop:
                t0 := off
                t0 += sproto.DirectoryListEntry.SIZE
                if t0 >u page_len then
                    goto .page_next
                end

                addr @t0, fs_dents
                t0 += off
                mem64[stack + frame.ent_p] = t0

                t1:32 = mem32[t0 + sproto.DirectoryListEntry.inline_name_bytes]
                mem64[stack + frame.ilen] = t1
                a0 := off
                a0 += sproto.DirectoryListEntry.SIZE
                a0 += t1
                if a0 >u page_len then
                    goto .page_next
                end

                // Append <name>
                a0 := obuf
                a1 := wpos
                a2 := ocap
                a3 := t0
                a3 += sproto.DirectoryListEntry.SIZE
                a4 := t1
                invoke fs_append_bytes
                wpos = r0

                t0 = mem64[stack + frame.ent_p]
                t1 = mem16[t0 + sproto.DirectoryListEntry.kind]
                if t1 == sproto.OBJECT_KIND_DIRECTORY then
                    a0 := obuf
                    a1 := wpos
                    a2 := ocap
                    addr @a3, fs_str_dir_suf
                    invoke fs_append_cstr
                    wpos = r0
                else
                    // Query exact file size via get_object_info(child_object_id)
                    t1 = 0
                    mem64[stack + frame.fsz] = t1
                    a2 = mem64[t0 + sproto.DirectoryListEntry.object_id]
                    addr @t1, fs_root_h
                    a0 = mem64[t1]
                    addr @a1, fs_port_h
                    addr @a3, fs_oinfo
                    invoke storage.get_object_info
                    if r0 == err.OK then
                        addr @t0, fs_oinfo
                        t1 = mem64[t0 + sproto.ObjectInfo.size_bytes]
                        mem64[stack + frame.fsz] = t1
                    end

                    a0 := obuf
                    a1 := wpos
                    a2 := ocap
                    addr @a3, fs_str_sz_pre
                    invoke fs_append_cstr
                    wpos = r0

                    a0 := obuf
                    a1 := wpos
                    a2 := ocap
                    a3 = mem64[stack + frame.fsz]
                    invoke fs_append_u64
                    wpos = r0

                    a0 := obuf
                    a1 := wpos
                    a2 := ocap
                    addr @a3, fs_str_sz_suf
                    invoke fs_append_cstr
                    wpos = r0
                end

                // Advance off by 32 + align_up_8(inline_name_bytes)
                t0 = mem64[stack + frame.ilen]
                t0 += 7
                movi @t1, ~7
                t0 &= t1
                off += sproto.DirectoryListEntry.SIZE
                off += t0
                goto .ent_loop

            .page_next:
                addr @t0, fs_cursor
                a0 = mem64[t0 + sproto.DirectoryCursor.primary]
                a1 = mem64[t0 + sproto.DirectoryCursor.secondary]
                a0 |= a1
                if a0 ~= 0 then
                    goto .page_loop
                end

            .list_done:
                r0 := wpos
                r1 = err.OK
            .done:
            end
            ret
        end

    // fs_list(arg0=out_buf, arg1=out_cap) -> (ret0=bytes_written, ret1=err)
    align 4
    fs_list:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            frame save abi.lr, align 16
                a3 := a1
                a2 := a0
                a0 = 0
                a1 = 0
                invoke fs_list_dir
            end
            ret
        end

    // fs_read(arg0=path, arg1=plen, arg2=out_buf, arg3=out_cap) -> (ret0=bytes_read, ret1=err)
    // Resolves path via Storage Protocol v1 open_path and reads min(size_bytes, out_cap) bytes.
    align 4
    fs_read:
        do
            let p_ptr @ abi.s0, p_len @ abi.s1, obuf @ abi.s2, ocap @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                p_ptr = a0
                p_len = a1
                obuf = a2
                ocap = a3

                addr @t0, fs_ready
                t0 = mem64[t0]
                if t0 == 0 then
                    r0 = 0
                    r1 = err.ERR_UNSUPPORTED
                    goto .done
                end

                a0 := p_ptr
                a1 := p_len
                invoke fs_validate_path
                if r0 == 0 then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end

                addr @t0, fs_root_h
                a0 = mem64[t0]
                addr @a1, fs_port_h
                a2 = 0
                a3 := p_ptr
                a4 := p_len
                addr @a5, fs_oinfo
                invoke storage.open_path
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end

                addr @t0, fs_oinfo
                t1 = mem16[t0 + sproto.ObjectInfo.kind]
                if t1 ~= sproto.OBJECT_KIND_FILE then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end

                a5 = mem64[t0 + sproto.ObjectInfo.size_bytes]
                if a5 == 0 then
                    r0 = 0
                    r1 = err.OK
                    goto .done
                end
                if ocap == 0 then
                    r0 = 0
                    r1 = err.OK
                    goto .done
                end
                if a5 >u ocap then
                    a5 := ocap
                end

                a2 = mem64[t0 + sproto.ObjectInfo.object_id]
                addr @t0, fs_root_h
                a0 = mem64[t0]
                addr @a1, fs_port_h
                a3 = 0
                a4 := obuf
                invoke storage.read_file_bytes
            .done:
            end
            ret
        end

    // fs_write(arg0=path, arg1=plen, arg2=data, arg3=dlen) -> ret0 = err.OK (0) or negative err
    // Transactional atomic create/overwrite via Storage Protocol v1 write_path_atomic.
    align 4
    fs_write:
        do
            let p_ptr @ abi.s0, p_len @ abi.s1, d_ptr @ abi.s2, d_len @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                p_ptr = a0
                p_len = a1
                d_ptr = a2
                d_len = a3

                addr @t0, fs_ready
                t0 = mem64[t0]
                if t0 == 0 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end

                a0 := p_ptr
                a1 := p_len
                invoke fs_validate_path
                if r0 == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                addr @t0, fs_root_h
                a0 = mem64[t0]
                addr @a1, fs_port_h
                a2 := p_ptr
                a3 := p_len
                a4 := d_ptr
                a5 := d_len
                invoke storage.write_path_atomic
            .done:
            end
            ret
        end

    // fs_rm(arg0=path, arg1=plen) -> ret0 = err.OK (0) or negative err
    // Atomically unlinks a file or empty directory via Storage Protocol v1 delete_child.
    align 4
    fs_rm:
        do
            let p_ptr @ abi.s0, p_len @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, locals(leaf_p: u64, leaf_l: u64), align 16
                p_ptr = a0
                p_len = a1

                addr @t0, fs_ready
                t0 = mem64[t0]
                if t0 == 0 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end

                a0 := p_ptr
                a1 := p_len
                invoke fs_validate_path
                if r0 == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                a0 := p_ptr
                a1 := p_len
                addr_stack @a2, frame.leaf_p
                addr_stack @a3, frame.leaf_l
                invoke fs_resolve_parent
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end

                a2 := r0
                addr @t0, fs_root_h
                a0 = mem64[t0]
                addr @a1, fs_port_h
                a3 = mem64[stack + frame.leaf_p]
                a4 = mem64[stack + frame.leaf_l]
                invoke storage.delete_child
            .done:
            end
            ret
        end

    // fs_mkdir(arg0=path, arg1=plen) -> ret0 = err.OK (0) or negative err
    // Creates a folder under root or an existing parent folder via Storage Protocol v1 create_object.
    align 4
    fs_mkdir:
        do
            let p_ptr @ abi.s0, p_len @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, locals(leaf_p: u64, leaf_l: u64), align 16
                p_ptr = a0
                p_len = a1

                addr @t0, fs_ready
                t0 = mem64[t0]
                if t0 == 0 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end

                a0 := p_ptr
                a1 := p_len
                invoke fs_validate_path
                if r0 == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                a0 := p_ptr
                a1 := p_len
                addr_stack @a2, frame.leaf_p
                addr_stack @a3, frame.leaf_l
                invoke fs_resolve_parent
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end

                a2 := r0
                addr @t0, fs_root_h
                a0 = mem64[t0]
                addr @a1, fs_port_h
                a3 = sproto.OBJECT_KIND_DIRECTORY
                a4 = mem64[stack + frame.leaf_p]
                a5 = mem64[stack + frame.leaf_l]
                invoke storage.create_object
                r0 := r1
            .done:
            end
            ret
        end

    // fs_rename(arg0=path, arg1=plen, arg2=new_name, arg3=nlen) -> ret0 = err.OK (0) or negative err
    // Atomically renames a file or folder within its parent folder (never overwrites existing siblings).
    align 4
    fs_rename:
        do
            let p_ptr @ abi.s0, p_len @ abi.s1, n_ptr @ abi.s2, n_len @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(leaf_p: u64, leaf_l: u64), align 16
                p_ptr = a0
                p_len = a1
                n_ptr = a2
                n_len = a3

                addr @t0, fs_ready
                t0 = mem64[t0]
                if t0 == 0 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end

                a0 := p_ptr
                a1 := p_len
                invoke fs_validate_path
                if r0 == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                // Validate new_name is a single valid component (no '/')
                a0 := n_ptr
                a1 := n_len
                invoke fs_validate_path
                if r0 == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                a0 := n_ptr
                a1 := n_len
                invoke storage.split_parent_leaf
                if r0 ~= 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                a0 := p_ptr
                a1 := p_len
                addr_stack @a2, frame.leaf_p
                addr_stack @a3, frame.leaf_l
                invoke fs_resolve_parent
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end

                addr @t0, fs_ren_args
                mem64[t0 + storage.StorageRenameArgs.src_parent_id] = r0
                t1 = mem64[stack + frame.leaf_p]
                mem64[t0 + storage.StorageRenameArgs.src_name_ptr] = t1
                t1 = mem64[stack + frame.leaf_l]
                mem64[t0 + storage.StorageRenameArgs.src_name_bytes] = t1
                mem64[t0 + storage.StorageRenameArgs.dst_parent_id] = r0
                mem64[t0 + storage.StorageRenameArgs.dst_name_ptr] = n_ptr
                mem64[t0 + storage.StorageRenameArgs.dst_name_bytes] = n_len

                addr @t1, fs_root_h
                a0 = mem64[t1]
                addr @a1, fs_port_h
                a2 := t0
                invoke storage.rename_child
            .done:
            end
            ret
        end

end
