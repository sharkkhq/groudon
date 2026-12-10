// src/l1_hal/serial.asm — L1 HAL: early debug UART (NS16550 PIO/MMIO with stride + PL011)
// Spec: docs/spec/02-boot-and-platform.md §4

import "l0/types.asm" as typ
import "l0/boot_info.asm" as bi

COM1_DEFAULT_PORT = 0x3f8
PL011_DR_OFF      = 0x00
PL011_FR_OFF      = 0x18
PL011_IMSC_OFF    = 0x38
PL011_ICR_OFF     = 0x44
PL011_RX_IRQ_MASK = 0x50
PL011_FR_BUSY     = 0x08
PL011_FR_RXFE     = 0x10
PL011_FR_TXFF     = 0x20
NS16550_LSR_OFF   = 0x05
NS16550_LSR_DR    = 0x01
NS16550_LSR_THRE  = 0x20
NS16550_LSR_TEMT  = 0x40
UART_POLL_TIMEOUT = 100000
UART_LOCK_TIMEOUT = 500000

if_arch x86
    DEFAULT_UART_KIND = bi.UART_KIND_NS16550_PIO
    DEFAULT_UART_ADDR = COM1_DEFAULT_PORT
elseif_arch aarch64
    DEFAULT_UART_KIND = bi.UART_KIND_PL011
    DEFAULT_UART_ADDR = typ.RUBY_EARLY_UART_VA
end

region rodata
    align 8
hex_digits:
    byte "0123456789abcdef"
end

region bss, nobits, align=8
    uart_base_cur:   reserve u64
    uart_kind_cur:   reserve u32
    uart_stride_cur: reserve u32
    serial_lock:      reserve u32
    serial_rx_irq_en: reserve u32
    bss_canary:       reserve u64
end

region text
    // serial_lock_acquire() -> (ret0=acquired[1/0], ret1=saved_irq)
    // Lightweight IRQ-saving test-and-set spinlock with bounded timeout (panic-safe, zero L1 imports).
    align 4
    contract serial_lock_acquire
        inputs    none
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.ret1, abi.t0, flags
        stack_max 16
        stack_net 0
    end
    serial_lock_acquire:
        do
            if_arch x86
                pushfq
                pop rdx                                 // ret1 = saved RFLAGS
                cli
                lea rdi, [rel serial_lock]
                mov ecx, UART_LOCK_TIMEOUT
            .x64_try:
                lock bts dword [rdi], 0
                jnc .x64_got
                pause
                dec ecx
                jnz .x64_try
                xor eax, eax                            // timed out (panic/reentrant): proceed lock-free
                ret
            .x64_got:
                mov eax, 1
                ret
            elseif_arch aarch64
                mrs x1, daif                            // ret1 = saved DAIF
                msr daifset, 2                          // mask IRQ
                adrp x2, serial_lock
                add x2, x2, (serial_lock & 0xfff)
                movz w3, (UART_LOCK_TIMEOUT & 0xffff)
                movk w3, (UART_LOCK_TIMEOUT >> 16), lsl 16
            .a64_try:
                ldaxr w9, [x2]
                cbnz w9, .a64_busy
                mov w0, 1
                stlxr w9, w0, [x2]
                cbz w9, .a64_got
            .a64_busy:
                yield
                subs w3, w3, 1
                b.ne .a64_try
                mov x0, 0
                ret
            .a64_got:
                mov x0, 1
                ret
            end
        end

    // serial_lock_release(arg0=acquired, arg1=saved_irq)
    align 4
    contract serial_lock_release
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    serial_lock_release:
        do
            if_arch x86
                test edi, edi
                jz .x64_no_rel
                lea rdx, [rel serial_lock]
                mov dword [rdx], 0                      // TSO store-release on x86_64
            .x64_no_rel:
                test rsi, 0x200                         // restore IF only if previously set
                jz .x64_rel_done
                sti
            .x64_rel_done:
                ret
            elseif_arch aarch64
                cbz x0, .a64_no_rel
                adrp x2, serial_lock
                add x2, x2, (serial_lock & 0xfff)
                stlr wzr, [x2]
            .a64_no_rel:
                tst x1, (1 << 7)                        // DAIF.I bit 7: 0 means IRQ was enabled
                b.ne .a64_rel_done
                msr daifclr, 2
            .a64_rel_done:
                ret
            end
        end

    // serial_set_stride(arg0=stride_bytes) — configure NS16550 MMIO register spacing (1, 2, or 4)
    align 4
    contract serial_set_stride
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    serial_set_stride:
        do
            let st @ abi.arg0, p @ abi.t0
            if st == 0 then
                st = 1
            end
            addr.near @p, uart_stride_cur
            mem32[p] = st:32
            ret
        end

    // init_default() — configure safe architectural fallback UART (only when boot_info validation fails)
    align 4
    contract init_default
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, flags
        stack_max 16
        stack_net 0
    end
    init_default:
        do
            let k @ abi.arg0, addr_v @ abi.arg1
            frame save abi.lr, align 16
                k = DEFAULT_UART_KIND
                movi @addr_v, DEFAULT_UART_ADDR
                invoke init
            end
            ret
        end

    // init(arg0=uart_kind, arg1=uart_addr_or_va)
    // Safely disables UART when uart_kind == UART_KIND_NONE (zero hardware access).
    // For MMIO UARTs, maps physical addresses to RUBY_EARLY_UART_VA + (addr & 0xfff) while preserving higher-half VAs.
    align 4
    contract init
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    init:
        do
            let kind @ abi.arg0, addr_v @ abi.arg1
            let ptr @ abi.arg2, tmp @ abi.t0

            if kind:32 == bi.UART_KIND_NONE then
                addr.near @ptr, uart_kind_cur
                tmp = bi.UART_KIND_NONE
                mem32[ptr] = tmp:32
                addr.near @ptr, uart_base_cur
                tmp = 0
                mem64[ptr] = tmp
                ret
            end

            // For MMIO UART kinds, convert physical address (< 0x8000...) to early fixmap VA; preserve higher-half VA
            match kind
            when bi.UART_KIND_PL011, bi.UART_KIND_NS16550_MMIO then
                if addr_v >=s 0 then
                    addr_v &= typ.PAGE_OFFSET_MASK
                    movi @tmp, typ.RUBY_EARLY_UART_VA
                    addr_v |= tmp
                end
            end

            addr.near @ptr, uart_kind_cur
            mem32[ptr] = kind:32
            addr.near @ptr, uart_base_cur
            mem64[ptr] = addr_v

            if kind:32 == bi.UART_KIND_NS16550_PIO then
                if_arch x86
                    // Probe NS16550 presence (LSR != 0xFF floating bus & SCR +7 readback)
                    mov rdx, @addr_v
                    add rdx, 5              // LSR (+5)
                    in al, dx
                    cmp al, 0xff
                    je .pio_absent
                    mov rdx, @addr_v
                    add rdx, 7              // SCR (+7)
                    mov al, 0x5a
                    out dx, al
                    in al, dx
                    cmp al, 0x5a
                    jne .pio_absent
                    // Initialize NS16550 115200 8N1 (port in @addr_v / rsi)
                    mov rdx, @addr_v
                    add rdx, 1              // IER = 0 (disable IRQs)
                    xor eax, eax
                    out dx, al
                    add rdx, 2              // LCR (+3) = 0x80 (DLAB=1)
                    mov al, 0x80
                    out dx, al
                    mov rdx, @addr_v        // DLL (+0) = 1 (115200 baud)
                    mov al, 1
                    out dx, al
                    inc rdx                 // DLM (+1) = 0
                    xor eax, eax
                    out dx, al
                    add rdx, 2              // LCR (+3) = 0x03 (8N1, DLAB=0)
                    mov al, 3
                    out dx, al
                    dec rdx                 // FCR (+2) = 0xC7 (enable & clear FIFOs)
                    mov al, 0xc7
                    out dx, al
                    add rdx, 2              // MCR (+4) = 0x03 (DTR | RTS)
                    mov al, 3
                    out dx, al
                    jmp .pio_done
                .pio_absent:
                    lea rdx, [rel uart_kind_cur]
                    mov dword [rdx], bi.UART_KIND_NONE
                .pio_done:
                elseif_arch aarch64
                end
            end
            ret
        end

    // putc_unlocked(arg0=byte) — emit one byte to active UART with bounded poll timeout (caller holds lock or panicking)
    align 4
    contract putc_unlocked
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    putc_unlocked:
        do
            let cbyte @ abi.arg0, base @ abi.arg1, kind @ abi.arg2
            let lim @ abi.arg3, tmp @ abi.t0, r0 @ abi.ret0

            addr.near @lim, uart_kind_cur
            kind:32 = mem32[lim]
            if kind:32 == bi.UART_KIND_NONE then
                ret
            end
            addr.near @lim, uart_base_cur
            base = mem64[lim]
            if base == 0 then
                ret
            end

            match kind
            when bi.UART_KIND_NS16550_PIO then
                if_arch x86
                    mov rdx, @base
                    add rdx, 5              // LSR (+5)
                    mov ecx, UART_POLL_TIMEOUT
                .wait_pio:
                    in al, dx
                    cmp al, 0xff            // floating bus -> abort cleanly
                    je .pio_skip
                    test al, 0x20           // THRE
                    jnz .pio_tx
                    dec ecx
                    jnz .wait_pio
                .pio_tx:
                    mov rdx, @base
                    mov eax, @cbyte:32
                    out dx, al
                .pio_skip:
                elseif_arch aarch64
                end
            when bi.UART_KIND_PL011 then
                movi @lim, UART_POLL_TIMEOUT
                while lim ~= 0 do
                    tmp:32 = mem32[base + PL011_FR_OFF]
                    if_arch aarch64
                        dmb oshld
                    elseif_arch x86
                    end
                    tmp:32 &= PL011_FR_TXFF
                    if tmp:32 == 0 then
                        break
                    end
                    lim -= 1
                end
                if_arch aarch64
                    dmb oshst
                elseif_arch x86
                end
                mem32[base + PL011_DR_OFF] = cbyte:32
            when bi.UART_KIND_NS16550_MMIO then
                addr.near @kind, uart_stride_cur
                kind:32 = mem32[kind]
                if kind == 0 then
                    kind = 1
                end
                movi @lim, UART_POLL_TIMEOUT
                if kind == 4 then
                    while lim ~= 0 do
                        tmp:32 = mem32[base + (NS16550_LSR_OFF * 4)]
                        if_arch aarch64
                            dmb oshld
                        elseif_arch x86
                        end
                        tmp:32 &= NS16550_LSR_THRE
                        if tmp:32 ~= 0 then
                            break
                        end
                        lim -= 1
                    end
                    if_arch aarch64
                        dmb oshst
                    elseif_arch x86
                    end
                    mem32[base] = cbyte:32
                else
                    // lsr_va = base + 5 * stride (in @kind)
                    tmp = NS16550_LSR_OFF
                    kind *= tmp
                    kind += base
                    while lim ~= 0 do
                        tmp = mem8[kind]
                        if_arch aarch64
                            dmb oshld
                        elseif_arch x86
                        end
                        tmp:32 &= NS16550_LSR_THRE
                        if tmp:32 ~= 0 then
                            break
                        end
                        lim -= 1
                    end
                    if_arch aarch64
                        dmb oshst
                    elseif_arch x86
                    end
                    mem8[base] = cbyte
                end
            end
            ret
        end

    // putc(arg0=byte) — SMP-safe locked single-byte UART emit
    align 4
    contract putc
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, flags
        stack_max 64
        stack_net 0
    end
    putc:
        do
            let in_c @ abi.arg0, ch_s @ abi.s0, acq @ abi.s1, sirq @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                ch_s = in_c
                invoke serial_lock_acquire
                acq := r0
                sirq := r1
                a0 := ch_s
                invoke putc_unlocked
                a0 := acq
                a1 := sirq
                invoke serial_lock_release
            end
            ret
        end

    // try_read_byte() -> (ret0=byte, ret1=1 if available else 0) — nonblocking dual-arch UART RX
    align 4
    contract try_read_byte
        inputs    none
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.ret1, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    try_read_byte:
        do
            let r0 @ abi.ret0, r1 @ abi.ret1, base @ abi.arg2, ptr @ abi.t0

            addr.near @ptr, uart_kind_cur
            base:32 = mem32[ptr]
            if base:32 == bi.UART_KIND_NONE then
                goto .rx_none
            end
            addr.near @ptr, uart_base_cur
            ptr = mem64[ptr]
            if ptr == 0 then
                goto .rx_none
            end

            match base
            when bi.UART_KIND_NS16550_PIO then
                if_arch x86
                    mov rdx, @ptr
                    add rdx, 5              // LSR (+5)
                    xor eax, eax
                    in al, dx
                    cmp al, 0xff            // floating bus (absent UART)
                    je .rx_none_x86
                    test al, 0x01           // DR (Data Ready)
                    jz .rx_none_x86
                    mov rdx, @ptr
                    xor eax, eax
                    in al, dx
                    mov edx, 1
                    ret
                .rx_none_x86:
                    xor eax, eax
                    xor edx, edx
                    ret
                elseif_arch aarch64
                end
            when bi.UART_KIND_PL011 then
                r0:32 = mem32[ptr + PL011_FR_OFF]
                if_arch aarch64
                    dmb oshld
                elseif_arch x86
                end
                r0:32 &= PL011_FR_RXFE
                if r0:32 == 0 then
                    r0:32 = mem32[ptr + PL011_DR_OFF]
                    r0 &= 0xff
                    r1 = 1
                    ret
                end
                // RX FIFO empty: re-enable PL011 RXIM|RTIM if RX IRQs are enabled (level-triggered GIC SPI 33 storm guard)
                addr.near @base, serial_rx_irq_en
                r0:32 = mem32[base]
                if r0:32 ~= 0 then
                    r0 = PL011_RX_IRQ_MASK
                    if_arch aarch64
                        dmb oshst
                    elseif_arch x86
                    end
                    mem32[ptr + PL011_IMSC_OFF] = r0:32
                    if_arch aarch64
                        dmb oshst
                    elseif_arch x86
                    end
                end
            when bi.UART_KIND_NS16550_MMIO then
                addr.near @base, uart_stride_cur
                base:32 = mem32[base]
                if base == 0 then
                    base = 1
                end
                if base == 4 then
                    r0:32 = mem32[ptr + (NS16550_LSR_OFF * 4)]
                    if_arch aarch64
                        dmb oshld
                    elseif_arch x86
                    end
                    r0 &= NS16550_LSR_DR
                    if r0 ~= 0 then
                        r0:32 = mem32[ptr]
                        r0 &= 0xff
                        r1 = 1
                        ret
                    end
                else
                    r0 = NS16550_LSR_OFF
                    base *= r0
                    r0 = mem8[ptr + base]
                    if_arch aarch64
                        dmb oshld
                    elseif_arch x86
                    end
                    r0 &= NS16550_LSR_DR
                    if r0 ~= 0 then
                        r0 = mem8[ptr]
                        r1 = 1
                        ret
                    end
                end
            end

        .rx_none:
            r0 = 0
            r1 = 0
            ret
        end

    // write_cstr(arg0=cstr_ptr) — SMP-safe locked NUL-terminated UTF-8/ASCII string write
    align 4
    contract write_cstr
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, flags
        stack_max 64
        stack_net 0
    end
    write_cstr:
        do
            let in_p @ abi.arg0, cur @ abi.s0, acq @ abi.s1, sirq @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                cur = in_p
                invoke serial_lock_acquire
                acq := r0
                sirq := r1
                while cur ~= 0 do
                    a0 = mem8[cur]
                    if a0:32 == 0 then
                        break
                    end
                    invoke putc_unlocked
                    cur += 1
                end
                a0 := acq
                a1 := sirq
                invoke serial_lock_release
            end
            ret
        end

    // write_hex64(arg0=val) — SMP-safe locked "0x" + 16 lowercase hex digits
    align 4
    contract write_hex64
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, flags
        stack_max 80
        stack_net 0
    end
    write_hex64:
        do
            let in_v @ abi.arg0
            let val @ abi.s0, cnt @ abi.s1, tbl @ abi.s2, acq @ abi.s3, sirq @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                val = in_v
                addr.near @tbl, hex_digits
                invoke serial_lock_acquire
                acq := r0
                sirq := r1
                a0 = '0'
                invoke putc_unlocked
                a0 = 'x'
                invoke putc_unlocked
                cnt = 16
                repeat
                    a1 = val
                    a1 >>= 60
                    a0 = mem8[tbl + a1]
                    invoke putc_unlocked
                    val <<= 4
                    cnt -= 1
                until cnt == 0
                a0 := acq
                a1 := sirq
                invoke serial_lock_release
            end
            ret
        end

    // write_i64_dec(arg0=val) — SMP-safe locked signed 64-bit decimal integer
    align 4
    contract write_i64_dec
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, flags
        stack_max 128
        stack_net 0
    end
    write_i64_dec:
        do
            let in_v @ abi.arg0
            let val @ abi.s0, idx @ abi.s1, p @ abi.s2, acq @ abi.s3, sirq @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(buf: u8[24]), align 16
                val = in_v
                invoke serial_lock_acquire
                acq := r0
                sirq := r1
                if val <s 0 then
                    a0 = '-'
                    invoke putc_unlocked
                    val = -val
                end
                addr_stack @p, frame.buf
                idx = 0
                repeat
                    if_arch x86
                        mov rax, @val
                        xor edx, edx
                        mov ecx, 10
                        div rcx
                        mov @val, rax
                        add dl, '0'
                    elseif_arch aarch64
                        mov @a3, 10
                        udiv @a1, @val, @a3
                        msub @a2, @a1, @a3, @val
                        mov @val, @a1
                        add @a2, @a2, '0'
                    end
                    mem8[p + idx] = a2
                    idx += 1
                until val == 0
                repeat
                    idx -= 1
                    a0 = mem8[p + idx]
                    invoke putc_unlocked
                until idx == 0
                a0 := acq
                a1 := sirq
                invoke serial_lock_release
            end
            ret
        end

    // drain() — wait (with bounded timeout) until UART transmitter shift register is empty
    align 4
    contract drain
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    drain:
        do
            let base @ abi.arg0, kind @ abi.arg1, lim @ abi.arg2, tmp @ abi.t0, r0 @ abi.ret0
            addr.near @lim, uart_kind_cur
            kind:32 = mem32[lim]
            if kind:32 == bi.UART_KIND_NONE then
                ret
            end
            addr.near @lim, uart_base_cur
            base = mem64[lim]
            if base == 0 then
                ret
            end

            match kind
            when bi.UART_KIND_NS16550_PIO then
                if_arch x86
                    mov rdx, @base
                    add rdx, 5
                    mov r10d, UART_POLL_TIMEOUT
                .wait_temt:
                    in al, dx
                    cmp al, 0xff
                    je .drain_done_pio
                    test al, 0x40           // TEMT (TX empty)
                    jnz .drain_done_pio
                    dec r10d
                    jnz .wait_temt
                .drain_done_pio:
                elseif_arch aarch64
                end
            when bi.UART_KIND_PL011 then
                movi @lim, UART_POLL_TIMEOUT
                while lim ~= 0 do
                    tmp:32 = mem32[base + PL011_FR_OFF]
                    if_arch aarch64
                        dmb oshld
                    elseif_arch x86
                    end
                    tmp:32 &= PL011_FR_BUSY
                    if tmp:32 == 0 then
                        break
                    end
                    lim -= 1
                end
            when bi.UART_KIND_NS16550_MMIO then
                addr.near @kind, uart_stride_cur
                kind:32 = mem32[kind]
                if kind == 0 then
                    kind = 1
                end
                movi @lim, UART_POLL_TIMEOUT
                if kind == 4 then
                    while lim ~= 0 do
                        tmp:32 = mem32[base + (NS16550_LSR_OFF * 4)]
                        if_arch aarch64
                            dmb oshld
                        elseif_arch x86
                        end
                        tmp:32 &= NS16550_LSR_TEMT
                        if tmp:32 ~= 0 then
                            break
                        end
                        lim -= 1
                    end
                else
                    tmp = NS16550_LSR_OFF
                    kind *= tmp
                    kind += base
                    while lim ~= 0 do
                        tmp = mem8[kind]
                        if_arch aarch64
                            dmb oshld
                        elseif_arch x86
                        end
                        tmp:32 &= NS16550_LSR_TEMT
                        if tmp:32 ~= 0 then
                            break
                        end
                        lim -= 1
                    end
                end
            end
            ret
        end

    // serial_get_kind() -> ret0=active UART_KIND_*
    align 4
    contract serial_get_kind
        inputs    none
        outputs   abi.ret0
        clobbers  abi.ret0, abi.t0
        stack_max 0
        stack_net 0
    end
    serial_get_kind:
        do
            let r0 @ abi.ret0, p @ abi.t0
            addr.near @p, uart_kind_cur
            r0:32 = mem32[p]
            ret
        end

    // serial_enable_rx_irq() — enable hardware UART receive interrupt (NS16550 ERBFI+OUT2 / PL011 RXIM|RTIM)
    align 4
    contract serial_enable_rx_irq
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    serial_enable_rx_irq:
        do
            let base @ abi.arg0, kind @ abi.arg1, st @ abi.arg2, tmp @ abi.t0

            addr.near @tmp, uart_kind_cur
            kind:32 = mem32[tmp]
            if kind:32 == bi.UART_KIND_NONE then
                ret
            end
            addr.near @tmp, uart_base_cur
            base = mem64[tmp]
            if base == 0 then
                ret
            end

            addr.near @tmp, serial_rx_irq_en
            st = 1
            mem32[tmp] = st:32

            match kind
            when bi.UART_KIND_NS16550_PIO then
                if_arch x86
                    mov rdx, @base
                    add rdx, 4              // MCR (+4) = 0x0B (DTR | RTS | OUT2 to gate ISA IRQ4!)
                    mov al, 0x0b
                    out dx, al
                    mov rdx, @base
                    add rdx, 1              // IER (+1) = 0x01 (ERBFI: Received Data Available IRQ)
                    mov al, 0x01
                    out dx, al
                elseif_arch aarch64
                end
            when bi.UART_KIND_NS16550_MMIO then
                addr.near @tmp, uart_stride_cur
                st:32 = mem32[tmp]
                if st == 0 then
                    st = 1
                end
                if_arch aarch64
                    dmb oshst
                elseif_arch x86
                end
                if st == 4 then
                    tmp = 0x0b
                    mem32[base + 16] = tmp:32       // MCR (+4 * 4)
                    tmp = 0x01
                    mem32[base + 4] = tmp:32        // IER (+1 * 4)
                else
                    tmp = st
                    tmp <<= 2
                    kind = 0x0b
                    mem8[base + tmp] = kind         // MCR (+4 * stride)
                    kind = 0x01
                    mem8[base + st] = kind          // IER (+1 * stride)
                end
                if_arch aarch64
                    dmb oshst
                elseif_arch x86
                end
            when bi.UART_KIND_PL011 then
                tmp = PL011_RX_IRQ_MASK
                if_arch aarch64
                    dmb oshst
                elseif_arch x86
                end
                mem32[base + PL011_ICR_OFF] = tmp:32
                mem32[base + PL011_IMSC_OFF] = tmp:32
                if_arch aarch64
                    dmb oshst
                elseif_arch x86
                end
            end
            ret
        end

    // serial_ack_rx_irq() — acknowledge UART receive interrupt status (PL011 ICR / NS16550 IIR) without discarding RX bytes
    align 4
    contract serial_ack_rx_irq
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    serial_ack_rx_irq:
        do
            let base @ abi.arg0, kind @ abi.arg1, st @ abi.arg2, tmp @ abi.t0

            addr.near @tmp, uart_kind_cur
            kind:32 = mem32[tmp]
            if kind:32 == bi.UART_KIND_NONE then
                ret
            end
            addr.near @tmp, uart_base_cur
            base = mem64[tmp]
            if base == 0 then
                ret
            end

            match kind
            when bi.UART_KIND_PL011 then
                // Mask RXIM|RTIM while bytes remain unread in RX FIFO so level-triggered GIC SPI 33 cannot storm;
                // try_read_byte() re-enables PL011_IMSC once PL011_FR_RXFE confirms the FIFO is drained.
                if_arch aarch64
                    dmb oshst
                elseif_arch x86
                end
                tmp = 0
                mem32[base + PL011_IMSC_OFF] = tmp:32
                tmp = PL011_RX_IRQ_MASK
                mem32[base + PL011_ICR_OFF] = tmp:32
                if_arch aarch64
                    dmb oshst
                elseif_arch x86
                end
            when bi.UART_KIND_NS16550_PIO then
                if_arch x86
                    mov rdx, @base
                    add rdx, 2              // read IIR (+2)
                    in al, dx
                elseif_arch aarch64
                end
            when bi.UART_KIND_NS16550_MMIO then
                addr.near @tmp, uart_stride_cur
                st:32 = mem32[tmp]
                if st == 0 then
                    st = 1
                end
                if st == 4 then
                    tmp:32 = mem32[base + 8]
                else
                    st <<= 1
                    tmp = mem8[base + st]
                end
                if_arch aarch64
                    dmb oshld
                elseif_arch x86
                end
            end
            ret
        end
end
