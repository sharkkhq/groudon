// src/l4_dev/display.asm — L4 DEV: UEFI GOP WC & VirtIO-GPU 2D Display Subsystem
// Zero-byte-on-import, zero L4->L4 imports (cross-L4 bus calls via verified L0 DevBusTable wired by L5).
// Spec: docs/spec/05, 06, 07, 09

import "std/mem.asm" as smem
import "l0/errors.asm" as err
import "l0/types.asm" as typ
import "l0/boot_info.asm" as bi
import "l0/lock_types.asm" as lt
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l1/mmio.asm" as mmio
import "l1/uaccess.asm" as uacc
import "l1/serial.asm" as serial
import "l1/boot_tui.asm" as btui
import "l2/pmm.asm" as pmm
import "l2/vmm.asm" as vmm
import "l3/core.asm" as core

MAX_DISP_BACKINGS = 64

struct DispBacking, layout=c
    in_use:       u32                       // +0x00
    vmo_idx:      u32                       // +0x04
    backing_id:   u64                       // +0x08
    pages_pa_va:  u64                       // +0x10
    size_bytes:   u64                       // +0x18
end
assert DispBacking.SIZE == 32

region rodata
    str_dev_gpu:  byte "[DEV] Modern VirtIO-GPU online\n", 0
    str_dev_gop:  byte "[DEV] UEFI GOP Display online\n", 0
end

region bss, nobits, align=64
    disp_bus_ptr:     reserve u64           // L5-registered DevBusTable*
    disp_next_bid:    reserve u64
    disp_gpu_att_pa:  reserve u64
    disp_gpu_att_va:  reserve u64
    disp_gpu_att_bid: reserve u64
    disp_gpu_inited:  reserve u32
    disp_gpu_res_w:   reserve u32
    disp_gpu_res_h:   reserve u32
    disp_gop_format:  reserve u32           // bi.FB_FMT_XRGB8888 (1) or bi.FB_FMT_XBGR8888 (2)
    disp_gpu_has_edid: reserve u32          // 1 if VirtIO-GPU negotiated VIRTIO_GPU_F_EDID
    disp_edid_len:    reserve u32           // 0..512 cached raw EDID bytes
    disp_pad0:        reserve u32
    disp_edid_buf:    reserve u8[512]       // UEFI or VirtIO-GPU raw EDID bytes (up to 4 blocks)
    disp_backings:    reserve u8[MAX_DISP_BACKINGS * DispBacking.SIZE]
    disp_backing_own: reserve u32[MAX_DISP_BACKINGS]
end

region text
    // disp_set_bus(arg0=tbl_ptr) — L5 registers DevBusTable* at boot
    align 4
    contract disp_set_bus
        inputs    abi.arg0
        outputs   none
        clobbers  abi.t0
        stack_max 0
        stack_net 0
    end
    disp_set_bus:
        do
            let ptr @ abi.arg0, t0 @ abi.t0
            addr @t0, disp_bus_ptr
            mem64[t0] = ptr
            ret
        end

    // disp_gop_init(arg0=boot_va, arg1=dr, cpu) -> ret0=err
    // Maps UEFI GOP linear framebuffer Write-Combining (MEM_ATTR_WC) and populates DevRec.
    align 4
    contract disp_gop_init
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 320
        stack_net 0
    end
    disp_gop_init:
        do
            let in_boot @ abi.arg0, in_dr @ abi.arg1
            let dr @ abi.s0, boot @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                boot = in_boot
                dr = in_dr
                t1 = boot
                t1 += bi.RubyBootInfo.fb
                a0 = mem64[t1 + bi.RubyFramebuffer.phys]
                a1 = mem64[t1 + bi.RubyFramebuffer.size]
                mem64[dr + lt.DevRec.fb_pa] = a0
                mem64[dr + lt.DevRec.cap_bytes] = a1
                t0:32 = mem32[t1 + bi.RubyFramebuffer.width]
                mem32[dr + lt.DevRec.block_bytes] = t0:32
                t0:32 = mem32[t1 + bi.RubyFramebuffer.height]
                mem32[dr + lt.DevRec.aux0] = t0:32
                t0:32 = mem32[t1 + bi.RubyFramebuffer.pitch]
                mem32[dr + lt.DevRec.aux1] = t0:32
                t0 = mem16[t1 + bi.RubyFramebuffer.bpp]
                mem32[dr + lt.DevRec.aux2] = t0:32
                t0 = mem16[t1 + bi.RubyFramebuffer.format]
                addr @t1, disp_gop_format
                mem32[t1] = t0:32

                // Harvest UEFI EDID handoff when BOOT_F_EDID is set in RubyBootInfo.flags
                t0 = mem64[boot + bi.RubyBootInfo.flags]
                t0 &= bi.BOOT_F_EDID
                if t0 ~= 0 then
                    t0 = mem64[boot + bi.RubyBootInfo.reserved0]
                    a1 = t0
                    movi @t1, 0x0000ffffffffffff
                    a1 &= t1                            // edid_pa
                    a2 = t0
                    a2 >>= 48                           // edid_len
                    if a1 ~= 0 then
                        if a2 >=u 128 then
                            if a2 <=u 512 then
                                a0 := boot
                                invoke vmm.vmm_check_ram_pa
                                if r0 ~= 0 then
                                    t0 = mem64[boot + bi.RubyBootInfo.reserved0]
                                    a1 = t0
                                    movi @t1, 0x0000ffffffffffff
                                    a1 &= t1
                                    movi @t1, typ.RUBY_HHDM_BASE
                                    a1 += t1            // src_va = edid_pa + HHDM
                                    a2 = t0
                                    a2 >>= 48           // edid_len
                                    addr @t1, disp_edid_len
                                    mem32[t1] = a2:32
                                    addr @a0, disp_edid_buf
                                    invoke smem.copy
                                end
                            end
                        end
                    end
                end

                // Map GOP framebuffer Write-Combining (MEM_ATTR_WC)
                a0 = mem64[dr + lt.DevRec.fb_pa]
                a1 = mem64[dr + lt.DevRec.cap_bytes]
                a2 = typ.MEM_ATTR_WC
                invoke vmm.vmm_map_mmio
                if r1 == err.OK then
                    mem64[dr + lt.DevRec.fb_va] = r0
                    invoke btui.btui_is_verbose
                    if r0 ~= 0 then
                        addr @a0, str_dev_gop
                        invoke serial.write_cstr
                    end
                    r0 = err.OK
                else
                    r0 := r1
                end
            end
            ret
        end

    // disp_get_edid_locked(arg0=dst_va, arg1=cap) -> ret0=bytes_copied (0..512)
    // Copies cached raw EDID bytes (UEFI or VirtIO-GPU) into caller's buffer under dev_lock.
    align 4
    contract disp_get_edid_locked
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    disp_get_edid_locked:
        do
            let in_dst @ abi.arg0, in_cap @ abi.arg1
            let n @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, abi.s0, align 16
                addr @t0, disp_edid_len
                n:32 = mem32[t0]
                if n >u 512 then
                    n = 512
                end
                if n >u in_cap then
                    n = in_cap
                end
                if n ~= 0 then
                    a0 := in_dst
                    addr @a1, disp_edid_buf
                    a2 := n
                    invoke smem.copy
                end
                r0 := n
            end
            ret
        end

    // disp_gpu_reset_state_locked() — clears cached VirtIO-GPU 2D resource state after device reset
    align 4
    contract disp_gpu_reset_state_locked
        inputs    none
        outputs   none
        clobbers  abi.t0, abi.t1
        stack_max 0
        stack_net 0
    end
    disp_gpu_reset_state_locked:
        do
            let t0 @ abi.t0, t1 @ abi.t1
            t0 = 0
            addr @t1, disp_gpu_inited
            mem32[t1] = t0:32
            addr @t1, disp_gpu_res_w
            mem32[t1] = t0:32
            addr @t1, disp_gpu_res_h
            mem32[t1] = t0:32
            addr @t1, disp_gpu_att_bid
            mem64[t1] = t0
            ret
        end

    // disp_import_backing_locked(arg0=vmo_idx, arg1=owner_pidx) -> (ret0=backing_id, ret1=err)
    // Deduplicates already-imported vmo_idx (returning ERR_EXISTS); records owning proc on new import.
    align 4
    contract disp_import_backing_locked
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 48
        stack_net 0
    end
    disp_import_backing_locked:
        do
            let in_v @ abi.arg0, in_own @ abi.arg1
            let vidx @ abi.s0, own @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                vidx = in_v
                own = in_own
                a0 := vidx
                invoke core.core_vmo_inspect            // r0 = pages_pa_va, r1 = page_count
                if r0 == 0 then
                    r1 = err.ERR_INVAL
                    goto .done
                end
                a2 := r1
                a2 <<= typ.PAGE_SHIFT                   // size_bytes (before touching a1!)
                a1 := r0                                // pages_pa_va

                // Deduplicate: reuse existing backing if this vmo_idx is already imported
                addr @t1, disp_backings
                t0 = 0
                while t0 <u MAX_DISP_BACKINGS do
                    r0:32 = mem32[t1 + DispBacking.in_use]
                    if r0:32 ~= 0 then
                        r0:32 = mem32[t1 + DispBacking.vmo_idx]
                        if r0:32 == vidx:32 then
                            r0 = mem64[t1 + DispBacking.backing_id]
                            r1 = err.ERR_EXISTS         // signal dedup hit so caller drops extra VMO ref!
                            goto .done
                        end
                    end
                    t1 += DispBacking.SIZE
                    t0 += 1
                end

                addr @t1, disp_backings
                t0 = 0
                while t0 <u MAX_DISP_BACKINGS do
                    r0:32 = mem32[t1 + DispBacking.in_use]
                    if r0:32 == 0 then
                        r0 = 1
                        mem32[t1 + DispBacking.in_use] = r0:32
                        mem32[t1 + DispBacking.vmo_idx] = vidx:32
                        mem64[t1 + DispBacking.pages_pa_va] = a1
                        mem64[t1 + DispBacking.size_bytes] = a2
                        addr @r0, disp_next_bid
                        r1 = mem64[r0]
                        r1 += 1
                        mem64[r0] = r1
                        mem64[t1 + DispBacking.backing_id] = r1
                        addr @t1, disp_backing_own
                        mem32[t1 + t0 * 4] = own:32
                        r0 := r1
                        r1 = err.OK
                        goto .done
                    end
                    t1 += DispBacking.SIZE
                    t0 += 1
                end
                r0 = 0
                r1 = err.ERR_OOM
            .done:
            end
            ret
        end

    // virtio_gpu_prep_cmd(arg0=dr, arg1=cmd_type) -> ret0=scratch_va (64B zeroed + cmd_type written at +0)
    align 4
    contract virtio_gpu_prep_cmd
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, flags
        stack_max 32
        stack_net 0
    end
    virtio_gpu_prep_cmd:
        do
            let cmd @ abi.s0, sva @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0
            frame save abi.lr, abi.s0, abi.s1, align 16
                sva = mem64[a0 + lt.DevRec.scratch_va]
                cmd = a1
                a0 := sva
                a1 = 64
                invoke smem.zero
                mem32[sva + 0] = cmd:32
                r0 := sva
            end
            ret
        end

    // virtio_gpu_cmd_locked(arg0=dr, arg1=req_len, arg2=resp_len, arg3=is_att) -> ret0=err
    // is_att==0: req @ dr.scratch_pa[0..), resp @ +0x200; is_att!=0: req @ disp_gpu_att_pa[0..), resp @ +DISP_GPU_ATT_RESP_OFF!
    align 4
    contract virtio_gpu_cmd_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
    virtio_gpu_cmd_locked:
        do
            let in_dr @ abi.arg0, in_rql @ abi.arg1, in_rsl @ abi.arg2, in_att @ abi.arg3
            let dr @ abi.s0, rsl @ abi.s1, base_pa @ abi.s2, roff @ abi.s3, base_va @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5, r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(rql_s: u64, res_s: u64), align 16
                dr = in_dr
                mem64[stack + frame.rql_s] = in_rql
                rsl = in_rsl
                if in_att == 0 then
                    base_pa = mem64[dr + lt.DevRec.scratch_pa]
                    base_va = mem64[dr + lt.DevRec.scratch_va]
                    roff = 0x200
                else
                    addr @t0, disp_gpu_att_pa
                    base_pa = mem64[t0]
                    addr @t0, disp_gpu_att_va
                    base_va = mem64[t0]
                    movi @roff, devt.DISP_GPU_ATT_RESP_OFF
                end

                // Non-coherent ARM64 DMA sync: clean req (or 256 KiB attach list) & clean+invalidate resp
                a0 := base_va
                a1 = mem64[stack + frame.rql_s]
                a2 = 1
                invoke mmio.dma_cache_sync
                a0 = base_va
                a0 += roff
                a1 := rsl
                a2 = 2
                invoke mmio.dma_cache_sync

                addr @t0, disp_bus_ptr
                t0 = mem64[t0]
                if t0 == 0 then
                    r0 = err.ERR_DEVICE_LOST
                    goto .done
                end

                a0 = mem64[dr + lt.DevRec.vq + lt.VirtqState.va]
                a3 = mem64[stack + frame.rql_s]
                a1 = 0
                a2 := base_pa
                a4 = lt.VIRTQ_DESC_F_NEXT
                a5 = 1
                t0 = mem64[t0 + lt.DevBusTable.virtio_desc_set]
                invoke_ind @t0 // advise:contract lt.cb_bus_virtio_desc_fn

                a1 = 1
                a2 = base_pa
                a2 += roff
                a3 := rsl
                a4 = lt.VIRTQ_DESC_F_WRITE
                a5 = 0
                addr @t0, disp_bus_ptr
                t0 = mem64[t0]
                t0 = mem64[t0 + lt.DevBusTable.virtio_desc_set]
                invoke_ind @t0 // advise:contract lt.cb_bus_virtio_desc_fn

                a0 := dr
                a1 = 0
                a2 = 0
                addr @t0, disp_bus_ptr
                t0 = mem64[t0]
                t0 = mem64[t0 + lt.DevBusTable.virtio_vq_kick_and_wait]
                invoke_ind @t0 // advise:contract lt.cb_bus_virtio_kaw_fn
                mem64[stack + frame.res_s] = r0

                a0 = base_va
                a0 += roff
                a1 := rsl
                a2 = 2                                  // FOR_CPU for hardware-written GPU response
                invoke mmio.dma_cache_sync
                r0 = mem64[stack + frame.res_s]
            .done:
            end
            ret
        end

    // disp_gpu_fetch_edid_locked(arg0=dr) — queries VirtIO-GPU scanout 0 EDID via GET_EDID (0x010A)
    // Requires VIRTIO_GPU_F_EDID (disp_gpu_has_edid != 0). Copies up to 512 B into disp_edid_buf.
    align 4
    contract disp_gpu_fetch_edid_locked
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 224
        stack_net 0
    end
    disp_gpu_fetch_edid_locked:
        do
            let in_dr @ abi.arg0
            let dr @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                dr = in_dr
                addr @t0, disp_gpu_has_edid
                t0:32 = mem32[t0]
                if t0:32 == 0 then
                    goto .done
                end
                a0 := dr
                a1 = 0x010a                             // VIRTIO_GPU_CMD_GET_EDID
                invoke virtio_gpu_prep_cmd              // zeroes 64 B -> scanout=0, padding=0
                a0 := dr
                a1 = 32                                 // req: 24B ctrl hdr + u32 scanout + u32 pad
                movi @a2, 1056                          // resp: 24B ctrl hdr + u32 size + u32 pad + 1024B edid
                a3 = 0
                invoke virtio_gpu_cmd_locked
                if r0 == err.OK then
                    a1 = mem64[dr + lt.DevRec.scratch_va]
                    a1 += 0x200
                    t0:32 = mem32[a1 + 0]
                    movi @t1, 0x1104                    // VIRTIO_GPU_RESP_OK_EDID
                    if t0:32 == t1:32 then
                        a2:32 = mem32[a1 + 24]          // resp.size
                        if a2 >=u 128 then
                            if a2 >u 512 then
                                a2 = 512
                            end
                            addr @t0, disp_edid_len
                            mem32[t0] = a2:32
                            addr @a0, disp_edid_buf
                            a1 += 32                    // &resp.edid[0]
                            invoke smem.copy
                        end
                    end
                end
            .done:
            end
            ret
        end

    // disp_gpu_probe_locked(arg0=dr) — queries VirtIO-GPU native scanout mode via GET_DISPLAY_INFO (0x0100)
    align 4
    contract disp_gpu_probe_locked
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    disp_gpu_probe_locked:
        do
            let in_dr @ abi.arg0
            let dr @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                dr = in_dr
                // Record whether virtio_probe_pci negotiated VIRTIO_GPU_F_EDID (bit 1 of word-0 features in dr.aux0)
                t0:32 = mem32[dr + lt.DevRec.aux0]
                t0 &= 2
                if t0 ~= 0 then
                    t0 = 1
                end
                addr @t1, disp_gpu_has_edid
                mem32[t1] = t0:32
                a0 := dr
                a1 = 0x0100
                invoke virtio_gpu_prep_cmd
                a0 := dr
                a1 = 24
                a2 = 408
                a3 = 0
                invoke virtio_gpu_cmd_locked
                t0 = 640
                t1 = 480
                if r0 == err.OK then
                    a1 = mem64[dr + lt.DevRec.scratch_va]
                    a1 += 0x200
                    a0:32 = mem32[a1 + 0]
                    movi @t0, 0x1101
                    if a0:32 == t0:32 then              // VIRTIO_GPU_RESP_OK_DISPLAY_INFO
                        t0 = 640
                        a0:32 = mem32[a1 + 40]          // pmodes[0].enabled
                        if a0:32 ~= 0 then
                            a0:32 = mem32[a1 + 32]      // pmodes[0].r.width
                            a2:32 = mem32[a1 + 36]      // pmodes[0].r.height
                            a0 >>= 1
                            a0 <<= 1                    // round odd width down to even for MODESET_COMMIT
                            if a0 >=u 640 then
                                if a2 >=u 480 then
                                    movi @t0, 7680
                                    if a0 <=u t0 then
                                        movi @t0, 4320
                                        if a2 <=u t0 then
                                            t0 := a0
                                            t0 *= a2
                                            t0 <<= 2
                                            movi @a1, devt.DISP_MAX_PAGES * typ.PAGE_SIZE
                                            if t0 <=u a1 then
                                                t0 := a0
                                                t1 := a2
                                            else
                                                t0 = 640
                                                t1 = 480
                                            end
                                        else
                                            t0 = 640
                                        end
                                    else
                                        t0 = 640
                                    end
                                end
                            end
                        end
                    else
                        t0 = 640
                    end
                end
                mem32[dr + lt.DevRec.block_bytes] = t0:32
                mem32[dr + lt.DevRec.aux0] = t1:32
                a0 := t0
                a0 <<= 2
                mem32[dr + lt.DevRec.aux1] = a0:32
                a0 *= t1
                mem64[dr + lt.DevRec.cap_bytes] = a0
                t0 = 32
                mem32[dr + lt.DevRec.aux2] = t0:32
                a0 := dr
                invoke disp_gpu_fetch_edid_locked
                invoke btui.btui_is_verbose
                if r0 ~= 0 then
                    addr @a0, str_dev_gpu
                    invoke serial.write_cstr
                end
            end
            ret
        end

    // disp_gpu_check_events_locked(arg0=dr) -> ret0=1 if scanout resolution changed, 0 otherwise
    // Handles VirtIO-GPU VIRTIO_GPU_EVENT_DISPLAY (bit 0 in devcfg_va+0) via GET_DISPLAY_INFO (0x0100).
    align 4
    contract disp_gpu_check_events_locked
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    disp_gpu_check_events_locked:
        do
            let in_dr @ abi.arg0
            let dr @ abi.s0, dcfg @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                dr = in_dr
                dcfg = mem64[dr + lt.DevRec.devcfg_va]
                if dcfg == 0 then
                    r0 = 0
                    goto .done
                end
                t0 = mem64[dr + lt.DevRec.common_va]
                if t0 == 0 then
                    r0 = 0
                    goto .done
                end

                // Check VIRTIO_GPU_EVENT_DISPLAY (bit 0 of events_read @ devcfg_va + 0)
                a0 := dcfg
                invoke mmio.mmio_read32
                r0 &= 1
                if r0 == 0 then
                    r0 = 0
                    goto .done
                end

                // Acknowledge bit 0 via events_clear @ devcfg_va + 4
                a0 = dcfg
                a0 += 4
                a1 = 1
                invoke mmio.mmio_write32

                // Refresh cached EDID on display hotplug/reconfiguration event
                a0 := dr
                invoke disp_gpu_fetch_edid_locked

                // Re-query VirtIO-GPU scanout dimensions via GET_DISPLAY_INFO (0x0100)
                a0 := dr
                a1 = 0x0100
                invoke virtio_gpu_prep_cmd
                a0 := dr
                a1 = 24
                a2 = 408
                a3 = 0
                invoke virtio_gpu_cmd_locked
                if r0 ~= err.OK then
                    r0 = 0
                    goto .done
                end

                a1 = mem64[dr + lt.DevRec.scratch_va]
                a1 += 0x200
                a0:32 = mem32[a1 + 0]
                movi @t0, 0x1101
                if a0:32 ~= t0:32 then                  // VIRTIO_GPU_RESP_OK_DISPLAY_INFO
                    r0 = 0
                    goto .done
                end
                a0:32 = mem32[a1 + 40]                  // pmodes[0].enabled
                if a0:32 == 0 then
                    r0 = 0
                    goto .done
                end

                a0:32 = mem32[a1 + 32]                  // pmodes[0].r.width
                a2:32 = mem32[a1 + 36]                  // pmodes[0].r.height
                a0 >>= 1
                a0 <<= 1                                // round odd width down to even
                if a0 <u 640 then
                    r0 = 0
                    goto .done
                end
                movi @t0, 7680
                if a0 >u t0 then
                    r0 = 0
                    goto .done
                end
                if a2 <u 480 then
                    r0 = 0
                    goto .done
                end
                movi @t0, 4320
                if a2 >u t0 then
                    r0 = 0
                    goto .done
                end
                t0 := a0
                t0 *= a2
                t0 <<= 2                                // w * h * 4
                movi @a1, devt.DISP_MAX_PAGES * typ.PAGE_SIZE
                if t0 >u a1 then
                    r0 = 0
                    goto .done
                end

                // Check if resolution actually changed vs current DevRec geometry
                t1:32 = mem32[dr + lt.DevRec.block_bytes]
                if a0:32 == t1:32 then
                    t1:32 = mem32[dr + lt.DevRec.aux0]
                    if a2:32 == t1:32 then
                        r0 = 0
                        goto .done
                    end
                end

                mem32[dr + lt.DevRec.block_bytes] = a0:32
                mem32[dr + lt.DevRec.aux0] = a2:32
                t1 := a0
                t1 <<= 2
                mem32[dr + lt.DevRec.aux1] = t1:32
                mem64[dr + lt.DevRec.cap_bytes] = t0
                r0 = 1
            .done:
            end
            ret
        end

    // disp_gpu_res_cmd_locked(arg0=dr, arg1=cmd_type(0x0102/0x0107)) -> ret0=err
    // Submits 32B VirtIO-GPU command targeting resource_id=1 (RESOURCE_UNREF / RESOURCE_DETACH_BACKING)
    align 4
    contract disp_gpu_res_cmd_locked
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 224
        stack_net 0
    end
    disp_gpu_res_cmd_locked:
        do
            let dr @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, abi.s0, align 16
                dr = a0
                invoke virtio_gpu_prep_cmd
                t0 = 1
                mem32[r0 + 24] = t0:32                  // resource_id = 1
                a0 := dr
                a1 = 32
                a2 = 24
                a3 = 0
                invoke virtio_gpu_cmd_locked
            end
            ret
        end

    // disp_modeset_locked(arg0=dr, arg1=is_commit, arg2=wh_packed, arg3=fmt) -> ret0=err
    // Handles DEV_OP_MODESET_TEST (is_commit=0) and DEV_OP_MODESET_COMMIT (is_commit=1) under dev_lock.
    align 4
    contract disp_modeset_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 288
        stack_net 0
    end
    disp_modeset_locked:
        do
            let in_dr @ abi.arg0, in_com @ abi.arg1, in_wh @ abi.arg2, in_fmt @ abi.arg3
            let dr @ abi.s0, res_e @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                dr = in_dr
                a0 = in_wh
                a0 >>= 32
                a1 = in_wh
                movi @t0, 0xffffffff
                a1 &= t0
                t0 = err.OK
                if a0 == 0 then
                    t0 = err.ERR_INVAL
                elseif a1 == 0 then
                    t0 = err.ERR_INVAL
                elseif in_fmt == 0 then
                    t0 = err.ERR_INVAL
                elseif in_fmt >u 2 then
                    t0 = err.ERR_UNSUPPORTED
                else
                    movi @t1, 7680
                    if a0 >u t1 then
                        t0 = err.ERR_RANGE
                    else
                        movi @t1, 4320
                        if a1 >u t1 then
                            t0 = err.ERR_RANGE
                        else
                            t1 = a0
                            t1 &= 1
                            if t1 ~= 0 then
                                t0 = err.ERR_INVAL      // require even width for 8-byte WC copies
                            else
                                t1 = a0
                                t1 *= a1
                                t1 <<= 2                // bytes = w * h * 4
                                movi @a2, devt.DISP_MAX_PAGES * typ.PAGE_SIZE
                                if t1 >u a2 then
                                    t0 = err.ERR_RANGE
                                end
                            end
                        end
                    end
                end
                res_e := t0
                if res_e == err.OK then
                    t1 = mem64[dr + lt.DevRec.fb_va]
                    if t1 ~= 0 then
                        // UEFI GOP: firmware mode is fixed; reject dimensions larger than native GOP
                        a2:32 = mem32[dr + lt.DevRec.block_bytes]
                        if a0 >u a2 then
                            res_e = err.ERR_UNSUPPORTED
                        end
                        a2:32 = mem32[dr + lt.DevRec.aux0]
                        if a1 >u a2 then
                            res_e = err.ERR_UNSUPPORTED
                        end
                    elseif in_com ~= 0 then
                        // VirtIO-GPU: commit new scanout geometry (tearing down old resource if size changed or resource dims mismatch!)
                        a2:32 = mem32[dr + lt.DevRec.block_bytes]
                        if a2:32 ~= a0:32 then
                            goto .gpu_remode
                        end
                        a2:32 = mem32[dr + lt.DevRec.aux0]
                        if a2:32 ~= a1:32 then
                            goto .gpu_remode
                        end
                        addr @t1, disp_gpu_inited
                        a2:32 = mem32[t1]
                        if a2:32 ~= 0 then
                            addr @t1, disp_gpu_res_w
                            a2:32 = mem32[t1]
                            if a2:32 ~= a0:32 then
                                goto .gpu_remode
                            end
                            addr @t1, disp_gpu_res_h
                            a2:32 = mem32[t1]
                            if a2:32 ~= a1:32 then
                            .gpu_remode:
                                mem32[dr + lt.DevRec.block_bytes] = a0:32
                                mem32[dr + lt.DevRec.aux0] = a1:32
                                t1 = a0
                                t1 <<= 2
                                mem32[dr + lt.DevRec.aux1] = t1:32
                                t1 *= a1
                                mem64[dr + lt.DevRec.cap_bytes] = t1
                                // Tear down prior VirtIO-GPU resource 1 if already initialized
                                addr @t1, disp_gpu_inited
                                a2:32 = mem32[t1]
                                if a2:32 ~= 0 then
                                    addr @a2, disp_gpu_att_bid
                                    t1 = mem64[a2]
                                    if t1 ~= 0 then
                                        a0 := dr
                                        a1 = 0x0107
                                        invoke disp_gpu_res_cmd_locked
                                        t1 = 0
                                        addr @a2, disp_gpu_att_bid
                                        mem64[a2] = t1
                                    end
                                    a0 := dr
                                    a1 = 0x0102
                                    invoke disp_gpu_res_cmd_locked
                                    t1 = 0
                                    addr @a2, disp_gpu_inited
                                    mem32[a2] = t1:32
                                    addr @a2, disp_gpu_res_w
                                    mem32[a2] = t1:32
                                    addr @a2, disp_gpu_res_h
                                    mem32[a2] = t1:32
                                end
                            end
                        end
                    end
                end
                r0 := res_e
            end
            ret
        end

    // disp_teardown_proc_locked(arg0=pidx, arg1=disp_dr_or_0, arg2=vdrop_ptr, arg3=ndrop) -> (ret0=new_ndrop, ret1=more)
    // Releases DispBackings owned by dying process (capped at 32 total vdrop entries), detaching VirtIO-GPU if active.
    align 4
    contract disp_teardown_proc_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    disp_teardown_proc_locked:
        do
            let pidx @ abi.arg0, ddr @ abi.arg1, vdrop @ abi.arg2, ndrop @ abi.arg3
            let idx @ abi.arg4, rec @ abi.arg5, packed @ abi.s0
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                // packed = bit0: need_detach, bit1: more
                packed = 0
                addr @rec, disp_backings
                idx = 0
                while idx <u MAX_DISP_BACKINGS do
                    t0:32 = mem32[rec + DispBacking.in_use]
                    if t0:32 ~= 0 then
                        addr @t1, disp_backing_own
                        t1:32 = mem32[t1 + idx * 4]
                        if t1:32 == pidx:32 then
                            if ndrop >=u 32 then
                                packed |= 2             // more = 1
                                break
                            end
                            addr @t1, disp_gpu_att_bid
                            t0 = mem64[t1]
                            t1 = mem64[rec + DispBacking.backing_id]
                            if t0 == t1 then
                                t0 = 0
                                addr @t1, disp_gpu_att_bid
                                mem64[t1] = t0
                                packed |= 1             // need_detach = 1
                            end
                            t0 = 0
                            mem32[rec + DispBacking.in_use] = t0:32
                            addr @t1, disp_backing_own
                            mem32[t1 + idx * 4] = t0:32
                            t1:32 = mem32[rec + DispBacking.vmo_idx]
                            mem16[vdrop + ndrop * 2] = t1
                            ndrop += 1
                        end
                    end
                    rec += DispBacking.SIZE
                    idx += 1
                end

                // Check need_detach before packing (more << 32) | ndrop into s0!
                t0 = packed
                t0 &= 1
                t1 = packed
                t1 >>= 1                                // more (0 or 1)
                if t0 ~= 0 then
                    if ddr ~= 0 then
                        r0 = mem64[ddr + lt.DevRec.common_va]
                        if r0 ~= 0 then
                            packed = t1
                            packed <<= 32
                            packed |= ndrop
                            pidx := ddr
                            ddr = 0x0107
                            invoke disp_gpu_res_cmd_locked
                            r0 = packed
                            movi @t0, 0xffffffff
                            r0 &= t0
                            r1 = packed
                            r1 >>= 32
                            goto .done
                        end
                    end
                end
                r0 := ndrop
                r1 := t1
            .done:
            end
            ret
        end

    // disp_release_backing_locked(arg0=dr, arg1=backing_id, arg2=owner_pidx) -> (ret0=vmo_idx_or_0, ret1=err)
    // Releases a single DispBacking owned by owner_pidx, detaching VirtIO-GPU backing if currently attached.
    // Note: DispBacking.pages_pa_va is borrowed from VmObjRec (via core_vmo_inspect); caller drops VMO ref outside dev_lock!
    align 4
    contract disp_release_backing_locked
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    disp_release_backing_locked:
        do
            let in_dr @ abi.arg0, in_bid @ abi.arg1, in_own @ abi.arg2
            let dr @ abi.s0, vidx @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                dr = in_dr
                if in_bid == 0 then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end

                addr @a3, disp_backings
                t0 = 0
                while t0 <u MAX_DISP_BACKINGS do
                    t1:32 = mem32[a3 + DispBacking.in_use]
                    if t1:32 ~= 0 then
                        t1 = mem64[a3 + DispBacking.backing_id]
                        if t1 == in_bid then
                            addr @a4, disp_backing_own
                            t1:32 = mem32[a4 + t0 * 4]
                            if t1:32 == in_own:32 then
                                vidx:32 = mem32[a3 + DispBacking.vmo_idx]
                                t1 = 0
                                mem32[a3 + DispBacking.in_use] = t1:32
                                mem32[a3 + DispBacking.vmo_idx] = t1:32
                                mem64[a3 + DispBacking.backing_id] = t1
                                mem64[a3 + DispBacking.pages_pa_va] = t1
                                mem64[a3 + DispBacking.size_bytes] = t1
                                mem32[a4 + t0 * 4] = t1:32

                                addr @a4, disp_gpu_att_bid
                                t1 = mem64[a4]
                                if t1 == in_bid then
                                    t1 = 0
                                    mem64[a4] = t1
                                    if dr ~= 0 then
                                        t1 = mem64[dr + lt.DevRec.common_va]
                                        if t1 ~= 0 then
                                            a0 := dr
                                            a1 = 0x0107             // RESOURCE_DETACH_BACKING
                                            invoke disp_gpu_res_cmd_locked
                                        end
                                    end
                                end
                                r0 := vidx
                                r1 = err.OK
                                goto .done
                            end
                        end
                    end
                    a3 += DispBacking.SIZE
                    t0 += 1
                end
                r0 = 0
                r1 = err.ERR_INVAL
            .done:
            end
            ret
        end

    // disp_gpu_rect_cmd_locked(arg0=dr, arg1=cmd(0x0103/0x0104/0x0105), arg2=(x<<32)|y, arg3=(w<<32)|h, arg4=byte_off) -> ret0=err
    // Submits VirtIO-GPU rect command (SET_SCANOUT / RESOURCE_FLUSH / TRANSFER_TO_HOST_2D) for resource_id=1!
    align 4
    contract disp_gpu_rect_cmd_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    disp_gpu_rect_cmd_locked:
        do
            let dr @ abi.s0, cmd @ abi.s1, xy @ abi.s2, wh @ abi.s3, boff @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                dr = a0
                cmd = a1
                xy = a2
                wh = a3
                boff = a4
                invoke virtio_gpu_prep_cmd
                t0 = xy
                t0 >>= 32
                mem32[r0 + 24] = t0:32                  // r.x
                mem32[r0 + 28] = xy:32                  // r.y
                t0 = wh
                t0 >>= 32
                mem32[r0 + 32] = t0:32                  // r.width
                mem32[r0 + 36] = wh:32                  // r.height
                t0 = 1
                a1 = 48
                if cmd == 0x0105 then
                    mem64[r0 + 40] = boff               // TRANSFER_TO_HOST_2D offset
                    mem32[r0 + 48] = t0:32              // resource_id = 1
                    a1 = 56
                elseif cmd == 0x0103 then
                    mem32[r0 + 44] = t0:32              // SET_SCANOUT resource_id = 1
                else
                    mem32[r0 + 40] = t0:32              // RESOURCE_FLUSH resource_id = 1
                end
                a0 := dr
                a2 = 24
                a3 = 0
                invoke virtio_gpu_cmd_locked
            end
            ret
        end

    // disp_mmio_copy_row(arg0=dst_mmio, arg1=src_ram, arg2=len)
    // HVF-safe MMIO/WC copy: 4x-unrolled fixed-offset single-register stores (ESR_EL2.ISV=1, never stp/writeback).
    // Caller (disp_gop_blit_locked) issues a single mmio.wmb after all rects; preserves abi.t1!
    align 4
    contract disp_mmio_copy_row
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    disp_mmio_copy_row:
        do
            let dst @ abi.arg0, src @ abi.arg1, len @ abi.arg2
            let val0 @ abi.arg3, val1 @ abi.arg4, val2 @ abi.arg5, val3 @ abi.t0

            // Align dst to 4-byte boundary with single-byte non-writeback stores
            val3 = dst
            val3 &= 3
            if val3 ~= 0 then
                while len ~= 0 do
                    val3 = dst
                    val3 &= 3
                    if val3 == 0 then
                        break
                    end
                    val0 = mem8[src]
                    mem8[dst] = val0
                    src += 1
                    dst += 1
                    len -= 1
                end
            end

            // Align dst to 8-byte boundary with a single 32-bit non-writeback store
            if len >=u 4 then
                val3 = dst
                val3 &= 7
                if val3 ~= 0 then
                    val0:32 = mem32[src]
                    mem32[dst] = val0:32
                    src += 4
                    dst += 4
                    len -= 4
                end
            end

            // Main 4x-unrolled 32-byte WC/MMIO copy loop (strictly fixed-offset single-reg str on aarch64)
            while len >=u 32 do
                val0 = mem64[src + 0]
                val1 = mem64[src + 8]
                val2 = mem64[src + 16]
                val3 = mem64[src + 24]
                mem64[dst + 0] = val0
                mem64[dst + 8] = val1
                mem64[dst + 16] = val2
                mem64[dst + 24] = val3
                src += 32
                dst += 32
                len -= 32
            end

            // Tail 8-byte WC/MMIO copy loop (strictly non-writeback str on aarch64)
            while len >=u 8 do
                val0 = mem64[src]
                mem64[dst] = val0
                src += 8
                dst += 8
                len -= 8
            end

            // Trailing 4 bytes
            if len >=u 4 then
                val0:32 = mem32[src]
                mem32[dst] = val0:32
                src += 4
                dst += 4
                len -= 4
            end

            // Trailing 1..3 bytes
            while len ~= 0 do
                val0 = mem8[src]
                mem8[dst] = val0
                src += 1
                dst += 1
                len -= 1
            end

            ret
        end

    // disp_mmio_copy_row_bgr(arg0=dst_mmio, arg1=src_ram, arg2=len)
    // HVF-safe 64-bit (2 pixels/store) + 32-bit tail non-writeback (ESR_EL2.ISV=1) R<->B swizzle copy for FB_FMT_XBGR8888.
    // Caller (disp_gop_blit_locked) issues a single mmio.wmb after all rects; preserves abi.t1!
    align 4
    contract disp_mmio_copy_row_bgr
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.t0, flags
        stack_max 16
        stack_net 0
    end
    disp_mmio_copy_row_bgr:
        do
            let dst @ abi.arg0, src @ abi.arg1, len @ abi.arg2
            let px @ abi.arg3, acc @ abi.arg4, tmp @ abi.arg5, mask @ abi.t0, bmask @ abi.s0

            frame save abi.s0, align 16
                movi @mask, 0xff00ff00ff00ff00
                movi @bmask, 0x000000ff000000ff

                // Align 4-byte-aligned dst to 8-byte boundary with 1 swizzled pixel before 64-bit loop
                if len >=u 4 then
                    tmp = dst
                    tmp &= 7
                    if tmp == 4 then
                        px:32 = mem32[src]
                        acc = px
                        acc &= mask
                        tmp = px
                        tmp &= bmask
                        tmp <<= 16
                        acc |= tmp
                        px >>= 16
                        px &= bmask
                        acc |= px
                        mem32[dst] = acc:32
                        src += 4
                        dst += 4
                        len -= 4
                    end
                end

                // Main 64-bit 2-pixel swizzle loop (strictly single-reg non-writeback str on aarch64)
                while len >=u 8 do
                    px = mem64[src]
                    acc = px
                    acc &= mask                         // preserve A1, G1, A0, G0
                    tmp = px
                    tmp &= bmask                        // B1@32, B0@0
                    tmp <<= 16                          // B1@48, B0@16
                    acc |= tmp
                    px >>= 16                           // R1@32, R0@0 (+ upper bits)
                    px &= bmask                         // R1@32, R0@0
                    acc |= px
                    mem64[dst] = acc
                    src += 8
                    dst += 8
                    len -= 8
                end

                // Trailing 1 pixel (4 bytes)
                if len >=u 4 then
                    px:32 = mem32[src]
                    acc = px
                    acc &= mask
                    tmp = px
                    tmp &= bmask
                    tmp <<= 16
                    acc |= tmp
                    px >>= 16
                    px &= bmask
                    acc |= px
                    mem32[dst] = acc:32
                    src += 4
                    dst += 4
                    len -= 4
                end

                // Trailing 1..3 bytes
                while len ~= 0 do
                    px = mem8[src]
                    mem8[dst] = px
                    src += 1
                    dst += 1
                    len -= 1
                end
            end
            ret
        end

    // disp_gop_blit_locked(arg0=dr, arg1=bk, arg2=preq_ptr, arg3=dmg_ptr, arg4=dmg_cnt)
    // Multi-page per-rect scanline blitter from VMO backing pages into UEFI GOP WC framebuffer.
    align 4
    contract disp_gop_blit_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    disp_gop_blit_locked:
        do
            let in_dr @ abi.arg0, in_bk @ abi.arg1, in_req @ abi.arg2, in_dmg @ abi.arg3, in_dcnt @ abi.arg4
            let y @ abi.s0, src_off @ abi.s1, dst_va @ abi.s2, rem @ abi.s3, pages_va @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(fb_va: u64, fb_cap: u64, fb_pitch: u64, req_stride: u64, req_boff: u64, max_w: u64, max_h: u64, dmg_p: u64, dmg_n: u64, ri: u64, rx_b: u64, rw_b: u64, y_end: u64, is_bgr: u64, row_src: u64, row_dst: u64, row_fb_end: u64), align 16
                addr @t0, disp_gop_format
                t1:32 = mem32[t0]
                t0 = 0
                if t1:32 == bi.FB_FMT_XBGR8888 then
                    t0 = 1
                end
                mem64[stack + frame.is_bgr] = t0
                t0 = mem64[in_dr + lt.DevRec.fb_va]
                if t0 == 0 then
                    goto .done
                end
                mem64[stack + frame.fb_va] = t0
                t0 = mem64[in_dr + lt.DevRec.cap_bytes]
                mem64[stack + frame.fb_cap] = t0
                t0:32 = mem32[in_dr + lt.DevRec.aux1]   // fb_pitch
                if t0 == 0 then
                    goto .done
                end
                mem64[stack + frame.fb_pitch] = t0
                t1:32 = mem32[in_dr + lt.DevRec.aux0]   // fb_h
                if t1 == 0 then
                    goto .done
                end

                pages_va = mem64[in_bk + DispBacking.pages_pa_va]
                mem64[stack + frame.dmg_p] = in_dmg
                mem64[stack + frame.dmg_n] = in_dcnt

                // max_h = min(req.height, fb_h)
                a3:32 = mem32[in_req + devt.PresentReq.height]
                if a3 >u t1 then
                    a3 = t1
                end
                mem64[stack + frame.max_h] = a3

                // req_stride & req_boff
                a3:32 = mem32[in_req + devt.PresentReq.stride_bytes]
                mem64[stack + frame.req_stride] = a3
                t1 = mem64[in_req + devt.PresentReq.byte_offset]
                mem64[stack + frame.req_boff] = t1

                // max_w (in pixels) = min(req.width, fb_w, req_stride>>2, fb_pitch>>2)
                t1:32 = mem32[in_req + devt.PresentReq.width]
                a2 = a3
                a2 >>= 2
                if t1 >u a2 then
                    t1 = a2
                end
                a2 = t0
                a2 >>= 2
                if t1 >u a2 then
                    t1 = a2
                end
                a2:32 = mem32[in_dr + lt.DevRec.block_bytes] // fb_w
                if a2 ~= 0 then
                    if t1 >u a2 then
                        t1 = a2
                    end
                end
                if t1 == 0 then
                    goto .done
                end
                mem64[stack + frame.max_w] = t1

                // Loop over damage rects (or 1 full-frame rect if dmg_n == 0)
                t0 = 0
                mem64[stack + frame.ri] = t0
            .rect_loop:
                a0 = mem64[stack + frame.dmg_n]
                if a0 == 0 then
                    t0 = 0
                    mem64[stack + frame.rx_b] = t0
                    t1 = mem64[stack + frame.max_w]
                    t1 <<= 2
                    mem64[stack + frame.rw_b] = t1
                    y = 0
                    t1 = mem64[stack + frame.max_h]
                    mem64[stack + frame.y_end] = t1
                else
                    t0 = mem64[stack + frame.ri]
                    if t0 >=u a0 then
                        goto .done_rects
                    end
                    t0 <<= 4                            // * RectU32.SIZE (16)
                    t1 = mem64[stack + frame.dmg_p]
                    t0 += t1
                    a0:32 = mem32[t0 + devt.RectU32.x]
                    a1:32 = mem32[t0 + devt.RectU32.y]
                    a2:32 = mem32[t0 + devt.RectU32.w]
                    a3:32 = mem32[t0 + devt.RectU32.h]
                    t0 = mem64[stack + frame.max_w]
                    if a0 >=u t0 then
                        goto .next_rect
                    end
                    t1 = mem64[stack + frame.max_h]
                    if a1 >=u t1 then
                        goto .next_rect
                    end
                    if a2 == 0 then
                        goto .next_rect
                    end
                    if a3 == 0 then
                        goto .next_rect
                    end
                    t0 -= a0
                    if a2 >u t0 then
                        a2 := t0
                    end
                    t1 -= a1
                    if a3 >u t1 then
                        a3 := t1
                    end
                    // Align rx down to even pixel for fast 8-byte WC copies (expanding rw by 1 if needed)
                    t0 = a0
                    t0 &= 1
                    if t0 ~= 0 then
                        a0 -= 1
                        a2 += 1
                    end
                    a0 <<= 2
                    mem64[stack + frame.rx_b] = a0
                    a2 <<= 2
                    mem64[stack + frame.rw_b] = a2
                    y := a1
                    a1 += a3
                    mem64[stack + frame.y_end] = a1
                end

                // Hoist initial row offsets & bounds out of per-row loop (zero multiplies per scanline!)
                t0 = y
                t1 = mem64[stack + frame.req_stride]
                t0 *= t1
                t1 = mem64[stack + frame.req_boff]
                t0 += t1
                t1 = mem64[stack + frame.rx_b]
                t0 += t1
                mem64[stack + frame.row_src] = t0

                t0 = y
                t1 = mem64[stack + frame.fb_pitch]
                t0 *= t1
                t1 = mem64[stack + frame.fb_va]
                t0 += t1
                t1 = mem64[stack + frame.rx_b]
                t0 += t1
                mem64[stack + frame.row_dst] = t0

                t0 = y
                t0 += 1
                t1 = mem64[stack + frame.fb_pitch]
                t0 *= t1
                mem64[stack + frame.row_fb_end] = t0

                t0 = mem64[stack + frame.y_end]
                while y <u t0 do
                    // Bounds check: (y + 1) * fb_pitch <= fb_cap
                    t0 = mem64[stack + frame.row_fb_end]
                    t1 = mem64[stack + frame.fb_cap]
                    if t0 >u t1 then
                        break
                    end

                    src_off = mem64[stack + frame.row_src]
                    dst_va = mem64[stack + frame.row_dst]
                    rem = mem64[stack + frame.rw_b]
                    while rem ~= 0 do
                        a0 = src_off
                        a0 >>= typ.PAGE_SHIFT           // pg = src_off >> 12
                        a1 = src_off
                        a1 &= 4095                      // poff = src_off & 4095
                        movi @a2, 4096
                        a2 -= a1                        // 4096 - poff
                        if rem <u a2 then
                            a2 = rem
                        end                             // a2 = chunk

                        // src_va = RUBY_HHDM_BASE + pages_pa_va[pg] + poff
                        a1 = mem64[pages_va + a0 * 8]
                        movi @t0, typ.RUBY_HHDM_BASE
                        a1 += t0
                        t0 = src_off
                        t0 &= 4095
                        a1 += t0                        // a1 = src_va
                        a0 := dst_va
                        t1 := a2                        // preserve chunk across row copy!
                        t0 = mem64[stack + frame.is_bgr]
                        if t0 ~= 0 then
                            invoke disp_mmio_copy_row_bgr
                        else
                            invoke disp_mmio_copy_row
                        end

                        src_off += t1
                        dst_va += t1
                        rem -= t1
                    end

                    // Incremental per-row stride advance
                    t0 = mem64[stack + frame.row_src]
                    t1 = mem64[stack + frame.req_stride]
                    t0 += t1
                    mem64[stack + frame.row_src] = t0

                    t0 = mem64[stack + frame.row_dst]
                    t1 = mem64[stack + frame.fb_pitch]
                    t0 += t1
                    mem64[stack + frame.row_dst] = t0

                    t0 = mem64[stack + frame.row_fb_end]
                    t0 += t1
                    mem64[stack + frame.row_fb_end] = t0

                    y += 1
                    t0 = mem64[stack + frame.y_end]
                end

            .next_rect:
                t0 = mem64[stack + frame.dmg_n]
                if t0 ~= 0 then
                    t1 = mem64[stack + frame.ri]
                    t1 += 1
                    mem64[stack + frame.ri] = t1
                    goto .rect_loop
                end

            .done_rects:
                invoke mmio.wmb
            .done:
            end
            ret
        end

    // disp_gpu_submit_batch_locked(arg0=dr, arg1=count) -> ret0=err
    // Submits count (1..17) VirtIO-GPU commands staged in dr.scratch_va:
    //   requests[k]  @ scratch + k * 64         (0x000..0x43F, 56B for TRANSFER_TO_HOST_2D else 48B)
    //   responses[k] @ scratch + 0x800 + k * 32 (0x800..0xA1F, 24B each; 2 KiB cache-line separation)
    // Issues 1 VMEXIT total when 2 * count <= vq[0].qsize, or chunks safely to (qsize >> 1) for small hardware queues.
    align 4
    contract disp_gpu_submit_batch_locked
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    disp_gpu_submit_batch_locked:
        do
            let in_dr @ abi.arg0, in_cnt @ abi.arg1
            let dr @ abi.s0, cnt @ abi.s1, base @ abi.s2, max_b @ abi.s3, n @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(spa: u64, sva: u64, qva: u64, bus: u64, k: u64), align 16
                dr = in_dr
                cnt = in_cnt
                if cnt == 0 then
                    r0 = err.OK
                    goto .done
                end
                if cnt >u 17 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                addr @t0, disp_bus_ptr
                t0 = mem64[t0]
                if t0 == 0 then
                    r0 = err.ERR_DEVICE_LOST
                    goto .done
                end
                mem64[stack + frame.bus] = t0

                t0 = mem64[dr + lt.DevRec.scratch_pa]
                mem64[stack + frame.spa] = t0
                t0 = mem64[dr + lt.DevRec.scratch_va]
                mem64[stack + frame.sva] = t0
                t0 = mem64[dr + lt.DevRec.vq + lt.VirtqState.va]
                mem64[stack + frame.qva] = t0

                max_b:32 = mem32[dr + lt.DevRec.vq + lt.VirtqState.qsize]
                if max_b == 0 then
                    max_b = lt.VIRTQ_SIZE
                end
                max_b >>= 1                             // max 2-desc chains per kick = qsize / 2
                if max_b == 0 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end

                base = 0
                while base <u cnt do
                    n = cnt
                    n -= base
                    if n >u max_b then
                        n := max_b
                    end

                    // 1. Pre-kick DMA sync: clean requests (FOR_DEV) + clean/invalidate responses (FOR_CPU)
                    a0 = base
                    a0 <<= 6                            // base * 64
                    t0 = mem64[stack + frame.sva]
                    a0 += t0
                    a1 = n
                    a1 <<= 6                            // n * 64
                    a2 = 1                              // FOR_DEV
                    invoke mmio.dma_cache_sync

                    a0 = base
                    a0 <<= 5                            // base * 32
                    a0 += 0x800
                    t0 = mem64[stack + frame.sva]
                    a0 += t0
                    a1 = n
                    a1 <<= 5                            // n * 32
                    a2 = 2                              // FOR_CPU
                    invoke mmio.dma_cache_sync

                    // 2. Populate 2 * n chained descriptors (2*k -> 2*k+1)
                    t0 = 0
                    mem64[stack + frame.k] = t0
                    while t0 <u n do
                        t1 = base
                        t1 += t0                        // idx = base + k
                        a2 = t1
                        a2 <<= 6                        // idx * 64
                        a3 = mem64[stack + frame.sva]
                        a3 += a2
                        a4:32 = mem32[a3 + 0]           // cmd_type
                        a3 = 48
                        if a4:32 == 0x0105 then
                            a3 = 56                     // TRANSFER_TO_HOST_2D is 56B; RESOURCE_FLUSH is 48B
                        end
                        a4 = mem64[stack + frame.spa]
                        a2 += a4                        // req_pa = spa + idx * 64
                        a0 = mem64[stack + frame.qva]
                        a1 = t0
                        a1 <<= 1                        // desc 2*k
                        a4 = lt.VIRTQ_DESC_F_NEXT
                        a5 = a1
                        a5 += 1                         // next = 2*k + 1
                        t1 = mem64[stack + frame.bus]
                        t1 = mem64[t1 + lt.DevBusTable.virtio_desc_set]
                        invoke_ind @t1 // advise:contract lt.cb_bus_virtio_desc_fn

                        t0 = mem64[stack + frame.k]
                        a1 = t0
                        a1 <<= 1
                        a1 += 1                         // desc 2*k + 1
                        a2 = base
                        a2 += t0
                        a2 <<= 5                        // idx * 32
                        a2 += 0x800
                        a3 = mem64[stack + frame.spa]
                        a2 += a3                        // resp_pa = spa + 0x800 + idx * 32
                        a0 = mem64[stack + frame.qva]
                        a3 = 24                         // virtio_gpu_ctrl_hdr
                        a4 = lt.VIRTQ_DESC_F_WRITE
                        a5 = 0
                        t1 = mem64[stack + frame.bus]
                        t1 = mem64[t1 + lt.DevBusTable.virtio_desc_set]
                        invoke_ind @t1 // advise:contract lt.cb_bus_virtio_desc_fn

                        t0 = mem64[stack + frame.k]
                        t0 += 1
                        mem64[stack + frame.k] = t0
                    end

                    // 3. Single batched kick + wait for all n completions (1 VMEXIT!)
                    a0 := dr
                    a1 = 0
                    a2 := n
                    t0 = mem64[stack + frame.bus]
                    t0 = mem64[t0 + lt.DevBusTable.virtio_vq_kick_and_wait_n]
                    invoke_ind @t0 // advise:contract lt.cb_bus_virtio_kaw_fn
                    if r0 ~= err.OK then
                        goto .done
                    end

                    // 4. Post-completion DMA sync for hardware-written responses
                    a0 = base
                    a0 <<= 5
                    a0 += 0x800
                    t0 = mem64[stack + frame.sva]
                    a0 += t0
                    a1 = n
                    a1 <<= 5
                    a2 = 2                              // FOR_CPU
                    invoke mmio.dma_cache_sync

                    // 5. Verify all n VirtIO-GPU response headers == VIRTIO_GPU_RESP_OK_NODATA (0x1100)
                    a0 = base
                    a0 <<= 5
                    a0 += 0x800
                    t0 = mem64[stack + frame.sva]
                    a0 += t0
                    a1 = 0
                    movi @t1, 0x1100
                    while a1 <u n do
                        t0:32 = mem32[a0 + 0]
                        if t0:32 ~= t1:32 then
                            r0 = err.ERR_IO
                            goto .done
                        end
                        a0 += 32
                        a1 += 1
                    end

                    base += n
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    // disp_gpu_present_locked(arg0=dr, arg1=bk, arg2=preq_ptr, arg3=dmg_ptr, arg4=dmg_cnt, cpu) -> ret0=err
    // Dynamic-mode multi-page VirtIO-GPU 2D backing attachment + batched TRANSFER_TO_HOST_2D + bounding-box RESOURCE_FLUSH.
    align 4
    contract disp_gpu_present_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 464
        stack_net 0
    end
    disp_gpu_present_locked:
        do
            let in_dr @ abi.arg0, in_bk @ abi.arg1, in_req @ abi.arg2, in_dmg @ abi.arg3, in_dcnt @ abi.arg4
            let dr @ abi.s0, bk @ abi.s1, req @ abi.s2, gw @ abi.s3, gh @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(dmg_p: u64, dmg_n: u64, disp_w: u64, disp_h: u64, ri: u64, bx0: u64, by0: u64, bx1: u64, by1: u64, bcnt: u64), align 16
                dr = in_dr
                bk = in_bk
                req = in_req
                mem64[stack + frame.dmg_p] = in_dmg
                mem64[stack + frame.dmg_n] = in_dcnt

                t0:32 = mem32[dr + lt.DevRec.block_bytes]
                if t0 == 0 then
                    t0 = 640
                end
                mem64[stack + frame.disp_w] = t0
                t1:32 = mem32[dr + lt.DevRec.aux0]
                if t1 == 0 then
                    t1 = 480
                end
                mem64[stack + frame.disp_h] = t1

                // Partial damage on VirtIO-GPU requires resource-matching stride (req.stride_bytes == disp_w * 4)!
                if in_dcnt ~= 0 then
                    a0:32 = mem32[req + devt.PresentReq.stride_bytes]
                    a1 = t0
                    a1 <<= 2
                    if a0 ~= a1 then
                        r0 = err.ERR_INVAL
                        goto .done
                    end
                end

                // One-time GPU 2D init (or re-init after MODESET_COMMIT): reuse 256 KiB attach DMA buffer!
                addr @t0, disp_gpu_inited
                t1:32 = mem32[t0]
                if t1:32 == 0 then
                    addr @t0, disp_gpu_att_pa
                    t1 = mem64[t0]
                    if t1 == 0 then
                        a0 = 6                              // order-6 = 64 contiguous pages (256 KiB -> up to 16360 backing pages / 5K!)
                        a1 = 0
                        invoke pmm.pmm_alloc_order
                        if r1 ~= err.OK then
                            r0 := r1
                            goto .done
                        end
                        addr @t0, disp_gpu_att_pa
                        mem64[t0] = r0
                        movi @t1, typ.RUBY_HHDM_BASE
                        r0 += t1
                        addr @t0, disp_gpu_att_va
                        mem64[t0] = r0
                    end

                    // 1. RESOURCE_CREATE_2D (0x0101, res_id=1, fmt=2 B8G8R8X8_UNORM, disp_w x disp_h)
                    a0 := dr
                    a1 = 0x0101
                    invoke virtio_gpu_prep_cmd
                    t0 = 1
                    mem32[r0 + 24] = t0:32                  // resource_id = 1
                    t0 = 2
                    mem32[r0 + 28] = t0:32                  // B8G8R8X8_UNORM
                    t0 = mem64[stack + frame.disp_w]
                    mem32[r0 + 32] = t0:32
                    t0 = mem64[stack + frame.disp_h]
                    mem32[r0 + 36] = t0:32
                    a0 := dr
                    a1 = 40
                    a2 = 24
                    a3 = 0
                    invoke virtio_gpu_cmd_locked
                    if r0 ~= err.OK then
                        goto .done
                    end

                    addr @t0, disp_gpu_res_w
                    t1 = mem64[stack + frame.disp_w]
                    mem32[t0] = t1:32
                    addr @t0, disp_gpu_res_h
                    t1 = mem64[stack + frame.disp_h]
                    mem32[t0] = t1:32
                    addr @t0, disp_gpu_inited
                    t1 = 1
                    mem32[t0] = t1:32
                end

                // Re-attach backing only when backing_id changes
                t0 = mem64[bk + DispBacking.backing_id]
                addr @t1, disp_gpu_att_bid
                t1 = mem64[t1]
                if t0 ~= t1 then
                    if t1 ~= 0 then
                        // RESOURCE_DETACH_BACKING (0x0107, res_id=1)
                        a0 := dr
                        a1 = 0x0107
                        invoke disp_gpu_res_cmd_locked
                        t0 = 0
                        addr @t1, disp_gpu_att_bid
                        mem64[t1] = t0
                        if r0 ~= err.OK then
                            goto .done
                        end
                    end

                    // RESOURCE_ATTACH_BACKING (0x0106) with all backing pages (up to DISP_MAX_PAGES)
                    gw = mem64[bk + DispBacking.size_bytes]
                    gw >>= typ.PAGE_SHIFT                   // npages
                    movi @t0, devt.DISP_MAX_PAGES
                    if gw >u t0 then
                        r0 = err.ERR_RANGE
                        goto .done
                    end

                    addr @t0, disp_gpu_att_va
                    a0 = mem64[t0]
                    a1 = 32
                    invoke smem.zero
                    addr @t0, disp_gpu_att_va
                    a1 = mem64[t0]
                    t0 = 0x0106
                    mem32[a1 + 0] = t0:32
                    t0 = 1
                    mem32[a1 + 24] = t0:32                  // resource_id = 1
                    mem32[a1 + 28] = gw:32                  // nr_entries = npages

                    a1 += 32                                // ent = disp_gpu_att_va + 32
                    gh = mem64[bk + DispBacking.pages_pa_va]
                    a2 = 0
                    while a2 <u gw do
                        t0 = mem64[gh + a2 * 8]             // pages_pa[i]
                        mem64[a1 + 0] = t0
                        movi @t0, 4096
                        mem32[a1 + 8] = t0:32               // length = 4096
                        t0 = 0
                        mem32[a1 + 12] = t0:32              // padding = 0
                        a1 += 16
                        a2 += 1
                    end

                    a1 = gw
                    a1 <<= 4                                // npages * 16
                    a1 += 32                                // 32 + npages * 16
                    a0 := dr
                    a2 = 24
                    a3 = 1
                    invoke virtio_gpu_cmd_locked
                    if r0 ~= err.OK then
                        goto .done
                    end

                    t0 = mem64[bk + DispBacking.backing_id]
                    addr @t1, disp_gpu_att_bid
                    mem64[t1] = t0

                    // SET_SCANOUT (0x0103) AFTER RESOURCE_ATTACH_BACKING
                    a0 := dr
                    a1 = 0x0103
                    a2 = 0
                    a3 = mem64[stack + frame.disp_w]
                    a3 <<= 32
                    t0 = mem64[stack + frame.disp_h]
                    a3 |= t0
                    a4 = 0
                    invoke disp_gpu_rect_cmd_locked
                    if r0 ~= err.OK then
                        goto .done
                    end
                end

                // Compute copy_w = min(req.width, disp_w), copy_h = min(req.height, disp_h)
                gw:32 = mem32[req + devt.PresentReq.width]
                t0 = mem64[stack + frame.disp_w]
                if gw >u t0 then
                    gw := t0
                end
                gh:32 = mem32[req + devt.PresentReq.height]
                t0 = mem64[stack + frame.disp_h]
                if gh >u t0 then
                    gh := t0
                end

                t0 = mem64[stack + frame.dmg_n]
                if t0 == 0 then
                    // Legacy full-frame: batch TRANSFER_TO_HOST_2D + RESOURCE_FLUSH into 1 VMEXIT!
                    a0 = mem64[dr + lt.DevRec.scratch_va]
                    a1 = 128
                    invoke smem.zero
                    a0 = mem64[dr + lt.DevRec.scratch_va]
                    t0 = 0x0105
                    mem32[a0 + 0] = t0:32
                    mem32[a0 + 32] = gw:32
                    mem32[a0 + 36] = gh:32
                    t0 = mem64[req + devt.PresentReq.byte_offset]
                    mem64[a0 + 40] = t0
                    t0 = 1
                    mem32[a0 + 48] = t0:32              // resource_id = 1

                    a0 += 64
                    t0 = 0x0104
                    mem32[a0 + 0] = t0:32
                    mem32[a0 + 32] = gw:32
                    mem32[a0 + 36] = gh:32
                    t0 = 1
                    mem32[a0 + 40] = t0:32              // resource_id = 1

                    a0 := dr
                    a1 = 2
                    invoke disp_gpu_submit_batch_locked
                    goto .done
                end

                // Batched per-rect TRANSFER_TO_HOST_2D + single bounding-box RESOURCE_FLUSH in dr.scratch_va!
                a1 = t0
                a1 += 1
                a1 <<= 6                                // (dmg_n + 1) * 64 bytes
                a0 = mem64[dr + lt.DevRec.scratch_va]
                invoke smem.zero

                mem64[stack + frame.bx0] = gw
                mem64[stack + frame.by0] = gh
                t0 = 0
                mem64[stack + frame.bx1] = t0
                mem64[stack + frame.by1] = t0
                mem64[stack + frame.ri] = t0
                mem64[stack + frame.bcnt] = t0

            .gpu_dmg_loop:
                t0 = mem64[stack + frame.ri]
                t1 = mem64[stack + frame.dmg_n]
                if t0 >=u t1 then
                    goto .gpu_dmg_flush
                end
                t0 <<= 4
                t1 = mem64[stack + frame.dmg_p]
                t0 += t1
                a0:32 = mem32[t0 + devt.RectU32.x]
                a1:32 = mem32[t0 + devt.RectU32.y]
                a2:32 = mem32[t0 + devt.RectU32.w]
                a3:32 = mem32[t0 + devt.RectU32.h]
                if a0 >=u gw then
                    goto .gpu_dmg_next
                end
                if a1 >=u gh then
                    goto .gpu_dmg_next
                end
                if a2 == 0 then
                    goto .gpu_dmg_next
                end
                if a3 == 0 then
                    goto .gpu_dmg_next
                end
                t0 = gw
                t0 -= a0
                if a2 >u t0 then
                    a2 := t0
                end
                t1 = gh
                t1 -= a1
                if a3 >u t1 then
                    a3 := t1
                end

                // Expand flush bounding box
                t0 = mem64[stack + frame.bx0]
                if a0 <u t0 then
                    mem64[stack + frame.bx0] = a0
                end
                t0 = mem64[stack + frame.by0]
                if a1 <u t0 then
                    mem64[stack + frame.by0] = a1
                end
                t0 = a0
                t0 += a2
                t1 = mem64[stack + frame.bx1]
                if t0 >u t1 then
                    mem64[stack + frame.bx1] = t0
                end
                t0 = a1
                t0 += a3
                t1 = mem64[stack + frame.by1]
                if t0 >u t1 then
                    mem64[stack + frame.by1] = t0
                end

                // Stage TRANSFER_TO_HOST_2D (0x0105) at dr.scratch_va + bcnt * 64
                t0:32 = mem32[req + devt.PresentReq.stride_bytes]
                a4 = a1
                a4 *= t0
                t1 = a0
                t1 <<= 2
                a4 += t1
                t0 = mem64[req + devt.PresentReq.byte_offset]
                a4 += t0                                // offset = boff + y * stride + x * 4

                t0 = mem64[stack + frame.bcnt]
                t1 = t0
                t1 += 1
                mem64[stack + frame.bcnt] = t1
                t0 <<= 6                                // bcnt * 64
                t1 = mem64[dr + lt.DevRec.scratch_va]
                t0 += t1                                // slot_va
                t1 = 0x0105
                mem32[t0 + 0] = t1:32
                mem32[t0 + 24] = a0:32                  // r.x
                mem32[t0 + 28] = a1:32                  // r.y
                mem32[t0 + 32] = a2:32                  // r.width
                mem32[t0 + 36] = a3:32                  // r.height
                mem64[t0 + 40] = a4                     // offset
                t1 = 1
                mem32[t0 + 48] = t1:32                  // resource_id = 1

            .gpu_dmg_next:
                t0 = mem64[stack + frame.ri]
                t0 += 1
                mem64[stack + frame.ri] = t0
                goto .gpu_dmg_loop

            .gpu_dmg_flush:
                t0 = mem64[stack + frame.bcnt]
                if t0 == 0 then
                    r0 = err.OK
                    goto .done
                end
                a0 = mem64[stack + frame.bx0]
                a2 = mem64[stack + frame.bx1]
                a1 = mem64[stack + frame.by0]
                a3 = mem64[stack + frame.by1]
                if a2 <=u a0 then
                    r0 = err.OK
                    goto .done
                end
                if a3 <=u a1 then
                    r0 = err.OK
                    goto .done
                end
                a2 -= a0                                // flush_w
                a3 -= a1                                // flush_h

                // Append bounding-box RESOURCE_FLUSH (0x0104) at dr.scratch_va + bcnt * 64
                t1 = t0
                t1 <<= 6
                a4 = mem64[dr + lt.DevRec.scratch_va]
                t1 += a4
                a4 = 0x0104
                mem32[t1 + 0] = a4:32
                mem32[t1 + 24] = a0:32                  // bx0
                mem32[t1 + 28] = a1:32                  // by0
                mem32[t1 + 32] = a2:32                  // flush_w
                mem32[t1 + 36] = a3:32                  // flush_h
                a4 = 1
                mem32[t1 + 40] = a4:32                  // resource_id = 1

                a0 := dr
                a1 = t0
                a1 += 1                                 // M = N + 1 <= 17
                invoke disp_gpu_submit_batch_locked
            .done:
            end
            ret
        end

    // disp_submit_present(arg0=pt_i, arg1=sidx, arg2=ent_ptr, cpu) -> ret0=err
    // Validates PresentReq, rejects PRESENT_REQUIRE_DIRECT, reserves 2 CQ credits upfront,
    // executes real GOP WC copy or VirtIO-GPU 2D transfer+flush, posts honest PORT_EV_PRESENT_FB + PORT_EV_BUF_RELEASE!
    align 4
    contract disp_submit_present
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 1024
        stack_net 0
    end
    disp_submit_present:
        do
            let in_pt @ abi.arg0, in_si @ abi.arg1, in_ep @ abi.arg2
            let pt_i @ abi.s0, sidx @ abi.s1, uk @ abi.s2, saved @ abi.s3, pid @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(preq: u8[64], dmg_rects: u8[256], io_e: u64, dr_s: u64, bk_s: u64, dcnt_s: u64, dmg_va_s: u64), align 16
                pt_i = in_pt
                sidx = in_si
                uk = mem64[in_ep + ipc.IoSubmitEntry.user_key]

                // 1. Copy 64B PresentReq from user VA (carried in ent.buf_off!)
                addr_stack @a0, frame.preq
                a1 = mem64[in_ep + ipc.IoSubmitEntry.buf_off]
                a2 = devt.PresentReq.SIZE
                invoke uacc.copy_from_user
                if r0 ~= err.OK then
                    goto .done
                end

                // 2. Validate PresentReq honesty & geometry bounds
                addr_stack @t0, frame.preq
                t1:32 = mem32[t0 + devt.PresentReq.flags]
                t1 &= devt.PRESENT_REQUIRE_DIRECT
                if t1 ~= 0 then
                    goto .unsup
                end
                t1:32 = mem32[t0 + devt.PresentReq.damage_count]
                if t1:32 >u 16 then
                    goto .inval
                end
                mem64[stack + frame.dcnt_s] = t1
                a0 = 0
                mem64[stack + frame.dmg_va_s] = a0
                if t1 ~= 0 then
                    a1 = mem64[t0 + devt.PresentReq.damage_ptr]
                    if a1 == 0 then
                        goto .inval
                    end
                    a2 = t1
                    a2 <<= 4                            // dcnt * RectU32.SIZE (16)
                    addr_stack @a0, frame.dmg_rects
                    mem64[stack + frame.dmg_va_s] = a0
                    invoke uacc.copy_from_user
                    if r0 ~= err.OK then
                        goto .done
                    end
                    addr_stack @t0, frame.preq
                end
                t1 = mem16[t0 + devt.PresentReq.format]
                if t1 == 0 then
                    goto .inval
                end
                if t1 >u 2 then
                .unsup:
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end
                a0:32 = mem32[t0 + devt.PresentReq.width]
                a1:32 = mem32[t0 + devt.PresentReq.height]
                a2:32 = mem32[t0 + devt.PresentReq.stride_bytes]
                if a0:32 == 0 then
                    goto .inval
                end
                if a1:32 == 0 then
                    goto .inval
                end
                t1 = a0
                t1 <<= 2                                // width * 4
                if a2 <u t1 then
                .inval:
                    r0 = err.ERR_INVAL
                    goto .done
                end

                // 3. Reserve TWO CQ credits upfront (PORT_EV_PRESENT_FB + PORT_EV_BUF_RELEASE -> ERR_AGAIN if < 2!)
                pid = mem64[t0 + devt.PresentReq.present_id]
                a0 := pt_i
                a1 = 2
                a2 := pid
                invoke core.core_port_reserve_credits
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                pid := r0

                // 4. Execute GOP WC pixel copy or VirtIO-GPU 2D transfer+flush under dev_lock!
                addr @t0, disp_bus_ptr
                t0 = mem64[t0]
                if t0 == 0 then
                    r0 = err.ERR_DEVICE_LOST
                    goto .done
                end
                t0 = mem64[t0 + lt.DevBusTable.lock_take]
                invoke_ind @t0 // advise:contract lt.cb_bus_lock_take_fn
                saved := r0

                a0 := sidx
                addr @t0, disp_bus_ptr
                t0 = mem64[t0]
                t0 = mem64[t0 + lt.DevBusTable.resolve_session_locked]
                invoke_ind @t0 // advise:contract lt.cb_bus_resolve_sess_fn
                if r1 ~= err.OK then
                    mem64[stack + frame.io_e] = r1
                    goto .rel
                end
                mem64[stack + frame.dr_s] = r0

                // Lookup imported backing_id
                addr_stack @t0, frame.preq
                a0 = mem64[t0 + devt.PresentReq.backing_id]
                addr @t0, disp_backings
                a1 = 0
                t1 = 0
                while a1 <u MAX_DISP_BACKINGS do
                    a2:32 = mem32[t0 + DispBacking.in_use]
                    if a2:32 ~= 0 then
                        a2 = mem64[t0 + DispBacking.backing_id]
                        if a2 == a0 then
                            t1 := t0
                            break
                        end
                    end
                    t0 += DispBacking.SIZE
                    a1 += 1
                end
                if t1 == 0 then
                    t0 = err.ERR_INVAL
                    mem64[stack + frame.io_e] = t0
                    goto .rel
                end
                mem64[stack + frame.bk_s] = t1

                // Check backing size >= byte_offset + height * stride_bytes
                addr_stack @t0, frame.preq
                a0:32 = mem32[t0 + devt.PresentReq.height]
                a1:32 = mem32[t0 + devt.PresentReq.stride_bytes]
                a0 *= a1
                a1 = mem64[t0 + devt.PresentReq.byte_offset]
                a0 += a1
                a2 = mem64[t1 + DispBacking.size_bytes]
                if a0 >u a2 then
                    t0 = err.ERR_RANGE
                    mem64[stack + frame.io_e] = t0
                    goto .rel
                end

                // Backend A: UEFI GOP linear WC framebuffer, Backend B: VirtIO-GPU 2D
                a0 = mem64[stack + frame.dr_s]
                a1 = mem64[a0 + lt.DevRec.fb_va]
                if a1 ~= 0 then
                    a1 = mem64[stack + frame.bk_s]
                    addr_stack @a2, frame.preq
                    a3 = mem64[stack + frame.dmg_va_s]
                    a4 = mem64[stack + frame.dcnt_s]
                    invoke disp_gop_blit_locked
                    t0 = err.OK
                    mem64[stack + frame.io_e] = t0
                    goto .rel
                end

                a1 = mem64[a0 + lt.DevRec.common_va]
                if a1 ~= 0 then
                    a1 = mem64[stack + frame.bk_s]
                    addr_stack @a2, frame.preq
                    a3 = mem64[stack + frame.dmg_va_s]
                    a4 = mem64[stack + frame.dcnt_s]
                    invoke disp_gpu_present_locked
                    mem64[stack + frame.io_e] = r0
                    goto .rel
                end
                t0 = err.OK
                mem64[stack + frame.io_e] = t0

            .rel:
                a0 := saved
                addr @t0, disp_bus_ptr
                t0 = mem64[t0]
                t0 = mem64[t0 + lt.DevBusTable.lock_release]
                invoke_ind @t0 // advise:contract lt.cb_bus_lock_release_fn

                // 5. Post Event 1: PORT_EV_PRESENT_FB (kind=6, honest PF_TIME_VALID=0, PF_SEQ_VALID=0!)
                a0 := pt_i
                a1 := uk
                a2 := pid
                a3 = mem64[stack + frame.io_e]
                if a3 == err.OK then
                    a4 = devt.PF_STATUS_LATCHED         // honest: latch_time=0, refresh_seq=0, flags=0!
                else
                    a4 = devt.PF_STATUS_FAILED
                end
                a5 = ipc.PORT_EV_PRESENT_FB
                addr @t0, disp_bus_ptr
                t0 = mem64[t0]
                t0 = mem64[t0 + lt.DevBusTable.port_post_completion]
                invoke_ind @t0 // advise:contract lt.cb_bus_port_post_fn

                // 6. Post Event 2: Terminal PORT_EV_BUF_RELEASE (kind=7) AFTER transfer/copy completes!
                a0 := pt_i
                a1 := uk
                a2 := pid
                a3 = mem64[stack + frame.io_e]
                addr_stack @t0, frame.preq
                a4 = mem64[t0 + devt.PresentReq.backing_id]
                a5 = ipc.PORT_EV_BUF_RELEASE
                addr @t0, disp_bus_ptr
                t0 = mem64[t0]
                t0 = mem64[t0 + lt.DevBusTable.port_post_completion]
                invoke_ind @t0 // advise:contract lt.cb_bus_port_post_fn
                r0 = err.OK
            .done:
            end
            ret
        end
end
