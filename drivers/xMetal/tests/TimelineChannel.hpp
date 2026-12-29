// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "HostChannel.hpp"
#include <chrono>
#include <condition_variable>
#include <deque>
#include <functional>

namespace xmetal::driver::test {
// HostChannel checks the actual IOKit structs, VA ranges and copy packets.
// Only the retirement model changes: the KMD can accept up to three jobs
// while another thread sleeps in WaitFence on this same connection.
struct TimelineChannel final : Channel {
    struct Job {
        uint64_t fence;
        NativeAdrenoAbiSubmit ibs;
    };
    enum Fault { None, Timeout, Faulted, Suspended, Transport };
    std::mutex mutex;
    std::condition_variable progress;
    std::function<void(HostChannel &,const NativeAdrenoAbiSubmitBuffer &)> inspect;
    std::function<void()> onSubmit;
private:
    IOReturn rejectNext = kIOReturnSuccess;
    uint64_t rejectedFence = 0;
public:
    void rejectSubmission(IOReturn error, uint64_t fence = 0)
    {
        std::lock_guard<std::mutex> guard(mutex);
        CHECK(error && !rejectNext);
        rejectNext = error;
        rejectedFence = fence;
    }
    Events events;
    HostChannel host{events};
    std::deque<Job> jobs;
    std::vector<uint64_t> sequence;
    Fault fault = None;
    unsigned credits = 0, highWater = 0;
    bool waiting = false;
    explicit TimelineChannel(Fault f = None) : fault(f) { host.allowBatch = true; }
    bool concurrentWait() const override { return true; }
    IOReturn map(uint32_t token, void **p, uint64_t *len) override
    {
        std::lock_guard<std::mutex> guard(mutex);
        return host.map(token, p, len);
    }
    IOReturn unmap(uint32_t token, void *p) override
    {
        std::lock_guard<std::mutex> guard(mutex);
        return host.unmap(token, p);
    }
    IOReturn close() override
    {
        std::lock_guard<std::mutex> guard(mutex);
        CHECK(!waiting);
        return host.close();
    }
    Events snapshot()
    {
        std::lock_guard<std::mutex> guard(mutex);
        return events;
    }
    void await(unsigned submitted, unsigned waits)
    {
        std::unique_lock<std::mutex> guard(mutex);
        CHECK(progress.wait_for(guard, std::chrono::seconds(5), [&] {
            return events.submissions >= submitted && events.waits >= waits;
        }));
    }
    void allow(unsigned count)
    {
        std::lock_guard<std::mutex> guard(mutex);
        credits += count;
        progress.notify_all();
    }
    IOReturn call(uint32_t method, const void *input, size_t n, void *output, size_t m) override
    {
        std::unique_lock<std::mutex> guard(mutex);
        if (method == NativeAdrenoMethodSubmit && rejectNext) {
            CHECK(output && m == sizeof(NativeAdrenoAbiSubmitReply));
            static_cast<NativeAdrenoAbiSubmitReply *>(output)->fence = rejectedFence;
            return std::exchange(rejectNext,kIOReturnSuccess);
        }
        if (method == NativeAdrenoMethodWaitFence) {
            CHECK(input && n == sizeof(NativeAdrenoAbiWaitFence) && !output && !m);
            const auto &wait = *static_cast<const NativeAdrenoAbiWaitFence *>(input);
            CHECK(!waiting && !jobs.empty() && jobs.front().fence == wait.fence);
            CHECK(wait.timeout_ns >= 1000 && wait.timeout_ns <= UINT64_C(1000000000));
            waiting = true;
            ++events.waits;
            progress.notify_all();
            CHECK(progress.wait_for(guard, std::chrono::seconds(5), [&] { return credits; }));
            --credits;
            waiting = false;
            if (fault == Timeout) return kIOReturnTimeout;
            if (fault == Transport) return kIOReturnIOError;
            if (fault == Faulted) ++host.faults;
            if (fault == Suspended) ++host.suspends;
            const auto &batch = jobs.front().ibs;
            for (unsigned i = 0; i < batch.buffer_count; ++i) {
                if (inspect) inspect(host,batch.buffers[i]);
                else host.replay(batch.buffers[i]);
            }
            jobs.pop_front();
            return kIOReturnSuccess;
        }
        if (method == NativeAdrenoMethodCloseQueue) CHECK(jobs.empty());
        if (method == NativeAdrenoMethodBoFree) {
            auto handle = static_cast<const NativeAdrenoAbiBoFree *>(input)->handle;
            for (const auto &job : jobs)
                for (unsigned i = 0; i < job.ibs.buffer_count; ++i)
                    CHECK(job.ibs.buffers[i].handle != handle);
        }
        auto result = host.call(method, input, n, output, m);
        if (method == NativeAdrenoMethodSubmit && !result) {
            if (onSubmit) onSubmit();
            CHECK(host.busy && jobs.size() < 3);
            host.busy = false;
            auto &fence = static_cast<NativeAdrenoAbiSubmitReply *>(output)->fence;
            if (events.submissions <= sequence.size()) fence = sequence[events.submissions - 1];
            jobs.push_back({fence, host.batch});
            highWater = std::max(highWater, unsigned(jobs.size()));
            progress.notify_all();
        }
        return result;
    }
};

} // namespace xmetal::driver::test
