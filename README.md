# OnePlus 15 · PLK110 · UniXNU

[![Porting record](https://github.com/wanwei1028/UniXNU-infiniti/actions/workflows/porting-record.yml/badge.svg)](https://github.com/wanwei1028/UniXNU-infiniti/actions/workflows/porting-record.yml)
[![Source checks](https://github.com/wanwei1028/UniXNU-infiniti/actions/workflows/package.yml/badge.svg)](https://github.com/wanwei1028/UniXNU-infiniti/actions/workflows/package.yml)

**Community source preview for infiniti, SM8850 and Adreno 840.** This repository targets the iPhone17,2 iOS 27.0.1 (24A446) arm64e build interface. It publishes hardware sources, xMetal, Iris, the board configuration and reproducible host checks. There is no flashable image.

**一加 15 PLK110 社区移植源码预览。** 这里提供板级配置、硬件驱动源码和主机测试。早期集成版曾进入 SpringBoard。boot209 已完成写入回读，首次进入 iOS 仍待验证。完整启动集、设备身份、固件与本地部署工具不在本仓库。请勿直接套用分区参数。

| Source | Responsibility |
| --- | --- |
| [UniXNU framework](https://github.com/UniXNU/UniXNU/tree/71222d64edd2abc26488368adf49898a08c5b0ed) | Resolver, shared components and build tools |
| [SM8850 common](https://github.com/wanwei1028/UniXNU-sm8850-common/tree/ade58e4e9d08b88f51b08637e77563f02bc15b22) | SoC hardware descriptions, protocols and xMetal compiler |
| [Board kit](package/README.md) and [DTS](dts/infiniti.dts) | Pin assignments, reservations, CPU and display policy, touch and sensor handling |
| [xMetal client](drivers/xMetal/README.md) and [Iris core](drivers/QcomIris/README.md) | Metal submission, shader sources and video engine host tests |
| [Structured record](porting.toml) and [hardware observations](docs/HARDWARE.md) | Public scope, known limits and separate evidence from integrated builds |

## Source checks

Use a clean workspace with Git, Python 3.11 or later and `dtc`. The following Bash commands use the board-local iPhone profile. The numeric `27` alias selects iPadOS. The pinned framework discovers the profile in [os-profiles](os-profiles/ios-27.0.1-24A446) automatically.

```bash
git clone https://github.com/wanwei1028/UniXNU-infiniti.git
git clone https://github.com/UniXNU/UniXNU.git
cd UniXNU
git switch --detach 71222d64edd2abc26488368adf49898a08c5b0ed
git submodule update --init --recursive --depth 1 --jobs 4
device="$(cd ../UniXNU-infiniti && pwd)"
args=(-D "$device" --os ios-27.0.1-24A446)
./unixnu fetch "${args[@]}"
git -C "$device" diff --exit-code -- unixnu.lock
./unixnu defconfig infiniti_ios27_defconfig "${args[@]}"
./unixnu status --json "${args[@]}" > out/infiniti-status.json
./unixnu tree "${args[@]}"
./unixnu release --no-deps --check "${args[@]}"
python3 scripts/porting-record.py check --device "$device"
python3 "$device/scripts/check-source.py" out/infiniti-status.json
```

The lock covers ten Git feeds. Framework components use eight gitlinks at the selected framework commit. Some upstream catalog revisions differ from those gitlinks. The checker verifies the actual selected files against the framework tree. Package preflight resolves 105 patch paths and stops before building images. It does not establish that the whole patch series applies or that the device boots.

## Hardware checks

From the same framework directory, use Clang with ASan and UBSan. The resolved SoC checkout is already available.

```bash
soc=$(python3 -c 'import json; print(json.load(open("out/infiniti-status.json"))["profiles"]["soc"])')
bash "$soc/check-host.sh" "$PWD/kits/ArmSmmu4K"
bash "$device/scripts/hardware/check.sh" "$soc"
```

The SoC and board suites exercise 12 and 34 host cases respectively. The [Iris checks](drivers/QcomIris/README.md) use four independently hash-checked Linux sources and nine test programs. The [Metal checks](drivers/xMetal/README.md) require macOS, Xcode 27-series SDKs and Metal tools. To use their sibling-directory examples, check out the exact [SoC feed revision](feeds.toml) beside this repository or pass the resolved SoC path directly.

## What still needs integration

The private development builds used additional kernel, platform, graphics and runtime changes. This release omits the device-specific BSD archive, prelink payload, video service bridge, private runtime integrations, per-device secrets, production thermal data and vendor images. It cannot recreate the boot209 installation. The metadata records the original dedicated partition layout only. Never write an image based solely on those numbers.

Boot208 had video presentation failures despite successful decode. The last measured Settings scroll on boot206 showed 120.45 panel interrupts per second and 74.45 software latches per second. Sustained 120 FPS, continuous playback, app switching, automatic brightness and Geekbench GPU completion still require target validation. See [firmware inputs](docs/FIRMWARE.md) and [source notices](NOTICE.md).

For changes, follow the [device repository guide](https://unixnu.com/porting/device-repository), [SoC guide](https://unixnu.com/porting/soc-support) and [porting record requirements](https://unixnu.com/porting/records). This is an independent community port.
