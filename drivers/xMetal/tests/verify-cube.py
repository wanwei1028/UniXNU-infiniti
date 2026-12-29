#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Compile Cube AIR and verify xMetal's host descriptors and Apple reference pixels."""
import argparse
import json
import os
from pathlib import Path
import runpy
import subprocess


HERE = Path(__file__).resolve().parent
SRC = HERE.parent
WORKSPACE = SRC.parents[2]
OBJECTS = ('NativeAdrenoClient', 'NativeSession', 'IOKitChannel', 'NativeCompute', 'NativeDraw',
           'NativeSurface', 'OwnedSurface', 'xMetalIOSurface', 'LibraryFiles', 'RuntimeStitch',
           'xMetal', 'xMetalLibrary', 'xMetalRender', 'xMetalTile', 'xMetalScanout')


def run(*cmd, env=None):
    subprocess.run(cmd, check=True, env=env)


def metal(sdk, out):
    air, lib = (out / f'cube-{sdk}.{extension}' for extension in ('air', 'metallib'))
    target = ('-target', 'air64-apple-ios27.0') if sdk == 'iphoneos' else ()
    run('xcrun', '--sdk', sdk, 'metal', *target, '-std=metal4.1', '-O3', '-Wall', '-Wextra',
        '-Werror', '-c', HERE / 'test_cube_sample.metal', '-o', air)
    run('xcrun', '--sdk', sdk, 'metallib', air, '-o', lib)
    return lib


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--compiler', type=Path, required=True, help='Output of the current xMetal build.py')
    p.add_argument('--check', type=Path, required=True, help='Output of check-xMetal.py for the same compiler')
    p.add_argument('--out', type=Path, required=True)
    p.add_argument('--apple-reference', action='store_true')
    args = p.parse_args()
    build, check, out = (path.resolve() for path in (args.compiler, args.check, args.out))
    config = json.loads((check / 'xMetal.json').read_text())
    compiler_src = WORKSPACE / 'UniXNU-sm8850-common/gpu/xMetal'
    spec = runpy.run_path(str(compiler_src / 'verify.py'))['validate'](build)
    out.mkdir(parents=True, exist_ok=True)
    ios = metal('iphoneos', out)
    cxx = ['xcrun', '--sdk', 'macosx', 'clang++', '-std=c++17', '-Wall', '-Wextra', '-Werror']
    driver = ['-fobjc-arc', '-fblocks', '-DXMETAL_FDL=1', '-I', build / 'host/include', '-I', SRC,
              '-I', WORKSPACE / 'UniXNU/drivers/Adreno740', '-I', compiler_src.parent,
              '-I', check / 'scanout-ios']
    if config['vsc']:
        driver += ['-DXMETAL_VSC=1']
    if config['estimated_fragments']:
        driver += ['-DXMETAL_ESTIMATED_FRAGMENTS=1']
    frameworks = ['-framework', 'Metal', '-framework', 'Foundation', '-framework', 'IOKit',
                  '-framework', 'CoreFoundation', '-framework', 'IOSurface', '-lcompression']
    archive = build / 'host/libxMetalAir.a'
    env = dict(os.environ, MESA_SHADER_CACHE_DISABLE='true')
    test = out / 'test-cube-air'
    run(*cxx, '-O2', '-I', build / 'host/include', HERE / 'test_cube_air.cpp', archive, '-o', test)
    run(test, ios, env=env)
    for mode in ('optimized', 'asan-ubsan'):
        test = out / f'test-cube-{mode}'
        objects = [check / f'{name}-{mode}.o' for name in OBJECTS]
        if mode == 'optimized':
            flags = ['-O2']
            air = [archive]
        else:
            flags = ['-O1', '-g', '-fsanitize=address,undefined', '-fno-sanitize-recover=all']
            air = sorted((check / 'host/address,undefined').glob('*.o'))
            if not air:
                raise SystemExit('Missing ASAN/UBSAN compiler objects from check-xMetal.py')
            air += [build / 'mesa-host' / name for name in spec['ARCHIVES']]
        run(*cxx, *flags, *driver, *objects, HERE / 'test_cube_texture.mm', *air, *frameworks, '-o', test)
        run(test, ios, env=env)
    if args.apple_reference:
        test = out / 'test-cube-apple'
        run(*cxx, '-O2', '-fobjc-arc', '-DXMETAL_APPLE_REFERENCE=1', HERE / 'test_cube_texture.mm',
            '-framework', 'Metal', '-framework', 'Foundation', '-o', test)
        run(test, metal('macosx', out), env=dict(env, MTL_DEBUG_LAYER='1'))


if __name__ == '__main__':
    main()
