#!/usr/bin/env bash
# Provision a running A50 over SSH. Does not change its USB address or routes.
set -euo pipefail
HOST=172.16.43.1
USER_NAME=user
NODE_NAME=
PUBKEY=
IDENTITY=
while (($#)); do
    case "$1" in
        --host) HOST=${2:?}; shift 2 ;;
        --user) USER_NAME=${2:?}; shift 2 ;;
        --hostname) NODE_NAME=${2:?}; shift 2 ;;
        --ssh-key) PUBKEY=${2:?}; shift 2 ;;
        --identity) IDENTITY=${2:?}; shift 2 ;;
        -h|--help)
            echo 'Usage: provision_a50.sh --hostname a50-001 [--host 172.16.43.1] [--user user] [--ssh-key FILE.pub] [--identity PRIVATE_KEY]'
            exit 0 ;;
        *) echo "Unknown argument: $1" >&2; exit 1 ;;
    esac
done
[[ "$HOST" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]] || { echo 'Invalid host' >&2; exit 1; }
[[ "$USER_NAME" =~ ^[a-z_][a-z0-9_-]*$ ]] || { echo 'Invalid user' >&2; exit 1; }
[[ "$NODE_NAME" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || { echo '--hostname is required; use a valid short hostname' >&2; exit 1; }
SSH=(ssh -o IdentityAgent=none -o ConnectTimeout=10 -o ServerAliveInterval=15)
if [[ -n "$IDENTITY" ]]; then SSH+=(-o IdentitiesOnly=yes -i "$IDENTITY"); fi
TARGET="$USER_NAME@$HOST"
TMP=$(mktemp -d)
REMOTE=
cleanup() {
    rm -f "$TMP/setup.sh" "$TMP/key.pub"
    rmdir "$TMP" || true
    if [[ -n "$REMOTE" ]]; then
        "${SSH[@]}" "$TARGET" "rm -f '$REMOTE/setup.sh' '$REMOTE/key.pub'; rmdir '$REMOTE'" || true
    fi
}
trap cleanup EXIT
if [[ -n "$PUBKEY" ]]; then
    python3 - "$PUBKEY" > "$TMP/key.pub" <<'PY'
import pathlib, sys
lines = [line.strip() for line in pathlib.Path(sys.argv[1]).read_text().splitlines() if line.strip()]
if len(lines) != 1 or lines[0].split()[0] not in ('ssh-ed25519', 'ssh-rsa', 'ecdsa-sha2-nistp256', 'ecdsa-sha2-nistp384', 'ecdsa-sha2-nistp521'):
    raise SystemExit('Supply one ordinary SSH public key, not a private key or authorized_keys options')
print(lines[0])
PY
else
    : > "$TMP/key.pub"
fi
cat > "$TMP/setup.sh" <<'SH'
#!/bin/sh
set -eu
node_name=$1
login=$2
keyfile=$3
test "$(id -u)" = 0
grep -q '^devices[[:space:]]' /proc/cgroups || { echo 'Kernel lacks devices cgroups' >&2; exit 1; }
test -x /usr/bin/crun
if grep -q ' /sys/fs/cgroup/schedtune ' /proc/mounts; then
    echo 'schedtune is still mounted; apply blade defaults and reboot first.' >&2
    exit 1
fi
home=$(awk -F: -v u="$login" '$1 == u {print $6}' /etc/passwd)
test -n "$home" && test -d "$home"
if test -s "$keyfile"; then
    mkdir -p "$home/.ssh"
    chmod 700 "$home/.ssh"
    touch "$home/.ssh/authorized_keys"
    key=$(cat "$keyfile")
    grep -Fqx "$key" "$home/.ssh/authorized_keys" || printf '%s\n' "$key" >> "$home/.ssh/authorized_keys"
    chmod 600 "$home/.ssh/authorized_keys"
    chown "$login:$(id -gn "$login")" "$home/.ssh" "$home/.ssh/authorized_keys"
fi
printf '%s\n' "$node_name" > /etc/hostname
hostname "$node_name"
rc-update add cgroups boot
rc-update add dropbear default
rc-update add docker default
rc-service docker status || rc-service docker start
docker info --format 'Default runtime: {{.DefaultRuntime}}'
test "$(docker info --format '{{.DefaultRuntime}}')" = crun
printf 'Provisioned %s. USB addressing and gateway settings were not changed.\n' "$node_name"
SH
REMOTE=$("${SSH[@]}" "$TARGET" 'umask 077; mktemp -d /tmp/pdc-a50-provision.XXXXXX' | tr -d '\r\n')
[[ "$REMOTE" =~ ^/tmp/pdc-a50-provision\.[A-Za-z0-9]+$ ]] || { REMOTE=; echo 'Invalid remote temp path' >&2; exit 1; }
"${SSH[@]}" "$TARGET" "umask 077; cat > '$REMOTE/setup.sh'" < "$TMP/setup.sh"
"${SSH[@]}" "$TARGET" "umask 077; cat > '$REMOTE/key.pub'" < "$TMP/key.pub"
# Allocate a TTY so sudo can ask for the phone password; never store it locally.
"${SSH[@]}" -t "$TARGET" "sudo /bin/sh '$REMOTE/setup.sh' '$NODE_NAME' '$USER_NAME' '$REMOTE/key.pub'"

