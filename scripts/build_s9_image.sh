#!/usr/bin/env bash
# Build the Samsung Galaxy S9 (SM-G960F) r3 image in an Ubuntu VM.
set -euo pipefail
export LC_ALL=C

die() { printf 'build_s9_image: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'HELP'
Usage: scripts/build_s9_image.sh --out DIRECTORY [options]

Options:
  --pmbootstrap FILE  pmbootstrap.py (default: ~/pmbootstrap/pmbootstrap.py).
  --pmaports DIR      Base pmaports checkout (default: the VM's pmbootstrap cache).
  --config FILE       Initialized VM config (default: ~/.config/pmbootstrap_v3.cfg).
  --help              Show this help.

Run as your regular Ubuntu user. pmbootstrap prompts for the image login
password and sudo is used for loop devices backed by build files.
The output directory must be new. A separate .starlte-r3-build.* work
directory is kept beside it for build logs and chroots.
HELP
}

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
pmbootstrap="$HOME/pmbootstrap/pmbootstrap.py"
pmaports="$HOME/.local/var/pmbootstrap/cache_git/pmaports"
config="${XDG_CONFIG_HOME:-$HOME/.config}/pmbootstrap_v3.cfg"
out=
while (( $# )); do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --out|--pmbootstrap|--pmaports|--config)
            (( $# >= 2 )) && [[ -n $2 && $2 != --* ]] || die "$1 requires a path"
            case "$1" in
                --out) out=$2 ;;
                --pmbootstrap) pmbootstrap=$2 ;;
                --pmaports) pmaports=$2 ;;
                --config) config=$2 ;;
            esac
            shift 2 ;;
        *) die "unknown option: $1" ;;
    esac
done
[[ -n $out ]] || die 'supply --out DIRECTORY'
[[ $(uname -s) == Linux && $EUID -ne 0 ]] || die 'run as a regular user inside Ubuntu'
for tool in python3 git sudo tar install losetup sfdisk blkid dd truncate mount umount \
    mountpoint e2fsck resize2fs dumpe2fs img2simg simg2img readelf sha256sum; do
    command -v "$tool" >/dev/null || die "missing Ubuntu tool: $tool"
done
python3 -c 'import tomllib' || die 'Python 3.11 or newer is required'
[[ -f $pmbootstrap && -f $config && -f $pmaports/pmaports.cfg ]] ||
    die 'supply the existing VM pmbootstrap, config, and pmaports paths'
[[ ! -e $out && ! -L $out ]] || die "output already exists: $out"
out=$(realpath -m -- "$out")
overlay="$repo/pmaports/overlays/starlte"
rootfs="$repo/blades/starlte/rootfs"
layout="$repo/build/starlte/layout.json"
lock="$repo/build/versions.lock"
[[ -r $repo/scripts/fix_starlte_boot.py && -r $repo/scripts/provision_s9.sh ]] ||
    die 'missing boot fix or blade provisioner'
mkdir -p -- "$(dirname -- "$out")"
umask 077
stage=$(mktemp -d -- "$(dirname -- "$out")/.starlte-r3-build.XXXXXX")
printf 'Build workspace: %s\n' "$stage"

# Resolve the exact inputs and copy only configuration into the isolated build.
pmaports_head=$(git -C "$pmaports" rev-parse HEAD)
pmbootstrap_head=$(git -C "$(dirname -- "$pmbootstrap")" rev-parse HEAD 2>/dev/null || true)
python3 - "$layout" "$lock" "$config" "$stage" "$pmaports_head" "$pmbootstrap_head" <<'PY'
import configparser
import json
from pathlib import Path
import sys
import tomllib

layout_path, lock_path, config_path, work, pmaports_head, pmbootstrap_head = sys.argv[1:]
work = Path(work)
layout = json.loads(Path(layout_path).read_text())
lock = tomllib.loads(Path(lock_path).read_text())
if layout["target"] != {"device": "samsung-starlte", "model": "SM-G960F"}:
    raise SystemExit("Unexpected image target")
if lock["kernel"]["package_version"] != "4.9.299-r3":
    raise SystemExit("This builder requires the r3 kernel pin")
system = layout["flash_partitions"]["SYSTEM"]
table = system["nested_partition_table"]
boot, root = table["partitions"]
sector = table["logical_sector_bytes"]
if not (
    table["type"] == "gpt"
    and sector == 4096
    and system["capacity_bytes"] == (table["backup_header_lba"] + 1) * sector
    and table["backup_header_lba"] - table["last_usable_lba"] == 5
    and boot["number"] == 1 and root["number"] == 2
    and 6 <= boot["start_lba"] <= boot["end_lba_inclusive"] < root["start_lba"]
    and root["start_lba"] <= root["end_lba_inclusive"] <= table["last_usable_lba"]
    and all(p["offset_bytes"] == p["start_lba"] * sector
            and p["size_bytes"] == p["sector_count"] * sector
            and p["sector_count"] == p["end_lba_inclusive"] - p["start_lba"] + 1
            for p in (boot, root))
    and root["filesystem"]["type"] == "ext4"
    and root["filesystem"]["block_count"] * root["filesystem"]["block_size_bytes"] == root["size_bytes"]
):
    raise SystemExit("Invalid starlte SYSTEM geometry")

for project, pin, actual in (
    ("pmaports", lock["pmaports"]["commit"], pmaports_head),
    ("pmbootstrap", lock["pmbootstrap"]["build_commit"], pmbootstrap_head),
):
    if pin and pin != actual:
        raise SystemExit(f"{project} checkout differs from versions.lock")
    if not pin:
        print(f"{project} is unpinned; using {actual or 'local source'}", file=sys.stderr)
if not lock["package_repositories"]["snapshot"]:
    print("Package repository snapshot is unpinned; using the VM's configured repositories.", file=sys.stderr)

config = configparser.ConfigParser(interpolation=None)
if not config.read(config_path) or not config.has_section("pmbootstrap"):
    raise SystemExit("Expected an initialized pmbootstrap v3 config")
settings = config["pmbootstrap"]
if settings.get("user", "user") != "user":
    raise SystemExit("Configure the VM's image login user as 'user' for this overlay")
settings.update(device="samsung-starlte", ui="console", systemd="never",
                ssh_keys="False", extra_packages="none", ui_extras="False",
                boot_size=str(max(512, settings.getint("boot_size", 512))))
with (work / "pmbootstrap.cfg").open("w") as stream:
    config.write(stream)
(work / "geometry").write_text(" ".join(map(str, (
    sector, system["capacity_bytes"], layout["flash_partitions"]["BOOT"]["capacity_bytes"],
    boot["start_lba"], boot["size_bytes"], root["start_lba"], root["size_bytes"],
    root["filesystem"]["block_size_bytes"], table["last_usable_lba"],
))) + "\n")
PY
read -r sector system_size boot_limit boot_start boot_size root_start root_size root_block last_lba < "$stage/geometry"

git clone --quiet --no-hardlinks --no-checkout -- "$pmaports" "$stage/pmaports"
git -C "$stage/pmaports" checkout --quiet --detach "$pmaports_head"
# The overlay includes only S9 packages. Omit editor swap files.
tar --exclude='*.swp' -C "$overlay" -cf - . | tar -C "$stage/pmaports" -xf -
for package in device-samsung-starlte linux-samsung-starlte postmarketos-initramfs firmware-samsung-crownlte; do
    mapfile -t recipes < <(find "$stage/pmaports" -path "*/$package/APKBUILD")
    (( ${#recipes[@]} == 1 )) || die "expected a single pmaports recipe for $package"
done
pm=(python3 "$pmbootstrap" --config "$stage/pmbootstrap.cfg" --work "$stage/pmbootstrap" --aports "$stage/pmaports")
package_list=$(awk 'NF && $1 !~ /^#/ { if (NF != 1 || $1 !~ /^[a-z0-9][a-z0-9_.+-]*$/) exit 1; printf "%s%s", sep, $1; sep="," }' "$repo/build/starlte/packages.txt")
[[ -n $package_list ]] || die 'empty package list'
sudo -v
"${pm[@]}" build --force linux-samsung-starlte postmarketos-initramfs device-samsung-starlte firmware-samsung-crownlte
"${pm[@]}" install --no-split --no-sparse --filesystem ext4 --sector-size "$sector" \
    --add "$package_list,linux-samsung-starlte=4.9.299-r3,postmarketos-initramfs=3.12.0-r0"
"${pm[@]}" export --no-install "$stage/export"
[[ -s $stage/export/boot.img && -s $stage/export/samsung-starlte.img ]] ||
    die 'pmbootstrap did not export the expected BOOT and SYSTEM files'

old_loop=
new_loop=
mounted=
cleanup() {
    if [[ -n $mounted ]] && mountpoint -q "$mounted"; then sudo umount "$mounted" || true; fi
    if [[ -n $old_loop ]]; then sudo losetup -d "$old_loop" || true; fi
    if [[ -n $new_loop ]]; then sudo losetup -d "$new_loop" || true; fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -p "$stage/scripts" "$stage/artifacts/starlte" "$stage/mount" "$stage/release"
cp -- "$repo/scripts/fix_starlte_boot.py" "$stage/scripts/"
cp -- "$stage/export/boot.img" "$stage/artifacts/starlte/boot.img"
python3 "$stage/scripts/fix_starlte_boot.py" --wifi
fixed="$stage/artifacts/starlte"
cp -- "$fixed/boot-wifi.img" "$stage/release/boot.img"
(( $(stat -c %s "$stage/release/boot.img") <= boot_limit )) || die 'BOOT exceeds its partition'

# Extract both filesystems from the raw pmbootstrap image using its own GPT.
old_loop=$(sudo losetup --find --show --read-only --sector-size "$sector" "$stage/export/samsung-starlte.img")
sudo sfdisk --json "$old_loop" > "$stage/original-gpt.json"
sudo losetup -d "$old_loop"
old_loop=
python3 - "$stage/original-gpt.json" "$stage/export/samsung-starlte.img" "$sector" "$root_size" > "$stage/source-geometry" <<'PY'
import json
from pathlib import Path
import sys
from uuid import UUID

gpt_path, image_path, sector, root_size = sys.argv[1:]
sector, root_size = int(sector), int(root_size)
gpt = json.loads(Path(gpt_path).read_text())["partitiontable"]
boot, root = gpt["partitions"]
if not (
    gpt["label"] == "gpt" and gpt["sectorsize"] == sector
    and boot["start"] >= 6 and boot["size"] > 0 and root["size"] > 0
    and boot["start"] + boot["size"] <= root["start"]
    and (root["start"] + root["size"]) * sector <= Path(image_path).stat().st_size
    and root["size"] * sector <= root_size
):
    raise SystemExit("Unexpected pmbootstrap GPT or root filesystem exceeds the r3 layout")
print(boot["start"], boot["size"], root["start"], root["size"],
      UUID(gpt["id"]), UUID(boot["uuid"]), UUID(root["uuid"]))
PY
read -r src_boot_start src_boot_count src_root_start src_root_count disk_uuid boot_guid root_guid < "$stage/source-geometry"
dd if="$stage/export/samsung-starlte.img" of="$stage/boot.fs" bs="$sector" skip="$src_boot_start" count="$src_boot_count" conv=sparse status=none
dd if="$stage/export/samsung-starlte.img" of="$stage/root.fs" bs="$sector" skip="$src_root_start" count="$src_root_count" conv=sparse status=none
"${pm[@]}" shutdown
[[ $(blkid -p -s TYPE -o value "$stage/boot.fs") =~ ^ext[234]$ &&
   $(blkid -p -s TYPE -o value "$stage/root.fs") == ext4 ]] || die 'unexpected filesystem types'
boot_uuid=$(blkid -p -s UUID -o value "$stage/boot.fs")
root_uuid=$(blkid -p -s UUID -o value "$stage/root.fs")
python3 - "$stage/release/boot.img" "$boot_uuid" "$root_uuid" <<'PY'
from pathlib import Path
import struct
import sys

boot = Path(sys.argv[1]).read_bytes()
kernel_len = struct.unpack_from("<I", boot, 8)[0]
page_len = struct.unpack_from("<I", boot, 36)[0]
if b"#4-postmarketOS" not in boot[page_len:page_len + kernel_len]:
    raise SystemExit("BOOT does not contain the expected r3 kernel")
args = boot[64:576].split(b"\0", 1)[0] + b" " + boot[608:1632].split(b"\0", 1)[0]
for key, uuid in zip(("pmos_boot_uuid", "pmos_root_uuid"), sys.argv[2:]):
    if (key + "=" + uuid).encode() not in args.split():
        raise SystemExit(f"BOOT does not reference the matching {key}")
PY

check_fs() {
    local rc=0
    e2fsck -pf "$1" || rc=$?
    (( rc <= 1 )) || die "filesystem check failed: $1"
}
resize_fs() {
    local image=$1 size=$2
    check_fs "$image"
    if (( $(stat -c %s "$image") < size )); then truncate -s "$size" "$image"; fi
    resize2fs "$image" "$((size / 1024))K"
    truncate -s "$size" "$image"
    check_fs "$image"
}
actual_root_block=$(dumpe2fs -h "$stage/root.fs" 2>/dev/null | awk '/^Block size:/ { print $3 }')
[[ $actual_root_block == "$root_block" ]] || die 'root ext4 block size differs from layout.json'
resize_fs "$stage/boot.fs" "$boot_size"
resize_fs "$stage/root.fs" "$root_size"

# Install the known runtime overlay. Generated secrets and old backup scripts
# are supplied during provisioning or kept outside the image.
sudo mount -o loop "$stage/root.fs" "$stage/mount"
mounted="$stage/mount"
for path in etc/conf.d/docker etc/docker/daemon.json etc/inittab etc/rc.conf; do
    sudo install -D -m 644 "$rootfs/$path" "$mounted/$path"
done
for path in etc/init.d/pdc-usb-network etc/init.d/pdc-wifi etc/init.d/pdc-wifi-dhcp \
    etc/init.d/pdc-wifi-firmware usr/local/bin/pdc-dashboard.sh \
    usr/local/sbin/pdc-dockerd usr/local/sbin/pdc-usb-network; do
    sudo install -D -m 755 "$rootfs/$path" "$mounted/$path"
done
readelf -h "$rootfs/usr/local/bin/fb-refresh" | grep AArch64 >/dev/null || die 'fb-refresh must be ARM64'
sudo install -D -m 755 "$rootfs/usr/local/bin/fb-refresh" "$mounted/usr/local/bin/fb-refresh"
sudo install -D -m 755 "$repo/scripts/provision_s9.sh" "$mounted/usr/local/sbin/provision_s9.sh"
sudo install -m 644 "$fixed/init_functions.sh.fixed" "$mounted/usr/share/initramfs/init_functions.sh"
sudo install -m 755 "$fixed/init_2nd.sh.fixed" "$mounted/usr/share/initramfs/init_2nd.sh"
deviceinfo="$mounted/usr/share/deviceinfo/device-samsung-starlte"
sed 's/deviceinfo_usb_network_function="ecm.usb0"/deviceinfo_usb_network_function="ncm.usb0"/; /^deviceinfo_disable_dhcpd=/d' "$deviceinfo" > "$stage/deviceinfo"
printf '\ndeviceinfo_disable_dhcpd="true"\n' >> "$stage/deviceinfo"
sudo install -m 644 "$stage/deviceinfo" "$deviceinfo"
sudo install -d "$mounted/etc/runlevels/boot" "$mounted/etc/runlevels/default"
for runlevel in boot default; do
    for service in networkmanager wpa_supplicant routewrangler rfkill unudhcpd.usb0 unudhcpd.ncm0 docker; do
        entry="$mounted/etc/runlevels/$runlevel/$service"
        if [[ -L $entry ]]; then sudo unlink "$entry"; fi
    done
done
sudo ln -sfn /etc/init.d/localmount "$mounted/etc/runlevels/boot/localmount"
for service in dropbear pdc-usb-network; do
    [[ -x $mounted/etc/init.d/$service ]] || die "image is missing $service"
    sudo ln -sfn "/etc/init.d/$service" "$mounted/etc/runlevels/default/$service"
done
sudo umount "$mounted"
mounted=
check_fs "$stage/root.fs"

sudo mount -o loop "$stage/boot.fs" "$stage/mount"
mounted="$stage/mount"
sudo install -m 644 "$stage/release/boot.img" "$mounted/boot.img"
sudo install -m 644 "$fixed/initramfs-wifi" "$mounted/initramfs"
sudo umount "$mounted"
mounted=
check_fs "$stage/boot.fs"

# Reassemble SYSTEM at the reference geometry, preserving pmbootstrap's UUIDs.
raw="$stage/system.raw"
truncate -s "$system_size" "$raw"
new_loop=$(sudo losetup --find --show --sector-size "$sector" "$raw")
{
    printf 'label: gpt\nlabel-id: %s\nunit: sectors\nlast-lba: %s\n\n' "$disk_uuid" "$last_lba"
    printf 'start=%s,size=%s,type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B,uuid=%s,name="primary"\n' \
        "$boot_start" "$((boot_size / sector))" "$boot_guid"
    printf 'start=%s,size=%s,type=B921B045-1DF0-41C3-AF44-4C6F280D3FAE,uuid=%s,name="primary"\n' \
        "$root_start" "$((root_size / sector))" "$root_guid"
} | sudo sfdisk --no-reread --no-tell-kernel "$new_loop"
sudo sfdisk --verify "$new_loop"
sudo sfdisk --json "$new_loop" > "$stage/final-gpt.json"
python3 - "$layout" "$stage/final-gpt.json" <<'PY'
import json
from pathlib import Path
import sys

layout = json.loads(Path(sys.argv[1]).read_text())
expected = layout["flash_partitions"]["SYSTEM"]["nested_partition_table"]
actual = json.loads(Path(sys.argv[2]).read_text())["partitiontable"]
if (actual["label"], actual["sectorsize"], actual["lastlba"]) != (
    "gpt", expected["logical_sector_bytes"], expected["last_usable_lba"]
):
    raise SystemExit("Generated SYSTEM GPT header differs from layout.json")
want = [(p["start_lba"], p["sector_count"], p["type_guid"].lower()) for p in expected["partitions"]]
got = [(p["start"], p["size"], p["type"].lower()) for p in actual["partitions"]]
if got != want:
    raise SystemExit("Generated SYSTEM partitions differ from layout.json")
PY
sudo losetup -d "$new_loop"
new_loop=
dd if="$stage/boot.fs" of="$raw" bs="$sector" seek="$boot_start" conv=notrunc,sparse status=none
dd if="$stage/root.fs" of="$raw" bs="$sector" seek="$root_start" conv=notrunc,sparse status=none
[[ $(stat -c %s "$raw") == "$system_size" ]] || die 'wrong expanded SYSTEM size'
img2simg "$raw" "$stage/release/system.img" "$sector"
(( $(stat -c %s "$stage/release/system.img") <= system_size )) || die 'sparse SYSTEM exceeds its partition'
simg2img "$stage/release/system.img" "$stage/roundtrip.raw"
cmp -s "$raw" "$stage/roundtrip.raw" || die 'sparse SYSTEM did not round-trip'
rm -- "$stage/roundtrip.raw" "$raw" "$stage/boot.fs" "$stage/root.fs"

(
    cd -- "$stage/release"
    tar --format=ustar -cf AP_starlte_r3.tar boot.img system.img
    [[ $(tar -tf AP_starlte_r3.tar) == $'boot.img\nsystem.img' ]] || die 'unexpected AP archive members'
    sha256sum boot.img system.img AP_starlte_r3.tar > SHA256SUMS
    printf 'pmbootstrap_commit=%s\npmaports_commit=%s\nboot_uuid=%s\nroot_uuid=%s\n' \
        "${pmbootstrap_head:-unknown}" "$pmaports_head" "$boot_uuid" "$root_uuid" > build-info.txt
)
mv -T --no-clobber -- "$stage/release" "$out"
[[ ! -e $stage/release ]] || die "output appeared during the build: $out"
printf 'Built %s/AP_starlte_r3.tar.\nBuild workspace: %s\n' "$out" "$stage"
