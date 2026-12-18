#!/usr/bin/env bash
set -euo pipefail

image=$(realpath "${1:?Specify the orin-stock OCI layout}")
output=${2:?Specify a new test output directory}
mode=${3:---check}
verifier=$(dirname -- "${BASH_SOURCE[0]}")/../scripts/verify-bootc-oci.py
image_ref=localhost/jetson-stock:testing
disk_size=24G
case "$mode" in
    --check|--shell) ;;
    --lifecycle)
        if ! command -v nc >/dev/null; then
            printf 'The lifecycle test requires nc on the builder.\n' >&2
            exit 1
        fi
        update=$(realpath "${4:?Specify the update OCI layout}")
        registry=127.0.0.1:5550
        guest_registry=10.0.2.100:5550
        image_ref=$guest_registry/jetson-stock:testing
        disk_size=32G
        ;;
    *) printf 'Use --check, --shell, or --lifecycle UPDATE_OCI.\n' >&2; exit 2 ;;
esac
if [[ $mode == --lifecycle ]]; then
    comparison=$(python3 "$verifier" "$image" --platform linux/arm64 --compare "$update")
    read -r digest update_digest < <(python3 -c '
import json, sys
report = json.load(sys.stdin)
print(report["baseline"]["manifest_digest"], report["candidate"]["manifest_digest"])
' <<<"$comparison")
else
    digest=$(python3 "$verifier" "$image" --platform linux/arm64)
fi
if [[ ${update_digest:-} == "$digest" ]]; then
    printf 'Lifecycle validation requires two distinct OCI digests.\n' >&2
    exit 2
fi
ssh_port=${QEMU_SSH_PORT:-5542}
if [[ ! $ssh_port =~ ^[1-9][0-9]{0,4}$ ]] || (( ssh_port < 1024 || ssh_port > 65535 )); then
    printf 'QEMU_SSH_PORT must be between 1024 and 65535.\n' >&2
    exit 2
fi
boot_timeout=${QEMU_BOOT_TIMEOUT:-600}
if [[ ! $boot_timeout =~ ^[1-9][0-9]{0,4}$ ]]; then
    printf 'QEMU_BOOT_TIMEOUT must be a positive number of seconds (up to 99999).\n' >&2
    exit 2
fi
mkdir -m 700 -- "$output"
output=$(realpath "$output")
if [[ $mode == --lifecycle ]]; then
    printf '%s\n' "$comparison" >"$output/layer-comparison.json"
fi
firmware=${AARCH64_EFI_DIR:-/usr/share/edk2/aarch64}
disk="$output/disk.raw"
target="$output/target"
mkdir -- "$target"

detach_disk() {
    if [[ -n ${loop:-} ]]; then
        if mountpoint -q "$target/boot/efi"; then sudo -n umount "$target/boot/efi"; fi
        if mountpoint -q "$target"; then sudo -n umount "$target"; fi
        sudo -n losetup -d "$loop"
        loop=
    fi
}
cleanup() {
    if [[ -n ${vm_pid:-} ]]; then
        kill "$vm_pid" 2>/dev/null || true
        wait "$vm_pid" 2>/dev/null || true
    fi
    detach_disk
    if [[ -n ${registry_id:-} ]]; then
        podman logs "$registry_id" >"$output/registry.log" 2>&1 || true
        podman rm -f "$registry_id" >/dev/null
    fi
}
trap cleanup EXIT

truncate -s "$disk_size" "$disk"
sfdisk "$disk" >/dev/null <<'PARTITIONS'
label: gpt
name=esp, type=uefi, size=128M
name=sysroot, type=linux
PARTITIONS
loop=$(sudo -n losetup --find --partscan --show "$disk")
sudo -n mkfs.vfat "${loop}p1" >/dev/null
sudo -n mkfs.ext4 -q "${loop}p2"
sudo -n mount "${loop}p2" "$target"
sudo -n mkdir -p "$target/boot/efi"
sudo -n mount "${loop}p1" "$target/boot/efi"
uuid=$(sudo -n blkid -s UUID -o value "${loop}p2")

installer=$(sudo -n podman pull --quiet "oci:$image")
sudo -n podman run --rm --privileged --pid=host --network=none --security-opt label=disable \
    -v /dev:/dev -v "$target:/target:rbind" -v "$image:/input:ro" "$installer" \
    bootc install to-filesystem --source-imgref oci:/input --target-imgref "$image_ref" \
    --disable-selinux --generic-image --skip-finalize --skip-fetch-check --bootloader none \
    --karg console=ttyAMA0,115200 --karg earlycon=pl011,0x09000000 --karg nokaslr /target \
    2>&1 | tee "$output/install.log"

# QEMU-only EFI adapter. Read the OSTree BLS entry from the installed disk.
cat > "$output/grub.cfg" <<EOF
set timeout=1
search --no-floppy --fs-uuid --set=root $uuid
set blsdir=/boot/loader/entries
function load_video { true; }
blscfg
EOF
grub2-mkstandalone -O arm64-efi --locales='' --fonts='' \
    --modules='part_gpt fat ext2 search_fs_uuid blscfg linux' \
    -o "$output/BOOTAA64.EFI" "boot/grub/grub.cfg=$output/grub.cfg"
sudo -n install -Dm644 "$output/BOOTAA64.EFI" "$target/boot/efi/EFI/BOOT/BOOTAA64.EFI"
sudo -n cat "$target"/boot/loader/entries/*.conf > "$output/installed-entry.conf"
kernel_path=$(awk '$1 == "linux" { print $2 }' "$output/installed-entry.conf")
installed_kernel=$(sudo -n sha256sum "$target$kernel_path")
image_kernel=$(sudo -n podman run --rm "$installer" sha256sum /boot/Image)
[[ ${installed_kernel%% *} == "${image_kernel%% *}" ]]
kernel_release=${kernel_path##*/vmlinuz-}

# Configure SSH and skip hardware-only startup jobs on this disposable disk.
deployment=("$target"/ostree/deploy/default/deploy/*/)
[[ ${#deployment[@]} -eq 1 && -d ${deployment[0]} ]]
sudo -n test -d "${deployment[0]}opt/nvidia"
etc=${deployment[0]}etc
ssh-keygen -q -t ed25519 -N '' -f "$output/id_ed25519"
sudo -n ssh-keygen -A -f "${deployment[0]}"
{
    printf '[127.0.0.1]:%s ' "$ssh_port"
    sudo -n cat "$etc/ssh/ssh_host_ed25519_key.pub"
} > "$output/known_hosts"
sudo -n install -m644 "$output/id_ed25519.pub" "$etc/ssh/stock-qemu-authorized-key"
sudo -n tee "$etc/ssh/sshd_config.d/00-stock-qemu.conf" >/dev/null <<'SSH'
PermitRootLogin prohibit-password
PasswordAuthentication no
KbdInteractiveAuthentication no
AuthorizedKeysFile /etc/ssh/stock-qemu-authorized-key
AllowUsers root
SSH
sudo -n touch "$etc/cloud/cloud-init.disabled"
sudo -n tee "$etc/netplan/99-stock-qemu.yaml" >/dev/null <<'NETPLAN'
network:
  version: 2
  renderer: networkd
  ethernets:
    qemu-uplink:
      match:
        macaddress: '52:54:00:12:34:56'
      addresses: [10.0.2.15/24]
NETPLAN
sudo -n chmod 600 "$etc/netplan/99-stock-qemu.yaml"
sudo -n systemctl --root="${deployment[0]}" mask NetworkManager.service serial-getty@ttyGS0.service
sudo -n systemctl --root="${deployment[0]}" enable ssh.socket systemd-networkd.service
if [[ $mode == --lifecycle ]]; then
    sudo -n install -d "$etc/containers/registries.conf.d"
    printf '[[registry]]\nlocation = "%s"\ninsecure = true\n' "$guest_registry" | \
        sudo -n tee "$etc/containers/registries.conf.d/99-stock-qemu.conf" >/dev/null
    sudo -n systemctl --root="${deployment[0]}" mask bootc-fetch-apply-updates.timer
fi
# NVIDIA units may live in /etc, so use drop-ins rather than masking them.
for unit in nv-load-display-modules.service nv-l4t-usb-device-mode.service \
    nv-tee-supplicant.service nv-ftpm-device-provision.service nv-power-adapter-check.service \
    nvargus-daemon.service nvpmodel.service snapd.seeded.service; do
    dropin="$etc/systemd/system/$unit.d"
    sudo -n install -d "$dropin"
    printf '[Unit]\nConditionPathExists=!/etc/ssh/stock-qemu-authorized-key\n' | \
        sudo -n tee "$dropin/99-stock-qemu.conf" >/dev/null
done
detach_disk

cp "$firmware/vars-template-pflash.raw" "$output/efi-vars.raw"
network="user,restrict=on,model=virtio-net-pci,mac=52:54:00:12:34:56,hostfwd=tcp:127.0.0.1:$ssh_port-10.0.2.15:22"
if [[ $mode == --lifecycle ]]; then
    # Give the isolated guest a TCP connection to the builder's loopback registry.
    network+=",guestfwd=tcp:$guest_registry-cmd:nc 127.0.0.1 5550"
fi
qemu-system-aarch64 -machine virt,acpi=off -accel tcg -cpu max -smp 4 -m 4G \
    -drive "if=pflash,format=raw,readonly=on,file=$firmware/QEMU_EFI-silent-pflash.raw" \
    -drive "if=pflash,format=raw,file=$output/efi-vars.raw" \
    -drive "if=none,format=raw,id=jetson,file=$disk" -device nvme,drive=jetson,serial=jetson-qemu \
    -nic "$network" \
    -display none -monitor none -serial "file:$output/serial.log" >"$output/qemu.log" 2>&1 &
vm_pid=$!

guest_ssh=(ssh -i "$output/id_ed25519" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=3
    -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$output/known_hosts" -p "$ssh_port")
guest() { "${guest_ssh[@]}" "$@"; }

wait_for_boot() {
    local phase=$1 previous=${2:-} current start=$SECONDS deadline=$((SECONDS + boot_timeout))
    printf 'Waiting for %s boot (up to %ss)\n' "$phase" "$boot_timeout"
    until current=$(timeout 15 "${guest_ssh[@]}" -n root@127.0.0.1 \
        'systemctl is-active --quiet multi-user.target && cat /proc/sys/kernel/random/boot_id' \
        2>"$output/$phase-ssh.log") && [[ -n $current && $current != "$previous" ]]; do
        if ! kill -0 "$vm_pid" 2>/dev/null || (( SECONDS >= deadline )); then
            timeout 15 "${guest_ssh[@]}" -n root@127.0.0.1 'systemctl list-jobs; systemctl --failed' \
                >"$output/$phase-systemd.log" 2>&1 || true
            printf 'VM did not reach multi-user over SSH during %s; see %s/{serial,qemu,%s-ssh,%s-systemd}.log\n' \
                "$phase" "$output" "$phase" "$phase" >&2
            exit 1
        fi
        sleep 3
    done
    printf '%s\t%s\t%s\n' "$phase" "$current" "$((SECONDS - start))" >>"$output/boot-phases.tsv"
}

check_boot() {
    guest -n root@127.0.0.1 bootc status --json > "$output/$1.json"
    python3 - "$output/$1.json" "$2" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as status_file:
    booted = json.load(status_file)["status"]["booted"]
if not booted or booted["ostree"] is None or booted["image"]["imageDigest"] != sys.argv[2]:
    sys.exit(f"Expected booted OSTree image {sys.argv[2]}; got {booted}")
PY
    [[ $(guest -n root@127.0.0.1 uname -r) == "$kernel_release" ]]
}

reboot_guest() {
    local previous
    previous=$(guest -n root@127.0.0.1 cat /proc/sys/kernel/random/boot_id)
    guest -n root@127.0.0.1 systemctl --no-block reboot || [[ $? == 255 ]]
    wait_for_boot "$1" "$previous"
}

printf 'phase\tboot_id\twait_seconds\n' >"$output/boot-phases.tsv"
wait_for_boot install
check_boot bootc-status "$digest"
guest -n -tt root@127.0.0.1 'test -t 0 && test -t 1'
guest -n root@127.0.0.1 'set -e; id; uname -r; cat /etc/nv_tegra_release
    ostree admin status
    findmnt -o TARGET,SOURCE,FSTYPE,OPTIONS /boot
    dpkg-query -W nvidia-l4t-kernel cuda-cudart-13-2 libcudnn9-cuda-13 tensorrt-libs
    systemctl --failed --no-pager' | tee "$output/guest-validation.log"
guest root@127.0.0.1 python3 - <<'PY' | tee "$output/jetpack-runtime.log"
import ctypes

cuda = ctypes.CDLL("libcudart.so.13")
version = ctypes.c_int()
result = cuda.cudaRuntimeGetVersion(ctypes.byref(version))
if result != 0 or version.value != 13020:
    raise SystemExit(f"Unexpected CUDA runtime version: {version.value} (return code {result})")
print(f"cudaRuntimeGetVersion: {version.value}")

cudnn = ctypes.CDLL("libcudnn.so.9")
cudnn.cudnnGetVersion.restype = ctypes.c_size_t
version = cudnn.cudnnGetVersion()
if version != 92000:
    raise SystemExit(f"Unexpected cuDNN runtime version: {version}")
print(f"cudnnGetVersion: {version}")

tensorrt = ctypes.CDLL("libnvinfer.so.10")
version = tensorrt.getInferLibVersion()
if version != 101602:
    raise SystemExit(f"Unexpected TensorRT runtime version: {version}")
print(f"getInferLibVersion: {version}")
PY
guest root@127.0.0.1 sh -se <<'GUEST' | tee "$output/container-runtime.log"
work=$(mktemp -d /var/tmp/stock-qemu.XXXXXXXX)
cleanup() {
    if [ -n "${image:-}" ]; then podman rmi "$image" || true; fi
    rm -f "$work/busybox" "$work/rootfs.tar" "$work/image.oci"
    rmdir "$work"
}
trap cleanup EXIT
cp /usr/bin/busybox "$work/"
tar -C "$work" -cf "$work/rootfs.tar" busybox
image=$(podman import "$work/rootfs.tar")
result=$(podman run --rm --network=none "$image" /busybox echo BOOTC_CONTAINER_OK)
test "$result" = BOOTC_CONTAINER_OK
printf '%s\n' "$result"
podman save --format oci-archive -o "$work/image.oci" "$image"
architecture=$(skopeo inspect --format '{{.Architecture}}' "oci-archive:$work/image.oci")
test "$architecture" = arm64
printf 'Skopeo inspected the exported %s OCI image\n' "$architecture"
GUEST
printf 'Stock-kernel QEMU SSH login and boot verified: %s\n' "$digest"
if [[ $mode == --lifecycle ]]; then
    registry_id=$(podman run --rm -d -p "$registry:5000" docker.io/library/registry:2)
    for attempt in {1..30}; do
        if curl -fsS "http://$registry/v2/" >/dev/null 2>&1; then break; fi
        sleep 1
    done
    registry_ref="$registry/${image_ref#*/}"
    skopeo copy --preserve-digests --dest-tls-verify=false "oci:$update" "docker://$registry_ref"
    [[ $(skopeo inspect --tls-verify=false --format '{{.Digest}}' "docker://$registry_ref") == "$update_digest" ]]
    guest -n root@127.0.0.1 curl -fsS --max-time 10 "http://$guest_registry/v2/" > /dev/null
    guest -n root@127.0.0.1 'printf "%s\n" persistence > /var/lib/bootc-poc-marker'
    guest -n root@127.0.0.1 bootc upgrade 2>&1 | tee "$output/upgrade.log"
    reboot_guest upgrade
    check_boot upgraded-b "$update_digest"
    [[ $(guest -n root@127.0.0.1 cat /var/lib/bootc-poc-marker) == persistence ]]
    guest -n root@127.0.0.1 bootc rollback 2>&1 | tee "$output/rollback.log"
    reboot_guest rollback
    check_boot rolled-back-a "$digest"
    [[ $(guest -n root@127.0.0.1 cat /var/lib/bootc-poc-marker) == persistence ]]
    printf 'Stock upgrade and rollback verified with persistent /var: %s -> %s -> %s\n' "$digest" "$update_digest" "$digest"
fi
shell_status=0
if [[ $mode == --shell ]]; then
    guest -tt root@127.0.0.1 || shell_status=$?
fi
guest -n root@127.0.0.1 systemctl --no-block poweroff || [[ $? == 255 ]]
# Allow for systemd's 90-second service stop timeout, then clean up the VM.
timeout 120 tail --pid="$vm_pid" -f /dev/null
wait "$vm_pid"
vm_pid=
exit "$shell_status"
