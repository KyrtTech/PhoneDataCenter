#!/bin/sh
# Run as root on a booted starlte image with the PDC rootfs overlay installed.
set -eu
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

usage() {
    cat <<'EOF'
Usage: provision_s9.sh --hostname NAME [options]

  --wifi-config FILE   Install a private wpa_supplicant profile for wlan0.
  --ssh-key FILE       Add one SSH public key to the login account.
  --login-user USER    SSH login account (default: user).
  --usb-prefix A.B.C   USB /24 prefix (default: 172.16.42).
                       The S9 uses .1 and offers .2 to the host.
  --usb-kernel-build ID
                       First word of uname -v for the verified USB-patched
                       kernel (default: #4-postmarketOS).
  --fresh-install      ERASE USERDATA, create ext4, mount it at /srv/storage,
                       and enable Docker. A previously configured UUID is reused.
  --enable-docker      Mount existing configured storage and enable Docker.
  -h, --help           Show this help.

The image must already contain the PDC Wi-Fi and USB services and the current
s9_usb_network.sh helper. Run from a local console or keep alternate access.
Network changes take effect on reboot. Docker starts after storage verification.
EOF
}

die() {
    printf 'provision_s9: %s\n' "$*" >&2
    exit 1
}

blade_name=
wifi_config=
ssh_key=
login_user=user
usb_prefix=172.16.42
usb_kernel_build='#4-postmarketOS'
enable_docker=no
fresh_install=no

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --fresh-install) fresh_install=yes; enable_docker=yes; shift; continue ;;
        --enable-docker) enable_docker=yes; shift; continue ;;
        --hostname|--wifi-config|--ssh-key|--login-user|--usb-prefix|--usb-kernel-build)
            [ "$#" -ge 2 ] && [ -n "$2" ] || die "$1 requires a value"
            case "$1" in
                --hostname) blade_name=$2 ;;
                --wifi-config) wifi_config=$2 ;;
                --ssh-key) ssh_key=$2 ;;
                --login-user) login_user=$2 ;;
                --usb-prefix) usb_prefix=$2 ;;
                --usb-kernel-build) usb_kernel_build=$2 ;;
            esac
            shift 2
            ;;
        *) die "Unknown option: $1" ;;
    esac
done

printf '%s\n' "$blade_name" | awk '
    NR != 1 || length > 63 || !/^[a-z0-9][a-z0-9-]*$/ || /-$/ { bad = 1 }
    END { exit bad }
' || die 'Supply a valid lowercase hostname with --hostname'

printf '%s\n' "$usb_prefix" | awk -F. '
    NR != 1 || NF != 3 { bad = 1 }
    {
        for (i = 1; i <= NF; i++)
            if ($i !~ /^(0|[1-9][0-9]*)$/ || $i > 255) bad = 1
        if (!($1 == 10 || ($1 == 172 && $2 >= 16 && $2 <= 31) ||
              ($1 == 192 && $2 == 168))) bad = 1
    }
    END { exit bad }
' || die 'Use a private /24 prefix, for example 172.16.43'

printf '%s\n' "$usb_kernel_build" | awk '
    NR != 1 || !/^#[0-9]+-postmarketOS$/ { bad = 1 }
    END { exit bad }
' || die 'Use a kernel build ID such as #4-postmarketOS'

[ "$(id -u)" = 0 ] || die 'Run with sudo on the S9'
umask 077
exec 9>/run/provision-s9.lock
flock -n 9 || die 'Another provisioning run is in progress'
for info in /etc/deviceinfo /usr/share/deviceinfo/device-samsung-starlte; do
    if [ -r "$info" ] && grep -qx 'deviceinfo_codename="samsung-starlte"' "$info"; then
        break
    fi
done
[ -r "$info" ] && grep -qx 'deviceinfo_codename="samsung-starlte"' "$info" ||
    die 'This image does not identify itself as samsung-starlte'
[ "$(uname -v | cut -d ' ' -f 1)" = "$usb_kernel_build" ] ||
    die 'Running kernel differs from --usb-kernel-build. Verify it contains the USB patch first.'

usb_helper=/usr/local/sbin/pdc-usb-network
[ -x "$usb_helper" ] && grep -Fq 'PDC_USB_KERNEL_BUILD' "$usb_helper" ||
    die 'Install the current pdc-usb-network helper from the image overlay'

for service in localmount pdc-wifi-firmware pdc-wifi pdc-wifi-dhcp pdc-usb-network dropbear; do
    [ -x "/etc/init.d/$service" ] || die "Missing OpenRC service: $service"
done

if [ -n "$wifi_config" ]; then
    [ -f "$wifi_config" ] && [ -s "$wifi_config" ] || die 'Wi-Fi profile must be a nonempty file'
fi

if [ -n "$ssh_key" ]; then
    case "$login_user" in ''|-*|*[!a-zA-Z0-9_-]*) die 'Invalid login account name' ;; esac
    [ "$(id -u "$login_user")" -gt 0 ] || die 'Choose an existing non-root login account'
    [ -f "$ssh_key" ] && awk '
        NR != 1 || NF < 2 ||
        $1 !~ /^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521))$/ ||
        $2 !~ /^[A-Za-z0-9+\/]+=?=?$/ { bad = 1 }
        END { exit (NR != 1 || bad) }
    ' "$ssh_key" || die 'Supply a file containing one OpenSSH public key'
fi

if [ "$enable_docker" = yes ]; then
    [ -x /etc/init.d/docker ] || die 'Missing OpenRC service: docker'
    [ -x /usr/local/sbin/pdc-dockerd ] &&
        grep -qx 'DOCKERD_BINARY=/usr/local/sbin/pdc-dockerd' /etc/conf.d/docker ||
        die 'Install the Docker storage guard from the image overlay'
fi

# Write each file atomically, retaining its original on the first change.
write_config() (
    target=$1
    mode=$2
    umask 077
    tmp=$(mktemp "${target}.XXXXXX")
    trap 'rm -f -- "$tmp"' EXIT
    cat > "$tmp"
    if [ -f "$target" ] && ! cmp -s "$target" "$tmp" && [ ! -e "$target.before-pdc" ]; then
        install -m "$mode" "$target" "$target.before-pdc"
    fi
    chmod "$mode" "$tmp"
    mv -f -- "$tmp" "$target"
)

prepare_storage() {
    storage=/srv/storage
    [ ! -L "$storage" ] || die "$storage must be a directory, not a symlink"
    [ -f /etc/fstab ] && [ -w /etc/fstab ] || die '/etc/fstab must be writable'
    mkdir -p "$storage"

    if [ "$fresh_install" = yes ]; then
        userdata=$(lsblk -nrpo PATH,TYPE,PARTLABEL | awk '
            $2 == "part" && $3 == "USERDATA" { device = $1; matches++ }
            END { if (matches == 1) print device; else exit 1 }
        ') || die 'Expected exactly one partition labeled USERDATA'
        [ -b "$userdata" ] || die "USERDATA is not a block device: $userdata"

        # A committed fstab entry also makes retries safe after mounting fails.
        current_uuid=$(blkid -p -s UUID -o value "$userdata" || true)
        current_type=$(blkid -p -s TYPE -o value "$userdata" || true)
        configured=$(awk '
            $1 !~ /^#/ && $2 == "/srv/storage" { print $1; count++ }
            END { if (count > 1) exit 1 }
        ' /etc/fstab) || die 'Multiple /srv/storage entries in /etc/fstab'
        if [ -n "$configured" ]; then
            [ -n "$current_uuid" ] && [ "$current_type" = ext4 ] &&
                [ "$configured" = "UUID=$current_uuid" ] ||
                die 'Existing /srv/storage entry does not match USERDATA; refusing to erase it'
        else
            if awk '$1 !~ /^#/ && $2 == "/mnt/phone-data" { found = 1 } END { exit !found }' /etc/fstab; then
                die 'An existing /mnt/phone-data entry needs to be removed before formatting USERDATA'
            fi
            if mountpoint -q "$storage" || pidof dockerd >/dev/null 2>&1; then
                die 'Stop Docker and unmount its storage before formatting USERDATA'
            fi
            [ -z "$(ls -A "$storage")" ] || die "$storage contains files"
            usage_on_device=$(lsblk -nr -o MOUNTPOINTS "$userdata") ||
                die 'Could not check USERDATA mounts'
            [ -z "$usage_on_device" ] || die 'USERDATA is mounted or in use as swap'
            attached_loops=$(losetup -j "$userdata") || die 'Could not check USERDATA loop devices'
            [ -z "$attached_loops" ] || die 'A loop device is using USERDATA'
            device_number=$(lsblk -dnro MAJ:MIN "$userdata") ||
                die 'Could not identify USERDATA in sysfs'
            [ -d "/sys/dev/block/$device_number/holders" ] ||
                die 'Could not check USERDATA block holders'
            [ -z "$(ls -A "/sys/dev/block/$device_number/holders")" ] ||
                die 'Another block device is using USERDATA'

            printf 'Formatting %s (USERDATA) as ext4.\n' "$userdata"
            mkfs.ext4 -F -L pdc-storage "$userdata" || die 'USERDATA format failed'
            current_uuid=$(blkid -p -s UUID -o value "$userdata") ||
                die 'Could not read the new ext4 UUID'
            {
                cat /etc/fstab
                printf '\nUUID=%s /srv/storage ext4 defaults,noatime,nofail 0 2\n' "$current_uuid"
            } | write_config /etc/fstab 644
        fi
    fi

    if ! mountpoint -q "$storage"; then
        mount "$storage" || die "Could not mount $storage"
    fi
    /usr/local/sbin/pdc-dockerd --check-storage || die 'Docker storage is not ready'
}

if [ "$enable_docker" = yes ]; then
    prepare_storage
fi

if [ -n "$ssh_key" ]; then
    # Write under the login user's permissions and leave existing keys intact.
    su -s /bin/sh -c '
        set -eu
        umask 077
        read -r key || [ -n "$key" ]
        mkdir -p "$HOME/.ssh"
        chmod 700 "$HOME/.ssh"
        keys=$HOME/.ssh/authorized_keys
        touch "$keys"
        chmod 600 "$keys"
        grep -Fqx -- "$key" "$keys" || printf "\n%s\n" "$key" >> "$keys"
    ' "$login_user" < "$ssh_key"
fi

printf '%s\n' "$blade_name" | write_config /etc/hostname 644
printf "PDC_USB_PREFIX='%s'\nPDC_USB_SERIAL='%s'\nPDC_USB_KERNEL_BUILD='%s'\n" \
    "$usb_prefix" "$blade_name-usb" "$usb_kernel_build" |
    write_config /etc/conf.d/pdc-usb-network 600

if [ -n "$wifi_config" ]; then
    mkdir -p /etc/wpa_supplicant
    write_config /etc/wpa_supplicant/pdc.conf 600 < "$wifi_config"
fi

rc-update add localmount boot
if [ -s /etc/wpa_supplicant/pdc.conf ]; then
    rc-update add pdc-wifi-firmware boot
    rc-update add pdc-wifi boot
    rc-update add pdc-wifi-dhcp boot
else
    printf '%s\n' 'No Wi-Fi profile found. Wi-Fi services were left as configured.'
fi
rc-update add dropbear default
rc-update add pdc-usb-network default
if [ "$enable_docker" = yes ]; then
    rc-update add docker default
    rc-service docker start 9>&-
fi

printf 'Provisioned %s. After reboot, connect over USB at %s.1.\n' "$blade_name" "$usb_prefix"
