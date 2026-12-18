#!/usr/bin/env python3
"""Stage repository defaults into the A50 device aport before package building."""

import argparse
from datetime import datetime
import hashlib
from pathlib import Path
import re
import shutil

MARKER = "# PDC_A50_BLADE_DEFAULTS_INSTALL"
RUNTIME_FILES = ("etc/docker/daemon.json", "etc/conf.d/docker", "etc/conf.d/cgroups", "etc/rc.conf")


def assignment(text, name):
    matches = list(re.finditer(rf"(?ms)^{re.escape(name)}=([\"'])(.*?)\1", text))
    if len(matches) != 1:
        raise ValueError(f"Expected one quoted {name} assignment")
    return matches[0]


def append_item(text, key, item):
    match = assignment(text, key)
    if item in match[2].split():
        return text
    value = match[2].rstrip() + "\n\t" + item + "\n"
    return text[:match.start(2)] + value + text[match.end(2):]


def stage(repo, ports):
    found = list((ports / "device").glob("*/device-samsung-a50/APKBUILD"))
    if len(found) != 1:
        raise ValueError("Expected one device-samsung-a50 port")
    aport = found[0].parent
    if 'deviceinfo_codename="samsung-a50"' not in (aport / "deviceinfo").read_text():
        raise ValueError("Unexpected deviceinfo")
    original = found[0].read_text()
    recipe = original
    planned, installs = {}, []
    for name in RUNTIME_FILES:
        staged = "pdc-defaults-" + name.replace("/", "-")
        planned[aport / staged] = (repo / "blades/a50/rootfs" / name).read_bytes()
        installs.append((staged, "/usr/share/pdc-a50-defaults/" + name, "644"))
    installer = "pdc-a50-defaults-install.py"
    planned[aport / installer] = (repo / "blades/a50/src/install-defaults.py").read_bytes()
    installs.append((installer, "/usr/libexec/pdc-a50-defaults-install", "755"))
    for dependency in ("python3", "docker", "docker-openrc", "crun", "dropbear", "dropbear-openrc"):
        recipe = append_item(recipe, "depends", dependency)
    for suffix in ("post-install", "post-upgrade"):
        name = f"device-samsung-a50.{suffix}"
        path = (aport / name).resolve()
        if path.parent != aport.resolve():
            raise ValueError("Install hook points outside aport")
        hook = planned.get(path, path.read_bytes() if path.exists() else b"#!/bin/sh\n").decode()
        if MARKER not in hook:
            if not hook.startswith(("#!/bin/sh\n", "#!/bin/ash\n")):
                raise ValueError("Unrecognized install hook")
            block = MARKER + "\n/usr/libexec/pdc-a50-defaults-install || exit $?\n"
            exits = list(re.finditer(r"(?m)^exit[ \t]+([^\n]+)$", hook))
            if exits:
                if len(exits) != 1 or exits[0][1].strip() != "0" or hook[exits[0].end():].strip():
                    raise ValueError("Custom install-hook exit; integrate manually")
                hook = hook[:exits[0].start()] + block + "\n" + hook[exits[0].start():]
            else:
                hook = hook.rstrip() + "\n\n" + block
        planned[path] = hook.encode()
        if not re.search(r"(?m)^install=", recipe):
            recipe = 'install=""\n' + recipe
        aliases = {name, f"$pkgname.{suffix}", f"${{pkgname}}.{suffix}"}
        if not aliases.intersection(assignment(recipe, "install")[2].split()):
            recipe = append_item(recipe, "install", name)
        if not aliases.intersection(assignment(recipe, "source")[2].split()):
            recipe = append_item(recipe, "source", name)
    for staged, _, _ in installs:
        recipe = append_item(recipe, "source", staged)
    body = re.search(r"(?ms)^package\(\)\s*\{\n.*?^\}", recipe)
    if body is None:
        raise ValueError("Cannot find package()")
    extra = ""
    for staged, dest, mode in installs:
        if f'"$pkgdir{dest}"' not in body[0]:
            extra += f'\tinstall -Dm{mode} "$srcdir/{staged}" "$pkgdir{dest}"\n'
    recipe = recipe[:body.end() - 1] + extra + recipe[body.end() - 1:]
    # Update checksums of staged assets/hooks, preserving aliases used by abuild.
    for token in assignment(recipe, "source")[2].split():
        name = token.replace("${pkgname}", "device-samsung-a50").replace("$pkgname", "device-samsung-a50")
        path = (aport / name).resolve()
        if path not in planned:
            continue
        digest = hashlib.sha512(planned[path]).hexdigest()
        match = assignment(recipe, "sha512sums")
        hashes, count = re.subn(rf"(?m)^[ \t]*(?:[0-9a-fA-F]{{128}}|SKIP)[ \t]+{re.escape(name)}[ \t]*$", f"{digest}  {name}", match[2])
        if count > 1:
            raise ValueError(f"Duplicate checksum: {name}")
        if not count:
            hashes = hashes.rstrip() + f"\n{digest}  {name}\n"
        recipe = recipe[:match.start(2)] + hashes + recipe[match.end(2):]
    if recipe != original or any(not p.exists() or p.read_bytes() != data for p, data in planned.items()):
        recipe, count = re.subn(r"(?m)^pkgrel=(\d+)[ \t]*$", lambda m: f"pkgrel={int(m[1]) + 1}", recipe)
        if count != 1:
            raise ValueError("Expected numeric pkgrel")
        planned[found[0]] = recipe.encode()
        backup = ports.parent / "recipe-backups" / datetime.now().strftime("blade-defaults-%Y%m%dT%H%M%S%f")
        backup.mkdir(parents=True)
        for path, data in planned.items():
            if path.exists() and path.read_bytes() == data:
                continue
            if path.exists():
                shutil.copy2(path, backup / path.name)
            path.write_bytes(data)
            if ".post-" in path.name:
                path.chmod(0o755)
        print(f"Staged blade defaults; backup: {backup}")
    else:
        print("Blade defaults already staged.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", type=Path, default=Path(__file__).resolve().parent.parent)
    parser.add_argument("--pmaports", type=Path, required=True)
    args = parser.parse_args()
    stage(args.repo.resolve(), args.pmaports.resolve())

