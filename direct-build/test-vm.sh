#!/usr/bin/env bash
set -euo pipefail

image_a=$(realpath "${1:?Specify the VM A build directory}")
image_b=$(realpath "${2:?Specify the VM B build directory}")
key=$(realpath "${3:?Specify the VM SSH private key}")
output=${4:?Specify a new test output directory}
mkdir -- "$output"
output=$(cd -- "$output" && pwd)
firmware=${AARCH64_EFI_DIR:-/usr/share/edk2/aarch64}
target=10.0.2.2:5500/jetson-poc/vm:testing
registry=${target#10.0.2.2}
registry=127.0.0.1$registry
digest_a=$(<"$image_a/image.digest")
digest_b=$(<"$image_b/image.digest")
[[ $digest_a != "$digest_b" ]]

cleanup() {
    if [[ -n ${vm_pid:-} ]]; then
        kill "$vm_pid" 2>/dev/null || true
        wait "$vm_pid" 2>/dev/null || true
    fi
    if [[ -n ${registry_id:-} ]]; then
        podman rm -f "$registry_id" >/dev/null
    fi
}
trap cleanup EXIT

publish() {
    skopeo copy --preserve-digests --dest-tls-verify=false "$1" "docker://$registry"
    [[ $(skopeo inspect --tls-verify=false --format '{{.Digest}}' "docker://$registry") == "$2" ]]
}

guest() {
    ssh -i "$key" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=3 \
        -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$output/known_hosts" \
        -p 5522 ubuntu@127.0.0.1 "$@"
}

wait_for_boot() {
    local previous=${1:-} current
    local deadline=$((SECONDS + 600))
    until current=$(guest cat /proc/sys/kernel/random/boot_id 2>/dev/null) && [[ $current != "$previous" ]]; do
        if ! kill -0 "$vm_pid" 2>/dev/null || (( SECONDS >= deadline )); then
            echo "VM did not become reachable; see $output/serial.log and $output/qemu.log" >&2
            return 1
        fi
        sleep 5
    done
}

check_boot() {
    guest sudo bootc status --json > "$output/$1.json"
    python3 - "$output/$1.json" "$2" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as status_file:
    actual = json.load(status_file)["status"]["booted"]["image"]["imageDigest"]
if actual != sys.argv[2]:
    sys.exit(f"Booted digest {actual}, expected {sys.argv[2]}")
PY
    [[ $(guest cat /usr/lib/bootc-poc-version) == "$3" ]]
    printf '%s: booted %s\n' "$1" "$2"
}

registry_id=$(podman run -d -p 127.0.0.1:5500:5000 docker.io/library/registry:2)
for attempt in {1..30}; do
    if curl -fsS http://127.0.0.1:5500/v2/ >/dev/null 2>&1; then
        break
    fi
    sleep 1
done
publish "oci:$image_a/vm.oci:a" "$digest_a"

truncate -s 16G "$output/disk.raw"
sudo podman pull --tls-verify=false "docker://$registry"
sudo podman run --rm --privileged --pid=host --security-opt label=disable \
    --volume /dev:/dev --volume "$output:/output" --volume "$image_a/vm.oci:/input:ro" \
    "$registry" bootc install to-disk --composefs-backend \
    --source-imgref oci:/input:a --target-imgref "$target" --skip-fetch-check \
    --via-loopback /output/disk.raw

cp "$firmware/vars-template-pflash.raw" "$output/efi-vars.raw"
qemu-system-aarch64 -machine virt -cpu cortex-a72 -smp 4 -m 4G \
    -drive "if=pflash,format=raw,readonly=on,file=$firmware/QEMU_EFI-pflash.raw" \
    -drive "if=pflash,format=raw,file=$output/efi-vars.raw" \
    -drive "if=virtio,format=raw,file=$output/disk.raw" \
    -nic user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:5522-:22 \
    -display none -monitor none -serial "file:$output/serial.log" >"$output/qemu.log" 2>&1 &
vm_pid=$!

wait_for_boot
check_boot installed-a "$digest_a" a
guest 'sudo install -d /var/lib/bootc-poc && printf "%s\n" persistence | sudo tee /var/lib/bootc-poc/marker'
publish "oci:$image_b/vm.oci:b" "$digest_b"

guest sudo bootc upgrade
boot_id=$(guest cat /proc/sys/kernel/random/boot_id)
guest sudo systemctl reboot || [[ $? == 255 ]]
wait_for_boot "$boot_id"
check_boot upgraded-b "$digest_b" b
[[ $(guest sudo cat /var/lib/bootc-poc/marker) == persistence ]]

guest sudo bootc rollback
boot_id=$(guest cat /proc/sys/kernel/random/boot_id)
guest sudo systemctl reboot || [[ $? == 255 ]]
wait_for_boot "$boot_id"
check_boot rolled-back-a "$digest_a" a
[[ $(guest sudo cat /var/lib/bootc-poc/marker) == persistence ]]
printf 'Verified install, upgrade, and rollback: %s -> %s -> %s\n' "$digest_a" "$digest_b" "$digest_a"
