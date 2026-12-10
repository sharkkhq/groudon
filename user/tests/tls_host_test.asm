// user/tests/tls_host_test.asm — Native Linux x86_64 Host Test Harness for user/lib/tls_stream.asm
// Build:
//   ~/projects/kyogre/kyogre build --target sysv_x64 --emit obj -o /tmp/opencode/tls_host_test.o user/tests/tls_host_test.asm
//   ld -o /tmp/opencode/tls_host_test /tmp/opencode/tls_host_test.o
//
// Usage:
//   1) Selftest (fail-closed API guards + tls_roots.asm checks):
//      tls_host_test selftest
//   2) Live TLS 1.3 client against 127.0.0.1:<port>:
//      tls_host_test <port> <host> <ca_der_path> <unix_now> [http_path]
//      Prints decrypted HTTP response to stdout and exits 0 on authenticated success;
//      exits non-zero with 0 plaintext on any TLS/X.509/AEAD failure.

import "user/lib/tls_stream.asm" as tlss
import "user/lib/tls_roots.asm" as roots

bits 64
export _start

// Linux x86_64 syscall numbers
SYS_READ      = 0
SYS_WRITE     = 1
SYS_CLOSE     = 3
SYS_SOCKET    = 41
SYS_CONNECT   = 42
SYS_EXIT      = 60
SYS_OPENAT    = 257
SYS_GETRANDOM = 318

AT_FDCWD      = -100
AF_INET       = 2
SOCK_STREAM   = 1

region rodata, alloc, align=16
    s_selftest:     byte "selftest", 0
    s_selftest_ok:  byte "[TLS-HOST-TEST] SELFTEST PASS (fail-closed guards + tls_roots.asm)\n"
    S_SELFTEST_OK_LEN = 67
    s_default_path: byte "/sse", 0
    s_http_get:     byte "GET "
    s_http_ver:     byte " HTTP/1.1", 13, 10, "Host: "
    s_http_tail:    byte 13, 10, "Connection: close", 13, 10, 13, 10
    s_test_host:    byte "ruby.test", 0
    s_test_plain:   byte "hello", 0
    test_seed32:
        byte 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88
        byte 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff, 0x01
        byte 0x12, 0x23, 0x34, 0x45, 0x56, 0x67, 0x78, 0x89
        byte 0x9a, 0xab, 0xbc, 0xcd, 0xde, 0xef, 0xf0, 0x02

    emit tlss.rodata
    emit roots.rodata
end

region bss, alloc, write, nobits, align=16
    tls_st:       reserve u8[tlss.TlsStream.SIZE]
    tls_cfg:      reserve u8[tlss.TlsStreamCfg.SIZE]
    root_ptrs:    reserve u64[16]
    root_lens:    reserve u64[16]
    ca_der_buf:   reserve u8[8192]
    seed32_buf:   reserve u8[32]
    sockaddr_buf: reserve u8[16]
    http_req_buf: reserve u8[1024]
    wire_rx_buf:  reserve u8[4096]
    plain_rx_buf: reserve u8[4096]
    sock_fd:      reserve u64
    arg_port:     reserve u64
    arg_host:     reserve u64
    arg_host_len: reserve u64
    arg_ca_path:  reserve u64
    arg_unix_now: reserve u64
    arg_http_path:     reserve u64
    arg_http_path_len: reserve u64
    ca_der_len:   reserve u64
end

region text, alloc, exec, align=16

// exit_code(edi = code)
exit_code:
    mov eax, SYS_EXIT
    syscall

// c_strlen(rdi = s) -> rax = len
c_strlen:
    xor eax, eax
.loop:
    cmp byte [rdi + rax], 0
    je .done
    inc rax
    jmp .loop
.done:
    ret

// c_streq(rdi = a, rsi = b) -> eax (1 if equal, 0 else)
c_streq:
    xor ecx, ecx
.loop:
    mov al, byte [rdi + rcx]
    mov dl, byte [rsi + rcx]
    cmp al, dl
    jne .neq
    test al, al
    jz .eq
    inc rcx
    jmp .loop
.eq:
    mov eax, 1
    ret
.neq:
    xor eax, eax
    ret

// parse_u64(rdi = ascii decimal string) -> rax = value
parse_u64:
    xor eax, eax
    xor ecx, ecx
.loop:
    movzx edx, byte [rdi + rcx]
    test edx, edx
    jz .done
    sub edx, '0'
    cmp edx, 9
    ja .done
    imul rax, rax, 10
    add rax, rdx
    inc rcx
    jmp .loop
.done:
    ret

// write_all(rdi = fd, rsi = buf, rdx = len) -> eax (0 ok, -1 err)
write_all:
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    xor r14d, r14d
.loop:
    cmp r14, r13
    jae .ok
    mov eax, SYS_WRITE
    mov rdi, rbx
    lea rsi, [r12 + r14]
    mov rdx, r13
    sub rdx, r14
    syscall
    cmp rax, -4                 // -EINTR
    je .loop
    test rax, rax
    jle .err
    add r14, rax
    jmp .loop
.ok:
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.err:
    mov eax, -1
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

// flush_tx() -> eax (0 ok, -1 err)
// Drains all queued wire bytes from tls_st into sock_fd via peek_tx + write + consume_tx.
flush_tx:
    push rbx
    push r12
    push r13
.loop:
    lea rdi, [rip + tls_st]
    call tlss.tls_stream_peek_tx
    // rax = ptr, rdx = len
    test rdx, rdx
    jz .ok
    mov r12, rax
    mov r13, rdx
.wr:
    mov eax, SYS_WRITE
    mov rdi, qword [rip + sock_fd]
    mov rsi, r12
    mov rdx, r13
    syscall
    cmp rax, -4                 // -EINTR
    je .wr
    test rax, rax
    jle .err
    mov rbx, rax
    lea rdi, [rip + tls_st]
    mov rsi, rbx
    call tlss.tls_stream_consume_tx
    jmp .loop
.ok:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    ret
.err:
    mov eax, -1
    pop r13
    pop r12
    pop rbx
    ret

// drain_plain_to_stdout() -> eax (0 ok, -1 err)
drain_plain_to_stdout:
    push rbx
.loop:
    lea rdi, [rip + tls_st]
    lea rsi, [rip + plain_rx_buf]
    mov edx, 4096
    call tlss.tls_stream_read_plain
    test rax, rax
    jz .ok
    mov rdi, 1                  // stdout
    lea rsi, [rip + plain_rx_buf]
    mov rdx, rax
    call write_all
    test eax, eax
    jnz .err
    jmp .loop
.ok:
    xor eax, eax
    pop rbx
    ret
.err:
    mov eax, -1
    pop rbx
    ret

// run_selftest() — verifies fail-closed guards & user/lib/tls_roots.asm
run_selftest:
    sub rsp, 8

    // 1. Check tls_roots.asm exports
    call roots.tls_roots_count
    test rax, rax
    jz .st_fail
    mov r12, rax

    lea rdi, [rip + root_ptrs]
    lea rsi, [rip + root_lens]
    mov edx, 16
    call roots.tls_fill_root_tables
    cmp rax, r12
    jne .st_fail
    mov rcx, qword [rip + root_ptrs]
    test rcx, rcx
    jz .st_fail
    mov rdx, qword [rip + root_lens]
    test rdx, rdx
    jz .st_fail

    // 2. Fail-closed: host_len == 0 MUST fail
    lea rbx, [rip + tls_cfg]
    lea rax, [rip + s_test_host]
    mov qword [rbx + tlss.TlsStreamCfg.host_ptr], rax
    mov qword [rbx + tlss.TlsStreamCfg.host_len], 0
    lea rax, [rip + test_seed32]
    mov qword [rbx + tlss.TlsStreamCfg.seed32_ptr], rax
    mov qword [rbx + tlss.TlsStreamCfg.unix_now], 1750000000
    lea rax, [rip + root_ptrs]
    mov qword [rbx + tlss.TlsStreamCfg.root_ptrs], rax
    lea rax, [rip + root_lens]
    mov qword [rbx + tlss.TlsStreamCfg.root_lens], rax
    mov qword [rbx + tlss.TlsStreamCfg.root_cnt], r12
    mov dword [rbx + tlss.TlsStreamCfg.cipher_pref], 0

    lea rdi, [rip + tls_st]
    mov rsi, rbx
    call tlss.tls_stream_init
    test rax, rax
    jns .st_fail

    // 3. Fail-closed: seed32_ptr == 0 MUST fail
    mov qword [rbx + tlss.TlsStreamCfg.host_len], 9
    mov qword [rbx + tlss.TlsStreamCfg.seed32_ptr], 0
    lea rdi, [rip + tls_st]
    mov rsi, rbx
    call tlss.tls_stream_init
    test rax, rax
    jns .st_fail

    // 4. Fail-closed: unix_now == 0 MUST fail
    lea rax, [rip + test_seed32]
    mov qword [rbx + tlss.TlsStreamCfg.seed32_ptr], rax
    mov qword [rbx + tlss.TlsStreamCfg.unix_now], 0
    lea rdi, [rip + tls_st]
    mov rsi, rbx
    call tlss.tls_stream_init
    test rax, rax
    jns .st_fail

    // 5. Fail-closed: root_cnt == 0 MUST fail
    mov qword [rbx + tlss.TlsStreamCfg.unix_now], 1750000000
    mov qword [rbx + tlss.TlsStreamCfg.root_cnt], 0
    lea rdi, [rip + tls_st]
    mov rsi, rbx
    call tlss.tls_stream_init
    test rax, rax
    jns .st_fail

    // 6. Valid init succeeds and queues ClientHello into TX wire buffer
    mov qword [rbx + tlss.TlsStreamCfg.root_cnt], r12
    lea rdi, [rip + tls_st]
    mov rsi, rbx
    call tlss.tls_stream_init
    test rax, rax
    jnz .st_fail

    lea rdi, [rip + tls_st]
    call tlss.tls_stream_peek_tx
    test rdx, rdx
    jz .st_fail
    cmp byte [rax], 0x16        // TLS Handshake record (ClientHello)
    jne .st_fail

    // 7. write_plain before established MUST fail
    lea rdi, [rip + tls_st]
    lea rsi, [rip + s_test_plain]
    mov edx, 5
    call tlss.tls_stream_write_plain
    test rax, rax
    jns .st_fail

    // Print selftest pass banner and exit 0
    mov rdi, 1
    lea rsi, [rip + s_selftest_ok]
    mov edx, S_SELFTEST_OK_LEN
    call write_all
    xor edi, edi
    jmp exit_code

.st_fail:
    mov edi, 99
    jmp exit_code

// ============================================================================
// Entry Point
// ============================================================================
_start:
    // Save initial stack pointer (argc at [r15], argv[i] at [r15 + 8 + i*8])
    mov r15, rsp
    and rsp, -16

    mov rax, qword [r15]        // argc
    cmp rax, 2
    jb .bad_usage

    // Check for `selftest` mode
    mov rdi, qword [r15 + 16]   // argv[1]
    lea rsi, [rip + s_selftest]
    call c_streq
    test eax, eax
    jnz run_selftest

    // Live TLS mode requires argc >= 5: <port> <host> <ca_der_path> <unix_now> [http_path]
    mov rax, qword [r15]
    cmp rax, 5
    jb .bad_usage

    // Parse port
    mov rdi, qword [r15 + 16]   // argv[1]
    call parse_u64
    mov qword [rip + arg_port], rax

    // Parse host + host_len
    mov rdi, qword [r15 + 24]   // argv[2]
    mov qword [rip + arg_host], rdi
    call c_strlen
    mov qword [rip + arg_host_len], rax

    // CA DER path
    mov rax, qword [r15 + 32]   // argv[3]
    mov qword [rip + arg_ca_path], rax

    // unix_now
    mov rdi, qword [r15 + 40]   // argv[4]
    call parse_u64
    mov qword [rip + arg_unix_now], rax

    // Optional HTTP path (argv[5] or default "/sse")
    mov rax, qword [r15]
    cmp rax, 6
    jb .use_default_path
    mov rdi, qword [r15 + 48]
    jmp .have_path
.use_default_path:
    lea rdi, [rip + s_default_path]
.have_path:
    mov qword [rip + arg_http_path], rdi
    call c_strlen
    mov qword [rip + arg_http_path_len], rax

    // Read CA DER file into ca_der_buf
    mov eax, SYS_OPENAT
    mov edi, AT_FDCWD
    mov rsi, qword [rip + arg_ca_path]
    xor edx, edx                // O_RDONLY
    xor r10d, r10d
    syscall
    test rax, rax
    js .err_ca
    mov r12, rax                // ca_fd

    xor r13d, r13d              // total bytes read
.read_ca_loop:
    mov eax, SYS_READ
    mov rdi, r12
    lea rsi, [rip + ca_der_buf]
    add rsi, r13
    mov edx, 8192
    sub rdx, r13
    test rdx, rdx
    jz .read_ca_done
    syscall
    cmp rax, -4
    je .read_ca_loop
    test rax, rax
    js .err_ca
    jz .read_ca_done
    add r13, rax
    jmp .read_ca_loop
.read_ca_done:
    mov qword [rip + ca_der_len], r13
    mov eax, SYS_CLOSE
    mov rdi, r12
    syscall
    test r13, r13
    jz .err_ca

    // Populate 32-byte CSPRNG seed via getrandom(seed32_buf, 32, 0)
    mov eax, SYS_GETRANDOM
    lea rdi, [rip + seed32_buf]
    mov esi, 32
    xor edx, edx
    syscall
    cmp rax, 32
    jne .err_rand

    // Populate root table with single CA DER
    lea rax, [rip + ca_der_buf]
    mov qword [rip + root_ptrs], rax
    mov rax, qword [rip + ca_der_len]
    mov qword [rip + root_lens], rax

    // Configure & initialize TlsStream
    lea rbx, [rip + tls_cfg]
    mov rax, qword [rip + arg_host]
    mov qword [rbx + tlss.TlsStreamCfg.host_ptr], rax
    mov rax, qword [rip + arg_host_len]
    mov qword [rbx + tlss.TlsStreamCfg.host_len], rax
    lea rax, [rip + seed32_buf]
    mov qword [rbx + tlss.TlsStreamCfg.seed32_ptr], rax
    mov rax, qword [rip + arg_unix_now]
    mov qword [rbx + tlss.TlsStreamCfg.unix_now], rax
    lea rax, [rip + root_ptrs]
    mov qword [rbx + tlss.TlsStreamCfg.root_ptrs], rax
    lea rax, [rip + root_lens]
    mov qword [rbx + tlss.TlsStreamCfg.root_lens], rax
    mov qword [rbx + tlss.TlsStreamCfg.root_cnt], 1
    mov dword [rbx + tlss.TlsStreamCfg.cipher_pref], 0

    lea rdi, [rip + tls_st]
    mov rsi, rbx
    call tlss.tls_stream_init
    test rax, rax
    jnz .err_init

    // Create TCP socket and connect to 127.0.0.1:<port>
    mov eax, SYS_SOCKET
    mov edi, AF_INET
    mov esi, SOCK_STREAM
    xor edx, edx
    syscall
    test rax, rax
    js .err_sock
    mov qword [rip + sock_fd], rax

    lea rbx, [rip + sockaddr_buf]
    mov word [rbx + 0], AF_INET
    mov rax, qword [rip + arg_port]
    xchg al, ah                 // htons(port)
    mov word [rbx + 2], ax
    mov dword [rbx + 4], 0x0100007f // 127.0.0.1 in network byte order
    mov qword [rbx + 8], 0

    mov eax, SYS_CONNECT
    mov rdi, qword [rip + sock_fd]
    mov rsi, rbx
    mov edx, 16
    syscall
    test rax, rax
    js .err_conn

    // Flush ClientHello
    call flush_tx
    test eax, eax
    jnz .err_io

    // ---- TLS 1.3 Handshake Loop ----
.hs_loop:
    lea rdi, [rip + tls_st]
    call tlss.tls_stream_is_established
    test rax, rax
    jnz .hs_done

    mov eax, SYS_READ
    mov rdi, qword [rip + sock_fd]
    lea rsi, [rip + wire_rx_buf]
    mov edx, 2048
    syscall
    cmp rax, -4
    je .hs_loop
    test rax, rax
    jle .err_hs_eof

    lea rdi, [rip + tls_st]
    lea rsi, [rip + wire_rx_buf]
    mov rdx, rax
    call tlss.tls_stream_feed_wire
    mov r12, rax                // save status

    // Always flush any outbound handshake records (Client Finished)
    call flush_tx
    test eax, eax
    jnz .err_io

    test r12, r12
    js .err_tls_hs
    cmp r12, tlss.TLS_STREAM_CLOSED
    je .err_hs_eof
    jmp .hs_loop

.hs_done:
    // Build HTTP/1.1 GET request into http_req_buf
    lea rdi, [rip + http_req_buf]
    xor r12d, r12d              // req_len

    // "GET "
    lea rsi, [rip + s_http_get]
    mov ecx, 4
.cp1:
    mov al, byte [rsi]
    mov byte [rdi + r12], al
    inc rsi
    inc r12
    dec ecx
    jnz .cp1

    // <path>
    mov rsi, qword [rip + arg_http_path]
    mov rcx, qword [rip + arg_http_path_len]
.cp2:
    test rcx, rcx
    jz .cp2_done
    mov al, byte [rsi]
    mov byte [rdi + r12], al
    inc rsi
    inc r12
    dec rcx
    jmp .cp2
.cp2_done:

    // " HTTP/1.1\r\nHost: " (17 bytes)
    lea rsi, [rip + s_http_ver]
    mov ecx, 17
.cp3:
    mov al, byte [rsi]
    mov byte [rdi + r12], al
    inc rsi
    inc r12
    dec ecx
    jnz .cp3

    // <host>
    mov rsi, qword [rip + arg_host]
    mov rcx, qword [rip + arg_host_len]
.cp4:
    test rcx, rcx
    jz .cp4_done
    mov al, byte [rsi]
    mov byte [rdi + r12], al
    inc rsi
    inc r12
    dec rcx
    jmp .cp4
.cp4_done:

    // "\r\nConnection: close\r\n\r\n" (23 bytes)
    lea rsi, [rip + s_http_tail]
    mov ecx, 23
.cp5:
    mov al, byte [rsi]
    mov byte [rdi + r12], al
    inc rsi
    inc r12
    dec ecx
    jnz .cp5

    // Encrypt & send HTTP request over TLS 1.3
    lea rdi, [rip + tls_st]
    lea rsi, [rip + http_req_buf]
    mov rdx, r12
    call tlss.tls_stream_write_plain
    test rax, rax
    js .err_tx

    call flush_tx
    test eax, eax
    jnz .err_io

    // ---- Receive & Decrypt Application Data Loop ----
.rx_loop:
    call drain_plain_to_stdout
    test eax, eax
    jnz .err_io

    lea rdi, [rip + tls_st]
    call tlss.tls_stream_is_closed
    test rax, rax
    jnz .clean_exit

    mov eax, SYS_READ
    mov rdi, qword [rip + sock_fd]
    lea rsi, [rip + wire_rx_buf]
    mov edx, 2048
    syscall
    cmp rax, -4
    je .rx_loop
    test rax, rax
    js .err_io
    jz .peer_tcp_eof

    lea rdi, [rip + tls_st]
    lea rsi, [rip + wire_rx_buf]
    mov rdx, rax
    call tlss.tls_stream_feed_wire
    mov r12, rax

    // Fail closed immediately on any TLS / AEAD error (before draining plaintext)
    test r12, r12
    js .err_tls_app

    // Flush any post-handshake KeyUpdate response if queued
    call flush_tx
    test eax, eax
    jnz .err_io

    cmp r12, tlss.TLS_STREAM_CLOSED
    je .rx_closed_drain
    jmp .rx_loop

.rx_closed_drain:
    call drain_plain_to_stdout
    test eax, eax
    jnz .err_io
    jmp .clean_exit

.peer_tcp_eof:
    // Check stream wasn't in error state
    lea rdi, [rip + tls_st]
    call tlss.tls_stream_get_err
    test rax, rax
    js .err_tls_app
    call drain_plain_to_stdout
    test eax, eax
    jnz .err_io

.clean_exit:
    lea rdi, [rip + tls_st]
    call tlss.tls_stream_write_close_notify
    call flush_tx
    mov eax, SYS_CLOSE
    mov rdi, qword [rip + sock_fd]
    syscall
    xor edi, edi
    jmp exit_code

.bad_usage:
    mov edi, 1
    jmp exit_code
.err_ca:
    mov edi, 2
    jmp exit_code
.err_rand:
    mov edi, 3
    jmp exit_code
.err_init:
    mov edi, 4
    jmp exit_code
.err_sock:
    mov edi, 5
    jmp exit_code
.err_conn:
    mov edi, 6
    jmp exit_code
.err_io:
    mov edi, 7
    jmp exit_code
.err_hs_eof:
    mov edi, 8
    jmp exit_code
.err_tls_hs:
    mov edi, 9
    jmp exit_code
.err_tx:
    mov edi, 10
    jmp exit_code
.err_tls_app:
    mov edi, 11
    jmp exit_code

    emit tlss.text
    emit roots.text
end
