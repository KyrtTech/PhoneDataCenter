# Build an A50 image

Run the builder in Ubuntu, not on the Mac. It does not contact a phone.
Required host tools: Python 3.11+, Git, Bash, sudo and the dependencies of your
working pmbootstrap installation.

## Choose your paths

Start in the PhoneDataCenter repository checkout. Set these paths to match your
machine; the locations below are examples:

```bash
REPO_DIR="$(pwd)"
A50_DIR="$HOME/phone-builds/a50"
PMBOOTSTRAP_DIR="$HOME/src/pmbootstrap"
A50_WORK_DIR="$A50_DIR/work"
A50_PMAPORTS_DIR="$A50_DIR/pmaports"
PMBOOTSTRAP_CONFIG="$A50_DIR/pmbootstrap.cfg"

pmb_a50() {
  python3 "$PMBOOTSTRAP_DIR/pmbootstrap.py" \
    -c "$PMBOOTSTRAP_CONFIG" "$@"
}
```

Keep these variables and the function in the shell used for the commands below.
`PMBOOTSTRAP_DIR` is the pmbootstrap source checkout. The config file, work
directory and pmaports checkout can be placed independently; the layout above is
only an example. The builder reads `work` and `aports` from the config. Use an
isolated A50 work directory and pmaports checkout, separate from the S9 environment.

## Save the final build inputs first

Copy the final working VM ports into `pmaports/overlays/a50/`, preserving their
paths and symlinks. Include device-samsung-a50, linux-samsung-a50,
postmarketos-base, pdc-a50-sysusers, pdc-a50-tmpfiles, and postmarketos-initramfs
if modified. Include every local source/install file referenced by each port.
This delivery does not reconstruct those VM-only ports.
The builder rejects pmaports modifications not represented in the overlay, apart
from its own generated defaults assets. Save additional modified ports too, or
use a clean checkout at the pinned base commit; it will not reset your work.

Supply `build/a50/versions.lock`, `packages.txt`, `layout.json` and a sanitized
pmbootstrap config example. Fill the actual pmbootstrap and pmaports Git pins.
The builder validates those two Git HEADs; package/compiler version fields are
records, not repository resolver constraints. With `snapshot="unfrozen"`,
dependencies remain rolling. The builder refuses other snapshot labels until a
real frozen-mirror implementation is added; an archive name alone is not enough.

The config selected by `PMBOOTSTRAP_CONFIG` must select
samsung-a50, console, systemd=never and your existing provider selections. Set
its `work` and `aports` entries to the absolute paths represented by
`A50_WORK_DIR` and `A50_PMAPORTS_DIR`; write the expanded paths into the INI file,
not the shell variable names. The builder creates a temporary config, reads
extra packages from packages.txt and disables host public-key import.

On a clean machine, initialize the configured work directory before building:

```bash
pmb_a50 init
```

Keep the configured paths and select edge, samsung/a50, console and no systemd.
The build script checks for initialized work-directory metadata; copying the
config file or making an empty work directory is not sufficient.

## Checksums and APKBUILD copy procedure

When editing a port, update its checksums before copying the final port into Git:

```bash
pmb_a50 checksum device-samsung-a50
```

Use the corresponding package name for kernel/base/other ports. If checksum
calculation succeeded but only the final APKBUILD copy failed with Permission
denied, inspect the staged file:

```bash
STAGED_APKBUILD="$A50_WORK_DIR/chroot_native/home/pmos/build/APKBUILD"
sudo head -n 20 "$STAGED_APKBUILD"
```

Confirm its pkgname matches the package you just checksummed, then, for device:

```bash
sudo install -m 0644 -o "$(id -u)" -g "$(id -g)" \
  "$STAGED_APKBUILD" \
  "$A50_PMAPORTS_DIR/device/archived/device-samsung-a50/APKBUILD"
```

For kernel, change the destination directory to linux-samsung-a50. For main
ports, use `$A50_PMAPORTS_DIR/main/PACKAGE/APKBUILD`. Do not copy if checksum
calculation failed earlier or pkgname differs. Do not rerun checksum after this
recovery copy. Copy the completed port back to the matching repository overlay.

The new defaults staging helper calculates the hashes for its generated source
files/hooks itself, so no additional checksum invocation is needed for staging.

## Create a release candidate

Keep any extra working Docker settings in the repository defaults before
building. Install the supplied scripts as executable:

```bash
chmod +x scripts/build_a50_image.sh scripts/provision_a50.sh scripts/flash_a50.sh
```

A clean release requires a fresh device rootfs, not a reused rootfs containing
local state. If one exists, first run:

```bash
pmb_a50 shutdown
pmb_a50 zap
```

Review the deletion prompts. Select removal of the A50 device rootfs; preserve
local package/source caches you want to reuse. This removes VM build state, not
phone data. Save any VM-only rootfs customizations into the ports/defaults first.

From the repository checkout, pass the selected config, pmbootstrap checkout and
output directory explicitly. There are no VM-specific default paths:

```bash
cd "$REPO_DIR"
bash scripts/build_a50_image.sh \
  --config "$PMBOOTSTRAP_CONFIG" \
  --pmbootstrap-dir "$PMBOOTSTRAP_DIR" \
  --out "$A50_DIR/releases/a50-v0.1.0-candidate1"
```

For compatibility, `--a50-dir "$A50_DIR"` can replace `--config`: it selects
`$A50_DIR/pmbootstrap.cfg`. It does not impose a work/pmaports directory layout.
Do not pass both options.

The output directory must not already exist. The script applies the committed
overlay to the dedicated A50 checkout, stages runtime defaults into the device
package, builds the local packages, shuts down stale loop mappings, and invokes
install --no-sparse and export. Enter the phone login password interactively if
pmbootstrap asks. For a public image, do not use a personal/reused password;
document bootstrap access and require recipients to change it.

Outputs include boot.img, samsung-a50.img, manifest.json, SHA256SUMS, actual
installed package and repository lists, and copies of lock/layout/package input
files. Exported images are materialized as regular files, not VM-dependent
symlinks. `export/` is only pmbootstrap's staging output; distribute the top-level
regular files with their metadata.

The image format/config checks do not approve a release for hardware. Preserve
the exact candidate bytes that are later approved. Before public distribution,
review image contents for credentials, Wi-Fi profiles and SSH host keys; arrange
unique host-key generation and per-device provisioning. Preserve source/patches,
firmware provenance and the required binary dependencies for rebuilding.

If the build fails, fix the actual error, use a new output directory and remove
the partial device rootfs with the same shutdown/zap procedure when necessary.
No images are flashed by the build script.

