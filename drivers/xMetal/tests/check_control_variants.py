#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Check asynchronous fragment specialization and the encoded A840 draw on the host."""
import argparse
from pathlib import Path
import runpy
import subprocess
from tempfile import TemporaryDirectory


def main():
    tests = Path(__file__).resolve().parent
    root = tests.parents[3]
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build", type=Path, required=True, help="xMetal compiler output")
    parser.add_argument("--client", type=Path, help="reuse matching check-xMetal.py driver objects")
    parser.add_argument("--tsan", action="store_true")
    parser.add_argument("--quartzcore", type=Path, help="also verify cold and warm 24A446 pipelines")
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--framework", type=Path, default=root / "UniXNU")
    parser.add_argument("--soc", type=Path, default=root / "UniXNU-sm8850-common")
    args = parser.parse_args()
    gpu = args.soc.resolve() / "gpu"
    adreno = args.framework.resolve() / "drivers/Adreno740"
    build, out = args.build.resolve(), args.out.resolve()
    helper = runpy.run_path(str(gpu / "xMetal/verify.py"))
    spec = helper["validate"](build)
    out.mkdir(parents=True, exist_ok=True)

    def run(*cmd):
        subprocess.run(cmd, cwd=out, check=True, timeout=180)

    ios = ["xcrun", "--sdk", "iphoneos"]
    run(*ios, "metal", "-target", "air64-apple-ios27.0", "-std=metal4.1", "-O3", "-c",
        tests / "ControlVariants.metal", "-o", "controls.air")
    run(*ios, "metallib", "controls.air", "-o", "controls.metallib")
    run(*ios, "metal", "-target", "air64-apple-ios27.0", "-std=metal4.1", "-O3", "-c",
        gpu / "xMetal/tests/air2nir.metal", "-o", "wide.air")
    run(*ios, "metallib", "wide.air", "-o", "wide.metallib")
    flags = ["-std=c++17", "-Wall", "-Wextra", "-Werror", "-fobjc-arc", "-fblocks", "-DXMETAL_FDL=1",
             "-I", adreno, "-I", gpu, "-I", tests.parent]
    frameworks = ["-framework", "IOKit", "-framework", "CoreFoundation", "-framework", "Foundation",
                  "-framework", "Metal", "-framework", "IOSurface", "-lcompression", "-Wl,-dead_strip"]
    test = tests / "test_control_variants.mm"
    driver = [adreno / "NativeAdrenoClient.cpp"]
    driver.extend(tests.parent / name for name in (
        "NativeSession.cpp", "IOKitChannel.cpp", "NativeCompute.cpp", "NativeDraw.cpp", "NativeSurface.cpp",
        "OwnedSurface.mm", "xMetalIOSurface.mm", "System/LibraryFiles.mm", "xMetal.mm", "xMetalLibrary.mm",
        "xMetalRender.mm", "xMetalTile.mm"))
    for mode in ["optimized", "asan-ubsan"] + (["tsan"] if args.tsan else []):
        print("PSO control variants", mode, flush=True)
        options, air = helper["instrument"](spec, build, mode, objdir=out)
        host = ["xcrun", "--sdk", "macosx", "clang++", *flags, *options, "-I", build / "host/include"]
        inputs = []
        for source in driver:
            obj = (args.client.resolve() if args.client else out) / (source.stem + "-" + mode + ".o")
            if not args.client:
                run(*host, "-c", source, "-o", obj)
            inputs.append(obj)
        binary = out / ("controls-" + mode)
        link = [*inputs, *air, *frameworks]
        run(*host, test, *link, "-o", binary)
        run(binary, "controls.metallib")
        if args.quartzcore:
            pairs = out / ("pairs-" + mode)
            run(*host, tests / "test_pipeline_pairs.mm", *link, "-o", pairs)
            with TemporaryDirectory(dir=out) as folder:
                for state in ("cold", "warm"):
                    run(pairs, "--stages", args.quartzcore.resolve(), folder, state)
        cache = out / ("stages-" + mode)
        run("xcrun", "--sdk", "macosx", "clang++", "-std=c++17", "-Wall", "-Wextra", "-Werror",
            *options, "-I", build / "host/include", "-I", gpu / "xMetal/src", tests / "test_stage_cache.cpp",
            *air, "-Wl,-dead_strip", "-o", cache)
        with TemporaryDirectory(dir=out) as folder:
            run(cache, "wide.metallib", folder, "wide")
        with TemporaryDirectory(dir=out) as folder:
            run(cache, "controls.metallib", folder, "collision")
            if len(list(Path(folder).iterdir())) != 8:
                raise ValueError("Collision set must contain eight complete records")
        with TemporaryDirectory(dir=out) as folder:
            path = Path(folder)
            def check(hits):
                run(cache, "controls.metallib", path, str(hits))
            check(0)
            check(6)
            entries = sorted(path.glob("*.stage"))
            if len(entries) != 6:
                raise ValueError("Cache entries are missing")
            content = entries[0].read_bytes()
            entries[0].write_bytes(content[:-1])
            entries[1].write_bytes(entries[1].read_bytes()[:32] + content[32:])
            entries[2].write_bytes(bytes(65537))
            entries[3].chmod(0o644)
            check(2)
            check(6)
            path.chmod(0o777)
            check("reject")
            path.chmod(0o700)
            link = path / "alias"
            link.symlink_to(path)
            run(cache, "controls.metallib", link, "reject")


if __name__ == "__main__":
    main()
