#!/bin/sh
# Sourced after init_functions_2nd.sh, before the normal resize_root_partition
# call. No partition changes happen when this file is merely sourced.

# Output: root-start root-length boot-start boot-length disk-length, all bytes.
# Read the inner GPT directly through USERDATA's native 4096-byte sectors.
pdc_a50_gpt_plan() {
    parted -m -s "$1" unit B print | awk -F: -v disk="$1" '
        function bytes(s) { sub(/B$/, "", s); return s ~ /^[0-9]+$/ ? s + 0 : -1 }
        $1 == disk {
            total = bytes($2)
            if ($4 != "4096" || $6 != "gpt") bad = 1
            header++
        }
        $1 ~ /^[0-9]+$/ {
            count++
            if ($1 != "1" && $1 != "2") bad = 1
            start[$1] = bytes($2); end[$1] = bytes($3); size[$1] = bytes($4)
            if (start[$1] < 0 || size[$1] <= 0 || end[$1] - start[$1] + 1 != size[$1]) bad = 1
        }
        END {
            if (bad || header != 1 || count != 2 || total <= 0 ||
                start[1] < 24576 || end[1] >= start[2] || end[2] >= total ||
                start[1] % 4096 || start[2] % 4096 || size[1] % 4096 || size[2] % 4096)
                exit 1
            printf "%.0f %.0f %.0f %.0f %.0f\n", start[2], size[2], start[1], size[1], total
        }'
}

resize_root_partition() {
    # This file is installed only by device-samsung-a50.
    local disk=/dev/sda32 root_loop root_name boot_name before after
    local root_start root_size boot_start boot_size total old_size status=0
    [ "$deviceinfo_codename" = samsung-a50 ] || return 0
    [ "$SUBPARTITION_DEV" = "$disk" ] || {
        echo "A50 grow-root: unexpected backing device; skipping"
        return 0
    }
    [ "$(cat /sys/class/block/sda/queue/logical_block_size)" = 4096 ] || return 0
    for tool in parted losetup blkid; do
        command -v "$tool" >/dev/null || {
            echo "A50 grow-root: missing $tool; skipping"
            return 0
        }
    done
    root_loop="$PMOS_ROOT"
    root_name="${PMOS_ROOT##*/}"
    boot_name="${PMOS_BOOT##*/}"
    case "$root_name:$boot_name" in loop[0-9]*:loop[0-9]*) ;; *) return 0 ;; esac
    # Do not change a mounted root filesystem or an unrelated loop mapping.
    if awk -v root="$root_loop" '$1 == root { found=1 } END { exit !found }' /proc/mounts; then
        echo "A50 grow-root: root is already mounted; skipping"
        return 0
    fi
    [ "$(cat "/sys/class/block/$root_name/loop/backing_file")" = "$disk" ] || return 0
    [ "$(cat "/sys/class/block/$boot_name/loop/backing_file")" = "$disk" ] || return 0
    case "$(blkid -c /dev/null "$root_loop" 2>/dev/null)" in
        *'LABEL="pmOS_root"'*'TYPE="ext4"'*) ;; *) return 0 ;;
    esac
    case "$(blkid -c /dev/null "$PMOS_BOOT" 2>/dev/null)" in
        *'LABEL="pmOS_boot"'*) ;; *) return 0 ;;
    esac
    before="$(pdc_a50_gpt_plan "$disk")" || {
        echo "A50 grow-root: GPT is not the expected two-partition layout; skipping"
        return 0
    }
    set -- $before
    root_start="$1"; root_size="$2"; boot_start="$3"; boot_size="$4"; total="$5"
    [ "$(cat "/sys/class/block/$root_name/loop/offset")" = "$root_start" ] || return 0
    [ "$(cat "/sys/class/block/$root_name/loop/sizelimit")" = "$root_size" ] || return 0
    [ "$(cat "/sys/class/block/$boot_name/loop/offset")" = "$boot_start" ] || return 0
    [ "$(cat "/sys/class/block/$boot_name/loop/sizelimit")" = "$boot_size" ] || return 0
    # Leave GPT backup/alignment overhead; already-expanded devices do no writes.
    [ $((total - root_start - root_size)) -gt 1048576 ] || {
        echo "A50 grow-root: inner root partition already fills USERDATA"
        return 0
    }
    old_size="$root_size"
    echo "A50 grow-root: expanding inner partition 2 of $disk (not the Samsung disk GPT)"
    # --fix relocates the inner backup GPT to the real end of USERDATA.
    # A kernel partition-reread warning can happen on a nested partition. Read
    # back the on-disk GPT below rather than relying solely on that exit code.
    parted -f -s "$disk" resizepart 2 100% || status=$?
    after="$(pdc_a50_gpt_plan "$disk")" || {
        echo "A50 grow-root: cannot verify GPT after resize; stopping"
        fail_halt_boot
        return 1
    }
    set -- $after
    if [ "$1" != "$root_start" ] || [ "$3" != "$boot_start" ] ||
       [ "$4" != "$boot_size" ] || [ "$5" != "$total" ] || [ "$2" -lt "$old_size" ]; then
        echo "A50 grow-root: unexpected layout change; stopping"
        fail_halt_boot
        return 1
    fi
    root_size="$2"
    if [ "$root_size" = "$old_size" ]; then
        echo "A50 grow-root: partition unchanged (parted exit $status); keeping existing root"
        return 0
    fi
    # Root is still unmounted. Create a fresh slice so its size is not capped
    # by the original image, then let the upstream fsck/resize2fs calls run.
    if ! losetup -d "$root_loop"; then
        echo "A50 grow-root: could not detach old root slice; retry on next boot"
        return 0
    fi
    if ! losetup --offset "$root_start" --sizelimit "$root_size" "$root_loop" "$disk"; then
        echo "A50 grow-root: new root mapping failed; restoring original slice"
        if ! losetup --offset "$root_start" --sizelimit "$old_size" "$root_loop" "$disk"; then
            fail_halt_boot
            return 1
        fi
        return 0
    fi
    echo "A50 grow-root: $root_loop now maps $root_size bytes; upstream ext4 growth follows"
}
