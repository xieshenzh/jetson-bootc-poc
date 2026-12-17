# Build and test Jetson bootc on an Orin Nano Developer Kit

This handoff targets the **Jetson Orin Nano Developer Kit with NVMe**, the stock
Jetson Linux **R39.2.1 / JetPack 7.2.1** image, and the `jetson-orin-nano-devkit-nvme`
kas profile. Use these steps for that board and carrier; a different Orin module
or carrier needs its own boot configuration and hardware validation. The older
**Jetson Nano** (Tegra X1) is a different board and is outside this image's scope.

**Handover workflow:** Build the stock OCI with kas/BitBake in a local ARM64
Linux VM, repack it with Chunkah, and boot the repacked layout in QEMU in that
same VM. Publish the verified digest to a private registry for the physical
device test. This workflow can be completed without Tekton or EC2.

**Status:** The local unchunked stock build, install, upgrade, and rollback
passed. The exact Chunkah artifact from Tekton PipelineRun
`jetson-stock-chunked-mr8xc` (`sha256:d1f7738281abb550c0e6c8ccdc207226a62b738faf9716519ae3bc41546af7ce`)
passed a blank-NVMe QEMU install, authenticated SSH, and JetPack userspace
checks on the separate EC2 tester. That tester also verified a Chunkah upgrade
and rollback with persistent `/var`. Physical Jetson boot and Red Hat Edge
Manager enrollment and updates remain unverified. If the board does not
already have a working Jetson bootc installation, start with [initial
provisioning](#6-install-on-a-spare-nvme-and-integrate-the-jetson-boot-path).
Use [Red Hat Edge Manager](#51-deploy-with-red-hat-edge-manager) for subsequent
deployments to an enrolled bootc device.

## 1. Prepare the local ARM64 build VM and Jetson hardware

- Use a native ARM64 Linux VM on an ARM64 host. The verified runs used Fedora
  43 in a Lima VM on an Apple Silicon Mac. Run the build and QEMU commands
  inside the VM. Keep the checkout, NVIDIA inputs, build directories, Podman
  storage, and QEMU disks on the VM's Linux filesystem, such as under its home
  directory. Plan on at least 100 GiB free for a fresh build and test workspace.
- Install the [Yocto host dependencies for your distribution](https://docs.yoctoproject.org/ref-manual/system-requirements.html)
  and [kas](https://kas.readthedocs.io/), plus Git, Skopeo, `jq`, and Podman
  with build contexts and `--mount type=image` support (verified with Podman 5.4.2 and 6.1.3).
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

## 2. Download, verify, build, and repack in the local VM

From the [JetPack 7.2.1 release page](https://developer.nvidia.com/embedded/jetpack/downloads/archive-7.2.1),
download the ARM64 Sample Root Filesystem and Driver Package (BSP). Keep the
original filenames and place both archives in `~/jetson-vendor-inputs-7.2.1`.
Verify them inside the VM:

```bash
export JETSON_STOCK_INPUTS="$HOME/jetson-vendor-inputs-7.2.1"
(
  cd "$JETSON_STOCK_INPUTS" && sha1sum -c <<'EOF'
9a991a4f94b09304d10a73c89da7d5feae11c303  Tegra_Linux_Sample-Root-Filesystem_R39.2.1_aarch64.tbz2
8fe9a3ac9a98550b6077df450441599141ba47fb  Jetson_Linux_R39.2.1_aarch64.tbz2
EOF
)
```

From the repository root inside the VM, run the following in Bash. Use a new
location if the build directory already contains an artifact you want to keep.
Keep the same shell for sections 3 and 5, or set the artifact paths and
digests again before running those commands.

```bash
set -euo pipefail
export KAS_BUILD_DIR="$HOME/jetson-stock-build-a"
git rev-parse HEAD
kas build kas/orin-nano-stock-7.2.1.yml 2>&1 | tee "$HOME/jetson-stock-build-a.log"

deploy_rel=tmp/deploy/images/jetson-orin-nano-devkit-nvme/jetson-stock-bootc
artifact_a="$KAS_BUILD_DIR/$deploy_rel"
raw_digest_a=$(cat "$artifact_a/image.digest")
test "sha256:$(skopeo inspect --raw "oci:$artifact_a/image.oci" | sha256sum | cut -d ' ' -f 1)" = "$raw_digest_a"
skopeo inspect --config "oci:$artifact_a/image.oci" | jq -e '.os == "linux" and .architecture == "arm64"'
test ! -s "$artifact_a/dpkg-audit.log"

image_a="$artifact_a/chunked.oci"
bash tekton/chunk-stock-image.sh "$artifact_a/image.oci" "$image_a" \
  | tee "$artifact_a/chunkah.log"
digest_a="sha256:$(skopeo inspect --raw "oci:$image_a" | sha256sum | cut -d ' ' -f 1)"
printf '%s\n' "$digest_a" | tee "$artifact_a/chunked.digest"
```

Hand over the Git commit, the build log, and the **entire** `jetson-stock-bootc/`
deployment directory: `image.oci/`, `chunked.oci/` (including their blobs),
both digests, `chunkah.log`, the package inventories, boot payload checksums,
and `dpkg-audit.log`. The repack script uses a digest-pinned Chunkah container
and requires a new output directory. Record the
actual digest; rebuilds can have different digests. The recipe verifies the
NVIDIA archive hashes and compares the resulting kernel, original initramfs,
modules, firmware, and package versions with the BSP-applied baseline.
The package check allows the specific Noble `login` and `passwd` security
updates documented in [Gaps and workarounds](nvidia-jetson-provenance.md#gaps-and-workarounds).

## 3. Run the local QEMU preflight and prepare image B

From the repository root, use a fresh output directory for each run:

```bash
bash direct-build/test-stock-vm.sh "$image_a" "$HOME/jetson-stock-qemu-a"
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
raw_digest_b=$(cat "$artifact_b/image.digest")
test "sha256:$(skopeo inspect --raw "oci:$artifact_b/image.oci" | sha256sum | cut -d ' ' -f 1)" = "$raw_digest_b"
skopeo inspect --config "oci:$artifact_b/image.oci" | jq -e '.os == "linux" and .architecture == "arm64"'
test ! -s "$artifact_b/dpkg-audit.log"
image_b="$artifact_b/chunked.oci"
bash tekton/chunk-stock-image.sh "$artifact_b/image.oci" "$image_b" \
  | tee "$artifact_b/chunkah.log"
digest_b="sha256:$(skopeo inspect --raw "oci:$image_b" | sha256sum | cut -d ' ' -f 1)"
printf '%s\n' "$digest_b" | tee "$artifact_b/chunked.digest"
test "$digest_a" != "$digest_b"
bash direct-build/test-stock-vm.sh "$image_a" \
  "$HOME/jetson-stock-qemu-lifecycle" --lifecycle "$image_b"
```

The harness checks SSH login, the booted digest, the stock kernel, JetPack
userspace version calls, and the A → B → A sequence with `/var` persistence.
The verified local unchunked reference run used A
`sha256:9556bcec79aa7dd456b997c989ab609fb19445a56288fa24c344130f1547c234`
and B `sha256:19acfce4a852ec072cdb83c4934a922583fafce269925aa0bd58dada9a6f8a19`.
Use your own digests for the board test.

### Expected QEMU results

1. The install log must show a successful `bootc install to-filesystem`. The
   harness must return zero and print `Stock-kernel QEMU SSH login and boot
   verified: <digest-A>`. In `bootc-status.json`, confirm that A is **booted**
   and has an OSTree deployment. In `guest-validation.log`, expect the stock
   kernel, Jetson release, and read-only ext4 `/boot`. `jetpack-runtime.log`
   should report `13020`, `92000`, and `101602` for CUDA, cuDNN, and TensorRT,
   respectively; `container-runtime.log` should include `BOOTC_CONTAINER_OK`.
2. The lifecycle run must print `Stock upgrade and rollback verified with
   persistent /var: <digest-A> -> <digest-B> -> <digest-A>`. Save
   `upgraded-b.json`, `rolled-back-a.json`, and the upgrade and rollback logs.
   The disposable registry's `registry.log` records the blob responses served
   during the update.

In the EC2 Chunkah test, B added one small file to the stock image before
repacking (TaskRun `jetson-chunkah-lifecycle-b-bvdtx`, manifest
`sha256:dcaaf8d193f7066ab01c5b6590dc05851c1fb2ab4b2d36d2d6e68589f96dd404`).
The tester booted A, upgraded and rebooted into B, then rolled back and rebooted
into A. The `/var` marker survived both reboots. B shares 11 of 12 layer digests
with A. The registry served exactly 1,086,017,481 bytes for the changed
`ubuntu-userspace` layer, about 18% of B's 6,094,602,216 compressed layer bytes.
This measures layer response bodies; manifest, config, and protocol overhead
are separate. The tester retained the three boot status files, upgrade and
rollback logs, registry log, and `transfer-bytes.json`.

QEMU checks userspace, storage layout, and deployment mechanics. Use the
physical-device checks below to validate the Tegra GPU and board I/O. If a
future run uses the [optional Tekton pipeline](../README.md#openshift-tekton-pipeline)
or a separate test host, transfer the exact OCI layouts over a private channel
and verify their digests again before invoking the same harness.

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
4. Record what actually works on stock with this hardware: Ethernet link and
   negotiated speed, Wi-Fi if fitted, NVMe model/serial and free space, display
   mode, camera model and capture pipeline, USB peripherals, and power mode and
   temperatures under the GPU sample workload. Use the same power supply,
   cooling, peripherals, and workload for the bootc test. Mark absent hardware
   or tools as **not run**, rather than treating their absence as a driver failure.

## 5. Make image A available to the device

Keep the OCI artifacts on the test network. For lifecycle testing, use a
private TLS registry reachable from both the builder and the Orin. Configure
trust and pull access on the device with the team's normal registry setup.
Replace the example registry address below. Preserve the digest and keep A's
tag unchanged until the board has booted A:

```bash
image_ref=registry.lab.example/jetson/stock:orin-test
skopeo copy --preserve-digests "oci:$image_a" "docker://$image_ref"
test "sha256:$(skopeo inspect --raw "docker://$image_ref" | sha256sum | cut -d ' ' -f 1)" = "$digest_a"
```

Also copy or make the local OCI layout available to the ARM64 install host for
section 6. Do not include registry credentials, private keys, or NVIDIA source
archives in the project handoff.

### 5.1. Deploy with Red Hat Edge Manager

Red Hat Edge Manager sets the desired OS image; the enrolled device's
`flightctl-agent` pulls the image from the registry and applies the update via
bootc. This path assumes a bootable, deployment-aware Jetson installation.
An unmanaged stock JetPack install or a blank NVMe needs initial provisioning;
Edge Manager does not install a Jetson EFI loader, flash QSPI, or fix DTB and
overlay handoff. See Red Hat's guides for [building an agent-enabled bootc
image](https://docs.redhat.com/en/documentation/red_hat_edge_manager/1.4/configure-proc_build_bootc_image),
[provisioning physical devices](https://docs.redhat.com/en/documentation/red_hat_edge_manager/1.4/deploy-con_edge_mgr_provision_physical),
and [updating a device OS](https://docs.redhat.com/en/documentation/red_hat_edge_manager/1.3/administer-con_updating_os_devices).
Use the documentation version matching the deployed service.

1. **Prepare the managed image pair.** The stock Ubuntu-based PoC does not
   include `flightctl-agent` or an enrollment configuration. Red Hat's image
   recipe uses a RHEL base; it does not establish agent compatibility or
   support for this Jetson/Ubuntu combination. Confirm an ARM64 agent package
   or integration compatible with the selected service release and the Jetson
   userspace. Build the agent and its systemd integration into **both** A and B
   so either deployment can report status. If agent-enabled A/B are derived
   from stock, assign new digests and qualify that exact pair in QEMU and on
   device. Provision the enrollment settings and trust material as documented
   for the service, without baking device private keys, registry passwords, or
   reusable enrollment credentials into the shared image. If the agent or
   bootc OS mode cannot be verified, run the standalone hardware test and mark
   managed validation **blocked**.
2. **Publish immutable references.** Push and verify separate private tags
   for A and B using section 5 (substitute the tested layout and its digest,
   including any agent-enabled or Chunkah variant). Record the full repository
   and digest for each. Use digest-pinned image references where accepted by
   the installed Edge Manager release; otherwise use separate protected tags
   and verify their digests before and after each rollout. Never move A's tag
   for this managed test. Verify the board can resolve and reach the registry
   and Edge Manager service, trusts both TLS chains, has synchronized time, and
   that the agent's bootc pull context can authenticate to the registry. A pull
   by an interactive user alone does not validate the agent's credentials.
3. **Enroll the canary on A.** Provision and boot the Jetson on A if it is not
   already running a suitable, enrolled A baseline. Confirm `bootc status`
   reports A and complete the first-boot checks below. Use the web console to
   approve that device's enrollment request; confirm its identity and that only
   this board is selected by any test fleet. On the device, `systemctl
   is-active flightctl-agent` should report `active`; inspect `sudo journalctl
   -u flightctl-agent -b` for successful enrollment and status reports, and for
   certificate, DNS, and authorization errors. From an authenticated management
   workstation, save `flightctl get device/<device-name> -o yaml` and verify
   `status.capabilities.osMode` is `bootc` on releases exposing that field.
   Expect the device to be online and reporting the intended A image. Save
   the device name, active digest and boot ID. Keep a serial console available
   throughout. Disable competing scheduled `bootc` updates during the managed
   test using the image integration documented for the selected release.
4. **Roll out B.** Create the `/var` marker from section 7.4. In the console,
   set the device's desired OS image to B (or update only its dedicated canary
   fleet's template). This is the `spec.os.image` value on a standalone
   device. Leave the desired image pointing at B while observing the agent
   fetch/stage, reboot, and reconnect. Save the Edge Manager update history and
   agent logs. Expected: device reports successful/current update and returns
   online; boot ID changes; the **booted** digest is B; the marker and same
   device identity survive; networking and the GPU sample pass. A desired or
   staged image of B, or an online device still on A, does not pass.
5. **Return to A.** Set the desired image back to the recorded A reference in
   the same control plane. Confirm a new boot into A, a healthy agent reporting
   from the same device, and the marker and GPU checks again. This is a managed
   return to A. Test automatic health-triggered rollback separately only if
   the image includes a configured and validated health integration such as
   greenboot; see Red Hat's [rollback troubleshooting
   guide](https://docs.redhat.com/en/documentation/red_hat_edge_manager/1.4/troubleshoot-con_rollback_troubleshooting).
   If the board is unreachable or repeatedly attempts B, hold the rollout and
   restore the known-good desired state before recovering locally. Otherwise
   the agent can reapply B after a manual rollback.

| Managed symptom | Check before retrying |
| --- | --- |
| No enrollment request | Check `flightctl-agent` startup logs, onboarding configuration, service DNS, TLS trust, clock, and outbound access. If a request is pending, confirm it belongs to the test board before approving. |
| Device online, update never stages | Check that the device's effective desired image is B and that a fleet, approval policy, or rollout hold did not override it. Review the agent logs for registry auth, manifest architecture, digest, and available disk space. |
| B stages, device boots A or stays offline | Inspect the previous boot's serial output and the installed BLS entries. If A came back, distinguish a health-triggered rollback from a loader that never booted B. If the agent is offline but board SSH works, check its service, identity and trust on the booted deployment. |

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
   Expect exit status zero and at least one BLS entry with `linux`, `initrd`,
   and `options` lines. Verify the kernel and initramfs files referenced by the
   selected BLS entry exist on the test disk, and that its `ostree=` target and
   root device match the test sysroot. Save the BLS entries, `lsblk -f`, and
   `findmnt` output with the install log. A nonzero exit, missing initramfs, or
   entries pointing at the stock recovery disk are install failures.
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

### 7.1. Cold boot, storage, and OS identity

Start from a full shutdown. Select the test NVMe in UEFI, capture serial from
power-on through the login prompt, and log in with the provisioned account.
Repeat once more from a full shutdown after the first successful install to
check that UEFI still selects the intended boot entry. On each boot, save:

```bash
date -u
tr -d '\000' </proc/device-tree/model; printf '\n'
tr '\000' '\n' </proc/device-tree/compatible
uname -m
uname -r
head -n1 /etc/nv_tegra_release
cat /proc/cmdline
cat /proc/sys/kernel/random/boot_id
systemctl is-active multi-user.target
sudo bootc status --json | jq -er '.status.booted.image.imageDigest'
sudo ostree admin status
findmnt -T / -o TARGET,SOURCE,FSTYPE,OPTIONS
findmnt -T /sysroot -o TARGET,SOURCE,FSTYPE,OPTIONS
findmnt -T /boot -o TARGET,SOURCE,FSTYPE,OPTIONS
findmnt -T /var -o TARGET,SOURCE,FSTYPE,OPTIONS
lsblk -o NAME,PKNAME,MODEL,SERIAL,SIZE,FSTYPE,UUID,PARTUUID,MOUNTPOINTS
df -h /boot /var
systemctl --failed --no-pager
sudo journalctl -k -b --no-pager | grep -Ei 'Machine model|nvgpu|firmware|nvme|pcie|I/O error|EXT4-fs error'
```

| Check | Expected output or pass condition |
| --- | --- |
| Serial and login | UEFI selects the test SSD, the Tegra kernel starts, the initramfs mounts the NVMe sysroot, and an authenticated login is possible. No rescue shell or reboot loop. |
| Board and architecture | Model/compatible strings match the stock Orin Nano baseline and carrier, with Tegra234 and `aarch64`. Record the actual strings; exact board identifiers vary by SKU and carrier. |
| Kernel and release | `6.8.12-1021-tegra` and a release line containing `# R39 (release), REVISION: 2.1`. |
| OS deployment | `multi-user.target` returns `active`; `ostree admin status` has a current deployment (`*`); the **booted** digest equals the intended A or B exactly. Save the full JSON as well as the extracted digest. |
| Storage and boot arguments | Physical ext4 sysroot is on the approved test NVMe, identified by SSD serial and partition identifiers; `ostree=` points at the selected deployment. For the reference layout, `/boot` is backed by read-only ext4 in the running OS. `/var` is writable, with room for another deployment and test evidence. No NVMe timeout, unexpected reset, or filesystem I/O errors. |
| Services | Required services are active; ideally `0 loaded units listed` for failed services. Record and explain any exceptions against the stock baseline. A failed agent, network, or test-critical service is a failure for that check. |

For a failure before the kernel starts, capture the UEFI entry, Secure Boot
state, and exact EFI error. For a failure after the kernel starts, capture the
last serial messages, BLS entry, and DTB/overlay and root arguments. If the
login works but the expected digest is wrong, check the booted disk and whether
the loader followed the selected OSTree deployment. Keep the recovery disk
unchanged while diagnosing.

### 7.2. Verify packages, drivers, and GPU execution

```bash
dpkg-query -W nvidia-l4t-kernel nvidia-l4t-kernel-nvgpu \
  nvidia-l4t-firmware-nvgpu cuda-cudart-13-2 libcudnn9-cuda-13 tensorrt-libs
dpkg --audit
modinfo -F vermagic nvgpu
modinfo -n nvgpu
```

All packages should be installed and match the delivered package inventory.
`dpkg --audit` should produce no output, and the first field of `vermagic`
should match `uname -r`. `modinfo` verifies the file and kernel ABI; it does
not prove the module initialized. For a full inventory comparison, capture
the package list and the stock module and firmware checksums and symlinks
using the same format as the build manifest:

```bash
set -o pipefail
dpkg-query -W -f='${binary:Package}\t${Version}\t${db:Status-Status}\n' > packages-on-device.tsv
find /usr/lib/modules /usr/lib/firmware -type f \
  ! -path '/usr/lib/modules/*/vmlinuz' ! -path '/usr/lib/modules/*/initramfs.img' -print0 |
  LC_ALL=C sort -z | xargs -0 sha256sum > modules-firmware-on-device.sha256
find /usr/lib/modules /usr/lib/firmware -type l -printf '%p -> %l\n' |
  LC_ALL=C sort >> modules-firmware-on-device.sha256
```

Compare `packages-on-device.tsv` with `packages.tsv` for the exact booted
variant. Compare `modules-firmware-on-device.sha256` with the `/usr/lib/modules/`
and `/usr/lib/firmware/` lines in its `boot-files.sha256`. Investigate
unexplained differences. Check `/boot` against the BLS entry and install log:
an installed `/boot` also contains deployment-specific files, so it is not a
line-for-line comparison with the OCI's `/boot` inventory.

Run the following Python 3 probe on the board:

```python
import ctypes as c

cuda = c.CDLL("libcudart.so.13")
runtime = c.c_int()
devices = c.c_int()
assert cuda.cudaRuntimeGetVersion(c.byref(runtime)) == 0
assert runtime.value == 13020, runtime.value
cudnn = c.CDLL("libcudnn.so.9")
cudnn.cudnnGetVersion.restype = c.c_size_t
cudnn_version = cudnn.cudnnGetVersion()
assert cudnn_version == 92000, cudnn_version
tensorrt_version = c.CDLL("libnvinfer.so.10").getInferLibVersion()
assert tensorrt_version == 101602, tensorrt_version
status = cuda.cudaGetDeviceCount(c.byref(devices))
print(f"CUDA={runtime.value} cuDNN={cudnn_version} TensorRT={tensorrt_version}")
print(f"cudaGetDeviceCount: status={status}, devices={devices.value}")
assert status == 0 and devices.value >= 1, (status, devices.value)
```

Expected on the Orin Nano: `CUDA=13020 cuDNN=92000 TensorRT=101602`, then
`cudaGetDeviceCount: status=0, devices=1` for the standard single-GPU kit.
`status=100, devices=0` is expected on the QEMU guest without Tegra hardware;
it fails the physical GPU check. Run `./deviceQuery` and `./vectorAdd` from
section 4 as the intended workload user. `deviceQuery` should enumerate a
Jetson GPU with compute capability **8.7** and report `Result = PASS`;
`vectorAdd` should report `Test PASSED` after verifying the GPU-computed output.
Both binaries should exit zero. Compare the driver log with stock and recheck
`lsmod | grep '^nvgpu '` after CUDA initializes. If inference is in scope, run
the same model, inputs, and precision on both systems and compare output and
latency to the known-good result. Library version calls alone do not validate
inference. Keep any clocks or power-mode changes out of the comparison unless
they are recorded and applied to both test runs.

### 7.3. Connectivity, storage write, and board I/O

1. **Ethernet and management access.** Use `ip -br link`, `ip -br address`,
   and `ip route` to confirm the intended port has carrier, an address, and the
   required routes. Check `getent ahosts <registry-host>` and, if managed,
   `getent ahosts <edge-manager-host>`. `curl -sS -o /dev/null -w '%{http_code}\n'
   https://<registry-host>/v2/` should return `200`, or `401` for a reachable
   authenticated registry before credentials are supplied. A TLS error,
   missing route, or DNS failure is a failure. Verify a key-only SSH login from
   a test workstation, verify time synchronization with `timedatectl status`
   or the configured NTP client, and confirm connectivity again after reboot.
   If Wi-Fi is required, run the same checks over Wi-Fi independently.
2. **NVMe write/read and persistence.** Write a unique marker only under
   `/var/lib` on the test installation. Save its SHA-256 and verify it after
   power-off and after each lifecycle stage. Never benchmark by writing to the
   raw block device. If throughput matters, use a disposable file on the test
   filesystem and compare it to stock using the same SSD, slot, and workload.
   Record free space and review the kernel log for new storage errors after
   the workload and each reboot.
3. **Optional board features.** For display, confirm the intended resolution
   and refresh rate on the connected monitor and test an application if the
   image is configured for graphical use; the default target is non-graphical.
   For a required USB camera, identify it with `v4l2-ctl --list-devices` and
   capture frames with the same format and resolution used on stock. For CSI,
   use the matching sensor and its stock NVIDIA capture pipeline, verify the
   DT overlay and actual frames, and save pipeline output. For USB storage,
   identify the test device, mount it, and verify a known file's checksum.
   For thermal or power requirements, run the same sustained GPU workload on
   both images; collect `tegrastats` if available and compare throttling and
   temperatures against the baseline. Record each required feature's result
   separately, including hardware that was not fitted or exercised.

### 7.4. Upgrade, rollback, and evidence

On A, create the marker once as the test admin. Store the checksum and boot ID
off-device; reuse the original checksum for every subsequent check:

```bash
sudo install -d -m 0755 /var/lib/jetson-bootc-handoff
marker=/var/lib/jetson-bootc-handoff/persistence
printf 'orin-nvme-test %s\n' "$(cat /proc/sys/kernel/random/boot_id)" | sudo tee "$marker"
sha256sum "$marker"
```

On a managed device follow [section 5.1](#51-deploy-with-red-hat-edge-manager)
for A → B → A. To test bootc directly, use a standalone device so that the agent
does not compete with the test:

1. On the builder, publish B to the **same** private tag using the `skopeo copy`
   command in section 5 with `image_b`. Verify the tag resolves to `digest_b`.
2. On the device, run `sudo bootc upgrade`. Before reboot, `sudo bootc status`
   should show A booted and B staged. After reboot the boot ID must differ and
   the **booted** digest must equal B. Verify the original marker checksum and
   repeat login, storage, network and GPU checks. Capture the boot and update
   logs even if the board fails to return.
3. Run `sudo bootc rollback` and inspect `sudo bootc status` to confirm A is the
   next boot target before reboot. After reboot expect a new boot ID, A booted,
   and the original marker checksum. Repeat the hardware checks. Rollback
   selects an OS deployment; it does not roll back QSPI firmware or `/var`.

Return a test record with one row per check, **pass**, **fail**, **blocked**, or
**not run**, and evidence paths. At minimum include:

| Milestone | Evidence to retain |
| --- | --- |
| Artifact and install | Commit, PipelineRun UID if applicable, A and B registry references and digests, variant (stock/repacked/agent-enabled), package and boot manifests, installer log, disk layout and BLS entries. |
| Stock baseline and cold boot | Board/carrier/SKU, UEFI/QSPI version, Secure Boot state, SSD model/serial, peripherals, stock serial log, bootc serial logs, and cold-boot login result. |
| Deployment and persistence | For each A → B → A stage: boot ID, full `bootc status --json`, `ostree admin status`, `/var` marker checksum, and per-boot kernel log. |
| Workloads and connectivity | Runtime probe, CUDA sample output and exit codes, network and storage checks, plus each required peripheral or application result. |
| Managed lifecycle | Edge Manager version, canary device identity, enrollment and update history, agent logs, desired references, and the matching booted digests. Record managed return to A and automatic rollback separately. |

Redact tokens, auth files, private keys, and credentials from the evidence
bundle before sharing it.
