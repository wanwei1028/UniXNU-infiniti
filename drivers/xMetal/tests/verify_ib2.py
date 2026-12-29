#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Offline xMetal encoding and VSC decision audit. No hardware execution."""
import argparse
import os
from pathlib import Path
import runpy
import subprocess
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("framework", "soc", "compiler", "out"):
        parser.add_argument("--" + arg, type=Path, required=True)
    parser.add_argument("--driver", type=Path, default=HERE.parent)
    parser.add_argument("--estimated-fragments", action="store_true")
    parser.add_argument("--vsc", action="store_true", help="encode and inspect serial visibility and rendering IB2s")
    options = parser.parse_args()
    driver = options.driver.resolve()
    metal = options.soc.resolve() / "gpu/xMetal"
    adreno = options.framework.resolve() / "drivers/Adreno740"
    build = options.compiler.resolve()
    out = options.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ, TMPDIR=str(out), CLANG_MODULE_CACHE_PATH=str(out / "modules"),
               MESA_SHADER_CACHE_DISABLE="true", XDG_CACHE_HOME=str(out / "cache"))
    helper = runpy.run_path(str(metal / "verify.py"))
    spec = helper["validate"](build)

    def run(*cmd):
        subprocess.run(cmd, check=True, cwd=out, env=env, timeout=180)

    fixture = HERE / "ControlVariants.metal" if options.vsc else metal / "fixtures/draw.metal"
    run("xcrun", "--sdk", "iphoneos", "metal", "-target", "air64-apple-ios27.0", "-std=metal4.1",
        "-O3", "-c", fixture, "-o", "draw.air")
    run("xcrun", "--sdk", "iphoneos", "metallib", "draw.air", "-o", "draw.metallib")
    src = [adreno / "NativeAdrenoClient.cpp"]
    src.extend(driver / name for name in (
        "NativeSession.cpp", "IOKitChannel.cpp", "NativeCompute.cpp", "NativeDraw.cpp", "NativeSurface.cpp",
        "OwnedSurface.mm", "xMetalIOSurface.mm", "System/LibraryFiles.mm", "xMetal.mm", "xMetalLibrary.mm",
        "xMetalRender.mm", "xMetalTile.mm", "xMetalScanout.mm"))
    host = ["xcrun", "--sdk", "macosx", "clang++", "-std=c++17", "-Wall", "-Wextra", "-Werror",
            "-fstack-protector-strong", "-I", adreno, "-I", metal.parent, "-I", build / "host/include"]
    if options.estimated_fragments:
        host.append("-DXMETAL_ESTIMATED_FRAGMENTS=1")
    if options.vsc:
        host.append("-DXMETAL_VSC=1")
    for variant in ("release", "asan-ubsan", "tsan"):
        mode = "optimized" if variant == "release" else variant
        flags, air = helper["instrument"](spec, build, mode, objdir=out)
        exe = out / ("ib2-" + variant)
        if options.vsc:
            test = [HERE / "test_vsc.mm"]
        else:
            obj = out / ("bridge-" + variant + ".o")
            run(*host, *flags, "-Wno-c99-designator", "@" + str(build / "host/mesa.rsp"),
                "-I", metal / "src", "-c", HERE / "IB2Visibility.cpp", "-o", obj)
            test = [HERE / "test_ib2.mm", obj]
        run(*host, *flags, "-fblocks", "-fobjc-arc", "-DXMETAL_FDL=1", "-I", driver,
            "-I", driver / "tests", *src, *test, *air, "-framework", "IOKit",
            "-framework", "CoreFoundation", "-framework", "Foundation", "-framework", "IOSurface",
            "-framework", "Metal", "-lcompression", "-o", exe)
        if options.vsc:
            with TemporaryDirectory(dir=out) as cache:
                for hits in ("0", "2"):
                    run(exe, out / "draw.metallib", cache, hits)
        else:
            run(exe, out / "draw.metallib")
        capacity = out / ("capacity-" + variant)
        run(*host, *flags, "-I", driver, HERE / "test_ib2_capacity.cpp", "-o", capacity)
        run(capacity)
    print("PASS IB2 encoding release + ASan/UBSan + TSan host only. Archive",
          spec["digest"](build / "host/libxMetalAir.a"))


if __name__ == "__main__":
    main()
