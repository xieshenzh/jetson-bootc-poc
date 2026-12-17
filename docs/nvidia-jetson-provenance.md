# NVIDIA Jetson inputs, references, and bootc integration

This records what the **Jetson Orin Nano stock bootc PoC** took from NVIDIA and OE4T, and what the project added. The validated artifact was built with kas and BitBake on Graviton Tekton, repacked with Chunkah, and tested on a separate ARM64 QEMU host. It uses Jetson Linux R39.2.1 / JetPack 7.2.1. See the [hardware test guide](jetson-orin-hardware-test.md) for the local ARM64 VM workflow and physical validation procedure.

## Official NVIDIA tools and artifacts

| Tool or artifact | How it was used |
| --- | --- |
| ARM64 Sample Root Filesystem: `Tegra_Linux_Sample-Root-Filesystem_R39.2.1_aarch64.tbz2` | Base Ubuntu userspace for the stock image. The build verified SHA-1 `9a991a4f94b09304d10a73c89da7d5feae11c303`. |
| ARM64 Driver Package (BSP): `Jetson_Linux_R39.2.1_aarch64.tbz2` | Source of the matching Jetson kernel, original initramfs, modules, firmware, and BSP userspace. The build verified SHA-1 `8fe9a3ac9a98550b6077df450441599141ba47fb`. |
| `Linux_for_Tegra/apply_binaries.sh` | Ran the installer shipped in the BSP against the sample rootfs. The [preparation script](../direct-build/prepare-vendor-rootfs.sh) imported the result into Podman. |
| JetPack Debian packages | Installed selected CUDA runtime, cuDNN, and TensorRT packages from the NVIDIA repositories. The [Containerfile](../direct-build/orin-stock.Containerfile) records the exact pins. A full CUDA development toolkit was not included in the tested image. |
| R39.2.1 Jetson ISO and `L4TLauncher.efi` | Used in a separate QEMU experiment to see whether the stock installer could provision the emulated NVMe disk. The launcher started, but the installer did not. The ISO remains the documented stock setup and recovery reference for the physical board. |

The [JetPack 7.2.1 release page](https://developer.nvidia.com/embedded/jetpack/downloads/archive-7.2.1) identifies the release downloads. The build compared package versions and stock boot-file inventories against the BSP-applied baseline. The kernel (`6.8.12-1021-tegra`), original initramfs, modules, and firmware matched; the bootc entry uses a separate initramfs.

## Documentation and projects that informed the design

| Reference | What we took from it |
| --- | --- |
| NVIDIA [Jetson Linux Quick Start](https://docs.nvidia.com/jetson/archives/r39.2/DeveloperGuide/IN/QuickStart.html) | Prepare `Linux_for_Tegra/rootfs` from the matching sample archive and apply the BSP with `apply_binaries.sh`. We reused that preparation sequence and exported the result as an OCI base instead of flashing it. |
| NVIDIA [Yocto on Jetson Platforms](https://docs.nvidia.com/jetson/archives/r39.2/DeveloperGuide/AR/YoctoOnJetson.html) | Use `meta-tegra` for the Jetson BSP and put product-specific image policy in a separate layer. The [stock image recipe](../meta-jetson-stock/recipes-core/images/jetson-stock-bootc-image.bb) lives in `meta-jetson-stock`, separate from the reusable bootc layer. |
| NVIDIA [Orin Nano BSP Setup](https://docs.nvidia.com/jetson/orin-nano-devkit/user-guide/latest/setup_bsp.html), [Quick Start](https://docs.nvidia.com/jetson/orin-nano-devkit/user-guide/latest/quick_start.html), and [CUDA Setup](https://docs.nvidia.com/jetson/orin-nano-devkit/user-guide/latest/setup_cuda.html) | Establish a known-good stock install and firmware baseline first, then compare boot, NVMe, and GPU behavior on the same board. The hardware plan uses `deviceQuery` and `vectorAdd` to exercise the real GPU; those checks have not been run on the bootc image. |
| NVIDIA Jetson AI Lab [Quick Start Guide with Yocto](https://github.com/NVIDIA-AI-IOT/jetson-ai-lab/blob/main/src/content/tutorials/setup/yocto-on-jetson.mdx) | Consulted as a reference for the prebuilt OE4T Yocto image and its board flashing flow. Its `demo-image-reference` was not the input to the stock bootc build. |
| [OE4T `meta-tegra`](https://github.com/OE4T/meta-tegra/tree/d0d54a8a9620bb1ad3a1d5b53d6e26bb81871689), the community BSP layer referenced by NVIDIA | Reused the `jetson-orin-nano-devkit-nvme` machine and `l4t_version` metadata to select the matching NVIDIA archives. The stock image used NVIDIA's release binaries rather than rebuilding the kernel or assembling an OpenEmbedded userspace. |
| [OE4T `tegra-demo-distro` Wrynose snapshot](https://github.com/OE4T/tegra-demo-distro/tree/a644a900e6e1de4819b9b235888f410d534d53c5) | Reused its compatible BitBake, OE-Core, and `meta-tegra` revision pins in the [shared kas configuration](../kas/wrynose.yml) and [Jetson base profile](../kas/orin-nano-jetpack-base-7.2.1.yml). The stock build did not import the demo distro's image recipes, package groups, or distro policy. |
| Community [`bootc-jetson`](https://github.com/yeetypete/bootc-jetson) | Adapted its bootc and OSTree tooling build. This is a separate upstream reference from NVIDIA and OE4T. |

## Gaps and workarounds

| Gap encountered | Workaround and result |
| --- | --- |
| **BSP preparation requires privileges that the normal BitBake build does not have.** `apply_binaries.sh` creates device nodes in its chroot. | Run the NVIDIA script in a disposable privileged ARM64 Podman container. Import the prepared rootfs into the build user's image store, with separate rootful and rootless stores in Tekton. Kas and BitBake run as UID/GID 1001. |
| **The stock Ubuntu/BSP filesystem was not a bootc deployment.** It had no OSTree root setup and kept deployment-specific package metadata in `/var`. | Add bootc and OSTree, keep the dpkg database under `/usr` with a compatibility symlink, and put home directories under persistent `/var`. Disable the automatic APT update timers and initialize Podman storage on the deployed system. Generate a second initramfs with Ubuntu `initramfs-tools`, NVMe support, and `ostree prepare-root`. Preserve the original NVIDIA initramfs. See the [stock Containerfile](../direct-build/orin-stock.Containerfile) and [initramfs hooks](../direct-build/orin-stock-initramfs/). |
| **The stock kernel disables EROFS and fs-verity.** | Use plain OSTree with ComposeFS disabled. Earlier ComposeFS experiments substituted a different Tegra kernel; the validated stock build preserved NVIDIA's kernel. |
| **The NVIDIA installer did not run in generic ARM64 QEMU.** `L4TLauncher.efi` reported missing `EFI_HASH2_SERVICE_BINDING_PROTOCOL` and L4T Support protocols, and never started the installer. | For virtual testing, install with `bootc install to-filesystem --bootloader none` and use a QEMU-only GRUB adapter to load OSTree's Boot Loader Specification entries. The [test harness](../direct-build/test-stock-vm.sh) provisions key-only SSH on the disposable disk. This exercised the stock kernel and bootc lifecycle on an emulated NVMe disk. |
| **The pinned Chunkah release does not read Ubuntu's dpkg database.** | Add component hints as filesystem extended attributes on a disposable copy, then [repack as ARM64 OCI](../tekton/chunk-stock-image.sh). The fixture update reused 11 of 12 layers. The one changed layer accounted for **1,086,017,481 bytes** of registry response bodies, about **18%** of B's compressed layer data; the measurement excludes manifest, config, and protocol overhead. |
| **Ubuntu Noble package updates can change Podman's dependency set.** On Dec 17, 2026, a rebuild failed the package baseline check after APT upgraded `login` and `passwd` as part of the `shadow` update. | The package check permits only the observed `login` and `passwd` transitions from `1:4.13+dfsg1-4ubuntu3.2` to `1:4.13+dfsg1-4ubuntu3.4`. Both versions are visible in the package manifests. Other baseline changes or removals still fail the build, and the BSP boot-file comparison is unchanged. |

## Validation boundary

The exact Chunkah-repacked image from Tekton passed a blank-NVMe install, authenticated SSH, and JetPack runtime version checks in ARM64 QEMU. The tester verified the booted manifest digest at each stage of **A → B → A** and checked that `/var` state survived both reboots.

The physical Orin Nano still needs a boot test that verifies Jetson UEFI loads the bootc-selected deployment with the board DTB, overlays, and required kernel arguments. Real GPU execution and board I/O also remain unverified. Red Hat Edge Manager is a separate integration: the stock image does not include `flightctl-agent` or enrollment configuration, and a managed update and rollback have not been tested. The [hardware test guide](jetson-orin-hardware-test.md) covers these remaining checks.
