// src/l0_abi/ipc_types.asm — L0 ABI: Ports, Async Events, ChannelEnd, ByteStream & Console Frames (0 bytes emitted)
// Spec: docs/spec/05-syscall-abi-ports-and-ipc.md §5–§6, 12-overseer-bare-metal-init.md

// ---- Port Event Kinds (PortEvent.kind) ----
PORT_EV_COMPLETE        = 1
PORT_EV_READY           = 2
PORT_EV_TIMER           = 3
PORT_EV_FAULT           = 4
PORT_EV_INPUT           = 5
PORT_EV_PRESENT_FB      = 6
PORT_EV_BUF_RELEASE     = 7

// ---- Port Event Flags (PortEvent.flags) ----
EV_F_COALESCED          = 1 << 0
EV_F_PEER_CLOSED        = 1 << 1

// ---- Port Readiness Signal Bits (port_bind signals / PortEvent.result0) ----
SIG_READABLE            = 1 << 0
SIG_WRITABLE            = 1 << 1
SIG_PEER_CLOSED         = 1 << 2
SIG_PROC_TERMINATED     = 1 << 3

// ---- Port Bind Flags (sys_port_bind flags) ----
PORT_BIND_UNBIND        = 1 << 0

// ---- IoSubmitEntry Opcodes ----
IO_OP_READ              = 1
IO_OP_WRITE             = 2
IO_OP_FLUSH             = 3
IO_OP_TX_COMMIT         = 4
IO_OP_DEV_SUBMIT        = 5
IO_OP_PRESENT           = 6
IO_OP_NET_TX            = 7
IO_OP_NET_RX            = 8
IO_OP_DISCARD           = 9

// ---- ChannelEnd & ByteStream Constants ----
CHAN_MAX_MSG_BYTES      = 4096
CHAN_MAX_MSG_HANDLES    = 8
CHAN_MAX_DEPTH          = 1024

STREAM_SHUT_WR          = 1 << 0
STREAM_SHUT_RD          = 1 << 1
STREAM_ABORT            = 1 << 2
STREAM_MIN_CAP          = 4096
STREAM_DEFAULT_CAP      = 65536
STREAM_MAX_CAP          = 1048576

// ---- Console Control Frame Kinds (Pure Userspace Pairing, Zero Kernel PTY) ----
CON_RESIZE              = 1
CON_CANCEL              = 2
CON_HANGUP              = 3
CON_FOCUS               = 4

// ---- Frozen 64-Byte PortEvent (1 cache line) ----
struct PortEvent, layout=c
    user_key: u64                           // +0x00  caller-supplied opaque correlation key
    req_id:   u64                           // +0x08  matching req_id (0 for readiness/input)
    kind:     u16                           // +0x10  PORT_EV_* (1..7)
    flags:    u16                           // +0x12  EV_F_*
    status:   i32                           // +0x14  canonical error code (OK or ERR_*)
    result0:  u64                           // +0x18  bytes transferred / ready mask / latch_time_ns
    result1:  u64                           // +0x20  secondary payload (exit_status, aux)
    payload:  u8[24]                        // +0x28  inline tail
end
assert PortEvent.SIZE == 64

// ---- Frozen 64-Byte IoSubmitEntry (1 cache line) ----
struct IoSubmitEntry, layout=c
    user_key:   u64                         // +0x00
    target:     u64                         // +0x08  Handle
    buf_handle: u64                         // +0x10  Handle
    opcode:     u16                         // +0x18
    flags:      u16                         // +0x1A
    aux32:      u32                         // +0x1C
    target_off: u64                         // +0x20
    buf_off:    u64                         // +0x28
    len:        u64                         // +0x30
    req_id:     u64                         // +0x38
end
assert IoSubmitEntry.SIZE == 64

// ---- Frozen 128-Byte PortRingHeader (2x64B cache lines; Spec 05 §5.2) ----
PORT_RING_MAGIC         = 0x50524E47        // "PRNG"
PORT_RING_VERSION       = 1
PORT_RING_CAP           = 32                // 128 + 32*64 = 2176 B <= 4 KiB single page!
PORT_RING_MASK          = 31
struct PortRingHeader, layout=c
    head:       u32                         // +0x00  producer monotonic index (release-stored)
    prod_flags: u32                         // +0x04
    ring_mask:  u32                         // +0x08  31 (never trusted by kernel post-attach)
    entry_size: u32                         // +0x0C  64
    magic:      u32                         // +0x10  PORT_RING_MAGIC
    version:    u32                         // +0x14  1
    _pad_prod:  u8[40]                      // +0x18
    tail:       u32                         // +0x40  consumer monotonic index (release-stored)
    cons_flags: u32                         // +0x44
    _pad_cons:  u8[56]                      // +0x48  entries[] begins at +0x80
end
assert PortRingHeader.SIZE == 128
assert PortRingHeader.tail == 0x40

// ---- Frozen 32-Byte ChanMsgDesc ----
struct ChanMsgDesc, layout=c
    bytes_ptr:   u64                        // +0x00  user VA of payload bytes
    handles_ptr: u64                        // +0x08  send: HandleGrant[], recv: Handle[]
    bytes_len:   u32                        // +0x10  <= 4096 (recv: byte capacity)
    handles_len: u32                        // +0x14  <= 8 (recv: handle capacity)
    flags:       u32                        // +0x18  must be 0
    pad:         u32                        // +0x1C  must be 0
end
assert ChanMsgDesc.SIZE == 32

// ---- Console Resize Control Frame (16 bytes, carried over ChannelEnd) ----
struct ConsoleResizeMsg, layout=c
    kind:   u32                             // +0x00  CON_RESIZE
    cols:   u16                             // +0x04
    rows:   u16                             // +0x06
    px_w:   u32                             // +0x08
    px_h:   u32                             // +0x0C
end
assert ConsoleResizeMsg.SIZE == 16

// ---- Kernel IPC Object Pool Capacities ----
MAX_PORTS               = 64
PORT_MAX_CQ             = 64                // max CQ events per Port (64 * 64B = 4 KiB = 1 PMM page!)
MAX_PORT_BINDS          = 256
MAX_PORT_TIMERS         = 256
MAX_CHAN_PAIRS          = 128               // 256 ChannelEnd indices (pair*2 + side)
MAX_STREAM_PAIRS        = 64                // 128 ByteStream endpoints (pair*2 + side; idx 0 reserved, idx 1 = early console)

// ---- Kernel Port Object (64 bytes; CQ events stored on PMM-allocated 4 KiB page) ----
struct PortObj, layout=c
    id:             u64                     // +0x00
    owner_job_idx:  u32                     // +0x08
    in_use:         u32                     // +0x0C
    cq_cap:         u32                     // +0x10  configured capacity (1..PORT_MAX_CQ)
    cq_head:        u32                     // +0x14  producer index (monotonic)
    cq_tail:        u32                     // +0x18  consumer index (monotonic)
    cq_reserved:    u32                     // +0x1C  credits reserved by in-flight timers/ops/binds
    cq_va:          u64                     // +0x20  HHDM VA of PortEvent[cq_cap] page
    next_req_id:    u64                     // +0x28  monotonic kernel req_id counter (>= 1)
    waiter_count:   u32                     // +0x30  threads blocked in port_wait
    ref_count:      u32                     // +0x34
    reserved:       u8[8]                   // +0x38
end
assert PortObj.SIZE == 64

// ---- Kernel Port Binding (48 bytes; coalescible readiness slot) ----
struct PortBindRec, layout=c
    port_idx:       u32                     // +0x00
    target_kind:    u16                     // +0x04  OBJ_PROC / OBJ_CHANNEL_END / OBJ_BYTE_STREAM
    target_idx:     u16                     // +0x06
    signals:        u32                     // +0x08  watched SIG_* mask
    pending_mask:   u32                     // +0x0C  coalesced pending SIG_* bits (nonzero = queued in CQ or ready)
    user_key:       u64                     // +0x10
    in_use:         u32                     // +0x18
    enqueued:       u32                     // +0x1C  1 if coalesced PORT_EV_READY already sitting in CQ
    cq_slot_idx:    u32                     // +0x20  index of queued coalesced event (for updating result0)
    pad:            u32                     // +0x24
    reserved:       u64                     // +0x28
end
assert PortBindRec.SIZE == 48

// ---- Kernel Port Timer (48 bytes; 1 pre-reserved CQ credit per active timer!) ----
struct PortTimerRec, layout=c
    port_idx:       u32                     // +0x00
    in_use:         u32                     // +0x04  0=free, 1=armed (exclusively consumed by expiry OR cancel!)
    req_id:         u64                     // +0x08
    user_key:       u64                     // +0x10
    deadline_ns:    u64                     // +0x18
    reserved:       u8[16]                  // +0x20
end
assert PortTimerRec.SIZE == 48

// ---- Kernel Channel Message Slot Header (96 bytes; payload stored in PMM page) ----
struct ChanMsgSlot, layout=c
    bytes_len:      u32                     // +0x00
    handles_len:    u32                     // +0x04
    data_pa:        u64                     // +0x08  4 KiB PMM page holding payload bytes (0 if bytes_len==0)
    // Moved capabilities (up to 8 x 8B: obj_kind:u16, obj_idx:u16, rights:u32)
    h_meta:         u64[8]                  // +0x10  packed (obj_kind | (obj_idx<<16) | (rights<<32))
    reserved:       u8[16]                  // +0x50
end
assert ChanMsgSlot.SIZE == 96

// ---- Kernel ChannelEnd State (48 bytes per endpoint; pair_idx = end_idx >> 1, peer = end_idx ^ 1) ----
struct ChanEndRec, layout=c
    owner_job_idx:  u32                     // +0x00
    in_use:         u32                     // +0x04
    ref_count:      u32                     // +0x08  open handle refs + in-flight moves to THIS end
    max_msgs:       u32                     // +0x0C  logical queue depth cap (1..1024)
    head:           u32                     // +0x10  producer write index into THIS end's incoming queue
    tail:           u32                     // +0x14  consumer read index from THIS end's incoming queue
    peer_closed:    u32                     // +0x18  1 once peer ref_count drops to 0
    slots_order:    u32                     // +0x1C  buddy order of slots_va PMM allocation
    slots_va:       u64                     // +0x20  HHDM VA of ChanMsgSlot[max_msgs]
    reserved:       u64                     // +0x28
end
assert ChanEndRec.SIZE == 48

// ---- Kernel ByteStream Endpoint State (48 bytes per endpoint; pair_idx = end_idx >> 1, peer = end_idx ^ 1) ----
struct StreamEndRec, layout=c
    owner_job_idx:  u32                     // +0x00
    in_use:         u32                     // +0x04
    ref_count:      u32                     // +0x08  open handle refs to THIS end
    cap_bytes:      u32                     // +0x0C  logical ring capacity (4 KiB..1 MiB)
    head:           u32                     // +0x10  bytes written to THIS end's incoming ring (by peer)
    tail:           u32                     // +0x14  bytes read from THIS end's incoming ring (by this end)
    shut_flags:     u32                     // +0x18  STREAM_SHUT_WR | STREAM_SHUT_RD | STREAM_ABORT on THIS end
    peer_closed:    u32                     // +0x1C  1 once peer ref_count drops to 0
    ring_va:        u64                     // +0x20  HHDM VA of incoming byte ring buffer (PMM-allocated!)
    ring_order:     u32                     // +0x28  buddy allocation order for ring_va
    ring_mask:      u32                     // +0x2C  physical ring size - 1 (power of 2)
end
assert StreamEndRec.SIZE == 48
