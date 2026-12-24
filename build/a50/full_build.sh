BUILD_ROOT="$HOME/test_a50_from_scratch"
REPO_DIR="$BUILD_ROOT/PhoneDataCenter"
A50_DIR="$BUILD_ROOT/a50"
PMBOOTSTRAP_DIR="$BUILD_ROOT/pmbootstrap"

get_toml_value() {
    # Takes three parameters:
    # - TOML file path ($1)
    # - section ($2)
    # - the key ($3)
    #
    # It first gets the section using the get_section function
    # Then it finds the key within that section
    # using grep and cut.

    local file="$1"
    local section="$2"
    local key="$3"

    get_section() {
        # Function to get the section from a TOML file
        # Takes two parameters:
        # - TOML file path ($1)
        # - section name ($2)
        #
        # It uses sed to find the section
        # A section is terminated by a line with [ in pos 0 or the end of file.

        local file="$1"
        local section="$2"

        sed -n "/^\[$section\]/,/^\[/p" "$file" | sed '$d'
    }

    get_section "$file" "$section" | grep "^$key " | cut -d "=" -f2- | tr -d ' "'
}

echo 
mkdir -p "$BUILD_ROOT"

git clone --branch a50 --single-branch \
  https://github.com/KyrtTech/PhoneDataCenter.git "$REPO_DIR"

cd "$REPO_DIR"

for file in \
  scripts/stage_a50_defaults.py \
  blades/a50/src/install-defaults.py \
  pmaports/overlays/a50/device/archived/linux-samsung-a50/mfc_fw.bin
do
  test -f "$file" || {
    echo "REPOSITORY INCOMPLETE: $file"
    break
  }
done

mkdir -p "$A50_DIR"

git clone \
  https://gitlab.postmarketos.org/postmarketOS/pmbootstrap.git \
  "$PMBOOTSTRAP_DIR"

pmbootstrap_commit=$(get_toml_value "$REPO_DIR/build/a50/versions.lock" "pmbootstrap" "build_commit")
echo "PMBoostrap commit $pmbootstrap_commit"
git -C "$PMBOOTSTRAP_DIR" checkout \
  "$pmbootstrap_commit"

git clone \
  https://gitlab.postmarketos.org/postmarketOS/pmaports.git \
  "$A50_DIR/pmaports"

pmaports_commit=$(get_toml_value "$REPO_DIR/build/a50/versions.lock" "pmaports" "commit")
echo "PMAports commit $pmaports_commmit"
git -C "$A50_DIR/pmaports" checkout \
  "$pmaports_commit"

python3 - "$REPO_DIR" "$A50_DIR" <<'PY'
import configparser
from pathlib import Path
import sys

repo, a50 = map(Path, sys.argv[1:])
cfg = configparser.ConfigParser(interpolation=None)
cfg.read(repo / "build/a50/pmbootstrap.cfg.example")
cfg["pmbootstrap"]["aports"] = str(a50 / "pmaports")
cfg["pmbootstrap"]["work"] = str(a50 / "work")
with (a50 / "pmbootstrap.cfg").open("w") as stream:
    cfg.write(stream)
PY

python3 "$PMBOOTSTRAP_DIR/pmbootstrap.py" \
  -c "$A50_DIR/pmbootstrap.cfg" init

python3 - "$REPO_DIR/build/a50/versions.lock" \
  "$A50_DIR/pmbootstrap.cfg" <<'PY'
import configparser
import subprocess
import sys
import tomllib

with open(sys.argv[1], "rb") as stream:
    lock = tomllib.load(stream)

config = configparser.ConfigParser(interpolation=None)
config.read(sys.argv[2])

subprocess.run([
    "git", "-C", config["pmbootstrap"]["aports"],
    "checkout", "--detach", lock["pmaports"]["commit"]
], check=True)
PY

echo "Building the images"
cd "$REPO_DIR"

echo "Using vars: $A50_DIR $PMBOOTSTRAP_DIR $BUILD_ROOT"

bash scripts/build_a50_image.sh \
  --a50-dir "$A50_DIR" \
  --pmbootstrap-dir "$PMBOOTSTRAP_DIR" \
  --out "$BUILD_ROOT/releases/a50-test-001"

CLEANUP_CONFIG=$(mktemp)

printf '[pmbootstrap]\nwork = %s\naports = %s\ndevice = samsung-a50\n' \
  "$A50_DIR/work" \
  "$A50_DIR/pmaports" > "$CLEANUP_CONFIG"

echo "Shutdown pmbootstrap with config at $CLEANUP_CONFIG"
python3 "$PMBOOTSTRAP_DIR/pmbootstrap.py" -c "$CLEANUP_CONFIG" shutdown

cd "$BUILD_ROOT/releases/a50-test-001"

sha256sum -c SHA256SUMS
ls -lh boot.img samsung-a50.img
