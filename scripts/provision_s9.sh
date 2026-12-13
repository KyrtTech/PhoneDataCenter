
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
    die 'Install the current scripts/s9_usb_network.sh as /usr/local/sbin/pdc-usb-network in the image overlay'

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
        $2 !~ /^[A-Za-z0-9+\/]+={0,2}$/ { bad = 1 }
        END { exit (NR != 1 || bad) }
    ' "$ssh_key" || die 'Supply a file containing one OpenSSH public key'
fi

if [ "$enable_docker" = yes ]; then
    [ -x /etc/init.d/docker ] || die 'Missing OpenRC service: docker'
    mountpoint -q /srv/storage || die 'Mount /srv/storage before enabling Docker'
    [ "$(stat -c %d /srv/storage)" != "$(stat -c %d /)" ] ||
        die '/srv/storage must be on the data filesystem'
    awk '
        $1 !~ /^#/ && $2 == "/mnt/phone-data" { data = 1 }
        $1 == "/mnt/phone-data/server-data" && $2 == "/srv/storage" { storage = 1 }
        END { exit !(data && storage) }
    ' /etc/fstab || die 'Add the existing USERDATA and /srv/storage mounts to /etc/fstab first'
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
fi

printf 'Provisioned %s. After reboot, connect over USB at %s.1.\n' "$blade_name" "$usb_prefix"
