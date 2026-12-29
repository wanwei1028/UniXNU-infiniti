#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Compile the SDK descriptor adapter for iOS and inspect host submissions."""
import argparse
import os
from pathlib import Path
import subprocess


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("framework", "soc", "build", "out"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--apple-reference", action="store_true", help="test real macOS Metal resources")
    parser.add_argument("--tsan", action="store_true")
    args = parser.parse_args()
    src = Path(__file__).resolve().parents[1]
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    gpu = args.soc.resolve() / "gpu"
    driver = args.framework.resolve() / "drivers/Adreno740"
    build = args.build.resolve()
    env = dict(os.environ, MESA_SHADER_CACHE_DISABLE="true", XDG_CACHE_HOME=str(out / "cache"))

    def run(*cmd):
        subprocess.run(cmd, cwd=out, env=env, timeout=120, check=True)

    for sdk, target in (("macosx", "macosx27.0"), ("iphoneos", "ios27.0")):
        if sdk == "macosx" and not args.apple_reference:
            continue
        run("xcrun", "--sdk", sdk, "metal", "-target", "air64-apple-" + target,
            "-std=metal4.0", "-O3", "-c", gpu / "xMetal/fixtures/draw.metal", "-o", sdk + ".air")
        run("xcrun", "--sdk", sdk, "metallib", sdk + ".air", "-o", sdk + ".metallib")
    common = ["-std=c++17", "-Wall", "-Wextra", "-Werror", "-fobjc-arc", "-fblocks",
              "-I", driver, "-I", gpu, "-I", src, "-I", gpu / "xMetal/include"]
    run("xcrun", "--sdk", "iphoneos", "clang++", *common, "-I", build / "ios/include",
        "-target", "arm64e-apple-ios27.0", "-O2", "-c", src / "xMetalRender.mm", "-o", "render-ios.o")
    inputs = [driver / "NativeAdrenoClient.cpp", src / "NativeSession.cpp", src / "IOKitChannel.cpp",
              src / "NativeCompute.cpp", src / "NativeDraw.cpp", src / "xMetal.mm",
              src / "xMetalLibrary.mm", src / "xMetalIOSurface.mm", src / "xMetalRender.mm", src / "tests/test_render_descriptors.mm"]
    variants = [("release", ["-O2"]), ("san", ["-O1", "-g", "-fsanitize=address,undefined",
                                               "-fno-sanitize-recover=all"])]
    if args.tsan:
        variants.append(("tsan", ["-O1", "-g", "-fsanitize=thread", "-fno-sanitize-recover=all"]))
    for mode, flags in variants:
        exe = out / ("test-render-descriptors-" + mode)
        run("xcrun", "--sdk", "macosx", "clang++", *common, "-I", build / "host/include", *flags,
            *inputs, build / "host/libxMetalAir.a", "-framework", "IOKit", "-framework", "CoreFoundation",
            "-framework", "Foundation", "-framework", "IOSurface", "-framework", "Metal", "-o", exe)
        run(exe, out / "iphoneos.metallib", *([out / "macosx.metallib"] if args.apple_reference else []))


if __name__ == "__main__":
    main()
