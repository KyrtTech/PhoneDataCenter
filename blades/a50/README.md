# Samsung Galaxy A50 blade

Reference hardware: SM-A505FN, Exynos 9610, aarch64. The runtime uses the
patched downstream 4.14 kernel, OpenRC, Docker and crun. BOOT contains the
Android-format boot image; USERDATA contains a raw GPT image with nested boot
and root filesystems. RECOVERY/TWRP is preserved.

`rootfs/` holds the authoritative blade defaults. The build stages these into
the device aport and its APK installs them during image creation. These are not
files to copy onto a running production blade without review.

| File | Purpose |
| --- | --- |
| `etc/docker/daemon.json` | Select crun/cgroupfs and bound container log growth |
| `etc/conf.d/docker` | Docker's OpenRC process options |
| `etc/conf.d/cgroups` | Mount legacy cgroups, excluding schedtune |
| `etc/rc.conf` | Fragment merged into the distribution file: legacy mode and boot logging |

OpenRC 0.64.3's legacy cgroup mounting code skips controllers named in
`rc_cgroup_controllers`. Listing `schedtune` therefore excludes that Samsung
controller; it does not mean Docker should use schedtune. This assumes the
OpenRC version/behavior checked for this blade. See the [upstream implementation](https://github.com/OpenRC/openrc/blob/0.64.3/init.d/cgroups.in).

The installer registers cgroups in boot and Docker/Dropbear in default. It does
not start services during the build. Config upgrades reapply these defaults and
retain the first replaced file as a `.pdc-before-defaults` backup.

Kernel options for devices cgroups and POSIX message queues, framebuffer fixes,
70% charging limit, root growth, USB addressing/egress, console refresh, fonts,
dashboard and recovery reboot remain owned by the A50 ports. Do not duplicate
their generated configuration here. Docker bridge/network behavior and storage
driver are left at the installed Docker defaults; the supplied provisioning
script does not add NAT, firewall exceptions or Wi-Fi credentials.

These files are baseline examples, not an export of the phone's current
configuration. Before replacing the working defaults, compare the phone's
`/etc/docker/daemon.json`, `/etc/conf.d/docker`, `/etc/conf.d/cgroups` and
`/etc/rc.conf`; retain any additional settings required by its working Docker
network/storage setup. In particular, keep any previously required host-only
networking options rather than silently reverting them.

See [build](../../docs/a50-build.md), [flashing](../../docs/a50-flashing.md), and
[provisioning](../../docs/a50-provisioning.md).

The scripts have local syntax/simulation checks. A complete Ubuntu build and a
hardware flash/provision run have not been performed with this new integration.

