#!/usr/bin/env python3
"""Re-export stock OCI layers with umoci without extracting the filesystem."""

import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


LAYER = "application/vnd.oci.image.layer.v1.tar"
DECOMPRESSORS = {LAYER + "+gzip": "gzip", LAYER + "+zstd": "zstd"}


def blob(layout, descriptor):
    algorithm, digest = descriptor["digest"].split(":", 1)
    return layout / "blobs" / algorithm / digest


def read_json(path):
    return json.loads(path.read_bytes())


def export(reference, output, umoci):
    if output.exists() or output.is_symlink():
        raise ValueError(f"Output already exists: {output}")

    index = read_json(reference / "index.json")
    entry, = index["manifests"]
    manifest = read_json(blob(reference, entry))
    config_path = blob(reference, manifest["config"])
    config = read_json(config_path)

    with tempfile.TemporaryDirectory(dir=output.parent, prefix=".umoci.") as work:
        layout = Path(work) / "image.oci"
        image = f"{layout}:export"
        subprocess.run([umoci, "init", "--layout", layout], check=True)
        subprocess.run([umoci, "new", "--image", image], check=True)

        for layer in manifest["layers"]:
            path = blob(reference, layer)
            command = [umoci, "raw", "add-layer", "--image", image, "--compress=gzip"]
            media_type = layer["mediaType"]
            decompressor = DECOMPRESSORS.get(media_type)
            if media_type == LAYER:
                subprocess.run([*command, path], check=True)
            elif decompressor:
                decompress = [decompressor, "-dc", "--", path]
                with subprocess.Popen(decompress, stdout=subprocess.PIPE) as stream:
                    subprocess.run([*command, "/dev/stdin"], stdin=stream.stdout, check=True)
                    stream.stdout.close()
                    if stream.wait() != 0:
                        raise ValueError(f"Could not decompress {layer['digest']}")
            else:
                raise ValueError(f"Unsupported stock layer media type: {media_type}")

        index_path = layout / "index.json"
        exported_entry, = read_json(index_path)["manifests"]
        exported = read_json(blob(layout, exported_entry))
        exported_config = read_json(blob(layout, exported["config"]))
        if exported_config["rootfs"] != config["rootfs"]:
            raise ValueError("umoci export changed the uncompressed layer digests")

        # The source config (including history) still describes the same layers.
        shutil.copyfile(config_path, blob(layout, manifest["config"]))
        for layer, replacement in zip(manifest["layers"], exported["layers"], strict=True):
            # Any old URLs or inline data would describe the previous blob.
            layer.pop("urls", None)
            layer.pop("data", None)
            layer.update(replacement)
        data = json.dumps(manifest, separators=(",", ":")).encode()
        entry.update(digest=f"sha256:{hashlib.sha256(data).hexdigest()}", size=len(data))
        blob(layout, entry).write_bytes(data)
        index_path.write_text(json.dumps(index, separators=(",", ":")) + "\n")
        subprocess.run([umoci, "gc", "--layout", layout], check=True)
        layout.rename(output)


if __name__ == "__main__":
    reference, output, umoci = sys.argv[1:]
    export(Path(reference), Path(output).absolute(), umoci)
