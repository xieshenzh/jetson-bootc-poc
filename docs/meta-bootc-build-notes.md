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

## Compare OCI exporters with identical inputs

The stock recipe currently uses [`direct-build/build-image.sh`](../direct-build/build-image.sh)
to prepare the bootc image in Podman and `podman push` to export it. BitBake
hosts the workflow, but the exporter itself uses Podman storage. The opt-in
profile takes the finished filesystem from that same build and produces both
exports:

```sh
export JETSON_STOCK_INPUTS="$HOME/jetson-vendor-inputs-7.2.1"
kas build kas/orin-nano-stock-umoci.yml
```

On the same ARM64 Linux builder as the stock profile, budget space for the
extra OCI layout and the native tool build. The comparison task uses the
pinned `umoci-native` recipe from `meta-virtualization` to package the original
layer archives into a new gzip-compressed layout. It checks that their
uncompressed SHA-256 digests match in order and reuses the exact reference
OCI config, including history. The archives are streamed without extracting
files, so whiteouts, ownership, links, ACLs, and extended attributes stay
intact. A trial unpacking the stock image in the rootless Podman namespace
skipped `security.selinux` attributes. Comparing two trees unpacked that way
would miss the loss.

This first comparison isolates the native OCI writer and compression from
filesystem assembly and layering. It still uses Podman to supply the reference
layer archives. Exporting directly from the prepared vendor rootfs is a
separate step once we have a way to capture it with all its metadata intact.
`image-oci` expects a regular OpenEmbedded `${IMAGE_ROOTFS}`.

The normal deploy directory contains both the Podman `image.oci` and the
candidate `image-umoci.oci`, with `image-umoci.digest` and
`image-umoci-artifact.json` for the candidate. Compression can change the
manifest digest and stored size; layer count and layer contents stay the same.
Chunkah is a separate step. The standard stock profile continues to build the
Podman layout.

On one existing ARM64 stock build, the BitBake export and deploy tasks
reproduced the standalone `umoci` 0.6.0 trial's manifest digest. Both trials
used the existing assembly output and preserved all six uncompressed layer
digests and the exact OCI config. The candidate stored 6,321,120,182 bytes of
layers versus 6,293,570,566 bytes with Podman (0.44% larger).
The ARM64 QEMU smoke test booted the candidate's exact digest using the stock
`6.8.12-1021-tegra` kernel, checked the JetPack library versions, and ran an
offline BusyBox container. Physical Orin boot remains unverified.

To smoke-test the candidate, pass `image-umoci.oci` to
[`direct-build/test-stock-vm.sh`](../direct-build/test-stock-vm.sh) and use a
new test output directory on disk-backed storage.

[meta-bootc]: https://github.com/oerosproject/meta-bootc/tree/0b2c8ec12fb3f65fbe87fe1c9ea28533c0ae0360
[rootfs-class]: https://github.com/oerosproject/meta-bootc/blob/0b2c8ec12fb3f65fbe87fe1c9ea28533c0ae0360/meta-bootc/classes-recipe/bootc-image.bbclass
[oci-class]: https://github.com/oerosproject/meta-bootc/blob/0b2c8ec12fb3f65fbe87fe1c9ea28533c0ae0360/meta-bootc/classes-recipe/bootc-oci-image.bbclass
[oci-backend]: https://github.com/ni/meta-virtualization/blob/nilrt/master/wrynose/classes/image-oci.bbclass
[disk-class]: https://github.com/oerosproject/meta-bootc/blob/0b2c8ec12fb3f65fbe87fe1c9ea28533c0ae0360/meta-bootc/classes-recipe/bootc-disk-image.bbclass
[tests]: https://github.com/oerosproject/meta-bootc/blob/0b2c8ec12fb3f65fbe87fe1c9ea28533c0ae0360/meta-bootc/lib/oeqa/runtime/cases/bootc.py
[oeros]: https://github.com/oerosproject/meta-oeros/blob/92b22c3f1d8bb925a419c46fa824a726bd4a3f5d/docs/containers.md
