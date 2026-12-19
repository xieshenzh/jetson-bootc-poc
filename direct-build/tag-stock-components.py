#!/usr/bin/env python3
"""Give Chunkah component hints for the Ubuntu and NVIDIA filesystem."""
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
