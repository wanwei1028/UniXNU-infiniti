#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Exercise the native command queue against a gated multi-fence transport."""
import argparse
import os
from pathlib import Path
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
for name in ("framework", "soc", "out"):
    parser.add_argument("--" + name, type=Path, required=True)
parser.add_argument("--tsan", action="store_true")
parser.add_argument("--gpu-clock", action="store_true")
args = parser.parse_args()
out = args.out.resolve()
out.mkdir(parents=True, exist_ok=True)
driver = Path(__file__).resolve().parents[1]
gpu = args.soc.resolve() / "gpu"
kmd = args.framework.resolve() / "drivers/Adreno740"
env = dict(os.environ, TMPDIR=str(out), CLANG_MODULE_CACHE_PATH=str(out / "modules"))
flags = ["-std=c++17", "-Wall", "-Wextra", "-Werror", "-fobjc-arc", "-fblocks",
         "-I", driver, "-I", gpu, "-I", gpu / "xMetal/include", "-I", kmd]
sources = [kmd / "NativeAdrenoClient.cpp", driver / "NativeSession.cpp",
           driver / "IOKitChannel.cpp", driver / "xMetal.mm", driver / "xMetalIOSurface.mm"]


def run(*command):
    subprocess.run(command, check=True, cwd=out, env=env, timeout=90)


for src in sources:
    run("xcrun", "--sdk", "iphoneos", "clang++", *flags, "-O2", "-DXMETAL_DRIVER_BUNDLE=1",
        "-target", "arm64e-apple-ios27.0", "-c", src, "-o", src.name + ".o")
variants = [("release", ["-O2"]), ("san", ["-O1", "-g", "-fsanitize=address,undefined",
                                           "-fno-sanitize-recover=all"])]
if args.tsan:
    variants.append(("thread", ["-O1", "-g", "-fsanitize=thread", "-fno-sanitize-recover=all"]))
for mode, options in variants:
    name = "gpu_clock" if args.gpu_clock else "timeline"
    exe = out / (name + "-" + mode)
    run("xcrun", "--sdk", "macosx", "clang++", *flags, *options, *sources,
        "-I", driver.parents[1] / "package", driver / ("tests/test_" + name + ".mm"),
        "-framework", "IOKit", "-framework", "CoreFoundation",
        "-framework", "Foundation", "-framework", "IOSurface", "-framework", "Metal", "-o", exe)
    run(exe)
