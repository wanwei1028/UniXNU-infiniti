# Local firmware inputs

This source release covers the OnePlus 15 PLK110 hardware and xMetal baseline. [The firmware manifest](../proprietary-files.txt) records the four Adreno 840 files used by the full board's kernel build. Each pin identifies the exact bytes used for PLK110. The originating OTA build and partition paths are still unverified.

For a separate local build that uses the full board build scripts, place your own matching files in the board checkout's `.cache/firmware/adreno/` directory. Compare their sizes and SHA-256 digests with the manifest, then set `UNIXNU_INFINITI_GPU_FW_DIR` to the absolute path of that directory. The build checks the pins and embeds the files in the resulting kernel.

A separate full-system integration also uses an original iPhone17,2 iOS 27.0.1 (24A446) kernelcache. A separate UEFI build uses a local Mu-Silicium source checkout. Optional device features may use audio, sensor, video, Wi-Fi or Bluetooth firmware supplied by the operator. Keep proprietary inputs, device-specific calibration, and artifacts containing those materials in local storage.
