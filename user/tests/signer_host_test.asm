// user/tests/signer_host_test.asm — Native Linux x86_64 Host Verification Suite for Wave 4A
// Tests:
//   1. Signing real EXE1 (build/x64/hello.exe) via exe/signer.asm with SIG0_TRUST_LOCAL_REBUILD,
//      verifying with exe/exe.asm:verify_sig0, and proving DBG0.build_id & DEP0 preservation.
//   2. 1-byte tamper in SEG_RX and 1-byte tamper in DEP0 both fail verify_sig0 closed.
//   3. Requesting SIG0_TRUST_VENDOR on a SIG0_TRUST_LOCAL_REBUILD image (and wrong pubkey / unsigned image)
//      all fail closed with EXE_ERR_ACCESS.
//   4. user/lib/handover.asm finalize_blob_header + validate_blob_header pass on valid blob and
//      reject 1-bit payload corruption, 1-bit header corruption, wrong service_kind, truncation, and bad version.
//
// Build:
//   ../kyogre/sapphire build --target sysv_x64 -I . -o /tmp/opencode/wave4a/signer_host_test user/tests/signer_host_test.asm
//   chmod +x /tmp/opencode/wave4a/signer_host_test
// Run:
//   /tmp/opencode/wave4a/signer_host_test

org 0x400000

import "std/abi/elf64.asm" as elf
import "std/mem.asm" as mem
import "std/hash/crc32c.asm" as crc
import "std/crypto/blake3.asm" as blake3
import "std/crypto/fe25519.asm" as fe
import "std/crypto/sha512.asm" as s512
import "std/crypto/ed25519.asm" as ed25519
import "exe/abi/exe.asm" as exe
import "exe/exe.asm" as exefmt
import "exe/signer.asm" as exe_sign
import "l0/errors.asm" as err
import "user/lib/handover.asm" as handover
import "user/tests/host_harness.asm" as harness

BUF_CAP      = 65536
BLOB_TOTAL   = handover.HandoverBlobHeader.SIZE + handover.NetHandoverHeader.SIZE

ehdr:
    emit elf.elf64_wx_header(entry=_start, base=ehdr, rx_size=text_end - ehdr, rw_off=text_end - ehdr, rw_vaddr=text_end, rw_filesz=0, rw_memsz=mem_end - text_end)

// ============================================================================
// Test Runner Helpers
// ============================================================================

record_pass:
    inc qword [rip + n_pass]
    jmp harness.report_pass

record_fail:
    inc qword [rip + n_fail]
    jmp harness.report_fail

// ============================================================================
// Test 1: Sign real EXE1 (build/x64/hello.exe), verify SIG0, check DBG0.build_id
// ============================================================================

test_sign_and_verify_exe1:
    push rbx
    push r12
    push r13

    // 1. Load real Sapphire-emitted EXE1 image (build/x64/hello.exe)
    lea rdi, [rip + path_hello_exe]
    lea rsi, [rip + in_buf]
    mov edx, BUF_CAP
    call harness.read_entire_file
    cmp rax, exe.ExeHeader.SIZE
    jl .fail
    mov [rip + in_len], rax
    mov r12, rax

    // 2. Validate unsigned input EXE1 and extract original DBG0.build_id + DEP0
    lea rdi, [rip + in_buf]
    mov rsi, r12
    xor edx, edx
    lea rcx, [rip + info_in]
    call exefmt.validate
    test rax, rax
    jnz .fail

    mov eax, dword [rip + info_in + exefmt.ExeInfo.dbg0_off]
    test eax, eax
    jz .fail
    mov ecx, dword [rip + info_in + exefmt.ExeInfo.dbg0_size]
    cmp ecx, exe.ExeDbgHeader.SIZE
    jb .fail

    // Copy original 32-byte DBG0.build_id
    lea rdi, [rip + orig_build_id]
    lea rsi, [rip + in_buf]
    add rsi, rax
    mov edx, 32
    call mem.copy

    // Verify DEP0 present and valid in input
    mov edx, dword [rip + info_in + exefmt.ExeInfo.dep0_off]
    test edx, edx
    jz .fail
    mov ecx, dword [rip + info_in + exefmt.ExeInfo.dep0_size]
    lea rdi, [rip + in_buf]
    mov rsi, r12
    call exefmt.validate_dep0
    test rax, rax
    jnz .fail

    // 3. Derive Ed25519 pubkey from test seed32
    lea rdi, [rip + pub32]
    lea rsi, [rip + test_seed32]
    call ed25519.pubkey

    // 4. Compute signed output size
    lea rdi, [rip + in_buf]
    mov rsi, r12
    call exe_sign.sign_size
    test rdx, rdx
    jnz .fail
    cmp rax, BUF_CAP
    ja .fail
    mov r13, rax

    // 5. Sign with SIG0_TRUST_LOCAL_REBUILD
    lea rdi, [rip + in_buf]
    mov rsi, r12
    lea rdx, [rip + out_buf]
    mov ecx, BUF_CAP
    lea r8, [rip + test_seed32]
    mov r9d, exe.SIG0_TRUST_LOCAL_REBUILD
    call exe_sign.sign
    test rdx, rdx
    jnz .fail
    cmp rax, r13
    jne .fail
    mov [rip + out_len], rax

    // 6. Verify SIG0 with req_trust = SIG0_TRUST_LOCAL_REBUILD
    lea rdi, [rip + out_buf]
    mov rsi, r13
    lea rdx, [rip + pub32]
    mov ecx, exe.SIG0_TRUST_LOCAL_REBUILD
    call exefmt.verify_sig0
    test rax, rax
    jnz .fail
    cmp rdx, exe.SIG0_TRUST_LOCAL_REBUILD
    jne .fail

    // 7. Verify SIG0 with req_trust = 0 (any valid tier)
    lea rdi, [rip + out_buf]
    mov rsi, r13
    lea rdx, [rip + pub32]
    xor ecx, ecx
    call exefmt.verify_sig0
    test rax, rax
    jnz .fail
    cmp rdx, exe.SIG0_TRUST_LOCAL_REBUILD
    jne .fail

    // 8. Validate signed output structure and prove DBG0.build_id & DEP0 are preserved
    lea rdi, [rip + out_buf]
    mov rsi, r13
    xor edx, edx
    lea rcx, [rip + info_out]
    call exefmt.validate
    test rax, rax
    jnz .fail

    mov eax, dword [rip + info_out + exefmt.ExeInfo.sig0_off]
    test eax, eax
    jz .fail
    mov eax, dword [rip + info_out + exefmt.ExeInfo.sig0_size]
    cmp eax, exe.Sig0Payload.SIZE
    jne .fail

    mov eax, dword [rip + info_out + exefmt.ExeInfo.dbg0_off]
    test eax, eax
    jz .fail
    lea rdi, [rip + orig_build_id]
    lea rsi, [rip + out_buf]
    add rsi, rax
    mov edx, 32
    call mem.eq
    cmp rax, 1
    jne .fail

    mov edx, dword [rip + info_out + exefmt.ExeInfo.dep0_off]
    test edx, edx
    jz .fail
    mov ecx, dword [rip + info_out + exefmt.ExeInfo.dep0_size]
    lea rdi, [rip + out_buf]
    mov rsi, r13
    call exefmt.validate_dep0
    test rax, rax
    jnz .fail

    lea rdi, [rip + tn_sign_ok]
    mov rsi, tn_sign_ok_e - tn_sign_ok
    call record_pass
    pop r13
    pop r12
    pop rbx
    ret

.fail:
    lea rdi, [rip + tn_sign_ok]
    mov rsi, tn_sign_ok_e - tn_sign_ok
    call record_fail
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Test 2: Flipping 1 byte in SEG_RX or DEP0 fails verify_sig0 closed
// ============================================================================

test_tamper_rx_and_dep0:
    push rbx
    push r12
    push r13

    mov r12, [rip + out_len]
    cmp r12, exe.ExeHeader.SIZE
    jb .fail

    // Copy signed image to tamper_buf
    lea rdi, [rip + tamper_buf]
    lea rsi, [rip + out_buf]
    mov rdx, r12
    call mem.copy

    // 1. Locate SEG_RX (segment 0) and flip 1 byte in code payload
    lea rdi, [rip + tamper_buf]
    xor esi, esi
    call exefmt.segment
    movzx ecx, byte [rax + exe.ExeSegment.kind]
    cmp ecx, exe.SEG_RX
    jne .fail
    mov r13, qword [rax + exe.ExeSegment.file_off]
    cmp r13, 4096
    jb .fail

    lea rax, [rip + tamper_buf]
    xor byte [rax + r13], 0x01

    lea rdi, [rip + tamper_buf]
    mov rsi, r12
    lea rdx, [rip + pub32]
    mov ecx, exe.SIG0_TRUST_LOCAL_REBUILD
    call exefmt.verify_sig0
    cmp rax, exe.EXE_ERR_ACCESS
    jne .fail
    test rdx, rdx
    jnz .fail

    // Restore SEG_RX byte and confirm verification recovers
    lea rax, [rip + tamper_buf]
    xor byte [rax + r13], 0x01
    lea rdi, [rip + tamper_buf]
    mov rsi, r12
    lea rdx, [rip + pub32]
    mov ecx, exe.SIG0_TRUST_LOCAL_REBUILD
    call exefmt.verify_sig0
    test rax, rax
    jnz .fail

    // 2. Flip 1 byte in DEP0 (Dep0Header.inputs_merkle at +0xD0)
    mov eax, dword [rip + info_out + exefmt.ExeInfo.dep0_off]
    test eax, eax
    jz .fail
    mov r13d, eax
    add r13, exe.Dep0Header.inputs_merkle

    lea rax, [rip + tamper_buf]
    xor byte [rax + r13], 0x80

    lea rdi, [rip + tamper_buf]
    mov rsi, r12
    lea rdx, [rip + pub32]
    mov ecx, exe.SIG0_TRUST_LOCAL_REBUILD
    call exefmt.verify_sig0
    cmp rax, exe.EXE_ERR_ACCESS
    jne .fail
    test rdx, rdx
    jnz .fail

    lea rdi, [rip + tn_tamper]
    mov rsi, tn_tamper_e - tn_tamper
    call record_pass
    pop r13
    pop r12
    pop rbx
    ret

.fail:
    lea rdi, [rip + tn_tamper]
    mov rsi, tn_tamper_e - tn_tamper
    call record_fail
    pop r13
    pop r12
    pop rbx
    ret

// ============================================================================
// Test 3: Trust-tier downgrade/escalation, wrong pubkey & unsigned image fail closed
// ============================================================================

test_trust_tier_fail_closed:
    push rbx
    push r12

    mov r12, [rip + out_len]
    cmp r12, exe.ExeHeader.SIZE
    jb .fail

    // 1. Requesting SIG0_TRUST_VENDOR on a SIG0_TRUST_LOCAL_REBUILD binary MUST fail closed!
    lea rdi, [rip + out_buf]
    mov rsi, r12
    lea rdx, [rip + pub32]
    mov ecx, exe.SIG0_TRUST_VENDOR
    call exefmt.verify_sig0
    cmp rax, exe.EXE_ERR_ACCESS
    jne .fail
    test rdx, rdx
    jnz .fail

    // 2. Wrong public key (1 bit flipped) MUST fail closed!
    lea rdi, [rip + wrong_pub32]
    lea rsi, [rip + pub32]
    mov edx, 32
    call mem.copy
    xor byte [rip + wrong_pub32], 0x01

    lea rdi, [rip + out_buf]
    mov rsi, r12
    lea rdx, [rip + wrong_pub32]
    xor ecx, ecx
    call exefmt.verify_sig0
    cmp rax, exe.EXE_ERR_ACCESS
    jne .fail
    test rdx, rdx
    jnz .fail

    // 3. Unsigned original image MUST fail closed!
    lea rdi, [rip + in_buf]
    mov rsi, [rip + in_len]
    lea rdx, [rip + pub32]
    xor ecx, ecx
    call exefmt.verify_sig0
    cmp rax, exe.EXE_ERR_ACCESS
    jne .fail
    test rdx, rdx
    jnz .fail

    lea rdi, [rip + tn_trust]
    mov rsi, tn_trust_e - tn_trust
    call record_pass
    pop r12
    pop rbx
    ret

.fail:
    lea rdi, [rip + tn_trust]
    mov rsi, tn_trust_e - tn_trust
    call record_fail
    pop r12
    pop rbx
    ret

// ============================================================================
// Test 4: handover.asm finalize_blob_header & validate_blob_header
// ============================================================================

test_handover_blob_crc:
    push rbx

    // Zero 128-byte blob buffer
    lea rdi, [rip + blob_buf]
    mov esi, 128
    call mem.zero

    // Populate HandoverBlobHeader + NetHandoverHeader payload
    lea rbx, [rip + blob_buf]
    mov dword [rbx + handover.HandoverBlobHeader.magic], handover.HANDOVER_BLOB_MAGIC
    mov word  [rbx + handover.HandoverBlobHeader.service_kind], handover.HO_SVC_NETWORK
    mov word  [rbx + handover.HandoverBlobHeader.ver_major], handover.HANDOVER_VER_MAJOR
    mov word  [rbx + handover.HandoverBlobHeader.ver_minor], handover.HANDOVER_VER_MINOR
    mov word  [rbx + handover.HandoverBlobHeader.flags], 0
    mov dword [rbx + handover.HandoverBlobHeader._pad], 0
    mov qword [rbx + handover.HandoverBlobHeader.epoch], 42
    mov qword [rbx + handover.HandoverBlobHeader.payload_bytes], handover.NetHandoverHeader.SIZE
    mov dword [rbx + handover.HandoverBlobHeader.entry_count], 1
    mov dword [rbx + handover.HandoverBlobHeader.crc32c], 0
    mov qword [rbx + handover.HandoverBlobHeader.reserved], 0

    // Populate NetHandoverHeader at +48
    mov dword [rbx + handover.HandoverBlobHeader.SIZE + handover.NetHandoverHeader.local_ip], 0x0f02000a
    mov dword [rbx + handover.HandoverBlobHeader.SIZE + handover.NetHandoverHeader.gw_ip], 0x0202000a
    mov dword [rbx + handover.HandoverBlobHeader.SIZE + handover.NetHandoverHeader.mask_ip], 0x00ffffff
    mov dword [rbx + handover.HandoverBlobHeader.SIZE + handover.NetHandoverHeader.dns_ip], 0x0302000a
    mov dword [rbx + handover.HandoverBlobHeader.SIZE + handover.NetHandoverHeader.ip_id_ctr], 100
    mov dword [rbx + handover.HandoverBlobHeader.SIZE + handover.NetHandoverHeader.ephem_port], 49152
    mov dword [rbx + handover.HandoverBlobHeader.SIZE + handover.NetHandoverHeader.isn_ctr], 0x12345678
    mov word  [rbx + handover.HandoverBlobHeader.SIZE + handover.NetHandoverHeader.arp_count], 2
    mov word  [rbx + handover.HandoverBlobHeader.SIZE + handover.NetHandoverHeader.tcp_count], 3

    // 1. Finalize CRC32C
    lea rdi, [rip + blob_buf]
    mov esi, BLOB_TOTAL
    call handover.finalize_blob_header
    test rax, rax
    jnz .fail
    mov eax, dword [rbx + handover.HandoverBlobHeader.crc32c]
    test eax, eax
    jz .fail

    // 2. Validate with matching service_kind (HO_SVC_NETWORK) and wildcard (0)
    lea rdi, [rip + blob_buf]
    mov esi, BLOB_TOTAL
    mov edx, handover.HO_SVC_NETWORK
    call handover.validate_blob_header
    test rax, rax
    jnz .fail

    lea rdi, [rip + blob_buf]
    mov esi, BLOB_TOTAL
    xor edx, edx
    call handover.validate_blob_header
    test rax, rax
    jnz .fail

    // 3. Reject wrong service_kind (HO_SVC_STORAGE != HO_SVC_NETWORK)
    lea rdi, [rip + blob_buf]
    mov esi, BLOB_TOTAL
    mov edx, handover.HO_SVC_STORAGE
    call handover.validate_blob_header
    cmp rax, err.ERR_INVAL
    jne .fail

    // 4. Reject truncated length (BLOB_TOTAL - 1)
    lea rdi, [rip + blob_buf]
    mov esi, BLOB_TOTAL - 1
    mov edx, handover.HO_SVC_NETWORK
    call handover.validate_blob_header
    cmp rax, err.ERR_RANGE
    jne .fail

    // 5. Reject 1-bit payload corruption
    xor byte [rbx + handover.HandoverBlobHeader.SIZE + 4], 0x01
    lea rdi, [rip + blob_buf]
    mov esi, BLOB_TOTAL
    mov edx, handover.HO_SVC_NETWORK
    call handover.validate_blob_header
    cmp rax, err.ERR_INVAL
    jne .fail
    xor byte [rbx + handover.HandoverBlobHeader.SIZE + 4], 0x01

    // 6. Reject 1-bit header corruption
    xor byte [rbx + handover.HandoverBlobHeader.epoch], 0x80
    lea rdi, [rip + blob_buf]
    mov esi, BLOB_TOTAL
    mov edx, handover.HO_SVC_NETWORK
    call handover.validate_blob_header
    cmp rax, err.ERR_INVAL
    jne .fail
    xor byte [rbx + handover.HandoverBlobHeader.epoch], 0x80

    // 7. Reject unsupported ver_major (2)
    mov word [rbx + handover.HandoverBlobHeader.ver_major], 2
    lea rdi, [rip + blob_buf]
    mov esi, BLOB_TOTAL
    mov edx, handover.HO_SVC_NETWORK
    call handover.validate_blob_header
    cmp rax, err.ERR_UNSUPPORTED
    jne .fail
    mov word [rbx + handover.HandoverBlobHeader.ver_major], handover.HANDOVER_VER_MAJOR

    // Confirm valid blob passes again after all negative checks
    lea rdi, [rip + blob_buf]
    mov esi, BLOB_TOTAL
    mov edx, handover.HO_SVC_NETWORK
    call handover.validate_blob_header
    test rax, rax
    jnz .fail

    lea rdi, [rip + tn_handover]
    mov rsi, tn_handover_e - tn_handover
    call record_pass
    pop rbx
    ret

.fail:
    lea rdi, [rip + tn_handover]
    mov rsi, tn_handover_e - tn_handover
    call record_fail
    pop rbx
    ret

// ============================================================================
// Entry Point
// ============================================================================

_start:
    lea rdi, [rip + s_banner]
    mov esi, s_banner_e - s_banner
    call harness.write_stdout

    call test_sign_and_verify_exe1
    call test_tamper_rx_and_dep0
    call test_trust_tier_fail_closed
    call test_handover_blob_crc

    mov rax, [rip + n_fail]
    test rax, rax
    jnz .exit_fail
    lea rdi, [rip + s_all_ok]
    mov esi, s_all_ok_e - s_all_ok
    call harness.write_stdout
    xor edi, edi
    call harness.exit_process

.exit_fail:
    lea rdi, [rip + s_some_fail]
    mov esi, s_some_fail_e - s_some_fail
    call harness.write_stdout
    mov edi, 1
    call harness.exit_process

// ============================================================================
// Emitted Library Code & Read-Only Data
// ============================================================================

emit harness.text
emit mem.text
emit crc.text
emit blake3.text
emit fe.text
emit s512.text
emit ed25519.text
emit exefmt.text
emit exefmt.text_dep0
emit exefmt.text_sig0
emit exe_sign.text
emit handover.text

align 16
emit harness.rodata
emit crc.rodata
emit s512.rodata
emit ed25519.rodata

// ============================================================================
// Test Read-Only Data
// ============================================================================

align 8
path_hello_exe: byte "build/x64/hello.exe", 0

align 8
test_seed32:
    byte 0x42, 0x19, 0x73, 0xa8, 0x5c, 0xe1, 0x04, 0xd9
    byte 0x8b, 0x2f, 0x60, 0xc3, 0x11, 0x9e, 0x47, 0x55
    byte 0xa0, 0x3d, 0x76, 0x82, 0xf1, 0x09, 0xbc, 0x64
    byte 0xde, 0x58, 0x21, 0x97, 0x0f, 0xaa, 0x33, 0xce

s_banner:    byte "=== Wave 4A Signer & Handover Protocol Host Verification ===\n"
s_banner_e:
s_all_ok:    byte "=== ALL 4 SIGNER & HANDOVER HOST TESTS PASSED ===\n"
s_all_ok_e:
s_some_fail: byte "=== SOME SIGNER & HANDOVER HOST TESTS FAILED ===\n"
s_some_fail_e:

tn_sign_ok:  byte "1. exe/signer: sign build/x64/hello.exe (LOCAL_REBUILD), verify_sig0 & preserve DBG0.build_id + DEP0"
tn_sign_ok_e:
tn_tamper:   byte "2. exe/verify_sig0: 1-byte tamper in SEG_RX and 1-byte tamper in DEP0 both fail closed"
tn_tamper_e:
tn_trust:    byte "3. exe/verify_sig0: SIG0_TRUST_VENDOR on LOCAL_REBUILD, wrong pubkey & unsigned fail closed"
tn_trust_e:
tn_handover: byte "4. handover.asm: finalize_blob_header + validate_blob_header (valid, 1-bit tamper, wrong kind, trunc, ver)"
tn_handover_e:

align 4096
text_end:

// ============================================================================
// BSS (RW, nobits)
// ============================================================================

in_buf        = text_end
out_buf       = in_buf + BUF_CAP
tamper_buf    = out_buf + BUF_CAP
info_in       = tamper_buf + BUF_CAP
info_out      = info_in + 256
orig_build_id = info_out + 256
pub32         = orig_build_id + 64
wrong_pub32   = pub32 + 64
blob_buf      = wrong_pub32 + 64
in_len        = blob_buf + 256
out_len       = in_len + 8
n_pass        = out_len + 8
n_fail        = n_pass + 8
mem_end       = n_fail + 64
