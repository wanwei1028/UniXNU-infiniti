// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import "xMetal.h"
#include <cstdio>
#include <cstring>
#include <time.h>

using Wave1Trace = void (^)(xMetalDevice *, const char *, const char *, const char *, uint64_t);
int runWave1(int, const char *const *, FILE *, Wave1Trace = nullptr);

static inline int fifoBatch(xMetalDevice *d, FILE *csv, Wave1Trace trace)
{
    auto q = [d newCommandQueueWithMaxCommandBufferCount:3];
    constexpr size_t bytes = 16384;
    xMetalBuffer *src[3]{}, *dst[3]{};
    xMetalCommandBuffer *cmd[3]{};
    auto pattern = [](unsigned i, size_t j) { return uint8_t(j * 47 + i * 67 + (j >> 8)); };
    for (unsigned i = 0; i < 3; ++i) {
        src[i] = [d newBufferWithLength:bytes options:MTLResourceStorageModeShared];
        dst[i] = [d newBufferWithLength:bytes options:MTLResourceStorageModeShared];
        cmd[i] = [q commandBuffer];
        auto enc = [cmd[i] blitCommandEncoder];
        if (!enc || !src[i].contents || !dst[i].contents) {
            std::fprintf(stderr, "FIFO allocation failed at %u\n", i);
            return 7;
        }
        auto input = static_cast<uint8_t *>(src[i].contents);
        for (size_t j = 0; j < bytes; ++j) input[j] = pattern(i, j);
        std::memset(dst[i].contents, 0, bytes);
        [enc copyFromBuffer:src[i] sourceOffset:0 toBuffer:dst[i] destinationOffset:0 size:bytes];
        [enc endEncoding];
    }
    std::fputs("copy,fence,status,error,matched_bytes,commit_ns,elapsed_ns\n", csv);
    if (trace) trace(d, "fifo", "copy", "allocated", 0);
    uint64_t begin[3], submitted[3];
    for (unsigned i = 0; i < 3; ++i) {
        begin[i] = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
        [cmd[i] commit];
        submitted[i] = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    }
    if (trace) trace(d, "fifo", "copy", "queued", 0);
    constexpr const char *stages[] = {"retired0", "retired1", "retired2"};
    int result = 0;
    for (unsigned i = 0; i < 3; ++i) {
        auto c = cmd[i];
        [c waitUntilCompleted];
        auto retired = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
        auto fence = c.submittedFence;
        if (trace) trace(d, "fifo", "copy", stages[i], fence);
        bool ok = fence && !c.error && c.status == MTLCommandBufferStatusCompleted;
        for (unsigned j = 0; j < i; ++j) ok &= fence != cmd[j].submittedFence;
        size_t matched = 0;
        if (ok) {
            auto input = static_cast<const uint8_t *>(src[i].contents);
            auto output = static_cast<const uint8_t *>(dst[i].contents);
            for (size_t j = 0; j < bytes; ++j)
                matched += input[j] == pattern(i, j) && output[j] == input[j];
        }
        std::fprintf(csv, "%u,%llu,%lu,%ld,%zu,%llu,%llu\n", i, fence, (unsigned long)c.status,
                     (long)c.error.code, matched, submitted[i] - begin[i], retired - begin[i]);
        std::fflush(csv);
        if (!ok || matched != bytes) {
            std::fprintf(stderr, "Copy %u failed: %s\n", i, c.error.description.UTF8String ?: "fence or contents");
            result = 8;
        }
        std::printf("%s copy %u fence %llu status %lu matched %zu/%zu\n",
                    ok && matched == bytes ? "PASS" : "FAIL", i, fence, (unsigned long)c.status, matched, bytes);
    }
    return result;
}

static inline int fifo(FILE *csv, Wave1Trace trace = nullptr)
{
    NSError *error = nil;
    auto d = [xMetalDevice openWithError:&error];
    if (error || d.chipID != 0x44050a31 || !d.registryID) {
        std::fprintf(stderr, "Device open failed: %s\n", error.description.UTF8String ?: "wrong device");
        return 3;
    }
    if (trace) trace(d, "fifo", "copy", "begin", 0);
    int status;
    @autoreleasepool {
        status = fifoBatch(d, csv, trace);
        if (trace) trace(d, "fifo", "copy", status ? "failed" : "checked", 0);
    }
    if (trace) trace(d, "fifo", "copy", "released", 0);
    return status;
}
