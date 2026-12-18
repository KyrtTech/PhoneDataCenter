# Provision a running A50 blade

Connect one freshly installed blade at a time. The reference image uses
172.16.43.1/24 on ncm0; the USB host uses 172.16.43.2. Configure USB-host egress
separately. This provisioning script does not change host routing, NAT or DNS.

After boot, verify SSH's host fingerprint through your trusted provisioning
process, then run from the Mac/Linux host:

```bash
bash scripts/provision_a50.sh \
  --host 172.16.43.1 \
  --user user \
  --hostname a50-001 \
  --ssh-key "$HOME/.ssh/id_ed25519.pub"
```

Use --identity /path/to/private-key to select an existing authentication key.
The private key remains on the host. Otherwise SSH can ask for the phone login
password. The script disables SSH-agent use and keeps normal SSH host-key
verification. A TTY is allocated for sudo's password prompt; passwords are not
stored in the script.

It sets the hostname, adds the supplied public key without replacing existing
authorized keys, enables cgroups/Docker/Dropbear, starts Docker if stopped and
checks that crun is the default. It stops if devices cgroups are missing or
schedtune remains mounted. It does not restart networking, change USB addresses,
enable a remote Docker TCP socket, disable password login or add the login user
to the root-equivalent Docker group.

Change any shared bootstrap password interactively on the blade:

```bash
passwd
```

Do not connect multiple blades with the same USB subnet on one host. Assign
distinct address pairs through the existing device/USB build configuration
(including the initramfs settings), or implement a separate multi-blade address
provisioner. This script currently provisions hostname/key/services only; it
does not solve per-blade network allocation. A USB address change made solely
in layout.json will not update the image's actual networking files.

Keep Redis, WordPress and other workloads outside the base image. Preserve their
Compose definitions separately and use the blade's existing compatible Docker
networking mode. The script does not configure gateway services or run workloads.

