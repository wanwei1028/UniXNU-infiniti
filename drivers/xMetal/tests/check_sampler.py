#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Test xMetal's immutable, direct fragment sampler bindings and a separate macOS Metal reference."""
import argparse
import os
from pathlib import Path
import runpy
import subprocess


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("framework", "soc", "build", "out"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--compiler-root", type=Path)
    parser.add_argument("--tsan", action="store_true")
    parser.add_argument("--apple-reference", action="store_true")
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    gpu = args.soc.resolve() / "gpu"
    build = args.build.resolve()
    compiler = (args.compiler_root or gpu / "xMetal").resolve()
    verify = runpy.run_path(str(compiler / "verify.py"))
    spec = verify["validate"](build)
    driver = args.framework.resolve() / "drivers/Adreno740"
    env = dict(os.environ, MESA_SHADER_CACHE_DISABLE="true", XDG_CACHE_HOME=str(out / "cache"))

    def run(*args, apple=False):
        subprocess.run(args, timeout=240, cwd=out, check=True,
                       env=dict(env, MTL_DEBUG_LAYER="1") if apple else env)

    mac = ["xcrun", "--sdk", "macosx"]
    objc = ["-std=c++17", "-Wall", "-Wextra", "-Werror", "-fobjc-arc", "-fblocks"]
    frameworks = ["-framework", "Foundation", "-framework", "Metal"]
    if args.apple_reference:
        run(*mac, "metal", "-target", "air64-apple-macosx27.0", "-O3", "-std=metal4.1",
            "-c", root / "tests/SamplerReference.metal", "-o", "sampler-reference.air")
        run(*mac, "metallib", "sampler-reference.air", "-o", "sampler-reference.metallib")
        run(*mac, "clang++", *objc, "-O2", root / "tests/test_sampler_reference.mm",
            *frameworks, "-o", "sampler-reference")
        run(out / "sampler-reference", out / "sampler-reference.metallib", apple=True)
    includes = ["-I", driver, "-I", gpu, "-I", root, "-DXMETAL_FDL=1"]
    for name, defines in (("client", []), ("bundle", ["-DXMETAL_DRIVER_BUNDLE=1"])):
        run("xcrun", "--sdk", "iphoneos", "clang++", *objc, *includes, *defines,
            "-I", build / "ios/include", "-target", "arm64e-apple-ios27.0", "-O2",
            "-c", root / "xMetalRender.mm", "-o", "render-" + name + ".o")
    sources = [driver / "NativeAdrenoClient.cpp", *(root / name for name in (
        "NativeSession.cpp", "IOKitChannel.cpp", "NativeCompute.cpp", "NativeDraw.cpp", "NativeSurface.cpp",
        "OwnedSurface.mm", "xMetal.mm", "xMetalLibrary.mm", "xMetalIOSurface.mm", "System/LibraryFiles.mm",
        "xMetalRender.mm", "xMetalTile.mm", "tests/test_sampler.mm"))]
    for mode in ["optimized", "asan-ubsan"] + (["tsan"] if args.tsan else []):
        flags, air = verify["instrument"](spec, build, mode, objdir=out)
        exe = out / ("sampler-" + mode)
        run(*mac, "clang++", *objc, *includes, "-I", build / "host/include", *flags, *sources,
            *air, *frameworks, "-framework", "IOKit",
            "-framework", "IOSurface", "-framework", "CoreFoundation", "-lcompression", "-o", exe)
        run(exe)
        print("PASS", mode)


if __name__ == "__main__":
    main()
