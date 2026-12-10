// src/l0_abi/syscalls.asm — L0 ABI: 54 frozen unified dual-arch syscall numbers (0 bytes emitted)
// Spec: docs/spec/05-syscall-abi-ports-and-ipc.md §3

// Handles, Clock, Entropy & Power (0x00..0x0F)
SYS_HANDLE_CLOSE     = 0x00
SYS_HANDLE_DUP       = 0x01
SYS_HANDLE_INSPECT   = 0x02
SYS_CLOCK_MONOTONIC  = 0x03
SYS_CLOCK_REALTIME   = 0x04
SYS_GETRANDOM        = 0x05
SYS_POWER_CONTROL    = 0x06

// Power Control Operations (SYS_POWER_CONTROL arg0)
POWER_OP_SHUTDOWN    = 0
POWER_OP_REBOOT      = 1

// Jobs, Procs & Threads (0x10..0x1F)
SYS_JOB_CREATE       = 0x10
SYS_JOB_SET_QUOTA    = 0x11
SYS_JOB_KILL         = 0x12
SYS_PROC_SPAWN       = 0x13
SYS_PROC_EXIT        = 0x14
SYS_PROC_KILL        = 0x15
SYS_PROC_FAULT_INFO  = 0x16
SYS_THREAD_CREATE    = 0x17
SYS_THREAD_EXIT      = 0x18
SYS_THREAD_YIELD     = 0x19
SYS_FUTEX_WAIT       = 0x1a
SYS_FUTEX_WAKE       = 0x1b
SYS_PROC_START       = 0x1c
SYS_PROC_GET_VMSPACE = 0x1d

// Memory & DMA (0x20..0x2F)
SYS_VMOBJ_CREATE     = 0x20
SYS_VMOBJ_SEAL_EXEC  = 0x21
SYS_VM_RESERVE       = 0x22
SYS_VM_COMMIT        = 0x23
SYS_VM_MAP           = 0x24
SYS_VM_UNMAP         = 0x25
SYS_DMABUF_CREATE    = 0x26
SYS_DMABUF_SYNC      = 0x27

// Ports & Async I/O (0x30..0x3F)
SYS_PORT_CREATE      = 0x30
SYS_PORT_BIND        = 0x31
SYS_PORT_TIMER       = 0x32
SYS_PORT_SUBMIT_BATCH = 0x33
SYS_PORT_CANCEL      = 0x34
SYS_PORT_WAIT        = 0x35
SYS_PORT_RING_ATTACH = 0x36

// IPC (0x40..0x4F)
SYS_CHAN_CREATE      = 0x40
SYS_CHAN_SEND        = 0x41
SYS_CHAN_RECV        = 0x42
SYS_STREAM_CREATE    = 0x43
SYS_STREAM_WRITE     = 0x44
SYS_STREAM_READ      = 0x45
SYS_STREAM_HALF_CLOSE = 0x46

// Storage & FS (0x50..0x5F) — retired; served in userspace by storage.exe over ChannelEnd/VmObj
// (0x50..0x58 reserved and return ERR_UNSUPPORTED)

// Devices (0x60..0x6F)
SYS_DEV_OPEN         = 0x60
SYS_DEV_QUERY        = 0x61
SYS_DEV_CONTROL      = 0x62
SYS_DEV_LEASE_ACQUIRE = 0x63
SYS_DEV_LEASE_REVOKE = 0x64

SYS_TABLE_SIZE       = 0x70
SYS_COUNT_V1         = 48
