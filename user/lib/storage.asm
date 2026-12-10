// user/lib/storage.asm — Unified Dual-Arch Storage Protocol v1 Client Library (0 bytes emitted on import)
// Dual-Arch (`sysv_x64` + `aapcs64`), 100% PIC, `--no-simd`, `contract`-proven.
//
// Namespace-local plain-English API (`import "user/lib/storage.asm" as storage`):
//   Path & Port Helpers:
//     storage.ensure_port(port_slot_ptr) -> port_h
//     storage.strip_slashes(ptr, len) -> (new_ptr, new_len)
//     storage.split_parent_leaf(ptr, len) -> (parent_len, leaf_off)
//   Storage Protocol v1 Client Operations:
//     storage.rpc_exchange(call_ptr) -> i32
//     storage.get_volume_info(channel_h, port_slot_ptr, out_volume_info) -> i32
//     storage.get_object_info(channel_h, port_slot_ptr, object_id, out_object_info) -> i32
//     storage.open_path(channel_h, port_slot_ptr, base_object_id, path_ptr, path_bytes, out_object_info) -> i32
//     storage.list_directory(channel_h, port_slot_ptr, dir_id, cursor_ptr, out_buf, out_cap) -> (bytes_written, status)
//     storage.map_file_as_memory(channel_h, port_slot_ptr, file_id, out_vmo_h) -> i32
//     storage.create_object(channel_h, port_slot_ptr, parent_id, kind, name_ptr, name_bytes) -> (object_id, status)
//     storage.create_object_in_tx(channel_h, port_slot_ptr, tx_id, parent_id, kind, name_span_ptr) -> (object_id, status)
//     storage.delete_child(channel_h, port_slot_ptr, parent_id, name_ptr, name_bytes) -> i32
//     storage.rename_child(channel_h, port_slot_ptr, args_ptr) -> i32
//     storage.rename_child_with_flags(channel_h, port_slot_ptr, args_ptr, tx_id, rename_flags) -> i32
//     storage.derive_root(channel_h, port_slot_ptr, anchor_object_id, rights_mask) -> (new_client_channel_h, status)
//     storage.transaction_begin(channel_h, port_slot_ptr) -> (tx_id, status)
//     storage.transaction_commit(channel_h, port_slot_ptr, tx_id) -> i32
//     storage.transaction_abort(channel_h, port_slot_ptr, tx_id) -> i32
//     storage.read_file_bytes(channel_h, port_slot_ptr, file_id, file_offset, out_buf, byte_count) -> (bytes_read, status)
//     storage.write_file_bytes(channel_h, port_slot_ptr, file_id, file_offset, data_ptr, data_bytes) -> i32
//     storage.write_file_bytes_in_tx(channel_h, port_slot_ptr, tx_id, file_id, file_offset, data_span_ptr) -> i32
//     storage.set_file_size(channel_h, port_slot_ptr, file_id, new_size_bytes) -> i32
//     storage.set_file_size_in_tx(channel_h, port_slot_ptr, tx_id, file_id, new_size_bytes) -> i32
//     storage.write_path_atomic(channel_h, port_slot_ptr, path_ptr, path_bytes, data_ptr, data_bytes) -> i32
//     storage.snapshot_create(channel_h, port_slot_ptr, name_ptr, name_bytes) -> (snapshot_id, status)
//     storage.snapshot_delete(channel_h, port_slot_ptr, snapshot_id) -> i32
//     storage.snapshot_list(channel_h, port_slot_ptr, out_buf, out_cap) -> (count, bytes_or_err)
//     storage.snapshot_rollback_subtree(channel_h, port_slot_ptr, snapshot_id, path_ptr, path_bytes) -> i32
//     storage.flush_volume(channel_h, port_slot_ptr) -> i32
//     storage.unmount_volume(channel_h, port_slot_ptr) -> i32

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/sys_types.asm" as st
import "l0/ipc_types.asm" as ipc
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "user/lib/system_calls.asm" as usys
import "user/gfs/protocol/storage_protocol.asm" as proto

if_arch x86
    bits 64
end

HANDLE_SELF_SPACE         = (1 << 16) | 1
HANDLE_SELF_JOB           = (1 << 16) | 2

PROTOCOL_MAGIC_U64        = 0x313030524f545347    // "GSTOR001" LE
INLINE_CHUNK_MAX          = 3700                  // <= 3840 - 64 fixed request header
TEMP_SLAB_MAX_BYTES       = 262144                // 256 KiB reusable slab window for large transfers
TRANSFER_FLAG_EOF         = 1 << 1                // TransferReply.flags END_OF_FILE
DERIVE_CHANNEL_DEPTH      = 16

// ---- Public Client Structures (layout=c, Exact Size Proofs) ----

struct StorageRpcCall, layout=c
    channel_h:      u64                           // +0x00  Storage Protocol v1 ChannelEnd handle
    port_slot_ptr:  u64                           // +0x08  optional *u64 Port handle slot
    request_ptr:    u64                           // +0x10  *const u8 framed MessageHeader + payload
    request_bytes:  u64                           // +0x18  total framed request byte length
    send_handle:    u64                           // +0x20  optional Handle moved via GRANT_MOVE (0 = none)
    reply_ptr:      u64                           // +0x28  *u8 reply buffer
    reply_capacity: u64                           // +0x30  reply buffer capacity (>= 48)
    reply_bytes:    u64                           // +0x38  OUT: received reply byte count
    recv_handle:    u64                           // +0x40  OUT: received moved Handle (0 = none)
end
assert StorageRpcCall.SIZE == 72

struct StorageRenameArgs, layout=c
    src_parent_id:  u64                           // +0x00  source parent directory object_id (0 = session root)
    src_name_ptr:   u64                           // +0x08  *const u8 source child name
    src_name_bytes: u64                           // +0x10  source child name byte length
    dst_parent_id:  u64                           // +0x18  destination parent directory object_id (0 = session root)
    dst_name_ptr:   u64                           // +0x20  *const u8 destination child name
    dst_name_bytes: u64                           // +0x28  destination child name byte length
end
assert StorageRenameArgs.SIZE == 48

struct StorageByteSpan, layout=c
    data:           u64                           // +0x00  *const u8 byte pointer
    byte_count:     u64                           // +0x08  byte length
end
assert StorageByteSpan.SIZE == 16

// ---- Machine-Checked Contracts ----

contract copy_bytes_local
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract align_up_page_local
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.ret0, abi.t0, flags
    stack_max 0
    stack_net 0
end

contract init_req_header
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   none
    clobbers  abi.t0, flags
    stack_max 0
    stack_net 0
end

contract wait_channel_signal
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

// hydro: function ensure_port(port_slot_ptr: *u64): u64
contract ensure_port
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 64
    stack_net 0
end

// hydro: function strip_slashes(ptr: *const u8, len: u64): (u64, u64)
contract strip_slashes
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0, abi.ret1
    clobbers  abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// hydro: function split_parent_leaf(ptr: *const u8, len: u64): (u64, u64)
contract split_parent_leaf
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0, abi.ret1
    clobbers  abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// hydro: function rpc_exchange(call: *StorageRpcCall): i32
contract rpc_exchange
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 576
    stack_net 0
end

contract register_temp_slab
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 1024
    stack_net 0
end

contract unregister_temp_slab
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 1024
    stack_net 0
end

// hydro: function get_volume_info(channel_h: u64, port_slot_ptr: *u64, out_volume_info: *u8): i32
contract get_volume_info
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 1280
    stack_net 0
end

// hydro: function get_object_info(channel_h: u64, port_slot_ptr: *u64, object_id: u64, out_object_info: *u8): i32
contract get_object_info
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 1280
    stack_net 0
end

contract open_child_single
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 5632
    stack_net 0
end

// hydro: function open_path(channel_h: u64, port_slot_ptr: *u64, base_object_id: u64, path_ptr: *const u8, path_bytes: u64, out_object_info: *u8): i32
contract open_path
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 6144
    stack_net 0
end

// hydro: function list_directory(channel_h: u64, port_slot_ptr: *u64, dir_id: u64, cursor_ptr: *u8, out_buf: *u8, out_cap: u64): (u64, i32)
contract list_directory
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 5632
    stack_net 0
end

// hydro: function map_file_as_memory(channel_h: u64, port_slot_ptr: *u64, file_id: u64, out_vmo_h: *u64): i32
contract map_file_as_memory
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 1024
    stack_net 0
end

// hydro: function create_object_in_tx(channel_h: u64, port_slot_ptr: *u64, tx_id: u64, parent_id: u64, kind: u64, name_span_ptr: *const StorageByteSpan): (u64, i32)
contract create_object_in_tx
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 5632
    stack_net 0
end

// hydro: function create_object(channel_h: u64, port_slot_ptr: *u64, parent_id: u64, kind: u64, name_ptr: *const u8, name_bytes: u64): (u64, i32)
contract create_object
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 5888
    stack_net 0
end

// hydro: function delete_child(channel_h: u64, port_slot_ptr: *u64, parent_id: u64, name_ptr: *const u8, name_bytes: u64): i32
contract delete_child
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 5632
    stack_net 0
end

// hydro: function rename_child_with_flags(channel_h: u64, port_slot_ptr: *u64, args: *const StorageRenameArgs, tx_id: u64, rename_flags: u64): i32
contract rename_child_with_flags
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 5632
    stack_net 0
end

// hydro: function rename_child(channel_h: u64, port_slot_ptr: *u64, args: *const StorageRenameArgs): i32
contract rename_child
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 5632
    stack_net 0
end

// hydro: function derive_root(channel_h: u64, port_slot_ptr: *u64, anchor_object_id: u64, rights_mask: u64): (u64, i32)
contract derive_root
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 1024
    stack_net 0
end

// hydro: function transaction_begin(channel_h: u64, port_slot_ptr: *u64): (u64, i32)
contract transaction_begin
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 1024
    stack_net 0
end

// hydro: function transaction_commit(channel_h: u64, port_slot_ptr: *u64, tx_id: u64): i32
contract transaction_commit
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 1024
    stack_net 0
end

// hydro: function transaction_abort(channel_h: u64, port_slot_ptr: *u64, tx_id: u64): i32
contract transaction_abort
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 1024
    stack_net 0
end

// hydro: function read_file_bytes(channel_h: u64, port_slot_ptr: *u64, file_id: u64, file_offset: u64, out_buf: *u8, byte_count: u64): (u64, i32)
contract read_file_bytes
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 5632
    stack_net 0
end

// hydro: function write_file_bytes_in_tx(channel_h: u64, port_slot_ptr: *u64, tx_id: u64, file_id: u64, file_offset: u64, data_span_ptr: *const StorageByteSpan): i32
contract write_file_bytes_in_tx
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 6144
    stack_net 0
end

// hydro: function write_file_bytes(channel_h: u64, port_slot_ptr: *u64, file_id: u64, file_offset: u64, data_ptr: *const u8, data_bytes: u64): i32
contract write_file_bytes
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 6400
    stack_net 0
end

// hydro: function set_file_size_in_tx(channel_h: u64, port_slot_ptr: *u64, tx_id: u64, file_id: u64, new_size_bytes: u64): i32
contract set_file_size_in_tx
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 1280
    stack_net 0
end

// hydro: function set_file_size(channel_h: u64, port_slot_ptr: *u64, file_id: u64, new_size_bytes: u64): i32
contract set_file_size
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 1408
    stack_net 0
end

// hydro: function write_path_atomic(channel_h: u64, port_slot_ptr: *u64, path_ptr: *const u8, path_bytes: u64, data_ptr: *const u8, data_bytes: u64): i32
contract write_path_atomic
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 7168
    stack_net 0
end

// hydro: function snapshot_create(channel_h: u64, port_slot_ptr: *u64, name_ptr: *const u8, name_bytes: u64): (u64, i32)
contract snapshot_create
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 1280
    stack_net 0
end

// hydro: function snapshot_delete(channel_h: u64, port_slot_ptr: *u64, snapshot_id: u64): i32
contract snapshot_delete
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 1024
    stack_net 0
end

// hydro: function snapshot_list(channel_h: u64, port_slot_ptr: *u64, out_buf: *u8, out_cap: u64): (u64, i64)
contract snapshot_list
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 5632
    stack_net 0
end

// hydro: function snapshot_rollback_subtree(channel_h: u64, port_slot_ptr: *u64, snapshot_id: u64, path_ptr: *const u8, path_bytes: u64): i32
contract snapshot_rollback_subtree
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 5632
    stack_net 0
end

// hydro: function flush_volume(channel_h: u64, port_slot_ptr: *u64): i32
contract flush_volume
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 1024
    stack_net 0
end

// hydro: function unmount_volume(channel_h: u64, port_slot_ptr: *u64): i32
contract unmount_volume
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 1024
    stack_net 0
end

region text, align=16

    // ========================================================================
    // Internal Self-Contained Helpers (Zero External Emit Dependencies)
    // ========================================================================

    align 4
    copy_bytes_local:
        do
            let dst @ abi.arg0, src @ abi.arg1, len @ abi.arg2
            let idx @ abi.t0, b @ abi.t1
            idx = 0
            while idx <u len do
                b = mem8[src + idx]
                mem8[dst + idx] = b
                idx += 1
            end
            ret
        end

    align 4
    align_up_page_local:
        do
            let n @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0
            if n == 0 then
                movi @r0, typ.PAGE_SIZE
                ret
            end
            movi @t0, typ.PAGE_OFFSET_MASK
            r0 := n
            r0 += t0
            movi @t0, typ.PAGE_MASK
            r0 &= t0
            ret
        end

    // init_req_header(buf, object_id, tx_id, operation, flags, payload_bytes)
    align 4
    init_req_header:
        do
            let buf @ abi.arg0, oid @ abi.arg1, tx @ abi.arg2, op @ abi.arg3, flg @ abi.arg4, plen @ abi.arg5
            let t0 @ abi.t0
            movi @t0, PROTOCOL_MAGIC_U64
            mem64[buf + proto.MessageHeader.magic] = t0
            t0 = 1
            mem64[buf + proto.MessageHeader.request_id] = t0
            mem64[buf + proto.MessageHeader.object_id] = oid
            mem64[buf + proto.MessageHeader.transaction_id] = tx
            mem16[buf + proto.MessageHeader.operation] = op
            mem16[buf + proto.MessageHeader.flags] = flg
            t0 = 0
            mem32[buf + proto.MessageHeader.status] = t0:32
            mem32[buf + proto.MessageHeader.payload_bytes] = plen:32
            mem32[buf + proto.MessageHeader.auxiliary] = t0:32
            ret
        end

    // wait_channel_signal(channel_h, sig_mask) -> (ret0 = err.OK or negative err, ret1 = ready_sig_mask)
    // Uses a scoped 2-slot Port so persistent kernel PortBindRec / cq_reserved credits are never leaked.
    align 4
    wait_channel_signal:
        do
            let ch_h @ abi.s0, sigs @ abi.s1, port_h @ abi.s2, res_err @ abi.s3, ready_mask @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ev: u8[ipc.PortEvent.SIZE]), align 16
                ch_h := a0
                sigs := a1
                port_h = 0
                ready_mask = 0

                a0 = sc.SYS_PORT_CREATE
                movi @a1, HANDLE_SELF_JOB
                a2 = 2
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    res_err := r1
                    goto .done
                end
                port_h := r0

                a0 = sc.SYS_PORT_BIND
                a1 := port_h
                a2 := ch_h
                a3 := sigs
                a4 = 1
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    res_err := r1
                    goto .close_port
                end

                a0 = sc.SYS_PORT_WAIT
                a1 := port_h
                addr_stack @a2, frame.ev
                a3 = 1
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    res_err := r1
                    goto .close_port
                end
                addr_stack @t0, frame.ev
                ready_mask = mem64[t0 + ipc.PortEvent.result0]
                res_err = err.OK

            .close_port:
                if port_h ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := port_h
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
            .done:
                r0 := res_err
                r1 := ready_mask
            end
            ret
        end

    // ========================================================================
    // Shared Path & Port Helpers
    // ========================================================================

    // ensure_port(port_slot_ptr) -> ret0 = port_h (or 0 on failure)
    // Lazily creates a 4-slot completion Port on HANDLE_SELF_JOB and caches it in *port_slot_ptr.
    align 4
    ensure_port:
        do
            let slot_p @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            if a0 == 0 then
                r0 = 0
                ret
            end
            t0 = mem64[a0]
            if t0 ~= 0 then
                r0 := t0
                ret
            end
            frame save abi.lr, abi.s0, align 16
                slot_p := a0
                a0 = sc.SYS_PORT_CREATE
                movi @a1, HANDLE_SELF_JOB
                a2 = 4
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                else
                    mem64[slot_p] = r0
                end
            end
            ret
        end

    // strip_slashes(ptr, len) -> (ret0=new_ptr, ret1=new_len)
    // Trims leading and trailing '/' characters from a bounded byte span.
    align 4
    strip_slashes:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            if a0 == 0 then
                r0 = 0
                r1 = 0
                ret
            end
            r0 := a0
            r1 := a1
            while r1 >u 0 do
                t0 = mem8[r0]
                if t0 ~= '/' then
                    break
                end
                r0 += 1
                r1 -= 1
            end
            while r1 >u 0 do
                t0 := r1
                t0 -= 1
                t1 = mem8[r0 + t0]
                if t1 ~= '/' then
                    break
                end
                r1 -= 1
            end
            ret
        end

    // split_parent_leaf(ptr, len) -> (ret0=parent_len, ret1=leaf_off); (0, 0) if no '/'
    align 4
    split_parent_leaf:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            if a0 == 0 then
                r0 = 0
                r1 = 0
                ret
            end
            t0 := a1
            while t0 >u 0 do
                t0 -= 1
                t1 = mem8[a0 + t0]
                if t1 == '/' then
                    r0 := t0
                    r1 := t0
                    r1 += 1
                    ret
                end
            end
            r0 = 0
            r1 = 0
            ret
        end

    // ========================================================================
    // Core Storage Protocol v1 RPC Exchange & Temporary VmObj Slab Helpers
    // ========================================================================

    // rpc_exchange(call: *StorageRpcCall) -> ret0 = i32 (sign-extended MessageHeader.status or negative IPC err)
    // Sends framed request (moving call.send_handle via GRANT_MOVE if nonzero), blocks cleanly via
    // SYS_PORT_WAIT on ERR_AGAIN (0% idle CPU), receives reply + optional moved handle, and validates "GSTOR001".
    align 4
    rpc_exchange:
        do
            let call_p @ abi.s0, ch_h @ abi.s1, rx_bytes @ abi.s2, rx_hcnt @ abi.s3, send_h @ abi.s4, h_idx @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = err.ERR_INVAL
                ret
            end

            t0 = 0
            mem64[a0 + StorageRpcCall.reply_bytes] = t0
            mem64[a0 + StorageRpcCall.recv_handle] = t0

            t0 = mem64[a0 + StorageRpcCall.channel_h]
            if t0 == 0 then
                r0 = err.ERR_BAD_HANDLE
                ret
            end
            t0 = mem64[a0 + StorageRpcCall.request_ptr]
            if t0 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            t0 = mem64[a0 + StorageRpcCall.request_bytes]
            if t0 <u proto.MessageHeader.SIZE then
                r0 = err.ERR_INVAL
                ret
            end
            movi @t1, ipc.CHAN_MAX_MSG_BYTES
            if t0 >u t1 then
                r0 = err.ERR_RANGE
                ret
            end
            t0 = mem64[a0 + StorageRpcCall.reply_ptr]
            if t0 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            t0 = mem64[a0 + StorageRpcCall.reply_capacity]
            if t0 <u proto.MessageHeader.SIZE then
                r0 = err.ERR_RANGE
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(send_rights: u64, desc: u8[ipc.ChanMsgDesc.SIZE], grant: u8[st.HandleGrant.SIZE], rx_handles: u64[ipc.CHAN_MAX_MSG_HANDLES]), align 16
                call_p := a0
                ch_h = mem64[call_p + StorageRpcCall.channel_h]
                send_h = mem64[call_p + StorageRpcCall.send_handle]

                // If moving a capability handle, query its exact current rights so we never amplify.
                t0 = 0
                mem64[stack + frame.send_rights] = t0
                if send_h ~= 0 then
                    a0 = sc.SYS_HANDLE_INSPECT
                    a1 := send_h
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    r0 >>= 16
                    mem64[stack + frame.send_rights] = r0
                end

                // Build outbound ChanMsgDesc (+ optional HandleGrant with GRANT_MOVE)
            .send_try:
                addr_stack @t0, frame.desc
                t1 = mem64[call_p + StorageRpcCall.request_ptr]
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                t1 = mem64[call_p + StorageRpcCall.request_bytes]
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                if send_h ~= 0 then
                    addr_stack @a0, frame.grant
                    mem64[a0 + st.HandleGrant.src_handle] = send_h
                    t1 = 0
                    mem32[a0 + st.HandleGrant.dst_slot] = t1:32
                    t1 = mem64[stack + frame.send_rights]
                    mem32[a0 + st.HandleGrant.rights_mask] = t1:32
                    t1 = st.GRANT_MOVE
                    mem32[a0 + st.HandleGrant.flags] = t1:32
                    t1 = 0
                    mem32[a0 + st.HandleGrant.pad] = t1:32
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = a0
                    t1 = 1
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                else
                    t1 = 0
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                end
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_SEND
                a1 := ch_h
                addr_stack @a2, frame.desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                movi @t0, err.ERR_AGAIN
                if r1 == t0 then
                    a0 := ch_h
                    a1 = ipc.SIG_WRITABLE | ipc.SIG_PEER_CLOSED
                    invoke wait_channel_signal
                    if r0 ~= err.OK then
                        goto .done
                    end
                    t0 := r1
                    t0 &= ipc.SIG_WRITABLE
                    if t0 ~= 0 then
                        goto .send_try
                    end
                    t0 := r1
                    t0 &= ipc.SIG_PEER_CLOSED
                    if t0 ~= 0 then
                        r0 = err.ERR_PEER_CLOSED
                        goto .done
                    end
                    goto .send_try
                end
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end

                // Ownership of send_handle moved atomically into the kernel channel queue!
                t0 = 0
                mem64[call_p + StorageRpcCall.send_handle] = t0

                // Receive reply (fast path first; block cleanly via wait_channel_signal on ERR_AGAIN)
            .recv_try:
                addr_stack @t0, frame.desc
                t1 = mem64[call_p + StorageRpcCall.reply_ptr]
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                t1 = mem64[call_p + StorageRpcCall.reply_capacity]
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                addr_stack @t1, frame.rx_handles
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = ipc.CHAN_MAX_MSG_HANDLES
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_RECV
                a1 := ch_h
                addr_stack @a2, frame.desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                movi @t0, err.ERR_AGAIN
                if r1 == t0 then
                    a0 := ch_h
                    a1 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                    invoke wait_channel_signal
                    if r0 ~= err.OK then
                        goto .done
                    end
                    // Save ready signal mask in h_idx, then always attempt recv before checking peer_closed
                    // so a final reply (e.g. UNMOUNT) sent right before server exit is never missed!
                    h_idx := r1

                    addr_stack @t0, frame.desc
                    t1 = mem64[call_p + StorageRpcCall.reply_ptr]
                    mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                    t1 = mem64[call_p + StorageRpcCall.reply_capacity]
                    mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                    addr_stack @t1, frame.rx_handles
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                    t1 = ipc.CHAN_MAX_MSG_HANDLES
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                    t1 = 0
                    mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                    mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                    a0 = sc.SYS_CHAN_RECV
                    a1 := ch_h
                    addr_stack @a2, frame.desc
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    movi @t0, err.ERR_AGAIN
                    if r1 == t0 then
                        t0 := h_idx
                        t0 &= ipc.SIG_PEER_CLOSED
                        if t0 ~= 0 then
                            r0 = err.ERR_PEER_CLOSED
                            goto .done
                        end
                        goto .recv_try
                    end
                end
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end

                // Unpack ret0 = rx_bytes | (rx_hcnt << 32)
                rx_bytes := r0
                movi @t0, 0xffffffff
                rx_bytes &= t0
                rx_hcnt := r0
                rx_hcnt >>= 32
                mem64[call_p + StorageRpcCall.reply_bytes] = rx_bytes

                if rx_hcnt ~= 0 then
                    addr_stack @t0, frame.rx_handles
                    t1 = mem64[t0]
                    mem64[call_p + StorageRpcCall.recv_handle] = t1
                    h_idx = 1
                    while h_idx <u rx_hcnt do
                        addr_stack @a0, frame.rx_handles
                        t0 := h_idx
                        t0 <<= 3
                        a0 += t0
                        a1 = mem64[a0]
                        a0 = sc.SYS_HANDLE_CLOSE
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                        h_idx += 1
                    end
                end

                // Validate "GSTOR001" reply MessageHeader and payload bounds
                if rx_bytes <u proto.MessageHeader.SIZE then
                    goto .bad_reply
                end
                a0 = mem64[call_p + StorageRpcCall.reply_ptr]
                t0 = mem64[a0 + proto.MessageHeader.magic]
                movi @t1, PROTOCOL_MAGIC_U64
                if t0 ~= t1 then
                    goto .bad_reply
                end
                t0 = mem16[a0 + proto.MessageHeader.flags]
                t0 &= proto.MESSAGE_FLAG_REPLY
                if t0 == 0 then
                    goto .bad_reply
                end
                t0:32 = mem32[a0 + proto.MessageHeader.payload_bytes]
                t0 += proto.MessageHeader.SIZE
                if t0 >u rx_bytes then
                    goto .bad_reply
                end

                r0 = smem32[a0 + proto.MessageHeader.status]
                if r0 ~= err.OK then
                    // Close any unexpected handle on error reply
                    a1 = mem64[call_p + StorageRpcCall.recv_handle]
                    if a1 ~= 0 then
                        rx_bytes := r0
                        t0 = 0
                        mem64[call_p + StorageRpcCall.recv_handle] = t0
                        a0 = sc.SYS_HANDLE_CLOSE
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                        r0 := rx_bytes
                    end
                end
                goto .done

            .bad_reply:
                a1 = mem64[call_p + StorageRpcCall.recv_handle]
                if a1 ~= 0 then
                    t0 = 0
                    mem64[call_p + StorageRpcCall.recv_handle] = t0
                    a0 = sc.SYS_HANDLE_CLOSE
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                r0 = err.ERR_INVAL
            .done:
            end
            ret
        end

    // register_temp_slab(channel_h, port_slot_ptr, byte_count, out_va_ptr, out_aligned_ptr)
    //   -> (ret0 = slab_id, ret1 = status)
    // Creates a VmObj, maps it RW in HANDLE_SELF_SPACE, and registers it with storage.exe via GRANT_MOVE.
    align 4
    register_temp_slab:
        do
            let ch_h @ abi.s0, pslot @ abi.s1, blen @ abi.s2, aligned_len @ abi.s3, vmo_h @ abi.s4, mapped_va @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a3 ~= 0 then
                t0 = 0
                mem64[a3] = t0
            end
            if a4 ~= 0 then
                t0 = 0
                mem64[a4] = t0
            end
            if a0 == 0 then
                r0 = 0
                r1 = err.ERR_BAD_HANDLE
                ret
            end
            if a2 == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(out_va: u64, out_aln: u64, st_code: u64, call: u8[StorageRpcCall.SIZE], req: u8[64], rep: u8[96]), align 16
                ch_h := a0
                pslot := a1
                blen := a2
                mem64[stack + frame.out_va] = a3
                mem64[stack + frame.out_aln] = a4
                vmo_h = 0
                mapped_va = 0

                a0 := blen
                invoke align_up_page_local
                aligned_len := r0

                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, HANDLE_SELF_JOB
                a2 := aligned_len
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                vmo_h := r0

                movi @a0, HANDLE_SELF_SPACE
                a1 = 0
                a2 := vmo_h
                a3 = 0
                a4 := aligned_len
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    mem64[stack + frame.st_code] = r1
                    goto .fail_cleanup
                end
                mapped_va := r0

                addr_stack @a0, frame.req
                a1 = 0
                a2 = 0
                a3 = proto.OPERATION_REGISTER_SLAB
                a4 = 0
                a5 = 8
                invoke init_req_header
                addr_stack @t0, frame.req
                mem64[t0 + proto.MessageHeader.SIZE] = blen

                addr_stack @t0, frame.call
                mem64[t0 + StorageRpcCall.channel_h] = ch_h
                mem64[t0 + StorageRpcCall.port_slot_ptr] = pslot
                addr_stack @t1, frame.req
                mem64[t0 + StorageRpcCall.request_ptr] = t1
                t1 = proto.MessageHeader.SIZE + 8
                mem64[t0 + StorageRpcCall.request_bytes] = t1
                mem64[t0 + StorageRpcCall.send_handle] = vmo_h
                addr_stack @t1, frame.rep
                mem64[t0 + StorageRpcCall.reply_ptr] = t1
                t1 = 96
                mem64[t0 + StorageRpcCall.reply_capacity] = t1

                a0 := t0
                invoke rpc_exchange
                addr_stack @t0, frame.call
                vmo_h = mem64[t0 + StorageRpcCall.send_handle]
                if r0 ~= err.OK then
                    mem64[stack + frame.st_code] = r0
                    goto .fail_cleanup
                end

                addr_stack @t0, frame.rep
                r0:32 = mem32[t0 + proto.MessageHeader.auxiliary]
                if r0 == 0 then
                    t1 = err.ERR_IO
                    mem64[stack + frame.st_code] = t1
                    goto .fail_cleanup
                end

                t0 = mem64[stack + frame.out_va]
                if t0 ~= 0 then
                    mem64[t0] = mapped_va
                end
                t0 = mem64[stack + frame.out_aln]
                if t0 ~= 0 then
                    mem64[t0] = aligned_len
                end
                r1 = err.OK
                goto .done

            .fail_cleanup:
                if mapped_va ~= 0 then
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, HANDLE_SELF_SPACE
                    a2 := mapped_va
                    a3 := aligned_len
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                if vmo_h ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := vmo_h
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                r0 = 0
                r1 = mem64[stack + frame.st_code]
            .done:
            end
            ret
        end

    // unregister_temp_slab(channel_h, port_slot_ptr, slab_id, mapped_va, aligned_len)
    align 4
    unregister_temp_slab:
        do
            let ch_h @ abi.s0, pslot @ abi.s1, sid @ abi.s2, mapped_va @ abi.s3, aligned_len @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(call: u8[StorageRpcCall.SIZE], req: u8[64], rep: u8[64]), align 16
                ch_h := a0
                pslot := a1
                sid := a2
                mapped_va := a3
                aligned_len := a4

                if sid ~= 0 then
                    addr_stack @a0, frame.req
                    a1 = 0
                    a2 = 0
                    a3 = proto.OPERATION_UNREGISTER_SLAB
                    a4 = 0
                    a5 = 0
                    invoke init_req_header
                    addr_stack @t0, frame.req
                    mem32[t0 + proto.MessageHeader.auxiliary] = sid:32

                    addr_stack @t0, frame.call
                    mem64[t0 + StorageRpcCall.channel_h] = ch_h
                    mem64[t0 + StorageRpcCall.port_slot_ptr] = pslot
                    addr_stack @t1, frame.req
                    mem64[t0 + StorageRpcCall.request_ptr] = t1
                    t1 = proto.MessageHeader.SIZE
                    mem64[t0 + StorageRpcCall.request_bytes] = t1
                    t1 = 0
                    mem64[t0 + StorageRpcCall.send_handle] = t1
                    addr_stack @t1, frame.rep
                    mem64[t0 + StorageRpcCall.reply_ptr] = t1
                    t1 = 64
                    mem64[t0 + StorageRpcCall.reply_capacity] = t1

                    a0 := t0
                    invoke rpc_exchange
                end

                if mapped_va ~= 0 then
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, HANDLE_SELF_SPACE
                    a2 := mapped_va
                    a3 := aligned_len
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
            end
            ret
        end

    // ========================================================================
    // Storage Protocol v1 Client API
    // ========================================================================

    // get_volume_info(channel_h, port_slot_ptr, out_volume_info) -> i32
    align 4
    get_volume_info:
        do
            let out_p @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = err.ERR_BAD_HANDLE
                ret
            end
            if a2 == 0 then
                r0 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, locals(ch: u64, pslot: u64, call: u8[StorageRpcCall.SIZE], req: u8[64], rep: u8[320]), align 16
                mem64[stack + frame.ch] = a0
                mem64[stack + frame.pslot] = a1
                out_p := a2

                addr_stack @a0, frame.req
                a1 = 0
                a2 = 0
                a3 = proto.OPERATION_GET_VOLUME_INFO
                a4 = 0
                a5 = 0
                invoke init_req_header

                addr_stack @t0, frame.call
                t1 = mem64[stack + frame.ch]
                mem64[t0 + StorageRpcCall.channel_h] = t1
                t1 = mem64[stack + frame.pslot]
                mem64[t0 + StorageRpcCall.port_slot_ptr] = t1
                addr_stack @t1, frame.req
                mem64[t0 + StorageRpcCall.request_ptr] = t1
                t1 = proto.MessageHeader.SIZE
                mem64[t0 + StorageRpcCall.request_bytes] = t1
                t1 = 0
                mem64[t0 + StorageRpcCall.send_handle] = t1
                addr_stack @t1, frame.rep
                mem64[t0 + StorageRpcCall.reply_ptr] = t1
                t1 = 320
                mem64[t0 + StorageRpcCall.reply_capacity] = t1

                a0 := t0
                invoke rpc_exchange
                if r0 ~= err.OK then
                    goto .done
                end

                addr_stack @t0, frame.rep
                t1:32 = mem32[t0 + proto.MessageHeader.payload_bytes]
                if t1 <u proto.VolumeInfo.SIZE then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                a0 := out_p
                addr_stack @a1, frame.rep
                a1 += proto.MessageHeader.SIZE
                a2 = proto.VolumeInfo.SIZE
                invoke copy_bytes_local
                r0 = err.OK
            .done:
            end
            ret
        end

    // get_object_info(channel_h, port_slot_ptr, object_id, out_object_info) -> i32
    align 4
    get_object_info:
        do
            let out_p @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = err.ERR_BAD_HANDLE
                ret
            end
            if a3 == 0 then
                r0 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, locals(ch: u64, pslot: u64, call: u8[StorageRpcCall.SIZE], req: u8[64], rep: u8[256]), align 16
                mem64[stack + frame.ch] = a0
                mem64[stack + frame.pslot] = a1
                out_p := a3

                a1 := a2
                addr_stack @a0, frame.req
                a2 = 0
                a3 = proto.OPERATION_GET_OBJECT_INFO
                a4 = 0
                a5 = 0
                invoke init_req_header

                addr_stack @t0, frame.call
                t1 = mem64[stack + frame.ch]
                mem64[t0 + StorageRpcCall.channel_h] = t1
                t1 = mem64[stack + frame.pslot]
                mem64[t0 + StorageRpcCall.port_slot_ptr] = t1
                addr_stack @t1, frame.req
                mem64[t0 + StorageRpcCall.request_ptr] = t1
                t1 = proto.MessageHeader.SIZE
                mem64[t0 + StorageRpcCall.request_bytes] = t1
                t1 = 0
                mem64[t0 + StorageRpcCall.send_handle] = t1
                addr_stack @t1, frame.rep
                mem64[t0 + StorageRpcCall.reply_ptr] = t1
                t1 = 256
                mem64[t0 + StorageRpcCall.reply_capacity] = t1

                a0 := t0
                invoke rpc_exchange
                if r0 ~= err.OK then
                    goto .done
                end

                addr_stack @t0, frame.rep
                t1:32 = mem32[t0 + proto.MessageHeader.payload_bytes]
                if t1 <u proto.ObjectInfo.SIZE then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                a0 := out_p
                addr_stack @a1, frame.rep
                a1 += proto.MessageHeader.SIZE
                a2 = proto.ObjectInfo.SIZE
                invoke copy_bytes_local
                r0 = err.OK
            .done:
            end
            ret
        end

    // open_child_single(channel_h, port_slot_ptr, parent_id, name_ptr, name_bytes, out_object_info) -> i32
    // Sends OPERATION_OPEN_CHILD inline (<= 3700 B) or via temporary registered VmObj slab (> 3700 B).
    align 4
    open_child_single:
        do
            let ch_h @ abi.s0, pslot @ abi.s1, parent_id @ abi.s2, name_p @ abi.s3, name_n @ abi.s4, out_p @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = err.ERR_BAD_HANDLE
                ret
            end
            if a3 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            if a4 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            if a5 == 0 then
                r0 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(slab_id: u64, slab_va: u64, slab_aln: u64, res_st: u64, call: u8[StorageRpcCall.SIZE], buf: u8[3808]), align 16
                ch_h := a0
                pslot := a1
                parent_id := a2
                name_p := a3
                name_n := a4
                out_p := a5
                t0 = 0
                mem64[stack + frame.slab_id] = t0
                mem64[stack + frame.slab_va] = t0
                mem64[stack + frame.slab_aln] = t0

                movi @t0, INLINE_CHUNK_MAX
                if name_n <=u t0 then
                    addr_stack @a0, frame.buf
                    a1 := parent_id
                    a2 = 0
                    a3 = proto.OPERATION_OPEN_CHILD
                    a4 = proto.MESSAGE_FLAG_INLINE_DATA
                    a5 := name_n
                    a5 += proto.OpenChildRequest.SIZE
                    invoke init_req_header

                    addr_stack @t0, frame.buf
                    t0 += proto.MessageHeader.SIZE
                    t1 = 0
                    mem32[t0 + proto.OpenChildRequest.requested_rights] = t1:32
                    mem32[t0 + proto.OpenChildRequest.open_flags] = t1:32
                    mem32[t0 + proto.OpenChildRequest.name + proto.NameSpan.slab_id] = t1:32
                    mem32[t0 + proto.OpenChildRequest.name + proto.NameSpan.reserved] = t1:32
                    mem64[t0 + proto.OpenChildRequest.name + proto.NameSpan.slab_offset] = t1
                    mem64[t0 + proto.OpenChildRequest.name + proto.NameSpan.byte_count] = name_n

                    a0 := t0
                    a0 += proto.OpenChildRequest.SIZE
                    a1 := name_p
                    a2 := name_n
                    invoke copy_bytes_local

                    t1 := name_n
                    t1 += proto.MessageHeader.SIZE + proto.OpenChildRequest.SIZE
                else
                    a0 := ch_h
                    a1 := pslot
                    a2 := name_n
                    addr_stack @a3, frame.slab_va
                    addr_stack @a4, frame.slab_aln
                    invoke register_temp_slab
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    mem64[stack + frame.slab_id] = r0

                    a0 = mem64[stack + frame.slab_va]
                    a1 := name_p
                    a2 := name_n
                    invoke copy_bytes_local

                    addr_stack @a0, frame.buf
                    a1 := parent_id
                    a2 = 0
                    a3 = proto.OPERATION_OPEN_CHILD
                    a4 = proto.MESSAGE_FLAG_SLAB_DATA
                    a5 = proto.OpenChildRequest.SIZE
                    invoke init_req_header

                    addr_stack @t0, frame.buf
                    t0 += proto.MessageHeader.SIZE
                    t1 = 0
                    mem32[t0 + proto.OpenChildRequest.requested_rights] = t1:32
                    mem32[t0 + proto.OpenChildRequest.open_flags] = t1:32
                    t1 = mem64[stack + frame.slab_id]
                    mem32[t0 + proto.OpenChildRequest.name + proto.NameSpan.slab_id] = t1:32
                    t1 = 0
                    mem32[t0 + proto.OpenChildRequest.name + proto.NameSpan.reserved] = t1:32
                    mem64[t0 + proto.OpenChildRequest.name + proto.NameSpan.slab_offset] = t1
                    mem64[t0 + proto.OpenChildRequest.name + proto.NameSpan.byte_count] = name_n

                    t1 = proto.MessageHeader.SIZE + proto.OpenChildRequest.SIZE
                end

                addr_stack @t0, frame.call
                mem64[t0 + StorageRpcCall.channel_h] = ch_h
                mem64[t0 + StorageRpcCall.port_slot_ptr] = pslot
                addr_stack @a1, frame.buf
                mem64[t0 + StorageRpcCall.request_ptr] = a1
                mem64[t0 + StorageRpcCall.request_bytes] = t1
                t1 = 0
                mem64[t0 + StorageRpcCall.send_handle] = t1
                mem64[t0 + StorageRpcCall.reply_ptr] = a1
                movi @t1, 3808
                mem64[t0 + StorageRpcCall.reply_capacity] = t1

                a0 := t0
                invoke rpc_exchange
                mem64[stack + frame.res_st] = r0

                t0 = mem64[stack + frame.slab_id]
                if t0 ~= 0 then
                    a0 := ch_h
                    a1 := pslot
                    a2 := t0
                    a3 = mem64[stack + frame.slab_va]
                    a4 = mem64[stack + frame.slab_aln]
                    invoke unregister_temp_slab
                end

                r0 = mem64[stack + frame.res_st]
                if r0 ~= err.OK then
                    goto .done
                end

                addr_stack @t0, frame.buf
                t1:32 = mem32[t0 + proto.MessageHeader.payload_bytes]
                if t1 <u proto.ObjectInfo.SIZE then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                a0 := out_p
                addr_stack @a1, frame.buf
                a1 += proto.MessageHeader.SIZE
                a2 = proto.ObjectInfo.SIZE
                invoke copy_bytes_local
                r0 = err.OK
            .done:
            end
            ret
        end

    // open_path(channel_h, port_slot_ptr, base_object_id, path_ptr, path_bytes, out_object_info) -> i32
    // Strips leading/trailing '/'; if empty returns get_object_info(base_object_id).
    // Fast-paths relative paths <= 3700 B in one RPC; walks arbitrary-depth longer paths component by component.
    align 4
    open_path:
        do
            let ch_h @ abi.s0, pslot @ abi.s1, cur_id @ abi.s2, clean_p @ abi.s3, clean_n @ abi.s4, out_p @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = err.ERR_BAD_HANDLE
                ret
            end
            if a5 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            if a4 ~= 0 then
                if a3 == 0 then
                    r0 = err.ERR_INVAL
                    ret
                end
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(pos: u64, comp_end: u64), align 16
                ch_h := a0
                pslot := a1
                cur_id := a2
                out_p := a5

                if a4 == 0 then
                    a0 := ch_h
                    a1 := pslot
                    a2 := cur_id
                    a3 := out_p
                    invoke get_object_info
                    goto .done
                end

                a0 := a3
                a1 := a4
                invoke strip_slashes
                clean_p := r0
                clean_n := r1

                if clean_n == 0 then
                    a0 := ch_h
                    a1 := pslot
                    a2 := cur_id
                    a3 := out_p
                    invoke get_object_info
                    goto .done
                end

                movi @t0, INLINE_CHUNK_MAX
                if clean_n <=u t0 then
                    a0 := ch_h
                    a1 := pslot
                    a2 := cur_id
                    a3 := clean_p
                    a4 := clean_n
                    a5 := out_p
                    invoke open_child_single
                    goto .done
                end

                // Arbitrary-length path > 3700 B: walk component-by-component cleanly
                t0 = 0
                mem64[stack + frame.pos] = t0
            .comp_loop:
                a0 = mem64[stack + frame.pos]
                while a0 <u clean_n do
                    t0 = mem8[clean_p + a0]
                    if t0 ~= '/' then
                        break
                    end
                    a0 += 1
                end
                if a0 >=u clean_n then
                    r0 = err.OK
                    goto .done
                end
                t1 := a0
                while t1 <u clean_n do
                    t0 = mem8[clean_p + t1]
                    if t0 == '/' then
                        break
                    end
                    t1 += 1
                end
                mem64[stack + frame.pos] = a0
                mem64[stack + frame.comp_end] = t1

                a3 := clean_p
                a3 += a0
                a4 := t1
                a4 -= a0
                a0 := ch_h
                a1 := pslot
                a2 := cur_id
                a5 := out_p
                invoke open_child_single
                if r0 ~= err.OK then
                    goto .done
                end

                cur_id = mem64[out_p + proto.ObjectInfo.object_id]
                t0 = mem64[stack + frame.comp_end]
                mem64[stack + frame.pos] = t0
                if t0 <u clean_n then
                    goto .comp_loop
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    // list_directory(channel_h, port_slot_ptr, dir_id, cursor_ptr, out_buf, out_cap)
    //   -> (ret0 = bytes_written, ret1 = status)
    align 4
    list_directory:
        do
            let cur_p @ abi.s0, out_p @ abi.s1, out_cap @ abi.s2, entries_len @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = 0
                r1 = err.ERR_BAD_HANDLE
                ret
            end
            if a4 == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if a5 == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(ch: u64, pslot: u64, dir_id: u64, call: u8[StorageRpcCall.SIZE], buf: u8[3888]), align 16
                mem64[stack + frame.ch] = a0
                mem64[stack + frame.pslot] = a1
                mem64[stack + frame.dir_id] = a2
                cur_p := a3
                out_p := a4
                out_cap := a5

                addr_stack @a0, frame.buf
                a1 = mem64[stack + frame.dir_id]
                a2 = 0
                a3 = proto.OPERATION_LIST_DIRECTORY
                a4 = 0
                a5 = proto.ListDirectoryRequest.SIZE
                invoke init_req_header

                addr_stack @t0, frame.buf
                t0 += proto.MessageHeader.SIZE
                if cur_p ~= 0 then
                    t1 = mem64[cur_p + proto.DirectoryCursor.primary]
                    mem64[t0 + proto.ListDirectoryRequest.cursor + proto.DirectoryCursor.primary] = t1
                    t1 = mem64[cur_p + proto.DirectoryCursor.secondary]
                    mem64[t0 + proto.ListDirectoryRequest.cursor + proto.DirectoryCursor.secondary] = t1
                else
                    t1 = 0
                    mem64[t0 + proto.ListDirectoryRequest.cursor + proto.DirectoryCursor.primary] = t1
                    mem64[t0 + proto.ListDirectoryRequest.cursor + proto.DirectoryCursor.secondary] = t1
                end
                t1 = 0
                mem32[t0 + proto.ListDirectoryRequest.output_slab + proto.NameSpan.slab_id] = t1:32
                mem32[t0 + proto.ListDirectoryRequest.output_slab + proto.NameSpan.reserved] = t1:32
                mem64[t0 + proto.ListDirectoryRequest.output_slab + proto.NameSpan.slab_offset] = t1
                movi @t1, 3824
                if out_cap <u t1 then
                    t1 := out_cap
                end
                mem64[t0 + proto.ListDirectoryRequest.output_slab + proto.NameSpan.byte_count] = t1

                addr_stack @t0, frame.call
                t1 = mem64[stack + frame.ch]
                mem64[t0 + StorageRpcCall.channel_h] = t1
                t1 = mem64[stack + frame.pslot]
                mem64[t0 + StorageRpcCall.port_slot_ptr] = t1
                addr_stack @t1, frame.buf
                mem64[t0 + StorageRpcCall.request_ptr] = t1
                mem64[t0 + StorageRpcCall.reply_ptr] = t1
                t1 = proto.MessageHeader.SIZE + proto.ListDirectoryRequest.SIZE
                mem64[t0 + StorageRpcCall.request_bytes] = t1
                t1 = 0
                mem64[t0 + StorageRpcCall.send_handle] = t1
                movi @t1, 3888
                mem64[t0 + StorageRpcCall.reply_capacity] = t1

                a0 := t0
                invoke rpc_exchange
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end

                addr_stack @t0, frame.buf
                entries_len:32 = mem32[t0 + proto.MessageHeader.payload_bytes]
                if entries_len <u proto.DirectoryCursor.SIZE then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end

                if cur_p ~= 0 then
                    t1 = mem64[t0 + proto.MessageHeader.SIZE + proto.DirectoryCursor.primary]
                    mem64[cur_p + proto.DirectoryCursor.primary] = t1
                    t1 = mem64[t0 + proto.MessageHeader.SIZE + proto.DirectoryCursor.secondary]
                    mem64[cur_p + proto.DirectoryCursor.secondary] = t1
                end

                entries_len -= proto.DirectoryCursor.SIZE
                if entries_len >u out_cap then
                    r0 = 0
                    r1 = err.ERR_RANGE
                    goto .done
                end

                if entries_len ~= 0 then
                    a0 := out_p
                    addr_stack @a1, frame.buf
                    a1 += proto.MessageHeader.SIZE + proto.DirectoryCursor.SIZE
                    a2 := entries_len
                    invoke copy_bytes_local
                end
                r0 := entries_len
                r1 = err.OK
            .done:
            end
            ret
        end

    // map_file_as_memory(channel_h, port_slot_ptr, file_id, out_vmo_h) -> i32
    align 4
    map_file_as_memory:
        do
            let out_p @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a3 ~= 0 then
                t0 = 0
                mem64[a3] = t0
            end
            if a0 == 0 then
                r0 = err.ERR_BAD_HANDLE
                ret
            end
            if a3 == 0 then
                r0 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, locals(ch: u64, pslot: u64, call: u8[StorageRpcCall.SIZE], req: u8[64], rep: u8[96]), align 16
                mem64[stack + frame.ch] = a0
                mem64[stack + frame.pslot] = a1
                out_p := a3

                a1 := a2
                addr_stack @a0, frame.req
                a2 = 0
                a3 = proto.OPERATION_MAP_AS_MEMORY
                a4 = 0
                a5 = 0
                invoke init_req_header

                addr_stack @t0, frame.call
                t1 = mem64[stack + frame.ch]
                mem64[t0 + StorageRpcCall.channel_h] = t1
                t1 = mem64[stack + frame.pslot]
                mem64[t0 + StorageRpcCall.port_slot_ptr] = t1
                addr_stack @t1, frame.req
                mem64[t0 + StorageRpcCall.request_ptr] = t1
                t1 = proto.MessageHeader.SIZE
                mem64[t0 + StorageRpcCall.request_bytes] = t1
                t1 = 0
                mem64[t0 + StorageRpcCall.send_handle] = t1
                addr_stack @t1, frame.rep
                mem64[t0 + StorageRpcCall.reply_ptr] = t1
                t1 = 96
                mem64[t0 + StorageRpcCall.reply_capacity] = t1

                a0 := t0
                invoke rpc_exchange
                if r0 ~= err.OK then
                    goto .done
                end

                addr_stack @t0, frame.call
                t1 = mem64[t0 + StorageRpcCall.recv_handle]
                if t1 == 0 then
                    r0 = err.ERR_IO
                    goto .done
                end
                mem64[out_p] = t1
                r0 = err.OK
            .done:
            end
            ret
        end

    // create_object_in_tx(channel_h, port_slot_ptr, tx_id, parent_id, kind, name_span_ptr)
    //   -> (ret0 = new_object_id, ret1 = status)
    align 4
    create_object_in_tx:
        do
            let ch_h @ abi.s0, pslot @ abi.s1, tx_id @ abi.s2, parent_id @ abi.s3, name_p @ abi.s4, name_n @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = 0
                r1 = err.ERR_BAD_HANDLE
                ret
            end
            if a5 == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            t0 = mem64[a5 + StorageByteSpan.data]
            t1 = mem64[a5 + StorageByteSpan.byte_count]
            if t0 == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if t1 == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(kind: u64, slab_id: u64, slab_va: u64, slab_aln: u64, res_st: u64, call: u8[StorageRpcCall.SIZE], buf: u8[3808]), align 16
                ch_h := a0
                pslot := a1
                tx_id := a2
                parent_id := a3
                mem64[stack + frame.kind] = a4
                name_p = mem64[a5 + StorageByteSpan.data]
                name_n = mem64[a5 + StorageByteSpan.byte_count]
                t0 = 0
                mem64[stack + frame.slab_id] = t0
                mem64[stack + frame.slab_va] = t0
                mem64[stack + frame.slab_aln] = t0

                movi @t0, INLINE_CHUNK_MAX
                if name_n <=u t0 then
                    addr_stack @a0, frame.buf
                    a1 := parent_id
                    a2 := tx_id
                    a3 = proto.OPERATION_CREATE_OBJECT
                    a4 = proto.MESSAGE_FLAG_INLINE_DATA
                    a5 := name_n
                    a5 += proto.CreateObjectRequest.SIZE
                    invoke init_req_header

                    addr_stack @t0, frame.buf
                    t0 += proto.MessageHeader.SIZE
                    t1 = mem64[stack + frame.kind]
                    mem16[t0 + proto.CreateObjectRequest.kind] = t1
                    t1 = 0
                    mem16[t0 + proto.CreateObjectRequest.create_flags] = t1
                    mem32[t0 + proto.CreateObjectRequest.requested_rights] = t1:32
                    mem32[t0 + proto.CreateObjectRequest.name + proto.NameSpan.slab_id] = t1:32
                    mem32[t0 + proto.CreateObjectRequest.name + proto.NameSpan.reserved] = t1:32
                    mem64[t0 + proto.CreateObjectRequest.name + proto.NameSpan.slab_offset] = t1
                    mem64[t0 + proto.CreateObjectRequest.name + proto.NameSpan.byte_count] = name_n

                    a0 := t0
                    a0 += proto.CreateObjectRequest.SIZE
                    a1 := name_p
                    a2 := name_n
                    invoke copy_bytes_local

                    t1 := name_n
                    t1 += proto.MessageHeader.SIZE + proto.CreateObjectRequest.SIZE
                else
                    a0 := ch_h
                    a1 := pslot
                    a2 := name_n
                    addr_stack @a3, frame.slab_va
                    addr_stack @a4, frame.slab_aln
                    invoke register_temp_slab
                    if r1 ~= err.OK then
                        r0 = 0
                        goto .done
                    end
                    mem64[stack + frame.slab_id] = r0

                    a0 = mem64[stack + frame.slab_va]
                    a1 := name_p
                    a2 := name_n
                    invoke copy_bytes_local

                    addr_stack @a0, frame.buf
                    a1 := parent_id
                    a2 := tx_id
                    a3 = proto.OPERATION_CREATE_OBJECT
                    a4 = proto.MESSAGE_FLAG_SLAB_DATA
                    a5 = proto.CreateObjectRequest.SIZE
                    invoke init_req_header

                    addr_stack @t0, frame.buf
                    t0 += proto.MessageHeader.SIZE
                    t1 = mem64[stack + frame.kind]
                    mem16[t0 + proto.CreateObjectRequest.kind] = t1
                    t1 = 0
                    mem16[t0 + proto.CreateObjectRequest.create_flags] = t1
                    mem32[t0 + proto.CreateObjectRequest.requested_rights] = t1:32
                    t1 = mem64[stack + frame.slab_id]
                    mem32[t0 + proto.CreateObjectRequest.name + proto.NameSpan.slab_id] = t1:32
                    t1 = 0
                    mem32[t0 + proto.CreateObjectRequest.name + proto.NameSpan.reserved] = t1:32
                    mem64[t0 + proto.CreateObjectRequest.name + proto.NameSpan.slab_offset] = t1
                    mem64[t0 + proto.CreateObjectRequest.name + proto.NameSpan.byte_count] = name_n

                    t1 = proto.MessageHeader.SIZE + proto.CreateObjectRequest.SIZE
                end

                addr_stack @t0, frame.call
                mem64[t0 + StorageRpcCall.channel_h] = ch_h
                mem64[t0 + StorageRpcCall.port_slot_ptr] = pslot
                addr_stack @a1, frame.buf
                mem64[t0 + StorageRpcCall.request_ptr] = a1
                mem64[t0 + StorageRpcCall.reply_ptr] = a1
                mem64[t0 + StorageRpcCall.request_bytes] = t1
                t1 = 0
                mem64[t0 + StorageRpcCall.send_handle] = t1
                movi @t1, 3808
                mem64[t0 + StorageRpcCall.reply_capacity] = t1

                a0 := t0
                invoke rpc_exchange
                mem64[stack + frame.res_st] = r0

                t0 = mem64[stack + frame.slab_id]
                if t0 ~= 0 then
                    a0 := ch_h
                    a1 := pslot
                    a2 := t0
                    a3 = mem64[stack + frame.slab_va]
                    a4 = mem64[stack + frame.slab_aln]
                    invoke unregister_temp_slab
                end

                r1 = mem64[stack + frame.res_st]
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end

                addr_stack @t0, frame.buf
                r0 = mem64[t0 + proto.MessageHeader.object_id]
                r1 = err.OK
            .done:
            end
            ret
        end

    // create_object(channel_h, port_slot_ptr, parent_id, kind, name_ptr, name_bytes)
    //   -> (ret0 = new_object_id, ret1 = status)
    align 4
    create_object:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0
            frame save abi.lr, locals(span: u8[StorageByteSpan.SIZE]), align 16
                addr_stack @t0, frame.span
                mem64[t0 + StorageByteSpan.data] = a4
                mem64[t0 + StorageByteSpan.byte_count] = a5
                a4 := a3
                a3 := a2
                a2 = 0
                a5 := t0
                invoke create_object_in_tx
            end
            ret
        end

    // delete_child(channel_h, port_slot_ptr, parent_id, name_ptr, name_bytes) -> i32
    align 4
    delete_child:
        do
            let ch_h @ abi.s0, pslot @ abi.s1, parent_id @ abi.s2, name_p @ abi.s3, name_n @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = err.ERR_BAD_HANDLE
                ret
            end
            if a3 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            if a4 == 0 then
                r0 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(slab_id: u64, slab_va: u64, slab_aln: u64, res_st: u64, call: u8[StorageRpcCall.SIZE], buf: u8[3808]), align 16
                ch_h := a0
                pslot := a1
                parent_id := a2
                name_p := a3
                name_n := a4
                t0 = 0
                mem64[stack + frame.slab_id] = t0
                mem64[stack + frame.slab_va] = t0
                mem64[stack + frame.slab_aln] = t0

                movi @t0, INLINE_CHUNK_MAX
                if name_n <=u t0 then
                    addr_stack @a0, frame.buf
                    a1 := parent_id
                    a2 = 0
                    a3 = proto.OPERATION_DELETE_CHILD
                    a4 = proto.MESSAGE_FLAG_INLINE_DATA
                    a5 := name_n
                    a5 += proto.NameSpan.SIZE
                    invoke init_req_header

                    addr_stack @t0, frame.buf
                    t0 += proto.MessageHeader.SIZE
                    t1 = 0
                    mem32[t0 + proto.NameSpan.slab_id] = t1:32
                    mem32[t0 + proto.NameSpan.reserved] = t1:32
                    mem64[t0 + proto.NameSpan.slab_offset] = t1
                    mem64[t0 + proto.NameSpan.byte_count] = name_n

                    a0 := t0
                    a0 += proto.NameSpan.SIZE
                    a1 := name_p
                    a2 := name_n
                    invoke copy_bytes_local

                    t1 := name_n
                    t1 += proto.MessageHeader.SIZE + proto.NameSpan.SIZE
                else
                    a0 := ch_h
                    a1 := pslot
                    a2 := name_n
                    addr_stack @a3, frame.slab_va
                    addr_stack @a4, frame.slab_aln
                    invoke register_temp_slab
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    mem64[stack + frame.slab_id] = r0

                    a0 = mem64[stack + frame.slab_va]
                    a1 := name_p
                    a2 := name_n
                    invoke copy_bytes_local

                    addr_stack @a0, frame.buf
                    a1 := parent_id
                    a2 = 0
                    a3 = proto.OPERATION_DELETE_CHILD
                    a4 = proto.MESSAGE_FLAG_SLAB_DATA
                    a5 = proto.NameSpan.SIZE
                    invoke init_req_header

                    addr_stack @t0, frame.buf
                    t0 += proto.MessageHeader.SIZE
                    t1 = mem64[stack + frame.slab_id]
                    mem32[t0 + proto.NameSpan.slab_id] = t1:32
                    t1 = 0
                    mem32[t0 + proto.NameSpan.reserved] = t1:32
                    mem64[t0 + proto.NameSpan.slab_offset] = t1
                    mem64[t0 + proto.NameSpan.byte_count] = name_n

                    t1 = proto.MessageHeader.SIZE + proto.NameSpan.SIZE
                end

                addr_stack @t0, frame.call
                mem64[t0 + StorageRpcCall.channel_h] = ch_h
                mem64[t0 + StorageRpcCall.port_slot_ptr] = pslot
                addr_stack @a1, frame.buf
                mem64[t0 + StorageRpcCall.request_ptr] = a1
                mem64[t0 + StorageRpcCall.reply_ptr] = a1
                mem64[t0 + StorageRpcCall.request_bytes] = t1
                t1 = 0
                mem64[t0 + StorageRpcCall.send_handle] = t1
                movi @t1, 3808
                mem64[t0 + StorageRpcCall.reply_capacity] = t1

                a0 := t0
                invoke rpc_exchange
                mem64[stack + frame.res_st] = r0

                t0 = mem64[stack + frame.slab_id]
                if t0 ~= 0 then
                    a0 := ch_h
                    a1 := pslot
                    a2 := t0
                    a3 = mem64[stack + frame.slab_va]
                    a4 = mem64[stack + frame.slab_aln]
                    invoke unregister_temp_slab
                end
                r0 = mem64[stack + frame.res_st]
            .done:
            end
            ret
        end

    // rename_child_with_flags(channel_h, port_slot_ptr, args: *const StorageRenameArgs, tx_id, rename_flags) -> i32
    align 4
    rename_child_with_flags:
        do
            let ch_h @ abi.s0, pslot @ abi.s1, args_p @ abi.s2, src_n @ abi.s3, dst_n @ abi.s4, total_n @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = err.ERR_BAD_HANDLE
                ret
            end
            if a2 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            t0 := a4
            t0 >>= 32
            if t0 ~= 0 then
                r0 = err.ERR_INVAL
                ret
            end
            t0 = mem64[a2 + StorageRenameArgs.src_name_ptr]
            t1 = mem64[a2 + StorageRenameArgs.src_name_bytes]
            if t0 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            if t1 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            t0 = mem64[a2 + StorageRenameArgs.dst_name_ptr]
            t1 = mem64[a2 + StorageRenameArgs.dst_name_bytes]
            if t0 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            if t1 == 0 then
                r0 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(tx_loc: u64, rflags_loc: u64, slab_id: u64, slab_va: u64, slab_aln: u64, res_st: u64, call: u8[StorageRpcCall.SIZE], buf: u8[3824]), align 16
                ch_h := a0
                pslot := a1
                args_p := a2
                mem64[stack + frame.tx_loc] = a3
                mem64[stack + frame.rflags_loc] = a4
                src_n = mem64[args_p + StorageRenameArgs.src_name_bytes]
                dst_n = mem64[args_p + StorageRenameArgs.dst_name_bytes]
                total_n := src_n
                total_n += dst_n
                if total_n <u src_n then
                    r0 = err.ERR_RANGE
                    goto .done
                end
                t0 = 0
                mem64[stack + frame.slab_id] = t0
                mem64[stack + frame.slab_va] = t0
                mem64[stack + frame.slab_aln] = t0

                movi @t0, INLINE_CHUNK_MAX
                if total_n <=u t0 then
                    addr_stack @a0, frame.buf
                    a1 = mem64[args_p + StorageRenameArgs.src_parent_id]
                    a2 = mem64[stack + frame.tx_loc]
                    a3 = proto.OPERATION_RENAME_CHILD
                    a4 = proto.MESSAGE_FLAG_INLINE_DATA
                    a5 := total_n
                    a5 += proto.RenameChildRequest.SIZE
                    invoke init_req_header

                    addr_stack @t0, frame.buf
                    t0 += proto.MessageHeader.SIZE
                    t1 = mem64[args_p + StorageRenameArgs.dst_parent_id]
                    mem64[t0 + proto.RenameChildRequest.destination_directory_id] = t1
                    t1 = mem64[stack + frame.rflags_loc]
                    mem32[t0 + proto.RenameChildRequest.rename_flags] = t1:32
                    t1 = 0
                    mem32[t0 + proto.RenameChildRequest.reserved] = t1:32
                    mem32[t0 + proto.RenameChildRequest.source_name + proto.NameSpan.slab_id] = t1:32
                    mem32[t0 + proto.RenameChildRequest.source_name + proto.NameSpan.reserved] = t1:32
                    mem64[t0 + proto.RenameChildRequest.source_name + proto.NameSpan.slab_offset] = t1
                    mem64[t0 + proto.RenameChildRequest.source_name + proto.NameSpan.byte_count] = src_n
                    mem32[t0 + proto.RenameChildRequest.destination_name + proto.NameSpan.slab_id] = t1:32
                    mem32[t0 + proto.RenameChildRequest.destination_name + proto.NameSpan.reserved] = t1:32
                    mem64[t0 + proto.RenameChildRequest.destination_name + proto.NameSpan.slab_offset] = src_n
                    mem64[t0 + proto.RenameChildRequest.destination_name + proto.NameSpan.byte_count] = dst_n

                    a0 := t0
                    a0 += proto.RenameChildRequest.SIZE
                    a1 = mem64[args_p + StorageRenameArgs.src_name_ptr]
                    a2 := src_n
                    invoke copy_bytes_local

                    addr_stack @a0, frame.buf
                    a0 += proto.MessageHeader.SIZE + proto.RenameChildRequest.SIZE
                    a0 += src_n
                    a1 = mem64[args_p + StorageRenameArgs.dst_name_ptr]
                    a2 := dst_n
                    invoke copy_bytes_local

                    t1 := total_n
                    t1 += proto.MessageHeader.SIZE + proto.RenameChildRequest.SIZE
                else
                    a0 := ch_h
                    a1 := pslot
                    a2 := total_n
                    addr_stack @a3, frame.slab_va
                    addr_stack @a4, frame.slab_aln
                    invoke register_temp_slab
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    mem64[stack + frame.slab_id] = r0

                    a0 = mem64[stack + frame.slab_va]
                    a1 = mem64[args_p + StorageRenameArgs.src_name_ptr]
                    a2 := src_n
                    invoke copy_bytes_local

                    a0 = mem64[stack + frame.slab_va]
                    a0 += src_n
                    a1 = mem64[args_p + StorageRenameArgs.dst_name_ptr]
                    a2 := dst_n
                    invoke copy_bytes_local

                    addr_stack @a0, frame.buf
                    a1 = mem64[args_p + StorageRenameArgs.src_parent_id]
                    a2 = mem64[stack + frame.tx_loc]
                    a3 = proto.OPERATION_RENAME_CHILD
                    a4 = proto.MESSAGE_FLAG_SLAB_DATA
                    a5 = proto.RenameChildRequest.SIZE
                    invoke init_req_header

                    addr_stack @t0, frame.buf
                    t0 += proto.MessageHeader.SIZE
                    t1 = mem64[args_p + StorageRenameArgs.dst_parent_id]
                    mem64[t0 + proto.RenameChildRequest.destination_directory_id] = t1
                    t1 = mem64[stack + frame.rflags_loc]
                    mem32[t0 + proto.RenameChildRequest.rename_flags] = t1:32
                    t1 = 0
                    mem32[t0 + proto.RenameChildRequest.reserved] = t1:32
                    t1 = mem64[stack + frame.slab_id]
                    mem32[t0 + proto.RenameChildRequest.source_name + proto.NameSpan.slab_id] = t1:32
                    mem32[t0 + proto.RenameChildRequest.destination_name + proto.NameSpan.slab_id] = t1:32
                    t1 = 0
                    mem32[t0 + proto.RenameChildRequest.source_name + proto.NameSpan.reserved] = t1:32
                    mem64[t0 + proto.RenameChildRequest.source_name + proto.NameSpan.slab_offset] = t1
                    mem64[t0 + proto.RenameChildRequest.source_name + proto.NameSpan.byte_count] = src_n
                    mem32[t0 + proto.RenameChildRequest.destination_name + proto.NameSpan.reserved] = t1:32
                    mem64[t0 + proto.RenameChildRequest.destination_name + proto.NameSpan.slab_offset] = src_n
                    mem64[t0 + proto.RenameChildRequest.destination_name + proto.NameSpan.byte_count] = dst_n

                    t1 = proto.MessageHeader.SIZE + proto.RenameChildRequest.SIZE
                end

                addr_stack @t0, frame.call
                mem64[t0 + StorageRpcCall.channel_h] = ch_h
                mem64[t0 + StorageRpcCall.port_slot_ptr] = pslot
                addr_stack @a1, frame.buf
                mem64[t0 + StorageRpcCall.request_ptr] = a1
                mem64[t0 + StorageRpcCall.reply_ptr] = a1
                mem64[t0 + StorageRpcCall.request_bytes] = t1
                t1 = 0
                mem64[t0 + StorageRpcCall.send_handle] = t1
                movi @t1, 3824
                mem64[t0 + StorageRpcCall.reply_capacity] = t1

                a0 := t0
                invoke rpc_exchange
                mem64[stack + frame.res_st] = r0

                t0 = mem64[stack + frame.slab_id]
                if t0 ~= 0 then
                    a0 := ch_h
                    a1 := pslot
                    a2 := t0
                    a3 = mem64[stack + frame.slab_va]
                    a4 = mem64[stack + frame.slab_aln]
                    invoke unregister_temp_slab
                end
                r0 = mem64[stack + frame.res_st]
            .done:
            end
            ret
        end

    // rename_child(channel_h, port_slot_ptr, args: *const StorageRenameArgs) -> i32
    align 4
    rename_child:
        do
            let a3 @ abi.arg3, a4 @ abi.arg4
            a3 = 0
            a4 = 0
            tail_invoke rename_child_with_flags
        end

    // derive_root(channel_h, port_slot_ptr, anchor_object_id, rights_mask)
    //   -> (ret0 = new_client_channel_h, ret1 = status)
    align 4
    derive_root:
        do
            let ch_h @ abi.s0, pslot @ abi.s1, anchor_id @ abi.s2, rmask @ abi.s3, cli_end @ abi.s4, srv_end @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = 0
                r1 = err.ERR_BAD_HANDLE
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(res_st: u64, pair: u64[2], call: u8[StorageRpcCall.SIZE], req: u8[64], rep: u8[64]), align 16
                ch_h := a0
                pslot := a1
                anchor_id := a2
                rmask := a3

                a0 = sc.SYS_CHAN_CREATE
                movi @a1, HANDLE_SELF_JOB
                a2 = DERIVE_CHANNEL_DEPTH
                a3 = 0
                addr_stack @a4, frame.pair
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end

                addr_stack @t0, frame.pair
                cli_end = mem64[t0 + 0]
                srv_end = mem64[t0 + 8]

                addr_stack @a0, frame.req
                a1 := anchor_id
                a2 = 0
                a3 = proto.OPERATION_DERIVE_ROOT
                a4 = 0
                a5 = 0
                invoke init_req_header
                addr_stack @t0, frame.req
                mem32[t0 + proto.MessageHeader.auxiliary] = rmask:32

                addr_stack @t0, frame.call
                mem64[t0 + StorageRpcCall.channel_h] = ch_h
                mem64[t0 + StorageRpcCall.port_slot_ptr] = pslot
                addr_stack @t1, frame.req
                mem64[t0 + StorageRpcCall.request_ptr] = t1
                t1 = proto.MessageHeader.SIZE
                mem64[t0 + StorageRpcCall.request_bytes] = t1
                mem64[t0 + StorageRpcCall.send_handle] = srv_end
                addr_stack @t1, frame.rep
                mem64[t0 + StorageRpcCall.reply_ptr] = t1
                t1 = 64
                mem64[t0 + StorageRpcCall.reply_capacity] = t1

                a0 := t0
                invoke rpc_exchange
                if r0 ~= err.OK then
                    mem64[stack + frame.res_st] = r0
                    addr_stack @t0, frame.call
                    a1 = mem64[t0 + StorageRpcCall.send_handle]
                    if a1 ~= 0 then
                        a0 = sc.SYS_HANDLE_CLOSE
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                    end
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := cli_end
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    r0 = 0
                    r1 = mem64[stack + frame.res_st]
                    goto .done
                end

                r0 := cli_end
                r1 = err.OK
            .done:
            end
            ret
        end

    // transaction_begin(channel_h, port_slot_ptr) -> (ret0 = tx_id, ret1 = status)
    align 4
    transaction_begin:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = 0
                r1 = err.ERR_BAD_HANDLE
                ret
            end

            frame save abi.lr, locals(ch: u64, pslot: u64, call: u8[StorageRpcCall.SIZE], req: u8[64], rep: u8[64]), align 16
                mem64[stack + frame.ch] = a0
                mem64[stack + frame.pslot] = a1

                addr_stack @a0, frame.req
                a1 = 0
                a2 = 0
                a3 = proto.OPERATION_TRANSACTION_BEGIN
                a4 = 0
                a5 = 0
                invoke init_req_header

                addr_stack @t0, frame.call
                t1 = mem64[stack + frame.ch]
                mem64[t0 + StorageRpcCall.channel_h] = t1
                t1 = mem64[stack + frame.pslot]
                mem64[t0 + StorageRpcCall.port_slot_ptr] = t1
                addr_stack @t1, frame.req
                mem64[t0 + StorageRpcCall.request_ptr] = t1
                t1 = proto.MessageHeader.SIZE
                mem64[t0 + StorageRpcCall.request_bytes] = t1
                t1 = 0
                mem64[t0 + StorageRpcCall.send_handle] = t1
                addr_stack @t1, frame.rep
                mem64[t0 + StorageRpcCall.reply_ptr] = t1
                t1 = 64
                mem64[t0 + StorageRpcCall.reply_capacity] = t1

                a0 := t0
                invoke rpc_exchange
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end

                addr_stack @t0, frame.rep
                r0 = mem64[t0 + proto.MessageHeader.transaction_id]
                if r0 == 0 then
                    r1 = err.ERR_IO
                    goto .done
                end
                r1 = err.OK
            .done:
            end
            ret
        end

    // transaction_commit(channel_h, port_slot_ptr, tx_id) -> i32
    align 4
    transaction_commit:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = err.ERR_BAD_HANDLE
                ret
            end
            if a2 == 0 then
                r0 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, locals(ch: u64, pslot: u64, call: u8[StorageRpcCall.SIZE], req: u8[64], rep: u8[64]), align 16
                mem64[stack + frame.ch] = a0
                mem64[stack + frame.pslot] = a1

                addr_stack @a0, frame.req
                a1 = 0
                a3 = proto.OPERATION_TRANSACTION_COMMIT
                a4 = 0
                a5 = 0
                invoke init_req_header

                addr_stack @t0, frame.call
                t1 = mem64[stack + frame.ch]
                mem64[t0 + StorageRpcCall.channel_h] = t1
                t1 = mem64[stack + frame.pslot]
                mem64[t0 + StorageRpcCall.port_slot_ptr] = t1
                addr_stack @t1, frame.req
                mem64[t0 + StorageRpcCall.request_ptr] = t1
                t1 = proto.MessageHeader.SIZE
                mem64[t0 + StorageRpcCall.request_bytes] = t1
                t1 = 0
                mem64[t0 + StorageRpcCall.send_handle] = t1
                addr_stack @t1, frame.rep
                mem64[t0 + StorageRpcCall.reply_ptr] = t1
                t1 = 64
                mem64[t0 + StorageRpcCall.reply_capacity] = t1

                a0 := t0
                invoke rpc_exchange
            end
            ret
        end

    // transaction_abort(channel_h, port_slot_ptr, tx_id) -> i32
    align 4
    transaction_abort:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = err.ERR_BAD_HANDLE
                ret
            end
            if a2 == 0 then
                r0 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, locals(ch: u64, pslot: u64, call: u8[StorageRpcCall.SIZE], req: u8[64], rep: u8[64]), align 16
                mem64[stack + frame.ch] = a0
                mem64[stack + frame.pslot] = a1

                addr_stack @a0, frame.req
                a1 = 0
                a3 = proto.OPERATION_TRANSACTION_ABORT
                a4 = 0
                a5 = 0
                invoke init_req_header

                addr_stack @t0, frame.call
                t1 = mem64[stack + frame.ch]
                mem64[t0 + StorageRpcCall.channel_h] = t1
                t1 = mem64[stack + frame.pslot]
                mem64[t0 + StorageRpcCall.port_slot_ptr] = t1
                addr_stack @t1, frame.req
                mem64[t0 + StorageRpcCall.request_ptr] = t1
                t1 = proto.MessageHeader.SIZE
                mem64[t0 + StorageRpcCall.request_bytes] = t1
                t1 = 0
                mem64[t0 + StorageRpcCall.send_handle] = t1
                addr_stack @t1, frame.rep
                mem64[t0 + StorageRpcCall.reply_ptr] = t1
                t1 = 64
                mem64[t0 + StorageRpcCall.reply_capacity] = t1

                a0 := t0
                invoke rpc_exchange
            end
            ret
        end

    // read_file_bytes(channel_h, port_slot_ptr, file_id, file_offset, out_buf, byte_count)
    //   -> (ret0 = bytes_read, ret1 = status)
    align 4
    read_file_bytes:
        do
            let ch_h @ abi.s0, pslot @ abi.s1, file_id @ abi.s2, cur_off @ abi.s3, dst_p @ abi.s4, rem @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = 0
                r1 = err.ERR_BAD_HANDLE
                ret
            end
            if a5 == 0 then
                r0 = 0
                r1 = err.OK
                ret
            end
            if a4 == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(total_rd: u64, got_n: u64, call: u8[StorageRpcCall.SIZE], buf: u8[3840]), align 16
                ch_h := a0
                pslot := a1
                file_id := a2
                cur_off := a3
                dst_p := a4
                rem := a5
                t0 = 0
                mem64[stack + frame.total_rd] = t0

            .read_loop:
                if rem == 0 then
                    r0 = mem64[stack + frame.total_rd]
                    r1 = err.OK
                    goto .done
                end

                movi @t0, INLINE_CHUNK_MAX
                if rem <u t0 then
                    t0 := rem
                end
                mem64[stack + frame.got_n] = t0

                addr_stack @a0, frame.buf
                a1 := file_id
                a2 = 0
                a3 = proto.OPERATION_READ_BYTES
                a4 = proto.MESSAGE_FLAG_INLINE_DATA
                a5 = proto.TransferRequest.SIZE
                invoke init_req_header

                addr_stack @t0, frame.buf
                t0 += proto.MessageHeader.SIZE
                t1 = 1
                mem64[t0 + proto.TransferRequest.request_id] = t1
                mem64[t0 + proto.TransferRequest.object_id] = file_id
                t1 = 0
                mem64[t0 + proto.TransferRequest.transaction_id] = t1
                mem64[t0 + proto.TransferRequest.file_offset] = cur_off
                mem64[t0 + proto.TransferRequest.slab_offset] = t1
                t1 = mem64[stack + frame.got_n]
                mem64[t0 + proto.TransferRequest.byte_count] = t1
                t1 = 0
                mem32[t0 + proto.TransferRequest.slab_id] = t1:32
                t1 = proto.OPERATION_READ_BYTES
                mem16[t0 + proto.TransferRequest.operation] = t1
                t1 = proto.MESSAGE_FLAG_INLINE_DATA
                mem16[t0 + proto.TransferRequest.flags] = t1
                t1 = 0
                mem64[t0 + proto.TransferRequest.reserved] = t1

                addr_stack @t0, frame.call
                mem64[t0 + StorageRpcCall.channel_h] = ch_h
                mem64[t0 + StorageRpcCall.port_slot_ptr] = pslot
                addr_stack @t1, frame.buf
                mem64[t0 + StorageRpcCall.request_ptr] = t1
                mem64[t0 + StorageRpcCall.reply_ptr] = t1
                t1 = proto.MessageHeader.SIZE + proto.TransferRequest.SIZE
                mem64[t0 + StorageRpcCall.request_bytes] = t1
                t1 = 0
                mem64[t0 + StorageRpcCall.send_handle] = t1
                movi @t1, 3840
                mem64[t0 + StorageRpcCall.reply_capacity] = t1

                a0 := t0
                invoke rpc_exchange
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = mem64[stack + frame.total_rd]
                    goto .done
                end

                addr_stack @t0, frame.buf
                t1:32 = mem32[t0 + proto.MessageHeader.payload_bytes]
                if t1 <u proto.TransferReply.SIZE then
                    r0 = mem64[stack + frame.total_rd]
                    r1 = err.ERR_INVAL
                    goto .done
                end
                a2 = mem64[t0 + proto.MessageHeader.SIZE + proto.TransferReply.bytes_transferred]
                t1 -= proto.TransferReply.SIZE
                if a2 >u t1 then
                    r0 = mem64[stack + frame.total_rd]
                    r1 = err.ERR_INVAL
                    goto .done
                end
                if a2 >u rem then
                    a2 := rem
                end
                mem64[stack + frame.got_n] = a2

                if a2 ~= 0 then
                    a0 := dst_p
                    addr_stack @a1, frame.buf
                    a1 += proto.MessageHeader.SIZE + proto.TransferReply.SIZE
                    invoke copy_bytes_local
                    a2 = mem64[stack + frame.got_n]
                    dst_p += a2
                    cur_off += a2
                    rem -= a2
                    t0 = mem64[stack + frame.total_rd]
                    t0 += a2
                    mem64[stack + frame.total_rd] = t0
                else
                    r0 = mem64[stack + frame.total_rd]
                    r1 = err.OK
                    goto .done
                end

                addr_stack @t0, frame.buf
                t1:32 = mem32[t0 + proto.MessageHeader.SIZE + proto.TransferReply.flags]
                t1 &= TRANSFER_FLAG_EOF
                if t1 ~= 0 then
                    r0 = mem64[stack + frame.total_rd]
                    r1 = err.OK
                    goto .done
                end
                goto .read_loop
            .done:
            end
            ret
        end

    // write_file_bytes_in_tx(channel_h, port_slot_ptr, tx_id, file_id, file_offset, data_span_ptr) -> i32
    // Writes inline for <= 3700 B, or via a reusable temporary VmObj slab (up to 256 KiB/RPC, falling back
    // to 3700 B inline chunks if Job quota prevents slab allocation). Works for files of ANY size!
    align 4
    write_file_bytes_in_tx:
        do
            let ch_h @ abi.s0, pslot @ abi.s1, file_id @ abi.s2, cur_off @ abi.s3, src_p @ abi.s4, rem @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = err.ERR_BAD_HANDLE
                ret
            end
            if a5 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            t0 = mem64[a5 + StorageByteSpan.byte_count]
            if t0 == 0 then
                r0 = err.OK
                ret
            end
            t1 = mem64[a5 + StorageByteSpan.data]
            if t1 == 0 then
                r0 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(tx_id: u64, slab_id: u64, slab_va: u64, slab_aln: u64, chunk_n: u64, res_st: u64, call: u8[StorageRpcCall.SIZE], buf: u8[3824]), align 16
                ch_h := a0
                pslot := a1
                mem64[stack + frame.tx_id] = a2
                file_id := a3
                cur_off := a4
                src_p = mem64[a5 + StorageByteSpan.data]
                rem = mem64[a5 + StorageByteSpan.byte_count]
                t0 = 0
                mem64[stack + frame.slab_id] = t0
                mem64[stack + frame.slab_va] = t0
                mem64[stack + frame.slab_aln] = t0

                // Large write (> 3700 B): try registering a reusable temporary VmObj slab up to 256 KiB
                movi @t0, INLINE_CHUNK_MAX
                if rem >u t0 then
                    movi @a2, TEMP_SLAB_MAX_BYTES
                    if rem <u a2 then
                        a2 := rem
                    end
                    a0 := ch_h
                    a1 := pslot
                    addr_stack @a3, frame.slab_va
                    addr_stack @a4, frame.slab_aln
                    invoke register_temp_slab
                    if r1 == err.OK then
                        mem64[stack + frame.slab_id] = r0
                        goto .slab_loop
                    end
                end

                // Inline chunk loop (<= 3700 B per RPC)
            .inline_loop:
                if rem == 0 then
                    r0 = err.OK
                    goto .done
                end
                movi @t0, INLINE_CHUNK_MAX
                if rem <u t0 then
                    t0 := rem
                end
                mem64[stack + frame.chunk_n] = t0

                addr_stack @a0, frame.buf
                a1 := file_id
                a2 = mem64[stack + frame.tx_id]
                a3 = proto.OPERATION_WRITE_BYTES
                a4 = proto.MESSAGE_FLAG_INLINE_DATA
                a5 := t0
                a5 += proto.TransferRequest.SIZE
                invoke init_req_header

                addr_stack @t0, frame.buf
                t0 += proto.MessageHeader.SIZE
                t1 = 1
                mem64[t0 + proto.TransferRequest.request_id] = t1
                mem64[t0 + proto.TransferRequest.object_id] = file_id
                t1 = mem64[stack + frame.tx_id]
                mem64[t0 + proto.TransferRequest.transaction_id] = t1
                mem64[t0 + proto.TransferRequest.file_offset] = cur_off
                t1 = 0
                mem64[t0 + proto.TransferRequest.slab_offset] = t1
                t1 = mem64[stack + frame.chunk_n]
                mem64[t0 + proto.TransferRequest.byte_count] = t1
                t1 = 0
                mem32[t0 + proto.TransferRequest.slab_id] = t1:32
                t1 = proto.OPERATION_WRITE_BYTES
                mem16[t0 + proto.TransferRequest.operation] = t1
                t1 = proto.MESSAGE_FLAG_INLINE_DATA
                mem16[t0 + proto.TransferRequest.flags] = t1
                t1 = 0
                mem64[t0 + proto.TransferRequest.reserved] = t1

                a0 := t0
                a0 += proto.TransferRequest.SIZE
                a1 := src_p
                a2 = mem64[stack + frame.chunk_n]
                invoke copy_bytes_local

                addr_stack @t0, frame.call
                mem64[t0 + StorageRpcCall.channel_h] = ch_h
                mem64[t0 + StorageRpcCall.port_slot_ptr] = pslot
                addr_stack @t1, frame.buf
                mem64[t0 + StorageRpcCall.request_ptr] = t1
                mem64[t0 + StorageRpcCall.reply_ptr] = t1
                t1 = mem64[stack + frame.chunk_n]
                t1 += proto.MessageHeader.SIZE + proto.TransferRequest.SIZE
                mem64[t0 + StorageRpcCall.request_bytes] = t1
                t1 = 0
                mem64[t0 + StorageRpcCall.send_handle] = t1
                movi @t1, 3824
                mem64[t0 + StorageRpcCall.reply_capacity] = t1

                a0 := t0
                invoke rpc_exchange
                if r0 ~= err.OK then
                    goto .done
                end

                t0 = mem64[stack + frame.chunk_n]
                src_p += t0
                cur_off += t0
                rem -= t0
                goto .inline_loop

                // Registered VmObj slab loop (up to 256 KiB per RPC)
            .slab_loop:
                if rem == 0 then
                    t0 = err.OK
                    mem64[stack + frame.res_st] = t0
                    goto .slab_cleanup
                end
                t0 = mem64[stack + frame.slab_aln]
                movi @t1, TEMP_SLAB_MAX_BYTES
                if t0 >u t1 then
                    t0 := t1
                end
                if rem <u t0 then
                    t0 := rem
                end
                mem64[stack + frame.chunk_n] = t0

                a0 = mem64[stack + frame.slab_va]
                a1 := src_p
                a2 := t0
                invoke copy_bytes_local

                addr_stack @a0, frame.buf
                a1 := file_id
                a2 = mem64[stack + frame.tx_id]
                a3 = proto.OPERATION_WRITE_BYTES
                a4 = proto.MESSAGE_FLAG_SLAB_DATA
                a5 = proto.TransferRequest.SIZE
                invoke init_req_header

                addr_stack @t0, frame.buf
                t0 += proto.MessageHeader.SIZE
                t1 = 1
                mem64[t0 + proto.TransferRequest.request_id] = t1
                mem64[t0 + proto.TransferRequest.object_id] = file_id
                t1 = mem64[stack + frame.tx_id]
                mem64[t0 + proto.TransferRequest.transaction_id] = t1
                mem64[t0 + proto.TransferRequest.file_offset] = cur_off
                t1 = 0
                mem64[t0 + proto.TransferRequest.slab_offset] = t1
                t1 = mem64[stack + frame.chunk_n]
                mem64[t0 + proto.TransferRequest.byte_count] = t1
                t1 = mem64[stack + frame.slab_id]
                mem32[t0 + proto.TransferRequest.slab_id] = t1:32
                t1 = proto.OPERATION_WRITE_BYTES
                mem16[t0 + proto.TransferRequest.operation] = t1
                t1 = proto.MESSAGE_FLAG_SLAB_DATA
                mem16[t0 + proto.TransferRequest.flags] = t1
                t1 = 0
                mem64[t0 + proto.TransferRequest.reserved] = t1

                addr_stack @t0, frame.call
                mem64[t0 + StorageRpcCall.channel_h] = ch_h
                mem64[t0 + StorageRpcCall.port_slot_ptr] = pslot
                addr_stack @t1, frame.buf
                mem64[t0 + StorageRpcCall.request_ptr] = t1
                mem64[t0 + StorageRpcCall.reply_ptr] = t1
                t1 = proto.MessageHeader.SIZE + proto.TransferRequest.SIZE
                mem64[t0 + StorageRpcCall.request_bytes] = t1
                t1 = 0
                mem64[t0 + StorageRpcCall.send_handle] = t1
                movi @t1, 3824
                mem64[t0 + StorageRpcCall.reply_capacity] = t1

                a0 := t0
                invoke rpc_exchange
                if r0 ~= err.OK then
                    mem64[stack + frame.res_st] = r0
                    goto .slab_cleanup
                end

                t0 = mem64[stack + frame.chunk_n]
                src_p += t0
                cur_off += t0
                rem -= t0
                goto .slab_loop

            .slab_cleanup:
                a0 := ch_h
                a1 := pslot
                a2 = mem64[stack + frame.slab_id]
                a3 = mem64[stack + frame.slab_va]
                a4 = mem64[stack + frame.slab_aln]
                invoke unregister_temp_slab
                r0 = mem64[stack + frame.res_st]
            .done:
            end
            ret
        end

    // write_file_bytes(channel_h, port_slot_ptr, file_id, file_offset, data_ptr, data_bytes) -> i32
    align 4
    write_file_bytes:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0
            frame save abi.lr, locals(span: u8[StorageByteSpan.SIZE]), align 16
                addr_stack @t0, frame.span
                mem64[t0 + StorageByteSpan.data] = a4
                mem64[t0 + StorageByteSpan.byte_count] = a5
                a4 := a3
                a3 := a2
                a2 = 0
                a5 := t0
                invoke write_file_bytes_in_tx
            end
            ret
        end

    // set_file_size_in_tx(channel_h, port_slot_ptr, tx_id, file_id, new_size_bytes) -> i32
    align 4
    set_file_size_in_tx:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = err.ERR_BAD_HANDLE
                ret
            end

            frame save abi.lr, locals(ch: u64, pslot: u64, new_sz: u64, call: u8[StorageRpcCall.SIZE], req: u8[64], rep: u8[160]), align 16
                mem64[stack + frame.ch] = a0
                mem64[stack + frame.pslot] = a1
                mem64[stack + frame.new_sz] = a4

                addr_stack @a0, frame.req
                a1 := a3
                a3 = proto.OPERATION_SET_FILE_SIZE
                a4 = 0
                a5 = 8
                invoke init_req_header
                addr_stack @t0, frame.req
                t1 = mem64[stack + frame.new_sz]
                mem64[t0 + proto.MessageHeader.SIZE] = t1

                addr_stack @t0, frame.call
                t1 = mem64[stack + frame.ch]
                mem64[t0 + StorageRpcCall.channel_h] = t1
                t1 = mem64[stack + frame.pslot]
                mem64[t0 + StorageRpcCall.port_slot_ptr] = t1
                addr_stack @t1, frame.req
                mem64[t0 + StorageRpcCall.request_ptr] = t1
                t1 = proto.MessageHeader.SIZE + 8
                mem64[t0 + StorageRpcCall.request_bytes] = t1
                t1 = 0
                mem64[t0 + StorageRpcCall.send_handle] = t1
                addr_stack @t1, frame.rep
                mem64[t0 + StorageRpcCall.reply_ptr] = t1
                t1 = 160
                mem64[t0 + StorageRpcCall.reply_capacity] = t1

                a0 := t0
                invoke rpc_exchange
            end
            ret
        end

    // set_file_size(channel_h, port_slot_ptr, file_id, new_size_bytes) -> i32
    align 4
    set_file_size:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            frame save abi.lr, align 16
                a4 := a3
                a3 := a2
                a2 = 0
                invoke set_file_size_in_tx
            end
            ret
        end

    // write_path_atomic(channel_h, port_slot_ptr, path_ptr, path_bytes, data_ptr, data_bytes) -> i32
    // Resolves parent directory, begins MVCC transaction, creates a temporary sibling file
    // (.tmp.<leaf>, bounded to <= 240 B), writes all bytes to the temp file, and atomically
    // replaces the target via rename_child_with_flags(..., tx_id, RENAME_FLAG_REPLACE) before
    // committing (aborting cleanly rolls back the temp file without ever touching the live file).
    align 4
    write_path_atomic:
        do
            let ch_h @ abi.s0, pslot @ abi.s1, parent_id @ abi.s2, tx_id @ abi.s3, file_id @ abi.s4, err_st @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = err.ERR_BAD_HANDLE
                ret
            end
            if a2 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            if a3 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            if a5 ~= 0 then
                if a4 == 0 then
                    r0 = err.ERR_INVAL
                    ret
                end
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(clean_p: u64, clean_n: u64, leaf_p: u64, leaf_n: u64, data_p: u64, data_n: u64, tmp_n: u64, try_idx: u64, span: u8[StorageByteSpan.SIZE], rargs: u8[StorageRenameArgs.SIZE], info: u8[proto.ObjectInfo.SIZE], tmp_name: u8[240]), align 16
                ch_h := a0
                pslot := a1
                mem64[stack + frame.data_p] = a4
                mem64[stack + frame.data_n] = a5

                a0 := a2
                a1 := a3
                invoke strip_slashes
                if r1 == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                mem64[stack + frame.clean_p] = r0
                mem64[stack + frame.clean_n] = r1

                a0 := r0
                a1 := r1
                invoke split_parent_leaf
                if r0 == 0 then
                    if r1 == 0 then
                        parent_id = 0
                        t0 = mem64[stack + frame.clean_p]
                        t1 = mem64[stack + frame.clean_n]
                        mem64[stack + frame.leaf_p] = t0
                        mem64[stack + frame.leaf_n] = t1
                        goto .have_parent
                    end
                end

                // Compute leaf slice [leaf_off..clean_n) and resolve parent dir [0..parent_len)
                t0 = mem64[stack + frame.clean_p]
                t0 += r1
                mem64[stack + frame.leaf_p] = t0
                t0 = mem64[stack + frame.clean_n]
                if r1 >=u t0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                t0 -= r1
                mem64[stack + frame.leaf_n] = t0

                a4 := r0
                a0 := ch_h
                a1 := pslot
                a2 = 0
                a3 = mem64[stack + frame.clean_p]
                addr_stack @a5, frame.info
                invoke open_path
                if r0 ~= err.OK then
                    goto .done
                end
                addr_stack @t0, frame.info
                t1 = mem16[t0 + proto.ObjectInfo.kind]
                if t1 ~= proto.OBJECT_KIND_DIRECTORY then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                parent_id = mem64[t0 + proto.ObjectInfo.object_id]

            .have_parent:
                t0 = mem64[stack + frame.leaf_n]
                if t0 == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                a0 := ch_h
                a1 := pslot
                invoke transaction_begin
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                tx_id := r0

                // Create temp sibling inside MVCC tx: ".tmp.<leaf>" (<= 240 B),
                // falling back to ".tmp1.<leaf>"..".tmp9.<leaf>" if a stale temp collides.
                t0 = 0
                mem64[stack + frame.try_idx] = t0
            .try_create_tmp:
                addr_stack @a0, frame.tmp_name
                t0 = '.'
                mem8[a0 + 0] = t0
                t0 = 't'
                mem8[a0 + 1] = t0
                t0 = 'm'
                mem8[a0 + 2] = t0
                t0 = 'p'
                mem8[a0 + 3] = t0
                t1 = mem64[stack + frame.try_idx]
                if t1 == 0 then
                    t0 = '.'
                    mem8[a0 + 4] = t0
                    a0 += 5
                    t0 = 235
                else
                    t0 = '0'
                    t0 += t1
                    mem8[a0 + 4] = t0
                    t0 = '.'
                    mem8[a0 + 5] = t0
                    a0 += 6
                    t0 = 234
                end

                a2 = mem64[stack + frame.leaf_n]
                if a2 >u t0 then
                    a2 := t0
                end
                if t1 == 0 then
                    t0 := a2
                    t0 += 5
                else
                    t0 := a2
                    t0 += 6
                end
                mem64[stack + frame.tmp_n] = t0

                a1 = mem64[stack + frame.leaf_p]
                invoke copy_bytes_local

                addr_stack @t0, frame.span
                addr_stack @t1, frame.tmp_name
                mem64[t0 + StorageByteSpan.data] = t1
                t1 = mem64[stack + frame.tmp_n]
                mem64[t0 + StorageByteSpan.byte_count] = t1

                a0 := ch_h
                a1 := pslot
                a2 := tx_id
                a3 := parent_id
                a4 = proto.OBJECT_KIND_FILE
                a5 := t0
                invoke create_object_in_tx
                if r1 ~= err.OK then
                    movi @t0, err.ERR_EXISTS
                    if r1 == t0 then
                        t1 = mem64[stack + frame.try_idx]
                        if t1 <u 9 then
                            t1 += 1
                            mem64[stack + frame.try_idx] = t1
                            goto .try_create_tmp
                        end
                    end
                    err_st := r1
                    goto .abort_tx
                end
                file_id := r0

                t1 = mem64[stack + frame.data_n]
                if t1 ~= 0 then
                    addr_stack @t0, frame.span
                    a0 = mem64[stack + frame.data_p]
                    mem64[t0 + StorageByteSpan.data] = a0
                    mem64[t0 + StorageByteSpan.byte_count] = t1

                    a0 := ch_h
                    a1 := pslot
                    a2 := tx_id
                    a3 := file_id
                    a4 = 0
                    a5 := t0
                    invoke write_file_bytes_in_tx
                    if r0 ~= err.OK then
                        err_st := r0
                        goto .abort_tx
                    end
                end

                // Atomically swap temp sibling into target leaf inside the MVCC transaction
                addr_stack @t0, frame.rargs
                mem64[t0 + StorageRenameArgs.src_parent_id] = parent_id
                addr_stack @t1, frame.tmp_name
                mem64[t0 + StorageRenameArgs.src_name_ptr] = t1
                t1 = mem64[stack + frame.tmp_n]
                mem64[t0 + StorageRenameArgs.src_name_bytes] = t1
                mem64[t0 + StorageRenameArgs.dst_parent_id] = parent_id
                t1 = mem64[stack + frame.leaf_p]
                mem64[t0 + StorageRenameArgs.dst_name_ptr] = t1
                t1 = mem64[stack + frame.leaf_n]
                mem64[t0 + StorageRenameArgs.dst_name_bytes] = t1

                a0 := ch_h
                a1 := pslot
                a2 := t0
                a3 := tx_id
                a4 = proto.RENAME_FLAG_REPLACE
                invoke rename_child_with_flags
                if r0 ~= err.OK then
                    err_st := r0
                    goto .abort_tx
                end

                a0 := ch_h
                a1 := pslot
                a2 := tx_id
                invoke transaction_commit
                goto .done

            .abort_tx:
                a0 := ch_h
                a1 := pslot
                a2 := tx_id
                invoke transaction_abort
                r0 := err_st
            .done:
            end
            ret
        end

    // snapshot_create(channel_h, port_slot_ptr, name_ptr, name_bytes) -> (ret0 = snapshot_id, ret1 = status)
    // Creates a volume snapshot with an optional UTF-8 name (0..64 bytes, no NUL or '/').
    align 4
    snapshot_create:
        do
            let ch_h @ abi.s0, pslot @ abi.s1, name_p @ abi.s2, name_n @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = 0
                r1 = err.ERR_BAD_HANDLE
                ret
            end
            if a3 ~= 0 then
                if a2 == 0 then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    ret
                end
                if a3 >u 64 then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    ret
                end
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(call: u8[StorageRpcCall.SIZE], req: u8[128], rep: u8[128]), align 16
                ch_h := a0
                pslot := a1
                name_p := a2
                name_n := a3

                addr_stack @a0, frame.req
                a1 = 0
                a2 = 0
                a3 = proto.OPERATION_SNAPSHOT_CONTROL
                if name_n ~= 0 then
                    a4 = proto.MESSAGE_FLAG_INLINE_DATA
                else
                    a4 = 0
                end
                a5 := name_n
                invoke init_req_header

                addr_stack @t0, frame.req
                t1 = proto.SNAPSHOT_OP_CREATE
                mem32[t0 + proto.MessageHeader.auxiliary] = t1:32

                if name_n ~= 0 then
                    a0 := t0
                    a0 += proto.MessageHeader.SIZE
                    a1 := name_p
                    a2 := name_n
                    invoke copy_bytes_local
                end

                addr_stack @t0, frame.call
                mem64[t0 + StorageRpcCall.channel_h] = ch_h
                mem64[t0 + StorageRpcCall.port_slot_ptr] = pslot
                addr_stack @t1, frame.req
                mem64[t0 + StorageRpcCall.request_ptr] = t1
                t1 := name_n
                t1 += proto.MessageHeader.SIZE
                mem64[t0 + StorageRpcCall.request_bytes] = t1
                t1 = 0
                mem64[t0 + StorageRpcCall.send_handle] = t1
                addr_stack @t1, frame.rep
                mem64[t0 + StorageRpcCall.reply_ptr] = t1
                t1 = 128
                mem64[t0 + StorageRpcCall.reply_capacity] = t1

                a0 := t0
                invoke rpc_exchange
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end

                addr_stack @t0, frame.rep
                r0 = mem64[t0 + proto.MessageHeader.object_id]
                if r0 == 0 then
                    addr_stack @t1, frame.call
                    t1 = mem64[t1 + StorageRpcCall.reply_bytes]
                    if t1 >=u proto.MessageHeader.SIZE + 8 then
                        r0 = mem64[t0 + proto.MessageHeader.SIZE]
                    end
                end
                r1 = err.OK
            .done:
            end
            ret
        end

    // snapshot_delete(channel_h, port_slot_ptr, snapshot_id) -> i32
    align 4
    snapshot_delete:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = err.ERR_BAD_HANDLE
                ret
            end
            if a2 == 0 then
                r0 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, locals(ch: u64, pslot: u64, call: u8[StorageRpcCall.SIZE], req: u8[64], rep: u8[64]), align 16
                mem64[stack + frame.ch] = a0
                mem64[stack + frame.pslot] = a1

                a1 := a2
                addr_stack @a0, frame.req
                a2 = 0
                a3 = proto.OPERATION_SNAPSHOT_CONTROL
                a4 = 0
                a5 = 0
                invoke init_req_header

                addr_stack @t0, frame.req
                t1 = proto.SNAPSHOT_OP_DELETE
                mem32[t0 + proto.MessageHeader.auxiliary] = t1:32

                addr_stack @t0, frame.call
                t1 = mem64[stack + frame.ch]
                mem64[t0 + StorageRpcCall.channel_h] = t1
                t1 = mem64[stack + frame.pslot]
                mem64[t0 + StorageRpcCall.port_slot_ptr] = t1
                addr_stack @t1, frame.req
                mem64[t0 + StorageRpcCall.request_ptr] = t1
                t1 = proto.MessageHeader.SIZE
                mem64[t0 + StorageRpcCall.request_bytes] = t1
                t1 = 0
                mem64[t0 + StorageRpcCall.send_handle] = t1
                addr_stack @t1, frame.rep
                mem64[t0 + StorageRpcCall.reply_ptr] = t1
                t1 = 64
                mem64[t0 + StorageRpcCall.reply_capacity] = t1

                a0 := t0
                invoke rpc_exchange
            end
            ret
        end

    // snapshot_list(channel_h, port_slot_ptr, out_buf, out_cap) -> (ret0 = entry_count, ret1 = payload_bytes >= 0 or negative err)
    // Writes packed [SnapshotListEntry + align_up_8(name_bytes)] records into out_buf.
    align 4
    snapshot_list:
        do
            let out_p @ abi.s0, out_cap @ abi.s1, cnt @ abi.s2, pay_len @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = 0
                r1 = err.ERR_BAD_HANDLE
                ret
            end
            if a3 ~= 0 then
                if a2 == 0 then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    ret
                end
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(ch: u64, pslot: u64, call: u8[StorageRpcCall.SIZE], req: u8[64], rep: u8[3840]), align 16
                mem64[stack + frame.ch] = a0
                mem64[stack + frame.pslot] = a1
                out_p := a2
                out_cap := a3

                addr_stack @a0, frame.req
                a1 = 0
                a2 = 0
                a3 = proto.OPERATION_SNAPSHOT_CONTROL
                a4 = 0
                a5 = 0
                invoke init_req_header

                addr_stack @t0, frame.req
                t1 = proto.SNAPSHOT_OP_LIST
                mem32[t0 + proto.MessageHeader.auxiliary] = t1:32

                addr_stack @t0, frame.call
                t1 = mem64[stack + frame.ch]
                mem64[t0 + StorageRpcCall.channel_h] = t1
                t1 = mem64[stack + frame.pslot]
                mem64[t0 + StorageRpcCall.port_slot_ptr] = t1
                addr_stack @t1, frame.req
                mem64[t0 + StorageRpcCall.request_ptr] = t1
                t1 = proto.MessageHeader.SIZE
                mem64[t0 + StorageRpcCall.request_bytes] = t1
                t1 = 0
                mem64[t0 + StorageRpcCall.send_handle] = t1
                addr_stack @t1, frame.rep
                mem64[t0 + StorageRpcCall.reply_ptr] = t1
                movi @t1, 3840
                mem64[t0 + StorageRpcCall.reply_capacity] = t1

                a0 := t0
                invoke rpc_exchange
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end

                addr_stack @t0, frame.rep
                cnt:32 = mem32[t0 + proto.MessageHeader.auxiliary]
                pay_len:32 = mem32[t0 + proto.MessageHeader.payload_bytes]

                addr_stack @t1, frame.call
                t1 = mem64[t1 + StorageRpcCall.reply_bytes]
                if t1 <u proto.MessageHeader.SIZE then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end
                t1 -= proto.MessageHeader.SIZE
                if pay_len >u t1 then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end
                if pay_len >u out_cap then
                    r0 = 0
                    r1 = err.ERR_RANGE
                    goto .done
                end

                if pay_len ~= 0 then
                    a0 := out_p
                    addr_stack @a1, frame.rep
                    a1 += proto.MessageHeader.SIZE
                    a2 := pay_len
                    invoke copy_bytes_local
                end
                r0 := cnt
                r1 := pay_len
            .done:
            end
            ret
        end

    // snapshot_rollback_subtree(channel_h, port_slot_ptr, snapshot_id, path_ptr, path_bytes) -> i32
    // Atomically rolls back ONLY the named subtree (e.g. "System") from snapshot_id without affecting
    // concurrent writes to sibling subtrees (/Home, /Settings, /Volumes).
    align 4
    snapshot_rollback_subtree:
        do
            let ch_h @ abi.s0, pslot @ abi.s1, snap_id @ abi.s2, path_p @ abi.s3, path_n @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = err.ERR_BAD_HANDLE
                ret
            end
            if a2 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            if a3 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            if a4 == 0 then
                r0 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(slab_id: u64, slab_va: u64, slab_aln: u64, res_st: u64, call: u8[StorageRpcCall.SIZE], buf: u8[3824]), align 16
                ch_h := a0
                pslot := a1
                snap_id := a2
                path_p := a3
                path_n := a4
                t0 = 0
                mem64[stack + frame.slab_id] = t0
                mem64[stack + frame.slab_va] = t0
                mem64[stack + frame.slab_aln] = t0

                movi @t0, INLINE_CHUNK_MAX
                if path_n <=u t0 then
                    addr_stack @a0, frame.buf
                    a1 := snap_id
                    a2 = 0
                    a3 = proto.OPERATION_SNAPSHOT_CONTROL
                    a4 = proto.MESSAGE_FLAG_INLINE_DATA
                    a5 := path_n
                    a5 += proto.SnapshotRollbackSubtreeRequest.SIZE
                    invoke init_req_header

                    addr_stack @t0, frame.buf
                    t1 = proto.SNAPSHOT_OP_ROLLBACK_SUBTREE
                    mem32[t0 + proto.MessageHeader.auxiliary] = t1:32

                    t0 += proto.MessageHeader.SIZE
                    mem64[t0 + proto.SnapshotRollbackSubtreeRequest.snapshot_id] = snap_id
                    t1 = 0
                    mem32[t0 + proto.SnapshotRollbackSubtreeRequest.path + proto.NameSpan.slab_id] = t1:32
                    mem32[t0 + proto.SnapshotRollbackSubtreeRequest.path + proto.NameSpan.reserved] = t1:32
                    mem64[t0 + proto.SnapshotRollbackSubtreeRequest.path + proto.NameSpan.slab_offset] = t1
                    mem64[t0 + proto.SnapshotRollbackSubtreeRequest.path + proto.NameSpan.byte_count] = path_n

                    a0 := t0
                    a0 += proto.SnapshotRollbackSubtreeRequest.SIZE
                    a1 := path_p
                    a2 := path_n
                    invoke copy_bytes_local

                    t1 := path_n
                    t1 += proto.MessageHeader.SIZE + proto.SnapshotRollbackSubtreeRequest.SIZE
                else
                    a0 := ch_h
                    a1 := pslot
                    a2 := path_n
                    addr_stack @a3, frame.slab_va
                    addr_stack @a4, frame.slab_aln
                    invoke register_temp_slab
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    mem64[stack + frame.slab_id] = r0

                    a0 = mem64[stack + frame.slab_va]
                    a1 := path_p
                    a2 := path_n
                    invoke copy_bytes_local

                    addr_stack @a0, frame.buf
                    a1 := snap_id
                    a2 = 0
                    a3 = proto.OPERATION_SNAPSHOT_CONTROL
                    a4 = proto.MESSAGE_FLAG_SLAB_DATA
                    a5 = proto.SnapshotRollbackSubtreeRequest.SIZE
                    invoke init_req_header

                    addr_stack @t0, frame.buf
                    t1 = proto.SNAPSHOT_OP_ROLLBACK_SUBTREE
                    mem32[t0 + proto.MessageHeader.auxiliary] = t1:32

                    t0 += proto.MessageHeader.SIZE
                    mem64[t0 + proto.SnapshotRollbackSubtreeRequest.snapshot_id] = snap_id
                    t1 = mem64[stack + frame.slab_id]
                    mem32[t0 + proto.SnapshotRollbackSubtreeRequest.path + proto.NameSpan.slab_id] = t1:32
                    t1 = 0
                    mem32[t0 + proto.SnapshotRollbackSubtreeRequest.path + proto.NameSpan.reserved] = t1:32
                    mem64[t0 + proto.SnapshotRollbackSubtreeRequest.path + proto.NameSpan.slab_offset] = t1
                    mem64[t0 + proto.SnapshotRollbackSubtreeRequest.path + proto.NameSpan.byte_count] = path_n

                    t1 = proto.MessageHeader.SIZE + proto.SnapshotRollbackSubtreeRequest.SIZE
                end

                addr_stack @t0, frame.call
                mem64[t0 + StorageRpcCall.channel_h] = ch_h
                mem64[t0 + StorageRpcCall.port_slot_ptr] = pslot
                addr_stack @a1, frame.buf
                mem64[t0 + StorageRpcCall.request_ptr] = a1
                mem64[t0 + StorageRpcCall.reply_ptr] = a1
                mem64[t0 + StorageRpcCall.request_bytes] = t1
                t1 = 0
                mem64[t0 + StorageRpcCall.send_handle] = t1
                movi @t1, 3824
                mem64[t0 + StorageRpcCall.reply_capacity] = t1

                a0 := t0
                invoke rpc_exchange
                mem64[stack + frame.res_st] = r0

                t0 = mem64[stack + frame.slab_id]
                if t0 ~= 0 then
                    a0 := ch_h
                    a1 := pslot
                    a2 := t0
                    a3 = mem64[stack + frame.slab_va]
                    a4 = mem64[stack + frame.slab_aln]
                    invoke unregister_temp_slab
                end
                r0 = mem64[stack + frame.res_st]
            .done:
            end
            ret
        end

    // flush_volume(channel_h, port_slot_ptr) -> i32
    align 4
    flush_volume:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = err.ERR_BAD_HANDLE
                ret
            end

            frame save abi.lr, locals(ch: u64, pslot: u64, call: u8[StorageRpcCall.SIZE], req: u8[64], rep: u8[160]), align 16
                mem64[stack + frame.ch] = a0
                mem64[stack + frame.pslot] = a1

                addr_stack @a0, frame.req
                a1 = 0
                a2 = 0
                a3 = proto.OPERATION_FLUSH
                a4 = 0
                a5 = 0
                invoke init_req_header

                addr_stack @t0, frame.call
                t1 = mem64[stack + frame.ch]
                mem64[t0 + StorageRpcCall.channel_h] = t1
                t1 = mem64[stack + frame.pslot]
                mem64[t0 + StorageRpcCall.port_slot_ptr] = t1
                addr_stack @t1, frame.req
                mem64[t0 + StorageRpcCall.request_ptr] = t1
                t1 = proto.MessageHeader.SIZE
                mem64[t0 + StorageRpcCall.request_bytes] = t1
                t1 = 0
                mem64[t0 + StorageRpcCall.send_handle] = t1
                addr_stack @t1, frame.rep
                mem64[t0 + StorageRpcCall.reply_ptr] = t1
                t1 = 160
                mem64[t0 + StorageRpcCall.reply_capacity] = t1

                a0 := t0
                invoke rpc_exchange
            end
            ret
        end

    // unmount_volume(channel_h, port_slot_ptr) -> i32
    align 4
    unmount_volume:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = err.ERR_BAD_HANDLE
                ret
            end

            frame save abi.lr, locals(ch: u64, pslot: u64, call: u8[StorageRpcCall.SIZE], req: u8[64], rep: u8[64]), align 16
                mem64[stack + frame.ch] = a0
                mem64[stack + frame.pslot] = a1

                addr_stack @a0, frame.req
                a1 = 0
                a2 = 0
                a3 = proto.OPERATION_UNMOUNT
                a4 = 0
                a5 = 0
                invoke init_req_header

                addr_stack @t0, frame.call
                t1 = mem64[stack + frame.ch]
                mem64[t0 + StorageRpcCall.channel_h] = t1
                t1 = mem64[stack + frame.pslot]
                mem64[t0 + StorageRpcCall.port_slot_ptr] = t1
                addr_stack @t1, frame.req
                mem64[t0 + StorageRpcCall.request_ptr] = t1
                t1 = proto.MessageHeader.SIZE
                mem64[t0 + StorageRpcCall.request_bytes] = t1
                t1 = 0
                mem64[t0 + StorageRpcCall.send_handle] = t1
                addr_stack @t1, frame.rep
                mem64[t0 + StorageRpcCall.reply_ptr] = t1
                t1 = 64
                mem64[t0 + StorageRpcCall.reply_capacity] = t1

                a0 := t0
                invoke rpc_exchange
            end
            ret
        end
end
