// src/l1_hal/boot_validate.asm — L1 HAL: RubyBootInfo v1 contract validator (pre-PMM)
// Spec: docs/spec/02-boot-and-platform.md §6

import "l0/types.asm" as typ
import "l0/boot_info.asm" as bi

// Structured [BOOT-FAIL] validation reason codes (0 = valid)
BF_OK                    = 0
BF_BAD_BOOT_PTR          = 1
BF_BAD_MAGIC             = 2
BF_BAD_VERSION_OR_SIZE   = 3
BF_BAD_RESERVED0         = 4
BF_BAD_BASES             = 5
BF_BAD_KERNEL_SPAN       = 6
BF_BAD_MMAP_HEADER       = 7
BF_BAD_MMAP_ENTRY        = 8
BF_MMAP_UNSORTED_OVERLAP = 9
BF_RAM_ABOVE_64TIB       = 10
BF_BOOT_PTR_UNCOVERED    = 11
BF_NO_DISCOVERY_TABLE    = 12
BF_BAD_AUX_SPAN          = 13
BF_BAD_FRAMEBUFFER       = 14

region text
    // validate_boot_info(arg0=boot_va) -> ret0=0 (BF_OK) or BF_* error code
    align 4
    contract validate_boot_info
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    validate_boot_info:
        do
            let boot_in @ abi.arg0
            let boot @ abi.s0, hhdm @ abi.s1, limit @ abi.s2
            let boot_pa @ abi.s3, mmap_pa @ abi.s4
            let tmp @ abi.arg1, tmp2 @ abi.arg2, cur @ abi.arg3
            let cnt @ abi.arg4, end_pa @ abi.arg5
            let prev_end @ abi.t0, cov @ abi.t1
            let res @ abi.ret0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(mmap_end: u64, boot_end: u64), align 16
                boot = boot_in
                movi @hhdm, typ.RUBY_HHDM_BASE
                movi @limit, typ.RUBY_HHDM_LIMIT

                // Verify boot_va lies inside HHDM window [hhdm, hhdm + 64 TiB - 192]
                if boot <u hhdm then
                    res = BF_BAD_BOOT_PTR
                    goto .done
                end
                boot_pa = boot
                boot_pa -= hhdm
                tmp = boot_pa
                tmp += bi.RubyBootInfo.SIZE
                if tmp <u boot_pa then
                    res = BF_BAD_BOOT_PTR
                    goto .done
                end
                if tmp >u limit then
                    res = BF_BAD_BOOT_PTR
                    goto .done
                end
                mem64[stack + frame.boot_end] = tmp

                // 1. magic, version, size, reserved0
                tmp = mem64[boot + bi.RubyBootInfo.magic]
                movi @tmp2, bi.RUBY_BOOT_MAGIC
                if tmp ~= tmp2 then
                    res = BF_BAD_MAGIC
                    goto .done
                end

                tmp:32 = mem32[boot + bi.RubyBootInfo.version]
                if tmp:32 ~= bi.RUBY_BOOT_VERSION then
                    res = BF_BAD_VERSION_OR_SIZE
                    goto .done
                end

                tmp:32 = mem32[boot + bi.RubyBootInfo.size]
                if tmp:32 ~= bi.RubyBootInfo.SIZE then
                    res = BF_BAD_VERSION_OR_SIZE
                    goto .done
                end

                tmp = mem64[boot + bi.RubyBootInfo.reserved0]
                tmp2 = mem64[boot + bi.RubyBootInfo.flags]
                tmp2 &= bi.BOOT_F_EDID
                if tmp2 == 0 then
                    if tmp ~= 0 then
                        res = BF_BAD_RESERVED0
                        goto .done
                    end
                else
                    // BOOT_F_EDID set: reserved0 packs edid_pa[47:0] | (edid_len[15:0] << 48)
                    cur = tmp
                    movi @tmp2, 0x0000ffffffffffff
                    cur &= tmp2                         // edid_pa
                    tmp2 = tmp
                    tmp2 >>= 48                         // edid_len
                    if cur == 0 then
                        res = BF_BAD_RESERVED0
                        goto .done
                    end
                    if tmp2 <u 128 then
                        res = BF_BAD_RESERVED0
                        goto .done
                    end
                    if tmp2 >u 512 then
                        res = BF_BAD_RESERVED0
                        goto .done
                    end
                    end_pa = cur
                    end_pa += tmp2
                    if end_pa <u cur then
                        res = BF_BAD_RESERVED0
                        goto .done
                    end
                    if end_pa >=u limit then
                        res = BF_BAD_RESERVED0
                        goto .done
                    end
                end

                // 2. hhdm_base, kernel_virt_base, kernel_phys_base, kernel_size
                tmp = mem64[boot + bi.RubyBootInfo.hhdm_base]
                if tmp ~= hhdm then
                    res = BF_BAD_BASES
                    goto .done
                end

                tmp = mem64[boot + bi.RubyBootInfo.kernel_virt_base]
                movi @tmp2, typ.RUBY_KERNEL_VBASE
                if tmp ~= tmp2 then
                    res = BF_BAD_BASES
                    goto .done
                end

                tmp = mem64[boot + bi.RubyBootInfo.kernel_phys_base]
                tmp2 = mem64[boot + bi.RubyBootInfo.kernel_size]
                if tmp == 0 then
                    res = BF_BAD_KERNEL_SPAN
                    goto .done
                end
                if tmp2 == 0 then
                    res = BF_BAD_KERNEL_SPAN
                    goto .done
                end
                cur = tmp
                cur |= tmp2
                cur &= typ.PAGE_OFFSET_MASK
                if cur ~= 0 then
                    res = BF_BAD_KERNEL_SPAN
                    goto .done
                end
                end_pa = tmp
                end_pa += tmp2
                if end_pa <u tmp then
                    res = BF_BAD_KERNEL_SPAN
                    goto .done
                end
                if end_pa >u limit then
                    res = BF_BAD_KERNEL_SPAN
                    goto .done
                end

                // 3. mmap header sanity & HHDM bounds BEFORE dereferencing mmap_phys
                cnt:32 = mem32[boot + bi.RubyBootInfo.mmap_count]
                if cnt:32 == 0 then
                    res = BF_BAD_MMAP_HEADER
                    goto .done
                end
                tmp:32 = mem32[boot + bi.RubyBootInfo.mmap_entry_size]
                if tmp:32 ~= bi.RubyMemRegion.SIZE then
                    res = BF_BAD_MMAP_HEADER
                    goto .done
                end
                mmap_pa = mem64[boot + bi.RubyBootInfo.mmap_phys]
                if mmap_pa == 0 then
                    res = BF_BAD_MMAP_HEADER
                    goto .done
                end
                // mmap_bytes = cnt * 24 (cnt is u32 so cannot overflow u64)
                tmp = bi.RubyMemRegion.SIZE
                tmp *= cnt
                end_pa = mmap_pa
                end_pa += tmp
                if end_pa <u mmap_pa then
                    res = BF_BAD_MMAP_HEADER
                    goto .done
                end
                if end_pa >u limit then
                    res = BF_BAD_MMAP_HEADER
                    goto .done
                end
                mem64[stack + frame.mmap_end] = end_pa

                // 5. Discovery source check (RSDP or DTB must be present)
                tmp = mem64[boot + bi.RubyBootInfo.rsdp_phys]
                tmp2 = mem64[boot + bi.RubyBootInfo.dtb_phys]
                tmp |= tmp2
                if tmp == 0 then
                    res = BF_NO_DISCOVERY_TABLE
                    goto .done
                end

                // 4. Walk RubyMemRegion[0..cnt) verifying order, alignment, 64 TiB cap & coverage
                // cov bit 0 = boot_info covered by Direct-Mappable Normal RAM
                // cov bit 1 = mmap array covered by Direct-Mappable Normal RAM
                cur = mmap_pa
                cur += hhdm
                prev_end = 0
                cov = 0

                repeat
                    tmp = mem64[cur + bi.RubyMemRegion.base]
                    tmp2 = mem64[cur + bi.RubyMemRegion.len]
                    if tmp2 == 0 then
                        res = BF_BAD_MMAP_ENTRY
                        goto .done
                    end
                    end_pa = tmp
                    end_pa += tmp2
                    if end_pa <u tmp then
                        res = BF_BAD_MMAP_ENTRY
                        goto .done
                    end
                    if tmp <u prev_end then
                        res = BF_MMAP_UNSORTED_OVERLAP
                        goto .done
                    end
                    prev_end = end_pa

                    // Validate region kind (1..8)
                    res:32 = mem32[cur + bi.RubyMemRegion.kind]
                    if res:32 == 0 then
                        res = BF_BAD_MMAP_ENTRY
                        goto .done
                    end
                    if res:32 >u bi.MEM_REGION_FRAMEBUFFER then
                        res = BF_BAD_MMAP_ENTRY
                        goto .done
                    end

                    // USABLE regions must be 4 KiB aligned in base and len
                    if res:32 == bi.MEM_REGION_USABLE then
                        tmp2 |= tmp
                        tmp2 &= typ.PAGE_OFFSET_MASK
                        if tmp2 ~= 0 then
                            res = BF_BAD_MMAP_ENTRY
                            goto .done
                        end
                    end

                    // Direct-Mappable Normal RAM kinds: USABLE(1), ACPI_RECLAIM(3), BOOT_RECLAIM(6), KERNEL_IMAGE(7)
                    match res
                    when bi.MEM_REGION_USABLE, bi.MEM_REGION_ACPI_RECLAIM, bi.MEM_REGION_BOOT_RECLAIM, bi.MEM_REGION_KERNEL_IMAGE then
                        // Reject any Direct-Mappable RAM at or above 64 TiB
                        if end_pa >u limit then
                            res = BF_RAM_ABOVE_64TIB
                            goto .done
                        end
                        // Check if this span covers [boot_pa, boot_end)
                        if tmp <=u boot_pa then
                            tmp2 = mem64[stack + frame.boot_end]
                            if tmp2 <=u end_pa then
                                cov |= 1
                            end
                        end
                        // Check if this span covers [mmap_pa, mmap_end)
                        if tmp <=u mmap_pa then
                            tmp2 = mem64[stack + frame.mmap_end]
                            if tmp2 <=u end_pa then
                                cov |= 2
                            end
                        end
                    end

                    cur += bi.RubyMemRegion.SIZE
                    cnt -= 1
                until cnt == 0

                if cov ~= 3 then
                    res = BF_BOOT_PTR_UNCOVERED
                    goto .done
                end

                // 6. Validate optional physical spans (initrd, cmdline, dtb): no overflow & < RUBY_HHDM_LIMIT
                tmp = mem64[boot + bi.RubyBootInfo.initrd_phys]
                tmp2 = mem64[boot + bi.RubyBootInfo.initrd_size]
                if tmp ~= 0 then
                    if tmp2 == 0 then
                        res = BF_BAD_AUX_SPAN
                        goto .done
                    end
                    end_pa = tmp
                    end_pa += tmp2
                    if end_pa <u tmp then
                        res = BF_BAD_AUX_SPAN
                        goto .done
                    end
                    if end_pa >u limit then
                        res = BF_BAD_AUX_SPAN
                        goto .done
                    end
                elseif tmp2 ~= 0 then
                    res = BF_BAD_AUX_SPAN
                    goto .done
                end

                tmp = mem64[boot + bi.RubyBootInfo.cmdline_phys]
                tmp2 = mem64[boot + bi.RubyBootInfo.cmdline_len]
                if tmp ~= 0 then
                    if tmp2 == 0 then
                        res = BF_BAD_AUX_SPAN
                        goto .done
                    end
                    end_pa = tmp
                    end_pa += tmp2
                    if end_pa <u tmp then
                        res = BF_BAD_AUX_SPAN
                        goto .done
                    end
                    if end_pa >u limit then
                        res = BF_BAD_AUX_SPAN
                        goto .done
                    end
                elseif tmp2 ~= 0 then
                    res = BF_BAD_AUX_SPAN
                    goto .done
                end

                tmp = mem64[boot + bi.RubyBootInfo.dtb_phys]
                tmp2 = mem64[boot + bi.RubyBootInfo.dtb_size]
                if tmp ~= 0 then
                    if tmp2 == 0 then
                        res = BF_BAD_AUX_SPAN
                        goto .done
                    end
                    end_pa = tmp
                    end_pa += tmp2
                    if end_pa <u tmp then
                        res = BF_BAD_AUX_SPAN
                        goto .done
                    end
                    if end_pa >u limit then
                        res = BF_BAD_AUX_SPAN
                        goto .done
                    end
                elseif tmp2 ~= 0 then
                    res = BF_BAD_AUX_SPAN
                    goto .done
                end

                // 7. Validate framebuffer geometry when BOOT_FLAG_FB is set
                tmp = mem64[boot + bi.RubyBootInfo.flags]
                tmp &= bi.BOOT_FLAG_FB
                if tmp ~= 0 then
                    tmp = mem64[boot + bi.RubyBootInfo.fb + bi.RubyFramebuffer.phys]
                    tmp2 = mem64[boot + bi.RubyBootInfo.fb + bi.RubyFramebuffer.size]
                    if tmp == 0 then
                        res = BF_BAD_FRAMEBUFFER
                        goto .done
                    end
                    if tmp2 == 0 then
                        res = BF_BAD_FRAMEBUFFER
                        goto .done
                    end
                    end_pa = tmp
                    end_pa += tmp2
                    if end_pa <u tmp then
                        res = BF_BAD_FRAMEBUFFER
                        goto .done
                    end
                    cur:32 = mem32[boot + bi.RubyBootInfo.fb + bi.RubyFramebuffer.width]
                    cnt:32 = mem32[boot + bi.RubyBootInfo.fb + bi.RubyFramebuffer.height]
                    prev_end:32 = mem32[boot + bi.RubyBootInfo.fb + bi.RubyFramebuffer.pitch]
                    if cur:32 == 0 then
                        res = BF_BAD_FRAMEBUFFER
                        goto .done
                    end
                    if cnt:32 == 0 then
                        res = BF_BAD_FRAMEBUFFER
                        goto .done
                    end
                    if prev_end:32 == 0 then
                        res = BF_BAD_FRAMEBUFFER
                        goto .done
                    end
                    prev_end *= cnt
                    if prev_end >u tmp2 then
                        res = BF_BAD_FRAMEBUFFER
                        goto .done
                    end
                end

                res = BF_OK
            .done:
            end
            ret
        end
end
