// user/lib/console_messages.asm — Frozen Pane Console Control Protocol & Handle Slot Layout (0 bytes emitted)
// Spec: docs/spec/05-syscall-abi-ports-and-ipc.md §6, 12-overseer-bare-metal-init.md

// ---- Pre-Wired Handle Slot Conventions ----
// Common slots (0..2) across all Ruby userspace processes:
H_SLOT_SELF_PROC   = (1 << 16) | 0
H_SLOT_SELF_SPACE  = (1 << 16) | 1
H_SLOT_SELF_JOB    = (1 << 16) | 2

// Top-level session shell (spawned by PID 1 overseer):
H_SHELL_OVERSEER   = (1 << 16) | 3          // overseer control ChannelEnd
H_SHELL_CONSOLE    = (1 << 16) | 4          // physical full-duplex Console ByteStream
H_SHELL_AGENT      = (1 << 16) | 5          // optional agent.exe ChannelEnd
H_SHELL_NETD       = (1 << 16) | 6          // optional netd control ChannelEnd (client 1)
H_SHELL_GFS_ROOT   = (1 << 16) | 7          // optional GeodeFS (GFS) root DirHandle (Wave 3B)
H_SHELL_INIT_LUA   = (1 << 16) | 8          // optional initrd default init.lua RO VMO (Wave 3B)

// Isolated agent.exe (spawned by PID 1 overseer; ZERO console/fs/dev handles):
H_AGENT_SHELL      = (1 << 16) | 3          // shell.exe framed ChannelEnd
H_AGENT_NETD       = (1 << 16) | 4          // optional netd control ChannelEnd (client 0)
H_AGENT_ENTROPY    = (1 << 16) | 5          // optional 64B hardware entropy RO VMO (Wave 3C)

// Network daemon network.exe (role 0 = production client service):
H_NETD_DEV         = (1 << 16) | 3          // DEV_KIND_NET (operational rights)
H_NETD_CTL0        = (1 << 16) | 4          // Client 0 control ChannelEnd (agent.exe)
H_NETD_CTL1        = (1 << 16) | 5          // Client 1 control ChannelEnd (shell.exe)

// Child pane process (spawned by overseer for shell.exe multiplexer):
H_PANE_CONSOLE     = (1 << 16) | 4          // virtual pane full-duplex ByteStream
H_PANE_CTL         = (1 << 16) | 5          // virtual pane control ChannelEnd (16B ConCtrlFrame)

// ---- 16-Byte Pane Control Frames (over H_PANE_CTL ChannelEnd) ----
// Matches src/l0_abi/ipc_types.asm CON_RESIZE..CON_FOCUS + userspace CON_MODE!
CON_OP_RESIZE      = 1                      // mux -> child: a16=cols, b16=rows, c32=px_w, d32=px_h
CON_OP_CANCEL      = 2                      // mux -> child: cooperative Ctrl-C (c32=seq)
CON_OP_HANGUP      = 3                      // mux -> child: pane closing
CON_OP_FOCUS       = 4                      // mux -> child: c32=1 (focused) or 0
CON_OP_MODE        = 5                      // child -> mux: c32=CON_MODE_RAW (0) or CON_MODE_LINE (1)

CON_MODE_RAW       = 0
CON_MODE_LINE      = 1

struct ConCtrlFrame, layout=c
    kind:   u32                             // +0x00  CON_OP_*
    a16:    u16                             // +0x04  cols (RESIZE)
    b16:    u16                             // +0x06  rows (RESIZE)
    c32:    u32                             // +0x08  px_w / seq / mode / focused
    d32:    u32                             // +0x0C  px_h
end
assert ConCtrlFrame.SIZE == 16
