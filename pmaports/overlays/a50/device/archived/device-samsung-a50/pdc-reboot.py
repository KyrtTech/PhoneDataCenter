#!/usr/bin/python3
"""Carry a recovery target through BusyBox init's normal OpenRC shutdown."""

import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile

CONFIG = Path("/etc/pdc-reboot.json")
INITTAB = Path("/etc/inittab")
REQUEST = Path("/run/pdc-reboot/target.json")
BOOT_ID = Path("/proc/sys/kernel/random/boot_id")
BUSYBOX = "/bin/busybox"
REBOOT_MODE = "/usr/sbin/reboot-mode"
HELPER = "/usr/libexec/pdc-reboot"
SHUTDOWN_DIR = Path("/etc/runlevels/shutdown")
MOUNTS = Path("/proc/mounts")


def load_config():
    config = json.loads(CONFIG.read_text())
    if config.get("version") != 1:
        raise RuntimeError("Unsupported reboot integration configuration")
    if not config.get("shutdown_commands"):
        raise RuntimeError("No saved clean shutdown commands")
    for action in ("shutdown", "reboot"):
        commands = config.get(action + "_commands", [])
        if not isinstance(commands, list) or not all(isinstance(s, str) and s.strip() for s in commands):
            raise RuntimeError("Invalid saved shutdown commands")
    if not os.access(REBOOT_MODE, os.X_OK):
        raise RuntimeError("reboot-mode is missing")
    table = INITTAB.read_text()
    if f"::shutdown:{HELPER} --shutdown shutdown" not in table.splitlines():
        raise RuntimeError("BusyBox shutdown hook is not installed")
    reboot_entries = [line.split(":", 3)[3] for line in table.splitlines()
                      if not line.lstrip().startswith("#") and len(line.split(":", 3)) == 4
                      and line.split(":", 3)[2] == "reboot"]
    if reboot_entries and reboot_entries != [f"{HELPER} --shutdown reboot"]:
        raise RuntimeError("A reboot action bypasses the target-aware hook")
    for name in ("killprocs", "mount-ro"):
        if not (SHUTDOWN_DIR / name).exists():
            raise RuntimeError(f"Shutdown runlevel lacks {name}")
    return config


def request_recovery():
    load_config()
    if "busybox" not in os.readlink("/proc/1/exe"):
        raise RuntimeError("This integration requires BusyBox as PID 1; do not run in a build chroot")
    REQUEST.parent.mkdir(mode=0o700, exist_ok=True)
    data = {"target": "recovery", "boot_id": BOOT_ID.read_text().strip()}
    fd, temporary = tempfile.mkstemp(prefix=".target-", dir=REQUEST.parent)
    try:
        with os.fdopen(fd, "w") as stream:
            json.dump(data, stream)
        os.chmod(temporary, 0o600)
        os.replace(temporary, REQUEST)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)
    try:
        # Same init signal used by BusyBox reboot; init runs the shutdown action.
        os.kill(1, signal.SIGTERM)
    except OSError:
        REQUEST.unlink(missing_ok=True)
        raise
    print("Recovery reboot requested through BusyBox/OpenRC shutdown.", flush=True)


def consume_request():
    try:
        request = json.loads(REQUEST.read_text())
        if (request.get("target") == "recovery"
                and request.get("boot_id") == BOOT_ID.read_text().strip()):
            return "recovery"
        return None
    except FileNotFoundError:
        return None
    finally:
        REQUEST.unlink(missing_ok=True)


def writable_block_mounts():
    result = []
    for line in MOUNTS.read_text().splitlines():
        fields = line.split()
        if len(fields) >= 4 and fields[0].startswith("/dev/") and "rw" in fields[3].split(","):
            result.append(fields[1])
    return result


def shutdown(action):
    config = load_config()
    target = consume_request()  # Read and consume before shutdown changes mounts.
    commands = config[action + "_commands"]
    if not commands:
        raise RuntimeError(f"No saved {action} action")
    failed = False
    for command in commands:
        result = subprocess.run(["/bin/sh", "-c", command], check=False)
        if result.returncode:
            failed = True
            print(f"pdc-reboot: shutdown action returned {result.returncode}", file=sys.stderr, flush=True)
    if not target:
        # Returning lets PID 1 finish its usual halt/poweroff/reboot handling.
        return 1 if failed else 0
    if failed:
        raise RuntimeError("Recovery target not issued because a shutdown action failed; PID 1 retains its normal fallback")
    os.sync()
    mounts = writable_block_mounts()
    if mounts:
        raise RuntimeError("Recovery target not issued: block-backed mounts remain writable: " + ", ".join(mounts))
    print("pdc-reboot: clean shutdown complete; entering recovery", flush=True)
    os.execv(REBOOT_MODE, [REBOOT_MODE, "recovery"])
    return 1


def main(argv=None):
    args = list(sys.argv[1:] if argv is None else argv)
    if args in (["--help"], ["-h"]):
        print("Usage: reboot [recovery]\nOther ordinary reboot options are passed to BusyBox.\n--check validates integration without shutting down.")
        return 0
    if args == ["--check"]:
        load_config()
        print("Recovery integration files and shutdown services are present. No reboot requested.")
        return 0
    if os.geteuid() != 0:
        raise RuntimeError("Run with sudo")
    if args[:1] == ["--shutdown"]:
        if len(args) != 2 or args[1] not in ("shutdown", "reboot"):
            raise RuntimeError("Invalid internal shutdown action")
        return shutdown(args[1])
    if args == ["recovery"]:
        request_recovery()
        return 0
    # A plain reboot or other BusyBox option must not inherit a stale request.
    REQUEST.unlink(missing_ok=True)
    os.execv(BUSYBOX, [BUSYBOX, "reboot", *args])
    return 1


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, ValueError, RuntimeError, KeyError) as error:
        print(f"pdc-reboot: {error}", file=sys.stderr, flush=True)
        raise SystemExit(1)
