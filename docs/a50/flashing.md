# Flash an A50 release through TWRP

Run on the Mac or a Linux USB host with Bash, Python 3.11+ and current Android
platform-tools (`adb`). The phone must already have an unlocked bootloader and
working TWRP. This procedure does not install TWRP, unlock a bootloader or bypass
Samsung locks.

Keep the release's regular boot.img, samsung-a50.img, manifest.json, SHA256SUMS
and supporting metadata together. If downloaded compressed, decompress the two
images first and retain the metadata for the raw files. Use hashes received
through a trusted release channel; unsigned hashes alone do not authenticate a
publisher.

Back up anything needed from USERDATA. Flashing its Linux image replaces all
contents, including Android files if present. Boot into TWRP, disable MTP and
unmount Data and any target filesystem. Do not wipe/format RECOVERY.

Identify the selected device:

```bash
adb devices -l
```

Flash, replacing the serial with the actual attached A50's serial:

```bash
bash scripts/flash_a50.sh \
  --serial YOUR_A50_SERIAL \
  --images /path/to/a50-v0.1.0-candidate1 \
  --erase-userdata
```

The script requires that explicit data-replacement acknowledgement. It checks
release hashes, raw image headers, model/bootloader identity, TWRP, partition
names, capacities, native sector size, available temporary RAM, mounts and loop
mappings before flashing. Missing/unverifiable model information stops it; do
not remove the check merely to force a different variant through.

It resolves BOOT and USERDATA by name, transfers 32 MiB chunks, checks their
upload hashes, writes them and reads each chunk back for verification. It avoids
the full-image-in-/tmp memory exhaustion and the direct-stdin dd path that failed
on this phone. It writes USERDATA then BOOT and does not touch RECOVERY or the
physical Samsung partition table. Interrupted flashes remain incomplete: stay
in recovery and repeat the complete operation with the same verified release.

The default is to remain in TWRP. Select Reboot > System afterwards, or explicitly
add --reboot to boot automatically after both images verify. First boot expands
the nested root filesystem; allow time for it to complete.

If mounted or diagnostic loops are reported, inspect them in TWRP and detach
only mappings created for your diagnostics. The script deliberately does not
unmount or detach arbitrary devices automatically.

