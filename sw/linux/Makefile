# Skink Max's system on its card (bring-up steps 4 and 5).
#
#   make            build/SKINKMAX.BIN: OpenSBI with the device tree and
#                   Linux, which the boot loader (../boot) loads from the
#                   card's FAT32 partition into the bottom of RAM
#   make card       build/card.img, a whole card to write with any imaging
#                   tool: SKINKMAX.BIN on FAT32 (256 MiB), and the root
#                   filesystem on ext4 (1 GiB)
#   make musl       build/musl, the C library for the card's programs, laid
#                   out as on the card (/usr/include, /usr/lib, the dynamic
#                   linker at /lib/ld-musl-riscv64.so.1) with the kernel's
#                   headers; build/clang-rt, compiler-rt's builtins where
#                   Clang looks for them. $(UCC) compiles against both.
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
#     nolibc, a test of the card and the devices); /bin/hello and
#     /bin/hello-static (hello.c, on musl, which init runs), musl's
#     /usr/lib/libc.so and the dynamic linker's name for it; and
#     /test/data.bin, 8 MiB of pseudo-random bytes with their CRC-32
#     (Python's zlib) in data.crc
#   musl, from the checkout in $(MUSL) (~/musl by default), built out of its
#     tree; its compiler runtime is LLVM's compiler-rt builtins (no libgcc),
#     built from the release matching Debian 12's clang-19
#
# Downloads are pinned: the kernel by its SHA-256 from kernel.org's
# sha256sums.asc, OpenSBI by its commit, compiler-rt and LLVM's CMake modules
# by the SHA-256 of the release files whose signatures (LLVM's release-keys.asc,
# Tobias Hieta's key) checked good. Everything builds with Clang and
# LLVM's tools, version 15 or later (LLVM_SUFFIX picks one, -19 by default as
# Debian 12 names them): riscv64-unknown-elf's linker can't link the kernel's
# vDSO or OpenSBI, which are position-independent. Also needs dtc and the
# usual kernel build tools (flex, bison, bc, cpio), and CMake for compiler-rt.

LLVM_SUFFIX ?= -19
JOBS  ?= $(shell nproc)

KVER := 6.18.67
KSHA := 5101aecb9198c8153f6915b5f5186333b8e5f01b7f19ae465f39c14dc3a0a54c
KURL := https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-$(KVER).tar.xz

OSBI_URL    := https://github.com/riscv-software-src/opensbi.git
OSBI_COMMIT := cbf9f6734dd85a982c63e3cb5db7ffe09da839ca

LLVM_VER := 19.1.7
LLVM_URL := https://github.com/llvm/llvm-project/releases/download/llvmorg-$(LLVM_VER)
SHA_compiler-rt := c12b6e764202c615c1a3af9a13d477846878757ae0e29e5f8979215a6958fffc
SHA_cmake       := 11c5a28f90053b0c43d0dec3d0ad579347fc277199c005206b963c19aae514e3

MUSL ?= $(HOME)/musl

B   := $(abspath build)
K   := $(B)/linux-$(KVER)
KO  := $(B)/kernel
OS  := $(B)/opensbi
OSO := $(B)/opensbi-build
# nolibc and the kernel's headers, for /init
SYS := $(B)/sysroot
KMAKE := $(MAKE) -C $(K) O=$(KO) ARCH=riscv LLVM=$(LLVM_SUFFIX)
# compiler-rt's sources, its build, and the resource directory Clang gets
LL  := $(B)/llvm-$(LLVM_VER)
RTB := $(B)/builtins
RES := $(B)/clang-rt
# musl's build, and its install: the sysroot for the card's programs
MB  := $(B)/musl-build
MR  := $(B)/musl

TRIPLE := riscv64-unknown-linux-musl
TARGET := --target=$(TRIPLE) -march=rv64imafdc_zicsr_zifencei -mabi=lp64d
BUILTINS := $(RES)/lib/$(TRIPLE)/libclang_rt.builtins.a
LIBC := $(MR)/usr/lib/libc.so
# The compiler for programs on the card
UCC := clang$(LLVM_SUFFIX) $(TARGET) --sysroot=$(MR) -resource-dir=$(RES) \
	-rtlib=compiler-rt -unwindlib=none -fuse-ld=lld$(LLVM_SUFFIX)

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

# compiler-rt, and the CMake modules it shares with the rest of LLVM
$(B)/%-$(LLVM_VER).src.tar.xz:
	@mkdir -p $(B)
	curl -sSfL -o $@.part $(LLVM_URL)/$(@F)
	echo "$(SHA_$*)  $@.part" | sha256sum -c --quiet
	mv $@.part $@

$(LL)/compiler-rt/CMakeLists.txt: $(B)/compiler-rt-$(LLVM_VER).src.tar.xz $(B)/cmake-$(LLVM_VER).src.tar.xz
	rm -rf $(LL)
	mkdir -p $(LL)
	tar -C $(LL) -xf $(word 1,$^)
	tar -C $(LL) -xf $(word 2,$^)
	mv $(LL)/compiler-rt-$(LLVM_VER).src $(LL)/compiler-rt
	mv $(LL)/cmake-$(LLVM_VER).src $(LL)/cmake
	touch $@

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

$(B)/hello: hello.c $(LIBC)
	$(UCC) -O2 -Wall $< -o $@ -lm

$(B)/hello-static: hello.c $(LIBC)
	$(UCC) -O2 -Wall -static $< -o $@ -lm

# The root filesystem's contents. /dev is devtmpfs, mounted by the kernel.
$(B)/root/sbin/init: $(B)/init $(B)/hello $(B)/hello-static $(LIBC)
	rm -rf $(B)/root
	mkdir -p $(B)/root/sbin $(B)/root/bin $(B)/root/lib $(B)/root/usr/lib $(B)/root/dev \
		$(B)/root/proc $(B)/root/sys $(B)/root/tmp $(B)/root/var $(B)/root/test
	cp $< $@
	cp $(B)/hello $(B)/hello-static $(B)/root/bin/
	cp $(LIBC) $(B)/root/usr/lib/
	cp -P $(MR)/lib/ld-musl-riscv64.so.1 $(B)/root/lib/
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

# ---- musl ----

# musl's configure tries the linker with CC alone, so lld goes in CC: without
# it every linker test fails, and libc.so is linked without --no-undefined
# and --dynamic-list
$(MB)/config.mak: $(MUSL)/configure
	rm -rf $(MB)
	mkdir -p $(MB)
	cd $(MB) && CC="clang$(LLVM_SUFFIX) $(TARGET) -fuse-ld=lld$(LLVM_SUFFIX)" \
		AR=llvm-ar$(LLVM_SUFFIX) RANLIB=llvm-ranlib$(LLVM_SUFFIX) \
		LIBCC=$(RTB)/lib/linux/libclang_rt.builtins-riscv64.a \
		$(MUSL)/configure --target=riscv64 --prefix=/usr --syslibdir=/lib >/dev/null

# The headers first: compiler-rt's builtins need the C library's and the
# kernel's
$(MR)/usr/include/stdio.h: $(MB)/config.mak $(KO)/.config
	$(MAKE) -C $(MB) install-headers DESTDIR=$(MR) >/dev/null
	$(KMAKE) headers_install INSTALL_HDR_PATH=$(MR)/usr >/dev/null

# Clang finds the builtins, crtbegin and crtend in its resource directory,
# whose headers stay its own
$(BUILTINS): $(LL)/compiler-rt/CMakeLists.txt $(MR)/usr/include/stdio.h
	cmake -S $(LL)/compiler-rt/lib/builtins -B $(RTB) -DCMAKE_BUILD_TYPE=Release \
		-DCMAKE_SYSTEM_NAME=Linux -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
		-DCMAKE_C_COMPILER=clang$(LLVM_SUFFIX) -DCMAKE_ASM_COMPILER=clang$(LLVM_SUFFIX) \
		-DCMAKE_C_COMPILER_TARGET=$(TRIPLE) -DCMAKE_ASM_COMPILER_TARGET=$(TRIPLE) \
		-DCMAKE_C_FLAGS="$(TARGET) --sysroot=$(MR)" -DCMAKE_ASM_FLAGS="$(TARGET) --sysroot=$(MR)" \
		-DCMAKE_AR=$(shell command -v llvm-ar$(LLVM_SUFFIX)) \
		-DCMAKE_NM=$(shell command -v llvm-nm$(LLVM_SUFFIX)) \
		-DCMAKE_RANLIB=$(shell command -v llvm-ranlib$(LLVM_SUFFIX)) \
		-DCOMPILER_RT_DEFAULT_TARGET_ONLY=ON >/dev/null
	cmake --build $(RTB) -j$(JOBS) >/dev/null
	mkdir -p $(@D)
	ln -sfn $(shell clang$(LLVM_SUFFIX) -print-resource-dir)/include $(RES)/include
	cp $(RTB)/lib/linux/clang_rt.crtbegin-riscv64.o $(@D)/clang_rt.crtbegin.o
	cp $(RTB)/lib/linux/clang_rt.crtend-riscv64.o $(@D)/clang_rt.crtend.o
	cp $(RTB)/lib/linux/libclang_rt.builtins-riscv64.a $@

# Rebuilt when anything in $(MUSL) changes; musl's own make then redoes
# only what that touches
MUSL_SRC := $(shell find $(MUSL)/arch $(MUSL)/crt $(MUSL)/include $(MUSL)/ldso $(MUSL)/src \
	$(MUSL)/Makefile $(MUSL)/dynamic.list -type f 2>/dev/null)

$(LIBC): $(BUILTINS) $(MUSL_SRC)
	$(MAKE) -C $(MB) -j$(JOBS) >/dev/null
	$(MAKE) -C $(MB) install-headers install-libs DESTDIR=$(MR) >/dev/null
	touch $@

musl: $(LIBC)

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
	rm -rf $(KO) $(OSO) $(SYS) $(B)/init $(B)/hello $(B)/hello-static $(B)/root $(B)/skinkmax.dtb $(B)/SKINKMAX.BIN $(B)/card.img \
		$(RTB) $(RES) $(MB) $(MR)

# ---- The card ----

card: $(B)/card.img

$(B)/card.img: $(B)/SKINKMAX.BIN $(B)/root/sbin/init ../../tools/mkcard.sh
	../../tools/mkcard.sh $@ 256 $(B)/SKINKMAX.BIN 1024 $(B)/root

.PHONY: all card clean musl
