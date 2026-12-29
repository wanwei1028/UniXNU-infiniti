#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Compare xMetal specialization with fixed MSL and a separate Apple GPU reference."""
import argparse
import os
from pathlib import Path
import re
import runpy
import subprocess


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("framework", "soc", "build", "out"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--compiler-root", type=Path)
    parser.add_argument("--tsan", action="store_true")
    args = parser.parse_args()
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    root = Path(__file__).resolve().parents[1]
    build = args.build.resolve()
    gpu = args.soc.resolve() / "gpu"
    driver = args.framework.resolve() / "drivers/Adreno740"
    compiler = (args.compiler_root or gpu / "xMetal").resolve()
    verify = runpy.run_path(str(compiler / "verify.py"))
    spec = verify["validate"](build)
    base = dict(os.environ, MESA_SHADER_CACHE_DISABLE="true", XDG_CACHE_HOME=str(out / "cache"))

    def run(*args, reference=False, compare=False):
        env = dict(base, MTL_DEBUG_LAYER="1") if reference else base
        proc = subprocess.run(args, timeout=240, cwd=out, env=env, check=True,
                              stdout=subprocess.PIPE if compare else None, text=True)
        if compare:
            print(proc.stdout, end="")
            match = re.search(r"^branch-signatures=([12]{108})$", proc.stdout, re.MULTILINE)
            optional = re.search(r"^optional-signatures=([0-9a-f]{144})$", proc.stdout, re.MULTILINE)
            if not match or not optional:
                raise ValueError("Missing function reflection output")
            return match.group(1), optional.group(1)

    for sdk, target in (("macosx", "macosx27.0"), ("iphoneos", "ios27.0")):
        dest = out / sdk
        dest.mkdir(exist_ok=True)
        for name in ("ChoiceBranch", "Choices", "Gates", "FixedChoices", "OptionalPredicates",
                     "PaintKernel", "PaintKernelNoCtor"):
            standard = "metal4.0" if name == "FixedChoices" else "metal4.1"
            folder = root / "tests" if name == "OptionalPredicates" else compiler / "tests/fixtures"
            source = folder / (name + ".metal")
            obj = dest / (name + ".air")
            run("xcrun", "--sdk", sdk, "metal", "-target", "air64-apple-" + target,
                "-std=" + standard, "-O3", "-c", source, "-o", obj)
            run("xcrun", "--sdk", sdk, "metallib", obj, "-o", obj.with_suffix(".metallib"))

    objc = ["-std=c++17", "-Wall", "-Wextra", "-Werror", "-fobjc-arc", "-fblocks"]
    frameworks = ["-framework", "Foundation", "-framework", "Metal"]
    source = root / "tests/test_constant_specialization.mm"
    host = ["xcrun", "--sdk", "macosx", "clang++"]
    run(*host, *objc, "-O2", "-DXMETAL_APPLE_REFERENCE=1", source, *frameworks, "-o", "reference")
    golden = run(out / "reference", out / "macosx", reference=True, compare=True)
    inc = ["-I", driver, "-I", gpu, "-I", root]
    run("xcrun", "--sdk", "iphoneos", "clang++", *objc, *inc, "-I", build / "ios/include",
        "-target", "arm64e-apple-ios27.0", "-O2", "-c", root / "xMetalLibrary.mm", "-o", "specialized-ios.o")
    sources = [driver / "NativeAdrenoClient.cpp", root / "NativeSession.cpp", root / "NativeCompute.cpp",
               root / "xMetal.mm", root / "xMetalIOSurface.mm", root / "xMetalLibrary.mm", source]
    for name in ["optimized", "asan-ubsan"] + (["tsan"] if args.tsan else []):
        exe = out / ("specialized-" + name)
        flags, lib = verify["instrument"](spec, build, name, objdir=out)
        run(*host, *objc, *inc, "-I", build / "host/include", *flags, *sources, *lib, *frameworks,
            "-framework", "IOKit", "-framework", "CoreFoundation", "-framework", "IOSurface", "-o", exe)
        actual = run(exe, out / "iphoneos", compare=True)
        if actual != golden:
            raise ValueError("Branch specialization differs from Apple reference")
        print("PASS", name, "Apple matches 108 branches, 48 optional signatures")
        run(*host, *objc[:4], *flags, "-I", build / "host/include", "-I", compiler / "src",
            compiler / "tests/test_specialization.cpp", *lib, "-o", "check-air-" + name)
        run(out / ("check-air-" + name), out / "iphoneos")


if __name__ == "__main__":
    main()
