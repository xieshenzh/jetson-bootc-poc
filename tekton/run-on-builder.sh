#!/usr/bin/env bash
set -euo pipefail

operation=${1:?Specify yocto-build or yocto-vm-validation}
run_id=${2:?Specify a unique run ID}
[[ $run_id =~ ^[a-zA-Z0-9][a-zA-Z0-9-]*$ ]]
profile=${3:-oe4t}
baseline_run=${4:-}
stock_chunkah=${5:-false}
if [[ -n $baseline_run ]]; then
    [[ $profile == stock && $baseline_run != "$run_id" && $baseline_run =~ ^[a-zA-Z0-9][a-zA-Z0-9-]*$ ]]
fi
[[ $stock_chunkah == false || ( $profile == stock && $stock_chunkah == true ) ]]
case "$profile" in
    oe4t)
        config=kas/orin-nano-jetpack-7.2.1.yml
        target=generic-chunked-bootc-image
        ;;
    stock)
        config=kas/orin-nano-stock-7.2.1.yml
        target=jetson-stock-bootc-image
        export JETSON_STOCK_INPUTS="${JETSON_STOCK_INPUTS:-$HOME/jetson-vendor-inputs-7.2.1}"
        ;;
    *) printf 'Unknown Yocto profile: %s\n' "$profile" >&2; exit 2 ;;
esac
checkout=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
source "$checkout/tekton/yocto-build.sh"
runs="$HOME/jetson-bootc-runs"
stock_artifact=build/tmp/deploy/images/jetson-orin-nano-devkit-nvme/jetson-stock-bootc
stock_image="$stock_artifact/image.oci"
if [[ $stock_chunkah == true ]]; then
    stock_image=stock-chunked.oci
fi
export PATH="$HOME/bin:$HOME/venvs/kas/bin:$PATH"
umask 022
mkdir -p -- "$runs"
# kas computes layer paths relative to the build directory that BitBake opens.
runs=$(cd -- "$runs" && pwd -P)
output="$runs/$run_id"
# OCI assembly uses a fixed Buildah tag; the VM test uses fixed loopback ports.
exec 9>"$runs/builder.lock"
flock 9
cd -- "$checkout"

case "$operation" in
    yocto-build)
        mkdir -m 0700 -- "$output"
        export KAS_WORK_DIR="$output/work" KAS_BUILD_DIR="$output/build"
        mkdir -- "$KAS_WORK_DIR"
        yocto_build "$config" "$target" 9>&-
        machine=jetson-orin-nano-devkit-nvme
        deploy="$KAS_BUILD_DIR/tmp/deploy/images/$machine"
        if [[ $profile == stock ]]; then
            source_image="$output/$stock_artifact/image.oci"
            digest=$(oci_manifest_digest "$source_image")
            [[ $digest == "$(<"$output/$stock_artifact/image.digest")" ]]
            image="$output/$stock_image"
            if [[ $stock_chunkah == true ]]; then
                bash "$checkout/tekton/chunk-stock-image.sh" "$source_image" "$image" 9>&-
            fi
        else
            manifest="$deploy/$target-$machine.rootfs.manifest"
            # The TensorRT recipe packages the runtime as libnvinfer10.
            for package in bootc cuda-cudart cuda-driver cudnn libnvinfer10; do
                grep -E "^$package " "$manifest" || {
                    printf 'Expected package %s in %s\n' "$package" "$manifest" >&2
                    exit 1
                }
            done
            image="$deploy/$target-hybrid.oci"
        fi
        digest=$(python3 "$checkout/scripts/verify-bootc-oci.py" "$image" --platform linux/arm64 \
            --report "$output/image-artifact.json")
        printf '%s\n' "$digest" > "$output/image.digest"
        printf 'Yocto artifact: %s (%s)\n' "$image" "$digest"
        ;;
    yocto-vm-validation|yocto-vm-lifecycle)
        test -s "$output/image.digest"
        if [[ $profile == stock ]]; then
            image="$output/$stock_image"
            digest=$(oci_manifest_digest "$image")
            [[ $digest == "$(<"$output/image.digest")" ]]
            if [[ -n $baseline_run ]]; then
                baseline="$runs/$baseline_run"
                baseline_image="$baseline/$stock_image"
                digest=$(oci_manifest_digest "$baseline_image")
                [[ $digest == "$(<"$baseline/image.digest")" ]]
                bash "$checkout/direct-build/test-stock-vm.sh" "$baseline_image" "$output/vm" --lifecycle "$image" 9>&-
            else
                bash "$checkout/direct-build/test-stock-vm.sh" "$image" "$output/vm" 9>&-
            fi
            exit
        fi
        mkdir -- "$output/vm"
        vm="$output/vm"
        export KAS_WORK_DIR="$vm/work" KAS_BUILD_DIR="$vm/build"
        mkdir -- "$KAS_WORK_DIR"
        skopeo_static=${YOCTO_SKOPEO_STATIC:-$HOME/bin/skopeo-static}
        if ! test -x "$skopeo_static"; then
            printf 'Provide an executable ARM64 static skopeo at %s\n' "$skopeo_static" >&2
            exit 1
        fi
        install -m0755 "$skopeo_static" "$vm/skopeo"
        podman_static=${YOCTO_PODMAN_STATIC_DIR:-$HOME/bin/podman-static}
        mkdir -- "$vm/container-tools"
        for utility in podman conmon crun netavark; do
            if ! test -x "$podman_static/$utility"; then
                printf 'Provide an executable ARM64 static %s at %s\n' "$utility" "$podman_static/$utility" >&2
                exit 1
            fi
            install -m0755 "$podman_static/$utility" "$vm/container-tools/$utility"
        done
        for version in a b; do
            cat > "$vm/test.conf" <<EOF
CHUNKED_BOOTC_VERSION = "$version"
CHUNKED_BOOTC_CONTAINER_CFG = "1"
CHUNKED_BOOTC_SKOPEO_STATIC = "$vm/skopeo"
CHUNKED_BOOTC_PODMAN_STATIC_DIR = "$vm/container-tools"
EOF
            yocto_build kas/qemuarm64.yml "$target" -R "$vm/test.conf" 9>&-
            cp -a "$KAS_BUILD_DIR/tmp/deploy/images/qemuarm64/$target-hybrid.oci" "$vm/$version.oci"
        done
        bash "$checkout/tekton/test-yocto-vm.sh" "$vm/a.oci" "$vm/b.oci" "$vm/lifecycle" 9>&-
        ;;
    *) printf 'Unknown operation: %s\n' "$operation" >&2; exit 2 ;;
esac
