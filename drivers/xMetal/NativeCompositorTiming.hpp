// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <cstdint>
#include <cstddef>

namespace xmetal::driver {
// Separate selection streams for preserved cuts and successful packing.
// Called under the existing session lock, using its already sampled clock.
// The count records candidate plans, including failures or missing epochs.
struct BatchSampleBudget {
    uint64_t seen=0, last=0;
    uint64_t select(uint64_t now) {
        if (!now || seen==UINT64_MAX) return 0;
        ++seen;
        if (last && (now<last || now-last<1000000000ULL)) return 0;
        last=now;
        return seen;
    }
};
struct BatchSample {
    enum Reason : uint8_t { None, Packed, SurfaceSync, MergeDisabled, MultipleCuts,
                            WithinSegment, TooManyRoots, CutTail, OtherTails };
    uint64_t selected=0, submitted=0, accepted=0;
    uint32_t fence=0;
    uint16_t entries=0, cut=0, second=0, roots=0, parts=0;
    Reason reason=None;
    bool consumed=false;
    bool wantsSecond() const { return selected && parts>1 && !consumed; }
};

// The serial submit worker is the sole writer after queue publication.
// All times are CLOCK_UPTIME_RAW nanoseconds. Never log resource addresses.
// Only the default queue can combine submission and its wakeup. FIFO,
// event boundaries and fence dependencies are still checked in drainReady.
constexpr bool coalesceSubmitMarker(bool compositor, bool synchronous, bool customTarget,
                               bool concurrentRetire, bool callback, bool soleCommand) {
    return compositor && synchronous && !customTarget && concurrentRetire && !callback && soleCommand;
}
// Only conversions performed synchronously by the first surface upload.
// Zero time with zero conversions is meaningful for unchanged IOSurface seeds.
struct VideoUploadTiming {
    uint64_t elapsed=0, pixels=0;
    unsigned conversions=0, parallel=0;
    void record(uint64_t ns, std::size_t width, std::size_t height, unsigned stripes) {
        elapsed+=ns;
        pixels+=uint64_t(width)*height;
        ++conversions;
        parallel+=stripes>1;
    }
};
struct CompositorTiming {
    VideoUploadTiming video{};
    uint64_t requested=0, admitted=0;
    bool inlineSubmit=false, syncSubmit=false;
    uint64_t previous=0, created=0, committed=0, dispatched=0, entered=0, locked=0;
    uint64_t blocked=0, surfaces=0, submitted=0, accepted=0;
    uint32_t fence=0, retries=0, batches=0, epoch=0;
    bool epochValid=false;
    bool published=false, counted=false;
    std::size_t recorded=0, expanded=0;
    unsigned renderGroups=0, skippedBarriers=0, emittedBarriers=0, vscGroups=0;
    BatchSample split{};
    // The first receipt remains XMHOST1's original timing. The second is
    // a separately accepted issue in the very same native batch. Do not
    // infer its sequence from the first or span an event continuation.
    bool takeSplit(bool segmented) {
        if (!split.selected || split.consumed) return false;
        split.consumed=true;
        if (segmented || retries || !valid() || !epochValid || batches!=split.parts ||
            !split.cut || split.cut>=split.entries || !split.roots || split.roots>split.entries)
            return false;
        if (split.reason==BatchSample::Packed)
            return batches==1 && !split.second && !split.submitted && !split.accepted && !split.fence;
        const uint32_t delta=split.fence-fence;
        return split.reason!=BatchSample::None && batches>1 && split.second &&
            split.cut+split.second<=split.entries && split.fence && delta && delta<=INT32_MAX &&
            accepted<=split.submitted && split.submitted<=split.accepted;
    }
    bool collecting() const { return created && !fence; }
    bool valid() const {
        return ((!requested && !admitted) || (requested && requested<=admitted && admitted<=created)) &&
            created && created<=committed && committed<=dispatched &&
            dispatched<=entered && entered<=locked && locked<=submitted &&
            submitted<=accepted && fence && batches &&
            blocked<=submitted-locked && surfaces<=submitted-locked-blocked;
    }
    // Large gaps between commands are useful even when no one command is slow.
    bool longFrame() const {
        return valid() && (accepted-(requested ? requested : created)>=20000000 ||
            (previous && submitted>previous && submitted-previous>=20000000));
    }
    bool report() const {
        return valid() && (accepted-(requested ? requested : created)>=8000000 ||
            (previous && submitted>previous && submitted-previous>=12500000));
    }
};
// A successful traced command contributes once, before the slow-receipt
// filter and its log budget. Count segmented/retried commands separately:
// their first receipt is not the cost of the entire command. All spans
// below retain their full uptime duration, even across a previous latch.
struct CompositorWindow {
    struct Phase {
        uint64_t ns=0;
        unsigned over2=0;
        void add(uint64_t duration) {
            ns+=duration;
            over2+=duration>2000000;
        }
    };
    uint64_t begin=0, end=0, recorded=0, expanded=0;
    uint64_t groups=0, skipped=0, emitted=0, vsc=0;
    unsigned accepted=0, split=0, invalid=0, large=0, over4=0, over8=0, over16=0;
    Phase record{}, queued{}, encode{}, lock{}, session{}, waiting{}, surface{}, video{}, driver{}, total{};
    // Serialized across queues. Use already sampled timestamps, never take
    // a clock sample or emit a message from inside the lock.
    bool add(CompositorTiming &c, bool segmented) {
        if (c.counted) return false;
        c.counted=true;
        if (segmented || c.batches>1 || c.retries) ++split;
        else if (!c.valid() || c.video.elapsed>c.surfaces) ++invalid;
        else {
            ++accepted;
            recorded+=c.recorded;
            expanded+=c.expanded;
            groups+=c.renderGroups;
            skipped+=c.skippedBarriers;
            emitted+=c.emittedBarriers;
            vsc+=c.vscGroups;
            large+=c.expanded>=64;
            const auto creation=c.committed-c.created;
            over4+=creation>4000000;
            over8+=creation>8333333;
            over16+=creation>16666666;
            record.add(creation);
            queued.add(c.dispatched-c.committed);
            encode.add(c.entered-c.dispatched);
            lock.add(c.locked-c.entered);
            session.add(c.submitted-c.locked);
            waiting.add(c.blocked);
            surface.add(c.surfaces);
            video.add(c.video.elapsed);
            driver.add(c.accepted-c.submitted);
            total.add(c.accepted-c.created);
        }
        if (!c.accepted) return false;
        if (!begin) begin=c.accepted;
        if (end<c.accepted) end=c.accepted;
        return end-begin>=1000000000ULL;
    }
};
// Call while holding the containing report lock. Dropped counts are monotonic
// so even a truncated log shows whether records might have been suppressed.
struct ReportBudget {
    uint64_t begin=0, sequence=0, omitted=0;
    uint32_t used=0;
    // Reserve three of eight slots per second for the long tail. A busy
    // animation can no longer consume half a minute of receipts at once.
    bool allowHost(uint64_t now, bool slow) {
        ++sequence;
        if (!begin || now<begin || now-begin>=1000000000ULL) {
            begin=now;
            used=0;
        }
        if (used>=(slow ? 8u : 5u)) { ++omitted; return false; }
        ++used;
        return true;
    }
    bool allow(uint64_t now, uint32_t limit) {
        ++sequence;
        if (!begin || now<begin || now-begin>=30000000000ULL) {
            begin=now;
            used=0;
        }
        if (used>=limit) { ++omitted; return false; }
        ++used;
        return true;
    }
};
}
