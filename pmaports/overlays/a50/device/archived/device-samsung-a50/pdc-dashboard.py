#!/usr/bin/python3
"""Read-only tty dashboard for a container-host phone blade."""

import argparse
from datetime import datetime
import json
import os
from pathlib import Path
import re
import shutil
import signal
import socket
import subprocess
import sys
import time

PROC = Path("/proc")
SYS = Path("/sys")
stopping = False


def read(path, default=""):
    try:
        return Path(path).read_text().strip()
    except (OSError, UnicodeError):
        return default


def safe(value):
    return "".join(c if 32 <= ord(c) < 127 else " " for c in str(value))


def run(argv, timeout=1.5):
    try:
        result = subprocess.run(argv, capture_output=True, text=True,
                                timeout=timeout, check=False)
        return result.returncode, result.stdout
    except (OSError, subprocess.SubprocessError):
        return 127, ""


def cpu_sample():
    line = read(PROC / "stat").splitlines()
    if not line:
        return None
    values = [int(n) for n in line[0].split()[1:9]]
    return sum(values), values[3] + (values[4] if len(values) > 4 else 0)


def memory():
    values = {}
    for line in read(PROC / "meminfo").splitlines():
        key, _, tail = line.partition(":")
        if tail.split():
            values[key] = int(tail.split()[0])
    total = values.get("MemTotal", 0)
    available = values.get("MemAvailable", values.get("MemFree", 0))
    swap = values.get("SwapTotal", 0)
    return total, max(0, total - available), swap, swap - values.get("SwapFree", 0)


def network_sample():
    result = {}
    for line in read(PROC / "net/dev").splitlines():
        name, sep, values = line.partition(":")
        fields = values.split()
        if sep and len(fields) >= 16:
            result[name.strip()] = (int(fields[0]), int(fields[8]))
    return result


def addresses():
    code, output = run(["ip", "-4", "addr", "show"])
    if code:
        return []
    result, interface = [], None
    for line in output.splitlines():
        match = re.match(r"^\d+:\s+([^:@\s]+)", line)
        if match:
            interface = match[1]
        match = re.search(r"\binet\s+(\S+)", line)
        if interface and interface != "lo" and match:
            result.append((interface, match[1]))
    return result


def temperatures():
    found = []
    for zone in (SYS / "class/thermal").glob("thermal_zone*"):
        try:
            value = float(read(zone / "temp"))
            if abs(value) >= 1000:
                value /= 1000
            if -40 <= value <= 150:
                found.append((read(zone / "type", zone.name), value))
        except ValueError:
            continue
    return sorted(found, key=lambda item: item[1], reverse=True)


class Docker:
    def __init__(self):
        self.updated = -float("inf")
        self.state = "Checking"
        self.rows = []

    def update(self, now):
        if now - self.updated < 10:
            return
        self.updated = now
        self.rows = []
        if not shutil.which("docker"):
            self.state = "Not installed"
            return
        code, output = run(["docker", "ps", "-a", "--format", "{{json .}}"], 2)
        if code:
            self.state = "Unavailable (daemon, access or timeout)"
            return
        for line in output.splitlines():
            try:
                row = json.loads(line)
                self.rows.append((safe(row.get("Names", "?")),
                                  safe(row.get("State", "unknown")),
                                  safe(row.get("Status", ""))))
            except (ValueError, AttributeError):
                continue
        self.rows.sort(key=lambda row: (row[1] != "running", row[0]))
        running = sum(row[1] == "running" for row in self.rows)
        self.state = f"Available | {running} running / {len(self.rows)} total"


def storage():
    lines = []
    mounts = {line.split()[1] for line in read(PROC / "mounts").splitlines()
              if len(line.split()) >= 2}
    for mount in ("/", "/boot", "/srv/storage", "/mnt/phone-data"):
        if mount != "/" and mount not in mounts:
            continue
        try:
            stat = os.statvfs(mount)
            total = stat.f_blocks * stat.f_frsize
            used = (stat.f_blocks - stat.f_bfree) * stat.f_frsize
            free = stat.f_bavail * stat.f_frsize
            if total:
                lines.append(f"  {mount:<17} {used / 2**30:.1f} / {total / 2**30:.1f} GiB"
                             f" | {free / 2**30:.1f} GiB free")
        except OSError:
            continue
    return lines


def rate(value):
    if value >= 1024**2:
        return f"{value / 1024**2:.1f} MiB/s"
    return f"{value / 1024:.1f} KiB/s"


def frame(cpu_percent, previous_net, net, elapsed, docker, interval):
    width, height = shutil.get_terminal_size((80, 48))
    width = max(20, min(width - 1, 100))
    height = max(10, height - 1)
    lines = []

    def add(text="", style=None):
        value = safe(text)[:width]
        lines.append(f"\033[{style}m{value}\033[0m" if style else value)

    def section(title):
        add()
        add(title, "1")

    add("PHONE DATACENTER / " + socket.gethostname(), "1;36")
    add(datetime.now().strftime("%Y-%m-%d %H:%M:%S") + " | Linux " + os.uname().release)
    add("-" * min(width, 72))
    section("SYSTEM")
    try:
        seconds = int(float(read(PROC / "uptime").split()[0]))
        days, seconds = divmod(seconds, 86400)
        hours, seconds = divmod(seconds, 3600)
        add(f"  Uptime: {days}d {hours:02}:{seconds // 60:02}")
    except (ValueError, IndexError):
        add("  Uptime: unavailable")
    cpu = f"{cpu_percent:.1f}%" if cpu_percent is not None else "Sampling"
    load = " ".join(read(PROC / "loadavg").split()[:3])
    add(f"  CPU: {cpu} | Load 1/5/15m: {load}")
    total, used, swap, swap_used = memory()
    add(f"  RAM: {used / 1024:.0f} / {total / 1024:.0f} MiB"
        f" | Swap: {swap_used / 1024:.0f} / {swap / 1024:.0f} MiB")
    section("STORAGE")
    for line in storage():
        add(line)
    section("NETWORK")
    ips = addresses()
    if not ips:
        add("  No non-loopback IPv4 address")
    for name, address in ips[:4]:
        rx, tx = net.get(name, (0, 0))
        old_rx, old_tx = previous_net.get(name, (rx, tx))
        add(f"  {name:<10} {address}")
        add(f"    RX {rate(max(0, rx - old_rx) / elapsed)}"
            f" | TX {rate(max(0, tx - old_tx) / elapsed)}")
    section("DOCKER")
    add("  " + docker.state, "32" if docker.state.startswith("Available") else "33")
    if docker.state.startswith("Available") and not docker.rows:
        add("  No containers created")
    # Keep room for temperatures, battery and the footer on smaller terminals.
    room = max(0, min(8, height - len(lines) - 13))
    for name, state, status in docker.rows[:room]:
        add(f"  {name[:25]:<25} {status or state}")
    if len(docker.rows) > room:
        add(f"  ... {len(docker.rows) - room} more containers")
    section("THERMAL / POWER")
    sensors = temperatures()
    for name, value in sensors[:4]:
        add(f"  {name[:25]:<25} {value:5.1f} C")
    if not sensors:
        add("  No temperature sensors available")
    battery = SYS / "class/power_supply/battery"
    capacity = read(battery / "capacity")
    if capacity:
        add(f"  Battery: {capacity}% | {read(battery / 'status', 'Unknown')}")
    add()
    add(f"Refresh {interval:g}s | Docker 10s | Read-only | tty2-tty6: login")
    return "\033[H" + "\r\n".join(line + "\033[K" for line in lines[:height]) + "\033[J"


def finish(_signum, _frame):
    global stopping
    stopping = True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--interval", type=float, default=2)
    parser.add_argument("--once", action="store_true", help="Render once, for inspection")
    args = parser.parse_args()
    if not 0.5 <= args.interval <= 60:
        parser.error("--interval must be between 0.5 and 60 seconds")
    if not args.once and not os.isatty(1):
        parser.error("Run on a terminal; BusyBox init assigns tty1 automatically")
    for sig in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, finish)
    # This display is not an interactive shell; do not suspend it with console keys.
    for sig in (signal.SIGINT, signal.SIGQUIT, signal.SIGTSTP):
        signal.signal(sig, signal.SIG_IGN)
    docker = Docker()
    previous_cpu = cpu_sample()
    previous_net = network_sample()
    previous_time = time.monotonic()
    sys.stdout.write("\033[0m\033[?25l\033[9;0]\033[2J")
    sys.stdout.flush()
    try:
        while not stopping:
            started = time.monotonic()
            current_cpu = cpu_sample()
            percent = None
            if current_cpu and previous_cpu:
                total = current_cpu[0] - previous_cpu[0]
                idle = current_cpu[1] - previous_cpu[1]
                if total > 0:
                    percent = min(100, max(0, 100 * (total - idle) / total))
            net = network_sample()
            docker.update(started)
            sys.stdout.write(frame(percent, previous_net, net,
                                   max(0.001, started - previous_time), docker, args.interval))
            sys.stdout.flush()
            previous_cpu, previous_net, previous_time = current_cpu, net, started
            if args.once:
                break
            time.sleep(max(0.1, args.interval - (time.monotonic() - started)))
    finally:
        sys.stdout.write("\033[0m\033[?25h\r\n")
        sys.stdout.flush()


if __name__ == "__main__":
    main()
