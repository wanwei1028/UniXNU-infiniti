// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "InfinitiGpuLoad.h"

// The ring producer publishes only an activity count. The single GMU worker
// owns the HFI queues and samples clocks, without holding the submit lock.
namespace infiniti_gpu_load {
struct Observation {
    infiniti_gpu_busy::Sample gpu;
    uint64_t earliestUs, latestUs;
};

inline infiniti_gpu_busy::Interval interval(const Observation &a, const Observation &b)
{
    using namespace infiniti_gpu_busy;
    auto sample = measure(a.gpu, b.gpu);
    if (sample.status != Status::Ok) return sample;
    if (a.earliestUs > a.latestUs || b.earliestUs > b.latestUs ||
        b.earliestUs <= a.latestUs) return {};
    // Independently bound the GMU AO delta by the system clock. The
    // microsecond conversion floors both readings. Reject clock stops,
    // stale reads, and unobservable wraps rather than counting them as idle.
    const uint64_t minUs = b.earliestUs - a.latestUs - 1;
    const uint64_t maxUs = b.latestUs - a.earliestUs + 1;
    if (maxUs >= 224000000 || minUs * 192 > uint64_t(sample.elapsedMax) * 10 ||
        maxUs * 192 < uint64_t(sample.elapsedMin) * 10) return {};
    return sample;
}

enum class Result : uint8_t { Failed, Waiting, Sampling, Idle };
class Controller {
    sm8850gpu::dcvs::Channel channel_{};
    State demand_{};
    uint64_t lastTickUs_ = 0;
    uint32_t lastActivity_ = 0;
    uint32_t lastTouch_ = 0;
    uint32_t lastDisplayWait_ = 0;
    bool parked_ = false, started_ = false;
    Observation previous_{};
    bool observed_ = false;

public:
    // Single worker, reset on the existing report cadence. Exclude votes
    // still awaiting an ACK and decisions that attempted a transition.
    uint32_t highHolds[unsigned(Hold::Count)]{};
    unsigned displayFloor=0;
    uint32_t displayAssists=0;
    uint32_t knownWindows = 0, uncertainWindows = 0, missedFences = 0, idleTransitions = 0;
    uint64_t activeTicks = 0, elapsedTicks = 0, votes[peak + 1]{};
    uint32_t maxLoad = 0, cancelledDecreases = 0;
    uint64_t acknowledgedUps = 0, lastIdleUs = 0;
    uint32_t lastResponseUs = 0, maxResponseUs = 0;
    const sm8850gpu::dcvs::Channel &channel() const { return channel_; }

    template<class Io>
    bool start(Io &io, uint32_t sequence, Vote boot, uint64_t nowUs, uint32_t activity = 0,
               uint32_t touch = 0, uint32_t displayWait = 0) {
        if (started_ || !valid(boot) || !channel_.adopt(io, sequence, boot)) return false;
        previous_ = io.observe();
        observed_ = previous_.gpu.valid;
        lastTickUs_ = nowUs;
        lastActivity_ = activity;
        lastTouch_ = touch;
        lastDisplayWait_ = displayWait;
        demand_.lastWork = nowUs;
        demand_.initialized = true;
        started_ = true;
        return true;
    }

    template<class Io>
    Result run(Io &io, uint64_t nowUs, unsigned ceiling, uint32_t activity, uint32_t touch = 0,
               uint32_t displayWait = 0) {
        using namespace infiniti_gpu_busy;
        if (!started_ || !ceiling || ceiling > peak || nowUs < lastTickUs_) return Result::Failed;
        const bool wasPending = channel_.pending();
        const auto previousPerf = channel_.lastAccepted().perf;
        if (!channel_.drain(io, nowUs)) return Result::Failed;
        if (channel_.pending()) return Result::Waiting;
        if (wasPending) {
            if (channel_.lastAccepted().perf > previousPerf) ++acknowledgedUps;
            lastResponseUs = uint32_t(nowUs - channel_.issued());
            if (lastResponseUs > maxResponseUs) maxResponseUs = lastResponseUs;
            // Begin the first full interval at acknowledgement. An earlier
            // sample would include work at the old operating point.
            previous_ = io.observe();
            observed_ = previous_.gpu.valid;
            lastTickUs_ = nowUs;
        }
        const auto current = channel_.lastAccepted();
        const bool changed = activity != lastActivity_;
        const bool touchChanged = touch != lastTouch_;
        const bool displayWaitChanged = displayWait != lastDisplayWait_;
        if (parked_ && !changed && !touchChanged && !displayWaitChanged && current.perf == 1) return Result::Idle;
        const bool wake = parked_ && (changed || touchChanged || displayWaitChanged);
        const unsigned touchTarget = touchFloor < ceiling ? touchFloor : ceiling;
        const bool urgentTouch = touchChanged && current.perf < touchTarget;
        const bool early = !wake && !urgentTouch &&
            nowUs - lastTickUs_ < sampleUs && current.perf <= ceiling;
        if (early && (changed || touchChanged || displayWaitChanged ||
                      nowUs - demand_.lastWork < idleUs || lastTickUs_ - demand_.lastWork >= idleUs))
            return Result::Sampling;
        const auto point = io.observe();
        const auto load = observed_ && !wake && !urgentTouch
            ? interval(previous_, point) : Interval{};
        // A shortened final window may confirm quiet, never estimate demand.
        if (early && (load.status != Status::Ok || load.busyTicks)) return Result::Sampling;
        lastActivity_ = activity;
        lastTouch_ = touch;
        lastDisplayWait_ = displayWait;
        if (load.status == Status::Ok) {
            ++knownWindows;
            activeTicks += load.busyTicks;
            elapsedTicks += load.elapsedMax;
            if (load.maxBasisPoints > maxLoad) maxLoad = load.maxBasisPoints;
        } else if (observed_ && !wake && !urgentTouch) ++uncertainWindows;
        previous_ = point;
        observed_ = point.gpu.valid;
        bool queued = false;
        const bool known = io.fences(queued);
        if (!known) ++missedFences;
        unsigned next = demand_.choose(nowUs, current, ceiling, load, changed, known, queued,
                                             touchChanged, displayWaitChanged);
        if (!next || !io.online()) return Result::Failed;
        const bool idle = demand_.resting;
        if (displayFloor && displayFloor<=14 && known && !idle && !wake &&
            load.status==Status::Ok && (changed || queued || load.busyTicks)) {
            const unsigned floor=displayFloor<ceiling ? displayFloor : ceiling;
            if (next<floor) {
                next=floor;
                demand_.hold=Hold::Display;
                demand_.low=0;
                demand_.lowStreak=0;
                demand_.canConfirmQuiet=false;
                if (next>current.perf) demand_.noteUp(nowUs);
                ++displayAssists;
            }
        }
        if (current.perf >= cliff2Ceiling && next == current.perf)
            ++highHolds[unsigned(demand_.hold)];
        // If a ceiling already put us at the floor there will be no
        // request() to perform the final ring and submission check.
        if (idle && next == current.perf && !io.permitDecrease()) {
            demand_.lastWork = lastTickUs_ = nowUs;
            demand_.resting = false;
            parked_ = false;
            return Result::Sampling;
        }
        lastTickUs_ = nowUs;
        if (next != current.perf) {
            // Don't reuse a burst history after a raced decrease or a vote.
            demand_.bursts = {};
            if (!channel_.request(io, at(next), nowUs, ceiling)) {
                if (!channel_.ready() || channel_.pending()) return Result::Failed;
                parked_ = false;
                demand_.lastWork = nowUs;
                demand_.low = 0;
                demand_.lowStreak = 0;
                demand_.canConfirmQuiet = false;
                ++cancelledDecreases;
                return Result::Sampling;
            }
            ++votes[next];
            // A window straddling an ACK has unknown time at either level.
            observed_ = false;
        }
        if (idle && !parked_) {
            ++idleTransitions;
            lastIdleUs = nowUs - demand_.lastWork;
        }
        parked_ = idle;
        if (channel_.pending()) return Result::Waiting;
        return idle ? Result::Idle : Result::Sampling;
    }

    template<class Io>
    bool monitor(Io &io) { return channel_.receiveAfterFailure(io); }

    uint32_t delay(uint64_t nowUs) const {
        if (channel_.pending()) {
            const uint64_t elapsed = nowUs - channel_.issued();
            const uint64_t timeout = sm8850gpu::dcvs::Channel::timeoutUs;
            // IRQ normally completes the vote. Bound recovery after a missed IRQ.
            if (elapsed >= timeout) return 1;
            if (elapsed < sampleUs) return sampleUs - uint32_t(elapsed);
            const auto remaining = timeout - elapsed;
            return remaining < sampleUs ? uint32_t(remaining) : sampleUs;
        }
        const uint64_t elapsed = nowUs - lastTickUs_;
        if (elapsed >= sampleUs) return 1;
        const auto next = sampleUs - uint32_t(elapsed);
        const auto quiet = nowUs - demand_.lastWork;
        return quiet < idleUs && idleUs - quiet < next ? uint32_t(idleUs - quiet) : next;
    }
};
} // namespace infiniti_gpu_load
