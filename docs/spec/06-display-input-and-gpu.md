# 06 — Display Scanout, Input Events & Zero-Libc GPU

> **Core Contract:** One 32-byte `Surface` and 48-byte `InputEvent` ABI serves bare-metal direct scanout and composited desktops identically with honest presentation telemetry, deterministic buffer release, and a security-gated zero-libc GPU submission boundary.

---

## 1. Display Architecture — One Producer ABI, Two Destinations

Ruby splits display ownership into two orthogonal capabilities built strictly on the 12 public object types (`01-architecture-and-objects.md`):

- **`DisplayLease`** (scoped display `Device` handle requiring `RIGHT_MODESET`): grants revocable ownership of physical connectors, CRTCs, planes, and scanout modes. Mode changes use an explicit two-phase atomic contract via `dev_control` (`05-syscall-abi-ports-and-ipc.md`): `dev_control(dev, DEV_OP_MODESET_TEST, ...)` validates timings, formats, and plane constraints without touching hardware, and `dev_control(dev, DEV_OP_MODESET_COMMIT, ...)` applies atomically or leaves active scanout untouched on error (`ERR_INVAL` / `ERR_UNSUPPORTED` / `ERR_BUSY`). A privileged recovery supervisor holding `RIGHT_CONTROL` on the display `Device` can revoke a wedged `DisplayLease` at any time via `dev_lease_revoke` — advancing the lease epoch (failing stale operations with `ERR_DEVICE_LOST`), quiescing scanout DMA (`03-memory-and-vmm.md`), and blanking or restoring a known-good fallback console mode.
- **`PresentEndpoint`** (producer ABI): either a direct-scanout `Device` endpoint or a userspace-compositor `ChannelEnd` + `Port` endpoint speaking the **exact same** `Surface`, `PresentReq`, `PresentationFeedback`, `BufferRelease`, and `InputEvent` wire structs. Fullscreen bare-metal apps (Rotom, Regigigas) may hold both a `DisplayLease` and direct `PresentEndpoint`; on a desktop, the compositor holds the `DisplayLease` and issues `PresentEndpoint`s to clients with zero Wayland/X11 pixel protocol tax (any window control channel handles only placement, focus, and resize).

### 1.1 Wire Structures & Backing Import Contract

`Surface.backing_id` is an endpoint-scoped numeric ID installed via `dev_control(endpoint, DEV_OP_PRESENT_IMPORT_BACKING, ...)` on direct-scanout `Device` endpoints (`05-syscall-abi-ports-and-ipc.md`) — or the matching backing-import control frame transferring the handle over `ChannelEnd` for a userspace compositor `PresentEndpoint` — accepting a `VmObj` (`RIGHT_READ`) or `DmaBuf` (`RIGHT_READ | RIGHT_DMA`). Non-linear/tiled format modifiers (e.g., linear, DCC, AFBC) are negotiated strictly on backing import and **never** encoded inside `stride_bytes`.

```kyogre
// Display PortEvent.kind extensions (05-syscall-abi-ports-and-ipc.md)
const PORT_EV_PRESENT_FB:     u16 = 6      // non-terminal PresentationFeedback (credit 1 of 2)
const PORT_EV_BUF_RELEASE:    u16 = 7      // terminal BufferRelease (credit 2 of 2)

// Surface.format values
const FMT_ARGB8888_PREMUL: u16 = 1 // sRGB, 0xAARRGGBB word (B,G,R,A LE), R,G,B <= A
const FMT_XRGB8888:        u16 = 2 // sRGB, opaque (alpha byte ignored)
const FMT_RGBA16F:         u16 = 3 // linear IEEE-754 half-float (HDR / GPU compute)

// PresentReq.flags bits
const PRESENT_FIFO:           u32 = 0      // ordered queue (default max 3 outstanding)
const PRESENT_MAILBOX:        u32 = 1 << 0 // replace pending unlatched frame immediately
const PRESENT_REQUIRE_DIRECT: u32 = 1 << 1 // reject copy/composite fallback (ERR_UNSUPPORTED)

// PresentationFeedback.status & flags
const PF_STATUS_LATCHED:      u32 = 1
const PF_STATUS_DROPPED:      u32 = 2
const PF_STATUS_FAILED:       u32 = 3
const PF_TIME_VALID:          u32 = 1 << 0 // latch_time_ns is genuine hardware timestamp
const PF_SEQ_VALID:           u32 = 1 << 1 // refresh_seq is genuine hardware vblank count
const PF_DIRECT_SCANOUT:      u32 = 1 << 2 // scanned out directly without copy/composite

struct Surface {
    backing_id:   u64, // +0x00 endpoint-scoped ID for imported VmObj/DmaBuf
    byte_offset:  u64, // +0x08 byte offset inside backing
    width:        u32, // +0x10 width in pixels
    height:       u32, // +0x14 height in pixels
    stride_bytes: u32, // +0x18 row stride in bytes
    format:       u16, // +0x1C 1=ARGB8888_PREMUL (0xAARRGGBB / B G R A LE), 2=XRGB8888, 3=RGBA16F
    flags:        u16, // +0x1E layout/alpha flags
}
assert Surface.SIZE == 32

struct PresentReq {
    surface:        Surface, // +0x00 32-byte Surface descriptor
    present_id:     u64,     // +0x20 monotonic present ID (== IoSubmitEntry.req_id for IO_OP_PRESENT)
    damage_ptr:     u64,     // +0x28 direct: VA of RectU32[damage_count] (0=full); ChannelEnd: 0 (inline)
    damage_count:   u32,     // +0x30 count of damage hint rects (max 16)
    flags:          u32,     // +0x34 PRESENT_* flags
    target_time_ns: u64,     // +0x38 earliest desired latch time in monotonic ns (0 = ASAP)
}
assert PresentReq.SIZE == 64

struct PresentationFeedback {
    present_id:    u64, // +0x00 matches PresentReq.present_id
    latch_time_ns: u64, // +0x08 monotonic latch timestamp (0 unless PF_TIME_VALID)
    refresh_seq:   u64, // +0x10 hardware vblank sequence (0 unless PF_SEQ_VALID)
    status:        u32, // +0x18 PF_STATUS_*
    flags:         u32, // +0x1C PF_* validity & scanout flags
}
assert PresentationFeedback.SIZE == 32

struct BufferRelease {
    present_id:    u64, // +0x00 present_id whose backing is now safe to overwrite
    backing_id:    u64, // +0x08 released endpoint-scoped backing_id
    release_flags: u32, // +0x10 bit 0 = cache sync required, bit 1 = endpoint lost
    _pad:          u32, // +0x14 reserved, must be 0
}
assert BufferRelease.SIZE == 24
```

- **Pixel & Plane Invariants:** `FMT_ARGB8888_PREMUL` is sRGB-encoded with premultiplied alpha (`R, G, B <= A`). On an opaque primary scanout plane, `FMT_XRGB8888` ignores the top byte and `FMT_ARGB8888_PREMUL` displays as composited over opaque black (`0xFF000000`) when hardware supports alpha-ignore, else returns `ERR_UNSUPPORTED`.
- **Queueing, Mailbox Release & Cross-Process Damage Marshaling:** Default FIFO mode bounds outstanding presents per endpoint (default `3` for double/triple buffering, returning `ERR_AGAIN` when full). `PRESENT_MAILBOX` replaces the latest unlatched queued frame and immediately emits `PF_STATUS_DROPPED` for the superseded frame, **and emits `BufferRelease` only after the last downstream reader finishes** — never prematurely if a copy, sample, or scanout read has already started, including during mailbox replacement or `DisplayLease` revocation. Damage rects (`RectU32 { x, y, w, h }`, count `0..16`) are **optimization hints only**, never synchronization barriers: the backing must always contain a complete valid frame. On direct-scanout `Device` endpoints, the kernel snapshots `RectU32[damage_count]` from `damage_ptr` at admission. For a userspace compositor `PresentEndpoint` over `ChannelEnd`, damage rects (`RectU32[0..16]`) are marshaled **inline inside the `ChannelEnd` message immediately following the 64-byte `PresentReq`** (with **`damage_ptr = 0` on the wire** so the compositor never dereferences a client VA), and the compositor replies with `PresentationFeedback` / `BufferRelease` frames over that `ChannelEnd` (signaling the client's bound `Port` via `PORT_EV_READY`).
- **Two-Credit `Port` Contract & Buffer-Release Invariant:** Every direct-scanout `IO_OP_PRESENT` submission (`05-syscall-abi-ports-and-ipc.md`) binds `PresentReq.present_id == IoSubmitEntry.req_id` and **reserves two `Port` notification credits at admission** (returning `ERR_AGAIN` if fewer than 2 unreserved CQ slots remain):
  1. **Non-terminal `PORT_EV_PRESENT_FB` (`kind = 6`)** carrying `PresentationFeedback`, reporting whether the frame was `LATCHED`, `DROPPED`, or `FAILED`. Backends populate `latch_time_ns` and `refresh_seq` **only when genuinely known** — fabricating vblank timestamps on GOP or VirtIO is strictly forbidden.
  2. **Terminal `PORT_EV_BUF_RELEASE` (`kind = 7`)** carrying `BufferRelease`, signaling that the last downstream reader has finished accessing the backing. **Critical invariant:** if scanout is displaying buffer `A`, latching **`B`** releases **`A`** — never `B`. A compositor sampling `A` releases `A` only when sampling finishes; promoting `A` to direct scanout retains `A` until scanout retires it upon latching a subsequent buffer. During mailbox drop or `DisplayLease` revocation, `BufferRelease` is likewise withheld until every in-flight copy, sample, or scanout DMA reader has completed and quiesced.

### 1.2 Honest Backend Contract Matrix

| Backend | Scanout / Transfer Path | `PresentationFeedback` Honesty | `BufferRelease` Timing | `PRESENT_REQUIRE_DIRECT` |
| :--- | :--- | :--- | :--- | :--- |
| **UEFI GOP** (`02-boot-and-platform.md`) | CPU copy of damage rects into linear WC framebuffer | Copy completion only (`PF_TIME_VALID=0`, `PF_SEQ_VALID=0`; zero fake vblank) | Immediately after FB copy finishes | `ERR_UNSUPPORTED` |
| **VirtIO-GPU 2D** | `TRANSFER_TO_HOST_2D` + `RESOURCE_FLUSH` over virtqueue | Device command completion (`!=` monitor latch; `PF_SEQ_VALID=0`) | Upon virtqueue completion IRQ | `ERR_UNSUPPORTED` |
| **Native Display Engine** | Direct `DmaBuf` import, modifier/stride validation, hardware vblank flip | Genuine hardware vblank IRQ timestamp & counter (`PF_TIME_VALID \| PF_SEQ_VALID \| PF_DIRECT_SCANOUT`) | Latching `B` releases prior scanout buffer `A` | Allowed; incompatible stride/modifier -> `ERR_UNSUPPORTED` |
| **Userspace Compositor** | Samples client `Surface` into leased output, or promotes fullscreen client to direct scanout | Mirrors compositor commit or promoted hardware vblank (`PF_DIRECT_SCANOUT` iff promoted) | Sampling done -> release `A`; promoted -> release `A` when scanout retires `A` | Forwarded to direct-scanout check or `ERR_UNSUPPORTED` |

---

## 2. Canonical Input Events & Immutable System Assets

The kernel normalizes USB HID (xHCI), VirtIO-Input, and optional legacy PS/2 into one 48-byte `InputEvent` stream delivered over a bound input `ChannelEnd` or shared input ring whose readiness signals `Port` (direct seat), or forwarded verbatim by a desktop compositor.

```kyogre
// InputEvent.kind values
const IN_KEY:            u16 = 1 // physical HID key + optional UTF-32 translation
const IN_TEXT:           u16 = 2 // committed IME/compose UTF-32 (mutually distinct from IN_KEY)
const IN_POINTER_MOVE:   u16 = 3 // pointer motion (coalesceable)
const IN_POINTER_BTN:    u16 = 4 // pointer button press/release
const IN_WHEEL:          u16 = 5 // scroll wheel (1/120 detent precision)
const IN_RESIZE:         u16 = 6 // endpoint surface geometry / scale change
const IN_FOCUS:          u16 = 7 // keyboard/pointer focus gained or lost
const IN_OVERFLOW_RESET: u16 = 8 // queue overflow notice + state resync snapshot

// InputEvent.mods bitmask (post-transition modifier state)
const MOD_SHIFT: u32 = 1 << 0
const MOD_CAPS:  u32 = 1 << 1
const MOD_CTRL:  u32 = 1 << 2
const MOD_ALT:   u32 = 1 << 3
const MOD_SUPER: u32 = 1 << 4

// InputEvent.flags for IN_KEY
const KEY_DOWN:   u16 = 1 << 0
const KEY_UP:     u16 = 1 << 1
const KEY_REPEAT: u16 = 1 << 2

struct InputEvent {
    timestamp_ns: u64, // +0x00 monotonic kernel capture timestamp
    seq:          u64, // +0x08 strictly monotonic per-route sequence number
    kind:         u16, // +0x10 IN_* event kind
    flags:        u16, // +0x12 kind-specific flags (KEY_*, BTN_*, ABS/REL, FOCUS_*)
    mods:         u32, // +0x14 post-transition MOD_* bitmask
    device_id:    u32, // +0x18 stable logical input device ID (0 = synthetic/seat, 1 = virtio-kbd, 2 = ps2)
    code:         u32, // +0x1C KEY: (hid_page << 16) | hid_usage / BTN: id / TEXT: count / OVERFLOW: btn_mask
    a:            i32, // +0x20 KEY: UTF-32 or 0 / TEXT: scalar0 / MOVE: dx / WHEEL: dx_120 / RESIZE: w / OVERFLOW: epoch_lo
    b:            i32, // +0x24 TEXT: scalar1 / MOVE: dy / WHEEL: dy_120 / RESIZE: h / OVERFLOW: epoch_hi
    c:            i32, // +0x28 TEXT: scalar2 / MOVE: abs_x / RESIZE: scale_milli
    d:            i32, // +0x2C TEXT: scalar3 / MOVE: abs_y / OVERFLOW: dropped_count
}
assert InputEvent.SIZE == 48

struct InputOverflowSnapshot {
    epoch:            u64,    // +0x00 monotonically incremented overflow epoch
    dropped_count:    u32,    // +0x08 exact count of dropped non-coalesceable events
    btn_mask:         u32,    // +0x0C currently depressed pointer button bitmask
    mods:             u32,    // +0x10 current MOD_* modifier bitmask
    key_bitmap_words: u32[7], // +0x14 224-bit depressed key bitmap (HID Keyboard usages 0..223)
}
assert InputOverflowSnapshot.SIZE == 48
```

| `kind` | Payload Semantics & Invariants |
| :--- | :--- |
| `IN_KEY` | `code` carries canonical USB HID `(page << 16) \| usage` so physical shortcuts (`Ctrl+C`) stay invariant across QWERTY/AZERTY/Dvorak. `a` holds translated UTF-32 scalar (or `0` for non-printing/IME-consumed keys). `mods` reflects post-transition state; `flags` marks `KEY_DOWN \| KEY_UP \| KEY_REPEAT`. |
| `IN_TEXT` | Committed IME or dead-key compose output (`code` = scalar count `1..4` packed in `a..d`). **Mutually distinct from `IN_KEY`:** whenever text commits via `IN_TEXT`, the originating `IN_KEY` sets `a = 0` so apps never double-insert text. |
| `IN_POINTER_MOVE` / `BTN` / `WHEEL` | `MOVE` provides relative `(a=dx, b=dy)` and optional absolute `(c=abs_x, d=abs_y)`. `BTN` reports `code` + `DOWN/UP` + `(a=x, b=y)`. `WHEEL` uses 1/120th detent ticks `(a=dx_120, b=dy_120)` for smooth scrolling. |
| `IN_RESIZE` / `IN_FOCUS` | `RESIZE` delivers `(a=width_px, b=height_px, c=scale_milli)`. `FOCUS` notifies gain/loss so clients clear local transient chords cleanly. |
| `IN_OVERFLOW_RESET` | Posted into the input ring's **reserved overflow-reset slot** on non-coalesceable overflow: carries exact `seq`, incremented 64-bit `epoch` (`(b << 32) \| (a as u32)`), `mods`, `code = btn_mask`, and `d = dropped_count`, pausing normal queueing until the client drains the ring and retrieves the 48-byte `InputOverflowSnapshot` via `dev_control(dev, DEV_OP_INPUT_SNAPSHOT, ...)` (acknowledging `epoch`; compositors deliver the same 48-byte `InputOverflowSnapshot` over `ChannelEnd`). |

- **Single Repeat Owner:** Exactly **one** repeat owner exists per input route. For direct-scanout seats (bare-metal Rotom), the kernel boot console owns keymap translation and key repeat. On a desktop, the authorized seat owner (compositor/input daemon) takes exclusive layout, compose/IME, and repeat ownership while suppressing kernel repeat.
- **Zero Lost Key-Ups, Reserved Overflow Slot & Secure Attention:** Pending `IN_POINTER_MOVE` packets coalesce in-place before any drop can occur. Every input ring reserves **one dedicated overflow-reset slot** (never consumed by normal events): when normal capacity saturates, the kernel atomically posts `IN_OVERFLOW_RESET` with the incremented `epoch` into that reserved slot, pauses normal event queueing while continuing to track authoritative key/button state in-kernel, and resumes clean delivery only after the client drains the ring and invokes `dev_control(dev, DEV_OP_INPUT_SNAPSHOT, ...)` for `epoch` (or acknowledges `epoch` after reading the 48-byte `InputOverflowSnapshot`) — guaranteeing **zero lost key-ups even when the ring is 100% full**. A kernel-reserved **Secure Attention Key (SAK)** chord is intercepted before seat routing to trigger trusted recovery and `DisplayLease` revocation even if userspace hangs.
- **Immutable System Assets & Capability-Gated `sysinfo`:** Boot mounts read-only `Dir` trees at `/sys/fonts` (shipping a guaranteed monospace `.ttf`, e.g., `/sys/fonts/mono.ttf`, so Rotom opens it in one call with zero `fc-match` or directory crawls) and `/sys/keymaps` (compact binary tables). System/display `sysinfo` metadata is invoked strictly via capability-gated `handle_inspect` / `dev_query` syscalls (`05-syscall-abi-ports-and-ipc.md`) rather than exposing raw ACPI/SMBIOS tables or hardware identifiers to unprivileged processes.

---

## 3. Zero-Libc GPU Compute & Graphics (`shader_ir` Aligned)

GPU acceleration keeps shader compilation and packet encoding in Kyogre userspace while retaining hardware isolation, memory pinning, and fault recovery in-kernel.

| Layer | Owns | Explicitly Does NOT Own |
| :--- | :--- | :--- |
| **Ruby Kernel** | PCIe/MMIO & firmware bring-up, GPUVM/IOMMU page tables (`03-memory-and-vmm.md`), VRAM residency & `DmaBuf` (`GpuBuf`) leases, `Device` context creation (`RIGHT_DMA`), queue admission, fence completion on `Port`, fault attribution, hang detection, GPU reset & page quarantine | Shader compilers, IR validation as a security boundary, pipeline/descriptor layout, `shader_ir` resource caps |
| **Kyogre Userspace (`std/gpu/*`)** | `shader_ir` compilation (`amd_rdna2`, `amd_rdna3`, `adreno_a7xx`, `spirv10`), pipeline/descriptor layout, packet encoding, cooperative dispatch subdivision (`08-kyogre-toolchain-and-gaps.md`). `BUF_MAX=4`, `TEX_MAX=4`, `UNIF_MAX=64` are strictly library/compiler constraints, **not** kernel ABI limits | Direct MMIO registers, GPUVM page-table mutation, global ring arbitration, hardware reset |

### 3.1 Security Gate — *"GPUVM Is Necessary, Not Sufficient"*

GPUVM/SMMU confines ordinary shader memory loads/stores routed through a context's page tables, but does **not** neutralize privileged command-processor packets, global MMIO/config register writes, cross-engine VMID/context mismatches, or infinite shader hangs.

**Hard Per-Target Admission Gate:** Before Ruby exposes raw userspace packet submission for any `(GPU generation, firmware revision, engine)` tuple, that exact tuple MUST pass three mandatory gates:
1. **Unprivileged-Queue Confinement Proof:** verified hardware filtering of privileged opcodes and global register writes on user-facing queues (CP/MEC/MES).
2. **Fixed Translation Identity:** hardware-enforced, kernel-bound VMID/PASID/ASID per context so userspace packets cannot retarget GPUVM domains.
3. **Adversarial Fault & Reset Suite:** passing automated fault-containment tests (infinite loops, invalid GPUVA faults, malformed packets, illegal opcodes) proving deterministic hang recovery without peer corruption (`09-bringup-milestones-and-verification.md`).

Until a target clears all three gates, the kernel exposes only `GPU_SUB_CHECKED_SUBSET` (typed compute dispatch / copy ops) or a trusted backend. In `GPU_SUB_CHECKED_SUBSET` mode, the kernel **never** validates user bytes in a mutable `DmaBuf` and then lets the GPU fetch them later (which would create a TOCTOU race). Instead, per `01-architecture-and-objects.md`, the kernel **snapshots all submission metadata, copies the bounded checked command stream into kernel-private memory, validates every op and resource reference, and synthesizes hardware packets directly into kernel-owned immutable ring/IB storage** — binding validated `DmaBuf` residency and access permissions for the entire execution lifetime. The kernel **never** treats userspace compiler output as a security boundary.

### 3.2 Submission, Wait-Fence & Cancellation Contract

```kyogre
// GpuSubmitDesc.flags bits & admission caps
const GPU_SUB_CHECKED_SUBSET: u32 = 1 << 0 // kernel-validated command subset (synthesized into immutable kernel IB)
const GPU_SUB_RAW_PACKETS:    u32 = 1 << 1 // gated raw packet stream (requires passing 3-gate proof)
const GPU_MAX_USES:           u32 = 64     // hard cap on GpuSubmitDesc.uses_len
const GPU_MAX_WAIT_FENCES:    u32 = 16     // hard cap on GpuSubmitDesc.wait_fences_len

// GpuBufUse.access bits
const GPU_USE_READ:  u32 = 1 << 0
const GPU_USE_WRITE: u32 = 1 << 1

struct GpuBufUse {
    buf_id: u64, // +0x00 context-imported DmaBuf ID
    access: u32, // +0x08 GPU_USE_READ | GPU_USE_WRITE
    _pad:   u32, // +0x0C reserved, must be 0
}
assert GpuBufUse.SIZE == 16

struct GpuSubmitDesc {
    ctx_handle:      Handle, // +0x00 scoped GPU Device context handle (RIGHT_DMA)
    engine_id:       u32,    // +0x08 target compute/copy/gfx engine index
    flags:           u32,    // +0x0C GPU_SUB_* flags
    cmd_buf_id:      u64,    // +0x10 imported DmaBuf ID holding command stream
    cmd_offset:      u32,    // +0x18 byte offset within cmd_buf_id
    cmd_bytes:       u32,    // +0x1C bounded command stream byte length
    uses_ptr:        u64,    // +0x20 user VA of GpuBufUse[uses_len] residency/access list
    wait_fences_ptr: u64,    // +0x28 user VA of u64[wait_fences_len] prerequisite fence IDs
    uses_len:        u32,    // +0x30 count of GpuBufUse entries (must be <= GPU_MAX_USES = 64)
    wait_fences_len: u32,    // +0x34 count of prerequisite wait fences (must be <= GPU_MAX_WAIT_FENCES = 16)
    user_data:       u64,    // +0x38 opaque cookie echoed on Port fence completion
}
assert GpuSubmitDesc.SIZE == 64
```

- **Admission Bounds & Checked-Subset Immutability:** Before copying either user array (`uses_ptr` / `wait_fences_ptr`) via `copy_from_user`, the kernel validates **`uses_len <= 64`** (`GPU_MAX_USES`) and **`wait_fences_len <= 16`** (`GPU_MAX_WAIT_FENCES`), failing synchronously with `ERR_INVAL` if exceeded. In `GPU_SUB_CHECKED_SUBSET` mode, the kernel copies the bounded checked command stream into kernel-private memory, validates every op and `GpuBufUse` reference, synthesizes hardware packets directly into **kernel-owned immutable ring/IB storage**, and binds validated `DmaBuf` residency and read/write permissions across the entire execution lifetime.
- **Non-Blocking Wait Fences:** Submissions with unready `wait_fences` remain in kernel software dependency queues and **never** occupy or stall a hardware run queue. Hardware submission begins only after every prerequisite fence signals `OK` (if a prerequisite fails, dependent submissions fail immediately with `ERR_CANCELED` or `ERR_DEVICE_LOST`).
- **Cancellation & Reset Semantics:** Every admitted GPU submission binds `fence_id == IoSubmitEntry.req_id` at admission (`05-syscall-abi-ports-and-ipc.md`). Cancellation is invoked explicitly via `port_cancel(port, fence_id, 0)` or `dev_control(ctx, DEV_OP_GPU_CANCEL, ...)` carrying `fence_id`: queued work cancels immediately with `ERR_CANCELED`, and in-flight work requests hardware preemption or cooperative dispatch-boundary abort (emitting exactly one terminal `PortEvent` with `OK` or `ERR_CANCELED`). On watchdog timeout or unrecoverable fault, the kernel resets the offending context/engine, posts `ERR_DEVICE_LOST` to all affected `Port` fences, and quarantines pinned `DmaBuf` pages if hardware fails to quiesce (`03-memory-and-vmm.md`).

### 3.3 Phased GPU Bring-Up (`09-bringup-milestones-and-verification.md`)

| Phase | Target Backend | Architectural Goal & Verification |
| :--- | :--- | :--- |
| **Phase 1 (QEMU / CI)** | VirtIO-GPU 2D + Kyogre CPU compute backend | Exercises the entire `PresentEndpoint`, `DmaBuf`, `GpuSubmitDesc`, `Port` fence, cancellation, and lifetime ABI with zero GPU silicon |
| **Phase 2 (First Silicon)** | One fixed AMD RDNA2/RDNA3 compute engine + pinned firmware | Brings up GPUVM + kernel-checked compute dispatch for Regigigas; unlocks `GPU_SUB_RAW_PACKETS` only after passing the 3-part Security Gate |
| **Phase 3 (Native Display)** | AMD DCN native display engine | Adds direct `DmaBuf` scanout, atomic `DEV_OP_MODESET_TEST`/`DEV_OP_MODESET_COMMIT`, and genuine vblank `PresentationFeedback` |
| **Phase 4 (SoC Port)** | Qualcomm Adreno A7xx (`aarch64`) | Separate SoC port explicitly splitting **Adreno GPU rendering** from the **SoC display controller scanout** via shared `DmaBuf` + SMMU domains |
