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

### Check build and update reproducibility

Build the stock target twice in separate build directories with the same
NVIDIA archives and layer revisions. To test fresh container assembly, set
`export BUILDAH_LAYERS = "false"` in BitBake's `local.conf` and use the
builder's usual Podman store. On the Fedora builder, an alternate store in
an ordinary home directory had incompatible SELinux labels and could not run
the imported vendor image. Compare the two `packages.tsv` files as well: the
stock build resolves some packages from live APT repositories. Then compare
the deployed layouts:

```sh
python3 scripts/verify-bootc-oci.py /path/to/first/image.oci \
    --platform linux/arm64 --compare /path/to/second/image.oci
```

The comparison verifies the stored OCI blobs in both layouts, then reports
whether the manifest and config digests match, the ordered uncompressed
layer digests recorded in the configs, and which config keys and manifest
annotations changed. The candidate's new compressed layer bytes estimate the layer
transfer assuming the baseline blobs are cached. Compare a Chunkah A/B pair
separately; the QEMU lifecycle test records the estimate alongside bootc's
actual upgrade log.

In the earlier stock A/B pair, the package and boot-file manifests matched.
Five of the six uncompressed stock layers differed. The two vendor base
archives contained the same 190,211 paths, but every entry had different
PAX access and change times, and 4,756 entries had different modification
times. Of the 133,483 regular files in the vendor base archives, only
`/var/log/dpkg.log` differed by content SHA-256. The OCI build history and
temporary vendor base tag also differed. These differences make generated
logs and archive metadata the first places to check when investigating
clean-build reproducibility.

For that pair, the stock layouts shared one of six compressed layer blobs
and needed 6,281,014,887 new layer bytes. The Chunkah layouts shared nine
of twelve and needed 117,704,545 new layer bytes, a 98.1% reduction for
this pair. The unattended ARM64 QEMU run verified the expected A, B, and A
booted digests and `/var` persistence. Bootc reported the same 117.7 MB for
the upgrade; the respective waits for SSH readiness were 176, 147, and 141
seconds. The outer 40-minute command timed out after the harness logged its
final success, so the run did not produce a clean wrapper exit status.

An isolated GNU tar trial produced byte-identical archives from two fixture
trees with different build times and `dpkg.log` contents. It sorted the
entries, omitted the build log and PAX access/change times, and clamped only
modification times newer than a fixed cutoff. The fixture retained its older
file timestamp, extended attribute, ACL, hardlink, and symlink. This tests
archive normalization separately from Podman's generated image history and
the later bootc assembly layers.

Applying the same exclusions and timestamp cutoff to inventories of the
earlier real vendor layers left 190,210 matching entries in the same order,
including file hashes, ownership, permissions, link targets, and remaining
PAX metadata. The cutoff was the existing stock image creation timestamp
(`2026-10-20T11:54:31Z`); 4,755 modification times were clamped in each layer.
A streaming rewrite of both archives yielded the same uncompressed layer
digest (`sha256:51f327a11c551356d748f7cca12f4e0088679b3325c1acf94ab40823fb946bb9`).
This demonstrates reproducibility of that layer after normalization; later
layers and image metadata still need to be measured independently.

To try normalization during actual stock assembly, add to `build/conf/local.conf`:

```bitbake
JETSON_STOCK_NORMALIZE_VENDOR = "1"
```

The vendor tar step uses BitBake's `SOURCE_DATE_EPOCH` as its cutoff. The
option works with both stock kas profiles and defaults to off. Compare two
normalized builds with `--compare`; a matching vendor layer is only the
first check, since the Podman import history and subsequent assembly layers
can still differ.

Two fresh runs of the real NVIDIA BSP preparation with normalization produced
the same imported layer DiffID (`sha256:dc14d32df79ce762047bffdcb67164901baabfb928c7d73e010d6b5862f92a05`).
Both retained the reference vendor package and boot-file manifests. Podman
still wrote a different image config for each import.

A separate unnormalized comparison held the bootc tools image fixed and
disabled Buildah's intermediate layers while assembling both stock images.
The vendor package, final package, and boot-file manifests matched, but neither
of the two compressed OCI layers was reusable. The candidate needed
6,292,550,571 new layer bytes. This is the baseline for the normalized builds
with those same assembly settings.

Assembling from the two independently prepared normalized vendor images
reused the compressed vendor layer (one of two layers). The second image
needed 3,242,122,649 new compressed layer bytes, 48.5% fewer than the
unnormalized pair. The package and boot-file manifests matched; the second
layer, image history, and vendor base annotations still differed.
The second normalized image booted in ARM64 QEMU at the expected digest
(`sha256:956e2c3ba8907f2d1b63e33d65cdf245d8f8c3cb11144eb88646ed3831639177`).
SSH was ready after 94 seconds, and the JetPack library and offline container
smoke checks passed.

### Probe direct export from the prepared filesystem

The rootless Podman image mount exposes the finished filesystem, but a metadata
probe found that it is unsuitable as a drop-in archive source. In the original
stock base layer, `boot/Image` and a vendor DTB carried `container_file_t`
SELinux labels with MCS categories. On the mount, both exposed the builder's
`container_ro_file_t` label instead. Mounting a disposable writable container
restored the `container_file_t` type but assigned a different MCS category.
Both mounts exposed the root as mode `0555` instead of the archive's `0755`.
A sample OCI layer exported with GNU tar and `umoci` from the read-only
mount matched the kernel and DTB content hashes but captured those mode
and SELinux differences. Keep the archive-streaming exporter until a direct
source passes metadata parity.

Buildah's `--output type=tar` flattened a stock-derived test build. Its
archive preserved a fixture's numeric ownership, file mode, symlink and
hardlink, but omitted the root directory entry, the capability set on the
fixture, and the SELinux xattr on the stock kernel. Archiving a separate
fixture from a builder-owned staging directory with GNU tar and passing it
to `umoci raw add-layer` retained the root mode, ownership, links, and the
capability and SELinux xattrs. The resulting DiffID matched the input tar's
SHA-256.

Pass `-` in place of the Podman image tag to
[`prepare-vendor-rootfs.sh`](../direct-build/prepare-vendor-rootfs.sh) to
stream the prepared vendor tar before import. A fresh, normalized run with
the real R39.2.1 archives produced the same SHA-256 as the imported vendor
layer measured above. This is the NVIDIA base archive; bootc and JetPack
assembly still need to run before native export.

To make native packaging the default, give the exporter an archive or staged
root filesystem owned by the assembly step, before loading it into container
storage. Keep the NVIDIA installer and bootc preparation fixed. Compare file
contents, ownership, permissions, links, ACLs, xattrs, and OCI runtime config
with the current stock output, then verify install, update, and rollback in
QEMU before changing the default profile.

The experimental staged profile builds the same bootc tools, runs stock
JetPack installation and bootc preparation in the NVIDIA installer's staged
rootfs, and streams that completed tree into `umoci-native`. It does not
commit the finished filesystem to Podman. Its verified layout uses the
standard `jetson-stock-bootc/image.oci` deploy path. Build it in a separate
kas build directory for comparison with the default profile:

```sh
export JETSON_STOCK_INPUTS="$HOME/jetson-vendor-inputs-7.2.1"
KAS_BUILD_DIR="$PWD/build-staged" kas build kas/orin-nano-stock-staged.yml
```

The staged profile deploys two verified layouts under `jetson-stock-bootc/`:
`image.oci` (the two-layer native image) and `chunked.oci` (the Chunkah repack
of that same image). The Chunkah task unpacks the OCI layout with
`umoci-native` and mounts the unpacked filesystem read-only into a pinned
Chunkah container. The Jetson image is not imported into Podman. Use
`image.digest` or `chunked.digest` to validate the corresponding artifact. Set
`JETSON_STOCK_STAGED_CHUNKAH = "0"` in a local kas override for a native-only
build.

Chunkah 0.7.1 deliberately filters `security.selinux` and does not emit the
root directory entry, so the comparison layout does not have full filesystem
metadata parity with the native layout. A root-owned fixture verified that
Chunkah kept a hard link, file ownership, a capability, a POSIX ACL, and the
OCI runtime config while filtering the fixture's SELinux attribute. The host
and container runs produced the same OCI manifest digest for that fixture.

The initial staged profile wrote one compressed layer. The two-layer
experiment separates `/var`, the empty runtime mount points, and the
generated bootc initramfs from the rest of the filesystem. The export checks
for hard links crossing that boundary before it writes either layer.

The first standalone ARM64 staging trial produced a verified native layout
with one 6,331,136,915-byte layer and the same OCI runtime configuration as
the Podman reference. The root directory mode and the stock kernel content
and SELinux xattr matched. No stock boot, module, or firmware path was
missing. The generated bootc initramfs was the only changed file by content
in those trees. On 13,305 shared paths, the staged export included an
installer SELinux label that the Podman reference omitted. Other archived
extended attributes and ACLs matched on the shared paths in this comparison.
Unpacking the two generated initramfs files narrowed the content changes to
four fontconfig cache files and a `libpod` symlink present only in the Podman
reference. All other file contents and symlink targets in the unpacked
initramfs inventories matched.

The BitBake staged build also assembled and deployed a verified native
layout. Its vendor package, final package, and boot-file manifests matched
the Podman reference. Compared with the standalone native build, it shared
no compressed layer blobs and needed 6,331,139,958 new layer bytes. The
single-layer staged layout therefore gives up layer reuse when even a small
part of the filesystem changes. The two staged archives had the same
190,693 paths and matching ownership, modes, links, and security metadata.
Only six file hashes differed: the generated bootc initramfs, two caches,
and three APT or alternatives logs. This is a blob comparison, not an
observed upgrade transfer.

The first staged image installed in QEMU but failed during the initramfs
handoff because the OCI archive omitted `/dev`, `/proc`, `/sys`, and
`/run`. The staged archive now retains these directories and excludes their
contents. To isolate the fix, a diagnostic image added just those four empty
directories as a second layer while keeping the original rootfs blob intact.
ARM64 QEMU booted the exact diagnostic digest
`sha256:142cb837e9084da6e844eea7441492ecc1099f1c0c60a6c64617f044fbfabd55`,
reached SSH in 115 seconds, and passed the JetPack library and offline container
checks.

A fresh standalone staged export from the fixed script produced
`sha256:40b36937477ae15c355a5ebd46649efcfd9fe799488b3398eb15f07fe44c0e1e`.
Its archive retained the four empty mount points. Its package and boot-file
manifests, OCI runtime configuration, and stock kernel extended attributes
matched the Podman reference. Compared with the first standalone staged
archive, none of the 190,693 shared paths changed modification time; the
generated bootc initramfs was the only shared file that changed size.

All observed entry differences between the standalone archives fell under
the generated-state paths. The corrected archive had no hard links crossing
the proposed boundary, and recompressing its generated-state entries occupied
109,224,578 bytes (5,497 entries). This estimates one component's size; it
does not measure layer reuse or an upgrade on independently layered builds.

The two corrected single-layer builds matched at the runtime-config and
package-manifest level. Their effective filesystem inventories differed only
in six file hashes: the generated bootc initramfs, the APT and ldconfig
caches, and three APT or alternatives logs. All six paths belong to the
proposed generated-state layer. The single-layer OCI comparison required
6,331,448,316 new bytes for the standalone build.

The corrected single-layer pair passed unattended ARM64 QEMU install,
upgrade, and rollback at the expected digests:

- A (BitBake): `sha256:b6e20de82417aa18ecb9fb10944aa318a4ff0b6c13d0bf44a07b1483552f3012`
- B (standalone): `sha256:40b36937477ae15c355a5ebd46649efcfd9fe799488b3398eb15f07fe44c0e1e`

SSH was ready after 123 seconds on install, 168 on upgrade, and 98 on
rollback. The JetPack library and offline container checks passed on A, and
the `/var` marker survived both reboots. During `bootc upgrade`, the local
registry sent exactly 6,331,448,316 bytes in the layer response to the guest;
bootc reported zero reusable layers. That is about 54 times the 117,704,545
layer bytes in the earlier Chunkah lifecycle experiment.

Two independent ARM64 builds of the two-layer exporter reused the exact
compressed base blob (6,219,776,346 bytes). The second layout required
111,707,626 bytes for the generated-state blob. Both builds matched the
vendor package, final package, and NVIDIA boot-file manifests. They used the
same pinned bootc tools and an archive of the pinned TensorRT package verified
against NVIDIA's signed APT metadata. The resulting OCI manifest digests were
`sha256:4620e01161305883f15e1e85611fd5bbe38ca5ac8e240ad2f534834424b9d607`
and `sha256:fde6686ec258dbc7c09a74842b0a8c894b07a92439ca753454ee3930ea567400`.
The byte count is an OCI blob comparison for the same-input rebuild case.

The two-layer pair also passed unattended ARM64 QEMU install, upgrade, and
rollback at those exact digests. SSH was ready after 114, 170, and 100 seconds
respectively. The JetPack library and offline container checks passed on A,
and the `/var` marker survived both reboots. During `bootc upgrade`, the
registry sent exactly 111,707,626 bytes for one layer, and bootc reused the
base layer. This was 98.24% less layer traffic than the single-layer native
run and 5.09% less than the earlier Chunkah run for this rebuild case.

The layered and single-layer standalone images had the same OCI runtime
configuration and the same 190,697 paths, including modes, owners, links,
extended attributes, and ACLs. Only the six generated-file hashes listed
above differed. A payload change in the base layer would invalidate its
entire blob, so this result does not establish bandwidth for BSP or JetPack
updates. Physical Orin validation is still pending.

The staged kas build with the pinned, read-only Chunkah container deployed
both layouts successfully:

| Layout | Layers | Compressed layer bytes | OCI manifest digest |
| --- | ---: | ---: | --- |
| `image.oci` | 2 | 6,331,483,883 | `sha256:947740a25639cffede7dc70f64e298157e05611c597920e6db29c19795427c76` |
| `chunked.oci` | 12 | 6,145,345,832 | `sha256:f1a8c47c1eb256a3718c41995eb06116f0bef3516ef039a6ead18d62094ba20e` |

The native artifact's vendor package, final package, and boot-file manifests
matched the QEMU-validated standalone build. Its base blob also matched that
build; only the generated-state layer changed. These are build and artifact
checks for the kas outputs; the QEMU lifecycle results above are for the
earlier digests.

The two kas layouts had the same OCI runtime config. Comparing their
effective filesystems, all 190,696 shared paths matched in contents,
ownership, permission bits, links, ACLs, and other xattrs after accounting
for the 190,684 SELinux labels that Chunkah filtered and the 11 component
hints it added. Chunkah also omitted the root directory entry.
Running Fedora's host Chunkah 0.7.1 on that exact same full `image.oci`
produced the same verified `chunked.oci` manifest digest as the pinned
container, confirming identical config and layer blobs for this input.

For the controlled payload upgrade, the test changed one byte in
`/usr/share/doc/base-files/copyright` and kept the generated-state layer
unchanged. The effective inventory matched at all 190,697 paths except for
that file's content hash. The test variant recompressed the edited base
tar stream with Python gzip level 6; the original base used `umoci-native`'s
gzip writer, so the measured bytes apply to this particular compressed variant.

The native pair passed unattended ARM64 QEMU install, upgrade, and rollback
at these exact digests, with `/var` persisting through both reboots:

- A: `sha256:fde6686ec258dbc7c09a74842b0a8c894b07a92439ca753454ee3930ea567400`
- B: `sha256:5608e272e5035030af6b4b56da9d398dcae317366b1a75de3319a2df53f23206`

SSH was ready after 102, 134, and 88 seconds. The registry access log recorded
one successful layer response of **6,043,873,364 bytes** for the changed
base blob. Bootc reused the generated-state blob. This measures compressed
layer response bytes and excludes the config and manifest responses.

The Chunkah layouts built from the same native pair also passed unattended
ARM64 QEMU install, upgrade, and rollback with persistent `/var`:

- A: `sha256:916596019045f4dfb804e782fdda3463506361787b3bd4c8a8fc0fcc95d9e0d0`
- B: `sha256:2b7eafb940263946c2bc6fb2bd9fab49008fef6a7ad2e3b34a23883dd9103262`

SSH was ready after 90, 130, and 78 seconds. Both layouts had 190,696
effective paths and identical runtime configuration; only the selected
file's content hash changed. Bootc reused 11 of 12 layers. The registry
served **1,086,034,110 compressed layer bytes**, 82.03% less than the
two-layer native layout for this change.

[meta-bootc]: https://github.com/oerosproject/meta-bootc/tree/0b2c8ec12fb3f65fbe87fe1c9ea28533c0ae0360
[rootfs-class]: https://github.com/oerosproject/meta-bootc/blob/0b2c8ec12fb3f65fbe87fe1c9ea28533c0ae0360/meta-bootc/classes-recipe/bootc-image.bbclass
[oci-class]: https://github.com/oerosproject/meta-bootc/blob/0b2c8ec12fb3f65fbe87fe1c9ea28533c0ae0360/meta-bootc/classes-recipe/bootc-oci-image.bbclass
[oci-backend]: https://github.com/ni/meta-virtualization/blob/nilrt/master/wrynose/classes/image-oci.bbclass
[disk-class]: https://github.com/oerosproject/meta-bootc/blob/0b2c8ec12fb3f65fbe87fe1c9ea28533c0ae0360/meta-bootc/classes-recipe/bootc-disk-image.bbclass
[tests]: https://github.com/oerosproject/meta-bootc/blob/0b2c8ec12fb3f65fbe87fe1c9ea28533c0ae0360/meta-bootc/lib/oeqa/runtime/cases/bootc.py
[oeros]: https://github.com/oerosproject/meta-oeros/blob/92b22c3f1d8bb925a419c46fa824a726bd4a3f5d/docs/containers.md
