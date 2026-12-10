// src/l0_abi/errors.asm — L0 ABI: 18 canonical Ruby error codes (0 bytes emitted)
// Spec: docs/spec/01-architecture-and-objects.md §6

OK              = 0
ERR_INVAL       = -1
ERR_BAD_HANDLE  = -2
ERR_ACCESS      = -3
ERR_OOM         = -4
ERR_QUOTA       = -5
ERR_AGAIN       = -6
ERR_TIMED_OUT   = -7
ERR_PEER_CLOSED = -8
ERR_NOT_FOUND   = -9
ERR_EXISTS      = -10
ERR_BUSY        = -11
ERR_CONFLICT    = -12
ERR_IO          = -13
ERR_DEVICE_LOST = -14
ERR_CANCELED    = -15
ERR_UNSUPPORTED = -16
ERR_FAULT       = -17
ERR_RANGE       = -18

KERNEL_ERROR_CODES = 18
