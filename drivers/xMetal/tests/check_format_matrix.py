#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Measure the SDK texture format inventory on xMetal's macOS host channel."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import csv
import os
from pathlib import Path
import re
import runpy
import subprocess

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]


def check_rg11b10(results):
    """Single-level 2D RT/sampling support does not imply typed stores or sparse."""
    expected = {}
    for mode in ("shared", "private"):
        for usage in ("read", "rt", "read-rt"):
            expected[f"{mode}.2d.{usage}"] = "created"
        for usage in ("write", "readwrite", "readwrite-rt", "mips"):
            expected[f"{mode}.2d.{usage}"] = "rejected"
        expected[f"compute.{mode}.read"] = "encoded"
        expected[f"compute.{mode}.write"] = "blocked"
        expected[f"draw.{mode}"] = "encoded"
        expected[f"mipmap.{mode}"] = "blocked"
    for probe in ("shared.2d.readwrite-mips", "private.2d.read-rt-mips",
                  "memoryless.2d.rt", "memoryless.2d.read-rt", "memoryless.2d.rt-mips",
                  "shared.1d.read", "shared.1d-array.read", "shared.2d-array.read",
                  "private.2d-array.read", "shared.3d.read", "shared.cube.read",
                  "private.cube.read", "shared.cube-array.read", "private.cube-array.read",
                  "private.2d-msaa2.rt", "private.2d-msaa4.rt", "private.2d-msaa8.rt",
                  "private.2d-msaa-array.rt", "device.texture-buffer.read",
                  "buffer.texture-buffer.read", "buffer.texture-buffer.write"):
        expected[probe] = "rejected"
    for probe in ("compute.private.readwrite", "compute.shared.2d-array.sample",
                  "compute.shared.3d.sample", "compute.texture-buffer.pair", "draw.memoryless",
                  "blit.private.mip1-buffer"):
        expected[probe] = "blocked"
    expected.update({"blit.shared.roundtrip": "replayed",
                     "blit.private.same-format": "encoded",
                     "blit.private.single-level-buffer": "rejected"})
    for probe, status in expected.items():
        row = results.get(("RG11B10Float", probe))
        if not row or row["result"] != status:
            raise RuntimeError(f"RG11B10Float regression {probe}: expected {status}, got {row}")
    return len(expected)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--compiler", type=Path, required=True, help="verified xMetal build.py output")
    p.add_argument("--out", type=Path, required=True, help="dedicated matrix output directory")
    p.add_argument("--sanitize", action="store_true", help="instrument the xMetal compiler, driver and probe with ASan/UBSan")
    p.add_argument("--mesa-build", type=Path, help="read-only Mesa build inputs for a host-only compiler snapshot")
    p.add_argument("--sdk-only", type=re.compile, action="append", default=[], metavar="REGEX",
                   help="keep matching SDK enum names in the inventory without passing them to the host framework")
    p.add_argument("-j", "--jobs", type=int, default=5)
    args = p.parse_args()
    build, out = args.compiler.resolve(), args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    helper = runpy.run_path(str(ROOT / "scripts/check-xMetal.py"))
    check, run, metal_cmd = (helper[k] for k in ("compile_cached", "run", "metal_cmd"))
    src = HERE.parent
    soc = ROOT.parent / "UniXNU-sm8850-common/gpu"
    adreno = ROOT.parent / "UniXNU/drivers/Adreno740"
    if not (build / "host/libxMetalAir.a").is_file():
        p.error("missing host compiler archive")
    sdk = Path(subprocess.check_output(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], text=True).strip())
    headers = sdk / "System/Library/Frameworks/Metal.framework/Headers"
    ids = re.findall(r"^\s*MTLPixelFormat(\w+)\b(.*?)=\s*(\d+)\b",
                     (headers / "MTLPixelFormat.h").read_text(), re.M)
    if not ids or len(ids) != len({n for _, _, n in ids}):
        raise ValueError("Metal SDK pixel format inventory is empty or ambiguous")
    os_version = subprocess.check_output(["sw_vers", "-productVersion"], text=True).strip()
    host = tuple(map(int, os_version.split(".")[:2]))

    def available(name, attributes):
        required = re.search(r"\bmacos\((\d+)\.(\d+)", attributes)
        return int((not required or host >= tuple(map(int, required.groups()))) and
                   not any(p.fullmatch(name) for p in args.sdk_only))

    (out / "inventory.tsv").write_text("".join(f"{n}\t{name}\t{available(name, a)}\n" for name, a, n in ids))
    helper["build_scanout_lib"](out / "scanout")
    air, lib = out / "FormatMatrix.air", out / "FormatMatrix.metallib"
    run(*metal_cmd("iphoneos", "metal"), "-target", "air64-apple-ios27.0", "-std=metal4.1",
        "-O3", "-c", HERE / "FormatMatrix.metal", "-o", air)
    run(*metal_cmd("iphoneos", "metallib"), air, "-o", lib)
    backend = [build / "host/libxMetalAir.a"]
    options = ["-O2"]
    if args.sanitize:
        compiler_src = build / "source" if (build / "source/build.py").is_file() else soc / "xMetal"
        spec = runpy.run_path(str(compiler_src / "build.py"))
        mesa_build = args.mesa_build.resolve() if args.mesa_build else build
        options, backend = helper["instrument_parallel"](
            spec, compiler_src, mesa_build, "asan-ubsan", out, max(1, args.jobs), True)
    cc = ["xcrun", "--sdk", "macosx", "clang++", "-std=c++17", "-Wall", "-Wextra", "-Werror",
          "-fobjc-arc", "-fblocks", "-DXMETAL_FDL=1", *options, "-I", adreno, "-I", soc,
          "-I", src, "-I", out / "scanout", "-I", build / "host/include"]
    sources = [adreno / "NativeAdrenoClient.cpp", HERE / "test_format_matrix.mm", *[src / f for f in (
        "NativeSession.cpp", "IOKitChannel.cpp", "NativeCompute.cpp", "NativeDraw.cpp", "NativeSurface.cpp",
        "OwnedSurface.mm", "xMetalIOSurface.mm", "System/LibraryFiles.mm", "System/RuntimeStitch.mm",
        "xMetalLibrary.mm", "xMetalRender.mm", "xMetalTile.mm", "xMetalScanout.mm")]]
    objects = [out / (s.stem + ".o") for s in sources]

    def compile_source(pair):
        source, obj = pair
        check([*cc, "-c", source, "-o", obj], obj)

    with ThreadPoolExecutor(max_workers=max(1, args.jobs)) as pool:
        list(pool.map(compile_source, zip(sources, objects)))
    executable = out / "test-format-matrix"
    run(*cc, *objects, *backend, "-framework", "IOKit", "-framework", "CoreFoundation",
        "-framework", "Metal", "-framework", "Foundation", "-framework", "IOSurface", "-lcompression",
        "-o", executable)
    env = dict(os.environ, MESA_SHADER_CACHE_DISABLE="true", XDG_CACHE_HOME=str(out / "cache"))
    matrix = out / "matrix.tsv"
    with matrix.open("w") as output:
        subprocess.run([executable, out / "inventory.tsv", lib], stdout=output, check=True, env=env, timeout=90)
    with matrix.open() as data:
        rows = list(csv.DictReader(data, delimiter="\t"))
    if {row["format"] for row in rows} != {name for name, _, _ in ids}:
        raise RuntimeError("format matrix does not cover the complete SDK inventory")
    results = {(row["format"], row["probe"]): row for row in rows}
    expected = {("RGBA8Unorm", "draw.shared"): "encoded",
                ("RGBA8Unorm", "blit.shared.roundtrip"): "replayed",
                ("R8Snorm", "private.2d.readwrite-view"): "created",
                ("R8Snorm", "private.2d.write"): "created",
                ("R8Snorm", "private.2d.readwrite"): "created",
                ("R8Snorm", "draw.shared"): "encoded",
                ("R8Snorm", "draw.private"): "encoded",
                ("R8Snorm", "blit.shared.roundtrip"): "replayed",
                ("R8Snorm", "blit.private.same-format"): "encoded",
                ("R8Snorm", "blit.private.single-level-buffer"): "encoded"}
    for fmt in ("R16Float", "RG16Float"):
        for probe in ("private.2d.write", "private.2d.readwrite"):
            expected[fmt, probe] = "created"
        for probe in ("compute.private.write", "compute.private.write-uncompressed",
                      "compute.private.readwrite", "compute.private.read-writable"):
            expected[fmt, probe] = "encoded"
        expected[fmt, "shared.2d.write"] = "rejected"
    for key, status in expected.items():
        row = results.get(key)
        if not row or row["result"] != status:
            raise RuntimeError(f"format regression {key}: expected {status}, got {row}")
    check_rg11b10(results)
    print(f"PASS {len(ids)} SDK pixel enums, {len(rows)} probes; {matrix}")


if __name__ == "__main__":
    main()
