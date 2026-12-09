#!/bin/sh
# Copies the random number generator's test dumps (sw/rngtest, on the board)
# from a running MiSTer, as the test's log says where they are.
#   tools/rngdump.sh root@mister DIR
# Writes, in DIR:
#   raw.bin       the raw words, 64-bit little-endian, as read
#   samples.bin   the same samples one to a byte (0 or 1), oldest first,
#                 for NIST's SP 800-90B tool: ea_non_iid samples.bin 1
#   words.bin     the folded words, 64-bit little-endian
# The CPU's RAM at 0x80000000 is the FPGA's DDR3 window at 0x30000000, which
# the ARM side reaches through /dev/mem, as tools/readlog.sh does.
set -e
: "${2:?usage: tools/rngdump.sh user@mister DIR}"
mkdir -p "$2"
ssh "$1" python3 - > "$2/dump.tmp" <<'EOF'
import mmap, os, re, sys
f = os.open("/dev/mem", os.O_RDONLY | os.O_SYNC)
log = mmap.mmap(f, 65536, mmap.MAP_SHARED, mmap.PROT_READ, offset=0x3FFF0000)
n = min(int.from_bytes(log[:8], "little"), 65536 - 8)
m = re.search(rb"dump: raw ([0-9a-f]+) words ([0-9a-f]+) count (\d+)", log[8:8 + n])
if not m:
    sys.exit("no dump in the log")
count = int(m.group(3))
out = sys.stdout.buffer
for a in (int(m.group(1), 16), int(m.group(2), 16)):
    phys = a - 0x80000000 + 0x30000000
    base = phys & ~0xFFF
    size = phys - base + count * 8
    mm = mmap.mmap(f, size, mmap.MAP_SHARED, mmap.PROT_READ, offset=base)
    out.write(mm[phys - base:])
EOF
python3 - "$2" <<'EOF'
import sys
d = sys.argv[1]
data = open(f"{d}/dump.tmp", "rb").read()
half = len(data) // 2
raw, words = data[:half], data[half:]
open(f"{d}/raw.bin", "wb").write(raw)
open(f"{d}/words.bin", "wb").write(words)
# Each raw word: bit 63 the oldest sample, bit 0 the newest
samples = bytearray()
for i in range(0, len(raw), 8):
    w = int.from_bytes(raw[i:i + 8], "little")
    samples += bytes((w >> b) & 1 for b in range(63, -1, -1))
open(f"{d}/samples.bin", "wb").write(samples)
print(f"{len(raw) // 8} raw words ({len(samples)} samples), {len(words) // 8} words")
EOF
rm "$2/dump.tmp"
