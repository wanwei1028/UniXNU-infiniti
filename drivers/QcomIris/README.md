# Qualcomm Iris video driver

This source snapshot contains the Iris HFI session, buffer sizing, VPU control, and SMMU code, plus a V4L2-style decoder interface and host tests. The existing PLK110 video build also requires the board's VPU firmware, loader, and VideoToolbox integration.

The driver and tests carry GPL-2.0-only identifiers. The port draws on the Linux Qualcomm Iris driver under `drivers/media/platform/qcom/iris`. The unmodified Linux buffer calculator and HFI headers are listed by revision and SHA-256 in `tools/source-lock.json`. The fetcher verifies those four files and preserves their original notices. Their copyright is © 2022–2024 Qualcomm Innovation Center, Inc. See [LICENSE](LICENSE).

Run `tools/check.sh` with Clang and a UniXNU checkout containing `kits/ArmSmmu4K`. Set `ARM_SMMU_4K_DIR` to the kit path if the checkout is elsewhere. The tests use firmware and kernel stand-ins and require no device firmware or hardware.
