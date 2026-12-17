#!/usr/bin/env python3
"""A50 console workaround: disable blanking and submit changed frames."""

import argparse
import fcntl
import hashlib
import mmap
import os
from pathlib import Path
import signal
import struct
import subprocess
import sys
import time

GET_VAR = 0x4600
PUT_VAR = 0x4601
GET_FIX = 0x4602
BLANK = 0x4611
ACTIVATE_FORCE = 128
stopping = False


def stop(_signum, _frame):
    global stopping
    stopping = True


def variable_info(fd):
    var = bytearray(160)
    fcntl.ioctl(fd, GET_VAR, var, True)
    return var


def force_mode(fd):
    var = variable_info(fd)
    # activate is at byte 84; preserve geometry, pixel layout and offsets.
    struct.pack_into("=I", var, 84, ACTIVATE_FORCE)
    fcntl.ioctl(fd, PUT_VAR, var, True)


def framebuffer_size(fd):
    fix = bytearray(80)
    fcntl.ioctl(fd, GET_FIX, fix, True)
    size = struct.unpack_from("=I", fix, 24)[0]
    if not 0 < size <= 128 * 1024 * 1024:
        raise RuntimeError(f"Unexpected framebuffer size: {size}")
    return size


def visible_digest(fd, mem):
    var = variable_info(fd)
    x, y, xv, yv, xo, yo, bpp = struct.unpack_from("=7I", var)
    fix = bytearray(80)
    fcntl.ioctl(fd, GET_FIX, fix, True)
    stride = struct.unpack_from("=I", fix, 48)[0]
    # Hash complete visible rows, including padding. Include mode and offsets.
    start = yo * stride
    end = (yo + y) * stride
    if not (x > 0 and y > 0 and xv >= x and yv >= y
            and xo + x <= xv and yo + y <= yv and 0 <= start < end <= len(mem)):
        raise RuntimeError("Framebuffer geometry exceeds its mapping")
    digest = hashlib.sha256()
    digest.update(var[:32])
    view = memoryview(mem)[start:end]
    try:
        digest.update(view)
    finally:
        view.release()
    return digest.digest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--interval", type=float, default=1.0)
    args = parser.parse_args()
    if not 0.2 <= args.interval <= 60:
        parser.error("--interval must be between 0.2 and 60 seconds")
    if struct.calcsize("P") != 8:
        raise RuntimeError("This workaround requires 64-bit A50 userspace")
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, stop)

    # Wait for the framebuffer and tty without blocking OpenRC boot indefinitely.
    for _ in range(60):
        if stopping:
            return
        if Path("/dev/fb0").exists() and Path("/dev/tty1").exists():
            break
        time.sleep(1)
    else:
        raise RuntimeError("Framebuffer or tty1 did not appear within 60 seconds")

    # Linux console escape sequence: set blank interval to zero minutes.
    with open("/dev/tty1", "wb", buffering=0) as tty:
        tty.write(b"\033[9;0]")

    for vtcon in sorted(Path("/sys/class/vtconsole").glob("vtcon*")):
        if "frame buffer device" in (vtcon / "name").read_text():
            bind = vtcon / "bind"
            if bind.read_text().strip() != "1":
                bind.write_text("1\n")
            break
    else:
        raise RuntimeError("No framebuffer console found; check the kernel config")

    subprocess.run(["chvt", "1"], check=True)
    fd = os.open("/dev/fb0", os.O_RDWR)
    try:
        fcntl.ioctl(fd, BLANK, 0)
        with mmap.mmap(fd, framebuffer_size(fd), access=mmap.ACCESS_READ) as mem:
            previous = visible_digest(fd, mem)
            force_mode(fd)
            print(f"Console ready; changed frames checked every {args.interval:g}s",
                  flush=True)
            failures = 0
            while not stopping:
                time.sleep(args.interval)
                if stopping:
                    break
                try:
                    current = visible_digest(fd, mem)
                    if current != previous:
                        force_mode(fd)
                        # Commit only the digest observed before submission.
                        # Concurrent writes will trigger another submission.
                        previous = current
                    failures = 0
                except (OSError, RuntimeError) as error:
                    failures += 1
                    if failures == 1:
                        print(f"Refresh failed: {error}", file=sys.stderr, flush=True)
                    if failures >= 5:
                        raise RuntimeError("Five consecutive refresh failures") from error
    finally:
        os.close(fd)


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, subprocess.CalledProcessError) as error:
        raise SystemExit(f"pdc-a50-console: {error}")
