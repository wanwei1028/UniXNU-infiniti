// SPDX-License-Identifier: BSD-2-Clause-Patent
// Run explicitly on the target device only after qualifying the driver and command path.
// Input is the iPhoneOS matrix.metallib and increment13.metallib fixture pair.
#import "xMetalLibrary.h"
#include <array>
#include <cstdio>
#include <cstring>

namespace {
constexpr size_t threads = 256;
constexpr size_t guard = 32;
constexpr uint32_t sentinel = 0x7fa05391;

xMetalLibrary *load(xMetalDevice *device, const char *path)
{
    NSData *data = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:path]];
    if (!data.length) return nil;
    dispatch_data_t region = dispatch_data_create(data.bytes, data.length, nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    NSError *error = nil;
    auto library = [device newLibraryWithData:region error:&error];
    if (!library) std::fprintf(stderr, "Library failed, code %ld\n", (long)error.code);
    return library;
}

bool verify(xMetalCommandQueue *queue, xMetalLibrary *library, NSString *name, uint32_t increment)
{
    auto device = queue.device;
    auto fn = [library newFunctionWithName:name];
    if (!fn || fn.functionType != MTLFunctionTypeKernel) return false;
    NSError *error = nil;
    auto pipeline = [device newComputePipelineStateWithFunction:fn error:&error];
    if (!pipeline || pipeline.threadExecutionWidth != 64 || pipeline.maxTotalThreadsPerThreadgroup != 64) {
        std::fprintf(stderr, "%s pipeline failed, code %ld\n", name.UTF8String, (long)error.code);
        return false;
    }
    auto is = [name](NSString *other) { return [name isEqualToString:other]; };
    const bool vector = is(@"swizzle") || is(@"scaleBias");
    const bool reduction = is(@"reduce");
    if (pipeline.staticThreadgroupMemoryLength != (reduction ? 256u : 0u)) return false;
    const size_t size = threads * (vector ? 4 : 1) + 2 * guard;
    std::array<uint32_t, threads * 4 + 2 * guard> input, output, expected;
    input.fill(0xcdcdcdcd);
    output.fill(sentinel);
    expected = output;
    if (reduction)
        for (size_t g = 0; g < threads / 64; ++g) expected[guard+g] = 0;
    for (uint32_t i = 0; i < threads; ++i) {
        if (vector) {
            float f[] = {float(i), float(i & 15), -float(i), 0.5f};
            std::memcpy(input.data()+guard+4*i, f, sizeof(f));
            if (is(@"swizzle")) std::swap(f[0], f[2]);
            else for (float &x : f) x = x*0.5f + 0.25f;
            std::memcpy(expected.data()+guard+4*i, f, sizeof(f));
        } else {
            const uint32_t x = i%3 ? uint32_t(0xfffffff0u + i*0x1000ffu) : i*3;
            input[guard+i] = x;
            if (reduction) expected[guard + i/64] += x;
            else if (is(@"increment")) expected[guard+i] = x + increment;
            else if (is(@"affine")) expected[guard+i] = x*17u + 29u;
            else if (is(@"blendBits")) expected[guard+i] = (x<<5) ^ (x>>3) ^ i;
            else if (is(@"selectRange")) expected[guard+i] = x < 512u ? 511u-x : (x^511u);
            else return false;
        }
    }
    const NSUInteger bytes = size * sizeof(uint32_t);
    auto src = [device newBufferWithBytes:input.data() length:bytes options:MTLResourceStorageModeShared];
    auto dst = [device newBufferWithBytes:output.data() length:bytes options:MTLResourceStorageModeShared];
    if (!src || !dst) return false;
    auto cmd = [queue commandBuffer];
    auto encoder = [cmd computeCommandEncoder];
    if (!encoder) return false;
    [encoder setComputePipelineState:pipeline];
    [encoder setBuffer:src offset:guard*sizeof(uint32_t) atIndex:0];
    [encoder setBuffer:dst offset:guard*sizeof(uint32_t) atIndex:1];
    [encoder dispatchThreadgroups:MTLSizeMake(threads/64,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
    [encoder endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    const bool ok = cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence &&
        !std::memcmp(src.contents, input.data(), bytes) && !std::memcmp(dst.contents, expected.data(), bytes);
    std::printf("xMetal chip=%#x fn=%s constant=%u fence=%llu status=%lu error=%ld verified=%d\n",
        device.chipID, name.UTF8String, increment, cmd.submittedFence, (unsigned long)cmd.status,
        (long)cmd.error.code, int(ok));
    return ok;
}
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        if (argc != 4 || std::strcmp(argv[1], "--verify-arithmetic")) {
            std::fputs("usage: xMetal-compute --verify-arithmetic matrix.metallib increment13.metallib\n", stderr);
            return 2;
        }
        NSError *error = nil;
        xMetalDevice *device = [xMetalDevice openWithError:&error];
        if (!device || device.chipID != 0x44050a31) {
            std::fprintf(stderr, "xMetal GPU open failed, code %ld\n", (long)error.code);
            return 1;
        }
        xMetalLibrary *matrix = load(device, argv[2]), *variant = load(device, argv[3]);
        if (!matrix || !variant) return 1;
        xMetalCommandQueue *queue = [device newCommandQueue];
        if (!verify(queue, matrix, @"increment", 7) || !verify(queue, variant, @"increment", 13)) return 1;
        for (NSString *name in @[@"affine", @"blendBits", @"selectRange", @"scaleBias", @"swizzle", @"reduce"]) {
            if (!verify(queue, matrix, name, 0)) return 1;
        }
        return 0;
    }
}
