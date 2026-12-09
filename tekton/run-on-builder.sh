#!/usr/bin/env bash
set -euo pipefail

operation=${1:?Specify yocto-build or yocto-vm-lifecycle}
run_id=${2:?Specify a unique run ID}
[[ $run_id =~ ^[a-zA-Z0-9][a-zA-Z0-9-]*$ ]]
checkout=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
output="$HOME/jetson-bootc-runs/$run_id"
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
target=generic-chunked-bootc-image

case "$operation" in
    yocto-build)
        mkdir -m 0700 -- "$output"
        export KAS_WORK_DIR="$output/work" KAS_BUILD_DIR="$output/build"
        mkdir -- "$KAS_WORK_DIR"
        kas shell kas/orin-nano-jetpack-7.2.1.yml -c \
            "export PATH=\"\$PATH\":$host_path; exec bitbake $target" 9>&-
        machine=jetson-orin-nano-devkit-nvme
        deploy="$KAS_BUILD_DIR/tmp/deploy/images/$machine"
        manifest="$deploy/$target-$machine.rootfs.manifest"
        # The TensorRT recipe packages the runtime as libnvinfer10.
        for package in bootc cuda-cudart cuda-driver cudnn libnvinfer10; do
            grep -E "^$package " "$manifest" || {
                printf 'Expected package %s in %s\n' "$package" "$manifest" >&2
                exit 1
            }
        done
        image="$deploy/$target-hybrid.oci"
        digest=$(skopeo inspect --raw "oci:$image" | sha256sum)
        printf 'sha256:%s\n' "${digest%% *}" > "$output/image.digest"
        printf 'Yocto artifact: %s (%s)\n' "$image" "$(<"$output/image.digest")"
        ;;
    yocto-vm-lifecycle)
        test -s "$output/image.digest"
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
