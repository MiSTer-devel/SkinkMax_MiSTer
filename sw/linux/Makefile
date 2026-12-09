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
#                   Clang looks for them. $(UCC) compiles against both, with
#                   $(ULDFLAGS) to link.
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
#   The root filesystem: the userland, on musl's /usr/lib/libc.so with the
#     dynamic linker's name for it, everything in /usr, with /bin, /sbin and
#     /lib links to /usr's, as Debian's and Fedora's are. suckless's sinit is
#     /sbin/init, which runs /bin/rc.init; dash is /bin/sh; suckless's ubase
#     and sbase have the commands, sbase's where both have one (dd, mknod),
#     and their manual pages. getty and login (ubase's) on the console. Our
#     files are in root/: rc.init and rc.shutdown, and /etc. /sbin/bootlog
#     (bootlog.c), which rc.init runs, puts the kernel's log and the DDR3
#     port's counters in the bring-up log. pppd makes the network's link
#     to the MiSTer over the serial port, after /sbin/pppfresh (pppfresh.c)
#     has made sure the MiSTer's end is a fresh one; /run is a tmpfs, with
#     /var/run and /var/lock in it. ncurses is the curses and terminfo
#     library, with its database and programs (clear, reset, tput...); dash
#     edits its command lines with libedit, on it.
#   musl, from the checkout in $(MUSL) (~/musl by default), built out of its
#     tree; its compiler runtime is LLVM's compiler-rt builtins (no libgcc),
#     built from the release matching Debian 12's clang-19
#
# Downloads are pinned: the kernel by its SHA-256 from kernel.org's
# sha256sums.asc, OpenSBI, sinit, sbase, ubase, dash and pppd by their
# commits (dash's, its v0.5.13.6 release; pppd's, v2.5.5), ncurses and
# libedit as below, compiler-rt and LLVM's CMake modules by the SHA-256 of
# the release files whose signatures (LLVM's release-keys.asc, Tobias
# Hieta's key) checked good.
# Everything builds with Clang and
# LLVM's tools, version 15 or later (LLVM_SUFFIX picks one, -19 by default as
# Debian 12 names them): riscv64-unknown-elf's linker can't link the kernel's
# vDSO or OpenSBI, which are position-independent. Also needs dtc and the
# usual kernel build tools (flex, bison, bc, cpio), CMake for compiler-rt,
# and autoconf and automake for dash, and libtool too for pppd.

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

SINIT_URL    := https://git.suckless.org/sinit
SINIT_COMMIT := 28c44b6b94a870f2942c37f9cfbae8b770595712
SBASE_URL    := https://git.suckless.org/sbase
SBASE_COMMIT := c546c3a5724c81cee9a11d816a38ccdf17472129
UBASE_URL    := https://git.suckless.org/ubase
UBASE_COMMIT := e8249b49ca3e02032dece5e0cdac3d236667a6d9
DASH_URL     := https://git.kernel.org/pub/scm/utils/dash/dash.git
DASH_COMMIT  := 0a896bfccbefdd5e79ae8ef6061f7e17e20c03f4
# ncurses, by the SHA-256 of the release whose signature (Thomas Dickey's
# key, the same in GNU's keyring and on invisible-island.net) checked good;
# libedit, which has none, by the SHA-256 of the release whose files are
# Skink 2's, every one the same
NCURSES_VER := 6.6
NCURSES_URL := https://ftp.gnu.org/gnu/ncurses/ncurses-$(NCURSES_VER).tar.gz
NCURSES_SHA := 355b4cbbed880b0381a04c46617b7656e362585d52e9cf84a67e2009b749ff11
LIBEDIT_VER := 20260512-3.1
LIBEDIT_URL := https://thrysoee.dk/editline/libedit-$(LIBEDIT_VER).tar.gz
LIBEDIT_SHA := 432d5e7ea8b0116dd39f2eca7bc11d0eed77faa6b77ea526ace89907c23ea4a0
PPP_URL      := https://github.com/ppp-project/ppp.git
PPP_COMMIT   := 4dc474cacfa045d1ee1b10c388d8c864e3ed3b30

B   := $(abspath build)
K   := $(B)/linux-$(KVER)
KO  := $(B)/kernel
OS  := $(B)/opensbi
OSO := $(B)/opensbi-build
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
# The compiler for programs on the card, and what it links with. musl's
# stdc-predef.h (__STDC_ISO_10646__ and the others) goes in first, as GCC
# puts it in on Linux; Clang 19 doesn't for this target.
UCC := clang$(LLVM_SUFFIX) $(TARGET) --sysroot=$(MR) -resource-dir=$(RES) -include stdc-predef.h
ULDFLAGS := -rtlib=compiler-rt -unwindlib=none -fuse-ld=lld$(LLVM_SUFFIX)
UMAKE := CC="$(UCC)" AR=llvm-ar$(LLVM_SUFFIX) RANLIB=llvm-ranlib$(LLVM_SUFFIX)
# For builds whose linking drops LDFLAGS, or flags it doesn't know (libtool)
UCCL := $(UCC) $(ULDFLAGS) -Qunused-arguments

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

# The userland's: $(1) the directory in build, $(2) where from, $(3) the
# commit
define clone
$(B)/$(1)/.cloned:
	rm -rf $(B)/$(1)
	git clone -q $(2) $(B)/$(1)
	git -C $(B)/$(1) checkout -q $(3)
	touch $$@
endef
$(eval $(call clone,sinit,$(SINIT_URL),$(SINIT_COMMIT)))
$(eval $(call clone,sbase,$(SBASE_URL),$(SBASE_COMMIT)))
$(eval $(call clone,ubase,$(UBASE_URL),$(UBASE_COMMIT)))
$(eval $(call clone,dash,$(DASH_URL),$(DASH_COMMIT)))
$(eval $(call clone,ppp,$(PPP_URL),$(PPP_COMMIT)))

# ncurses and libedit, released as tarballs
$(B)/dl/ncurses-$(NCURSES_VER).tar.gz:
	@mkdir -p $(@D)
	curl -sSfL -o $@.part $(NCURSES_URL)
	echo "$(NCURSES_SHA)  $@.part" | sha256sum -c --quiet
	mv $@.part $@

$(B)/dl/libedit-$(LIBEDIT_VER).tar.gz:
	@mkdir -p $(@D)
	curl -sSfL -o $@.part $(LIBEDIT_URL)
	echo "$(LIBEDIT_SHA)  $@.part" | sha256sum -c --quiet
	mv $@.part $@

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

# ---- The userland ----

# Each built in its own tree as its Makefile has it, stripped (-s), with -O2
# where its own flags don't optimise. sinit as its config.mk has it,
# static, so init needs nothing else on the card to start.
$(B)/sinit/sinit: $(B)/sinit/.cloned $(LIBC)
	$(MAKE) -C $(B)/sinit $(UMAKE) LDFLAGS="-s -static $(ULDFLAGS)" >/dev/null

# sbase's patches, patches/sbase, on a clean checkout of its commit
$(B)/sbase/.patched: $(B)/sbase/.cloned $(wildcard patches/sbase/*.patch)
	git -C $(B)/sbase checkout -q -- .
	for p in $(sort $(wildcard patches/sbase/*.patch)); do \
		git -C $(B)/sbase apply $(CURDIR)/$$p || exit 1; done
	touch $@

# sbase's scripts/make (its make, for OpenBSD's sake) is linked without
# LDFLAGS, so the linker's flags go in CC
$(B)/sbase/.built: $(B)/sbase/.patched $(LIBC)
	$(MAKE) -C $(B)/sbase -j$(JOBS) $(UMAKE) CC="$(UCC) $(ULDFLAGS) -Qunused-arguments" \
		CFLAGS=-O2 LDFLAGS=-s PREFIX=/usr >/dev/null
	touch $@

$(B)/ubase/.built: $(B)/ubase/.cloned $(LIBC)
	$(MAKE) -C $(B)/ubase -j$(JOBS) $(UMAKE) CFLAGS="-std=c99 -Wall -Wextra -O2" \
		LDFLAGS="-s $(ULDFLAGS)" >/dev/null
	touch $@

# ncurses, the curses and terminfo library, into the sysroot for programs
# to build with, and into build/ncurses-root for the card, as Arch Linux
# has it: one wide-character library with terminfo's part in it, its
# headers in /usr/include, and libncurses, libtinfo and libcurses its other
# names, so a program's configure finds it by any of them. No C++ binding,
# as there's no C++ library here. Its tic, for the terminfo database, is
# built for this machine, by BUILD_CC.
NCURSES_CONFIGURE := --host=riscv64-linux-musl --build=$(shell cc -dumpmachine) \
	--prefix=/usr --with-shared --with-normal --without-debug --without-cxx \
	--without-cxx-binding --without-ada --without-tests --enable-widec \
	--enable-overwrite --enable-pc-files --with-pkg-config-libdir=/usr/lib/pkgconfig \
	--with-default-terminfo-dir=/usr/share/terminfo \
	--with-terminfo-dirs=/usr/share/terminfo --with-manpage-format=normal \
	--disable-stripping
$(MR)/usr/lib/libncursesw.so: $(B)/dl/ncurses-$(NCURSES_VER).tar.gz $(LIBC)
	rm -rf $(B)/ncurses-$(NCURSES_VER) $(B)/ncurses-build $(B)/ncurses-root
	tar -C $(B) -xf $<
	mkdir -p $(B)/ncurses-build
	cd $(B)/ncurses-build && $(B)/ncurses-$(NCURSES_VER)/configure $(NCURSES_CONFIGURE) \
		$(UMAKE) CFLAGS=-O2 LDFLAGS="$(ULDFLAGS)" BUILD_CC=cc >/dev/null
	$(MAKE) -C $(B)/ncurses-build -j$(JOBS) >/dev/null
	$(MAKE) -C $(B)/ncurses-build install DESTDIR=$(B)/ncurses-root >/dev/null
	$(MAKE) -C $(B)/ncurses-build install DESTDIR=$(MR) >/dev/null
	cd $(MR)/usr/lib && for n in ncurses tinfo curses; do \
		ln -sf libncursesw.so lib$$n.so && ln -sf libncursesw.a lib$$n.a; done
	touch $@

# libedit, the line editor dash edits its command lines with, on ncurses;
# into the sysroot, and build/libedit-root for the card
$(MR)/usr/lib/libedit.so: $(B)/dl/libedit-$(LIBEDIT_VER).tar.gz $(MR)/usr/lib/libncursesw.so
	rm -rf $(B)/libedit-$(LIBEDIT_VER) $(B)/libedit-build $(B)/libedit-root
	tar -C $(B) -xf $<
	mkdir -p $(B)/libedit-build
	cd $(B)/libedit-build && $(B)/libedit-$(LIBEDIT_VER)/configure --host=riscv64-linux-musl \
		--prefix=/usr --disable-examples CC="$(UCCL)" CFLAGS=-O2 \
		AR=llvm-ar$(LLVM_SUFFIX) RANLIB=llvm-ranlib$(LLVM_SUFFIX) >/dev/null
	$(MAKE) -C $(B)/libedit-build -j$(JOBS) >/dev/null
	$(MAKE) -C $(B)/libedit-build install DESTDIR=$(B)/libedit-root >/dev/null
	$(MAKE) -C $(B)/libedit-build install DESTDIR=$(MR) >/dev/null
	rm -f $(MR)/usr/lib/libedit.la
	touch $@

# dash's patches, patches/dash, on a clean checkout of its commit
$(B)/dash/.patched: $(B)/dash/.cloned $(wildcard patches/dash/*.patch)
	git -C $(B)/dash checkout -q -- .
	for p in $(sort $(wildcard patches/dash/*.patch)); do \
		git -C $(B)/dash apply $(CURDIR)/$$p || exit 1; done
	touch $@

# dash's configure is made by its autogen.sh; its generators (mksyntax and
# the others) are built for this machine, by CC_FOR_BUILD. With libedit:
# command lines edited with emacs's keys or vi's, history, Tab completing
# names of files (patches/dash/01).
$(B)/dash-build/src/dash: $(B)/dash/.patched $(MR)/usr/lib/libedit.so
	cd $(B)/dash && ./autogen.sh >/dev/null 2>&1
	rm -rf $(B)/dash-build
	mkdir -p $(B)/dash-build
	cd $(B)/dash-build && $(B)/dash/configure --host=riscv64-linux-musl CC="$(UCC)" \
		CFLAGS=-O2 LDFLAGS="-s $(ULDFLAGS)" CC_FOR_BUILD=cc --with-libedit >/dev/null
	$(MAKE) -C $(B)/dash-build -j$(JOBS) >/dev/null

# pppd, for the link to the MiSTer's pppd (etc/ppp/peers/mister): no
# OpenSSL, PAM, pcap or plugins, so none of Microsoft's extensions or
# EAP-TLS; no IPv6, as the kernel has none. Its configure is made by its
# autogen.sh.
$(B)/ppp-build/pppd/pppd: $(B)/ppp/.cloned $(LIBC)
	cd $(B)/ppp && NOCONFIGURE=1 ./autogen.sh >/dev/null 2>&1
	rm -rf $(B)/ppp-build
	mkdir -p $(B)/ppp-build
	cd $(B)/ppp-build && $(B)/ppp/configure --host=riscv64-linux-musl CC="$(UCC)" \
		CFLAGS=-O2 LDFLAGS="-s $(ULDFLAGS)" --prefix=/usr --sysconfdir=/etc \
		--localstatedir=/var --without-openssl --without-pam --without-pcap \
		--disable-microsoft-extensions --disable-eaptls --disable-peap \
		--disable-plugins --disable-ipv6cp --disable-shared >/dev/null
	$(MAKE) -C $(B)/ppp-build/pppd -j$(JOBS) >/dev/null

# pppd's connect program for the link to the MiSTer (pppfresh.c)
$(B)/pppfresh: pppfresh.c $(LIBC)
	$(UCC) -O2 -Wall -Wextra $(ULDFLAGS) -s $< -o $@

$(B)/bootlog: bootlog.c $(LIBC)
	$(UCC) -O2 -Wall $(ULDFLAGS) -s $< -o $@

ROOT_FILES := $(shell find root -type f)

# The root filesystem's contents. /dev is devtmpfs, mounted by the kernel.
# ubase's commands go in before sbase's, so sbase's win where both have
# one; their manual pages in /usr/share/man, for a reader to come. sbase
# is built for /usr too, where bc looks for its library.
$(B)/root.stamp: $(B)/sinit/sinit $(B)/sbase/.built $(B)/ubase/.built $(B)/dash-build/src/dash \
    $(B)/ppp-build/pppd/pppd $(B)/pppfresh $(B)/bootlog $(LIBC) $(ROOT_FILES)
	rm -rf $(B)/root
	mkdir -p $(B)/root
	cd $(B)/root && mkdir -p usr/bin usr/sbin usr/lib usr/share/man/man8 dev proc sys \
			tmp run var/lib var/log root mnt && \
		ln -s usr/bin bin && ln -s usr/sbin sbin && ln -s usr/lib lib && \
		ln -s ../run var/run && ln -s ../run/lock var/lock
	cp -R root/. $(B)/root/
	$(MAKE) -C $(B)/ubase install DESTDIR=$(B)/root PREFIX=/usr >/dev/null
	$(MAKE) -C $(B)/sbase install DESTDIR=$(B)/root PREFIX=/usr >/dev/null
	cp $(B)/sinit/sinit $(B)/root/usr/sbin/init
	cp $(B)/dash-build/src/dash $(B)/root/usr/bin/sh
	cp $(B)/bootlog $(B)/root/usr/sbin/bootlog
	cp $(B)/ppp-build/pppd/pppd $(B)/pppfresh $(B)/root/usr/sbin/
	cp $(B)/ppp/pppd/pppd.8 $(B)/root/usr/share/man/man8/
	mkdir -p $(B)/root/usr/share/doc/ppp
	cp $(B)/ppp/LICENSE.BSD $(B)/ppp/LICENSE.GPL-2 $(B)/root/usr/share/doc/ppp/
	cd $(B)/ncurses-root/usr && cp -P lib/lib*.so.6* lib/terminfo $(B)/root/usr/lib/ && \
		cp -R share/. $(B)/root/usr/share/ && \
		cp -P $$(ls -d bin/* | grep -v config) $(B)/root/usr/bin/
	cd $(B)/libedit-root/usr && cp -P lib/libedit.so.* $(B)/root/usr/lib/ && \
		cp -R share/. $(B)/root/usr/share/
	llvm-strip$(LLVM_SUFFIX) --strip-unneeded $(B)/root/usr/lib/libncursesw.so.6.* \
		$(B)/root/usr/lib/libformw.so.6.* $(B)/root/usr/lib/libmenuw.so.6.* \
		$(B)/root/usr/lib/libpanelw.so.6.* $(B)/root/usr/lib/libedit.so.0.*
	cd $(B)/ncurses-root/usr/bin && for f in $$(ls | grep -v config); do \
		[ -L $$f ] || llvm-strip$(LLVM_SUFFIX) $(B)/root/usr/bin/$$f; done
	cp $(LIBC) $(B)/root/usr/lib/
	cp -P $(MR)/lib/ld-musl-riscv64.so.1 $(B)/root/usr/lib/
	chmod 600 $(B)/root/etc/shadow
	chmod 700 $(B)/root/root
	touch $@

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
	rm -rf $(KO) $(OSO) $(B)/root $(B)/root.stamp $(B)/skinkmax.dtb $(B)/SKINKMAX.BIN \
		$(B)/card.img $(RTB) $(RES) $(MB) $(MR) $(B)/bootlog $(B)/pppfresh \
		$(B)/dash-build $(B)/ppp-build \
		$(B)/ncurses-$(NCURSES_VER) $(B)/ncurses-build $(B)/ncurses-root \
		$(B)/libedit-$(LIBEDIT_VER) $(B)/libedit-build $(B)/libedit-root
	-for d in sinit sbase ubase; do $(MAKE) -C $(B)/$$d clean >/dev/null; done
	rm -f $(B)/sbase/.patched $(B)/sbase/.built $(B)/ubase/.built $(B)/dash/.patched

# ---- The card ----

card: $(B)/card.img

$(B)/card.img: $(B)/SKINKMAX.BIN $(B)/root.stamp ../../tools/mkcard.sh
	../../tools/mkcard.sh $@ 256 $(B)/SKINKMAX.BIN 1024 $(B)/root

.PHONY: all card clean musl
