#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Build the xMetal GPU client and run its host tests, without touching a phone."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
import runpy
import re
import shlex
import sys
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "drivers/xMetal"
DEFAULT_JOBS = os.cpu_count() or 10


def run(*args):
    subprocess.run(args, check=True)


def parse_depfile(depfile):
    text = depfile.read_text(errors="replace").replace("\\\n", " ")
    colon = text.find(":")
    if colon < 0:
        return []
    body = text[colon + 1:].replace("\\ ", "\0")
    return [Path(tok.replace("\0", " ")) for tok in body.split() if tok]


def is_fresh(target, cmd, depfile=None, extra_inputs=()):
    target = Path(target)
    cmd_file = Path(str(target) + ".cmd")
    if not target.is_file() or not cmd_file.is_file():
        return False
    sig = hashlib.sha256(shlex.join(map(str, cmd)).encode()).hexdigest()
    if cmd_file.read_text().strip() != sig:
        return False
    mtime = target.stat().st_mtime_ns
    deps = list(extra_inputs)
    if depfile is not None:
        depfile = Path(depfile)
        if not depfile.is_file():
            return False
        deps.extend(parse_depfile(depfile))
    for dep in deps:
        p = Path(dep)
        if not p.exists() or p.stat().st_mtime_ns > mtime:
            return False
    return True


def record_cmd(target, cmd):
    sig = hashlib.sha256(shlex.join(map(str, cmd)).encode()).hexdigest()
    Path(str(target) + ".cmd").write_text(sig + "\n")


def compile_cached(cmd, target, *, use_cache=True, extra_inputs=()):
    target = Path(target)
    depfile = Path(str(target) + ".d")
    full = [*cmd, "-MMD", "-MF", depfile]
    if use_cache and is_fresh(target, full, depfile=depfile, extra_inputs=extra_inputs):
        return
    run(*full)
    record_cmd(target, full)


def link_cached(cmd, target, *, use_cache=True, extra_inputs=()):
    sources = [Path(arg) for arg in cmd if Path(arg).suffix in {".c", ".cc", ".cpp", ".cxx", ".m", ".mm"}]
    if len(sources) < 2:
        return compile_cached(cmd, target, use_cache=use_cache, extra_inputs=extra_inputs)
    # With several translation units Clang overwrites a shared -MF file.
    # Collect one -MM rule per input instead, including first-source headers.
    target = Path(target)
    depfile = Path(str(target) + ".d")
    output_index = cmd.index("-o")
    scan = [*cmd[:output_index], *cmd[output_index+2:], "-Qunused-arguments", "-MM", "-MT", "xmetal_inputs"]
    signature = [*cmd, "--dependencies", *scan]
    if use_cache and is_fresh(target, signature, depfile=depfile, extra_inputs=[*sources, *extra_inputs]):
        return
    Path(str(target) + ".cmd").unlink(missing_ok=True)
    run(*cmd)
    deps = subprocess.check_output(scan, text=True)
    if len(re.findall(r"^xmetal_inputs:", deps, re.MULTILINE)) != len(sources):
        raise ValueError(f"incomplete dependency list for {target.name}")
    depfile.write_text("inputs: " + re.sub(r"^xmetal_inputs:", "", deps, flags=re.MULTILINE))
    record_cmd(target, signature)



def instrument_parallel(spec, compiler_dir, build, kind, objdir, jobs, use_cache):
    if kind == "optimized":
        return ["-O2"], [build / "host/libxMetalAir.a"]
    san = {"asan-ubsan": "address,undefined", "tsan": "thread"}[kind]
    flags = ["-O1", "-g", "-fsanitize=" + san, "-fno-sanitize-recover=all"]
    root = Path(objdir) / "host" / san
    root.mkdir(parents=True, exist_ok=True)
    sdk, base_flags = spec["common_flags"]("host", build)
    c_flags = [*base_flags, *flags]
    rsp = build / "host/mesa.rsp"
    rsp_text = rsp.read_text()
    stage_abi = None
    tasks = []
    objects = []
    for rel in spec["translation_units"]():
        obj = root / ("-".join(rel.parts) + ".o" if len(rel.parts) > 1 else rel.stem + ".o")
        cc = ["clang", "-std=c11"] if rel.suffix == ".c" else ["clang++", "-std=c++17"]
        if rel.name == "StageCache.cpp":
            if stage_abi is None:
                inputs = [spec["MESA"], "host", san, spec["source_digests"](), "-DNDEBUG" in rsp_text]
                stage_abi = hashlib.sha256(json.dumps(inputs, sort_keys=True).encode()).hexdigest()
            cc.append('-DXMETAL_STAGE_ABI="' + stage_abi + '"')
        extra = []
        if rel.suffix == ".c" or len(rel.parts) > 1:
            cc.append("@" + str(rsp))
            extra.append(rsp)
            if rel.suffix == ".cpp":
                cc.append("-Wno-c99-designator")
        cmd = [*sdk, *cc, *c_flags, "-c", compiler_dir / "src" / rel, "-o", obj]
        tasks.append((cmd, obj, extra))
        objects.append(obj)
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        list(pool.map(lambda item: compile_cached(item[0], item[1], use_cache=use_cache, extra_inputs=item[2]), tasks))
    return flags, [*objects, *(build / "mesa-host" / x for x in spec["ARCHIVES"])]


def output(*args):
    return subprocess.check_output(args, text=True)


_METAL_TOOLCHAIN_CACHE = {}


def metal_cmd(sdk, tool):
    key = (sdk, tool)
    if key in _METAL_TOOLCHAIN_CACHE:
        return list(_METAL_TOOLCHAIN_CACHE[key])
    probe = subprocess.run(["xcrun", "--sdk", sdk, tool, "--version"],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if probe.returncode == 0:
        cmd = ("xcrun", "--sdk", sdk, tool)
    else:
        mounts = sorted(Path("/private/var/run/com.apple.security.cryptexd/mnt").glob(
            f"com.apple.MobileAsset.MetalToolchain-*/Metal.xctoolchain/usr/bin/{tool}"))
        if not mounts:
            cmd = ("xcrun", "--sdk", sdk, tool)
        elif tool == "metal":
            sdk_path = output("xcrun", "--sdk", sdk, "--show-sdk-path").strip()
            cmd = (str(mounts[-1]), "-isysroot", sdk_path)
        else:
            cmd = (str(mounts[-1]),)
    _METAL_TOOLCHAIN_CACHE[key] = cmd
    return list(cmd)


def build_scanout_lib(dest, sdk="iphoneos", target="ios27.0"):
    dest.mkdir(parents=True, exist_ok=True)
    build_embedded_lib(dest, sdk, target, "private420", "Private420")
    build_embedded_lib(dest, sdk, target, "learning", "Learning")
    return build_embedded_lib(dest, sdk, target, "scanout", "Scanout")


def build_embedded_lib(dest, sdk, target, shader, symbol):
    src = SRC / f"shaders/{shader}.metal"
    air = dest / f"{shader}.air"
    lib = dest / f"{shader}.metallib"
    inc = dest / f"xMetal{symbol}Lib.inc"
    run(*metal_cmd(sdk, "metal"), "-target", "air64-apple-" + target, "-std=metal4.1", "-O3",
        "-c", src, "-o", air)
    run(*metal_cmd(sdk, "metallib"), air, "-o", lib)
    data = lib.read_bytes()
    lines = [f"// Generated by check-xMetal.py from shaders/{shader}.metal\n",
             f"static const uint8_t kXMetal{symbol}Metallib[] = {{\n"]
    for i in range(0, len(data), 16):
        chunk = ", ".join(f"0x{b:02x}" for b in data[i:i + 16])
        lines.append(f"    {chunk},\n")
    lines.append("};\n")
    inc.write_text("".join(lines))
    return inc


def audit(binary):
    deps = output("xcrun", "otool", "-L", binary)
    symbols = output("xcrun", "nm", "-m", binary)
    header = output("xcrun", "otool", "-hv", binary)
    platform = output("xcrun", "vtool", "-show-build", binary)
    if "ARM64" not in header or "ARM64 E" not in " ".join(header.split()):
        raise ValueError("expected an arm64e binary")
    if "platform IOS" not in platform or "minos 27.0" not in platform:
        raise ValueError("expected iOS 27.0")
    for word in ("vulkan", "turnip", "mockxnu", "hostchannel", "metal2vulkan"):
        if word in (deps + symbols).lower():
            raise ValueError(f"unexpected phone dependency {word}")
    for name in ("IOServiceOpen", "IOConnectCallStructMethod", "IOConnectMapMemory64",
                 "IOConnectUnmapMemory64", "IOServiceClose"):
        if f"_{name} " not in symbols:
            raise ValueError(f"missing IOKit call {name}")
    return {"sha256": hashlib.sha256(binary.read_bytes()).hexdigest(),
            "dependencies": [line.split()[0] for line in deps.splitlines()[1:]]}


def test_library(compiler, build, out, flags, objc, core, frameworks, metal, tsan, reference, quartzcore, renderbox, scenekit, vectorkit, tungsten, imageio, coreimage,
                 poster, app_pipelines, wallpaper_root, jobs=DEFAULT_JOBS, use_cache=True, system_root=None,
                 ml_fixtures=None):
    fixtures = out / "metal-fixtures"
    run(sys.executable, "-B", compiler/"verify.py", "--build", build, "--out", fixtures,
        *(["--apple-reference"] if reference else []))
    vsc = "-DXMETAL_VSC=1" in flags
    tile_policy = vsc and "-DXMETAL_ESTIMATED_FRAGMENTS=1" in flags
    for sdk, target in (("iphoneos", "ios27.0"), ("macosx", "macosx27.0")):
        if sdk == "macosx" and not reference:
            continue
        directory = fixtures/sdk
        def build_metal_pair(src_path, air_path, lib_path):
            run("xcrun", "--sdk", sdk, "metal", "-target", "air64-apple-" + target,
                "-std=metal4.1", "-O3", "-c", src_path, "-o", air_path)
            run("xcrun", "--sdk", sdk, "metallib", air_path, "-o", lib_path)
        run("xcrun", "--sdk", sdk, "metal", "-target", "air64-apple-" + target,
            "-std=metal4.1", "-O3", "-dynamiclib", "-install_name", "@rpath/Dynamic.metallib",
            SRC/"tests/Dynamic.metal", "-o", directory/"dynamic.metallib")
        run("xcrun", "--sdk", sdk, "metal", "-target", "air64-apple-" + target,
            "-std=metal4.1", "-O3", "-Wl,-undefined,suppress",
            SRC/"tests/DynamicCalls.metal", "-o", directory/"dynamic-calls.metallib")
        pair_jobs = []
        for name, stem in (("TextureBuffers", "texture-buffers"), ("NestedArguments", "nested-arguments"),
                           ("bgra-uint-surface", "bgra-uint-surface"),
                           ("video-planes", "video-planes"), ("private-writes", "private-writes"), ("test_cube_sample", "cube"),
                           ("MaterialGraphics", "material-graphics"), ("ChildGain", "child-gain"), ("Arguments", "args"), ("Mesh", "mesh"),
                           ("RG11B10", "rg11b10"), ("StageInput", "stage-input"), ("RuntimeTables", "runtime-tables")):
            obj = directory/(stem + ".air")
            pair_jobs.append((SRC/"tests"/(name + ".metal"), obj, obj.with_suffix(".metallib")))
        if sdk == "macosx":
            pair_jobs.append((SRC/"shaders/private420.metal", directory/"private420.air", directory/"private420.metallib"))
        for name in ("Choices", "FixedChoices"):
            obj = directory/(name + ".air")
            pair_jobs.append((compiler/"tests/fixtures"/(name + ".metal"), obj, directory/(name + ".metallib")))
        pair_jobs.append((compiler/"tests/indirect-compute.metal", directory/"indirect-compute.air",
                          directory/"indirect-compute.metallib"))
        pair_jobs.append((compiler/"tests/author-sample.metal", directory/"author-sample.air",
                          directory/"author-sample.metallib"))
        pair_jobs.append((compiler/"tests/wide-arguments.metal", directory/"wide-arguments.air",
                          directory/"wide-arguments.metallib"))
        pair_jobs.append((compiler/"tests/dual-index.metal", directory/"dual-index.air",
                          directory/"dual-index.metallib"))
        pair_jobs.append((compiler/"tests/argument-compute.metal", directory/"argument-compute.air",
                          directory/"argument-compute.metallib"))
        pair_jobs.append((compiler/"tests/air2nir-sparse.metal", directory/"sparse.air",
                          directory/"sparse.metallib"))
        pair_jobs.append((SRC/"tests/SparseTables.metal", directory/"sparse-tables.air",
                          directory/"sparse-tables.metallib"))
        if sdk == "iphoneos":
            pair_jobs.append((compiler/"tests/integer-builtins.metal", directory/"integer-builtins.air",
                              directory/"integer-builtins.metallib"))
            if vsc:
                pair_jobs.append((SRC/"tests/ControlVariants.metal", directory/"tile-policy.air",
                                  directory/"tile-policy.metallib"))
            pair_jobs.append((compiler/"tests/profiles/visible-consumers.metal", directory/"visible-consumers.air",
                              directory/"visible-consumers.metallib"))
            pair_jobs.append((compiler/"tests/extra/VertexRecords.metal", directory/"vertex-records.air",
                              directory/"vertex-records.metallib"))
        screen, fragment = directory/"screen.air", directory/"fragment.air"
        gradients = directory/"gradients.air"
        tile = directory/"tile.air"
        air = directory / "air2nir.air"
        compile_only = [
            (compiler/"tests/fixtures/Screen.metal", screen),
            (compiler/"tests/extra/FragmentRead.metal", fragment),
            (compiler/"tests/extra/TileRead.metal", tile),
            (compiler/"tests/extra/Gradients.metal", gradients),
            (compiler/"tests/air2nir.metal", air),
        ]
        with ThreadPoolExecutor(max_workers=jobs) as pool:
            futs = [pool.submit(build_metal_pair, *item) for item in pair_jobs]
            for src_path, air_path in compile_only:
                futs.append(pool.submit(run, "xcrun", "--sdk", sdk, "metal", "-target", "air64-apple-" + target,
                                        "-std=metal4.1", "-O3", "-c", src_path, "-o", air_path))
            if sdk == "iphoneos":
                futs.append(pool.submit(run, "xcrun", "--sdk", sdk, "metal", "-target", "air64-apple-" + target,
                                        "-std=metal4.1", "-O3", compiler/"tests/ray.metal", "-o", directory/"ray.metallib"))
            for fut in futs:
                fut.result()
        with ThreadPoolExecutor(max_workers=jobs) as pool:
            futs = [
                pool.submit(run, "xcrun", "--sdk", sdk, "metallib", screen, "-o", directory/"screen.metallib"),
                pool.submit(run, "xcrun", "--sdk", sdk, "metallib", gradients, "-o", directory/"gradients.metallib"),
                pool.submit(run, "xcrun", "--sdk", sdk, "metallib", screen, fragment, "-o", directory/"fragment.metallib"),
                pool.submit(run, "xcrun", "--sdk", sdk, "metallib", gradients, screen, air, tile, "-o", directory/"render-checks.metallib"),
            ]
            for fut in futs:
                fut.result()
    run(sys.executable, "-B", compiler/"tests/verify-stage-cache.py", "--build", build,
        "--out", out/"stage-cache", fixtures/"iphoneos/fragment.metallib")
    def factory_inputs(sdk):
        return [fixtures/sdk/(name + ".metallib") for name in ("Choices", "FixedChoices", "gradients")]
    vertex_fixtures = runpy.run_path(str(compiler/"tests/verify-specialized-vertex.py"))["fixtures"]
    variants = vertex_fixtures(fixtures, "iphoneos", "4.1")
    helper = runpy.run_path(str(compiler/"verify.py"))
    spec = helper["validate"](build)
    env = dict(os.environ, MESA_SHADER_CACHE_DISABLE="true",
               XDG_CACHE_HOME=str(out/"cache"))
    surface = ["-framework", "IOSurface"]
    checks = ["optimized", "asan-ubsan"] + (["tsan"] if tsan else [])
    sources = [*core, SRC/"IOKitChannel.cpp", SRC/"NativeCompute.cpp", SRC/"NativeDraw.cpp", SRC/"NativeSurface.cpp", SRC/"OwnedSurface.mm", SRC/"xMetalIOSurface.mm", SRC/"System/LibraryFiles.mm", SRC/"System/RuntimeStitch.mm",
               SRC/"xMetal.mm", SRC/"xMetalLibrary.mm", SRC/"xMetalRender.mm", SRC/"xMetalTile.mm", SRC/"xMetalScanout.mm"]
    system_modes = runpy.run_path(str(SRC/"tests/check_system_surface.py"))["MODES"]
    system_modes += ("staged-publication-serial", "staged-publication-async", "la08-sample")
    # 24A446 VectorKit also uses a separate device library that targets iOS 17.
    alloy = vectorkit.parent / "metal_libraries" / "AlloyCommonLibrary.metallib" if vectorkit else None
    root = system_root or wallpaper_root
    cinematic = root / "PrivateFrameworks/CinematicFraming.framework/default.metallib" if root else None
    for kind in checks:
        opts, air = instrument_parallel(spec, compiler, build, kind, out, jobs, use_cache)
        host = ["xcrun", "--sdk", "macosx", "clang++", *flags, *objc, *opts, "-I", build/"host/include",
                "-DXMETAL_FDL=1"]
        tests = ("native_library", "video_planes", "video_wrappers", "bgra_uint_surface", "render", "attachments", "fragment_draw", "transformed", "indexed", "sparse", "pipeline_pairs",
                     "texture_compute", "private_writes", "cube_texture", "poster_astc", "library_files", "live_programs", "device_contract",
                     "timeline", "events", "residency", "counters", "fences", "texture_views", "mip_regions", "no_copy", "working_set", "pipeline_factories", "compute_api",
                     "sampler", "rg11b10", "program_keys", "io", "tensor", "arguments", "indirect", "metal4", "acceleration_storage", "acceleration",
                     "metal4_compiler", "metal4_execution", "metal4_sparse", "metal4_sparse_sampling", *(("metal4_ml",) if ml_fixtures else ()), "argument_compute", "wide_arguments", "nested_arguments",
                     "material_graphics", "child_gain", "author_sample", "texture_view_pool", "mesh", "mesh_bindings", "resource_state", "bindings",
                     "tile", "render_state", "render_descriptors", "stage_input", "triangle_patch", "scanout",
                     "function_factories", "shared_heap", "buffer_views", "texture_buffers", "indirect_compute",
                     *(("vsc",) if vsc else ()),
                     *(("tile_policy",) if tile_policy else ()),
                     *(("app_graphics",) if app_pipelines else ()),
                     *(("wallpaper",) if wallpaper_root else ()),
                     *(("vcp_render",) if system_root or (cinematic and cinematic.is_file()) else ()),
                     *(("transform_rgb10", "vt_compute") if system_root else ()),
                     *(("argument_pointers",) if scenekit else ()), *(("fragment_block",) if vectorkit else ()),
                     *(("alloy",) if alloy and alloy.is_file() else ()),
                     *(("tungsten",) if tungsten else ()),
                     *(("renderbox",) if renderbox else ()), *(("poster",) if poster else ()),
                     *(("glass", "multitexture", "lookup", "path", "sdf", "storage_draw", "imageblock_filters", "vector_reduction", "quartz_tiles", "quartz_indexed", "dual_mip") if quartzcore else ()))
        # Exercise the actual FDL/PM4 implementation using the same backend and
        # instrumentation as the driver; the full sampling case below is never skipped.
        packed = out / ("check-a8xx-rg11b10-" + kind)
        link_cached(["xcrun", "--sdk", "macosx", "clang++", *flags, *opts,
                     "-I", compiler/"src", "@" + str(build/"host/mesa.rsp"), "-Wno-c99-designator",
                     compiler/"tests/check-a8xx-rg11b10.cpp", *air, "-o", packed],
                    packed, use_cache=use_cache, extra_inputs=air)
        subprocess.run([packed], check=True, timeout=90, env=env)
        integers = out / ("integer-builtins-" + kind)
        link_cached([*host, compiler/"tests/integer-builtins.cpp", *air, *metal, "-o", integers],
                    integers, use_cache=use_cache, extra_inputs=air)
        subprocess.run([integers, fixtures/"iphoneos/integer-builtins.metallib"], check=True, timeout=90, env=env)
        if system_root:
            runtime = out / ("runtime-air-" + kind)
            tests_dir = compiler / "tests/runtime"
            link_cached([*host, tests_dir/"RuntimeAir.cpp", tests_dir/"test.cpp", *air, *metal, "-o", runtime],
                        runtime, use_cache=use_cache, extra_inputs=air)
            subprocess.run([runtime, system_root/"Extensions/AGXMetalG17P.bundle"], check=True, timeout=180, env=env)
            for name, args in (("test-archive", ["--system-libraries", system_root]),
                               ("specialized-bindings", [system_root])):
                binary = out / (name + "-" + kind)
                link_cached([*host, compiler/"tests"/(name + ".cpp"), *air, *metal, "-o", binary],
                            binary, use_cache=use_cache, extra_inputs=air)
                subprocess.run([binary, *args], check=True, timeout=180, env=env)
        probe = out / ("test-argument-cache-" + kind)
        link_cached([*host, compiler/"tests/check-argument-cache.cpp", *air, "-o", probe],
                    probe, use_cache=use_cache, extra_inputs=air)
        subprocess.run([probe, fixtures/"iphoneos/argument-compute.metallib", fixtures/"iphoneos/args.metallib",
                        out, fixtures/"iphoneos/dual-index.metallib", fixtures/"iphoneos/wide-arguments.metallib"],
                       check=True, timeout=90, env=env)
        objects = [out / (s.stem + "-" + kind + ".o") for s in sources]
        binaries = {test: out / ("test-" + test.replace("_", "-") + "-" + kind) for test in tests}
        check = out / ("test-surface-transfer-" + kind)
        system = out / ("test-system-surface-" + kind)
        link_deps = [*objects, *air]
        def compile_object(source, obj):
            compile_cached([*host, "-c", source, "-o", obj], obj, use_cache=use_cache)
        def link_test(test):
            video = ["-framework", "CoreVideo"] if test in ("video_planes", "video_wrappers", "transform_rgb10") else []
            link_cached([*host, *objects, SRC/"tests"/("test_" + test + ".mm"), *frameworks, *metal, *surface,
                         *video, *air, "-o", binaries[test]], binaries[test], use_cache=use_cache, extra_inputs=link_deps)
        with ThreadPoolExecutor(max_workers=jobs) as pool:
            list(pool.map(compile_object, sources, objects))
            futs = [pool.submit(link_test, test) for test in tests]
            futs.append(pool.submit(link_cached,
                [*host, *objects, SRC/"tests/test_surface_transfer.cpp", *frameworks, *metal, *surface,
                 *air, "-o", check], check, use_cache=use_cache, extra_inputs=link_deps))
            futs.append(pool.submit(link_cached,
                [*host, *objects, SRC/"tests/test_system_surface.mm", *frameworks, *metal, *surface,
                 *air, "-o", system], system, use_cache=use_cache, extra_inputs=link_deps))
            for fut in futs:
                fut.result()

        def run_one_test(test):
            binary = binaries[test]
            if test == "private_writes" and reference and kind == "optimized":
                subprocess.run([binary, fixtures/"macosx/private420.metallib", "apple"],
                               check=True, timeout=90, env={**env, "MTL_DEBUG_LAYER": "1"})
            if test in ("video_wrappers", "bgra_uint_surface"):
                lib = "video-planes" if test == "video_wrappers" else "bgra-uint-surface"
                subprocess.run([binary, fixtures/"iphoneos"/(lib + ".metallib")], check=True, timeout=90, env=env)
                return
            if test == "video_planes":
                if reference and kind == "optimized":
                    subprocess.run([binary, fixtures/"macosx/video-planes.metallib", "apple"],
                                   check=True, timeout=90, env={**env, "MTL_DEBUG_LAYER": "1"})
                subprocess.run([binary, fixtures/"iphoneos/video-planes.metallib", "test"],
                               check=True, timeout=90, env=env)
                return
            if test == "io":
                with TemporaryDirectory(dir=out) as work:
                    subprocess.run([binary, work], check=True, timeout=45, env=env)
                return
            if test == "app_graphics":
                for pair in app_pipelines:
                    subprocess.run([binary, *pair], check=True, timeout=90, env=env)
                return
            inputs = [] if test in {"metal4_sparse", "device_contract", "timeline", "events", "residency", "counters", "resource_state", "texture_views", "mip_regions", "no_copy", "sampler",
                                     "working_set", "shared_heap", "buffer_views", "tensor", "acceleration_storage", "scanout"} else [fixtures/"iphoneos"]
            if test == "acceleration":
                inputs = [fixtures/"iphoneos/ray.metallib"]
                if reference and kind == "optimized":
                    subprocess.run([binary, "--apple"], check=True, timeout=90, env=env)
            if test in {"texture_buffers", "texture_view_pool"}:
                inputs = [fixtures/"iphoneos/texture-buffers.metallib"]
            if test in ("wide_arguments", "nested_arguments", "material_graphics", "child_gain", "author_sample"):
                library = test.replace("_", "-") + ".metallib"
                inputs = [fixtures/"iphoneos"/library]
                if reference and kind == "optimized":
                    subprocess.run([binary, fixtures/"macosx"/library, "--apple"],
                                   check=True, timeout=90, env={**env, "MTL_DEBUG_LAYER":"1"})
            if test == "argument_compute":
                inputs = [fixtures/"iphoneos/argument-compute.metallib", fixtures/"iphoneos/args.metallib",
                          fixtures/"iphoneos/dual-index.metallib"]
                if reference and kind=="optimized":
                    subprocess.run([binary, fixtures/"macosx/dual-index.metallib", "--apple",
                                    fixtures/"macosx/argument-compute.metallib"],
                                   check=True, timeout=90, env={**env, "MTL_DEBUG_LAYER":"1"})
            if test == "metal4_sparse_sampling":
                inputs = [fixtures/"iphoneos/sparse.metallib", fixtures/"iphoneos/sparse-tables.metallib"]
            if test == "metal4_ml":
                inputs = [ml_fixtures]
            if test == "metal4_execution":
                inputs = [fixtures/"iphoneos"] + ([scenekit] if scenekit else [])
            if test == "indirect_compute":
                inputs = [fixtures/"iphoneos/indirect-compute.metallib", fixtures/"iphoneos/matrix.metallib"]
                if imageio:
                    inputs.append(imageio)
                elif wallpaper_root:
                    fallback = wallpaper_root / "Frameworks/ImageIO.framework/default.metallib"
                    if fallback.is_file():
                        inputs.append(fallback)
                if coreimage:
                    if len(inputs)==2:
                        inputs.append("")
                    inputs.append(coreimage)
                if reference and kind == "optimized":
                    subprocess.run([binary, "--apple", fixtures/"macosx/indirect-compute.metallib"],
                                   check=True, timeout=90, env={**env, "MTL_DEBUG_LAYER": "1"})
            if test == "mesh":
                inputs = [fixtures/"iphoneos/mesh.metallib"]
            if test == "rg11b10":
                inputs = [fixtures/"iphoneos/rg11b10.metallib"]
            if test == "stage_input":
                inputs = [fixtures/"iphoneos/stage-input.metallib"]
            if test in {"mesh_bindings", "tile", "render_state"}:
                inputs = [fixtures/"iphoneos/render-checks.metallib"]
            if test == "wallpaper":
                inputs = [wallpaper_root]
            if test == "vcp_render":
                inputs = [cinematic]
            if test == "vt_compute":
                inputs = [system_root/"Frameworks/VideoToolbox.framework/default.metallib"]
            if test == "transform_rgb10":
                inputs = [system_root/"VideoProcessors/VideoStabilizationV2.bundle/default.metallib"]
            if test in {"cube_texture", "poster_astc"}:
                inputs = [fixtures/"iphoneos/cube.metallib"]
            if test == "library_files" and system_root:
                for option in ("--system-libraries", "--system-archives"):
                    subprocess.run([binary, option, system_root], check=True, timeout=180, env=env)
            if test in ("imageblock_filters", "vector_reduction", "quartz_tiles", "quartz_indexed", "dual_mip"):
                inputs = [quartzcore]
                if test == "vector_reduction" and reference and kind == "optimized":
                    subprocess.run([binary, quartzcore, "--apple"], check=True, timeout=90, env=env)
            if test in ("renderbox", "poster", "glass", "multitexture", "lookup", "path", "sdf", "storage_draw"):
                library = {"renderbox": renderbox, "poster": poster}.get(test, quartzcore)
                if test in ("storage_draw", "renderbox") and reference and kind == "optimized":
                    subprocess.run([binary, library, "--apple"], check=True, timeout=90, env=env)
                with TemporaryDirectory(dir=out) as cache:
                    for launch in ("cold", "warm"):
                        subprocess.run([binary, library, cache, launch], check=True, timeout=90, env=env)
                return
            if test == "shared_heap":
                for mode in ("lost", "free", "timeout"):
                    subprocess.run([binary, mode], check=True, timeout=90, env=env)
            if test in {"pipeline_factories", "compute_api", "fences", "render_descriptors"}:
                inputs = [fixtures/"iphoneos/matrix.metallib"]
            if test == "fragment_draw":
                inputs = [fixtures/"iphoneos/fragment.metallib"]
            if test == "function_factories":
                inputs = factory_inputs("iphoneos")
            if test in {"transformed", "program_keys"}:
                inputs = [fixtures/"iphoneos/gradients.metallib"]
            if test in ("indexed", "sparse"):
                inputs = [fixtures/"iphoneos/render-checks.metallib"]
                if test == "sparse" and renderbox:
                    inputs.append(renderbox)
            if test == "pipeline_pairs":
                inputs = [variants]
            if test == "vsc":
                with TemporaryDirectory(dir=out) as cache:
                    for hits in ("0", "2"):
                        subprocess.run([binary, fixtures/"iphoneos/tile-policy.metallib", cache, hits],
                                       check=True, timeout=90, env=env)
                return
            if test == "tile_policy":
                inputs = [fixtures/"iphoneos/tile-policy.metallib"]
            if test=="argument_pointers":
                inputs=[scenekit,fixtures/"iphoneos/visible-consumers.metallib"]
            if test=="tungsten":
                inputs=[tungsten]
            if test=="alloy":
                inputs=[alloy]
            if test=="fragment_block":
                inputs=[vectorkit] + ([quartzcore] if quartzcore else [])
            if quartzcore and test in {"render", "fragment_draw", "transformed", "pipeline_pairs", "library_files"}:
                inputs.append(quartzcore)
            subprocess.run([binary, *inputs], check=True, timeout=90, env=env)

        with ThreadPoolExecutor(max_workers=jobs) as pool:
            futs = [pool.submit(run_one_test, test) for test in tests]
            for mode in ("normal", "duplicate", "zero", "submit", "zero-fence",
                         "same-fence", "timeout", "fault", "suspend", "free"):
                futs.append(pool.submit(subprocess.run, [check, fixtures/"iphoneos/matrix.metallib", mode],
                                        check=True, timeout=60, env=env))
            for mode in system_modes:
                futs.append(pool.submit(subprocess.run, [system, fixtures/"iphoneos", mode],
                                        check=True, timeout=60, env=env))
            for fut in futs:
                fut.result()
    if reference:
        ref_env = {**os.environ, "MTL_DEBUG_LAYER": "1"}
        scanout_mac = out / "scanout-macosx"
        build_scanout_lib(scanout_mac, sdk="macosx", target="macosx27.0")
        ref_builds = []
        ref_runs = []
        ref = out / "test-rg11b10-reference"
        ref_builds.append((["xcrun", "--sdk", "macosx", "clang++", *flags, *objc, "-O2",
                            SRC/"tests/test_rg11b10_reference.mm", *metal, "-o", ref], ref))
        ref_runs.append(([ref, fixtures/"macosx/rg11b10.metallib"], 90, ref_env))
        ref = out / "test-metal4-visible-reference"
        ref_builds.append((["xcrun", "--sdk", "macosx", "clang++", *flags, *objc, "-O2",
                            SRC/"tests/test_metal4_visible_apple.mm", *metal, "-o", ref], ref))
        ref_runs.append(([ref, fixtures/"macosx/runtime-tables.metallib"], 60, ref_env))
        if wallpaper_root:
            ref = out / "test-wallpaper-reference"
            ref_builds.append((["xcrun", "--sdk", "macosx", "clang++", *flags, *objc, "-O2",
                                SRC/"tests/test_wallpaper_reference.mm", *metal, "-o", ref], ref))
            ref_runs.append(([ref, wallpaper_root], 60, ref_env))
        for test in ("shared_heap", "residency", "buffer_views", "texture_buffers", "fences", "compute_api", "pipeline_factories", "tensor",
                     "arguments", "metal4", "metal4_compiler", *(("metal4_ml",) if ml_fixtures else ()), "metal4_sparse_reference", "mesh", "bindings", "resource_state", "stage_input", "cube_texture"):
            ref = out / ("test-" + test.replace("_", "-") + "-reference")
            drawable = ["-framework", "QuartzCore"] if test == "resource_state" else []
            ref_builds.append((["xcrun", "--sdk", "macosx", "clang++", *flags, *objc, "-O2", "-DXMETAL_APPLE_REFERENCE",
                                SRC/"tests"/("test_" + test + ".mm"), *frameworks, *metal, *surface, *drawable, "-o", ref], ref))
            inputs = [fixtures/"macosx/texture-buffers.metallib"] if test == "texture_buffers" else []
            if test in {"fences", "compute_api", "pipeline_factories"}:
                inputs = [fixtures/"macosx/matrix.metallib"]
            if test in {"arguments", "metal4", "metal4_compiler", "bindings"}:
                inputs = [fixtures/"macosx"]
            if test == "cube_texture":
                inputs = [fixtures/"macosx/cube.metallib"]
            if test == "metal4_sparse_reference":
                inputs = [fixtures/"macosx/sparse.metallib", fixtures/"macosx/sparse-tables.metallib"]
            if test == "metal4_ml":
                inputs = ["--apple", ml_fixtures, scanout_mac/"learning.metallib"]
            if test == "arguments":
                # Validate both native child encoders and direct ABI leaves.
                ref_runs.append(([ref, *inputs], 90, {**os.environ, "MTL_DEBUG_LAYER": "0"}))
                inputs.append("--direct-leaves")
            if test == "mesh":
                inputs = [fixtures/"macosx/mesh.metallib"]
            if test == "stage_input":
                inputs = [fixtures/"macosx/stage-input.metallib"]
            ref_runs.append(([ref, *inputs], 90, ref_env))
        ref = out / "test-function-reference"
        ref_builds.append((["xcrun", "--sdk", "macosx", "clang++", *flags, *objc, "-O2", "-DXMETAL_APPLE_REFERENCE",
                            SRC/"tests/test_function_factories.mm", *frameworks, *metal, "-o", ref], ref))
        ref_runs.append(([ref, *factory_inputs("macosx")], 90, ref_env))
        shared = out / "test-system-surface-reference"
        ref_builds.append((["xcrun", "--sdk", "macosx", "clang++", *flags, *objc, "-O2",
                            SRC/"tests/test_system_surface_reference.mm", *frameworks, *metal, *surface, "-o", shared], shared))
        ref_runs.append(([shared], 90, ref_env))
        ref = out / "test-attachments-reference"
        ref_builds.append((["xcrun", "--sdk", "macosx", "clang++", *flags, *objc, "-O2", "-DXMETAL_APPLE_REFERENCE",
                            SRC/"tests/wave1/RenderChecks.mm", SRC/"tests/wave1/PrivateChecks.mm", SRC/"tests/wave1/TileChecks.mm",
                            SRC/"tests/wave1/MipChecks.mm", SRC/"tests/wave1/FrameLoop.mm", *frameworks, *metal, "-o", ref], ref))
        ref_runs.append(([ref, fixtures/"macosx/render-checks.metallib", *([quartzcore, out/"frames-apple.csv"] if quartzcore else [])], 90, ref_env))
        ref = out / "test-texture-compute-reference"
        ref_builds.append((["xcrun", "--sdk", "macosx", "clang++", *flags, *objc, "-O2", "-DXMETAL_APPLE_REFERENCE",
                            SRC/"TextureComputeReadback.mm", *metal, "-o", ref], ref))
        ref_runs.append(([ref, "--verify-textures", fixtures/"macosx/matrix.metallib", fixtures/"macosx/channelProbe.metallib"], 90, ref_env))
        device_ref = out / "test-device-reference"
        ref_builds.append((["xcrun", "--sdk", "macosx", "clang++", *flags, *objc, "-O2",
                            SRC/"tests/test_device_reference.mm", *frameworks, *metal, "-o", device_ref], device_ref))
        ref_runs.append(([device_ref], 60, env))
        ref = out / "test-render-reference"
        ref_builds.append((["xcrun", "--sdk", "macosx", "clang++", *flags, *objc, "-O2", "-DXMETAL_APPLE_REFERENCE",
                            SRC/"RenderReadback.mm", *metal, "-o", ref], ref))
        ref_runs.append(([ref, "--verify-triangle", fixtures/"macosx/matrix.metallib"], 90, ref_env))
        grad_ref = out / "test-gradient-reference"
        ref_builds.append((["xcrun", "--sdk", "macosx", "clang++", *flags, *objc, "-O2", "-DXMETAL_APPLE_REFERENCE",
                            SRC/"GradientReadback.mm", *metal, "-o", grad_ref], grad_ref))
        libraries = [("", fixtures/"macosx/gradients.metallib")]
        if quartzcore:
            libraries.append(("system-", quartzcore))
        for prefix, library in libraries:
            for mode in ("gradients", "modes"):
                ref_runs.append(([grad_ref, "--verify-" + prefix + mode, library], 90, ref_env))
        frag_ref = out / "test-fragment-reference"
        ref_builds.append((["xcrun", "--sdk", "macosx", "clang++", *flags, *objc, "-O2", "-DXMETAL_APPLE_REFERENCE",
                            SRC/"FragmentReadback.mm", *metal, "-o", frag_ref], frag_ref))
        ref_runs.append(([frag_ref, "--verify-fragment", fixtures/"macosx/fragment.metallib"], 90, ref_env))
        scanout_ref = out / "test-scanout-reference"
        ref_builds.append((["xcrun", "--sdk", "macosx", "clang++", "-I", scanout_mac, *flags, *objc, "-O2",
                            "-DXMETAL_APPLE_REFERENCE", SRC/"xMetalScanout.mm", SRC/"tests/test_scanout.mm",
                            *frameworks, *metal, "-o", scanout_ref], scanout_ref))
        ref_runs.append(([scanout_ref], 90, ref_env))
        with ThreadPoolExecutor(max_workers=jobs) as pool:
            list(pool.map(lambda item: link_cached(item[0], item[1], use_cache=use_cache), ref_builds))
        with ThreadPoolExecutor(max_workers=min(3, jobs)) as pool:
            list(pool.map(lambda item: subprocess.run(item[0], check=True, timeout=item[1], env=item[2]), ref_runs))


def audit_map(data, symbols):
    # A link map includes arbitrary bytes from literal data. Attribute the
    # three NIR opcode names to their exact generated object, and reject
    # references in any code, libraries, symbols or other data.
    source = re.findall(rb"^\[ *(\d+)\] .*?/libxMetalAir\.a\(meson-generated_\.\._nir_intrinsics\.c\.o\)$",
                        data, re.M)
    literals = {b"load_vulkan_descriptor", b"vulkan_resource_index", b"vulkan_resource_reindex"}
    forbidden = re.compile(rb"vulkan|turnip|metal2vulkan|mockxnu|mocktransport|hostchannel|libllvm|spir[-_]?v", re.I)
    if forbidden.search(symbols.encode("utf-8")):
        raise ValueError("unexpected API, translation or test symbol")
    seen = set()
    for line in data.splitlines():
        if not forbidden.search(line):
            continue
        match = re.fullmatch(rb"0x[0-9A-Fa-f]+\s+0x[0-9A-Fa-f]+\s+\[ *(\d+)\] literal string: ([a-z_]+)", line)
        if (match is None or source != [match[1]] or match[2] not in literals or match[2] in seen):
            raise ValueError("unexpected link map entry " + repr(line[:192]))
        seen.add(match[2])
    return sorted(x.decode("ascii") for x in seen)


def audit_library(exe, link_map):
    info = audit(exe)
    symbols = output("xcrun", "nm", "-j", exe)
    for name in ("-[xMetalDevice(NativeLibrary) newLibraryWithData:error:]",
                 "-[xMetalComputeCommandEncoder dispatchThreadgroups:threadsPerThreadgroup:]",
                 "NativeAdrenoClient6submit", "NativeAdrenoClient9waitFence", "NativeCompute6append",
                 "7Session5Batch6submit", "7Session6retire", "7Session7install", "7Session9uninstall",
                 "-[xMetalCommandBuffer executeMixed:ticket:notice:empty:]",
                 "-[xMetalIndirectWork appendToBatch:]",
                 "-[xMetalArgumentEncoder setArgumentBuffer:offset:]",
                 "-[xMetalDevice(Metal4) newMTL4CommandQueue]",
                 "-[xMetal4ComputeCommandEncoder dispatchThreadsWithIndirectBuffer:]",
                 "-[xMetal4RenderCommandEncoder executeCommandsInBuffer:withRange:]",
                 "-[xMetalCommandQueue retireInOrder:]",
                 "-[xMetalDevice(NativeRender) newRenderPipelineStateWithDescriptor:error:]",
                 "NativeCompute14appendTextures", "_xmetal_emit_textures", "_xmetal_emit_reduction",
                 "-[xMetalComputeCommandEncoder setTexture:atIndex:]",
                 "-[xMetalRenderCommandEncoder setVertexBytes:length:atIndex:]",
                 "-[xMetalRenderCommandEncoder setVertexBufferOffset:atIndex:]",
                 "-[xMetalRenderCommandEncoder setFragmentSamplerState:atIndex:]",
                 "-[xMetalRenderCommandEncoder setFragmentTexture:atIndex:]",
                 "-[xMetalTransformDraw appendToBatch:]", "NativeDraw17appendTransformed",
                 "-[xMetalRenderCommandEncoder setFragmentBytes:length:atIndex:]",
                 "-[xMetalRenderCommandEncoder setFragmentBuffer:offset:atIndex:]",
                 "NativeDraw6append", "6xmetal3air7Library4open", "6xmetal3air7Library7compile",
                 "_xmetal_emit", "_xmetal_backend_compile", "_xmetal_binary_link", "_ir3_shader_get_variant",
                 "_fdl6_layout_image", "fdl6_view_init", "6xmetal4a8xx9bindImage"):
        if name not in symbols:
            raise ValueError("missing xMetal entry " + name)
    if re.search(r"^_+(?:vk[A-Z]|tu_|spirv_|LLVM|[A-Za-z0-9_]*4llvm)", symbols, re.M):
        raise ValueError("unexpected API or translator symbol")
    info["nir_metadata"] = audit_map(link_map.read_bytes(), symbols)
    return info


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--framework", type=Path, default=ROOT.parent / "UniXNU")
    p.add_argument("--soc", type=Path, default=ROOT.parent / "UniXNU-sm8850-common")
    p.add_argument("--out", type=Path, required=True)
    p.add_argument("--tsan", action="store_true", help="also exercise concurrent submission under TSan")
    p.add_argument("--estimated-fragments", action="store_true",
                   help="enable caller-supplied coverage hints on automatic local render passes")
    p.add_argument("--vsc", action="store_true", help="enable A840 binning on eligible GMEM passes")
    p.add_argument("--quartzcore", type=Path,
                   help="also inspect a locally provided iOS 27 QuartzCore default.metallib (host only)")
    p.add_argument("--coreimage", type=Path, help="verify CoreImage sparse tile dispatches")
    p.add_argument("--imageio", type=Path, help="inspect sampled and writable argument tables with stock ImageIO kernels")
    p.add_argument("--scenekit", type=Path, help="verify SceneKit argument pointer dispatches")
    p.add_argument("--tungsten", type=Path, help="verify Tungsten render pipelines and dynamic descriptors")
    p.add_argument("--vectorkit", type=Path, help="verify VectorKit explicit fragment imageblocks and sibling AlloyCommonLibrary when present")
    p.add_argument("--renderbox", type=Path, help="link and submit stock RenderBox programs on the host channel")
    p.add_argument("--poster", type=Path, help="check MonogramPosterExtension vertex streams and shading")
    p.add_argument("--system-root", type=Path, help="24A446 System/Library for archive, binding, VCP and DeepZoom checks")
    p.add_argument("--wallpaper-root", type=Path, help="24A446 System/Library for Dynamic and Mercury draw tests")
    p.add_argument("--wallpaper-readback", action="store_true",
                   help="build xMetal-wallpaper (--wallpaper-pixels, --wallpaper-motion or --wallpaper-all)")
    p.add_argument("--mesh-readback", action="store_true", help="build xMetal-mesh for mesh.metallib")
    p.add_argument("--ray-readback", action="store_true", help="build xMetal-ray for --verify-ray ray.metallib")
    p.add_argument("--app-pipeline", action="append", nargs=3, metavar=("METALLIB", "VS", "FS"),
                   help="submit a single-color app pipeline with no vertex uniforms in all three host modes")
    p.add_argument("--apple-reference", action="store_true",
                   help="also run the same texture workload on the Mac's native Metal GPU")
    p.add_argument("--ml-fixtures", type=Path, help="directory of generated ML test packages")
    p.add_argument("--compiler", type=Path, help="also qualify compute and rendering against a full xMetal build.py output")
    p.add_argument("-j", "--jobs", type=int, default=DEFAULT_JOBS, help="parallel compile and host test workers")
    p.add_argument("--no-cache", action="store_true", help="ignore cached object and test binary outputs")
    args = p.parse_args()
    jobs = max(1, args.jobs)
    use_cache = not args.no_cache
    if (args.vsc or args.coreimage or args.imageio or args.scenekit or args.vectorkit or args.tungsten or args.renderbox or args.quartzcore or args.poster or args.app_pipeline or
            args.system_root or args.wallpaper_root or args.wallpaper_readback or args.mesh_readback or args.ray_readback) and not args.compiler:
        p.error("graphics checks require --compiler")
    if args.ml_fixtures and not args.compiler:
        p.error("ML fixture checks require --compiler")
    if args.ml_fixtures and not args.ml_fixtures.is_dir():
        p.error("--ml-fixtures must be a directory")
    if args.compiler and not args.ml_fixtures:
        print("SKIP Metal 4 ML fixture checks (supply --ml-fixtures)")
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    scanout_ios = out / "scanout-ios"
    build_scanout_lib(scanout_ios, sdk="iphoneos", target="ios27.0")
    adreno = args.framework.resolve() / "drivers/Adreno740"
    flags = ["-std=c++17", "-Wall", "-Wextra", "-Werror", "-I", adreno,
             "-I", args.soc.resolve() / "gpu", "-I", args.soc.resolve() / "gpu/xMetal/include",
             "-I", SRC, "-I", scanout_ios]
    if args.estimated_fragments:
        flags.append("-DXMETAL_ESTIMATED_FRAGMENTS=1")
    core = [adreno / "NativeAdrenoClient.cpp", SRC / "NativeSession.cpp"]
    sanitizers = ["address,undefined"] + (["thread"] if args.tsan else [])
    objc = ["-fobjc-arc", "-fblocks"]
    frameworks = ["-framework", "IOKit", "-framework", "CoreFoundation"]
    metal = ["-framework", "Metal", "-framework", "Foundation", "-lcompression"]
    base_builds = []
    base_runs = []
    for sanitizer in sanitizers:
        host = out / ("test-session-" + sanitizer)
        base_builds.append((["xcrun", "--sdk", "macosx", "clang++", *flags, "-O1", "-g",
                             "-fsanitize=" + sanitizer, "-fno-sanitize-recover=all", *core,
                             SRC / "tests/test_session.cpp", "-o", host], host))
        base_runs.append(([host], 30, None))
        dependencies = out / ("test-batch-dependencies-" + sanitizer)
        base_builds.append((["xcrun", "--sdk", "macosx", "clang++", *flags, "-O1", "-g",
                             "-fsanitize=" + sanitizer, "-fno-sanitize-recover=all",
                             "-DXMETAL_BATCH_INDEX_TEST=1", *core, SRC / "tests/test_batch_dependencies.cpp",
                             "-o", dependencies], dependencies))
        base_runs.append(([dependencies], 60, None))
        compositor = out / ("test-compositor-timing-" + sanitizer)
        base_builds.append((["xcrun", "--sdk", "macosx", "clang++", *flags, "-O1", "-g",
                             "-fsanitize=" + sanitizer, "-fno-sanitize-recover=all",
                             SRC / "tests/test_compositor_timing.cpp", "-o", compositor], compositor))
        base_runs.append(([compositor], 30, None))
        timing = out / ("test-pass-timing-" + sanitizer)
        base_builds.append((["xcrun", "--sdk", "macosx", "clang++", *flags, "-O1", "-g",
                             "-fsanitize=" + sanitizer, "-fno-sanitize-recover=all",
                             SRC / "tests/test_pass_timing.cpp", "-o", timing], timing))
        base_runs.append(([timing], 30, None))
        for name in ("metal", "texture"):
            api = out / (f"test-{name}-" + sanitizer)
            base_builds.append((["xcrun", "--sdk", "macosx", "clang++", *flags, *objc, "-O1", "-g",
                                 "-fsanitize=" + sanitizer, "-fno-sanitize-recover=all", *core,
                                 SRC / "IOKitChannel.cpp", SRC / "xMetal.mm", SRC / "xMetalScanout.mm",
                                 SRC / f"tests/test_{name}.mm", *frameworks, *metal, "-o", api], api))
            base_runs.append(([api], 30, None))
    if args.apple_reference:
        ref = out / "test-texture-reference"
        base_builds.append((["xcrun", "--sdk", "macosx", "clang++", *flags, *objc, "-O2",
                             SRC / "tests/test_texture_reference.mm", *metal, "-o", ref], ref))
        base_runs.append(([ref], 30, {**os.environ, "MTL_DEBUG_LAYER": "1"}))
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        list(pool.map(lambda item: link_cached(item[0], item[1], use_cache=use_cache), base_builds))
        list(pool.map(lambda item: subprocess.run(item[0], check=True, timeout=item[1], env=item[2]), base_runs))
    if args.compiler:
        build = args.compiler.resolve()
        compiler = args.soc.resolve() / "gpu/xMetal"
        if args.vsc:
            flags.append("-DXMETAL_VSC=1")
        test_library(compiler, build, out, flags, objc, core, frameworks, metal, args.tsan, args.apple_reference,
                     args.quartzcore, args.renderbox, args.scenekit, args.vectorkit, args.tungsten, args.imageio, args.coreimage, args.poster, args.app_pipeline, args.wallpaper_root,
                     jobs=jobs, use_cache=use_cache, system_root=args.system_root,
                     ml_fixtures=args.ml_fixtures.resolve() if args.ml_fixtures else None)
        flags.extend(["-I", build/"ios/include", "-DXMETAL_FDL=1"])
    ios = ["xcrun", "--sdk", "iphoneos", "clang++", *flags,
           "-target", "arm64e-apple-ios27.0", "-O2", "-fstack-protector-strong"]
    sources = [*core, SRC / "IOKitChannel.cpp", SRC / "xMetal.mm", SRC / "xMetalScanout.mm"]
    if args.compiler:
        sources += [SRC/"NativeCompute.cpp", SRC/"xMetalLibrary.mm", SRC/"NativeDraw.cpp", SRC/"xMetalRender.mm", SRC/"xMetalTile.mm", SRC/"NativeSurface.cpp", SRC/"OwnedSurface.mm", SRC/"xMetalIOSurface.mm", SRC/"System/LibraryFiles.mm", SRC/"System/RuntimeStitch.mm"]
    objects = [out / (source.stem + ".o") for source in sources]
    def compile_ios(source, obj):
        compile_cached([*ios, *(objc if source.suffix == ".mm" else []), "-c", source, "-o", obj],
                       obj, use_cache=use_cache)
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        list(pool.map(compile_ios, sources, objects))
    lib = out / "libxMetal.a"
    run("xcrun", "libtool", "-static", "-o", lib, *objects)
    link_readbacks(args, out, ios, objc, frameworks, metal, jobs=jobs)


def link_readbacks(args, out, ios, objc, frameworks, metal, jobs=DEFAULT_JOBS):
    lib = out / "libxMetal.a"
    build = args.compiler.resolve() if args.compiler else None
    backend = [build/"ios/libxMetalAir.a"] if build else []
    exe = out / "xMetal-readback"
    blit = out / "xMetal-blit"
    def build_and_audit_base():
        run(*ios, SRC / "NativeReadback.cpp", lib, *backend, *frameworks,
            "-Wl,-map," + str(out / "readback.map"), "-o", exe)
        return audit(exe)
    def build_and_audit_blit():
        run(*ios, *objc, SRC / "MetalReadback.mm", lib, *backend, *frameworks, *metal,
            *(["-framework", "IOSurface"] if build else []),
            "-Wl,-map," + str(out / "blit.map"), "-o", blit)
        return audit(blit)
    probes = []
    if args.compiler:
        # These Objective-C categories must reach all images even when no
        # ordinary symbol directly references their object files.
        probes = [("compute", "ComputeReadback.mm"), ("render", "RenderReadback.mm"),
                  ("fragment", "FragmentReadback.mm"), ("gradients", "GradientReadback.mm"),
                  ("textures", "TextureComputeReadback.mm")]
        if args.wallpaper_readback:
            probes.append(("wallpaper", "tests/test_wallpaper.mm"))
        if args.mesh_readback:
            probes.append(("mesh", "tests/test_mesh.mm"))
        if args.ray_readback:
            probes.append(("ray", "RayReadback.mm"))
    def build_and_audit_probe(item):
        kind, source = item
        probe_exe = out / ("xMetal-" + kind)
        link_map = out / (kind + ".map")
        extra = [f"-DXMETAL_{kind.upper()}_READBACK=1"] if kind in {"mesh", "wallpaper"} else []
        run(*ios, *objc, *extra, SRC/source, "-Wl,-dead_strip", "-Xlinker", "-force_load", "-Xlinker", lib,
            *frameworks, *metal, "-framework", "IOSurface", build/"ios/libxMetalAir.a",
            "-Xlinker", "-map", "-Xlinker", link_map, "-o", probe_exe)
        result = audit_library(probe_exe, link_map)
        if kind == "render":
            symbols = output("xcrun", "nm", "-j", probe_exe)
            for name in ("copyRetiredDraw", "readbackPixelSHA256", "_IOSurfaceCreate", "_IOSurfaceLock",
                         "_IOSurfaceUnlock", "_IORegistryEntryGetRegistryEntryID",
                         "newTextureWithDescriptor:iosurface:plane:", "_IOSurfaceGetBaseAddress",
                         "_IOSurfaceIncrementUseCount", "_IOSurfaceDecrementUseCount"):
                if name not in symbols:
                    raise ValueError("missing offscreen entry " + name)
            if any(word in symbols for word in ("OwnedSurfaceHostTest", "_IOSurfaceLookup", "_IOSurfaceCreateMachPort")):
                raise ValueError("unwanted host test or external surface access in render image")
        return kind, result
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        f_base = pool.submit(build_and_audit_base)
        f_blit = pool.submit(build_and_audit_blit)
        f_probes = [pool.submit(build_and_audit_probe, item) for item in probes]
        info = {"readback": f_base.result(), "blit": f_blit.result(),
                "archive_sha256": hashlib.sha256(lib.read_bytes()).hexdigest(),
                "vsc": args.vsc, "estimated_fragments": args.estimated_fragments,
                "device_run": "pending"}
        if args.compiler:
            info["compiler_sha256"] = hashlib.sha256((build / "ios/libxMetalAir.a").read_bytes()).hexdigest()
            for fut in f_probes:
                kind, result = fut.result()
                info[kind] = result
            info["fixtures"] = json.loads((out/"metal-fixtures/report.json").read_text())
    (out / "xMetal.json").write_text(json.dumps(info, indent=2) + "\n")
    print("PASS arm64e iOS 27 direct client and link audit. xMetal GPU not exercised.")


if __name__ == "__main__":
    main()
