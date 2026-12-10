// user/network/network.asm — Ruby Restartable Userspace Network Service (GEX_KIND_USER, 100% PIC)
// Spec: docs/spec/07-storage-fs-and-networking.md §3
// Pre-wired handles from overseer:
//   Slot 0 = Self Proc, Slot 1 = Self VmSpace, Slot 2 = Owning Job,
//   Slot 3 = DEV_KIND_NET (NetQueue), Slot 4 = App ByteStream (roles 1/2) OR H_NETD_CTL ChannelEnd (role 0)
// Entry arg (arg0):
//   0 = Production Client Service (QEMU SLIRP IP 10.0.2.15, GW 10.0.2.2, DNS 10.0.2.3):
//       RFC 1071 IPv4/TCP/UDP + ARP + 32-socket Client TCP + 8-slot UDP DNS-A & SNTP over network_messages.asm!
//   1 = Guest A Server (IP 10.0.2.1): ARP responder + UDP/TCP echo + forwards payloads to Slot 4 ByteStream (M6)
//   2 = Guest B Client (IP 10.0.2.2): ARP resolves 10.0.2.1, Round-Trip #1 (UDP) & Round-Trip #2 (TCP) (M6)

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/sys_types.asm" as st
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/mem.asm" as mem
import "user/lib/system_calls.asm" as usys
import "user/lib/console_messages.asm" as pcon
import "user/lib/network_messages.asm" as pnet
import "user/network/tcp_core.asm" as tcp

export _start

H_SELF_PROC  = pcon.H_SLOT_SELF_PROC
H_SELF_SPACE = pcon.H_SLOT_SELF_SPACE
H_SELF_JOB   = pcon.H_SLOT_SELF_JOB
H_NET_DEV    = pcon.H_NETD_DEV
H_APP_STREAM = (1 << 16) | 4

// M6 test IPv4 constants: 10.0.2.1 = 0x0102000a (LE), 10.0.2.2 = 0x0202000a (LE)
IP_GUEST_A_LE = 0x0102000a
IP_GUEST_B_LE = 0x0202000a

// Role 0 Port event keys & timing constants
KEY_RX          = 100
KEY_TX          = 200
KEY_CTL0        = 400
KEY_CTL1        = 401
KEY_TICK        = 500
KEY_SOCK_BASE   = 600
RTO_NS          = 250000000                 // 250 ms RTO
TICK_NS         = 50000000                  // 50 ms tick timer
RETX_BUF_STRIDE = 1536                      // >= TCP_MSS (1400)
STREAM_CAP      = 65536                     // 64 KiB ByteStream ring capacity
UDP_MAX_SLOTS   = 8                         // concurrent in-flight UDP (DNS/SNTP) requests
UDP_PAY_STRIDE  = 512                       // per-slot UDP request payload buffer

struct UdpSlot, layout=c
    deadline_ns: u64                        // +0x00  RTO deadline (0 = no timer)
    req_id:      u32                        // +0x08  caller req_id
    dst_ip:      u32                        // +0x0C  destination IPv4 (NBO)
    nh_ip:       u32                        // +0x10  next-hop IPv4 (NBO)
    pay_len:     u32                        // +0x14  UDP payload byte length
    retx:        u32                        // +0x18  retransmit count
    sport:       u16                        // +0x1C  ephemeral local UDP port (key)
    dport:       u16                        // +0x1E  remote UDP port
    txid:        u16                        // +0x20  DNS transaction ID
    op:          u8                         // +0x22  0=idle, 1=DNS_A, 2=SNTP
    cli:         u8                         // +0x23  0=CTL0, 1=CTL1
    arp_wait:    u8                         // +0x24  1=waiting on ARP resolution
    pad0:        u8                         // +0x25
    pad1:        u16                        // +0x26
end
assert UdpSlot.SIZE == 40

region rodata, alloc, align=8
    msg_pkt1: byte "RUBY-OS-NETD-1!", 0
    msg_pkt2: byte "RUBY-OS-NETD-2!", 0
end

region bss, write, nobits, align=16
    my_mac:      reserve u8[8]
    peer_mac:    reserve u8[8]
    sq_buf:      reserve u8[ipc.IoSubmitEntry.SIZE]
    ev_buf:      reserve u8[ipc.PortEvent.SIZE]
    port_h:      reserve u64
    dma_h:       reserve u64
    pkt_va:      reserve u64                // 32 KiB packet pool: 7 RX pages (slot 0 @0, slots 1..6 @(slot+1)*4096) + TX page @4096
    rx_copy_buf: reserve u8[2048]           // copy-out RX frame so DMA RX buffer can be reposted BEFORE any TX!

    // Role 0 TCP/UDP/ARP/Control state
    arp_tbl:     reserve u8[tcp.ArpEntry.SIZE * tcp.ARP_CAP]
    tcp_socks:   reserve u8[tcp.TcpSock.SIZE * tcp.TCP_MAX_SOCKS]
    retx_bufs:   reserve u8[RETX_BUF_STRIDE * tcp.TCP_MAX_SOCKS]
    cli_active:  reserve u8[4]              // [0]=CTL0 active, [1]=CTL1 active
    ctl_rx_buf:  reserve u8[4096]
    ctl_rx_hnd:  reserve u64[8]
    ctl_tx_buf:  reserve u8[64]             // >= NetRespHdr(24) + NetStatusPayload(16) = 40 B
    chan_desc:   reserve u8[ipc.ChanMsgDesc.SIZE]
    grant_one:   reserve u8[st.HandleGrant.SIZE]
    stream_ends: reserve u64[2]
    tcp_bargs:   reserve u8[tcp.TcpBuildArgs.SIZE]
    tcp_parsed:  reserve u8[tcp.TcpParsed.SIZE]
    udp_bargs:   reserve u8[tcp.UdpBuildArgs.SIZE]
    udp_parsed:  reserve u8[tcp.UdpParsed.SIZE]
    udp_slots:   reserve u8[UdpSlot.SIZE * UDP_MAX_SLOTS]
    udp_pay_bufs: reserve u8[UDP_PAY_STRIDE * UDP_MAX_SLOTS]
    tmp_mac:     reserve u8[8]
    ip_id_ctr:   reserve u32
    ephem_port:  reserve u32
    isn_ctr:     reserve u32
    timer_armed: reserve u32
end

region text, exec, align=16
    // helper: post_rx_slot(arg0=slot 0..6) — submits 1 IO_OP_NET_RX for slot 0 (@0) or 1..6 (@(slot+1)*4096)
    align 4
    post_rx_slot:
        do
            let sl @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                sl = a0
                addr @t0, sq_buf
                t1 = KEY_RX
                t1 += sl
                mem64[t0 + ipc.IoSubmitEntry.user_key] = t1
                movi @t1, H_NET_DEV
                mem64[t0 + ipc.IoSubmitEntry.target] = t1
                addr @t1, dma_h
                t1 = mem64[t1]
                mem64[t0 + ipc.IoSubmitEntry.buf_handle] = t1
                t1 = ipc.IO_OP_NET_RX
                mem16[t0 + ipc.IoSubmitEntry.opcode] = t1
                t1 = 0
                mem16[t0 + ipc.IoSubmitEntry.flags] = t1
                mem32[t0 + ipc.IoSubmitEntry.aux32] = t1:32
                mem64[t0 + ipc.IoSubmitEntry.target_off] = t1
                if sl == 0 then
                    t1 = 0
                else
                    t1 := sl
                    t1 += 1
                    t1 <<= 12
                end
                mem64[t0 + ipc.IoSubmitEntry.buf_off] = t1
                movi @t1, 1600
                mem64[t0 + ipc.IoSubmitEntry.len] = t1
                t1 = 0
                mem64[t0 + ipc.IoSubmitEntry.req_id] = t1

                a0 = sc.SYS_PORT_SUBMIT_BATCH
                addr @t1, port_h
                a1 = mem64[t1]
                addr @a2, sq_buf
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // helper: post_rx() — submits slot 0 (used by M6 roles 1/2)
    align 4
    post_rx:
        do
            let a0 @ abi.arg0
            frame save abi.lr, align 16
                a0 = 0
                invoke post_rx_slot
            end
            ret
        end

    // helper: send_tx(arg0=len) — transmits pkt_va[4096..4096+len) via IO_OP_NET_TX
    align 4
    send_tx:
        do
            let nlen @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                nlen = a0
                addr @t0, sq_buf
                t1 = KEY_TX
                mem64[t0 + ipc.IoSubmitEntry.user_key] = t1
                movi @t1, H_NET_DEV
                mem64[t0 + ipc.IoSubmitEntry.target] = t1
                addr @t1, dma_h
                t1 = mem64[t1]
                mem64[t0 + ipc.IoSubmitEntry.buf_handle] = t1
                t1 = ipc.IO_OP_NET_TX
                mem16[t0 + ipc.IoSubmitEntry.opcode] = t1
                t1 = 0
                mem16[t0 + ipc.IoSubmitEntry.flags] = t1
                mem32[t0 + ipc.IoSubmitEntry.aux32] = t1:32
                mem64[t0 + ipc.IoSubmitEntry.target_off] = t1
                movi @t1, 4096
                mem64[t0 + ipc.IoSubmitEntry.buf_off] = t1
                mem64[t0 + ipc.IoSubmitEntry.len] = nlen
                t1 = 0
                mem64[t0 + ipc.IoSubmitEntry.req_id] = t1

                a0 = sc.SYS_PORT_SUBMIT_BATCH
                addr @t1, port_h
                a1 = mem64[t1]
                addr @a2, sq_buf
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // helper: copy_mac(arg0=dst, arg1=src) — copies 6-byte Ethernet MAC
    align 4
    copy_mac:
        do
            let dst @ abi.arg0, src @ abi.arg1, t0 @ abi.t0, t1 @ abi.t1
            t0 = 0
            while t0 <u 6 do
                t1 = mem8[src + t0]
                mem8[dst + t0] = t1
                t0 += 1
            end
            ret
        end

    // helper: build_ipv4_pkt(arg0=proto(17=UDP,6=TCP), arg1=payload_ptr, arg2=payload_len) -> ret0=frame_len
    // (Used by M6 role == 2 Guest B Client — preserved 100% intact!)
    align 4
    build_ipv4_pkt:
        do
            let proto @ abi.s0, pay @ abi.s1, plen @ abi.s2, tx @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                proto = a0
                pay = a1
                plen = a2
                addr @t0, pkt_va
                tx = mem64[t0]
                movi @t0, 4096
                tx += t0

                // Zero 64 bytes
                a0 := tx
                a1 = 64
                invoke mem.zero

                // Ethernet header [0..14): dst=peer_mac, src=my_mac, type=0x0800 (BE: 08 00)
                a0 := tx
                addr @a1, peer_mac
                invoke copy_mac
                a0 = tx
                a0 += 6
                addr @a1, my_mac
                invoke copy_mac
                t0 = 0x08
                mem8[tx + 12] = t0
                t0 = 0x00
                mem8[tx + 13] = t0

                // IPv4 header [14..34): ver/ihl=0x45, tot_len=28+plen, ttl=64, proto, src=10.0.2.2, dst=10.0.2.1
                t0 = 0x45
                mem8[tx + 14] = t0
                t0 = 28
                t0 += plen
                mem8[tx + 17] = t0
                t0 = 64
                mem8[tx + 22] = t0
                mem8[tx + 23] = proto
                movi @t0, IP_GUEST_B_LE
                mem32[tx + 26] = t0:32
                movi @t0, IP_GUEST_A_LE
                mem32[tx + 30] = t0:32

                // L4 ports [34..42): sport=9000 (0x2328), dport=9001 (0x2329)
                t0 = 0x23
                mem8[tx + 34] = t0
                t0 = 0x28
                mem8[tx + 35] = t0
                t0 = 0x23
                mem8[tx + 36] = t0
                t0 = 0x29
                mem8[tx + 37] = t0
                t0 = 8
                t0 += plen
                mem8[tx + 39] = t0

                // Payload [42..42+plen)
                a0 := tx
                a0 += 42
                a1 := pay
                a2 := plen
                invoke mem.copy
                r0 = 42
                r0 += plen
            end
            ret
        end

    // =========================================================================
    // Role 0 Production Network Service Helpers
    // =========================================================================

    // sock_ptr(arg0=idx) -> ret0=&tcp_socks[idx]
    align 4
    sock_ptr:
        do
            let idx @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            t0 := idx
            movi @t1, tcp.TcpSock.SIZE
            t0 *= t1
            addr @r0, tcp_socks
            r0 += t0
            ret
        end

    // retx_ptr(arg0=idx) -> ret0=&retx_bufs[idx]
    align 4
    retx_ptr:
        do
            let idx @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            t0 := idx
            movi @t1, RETX_BUF_STRIDE
            t0 *= t1
            addr @r0, retx_bufs
            r0 += t0
            ret
        end

    // udp_slot_ptr(arg0=idx) -> ret0=&udp_slots[idx]
    align 4
    udp_slot_ptr:
        do
            let idx @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            t0 := idx
            movi @t1, UdpSlot.SIZE
            t0 *= t1
            addr @r0, udp_slots
            r0 += t0
            ret
        end

    // udp_pay_ptr(arg0=idx) -> ret0=&udp_pay_bufs[idx]
    align 4
    udp_pay_ptr:
        do
            let idx @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            t0 := idx
            movi @t1, UDP_PAY_STRIDE
            t0 *= t1
            addr @r0, udp_pay_bufs
            r0 += t0
            ret
        end

    // cli_handle(arg0=cli_idx) -> ret0=H_NETD_CTL0 or H_NETD_CTL1
    align 4
    cli_handle:
        do
            let cli @ abi.arg0, r0 @ abi.ret0
            if cli == 0 then
                movi @r0, pcon.H_NETD_CTL0
            else
                movi @r0, pcon.H_NETD_CTL1
            end
            ret
        end

    // next_ip_id() -> ret0=u16
    align 4
    next_ip_id:
        do
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            addr @t0, ip_id_ctr
            t1:32 = mem32[t0]
            t1 += 1
            mem32[t0] = t1:32
            r0 = t1
            movi @t0, 0xffff
            r0 &= t0
            ret
        end

    // next_ephem_port() -> ret0=u16 (49152..65000)
    align 4
    next_ephem_port:
        do
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            addr @t0, ephem_port
            r0:32 = mem32[t0]
            r0 += 1
            movi @t1, 65000
            if r0 >=u t1 then
                movi @r0, 49152
            end
            mem32[t0] = r0:32
            ret
        end

    // arm_tick_if_needed() — arms 50 ms Port timer (KEY_TICK) if not already armed
    align 4
    arm_tick_if_needed:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @t0, timer_armed
                t1:32 = mem32[t0]
                if t1:32 == 0 then
                    t1 = 1
                    mem32[t0] = t1:32
                    a0 = sc.SYS_CLOCK_MONOTONIC
                    invoke usys.u_syscall5
                    movi @t0, TICK_NS
                    a2 = r0
                    a2 += t0
                    a0 = sc.SYS_PORT_TIMER
                    addr @t0, port_h
                    a1 = mem64[t0]
                    movi @a3, KEY_TICK
                    a4 = 0
                    invoke usys.u_syscall5
                end
            end
            ret
        end

    // ctl_send_resp(arg0=cli, arg1=op, arg2=req_id, arg3=status_i32, arg4=aux0_u64, arg5=move_handle_or_0)
    align 4
    ctl_send_resp:
        do
            let cli @ abi.s0, op_v @ abi.s1, rid_v @ abi.s2, st_v @ abi.s3, aux_v @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(mh_s: u64), align 16
                cli = a0
                op_v = a1
                rid_v = a2
                st_v = a3
                aux_v = a4
                mem64[stack + frame.mh_s] = a5

                addr @t0, cli_active
                t1 = mem8[t0 + cli]
                if t1 == 0 then
                    t0 = mem64[stack + frame.mh_s]
                    if t0 ~= 0 then
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 := t0
                        invoke usys.u_syscall5
                    end
                    goto .resp_done
                end

                addr @t0, ctl_tx_buf
                movi @t1, pnet.NETD_PROTO_MAGIC
                mem32[t0 + pnet.NetRespHdr.magic] = t1:32
                t1 = pnet.NETD_PROTO_VERSION
                mem16[t0 + pnet.NetRespHdr.version] = t1
                mem16[t0 + pnet.NetRespHdr.op] = op_v
                mem32[t0 + pnet.NetRespHdr.req_id] = rid_v:32
                mem32[t0 + pnet.NetRespHdr.status] = st_v:32
                mem64[t0 + pnet.NetRespHdr.aux0] = aux_v

                addr @a2, chan_desc
                mem64[a2 + ipc.ChanMsgDesc.bytes_ptr] = t0
                t1 = pnet.NetRespHdr.SIZE
                mem32[a2 + ipc.ChanMsgDesc.bytes_len] = t1:32
                t1 = 0
                mem32[a2 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[a2 + ipc.ChanMsgDesc.pad] = t1:32

                t0 = mem64[stack + frame.mh_s]
                if t0 ~= 0 then
                    addr @a3, grant_one
                    mem64[a3 + st.HandleGrant.src_handle] = t0
                    mem32[a3 + st.HandleGrant.dst_slot] = t1:32
                    movi @t1, typ.RIGHT_ALL
                    mem32[a3 + st.HandleGrant.rights_mask] = t1:32
                    t1 = st.GRANT_MOVE
                    mem32[a3 + st.HandleGrant.flags] = t1:32
                    t1 = 0
                    mem32[a3 + st.HandleGrant.pad] = t1:32
                    mem64[a2 + ipc.ChanMsgDesc.handles_ptr] = a3
                    t1 = 1
                    mem32[a2 + ipc.ChanMsgDesc.handles_len] = t1:32
                else
                    mem64[a2 + ipc.ChanMsgDesc.handles_ptr] = t1
                    mem32[a2 + ipc.ChanMsgDesc.handles_len] = t1:32
                end

                a0 := cli
                invoke cli_handle
                a1 := r0
                a0 = sc.SYS_CHAN_SEND
                addr @a2, chan_desc
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    t0 = mem64[stack + frame.mh_s]
                    if t0 ~= 0 then
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 := t0
                        invoke usys.u_syscall5
                    end
                end
            .resp_done:
            end
            ret
        end

    // ctl_send_status(arg0=cli, arg1=req_id) — sends 24B NetRespHdr + 16B NetStatusPayload (40 bytes)
    align 4
    ctl_send_status:
        do
            let cli @ abi.s0, rid_v @ abi.s1, idx @ abi.s2, act_cnt @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                cli = a0
                rid_v = a1
                addr @t0, cli_active
                t1 = mem8[t0 + cli]
                if t1 == 0 then
                    goto .st_done
                end

                // Count active TCP sockets
                act_cnt = 0
                idx = 0
                while idx <u tcp.TCP_MAX_SOCKS do
                    a0 := idx
                    invoke sock_ptr
                    t0:32 = mem32[r0 + tcp.TcpSock.state]
                    if t0:32 ~= tcp.TcpState__Closed then
                        act_cnt += 1
                    end
                    idx += 1
                end

                // Fill 24B NetRespHdr
                addr @t0, ctl_tx_buf
                movi @t1, pnet.NETD_PROTO_MAGIC
                mem32[t0 + pnet.NetRespHdr.magic] = t1:32
                t1 = pnet.NETD_PROTO_VERSION
                mem16[t0 + pnet.NetRespHdr.version] = t1
                t1 = pnet.NETD_OP_STATUS
                mem16[t0 + pnet.NetRespHdr.op] = t1
                mem32[t0 + pnet.NetRespHdr.req_id] = rid_v:32
                t1 = err.OK
                mem32[t0 + pnet.NetRespHdr.status] = t1:32
                t1 = 0
                mem64[t0 + pnet.NetRespHdr.aux0] = t1

                // Fill 16B NetStatusPayload immediately after NetRespHdr
                a0 = t0
                a0 += pnet.NetRespHdr.SIZE
                addr @a1, my_mac
                invoke copy_mac
                addr @t0, ctl_tx_buf
                t0 += pnet.NetRespHdr.SIZE
                t1 = 1
                mem8[t0 + pnet.NetStatusPayload.link_up] = t1
                mem8[t0 + pnet.NetStatusPayload.active_tcp] = act_cnt
                movi @t1, tcp.GUEST_IP_NBO
                mem32[t0 + pnet.NetStatusPayload.local_ip] = t1:32
                movi @t1, tcp.GATEWAY_IP_NBO
                mem32[t0 + pnet.NetStatusPayload.gw_ip] = t1:32

                addr @a2, chan_desc
                addr @t0, ctl_tx_buf
                mem64[a2 + ipc.ChanMsgDesc.bytes_ptr] = t0
                t1 = pnet.NetRespHdr.SIZE + pnet.NetStatusPayload.SIZE
                mem32[a2 + ipc.ChanMsgDesc.bytes_len] = t1:32
                t1 = 0
                mem64[a2 + ipc.ChanMsgDesc.handles_ptr] = t1
                mem32[a2 + ipc.ChanMsgDesc.handles_len] = t1:32
                mem32[a2 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[a2 + ipc.ChanMsgDesc.pad] = t1:32

                a0 := cli
                invoke cli_handle
                a1 := r0
                a0 = sc.SYS_CHAN_SEND
                addr @a2, chan_desc
                invoke usys.u_syscall5
            .st_done:
            end
            ret
        end

    // sock_send_seg(arg0=sock_ptr, arg1=seq, arg2=flags, arg3=pay_ptr, arg4=pay_len)
    align 4
    sock_send_seg:
        do
            let sk @ abi.s0, seq_v @ abi.s1, flg_v @ abi.s2, pay_p @ abi.s3, pay_n @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                sk = a0
                seq_v = a1
                flg_v = a2
                pay_p = a3
                pay_n = a4

                invoke next_ip_id
                addr @t0, tcp_bargs
                mem16[t0 + tcp.TcpBuildArgs.ip_id] = r0

                addr @t1, my_mac
                mem64[t0 + tcp.TcpBuildArgs.my_mac] = t1
                t1 = sk
                t1 += tcp.TcpSock.peer_mac
                mem64[t0 + tcp.TcpBuildArgs.dst_mac] = t1
                mem64[t0 + tcp.TcpBuildArgs.payload] = pay_p
                movi @t1, tcp.GUEST_IP_NBO
                mem32[t0 + tcp.TcpBuildArgs.my_ip] = t1:32
                t1:32 = mem32[sk + tcp.TcpSock.remote_ip]
                mem32[t0 + tcp.TcpBuildArgs.dst_ip] = t1:32
                mem32[t0 + tcp.TcpBuildArgs.seq] = seq_v:32
                t1:32 = mem32[sk + tcp.TcpSock.rcv_nxt]
                mem32[t0 + tcp.TcpBuildArgs.ack] = t1:32
                mem32[t0 + tcp.TcpBuildArgs.plen] = pay_n:32
                t1 = mem16[sk + tcp.TcpSock.local_port]
                mem16[t0 + tcp.TcpBuildArgs.sport] = t1
                t1 = mem16[sk + tcp.TcpSock.remote_port]
                mem16[t0 + tcp.TcpBuildArgs.dport] = t1
                t1:32 = mem32[sk + tcp.TcpSock.rcv_wnd]
                mem16[t0 + tcp.TcpBuildArgs.wnd] = t1
                mem8[t0 + tcp.TcpBuildArgs.flags] = flg_v

                addr @t1, pkt_va
                a0 = mem64[t1]
                movi @t1, 4096
                a0 += t1
                addr @a1, tcp_bargs
                invoke tcp.tcp_build_frame
                a0 := r0
                invoke send_tx
            end
            ret
        end

    // sock_abort_rst(arg0=sock_ptr) — sends TCP RST|ACK (if peer MAC known), aborts & closes handles, frees slot!
    align 4
    sock_abort_rst:
        do
            let sk @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                sk = a0
                t0 = mem8[sk + tcp.TcpSock.mac_valid]
                if t0 ~= 0 then
                    a0 := sk
                    a1:32 = mem32[sk + tcp.TcpSock.snd_nxt]
                    a2 = tcp.TCP_RST | tcp.TCP_ACK
                    a3 = 0
                    a4 = 0
                    invoke sock_send_seg
                end
                t1 = mem64[sk + tcp.TcpSock.client_h]
                if t1 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := t1
                    invoke usys.u_syscall5
                    t1 = 0
                    mem64[sk + tcp.TcpSock.client_h] = t1
                end
                t1 = mem64[sk + tcp.TcpSock.stream_h]
                if t1 ~= 0 then
                    a0 = sc.SYS_STREAM_HALF_CLOSE
                    a1 := t1
                    a2 = ipc.STREAM_ABORT
                    invoke usys.u_syscall5
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 = mem64[sk + tcp.TcpSock.stream_h]
                    invoke usys.u_syscall5
                    t1 = 0
                    mem64[sk + tcp.TcpSock.stream_h] = t1
                end
                t1 = tcp.TcpState__Closed
                mem32[sk + tcp.TcpSock.state] = t1:32
                t1 = 0
                mem64[sk + tcp.TcpSock.deadline_ns] = t1
                mem8[sk + tcp.TcpSock.rx_stalled] = t1
                mem8[sk + tcp.TcpSock.mac_valid] = t1
            end
            ret
        end

    // cli_on_peer_closed(arg0=cli_idx) — sends RST for all sockets owned by cli, clears UDP op, closes ctl handle
    align 4
    cli_on_peer_closed:
        do
            let cli @ abi.s0, idx @ abi.s1, sk @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                cli = a0
                addr @t0, cli_active
                t1 = mem8[t0 + cli]
                if t1 == 0 then
                    goto .cpc_done
                end
                t1 = 0
                mem8[t0 + cli] = t1

                idx = 0
                while idx <u tcp.TCP_MAX_SOCKS do
                    a0 := idx
                    invoke sock_ptr
                    sk := r0
                    t0:32 = mem32[sk + tcp.TcpSock.state]
                    if t0:32 ~= tcp.TcpState__Closed then
                        t1 = mem8[sk + tcp.TcpSock.owner_cli]
                        if t1 == cli then
                            a0 := sk
                            invoke sock_abort_rst
                        end
                    end
                    idx += 1
                end

                idx = 0
                while idx <u UDP_MAX_SLOTS do
                    a0 := idx
                    invoke udp_slot_ptr
                    sk := r0
                    t0 = mem8[sk + UdpSlot.op]
                    if t0 ~= 0 then
                        t1 = mem8[sk + UdpSlot.cli]
                        if t1 == cli then
                            t1 = 0
                            mem8[sk + UdpSlot.op] = t1
                            mem8[sk + UdpSlot.arp_wait] = t1
                            mem64[sk + UdpSlot.deadline_ns] = t1
                        end
                    end
                    idx += 1
                end

                a0 := cli
                invoke cli_handle
                a1 := r0
                a0 = sc.SYS_HANDLE_CLOSE
                invoke usys.u_syscall5
            .cpc_done:
            end
            ret
        end

    // sock_pump_tx(arg0=idx) — reads next chunk from ByteStream & transmits PSH|ACK, FIN|ACK (clean EOF), or RST|ACK (abort)
    align 4
    sock_pump_tx:
        do
            let idx @ abi.s0, sk @ abi.s1, rb @ abi.s2, nread @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                idx = a0
                invoke sock_ptr
                sk := r0
                t0:32 = mem32[sk + tcp.TcpSock.state]
                if t0:32 ~= tcp.TcpState__Established then
                    if t0:32 ~= tcp.TcpState__CloseWait then
                        goto .pump_done
                    end
                end
                t0:32 = mem32[sk + tcp.TcpSock.snd_una]
                t1:32 = mem32[sk + tcp.TcpSock.snd_nxt]
                if t0:32 ~= t1:32 then
                    goto .pump_done
                end
                t0:32 = mem32[sk + tcp.TcpSock.fin_sent]
                if t0:32 ~= 0 then
                    goto .pump_done
                end

                a0 := idx
                invoke retx_ptr
                rb := r0

                a0 = sc.SYS_STREAM_READ
                a1 = mem64[sk + tcp.TcpSock.stream_h]
                a2 := rb
                movi @a3, tcp.TCP_MSS
                invoke usys.u_syscall5
                if r1 == err.OK then
                    if r0 >u 0 then
                        nread := r0
                        t0:32 = mem32[sk + tcp.TcpSock.snd_nxt]
                        mem32[sk + tcp.TcpSock.retx_seq] = t0:32
                        mem32[sk + tcp.TcpSock.retx_len] = nread:32
                        t1 = tcp.TCP_PSH | tcp.TCP_ACK
                        mem32[sk + tcp.TcpSock.retx_flags] = t1:32
                        t1 = 0
                        mem32[sk + tcp.TcpSock.retx_count] = t1:32
                        t1 = t0
                        t1 += nread
                        mem32[sk + tcp.TcpSock.snd_nxt] = t1:32

                        a0 = sc.SYS_CLOCK_MONOTONIC
                        invoke usys.u_syscall5
                        movi @t0, RTO_NS
                        r0 += t0
                        mem64[sk + tcp.TcpSock.deadline_ns] = r0
                        invoke arm_tick_if_needed

                        a0 := sk
                        a1:32 = mem32[sk + tcp.TcpSock.retx_seq]
                        a2 = tcp.TCP_PSH | tcp.TCP_ACK
                        a3 := rb
                        a4 := nread
                        invoke sock_send_seg
                        goto .pump_done
                    end
                    // r0 == 0, r1 == OK -> clean EOF (peer closed cleanly or STREAM_SHUT_WR)! Send FIN|ACK
                    t1 = 1
                    mem32[sk + tcp.TcpSock.fin_sent] = t1:32
                    t1 = 0
                    mem32[sk + tcp.TcpSock.retx_len] = t1:32
                    mem32[sk + tcp.TcpSock.retx_count] = t1:32
                    t0:32 = mem32[sk + tcp.TcpSock.snd_nxt]
                    mem32[sk + tcp.TcpSock.retx_seq] = t0:32
                    t1 = tcp.TCP_FIN | tcp.TCP_ACK
                    mem32[sk + tcp.TcpSock.retx_flags] = t1:32
                    t1 = t0
                    t1 += 1
                    mem32[sk + tcp.TcpSock.snd_nxt] = t1:32
                    t1 = tcp.TcpState__FinWait
                    mem32[sk + tcp.TcpSock.state] = t1:32

                    a0 = sc.SYS_CLOCK_MONOTONIC
                    invoke usys.u_syscall5
                    movi @t0, RTO_NS
                    r0 += t0
                    mem64[sk + tcp.TcpSock.deadline_ns] = r0
                    invoke arm_tick_if_needed

                    a0 := sk
                    a1:32 = mem32[sk + tcp.TcpSock.retx_seq]
                    a2 = tcp.TCP_FIN | tcp.TCP_ACK
                    a3 = 0
                    a4 = 0
                    invoke sock_send_seg
                    goto .pump_done
                end
                t0 = err.ERR_AGAIN
                if r1 == t0 then
                    goto .pump_done
                end
                // ERR_PEER_CLOSED (STREAM_ABORT) or stream error -> send TCP RST|ACK and free slot immediately!
                a0 := sk
                invoke sock_abort_rst
            .pump_done:
            end
            ret
        end

    // udp_send_now(arg0=slot_idx) — sends pending UDP packet using tmp_mac (already resolved!)
    align 4
    udp_send_now:
        do
            let idx @ abi.s0, us @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                idx = a0
                invoke udp_slot_ptr
                us := r0

                invoke next_ip_id
                addr @t0, udp_bargs
                mem16[t0 + tcp.UdpBuildArgs.ip_id] = r0
                addr @t1, my_mac
                mem64[t0 + tcp.UdpBuildArgs.my_mac] = t1
                addr @t1, tmp_mac
                mem64[t0 + tcp.UdpBuildArgs.dst_mac] = t1

                a0 := idx
                invoke udp_pay_ptr
                addr @t0, udp_bargs
                mem64[t0 + tcp.UdpBuildArgs.payload] = r0
                movi @t1, tcp.GUEST_IP_NBO
                mem32[t0 + tcp.UdpBuildArgs.my_ip] = t1:32
                t1:32 = mem32[us + UdpSlot.dst_ip]
                mem32[t0 + tcp.UdpBuildArgs.dst_ip] = t1:32
                t1:32 = mem32[us + UdpSlot.pay_len]
                mem32[t0 + tcp.UdpBuildArgs.plen] = t1:32
                t1 = mem16[us + UdpSlot.sport]
                mem16[t0 + tcp.UdpBuildArgs.sport] = t1
                t1 = mem16[us + UdpSlot.dport]
                mem16[t0 + tcp.UdpBuildArgs.dport] = t1

                addr @t1, pkt_va
                a0 = mem64[t1]
                movi @t1, 4096
                a0 += t1
                addr @a1, udp_bargs
                invoke tcp.udp_build_frame
                a0 := r0
                invoke send_tx
            end
            ret
        end

    // udp_try_send(arg0=slot_idx) — sends UDP packet if next-hop MAC is cached, else sends ARP Request
    align 4
    udp_try_send:
        do
            let idx @ abi.s0, us @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                idx = a0
                invoke udp_slot_ptr
                us := r0

                addr @a0, arp_tbl
                a1:32 = mem32[us + UdpSlot.nh_ip]
                addr @a2, tmp_mac
                invoke tcp.arp_lookup
                if r0 ~= 0 then
                    t1 = 0
                    mem8[us + UdpSlot.arp_wait] = t1
                    a0 := idx
                    invoke udp_send_now
                else
                    t1 = 1
                    mem8[us + UdpSlot.arp_wait] = t1
                    addr @t1, pkt_va
                    a0 = mem64[t1]
                    movi @t1, 4096
                    a0 += t1
                    addr @a1, my_mac
                    movi @a2, tcp.GUEST_IP_NBO
                    a3:32 = mem32[us + UdpSlot.nh_ip]
                    invoke tcp.arp_build_request
                    a0 := r0
                    invoke send_tx
                end
            end
            ret
        end

    // on_arp_updated() — wakes any TCP_ARP_WAIT sockets & ARP-waiting UDP slots whose MAC is now cached
    align 4
    on_arp_updated:
        do
            let idx @ abi.s0, sk @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                idx = 0
                while idx <u tcp.TCP_MAX_SOCKS do
                    a0 := idx
                    invoke sock_ptr
                    sk := r0
                    t0:32 = mem32[sk + tcp.TcpSock.state]
                    if t0:32 == tcp.TcpState__ArpWait then
                        addr @a0, arp_tbl
                        a1:32 = mem32[sk + tcp.TcpSock.next_hop]
                        a2 = sk
                        a2 += tcp.TcpSock.peer_mac
                        invoke tcp.arp_lookup
                        if r0 ~= 0 then
                            t1 = 1
                            mem8[sk + tcp.TcpSock.mac_valid] = t1
                            t1 = tcp.TcpState__SynSent
                            mem32[sk + tcp.TcpSock.state] = t1:32
                            t1 = 0
                            mem32[sk + tcp.TcpSock.retx_count] = t1:32

                            a0 = sc.SYS_CLOCK_MONOTONIC
                            invoke usys.u_syscall5
                            movi @t0, RTO_NS
                            r0 += t0
                            mem64[sk + tcp.TcpSock.deadline_ns] = r0
                            invoke arm_tick_if_needed

                            a0 := sk
                            a1:32 = mem32[sk + tcp.TcpSock.retx_seq]
                            a2 = tcp.TCP_SYN
                            a3 = 0
                            a4 = 0
                            invoke sock_send_seg
                        end
                    end
                    idx += 1
                end

                idx = 0
                while idx <u UDP_MAX_SLOTS do
                    a0 := idx
                    invoke udp_slot_ptr
                    sk := r0
                    t0 = mem8[sk + UdpSlot.op]
                    if t0 ~= 0 then
                        t0 = mem8[sk + UdpSlot.arp_wait]
                        if t0 ~= 0 then
                            addr @a0, arp_tbl
                            a1:32 = mem32[sk + UdpSlot.nh_ip]
                            addr @a2, tmp_mac
                            invoke tcp.arp_lookup
                            if r0 ~= 0 then
                                t1 = 0
                                mem8[sk + UdpSlot.arp_wait] = t1
                                a0 := idx
                                invoke udp_send_now
                            end
                        end
                    end
                    idx += 1
                end
            end
            ret
        end

    // handle_ctl_msg(arg0=cli, arg1=msg_bytes) — dispatches one validated network_messages.asm v2 request in ctl_rx_buf
    align 4
    handle_ctl_msg:
        do
            let cli @ abi.s0, mlen @ abi.s1, req_op @ abi.s2, req_id @ abi.s3, idx @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(sk_s: u64, tgt_id: u64), align 16
                cli = a0
                mlen = a1

                if mlen <u pnet.NetReqHdr.SIZE then
                    a0 := cli
                    a1 = 0
                    a2 = 0
                    a3 = err.ERR_INVAL
                    a4 = 0
                    a5 = 0
                    invoke ctl_send_resp
                    goto .msg_done
                end

                addr @t0, ctl_rx_buf
                req_op = mem16[t0 + pnet.NetReqHdr.op]
                req_id:32 = mem32[t0 + pnet.NetReqHdr.req_id]

                t1:32 = mem32[t0 + pnet.NetReqHdr.magic]
                movi @a0, pnet.NETD_PROTO_MAGIC
                if t1:32 ~= a0:32 then
                    a0 := cli
                    a1 := req_op
                    a2 := req_id
                    a3 = err.ERR_INVAL
                    a4 = 0
                    a5 = 0
                    invoke ctl_send_resp
                    goto .msg_done
                end

                t1 = mem16[t0 + pnet.NetReqHdr.version]
                if t1 ~= pnet.NETD_PROTO_VERSION then
                    a0 := cli
                    a1 := req_op
                    a2 := req_id
                    a3 = err.ERR_INVAL
                    a4 = 0
                    a5 = 0
                    invoke ctl_send_resp
                    goto .msg_done
                end

                // -- OP 4: NETD_OP_STATUS -> 24B NetRespHdr + 16B NetStatusPayload --
                if req_op == pnet.NETD_OP_STATUS then
                    a0 := cli
                    a1 := req_id
                    invoke ctl_send_status
                    goto .msg_done
                end

                // -- OP 1: NETD_OP_CONNECT(ipv4_be, port) --
                if req_op == pnet.NETD_OP_CONNECT then
                    idx = 0
                    while idx <u tcp.TCP_MAX_SOCKS do
                        a0 := idx
                        invoke sock_ptr
                        mem64[stack + frame.sk_s] = r0
                        t0:32 = mem32[r0 + tcp.TcpSock.state]
                        if t0:32 == tcp.TcpState__Closed then
                            break
                        end
                        idx += 1
                    end
                    if idx >=u tcp.TCP_MAX_SOCKS then
                        a0 := cli
                        a1 := req_op
                        a2 := req_id
                        a3 = err.ERR_BUSY
                        a4 = 0
                        a5 = 0
                        invoke ctl_send_resp
                        goto .msg_done
                    end

                    // Create 64 KiB ByteStream pair
                    a0 = sc.SYS_STREAM_CREATE
                    movi @a1, H_SELF_JOB
                    movi @a2, STREAM_CAP
                    a3 = 0
                    addr @a4, stream_ends
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        a3 := r1
                        a0 := cli
                        a1 := req_op
                        a2 := req_id
                        a4 = 0
                        a5 = 0
                        invoke ctl_send_resp
                        goto .msg_done
                    end

                    // Zero TcpSock slot
                    a0 = mem64[stack + frame.sk_s]
                    a1 = tcp.TcpSock.SIZE
                    invoke tcp.zero_bytes

                    idx = mem64[stack + frame.sk_s]     // sk pointer in idx!
                    addr @t0, stream_ends
                    t1 = mem64[t0 + 0]
                    mem64[idx + tcp.TcpSock.stream_h] = t1
                    t1 = mem64[t0 + 8]
                    mem64[idx + tcp.TcpSock.client_h] = t1
                    mem8[idx + tcp.TcpSock.owner_cli] = cli
                    mem32[idx + tcp.TcpSock.req_id] = req_id:32

                    invoke next_ephem_port
                    mem16[idx + tcp.TcpSock.local_port] = r0

                    addr @t0, ctl_rx_buf
                    t1 = mem16[t0 + pnet.NetReqHdr.port]
                    mem16[idx + tcp.TcpSock.remote_port] = t1
                    a0:32 = mem32[t0 + pnet.NetReqHdr.ipv4_be]
                    mem32[idx + tcp.TcpSock.remote_ip] = a0:32
                    invoke tcp.next_hop_ip
                    mem32[idx + tcp.TcpSock.next_hop] = r0:32

                    // Assign monotonic ISN
                    addr @t0, isn_ctr
                    t1:32 = mem32[t0]
                    movi @a0, 64000
                    t1 += a0
                    mem32[t0] = t1:32
                    mem32[idx + tcp.TcpSock.snd_una] = t1:32
                    mem32[idx + tcp.TcpSock.retx_seq] = t1:32
                    t1 += 1
                    mem32[idx + tcp.TcpSock.snd_nxt] = t1:32
                    movi @t1, tcp.TCP_RCV_WND
                    mem32[idx + tcp.TcpSock.rcv_wnd] = t1:32
                    t1 = tcp.TCP_SYN
                    mem32[idx + tcp.TcpSock.retx_flags] = t1:32

                    // Set initial RTO deadline
                    a0 = sc.SYS_CLOCK_MONOTONIC
                    invoke usys.u_syscall5
                    movi @t0, RTO_NS
                    r0 += t0
                    mem64[idx + tcp.TcpSock.deadline_ns] = r0
                    invoke arm_tick_if_needed

                    // ARP lookup for next_hop
                    addr @a0, arp_tbl
                    a1:32 = mem32[idx + tcp.TcpSock.next_hop]
                    a2 = idx
                    a2 += tcp.TcpSock.peer_mac
                    invoke tcp.arp_lookup
                    if r0 ~= 0 then
                        t1 = 1
                        mem8[idx + tcp.TcpSock.mac_valid] = t1
                        t1 = tcp.TcpState__SynSent
                        mem32[idx + tcp.TcpSock.state] = t1:32
                        a0 := idx
                        a1:32 = mem32[idx + tcp.TcpSock.retx_seq]
                        a2 = tcp.TCP_SYN
                        a3 = 0
                        a4 = 0
                        invoke sock_send_seg
                    else
                        t1 = tcp.TcpState__ArpWait
                        mem32[idx + tcp.TcpSock.state] = t1:32
                        addr @t0, pkt_va
                        a0 = mem64[t0]
                        movi @t0, 4096
                        a0 += t0
                        addr @a1, my_mac
                        movi @a2, tcp.GUEST_IP_NBO
                        a3:32 = mem32[idx + tcp.TcpSock.next_hop]
                        invoke tcp.arp_build_request
                        a0 := r0
                        invoke send_tx
                    end
                    goto .msg_done
                end

                // -- OP 2: NETD_OP_DNS_A(hostname payload) --
                if req_op == pnet.NETD_OP_DNS_A then
                    if mlen <=u pnet.NetReqHdr.SIZE then
                        a0 := cli
                        a1 := req_op
                        a2 := req_id
                        a3 = err.ERR_INVAL
                        a4 = 0
                        a5 = 0
                        invoke ctl_send_resp
                        goto .msg_done
                    end
                    idx = 0
                    while idx <u UDP_MAX_SLOTS do
                        a0 := idx
                        invoke udp_slot_ptr
                        mem64[stack + frame.sk_s] = r0
                        t0 = mem8[r0 + UdpSlot.op]
                        if t0 == 0 then
                            break
                        end
                        idx += 1
                    end
                    if idx >=u UDP_MAX_SLOTS then
                        a0 := cli
                        a1 := req_op
                        a2 := req_id
                        a3 = err.ERR_BUSY
                        a4 = 0
                        a5 = 0
                        invoke ctl_send_resp
                        goto .msg_done
                    end
                    invoke next_ip_id
                    t0 = mem64[stack + frame.sk_s]
                    mem16[t0 + UdpSlot.txid] = r0
                    a0 := idx
                    invoke udp_pay_ptr
                    a0 := r0
                    movi @a1, UDP_PAY_STRIDE
                    t0 = mem64[stack + frame.sk_s]
                    a2 = mem16[t0 + UdpSlot.txid]
                    addr @a3, ctl_rx_buf
                    a3 += pnet.NetReqHdr.SIZE
                    a4 = mlen
                    a4 -= pnet.NetReqHdr.SIZE
                    invoke tcp.dns_build_query_a
                    if r0 == 0 then
                        a0 := cli
                        a1 := req_op
                        a2 := req_id
                        a3 = err.ERR_INVAL
                        a4 = 0
                        a5 = 0
                        invoke ctl_send_resp
                        goto .msg_done
                    end
                    t0 = mem64[stack + frame.sk_s]
                    mem32[t0 + UdpSlot.pay_len] = r0:32
                    invoke next_ephem_port
                    t0 = mem64[stack + frame.sk_s]
                    mem16[t0 + UdpSlot.sport] = r0
                    t1 = 53
                    mem16[t0 + UdpSlot.dport] = t1
                    movi @t1, tcp.DNS_IP_NBO
                    mem32[t0 + UdpSlot.dst_ip] = t1:32
                    a0 := t1
                    invoke tcp.next_hop_ip
                    t0 = mem64[stack + frame.sk_s]
                    mem32[t0 + UdpSlot.nh_ip] = r0:32
                    t1 = 0
                    mem32[t0 + UdpSlot.retx] = t1:32
                    mem8[t0 + UdpSlot.arp_wait] = t1
                    mem8[t0 + UdpSlot.cli] = cli
                    mem32[t0 + UdpSlot.req_id] = req_id:32
                    t1 = 1
                    mem8[t0 + UdpSlot.op] = t1

                    a0 = sc.SYS_CLOCK_MONOTONIC
                    invoke usys.u_syscall5
                    movi @t0, RTO_NS
                    r0 += t0
                    t0 = mem64[stack + frame.sk_s]
                    mem64[t0 + UdpSlot.deadline_ns] = r0
                    invoke arm_tick_if_needed
                    a0 := idx
                    invoke udp_try_send
                    goto .msg_done
                end

                // -- OP 3: NETD_OP_SNTP_TIME --
                if req_op == pnet.NETD_OP_SNTP_TIME then
                    idx = 0
                    while idx <u UDP_MAX_SLOTS do
                        a0 := idx
                        invoke udp_slot_ptr
                        mem64[stack + frame.sk_s] = r0
                        t0 = mem8[r0 + UdpSlot.op]
                        if t0 == 0 then
                            break
                        end
                        idx += 1
                    end
                    if idx >=u UDP_MAX_SLOTS then
                        a0 := cli
                        a1 := req_op
                        a2 := req_id
                        a3 = err.ERR_BUSY
                        a4 = 0
                        a5 = 0
                        invoke ctl_send_resp
                        goto .msg_done
                    end
                    a0 := idx
                    invoke udp_pay_ptr
                    a0 := r0
                    invoke tcp.sntp_build_request
                    t0 = mem64[stack + frame.sk_s]
                    mem32[t0 + UdpSlot.pay_len] = r0:32
                    invoke next_ephem_port
                    t0 = mem64[stack + frame.sk_s]
                    mem16[t0 + UdpSlot.sport] = r0

                    addr @a1, ctl_rx_buf
                    t1 = mem16[a1 + pnet.NetReqHdr.port]
                    if t1 == 0 then
                        t1 = 123
                    end
                    mem16[t0 + UdpSlot.dport] = t1
                    a0:32 = mem32[a1 + pnet.NetReqHdr.ipv4_be]
                    if a0:32 == 0 then
                        movi @a0, tcp.GATEWAY_IP_NBO
                    end
                    mem32[t0 + UdpSlot.dst_ip] = a0:32
                    invoke tcp.next_hop_ip
                    t0 = mem64[stack + frame.sk_s]
                    mem32[t0 + UdpSlot.nh_ip] = r0:32
                    t1 = 0
                    mem32[t0 + UdpSlot.retx] = t1:32
                    mem8[t0 + UdpSlot.arp_wait] = t1
                    mem8[t0 + UdpSlot.cli] = cli
                    mem32[t0 + UdpSlot.req_id] = req_id:32
                    t1 = 2
                    mem8[t0 + UdpSlot.op] = t1

                    a0 = sc.SYS_CLOCK_MONOTONIC
                    invoke usys.u_syscall5
                    movi @t0, RTO_NS
                    r0 += t0
                    t0 = mem64[stack + frame.sk_s]
                    mem64[t0 + UdpSlot.deadline_ns] = r0
                    invoke arm_tick_if_needed
                    a0 := idx
                    invoke udp_try_send
                    goto .msg_done
                end

                // -- OP 5: NETD_OP_CANCEL(arg0 = target req_id) --
                if req_op == pnet.NETD_OP_CANCEL then
                    addr @t0, ctl_rx_buf
                    t1:32 = mem32[t0 + pnet.NetReqHdr.arg0]
                    mem64[stack + frame.tgt_id] = t1

                    // 1) Check pending ARP_WAIT / SYN_SENT sockets owned by (cli, target_id)
                    idx = 0
                    while idx <u tcp.TCP_MAX_SOCKS do
                        a0 := idx
                        invoke sock_ptr
                        t0:32 = mem32[r0 + tcp.TcpSock.state]
                        if t0:32 == tcp.TcpState__SynSent then
                            goto .chk_cancel_sk
                        end
                        if t0:32 == tcp.TcpState__ArpWait then
                        .chk_cancel_sk:
                            t1 = mem8[r0 + tcp.TcpSock.owner_cli]
                            if t1 == cli then
                                t0:32 = mem32[r0 + tcp.TcpSock.req_id]
                                t1 = mem64[stack + frame.tgt_id]
                                if t0:32 == t1:32 then
                                    a0 := r0
                                    invoke sock_abort_rst
                                    a0 := cli
                                    a1 := req_op
                                    a2 := req_id
                                    a3 = err.OK
                                    a4 = 0
                                    a5 = 0
                                    invoke ctl_send_resp
                                    goto .msg_done
                                end
                            end
                        end
                        idx += 1
                    end

                    // 2) Check pending UDP ops owned by (cli, target_id)
                    idx = 0
                    while idx <u UDP_MAX_SLOTS do
                        a0 := idx
                        invoke udp_slot_ptr
                        t0 = mem8[r0 + UdpSlot.op]
                        if t0 ~= 0 then
                            t1 = mem8[r0 + UdpSlot.cli]
                            if t1 == cli then
                                t0:32 = mem32[r0 + UdpSlot.req_id]
                                t1 = mem64[stack + frame.tgt_id]
                                if t0:32 == t1:32 then
                                    t1 = 0
                                    mem8[r0 + UdpSlot.op] = t1
                                    mem8[r0 + UdpSlot.arp_wait] = t1
                                    mem64[r0 + UdpSlot.deadline_ns] = t1
                                    a0 := cli
                                    a1 := req_op
                                    a2 := req_id
                                    a3 = err.OK
                                    a4 = 0
                                    a5 = 0
                                    invoke ctl_send_resp
                                    goto .msg_done
                                end
                            end
                        end
                        idx += 1
                    end

                    a0 := cli
                    a1 := req_op
                    a2 := req_id
                    a3 = err.ERR_NOT_FOUND
                    a4 = 0
                    a5 = 0
                    invoke ctl_send_resp
                    goto .msg_done
                end

                // Unknown op
                a0 := cli
                a1 := req_op
                a2 := req_id
                a3 = err.ERR_UNSUPPORTED
                a4 = 0
                a5 = 0
                invoke ctl_send_resp
            .msg_done:
            end
            ret
        end

    // handle_ctl_event(arg0=cli, arg1=ev_sig) — handles SIG_PEER_CLOSED & drains ALL queued messages until ERR_AGAIN!
    align 4
    handle_ctl_event:
        do
            let cli @ abi.s0, ev_sig @ abi.s1, mbytes @ abi.s2, mhcnt @ abi.s3, hi @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                cli = a0
                ev_sig = a1

                addr @t0, cli_active
                t1 = mem8[t0 + cli]
                if t1 == 0 then
                    goto .ev_done
                end

                t0 = ev_sig
                t0 &= ipc.SIG_PEER_CLOSED
                if t0 ~= 0 then
                    a0 := cli
                    invoke cli_on_peer_closed
                    goto .ev_done
                end

            .drain_loop:
                addr @t0, cli_active
                t1 = mem8[t0 + cli]
                if t1 == 0 then
                    goto .ev_done
                end

                addr @a2, chan_desc
                addr @t0, ctl_rx_buf
                mem64[a2 + ipc.ChanMsgDesc.bytes_ptr] = t0
                addr @t0, ctl_rx_hnd
                mem64[a2 + ipc.ChanMsgDesc.handles_ptr] = t0
                movi @t1, 4096
                mem32[a2 + ipc.ChanMsgDesc.bytes_len] = t1:32
                t1 = 8
                mem32[a2 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[a2 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[a2 + ipc.ChanMsgDesc.pad] = t1:32

                a0 := cli
                invoke cli_handle
                a1 := r0
                a0 = sc.SYS_CHAN_RECV
                addr @a2, chan_desc
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    t0 = err.ERR_PEER_CLOSED
                    if r1 == t0 then
                        a0 := cli
                        invoke cli_on_peer_closed
                    end
                    goto .ev_done
                end

                // Unpack bytes_len (low 32) and handles_count (high 32)
                mbytes := r0
                movi @t0, 0xffffffff
                mbytes &= t0
                mhcnt := r0
                mhcnt >>= 32

                // Close any unexpected handles received on control channel!
                hi = 0
                while hi <u mhcnt do
                    addr @t0, ctl_rx_hnd
                    a1 = mem64[t0 + hi * 8]
                    if a1 ~= 0 then
                        a0 = sc.SYS_HANDLE_CLOSE
                        invoke usys.u_syscall5
                    end
                    hi += 1
                end

                a0 := cli
                a1 := mbytes
                invoke handle_ctl_msg
                goto .drain_loop
            .ev_done:
            end
            ret
        end

    // role0_service() — Production Multi-Client IPv4 + ARP + TCP + UDP (DNS/SNTP) Daemon!
    align 4
    role0_service:
        do
            let rx @ abi.s0, tx @ abi.s1, idx @ abi.s2, sk @ abi.s3, acts @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(pay_len: u64, written: u64, got_fin: u64, tmp_v: u64), align 16
                addr @t0, pkt_va
                rx = mem64[t0]
                tx = rx
                movi @t0, 4096
                tx += t0

                // Init counters (mix clock into ISN)
                addr @t0, ip_id_ctr
                t1 = 1
                mem32[t0] = t1:32
                addr @t0, ephem_port
                movi @t1, 49152
                mem32[t0] = t1:32
                a0 = sc.SYS_CLOCK_MONOTONIC
                invoke usys.u_syscall5
                addr @t0, isn_ctr
                movi @t1, 0x12345678
                r0 += t1
                mem32[t0] = r0:32

                // Bind H_NETD_CTL0 (Slot 4 -> KEY_CTL0) and optionally H_NETD_CTL1 (Slot 5 -> KEY_CTL1)
                a0 = sc.SYS_PORT_BIND
                addr @t0, port_h
                a1 = mem64[t0]
                movi @a2, pcon.H_NETD_CTL0
                a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                movi @a4, KEY_CTL0
                a5 = 0
                invoke usys.u_syscall5
                addr @t0, cli_active
                if r1 == err.OK then
                    t1 = 1
                else
                    t1 = 0
                end
                mem8[t0 + 0] = t1

                a0 = sc.SYS_PORT_BIND
                addr @t0, port_h
                a1 = mem64[t0]
                movi @a2, pcon.H_NETD_CTL1
                a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                movi @a4, KEY_CTL1
                a5 = 0
                invoke usys.u_syscall5
                addr @t0, cli_active
                if r1 == err.OK then
                    t1 = 1
                else
                    t1 = 0
                end
                mem8[t0 + 1] = t1

                // Post 7 concurrent RX descriptors (slots 0..6) so back-to-back TCP bursts never drop!
                idx = 0
                while idx <u 7 do
                    a0 := idx
                    invoke post_rx_slot
                    idx += 1
                end

            .r0_loop:
                a0 = sc.SYS_PORT_WAIT
                addr @t0, port_h
                a1 = mem64[t0]
                addr @a2, ev_buf
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5

                addr @t0, ev_buf
                t1 = mem64[t0 + ipc.PortEvent.user_key]

                // ---- Event 1: VirtIO-Net RX completion (KEY_RX..KEY_RX+6 == 100..106) ----
                if t1 >=u KEY_RX then
                    if t1 <u (KEY_RX + 7) then
                        idx := t1
                        idx -= KEY_RX
                        acts = mem64[t0 + ipc.PortEvent.result0]    // rx_len
                        movi @t0, 2048
                        if acts >u t0 then
                            acts := t0
                        end
                        addr @t0, pkt_va
                        a0 = mem64[t0]
                        if idx ~= 0 then
                            t0 := idx
                            t0 += 1
                            t0 <<= 12
                            a0 += t0
                        end
                        addr @rx, rx_copy_buf
                        a1 = 0
                        while a1 <u acts do
                            t1 = mem8[a0 + a1]
                            mem8[rx + a1] = t1
                            a1 += 1
                        end
                        // Repost this exact DMA RX slot IMMEDIATELY before any TX!
                        a0 := idx
                        invoke post_rx_slot
                        if acts >=u 14 then
                        t0 = mem8[rx + 12]
                        t1 = mem8[rx + 13]
                        if t0 == 0x08 then
                            if t1 == 0x06 then
                                // ARP frame!
                                addr @a0, arp_tbl
                                a1 := rx
                                a2 := acts
                                a3 := tx
                                addr @a4, my_mac
                                movi @a5, tcp.GUEST_IP_NBO
                                invoke tcp.arp_handle_rx
                                if r0 >u 0 then
                                    a0 := r0
                                    invoke send_tx
                                end
                                invoke on_arp_updated
                            elseif t1 == 0x00 then
                                // IPv4 frame! Check protocol at rx[23]
                                if acts >=u 34 then
                                    t0 = mem8[rx + 23]
                                    if t0 == tcp.IpProto__Tcp then
                                        a0 := rx
                                        a1 := acts
                                        movi @a2, tcp.GUEST_IP_NBO
                                        addr @a3, tcp_parsed
                                        invoke tcp.tcp_parse_frame
                                        if r0 ~= 0 then
                                            // Find matching TcpSock
                                            idx = 0
                                            while idx <u tcp.TCP_MAX_SOCKS do
                                                a0 := idx
                                                invoke sock_ptr
                                                sk := r0
                                                t0:32 = mem32[sk + tcp.TcpSock.state]
                                                if t0:32 ~= tcp.TcpState__Closed then
                                                    addr @t0, tcp_parsed
                                                    t1 = mem16[t0 + tcp.TcpParsed.dport]
                                                    a0 = mem16[sk + tcp.TcpSock.local_port]
                                                    if t1 == a0 then
                                                        t1:32 = mem32[t0 + tcp.TcpParsed.src_ip]
                                                        a0:32 = mem32[sk + tcp.TcpSock.remote_ip]
                                                        if t1:32 == a0:32 then
                                                            t1 = mem16[t0 + tcp.TcpParsed.sport]
                                                            a0 = mem16[sk + tcp.TcpSock.remote_port]
                                                            if t1 == a0 then
                                                                a0 := sk
                                                                addr @a1, tcp_parsed
                                                                invoke tcp.tcp_sock_on_rx
                                                                acts := r0

                                                                // 1) Exact RX backpressure: write to ByteStream THEN commit exact written bytes + deferred FIN!
                                                                t0 = acts
                                                                t1 = tcp.ACT_DELIVER_DATA | tcp.ACT_PEER_FIN
                                                                t0 &= t1
                                                                if t0 ~= 0 then
                                                                    t0 = acts
                                                                    t0 &= tcp.ACT_PEER_FIN
                                                                    if t0 ~= 0 then
                                                                        acts -= t0
                                                                        t1 = 1
                                                                    else
                                                                        t1 = 0
                                                                    end
                                                                    mem64[stack + frame.got_fin] = t1
                                                                    t0 = 0
                                                                    mem64[stack + frame.pay_len] = t0
                                                                    mem64[stack + frame.written] = t0

                                                                    t0 = acts
                                                                    t0 &= tcp.ACT_DELIVER_DATA
                                                                    if t0 ~= 0 then
                                                                        addr @t0, tcp_parsed
                                                                        a3:32 = mem32[t0 + tcp.TcpParsed.pay_len]
                                                                        mem64[stack + frame.pay_len] = a3
                                                                        a2:32 = mem32[t0 + tcp.TcpParsed.pay_off]
                                                                        a2 += rx
                                                                        a0 = sc.SYS_STREAM_WRITE
                                                                        a1 = mem64[sk + tcp.TcpSock.stream_h]
                                                                        invoke usys.u_syscall5
                                                                        if r1 == err.OK then
                                                                            mem64[stack + frame.written] = r0
                                                                        else
                                                                            t0 = err.ERR_AGAIN
                                                                            if r1 == t0 then
                                                                                t1 = 0
                                                                                mem64[stack + frame.written] = t1
                                                                            else
                                                                                // Local stream closed/aborted -> send TCP RST & free slot!
                                                                                a0 := sk
                                                                                invoke sock_abort_rst
                                                                                break
                                                                            end
                                                                        end
                                                                    end

                                                                    a0 := sk
                                                                    a1 = mem64[stack + frame.pay_len]
                                                                    a2 = mem64[stack + frame.written]
                                                                    a3 = mem64[stack + frame.got_fin]
                                                                    invoke tcp.tcp_sock_commit_rx
                                                                    acts |= r0
                                                                end

                                                                // 2) Committed Peer FIN -> STREAM_SHUT_WR
                                                                t0 = acts
                                                                t0 &= tcp.ACT_PEER_FIN
                                                                if t0 ~= 0 then
                                                                    a0 = sc.SYS_STREAM_HALF_CLOSE
                                                                    a1 = mem64[sk + tcp.TcpSock.stream_h]
                                                                    a2 = ipc.STREAM_SHUT_WR
                                                                    invoke usys.u_syscall5
                                                                end

                                                                // 3) Send ACK (uses updated rcv_nxt & rcv_wnd from tcp_sock_commit_rx!)
                                                                t0 = acts
                                                                t0 &= tcp.ACT_SEND_ACK
                                                                if t0 ~= 0 then
                                                                    a0 := sk
                                                                    a1:32 = mem32[sk + tcp.TcpSock.snd_nxt]
                                                                    a2 = tcp.TCP_ACK
                                                                    a3 = 0
                                                                    a4 = 0
                                                                    invoke sock_send_seg
                                                                end

                                                                // 4) Connected (SYN-ACK accepted)! Bind stream_h (incl. SIG_WRITABLE) & reply GRANT_MOVE client_h!
                                                                t0 = acts
                                                                t0 &= tcp.ACT_CONNECTED
                                                                if t0 ~= 0 then
                                                                    a0 = sc.SYS_PORT_BIND
                                                                    addr @t0, port_h
                                                                    a1 = mem64[t0]
                                                                    a2 = mem64[sk + tcp.TcpSock.stream_h]
                                                                    a3 = ipc.SIG_READABLE | ipc.SIG_WRITABLE | ipc.SIG_PEER_CLOSED
                                                                    movi @a4, KEY_SOCK_BASE
                                                                    a4 += idx
                                                                    a5 = 0
                                                                    invoke usys.u_syscall5

                                                                    a5 = mem64[sk + tcp.TcpSock.client_h]
                                                                    t1 = 0
                                                                    mem64[sk + tcp.TcpSock.client_h] = t1
                                                                    a0 = mem8[sk + tcp.TcpSock.owner_cli]
                                                                    a1 = pnet.NETD_OP_CONNECT
                                                                    a2:32 = mem32[sk + tcp.TcpSock.req_id]
                                                                    a3 = err.OK
                                                                    a4 := idx
                                                                    invoke ctl_send_resp
                                                                end

                                                                // 5) Peer RST
                                                                t0 = acts
                                                                t0 &= tcp.ACT_PEER_RST
                                                                if t0 ~= 0 then
                                                                    t1 = mem64[sk + tcp.TcpSock.client_h]
                                                                    if t1 ~= 0 then
                                                                        a0 = sc.SYS_HANDLE_CLOSE
                                                                        a1 := t1
                                                                        invoke usys.u_syscall5
                                                                        t1 = 0
                                                                        mem64[sk + tcp.TcpSock.client_h] = t1
                                                                        a0 = mem8[sk + tcp.TcpSock.owner_cli]
                                                                        a1 = pnet.NETD_OP_CONNECT
                                                                        a2:32 = mem32[sk + tcp.TcpSock.req_id]
                                                                        a3 = err.ERR_PEER_CLOSED
                                                                        a4 = 0
                                                                        a5 = 0
                                                                        invoke ctl_send_resp
                                                                    else
                                                                        t1 = mem64[sk + tcp.TcpSock.stream_h]
                                                                        if t1 ~= 0 then
                                                                            a0 = sc.SYS_STREAM_HALF_CLOSE
                                                                            a1 := t1
                                                                            a2 = ipc.STREAM_ABORT
                                                                            invoke usys.u_syscall5
                                                                        end
                                                                    end
                                                                end

                                                                // 6) Socket closed -> close stream_h
                                                                t0 = acts
                                                                t0 &= tcp.ACT_SOCK_CLOSED
                                                                if t0 ~= 0 then
                                                                    t1 = mem64[sk + tcp.TcpSock.stream_h]
                                                                    if t1 ~= 0 then
                                                                        a0 = sc.SYS_HANDLE_CLOSE
                                                                        a1 := t1
                                                                        invoke usys.u_syscall5
                                                                        t1 = 0
                                                                        mem64[sk + tcp.TcpSock.stream_h] = t1
                                                                    end
                                                                    t1 = 0
                                                                    mem8[sk + tcp.TcpSock.rx_stalled] = t1
                                                                end

                                                                // 7) TX freed -> pump next chunk from ByteStream!
                                                                t0 = acts
                                                                t0 &= tcp.ACT_TX_FREED
                                                                if t0 ~= 0 then
                                                                    a0 := idx
                                                                    invoke sock_pump_tx
                                                                end
                                                                break
                                                            end
                                                        end
                                                    end
                                                end
                                                idx += 1
                                            end
                                        end
                                    elseif t0 == tcp.IpProto__Udp then
                                        a0 := rx
                                        a1 := acts
                                        movi @a2, tcp.GUEST_IP_NBO
                                        addr @a3, udp_parsed
                                        invoke tcp.udp_parse_frame
                                        if r0 ~= 0 then
                                            idx = 0
                                            while idx <u UDP_MAX_SLOTS do
                                                a0 := idx
                                                invoke udp_slot_ptr
                                                sk := r0
                                                t1 = mem8[sk + UdpSlot.op]
                                                if t1 ~= 0 then
                                                    addr @t0, udp_parsed
                                                    a0 = mem16[t0 + tcp.UdpParsed.dport]
                                                    a1 = mem16[sk + UdpSlot.sport]
                                                    if a0 == a1 then
                                                        if t1 == 1 then
                                                            // DNS A-record response!
                                                            a0:32 = mem32[t0 + tcp.UdpParsed.pay_off]
                                                            a0 += rx
                                                            a1:32 = mem32[t0 + tcp.UdpParsed.pay_len]
                                                            a2 = mem16[sk + UdpSlot.txid]
                                                            invoke tcp.dns_parse_response_a
                                                            if r0 ~= 0 then
                                                                mem64[stack + frame.tmp_v] = r0
                                                                t1 = 0
                                                                mem8[sk + UdpSlot.op] = t1
                                                                mem8[sk + UdpSlot.arp_wait] = t1
                                                                mem64[sk + UdpSlot.deadline_ns] = t1
                                                                a0 = mem8[sk + UdpSlot.cli]
                                                                a1 = pnet.NETD_OP_DNS_A
                                                                a2:32 = mem32[sk + UdpSlot.req_id]
                                                                a3 = err.OK
                                                                a4 = mem64[stack + frame.tmp_v]
                                                                a5 = 0
                                                                invoke ctl_send_resp
                                                                break
                                                            end
                                                        elseif t1 == 2 then
                                                            // SNTP v4 response!
                                                            a0:32 = mem32[t0 + tcp.UdpParsed.pay_off]
                                                            a0 += rx
                                                            a1:32 = mem32[t0 + tcp.UdpParsed.pay_len]
                                                            invoke tcp.sntp_parse_response
                                                            if r0 ~= 0 then
                                                                mem64[stack + frame.tmp_v] = r0
                                                                t1 = 0
                                                                mem8[sk + UdpSlot.op] = t1
                                                                mem8[sk + UdpSlot.arp_wait] = t1
                                                                mem64[sk + UdpSlot.deadline_ns] = t1
                                                                a0 = mem8[sk + UdpSlot.cli]
                                                                a1 = pnet.NETD_OP_SNTP_TIME
                                                                a2:32 = mem32[sk + UdpSlot.req_id]
                                                                a3 = err.OK
                                                                a4 = mem64[stack + frame.tmp_v]
                                                                a5 = 0
                                                                invoke ctl_send_resp
                                                                break
                                                            end
                                                        end
                                                    end
                                                end
                                                idx += 1
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end
                    goto .r0_loop
                    end
                end

                // ---- Event 2: Control Channels H_NETD_CTL0 (KEY_CTL0 == 400) & H_NETD_CTL1 (KEY_CTL1 == 401) ----
                movi @t0, KEY_CTL0
                if t1 == t0 then
                    addr @t0, ev_buf
                    a1 = mem64[t0 + ipc.PortEvent.result0]
                    a0 = 0
                    invoke handle_ctl_event
                    goto .r0_loop
                end
                movi @t0, KEY_CTL1
                if t1 == t0 then
                    addr @t0, ev_buf
                    a1 = mem64[t0 + ipc.PortEvent.result0]
                    a0 = 1
                    invoke handle_ctl_event
                    goto .r0_loop
                end

                // ---- Event 3: Socket ByteStream readable / writable / peer closed (KEY_SOCK_BASE..KEY_SOCK_BASE+TCP_MAX_SOCKS-1) ----
                movi @t0, KEY_SOCK_BASE
                if t1 >=u t0 then
                    idx = t1
                    idx -= t0
                    if idx <u tcp.TCP_MAX_SOCKS then
                        addr @t0, ev_buf
                        acts = mem64[t0 + ipc.PortEvent.result0]
                        a0 := idx
                        invoke sock_ptr
                        sk := r0
                        t0:32 = mem32[sk + tcp.TcpSock.state]
                        if t0:32 ~= tcp.TcpState__Closed then
                            // 1) Window update when stalled ByteStream becomes writable!
                            t0 = acts
                            t0 &= ipc.SIG_WRITABLE
                            if t0 ~= 0 then
                                t0 = mem8[sk + tcp.TcpSock.rx_stalled]
                                if t0 ~= 0 then
                                    t1 = 0
                                    mem8[sk + tcp.TcpSock.rx_stalled] = t1
                                    movi @t1, tcp.TCP_RCV_WND
                                    mem32[sk + tcp.TcpSock.rcv_wnd] = t1:32
                                    a0 := sk
                                    a1:32 = mem32[sk + tcp.TcpSock.snd_nxt]
                                    a2 = tcp.TCP_ACK
                                    a3 = 0
                                    a4 = 0
                                    invoke sock_send_seg
                                end
                            end
                            // 2) Pump TX on SIG_READABLE or SIG_PEER_CLOSED!
                            t0 = acts
                            t1 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                            t0 &= t1
                            if t0 ~= 0 then
                                a0 := idx
                                invoke sock_pump_tx
                            end
                        end
                    end
                    goto .r0_loop
                end

                // ---- Event 4: 50 ms RTO / ARP Tick Timer (KEY_TICK == 500) ----
                movi @t0, KEY_TICK
                if t1 == t0 then
                    addr @t0, timer_armed
                    t1 = 0
                    mem32[t0] = t1:32

                    a0 = sc.SYS_CLOCK_MONOTONIC
                    invoke usys.u_syscall5
                    acts := r0                                  // now_ns

                    // Check all TCP_MAX_SOCKS TCP sockets for RTO expiry
                    idx = 0
                    while idx <u tcp.TCP_MAX_SOCKS do
                        a0 := idx
                        invoke sock_ptr
                        sk := r0
                        t0:32 = mem32[sk + tcp.TcpSock.state]
                        if t0:32 ~= tcp.TcpState__Closed then
                            t1 = mem64[sk + tcp.TcpSock.deadline_ns]
                            if t1 ~= 0 then
                                if acts >=u t1 then
                                    t0:32 = mem32[sk + tcp.TcpSock.retx_count]
                                    t0 += 1
                                    mem32[sk + tcp.TcpSock.retx_count] = t0:32
                                    if t0:32 >u tcp.TCP_RETX_MAX then
                                        // Max retries exceeded -> timeout!
                                        t1 = tcp.TcpState__Closed
                                        mem32[sk + tcp.TcpSock.state] = t1:32
                                        t1 = 0
                                        mem64[sk + tcp.TcpSock.deadline_ns] = t1
                                        mem8[sk + tcp.TcpSock.rx_stalled] = t1
                                        t1 = mem64[sk + tcp.TcpSock.client_h]
                                        if t1 ~= 0 then
                                            a0 = sc.SYS_HANDLE_CLOSE
                                            a1 := t1
                                            invoke usys.u_syscall5
                                            t1 = 0
                                            mem64[sk + tcp.TcpSock.client_h] = t1
                                            a0 = mem8[sk + tcp.TcpSock.owner_cli]
                                            a1 = pnet.NETD_OP_CONNECT
                                            a2:32 = mem32[sk + tcp.TcpSock.req_id]
                                            a3 = err.ERR_TIMED_OUT
                                            a4 = 0
                                            a5 = 0
                                            invoke ctl_send_resp
                                        else
                                            t1 = mem64[sk + tcp.TcpSock.stream_h]
                                            if t1 ~= 0 then
                                                a0 = sc.SYS_STREAM_HALF_CLOSE
                                                a1 := t1
                                                a2 = ipc.STREAM_ABORT
                                                invoke usys.u_syscall5
                                            end
                                        end
                                        t1 = mem64[sk + tcp.TcpSock.stream_h]
                                        if t1 ~= 0 then
                                            a0 = sc.SYS_HANDLE_CLOSE
                                            a1 := t1
                                            invoke usys.u_syscall5
                                            t1 = 0
                                            mem64[sk + tcp.TcpSock.stream_h] = t1
                                        end
                                    else
                                        // Exponential RTO backoff: 250ms * 2^min(retx_count-1, 4) -> 250ms..4s
                                        a0 := t0
                                        a0 -= 1
                                        if a0 >u 4 then
                                            a0 = 4
                                        end
                                        movi @t0, RTO_NS
                                        if_arch x86
                                            mov ecx, @a0:32
                                            shl @t0, cl
                                        elseif_arch aarch64
                                            lsl @t0, @t0, @a0
                                        end
                                        t1 = acts
                                        t1 += t0
                                        mem64[sk + tcp.TcpSock.deadline_ns] = t1
                                        t0:32 = mem32[sk + tcp.TcpSock.state]
                                        if t0:32 == tcp.TcpState__ArpWait then
                                            a0 := tx
                                            addr @a1, my_mac
                                            movi @a2, tcp.GUEST_IP_NBO
                                            a3:32 = mem32[sk + tcp.TcpSock.next_hop]
                                            invoke tcp.arp_build_request
                                            a0 := r0
                                            invoke send_tx
                                        else
                                            a0 := idx
                                            invoke retx_ptr
                                            a3 := r0
                                            a0 := sk
                                            a1:32 = mem32[sk + tcp.TcpSock.retx_seq]
                                            a2:32 = mem32[sk + tcp.TcpSock.retx_flags]
                                            a4:32 = mem32[sk + tcp.TcpSock.retx_len]
                                            invoke sock_send_seg
                                        end
                                    end
                                end
                            end
                        end
                        idx += 1
                    end

                    // Check all pending UDP (DNS/SNTP) slots for RTO expiry
                    idx = 0
                    while idx <u UDP_MAX_SLOTS do
                        a0 := idx
                        invoke udp_slot_ptr
                        sk := r0
                        t1 = mem8[sk + UdpSlot.op]
                        if t1 ~= 0 then
                            mem64[stack + frame.tmp_v] = t1
                            t1 = mem64[sk + UdpSlot.deadline_ns]
                            if t1 ~= 0 then
                                if acts >=u t1 then
                                    t1:32 = mem32[sk + UdpSlot.retx]
                                    t1 += 1
                                    mem32[sk + UdpSlot.retx] = t1:32
                                    if t1:32 >u tcp.TCP_RETX_MAX then
                                        t1 = 0
                                        mem8[sk + UdpSlot.op] = t1
                                        mem8[sk + UdpSlot.arp_wait] = t1
                                        mem64[sk + UdpSlot.deadline_ns] = t1
                                        t0 = mem64[stack + frame.tmp_v]
                                        if t0 == 1 then
                                            a1 = pnet.NETD_OP_DNS_A
                                        else
                                            a1 = pnet.NETD_OP_SNTP_TIME
                                        end
                                        a0 = mem8[sk + UdpSlot.cli]
                                        a2:32 = mem32[sk + UdpSlot.req_id]
                                        a3 = err.ERR_TIMED_OUT
                                        a4 = 0
                                        a5 = 0
                                        invoke ctl_send_resp
                                    else
                                        // Exponential RTO backoff: 250ms * 2^min(retx-1, 4) -> 250ms..4s
                                        a0 := t1
                                        a0 -= 1
                                        if a0 >u 4 then
                                            a0 = 4
                                        end
                                        movi @t0, RTO_NS
                                        if_arch x86
                                            mov ecx, @a0:32
                                            shl @t0, cl
                                        elseif_arch aarch64
                                            lsl @t0, @t0, @a0
                                        end
                                        t1 = acts
                                        t1 += t0
                                        mem64[sk + UdpSlot.deadline_ns] = t1
                                        a0 := idx
                                        invoke udp_try_send
                                    end
                                end
                            end
                        end
                        idx += 1
                    end

                    // Re-arm tick timer if any socket or UDP slot still has an active deadline!
                    idx = 0
                    while idx <u tcp.TCP_MAX_SOCKS do
                        a0 := idx
                        invoke sock_ptr
                        t0 = mem64[r0 + tcp.TcpSock.deadline_ns]
                        if t0 ~= 0 then
                            invoke arm_tick_if_needed
                            break
                        end
                        idx += 1
                    end
                    idx = 0
                    while idx <u UDP_MAX_SLOTS do
                        a0 := idx
                        invoke udp_slot_ptr
                        t0 = mem64[r0 + UdpSlot.deadline_ns]
                        if t0 ~= 0 then
                            invoke arm_tick_if_needed
                            break
                        end
                        idx += 1
                    end
                end

                goto .r0_loop
            end
            ret
        end

_start:
    do
        let role @ abi.s0, rx @ abi.s1, tx @ abi.s2, stage @ abi.s3, retries @ abi.s4
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

        role = a0                                       // 0 = Prod Client Service, 1 = Guest A Server, 2 = Guest B Client

        // 1. Read real VirtIO-Net MAC address via DEV_OP_NET_MAC
        a0 = sc.SYS_DEV_CONTROL
        movi @a1, H_NET_DEV
        a2 = devt.DEV_OP_NET_MAC
        a3 = 0
        a4 = 0
        invoke usys.u_syscall5
        addr @t0, my_mac
        mem64[t0] = r0

        // 2. Create Port (capacity 64 == PORT_MAX_CQ) + 32 KiB VmObj + RW map + DmaBuf packet pool (7 RX + 1 TX page)!
        a0 = sc.SYS_PORT_CREATE
        movi @a1, H_SELF_JOB
        a2 = 64
        a3 = 0
        invoke usys.u_syscall5
        addr @t0, port_h
        mem64[t0] = r0

        a0 = sc.SYS_VMOBJ_CREATE
        movi @a1, H_SELF_JOB
        movi @a2, 32768
        a3 = 0
        invoke usys.u_syscall5
        stage := r0                                     // vmo_h

        movi @a0, H_SELF_SPACE
        a1 = 0
        a2 := stage
        a3 = 0
        movi @a4, 32768
        a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
        invoke usys.u_sys_vm_map
        rx := r0
        tx = rx
        movi @t0, 4096
        tx += t0
        addr @t0, pkt_va
        mem64[t0] = rx

        a0 = sc.SYS_DMABUF_CREATE
        a1 := stage
        a2 = 0
        movi @a3, 32768
        a4 = devt.DMA_DIR_BIDIR
        movi @a5, H_NET_DEV
        invoke usys.u_syscall5
        addr @t0, dma_h
        mem64[t0] = r0

        // Role 0: Production Client Service (IPv4 + ARP + TCP + UDP DNS/SNTP)
        if role == 0 then
            invoke role0_service
            a0 = sc.SYS_PROC_EXIT
            a1 = 0
            invoke usys.u_syscall5
        end

        if role == 1 then
            // =================================================================
            // GUEST A SERVER (IP 10.0.2.1): ARP Responder + UDP/TCP Echo + ByteStream (M6)
            // =================================================================
            invoke post_rx
        .srv_loop:
            a0 = sc.SYS_PORT_WAIT
            addr @t0, port_h
            a1 = mem64[t0]
            addr @a2, ev_buf
            a3 = 1
            a4 = 0
            invoke usys.u_syscall5
            addr @t0, ev_buf
            t1 = mem64[t0 + ipc.PortEvent.user_key]
            if t1 ~= 100 then
                goto .srv_loop                          // ignore TX completion (key 200)
            end
            // Check EtherType [12..13]
            t0 = mem8[rx + 12]
            t1 = mem8[rx + 13]
            if t0 == 0x08 then
                if t1 == 0x06 then
                    // ARP packet! Check op == 1 (Request: rx[21] == 1) & target IP == 10.0.2.1
                    t0 = mem8[rx + 21]
                    if t0 == 1 then
                        t0:32 = mem32[rx + 38]
                        movi @t1, IP_GUEST_A_LE
                        if t0:32 == t1:32 then
                            // Build 42-byte ARP Reply in tx[0..42)
                            a0 := tx
                            a1 = rx
                            a1 += 6                     // dst = requester MAC
                            invoke copy_mac
                            a0 = tx
                            a0 += 6
                            addr @a1, my_mac            // src = our MAC
                            invoke copy_mac
                            t0 = 0x08
                            mem8[tx + 12] = t0
                            t0 = 0x06
                            mem8[tx + 13] = t0
                            // Copy ARP fixed header [14..20), set op=2 (Reply)
                            a0 := tx
                            a0 += 14
                            a1 := rx
                            a1 += 14
                            a2 = 6
                            invoke mem.copy
                            t0 = 0
                            mem8[tx + 20] = t0
                            t0 = 2
                            mem8[tx + 21] = t0
                            // SHA = my_mac, SPA = 10.0.2.1, THA = rx[22..28], TPA = rx[28..32]
                            a0 = tx
                            a0 += 22
                            addr @a1, my_mac
                            invoke copy_mac
                            movi @t0, IP_GUEST_A_LE
                            mem32[tx + 28] = t0:32
                            a0 = tx
                            a0 += 32
                            a1 = rx
                            a1 += 22
                            invoke copy_mac
                            t0:32 = mem32[rx + 28]
                            mem32[tx + 38] = t0:32
                            a0 = 42
                            invoke send_tx
                        end
                    end
                elseif t1 == 0x00 then
                    // IPv4 packet! Check dst IP == 10.0.2.1
                    t0:32 = mem32[rx + 30]
                    movi @t1, IP_GUEST_A_LE
                    if t0:32 == t1:32 then
                        // Forward 15-byte payload rx[42..57) to Slot 4 App ByteStream!
                        a0 = sc.SYS_STREAM_WRITE
                        movi @a1, H_APP_STREAM
                        a2 = rx
                        a2 += 42
                        a3 = 15
                        invoke usys.u_syscall5

                        // Build echoed reply in tx[0..58): swap MACs, swap IPs, prefix 'E' + 15B payload!
                        a0 := tx
                        a1 = rx
                        a1 += 6
                        invoke copy_mac
                        a0 = tx
                        a0 += 6
                        addr @a1, my_mac
                        invoke copy_mac
                        a0 := tx
                        a0 += 12
                        a1 := rx
                        a1 += 12
                        a2 = 30
                        invoke mem.copy
                        t0:32 = mem32[rx + 26]          // orig src IP -> dst IP
                        mem32[tx + 30] = t0:32
                        movi @t0, IP_GUEST_A_LE
                        mem32[tx + 26] = t0:32
                        t0 = 'E'
                        mem8[tx + 42] = t0
                        a0 := tx
                        a0 += 43
                        a1 := rx
                        a1 += 42
                        a2 = 15
                        invoke mem.copy
                        a0 = 58
                        invoke send_tx
                    end
                end
            end
            invoke post_rx
            goto .srv_loop
        end

        // =====================================================================
        // GUEST B CLIENT (IP 10.0.2.2): ARP -> Round-Trip #1 (UDP) -> Round-Trip #2 (TCP post-restart!) (M6)
        // =====================================================================
        // Phase 1: Broadcast ARP Request for 10.0.2.1 until ARP Reply arrives!
        invoke post_rx
        retries = 0
    .cli_arp_send:
        if retries >=u 100 then
            a0 = sc.SYS_PROC_EXIT
            a1 = 1
            invoke usys.u_syscall5
        end
        retries += 1
        // Build 42B ARP Request in tx[0..42)
        a0 := tx
        a1 = 0xff
        a2 = 6
        invoke mem.set
        a0 = tx
        a0 += 6
        addr @a1, my_mac
        invoke copy_mac
        t0 = 0x08
        mem8[tx + 12] = t0
        t0 = 0x06
        mem8[tx + 13] = t0
        t0 = 0
        mem8[tx + 14] = t0
        t0 = 1
        mem8[tx + 15] = t0                              // HTYPE=1 (Ethernet)
        t0 = 0x08
        mem8[tx + 16] = t0
        t0 = 0x00
        mem8[tx + 17] = t0                              // PTYPE=0x0800
        t0 = 6
        mem8[tx + 18] = t0
        t0 = 4
        mem8[tx + 19] = t0
        t0 = 0
        mem8[tx + 20] = t0
        t0 = 1
        mem8[tx + 21] = t0                              // OP=1 (Request)
        a0 = tx
        a0 += 22
        addr @a1, my_mac
        invoke copy_mac
        movi @t0, IP_GUEST_B_LE
        mem32[tx + 28] = t0:32
        a0 := tx
        a0 += 32
        a1 = 6
        invoke mem.zero
        movi @t0, IP_GUEST_A_LE
        mem32[tx + 38] = t0:32
        a0 = 42
        invoke send_tx

        // Arm 50 ms retry timer on Port
        a0 = sc.SYS_CLOCK_MONOTONIC
        invoke usys.u_syscall5
        movi @t0, 50000000
        a2 = r0
        a2 += t0
        a0 = sc.SYS_PORT_TIMER
        addr @t0, port_h
        a1 = mem64[t0]
        a3 = 300
        a4 = 0
        invoke usys.u_syscall5

    .cli_arp_wait:
        a0 = sc.SYS_PORT_WAIT
        addr @t0, port_h
        a1 = mem64[t0]
        addr @a2, ev_buf
        a3 = 1
        a4 = 0
        invoke usys.u_syscall5
        addr @t0, ev_buf
        t1 = mem64[t0 + ipc.PortEvent.user_key]
        if t1 == 300 then
            goto .cli_arp_send
        end
        if t1 ~= 100 then
            goto .cli_arp_wait
        end
        // Check if ARP Reply (0x0806, op==2) from 10.0.2.1!
        t0 = mem8[rx + 12]
        t1 = mem8[rx + 13]
        if t0 == 0x08 then
            if t1 == 0x06 then
                t0 = mem8[rx + 21]
                if t0 == 2 then
                    addr @a0, peer_mac
                    a1 = rx
                    a1 += 22
                    invoke copy_mac
                    invoke post_rx
                    goto .cli_rt1
                end
            end
        end
        invoke post_rx
        goto .cli_arp_wait

        // Phase 2: Round-Trip #1 (IPv4 UDP "RUBY-OS-NETD-1!" -> expect "ERUBY-OS-NETD-1!")
    .cli_rt1:
        retries = 0
    .cli_rt1_send:
        if retries >=u 100 then
            a0 = sc.SYS_PROC_EXIT
            a1 = 2
            invoke usys.u_syscall5
        end
        retries += 1
        a0 = 17                                         // UDP
        addr @a1, msg_pkt1
        a2 = 15
        invoke build_ipv4_pkt
        a0 := r0
        invoke send_tx

        a0 = sc.SYS_CLOCK_MONOTONIC
        invoke usys.u_syscall5
        movi @t0, 50000000
        a2 = r0
        a2 += t0
        a0 = sc.SYS_PORT_TIMER
        addr @t0, port_h
        a1 = mem64[t0]
        a3 = 301
        a4 = 0
        invoke usys.u_syscall5

    .cli_rt1_wait:
        a0 = sc.SYS_PORT_WAIT
        addr @t0, port_h
        a1 = mem64[t0]
        addr @a2, ev_buf
        a3 = 1
        a4 = 0
        invoke usys.u_syscall5
        addr @t0, ev_buf
        t1 = mem64[t0 + ipc.PortEvent.user_key]
        if t1 == 301 then
            goto .cli_rt1_send
        end
        if t1 ~= 100 then
            goto .cli_rt1_wait
        end
        t0 = mem8[rx + 42]
        if t0 == 'E' then
            t0 = mem8[rx + 56]                          // '1' in "ERUBY-OS-NETD-1!" -> index 43+13 = 56!
            if t0 == '1' then
                invoke post_rx
                goto .cli_rt2
            end
        end
        invoke post_rx
        goto .cli_rt1_wait

        // Phase 3: Wait 150 ms for Guest A to proc_kill & respawn netd, then Round-Trip #2 (TCP "RUBY-OS-NETD-2!")!
    .cli_rt2:
        a0 = sc.SYS_CLOCK_MONOTONIC
        invoke usys.u_syscall5
        movi @t0, 150000000
        a2 = r0
        a2 += t0
        a0 = sc.SYS_PORT_TIMER
        addr @t0, port_h
        a1 = mem64[t0]
        a3 = 302
        a4 = 0
        invoke usys.u_syscall5
    .cli_pause:
        a0 = sc.SYS_PORT_WAIT
        addr @t0, port_h
        a1 = mem64[t0]
        addr @a2, ev_buf
        a3 = 1
        a4 = 0
        invoke usys.u_syscall5
        addr @t0, ev_buf
        t1 = mem64[t0 + ipc.PortEvent.user_key]
        if t1 == 100 then
            invoke post_rx
            goto .cli_pause
        end
        if t1 ~= 302 then
            goto .cli_pause
        end

        retries = 0
    .cli_rt2_send:
        if retries >=u 100 then
            a0 = sc.SYS_PROC_EXIT
            a1 = 3
            invoke usys.u_syscall5
        end
        retries += 1
        a0 = 6                                          // TCP
        addr @a1, msg_pkt2
        a2 = 15
        invoke build_ipv4_pkt
        a0 := r0
        invoke send_tx

        a0 = sc.SYS_CLOCK_MONOTONIC
        invoke usys.u_syscall5
        movi @t0, 50000000
        a2 = r0
        a2 += t0
        a0 = sc.SYS_PORT_TIMER
        addr @t0, port_h
        a1 = mem64[t0]
        a3 = 303
        a4 = 0
        invoke usys.u_syscall5

    .cli_rt2_wait:
        a0 = sc.SYS_PORT_WAIT
        addr @t0, port_h
        a1 = mem64[t0]
        addr @a2, ev_buf
        a3 = 1
        a4 = 0
        invoke usys.u_syscall5
        addr @t0, ev_buf
        t1 = mem64[t0 + ipc.PortEvent.user_key]
        if t1 == 303 then
            goto .cli_rt2_send
        end
        if t1 ~= 100 then
            goto .cli_rt2_wait
        end
        t0 = mem8[rx + 42]
        if t0 == 'E' then
            t0 = mem8[rx + 56]                          // '2' in "ERUBY-OS-NETD-2!"
            if t0 == '2' then
                a0 = sc.SYS_PROC_EXIT
                a1 = 0
                invoke usys.u_syscall5
            end
        end
        invoke post_rx
        goto .cli_rt2_wait
    end

emit mem.text
emit tcp.text
emit usys.text
end
