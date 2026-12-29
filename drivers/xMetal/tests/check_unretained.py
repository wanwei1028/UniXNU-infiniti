#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""HostChannel tests for resource and pipeline residency. No real device connection."""
import argparse
import os
from pathlib import Path
import runpy
import subprocess

root = Path(__file__).resolve().parents[1]
p = argparse.ArgumentParser(description=__doc__)
for name in ("framework", "soc", "build", "out"):
    p.add_argument("--" + name, type=Path, required=True)
p.add_argument("--tsan", action="store_true")
args = p.parse_args()
out = args.out.resolve()
out.mkdir(parents=True, exist_ok=True)
gpu = args.soc.resolve() / "gpu"
compiler = gpu / "xMetal"
driver = args.framework.resolve() / "drivers/Adreno740"
build = args.build.resolve()
env = dict(os.environ, TMPDIR=str(out), PYTHONDONTWRITEBYTECODE="1", MESA_SHADER_CACHE_DISABLE="true",
           CLANG_MODULE_CACHE_PATH=str(out / "modules"), XDG_CACHE_HOME=str(out / "cache"))
runpy.run_path(str(compiler / "verify.py"))["validate"](build)


def run(*cmd):
    subprocess.run(cmd, cwd=out, env=env, check=True, timeout=240)


mobile = ["xcrun", "--sdk", "iphoneos"]
runpy.run_path(str(compiler / "verify.py"))["fixtures"](out, "iphoneos")
for source in ("fixtures/Screen", "extra/FragmentRead"):
    run(*mobile, "metal", "-target", "air64-apple-ios27.0", "-O3", "-std=metal4.1", "-c",
        compiler / ("tests/" + source + ".metal"), "-o", Path(source).name + ".air")
run(*mobile, "metallib", "Screen.air", "FragmentRead.air", "-o", "fragment.metallib")
common = ["-std=c++17", "-Wall", "-Wextra", "-Werror", "-fobjc-arc", "-fblocks",
          "-I", driver, "-I", gpu, "-I", root]
for source in ("xMetal.mm", "xMetalLibrary.mm", "xMetalRender.mm", "xMetalIOSurface.mm"):
    run(*mobile, "clang++", *common, "-I", build / "ios/include", "-target", "arm64e-apple-ios27.0",
        "-O2", "-c", root / source, "-o", source + ".o")
sources = [driver / "NativeAdrenoClient.cpp", root / "NativeSession.cpp", root / "NativeCompute.cpp",
           root / "NativeDraw.cpp", root / "IOKitChannel.cpp", root / "xMetal.mm",
           root / "xMetalLibrary.mm", root / "xMetalIOSurface.mm", root / "xMetalRender.mm", root / "tests/test_unretained.mm"]
variants = [("release", ["-O2"]), ("san", ["-O1", "-g", "-fsanitize=address,undefined",
                                           "-fno-sanitize-recover=all"])]
if args.tsan:
    variants.append(("thread", ["-O1", "-g", "-fsanitize=thread", "-fno-sanitize-recover=all"]))
for mode, flags in variants:
    exe = out / ("borrow-" + mode)
    run("xcrun", "--sdk", "macosx", "clang++", *common, "-I", build / "host/include", *flags, *sources,
        build / "host/libxMetalAir.a", "-framework", "IOKit", "-framework", "CoreFoundation",
        "-framework", "Foundation", "-framework", "IOSurface", "-framework", "Metal", "-o", exe)
    run(exe, out / "iphoneos/matrix.metallib", out / "fragment.metallib")
