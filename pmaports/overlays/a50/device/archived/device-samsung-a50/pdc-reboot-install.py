#!/usr/bin/python3
"""Install the A50 reboot hook in inittab without starting/stopping services."""

import argparse
import json
import os
from pathlib import Path
import shutil
import tempfile

HELPER = "/usr/libexec/pdc-reboot"


def write_atomic(path, text):
    if path.exists() and path.read_text() == text:
        return
    fd, temporary = tempfile.mkstemp(prefix=".pdc-reboot-", dir=path.parent)
    try:
        with os.fdopen(fd, "w") as stream:
            stream.write(text)
        os.chmod(temporary, 0o644)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def configure(root):
    path = root / "etc/inittab"
    config_path = root / "etc/pdc-reboot.json"
    original = path.read_text()
    commands = {"shutdown": [], "reboot": []}
    entries = []
    for line in original.splitlines(keepends=True):
        fields = line.rstrip("\n").split(":", 3)
        action = fields[2] if len(fields) == 4 and not line.lstrip().startswith("#") else None
        if action in commands:
            commands[action].append(fields[3])
        entries.append((line, action))
    if not commands["shutdown"]:
        raise ValueError("No existing clean shutdown action in /etc/inittab")
    already = any(HELPER in command for group in commands.values() for command in group)
    if already:
        saved = json.loads(config_path.read_text())
        if saved.get("version") != 1:
            raise ValueError("Unsupported existing reboot hook")
        for action, group in commands.items():
            expected = f"{HELPER} --shutdown {action}"
            if group and group != [expected]:
                raise ValueError("Mixed/custom shutdown hooks; inspect inittab before proceeding")
        updated = original
    else:
        # These would reboot before our final target-aware step.
        for group in commands.values():
            for command in group:
                if "reboot-mode" in command or any(word.rsplit("/", 1)[-1] in ("reboot", "poweroff", "halt") for word in command.split()):
                    raise ValueError("Existing shutdown action invokes a low-level reboot; inspect before wrapping")
        saved = {"version": 1, **{action + "_commands": group for action, group in commands.items()}}
        seen, lines = set(), []
        for line, action in entries:
            if action in commands:
                if action not in seen:
                    lines.append(f"::{action}:{HELPER} --shutdown {action}\n")
                    seen.add(action)
            else:
                lines.append(line)
        updated = "".join(lines)
    for name in ("killprocs", "mount-ro"):
        if not (root / "etc/init.d" / name).is_file():
            raise ValueError(f"Missing OpenRC {name} service")
    runlevel = root / "etc/runlevels/shutdown"
    # Validate all inputs before changing inittab or creating service links.
    for name in ("killprocs", "mount-ro"):
        link = runlevel / name
        if link.is_symlink() and os.readlink(link) != f"/etc/init.d/{name}":
            raise ValueError(f"Unexpected shutdown service link: {link}")
        if link.exists() and not link.is_symlink():
            raise ValueError(f"Unexpected non-symlink shutdown entry: {link}")
    backup = root / "etc/inittab.pdc-before-reboot"
    if updated != original and not backup.exists():
        shutil.copy2(path, backup)
    write_atomic(config_path, json.dumps(saved, indent=2) + "\n")
    write_atomic(path, updated)
    runlevel.mkdir(parents=True, exist_ok=True)
    for name in ("killprocs", "mount-ro"):
        link = runlevel / name
        if not link.is_symlink():
            link.symlink_to(f"/etc/init.d/{name}")
    print("Recovery reboot integration configured; PID 1 was not signalled.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path("/"))
    args = parser.parse_args()
    configure(args.root.resolve())


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError) as error:
        raise SystemExit(f"pdc-reboot-install: {error}")
