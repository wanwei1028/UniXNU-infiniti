#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Validate xMetal's direct A840 submissions on macOS and link for iOS 27 arm64e."""
import argparse
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys

SRC = Path(__file__).resolve().parents[1]
ROOT = SRC.parents[2]


def run(*cmd):
    subprocess.run(cmd, check=True, timeout=240)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--build", type=Path, required=True)
    p.add_argument("--out", type=Path, required=True)
    p.add_argument("--framework", type=Path, default=ROOT/"UniXNU")
    p.add_argument("--soc", type=Path, default=ROOT/"UniXNU-sm8850-common")
    p.add_argument("--inputs", type=Path, help="Use an existing xMetal verify.py output")
    args = p.parse_args()
    out, build = args.out.resolve(), args.build.resolve()
    gpu = args.soc.resolve()/"gpu"
    adreno = args.framework.resolve()/"drivers/Adreno740"
    compiler = gpu/"xMetal"
    helper = runpy.run_path(str(compiler/"verify.py"))
    spec = helper["validate"](build)
    draw = runpy.run_path(str(compiler/"tests/verify-a840-draw.py"))
    checks = runpy.run_path(str(SRC.parents[1]/"scripts/check-xMetal.py"))
    out.mkdir(parents=True, exist_ok=True)
    os.environ.update(TMPDIR=str(out), XDG_CACHE_HOME=str(out/"cache"),
                      PYTHONDONTWRITEBYTECODE="1", MESA_SHADER_CACHE_DISABLE="true")
    headers = draw["generate"](build/"mesa", out)
    inputs = args.inputs.resolve() if args.inputs else out/"fixtures"
    if not args.inputs:
        run(sys.executable, "-B", compiler/"verify.py", "--build", build, "--out", inputs)
    libraries = [inputs/"iphoneos/matrix.metallib", inputs/"iphoneos/increment13.metallib",
                 *(inputs/f"qualification/iphoneos/case{i}/all.metallib" for i in range(3)),
                 inputs/"iphoneos/Groups.metallib"]
    warnings = ["-Wall", "-Wextra", "-Werror", "-I", SRC, "-I", adreno, "-I", gpu]
    core = [adreno/"NativeAdrenoClient.cpp", SRC/"NativeSession.cpp"]
    host = ["xcrun", "--sdk", "macosx", "clang++", *warnings, "-I", build/"host/include"]
    for name in ("optimized", "tsan", "asan-ubsan"):
        flags, objects = helper["instrument"](spec, build, name)
        check = out/("compute-" + name)
        impl = []
        for path in (*core, SRC/"NativeCompute.cpp"):
            obj = out/(path.stem + "-" + name + ".o")
            run(*host, "-std=c++17", *flags, "-c", path, "-o", obj)
            impl.append(obj)
        run(*host, "-std=c++20", *flags, "-I", compiler/"tests", "-isystem", headers, "-isystem",
            build/"mesa/src/freedreno/fdl", "@" + str(build/"host/mesa.rsp"),
            SRC/"tests/test_native_compute.cpp", *impl, *objects, "-o", check)
        run(check, *libraries)
        blit = out/("blit-" + name)
        run(*host, "-std=c++17", *flags, *impl[:2], SRC/"tests/test_session.cpp", "-o", blit)
        run(blit)

    # Link the real readback executable. Never transfer, install or open a device.
    exe = out/"xMetal-compute"
    link = out/"compute.map"
    run("xcrun", "--sdk", "iphoneos", "clang++", "-std=c++17", *warnings, "-fobjc-arc", "-fblocks",
        "-target", "arm64e-apple-ios27.0", "-I", build/"ios/include", "-O2",
        "-fstack-protector-strong", "-Wl,-dead_strip", *core, SRC/"NativeCompute.cpp",
        SRC/"NativeDraw.cpp", SRC/"IOKitChannel.cpp", SRC/"xMetal.mm", SRC/"xMetalLibrary.mm",
        SRC/"xMetalIOSurface.mm", SRC/"xMetalRender.mm", SRC/"ComputeReadback.mm", build/"ios/libxMetalAir.a",
        "-framework", "IOKit", "-framework", "CoreFoundation", "-framework", "Foundation",
        "-framework", "IOSurface", "-framework", "Metal", "-Xlinker", "-map", "-Xlinker", link, "-o", exe)
    result = checks["audit_library"](exe, link)
    result.update(gpu_executed=False, device_fence=False, tests=[spec["digest"](f) for f in libraries])
    (out/"submit-results.json").write_text(json.dumps(result, indent=2) + "\n")
    print("PASS optimized, TSan and ASan/UBSan Session tests. arm64e iOS 27 link audit only.")


if __name__ == "__main__":
    main()
