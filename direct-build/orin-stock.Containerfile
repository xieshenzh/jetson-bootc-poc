FROM bootc-tools AS tools
FROM vendor-rootfs

ENV DEBIAN_FRONTEND=noninteractive
COPY --from=tools /out/usr/ /usr/
COPY --chmod=0755 orin-stock-initramfs/hook /usr/share/initramfs-tools/hooks/ostree-bootc
COPY --chmod=0755 orin-stock-initramfs/prepare-root /usr/share/initramfs-tools/scripts/init-bottom/00-ostree
COPY --chmod=0644 orin-stock-prepare.sh /run/jetson-stock-prepare.sh

# Leave the BSP kernel, NVIDIA repositories, and stock initramfs in place.
# mkinitramfs builds a separate bootc initramfs alongside the stock files.
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    bash /run/jetson-stock-prepare.sh install

# Podman's package setup probes storage drivers. Initialize storage at runtime.
RUN bash /run/jetson-stock-prepare.sh prepare && rm /run/jetson-stock-prepare.sh

LABEL containers.bootc=1 \
    org.opencontainers.image.title="Jetson Orin bootc (stock NVIDIA kernel)" \
    org.opencontainers.image.version="7.2.1"
CMD ["/sbin/init"]
