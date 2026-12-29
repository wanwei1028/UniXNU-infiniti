// SPDX-License-Identifier: BSD-2-Clause-Patent
#define INFINITI_GPU_TIMELINE 1
#include "../../../scripts/test-infiniti-gpu-worker.cpp"
#import "../xMetal.h"
#include "TimelineChannel.hpp"

using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (ClockTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

namespace {
TimelineChannel *ring;
bool progress(uint32_t *issued, uint32_t *retired)
{
    std::lock_guard<std::mutex> guard(ring->mutex);
    *issued = ring->events.submissions;
    *retired = *issued - ring->jobs.size();
    ringBusy = !ring->jobs.empty();
    return true;
}
void accept(Vote target)
{
    const auto &channel = worker.controller.channel();
    const unsigned cmd = 1024 + q[16];
    CHECK(channel.pending() && channel.requested() == target && !(channel.lastAccepted() == target));
    CHECK(q[cmd+1] == 1 && q[cmd+2] == target.perf && q[cmd+3] == target.bw);
    ticks += 576;
    ack(true);
    fire();
    CHECK(!channel.pending() && channel.lastAccepted() == target &&
          worker.controller.lastResponseUs == 30 && channel.sends == channel.acknowledgements);
}

void fifo()
{
    auto link = std::make_unique<TimelineChannel>();
    ring = link.get();
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(link),session) && session->concurrentWait());
    auto device = [[xMetalDevice alloc] initWithSession:session];
    auto queue = [device newCommandQueueWithMaxCommandBufferCount:3];
    const auto &channel = worker.controller.channel();
    beforeIdle();
    fenceProgress = progress;
    fire();
    accept(at(1));
    CHECK(!event.pending && !worker.awake);
    ring->onSubmit = infiniti_gpu_work_submitted;

    xMetalBuffer *src[3], *dst[3];
    xMetalCommandBuffer *commands[3];
    constexpr unsigned bytes = 128;
    for (unsigned i=0; i<3; ++i) {
        src[i] = [device newBufferWithLength:bytes options:0];
        dst[i] = [device newBufferWithLength:bytes options:0];
        CHECK(src[i] && dst[i]);
        std::memset(src[i].contents,0x41+i,bytes);
        std::memset(dst[i].contents,0,bytes);
        auto cmd = commands[i] = [queue commandBuffer];
        auto blit = [cmd blitCommandEncoder];
        [blit copyFromBuffer:src[i] sourceOffset:0 toBuffer:dst[i] destinationOffset:0 size:bytes];
        [blit endEncoding];
        [cmd commit];
    }
    ring->await(3,1);
    [commands[2] waitUntilScheduled];
    CHECK(worker.activity == 3 && event.pending && !event.deadline && channel.sends == 2);
    fire();
    accept(at(initial));
    fire(true);
    accept(at(cliff2Ceiling));
    fire(true);
    CHECK(!channel.pending() && channel.lastAccepted() == at(cliff2Ceiling));
    fire(true);
    accept(at(peak));
    CHECK(worker.controller.acknowledgedUps == 3 && worker.controller.maxLoad == 10000);
    for (unsigned i=0; i<3; ++i) {
        uint32_t issued,retired;
        CHECK(progress(&issued,&retired) && issued == 3 && retired == i);
        for (unsigned n=0; n<=idleUs/sampleUs; ++n) fire();
        CHECK(worker.awake && event.pending && !channel.pending() && channel.lastAccepted()==at(peak));
        CHECK(!*static_cast<uint8_t *>(dst[i].contents));
        ring->allow(1);
        [commands[i] waitUntilCompleted];
        CHECK(commands[i].status == MTLCommandBufferStatusCompleted && !commands[i].error);
        CHECK(commands[i].submittedFence == i+1 && !std::memcmp(src[i].contents,dst[i].contents,bytes));
    }
    uint32_t issued,retired;
    CHECK(progress(&issued,&retired) && issued == 3 && issued == retired && !ringBusy);
    const auto released = ticks;
    fire();
    CHECK(!channel.pending() && worker.awake && channel.sends == 5);
    fire();
    accept(at(activeFloor));
    for (unsigned i=3; i<idleUs/sampleUs; ++i) {
        fire();
        CHECK(!channel.pending() && worker.awake && channel.sends == 6);
    }
    fire();
    CHECK((ticks-released)*10 == idleUs*192 && worker.controller.lastIdleUs == idleUs);
    accept(at(1));
    CHECK(!event.pending && !worker.awake && !faults && channel.sends == 7 &&
          worker.controller.idleTransitions == 2 && ring->snapshot().waits == 3);
    fenceProgress = nullptr;
    ring = nullptr;
    std::puts("PASS host FIFO fences 1/2/3, HFI ACK 1/1 -> 8/3 -> 14/7 -> 18/11 -> 5/2 -> 1/1, in flight, 96 ms quiet");
}
}

int main()
{
    @autoreleasepool { fifo(); }
}
