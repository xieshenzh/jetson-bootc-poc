#!/usr/bin/env bash
# Package the staged filesystem without first committing it to Podman.
set -euo pipefail

if [[ $# -ne 6 ]]; then
    printf 'Usage: %s ROOTFS_ARCHIVE BSP_ARCHIVE NEW_OUTPUT_DIR BOOTC_TOOLS_IMAGE UMOCI SOURCE_DATE_EPOCH\n' "$0" >&2
    exit 2
fi

scripts=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
tools=$4
umoci=$5
epoch=$6
command -v "$umoci" >/dev/null
created=$(date -u --date="@$epoch" +%FT%TZ)
podman image exists "$tools"
mkdir -- "$3"
output=$(realpath "$3")
inputs="$output/stage-inputs"
mkdir -- "$inputs"
install -m644 "$scripts/stage-stock-rootfs.sh" "$inputs/stage-rootfs.sh"
install -m644 "$scripts/orin-stock-prepare.sh" "$scripts/orin-stock-initramfs/"{hook,prepare-root} "$inputs/"
podman run --rm --network none --entrypoint tar "$tools" \
    --xattrs --xattrs-include='*' --acls --numeric-owner -C /out/usr -cf - . > "$inputs/tools-usr.tar"

work=$(mktemp -d "$output/.oci.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
layout="$work/image.oci"
image="$layout:7.2.1"
"$umoci" init --layout "$layout"
"$umoci" new --image "$image"
bash "$scripts/prepare-vendor-rootfs.sh" "$1" "$2" "$output" - "$epoch" "$inputs" |
    "$umoci" raw add-layer --image "$image" --compress=gzip --history.created "$created" /dev/stdin
gzip -dc -- "$output/generated.tar.gz" |
    "$umoci" raw add-layer --image "$image" --compress=gzip --history.created "$created" /dev/stdin
rm -- "$output/generated.tar.gz"
awk -f "$scripts/verify-stock-packages.awk" "$output/packages.tsv" "$output/vendor-packages.tsv"
"$umoci" config --image "$image" --no-history --created "$created" --os linux --architecture arm64 \
    --config.env PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    --config.env DEBIAN_FRONTEND=noninteractive --config.cmd /sbin/init \
    --config.label containers.bootc=1 \
    --config.label 'org.opencontainers.image.title=Jetson Orin bootc (stock NVIDIA kernel)' \
    --config.label org.opencontainers.image.version=7.2.1
"$umoci" gc --layout "$layout"
python3 "$scripts/../scripts/verify-bootc-oci.py" "$layout" --platform linux/arm64 \
    --report "$output/image-artifact.json" > "$output/image.digest"
mv -- "$layout" "$output/image.oci"
