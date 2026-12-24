#!/usr/bin/python3
"""Select the read-only dashboard for tty1; preserve other init entries."""

import argparse
import os
from pathlib import Path
import re
import shutil
import tempfile

ENTRY = "tty1::respawn:/usr/libexec/pdc-dashboard\n"


def configure(root):
    path = root / "etc/inittab"
    original = path.read_text()
    lines = original.splitlines(keepends=True)
    matches = [i for i, line in enumerate(lines) if line.startswith("tty1:")]
    if len(matches) > 1:
        raise ValueError("Multiple active tty1 entries; inspect /etc/inittab")
    if matches:
        old = lines[matches[0]]
        command = old.split(":", 3)[-1]
        if not re.search(r"(?:^|/)(?:a?getty)(?:\s|$)", command) and "pdc-dashboard" not in command:
            raise ValueError("tty1 has a custom command; refusing to replace it")
        lines[matches[0]] = ENTRY
        updated = "".join(lines)
    else:
        updated = original.rstrip() + "\n\n# PhoneDataCenter read-only dashboard\n" + ENTRY
    if updated == original:
        return False
    backup = root / "etc/inittab.pdc-before-dashboard"
    if not backup.exists():
        shutil.copy2(path, backup)
    metadata = path.stat()
    fd, temporary = tempfile.mkstemp(prefix=".inittab-pdc-", dir=path.parent)
    try:
        with os.fdopen(fd, "w") as stream:
            stream.write(updated)
            stream.flush()
            os.fsync(stream.fileno())
        os.chmod(temporary, metadata.st_mode & 0o7777)
        if os.geteuid() == 0:
            os.chown(temporary, metadata.st_uid, metadata.st_gid)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)
    return True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path("/"))
    args = parser.parse_args()
    changed = configure(args.root.resolve())
    print("tty1 dashboard configured" if changed else "tty1 dashboard already configured")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError) as error:
        raise SystemExit(f"pdc-dashboard-install: {error}")
