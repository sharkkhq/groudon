// user/tests/xhci_usb_probe.asm — Wave H3 PID-1 Bare-Metal xHCI USB 3.x/2.0 & RHO1 Live-Swap E2E Probe
// Loaded as `overseer.exe` in isolated test initrd alongside `xhci.exe`.
// Proves live in QEMU 11.1.4 (-device qemu-xhci -device usb-kbd -device usb-mouse -device usb-tablet
// -device usb-storage,drive=usb0) on BOTH x86_64 and aarch64 HVF:
//   1. Raw PCIe xHCI (0x0c0330) discovery & exclusive DEV_OP_PCI_CLAIM_RAW (exercising Wave H1 detach)
//   2. xhci.exe v1 OP_INFO + OP_PING_CMD (NO-OP Command TRB -> Command Completion Event + ERDP|EHB)
//   3. OP_ENUMERATE: discovers ALL 4 real USB devices (usb-kbd, usb-mouse, usb-tablet, usb-storage),
//      parses real HID Report Descriptors via std/usb/hid.asm (hid_count >= 3, total_hid_fields > 0,
//      keyboard + mouse + tablet classified), and detects msc_count >= 1 (msc_blocks > 0, block_bytes == 512)
//   4. OP_MSC_READ(LBA=0): reads 512-byte sector 0 over real USB BOT (CBW -> Data -> CSW) & verifies
//      byte-for-byte match against seeded "RUBY-USB-MSC-BOT-OK!" + deterministic 512B pattern
//   5. Live RHO1 baton-pass hot-swap xhci.exe v1 -> v2 (PREPARE -> CHECKPOINT_OK -> standby spawn ->
//      ACTIVATE -> READY -> RETIRE) + post-swap OP_PING_CMD (gen==1, incremented noop_completions) &
//      OP_MSC_READ(LBA=0) exact 512-byte match with ZERO ERR_PEER_CLOSED!

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/sys_types.asm" as st
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/mem.asm" as mem
import "std/str.asm" as str
import "std/hash/crc32c.asm" as crc
import "user/lib/grd1.asm" as grd1
import "user/lib/system_calls.asm" as usys
import "user/lib/handover.asm" as handover
import "user/lib/driver.asm" as drv

if_arch x86
    bits 64
end

export _start

H_SELF_PROC             = (1 << 16) | 0
H_SELF_SPACE            = (1 << 16) | 1
H_ROOT_JOB              = (1 << 16) | 2
H_CONSOLE               = (1 << 16) | 4
H_INITRD                = (1 << 16) | 5

PCI_CLASS_XHCI          = 0x0c0330

// INP1 wire protocol (matching user/drivers/xhci/xhci.asm)
DRV_XHCI_MAGIC          = 0x31504E49
DRV_XHCI_OP_INFO        = 1
DRV_XHCI_OP_PING_CMD    = 2
DRV_XHCI_OP_ENUMERATE   = 3
DRV_XHCI_OP_MSC_READ    = 4

HID_FLAG_KBD            = 1 << 0
HID_FLAG_MOUSE          = 1 << 1
HID_FLAG_TABLET         = 1 << 2
HID_FLAGS_ALL3          = HID_FLAG_KBD | HID_FLAG_MOUSE | HID_FLAG_TABLET

struct DrvXhciReq, layout=c
    magic:      u32
    op:         u16
    flags:      u16
    seq:        u64
end
assert DrvXhciReq.SIZE == 16

struct DrvXhciResp, layout=c
    magic:            u32
    status:           i32
    max_slots:        u16
    max_ports:        u16
    connected_ports:  u16
    last_cc:          u16
    gen:              u32
    noop_completions: u32
    seq:              u64
end
assert DrvXhciResp.SIZE == 32

struct DrvXhciEnumSummary, layout=c
    dev_count:        u32
    hid_count:        u32
    msc_count:        u32
    total_hid_fields: u32
    msc_blocks:       u64
    msc_block_bytes:  u32
    hid_flags:        u32
end
assert DrvXhciEnumSummary.SIZE == 32

region rodata, alloc, align=8
    str_xhci_exe:   byte "xhci.exe", 0
    str_msc_sig:    byte "RUBY-USB-MSC-BOT-OK!", 0

    msg_boot:       byte "[XHCI-E2E] PID-1 Wave H3 xHCI USB 3.x/2.0 bare-metal E2E probe starting\n", 0
    msg_pass_1:     byte "[XHCI-E2E] PASS 1/5 pci_xhci_discovered_and_claimed\n", 0
    msg_pass_2:     byte "[XHCI-E2E] PASS 2/5 xhci_v1_info_and_noop_ring_trb\n", 0
    msg_pass_3:     byte "[XHCI-E2E] PASS 3/5 xhci_usb_enum_hid_parse_and_msc_probe\n", 0
    msg_pass_4:     byte "[XHCI-E2E] PASS 4/5 xhci_msc_bot_scsi_read_lba0_verified\n", 0
    msg_pass_5:     byte "[XHCI-E2E] PASS 5/5 xhci_rho1_hotswap_v1_to_v2_noop_and_msc_read\n", 0
    msg_pass_all:   byte "[XHCI-E2E] ALL 5 WAVE-H3 XHCI USB E2E SCENARIOS PASSED!\n", 0
    msg_poff:       byte "[XHCI-E2E] powering off cleanly\n", 0
    msg_fail_pfx:   byte "[XHCI-E2E] FAIL step=", 0
    msg_nl:         byte "\n", 0

    emit crc.rodata
end

region bss, write, nobits, align=16
    g_port_h:       reserve u64
    g_initrd_va:    reserve u64
    g_initrd_len:   reserve u64

    g_pci_xhci:     reserve u64
    g_img_xhci:     reserve u64

    g_xhci_cli:     reserve u64
    g_xhci_srv:     reserve u64
    g_xhci_ho1:     reserve u64
    g_xhci_ho2:     reserve u64
    g_xhci_proc1:   reserve u64
    g_xhci_proc2:   reserve u64
    g_xhci_noops:   reserve u64

    g_expected_lba0: reserve u8[512]
    g_tx_buf:       reserve u8[64]
    g_rx_buf:       reserve u8[768]
    g_rx_h:         reserve u64[8]
    g_ev:           reserve u8[ipc.PortEvent.SIZE]
    g_dinfo:        reserve u8[devt.DevInfo.SIZE]
    g_num_buf:      reserve u8[32]
end

region text, exec, align=16

    // log_cstr(arg0=cstr_ptr)
    align 4
    log_cstr:
        do
            let s_p @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0
            frame save abi.lr, abi.s0, align 16
                s_p := a0
                invoke str.len
                a3 := r0
                a0 = sc.SYS_STREAM_WRITE
                movi @a1, H_CONSOLE
                a2 := s_p
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // fail_step(arg0=step_num) -> logs failure and powers off
    align 4
    fail_step:
        do
            let st_n @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0

            frame save abi.lr, abi.s0, align 16
                st_n := a0
                addr @a0, msg_fail_pfx
                invoke log_cstr

                addr @t0, g_num_buf
                a0 = 0
                while st_n >=u 100 do
                    st_n -= 100
                    a0 += 1
                end
                a0 += 48
                mem8[t0 + 0] = a0
                a0 = 0
                while st_n >=u 10 do
                    st_n -= 10
                    a0 += 1
                end
                a0 += 48
                mem8[t0 + 1] = a0
                st_n += 48
                mem8[t0 + 2] = st_n
                a0 = 0
                mem8[t0 + 3] = a0

                addr @a0, g_num_buf
                invoke log_cstr
                addr @a0, msg_nl
                invoke log_cstr

                a0 = sc.SYS_POWER_CONTROL
                a1 = sc.POWER_OP_SHUTDOWN
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // ensure_initrd() -> (ret0=va, ret1=len)
    align 4
    ensure_initrd:
        do
            let iva @ abi.s0, ilen @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            addr @t0, g_initrd_va
            r0 = mem64[t0]
            if r0 ~= 0 then
                addr @t0, g_initrd_len
                r1 = mem64[t0]
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, locals(total_b: u64), align 16
                iva = 0
                ilen = 0
                movi @a0, H_SELF_SPACE
                a1 = 0
                movi @a2, H_INITRD
                a3 = 0
                movi @a4, typ.PAGE_SIZE
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .done
                end
                iva := r0

                a0 := iva
                movi @a1, typ.PAGE_SIZE
                a2 = 0
                addr_stack @a3, frame.total_b
                invoke grd1.probe
                if r0 == 0 then
                    iva = 0
                    goto .done
                end
                ilen = mem64[stack + frame.total_b]

                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_SELF_SPACE
                a2 := iva
                movi @a3, typ.PAGE_SIZE
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5

                movi @a0, H_SELF_SPACE
                a1 = 0
                movi @a2, H_INITRD
                a3 = 0
                a4 := ilen
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    iva = 0
                    ilen = 0
                    goto .done
                end
                iva := r0
                addr @t0, g_initrd_va
                mem64[t0] = iva
                addr @t0, g_initrd_len
                mem64[t0] = ilen
            .done:
                r0 := iva
                r1 := ilen
            end
            ret
        end

    // load_initrd_exe(arg0=name_cstr) -> ret0=sealed_vmo_h (0 on fail)
    align 4
    load_initrd_exe:
        do
            let nm @ abi.s0, iva @ abi.s1, ilen @ abi.s2, dsz @ abi.s3, vmo_h @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(psz: u64, dst_va: u64, ent_p: u64, ent_l: u64), align 16
                nm := a0
                vmo_h = 0

                invoke ensure_initrd
                if r0 == 0 then
                    goto .done
                end
                iva := r0
                ilen := r1

                a0 := nm
                invoke str.len
                a3 := r0
                a0 := iva
                a1 := ilen
                a2 := nm
                addr_stack @a4, frame.ent_p
                addr_stack @a5, frame.ent_l
                invoke grd1.find
                if r0 == 0 then
                    goto .done
                end
                dsz = mem64[stack + frame.ent_l]

                a2 := dsz
                movi @t0, typ.PAGE_OFFSET_MASK
                a2 += t0
                movi @t0, typ.PAGE_MASK
                a2 &= t0
                mem64[stack + frame.psz] = a2

                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_ROOT_JOB
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                vmo_h := r0

                movi @a0, H_SELF_SPACE
                a1 = 0
                a2 := vmo_h
                a3 = 0
                a4 = mem64[stack + frame.psz]
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    vmo_h = 0
                    goto .done
                end
                mem64[stack + frame.dst_va] = r0

                a0 := r0
                a1 = mem64[stack + frame.ent_p]
                a2 := dsz
                invoke mem.copy

                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_SELF_SPACE
                a2 = mem64[stack + frame.dst_va]
                a3 = mem64[stack + frame.psz]
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5

                a0 = sc.SYS_VMOBJ_SEAL_EXEC
                a1 := vmo_h
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    vmo_h = 0
                end
            .done:
                r0 := vmo_h
            end
            ret
        end

    // make_chan_pair(arg0=out_end0_p, arg1=out_end1_p) -> ret0=err
    align 4
    make_chan_pair:
        do
            let p0 @ abi.s0, p1 @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, locals(ends: u64[2]), align 16
                p0 := a0
                p1 := a1
                a0 = sc.SYS_CHAN_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 32
                a3 = 0
                addr_stack @a4, frame.ends
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr_stack @t0, frame.ends
                    a0 = mem64[t0 + 0]
                    mem64[p0] = a0
                    a0 = mem64[t0 + 8]
                    mem64[p1] = a0
                end
                r0 := r1
            end
            ret
        end

    // recv_wait(arg0=chan_h, arg1=buf_p, arg2=buf_cap, arg3=h_p, arg4=h_cap) -> (ret0=bytes|(hcnt<<32), ret1=err)
    align 4
    recv_wait:
        do
            let ch_s @ abi.s0, bp_s @ abi.s1, bc_s @ abi.s2, hp_s @ abi.s3, hc_s @ abi.s4, dl_s @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                ch_s := a0
                bp_s := a1
                bc_s := a2
                hp_s := a3
                hc_s := a4

                invoke drv.chan_recv_msg
                t0 = err.ERR_AGAIN
                if r1 ~= t0 then
                    goto .done
                end

                a0 = sc.SYS_CLOCK_MONOTONIC
                a1 = 0
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                movi @t0, 15000000000                   // 15 s deadline for USB reset/enumeration
                dl_s := r0
                dl_s += t0

                addr @t0, g_port_h
                a0 = mem64[t0]
                a1 := ch_s
                a2 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                a3 = 99
                a4 = 0
                invoke drv.port_bind_sig

            .wait_loop:
                a0 := ch_s
                a1 := bp_s
                a2 := bc_s
                a3 := hp_s
                a4 := hc_s
                invoke drv.chan_recv_msg
                t0 = err.ERR_AGAIN
                if r1 ~= t0 then
                    goto .unbind_done
                end

                a0 = sc.SYS_PORT_WAIT
                addr @t0, g_port_h
                a1 = mem64[t0]
                addr @a2, g_ev
                a3 = 1
                a4 := dl_s
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .unbind_done
                end
                goto .wait_loop

            .unbind_done:
                bp_s := r0
                bc_s := r1
                addr @t0, g_port_h
                a0 = mem64[t0]
                a1 := ch_s
                a2 = 0
                a3 = 99
                a4 = ipc.PORT_BIND_UNBIND
                invoke drv.port_bind_sig
                r0 := bp_s
                r1 := bc_s
            .done:
            end
            ret
        end

    // spawn_driver(arg0=img_vmo, arg1=pci_h, arg2=srv_chan_h, arg3=ho_drv_h, arg4=entry_arg) -> (ret0=proc_h, ret1=err)
    align 4
    spawn_driver:
        do
            let img_s @ abi.s0, pci_s @ abi.s1, srv_s @ abi.s2, ho_s @ abi.s3, earg_s @ abi.s4, job_s @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(desc: u8[st.ProcSpawnDesc.SIZE], gr: u8[3 * st.HandleGrant.SIZE], proc_h: u64), align 16
                img_s := a0
                pci_s := a1
                srv_s := a2
                ho_s := a3
                earg_s := a4

                a0 = sc.SYS_JOB_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                job_s := r0

                addr_stack @a0, frame.desc
                a1 = st.ProcSpawnDesc.SIZE
                invoke mem.zero
                addr_stack @a0, frame.gr
                a1 = 3 * st.HandleGrant.SIZE
                invoke mem.zero

                // Grant[0]: Slot 3 = H_DRV_PCI (DUP)
                addr_stack @t0, frame.gr
                mem64[t0 + st.HandleGrant.src_handle] = pci_s
                t1 = 3
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.flags] = t1:32

                // Grant[1]: Slot 4 = H_DRV_CLIENT (DUP — supervisor retains escrow)
                t0 += st.HandleGrant.SIZE
                mem64[t0 + st.HandleGrant.src_handle] = srv_s
                t1 = 4
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.flags] = t1:32

                // Grant[2]: Slot 5 = H_DRV_HANDOVER (GRANT_MOVE)
                t0 += st.HandleGrant.SIZE
                mem64[t0 + st.HandleGrant.src_handle] = ho_s
                t1 = 5
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32

                addr_stack @t0, frame.desc
                addr_stack @t1, frame.gr
                mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
                t1 = 3
                mem32[t0 + st.ProcSpawnDesc.grants_len] = t1:32
                t1 = st.SPAWN_SUSPENDED
                mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
                mem64[t0 + st.ProcSpawnDesc.entry_arg] = earg_s
                movi @t1, 65536
                mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1

                a0 = sc.SYS_PROC_SPAWN
                a1 := job_s
                a2 := img_s
                a3 := t0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                mem64[stack + frame.proc_h] = r0

                a1 := r0
                a0 = sc.SYS_PROC_START
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end

                a0 = sc.SYS_HANDLE_CLOSE
                a1 := job_s
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5

                r0 = mem64[stack + frame.proc_h]
                r1 = err.OK
            .done:
            end
            ret
        end

    // send_ho_cmd(arg0=ho_chan, arg1=op, arg2=epoch, arg3=aux, arg4=opt_h, arg5=move_flag) -> ret0=err
    align 4
    send_ho_cmd:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, locals(msg: u8[handover.HandoverControlMsg.SIZE], gr: u8[st.HandleGrant.SIZE]), align 16
                addr_stack @t0, frame.msg
                movi @t1, handover.HANDOVER_MAGIC
                mem32[t0 + handover.HandoverControlMsg.magic] = t1:32
                t1 = handover.HANDOVER_VER_MAJOR
                mem16[t0 + handover.HandoverControlMsg.ver_major] = t1
                t1 = handover.HANDOVER_VER_MINOR
                mem16[t0 + handover.HandoverControlMsg.ver_minor] = t1
                mem32[t0 + handover.HandoverControlMsg.op] = a1:32
                t1 = 0
                mem32[t0 + handover.HandoverControlMsg.flags] = t1:32
                mem64[t0 + handover.HandoverControlMsg.epoch] = a2
                mem64[t0 + handover.HandoverControlMsg.aux] = a3

                if a4 ~= 0 then
                    addr_stack @t1, frame.gr
                    mem64[t1 + st.HandleGrant.src_handle] = a4
                    a1 = 0
                    mem32[t1 + st.HandleGrant.dst_slot] = a1:32
                    movi @a1, typ.RIGHT_ALL
                    mem32[t1 + st.HandleGrant.rights_mask] = a1:32
                    mem32[t1 + st.HandleGrant.flags] = a5:32
                    a1 = 0
                    mem32[t1 + st.HandleGrant.pad] = a1:32

                    a1 := t0
                    a2 = handover.HandoverControlMsg.SIZE
                    a3 := t1
                    a4 = 1
                else
                    a1 := t0
                    a2 = handover.HandoverControlMsg.SIZE
                    a3 = 0
                    a4 = 0
                end
                invoke drv.chan_send_msg
            end
            ret
        end

    // wait_ho_reply(arg0=ho_chan, arg1=want_op, arg2=out_h_p, arg3=out_aux_p) -> ret0=err
    align 4
    wait_ho_reply:
        do
            let want_s @ abi.s0, outh_s @ abi.s1, outa_s @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                want_s := a1
                outh_s := a2
                outa_s := a3

                addr @a1, g_rx_buf
                a2 = handover.HandoverControlMsg.SIZE
                addr @a3, g_rx_h
                a4 = 8
                invoke recv_wait
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end

                addr @t0, g_rx_buf
                t1:32 = mem32[t0 + handover.HandoverControlMsg.magic]
                movi @a1, handover.HANDOVER_MAGIC
                if t1:32 ~= a1:32 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                t1:32 = mem32[t0 + handover.HandoverControlMsg.op]
                if t1:32 ~= want_s:32 then
                    r0 = err.ERR_IO
                    goto .done
                end
                if outa_s ~= 0 then
                    t1 = mem64[t0 + handover.HandoverControlMsg.aux]
                    mem64[outa_s] = t1
                end
                if outh_s ~= 0 then
                    t1 := r0
                    t1 >>= 32
                    if t1 == 0 then
                        r0 = err.ERR_NOT_FOUND
                        goto .done
                    end
                    addr @t0, g_rx_h
                    t1 = mem64[t0]
                    mem64[outh_s] = t1
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    // xhci_req(arg0=op, arg1=seq) -> (ret0=rx_bytes, ret1=err) (response left in g_rx_buf)
    align 4
    xhci_req:
        do
            let op_s @ abi.s0, seq_s @ abi.s1, blen_s @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                op_s := a0
                seq_s := a1

                addr @t0, g_tx_buf
                movi @t1, DRV_XHCI_MAGIC
                mem32[t0 + DrvXhciReq.magic] = t1:32
                mem16[t0 + DrvXhciReq.op] = op_s
                t1 = 0
                mem16[t0 + DrvXhciReq.flags] = t1
                mem64[t0 + DrvXhciReq.seq] = seq_s

                addr @t1, g_xhci_cli
                a0 = mem64[t1]
                a1 := t0
                a2 = DrvXhciReq.SIZE
                a3 = 0
                a4 = 0
                invoke drv.chan_send_msg
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end

                addr @t0, g_xhci_cli
                a0 = mem64[t0]
                addr @a1, g_rx_buf
                a2 = 768
                a3 = 0
                a4 = 0
                invoke recv_wait
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end

                blen_s := r0
                movi @t1, 0xffffffff
                blen_s &= t1
                if blen_s <u DrvXhciResp.SIZE then
                    r0 = 0
                    r1 = err.ERR_RANGE
                    goto .done
                end

                addr @t0, g_rx_buf
                t1:32 = mem32[t0 + DrvXhciResp.magic]
                movi @a0, DRV_XHCI_MAGIC
                if t1:32 ~= a0:32 then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end
                t1:32 = mem32[t0 + DrvXhciResp.status]
                if t1:32 ~= err.OK then
                    r0 = 0
                    r1 = err.ERR_IO
                    goto .done
                end
                t1 = mem64[t0 + DrvXhciResp.seq]
                if t1 ~= seq_s then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end
                r0 := blen_s
                r1 = err.OK
            .done:
            end
            ret
        end

    // build_expected_lba0() — fills g_expected_lba0[0..511] with "RUBY-USB-MSC-BOT-OK!" + ((i*13)^0xA5)
    align 4
    build_expected_lba0:
        do
            let i_s @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, align 16
                addr @a0, g_expected_lba0
                addr @a1, str_msc_sig
                a2 = 20
                invoke mem.copy

                addr @t0, g_expected_lba0
                i_s = 20
                while i_s <u 512 do
                    t1 := i_s
                    a1 = 13
                    t1 *= a1
                    a1 = 0xa5
                    t1 ^= a1
                    mem8[t0 + i_s] = t1
                    i_s += 1
                end
            end
            ret
        end

    // _start() — PID 1 entry
    align 4
    _start:
        do
            let i_s @ abi.s0, h_s @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, locals(ho_drv: u64, blob_tmp: u64), align 16
                addr @a0, msg_boot
                invoke log_cstr

                invoke build_expected_lba0

                // Create supervisor Port
                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 32
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 1
                    invoke fail_step
                end
                addr @t0, g_port_h
                mem64[t0] = r0

                // ====================================================================
                // PASS 1/5: Discover Raw PCIe xHCI (class 0x0c0330) & Spawn xhci.exe v1
                // ====================================================================
                i_s = 0
                while i_s <u 32 do
                    a0 = sc.SYS_DEV_OPEN
                    a1 = devt.DEV_KIND_PCI_RAW
                    a2 := i_s
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        break
                    end
                    h_s := r0

                    a0 = sc.SYS_DEV_QUERY
                    a1 := h_s
                    addr @a2, g_dinfo
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        addr @t0, g_dinfo
                        a0:32 = mem32[t0 + devt.DevInfo.aux0]
                        a0 >>= 8
                        movi @t1, PCI_CLASS_XHCI
                        if a0 == t1 then
                            addr @t0, g_pci_xhci
                            mem64[t0] = h_s
                            h_s = 0
                        end
                    end

                    if h_s ~= 0 then
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 := h_s
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                    end
                    i_s += 1
                end

                addr @t0, g_pci_xhci
                t0 = mem64[t0]
                if t0 == 0 then
                    a0 = 10
                    invoke fail_step
                end

                addr @a0, str_xhci_exe
                invoke load_initrd_exe
                if r0 == 0 then
                    a0 = 11
                    invoke fail_step
                end
                addr @t0, g_img_xhci
                mem64[t0] = r0

                addr @a0, g_xhci_cli
                addr @a1, g_xhci_srv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 12
                    invoke fail_step
                end
                addr @a0, g_xhci_ho1
                addr_stack @a1, frame.ho_drv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 13
                    invoke fail_step
                end

                addr @t0, g_img_xhci
                a0 = mem64[t0]
                addr @t0, g_pci_xhci
                a1 = mem64[t0]
                addr @t0, g_xhci_srv
                a2 = mem64[t0]
                a3 = mem64[stack + frame.ho_drv]
                a4 = 0
                invoke spawn_driver
                if r1 ~= err.OK then
                    a0 = 14
                    invoke fail_step
                end
                addr @t0, g_xhci_proc1
                mem64[t0] = r0

                // ====================================================================
                // PASS 2/5: OP_INFO + OP_PING_CMD (NO-OP Command TRB + ERDP|EHB)
                // ====================================================================
                a0 = DRV_XHCI_OP_INFO
                a1 = 101
                invoke xhci_req
                if r1 ~= err.OK then
                    a0 = 20
                    invoke fail_step
                end

                addr @a0, msg_pass_1
                invoke log_cstr

                addr @t0, g_rx_buf
                t1 = mem16[t0 + DrvXhciResp.max_slots]
                if t1 == 0 then
                    a0 = 21
                    invoke fail_step
                end
                t1 = mem16[t0 + DrvXhciResp.max_ports]
                if t1 == 0 then
                    a0 = 22
                    invoke fail_step
                end
                t1 = mem16[t0 + DrvXhciResp.connected_ports]
                if t1 <u 4 then
                    a0 = 23
                    invoke fail_step
                end
                t1 = mem16[t0 + DrvXhciResp.last_cc]
                if t1 ~= 1 then
                    a0 = 24
                    invoke fail_step
                end
                t1:32 = mem32[t0 + DrvXhciResp.noop_completions]
                if t1 == 0 then
                    a0 = 25
                    invoke fail_step
                end
                addr @a0, g_xhci_noops
                mem64[a0] = t1

                a0 = DRV_XHCI_OP_PING_CMD
                a1 = 102
                invoke xhci_req
                if r1 ~= err.OK then
                    a0 = 26
                    invoke fail_step
                end
                addr @t0, g_rx_buf
                t1 = mem16[t0 + DrvXhciResp.last_cc]
                if t1 ~= 1 then
                    a0 = 27
                    invoke fail_step
                end
                t1:32 = mem32[t0 + DrvXhciResp.noop_completions]
                addr @a0, g_xhci_noops
                a1 = mem64[a0]
                if t1 <=u a1 then
                    a0 = 28
                    invoke fail_step
                end
                mem64[a0] = t1

                addr @a0, msg_pass_2
                invoke log_cstr

                // ====================================================================
                // PASS 3/5: OP_ENUMERATE — 4 USB devices, std/usb/hid parsing, MSC BOT
                // ====================================================================
                a0 = DRV_XHCI_OP_ENUMERATE
                a1 = 103
                invoke xhci_req
                if r1 ~= err.OK then
                    a0 = 30
                    invoke fail_step
                end
                if r0 <u DrvXhciResp.SIZE + DrvXhciEnumSummary.SIZE then
                    a0 = 31
                    invoke fail_step
                end

                addr @t0, g_rx_buf
                t0 += DrvXhciResp.SIZE
                // Verify all 4 USB devices enumerated (usb-kbd, usb-mouse, usb-tablet, usb-storage)
                t1:32 = mem32[t0 + DrvXhciEnumSummary.dev_count]
                if t1 <u 4 then
                    a0 = 32
                    invoke fail_step
                end
                // Verify real HID Report Descriptor parsing (std/usb/hid.asm): >= 3 HID interfaces, fields > 0, kbd+mouse+tablet!
                t1:32 = mem32[t0 + DrvXhciEnumSummary.hid_count]
                if t1 <u 3 then
                    a0 = 33
                    invoke fail_step
                end
                t1:32 = mem32[t0 + DrvXhciEnumSummary.total_hid_fields]
                if t1 == 0 then
                    a0 = 34
                    invoke fail_step
                end
                t1:32 = mem32[t0 + DrvXhciEnumSummary.hid_flags]
                t1 &= HID_FLAGS_ALL3
                if t1 ~= HID_FLAGS_ALL3 then
                    a0 = 35
                    invoke fail_step
                end
                // Verify USB Mass Storage BOT/SCSI device probed (msc_count >= 1, blocks > 0, block_bytes == 512)
                t1:32 = mem32[t0 + DrvXhciEnumSummary.msc_count]
                if t1 == 0 then
                    a0 = 36
                    invoke fail_step
                end
                t1 = mem64[t0 + DrvXhciEnumSummary.msc_blocks]
                if t1 == 0 then
                    a0 = 37
                    invoke fail_step
                end
                t1:32 = mem32[t0 + DrvXhciEnumSummary.msc_block_bytes]
                if t1:32 ~= 512 then
                    a0 = 38
                    invoke fail_step
                end

                addr @a0, msg_pass_3
                invoke log_cstr

                // ====================================================================
                // PASS 4/5: OP_MSC_READ(LBA=0) — real USB BOT/SCSI 512B sector verify
                // ====================================================================
                a0 = DRV_XHCI_OP_MSC_READ
                a1 = 0                                  // LBA 0
                invoke xhci_req
                if r1 ~= err.OK then
                    a0 = 40
                    invoke fail_step
                end
                if r0 ~= DrvXhciResp.SIZE + 512 then
                    a0 = 41
                    invoke fail_step
                end

                addr @a0, g_rx_buf
                a0 += DrvXhciResp.SIZE
                addr @a1, g_expected_lba0
                a2 = 512
                invoke mem.eq
                if r0 == 0 then
                    a0 = 42
                    invoke fail_step
                end

                addr @a0, msg_pass_4
                invoke log_cstr

                // ====================================================================
                // PASS 5/5: Live RHO1 Hot-Swap xhci.exe v1 -> v2 + Post-Swap PING & MSC READ
                // ====================================================================
                addr @t0, g_xhci_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_PREPARE
                a2 = 1
                a3 = 0
                a4 = 0
                a5 = 0
                invoke send_ho_cmd
                if r0 ~= err.OK then
                    a0 = 50
                    invoke fail_step
                end
                addr @t0, g_xhci_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_CHECKPOINT_OK
                addr_stack @a2, frame.blob_tmp
                a3 = 0
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    a0 = 51
                    invoke fail_step
                end

                addr @a0, g_xhci_ho2
                addr_stack @a1, frame.ho_drv
                invoke make_chan_pair
                if r0 ~= err.OK then
                    a0 = 52
                    invoke fail_step
                end
                addr @t0, g_img_xhci
                a0 = mem64[t0]
                addr @t0, g_pci_xhci
                a1 = mem64[t0]
                addr @t0, g_xhci_srv
                a2 = mem64[t0]
                a3 = mem64[stack + frame.ho_drv]
                a4 = drv.DRV_ENTRY_STANDBY
                invoke spawn_driver
                if r1 ~= err.OK then
                    a0 = 53
                    invoke fail_step
                end
                addr @t0, g_xhci_proc2
                mem64[t0] = r0

                addr @t0, g_xhci_ho2
                a0 = mem64[t0]
                a1 = handover.HO_OP_ACTIVATE
                a2 = 1
                a3 = drv.DRV_HANDOVER_BLOB_BYTES
                a4 = mem64[stack + frame.blob_tmp]
                a5 = st.GRANT_MOVE
                invoke send_ho_cmd
                if r0 ~= err.OK then
                    a0 = 54
                    invoke fail_step
                end
                addr @t0, g_xhci_ho2
                a0 = mem64[t0]
                a1 = handover.HO_OP_READY
                a2 = 0
                a3 = 0
                invoke wait_ho_reply
                if r0 ~= err.OK then
                    a0 = 55
                    invoke fail_step
                end

                addr @t0, g_xhci_ho1
                a0 = mem64[t0]
                a1 = handover.HO_OP_RETIRE
                a2 = 1
                a3 = 0
                a4 = 0
                a5 = 0
                invoke send_ho_cmd

                // Post-swap OP_PING_CMD on v2: verify gen==1, last_cc==1, incremented noop_completions
                a0 = DRV_XHCI_OP_PING_CMD
                a1 = 201
                invoke xhci_req
                if r1 ~= err.OK then
                    a0 = 56
                    invoke fail_step
                end
                addr @t0, g_rx_buf
                t1:32 = mem32[t0 + DrvXhciResp.gen]
                if t1:32 ~= 1 then
                    a0 = 57
                    invoke fail_step
                end
                t1 = mem16[t0 + DrvXhciResp.last_cc]
                if t1 ~= 1 then
                    a0 = 58
                    invoke fail_step
                end
                t1:32 = mem32[t0 + DrvXhciResp.noop_completions]
                addr @a0, g_xhci_noops
                a1 = mem64[a0]
                if t1 <=u a1 then
                    a0 = 59
                    invoke fail_step
                end

                // Post-swap OP_MSC_READ(LBA=0) on v2 (auto-re-enumerates cleanly & reads sector 0!)
                a0 = DRV_XHCI_OP_MSC_READ
                a1 = 0
                invoke xhci_req
                if r1 ~= err.OK then
                    a0 = 60
                    invoke fail_step
                end
                if r0 ~= DrvXhciResp.SIZE + 512 then
                    a0 = 61
                    invoke fail_step
                end
                addr @t0, g_rx_buf
                t1:32 = mem32[t0 + DrvXhciResp.gen]
                if t1:32 ~= 1 then
                    a0 = 62
                    invoke fail_step
                end

                addr @a0, g_rx_buf
                a0 += DrvXhciResp.SIZE
                addr @a1, g_expected_lba0
                a2 = 512
                invoke mem.eq
                if r0 == 0 then
                    a0 = 63
                    invoke fail_step
                end

                addr @a0, msg_pass_5
                invoke log_cstr
                addr @a0, msg_pass_all
                invoke log_cstr
                addr @a0, msg_poff
                invoke log_cstr

                a0 = sc.SYS_POWER_CONTROL
                a1 = sc.POWER_OP_SHUTDOWN
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    emit drv.text
    emit handover.text
    emit crc.text
    emit grd1.text
    emit usys.text
    emit str.text
    emit mem.text
end
