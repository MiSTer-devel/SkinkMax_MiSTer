#!/bin/sh
# What a package provides and needs, from its ELF files, for apk mkpkg:
#
#   tools/pkgdeps.sh DIR VERSION
#
# DIR is the package's files, laid out as on the card; VERSION its version,
# without the release (-rN). Prints two lines, as Alpine's abuild works
# them out (its scanelf step):
#
#   provides  so:NAME=VERSION for each shared library in DIR: NAME its
#             SONAME, or its file name if it has none (musl's libc.so)
#   depends   so:NAME for each library its programs and libraries need
#             (DT_NEEDED) that DIR doesn't provide itself
#
# Either line may be empty. A shared library is a dynamic ELF file named
# lib*.so*, or one with a SONAME; a position-independent program is a
# dynamic ELF file too, but neither. Reads the files with llvm-readelf
# (READELF, llvm-readelf-19 by default).
set -e
[ $# -eq 2 ] || { echo "usage: $0 DIR VERSION" >&2; exit 1; }
DIR=$1 VER=$2
[ -d "$DIR" ] || { echo "$0: $DIR: no such directory" >&2; exit 1; }
READELF=${READELF:-llvm-readelf-19}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
: > "$TMP/provides"
: > "$TMP/needed"

find "$DIR" -type f | sort | while read -r f; do
	[ "$(head -c 4 "$f" | od -An -c | tr -d ' ')" = '177ELF' ] || continue
	"$READELF" -h -d "$f" > "$TMP/elf"
	soname=$(sed -n 's/.*(SONAME) *Library soname: \[\(.*\)\]$/\1/p' "$TMP/elf")
	sed -n 's/.*(NEEDED) *Shared library: \[\(.*\)\]$/\1/p' "$TMP/elf" >> "$TMP/needed"
	grep -q 'Type: *DYN' "$TMP/elf" || continue
	name=${f##*/}
	if [ -n "$soname" ]; then
		echo "$soname" >> "$TMP/provides"
	else
		case $name in lib*.so*) echo "$name" >> "$TMP/provides" ;; esac
	fi
done

sort -u "$TMP/provides" -o "$TMP/provides"
sort -u "$TMP/needed" -o "$TMP/needed"
sed "s/^/so:/; s/\$/=$VER/" "$TMP/provides" | paste -sd ' ' -
comm -23 "$TMP/needed" "$TMP/provides" | sed 's/^/so:/' | paste -sd ' ' -
