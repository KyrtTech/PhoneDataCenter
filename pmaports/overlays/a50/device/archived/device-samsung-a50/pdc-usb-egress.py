#!/usr/bin/python3
"""Maintain the A50's USB address, outbound route and static DNS."""

import argparse
import ipaddress
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import tempfile
import time

SYS = Path("/sys")
PROC = Path("/proc")
stopping = False


def addresses(path, prefix):
    text = Path(path).read_text()
    found = {}
    for key in ("SERVER", "CLIENT"):
        match = re.findall(rf'''(?m)^\s*UNUDHCPD_{key}\s*=\s*["']?([0-9.]+)["']?\s*(?:\#.*)?$''', text)
        if len(match) != 1:
            raise ValueError(f"Expected one UNUDHCPD_{key} IPv4 address in {path}")
        found[key] = ipaddress.IPv4Address(match[0])
    blade = ipaddress.IPv4Interface(f"{found['SERVER']}/{prefix}")
    host = found["CLIENT"]
    if host not in blade.network or host == blade.ip:
        raise ValueError("USB host and blade must be distinct addresses in the same subnet")
    for address in (blade.ip, host):
        if address in (blade.network.network_address, blade.network.broadcast_address):
            raise ValueError("USB address cannot be the subnet or broadcast address")
    return blade, host


def configuration(path):
    config = json.loads(Path(path).read_text())
    if not re.fullmatch(r"[a-zA-Z0-9_.-]{1,15}", config["interface"]):
        raise ValueError("Invalid USB interface name")
    if not isinstance(config["prefix_length"], int) or not 1 <= config["prefix_length"] <= 30:
        raise ValueError("prefix_length must be between 1 and 30")
    if not isinstance(config["route_metric"], int) or not 1 <= config["route_metric"] <= 65535:
        raise ValueError("Invalid route_metric")
    if not 1 <= config["poll_interval"] <= 60:
        raise ValueError("poll_interval must be between 1 and 60 seconds")
    if not config["dns_servers"]:
        raise ValueError("At least one DNS server is required")
    config["dns_servers"] = [str(ipaddress.IPv4Address(value)) for value in config["dns_servers"]]
    addresses(config["address_config"], config["prefix_length"])
    return config


def ip(*args):
    result = subprocess.run(["ip", *args], capture_output=True, text=True, timeout=3)
    if result.returncode:
        raise RuntimeError(result.stderr.strip() or f"ip {' '.join(args)} failed")
    return result.stdout


def write_dns(servers, path=Path("/etc/resolv.conf")):
    text = "# Managed by pdc-usb-egress\n" + "".join(f"nameserver {server}\n" for server in servers)
    try:
        previous = path.read_text()
    except FileNotFoundError:
        previous = ""
    if not path.is_symlink() and previous == text:
        return
    backup = path.with_name(path.name + ".pdc-before-usb")
    if previous and not backup.exists():
        backup.write_text(previous)
        backup.chmod(0o644)
    # Replace an NM /run symlink with a regular file; do not write into its target.
    fd, temporary = tempfile.mkstemp(prefix=".pdc-resolv-", dir=path.parent)
    try:
        with os.fdopen(fd, "w") as stream:
            stream.write(text)
        os.chmod(temporary, 0o644)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def disable_wifi():
    for device in (SYS / "class/rfkill").glob("rfkill*"):
        try:
            if (device / "type").read_text().strip() in ("wlan", "wifi"):
                soft = device / "soft"
                if soft.read_text().strip() != "1":
                    soft.write_text("1\n")
        except FileNotFoundError:
            # A removed driver/interface will be reconsidered on the next pass.
            continue


def configure_usb(config):
    interface = config["interface"]
    if not (SYS / "class/net" / interface).exists():
        return "Waiting for USB interface " + interface
    blade, host = addresses(config["address_config"], config["prefix_length"])
    links = json.loads(ip("-j", "link", "show", "dev", interface))
    if "UP" not in links[0].get("flags", []):
        ip("link", "set", "dev", interface, "up")
    links = json.loads(ip("-j", "-4", "address", "show", "dev", interface))
    entries = links[0].get("addr_info", [])
    if not any(row.get("local") == str(blade.ip) and row.get("prefixlen") == blade.network.prefixlen
               for row in entries):
        ip("address", "replace", str(blade), "dev", interface)
    # This profile supplies IPv4 egress only. Do not acquire another default via RA.
    for name in ("accept_ra", "autoconf"):
        path = PROC / "sys/net/ipv6/conf" / interface / name
        if path.exists() and path.read_text().strip() != "0":
            path.write_text("0\n")
    routes = json.loads(ip("-j", "-4", "route", "show", "default"))
    if not any(row.get("dev") == interface and row.get("gateway") == str(host)
               and row.get("metric", 0) == config["route_metric"]
               and row.get("prefsrc") == str(blade.ip) for row in routes):
        ip("-4", "route", "replace", "default", "via", str(host), "dev", interface,
           "src", str(blade.ip), "metric", str(config["route_metric"]))
    return f"USB IPv4 egress configured: {blade} -> {host} on {interface}"


def stop(_signum, _frame):
    global stopping
    stopping = True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", type=Path, default=Path("/etc/pdc-usb-egress.json"))
    parser.add_argument("--prepare", action="store_true", help="Set DNS and Wi-Fi policy without waiting for USB")
    args = parser.parse_args()
    if os.geteuid() != 0:
        raise RuntimeError("Run as root")
    config = configuration(args.config)
    if args.prepare:
        disable_wifi()
        write_dns(config["dns_servers"])
        try:
            print(configure_usb(config), flush=True)
        except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
            # Boot may proceed offline; the background worker retries the route.
            print(f"USB route will be retried in background: {error}", flush=True)
        return
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, stop)
    last_message = None
    while not stopping:
        try:
            disable_wifi()
            write_dns(config["dns_servers"])
            message = configure_usb(config)
        except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
            message = f"Waiting/retrying: {error}"
        if message != last_message:
            print(message, flush=True)
            last_message = message
        time.sleep(config["poll_interval"])


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, RuntimeError, KeyError) as error:
        raise SystemExit(f"pdc-usb-egress: {error}")
