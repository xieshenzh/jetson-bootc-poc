#!/usr/bin/env bash
# Shared by the in-pod Yocto Task and the SSH runner. Invoke from the checkout
# with KAS_WORK_DIR and KAS_BUILD_DIR set to run-specific directories.

yocto_build() {
    local config=$1 target=$2
    shift 2
    if [[ ! $config =~ ^[a-zA-Z0-9_][a-zA-Z0-9_./-]*\.ya?ml$ || ! -f $config ||
          ! $target =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.+-]*$ ]]; then
        printf 'Expected a kas YAML file and a BitBake target; got %s and %s\n' "$config" "$target" >&2
        return 2
    fi
    local host_path bitbake_args
    # kas resets PATH. Keep its BitBake first, then add the image or host tools.
    printf -v host_path '%q' "$PATH"
    printf -v bitbake_args ' %q' "$@" "$target"
    SHELL=/bin/bash kas shell "$config" -c "export PATH=\"\$PATH\":$host_path; exec bitbake$bitbake_args"
}

oci_manifest_digest() {
    local hash
    hash=$(set -o pipefail; skopeo inspect --raw "oci:$1" | sha256sum) || return
    printf 'sha256:%s\n' "${hash%% *}"
}
