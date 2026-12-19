#!/usr/bin/env bash
set -euo pipefail

scripts=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source_image=$(realpath "${1:?Specify the staged OCI layout}")
output=$(realpath -m "${2:?Specify a new output OCI layout}")
umoci=$(command -v "${3:?Specify native umoci}")
chunkah=$(command -v chunkah)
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
"${root[@]}" "$chunkah" build --rootfs "$work/bundle/rootfs" --config "$work/config.json" \
    --arch arm64 --max-layers 128 --source-date-epoch 0 --compressed --output "oci:$work/image.oci"
"${root[@]}" chown -R "$(id -u):$(id -g)" "$work/image.oci"
mv -T --no-clobber -- "$work/image.oci" "$output"
test ! -e "$work/image.oci"
