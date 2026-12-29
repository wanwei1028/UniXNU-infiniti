#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Exercise privately allocated IOSurfaces on a Mac and cross-link for iOS."""
import argparse
import os
from pathlib import Path
import re
import subprocess


def main():
    src = Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ('framework', 'soc', 'out'):
        parser.add_argument('--' + arg, type=Path, required=True)
    parser.add_argument('--tsan', action='store_true')
    args = parser.parse_args()
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    flags = ['-std=c++17', '-Wall', '-Wextra', '-Werror', '-fobjc-arc', '-fblocks',
             '-I', args.framework.resolve() / 'drivers/Adreno740', '-I', args.soc.resolve() / 'gpu',
             '-I', src]
    deps = ['-framework', 'IOSurface', '-framework', 'CoreFoundation']
    source = src / 'OwnedSurface.mm'
    host = ['xcrun', '--sdk', 'macosx', 'clang++', *flags, '-DXMETAL_OWNED_SURFACE_HOST_TEST']
    modes = [('optimized', ['-O2']), ('asan-ubsan', ['-O1', '-g', '-fsanitize=address,undefined',
                                                  '-fno-sanitize-recover=all'])]
    if args.tsan:
        modes.append(('tsan', ['-O1', '-g', '-fsanitize=thread', '-fno-sanitize-recover=all']))
    for kind, opts in modes:
        exe = out / ('test-owned-surface-' + kind)
        subprocess.run([*host, *opts, source, src / 'tests/test_owned_surface.mm', *deps, '-framework',
                        'Foundation', '-framework', 'Metal', '-o', exe], cwd=out, check=True, timeout=90)
        subprocess.run([exe], env=dict(os.environ, MTL_DEBUG_LAYER='1'), check=True, timeout=90, cwd=out)

    # A link-only image for inspecting the production class without the
    # Mac's Metal objects, tests or connection to a device service.
    ios = ['xcrun', '--sdk', 'iphoneos', 'clang++', '-target', 'arm64e-apple-ios27.0', '-O2']
    obj = out / 'OwnedSurface.o'
    binary = out / 'OwnedSurface-link.dylib'
    subprocess.run([*ios, *flags, '-c', source, '-o', obj], cwd=out, check=True, timeout=90)
    subprocess.run([*ios, '-dynamiclib', obj, *deps, '-o', binary], cwd=out, check=True, timeout=90)

    def inspect(*cmd):
        return subprocess.check_output(['xcrun', *cmd, binary], text=True, timeout=30)

    meta = inspect('vtool', '-show-build')
    if (inspect('lipo', '-archs').strip() != 'arm64e' or 'platform IOS' not in meta or
            not re.search(r'minos +27\.0$', meta, re.M)):
        raise ValueError('Expected arm64e iOS 27.0')
    imported = inspect('nm', '-ju')
    if 'OwnedSurface' in inspect('nm', '-gjU') or 'OwnedSurfaceHostTest' in inspect('nm', '-j'):
        raise ValueError('Unexpected surface exports or test code')
    for symbol in ('IOSurfaceCreate', 'IOSurfaceLock', 'IOSurfaceUnlock', 'IOSurfaceIncrementUseCount',
                   'IOSurfaceDecrementUseCount', 'CC_SHA256_Update'):
        if '_' + symbol not in imported.splitlines():
            raise ValueError('Missing API ' + symbol)
    if re.search(r'IOSurface(Lookup|GetID|CreateMachPort|CreateXPCObject)|_MTL|IOConnect|IOService', imported):
        raise ValueError('Unexpected import into isolated frame implementation')
    print('PASS arm64e iOS 27 link and symbol audit. No device execution.')


if __name__ == '__main__':
    main()
