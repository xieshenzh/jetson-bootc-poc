#!/usr/bin/env bash
set -euo pipefail

scripts=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source_image=$(realpath "${1:?Specify the staged OCI layout}")
output=$(realpath -m "${2:?Specify a new output OCI layout}")
umoci=$(command -v "${3:?Specify native umoci}")
chunkah=quay.io/coreos/chunkah@sha256:71e593421c5de7dcc7c8c5c50e98d3bac572055a76f399f61a491d123c20a523
python=$(command -v python3)
root=()
if (( EUID != 0 )); then root=(sudo -n --); fi

# These layouts have one manifest and one named image, as written by the staged exporter.
work=$(mktemp -d "$(dirname -- "$output")/.chunkah.XXXXXXXX")
trap '"${root[@]}" rm -rf -- "$work"' EXIT
tag=$("$python" - "$source_image" "$work/config.json" <<'PY'
import json
import sys
from pathlib import Path

layout, output = map(Path, sys.argv[1:])

def read_blob(descriptor):
    digest = descriptor["digest"].removeprefix("sha256:")
    return json.loads((layout / "blobs" / "sha256" / digest).read_bytes())

entry, = json.loads((layout / "index.json").read_bytes())["manifests"]
config = read_blob(read_blob(entry)["config"])
output.write_text(json.dumps(config["config"]))
print(entry["annotations"]["org.opencontainers.image.ref.name"])
PY
)

# Unpack as root so Chunkah sees the original owners and security attributes.
"${root[@]}" "$umoci" unpack --image "$source_image:$tag" "$work/bundle"
"${root[@]}" "$python" "$scripts/tag-stock-components.py" "$work/bundle/rootfs"
mkdir -- "$work/result"
# Use a read-only bind mount without relabeling the unpacked filesystem.
"${root[@]}" podman run --rm --network none --read-only --security-opt label=disable \
    --volume "$work/bundle/rootfs:/chunkah:ro" \
    --volume "$work/config.json:/chunkah-config.json:ro" \
    --volume "$work/result:/output:rw" "$chunkah" \
    build --rootfs /chunkah --config /chunkah-config.json \
    --arch arm64 --max-layers 128 --source-date-epoch 0 --compressed --output oci:/output/image.oci
"${root[@]}" chown -R "$(id -u):$(id -g)" "$work/result/image.oci"
mv -T --no-clobber -- "$work/result/image.oci" "$output"
test ! -e "$work/result/image.oci"
