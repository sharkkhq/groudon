# 17. Live Updates, Consistent Versioning & System Generations

This specification defines how **Ruby** (kernel, `overseer`, GeodeFS, services, userspace drivers, and `.app` bundles) and **Sapphire / Hydro** achieve deterministic versioning, stale-binary detection, sandboxed on-system reassembly, and connection-preserving live updates without LKMs, RWX pages, or POSIX dynamic-linker bloat.

---

## 1. Core Architectural Choices

1. **Static Whole-Program Assembly + `DEP0` Freshness (Primary Model):**
   - `std/` modules remain zero-byte-on-import, statically assembled, `--prune`d, and contract-verified.
   - Every `EXE1` binary carries an unmapped, optional `DEP0` provenance extension (`exe/abi/exe.asm`) recording the complete causal build graph: compiler binary BLAKE3-256 fingerprints (`sapphire` + `hydro`), canonical build definitions, and all transitive `.asm`, `.hydro`, `std/`, package, and `incbin` inputs (canonical logical paths only).
   - **Never patch machine code bytes inside an existing `.exe`.** In-place updates mean deterministic reassembly into a staged file, `DBG0.build_id` equivalence filtering (`NOOP_EQUIVALENT` skips unnecessary restarts), independent verification/signing, and atomic filesystem replacement.
2. **Coarse-Grained `EXE_KIND_LIB` (`SYM0` + `SEG_RO_REL`, Opt-In Tier 2):**
   - Reserved exclusively for coarse-grained, ABI-versioned libraries serving closed-source binary-only `.exe` consumers — never for fine-grained `std/` modules.
   - Eager 2-level `(library_id, symbol)` binding into `SEG_RO_REL` locked read-only before instruction 0, with checked contract fingerprints and **0 kernel LOC** (`exe/loader.asm`).
3. **Zero LKMs in Ring 0 / EL1:**
   - Core kernel code (`src/`) remains statically verified (`stack_max <= 12 KiB`, `--no-simd`, `0` RWX pages) and updates via staged boot-slot switch + reboot.
   - Hardware drivers become live-updatable by graduating non-bootstrap PCIe drivers into IOMMU-isolated userspace microdriver processes.

---

## 2. Consistent Versioning Axes

Four independent axes, never conflated (wire type: `SemVer { major: u16, minor: u16, patch: u16, pre: u16 }`):

1. **Toolchain (`sapphire`, `hydro`):** `version.toml` + `sapphire version --toml` / `hydro version --toml` + git-tracked `toolchain.toml` in `sharkkhq/ruby`.
2. **Library & `std/` Modules:** `module_version M, m, p`, optional `import "..." as a require ^M.m`, and deterministic `std/manifest.{toml,kidx}` (`stdlib_merkle`).
3. **Kernel & IPC Protocols:** `ExeHeader.abi_version = (major << 16) | minor`; explicit `(major, minor)` in `GSTOR001`, `NETD`, Emerald, `Handover v1`, and userspace driver protocols (`GBLK001`, `GNET001`, `GINP001`).
4. **System Generations:** Monotonic `/System/Generations/<gen_id>/generation.toml` manifests atomically referenced by `/System/Active`.

---

## 3. Non-Negotiable Safety Guardrails

1. **Recoverable Endpoint Ownership Outside Service Lifetimes (Post-Handover Crash Safety):**
   - Moving handles directly from `v(N)` to `v(N+1)` does not guarantee rollback: if `v(N+1)` crashes after receiving them, `ref_count` drops to 0 and clients receive `ERR_PEER_CLOSED`.
   - Supervisors (`overseer`, `emerald`) hold a **dormant, unbound escrow duplicate** (`SYS_HANDLE_DUP`, `ref_count >= 1`) of every persistent client-facing `ChannelEnd` / `ByteStream` plus the last sealed `HandoverBlob` checkpoint outside both `v(N)` and `v(N+1)`.
   - Services cleanly unbind their `Port` (`SYS_PORT_BIND` with `signals == 0`) before cutover; `v(N+1)` runs under a probation window. Any crash before or after handover preserves the escrowed endpoints and rolls back cleanly to `v(N)` with an `EPOCH_RESYNC` notice.
2. **Signing Authority Outside the Compiler Sandbox:**
   - `sapphire.exe` and `hydro.exe` execute inside an unprivileged, network-less, zero-key sandbox `Job` and emit **unsigned** `EXE1` binaries only.
   - An isolated **`signer.exe`** (using `exe/signer.asm`, zero compiler code) holds the machine-local Ed25519 key, independently verifies upstream trust and `EXE1` W^X invariants, and attaches `SIG0` tagged `SIG0_TRUST_LOCAL_REBUILD` (distinct from `SIG0_TRUST_VENDOR`).
3. **Complete Causal Dependency Freshness:**
   - Freshness checks evaluate `DEP0.inputs_merkle` covering toolchain binary hashes, generated `.hydro` inputs, build definitions (`-D`, target, flags), `incbin` assets, and transitive module closures — never module versions alone.
4. **Atomic System-Wide Generation Commits:**
   - Interdependent services and binaries are staged together in `/System/Generations/<G+1>/` (reusing unchanged binaries via GeodeFS `OPERATION_CLONE_RANGE` CoW reflinks), verified as a compatible set, and committed atomically via `/System/Active` (`RENAME_FLAG_REPLACE`) inside one GeodeFS transaction.
   - If any critical service fails probation during activation, the entire generation rolls back to `G`.
5. **Subvolume-Scoped System Snapshots (Never Roll Back User Data):**
   - Pre-update snapshots and rollbacks are strictly scoped to system subtrees (`/System`, system `/Applications`) and **never** revert concurrent writes to `/Home`, `/Settings`, or `/Volumes`.
6. **Capability-Probed Hardware Reset Ladder:**
   - Never assume PCIe FLR is universally supported or finishes within a fixed sleep.
   - Probe and execute in order: (1) device-native soft quiesce/reset bounded by hardware-declared timeouts (`CAP.TO`, `USBSTS.CNR`, VirtIO `STATUS=0`), (2) PCIe FLR *only* when DevCap bit 28 (`FLR_CAP`) is present with `Transactions Pending` polling, (3) PCI PM D3hot→D0 (`No_Soft_Reset == 0`) or isolated single-function SBR, (4) refuse live handover (`ERR_DEVICE_RESET_REQUIRED` → defer to reboot) and permanently quarantine pinned DMA frames (`PF_STATE_QUARANTINED` + IOMMU teardown + `ERR_DEVICE_LOST`) on timeout.
7. **Uninterrupted Connections vs. Explicit Stall Budgets:**
   - Live handover guarantees **uninterrupted connections and preserved state**, not zero-latency service.
   - Define explicit per-class stall budgets (userspace service swap: `<50 ms`; NIC reset: `<500 ms` masked by TCP RTO; NVMe reset: up to `CAP.TO`), prefer low-queue windows, and handle bounded channel backpressure cleanly without drops or deadlocks.

---

## 4. Mandatory Fault-Injection Gate

Every handover boundary (`storage`, `network`, `porygon`, userspace hardware drivers) must pass deterministic CI fault injection proving coherent handle, PMM, IOMMU, and GeodeFS ownership across:

1. **Kill `v(N)`** before quiesce, mid-drain, mid-transfer, and post-transfer.
2. **Kill `v(N+1)`** at spawn, mid-state-parse, **post-handover during probation**, and mid-hardware-reinit.
3. **Exhaust message queues** (`ChanMsgSlot` depth 1024 + full `ByteStream` rings during handover) — zero dropped messages, zero deadlock, zero leaked handles.
4. **Interrupt filesystem commit** (abort/kill `storage.exe` mid-staging, before superblock barrier, between flush #1 and flush #2) — atomic generation stays coherent and user writes survive untouched.
5. **Simulate power loss** mid-update / mid-reset / mid-checkpoint — clean recovery to full `G` or full `G+1` with zero leaked extents or orphaned resources.
