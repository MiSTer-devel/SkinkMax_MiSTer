#!/usr/bin/env python3
# Skink Max: measures the serial link from the MiSTer's side. Runs on the
# MiSTer (its own python3) against sw/uarttest on Skink Max, with the OSD's
# UART menu at None so ttyS1 is free:
#
#   python3 uartbench.py [divisor ...]       default 54 27 14 7 6 4 3 2 1
#
# The ARM side's UART runs from 100 MHz, so divisor d is 6,250,000 / d baud;
# the speed is set with termios2's BOTHER (any rate), which Linux turns back
# into the nearest divisor. Both ends start at 54. At each rate it sends
# uarttest "R<d>", switches when uarttest says OK, then has a few seconds of
# random bytes echoed (RTS/CTS on), checking every byte and timing them.
# ttyS1's error counts from /proc/tty/driver/serial are shown before and after.
import fcntl, os, select, struct, sys, termios, time

DEV = "/dev/ttyS1"
BASE = 6_250_000
TCGETS2 = 0x802C542A          # _IOR('T', 0x2A, struct termios2), 44 bytes
TCSETS2 = 0x402C542B          # _IOW('T', 0x2B, struct termios2)
BOTHER, CBAUD, CIBAUD = 0o010000, 0o010017, 0o002003600000
CS8, CREAD, CLOCAL, CRTSCTS = 0o60, 0o200, 0o4000, 0o20000000000
SECONDS = 4


def set_speed(fd, baud):
    t = bytearray(fcntl.ioctl(fd, TCGETS2, bytes(44)))
    iflag, oflag, cflag, lflag = struct.unpack_from("4I", t, 0)
    cflag = (cflag & ~(CBAUD | CIBAUD | 0o60)) | BOTHER | CS8 | CREAD | CLOCAL | CRTSCTS
    struct.pack_into("4I", t, 0, 0, 0, cflag, 0)
    t[17:36] = bytes(19)      # c_cc: VMIN 0, VTIME 0
    struct.pack_into("2I", t, 36, baud, baud)
    fcntl.ioctl(fd, TCSETS2, bytes(t))
    got = struct.unpack_from("2I", fcntl.ioctl(fd, TCGETS2, bytes(44)), 36)
    return got[0]


def read_line(fd, timeout):
    end = time.time() + timeout
    b = b""
    while not b.endswith(b"\n"):
        left = end - time.time()
        if left <= 0 or not select.select([fd], [], [], left)[0]:
            return None
        b += os.read(fd, 1)
    return b.decode("ascii", "replace").strip()


def counts():
    for line in open("/proc/tty/driver/serial"):
        if line.startswith("1:"):
            return " ".join(w for w in line.split() if w.split(":")[0] in ("fe", "pe", "brk", "oe"))
    return ""


def echo(fd, n):
    data = os.urandom(n)
    os.write(fd, b"E%d\n" % n)
    sent = got = 0
    back = bytearray()
    t0 = time.time()
    while got < n:
        w = [fd] if sent < n else []
        r, wr, _ = select.select([fd], w, [], 3)
        if not r and not wr:
            break
        if wr:
            try:
                sent += os.write(fd, data[sent:sent + 4096])
            except BlockingIOError:
                pass
        if r:
            chunk = os.read(fd, 65536)
            back += chunk
            got += len(chunk)
    took = time.time() - t0
    # What came after the n bytes is the start of uarttest's END line
    rest, back = bytes(back[n:]), back[:n]
    wrong = sum(1 for a, b in zip(data, back) if a != b) + n - len(back)
    end = rest.decode("ascii", "replace").strip()
    if not rest.endswith(b"\n"):
        end = (end + (read_line(fd, 2) or "")).strip()
    return took, len(back), wrong, end


def main():
    divs = [int(a) for a in sys.argv[1:]] or [54, 27, 14, 7, 6, 4, 3, 2, 1]
    fd = os.open(DEV, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
    speed = set_speed(fd, round(BASE / 54))
    termios.tcflush(fd, termios.TCIOFLUSH)
    print("ttyS1 at %d baud; errors so far: %s" % (speed, counts()))
    print("%8s %10s %9s %9s %7s %9s  %s" % ("divisor", "baud", "bytes", "KB/s", "of line", "wrong", "uarttest"))
    for d in divs:
        os.write(fd, b"R%d\n" % d)
        ok = read_line(fd, 3)
        if ok != "OK %d" % d:
            print("%8d  no answer to R%d (%r); stopping" % (d, d, ok))
            break
        time.sleep(0.05)
        speed = set_speed(fd, round(BASE / d))
        termios.tcflush(fd, termios.TCIOFLUSH)
        n = max(4096, int(speed / 10 * SECONDS))
        took, got, wrong, end = echo(fd, n)
        rate = got / took / 1000 if took else 0
        print("%8d %10d %9d %9.1f %6.1f%% %9d  %s" % (
            d, speed, got, rate, 100 * rate * 1000 / (speed / 10), wrong, end))
    os.write(fd, b"R54\n")
    read_line(fd, 3)
    print("errors after: %s" % counts())


if __name__ == "__main__":
    main()
