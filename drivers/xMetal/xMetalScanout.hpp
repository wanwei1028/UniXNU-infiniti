// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import <Metal/Metal.h>
#include <mach/mach.h>
#include <IOKit/IOReturn.h>
#include <stddef.h>
#include <stdint.h>
#include "NativeDescriptorStats.hpp"
#include <array>

namespace xmetal {
void applyProcessWorkarounds();
void startNativeScanoutIfEnabled(id<MTLDevice> device, mach_port_t acceleratorPort);

namespace scanout {
enum class PresentResult : int {
    Ok = 0,
    BadFrame,
    BadScanout,
    NoResource,
    GpuFailed,
    StaleOffer,
};

// GOP owns the descriptor and its mapping. A VM page tail outside either
// grant never belongs to the BO. The logical texture still has full rows.
struct ImportSpan {
    size_t visible = 0, logical = 0, authorized = 0, mapped = 0, imported = 0;
    const char *requested = "-";
    const char *granted = "-";
};
bool planImport(ImportSpan &, const void *base, uint32_t width, uint32_t height,
                size_t stride, size_t pixelBytes, size_t authorized, size_t mapped, size_t vmPage);

// Total retries per worker, including failures after a successful open.
// An idle WAIT_SWAP timeout does not end a connection.
struct ReconnectPolicy {
    unsigned attempts = 0;
    uint32_t delayUs(bool quarantined)
    {
        if (quarantined || attempts >= 5) return 0;
        return 50000u << attempts++;
    }
};

// Split only the part of each phase inside waitUntilCompleted. The worker
// may have started before commit returned. Values are elapsed CPU time.
struct WaitParts {
    static constexpr unsigned count = 8;
    std::array<uint32_t,count> us{};
    bool valid = false;
    // Optional subdivision of us[6], the CPU interval from waitFence return
    // to the retirement receipt. A missing timestamp leaves the old split intact.
    bool retirementValid = false;
    uint32_t relockUs = 0;
    // With the concurrent transport, split the remainder into status,
    // stage (including FIFO removal), sync and release (including bookkeeping).
    static constexpr unsigned cleanupCount = 4;
    bool cleanupValid = false;
    std::array<uint32_t,cleanupCount> cleanupUs{};
    void split(uint64_t committing, uint64_t waiting, uint64_t finished,
               const std::array<uint64_t,count-1> &marks, uint64_t reacquired = 0,
               const std::array<uint64_t,cleanupCount-1> &cleanup = {}) noexcept;
};

struct Diagnostics {
    ImportSpan source{}, target{};
    uint64_t generation = 0, sequence = 0, fence = 0;
    const char *stage = nullptr;
    IOReturn status = kIOReturnSuccess;
    bool quarantined = false;
    const char *path = "-";
    uint64_t commitNs = 0, waitNs = 0;
    WaitParts parts{};
    driver::NativeDescriptorStats descriptors{};
};

// One GOP worker, successful presentations only. Times are host durations.
// A wait includes scheduling and retirement of earlier work on the same VM.
struct TimingWindow {
    static constexpr unsigned samples = 120;
    struct Stage {
        uint32_t mean, p50, p90, p95, p99, peak;
    };
    struct Report {
        const char *path;
        Stage client, commit, wait, other;
        unsigned measured = 0;
        struct Pair { uint32_t mean, p95; };
        std::array<Pair,WaitParts::count> parts{};
        unsigned retirementMeasured = 0;
        Pair relock{}, cleanup{};
        unsigned cleanupMeasured = 0;
        std::array<Pair,WaitParts::cleanupCount> detail{};
    };
    bool record(const Diagnostics &, uint64_t elapsedNs, Report &) noexcept;
private:
    struct Frame { uint32_t client, commit, wait; };
    Frame frames[samples]{};
    uint32_t phases[WaitParts::count][samples]{};
    uint32_t relock[samples]{}, cleanup[samples]{};
    uint32_t detail[WaitParts::cleanupCount][samples]{};
    unsigned cleanupMeasured = 0;
    unsigned retirementMeasured = 0;
    unsigned measured = 0;
    unsigned used = 0;
    const char *path = nullptr;
};

struct ScanoutSurface {
    void *base;
    size_t bytes;
    size_t stride;
    uint32_t width;
    uint32_t height;
    // Wire clients always set both. In-process reference clients pass a
    // single allocation and have no connection or sequence numbers.
    size_t mappedBytes = 0;
    uint64_t generation = 0;
};

struct FrameOffer {
    const void *base;
    size_t bytes;
    size_t stride;
    uint32_t width;
    uint32_t height;
    uint32_t mapping;
    uint32_t format;
    uint64_t generation = 0, sequence = 0;
};

#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
// Driver-private entries. The presenter never publishes these wrappers.
id<MTLComputePipelineState> encodedPipeline(id<MTLFunction>);
id<MTLComputePipelineState> stridedPipeline(id<MTLFunction>);
IOReturn importGOP(id<MTLDevice>, void *base, ImportSpan &, bool target,
                   id<MTLBuffer> __strong &out, bool &borrowed, const char *&stage);
id<MTLTexture> sourceTexture(id<MTLDevice>, id<MTLBuffer>, MTLPixelFormat,
                             uint32_t width, uint32_t height, size_t stride);
#endif

const void *embeddedMetallib(size_t *length);
bool bootArgPresent(const char *args, const char *key);
struct CAImageOptions {
    const char *(*name)(int);
    bool (*get)(int);
    void (*set)(int, bool);
};
const char *configureClientImages(const char *process, CAImageOptions options);
bool redirectPosterATXFormat();

class Presenter final {
public:
    Presenter(id<MTLDevice> device, const ScanoutSurface &scanout);
    ~Presenter();
    Presenter(const Presenter &) = delete;
    Presenter &operator=(const Presenter &) = delete;

    bool ready() const;
    Diagnostics diagnostics() const;
    PresentResult present(const FrameOffer &frame);
    bool hasOpaqueCompute() const;
    bool hasConvertRender() const;
    bool hasOpaqueRender() const;

private:
    struct Impl;
    Impl *impl_ = nullptr;
};
} // namespace scanout
} // namespace xmetal
