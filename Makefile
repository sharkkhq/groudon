# Ruby bare-metal kernel build & verification Makefile
# Zero external linker or bootloader dependencies — 100% Kyogre (--emit exe / --emit bin)

# Auto-discover latest sapphire/hydro toolchain & firmware across Linux and macOS (unpinned; always overridable).
_SAPPHIRE_LOCAL := $(firstword $(abspath $(wildcard \
	../sapphire/sapphire \
	../kyogre/sapphire \
	$(HOME)/projects/sapphire/sapphire \
	$(HOME)/Projects/sapphire/sapphire \
	$(HOME)/projects/kyogre/sapphire \
	$(HOME)/Projects/kyogre/sapphire)))
_SAPPHIRE_DEFAULT := $(if $(_SAPPHIRE_LOCAL),$(_SAPPHIRE_LOCAL),$(firstword $(shell command -v sapphire 2>/dev/null) $(abspath ../kyogre/sapphire)))
_HYDRO_LOCAL := $(firstword $(abspath $(wildcard \
	../sapphire/hydro \
	../kyogre/hydro \
	$(HOME)/projects/sapphire/hydro \
	$(HOME)/Projects/sapphire/hydro \
	$(HOME)/projects/kyogre/hydro \
	$(HOME)/Projects/kyogre/hydro)))
_HYDRO_DEFAULT := $(if $(_HYDRO_LOCAL),$(_HYDRO_LOCAL),$(firstword $(shell command -v hydro 2>/dev/null) $(abspath ../kyogre/hydro)))

SAPPHIRE      ?= $(_SAPPHIRE_DEFAULT)
KYOGRE        ?= $(SAPPHIRE)
HYDRO         ?= $(_HYDRO_DEFAULT)
SAPPHIRE_ROOT ?= $(patsubst %/,%,$(dir $(KYOGRE)))
PYTHON      ?= python3
LD          ?= ld
QEMU_X64    ?= qemu-system-x86_64
QEMU_ARM64  ?= qemu-system-aarch64
BUILD_DIR   ?= build

_HOST_OS   := $(shell uname -s)
_HOST_M    := $(shell uname -m)
_HOST_ARM64_SYSCTL := $(if $(filter Darwin,$(_HOST_OS)),$(shell sysctl -n hw.optional.arm64 2>/dev/null))
ifneq ($(filter arm64 aarch64,$(_HOST_M)),)
_HOST_ARCH := aarch64
else ifeq ($(_HOST_ARM64_SYSCTL),1)
_HOST_ARCH := aarch64
else
_HOST_ARCH := x86_64
endif
ifeq ($(_HOST_OS),Darwin)
HOST_ABI ?= darwin_a64
else ifeq ($(_HOST_ARCH),aarch64)
HOST_ABI ?= aapcs64
else
HOST_ABI ?= sysv_x64
endif

KERNEL_X64   := $(BUILD_DIR)/ruby-x64.exe
KERNEL_ARM64 := $(BUILD_DIR)/ruby-arm64.exe
AP_TRAMP_X64 := $(BUILD_DIR)/ap_tramp16_x64.bin
PVH_X64      := $(BUILD_DIR)/ruby-pvh.elf
IMG_ARM64    := $(BUILD_DIR)/Image
UEFI_X64     := $(BUILD_DIR)/BOOTX64.EFI
UEFI_ARM64   := $(BUILD_DIR)/BOOTAA64.EFI
ESP_X64      := $(BUILD_DIR)/esp-x64
ESP_ARM64    := $(BUILD_DIR)/esp-arm64
OVERSEER_X64     := $(BUILD_DIR)/x64/overseer.exe
OVERSEER_ARM64   := $(BUILD_DIR)/arm64/overseer.exe
M4CHK_X64        := $(BUILD_DIR)/x64/m4_check.exe
M4CHK_ARM64      := $(BUILD_DIR)/arm64/m4_check.exe
NETWORK_X64      := $(BUILD_DIR)/x64/network.exe
NETWORK_ARM64    := $(BUILD_DIR)/arm64/network.exe
STORAGE_X64      := $(BUILD_DIR)/x64/storage.exe
STORAGE_ARM64    := $(BUILD_DIR)/arm64/storage.exe
SHELL_X64        := $(BUILD_DIR)/x64/shell.exe
SHELL_ARM64      := $(BUILD_DIR)/arm64/shell.exe
AGENT_X64        := $(BUILD_DIR)/x64/agent.exe
AGENT_ARM64      := $(BUILD_DIR)/arm64/agent.exe
CLOCK_X64        := $(BUILD_DIR)/x64/clock.exe
CLOCK_ARM64      := $(BUILD_DIR)/arm64/clock.exe
LUA_X64          := $(BUILD_DIR)/x64/lua.exe
LUA_ARM64        := $(BUILD_DIR)/arm64/lua.exe
HELLO_X64        := $(BUILD_DIR)/x64/hello.exe
HELLO_ARM64      := $(BUILD_DIR)/arm64/hello.exe
INFO_X64         := $(BUILD_DIR)/x64/info.exe
INFO_ARM64       := $(BUILD_DIR)/arm64/info.exe
GLYF_X64         := $(BUILD_DIR)/x64/glyf.exe
GLYF_ARM64       := $(BUILD_DIR)/arm64/glyf.exe
GLYF_TOOL        := $(BUILD_DIR)/glyf-tool
GIMG_X64         := $(BUILD_DIR)/x64/gimg.exe
GIMG_ARM64       := $(BUILD_DIR)/arm64/gimg.exe
GIMG_TOOL        := $(BUILD_DIR)/gimg-tool
VEX_X64          := $(BUILD_DIR)/x64/vex.exe
VEX_ARM64        := $(BUILD_DIR)/arm64/vex.exe
VEX_TOOL         := $(BUILD_DIR)/vex-tool
PACK_X64         := $(BUILD_DIR)/x64/pack.exe
PACK_ARM64       := $(BUILD_DIR)/arm64/pack.exe
PACK_TOOL        := $(BUILD_DIR)/pack-tool
GFS_X64          := $(BUILD_DIR)/x64/gfs.exe
GFS_ARM64        := $(BUILD_DIR)/arm64/gfs.exe
GFS_TOOL         := $(BUILD_DIR)/gfs-tool
SIGNER_X64       := $(BUILD_DIR)/x64/signer.exe
SIGNER_ARM64     := $(BUILD_DIR)/arm64/signer.exe
UPDATE_X64       := $(BUILD_DIR)/x64/update.exe
UPDATE_ARM64     := $(BUILD_DIR)/arm64/update.exe
SAPPHIRE_X64     := $(BUILD_DIR)/x64/sapphire.exe
SAPPHIRE_ARM64   := $(BUILD_DIR)/arm64/sapphire.exe
HYDRO_X64        := $(BUILD_DIR)/x64/hydro.exe
HYDRO_ARM64      := $(BUILD_DIR)/arm64/hydro.exe
DRV_RNG_X64      := $(BUILD_DIR)/x64/virtio-rng.exe
DRV_RNG_ARM64    := $(BUILD_DIR)/arm64/virtio-rng.exe
DRV_BLK_X64      := $(BUILD_DIR)/x64/virtio-blk.exe
DRV_BLK_ARM64    := $(BUILD_DIR)/arm64/virtio-blk.exe
DRV_NET_X64      := $(BUILD_DIR)/x64/virtio-net.exe
DRV_NET_ARM64    := $(BUILD_DIR)/arm64/virtio-net.exe
DRV_NVME_X64     := $(BUILD_DIR)/x64/nvme.exe
DRV_NVME_ARM64   := $(BUILD_DIR)/arm64/nvme.exe
DRV_E1000E_X64   := $(BUILD_DIR)/x64/e1000e.exe
DRV_E1000E_ARM64 := $(BUILD_DIR)/arm64/e1000e.exe
DRV_IGB_X64      := $(BUILD_DIR)/x64/igb.exe
DRV_IGB_ARM64    := $(BUILD_DIR)/arm64/igb.exe
DRV_R8169_X64    := $(BUILD_DIR)/x64/r8169.exe
DRV_R8169_ARM64  := $(BUILD_DIR)/arm64/r8169.exe
DRV_XHCI_X64     := $(BUILD_DIR)/x64/xhci.exe
DRV_XHCI_ARM64   := $(BUILD_DIR)/arm64/xhci.exe
DRV_DISP_INTEL_X64   := $(BUILD_DIR)/x64/disp-intel.exe
DRV_DISP_INTEL_ARM64 := $(BUILD_DIR)/arm64/disp-intel.exe
GCHECK_TOOL      := $(BUILD_DIR)/gcheck
PORYGON_X64      := $(BUILD_DIR)/x64/porygon.exe
PORYGON_ARM64    := $(BUILD_DIR)/arm64/porygon.exe
WINGULL_X64      := $(BUILD_DIR)/x64/wingull.exe
WINGULL_ARM64    := $(BUILD_DIR)/arm64/wingull.exe
PELIPPER_X64     := $(BUILD_DIR)/x64/pelipper.exe
PELIPPER_ARM64   := $(BUILD_DIR)/arm64/pelipper.exe
EMERALD_X64      := $(BUILD_DIR)/x64/emerald.exe
EMERALD_ARM64    := $(BUILD_DIR)/arm64/emerald.exe
MILOTIC_X64      := $(BUILD_DIR)/x64/milotic.exe
MILOTIC_ARM64    := $(BUILD_DIR)/arm64/milotic.exe
TERMINAL_X64     := $(BUILD_DIR)/x64/terminal.exe
TERMINAL_ARM64   := $(BUILD_DIR)/arm64/terminal.exe
CODE_X64         := $(BUILD_DIR)/x64/code.exe
CODE_ARM64       := $(BUILD_DIR)/arm64/code.exe
EMERALD_GRD      := $(BUILD_DIR)/emerald.grd
SHOWCASE_APP     := $(BUILD_DIR)/apps/Showcase.app
SETTINGS_APP     := $(BUILD_DIR)/apps/Settings.app
FILES_APP        := $(BUILD_DIR)/apps/Files.app
ONBOARDING_APP   := $(BUILD_DIR)/apps/Onboarding.app
CALCULATOR_APP   := $(BUILD_DIR)/apps/Calculator.app
MONITOR_APP      := $(BUILD_DIR)/apps/Monitor.app
VIEWER_APP       := $(BUILD_DIR)/apps/ImageViewer.app
TERMINAL_APP_X64   := $(BUILD_DIR)/x64/apps/Terminal.app
TERMINAL_APP_ARM64 := $(BUILD_DIR)/arm64/apps/Terminal.app
CODE_APP_X64       := $(BUILD_DIR)/x64/apps/Code.app
CODE_APP_ARM64     := $(BUILD_DIR)/arm64/apps/Code.app
INITRD_X64       := $(BUILD_DIR)/initrd-x64.img
INITRD_ARM64     := $(BUILD_DIR)/initrd-arm64.img
DISK_IMG_X64     := $(BUILD_DIR)/ruby_disk.img
DISK_IMG_ARM64   := $(BUILD_DIR)/ruby_disk_arm64.img
_OVMF_CODE_DEFAULT := $(firstword $(wildcard \
	/usr/share/OVMF/OVMF_CODE_4M.fd \
	/usr/share/edk2/x64/OVMF_CODE.4m.fd \
	/usr/share/OVMF/x64/OVMF_CODE.4m.fd \
	/usr/share/OVMF/OVMF_CODE.fd \
	/usr/share/edk2/ovmf/OVMF_CODE.fd \
	/usr/share/qemu/edk2-x86_64-code.fd \
	/opt/homebrew/share/qemu/edk2-x86_64-code.fd \
	/usr/local/share/qemu/edk2-x86_64-code.fd) /usr/share/OVMF/OVMF_CODE_4M.fd)
_OVMF_VARS_DEFAULT := $(firstword $(wildcard \
	/usr/share/OVMF/OVMF_VARS_4M.fd \
	/usr/share/edk2/x64/OVMF_VARS.4m.fd \
	/usr/share/OVMF/x64/OVMF_VARS.4m.fd \
	/usr/share/OVMF/OVMF_VARS.fd \
	/usr/share/edk2/ovmf/OVMF_VARS.fd \
	/usr/share/qemu/edk2-i386-vars.fd \
	/opt/homebrew/share/qemu/edk2-i386-vars.fd \
	/usr/local/share/qemu/edk2-i386-vars.fd) /usr/share/OVMF/OVMF_VARS_4M.fd)
_AAVMF_CODE_DEFAULT := $(firstword $(wildcard \
	/usr/share/AAVMF/AAVMF_CODE.fd \
	/usr/share/edk2/aarch64/QEMU_EFI.fd \
	/usr/share/edk2/aarch64/QEMU_EFI-pflash.raw \
	/usr/share/qemu-efi-aarch64/QEMU_EFI.fd \
	/usr/share/qemu/edk2-aarch64-code.fd \
	/opt/homebrew/share/qemu/edk2-aarch64-code.fd \
	/usr/local/share/qemu/edk2-aarch64-code.fd) /usr/share/AAVMF/AAVMF_CODE.fd)
_AAVMF_VARS_DEFAULT := $(firstword $(wildcard \
	/usr/share/AAVMF/AAVMF_VARS.fd \
	/usr/share/edk2/aarch64/QEMU_VARS.fd \
	/usr/share/edk2/aarch64/vars-template-pflash.raw \
	/usr/share/qemu/edk2-arm-vars.fd \
	/opt/homebrew/share/qemu/edk2-arm-vars.fd \
	/usr/local/share/qemu/edk2-arm-vars.fd) /usr/share/AAVMF/AAVMF_VARS.fd)

OVMF_CODE        ?= $(_OVMF_CODE_DEFAULT)
OVMF_VARS        ?= $(_OVMF_VARS_DEFAULT)
AAVMF_CODE       ?= $(_AAVMF_CODE_DEFAULT)
AAVMF_VARS       ?= $(_AAVMF_VARS_DEFAULT)

export SAPPHIRE KYOGRE HYDRO HOST_ABI OVMF_CODE OVMF_VARS AAVMF_CODE AAVMF_VARS QEMU_X64 QEMU_ARM64

KAHLUA_SENTINEL  := user/kahlua/kahlua/kahlua_lib.asm

.PHONY: all doctor check-toolchain update-status kernel direct uefi user initrd check lint wx run run-gui fonts icons test-gfx test-font test-glyf test-gimg test-pack test-gcheck test-signer test-drivers test-baremetal-drivers test-igb test-r8169 test-xhci-usb test-disp-intel test-fullstack-driver-swap test-iommu test-live-update test-vex test-phase1 test-milotic test-porygon test-emerald test-console test-kahlua test-ai test-network test-live-llm test-gfs test-gfs-unit test-gfs-exec test-tls test-panes test-reclaim test-hw-stress test-sec test-update-kernel test-k3 test-k4-baremetal test-m0 test-m0-neg test-m1 test-m2 test-m3 test-m4 test-m5 test-m6 test-m7 clean

all: kernel direct uefi initrd $(HELLO_X64) $(HELLO_ARM64) $(INFO_X64) $(INFO_ARM64)

doctor:
	$(PYTHON) tools/ci/host_env.py --doctor

$(KAHLUA_SENTINEL):
	@echo "[BUILD FAIL] missing git submodule user/kahlua — run: git submodule update --init" >&2
	@exit 1

$(BUILD_DIR):
	@mkdir -p $(BUILD_DIR)

# ---- Hydro Pilot Module (compiled to portable Kyogre .asm) ----
src/l2_mm/port_ring_math.asm: src/l2_mm/port_ring_math.hydro src/l0_abi/ipc_types.asm src/l0_abi/errors.asm
	$(HYDRO) compile -t portable $< -o $@

# ---- Kernel Higher-Half W^X EXE1 Images (L0..L5 via src/spine.asm) ----
kernel: src/l2_mm/port_ring_math.asm $(KERNEL_X64) $(KERNEL_ARM64)

$(AP_TRAMP_X64): boot/common/ap_tramp16_x64.asm | $(BUILD_DIR)
	$(KYOGRE) build --target sysv_x64 --emit bin -o $@ $<

$(KERNEL_X64): src/spine.asm $(AP_TRAMP_X64) $(wildcard src/l*/*.asm src/l*/*/*.asm) | $(BUILD_DIR)
	$(KYOGRE) build --emit exe --target sysv_x64 --prune -I $(BUILD_DIR) \
		-g $(BUILD_DIR)/ruby-x64.defogger -m $(BUILD_DIR)/ruby-x64.map -d $(BUILD_DIR)/ruby-x64.d \
		-o $@ $<

$(KERNEL_ARM64): src/spine.asm $(AP_TRAMP_X64) $(wildcard src/l*/*.asm src/l*/*/*.asm) | $(BUILD_DIR)
	$(KYOGRE) build --emit exe --target aapcs64 --prune -I $(BUILD_DIR) \
		-g $(BUILD_DIR)/ruby-arm64.defogger -m $(BUILD_DIR)/ruby-arm64.map -d $(BUILD_DIR)/ruby-arm64.d \
		-o $@ $<

# ---- Fast CI Direct-Boot Shims (embed exact kernel EXE1 via incbin, load via exe/exe.asm) ----
direct: $(PVH_X64) $(IMG_ARM64)

$(PVH_X64): boot/direct/x86_64_pvh.asm boot/common/gex_load.asm boot/common/boot_pt.asm $(KERNEL_X64) | $(BUILD_DIR)
	$(KYOGRE) build --target sysv_x64 --emit bin -I $(BUILD_DIR) -D BOOT_INJECT_FAULT=0 \
		-o $@ -m $(BUILD_DIR)/ruby-pvh.map -d $(BUILD_DIR)/ruby-pvh.d $<

$(IMG_ARM64): boot/direct/aarch64_fdt.asm boot/common/gex_load.asm boot/common/boot_pt.asm $(KERNEL_ARM64) | $(BUILD_DIR)
	$(KYOGRE) build --target aapcs64 --emit bin -I $(BUILD_DIR) -D BOOT_INJECT_FAULT=0 \
		-o $@ -m $(BUILD_DIR)/Image.map -d $(BUILD_DIR)/Image.d $<

# ---- Self-Contained 100% PIC UEFI PE32+ Bootloaders (std/pe64_exe.asm + exe/exe.asm) ----
uefi: $(UEFI_X64) $(UEFI_ARM64)

$(UEFI_X64): boot/uefi/x86_64.asm boot/uefi/uefi_common.asm boot/common/gex_load.asm boot/common/boot_pt.asm | $(BUILD_DIR)
	$(KYOGRE) build --target sysv_x64 --emit bin \
		-o $@ -m $(BUILD_DIR)/BOOTX64.map -d $(BUILD_DIR)/BOOTX64.d $<

$(UEFI_ARM64): boot/uefi/aarch64.asm boot/uefi/uefi_common.asm boot/common/gex_load.asm boot/common/boot_pt.asm | $(BUILD_DIR)
	$(KYOGRE) build --target aapcs64 --emit bin \
		-o $@ -m $(BUILD_DIR)/BOOTAA64.map -d $(BUILD_DIR)/BOOTAA64.d $<

# ---- Ring-3/EL0 PIC EXE1 Userspace Binaries & GRD1 Initrd Archives ----
define BUILD_USER_X64
	@mkdir -p $(BUILD_DIR)/x64
	$(KYOGRE) build --emit exe --target sysv_x64 --prune -o $@ $<
endef

define BUILD_USER_ARM64
	@mkdir -p $(BUILD_DIR)/arm64
	$(KYOGRE) build --emit exe --target aapcs64 --prune -o $@ $<
endef

define BUILD_HOST_BIN
	$(KYOGRE) build --target $(HOST_ABI) -I . -o $@ $<
	@if [ "$(HOST_ABI)" = "darwin_a64" ]; then codesign -s - -f -i $(notdir $@) $@ >/dev/null 2>&1; fi
	@chmod +x $@
endef

define BUILD_HOST_TEST
	$(KYOGRE) build --target $(HOST_ABI) -I . -o $(1) $(2)
	@if [ "$(HOST_ABI)" = "darwin_a64" ]; then codesign -s - -f -i $(notdir $(1)) $(1) >/dev/null 2>&1; fi
	@chmod +x $(1)
endef

user: $(OVERSEER_X64) $(OVERSEER_ARM64) $(M4CHK_X64) $(M4CHK_ARM64) $(NETWORK_X64) $(NETWORK_ARM64) $(STORAGE_X64) $(STORAGE_ARM64) $(SHELL_X64) $(SHELL_ARM64) $(AGENT_X64) $(AGENT_ARM64) $(CLOCK_X64) $(CLOCK_ARM64) $(LUA_X64) $(LUA_ARM64) $(HELLO_X64) $(HELLO_ARM64) $(INFO_X64) $(INFO_ARM64) $(GLYF_X64) $(GLYF_ARM64) $(GIMG_X64) $(GIMG_ARM64) $(VEX_X64) $(VEX_ARM64) $(PACK_X64) $(PACK_ARM64) $(GFS_X64) $(GFS_ARM64) $(SIGNER_X64) $(SIGNER_ARM64) $(UPDATE_X64) $(UPDATE_ARM64) $(SAPPHIRE_X64) $(SAPPHIRE_ARM64) $(HYDRO_X64) $(HYDRO_ARM64) $(DRV_RNG_X64) $(DRV_RNG_ARM64) $(DRV_BLK_X64) $(DRV_BLK_ARM64) $(DRV_NET_X64) $(DRV_NET_ARM64) $(DRV_NVME_X64) $(DRV_NVME_ARM64) $(DRV_E1000E_X64) $(DRV_E1000E_ARM64) $(DRV_IGB_X64) $(DRV_IGB_ARM64) $(DRV_R8169_X64) $(DRV_R8169_ARM64) $(DRV_XHCI_X64) $(DRV_XHCI_ARM64) $(DRV_DISP_INTEL_X64) $(DRV_DISP_INTEL_ARM64) $(PORYGON_X64) $(PORYGON_ARM64) $(WINGULL_X64) $(WINGULL_ARM64) $(PELIPPER_X64) $(PELIPPER_ARM64) $(EMERALD_X64) $(EMERALD_ARM64) $(MILOTIC_X64) $(MILOTIC_ARM64) $(TERMINAL_X64) $(TERMINAL_ARM64) $(CODE_X64) $(CODE_ARM64)

# ---- Userspace Hydro -> Portable Kyogre .asm Modules ----
user/network/tcp_core.asm: user/network/tcp_core.hydro
	$(HYDRO) compile -t portable -I . -I $(SAPPHIRE_ROOT) $< -o $@

user/shell/panes_core.asm: user/shell/panes_core.hydro user/lib/console_messages.asm
	$(HYDRO) compile -t portable -I . -I $(SAPPHIRE_ROOT) $< -o $@

user/agent/json_util.asm: user/agent/json_util.hydro
	$(HYDRO) compile -t portable -I . -I $(SAPPHIRE_ROOT) $< -o $@

user/agent/sse.asm: user/agent/sse.hydro user/agent/json_util.hydro user/lib/agent_messages.asm
	$(HYDRO) compile -t portable -I . -I $(SAPPHIRE_ROOT) $< -o $@

user/agent/agent_core.asm: user/agent/agent_core.hydro user/agent/json_util.hydro user/agent/sse.hydro user/lib/agent_messages.asm
	$(HYDRO) compile -t portable -I . -I $(SAPPHIRE_ROOT) $< -o $@

user/lib/milotic/types.asm: user/lib/milotic/types.hydro $(wildcard user/lib/gfx/*.asm)
	$(HYDRO) compile -t portable -I . -I $(SAPPHIRE_ROOT) $< -o $@

user/lib/milotic/uiml.asm: user/lib/milotic/uiml.hydro user/lib/milotic/types.hydro
	$(HYDRO) compile -t portable -I . -I $(SAPPHIRE_ROOT) $< -o $@

user/lib/milotic/css.asm: user/lib/milotic/css.hydro user/lib/milotic/types.hydro
	$(HYDRO) compile -t portable -I . -I $(SAPPHIRE_ROOT) $< -o $@

user/lib/milotic/layout.asm: user/lib/milotic/layout.hydro user/lib/milotic/types.hydro
	$(HYDRO) compile -t portable -I . -I $(SAPPHIRE_ROOT) $< -o $@

user/lib/milotic/render.asm: user/lib/milotic/render.hydro user/lib/milotic/types.hydro user/lib/milotic/css.hydro $(wildcard user/vex/*.asm)
	$(HYDRO) compile -t portable -I . -I $(SAPPHIRE_ROOT) $< -o $@

user/lib/milotic/milotic.asm: user/lib/milotic/milotic.hydro user/lib/milotic/types.hydro user/lib/milotic/uiml.hydro user/lib/milotic/css.hydro user/lib/milotic/layout.hydro user/lib/milotic/render.hydro
	$(HYDRO) compile -t portable -I . -I $(SAPPHIRE_ROOT) $< -o $@

user/milotic/runner_core.asm: user/milotic/runner_core.hydro $(wildcard user/lib/milotic/*.hydro) user/lib/emerald/protocol.asm user/lib/grd1.asm
	$(HYDRO) compile -t portable -I . -I $(SAPPHIRE_ROOT) $< -o $@

user/lib/gfx/jpeg.asm: user/lib/gfx/jpeg.hydro
	$(HYDRO) compile -t portable -I . -I $(SAPPHIRE_ROOT) $< -o $@

user/emerald/common/panel_ui.asm: user/emerald/common/panel_ui.hydro user/lib/emerald/protocol.asm $(wildcard user/lib/gfx/*.asm) $(wildcard user/vex/*.asm)
	$(HYDRO) compile -t portable -I . -I $(SAPPHIRE_ROOT) $< -o $@

user/emerald/wingull/wingull_core.asm: user/emerald/wingull/wingull_core.hydro user/emerald/common/panel_ui.hydro user/lib/emerald/protocol.asm $(wildcard user/lib/gfx/*.asm)
	$(HYDRO) compile -t portable -I . -I $(SAPPHIRE_ROOT) $< -o $@

user/emerald/pelipper/pelipper_core.asm: user/emerald/pelipper/pelipper_core.hydro user/emerald/common/panel_ui.hydro user/lib/emerald/protocol.asm $(wildcard user/lib/gfx/*.asm)
	$(HYDRO) compile -t portable -I . -I $(SAPPHIRE_ROOT) $< -o $@

user/emerald/session/session_core.asm: user/emerald/session/session_core.hydro user/lib/emerald/protocol.asm $(wildcard user/lib/gfx/*.asm)
	$(HYDRO) compile -t portable -I . -I $(SAPPHIRE_ROOT) $< -o $@

user/apps/terminal/terminal_core.asm: user/apps/terminal/terminal_core.hydro user/lib/emerald/protocol.asm $(wildcard user/lib/gfx/*.asm) $(wildcard user/vex/*.asm)
	$(HYDRO) compile -t portable -I . -I $(SAPPHIRE_ROOT) $< -o $@

user/apps/code/code_core.asm: user/apps/code/code_core.hydro user/lib/emerald/protocol.asm $(wildcard user/lib/gfx/*.asm) $(wildcard user/vex/*.asm)
	$(HYDRO) compile -t portable -I . -I $(SAPPHIRE_ROOT) $< -o $@

user/tools/pack/core/grd1.asm: user/tools/pack/core/grd1.hydro
	$(HYDRO) compile -t portable -I . -I $(SAPPHIRE_ROOT) $< -o $@

user/tools/pack/core/app_bundle.asm: user/tools/pack/core/app_bundle.hydro user/tools/pack/core/grd1.hydro user/tools/pack/core/gex_bridge.asm exe/exe.asm exe/abi/exe.asm $(wildcard user/vex/*.asm) $(wildcard user/lib/gfx/*.asm) $(wildcard user/lib/milotic/*.hydro)
	$(HYDRO) compile -t portable -I . -I $(SAPPHIRE_ROOT) $< -o $@

user/tools/pack/cli/cli_core.asm: user/tools/pack/cli/cli_core.hydro user/tools/pack/core/grd1.hydro user/tools/pack/core/app_bundle.hydro user/tools/pack/core/gex_bridge.asm exe/exe.asm exe/abi/exe.asm user/tools/pack/cli/host_io.asm $(wildcard user/vex/*.asm) $(wildcard user/lib/gfx/*.asm) $(wildcard user/lib/milotic/*.hydro)
	$(HYDRO) compile -t portable -I . -I $(SAPPHIRE_ROOT) $< -o $@

user/tools/pack/tests/test_core.asm: user/tools/pack/tests/test_core.hydro user/tools/pack/core/grd1.hydro user/tools/pack/core/app_bundle.hydro user/tools/pack/core/gex_bridge.asm exe/exe.asm exe/abi/exe.asm user/tools/pack/cli/cli_core.hydro user/tools/pack/cli/host_io.asm $(wildcard user/vex/*.asm) $(wildcard user/lib/gfx/*.asm) $(wildcard user/lib/milotic/*.hydro)
	$(HYDRO) compile -t portable -I . -I $(SAPPHIRE_ROOT) $< -o $@

$(OVERSEER_X64): user/overseer/overseer.asm user/lib/boot_tui.asm user/lib/grd1.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) | $(BUILD_DIR)
	$(BUILD_USER_X64)

$(OVERSEER_ARM64): user/overseer/overseer.asm user/lib/boot_tui.asm user/lib/grd1.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)

$(M4CHK_X64): user/tests/m4_check.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) | $(BUILD_DIR)
	$(BUILD_USER_X64)

$(M4CHK_ARM64): user/tests/m4_check.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)

$(NETWORK_X64): user/network/network.asm user/network/tcp_core.asm user/lib/system_calls.asm user/lib/network_messages.asm $(wildcard src/l0_abi/*.asm) | $(BUILD_DIR)
	$(BUILD_USER_X64)

$(NETWORK_ARM64): user/network/network.asm user/network/tcp_core.asm user/lib/system_calls.asm user/lib/network_messages.asm $(wildcard src/l0_abi/*.asm) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)

$(STORAGE_X64): user/gfs/service/storage.asm user/gfs/service/storage_server.asm $(wildcard user/gfs/core/*.asm) $(wildcard user/gfs/protocol/*.asm) $(wildcard user/gfs/shim/*.asm) user/lib/system_calls.asm user/lib/console_messages.asm $(wildcard src/l0_abi/*.asm) | $(BUILD_DIR)
	$(BUILD_USER_X64)

$(STORAGE_ARM64): user/gfs/service/storage.asm user/gfs/service/storage_server.asm $(wildcard user/gfs/core/*.asm) $(wildcard user/gfs/protocol/*.asm) $(wildcard user/gfs/shim/*.asm) user/lib/system_calls.asm user/lib/console_messages.asm $(wildcard src/l0_abi/*.asm) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)

$(SHELL_X64): user/shell/shell.asm user/shell/panes_core.asm user/shell/files.asm $(KAHLUA_SENTINEL) $(wildcard user/kahlua/kahlua/*.asm) $(wildcard user/lib/*.asm) user/gfs/protocol/storage_protocol.asm $(wildcard src/l0_abi/*.asm) | $(BUILD_DIR)
	$(BUILD_USER_X64)

$(SHELL_ARM64): user/shell/shell.asm user/shell/panes_core.asm user/shell/files.asm $(KAHLUA_SENTINEL) $(wildcard user/kahlua/kahlua/*.asm) $(wildcard user/lib/*.asm) user/gfs/protocol/storage_protocol.asm $(wildcard src/l0_abi/*.asm) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)

$(AGENT_X64): user/agent/agent.asm user/agent/agent_core.asm user/agent/sse.asm user/agent/json_util.asm $(wildcard user/lib/*.asm) $(wildcard src/l0_abi/*.asm) | $(BUILD_DIR)
	$(BUILD_USER_X64)

$(AGENT_ARM64): user/agent/agent.asm user/agent/agent_core.asm user/agent/sse.asm user/agent/json_util.asm $(wildcard user/lib/*.asm) $(wildcard src/l0_abi/*.asm) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)

$(CLOCK_X64): user/apps/clock.asm $(wildcard user/lib/*.asm) $(wildcard src/l0_abi/*.asm) | $(BUILD_DIR)
	$(BUILD_USER_X64)

$(CLOCK_ARM64): user/apps/clock.asm $(wildcard user/lib/*.asm) $(wildcard src/l0_abi/*.asm) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)

$(LUA_X64): user/apps/lua.asm $(KAHLUA_SENTINEL) $(wildcard user/kahlua/kahlua/*.asm) $(wildcard user/lib/*.asm) $(wildcard src/l0_abi/*.asm) | $(BUILD_DIR)
	$(BUILD_USER_X64)

$(LUA_ARM64): user/apps/lua.asm $(KAHLUA_SENTINEL) $(wildcard user/kahlua/kahlua/*.asm) $(wildcard user/lib/*.asm) $(wildcard src/l0_abi/*.asm) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)

user/tools/gcheck/core/check_bins.asm: user/tools/gcheck/core/check_bins.hydro exe/abi/exe.asm
	$(HYDRO) compile -t portable -I . -I $(SAPPHIRE_ROOT) $< -o $@

user/tools/gcheck/cli/cli_core.asm: user/tools/gcheck/cli/cli_core.hydro user/tools/gcheck/core/check_bins.hydro user/tools/gcheck/core/lint_and_g1.hydro user/tools/gcheck/cli/host_io.asm
	$(HYDRO) compile -t portable -I . -I $(SAPPHIRE_ROOT) $< -o $@

user/tools/gcheck/tests/test_core.asm: user/tools/gcheck/tests/test_core.hydro user/tools/gcheck/core/check_bins.hydro user/tools/gcheck/core/lint_and_g1.hydro user/tools/gcheck/cli/cli_core.hydro user/tools/gcheck/cli/host_io.asm user/tools/gcheck/tests/test_io.asm
	$(HYDRO) compile -t portable -I . -I $(SAPPHIRE_ROOT) $< -o $@

$(GCHECK_TOOL): user/tools/gcheck/cli/gcheck_host.asm user/tools/gcheck/cli/host_io.asm user/tools/gcheck/cli/cli_core.asm $(wildcard user/tools/gcheck/core/*.asm) | $(BUILD_DIR)
	$(BUILD_HOST_BIN)

$(HELLO_X64): user/apps/hello.asm $(wildcard user/lib/*.asm) $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_X64)
	./$(GCHECK_TOOL) exe --arch x86_64 --kind user $@

$(HELLO_ARM64): user/apps/hello.asm $(wildcard user/lib/*.asm) $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)
	./$(GCHECK_TOOL) exe --arch aarch64 --kind user $@

$(INFO_X64): user/apps/info.asm $(wildcard user/lib/*.asm) $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_X64)
	./$(GCHECK_TOOL) exe --arch x86_64 --kind user $@

$(INFO_ARM64): user/apps/info.asm $(wildcard user/lib/*.asm) $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)
	./$(GCHECK_TOOL) exe --arch aarch64 --kind user $@

$(GLYF_X64): user/glyf/cli/glyf_ruby.asm $(wildcard user/glyf/core/*.asm) user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_X64)
	./$(GCHECK_TOOL) exe --arch x86_64 --kind user $@

$(GLYF_ARM64): user/glyf/cli/glyf_ruby.asm $(wildcard user/glyf/core/*.asm) user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)
	./$(GCHECK_TOOL) exe --arch aarch64 --kind user $@

$(GLYF_TOOL): user/glyf/cli/glyf_host.asm user/glyf/cli/host_io.asm user/glyf/cli/cli_core.asm $(wildcard user/glyf/core/*.asm) | $(BUILD_DIR)
	$(BUILD_HOST_BIN)

$(GIMG_X64): user/tools/gimg/cli/gimg_ruby.asm $(wildcard user/tools/gimg/core/*.asm) user/lib/gfx/jpeg.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_X64)
	./$(GCHECK_TOOL) exe --arch x86_64 --kind user $@

$(GIMG_ARM64): user/tools/gimg/cli/gimg_ruby.asm $(wildcard user/tools/gimg/core/*.asm) user/lib/gfx/jpeg.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)
	./$(GCHECK_TOOL) exe --arch aarch64 --kind user $@

$(GIMG_TOOL): user/tools/gimg/cli/gimg_host.asm user/tools/gimg/cli/host_io.asm user/tools/gimg/cli/cli_core.asm $(wildcard user/tools/gimg/core/*.asm) user/lib/gfx/jpeg.asm | $(BUILD_DIR)
	$(BUILD_HOST_BIN)

$(VEX_X64): user/vex/cli/vex_ruby.asm $(wildcard user/vex/*.asm) $(wildcard user/vex/pack/*.asm) $(wildcard user/lib/gfx/*.asm) user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_X64)
	./$(GCHECK_TOOL) exe --arch x86_64 --kind user $@

$(VEX_ARM64): user/vex/cli/vex_ruby.asm $(wildcard user/vex/*.asm) $(wildcard user/vex/pack/*.asm) $(wildcard user/lib/gfx/*.asm) user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)
	./$(GCHECK_TOOL) exe --arch aarch64 --kind user $@

$(VEX_TOOL): user/vex/cli/vex_host.asm user/vex/cli/host_io.asm user/vex/cli/cli_core.asm $(wildcard user/vex/*.asm) $(wildcard user/vex/pack/*.asm) $(wildcard user/lib/gfx/*.asm) | $(BUILD_DIR)
	$(BUILD_HOST_BIN)

$(PACK_X64): user/tools/pack/cli/pack_ruby.asm user/tools/pack/core/grd1.asm user/tools/pack/core/app_bundle.asm user/tools/pack/core/gex_bridge.asm user/tools/pack/core/ipc_proto.asm $(wildcard exe/*.asm exe/abi/*.asm) $(wildcard user/vex/*.asm) $(wildcard user/lib/gfx/*.asm) $(wildcard user/lib/milotic/*.asm) user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_X64)
	./$(GCHECK_TOOL) exe --arch x86_64 --kind user $@

$(PACK_ARM64): user/tools/pack/cli/pack_ruby.asm user/tools/pack/core/grd1.asm user/tools/pack/core/app_bundle.asm user/tools/pack/core/gex_bridge.asm user/tools/pack/core/ipc_proto.asm $(wildcard exe/*.asm exe/abi/*.asm) $(wildcard user/vex/*.asm) $(wildcard user/lib/gfx/*.asm) $(wildcard user/lib/milotic/*.asm) user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)
	./$(GCHECK_TOOL) exe --arch aarch64 --kind user $@

$(PACK_TOOL): user/tools/pack/cli/pack_host.asm user/tools/pack/cli/host_io.asm user/tools/pack/cli/cli_core.asm user/tools/pack/core/grd1.asm user/tools/pack/core/app_bundle.asm user/tools/pack/core/gex_bridge.asm $(wildcard exe/*.asm exe/abi/*.asm) $(wildcard user/vex/*.asm) $(wildcard user/lib/gfx/*.asm) $(wildcard user/lib/milotic/*.asm) | $(BUILD_DIR)
	$(BUILD_HOST_BIN)

$(GFS_X64): user/gfs/cli/gfs_ruby.asm $(wildcard user/gfs/core/*.asm) user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_X64)
	./$(GCHECK_TOOL) exe --arch x86_64 --kind user $@

$(GFS_ARM64): user/gfs/cli/gfs_ruby.asm $(wildcard user/gfs/core/*.asm) user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)
	./$(GCHECK_TOOL) exe --arch aarch64 --kind user $@

$(GFS_TOOL): user/gfs/cli/gfs_host.asm user/gfs/cli/host_io.asm user/gfs/cli/cli_core.asm $(wildcard user/gfs/core/*.asm) | $(BUILD_DIR)
	$(BUILD_HOST_BIN)

$(SIGNER_X64): user/signer/signer.asm $(wildcard exe/*.asm exe/abi/*.asm) user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_X64)
	./$(GCHECK_TOOL) exe --arch x86_64 --kind user $@

$(SIGNER_ARM64): user/signer/signer.asm $(wildcard exe/*.asm exe/abi/*.asm) user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)
	./$(GCHECK_TOOL) exe --arch aarch64 --kind user $@

$(UPDATE_X64): user/updater/updater.asm $(wildcard exe/*.asm exe/abi/*.asm) user/lib/storage.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_X64)
	./$(GCHECK_TOOL) exe --arch x86_64 --kind user $@

$(UPDATE_ARM64): user/updater/updater.asm $(wildcard exe/*.asm exe/abi/*.asm) user/lib/storage.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)
	./$(GCHECK_TOOL) exe --arch aarch64 --kind user $@

$(SAPPHIRE_X64): user/toolchain/sapphire_ruby.asm user/toolchain/sapphire_os_ruby.asm user/lib/storage.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	@mkdir -p $(BUILD_DIR)/x64
	$(KYOGRE) build --emit exe --target sysv_x64 --prune -I . -I $(SAPPHIRE_ROOT)/src -o $@ $<
	./$(GCHECK_TOOL) exe --arch x86_64 --kind user $@

$(SAPPHIRE_ARM64): user/toolchain/sapphire_ruby.asm user/toolchain/sapphire_os_ruby.asm user/lib/storage.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	@mkdir -p $(BUILD_DIR)/arm64
	$(KYOGRE) build --emit exe --target aapcs64 -I . -I $(SAPPHIRE_ROOT)/src -o $@ $<
	./$(GCHECK_TOOL) exe --arch aarch64 --kind user $@

$(HYDRO_X64): user/toolchain/hydro_ruby.asm user/toolchain/hydro_os_ruby.asm user/lib/storage.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	@mkdir -p $(BUILD_DIR)/x64
	$(KYOGRE) build --emit exe --target sysv_x64 --prune -I . -I $(SAPPHIRE_ROOT)/tools/hydro -o $@ $<
	./$(GCHECK_TOOL) exe --arch x86_64 --kind user $@

$(HYDRO_ARM64): user/toolchain/hydro_ruby.asm user/toolchain/hydro_os_ruby.asm user/lib/storage.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	@mkdir -p $(BUILD_DIR)/arm64
	$(KYOGRE) build --emit exe --target aapcs64 --prune -I . -I $(SAPPHIRE_ROOT)/tools/hydro -o $@ $<
	./$(GCHECK_TOOL) exe --arch aarch64 --kind user $@

$(DRV_RNG_X64): user/drivers/virtio_rng/virtio_rng.asm user/lib/driver.asm user/lib/handover.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_X64)
	./$(GCHECK_TOOL) exe --arch x86_64 --kind user $@

$(DRV_RNG_ARM64): user/drivers/virtio_rng/virtio_rng.asm user/lib/driver.asm user/lib/handover.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)
	./$(GCHECK_TOOL) exe --arch aarch64 --kind user $@

$(DRV_BLK_X64): user/drivers/virtio_blk/virtio_blk.asm user/lib/driver.asm user/lib/handover.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_X64)
	./$(GCHECK_TOOL) exe --arch x86_64 --kind user $@

$(DRV_BLK_ARM64): user/drivers/virtio_blk/virtio_blk.asm user/lib/driver.asm user/lib/handover.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)
	./$(GCHECK_TOOL) exe --arch aarch64 --kind user $@

$(DRV_NET_X64): user/drivers/virtio_net/virtio_net.asm user/lib/driver.asm user/lib/handover.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_X64)
	./$(GCHECK_TOOL) exe --arch x86_64 --kind user $@

$(DRV_NET_ARM64): user/drivers/virtio_net/virtio_net.asm user/lib/driver.asm user/lib/handover.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)
	./$(GCHECK_TOOL) exe --arch aarch64 --kind user $@

$(DRV_NVME_X64): user/drivers/nvme/nvme.asm user/lib/driver.asm user/lib/handover.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_X64)
	./$(GCHECK_TOOL) exe --arch x86_64 --kind user $@

$(DRV_NVME_ARM64): user/drivers/nvme/nvme.asm user/lib/driver.asm user/lib/handover.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)
	./$(GCHECK_TOOL) exe --arch aarch64 --kind user $@

$(DRV_E1000E_X64): user/drivers/e1000e/e1000e.asm user/lib/driver.asm user/lib/handover.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_X64)
	./$(GCHECK_TOOL) exe --arch x86_64 --kind user $@

$(DRV_E1000E_ARM64): user/drivers/e1000e/e1000e.asm user/lib/driver.asm user/lib/handover.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)
	./$(GCHECK_TOOL) exe --arch aarch64 --kind user $@

$(DRV_IGB_X64): user/drivers/igb/igb.asm user/lib/driver.asm user/lib/handover.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_X64)
	./$(GCHECK_TOOL) exe --arch x86_64 --kind user $@

$(DRV_IGB_ARM64): user/drivers/igb/igb.asm user/lib/driver.asm user/lib/handover.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)
	./$(GCHECK_TOOL) exe --arch aarch64 --kind user $@

$(DRV_R8169_X64): user/drivers/r8169/r8169.asm user/drivers/r8169/r8169_core.asm user/lib/driver.asm user/lib/handover.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_X64)
	./$(GCHECK_TOOL) exe --arch x86_64 --kind user $@

$(DRV_R8169_ARM64): user/drivers/r8169/r8169.asm user/drivers/r8169/r8169_core.asm user/lib/driver.asm user/lib/handover.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)
	./$(GCHECK_TOOL) exe --arch aarch64 --kind user $@

$(DRV_XHCI_X64): user/drivers/xhci/xhci.asm user/lib/driver.asm user/lib/handover.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_X64)
	./$(GCHECK_TOOL) exe --arch x86_64 --kind user $@

$(DRV_XHCI_ARM64): user/drivers/xhci/xhci.asm user/lib/driver.asm user/lib/handover.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)
	./$(GCHECK_TOOL) exe --arch aarch64 --kind user $@

$(DRV_DISP_INTEL_X64): user/drivers/disp_intel/disp_intel.asm user/drivers/disp_intel/disp_intel_core.asm user/lib/driver.asm user/lib/handover.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_X64)
	./$(GCHECK_TOOL) exe --arch x86_64 --kind user $@

$(DRV_DISP_INTEL_ARM64): user/drivers/disp_intel/disp_intel.asm user/drivers/disp_intel/disp_intel_core.asm user/lib/driver.asm user/lib/handover.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) $(GCHECK_TOOL) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)
	./$(GCHECK_TOOL) exe --arch aarch64 --kind user $@

$(PORYGON_X64): user/emerald/porygon/porygon.asm $(wildcard user/emerald/porygon/*.asm) $(wildcard user/lib/gfx/*.asm) $(wildcard user/vex/*.asm) $(wildcard user/lib/emerald/*.asm) user/lib/grd1.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) | $(BUILD_DIR)
	$(BUILD_USER_X64)

$(PORYGON_ARM64): user/emerald/porygon/porygon.asm $(wildcard user/emerald/porygon/*.asm) $(wildcard user/lib/gfx/*.asm) $(wildcard user/vex/*.asm) $(wildcard user/lib/emerald/*.asm) user/lib/grd1.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)

$(WINGULL_X64): user/emerald/wingull/wingull.asm user/emerald/wingull/wingull_core.asm user/emerald/common/panel_ui.asm $(wildcard user/lib/gfx/*.asm) $(wildcard user/vex/*.asm) $(wildcard user/lib/emerald/*.asm) user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) | $(BUILD_DIR)
	$(BUILD_USER_X64)

$(WINGULL_ARM64): user/emerald/wingull/wingull.asm user/emerald/wingull/wingull_core.asm user/emerald/common/panel_ui.asm $(wildcard user/lib/gfx/*.asm) $(wildcard user/vex/*.asm) $(wildcard user/lib/emerald/*.asm) user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)

$(PELIPPER_X64): user/emerald/pelipper/pelipper.asm user/emerald/pelipper/pelipper_core.asm user/emerald/common/panel_ui.asm $(wildcard user/lib/gfx/*.asm) $(wildcard user/vex/*.asm) $(wildcard user/lib/emerald/*.asm) user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) | $(BUILD_DIR)
	$(BUILD_USER_X64)

$(PELIPPER_ARM64): user/emerald/pelipper/pelipper.asm user/emerald/pelipper/pelipper_core.asm user/emerald/common/panel_ui.asm $(wildcard user/lib/gfx/*.asm) $(wildcard user/vex/*.asm) $(wildcard user/lib/emerald/*.asm) user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)

$(EMERALD_X64): user/emerald/session/emerald.asm user/emerald/session/session_core.asm user/lib/gfx/math.asm user/lib/gfx/color.asm $(wildcard user/lib/emerald/*.asm) user/lib/grd1.asm user/lib/storage.asm user/gfs/protocol/storage_protocol.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) | $(BUILD_DIR)
	$(BUILD_USER_X64)

$(EMERALD_ARM64): user/emerald/session/emerald.asm user/emerald/session/session_core.asm user/lib/gfx/math.asm user/lib/gfx/color.asm $(wildcard user/lib/emerald/*.asm) user/lib/grd1.asm user/lib/storage.asm user/gfs/protocol/storage_protocol.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)

$(MILOTIC_X64): user/milotic/milotic.asm user/milotic/runner_core.asm $(wildcard user/lib/milotic/*.asm) $(wildcard user/lib/gfx/*.asm) $(wildcard user/vex/*.asm) $(wildcard user/lib/emerald/*.asm) user/lib/grd1.asm user/lib/storage.asm user/gfs/protocol/storage_protocol.asm $(KAHLUA_SENTINEL) $(wildcard user/kahlua/kahlua/*.asm) assets/emerald/styles/system.css user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) | $(BUILD_DIR)
	$(BUILD_USER_X64)

$(MILOTIC_ARM64): user/milotic/milotic.asm user/milotic/runner_core.asm $(wildcard user/lib/milotic/*.asm) $(wildcard user/lib/gfx/*.asm) $(wildcard user/vex/*.asm) $(wildcard user/lib/emerald/*.asm) user/lib/grd1.asm user/lib/storage.asm user/gfs/protocol/storage_protocol.asm $(KAHLUA_SENTINEL) $(wildcard user/kahlua/kahlua/*.asm) assets/emerald/styles/system.css user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)

$(TERMINAL_X64): user/apps/terminal/terminal.asm user/apps/terminal/terminal_core.asm $(wildcard user/lib/gfx/*.asm) $(wildcard user/vex/*.asm) $(wildcard user/lib/emerald/*.asm) user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) | $(BUILD_DIR)
	$(BUILD_USER_X64)

$(TERMINAL_ARM64): user/apps/terminal/terminal.asm user/apps/terminal/terminal_core.asm $(wildcard user/lib/gfx/*.asm) $(wildcard user/vex/*.asm) $(wildcard user/lib/emerald/*.asm) user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)

$(CODE_X64): user/apps/code/code.asm user/apps/code/code_core.asm $(wildcard user/lib/gfx/*.asm) $(wildcard user/vex/*.asm) $(wildcard user/lib/emerald/*.asm) user/lib/storage.asm user/gfs/protocol/storage_protocol.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) | $(BUILD_DIR)
	$(BUILD_USER_X64)

$(CODE_ARM64): user/apps/code/code.asm user/apps/code/code_core.asm $(wildcard user/lib/gfx/*.asm) $(wildcard user/vex/*.asm) $(wildcard user/lib/emerald/*.asm) user/lib/storage.asm user/gfs/protocol/storage_protocol.asm user/lib/system_calls.asm $(wildcard src/l0_abi/*.asm) | $(BUILD_DIR)
	$(BUILD_USER_ARM64)

# ---- Emerald Desktop Asset Archive & Self-Contained .app Bundles ----
$(BUILD_DIR)/default_light.qoi: assets/emerald/wallpapers/default_light.png $(GIMG_TOOL) | $(BUILD_DIR)
	./$(GIMG_TOOL) png-to-qoi $< $@

$(BUILD_DIR)/default_dark.qoi: assets/emerald/wallpapers/default_dark.png $(GIMG_TOOL) | $(BUILD_DIR)
	./$(GIMG_TOOL) png-to-qoi $< $@

$(EMERALD_GRD): assets/emerald/fonts/fonts.glyf assets/emerald/icons/icons.vpk $(BUILD_DIR)/default_light.qoi $(BUILD_DIR)/default_dark.qoi $(PACK_TOOL) | $(BUILD_DIR)
	./$(PACK_TOOL) initrd -o $@ \
		fonts.glyf=assets/emerald/fonts/fonts.glyf \
		icons.vpk=assets/emerald/icons/icons.vpk \
		default_light.qoi=$(BUILD_DIR)/default_light.qoi \
		default_dark.qoi=$(BUILD_DIR)/default_dark.qoi

$(SHOWCASE_APP): $(wildcard user/apps/showcase/*) $(PACK_TOOL) | $(BUILD_DIR)
	@mkdir -p $(BUILD_DIR)/apps
	./$(PACK_TOOL) app user/apps/showcase -o $@

$(SETTINGS_APP): $(wildcard user/apps/klink/*) $(PACK_TOOL) | $(BUILD_DIR)
	@mkdir -p $(BUILD_DIR)/apps
	./$(PACK_TOOL) app user/apps/klink -o $@

$(FILES_APP): $(wildcard user/apps/files/*) $(PACK_TOOL) | $(BUILD_DIR)
	@mkdir -p $(BUILD_DIR)/apps
	./$(PACK_TOOL) app user/apps/files -o $@

$(ONBOARDING_APP): $(wildcard user/apps/onboarding/*) $(PACK_TOOL) | $(BUILD_DIR)
	@mkdir -p $(BUILD_DIR)/apps
	./$(PACK_TOOL) app user/apps/onboarding -o $@

$(CALCULATOR_APP): $(wildcard user/apps/calculator/*) $(PACK_TOOL) | $(BUILD_DIR)
	@mkdir -p $(BUILD_DIR)/apps
	./$(PACK_TOOL) app user/apps/calculator -o $@

$(MONITOR_APP): $(wildcard user/apps/monitor/*) $(PACK_TOOL) | $(BUILD_DIR)
	@mkdir -p $(BUILD_DIR)/apps
	./$(PACK_TOOL) app user/apps/monitor -o $@

$(VIEWER_APP): $(wildcard user/apps/viewer/*) $(PACK_TOOL) | $(BUILD_DIR)
	@mkdir -p $(BUILD_DIR)/apps
	./$(PACK_TOOL) app user/apps/viewer -o $@

$(TERMINAL_APP_X64): user/apps/terminal/app.toml user/apps/terminal/icon.vex $(TERMINAL_X64) $(PACK_TOOL) | $(BUILD_DIR)
	@mkdir -p $(BUILD_DIR)/x64/apps $(BUILD_DIR)/stage/x64/Terminal.app
	@cp user/apps/terminal/app.toml user/apps/terminal/icon.vex $(BUILD_DIR)/stage/x64/Terminal.app/
	@cp $(TERMINAL_X64) $(BUILD_DIR)/stage/x64/Terminal.app/main.exe
	./$(PACK_TOOL) app $(BUILD_DIR)/stage/x64/Terminal.app -o $@

$(TERMINAL_APP_ARM64): user/apps/terminal/app.toml user/apps/terminal/icon.vex $(TERMINAL_ARM64) $(PACK_TOOL) | $(BUILD_DIR)
	@mkdir -p $(BUILD_DIR)/arm64/apps $(BUILD_DIR)/stage/arm64/Terminal.app
	@cp user/apps/terminal/app.toml user/apps/terminal/icon.vex $(BUILD_DIR)/stage/arm64/Terminal.app/
	@cp $(TERMINAL_ARM64) $(BUILD_DIR)/stage/arm64/Terminal.app/main.exe
	./$(PACK_TOOL) app $(BUILD_DIR)/stage/arm64/Terminal.app -o $@

$(CODE_APP_X64): user/apps/code/app.toml user/apps/code/icon.vex $(CODE_X64) $(PACK_TOOL) | $(BUILD_DIR)
	@mkdir -p $(BUILD_DIR)/x64/apps $(BUILD_DIR)/stage/x64/Code.app
	@cp user/apps/code/app.toml user/apps/code/icon.vex $(BUILD_DIR)/stage/x64/Code.app/
	@cp $(CODE_X64) $(BUILD_DIR)/stage/x64/Code.app/main.exe
	./$(PACK_TOOL) app $(BUILD_DIR)/stage/x64/Code.app -o $@

$(CODE_APP_ARM64): user/apps/code/app.toml user/apps/code/icon.vex $(CODE_ARM64) $(PACK_TOOL) | $(BUILD_DIR)
	@mkdir -p $(BUILD_DIR)/arm64/apps $(BUILD_DIR)/stage/arm64/Code.app
	@cp user/apps/code/app.toml user/apps/code/icon.vex $(BUILD_DIR)/stage/arm64/Code.app/
	@cp $(CODE_ARM64) $(BUILD_DIR)/stage/arm64/Code.app/main.exe
	./$(PACK_TOOL) app $(BUILD_DIR)/stage/arm64/Code.app -o $@

initrd: $(INITRD_X64) $(INITRD_ARM64)

$(INITRD_X64): $(OVERSEER_X64) $(M4CHK_X64) $(NETWORK_X64) $(STORAGE_X64) $(SHELL_X64) $(AGENT_X64) $(CLOCK_X64) $(LUA_X64) $(EMERALD_X64) $(PORYGON_X64) $(WINGULL_X64) $(PELIPPER_X64) $(MILOTIC_X64) $(TERMINAL_X64) $(EMERALD_GRD) user/boot.toml user/startup.lua $(PACK_TOOL) $(GCHECK_TOOL)
	./$(GCHECK_TOOL) exe --arch x86_64 --kind user $(OVERSEER_X64) $(M4CHK_X64) $(NETWORK_X64) $(STORAGE_X64) $(SHELL_X64) $(AGENT_X64) $(CLOCK_X64) $(LUA_X64) $(EMERALD_X64) $(PORYGON_X64) $(WINGULL_X64) $(PELIPPER_X64) $(MILOTIC_X64) $(TERMINAL_X64)
	./$(PACK_TOOL) initrd -o $@ overseer.exe=$(OVERSEER_X64) m4_check.exe=$(M4CHK_X64) network.exe=$(NETWORK_X64) storage.exe=$(STORAGE_X64) shell.exe=$(SHELL_X64) agent.exe=$(AGENT_X64) clock.exe=$(CLOCK_X64) lua.exe=$(LUA_X64) emerald.exe=$(EMERALD_X64) porygon.exe=$(PORYGON_X64) wingull.exe=$(WINGULL_X64) pelipper.exe=$(PELIPPER_X64) milotic.exe=$(MILOTIC_X64) terminal.exe=$(TERMINAL_X64) emerald.grd=$(EMERALD_GRD) boot.toml=user/boot.toml startup.lua=user/startup.lua

$(INITRD_ARM64): $(OVERSEER_ARM64) $(M4CHK_ARM64) $(NETWORK_ARM64) $(STORAGE_ARM64) $(SHELL_ARM64) $(AGENT_ARM64) $(CLOCK_ARM64) $(LUA_ARM64) $(EMERALD_ARM64) $(PORYGON_ARM64) $(WINGULL_ARM64) $(PELIPPER_ARM64) $(MILOTIC_ARM64) $(TERMINAL_ARM64) $(EMERALD_GRD) user/boot.toml user/startup.lua $(PACK_TOOL) $(GCHECK_TOOL)
	./$(GCHECK_TOOL) exe --arch aarch64 --kind user $(OVERSEER_ARM64) $(M4CHK_ARM64) $(NETWORK_ARM64) $(STORAGE_ARM64) $(SHELL_ARM64) $(AGENT_ARM64) $(CLOCK_ARM64) $(LUA_ARM64) $(EMERALD_ARM64) $(PORYGON_ARM64) $(WINGULL_ARM64) $(PELIPPER_ARM64) $(MILOTIC_ARM64) $(TERMINAL_ARM64)
	./$(PACK_TOOL) initrd -o $@ overseer.exe=$(OVERSEER_ARM64) m4_check.exe=$(M4CHK_ARM64) network.exe=$(NETWORK_ARM64) storage.exe=$(STORAGE_ARM64) shell.exe=$(SHELL_ARM64) agent.exe=$(AGENT_ARM64) clock.exe=$(CLOCK_ARM64) lua.exe=$(LUA_ARM64) emerald.exe=$(EMERALD_ARM64) porygon.exe=$(PORYGON_ARM64) wingull.exe=$(WINGULL_ARM64) pelipper.exe=$(PELIPPER_ARM64) milotic.exe=$(MILOTIC_ARM64) terminal.exe=$(TERMINAL_ARM64) emerald.grd=$(EMERALD_GRD) boot.toml=user/boot.toml startup.lua=user/startup.lua

# ---- Static Gates (G0 contracts + --no-simd + [pin-clobber], G3 EXE1 W^X, G5 DAG/LOC/Stdlib) ----
check-toolchain:
	$(PYTHON) tools/ci/host_env.py --check-toolchain

update-status: all
	$(KYOGRE) status $(KERNEL_X64)
	$(KYOGRE) status $(KERNEL_ARM64)
	$(KYOGRE) status $(BUILD_DIR)/x64
	$(KYOGRE) status $(BUILD_DIR)/arm64

lint: $(GCHECK_TOOL)
	./$(GCHECK_TOOL) lint

check: check-toolchain lint kernel $(GCHECK_TOOL)
	./$(GCHECK_TOOL) g1 --sapphire $(SAPPHIRE) --spine src/spine.asm
	$(SAPPHIRE) check --no-simd --pin-safe --target sysv_x64,aapcs64 --contracts tools/ci/boot_common_check.asm
	$(MAKE) wx

wx: $(KERNEL_X64) $(KERNEL_ARM64) $(GCHECK_TOOL)
	./$(GCHECK_TOOL) exe --arch x86_64 $(KERNEL_X64)
	./$(GCHECK_TOOL) exe --arch aarch64 $(KERNEL_ARM64)

# ---- Milestone M0 Direct-Boot Tests ----
test-m0: check direct $(GCHECK_TOOL)
	./$(GCHECK_TOOL) arm64-image --image $(IMG_ARM64) --kernel-elf $(KERNEL_ARM64)
	$(PYTHON) tools/ci/run_qemu.py --arch x86_64 --image $(PVH_X64) --expect "[RUBY] M0 OK arch=x86_64"
	@if command -v $(QEMU_ARM64) >/dev/null 2>&1; then \
		$(PYTHON) tools/ci/run_qemu.py --arch aarch64 --image $(IMG_ARM64) --expect "[RUBY] M0 OK arch=aarch64"; \
	else \
		echo "[WARN] $(QEMU_ARM64) not installed on host; aarch64 static checks, EXE1 W^X, --no-simd & Image verification PASSED (runtime skipped)"; \
	fi

test-m0-neg: kernel | $(BUILD_DIR)
	$(PYTHON) tools/ci/test_m0_negative.py --kyogre $(KYOGRE) --build-dir $(BUILD_DIR)

# ---- Milestone M1 Full Suite (PMM, W^X VMM, VM_GUARD_BOTH, Traps/ExFixup, Heap, Timers, G1/G3) ----
test-m1: check direct
	$(PYTHON) tools/ci/run_qemu.py --arch x86_64 --image $(PVH_X64) --append=--ktest=m1 --expect "[KTEST-RESULT] PASS passed=7 failed=0"
	@if command -v $(QEMU_ARM64) >/dev/null 2>&1; then \
		$(PYTHON) tools/ci/run_qemu.py --arch aarch64 --image $(IMG_ARM64) --append=--ktest=m1 --expect "[KTEST-RESULT] PASS passed=7 failed=0"; \
		$(PYTHON) tools/ci/run_qemu.py --arch aarch64 --image $(IMG_ARM64) --cpu cortex-a72 --append=--ktest=m1 --expect "[KTEST-RESULT] PASS passed=7 failed=0"; \
	else \
		echo "[WARN] $(QEMU_ARM64) not installed on host; aarch64 G0/G1/G3/G5 static & EXE1/Image proofs PASSED (runtime skipped)"; \
	fi

# ---- Milestone M2 UEFI PE32+ Bootloaders & Live OVMF/AAVMF Parity Suite ----
test-m2: check uefi $(GCHECK_TOOL)
	./$(GCHECK_TOOL) uefi --arch x86_64 $(UEFI_X64)
	./$(GCHECK_TOOL) uefi --arch aarch64 $(UEFI_ARM64)
	@rm -rf $(ESP_X64) && mkdir -p $(ESP_X64)/EFI/BOOT
	@cp $(UEFI_X64) $(ESP_X64)/EFI/BOOT/BOOTX64.EFI
	@cp $(KERNEL_X64) $(ESP_X64)/ruby.exe
	@printf '%s\n' '--ktest=m2' > $(ESP_X64)/cmdline.txt
	@cmp -s $(KERNEL_X64) $(ESP_X64)/ruby.exe
	$(PYTHON) tools/ci/run_qemu.py --arch x86_64 --uefi --ovmf-code $(OVMF_CODE) --ovmf-vars $(OVMF_VARS) \
		--esp $(ESP_X64) --expect "[KTEST-RESULT] PASS passed=8 failed=0"
	@if command -v $(QEMU_ARM64) >/dev/null 2>&1 && [ -f "$(AAVMF_CODE)" ]; then \
		rm -rf $(ESP_ARM64) && mkdir -p $(ESP_ARM64)/EFI/BOOT; \
		cp $(UEFI_ARM64) $(ESP_ARM64)/EFI/BOOT/BOOTAA64.EFI; \
		cp $(KERNEL_ARM64) $(ESP_ARM64)/ruby.exe; \
		printf '%s\n' '--ktest=m2' > $(ESP_ARM64)/cmdline.txt; \
		$(PYTHON) tools/ci/run_qemu.py --arch aarch64 --uefi --ovmf-code $(AAVMF_CODE) --ovmf-vars $(AAVMF_VARS) \
			--esp $(ESP_ARM64) --expect "[KTEST-RESULT] PASS passed=8 failed=0"; \
	else \
		echo "[WARN] $(QEMU_ARM64) or $(AAVMF_CODE) not installed on host; BOOTAA64.EFI PE32+ & contract proofs PASSED (runtime skipped)"; \
	fi

# ---- Real-Hardware & >4 GiB Memory Stress CI Gate (PVH/Direct 6G, Non-SMAP, OVMF 6G, AAVMF) ----
test-hw-stress: check direct uefi
	$(PYTHON) tools/ci/run_qemu.py --arch x86_64 --image $(PVH_X64) --smp 4 --mem 6G --timeout 30 \
		--append=--ktest=m3 --expect "[KTEST-RESULT] PASS passed=12 failed=0"
	$(PYTHON) tools/ci/run_qemu.py --arch x86_64 --image $(PVH_X64) --cpu qemu64,+nx --smp 4 --mem 256M --timeout 20 \
		--append=--ktest=m3 --expect "[KTEST-RESULT] PASS passed=12 failed=0"
	@rm -rf $(ESP_X64) && mkdir -p $(ESP_X64)/EFI/BOOT
	@cp $(UEFI_X64) $(ESP_X64)/EFI/BOOT/BOOTX64.EFI
	@cp $(KERNEL_X64) $(ESP_X64)/ruby.exe
	@printf '%s\n' '--ktest=m2' > $(ESP_X64)/cmdline.txt
	$(PYTHON) tools/ci/run_qemu.py --arch x86_64 --uefi --ovmf-code $(OVMF_CODE) --ovmf-vars $(OVMF_VARS) \
		--esp $(ESP_X64) --smp 4 --mem 6G --timeout 30 --expect "[KTEST-RESULT] PASS passed=8 failed=0"
	@if command -v $(QEMU_ARM64) >/dev/null 2>&1; then \
		$(PYTHON) tools/ci/run_qemu.py --arch aarch64 --image $(IMG_ARM64) --smp 4 --mem 6G --timeout 30 \
			--append=--ktest=m3 --expect "[KTEST-RESULT] PASS passed=12 failed=0"; \
		if [ -f "$(AAVMF_CODE)" ]; then \
			rm -rf $(ESP_ARM64) && mkdir -p $(ESP_ARM64)/EFI/BOOT; \
			cp $(UEFI_ARM64) $(ESP_ARM64)/EFI/BOOT/BOOTAA64.EFI; \
			cp $(KERNEL_ARM64) $(ESP_ARM64)/ruby.exe; \
			printf '%s\n' '--ktest=m2' > $(ESP_ARM64)/cmdline.txt; \
			$(PYTHON) tools/ci/run_qemu.py --arch aarch64 --uefi --ovmf-code $(AAVMF_CODE) --ovmf-vars $(AAVMF_VARS) \
				--esp $(ESP_ARM64) --timeout 30 --expect "[KTEST-RESULT] PASS passed=8 failed=0"; \
		fi; \
	else \
		echo "[WARN] $(QEMU_ARM64) not installed on host; aarch64 hw-stress runtime skipped"; \
	fi

# ---- Wave K2 Security, Heap, Ring-Math & VMM Hardening Suite ----
test-sec: check direct
	$(PYTHON) tools/ci/run_qemu.py --arch x86_64 --image $(PVH_X64) --smp 4 --mem 256M --timeout 15 \
		--append=--ktest=sec --expect "[KTEST-RESULT] PASS passed=8 failed=0"
	@if command -v $(QEMU_ARM64) >/dev/null 2>&1; then \
		$(PYTHON) tools/ci/run_qemu.py --arch aarch64 --image $(IMG_ARM64) --smp 4 --mem 256M --timeout 15 \
			--append=--ktest=sec --expect "[KTEST-RESULT] PASS passed=8 failed=0"; \
	fi

# ---- Live-Update Kernel Primitives Suite (PORT_BIND_UNBIND, Channel Escrow, Zero-Copy VMO + REL0, Reset Ladder, IOMMU/MMIO + PCI_RAW) ----
test-update-kernel: check direct
	$(PYTHON) tools/ci/run_qemu.py --arch x86_64 --image $(PVH_X64) --smp 2 --mem 256M --rng --timeout 15 \
		--append=--ktest=update --expect "[KTEST-RESULT] PASS passed=14 failed=0"
	@if command -v $(QEMU_ARM64) >/dev/null 2>&1; then \
		$(PYTHON) tools/ci/run_qemu.py --arch aarch64 --image $(IMG_ARM64) --smp 2 --mem 256M --rng --timeout 15 \
			--append=--ktest=update --expect "[KTEST-RESULT] PASS passed=14 failed=0"; \
	fi

# ---- Wave K3 True 0% Idle CPU Tickless Scheduler & External Hardware IRQ Suite ----
test-k3: check direct
	$(PYTHON) tools/ci/run_qemu.py --arch x86_64 --image $(PVH_X64) --smp 4 --mem 256M --rng --timeout 15 \
		--append=--ktest=k3 --expect "[KTEST-RESULT] PASS passed=8 failed=0"
	@if command -v $(QEMU_ARM64) >/dev/null 2>&1; then \
		$(PYTHON) tools/ci/run_qemu.py --arch aarch64 --image $(IMG_ARM64) --smp 4 --mem 256M --rng --timeout 15 \
			--append=--ktest=k3 --expect "[KTEST-RESULT] PASS passed=8 failed=0"; \
	fi

# ---- Wave K4 Bare-Metal Hardware Triad (NVMe, xHCI USB 3.0 + HID, Intel e1000e, RTC, CSPRNG) ----
test-k4-baremetal: check direct
	@rm -f $(BUILD_DIR)/k4_nvme.img && truncate -s 4M $(BUILD_DIR)/k4_nvme.img
	$(PYTHON) tools/ci/run_qemu.py --arch x86_64 --image $(PVH_X64) \
		--nvme $(BUILD_DIR)/k4_nvme.img --xhci --e1000e --smp 4 --mem 256M --timeout 20 \
		--append=--ktest=k4 --expect "[KTEST-RESULT] PASS passed=8 failed=0"
	@if command -v $(QEMU_ARM64) >/dev/null 2>&1; then \
		rm -f $(BUILD_DIR)/k4_nvme.img && truncate -s 4M $(BUILD_DIR)/k4_nvme.img && \
		$(PYTHON) tools/ci/run_qemu.py --arch aarch64 --image $(IMG_ARM64) \
			--nvme $(BUILD_DIR)/k4_nvme.img --xhci --e1000e --smp 4 --mem 256M --timeout 25 \
			--append=--ktest=k4 --expect "[KTEST-RESULT] PASS passed=8 failed=0"; \
	else \
		echo "[WARN] $(QEMU_ARM64) not installed on host; aarch64 K4 bare-metal runtime skipped"; \
	fi

# ---- Milestone M3 4-Core SMP, Ticket Locks, Magazines, TLB Shootdown & Pin-Clobber Torture ----
test-m3: check direct
	$(PYTHON) tools/ci/run_qemu.py --arch x86_64 --image $(PVH_X64) --smp 4 --mem 256M --timeout 15 \
		--append=--ktest=m3 --expect "[KTEST-RESULT] PASS passed=12 failed=0"
	@if command -v $(QEMU_ARM64) >/dev/null 2>&1; then \
		$(PYTHON) tools/ci/run_qemu.py --arch aarch64 --image $(IMG_ARM64) --smp 4 --mem 256M --timeout 15 \
			--append=--ktest=m3 --expect "[KTEST-RESULT] PASS passed=12 failed=0"; \
		$(PYTHON) tools/ci/run_qemu.py --arch aarch64 --image $(IMG_ARM64) --cpu cortex-a72 --smp 4 --mem 256M --timeout 15 \
			--append=--ktest=m3 --expect "[KTEST-RESULT] PASS passed=12 failed=0"; \
	else \
		echo "[WARN] $(QEMU_ARM64) not installed on host; aarch64 G0/G1/G3/G5 static & SMP contract proofs PASSED (runtime skipped)"; \
	fi

# ---- Milestone M4: Ring-3/EL0 PID 1 overseer, Job-Fair SMP Sched, Futex, SysPage & B3 FaultRecord ----
test-m4: check direct uefi initrd
	$(PYTHON) tools/ci/run_qemu.py --arch x86_64 --image $(PVH_X64) --initrd $(INITRD_X64) --smp 4 --mem 256M --timeout 20 \
		--append=--ktest=m4 --expect "[KTEST-RESULT] PASS passed=8 failed=0"
	@rm -rf $(ESP_X64) && mkdir -p $(ESP_X64)/EFI/BOOT
	@cp $(UEFI_X64) $(ESP_X64)/EFI/BOOT/BOOTX64.EFI
	@cp $(KERNEL_X64) $(ESP_X64)/ruby.exe
	@cp $(INITRD_X64) $(ESP_X64)/initrd.lz4
	@printf '%s\n' '--ktest=m4' > $(ESP_X64)/cmdline.txt
	$(PYTHON) tools/ci/run_qemu.py --arch x86_64 --uefi --ovmf-code $(OVMF_CODE) --ovmf-vars $(OVMF_VARS) \
		--esp $(ESP_X64) --smp 4 --mem 256M --timeout 25 --expect "[KTEST-RESULT] PASS passed=8 failed=0"
	@if command -v $(QEMU_ARM64) >/dev/null 2>&1; then \
		$(PYTHON) tools/ci/run_qemu.py --arch aarch64 --image $(IMG_ARM64) --initrd $(INITRD_ARM64) --smp 4 --mem 256M --timeout 20 \
			--append=--ktest=m4 --expect "[KTEST-RESULT] PASS passed=8 failed=0"; \
		$(PYTHON) tools/ci/run_qemu.py --arch aarch64 --image $(IMG_ARM64) --initrd $(INITRD_ARM64) --cpu cortex-a72 --smp 4 --mem 256M --timeout 20 \
			--append=--ktest=m4 --expect "[KTEST-RESULT] PASS passed=8 failed=0"; \
	else \
		echo "[WARN] $(QEMU_ARM64) not installed on host; aarch64 G0/G1/G3/G5, overseer.exe, m4_check.exe & initrd-arm64.img proofs PASSED (runtime skipped)"; \
	fi

# ---- Milestone M5: Ports, Timers/Cancel, ChannelEnd, ByteStream, Console Pairing & B4 Races ----
test-m5: check direct uefi initrd
	$(PYTHON) tools/ci/run_qemu.py --arch x86_64 --image $(PVH_X64) --initrd $(INITRD_X64) --smp 4 --mem 256M --timeout 20 \
		--append=--ktest=m5 --expect "[KTEST-RESULT] PASS passed=8 failed=0"
	@rm -rf $(ESP_X64) && mkdir -p $(ESP_X64)/EFI/BOOT
	@cp $(UEFI_X64) $(ESP_X64)/EFI/BOOT/BOOTX64.EFI
	@cp $(KERNEL_X64) $(ESP_X64)/ruby.exe
	@cp $(INITRD_X64) $(ESP_X64)/initrd.lz4
	@printf '%s\n' '--ktest=m5' > $(ESP_X64)/cmdline.txt
	$(PYTHON) tools/ci/run_qemu.py --arch x86_64 --uefi --ovmf-code $(OVMF_CODE) --ovmf-vars $(OVMF_VARS) \
		--esp $(ESP_X64) --smp 4 --mem 256M --timeout 25 --expect "[KTEST-RESULT] PASS passed=8 failed=0"
	@if command -v $(QEMU_ARM64) >/dev/null 2>&1; then \
		$(PYTHON) tools/ci/run_qemu.py --arch aarch64 --image $(IMG_ARM64) --initrd $(INITRD_ARM64) --smp 4 --mem 256M --timeout 20 \
			--append=--ktest=m5 --expect "[KTEST-RESULT] PASS passed=8 failed=0"; \
		$(PYTHON) tools/ci/run_qemu.py --arch aarch64 --image $(IMG_ARM64) --initrd $(INITRD_ARM64) --cpu cortex-a72 --smp 4 --mem 256M --timeout 20 \
			--append=--ktest=m5 --expect "[KTEST-RESULT] PASS passed=8 failed=0"; \
	else \
		echo "[WARN] $(QEMU_ARM64) not installed on host; aarch64 G0/G1/G3/G5, overseer.exe, m4_check.exe & initrd-arm64.img proofs PASSED (runtime skipped)"; \
	fi

# ---- Milestone M6: Modern VirtIO 1.x PCI, DmaBuf/B5, GFS/B2, Display/B1 & netd ----
test-m6: check direct uefi initrd
	@truncate -s 4M $(BUILD_DIR)/m6_disk.img
	$(PYTHON) tools/ci/run_qemu.py --arch x86_64 --image $(PVH_X64) --initrd $(INITRD_X64) --smp 4 --mem 256M --timeout 20 \
		--disk $(BUILD_DIR)/m6_disk.img --rng --gpu --append=--ktest=m6 --expect "[KTEST-RESULT] PASS passed=9 failed=0"
	@rm -rf $(ESP_X64) && mkdir -p $(ESP_X64)/EFI/BOOT
	@cp $(UEFI_X64) $(ESP_X64)/EFI/BOOT/BOOTX64.EFI
	@cp $(KERNEL_X64) $(ESP_X64)/ruby.exe
	@cp $(INITRD_X64) $(ESP_X64)/initrd.lz4
	@printf '%s\n' '--ktest=m6' > $(ESP_X64)/cmdline.txt
	@truncate -s 4M $(BUILD_DIR)/m6_disk.img
	$(PYTHON) tools/ci/run_qemu.py --arch x86_64 --uefi --ovmf-code $(OVMF_CODE) --ovmf-vars $(OVMF_VARS) \
		--esp $(ESP_X64) --disk $(BUILD_DIR)/m6_disk.img --rng --smp 4 --mem 256M --timeout 25 \
		--expect "[KTEST-RESULT] PASS passed=9 failed=0"
	@if command -v $(QEMU_ARM64) >/dev/null 2>&1; then \
		rm -f $(BUILD_DIR)/m6_disk_arm64.img && truncate -s 4M $(BUILD_DIR)/m6_disk_arm64.img && \
		$(PYTHON) tools/ci/run_qemu.py --arch aarch64 --image $(IMG_ARM64) --initrd $(INITRD_ARM64) --smp 4 --mem 256M --timeout 20 \
			--disk $(BUILD_DIR)/m6_disk_arm64.img --rng --gpu --append=--ktest=m6 --expect "[KTEST-RESULT] PASS passed=9 failed=0"; \
	else \
		echo "[WARN] $(QEMU_ARM64) not installed on host; aarch64 M6 runtime skipped"; \
	fi
	$(PYTHON) tools/ci/test_m6_net.py

# ---- Milestone M7: Hardened Mapped SPSC Port Rings (0x36), Hydro Pilot & 2x Microbench ----
test-m7: check direct uefi initrd
	@truncate -s 4M $(BUILD_DIR)/m7_disk.img
	$(PYTHON) tools/ci/run_qemu.py --arch x86_64 --image $(PVH_X64) --initrd $(INITRD_X64) --smp 4 --mem 256M --timeout 25 \
		--disk $(BUILD_DIR)/m7_disk.img --append=--ktest=m7 --expect "[KTEST-RESULT] PASS passed=8 failed=0"
	@rm -rf $(ESP_X64) && mkdir -p $(ESP_X64)/EFI/BOOT
	@cp $(UEFI_X64) $(ESP_X64)/EFI/BOOT/BOOTX64.EFI
	@cp $(KERNEL_X64) $(ESP_X64)/ruby.exe
	@cp $(INITRD_X64) $(ESP_X64)/initrd.lz4
	@printf '%s\n' '--ktest=m7' > $(ESP_X64)/cmdline.txt
	@truncate -s 4M $(BUILD_DIR)/m7_disk.img
	$(PYTHON) tools/ci/run_qemu.py --arch x86_64 --uefi --ovmf-code $(OVMF_CODE) --ovmf-vars $(OVMF_VARS) \
		--esp $(ESP_X64) --disk $(BUILD_DIR)/m7_disk.img --smp 4 --mem 256M --timeout 30 \
		--expect "[KTEST-RESULT] PASS passed=8 failed=0"
	@if command -v $(QEMU_ARM64) >/dev/null 2>&1; then \
		set -e; \
		rm -f $(BUILD_DIR)/m7_disk_arm64.img && truncate -s 4M $(BUILD_DIR)/m7_disk_arm64.img; \
		$(PYTHON) tools/ci/run_qemu.py --arch aarch64 --image $(IMG_ARM64) --initrd $(INITRD_ARM64) --smp 4 --mem 256M --timeout 25 \
			--disk $(BUILD_DIR)/m7_disk_arm64.img --append=--ktest=m7 --expect "[KTEST-RESULT] PASS passed=8 failed=0"; \
		if [ -f "$(AAVMF_CODE)" ]; then \
			rm -rf $(ESP_ARM64) && mkdir -p $(ESP_ARM64)/EFI/BOOT; \
			cp $(UEFI_ARM64) $(ESP_ARM64)/EFI/BOOT/BOOTAA64.EFI; \
			cp $(KERNEL_ARM64) $(ESP_ARM64)/ruby.exe; \
			cp $(INITRD_ARM64) $(ESP_ARM64)/initrd.lz4; \
			printf '%s\n' '--ktest=m7' > $(ESP_ARM64)/cmdline.txt; \
			rm -f $(BUILD_DIR)/m7_disk_arm64.img && truncate -s 4M $(BUILD_DIR)/m7_disk_arm64.img; \
			$(PYTHON) tools/ci/run_qemu.py --arch aarch64 --uefi --ovmf-code $(AAVMF_CODE) --ovmf-vars $(AAVMF_VARS) \
				--esp $(ESP_ARM64) --disk $(BUILD_DIR)/m7_disk_arm64.img --smp 4 --mem 256M --timeout 30 \
				--expect "[KTEST-RESULT] PASS passed=8 failed=0"; \
		fi; \
	else \
		echo "[WARN] $(QEMU_ARM64) not installed on host; aarch64 M7 runtime skipped"; \
	fi

# ---- Interactive Console Groundwork (PID 1 overseer + event-driven serial Console + shell.exe + agent.exe) ----
test-console: check direct initrd
	$(PYTHON) tools/ci/test_console.py

test-kahlua: check direct initrd
	$(call BUILD_HOST_TEST,$(BUILD_DIR)/kahlua_host_test,user/kahlua/tests/host_test.asm)
	./$(BUILD_DIR)/kahlua_host_test
	$(PYTHON) tools/ci/test_kahlua_e2e.py

test-ai: check direct initrd
	$(KYOGRE) build --target sysv_x64 --emit obj -o $(BUILD_DIR)/agent_host_test.o user/agent/host_test.asm
	$(LD) -o $(BUILD_DIR)/agent_host_test $(BUILD_DIR)/agent_host_test.o
	./$(BUILD_DIR)/agent_host_test
	$(PYTHON) tools/ci/test_ai_e2e.py

test-network: check direct initrd
	$(KYOGRE) build --target sysv_x64 --emit obj -o $(BUILD_DIR)/network_host_test.o user/network/host_test.asm
	$(LD) -o $(BUILD_DIR)/network_host_test $(BUILD_DIR)/network_host_test.o
	./$(BUILD_DIR)/network_host_test
	$(PYTHON) tools/ci/test_m6_net.py

test-live-llm: check direct initrd
	$(PYTHON) tools/ci/test_live_llm_e2e.py

test-gfs: check direct initrd
	$(PYTHON) tools/ci/test_gfs_e2e.py

test-gfs-unit: $(GFS_TOOL) | $(BUILD_DIR)
	$(KYOGRE) check --emit exe --no-simd --contracts --target sysv_x64,aapcs64 -I . user/gfs/cli/gfs_ruby.asm
	$(call BUILD_HOST_TEST,$(BUILD_DIR)/gfs_cli_host_test,user/gfs/tests/gfs_cli_host_test.asm)
	./$(BUILD_DIR)/gfs_cli_host_test
	@mkdir -p /tmp/opencode
	PYTHONDONTWRITEBYTECODE=1 $(PYTHON) -c 'import sys; sys.path.insert(0, "user/gfs/tools"); import gfs_tool as g; \
		seeds = [("hello.txt", b"Hello from gfs_tool.py pack!"), ("sub/nested.txt", b"Nested reverse cross-oracle payload.")]; \
		g.build_gfs_image("/tmp/opencode/gfs_cross_test.img", total_blocks=1024, seeds=seeds); \
		g.build_gfs_image("/tmp/opencode/gfs_py_packed.img", total_blocks=1024, seeds=seeds)'
	@set -e; for t in crypto tree allocator volume protocol_client shim_sdk volumes storage_server; do \
		echo "=== [GFS HOST TEST] $$t ==="; \
		$(KYOGRE) build --target sysv_x64 --emit obj -I . -o $(BUILD_DIR)/gfs_$${t}_host_test.o user/gfs/tests/$${t}_host_test.asm; \
		$(LD) -o $(BUILD_DIR)/gfs_$${t}_host_test $(BUILD_DIR)/gfs_$${t}_host_test.o; \
		./$(BUILD_DIR)/gfs_$${t}_host_test; \
	done
	PYTHONDONTWRITEBYTECODE=1 $(PYTHON) user/gfs/tools/gfs_tool.py verify /tmp/opencode/gfs_hydro_written.img
	PYTHONDONTWRITEBYTECODE=1 $(PYTHON) user/gfs/tools/gfs_tool.py verify /tmp/opencode/gfs_py_mutated.img
	@rm -f /tmp/opencode/gfs_cross_test.img /tmp/opencode/gfs_py_packed.img /tmp/opencode/gfs_hydro_written.img /tmp/opencode/gfs_py_mutated.img
	PYTHONDONTWRITEBYTECODE=1 $(PYTHON) user/gfs/tools/test_gfs_tool.py
	PYTHONDONTWRITEBYTECODE=1 $(PYTHON) user/gfs/tools/shim_verify.py

test-gfs-exec: check direct initrd $(HELLO_X64) $(HELLO_ARM64) $(INFO_X64) $(INFO_ARM64)
	$(PYTHON) tools/ci/test_gfs_exec_e2e.py

test-tls: check direct initrd
	$(PYTHON) tools/ci/test_tls_host.py
	$(PYTHON) tools/ci/test_https_e2e.py

test-panes: check direct initrd
	$(PYTHON) tools/ci/test_panes_e2e.py

test-reclaim: check direct initrd
	$(PYTHON) tools/ci/test_reclaim_e2e.py

fonts: $(GLYF_TOOL)
	./$(GLYF_TOOL) build-system assets/emerald/fonts/fonts.glyf \
		assets/emerald/fonts/Inter-Regular.ttf \
		assets/emerald/fonts/Inter-Medium.ttf \
		assets/emerald/fonts/Inter-SemiBold.ttf \
		assets/emerald/fonts/Inter-Bold.ttf \
		assets/emerald/fonts/RobotoMono-Regular.ttf
	./$(GLYF_TOOL) verify assets/emerald/fonts/fonts.glyf

icons: $(VEX_TOOL)
	./$(VEX_TOOL) pack --src assets/emerald/icons/src --aliases assets/emerald/icons/aliases.toml \
		--out assets/emerald/icons/icons.vpk --core-out assets/emerald/icons/core_icons.vpk
	./$(VEX_TOOL) verify assets/emerald/icons/core_icons.vpk assets/emerald/icons/icons.vpk

test-glyf: $(GLYF_TOOL) | $(BUILD_DIR)
	$(KYOGRE) check --no-simd --contracts --target sysv_x64,aapcs64 -I . user/glyf/core/check_all.asm
	$(KYOGRE) check --emit exe --no-simd --contracts --target sysv_x64,aapcs64 -I . user/glyf/cli/glyf_ruby.asm
	$(call BUILD_HOST_TEST,$(BUILD_DIR)/glyf_host_test,user/glyf/tests/glyf_host_test.asm)
	./$(BUILD_DIR)/glyf_host_test

test-gimg: $(GIMG_TOOL) | $(BUILD_DIR)
	$(KYOGRE) check --no-simd --contracts --target sysv_x64,aapcs64 -I . user/tools/gimg/core/check_all.asm
	$(KYOGRE) check --emit exe --no-simd --contracts --target sysv_x64,aapcs64 -I . user/tools/gimg/cli/gimg_ruby.asm
	$(call BUILD_HOST_TEST,$(BUILD_DIR)/gimg_host_test,user/tools/gimg/tests/gimg_host_test.asm)
	./$(BUILD_DIR)/gimg_host_test

test-pack: $(PACK_TOOL) $(SETTINGS_APP) $(TERMINAL_APP_X64) $(HELLO_X64) $(PACK_ARM64) user/tools/pack/tests/test_core.asm | $(BUILD_DIR)
	$(KYOGRE) check --no-simd --contracts --target sysv_x64,aapcs64 -I . user/tools/pack/core/check_all.asm
	$(KYOGRE) check --emit exe --no-simd --contracts --target sysv_x64,aapcs64 -I . -I src/l0_abi user/tools/pack/cli/pack_ruby.asm
	$(call BUILD_HOST_TEST,$(BUILD_DIR)/pack_host_test,user/tools/pack/tests/pack_host_test.asm)
	./$(BUILD_DIR)/pack_host_test

test-gcheck: $(GCHECK_TOOL) $(KERNEL_X64) $(KERNEL_ARM64) $(UEFI_X64) $(UEFI_ARM64) $(IMG_ARM64) $(OVERSEER_X64) $(OVERSEER_ARM64) user/tools/gcheck/tests/test_core.asm | $(BUILD_DIR)
	$(KYOGRE) check --no-simd --contracts --target sysv_x64,aapcs64 -I . user/tools/gcheck/core/check_all.asm
	$(call BUILD_HOST_TEST,$(BUILD_DIR)/gcheck_host_test,user/tools/gcheck/tests/gcheck_host_test.asm)
	./$(BUILD_DIR)/gcheck_host_test

test-gfx: | $(BUILD_DIR)
	$(KYOGRE) build --target sysv_x64 -I . -o $(BUILD_DIR)/gfx_host_test user/tests/gfx_host_test.asm
	@chmod +x $(BUILD_DIR)/gfx_host_test
	./$(BUILD_DIR)/gfx_host_test

test-font: | $(BUILD_DIR)
	$(KYOGRE) build --target sysv_x64 -I . -o $(BUILD_DIR)/font_host_test user/tests/font_host_test.asm
	@chmod +x $(BUILD_DIR)/font_host_test
	./$(BUILD_DIR)/font_host_test

test-vex: $(VEX_TOOL) | $(BUILD_DIR)
	$(KYOGRE) check --no-simd --contracts --target sysv_x64,aapcs64 -I . user/vex/pack/check_all.asm
	$(KYOGRE) check --emit exe --no-simd --contracts --target sysv_x64,aapcs64 -I . user/vex/cli/vex_ruby.asm
	$(call BUILD_HOST_TEST,$(BUILD_DIR)/vpk2_host_test,user/vex/tests/vpk2_host_test.asm)
	./$(BUILD_DIR)/vpk2_host_test
	$(PYTHON) user/vex/tools/test_vex.py

test-phase1: $(GLYF_TOOL) $(VEX_TOOL) $(PACK_TOOL) test-gfx test-glyf test-gimg test-pack test-font test-vex
	./$(GLYF_TOOL) verify assets/emerald/fonts/fonts.glyf
	./$(VEX_TOOL) verify assets/emerald/icons/core_icons.vpk assets/emerald/icons/icons.vpk

test-milotic: | $(BUILD_DIR)
	$(KYOGRE) build --target sysv_x64 -I . -o $(BUILD_DIR)/milotic_host_test user/tests/milotic_host_test.asm
	@chmod +x $(BUILD_DIR)/milotic_host_test
	./$(BUILD_DIR)/milotic_host_test

test-signer: $(HELLO_X64) $(SIGNER_X64) $(SIGNER_ARM64) | $(BUILD_DIR)
	$(KYOGRE) check --emit exe --no-simd --contracts --target sysv_x64,aapcs64 -I . user/signer/signer.asm
	$(KYOGRE) build --target sysv_x64 -I . -o $(BUILD_DIR)/signer_host_test user/tests/signer_host_test.asm
	@chmod +x $(BUILD_DIR)/signer_host_test
	./$(BUILD_DIR)/signer_host_test

test-drivers: check direct $(DRV_RNG_X64) $(DRV_RNG_ARM64) $(DRV_BLK_X64) $(DRV_BLK_ARM64) $(DRV_NET_X64) $(DRV_NET_ARM64) $(PACK_TOOL) $(GCHECK_TOOL)
	@if command -v $(QEMU_ARM64) >/dev/null 2>&1; then \
		$(PYTHON) tools/ci/test_drivers_e2e.py --arch both; \
	else \
		$(PYTHON) tools/ci/test_drivers_e2e.py --arch x86_64; \
	fi

test-baremetal-drivers: check direct $(DRV_NVME_X64) $(DRV_NVME_ARM64) $(DRV_E1000E_X64) $(DRV_E1000E_ARM64) $(DRV_XHCI_X64) $(DRV_XHCI_ARM64) $(PACK_TOOL) $(GCHECK_TOOL)
	@if command -v $(QEMU_ARM64) >/dev/null 2>&1; then \
		$(PYTHON) tools/ci/test_baremetal_drivers_e2e.py --arch both; \
	else \
		$(PYTHON) tools/ci/test_baremetal_drivers_e2e.py --arch x86_64; \
	fi

test-igb: check direct $(DRV_IGB_X64) $(DRV_IGB_ARM64) $(PACK_TOOL) $(GCHECK_TOOL)
	@if command -v $(QEMU_ARM64) >/dev/null 2>&1; then \
		$(PYTHON) tools/ci/test_igb_e2e.py --arch both; \
	else \
		$(PYTHON) tools/ci/test_igb_e2e.py --arch x86_64; \
	fi

test-r8169: $(DRV_R8169_X64) $(DRV_R8169_ARM64) | $(BUILD_DIR)
	$(KYOGRE) check --emit exe --no-simd --contracts --target sysv_x64,aapcs64 -I . user/drivers/r8169/r8169.asm
	$(call BUILD_HOST_TEST,$(BUILD_DIR)/r8169_host_test,user/drivers/r8169/r8169_host_test.asm)
	./$(BUILD_DIR)/r8169_host_test

test-xhci-usb: check direct $(DRV_XHCI_X64) $(DRV_XHCI_ARM64) $(PACK_TOOL) $(GCHECK_TOOL)
	@if command -v $(QEMU_ARM64) >/dev/null 2>&1; then \
		$(PYTHON) tools/ci/test_xhci_usb_e2e.py --arch both; \
	else \
		$(PYTHON) tools/ci/test_xhci_usb_e2e.py --arch x86_64; \
	fi

test-disp-intel: $(DRV_DISP_INTEL_X64) $(DRV_DISP_INTEL_ARM64) | $(BUILD_DIR)
	$(KYOGRE) check --emit exe --no-simd --contracts --target sysv_x64,aapcs64 -I . user/drivers/disp_intel/disp_intel.asm
	$(call BUILD_HOST_TEST,$(BUILD_DIR)/disp_intel_host_test,user/drivers/disp_intel/disp_intel_host_test.asm)
	./$(BUILD_DIR)/disp_intel_host_test

test-fullstack-driver-swap: check direct $(DRV_NVME_X64) $(DRV_NVME_ARM64) $(DRV_E1000E_X64) $(DRV_E1000E_ARM64) $(STORAGE_X64) $(STORAGE_ARM64) $(NETWORK_X64) $(NETWORK_ARM64) $(GFS_TOOL) $(PACK_TOOL) $(GCHECK_TOOL)
	@if command -v $(QEMU_ARM64) >/dev/null 2>&1; then \
		$(PYTHON) tools/ci/test_fullstack_driver_swap_e2e.py --arch both; \
	else \
		$(PYTHON) tools/ci/test_fullstack_driver_swap_e2e.py --arch x86_64; \
	fi

test-iommu: check direct
	$(PYTHON) tools/ci/run_qemu.py --arch x86_64 --image $(PVH_X64) --smp 2 --mem 256M --iommu --rng --timeout 15 \
		--append=--ktest=iommu --expect "[KTEST-RESULT] PASS passed=10 failed=0"
	$(PYTHON) tools/ci/run_qemu.py --arch x86_64 --image $(PVH_X64) --smp 2 --mem 256M --iommu --iommu-aw 39 --rng --timeout 15 \
		--append=--ktest=iommu --expect "[KTEST-RESULT] PASS passed=10 failed=0"
	@if command -v $(QEMU_ARM64) >/dev/null 2>&1; then \
		$(PYTHON) tools/ci/run_qemu.py --arch aarch64 --image $(IMG_ARM64) --smp 2 --mem 256M --iommu --rng --timeout 15 \
			--append=--ktest=iommu --expect "[KTEST-RESULT] PASS passed=10 failed=0"; \
	fi

test-live-update: check direct user initrd $(GFS_TOOL) $(PACK_TOOL)
	@if command -v $(QEMU_ARM64) >/dev/null 2>&1; then \
		$(PYTHON) tools/ci/test_live_update_e2e.py --arch both; \
	else \
		$(PYTHON) tools/ci/test_live_update_e2e.py --arch x86_64; \
	fi

test-porygon: check direct initrd
	$(PYTHON) tools/ci/test_porygon_e2e.py

test-emerald: check direct uefi initrd $(DISK_IMG_X64) $(DISK_IMG_ARM64)
	$(PYTHON) tools/ci/test_emerald_e2e.py

LOCAL_WALLPAPERS := $(sort $(wildcard \
	assets/emerald/wallpapers/local/*.png \
	assets/emerald/wallpapers/local/*.jpg \
	assets/emerald/wallpapers/local/*.jpeg \
	assets/emerald/wallpapers/local/*.qoi \
	assets/emerald/wallpapers/local/*.bmp \
	assets/emerald/wallpapers/local/*.vex))
LOCAL_WP_SEEDS   := $(foreach f,$(LOCAL_WALLPAPERS),System/Wallpapers/$(notdir $(f))=$(f))

define MKGFS_DISK_RECIPE
	./$(GFS_TOOL) pack $@ --size $(DISK_MB)M --label "Ruby" \
		--ro-dir Applications System System/Commands System/Drivers System/Fonts System/Shims System/Toolchain System/Wallpapers \
		--mkdir Home Home/Documents Home/Downloads Home/Fonts Home/Pictures Home/Projects \
			Settings Settings/Fonts System System/Commands System/Drivers System/Fonts System/Services System/Shims System/Toolchain System/Wallpapers \
			Temp Trash Volumes \
		--seed Settings/startup.lua=user/startup.lua \
			Home/Pictures/emerald-crest.vex=user/apps/onboarding/icon.vex \
			Home/Pictures/calculator-icon.vex=user/apps/calculator/icon.vex \
			$(LOCAL_WP_SEEDS) \
		--seed-ro System/Commands/hello.exe=$(1) System/Commands/info.exe=$(2) System/Commands/lua.exe=$(3) \
			System/Commands/glyf.exe=$(6) System/Commands/gimg.exe=$(7) System/Commands/vex.exe=$(8) System/Commands/pack.exe=$(9) System/Commands/gfs.exe=$(10) System/Commands/update.exe=$(14) \
			System/Drivers/virtio-rng.exe=$(15) System/Drivers/virtio-blk.exe=$(16) System/Drivers/virtio-net.exe=$(17) \
			System/Drivers/nvme.exe=$(18) System/Drivers/e1000e.exe=$(19) System/Drivers/xhci.exe=$(20) \
			System/Drivers/igb.exe=$(21) System/Drivers/r8169.exe=$(22) System/Drivers/disp-intel.exe=$(23) \
			System/Toolchain/sapphire.exe=$(11) System/Toolchain/hydro.exe=$(12) System/Toolchain/signer.exe=$(13) \
			System/Fonts/default.glyf=assets/emerald/fonts/fonts.glyf \
			System/Fonts/RobotoMono-Regular.ttf=assets/emerald/fonts/RobotoMono-Regular.ttf \
		--seed-dir-ro System/Toolchain/std=$(SAPPHIRE_ROOT)/std \
			Applications/Showcase.app=user/apps/showcase \
			Applications/Settings.app=user/apps/klink \
			Applications/Files.app=user/apps/files \
			Applications/Terminal.app=$(4) \
			Applications/Code.app=$(5) \
			Applications/Onboarding.app=user/apps/onboarding \
			Applications/Calculator.app=user/apps/calculator \
			Applications/Monitor.app=user/apps/monitor \
			Applications/ImageViewer.app=user/apps/viewer
endef

$(DISK_IMG_X64): $(GFS_TOOL) user/startup.lua assets/emerald/fonts/fonts.glyf user/apps/onboarding/icon.vex user/apps/calculator/icon.vex $(LOCAL_WALLPAPERS) $(HELLO_X64) $(INFO_X64) $(LUA_X64) $(GLYF_X64) $(GIMG_X64) $(VEX_X64) $(PACK_X64) $(GFS_X64) $(UPDATE_X64) $(SAPPHIRE_X64) $(HYDRO_X64) $(SIGNER_X64) $(DRV_RNG_X64) $(DRV_BLK_X64) $(DRV_NET_X64) $(DRV_NVME_X64) $(DRV_E1000E_X64) $(DRV_IGB_X64) $(DRV_R8169_X64) $(DRV_XHCI_X64) $(DRV_DISP_INTEL_X64) $(SHOWCASE_APP) $(SETTINGS_APP) $(FILES_APP) $(TERMINAL_APP_X64) $(CODE_APP_X64) $(ONBOARDING_APP) $(CALCULATOR_APP) $(MONITOR_APP) $(VIEWER_APP) | $(BUILD_DIR)
	$(call MKGFS_DISK_RECIPE,$(HELLO_X64),$(INFO_X64),$(LUA_X64),$(BUILD_DIR)/stage/x64/Terminal.app,$(BUILD_DIR)/stage/x64/Code.app,$(GLYF_X64),$(GIMG_X64),$(VEX_X64),$(PACK_X64),$(GFS_X64),$(SAPPHIRE_X64),$(HYDRO_X64),$(SIGNER_X64),$(UPDATE_X64),$(DRV_RNG_X64),$(DRV_BLK_X64),$(DRV_NET_X64),$(DRV_NVME_X64),$(DRV_E1000E_X64),$(DRV_XHCI_X64),$(DRV_IGB_X64),$(DRV_R8169_X64),$(DRV_DISP_INTEL_X64))

$(DISK_IMG_ARM64): $(GFS_TOOL) user/startup.lua assets/emerald/fonts/fonts.glyf user/apps/onboarding/icon.vex user/apps/calculator/icon.vex $(LOCAL_WALLPAPERS) $(HELLO_ARM64) $(INFO_ARM64) $(LUA_ARM64) $(GLYF_ARM64) $(GIMG_ARM64) $(VEX_ARM64) $(PACK_ARM64) $(GFS_ARM64) $(UPDATE_ARM64) $(SAPPHIRE_ARM64) $(HYDRO_ARM64) $(SIGNER_ARM64) $(DRV_RNG_ARM64) $(DRV_BLK_ARM64) $(DRV_NET_ARM64) $(DRV_NVME_ARM64) $(DRV_E1000E_ARM64) $(DRV_IGB_ARM64) $(DRV_R8169_ARM64) $(DRV_XHCI_ARM64) $(DRV_DISP_INTEL_ARM64) $(SHOWCASE_APP) $(SETTINGS_APP) $(FILES_APP) $(TERMINAL_APP_ARM64) $(CODE_APP_ARM64) $(ONBOARDING_APP) $(CALCULATOR_APP) $(MONITOR_APP) $(VIEWER_APP) | $(BUILD_DIR)
	$(call MKGFS_DISK_RECIPE,$(HELLO_ARM64),$(INFO_ARM64),$(LUA_ARM64),$(BUILD_DIR)/stage/arm64/Terminal.app,$(BUILD_DIR)/stage/arm64/Code.app,$(GLYF_ARM64),$(GIMG_ARM64),$(VEX_ARM64),$(PACK_ARM64),$(GFS_ARM64),$(SAPPHIRE_ARM64),$(HYDRO_ARM64),$(SIGNER_ARM64),$(UPDATE_ARM64),$(DRV_RNG_ARM64),$(DRV_BLK_ARM64),$(DRV_NET_ARM64),$(DRV_NVME_ARM64),$(DRV_E1000E_ARM64),$(DRV_XHCI_ARM64),$(DRV_IGB_ARM64),$(DRV_R8169_ARM64),$(DRV_DISP_INTEL_ARM64))

ARCH  ?= auto
ACCEL ?= auto
KVM   ?= auto

ifeq ($(ARCH),auto)
RUN_ARCH := $(_HOST_ARCH)
else ifeq ($(ARCH),arm64)
RUN_ARCH := aarch64
else ifeq ($(ARCH),aarch64)
RUN_ARCH := aarch64
else ifeq ($(ARCH),x86_64)
RUN_ARCH := x86_64
else ifeq ($(ARCH),x64)
RUN_ARCH := x86_64
else
$(error Unsupported ARCH='$(ARCH)': expected auto, aarch64, arm64, or x86_64)
endif

ifeq ($(_HOST_OS),Darwin)
XRES    ?= 2560
YRES    ?= 1600
MEM     ?= 1G
else
XRES    ?= 1920
YRES    ?= 1080
MEM     ?= 512M
endif
SMP     ?= 4
DISK_MB ?= 48

_RUN_ACCEL := $(ACCEL)
ifeq ($(_RUN_ACCEL),auto)
ifeq ($(KVM),0)
_RUN_ACCEL := tcg
endif
endif

ifeq ($(RUN_ARCH),aarch64)
RUN_QEMU       := $(QEMU_ARM64)
RUN_MACHINE    := -M virt,gic-version=3
RUN_KERNEL     := $(IMG_ARM64)
RUN_INITRD     := $(INITRD_ARM64)
RUN_DISK       := $(DISK_IMG_ARM64)
RUN_EXTRA_DEVS :=
RUN_GUI_VGA    :=
ifeq ($(_RUN_ACCEL),tcg)
GUI_CPU_FLAGS  = -accel tcg -cpu max
else ifeq ($(_RUN_ACCEL),hvf)
GUI_CPU_FLAGS  = -accel hvf -cpu host
else ifeq ($(_RUN_ACCEL),kvm)
GUI_CPU_FLAGS  = -accel kvm -cpu host
else
GUI_CPU_FLAGS  = $(shell \
	if [ "$(_HOST_OS)" = "Darwin" ] && [ "$(_HOST_ARCH)" = "aarch64" ] && $(QEMU_ARM64) -accel help 2>/dev/null | grep -qx hvf; then \
		echo "-accel hvf -cpu host"; \
	elif [ "$(_HOST_ARCH)" = "aarch64" ] && [ -r /dev/kvm ] && [ -w /dev/kvm ] && $(QEMU_ARM64) -accel help 2>/dev/null | grep -qx kvm; then \
		echo "-accel kvm -cpu host"; \
	else \
		echo "-accel tcg -cpu max"; \
	fi)
endif
else
RUN_QEMU       := $(QEMU_X64)
RUN_MACHINE    := -M q35
RUN_KERNEL     := $(PVH_X64)
RUN_INITRD     := $(INITRD_X64)
RUN_DISK       := $(DISK_IMG_X64)
RUN_EXTRA_DEVS := -device isa-debug-exit,iobase=0xf4,iosize=0x04
RUN_GUI_VGA    := -vga none
ifeq ($(_RUN_ACCEL),tcg)
GUI_CPU_FLAGS  := -accel tcg -cpu qemu64,+smep,+smap,+nx
else ifeq ($(_RUN_ACCEL),kvm)
GUI_CPU_FLAGS  := -accel kvm -cpu host
else ifeq ($(_RUN_ACCEL),hvf)
$(error ACCEL=hvf is not supported for x86_64 guest on $(_HOST_ARCH); use ARCH=aarch64 or ACCEL=tcg)
else
GUI_CPU_FLAGS  := $(shell \
	if [ "$(_HOST_ARCH)" = "x86_64" ] && [ -r /dev/kvm ] && [ -w /dev/kvm ]; then \
		echo "-accel kvm -cpu host"; \
	else \
		echo "-cpu qemu64,+smep,+smap,+nx"; \
	fi)
endif
endif

ifndef GUI_DISPLAY
GUI_DISPLAY := $(shell d="$$($(RUN_QEMU) -display help 2>/dev/null)"; \
	if printf '%s\n' "$$d" | grep -qx gtk; then \
		echo "-display gtk,zoom-to-fit=off,show-menubar=off"; \
	elif printf '%s\n' "$$d" | grep -qx cocoa; then \
		echo "-display cocoa,zoom-to-fit=on,show-cursor=off,left-command-key=off"; \
	elif printf '%s\n' "$$d" | grep -qx sdl; then \
		echo "-display sdl"; \
	fi)
endif

run: $(RUN_KERNEL) $(RUN_INITRD) $(RUN_DISK)
	$(RUN_QEMU) $(RUN_MACHINE) $(GUI_CPU_FLAGS) -smp $(SMP) -m $(MEM) \
		-kernel $(RUN_KERNEL) -initrd $(RUN_INITRD) \
		-drive if=none,id=gfs0,format=raw,file=$(RUN_DISK),cache=writeback \
		-device virtio-blk-pci,drive=gfs0,disable-legacy=on \
		-object rng-random,id=rng0,filename=/dev/urandom \
		-device virtio-rng-pci,rng=rng0,disable-legacy=on \
		-netdev user,id=net0 \
		-device virtio-net-pci,netdev=net0,disable-legacy=on \
		$(RUN_EXTRA_DEVS) \
		-echr 0x1e -serial mon:stdio -display none -no-reboot

run-gui: $(RUN_KERNEL) $(RUN_INITRD) $(RUN_DISK)
	@$(PYTHON) tools/ci/host_env.py --check-gui --arch $(RUN_ARCH) --display "$(GUI_DISPLAY)"
	$(RUN_QEMU) -name "Ruby OS" $(RUN_MACHINE) $(GUI_CPU_FLAGS) -smp $(SMP) -m $(MEM) $(RUN_GUI_VGA) \
		$(GUI_DISPLAY) \
		-kernel $(RUN_KERNEL) -initrd $(RUN_INITRD) \
		-drive if=none,id=gfs0,format=raw,file=$(RUN_DISK),cache=writeback \
		-device virtio-blk-pci,drive=gfs0,disable-legacy=on \
		-object rng-random,id=rng0,filename=/dev/urandom \
		-device virtio-rng-pci,rng=rng0,disable-legacy=on \
		-netdev user,id=net0 \
		-device virtio-net-pci,netdev=net0,disable-legacy=on \
		-device virtio-gpu-pci,xres=$(XRES),yres=$(YRES),edid=on,disable-legacy=on \
		-device virtio-keyboard-pci,disable-legacy=on \
		-device virtio-tablet-pci,disable-legacy=on \
		$(RUN_EXTRA_DEVS) \
		-echr 0x1e -serial mon:stdio -no-reboot

clean:
	rm -rf $(BUILD_DIR)

-include $(wildcard $(BUILD_DIR)/*.d)
