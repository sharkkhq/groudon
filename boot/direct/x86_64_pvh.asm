// boot/direct/x86_64_pvh.asm — Fast QEMU Q35 PVH direct-boot shim
// Embeds build/ruby-x64.exe via incbin, validates & loads GEX1 via std/gex.asm,
// builds RAM-only HHDM + W^X kernel + 1-page identity trampoline via boot_pt.asm,
// populates RubyBootInfo v1, and enters higher-half kmain(rdi = hhdm + boot_pa).
// Spec: docs/spec/02-boot-and-platform.md §2.2, 11-gex-executable-format.md

import "std/abi/elf64.asm" as elf
import "std/hash/crc32c.asm" as crc
import "std/gex.asm" as sgex
import "l0/types.asm" as typ
import "l0/boot_info.asm" as bi
import "boot/common/gex_load.asm" as gl
import "boot/common/boot_pt.asm" as bpt

org 0x100000

XEN_ELFNOTE_PHYS32_ENTRY = 18
HVM_START_MAGIC          = 0x336ec578
BOOT_MMAP_CAP            = gl.BOOT_MMAP_CAP
PT_POOL_PAGES            = 256

// ---- Outer PVH ELF64 Header (1 PT_LOAD + 1 PT_NOTE) ----
ehdr:
    byte elf.ELF_MAG0, elf.ELF_MAG1, elf.ELF_MAG2, elf.ELF_MAG3
    byte elf.ELFCLASS64, elf.ELFDATA2LSB, elf.EV_CURRENT, elf.ELFOSABI_NONE
    fill 8, 0
    word elf.ET_EXEC, elf.EM_X86_64
    dword elf.EV_CURRENT
    qword pvh_entry32, phdr - ehdr, 0
    dword 0
    word elf.Elf64Ehdr.SIZE, elf.Elf64Phdr.SIZE, 2, 0, 0, 0

phdr:
    dword elf.PT_LOAD, elf.PF_R | elf.PF_W | elf.PF_X
    qword 0, ehdr, ehdr, pvh_file_end - ehdr, pvh_mem_end - ehdr, 0x1000
    dword elf.PT_NOTE, elf.PF_R
    qword pvh_note - ehdr, pvh_note, pvh_note, pvh_note_end - pvh_note, pvh_note_end - pvh_note, 4

align 4
pvh_note:
    dword 4, 4, XEN_ELFNOTE_PHYS32_ENTRY
    byte "Xen", 0
    dword pvh_entry32
pvh_note_end:

// ---- 32-bit Protected-Mode PVH Entry -> Temporary Long Mode ----
bits 32
align 16
pvh_entry32:
    cli
    cld
    mov esp, boot_stack_top
    mov esi, ebx

    mov edi, temp_pts
    xor eax, eax
    mov ecx, (pvh_mem_end - temp_pts) >> 2
    rep stosd
    assert ((pvh_mem_end - temp_pts) & 3) == 0
    mov dword [temp_pts], (temp_pts + 4096) | 3
    mov dword [temp_pts + 4096], (temp_pts + 8192) | 3
    mov dword [temp_pts + 4104], (temp_pts + 12288) | 3
    mov dword [temp_pts + 4112], (temp_pts + 16384) | 3
    mov dword [temp_pts + 4120], (temp_pts + 20480) | 3
    mov edi, temp_pts + 8192
    xor eax, eax
    mov ecx, 2048
.fill_pd:
    lea ebx, [eax + 0x83]
    mov dword [edi], ebx
    mov dword [edi + 4], 0
    add eax, 0x200000
    add edi, 8
    dec ecx
    jnz .fill_pd

    mov eax, cr4
    or eax, 0xa0                            // PAE | PGE
    mov cr4, eax
    mov eax, temp_pts
    mov cr3, eax
    mov ecx, 0x277                          // IA32_PAT: PAT0=WB(06), PAT1=WC(01), PAT2=UC(00)
    mov eax, 0x00000106
    mov edx, 0x00000106
    wrmsr
    mov ecx, 0xc0000080                     // IA32_EFER: LME | NXE
    rdmsr
    or eax, 0x900
    wrmsr
    mov eax, cr0
    or eax, 0x80010001                      // PE | WP | PG
    mov cr0, eax

    lgdt [gdt64_desc]
    jmp 0x08:pvh_entry64

// ---- 64-bit PVH Loader ----
bits 64
align 16
pvh_entry64:
    mov ax, 0x10
    mov ds, ax
    mov es, ax
    mov ss, ax
    xor eax, eax
    mov fs, ax
    mov gs, ax
    mov rsp, boot_stack_top
    mov edi, esi
    call pvh_main64
.hang:
    mov al, typ.KTEST_EXIT_FAIL
    mov dx, 0xf4
    out dx, al
    cli
    hlt
    jmp .hang

emit crc.text
emit sgex.text
emit gl.text
emit bpt.text

align 16
contract pvh_scan_rsdp_range
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, flags
    stack_max 0
    stack_net 0
end
pvh_scan_rsdp_range:
    do
        let cur @ abi.arg0, endp @ abi.arg1, sig @ abi.arg2
        let val @ abi.arg3, sum @ abi.arg4, idx @ abi.arg5
        let res @ abi.ret0, b @ abi.t0
        movi @sig, 0x2052545020445352
        while cur <u endp do
            val = cur
            val += 20
            if val <u cur then
                break
            end
            if val >u endp then
                break
            end
            val = mem64[cur]
            if val == sig then
                sum = 0
                idx = 0
                while idx <u 20 do
                    b = mem8[cur + idx]
                    sum += b
                    idx += 1
                end
                sum &= 0xff
                if sum == 0 then
                    b = mem8[cur + 15]
                    if b <u 2 then
                        res := cur
                        ret
                    end
                    // ACPI 2.0+: verify 36-byte extended checksum within range bounds
                    val = cur
                    val += 36
                    if val >u cur then
                        if val <=u endp then
                            sum = 0
                            idx = 0
                            while idx <u 36 do
                                b = mem8[cur + idx]
                                sum += b
                                idx += 1
                            end
                            sum &= 0xff
                            if sum == 0 then
                                res := cur
                                ret
                            end
                        end
                    end
                end
            end
            cur += 16
        end
        res = 0
        ret
    end

// pvh_protect_range(arg0=mmap, arg1=cnt, arg2=pa, arg3=len, arg4=kind) -> ret0=new_cnt
// Appends an outward-page-aligned protection entry (resolved by precedence in mmap_normalize).
align 16
contract pvh_protect_range
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, flags
    stack_max 0
    stack_net 0
end
pvh_protect_range:
    do
        let arr @ abi.arg0, cnt @ abi.arg1, pa @ abi.arg2, len @ abi.arg3, kind @ abi.arg4
        let endp @ abi.arg5, m @ abi.t0, res @ abi.ret0
        res := cnt
        if len == 0 then
            ret
        end
        if cnt >=u BOOT_MMAP_CAP then
            ret
        end
        endp = pa
        endp += len
        if endp <u pa then
            ret
        end
        m = endp
        endp += typ.PAGE_OFFSET_MASK
        if endp <u m then
            ret
        end
        movi @m, typ.PAGE_MASK
        pa &= m
        endp &= m
        if endp <=u pa then
            ret
        end
        endp -= pa
        m = bi.RubyMemRegion.SIZE
        cnt *= m
        arr += cnt
        mem64[arr + bi.RubyMemRegion.base] = pa
        mem64[arr + bi.RubyMemRegion.len] = endp
        mem32[arr + bi.RubyMemRegion.kind] = kind:32
        m = 0
        mem32[arr + bi.RubyMemRegion.flags] = m:32
        res += 1
        ret
    end

align 16
pvh_main64:
    do
        let in_hvm @ abi.arg0
        let hvm @ abi.s0, cnt @ abi.s1, kphys @ abi.s2, pml4 @ abi.s3, hhdm @ abi.s4
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let a4 @ abi.arg4, a5 @ abi.arg5, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ksize: u64, entry_va: u64), align 16
            hvm = in_hvm
            movi @hhdm, typ.RUBY_HHDM_BASE

            // Init PtPool
            addr.near @a0, pt_pool_desc
            addr.near @a1, pt_pool
            mem64[a0 + bpt.PtPool.cur] = a1
            addr.near @a1, pt_pool_end
            mem64[a0 + bpt.PtPool.endp] = a1

            // Validate hvm_start_info magic, version >= 1, and non-empty memmap
            a0:32 = mem32[hvm]
            movi @a1, HVM_START_MAGIC
            if a0:32 ~= a1:32 then
                goto .fail
            end
            a0:32 = mem32[hvm + 4]
            a2 = mem64[hvm + 40]
            a3:32 = mem32[hvm + 48]
            if a0:32 == 0 then
                goto .fail
            end
            if a2 == 0 then
                goto .fail
            end
            if a3:32 == 0 then
                goto .fail
            end
            if a3:32 >u BOOT_MMAP_CAP then
                a3 = BOOT_MMAP_CAP
            end

            addr.near @a4, boot_mmap
            cnt = 0
            while a3 ~= 0 do
                t0 = mem64[a2]
                t1 = mem64[a2 + 8]
                a0:32 = mem32[a2 + 16]
                a1 = bi.MEM_REGION_RESERVED
                match a0
                when 1 then
                    a1 = bi.MEM_REGION_USABLE
                when 3 then
                    a1 = bi.MEM_REGION_ACPI_RECLAIM
                when 4 then
                    a1 = bi.MEM_REGION_ACPI_NVS
                end
                mem64[a4 + bi.RubyMemRegion.base] = t0
                mem64[a4 + bi.RubyMemRegion.len] = t1
                mem32[a4 + bi.RubyMemRegion.kind] = a1:32
                a1 = 0
                mem32[a4 + bi.RubyMemRegion.flags] = a1:32
                a2 += 24
                a4 += bi.RubyMemRegion.SIZE
                cnt += 1
                a3 -= 1
            end

            addr.near @a0, boot_mmap
            a1 := cnt
            invoke gl.mmap_normalize
            cnt := r0

            // Discover RSDP early so hvm_start_info, memmap_paddr, and rsdp_paddr can be protected before kernel load
            a1 = mem64[hvm + 32]
            if a1 == 0 then
                // Fallback when QEMU pvh.bin misses RSDP (e.g. SeaBIOS 1.17 places RSDP past 0xE0800)
                movi @a0, 0x000e0000
                movi @a1, 0x00100000
                invoke pvh_scan_rsdp_range
                if r0 == 0 then
                    a0 = 0x40e
                    a0 = mem16[a0]
                    a0 <<= 4
                    if a0 >=u 0x400 then
                        a1 = a0
                        a1 += 1024
                        movi @t0, 0x000a0000
                        if a1 <=u t0 then
                            invoke pvh_scan_rsdp_range
                        end
                    end
                end
                a1 := r0
            end
            addr.near @a0, boot_info
            t0 = 0
            if a1 ~= 0 then
                t0 = bi.BOOT_FLAG_ACPI
            end
            mem64[a0 + bi.RubyBootInfo.flags] = t0
            mem64[a0 + bi.RubyBootInfo.rsdp_phys] = a1

            // Protect hvm_start_info (56 B), PVH memmap, and RSDP (36 B) without downgrading RESERVED/ACPI_NVS
            addr.near @a0, boot_mmap
            a1 := cnt
            a2 := hvm
            a3 = 56
            a4 = bi.MEM_REGION_BOOT_RECLAIM
            invoke pvh_protect_range
            cnt := r0

            addr.near @a0, boot_mmap
            a1 := cnt
            a2 = mem64[hvm + 40]
            a3:32 = mem32[hvm + 48]
            t0 = 24
            a3 *= t0
            a4 = bi.MEM_REGION_BOOT_RECLAIM
            invoke pvh_protect_range
            cnt := r0

            addr.near @t0, boot_info
            a2 = mem64[t0 + bi.RubyBootInfo.rsdp_phys]
            if a2 ~= 0 then
                addr.near @a0, boot_mmap
                a1 := cnt
                a3 = 36
                a4 = bi.MEM_REGION_ACPI_RECLAIM
                invoke pvh_protect_range
                cnt := r0
            end

            addr.near @a0, boot_mmap
            a1 := cnt
            invoke gl.mmap_normalize
            cnt := r0

            // Carve [0, 4K) -> RESERVED, shim+BSS -> BOOT_RECLAIM
            addr.near @a0, boot_mmap
            a1 := cnt
            a2 = BOOT_MMAP_CAP
            a3 = 0
            a4 = typ.PAGE_SIZE
            a5 = bi.MEM_REGION_RESERVED
            invoke gl.mmap_carve
            cnt := r0

            addr.near @a0, boot_mmap
            a1 := cnt
            a2 = BOOT_MMAP_CAP
            addr.near @a3, ehdr
            addr.near @a4, pvh_mem_end
            a4 -= a3
            a5 = bi.MEM_REGION_BOOT_RECLAIM
            invoke gl.mmap_carve
            cnt := r0

            // Carve initrd module[0] & copy bounded cmdline if present
            a0:32 = mem32[hvm + 12]
            if a0:32 ~= 0 then
                a1 = mem64[hvm + 16]
                if a1 ~= 0 then
                    a3 = mem64[a1]
                    a4 = mem64[a1 + 8]
                    if a4 ~= 0 then
                        addr.near @a0, boot_info
                        mem64[a0 + bi.RubyBootInfo.initrd_phys] = a3
                        mem64[a0 + bi.RubyBootInfo.initrd_size] = a4
                        addr.near @a0, boot_mmap
                        a1 := cnt
                        a2 = BOOT_MMAP_CAP
                        a5 = bi.MEM_REGION_BOOT_RECLAIM
                        invoke gl.mmap_carve
                        cnt := r0
                    end
                end
            end
            a0 = mem64[hvm + 24]
            if a0 ~= 0 then
                addr.near @a1, boot_cmdline
                a2 = 0
                while a2 <u 2047 do
                    t0 = mem8[a0 + a2]
                    mem8[a1 + a2] = t0
                    if t0:32 == 0 then
                        break
                    end
                    a2 += 1
                end
                if a2 ~= 0 then
                    addr.near @a3, boot_info
                    mem64[a3 + bi.RubyBootInfo.cmdline_phys] = a1
                    mem64[a3 + bi.RubyBootInfo.cmdline_len] = a2
                end
            end

            // Validate & load embedded GEX1 kernel via std/gex.asm, and carve KERNEL_IMAGE
            addr.near @a0, embedded_kernel_gex
            movi @a1, embedded_kernel_gex_end - embedded_kernel_gex
            addr.near @a2, boot_mmap
            a3 := cnt
            addr.near @a4, gex_info
            addr.near @a5, pvh_mem_end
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
            a1 = mem64[a0 + sgex.GexInfo.image_span]
            mem64[stack + frame.ksize] = a1
            a1 = mem64[a0 + sgex.GexInfo.image_base]
            t0 = mem64[a0 + sgex.GexInfo.entry_rva]
            a1 += t0
            mem64[stack + frame.entry_va] = a1

            // Build final 4-level page tables via shared portable boot_pt.asm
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
            pml4 := r0

            // Populate RubyBootInfo v1 via shared boot_finalize_info
            addr.near @a0, boot_info
            a1 := kphys
            a2 = mem64[stack + frame.ksize]
            addr.near @a3, boot_mmap
            a4 := cnt
            invoke bpt.boot_finalize_info
            t0 = 0x3f8
            mem64[a0 + bi.RubyBootInfo.uart_addr] = t0
            t0 = bi.UART_KIND_NS16550_PIO
            mem32[a0 + bi.RubyBootInfo.uart_kind] = t0:32

            // Apply optional compile-time fault injection (0 = no-op)
            a1 = a0
            a1 += hhdm
            addr.near @a2, boot_mmap
            a3 = BOOT_INJECT_FAULT
            invoke bpt.boot_inject_fault
            a1 := r0
            addr.near @a2, high_kstack_top
            a2 += hhdm
            a3 = mem64[stack + frame.entry_va]
            a0 := pml4
            goto handoff_trampoline
        .fail:
        end
        ret
    end

// ---- Single 4 KiB Identity-Mapped Handoff Trampoline + GDT Page ----
align 4096
handoff_trampoline_page:
handoff_trampoline:
    mov cr3, rdi
    mov rsp, rdx
    mov rdi, rsi
    jmp rcx
.trap:
    cli
    hlt
    jmp .trap

align 16
gdt64:
    qword 0x0000000000000000
    qword 0x00af9b000000ffff
    qword 0x00cf93000000ffff
gdt64_end:
gdt64_desc:
    word (gdt64_end - gdt64) - 1
    qword gdt64
assert ($ - handoff_trampoline_page) <= 4096

align 8
emit crc.rodata

align 4096
embedded_kernel_gex:
    incbin "ruby-x64.exe"
embedded_kernel_gex_end:
pvh_file_end:

region pvh_bss, nobits, align=4096
    temp_pts:        reserve u8[6 * 4096]
    pt_pool:         reserve u8[PT_POOL_PAGES * 4096]
    pt_pool_end:     reserve u8[0]
    boot_stack:      reserve u8[16384]
    boot_stack_top:  reserve u8[0]
    high_kstack:     reserve u8[16384]
    high_kstack_top: reserve u8[0]
    pt_pool_desc:    reserve u8[16]
    boot_info:       reserve u8[192]
    gex_info:        reserve u8[128]
    boot_mmap:       reserve u8[BOOT_MMAP_CAP * 24]
    boot_cmdline:    reserve u8[2048]
    pvh_mem_end:     reserve u8[0]
end
emit pvh_bss
