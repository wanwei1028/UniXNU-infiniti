#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Check the supported MTLFunction selectors against Apple GPU reflection."""
from pathlib import Path
import argparse
import os
import runpy
import subprocess


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("framework", "soc", "build", "out"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--compiler-root", type=Path, help="checkout of the xMetal compiler used by --build")
    parser.add_argument("--tsan", action="store_true")
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    gpu = args.soc.resolve() / "gpu"
    driver = args.framework.resolve() / "drivers/Adreno740"
    build = args.build.resolve()
    compiler = (args.compiler_root or gpu / "xMetal").resolve()
    env = dict(os.environ, MESA_SHADER_CACHE_DISABLE="true", XDG_CACHE_HOME=str(out / "cache"))

    def run(*args):
        subprocess.run(args, timeout=240, cwd=out, env=env, check=True)

    run("python3", "-B", compiler / "tests/verify-function-info.py", "--build", build,
        "--out", out, "--apple-reference")
    common = ["-std=c++17", "-Wall", "-Wextra", "-Werror", "-fobjc-arc", "-fblocks",
              "-I", driver, "-I", gpu, "-I", root, "-DXMETAL_FDL=1"]
    run("xcrun", "--sdk", "iphoneos", "clang++", *common, "-I", build / "ios/include",
        "-target", "arm64e-apple-ios27.0", "-O2", "-c", root / "xMetalLibrary.mm", "-o", "function-ios.o")
    sources = [driver / "NativeAdrenoClient.cpp", root / "NativeSession.cpp", root / "NativeCompute.cpp",
               root / "NativeDraw.cpp", root / "xMetal.mm", root / "xMetalLibrary.mm",
               root / "NativeSurface.cpp", root / "OwnedSurface.mm", root / "System/LibraryFiles.mm",
               root / "xMetalTile.mm", root / "xMetalIOSurface.mm", root / "xMetalRender.mm",
               root / "tests/test_function_reflection.mm"]
    verify = runpy.run_path(str(compiler / "verify.py"))
    spec = verify["validate"](build)
    for mode in ["optimized", "asan-ubsan"] + (["tsan"] if args.tsan else []):
        flags, air = verify["instrument"](spec, build, mode, objdir=out)
        exe = out / ("test-function-reflection-" + mode)
        run("xcrun", "--sdk", "macosx", "clang++", *common, "-I", build / "host/include", *flags,
            *sources, *air, "-framework", "IOKit",
            "-framework", "CoreFoundation", "-framework", "Foundation", "-framework", "Metal",
            "-framework", "IOSurface", "-lcompression", "-o", exe)
        run(exe, out)


if __name__ == "__main__":
    main()
