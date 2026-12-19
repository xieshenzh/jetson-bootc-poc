#!/usr/bin/env bash
# Run inside the disposable NVIDIA installer container before its tar step.
set -euo pipefail
rootfs=${1:?Specify the staged NVIDIA rootfs}
inputs=/stage-inputs
results=/stage-results

stock_step() {
    chroot "$rootfs" /bin/bash -s -- "$1" < "$inputs/orin-stock-prepare.sh"
}
chroot "$rootfs" sh -ec 'test ! -e /var/lib/containers/storage && test ! -e /run/containers/storage'
stock_step packages > "$results/vendor-packages.tsv"
stock_step boot-files > "$results/vendor-boot-files.sha256"

tar --xattrs --xattrs-include='*' --numeric-owner -xpf "$inputs/tools-usr.tar" -C "$rootfs/usr"
install -Dm755 "$inputs/hook" "$rootfs/usr/share/initramfs-tools/hooks/ostree-bootc"
install -Dm755 "$inputs/prepare-root" "$rootfs/usr/share/initramfs-tools/scripts/init-bottom/00-ostree"

# Package installation and initramfs generation need Linux pseudo-filesystems
# and working DNS. Keep these runtime inputs out of the resulting archive.
for fs in dev proc sys; do
    mount --rbind "/$fs" "$rootfs/$fs"
    mount --make-rslave "$rootfs/$fs"
done
mount -t tmpfs tmpfs "$rootfs/run"
install -d "$rootfs/run/systemd/resolve"
cp -L /etc/resolv.conf "$rootfs/run/systemd/resolve/stub-resolv.conf"
chroot "$rootfs" test -r /etc/resolv.conf
# Match the cache mounts in the Containerfile without modifying original files.
for cache in var/lib/apt/lists var/cache/apt/archives; do
    mount -t tmpfs tmpfs "$rootfs/$cache"
done
stock_step install
umount "$rootfs/var/cache/apt/archives" "$rootfs/var/lib/apt/lists"
stock_step prepare
chroot "$rootfs" dpkg --audit > "$results/dpkg-audit.log"
test ! -s "$results/dpkg-audit.log"
stock_step packages > "$results/packages.tsv"
stock_step boot-files > "$results/boot-files.sha256"
cmp "$results/vendor-boot-files.sha256" "$results/boot-files.sha256"
chroot "$rootfs" sh -ec 'set -- /usr/lib/modules/*; test "$#" -eq 1; cmp /boot/Image "$1/vmlinuz"'
for fs in run sys proc dev; do
    umount --recursive "$rootfs/$fs"
done
