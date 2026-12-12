# PhoneDataCenter

PhoneDataCenter turns a Samsung Galaxy S9 (SM-G960F, `starlte`) into a small Linux server. The reference setup uses a patched postmarketOS kernel, a local text console, SSH over Wi-Fi and USB, an expanded root filesystem, and Docker with crun.

A Raspberry Pi 4 can connect to the phone over USB and run Caddy as a reverse proxy for services such as WordPress.

## Repository layout

- `pmaports/` holds the S9 device and kernel packages.
- `build/` holds version pins, the package list, and the partition layout.
- `blades/starlte/` holds the files and helper source installed on the S9.
- `scripts/` holds build, provisioning, and verification tools.
- `gateway/` holds Raspberry Pi configuration.
- `workloads/` holds optional services such as WordPress and Redis.

