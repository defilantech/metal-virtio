# Changelog

All notable changes to this project will be documented in this file.

## [0.2.1](https://github.com/defilantech/metal-virtio/compare/v0.2.0...v0.2.1) (2026-12-18)


### Features

* **mtlcpp:** close remaining 1:1 gaps (bytesNoCopy deallocators, allocatedSize, Metal 4 render/ML) ([#56](https://github.com/defilantech/metal-virtio/issues/56)) ([c2d6b92](https://github.com/defilantech/metal-virtio/commit/c2d6b9243d31edd596b6e2acd65c40ba800b5fd2))
* **scripts:** add try-it.sh one-command quickstart and hardware report helper ([#52](https://github.com/defilantech/metal-virtio/issues/52)) ([7d9103f](https://github.com/defilantech/metal-virtio/commit/7d9103fad8db4fcff71fa9409be77baf0bd2b9b4))


### Performance Improvements

* **device:** pin non-mappable GPU weight blobs with best-effort mlock ([#55](https://github.com/defilantech/metal-virtio/issues/55)) ([3ba2634](https://github.com/defilantech/metal-virtio/commit/3ba2634dfc667913d8f28c8b2912802f96a63a86))
* **mtlcpp:** pipeline async batches and double-buffer Tier-2 staging ([#53](https://github.com/defilantech/metal-virtio/issues/53)) ([dd0a49b](https://github.com/defilantech/metal-virtio/commit/dd0a49b93274c99f993c1b9ea6525b49d64a7b8c))


### Documentation

* **container:** update patch count to thirteen after patch 0013 ([#57](https://github.com/defilantech/metal-virtio/issues/57)) ([143906b](https://github.com/defilantech/metal-virtio/commit/143906bf87d2dce4568409c11e6e2fbf44c12e05))

## [0.2.0](https://github.com/defilantech/metal-virtio/compare/v0.1.0...v0.2.0) (2026-12-13)


### ⚠ BREAKING CHANGES

* bump minor version for v0.2.0 (Python MLX, Tier-2 buffers, multi-tenant quotas, TensorFold runtime) ([#48](https://github.com/defilantech/metal-virtio/issues/48))

### Features

* bump minor version for v0.2.0 (Python MLX, Tier-2 buffers, multi-tenant quotas, TensorFold runtime) ([#48](https://github.com/defilantech/metal-virtio/issues/48)) ([364fcf1](https://github.com/defilantech/metal-virtio/commit/364fcf1b3f1920eb41c696aa2be6526d206384e7))
* **device:** add a per-container GPU memory budget ([#38](https://github.com/defilantech/metal-virtio/issues/38)) ([78fe07f](https://github.com/defilantech/metal-virtio/commit/78fe07f280f3c0c7647b773c200ec3b33970f91d))
* **device:** add per-context GPU memory, aperture and blob quotas ([#39](https://github.com/defilantech/metal-virtio/issues/39)) ([e40ae07](https://github.com/defilantech/metal-virtio/commit/e40ae0701cd8e2b8d8f455037c79f747ea10bc3a))
* **device:** measure multi-pod GPU compute contention and add CB shaping ([#41](https://github.com/defilantech/metal-virtio/issues/41)) ([67d470a](https://github.com/defilantech/metal-virtio/commit/67d470a731a5c9fd7ce88770d2082ed41f65c007))
* **k8s:** add capacity-aware GPU device plugin and host pod quota grants ([#40](https://github.com/defilantech/metal-virtio/issues/40)) ([bca3ea4](https://github.com/defilantech/metal-virtio/commit/bca3ea459c676c4e71b303ad4d3fb26902045aa8))
* **kernel:** add 16K-page guest kernel fragment and release artifacts ([#35](https://github.com/defilantech/metal-virtio/issues/35)) ([b9f2405](https://github.com/defilantech/metal-virtio/commit/b9f24052a87dc92b7bcf40f715ec36116189cc11))
* **mlx:** add Python mlx and mlx-lm Linux container support ([#44](https://github.com/defilantech/metal-virtio/issues/44)) ([b179032](https://github.com/defilantech/metal-virtio/commit/b17903235089f6b499ce3e7efa5634b7f8cfc003))
* **mtlcpp:** add ObjC C-API shims, fix Tier-2 reclamation, and add M5 Max Qwen4 benchmarks ([#46](https://github.com/defilantech/metal-virtio/issues/46)) ([721bd97](https://github.com/defilantech/metal-virtio/commit/721bd978b58a34bdb79dfb8c63750edb711db14c))
* **mtlcpp:** add Tier-2 host-backed buffers past the PCI BAR limit ([#45](https://github.com/defilantech/metal-virtio/issues/45)) ([574fae8](https://github.com/defilantech/metal-virtio/commit/574fae84a1d53157739640c41aba33b8df1db1d2))


### Bug Fixes

* **k8s:** add one-command kubelet serving certificate renewal ([#37](https://github.com/defilantech/metal-virtio/issues/37)) ([d70f127](https://github.com/defilantech/metal-virtio/commit/d70f127f27414caf594a9d20533f3a5292f5ba09))


### Performance Improvements

* **mtlcpp:** optimize MsgExec and guest runtime hot paths ([#43](https://github.com/defilantech/metal-virtio/issues/43)) ([54c4f4f](https://github.com/defilantech/metal-virtio/commit/54c4f4f160c7abddb623581703dc7da0a3a7138d))
* **mtlv:** cut per-token command buffer and blit round trips for llama.cpp ([#42](https://github.com/defilantech/metal-virtio/issues/42)) ([48e0e18](https://github.com/defilantech/metal-virtio/commit/48e0e180e3007ce494868cd9ecd5049892b4932e))


### Documentation

* add a README banner and the repository's social preview image ([#23](https://github.com/defilantech/metal-virtio/issues/23)) ([c496493](https://github.com/defilantech/metal-virtio/commit/c4964933bc4f020b16cd091342067c73f2e2c7fa))
* remove em dashes from CONTRIBUTING.md ([#30](https://github.com/defilantech/metal-virtio/issues/30)) ([ae8ff9f](https://github.com/defilantech/metal-virtio/commit/ae8ff9f165f160ba7d2071747c0bc8c0e36e2ba4))

## [0.1.0](https://github.com/defilantech/metal-virtio/releases/tag/v0.1.0) (2026-12-05)

Initial public prototype: Metal compute over `VZCustomVirtioDevice` (macOS 27+) for Linux VMs, `apple/container` (`--gpus`), and Kubernetes pods on Apple Silicon.
