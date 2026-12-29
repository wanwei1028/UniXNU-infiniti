// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import <Metal/Metal.h>

namespace systemprobe {
struct Gradient {
    static constexpr unsigned width = 256, height = 128;
    const char *stage = "not-requested";
    uint64_t commitNs = 0, waitNs = 0;
    NSInteger error = 0;
    bool timeout = false;
};
bool draw(id<MTLDevice>, NSString *, Gradient &);
bool finish(id<MTLCommandBuffer>, NSMutableDictionary *);
NSDictionary *surface(id<MTLDevice>);
NSDictionary *rgba(id<MTLDevice>);
NSDictionary *glassProbe(id<MTLDevice>);
NSDictionary *runtimeMSL(id<MTLDevice>);
NSDictionary *drawable(id<MTLDevice>, bool readback = false);
} // namespace systemprobe
