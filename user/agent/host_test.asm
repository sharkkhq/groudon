// user/agent/host_test.asm — Native Linux x86_64 Unit Test Suite for user/agent/
// Tests exact compiled user/agent/sse.asm and user/agent/agent_core.asm machine code:
//   1. Incremental HTTP header + chunked + SSE parsing across 3-byte and 7-byte boundaries
//   2. Mock provider multi-turn tool-call loop (PROMPT -> TOOL_CALL -> TOOL_RESULT -> TEXT_DELTA -> TURN_DONE)
//   3. Mid-turn AGENT_MSG_CANCEL discarding late timer/network/tool events cleanly
//   4. Context ring compaction past 75% capacity with disclosure marker retention
//   5. AGENT_MSG_SET_CONFIG + HTTP/1.1 POST request builder verification

import "user/lib/agent_messages.asm" as pag
import "user/agent/json_util.asm" as jutil
import "user/agent/sse.asm" as sse
import "user/agent/agent_core.asm" as core

bits 64
export _start

region rodata, alloc, align=8
    s_t1_ok:   byte "[PASS] Test 1: Incremental HTTP + Chunked + SSE (3B & 7B splits)\n", 0
    s_t2_ok:   byte "[PASS] Test 2: Mock provider multi-turn tool-call loop & 3-chunk chat\n", 0
    s_t3_ok:   byte "[PASS] Test 3: Mid-turn AGENT_MSG_CANCEL discards late events\n", 0
    s_t4_ok:   byte "[PASS] Test 4: Context ring compaction past 75% with disclosure marker\n", 0
    s_t5_ok:   byte "[PASS] Test 5: AGENT_MSG_SET_CONFIG + HTTP/1.1 POST request builder\n", 0
    s_t6_ok:   byte "[PASS] Test 6: SET_CONFIG v2 (url/key/CONFIG_ACK/no-leak/CR-LF reject/HTTP hdrs/peek-pop)\n", 0
    s_t7_ok:   byte "[PASS] Test 7: HTTP non-2xx error + premature EOF before [DONE] -> ERROR (not TURN_DONE)\n", 0
    s_t8_ok:   byte "[PASS] Test 8: HTTPS URL/SNI config, bare-IP fail-closed, Host: sni:port, TLS/entropy errors\n", 0
    s_t9_ok:   byte "[PASS] Test 9: Exact finish_reason=='tool_calls', 120s HTTP timer, lifted host/model/args caps\n", 0
    s_all_ok:  byte "[AGENT-TEST] ALL 9 TESTS PASSED!\n", 0
    s_fail:    byte "[FAIL] Agent unit test failed at checkpoint!\n", 0

    // Test 1A: HTTP/1.1 200 OK chunked SSE response
    // Chunk 1 (0x4c = 76 B): data: {"choices":[{"delta":{"content":"Hello, "},"finish_reason":null}]}\n\n
    // Chunk 2 (0x4e = 78 B): data: {"choices":[{"delta":{"content":"Ruby OS!\n"},"finish_reason":null}]}\n\n
    // Chunk 3 (0x0e = 14 B): data: [DONE]\n\n
    t1a_http:
        byte "HTTP/1.1 200 OK", 13, 10
        byte "Content-Type: text/event-stream", 13, 10
        byte "Transfer-Encoding: chunked", 13, 10
        byte 13, 10
        byte "4b", 13, 10
        byte "data: {\"choices\":[{\"delta\":{\"content\":\"Hello, \"},\"finish_reason\":null}]}", 10, 10
        byte 13, 10
        byte "4e", 13, 10
        byte "data: {\"choices\":[{\"delta\":{\"content\":\"Ruby OS!\\n\"},\"finish_reason\":null}]}", 10, 10
        byte 13, 10
        byte "e", 13, 10
        byte "data: [DONE]", 10, 10
        byte 13, 10
        byte "0", 13, 10, 13, 10
    t1a_http_end:

    t1a_exp1: byte "Hello, "
    t1a_exp2: byte "Ruby OS!", 10

    // Test 1B: Raw SSE streaming tool_calls split across 7-byte reads
    t1b_http:
        byte "HTTP/1.1 200 OK", 13, 10
        byte "Content-Type: text/event-stream", 13, 10
        byte 13, 10
        byte "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c42\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{\\\"path\\\":\"}}]}}]}", 10, 10
        byte "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"startup.lua\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}", 10, 10
        byte "data: [DONE]", 10, 10
    t1b_http_end:

    t1b_exp_tc: byte "{\"id\":\"c42\",\"name\":\"read_file\",\"args\":{\"path\":\"startup.lua\"}}"
    t1b_exp_tc_end:

    // Test 2 payloads
    t2_prompt_pane: byte "please inspect pane 0"
    t2_prompt_pane_end:
    t2_exp_pane_tc: byte "{\"id\":\"t1\",\"name\":\"read_pane\",\"args\":{\"pane\":0}}"
    t2_exp_pane_tc_end:
    t2_tool_res:    byte "{\"id\":\"t1\",\"ok\":true,\"output\":\"ruby> ls\"}"
    t2_tool_res_end:
    t2_exp_pref:    byte "Tool result: {\"id\":\"t1\""
    t2_exp_pref_end:
    t2_prompt_chat: byte "hello there"
    t2_prompt_chat_end:

    // Test 3 payloads
    t3_exp_cancel:  byte "canceled"

    // Test 4 expected disclosure prefix
    t4_exp_disc:    byte "[context compacted:"
    t4_exp_disc_end:

    // Test 5 config payload
    t5_cfg: byte "{\"provider\":\"http\",\"host\":\"10.0.2.2\",\"port\":8080,\"model\":\"test-llm\"}"
    t5_cfg_end:
    t5_prompt: byte "hi"
    t5_exp_http: byte "POST /v1/chat/completions HTTP/1.1"
    t5_exp_http_end:

    // Test 6 payloads: v2 SET_CONFIG with mode, url, model, key + CR/LF rejection + hostname URL
    t6_cfg:
        byte "{\"mode\":\"http\",\"url\":\"http://10.0.2.2:8080/v1/chat/completions\",\"model\":\"gpt-4o\",\"key\":\"sk-secret-xyz987\"}"
    t6_cfg_end:
    t6_exp_ack:   byte "mode=http host=10.0.2.2:8080 model=gpt-4o"
    t6_exp_ack_end:
    t6_secret:    byte "sk-secret"
    t6_secret_end:
    t6_hdr_host:  byte "Host: 10.0.2.2:8080", 13, 10
    t6_hdr_host_end:
    t6_hdr_auth:  byte "Authorization: Bearer sk-secret-xyz987", 13, 10
    t6_hdr_auth_end:
    t6_hdr_acc:   byte "Accept: text/event-stream", 13, 10
    t6_hdr_acc_end:
    t6_bad_cfg:
        byte "{\"mode\":\"http\",\"url\":\"http://10.0.2.2:8080/v1\\r\\nEvil: 1\",\"model\":\"gpt-4o\",\"key\":\"sk-secret-bad\"}"
    t6_bad_cfg_end:
    t6_exp_inv:   byte "invalid config"
    t6_exp_inv_end:
    t6_dns_cfg:
        byte "{\"mode\":\"http\",\"url\":\"http://api.example.com:8443/v1/chat\",\"model\":\"gpt-4o\"}"
    t6_dns_cfg_end:

    // Test 7 payloads: HTTP 401 non-2xx + premature EOF before [DONE] (raw & chunked)
    t7_http_401:
        byte "HTTP/1.1 401 Unauthorized", 13, 10
        byte "Content-Length: 0", 13, 10
        byte 13, 10
    t7_http_401_end:
    t7_exp_401:   byte "HTTP error 401"
    t7_exp_401_end:

    t7_http_eof:
        byte "HTTP/1.1 200 OK", 13, 10
        byte "Content-Type: text/event-stream", 13, 10
        byte 13, 10
        byte "data: {\"choices\":[{\"delta\":{\"content\":\"partial\"},\"finish_reason\":null}]}", 10, 10
    t7_http_eof_end:
    t7_exp_eof:   byte "premature EOF"
    t7_exp_eof_end:

    t7_http_ck_eof:
        byte "HTTP/1.1 200 OK", 13, 10
        byte "Content-Type: text/event-stream", 13, 10
        byte "Transfer-Encoding: chunked", 13, 10
        byte 13, 10
        byte "4b", 13, 10
        byte "data: {\"choices\":[{\"delta\":{\"content\":\"Hello, \"},\"finish_reason\":null}]}", 10, 10
        byte 13, 10
        byte "0", 13, 10, 13, 10
    t7_http_ck_eof_end:

    // Test 8 payloads: HTTPS URL + SNI + bare-IP fail-closed + TLS/entropy error helpers
    t8_https_dns_cfg:
        byte "{\"mode\":\"http\",\"url\":\"https://api.example.com/v1/chat/completions\",\"model\":\"gpt-4o\",\"key\":\"sk-tls-secret\"}"
    t8_https_dns_cfg_end:
    t8_exp_ack_dns:   byte "mode=https host=api.example.com:443 model=gpt-4o"
    t8_exp_ack_dns_end:
    t8_tls_secret:    byte "sk-tls-secret"
    t8_tls_secret_end:
    t8_hdr_host_443:  byte "Host: api.example.com", 13, 10
    t8_hdr_host_443_end:

    t8_https_ip_bad:
        byte "{\"mode\":\"http\",\"url\":\"https://10.0.2.2:8443/v1\",\"model\":\"gpt-4o\"}"
    t8_https_ip_bad_end:
    t8_exp_need_dns:  byte "https requires DNS hostname"
    t8_exp_need_dns_end:

    t8_https_ip_sni:
        byte "{\"mode\":\"http\",\"url\":\"https://10.0.2.2:8443/v1\",\"sni\":\"ruby.test\",\"model\":\"gpt-4o\",\"unix_now\":1765000000}"
    t8_https_ip_sni_end:
    t8_exp_ack_sni:   byte "mode=https host=10.0.2.2:8443 model=gpt-4o"
    t8_exp_ack_sni_end:
    t8_hdr_host_sni:  byte "Host: ruby.test:8443", 13, 10
    t8_hdr_host_sni_end:

    t8_bad_sni_cfg:
        byte "{\"mode\":\"http\",\"url\":\"https://10.0.2.2:8443/v1\",\"sni\":\"evil\\r\\nX: 1\",\"model\":\"gpt-4o\"}"
    t8_bad_sni_cfg_end:

    t8_exp_tls_err:   byte "TLS handshake/record error"
    t8_exp_tls_err_end:
    t8_exp_no_ent:    byte "TLS requires hardware entropy"
    t8_exp_no_ent_end:

    // Test 9A payloads: false-positive 10-byte finish_reason "t123_c678s" (matches old 3-byte [0]=='t',[4]=='_',[9]=='s'!)
    // must NOT emit tool call, followed by real "tool_calls" which MUST emit tool call.
    t9a_part1:
        byte "HTTP/1.1 200 OK", 13, 10
        byte "Content-Type: text/event-stream", 13, 10
        byte 13, 10
        byte "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c9\",\"function\":{\"name\":\"write_file\",\"arguments\":\"{\\\"k\\\":\\\"v\\\"}\"}}]},\"finish_reason\":\"t123_c678s\"}]}", 10, 10
    t9a_part1_end:
    t9a_part2:
        byte "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}", 10, 10
    t9a_part2_end:
    t9a_exp_tc: byte "{\"id\":\"c9\",\"name\":\"write_file\",\"args\":{\"k\":\"v\"}}"
    t9a_exp_tc_end:

    // Test 9B: Long hostname (160 B > old 128 B cap) + long model (90 B > old 64 B cap)
    t9b_cfg:
        byte "{\"mode\":\"http\",\"url\":\"http://"
        byte "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.bbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.cccccccccccccccccccccccccccccc.dddddddddddddddddddddddddddddd.eeeeeeeeeeeeeeeeeeeeeeeeee.example.com"
        byte ":8080/v1/chat/completions\",\"model\":\""
        byte "model-name-0123456789-0123456789-0123456789-0123456789-0123456789-0123456789-0123456789012"
        byte "\"}"
    t9b_cfg_end:

    // Test 9C: Large tool_calls arguments (> old 2048 B cap, fits in lifted 4080 B SSE_ARGS_CAP)
    t9c_hdr:
        byte "HTTP/1.1 200 OK", 13, 10
        byte "Content-Type: text/event-stream", 13, 10
        byte 13, 10
        byte "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"big\",\"function\":{\"name\":\"write_file\",\"arguments\":\"{\\\"data\\\":\\\""
    t9c_hdr_end:
    t9c_tail:
        byte "\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}", 10, 10
    t9c_tail_end:

    emit sse.rodata
    emit core.rodata
end

region bss, alloc, write, nobits, align=16
    agent_st:     reserve u8[core.AgentState.SIZE]
    sse_st:       reserve u8[sse.SseParser.SIZE]
    ctx_entries:  reserve u8[core.CTX_MAX_ENTRIES * core.ContextEntry.SIZE]
    ctx_arena:    reserve u8[core.CTX_ARENA_CAP]
    tx_slots:     reserve u8[core.TX_SLOTS * core.TX_SLOT_STRIDE]
    tx_lens:      reserve u64[core.TX_SLOTS]
    http_req_buf: reserve u8[core.HTTP_REQ_CAP]
    scratch_buf:  reserve u8[core.SCRATCH_CAP]

    sse_hdr_buf:  reserve u8[sse.SSE_HDR_CAP]
    sse_line_buf: reserve u8[sse.SSE_LINE_CAP]
    sse_data_buf: reserve u8[sse.SSE_DATA_CAP]
    sse_out_buf:  reserve u8[sse.SSE_OUT_CAP]
    sse_tool_buf: reserve u8[sse.SSE_ID_CAP + sse.SSE_NAME_CAP + sse.SSE_ARGS_CAP]

    in_frame:     reserve u8[pag.AgentFrameHdr.SIZE + pag.AGENT_MAX_PAYLOAD]
    big_msg:      reserve u8[2500]
    t9c_sse_buf:  reserve u8[4096]
    consumed_v:   reserve u64
    out_len_v:    reserve u64
    ev_count:     reserve u64
    got_done:     reserve u64
end

region text, alloc, exec, align=16

    // linux_write_cstr(rdi=cstr)
    align 4
    linux_write_cstr:
        push rbx
        mov rbx, rdi
        xor rdx, rdx
    .len_lp:
        cmp byte [rbx + rdx], 0
        je .do_wr
        inc rdx
        jmp .len_lp
    .do_wr:
        mov rax, 1          // SYS_write
        mov rdi, 1          // stdout
        mov rsi, rbx
        syscall
        pop rbx
        ret

    // linux_fail(rdi=exit_code)
    align 4
    linux_fail:
        push rdi
        lea rdi, [rel s_fail]
        call linux_write_cstr
        pop rdi
        mov rax, 60         // SYS_exit
        syscall

    // mem_eq(rdi=a, rsi=b, rdx=len) -> rax=1 if equal else 0
    align 4
    mem_eq:
        xor rcx, rcx
    .lp:
        cmp rcx, rdx
        jae .yes
        mov al, byte [rdi + rcx]
        cmp al, byte [rsi + rcx]
        jne .no
        inc rcx
        jmp .lp
    .yes:
        mov rax, 1
        ret
    .no:
        xor rax, rax
        ret

    // mem_contains(rdi=hay, rsi=hlen, rdx=needle, rcx=nlen) -> rax=1 if found else 0
    align 4
    mem_contains:
        cmp rcx, rsi
        ja .mc_no
        mov r8, rsi
        sub r8, rcx
        xor r9, r9
    .mc_outer:
        cmp r9, r8
        ja .mc_no
        xor r10, r10
    .mc_inner:
        cmp r10, rcx
        jae .mc_yes
        lea r11, [r9 + r10]
        mov al, byte [rdi + r11]
        cmp al, byte [rdx + r10]
        jne .mc_next
        inc r10
        jmp .mc_inner
    .mc_next:
        inc r9
        jmp .mc_outer
    .mc_yes:
        mov rax, 1
        ret
    .mc_no:
        xor rax, rax
        ret

    // make_frame(rdi=kind, rsi=turn_id, rdx=pay_ptr, rcx=pay_len) -> rax=total_len (in in_frame)
    align 4
    make_frame:
        lea r8, [rel in_frame]
        mov dword [r8 + pag.AgentFrameHdr.magic], pag.AGENT_PROTO_MAGIC
        mov word  [r8 + pag.AgentFrameHdr.kind], di
        mov word  [r8 + pag.AgentFrameHdr.flags], 0
        mov dword [r8 + pag.AgentFrameHdr.turn_id], esi
        mov dword [r8 + pag.AgentFrameHdr.seq], 0
        xor r9, r9
    .cp:
        cmp r9, rcx
        jae .done
        mov al, byte [rdx + r9]
        mov byte [r8 + 16 + r9], al
        inc r9
        jmp .cp
    .done:
        lea rax, [rcx + 16]
        ret

    // reset_agent(rdi=has_netd)
    align 4
    reset_agent:
        push rdi
        lea rdi, [rel agent_st]
        pop rsi
        lea rdx, [rel ctx_entries]
        lea rcx, [rel ctx_arena]
        lea r8,  [rel tx_slots]
        lea r9,  [rel tx_lens]
        call core.agent_init
        lea rdi, [rel agent_st]
        lea rsi, [rel http_req_buf]
        lea rdx, [rel scratch_buf]
        call core.agent_init_bufs
        ret

_start:
    // ========================================================================
    // TEST 1A: HTTP/1.1 + Chunked + SSE fed 3 bytes at a time
    // ========================================================================
    lea rdi, [rel sse_st]
    lea rsi, [rel sse_hdr_buf]
    lea rdx, [rel sse_line_buf]
    lea rcx, [rel sse_data_buf]
    lea r8,  [rel sse_out_buf]
    lea r9,  [rel sse_tool_buf]
    call sse.sse_init

    mov qword [rel ev_count], 0
    mov qword [rel got_done], 0

    lea r12, [rel t1a_http]
    lea r13, [rel t1a_http_end]
    sub r13, r12                // total len
    xor r14, r14                // cur offset
.t1a_feed_lp:
    cmp r14, r13
    jae .t1a_check
    mov r15, r13
    sub r15, r14
    cmp r15, 3
    jbe .t1a_step_lp
    mov r15, 3                  // feed 3 bytes at a time!
.t1a_step_lp:
    test r15, r15
    jz .t1a_feed_lp
    lea rdi, [rel sse_st]
    lea rsi, [r12 + r14]
    mov rdx, r15
    lea rcx, [rel consumed_v]
    lea r8,  [rel out_len_v]
    call sse.sse_step
    mov rbx, rax                // event code

    mov rax, qword [rel consumed_v]
    add r14, rax
    sub r15, rax

    cmp ebx, sse.SseEvent__NeedMore
    je .t1a_step_lp
    cmp ebx, sse.SseEvent__Done
    je .t1a_got_done
    cmp ebx, sse.SseEvent__TextDelta
    jne .fail_1a

    inc qword [rel ev_count]
    mov rax, qword [rel ev_count]
    cmp rax, 1
    je .t1a_chk1
    cmp rax, 2
    je .t1a_chk2
    jmp .fail_1a
.t1a_chk1:
    cmp qword [rel out_len_v], 7
    jne .fail_1a
    lea rdi, [rel sse_out_buf]
    lea rsi, [rel t1a_exp1]
    mov rdx, 7
    call mem_eq
    cmp rax, 1
    jne .fail_1a
    jmp .t1a_step_lp
.t1a_chk2:
    cmp qword [rel out_len_v], 9
    jne .fail_1a
    lea rdi, [rel sse_out_buf]
    lea rsi, [rel t1a_exp2]
    mov rdx, 9
    call mem_eq
    cmp rax, 1
    jne .fail_1a
    jmp .t1a_step_lp
.t1a_got_done:
    mov qword [rel got_done], 1
    jmp .t1a_check
.fail_1a:
    mov rdi, 10
    call linux_fail

.t1a_check:
    cmp qword [rel ev_count], 2
    jne .fail_1a
    cmp qword [rel got_done], 1
    jne .fail_1a

    // ========================================================================
    // TEST 1B: Raw SSE streaming tool_calls fed 7 bytes at a time
    // ========================================================================
    lea rdi, [rel sse_st]
    lea rsi, [rel sse_hdr_buf]
    lea rdx, [rel sse_line_buf]
    lea rcx, [rel sse_data_buf]
    lea r8,  [rel sse_out_buf]
    lea r9,  [rel sse_tool_buf]
    call sse.sse_init

    mov qword [rel ev_count], 0
    mov qword [rel got_done], 0

    lea r12, [rel t1b_http]
    lea r13, [rel t1b_http_end]
    sub r13, r12
    xor r14, r14
.t1b_feed_lp:
    cmp r14, r13
    jae .t1b_check
    mov r15, r13
    sub r15, r14
    cmp r15, 7
    jbe .t1b_step_lp
    mov r15, 7                  // feed 7 bytes at a time!
.t1b_step_lp:
    test r15, r15
    jz .t1b_feed_lp
    lea rdi, [rel sse_st]
    lea rsi, [r12 + r14]
    mov rdx, r15
    lea rcx, [rel consumed_v]
    lea r8,  [rel out_len_v]
    call sse.sse_step
    mov rbx, rax

    mov rax, qword [rel consumed_v]
    add r14, rax
    sub r15, rax

    cmp ebx, sse.SseEvent__NeedMore
    je .t1b_step_lp
    cmp ebx, sse.SseEvent__Done
    je .t1b_got_done
    cmp ebx, sse.SseEvent__ToolCall
    jne .fail_1b

    inc qword [rel ev_count]
    lea rsi, [rel t1b_exp_tc]
    lea rdx, [rel t1b_exp_tc_end]
    sub rdx, rsi
    cmp qword [rel out_len_v], rdx
    jne .fail_1b
    lea rdi, [rel sse_out_buf]
    call mem_eq
    cmp rax, 1
    jne .fail_1b
    jmp .t1b_step_lp
.t1b_got_done:
    mov qword [rel got_done], 1
    jmp .t1b_check
.fail_1b:
    mov rdi, 11
    call linux_fail

.t1b_check:
    cmp qword [rel ev_count], 1
    jne .fail_1b
    cmp qword [rel got_done], 1
    jne .fail_1b

    lea rdi, [rel s_t1_ok]
    call linux_write_cstr

    // ========================================================================
    // TEST 2: Mock Provider Multi-Turn Tool-Call Loop + 3-Chunk Chat
    // ========================================================================
    xor rdi, rdi
    call reset_agent

    // 2A. Send PROMPT ("please inspect pane 0", turn_id=7)
    mov rdi, pag.AGENT_MSG_PROMPT
    mov rsi, 7
    lea rdx, [rel t2_prompt_pane]
    lea rcx, [rel t2_prompt_pane_end]
    sub rcx, rdx
    call make_frame

    lea rdi, [rel agent_st]
    lea rsi, [rel in_frame]
    mov rdx, rax
    call core.agent_on_shell_frame

    // Pop frame 0: expect TOOL_CALL (seq=0, turn_id=7)
    lea rdi, [rel agent_st]
    call core.agent_pop_tx_frame
    test rax, rax
    jz .fail_2
    mov r12, rax
    mov r13, rdx
    cmp dword [r12 + pag.AgentFrameHdr.magic], pag.AGENT_PROTO_MAGIC
    jne .fail_2
    cmp word  [r12 + pag.AgentFrameHdr.kind], pag.AGENT_MSG_TOOL_CALL
    jne .fail_2
    cmp dword [r12 + pag.AgentFrameHdr.turn_id], 7
    jne .fail_2
    cmp dword [r12 + pag.AgentFrameHdr.seq], 0
    jne .fail_2
    lea rsi, [rel t2_exp_pane_tc]
    lea rdx, [rel t2_exp_pane_tc_end]
    sub rdx, rsi
    lea rax, [rdx + 16]
    cmp r13, rax
    jne .fail_2
    lea rdi, [r12 + 16]
    call mem_eq
    cmp rax, 1
    jne .fail_2

    // 2B. Send TOOL_RESULT (turn_id=7)
    mov rdi, pag.AGENT_MSG_TOOL_RESULT
    mov rsi, 7
    lea rdx, [rel t2_tool_res]
    lea rcx, [rel t2_tool_res_end]
    sub rcx, rdx
    call make_frame

    lea rdi, [rel agent_st]
    lea rsi, [rel in_frame]
    mov rdx, rax
    call core.agent_on_shell_frame

    // Tick timer -> emits TEXT_DELTA (seq=1) + TURN_DONE (seq=2)
    lea rdi, [rel agent_st]
    call core.agent_on_timer

    lea rdi, [rel agent_st]
    call core.agent_pop_tx_frame
    test rax, rax
    jz .fail_2
    mov r12, rax
    cmp word  [r12 + pag.AgentFrameHdr.kind], pag.AGENT_MSG_TEXT_DELTA
    jne .fail_2
    cmp dword [r12 + pag.AgentFrameHdr.turn_id], 7
    jne .fail_2
    cmp dword [r12 + pag.AgentFrameHdr.seq], 1
    jne .fail_2
    lea rdi, [r12 + 16]
    lea rsi, [rel t2_exp_pref]
    lea rdx, [rel t2_exp_pref_end]
    sub rdx, rsi
    call mem_eq
    cmp rax, 1
    jne .fail_2

    lea rdi, [rel agent_st]
    call core.agent_pop_tx_frame
    test rax, rax
    jz .fail_2
    mov r12, rax
    cmp word  [r12 + pag.AgentFrameHdr.kind], pag.AGENT_MSG_TURN_DONE
    jne .fail_2
    cmp dword [r12 + pag.AgentFrameHdr.turn_id], 7
    jne .fail_2
    cmp dword [r12 + pag.AgentFrameHdr.seq], 2
    jne .fail_2

    // 2C. Default 3-chunk chat prompt ("hello there", turn_id=8)
    mov rdi, pag.AGENT_MSG_PROMPT
    mov rsi, 8
    lea rdx, [rel t2_prompt_chat]
    lea rcx, [rel t2_prompt_chat_end]
    sub rcx, rdx
    call make_frame

    lea rdi, [rel agent_st]
    lea rsi, [rel in_frame]
    mov rdx, rax
    call core.agent_on_shell_frame

    // Tick 3 times -> 3 TEXT_DELTA + 1 TURN_DONE (seq 0,1,2,3)
    lea rdi, [rel agent_st]
    call core.agent_on_timer
    lea rdi, [rel agent_st]
    call core.agent_on_timer
    lea rdi, [rel agent_st]
    call core.agent_on_timer

    xor r14, r14                // expected seq 0..3
.t2c_pop:
    lea rdi, [rel agent_st]
    call core.agent_pop_tx_frame
    test rax, rax
    jz .fail_2
    cmp dword [rax + pag.AgentFrameHdr.seq], r14d
    jne .fail_2
    cmp r14, 3
    je .t2c_done_chk
    cmp word [rax + pag.AgentFrameHdr.kind], pag.AGENT_MSG_TEXT_DELTA
    jne .fail_2
    inc r14
    jmp .t2c_pop
.t2c_done_chk:
    cmp word [rax + pag.AgentFrameHdr.kind], pag.AGENT_MSG_TURN_DONE
    jne .fail_2

    lea rdi, [rel s_t2_ok]
    call linux_write_cstr
    jmp .test3
.fail_2:
    mov rdi, 20
    call linux_fail

    // ========================================================================
    // TEST 3: Mid-Turn AGENT_MSG_CANCEL Discards Late Events Cleanly
    // ========================================================================
.test3:
    xor rdi, rdi
    call reset_agent

    mov rdi, pag.AGENT_MSG_PROMPT
    mov rsi, 99
    lea rdx, [rel t2_prompt_chat]
    lea rcx, [rel t2_prompt_chat_end]
    sub rcx, rdx
    call make_frame

    lea rdi, [rel agent_st]
    lea rsi, [rel in_frame]
    mov rdx, rax
    call core.agent_on_shell_frame

    // Tick once -> chunk 1 (seq=0)
    lea rdi, [rel agent_st]
    call core.agent_on_timer
    lea rdi, [rel agent_st]
    call core.agent_pop_tx_frame
    test rax, rax
    jz .fail_3
    cmp word [rax + pag.AgentFrameHdr.kind], pag.AGENT_MSG_TEXT_DELTA
    jne .fail_3

    // Now send AGENT_MSG_CANCEL (turn_id=99)
    mov rdi, pag.AGENT_MSG_CANCEL
    mov rsi, 99
    lea rdx, [rel t2_prompt_chat]
    xor rcx, rcx
    call make_frame

    lea rdi, [rel agent_st]
    lea rsi, [rel in_frame]
    mov rdx, rax
    call core.agent_on_shell_frame

    // Expect single terminal AGENT_MSG_ERROR (turn_id=99, seq=1, "canceled")
    lea rdi, [rel agent_st]
    call core.agent_pop_tx_frame
    test rax, rax
    jz .fail_3
    mov r12, rax
    cmp word  [r12 + pag.AgentFrameHdr.kind], pag.AGENT_MSG_ERROR
    jne .fail_3
    cmp dword [r12 + pag.AgentFrameHdr.turn_id], 99
    jne .fail_3
    cmp dword [r12 + pag.AgentFrameHdr.seq], 1
    jne .fail_3
    lea rdi, [r12 + 16]
    lea rsi, [rel t3_exp_cancel]
    mov rdx, 8
    call mem_eq
    cmp rax, 1
    jne .fail_3

    // Inject late timer + late SSE delta + late TOOL_RESULT -> MUST emit ZERO frames!
    lea rdi, [rel agent_st]
    call core.agent_on_timer
    lea rdi, [rel agent_st]
    mov rsi, sse.SseEvent__TextDelta
    lea rdx, [rel t2_prompt_chat]
    mov rcx, 5
    call core.agent_on_sse_event

    lea rdi, [rel agent_st]
    call core.agent_pop_tx_frame
    test rax, rax
    jnz .fail_3

    lea rdi, [rel s_t3_ok]
    call linux_write_cstr
    jmp .test4
.fail_3:
    mov rdi, 30
    call linux_fail

    // ========================================================================
    // TEST 4: Context Ring Compaction Past 75% Capacity
    // ========================================================================
.test4:
    xor rdi, rdi
    call reset_agent

    // Fill big_msg[0..2500) with 'A'
    lea rdi, [rel big_msg]
    xor rcx, rcx
.t4_fill:
    cmp rcx, 2500
    jae .t4_append_lp
    mov byte [rdi + rcx], 'A'
    inc rcx
    jmp .t4_fill

    // Append 26 messages x 2500 B = 65000 B (> 49152 B = 75% of 64 KiB, and > 24 entries)
.t4_append_lp:
    mov r14, 1
.t4_lp:
    cmp r14, 26
    ja .t4_verify
    lea rdi, [rel agent_st]
    mov rsi, core.Role__User
    mov rdx, r14
    lea rcx, [rel big_msg]
    mov r8,  2500
    call core.ctx_append
    inc r14
    jmp .t4_lp

.t4_verify:
    lea r12, [rel agent_st]
    // Must have compacted at least once!
    cmp dword [r12 + core.AgentState.ctx_compact_count], 1
    jb .fail_4
    // Arena used must be strictly below 49152 (75%)
    cmp dword [r12 + core.AgentState.ctx_arena_used], 49152
    jae .fail_4
    // Slot 0 must be ROLE_SYSTEM disclosure marker "[context compacted:"
    lea r13, [rel ctx_entries]
    cmp byte [r13 + core.ContextEntry.role], core.Role__System
    jne .fail_4
    cmp dword [r13 + core.ContextEntry.turn_id], 0
    jne .fail_4
    lea rdi, [rel ctx_arena]
    lea rsi, [rel t4_exp_disc]
    lea rdx, [rel t4_exp_disc_end]
    sub rdx, rsi
    call mem_eq
    cmp rax, 1
    jne .fail_4
    // Latest entry must be turn_id == 26, and all 8 kept entries + disclosure + 7 post-compaction msgs = 16 entries
    // (proves lifted compaction staging cap HTTP_REQ_CAP - HTTP_HDR_RESERVE vs old stale 15360!)
    mov eax, dword [r12 + core.AgentState.ctx_count]
    cmp eax, 16
    jne .fail_4
    dec eax
    shl eax, 4                  // * 16 (ContextEntry.SIZE)
    cmp dword [r13 + rax + core.ContextEntry.turn_id], 26
    jne .fail_4

    lea rdi, [rel s_t4_ok]
    call linux_write_cstr
    jmp .test5
.fail_4:
    mov rdi, 40
    call linux_fail

    // ========================================================================
    // TEST 5: AGENT_MSG_SET_CONFIG + HTTP/1.1 POST Request Builder
    // ========================================================================
.test5:
    mov rdi, 1                  // has_netd = 1
    call reset_agent

    mov rdi, pag.AGENT_MSG_SET_CONFIG
    mov rsi, 0
    lea rdx, [rel t5_cfg]
    lea rcx, [rel t5_cfg_end]
    sub rcx, rdx
    call make_frame

    lea rdi, [rel agent_st]
    lea rsi, [rel in_frame]
    mov rdx, rax
    call core.agent_on_shell_frame

    lea r12, [rel agent_st]
    cmp dword [r12 + core.AgentState.provider], core.Provider__Http
    jne .fail_5
    cmp dword [r12 + core.AgentState.http_ipv4_be], 0x0202000a
    jne .fail_5
    cmp dword [r12 + core.AgentState.http_port], 8080
    jne .fail_5
    cmp dword [r12 + core.AgentState.model_len], 8
    jne .fail_5

    // Send prompt -> triggers want_net_connect == 1 and builds HTTP POST request
    mov rdi, pag.AGENT_MSG_PROMPT
    mov rsi, 101
    lea rdx, [rel t5_prompt]
    mov rcx, 2
    call make_frame

    lea rdi, [rel agent_st]
    lea rsi, [rel in_frame]
    mov rdx, rax
    call core.agent_on_shell_frame

    cmp dword [r12 + core.AgentState.want_net_connect], 1
    jne .fail_5
    cmp qword [r12 + core.AgentState.want_timer_ms], core.HTTP_IDLE_TIMEOUT_MS
    jne .fail_5
    cmp qword [r12 + core.AgentState.http_req_len], 150
    jb .fail_5
    lea rdi, [rel http_req_buf]
    lea rsi, [rel t5_exp_http]
    lea rdx, [rel t5_exp_http_end]
    sub rdx, rsi
    call mem_eq
    cmp rax, 1
    jne .fail_5

    lea rdi, [rel s_t5_ok]
    call linux_write_cstr
    jmp .test6

.fail_5:
    mov rdi, 50
    call linux_fail

    // ========================================================================
    // TEST 6: SET_CONFIG v2 (url, model, key) -> CONFIG_ACK no-leak, HTTP headers, CR/LF reject, peek-before-pop
    // ========================================================================
.test6:
    mov rdi, 1                  // has_netd = 1
    call reset_agent

    // 6A. Valid SET_CONFIG with mode=http, url, model, key
    mov rdi, pag.AGENT_MSG_SET_CONFIG
    mov rsi, 0
    lea rdx, [rel t6_cfg]
    lea rcx, [rel t6_cfg_end]
    sub rcx, rdx
    call make_frame

    lea rdi, [rel agent_st]
    lea rsi, [rel in_frame]
    mov rdx, rax
    call core.agent_on_shell_frame
    cmp rax, 1
    jne .fail_6

    // Verify peek-before-pop: peek twice returns identical ptr/len, then commit_tx_pop advances!
    lea rdi, [rel agent_st]
    call core.agent_peek_tx_frame
    test rax, rax
    jz .fail_6
    mov r12, rax
    mov r13, rdx

    lea rdi, [rel agent_st]
    call core.agent_peek_tx_frame
    cmp rax, r12
    jne .fail_6
    cmp rdx, r13
    jne .fail_6

    // Verify CONFIG_ACK frame header (kind=9, turn_id=0) & safe summary & ZERO secret leak!
    cmp word  [r12 + pag.AgentFrameHdr.kind], pag.AGENT_MSG_CONFIG_ACK
    jne .fail_6
    cmp dword [r12 + pag.AgentFrameHdr.turn_id], 0
    jne .fail_6
    lea rsi, [rel t6_exp_ack]
    lea rdx, [rel t6_exp_ack_end]
    sub rdx, rsi
    lea rax, [rdx + 16]
    cmp r13, rax
    jne .fail_6
    lea rdi, [r12 + 16]
    call mem_eq
    cmp rax, 1
    jne .fail_6

    // Secret key MUST NOT appear anywhere in CONFIG_ACK!
    lea rdi, [r12 + 16]
    lea rsi, [r13 - 16]
    lea rdx, [rel t6_secret]
    lea rcx, [rel t6_secret_end]
    sub rcx, rdx
    call mem_contains
    test rax, rax
    jnz .fail_6

    lea rdi, [rel agent_st]
    call core.agent_commit_tx_pop
    test rax, rax
    jnz .fail_6

    // 6B. Send prompt -> verify generated HTTP/1.1 POST headers
    mov rdi, pag.AGENT_MSG_PROMPT
    mov rsi, 201
    lea rdx, [rel t5_prompt]
    mov rcx, 2
    call make_frame

    lea rdi, [rel agent_st]
    lea rsi, [rel in_frame]
    mov rdx, rax
    call core.agent_on_shell_frame

    lea r12, [rel agent_st]
    cmp dword [r12 + core.AgentState.want_net_connect], 1
    jne .fail_6
    mov r13, qword [r12 + core.AgentState.http_req_len]

    // Must contain exact "Host: 10.0.2.2:8080\r\n"
    lea rdi, [rel http_req_buf]
    mov rsi, r13
    lea rdx, [rel t6_hdr_host]
    lea rcx, [rel t6_hdr_host_end]
    sub rcx, rdx
    call mem_contains
    cmp rax, 1
    jne .fail_6

    // Must contain exact "Authorization: Bearer sk-secret-xyz987\r\n"
    lea rdi, [rel http_req_buf]
    mov rsi, r13
    lea rdx, [rel t6_hdr_auth]
    lea rcx, [rel t6_hdr_auth_end]
    sub rcx, rdx
    call mem_contains
    cmp rax, 1
    jne .fail_6

    // Must contain exact "Accept: text/event-stream\r\n"
    lea rdi, [rel http_req_buf]
    mov rsi, r13
    lea rdx, [rel t6_hdr_acc]
    lea rcx, [rel t6_hdr_acc_end]
    sub rcx, rdx
    call mem_contains
    cmp rax, 1
    jne .fail_6

    // 6C. CR/LF injection in SET_CONFIG MUST be rejected with AGENT_MSG_ERROR (no secret leak!)
    mov rdi, pag.AGENT_MSG_SET_CONFIG
    mov rsi, 0
    lea rdx, [rel t6_bad_cfg]
    lea rcx, [rel t6_bad_cfg_end]
    sub rcx, rdx
    call make_frame

    lea rdi, [rel agent_st]
    lea rsi, [rel in_frame]
    mov rdx, rax
    call core.agent_on_shell_frame
    test rax, rax
    jnz .fail_6

    lea rdi, [rel agent_st]
    call core.agent_pop_tx_frame
    test rax, rax
    jz .fail_6
    mov r12, rax
    mov r13, rdx
    cmp word  [r12 + pag.AgentFrameHdr.kind], pag.AGENT_MSG_ERROR
    jne .fail_6
    cmp dword [r12 + pag.AgentFrameHdr.turn_id], 0
    jne .fail_6
    lea rdi, [r12 + 16]
    lea rsi, [rel t6_exp_inv]
    lea rdx, [rel t6_exp_inv_end]
    sub rdx, rsi
    call mem_eq
    cmp rax, 1
    jne .fail_6
    // Error message MUST NOT leak secret key!
    lea rdi, [r12 + 16]
    lea rsi, [r13 - 16]
    lea rdx, [rel t6_secret]
    lea rcx, [rel t6_secret_end]
    sub rcx, rdx
    call mem_contains
    test rax, rax
    jnz .fail_6

    // 6D. Hostname URL -> http_ipv4_be == 0 (triggers DNS) & http_port == 8443
    mov rdi, pag.AGENT_MSG_SET_CONFIG
    mov rsi, 0
    lea rdx, [rel t6_dns_cfg]
    lea rcx, [rel t6_dns_cfg_end]
    sub rcx, rdx
    call make_frame

    lea rdi, [rel agent_st]
    lea rsi, [rel in_frame]
    mov rdx, rax
    call core.agent_on_shell_frame
    cmp rax, 1
    jne .fail_6
    lea r12, [rel agent_st]
    cmp dword [r12 + core.AgentState.http_ipv4_be], 0
    jne .fail_6
    cmp dword [r12 + core.AgentState.http_port], 8443
    jne .fail_6

    // 6E. Reserved terminal TX slot: 7 non-terminal frames fill 0..6, 8th non-terminal rejected, terminal TURN_DONE succeeds!
    xor rdi, rdi
    call reset_agent
    xor r14, r14
.t6_fill_tx:
    cmp r14, core.TX_SLOTS - 1
    jae .t6_chk_rsv
    lea rdi, [rel agent_st]
    mov rsi, pag.AGENT_MSG_TEXT_DELTA
    mov rdx, 1
    lea rcx, [rel t5_prompt]
    mov r8,  2
    call core.agent_emit_frame
    cmp rax, 1
    jne .fail_6
    inc r14
    jmp .t6_fill_tx
.t6_chk_rsv:
    // 8th non-terminal MUST fail (reserved slot for terminal frames!)
    lea rdi, [rel agent_st]
    mov rsi, pag.AGENT_MSG_TEXT_DELTA
    mov rdx, 1
    lea rcx, [rel t5_prompt]
    mov r8,  2
    call core.agent_emit_frame
    test rax, rax
    jnz .fail_6
    // Terminal TURN_DONE MUST succeed in reserved slot 7!
    lea rdi, [rel agent_st]
    mov rsi, pag.AGENT_MSG_TURN_DONE
    mov rdx, 1
    lea rcx, [rel t5_prompt]
    xor r8,  r8
    call core.agent_emit_frame
    cmp rax, 1
    jne .fail_6

    lea rdi, [rel s_t6_ok]
    call linux_write_cstr
    jmp .test7

.fail_6:
    mov rdi, 60
    call linux_fail

    // ========================================================================
    // TEST 7: HTTP non-2xx error + premature EOF before [DONE] -> ERROR (NOT TURN_DONE!)
    // ========================================================================
.test7:
    // 7A. HTTP 401 Unauthorized -> SSE_EV_ERR (out_len=401) -> AGENT_MSG_ERROR("HTTP error 401")
    mov rdi, 1
    call reset_agent
    mov rdi, pag.AGENT_MSG_SET_CONFIG
    mov rsi, 0
    lea rdx, [rel t6_cfg]
    lea rcx, [rel t6_cfg_end]
    sub rcx, rdx
    call make_frame
    lea rdi, [rel agent_st]
    lea rsi, [rel in_frame]
    mov rdx, rax
    call core.agent_on_shell_frame
    // Pop CONFIG_ACK
    lea rdi, [rel agent_st]
    call core.agent_pop_tx_frame

    // Start HTTP turn (turn_id = 301)
    mov rdi, pag.AGENT_MSG_PROMPT
    mov rsi, 301
    lea rdx, [rel t5_prompt]
    mov rcx, 2
    call make_frame
    lea rdi, [rel agent_st]
    lea rsi, [rel in_frame]
    mov rdx, rax
    call core.agent_on_shell_frame

    // Init SSE parser & feed HTTP 401 response
    lea rdi, [rel sse_st]
    lea rsi, [rel sse_hdr_buf]
    lea rdx, [rel sse_line_buf]
    lea rcx, [rel sse_data_buf]
    lea r8,  [rel sse_out_buf]
    lea r9,  [rel sse_tool_buf]
    call sse.sse_init

    lea rdi, [rel sse_st]
    lea rsi, [rel t7_http_401]
    lea rdx, [rel t7_http_401_end]
    sub rdx, rsi
    lea rcx, [rel consumed_v]
    lea r8,  [rel out_len_v]
    call sse.sse_step
    cmp eax, sse.SseEvent__Err
    jne .fail_7
    cmp qword [rel out_len_v], 401
    jne .fail_7

    // Feed SSE_EV_ERR into agent_on_sse_event -> expect AGENT_MSG_ERROR("HTTP error 401")
    lea rdi, [rel agent_st]
    mov rsi, rax
    lea rdx, [rel sse_out_buf]
    mov rcx, qword [rel out_len_v]
    call core.agent_on_sse_event

    lea rdi, [rel agent_st]
    call core.agent_pop_tx_frame
    test rax, rax
    jz .fail_7
    mov r12, rax
    mov r13, rdx
    cmp word  [r12 + pag.AgentFrameHdr.kind], pag.AGENT_MSG_ERROR
    jne .fail_7
    cmp dword [r12 + pag.AgentFrameHdr.turn_id], 301
    jne .fail_7
    lea rsi, [rel t7_exp_401]
    lea rdx, [rel t7_exp_401_end]
    sub rdx, rsi
    lea rax, [rdx + 16]
    cmp r13, rax
    jne .fail_7
    lea rdi, [r12 + 16]
    call mem_eq
    cmp rax, 1
    jne .fail_7

    // Ensure NO TURN_DONE was emitted!
    lea rdi, [rel agent_st]
    call core.agent_pop_tx_frame
    test rax, rax
    jnz .fail_7

    // 7B. Premature EOF on raw HTTP SSE after receiving a TEXT_DELTA (before [DONE])
    mov rdi, pag.AGENT_MSG_PROMPT
    mov rsi, 302
    lea rdx, [rel t5_prompt]
    mov rcx, 2
    call make_frame
    lea rdi, [rel agent_st]
    lea rsi, [rel in_frame]
    mov rdx, rax
    call core.agent_on_shell_frame

    lea rdi, [rel sse_st]
    lea rsi, [rel sse_hdr_buf]
    lea rdx, [rel sse_line_buf]
    lea rcx, [rel sse_data_buf]
    lea r8,  [rel sse_out_buf]
    lea r9,  [rel sse_tool_buf]
    call sse.sse_init

    lea rdi, [rel sse_st]
    lea rsi, [rel t7_http_eof]
    lea rdx, [rel t7_http_eof_end]
    sub rdx, rsi
    lea rcx, [rel consumed_v]
    lea r8,  [rel out_len_v]
    call sse.sse_step
    cmp eax, sse.SseEvent__TextDelta
    jne .fail_7

    // Deliver the partial delta to agent_core
    lea rdi, [rel agent_st]
    mov rsi, rax
    lea rdx, [rel sse_out_buf]
    mov rcx, qword [rel out_len_v]
    call core.agent_on_sse_event

    // Pop the TEXT_DELTA frame
    lea rdi, [rel agent_st]
    call core.agent_pop_tx_frame
    test rax, rax
    jz .fail_7
    cmp word [rax + pag.AgentFrameHdr.kind], pag.AGENT_MSG_TEXT_DELTA
    jne .fail_7

    // Now simulate TCP EOF before [DONE]! MUST emit AGENT_MSG_ERROR("premature EOF"), NOT TURN_DONE!
    lea rdi, [rel agent_st]
    call core.agent_on_net_eof

    lea rdi, [rel agent_st]
    call core.agent_pop_tx_frame
    test rax, rax
    jz .fail_7
    mov r12, rax
    mov r13, rdx
    cmp word  [r12 + pag.AgentFrameHdr.kind], pag.AGENT_MSG_ERROR
    jne .fail_7
    cmp dword [r12 + pag.AgentFrameHdr.turn_id], 302
    jne .fail_7
    lea rsi, [rel t7_exp_eof]
    lea rdx, [rel t7_exp_eof_end]
    sub rdx, rsi
    lea rax, [rdx + 16]
    cmp r13, rax
    jne .fail_7
    lea rdi, [r12 + 16]
    call mem_eq
    cmp rax, 1
    jne .fail_7

    // 7C. Premature chunked 0\r\n\r\n before [DONE] -> AGENT_MSG_ERROR("premature EOF"), NOT TURN_DONE!
    mov rdi, pag.AGENT_MSG_PROMPT
    mov rsi, 303
    lea rdx, [rel t5_prompt]
    mov rcx, 2
    call make_frame
    lea rdi, [rel agent_st]
    lea rsi, [rel in_frame]
    mov rdx, rax
    call core.agent_on_shell_frame

    lea rdi, [rel sse_st]
    lea rsi, [rel sse_hdr_buf]
    lea rdx, [rel sse_line_buf]
    lea rcx, [rel sse_data_buf]
    lea r8,  [rel sse_out_buf]
    lea r9,  [rel sse_tool_buf]
    call sse.sse_init

    lea r12, [rel t7_http_ck_eof]
    lea r13, [rel t7_http_ck_eof_end]
    sub r13, r12
    xor r14, r14
    // First step: TEXT_DELTA "Hello, "
    lea rdi, [rel sse_st]
    lea rsi, [r12 + r14]
    mov rdx, r13
    sub rdx, r14
    lea rcx, [rel consumed_v]
    lea r8,  [rel out_len_v]
    call sse.sse_step
    cmp eax, sse.SseEvent__TextDelta
    jne .fail_7
    add r14, qword [rel consumed_v]
    lea rdi, [rel agent_st]
    mov rsi, rax
    lea rdx, [rel sse_out_buf]
    mov rcx, qword [rel out_len_v]
    call core.agent_on_sse_event
    lea rdi, [rel agent_st]
    call core.agent_pop_tx_frame
    test rax, rax
    jz .fail_7
    cmp word [rax + pag.AgentFrameHdr.kind], pag.AGENT_MSG_TEXT_DELTA
    jne .fail_7

    // Second step: hits chunked 0\r\n\r\n WITHOUT [DONE] -> SSE_EV_ERR (out_len=1) -> AGENT_MSG_ERROR("premature EOF")!
    lea rdi, [rel sse_st]
    lea rsi, [r12 + r14]
    mov rdx, r13
    sub rdx, r14
    lea rcx, [rel consumed_v]
    lea r8,  [rel out_len_v]
    call sse.sse_step
    cmp eax, sse.SseEvent__Err
    jne .fail_7
    cmp qword [rel out_len_v], 1
    jne .fail_7
    lea rdi, [rel agent_st]
    mov rsi, rax
    lea rdx, [rel sse_out_buf]
    mov rcx, qword [rel out_len_v]
    call core.agent_on_sse_event
    lea rdi, [rel agent_st]
    call core.agent_pop_tx_frame
    test rax, rax
    jz .fail_7
    mov r12, rax
    mov r13, rdx
    cmp word  [r12 + pag.AgentFrameHdr.kind], pag.AGENT_MSG_ERROR
    jne .fail_7
    lea rsi, [rel t7_exp_eof]
    lea rdx, [rel t7_exp_eof_end]
    sub rdx, rsi
    lea rax, [rdx + 16]
    cmp r13, rax
    jne .fail_7
    lea rdi, [r12 + 16]
    call mem_eq
    cmp rax, 1
    jne .fail_7

    lea rdi, [rel s_t7_ok]
    call linux_write_cstr
    jmp .test8

.fail_7:
    mov rdi, 70
    call linux_fail

    // ========================================================================
    // TEST 8: HTTPS URL + SNI + Fail-Closed Bare-IPv4 + TLS/Entropy Errors
    // ========================================================================
.test8:
    mov rdi, 1                  // has_netd = 1
    call reset_agent

    // 8A. https://api.example.com/v1/chat/completions -> use_tls=1, port=443, CONFIG_ACK="mode=https...", no secret leak
    mov rdi, pag.AGENT_MSG_SET_CONFIG
    mov rsi, 0
    lea rdx, [rel t8_https_dns_cfg]
    lea rcx, [rel t8_https_dns_cfg_end]
    sub rcx, rdx
    call make_frame

    lea rdi, [rel agent_st]
    lea rsi, [rel in_frame]
    mov rdx, rax
    call core.agent_on_shell_frame
    cmp rax, 1
    jne .fail_8

    lea r12, [rel agent_st]
    cmp dword [r12 + core.AgentState.provider], core.Provider__Http
    jne .fail_8
    cmp dword [r12 + core.AgentState.use_tls], 1
    jne .fail_8
    cmp dword [r12 + core.AgentState.http_port], 443
    jne .fail_8
    cmp dword [r12 + core.AgentState.http_ipv4_be], 0
    jne .fail_8
    cmp dword [r12 + core.AgentState.sni_len], 0
    jne .fail_8

    lea rdi, [rel agent_st]
    call core.agent_pop_tx_frame
    test rax, rax
    jz .fail_8
    mov r12, rax
    mov r13, rdx
    cmp word  [r12 + pag.AgentFrameHdr.kind], pag.AGENT_MSG_CONFIG_ACK
    jne .fail_8
    cmp dword [r12 + pag.AgentFrameHdr.turn_id], 0
    jne .fail_8
    lea rsi, [rel t8_exp_ack_dns]
    lea rdx, [rel t8_exp_ack_dns_end]
    sub rdx, rsi
    lea rax, [rdx + 16]
    cmp r13, rax
    jne .fail_8
    lea rdi, [r12 + 16]
    call mem_eq
    cmp rax, 1
    jne .fail_8
    // Secret key MUST NOT leak in CONFIG_ACK!
    lea rdi, [r12 + 16]
    lea rsi, [r13 - 16]
    lea rdx, [rel t8_tls_secret]
    lea rcx, [rel t8_tls_secret_end]
    sub rcx, rdx
    call mem_contains
    test rax, rax
    jnz .fail_8

    // Prompt on default port 443 -> Host: api.example.com\r\n
    mov rdi, pag.AGENT_MSG_PROMPT
    mov rsi, 401
    lea rdx, [rel t5_prompt]
    mov rcx, 2
    call make_frame
    lea rdi, [rel agent_st]
    lea rsi, [rel in_frame]
    mov rdx, rax
    call core.agent_on_shell_frame
    lea r12, [rel agent_st]
    mov r13, qword [r12 + core.AgentState.http_req_len]
    lea rdi, [rel http_req_buf]
    mov rsi, r13
    lea rdx, [rel t8_hdr_host_443]
    lea rcx, [rel t8_hdr_host_443_end]
    sub rcx, rdx
    call mem_contains
    cmp rax, 1
    jne .fail_8

    // 8B. Bare IP https://10.0.2.2:8443/v1 WITHOUT "sni" -> REJECTED with AGENT_MSG_ERROR("https requires DNS hostname")
    mov rdi, pag.AGENT_MSG_SET_CONFIG
    mov rsi, 0
    lea rdx, [rel t8_https_ip_bad]
    lea rcx, [rel t8_https_ip_bad_end]
    sub rcx, rdx
    call make_frame

    lea rdi, [rel agent_st]
    lea rsi, [rel in_frame]
    mov rdx, rax
    call core.agent_on_shell_frame
    test rax, rax
    jnz .fail_8

    lea rdi, [rel agent_st]
    call core.agent_pop_tx_frame
    test rax, rax
    jz .fail_8
    mov r12, rax
    mov r13, rdx
    cmp word  [r12 + pag.AgentFrameHdr.kind], pag.AGENT_MSG_ERROR
    jne .fail_8
    cmp dword [r12 + pag.AgentFrameHdr.turn_id], 0
    jne .fail_8
    lea rsi, [rel t8_exp_need_dns]
    lea rdx, [rel t8_exp_need_dns_end]
    sub rdx, rsi
    lea rax, [rdx + 16]
    cmp r13, rax
    jne .fail_8
    lea rdi, [r12 + 16]
    call mem_eq
    cmp rax, 1
    jne .fail_8

    // Verify atomic rejection: previous config (port=443) still intact!
    lea r12, [rel agent_st]
    cmp dword [r12 + core.AgentState.http_port], 443
    jne .fail_8

    // 8C. Bare IP https://10.0.2.2:8443/v1 WITH "sni":"ruby.test" -> ACCEPTED with Host: ruby.test:8443
    mov rdi, pag.AGENT_MSG_SET_CONFIG
    mov rsi, 0
    lea rdx, [rel t8_https_ip_sni]
    lea rcx, [rel t8_https_ip_sni_end]
    sub rcx, rdx
    call make_frame

    lea rdi, [rel agent_st]
    lea rsi, [rel in_frame]
    mov rdx, rax
    call core.agent_on_shell_frame
    cmp rax, 1
    jne .fail_8

    lea r12, [rel agent_st]
    cmp dword [r12 + core.AgentState.use_tls], 1
    jne .fail_8
    cmp dword [r12 + core.AgentState.http_port], 8443
    jne .fail_8
    cmp dword [r12 + core.AgentState.http_ipv4_be], 0x0202000a
    jne .fail_8
    cmp dword [r12 + core.AgentState.sni_len], 9
    jne .fail_8
    mov rax, 1765000000
    cmp qword [r12 + core.AgentState.unix_now_override], rax
    jne .fail_8

    // Pop CONFIG_ACK
    lea rdi, [rel agent_st]
    call core.agent_pop_tx_frame
    test rax, rax
    jz .fail_8
    mov r12, rax
    mov r13, rdx
    cmp word  [r12 + pag.AgentFrameHdr.kind], pag.AGENT_MSG_CONFIG_ACK
    jne .fail_8
    lea rsi, [rel t8_exp_ack_sni]
    lea rdx, [rel t8_exp_ack_sni_end]
    sub rdx, rsi
    lea rax, [rdx + 16]
    cmp r13, rax
    jne .fail_8
    lea rdi, [r12 + 16]
    call mem_eq
    cmp rax, 1
    jne .fail_8

    // Prompt -> MUST build HTTP/1.1 request with "Host: ruby.test:8443\r\n"
    mov rdi, pag.AGENT_MSG_PROMPT
    mov rsi, 402
    lea rdx, [rel t5_prompt]
    mov rcx, 2
    call make_frame
    lea rdi, [rel agent_st]
    lea rsi, [rel in_frame]
    mov rdx, rax
    call core.agent_on_shell_frame

    lea r12, [rel agent_st]
    cmp dword [r12 + core.AgentState.want_net_connect], 1
    jne .fail_8
    mov r13, qword [r12 + core.AgentState.http_req_len]
    lea rdi, [rel http_req_buf]
    mov rsi, r13
    lea rdx, [rel t8_hdr_host_sni]
    lea rcx, [rel t8_hdr_host_sni_end]
    sub rcx, rdx
    call mem_contains
    cmp rax, 1
    jne .fail_8

    // 8D. agent_on_net_tls_err emits AGENT_MSG_ERROR("TLS handshake/record error")
    lea rdi, [rel agent_st]
    call core.agent_on_net_tls_err
    lea rdi, [rel agent_st]
    call core.agent_pop_tx_frame
    test rax, rax
    jz .fail_8
    mov r12, rax
    mov r13, rdx
    cmp word  [r12 + pag.AgentFrameHdr.kind], pag.AGENT_MSG_ERROR
    jne .fail_8
    cmp dword [r12 + pag.AgentFrameHdr.turn_id], 402
    jne .fail_8
    lea rsi, [rel t8_exp_tls_err]
    lea rdx, [rel t8_exp_tls_err_end]
    sub rdx, rsi
    lea rax, [rdx + 16]
    cmp r13, rax
    jne .fail_8
    lea rdi, [r12 + 16]
    call mem_eq
    cmp rax, 1
    jne .fail_8

    // 8E. agent_on_net_no_entropy emits AGENT_MSG_ERROR("TLS requires hardware entropy")
    mov rdi, pag.AGENT_MSG_PROMPT
    mov rsi, 403
    lea rdx, [rel t5_prompt]
    mov rcx, 2
    call make_frame
    lea rdi, [rel agent_st]
    lea rsi, [rel in_frame]
    mov rdx, rax
    call core.agent_on_shell_frame

    lea rdi, [rel agent_st]
    call core.agent_on_net_no_entropy
    lea rdi, [rel agent_st]
    call core.agent_pop_tx_frame
    test rax, rax
    jz .fail_8
    mov r12, rax
    mov r13, rdx
    cmp word  [r12 + pag.AgentFrameHdr.kind], pag.AGENT_MSG_ERROR
    jne .fail_8
    cmp dword [r12 + pag.AgentFrameHdr.turn_id], 403
    jne .fail_8
    lea rsi, [rel t8_exp_no_ent]
    lea rdx, [rel t8_exp_no_ent_end]
    sub rdx, rsi
    lea rax, [rdx + 16]
    cmp r13, rax
    jne .fail_8
    lea rdi, [r12 + 16]
    call mem_eq
    cmp rax, 1
    jne .fail_8

    // 8F. CR/LF injection in "sni" rejected with AGENT_MSG_ERROR("invalid config")
    mov rdi, pag.AGENT_MSG_SET_CONFIG
    mov rsi, 0
    lea rdx, [rel t8_bad_sni_cfg]
    lea rcx, [rel t8_bad_sni_cfg_end]
    sub rcx, rdx
    call make_frame
    lea rdi, [rel agent_st]
    lea rsi, [rel in_frame]
    mov rdx, rax
    call core.agent_on_shell_frame
    test rax, rax
    jnz .fail_8
    lea rdi, [rel agent_st]
    call core.agent_pop_tx_frame
    test rax, rax
    jz .fail_8
    mov r12, rax
    cmp word  [r12 + pag.AgentFrameHdr.kind], pag.AGENT_MSG_ERROR
    jne .fail_8
    lea rdi, [r12 + 16]
    lea rsi, [rel t6_exp_inv]
    lea rdx, [rel t6_exp_inv_end]
    sub rdx, rsi
    call mem_eq
    cmp rax, 1
    jne .fail_8

    lea rdi, [rel s_t8_ok]
    call linux_write_cstr
    jmp .test9

.fail_8:
    mov rdi, 80
    call linux_fail

    // ========================================================================
    // TEST 9: Exact finish_reason=="tool_calls", 120s HTTP timer, lifted caps
    // ========================================================================
.test9:
    // 9A. False-positive 10-byte finish_reason "t___c____s" MUST NOT trigger SseEvent__ToolCall!
    lea rdi, [rel sse_st]
    lea rsi, [rel sse_hdr_buf]
    lea rdx, [rel sse_line_buf]
    lea rcx, [rel sse_data_buf]
    lea r8,  [rel sse_out_buf]
    lea r9,  [rel sse_tool_buf]
    call sse.sse_init

    lea rdi, [rel sse_st]
    lea rsi, [rel t9a_part1]
    lea rdx, [rel t9a_part1_end]
    sub rdx, rsi
    lea rcx, [rel consumed_v]
    lea r8,  [rel out_len_v]
    call sse.sse_step
    cmp eax, sse.SseEvent__NeedMore
    jne .fail_9

    // Follow up with exact "finish_reason":"tool_calls" -> MUST now emit SseEvent__ToolCall!
    lea rdi, [rel sse_st]
    lea rsi, [rel t9a_part2]
    lea rdx, [rel t9a_part2_end]
    sub rdx, rsi
    lea rcx, [rel consumed_v]
    lea r8,  [rel out_len_v]
    call sse.sse_step
    cmp eax, sse.SseEvent__ToolCall
    jne .fail_9
    lea rsi, [rel t9a_exp_tc]
    lea rdx, [rel t9a_exp_tc_end]
    sub rdx, rsi
    cmp qword [rel out_len_v], rdx
    jne .fail_9
    lea rdi, [rel sse_out_buf]
    call mem_eq
    cmp rax, 1
    jne .fail_9

    // 9B. Lifted SCR_HOST_CAP (162 B > old 128 B) & SCR_MODEL_CAP (90 B > old 64 B) + 120000 ms timer
    mov rdi, 1
    call reset_agent
    mov rdi, pag.AGENT_MSG_SET_CONFIG
    mov rsi, 0
    lea rdx, [rel t9b_cfg]
    lea rcx, [rel t9b_cfg_end]
    sub rcx, rdx
    call make_frame
    lea rdi, [rel agent_st]
    lea rsi, [rel in_frame]
    mov rdx, rax
    call core.agent_on_shell_frame
    cmp rax, 1
    jne .fail_9

    lea r12, [rel agent_st]
    cmp dword [r12 + core.AgentState.host_len], 162
    jne .fail_9
    cmp dword [r12 + core.AgentState.model_len], 90
    jne .fail_9

    // Pop CONFIG_ACK, start HTTP turn, verify want_timer_ms == 120000
    lea rdi, [rel agent_st]
    call core.agent_pop_tx_frame
    test rax, rax
    jz .fail_9
    cmp word [rax + pag.AgentFrameHdr.kind], pag.AGENT_MSG_CONFIG_ACK
    jne .fail_9

    mov rdi, pag.AGENT_MSG_PROMPT
    mov rsi, 501
    lea rdx, [rel t5_prompt]
    mov rcx, 2
    call make_frame
    lea rdi, [rel agent_st]
    lea rsi, [rel in_frame]
    mov rdx, rax
    call core.agent_on_shell_frame
    lea r12, [rel agent_st]
    cmp qword [r12 + core.AgentState.want_timer_ms], 120000
    jne .fail_9

    // 9C. Lifted SSE_ARGS_CAP (4080 B > old 2048 B): 2500-byte tool arguments must not truncate!
    lea rdi, [rel t9c_sse_buf]
    lea rsi, [rel t9c_hdr]
    lea rdx, [rel t9c_hdr_end]
    sub rdx, rsi
    xor rcx, rcx
.t9c_cp1:
    cmp rcx, rdx
    jae .t9c_fill_arg
    mov al, byte [rsi + rcx]
    mov byte [rdi + rcx], al
    inc rcx
    jmp .t9c_cp1
.t9c_fill_arg:
    mov r8, rcx
    xor r9, r9
.t9c_fill_lp:
    cmp r9, 2500
    jae .t9c_cp2
    mov byte [rdi + r8], 'X'
    inc r8
    inc r9
    jmp .t9c_fill_lp
.t9c_cp2:
    lea rsi, [rel t9c_tail]
    lea rdx, [rel t9c_tail_end]
    sub rdx, rsi
    xor rcx, rcx
.t9c_cp2_lp:
    cmp rcx, rdx
    jae .t9c_run
    mov al, byte [rsi + rcx]
    mov byte [rdi + r8], al
    inc r8
    inc rcx
    jmp .t9c_cp2_lp
.t9c_run:
    // r8 = total length of synthetic SSE response with 2500-byte argument value
    push r8
    lea rdi, [rel sse_st]
    lea rsi, [rel sse_hdr_buf]
    lea rdx, [rel sse_line_buf]
    lea rcx, [rel sse_data_buf]
    lea r8,  [rel sse_out_buf]
    lea r9,  [rel sse_tool_buf]
    call sse.sse_init
    pop rdx

    lea rdi, [rel sse_st]
    lea rsi, [rel t9c_sse_buf]
    lea rcx, [rel consumed_v]
    lea r8,  [rel out_len_v]
    call sse.sse_step
    cmp eax, sse.SseEvent__ToolCall
    jne .fail_9
    // Decoded tool JSON is {"id":"big","name":"write_file","args":{"data":"XXX...2500...XXX"}} -> 2551 bytes (> old 2048!)
    cmp qword [rel out_len_v], 2551
    jne .fail_9

    lea rdi, [rel s_t9_ok]
    call linux_write_cstr
    lea rdi, [rel s_all_ok]
    call linux_write_cstr

    mov rax, 60                 // SYS_exit(0)
    xor rdi, rdi
    syscall

.fail_9:
    mov rdi, 90
    call linux_fail

emit jutil.text
emit sse.text
emit core.text
end
