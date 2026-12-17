#!/usr/bin/env bash
set -euo pipefail

if [[ $(uname -s) != Linux || $(uname -m) != aarch64 ]]; then
    echo 'Run this build on ARM64 Linux with Podman.' >&2
    exit 1
fi

recipe_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
output=${1:?Usage: bash direct-build/build-image.sh NEW_OUTPUT_DIRECTORY [orin|orin-vendor LOCAL_BASE_IMAGE|orin-stock LOCAL_BASE_IMAGE|vm SSH_PUBLIC_KEY VERSION]}
target=${2:-orin}
version=7.2.1
build_contexts=()
case "$target" in
    orin) ;;
    orin-vendor|orin-stock)
        vendor_base=${3:?Specify the local image from prepare-vendor-rootfs.sh}
        podman image exists "$vendor_base"
        build_contexts+=(--build-context "vendor-rootfs=container-image://$vendor_base")
        ;;
    vm)
        ssh_public_key=$(realpath "${3:?Specify an SSH public key for the VM}")
        if [[ $(wc -l < "$ssh_public_key") -ne 1 ]] || ! grep -q '^ssh-ed25519 ' "$ssh_public_key"; then
            echo 'Provide a single Ed25519 public key (the .pub file).' >&2
            exit 1
        fi
        ssh-keygen -lf "$ssh_public_key" >/dev/null
        version=${4:?Specify a VM image version}
        ;;
    *) echo "Unknown target: $target" >&2; exit 1 ;;
esac
mkdir -- "$output"
output=$(cd -- "$output" && pwd)
revision=1308d6da0321b34e2bc3b45a8984ed1094460208
rootfs=localhost/jetson-bootc-poc-$target-rootfs:$version
image=localhost/jetson-bootc-poc-$target:$version
chunkah=quay.io/coreos/chunkah@sha256:71e593421c5de7dcc7c8c5c50e98d3bac572055a76f399f61a491d123c20a523

git init -q "$output/reference"
if [[ -n ${JETSON_BOOTC_REFERENCE:-} ]]; then
    git -C "$JETSON_BOOTC_REFERENCE" archive "$revision" | tar -x -C "$output/reference"
else
    git -C "$output/reference" fetch --depth=1 https://github.com/yeetypete/bootc-jetson.git "$revision"
    git -C "$output/reference" checkout --detach FETCH_HEAD
fi
if [[ $target == orin-stock ]]; then
    if ! podman run --rm "$vendor_base" sh -ec 'test ! -e /var/lib/containers/storage && test ! -e /run/containers/storage'; then
        echo 'The stock build requires a vendor base without initialized container storage.' >&2
        exit 1
    fi
    git -C "$output/reference" apply --recount "$recipe_dir/orin-stock-tools.patch"
    podman build --platform linux/arm64 --target bootc-builder \
        --iidfile "$output/tools.iid" "$output/reference/orin"
    podman build --platform linux/arm64 "${build_contexts[@]}" \
        --build-context "bootc-tools=container-image://$(<"$output/tools.iid")" \
        --iidfile "$output/image.iid" --tag "$image" -f "$recipe_dir/orin-stock.Containerfile" "$recipe_dir"
    image=$(<"$output/image.iid")
    # Plain OSTree intentionally triggers the ComposeFS recommendation.
    podman run --rm "$image" bootc container lint
    podman run --rm "$image" dpkg --audit > "$output/dpkg-audit.log"
    test ! -s "$output/dpkg-audit.log"
    podman run --rm "$image" dpkg-query -W -f='${binary:Package}\t${Version}\t${db:Status-Status}\n' > "$output/packages.tsv"
    podman run --rm "$vendor_base" dpkg-query -W -f='${binary:Package}\t${Version}\t${db:Status-Status}\n' > "$output/vendor-packages.tsv"
    awk -F '\t' 'NR == FNR { if ($3 == "installed") installed[$1] = $2; next }
        $3 == "installed" && installed[$1] != $2 {
            change = $1 ": " $2 " -> " ($1 in installed ? installed[$1] : "not installed")
            # Podman dependencies pull in the Noble shadow security update.
            if (($1 == "login" || $1 == "passwd") &&
                $2 == "1:4.13+dfsg1-4ubuntu3.2" && installed[$1] == "1:4.13+dfsg1-4ubuntu3.4") {
                print "Allowed stock package security update: " change
                next
            }
            print "Stock package changed: " change > "/dev/stderr"
            failed = 1
        }
        END { exit failed }' "$output/packages.tsv" "$output/vendor-packages.tsv"
    stock_boot_files='
        find /boot /usr/lib/modules /usr/lib/firmware -type f \
            ! -path "/usr/lib/modules/*/vmlinuz" ! -path "/usr/lib/modules/*/initramfs.img" -print0 |
            LC_ALL=C sort -z | xargs -0 sha256sum
        find /boot /usr/lib/modules /usr/lib/firmware -type l -printf "%p -> %l\n" | LC_ALL=C sort
    '
    podman run --rm "$vendor_base" bash -euo pipefail -c "$stock_boot_files" > "$output/vendor-boot-files.sha256"
    podman run --rm "$image" bash -euo pipefail -c "$stock_boot_files" > "$output/boot-files.sha256"
    cmp "$output/vendor-boot-files.sha256" "$output/boot-files.sha256"
    podman run --rm "$image" sh -ec 'set -- /usr/lib/modules/*; test "$#" -eq 1; cmp /boot/Image "$1/vmlinuz"'
    podman push --digestfile "$output/image.digest" "$image" "oci:$output/$target.oci:$version"
    cat "$output/image.digest"
    exit
fi
if [[ $target != vm ]]; then
    git -C "$output/reference" apply --recount "$recipe_dir/orin-jetpack-7.2.1.patch"
    if [[ $target == orin-vendor ]]; then
        git -C "$output/reference" apply --recount "$recipe_dir/orin-vendor-rootfs.patch"
        install -m644 "$recipe_dir/orin-vendor-sysusers.conf" \
            "$output/reference/orin/system_files/usr/lib/sysusers.d/00-bootc-imagectl.lock.conf"
    fi
else
    git -C "$output/reference" apply --recount "$recipe_dir/vm.patch"
    install -Dm644 "$ssh_public_key" "$output/reference/orin/system_files/usr/share/bootc-poc/authorized_keys"
fi

podman build --platform linux/arm64 --target rootfs --tag "$rootfs" \
    --iidfile "$output/rootfs.iid" "${build_contexts[@]}" \
    --build-arg "VERSION=$version" "$output/reference/orin"
rootfs=$(<"$output/rootfs.iid")
podman run --rm \
    --mount "type=image,src=$rootfs,dst=/chunkah" \
    --volume "$output:/srv:Z" \
    --env "CHUNKAH_CONFIG_STR=$(podman image inspect "$rootfs")" \
    "$chunkah" build --max-layers 128 --source-date-epoch 0 --output oci:chunked
chunked=$(podman pull --quiet "oci:$output/chunked")
podman build --platform linux/arm64 "${build_contexts[@]}" --build-context "chunked=container-image://$chunked" \
    --build-arg "VERSION=$version" --iidfile "$output/image.iid" --tag "$image" "$output/reference/orin"
image=$(<"$output/image.iid")

podman run --rm "$image" bootc container lint --fatal-warnings
podman run --rm "$image" dpkg-query -W -f='${Package}\t${Version}\n' > "$output/packages.tsv"
if [[ $target != vm ]]; then
    grep -Fx $'nvidia-l4t-core\t39.2.1-20260806224157' "$output/packages.tsv"
    grep -Fx $'cuda-cudart-13-2\t13.2.86-1' "$output/packages.tsv"
    grep -Fx $'libcudnn9-cuda-13\t9.20.0.46-1' "$output/packages.tsv"
    grep -Fx $'tensorrt-libs\t10.16.2.10-1+cuda13.2' "$output/packages.tsv"
fi
if [[ $target == orin-vendor ]]; then
    grep -E '^linux-image-6\.8\.0-1036-nvidia-tegra[[:space:]]' "$output/packages.tsv"
    podman run --rm "$image" grep -F '# R39 (release), REVISION: 2.1,' /etc/nv_tegra_release
fi
podman run --rm "$image" sh -ec 'set -- /boot/EFI/Linux/*.efi; test "$#" -eq 1 && test -s "$1"'
podman push --digestfile "$output/image.digest" "$image" "oci:$output/$target.oci:$version"
cat "$output/image.digest"
