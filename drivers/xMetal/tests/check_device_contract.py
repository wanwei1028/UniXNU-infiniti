#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Host queue, buffer view and device metadata checks plus two iOS object builds."""
from pathlib import Path
import argparse
import os
import subprocess

ap = argparse.ArgumentParser(description=__doc__)
for name in ("framework", "soc", "out"):
    ap.add_argument("--" + name, type=Path, required=True)
ap.add_argument("--tsan", action="store_true")
ap.add_argument("--apple-reference", action="store_true")
args = ap.parse_args()
driver = Path(__file__).resolve().parents[1]
adreno = args.framework.resolve() / "drivers/Adreno740"
out = args.out.resolve()
out.mkdir(parents=True, exist_ok=True)
env = dict(os.environ, TMPDIR=str(out), CLANG_MODULE_CACHE_PATH=str(out/"modules"))


def run(*argv):
    subprocess.run(argv, cwd=out, env=env, check=True, timeout=90)


flags = ["-std=c++17", "-Wall", "-Wextra", "-Werror", "-fobjc-arc", "-fblocks"]
includes = ["-I", adreno, "-I", args.soc.resolve() / "gpu", "-I", driver]
mac = ["xcrun", "--sdk", "macosx", "clang++", *flags, "-framework", "Foundation", "-framework", "Metal"]
if args.apple_reference:
    for name in ("device_reference", "buffer_views"):
        exe = out / ("reference-" + name)
        run(*mac, "-O2", "-DXMETAL_APPLE_REFERENCE", driver / ("tests/test_" + name + ".mm"), "-o", exe)
        subprocess.run([exe], cwd=out, env=dict(env, MTL_DEBUG_LAYER="1"), check=True, timeout=90)

for kind, defines in (("client", []), ("bundle", ["-DXMETAL_DRIVER_BUNDLE=1"])):
    run("xcrun", "--sdk", "iphoneos", "clang++", *flags, *includes, "-O2", *defines,
        "-I", args.soc.resolve() / "gpu/xMetal/include",
        "-target", "arm64e-apple-ios27.0", "-fstack-protector-strong", "-c", driver / "xMetal.mm",
        "-o", out / (kind + ".o"))

core = [adreno / "NativeAdrenoClient.cpp", driver / "NativeSession.cpp",
        driver / "IOKitChannel.cpp", driver / "xMetal.mm"]
variants = [("release", ["-O2"]), ("san", ["-O1", "-g", "-fsanitize=address,undefined",
                                            "-fno-sanitize-recover=all"])]
if args.tsan:
    variants.append(("thread", ["-O1", "-g", "-fsanitize=thread", "-fno-sanitize-recover=all"]))
for mode, opts in variants:
    objects = []
    for source in core:
        obj = out / (source.stem + "-" + mode + ".o")
        run("xcrun", "--sdk", "macosx", "clang++", *flags, *includes, *opts, "-c", source, "-o", obj)
        objects.append(obj)
    for name in ("device_contract", "buffer_views", "metal", "texture"):
        exe = out / (name + "-" + mode)
        run(*mac, *includes, *opts, *objects, driver / ("tests/test_" + name + ".mm"),
            "-framework", "CoreFoundation", "-framework", "IOKit", "-o", exe)
        run(exe)
