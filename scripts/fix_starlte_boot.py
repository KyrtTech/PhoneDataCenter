"""Patch the local S9 boot image's legacy loop setup; preserve kernel and DTB."""

import gzip
import hashlib
import struct
import sys
from pathlib import Path

BASE = Path(__file__).resolve().parents[1] / "artifacts/starlte"
WIFI_ONLY = "--wifi" in sys.argv[1:]
source = (BASE / "boot.img").read_bytes()
assert source[:8] == b"ANDROID!"
kernel_size, _, ramdisk_size, _, second_size, _, _, page, dt_size, _ = struct.unpack_from(
    "<10I", source, 8
)


def padded(size):
    return (size + page - 1) // page * page


parts = []
offset = page
for size in (kernel_size, ramdisk_size, second_size, dt_size):
    parts.append(source[offset : offset + size])
    offset += padded(size)
tail = source[offset:]


def image_id(images):
    digest = hashlib.sha1()
    for data in images:
        digest.update(data)
        digest.update(struct.pack("<I", len(data)))
    return digest.digest()


assert image_id(parts) == source[576:596], "Original boot image ID did not validate"
archive = gzip.decompress(parts[1])
result = bytearray()
position = 0
changed = []
while archive[position : position + 6] == b"070701":
    header = bytearray(archive[position : position + 110])
    size = int(header[54:62], 16)
    name_length = int(header[94:102], 16)
    name_end = position + 110 + name_length
    name_bytes = archive[position + 110 : name_end]
    name = name_bytes[:-1].decode()
    body_start = (name_end + 3) // 4 * 4
    data = archive[body_start : body_start + size]
    position = (body_start + size + 3) // 4 * 4
    if name == "init_functions.sh":
        text = data.decode()
        old = next(line for line in text.splitlines() if "SUBPARTITION_LOOP=`fdisk" in line)
        # Initramfs has BusyBox fdisk; the rootfs has util-linux fdisk.
        # Their GPT table rows differ, so handle both formats explicitly.
        parser = r'''/^Disk \/dev\/.+:/ { disk=$2; sub(/:$/, "", disk) }
        /^Units:/ { blocksize=$6 }
        /^Logical sector size:/ { blocksize=$4 }
        /^\/dev\// && blocksize > 0 { printf "losetup --show -f --offset %.0f --sizelimit %.0f %s\n", blocksize*$2, blocksize*$4, disk }
        /^[[:space:]]*[0-9]+[[:space:]]/ && blocksize > 0 { printf "losetup --show -f --offset %.0f --sizelimit %.0f %s\n", blocksize*$2, blocksize*($3-$2+1), disk }'''
        new = '\t\t\t\tSUBPARTITION_LOOP="$(fdisk -lu "$partition" | awk \'\n' + parser + '\n\' | sh)"'
        assert text.count(old) == 1, "Expected legacy fdisk parser not found"
        text = text.replace(old, new)
        (BASE / "subpartition-parser.awk").write_text(parser + "\n")
        old_found = 'find_root_partition\n\t\t\t\tif [ -n "$PMOS_ROOT" ]; then\n\t\t\t\t\tbreak'
        new_found = 'find_root_partition\n\t\t\t\tif [ -n "$PMOS_ROOT" ]; then\n\t\t\t\t\t# These are separate offset loops, not a partitioned parent loop.\n\t\t\t\t\tSUBPARTITION_LOOP=""\n\t\t\t\t\tbreak'
        assert text.count(old_found) == 1
        text = text.replace(old_found, new_found)
        # Samsung's CONFIG_USB_CONFIGFS_UEVENT parks function symlinks until
        # android0/functions selects them. Its configuration string is special.
        text = text.replace(
            '\tsetup_usb_network_android\n\tsetup_usb_network_configfs',
            '\t# starlte: use Samsung configfs without first binding legacy RNDIS.\n\tsetup_usb_network_configfs',
        )
        marker = '\tmkdir $CONFIGFS/g1 || echo "  Couldn\'t create $CONFIGFS/g1"'
        assert text.count(marker) == 1
        text = text.replace(marker, marker + '''
    if [ -e /sys/class/android_usb/android0/enable ]; then
        echo 0 > /sys/class/android_usb/android0/enable
        echo "" > "$CONFIGFS/g1/UDC"
    fi''')
        text = text.replace('echo "USB network" > $CONFIGFS/g1/configs/c.1/strings/0x409/configuration',
                            'echo "Conf 1" > $CONFIGFS/g1/configs/c.1/strings/0x409/configuration')
        marker = '\t\tsetup_usb_configfs_udc\n\tfi\n}\n\nsetup_usb_network()'
        assert text.count(marker) == 1
        text = text.replace(marker, '''        if [ -e /sys/class/android_usb/android0/functions ]; then
            echo "${usb_network_function%%.*}" > /sys/class/android_usb/android0/functions
        fi
        setup_usb_configfs_udc
        if [ -e /sys/class/android_usb/android0/enable ]; then
            echo 1 > /sys/class/android_usb/android0/enable
        fi
    fi
}

setup_usb_network()''')
        if WIFI_ONLY:
            start = text.index("setup_usb_network() {")
            end = text.index("\n}\n", start) + 3
            text = text[:start] + '''setup_usb_network() {
    # Keep this old kernel's USB TX path inactive while using Wi-Fi for SSH.
    return 0
}
''' + text[end:]
        data = text.encode()
        changed.append(name)
    elif name == "init_2nd.sh":
        assert data.count(b"\ncheck_keys\n") == 1
        data = data.replace(
            b"\ncheck_keys\n",
            b"\n# Headless server: do not divert boot on held recovery/volume keys.\n",
        )
        changed.append(name)
    elif name == "usr/share/deviceinfo/device-samsung-starlte":
        assert data.count(b'deviceinfo_usb_network_function="ecm.usb0"') == 1
        data = data.replace(
            b'deviceinfo_usb_network_function="ecm.usb0"',
            b'deviceinfo_usb_network_function="ncm.usb0"',
        )
        if WIFI_ONLY:
            data += b'\ndeviceinfo_disable_dhcpd="true"\n'
        changed.append(name)
    if name in ("init_functions.sh", "init_2nd.sh"):
        (BASE / (name + ".fixed")).write_bytes(data)
    header[54:62] = f"{len(data):08x}".encode()
    result.extend(header)
    result.extend(name_bytes)
    result.extend(bytes((-len(result)) % 4))
    result.extend(data)
    result.extend(bytes((-len(result)) % 4))
    if name == "TRAILER!!!":
        break
assert set(changed) == {"init_2nd.sh", "init_functions.sh", "usr/share/deviceinfo/device-samsung-starlte"}, changed
result.extend(bytes((-len(result)) % 512))
parts[1] = gzip.compress(result, mtime=0)
header = bytearray(source[:page])
struct.pack_into("<I", header, 16, len(parts[1]))
header[576:608] = image_id(parts) + bytes(12)
output = bytearray(header)
for part in parts:
    output.extend(part)
    output.extend(bytes(padded(len(part)) - len(part)))
output.extend(tail)
assert len(output) <= 57671680
assert parts[0] == source[page : page + kernel_size]
assert gzip.decompress(parts[1]) == result
target = BASE / ("boot-wifi.img" if WIFI_ONLY else "boot-samsung-usb.img")
target.write_bytes(output)
(BASE / ("initramfs-wifi" if WIFI_ONLY else "initramfs-ncm")).write_bytes(parts[1])
(BASE / ("BOOT-WIFI-SHA256SUMS" if WIFI_ONLY else "BOOT-SAMSUNG-USB-SHA256SUMS")).write_text(
    hashlib.sha256(output).hexdigest() + "  " + target.name + "\n"
)
print("Updated:", ", ".join(changed))
print(target.name, len(output), hashlib.sha256(output).hexdigest())
