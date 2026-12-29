// SPDX-License-Identifier: BSD-2-Clause-Patent
// Separate macOS reference. This cannot report xMetal or iOS selection.
#import "DeviceWork.hpp"
#include <cstdio>

int main(int argc, const char **argv)
{
    @autoreleasepool {
        if (argc != 2) return 2;
        auto device = MTLCreateSystemDefaultDevice();
        devicework::Receipt result;
        if (devicework::run(device, @"/dev/null", result) || result.completed || result.pixels ||
            std::strcmp(result.stage, "fixture")) return 3;
        bool ok = devicework::run(device, [NSString stringWithUTF8String:argv[1]], result);
        std::printf("%s macOS reference stage=%s completed=%u bytes=%zu pixels=%zu covered=%zu error=%ld timeout=%d\n",
                    ok ? "PASS" : "FAIL", result.stage, result.completed, size_t(result.sharedBytes),
                    size_t(result.pixels), size_t(result.covered), long(result.error), int(result.timedOut));
        return ok ? 0 : 1;
    }
}
