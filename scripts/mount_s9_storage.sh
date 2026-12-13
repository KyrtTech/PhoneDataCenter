#!/bin/sh
# Reuse the existing USERDATA ext4 filesystem; never format it.
set -eu
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH
[ "$(id -u)" = 0 ] || { echo "Run with sudo." >&2; exit 1; }

volume=/mnt/phone-data
storage=/srv/storage
expected_uuid=c40ec274-7c97-4924-abd8-f5ef99f23ffc
offset=255852544
length=56748933120

# Close the earlier read-only inspection mapping, after checking its identity.
loop=$(awk -v target="$volume" '$2 == target { print $1 }' /proc/mounts)
if [ -n "$loop" ]; then
    [ "$(blkid -s UUID -o value "$loop")" = "$expected_uuid" ] || exit 1
    options=$(awk -v target="$volume" '$2 == target { print $4 }' /proc/mounts)
    case ",$options," in
        *,ro,*) umount "$volume"; losetup -d "$loop";;
    esac
fi

mkdir -p "$volume" "$storage"
if ! mountpoint -q "$volume"; then
    mount -t ext4 -o "loop,offset=$offset,sizelimit=$length,noatime" /dev/sda25 "$volume"
fi
loop=$(awk -v target="$volume" '$2 == target { print $1 }' /proc/mounts)
[ "$(blkid -s UUID -o value "$loop")" = "$expected_uuid" ] || exit 1

if [ ! -d "$volume/server-data" ]; then
    mkdir "$volume/server-data"
    chown "$(id -u user):$(id -g user)" "$volume/server-data"
    chmod 755 "$volume/server-data"
fi

if ! mountpoint -q "$storage"; then
    [ -z "$(ls -A "$storage")" ] || {
        echo "$storage is not empty; stopping before hiding existing files." >&2
        exit 1
    }
    mount --bind "$volume/server-data" "$storage"
else
    [ "$(stat -c '%d:%i' "$volume/server-data")" = "$(stat -c '%d:%i' "$storage")" ] || exit 1
fi

[ -e /etc/fstab.before-pdc-storage ] || cp -p /etc/fstab /etc/fstab.before-pdc-storage
add_entry() {
    grep -Fqx "$1" /etc/fstab || printf '%s\n' "$1" >> /etc/fstab
}
if ! grep -Fq '# PDC general-purpose storage' /etc/fstab; then
    # Abort rather than duplicate a pre-existing custom entry for either path.
    if awk '$1 !~ /^#/ && ($2 == "/mnt/phone-data" || $2 == "/srv/storage") { found=1 } END { exit !found }' /etc/fstab; then
        echo "An existing storage fstab entry needs review." >&2
        exit 1
    fi
    printf '\n# PDC general-purpose storage\n' >> /etc/fstab
fi
add_entry "/dev/sda25 $volume ext4 loop,offset=$offset,sizelimit=$length,noatime 0 0"
add_entry "$volume/server-data $storage none bind 0 0"
rc-update add localmount boot
sync
df -h "$storage"
ls -ld "$storage"
echo STORAGE_SETUP_COMPLETE
