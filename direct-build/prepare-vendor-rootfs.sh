#!/usr/bin/env bash
set -euo pipefail

if [[ $(uname -s) != Linux || $(uname -m) != aarch64 ]]; then
    echo 'Run BSP preparation on ARM64 Linux with Podman.' >&2
    exit 1
fi

rootfs=$(realpath "${1:?Specify the NVIDIA R39.2.1 sample filesystem archive}")
bsp=$(realpath "${2:?Specify the NVIDIA R39.2.1 BSP archive}")
work=$(realpath "${3:?Specify a new build directory}")
image=${4:?Specify the local Podman tag to import or - to stream the prepared rootfs tar}
archive_epoch=${5:-}
stage_inputs=${6:-}
if [[ -n $archive_epoch && ! $archive_epoch =~ ^[0-9]+$ ]]; then
    printf 'The archive timestamp cutoff must be a Unix timestamp in seconds.\n' >&2
    exit 2
fi

printf '%s  %s\n' \
    9a991a4f94b09304d10a73c89da7d5feae11c303 "$rootfs" \
    8fe9a3ac9a98550b6077df450441599141ba47fb "$bsp" | sha1sum -c >&2

# NVIDIA's installer creates device nodes in its chroot, which requires a
# rootful container. The resulting archive can be packaged directly or
# imported into the calling user's image store.
installer=(podman)
if (( EUID != 0 )); then installer=(sudo -n podman); fi
stage_mount=()
if [[ -n $stage_inputs ]]; then
    if [[ $image != - ]]; then
        printf 'Staged assembly requires archive streaming.\n' >&2
        exit 2
    fi
    stage_mount=(--volume "$(realpath "$stage_inputs"):/stage-inputs:ro"
        --volume "$work:/stage-results:rw")
fi
if ! "${installer[@]}" run --rm --privileged --platform linux/arm64 \
    --volume "$rootfs:/input/rootfs.tbz2:ro" \
    --volume "$bsp:/input/bsp.tbz2:ro" \
    "${stage_mount[@]}" \
    docker.io/library/ubuntu:24.04@sha256:534baea6a22c03a63003dbc8dbe78fe34bc0d7e595d9a9dc9834884ff530eb55 \
    bash -euo pipefail -c '
        exec 3>&1 >&2
        export DEBIAN_FRONTEND=noninteractive
        apt-get update
        apt-get install -y --no-install-recommends bzip2 file qemu-user-static
        cd "$(mktemp -d)"
        tar -xpf /input/bsp.tbz2
        cd Linux_for_Tegra
        tar --xattrs --xattrs-include="*" --numeric-owner -xpf /input/rootfs.tbz2 -C rootfs
        ./apply_binaries.sh
        chroot rootfs dpkg-query -W nvidia-l4t-core nvidia-l4t-kernel
        if [[ -d /stage-inputs ]]; then
            bash /stage-inputs/stage-rootfs.sh "$PWD/rootfs"
        fi
        archive_options=()
        if [[ -n $1 ]]; then
            export LC_ALL=C
            # Drop installation-time log and timestamp churn without
            # changing older vendor mtimes or stripping extended attributes.
            archive_options=(--sort=name --format=pax --acls
                --pax-option="exthdr.name=%d/PaxHeaders/%f,delete=atime,delete=ctime"
                --clamp-mtime --mtime="@$1" --exclude=./var/log/dpkg.log)
        fi
        cd rootfs
        tar_options=(--xattrs --xattrs-include="*" --numeric-owner --one-file-system
            "${archive_options[@]}")
        pseudo_options=(--exclude=./dev --exclude=./proc --exclude=./sys --exclude=./run)
        if [[ -d /stage-inputs ]]; then
            # Keep hard links within one layer, including links whose targets
            # would otherwise be written by the second tar invocation.
            find . -xdev \( -path ./dev -o -path ./proc -o -path ./sys -o -path ./run \) -prune -o \
                ! -type d -links +1 -printf "%D:%i\t%p\0" |
                awk '\''BEGIN { RS = "\0"; FS = "\t" }
                    { path = substr($0, length($1) + 2) }
                    path ~ /^\.\/(var\/|usr\/lib\/modules\/[^/]+\/initramfs\.img$)/ { generated[$1] = 1; next }
                    { base[$1] = path }
                    END { for (inode in generated) if (inode in base) {
                        print "Hard link crosses the staged layer boundary: " base[inode] > "/dev/stderr"
                        failed = 1
                    }; exit failed }'\''
            # Retain the empty mount points for switch_root. Put generated
            # state and the bootc initramfs in a separate, updateable layer.
            tar "${tar_options[@]}" --exclude="./dev/*" --exclude="./proc/*" \
                --exclude="./sys/*" --exclude="./run/*" -cf - \
                ./dev ./proc ./run ./sys ./usr/lib/modules/*/initramfs.img ./var |
                gzip -n > /stage-results/generated.tar.gz
            tar_options+=(--exclude=./var "--exclude=./usr/lib/modules/*/initramfs.img")
        fi
        tar "${tar_options[@]}" "${pseudo_options[@]}" -cf - . >&3
    ' bash "$archive_epoch" 2>"$work/vendor-prep.log" | {
        if [[ $image == - ]]; then
            cat
        else
            podman import --arch arm64 --os linux - "$image"
        fi
    }; then
    tail -n 60 "$work/vendor-prep.log" >&2
    exit 1
fi
