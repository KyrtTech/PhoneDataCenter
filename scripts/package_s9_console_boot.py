#!/usr/bin/env python3
"""Replace the kernel in a working S9 BOOT image without flashing anything."""

import argparse
import hashlib
from pathlib import Path
import struct

from package_s9_usb_boot import BOOT_LIMIT, ap_tar, boot_id, split_boot


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", type=Path, required=True)
    parser.add_argument("--kernel", type=Path, required=True)
    parser.add_argument("--dtb", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    original = args.base.read_bytes()
    page, old, tail = split_boot(original)
    if original[576:596] != boot_id(old):
        raise SystemExit("Base BOOT image checksum does not match")
    kernel = args.kernel.read_bytes()
    dtb = args.dtb.read_bytes()
    if kernel[56:60] != b"ARM\x64":
        raise SystemExit("Expected an uncompressed ARM64 kernel Image")
    if kernel == old[0]:
        raise SystemExit("Kernel is unchanged; check the extracted package")
    if dtb != old[3]:
        raise SystemExit("Device tree changed; review it before packaging")
    parts = [kernel, old[1], old[2], dtb]
    header = bytearray(original[:page])
    struct.pack_into("<I", header, 8, len(kernel))
    struct.pack_into("<I", header, 40, len(dtb))
    header[576:608] = boot_id(parts) + bytes(12)
    result = bytearray(header)
    for part in parts:
        result.extend(part)
        result.extend(bytes((-len(part)) % page))
    result.extend(tail)
    if len(result) > BOOT_LIMIT:
        raise SystemExit("Image exceeds the S9 BOOT partition size")
    _, checked, checked_tail = split_boot(result)
    if checked != parts or checked_tail != tail:
        raise SystemExit("Repacked image verification failed")
    args.out.mkdir(parents=True, exist_ok=True)
    targets = [args.out / name for name in (
        "boot-console.img", "AP_starlte_console_BOOT_ONLY.tar",
        "AP_starlte_usb_ROLLBACK_BOOT_ONLY.tar", "SHA256SUMS")]
    if any(path.exists() for path in targets):
        raise SystemExit("Output files already exist; use a new output directory")
    targets[0].write_bytes(result)
    ap_tar(targets[1], result)
    ap_tar(targets[2], original)
    lines = [hashlib.sha256(p.read_bytes()).hexdigest() + "  " + p.name
             for p in targets[:3]]
    targets[3].write_text("\n".join(lines) + "\n")
    print("\n".join(lines))
    print("BOOT bytes:", len(result), "of", BOOT_LIMIT)
    print("Initramfs, device tree, and boot arguments preserved. Nothing flashed.")


if __name__ == "__main__":
    main()
