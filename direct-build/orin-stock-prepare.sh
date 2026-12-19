#!/usr/bin/env bash
# Shared by the stock Containerfile and the staged rootfs build.
set -euo pipefail

case "${1:?Specify install, prepare, packages, or boot-files}" in
    install)
        printf 'Package: tensorrt-libs libnvinfer* libnvonnxparsers*\nPin: version 10.16.2.10-1+cuda13.2\nPin-Priority: 1001\n\nPackage: libcudnn9-cuda-13\nPin: version 9.20.0.46-1\nPin-Priority: 1001\n' \
            > /etc/apt/preferences.d/jetson-inference
        apt-get update
        apt-get install -y --no-install-recommends --no-remove --no-upgrade \
            podman skopeo \
            cuda-cudart-13-2=13.2.86-1 nvidia-cudnn=7.2.1-b49 nvidia-tensorrt=7.2.1-b49
        ldconfig
        ;;
    prepare)
        # Podman's package setup probes storage drivers. Initialize storage at runtime.
        rm -rf /var/lib/containers/storage /run/containers/storage
        install -d /usr/lib/ostree /sysroot
        ln -s sysroot/ostree /ostree
        printf '[composefs]\nenabled = no\n\n[sysroot]\nreadonly = true\n' > /usr/lib/ostree/prepare-root.conf
        printf '# The deployment installer supplies filesystem mounts.\n' > /etc/fstab
        systemctl set-default multi-user.target
        systemctl disable apt-daily.timer apt-daily-upgrade.timer
        systemctl enable ostree-remount.service
        mv /var/lib/dpkg /usr/lib/dpkg-db
        ln -s ../../usr/lib/dpkg-db /var/lib/dpkg
        rmdir /home
        ln -s var/home /home
        install -d /var/home
        mv /root /var/roothome
        ln -s var/roothome /root
        set -- /usr/lib/modules/*
        test "$#" -eq 1
        cp /boot/Image "$1/vmlinuz"
        mkinitramfs -o "$1/initramfs.img" "${1##*/}"
        ;;
    packages)
        dpkg-query -W -f='${binary:Package}\t${Version}\t${db:Status-Status}\n'
        ;;
    boot-files)
        find /boot /usr/lib/modules /usr/lib/firmware -type f \
            ! -path '/usr/lib/modules/*/vmlinuz' ! -path '/usr/lib/modules/*/initramfs.img' -print0 |
            LC_ALL=C sort -z | xargs -0 sha256sum
        find /boot /usr/lib/modules /usr/lib/firmware -type l -printf '%p -> %l\n' | LC_ALL=C sort
        ;;
    *) printf 'Unknown stock preparation step: %s\n' "$1" >&2; exit 2 ;;
esac
