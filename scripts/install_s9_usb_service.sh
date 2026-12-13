#!/bin/sh
# Install the validated r1 kernel's post-boot USB service and sync /boot copies.
set -eu
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
STAGE=/tmp/pdc-usb-stage
check_hash() {
    [ "$(sha256sum "$1" | awk '{print $1}')" = "$2" ] || {
        echo "Checksum mismatch: $1" >&2
        exit 1
    }
}
grep -q '#2-postmarketOS' /proc/version
check_hash "$STAGE/boot-usb-r1.img" fd71cd16ea42707d462ec9c13ddafbb5284663d2e5ad3c80ff5801b363a3fbcc
check_hash "$STAGE/vmlinuz" 3c287858bceadb0f56710849e9a1de7e45ef2b8adae9732d9eef627759e414d7
check_hash /boot/initramfs 89eb14aa5e5cd5f7e29cf34ae6fd85aa8ac2a7f8688b708d7b7b16e8dea3342c
check_hash /boot/dt.img 62e26e83ab18b8c898ea73ee6753efc91a7843c7ae6e2249a8a8cdc5540af5c5
awk '$2=="/srv/storage" {found=1} END {exit !found}' /proc/mounts
BACKUP=/srv/storage/pdc-usb-install-$(date -u +%Y%m%dT%H%M%SZ)-$$
mkdir -m 700 "$BACKUP"
for f in /boot/vmlinuz /boot/boot.img /usr/local/sbin/pdc-usb-network /etc/init.d/pdc-usb-network; do
    if [ -f "$f" ]; then
        mkdir -p "$BACKUP$(dirname "$f")"
        cp -p "$f" "$BACKUP$f"
    fi
done
echo "$BACKUP" > /run/pdc-usb-install-backup
install -m 644 "$STAGE/vmlinuz" /boot/vmlinuz.pdc-new
install -m 644 "$STAGE/boot-usb-r1.img" /boot/boot.img.pdc-new
check_hash /boot/vmlinuz.pdc-new 3c287858bceadb0f56710849e9a1de7e45ef2b8adae9732d9eef627759e414d7
check_hash /boot/boot.img.pdc-new fd71cd16ea42707d462ec9c13ddafbb5284663d2e5ad3c80ff5801b363a3fbcc
mv /boot/vmlinuz.pdc-new /boot/vmlinuz
mv /boot/boot.img.pdc-new /boot/boot.img
mkdir -p /usr/local/sbin
install -m 755 "$STAGE/s9_usb_network.sh" /usr/local/sbin/pdc-usb-network
install -m 755 "$STAGE/s9_usb_network.openrc" /etc/init.d/pdc-usb-network

# Replace the temporary DHCP server before starting the service-owned one.
if [ -f /run/pdc-usb-dhcp-test.pid ]; then
    pid=$(cat /run/pdc-usb-dhcp-test.pid)
    if [ -r "/proc/$pid/cmdline" ] && grep -q unudhcpd "/proc/$pid/cmdline"; then
        kill "$pid"
        sleep 1
    fi
fi
rc-service pdc-usb-network start
rc-service pdc-usb-network status
rc-update add pdc-usb-network default

# Retire the bounded test guard only after the service guard is running.
if [ -f /run/pdc-usb-test-guard.pid ]; then
    pid=$(cat /run/pdc-usb-test-guard.pid)
    if [ -r "/proc/$pid/cmdline" ] && grep -q pdc-usb-test-guard "/proc/$pid/cmdline"; then
        kill "$pid"
    fi
fi
sync
echo "Backup: $BACKUP"
echo 'USB_SERVICE_INSTALLED'
sha256sum /boot/vmlinuz /boot/boot.img
cat /sys/class/android_usb/android0/state
grep NET_TX /proc/softirqs
