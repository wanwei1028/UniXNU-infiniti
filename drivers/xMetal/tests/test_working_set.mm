// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetal.h"
#include "../System/WorkingSet.hpp"
#include "HostChannel.hpp"
#include <array>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

namespace {
void boundaries()
{
    using namespace workingSet;
    constexpr uint64_t p = 4096;
    auto amount = [&](Snapshot snapshot) { return estimate(snapshot, 4*p, 128*p, 512*p, p); };
    CHECK(amount({8, 2, 4*p, 0}) == 28*p);
    CHECK(amount({8, 2, 4*p, 5*p+19}) == 9*p);
    CHECK(amount({8, 8, 4*p, 0}) == 4*p);
    CHECK(amount({}) == 4*p);
    CHECK(amount({1, 2, p, 9*p}) == 4*p);
    CHECK(amount({1, 0, 3*p, 0}) == 4*p);
    CHECK(amount({UINT64_MAX, 0, p, 0}) == 4*p);
    CHECK(amount({512, 0, p, 0}) == 128*p);
    CHECK(estimate({1,0,p,0}, 0, 0, 1, p) == 0);
    CHECK(estimate({1,0,p,0}, 0, p, p, 0) == 0);
    CHECK(estimate({1,0,p,0}, 0, p, p, 3) == 0);
    CHECK(estimate({1,0,p,0}, UINT64_MAX-1, UINT64_MAX, UINT64_MAX, p) == UINT64_MAX-(p-1));
    CHECK(estimate({1,0,p,0}, 4*p, UINT64_MAX, 2*p+1, p) == 2*p);
    unsigned n = 0;
    for (uint64_t physical : {32*p, 256*p, 1024*p})
    for (uint64_t aperture : {4*p, 128*p, 512*p})
    for (uint64_t held : {uint64_t(0), 2*p, 16*p})
    for (uint64_t systemPage : {p, 4*p})
    for (uint64_t dirty : {uint64_t(0), p-1, 5*p, 1024*p}) {
        uint64_t last = 0;
        for (uint64_t pages = 0; pages <= 32; ++pages) {
            if (pages * systemPage > physical) break;
            const auto free = (pages - pages/3) * systemPage;
            auto total = estimate({pages,pages/3,systemPage,dirty}, held, aperture, physical, p);
            CHECK(total >= last && !(total % p));
            CHECK(total <= aperture && total <= physical && total <= held + free);
            CHECK(!dirty || total <= held + dirty);
            last = total;
            ++n;
        }
    }
    std::printf("PASS working set estimate, %u pressure samples\n", n);
}

void live()
{
    const auto sample = workingSet::sample();
    CHECK(sample.pageBytes && !(sample.pageBytes & (sample.pageBytes - 1)));
    const auto port = mach_host_self();
    mach_port_urefs_t before = 0, after = 0;
    CHECK(mach_port_get_refs(mach_task_self(),port,MACH_PORT_RIGHT_SEND,&before) == KERN_SUCCESS);
    for (unsigned i = 0; i < 128; ++i) CHECK(workingSet::sample().pageBytes);
    CHECK(mach_port_get_refs(mach_task_self(),port,MACH_PORT_RIGHT_SEND,&after) == KERN_SUCCESS);
    CHECK(before == after && mach_port_deallocate(mach_task_self(),port) == KERN_SUCCESS);

    Events events;
    @autoreleasepool {
        auto channel = std::make_unique<HostChannel>(events);
        const uint64_t aperture = channel->device.va_size;
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel), session));
        auto device = [[xMetalDevice alloc] initWithSession:session];
        CHECK(device && device.recommendedMaxWorkingSetSize <= aperture);
        __attribute__((objc_precise_lifetime)) xMetalBuffer *buffer = [device newBufferWithLength:5121 options:0];
        CHECK(buffer && device.currentAllocatedSize == buffer.allocatedSize && events.allocations == 1);
        dispatch_apply(128, dispatch_get_global_queue(QOS_CLASS_DEFAULT,0), ^(size_t) {
            @autoreleasepool {
                auto size = device.recommendedMaxWorkingSetSize;
                CHECK(size <= aperture && size >= buffer.allocatedSize && !(size % 4096));
            }
        });
        CHECK(device.currentAllocatedSize == buffer.allocatedSize && !events.submissions);
    }
    CHECK(events.frees == 1 && events.closes == 1);
    std::puts("PASS VM snapshot, 128 balanced host rights, 128 concurrent xMetal queries");
}
}
int main()
{
    @autoreleasepool {
        boundaries();
        live();
    }
    return 0;
}
