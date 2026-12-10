# 12 — `overseer`: Bare-Metal PID 1 & Plain-English Service Supervision

> **Core Axiom:** *"Hand each program exactly what it needs, listen on one Port, and speak plain English."*
> `overseer` is Ruby's purpose-built bare-metal PID 1. It is **not** systemd: there are zero INI unit files, zero dependency graph solvers, zero D-Bus daemons, zero socket-activation state machines, and zero binary log databases.

---

## 1. Why `overseer` Is Tiny (Instead of Systemd-Esque)

Systemd exists to patch five missing primitives in POSIX: resource trees (cgroups), non-ambient isolation (namespaces/seccomp), non-destructive crash records (`waitpid` races), unified async event waiting, and capability passing. Ruby **already builds those five primitives directly into the kernel**:

| Systemd Subsystem Refused | Ruby Native Mechanism | What `overseer` Actually Does |
| :--- | :--- | :--- |
| **cgroups v2 + `systemd-slice`** | Hierarchical `Job` quotas | Calls `job_create` + `job_set_quota` once per service |
| **INI unit files + `After=`/`Wants=`/`Requires=`** | Pre-wired `ChannelEnd` pairs | Hands provider/client handles atomically at `proc_spawn` |
| **D-Bus + `systemctl` RPC stack** | Typed `ChannelEnd` messages | 8 plain-English verbs over one control channel |
| **`journald` binary database** | Bounded `ByteStream` ring | Reads each service's bounded log stream in RAM |
| **`udev` rule engine** | Capability-scoped `Device` handles | Grants hardware handles explicitly to named services |

Because the kernel enforces isolation, quotas, and crash capture (`FaultRecord`), `overseer` is a **single-threaded, ~400-line `GEX_KIND_USER` program** running one `Port` event loop over a fixed table of `Service[64]` slots (zero heap fragmentation, zero recursive dependency resolution).

- **PID 1 Grants Zero Magic Authority:** The number `1` confers nothing. `overseer`'s authority comes strictly from the root `Job`, `Dir`, `Device`, and executable `VmObj` handles handed to it by the kernel at startup.

---

## 2. Pre-Wired Grants (Zero Startup Races, Zero Dependency Graphs)

Instead of ordering services with `After=` / `Before=` timers, `overseer` reads one human-readable TOML boot configuration (`/boot.toml` in `initrd.lz4` or root `GFS`):

```toml
[[service]]
name = "network"
program = "/network.exe"
memory = "16M"
give = ["nic0", "rng"]
provide = "network"
restart = "always"

[[service]]
name = "emerald"
program = "/emerald.exe"
memory = "64M"
give = ["display0", "input", "apps_dir", "settings_dir"]
restart = "always"
```

### How `provide` / `use` Eliminates Ordering Hell
1. Before spawning any service, `overseer` allocates one `ChannelEnd` pair per named capability (`network`).
2. `overseer` passes the **provider end** to `netd` and a **client end** to `regigigas` inside their initial `HandleGrant[]` at `proc_spawn`.
3. Every service can start immediately in parallel: if `regigigas` sends its first request 5 ms before `netd` finishes initializing, the message waits cleanly in the bounded `ChannelEnd` / `Port` with zero polling and zero startup sleep hacks.
4. When a service finishes initializing, it sends one plain-English `"ready"` message on its private control channel (`say_ready`). "Process exists" and "service is ready" remain cleanly distinct.
5. If `netd` crashes, its old `ChannelEnd` closes (`ERR_PEER_CLOSED`), `overseer` wakes on its single `Port` with `netd`'s immutable `FaultRecord`, logs one plain-English crash line, waits a bounded backoff timer, and respawns `netd` with fresh handles while clients reconnect via `ask network`.

---

## 3. Plain-English API (Internal & External)

Both internal kernel/init helpers and the external control protocol use **simple, plain-English verbs and nouns**—zero cryptic acronyms or POSIX jargon.

### 3.1 External Control Verbs (Over Control `ChannelEnd`)

| Verb | Arguments | Plain-English Behavior | Kernel Primitive |
| :--- | :--- | :--- | :--- |
| **`start`** | `<name>` | Start a service in its own `Job` with its memory cap and granted handles | `job_create` + `proc_spawn` + `port_bind` |
| **`stop`** | `<name> [grace_ms]` | Send `"stop"` on the service's control channel; if it misses the deadline, stop its whole `Job` | `chan_send` + `port_timer` → `job_kill` |
| **`restart`** | `<name>` | Clean `stop` followed by `start` | `stop` + `start` |
| **`status`** | `[name]` | Report plain-English state (`starting`, `ready`, `stopped`, `crashed`), uptime, restart count, memory used/limit, and last crash reason (`"guard page"`, `"killed"`, `"clean exit"`) | `handle_inspect` + cached `FaultRecord` |
| **`ask`** | `<thing>` | Ask `overseer` for a handle to a named service or scoped resource (checked against caller's policy) | `chan_send` (`GRANT_MOVE`) |
| **`logs`** | `<name>` | Stream recent UTF-8 lines from the service's bounded in-memory log ring | `ByteStream` attached at spawn |
| **`grant`** | `<name> <thing>` | Hand a newly attached `Device` or `Dir` capability to a running service | `chan_send` on service control channel |
| **`power off`** / **`reboot`** | — | Politely stop all child `Job`s in reverse order, flush storage, then power off or reboot via kernel platform call | reverse `stop` + `fs_tx_commit` + HAL |

### 3.2 Internal Plain-English Helper Names (`overseer` & User Runtime)

| Helper | Plain-English Meaning |
| :--- | :--- |
| `start_job(image, budget, grants)` | Create a bounded child `Job`, apply its memory/handle/CPU budget, spawn the `GEX1` binary with explicit grants |
| `say_ready(control_chan)` | Child notifies `overseer` that it is ready to serve requests |
| `wait_for_news(port)` | Block on `overseer`'s single `Port` for child exits, control messages, and restart/stop timers |
| `tell_me_why(proc)` | Read a child's non-destructive 64-byte `FaultRecord` and translate `reason` to plain English |
| `ask_to_stop(control_chan)` | Request cooperative shutdown from a child before any hard `job_kill` |
| `stop_job(job)` | Force-stop a child `Job` and all its descendants (`RIGHT_KILL`, nonblocking DMA teardown) |

---

## 4. Phased Bring-Up Alignment (`M4`–`M6`)

- **`M4` (First Userspace):** Kernel unpacks `overseer` (`GEX_KIND_USER`) from `initrd.lz4` with a read-only boot grant table; `overseer` starts the first Ring-3 / EL0 test child, observes its `FaultRecord`, and verifies `RubySysPage` clocks and `Job`-fair scheduling.
- **`M5` (Ports, Channels & `Console`):** `overseer` activates its single `Port` loop, `/boot.toml` loader, private control channels, and bounded `ByteStream` log rings.
- **`M6` (Full Bare-Metal Desktop & Server):** `overseer` supervises `netd` (with crash-restart recovery), `rotom` (display/input), and `regigigas` (scoped `Dir` + `GFS` transactions) cleanly under one plain-English control surface.
