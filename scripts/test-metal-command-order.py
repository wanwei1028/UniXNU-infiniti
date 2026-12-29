#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Run byte-checked copy and fill workloads on the Mac GPU and host xMetal transport.

The same Apple-only source also compiles and links against the iPhoneOS SDK.
No device connection, installation, application launch or system changes.
"""
import argparse
from pathlib import Path
import subprocess
import tempfile

DEVICE = Path(__file__).resolve().parents[1]


def run(*args):
    subprocess.run(args, check=True, timeout=60)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--framework', type=Path, default=DEVICE.parent / 'UniXNU')
    parser.add_argument('--soc', type=Path, default=DEVICE.parent / 'UniXNU-sm8850-common')
    parser.add_argument('--tsan', action='store_true')
    args = parser.parse_args()
    root = DEVICE / 'drivers/xMetal'
    test = root / 'tests/test_command_order.mm'
    gpu = args.framework.resolve() / 'drivers/Adreno740'
    flags = ['-std=c++17', '-O1', '-Wall', '-Wextra', '-Werror', '-fobjc-arc', '-fblocks']
    libs = ['-framework', 'Foundation', '-framework', 'Metal']
    mac = ['xcrun', '--sdk', 'macosx', 'clang++', *flags]
    with tempfile.TemporaryDirectory(prefix='xMetal-queue-') as tmp:
        folder = Path(tmp)
        apple, ios = folder / 'apple', folder / 'ios'
        run(*mac, '-DXMETAL_TEST=0', test, *libs, '-o', apple)
        run(apple)
        run('xcrun', '--sdk', 'iphoneos', 'clang++', *flags, '-target', 'arm64e-apple-ios27.0',
            '-DXMETAL_TEST=0', test, *libs, '-o', ios)
        arch = subprocess.check_output(['xcrun', 'lipo', '-archs', ios], text=True).strip()
        meta = subprocess.check_output(['xcrun', 'vtool', '-show-build', ios], text=True)
        if arch != 'arm64e' or 'platform IOS' not in meta or 'minos 27.0' not in meta:
            raise RuntimeError('unexpected iOS build profile')
        print('PASS Apple reference linked for iOS 27.0 arm64e, device run pending', flush=True)
        for sanitizer in ['address,undefined'] + (['thread'] if args.tsan else []):
            model = folder / ('test-order-' + sanitizer)
            run(*mac, '-DXMETAL_TEST=1', '-g', '-fsanitize=' + sanitizer, '-fno-sanitize-recover=all',
                '-I', gpu, '-I', args.soc.resolve()/'gpu', '-I', root, gpu/'NativeAdrenoClient.cpp',
                root/'NativeSession.cpp', root/'xMetal.mm', test, *libs, '-o', model)
            run(model)
            print('PASS host xMetal callback order under', sanitizer, flush=True)


if __name__ == '__main__':
    main()
