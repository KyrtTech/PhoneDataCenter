#!/usr/bin/env bash
# Linux host only. Build from the committed A50 overlay; never access a phone.
set -euo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
A50_DIR=
SOURCE_CONFIG=
PMBOOTSTRAP_DIR=
OUT=
while (($#)); do
    case "$1" in
        --a50-dir) A50_DIR=${2:?}; shift 2 ;;
        --config) SOURCE_CONFIG=${2:?}; shift 2 ;;
        --pmbootstrap-dir) PMBOOTSTRAP_DIR=${2:?}; shift 2 ;;
        --out) OUT=${2:?}; shift 2 ;;
        -h|--help)
            echo 'Usage: build_a50_image.sh --config FILE --pmbootstrap-dir DIR --out NEW_DIRECTORY'
            echo '       --a50-dir DIR may replace --config FILE; it selects DIR/pmbootstrap.cfg.'
            exit 0 ;;
        *) echo "Unknown argument: $1" >&2; exit 1 ;;
    esac
done
[[ -n "$PMBOOTSTRAP_DIR" ]] || { echo '--pmbootstrap-dir is required.' >&2; exit 1; }
if [[ -n "$A50_DIR" ]]; then
    [[ -z "$SOURCE_CONFIG" ]] || { echo 'Use either --config or --a50-dir, not both.' >&2; exit 1; }
    SOURCE_CONFIG="$A50_DIR/pmbootstrap.cfg"
fi
[[ -n "$SOURCE_CONFIG" ]] || { echo '--config (or --a50-dir) is required.' >&2; exit 1; }
[[ -n "$OUT" ]] || { echo '--out is required; choose a new release directory.' >&2; exit 1; }
[[ $(uname -s) == Linux ]] || { echo 'Run this on the Linux build host.' >&2; exit 1; }
[[ -f "$SOURCE_CONFIG" ]] || { echo "Config file not found: $SOURCE_CONFIG" >&2; exit 1; }
[[ -f "$PMBOOTSTRAP_DIR/pmbootstrap.py" ]] || { echo "pmbootstrap.py not found in: $PMBOOTSTRAP_DIR" >&2; exit 1; }
[[ ! -e "$OUT" ]] || { echo 'Output already exists; choose a new directory.' >&2; exit 1; }
config_path() {
    python3 - "$SOURCE_CONFIG" "$1" <<'PY'
import configparser, pathlib, sys
cfg = configparser.ConfigParser(interpolation=None)
if not cfg.read(sys.argv[1]) or not cfg.has_option('pmbootstrap', sys.argv[2]):
    raise SystemExit(f'Missing pmbootstrap configuration setting: {sys.argv[2]}')
path = pathlib.Path(cfg['pmbootstrap'][sys.argv[2]]).expanduser()
if not path.is_absolute():
    raise SystemExit(f'{sys.argv[2]} must be an absolute path in the config')
print(path.resolve())
PY
}
WORK=$(config_path work)
PORTS=$(config_path aports)
[[ -d "$WORK" && -f "$WORK/version" ]] || {
    echo "Work directory is not initialized: $WORK" >&2
    printf 'Run: python3 "%s/pmbootstrap.py" -c "%s" init\n' "$PMBOOTSTRAP_DIR" "$SOURCE_CONFIG" >&2
    exit 1
}
[[ -d "$PORTS/.git" || -f "$PORTS/.git" ]] || { echo "pmaports Git checkout not found: $PORTS" >&2; exit 1; }
BUILD_TMP=$(mktemp -d)
CONFIG="$BUILD_TMP/pmbootstrap.cfg"
trap 'rm -f "$CONFIG"; rmdir "$BUILD_TMP"' EXIT
echo "HERE
echo $SOURCE_CONFIG"
# Preflight everything before copying an overlay into the dedicated A50 checkout.
python3 - "$REPO" "$WORK" "$PORTS" "$PMBOOTSTRAP_DIR" "$SOURCE_CONFIG" "$CONFIG" <<'PY'
import configparser, os, pathlib, re, shutil, subprocess, sys, tomllib
repo, work, ports, pmb, source_config, output = map(pathlib.Path, sys.argv[1:])
meta = repo / 'build/a50'
lock = tomllib.loads((meta / 'versions.lock').read_text())
if lock['target']['device'] != 'samsung-a50' or lock['target']['channel'] != 'edge':
    raise SystemExit('Wrong build target/channel')
if (work / 'chroot_rootfs_samsung-a50').exists():
    raise SystemExit('A previous device rootfs exists. Run pmbootstrap shutdown and zap with your --config, selecting that rootfs for removal before creating a clean release.')
for path, pin in ((pmb, lock['pmbootstrap']['build_commit']),
                  (ports, lock['pmaports']['commit'])):
    if not re.fullmatch('[0-9a-f]{40}', pin):
        raise SystemExit(f'Unresolved Git pin for {path}')
    actual = subprocess.check_output(['git', '-C', str(path), 'rev-parse', 'HEAD'], text=True).strip()
    if actual != pin:
        raise SystemExit(f'Git pin mismatch for {path}: {actual} != {pin}')
if subprocess.check_output(['git', '-C', str(pmb), 'status', '--porcelain'], text=True).strip():
    raise SystemExit('pmbootstrap has local changes; preserve/pin them first')
if lock['package_repositories'].get('snapshot', 'unfrozen') == 'unfrozen':
    print('WARNING: rolling APK repositories; this is not a frozen-dependency build.', file=sys.stderr)
else:
    raise SystemExit('Frozen repository identifiers need an explicit mirror implementation; this script does not infer a URL from a label.')
overlay = repo / 'pmaports/overlays/a50'
required = ['device/archived/device-samsung-a50/APKBUILD',
            'device/archived/linux-samsung-a50/APKBUILD',
            'main/postmarketos-base/APKBUILD', 'main/pdc-a50-sysusers/APKBUILD',
            'main/pdc-a50-tmpfiles/APKBUILD']
for name in required:
    if not (overlay / name).is_file():
        raise SystemExit(f'Missing final VM port: {overlay / name}')
covered = {str(path.relative_to(overlay)) for path in overlay.rglob('*') if path.is_file() or path.is_symlink()}
changes = subprocess.check_output(['git', '-C', str(ports), 'ls-files', '-m', '-o', '--exclude-standard', '-z']).decode().split('\0')
for name in filter(None, changes):
    # These are deterministic files from a previous defaults-staging run.
    generated = name.startswith('device/archived/device-samsung-a50/pdc-defaults-') or name == 'device/archived/device-samsung-a50/pdc-a50-defaults-install.py'
    if name not in covered and not generated:
        raise SystemExit(f'Uncaptured pmaports change: {name}. Save its final port in the overlay or use a clean pinned checkout.')
cfg = configparser.ConfigParser(interpolation=None)
cfg.read(source_config)
c = cfg['pmbootstrap']
print(c.get('device'))
print(c.get('ui', 'console'))
print(c.get('service_manager'))
if c.get('device') != 'samsung-a50' or c.get('ui', 'console') != 'console' or c.get('service_manager') != 'openrc':
    raise SystemExit('Use the initialized A50 console/OpenRC configuration (systemd=never).')
c['work'] = str(work)
c['aports'] = str(ports)
packages = [line.split('#', 1)[0].strip() for line in (meta / 'packages.txt').read_text().splitlines()]
packages = [x for x in packages if x]
if not all(re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9+_.-]*', x) for x in packages):
    raise SystemExit('Invalid packages.txt entry')
c['extra_packages'] = ','.join(dict.fromkeys(packages))
c['ssh_keys'] = 'False'
for src in sorted(overlay.rglob('*')):
    dest = ports / src.relative_to(overlay)
    if src.is_symlink():
        if dest.exists() or dest.is_symlink():
            if dest.is_dir() and not dest.is_symlink():
                raise SystemExit(f'Overlay symlink conflicts with directory: {dest}')
            dest.unlink()
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.symlink_to(os.readlink(src))
    elif src.is_dir():
        if dest.is_symlink():
            raise SystemExit(f'Overlay directory conflicts with symlink: {dest}')
        dest.mkdir(parents=True, exist_ok=True)
    elif src.is_file():
        if dest.is_symlink():
            dest.unlink()
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src, dest)
with output.open('x') as stream:
    cfg.write(stream)
output.chmod(0o600)
PY
python3 "$REPO/scripts/stage_a50_defaults.py" --repo "$REPO" --pmaports "$PORTS"
pmb() { python3 "$PMBOOTSTRAP_DIR/pmbootstrap.py" -c "$CONFIG" "$@"; }
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)
for package in pdc-a50-sysusers pdc-a50-tmpfiles plymouth-openrc-plugin postmarketos-base linux-samsung-a50; do
    pmb build --force "$package"
done
if [[ -f "$REPO/pmaports/overlays/a50/main/postmarketos-initramfs/APKBUILD" ]]; then
    pmb build --force postmarketos-initramfs
fi
pmb build --force device-samsung-a50
pmb shutdown
pmb install --no-sparse
ROOTFS="$WORK/chroot_rootfs_samsung-a50"
pmb chroot --rootfs -- /bin/true
sudo chroot "$ROOTFS" /bin/sh -c 'apk list --installed' > "$OUT/package-manifest.txt"
sudo chroot "$ROOTFS" /bin/sh -c 'cat /etc/apk/repositories' > "$OUT/apk-repositories.txt"
sudo chroot "$ROOTFS" /bin/sh -c '
    grep -q "^rc_cgroup_mode=\"legacy\"" /etc/rc.conf &&
    test -L /etc/runlevels/boot/cgroups &&
    test -L /etc/runlevels/default/docker &&
    test -x /usr/bin/crun &&
    test -x /usr/libexec/pdc-dashboard &&
    test -x /usr/libexec/pdc-a50-console
'
pmb export "$OUT/export"
# Materialize exported symlinks; release downloads must not depend on VM paths.
cp -L "$OUT/export/boot.img" "$OUT/boot.img"
cp -L "$OUT/export/samsung-a50.img" "$OUT/samsung-a50.img"
cp "$REPO/build/a50/versions.lock" "$OUT/versions.lock"
cp "$REPO/build/a50/layout.json" "$OUT/layout.json"
cp "$REPO/build/a50/packages.txt" "$OUT/packages.txt"
python3 - "$REPO" "$OUT" <<'PY'
import hashlib, json, pathlib, struct, subprocess, sys
repo, out = map(pathlib.Path, sys.argv[1:])
layout = json.loads((out / 'layout.json').read_text())
assert layout['target']['device'] == 'samsung-a50'
with (out / 'boot.img').open('rb') as f:
    assert f.read(8) == b'ANDROID!', 'Not an Android boot image'
with (out / 'samsung-a50.img').open('rb') as f:
    f.seek(4096)
    header = f.read(92)
    assert header[:8] == b'EFI PART', 'Root image must be raw GPT with 4096-byte sectors'
    entries_lba = struct.unpack_from('<Q', header, 72)[0]
    count, size = struct.unpack_from('<II', header, 80)
    assert count >= 2 and 128 <= size <= 4096
    expected = layout['flash_partitions']['USERDATA']['nested_partition_table']['partitions']
    for index, part in enumerate(expected):
        f.seek(entries_lba * 4096 + index * size)
        entry = f.read(size)
        start = struct.unpack_from('<Q', entry, 32)[0]
        assert start == part['start_lba'], 'Nested partition start differs from layout.json'
assets = {}
names = ('boot.img', 'samsung-a50.img', 'package-manifest.txt', 'apk-repositories.txt',
         'versions.lock', 'layout.json', 'packages.txt')
for name in names:
    path = out / name
    with path.open('rb') as stream:
        digest = hashlib.file_digest(stream, 'sha256').hexdigest()
    assets[name] = {'sha256': digest, 'size_bytes': path.stat().st_size}
commit = subprocess.run(['git', '-C', str(repo), 'rev-parse', 'HEAD'], capture_output=True, text=True)
dirty = subprocess.run(['git', '-C', str(repo), 'status', '--porcelain'], capture_output=True, text=True)
manifest = {'schema_version': 1, 'target': layout['target'], 'assets': assets,
            'source_commit': commit.stdout.strip() if commit.returncode == 0 else None,
            'source_dirty': bool(dirty.stdout.strip()) if dirty.returncode == 0 else None,
            'validation': 'Image-format/config checks only; not yet hardware-approved.'}
(out / 'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
with (out / 'manifest.json').open('rb') as stream:
    manifest_hash = hashlib.file_digest(stream, 'sha256').hexdigest()
(out / 'SHA256SUMS').write_text(''.join(f'{v["sha256"]}  {n}\n' for n, v in assets.items()) + f'{manifest_hash}  manifest.json\n')
PY
echo "Built release candidate: $OUT"
echo 'Keep the manifest and both images together. Nothing was flashed.'

