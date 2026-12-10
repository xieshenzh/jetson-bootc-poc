#!/usr/bin/env bash
set -euo pipefail

operation=${1:?Specify yocto-build or yocto-vm-validation}
run_id=${2:?Specify a unique run ID}
[[ $run_id =~ ^[a-zA-Z0-9][a-zA-Z0-9-]*$ ]]
profile=${3:-oe4t}
baseline_run=${4:-}
if [[ -n $baseline_run ]]; then
    [[ $profile == stock && $baseline_run != "$run_id" && $baseline_run =~ ^[a-zA-Z0-9][a-zA-Z0-9-]*$ ]]
fi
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
checkout=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
output="$HOME/jetson-bootc-runs/$run_id"
stock_artifact=build/tmp/deploy/images/jetson-orin-nano-devkit-nvme/jetson-stock-bootc
export PATH="$HOME/bin:$HOME/venvs/kas/bin:$PATH"
umask 022
mkdir -p -- "${output%/*}"
# OCI assembly uses a fixed Buildah tag; the VM test uses fixed loopback ports.
exec 9>"${output%/*}/builder.lock"
flock 9
cd -- "$checkout"
# KAS constructs a clean PATH; keep its BitBake first and add the host tools.
printf -v host_path '%q' "$PATH"
export SHELL=/bin/bash

case "$operation" in
    yocto-build)
        mkdir -m 0700 -- "$output"
        export KAS_WORK_DIR="$output/work" KAS_BUILD_DIR="$output/build"
        mkdir -- "$KAS_WORK_DIR"
        kas shell "$config" -c \
            "export PATH=\"\$PATH\":$host_path; exec bitbake $target" 9>&-
        machine=jetson-orin-nano-devkit-nvme
        deploy="$KAS_BUILD_DIR/tmp/deploy/images/$machine"
        if [[ $profile == stock ]]; then
            image="$output/$stock_artifact/image.oci"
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
        digest=$(skopeo inspect --raw "oci:$image" | sha256sum)
        if [[ $profile == stock ]]; then
            [[ "sha256:${digest%% *}" == "$(<"${image%/*}/image.digest")" ]]
        fi
        printf 'sha256:%s\n' "${digest%% *}" > "$output/image.digest"
        printf 'Yocto artifact: %s (%s)\n' "$image" "$(<"$output/image.digest")"
        ;;
    yocto-vm-validation|yocto-vm-lifecycle)
        test -s "$output/image.digest"
        if [[ $profile == stock ]]; then
            image="$output/$stock_artifact/image.oci"
            digest=$(skopeo inspect --raw "oci:$image" | sha256sum)
            [[ "sha256:${digest%% *}" == "$(<"$output/image.digest")" ]]
            if [[ -n $baseline_run ]]; then
                baseline="${output%/*}/$baseline_run"
                baseline_image="$baseline/$stock_artifact/image.oci"
                digest=$(skopeo inspect --raw "oci:$baseline_image" | sha256sum)
                [[ "sha256:${digest%% *}" == "$(<"$baseline/image.digest")" ]]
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
            printf -v test_conf '%q' "$vm/test.conf"
            kas shell kas/qemuarm64.yml -c \
                "export PATH=\"\$PATH\":$host_path; exec bitbake -R $test_conf $target" 9>&-
            cp -a "$KAS_BUILD_DIR/tmp/deploy/images/qemuarm64/$target-hybrid.oci" "$vm/$version.oci"
        done
        bash "$checkout/tekton/test-yocto-vm.sh" "$vm/a.oci" "$vm/b.oci" "$vm/lifecycle" 9>&-
        ;;
    *) printf 'Unknown operation: %s\n' "$operation" >&2; exit 2 ;;
esac
