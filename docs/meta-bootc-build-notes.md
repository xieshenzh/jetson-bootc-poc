# What we learned from meta-bootc

This comparison uses Rob Woolley’s [meta-bootc on Wrynose][meta-bootc] as a
reference for building bootc images. The goal for Jetson is to improve how we
package the finished stock root filesystem. The NVIDIA R39.2.1 sample rootfs,
BSP, stock kernel, original initramfs, modules, firmware, and JetPack packages
remain the inputs, and the current bootc preparation remains part of the build.

## How meta-bootc builds its images

- **Prepare the filesystem once.** [`bootc-image.bbclass`][rootfs-class] runs
  after package installation and before image generation. It puts the kernel
  and initramfs under `/usr/lib/modules/<release>/`, prepares the OSTree paths,
  and uses factory defaults and systemd-tmpfiles to seed mutable `/var` state.
  The OCI and disk-image tasks both consume the prepared filesystem.
- **Export OCI directly from BitBake.** [`bootc-oci-image.bbclass`][oci-class]
  inherits `meta-virtualization`’s `image-oci` class. Its default
  [OCI backend][oci-backend] uses `umoci-native` from BitBake’s native sysroot
  to write an OCI layout. The bootc class supplies the bootable image labels
  and init entrypoint. Export does not require a builder-local Podman image
  store.
- **Separate update and provisioning artifacts.** The OCI manifest identifies
  the update. The [UEFI WIC build][disk-class] generates a separate bootable
  disk and records the OCI manifest and config in the OSTree deployment
  metadata. This lets `bootc status` relate the running system to the OCI
  artifact. The disk layout is platform-specific; the [OEQA tests][tests]
  check the booted deployment and container runtime.

[Meta-OEROS][oeros] uses the same `image-oci` machinery for application
containers and writes publication metadata alongside each layout. Jetson
adopts that sidecar pattern for verified private handoff.

## What we changed in Jetson

[`jetson-stock-bootc-image.bb`](../meta-jetson-stock/recipes-core/images/jetson-stock-bootc-image.bb)
still uses the existing NVIDIA preparation and Podman build. Its deploy task
now checks the complete OCI layout against the recorded manifest digest and
writes `image-artifact.json`. Tekton uses the same verifier for the selected
layout, including the result of an optional Chunkah repack. The stock VM harness
also verifies its input layouts before creating a test disk.

The ARM64 QEMU test verified the booted digests through install A → upgrade B →
rollback A and checked that a `/var` marker survived both transitions. The test
resumed from the same disk after the first reboot exceeded the SSH deadline.
For that pair of Chunkah images, bootc reused 9 of 12 layers and needed
117.7 MB for the other three. Physical Orin provisioning remains unverified.

## Proposed improvement: compare OCI exporters with identical inputs

The stock recipe currently uses [`direct-build/build-image.sh`](../direct-build/build-image.sh)
to prepare the bootc image in Podman and `podman push` to export it. BitBake
hosts the workflow, but the exporter itself uses Podman storage. Take the
finished filesystem from that same build and compare two export paths:

1. Keep the current Podman export as the reference. For the candidate, stage
   the same finished filesystem in an opt-in BitBake export task and use
   `umoci-native` to write the OCI layout. `image-oci` is designed around
   `${IMAGE_ROOTFS}`; the stock assembly recipe supplies a vendor filesystem
   instead, so first prove that the staging step preserves its metadata before
   deciding whether to inherit the class or reuse only its export method.
2. Hold bootc, OSTree, and Chunkah versions and settings constant. Compare
   the unpacked trees for file bytes, numeric owners and groups, modes, links,
   and extended attributes (including capabilities). Reuse the stock package
   and BSP checks and compare the OCI runtime configuration. Expect different
   manifest digests if tar encoding or layer boundaries change.
3. Install and boot the candidate OCI in QEMU, then verify upgrade and rollback
   by digest and check `/var` persistence. Compare build time, export size, and
   update layer reuse for the same A/B pair, with Chunkah evaluated separately
   from the exporter. Use the physical Orin test to validate the candidate
   before making it the default.

This isolates the method change to OCI packaging. It also shows which Podman
dependency the candidate can remove: the final export can move into BitBake’s
native toolchain, while the current NVIDIA preparation still needs Podman.

[meta-bootc]: https://github.com/oerosproject/meta-bootc/tree/0b2c8ec12fb3f65fbe87fe1c9ea28533c0ae0360
[rootfs-class]: https://github.com/oerosproject/meta-bootc/blob/0b2c8ec12fb3f65fbe87fe1c9ea28533c0ae0360/meta-bootc/classes-recipe/bootc-image.bbclass
[oci-class]: https://github.com/oerosproject/meta-bootc/blob/0b2c8ec12fb3f65fbe87fe1c9ea28533c0ae0360/meta-bootc/classes-recipe/bootc-oci-image.bbclass
[oci-backend]: https://github.com/ni/meta-virtualization/blob/nilrt/master/wrynose/classes/image-oci.bbclass
[disk-class]: https://github.com/oerosproject/meta-bootc/blob/0b2c8ec12fb3f65fbe87fe1c9ea28533c0ae0360/meta-bootc/classes-recipe/bootc-disk-image.bbclass
[tests]: https://github.com/oerosproject/meta-bootc/blob/0b2c8ec12fb3f65fbe87fe1c9ea28533c0ae0360/meta-bootc/lib/oeqa/runtime/cases/bootc.py
[oeros]: https://github.com/oerosproject/meta-oeros/blob/92b22c3f1d8bb925a419c46fa824a726bd4a3f5d/docs/containers.md
