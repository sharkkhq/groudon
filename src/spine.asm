// src/spine.asm — Root composition spine above L0..L5
// Emits strict W^X higher-half EXE1 kernel image at 0xFFFF_FFFF_8000_0000 via --emit gex.
// Spec: docs/spec/08-kyogre-toolchain-and-gaps.md §1, 11-gex-executable-format.md

// Image-wide CpuLocal register pin (statically enforced across whole image & native arms)
pin cpu @ sysv_x64:r15, aapcs64:x28

import "std/mem.asm" as std_mem
import "std/arena.asm" as std_arena
import "std/atomic.asm" as std_atom
import "std/slab.asm" as std_slab
import "std/ds/freelist.asm" as std_fl
import "std/hash/crc32c.asm" as std_crc
import "exe/exe.asm" as std_gex
import "l0/types.asm" as typ
import "l1/mmio.asm" as mmio
import "l1/serial.asm" as serial
import "l1/boot_tui.asm" as btui
import "l1/platform.asm" as plat
import "l1/boot_validate.asm" as bv
import "l1/cpu.asm" as cpu_hal
import "l1/uaccess.asm" as uacc
import "l1/traps.asm" as traps
import "l1/tlb.asm" as tlb
import "l1/timer.asm" as timer
import "l1/irq.asm" as irq_hal
import "l1/lock.asm" as lock_hal
import "l1/smp.asm" as smp_hal
import "l1/fpu.asm" as fpu_hal
import "l1/context.asm" as ctx_hal
import "l1/rtc_rng.asm" as rtc_rng
import "l2/pmm.asm" as pmm
import "l2/vmm.asm" as vmm
import "l2/heap.asm" as heap
import "l2/syspage.asm" as sysp
import "l2/port_ring_math.asm" as rmath
import "l3/smp_stress.asm" as smp_core
import "l3/iommu.asm" as iommu_mod
import "l3/core.asm" as core_mod
import "l4/initrd.asm" as initrd_mod
import "l4/devices.asm" as devices_mod
import "l4/display.asm" as display_mod
import "l4/input.asm" as input_mod
import "l4/nvme.asm" as nvme_mod
import "l4/xhci.asm" as xhci_mod
import "l4/e1000e.asm" as e1000e_mod
import "l5/kmain.asm" as kmain_mod
import "l5/ktest.asm" as ktest_mod
import "l5/syscall.asm" as sys_mod

org typ.RUBY_KERNEL_VBASE
export _start

// ---- Segment 0 (SEG_RX): Executable .text ----
region text, exec, align=16
kernel_rx_start:
// Architectural entry: calls contract-proven kmain_init, pivots SP onto VM_GUARD_BOTH slot 0, enters ktest_main.
if_arch aarch64
    contract _start
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, x6, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.s0, abi.s1, abi.s2, abi.s3, abi.lr, cpu, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
        stack_max 2048
        stack_net 0
        noreturn
        raw_entry
    end
elseif_arch x86
    contract _start
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.s0, abi.s1, abi.s2, abi.s3, abi.lr, cpu, flags
        stack_max 2048
        stack_net 0
        noreturn
        raw_entry
    end
end
_start:
    do
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let boot_va @ abi.s0, bflags @ abi.s1, r0 @ abi.ret0, r1 @ abi.ret1

        boot_va = a0
        addr @a1, kernel_ro_start
        addr @a2, kernel_rx_start
        a1 -= a2                            // arg1 = rx_bytes
        addr @a2, kernel_rw_start
        addr @a3, kernel_ro_start
        a2 -= a3                            // arg2 = ro_bytes
        invoke kmain_mod.kmain_init         // -> (ret0=boot_flags, ret1=bsp_kstack_top)
        if_arch x86
            mov rsp, @r1 // advise:stack-reset
        elseif_arch aarch64
            mov sp, @r1 // advise:stack-reset
        end
        bflags = r0
        invoke sys_mod.syscall_install_callbacks
        a0 := boot_va
        a1 := bflags
        invoke ktest_mod.ktest_main
    end

emit kmain_mod.text
emit ktest_mod.text
emit sys_mod.text
emit initrd_mod.text
emit devices_mod.text
emit display_mod.text
emit input_mod.text
emit nvme_mod.text
emit xhci_mod.text
emit e1000e_mod.text
emit smp_core.text
emit iommu_mod.text
emit core_mod.text
emit pmm.text
emit vmm.text
emit heap.text
emit sysp.text
emit rmath.text
emit std_mem.text
emit std_arena.text
emit std_atom.text
emit std_slab.text
emit std_fl.text
emit std_crc.text
emit std_gex.text
emit serial.text
emit btui.text
emit plat.text
emit bv.text
emit cpu_hal.text
emit uacc.text
emit traps.text
emit tlb.text
emit timer.text
emit irq_hal.text
emit lock_hal.text
emit smp_hal.text
emit fpu_hal.text
emit fpu_hal.fpu_simd
emit ctx_hal.text
emit rtc_rng.text
emit mmio.text
end

// ---- Segment 1 (SEG_RO): Immutable .rodata (page-separated, non-executable) ----
region rodata, alloc, align=16
kernel_ro_start:
emit kmain_mod.rodata
emit ktest_mod.rodata
emit sys_mod.rodata
emit devices_mod.rodata
emit display_mod.rodata
emit input_mod.rodata
emit xhci_mod.rodata
emit std_crc.rodata
emit serial.rodata
emit btui.rodata
emit uacc.rodata
emit traps.rodata
emit smp_hal.rodata
emit smp_core.rodata
emit iommu_mod.rodata
end

// ---- Segment 2 (SEG_RW): Initialized .data + zero-file-cost nobits .bss ----
region data, write, align=16
kernel_rw_start:
kernel_image_marker:
    qword 0x47524f55444f4e30
end

region bss, write, nobits, align=16
emit kmain_mod.bss
emit serial.bss
emit btui.bss
emit plat.bss
emit cpu_hal.bss
emit traps.bss
emit timer.bss
emit irq_hal.bss
emit lock_hal.bss
emit rtc_rng.bss
emit pmm.bss
emit vmm.bss
emit sysp.bss
emit heap.bss
emit smp_core.bss
emit iommu_mod.bss
emit core_mod.bss
emit initrd_mod.bss
emit devices_mod.bss
emit display_mod.bss
emit input_mod.bss
emit nvme_mod.bss
emit xhci_mod.bss
emit e1000e_mod.bss
end
