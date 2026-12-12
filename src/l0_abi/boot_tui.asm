// src/l0_abi/boot_tui.asm — L0 ABI: Shared Dynamic Boot TUI Geometry & Stage Constants (0 bytes emitted)
// Shared by kernel (src/l1_hal/boot_tui.asm) and PID 1 userspace (user/lib/boot_tui.asm) for
// seamless in-place ANSI cursor-addressed boot progress without a sequential Linux wall of text.

// ---- Boot Stage Indices (0..7 -> fixed terminal rows 6..13) ----
BOOT_STAGE_FIRMWARE = 0         // Row 6:  Firmware & Tables  (ACPI/FDT, GIC/APIC, UART, PSCI)
BOOT_STAGE_MEMORY   = 1         // Row 7:  Memory & W^X       (PMM, VMM, 0 RWX proof)
BOOT_STAGE_HARDWARE = 2         // Row 8:  Hardware & IOMMU   (VT-d/SMMUv3, PCIe ECAM, RNG/GPU/Blk/Net)
BOOT_STAGE_SMP      = 3         // Row 9:  SMP & Clock        (AP bring-up, tickless idle, RubySysPage)
BOOT_STAGE_OVERSEER = 4         // Row 10: PID 1 Overseer     (boot.toml, least-privilege capability grants)
BOOT_STAGE_STORAGE  = 5         // Row 11: GeodeFS Storage    (storage.exe CoW GFS v1 mount / ephemeral)
BOOT_STAGE_NETWORK  = 6         // Row 12: Network Stack      (network.exe TCP/IP + DHCPv4 negotiation)
BOOT_STAGE_DESKTOP  = 7         // Row 13: Emerald Desktop    (Porygon compositor + Wingull/Pelipper or shell)
BOOT_STAGE_COUNT    = 8

// ---- Fixed ANSI Terminal Row Coordinates (1-based) ----
BOOT_ROW_TOP        = 2         // Top border ╭───...───╮
BOOT_ROW_HEADER     = 3         // Title bar  │ ◆ RUBY OS 0.1.0 ... │
BOOT_ROW_DIV1       = 4         // Divider    ├───...───┤
BOOT_ROW_COLHDR     = 5         // Column hdr │ STAGE   STATUS   DETAIL   TIME │
BOOT_ROW_STAGE0     = 6         // First stage row (row = BOOT_ROW_STAGE0 + stage_idx)
BOOT_ROW_DIV2       = 14        // Divider    ├───...───┤
BOOT_ROW_BAR        = 15        // Progress   │ [██████░░░] 100% · 42 ms │
BOOT_ROW_BOTTOM     = 16        // Bottom bdr ╰───...───╯
BOOT_ROW_EXIT       = 18        // Clean cursor landing row below the card

// ---- Stage Status Codes ----
BOOT_ST_PENDING     = 0         // ○  pending
BOOT_ST_ACTIVE      = 1         // ◐  active (probing / negotiating / launching)
BOOT_ST_OK          = 2         // ●  completed cleanly
BOOT_ST_SKIP        = 3         // ○  optional / skipped (e.g., headless or no NIC)
BOOT_ST_WARN        = 4         // ▲  degraded / warning

// ---- Fixed Column Widths (inner width = 70 chars; total box = 72 cols + 2-space left margin) ----
BOOT_INNER_W        = 70
BOOT_BAR_CELLS      = 46        // Progress bar inner blocks [46 cells]
