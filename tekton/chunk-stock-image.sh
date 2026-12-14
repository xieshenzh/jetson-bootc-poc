#!/usr/bin/env bash
set -euo pipefail

source_image=$(realpath "${1:?Specify the stock OCI layout}")
output=$(realpath -m "${2:?Specify a new output OCI layout}")
chunkah=quay.io/coreos/chunkah@sha256:71e593421c5de7dcc7c8c5c50e98d3bac572055a76f399f61a491d123c20a523

# Reserve a separate output directory so a failed repack cannot replace the BitBake artifact.
mkdir -- "$output"
source_id=$(podman pull --quiet "oci:$source_image")
CHUNKAH_CONFIG_STR=$(podman image inspect "$source_id")
export CHUNKAH_CONFIG_STR

# Chunkah does not read dpkg's database. Give it stable component hints on a
# disposable copy so it can group the Ubuntu and Jetson files without using RPM.
container=$(podman create "$source_id")
trap 'podman rm -f "$container" >/dev/null' EXIT
podman unshare bash -s -- "$container" <<'MOUNT'
set -euo pipefail
rootfs=$(podman mount "$1")
trap 'podman unmount "$1" >/dev/null' EXIT
python3 - "$rootfs" <<'PY'
import os
import sys
from pathlib import Path

rootfs = Path(sys.argv[1])
for relative_path, component in {
    "etc": "system-config",
    "usr": "ubuntu-userspace",
    "usr/lib/aarch64-linux-gnu": "arm64-libraries",
    "usr/lib/aarch64-linux-gnu/nvidia": "nvidia-userspace",
    "usr/lib/firmware": "firmware",
    "usr/lib/modules": "kernel-modules",
    "usr/lib/dpkg-db": "dpkg-database",
    "usr/local": "local-software",
    "opt": "vendor-software",
    "boot": "boot-files",
    "var": "system-state",
}.items():
    directory = rootfs / relative_path
    if directory.is_dir() and not directory.is_symlink():
        os.setxattr(directory, "user.component", component.encode(), follow_symlinks=False)
PY
MOUNT
hinted_image=$(podman commit --quiet "$container")
trap 'podman rm -f "$container" >/dev/null; podman image rm "$hinted_image" >/dev/null' EXIT
podman run --rm --network=none --mount "type=image,src=$hinted_image,dst=/chunkah" \
    -v "$output:/output:Z" -e CHUNKAH_CONFIG_STR "$chunkah" \
    build --rootfs /chunkah --arch arm64 --max-layers 128 --source-date-epoch 0 \
    --compressed --output oci:/output/image.oci
mv -- "$output/image.oci/"{blobs,index.json,oci-layout} "$output/"
rmdir -- "$output/image.oci"

skopeo inspect --config "oci:$output" | jq -e '
    .os == "linux" and .architecture == "arm64" and .config.Labels["containers.bootc"] == "1"
' >/dev/null
for image in "$source_image" "$output"; do
    printf '%s: ' "$image"
    skopeo inspect --raw "oci:$image" | jq -r '"\(.layers | length) layers, \([.layers[].size] | add) compressed layer bytes"'
done
