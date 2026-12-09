#!/usr/bin/env bash
set -euo pipefail

image_a=$(realpath "${1:?Specify the Yocto A OCI layout}")
image_b=$(realpath "${2:?Specify the Yocto B OCI layout}")
output=${3:?Specify a new test output directory}
mkdir -m 700 -- "$output"
output=$(realpath "$output")
firmware=${AARCH64_EFI_DIR:-/usr/share/edk2/aarch64}
target=10.0.2.2:5550/jetson-poc/yocto:testing
registry=127.0.0.1${target#10.0.2.2}
disk="$output/disk.raw"
mount_dir="$output/target"
helpers="$output/helpers"
mkdir -- "$mount_dir" "$helpers"
digest_a=$(skopeo inspect --raw "oci:$image_a" | sha256sum)
digest_a=sha256:${digest_a%% *}
digest_b=$(skopeo inspect --raw "oci:$image_b" | sha256sum)
digest_b=sha256:${digest_b%% *}
[[ $digest_a != "$digest_b" ]]

detach_disk() {
    if [[ -n ${loop:-} ]]; then
        if mountpoint -q "$mount_dir/boot/efi"; then sudo -n umount "$mount_dir/boot/efi"; fi
        if mountpoint -q "$mount_dir"; then sudo -n umount "$mount_dir"; fi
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
    if [[ -n ${registry_id:-} ]]; then podman rm -f "$registry_id" >/dev/null; fi
}
trap cleanup EXIT

publish() {
    skopeo copy --preserve-digests --dest-tls-verify=false "oci:$1" "docker://$registry"
    [[ $(skopeo inspect --tls-verify=false --format '{{.Digest}}' "docker://$registry") == "$2" ]]
}

guest() {
    ssh -n -i "$output/id_ed25519" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=3 \
        -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$output/known_hosts" \
        -p 5532 root@127.0.0.1 "$@"
}

wait_for_boot() {
    local previous=${1:-} current deadline=$((SECONDS + 180))
    until current=$(guest cat /proc/sys/kernel/random/boot_id 2>"$output/ssh.log") && [[ $current != "$previous" ]]; do
        if ! kill -0 "$vm_pid" 2>/dev/null || (( SECONDS >= deadline )); then
            printf 'VM did not become reachable; see %s/{serial,qemu,ssh}.log\n' "$output" >&2
            return 1
        fi
        sleep 3
    done
}

check_boot() {
    guest bootc status --json > "$output/$1.json"
    python3 - "$output/$1.json" "$2" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as status_file:
    actual = json.load(status_file)["status"]["booted"]["image"]["imageDigest"]
if actual != sys.argv[2]:
    sys.exit(f"Booted digest {actual}, expected {sys.argv[2]}")
PY
    [[ $(guest cat /etc/chunked-bootc-version) == "$3" ]]
    printf '%s: booted %s (%s)\n' "$1" "$2" "$(guest uname -r)"
}

ssh-keygen -q -t ed25519 -N '' -f "$output/id_ed25519"
registry_id=$(podman run -d -p 127.0.0.1:5550:5000 docker.io/library/registry:2)
for attempt in {1..30}; do
    if curl -fsS http://127.0.0.1:5550/v2/ >/dev/null 2>&1; then break; fi
    sleep 1
done
publish "$image_a" "$digest_a"

truncate -s 4G "$disk"
sfdisk "$disk" >/dev/null <<'PARTITIONS'
label: gpt
name=esp, type=uefi, size=128M
name=sysroot, type=linux
PARTITIONS
loop=$(sudo -n losetup --find --partscan --show "$disk")
sudo -n mkfs.vfat "${loop}p1" >/dev/null
sudo -n mkfs.ext4 -q "${loop}p2"
sudo -n mount "${loop}p2" "$mount_dir"
sudo -n mkdir -p "$mount_dir/boot/efi"
sudo -n mount "${loop}p1" "$mount_dir/boot/efi"
uuid=$(sudo -n blkid -s UUID -o value "${loop}p2")

# Fedora GRUB's blscfg reads the live OSTree entries after each deployment.
cat > "$output/grub.cfg" <<EOF
set timeout=2
search --no-floppy --fs-uuid --set=root $uuid
set blsdir=/boot/loader/entries
function load_video { true; }
blscfg
EOF
grub2-mkstandalone -O arm64-efi --locales='' --fonts='' \
    --modules='part_gpt fat ext2 search_fs_uuid blscfg linux' \
    -o "$helpers/BOOTAA64.EFI" "boot/grub/grub.cfg=$output/grub.cfg"

# The minimal Yocto installer needs Fedora host utilities. Use the host loader
# and libraries together so the installer and target rootfs stay independent.
for utility in findmnt lsblk blkid fstrim fsfreeze sfdisk podman conmon crun; do
    printf '#!/bin/sh\nexec /host-lib/ld-linux-aarch64.so.1 --library-path /host-lib /host-bin/%s "$@"\n' \
        "$utility" > "$helpers/$utility"
done

# bootc 1.1 calls bootupctl on ARM64. For this disposable disk, install the
# prebuilt fallback loader only after checking the exact command and ESP.
cat > "$helpers/bootupctl" <<'EOF'
#!/bin/sh
set -eu
[ "$#" -eq 6 ]
[ "$1 $2 $3 $4" = 'backend install --write-uuid --device' ]
[ "$5" = "$TEST_DISK" ]
[ "$6" = /target ]
[ "$(findmnt -n -o SOURCE --mountpoint /target/boot/efi)" = "${5}p1" ]
mkdir -p /target/boot/efi/EFI/BOOT
cp /helpers/BOOTAA64.EFI /target/boot/efi/EFI/BOOT/BOOTAA64.EFI
EOF
chmod 755 "$helpers/"{findmnt,lsblk,blkid,fstrim,fsfreeze,sfdisk,podman,conmon,crun,bootupctl}

installer=$(sudo -n podman pull --quiet "oci:$image_a")
sudo -n podman run --rm --privileged --pid=host --security-opt label=disable \
    -v /dev:/dev -v /usr/bin:/host-bin:ro -v /lib64:/host-lib:ro \
    -v /lib/ld-linux-aarch64.so.1:/host-lib/ld-linux-aarch64.so.1:ro \
    -v /usr/libexec/podman:/usr/libexec/podman:ro -v "$mount_dir:/target:rbind" \
    -v "$helpers:/helpers:ro" -v "$image_a:/input:ro" \
    -e "TEST_DISK=$loop" -e PATH=/helpers:/usr/sbin:/usr/bin:/sbin:/bin "$installer" \
    bootc install to-filesystem --source-imgref oci:/input --target-imgref "$target" \
    --disable-selinux --generic-image --skip-finalize --skip-fetch-check \
    --karg console=ttyAMA0 --karg nokaslr /target

stateroot="$mount_dir/ostree/deploy/default"
sudo -n install -d -m700 "$stateroot/var/root" "$stateroot/var/root/.ssh"
sudo -n install -m600 "$output/id_ed25519.pub" "$stateroot/var/root/.ssh/authorized_keys"
for deployment in "$stateroot"/deploy/*/; do
    sudo -n install -d "$deployment/etc/containers"
    printf '[[registry]]\nlocation = "10.0.2.2:5550"\ninsecure = true\n' | \
        sudo -n tee "$deployment/etc/containers/registries.conf" >/dev/null
    # bootc uses Podman to prune images; the test kernel has no overlayfs.
    printf '[storage]\ndriver = "vfs"\n' | \
        sudo -n tee "$deployment/etc/containers/storage.conf" >/dev/null
    sudo -n sed -i '1i PermitRootLogin prohibit-password\nPasswordAuthentication no\nPermitEmptyPasswords no' \
        "$deployment/etc/ssh/sshd_config"
    sudo -n systemctl --root="$deployment" mask bootc-fetch-apply-updates.timer
    sudo -n systemctl --root="$deployment" enable systemd-networkd.service sshd.socket
done
detach_disk

cp "$firmware/vars-template-pflash.raw" "$output/efi-vars.raw"
# The Scarthgap QEMU kernel expects the virt device tree, not ACPI.
qemu-system-aarch64 -machine virt,acpi=off -accel tcg,thread=single -cpu max -smp 2 -m 2G \
    -drive "if=pflash,format=raw,readonly=on,file=$firmware/QEMU_EFI-silent-pflash.raw" \
    -drive "if=pflash,format=raw,file=$output/efi-vars.raw" -drive "if=virtio,format=raw,file=$disk" \
    -nic user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:5532-:22 \
    -display none -monitor none -serial "file:$output/serial.log" >"$output/qemu.log" 2>&1 &
vm_pid=$!

wait_for_boot
check_boot installed-a "$digest_a" a
guest 'printf "%s\n" persistence > /var/lib/bootc-poc-marker'
publish "$image_b" "$digest_b"
guest bootc upgrade
boot_id=$(guest cat /proc/sys/kernel/random/boot_id)
guest systemctl reboot || [[ $? == 255 ]]
wait_for_boot "$boot_id"
check_boot upgraded-b "$digest_b" b
[[ $(guest cat /var/lib/bootc-poc-marker) == persistence ]]

guest bootc rollback
boot_id=$(guest cat /proc/sys/kernel/random/boot_id)
guest systemctl reboot || [[ $? == 255 ]]
wait_for_boot "$boot_id"
check_boot rolled-back-a "$digest_a" a
[[ $(guest cat /var/lib/bootc-poc-marker) == persistence ]]
