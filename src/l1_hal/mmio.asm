// src/l1_hal/mmio.asm — L1 HAL: width-exact MMIO accessors (never use std/mem on Device MMIO)
// Spec: docs/spec/08-kyogre-toolchain-and-gaps.md §4

region text
    // wmb() — store memory barrier (sfence / dmb oshst)
    align 4
    contract wmb
        inputs    none
        outputs   none
        clobbers  flags
        stack_max 0
        stack_net 0
    end
    wmb:
        do
            if_arch x86
                sfence
            elseif_arch aarch64
                dmb oshst
            end
            ret
        end

    // rmb() — load memory barrier (lfence / dmb oshld)
    align 4
    contract rmb
        inputs    none
        outputs   none
        clobbers  flags
        stack_max 0
        stack_net 0
    end
    rmb:
        do
            if_arch x86
                lfence
            elseif_arch aarch64
                dmb oshld
            end
            ret
        end

    // mb() — full memory barrier (mfence / dmb osh)
    align 4
    contract mb
        inputs    none
        outputs   none
        clobbers  flags
        stack_max 0
        stack_net 0
    end
    mb:
        do
            if_arch x86
                mfence
            elseif_arch aarch64
                dmb osh
            end
            ret
        end

    align 4
    contract mmio_read8
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  none
        stack_max 0
        stack_net 0
    end
    mmio_read8:
        do
            let va @ abi.arg0, res @ abi.ret0
            res = mem8[va]
            if_arch aarch64
                dmb oshld
            elseif_arch x86
            end
            ret
        end

    align 4
    contract mmio_read16
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  none
        stack_max 0
        stack_net 0
    end
    mmio_read16:
        do
            let va @ abi.arg0, res @ abi.ret0
            res = mem16[va]
            if_arch aarch64
                dmb oshld
            elseif_arch x86
            end
            ret
        end

    align 4
    contract mmio_read32
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  none
        stack_max 0
        stack_net 0
    end
    mmio_read32:
        do
            let va @ abi.arg0, res @ abi.ret0
            res:32 = mem32[va]
            if_arch aarch64
                dmb oshld
            elseif_arch x86
            end
            ret
        end

    align 4
    contract mmio_read64
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  none
        stack_max 0
        stack_net 0
    end
    mmio_read64:
        do
            let va @ abi.arg0, res @ abi.ret0
            res = mem64[va]
            if_arch aarch64
                dmb oshld
            elseif_arch x86
            end
            ret
        end

    align 4
    contract mmio_write8
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  none
        stack_max 0
        stack_net 0
    end
    mmio_write8:
        do
            let va @ abi.arg0, val @ abi.arg1
            if_arch aarch64
                dmb oshst
            elseif_arch x86
            end
            mem8[va] = val
            ret
        end

    align 4
    contract mmio_write16
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  none
        stack_max 0
        stack_net 0
    end
    mmio_write16:
        do
            let va @ abi.arg0, val @ abi.arg1
            if_arch aarch64
                dmb oshst
            elseif_arch x86
            end
            mem16[va] = val
            ret
        end

    align 4
    contract mmio_write32
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  none
        stack_max 0
        stack_net 0
    end
    mmio_write32:
        do
            let va @ abi.arg0, val @ abi.arg1
            if_arch aarch64
                dmb oshst
            elseif_arch x86
            end
            mem32[va] = val:32
            ret
        end

    align 4
    contract mmio_write64
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  none
        stack_max 0
        stack_net 0
    end
    mmio_write64:
        do
            let va @ abi.arg0, val @ abi.arg1
            if_arch aarch64
                dmb oshst
            elseif_arch x86
            end
            mem64[va] = val
            ret
        end

    // pio_read8(arg0=port) -> ret0=u8 (x86_64 8-bit port in; 0xFF on aarch64)
    align 4
    contract pio_read8
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.arg2, flags
        stack_max 0
        stack_net 0
    end
    pio_read8:
        do
            if_arch x86
                mov edx, edi
                xor eax, eax
                in al, dx
            elseif_arch aarch64
                mov x0, 0xff
            end
            ret
        end

    // pio_write8(arg0=port, arg1=val) — x86_64 8-bit port out (no-op on aarch64)
    align 4
    contract pio_write8
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.ret0, abi.arg2, flags
        stack_max 0
        stack_net 0
    end
    pio_write8:
        do
            if_arch x86
                mov edx, edi
                mov eax, esi
                out dx, al
            elseif_arch aarch64
            end
            ret
        end

    // pio_read16(arg0=port) -> ret0=u16 (x86_64 16-bit port in; 0xFFFF on aarch64)
    align 4
    contract pio_read16
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.arg2, flags
        stack_max 0
        stack_net 0
    end
    pio_read16:
        do
            if_arch x86
                mov edx, edi
                xor eax, eax
                in ax, dx
            elseif_arch aarch64
                mov x0, 0xffff
            end
            ret
        end

    // pio_write16(arg0=port, arg1=val) — x86_64 16-bit port out (no-op on aarch64)
    align 4
    contract pio_write16
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.ret0, abi.arg2, flags
        stack_max 0
        stack_net 0
    end
    pio_write16:
        do
            if_arch x86
                mov edx, edi
                mov eax, esi
                out dx, ax
            elseif_arch aarch64
            end
            ret
        end

    // pio_read32(arg0=port) -> ret0=u32 (x86_64 PCI config 0xCF8/0xCFC; 0xFFFFFFFF on aarch64)
    align 4
    contract pio_read32
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.arg2, flags
        stack_max 0
        stack_net 0
    end
    pio_read32:
        do
            if_arch x86
                mov edx, edi
                in eax, dx
            elseif_arch aarch64
                mov x0, 0xffffffff
            end
            ret
        end

    // pio_write32(arg0=port, arg1=val) — x86_64 32-bit port out (no-op on aarch64)
    align 4
    contract pio_write32
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.ret0, abi.arg2, flags
        stack_max 0
        stack_net 0
    end
    pio_write32:
        do
            if_arch x86
                mov edx, edi
                mov eax, esi
                out dx, eax
            elseif_arch aarch64
            end
            ret
        end

    // dma_cache_sync(arg0=va, arg1=len, arg2=dir) — clean/invalidate cache lines + full DMA barrier
    // dir: bit0 = FOR_DEV (clean to PoC), bit1 = FOR_CPU (clean+invalidate to PoC)
    align 4
    contract dma_cache_sync
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.t0, flags
        stack_max 16
        stack_net 0
    end
    dma_cache_sync:
        do
            if_arch x86
                test rsi, rsi
                jz .x64_dma_ret
                mfence
            .x64_dma_ret:
            elseif_arch aarch64
                cbz x1, .a64_dma_ret
                str x10, [sp, -16]!
                add x10, x0, x1                         // end_va
                mrs x1, ctr_el0
                ubfx x1, x1, 16, 4                      // CTR_EL0.DminLine [19:16]
                mov x9, 4
                lsl x9, x9, x1                          // dline = 4 << DminLine
                sub x1, x9, 1                           // dline - 1
                bic x0, x0, x1                          // align start down to dline
            .a64_dma_loop:
                cmp x0, x10
                b.hs .a64_dma_done
                cmp x2, 1
                b.ne .a64_dma_civac
                dc cvac, x0
                b .a64_dma_next
            .a64_dma_civac:
                dc civac, x0
            .a64_dma_next:
                add x0, x0, x9
                b .a64_dma_loop
            .a64_dma_done:
                dsb sy
                ldr x10, [sp], 16
            .a64_dma_ret:
            end
            ret
        end

    // cache_clean_range(arg0=va, arg1=len) — clean CPU cache lines covering [va, va+len) to memory/PoC
    // x86_64: clflush loop over [va & ~63 .. va + len) bracketed by mfence (non-coherent VT-d ECAP.C==0)
    // aarch64: CTR_EL0.DminLine stride dc cvac loop + dsb sy
    align 4
    contract cache_clean_range
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    cache_clean_range:
        do
            if_arch x86
                test rsi, rsi
                jz .x64_cc_ret
                lea r10, [rdi + rsi]                    // end_va = va + len
                cmp r10, rdi
                jbe .x64_cc_ret                         // overflow guard
                and rdi, -64                            // align start down to 64-byte cache line
                mfence
            .x64_cc_loop:
                cmp rdi, r10
                jae .x64_cc_done
                clflush [rdi]
                add rdi, 64
                jnc .x64_cc_loop
            .x64_cc_done:
                mfence
            .x64_cc_ret:
            elseif_arch aarch64
                cbz x1, .a64_cc_ret
                adds x10, x0, x1                        // end_va = va + len
                b.cs .a64_cc_ret                        // overflow guard
                mrs x1, ctr_el0
                ubfx x1, x1, 16, 4                      // CTR_EL0.DminLine [19:16]
                mov x9, 4
                lsl x9, x9, x1                          // dline = 4 << DminLine
                sub x1, x9, 1                           // dline - 1
                bic x0, x0, x1                          // align start down to dline
            .a64_cc_loop:
                cmp x0, x10
                b.hs .a64_cc_done
                dc cvac, x0
                adds x0, x0, x9
                b.cc .a64_cc_loop
            .a64_cc_done:
                dsb sy
            .a64_cc_ret:
            end
            ret
        end
end
