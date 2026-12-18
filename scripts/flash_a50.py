#!/usr/bin/env python3

import argparse, hashlib, json, pathlib, re, shlex, subprocess, tempfile

p = argparse.ArgumentParser(description='Flash a matched A50 release from TWRP using 32 MiB chunks.')
p.add_argument('--serial', required=True)
p.add_argument('--images', type=pathlib.Path, required=True)
p.add_argument('--erase-userdata', action='store_true', help='Required: acknowledge replacement of the Linux filesystem and all USERDATA contents')
p.add_argument('--reboot', action='store_true', help='Boot normally after both images verify; otherwise remain in TWRP')
a = p.parse_args()
if not a.erase_userdata:
    p.error('--erase-userdata is required; this replaces USERDATA, including Android or Linux data')
images = a.images.resolve()

def sha(path):
    with path.open('rb') as f:
        return hashlib.file_digest(f, 'sha256').hexdigest()

# Verify the bundle before making any device changes. These hashes detect damage;
# they authenticate a publisher only if SHA256SUMS came through a trusted channel.
checks = {}
for line in (images / 'SHA256SUMS').read_text().splitlines():
    digest, name = line.split(None, 1)
    name = name.lstrip('*')
    if not re.fullmatch('[0-9a-f]{64}', digest) or pathlib.Path(name).name != name:
        raise SystemExit('Invalid checksum entry')
    if sha(images / name) != digest:
        raise SystemExit(f'Checksum failed: {name}')
    checks[name] = digest
for name in ('manifest.json', 'boot.img', 'samsung-a50.img'):
    if name not in checks:
        raise SystemExit(f'Missing checksum: {name}')
manifest = json.loads((images / 'manifest.json').read_text())
if manifest['target']['device'] != 'samsung-a50':
    raise SystemExit('Wrong release target')
model = manifest['target']['model']
if not re.fullmatch(r'SM-A505[A-Z0-9]+', model):
    raise SystemExit('Unsupported model in manifest')
for name in ('boot.img', 'samsung-a50.img'):
    if manifest['assets'][name]['sha256'] != checks[name]:
        raise SystemExit('Manifest/checksum mismatch')
with (images / 'boot.img').open('rb') as f:
    if f.read(8) != b'ANDROID!':
        raise SystemExit('Invalid boot image')
with (images / 'samsung-a50.img').open('rb') as f:
    f.seek(4096)
    if f.read(8) != b'EFI PART':
        raise SystemExit('Root image is not raw GPT with 4096-byte sectors; decompress it first')

adb = ['adb', '-s', a.serial]
def remote(command):
    return subprocess.check_output(adb + ['shell', command], text=True).replace('\r', '').strip()
if not remote('getprop ro.twrp.version'):
    raise SystemExit('The selected device must be in TWRP')
reported = remote('getprop ro.product.model')
bootloader = remote('getprop ro.bootloader')
if reported != model and not bootloader.startswith(model.removeprefix('SM-')):
    raise SystemExit(f'Model not verified: expected {model}, recovery reports {reported!r}, bootloader {bootloader!r}')
def partition(name):
    command = 'for base in /dev/block/by-name /dev/block/platform/*/by-name /dev/block/platform/*/*/by-name; do '
    command += f'for name in {name} {name.lower()}; do '
    command += '[ -b "$base/$name" ] && { readlink -f "$base/$name"; exit 0; }; done; done; exit 1'
    path = remote(command)
    if not re.fullmatch(r'/dev/block/[A-Za-z0-9_./-]+', path):
        raise SystemExit(f'Invalid partition resolution: {name}')
    return path
boot, data = partition('BOOT'), partition('USERDATA')
if boot == data:
    raise SystemExit('BOOT and USERDATA resolve to the same device')
if int(remote('blockdev --getss ' + shlex.quote(data))) != 4096:
    raise SystemExit('Unexpected USERDATA sector size')
mounts = remote('cat /proc/mounts')
for line in mounts.splitlines():
    fields = line.split()
    if len(fields) >= 2:
        source = fields[0]
        if source.startswith('/dev/block/'):
            source = remote('readlink -f ' + shlex.quote(source))
        if source in (boot, data) or fields[1] in ('/data', '/boot') or fields[1].startswith('/data/'):
            raise SystemExit('Unmount USERDATA/BOOT in TWRP first; a target is still mounted')
if remote('losetup -a'):
    raise SystemExit('Diagnostic loop mappings exist. Inspect and detach them manually before flashing.')
remote('command -v sha256sum >/dev/null && command -v dd >/dev/null')
free = remote('df -k /tmp').splitlines()[-1].split()
if len(free) < 4 or int(free[3]) < 98304:
    raise SystemExit('Need at least 96 MiB free in TWRP /tmp; remove only your old uploaded image files')
for filename, target in [('samsung-a50.img', data), ('boot.img', boot)]:
    size = (images / filename).stat().st_size
    capacity = int(remote('blockdev --getsize64 ' + shlex.quote(target)))
    if size <= 0 or ((size + 4095) // 4096) * 4096 > capacity:
        raise SystemExit(f'{filename} does not fit {target}')
print(f'Verified model {model}; BOOT={boot}; USERDATA={data}', flush=True)
tmp = remote('mktemp -d /tmp/pdc-a50-flash.XXXXXX')
if not re.fullmatch(r'/tmp/pdc-a50-flash\.[A-Za-z0-9]+', tmp):
    raise SystemExit('Unexpected temporary directory')
try:
    with tempfile.TemporaryDirectory(prefix='pdc-a50-flash-') as local:
        chunk = pathlib.Path(local) / 'chunk'
        for filename, target in [('samsung-a50.img', data), ('boot.img', boot)]:
            path = images / filename
            offset = 0
            with path.open('rb') as stream:
                while True:
                    payload = stream.read(32 * 1024 * 1024)
                    if not payload:
                        break
                    payload += b'\0' * (-len(payload) % 4096)
                    chunk.write_bytes(payload)
                    digest = sha(chunk)
                    subprocess.run(adb + ['push', str(chunk), tmp + '/chunk'], check=True, stdout=subprocess.DEVNULL)
                    if remote(f'sha256sum {tmp}/chunk').split()[0] != digest:
                        raise SystemExit('Uploaded chunk checksum failed; nothing from this chunk was written')
                    remote(f'dd if={tmp}/chunk of={target} bs=4096 seek={offset // 4096} conv=notrunc && sync')
                    # Check actual flash contents. No large image is kept in recovery RAM.
                    remote(f'dd if={target} of={tmp}/verify bs=4096 skip={offset // 4096} count={len(payload) // 4096}')
                    if remote(f'sha256sum {tmp}/verify').split()[0] != digest:
                        raise SystemExit(f'Readback failed at {filename} byte {offset}; stay in TWRP')
                    remote(f'rm -f {tmp}/chunk {tmp}/verify')
                    offset += len(payload)
                    print(f'{filename}: {min(offset, path.stat().st_size)}/{path.stat().st_size} bytes verified', flush=True)
    remote('sync')
finally:
    subprocess.run(adb + ['shell', f'rm -f {tmp}/chunk {tmp}/verify; rmdir {tmp}'], check=False)
print('Both images flashed and read back successfully. RECOVERY was not written.')
if a.reboot:
    subprocess.run(adb + ['reboot'], check=True)
else:
    print('Remaining in TWRP. Select Reboot > System when ready.')
