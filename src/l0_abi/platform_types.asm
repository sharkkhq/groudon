// src/l0_abi/platform_types.asm — L0 ABI: Firmware-Probed PlatformInfo contract (0 bytes emitted)
// Spec: docs/spec/02-boot-and-platform.md §4

// ---- PlatformInfo.flags ----
PLAT_F_ACPI       = 1 << 0
PLAT_F_DTB        = 1 << 1
PLAT_F_X2APIC     = 1 << 2
PLAT_F_PSCI_HVC   = 1 << 3
PLAT_F_HPET       = 1 << 4
PLAT_F_ECAM       = 1 << 5
PLAT_F_IOAPIC     = 1 << 6
PLAT_F_GICV3      = 1 << 7
PLAT_F_GICV2      = 1 << 8
PLAT_F_FADT_RESET = 1 << 9
PLAT_F_FADT_S5    = 1 << 10
PLAT_F_SPCR_UART  = 1 << 11
PLAT_F_RTC_PL031  = 1 << 12
PLAT_F_IOMMU_VTD    = 1 << 13
PLAT_F_IOMMU_AMDVI  = 1 << 14
PLAT_F_IOMMU_SMMUV3 = 1 << 15

// ---- ACPI Generic Address Structure (GAS) Address Space IDs ----
ACPI_GAS_MMIO     = 0
ACPI_GAS_PIO      = 1

// ---- Firmware-Probed Hardware Platform Descriptor (168 bytes, natural alignment) ----
struct PlatformInfo, layout=c
    flags:            u64       // +0x00 PLAT_F_* bitmask
    lapic_pa:         u64       // +0x08 x86_64 Local APIC MMIO PA (MADT +36 / Type 5 override)
    ioapic_pa:        u64       // +0x10 x86_64 I/O APIC MMIO PA (MADT Type 1)
    ioapic_gsi_base:  u32       // +0x18 x86_64 I/O APIC GSI base (MADT Type 1)
    uart_stride:      u32       // +0x1c UART register stride in bytes (1, 2, or 4)
    hpet_pa:          u64       // +0x20 x86_64 HPET MMIO PA (ACPI HPET GAS)
    gicd_pa:          u64       // +0x28 aarch64 GIC Distributor PA (MADT 0x0C / FDT)
    gicr_pa:          u64       // +0x30 aarch64 GIC Redistributor base PA (MADT 0x0E / 0x0B / FDT)
    gicr_size:        u64       // +0x38 aarch64 GIC Redistributor region size in bytes
    gicc_pa:          u64       // +0x40 aarch64 GICv2 CPU Interface PA fallback (MADT 0x0B / FDT)
    ecam_pa:          u64       // +0x48 PCIe ECAM configuration space base PA (MCFG / FDT)
    ecam_seg:         u16       // +0x50 PCIe segment group number
    ecam_bus_start:   u8        // +0x52 PCIe ECAM start bus number
    ecam_bus_end:     u8        // +0x53 PCIe ECAM end bus number
    uart_kind:        u32       // +0x54 Probed UART_KIND_* (SPCR / FDT)
    pci_mmio_base:    u64       // +0x58 Probed PCIe MMIO window base PA (FDT ranges)
    pci_mmio_size:    u64       // +0x60 Probed PCIe MMIO window size in bytes
    uart_pa:          u64       // +0x68 Probed UART base PA or PIO port (SPCR / FDT)
    fadt_pm1a_cnt:    u64       // +0x70 ACPI FADT PM1a_CNT_BLK address (PIO/MMIO)
    fadt_pm1b_cnt:    u64       // +0x78 ACPI FADT PM1b_CNT_BLK address (optional)
    fadt_reset_addr:  u64       // +0x80 ACPI FADT RESET_REG address
    fadt_reset_val:   u8        // +0x88 ACPI FADT RESET_VALUE byte
    fadt_reset_space: u8        // +0x89 ACPI FADT RESET_REG GAS address space ID
    fadt_slp_typa:    u8        // +0x8a ACPI S5 SLP_TYPa value
    fadt_slp_typb:    u8        // +0x8b ACPI S5 SLP_TYPb value
    pad0:             u32       // +0x8c Reserved alignment padding
    rtc_pa:           u64       // +0x90 Probed PL031 RTC MMIO PA (aarch64 FDT arm,pl031)
    iommu_base:       u64       // +0x98 Primary IOMMU register physical base (DMAR DRHD / IVRS IVHD / SMMUv3)
    iommu_flags:      u32       // +0xa0 PLAT_F_IOMMU_* bitmask
    iommu_count:      u32       // +0xa4 Number of discovered IOMMU units
end

assert PlatformInfo.SIZE             == 168
assert PlatformInfo.flags            == 0x00
assert PlatformInfo.lapic_pa         == 0x08
assert PlatformInfo.ioapic_pa        == 0x10
assert PlatformInfo.ioapic_gsi_base  == 0x18
assert PlatformInfo.uart_stride      == 0x1c
assert PlatformInfo.hpet_pa          == 0x20
assert PlatformInfo.gicd_pa          == 0x28
assert PlatformInfo.gicr_pa          == 0x30
assert PlatformInfo.gicr_size        == 0x38
assert PlatformInfo.gicc_pa          == 0x40
assert PlatformInfo.ecam_pa          == 0x48
assert PlatformInfo.ecam_seg         == 0x50
assert PlatformInfo.ecam_bus_start   == 0x52
assert PlatformInfo.ecam_bus_end     == 0x53
assert PlatformInfo.uart_kind        == 0x54
assert PlatformInfo.pci_mmio_base    == 0x58
assert PlatformInfo.pci_mmio_size    == 0x60
assert PlatformInfo.uart_pa          == 0x68
assert PlatformInfo.fadt_pm1a_cnt    == 0x70
assert PlatformInfo.fadt_pm1b_cnt    == 0x78
assert PlatformInfo.fadt_reset_addr  == 0x80
assert PlatformInfo.fadt_reset_val   == 0x88
assert PlatformInfo.fadt_reset_space == 0x89
assert PlatformInfo.fadt_slp_typa    == 0x8a
assert PlatformInfo.fadt_slp_typb    == 0x8b
assert PlatformInfo.pad0             == 0x8c
assert PlatformInfo.rtc_pa           == 0x90
assert PlatformInfo.iommu_base       == 0x98
assert PlatformInfo.iommu_flags      == 0xa0
assert PlatformInfo.iommu_count      == 0xa4
