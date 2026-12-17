#!/usr/bin/python3
"""Apply packaged blade defaults during device APK installation, never start services."""

import argparse
import json
import os
from pathlib import Path
import re
import shutil

FILES = ("etc/docker/daemon.json", "etc/conf.d/docker", "etc/conf.d/cgroups")
RC_KEYS = ("rc_cgroup_mode", "rc_cgroup_controllers", "rc_logger", "rc_log_path")


def configure(root, source):
    config = json.loads((source / FILES[0]).read_text())
    if config.get("default-runtime") != "crun":
        raise ValueError("Default OCI runtime must be crun")
    for service in ("cgroups", "docker", "dropbear"):
        if not (root / "etc/init.d" / service).is_file():
            raise ValueError(f"Missing service: {service}")
    if not (root / "usr/bin/crun").is_file():
        raise ValueError("crun is missing; add it to the device's dependencies")
    text = (source / "etc/rc.conf").read_text()
    values = {}
    for key in RC_KEYS:
        matches = re.findall(rf'(?m)^{key}=.*$', text)
        if len(matches) != 1:
            raise ValueError(f"Expected one setting for {key}")
        values[key] = matches[0]
    rc = root / "etc/rc.conf"
    original = rc.read_text()
    updated = original
    for key, line in values.items():
        updated = re.sub(rf"(?m)^{key}=.*\n?", "", updated)
    updated = updated.rstrip() + "\n" + "\n".join(values.values()) + "\n"
    for name in FILES:
        dest = root / name
        dest.parent.mkdir(parents=True, exist_ok=True)
        if dest.exists() and dest.read_bytes() != (source / name).read_bytes():
            backup = dest.with_name(dest.name + ".pdc-before-defaults")
            if not backup.exists():
                shutil.copy2(dest, backup)
        shutil.copyfile(source / name, dest)
        dest.chmod(0o644)
    if updated != original:
        backup = rc.with_name("rc.conf.pdc-before-defaults")
        if not backup.exists():
            shutil.copy2(rc, backup)
        rc.write_text(updated)
        rc.chmod(0o644)
    # Register services only. Never invoke init or start daemons in a build chroot.
    old = root / "etc/runlevels/default/cgroups"
    if old.is_symlink():
        old.unlink()
    for level, service in (("boot", "cgroups"), ("default", "docker"), ("default", "dropbear")):
        dest = root / "etc/runlevels" / level / service
        dest.parent.mkdir(parents=True, exist_ok=True)
        target = f"/etc/init.d/{service}"
        if dest.is_symlink():
            if os.readlink(dest) != target:
                raise ValueError(f"Unexpected runlevel entry: {dest}")
        elif dest.exists():
            raise ValueError(f"Unexpected runlevel entry: {dest}")
        else:
            dest.symlink_to(target)
    print("A50 blade defaults installed; no services started.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path("/"))
    parser.add_argument("--source", type=Path, default=Path("/usr/share/pdc-a50-defaults"))
    args = parser.parse_args()
    configure(args.root, args.source)

