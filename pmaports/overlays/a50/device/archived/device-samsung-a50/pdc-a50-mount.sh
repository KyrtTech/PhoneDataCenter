#!/bin/sh
# Sourced by the initramfs wrapper; the normal /init calls this function.

mount_subpartitions() {
	# PDC_A50_OFFSET_LOOPS_V1: this 4.14 kernel ignores loop sector size.
	# Read GPT on the physical 4096-byte-sector device and map each slice.
	[ -n "$PMOS_ROOT" ] && [ -n "$PMOS_BOOT" ] && return 0
	local disk=/dev/sda32 sector=4096 plan=/tmp/pdc-a50-parts
	local offset length loop ident loops="" tries=0
	[ "$deviceinfo_codename" = "samsung-a50" ] || return 1
	while [ ! -b "$disk" ] && [ "$tries" -lt 20 ]; do
		sleep 1
		tries=$((tries + 1))
	done
	[ -b "$disk" ] || { echo "A50 USERDATA not found"; return 1; }
	[ "$(cat /sys/class/block/sda/queue/logical_block_size)" = "$sector" ] || {
		echo "A50 storage sector size differs; refusing offset mapping"
		return 1
	}
	modprobe loop 2>/dev/null || true
	# BusyBox GPT rows begin with a partition number; util-linux rows
	# begin with a device name. Avoid interpreting the protective MBR.
	fdisk -l "$disk" 2>/dev/null | awk -v sector="$sector" -v disk="$disk" '
		$1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ {
			printf "%.0f %.0f\n", $2 * sector, ($3 - $2 + 1) * sector
		}
		index($1, disk) == 1 {
			n = ($2 == "*" ? 3 : 2)
			if ($n ~ /^[0-9]+$/ && $(n+2) ~ /^[0-9]+$/ && $NF != "GPT")
				printf "%.0f %.0f\n", $n * sector, $(n+2) * sector
		}' > "$plan"
	[ "$(wc -l < "$plan")" -eq 2 ] || {
		echo "A50 USERDATA does not contain the expected two partitions"
		rm -f "$plan"
		return 1
	}
	while read -r offset length; do
		[ "$length" -gt 0 ] || continue
		loop="$(losetup --show -f --offset "$offset" --sizelimit "$length" "$disk")" || continue
		# Loop names can be reused: disable blkid's persistent cache.
		ident="$(blkid -c /dev/null "$loop" 2>/dev/null)"
		case "$ident" in
			*' LABEL="pmOS_boot"'*)
				PMOS_BOOT="$loop"
				loops="$loops $loop"
				;;
			*' LABEL="pmOS_root"'*)
				PMOS_ROOT="$loop"
				loops="$loops $loop"
				;;
			*) losetup -d "$loop" ;;
		esac
	done < "$plan"
	rm -f "$plan"
	if [ -n "$PMOS_ROOT" ] && [ -n "$PMOS_BOOT" ]; then
		export PMOS_ROOT PMOS_BOOT
		# These are independent slices, not a removable parent loop.
		SUBPARTITION_DEV="$disk"
		SUBPARTITION_LOOP=""
		echo "A50 offset mapping: boot=$PMOS_BOOT root=$PMOS_ROOT"
		return 0
	fi
	for loop in $loops; do losetup -d "$loop"; done
	PMOS_ROOT=""
	PMOS_BOOT=""
	echo "A50 offset mapping failed to identify both Linux filesystems"
	return 1
}
