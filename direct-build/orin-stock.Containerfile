FROM bootc-tools AS tools
FROM vendor-rootfs

ENV DEBIAN_FRONTEND=noninteractive
COPY --from=tools /out/usr/ /usr/
COPY --chmod=0755 orin-stock-initramfs/hook /usr/share/initramfs-tools/hooks/ostree-bootc
COPY --chmod=0755 orin-stock-initramfs/prepare-root /usr/share/initramfs-tools/scripts/init-bottom/00-ostree

# Leave the BSP kernel, NVIDIA repositories, and stock initramfs in place.
# mkinitramfs builds a separate bootc initramfs alongside the stock files.
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    printf 'Package: tensorrt-libs libnvinfer* libnvonnxparsers*\nPin: version 10.16.2.10-1+cuda13.2\nPin-Priority: 1001\n\nPackage: libcudnn9-cuda-13\nPin: version 9.20.0.46-1\nPin-Priority: 1001\n' \
        > /etc/apt/preferences.d/jetson-inference && \
    apt-get update && apt-get install -y --no-install-recommends --no-remove --no-upgrade \
        podman skopeo \
        cuda-cudart-13-2=13.2.86-1 nvidia-cudnn=7.2.1-b49 nvidia-tensorrt=7.2.1-b49 && \
    ldconfig

# Podman's package setup probes storage drivers. Initialize storage at runtime.
RUN set -eu; \
    rm -rf /var/lib/containers/storage /run/containers/storage; \
    install -d /usr/lib/ostree /sysroot; \
    ln -s sysroot/ostree /ostree; \
    printf '[composefs]\nenabled = no\n\n[sysroot]\nreadonly = true\n' > /usr/lib/ostree/prepare-root.conf; \
    printf '# The deployment installer supplies filesystem mounts.\n' > /etc/fstab; \
    systemctl set-default multi-user.target; \
    systemctl disable apt-daily.timer apt-daily-upgrade.timer; \
    systemctl enable ostree-remount.service; \
    mv /var/lib/dpkg /usr/lib/dpkg-db; \
    ln -s ../../usr/lib/dpkg-db /var/lib/dpkg; \
    rmdir /home; \
    ln -s var/home /home; \
    install -d /var/home; \
    mv /root /var/roothome; \
    ln -s var/roothome /root; \
    set -- /usr/lib/modules/*; \
    test "$#" -eq 1; \
    cp /boot/Image "$1/vmlinuz"; \
    mkinitramfs -o "$1/initramfs.img" "${1##*/}"

LABEL containers.bootc=1 \
    org.opencontainers.image.title="Jetson Orin bootc (stock NVIDIA kernel)" \
    org.opencontainers.image.version="7.2.1"
CMD ["/sbin/init"]
