# Skink Max bring-up step 3: OpenSBI with Linux as its payload, in one
# boot1.rom that MiSTer's loader puts at the bottom of RAM (0x80000000).
#
#   make            build/boot1.rom
#
# The pieces:
#   OpenSBI v1.9 with our platform (../opensbi/skinkmax), which starts the
#     kernel 2M up and gives it the device tree (skinkmax.dts)
#   Linux, the long-term 6.18 release: allnoconfig plus kernel.config, with
#     an initramfs built in holding init.c, built against the kernel's nolibc
#
# Downloads are pinned: the kernel by its SHA-256 from kernel.org's
# sha256sums.asc, OpenSBI by its commit. Everything builds with Clang and
# LLVM's tools, version 15 or later (LLVM_SUFFIX picks one, -19 by default as
# Debian 12 names them): riscv64-unknown-elf's linker can't link the kernel's
# vDSO or OpenSBI, which are position-independent. Also needs dtc and the
# usual kernel build tools (flex, bison, bc, cpio).

LLVM_SUFFIX ?= -19
JOBS  ?= $(shell nproc)

KVER := 6.18.67
KSHA := 5101aecb9198c8153f6915b5f5186333b8e5f01b7f19ae465f39c14dc3a0a54c
KURL := https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-$(KVER).tar.xz

OSBI_URL    := https://github.com/riscv-software-src/opensbi.git
OSBI_COMMIT := cbf9f6734dd85a982c63e3cb5db7ffe09da839ca

B   := $(abspath build)
K   := $(B)/linux-$(KVER)
KO  := $(B)/kernel
OS  := $(B)/opensbi
OSO := $(B)/opensbi-build
# nolibc and the kernel's headers, for /init
SYS := $(B)/sysroot
KMAKE := $(MAKE) -C $(K) O=$(KO) ARCH=riscv LLVM=$(LLVM_SUFFIX)

all: $(B)/boot1.rom

# ---- Sources ----

$(B)/linux-$(KVER).tar.xz:
	@mkdir -p $(B)
	curl -sSfL -o $@.part $(KURL)
	echo "$(KSHA)  $@.part" | sha256sum -c --quiet
	mv $@.part $@

$(K)/Makefile: $(B)/linux-$(KVER).tar.xz
	tar -C $(B) -xf $<
	touch $@

$(OS)/Makefile:
	rm -rf $(OS)
	git clone -q $(OSBI_URL) $(OS)
	git -C $(OS) checkout -q $(OSBI_COMMIT)

# ---- /init ----

# nolibc's own "headers_standalone" builds in the kernel's source tree, which
# the build in $(KO) then refuses; the kernel's headers come from $(KO)
$(SYS)/include/nolibc.h: $(KO)/.config
	$(MAKE) -C $(K)/tools/include/nolibc ARCH=riscv headers OUTPUT=$(B)/ >/dev/null
	$(KMAKE) headers_install INSTALL_HDR_PATH=$(SYS) >/dev/null

$(B)/init: init.c $(SYS)/include/nolibc.h
	clang$(LLVM_SUFFIX) --target=riscv64-unknown-linux-gnu -march=rv64imafdc_zicsr_zifencei -mabi=lp64d \
		-Os -Wall -static -nostdlib -nostdinc -fno-builtin -fuse-ld=lld$(LLVM_SUFFIX) -fno-stack-protector \
		-fno-asynchronous-unwind-tables -I $(SYS)/include -include nolibc.h $< -o $@

$(B)/initramfs.list: $(B)/init
	printf '%s\n' \
		'dir /dev 0755 0 0' \
		'nod /dev/console 0600 0 0 c 5 1' \
		'nod /dev/mem 0600 0 0 c 1 1' \
		'nod /dev/kmsg 0644 0 0 c 1 11' \
		'dir /proc 0755 0 0' \
		'dir /sys 0755 0 0' \
		'file /init $(B)/init 0755 0 0' > $@

# ---- The kernel ----

$(KO)/.config: kernel.config $(K)/Makefile
	@mkdir -p $(KO)
	{ cat kernel.config; echo 'CONFIG_INITRAMFS_SOURCE="$(B)/initramfs.list"'; } > $(B)/kernel.fragment
	$(KMAKE) KCONFIG_ALLCONFIG=$(B)/kernel.fragment allnoconfig >/dev/null
	@# Every option asked for must have stuck
	@grep '^CONFIG_' $(B)/kernel.fragment | while read -r l; do \
		grep -qxF "$$l" $@ || { echo "kernel config: $$l didn't stick" >&2; rm -f $@; exit 1; }; \
	done

$(KO)/arch/riscv/boot/Image: $(KO)/.config $(B)/initramfs.list $(B)/init
	$(KMAKE) -j$(JOBS) Image

# ---- The device tree and OpenSBI ----

$(B)/skinkmax.dtb: skinkmax.dts
	@mkdir -p $(B)
	dtc -q -I dts -O dtb -o $@ $<

OSBI_PLATFORM := $(wildcard ../opensbi/skinkmax/*)

$(B)/boot1.rom: $(KO)/arch/riscv/boot/Image $(B)/skinkmax.dtb $(OS)/Makefile $(OSBI_PLATFORM)
	$(MAKE) -C $(OS) O=$(OSO) LLVM=$(LLVM_SUFFIX) \
		PLATFORM_DIR=$(abspath ../opensbi) PLATFORM=skinkmax \
		FW_PAYLOAD_PATH=$(KO)/arch/riscv/boot/Image FW_FDT_PATH=$(B)/skinkmax.dtb
	cp $(OSO)/platform/skinkmax/firmware/fw_payload.bin $@

clean:
	rm -rf $(KO) $(OSO) $(SYS) $(B)/init $(B)/initramfs.list $(B)/skinkmax.dtb $(B)/boot1.rom

.PHONY: all clean
