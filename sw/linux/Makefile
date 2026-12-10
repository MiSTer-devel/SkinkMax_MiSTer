# Skink Max's system on its card (bring-up steps 4 and 5).
#
#   make            build/SKINKMAX.BIN: OpenSBI with the device tree and
#                   Linux, which the boot loader (../boot) loads from the
#                   card's FAT32 partition into the bottom of RAM
#   make card       build/card.img, a whole card to write with any imaging
#                   tool: SKINKMAX.BIN and the boot loader's picture,
#                   SKINKMAX.PIC, on FAT32 (256 MiB), and the root
#                   filesystem on ext4 (1 GiB), installed by apk from the
#                   repository's packages
#   make repo       build/repo, the package repository: riscv64/'s packages,
#                   the system's (skinkmax needs them all) and the rest, and
#                   its index, Packages.adb, signed with $(APK_KEY)
#   make apk-key    $(APK_KEY), the key that signs them, once
#   make publish    build/repo onto the repository's server ($(REPO_DEST))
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
#     the sound (skinkmax_sound.c), the OPL3 (skinkmax_opl3.c), the random
#     number generator (skinkmax_rng.c) and the framebuffer
#     (skinkmax_fb.c); the kernel's own for the clock and the keyboard, and
#     for the serial port, 8250_dw, with ppp_async over it, both made
#     faster (patches/linux)
#   The root filesystem: the userland, on musl's /usr/lib/libc.so with the
#     dynamic linker's name for it, everything in /usr, with /bin, /sbin and
#     /lib links to /usr's, as Debian's and Fedora's are. suckless's sinit is
#     /sbin/init, which runs /bin/rc.init; dash is /bin/sh, and bash the
#     shell people log in to, as on Debian; suckless's ubase
#     and sbase have the commands, sbase's where both have one (dd, mknod),
#     and their manual pages. getty and login (ubase's) on the console. Our
#     files are in root/: rc.init and rc.shutdown, reboot and poweroff
#     (which signal sinit to run rc.shutdown), and /etc. /sbin/bootlog
#     (bootlog.c), which rc.init runs, puts the kernel's log and the DDR3
#     port's counters in the bring-up log. pppd makes the network's link
#     to the MiSTer over the serial port, after /sbin/pppfresh (pppfresh.c)
#     has made sure the MiSTer's end is a fresh one; /run is a tmpfs, with
#     /var/run and /var/lock in it. ncurses is the curses and terminfo
#     library, with its database and programs (clear, reset, tput...); dash
#     edits its command lines with libedit, on it. iputils (ping, tracepath,
#     arping) and iproute2 (ip, ss); OpenSSH, whose sshd rc.init starts.
#     shadow's useradd and the other tools for accounts and groups; sudo,
#     for the wheel group. Vim (vi too) and nano; less; mandoc's man, with
#     zlib, which it links. ALSA's library and utilities, and sbiload.
#     htop, from the checkout in $(HTOP) (~/htop by default). tcc, the Tiny
#     C Compiler, from the checkout in $(TINYCC) (~/projects/tinycc by
#     default), with musl-dev, musl's headers and start-up files. apk-tools'
#     apk, the package manager, on OpenSSL's libraries. Each of these is a
#     package, and the root filesystem is what apk installs from them.
#   musl, from the checkout in $(MUSL) (~/musl by default), built out of its
#     tree; its compiler runtime is LLVM's compiler-rt builtins (no libgcc),
#     built from the release matching Debian 12's clang-19
#
# Downloads are pinned: the kernel by its SHA-256 from kernel.org's
# sha256sums.asc; OpenSBI, sinit, sbase, ubase, dash, pppd, Vim, fbDOOM and
# Chocolate Doom by their commits (dash's, its v0.5.13.6 release; pppd's,
# v2.5.5; Vim's, v9.2.1501; Chocolate Doom's, 2.1.0); ncurses, libedit,
# iputils, iproute2, OpenSSH, shadow, sudo, less, nano, zlib, mandoc,
# ALSA's, OpenSSL, apk-tools, Lua and fastfetch as below; compiler-rt and LLVM's
# CMake modules by the SHA-256 of the release files whose signatures
# (LLVM's release-keys.asc, Tobias Hieta's key) checked good.
# Everything builds with Clang and
# LLVM's tools, version 15 or later (LLVM_SUFFIX picks one, -19 by default as
# Debian 12 names them): riscv64-unknown-elf's linker can't link the kernel's
# vDSO or OpenSBI, which are position-independent. Also needs dtc and the
# usual kernel build tools (flex, bison, bc, cpio), CMake for compiler-rt
# and fastfetch, and autoconf and automake for dash, and libtool too for
# pppd; Meson for iputils and apk-tools, Ninja for those and fastfetch, and
# fakeroot for apk's packages and database. Lua, for apk's build, is built here from its release.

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
HTOP ?= $(HOME)/htop
TINYCC ?= $(HOME)/projects/tinycc

SINIT_URL    := https://git.suckless.org/sinit
SINIT_COMMIT := 28c44b6b94a870f2942c37f9cfbae8b770595712
SBASE_URL    := https://git.suckless.org/sbase
SBASE_COMMIT := c546c3a5724c81cee9a11d816a38ccdf17472129
UBASE_URL    := https://git.suckless.org/ubase
UBASE_COMMIT := e8249b49ca3e02032dece5e0cdac3d236667a6d9
DASH_URL     := https://git.kernel.org/pub/scm/utils/dash/dash.git
DASH_COMMIT  := 0a896bfccbefdd5e79ae8ef6061f7e17e20c03f4
VIM_URL      := https://github.com/vim/vim.git
VIM_COMMIT   := afe2b4606d68e508945879e82abc1864c3424cd7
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
# The network's programs, by the SHA-256 of releases whose signatures
# checked good, each signer's key the same from two places: iputils (Petr
# Vorel's; keys.openpgp.org, keyserver.ubuntu.com), with its manual pages
# built; iproute2, its release for the kernel's 6.18 (Stephen Hemminger's,
# over the uncompressed tar; kernel.org's pgpkeys, keys.openpgp.org);
# OpenSSH, portable (Damien Miller's; OpenBSD's RELEASE_KEY.asc,
# keyserver.ubuntu.com); shadow (Alejandro Colomar's) and sudo (Todd C.
# Miller's), each from keyserver.ubuntu.com and keys.openpgp.org
IPUTILS_VER  := 20250605
IPUTILS_URL  := https://github.com/iputils/iputils/releases/download/$(IPUTILS_VER)/iputils-$(IPUTILS_VER).tar.xz
IPUTILS_SHA  := 6f213700dbf96b5cc4499ca70cb15ecd69c09f405b06785bb4a1a10b572b6276
IPROUTE2_VER := 6.18.0
IPROUTE2_URL := https://mirrors.edge.kernel.org/pub/linux/utils/net/iproute2/iproute2-$(IPROUTE2_VER).tar.xz
IPROUTE2_SHA := 6ba520e1975e4c50dc931eeae91ea37c198b8a173744885f8895b84325f9d456
OPENSSH_VER  := 10.6p2
OPENSSH_URL  := https://cdn.openbsd.org/pub/OpenBSD/OpenSSH/portable/openssh-$(OPENSSH_VER).tar.gz
OPENSSH_SHA  := 9ae44872090cf2f06b3cf9ff147e7f16f309671340763ed2f99248398ae29d5b
SHADOW_VER   := 4.20.4
SHADOW_URL   := https://github.com/shadow-maint/shadow/releases/download/$(SHADOW_VER)/shadow-$(SHADOW_VER).tar.xz
SHADOW_SHA   := 639d03cd7821b4086deba50485a1b8041acbb0d1d3c33c20ebd4708e0eeb9bc7
SUDO_VER     := 1.9.17p2
SUDO_URL     := https://www.sudo.ws/dist/sudo-$(SUDO_VER).tar.gz
SUDO_SHA     := 4a38a1ab3adb1199257edc2a7c4a2bd714665eb605b04368843b06dada2cfcfb
# bash (Chet Ramey's; GNU's keyring, keyserver.ubuntu.com), with its 20
# official patches, patches/bash, each signed by the same key
BASH_VER     := 5.3
BASH_URL     := https://ftp.gnu.org/gnu/bash/bash-$(BASH_VER).tar.gz
BASH_SHA     := 0d5cd86965f869a26cf64f4b71be7b96f90a3ba8b3d74e27e8e9d9d5550f31ba
# The editors and the manual's readers: less (Mark Nudelman's;
# greenwoodsoftware.com, keyserver.ubuntu.com), its recommended release;
# nano (Benno Schulenberg's; keyserver.ubuntu.com, keys.openpgp.org, GNU's
# keyring); zlib (Mark Adler's; keyserver.ubuntu.com, keys.openpgp.org);
# mandoc, which has no signature, by the SHA-256 in Debian's
# mdocml_1.14.6-4.dsc, its SHA-512 Alpine's APKBUILD's too
LESS_VER     := 710
LESS_URL     := https://www.greenwoodsoftware.com/less/less-$(LESS_VER).tar.gz
LESS_SHA     := d1008fb78dcae1323ddab664bcb352a61f022b1b131bd8018548e021d975ec7a
NANO_VER     := 9.3
NANO_URL     := https://www.nano-editor.org/dist/v9/nano-$(NANO_VER).tar.xz
NANO_SHA     := a9affc52c9596ee0682bcdd4ceb3c0b235eb221d83d733dfd9b0dff45897cb0d
ZLIB_VER     := 1.4
ZLIB_URL     := https://zlib.net/zlib-$(ZLIB_VER).tar.gz
ZLIB_SHA     := 02dd159783677a749c04adbdd02b55b8a2bcc7e054f51b76b549199a916ad584
MANDOC_VER   := 1.14.6
MANDOC_URL   := https://mandoc.bsd.lv/snapshots/mandoc-$(MANDOC_VER).tar.gz
MANDOC_SHA   := 8bf0d570f01e70a6e124884088870cbed7537f36328d512909eb10cd53179d9c
# ALSA's library, utilities and tools, each signed by the ALSA Release
# Team's key, F04DF50737AC1A884C4B3D718380596DA6E59C91
ALSA_LIB_VER   := 1.2.16.1
ALSA_LIB_URL   := https://www.alsa-project.org/files/pub/lib/alsa-lib-$(ALSA_LIB_VER).tar.bz2
ALSA_LIB_SHA   := f740db7f488255944ffd4428416ee3390a96742856916433df468c281436480e
ALSA_UTILS_VER := 1.2.16
ALSA_UTILS_URL := https://www.alsa-project.org/files/pub/utils/alsa-utils-$(ALSA_UTILS_VER).tar.bz2
ALSA_UTILS_SHA := 092399d5e8749a1d5e188e393157521cec4b75693b60ebb79bbce728cff2232c
ALSA_TOOLS_VER := 1.2.15
ALSA_TOOLS_URL := https://www.alsa-project.org/files/pub/tools/alsa-tools-$(ALSA_TOOLS_VER).tar.bz2
ALSA_TOOLS_SHA := 800498d35233672ef67f4bf74cc6e1d37e1fe70c0540e2d2e062f2319e7b5df7
# OpenSSL, its long-term 3.5 release, signed by OpenSSL's key
# B146647E45A7B33947AB226B2A2C87D161692D40 (openssl-library.org's
# pubkeys.asc); apk-tools, Alpine's package manager, its SHA-512 the one in
# Alpine's APKBUILD for it
OPENSSL_VER := 3.5.10
OPENSSL_URL := https://github.com/openssl/openssl/releases/download/openssl-$(OPENSSL_VER)/openssl-$(OPENSSL_VER).tar.gz
OPENSSL_SHA := 809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
APK_VER     := 3.0.11
APK_URL     := https://gitlab.alpinelinux.org/alpine/apk-tools/-/archive/v$(APK_VER)/apk-tools-v$(APK_VER).tar.gz
APK_SHA     := 6098fed5888a392bf5337a728a78ce1707a28cf9ec2650f078e29f21e9bc926f
# Lua, by the SHA-256 on lua.org's download page
LUA_VER     := 5.5.1
LUA_URL     := https://www.lua.org/ftp/lua-$(LUA_VER).tar.gz
LUA_SHA     := 1c4b4068d67061f2a2231ad2b5422e77acea1487ea9890f6320af614f4373dce
# fastfetch, by the SHA-256 of the release whose SHA-512 is the one in
# Alpine's APKBUILD for it
FASTFETCH_VER := 2.72.0
FASTFETCH_URL := https://github.com/fastfetch-cli/fastfetch/archive/refs/tags/$(FASTFETCH_VER).tar.gz
FASTFETCH_SHA := 7d5964e7e91a2bc04725cf8fb7f4b0481d528e797dbf2ef60a095cc1b82123e7
PPP_URL      := https://github.com/ppp-project/ppp.git
PPP_COMMIT   := 4dc474cacfa045d1ee1b10c388d8c864e3ed3b30
# fbDOOM, and Chocolate Doom at its 2.1.0 release's commit, for the files
# fbDOOM lacks
FBDOOM_URL    := https://github.com/maximevince/fbDOOM.git
FBDOOM_COMMIT := e52885ff8a4cba99586c33b09339a9a56a69c041
CHOCO_URL     := https://github.com/chocolate-doom/chocolate-doom.git
CHOCO_COMMIT  := d61a8018fd43137342a587b6e05a487e8c3a566b
# JFDuke3D, whose submodules (jfbuild, jfmact, jfaudiolib) it pins itself
DUKE3D_URL    := https://github.com/jonof/jfduke3d.git
DUKE3D_COMMIT := 55c5f9592d2a78e427a2bbdb13ce3c4c9ccf6f04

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

# Our changes to Linux's own files, patches/linux. The files the patches
# touched last time, and touch now, come fresh from the tarball first, so
# a patch changed or dropped leaves nothing behind; tar's -m dates them
# now, so kbuild rebuilds what they're in. .patched lists them.
KPATCHES := $(sort $(wildcard patches/linux/*.patch))
$(K)/.patched: $(K)/Makefile $(KPATCHES)
	f="$$(cat $@ 2>/dev/null; sed -n 's|^+++ b/||p' /dev/null $(KPATCHES) | cut -f1)"; \
	if [ -n "$$f" ]; then \
		tar -C $(B) -xmf $(B)/linux-$(KVER).tar.xz $$(printf 'linux-$(KVER)/%s\n' $$f | sort -u); \
	fi
	for p in $(KPATCHES); do patch -d $(K) -p1 -s < $$p || exit 1; done
	sed -n 's|^+++ b/||p' /dev/null $(KPATCHES) | cut -f1 | sort -u > $@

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
$(eval $(call clone,vim,$(VIM_URL),$(VIM_COMMIT)))
$(eval $(call clone,fbdoom,$(FBDOOM_URL),$(FBDOOM_COMMIT)))
$(eval $(call clone,chocolate-doom,$(CHOCO_URL),$(CHOCO_COMMIT)))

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

$(B)/dl/iputils-$(IPUTILS_VER).tar.xz:
	@mkdir -p $(@D)
	curl -sSfL -o $@.part $(IPUTILS_URL)
	echo "$(IPUTILS_SHA)  $@.part" | sha256sum -c --quiet
	mv $@.part $@

$(B)/dl/iproute2-$(IPROUTE2_VER).tar.xz:
	@mkdir -p $(@D)
	curl -sSfL -o $@.part $(IPROUTE2_URL)
	echo "$(IPROUTE2_SHA)  $@.part" | sha256sum -c --quiet
	mv $@.part $@

$(B)/dl/openssh-$(OPENSSH_VER).tar.gz:
	@mkdir -p $(@D)
	curl -sSfL -o $@.part $(OPENSSH_URL)
	echo "$(OPENSSH_SHA)  $@.part" | sha256sum -c --quiet
	mv $@.part $@

$(B)/dl/shadow-$(SHADOW_VER).tar.xz:
	@mkdir -p $(@D)
	curl -sSfL -o $@.part $(SHADOW_URL)
	echo "$(SHADOW_SHA)  $@.part" | sha256sum -c --quiet
	mv $@.part $@

$(B)/dl/sudo-$(SUDO_VER).tar.gz:
	@mkdir -p $(@D)
	curl -sSfL -o $@.part $(SUDO_URL)
	echo "$(SUDO_SHA)  $@.part" | sha256sum -c --quiet
	mv $@.part $@

# bash, less, nano, zlib, mandoc, ALSA's, OpenSSL, apk-tools, Lua and
# fastfetch: $(1) the name, $(2) its variables' prefix,
# $(3) the file's suffix
define tarball
$(B)/dl/$(1)-$$($(2)_VER).$(3):
	@mkdir -p $$(@D)
	curl -sSfL -o $$@.part $$($(2)_URL)
	echo "$$($(2)_SHA)  $$@.part" | sha256sum -c --quiet
	mv $$@.part $$@
endef
$(eval $(call tarball,bash,BASH,tar.gz))
$(eval $(call tarball,less,LESS,tar.gz))
$(eval $(call tarball,nano,NANO,tar.xz))
$(eval $(call tarball,zlib,ZLIB,tar.gz))
$(eval $(call tarball,mandoc,MANDOC,tar.gz))
$(eval $(call tarball,alsa-lib,ALSA_LIB,tar.bz2))
$(eval $(call tarball,alsa-utils,ALSA_UTILS,tar.bz2))
$(eval $(call tarball,alsa-tools,ALSA_TOOLS,tar.bz2))
$(eval $(call tarball,openssl,OPENSSL,tar.gz))
$(eval $(call tarball,apk-tools,APK,tar.gz))
$(eval $(call tarball,lua,LUA,tar.gz))
$(eval $(call tarball,fastfetch,FASTFETCH,tar.gz))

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

# ubase's patches, patches/ubase, on a clean checkout of its commit
$(B)/ubase/.patched: $(B)/ubase/.cloned $(wildcard patches/ubase/*.patch)
	git -C $(B)/ubase checkout -q -- .
	for p in $(sort $(wildcard patches/ubase/*.patch)); do \
		git -C $(B)/ubase apply $(CURDIR)/$$p || exit 1; done
	touch $@

$(B)/ubase/.built: $(B)/ubase/.patched $(LIBC)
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
# EAP-TLS; no IPv6, as the kernel has none. Its configure is made by
# autoreconf, in a clean checkout, as its autogen.sh does, but for the
# configure it runs there too (it ignores NOCONFIGURE), which stops one in
# build/ppp-build.
$(B)/ppp-build/pppd/pppd: $(B)/ppp/.cloned $(LIBC)
	git -C $(B)/ppp clean -fdxq -e .cloned
	cd $(B)/ppp && autoreconf --install --symlink >/dev/null 2>&1
	rm -rf $(B)/ppp-build
	mkdir -p $(B)/ppp-build
	cd $(B)/ppp-build && $(B)/ppp/configure --host=riscv64-linux-musl CC="$(UCC)" \
		CFLAGS=-O2 LDFLAGS="-s $(ULDFLAGS)" --prefix=/usr --sysconfdir=/etc \
		--localstatedir=/var --without-openssl --without-pam --without-pcap \
		--disable-microsoft-extensions --disable-eaptls --disable-peap \
		--disable-plugins --disable-ipv6cp --disable-shared >/dev/null
	$(MAKE) -C $(B)/ppp-build/pppd -j$(JOBS) >/dev/null

# Meson's description of the board's compiler, for iputils and apk-tools;
# pkg-config kept to the sysroot. Replaced only when it changes, so that
# an edit elsewhere in this Makefile doesn't rebuild both packages under
# the versions they already have
$(B)/meson-cross.ini: Makefile
	@mkdir -p $(B)
	printf '%s\n' "[binaries]" \
		"c = ['clang$(LLVM_SUFFIX)', '--target=$(TRIPLE)', '-march=rv64imafdc_zicsr_zifencei', '-mabi=lp64d', '--sysroot=$(MR)', '-resource-dir=$(RES)', '-include', 'stdc-predef.h']" \
		"ar = 'llvm-ar$(LLVM_SUFFIX)'" "strip = 'llvm-strip$(LLVM_SUFFIX)'" \
		"pkg-config = 'pkg-config'" "" \
		"[properties]" "sys_root = '$(MR)'" "pkg_config_libdir = '$(MR)/usr/lib/pkgconfig'" "" \
		"[built-in options]" "c_args = ['-O2']" \
		"c_link_args = ['-rtlib=compiler-rt', '-unwindlib=none', '-fuse-ld=lld$(LLVM_SUFFIX)']" "" \
		"[host_machine]" "system = 'linux'" "cpu_family = 'riscv64'" "cpu = 'riscv64'" \
		"endian = 'little'" > $@.new
	if cmp -s $@.new $@; then rm $@.new; else mv $@.new $@; fi

# iputils: ping, tracepath and arping (clockdiff left out), with no libcap
# (root runs them), libidn2 or gettext; into build/iputils-root
$(B)/iputils-root/usr/bin/ping: $(B)/dl/iputils-$(IPUTILS_VER).tar.xz $(B)/meson-cross.ini $(LIBC)
	rm -rf $(B)/iputils-$(IPUTILS_VER) $(B)/iputils-build $(B)/iputils-root
	tar -C $(B) -xf $<
	meson setup $(B)/iputils-build $(B)/iputils-$(IPUTILS_VER) --cross-file $(B)/meson-cross.ini \
		--prefix=/usr --buildtype=plain -DUSE_CAP=false -DUSE_IDN=false \
		-DUSE_GETTEXT=false -DBUILD_CLOCKDIFF=false -DBUILD_MANS=true -DSKIP_TESTS=true >/dev/null
	ninja -C $(B)/iputils-build >/dev/null
	DESTDIR=$(B)/iputils-root meson install -C $(B)/iputils-build --no-rebuild >/dev/null

# iproute2: ip, ss and misc's others (tc and the rest left out), with
# patches/iproute2; into build/iproute2-root. Its configure tries the
# compiler with links, so the linker's flags go in CC.
$(B)/iproute2-root/sbin/ip: $(B)/dl/iproute2-$(IPROUTE2_VER).tar.xz $(wildcard patches/iproute2/*.patch) $(LIBC)
	rm -rf $(B)/iproute2-$(IPROUTE2_VER) $(B)/iproute2-root
	tar -C $(B) -xf $<
	for p in $(sort $(wildcard patches/iproute2/*.patch)); do \
		patch -s -d $(B)/iproute2-$(IPROUTE2_VER) -p1 < $$p || exit 1; done
	cd $(B)/iproute2-$(IPROUTE2_VER) && CC="$(UCCL)" AR=llvm-ar$(LLVM_SUFFIX) PKG_CONFIG=false \
		./configure --prefix=/usr --libbpf_force off >/dev/null
	$(MAKE) -C $(B)/iproute2-$(IPROUTE2_VER) -j$(JOBS) SUBDIRS="lib ip misc" CC="$(UCCL)" \
		AR=llvm-ar$(LLVM_SUFFIX) HOSTCC=cc >/dev/null
	$(MAKE) -C $(B)/iproute2-$(IPROUTE2_VER)/man/man8 >/dev/null
	$(MAKE) -C $(B)/iproute2-$(IPROUTE2_VER) install SUBDIRS="lib ip misc" CC="$(UCCL)" \
		DESTDIR=$(B)/iproute2-root >/dev/null
	mkdir -p $(B)/iproute2-root/usr/share/man/man8
	cd $(B)/iproute2-$(IPROUTE2_VER)/man/man8 && cp ip.8 ip-*.8 ss.8 ifstat.8 nstat.8 \
		lnstat.8 rtacct.8 rtmon.8 routel.8 $(B)/iproute2-root/usr/share/man/man8/

# OpenSSH: sshd, which rc.init starts, its sftp-server, and ssh, scp, sftp
# and ssh-keygen and the rest; into build/openssh-root. With its own crypto,
# no OpenSSL; no zlib, so no compression; no lastlog or wtmp, which musl
# doesn't keep. Its configuration in /etc/ssh, sshd's unprivileged half in
# /var/empty as user sshd. With patches/openssh. Stripped by llvm-strip,
# not install's strip.
$(B)/openssh-root/usr/sbin/sshd: $(B)/dl/openssh-$(OPENSSH_VER).tar.gz $(wildcard patches/openssh/*.patch) $(LIBC)
	rm -rf $(B)/openssh-$(OPENSSH_VER) $(B)/openssh-build $(B)/openssh-root
	tar -C $(B) -xf $<
	for p in $(sort $(wildcard patches/openssh/*.patch)); do \
		patch -s -d $(B)/openssh-$(OPENSSH_VER) -p1 < $$p || exit 1; done
	mkdir -p $(B)/openssh-build
	cd $(B)/openssh-build && $(B)/openssh-$(OPENSSH_VER)/configure --host=riscv64-linux-musl \
		--prefix=/usr --sysconfdir=/etc/ssh --libexecdir=/usr/lib/ssh --with-pid-dir=/run \
		--with-privsep-path=/var/empty --with-privsep-user=sshd --with-mantype=man \
		--without-openssl --without-zlib --disable-lastlog --disable-wtmp --disable-wtmpx \
		CC="$(UCCL)" CFLAGS=-O2 AR=llvm-ar$(LLVM_SUFFIX) RANLIB=llvm-ranlib$(LLVM_SUFFIX) >/dev/null
	$(MAKE) -C $(B)/openssh-build -j$(JOBS) >/dev/null
	$(MAKE) -C $(B)/openssh-build install-nokeys DESTDIR=$(B)/openssh-root STRIP_OPT= >/dev/null

# shadow: useradd and the rest, into build/shadow-root, of which the card
# takes the tools for accounts and groups (SHADOW_TOOLS) and login.defs;
# ubase's login, passwd and su stay. No PAM, logind, subordinate IDs or
# NLS, and none of the libraries it can use (ACL, audit, SELinux, libbsd,
# nscd, sssd, tcb). Its manual pages are made from DocBook only, by
# xsltproc and DocBook's stylesheets, so none yet.
SHADOW_TOOLS := useradd userdel usermod groupadd groupdel groupmod
$(B)/shadow-root/usr/sbin/useradd: $(B)/dl/shadow-$(SHADOW_VER).tar.xz $(LIBC)
	rm -rf $(B)/shadow-$(SHADOW_VER) $(B)/shadow-build $(B)/shadow-root
	tar -C $(B) -xf $<
	mkdir -p $(B)/shadow-build
	cd $(B)/shadow-build && $(B)/shadow-$(SHADOW_VER)/configure --host=riscv64-linux-musl \
		--build=$(shell cc -dumpmachine) --prefix=/usr --sysconfdir=/etc --disable-shared \
		--disable-nls --disable-logind --disable-subordinate-ids --without-libpam \
		--without-audit --without-selinux --without-acl --without-btrfs --without-tcb \
		--without-nscd --without-sssd --without-libbsd --without-su \
		CC="$(UCCL)" CFLAGS=-O2 AR=llvm-ar$(LLVM_SUFFIX) RANLIB=llvm-ranlib$(LLVM_SUFFIX) >/dev/null
	$(MAKE) -C $(B)/shadow-build -j$(JOBS) >/dev/null
	$(MAKE) -C $(B)/shadow-build install DESTDIR=$(B)/shadow-root >/dev/null

# sudo: its sudoers policy built in (no plugins to load), passwords checked
# against /etc/shadow (no PAM), its log /var/log/sudo.log (no syslog daemon
# here), no mail; into build/sudo-root, owners left to mkcard.sh (the
# builder isn't root), and the card takes sudo, sudoedit and visudo
$(B)/sudo-root/usr/bin/sudo: $(B)/dl/sudo-$(SUDO_VER).tar.gz $(LIBC)
	rm -rf $(B)/sudo-$(SUDO_VER) $(B)/sudo-build $(B)/sudo-root
	tar -C $(B) -xf $<
	mkdir -p $(B)/sudo-build
	cd $(B)/sudo-build && $(B)/sudo-$(SUDO_VER)/configure --host=riscv64-linux-musl \
		--build=$(shell cc -dumpmachine) --prefix=/usr --sysconfdir=/etc --libexecdir=/usr/lib \
		--with-rundir=/run/sudo --with-vardir=/var/lib/sudo --with-logging=file \
		--with-logpath=/var/log/sudo.log --with-secure-path=/usr/sbin:/usr/bin --with-env-editor \
		--without-pam --without-sendmail --disable-nls --enable-zlib=no \
		--enable-static-sudoers --disable-shared-libutil --disable-shared \
		CC="$(UCCL)" CFLAGS=-O2 AR=llvm-ar$(LLVM_SUFFIX) RANLIB=llvm-ranlib$(LLVM_SUFFIX) >/dev/null
	$(MAKE) -C $(B)/sudo-build -j$(JOBS) >/dev/null
	$(MAKE) -C $(B)/sudo-build install DESTDIR=$(B)/sudo-root INSTALL_OWNER= >/dev/null

# bash, the shell people log in to (dash stays /bin/sh, for scripts, as on
# Debian), with GNU's patches, patches/bash; its own readline, on ncurses;
# no NLS; musl's malloc, not bash's. /etc/bash.bashrc read by every
# interactive bash, as Debian's is (SYS_BASHRC). Its configure can't run
# its test programs, so what Buildroot gives for them is given: job
# control, named pipes, sigsetjmp, and printf's %a are all there.
BASH_CONFIGURE := --host=riscv64-linux-musl --build=$(shell cc -dumpmachine) --prefix=/usr \
	--without-bash-malloc --disable-nls --with-curses \
	bash_cv_job_control_missing=present bash_cv_sys_named_pipes=present \
	bash_cv_func_sigsetjmp=present bash_cv_printf_a_format=yes
$(B)/bash-build/bash: $(B)/dl/bash-$(BASH_VER).tar.gz $(wildcard patches/bash/*.patch) $(MR)/usr/lib/libncursesw.so
	rm -rf $(B)/bash-$(BASH_VER) $(B)/bash-build
	tar -C $(B) -xf $<
	for p in $(sort $(wildcard patches/bash/*.patch)); do \
		patch -s -d $(B)/bash-$(BASH_VER) -p0 < $$p || exit 1; done
	mkdir -p $(B)/bash-build
	cd $(B)/bash-build && $(B)/bash-$(BASH_VER)/configure $(BASH_CONFIGURE) CC="$(UCCL)" \
		CFLAGS='-O2 -DSYS_BASHRC=\"/etc/bash.bashrc\"' >/dev/null
	$(MAKE) -C $(B)/bash-build -j$(JOBS) >/dev/null

# zlib, which mandoc links (it reads gzipped manual pages), into the
# sysroot, and build/zlib-root for the card
$(MR)/usr/lib/libz.so: $(B)/dl/zlib-$(ZLIB_VER).tar.gz $(LIBC)
	rm -rf $(B)/zlib-$(ZLIB_VER) $(B)/zlib-root
	tar -C $(B) -xf $<
	cd $(B)/zlib-$(ZLIB_VER) && CC="$(UCCL)" CFLAGS=-O2 AR=llvm-ar$(LLVM_SUFFIX) \
		RANLIB=llvm-ranlib$(LLVM_SUFFIX) ./configure --prefix=/usr >/dev/null
	$(MAKE) -C $(B)/zlib-$(ZLIB_VER) -j$(JOBS) >/dev/null
	$(MAKE) -C $(B)/zlib-$(ZLIB_VER) install DESTDIR=$(B)/zlib-root >/dev/null
	$(MAKE) -C $(B)/zlib-$(ZLIB_VER) install DESTDIR=$(MR) >/dev/null
	touch $@

# mandoc: man, apropos, whatis, makewhatis, soelim and mandoc, which format
# manual pages themselves (no groff, which is C++); into
# build/mandoc-root. Its configure runs its test programs, so mandoc.local
# answers them all, from running them on Skink Max. Its install strips the
# program (by LLVM's strip) before linking its other names to it.
$(B)/mandoc-root/usr/bin/man: $(B)/dl/mandoc-$(MANDOC_VER).tar.gz mandoc.local $(MR)/usr/lib/libz.so
	rm -rf $(B)/mandoc-$(MANDOC_VER) $(B)/mandoc-root
	tar -C $(B) -xf $<
	{ cat mandoc.local; echo 'CC="$(UCCL)"'; echo 'AR=llvm-ar$(LLVM_SUFFIX)'; \
		echo 'INSTALL_PROGRAM="install -m 0555 -s --strip-program=llvm-strip$(LLVM_SUFFIX)"'; } \
		> $(B)/mandoc-$(MANDOC_VER)/configure.local
	cd $(B)/mandoc-$(MANDOC_VER) && ./configure >/dev/null 2>&1
	$(MAKE) -C $(B)/mandoc-$(MANDOC_VER) -j$(JOBS) >/dev/null
	$(MAKE) -C $(B)/mandoc-$(MANDOC_VER) install DESTDIR=$(B)/mandoc-root >/dev/null

# less, the pager (man's too), with musl's POSIX regex; into build/less-root
$(B)/less-root/usr/bin/less: $(B)/dl/less-$(LESS_VER).tar.gz $(MR)/usr/lib/libncursesw.so
	rm -rf $(B)/less-$(LESS_VER) $(B)/less-build $(B)/less-root
	tar -C $(B) -xf $<
	mkdir -p $(B)/less-build
	cd $(B)/less-build && $(B)/less-$(LESS_VER)/configure --host=riscv64-linux-musl \
		--prefix=/usr --sysconfdir=/etc --with-regex=posix CC="$(UCCL)" CFLAGS=-O2 >/dev/null
	$(MAKE) -C $(B)/less-build -j$(JOBS) >/dev/null
	$(MAKE) -C $(B)/less-build install DESTDIR=$(B)/less-root >/dev/null

# nano, on ncurses, found by pkg-config in the sysroot; no libmagic or NLS;
# into build/nano-root
$(B)/nano-root/usr/bin/nano: $(B)/dl/nano-$(NANO_VER).tar.xz $(MR)/usr/lib/libncursesw.so
	rm -rf $(B)/nano-$(NANO_VER) $(B)/nano-build $(B)/nano-root
	tar -C $(B) -xf $<
	mkdir -p $(B)/nano-build
	cd $(B)/nano-build && PKG_CONFIG_LIBDIR=$(MR)/usr/lib/pkgconfig PKG_CONFIG_SYSROOT_DIR=$(MR) \
		$(B)/nano-$(NANO_VER)/configure --host=riscv64-linux-musl --prefix=/usr \
		--sysconfdir=/etc --disable-nls --disable-libmagic --enable-utf8 \
		CC="$(UCCL)" CFLAGS=-O2 >/dev/null
	$(MAKE) -C $(B)/nano-build -j$(JOBS) >/dev/null
	$(MAKE) -C $(B)/nano-build install DESTDIR=$(B)/nano-root >/dev/null

# Vim, with huge features as Debian's vim has it, on ncurses; no GUI, X,
# Wayland, NLS, sound, sodium or mouse daemon, and pkg-config kept to the
# sysroot, so nothing of this machine's is found. Built in its tree, which
# is cleaned first. Its configure can't run its test programs, so the answers it asks
# for are given: musl's toupper, terminfo and getcwd are sound, its
# tgetent returns 0 for an unknown terminal, stat ignores a trailing
# slash's meaning no more than POSIX says, memmove handles overlaps.
VIM_CONFIGURE := --host=riscv64-linux-musl --prefix=/usr --with-features=huge \
	--with-tlib=ncursesw --disable-gui --without-x --without-wayland --disable-nls --disable-gpm \
	--disable-sysmouse --disable-selinux --disable-smack --disable-canberra \
	--disable-libsodium vim_cv_toupper_broken=no vim_cv_terminfo=yes vim_cv_tgetent=zero \
	vim_cv_getcwd_broken=no vim_cv_stat_ignores_slash=no vim_cv_memmove_handles_overlap=yes
$(B)/vim-root/usr/bin/vim: $(B)/vim/.cloned $(MR)/usr/lib/libncursesw.so
	rm -rf $(B)/vim-root
	git -C $(B)/vim clean -fdxq -e .cloned
	git -C $(B)/vim checkout -q -- .
	cd $(B)/vim/src && PKG_CONFIG_LIBDIR=$(MR)/usr/lib/pkgconfig PKG_CONFIG_SYSROOT_DIR=$(MR) \
		./configure $(VIM_CONFIGURE) CC="$(UCCL)" CFLAGS=-O2 >/dev/null
	$(MAKE) -C $(B)/vim/src -j$(JOBS) >/dev/null
	$(MAKE) -C $(B)/vim/src install DESTDIR=$(B)/vim-root STRIP=llvm-strip$(LLVM_SUFFIX) >/dev/null

# ALSA's library, into the sysroot for programs to build with, and into
# build/alsa-lib-root for the card: no Python, and no topology library,
# which is for loading DSP firmware's descriptions
$(MR)/usr/lib/libasound.so: $(B)/dl/alsa-lib-$(ALSA_LIB_VER).tar.bz2 $(LIBC)
	rm -rf $(B)/alsa-lib-$(ALSA_LIB_VER) $(B)/alsa-lib-build $(B)/alsa-lib-root
	tar -C $(B) -xf $<
	mkdir -p $(B)/alsa-lib-build
	cd $(B)/alsa-lib-build && $(B)/alsa-lib-$(ALSA_LIB_VER)/configure --host=riscv64-linux-musl \
		--prefix=/usr --disable-python --disable-topology --disable-static \
		CC="$(UCCL)" CFLAGS=-O2 >/dev/null
	$(MAKE) -C $(B)/alsa-lib-build -j$(JOBS) >/dev/null
	$(MAKE) -C $(B)/alsa-lib-build install DESTDIR=$(B)/alsa-lib-root >/dev/null
	$(MAKE) -C $(B)/alsa-lib-build install DESTDIR=$(MR) >/dev/null
	rm -f $(MR)/usr/lib/libasound.la
	touch $@

# ALSA's utilities (aplay, amixer, alsamixer, aplaymidi, aconnect, alsactl
# and the rest), alsamixer on ncurses; no NLS, no alsaconf (ISA cards'),
# alsabat or NHLT (Intel's ACPI tables); their manual pages are the ones
# in the release, not made again; into build/alsa-utils-root
$(B)/alsa-utils-root/usr/bin/aplay: $(B)/dl/alsa-utils-$(ALSA_UTILS_VER).tar.bz2 \
    $(MR)/usr/lib/libasound.so $(MR)/usr/lib/libncursesw.so
	rm -rf $(B)/alsa-utils-$(ALSA_UTILS_VER) $(B)/alsa-utils-build $(B)/alsa-utils-root
	tar -C $(B) -xf $<
	mkdir -p $(B)/alsa-utils-build
	cd $(B)/alsa-utils-build && PKG_CONFIG_LIBDIR=$(MR)/usr/lib/pkgconfig PKG_CONFIG_SYSROOT_DIR=$(MR) \
		$(B)/alsa-utils-$(ALSA_UTILS_VER)/configure --host=riscv64-linux-musl --prefix=/usr \
		--sysconfdir=/etc --disable-nls --disable-alsaconf --disable-bat --disable-nhlt \
		--disable-xmlto --disable-rst2man --disable-alsatest --with-curses=ncursesw \
		--with-udev-rules-dir=/usr/lib/udev/rules.d CC="$(UCCL)" CFLAGS=-O2 >/dev/null
	$(MAKE) -C $(B)/alsa-utils-build -j$(JOBS) >/dev/null
	$(MAKE) -C $(B)/alsa-utils-build install DESTDIR=$(B)/alsa-utils-root >/dev/null

# ALSA's tools: sbiload, which loads FM instruments into an OPL3's synth
# port, with its instrument files; the others are for other cards'
# hardware, or need GTK or FLTK. Into build/alsa-tools-root
$(B)/alsa-tools-root/usr/bin/sbiload: $(B)/dl/alsa-tools-$(ALSA_TOOLS_VER).tar.bz2 \
    $(MR)/usr/lib/libasound.so
	rm -rf $(B)/alsa-tools-$(ALSA_TOOLS_VER) $(B)/sbiload-build $(B)/alsa-tools-root
	tar -C $(B) -xf $<
	mkdir -p $(B)/sbiload-build
	cd $(B)/sbiload-build && PKG_CONFIG_LIBDIR=$(MR)/usr/lib/pkgconfig PKG_CONFIG_SYSROOT_DIR=$(MR) \
		$(B)/alsa-tools-$(ALSA_TOOLS_VER)/seq/sbiload/configure --host=riscv64-linux-musl \
		--prefix=/usr CC="$(UCCL)" CFLAGS=-O2 >/dev/null
	$(MAKE) -C $(B)/sbiload-build -j$(JOBS) >/dev/null
	$(MAKE) -C $(B)/sbiload-build install DESTDIR=$(B)/alsa-tools-root >/dev/null

# OpenSSL's libraries, libcrypto and libssl, which apk links (signatures,
# and HTTPS); no openssl command, documents or tests. Into the sysroot, and
# build/openssl-root for the card
$(MR)/usr/lib/libcrypto.so: $(B)/dl/openssl-$(OPENSSL_VER).tar.gz $(LIBC)
	rm -rf $(B)/openssl-$(OPENSSL_VER) $(B)/openssl-root
	tar -C $(B) -xf $<
	cd $(B)/openssl-$(OPENSSL_VER) && ./Configure linux64-riscv64 --prefix=/usr --libdir=lib \
		--openssldir=/etc/ssl shared no-apps no-docs no-tests \
		CC="$(UCCL)" AR=llvm-ar$(LLVM_SUFFIX) RANLIB=llvm-ranlib$(LLVM_SUFFIX) >/dev/null
	$(MAKE) -C $(B)/openssl-$(OPENSSL_VER) -j$(JOBS) build_libs >/dev/null
	$(MAKE) -C $(B)/openssl-$(OPENSSL_VER) install_runtime_libs DESTDIR=$(B)/openssl-root >/dev/null
	$(MAKE) -C $(B)/openssl-$(OPENSSL_VER) install_dev DESTDIR=$(MR) >/dev/null
	touch $@

# apk-tools, Alpine's package manager, built twice from the one tree: apk
# for the card, into build/apk-root, and apk for this machine, which makes
# the packages and the repository's index (build/apk-host/src/apk). Its
# library linked in; its help built in, made from its manual pages by its
# Lua script, run by this machine's Lua (below); no zstd, manual pages
# (they need scdoc), Lua or Python bindings, or tests
APK_SRC  := $(B)/apk-tools-v$(APK_VER)
HOST_LUA := $(B)/lua-host/src/lua
APK_OPTS := --buildtype=plain -Ddefault_library=static -Dzstd=disabled -Ddocs=disabled \
	-Dhelp=enabled -Dlua_bin=$(HOST_LUA) -Dlua=disabled -Dpython=disabled -Dtests=disabled
APK_HOST := $(B)/apk-host/src/apk

# Lua for this machine, just the interpreter, for apk's build
$(HOST_LUA): $(B)/dl/lua-$(LUA_VER).tar.gz
	rm -rf $(B)/lua-host
	mkdir -p $(B)/lua-host
	tar -C $(B)/lua-host --strip-components=1 -xf $<
	$(MAKE) -C $(B)/lua-host posix >/dev/null

# Lua for the card: lua and luac, looking for modules under /usr, not
# /usr/local. Its prompt edits lines with libedit, which lua loads itself
# when it starts (its own way: LUA_READLINELIB names the library). Its
# library and headers into the sysroot, for programs that embed it; into
# build/lua-root
$(B)/lua-root/usr/bin/lua: $(B)/dl/lua-$(LUA_VER).tar.gz $(LIBC)
	rm -rf $(B)/lua-$(LUA_VER) $(B)/lua-root
	tar -C $(B) -xf $<
	sed -i 's|^#define LUA_ROOT\t"/usr/local/"$$|#define LUA_ROOT\t"/usr/"|' $(B)/lua-$(LUA_VER)/src/luaconf.h
	grep -q '^#define LUA_ROOT.*"/usr/"$$' $(B)/lua-$(LUA_VER)/src/luaconf.h
	$(MAKE) -C $(B)/lua-$(LUA_VER) linux CC="$(UCCL)" AR="llvm-ar$(LLVM_SUFFIX) rcu" \
		RANLIB=llvm-ranlib$(LLVM_SUFFIX) MYCFLAGS='-DLUA_READLINELIB=\"libedit.so.0\"' >/dev/null
	$(MAKE) -C $(B)/lua-$(LUA_VER) install INSTALL_TOP=$(B)/lua-root/usr >/dev/null
	$(MAKE) -C $(B)/lua-$(LUA_VER) install INSTALL_TOP=$(MR)/usr >/dev/null

$(APK_SRC)/meson.build: $(B)/dl/apk-tools-$(APK_VER).tar.gz
	rm -rf $(APK_SRC)
	tar -C $(B) -xf $<
	touch $@

$(B)/apk-root/usr/bin/apk: $(APK_SRC)/meson.build $(B)/meson-cross.ini $(MR)/usr/lib/libcrypto.so \
    $(MR)/usr/lib/libz.so $(HOST_LUA)
	rm -rf $(B)/apk-build $(B)/apk-root
	meson setup $(B)/apk-build $(APK_SRC) --cross-file $(B)/meson-cross.ini --prefix=/usr \
		--sysconfdir=/etc -Darch=riscv64 $(APK_OPTS) >/dev/null
	ninja -C $(B)/apk-build >/dev/null
	DESTDIR=$(B)/apk-root meson install -C $(B)/apk-build --no-rebuild >/dev/null

$(APK_HOST): $(APK_SRC)/meson.build $(HOST_LUA)
	rm -rf $(B)/apk-host
	meson setup $(B)/apk-host $(APK_SRC) $(APK_OPTS) >/dev/null
	ninja -C $(B)/apk-host src/apk >/dev/null

# htop, from the checkout in $(HTOP) (~/htop by default): its commit,
# cloned into build/htop, so the checkout's own tree is left as it is; on
# ncurses, with what its configure finds in the sysroot; into
# build/htop-root
$(B)/htop-root/usr/bin/htop: $(HTOP)/.git/HEAD $(wildcard $(HTOP)/.git/refs/heads/*) \
    $(MR)/usr/lib/libncursesw.so
	rm -rf $(B)/htop $(B)/htop-root
	git clone -q $(HTOP) $(B)/htop
	cd $(B)/htop && ./autogen.sh >/dev/null 2>&1
	cd $(B)/htop && ./configure --host=riscv64-linux-musl --prefix=/usr CC="$(UCCL)" CFLAGS=-O2 \
		AR=llvm-ar$(LLVM_SUFFIX) RANLIB=llvm-ranlib$(LLVM_SUFFIX) >/dev/null
	$(MAKE) -C $(B)/htop -j$(JOBS) >/dev/null
	$(MAKE) -C $(B)/htop install DESTDIR=$(B)/htop-root >/dev/null

# tcc, the Tiny C Compiler, from the checkout in $(TINYCC)
# (~/projects/tinycc by default): its commit, cloned into build/, so the
# checkout's own tree is left as it is. tcc's Makefile compiles its runtime
# library (lib/) with the tcc it has just built, which here runs only on the
# board, so build/tinycc-host makes a RISC-V tcc that runs on this machine
# for that; c2str, which turns tcc's predefined macros into C at build time,
# is built for this machine for the same reason. On the board, tcc looks for
# headers in its own directory and /usr/include (musl-dev's), libraries in
# /usr/lib, and links with musl's dynamic linker
TINYCC_GIT := $(TINYCC)/.git/HEAD $(wildcard $(TINYCC)/.git/refs/heads/*)
$(B)/tinycc-host/riscv64-tcc: $(TINYCC_GIT)
	rm -rf $(B)/tinycc-host
	git clone -q $(TINYCC) $(B)/tinycc-host
	cd $(B)/tinycc-host && ./configure >/dev/null
	$(MAKE) -C $(B)/tinycc-host riscv64-tcc >/dev/null

$(B)/tinycc-root/usr/bin/tcc: $(TINYCC_GIT) $(B)/tinycc-host/riscv64-tcc $(LIBC)
	rm -rf $(B)/tinycc $(B)/tinycc-root
	git clone -q $(TINYCC) $(B)/tinycc
	cd $(B)/tinycc && ./configure --prefix=/usr --cpu=riscv64 --cc="$(UCCL)" \
		--ar=llvm-ar$(LLVM_SUFFIX) --config-musl --sysincludepaths="{B}/include:/usr/include" \
		--libpaths="{B}:/usr/lib" --crtprefix=/usr/lib --elfinterp=/lib/ld-musl-riscv64.so.1 >/dev/null
	$(MAKE) -C $(B)/tinycc c2str.exe CC=cc >/dev/null
	$(MAKE) -C $(B)/tinycc -j$(JOBS) \
		XTCC="$(B)/tinycc-host/riscv64-tcc -nostdinc -I$(B)/tinycc/include -I$(MR)/usr/include" \
		XAR="$(B)/tinycc-host/riscv64-tcc -ar" >/dev/null
	$(MAKE) -C $(B)/tinycc install DESTDIR=$(B)/tinycc-root >/dev/null

# fastfetch, by CMake, on its own copy of yyjson, with none of the
# libraries it can use for graphics, desktops, image logos and the like
# (FF_OFF), which the board doesn't have; into build/fastfetch-root
FF_OFF := IMAGE_LOGO LUA LIBZFS ZLIB VULKAN WAYLAND XCB_RANDR XRANDR DRM VADRM VAX11 VDPAU \
	GIO DCONF EET DBUS SQLITE3 RPM EGL GLX OPENCL ELF
FF := $(B)/fastfetch-$(FASTFETCH_VER)
$(B)/fastfetch-root/usr/bin/fastfetch: $(B)/dl/fastfetch-$(FASTFETCH_VER).tar.gz $(LIBC)
	rm -rf $(FF) $(B)/fastfetch-build $(B)/fastfetch-root
	tar -C $(B) -xf $<
	cmake -S $(FF) -B $(B)/fastfetch-build -G Ninja -DCMAKE_BUILD_TYPE=Release \
		-DCMAKE_SYSTEM_NAME=Linux -DCMAKE_SYSTEM_PROCESSOR=riscv64 \
		-DCMAKE_C_COMPILER=clang$(LLVM_SUFFIX) -DCMAKE_C_COMPILER_TARGET=$(TRIPLE) \
		-DCMAKE_SYSROOT=$(MR) -DCMAKE_C_FLAGS="$(TARGET) -resource-dir=$(RES) -include stdc-predef.h" \
		-DCMAKE_EXE_LINKER_FLAGS="$(ULDFLAGS)" \
		-DCMAKE_AR=$(shell command -v llvm-ar$(LLVM_SUFFIX)) \
		-DCMAKE_RANLIB=$(shell command -v llvm-ranlib$(LLVM_SUFFIX)) \
		-DCMAKE_INSTALL_PREFIX=/usr -DCMAKE_INSTALL_LIBDIR=lib \
		-DBUILD_FLASHFETCH=OFF -DSET_TWEAK=OFF -DIS_MUSL=ON -DENABLE_LTO=OFF \
		$(addprefix -DENABLE_,$(addsuffix =OFF,$(FF_OFF))) >/dev/null
	ninja -C $(B)/fastfetch-build >/dev/null
	DESTDIR=$(B)/fastfetch-root cmake --install $(B)/fastfetch-build >/dev/null

# ---- Packages ----

# The key packages and the index are signed with, kept out of the tree
# (make apk-key makes it, once); its public half goes in the card's
# /etc/apk/keys, so the card's apk trusts what it signs
APK_KEY ?= $(HOME)/keys/skinkmax-packages.rsa
APK_PUB := root/etc/apk/keys/skinkmax-packages.rsa.pub

apk-key:
	@test ! -e $(APK_KEY) || { echo "$(APK_KEY) is there already" >&2; exit 1; }
	mkdir -p $(dir $(APK_KEY))
	(umask 077 && openssl genrsa -out $(APK_KEY) 4096)
	mkdir -p $(dir $(APK_PUB))
	openssl rsa -in $(APK_KEY) -pubout -out $(APK_PUB)

# The repository: build/repo, its packages and index in riscv64/, as apk
# looks for them
REPO := $(B)/repo/riscv64
PACKAGES :=

# A package from build/pkg/$(1), which build/pkg/$(1).stamp lays out as on
# the card: $(1) its name, $(2) its version, $(3) its release, $(4) what it
# is, $(5) its licence, $(6) where it's from, $(7) the packages it needs
# that its ELF files don't show, $(8) more for mkpkg (its scripts, apk/,
# and their triggers). What it provides and needs besides, its
# shared libraries and theirs, tools/pkgdeps.sh works out from its ELF
# files. Made as root (fakeroot), so its files are root's
PKGDEPS := ../../tools/pkgdeps.sh
define package
$(REPO)/$(1)-$(2)-$(3).apk: $(B)/pkg/$(1).stamp $(APK_HOST) $(PKGDEPS)
	@mkdir -p $(REPO)
	READELF=llvm-readelf$(LLVM_SUFFIX) $(PKGDEPS) $(B)/pkg/$(1) $(2) > $(B)/pkg/$(1).deps
	fakeroot $(APK_HOST) mkpkg --files $(B)/pkg/$(1) --output $$@ --sign-key $(APK_KEY) \
		-I name:$(1) -I version:$(2)-$(3) -I arch:riscv64 -I "description:$(4)" \
		-I "license:$(5)" $(if $(6),-I url:$(6)) -I "provides:$$$$(sed -n 1p $(B)/pkg/$(1).deps)" \
		-I "depends:$$$$(sed -n 2p $(B)/pkg/$(1).deps) $(7)" $(8)
PACKAGES += $(REPO)/$(1)-$(2)-$(3).apk
endef

# ---- The system's packages ----

# The system is these packages, and the card's root filesystem is what apk
# installs from them (root.stamp). Each is laid out in build/pkg as it was
# copied onto the card before: programs stripped, manual pages with them.
# A release (-rN) goes up whenever a package's files change, or the board's
# apk upgrade won't see it.
P := $(B)/pkg

# skinkmax-base: the directories, with /bin, /sbin and /lib links to /usr's,
# /var/run and /var/lock in /run; our files, root/ (rc.init, /etc), but for
# those that are the card's own, put there by root.stamp and never touched
# by an upgrade: /etc/apk's repositories and interactive, and the accounts,
# /etc/passwd, shadow and group (CARD_FILES). The groups the system's
# files need (video, audio, input...) go in /usr/share/skinkmax/group, and
# after an upgrade apk/skinkmax-base.post-upgrade adds those the card
# lacks (with shadow's groupadd). And bootlog and pppfresh.
CARD_FILES := etc/apk/repositories etc/apk/interactive etc/passwd etc/shadow etc/group
ROOT_FILES := $(shell find root -type f)
$(P)/skinkmax-base.stamp: $(ROOT_FILES) $(B)/bootlog $(B)/pppfresh apk/skinkmax-base.post-upgrade
	rm -rf $(P)/skinkmax-base
	mkdir -p $(P)/skinkmax-base
	cd $(P)/skinkmax-base && mkdir -p usr/bin usr/sbin usr/lib dev proc sys tmp run var/lib \
			var/log root home boot mnt && \
		ln -s usr/bin bin && ln -s usr/sbin sbin && ln -s usr/lib lib && \
		ln -s ../run var/run && ln -s ../run/lock var/lock
	cp -R root/. $(P)/skinkmax-base/
	mkdir -p $(P)/skinkmax-base/usr/share/skinkmax
	cp root/etc/group $(P)/skinkmax-base/usr/share/skinkmax/
	rm $(addprefix $(P)/skinkmax-base/,$(CARD_FILES))
	cp $(B)/bootlog $(B)/pppfresh $(P)/skinkmax-base/usr/sbin/
	chmod 700 $(P)/skinkmax-base/root
	touch $@
$(eval $(call package,skinkmax-base,1,r5,Skink Max's directories and settings,GPL-2.0-only,,shadow,\
	--script post-upgrade:apk/skinkmax-base.post-upgrade))

# The boot loader's picture, SKINKMAX.PIC (tools/mkpic.py), from
# art/lizard.png: jimmiet's "lizard" (openclipart.org/detail/178417, public
# domain), art/lizard.svg, as Inkscape draws it 400 pixels wide:
#   inkscape --export-type=png --export-area-drawing --export-width=400 \
#     --export-filename=art/lizard.png art/lizard.svg
$(B)/SKINKMAX.PIC: art/lizard.png ../../tools/mkpic.py
	../../tools/mkpic.py $< $@

# skinkmax-kernel: SKINKMAX.BIN, OpenSBI with the device tree and Linux,
# and SKINKMAX.PIC, in /boot, the card's FAT32 partition, which the boot
# loader loads them from
$(P)/skinkmax-kernel.stamp: $(B)/SKINKMAX.BIN $(B)/SKINKMAX.PIC
	rm -rf $(P)/skinkmax-kernel
	mkdir -p $(P)/skinkmax-kernel/boot
	cp $(B)/SKINKMAX.BIN $(B)/SKINKMAX.PIC $(P)/skinkmax-kernel/boot/
	touch $@
$(eval $(call package,skinkmax-kernel,$(KVER),r5,Linux with OpenSBI and the device tree; the boot picture,GPL-2.0-only AND BSD-2-Clause AND LicenseRef-Public-Domain,https://www.kernel.org))

# musl: the C library and the dynamic linker, a link to it
MUSL_PKGVER = $(shell cat $(MUSL)/VERSION)_git$(shell git -C $(MUSL) log -1 --format=%cd --date=format:%Y%m%d)
$(P)/musl.stamp: $(LIBC)
	rm -rf $(P)/musl
	mkdir -p $(P)/musl/usr/lib
	cp $(LIBC) $(P)/musl/usr/lib/
	cp -P $(MR)/lib/ld-musl-riscv64.so.1 $(P)/musl/usr/lib/
	touch $@
$(eval $(call package,musl,$(MUSL_PKGVER),r0,The C library,MIT,https://musl.libc.org))

# musl-dev: musl's headers, the C start-up files, libc.a for static links,
# and the empty libm.a, libpthread.a and the rest, whose functions are in
# libc, so -lm and the like work: for compiling on the board (tcc), as
# Alpine's musl-dev
MUSL_DEV_LIBS := crt1.o crti.o crtn.o Scrt1.o rcrt1.o libc.a \
	libcrypt.a libdl.a libm.a libpthread.a libresolv.a librt.a libutil.a libxnet.a
$(P)/musl-dev.stamp: $(LIBC)
	rm -rf $(P)/musl-dev
	mkdir -p $(P)/musl-dev/usr/lib
	$(MAKE) -C $(MB) install-headers DESTDIR=$(P)/musl-dev >/dev/null
	cp $(addprefix $(MR)/usr/lib/,$(MUSL_DEV_LIBS)) $(P)/musl-dev/usr/lib/
	touch $@
$(eval $(call package,musl-dev,$(MUSL_PKGVER),r2,The C library's headers and start-up files,MIT,https://musl.libc.org,musl))

$(P)/sinit.stamp: $(B)/sinit/sinit
	rm -rf $(P)/sinit
	mkdir -p $(P)/sinit/usr/sbin
	cp $(B)/sinit/sinit $(P)/sinit/usr/sbin/init
	touch $@
$(eval $(call package,sinit,1.1,r0,suckless's init,MIT,https://git.suckless.org/sinit))

# sbase and ubase, with their manual pages. Where both have a command (dd,
# mknod...), sbase's is the one, and ncurses's clear is, over ubase's: the
# ubase package leaves those out, as the card had them before. sbase's
# install copies by its list, proto, made once with the paths of the time,
# so it's made again
$(P)/sbase.stamp: $(B)/sbase/.built
	rm -rf $(P)/sbase $(B)/sbase/proto
	$(MAKE) -C $(B)/sbase install DESTDIR=$(P)/sbase PREFIX=/usr >/dev/null
	touch $@
$(eval $(call package,sbase,0_git20260525,r0,suckless's Unix tools,MIT,https://git.suckless.org/sbase))

# ubase's su and passwd set-user-ID root, as every system has them: su for
# anyone to become another user with that one's password, passwd for anyone
# to change their own in /etc/shadow
$(P)/ubase.stamp: $(B)/ubase/.built $(P)/sbase.stamp
	rm -rf $(P)/ubase
	$(MAKE) -C $(B)/ubase install DESTDIR=$(P)/ubase PREFIX=/usr >/dev/null
	cd $(P)/sbase && find . ! -type d | while read -r f; do rm -f $(P)/ubase/$$f; done
	rm $(P)/ubase/usr/bin/clear $(P)/ubase/usr/share/man/man1/clear.1
	chmod 4755 $(P)/ubase/usr/bin/su $(P)/ubase/usr/bin/passwd
	touch $@
$(eval $(call package,ubase,0_git20251230,r0,suckless's Linux tools,MIT,https://git.suckless.org/ubase))

# dash, /bin/sh
$(P)/dash.stamp: $(B)/dash-build/src/dash
	rm -rf $(P)/dash
	mkdir -p $(P)/dash/usr/bin
	cp $(B)/dash-build/src/dash $(P)/dash/usr/bin/sh
	touch $@
$(eval $(call package,dash,0.5.13.6,r0,The Debian Almquist shell,BSD-3-Clause AND GPL-2.0-or-later,http://gondor.apana.org.au/~herbert/dash/))

$(P)/bash.stamp: $(B)/bash-build/bash
	rm -rf $(P)/bash
	mkdir -p $(P)/bash/usr/bin $(P)/bash/usr/share/man/man1
	cp $(B)/bash-build/bash $(P)/bash/usr/bin/
	llvm-strip$(LLVM_SUFFIX) $(P)/bash/usr/bin/bash
	cp $(B)/bash-$(BASH_VER)/doc/bash.1 $(P)/bash/usr/share/man/man1/
	touch $@
$(eval $(call package,bash,$(BASH_VER).$(words $(wildcard patches/bash/*.patch)),r0,The GNU Bourne Again shell,GPL-3.0-or-later,https://www.gnu.org/software/bash/))

# ncurses: its libraries, the terminfo database and its programs (clear,
# reset, tput...), but for ncursesw6-config, which is for building
$(P)/ncurses.stamp: $(MR)/usr/lib/libncursesw.so
	rm -rf $(P)/ncurses
	mkdir -p $(P)/ncurses/usr/lib $(P)/ncurses/usr/bin $(P)/ncurses/usr/share
	cd $(B)/ncurses-root/usr && cp -P lib/lib*.so.6* lib/terminfo $(P)/ncurses/usr/lib/ && \
		cp -R share/. $(P)/ncurses/usr/share/ && \
		cp -P $$(ls -d bin/* | grep -v config) $(P)/ncurses/usr/bin/
	cd $(P)/ncurses/usr && llvm-strip$(LLVM_SUFFIX) --strip-unneeded \
		$$(find lib -type f -name 'lib*.so.6.*') && \
		llvm-strip$(LLVM_SUFFIX) $$(find bin -type f)
	touch $@
$(eval $(call package,ncurses,$(NCURSES_VER),r0,The curses and terminfo library,X11,https://invisible-island.net/ncurses/))

$(P)/libedit.stamp: $(MR)/usr/lib/libedit.so
	rm -rf $(P)/libedit
	mkdir -p $(P)/libedit/usr/lib $(P)/libedit/usr/share
	cd $(B)/libedit-root/usr && cp -P lib/libedit.so.* $(P)/libedit/usr/lib/ && \
		cp -R share/. $(P)/libedit/usr/share/
	llvm-strip$(LLVM_SUFFIX) --strip-unneeded $(P)/libedit/usr/lib/libedit.so.0.*
	touch $@
$(eval $(call package,libedit,$(subst -,.,$(LIBEDIT_VER)),r0,The line editor library,BSD-3-Clause,https://thrysoee.dk/editline/))

$(P)/zlib.stamp: $(MR)/usr/lib/libz.so
	rm -rf $(P)/zlib
	mkdir -p $(P)/zlib/usr/lib
	cp -P $(B)/zlib-root/usr/lib/libz.so.* $(P)/zlib/usr/lib/
	llvm-strip$(LLVM_SUFFIX) --strip-unneeded $(P)/zlib/usr/lib/libz.so.$(ZLIB_VER)
	touch $@
$(eval $(call package,zlib,$(ZLIB_VER),r0,The compression library,Zlib,https://zlib.net))

$(P)/openssl.stamp: $(MR)/usr/lib/libcrypto.so
	rm -rf $(P)/openssl
	mkdir -p $(P)/openssl/usr/lib
	cp $(B)/openssl-root/usr/lib/libcrypto.so.3 $(B)/openssl-root/usr/lib/libssl.so.3 $(P)/openssl/usr/lib/
	llvm-strip$(LLVM_SUFFIX) --strip-unneeded $(P)/openssl/usr/lib/libcrypto.so.3 $(P)/openssl/usr/lib/libssl.so.3
	touch $@
$(eval $(call package,openssl,$(OPENSSL_VER),r0,OpenSSL's libraries,Apache-2.0,https://www.openssl.org))

# apk; its trusted key is skinkmax-base's
$(P)/apk-tools.stamp: $(B)/apk-root/usr/bin/apk
	rm -rf $(P)/apk-tools
	mkdir -p $(P)/apk-tools/usr/bin
	cp $(B)/apk-root/usr/bin/apk $(P)/apk-tools/usr/bin/
	llvm-strip$(LLVM_SUFFIX) $(P)/apk-tools/usr/bin/apk
	touch $@
$(eval $(call package,apk-tools,$(APK_VER),r0,Alpine's package manager,GPL-2.0-only,https://gitlab.alpinelinux.org/alpine/apk-tools))

$(P)/iputils.stamp: $(B)/iputils-root/usr/bin/ping
	rm -rf $(P)/iputils
	mkdir -p $(P)/iputils
	cp -R $(B)/iputils-root/usr $(P)/iputils/
	cd $(P)/iputils/usr/bin && llvm-strip$(LLVM_SUFFIX) ping tracepath arping
	touch $@
$(eval $(call package,iputils,$(IPUTILS_VER),r0,ping and tracepath and arping,BSD-3-Clause AND GPL-2.0-or-later,https://github.com/iputils/iputils))

$(P)/iproute2.stamp: $(B)/iproute2-root/sbin/ip
	rm -rf $(P)/iproute2
	mkdir -p $(P)/iproute2/usr/sbin $(P)/iproute2/usr/share
	cp $(B)/iproute2-root/sbin/* $(P)/iproute2/usr/sbin/
	cp -R $(B)/iproute2-root/usr/share/iproute2 $(B)/iproute2-root/usr/share/man $(P)/iproute2/usr/share/
	llvm-strip$(LLVM_SUFFIX) $(P)/iproute2/usr/sbin/ip $(P)/iproute2/usr/sbin/ss
	touch $@
$(eval $(call package,iproute2,$(IPROUTE2_VER),r0,ip and ss,GPL-2.0-or-later,https://wiki.linuxfoundation.org/networking/iproute2))

$(P)/openssh.stamp: $(B)/openssh-root/usr/sbin/sshd
	rm -rf $(P)/openssh
	mkdir -p $(P)/openssh
	cp -R $(B)/openssh-root/. $(P)/openssh/
	cd $(P)/openssh/usr && llvm-strip$(LLVM_SUFFIX) sbin/sshd lib/ssh/* \
		$(addprefix bin/,ssh scp sftp ssh-add ssh-agent ssh-keygen ssh-keyscan)
	touch $@
$(eval $(call package,openssh,$(subst p,_p,$(OPENSSH_VER)),r0,OpenSSH's server and client,SSH-OpenSSH,https://www.openssh.com))

$(P)/shadow.stamp: $(B)/shadow-root/usr/sbin/useradd
	rm -rf $(P)/shadow
	mkdir -p $(P)/shadow/usr/sbin $(P)/shadow/etc
	cd $(B)/shadow-root && cp $(addprefix usr/sbin/,$(SHADOW_TOOLS)) $(P)/shadow/usr/sbin/ && \
		cp etc/login.defs $(P)/shadow/etc/
	llvm-strip$(LLVM_SUFFIX) $(addprefix $(P)/shadow/usr/sbin/,$(SHADOW_TOOLS))
	touch $@
$(eval $(call package,shadow,$(SHADOW_VER),r0,Tools for accounts and groups,BSD-3-Clause,https://github.com/shadow-maint/shadow))

# sudo, set-user-ID root; its stock sudoers, with the line letting the wheel
# group's members run anything (with their own password) turned on
$(P)/sudo.stamp: $(B)/sudo-root/usr/bin/sudo
	rm -rf $(P)/sudo
	mkdir -p $(P)/sudo/usr/bin $(P)/sudo/usr/sbin $(P)/sudo/etc/sudoers.d \
		$(P)/sudo/usr/share/man/man5 $(P)/sudo/usr/share/man/man8
	cd $(B)/sudo-root && cp -P usr/bin/sudo usr/bin/sudoedit $(P)/sudo/usr/bin/ && \
		cp usr/sbin/visudo $(P)/sudo/usr/sbin/ && cp etc/sudo.conf $(P)/sudo/etc/ && \
		cp usr/share/man/man8/sudo.8 usr/share/man/man8/sudoedit.8 usr/share/man/man8/visudo.8 \
			$(P)/sudo/usr/share/man/man8/ && \
		cp usr/share/man/man5/sudoers.5 usr/share/man/man5/sudo.conf.5 \
			usr/share/man/man5/sudoers_timestamp.5 $(P)/sudo/usr/share/man/man5/
	sed 's/^# %wheel ALL=(ALL:ALL) ALL$$/%wheel ALL=(ALL:ALL) ALL/' $(B)/sudo-root/etc/sudoers \
		> $(P)/sudo/etc/sudoers
	grep -qx '%wheel ALL=(ALL:ALL) ALL' $(P)/sudo/etc/sudoers
	llvm-strip$(LLVM_SUFFIX) $(P)/sudo/usr/bin/sudo $(P)/sudo/usr/sbin/visudo
	chmod 4755 $(P)/sudo/usr/bin/sudo
	chmod 440 $(P)/sudo/etc/sudoers
	touch $@
$(eval $(call package,sudo,$(subst p,_p,$(SUDO_VER)),r0,Run commands as another user,ISC,https://www.sudo.ws))

# Vim, and vi its other name, as Debian's alternatives make it
$(P)/vim.stamp: $(B)/vim-root/usr/bin/vim
	rm -rf $(P)/vim
	mkdir -p $(P)/vim/usr/bin $(P)/vim/usr/share/man/man1
	cp -R $(B)/vim-root/usr/bin/. $(P)/vim/usr/bin/
	cp -R $(B)/vim-root/usr/share/vim $(P)/vim/usr/share/
	cp $(B)/vim-root/usr/share/man/man1/*.1 $(P)/vim/usr/share/man/man1/
	ln -sf vim $(P)/vim/usr/bin/vi
	llvm-strip$(LLVM_SUFFIX) $(P)/vim/usr/bin/xxd
	touch $@
$(eval $(call package,vim,9.2.1501,r0,The Vim text editor,Vim,https://www.vim.org))

# nano; its sample.nanorc as /etc/nanorc, as Debian has it, with its line
# loading the syntax colouring for every kind of file turned on
$(P)/nano.stamp: $(B)/nano-root/usr/bin/nano
	rm -rf $(P)/nano
	mkdir -p $(P)/nano/usr/share $(P)/nano/etc
	cp -R $(B)/nano-root/usr/bin $(P)/nano/usr/
	cp -R $(B)/nano-root/usr/share/nano $(B)/nano-root/usr/share/man $(P)/nano/usr/share/
	sed 's|^# include /usr/share/nano/\*\.nanorc$$|include /usr/share/nano/*.nanorc|' \
		$(B)/nano-build/doc/sample.nanorc > $(P)/nano/etc/nanorc
	grep -qx 'include /usr/share/nano/\*\.nanorc' $(P)/nano/etc/nanorc
	llvm-strip$(LLVM_SUFFIX) $(P)/nano/usr/bin/nano
	touch $@
$(eval $(call package,nano,$(NANO_VER),r0,The nano text editor,GPL-3.0-or-later,https://www.nano-editor.org))

$(P)/less.stamp: $(B)/less-root/usr/bin/less
	rm -rf $(P)/less
	mkdir -p $(P)/less/usr
	cp -R $(B)/less-root/usr/bin $(B)/less-root/usr/libexec $(B)/less-root/usr/share $(P)/less/usr/
	llvm-strip$(LLVM_SUFFIX) $(P)/less/usr/bin/less $(P)/less/usr/libexec/lessecho
	touch $@
$(eval $(call package,less,$(LESS_VER),r0,The less pager,GPL-3.0-only OR BSD-2-Clause,https://www.greenwoodsoftware.com/less/))

# mandoc, with apk/mandoc.trigger, which makes apropos and whatis's
# database again whenever any package's manual pages come or go
$(P)/mandoc.stamp: $(B)/mandoc-root/usr/bin/man apk/mandoc.trigger
	rm -rf $(P)/mandoc
	mkdir -p $(P)/mandoc
	cp -a $(B)/mandoc-root/usr $(P)/mandoc/
	touch $@
$(eval $(call package,mandoc,$(MANDOC_VER),r1,man and the manual page formatter,ISC,https://mandoc.bsd.lv,,\
	--trigger '/usr/share/man/man*' --script trigger:apk/mandoc.trigger))

# pppd, with its licences; pppfresh, for the link to the MiSTer, is
# skinkmax-base's
$(P)/ppp.stamp: $(B)/ppp-build/pppd/pppd
	rm -rf $(P)/ppp
	mkdir -p $(P)/ppp/usr/sbin $(P)/ppp/usr/share/man/man8 $(P)/ppp/usr/share/doc/ppp
	cp $(B)/ppp-build/pppd/pppd $(P)/ppp/usr/sbin/
	cp $(B)/ppp/pppd/pppd.8 $(P)/ppp/usr/share/man/man8/
	cp $(B)/ppp/LICENSE.BSD $(B)/ppp/LICENSE.GPL-2 $(P)/ppp/usr/share/doc/ppp/
	touch $@
$(eval $(call package,ppp,2.5.5,r0,The PPP daemon,BSD-3-Clause AND GPL-2.0-or-later,https://ppp.samba.org))

# ALSA's library and its configuration
$(P)/alsa-lib.stamp: $(MR)/usr/lib/libasound.so
	rm -rf $(P)/alsa-lib
	mkdir -p $(P)/alsa-lib/usr/lib $(P)/alsa-lib/usr/share
	cp -P $(B)/alsa-lib-root/usr/lib/libasound.so.* $(P)/alsa-lib/usr/lib/
	cp -R $(B)/alsa-lib-root/usr/share/alsa $(P)/alsa-lib/usr/share/
	llvm-strip$(LLVM_SUFFIX) --strip-unneeded $(P)/alsa-lib/usr/lib/libasound.so.2.*
	touch $@
$(eval $(call package,alsa-lib,$(ALSA_LIB_VER),r0,ALSA's library,LGPL-2.1-or-later,https://www.alsa-project.org))

# sbiload and its instruments
$(P)/alsa-tools.stamp: $(B)/alsa-tools-root/usr/bin/sbiload
	rm -rf $(P)/alsa-tools
	mkdir -p $(P)/alsa-tools
	cp -R $(B)/alsa-tools-root/usr $(P)/alsa-tools/
	llvm-strip$(LLVM_SUFFIX) $(P)/alsa-tools/usr/bin/sbiload
	touch $@
$(eval $(call package,alsa-tools,$(ALSA_TOOLS_VER),r0,sbiload,GPL-2.0-or-later,https://www.alsa-project.org))

# ALSA's utilities, as the card has them: no udev rule (there's no udev),
# the programs stripped
$(P)/alsa-utils.stamp: $(B)/alsa-utils-root/usr/bin/aplay
	rm -rf $(P)/alsa-utils
	mkdir -p $(P)/alsa-utils/usr
	cp -R $(B)/alsa-utils-root/usr/bin $(B)/alsa-utils-root/usr/sbin $(B)/alsa-utils-root/usr/share \
		$(P)/alsa-utils/usr/
	cd $(P)/alsa-utils/usr && llvm-strip$(LLVM_SUFFIX) $$(find bin sbin -type f ! -name '*.sh')
	touch $@
$(eval $(call package,alsa-utils,$(ALSA_UTILS_VER),r1,ALSA's utilities,GPL-2.0-or-later,https://www.alsa-project.org))

# htop, and its manual page
HTOP_PKGVER = $(shell git -C $(HTOP) describe --tags --abbrev=0)_git$(shell git -C $(HTOP) log -1 --format=%cd --date=format:%Y%m%d)
$(P)/htop.stamp: $(B)/htop-root/usr/bin/htop
	rm -rf $(P)/htop
	mkdir -p $(P)/htop/usr/bin $(P)/htop/usr/share/man/man1
	cp $(B)/htop-root/usr/bin/htop $(P)/htop/usr/bin/
	cp $(B)/htop-root/usr/share/man/man1/htop.1 $(P)/htop/usr/share/man/man1/
	llvm-strip$(LLVM_SUFFIX) $(P)/htop/usr/bin/htop
	touch $@
$(eval $(call package,htop,$(HTOP_PKGVER),r0,The interactive process viewer,GPL-2.0-or-later,https://htop.dev))

# tcc: the compiler, its runtime library and headers, and its manual page;
# its version is the checkout's VERSION (0.9.28rc as 0.9.28_rc) and its
# commit's date
TINYCC_PKGVER = $(shell sed 's/rc/_rc/' $(TINYCC)/VERSION)_git$(shell git -C $(TINYCC) log -1 --format=%cd --date=format:%Y%m%d)
$(P)/tcc.stamp: $(B)/tinycc-root/usr/bin/tcc
	rm -rf $(P)/tcc
	mkdir -p $(P)/tcc/usr/bin $(P)/tcc/usr/lib $(P)/tcc/usr/share/man/man1
	cp $< $(P)/tcc/usr/bin/
	cp -R $(B)/tinycc-root/usr/lib/tcc $(P)/tcc/usr/lib/
	cp $(B)/tinycc-root/usr/share/man/man1/tcc.1 $(P)/tcc/usr/share/man/man1/
	llvm-strip$(LLVM_SUFFIX) $(P)/tcc/usr/bin/tcc
	touch $@
$(eval $(call package,tcc,$(TINYCC_PKGVER),r0,The Tiny C Compiler,LGPL-2.1-or-later,https://repo.or.cz/tinycc.git,musl-dev))

# fastfetch, stripped, with its manual page, bash completion, presets and
# licence (not fish's or zsh's completions); and Skink Max's settings for
# it, fastfetch/config.jsonc, in /etc/xdg, where it looks after the user's
# own: fastfetch/skinkmax.txt, the skink, for its logo
$(P)/fastfetch.stamp: $(B)/fastfetch-root/usr/bin/fastfetch fastfetch/config.jsonc fastfetch/skinkmax.txt
	rm -rf $(P)/fastfetch
	mkdir -p $(P)/fastfetch/etc/xdg/fastfetch
	cp -R $(B)/fastfetch-root/usr $(P)/fastfetch/
	rm -r $(P)/fastfetch/usr/share/fish $(P)/fastfetch/usr/share/zsh
	llvm-strip$(LLVM_SUFFIX) $(P)/fastfetch/usr/bin/fastfetch
	cp fastfetch/config.jsonc $(P)/fastfetch/etc/xdg/fastfetch/
	mkdir -p $(P)/fastfetch/usr/share/fastfetch/logos
	cp fastfetch/skinkmax.txt $(P)/fastfetch/usr/share/fastfetch/logos/
	touch $@
$(eval $(call package,fastfetch,$(FASTFETCH_VER),r1,A system information tool,MIT,https://github.com/fastfetch-cli/fastfetch))

# skinkmax: the system, as a package that needs all of the above; apk
# upgrade brings all of them up to date
SYSTEM := skinkmax-base skinkmax-kernel musl sinit sbase ubase dash bash ncurses libedit zlib \
	openssl apk-tools iputils iproute2 openssh shadow sudo vim nano less mandoc ppp \
	alsa-lib alsa-tools alsa-utils htop fastfetch
$(P)/skinkmax.stamp:
	rm -rf $(P)/skinkmax
	mkdir -p $(P)/skinkmax
	touch $@
$(eval $(call package,skinkmax,1,r4,Skink Max's system,GPL-2.0-only,,$(SYSTEM)))

# ---- Packages besides ----

# fbDOOM, Doom on the framebuffer, cut down from Chocolate Doom: on a clean
# checkout of its commit, Chocolate Doom 2.1.0's OPL library, midifile.c
# and mus2mid.c, which it lacks, as released; then patches/fbdoom, which
# put its music on the OPL3, its sound effects through ALSA, its picture
# and keyboard on the framebuffer and a virtual terminal, with no SDL
FBDOOM_CHOCO := opl/opl.c opl/opl.h opl/opl_internal.h opl/opl_queue.c opl/opl_queue.h \
	opl/opl_timer.c opl/opl_timer.h src/midifile.c src/midifile.h src/mus2mid.c src/mus2mid.h

$(B)/fbdoom/.patched: $(B)/fbdoom/.cloned $(B)/chocolate-doom/.cloned $(wildcard patches/fbdoom/*.patch)
	git -C $(B)/fbdoom checkout -q -- .
	git -C $(B)/fbdoom clean -fdxq -e .cloned
	cp $(addprefix $(B)/chocolate-doom/,$(FBDOOM_CHOCO)) $(B)/fbdoom/fbdoom/
	for p in $(sort $(wildcard patches/fbdoom/*.patch)); do \
		git -C $(B)/fbdoom apply $(CURDIR)/$$p || exit 1; done
	touch $@

$(B)/fbdoom/fbdoom/fbdoom: $(B)/fbdoom/.patched $(MR)/usr/lib/libasound.so
	$(MAKE) -C $(B)/fbdoom/fbdoom -j$(JOBS) CC="$(UCC) $(ULDFLAGS) -Qunused-arguments" >/dev/null

# fbdoom, stripped. No game data: it looks for an IWAD in ., DOOMWADDIR,
# DOOMWADPATH, /usr/share/games/doom and /usr/local/share/games/doom
$(B)/pkg/fbdoom.stamp: $(B)/fbdoom/fbdoom/fbdoom
	rm -rf $(B)/pkg/fbdoom
	mkdir -p $(B)/pkg/fbdoom/usr/bin
	cp $(B)/fbdoom/fbdoom/fbdoom $(B)/pkg/fbdoom/usr/bin/
	llvm-strip$(LLVM_SUFFIX) $(B)/pkg/fbdoom/usr/bin/fbdoom
	touch $@
$(eval $(call package,fbdoom,0_git20261021,r3,Doom on the framebuffer with its music on the OPL3,GPL-2.0-or-later,https://github.com/maximevince/fbDOOM))

# Duke Nukem 3D: JFDuke3D, its software renderer, with patches/duke3d's
# Skink Max layer (from czduke's) in place of SDL: the picture on the
# framebuffer, the keyboard from the virtual terminal, the mouse from its
# event device, the sound effects through ALSA, the music on the OPL3 by
# Apogee's own AL_MIDI (from Rise of the Triad's source release) with the
# game's own instruments; the original 1.5 demos, its own attract mode's,
# played (02-demos-v15.patch); the renderer's line loops rewritten for
# RV64 (jfbuild/01-line-loops.patch) and built -O3 with LTO: 22.3 fps
# in a demo against 15.6 before. No game data: the player's own goes in
# ~/duke3d, with the game's configuration, saves and log
$(B)/duke3d/.cloned:
	rm -rf $(B)/duke3d
	git clone -q $(DUKE3D_URL) $(B)/duke3d
	git -C $(B)/duke3d checkout -q $(DUKE3D_COMMIT)
	git -C $(B)/duke3d submodule -q update --init
	touch $@

# patches/duke3d's for JFDuke3D itself, patches/duke3d/<submodule>'s for
# its submodules
DUKE3D_SUBS := jfbuild jfmact jfaudiolib
$(B)/duke3d/.patched: $(B)/duke3d/.cloned $(wildcard patches/duke3d/*.patch patches/duke3d/*/*.patch)
	git -C $(B)/duke3d submodule -q foreach 'git checkout -q -- . && git clean -fdxq'
	git -C $(B)/duke3d checkout -q -- .
	git -C $(B)/duke3d clean -fdxq -e .cloned
	for p in $(sort $(wildcard patches/duke3d/*.patch)); do \
		git -C $(B)/duke3d apply $(CURDIR)/$$p || exit 1; done
	$(foreach d,$(DUKE3D_SUBS),for p in $(sort $(wildcard patches/duke3d/$(d)/*.patch)); do \
		git -C $(B)/duke3d/$(d) apply $(CURDIR)/$$p || exit 1; done;)
	touch $@

$(B)/duke3d/build-skinkmax/duke3d: $(B)/duke3d/.patched $(MR)/usr/lib/libasound.so
	$(MAKE) -C $(B)/duke3d -f skinkmax/Makefile -j$(JOBS) CC="$(UCC)" LDFLAGS="$(ULDFLAGS)" >/dev/null

$(B)/pkg/duke3d.stamp: $(B)/duke3d/build-skinkmax/duke3d
	rm -rf $(B)/pkg/duke3d
	mkdir -p $(B)/pkg/duke3d/usr/bin
	cp $< $(B)/pkg/duke3d/usr/bin/
	llvm-strip$(LLVM_SUFFIX) $(B)/pkg/duke3d/usr/bin/duke3d
	touch $@
$(eval $(call package,duke3d,0_git20260102,r4,Duke Nukem 3D (JFDuke3D) on the framebuffer,GPL-2.0-or-later AND LicenseRef-BUILDLIC,https://github.com/jonof/jfduke3d))

# Lua: lua and luac, stripped, their manual pages, and the empty
# directories its modules go in
$(B)/pkg/lua.stamp: $(B)/lua-root/usr/bin/lua
	rm -rf $(B)/pkg/lua
	mkdir -p $(B)/pkg/lua/usr/share/man/man1 $(B)/pkg/lua/usr/share/lua/$(basename $(LUA_VER)) \
		$(B)/pkg/lua/usr/lib/lua/$(basename $(LUA_VER))
	cp -R $(B)/lua-root/usr/bin $(B)/pkg/lua/usr/
	cp $(B)/lua-root/usr/man/man1/lua.1 $(B)/lua-root/usr/man/man1/luac.1 $(B)/pkg/lua/usr/share/man/man1/
	llvm-strip$(LLVM_SUFFIX) $(B)/pkg/lua/usr/bin/lua $(B)/pkg/lua/usr/bin/luac
	touch $@
$(eval $(call package,lua,$(LUA_VER),r1,The Lua programming language,MIT,https://www.lua.org))

$(REPO)/Packages.adb: $(PACKAGES) $(APK_HOST)
	$(APK_HOST) mkndx --allow-untrusted --output $@ --sign-key $(APK_KEY) $(PACKAGES)

repo: $(REPO)/Packages.adb

# The repository's home, which make publish copies build/repo to (rsync,
# over REPO_SSH): for now the test server, which serves it over HTTP on
# 8090, as the card's /etc/apk/repositories has it
REPO_DEST ?= claude@192.168.12.215:skinkmax-repo/
REPO_SSH  ?= ssh

publish: $(REPO)/Packages.adb
	rsync -a --delete -e "$(REPO_SSH)" $(B)/repo/ $(REPO_DEST)

# pppd's connect program for the link to the MiSTer (pppfresh.c)
$(B)/pppfresh: pppfresh.c $(LIBC)
	$(UCC) -O2 -Wall -Wextra $(ULDFLAGS) -s $< -o $@

$(B)/bootlog: bootlog.c $(LIBC)
	$(UCC) -O2 -Wall $(ULDFLAGS) -s $< -o $@

# The root filesystem: skinkmax, the system, installed by this machine's
# apk as root (fakeroot) from build/repo, checked against root/'s key, as
# the card's apk would install it, but for the packages' scripts, which
# are Skink Max's programs (mandoc's trigger makes its database at the
# card's first install); then the card's own files (CARD_FILES): its
# settings for apk and its accounts, /etc/shadow root's alone.
# /boot's files (SKINKMAX.BIN and .PIC) go to build/boot, for the card's
# FAT32 partition, which is /boot on the card. /dev is devtmpfs, mounted by the
# kernel.
$(B)/root.stamp: $(REPO)/Packages.adb $(addprefix root/,$(CARD_FILES))
	rm -rf $(B)/root $(B)/boot
	fakeroot $(APK_HOST) --root $(B)/root --arch riscv64 --initdb \
		--keys-dir $(CURDIR)/root/etc/apk/keys --repository $(REPO)/Packages.adb --no-scripts \
		add skinkmax >/dev/null
	cd root && cp --parents $(CARD_FILES) $(B)/root/
	chmod 600 $(B)/root/etc/shadow
	mkdir -p $(B)/boot
	mv $(B)/root/boot/SKINKMAX.BIN $(B)/root/boot/SKINKMAX.PIC $(B)/boot/
	touch $@

# ---- The kernel ----

# Our drivers go into the kernel's tree beside its own of their kind, each
# with its Kconfig entry (Kconfig.<driver>): the card's with the MMC hosts,
# the mouse and pads' with the miscellaneous input drivers, the sound's with
# the generic sound drivers, the random number generator's with the others,
# the framebuffer's with the fbdev drivers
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
$(eval $(call driver,skinkmax_opl3,sound/drivers,SND_SKINKMAX_OPL3))
$(eval $(call driver,skinkmax_rng,drivers/char/hw_random,HW_RANDOM_SKINKMAX))
$(eval $(call driver,skinkmax_fb,drivers/video/fbdev,FB_SKINKMAX))

$(KO)/.config: kernel.config $(DRIVERS)
	@mkdir -p $(KO)
	cp kernel.config $(B)/kernel.fragment
	$(KMAKE) KCONFIG_ALLCONFIG=$(B)/kernel.fragment allnoconfig >/dev/null
	@# Every option asked for must have stuck
	@grep '^CONFIG_' $(B)/kernel.fragment | while read -r l; do \
		grep -qxF "$$l" $@ || { echo "kernel config: $$l didn't stick" >&2; rm -f $@; exit 1; }; \
	done
	@# allnoconfig leaves .config alone when nothing in it changed, which
	@# left it older than what it's made from, and made again every time
	touch $@

$(KO)/arch/riscv/boot/Image: $(KO)/.config $(DRIVERS) $(K)/.patched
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
# kernel's. The kernel's come from its source, whatever its .config says,
# so a change of kernel option doesn't make them again, and with them
# everything built on the C library; .config only comes first, as both
# use the kernel's build tree
$(MR)/usr/include/stdio.h: $(MB)/config.mak $(K)/Makefile | $(KO)/.config
	$(MAKE) -C $(MB) install-headers DESTDIR=$(MR) >/dev/null
	$(KMAKE) headers_install INSTALL_HDR_PATH=$(MR)/usr >/dev/null
	@# musl's install copies only headers newer than the sysroot's, which
	@# can leave stdio.h older than .config, and this made again every time
	touch $@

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
		$(B)/card.img $(RTB) $(RES) $(MB) $(MR) $(B)/bootlog $(B)/pppfresh $(B)/meson-cross.ini \
		$(B)/iputils-$(IPUTILS_VER) $(B)/iputils-build $(B)/iputils-root \
		$(B)/iproute2-$(IPROUTE2_VER) $(B)/iproute2-root \
		$(B)/openssh-$(OPENSSH_VER) $(B)/openssh-build $(B)/openssh-root $(B)/dash-build $(B)/ppp-build \
		$(B)/shadow-$(SHADOW_VER) $(B)/shadow-build $(B)/shadow-root \
		$(B)/sudo-$(SUDO_VER) $(B)/sudo-build $(B)/sudo-root $(B)/vim-root \
		$(B)/nano-$(NANO_VER) $(B)/nano-build $(B)/nano-root \
		$(B)/less-$(LESS_VER) $(B)/less-build $(B)/less-root \
		$(B)/bash-$(BASH_VER) $(B)/bash-build \
		$(B)/zlib-$(ZLIB_VER) $(B)/zlib-root $(B)/mandoc-$(MANDOC_VER) $(B)/mandoc-root \
		$(B)/ncurses-$(NCURSES_VER) $(B)/ncurses-build $(B)/ncurses-root \
		$(B)/libedit-$(LIBEDIT_VER) $(B)/libedit-build $(B)/libedit-root \
		$(B)/alsa-lib-$(ALSA_LIB_VER) $(B)/alsa-lib-build $(B)/alsa-lib-root \
		$(B)/alsa-utils-$(ALSA_UTILS_VER) $(B)/alsa-utils-build $(B)/alsa-utils-root \
		$(B)/alsa-tools-$(ALSA_TOOLS_VER) $(B)/sbiload-build $(B)/alsa-tools-root \
		$(B)/openssl-$(OPENSSL_VER) $(B)/openssl-root \
		$(APK_SRC) $(B)/apk-build $(B)/apk-root $(B)/apk-host $(B)/pkg $(B)/repo $(B)/lua-host \
		$(B)/lua-$(LUA_VER) $(B)/lua-root
	rm -rf $(B)/htop $(B)/htop-root
	rm -rf $(B)/tinycc $(B)/tinycc-host $(B)/tinycc-root
	-for d in sinit sbase ubase; do $(MAKE) -C $(B)/$$d clean >/dev/null; done
	rm -f $(B)/sbase/.patched $(B)/sbase/.built $(B)/ubase/.patched $(B)/ubase/.built $(B)/dash/.patched \
		$(B)/fbdoom/.patched $(B)/duke3d/.patched

# ---- The card ----

card: $(B)/card.img

$(B)/card.img: $(B)/root.stamp ../../tools/mkcard.sh
	../../tools/mkcard.sh $@ 256 $(B)/boot 1024 $(B)/root

.PHONY: all card clean musl repo apk-key publish
