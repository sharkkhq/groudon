// boot/uefi/x86_64.asm — Self-Contained 100% PIC UEFI PE32+ Bootloader (BOOTX64.EFI)
// Built with: kyogre build --target sysv_x64 --emit bin -o build/BOOTX64.EFI boot/uefi/x86_64.asm
// Spec: docs/spec/02-boot-and-platform.md §2.1, 11-gex-executable-format.md

import "std/abi/pe64.asm" as pe
import "std/pe64_exe.asm" as pe_exe
import "std/hash/crc32c.asm" as crc
import "exe/exe.asm" as sgex
import "boot/common/gex_load.asm" as gl
import "boot/common/boot_pt.asm" as bpt
import "boot/uefi/uefi_common.asm" as uefi

org 0

UEFI_CHARS     = pe.IMAGE_FILE_EXECUTABLE_IMAGE | pe.IMAGE_FILE_LARGE_ADDRESS_AWARE
UEFI_DLL_CHARS = pe.IMAGE_DLLCHAR_HIGH_ENTROPY_VA | pe.IMAGE_DLLCHAR_DYNAMIC_BASE | pe.IMAGE_DLLCHAR_NX_COMPAT

emit pe_exe.headers_4sec(entry=efi_main, text_start=text_start, text_end=text_end, rdata_start=rdata_start, rdata_end=rdata_end, data_start=data_start, data_end=data_end, reloc_start=reloc_start, reloc_raw_size=0x1000, reloc_vsize=0x1000, reloc_dir_size=12, machine=pe.IMAGE_FILE_MACHINE_AMD64, image_base=0x10000, subsystem=pe.IMAGE_SUBSYSTEM_EFI_APPLICATION, file_align=0x1000, stack_reserve=0, stack_commit=0, heap_reserve=0, heap_commit=0, characteristics=UEFI_CHARS, dll_chars=UEFI_DLL_CHARS)

// ---- .text (RX) ----
text_start:
efi_main:
    // MS x64 entry (rcx=ImageHandle, rdx=SystemTable, rsp%16==8) -> SysV uefi_main
    push rbx
    push rbp
    push rdi
    push rsi
    push r12
    push r13
    push r14
    push r15
    sub rsp, 56                             // 48 B handoff_args + 8 B alignment (rsp%16==0)
    mov rdi, rcx
    mov rsi, rdx
    lea rdx, [rel handoff_trampoline_page]
    mov rcx, rsp
    call uefi.uefi_main
    test rax, rax
    jnz .efi_err
    mov rdi, [rsp + 0]                      // pml4_pa
    mov rsi, [rsp + 8]                      // boot_va
    mov rdx, [rsp + 16]                     // high_kstack_top_va
    mov rcx, [rsp + 24]                     // entry_va
    jmp handoff_trampoline
.efi_err:
    cmp rax, uefi.EFI_POST_EBS_ERROR
    je .post_ebs_halt
    add rsp, 56
    pop r15
    pop r14
    pop r13
    pop r12
    pop rsi
    pop rdi
    pop rbp
    pop rbx
    ret
.post_ebs_halt:
    cli
    hlt
    jmp .post_ebs_halt

emit crc.text
emit sgex.text
emit gl.text
emit bpt.text
emit uefi.text

// ---- Single 4 KiB Identity-Mapped RX Handoff Trampoline + GDT (100% PIC inside .text) ----
align 4096
handoff_trampoline_page:
handoff_trampoline:
    cli
    cld
    mov r8, rdi                             // pml4_pa
    mov r9, rsi                             // boot_va
    mov r10, rdx                            // high_kstack_top_va (16-byte aligned)
    mov r11, rcx                            // entry_va

    // Reject unsupported 5-level paging (CR4.LA57, bit 12); clear CR4.CET (bit 23) & CR4.PGE (bit 7)
    mov rax, cr4
    test rax, (1 << 12)
    jnz .tramp_halt
    and rax, ~((1 << 7) | (1 << 23))
    mov cr4, rax

    // Program IA32_PAT (PAT0=WB, PAT1=WC, PAT2=UC)
    mov ecx, 0x277
    mov eax, 0x00000106
    mov edx, 0x00000106
    wrmsr

    // Guarantee IA32_EFER.NXE=1 before loading CR3 with bit-63 NX PTEs
    mov ecx, 0xc0000080
    rdmsr
    or eax, (1 << 11)
    wrmsr

    // Guarantee CR0.WP=1, switch CR3, and re-enable CR4.PGE
    mov rax, cr0
    or rax, (1 << 16)
    mov cr0, rax
    mov cr3, r8
    mov rax, cr4
    or rax, (1 << 7)
    mov cr4, rax

    // Pivot to higher-half kernel stack & load self-contained PIC 64-bit GDT (zero writes to RO+X page)
    mov rsp, r10
    lea rax, [rel tramp_gdt]
    sub rsp, 16
    mov word [rsp], (tramp_gdt_end - tramp_gdt) - 1
    mov qword [rsp + 2], rax
    lgdt [rsp]
    add rsp, 16

    mov ax, 0x10
    mov ds, ax
    mov es, ax
    mov ss, ax
    xor eax, eax
    mov fs, ax
    mov gs, ax

    lea rax, [rel .cs_reloaded]
    push 0x08
    push rax
    retfq
.cs_reloaded:
    mov rdi, r9
    jmp r11

.tramp_halt:
    cli
    hlt
    jmp .tramp_halt

align 8
tramp_gdt:
    qword 0x0000000000000000                // 0x00: null
    qword 0x00af9b000000ffff                // 0x08: 64-bit kernel CS (Accessed=1)
    qword 0x00cf93000000ffff                // 0x10: 64-bit kernel DS (Accessed=1)
tramp_gdt_end:
assert ($ - handoff_trampoline_page) <= 4096
align 4096
text_end:

// ---- .rdata (R) ----
rdata_start:
    emit crc.rodata
    emit uefi.rdata
align 4096
rdata_end:

// ---- .data (RW, non-empty 1 page for strict PE/COFF loaders) ----
data_start:
    fill 4096, 0
data_end:

// ---- .reloc (R | DISCARDABLE, 12-byte no-op block proving 0 absolute relocations) ----
reloc_start:
    emit pe_exe.reloc_block_empty(page_rva=0)
    fill 4096 - 12, 0
