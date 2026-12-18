#!/usr/bin/env python3
"""Verify a local, single-image bootc OCI layout and print its manifest digest."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import tempfile


def verify_blob(layout, descriptor, *, metadata=False):
    digest = descriptor["digest"]
    if not re.fullmatch(r"sha256:[0-9a-f]{64}", digest):
        raise ValueError(f"Unsupported blob digest: {digest}")
    blob = layout / "blobs" / "sha256" / digest.split(":", 1)[1]
    if not blob.is_file():
        raise ValueError(f"Missing blob {digest}")

    checksum = hashlib.sha256()
    size = 0
    with blob.open("rb") as stream:
        if metadata:
            data = stream.read()
            checksum.update(data)
            size = len(data)
        else:
            for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                checksum.update(chunk)
                size += len(chunk)
    if size != descriptor["size"]:
        raise ValueError(f"Blob {digest} has size {size}, expected {descriptor['size']}")
    if f"sha256:{checksum.hexdigest()}" != digest:
        raise ValueError(f"Blob {digest} failed SHA-256 verification")
    if metadata:
        return json.loads(data)


def verify_layout(layout, expected_platform, expected_digest):
    if json.loads((layout / "oci-layout").read_text())["imageLayoutVersion"] != "1.0.0":
        raise ValueError("Expected OCI image layout version 1.0.0")
    entries = json.loads((layout / "index.json").read_text())["manifests"]
    if len(entries) != 1:
        raise ValueError("Expected exactly one image in the OCI layout index")
    entry = entries[0]
    digest = entry["digest"]
    if expected_digest is not None and digest != expected_digest:
        raise ValueError(f"Expected manifest {expected_digest}, found {digest}")
    manifest = verify_blob(layout, entry, metadata=True)
    if manifest.get("schemaVersion") != 2 or not manifest.get("layers"):
        raise ValueError("Expected a single image manifest with at least one layer")
    config = verify_blob(layout, manifest["config"], metadata=True)
    base_platform = f"{config['os']}/{config['architecture']}"
    variant = config.get("variant")
    platform = f"{base_platform}/{variant}" if variant else base_platform
    actual = platform if expected_platform.count("/") == 2 else base_platform
    if actual != expected_platform:
        raise ValueError(f"Expected {expected_platform}, found {platform}")
    if (config.get("config", {}).get("Labels") or {}).get("containers.bootc") != "1":
        raise ValueError("OCI image does not declare containers.bootc=1")

    for layer in manifest["layers"]:
        verify_blob(layout, layer)
    return {
        "manifest_digest": digest,
        "platform": platform,
        "layer_count": len(manifest["layers"]),
        "layer_bytes": sum(layer["size"] for layer in manifest["layers"]),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("layout", type=Path)
    parser.add_argument("--platform", required=True, help="Expected OS/architecture[/variant]")
    parser.add_argument("--expected-digest", help="Previously recorded SHA-256 manifest digest")
    parser.add_argument("--report", type=Path, help="Write a JSON report after verification")
    args = parser.parse_args()

    try:
        report = verify_layout(args.layout, args.platform, args.expected_digest)
        if args.report:
            report["layout"] = os.path.relpath(args.layout.resolve(), args.report.parent.resolve())
            with tempfile.TemporaryDirectory(dir=args.report.parent) as directory:
                temporary = Path(directory) / args.report.name
                temporary.write_text(json.dumps(report, indent=2) + "\n")
                temporary.replace(args.report)
    except (AttributeError, KeyError, OSError, TypeError, ValueError) as error:
        parser.exit(1, f"{args.layout}: {error}\n")
    print(report["manifest_digest"])


if __name__ == "__main__":
    main()
