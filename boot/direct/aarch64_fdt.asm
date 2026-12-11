// boot/direct/aarch64_fdt.asm — Fast QEMU virt Linux ARM64 Image direct-boot shim
// Embeds build/ruby-arm64.exe via incbin, parses FDT, drops EL2->EL1 if needed,
// validates & loads EXE1 via exe/exe.asm, builds RAM-only HHDM + W^X kernel + Device-nGnRnE UART fixmap
// + 1-page TTBR0 trampoline via boot_pt.asm, populates RubyBootInfo v1, and enters kmain(x0).

import "std/hash/crc32c.asm" as crc
import "exe/exe.asm" as sgex
import "l0/types.asm" as typ
import "l0/boot_info.asm" as bi
import "boot/common/gex_load.asm" as gl
import "boot/common/boot_pt.asm" as bpt

org 0

FDT_BEGIN_NODE  = 1
FDT_END_NODE    = 2
FDT_PROP        = 3
FDT_NOP         = 4
FDT_END         = 9
BOOT_MMAP_CAP   = gl.BOOT_MMAP_CAP
PT_POOL_PAGES   = 256
FDT_MAX_DEPTH   = 8
FDT_PATH_CAP    = 256

// ---- 64-byte Standard Linux ARM64 Image Header (100% PIC) ----
img_start:
    b a64_entry
    nop
    qword 0
    qword img_mem_end - img_start
    qword 0x0a
    qword 0, 0, 0
    dword 0x644d5241
    dword 0
assert ($ - img_start) == 64

align 4
a64_entry:
    msr daifset, 0xf
    mov x19, x0
    mrs x1, currentel
    ubfx x1, x1, 2, 2
    cmp x1, 2
    b.ne .at_el1
    movz x1, 0x8000, lsl 16
    movk x1, 0x0300, lsl 32                 // HCR_EL2: RW | API | APK
    msr hcr_el2, x1
    isb
    mrs x1, midr_el1
    msr s3_4_c0_c0_0, x1                    // VPIDR_EL2
    mrs x1, mpidr_el1
    msr s3_4_c0_c0_5, x1                    // VMPIDR_EL2
    mrs x1, id_aa64pfr0_el1
    ubfx x1, x1, 24, 4
    cbz x1, .no_gicv3
    mrs x1, s3_4_c12_c9_5                   // ICC_SRE_EL2
    orr x1, x1, 1                           // SRE (bit 0)
    orr x1, x1, 8                           // Enable (bit 3)
    msr s3_4_c12_c9_5, x1
    isb
.no_gicv3:
    mov x1, 3
    msr cnthctl_el2, x1
    msr cntvoff_el2, xzr
    msr cptr_el2, xzr
    movz x1, 0x0800
    movk x1, 0x30d0, lsl 16
    msr sctlr_el1, x1
    adrp x1, boot_stack_top
    add x1, x1, (boot_stack_top & 0xfff)
    msr sp_el1, x1
    mov x1, 0x3c5
    msr spsr_el2, x1
    adr x1, .at_el1
    msr elr_el2, x1
    isb
    eret
.at_el1:
    adrp x1, boot_stack_top
    add x1, x1, (boot_stack_top & 0xfff)
    mov sp, x1
    msr cpacr_el1, xzr
    msr mdscr_el1, xzr
    isb
    adrp x1, img_file_end
    add x1, x1, (img_file_end & 0xfff)
    adrp x2, img_mem_end
    add x2, x2, (img_mem_end & 0xfff)
.zero_bss:
    cmp x1, x2
    b.hs .bss_done
    str xzr, [x1], 8
    b .zero_bss
.bss_done:
    mov x0, x19
    bl a64_main
    // Invoke PSCI SYSTEM_OFF using the probed conduit (hvc #0 vs smc #0)
    adrp x1, boot_info
    add x1, x1, (boot_info & 0xfff)
    ldr x1, [x1, bi.RubyBootInfo.flags]
    tst x1, bi.BOOT_FLAG_PSCI_HVC
    movz w0, 0x0008
    movk w0, 0x8400, lsl 16
    b.eq .psci_smc
    hvc 0
    b .halt
.psci_smc:
    smc 0
.halt:
    wfi
    b .halt

// a64_dcache_clean_poc(x0=start_pa, x1=len) — cleans & invalidates D-cache to PoC via CTR_EL0.DminLine
align 4
a64_dcache_clean_poc:
    cbz x1, .dc_done
    mrs x2, ctr_el0
    ubfx x2, x2, 16, 4
    mov x3, 4
    lsl x3, x3, x2                          // line_size = 4 << DminLine
    sub x4, x3, 1
    add x1, x0, x1                          // end_pa
    bic x0, x0, x4                          // align start down to cache line
.dc_loop:
    cmp x0, x1
    b.hs .dc_sync
    dc civac, x0
    add x0, x0, x3
    b .dc_loop
.dc_sync:
    dsb sy
.dc_done:
    ret

emit crc.text
emit sgex.text
emit gl.text
emit bpt.text

// ---- Bounds-Checked Big-Endian FDT Helpers & Scanner ----
align 4
contract fdt_be32
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.ret0
    stack_max 0
    stack_net 0
end
fdt_be32:
    ldr w0, [x0]
    rev w0, w0
    ret

align 4
contract fdt_be64
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.ret0, abi.t1, x11
    stack_max 0
    stack_net 0
end
fdt_be64:
    ldr w10, [x0, 0]
    rev w10, w10
    ldr w11, [x0, 4]
    rev w11, w11
    orr x0, x11, x10, lsl 32
    ret

// fdt_read_cells(arg0=ptr, arg1=cells[1 or 2]) -> ret0=value
align 4
contract fdt_read_cells
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.ret0, abi.t1, x11, flags
    stack_max 0
    stack_net 0
end
fdt_read_cells:
    cmp x1, 1
    b.eq fdt_be32
    b fdt_be64

// fdt_cstr_eq(arg0=s_ptr, arg1=s_end, arg2=lit_ptr) -> ret0=1 if exact NUL-terminated match
align 4
contract fdt_cstr_eq
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg2, abi.arg3, abi.arg4, abi.ret0, flags
    stack_max 0
    stack_net 0
end
fdt_cstr_eq:
    do
        let s @ abi.arg0, send @ abi.arg1, lit @ abi.arg2
        let c1 @ abi.arg3, c2 @ abi.arg4, res @ abi.ret0
        while s <u send do
            c1 = mem8[s]
            c2 = mem8[lit]
            if c1 ~= c2 then
                res = 0
                ret
            end
            if c1 == 0 then
                res = 1
                ret
            end
            s += 1
            lit += 1
        end
        res = 0
        ret
    end

// fdt_node_eq(arg0=name_ptr, arg1=name_end, arg2=lit_ptr) -> ret0=1 if name == lit or name starts with lit + '@'
align 4
contract fdt_node_eq
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg2, abi.arg3, abi.arg4, abi.ret0, flags
    stack_max 0
    stack_net 0
end
fdt_node_eq:
    do
        let s @ abi.arg0, send @ abi.arg1, lit @ abi.arg2
        let c1 @ abi.arg3, c2 @ abi.arg4, res @ abi.ret0
        while s <u send do
            c1 = mem8[s]
            c2 = mem8[lit]
            if c2 == 0 then
                if c1 == 0 then
                    res = 1
                    ret
                end
                if c1 == '@' then
                    res = 1
                    ret
                end
                res = 0
                ret
            end
            if c1 ~= c2 then
                res = 0
                ret
            end
            s += 1
            lit += 1
        end
        res = 0
        ret
    end

// fdt_strlist_has(arg0=prop_ptr, arg1=prop_len, arg2=lit_ptr) -> ret0=1 if any NUL-delimited entry == lit
align 4
contract fdt_strlist_has
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, flags
    stack_max 48
    stack_net 0
end
fdt_strlist_has:
    do
        let in_p @ abi.arg0, in_len @ abi.arg1, in_lit @ abi.arg2
        let cur @ abi.s0, endp @ abi.s1, lit @ abi.s2
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, bval @ abi.t0
        frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
            cur = in_p
            endp = in_p
            endp += in_len
            lit = in_lit
            while cur <u endp do
                a0 := cur
                a1 := endp
                a2 := lit
                invoke fdt_cstr_eq
                if r0 ~= 0 then
                    goto .done
                end
                while cur <u endp do
                    bval = mem8[cur]
                    cur += 1
                    if bval == 0 then
                        break
                    end
                end
            end
            r0 = 0
        .done:
        end
        ret
    end

// fdt_path_eq(arg0=p1, arg1=len1, arg2=p2, arg3=len2) -> ret0=1 if equal
align 4
contract fdt_path_eq
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg4, abi.arg5, abi.ret0, flags
    stack_max 0
    stack_net 0
end
fdt_path_eq:
    do
        let p1 @ abi.arg0, l1 @ abi.arg1, p2 @ abi.arg2, l2 @ abi.arg3
        let c1 @ abi.arg4, c2 @ abi.arg5, r0 @ abi.ret0
        if l1 ~= l2 then
            r0 = 0
            ret
        end
        while l1 ~= 0 do
            c1 = mem8[p1]
            c2 = mem8[p2]
            if c1 ~= c2 then
                r0 = 0
                ret
            end
            p1 += 1
            p2 += 1
            l1 -= 1
        end
        r0 = 1
        ret
    end

// fdt_commit_uart(arg0=u_kind, arg1=u_base, arg2=is_stdout, arg3=pass)
// Commits a pending non-disabled UART candidate (called on both FDT_BEGIN_NODE and FDT_END_NODE).
align 4
contract fdt_commit_uart
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   none
    clobbers  abi.arg4, abi.arg5, abi.t0, flags
    stack_max 0
    stack_net 0
end
fdt_commit_uart:
    do
        let ukind @ abi.arg0, ubase @ abi.arg1, is_so @ abi.arg2, pass @ abi.arg3
        let p1 @ abi.arg4, p2 @ abi.arg5, t0 @ abi.t0
        if ukind == 0 then
            ret
        end
        if ubase == 0 then
            ret
        end
        if is_so ~= 0 then
            addr @p1, fdt_stdout_uart_kind
            mem64[p1] = ukind
            addr @p1, fdt_stdout_uart_base
            mem64[p1] = ubase
        elseif pass == 0 then
            addr @p1, fdt_fb_uart_base
            t0 = mem64[p1]
            if t0 == 0 then
                addr @p2, fdt_fb_uart_kind
                mem64[p2] = ukind
                mem64[p1] = ubase
            end
        end
        ret
    end

// fdt_walk(arg0=dtb_pa, arg1=mmap_arr, arg2=pass_mode) -> ret0=mmap_cnt (pass 0) or 1/0 (pass 1/2)
// pass_mode: 0 = main pass (memory, chosen, psci, fallback UART, inline stdout-path UART)
//            1 = resolve alias in /aliases/<stdout_buf> -> stdout_buf
//            2 = match resolved stdout_buf path to extract stdout UART
align 4
fdt_walk:
    do
        let in_dtb @ abi.arg0, in_mmap @ abi.arg1, in_pass @ abi.arg2
        let cur @ abi.s0, send @ abi.s1, sbase @ abi.s2, strend @ abi.s3, depth @ abi.s4
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let a4 @ abi.arg4, a5 @ abi.arg5, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(dtb: u64, mmap: u64, pass: u64, mcnt: u64, node_role: u64, plen: u64, pname: u64, pval: u64, u_kind: u64, u_base: u64, u_dis: u64, is_stdout: u64, psci_hit: u64, str_sz: u64, tmp_sz: u64), align 16
            mem64[stack + frame.dtb] = in_dtb
            mem64[stack + frame.mmap] = in_mmap
            mem64[stack + frame.pass] = in_pass
            t0 = 0
            mem64[stack + frame.mcnt] = t0
            mem64[stack + frame.node_role] = t0
            mem64[stack + frame.u_kind] = t0
            mem64[stack + frame.u_base] = t0
            mem64[stack + frame.u_dis] = t0
            mem64[stack + frame.is_stdout] = t0
            mem64[stack + frame.psci_hit] = t0

            if in_dtb == 0 then
                goto .fail
            end
            invoke fdt_be32
            movi @t0, 0xd00dfeed
            if r0 ~= t0 then
                goto .fail
            end

            // Validate header offsets & sizes against totalsize (no wraparound)
            a0 = mem64[stack + frame.dtb]
            a0 += 4
            invoke fdt_be32
            t1 := r0                            // t1 = totalsize
            if t1 <u 40 then
                goto .fail
            end
            a1 = mem64[stack + frame.dtb]
            t0 = a1
            t0 += t1
            if t0 <u a1 then
                goto .fail
            end
            a0 = mem64[stack + frame.pass]
            if a0 == 0 then
                addr @a1, boot_info
                mem64[a1 + bi.RubyBootInfo.dtb_size] = t1
            end
            mem64[stack + frame.tmp_sz] = t1    // preserve totalsize across calls

            // off_dt_struct (+8) & size_dt_struct (+36)
            a0 = mem64[stack + frame.dtb]
            a0 += 8
            invoke fdt_be32
            cur := r0                           // off_dt_struct
            a0 = mem64[stack + frame.dtb]
            a0 += 36
            invoke fdt_be32
            send := r0                          // size_dt_struct
            if cur <u 40 then
                goto .fail
            end
            t0 = cur
            t0 &= 3
            if t0 ~= 0 then
                goto .fail
            end
            t0 = cur
            t0 += send
            if t0 <u cur then
                goto .fail
            end
            t1 = mem64[stack + frame.tmp_sz]
            if t0 >u t1 then
                goto .fail
            end
            a1 = mem64[stack + frame.dtb]
            cur += a1
            send += cur

            // off_dt_strings (+12) & size_dt_strings (+32)
            a0 = mem64[stack + frame.dtb]
            a0 += 12
            invoke fdt_be32
            sbase := r0                         // off_dt_strings
            a0 = mem64[stack + frame.dtb]
            a0 += 32
            invoke fdt_be32
            strend := r0                        // size_dt_strings
            mem64[stack + frame.str_sz] = strend
            if sbase <u 40 then
                goto .fail
            end
            t0 = sbase
            t0 += strend
            if t0 <u sbase then
                goto .fail
            end
            t1 = mem64[stack + frame.tmp_sz]
            if t0 >u t1 then
                goto .fail
            end
            a1 = mem64[stack + frame.dtb]
            sbase += a1
            strend += sbase

            // Initialize default #address-cells = 2, #size-cells = 2
            addr @a0, fdt_acells
            addr @a1, fdt_scells
            t0 = 2
            mem8[a0 + 0] = t0
            mem8[a0 + 1] = t0
            mem8[a1 + 0] = t0
            mem8[a1 + 1] = t0
            depth = 0

            while cur <u send do
                t0 = cur
                t0 += 4
                if t0 >u send then
                    goto .fail
                end
                a0 := cur
                invoke fdt_be32
                cur += 4

                if r0 == FDT_END then
                    goto .walk_done
                end
                if r0 == FDT_NOP then
                    continue
                end
                if r0 == FDT_END_NODE then
                    if depth == 0 then
                        goto .fail
                    end
                    // Commit UART candidate if this node had compatible + reg and was not disabled
                    t0 = mem64[stack + frame.u_dis]
                    if t0 == 0 then
                        a0 = mem64[stack + frame.u_kind]
                        a1 = mem64[stack + frame.u_base]
                        a2 = mem64[stack + frame.is_stdout]
                        a3 = mem64[stack + frame.pass]
                        invoke fdt_commit_uart
                    end
                    t0 = 0
                    mem64[stack + frame.u_kind] = t0
                    mem64[stack + frame.u_base] = t0
                    mem64[stack + frame.u_dis] = t0
                    mem64[stack + frame.is_stdout] = t0
                    mem64[stack + frame.psci_hit] = t0
                    depth -= 1
                    if depth <=u 1 then
                        mem64[stack + frame.node_role] = t0
                    end
                    continue
                end

                if r0 == FDT_BEGIN_NODE then
                    // Commit any pending parent UART candidate before entering a child node
                    t0 = mem64[stack + frame.u_dis]
                    if t0 == 0 then
                        a0 = mem64[stack + frame.u_kind]
                        a1 = mem64[stack + frame.u_base]
                        a2 = mem64[stack + frame.is_stdout]
                        a3 = mem64[stack + frame.pass]
                        invoke fdt_commit_uart
                    end
                    t0 = 0
                    mem64[stack + frame.u_kind] = t0
                    mem64[stack + frame.u_base] = t0
                    mem64[stack + frame.u_dis] = t0
                    mem64[stack + frame.is_stdout] = t0
                    mem64[stack + frame.psci_hit] = t0

                    // Locate NUL terminator of node name within [cur, send)
                    a1 := cur                   // name_start
                    a2 := cur
                    while a2 <u send do
                        t0 = mem8[a2]
                        a2 += 1
                        if t0 == 0 then
                            goto .name_ok
                        end
                    end
                    goto .fail
                .name_ok:
                    // Advance cur to 4-byte aligned token boundary after NUL
                    cur = a2
                    cur += 3
                    t0 = ~3
                    cur &= t0
                    if cur >u send then
                        goto .fail
                    end
                    depth += 1
                    // Inherit parent #address-cells/#size-cells
                    if depth >=u 2 then
                        if depth <u FDT_MAX_DEPTH then
                            a3 = depth
                            a3 -= 1
                            addr @a4, fdt_acells
                            t0 = mem8[a4 + a3]
                            mem8[a4 + depth] = t0
                            addr @a4, fdt_scells
                            t0 = mem8[a4 + a3]
                            mem8[a4 + depth] = t0
                        end
                    end

                    // Update current full path buffer for depth 1..FDT_MAX_DEPTH-1
                    if depth == 1 then
                        t0 = 0
                        addr @a3, fdt_path_lens
                        mem16[a3 + 2] = t0
                    elseif depth <u FDT_MAX_DEPTH then
                        addr @a3, fdt_path_lens
                        a4 = depth
                        a4 -= 1
                        a4 <<= 1
                        a4 = mem16[a3 + a4]     // parent path len
                        addr @a5, fdt_path_buf
                        if a4 <u (FDT_PATH_CAP - 1) then
                            t0 = '/'
                            mem8[a5 + a4] = t0
                            a4 += 1
                        end
                        a0 := a1                // copy node name bytes
                        while a0 <u a2 do
                            t0 = mem8[a0]
                            if t0 == 0 then
                                break
                            end
                            if a4 <u (FDT_PATH_CAP - 1) then
                                mem8[a5 + a4] = t0
                                a4 += 1
                            end
                            a0 += 1
                        end
                        t0 = 0
                        mem8[a5 + a4] = t0
                        a0 = depth
                        a0 <<= 1
                        mem16[a3 + a0] = a4

                        // Check if current full path matches captured stdout-path
                        addr @a0, fdt_stdout_len
                        a3 = mem64[a0]
                        if a3 ~= 0 then
                            addr @a0, fdt_path_buf
                            a1 := a4
                            addr @a2, fdt_stdout_buf
                            invoke fdt_path_eq
                            mem64[stack + frame.is_stdout] = r0
                        end
                    end

                    // Classify depth-2 well-known nodes (role: 1=memory, 2=chosen, 3=psci, 4=aliases)
                    if depth == 2 then
                        t0 = 0
                        mem64[stack + frame.node_role] = t0
                        addr @a0, fdt_path_buf
                        a0 += 1
                        addr @a1, fdt_path_buf
                        a1 += FDT_PATH_CAP
                        addr @a2, str_memory
                        invoke fdt_node_eq
                        if r0 ~= 0 then
                            t0 = 1
                            mem64[stack + frame.node_role] = t0
                            continue
                        end
                        addr @a0, fdt_path_buf
                        a0 += 1
                        addr @a1, fdt_path_buf
                        a1 += FDT_PATH_CAP
                        addr @a2, str_chosen
                        invoke fdt_cstr_eq
                        if r0 ~= 0 then
                            t0 = 2
                            mem64[stack + frame.node_role] = t0
                            continue
                        end
                        addr @a0, fdt_path_buf
                        a0 += 1
                        addr @a1, fdt_path_buf
                        a1 += FDT_PATH_CAP
                        addr @a2, str_psci
                        invoke fdt_node_eq
                        if r0 ~= 0 then
                            t0 = 3
                            mem64[stack + frame.node_role] = t0
                            t0 = 1
                            mem64[stack + frame.psci_hit] = t0
                            continue
                        end
                        addr @a0, fdt_path_buf
                        a0 += 1
                        addr @a1, fdt_path_buf
                        a1 += FDT_PATH_CAP
                        addr @a2, str_aliases
                        invoke fdt_cstr_eq
                        if r0 ~= 0 then
                            t0 = 4
                            mem64[stack + frame.node_role] = t0
                        end
                    end
                    continue
                end

                if r0 ~= FDT_PROP then
                    goto .fail
                end

                // Parse FDT_PROP: [u32 len][u32 nameoff][u8 val[len]] (4-byte aligned)
                t0 = cur
                t0 += 8
                if t0 >u send then
                    goto .fail
                end
                a0 := cur
                invoke fdt_be32
                mem64[stack + frame.plen] = r0
                a0 = cur
                a0 += 4
                invoke fdt_be32
                t0 = mem64[stack + frame.str_sz]
                if r0 >=u t0 then
                    goto .fail
                end
                t1 = sbase
                t1 += r0
                mem64[stack + frame.pname] = t1
                cur += 8
                mem64[stack + frame.pval] = cur
                t0 = mem64[stack + frame.plen]
                t1 = t0
                t1 += 3
                if t1 <u t0 then
                    goto .fail
                end
                a0 = ~3
                t1 &= a0
                a0 = cur
                a0 += t1
                if a0 <u cur then
                    goto .fail
                end
                if a0 >u send then
                    goto .fail
                end
                cur := a0

                // Track #address-cells and #size-cells at current depth (root & bus nodes)
                if depth >=u 1 then
                    if depth <u FDT_MAX_DEPTH then
                        a0 = mem64[stack + frame.plen]
                        if a0 == 4 then
                            a0 = mem64[stack + frame.pname]
                            a1 := strend
                            addr @a2, str_addr_cells
                            invoke fdt_cstr_eq
                            if r0 ~= 0 then
                                a0 = mem64[stack + frame.pval]
                                invoke fdt_be32
                                if r0 >=u 1 then
                                    if r0 <=u 2 then
                                        addr @a1, fdt_acells
                                        mem8[a1 + depth] = r0
                                    end
                                end
                                continue
                            end
                            a0 = mem64[stack + frame.pname]
                            a1 := strend
                            addr @a2, str_size_cells
                            invoke fdt_cstr_eq
                            if r0 ~= 0 then
                                a0 = mem64[stack + frame.pval]
                                invoke fdt_be32
                                if r0 >=u 1 then
                                    if r0 <=u 2 then
                                        addr @a1, fdt_scells
                                        mem8[a1 + depth] = r0
                                    end
                                end
                                continue
                            end
                        end
                    end
                end

                // Pass 1: resolve alias property in /aliases matching fdt_stdout_buf
                a0 = mem64[stack + frame.pass]
                if a0 == 1 then
                    t0 = mem64[stack + frame.node_role]
                    if depth == 2 then
                        if t0 == 4 then
                            a0 = mem64[stack + frame.pname]
                            a1 := strend
                            addr @a2, fdt_stdout_buf
                            invoke fdt_cstr_eq
                            if r0 ~= 0 then
                                a0 = mem64[stack + frame.pval]
                                a1 = mem64[stack + frame.plen]
                                addr @a2, fdt_stdout_buf
                                a3 = 0
                                while a3 <u a1 do
                                    if a3 >=u (FDT_PATH_CAP - 1) then
                                        break
                                    end
                                    t0 = mem8[a0 + a3]
                                    if t0 == 0 then
                                        break
                                    end
                                    mem8[a2 + a3] = t0
                                    a3 += 1
                                end
                                t0 = 0
                                mem8[a2 + a3] = t0
                                addr @a4, fdt_stdout_len
                                mem64[a4] = a3
                                r0 = 1
                                goto .done
                            end
                        end
                    end
                    continue
                end

                // Pass 0-only: /memory, /chosen, /psci
                if a0 == 0 then
                    t0 = mem64[stack + frame.node_role]
                    if depth == 2 then
                        // /memory -> reg
                        if t0 == 1 then
                            a0 = mem64[stack + frame.pname]
                            a1 := strend
                            addr @a2, str_reg
                            invoke fdt_cstr_eq
                            if r0 ~= 0 then
                                addr @a3, fdt_acells
                                a4 = mem8[a3 + 1]   // root #address-cells
                                addr @a3, fdt_scells
                                a5 = mem8[a3 + 1]   // root #size-cells
                                t0 = a4
                                t0 += a5
                                t0 <<= 2            // entry_bytes = (ac + sc) * 4
                                a2 = mem64[stack + frame.pval]
                                a3 = mem64[stack + frame.plen]
                                while a3 >=u t0 do
                                    t1 = mem64[stack + frame.mcnt]
                                    if t1 >=u BOOT_MMAP_CAP then
                                        break
                                    end
                                    // Read base (ac cells) & size (sc cells)
                                    a0 := a2
                                    a1 := a4
                                    invoke fdt_read_cells
                                    mem64[stack + frame.u_base] = r0    // scratch base
                                    t1 = a4
                                    t1 <<= 2
                                    a2 += t1
                                    a0 := a2
                                    a1 := a5
                                    invoke fdt_read_cells               // r0 = size
                                    mem64[stack + frame.tmp_sz] = r0
                                    t1 = a5
                                    t1 <<= 2
                                    a2 += t1
                                    a3 -= t0
                                    a0 = mem64[stack + frame.mcnt]
                                    t1 = bi.RubyMemRegion.SIZE
                                    a0 *= t1
                                    t1 = mem64[stack + frame.mmap]
                                    a0 += t1
                                    t1 = mem64[stack + frame.u_base]
                                    mem64[a0 + bi.RubyMemRegion.base] = t1
                                    t1 = mem64[stack + frame.tmp_sz]
                                    mem64[a0 + bi.RubyMemRegion.len] = t1
                                    t1 = bi.MEM_REGION_USABLE
                                    mem32[a0 + bi.RubyMemRegion.kind] = t1:32
                                    t1 = 0
                                    mem32[a0 + bi.RubyMemRegion.flags] = t1:32
                                    t1 = mem64[stack + frame.mcnt]
                                    t1 += 1
                                    mem64[stack + frame.mcnt] = t1
                                end
                                t0 = 0
                                mem64[stack + frame.u_base] = t0
                                continue
                            end
                        end

                        // /chosen -> bootargs, linux,initrd-start, linux,initrd-end, stdout-path
                        if t0 == 2 then
                            a0 = mem64[stack + frame.pname]
                            a1 := strend
                            addr @a2, str_bootargs
                            invoke fdt_cstr_eq
                            if r0 ~= 0 then
                                a0 = mem64[stack + frame.pval]
                                a1 = mem64[stack + frame.plen]
                                addr @a2, boot_cmdline
                                a3 = 0
                                while a3 <u a1 do
                                    if a3 >=u 2047 then
                                        break
                                    end
                                    t0 = mem8[a0 + a3]
                                    mem8[a2 + a3] = t0
                                    if t0 == 0 then
                                        break
                                    end
                                    a3 += 1
                                end
                                t0 = 0
                                mem8[a2 + a3] = t0
                                if a3 ~= 0 then
                                    addr @a4, boot_info
                                    mem64[a4 + bi.RubyBootInfo.cmdline_phys] = a2
                                    mem64[a4 + bi.RubyBootInfo.cmdline_len] = a3
                                end
                                continue
                            end
                            a0 = mem64[stack + frame.pname]
                            a1 := strend
                            addr @a2, str_initrd_start
                            invoke fdt_cstr_eq
                            if r0 ~= 0 then
                                a1 = mem64[stack + frame.plen]
                                if a1 == 4 then
                                    a0 = mem64[stack + frame.pval]
                                    invoke fdt_be32
                                    addr @a2, boot_info
                                    mem64[a2 + bi.RubyBootInfo.initrd_phys] = r0
                                elseif a1 == 8 then
                                    a0 = mem64[stack + frame.pval]
                                    invoke fdt_be64
                                    addr @a2, boot_info
                                    mem64[a2 + bi.RubyBootInfo.initrd_phys] = r0
                                end
                                continue
                            end
                            a0 = mem64[stack + frame.pname]
                            a1 := strend
                            addr @a2, str_initrd_end
                            invoke fdt_cstr_eq
                            if r0 ~= 0 then
                                a1 = mem64[stack + frame.plen]
                                if a1 == 4 then
                                    a0 = mem64[stack + frame.pval]
                                    invoke fdt_be32
                                    addr @a2, boot_info
                                    mem64[a2 + bi.RubyBootInfo.initrd_size] = r0
                                elseif a1 == 8 then
                                    a0 = mem64[stack + frame.pval]
                                    invoke fdt_be64
                                    addr @a2, boot_info
                                    mem64[a2 + bi.RubyBootInfo.initrd_size] = r0
                                end
                                continue
                            end
                            a0 = mem64[stack + frame.pname]
                            a1 := strend
                            addr @a2, str_stdout_path
                            invoke fdt_cstr_eq
                            if r0 ~= 0 then
                                a0 = mem64[stack + frame.pval]
                                a1 = mem64[stack + frame.plen]
                                addr @a2, fdt_stdout_buf
                                a3 = 0
                                while a3 <u a1 do
                                    if a3 >=u (FDT_PATH_CAP - 1) then
                                        break
                                    end
                                    t0 = mem8[a0 + a3]
                                    if t0 == 0 then
                                        break
                                    end
                                    if t0 == ':' then
                                        break
                                    end
                                    mem8[a2 + a3] = t0
                                    a3 += 1
                                end
                                t0 = 0
                                mem8[a2 + a3] = t0
                                addr @a4, fdt_stdout_len
                                mem64[a4] = a3
                                continue
                            end
                        end
                    end
                end

                // Check UART & PSCI properties on any node at depth >= 2 (Pass 0 and Pass 2)
                if depth >=u 2 then
                    a0 = mem64[stack + frame.pname]
                    a1 := strend
                    addr @a2, str_compatible
                    invoke fdt_cstr_eq
                    if r0 ~= 0 then
                        a0 = mem64[stack + frame.pval]
                        a1 = mem64[stack + frame.plen]
                        addr @a2, str_pl011
                        invoke fdt_strlist_has
                        if r0 ~= 0 then
                            t0 = bi.UART_KIND_PL011
                            mem64[stack + frame.u_kind] = t0
                            continue
                        end
                        a0 = mem64[stack + frame.pval]
                        a1 = mem64[stack + frame.plen]
                        addr @a2, str_ns16550a
                        invoke fdt_strlist_has
                        if r0 ~= 0 then
                            t0 = bi.UART_KIND_NS16550_MMIO
                            mem64[stack + frame.u_kind] = t0
                            continue
                        end
                        a0 = mem64[stack + frame.pval]
                        a1 = mem64[stack + frame.plen]
                        addr @a2, str_ns16550
                        invoke fdt_strlist_has
                        if r0 ~= 0 then
                            t0 = bi.UART_KIND_NS16550_MMIO
                            mem64[stack + frame.u_kind] = t0
                            continue
                        end
                        a0 = mem64[stack + frame.pass]
                        if a0 == 0 then
                            a0 = mem64[stack + frame.pval]
                            a1 = mem64[stack + frame.plen]
                            addr @a2, str_psci_compat
                            invoke fdt_strlist_has
                            if r0 ~= 0 then
                                t0 = 1
                                mem64[stack + frame.psci_hit] = t0
                            end
                        end
                        continue
                    end

                    // /psci method ("hvc" vs "smc")
                    a0 = mem64[stack + frame.pass]
                    if a0 == 0 then
                        t0 = mem64[stack + frame.psci_hit]
                        if t0 ~= 0 then
                            a0 = mem64[stack + frame.pname]
                            a1 := strend
                            addr @a2, str_method
                            invoke fdt_cstr_eq
                            if r0 ~= 0 then
                                a0 = mem64[stack + frame.pval]
                                a1 = a0
                                t0 = mem64[stack + frame.plen]
                                a1 += t0
                                addr @a2, str_hvc
                                invoke fdt_cstr_eq
                                if r0 ~= 0 then
                                    addr @a3, boot_info
                                    t0 = mem64[a3 + bi.RubyBootInfo.flags]
                                    t0 |= bi.BOOT_FLAG_PSCI_HVC
                                    mem64[a3 + bi.RubyBootInfo.flags] = t0
                                    continue
                                end
                                a0 = mem64[stack + frame.pval]
                                a1 = a0
                                t0 = mem64[stack + frame.plen]
                                a1 += t0
                                addr @a2, str_smc
                                invoke fdt_cstr_eq
                                if r0 ~= 0 then
                                    addr @a3, boot_info
                                    t0 = mem64[a3 + bi.RubyBootInfo.flags]
                                    t1 = ~bi.BOOT_FLAG_PSCI_HVC
                                    t0 &= t1
                                    mem64[a3 + bi.RubyBootInfo.flags] = t0
                                end
                                continue
                            end
                        end
                    end

                    // status = "disabled" skips disabled UART nodes
                    a0 = mem64[stack + frame.pname]
                    a1 := strend
                    addr @a2, str_status
                    invoke fdt_cstr_eq
                    if r0 ~= 0 then
                        a0 = mem64[stack + frame.pval]
                        a1 = a0
                        t0 = mem64[stack + frame.plen]
                        a1 += t0
                        addr @a2, str_disabled
                        invoke fdt_cstr_eq
                        if r0 ~= 0 then
                            t0 = 1
                            mem64[stack + frame.u_dis] = t0
                        end
                        continue
                    end

                    // reg base address for potential UART node (uses parent's #address-cells)
                    a0 = mem64[stack + frame.pname]
                    a1 := strend
                    addr @a2, str_reg
                    invoke fdt_cstr_eq
                    if r0 ~= 0 then
                        a3 = depth
                        a3 -= 1
                        if a3 >=u FDT_MAX_DEPTH then
                            a3 = 1
                        end
                        addr @a4, fdt_acells
                        a1 = mem8[a4 + a3]
                        t0 = a1
                        t0 <<= 2
                        a2 = mem64[stack + frame.plen]
                        if a2 >=u t0 then
                            a0 = mem64[stack + frame.pval]
                            invoke fdt_read_cells
                            mem64[stack + frame.u_base] = r0
                        end
                    end
                end
            end

        .walk_done:
            a0 = mem64[stack + frame.pass]
            if a0 == 0 then
                r0 = mem64[stack + frame.mcnt]
            else
                r0 = 0
            end
            goto .done
        .fail:
            r0 = 0
        .done:
        end
        ret
    end

// fdt_scan(arg0=dtb_pa, arg1=mmap_arr) -> ret0=mmap_cnt (0 on error)
align 4
fdt_scan:
    do
        let in_dtb @ abi.arg0, in_mmap @ abi.arg1
        let dtb @ abi.s0, mcnt @ abi.s1
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0

        frame save abi.lr, abi.s0, abi.s1, align 16
            dtb = in_dtb
            a2 = 0
            invoke fdt_walk
            mcnt := r0
            if mcnt == 0 then
                r0 = 0
                goto .done
            end

            // Resolve /chosen/stdout-path if it was discovered after the UART node or via /aliases
            addr @a0, fdt_stdout_len
            t0 = mem64[a0]
            if t0 ~= 0 then
                addr @a1, fdt_stdout_uart_base
                t0 = mem64[a1]
                if t0 == 0 then
                    addr @a2, fdt_stdout_buf
                    t0 = mem8[a2]
                    if t0 ~= '/' then
                        a0 := dtb
                        a1 = 0
                        a2 = 1
                        invoke fdt_walk
                    end
                    addr @a2, fdt_stdout_buf
                    t0 = mem8[a2]
                    if t0 == '/' then
                        a0 := dtb
                        a1 = 0
                        a2 = 2
                        invoke fdt_walk
                    end
                end
            end

            // Commit discovered UART (prefer stdout-path match over first compatible fallback)
            addr @a0, fdt_stdout_uart_base
            a1 = mem64[a0]
            if a1 ~= 0 then
                addr @a2, fdt_stdout_uart_kind
                a2 = mem64[a2]
            else
                addr @a0, fdt_fb_uart_base
                a1 = mem64[a0]
                addr @a2, fdt_fb_uart_kind
                a2 = mem64[a2]
            end
            if a1 ~= 0 then
                if a2 ~= 0 then
                    addr @a0, boot_info
                    mem64[a0 + bi.RubyBootInfo.uart_addr] = a1
                    mem32[a0 + bi.RubyBootInfo.uart_kind] = a2:32
                    t0 = mem64[a0 + bi.RubyBootInfo.flags]
                    t0 |= bi.BOOT_FLAG_UART_MMIO
                    mem64[a0 + bi.RubyBootInfo.flags] = t0
                end
            end

            // Finalize initrd_size = initrd_end - initrd_start
            addr @a0, boot_info
            a1 = mem64[a0 + bi.RubyBootInfo.initrd_phys]
            a2 = mem64[a0 + bi.RubyBootInfo.initrd_size]
            if a1 ~= 0 then
                if a2 >u a1 then
                    a2 -= a1
                    mem64[a0 + bi.RubyBootInfo.initrd_size] = a2
                    goto .ird_done
                end
            end
            t0 = 0
            mem64[a0 + bi.RubyBootInfo.initrd_phys] = t0
            mem64[a0 + bi.RubyBootInfo.initrd_size] = t0
        .ird_done:
            r0 := mcnt
        .done:
        end
        ret
    end

// fdt_carve_rsvmap(arg0=dtb_pa, arg1=mmap_arr, arg2=cnt) -> ret0=new_cnt
// Parses FDT memory reservation block (BE64 (addr, size) pairs terminated by (0, 0))
// and carves each reserved range as MEM_REGION_RESERVED.
align 4
fdt_carve_rsvmap:
    do
        let in_dtb @ abi.arg0, in_mmap @ abi.arg1, in_cnt @ abi.arg2
        let cur @ abi.s0, endp @ abi.s1, mmap @ abi.s2, cnt @ abi.s3
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let a4 @ abi.arg4, a5 @ abi.arg5, r0 @ abi.ret0, t0 @ abi.t0

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(dtb: u64, r_addr: u64), align 16
            mem64[stack + frame.dtb] = in_dtb
            mmap = in_mmap
            cnt = in_cnt
            a0 = mem64[stack + frame.dtb]
            a0 += 4
            invoke fdt_be32
            endp := r0                          // totalsize
            a0 = mem64[stack + frame.dtb]
            a0 += 16
            invoke fdt_be32
            cur := r0                           // off_mem_rsvmap
            if cur <u 40 then
                goto .done
            end
            t0 = cur
            t0 &= 7
            if t0 ~= 0 then
                goto .done
            end
            if cur >=u endp then
                goto .done
            end
            t0 = mem64[stack + frame.dtb]
            cur += t0
            endp += t0
            while cur <u endp do
                t0 = cur
                t0 += 16
                if t0 <u cur then
                    break
                end
                if t0 >u endp then
                    break
                end
                a0 := cur
                invoke fdt_be64
                mem64[stack + frame.r_addr] = r0
                a0 = cur
                a0 += 8
                invoke fdt_be64                 // r0 = r_size
                a4 := r0
                t0 = mem64[stack + frame.r_addr]
                if t0 == 0 then
                    if a4 == 0 then
                        break
                    end
                end
                if a4 ~= 0 then
                    a0 := mmap
                    a1 := cnt
                    a2 = BOOT_MMAP_CAP
                    a3 := t0
                    a5 = bi.MEM_REGION_RESERVED
                    invoke gl.mmap_carve
                    cnt := r0
                end
                cur += 16
            end
        .done:
            r0 := cnt
        end
        ret
    end

// ---- Main AArch64 Loader ----
align 4
a64_main:
    do
        let in_dtb @ abi.arg0
        let dtb @ abi.s0, cnt @ abi.s1, kphys @ abi.s2, ttbr0 @ abi.s3, ttbr1 @ abi.s4
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let a4 @ abi.arg4, a5 @ abi.arg5, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ksize: u64, entry_va: u64), align 16
            dtb = in_dtb
            addr.near @a0, pt_pool_desc
            addr.near @a1, pt_pool
            mem64[a0 + bpt.PtPool.cur] = a1
            addr @a1, pt_pool_end
            mem64[a0 + bpt.PtPool.endp] = a1

            addr.near @a0, boot_info
            t0 = bi.BOOT_FLAG_DTB
            mem64[a0 + bi.RubyBootInfo.flags] = t0
            t0 = 0
            mem64[a0 + bi.RubyBootInfo.uart_addr] = t0
            t0 = bi.UART_KIND_NONE
            mem32[a0 + bi.RubyBootInfo.uart_kind] = t0:32
            mem64[a0 + bi.RubyBootInfo.dtb_phys] = dtb

            a0 := dtb
            addr.near @a1, boot_mmap
            invoke fdt_scan
            if r0 == 0 then
                goto .fail
            end
            a1 := r0
            addr.near @a0, boot_mmap
            invoke gl.mmap_normalize
            cnt := r0

            // Carve FDT memory reservation block entries as MEM_REGION_RESERVED
            a0 := dtb
            addr.near @a1, boot_mmap
            a2 := cnt
            invoke fdt_carve_rsvmap
            cnt := r0

            // Carve shim+BSS, DTB, and optional initrd -> BOOT_RECLAIM
            addr.near @a0, boot_mmap
            a1 := cnt
            a2 = BOOT_MMAP_CAP
            addr.near @a3, img_start
            addr @a4, img_mem_end
            a4 -= a3
            a5 = bi.MEM_REGION_BOOT_RECLAIM
            invoke gl.mmap_carve
            cnt := r0

            addr.near @a0, boot_mmap
            a1 := cnt
            a2 = BOOT_MMAP_CAP
            a3 := dtb
            addr.near @a4, boot_info
            a4 = mem64[a4 + bi.RubyBootInfo.dtb_size]
            a5 = bi.MEM_REGION_BOOT_RECLAIM
            invoke gl.mmap_carve
            cnt := r0

            addr.near @a5, boot_info
            a3 = mem64[a5 + bi.RubyBootInfo.initrd_phys]
            a4 = mem64[a5 + bi.RubyBootInfo.initrd_size]
            if a4 ~= 0 then
                addr.near @a0, boot_mmap
                a1 := cnt
                a2 = BOOT_MMAP_CAP
                a5 = bi.MEM_REGION_BOOT_RECLAIM
                invoke gl.mmap_carve
                cnt := r0
            end

            // Validate & load embedded EXE1 kernel, carve KERNEL_IMAGE
            addr.near @a0, embedded_kernel_gex
            movi @a1, embedded_kernel_gex_end - embedded_kernel_gex
            addr.near @a2, boot_mmap
            a3 := cnt
            addr.near @a4, gex_info
            addr @a5, img_mem_end
            a5 += typ.PAGE_OFFSET_MASK
            movi @t0, typ.PAGE_MASK
            a5 &= t0
            invoke gl.gex_load_kernel
            if r0 == 0 then
                goto .fail
            end
            cnt := r0
            kphys := r1
            addr.near @a0, gex_info
            a1 = mem64[a0 + sgex.ExeInfo.image_span]
            mem64[stack + frame.ksize] = a1
            a1 = mem64[a0 + sgex.ExeInfo.image_base]
            t0 = mem64[a0 + sgex.ExeInfo.entry_rva]
            a1 += t0
            mem64[stack + frame.entry_va] = a1

            // Build TTBR1 (HHDM + W^X kernel + optional Device UART) & TTBR0 (1-page trampoline)
            addr.near @a0, pt_pool_desc
            addr.near @a1, boot_mmap
            a2 := cnt
            addr.near @a3, embedded_kernel_gex
            a4 := kphys
            addr.near @a5, handoff_trampoline_page
            invoke bpt.pt_build_boot_tables
            if r0 == 0 then
                goto .fail
            end
            ttbr1 := r0
            ttbr0 := r1

            // Map early UART fixmap only if a real MMIO UART was discovered from FDT
            addr.near @a3, boot_info
            t0 = mem64[a3 + bi.RubyBootInfo.flags]
            t0 &= bi.BOOT_FLAG_UART_MMIO
            if t0 ~= 0 then
                a3 = mem64[a3 + bi.RubyBootInfo.uart_addr]
                if a3 ~= 0 then
                    addr.near @a0, pt_pool_desc
                    a1 := ttbr1
                    movi @a2, typ.RUBY_EARLY_UART_VA
                    movi @t0, typ.PAGE_MASK
                    a3 &= t0
                    a4 = typ.PAGE_SIZE
                    movi @a5, bpt.PT_DEV_LEAF
                    invoke bpt.pt_map_range
                    if r0 ~= 0 then
                        goto .fail
                    end
                end
            end

            addr.near @a0, boot_info
            a1 := kphys
            a2 = mem64[stack + frame.ksize]
            addr.near @a3, boot_mmap
            a4 := cnt
            invoke bpt.boot_finalize_info

            addr.near @a0, boot_info
            movi @t0, typ.RUBY_HHDM_BASE
            a1 = a0
            a1 += t0
            addr.near @a2, boot_mmap
            a3 = BOOT_INJECT_FAULT
            invoke bpt.boot_inject_fault
            // Preserve boot_va in cnt (s1, no longer needed) while cleaning D-cache to PoC
            cnt := r0
            if_arch aarch64
                mrs x10, cntfrq_el0
                adrp x11, boot_info
                add x11, x11, (boot_info & 0xfff)
                str x10, [x11, bi.RubyBootInfo.timer_freq_hz]
                mrs x10, mpidr_el1
                and w10, w10, 0x00ffffff
                str w10, [x11, bi.RubyBootInfo.bsp_hw_id]
            elseif_arch x86
            end

            // Clean kernel image, allocated page tables, boot metadata, and trampoline to PoC
            a0 := kphys
            a1 = mem64[stack + frame.ksize]
            invoke a64_dcache_clean_poc

            addr @a0, pt_pool
            addr @a1, pt_pool_desc
            a1 = mem64[a1 + bpt.PtPool.cur]
            a1 -= a0
            invoke a64_dcache_clean_poc

            addr @a0, boot_info
            addr @a1, pt_pool
            a1 -= a0
            invoke a64_dcache_clean_poc

            addr @a0, handoff_trampoline_page
            a1 = typ.PAGE_SIZE
            invoke a64_dcache_clean_poc

            a0 := cnt
            movi @t0, typ.RUBY_HHDM_BASE
            addr @a1, high_kstack_top
            a1 += t0
            a2 = mem64[stack + frame.entry_va]
            if_arch aarch64
                movz x10, 0x44ff
                msr mair_el1, x10
                mrs x10, id_aa64mmfr0_el1
                ubfx x11, x10, 28, 4        // TGran4[31:28]: 0xF = 4 KiB unsupported
                cmp x11, 0xf
                b.eq .fail
                and x11, x10, 0xf
                cmp x11, 5
                b.ls .ips_ok
                mov x11, 5
            .ips_ok:
                lsl x11, x11, 32
                ubfx x12, x10, 4, 4
                cmp x12, 2
                b.ne .asid8
                orr x11, x11, (1 << 36)
            .asid8:
                movz x12, 0x3510
                movk x12, 0xb510, lsl 16
                orr x11, x11, x12
                msr tcr_el1, x11
                msr ttbr0_el1, @ttbr0
                msr ttbr1_el1, @ttbr1
                dsb ishst
                ic iallu
                tlbi vmalle1
                dsb nsh
                isb
                b handoff_trampoline
            elseif_arch x86
            end
        .fail:
        end
        ret
    end

align 4096
handoff_trampoline_page:
handoff_trampoline:
    movz x3, 0x1805
    movk x3, 0x30d0, lsl 16                 // SCTLR_EL1: RES1 | I | C | M
    msr sctlr_el1, x3
    isb
    mov sp, x1
    br x2
assert ($ - handoff_trampoline_page) <= 4096

align 8
emit crc.rodata
str_memory:         byte "memory", 0
str_chosen:         byte "chosen", 0
str_psci:           byte "psci", 0
str_aliases:        byte "aliases", 0
str_reg:            byte "reg", 0
str_bootargs:       byte "bootargs", 0
str_initrd_start:   byte "linux,initrd-start", 0
str_initrd_end:     byte "linux,initrd-end", 0
str_stdout_path:    byte "stdout-path", 0
str_compatible:     byte "compatible", 0
str_method:         byte "method", 0
str_hvc:            byte "hvc", 0
str_smc:            byte "smc", 0
str_status:         byte "status", 0
str_disabled:       byte "disabled", 0
str_addr_cells:     byte "#address-cells", 0
str_size_cells:     byte "#size-cells", 0
str_pl011:          byte "arm,pl011", 0
str_ns16550a:       byte "ns16550a", 0
str_ns16550:        byte "ns16550", 0
str_psci_compat:    byte "arm,psci-1.0", 0

align 4096
embedded_kernel_gex:
    incbin "ruby-arm64.exe"
embedded_kernel_gex_end:
align 8
img_file_end:

region a64_bss, nobits, align=4096
    boot_info:            reserve u8[bi.RubyBootInfo.SIZE]
    gex_info:             reserve u8[sgex.ExeInfo.SIZE]
    boot_mmap:            reserve u8[BOOT_MMAP_CAP * bi.RubyMemRegion.SIZE]
    boot_cmdline:         reserve u8[2048]
    pt_pool_desc:         reserve u8[bpt.PtPool.SIZE]
    fdt_acells:           reserve u8[FDT_MAX_DEPTH]
    fdt_scells:           reserve u8[FDT_MAX_DEPTH]
    fdt_path_lens:        reserve u16[FDT_MAX_DEPTH]
    fdt_path_buf:         reserve u8[FDT_PATH_CAP]
    fdt_stdout_buf:       reserve u8[FDT_PATH_CAP]
    align 8
    fdt_stdout_len:       reserve u64
    fdt_stdout_uart_kind: reserve u64
    fdt_stdout_uart_base: reserve u64
    fdt_fb_uart_kind:     reserve u64
    fdt_fb_uart_base:     reserve u64
    align 4096
    boot_stack:           reserve u8[16384]
    boot_stack_top:
    high_kstack:          reserve u8[16384]
    high_kstack_top:
    align 4096
    pt_pool:              reserve u8[PT_POOL_PAGES * typ.PAGE_SIZE]
    pt_pool_end:
    img_mem_end:
end
emit a64_bss
