// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "SystemProbe.hpp"
#import <objc/runtime.h>
#include <array>
#include <time.h>

NSDictionary *systemprobe::runtimeMSL(id<MTLDevice> device)
{
    NSMutableDictionary *result = [@{@"stage": @"compile", @"verified": @NO} mutableCopy];
    auto failed = [&](NSError *error) {
        if (error) {
            result[@"errorDomain"] = error.domain;
            result[@"errorCode"] = @(error.code);
        }
        return result;
    };
    NSString *source = @(XMETAL_PROBE_MSL);
    NSError *error = nil;
    auto start = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    auto lib = [device newLibraryWithSource:source options:nil error:&error];
    result[@"compileNs"] = @(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - start);
    if (!lib || lib.device != device) return failed(error);
    result[@"libraryClass"] = NSStringFromClass(object_getClass(lib));
    result[@"stage"] = @"function";
    auto fn = [lib newFunctionWithName:@"increment"];
    if (!fn || fn.device != device || fn.functionType != MTLFunctionTypeKernel) return result;
    result[@"functionClass"] = NSStringFromClass(object_getClass(fn));
    result[@"stage"] = @"pipeline";
    error = nil;
    start = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    auto pipeline = [device newComputePipelineStateWithFunction:fn error:&error];
    result[@"pipelineNs"] = @(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - start);
    if (!pipeline || pipeline.device != device || pipeline.maxTotalThreadsPerThreadgroup < 64) return failed(error);
    result[@"pipelineClass"] = NSStringFromClass(object_getClass(pipeline));
    result[@"stage"] = @"buffers";
    constexpr unsigned count = 256, guard = 64;
    std::array<uint32_t,count + 2*guard> input, expected;
    input.fill(0x69696969);
    expected.fill(0xead5f731);
    for (unsigned i = 0; i < count; ++i) input[i+guard] = 0xfffffff0u + i*0x1000ffu;
    auto src = [device newBufferWithBytes:input.data() length:sizeof(input) options:MTLResourceStorageModeShared];
    auto dst = [device newBufferWithBytes:expected.data() length:sizeof(expected) options:MTLResourceStorageModeShared];
    if (!src || !dst || src.device != device || dst.device != device || src.length != sizeof(input) ||
        dst.length != sizeof(expected) || !src.contents || !dst.contents || src.contents == dst.contents) return result;
    result[@"stage"] = @"dispatch";
    auto command = [[device newCommandQueue] commandBuffer];
    auto encoder = [command computeCommandEncoder];
    if (!encoder) return result;
    [encoder setComputePipelineState:pipeline];
    [encoder setBuffer:src offset:guard*sizeof(uint32_t) atIndex:0];
    [encoder setBuffer:dst offset:guard*sizeof(uint32_t) atIndex:1];
    [encoder dispatchThreadgroups:MTLSizeMake(count/64,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
    [encoder endEncoding];
    result[@"stage"] = @"completion";
    if (!finish(command, result)) return result;
    const auto *actual = static_cast<const uint32_t *>(dst.contents);
    const auto *original = static_cast<const uint32_t *>(src.contents);
    unsigned errors = 0, changed = 0, guards = 0;
    for (unsigned i = 0; i < input.size(); ++i) {
        changed += original[i] != input[i];
        if (i < guard || i >= guard+count) guards += actual[i] != expected[i];
        else errors += actual[i] != input[i]+7u;
    }
    bool ok = !errors && !changed && !guards;
    [result addEntriesFromDictionary:@{@"checkedValues": @(count), @"mismatchedValues": @(errors),
        @"changedSource": @(changed), @"guardChanges": @(guards), @"verified": @(ok),
        @"stage": ok ? @"verified" : @"readback"}];
    return result;
}
