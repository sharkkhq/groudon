// src/l4_dev/input.asm — L4 DEV: PS/2 i8042, Modern VirtIO-Input & xHCI USB HID Input Seat Subsystem
// Zero-byte-on-import, zero L4->L4 imports (cross-L4 bus calls via verified L0 DevBusTable wired by L5).
// Spec: docs/spec/05, 06, 07, 09

import "l0/errors.asm" as err
import "l0/trap_types.asm" as tt
import "l0/lock_types.asm" as lt
import "l0/dev_types.asm" as devt
import "l1/mmio.asm" as mmio
import "l1/irq.asm" as irq
import "l1/serial.asm" as serial
import "l1/boot_tui.asm" as btui

VIRTIO_INPUT_CFG_EV_BITS  = 0x11
VIRTIO_INPUT_CFG_ABS_INFO = 0x12
EV_SYN                    = 0
EV_KEY                    = 1
EV_REL                    = 2
EV_ABS                    = 3
SYN_REPORT                = 0
SYN_DROPPED               = 3
REL_X                     = 0
REL_Y                     = 1
REL_WHEEL                 = 8
ABS_X                     = 0
ABS_Y                     = 1
BTN_LEFT                  = 0x110
BTN_RIGHT                 = 0x111
BTN_MIDDLE                = 0x112
IN_RING_CAP               = 256
IN_RING_MASK              = 255
IN_READ_MAX               = 16
MAX_VIN_DEVS              = 8

region rodata
    str_dev_vin:     byte "[DEV] Modern VirtIO-Input keyboard online\n", 0
    str_dev_vptr:    byte "[DEV] Modern VirtIO-Input pointer online\n", 0
    str_dev_ps2:     byte "[DEV] PS/2 i8042 keyboard online\n", 0
    str_dev_ps2_aux: byte "[DEV] PS/2 i8042 AUX mouse online\n", 0

    // Linux evdev keycode (0..127) -> USB HID Keyboard/Keypad Usage Page 0x07 (0 = unmapped)
    evdev_to_hid_tbl:
        byte 0x00, 0x29, 0x1e, 0x1f, 0x20, 0x21, 0x22, 0x23
        byte 0x24, 0x25, 0x26, 0x27, 0x2d, 0x2e, 0x2a, 0x2b
        byte 0x14, 0x1a, 0x08, 0x15, 0x17, 0x1c, 0x18, 0x0c
        byte 0x12, 0x13, 0x2f, 0x30, 0x28, 0xe0, 0x04, 0x16
        byte 0x07, 0x09, 0x0a, 0x0b, 0x0d, 0x0e, 0x0f, 0x33
        byte 0x34, 0x35, 0xe1, 0x31, 0x1d, 0x1b, 0x06, 0x19
        byte 0x05, 0x11, 0x10, 0x36, 0x37, 0x38, 0xe5, 0x55
        byte 0xe2, 0x2c, 0x39, 0x3a, 0x3b, 0x3c, 0x3d, 0x3e
        byte 0x3f, 0x40, 0x41, 0x42, 0x43, 0x53, 0x47, 0x5f
        byte 0x60, 0x61, 0x56, 0x5c, 0x5d, 0x5e, 0x57, 0x59
        byte 0x5a, 0x5b, 0x62, 0x63, 0x00, 0x00, 0x64, 0x44
        byte 0x45, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
        byte 0x58, 0xe4, 0x54, 0x46, 0xe6, 0x00, 0x4a, 0x52
        byte 0x4b, 0x50, 0x4f, 0x4d, 0x51, 0x4e, 0x49, 0x4c
        byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
        byte 0x00, 0x00, 0x00, 0x00, 0x00, 0xe3, 0xe7, 0x00

    // USB HID modifier 0xE0..0xE7 -> bit mask in in_mod_bits
    hid_mod_bit_tbl:
        byte 0x04, 0x01, 0x10, 0x40, 0x08, 0x02, 0x20, 0x80

    // PS/2 E0 Set-1 make code (0x00..0x5F) -> Linux evdev keycode (0 = unmapped)
    ps2_e0_to_evdev_tbl:
        byte 0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0
        byte 0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   96,  97,  0,   0
        byte 0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0
        byte 0,   0,   0,   0,   0,   98,  0,   99,  100, 0,   0,   0,   0,   0,   0,   0
        byte 0,   0,   0,   0,   0,   0,   0,   102, 103, 104, 0,   105, 0,   106, 0,   107
        byte 108, 109, 110, 111, 0,   0,   0,   0,   0,   0,   0,   125, 126, 0,   0,   0

    // Portable bit mask table (1 << 0 .. 1 << 31) eliminating arch-specific variable shifts
    align 4
    in_bit32_lut:
        dword 0x00000001, 0x00000002, 0x00000004, 0x00000008, 0x00000010, 0x00000020, 0x00000040, 0x00000080
        dword 0x00000100, 0x00000200, 0x00000400, 0x00000800, 0x00001000, 0x00002000, 0x00004000, 0x00008000
        dword 0x00010000, 0x00020000, 0x00040000, 0x00080000, 0x00100000, 0x00200000, 0x00400000, 0x00800000
        dword 0x01000000, 0x02000000, 0x04000000, 0x08000000, 0x10000000, 0x20000000, 0x40000000, 0x80000000
end

region bss, nobits, align=64
    in_bus_ptr:      reserve u64            // L5-registered DevBusTable*
    dev_vin_cnt:     reserve u32            // count of active VirtIO-Input devices (0..MAX_VIN_DEVS)
    in_pad0:         reserve u32
    vin_dev_ptrs:    reserve u64[MAX_VIN_DEVS] // DevRec* pointers for keyboard + tablet/mouse in any PCI order
    vin_abs_min_x:   reserve u32[MAX_VIN_DEVS]
    vin_abs_max_x:   reserve u32[MAX_VIN_DEVS]
    vin_abs_min_y:   reserve u32[MAX_VIN_DEVS]
    vin_abs_max_y:   reserve u32[MAX_VIN_DEVS]
    ptr_dx:          reserve u32            // signed i32 accumulated relative X in current SYN_REPORT frame
    ptr_dy:          reserve u32            // signed i32 accumulated relative Y in current SYN_REPORT frame
    ptr_abs_x:       reserve u32            // latest scaled 0..32767 absolute X
    ptr_abs_y:       reserve u32            // latest scaled 0..32767 absolute Y
    ptr_has_abs:     reserve u32
    ptr_has_rel:     reserve u32
    ptr_wheel:       reserve u32            // signed i32 wheel delta in current SYN_REPORT frame
    ptr_btn_cnt:     reserve u32            // queued button edges (0..4) before SYN_REPORT
    ptr_btn_code:    reserve u8[4]
    ptr_btn_down:    reserve u8[4]
    ps2_present:     reserve u32            // 1 if x86 i8042 PS/2 keyboard initialized
    ps2_e0:          reserve u32            // 1 if previous PS/2 byte was 0xE0
    ps2_e1_rem:      reserve u32            // remaining bytes to swallow in 0xE1 Pause sequence
    ps2_aux_present: reserve u32            // 1 when x86 PS/2 AUX mouse is online
    ps2_aux_idx:     reserve u32            // current byte index (0..2) in 3-byte PS/2 mouse packet
    ps2_aux_btn:     reserve u32            // previous PS/2 mouse button state (bits 0..2)
    ps2_aux_pkt:     reserve u8[4]          // 3-byte PS/2 mouse packet accumulator
    in_paused:       reserve u32
    in_epoch:        reserve u64
    in_dropped:      reserve u32
    in_btn_mask:     reserve u32
    in_mods:         reserve u32
    in_ovf_pending:  reserve u32
    in_mod_bits:     reserve u32            // private L/R modifier bits 0..7 + CapsLock bit 8
    in_seq:          reserve u64
    in_ring_head:    reserve u32
    in_ring_tail:    reserve u32
    in_key_bitmap:   reserve u32[7]
    in_src_bm0:      reserve u32[7]         // per-source held HID bitmap: VirtIO-Input
    in_src_bm1:      reserve u32[7]         // per-source held HID bitmap: PS/2 i8042
    in_src_bm2:      reserve u32[7]         // per-source held HID bitmap: xHCI USB HID
    in_ring:         reserve u8[IN_RING_CAP * devt.InputEvent.SIZE]
    xhci_prev_btn:   reserve u32            // previous xHCI USB boot mouse button state (bits 0..2)
    xhci_prev_kbd:   reserve u8[8]          // previous 8-byte xHCI USB boot keyboard report
    xhci_rep_buf:    reserve u8[16]         // scratch 16-byte xHCI report buffer (guarded by dev_lock)
end

region text
    // input_set_bus(arg0=tbl_ptr) — L5 registers DevBusTable* at boot
    align 4
    contract input_set_bus
        inputs    abi.arg0
        outputs   none
        clobbers  abi.t0
        stack_max 0
        stack_net 0
    end
    input_set_bus:
        do
            let ptr @ abi.arg0, t0 @ abi.t0
            addr @t0, in_bus_ptr
            mem64[t0] = ptr
            ret
        end

    // virtio_input_cfg_select(arg0=devcfg_va, arg1=select, arg2=subsel) -> ret0=size
    align 4
    contract virtio_input_cfg_select
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.ret0, abi.t0, flags
        stack_max 16
        stack_net 0
    end
    virtio_input_cfg_select:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0
            frame save abi.lr, align 16
                t0 := a0
                invoke mmio.mmio_write8
                a0 = t0
                a0 += 1
                a1 := a2
                invoke mmio.mmio_write8
                a0 = t0
                a0 += 2
                invoke mmio.mmio_read8
            end
            ret
        end

    // virtio_input_has_bit(arg0=devcfg_va, arg1=ev_type, arg2=bit_idx) -> ret0=1 if EV_BITS bit set, else 0
    align 4
    contract virtio_input_has_bit
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 48
        stack_net 0
    end
    virtio_input_has_bit:
        do
            let dc @ abi.s0, bidx @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                dc = a0
                bidx = a2
                a2 := a1                                // subsel = ev_type
                a1 = VIRTIO_INPUT_CFG_EV_BITS
                invoke virtio_input_cfg_select
                t0 = bidx
                t0 >>= 3                                // byte_idx = bit_idx >> 3
                if r0 <=u t0 then
                    r0 = 0
                else
                    a0 = dc
                    a0 += 8
                    a0 += t0
                    invoke mmio.mmio_read8
                    t1 = bidx
                    t1 &= 7
                    addr @t0, in_bit32_lut
                    t0:32 = mem32[t0 + t1 * 4]
                    r0 &= t0
                    if r0 ~= 0 then
                        r0 = 1
                    end
                end
            end
            ret
        end

    // input_virtio_classify(arg0=devcfg_va) -> ret0=subtype (1=kbd, 2=tablet, 3=mouse, 0=unsupported)
    align 4
    contract input_virtio_classify
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 80
        stack_net 0
    end
    input_virtio_classify:
        do
            let dc @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0
            frame save abi.lr, abi.s0, align 16
                dc = a0
                a1 = EV_KEY
                a2 = 30
                invoke virtio_input_has_bit
                if r0 ~= 0 then
                    r0 = 1
                    goto .done
                end
                a0 := dc
                a1 = EV_ABS
                a2 = 0
                invoke virtio_input_has_bit
                if r0 ~= 0 then
                    r0 = 2
                    goto .done
                end
                a0 := dc
                a1 = EV_REL
                a2 = 0
                invoke virtio_input_has_bit
                if r0 ~= 0 then
                    r0 = 3
                else
                    r0 = 0
                end
            .done:
            end
            ret
        end

    // input_virtio_register(arg0=dr) — records VirtIO-Input DevRec*, probes tablet ABS_INFO, logs online banner
    align 4
    contract input_virtio_register
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 128
        stack_net 0
    end
    input_virtio_register:
        do
            let dr @ abi.s0, slot @ abi.s1, axis @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                dr = a0
                addr @t0, dev_vin_cnt
                slot:32 = mem32[t0]
                if slot <u MAX_VIN_DEVS then
                    addr @t1, vin_dev_ptrs
                    mem64[t1 + slot * 8] = dr
                    // Default ABS axis range 0..32767; query ABS_INFO (0x12) for tablet subtype (aux2==2)
                    a0 = 0
                    addr @t1, vin_abs_min_x
                    mem32[t1 + slot * 4] = a0:32
                    addr @t1, vin_abs_min_y
                    mem32[t1 + slot * 4] = a0:32
                    movi @a0, 32767
                    addr @t1, vin_abs_max_x
                    mem32[t1 + slot * 4] = a0:32
                    addr @t1, vin_abs_max_y
                    mem32[t1 + slot * 4] = a0:32
                    a1:32 = mem32[dr + lt.DevRec.aux2]
                    if a1:32 == 2 then
                        axis = 0
                        while axis <u 2 do
                            a0 = mem64[dr + lt.DevRec.devcfg_va]
                            a1 = VIRTIO_INPUT_CFG_ABS_INFO
                            a2 := axis
                            invoke virtio_input_cfg_select
                            if r0 >=u 8 then
                                a0 = mem64[dr + lt.DevRec.devcfg_va]
                                a0 += 8
                                invoke mmio.mmio_read32
                                a2 := r0
                                a0 = mem64[dr + lt.DevRec.devcfg_va]
                                a0 += 12
                                invoke mmio.mmio_read32
                                if r0 >u a2 then
                                    if axis == 0 then
                                        addr @t1, vin_abs_min_x
                                        mem32[t1 + slot * 4] = a2:32
                                        addr @t1, vin_abs_max_x
                                        mem32[t1 + slot * 4] = r0:32
                                    else
                                        addr @t1, vin_abs_min_y
                                        mem32[t1 + slot * 4] = a2:32
                                        addr @t1, vin_abs_max_y
                                        mem32[t1 + slot * 4] = r0:32
                                    end
                                end
                            end
                            axis += 1
                        end
                    end
                    addr @t0, dev_vin_cnt
                    slot += 1
                    mem32[t0] = slot:32
                end
                invoke btui.btui_is_verbose
                if r0 ~= 0 then
                    a1:32 = mem32[dr + lt.DevRec.aux2]
                    if a1:32 == 1 then
                        addr @a0, str_dev_vin
                    else
                        addr @a0, str_dev_vptr
                    end
                    invoke serial.write_cstr
                end
            end
            ret
        end

    // ps2_io(arg0=op(0=flush, 1=out64, 2=out60, 3=in60), arg1=val) -> ret0=0/byte or 0xffffffff on err/arm64
    align 4
    contract ps2_io
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg2, abi.arg3, abi.ret0, flags
        stack_max 0
        stack_net 0
    end
    ps2_io:
        do
            let op @ abi.arg0, val @ abi.arg1, r0 @ abi.ret0
            if_arch x86
                cmp @op:32, 0
                je .flush
                cmp @op:32, 3
                je .read
                mov ecx, 4096
            .wibf:
                in al, 0x64
                test al, 2
                jz .w_ok
                dec ecx
                jnz .wibf
                jmp .fail
            .w_ok:
                mov eax, @val:32
                cmp @op:32, 1
                je .out64
                out 0x60, al
                xor eax, eax
                ret
            .out64:
                out 0x64, al
                xor eax, eax
                ret
            .read:
                mov ecx, 4096
            .robf:
                in al, 0x64
                test al, 1
                jnz .r_ok
                dec ecx
                jnz .robf
                jmp .fail
            .r_ok:
                xor eax, eax
                in al, 0x60
                ret
            .flush:
                xor eax, eax
                in al, 0x64
                cmp al, 0xff
                je .fail
                mov ecx, 32
            .fl:
                in al, 0x64
                cmp al, 0xff
                je .fail
                test al, 1
                jz .fl_ok
                in al, 0x60
                dec ecx
                jnz .fl
            .fl_ok:
                xor eax, eax
                ret
            .fail:
                mov eax, 0xffffffff
            elseif_arch aarch64
                mov x0, 0xffffffff
            end
            ret
        end

    // input_ps2_init() -> (ret0=ps2_present[1/0], ret1=irq_enabled[1/0])
    // Safe x86 PS/2 i8042 keyboard + AUX mouse probe & init (no-op on aarch64 or when i8042=off!)
    align 4
    contract input_ps2_init
        inputs    none
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    input_ps2_init:
        do
            let cfg @ abi.s0, irq_en @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                irq_en = 0
                a0 = 0
                a1 = 0
                invoke ps2_io
                if r0 ~= 0 then
                    goto .done
                end
                a0 = 1
                a1 = 0xa7                               // disable AUX mouse port during kbd init
                invoke ps2_io
                if r0 ~= 0 then
                    goto .done
                end
                a0 = 1
                a1 = 0xae                               // enable keyboard port
                invoke ps2_io
                if r0 ~= 0 then
                    goto .done
                end
                a0 = 1
                a1 = 0x20                               // read i8042 config byte
                invoke ps2_io
                if r0 ~= 0 then
                    goto .done
                end
                a0 = 3
                a1 = 0
                invoke ps2_io
                movi @t1, 0xffffffff
                if r0 == t1 then
                    goto .done
                end
                cfg := r0
                cfg &= 0xfc                             // clear IRQ12 for now
                cfg |= 0x40                             // ensure Set-1 scancode translation (bit 6)
                cfg |= 0x01                             // enable IRQ1 (bit 0)
                a0 = 1
                a1 = 0x60
                invoke ps2_io
                if r0 ~= 0 then
                    goto .done
                end
                a0 = 2
                a1 := cfg
                invoke ps2_io
                if r0 ~= 0 then
                    goto .done
                end
                a0 = 0
                a1 = 0
                invoke ps2_io
                addr @t0, ps2_present
                t1 = 1
                mem32[t0] = t1:32
                // Route PS/2 Keyboard IRQ1 (GSI 1 -> VEC_PS2_KBD_X64 = 49) on x86_64 IOAPIC
                invoke irq.irq_get_bsp_hw_id
                a3 := r0
                a0 = 1
                a1 = tt.VEC_PS2_KBD_X64
                a2 = 0
                invoke irq.irq_route_ioapic
                if r0 == err.OK then
                    irq_en = 1
                end
                invoke btui.btui_is_verbose
                if r0 ~= 0 then
                    addr @a0, str_dev_ps2
                    invoke serial.write_cstr
                end

                // Best-effort PS/2 AUX mouse init (bounded timeouts so keyboard-only hardware never hangs)
                a0 = 1
                a1 = 0xa8                               // enable AUX mouse port
                invoke ps2_io
                if r0 ~= 0 then
                    goto .done
                end
                t0 = cfg
                movi @t1, 0xdf
                t0 &= t1                                // clear bit 5 (enable AUX clock)
                t0 |= 0x02                              // enable IRQ12 (bit 1)
                a0 = 1
                a1 = 0x60
                invoke ps2_io
                if r0 ~= 0 then
                    goto .aux_disable
                end
                a0 = 2
                a1 := t0
                invoke ps2_io
                if r0 ~= 0 then
                    goto .aux_disable
                end
                // Send 0xD4 (write to AUX) + 0xF4 (Enable Data Reporting) & await 0xFA ACK
                a0 = 1
                a1 = 0xd4
                invoke ps2_io
                if r0 ~= 0 then
                    goto .aux_disable
                end
                a0 = 2
                a1 = 0xf4
                invoke ps2_io
                if r0 ~= 0 then
                    goto .aux_disable
                end
                a0 = 3
                a1 = 0
                invoke ps2_io
                if r0 == 0xfa then
                    addr @t0, ps2_aux_present
                    t1 = 1
                    mem32[t0] = t1:32
                    t1 = 0
                    addr @t0, ps2_aux_idx
                    mem32[t0] = t1:32
                    addr @t0, ps2_aux_btn
                    mem32[t0] = t1:32
                    invoke irq.irq_get_bsp_hw_id
                    a3 := r0
                    a0 = 12
                    a1 = tt.VEC_PS2_AUX_X64
                    a2 = 0
                    invoke irq.irq_route_ioapic
                    if r0 == err.OK then
                        irq_en = 1
                    end
                    a0 = 0
                    a1 = 0
                    invoke ps2_io
                    invoke btui.btui_is_verbose
                    if r0 ~= 0 then
                        addr @a0, str_dev_ps2_aux
                        invoke serial.write_cstr
                    end
                    goto .done
                end
            .aux_disable:
                // Cleanly disable AUX port & IRQ12 on keyboard-only hardware
                a0 = 1
                a1 = 0xa7
                invoke ps2_io
                a0 = 1
                a1 = 0x60
                invoke ps2_io
                if r0 == 0 then
                    a0 = 2
                    a1 := cfg
                    invoke ps2_io
                end
                a0 = 0
                a1 = 0
                invoke ps2_io
            .done:
                addr @t0, ps2_present
                r0:32 = mem32[t0]
                r1 := irq_en
            end
            ret
        end

    // input_recompute_mods_locked() — recomputes public in_mods from private in_mod_bits
    align 4
    contract input_recompute_mods_locked
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    input_recompute_mods_locked:
        do
            let a0 @ abi.arg0, t0 @ abi.t0, t1 @ abi.t1
            addr @t0, in_mod_bits
            t0:32 = mem32[t0]
            t1 = 0
            // Shift (bits 0..1)
            a0 = t0
            a0 &= 0x03
            if a0 ~= 0 then
                t1 |= devt.MOD_SHIFT
            end
            // CapsLock (bit 8)
            a0 = t0
            a0 &= 0x100
            if a0 ~= 0 then
                t1 |= devt.MOD_CAPS
            end
            // Ctrl (bits 2..3)
            a0 = t0
            a0 &= 0x0c
            if a0 ~= 0 then
                t1 |= devt.MOD_CTRL
            end
            // Alt (bits 4..5)
            a0 = t0
            a0 &= 0x30
            if a0 ~= 0 then
                t1 |= devt.MOD_ALT
            end
            // Super (bits 6..7)
            a0 = t0
            a0 &= 0xc0
            if a0 ~= 0 then
                t1 |= devt.MOD_SUPER
            end
            addr @t0, in_mods
            mem32[t0] = t1:32
            ret
        end

    // input_ring_alloc_slot_locked(arg0=kind, arg1=flags, arg2=dev_id, arg3=code, arg4=max_used) -> ret0=slot_va or 0
    // Allocates next InputEvent ring slot if occupancy < max_used, fills common header & zeroes a..d, advances head!
    align 4
    contract input_ring_alloc_slot_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    input_ring_alloc_slot_locked:
        do
            let knd @ abi.arg0, flg @ abi.arg1, did @ abi.arg2, cod @ abi.arg3, lim @ abi.arg4, head @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, in_ring_head
            head:32 = mem32[t0]
            addr @t1, in_ring_tail
            t1:32 = mem32[t1]
            t0 = head
            t0 -= t1
            t0 &= IN_RING_MASK
            if t0 >=u lim then
                r0 = 0
                ret
            end

            t0 = head
            t1 = devt.InputEvent.SIZE
            t0 *= t1
            addr @t1, in_ring
            t0 += t1

            t1 = 0
            mem64[t0 + devt.InputEvent.timestamp_ns] = t1
            mem32[t0 + devt.InputEvent.a] = t1:32
            mem32[t0 + devt.InputEvent.b] = t1:32
            mem32[t0 + devt.InputEvent.c] = t1:32
            mem32[t0 + devt.InputEvent.d] = t1:32
            mem16[t0 + devt.InputEvent.kind] = knd
            mem16[t0 + devt.InputEvent.flags] = flg
            mem32[t0 + devt.InputEvent.device_id] = did:32
            mem32[t0 + devt.InputEvent.code] = cod:32

            addr @t1, in_seq
            r0 = mem64[t1]
            r0 += 1
            mem64[t1] = r0
            mem64[t0 + devt.InputEvent.seq] = r0
            addr @t1, in_mods
            r0:32 = mem32[t1]
            mem32[t0 + devt.InputEvent.mods] = r0:32

            head += 1
            head &= IN_RING_MASK
            addr @t1, in_ring_head
            mem32[t1] = head:32
            r0 := t0
            ret
        end

    // input_enqueue_ovf_locked() — writes IN_OVERFLOW_RESET into reserved ring slot if room exists
    align 4
    contract input_enqueue_ovf_locked
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 16
        stack_net 0
    end
    input_enqueue_ovf_locked:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                a0 = devt.IN_OVERFLOW_RESET
                a1 = 0
                a2 = 0
                addr @t0, in_btn_mask
                a3:32 = mem32[t0]
                a4 = IN_RING_CAP - 1
                invoke input_ring_alloc_slot_locked
                if r0 ~= 0 then
                    addr @t1, in_epoch
                    t0 = mem64[t1]
                    mem32[r0 + devt.InputEvent.a] = t0:32
                    t0 >>= 32
                    mem32[r0 + devt.InputEvent.b] = t0:32
                    addr @t1, in_dropped
                    t0:32 = mem32[t1]
                    mem32[r0 + devt.InputEvent.d] = t0:32
                end
            end
            ret
        end

    // input_trigger_ovf_locked(arg0=inc_epoch) — latches pause/overflow state & posts IN_OVERFLOW_RESET
    align 4
    contract input_trigger_ovf_locked
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 32
        stack_net 0
    end
    input_trigger_ovf_locked:
        do
            let a0 @ abi.arg0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                if a0 ~= 0 then
                    addr @t0, in_epoch
                    t1 = mem64[t0]
                    t1 += 1
                    mem64[t0] = t1
                end
                addr @t0, in_dropped
                t1:32 = mem32[t0]
                t1:32 += 1
                mem32[t0] = t1:32
                t1 = 1
                addr @t0, in_paused
                mem32[t0] = t1:32
                addr @t0, in_ovf_pending
                mem32[t0] = t1:32
                invoke input_enqueue_ovf_locked
            end
            ret
        end

    // ptr_reset_frame_locked() — clears accumulated pointer state for next SYN_REPORT frame
    align 4
    contract ptr_reset_frame_locked
        inputs    none
        outputs   none
        clobbers  abi.t0, abi.t1
        stack_max 0
        stack_net 0
    end
    ptr_reset_frame_locked:
        do
            let t0 @ abi.t0, t1 @ abi.t1
            t0 = 0
            addr @t1, ptr_dx
            mem32[t1] = t0:32
            addr @t1, ptr_dy
            mem32[t1] = t0:32
            addr @t1, ptr_has_abs
            mem32[t1] = t0:32
            addr @t1, ptr_has_rel
            mem32[t1] = t0:32
            addr @t1, ptr_wheel
            mem32[t1] = t0:32
            addr @t1, ptr_btn_cnt
            mem32[t1] = t0:32
            ret
        end

    // input_scale_abs(arg0=val, arg1=min, arg2=max) -> ret0=scaled 0..32767
    align 4
    contract input_scale_abs
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    input_scale_abs:
        do
            let val @ abi.arg0, lo @ abi.arg1, hi @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if val <u lo then
                val := lo
            end
            if val >u hi then
                val := hi
            end
            val -= lo
            hi -= lo
            if hi ~= 0 then
                movi @t0, 32767
                if hi ~= t0 then
                    val *= t0
                    if_arch x86
                        mov @t1, @hi
                        mov rax, @val
                        xor edx, edx
                        div @t1
                        mov @val, rax
                    elseif_arch aarch64
                        udiv @val, @val, @hi
                    end
                end
            end
            r0 := val
            ret
        end

    // input_post_hid_locked(arg0=src_id(0=virtio,1=ps2,2=xhci), arg1=hid_usage, arg2=val(0=up,1=down,2=rep))
    align 4
    contract input_post_hid_locked
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    input_post_hid_locked:
        do
            let in_src @ abi.arg0, in_hid @ abi.arg1, in_val @ abi.arg2
            let src @ abi.s0, hid @ abi.s1, flg @ abi.s2, val_s @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if in_hid == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                src = in_src
                hid = in_hid
                val_s = in_val
                flg = 0

                // Case 1: Modifier key (USB HID 0xE0..0xE7)
                if hid >=u 0xe0 then
                    if hid <=u 0xe7 then
                        t1 = hid
                        t1 -= 0xe0
                        addr @t0, hid_mod_bit_tbl
                        t0 = mem8[t0 + t1]
                        addr @a0, in_mod_bits
                        t1:32 = mem32[a0]
                        a1 = t1
                        a1 &= t0
                        if val_s == 0 then
                            if a1 == 0 then
                                goto .done              // never emit UP for unpressed modifier
                            end
                            t1 -= t0
                            mem32[a0] = t1:32
                            flg = devt.KEY_UP
                        else
                            if a1 ~= 0 then
                                flg = devt.KEY_REPEAT
                            else
                                t1 |= t0
                                mem32[a0] = t1:32
                                flg = devt.KEY_DOWN
                            end
                        end
                        invoke input_recompute_mods_locked
                        goto .enqueue
                    end
                    goto .done
                end

                if hid >=u 224 then
                    goto .done
                end

                // Case 2: Regular key (USB HID usage 1..223) — track per-source + merged 224-bit bitmap!
                t0 = hid
                t0 >>= 5                                // word idx 0..6
                t1 = hid
                t1 &= 31
                addr @a2, in_bit32_lut
                a2:32 = mem32[a2 + t1 * 4]
                if src == 0 then
                    addr @a0, in_src_bm0
                elseif src == 1 then
                    addr @a0, in_src_bm1
                else
                    addr @a0, in_src_bm2
                end
                a1:32 = mem32[a0 + t0 * 4]
                t1 = a1
                t1 &= a2
                if val_s == 0 then
                    if t1 == 0 then
                        goto .done                      // never emit UP for key not held on this source
                    end
                    a1 -= a2
                    mem32[a0 + t0 * 4] = a1:32
                    flg = devt.KEY_UP
                else
                    if t1 ~= 0 then
                        flg = devt.KEY_REPEAT           // already held -> repeat (never re-toggle CapsLock!)
                    else
                        a1 |= a2
                        mem32[a0 + t0 * 4] = a1:32
                        flg = devt.KEY_DOWN
                        if hid == 0x39 then             // CapsLock first press toggles MOD_CAPS!
                            addr @a0, in_mod_bits
                            t1:32 = mem32[a0]
                            t1 ^= 0x100
                            mem32[a0] = t1:32
                            invoke input_recompute_mods_locked
                        end
                    end
                end
                // Recompute merged authoritative word in_key_bitmap[w] = in_src_bm0[w] | in_src_bm1[w] | in_src_bm2[w]
                t0 = hid
                t0 >>= 5
                addr @a0, in_src_bm0
                a1:32 = mem32[a0 + t0 * 4]
                addr @a0, in_src_bm1
                t1:32 = mem32[a0 + t0 * 4]
                a1 |= t1
                addr @a0, in_src_bm2
                t1:32 = mem32[a0 + t0 * 4]
                a1 |= t1
                addr @a0, in_key_bitmap
                mem32[a0 + t0 * 4] = a1:32

            .enqueue:
                // If ring is paused (overflow pending), keep updating authoritative state above & count dropped!
                addr @t0, in_paused
                t1:32 = mem32[t0]
                if t1:32 ~= 0 then
                    addr @t0, in_dropped
                    t1:32 = mem32[t0]
                    t1:32 += 1
                    mem32[t0] = t1:32
                    goto .done
                end

                a0 = devt.IN_KEY
                a1 := flg
                a2 = src
                a2 += 1                                 // device_id: 1=virtio-kbd, 2=ps2, 3=xhci-kbd
                a3 = devt.HID_PAGE_KEYBOARD
                a3 <<= 16
                a3 |= hid                               // canonical USB HID (page << 16) | usage!
                a4 = IN_RING_CAP - 1
                invoke input_ring_alloc_slot_locked
                if r0 == 0 then
                    a0 = 1                              // increment in_epoch on ring overflow
                    invoke input_trigger_ovf_locked
                end
            .done:
            end
            ret
        end

    // input_post_evdev_locked(arg0=src_id(0=virtio,1=ps2), arg1=evdev_code, arg2=val(0=up,1=down,2=rep))
    align 4
    contract input_post_evdev_locked
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    input_post_evdev_locked:
        do
            let in_ev @ abi.arg1, t0 @ abi.t0, t1 @ abi.t1
            if in_ev >=u 128 then
                ret
            end
            addr @t0, evdev_to_hid_tbl
            t1 = mem8[t0 + in_ev]
            if t1 == 0 then
                ret
            end
            in_ev := t1
            tail_invoke input_post_hid_locked
        end

    // input_peek_ring_locked(arg0=dst_buf, arg1=max_cnt) -> ret0=copied_cnt (does NOT advance tail!)
    align 4
    contract input_peek_ring_locked
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    input_peek_ring_locked:
        do
            let in_dst @ abi.arg0, maxc @ abi.arg1, head @ abi.arg2, tail @ abi.arg3, dst @ abi.arg4
            let cnt @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            dst := in_dst
            addr @t0, in_ring_head
            head:32 = mem32[t0]
            addr @t0, in_ring_tail
            tail:32 = mem32[t0]
            cnt = 0
            while cnt <u maxc do
                if tail == head then
                    break
                end
                t0 = tail
                t1 = devt.InputEvent.SIZE
                t0 *= t1
                addr @t1, in_ring
                t0 += t1
                // Copy 48B (6 x u64)
                t1 = mem64[t0 + 0]
                mem64[dst + 0] = t1
                t1 = mem64[t0 + 8]
                mem64[dst + 8] = t1
                t1 = mem64[t0 + 16]
                mem64[dst + 16] = t1
                t1 = mem64[t0 + 24]
                mem64[dst + 24] = t1
                t1 = mem64[t0 + 32]
                mem64[dst + 32] = t1
                t1 = mem64[t0 + 40]
                mem64[dst + 40] = t1
                dst += devt.InputEvent.SIZE
                tail += 1
                tail &= IN_RING_MASK
                cnt += 1
            end
            ret
        end

    // input_advance_tail_locked(arg0=cnt) — advances in_ring_tail post-copyout (clamped to available)
    align 4
    contract input_advance_tail_locked
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    input_advance_tail_locked:
        do
            let cnt @ abi.arg0, avail @ abi.arg1, t0 @ abi.t0, t1 @ abi.t1
            addr @t0, in_ring_head
            avail:32 = mem32[t0]
            addr @t0, in_ring_tail
            t1:32 = mem32[t0]
            avail -= t1
            avail &= IN_RING_MASK
            if cnt >u avail then
                cnt := avail
            end
            t1 += cnt
            t1 &= IN_RING_MASK
            mem32[t0] = t1:32
            ret
        end

    // input_ack_snapshot_locked(arg0=ack_epoch) — resumes ring & purges synthetic injected bits post-copyout
    align 4
    contract input_ack_snapshot_locked
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    input_ack_snapshot_locked:
        do
            let ack @ abi.arg0, i @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1
            addr @t0, in_epoch
            t1 = mem64[t0]
            if ack ~= t1 then
                ret
            end
            t1 = 0
            addr @t0, in_paused
            mem32[t0] = t1:32
            addr @t0, in_ovf_pending
            mem32[t0] = t1:32
            addr @t0, in_ring_head
            mem32[t0] = t1:32
            addr @t0, in_ring_tail
            mem32[t0] = t1:32
            // Rebuild authoritative bitmap strictly from live hardware source bitmaps (clears B1 injected bits!)
            i = 0
            while i <u 7 do
                addr @t0, in_src_bm0
                t1:32 = mem32[t0 + i * 4]
                addr @t0, in_src_bm1
                a2:32 = mem32[t0 + i * 4]
                t1 |= a2
                addr @t0, in_src_bm2
                a2:32 = mem32[t0 + i * 4]
                t1 |= a2
                addr @t0, in_key_bitmap
                mem32[t0 + i * 4] = t1:32
                i += 1
            end
            ret
        end

    // input_post_ptr_sync_locked() — flushes accumulated pointer frame on SYN_REPORT:
    // 1) Coalesced IN_POINTER_MOVE (move before button so clicks land at post-move coordinates!)
    // 2) IN_POINTER_BTN edges updating authoritative in_btn_mask
    // 3) IN_POINTER_WHEEL (if any)
    align 4
    contract input_post_ptr_sync_locked
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    input_post_ptr_sync_locked:
        do
            let i @ abi.s0, cnt @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @t0, in_paused
                t1:32 = mem32[t0]
                if t1:32 ~= 0 then
                    goto .clear
                end

                // 1. Pointer motion (absolute and/or relative) with in-place coalescing!
                addr @t0, ptr_has_abs
                a0:32 = mem32[t0]
                addr @t0, ptr_has_rel
                a1:32 = mem32[t0]
                a0 |= a1
                if a0 ~= 0 then
                    addr @t0, in_ring_head
                    a0:32 = mem32[t0]
                    addr @t1, in_ring_tail
                    a1:32 = mem32[t1]
                    // Check if newest unread entry is already IN_POINTER_MOVE -> coalesce in-place!
                    if a0:32 ~= a1:32 then
                        a2 = a0
                        a2 -= 1
                        a2 &= IN_RING_MASK
                        t0 = a2
                        t1 = devt.InputEvent.SIZE
                        t0 *= t1
                        addr @t1, in_ring
                        t0 += t1
                        a3 = mem16[t0 + devt.InputEvent.kind]
                        if a3 == devt.IN_POINTER_MOVE then
                            addr @t1, ptr_dx
                            a3:32 = mem32[t1]
                            a2:32 = mem32[t0 + devt.InputEvent.a]
                            a2:32 += a3:32
                            mem32[t0 + devt.InputEvent.a] = a2:32
                            addr @t1, ptr_dy
                            a3:32 = mem32[t1]
                            a2:32 = mem32[t0 + devt.InputEvent.b]
                            a2:32 += a3:32
                            mem32[t0 + devt.InputEvent.b] = a2:32
                            addr @t1, ptr_has_abs
                            a3:32 = mem32[t1]
                            if a3:32 ~= 0 then
                                addr @t1, ptr_abs_x
                                a2:32 = mem32[t1]
                                mem32[t0 + devt.InputEvent.c] = a2:32
                                addr @t1, ptr_abs_y
                                a2:32 = mem32[t1]
                                mem32[t0 + devt.InputEvent.d] = a2:32
                                a2 = mem16[t0 + devt.InputEvent.flags]
                                a2 |= devt.PTR_F_ABS
                                mem16[t0 + devt.InputEvent.flags] = a2
                            end
                            goto .do_btns
                        end
                    end

                    // Otherwise enqueue new IN_POINTER_MOVE slot (reserve 1 slot for overflow sentinel!)
                    a0 = devt.IN_POINTER_MOVE
                    addr @t1, ptr_has_abs
                    a1:32 = mem32[t1]
                    if a1:32 ~= 0 then
                        a1 = devt.PTR_F_ABS
                    else
                        a1 = 0
                    end
                    a2 = 3                                  // device_id 3 = pointer
                    a3 = 0
                    a4 = IN_RING_CAP - 2
                    invoke input_ring_alloc_slot_locked
                    if r0 == 0 then
                        a0 = 0
                        invoke input_trigger_ovf_locked
                        goto .clear
                    end
                    addr @t1, ptr_dx
                    a1:32 = mem32[t1]
                    mem32[r0 + devt.InputEvent.a] = a1:32
                    addr @t1, ptr_dy
                    a1:32 = mem32[t1]
                    mem32[r0 + devt.InputEvent.b] = a1:32
                    addr @t1, ptr_abs_x
                    a1:32 = mem32[t1]
                    mem32[r0 + devt.InputEvent.c] = a1:32
                    addr @t1, ptr_abs_y
                    a1:32 = mem32[t1]
                    mem32[r0 + devt.InputEvent.d] = a1:32
                end

            .do_btns:
                addr @t0, ptr_btn_cnt
                cnt:32 = mem32[t0]
                i = 0
                while i <u cnt do
                    addr @t0, ptr_btn_code
                    a3 = mem8[t0 + i]                       // 1=left, 2=right, 3=middle
                    addr @t0, ptr_btn_down
                    a1 = mem8[t0 + i]                       // 1=down, 0=up
                    // Update authoritative in_btn_mask
                    if a3 >=u 1 then
                        if a3 <=u 3 then
                            a2 = 1
                            if a3 == 2 then
                                a2 = 2
                            elseif a3 == 3 then
                                a2 = 4
                            end
                            addr @t0, in_btn_mask
                            t1:32 = mem32[t0]
                            if a1 ~= 0 then
                                t1 |= a2
                            else
                                a2 = ~a2
                                t1 &= a2
                            end
                            mem32[t0] = t1:32
                        end
                    end

                    // Enqueue IN_POINTER_BTN
                    a0 = devt.IN_POINTER_BTN
                    if a1 ~= 0 then
                        a1 = devt.KEY_DOWN
                    else
                        a1 = devt.KEY_UP
                    end
                    a2 = 3
                    a4 = IN_RING_CAP - 2
                    invoke input_ring_alloc_slot_locked
                    if r0 == 0 then
                        a0 = 0
                        invoke input_trigger_ovf_locked
                        goto .clear
                    end
                    addr @t1, ptr_abs_x
                    a2:32 = mem32[t1]
                    mem32[r0 + devt.InputEvent.a] = a2:32
                    addr @t1, ptr_abs_y
                    a2:32 = mem32[t1]
                    mem32[r0 + devt.InputEvent.b] = a2:32
                    addr @t1, in_btn_mask
                    a2:32 = mem32[t1]
                    mem32[r0 + devt.InputEvent.c] = a2:32
                    i += 1
                end

                // 3. Wheel delta (if any)
                addr @t0, ptr_wheel
                cnt:32 = mem32[t0]
                if cnt:32 ~= 0 then
                    a0 = devt.IN_POINTER_WHEEL
                    a1 = 0
                    a2 = 3
                    a3 = 0
                    a4 = IN_RING_CAP - 2
                    invoke input_ring_alloc_slot_locked
                    if r0 ~= 0 then
                        a1 = 0
                        a1:32 -= cnt:32
                        t1 = 120
                        a1:32 *= t1:32
                        mem32[r0 + devt.InputEvent.b] = a1:32
                    end
                end

            .clear:
                invoke ptr_reset_frame_locked
            end
            ret
        end

    // input_poll_locked(arg0=xhci_online) -> ret0=has_pending (1 if ring non-empty or overflow pending, else 0)
    // Drains ALL probed VirtIO-Input devices + x86 PS/2 (kbd + AUX mouse) + xHCI USB HID under dev_lock.
    align 4
    contract input_poll_locked
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 272
        stack_net 0
    end
    input_poll_locked:
        do
            let in_xhci @ abi.arg0
            let dr @ abi.s0, qva @ abi.s1, cnt @ abi.s2, aidx @ abi.s3, vslot @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(xhci_on: u64), align 16
                mem64[stack + frame.xhci_on] = in_xhci

                // 1. Drain ALL probed Modern VirtIO-Input devices (keyboard, tablet, mouse in any order!)
                vslot = 0
                while vslot <u MAX_VIN_DEVS do
                    addr @t0, dev_vin_cnt
                    t1:32 = mem32[t0]
                    if vslot >=u t1 then
                        break
                    end
                    addr @t0, vin_dev_ptrs
                    dr = mem64[t0 + vslot * 8]
                    if dr ~= 0 then
                        qva = mem64[dr + lt.DevRec.vq + lt.VirtqState.va]
                        aidx:32 = mem32[dr + lt.DevRec.vq + lt.VirtqState.avail_idx]
                        cnt = 0
                        while cnt <u lt.VIRTQ_SIZE do
                            addr @t0, in_bus_ptr
                            t0 = mem64[t0]
                            if t0 == 0 then
                                break
                            end
                            a0 := dr
                            a1 = 0
                            t0 = mem64[t0 + lt.DevBusTable.virtio_vq_pop_used]
                            invoke_ind @t0 // advise:contract lt.cb_bus_virtio_pop_fn
                            movi @t0, 0xffffffff
                            if r0 == t0 then
                                break
                            end
                            a3 := r1                        // ulen (copy r1 before writing a2=rdx!)
                            a2 := r0                        // uid

                            if a2 <u lt.VIRTQ_SIZE then
                                // Re-post descriptor a2 into avail.ring BEFORE invoking helper!
                                t0 = aidx
                                t0 &= (lt.VIRTQ_SIZE - 1)
                                t0 <<= 1
                                t0 += lt.VIRTQ_AVAIL_RING_OFF
                                mem16[qva + t0] = a2
                                aidx += 1
                                aidx &= 0xffff
                                if a3 >=u 8 then
                                    // Non-coherent ARM64 DMA sync: invalidate 8B event slot before reading!
                                    a0 = a2
                                    a0 <<= 3
                                    t1 = mem64[dr + lt.DevRec.scratch_va]
                                    a0 += t1
                                    a1 = 8
                                    a2 = 2
                                    invoke mmio.dma_cache_sync
                                    t0 = mem64[dr + lt.DevRec.vq + lt.VirtqState.va]
                                    t1 = aidx
                                    t1 -= 1
                                    t1 &= (lt.VIRTQ_SIZE - 1)
                                    t1 <<= 1
                                    t1 += lt.VIRTQ_AVAIL_RING_OFF
                                    t0 = mem16[t0 + t1]     // reload uid
                                    t0 <<= 3
                                    t1 = mem64[dr + lt.DevRec.scratch_va]
                                    t0 += t1                // &virtio_input_event { type: u16, code: u16, value: u32 }
                                    a0 = mem16[t0 + 0]      // type
                                    a1 = mem16[t0 + 2]      // code
                                    a3:32 = mem32[t0 + 4]   // value
                                    match a0
                                    when EV_KEY then
                                        if a1 <u 128 then
                                            a0 = 0          // src 0 = VirtIO-Input keyboard
                                            a2 := a3
                                            invoke input_post_evdev_locked
                                        elseif a1 >=u BTN_LEFT then
                                            if a1 <=u BTN_MIDDLE then
                                                addr @t0, ptr_btn_cnt
                                                t1:32 = mem32[t0]
                                                if t1 <u 4 then
                                                    a1 -= BTN_LEFT
                                                    a1 += 1         // 1=left, 2=right, 3=middle
                                                    addr @a2, ptr_btn_code
                                                    mem8[a2 + t1] = a1
                                                    if a3:32 ~= 0 then
                                                        a3 = 1
                                                    else
                                                        a3 = 0
                                                    end
                                                    addr @a2, ptr_btn_down
                                                    mem8[a2 + t1] = a3
                                                    t1 += 1
                                                    mem32[t0] = t1:32
                                                end
                                            end
                                        end
                                    when EV_REL then
                                        match a1
                                        when REL_X then
                                            addr @t0, ptr_dx
                                            t1:32 = mem32[t0]
                                            t1:32 += a3:32
                                            mem32[t0] = t1:32
                                            addr @t0, ptr_has_rel
                                            t1 = 1
                                            mem32[t0] = t1:32
                                        when REL_Y then
                                            addr @t0, ptr_dy
                                            t1:32 = mem32[t0]
                                            t1:32 += a3:32
                                            mem32[t0] = t1:32
                                            addr @t0, ptr_has_rel
                                            t1 = 1
                                            mem32[t0] = t1:32
                                        when REL_WHEEL then
                                            addr @t0, ptr_wheel
                                            t1:32 = mem32[t0]
                                            t1:32 += a3:32
                                            mem32[t0] = t1:32
                                        end
                                    when EV_ABS then
                                        if a1 == ABS_X then
                                            a0 := a3
                                            addr @t0, vin_abs_min_x
                                            a1:32 = mem32[t0 + vslot * 4]
                                            addr @t0, vin_abs_max_x
                                            a2:32 = mem32[t0 + vslot * 4]
                                            invoke input_scale_abs
                                            addr @t0, ptr_abs_x
                                            mem32[t0] = r0:32
                                            addr @t0, ptr_has_abs
                                            t1 = 1
                                            mem32[t0] = t1:32
                                        elseif a1 == ABS_Y then
                                            a0 := a3
                                            addr @t0, vin_abs_min_y
                                            a1:32 = mem32[t0 + vslot * 4]
                                            addr @t0, vin_abs_max_y
                                            a2:32 = mem32[t0 + vslot * 4]
                                            invoke input_scale_abs
                                            addr @t0, ptr_abs_y
                                            mem32[t0] = r0:32
                                            addr @t0, ptr_has_abs
                                            t1 = 1
                                            mem32[t0] = t1:32
                                        end
                                    when EV_SYN then
                                        if a1 == SYN_REPORT then
                                            invoke input_post_ptr_sync_locked
                                        elseif a1 == SYN_DROPPED then
                                            invoke ptr_reset_frame_locked
                                            a0 = 0
                                            a1 = 1
                                            invoke input_inject_sat_locked
                                        end
                                    end
                                end
                            end
                            cnt += 1
                        end
                        if cnt ~= 0 then
                            t0:32 = mem32[dr + lt.DevRec.vq + lt.VirtqState.avail_idx]
                            a2 = aidx
                            a2 -= t0
                            a2 &= 0xffff
                            a0 := dr
                            a1 = 0
                            addr @t0, in_bus_ptr
                            t0 = mem64[t0]
                            if t0 ~= 0 then
                                t0 = mem64[t0 + lt.DevBusTable.virtio_vq_commit_kick]
                                invoke_ind @t0 // advise:contract lt.cb_bus_virtio_kick_fn
                            end
                        end
                    end
                    vslot += 1
                end

                // 2. Drain x86 PS/2 i8042 keyboard FIFO (bounded to 32 bytes per poll; no-op on aarch64!)
                addr @t0, ps2_present
                t0:32 = mem32[t0]
                if t0:32 ~= 0 then
                    cnt = 0
                    while cnt <u 32 do
                        a0 = 0
                        a1 = 0
                        if_arch x86
                            xor eax, eax
                            in al, 0x64
                            mov @a0:32, eax
                            cmp al, 0xff
                            je .ps2_gone
                            test al, 1
                            jz .ps2_empty
                            in al, 0x60
                            mov @a1:32, eax
                            jmp .ps2_got
                        .ps2_gone:
                            mov @a0:32, 0xff
                            jmp .ps2_got
                        .ps2_empty:
                            xor @a0:32, @a0:32
                        .ps2_got:
                        elseif_arch aarch64
                            nop
                        end
                        if a0 == 0xff then
                            t1 = 0
                            addr @t0, ps2_present
                            mem32[t0] = t1:32
                            break
                        end
                        if a0 == 0 then
                            break
                        end
                        cnt += 1
                        // Handle AUX (mouse) bytes (status bit 5) as 3-byte PS/2 mouse packets
                        t0 = a0
                        t0 &= 0x20
                        if t0 ~= 0 then
                            addr @t0, ps2_aux_present
                            t0:32 = mem32[t0]
                            if t0:32 == 0 then
                                continue
                            end
                            addr @t0, ps2_aux_idx
                            t1:32 = mem32[t0]
                            if t1:32 == 0 then
                                a2 = a1
                                a2 &= 0x08              // bit 3 must be 1 on PS/2 packet byte 0
                                if a2 == 0 then
                                    continue
                                end
                                addr @a2, ps2_aux_pkt
                                mem8[a2 + 0] = a1
                                t1 = 1
                                mem32[t0] = t1:32
                                continue
                            elseif t1:32 == 1 then
                                addr @a2, ps2_aux_pkt
                                mem8[a2 + 1] = a1
                                t1 = 2
                                mem32[t0] = t1:32
                                continue
                            else
                                addr @a2, ps2_aux_pkt
                                mem8[a2 + 2] = a1
                                t1 = 0
                                mem32[t0] = t1:32
                                dr = mem8[a2 + 0]       // packet byte 0
                                a3 = mem8[a2 + 2]       // raw dy
                                a2 = mem8[a2 + 1]       // raw dx
                                t0 = dr
                                t0 &= 0xc0              // skip motion on X/Y overflow
                                if t0 == 0 then
                                    t0 = dr
                                    t0 &= 0x10          // X sign bit
                                    if t0 ~= 0 then
                                        movi @t0, 0xffffff00
                                        a2 |= t0
                                    end
                                    t0 = dr
                                    t0 &= 0x20          // Y sign bit
                                    if t0 ~= 0 then
                                        movi @t0, 0xffffff00
                                        a3 |= t0
                                    end
                                    // PS/2 Y axis is up-positive -> negate for screen down-positive
                                    t0 = 0
                                    t0:32 -= a3:32
                                    a3:32 := t0:32
                                    t0 = a2
                                    t0 |= a3
                                    if t0:32 ~= 0 then
                                        addr @t0, ptr_dx
                                        t1:32 = mem32[t0]
                                        t1:32 += a2:32
                                        mem32[t0] = t1:32
                                        addr @t0, ptr_dy
                                        t1:32 = mem32[t0]
                                        t1:32 += a3:32
                                        mem32[t0] = t1:32
                                        addr @t0, ptr_has_rel
                                        t1 = 1
                                        mem32[t0] = t1:32
                                    end
                                end
                                // Decode PS/2 buttons (bits 0..2: left, right, middle)
                                a2 = dr
                                a2 &= 7
                                addr @t0, ps2_aux_btn
                                a3:32 = mem32[t0]
                                mem32[t0] = a2:32
                                qva = a2
                                qva ^= a3
                                vslot = 0
                                while vslot <u 3 do
                                    addr @t0, in_bit32_lut
                                    t0:32 = mem32[t0 + vslot * 4]
                                    t1 = qva
                                    t1 &= t0
                                    if t1 ~= 0 then
                                        addr @a0, ptr_btn_cnt
                                        a1:32 = mem32[a0]
                                        if a1 <u 4 then
                                            a3 = vslot
                                            a3 += 1
                                            addr @t1, ptr_btn_code
                                            mem8[t1 + a1] = a3
                                            t1 = a2
                                            t1 &= t0
                                            if t1 ~= 0 then
                                                t1 = 1
                                            end
                                            addr @a3, ptr_btn_down
                                            mem8[a3 + a1] = t1
                                            a1 += 1
                                            mem32[a0] = a1:32
                                        end
                                    end
                                    vslot += 1
                                end
                                invoke input_post_ptr_sync_locked
                                continue
                            end
                        end
                        // Swallow remaining bytes of 6-byte Pause (0xE1) sequence
                        addr @t0, ps2_e1_rem
                        t1:32 = mem32[t0]
                        if t1:32 ~= 0 then
                            t1:32 -= 1
                            mem32[t0] = t1:32
                            continue
                        end
                        match a1
                        when 0xe1 then
                            t1 = 5
                            mem32[t0] = t1:32
                            continue
                        when 0xe0 then
                            t1 = 1
                            addr @t0, ps2_e0
                            mem32[t0] = t1:32
                            continue
                        when 0x00, 0xfa, 0xfe, 0xaa, 0xff then
                            continue
                        end
                        // Decode make/break
                        a2 = 1                          // DOWN
                        t0 = a1
                        t0 &= 0x80
                        if t0 ~= 0 then
                            a2 = 0                      // UP
                            a1 &= 0x7f
                        end
                        addr @t0, ps2_e0
                        t1:32 = mem32[t0]
                        if t1:32 ~= 0 then
                            t1 = 0
                            mem32[t0] = t1:32
                            // Drop fake-shift sequences (E0 2A / E0 36) so Shift never sticks!
                            if a1 <u 0x60 then
                                addr @t0, ps2_e0_to_evdev_tbl
                                t1 = mem8[t0 + a1]
                                if t1 ~= 0 then
                                    a0 = 1              // src 1 = PS/2 i8042
                                    a1 := t1
                                    invoke input_post_evdev_locked
                                end
                            end
                        else
                            if a1 >=u 1 then
                                if a1 <=u 0x58 then
                                    a0 = 1              // src 1 = PS/2 i8042
                                    invoke input_post_evdev_locked
                                end
                            end
                        end
                    end
                end

                // 3. Drain bare-metal xHCI USB 3.0 HID Boot Keyboard & Boot Mouse reports (bounded to 16 per poll)
                t0 = mem64[stack + frame.xhci_on]
                if t0 ~= 0 then
                    addr @t0, in_bus_ptr
                    t0 = mem64[t0]
                    if t0 ~= 0 then
                        dr = mem64[t0 + lt.DevBusTable.xhci_poll_report]
                        if dr ~= 0 then
                            cnt = 0
                            while cnt <u 16 do
                                addr @a0, xhci_rep_buf
                                t0 := dr
                                invoke_ind @t0 // advise:contract lt.cb_hw_xhci_poll_fn
                                if r0 == 0 then
                                    break
                                end
                                if r0 == 1 then
                                    // 8-byte USB HID Boot Keyboard report: byte0=mods, byte2..7=6 usages
                                    addr @qva, xhci_rep_buf
                                    t0 = mem8[qva + 2]
                                    if t0 ~= 1 then         // ignore Phantom/RollOver (0x01)
                                        // Diff modifier bits 0..7 -> HID 0xE0..0xE7
                                        vslot = 0
                                        while vslot <u 8 do
                                            addr @t0, in_bit32_lut
                                            t1:32 = mem32[t0 + vslot * 4]
                                            a0 = mem8[qva + 0]
                                            addr @a1, xhci_prev_kbd
                                            a1 = mem8[a1 + 0]
                                            a2 = a0
                                            a2 ^= a1
                                            a2 &= t1
                                            if a2 ~= 0 then
                                                a2 = a0
                                                a2 &= t1
                                                if a2 ~= 0 then
                                                    a2 = 1
                                                end
                                                a0 = 2      // src 2 = xHCI USB HID
                                                a1 = vslot
                                                a1 += 0xe0
                                                invoke input_post_hid_locked
                                            end
                                            vslot += 1
                                        end
                                        // Emit key-ups for usages present in prev[2..7] but absent from rep[2..7]
                                        vslot = 2
                                        while vslot <u 8 do
                                            addr @t0, xhci_prev_kbd
                                            a1 = mem8[t0 + vslot]
                                            if a1 >=u 4 then
                                                if a1 <u 224 then
                                                    a3 = 0
                                                    aidx = 2
                                                    while aidx <u 8 do
                                                        t1 = mem8[qva + aidx]
                                                        if t1 == a1 then
                                                            a3 = 1
                                                            break
                                                        end
                                                        aidx += 1
                                                    end
                                                    if a3 == 0 then
                                                        a0 = 2
                                                        a2 = 0
                                                        invoke input_post_hid_locked
                                                    end
                                                end
                                            end
                                            vslot += 1
                                        end
                                        // Emit key-downs for usages present in rep[2..7] but absent from prev[2..7]
                                        vslot = 2
                                        while vslot <u 8 do
                                            a1 = mem8[qva + vslot]
                                            if a1 >=u 4 then
                                                if a1 <u 224 then
                                                    addr @t0, xhci_prev_kbd
                                                    a3 = 0
                                                    aidx = 2
                                                    while aidx <u 8 do
                                                        t1 = mem8[t0 + aidx]
                                                        if t1 == a1 then
                                                            a3 = 1
                                                            break
                                                        end
                                                        aidx += 1
                                                    end
                                                    if a3 == 0 then
                                                        a0 = 2
                                                        a2 = 1
                                                        invoke input_post_hid_locked
                                                    end
                                                end
                                            end
                                            vslot += 1
                                        end
                                        t0 = mem64[qva]
                                        addr @t1, xhci_prev_kbd
                                        mem64[t1] = t0
                                    end
                                elseif r0 == 2 then
                                    // 4-byte USB HID Boot Mouse report: byte0=btns, byte1=dx, byte2=dy, byte3=wheel
                                    addr @qva, xhci_rep_buf
                                    a1 = mem8[qva + 1]
                                    if a1 >=u 128 then
                                        movi @t0, 0xffffff00
                                        a1 |= t0
                                    end
                                    a2 = mem8[qva + 2]
                                    if a2 >=u 128 then
                                        movi @t0, 0xffffff00
                                        a2 |= t0
                                    end
                                    a3 = mem8[qva + 3]
                                    if a3 >=u 128 then
                                        movi @t0, 0xffffff00
                                        a3 |= t0
                                    end
                                    t0 = a1
                                    t0 |= a2
                                    if t0:32 ~= 0 then
                                        addr @t0, ptr_dx
                                        t1:32 = mem32[t0]
                                        t1:32 += a1:32
                                        mem32[t0] = t1:32
                                        addr @t0, ptr_dy
                                        t1:32 = mem32[t0]
                                        t1:32 += a2:32
                                        mem32[t0] = t1:32
                                        addr @t0, ptr_has_rel
                                        t1 = 1
                                        mem32[t0] = t1:32
                                    end
                                    if a3:32 ~= 0 then
                                        addr @t0, ptr_wheel
                                        t1:32 = mem32[t0]
                                        t1:32 += a3:32
                                        mem32[t0] = t1:32
                                    end
                                    // Diff mouse buttons (bits 0..2: left, right, middle)
                                    a2 = mem8[qva + 0]
                                    a2 &= 7
                                    addr @t0, xhci_prev_btn
                                    a3:32 = mem32[t0]
                                    mem32[t0] = a2:32
                                    aidx = a2
                                    aidx ^= a3
                                    vslot = 0
                                    while vslot <u 3 do
                                        addr @t0, in_bit32_lut
                                        t0:32 = mem32[t0 + vslot * 4]
                                        t1 = aidx
                                        t1 &= t0
                                        if t1 ~= 0 then
                                            addr @a0, ptr_btn_cnt
                                            a1:32 = mem32[a0]
                                            if a1 <u 4 then
                                                a3 = vslot
                                                a3 += 1
                                                addr @t1, ptr_btn_code
                                                mem8[t1 + a1] = a3
                                                t1 = a2
                                                t1 &= t0
                                                if t1 ~= 0 then
                                                    t1 = 1
                                                end
                                                addr @a3, ptr_btn_down
                                                mem8[a3 + a1] = t1
                                                a1 += 1
                                                mem32[a0] = a1:32
                                            end
                                        end
                                        vslot += 1
                                    end
                                    invoke input_post_ptr_sync_locked
                                end
                                cnt += 1
                            end
                        end
                    end
                end

                // Return 1 if unread ring events exist OR overflow snapshot is pending
                addr @t0, in_ring_head
                t1:32 = mem32[t0]
                addr @t0, in_ring_tail
                a1:32 = mem32[t0]
                if t1:32 ~= a1:32 then
                    r0 = 1
                else
                    addr @t0, in_ovf_pending
                    t1:32 = mem32[t0]
                    if t1:32 ~= 0 then
                        r0 = 1
                    else
                        r0 = 0
                    end
                end
            end
            ret
        end

    // input_inject_sat_locked(arg0=hid_usage, arg1=dropped_cnt) -> ret0=new_epoch
    align 4
    contract input_inject_sat_locked
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 48
        stack_net 0
    end
    input_inject_sat_locked:
        do
            let usage @ abi.arg0, dcnt @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            // Set authoritative key-down bit in 224-bit key_bitmap_words[0..6] (0 lost key-ups!)
            if usage <u 224 then
                t0 = usage
                t0 >>= 5                                // word idx 0..6
                t1 = usage
                t1 &= 31                                // bit idx
                addr @a2, in_bit32_lut
                a2:32 = mem32[a2 + t1 * 4]
                addr @t1, in_key_bitmap
                r0:32 = mem32[t1 + t0 * 4]
                r0:32 |= a2:32
                mem32[t1 + t0 * 4] = r0:32
            end
            addr @t0, in_epoch
            r0 = mem64[t0]
            r0 += 1
            mem64[t0] = r0
            addr @t0, in_dropped
            t1:32 = mem32[t0]
            t1:32 += dcnt:32
            mem32[t0] = t1:32
            t1 = 1
            addr @t0, in_paused
            mem32[t0] = t1:32
            addr @t0, in_ovf_pending
            mem32[t0] = t1:32
            frame save abi.lr, align 16
                invoke input_enqueue_ovf_locked
                addr @t0, in_epoch
                r0 = mem64[t0]
            end
            ret
        end

    // input_build_snapshot_locked(arg0=dst_48b, arg1=ack_epoch) -> ret0=epoch
    // Peek-only builder; post-copyout ack is handled by input_ack_snapshot_locked!
    align 4
    contract input_build_snapshot_locked
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    input_build_snapshot_locked:
        do
            let dst @ abi.arg0, ack @ abi.arg1, i @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            addr @t0, in_epoch
            t1 = mem64[t0]
            mem64[dst + devt.InputOverflowSnapshot.epoch] = t1
            addr @t0, in_dropped
            t1:32 = mem32[t0]
            mem32[dst + devt.InputOverflowSnapshot.dropped_count] = t1:32
            addr @t0, in_btn_mask
            t1:32 = mem32[t0]
            mem32[dst + devt.InputOverflowSnapshot.btn_mask] = t1:32
            addr @t0, in_mods
            t1:32 = mem32[t0]
            mem32[dst + devt.InputOverflowSnapshot.mods] = t1:32
            i = 0
            addr @t0, in_key_bitmap
            dst += devt.InputOverflowSnapshot.key_bitmap_words
            while i <u 7 do
                t1:32 = mem32[t0 + i * 4]
                mem32[dst + i * 4] = t1:32
                i += 1
            end
            addr @t0, in_epoch
            r0 = mem64[t0]
            ret
        end
end
