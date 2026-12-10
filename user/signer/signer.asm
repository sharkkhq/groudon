// user/signer/signer.asm — Isolated Local Signing Authority (signer.exe, EXE_KIND_USER, 100% PIC)
// Spec: docs/spec/17-updates-and-versioning.md §3.2 (Signing Authority Outside the Compiler Sandbox)
// Dual-Arch (`sysv_x64` + `aapcs64`), `--no-simd`, `contract`-proven, 0% idle CPU (`SYS_PORT_WAIT`).
//
// Strict Privilege Separation:
//   - Imports ONLY EXE1 validation/signing + freestanding crypto/mem + Ruby L0 ABI & syscall stubs.
//   - ZERO compiler code (sapphire / hydro never share an address space or key with signer.exe).
//
// Pre-Wired Least-Privilege Handle Slots:
//   Slot 1: H_SELF_SPACE — OBJ_VMSPACE
//   Slot 2: H_SELF_JOB   — OBJ_JOB
//   Slot 3: H_SIGNER_CTL — OBJ_CHANNEL_END from overseer / updater
//   Slot 4: H_SIGNER_KEY — RO OBJ_VMOBJ containing 32-byte machine-local Ed25519 seed
//                          (mapped RO once on startup, unmapped & closed immediately,
//                           and scrubbed from stack via mem.secure_zero on exit)

module_version 1, 0, 0

import "l0/types.asm" as typ
import "l0/errors.asm" as err
import "l0/ipc_types.asm" as ipc
import "l0/mm_types.asm" as mm
import "l0/sys_types.asm" as st
import "l0/syscalls.asm" as sc
import "user/lib/system_calls.asm" as usys
import "std/mem.asm" as mem
import "std/hash/crc32c.asm" as crc
import "std/crypto/blake3.asm" as blake3
import "std/crypto/fe25519.asm" as fe
import "std/crypto/sha512.asm" as s512
import "std/crypto/ed25519.asm" as ed25519
import "exe/abi/exe.asm" as exe
import "exe/exe.asm" as exefmt
import "exe/signer.asm" as exe_sign

if_arch x86
    bits 64
end

export _start

// ============================================================================
// Capability Handle Slots & Frozen RPC Wire Protocol Constants
// ============================================================================

H_SELF_SPACE              = (1 << 16) | 1
H_SELF_JOB                = (1 << 16) | 2
H_SIGNER_CTL              = (1 << 16) | 3
H_SIGNER_KEY              = (1 << 16) | 4

SIGNER_MAGIC              = 0x31475352          // "RSG1" LE
SIGNER_VER_MAJOR          = 1
SIGNER_VER_MINOR          = 0

SIGNER_OP_SIGN_LOCAL      = 1                   // unsigned EXE1 VmObj -> validated, SIG0_TRUST_LOCAL_REBUILD signed & VMO_F_SEALED_EXEC VmObj
SIGNER_OP_VERIFY          = 2                   // signed EXE1 VmObj + optional req_trust/pubkey -> (status, trust_tier)
SIGNER_OP_GET_PUBKEY      = 3                   // returns 32B Ed25519 pubkey + 32B key_id = BLAKE3(pubkey)

SIGNER_FLAG_CUSTOM_PUBKEY = 1 << 0              // for SIGNER_OP_VERIFY: verify against request.pubkey instead of machine pubkey
SIGNER_MAX_IMAGE_BYTES    = 16777216            // 16 MiB hard cap per EXE1 image

PORT_KEY_CTL              = 1

// ============================================================================
// Frozen RPC Wire Structures (layout=c, Compile-Time Size & Offset Proofs)
// ============================================================================

struct SignerRequest, layout=c
    magic:      u32                             // +0x00  SIGNER_MAGIC ("RSG1")
    op:         u16                             // +0x04  SIGNER_OP_*
    flags:      u16                             // +0x06  SIGNER_FLAG_*
    in_len:     u64                             // +0x08  exact byte length of attached input EXE1 VmObj
    req_trust:  u32                             // +0x10  required trust tier for VERIFY (0 = any valid, 1 = VENDOR, 2 = LOCAL_REBUILD)
    reserved:   u32                             // +0x14  must be 0
    pubkey:     u8[32]                          // +0x18  optional Ed25519 pubkey for VERIFY when SIGNER_FLAG_CUSTOM_PUBKEY set
    pad:        u64                             // +0x38  must be 0
end
assert SignerRequest.SIZE == 64
assert SignerRequest.magic == 0x00
assert SignerRequest.op == 0x04
assert SignerRequest.flags == 0x06
assert SignerRequest.in_len == 0x08
assert SignerRequest.req_trust == 0x10
assert SignerRequest.reserved == 0x14
assert SignerRequest.pubkey == 0x18
assert SignerRequest.pad == 0x38

struct SignerReply, layout=c
    magic:      u32                             // +0x00  SIGNER_MAGIC ("RSG1")
    status:     i32                             // +0x04  err.OK or canonical negative error code
    out_len:    u64                             // +0x08  signed EXE1 byte length (for SIGNER_OP_SIGN_LOCAL)
    trust_tier: u32                             // +0x10  SIG0_TRUST_VENDOR / SIG0_TRUST_LOCAL_REBUILD
    flags:      u32                             // +0x14  reserved (0)
    pubkey:     u8[32]                          // +0x18  machine Ed25519 pubkey (populated on GET_PUBKEY)
    key_id:     u8[32]                          // +0x38  BLAKE3-256(pubkey) (populated on GET_PUBKEY & SIGN_LOCAL)
end
assert SignerReply.SIZE == 88
assert SignerReply.magic == 0x00
assert SignerReply.status == 0x04
assert SignerReply.out_len == 0x08
assert SignerReply.trust_tier == 0x10
assert SignerReply.flags == 0x14
assert SignerReply.pubkey == 0x18
assert SignerReply.key_id == 0x38

// ============================================================================
// Machine-Checked Routine Contracts (--no-simd, dual-arch)
// ============================================================================

contract align_up_page
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.ret0, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract close_handle_if_valid
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 32
    stack_net 0
end

contract close_handle_array
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 96
    stack_net 0
end

contract unmap_and_close_vmo
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 96
    stack_net 0
end

contract wait_channel_signal
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

contract send_reply
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 448
    stack_net 0
end

contract send_error_reply
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 640
    stack_net 0
end

contract handle_get_pubkey
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 768
    stack_net 0
end

contract handle_sign_local
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 6656
    stack_net 0
end

contract handle_verify
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 5632
    stack_net 0
end

// ============================================================================
// Read-Only Data
// ============================================================================

region rodata, alloc, align=16
    emit crc.rodata
    emit s512.rodata
    emit ed25519.rodata
end

// ============================================================================
// Executable Code
// ============================================================================

region text, alloc, exec, align=16

    // align_up_page(arg0=bytes) -> ret0=page-aligned bytes (min 4096 if > 0; 0 on overflow)
    align 4
    align_up_page:
        do
            let n @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if n == 0 then
                r0 = typ.PAGE_SIZE
                ret
            end
            t1 := n
            movi @t0, typ.PAGE_OFFSET_MASK
            r0 := t1
            r0 += t0
            if r0 <u t1 then
                r0 = 0
                ret
            end
            movi @t0, typ.PAGE_MASK
            r0 &= t0
            ret
        end

    // close_handle_if_valid(arg0=handle)
    align 4
    close_handle_if_valid:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            if a0 == 0 then
                ret
            end
            frame save abi.lr, align 16
                a1 := a0
                a0 = sc.SYS_HANDLE_CLOSE
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // close_handle_array(arg0=handles_ptr, arg1=count)
    align 4
    close_handle_array:
        do
            let ptr_s @ abi.s0, cnt_s @ abi.s1, idx_s @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0
            if a0 == 0 then
                ret
            end
            if a1 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                ptr_s := a0
                cnt_s := a1
                idx_s = 0
                while idx_s <u cnt_s do
                    t0 := idx_s
                    t0 <<= 3
                    a0 = mem64[ptr_s + t0]
                    invoke close_handle_if_valid
                    idx_s += 1
                end
            end
            ret
        end

    // unmap_and_close_vmo(arg0=vmo_h, arg1=va, arg2=aligned_len)
    align 4
    unmap_and_close_vmo:
        do
            let vmo_s @ abi.s0, va_s @ abi.s1, aln_s @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                vmo_s := a0
                va_s := a1
                aln_s := a2
                if va_s ~= 0 then
                    if aln_s ~= 0 then
                        a0 = sc.SYS_VM_UNMAP
                        movi @a1, H_SELF_SPACE
                        a2 := va_s
                        a3 := aln_s
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                    end
                end
                a0 := vmo_s
                invoke close_handle_if_valid
            end
            ret
        end

    // wait_channel_signal(arg0=ch_h, arg1=sig_mask) -> (ret0=err, ret1=ready_mask)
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
                movi @a1, H_SELF_JOB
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
                a0 := port_h
                invoke close_handle_if_valid
            .done:
                r0 := res_err
                r1 := ready_mask
            end
            ret
        end

    // send_reply(arg0=ch_h, arg1=reply_ptr, arg2=out_vmo_h_or_0) -> ret0=err
    // Consumes out_vmo_h via GRANT_MOVE on success (attenuated to RX/RO exec rights, NO WRITE);
    // closes out_vmo_h on failure so caller never leaks or double-closes.
    align 4
    send_reply:
        do
            let ch_h @ abi.s0, rep_p @ abi.s1, vmo_h @ abi.s2, send_err @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(desc: u8[ipc.ChanMsgDesc.SIZE], grant: u8[st.HandleGrant.SIZE]), align 16
                ch_h := a0
                rep_p := a1
                vmo_h := a2

            .send_try:
                addr_stack @t0, frame.desc
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = rep_p
                t1 = SignerReply.SIZE
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                if vmo_h ~= 0 then
                    addr_stack @a0, frame.grant
                    mem64[a0 + st.HandleGrant.src_handle] = vmo_h
                    t1 = 0
                    mem32[a0 + st.HandleGrant.dst_slot] = t1:32
                    movi @t1, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_EXEC | typ.RIGHT_INSPECT | typ.RIGHT_DUP | typ.RIGHT_TRANSFER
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
                        send_err := r0
                        goto .fail_close
                    end
                    t0 := r1
                    t0 &= ipc.SIG_PEER_CLOSED
                    if t0 ~= 0 then
                        movi @send_err, err.ERR_PEER_CLOSED
                        goto .fail_close
                    end
                    goto .send_try
                end
                if r1 ~= err.OK then
                    send_err := r1
                    goto .fail_close
                end
                r0 = err.OK
                goto .done

            .fail_close:
                a0 := vmo_h
                invoke close_handle_if_valid
                r0 := send_err
            .done:
            end
            ret
        end

    // send_error_reply(arg0=ch_h, arg1=status_i32)
    align 4
    send_error_reply:
        do
            let ch_h @ abi.s0, st_code @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, locals(rep: u8[SignerReply.SIZE]), align 16
                ch_h := a0
                st_code := a1

                addr_stack @a0, frame.rep
                a1 = SignerReply.SIZE
                invoke mem.zero

                addr_stack @t0, frame.rep
                movi @t1, SIGNER_MAGIC
                mem32[t0 + SignerReply.magic] = t1:32
                mem32[t0 + SignerReply.status] = st_code:32

                a0 := ch_h
                a1 := t0
                a2 = 0
                invoke send_reply
            end
            ret
        end

    // handle_get_pubkey(arg0=ch_h, arg1=pub32_ptr, arg2=key_id32_ptr)
    align 4
    handle_get_pubkey:
        do
            let ch_h @ abi.s0, pub_p @ abi.s1, kid_p @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(rep: u8[SignerReply.SIZE]), align 16
                ch_h := a0
                pub_p := a1
                kid_p := a2

                addr_stack @a0, frame.rep
                a1 = SignerReply.SIZE
                invoke mem.zero

                addr_stack @t0, frame.rep
                movi @t1, SIGNER_MAGIC
                mem32[t0 + SignerReply.magic] = t1:32
                t1 = err.OK
                mem32[t0 + SignerReply.status] = t1:32
                t1 = exe.SIG0_TRUST_LOCAL_REBUILD
                mem32[t0 + SignerReply.trust_tier] = t1:32

                addr_stack @a0, frame.rep
                a0 += SignerReply.pubkey
                a1 := pub_p
                a2 = 32
                invoke mem.copy

                addr_stack @a0, frame.rep
                a0 += SignerReply.key_id
                a1 := kid_p
                a2 = 32
                invoke mem.copy

                a0 := ch_h
                addr_stack @a1, frame.rep
                a2 = 0
                invoke send_reply
            end
            ret
        end

    // handle_sign_local(arg0=ch_h, arg1=in_vmo_h, arg2=in_len, arg3=seed32_ptr, arg4=pub32_ptr, arg5=key_id32_ptr)
    // Validates EXE1 W^X + optional DEP0, signs with SIG0_TRUST_LOCAL_REBUILD, independently re-verifies
    // via exefmt.verify_sig0, seals output VmObj with VMO_F_SEALED_EXEC, and returns via GRANT_MOVE.
    // Always takes ownership of and closes in_vmo_h.
    align 4
    handle_sign_local:
        do
            let ch_h @ abi.s0, in_vmo @ abi.s1, in_len @ abi.s2, in_va @ abi.s3, out_vmo @ abi.s4, out_va @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(seed_p: u64, pub_p: u64, kid_p: u64, in_aln: u64, out_len: u64, out_aln: u64, err_st: i64, info: exefmt.ExeInfo, rep: u8[SignerReply.SIZE]), align 16
                ch_h := a0
                in_vmo := a1
                in_len := a2
                mem64[stack + frame.seed_p] = a3
                mem64[stack + frame.pub_p] = a4
                mem64[stack + frame.kid_p] = a5
                in_va = 0
                out_vmo = 0
                out_va = 0
                t0 = 0
                mem64[stack + frame.in_aln] = t0
                mem64[stack + frame.out_len] = t0
                mem64[stack + frame.out_aln] = t0
                movi @t0, err.ERR_INVAL
                mem64[stack + frame.err_st] = t0

                // 1. Bounds & handle kind checks
                if in_len <u exe.ExeHeader.SIZE then
                    goto .fail
                end
                movi @t0, SIGNER_MAX_IMAGE_BYTES
                if in_len >u t0 then
                    movi @t1, err.ERR_RANGE
                    mem64[stack + frame.err_st] = t1
                    goto .fail
                end

                a0 = sc.SYS_HANDLE_INSPECT
                a1 := in_vmo
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.err_st] = r1
                    goto .fail
                end
                t0 := r0
                t0 &= 0xffff
                if t0 ~= typ.OBJ_VMOBJ then
                    goto .fail
                end

                // 2. Map input EXE1 VmObj read-only
                a0 := in_len
                invoke align_up_page
                if r0 == 0 then
                    movi @t1, err.ERR_RANGE
                    mem64[stack + frame.err_st] = t1
                    goto .fail
                end
                mem64[stack + frame.in_aln] = r0

                movi @a0, H_SELF_SPACE
                a1 = 0
                a2 := in_vmo
                a3 = 0
                a4 = mem64[stack + frame.in_aln]
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    mem64[stack + frame.err_st] = r1
                    goto .fail
                end
                in_va := r0

                // 3. Validate EXE1 W^X invariants + optional DEP0 provenance
                a0 := in_va
                a1 := in_len
                a2 = 0
                addr_stack @a3, frame.info
                invoke exefmt.validate
                if r0 ~= exe.EXE_OK then
                    mem64[stack + frame.err_st] = r0
                    goto .fail
                end

                addr_stack @t0, frame.info
                a2:32 = mem32[t0 + exefmt.ExeInfo.dep0_off]
                if a2:32 ~= 0 then
                    a3:32 = mem32[t0 + exefmt.ExeInfo.dep0_size]
                    a0 := in_va
                    a1 := in_len
                    invoke exefmt.validate_dep0
                    if r0 ~= exe.EXE_OK then
                        mem64[stack + frame.err_st] = r0
                        goto .fail
                    end
                end

                // 4. Compute signed output byte size & allocate output VmObj
                a0 := in_va
                a1 := in_len
                invoke exe_sign.sign_size
                if r1 ~= exe.EXE_OK then
                    mem64[stack + frame.err_st] = r1
                    goto .fail
                end
                movi @t0, SIGNER_MAX_IMAGE_BYTES
                if r0 >u t0 then
                    movi @t1, err.ERR_RANGE
                    mem64[stack + frame.err_st] = t1
                    goto .fail
                end
                mem64[stack + frame.out_len] = r0

                a0 := r0
                invoke align_up_page
                if r0 == 0 then
                    movi @t1, err.ERR_RANGE
                    mem64[stack + frame.err_st] = t1
                    goto .fail
                end
                mem64[stack + frame.out_aln] = r0

                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_SELF_JOB
                a2 = mem64[stack + frame.out_aln]
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.err_st] = r1
                    goto .fail
                end
                out_vmo := r0

                movi @a0, H_SELF_SPACE
                a1 = 0
                a2 := out_vmo
                a3 = 0
                a4 = mem64[stack + frame.out_aln]
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    mem64[stack + frame.err_st] = r1
                    goto .fail
                end
                out_va := r0

                // 5. Sign EXE1 with SIG0_TRUST_LOCAL_REBUILD
                a0 := in_va
                a1 := in_len
                a2 := out_va
                a3 = mem64[stack + frame.out_aln]
                a4 = mem64[stack + frame.seed_p]
                a5 = exe.SIG0_TRUST_LOCAL_REBUILD
                invoke exe_sign.sign
                if r1 ~= exe.EXE_OK then
                    mem64[stack + frame.err_st] = r1
                    goto .fail
                end
                t0 = mem64[stack + frame.out_len]
                if r0 ~= t0 then
                    movi @t1, err.ERR_INVAL
                    mem64[stack + frame.err_st] = t1
                    goto .fail
                end

                // Release input VmObj immediately
                a0 := in_vmo
                a1 := in_va
                a2 = mem64[stack + frame.in_aln]
                invoke unmap_and_close_vmo
                in_vmo = 0
                in_va = 0

                // 6. Independently re-verify signed output before sealing
                a0 := out_va
                a1 = mem64[stack + frame.out_len]
                a2 = mem64[stack + frame.pub_p]
                a3 = exe.SIG0_TRUST_LOCAL_REBUILD
                invoke exefmt.verify_sig0
                if r0 ~= exe.EXE_OK then
                    mem64[stack + frame.err_st] = r0
                    goto .fail
                end
                if r1 ~= exe.SIG0_TRUST_LOCAL_REBUILD then
                    movi @t1, err.ERR_ACCESS
                    mem64[stack + frame.err_st] = t1
                    goto .fail
                end

                // 7. Unmap writable mapping (write_maps must be 0), then seal VMO_F_SEALED_EXEC
                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_SELF_SPACE
                a2 := out_va
                a3 = mem64[stack + frame.out_aln]
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                out_va = 0

                a0 = sc.SYS_VMOBJ_SEAL_EXEC
                a1 := out_vmo
                a2 = 0                          // 0 => VMO_F_SEALED_EXEC
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.err_st] = r1
                    goto .fail
                end

                // 8. Reply with sealed executable VmObj via GRANT_MOVE
                addr_stack @a0, frame.rep
                a1 = SignerReply.SIZE
                invoke mem.zero

                addr_stack @t0, frame.rep
                movi @t1, SIGNER_MAGIC
                mem32[t0 + SignerReply.magic] = t1:32
                t1 = err.OK
                mem32[t0 + SignerReply.status] = t1:32
                t1 = mem64[stack + frame.out_len]
                mem64[t0 + SignerReply.out_len] = t1
                t1 = exe.SIG0_TRUST_LOCAL_REBUILD
                mem32[t0 + SignerReply.trust_tier] = t1:32

                addr_stack @a0, frame.rep
                a0 += SignerReply.key_id
                a1 = mem64[stack + frame.kid_p]
                a2 = 32
                invoke mem.copy

                a0 := ch_h
                addr_stack @a1, frame.rep
                a2 := out_vmo
                out_vmo = 0                     // ownership transferred to send_reply
                invoke send_reply
                goto .done

            .fail:
                a0 := out_vmo
                a1 := out_va
                a2 = mem64[stack + frame.out_aln]
                invoke unmap_and_close_vmo

                a0 := in_vmo
                a1 := in_va
                a2 = mem64[stack + frame.in_aln]
                invoke unmap_and_close_vmo

                a0 := ch_h
                a1 = mem64[stack + frame.err_st]
                invoke send_error_reply
            .done:
            end
            ret
        end

    // handle_verify(arg0=ch_h, arg1=in_vmo_h, arg2=req_ptr, arg3=machine_pub32_ptr)
    // Maps input EXE1 VmObj RO, verifies SIG0 against machine pubkey (or request.pubkey if
    // SIGNER_FLAG_CUSTOM_PUBKEY set) with optional req_trust, unmaps/closes VmObj, and replies (err, trust_tier).
    align 4
    handle_verify:
        do
            let ch_h @ abi.s0, in_vmo @ abi.s1, req_p @ abi.s2, pub_p @ abi.s3, in_va @ abi.s4, in_aln @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(in_len: u64, v_err: i64, v_tier: u64, rep: u8[SignerReply.SIZE]), align 16
                ch_h := a0
                in_vmo := a1
                req_p := a2
                pub_p := a3
                in_va = 0
                in_aln = 0
                movi @t0, err.ERR_INVAL
                mem64[stack + frame.v_err] = t0
                t0 = 0
                mem64[stack + frame.v_tier] = t0

                t0 = mem16[req_p + SignerRequest.flags]
                t1 := t0
                t1 &= ~SIGNER_FLAG_CUSTOM_PUBKEY
                if t1 ~= 0 then
                    goto .reply
                end
                t1 := t0
                t1 &= SIGNER_FLAG_CUSTOM_PUBKEY
                if t1 ~= 0 then
                    pub_p := req_p
                    pub_p += SignerRequest.pubkey
                end

                t0 = mem64[req_p + SignerRequest.in_len]
                mem64[stack + frame.in_len] = t0
                if t0 <u exe.ExeHeader.SIZE then
                    goto .reply
                end
                movi @t1, SIGNER_MAX_IMAGE_BYTES
                if t0 >u t1 then
                    movi @t1, err.ERR_RANGE
                    mem64[stack + frame.v_err] = t1
                    goto .reply
                end

                a0 = sc.SYS_HANDLE_INSPECT
                a1 := in_vmo
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.v_err] = r1
                    goto .reply
                end
                t0 := r0
                t0 &= 0xffff
                if t0 ~= typ.OBJ_VMOBJ then
                    goto .reply
                end

                a0 = mem64[stack + frame.in_len]
                invoke align_up_page
                if r0 == 0 then
                    movi @t1, err.ERR_RANGE
                    mem64[stack + frame.v_err] = t1
                    goto .reply
                end
                in_aln := r0

                movi @a0, H_SELF_SPACE
                a1 = 0
                a2 := in_vmo
                a3 = 0
                a4 := in_aln
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    mem64[stack + frame.v_err] = r1
                    goto .reply
                end
                in_va := r0

                a0 := in_va
                a1 = mem64[stack + frame.in_len]
                a2 := pub_p
                a3:32 = mem32[req_p + SignerRequest.req_trust]
                invoke exefmt.verify_sig0
                mem64[stack + frame.v_err] = r0
                mem64[stack + frame.v_tier] = r1

            .reply:
                a0 := in_vmo
                a1 := in_va
                a2 := in_aln
                invoke unmap_and_close_vmo

                addr_stack @a0, frame.rep
                a1 = SignerReply.SIZE
                invoke mem.zero

                addr_stack @t0, frame.rep
                movi @t1, SIGNER_MAGIC
                mem32[t0 + SignerReply.magic] = t1:32
                t1 = mem64[stack + frame.v_err]
                mem32[t0 + SignerReply.status] = t1:32
                t1 = mem64[stack + frame.v_tier]
                mem32[t0 + SignerReply.trust_tier] = t1:32

                a0 := ch_h
                a1 := t0
                a2 = 0
                invoke send_reply
            end
            ret
        end

    // ============================================================================
    // Entry Point — Confined Signing Service Event Loop (0% Idle CPU)
    // ============================================================================
    align 4
    _start:
        do
            let ch_h @ abi.s0, port_h @ abi.s1, key_va @ abi.s2, exit_code @ abi.s3, rx_bytes @ abi.s4, rx_hcnt @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(seed32: u8[32], pub32: u8[32], key_id: u8[32], req: u8[SignerRequest.SIZE], rx_handles: u64[ipc.CHAN_MAX_MSG_HANDLES], desc: u8[ipc.ChanMsgDesc.SIZE], ev: u8[ipc.PortEvent.SIZE]), align 16
                movi @ch_h, H_SIGNER_CTL
                port_h = 0
                key_va = 0
                exit_code = 1

                // Zero seed buffer upfront so early exits never scrub uninitialized stack
                addr_stack @a0, frame.seed32
                a1 = 32
                invoke mem.zero

                // 1. Verify Slot 3 = OBJ_CHANNEL_END (H_SIGNER_CTL)
                a0 = sc.SYS_HANDLE_INSPECT
                a1 := ch_h
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    exit_code = 1
                    goto .shutdown
                end
                t0 := r0
                t0 &= 0xffff
                if t0 ~= typ.OBJ_CHANNEL_END then
                    exit_code = 1
                    goto .shutdown
                end

                // 2. Verify Slot 4 = OBJ_VMOBJ (H_SIGNER_KEY), map RO once, copy 32B seed, unmap & close immediately
                a0 = sc.SYS_HANDLE_INSPECT
                movi @a1, H_SIGNER_KEY
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    exit_code = 2
                    goto .shutdown
                end
                t0 := r0
                t0 &= 0xffff
                if t0 ~= typ.OBJ_VMOBJ then
                    exit_code = 2
                    goto .shutdown
                end

                movi @a0, H_SELF_SPACE
                a1 = 0
                movi @a2, H_SIGNER_KEY
                a3 = 0
                a4 = typ.PAGE_SIZE
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    exit_code = 3
                    goto .shutdown
                end
                key_va := r0

                addr_stack @a0, frame.seed32
                a1 := key_va
                a2 = 32
                invoke mem.copy

                movi @a0, H_SIGNER_KEY
                a1 := key_va
                a2 = typ.PAGE_SIZE
                invoke unmap_and_close_vmo
                key_va = 0

                // 3. Derive machine Ed25519 pubkey & key_id = BLAKE3-256(pubkey)
                addr_stack @a0, frame.pub32
                addr_stack @a1, frame.seed32
                invoke ed25519.pubkey

                addr_stack @a0, frame.pub32
                a1 = 32
                addr_stack @a2, frame.key_id
                a3 = 32
                invoke blake3.hash

                // 4. Create Port and bind H_SIGNER_CTL for 0% idle CPU wakeups
                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_SELF_JOB
                a2 = 4
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    exit_code = 4
                    goto .shutdown
                end
                port_h := r0

                a0 = sc.SYS_PORT_BIND
                a1 := port_h
                a2 := ch_h
                a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                a4 = PORT_KEY_CTL
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    exit_code = 5
                    goto .shutdown
                end

                exit_code = 0

                // 5. Event loop (blocked on SYS_PORT_WAIT with infinite timeout)
            .wait_loop:
                a0 = sc.SYS_PORT_WAIT
                a1 := port_h
                addr_stack @a2, frame.ev
                a3 = 1
                a4 = 0                          // infinite wait -> 0% idle CPU
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .shutdown
                end

            .drain_loop:
                addr_stack @t0, frame.desc
                addr_stack @t1, frame.req
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                addr_stack @t1, frame.rx_handles
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = SignerRequest.SIZE
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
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
                    addr_stack @t0, frame.ev
                    t1 = mem64[t0 + ipc.PortEvent.result0]
                    t1 &= ipc.SIG_PEER_CLOSED
                    if t1 ~= 0 then
                        goto .shutdown
                    end
                    goto .wait_loop
                end
                if r1 ~= err.OK then
                    goto .shutdown
                end

                rx_bytes := r0
                movi @t0, 0xffffffff
                rx_bytes &= t0
                rx_hcnt := r0
                rx_hcnt >>= 32

                // Validate framing & magic
                if rx_bytes ~= SignerRequest.SIZE then
                    addr_stack @a0, frame.rx_handles
                    a1 := rx_hcnt
                    invoke close_handle_array
                    a0 := ch_h
                    a1 = err.ERR_INVAL
                    invoke send_error_reply
                    goto .drain_loop
                end

                addr_stack @t0, frame.req
                t1:32 = mem32[t0 + SignerRequest.magic]
                movi @a0:32, SIGNER_MAGIC
                if t1:32 ~= a0:32 then
                    addr_stack @a0, frame.rx_handles
                    a1 := rx_hcnt
                    invoke close_handle_array
                    a0 := ch_h
                    a1 = err.ERR_INVAL
                    invoke send_error_reply
                    goto .drain_loop
                end
                t1:32 = mem32[t0 + SignerRequest.reserved]
                if t1:32 ~= 0 then
                    addr_stack @a0, frame.rx_handles
                    a1 := rx_hcnt
                    invoke close_handle_array
                    a0 := ch_h
                    a1 = err.ERR_INVAL
                    invoke send_error_reply
                    goto .drain_loop
                end
                t1 = mem64[t0 + SignerRequest.pad]
                if t1 ~= 0 then
                    addr_stack @a0, frame.rx_handles
                    a1 := rx_hcnt
                    invoke close_handle_array
                    a0 := ch_h
                    a1 = err.ERR_INVAL
                    invoke send_error_reply
                    goto .drain_loop
                end

                // Dispatch request op
                t1 = mem16[t0 + SignerRequest.op]
                if t1 == SIGNER_OP_GET_PUBKEY then
                    if rx_hcnt ~= 0 then
                        addr_stack @a0, frame.rx_handles
                        a1 := rx_hcnt
                        invoke close_handle_array
                        a0 := ch_h
                        a1 = err.ERR_INVAL
                        invoke send_error_reply
                        goto .drain_loop
                    end
                    t1 = mem16[t0 + SignerRequest.flags]
                    if t1 ~= 0 then
                        a0 := ch_h
                        a1 = err.ERR_INVAL
                        invoke send_error_reply
                        goto .drain_loop
                    end
                    a0 := ch_h
                    addr_stack @a1, frame.pub32
                    addr_stack @a2, frame.key_id
                    invoke handle_get_pubkey
                elseif t1 == SIGNER_OP_SIGN_LOCAL then
                    if rx_hcnt ~= 1 then
                        addr_stack @a0, frame.rx_handles
                        a1 := rx_hcnt
                        invoke close_handle_array
                        a0 := ch_h
                        a1 = err.ERR_INVAL
                        invoke send_error_reply
                        goto .drain_loop
                    end
                    t1 = mem16[t0 + SignerRequest.flags]
                    if t1 ~= 0 then
                        addr_stack @a0, frame.rx_handles
                        a1 := rx_hcnt
                        invoke close_handle_array
                        a0 := ch_h
                        a1 = err.ERR_INVAL
                        invoke send_error_reply
                        goto .drain_loop
                    end
                    a0 := ch_h
                    addr_stack @t1, frame.rx_handles
                    a1 = mem64[t1]
                    a2 = mem64[t0 + SignerRequest.in_len]
                    addr_stack @a3, frame.seed32
                    addr_stack @a4, frame.pub32
                    addr_stack @a5, frame.key_id
                    invoke handle_sign_local
                elseif t1 == SIGNER_OP_VERIFY then
                    if rx_hcnt ~= 1 then
                        addr_stack @a0, frame.rx_handles
                        a1 := rx_hcnt
                        invoke close_handle_array
                        a0 := ch_h
                        a1 = err.ERR_INVAL
                        invoke send_error_reply
                        goto .drain_loop
                    end
                    a0 := ch_h
                    addr_stack @t1, frame.rx_handles
                    a1 = mem64[t1]
                    addr_stack @a2, frame.req
                    addr_stack @a3, frame.pub32
                    invoke handle_verify
                else
                    addr_stack @a0, frame.rx_handles
                    a1 := rx_hcnt
                    invoke close_handle_array
                    a0 := ch_h
                    a1 = err.ERR_UNSUPPORTED
                    invoke send_error_reply
                end
                goto .drain_loop

            .shutdown:
                // Scrub Ed25519 private seed from stack before exiting!
                addr_stack @a0, frame.seed32
                a1 = 32
                invoke mem.secure_zero

                a0 := port_h
                invoke close_handle_if_valid

                a0 = sc.SYS_PROC_EXIT
                a1 := exit_code
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // Emitted library code (strictly zero compiler code!)
    emit usys.text
    emit mem.text
    emit crc.text
    emit blake3.text
    emit fe.text
    emit s512.text
    emit ed25519.text
    emit exefmt.text
    emit exefmt.text_dep0
    emit exefmt.text_sig0
    emit exe_sign.text
end
