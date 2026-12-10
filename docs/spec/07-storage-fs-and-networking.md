# 07 — Storage, Transactional Filesystem & Userspace Networking

> **Core Contract:** Ruby mediates every shared hardware queue to enforce LBA/flow isolation while transferring payloads zero-copy through registered `DmaBuf`s, executes its single native CoW transactional filesystem (**GeodeFS (GFS v1)**) and all foreign filesystem shims in restartable userspace services (`storage.exe`) over **Storage Protocol v1 (OSP) (`"GSTOR001"`)**, and keeps the entire TCP/IP stack in one restartable userspace service (`netd`) per network namespace.

---

## 1. Direct-Data, Mediated-Command Block Layer (`BlockVolume`)

A `BlockVolume` is a scoped `Device` capability (`01-architecture-and-objects.md`) bound to a single disk namespace or contiguous LBA extent `[base_lba, base_lba + lba_count)` with explicit `RIGHT_READ`, `RIGHT_WRITE`, `RIGHT_FLUSH`, `RIGHT_DMA`, and `RIGHT_WAIT` attenuation.

> **Hard Safety Rule:** **NEVER `mmap` a shared NVMe controller's real hardware Submission Queue (SQ) or doorbells into multi-tenant userspace.** An IOMMU bounds DMA memory addresses, **not** LBA ranges, NVMe namespaces, or controller-wide admin commands. Direct raw hardware assignment is permitted **exclusively** for a dedicated, isolatable controller or SR-IOV Virtual Function (VF) with independent interrupt routing and FLR reset isolation (`01-architecture-and-objects.md`, `03-memory-and-vmm.md`).

### 1.1 Mediated Zero-Copy Submission Path

Instead of exposing controller registers, userspace registers `DmaBuf` regions with the `BlockVolume` session (`buf_id`) and submits descriptors through a `Port`-backed submission/completion path (`05-syscall-abi-ports-and-ipc.md`). `BlockReq` maps 1:1 into the unified `IoSubmitEntry` envelope (`IO_OP_READ`, `IO_OP_WRITE`, `IO_OP_FLUSH`, `IO_OP_DISCARD`), using `req_id` as a caller-chosen unique outstanding request ID so `M6` batched syscalls (`port_submit_batch`) and `M7` mapped `Port` SQ/CQ rings share the identical wire contract. For every submission:

1. **Snapshot (TOCTOU Defense):** The kernel copies `BlockReq` into kernel-private memory before inspection (`01-architecture-and-objects.md`).
2. **Per-Opcode Validation:** Unknown `op` values or unrecognized `flags` bits return `ERR_INVAL`; missing capability rights return `ERR_ACCESS`. Each opcode enforces exact, overflow-safe rules:
   - **`BLOCK_OP_READ` / `BLOCK_OP_WRITE`:** Requires `RIGHT_READ` (`READ`) or `RIGHT_WRITE` (`WRITE`); `block_count > 0` (`ERR_INVAL`); overflow-safe volume bounds `lba <= volume.lba_count && block_count <= volume.lba_count - lba` (`ERR_RANGE`); checked byte length `bytes = checked_mul_u64(block_count, sector_size)` with no `u64` overflow (`ERR_RANGE`); valid registered `buf_id != 0` (`ERR_INVAL`) with sector-aligned `buf_offset` (`buf_offset % sector_size == 0`, `ERR_INVAL`) and overflow-safe buffer bounds `buf_offset <= buf.len && bytes <= buf.len - buf_offset` (`ERR_RANGE`); and compatible `DmaBuf` direction (`DMA_FROM_DEVICE` or `DMA_BIDIR` for `READ`; `DMA_TO_DEVICE` or `DMA_BIDIR` for `WRITE`; `ERR_ACCESS` otherwise). `BLOCK_F_FUA` is permitted only on `BLOCK_OP_WRITE` (`ERR_INVAL` otherwise).
   - **`BLOCK_OP_FLUSH`:** Requires `RIGHT_FLUSH`; must set `lba == 0`, `block_count == 0`, `buf_id == 0`, `buf_offset == 0`, and `flags == 0` (`ERR_INVAL` otherwise).
   - **`BLOCK_OP_DISCARD`:** Requires `RIGHT_WRITE`; `block_count > 0` (`ERR_INVAL`), overflow-safe volume bounds `lba <= volume.lba_count && block_count <= volume.lba_count - lba` (`ERR_RANGE`), and `buf_id == 0`, `buf_offset == 0`, `flags == 0` (`ERR_INVAL` otherwise).
3. **Zero-Copy Translate:** Translates `lba + volume.base_lba` and registered `DmaBuf` IOVAs directly into NVMe PRP/SGL entries or VirtIO-Blk descriptors—aligned payload bytes move directly between media and `DmaBuf` frames with zero kernel copy.
4. **Complete:** On IRQ/poll completion, the kernel posts `BlockCq` (mapped into `PortEvent`) to the bound `Port`. Unquiesceable hardware failures quarantine pinned frames and return `ERR_DEVICE_LOST` (`03-memory-and-vmm.md`).

```kyogre
// BlockReq.op values (map 1:1 to IoSubmitEntry IO_OP_READ/WRITE/FLUSH/DISCARD)
const BLOCK_OP_READ:    u16 = 1 // requires RIGHT_READ
const BLOCK_OP_WRITE:   u16 = 2 // requires RIGHT_WRITE
const BLOCK_OP_FLUSH:   u16 = 3 // requires RIGHT_FLUSH (drains prior writes to media)
const BLOCK_OP_DISCARD: u16 = 4 // requires RIGHT_WRITE (best-effort TRIM/Deallocate)

// BlockReq.flags bits
const BLOCK_F_FUA:      u16 = 1 << 0 // Force Unit Access: bypass volatile drive write cache

// BlockCq.flags bits
const BLOCK_CQ_MEDIA:   u32 = 1 << 0 // durable on non-volatile media (FLUSH or FUA write)

struct BlockReq align 8 {
    req_id:      u64, // +0x00  caller-chosen unique outstanding request ID echoed in BlockCq
    lba:         u64, // +0x08  volume-relative starting logical block address (0 for FLUSH)
    buf_id:      u64, // +0x10  registered DmaBuf ID (0 for BLOCK_OP_FLUSH / DISCARD)
    buf_offset:  u64, // +0x18  byte offset into registered DmaBuf (sector-aligned; 0 for FLUSH / DISCARD)
    block_count: u32, // +0x20  number of logical blocks (0 for BLOCK_OP_FLUSH)
    op:          u16, // +0x24  BLOCK_OP_* (1=READ, 2=WRITE, 3=FLUSH, 4=DISCARD)
    flags:       u16, // +0x26  BLOCK_F_* (b0=FUA on WRITE only; unknown bits -> ERR_INVAL)
    user_data:   u64, // +0x28  opaque caller cookie echoed unchanged in BlockCq
}
assert BlockReq.SIZE == 48

struct BlockCq align 8 {
    req_id:      u64, // +0x00  matching BlockReq.req_id
    user_data:   u64, // +0x08  matching BlockReq.user_data
    blocks_done: u32, // +0x10  logical blocks actually transferred
    status:      i32, // +0x14  OK (0) or canonical negative error (ERR_IO, ERR_RANGE, ...)
    flags:       u32, // +0x18  BLOCK_CQ_* completion attributes
    _pad:        u32, // +0x1C  reserved, must be 0
}
assert BlockCq.SIZE == 32
```

### 1.2 Backend Matrix & Ordering / Durability Contracts

| Mode / Backend | Hardware Exposure | Isolation & Recovery Mechanism |
| :--- | :--- | :--- |
| **VirtIO-Blk (Mediated)** | Kernel owns virtqueues; userspace sees `BlockVolume` (`Device`) | Kernel validates LBA/rights on snapshot `BlockReq`; zero-copy `DmaBuf` scatter-gather; VirtIO device reset on hang (`09-bringup-milestones-and-verification.md`). |
| **NVMe (Mediated, Default)** | Kernel owns Admin + I/O SQ/CQ & doorbells; userspace sees `BlockVolume` | Kernel validates namespace + LBA extent, builds PRP/SGL from registered `DmaBuf` IOVAs; shared controller safe across untrusted `Job`s. |
| **Dedicated NVMe / SR-IOV VF** | Exclusive raw controller or SR-IOV VF lease (`RIGHT_CONTROL \| RIGHT_DMA`) | Hardware IOMMU domain + independent MSI-X + PCIe FLR isolation; unquiesceable reset failure quarantines pinned frames (`03-memory-and-vmm.md`). |

| Rule | Contract & Error Behavior |
| :--- | :--- |
| **Ordinary `WRITE`** | Completion (`OK`) guarantees DMA read from `DmaBuf` finished, **not** non-volatile persistence (data may reside in volatile controller cache). |
| **`BLOCK_F_FUA`** | Forces media persistence for that single write before completing; sets `BLOCK_CQ_MEDIA`. |
| **`BLOCK_OP_FLUSH`** | Drains all previously **completed** writes on the same `BlockVolume` to non-volatile media before completing with `BLOCK_CQ_MEDIA`. |
| **Cross-Queue Ordering** | **Never implicit.** Independent queues or concurrent in-flight requests may reorder freely; callers must wait for completion before issuing dependent writes or `FLUSH`. |
| **Partition LBA Scoping** | `DEV_OP_BLK_SCOPE` (`0x14`) monotonically narrows a `BlockVolume` session to a 512-byte-aligned `[base_bytes, base_bytes + len_bytes)` extent; any attempt to widen returns `ERR_ACCESS`, allowing `overseer` / `storage.exe` to hand isolated sub-volumes to untrusted shims with zero kernel partition-table parser. |

---

## 2. Userspace Storage Service (`storage.exe`), GFS v1 & Storage Protocol v1

> **Decisive Architecture Call:** Mirroring `netd` (§3), **all** filesystem parsing, B+Tree indexing, CoW allocation, caching, encryption/checksum verification, and foreign filesystem shims execute in **isolated, restartable userspace services** (`storage.exe` from `sharkkhq/gfs`). Ruby maintains **zero in-kernel VFS and zero in-kernel filesystem drivers** beyond boot-time read-only `initrd.lz4` extraction (`VMO_KIND_FILE_RO`, `02-boot-and-platform.md`). Legacy syscall slots `0x50..0x58` and `DEV_OP_GFS_*` (`0x10..0x13`) are permanently retired and return `ERR_UNSUPPORTED`.

Authoritative standalone specifications live in the `sharkkhq/gfs` component repository:
- **On-Disk Format & CoW Engine:** `user/gfs/docs/gfs-v1-format.md` (**GeodeFS (GFS v1)**, `"GEODEFS1"`)
- **Wire Protocol & Shim Contract:** `user/gfs/docs/storage-protocol-v1.md` (**Storage Protocol v1 (OSP)**, `"GSTOR001"`)

### 2.1 Kernel vs `storage.exe` Responsibility Split

| Layer | Owner | Exact Scope & Primitives |
| :--- | :--- | :--- |
| **Block Hardware & LBA Scoping** | **Kernel** | Mediated VirtIO-Blk / NVMe drivers, zero-copy `DmaBuf` scatter-gather, `IO_OP_READ` / `IO_OP_WRITE` / `IO_OP_FLUSH` / `IO_OP_DISCARD`, `BLOCK_F_FUA` / `BLOCK_F_ATOMIC`, and monotonic `DEV_OP_BLK_SCOPE` partition confinement (§1). |
| **Boot Assets (`initrd.lz4`)** | **Kernel (boot-only)** | Read-only boot archive mapped into PID 1 (`overseer`) as an immutable `VMO_KIND_FILE_RO` (`Slot 5`, `H_INITRD`) so `overseer` can launch `storage.exe` and `network.exe` before any disk is mounted. |
| **Native Filesystem (`GFS v1`)** | **`storage.exe` (Userspace)** | Standalone `sharkkhq/gfs` service launched by `overseer` in its own bounded `Job` with an exclusive `BlockVolume` handle: 4-slot primary superblock ring + end-of-volume backup superblock, CoW B+Trees (`TreePageHeader` + `TreeKey`), end-to-end Merkle BLAKE3-256 / XXH3-128 integrity, dual-flush atomic commits, Sync Intent Log replay, full 64-bit sizes/IDs, arbitrary-length UTF-8 filenames/attributes, and iterative arbitrary-depth directories. |
| **Foreign / Virtual Shims** | **Sandboxed Userspace Shims** | Optional per-volume shims (FAT32, exFAT, ext4, `.tar`, `.zip`, `virtio-fs`, SFTP, etc.) granted only a `DEV_OP_BLK_SCOPE`-confined `BlockVolume` (or `netd` stream) and speaking the identical `"GSTOR001"` protocol with `0 LOC` of kernel VFS code. |
| **Application Storage API** | **Apps via `ChannelEnd` + `VmObj`** | Applications hold capability-rooted `ChannelEnd` handles speaking **Storage Protocol v1 (OSP) (`"GSTOR001"`)** via `user/lib/storage.asm` (native) or Milotic/Kahlua (`fs.*`), with zero raw block privilege. |

### 2.2 Capability-Rooted Confinement & Four-Tier Zero-Copy Transport (`"GSTOR001"`)

Every client `ChannelEnd` served by `storage.exe` (or any filesystem shim) is permanently anchored to `(root_object_id, rights_ceiling)` — there is no ambient `/` namespace:
- **Subtree Confinement (`OPERATION_DERIVE_ROOT`):** `overseer`, `emerald`, or any holder can derive a fresh attenuated `ChannelEnd` anchored to `(object_id, rights_ceiling & rights_mask)`. Path traversal rejects leading `/`, `..` escape above the anchor, and missing rights with `ERR_ACCESS`.
- **Four-Tier Zero-Copy Transport (`user/gfs/docs/storage-protocol-v1.md` §2):**
  1. **Inline Frame Payload (`<= 3840` B):** Fast zero-mapping path for metadata, directory entries, attributes, and small files.
  2. **Registered `VmObj` Transfer Slabs (`OPERATION_REGISTER_SLAB` / `UNREGISTER_SLAB`):** Bulk reads, writes, directory listings, and arbitrarily long names transfer directly through reusable `VmObj` slabs with zero per-op handle churn.
  3. **Immutable Read-Only `VmObj` View (`OPERATION_MAP_AS_MEMORY`):** Returns a `VMO_F_SEALED_RO` `VmObj` (`RIGHT_READ | RIGHT_MAP`, or `SYS_VMOBJ_SEAL_EXEC` for disk-hosted `.exe` binaries) backed by `storage.exe`'s `Job`-budgeted cache, enabling shared zero-copy mappings across processes (`milotic.exe`, `fonts.glyf`, `icons.vpk`, `/Applications/*.app`).
  4. **Optional SPSC Shared Rings (`OPERATION_ATTACH_RINGS`) & Extent Leases (`OPERATION_ACQUIRE_EXTENT_LEASE`):** High-IOPS rings and revocable LBA-confined sub-`BlockVolume` delegation.
- **Profile Tiers (0–3):** Tier 0 (Read-Only Tree), Tier 1 (Mutable Tree), Tier 2 (Atomic Transactions & Extended Attributes), and Tier 3 (CoW Clones, Snapshots & Integrity Verification — native **GeodeFS (GFS v1)**). Unsupported verbs deterministically return `ERR_UNSUPPORTED`.

### 2.3 Atomic Multi-File Transactions & Crash-Consistency Guarantees

GFS v1 natively eliminates fragile `fsync` + `renameat2` + `flock` persistence dances:
1. **First-Class `transaction_id`:** `OPERATION_TRANSACTION_BEGIN` opens a channel-scoped transaction token (`tx_id > 0`). Every mutating operation (`CREATE_OBJECT`, `WRITE_BYTES`, `SET_FILE_SIZE`, `DELETE_CHILD`, `RENAME_CHILD`, `ATTRIBUTE_SET`, `ATTRIBUTE_DELETE`, `SET_OBJECT_INFO`, `CLONE_RANGE`) carries `transaction_id` directly (`0` = immediate standalone atomic commit; `> 0` = staged into that transaction).
2. **4-Step Dual-Flush CoW Checkpoint (`OPERATION_TRANSACTION_COMMIT`):**
   1. Write all new data extents and CoW B+Tree pages to unallocated blocks and **await completion of every write**.
   2. Issue `IO_OP_FLUSH` (`BLOCK_CQ_MEDIA`) on the `BlockVolume` and **await media barrier completion** before touching any superblock.
   3. Write the next alternating `Superblock` (`"GEODEFS1"`, `generation + 1`, BLAKE3-256 digest) to primary ring slot `(generation + 1) & 3` (four dedicated `>= 4 KiB` failure units, Blocks `0..3`, plus backup at Block `N-1`) and **await write completion**.
   4. Issue a second `IO_OP_FLUSH` (`BLOCK_CQ_MEDIA`), **await completion**, and only then advance the live generation and reply `OK`.
3. **Crash & Client-Death Safety:** Blocks reachable from the prior committed generation are never overwritten before step 4 completes; torn or corrupt superblock slots are rejected by BLAKE3-256 verification and mount deterministically recovers the highest valid `generation`. Closing a client `ChannelEnd` or crashing a client process automatically aborts all of its uncommitted transactions with zero media mutation. If `storage.exe` itself crashes or restarts, clients observe `ERR_PEER_CLOSED` / `ERR_DEVICE_LOST` honestly and reopen against clean on-disk committed state.

---

## 3. Userspace Networking — `NetQueue` Rings + Restartable `netd`

> **Decisive Architecture Call:** Ethernet, ARP/ND, IPv4/IPv6, ICMP, routing, UDP, TCP, firewall, and NAT execute in **one trusted, restartable userspace network service (`netd`) per network namespace**. Ruby maintains **zero duplicate in-kernel TCP/IP stack** (`10-simplicity-and-complexity-budget.md`).

### 3.1 Kernel vs `netd` Responsibility Split

| Layer | Owner | Exact Scope & Primitives |
| :--- | :--- | :--- |
| **NIC Hardware & `NetQueue`** | **Kernel** | PCIe/MMIO NIC init (**VirtIO-Net** first, then **Intel I210 / e1000e / ixgbe**), HW RX/TX descriptor rings, registered `DmaBuf` packet pools, IRQ moderation, per-queue work budgets (RX floods cannot starve kernel execution or `Job`-fair scheduling per `04-arch-hal-traps-and-scheduling.md`), exposing `NetQueue` `Device` capabilities (`RIGHT_READ`, `RIGHT_WRITE`, `RIGHT_DMA`, `RIGHT_WAIT`). |
| **L2–L4 Protocol Service** | **`netd` (Userspace)** | Ethernet/VLAN, ARP/ND, IPv4/IPv6, ICMP, routing, NAT, firewall, UDP, TCP state machine, port ownership table, RSS worker sharding. Launched from `initrd.lz4` into an isolated `Job`. |
| **Application Transport API** | **Apps via `ChannelEnd` + `ByteStream`** | `netd` serves `listen`, `accept`, `connect`, and datagram endpoints over `ChannelEnd` (`05-syscall-abi-ports-and-ipc.md`), returning waitable `ByteStream` handles for TCP streams. **Regigigas** runs Kyogre `std/net/{http,ws,tls13}` in-process over `netd`'s `ByteStream` with **zero NIC privilege**. |

```kyogre
// NetPktDesc.flags bits
const NET_PKT_CSUM_VALID: u32 = 1 << 0 // RX: HW verified L3/L4 checksum; TX: offload csum
const NET_PKT_RX_OK:      u32 = 1 << 1 // RX: frame passed MAC/CRC checks (no HW error)
const NET_PKT_GSO_TCPV4:  u32 = 1 << 2 // TX: TCPv4 segmentation offload requested
const NET_PKT_GSO_TCPV6:  u32 = 1 << 3 // TX: TCPv6 segmentation offload requested
const NET_PKT_VLAN_VALID: u32 = 1 << 4 // vlan_tci carries valid 802.1Q tag

struct NetPktDesc align 8 {
    buf_id:    u64, // +0x00  registered DmaBuf packet-pool ID
    offset:    u32, // +0x08  byte offset of L2 frame start within pool DmaBuf
    len:       u32, // +0x0C  frame payload length in bytes
    flags:     u32, // +0x10  NET_PKT_* checksum / GSO / RX-status / VLAN flags
    queue_id:  u16, // +0x14  hardware RX/TX queue index (RSS flow queue)
    vlan_tci:  u16, // +0x16  802.1Q VLAN TCI when NET_PKT_VLAN_VALID is set
    user_data: u64, // +0x18  opaque netd slot/mbuf cookie echoed on completion
}
assert NetPktDesc.SIZE == 32
```

### 3.2 App-Facing `netd` Contract & Operational Rules

Applications never touch `NetQueue` handles; they speak framed RPC requests over a `ChannelEnd` granted to `netd` (`05-syscall-abi-ports-and-ipc.md`):

| `netd` Control Verb | Transferred Handle(s) | Contract & Failure Behavior |
| :--- | :--- | :--- |
| `listen(proto, addr, port, flags)` | Returns listener `ChannelEnd` | Claims port ownership (or opt-in reuse group) centrally in `netd`; returns `ERR_BUSY` / `ERR_ACCESS` on conflict. |
| `accept(listener)` | Delivers TCP `ByteStream` + peer meta | Waitable via `Port`; zero NIC privilege in caller; `ERR_PEER_CLOSED` on listener teardown or `netd` restart. |
| `connect(addr, port)` | Returns connected TCP `ByteStream` | Non-blocking or deadline-bounded (`ERR_TIMED_OUT`, `ERR_PEER_CLOSED`, `ERR_DEVICE_LOST`). |
| `dgram_bind(addr, port)` | Returns framed `ChannelEnd` | Bounded per-datagram messages with explicit source/destination tuple; drops or returns `ERR_AGAIN` under backpressure. |

1. **Centralized Port Ownership:** `netd` is the sole authority over TCP/UDP port bindings within its network namespace, enforcing explicit capability delegation or opt-in reuse groups (`ERR_BUSY` / `ERR_ACCESS` on conflict)—eliminating per-process private TCP stack wars.
2. **Strict Zero-Copy Isolation Boundary:**
   - **NIC ↔ `netd`:** Zero-copy via registered `DmaBuf` packet pools (`NetPktDesc` rings + `Port` notifications).
   - **`netd` ↔ Applications:** `netd` ↔ app transfers over `stream_write` + `stream_read` use **kernel-buffered `ByteStream` rings** (copy into the `ByteStream` ring on write + copy out on read)—ensuring zero shared DMA pages between flows to protect tenant isolation and because **TX DMA completion != TCP retransmission retirement** (`netd` must retain segments until peer ACK). Single-copy mapped stream rings remain a measured post-v1 optimization.
3. **Raw L2 / Bypass Fast Path:** Direct userspace L2 ring access requires either a dedicated NIC / SR-IOV VF assignment (with IOMMU + FLR isolation) or a `netd`-enforced hardware steering and MAC/IP anti-spoofing filter.
4. **Honest Restart & Many-Core Scaling:** `netd` boots directly from `initrd.lz4`. If `netd` crashes or restarts, `netd` teardown invokes `STREAM_ABORT` (`05-syscall-abi-ports-and-ipc.md`) on all app `ByteStream` endpoints (and closes all `ChannelEnd` peers) so applications deterministically observe `ERR_PEER_CLOSED` / `ERR_DEVICE_LOST`—explicitly distinct from a clean TCP `FIN` (`STREAM_SHUT_WR`) EOF—and Ruby never fakes seamless TCP survival across service death. On many-core hosts, `netd` scales horizontally by sharding worker threads across per-queue `NetQueue` handles by RSS flow hash before ever considering moving TCP into the kernel.

### 3.3 Staged Transport Bring-Up Roadmap (`09-bringup-milestones-and-verification.md`)

| Stage | Target Hardware / Env | Locked Deliverable & Verification Gate |
| :--- | :--- | :--- |
| **Stage 1 (`M6` Bring-Up)** | QEMU VirtIO-Net + 2-guest TAP | Static IPv4, ARP, ICMP, UDP, and TCP `listen`/`accept`/`connect` over `ByteStream`; 2-guest QEMU TAP throughput & `netd` crash-restart recovery test. |
| **Stage 2 (`M7`–`M8` Hardening)** | VirtIO-Net + Intel I210 / e1000e / ixgbe | DHCPv4, IPv6/ND, congestion control, PMTU discovery, RSS worker sharding, and adversarial malformed-packet fuzzing against `netd` with bounded memory (`Job` quota). |
