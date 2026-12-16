ARG YOCTO_BUILDER_IMAGE
FROM ${YOCTO_BUILDER_IMAGE}

USER root
RUN apt-get update && apt-get install -y --no-install-recommends \
        fuse-overlayfs jq nftables podman slirp4netns sudo uidmap \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --uid 1001 --user-group --create-home --home-dir /home/builder --shell /bin/bash yocto \
    && install -d -m 0755 /etc/containers/containers.conf.d \
    && printf '%s\n' '[containers]' 'cgroups = "disabled"' '[engine]' \
        'cgroup_manager = "cgroupfs"' 'events_logger = "file"' \
        '[network]' 'default_rootless_network_cmd = "slirp4netns"' \
        > /etc/containers/containers.conf.d/90-tekton.conf \
    && printf '%s\n' 'yocto ALL=(root) NOPASSWD: /usr/bin/podman' > /etc/sudoers.d/yocto-builder \
    && chmod 0440 /etc/sudoers.d/yocto-builder \
    && visudo -cf /etc/sudoers.d/yocto-builder \
    && podman --version

ENV HOME=/home/builder
USER 1001:1001
