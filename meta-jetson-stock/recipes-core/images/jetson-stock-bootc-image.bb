SUMMARY = "Stock Jetson Linux BSP as a plain OSTree bootc OCI image"
# This assembly recipe retains the individual licenses from the vendor rootfs.
LICENSE = "CLOSED"

inherit deploy l4t_version nopackages

COMPATIBLE_MACHINE = "^jetson-orin-nano-devkit-nvme$"
PACKAGE_ARCH = "${MACHINE_ARCH}"
PV = "${L4T_VERSION}"
INHIBIT_DEFAULT_DEPS = "1"

SRC_URI = "git://github.com/yeetypete/bootc-jetson.git;protocol=https;nobranch=1;destsuffix=reference"
SRCREV = "1308d6da0321b34e2bc3b45a8984ed1094460208"
S = "${UNPACKDIR}/reference"

JETSON_STOCK_INPUTS ?= ""
JETSON_STOCK_SAMPLE = "${JETSON_STOCK_INPUTS}/Tegra_Linux_Sample-Root-Filesystem_R${L4T_VERSION}_aarch64.tbz2"
JETSON_STOCK_BSP = "${JETSON_STOCK_INPUTS}/${L4T_BSP_PREFIX}_Linux_R${L4T_VERSION}_aarch64.tbz2"
JETSON_STOCK_SCRIPTS = "${JETSON_STOCK_LAYERDIR}/../direct-build"
JETSON_STOCK_OCI_VERIFY = "${JETSON_STOCK_LAYERDIR}/../scripts/verify-bootc-oci.py"
JETSON_STOCK_UMOCI_COMPARE ?= "0"
JETSON_STOCK_NORMALIZE_VENDOR ?= "0"

# The NVIDIA installer and Ubuntu package operations run on a native ARM64
# builder. The build scripts verify NVIDIA's published archive hashes and
# compare package versions and boot payloads before exporting the OCI layout.
do_assemble[network] = "1"
do_assemble[vardeps] += "CHUNKED_BOOTC_BUILD_TOOLS_ID"
do_assemble[cleandirs] = "${WORKDIR}/stock-build"
do_assemble[file-checksums] += " \
    ${JETSON_STOCK_SAMPLE}:True ${JETSON_STOCK_BSP}:True \
    ${JETSON_STOCK_SCRIPTS}/prepare-vendor-rootfs.sh:True \
    ${JETSON_STOCK_SCRIPTS}/build-image.sh:True \
    ${JETSON_STOCK_SCRIPTS}/orin-stock.Containerfile:True \
    ${JETSON_STOCK_SCRIPTS}/orin-stock-tools.patch:True \
    ${JETSON_STOCK_SCRIPTS}/orin-stock-initramfs/hook:True \
    ${JETSON_STOCK_SCRIPTS}/orin-stock-initramfs/prepare-root:True \
"

deltask do_populate_sysroot

do_assemble() {
    if [ -z "${JETSON_STOCK_INPUTS}" ] || \
       [ ! -r "${JETSON_STOCK_SAMPLE}" ] || [ ! -r "${JETSON_STOCK_BSP}" ]; then
        bbfatal "Set JETSON_STOCK_INPUTS to the directory containing both official R${L4T_VERSION} archives"
    fi

    # kas supplies a temporary HOME; keep Podman's store and build cache
    # in the builder account so subsequent kas runs can reuse them.
    builder_home=$(getent passwd "$(id -u)" | cut -d: -f6)
    [ -n "$builder_home" ] || bbfatal "Cannot determine the Podman builder account's home directory"
    work="${WORKDIR}/stock-build"
    export HOME="$builder_home" TMPDIR="$work"
    prep=$(mktemp -d "$work/prep.XXXXXXXX")
    vendor="localhost/jetson-stock-bsp:$(basename "$prep" | tr '[:upper:]' '[:lower:]')"
    trap 'podman untag "$vendor" "$vendor" 2>/dev/null || true' EXIT
    archive_epoch=""
    if [ "${JETSON_STOCK_NORMALIZE_VENDOR}" = "1" ]; then
        archive_epoch="${SOURCE_DATE_EPOCH}"
        [ -n "$archive_epoch" ] || bbfatal "Vendor archive normalization requires SOURCE_DATE_EPOCH"
    fi
    if ! bash "${JETSON_STOCK_SCRIPTS}/prepare-vendor-rootfs.sh" \
        "${JETSON_STOCK_SAMPLE}" "${JETSON_STOCK_BSP}" "$prep" "$vendor" "$archive_epoch"; then
        bbfatal "NVIDIA BSP preparation failed; see the task log and $prep/vendor-prep.log"
    fi

    export JETSON_BOOTC_REFERENCE="${S}"
    bash "${JETSON_STOCK_SCRIPTS}/build-image.sh" "$work/image" orin-stock "$vendor"
}
addtask assemble after do_deploy_source_date_epoch before do_deploy

# Repack the checked Podman layout from this build so both exporters see
# exactly the same NVIDIA and bootc filesystem. Keep the reference output.
do_export_umoci[depends] += "${@bb.utils.contains('JETSON_STOCK_UMOCI_COMPARE', '1', 'umoci-native:do_populate_sysroot', '', d)}"
do_export_umoci[cleandirs] = "${WORKDIR}/stock-umoci"
do_export_umoci[file-checksums] += "${JETSON_STOCK_SCRIPTS}/export-stock-umoci.py:True"
do_export_umoci() {
    [ "${JETSON_STOCK_UMOCI_COMPARE}" = "1" ] || return 0
    python3 "${JETSON_STOCK_SCRIPTS}/export-stock-umoci.py" \
        "${WORKDIR}/stock-build/image/orin-stock.oci" "${WORKDIR}/stock-umoci/image-umoci.oci" \
        "${STAGING_SBINDIR_NATIVE}/umoci"
}
addtask export_umoci after do_assemble do_prepare_recipe_sysroot before do_deploy

# Avoid creating a second multi-GiB OCI archive in the shared-state cache.
# Keep the hard-linked task output so redeploying does not require a rebuild.
SSTATE_SKIP_CREATION = "1"
RM_WORK_EXCLUDE += "${PN}"

do_deploy[file-checksums] += "${JETSON_STOCK_OCI_VERIFY}:True"
do_deploy() {
    image="${WORKDIR}/stock-build/image"
    artifact="${DEPLOYDIR}/jetson-stock-bootc"
    install -d "$artifact"
    ln "$image/image.digest" "$image/"*.tsv "$image/"*.sha256 "$image/dpkg-audit.log" "$artifact/"
    cp -al "$image/orin-stock.oci" "$artifact/image.oci"
    python3 "${JETSON_STOCK_OCI_VERIFY}" "$artifact/image.oci" --platform linux/arm64 \
        --expected-digest "$(cat "$artifact/image.digest")" --report "$artifact/image-artifact.json"
    if [ "${JETSON_STOCK_UMOCI_COMPARE}" = "1" ]; then
        cp -al "${WORKDIR}/stock-umoci/image-umoci.oci" "$artifact/image-umoci.oci"
        python3 "${JETSON_STOCK_OCI_VERIFY}" "$artifact/image-umoci.oci" --platform linux/arm64 \
            --report "$artifact/image-umoci-artifact.json" > "$artifact/image-umoci.digest"
    fi
}
addtask deploy before do_build
