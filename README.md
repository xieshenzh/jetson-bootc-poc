# Jetson bootc PoC

Evaluate bootc as the OS deployment and update mechanism for Jetson Orin.
The target is **a Yocto-built ARM64 bootc OCI image based on Jetson Linux
R39.2.1 (JetPack 7.2.1)**, with OpenShift Tekton running the build in CI.
The direct build tests whether bootc can deploy the stock NVIDIA kernel, BSP,
and JetPack userspace before integrating that approach into Yocto.

## Target workflow and remaining work

For a step-by-step build, artifact handoff, and physical Orin Nano test procedure,
see the [Jetson Orin Nano hardware test guide](docs/jetson-orin-hardware-test.md).
For the NVIDIA and OE4T inputs, references, and bootc workarounds, see
[NVIDIA Jetson provenance and integration](docs/nvidia-jetson-provenance.md).
For the upstream build comparison and a proposed exporter experiment with the
same NVIDIA inputs, see [What we learned from meta-bootc](docs/meta-bootc-build-notes.md).

1. **Build from the official NVIDIA inputs.** Verify NVIDIA's R39.2.1 ARM64
   sample rootfs and matching BSP, then apply the BSP with `apply_binaries.sh`.
   Preserve NVIDIA's stock kernel, matching modules, firmware, and existing
   userspace packages. Record the package manifest, verify the stock components
   against the BSP-applied baseline, and document the additions and configuration
   changes required for bootc. Test plain OSTree without ComposeFS: the stock
   kernel disables EROFS and fs-verity.
2. **Produce the image with Yocto.** Use the `jetson-stock-bootc-image` BitBake recipe to consume
   the official NVIDIA inputs and reuse the verified assembly and export steps
   where practical. Pin tools and dependencies and check reproducibility in
   clean Yocto builds. Standard OE4T `meta-tegra` image recipes assemble an
   OpenEmbedded rootfs, so the existing profiles do not produce this artifact.
3. **Validate the installed image.** Install to a blank virtual disk under ARM64
   QEMU and capture the boot result. Where the stock kernel boots in QEMU, verify
   A → B → A with booted OCI digests and `/var` persistence. On physical Orin,
   use the official Jetson ISO installation as the stock reference, and validate
   the Jetson boot chain, storage, networking, upgrade, rollback, persistence,
   and a CUDA smoke test using separate deployment media.
4. **Automate and document the workflow.** Extend Tekton to build the Yocto
   artifact, run the applicable lifecycle checks, and retain
   digests, manifests, and logs on the builder. Verify the PipelineRun in a
   dedicated OpenShift project and document build, deployment, and rollback steps.

### Build the stock image with BitBake

On an ARM64 Linux builder with kas and rootless Podman, download the two
official JetPack 7.2.1 archives listed below into a local directory. The BSP
installer also requires `sudo -n podman` to create devices inside its chroot.
Run from this checkout:

```sh
export JETSON_STOCK_INPUTS="$HOME/jetson-vendor-inputs-7.2.1"
kas build kas/orin-nano-stock-7.2.1.yml
```

The stock profile shares the pinned Wrynose and `meta-tegra` configuration
with the existing Orin Nano profile. It uses `meta-tegra`'s Orin machine and
L4T release metadata to select the BSP, and installs the NVIDIA components
through the official BSP installer and Debian packages. The BitBake target
reuses the direct-build bootc assembly and checks; it does not run the generic
OpenEmbedded image recipe or rebuild NVIDIA's kernel.

The build writes the OCI layout, `image.digest`, `image-artifact.json`, and
verification manifests to
`build/tmp/deploy/images/jetson-orin-nano-devkit-nvme/jetson-stock-bootc/`.

To compare the native `umoci` exporter against the same stock build, use
`kas build kas/orin-nano-stock-umoci.yml`. It retains `image.oci` and adds
`image-umoci.oci` after checking that the original layer contents match. See the
[exporter comparison](docs/meta-bootc-build-notes.md#compare-oci-exporters-with-identical-inputs)
for prerequisites and artifact names.

The verified standard BitBake build produced ARM64 manifest digest
`sha256:9556bcec79aa7dd456b997c989ab609fb19445a56288fa24c344130f1547c234`.
All six layers verified. The build retained all 2,038 installed baseline
package versions, added 22 packages, and matched the direct build's package
inventories. The kernel, original initramfs, modules, and firmware matched the
BSP-applied baseline. The two OCI digests differ.

The BitBake image passed the ARM64 QEMU smoke test on a blank NVMe disk. It
reached `multi-user.target` on the stock `6.8.12-1021-tegra` kernel, authenticated
as root with an SSH terminal, and reported the expected booted OCI digest.
CUDA, cuDNN, and TensorRT returned their expected version values; Podman ran
the offline BusyBox container and Skopeo inspected the exported ARM64 archive.
Several Jetson-specific services reported failures on the generic QEMU board.

The [local ARM64 VM handover](docs/jetson-orin-hardware-test.md) includes
the Chunkah repack and private publication steps. The Graviton Tekton build
produced 12 Chunkah layers totaling 6,094,602,258 compressed bytes (down from
6,294,349,173 bytes across six layers). The separate EC2 QEMU tester installed
and booted the exact repacked artifact reported by Tekton:
`sha256:d1f7738281abb550c0e6c8ccdc207226a62b738faf9716519ae3bc41546af7ce`.

Run the smoke test against the resulting `image.oci`:

```sh
bash direct-build/test-stock-vm.sh \
    build/tmp/deploy/images/jetson-orin-nano-devkit-nvme/jetson-stock-bootc/image.oci \
    "$HOME/jetson-stock-yocto-qemu"
```

Append `--shell` to open an authenticated root terminal after the smoke test.

To validate an update between two distinct stock builds, pass their OCI layouts
in baseline and update order:

```sh
bash direct-build/test-stock-vm.sh /path/to/baseline/image.oci \
    "$HOME/jetson-stock-yocto-lifecycle" --lifecycle /path/to/update/image.oci
```

The lifecycle test requires `nc` on the builder and uses a temporary
builder-loopback registry on port 5550.
It checks the booted digest after installation, upgrade and rollback, and
checks that a test file in `/var` survives both transitions. Each boot has a
10-minute SSH deadline by default (`QEMU_BOOT_TIMEOUT` overrides it in
seconds). The output includes `boot-phases.tsv`, per-phase SSH diagnostics,
`layer-comparison.json` for OCI blob reuse, and `upgrade.log` for bootc's
actual layer transfer.
The local lifecycle exercise also passed between two BitBake stock images using
`bootc upgrade` and `bootc rollback`. The expected digest and `/var` marker were
present after both reboots.

## Direct-build experiments: JetPack 7.2.1

`direct-build/` builds bootc OCI images without Yocto. The Orin build applies
the pinned [bootc-jetson](https://github.com/yeetypete/bootc-jetson) reference
recipe to Ubuntu 24.04 ARM64, installs the Orin Linux kernel and signed NVIDIA
R39.2.1 packages, and adds CUDA runtime, cuDNN, and TensorRT. This path assembles
Jetson Linux from its package repositories; it does not import the sample
rootfs tarball. The build produces a sealed EFI kernel image, an OCI layout, a
digest, and the installed Debian package manifest. OCI artifacts stay local.

The direct Orin build produced a 3.8 GiB OCI layout at manifest digest
`sha256:401eb0a79dee917bd5dc72c026f900f08da42f98a86b93c6ad99ea09c5eeae3c`.
The OCI config and all 129 layer digests were independently verified.
`bootc container lint` passed 14 checks and skipped one. The package manifest
contains the Canonical Tegra kernel and matching modules, L4T R39.2.1, CUDA
13.2, cuDNN 9.20, and TensorRT 10.16. The sealed ARM64 EFI kernel is unsigned.

On ARM64 Linux with Podman and Git, run the following from this checkout. Use
new output directories on a Linux filesystem, with space for the intermediate
images and the OCI layouts. On macOS, run inside the ARM64 Linux build VM.

```sh
bash direct-build/build-image.sh "$HOME/jetson-bootc-orin"
```

### Build from NVIDIA's published sample root filesystem

Download the R39.2.1 **Sample Root Filesystem** and **Driver Package (BSP)**
from the [JetPack 7.2.1 release page](https://developer.nvidia.com/embedded/jetpack/downloads/archive-7.2.1).
On an ARM64 Linux builder, use the same Podman storage for both commands below.
The preparation script checks NVIDIA's published hashes and runs
`apply_binaries.sh` in a disposable Ubuntu build container. The second command
builds the experimental ComposeFS image. It retains NVIDIA's BSP userspace
but substitutes the same Canonical Orin Tegra kernel as the package-based
build. The `orin-stock` target below uses plain OSTree with NVIDIA's original
kernel, which disables EROFS and fs-verity.

```sh
mkdir -m 700 "$HOME/jetson-vendor-prep"
sudo bash direct-build/prepare-vendor-rootfs.sh \
    /path/to/Tegra_Linux_Sample-Root-Filesystem_R39.2.1_aarch64.tbz2 \
    /path/to/Jetson_Linux_R39.2.1_aarch64.tbz2 \
    "$HOME/jetson-vendor-prep" localhost/jetson-bootc-poc-orin-vendor-base:7.2.1
sudo bash direct-build/build-image.sh "$HOME/jetson-bootc-orin-vendor" orin-vendor \
    localhost/jetson-bootc-poc-orin-vendor-base:7.2.1
```

This variant retains the desktop packages from the NVIDIA sample and sets
the multi-user target as its default. Provision login access separately for deployment.
The verified sample-rootfs build produced a 6.0 GiB OCI layout at manifest
digest `sha256:f473e811c52a23f8155825898ecef7c62dd5860a1176bffd04a4a0cda0f7902c`.
The ARM64 config and all 129 layer digests matched. Bootc lint passed 14 checks
and skipped one. The image retains Ubuntu Desktop and the R39.2.1 release
marker, includes CUDA 13.2, cuDNN 9.20 and TensorRT 10.16, and carries an unsigned
UKI with kernel `6.8.0-1036-nvidia-tegra`.

`bootc install to-disk` installed this OCI with the ComposeFS backend onto a
blank 24 GiB disk and installed systemd-boot. QEMU `virt-10.1` booted that disk
as NVMe and selected the installed UKI. The diagnostic boot used the QEMU
device tree (`acpi=off`) and overrode the boot entry with `console=ttyAMA0,115200`,
`earlycon=pl011,0x09000000`, and `nokaslr`, keeping the ComposeFS arguments.
The installed Tegra kernel found the emulated NVMe device, mounted the EROFS
ComposeFS root, and switched into Ubuntu 24.04.4 userspace. The longer probe
did not reach the multi-user target or a login prompt before its timeout:
NVIDIA's OP-TEE service failed, and the serial gettys timed out waiting for
their devices. The OCI retains the original Jetson kernel command line.

### Direct build with the stock NVIDIA kernel

Prepare the same vendor base as above, then build `orin-stock` in a new
directory. The OCI layout, digest, package inventories, and BSP file checksums
are written there. This target keeps the stock BSP boot files and includes
a separate initramfs for bootc's plain OSTree deployment. It adds bootc, OSTree,
container tools, and selected JetPack runtime packages (CUDA runtime, cuDNN,
and TensorRT).
The build compares installed package versions and the contents of the stock
boot files, firmware, and modules against the BSP-applied input image.

The verified direct build produced manifest digest
`sha256:5a62632222fde10e8899ceebd9cb93235cab165872ed53e64ea966c06c1c8b34`.
The ARM64 OCI config and all six layers verified. All 2,038 installed baseline
packages kept their versions, 22 packages were added, and `dpkg --audit` was
clean. Bootc lint completed with six warnings covering the intentional lack of
ComposeFS and inherited Ubuntu/BSP filesystem layout and state. Stock boot-file,
module, and firmware checksums and symlink targets matched the BSP-applied
baseline. The bootc kernel payload is byte-identical to NVIDIA's
`6.8.12-1021-tegra` `/boot/Image`. The separate initramfs uses Ubuntu's
`initramfs-tools` with an OSTree root setup hook and the NVMe driver. OSTree
uses libarchive to import the OCI image and its systemd generator to expose
the installed boot entries at runtime.
Podman's package setup runs during the image build, so the build removes the
storage metadata it generates. This lets the deployed system select and
initialize its own storage driver on first use.

```sh
sudo bash direct-build/build-image.sh "$HOME/jetson-bootc-orin-stock" orin-stock \
    localhost/jetson-bootc-poc-orin-vendor-base:7.2.1
bash direct-build/test-stock-vm.sh "$HOME/jetson-bootc-orin-stock/orin-stock.oci" \
    "$HOME/jetson-bootc-orin-stock-test"
```

Append `--shell` to the test command to open a root terminal in the guest
after the automated checks. Exiting the shell shuts the VM down. The test
uses a one-time SSH key and forwards only builder loopback port 5542
(`QEMU_SSH_PORT` overrides it). The GRUB adapter, SSH setup, and overrides for
services that block startup on generic QEMU hardware are applied to the test
disk only. Use `bootc status`, `uname -r`, `dpkg-query`, and `systemctl --failed`
from the guest to inspect the installation.

The automated checks require an authenticated SSH session with a terminal,
`multi-user.target`, the expected kernel and booted OCI digest, and a readable
JetPack package database. The runtime checks load CUDA, cuDNN, and TensorRT and
call their version APIs without a GPU. They also run an offline BusyBox
container with Podman and inspect the exported ARM64 OCI archive with Skopeo.
The command outputs are saved in the test directory.

The image configures OSTree mount points, keeps the package database with the
deployment, disables automatic APT updates, and defaults to `multi-user.target`
instead of NVIDIA's first-boot desktop setup. The QEMU test uses ARM64 UEFI,
Fedora GRUB with `blscfg`, Skopeo, OpenSSH, and noninteractive `sudo` for loopback
disk installation. `bootc install to-filesystem --bootloader none` deployed the
image to a blank emulated NVMe disk. QEMU `virt` booted the generated BLS entry
with `acpi=off`, `console=ttyAMA0,115200`, `earlycon=pl011,0x09000000`, and
`nokaslr`. The stock kernel mounted the OSTree deployment and Ubuntu reached
`multi-user.target`. The test authenticated over SSH, allocated a terminal,
matched the running kernel and `bootc status --json` digest, and queried the
installed packages. The CUDA 13.2, cuDNN 9.20, and TensorRT 10.16.2 version calls
passed inside the guest. Podman ran the offline container, and Skopeo inspected
the ARM64 OCI archive. QEMU then powered off cleanly. `systemctl --failed`
still showed Jetson-specific units and NVIDIA's first-boot swapfile service.
The later lifecycle exercise used this image as the baseline and rollback
target. The physical Jetson boot chain and GPU execution remain unverified.

### ARM64 VM lifecycle

The companion VM target uses the same Ubuntu and bootc build stages and a
generic ARM64 kernel. It exercises bootc on a disposable QEMU disk; Orin
firmware, CUDA execution, and other board hardware still require an Orin.
For the VM test, also install `skopeo`, Python 3, and ARM64 QEMU/UEFI firmware. The
test uses `sudo` for loopback disk installation and binds a disposable registry
and SSH port to loopback (5500 and 5522). `AARCH64_EFI_DIR` overrides the default
Fedora firmware directory (`/usr/share/edk2/aarch64`).

```sh
ssh-keygen -t ed25519 -N '' -f "$HOME/jetson-poc-vm-key"
bash direct-build/build-image.sh "$HOME/jetson-poc-a" vm "$HOME/jetson-poc-vm-key.pub" a
bash direct-build/build-image.sh "$HOME/jetson-poc-b" vm "$HOME/jetson-poc-vm-key.pub" b
bash direct-build/test-vm.sh "$HOME/jetson-poc-a" "$HOME/jetson-poc-b" \
    "$HOME/jetson-poc-vm-key" "$HOME/jetson-poc-test"
```

The VM test records the installed, upgraded, and rolled-back deployments as
JSON and checks that a marker written under `/var` survives both reboots.
The companion passed the full lifecycle on a blank ARM64 QEMU disk using
UEFI/systemd-boot: install A, upgrade to B, and roll back to A. The harness
verified each booted OCI digest over SSH and confirmed that the `/var` marker
survived both reboots.

The checksum-verified NVIDIA R39.2.1 installer ISO reached `L4TLauncher.efi`
from both USB and CD-ROM in QEMU `virt-10.1`. The launcher reported missing
`EFI_HASH2_SERVICE_BINDING_PROTOCOL` and L4T Support protocols. It never
started the Linux kernel or installer, and the test NVMe disk stayed blank.

## Existing Yocto build targets

These profiles build a rootfs from OpenEmbedded recipes and use the NVIDIA BSP
integration from [OE4T `meta-tegra`](https://github.com/OE4T/meta-tegra) for
Jetson targets. The Scarthgap profiles use Poky; the Wrynose profile uses
`nodistro` with systemd. None imports the Ubuntu sample rootfs tarball.

| KAS configuration | What it builds | What it can validate |
| --- | --- | --- |
| `kas/qemuarm64.yml` | Yocto ARM64 image with bootc/OSTree and a QEMU kernel | Generic OS boot, upgrade, and rollback on a disposable ARM64 QEMU disk |
| `kas/orin-nano-bsp.yml` | `core-image-minimal` with the standard `meta-tegra` flash bundle | Jetson Orin Nano Developer Kit BSP baseline |
| `kas/orin-nano-bootc.yml` | The same reusable bootc image recipe with the Orin Nano kernel and BSP | Tegra bootc artifact construction; hardware install and boot are separate milestones |
| `kas/orin-nano-jetpack-7.2.1.yml` | Bootc OCI with the OE4T Wrynose Orin BSP and CUDA runtime, cuDNN, and TensorRT | JetPack 7.2.1 Yocto port; hardware install and boot are separate milestones |

The original three profiles are pinned to Scarthgap and use **Jetson Linux
R36.5.2 / JetPack 6.2.3** for Orin. The JetPack 7.2.1 target uses Wrynose and
the `jetson-orin-nano-devkit-nvme` machine via
[NVIDIA's supported Yocto path](https://docs.nvidia.com/jetson/archives/r39.2.1/DeveloperGuide/AR/YoctoOnJetson.html).
Its BitBake, OE-Core, and
`meta-tegra` revisions come from
[OE4T's Wrynose snapshot](https://github.com/OE4T/tegra-demo-distro/tree/a644a900e6e1de4819b9b235888f410d534d53c5).

Run builds as a non-root user on a [Yocto-compatible Linux host](https://docs.yoctoproject.org/scarthgap/ref-manual/system-requirements.html)
with KAS (manifest format 16). On macOS, run KAS in an ARM64 Linux VM such as
Lima; keep the checkout and build directories on the guest's Linux filesystem.
Budget space for both toolchains, the NVIDIA downloads, and the OCI outputs.
A 140 GiB builder holding the direct-build outputs ran out of build headroom
when compiling Wrynose and Scarthgap concurrently.
For the bootc configs, put `buildah` (rootless configured), `chunkah` (with
`build --arch` support), `ostree`, `ostree-encap`, and `skopeo` on the KAS
process's `PATH`. The base-layer exporter calls `skopeo` to read back the OCI
manifest after writing it.

From the project root, choose a profile and run:

```sh
profile=orin-nano-jetpack-7.2.1 # or qemuarm64, orin-nano-bsp, orin-nano-bootc
export KAS_WORK_DIR="$PWD/.kas/work"
export KAS_BUILD_DIR="$PWD/build-$profile"
mkdir -p "$KAS_WORK_DIR"
kas shell "kas/$profile.yml" -c "export PATH=\"\$PATH:$HOME/bin\"; exec bitbake generic-chunked-bootc-image"
```

The example expects custom host tools in `~/bin` or on KAS's system `PATH`.
Add `-g` to the BitBake command to validate the graph without building. For
the BSP baseline, use `kas build kas/orin-nano-bsp.yml` or run
`bitbake -g core-image-minimal` in its KAS shell. Outputs are under
`build-<profile>/tmp/deploy/images/<machine>/`. The bootc profiles produce
OCI layout directories:

- `generic-chunked-bootc-image.oci`: single-layer inspection artifact.
- `generic-chunked-bootc-image-chunked.oci`: raw chunkah output.
- `generic-chunked-bootc-image-base.oci`: OSTree base layer input.
- `generic-chunked-bootc-image-hybrid.oci`: the candidate install image for the
  inherited **bootc 1.1.0** path. The other OCI layouts are intermediate outputs.

On ARM64 the bootc 1.1.0 installer calls `bootupctl` to install an EFI
bootloader. `tekton/test-yocto-vm.sh` supplies a test-only installer adapter
that writes Fedora's ARM64 GRUB fallback loader to the test disk's ESP. GRUB
reads the active OSTree Boot Loader Specification entries on every boot. The
test also configures the guest to access its disposable loopback registry.
In-guest bootc operations require target `skopeo` for registry pulls and Podman
for image-store maintenance. For the VM images, the Tekton runner supplies
these through `CHUNKED_BOOTC_SKOPEO_STATIC` and `CHUNKED_BOOTC_PODMAN_STATIC_DIR`.
The test guest uses Podman's `vfs` storage driver so image pruning works without
overlayfs support in the QEMU kernel.
The shared layer supplies no EFI payload and does not enable insecure test
registries by default.

## Yocto build and deployment results

The three Scarthgap profiles passed BitBake dependency-graph generation (`bitbake -g`)
and a dry run (`bitbake -n`) in an ARM64 Fedora 43 guest under Lima. The
Wrynose Orin Nano NVMe profile completed a full BitBake build and produced a
1.8 GiB hybrid OCI layout with manifest digest
`sha256:9c56cf30cf9473ac57609539728789cbdb20befa11100abfc322490abed6f88f`.
The ARM64 image config and all 33 layer digests verified. The packaged
`6.8.12-l4t-r39.2.1-1021.21` kernel and initramfs match the BitBake deploy
artifacts byte for byte. The package manifest contains bootc 1.1.0, CUDA driver
and runtime 13.2.86, cuDNN 9.20.0.46, and TensorRT 10.16.2.10 (`libnvinfer10`).
Jetson hardware validation is still pending.

1. **VM:** The QEMU harness installs the `qemuarm64` hybrid into a disposable
   virtual disk, then starts the installed kernel and initramfs from UEFI.
   Two fresh Scarthgap BitBake images passed blank-disk install A → upgrade B →
   rollback A under ARM64 QEMU with kernel `6.6.162-yocto-standard`. The booted
   digest and `/etc/chunked-bootc-version` matched at every step, and the `/var`
   marker survived both reboots. A and B had these OCI manifest digests:

   - A: `sha256:188643474e88ca37fd161f2b3fe032c983af816ea950b176a5f67f17920f0466`
   - B: `sha256:97dc7d63e8831fa3b8c5531ddda0be1478437490bd3742980bf7fa6f30894180`
2. **Jetson BSP baseline:** Boot stock Jetson Linux on the target board or run
   the `orin-nano-bsp` image using the board's matching `meta-tegra` flash
   instructions. Confirm serial console, storage, and networking. Exercise the
   GPU on a baseline that has the required CUDA userspace installed; the minimal
   image does not include the full JetPack stack.
3. **Jetson bootc:** Keep the known-good firmware and stock disk. On separate
   supported media, integrate the Orin kernel, initramfs storage modules, DTB
   handoff, and an EFI bootloader that follows the bootc deployment. Repeat the
   A → B → A test with the Orin image, then run the actual CUDA or camera
    workload. A generic ARM64 VM cannot validate Jetson UEFI, drivers, or hardware
    acceleration. The Orin bootc build emits an OCI layout; flashing still
    requires a Jetson-specific deployment workflow.

## OpenShift Tekton pipeline

[`tekton/pipeline.yaml`](tekton/pipeline.yaml) runs kas and BitBake **inside
the Tekton pod** using `yocto-builder-image`. It exports a bootc OCI layout
and its manifest digest for a later publication or install test.

[`tekton/yocto-bootc-task.yaml`](tekton/yocto-bootc-task.yaml) adapts the
model-independent build step from `hummingbird-ros2-poc`'s Phase 4 Tekton
pipeline. It keeps the digest-pinned builder image and the source, output,
and cache workspace contract. The task accepts a kas config, BitBake target,
OCI layout path, and expected target platform. Your recipe chooses how to
build and chunk the image. For OpenEmbedded rootfs images, reuse
`meta-chunked-bootc` and select the installable `*-hybrid.oci` output (the
`*-chunked.oci` output alone lacks the encapsulated OSTree base).

Use the ROS2 project's `openshift/yocto-builder.Containerfile` under
`yocto-poc/bootc-chunked-inference/` to build `yocto-bootc-builder:5.2` with
Podman or with its OpenShift `phase4-builder-buildconfig.yaml`. Supply the
resulting registry image by digest. The worker must be able to run the
**builder image**; the expected platform refers to the **target OCI image**.
Recipes that execute target binaries may also require a matching worker
architecture. Run BitBake as a
non-root user with writable Linux output/cache volumes and the container
permissions required by your recipes' assembly tools.

In a dedicated Tekton namespace, server-side dry-run and apply
`tekton/yocto-bootc-task.yaml` and `tekton/pipeline.yaml`. The example below
assumes this checkout is staged at the root of `yocto-source` and uses multiple
PVCs in one TaskRun. On upstream Tekton, that requires the `pipelineruns`
coscheduling mode; with the default `workspaces` mode, use one PVC with a
separate `subPath` directory for each workspace instead:

```yaml
apiVersion: tekton.dev/v1
kind: PipelineRun
metadata:
  generateName: qemuarm64-bootc-build-
spec:
  pipelineRef:
    name: yocto-bootc
  timeouts:
    pipeline: 13h
  params:
    - name: yocto-builder-image
      value: registry.example.com/ci/yocto-bootc-builder@sha256:REPLACE_WITH_BUILDER_DIGEST
    - name: kas-config
      value: kas/qemuarm64.yml
    - name: image-target
      value: generic-chunked-bootc-image
    - name: oci-layout
      value: tmp/deploy/images/qemuarm64/generic-chunked-bootc-image-hybrid.oci
    - name: expected-platform
      value: linux/arm64
  workspaces:
    - name: source
      persistentVolumeClaim:
        claimName: yocto-source
    - name: build-tools
      persistentVolumeClaim:
        claimName: yocto-source
    - name: output
      persistentVolumeClaim:
        claimName: yocto-output
    - name: cache
      persistentVolumeClaim:
        claimName: yocto-cache
```

For another project, stage its checkout in `source` and bind this repository
at `build-tools`. Reuse the same Task via `taskRef` in a Pipeline. A later
task can mount the same output workspace and consume the `oci-layout` and
`image-digest` results for publication or install validation. The `artifact-report`
result points to `image-artifact.json`. Both paths are relative to the output
workspace. The build task checks the platform and bootc label and verifies the
SHA-256 and size of the manifest, config, and every layer before writing these
results. The report records the layout path relative to the report, manifest
digest, platform, layer count, and total stored layer bytes. The selected layout
must contain one image manifest. Board install and lifecycle checks belong in
the consuming pipeline.

To verify a transferred layout against its recorded manifest digest before
installing or copying it to a private registry, run:

```sh
python3 scripts/verify-bootc-oci.py /path/to/image.oci \
    --platform linux/arm64 --expected-digest "$expected_digest"
```

### Stock Jetson build in Tekton

For the stock NVIDIA Ubuntu/BSP image, set `kas-config` to
`kas/orin-nano-stock-tekton.yml`, `image-target` to `jetson-stock-bootc-image`,
and `oci-layout` to
`tmp/deploy/images/jetson-orin-nano-devkit-nvme/jetson-stock-bootc/image.oci`.
Keep `expected-platform: linux/arm64`. Bind a dedicated PVC containing the
two official archives at its root to the optional `inputs` workspace. For a
Chunkah repack, set `oci-transform` to `tekton/chunk-stock-image.sh`. The
pipeline retains the original BitBake output and reports the digest of the
repacked layout in `image-artifact.json`; `source-image.digest` records the
original digest. Use the repacked digest for the EC2 install test.

Schedule the stock build on a native ARM64 worker (set
`spec.taskRunTemplate.podTemplate.nodeSelector.kubernetes.io/arch: arm64` in
the PipelineRun). This profile needs a qualified ARM64 builder image with
the [stock host prerequisites](#build-the-stock-image-with-bitbake),
including Podman with build contexts and image mounts, `jq`, and provision
for NVIDIA's rootful `apply_binaries.sh` step while BitBake runs as non-root.
Confirm that nested Podman, noninteractive `sudo`, and device-node creation
work under the dedicated build service account's approved pod security
configuration. [`tekton/yocto-stock-builder.Containerfile`](tekton/yocto-stock-builder.Containerfile)
extends the generic builder with those tools. Build the generic image on
ARM64 with `--build-arg KAS_IMAGE=ghcr.io/siemens/kas/kas:5.2-debian-trixie`
to get a base compatible with Podman 5, then build the stock extension with
`--build-arg YOCTO_BUILDER_IMAGE=<generic-builder-image>`. Pass the pushed
stock builder's digest to the PipelineRun.

For a dedicated Kubernetes builder, scope the extra permissions to the stock
build step. Run it as UID/GID `1001` with a writable Podman store for each of
rootful (`/var/lib/containers/storage`) and rootless
(`/home/builder/.local/share/containers/storage`) operation. Both stores can
be per-pod `emptyDir` volumes on the node's Linux filesystem. A privileged
step supports the nested device and mount operations. Copy the generic Task
and Pipeline under stock-specific names and point the copied Pipeline's
`taskRef` at the stock Task. Apply these additions to that Task's `spec`:

```yaml
volumes:
  - name: rootful-store
    emptyDir: {}
  - name: rootless-store
    emptyDir: {}
steps:
  - name: build
    # Keep the generic build step's image, environment, and script.
    securityContext:
      privileged: true
      runAsUser: 1001
      runAsGroup: 1001
    volumeMounts:
      - name: rootful-store
        mountPath: /var/lib/containers/storage
      - name: rootless-store
        mountPath: /home/builder/.local/share/containers/storage
```

Set `spec.taskRunTemplate.podTemplate.securityContext.fsGroup: 1001` in the
stock PipelineRun so the build user can write its Podman store. Stage the
checkout and archives with permissions for that user and make the output
and cache directories writable. BitBake requires working unprivileged user
namespaces for task network isolation; verify this on the worker, especially
on Ubuntu hosts with AppArmor user-namespace restrictions.

The earlier VM-delegating tasks are retained in
[`tekton/ssh-pipeline.yaml`](tekton/ssh-pipeline.yaml) for existing callers.

## Reuse and provenance

`meta-chunked-bootc/` is an OpenEmbedded `core` layer for Scarthgap and
Wrynose, independent of `meta-tegra` and the ROS2/inference payload. Add the
layer, use the example recipe or inherit `chunked-bootc` in your own image,
and include `bootc`, `ostree`, and the kernel packages (see the example recipe).
For a chunked bootc image, enable `chunked-bootc-chunkah` in `IMAGE_CLASSES`
and set `CHUNKED_BOOTC_HYBRID = "1"`. Enable `chunked-bootc-oci` and add `oci`
to `IMAGE_FSTYPES` if you also want the unchunked OCI.

The layer defaults to `aarch64` → `arm64` and `x86_64` → `amd64`, systemd and
plain OSTree, a usr-merged rootfs with one kernel release, and initramfs assets
compatible with OSTree `prepare-root`. Set `INITRAMFS_IMAGE`; override
`CHUNKED_BOOTC_KERNEL_IMAGE` or `CHUNKED_BOOTC_INITRAMFS` for different BSP
artifact paths or compression. Other architectures need an explicit
`CHUNKED_BOOTC_OCI_ARCH` and validation. The board's bootloader and install
layout remain BSP-specific. Set `CHUNKED_BOOTC_KARGS` only for extra
target-specific arguments. The stock Jetson recipe assembles a vendor Ubuntu
rootfs rather than an OpenEmbedded rootfs, so it belongs in `meta-jetson-stock`.

The layer was adapted from `yocto-poc/end-to-end-generic` in
`hummingbird-ros2-poc` at `6008aa02201deb0276a3a679b378c05b698e881b`, with the
OCI installer-probe fix from the newer `bootc-chunked-inference` layer. It
reuses the bootc and libostree recipes, initramfs hook, and chunking pipeline.
It takes the OCI architecture from the target, uses BitBake's deployed
kernel/initramfs names, and keeps test-specific policy out of the shared
defaults. The inference layer's OSTree slot-repair and privileged installer
scripts were specific to the old demo's storage and boot path.

Rob Woolley's [OEROS container build](https://github.com/oerosproject/meta-oeros/blob/92b22c3f1d8bb925a419c46fa824a726bd4a3f5d/docs/containers.md)
uses `meta-virtualization`'s `image-oci` to build layered application images and
writes publication metadata alongside their OCI layouts. The Jetson build
adopts the sidecar pattern for verification and private handoff. Woolley's
[meta-bootc](https://github.com/oerosproject/meta-bootc/blob/0b2c8ec12fb3f65fbe87fe1c9ea28533c0ae0360/meta-bootc/README.md)
pairs a bootc 1.16.4 OCI update image with a separate bootable UEFI WIC disk
and runs OEQA on QEMU and Raspberry Pi. The Jetson VM harness installs the
exported OCI itself so it can verify the exact digest booted across install,
upgrade, and rollback with the stock BSP and its bootc initramfs.

This repository contains build metadata and scripts; NVIDIA binaries are
fetched by the BSP recipes. Review the licenses of the selected BSP release
and runtime packages before distributing built artifacts.
