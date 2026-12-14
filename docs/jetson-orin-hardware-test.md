# Build and test Jetson bootc on an Orin Nano Developer Kit

This handoff targets the **Jetson Orin Nano Developer Kit with NVMe**, the stock
Jetson Linux **R39.2.1 / JetPack 7.2.1** image, and the `jetson-orin-nano-devkit-nvme`
kas profile. Use these steps for that board and carrier; a different Orin module
or carrier needs its own boot configuration and hardware validation.

**Status:** The Yocto build and the blank-disk install, upgrade, and rollback
passed in ARM64 QEMU. A physical Jetson install has not been demonstrated.
The build produces an OCI layout, not a flashable disk. Section 6 describes the
remaining board-side integration and where to stop if it does not work.

## 1. Prepare the builder and hardware

- Use a native ARM64 Linux builder (Fedora 43 was used for the verified runs,
  inside an ARM64 Lima VM on a Mac). Use a Linux filesystem for builds and
  Podman storage, with room for intermediate images, two OCI layouts, and a
  QEMU disk; plan on at least 100 GiB free for a fresh build and test workspace.
- Install the [Yocto host dependencies for your distribution](https://docs.yoctoproject.org/ref-manual/system-requirements.html)
  and [kas](https://kas.readthedocs.io/), plus Podman, Git, Skopeo, and `jq`.
  The builder account needs working rootless Podman (including subordinate
  UID/GID mappings) and `sudo -n podman` for the NVIDIA BSP installer. The build
  needs network access to fetch source, base images, and packages. Run kas as
  the builder account, without `sudo`.
- For QEMU, install ARM64 QEMU and EDK2 firmware, Fedora's ARM64 GRUB tools
  with `blscfg`, OpenSSH, `dosfstools`, `util-linux`, and `nc` for the lifecycle
  test. The harness also uses noninteractive `sudo` for loopback setup and mounts.
- For the device, have known-good stock boot media, an **expendable NVMe SSD**
  for bootc (64 GB or larger recommended), the NVIDIA installer USB, a debug
  serial console or display and keyboard, and access to the test network.
  The [standard NVIDIA developer kit](https://docs.nvidia.com/jetson/orin-nano-devkit/user-guide/latest/hardware_layout.html#storage)
  ships without an SSD and has two NVMe slots: one M.2 2280 (PCIe 3.0 ×4) and
  one M.2 2230 (PCIe 3.0 ×2). **One NVMe SSD is enough if stock JetPack boots
  from microSD.** If stock occupies the 2280 slot and will stay installed, use
  a 2230 SSD for bootc. If the only SSD is already in use, see
  [Testing without a spare NVMe](#testing-without-a-spare-nvme).

### Testing without a spare NVMe

- **If the only NVMe must stay intact:** leave it alone. A developer kit with a
  microSD slot can boot stock R39.2.1 from a separate microSD card using the
  NVIDIA Jetson ISO on USB. This lets you verify firmware, serial access,
  networking, and GPU execution on stock. An experimental bootc deployment on
  microSD or USB would need its own supported boot path and bootc initramfs
  storage drivers; it would not validate this profile's NVMe boot path.
- **If the only NVMe can be erased:** first back up the entire SSD to separate
  storage and verify the backup is readable and that the restore procedure is
  available. Boot and verify a separate stock recovery environment (for example,
  stock R39.2.1 on microSD where supported), or verify the NVIDIA installer USB
  boots and can reinstall stock. With the disk owner's approval and a verified
  recovery path, treat the original SSD as the expendable target in section 6.
  The installer USB can reinstall stock; restoring the backup is what recovers
  the previous data and disk layout.
- **If neither option is available:** do the build and QEMU steps and capture the
  stock hardware baseline on the existing OS. Defer the on-device bootc install
  and report the NVMe test as not run.

## 2. Download, verify, and build

From the [JetPack 7.2.1 release page](https://developer.nvidia.com/embedded/jetpack/downloads/archive-7.2.1),
download the ARM64 Sample Root Filesystem and Driver Package (BSP). Keep the
original filenames and place both archives in `~/jetson-vendor-inputs-7.2.1`.
Verify them on the builder:

```bash
export JETSON_STOCK_INPUTS="$HOME/jetson-vendor-inputs-7.2.1"
(
  cd "$JETSON_STOCK_INPUTS" && sha1sum -c <<'EOF'
9a991a4f94b09304d10a73c89da7d5feae11c303  Tegra_Linux_Sample-Root-Filesystem_R39.2.1_aarch64.tbz2
8fe9a3ac9a98550b6077df450441599141ba47fb  Jetson_Linux_R39.2.1_aarch64.tbz2
EOF
)
```

From the repository root, run the following in Bash. Use a new location if the
build directory already contains an artifact you want to keep.

```bash
set -euo pipefail
export KAS_BUILD_DIR="$HOME/jetson-stock-build-a"
git rev-parse HEAD
kas build kas/orin-nano-stock-7.2.1.yml 2>&1 | tee "$HOME/jetson-stock-build-a.log"

deploy_rel=tmp/deploy/images/jetson-orin-nano-devkit-nvme/jetson-stock-bootc
artifact_a="$KAS_BUILD_DIR/$deploy_rel"
digest_a=$(cat "$artifact_a/image.digest")
test "sha256:$(skopeo inspect --raw "oci:$artifact_a/image.oci" | sha256sum | cut -d ' ' -f 1)" = "$digest_a"
skopeo inspect --config "oci:$artifact_a/image.oci" | jq -e '.os == "linux" and .architecture == "arm64"'
test ! -s "$artifact_a/dpkg-audit.log"
printf 'Verified image A: %s\n' "$digest_a"
```

Hand over the Git commit, the build log, and the **entire** `jetson-stock-bootc/`
deployment directory: `image.oci/` (including its blobs), `image.digest`, the
package inventories, boot payload checksums, and `dpkg-audit.log`. Record the
actual digest; rebuilds can have different digests. The recipe verifies the
NVIDIA archive hashes and compares the resulting kernel, original initramfs,
modules, firmware, and package versions with the BSP-applied baseline.

## 3. Run a QEMU preflight and prepare image B

From the repository root, use a fresh output directory for each run:

```bash
bash direct-build/test-stock-vm.sh "$artifact_a/image.oci" "$HOME/jetson-stock-qemu-a"
```

Append `--shell` for an authenticated root terminal after the automated checks.
For an upgrade test, build B in a second build directory, leaving A intact.
Verify B and make sure the manifest digests differ before testing both layouts:

```bash
(
  export KAS_BUILD_DIR="$HOME/jetson-stock-build-b"
  kas build kas/orin-nano-stock-7.2.1.yml 2>&1 | tee "$HOME/jetson-stock-build-b.log"
)
artifact_b="$HOME/jetson-stock-build-b/$deploy_rel"
digest_b=$(cat "$artifact_b/image.digest")
test "sha256:$(skopeo inspect --raw "oci:$artifact_b/image.oci" | sha256sum | cut -d ' ' -f 1)" = "$digest_b"
skopeo inspect --config "oci:$artifact_b/image.oci" | jq -e '.os == "linux" and .architecture == "arm64"'
test ! -s "$artifact_b/dpkg-audit.log"
test "$digest_a" != "$digest_b"
bash direct-build/test-stock-vm.sh "$artifact_a/image.oci" \
  "$HOME/jetson-stock-qemu-lifecycle" --lifecycle "$artifact_b/image.oci"
```

The harness checks SSH login, the booted digest, the stock kernel, JetPack
userspace version calls, and the A → B → A sequence with `/var` persistence.
The verified reference run used A
`sha256:9556bcec79aa7dd456b997c989ab609fb19445a56288fa24c344130f1547c234`
and B `sha256:19acfce4a852ec072cdb83c4934a922583fafce269925aa0bd58dada9a6f8a19`.
Use your own digests for the board test.

## 4. Establish a stock baseline on the Orin

1. Follow NVIDIA's [Orin Nano Quick Start](https://docs.nvidia.com/jetson/orin-nano-devkit/user-guide/latest/quick_start.html).
   Check the Jetson UEFI/QSPI firmware first. Use NVIDIA's JetPack 6.x firmware
   path if required, then the R39.2.1 Jetson ISO on **USB** to install stock
   Jetson Linux. The installer can update QSPI and erases its selected target;
   follow the stock firmware procedure before experimenting with bootc.
2. Boot stock Jetson Linux and complete first-login setup. Record the board and
   carrier model, UEFI/QSPI version, and Secure Boot state. Save the serial boot
   log and the output of `uname -r`, `cat /etc/nv_tegra_release`,
   `cat /proc/cmdline`, `lsblk -f`, and `ip -br address`. Confirm NVMe and
   networking work. Keep this known-good disk available for recovery.
3. Follow NVIDIA's [CUDA setup guide](https://docs.nvidia.com/jetson/orin-nano-devkit/user-guide/latest/setup_cuda.html)
   and build ARM64 CUDA samples `deviceQuery` and `vectorAdd` for Orin (SM 8.7)
   using a compatible CUDA 13.2 toolkit. Run both on stock and save the output.
   Keep the binaries for the bootc test; the stock bootc profile includes selected
   runtime libraries and does not provide a full CUDA development environment.

## 5. Make image A available to the device

Keep the OCI artifacts on the test network. For lifecycle testing, use a
private TLS registry reachable from both the builder and the Orin. Configure
trust and pull access on the device with the team's normal registry setup.
Replace the example registry address below. Preserve the digest and keep A's
tag unchanged until the board has booted A:

```bash
image_ref=registry.lab.example/jetson/stock:orin-test
skopeo copy --preserve-digests "oci:$artifact_a/image.oci" "docker://$image_ref"
test "sha256:$(skopeo inspect --raw "docker://$image_ref" | sha256sum | cut -d ' ' -f 1)" = "$digest_a"
```

Also copy or make the local OCI layout available to the ARM64 install host for
section 6. Do not include registry credentials, private keys, or NVIDIA source
archives in the project handoff.

## 6. Install on a spare NVMe and integrate the Jetson boot path

The following is a **hardware bring-up procedure**, not a tested flash recipe.
The [QEMU installer](../direct-build/test-stock-vm.sh) is the working reference
for the OSTree deployment, EFI/BLS layout, and separate bootc initramfs. Do not
run it against device storage; it creates its own virtual disk.

1. On an ARM64 Linux install host with rootful Podman, connect the spare SSD
   (an NVMe enclosure is fine). Use `lsblk -o NAME,SIZE,MODEL,SERIAL,FSTYPE,MOUNTPOINTS`
   to identify it by model and serial before writing anything. Disconnect the
   known-good disk if possible. For a standalone test disk, prepare a GPT with
   a FAT32 EFI System Partition and an ext4 sysroot. Mount the sysroot at a
   dedicated mountpoint, for example `/mnt/jetson-bootc`, and the ESP below it
   at `/mnt/jetson-bootc/boot/efi`. Use `findmnt` to verify both sources refer
   to the spare SSD. The two-partition layout is the QEMU reference; a
   Jetson-specific boot path may require additional partition layout work.
2. Deploy A with the same offline install approach used in QEMU. Set `oci_a`
   to the absolute path of the verified `image.oci` directory on the install
   host and `image_ref` to the private tag from section 5. Run in Bash:

   ```bash
   set -euo pipefail
   oci_a=/absolute/path/to/image.oci
   image_ref=registry.lab.example/jetson/stock:orin-test
   target=/mnt/jetson-bootc
   findmnt --mountpoint "$target"
   findmnt --mountpoint "$target/boot/efi"
   installer=$(sudo podman pull --quiet "oci:$oci_a")
   sudo podman run --rm --privileged --pid=host --network=none \
     --security-opt label=disable -v /dev:/dev -v "$target:/target:rbind" \
     -v "$oci_a:/input:ro" "$installer" \
     bootc install to-filesystem --source-imgref oci:/input \
       --target-imgref "$image_ref" --disable-selinux --generic-image \
       --skip-finalize --skip-fetch-check --bootloader none /target \
     2>&1 | tee "$HOME/jetson-bootc-install.log"
   sudo cat "$target"/boot/loader/entries/*.conf
   ```

   The install imports the local OCI and records the registry tag for future
   upgrades. It does not install an EFI loader or configure NVIDIA firmware.
3. **Integrate an EFI loader accepted by the board's UEFI policy.** Use the
   known-good NVIDIA boot as the reference for board DTB and overlay handoff,
   console, and board-specific kernel arguments. Have the loader discover the
   installed OSTree BLS entries under `/boot/loader/entries`, select the current
   deployment, and load its stock Tegra kernel and **bootc-generated initramfs**.
   Preserve the entry's generated root and `ostree=` arguments; merge only the
   board settings needed for the target. The original NVIDIA initramfs is still
   included in the image, but the bootc entry uses the initramfs with OSTree
   root setup. The harness shows how a BLS-aware ARM64 GRUB loader can find
   these entries in QEMU. It does not establish DTB or overlay handoff on
   Jetson. Do not carry over QEMU's `ttyAMA0`/PL011 settings, service masks,
   network configuration, or keys. A static EFI entry can be used for first
   boot diagnostics only; it cannot validate bootc upgrade and rollback unless
   the bootloader follows the deployment selected by OSTree.
4. Before the first boot, provision a test admin login in the installed
   deployment and enable the appropriate board console getty, or provision
   key-only SSH and networking for the actual Ethernet interface. The image
   defaults to `multi-user.target` and has no QEMU test credentials. Verify the
   chosen login method is part of the installed configuration. Unmount both
   filesystems before moving the disk, then select the spare SSD in Jetson's
   UEFI Boot Manager and capture the serial output from power-on.

If the loader cannot reach the kernel, or the kernel cannot mount the OSTree
sysroot, stop here and save the serial log, disk layout, BLS entry, and chosen
EFI loader/DTB configuration. Boot the stock disk to continue diagnosis. A
successful `bootc install` alone does not pass the hardware boot test.

## 7. Verify the installed OS, GPU, and lifecycle

On the running **bootc device**, capture these checks:

```bash
uname -r
head -n1 /etc/nv_tegra_release
systemctl is-active multi-user.target
sudo bootc status --json | jq -er '.status.booted.image.imageDigest'
sudo ostree admin status
findmnt -o TARGET,SOURCE,FSTYPE,OPTIONS /boot
lsblk -f
ip -br address
dpkg-query -W nvidia-l4t-kernel nvidia-l4t-kernel-nvgpu \
  nvidia-l4t-firmware-nvgpu cuda-cudart-13-2 libcudnn9-cuda-13 tensorrt-libs
dpkg --audit
systemctl --failed --no-pager
sudo journalctl -k -b | grep -Ei 'nvgpu|firmware|nvme'
```

Expect `6.8.12-1021-tegra`, Jetson Linux R39.2.1, the digest for A, and the ext4
NVMe deployment. Confirm device networking works and investigate any failed
units against the stock baseline. Run the same `deviceQuery` and `vectorAdd`
binaries from section 4. Require CUDA to enumerate the GPU and a GPU kernel to
run successfully. Record any board I/O the project needs (such as camera or
display) as a separate check.

1. On A, write a marker: `printf 'orin-nvme-test\n' | sudo tee /var/bootc-handoff-marker`.
2. On the builder, publish B to the **same** private tag using the `skopeo copy`
   command in section 5 with `artifact_b`. Verify the tag resolves to `digest_b`.
3. On the device, run `sudo bootc upgrade` and check the staged digest with
   `sudo bootc status`. Reboot, check that the **booted** digest is B, read
   `/var/bootc-handoff-marker`, and repeat the GPU smoke test.
4. Run `sudo bootc rollback`, reboot, and verify the **booted** digest is A and
   the marker still reads `orin-nvme-test`. This rollback tests OS deployment
   selection; it does not roll back Jetson QSPI firmware.

Return the board/carrier and firmware details, source commit, A/B digests,
stock and bootc serial logs, install log, per-boot `bootc status --json`, and
GPU sample output. Report cold boot, GPU execution, upgrade, rollback, and
`/var` persistence separately as pass, fail, or not run.
