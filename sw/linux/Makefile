# Skink Max's system on its card (bring-up steps 4 and 5).
#
#   make            build/SKINKMAX.BIN: OpenSBI with the device tree and
#                   Linux, which the boot loader (../boot) loads from the
#                   card's FAT32 partition into the bottom of RAM
#   make card       build/card.img, a whole card to write with any imaging
#                   tool: SKINKMAX.BIN on FAT32 (256 MiB), and the root
#                   filesystem on ext4 (1 GiB)
#
# The pieces:
#   OpenSBI v1.9 with our platform (../opensbi/skinkmax), which starts the
#     kernel 2M up and gives it the device tree (skinkmax.dts)
#   Linux, the long-term 6.18 release: allnoconfig plus kernel.config; its
#     root is the card's ext4 partition, through our driver for the card
#     (skinkmax_sd.c); our drivers for the mouse and pads (skinkmax_input.c),
#     the sound (skinkmax_sound.c) and the random number generator
#     (skinkmax_rng.c); the kernel's own for the clock and
#     the keyboard
#   The root filesystem: /sbin/init (init.c, built against the kernel's
#     nolibc, a test of the card and the devices), and /test/data.bin, 8 MiB of
#     pseudo-random bytes with their CRC-32 (Python's zlib) in data.crc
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

all: $(B)/SKINKMAX.BIN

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

# The root filesystem's contents. /dev is devtmpfs, mounted by the kernel.
$(B)/root/sbin/init: $(B)/init
	rm -rf $(B)/root
	mkdir -p $(B)/root/sbin $(B)/root/dev $(B)/root/proc $(B)/root/sys $(B)/root/tmp \
		$(B)/root/var $(B)/root/test
	cp $< $@
	python3 -c 'import random, zlib; d = random.Random(1).randbytes(8 << 20); \
		open("$(B)/root/test/data.bin", "wb").write(d); \
		open("$(B)/root/test/data.crc", "w").write("%08x\n" % zlib.crc32(d))'

# ---- The kernel ----

# Our drivers go into the kernel's tree beside its own of their kind, each
# with its Kconfig entry (Kconfig.<driver>): the card's with the MMC hosts,
# the mouse and pads' with the miscellaneous input drivers, the sound's with
# the generic sound drivers, the random number generator's with the others
DRIVERS :=

# $(1) the driver, $(2) its directory in the tree, $(3) its Kconfig symbol
define driver
$(K)/$(2)/$(1).c: $(1).c Kconfig.$(1) $(K)/Makefile
	cp $$< $$@
	grep -q $(3) $(K)/$(2)/Kconfig || cat Kconfig.$(1) >> $(K)/$(2)/Kconfig
	grep -q $(3) $(K)/$(2)/Makefile || echo 'obj-$$$$(CONFIG_$(3)) += $(1).o' >> $(K)/$(2)/Makefile
DRIVERS += $(K)/$(2)/$(1).c
endef
$(eval $(call driver,skinkmax_sd,drivers/mmc/host,MMC_SKINKMAX))
$(eval $(call driver,skinkmax_input,drivers/input/misc,INPUT_SKINKMAX))
$(eval $(call driver,skinkmax_sound,sound/drivers,SND_SKINKMAX))
$(eval $(call driver,skinkmax_rng,drivers/char/hw_random,HW_RANDOM_SKINKMAX))

$(KO)/.config: kernel.config $(DRIVERS)
	@mkdir -p $(KO)
	cp kernel.config $(B)/kernel.fragment
	$(KMAKE) KCONFIG_ALLCONFIG=$(B)/kernel.fragment allnoconfig >/dev/null
	@# Every option asked for must have stuck
	@grep '^CONFIG_' $(B)/kernel.fragment | while read -r l; do \
		grep -qxF "$$l" $@ || { echo "kernel config: $$l didn't stick" >&2; rm -f $@; exit 1; }; \
	done

$(KO)/arch/riscv/boot/Image: $(KO)/.config $(DRIVERS)
	$(KMAKE) -j$(JOBS) Image

# ---- The device tree and OpenSBI ----

$(B)/skinkmax.dtb: skinkmax.dts
	@mkdir -p $(B)
	dtc -q -I dts -O dtb -o $@ $<

OSBI_PLATFORM := $(wildcard ../opensbi/skinkmax/*)

$(B)/SKINKMAX.BIN: $(KO)/arch/riscv/boot/Image $(B)/skinkmax.dtb $(OS)/Makefile $(OSBI_PLATFORM)
	$(MAKE) -C $(OS) O=$(OSO) LLVM=$(LLVM_SUFFIX) \
		PLATFORM_DIR=$(abspath ../opensbi) PLATFORM=skinkmax \
		FW_PAYLOAD_PATH=$(KO)/arch/riscv/boot/Image FW_FDT_PATH=$(B)/skinkmax.dtb
	cp $(OSO)/platform/skinkmax/firmware/fw_payload.bin $@

clean:
	rm -rf $(KO) $(OSO) $(SYS) $(B)/init $(B)/root $(B)/skinkmax.dtb $(B)/SKINKMAX.BIN $(B)/card.img

# ---- The card ----

card: $(B)/card.img

$(B)/card.img: $(B)/SKINKMAX.BIN $(B)/root/sbin/init ../../tools/mkcard.sh
	../../tools/mkcard.sh $@ 256 $(B)/SKINKMAX.BIN 1024 $(B)/root

.PHONY: all card clean
