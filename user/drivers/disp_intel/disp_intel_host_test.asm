// user/drivers/disp_intel/disp_intel_host_test.asm — Deterministic Native Host MMIO Simulator Test
// Exercises the EXACT shared hardware engine (`user/drivers/disp_intel/disp_intel_core.asm`) across:
//   Suite 0: PCI ID classification (Gen9 Skylake/Kaby/Coffee/Comet/Apollo/Gemini, Gen11 Ice Lake,
//            Gen12 Tiger/Rocket/Alder/Raptor, Xe Alchemist/Meteor/Lunar/Arrow, + non-Intel/class rejections)
//   Suite 1: Intel Gen9 (Skylake 0x1912) GOP Pipe A discovery (2560x1600, stride 10240) & atomic VBlank page-flip
//   Suite 2: Intel Gen12 (Alder Lake 0x46A6) Pipe B flip + GMBUS I2C EDID read (0x50, NAK recovery, "RUBY-GMBUS")
//   Suite 3: Intel Xe (Meteor Lake 0x7D55) Pipe C flip + DP AUX I2C-over-AUX EDID (DEFER retries, "RUBY-DPAUX")
//            + DPCD native read (DP 1.4 HBR3 4-lane, 8.1 Gbps) parsed via std/display/edid.asm & std/display/dpcd.asm
//
// Cross-OS standalone executable (zero libc, zero linker):
//   macOS ARM64 (`darwin_a64`): std/macho64_exe.asm (`hdr_minimal_bss` with S_ZEROFILL __DATA,__bss)
//   Linux x86-64 / ARM64 (`sysv_x64`, `aapcs64`): std/elf64_exe.asm (`wx`)

if_abi darwin_a64
    org 0x100000000
    import "std/macho64_exe.asm" as mo_exe
    import "std/abi/darwin.asm" as dsys
else
    org 0x400000
    import "std/elf64_exe.asm" as elf_exe
end

import "l0/errors.asm" as err
import "std/abi/pci.asm" as pci
import "std/mem.asm" as mem
import "std/display/edid.asm" as edid
import "std/display/dpcd.asm" as dpcd
import "user/drivers/disp_intel/disp_intel_core.asm" as intel

if_arch x86
    bits 64
end

// ============================================================================
// Simulated Intel Display Engine Register File & State
// ============================================================================

struct SimPipe, layout=c
    pipeconf:         u32                       // +0x00 PIPECONF (0x70008 + pipe*0x1000)
    pipesrc:          u32                       // +0x04 PIPESRC  (0x6001C + pipe*0x1000)
    frmcount:         u32                       // +0x08 PIPE_FRMCOUNT_G4X (0x70040 + pipe*0x1000)
    plane_ctl:        u32                       // +0x0C PLANE_CTL (0x70180 + pipe*0x1000)
    plane_stride:     u32                       // +0x10 PLANE_STRIDE (0x70188 + pipe*0x1000)
    plane_surf:       u32                       // +0x14 PLANE_SURF (0x7019C + pipe*0x1000)
    plane_surflive:   u32                       // +0x18 PLANE_SURFLIVE (0x701AC + pipe*0x1000)
    vblank_countdown: u32                       // +0x1C polls remaining until armed flip latches
end
assert SimPipe.SIZE == 32

struct SimDisp, layout=c
    pipes:              u8[SimPipe.SIZE * 3]    // +0x000 Pipes A, B, C (96 bytes)
    plane_surf_writes:  u32                     // +0x060 total PLANE_SURF writes observed
    sleep_cnt:          u32                     // +0x064 total sleep callbacks observed
    sleep_ns_total:     u64                     // +0x068 cumulative synthetic sleep ns

    // PCH GMBUS I2C Engine State
    gmbus0:             u32                     // +0x070 active pin pair
    gmbus1:             u32                     // +0x074 last command
    gmbus2:             u32                     // +0x078 live status
    gmbus4:             u32                     // +0x07C IRQ mask
    gmbus5:             u32                     // +0x080 2-byte index
    gmbus_conn_pin:     u32                     // +0x084 connected pin pair (0 = none)
    gmbus_pos:          u32                     // +0x088 current EDID read offset
    gmbus_rem:          u32                     // +0x08C remaining bytes in current transfer
    gmbus_stops:        u32                     // +0x090 GMBUS CYCLE_STOP count
    gmbus_naks:         u32                     // +0x094 GMBUS SATOER NAK count

    // DisplayPort AUX Channel State
    aux_conn_port:      u32                     // +0x098 connected DP port (0..4, 0xFF = none)
    aux_ctl:            u32                     // +0x09C last DPA_AUX_CH_CTL status for connected port
    aux_data:           u32[5]                  // +0x0A0 DATA1..DATA5 big-endian dwords
    aux_i2c_off:        u32                     // +0x0B4 current I2C-over-AUX EDID byte cursor
    aux_native_defers:  u32                     // +0x0B8 remaining native DEFER injections
    aux_i2c_defers:     u32                     // +0x0BC remaining I2C DEFER injections
    aux_i2c_stops:      u32                     // +0x0C0 I2C-over-AUX STOP count
    aux_xfers:          u32                     // +0x0C4 total DP AUX transactions processed
    _pad_c8:            u64                     // +0x0C8

    // Simulated Panel EDID & DPCD ROMs
    gmbus_edid:         u8[256]                 // +0x0D0 GMBUS HDMI/DVI EDID ROM
    aux_edid:           u8[256]                 // +0x1D0 DP AUX EDID ROM
    dpcd_rom:           u8[16]                  // +0x2D0 DPCD 0x0000..0x000F ROM
end
assert SimDisp.SIZE == 0x2E0

struct SimArena, layout=c
    ops:                u8[intel.IntelOps.SIZE]     // +0x000
    state:              u8[intel.IntelState.SIZE]   // +0x020
    sim:                u8[SimDisp.SIZE]            // +0x1E8
    edid_buf:           u8[256]                     // +0x4C8
    edid_info:          u8[edid.EdidInfo.SIZE]      // +0x5C8
    dpcd_buf:           u8[16]                      // +0x620
    fail_buf:           u8[16]                      // +0x630
end

BSS_SIZE = SimArena.SIZE
MSG_PASS_LEN = 122
MSG_FAIL_LEN = 36

// ============================================================================
// Executable Container Header (Mach-O 64 with S_ZEROFILL BSS / Linux ELF64 W^X)
// ============================================================================

if_abi darwin_a64
ehdr:
    emit mo_exe.hdr_minimal_bss(entry=_start, base=ehdr, text_end=text_end, file_end=file_end, bss_size=BSS_SIZE, uuid0=0x70736964, uuid1=0x65746e69, uuid2=0x6f685f6c, uuid3=0x34687473)
else
ehdr:
    emit elf_exe.wx(entry=_start, text_end=file_end, mem_end=file_end + BSS_SIZE)
end

// ============================================================================
// Contracts
// ============================================================================

contract host_write
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 0
    stack_net 0
end

contract host_exit
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 0
    stack_net 0
end

contract fail_step
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 64
    stack_net 0
end

contract sim_read32
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 64
    stack_net 0
end

contract sim_aux_execute
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract sim_write32
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 192
    stack_net 0
end

contract sim_sleep_ns
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 0
    stack_net 0
end

contract sim_barrier
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 0
    stack_net 0
end

contract finalize_edid_checksum
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 0
    stack_net 0
end

contract sim_init_arena
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract test_pci_classification
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 256
    stack_net 0
end

contract test_gen9_gop_and_flip
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 640
    stack_net 0
end

contract test_gen12_gmbus_edid
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1024
    stack_net 0
end

contract test_xe_dp_aux_and_dpcd
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 1024
    stack_net 0
end

contract run_all_tests
    inputs    none
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 1280
    stack_net 0
end

// ============================================================================
// Entry Point & Minimal Host Syscalls (Darwin ARM64 / Linux x86-64 & ARM64)
// ============================================================================

align 4
_start:
if_abi darwin_a64
    bl run_all_tests
    b host_exit
elseif_arch aarch64
    mov x9, sp
    and x9, x9, -16
    mov sp, x9
    bl run_all_tests
    b host_exit
else
    and rsp, -16
    call run_all_tests
    mov rdi, rax
    call host_exit
end

align 4
host_write:
if_abi darwin_a64
    mov x16, dsys.SYS_WRITE
    svc 0x80
    ret
elseif_arch aarch64
    mov x8, 64
    svc 0
    ret
else
    mov eax, 1
    syscall
    ret
end

align 4
host_exit:
if_abi darwin_a64
    mov x16, dsys.SYS_EXIT
    svc 0x80
    ret
elseif_arch aarch64
    mov x8, 94
    svc 0
    ret
else
    mov eax, 231
    syscall
    ret
end

// fail_step(arg0=u32 step_id 0..999) — prints failing step to stderr and exits 1
align 4
fail_step:
    do
        let code_s @ abi.s0
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, align 16
            code_s := a0
            a0 = 2
            addr @a1, msg_fail
            a2 = MSG_FAIL_LEN
            invoke host_write

            addr @t0, bss_base
            movi @t1, SimArena.fail_buf
            t0 += t1

            t1 = 0
            while code_s >=u 100 do
                code_s -= 100
                t1 += 1
            end
            t1 += '0'
            mem8[t0 + 0] = t1

            t1 = 0
            while code_s >=u 10 do
                code_s -= 10
                t1 += 1
            end
            t1 += '0'
            mem8[t0 + 1] = t1

            code_s += '0'
            mem8[t0 + 2] = code_s
            t1 = 10
            mem8[t0 + 3] = t1

            a0 = 2
            a1 := t0
            a2 = 4
            invoke host_write

            a0 = 1
            invoke host_exit
        end
        ret
    end

// ============================================================================
// Simulated Intel Display Engine MMIO (Pipes, Primary Planes, GMBUS, DP AUX)
// ============================================================================

align 4
sim_read32:
    do
        let sim @ abi.arg0, off @ abi.arg1, r0 @ abi.ret0
        let a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, t0 @ abi.t0, t1 @ abi.t1

        // ---- 1. Pipe & Primary Plane Registers (Pipes 0, 1, 2) ----
        a2 = 0
        while a2 <u 3 do
            a3 := a2
            a3 <<= 12                           // pipe * 0x1000
            t0 := a2
            t0 <<= 5                            // pipe * SimPipe.SIZE (32)
            t0 += sim                           // &sim.pipes[a2]

            movi @t1, intel.REG_PIPECONF_BASE
            t1 += a3
            if off == t1 then
                r0:32 = mem32[t0 + SimPipe.pipeconf]
                ret
            end

            movi @t1, intel.REG_PIPESRC_BASE
            t1 += a3
            if off == t1 then
                r0:32 = mem32[t0 + SimPipe.pipesrc]
                ret
            end

            movi @t1, intel.REG_PIPE_FRMCOUNT_BASE
            t1 += a3
            if off == t1 then
                r0:32 = mem32[t0 + SimPipe.frmcount]
                ret
            end

            movi @t1, intel.REG_PLANE_CTL_BASE
            t1 += a3
            if off == t1 then
                r0:32 = mem32[t0 + SimPipe.plane_ctl]
                ret
            end

            movi @t1, intel.REG_PLANE_STRIDE_BASE
            t1 += a3
            if off == t1 then
                r0:32 = mem32[t0 + SimPipe.plane_stride]
                ret
            end

            movi @t1, intel.REG_PLANE_SURF_BASE
            t1 += a3
            if off == t1 then
                r0:32 = mem32[t0 + SimPipe.plane_surf]
                ret
            end

            movi @t1, intel.REG_PLANE_SURFLIVE_BASE
            t1 += a3
            if off == t1 then
                // Model realistic VBlank latency: countdown decrements on each poll until latch!
                t1:32 = mem32[t0 + SimPipe.vblank_countdown]
                if t1 ~= 0 then
                    t1 -= 1
                    mem32[t0 + SimPipe.vblank_countdown] = t1:32
                    if t1 == 0 then
                        a3:32 = mem32[t0 + SimPipe.plane_surf]
                        mem32[t0 + SimPipe.plane_surflive] = a3:32
                        a3:32 = mem32[t0 + SimPipe.frmcount]
                        a3 += 1
                        mem32[t0 + SimPipe.frmcount] = a3:32
                    end
                end
                r0:32 = mem32[t0 + SimPipe.plane_surflive]
                ret
            end

            a2 += 1
        end

        // ---- 2. PCH GMBUS Registers (0xC5100..0xC5120) ----
        movi @t0, intel.REG_GMBUS0
        if off == t0 then
            r0:32 = mem32[sim + SimDisp.gmbus0]
            ret
        end
        movi @t0, intel.REG_GMBUS1
        if off == t0 then
            r0:32 = mem32[sim + SimDisp.gmbus1]
            ret
        end
        movi @t0, intel.REG_GMBUS2
        if off == t0 then
            r0:32 = mem32[sim + SimDisp.gmbus2]
            ret
        end
        movi @t0, intel.REG_GMBUS3
        if off == t0 then
            // Pack next 4 LE bytes from sim.gmbus_edid[gmbus_pos..] into a4 (preserving sim on aapcs64!)
            a2:32 = mem32[sim + SimDisp.gmbus_pos]
            a3:32 = mem32[sim + SimDisp.gmbus_rem]
            a4 = 0
            t0 = 0
            while t0 <u 4 do
                if a3 == 0 then
                    break
                end
                if a2 <u 256 then
                    movi @t1, SimDisp.gmbus_edid
                    t1 += sim
                    t1 = mem8[t1 + a2]
                    // Shift byte into position t0 * 8
                    if t0 == 1 then
                        t1 <<= 8
                    elseif t0 == 2 then
                        t1 <<= 16
                    elseif t0 == 3 then
                        t1 <<= 24
                    end
                    a4 |= t1
                end
                a2 += 1
                a3 -= 1
                t0 += 1
            end
            mem32[sim + SimDisp.gmbus_pos] = a2:32
            mem32[sim + SimDisp.gmbus_rem] = a3:32
            if a3 == 0 then
                // Transfer complete: clear HW_RDY, set HW_WAIT_PHASE
                movi @t0, intel.GMBUS_ACTIVE | intel.GMBUS_HW_WAIT_PHASE
                mem32[sim + SimDisp.gmbus2] = t0:32
            end
            r0 := a4
            ret
        end
        movi @t0, intel.REG_GMBUS4
        if off == t0 then
            r0:32 = mem32[sim + SimDisp.gmbus4]
            ret
        end

        // ---- 3. DisplayPort AUX Registers (0x64010 + port * 0x100) ----
        a2:32 = mem32[sim + SimDisp.aux_conn_port]
        if a2 <u intel.DP_AUX_MAX_PORTS then
            a3 := a2
            a3 <<= 8
            movi @t0, intel.REG_DP_AUX_CTL_BASE
            t0 += a3
            if off == t0 then
                r0:32 = mem32[sim + SimDisp.aux_ctl]
                ret
            end
            // DATA1..DATA5 (offsets +4, +8, +12, +16, +20)
            t1 := t0
            t1 += 4
            if off >=u t1 then
                t0 := off
                t0 -= t1
                if t0 <u 20 then
                    t1 := sim
                    t1 += SimDisp.aux_data
                    r0:32 = mem32[t1 + t0]
                    ret
                end
            end
        end

        // Unconnected DP AUX port CTL reads back timeout error after send
        movi @t0, intel.REG_DP_AUX_CTL_BASE
        movi @t1, intel.REG_DP_AUX_CTL_BASE + 0x500
        if off >=u t0 then
            if off <u t1 then
                a2 := off
                a2 &= 0xff
                if a2 == 0x10 then
                    movi @r0, intel.DP_AUX_CTL_DONE | intel.DP_AUX_CTL_TIMEOUT_ERR
                    ret
                end
            end
        end

        r0 = 0
        ret
    end

// sim_aux_execute(arg0=sim*, arg1=ctl_val) — processes a DP AUX transaction on connected port
align 4
sim_aux_execute:
    do
        let sim_s @ abi.s0, tx_len @ abi.s1, cmd_s @ abi.s2, addr_s @ abi.s3, req_len @ abi.s4
        let rx_len @ abi.s5
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(tx: u8[24], rx: u8[24]), align 16
            sim_s := a0
            tx_len := a1
            movi @t0, intel.DP_AUX_CTL_MSG_SZ_MASK
            tx_len &= t0
            tx_len >>= intel.DP_AUX_CTL_MSG_SZ_SHIFT

            t0:32 = mem32[sim_s + SimDisp.aux_xfers]
            t0 += 1
            mem32[sim_s + SimDisp.aux_xfers] = t0:32

            // Unpack DATA1..DATA5 big-endian into frame.tx[0..19]
            t0 = 0
            while t0 <u 20 do
                t1 := sim_s
                t1 += SimDisp.aux_data
                a2:32 = mem32[t1 + t0]
                addr_stack @t1, frame.tx
                t1 += t0
                a0 := a2
                a0 >>= 24
                mem8[t1 + 0] = a0
                a0 := a2
                a0 >>= 16
                mem8[t1 + 1] = a0
                a0 := a2
                a0 >>= 8
                mem8[t1 + 2] = a0
                mem8[t1 + 3] = a2
                t0 += 4
            end

            // Zero frame.rx[0..23]
            addr_stack @a0, frame.rx
            a1 = 24
            invoke mem.zero

            // Decode request header: cmd = tx[0]>>4, addr20 = ((tx[0]&0xF)<<16)|(tx[1]<<8)|tx[2]
            addr_stack @t1, frame.tx
            cmd_s = mem8[t1 + 0]
            cmd_s >>= 4
            cmd_s &= 0x0f

            addr_s = mem8[t1 + 0]
            addr_s &= 0x0f
            addr_s <<= 16
            t0 = mem8[t1 + 1]
            t0 <<= 8
            addr_s |= t0
            t0 = mem8[t1 + 2]
            addr_s |= t0

            if tx_len >=u 4 then
                req_len = mem8[t1 + 3]
                req_len += 1
            else
                req_len = 0
            end

            // ---- Dispatch Native Read (DPCD) ----
            if cmd_s == dpcd.AUX_NATIVE_READ then
                // Inject native DEFER if armed!
                t0:32 = mem32[sim_s + SimDisp.aux_native_defers]
                if t0 ~= 0 then
                    t0 -= 1
                    mem32[sim_s + SimDisp.aux_native_defers] = t0:32
                    addr_stack @t1, frame.rx
                    t0 = dpcd.AUX_DEFER << 4
                    mem8[t1 + 0] = t0
                    rx_len = 1
                    goto .pack_reply
                end

                // Reply ACK + DPCD bytes from dpcd_rom[addr_s..]
                addr_stack @t1, frame.rx
                t0 = dpcd.AUX_ACK << 4
                mem8[t1 + 0] = t0
                t0 = 0
                while t0 <u req_len do
                    a0 := addr_s
                    a0 += t0
                    if a0 <u 16 then
                        movi @a1, SimDisp.dpcd_rom
                        a1 += sim_s
                        a2 = mem8[a1 + a0]
                    else
                        a2 = 0
                    end
                    addr_stack @t1, frame.rx
                    a0 := t0
                    a0 += 1
                    mem8[t1 + a0] = a2
                    t0 += 1
                end
                rx_len := req_len
                rx_len += 1
                goto .pack_reply
            end

            // ---- Dispatch I2C-over-AUX (DDC 0x50) ----
            if addr_s ~= dpcd.DDC_EDID_ADDR then
                // Unknown I2C address -> I2C NACK
                addr_stack @t1, frame.rx
                t0 = dpcd.AUX_NACK << 6
                mem8[t1 + 0] = t0
                rx_len = 1
                goto .pack_reply
            end

            // Address-only I2C STOP (tx_len == 3 / req_len == 0)
            if req_len == 0 then
                t0:32 = mem32[sim_s + SimDisp.aux_i2c_stops]
                t0 += 1
                mem32[sim_s + SimDisp.aux_i2c_stops] = t0:32
                addr_stack @t1, frame.rx
                t0 = 0                          // Native ACK | I2C ACK
                mem8[t1 + 0] = t0
                rx_len = 1
                goto .pack_reply
            end

            // Check read vs write (bit 0 of cmd_s: 0=write, 1=read)
            t0 := cmd_s
            t0 &= 1
            if t0 == 0 then
                // I2C-over-AUX Write: latch 1-byte EDID offset from tx[4]
                addr_stack @t1, frame.tx
                t0 = mem8[t1 + 4]
                mem32[sim_s + SimDisp.aux_i2c_off] = t0:32
                addr_stack @t1, frame.rx
                t0 = 0                          // Native ACK | I2C ACK
                mem8[t1 + 0] = t0
                rx_len = 1
                goto .pack_reply
            else
                // I2C-over-AUX Read: inject deterministic I2C DEFER if armed!
                t0:32 = mem32[sim_s + SimDisp.aux_i2c_defers]
                if t0 ~= 0 then
                    t0 -= 1
                    mem32[sim_s + SimDisp.aux_i2c_defers] = t0:32
                    addr_stack @t1, frame.rx
                    t0 = dpcd.AUX_DEFER << 6    // I2C DEFER (0x80)
                    mem8[t1 + 0] = t0
                    rx_len = 1
                    goto .pack_reply
                end

                // Return req_len bytes from sim.aux_edid[aux_i2c_off..] and advance cursor
                addr_stack @t1, frame.rx
                t0 = 0                          // Native ACK | I2C ACK
                mem8[t1 + 0] = t0

                a2:32 = mem32[sim_s + SimDisp.aux_i2c_off]
                t0 = 0
                while t0 <u req_len do
                    if a2 <u 256 then
                        movi @a1, SimDisp.aux_edid
                        a1 += sim_s
                        a0 = mem8[a1 + a2]
                    else
                        a0 = 0
                    end
                    addr_stack @t1, frame.rx
                    a1 := t0
                    a1 += 1
                    mem8[t1 + a1] = a0
                    a2 += 1
                    t0 += 1
                end
                mem32[sim_s + SimDisp.aux_i2c_off] = a2:32
                rx_len := req_len
                rx_len += 1
            end

        .pack_reply:
            // Pack frame.rx[0..19] big-endian into sim.aux_data[0..4]
            t0 = 0
            while t0 <u 20 do
                addr_stack @t1, frame.rx
                t1 += t0
                a2 = mem8[t1 + 0]
                a2 <<= 24
                a0 = mem8[t1 + 1]
                a0 <<= 16
                a2 |= a0
                a0 = mem8[t1 + 2]
                a0 <<= 8
                a2 |= a0
                a0 = mem8[t1 + 3]
                a2 |= a0

                t1 := sim_s
                t1 += SimDisp.aux_data
                mem32[t1 + t0] = a2:32
                t0 += 4
            end

            // Complete transaction: SEND_BUSY=0, DONE=1, msg_size=rx_len
            movi @t0, intel.DP_AUX_CTL_DONE
            t1 := rx_len
            t1 <<= intel.DP_AUX_CTL_MSG_SZ_SHIFT
            t0 |= t1
            mem32[sim_s + SimDisp.aux_ctl] = t0:32
        end
        ret
    end

align 4
sim_write32:
    do
        let sim_s @ abi.s0
        let sim @ abi.arg0, off @ abi.arg1, val @ abi.arg2
        let a3 @ abi.arg3, t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, align 16
            sim_s := sim
            movi @t0, 0xffffffff
            val &= t0

            // ---- 1. Pipe PLANE_SURF writes (Pipes 0, 1, 2) ----
            a3 = 0
            while a3 <u 3 do
                t0 := a3
                t0 <<= 12
                movi @t1, intel.REG_PLANE_SURF_BASE
                t1 += t0
                if off == t1 then
                    t0 := a3
                    t0 <<= 5
                    t0 += sim_s
                    movi @t1, intel.PLANE_SURF_ADDR_MASK
                    val &= t1
                    mem32[t0 + SimPipe.plane_surf] = val:32
                    // Arm 3-poll VBlank latency before SURFLIVE latches & FRMCOUNT increments!
                    t1 = 3
                    mem32[t0 + SimPipe.vblank_countdown] = t1:32
                    t1:32 = mem32[sim_s + SimDisp.plane_surf_writes]
                    t1 += 1
                    mem32[sim_s + SimDisp.plane_surf_writes] = t1:32
                    goto .done
                end
                a3 += 1
            end

            // ---- 2. PCH GMBUS Registers ----
            movi @t0, intel.REG_GMBUS0
            if off == t0 then
                mem32[sim_s + SimDisp.gmbus0] = val:32
                if val == 0 then
                    t0 = 0
                    mem32[sim_s + SimDisp.gmbus2] = t0:32
                end
                goto .done
            end
            movi @t0, intel.REG_GMBUS4
            if off == t0 then
                mem32[sim_s + SimDisp.gmbus4] = val:32
                goto .done
            end
            movi @t0, intel.REG_GMBUS5
            if off == t0 then
                mem32[sim_s + SimDisp.gmbus5] = val:32
                goto .done
            end
            movi @t0, intel.REG_GMBUS1
            if off == t0 then
                mem32[sim_s + SimDisp.gmbus1] = val:32

                // SW_CLR_INT clears error/NAK status
                movi @t0, intel.GMBUS_SW_CLR_INT
                t0 &= val
                if t0 ~= 0 then
                    t0 = 0
                    mem32[sim_s + SimDisp.gmbus2] = t0:32
                    goto .done
                end

                // CYCLE_STOP terminates active transaction
                movi @t0, intel.GMBUS_CYCLE_STOP
                t0 &= val
                if t0 ~= 0 then
                    t0 = 0
                    mem32[sim_s + SimDisp.gmbus2] = t0:32
                    t0:32 = mem32[sim_s + SimDisp.gmbus_stops]
                    t0 += 1
                    mem32[sim_s + SimDisp.gmbus_stops] = t0:32
                    goto .done
                end

                // SW_RDY | CYCLE_INDEX starts EDID index-read
                movi @t0, intel.GMBUS_SW_RDY | intel.GMBUS_CYCLE_INDEX
                t1 := val
                t1 &= t0
                if t1 == t0 then
                    // Check connected pin pair and 7-bit I2C slave address == 0x50
                    t0:32 = mem32[sim_s + SimDisp.gmbus0]
                    t0 &= intel.GMBUS_PIN_MASK
                    t1:32 = mem32[sim_s + SimDisp.gmbus_conn_pin]
                    a3 := val
                    a3 >>= 1
                    a3 &= 0x7f
                    if t0 ~= t1 then
                        movi @t0, intel.GMBUS_SATOER
                        mem32[sim_s + SimDisp.gmbus2] = t0:32
                        t0:32 = mem32[sim_s + SimDisp.gmbus_naks]
                        t0 += 1
                        mem32[sim_s + SimDisp.gmbus_naks] = t0:32
                        goto .done
                    end
                    if a3 ~= dpcd.DDC_EDID_ADDR then
                        movi @t0, intel.GMBUS_SATOER
                        mem32[sim_s + SimDisp.gmbus2] = t0:32
                        t0:32 = mem32[sim_s + SimDisp.gmbus_naks]
                        t0 += 1
                        mem32[sim_s + SimDisp.gmbus_naks] = t0:32
                        goto .done
                    end

                    // Latch start offset (bits 15:8) & byte count (bits 24:16)
                    t0 := val
                    t0 >>= 8
                    t0 &= 0xff
                    mem32[sim_s + SimDisp.gmbus_pos] = t0:32

                    t0 := val
                    t0 >>= 16
                    t0 &= 0x1ff
                    mem32[sim_s + SimDisp.gmbus_rem] = t0:32

                    movi @t0, intel.GMBUS_ACTIVE | intel.GMBUS_HW_RDY
                    mem32[sim_s + SimDisp.gmbus2] = t0:32
                end
                goto .done
            end

            // ---- 3. DisplayPort AUX Channel Writes ----
            a3:32 = mem32[sim_s + SimDisp.aux_conn_port]
            if a3 <u intel.DP_AUX_MAX_PORTS then
                t0 := a3
                t0 <<= 8
                movi @t1, intel.REG_DP_AUX_CTL_BASE
                t1 += t0
                if off == t1 then
                    // Check SEND_BUSY kick vs W1C status clear
                    movi @t0, intel.DP_AUX_CTL_SEND_BUSY
                    t0 &= val
                    if t0 ~= 0 then
                        sim := sim_s
                        off := val
                        invoke sim_aux_execute
                    else
                        // Clear W1C bits
                        t0:32 = mem32[sim_s + SimDisp.aux_ctl]
                        t1 := val
                        t1:32 = ~t1:32
                        t0 &= t1
                        mem32[sim_s + SimDisp.aux_ctl] = t0:32
                    end
                    goto .done
                end

                // DATA1..DATA5 writes
                t1 += 4
                if off >=u t1 then
                    t0 := off
                    t0 -= t1
                    if t0 <u 20 then
                        t1 := sim_s
                        t1 += SimDisp.aux_data
                        mem32[t1 + t0] = val:32
                    end
                end
            end
        .done:
        end
        ret
    end

align 4
sim_sleep_ns:
    do
        let sim @ abi.arg0, dt @ abi.arg1, t0 @ abi.t0
        t0:32 = mem32[sim + SimDisp.sleep_cnt]
        t0 += 1
        mem32[sim + SimDisp.sleep_cnt] = t0:32
        t0 = mem64[sim + SimDisp.sleep_ns_total]
        t0 += dt
        mem64[sim + SimDisp.sleep_ns_total] = t0
        ret
    end

align 4
sim_barrier:
    do
        ret
    end

// finalize_edid_checksum(arg0=blk128*) — computes & writes VESA EDID byte[127] checksum
align 4
finalize_edid_checksum:
    do
        let blk @ abi.arg0, i @ abi.arg1, sum @ abi.arg2, b @ abi.arg3
        sum = 0
        i = 0
        while i <u 127 do
            b = mem8[blk + i]
            sum += b
            i += 1
        end
        b = 0
        b -= sum
        b &= 0xff
        mem8[blk + 127] = b
        ret
    end

// sim_init_arena(arg0=arena*, arg1=pci_dev_id) — zeros arena and binds ops + IntelState + SimDisp
align 4
sim_init_arena:
    do
        let arena_s @ abi.s0, dev_s @ abi.s1
        let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, align 16
            arena_s := a0
            dev_s := a1

            a0 := arena_s
            movi @a1, SimArena.SIZE
            invoke mem.zero

            // Populate IntelOps vtable
            t0 := arena_s
            addr @t1, sim_read32
            mem64[t0 + intel.IntelOps.read32] = t1
            addr @t1, sim_write32
            mem64[t0 + intel.IntelOps.write32] = t1
            addr @t1, sim_sleep_ns
            mem64[t0 + intel.IntelOps.sleep_ns] = t1
            addr @t1, sim_barrier
            mem64[t0 + intel.IntelOps.barrier] = t1

            // Default: no DP AUX port connected (0xFF)
            t0 := arena_s
            movi @t1, SimArena.sim
            t0 += t1
            t1 = 0xff
            mem32[t0 + SimDisp.aux_conn_port] = t1:32

            // Bind IntelState -> ops, io_ctx=sim, vendor/device/gen
            t0 := arena_s
            movi @t1, SimArena.state
            t0 += t1
            mem64[t0 + intel.IntelState.ops] = arena_s
            t1 := arena_s
            movi @a0, SimArena.sim
            t1 += a0
            mem64[t0 + intel.IntelState.io_ctx] = t1
            movi @a0, intel.PCI_VENDOR_INTEL
            mem16[t0 + intel.IntelState.vendor_id] = a0
            mem16[t0 + intel.IntelState.device_id] = dev_s

            movi @a0, intel.PCI_VENDOR_INTEL
            a1 := dev_s
            invoke intel.classify_device
            t0 := arena_s
            movi @t1, SimArena.state
            t0 += t1
            mem32[t0 + intel.IntelState.gen] = r0:32
        end
        ret
    end

// ============================================================================
// Suite 0: PCI Device ID Generation Classification (Gen9 / Gen11 / Gen12 / Xe)
// ============================================================================

align 4
test_pci_classification:
    do
        let i_s @ abi.s0
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, align 16
            // Verify 15 canonical Intel PCI device IDs across Gen9, Gen11, Gen12, and Xe
            i_s = 0
            while i_s <u 15 do
                addr @t0, pci_test_vectors
                t1 := i_s
                t1 <<= 2                        // 4 bytes per entry: u16 dev_id, u16 expected_gen
                movi @a0, intel.PCI_VENDOR_INTEL
                a1 = mem16[t0 + t1]
                invoke intel.classify_device
                addr @t0, pci_test_vectors
                t1 := i_s
                t1 <<= 2
                t1 += 2
                a2 = mem16[t0 + t1]
                if r0 ~= a2 then
                    a0 = 10
                    a0 += i_s
                    invoke fail_step
                end

                // Also verify is_supported_device accepts PCI Class 0x03
                addr @t0, pci_test_vectors
                t1 := i_s
                t1 <<= 2
                movi @a0, intel.PCI_VENDOR_INTEL
                a1 = mem16[t0 + t1]
                a2 = pci.CLASS_DISPLAY
                invoke intel.is_supported_device
                if r0 ~= 1 then
                    a0 = 30
                    a0 += i_s
                    invoke fail_step
                end
                i_s += 1
            end

            // Reject non-Intel vendors (NVIDIA 0x10DE, AMD 0x1002)
            movi @a0, 0x10de
            movi @a1, 0x1912
            invoke intel.classify_device
            if r0 ~= intel.INTEL_DISP_UNKNOWN then
                a0 = 50
                invoke fail_step
            end

            movi @a0, 0x1002
            movi @a1, 0x7d55
            a2 = pci.CLASS_DISPLAY
            invoke intel.is_supported_device
            if r0 ~= 0 then
                a0 = 51
                invoke fail_step
            end

            // Reject unknown Intel device ID & non-display PCI class (0x02 Network)
            movi @a0, intel.PCI_VENDOR_INTEL
            movi @a1, 0x1234
            invoke intel.classify_device
            if r0 ~= intel.INTEL_DISP_UNKNOWN then
                a0 = 52
                invoke fail_step
            end

            movi @a0, intel.PCI_VENDOR_INTEL
            movi @a1, 0x46a6
            a2 = pci.CLASS_NETWORK
            invoke intel.is_supported_device
            if r0 ~= 0 then
                a0 = 53
                invoke fail_step
            end
        end
        ret
    end

// ============================================================================
// Suite 1: Intel Gen9 (Skylake 0x1912) GOP Pipe A Discovery & Atomic Page-Flip
// ============================================================================

align 4
test_gen9_gop_and_flip:
    do
        let arena_s @ abi.s0, st_s @ abi.s1, sim_s @ abi.s2
        let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
            arena_s := a0
            st_s := arena_s
            movi @t0, SimArena.state
            st_s += t0
            sim_s := arena_s
            movi @t0, SimArena.sim
            sim_s += t0

            // Initialize Gen9 Skylake 0x1912
            a0 := arena_s
            movi @a1, 0x1912
            invoke sim_init_arena

            t0:32 = mem32[st_s + intel.IntelState.gen]
            if t0 ~= intel.INTEL_DISP_GEN9 then
                a0 = 100
                invoke fail_step
            end

            // Configure UEFI GOP live Pipe A: 2560x1600, stride=160*64=10240, surf=0x00400000, frm=42
            movi @t0, intel.PIPECONF_ENABLE | intel.PIPECONF_STATE
            mem32[sim_s + SimPipe.pipeconf] = t0:32
            movi @t0, ((2560 - 1) << 16) | (1600 - 1)
            mem32[sim_s + SimPipe.pipesrc] = t0:32
            t0 = 42
            mem32[sim_s + SimPipe.frmcount] = t0:32
            movi @t0, intel.PLANE_CTL_ENABLE | (4 << 24)
            mem32[sim_s + SimPipe.plane_ctl] = t0:32
            t0 = 160                            // 160 * 64B = 10240 bytes/line (2560 * 4 Bpp)
            mem32[sim_s + SimPipe.plane_stride] = t0:32
            movi @t0, 0x00400000
            mem32[sim_s + SimPipe.plane_surf] = t0:32
            mem32[sim_s + SimPipe.plane_surflive] = t0:32

            // Discover active GOP pipe without disturbing PLL/pipe
            a0 := st_s
            invoke intel.discover_gop_pipe
            if r0 ~= err.OK then
                a0 = 101
                invoke fail_step
            end

            t0:32 = mem32[st_s + intel.IntelState.pipe_active]
            if t0 ~= 1 then
                a0 = 102
                invoke fail_step
            end
            t0:32 = mem32[st_s + intel.IntelState.active_pipe]
            if t0 ~= 0 then
                a0 = 103
                invoke fail_step
            end
            t0:32 = mem32[st_s + intel.IntelState.width]
            movi @t1, 2560
            if t0 ~= t1 then
                a0 = 104
                invoke fail_step
            end
            t0:32 = mem32[st_s + intel.IntelState.height]
            movi @t1, 1600
            if t0 ~= t1 then
                a0 = 105
                invoke fail_step
            end
            t0:32 = mem32[st_s + intel.IntelState.stride_bytes]
            movi @t1, 10240
            if t0 ~= t1 then
                a0 = 106
                invoke fail_step
            end
            t0:32 = mem32[st_s + intel.IntelState.surf_addr]
            movi @t1, 0x00400000
            if t0 ~= t1 then
                a0 = 107
                invoke fail_step
            end
            t0:32 = mem32[st_s + intel.IntelState.frame_count]
            if t0 ~= 42 then
                a0 = 108
                invoke fail_step
            end

            // Atomic VBlank Page-Flip #1: 0x00400000 -> 0x01800000 (masking low 12 bits)
            a0 := st_s
            movi @a1, 0x01800123
            invoke intel.flip_surface
            if r0 ~= err.OK then
                a0 = 109
                invoke fail_step
            end

            t0:32 = mem32[st_s + intel.IntelState.surf_addr]
            movi @t1, 0x01800000
            if t0 ~= t1 then
                a0 = 110
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimPipe.plane_surflive]
            movi @t1, 0x01800000
            if t0 ~= t1 then
                a0 = 111
                invoke fail_step
            end
            t0:32 = mem32[st_s + intel.IntelState.frame_count]
            if t0 ~= 43 then
                a0 = 112
                invoke fail_step
            end
            t0:32 = mem32[st_s + intel.IntelState.flip_count]
            if t0 ~= 1 then
                a0 = 113
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimDisp.sleep_cnt]
            if t0 <u 2 then
                a0 = 114
                invoke fail_step
            end

            // Atomic VBlank Page-Flip #2 (back-buffer swap) & #3 (same-buffer VBlank sync)
            a0 := st_s
            movi @a1, 0x02400000
            invoke intel.flip_surface
            if r0 ~= err.OK then
                a0 = 115
                invoke fail_step
            end
            t0:32 = mem32[st_s + intel.IntelState.frame_count]
            if t0 ~= 44 then
                a0 = 116
                invoke fail_step
            end

            a0 := st_s
            movi @a1, 0x02400000
            invoke intel.flip_surface
            if r0 ~= err.OK then
                a0 = 117
                invoke fail_step
            end
            t0:32 = mem32[st_s + intel.IntelState.frame_count]
            if t0 ~= 45 then
                a0 = 118
                invoke fail_step
            end
            t0:32 = mem32[st_s + intel.IntelState.flip_count]
            if t0 ~= 3 then
                a0 = 119
                invoke fail_step
            end

            // Reject >32-bit GGTT surface address with ERR_RANGE
            a0 := st_s
            movi @a1, 0x100400000
            invoke intel.flip_surface
            t0 = err.ERR_RANGE
            if r0 ~= t0 then
                a0 = 120
                invoke fail_step
            end
        end
        ret
    end

// ============================================================================
// Suite 2: Intel Gen12 (Alder Lake 0x46A6) Pipe B Flip + GMBUS I2C EDID Read
// ============================================================================

align 4
test_gen12_gmbus_edid:
    do
        let arena_s @ abi.s0, st_s @ abi.s1, sim_s @ abi.s2, info_s @ abi.s3
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
        let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
            arena_s := a0
            st_s := arena_s
            movi @t0, SimArena.state
            st_s += t0
            sim_s := arena_s
            movi @t0, SimArena.sim
            sim_s += t0

            // Initialize Gen12 Alder Lake 0x46A6
            a0 := arena_s
            movi @a1, 0x46a6
            invoke sim_init_arena

            t0:32 = mem32[st_s + intel.IntelState.gen]
            if t0 ~= intel.INTEL_DISP_GEN12 then
                a0 = 200
                invoke fail_step
            end

            // Configure active Pipe B (1) on Gen12: 1920x1080, stride=120*64=7680, surf=0x03000000
            t1 := sim_s
            t1 += SimPipe.SIZE                  // Pipe B slot
            movi @t0, intel.PIPECONF_ENABLE | intel.PIPECONF_STATE
            mem32[t1 + SimPipe.pipeconf] = t0:32
            movi @t0, ((1920 - 1) << 16) | (1080 - 1)
            mem32[t1 + SimPipe.pipesrc] = t0:32
            t0 = 100
            mem32[t1 + SimPipe.frmcount] = t0:32
            movi @t0, intel.PLANE_CTL_ENABLE | (4 << 24)
            mem32[t1 + SimPipe.plane_ctl] = t0:32
            t0 = 120
            mem32[t1 + SimPipe.plane_stride] = t0:32
            movi @t0, 0x03000000
            mem32[t1 + SimPipe.plane_surf] = t0:32
            mem32[t1 + SimPipe.plane_surflive] = t0:32

            a0 := st_s
            invoke intel.discover_gop_pipe
            if r0 ~= err.OK then
                a0 = 201
                invoke fail_step
            end
            t0:32 = mem32[st_s + intel.IntelState.active_pipe]
            if t0 ~= 1 then
                a0 = 202
                invoke fail_step
            end

            a0 := st_s
            movi @a1, 0x04000000
            invoke intel.flip_surface
            if r0 ~= err.OK then
                a0 = 203
                invoke fail_step
            end
            t0:32 = mem32[st_s + intel.IntelState.frame_count]
            if t0 ~= 101 then
                a0 = 204
                invoke fail_step
            end

            // Load 128-byte VESA EDID 1.4 ("RUBY-GMBUS", 2560x1600 @ 60.000 Hz) onto GMBUS pin pair 5
            a0 := sim_s
            movi @t0, SimDisp.gmbus_edid
            a0 += t0
            addr @a1, edid_gmbus_tmpl
            a2 = 128
            invoke mem.copy

            a0 := sim_s
            movi @t0, SimDisp.gmbus_edid
            a0 += t0
            invoke finalize_edid_checksum

            t0 = 5
            mem32[sim_s + SimDisp.gmbus_conn_pin] = t0:32

            // 1. Unconnected pin pair 4 MUST return ERR_IO (GMBUS NAK) and recover cleanly
            a0 := st_s
            a1 = 4
            a2 := arena_s
            movi @t0, SimArena.edid_buf
            a2 += t0
            a3 = 256
            invoke intel.gmbus_read_edid
            t0 = err.ERR_IO
            if r1 ~= t0 then
                a0 = 205
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimDisp.gmbus_naks]
            if t0 ~= 1 then
                a0 = 206
                invoke fail_step
            end

            // 2. Connected pin pair 5 MUST read 128 bytes cleanly & issue CYCLE_STOP
            a0 := st_s
            a1 = 5
            a2 := arena_s
            movi @t0, SimArena.edid_buf
            a2 += t0
            a3 = 256
            invoke intel.gmbus_read_edid
            if r1 ~= err.OK then
                a0 = 207
                invoke fail_step
            end
            if r0 ~= 128 then
                a0 = 208
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimDisp.gmbus_stops]
            if t0 ~= 1 then
                a0 = 209
                invoke fail_step
            end

            // 3. Parse harvested EDID via Sapphire's std/display/edid.asm
            info_s := arena_s
            movi @t0, SimArena.edid_info
            info_s += t0

            a0 := arena_s
            movi @t0, SimArena.edid_buf
            a0 += t0
            a1 = 128
            a2 := info_s
            a3 = 0
            a4 = 0
            invoke edid.parse
            if r0 ~= 1 then
                a0 = 210
                invoke fail_step
            end

            t0 = mem8[info_s + edid.EdidInfo.valid]
            if t0 ~= 1 then
                a0 = 211
                invoke fail_step
            end
            t0 = mem16[info_s + edid.EdidInfo.pref_mode + edid.EdidMode.width]
            movi @t1, 2560
            if t0 ~= t1 then
                a0 = 212
                invoke fail_step
            end
            t0 = mem16[info_s + edid.EdidInfo.pref_mode + edid.EdidMode.height]
            movi @t1, 1600
            if t0 ~= t1 then
                a0 = 213
                invoke fail_step
            end
            t0:32 = mem32[info_s + edid.EdidInfo.pref_mode + edid.EdidMode.refresh_mhz]
            movi @t1, 60000
            if t0 ~= t1 then
                a0 = 214
                invoke fail_step
            end
            t0 = mem16[info_s + edid.EdidInfo.width_mm]
            movi @t1, 300
            if t0 ~= t1 then
                a0 = 215
                invoke fail_step
            end
            t0 = mem16[info_s + edid.EdidInfo.height_mm]
            movi @t1, 188
            if t0 ~= t1 then
                a0 = 216
                invoke fail_step
            end

            // Verify model name == "RUBY-GMBUS\0"
            a0 := info_s
            a0 += edid.EdidInfo.name
            addr @a1, name_gmbus
            a2 = 11
            invoke mem.eq
            if r0 ~= 1 then
                a0 = 217
                invoke fail_step
            end

            // 4. Verify end-to-end probe_edid falls back cleanly to GMBUS pin 5
            a0 := st_s
            invoke intel.probe_edid
            if r0 ~= err.OK then
                a0 = 218
                invoke fail_step
            end
            t0:32 = mem32[st_s + intel.IntelState.edid_source]
            if t0 ~= intel.EDID_SRC_GMBUS then
                a0 = 219
                invoke fail_step
            end
            t0:32 = mem32[st_s + intel.IntelState.edid_port]
            if t0 ~= 5 then
                a0 = 220
                invoke fail_step
            end
        end
        ret
    end

// ============================================================================
// Suite 3: Intel Xe (Meteor Lake 0x7D55) DP AUX EDID (DEFER retry) + DPCD Read
// ============================================================================

align 4
test_xe_dp_aux_and_dpcd:
    do
        let arena_s @ abi.s0, st_s @ abi.s1, sim_s @ abi.s2, info_s @ abi.s3, dpcd_s @ abi.s4
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
        let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
            arena_s := a0
            st_s := arena_s
            movi @t0, SimArena.state
            st_s += t0
            sim_s := arena_s
            movi @t0, SimArena.sim
            sim_s += t0

            // Initialize Xe Meteor Lake 0x7D55
            a0 := arena_s
            movi @a1, 0x7d55
            invoke sim_init_arena

            t0:32 = mem32[st_s + intel.IntelState.gen]
            if t0 ~= intel.INTEL_DISP_XE then
                a0 = 300
                invoke fail_step
            end

            // Configure active Pipe C (2): 3840x2160, stride=240*64=15360, surf=0x08000000
            t1 := sim_s
            t1 += SimPipe.SIZE * 2              // Pipe C slot
            movi @t0, intel.PIPECONF_ENABLE | intel.PIPECONF_STATE
            mem32[t1 + SimPipe.pipeconf] = t0:32
            movi @t0, ((3840 - 1) << 16) | (2160 - 1)
            mem32[t1 + SimPipe.pipesrc] = t0:32
            t0 = 7
            mem32[t1 + SimPipe.frmcount] = t0:32
            movi @t0, intel.PLANE_CTL_ENABLE | (4 << 24)
            mem32[t1 + SimPipe.plane_ctl] = t0:32
            t0 = 240
            mem32[t1 + SimPipe.plane_stride] = t0:32
            movi @t0, 0x08000000
            mem32[t1 + SimPipe.plane_surf] = t0:32
            mem32[t1 + SimPipe.plane_surflive] = t0:32

            a0 := st_s
            invoke intel.discover_gop_pipe
            if r0 ~= err.OK then
                a0 = 301
                invoke fail_step
            end
            t0:32 = mem32[st_s + intel.IntelState.active_pipe]
            if t0 ~= 2 then
                a0 = 302
                invoke fail_step
            end
            a0 := st_s
            movi @a1, 0x0a000000
            invoke intel.flip_surface
            if r0 ~= err.OK then
                a0 = 303
                invoke fail_step
            end
            t0:32 = mem32[st_s + intel.IntelState.frame_count]
            if t0 ~= 8 then
                a0 = 304
                invoke fail_step
            end

            // Connect DP AUX Port A (0) with DP 1.4 HBR3 4-lane DPCD + "RUBY-DPAUX" 4K60 EDID
            t0 = 0
            mem32[sim_s + SimDisp.aux_conn_port] = t0:32

            // Inject 1 native DEFER + 2 I2C-over-AUX DEFERs to prove retry resilience!
            t0 = 1
            mem32[sim_s + SimDisp.aux_native_defers] = t0:32
            t0 = 2
            mem32[sim_s + SimDisp.aux_i2c_defers] = t0:32

            // Populate DPCD 0x0000..0x000F (DP 1.4, HBR3 = 0x1E = 8.1 Gbps, 4 lanes + enhanced frame = 0x84)
            a0 := sim_s
            movi @t0, SimDisp.dpcd_rom
            a0 += t0
            addr @a1, dpcd_hbr3_4lane
            a2 = 16
            invoke mem.copy

            // Populate 128-byte VESA EDID 1.4 ("RUBY-DPAUX", 3840x2160 @ 60.000 Hz)
            a0 := sim_s
            movi @t0, SimDisp.aux_edid
            a0 += t0
            addr @a1, edid_dpaux_tmpl
            a2 = 128
            invoke mem.copy

            a0 := sim_s
            movi @t0, SimDisp.aux_edid
            a0 += t0
            invoke finalize_edid_checksum

            // 1. Read DPCD 0x0000..0x000F via native DP AUX (surviving 1 DEFER!)
            dpcd_s := arena_s
            movi @t0, SimArena.dpcd_buf
            dpcd_s += t0

            a0 := st_s
            a1 = 0                              // Port A
            a2 := dpcd_s
            invoke intel.dp_aux_read_dpcd
            if r0 ~= err.OK then
                a0 = 305
                invoke fail_step
            end

            t0 = mem8[dpcd_s + dpcd.DPCD_REV]
            if t0 ~= 0x14 then
                a0 = 306
                invoke fail_step
            end
            t0 = mem8[dpcd_s + dpcd.MAX_LINK_RATE]
            if t0 ~= dpcd.RATE_HBR3 then
                a0 = 307
                invoke fail_step
            end
            t0 = mem8[dpcd_s + dpcd.MAX_LANE_COUNT]
            t0 &= 0x1f
            if t0 ~= 4 then
                a0 = 308
                invoke fail_step
            end
            t0:32 = mem32[st_s + intel.IntelState.dpcd_link_kbps]
            movi @t1, 8100000
            if t0 ~= t1 then
                a0 = 309
                invoke fail_step
            end

            // 2. Read 128-byte EDID via DP AUX I2C-over-AUX (surviving 2 I2C DEFER retries!)
            a0 := st_s
            a1 = 0
            a2 := arena_s
            movi @t0, SimArena.edid_buf
            a2 += t0
            a3 = 256
            invoke intel.dp_aux_read_edid
            if r1 ~= err.OK then
                a0 = 310
                invoke fail_step
            end
            if r0 ~= 128 then
                a0 = 311
                invoke fail_step
            end

            // Verify all 3 injected DEFERs were observed & retried, and I2C STOP was sent!
            t0:32 = mem32[st_s + intel.IntelState.aux_defer_count]
            if t0 ~= 3 then
                a0 = 312
                invoke fail_step
            end
            t0:32 = mem32[sim_s + SimDisp.aux_i2c_stops]
            if t0 ~= 1 then
                a0 = 313
                invoke fail_step
            end

            // 3. Parse harvested DP AUX EDID via Sapphire's std/display/edid.asm
            info_s := arena_s
            movi @t0, SimArena.edid_info
            info_s += t0

            a0 := arena_s
            movi @t0, SimArena.edid_buf
            a0 += t0
            a1 = 128
            a2 := info_s
            a3 = 0
            a4 = 0
            invoke edid.parse
            if r0 ~= 1 then
                a0 = 314
                invoke fail_step
            end

            t0 = mem16[info_s + edid.EdidInfo.pref_mode + edid.EdidMode.width]
            movi @t1, 3840
            if t0 ~= t1 then
                a0 = 315
                invoke fail_step
            end
            t0 = mem16[info_s + edid.EdidInfo.pref_mode + edid.EdidMode.height]
            movi @t1, 2160
            if t0 ~= t1 then
                a0 = 316
                invoke fail_step
            end
            t0:32 = mem32[info_s + edid.EdidInfo.pref_mode + edid.EdidMode.refresh_mhz]
            movi @t1, 60000
            if t0 ~= t1 then
                a0 = 317
                invoke fail_step
            end
            t0 = mem16[info_s + edid.EdidInfo.width_mm]
            movi @t1, 597
            if t0 ~= t1 then
                a0 = 318
                invoke fail_step
            end
            t0 = mem16[info_s + edid.EdidInfo.height_mm]
            movi @t1, 336
            if t0 ~= t1 then
                a0 = 319
                invoke fail_step
            end

            a0 := info_s
            a0 += edid.EdidInfo.name
            addr @a1, name_dpaux
            a2 = 11
            invoke mem.eq
            if r0 ~= 1 then
                a0 = 320
                invoke fail_step
            end

            // 4. End-to-end probe_edid on Xe Meteor Lake selects DP AUX Port A directly
            a0 := st_s
            invoke intel.probe_edid
            if r0 ~= err.OK then
                a0 = 321
                invoke fail_step
            end
            t0:32 = mem32[st_s + intel.IntelState.edid_source]
            if t0 ~= intel.EDID_SRC_DP_AUX then
                a0 = 322
                invoke fail_step
            end
            t0:32 = mem32[st_s + intel.IntelState.edid_port]
            if t0 ~= 0 then
                a0 = 323
                invoke fail_step
            end
            t0:32 = mem32[st_s + intel.IntelState.has_edid]
            if t0 ~= 1 then
                a0 = 324
                invoke fail_step
            end
        end
        ret
    end

// ============================================================================
// Top-Level Test Runner
// ============================================================================

align 4
run_all_tests:
    do
        let arena_s @ abi.s0
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0

        frame save abi.lr, abi.s0, align 16
            addr @arena_s, bss_base

            invoke test_pci_classification

            a0 := arena_s
            invoke test_gen9_gop_and_flip

            a0 := arena_s
            invoke test_gen12_gmbus_edid

            a0 := arena_s
            invoke test_xe_dp_aux_and_dpcd

            a0 = 1
            addr @a1, msg_pass
            a2 = MSG_PASS_LEN
            invoke host_write

            r0 = 0
        end
        ret
    end

// ============================================================================
// Emitted Shared Hardware Engine, Stdlib & Read-Only Data
// ============================================================================

emit intel.text
emit edid.text
emit dpcd.text
emit mem.text

align 16
emit edid.rodata

align 4
// (u16 device_id, u16 expected_gen) x 15
pci_test_vectors:
    word 0x1912, intel.INTEL_DISP_GEN9          // Skylake
    word 0x5912, intel.INTEL_DISP_GEN9          // Kaby Lake
    word 0x3e92, intel.INTEL_DISP_GEN9          // Coffee Lake
    word 0x9bc8, intel.INTEL_DISP_GEN9          // Comet Lake
    word 0x5a84, intel.INTEL_DISP_GEN9          // Apollo Lake
    word 0x3184, intel.INTEL_DISP_GEN9          // Gemini Lake
    word 0x8a52, intel.INTEL_DISP_GEN11         // Ice Lake
    word 0x9a49, intel.INTEL_DISP_GEN12         // Tiger Lake
    word 0x4c8a, intel.INTEL_DISP_GEN12         // Rocket Lake
    word 0x46a6, intel.INTEL_DISP_GEN12         // Alder Lake
    word 0xa780, intel.INTEL_DISP_GEN12         // Raptor Lake
    word 0x56a0, intel.INTEL_DISP_XE            // Arc Alchemist
    word 0x7d55, intel.INTEL_DISP_XE            // Meteor Lake
    word 0x64a0, intel.INTEL_DISP_XE            // Lunar Lake
    word 0x7d67, intel.INTEL_DISP_XE            // Arrow Lake

// DPCD 0x0000..0x000F: DP 1.4 (0x14), HBR3 (0x1E = 8.1 Gbps), 4 lanes + enhanced framing (0x84)
dpcd_hbr3_4lane:
    byte 0x14, dpcd.RATE_HBR3, 0x84, 0x01, 0x01, 0x00, 0x01, 0x80
    byte 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00

// VESA EDID 1.4 Template #1 (GMBUS): 2560x1600 @ 60.000 Hz (h_tot=2720, v_tot=1650, pclk=269280 kHz), 300x188 mm, "RUBY-GMBUS"
edid_gmbus_tmpl:
    byte 0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00     // 0..7: EDID magic
    byte 0x48, 0x59, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00     // 8..15: mfg="RBY", prod=1, serial=1
    byte 0x01, 0x24, 0x01, 0x04                             // 16..19: week=1, year=2026, EDID 1.4
    byte 0xa5, 0x1e, 0x13, 0x78, 0x02                       // 20..24: digital 8bpc DP, 30x19 cm, gamma 2.2
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 // 25..34: chromaticity
    byte 0x00, 0x00, 0x00                                   // 35..37: established timings
    byte 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01     // 38..45: standard timings (unused)
    byte 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01     // 46..53: standard timings (unused)
    // 54..71: DTD #1 — 2560x1600 @ 60.000 Hz, 300x188 mm
    byte 0x30, 0x69, 0x00, 0xa0, 0xa0, 0x40, 0x32, 0x60, 0x30, 0x20, 0x36, 0x00, 0x2c, 0xbc, 0x10, 0x00, 0x00, 0x1e
    // 72..89: Display Descriptor 0xFC (Monitor Name = "RUBY-GMBUS")
    byte 0x00, 0x00, 0x00, 0xfc, 0x00, 'R', 'U', 'B', 'Y', '-', 'G', 'M', 'B', 'U', 'S', 0x0a, 0x20, 0x20
    // 90..107: Dummy descriptor
    byte 0x00, 0x00, 0x00, 0x10, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    // 108..125: Dummy descriptor
    byte 0x00, 0x00, 0x00, 0x10, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    // 126..127: ext_count=0, checksum (filled dynamically by finalize_edid_checksum)
    byte 0x00, 0x00
edid_gmbus_tmpl_end:
assert (edid_gmbus_tmpl_end - edid_gmbus_tmpl) == 128

// VESA EDID 1.4 Template #2 (DP AUX): 3840x2160 @ 60.000 Hz (h_tot=4000, v_tot=2250, pclk=540000 kHz), 597x336 mm, "RUBY-DPAUX"
edid_dpaux_tmpl:
    byte 0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00     // 0..7: EDID magic
    byte 0x48, 0x59, 0x02, 0x00, 0x02, 0x00, 0x00, 0x00     // 8..15: mfg="RBY", prod=2, serial=2
    byte 0x01, 0x24, 0x01, 0x04                             // 16..19: week=1, year=2026, EDID 1.4
    byte 0xb5, 0x3c, 0x22, 0x78, 0x02                       // 20..24: digital 10bpc DP, 60x34 cm, gamma 2.2
    byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 // 25..34: chromaticity
    byte 0x00, 0x00, 0x00                                   // 35..37: established timings
    byte 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01     // 38..45: standard timings (unused)
    byte 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01     // 46..53: standard timings (unused)
    // 54..71: DTD #1 — 3840x2160 @ 60.000 Hz, 597x336 mm
    byte 0xf0, 0xd2, 0x00, 0xa0, 0xf0, 0x70, 0x5a, 0x80, 0x30, 0x20, 0x36, 0x00, 0x55, 0x50, 0x21, 0x00, 0x00, 0x1e
    // 72..89: Display Descriptor 0xFC (Monitor Name = "RUBY-DPAUX")
    byte 0x00, 0x00, 0x00, 0xfc, 0x00, 'R', 'U', 'B', 'Y', '-', 'D', 'P', 'A', 'U', 'X', 0x0a, 0x20, 0x20
    // 90..107: Dummy descriptor
    byte 0x00, 0x00, 0x00, 0x10, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    // 108..125: Dummy descriptor
    byte 0x00, 0x00, 0x00, 0x10, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    // 126..127: ext_count=0, checksum (filled dynamically by finalize_edid_checksum)
    byte 0x00, 0x00
edid_dpaux_tmpl_end:
assert (edid_dpaux_tmpl_end - edid_dpaux_tmpl) == 128

name_gmbus:
    byte "RUBY-GMBUS", 0
name_dpaux:
    byte "RUBY-DPAUX", 0

msg_pass:
    byte "[DISP_INTEL HOST TEST] ALL 4 SUITES PASSED (PCI_ID Gen9-Xe, Gen9 GOP/Flip, Gen12 GMBUS EDID, Xe DP AUX EDID+DEFER & DPCD)\n"
msg_pass_end:
assert (msg_pass_end - msg_pass) == MSG_PASS_LEN

msg_fail:
    byte "[DISP_INTEL HOST TEST] FAIL at step "
msg_fail_end:
assert (msg_fail_end - msg_fail) == MSG_FAIL_LEN

text_end:
if_abi darwin_a64
    align 0x4000
else
    align 0x1000
end
file_end:
bss_base:
