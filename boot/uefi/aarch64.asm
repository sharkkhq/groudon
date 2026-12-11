// boot/uefi/aarch64.asm — Self-Contained 100% PIC UEFI PE32+ Bootloader (BOOTAA64.EFI)
// Built with: kyogre build --target aapcs64 --emit bin -o build/BOOTAA64.EFI boot/uefi/aarch64.asm
// Spec: docs/spec/02-boot-and-platform.md §2.1, 11-gex-executable-format.md

import "std/abi/pe64.asm" as pe
import "std/pe64_exe.asm" as pe_exe
import "std/hash/crc32c.asm" as crc
import "exe/exe.asm" as sgex
import "l0/boot_info.asm" as bi
import "boot/common/gex_load.asm" as gl
import "boot/common/boot_pt.asm" as bpt
import "boot/uefi/uefi_common.asm" as uefi

org 0

UEFI_CHARS     = pe.IMAGE_FILE_EXECUTABLE_IMAGE | pe.IMAGE_FILE_LARGE_ADDRESS_AWARE
UEFI_DLL_CHARS = pe.IMAGE_DLLCHAR_HIGH_ENTROPY_VA | pe.IMAGE_DLLCHAR_DYNAMIC_BASE | pe.IMAGE_DLLCHAR_NX_COMPAT

emit pe_exe.headers_4sec(entry=efi_main, text_start=text_start, text_end=text_end, rdata_start=rdata_start, rdata_end=rdata_end, data_start=data_start, data_end=data_end, reloc_start=reloc_start, reloc_raw_size=0x1000, reloc_vsize=0x1000, reloc_dir_size=12, machine=pe.IMAGE_FILE_MACHINE_ARM64, image_base=0x10000, subsystem=pe.IMAGE_SUBSYSTEM_EFI_APPLICATION, file_align=0x1000, stack_reserve=0, stack_commit=0, heap_reserve=0, heap_commit=0, characteristics=UEFI_CHARS, dll_chars=UEFI_DLL_CHARS)

// ---- .text (RX) ----
text_start:
efi_main:
    // AAPCS64 native UEFI entry (x0=ImageHandle, x1=SystemTable)
    stp x29, x30, [sp, -64]!
    adrp x2, handoff_trampoline_page
    add x2, x2, (handoff_trampoline_page & 0xfff)
    add x3, sp, 16                          // 48 B handoff_args[6]
    bl uefi.uefi_main
    cbnz x0, .efi_err
    ldr x0, [sp, 16]                        // ttbr1_el1
    ldr x1, [sp, 24]                        // boot_va
    ldr x2, [sp, 32]                        // high_kstack_top_va
    ldr x3, [sp, 40]                        // entry_va
    ldr x4, [sp, 48]                        // ttbr0_el1
    ldr x5, [sp, 56]                        // boot_pa
    b uefi_handoff
.efi_err:
    cmp x0, uefi.EFI_POST_EBS_ERROR
    b.eq .post_ebs_halt
    ldp x29, x30, [sp], 64
    ret
.post_ebs_halt:
    msr daifset, 0xf
.halt_loop:
    wfi
    b .halt_loop

// uefi_dcache_clean_poc(x0=start, x1=len) — cleans & invalidates D-cache to PoC via CTR_EL0.DminLine
align 4
uefi_dcache_clean_poc:
    cbz x1, .dc_ret
    mrs x9, ctr_el0
    ubfx x9, x9, 16, 4
    mov x10, 4
    lsl x10, x10, x9                        // line_size = 4 << DminLine
    sub x11, x10, 1
    add x1, x0, x1                          // end
    bic x0, x0, x11                         // align start down to cache line
.dc_loop:
    cmp x0, x1
    b.hs .dc_sync
    dc civac, x0
    add x0, x0, x10
    b .dc_loop
.dc_sync:
    dsb sy
.dc_ret:
    ret

// uefi_handoff(x0=ttbr1, x1=boot_va, x2=kstack_top_va, x3=entry_va, x4=ttbr0, x5=boot_pa) -> noreturn
align 4
uefi_handoff:
    msr daifset, 0xf
    mov x19, x0                             // ttbr1_el1
    mov x20, x4                             // ttbr0_el1
    mov x21, x1                             // boot_va
    mov x22, x2                             // high_kstack_top_va
    mov x23, x3                             // entry_va
    mov x26, x5                             // boot_pa

    // Populate timer_freq_hz & bsp_hw_id while UEFI identity mapping is still active
    mrs x9, cntfrq_el0
    str x9, [x26, bi.RubyBootInfo.timer_freq_hz]
    mrs x9, mpidr_el1
    and w9, w9, 0x00ffffff
    str w9, [x26, bi.RubyBootInfo.bsp_hw_id]

    // Clean kernel image, page tables, RubyBootInfo, mmap, and handoff_trampoline_page to PoC
    ldr x0, [x26, bi.RubyBootInfo.kernel_phys_base]
    ldr x1, [x26, bi.RubyBootInfo.kernel_size]
    bl uefi_dcache_clean_poc

    mov x9, (uefi.SCRATCH_BOOT_INFO_OFF >> 12)
    lsl x9, x9, 12
    sub x0, x26, x9                         // scratch base (start of PT pool)
    ldr x1, [x26, uefi.SCRATCH_PT_DESC_OFF - uefi.SCRATCH_BOOT_INFO_OFF]
    sub x1, x1, x0                          // allocated PT pool bytes
    bl uefi_dcache_clean_poc

    mov x0, x26                             // RubyBootInfo + cmdline page
    mov x1, 4096
    bl uefi_dcache_clean_poc

    ldr x0, [x26, bi.RubyBootInfo.mmap_phys]
    ldr w1, [x26, bi.RubyBootInfo.mmap_count]
    mov x2, bi.RubyMemRegion.SIZE
    mul x1, x1, x2
    bl uefi_dcache_clean_poc

    adrp x0, handoff_trampoline_page
    add x0, x0, (handoff_trampoline_page & 0xfff)
    mov x1, 4096
    bl uefi_dcache_clean_poc

    ic iallu
    dsb nsh
    isb

    // Prepare MAIR_EL1 (x24) and TCR_EL1 (x25) in callee-saved registers before MMU transition
    movz x24, 0x44ff                        // MAIR: Attr0=WB, Attr1=NC/WC, Attr2=Device-nGnRnE
    mrs x9, id_aa64mmfr0_el1
    ubfx x10, x9, 28, 4                     // TGran4[31:28]: 0xF = 4 KiB unsupported
    cmp x10, 0xf
    b.eq .tgran4_halt
    and x25, x9, 0xf
    cmp x25, 5
    b.ls .ips_ok
    mov x25, 5
.ips_ok:
    lsl x25, x25, 32
    ubfx x10, x9, 4, 4
    cmp x10, 2
    b.ne .asid8
    orr x25, x25, (1 << 36)
.asid8:
    movz x10, 0x3510
    movk x10, 0xb510, lsl 16
    orr x25, x25, x10
    b handoff_trampoline
.tgran4_halt:
    wfi
    b .tgran4_halt

emit crc.text
emit sgex.text
emit gl.text
emit bpt.text
emit uefi.text

// ---- Single 4 KiB Identity-Mapped RX Handoff Trampoline (handles both EL2 and EL1 with MMU on) ----
align 4096
handoff_trampoline_page:
handoff_trampoline:
    mrs x9, currentel
    ubfx x9, x9, 2, 2
    cmp x9, 2
    b.ne .at_el1
    // EL2 -> EL1h handoff with new kernel tables active on eret.
    // Under ARMv8.1+ VHE (HCR_EL2.E2H == 1) with EL2 MMU enabled (SCTLR_EL2.M == 1),
    // clearing E2H while M == 1 switches translation regime live and can cause an EL2 Instruction Abort.
    // handoff_trampoline_page is identity-mapped and cleaned to PoC, so disable SCTLR_EL2.M first.
    mrs x9, hcr_el2
    tbnz x9, 34, .el2_vhe_chk
    b .el2_set_hcr
.el2_vhe_chk:
    mrs x9, sctlr_el2
    tbz x9, 0, .el2_set_hcr
    bic x9, x9, 1
    msr sctlr_el2, x9
    isb
.el2_set_hcr:
    movz x9, 0x8000, lsl 16
    movk x9, 0x0300, lsl 32                 // HCR_EL2: RW | API | APK
    msr hcr_el2, x9
    isb
    mrs x9, midr_el1
    msr s3_4_c0_c0_0, x9                    // VPIDR_EL2
    mrs x9, mpidr_el1
    msr s3_4_c0_c0_5, x9                    // VMPIDR_EL2
    mrs x9, id_aa64pfr0_el1
    ubfx x9, x9, 24, 4
    cbz x9, .no_gicv3
    mrs x9, s3_4_c12_c9_5                   // ICC_SRE_EL2
    orr x9, x9, 1                           // SRE (bit 0)
    orr x9, x9, 8                           // Enable (bit 3)
    msr s3_4_c12_c9_5, x9
    isb
.no_gicv3:
    mov x9, 3
    msr cnthctl_el2, x9
    msr cntvoff_el2, xzr
    msr cptr_el2, xzr
    msr cpacr_el1, xzr
    msr mdscr_el1, xzr
    msr mair_el1, x24
    msr tcr_el1, x25
    msr ttbr0_el1, x20
    msr ttbr1_el1, x19
    dsb ishst
    tlbi vmalle1
    dsb ish
    isb
    movz x9, 0x1805
    movk x9, 0x30d0, lsl 16                 // SCTLR_EL1: RES1 | M | C | I
    msr sctlr_el1, x9
    msr sp_el1, x22
    mov x9, 0x3c5
    msr spsr_el2, x9
    msr elr_el2, x23
    mov x0, x21
    isb
    eret
.at_el1:
    // EL1: disable firmware MMU cleanly, install MAIR/TCR/TTBR0/TTBR1, write clean SCTLR_EL1 (zero RAM access!)
    mrs x9, sctlr_el1
    bic x9, x9, 1
    msr sctlr_el1, x9
    isb
    msr mair_el1, x24
    msr tcr_el1, x25
    msr ttbr0_el1, x20
    msr ttbr1_el1, x19
    dsb ishst
    tlbi vmalle1
    dsb nsh
    isb
    movz x9, 0x1805
    movk x9, 0x30d0, lsl 16                 // SCTLR_EL1: RES1 | M | C | I (clears WXN/EE/BTI/PAC)
    msr sctlr_el1, x9
    isb
    msr cpacr_el1, xzr
    msr mdscr_el1, xzr
    isb
    mov x0, x21
    mov sp, x22
    br x23
assert ($ - handoff_trampoline_page) <= 4096
align 4096
text_end:

// ---- .rdata (R) ----
rdata_start:
    emit crc.rodata
    emit uefi.rdata
align 4096
rdata_end:

// ---- .data (RW, non-empty 1 page) ----
data_start:
    fill 4096, 0
data_end:

// ---- .reloc (R | DISCARDABLE, 12-byte no-op block proving 0 absolute relocations) ----
reloc_start:
    emit pe_exe.reloc_block_empty(page_rva=0)
    fill 4096 - 12, 0
