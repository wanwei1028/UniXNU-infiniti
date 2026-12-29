// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "HostWorker.h"
#include "InfinitiFrameTimeline.h"
#include "InfinitiGpuRuntime.h"
#include "NativeAdrenoSubmit.h"
extern "C" {
unsigned int memorystatus_level = 100;
bool native_infiniti_display_is_sleeping() { return false; }
bool native_infiniti_gpu_runtime_ready() { return true; }
int kernel_thread_start_priority(thread_continue_t, void *, integer_t, thread_t *) { std::abort(); }
}
bool infinitiGpuReadProgress(bool, uint32_t *) { return false; }
bool infinitiGpuReadStall(uint32_t *) { return false; }
bool infinitiGpuFaulted() { return false; }
void infinitiGpuRecordJob(uint32_t, int32_t, uint32_t, uint64_t, uint32_t, uint32_t, uint32_t, uint64_t,
                          uint32_t, const NativeAdrenoSubmitBuffer *, uint32_t) {}
bool infinitiTimelineEnabled() { return true; }
infiniti_frame::Journal<infiniti_frame::Job,256> observedJobs{};
infiniti_frame::Writers observedWriters{};
void infinitiTimelineWriters(uint32_t epoch, uint32_t fence, const NativeAdrenoWriteTarget *targets,
                             unsigned count, bool complete)
{
    observedWriters.note(epoch, fence, targets, count, complete);
}
void infinitiTimelineJob(const infiniti_frame::Job &job) { observedJobs.push(job); }
static void checkSurfaceOverlap()
{
    const uint64_t pages[]{0x10000,0x14000,0x17000};
    const NativeAdrenoWriteTarget surface{pages[0],pages[1],pages[2],8*4096};
    for (uint64_t page : pages) for (unsigned i=0; i<3; ++i) {
        infiniti_frame::Writers history{};
        NativeAdrenoWriteTarget other{0x20000,0x24000,0x27000,8*4096};
        auto producer = [&] { return history.lookup(pages[0],pages[1],pages[2],1,14); };
        history.note(1,12,&surface,1,true);
        history.note(1,13,&other,1,true);
        if (producer()!=12) std::abort();
        uint64_t *sample[]{&other.first_pa,&other.mid_pa,&other.last_pa};
        *sample[i]=page;
        history.note(1,14,&other,1,true);
        if (producer()) std::abort();
    }
}
void validateTimeline() {
    checkSurfaceOverlap();
    observedJobs.drain([](unsigned n, const infiniti_frame::Job &job) {
        if (job.fence != n + 1 || job.queue != 73 || job.retire <= job.submit || job.stamped != 31 ||
            job.end - job.start != 19200 || job.replays || job.age > 2) std::abort();
    });
    if (observedJobs.printed != 256) std::abort();
    NativeAdrenoWriteTarget w{1,2,3,4096};
    auto &a = observedWriters;
    a.note(5,20,&w,1,true);
    if (a.lookup(1,2,3,5,21) != 20 || a.lookup(1,2,3,4,21) || a.lookup(1,2,3,5,19) ||
        a.lookup(1,2,3,5,276) || a.lookup(1,2,4,5,21)) std::abort();
    w.last_pa=4;
    a.note(5,21,&w,1,true);
    if (a.lookup(1,2,3,5,21)) std::abort();
    a.note(5,22,&w,0,false);
    if (a.lookup(1,2,4,5,22)) std::abort();
}
