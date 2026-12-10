#!/bin/sh
# Builds an image of a Skink Max card, without root or loop mounts:
#
#   tools/mkcard.sh OUT.img FAT_MiB BOOT_DIR [ROOT_MiB ROOT_DIR]
#
#   partition 1  FAT32 "SKINKMAX", from 1 MiB: BOOT_DIR's files, which
#                are the card's /boot: SKINKMAX.BIN (OpenSBI, the device
#                tree and the kernel), which the boot loader loads, and its
#                picture, SKINKMAX.PIC; and room for files to and from
#                other computers
#   partition 2  ext4, the root filesystem, ROOT_DIR's contents, all owned
#                by root, if ROOT_MiB is given
#
# Each filesystem is made in a file of its own (mkfs.fat and mtools; mke2fs
# -d), and dd puts them into the image at their partitions' places.
set -e
[ $# -eq 3 ] || [ $# -eq 5 ] || { echo "usage: $0 OUT.img FAT_MiB BOOT_DIR [ROOT_MiB ROOT_DIR]" >&2; exit 1; }
OUT=$1 FAT=$2 BOOT=$3 ROOT=${4:-0} DIR=$5
PATH=$PATH:/sbin:/usr/sbin
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

TOTAL=$((1 + FAT + ROOT))
rm -f "$OUT"
truncate -s "${TOTAL}M" "$OUT"
if [ "$ROOT" -gt 0 ]; then
	printf 'label: dos\n1MiB %dMiB c\n%dMiB + 83\n' "$FAT" $((1 + FAT)) | sfdisk -q "$OUT"
else
	printf 'label: dos\n1MiB %dMiB c\n' "$FAT" | sfdisk -q "$OUT"
fi

truncate -s "${FAT}M" "$TMP/fat"
# 512-byte clusters, so even a small partition has enough to be FAT32
mkfs.fat -F 32 -s 1 -n SKINKMAX "$TMP/fat" >/dev/null
for f in "$BOOT"/*; do
	MTOOLS_SKIP_CHECK=1 mcopy -i "$TMP/fat" "$f" ::
done
dd if="$TMP/fat" of="$OUT" bs=1M seek=1 conv=notrunc status=none

if [ "$ROOT" -gt 0 ]; then
	truncate -s "${ROOT}M" "$TMP/root"
	mke2fs -q -t ext4 -L skinkmax-root -E root_owner=0:0 -d "$DIR" "$TMP/root"
	# mke2fs -d keeps the files' owners, here the builder's; everything on
	# the card belongs to root
	(cd "$DIR" && find . -mindepth 1) | sed 's|^\.||' | while read -r f; do
		printf 'sif "%s" uid 0\nsif "%s" gid 0\n' "$f" "$f"
	done > "$TMP/owners"
	debugfs -w -f "$TMP/owners" "$TMP/root" >/dev/null 2>&1
	dd if="$TMP/root" of="$OUT" bs=1M seek=$((1 + FAT)) conv=notrunc status=none
fi
