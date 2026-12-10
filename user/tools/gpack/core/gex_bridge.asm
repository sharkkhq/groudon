// user/tools/gpack/core/gex_bridge.asm — Freestanding Hydro Bridge for exe/exe.asm (0 bytes emitted on import)
// Dual-Arch (`sysv_x64` + `aapcs64`), `--no-simd`, `--contracts` proven.
// Abstracts `sgex.ExeInfo.SIZE` differences across Kyogre stdlib versions while reusing `exe/exe.asm` directly.

import "exe/abi/exe.asm" as gex
import "exe/exe.asm" as sgex

if_arch x86
    bits 64
end

// hydro: function validate_user_gex(buf: *const u8, buf_len: u64, out_arch: *u8): i64
contract validate_user_gex
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 1152
    stack_net 0
end

region text, align=16

    // validate_user_gex(arg0=buf, arg1=buf_len, arg2=out_arch_ptr_or_0) -> ret0=gex.EXE_OK (0) or negative err
    align 4
    validate_user_gex:
        do
            let buf_in @ abi.arg0, len_in @ abi.arg1, arch_out @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, locals(pol: u8[sgex.ExePolicy.SIZE], info: u8[sgex.ExeInfo.SIZE]), align 16
                arch_out := a2
                if arch_out ~= 0 then
                    t0 = 0
                    mem8[arch_out] = t0
                end

                // Populate ExePolicy: any valid arch (X64|ARM64), EXE_KIND_USER, 4 KiB granule, REL0+TLS0 checks
                addr_stack @t0, frame.pol
                t1 = 0
                mem8[t0 + sgex.ExePolicy.expected_arch] = t1
                t1 = gex.EXE_KIND_USER
                mem8[t0 + sgex.ExePolicy.expected_kind] = t1
                t1 = 12
                mem8[t0 + sgex.ExePolicy.host_page_shift] = t1
                t1 = 0
                mem8[t0 + sgex.ExePolicy._pad0] = t1
                t1 = sgex.EXE_VAL_F_CHECK_REL0 | sgex.EXE_VAL_F_CHECK_TLS0
                mem32[t0 + sgex.ExePolicy.flags] = t1:32
                t1 = 0
                mem64[t0 + sgex.ExePolicy.host_isa_mask] = t1

                a0 := buf_in
                a1 := len_in
                addr_stack @a2, frame.pol
                addr_stack @a3, frame.info
                invoke sgex.validate
                if r0 == gex.EXE_OK then
                    if arch_out ~= 0 then
                        addr_stack @t0, frame.info
                        t1 = mem8[t0 + sgex.ExeInfo.arch]
                        mem8[arch_out] = t1
                    end
                end
            end
            ret
        end

end
