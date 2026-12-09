#!/usr/bin/env bash
set -euo pipefail

if [[ $(uname -s) != Linux || $(uname -m) != aarch64 ]]; then
    echo 'Run BSP preparation on ARM64 Linux with Podman.' >&2
    exit 1
fi

rootfs=$(realpath "${1:?Specify the NVIDIA R39.2.1 sample filesystem archive}")
bsp=$(realpath "${2:?Specify the NVIDIA R39.2.1 BSP archive}")
work=$(realpath "${3:?Specify a new build directory}")
image=${4:?Specify the local Podman tag to import}

printf '%s  %s\n' \
    9a991a4f94b09304d10a73c89da7d5feae11c303 "$rootfs" \
    8fe9a3ac9a98550b6077df450441599141ba47fb "$bsp" | sha1sum -c

mkdir -- "$work/vendor"
# NVIDIA applies the BSP in a chroot. Keep it inside a disposable ARM64
# Ubuntu container with only the input archives and the build directory mounted.
podman run --rm --privileged --platform linux/arm64 \
    --volume "$rootfs:/input/rootfs.tbz2:ro" \
    --volume "$bsp:/input/bsp.tbz2:ro" \
    --volume "$work/vendor:/work:Z" \
    docker.io/library/ubuntu:24.04@sha256:534baea6a22c03a63003dbc8dbe78fe34bc0d7e595d9a9dc9834884ff530eb55 \
    bash -euo pipefail -c '
        export DEBIAN_FRONTEND=noninteractive
        apt-get update
        apt-get install -y --no-install-recommends bzip2 file qemu-user-static
        cd /work
        tar -xpf /input/bsp.tbz2
        cd Linux_for_Tegra
        tar --xattrs --xattrs-include="*" --numeric-owner -xpf /input/rootfs.tbz2 -C rootfs
        ./apply_binaries.sh
        chroot rootfs dpkg-query -W nvidia-l4t-core nvidia-l4t-kernel
        # Container runtimes supply these pseudo-filesystems.
        tar --xattrs --xattrs-include="*" --numeric-owner --one-file-system \
            --exclude=./dev --exclude=./proc --exclude=./sys --exclude=./run \
            -C rootfs -cf /work/rootfs.tar .
    '
podman import --arch arm64 --os linux "$work/vendor/rootfs.tar" "$image"
