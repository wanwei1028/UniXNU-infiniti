// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "Sm8850GmuDcvs.h"
#include "board-support/InfinitiGpuGmuProfile.h"
#include "InfinitiGpuBusy.h"
#include "InfinitiOdmThermal.h"

// PLK110 speed bin 0xfc. Device-tree pwrlevel reg 0 is the fastest
// operating point. The GMU tables instead reserve index zero for slumber.
namespace infiniti_gpu_load {
using sm8850gpu::dcvs::Vote;
using sm8850gpu::gxBinFc;
using sm8850gpu::gxEntries;
constexpr uint8_t bus[] = {0,1,1,1,2,2,2,3,3,4,4,5,5,7,7,9,9,11,11};
constexpr unsigned peak = gxEntries - 1;
constexpr unsigned activeFloor = peak - 13;
constexpr unsigned frameFloor = 7;
constexpr unsigned wakeFloor = 8;
constexpr unsigned touchFloor = 8;
constexpr unsigned cliff1Floor = 9;
constexpr unsigned scrollFloor = 10;
constexpr unsigned cliff2Ceiling = 14;
constexpr unsigned turboUnlockMin = cliff1Floor;
constexpr unsigned thermalCap85 = peak - 5;
constexpr unsigned thermalCap90 = peak - 8;
constexpr unsigned thermalCap95 = peak - 11;
constexpr unsigned initial = wakeFloor;
constexpr uint64_t idleUs = 96000;
constexpr uint64_t wakeHoldUs = 64000;
constexpr uint64_t touchHoldUs = 160000;
constexpr uint64_t upHoldUs = 96000;
constexpr uint64_t wakeQuietUs = 64000;
constexpr uint64_t frameWindowUs = 48000;
constexpr uint32_t sampleUs = 8000;
constexpr uint32_t frameUs120 = 8333;
constexpr unsigned upBasisPoints = 6000;
constexpr unsigned upTargetBasisPoints = 5800;
constexpr unsigned downHoldBasisPoints = 4500;
constexpr unsigned downTargetBasisPoints = 4000;
constexpr unsigned lowDownHoldBasisPoints = 3200;
constexpr unsigned lowDownTargetBasisPoints = 2800;
constexpr uint8_t downStreakTicks = 4;
constexpr uint8_t downStreakActiveTicks = 6;
constexpr unsigned turboBasisPoints = 7800;
constexpr unsigned burstFloorBasisPoints = 6400;
constexpr unsigned cliff1JumpBasisPoints = 6400;
constexpr unsigned cliff2JumpBasisPoints = 7000;
static_assert(sizeof(bus) == gxEntries && gxBinFc[activeFloor].khz == 342000 &&
              gxBinFc[frameFloor].khz == 422000 &&
              gxBinFc[wakeFloor].khz == 461000 && gxBinFc[touchFloor].khz == 461000 &&
              gxBinFc[cliff1Floor].khz == 500000 && gxBinFc[cliff1Floor].level == 0x50 &&
              gxBinFc[scrollFloor].khz == 578000 && bus[scrollFloor] == 4 &&
              gxBinFc[cliff2Ceiling].khz == 902000 && gxBinFc[cliff2Ceiling].level == 0x100 &&
              gxBinFc[turboUnlockMin].khz == 500000 && gxBinFc[peak].khz == 1200000 &&
              activeFloor < frameFloor && frameFloor < wakeFloor &&
              wakeFloor < cliff1Floor && cliff1Floor < scrollFloor && scrollFloor < cliff2Ceiling &&
              thermalCap85 == 13 && thermalCap90 == 10 && thermalCap95 == 7 &&
              thermalCap95 < thermalCap90 && thermalCap90 < thermalCap85 && thermalCap85 < peak &&
              bus[1] == 1 && bus[5] == 2 && bus[7] == 3 && bus[8] == 3 && bus[9] == 4 &&
              bus[10] == 4 && bus[11] == 5 && bus[12] == 5 && bus[13] == 7 && bus[14] == 7 &&
              bus[18] == 11 &&
              idleUs == 96000 && idleUs % sampleUs == 0 && frameWindowUs == 48000 &&
              wakeQuietUs < idleUs && wakeHoldUs < idleUs &&
              touchHoldUs == 160000 && upHoldUs == 96000 && frameWindowUs < idleUs);
// Every upward landing must stay above downHold and every downward landing
// below upBasisPoints, so no measured load can alternate between two votes.
constexpr bool settles()
{
    for (unsigned i = 1; i < peak; ++i) {
        const unsigned holdBp = (i + 1) > cliff2Ceiling ? downHoldBasisPoints : lowDownHoldBasisPoints;
        if (uint64_t(gxBinFc[i].khz) * upTargetBasisPoints <=
            uint64_t(gxBinFc[i + 1].khz) * holdBp) return false;
    }
    return uint64_t(gxBinFc[cliff1Floor - 2].khz) * upTargetBasisPoints >
            uint64_t(gxBinFc[cliff1Floor].khz) * lowDownHoldBasisPoints &&
        uint64_t(gxBinFc[cliff2Ceiling - 2].khz) * upTargetBasisPoints >
            uint64_t(gxBinFc[cliff2Ceiling].khz) * lowDownHoldBasisPoints &&
        uint64_t(gxBinFc[cliff2Ceiling].khz) * turboBasisPoints >
            uint64_t(gxBinFc[peak].khz) * downHoldBasisPoints &&
        lowDownTargetBasisPoints < lowDownHoldBasisPoints &&
        lowDownHoldBasisPoints < downTargetBasisPoints &&
        downTargetBasisPoints < downHoldBasisPoints &&
        downHoldBasisPoints < upTargetBasisPoints &&
        upTargetBasisPoints < upBasisPoints &&
        upBasisPoints < burstFloorBasisPoints &&
        upBasisPoints < cliff1JumpBasisPoints &&
        cliff1JumpBasisPoints < cliff2JumpBasisPoints &&
        cliff2JumpBasisPoints < turboBasisPoints;
}
static_assert(settles());
constexpr Vote at(unsigned n) { return n && n <= peak ? Vote{n, bus[n]} : Vote{}; }
constexpr bool valid(Vote v) { return v.perf && at(v.perf) == v; }

// Soft thermal ceiling driven by gpu_tsens max_deciC with 3 degC (30 deciC)
// hysteresis to step down smoothly before hardware LMh throttling cliffs.
// Tier 1/2/3 enter at 90/94/98 degC and map to thermalCap85/90/95 indices.
struct ThermalCap {
    static constexpr int tTier1 = 900, tTier2 = 940, tTier3 = 980, hyst = 30;
    uint8_t tier = 0;

    constexpr unsigned update(int deciC)
    {
        if (deciC >= tTier3) tier = 3;
        else if (deciC >= tTier2 && tier < 2) tier = 2;
        else if (deciC >= tTier1 && tier < 1) tier = 1;
        if (tier == 3 && deciC < tTier3 - hyst) tier = 2;
        if (tier == 2 && deciC < tTier2 - hyst) tier = 1;
        if (tier == 1 && deciC < tTier1 - hyst) tier = 0;
        return ceiling();
    }
    constexpr unsigned ceiling() const
    {
        switch (tier) {
        case 1: return thermalCap85;
        case 2: return thermalCap90;
        case 3: return thermalCap95;
        default: return peak;
        }
    }
    constexpr unsigned limit(unsigned base, uint32_t maxHz = UINT32_MAX) const
    {
        // The local TSENS votes coincide with ODM GPU levels 1, 4 and 5
        // on bin FC. These are frequency ceilings, never temperature gears.
        const uint32_t local = tier == 1 ? infiniti_odm::kGpuHz[1] :
            tier == 2 ? infiniti_odm::kGpuHz[4] : tier == 3 ? infiniti_odm::kGpuHz[5] : UINT32_MAX;
        const unsigned cap = ceiling();
        return infiniti_odm::gpuIndex(gxBinFc, base < cap ? base : cap, local < maxHz ? local : maxHz);
    }
};

// The display producer can be slow at moderate average utilization.
// Only the regular 8 ms worker consumes this hint. It neither schedules
// work nor counts as a submission, and cannot unlock turbo or bypass caps.
struct DisplayPressure {
    static constexpr uint64_t holdFullUs = 240000;
    static constexpr uint64_t decayStep1Us = 400000;
    static constexpr uint64_t decayStep2Us = 560000;
    uint64_t value=0;
    static constexpr unsigned baseFloor(unsigned level) {
        return level==3 ? 14 : level==2 ? 12 : level==1 ? 10 : 0;
    }
    static constexpr unsigned eval(uint64_t sample, uint64_t nowUs) {
        const uint64_t when=sample>>2;
        const unsigned base=baseFloor(unsigned(sample&3));
        if (!when || !base || nowUs<when) return 0;
        const uint64_t age=nowUs-when;
        if (age<=holdFullUs) return base;
        if (age<=decayStep1Us) return base>2 ? base-2 : 0;
        if (age<=decayStep2Us) return base>4 ? base-4 : 0;
        return 0;
    }
    void clear() { __atomic_store_n(&value,0ULL,__ATOMIC_RELEASE); }
    void publish(uint64_t latchUs, unsigned level) {
        if (!latchUs || latchUs>UINT64_MAX/4 || !level || level>3) return;
        const uint64_t next=(latchUs<<2)|level;
        const unsigned nextFloor=baseFloor(level);
        uint64_t cur=__atomic_load_n(&value,__ATOMIC_ACQUIRE);
        for (;;) {
            const uint64_t when=cur>>2;
            const unsigned curLevel=unsigned(cur&3);
            if (when && curLevel) {
                if (latchUs<when) return;
                const unsigned curAtNew=eval(cur,latchUs);
                if (nextFloor<curAtNew) return;
                if (nextFloor==curAtNew && latchUs==when) return;
            }
            if (__atomic_compare_exchange_n(&value,&cur,next,false,__ATOMIC_RELEASE,__ATOMIC_ACQUIRE))
                return;
        }
    }
    unsigned floor(uint64_t nowUs) const {
        return eval(__atomic_load_n(&value,__ATOMIC_ACQUIRE),nowUs);
    }
};

struct Demand {
    unsigned index;
    bool estimated;
};

constexpr unsigned effectiveUpBasisPoints(const infiniti_gpu_busy::Interval &load)
{
    unsigned bp = load.minBasisPoints;
    if (load.elapsedMax) {
        const uint64_t elapsedUs = uint64_t(load.elapsedMax) * 10U / 192U;
        if (elapsedUs >= 6000U && elapsedUs <= 10000U) {
            const uint64_t burst = uint64_t(load.busyTicks) * 100000ULL / (uint64_t(frameUs120) * 192U);
            const unsigned burstBp = burst > 10000U ? 10000U : unsigned(burst);
            if (burstBp >= burstFloorBasisPoints && burstBp > bp) bp = burstBp;
        }
    }
    return bp;
}

constexpr Demand decide(Vote current, unsigned ceiling, const infiniti_gpu_busy::Interval &load,
                        bool queued, bool active, bool idle, bool allowTurbo = false)
{
    if (!valid(current) || !ceiling || ceiling > peak) return {};
    if (current.perf > ceiling) return {ceiling, false};
    if (queued && idle) return {};
    if (idle && !queued && !active && load.status == infiniti_gpu_busy::Status::Ok &&
        !load.busyTicks && !load.maxBasisPoints) return {1, false};
    if (load.status != infiniti_gpu_busy::Status::Ok ||
        load.minBasisPoints > load.maxBasisPoints || load.maxBasisPoints > 10000)
        return {current.perf, false};

    const unsigned upBp = effectiveUpBasisPoints(load);
    if (upBp > upBasisPoints) {
        const unsigned upCap = allowTurbo
            ? ceiling
            : (current.perf > cliff2Ceiling
                   ? current.perf
                   : (cliff2Ceiling < ceiling ? cliff2Ceiling : ceiling));
        const uint64_t required = uint64_t(gxBinFc[current.perf].khz) * upBp;
        unsigned index = current.perf;
        while (index < upCap && uint64_t(gxBinFc[index].khz) * upTargetBasisPoints < required) ++index;
        if (current.perf <= cliff1Floor) {
            if (upBp < cliff1JumpBasisPoints) {
                const unsigned c1 = cliff1Floor < upCap ? cliff1Floor : upCap;
                if (index > c1) index = c1;
            } else if (index == cliff1Floor - 1 && cliff1Floor <= upCap) {
                index = cliff1Floor;
            }
        }
        if (index == cliff2Ceiling - 1 && upBp >= cliff2JumpBasisPoints && cliff2Ceiling <= upCap) {
            index = cliff2Ceiling;
        }
        return {index, true};
    }
    const unsigned holdBp = current.perf > cliff2Ceiling ? downHoldBasisPoints : lowDownHoldBasisPoints;
    const unsigned targetBp = current.perf > cliff2Ceiling ? downTargetBasisPoints : lowDownTargetBasisPoints;
    if (load.maxBasisPoints > holdBp) return {current.perf, true};
    if (queued) return {current.perf, false};
    const uint64_t required = uint64_t(gxBinFc[current.perf].khz) * load.maxBasisPoints;
    unsigned index = activeFloor < ceiling ? activeFloor : ceiling;
    if (index > current.perf) index = current.perf;
    while (index < current.perf && index < ceiling &&
           uint64_t(gxBinFc[index].khz) * targetBp < required) ++index;
    if (index < current.perf - 1) index = current.perf - 1;
    return {index, true};
}

// Why an already high, acknowledged vote was retained. No extra register
// reads or time sources. The worker aggregates only unchanged decisions.
enum class Hold : uint8_t {
    Demand, UnknownFence, InvalidWindow, Queued, RecentWork, Boost, Streak, Display, Count
};

// A single drained 60 Hz burst may fill most of one 8 ms poll, then be
// absent from the next. Above 902 MHz keep the fast upward path, but use a
// longer bin as extra evidence to shed one turbo step. Require empty fences,
// measured gaps, and a worst-case 120 Hz frame budget at the lower vote.
struct BurstBin {
    uint32_t elapsed = 0, busy = 0, partial = 0;
    bool pending = false;
    uint8_t perf = 0, quiet = 0, submissions = 0;

    bool observe(unsigned current, const infiniti_gpu_busy::Interval &load, bool newWork, bool queued)
    {
        constexpr uint64_t xo = infiniti_gpu_busy::xoHz;
        constexpr uint64_t period = xo / 120;
        constexpr uint64_t target = upHoldUs * xo / 1000000;
        constexpr uint64_t minSpan = sampleUs * xo / 1000000;
        constexpr uint64_t maxSpan = 10000 * xo / 1000000;
        // The caller has checked the two timestamps, AO generation, fence
        // visibility and interval bounds. Never project below the turbo band.
        if (current <= cliff2Ceiling || current > peak) {
            *this = {};
            return false;
        }
        if (current != perf) *this = {};
        const bool gap = !pending && !queued && !load.busyTicks && !newWork;
        // Start at a drained boundary. If a fence is outstanding at one
        // sample, bound the *sum* across that boundary against one frame.
        if (!elapsed && !gap) return false;
        // KGSL-style frequency-normalized work. Use the shorter XO bound
        // to project duty and keep headroom for the immediate up path.
        const uint64_t rate = gxBinFc[current].khz;
        const uint64_t nextRate = gxBinFc[current - 1].khz;
        const uint64_t work = (uint64_t(load.busyTicks) + partial) * rate;
        if ((pending && queued) || load.elapsedMax < minSpan || load.elapsedMax > maxSpan ||
            load.elapsedMin < minSpan / 2 ||
            work * 10000 > nextRate * period * upTargetBasisPoints ||
            work * 10000 >= nextRate * load.elapsedMin * upBasisPoints) {
            *this = {};
            return false;
        }
        perf = uint8_t(current);
        pending = queued;
        partial = queued ? load.busyTicks : 0;
        elapsed += load.elapsedMin;
        busy += load.busyTicks;
        if (gap) ++quiet;
        if (newWork) ++submissions;
        if (elapsed < target || queued) return false;
        const bool fits = quiet >= 2 && submissions >= 3 &&
            busy * rate * 10000 <= nextRate * elapsed * downTargetBasisPoints;
        *this = {};
        return fits;
    }
};

struct State {
    BurstBin bursts{};
    Hold hold = Hold::Demand;
    uint64_t lastWork = 0;
    uint64_t recentWork = 0;
    uint64_t wakeUntil = 0;
    uint64_t touchUntil = 0;
    uint64_t frameUntil = 0;
    uint64_t upHoldUntil = 0;
    unsigned low = 0;
    uint8_t lowStreak = 0;
    uint8_t activeFrameStreak = 0;
    uint8_t turboStreak = 0;
    bool initialized = false, resting = false, canConfirmQuiet = false;
    uint8_t isolatedWakes = 0, quietWindows = 0;
    uint32_t isolatedBusyTicks = 0;

    void noteUp(uint64_t nowUs) {
        upHoldUntil = nowUs <= UINT64_MAX - upHoldUs ? nowUs + upHoldUs : UINT64_MAX;
    }

    unsigned choose(uint64_t nowUs, Vote current, unsigned ceiling,
                    const infiniti_gpu_busy::Interval &interval, bool newWork,
                    bool known, bool queued, bool newTouch = false, bool newDisplayWait = false)
    {
        hold = Hold::Demand;
        if (!valid(current) || !ceiling || ceiling > peak) {
            bursts = {};
            return 0;
        }
        const bool clockReset = nowUs < lastWork;
        const uint64_t quietGap = (initialized && !clockReset) ? (nowUs - lastWork) : 0;
        if (!initialized || nowUs < lastWork || newWork || newTouch || newDisplayWait || queued || !known) {
            if (nowUs < lastWork) {
                wakeUntil = 0;
                touchUntil = 0;
                frameUntil = 0;
                upHoldUntil = 0;
                activeFrameStreak = 0;
            }
            lastWork = nowUs;
            initialized = true;
        }
        const unsigned wakeTarget = wakeFloor < ceiling ? wakeFloor : ceiling;
        const unsigned touchTarget = touchFloor < ceiling ? touchFloor : ceiling;
        const unsigned scrollTarget = scrollFloor < ceiling ? scrollFloor : ceiling;
        const unsigned frameTarget = frameFloor < ceiling ? frameFloor : ceiling;
        const unsigned cliff2Target = cliff2Ceiling < ceiling ? cliff2Ceiling : ceiling;
        if (ceiling == 1) {
            wakeUntil = 0;
            touchUntil = 0;
            frameUntil = 0;
            upHoldUntil = 0;
            activeFrameStreak = 0;
        } else {
            if (frameUntil && nowUs >= frameUntil)
                activeFrameStreak = 0;
            if (newTouch)
                touchUntil = nowUs <= UINT64_MAX - touchHoldUs ? nowUs + touchHoldUs : UINT64_MAX;
            if (newWork || newDisplayWait)
                frameUntil = nowUs <= UINT64_MAX - frameWindowUs ? nowUs + frameWindowUs : UINT64_MAX;
            if (newWork || newDisplayWait) {
                if (activeFrameStreak < 6) ++activeFrameStreak;
            } else if (known && activeFrameStreak) {
                --activeFrameStreak;
            }
        }
        // Periodic low-duty refresh just beyond idleUs otherwise votes wake -> active -> idle.
        // Only shorten a confirmed quiet tail; every new submission still gets the full wake hold.
        constexpr uint32_t lightTicks = uint64_t(sampleUs / 4) * infiniti_gpu_busy::xoHz / 1000000;
        if (newTouch || newDisplayWait || !known || ceiling != peak || clockReset) {
            isolatedWakes = 0;
        } else if (newWork) {
            if (!resting || quietGap < idleUs || quietGap > idleUs + 2 * sampleUs) isolatedWakes = 0;
            else if (isolatedWakes < 3) ++isolatedWakes;
            isolatedBusyTicks = 0;
            quietWindows = 0;
        } else if (isolatedWakes) {
            if (queued || interval.status != infiniti_gpu_busy::Status::Ok ||
                interval.busyTicks > lightTicks - isolatedBusyTicks) {
                isolatedWakes = 0;
            } else {
                isolatedBusyTicks += interval.busyTicks;
                if (interval.busyTicks) quietWindows = 0;
                else if (quietWindows < 4) ++quietWindows;
            }
        }
        const bool touchActive = touchUntil && nowUs < touchUntil;
        const bool frameActive = frameUntil && nowUs < frameUntil;
        const bool upHolding = upHoldUntil && nowUs < upHoldUntil;
        const bool lightTail = isolatedWakes >= 3 && quietWindows >= 4 && !frameActive &&
            current.perf == wakeFloor && wakeUntil && nowUs >= wakeUntil;
        resting = known && !queued && !newWork && !newDisplayWait && !touchActive &&
            nowUs - lastWork >= (lightTail ? wakeHoldUs : idleUs) &&
            interval.status == infiniti_gpu_busy::Status::Ok && !interval.busyTicks &&
            !interval.maxBasisPoints;
        const bool touchBoost = newTouch && current.perf < touchTarget;
        const bool wakeBoost = newWork &&
            (current.perf < activeFloor || (current.perf < wakeTarget && quietGap >= wakeQuietUs));
        const bool trackBursts = current.perf > cliff2Ceiling && current.perf <= ceiling &&
            !resting && !clockReset && known && !touchActive && !upHolding && !newDisplayWait;
        if (!trackBursts) bursts = {};
        if (resting || current.perf > ceiling || wakeBoost || touchBoost) {
            recentWork = 0;
            turboStreak = 0;
        } else if (!known) {
            turboStreak = 0;
        }
        if (resting) {
            low = 0;
            lowStreak = 0;
            canConfirmQuiet = false;
            wakeUntil = 0;
            touchUntil = 0;
            frameUntil = 0;
            upHoldUntil = 0;
            activeFrameStreak = 0;
            return 1;
        }
        if (current.perf > ceiling) {
            low = 0;
            lowStreak = 0;
            canConfirmQuiet = false;
            wakeUntil = 0;
            upHoldUntil = 0;
            if (!touchActive) touchUntil = 0;
            return ceiling;
        }
        if (touchBoost || wakeBoost) {
            low = 0;
            lowStreak = 0;
            canConfirmQuiet = false;
            // Submissions under the sleep ceiling must not create a
            // post-resume boost for a frame that is no longer pending.
            if (wakeBoost && ceiling > 1)
                wakeUntil = nowUs <= UINT64_MAX - wakeHoldUs ? nowUs + wakeHoldUs : UINT64_MAX;
            unsigned boost = touchBoost ? touchTarget : wakeTarget;
            if (touchActive && scrollTarget > boost) boost = scrollTarget;
            if (frameActive && frameTarget > boost) boost = frameTarget;
            const auto demand = decide(current, ceiling, interval, queued, newWork, false);
            const unsigned nextPerf = demand.index > boost ? demand.index : boost;
            if (nextPerf > current.perf) noteUp(nowUs);
            return nextPerf;
        }
        unsigned holdFloor = (wakeUntil && nowUs < wakeUntil) ? wakeTarget : 0;
        if (touchActive && touchTarget > holdFloor) holdFloor = touchTarget;
        if (frameActive && frameTarget > holdFloor) holdFloor = frameTarget;
        if ((activeFrameStreak >= 3 || touchActive) && scrollTarget > holdFloor) holdFloor = scrollTarget;
        if (!known) {
            hold = Hold::UnknownFence;
            low = 0;
            lowStreak = 0;
            canConfirmQuiet = false;
            const auto demand = decide(current, ceiling, interval, true, newWork, false);
            unsigned next = demand.index > current.perf ? demand.index : current.perf;
            if (next < holdFloor) next = holdFloor;
            if (next > current.perf) noteUp(nowUs);
            return next;
        }
        constexpr uint64_t twoTicks = uint64_t(2) * sampleUs;
        constexpr uint64_t maxSpan = twoTicks * infiniti_gpu_busy::xoHz / 1000000;
        const bool timely = interval.status == infiniti_gpu_busy::Status::Ok &&
            interval.elapsedMin && interval.elapsedMin <= interval.elapsedMax &&
            interval.busyTicks <= interval.elapsedMax && interval.elapsedMax <= maxSpan &&
            interval.minBasisPoints <= interval.maxBasisPoints && interval.maxBasisPoints <= 10000;
        constexpr uint64_t ticks = maxSpan / 2, depth = 10;
        unsigned effective = 0;
        if (timely) {
            const auto busy = interval.busyTicks < ticks ? interval.busyTicks : ticks;
            const auto work = busy * gxBinFc[current.perf].khz;
            recentWork = work >= recentWork ? work : ((depth - 1) * recentWork + work) / depth;
            effective = effectiveUpBasisPoints(interval);
            if (current.perf > turboUnlockMin && effective > turboBasisPoints) {
                if (turboStreak < 2) ++turboStreak;
            } else {
                turboStreak = 0;
            }
        } else {
            turboStreak = 0;
        }
        const bool allowTurbo = turboStreak >= 2;
        if (low && low < current.perf && canConfirmQuiet && !frameActive && !upHolding &&
            !queued && !newWork && !newDisplayWait &&
            nowUs - lastWork >= sampleUs && nowUs - lastWork < twoTicks &&
            timely && !interval.busyTicks && !interval.minBasisPoints && !interval.maxBasisPoints) {
            auto candidate = low;
            low = 0;
            lowStreak = 0;
            canConfirmQuiet = false;
            if (candidate < holdFloor) candidate = holdFloor;
            return candidate < current.perf ? candidate : current.perf;
        }
        auto next = decide(current, ceiling, interval, queued, newWork, false, allowTurbo);
        if (!next.index) return 0;
        if (!timely && next.index < current.perf) next.index = current.perf;
        if (newDisplayWait && ceiling > 1 && current.perf < cliff2Target &&
            timely && effective >= downHoldBasisPoints) {
            const unsigned hint = current.perf + 1 < cliff2Target ? current.perf + 1 : cliff2Target;
            if (next.index < hint) next.index = hint;
        }
        if (next.index > current.perf && current.perf <= cliff2Ceiling && next.index > cliff2Ceiling)
            turboStreak = 0;
        const unsigned budgetBp = current.perf > cliff2Ceiling ? downTargetBasisPoints : lowDownTargetBasisPoints;
        const uint64_t budget = ticks * budgetBp / 10000;
        if (!timely) hold = Hold::InvalidWindow;
        else if (queued && !next.estimated) hold = Hold::Queued;
        const bool decreasing = next.index < current.perf;
        while (next.index < current.perf && budget * gxBinFc[next.index].khz < recentWork)
            ++next.index;
        if (decreasing && next.index == current.perf) hold = Hold::RecentWork;
        if (!timely || next.index > current.perf) bursts = {};
        else if (trackBursts && bursts.observe(current.perf, interval, newWork, queued)) {
            // All interactive floors including display pressure are <= 14.
            // The controller still rechecks the ring before posting the vote.
            low = 0;
            lowStreak = 0;
            canConfirmQuiet = false;
            return current.perf - 1;
        }
        if (next.index < holdFloor) next.index = holdFloor;
        if (next.index < low && low < current.perf) next.index = low;
        if (next.index < current.perf) {
            if (upHolding) {
                hold = Hold::Boost;
                low = 0;
                lowStreak = 0;
                canConfirmQuiet = false;
                return current.perf;
            }
            const uint8_t needStreak = frameActive ? downStreakActiveTicks : downStreakTicks;
            if (!low) {
                hold = Hold::Streak;
                low = next.index;
                lowStreak = 1;
                canConfirmQuiet = !frameActive && timely && interval.busyTicks && interval.maxBasisPoints;
                return current.perf;
            }
            if (lowStreak + 1 < needStreak) {
                hold = Hold::Streak;
                ++lowStreak;
                canConfirmQuiet = canConfirmQuiet && !frameActive;
                return current.perf;
            }
            low = 0;
            lowStreak = 0;
            canConfirmQuiet = false;
            return next.index;
        }
        low = 0;
        lowStreak = 0;
        canConfirmQuiet = false;
        if (next.index > current.perf) noteUp(nowUs);
        return next.index;
    }
};
} // namespace infiniti_gpu_load
