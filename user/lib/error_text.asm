// user/lib/error_text.asm — Plain-English Error Descriptions (Zero-Byte-On-Import, Dual-Arch)
// Translates Ruby L0 error codes (0..-18) into clear, human-readable text.

import "l0/errors.asm" as err

if_arch x86
    bits 64
end

region rodata, align=8
    err_str_ok:          byte "ok", 0
    err_str_inval:       byte "invalid name or argument", 0
    err_str_bad_handle:  byte "invalid handle", 0
    err_str_access:      byte "not allowed", 0
    err_str_oom:         byte "out of memory", 0
    err_str_quota:       byte "resource limit reached", 0
    err_str_again:       byte "busy, try again", 0
    err_str_timed_out:   byte "timed out", 0
    err_str_peer_closed: byte "service stopped", 0
    err_str_not_found:   byte "not found", 0
    err_str_exists:      byte "already exists", 0
    err_str_busy:        byte "in use", 0
    err_str_conflict:    byte "changed elsewhere, try again", 0
    err_str_io:          byte "disk error", 0
    err_str_device_lost: byte "device disconnected", 0
    err_str_canceled:    byte "canceled", 0
    err_str_unsupported: byte "not available", 0
    err_str_fault:       byte "memory fault", 0
    err_str_range:       byte "too large", 0
    err_str_unknown:     byte "unknown error", 0
end

region text, align=16

    // error_text(arg0=err_code: i64) -> ret0 = pointer to NUL-terminated plain-English message
    align 4
    error_text:
        do
            let code @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0

            if code == 0 then
                addr @r0, err_str_ok
                ret
            end
            t0 = err.ERR_INVAL
            if code == t0 then
                addr @r0, err_str_inval
                ret
            end
            t0 = err.ERR_BAD_HANDLE
            if code == t0 then
                addr @r0, err_str_bad_handle
                ret
            end
            t0 = err.ERR_ACCESS
            if code == t0 then
                addr @r0, err_str_access
                ret
            end
            t0 = err.ERR_OOM
            if code == t0 then
                addr @r0, err_str_oom
                ret
            end
            t0 = err.ERR_QUOTA
            if code == t0 then
                addr @r0, err_str_quota
                ret
            end
            t0 = err.ERR_AGAIN
            if code == t0 then
                addr @r0, err_str_again
                ret
            end
            t0 = err.ERR_TIMED_OUT
            if code == t0 then
                addr @r0, err_str_timed_out
                ret
            end
            t0 = err.ERR_PEER_CLOSED
            if code == t0 then
                addr @r0, err_str_peer_closed
                ret
            end
            t0 = err.ERR_NOT_FOUND
            if code == t0 then
                addr @r0, err_str_not_found
                ret
            end
            t0 = err.ERR_EXISTS
            if code == t0 then
                addr @r0, err_str_exists
                ret
            end
            t0 = err.ERR_BUSY
            if code == t0 then
                addr @r0, err_str_busy
                ret
            end
            t0 = err.ERR_CONFLICT
            if code == t0 then
                addr @r0, err_str_conflict
                ret
            end
            t0 = err.ERR_IO
            if code == t0 then
                addr @r0, err_str_io
                ret
            end
            t0 = err.ERR_DEVICE_LOST
            if code == t0 then
                addr @r0, err_str_device_lost
                ret
            end
            t0 = err.ERR_CANCELED
            if code == t0 then
                addr @r0, err_str_canceled
                ret
            end
            t0 = err.ERR_UNSUPPORTED
            if code == t0 then
                addr @r0, err_str_unsupported
                ret
            end
            t0 = err.ERR_FAULT
            if code == t0 then
                addr @r0, err_str_fault
                ret
            end
            t0 = err.ERR_RANGE
            if code == t0 then
                addr @r0, err_str_range
                ret
            end
            addr @r0, err_str_unknown
            ret
        end

end
