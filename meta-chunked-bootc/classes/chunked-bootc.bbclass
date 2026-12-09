# Prepare a Yocto rootfs for the bootc 1.1 / OSTree artifact pipeline.
#
# Runs entirely at rootfs time (ROOTFS_POSTPROCESS_COMMAND), so the shape
# applies to every artifact: tarball, plain container, chunked container,
# ext4. Inheritable by any image (minimal, ros, custom).
#
# What it guarantees (the bootc/ostree container contract):
#  - kernel + initramfs at /usr/lib/modules/$kver/{vmlinuz,initramfs.img}
#  - BLS entry in /boot/loader/entries
#  - /usr/lib/ostree/prepare-root.conf (ostree boot path)
#  - /opt -> /usr/opt (ostree-ext's derived-layer tar filter drops
#    non-usr/etc/var toplevels; see journal Phase 3)
#  - no hardlink groups (chunkers split groups across layers; ostree's
#    per-layer import then fails on the far-side link)
#  - /etc/${CHUNKED_BOOTC_VERSION_FILE} stamp for version deltas
#
# Tunables (all have working defaults):
#   CHUNKED_BOOTC_VERSION               version stamp written to the configured file
#   CHUNKED_BOOTC_TITLE           BLS entry title
#   CHUNKED_BOOTC_KARGS      kernel args in the BLS entry
#   CHUNKED_BOOTC_LSINITRD_SHIM install the bootc-image-builder shim (default 1)
#
inherit kernel-artifact-names

ROOTFS_POSTPROCESS_COMMAND += "chunked_bootc_layout; chunked_bootc_usr_layout; chunked_bootc_deref_hardlinks; chunked_bootc_container_cfg; chunked_bootc_version_stamp; "

# A version-only upgrade must generate a new rootfs even with shared sstate.
do_rootfs[vardeps] += "CHUNKED_BOOTC_VERSION"
do_rootfs[depends] += "virtual/kernel:do_deploy ${@d.getVar('INITRAMFS_IMAGE') + ':do_image_complete' if d.getVar('INITRAMFS_IMAGE') else ''}"
do_rootfs[file-checksums] += "${@('%s:True' % d.getVar('CHUNKED_BOOTC_SKOPEO_STATIC')) if d.getVar('CHUNKED_BOOTC_SKOPEO_STATIC') else ''}"
do_rootfs[file-checksums] += "${@' '.join('%s/%s:True' % (d.getVar('CHUNKED_BOOTC_PODMAN_STATIC_DIR'), name) for name in ('podman', 'conmon', 'crun', 'netavark')) if d.getVar('CHUNKED_BOOTC_PODMAN_STATIC_DIR') else ''}"

CHUNKED_BOOTC_TITLE ?= "Generic bootc"
CHUNKED_BOOTC_KARGS ?= ""
CHUNKED_BOOTC_LSINITRD_SHIM ?= "0"
CHUNKED_BOOTC_VERSION_FILE ?= "chunked-bootc-version"
# Optional compatibility override for bootc tools that reject patch versions.
CHUNKED_BOOTC_VERSION_ID ?= ""
CHUNKED_BOOTC_KERNEL_IMAGE ?= "${DEPLOY_DIR_IMAGE}/${KERNEL_IMAGETYPE}-${KERNEL_IMAGE_LINK_NAME}${KERNEL_IMAGE_BIN_EXT}"
CHUNKED_BOOTC_INITRAMFS ?= "${INITRAMFS_DEPLOY_DIR_IMAGE}/${INITRAMFS_IMAGE_NAME}.cpio.gz"
INITRAMFS_DEPLOY_DIR_IMAGE ?= "${DEPLOY_DIR_IMAGE}"
# Enable only for disposable tests using an isolated registry.
CHUNKED_BOOTC_CONTAINER_CFG ?= "0"
CHUNKED_BOOTC_INSECURE_REGISTRIES ?= ""
# optional static skopeo copied into the image for bootc's pull path
CHUNKED_BOOTC_SKOPEO_STATIC ?= ""
# Optional target-architecture tools for bootc 1.1's containers-storage calls.
CHUNKED_BOOTC_PODMAN_STATIC_DIR ?= ""

CHUNKED_BOOTC_VERSION ?= "v1"

chunked_bootc_version_stamp() {
    echo "${CHUNKED_BOOTC_VERSION}" > ${IMAGE_ROOTFS}/etc/${CHUNKED_BOOTC_VERSION_FILE}
}

chunked_bootc_layout() {
    if [ -n "${CHUNKED_BOOTC_VERSION_ID}" ] && [ -f "${IMAGE_ROOTFS}/usr/lib/os-release" ]; then
        sed -i -E 's/^VERSION_ID=.*/VERSION_ID="${CHUNKED_BOOTC_VERSION_ID}"/' \
            "${IMAGE_ROOTFS}/usr/lib/os-release"
    fi

    set -- "${IMAGE_ROOTFS}/usr/lib/modules/"[0-9]*
    [ "$#" -eq 1 ] && [ -d "$1" ] || bbfatal "chunked-bootc: expected exactly one kernel module directory"
    local moddir="$1"
    local kv="$(basename "$moddir")"
    local kimg="${CHUNKED_BOOTC_KERNEL_IMAGE}"
    [ -s "$kimg" ] || bbfatal "chunked-bootc: missing kernel image $kimg"

    local initrd=""
    if [ -n "${INITRAMFS_IMAGE}" ]; then
        initrd="${CHUNKED_BOOTC_INITRAMFS}"
        [ -s "$initrd" ] || bbfatal "chunked-bootc: missing initramfs $initrd"
    fi

    install -d "${IMAGE_ROOTFS}/sysroot"
    ln -sfn sysroot/ostree "${IMAGE_ROOTFS}/ostree"
    install -m 0644 "${kimg}" "${moddir}/vmlinuz"
    [ -n "${initrd}" ] && install -m 0644 "${initrd}" "${moddir}/initramfs.img"

    install -d "${IMAGE_ROOTFS}/boot/loader/entries"
    {
        echo "title ${CHUNKED_BOOTC_TITLE}"
        echo "version ${kv}"
        echo "linux /usr/lib/modules/${kv}/vmlinuz"
        [ -n "${initrd}" ] && echo "initrd /usr/lib/modules/${kv}/initramfs.img"
        echo "options ${CHUNKED_BOOTC_KARGS}"
    } > "${IMAGE_ROOTFS}/boot/loader/entries/chunked-bootc-${kv}.conf"

    if [ "${CHUNKED_BOOTC_LSINITRD_SHIM}" = "1" ]; then
        # bootc-image-builder inspects the initramfs with `lsinitrd
        # --mod ...`; initramfs-framework images aren't dracut, so
        # report the kernel's builtin modules instead
        install -d "${IMAGE_ROOTFS}/usr/bin"
        cat > "${IMAGE_ROOTFS}/usr/bin/lsinitrd" <<'EOS'
#!/bin/sh
KV=""
while [ $# -gt 0 ]; do
    case "$1" in
        --kver) KV="$2"; shift 2 ;;
        *) shift ;;
    esac
done
if [ -n "$KV" ] && [ -f "/usr/lib/modules/$KV/modules.builtin" ]; then
    cat "/usr/lib/modules/$KV/modules.builtin"
fi
exit 0
EOS
        chmod 0755 "${IMAGE_ROOTFS}/usr/bin/lsinitrd"
    fi

    install -d "${IMAGE_ROOTFS}/usr/lib/ostree"
    cat > "${IMAGE_ROOTFS}/usr/lib/ostree/prepare-root.conf" <<EOF
[composefs]
enabled = false
[sysroot]
readonly = true
EOF
}

chunked_bootc_usr_layout() {
    if [ -d ${IMAGE_ROOTFS}/opt ] && [ ! -L ${IMAGE_ROOTFS}/opt ]; then
        install -d ${IMAGE_ROOTFS}/usr
        mv ${IMAGE_ROOTFS}/opt ${IMAGE_ROOTFS}/usr/opt
        ln -s usr/opt ${IMAGE_ROOTFS}/opt
    fi
}

chunked_bootc_deref_hardlinks() {
    find ${IMAGE_ROOTFS} -xdev -type f -links +1 | while read -r f; do
        cp -p "$f" "$f.chunked-bootc-deref" && mv "$f.chunked-bootc-deref" "$f"
    done
}

chunked_bootc_container_cfg() {
    if [ -n "${CHUNKED_BOOTC_SKOPEO_STATIC}" ]; then
        install -D -m 0755 "${CHUNKED_BOOTC_SKOPEO_STATIC}" "${IMAGE_ROOTFS}/usr/bin/skopeo"
    fi
    if [ -n "${CHUNKED_BOOTC_PODMAN_STATIC_DIR}" ]; then
        install -d "${IMAGE_ROOTFS}/usr/bin"
        local utility
        for utility in podman conmon crun; do
            install -m 0755 "${CHUNKED_BOOTC_PODMAN_STATIC_DIR}/$utility" "${IMAGE_ROOTFS}/usr/bin/$utility"
        done
        install -D -m 0755 "${CHUNKED_BOOTC_PODMAN_STATIC_DIR}/netavark" \
            "${IMAGE_ROOTFS}/usr/lib/podman/netavark"
    fi

    [ "${CHUNKED_BOOTC_CONTAINER_CFG}" = "1" ] || return 0

    # no /var/tmp in the layer (ostree deployment provides it)
    rm -rf ${IMAGE_ROOTFS}/var/tmp

    install -d ${IMAGE_ROOTFS}/etc/containers
    # v2 format; the v1 [registries.insecure] form is rejected by
    # bootc/skopeo when the image's own config is read at install time
    : > ${IMAGE_ROOTFS}/etc/containers/registries.conf
    local r
    for r in ${CHUNKED_BOOTC_INSECURE_REGISTRIES}; do
        printf '[[registry]]\nlocation = "%s"\ninsecure = true\n\n' "$r" \
            >> ${IMAGE_ROOTFS}/etc/containers/registries.conf
    done
    cat > ${IMAGE_ROOTFS}/etc/containers/policy.json <<'EOF'
{"default":[{"type":"insecureAcceptAnything"}]}
EOF

}
