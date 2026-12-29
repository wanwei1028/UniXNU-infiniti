// SPDX-License-Identifier: BSD-2-Clause-Patent
// PLK110 SM8850 CPU DVFS: SCMI Protocol 0x13 synchronous transport, dynamic OPP
// discovery, FastChannel / SCMI LEVEL_SET dispatch, fastGet LMh effective-freq
// readback, proportional + truncated-saturation exponential DVFS, Mini-CLPC
// 120 Hz Work Interval closed-loop, Q8 EMA IOPM thermal tracker, and isolated
// MC4 (DDR) / SH5 (LLCC) 4-tier BCM voting.
// Pure C++17 (no kernel headers) so host ASan/UBSan tests exercise the exact logic.
#pragma once
#include "InfinitiPdpStatus.h"
#include "InfinitiScmiCeiling.h"
#include "InfinitiTsens.h"
#include "InfinitiOdmThermal.h"
#include "InfinitiCpuBandwidth.h"
#include "InfinitiPrimeThermal.h"
#include <stddef.h>
#include <stdint.h>

namespace infiniti_dvfs {

// Verified PLK110 DT resources (check-cpucp-binding.py / fdt.dtb / iomem.txt).
constexpr uint64_t kPdpShmemPa = infiniti_pdp::base; // 0x81f08000
constexpr unsigned kPdpShmemBytes = infiniti_pdp::bytes; // 0x200
constexpr unsigned kPdpShmemTxOff = infiniti_pdp::tx; // 0x100
constexpr unsigned kPdpSlotBytes = 0x80u; // 128 bytes
constexpr uint64_t kPdp0MboxPa = 0x19980000ULL; // /soc/qcom,pdp0@0x19980000
constexpr unsigned kPdpMboxBytes = 0x1000u;
constexpr unsigned kPdpMboxTxCmd0 = 0x104u; // 0x100 + ch(0)*8 + 4
constexpr uint64_t kMaxMmioPa = 0x8c0000000ULL; // below PLK110 System RAM

// ARM DEN0056D/E SCMI Performance Protocol 0x13.
constexpr uint8_t kScmiProtoPerf = 0x13u;
constexpr uint8_t kMsgVersion = 0x00u;
constexpr uint8_t kMsgProtocolAttributes = 0x01u;
constexpr uint8_t kMsgDomainAttributes = 0x03u;
constexpr uint8_t kMsgDescribeLevels = 0x04u;
constexpr uint8_t kMsgLimitsSet = 0x05u;
constexpr uint8_t kMsgLimitsGet = 0x06u;
constexpr uint8_t kMsgLevelSet = 0x07u;
constexpr uint8_t kMsgLevelGet = 0x08u;
constexpr uint8_t kMsgDescribeFastChannel = 0x0bu;

// SCMI shared-memory slot offsets (within the 128-byte A2P TX slot).
constexpr unsigned kShmemStatusOff = 0x04u;
constexpr unsigned kShmemFlagsOff = 0x10u;
constexpr unsigned kShmemLengthOff = 0x14u;
constexpr unsigned kShmemHeaderOff = 0x18u;
constexpr unsigned kShmemPayloadOff = 0x1cu;

constexpr uint32_t kScmiFree = 0x1u;
constexpr uint32_t kScmiError = 0x2u;

constexpr unsigned kDomains = 2u;
constexpr unsigned kCpus = 8u;
constexpr unsigned kMaxOpps = 32u;
constexpr unsigned kMaxReplyWords = 24u; // (128 - 32) / 4

// Governor timing & policy constants.
constexpr uint64_t kActivePollUs = 8000ULL;            // 8 ms = 1 frame at 120 Hz
constexpr uint64_t kIdlePollUs = 12000ULL;             // 12 ms initial agile idle poll
constexpr uint64_t kMidIdlePollUs = 24000ULL;          // 24 ms intermediate idle backoff
constexpr uint64_t kDeepIdlePollUs = 100000ULL;        // 100 ms sustained screen-on idle backoff
constexpr uint64_t kSleepPollUs = 1000000ULL;          // 1000 ms display-sleep poll
constexpr uint32_t kMidIdleAfterTicks = 4u;            // ~48 ms continuous idle -> 24 ms
constexpr uint32_t kDeepIdleAfterTicks = 12u;          // ~240 ms continuous idle -> 100 ms
constexpr uint64_t kFastGetSettleUs = 4000ULL;         // 4 ms settle window before flagging LMh clamp
constexpr uint64_t kRpcWaitFreeTimeoutUs = 3000ULL;
constexpr uint64_t kRpcReplyTimeoutUs = 5000ULL;
constexpr uint64_t kTouchBoostUs = 120000ULL;          // 120 ms touch boost (refreshed continuously on drag)
constexpr uint64_t kFrameBoostUs = 45000ULL;           // 45 ms burst-gated GPU frame boost
constexpr uint64_t kFrameBurstGapUs = 4ULL * kActivePollUs; // Frame floor for gaps <32 ms
constexpr uint64_t kFrameBurstWakeGapUs = 20000ULL;    // Urgent wake for gaps <=20 ms
constexpr unsigned kTouchFloorPct[kDomains] = {55u, 52u}; // E >= 55% (~2.00 GHz), P >= 52% (~2.44 GHz)
constexpr unsigned kFrameFloorPct[kDomains] = {48u, 42u}; // E >= 48% (~1.79 GHz), P >= 42% (~1.98 GHz)
constexpr unsigned kC1BoostActivePermille = 150u;      // C1 boost gate: idle C1 stays at 768 MHz (zero idle burn)
constexpr uint32_t kBootEscortMaxSwaps = 15u;          // exit boot compile escort at >= 15 swaps
constexpr uint64_t kBootEscortMaxUs = 25000000ULL;     // exit boot compile escort at >= 25 s
constexpr int kBootEscortMaxDeciC = 820;               // 82.0 C safety cutoff for boot escort
constexpr unsigned kBootEscortFloorPct[kDomains] = {72u, 72u}; // c0/c1 >= 72% during boot escort

// Proportional + truncated-saturation exponential ramp & Turbo deadband constants.
constexpr unsigned kRampUpBusyPermille = 620u;         // normal-zone ramp-up above 62%
constexpr unsigned kRampDownBusyPermille = 420u;       // normal-zone [42%, 62%] deadband
constexpr unsigned kTurboThresholdPct = 75u;           // >= 75% max freq enters Turbo deadband
constexpr unsigned kTurboDownBusyPermille = 550u;      // Turbo deadband low [55%, 68%]
constexpr unsigned kTurboUpBusyPermille = 680u;        // Turbo deadband high [55%, 68%]
constexpr unsigned kBurstSeedPct[kDomains] = {46u, 38u}; // 8 ms truncated-saturation escape seed (C0=46%, C1=38%)
constexpr unsigned kJumpMaxBusyPermille = 920u;        // saturated single-core burst threshold
constexpr unsigned kJumpMaxConfirmWindows = 2u;        // 8 ms -> 16 ms full ceiling
constexpr unsigned kJumpMaxClusterMeanPermille = 820u; // immediate 1-tick ceiling jump when cluster mean >= 82%
constexpr unsigned kSleepSpikeMaxStep = 2u;            // cap display-sleep ramp-up to <= +2 OPPs/tick
constexpr unsigned kIdleBusyPermille = 150u;
constexpr unsigned kRampDownWindows = 4u;              // 4 consecutive low-load windows (32 ms)
constexpr unsigned kComputeBurstDownWindows = 12u;     // 12x 8 ms = 96 ms compute-burst down-hysteresis
constexpr unsigned kComputeBurstArmBusyPermille[kDomains] = {850u, 800u};
constexpr unsigned kComputeBurstKeepBusyPermille = 780u;     // consecutive single-core peak keep >= 78%
constexpr unsigned kComputeBurstKeepMeanPermille = 450u;     // cluster mean keep >= 45%
constexpr unsigned kComputeBurstKeepSmoothedPermille = 700u; // smoothed busy keep >= 70%
constexpr unsigned kC0BurstMinMeanPermille = 380u;           // C0 requires mean >= 38% (or touch) to burst/jump
constexpr unsigned kC0QuietBgCapPct = 49u;                   // C0 quiet single-core daemon cap (~1.67 GHz, <2.0 GHz ACV & <52% BCM t2)
constexpr unsigned kComputeBurstSnapBusyPermille[kDomains] = {800u, 750u};
constexpr unsigned kTouchBurstSnapBusyPermille = 850u;
constexpr unsigned kC0TouchBurstSnapCapPct = 72u;            // Cap C0 single-core touch-snap (~2.6 GHz) unless mean >= 38%
constexpr uint64_t kComputeBurstArmUs = 40000ULL;      // 40 ms continuous saturation arms burst
constexpr uint64_t kComputeBurstSustArmUs = 400000ULL; // 400 ms continuous compute arms 250 ms bridge
constexpr uint64_t kComputeBurstShortRelUs = 80000ULL; // 80 ms short burst release hysteresis
constexpr uint64_t kComputeBurstSustRelUs = 250000ULL; // 250 ms sustained inter-workload bridge
constexpr unsigned kMaxConsecutiveSetErrors = 8u;

// Mini-CLPC 120 Hz Work Interval & runnable latency closed-loop constants.
constexpr uint64_t kWiFreshUs = 40000ULL;              // 40 ms stale timeout (covers frame gaps)
constexpr uint32_t kWiTargetUtilPermille = 700u;       // >70% frame budget proportional feedforward
constexpr unsigned kWiMissStepOpps = 2u;               // +2 OPP immediate step on deadline miss
constexpr unsigned kWiC1RampDownStepOpps = 3u;         // gradual C1 step-down while WI render active without miss
constexpr unsigned kWiRenderFloorPct[kDomains] = {52u, 52u};
constexpr unsigned kWiAudioFloorPct[kDomains] = {30u, 0u}; // CoreAudio light floor on C0 only
constexpr uint32_t kRtRunnableLatBoostUs = 4000u;      // >4 ms RT scheduling latency fallback
constexpr uint32_t kNormalRunnableLatBoostUs = 8000u;  // >8 ms normal scheduling latency fallback
constexpr unsigned kRunnableLatStepOpps = 2u;          // +2 OPP fallback step on runnable latency spike

// TSENS soft thermal capping thresholds in deci-Celsius (0.1 C), matching InfinitiTsens.h.
// RED LINE: NEVER lower 88/93/97 C thermal caps or C0 3.63 GHz / C1 4.61 GHz ceiling!
constexpr int kThermalTier1Enter = 880; // 88.0 C -> 85%
constexpr int kThermalTier1Exit = 840;  // 84.0 C -> 100%
constexpr int kThermalTier2Enter = 930; // 93.0 C -> 70%
constexpr int kThermalTier2Exit = 890;  // 89.0 C -> 85%
constexpr int kThermalTier3Enter = 970; // 97.0 C -> 55%
constexpr int kThermalTier3Exit = 930;  // 93.0 C -> 70%
constexpr int kGpuCrossCapEnter = 930;  // 93.0 C GPU->CPU cross-throttle threshold
constexpr unsigned kThermalCapPct[4] = {100u, 85u, 70u, 55u};

// Sustained C1 die protection is independent of firmware limits.
constexpr int kSustainedHotDieEnterDeciC = 930;       // 93.0 C continuous >= 10 s -> c1 <= 35%
constexpr int kSustainedHotDieExitDeciC  = 890;       // < 89.0 C resets timer & decay
constexpr uint64_t kSustainedHotDieUs    = 10000000ULL;
constexpr unsigned kSustainedHotDieCapPct = 35u;

// Real iOS OSThermalPressureLevel values exported via kern.infiniti.thermal_pressure.
constexpr uint32_t kThermalPressureNone     = 0u;
constexpr uint32_t kThermalPressureLight    = 10u;
constexpr uint32_t kThermalPressureModerate = 20u;
constexpr uint32_t kThermalPressureHeavy    = 30u;

constexpr uint32_t stepThermalPressureLevel(uint32_t prevLevel,
                                            bool dieValid, int emaDieDeciC,
                                            bool batValid, int32_t batCentiC)
{
    uint32_t level = (prevLevel >= kThermalPressureHeavy) ? kThermalPressureHeavy
                   : (prevLevel >= kThermalPressureModerate) ? kThermalPressureModerate
                   : (prevLevel >= kThermalPressureLight) ? kThermalPressureLight
                   : kThermalPressureNone;

    const bool enter30 = (dieValid && emaDieDeciC >= 900) || (batValid && batCentiC >= 4600);
    // Moderate pressure tracks the die. Battery light/heavy warnings
    // remain independent of CPU frequency selection.
    const bool enter20 = dieValid && emaDieDeciC >= 840;
    const bool enter10 = (dieValid && emaDieDeciC >= 780) || (batValid && batCentiC >= 4000);

    if (enter30) {
        level = kThermalPressureHeavy;
    } else if (enter20 && level < kThermalPressureModerate) {
        level = kThermalPressureModerate;
    } else if (enter10 && level < kThermalPressureLight) {
        level = kThermalPressureLight;
    }

    if (dieValid || batValid) {
        const bool exit30 = (!dieValid || emaDieDeciC < 840) && (!batValid || batCentiC < 4400);
        const bool exit20 = !dieValid || emaDieDeciC < 780;
        const bool exit10 = (!dieValid || emaDieDeciC < 720) && (!batValid || batCentiC < 3800);
        if (level == kThermalPressureHeavy && exit30) level = kThermalPressureModerate;
        if (level == kThermalPressureModerate && exit20) level = kThermalPressureLight;
        if (level == kThermalPressureLight && exit10) level = kThermalPressureNone;
    }
    return level > kThermalPressureHeavy ? kThermalPressureHeavy : level;
}

constexpr uint32_t thermalPressureToSafeIopmWarn(uint32_t pressureLevel)
{
    return pressureLevel >= kThermalPressureModerate ? 10u
         : (pressureLevel >= kThermalPressureLight ? 5u : 0u);
}

constexpr unsigned kCpuBcmQuietRenderMinBusy = 350u;
constexpr unsigned kCpuBcmHighTierMinBusy = 450u;

// Safe IOPMrootDomain thermal pressure notification thresholds (deci-Celsius).
// Hard invariant: warnLevel is strictly restricted to {0, 5, 10} (NEVER 100 or 110).
// Q8 unbiased EMA (tau = 3.2 s) + 6.0 C hysteresis + 1 s / 2 s confirm + 5 s / 8 s asymmetric rate limit.
constexpr int kIopmWarn5EnterDeciC = 850;              // 85.0 C -> warn=5, speed=85%
constexpr int kIopmWarn5ExitDeciC = 790;               // 79.0 C -> warn=0, speed=100% (6.0 C hysteresis)
constexpr int kIopmWarn10EnterDeciC = 880;             // 88.0 C -> warn=10, speed=70% (55% at EMA Tier 3)
constexpr int kIopmWarn10ExitDeciC = 820;              // 82.0 C -> warn=5, speed=85% (6.0 C hysteresis)
constexpr uint64_t kIopmEmaTauUs = 3200000ULL;         // tau = 3.2 s
constexpr uint64_t kIopmConfirmUpUs = 1000000ULL;      // 1.0 s upward confirmation window
constexpr uint64_t kIopmConfirmDownUs = 2000000ULL;    // 2.0 s downward confirmation window
constexpr uint64_t kIopmRateLimitUpUs = 5000000ULL;    // 5.0 s upward dispatch rate limit
constexpr uint64_t kIopmRateLimitDownUs = 8000000ULL;  // 8.0 s downward dispatch rate limit

constexpr unsigned kCpuBcmRenderMinTier = 2u; // DDR 3187 / LLCC 806 MHz
constexpr uint64_t kCpuBcmDownHysteresisUs = 140000ULL;

enum class ScmiError : uint8_t {
    Ok = 0,
    InvalidArg,
    ChannelReserved,
    ChannelBusyTimeout,
    ReplyTimeout,
    LinkError,
    BadHeader,
    BadLength,
    Unmatched,
    RemoteFailure,
    Unsupported,
    MissingDomain,
    BadPage,
    TooManyOpps,
    NotOrdered,
    DuplicateKey,
    ZeroFreq,
    UnknownLevel,
    FastChannelInvalid,
};

enum class TransportMode : uint8_t {
    ObserverOnly = 0,
    ScmiMessage = 1,
    FastChannel = 2,
};

struct OppEntry {
    uint32_t key;       // exact wire key accepted by LEVEL_SET / returned by LEVEL_GET
    uint32_t perf;      // SCMI performance value (strictly ascending)
    uint32_t freqKHz;   // dynamically computed from firmware indicativeKHz or sustained ratio
    uint32_t latencyUs;
};

struct FastChannelInfo {
    bool valid;
    bool hasDoorbell;
    uint8_t dbWidthBytes; // 0 when !hasDoorbell, else 1, 2, 4, or 8
    uint32_t rateLimitUs;
    uint64_t chanAddr;
    uint32_t chanSize;
    uint64_t dbAddr;
    uint64_t dbSetMask;
    uint64_t dbPreserveMask;
};

struct FastChannelDiag {
    ScmiError fcRc = ScmiError::Unsupported;
    int32_t fcRemote = 0;
    unsigned fcNOut = 0;
    uint32_t fcAttr = 0;
    uint32_t fcRate = 0;
    uint64_t fcAddr = 0;
    uint32_t fcSize = 0;
    uint64_t fcDbAddr = 0;
    uint64_t fcDbSet = 0;
    uint64_t fcDbKeep = 0;
};

struct ProbeDiag {
    uint32_t probeKey = 0;
    bool fastMapOk = false;
    bool fastGetMapOk = false;
    bool fastGotValid = false;
    uint32_t fastGotKey = 0;
    ScmiError msgRc = ScmiError::Unsupported;
    int32_t msgRemote = 0;
    bool msgGotValid = false;
    uint32_t msgGotKey = 0;
};

struct DomainInfo {
    uint32_t domainId;
    uint32_t flags;
    uint32_t rateLimitUs;
    uint32_t sustainedKHz;
    uint32_t sustainedPerf;
    bool canSetLimits;
    bool canSetLevel;
    bool supportsFast;
    bool indexed;
    unsigned count;
    OppEntry opps[kMaxOpps];
    unsigned initialIdx;
    unsigned fwMinIdx;
    unsigned fwMaxIdx;
    bool haveLimits;
    FastChannelInfo fastSet;
    FastChannelInfo fastGet;
    FastChannelDiag fcDiag;
    ProbeDiag probeDiag;
    TransportMode mode;
};

struct DiscoveryResult {
    bool ok;
    ScmiError error;
    int32_t remoteStatus;
    uint32_t version;
    uint32_t totalDomains;
    DomainInfo domains[kDomains];
};

constexpr bool rangeOverlapsPdpShmem(uint64_t addr, uint64_t size)
{
    if (!size || addr > UINT64_MAX - size) return true;
    const uint64_t end = addr + size;
    const uint64_t rxStart = kPdpShmemPa;
    const uint64_t rxEnd = kPdpShmemPa + kPdpSlotBytes;
    const uint64_t txStart = kPdpShmemPa + kPdpShmemTxOff;
    const uint64_t txEnd = txStart + kPdpSlotBytes;
    return (addr < rxEnd && rxStart < end) || (addr < txEnd && txStart < end);
}

// ARM DEN0056E FastChannel doorbell ring (matching Linux SCMI_PROTO_FC_RING_DB):
// only reads the doorbell register when dbPreserveMask != 0 so write-only
// PDP/CPUCP doorbells are never read.
template<class ReadFn, class WriteFn>
inline bool ringFastDoorbell(const FastChannelInfo &info, ReadFn &&readDb, WriteFn &&writeDb)
{
    if (!info.hasDoorbell) return true;
    const uint8_t w = info.dbWidthBytes;
    if (w != 1u && w != 2u && w != 4u && w != 8u) return false;
    uint64_t val = 0ULL;
    if (info.dbPreserveMask != 0ULL) {
        val = readDb(w) & info.dbPreserveMask;
    }
    val |= info.dbSetMask;
    writeDb(w, val);
    return true;
}

struct GpuSubmitBurst {
    bool frame;
    bool urgent;
};

constexpr GpuSubmitBurst classifyGpuSubmitGap(uint64_t prevUs, uint64_t nowUs)
{
    if (!prevUs || !nowUs) return {};
    const uint64_t gapUs = (nowUs >= prevUs) ? (nowUs - prevUs) : (prevUs - nowUs);
    return {gapUs < kFrameBurstGapUs, gapUs <= kFrameBurstWakeGapUs};
}

class GpuSubmitBursts {
    uint64_t lastSubmitUs_ = 0; // Written only by the serialized submit path.
    uint64_t latestFrameBurstUs_ = 0;
    uint64_t latestWakeBurstUs_ = 0;

public:
    bool noteSubmit(uint64_t nowUs)
    {
        const auto burst = classifyGpuSubmitGap(lastSubmitUs_, nowUs);
        lastSubmitUs_ = nowUs;
        // Publish the frame token before its urgent wake becomes visible.
        if (burst.frame) __atomic_store_n(&latestFrameBurstUs_, nowUs, __ATOMIC_RELEASE);
        if (burst.urgent) __atomic_store_n(&latestWakeBurstUs_, nowUs, __ATOMIC_SEQ_CST);
        return burst.urgent;
    }

    uint64_t latestFrameBurstUs() const { return __atomic_load_n(&latestFrameBurstUs_, __ATOMIC_ACQUIRE); }
    uint64_t latestWakeBurstUs() const { return __atomic_load_n(&latestWakeBurstUs_, __ATOMIC_SEQ_CST); }
};

inline bool claimGovernorIdle(volatile uint32_t &idle)
{
    return __atomic_exchange_n(&idle, 0u, __ATOMIC_SEQ_CST) != 0u;
}

inline bool markGovernorTouchWake(volatile uint32_t &queued, bool claimedIdle)
{
    const bool alreadyQueued = __atomic_exchange_n(&queued, 1u, __ATOMIC_ACQ_REL) != 0u;
    // A previous touch kick may have been replaced by the idle deadline we just claimed.
    return claimedIdle || !alreadyQueued;
}

template<class QueueDelay, class KickPending>
inline bool armGovernorIdleAfterDelay(volatile uint32_t &idle, QueueDelay queueDelay, KickPending kickPending)
{
    // XNU's delayed enqueue replaces any pending immediate call. Recheck after arming.
    queueDelay();
    __atomic_store_n(&idle, 1u, __ATOMIC_SEQ_CST);
    return kickPending() && claimGovernorIdle(idle);
}

constexpr bool effectiveCpuThermalDeciC(bool cpuValid, int cpuDeciC,
                                        bool gpuValid, int gpuDeciC,
                                        int &effectiveOut)
{
    if (cpuValid) {
        effectiveOut = (gpuValid && gpuDeciC >= kGpuCrossCapEnter && gpuDeciC > cpuDeciC)
            ? gpuDeciC : cpuDeciC;
        return true;
    }
    if (gpuValid && gpuDeciC >= kGpuCrossCapEnter) {
        effectiveOut = gpuDeciC;
        return true;
    }
    return false;
}

inline int findOppByKey(const DomainInfo &dom, uint32_t key)
{
    for (unsigned i = 0; i < dom.count; ++i) {
        if (dom.opps[i].key == key) return int(i);
    }
    return -1;
}

inline uint32_t computeOppKHz(uint32_t perf, uint32_t indicativeKHz,
                              uint32_t sustainedKHz, uint32_t sustainedPerf)
{
    if (indicativeKHz) return indicativeKHz;
    if (sustainedKHz && sustainedPerf) {
        if (!perf) {
            const uint64_t floor = uint64_t(sustainedKHz) / (uint64_t(sustainedPerf) + 1ULL);
            return floor ? uint32_t(floor) : 1u;
        }
        const uint64_t scaled = (uint64_t(perf) * uint64_t(sustainedKHz) + sustainedPerf / 2u) /
            sustainedPerf;
        if (scaled && scaled <= UINT32_MAX) return uint32_t(scaled);
    }
    if (perf >= 100000u) return perf; // firmware encoded kHz directly
    return perf < UINT32_MAX ? (perf + 1u) : UINT32_MAX;
}

// Synchronous serialized SCMI Protocol 0x13 RPC over PLK110 A2P TX slot (+0x100).
class ScmiClient {
    uint32_t token_ = 0;
public:
    template<class Io>
    ScmiError call(Io &io, uint8_t msgId, const uint32_t *args, unsigned nArgs,
                   uint32_t *out, unsigned maxOut, unsigned &nOut, int32_t &remoteStatus)
    {
        nOut = 0;
        remoteStatus = 0;
        if (nArgs > kMaxReplyWords || (nArgs && !args) || (maxOut && !out))
            return ScmiError::InvalidArg;

        const uint64_t freeStart = io.nowUs();
        for (;;) {
            const uint32_t st = io.readShmem(kShmemStatusOff);
            const uint32_t fl = io.readShmem(kShmemFlagsOff);
            const infiniti_pdp::Sample s{0u, st, 0u, fl};
            if (!infiniti_pdp::txValid(s)) return ScmiError::ChannelReserved;
            if (st & kScmiError) return ScmiError::LinkError;
            if (st & kScmiFree) break;
            if (io.nowUs() - freeStart >= kRpcWaitFreeTimeoutUs)
                return ScmiError::ChannelBusyTimeout;
            io.delayUs(5);
        }

        const uint32_t token = (++token_) & 0x3ffu;
        const uint32_t header = uint32_t(msgId) | (uint32_t(kScmiProtoPerf) << 10) | (token << 18);
        io.writeShmem(kShmemStatusOff, 0u);
        io.writeShmem(kShmemFlagsOff, 0u);
        io.writeShmem(kShmemLengthOff, 4u + nArgs * 4u);
        io.writeShmem(kShmemHeaderOff, header);
        for (unsigned i = 0; i < nArgs; ++i)
            io.writeShmem(kShmemPayloadOff + i * 4u, args[i]);
        io.barrier();
        io.ringDoorbell(token | 1u);

        const uint64_t waitStart = io.nowUs();
        uint32_t st = 0;
        for (;;) {
            st = io.readShmem(kShmemStatusOff);
            if (st & (kScmiFree | kScmiError)) break;
            if (io.nowUs() - waitStart >= kRpcReplyTimeoutUs)
                return ScmiError::ReplyTimeout;
            io.delayUs(5);
        }
        io.barrier();
        if (st & kScmiError) return ScmiError::LinkError;
        if (st != kScmiFree) return ScmiError::BadHeader;
        if (io.readShmem(kShmemFlagsOff) & ~1u) return ScmiError::BadHeader;

        const uint32_t replyHeader = io.readShmem(kShmemHeaderOff);
        if ((replyHeader >> 28) || ((replyHeader >> 8) & 3u) ||
            ((replyHeader >> 10) & 0xffu) != kScmiProtoPerf)
            return ScmiError::BadHeader;
        if (replyHeader != header) return ScmiError::Unmatched;

        const uint32_t length = io.readShmem(kShmemLengthOff);
        if (length < 8u || length > kPdpSlotBytes - kShmemHeaderOff || (length & 3u))
            return ScmiError::BadLength;

        remoteStatus = static_cast<int32_t>(io.readShmem(kShmemPayloadOff));
        if (remoteStatus != 0) return ScmiError::RemoteFailure;

        const unsigned words = (length - 8u) / 4u;
        if (words > kMaxReplyWords) return ScmiError::BadLength;
        const unsigned copyCount = words < maxOut ? words : maxOut;
        for (unsigned i = 0; i < copyCount; ++i)
            out[i] = io.readShmem(kShmemPayloadOff + 4u + i * 4u);
        nOut = words;
        return ScmiError::Ok;
    }

    template<class Io>
    ScmiError getLevel(Io &io, uint32_t domain, uint32_t &keyOut, int32_t &remoteStatus)
    {
        const uint32_t args[1] = {domain};
        uint32_t out[4]{};
        unsigned nOut = 0;
        const auto rc = call(io, kMsgLevelGet, args, 1, out, 4, nOut, remoteStatus);
        if (rc != ScmiError::Ok) return rc;
        if (nOut < 1u) return ScmiError::BadLength;
        keyOut = out[0];
        return ScmiError::Ok;
    }

    template<class Io>
    ScmiError setLevel(Io &io, uint32_t domain, uint32_t key, int32_t &remoteStatus)
    {
        const uint32_t args[2] = {domain, key};
        uint32_t out[4]{};
        unsigned nOut = 0;
        return call(io, kMsgLevelSet, args, 2, out, 4, nOut, remoteStatus);
    }

    template<class Io>
    ScmiError getLimits(Io &io, uint32_t domain, uint32_t &maxKey, uint32_t &minKey,
                        int32_t &remoteStatus)
    {
        const uint32_t args[1] = {domain};
        uint32_t out[4]{};
        unsigned nOut = 0;
        const auto rc = call(io, kMsgLimitsGet, args, 1, out, 4, nOut, remoteStatus);
        if (rc != ScmiError::Ok) return rc;
        if (nOut < 2u) return ScmiError::BadLength;
        maxKey = out[0];
        minKey = out[1];
        return ScmiError::Ok;
    }

    template<class Io>
    ScmiError setLimits(Io &io, uint32_t domain, uint32_t maxKey, uint32_t minKey,
                        int32_t &remoteStatus)
    {
        const uint32_t args[3] = {domain, maxKey, minKey};
        uint32_t out[4]{};
        unsigned nOut = 0;
        return call(io, kMsgLimitsSet, args, 3, out, 4, nOut, remoteStatus);
    }

    template<class Io>
    bool discoverFastSetChannel(Io &io, uint32_t domain, FastChannelInfo &info,
                                FastChannelDiag *diag = nullptr)
    {
        info = {};
        if (diag) *diag = {};
        const uint32_t args[2] = {domain, kMsgLevelSet};
        uint32_t out[12]{};
        unsigned nOut = 0;
        int32_t st = 0;
        const auto rc = call(io, kMsgDescribeFastChannel, args, 2, out, 12, nOut, st);
        if (diag) {
            diag->fcRc = rc;
            diag->fcRemote = st;
            diag->fcNOut = nOut;
        }
        if (rc != ScmiError::Ok) return false;
        if (nOut < 5u) return false;
        const uint32_t attr = out[0];
        const uint32_t rate = out[1] & 0xfffffu;
        const uint64_t chanAddr = uint64_t(out[2]) | (uint64_t(out[3]) << 32);
        const uint32_t chanSize = out[4];
        uint64_t dbAddr = 0, dbSet = 0, dbPreserve = 0;
        if (nOut >= 11u) {
            dbAddr = uint64_t(out[5]) | (uint64_t(out[6]) << 32);
            dbSet = uint64_t(out[7]) | (uint64_t(out[8]) << 32);
            dbPreserve = uint64_t(out[9]) | (uint64_t(out[10]) << 32);
        }
        if (diag) {
            diag->fcAttr = attr;
            diag->fcRate = out[1];
            diag->fcAddr = chanAddr;
            diag->fcSize = chanSize;
            diag->fcDbAddr = dbAddr;
            diag->fcDbSet = dbSet;
            diag->fcDbKeep = dbPreserve;
        }
        // ARM DEN0056E §4.5.3.13: Bit[0]=hasDoorbell, Bits[2:1]=log2(dbWidthBytes).
        if (attr & ~7u) return false;
        if (!chanAddr || (chanAddr & 3ULL) || chanSize != sizeof(uint32_t) ||
            chanAddr >= kMaxMmioPa || chanAddr > kMaxMmioPa - chanSize ||
            rangeOverlapsPdpShmem(chanAddr, chanSize))
            return false;

        const bool hasDb = (attr & 1u) != 0;
        const uint8_t dbWidthBytes = hasDb ? static_cast<uint8_t>(1u << ((attr >> 1) & 3u)) : 0u;
        if (hasDb) {
            if (nOut < 11u) return false;
            const uint64_t dbBytes = dbWidthBytes;
            if (!dbAddr || (dbAddr & (dbBytes - 1ULL)) ||
                dbAddr >= kMaxMmioPa || dbAddr > kMaxMmioPa - dbBytes ||
                rangeOverlapsPdpShmem(dbAddr, dbBytes))
                return false;
        } else {
            dbAddr = 0;
            dbSet = 0;
            dbPreserve = 0;
        }
        info = {true, hasDb, dbWidthBytes, rate, chanAddr, chanSize, dbAddr, dbSet, dbPreserve};
        return true;
    }

    template<class Io>
    bool discoverFastGetChannel(Io &io, uint32_t domain, FastChannelInfo &info)
    {
        info = {};
        const uint32_t args[2] = {domain, kMsgLevelGet};
        uint32_t out[12]{};
        unsigned nOut = 0;
        int32_t st = 0;
        if (call(io, kMsgDescribeFastChannel, args, 2, out, 12, nOut, st) != ScmiError::Ok)
            return false;
        if (nOut < 5u) return false;
        if (out[0] != 0u) return false;
        const uint32_t rate = out[1] & 0xfffffu;
        const uint64_t chanAddr = uint64_t(out[2]) | (uint64_t(out[3]) << 32);
        const uint32_t chanSize = out[4];
        if (!chanAddr || (chanAddr & 3ULL) || chanSize != sizeof(uint32_t) ||
            chanAddr >= kMaxMmioPa || chanAddr > kMaxMmioPa - chanSize ||
            rangeOverlapsPdpShmem(chanAddr, chanSize))
            return false;
        info = {true, false, 0u, rate, chanAddr, chanSize, 0ULL, 0ULL, 0ULL};
        return true;
    }

    template<class Io>
    bool discoverLimitsChannel(Io &io, const DiscoveryResult &disc, unsigned d, ScmiLimitsChannel &info)
    {
        info = {};
        if (!disc.ok || (disc.version >> 16) != 4 || d >= kDomains) return false;
        const auto &dom = disc.domains[d];
        if (dom.domainId != d || !dom.haveLimits || !dom.supportsFast ||
            dom.mode != TransportMode::FastChannel || !dom.probeDiag.fastGetMapOk ||
            !dom.fastGet.valid || dom.fastGet.chanSize != 4 ||
            !ScmiLimitsChannel::inPage(dom.fastGet.chanAddr, 4)) return false;
        const uint32_t args[2] = {d, kMsgLimitsGet};
        uint32_t words[11]{};
        unsigned count = 0;
        int32_t status = 0;
        return call(io, kMsgDescribeFastChannel, args, 2, words, 11, count, status) == ScmiError::Ok &&
               info.decode(words, count);
    }

    template<class Io>
    DiscoveryResult discover(Io &io)
    {
        DiscoveryResult res{};
        uint32_t out[kMaxReplyWords]{};
        unsigned nOut = 0;
        int32_t st = 0;

        auto fail = [&](ScmiError err, int32_t rStatus = 0) {
            res.ok = false;
            res.error = err;
            res.remoteStatus = rStatus;
            return res;
        };

        auto rc = call(io, kMsgVersion, nullptr, 0, out, kMaxReplyWords, nOut, st);
        if (rc != ScmiError::Ok) return fail(rc, st);
        if (nOut < 1u) return fail(ScmiError::BadLength);
        res.version = out[0];
        const uint32_t major = res.version >> 16;
        if (major < 2u || major > 4u) return fail(ScmiError::Unsupported);
        const unsigned oppWidth = (major >= 4u) ? 5u : 3u;

        rc = call(io, kMsgProtocolAttributes, nullptr, 0, out, kMaxReplyWords, nOut, st);
        if (rc != ScmiError::Ok) return fail(rc, st);
        if (nOut < 1u) return fail(ScmiError::BadLength);
        res.totalDomains = out[0] & 0xffffu;
        if (res.totalDomains < kDomains) return fail(ScmiError::MissingDomain);

        for (unsigned d = 0; d < kDomains; ++d) {
            DomainInfo &dom = res.domains[d];
            dom.domainId = d;
            dom.mode = TransportMode::ObserverOnly;

            const uint32_t domArg[1] = {d};
            rc = call(io, kMsgDomainAttributes, domArg, 1, out, kMaxReplyWords, nOut, st);
            if (rc != ScmiError::Ok) return fail(rc, st);
            if (nOut < 4u) return fail(ScmiError::BadLength);
            dom.flags = out[0];
            dom.rateLimitUs = out[1] & 0xfffffu;
            dom.sustainedKHz = out[2];
            dom.sustainedPerf = out[3];
            dom.canSetLimits = (dom.flags & (1u << 31)) != 0;
            dom.canSetLevel = (dom.flags & (1u << 30)) != 0;
            dom.supportsFast = (dom.flags & (1u << 27)) != 0;
            dom.indexed = (major >= 4u) && ((dom.flags & (1u << 25)) != 0);

            unsigned expectedTotal = 0;
            for (unsigned page = 0; page < kMaxOpps; ++page) {
                const uint32_t lvArgs[2] = {d, dom.count};
                rc = call(io, kMsgDescribeLevels, lvArgs, 2, out, kMaxReplyWords, nOut, st);
                if (rc != ScmiError::Ok) return fail(rc, st);
                if (nOut < 1u) return fail(ScmiError::BadLength);
                const uint32_t hdr = out[0];
                const unsigned got = hdr & 0xfffu;
                const unsigned left = hdr >> 16;
                if (!got || (hdr & 0xf000u)) return fail(ScmiError::BadPage);
                if (nOut != 1u + got * oppWidth) return fail(ScmiError::BadLength);
                const unsigned total = dom.count + got + left;
                if (total > kMaxOpps) return fail(ScmiError::TooManyOpps);
                if (expectedTotal && total != expectedTotal) return fail(ScmiError::BadPage);
                expectedTotal = total;

                for (unsigned i = 0; i < got; ++i) {
                    const uint32_t *e = out + 1u + i * oppWidth;
                    const uint32_t perf = e[0];
                    const uint32_t latencyUs = e[2] & 0xffffu;
                    const uint32_t indicativeKHz = (oppWidth == 5u) ? e[3] : 0u;
                    const uint32_t key = dom.indexed ? e[4] : perf;
                    if (dom.count && perf <= dom.opps[dom.count - 1u].perf)
                        return fail(ScmiError::NotOrdered);
                    if (findOppByKey(dom, key) >= 0) return fail(ScmiError::DuplicateKey);
                    const uint32_t freqKHz = computeOppKHz(perf, indicativeKHz,
                                                           dom.sustainedKHz, dom.sustainedPerf);
                    if (!freqKHz) return fail(ScmiError::ZeroFreq);
                    dom.opps[dom.count++] = {key, perf, freqKHz, latencyUs};
                }
                if (left == 0u) break;
            }
            if (!dom.count || dom.count != expectedTotal) return fail(ScmiError::BadPage);

            uint32_t curKey = 0;
            rc = getLevel(io, d, curKey, st);
            if (rc != ScmiError::Ok) return fail(rc, st);
            const int curIdx = findOppByKey(dom, curKey);
            if (curIdx < 0) return fail(ScmiError::UnknownLevel);
            dom.initialIdx = unsigned(curIdx);

            dom.fwMinIdx = 0;
            dom.fwMaxIdx = dom.count - 1u;
            uint32_t limMax = 0, limMin = 0;
            if (getLimits(io, d, limMax, limMin, st) == ScmiError::Ok) {
                const int maxI = findOppByKey(dom, limMax);
                const int minI = findOppByKey(dom, limMin);
                if (maxI >= 0 && minI >= 0 && minI <= maxI) {
                    dom.haveLimits = true;
                    dom.fwMinIdx = unsigned(minI);
                    dom.fwMaxIdx = unsigned(maxI);
                }
            }

            if (dom.supportsFast) {
                // SCMI performance domains may offer FastChannels for reads
                // without advertising LEVEL_SET (Linux perf.c, init_fc).
                if (dom.canSetLevel)
                    (void)discoverFastSetChannel(io, d, dom.fastSet, &dom.fcDiag);
                (void)discoverFastGetChannel(io, d, dom.fastGet);
            }
        }

        res.ok = true;
        res.error = ScmiError::Ok;
        return res;
    }

    template<class Io, class FastOps>
    void probeDomainControl(Io &io, FastOps &fastOps, DomainInfo &dom, bool allowControl)
    {
        dom.mode = TransportMode::ObserverOnly;
        dom.probeDiag = {};
        if (!allowControl || !dom.count) return;

        const bool haveFastGet = dom.fastGet.valid && fastOps.mapGet(dom.domainId, dom.fastGet);
        dom.probeDiag.fastGetMapOk = haveFastGet;
        // Preserve readback but never rewrite limits or test an OPP when
        // firmware did not expose a writable performance level.
        if (!dom.canSetLevel || dom.initialIdx >= dom.count ||
            dom.fwMinIdx > dom.fwMaxIdx || dom.fwMaxIdx >= dom.count) return;

        int32_t st = 0;
        if (dom.canSetLimits && dom.haveLimits && dom.fwMaxIdx < dom.count - 1u) {
            const uint32_t maxKey = dom.opps[dom.count - 1u].key;
            const uint32_t minKey = dom.opps[0].key;
            const auto rc = setLimits(io, dom.domainId, maxKey, minKey, st);
            if (rc == ScmiError::Ok) {
                // A successful SET invalidates the discovery-time range. Require
                // both returned keys before issuing even a single probe vote.
                uint32_t limMax = 0, limMin = 0;
                if (getLimits(io, dom.domainId, limMax, limMin, st) != ScmiError::Ok) return;
                const int maxI = findOppByKey(dom, limMax);
                const int minI = findOppByKey(dom, limMin);
                if (minI < 0 || maxI < minI) return;
                dom.fwMinIdx = unsigned(minI);
                dom.fwMaxIdx = unsigned(maxI);
            } else if (rc != ScmiError::RemoteFailure) {
                // With no valid reply the SET may already have taken effect.
                return;
            }
        }

        const unsigned cur = dom.initialIdx, floor = dom.fwMinIdx, top = dom.fwMaxIdx;
        // LEVEL_GET can predate a narrower policy. Move directly to the
        // nearest edge when outside it, and bound partial progress as well.
        unsigned probeIdx = cur;
        if (cur < floor) probeIdx = floor;
        else if (cur > top) probeIdx = top;
        else if (cur < top) probeIdx = cur + 2u <= top ? cur + 2u : top;
        else if (cur > floor) probeIdx = cur - 1u;
        const uint32_t probeKey = dom.opps[probeIdx].key;
        dom.probeDiag.probeKey = probeKey;

        auto movedToward = [&](int gotIdx) -> bool {
            if (gotIdx < int(floor) || gotIdx > int(top) || gotIdx == int(cur)) return false;
            if (probeIdx > cur) return gotIdx > int(cur) && gotIdx <= int(probeIdx);
            if (probeIdx < cur) return gotIdx >= int(probeIdx) && gotIdx < int(cur);
            return false;
        };

        auto waitForLevel = [&](uint32_t wantKey, uint32_t rateUs,
                                bool &gotValidOut, uint32_t &gotKeyOut,
                                unsigned &resolvedIdxOut) -> bool {
            const unsigned stepUs = rateUs < 4000u ? 4000u : (rateUs > 6000u ? 6000u : rateUs);
            gotValidOut = false;
            gotKeyOut = 0u;
            int movedIdx = -1;
            uint32_t movedKey = 0u;
            for (unsigned attempt = 0; attempt < 8u; ++attempt) {
                io.delayUs(stepUs);
                uint32_t fgKey = 0u;
                if (haveFastGet && fastOps.readLevel(dom.domainId, fgKey)) {
                    gotValidOut = true;
                    gotKeyOut = fgKey;
                    if (fgKey == wantKey) {
                        resolvedIdxOut = probeIdx;
                        return true;
                    }
                    const int idx = findOppByKey(dom, fgKey);
                    if (movedToward(idx)) {
                        movedIdx = idx;
                        movedKey = fgKey;
                    }
                }
                uint32_t scmiKey = 0u;
                if (getLevel(io, dom.domainId, scmiKey, st) == ScmiError::Ok) {
                    gotValidOut = true;
                    gotKeyOut = scmiKey;
                    if (scmiKey == wantKey) {
                        resolvedIdxOut = probeIdx;
                        return true;
                    }
                    const int idx = findOppByKey(dom, scmiKey);
                    if (movedToward(idx)) {
                        movedIdx = idx;
                        movedKey = scmiKey;
                    }
                }
            }
            if (movedIdx >= 0) {
                gotValidOut = true;
                gotKeyOut = movedKey;
                resolvedIdxOut = unsigned(movedIdx);
                return true;
            }
            return false;
        };

        if (dom.fastSet.valid) {
            dom.probeDiag.fastMapOk = fastOps.map(dom.domainId, dom.fastSet);
            if (dom.probeDiag.fastMapOk &&
                fastOps.writeLevel(dom.domainId, dom.fastSet, probeKey)) {
                unsigned resolvedIdx = probeIdx;
                if (waitForLevel(probeKey, dom.fastSet.rateLimitUs,
                                 dom.probeDiag.fastGotValid, dom.probeDiag.fastGotKey,
                                 resolvedIdx)) {
                    dom.initialIdx = resolvedIdx;
                    dom.mode = TransportMode::FastChannel;
                    return;
                }
            }
        }

        if (dom.canSetLevel) {
            int32_t setSt = 0;
            const auto setRc = setLevel(io, dom.domainId, probeKey, setSt);
            dom.probeDiag.msgRc = setRc;
            dom.probeDiag.msgRemote = setSt;
            if (setRc == ScmiError::Ok) {
                unsigned resolvedIdx = probeIdx;
                if (waitForLevel(probeKey, dom.rateLimitUs,
                                 dom.probeDiag.msgGotValid, dom.probeDiag.msgGotKey,
                                 resolvedIdx)) {
                    dom.initialIdx = resolvedIdx;
                    dom.mode = TransportMode::ScmiMessage;
                    return;
                }
            }
        }
    }
};

struct CpuSample {
    uint64_t busyMach;
    uint64_t idleMach;
    bool valid;
};

struct ClusterBusy {
    unsigned peakPermille[kDomains];
    unsigned meanPermille[kDomains];
    unsigned cpuPermille[kCpus];
    unsigned validMask;
};

class CpuUtilTracker {
    CpuSample prev_[kCpus]{};
    bool primed_ = false;
public:
    void reset()
    {
        for (auto &p : prev_) p = {};
        primed_ = false;
    }

    ClusterBusy update(const CpuSample (&now)[kCpus])
    {
        ClusterBusy out{};
        if (!primed_) {
            for (unsigned c = 0; c < kCpus; ++c) prev_[c] = now[c];
            primed_ = true;
            return out;
        }
        unsigned sumPm[kDomains]{};
        unsigned validCnt[kDomains]{};
        for (unsigned c = 0; c < kCpus; ++c) {
            if (!prev_[c].valid || !now[c].valid ||
                now[c].busyMach < prev_[c].busyMach ||
                now[c].idleMach < prev_[c].idleMach) {
                prev_[c] = now[c];
                continue;
            }
            const uint64_t dBusy = now[c].busyMach - prev_[c].busyMach;
            const uint64_t dIdle = now[c].idleMach - prev_[c].idleMach;
            prev_[c] = now[c];
            if (dBusy > UINT64_MAX - dIdle) continue;
            const uint64_t total = dBusy + dIdle;
            if (!total) continue;
            const unsigned pm = dBusy >= total ? 1000u :
                unsigned((dBusy * 1000ULL + total / 2ULL) / total);
            out.cpuPermille[c] = pm;
            out.validMask |= (1u << c);
            const unsigned d = c < 6u ? 0u : 1u;
            if (pm > out.peakPermille[d]) out.peakPermille[d] = pm;
            sumPm[d] += pm;
            ++validCnt[d];
        }
        for (unsigned d = 0; d < kDomains; ++d) {
            if (validCnt[d]) {
                out.meanPermille[d] = (sumPm[d] + validCnt[d] / 2u) / validCnt[d];
            }
        }
        return out;
    }
};

// Smooth progressive TSENS soft thermal ceiling with hysteresis (deci-Celsius),
// plus 10 s hot-die decay for C1.
class ThermalCap {
    unsigned tier_[kDomains]{}; // 0=100%, 1=85%, 2=70%, 3=55%
    int lastDeciC_[kDomains]{INT32_MIN, INT32_MIN};
    int32_t lastBatCentiC_ = INT32_MIN; // Telemetry only. Never select a CPU ceiling from it.
    uint64_t c1HotSinceUs_ = 0ULL;
    bool c1HotActive_ = false;
    bool c1HotDecayed_ = false;
public:
    unsigned capPct(unsigned domain) const
    {
        if (domain >= kDomains) return 100u;
        unsigned cap = kThermalCapPct[tier_[domain]];
        if (domain == 1u) {
            if (c1HotDecayed_ && kSustainedHotDieCapPct < cap) cap = kSustainedHotDieCapPct;
        }
        return cap;
    }
    unsigned tier(unsigned domain) const { return domain < kDomains ? tier_[domain] : 0u; }
    bool sustainedHotDieDecayed() const { return c1HotDecayed_; }
    int lastDeciC(unsigned domain) const { return domain < kDomains ? lastDeciC_[domain] : INT32_MIN; }
    int32_t lastBatCentiC() const { return lastBatCentiC_; }

    unsigned update(unsigned domain, bool validReading, int deciC)
    {
        if (domain >= kDomains) return 100u;
        if (!validReading) return capPct(domain);
        lastDeciC_[domain] = deciC;
        unsigned t = tier_[domain];
        if (deciC >= kThermalTier3Enter) t = 3u;
        else if (deciC >= kThermalTier2Enter && t < 2u) t = 2u;
        else if (deciC >= kThermalTier1Enter && t < 1u) t = 1u;
        if (t == 3u && deciC < kThermalTier3Exit) t = 2u;
        if (t == 2u && deciC < kThermalTier2Exit) t = 1u;
        if (t == 1u && deciC < kThermalTier1Exit) t = 0u;
        tier_[domain] = t;
        return capPct(domain);
    }

    void updateBatteryThermal(bool validReading, int32_t batCentiC, bool fresh = true)
    {
        if (!validReading || batCentiC < -2000 || batCentiC > 9000) return;
        if (fresh || batCentiC > lastBatCentiC_) lastBatCentiC_ = batCentiC;
    }

    unsigned updateSustainedHotDie(uint64_t nowUs, bool validReading, int c1DeciC)
    {
        if (!validReading) return capPct(1u);
        if (c1DeciC < kSustainedHotDieExitDeciC) {
            c1HotActive_ = false;
            c1HotDecayed_ = false;
            c1HotSinceUs_ = 0ULL;
        } else if (c1DeciC >= kSustainedHotDieEnterDeciC) {
            if (!c1HotActive_) {
                c1HotActive_ = true;
                c1HotSinceUs_ = nowUs;
            } else if (!c1HotDecayed_ && nowUs >= c1HotSinceUs_ &&
                       (nowUs - c1HotSinceUs_) >= kSustainedHotDieUs) {
                c1HotDecayed_ = true;
            }
        } else if (c1HotActive_ && !c1HotDecayed_ && nowUs >= c1HotSinceUs_ &&
                   (nowUs - c1HotSinceUs_) >= kSustainedHotDieUs) {
            c1HotDecayed_ = true;
        }
        return capPct(1u);
    }
};

constexpr uint64_t kCpuStatusStartupIntervalUs = 30000000ULL;
constexpr unsigned kCpuStatusStartupCount = 40u;
constexpr uint64_t kCpuStatusLiveIntervalUs = 10000000ULL;
constexpr uint64_t kCpuStatusRecentUs = 2000000ULL;
constexpr uint64_t kCpuStatusWiBurstUs = 250000ULL;

// A LEVEL_GET sample belongs to the poll before any new vote in this tick.
// Count accepted samples, not elapsed OPP residency. Poll spacing is variable.
struct FastLevelWindow {
    unsigned polls = 0u;
    unsigned samples = 0u;
    uint32_t currentKHz = 0u;
    uint32_t minKHz = 0u;
    uint32_t maxKHz = 0u;

    void observe(bool accepted, const DomainInfo &info, unsigned hwIdx)
    {
        if (polls != UINT32_MAX) ++polls;
        currentKHz = accepted && hwIdx < info.count ? info.opps[hwIdx].freqKHz : 0u;
        if (!currentKHz) return;
        if (!samples || currentKHz < minKHz) minKHz = currentKHz;
        if (currentKHz > maxKHz) maxKHz = currentKHz;
        if (samples != UINT32_MAX) ++samples;
    }
};

struct CpuStatusLog {
    bool startup = false;
    bool touch = false;
    bool wi = false;
    unsigned changedCaps = 0u; // domain bitmask
    unsigned busyPct[kDomains]{};
    unsigned busyPm[kDomains]{};
    unsigned busySamples[kDomains]{}; // valid cluster samples among busyPolls
    unsigned busyPolls = 0u;
    unsigned minCapPct[kDomains]{};

    explicit operator bool() const { return startup || touch || wi || changedCaps != 0u; }
};

// Observability only: sampled by existing governor calls; never drives their scheduling.
class CpuStatusLogTracker {
    uint64_t lastTickUs_ = 0;
    uint64_t lastLogUs_ = 0;
    uint64_t lastTouchUs_ = 0;
    uint64_t lastWiNotifyUs_ = 0;
    uint64_t lastWiActivityUs_ = 0;
    uint64_t busySum_[kDomains]{};
    unsigned busySamples_[kDomains]{};
    unsigned busyPolls_ = 0;
    unsigned startupLogs_ = 0;
    unsigned lastCapPct_[kDomains]{};
    unsigned minCapPct_[kDomains]{};
    unsigned changedCaps_ = 0u;
    bool wasSleeping_ = false;

    static bool recent(uint64_t nowUs, uint64_t sinceUs, uint64_t maxAgeUs)
    {
        return sinceUs != 0ULL && nowUs - sinceUs <= maxAgeUs;
    }

    void resetCaps(const unsigned (&capPct)[kDomains])
    {
        for (unsigned d = 0; d < kDomains; ++d) lastCapPct_[d] = minCapPct_[d] = capPct[d];
        changedCaps_ = 0u;
    }

    void clearActivity()
    {
        lastTouchUs_ = lastWiNotifyUs_ = lastWiActivityUs_ = 0;
    }

public:
    constexpr explicit CpuStatusLogTracker(uint64_t nowUs = 0) : lastTickUs_(nowUs), lastLogUs_(nowUs) {}

    CpuStatusLog observe(uint64_t nowUs, bool sleeping, bool touch, uint64_t wiNotifies, bool wiMiss,
                         const unsigned (&capPct)[kDomains], const unsigned (&busyPermille)[kDomains],
                         unsigned validMask = (1u << kCpus) - 1u)
    {
        // A peak exists when at least one CPU in the cluster supplied a delta.
        constexpr unsigned cpus[kDomains]{0x3fu, 0xc0u};
        if (nowUs < lastTickUs_) {
            lastLogUs_ = nowUs;
            for (auto &sum : busySum_) sum = 0;
            for (auto &n : busySamples_) n = 0;
            busyPolls_ = 0;
            clearActivity();
            resetCaps(capPct);
        }
        lastTickUs_ = nowUs;

        CpuStatusLog out{};
        if (startupLogs_ < kCpuStatusStartupCount) {
            wasSleeping_ = sleeping;
            for (unsigned d = 0; d < kDomains; ++d) {
                if (!(validMask & cpus[d])) continue;
                busySum_[d] += busyPermille[d];
                ++busySamples_[d];
            }
            ++busyPolls_;
            if (nowUs - lastLogUs_ < kCpuStatusStartupIntervalUs) return out;
            for (unsigned d = 0; d < kDomains; ++d) {
                out.busySamples[d] = busySamples_[d];
                if (busySamples_[d]) {
                    out.busyPm[d] = static_cast<unsigned>(busySum_[d] / busySamples_[d]);
                    out.busyPct[d] = out.busyPm[d] / 10u;
                }
                busySum_[d] = 0;
                busySamples_[d] = 0;
            }
            out.busyPolls = busyPolls_;
            busyPolls_ = 0;
            ++startupLogs_;
            out.startup = true;
        } else {
            for (unsigned d = 0; d < kDomains; ++d) {
                if (lastCapPct_[d] != capPct[d]) changedCaps_ |= 1u << d;
                lastCapPct_[d] = capPct[d];
                if (capPct[d] < minCapPct_[d]) minCapPct_[d] = capPct[d];
            }
            if (sleeping) {
                wasSleeping_ = true;
                clearActivity();
                return out;
            }
            if (touch) lastTouchUs_ = nowUs;
            // The first wake drain can include WI completions from display sleep.
            if (!wasSleeping_) {
                const bool burst = wiNotifies >= 2u || (wiNotifies != 0u &&
                    recent(nowUs, lastWiNotifyUs_, kCpuStatusWiBurstUs));
                if (wiMiss || burst) lastWiActivityUs_ = nowUs;
                if (wiNotifies != 0u) lastWiNotifyUs_ = nowUs;
            }
            wasSleeping_ = false;
            if (nowUs - lastLogUs_ < kCpuStatusLiveIntervalUs) return out;
            out.touch = recent(nowUs, lastTouchUs_, kCpuStatusRecentUs);
            out.wi = recent(nowUs, lastWiActivityUs_, kCpuStatusRecentUs);
            out.changedCaps = changedCaps_;
            if (!out) return out;
            out.busyPolls = 1u;
            for (unsigned d = 0; d < kDomains; ++d) {
                if (validMask & cpus[d]) {
                    out.busySamples[d] = 1u;
                    out.busyPm[d] = busyPermille[d];
                    out.busyPct[d] = busyPermille[d] / 10u;
                }
                out.minCapPct[d] = minCapPct_[d];
            }
        }
        lastLogUs_ = nowUs;
        resetCaps(capPct);
        return out;
    }
};

struct IopmThermalOutput {
    uint32_t warnLevel;    // strictly {0, 5, 10}
    uint32_t cpuSpeedPct;  // {100, 85, 70, 55}
    bool shouldDispatch;
    bool warnChanged;
    bool speedChanged;
};

// Q8 unbiased EMA (tau = 3.2 s) + hysteresis + 1 s / 2 s confirm window +
// 5 s / 8 s asymmetric rate limit; independent warnChanged / speedChanged flags.
class IopmThermalTracker {
    unsigned level_ = 0u;       // 0=normal(0,100%), 1=danger(5,85%), 2=critical(10,70%), 3=tier3(10,55%)
    unsigned pendingLevel_ = 0u;
    uint64_t pendingSinceUs_ = 0ULL;
    bool pendingActive_ = false;

    int64_t emaQ8_ = 0;
    uint64_t lastSampleUs_ = 0ULL;
    bool emaPrimed_ = false;

    uint32_t lastWarn_ = 0u;
    uint32_t lastSpeed_ = 100u;
    uint64_t lastDispatchUs_ = 0ULL;
    bool hasDispatched_ = false;
    // One governor producer and a coalescing thread_call consumer.
    uint32_t pendingNotification_ = 0u;
    static constexpr uint32_t warnBit = 1u << 16;
    static constexpr uint32_t speedBit = 1u << 17;

    static int roundQ8ToDeciC(int64_t q8)
    {
        return static_cast<int>(q8 >= 0 ? ((q8 + 128) >> 8) : -(((-q8) + 128) >> 8));
    }

public:
    uint32_t warnLevel() const
    {
        return level_ >= 2u ? 10u : (level_ == 1u ? 5u : 0u);
    }

    uint32_t speedPct() const
    {
        return level_ >= 3u ? 55u : (level_ == 2u ? 70u : (level_ == 1u ? 85u : 100u));
    }

    int filteredDeciC() const
    {
        return emaPrimed_ ? roundQ8ToDeciC(emaQ8_) : INT32_MIN;
    }

    IopmThermalOutput evaluate(uint64_t nowUs, bool validTemp, int maxDeciC, bool complete = true)
    {
        // An incomplete scan cannot confirm a pending cooldown, lower the
        // filtered temperature or flush a previously rate-limited decrease.
        if (!complete && pendingLevel_ < level_) pendingActive_ = false;
        if (validTemp) {
            int64_t targetQ8 = static_cast<int64_t>(maxDeciC) * 256;
            if (!complete && emaPrimed_ && targetQ8 < emaQ8_) targetQ8 = emaQ8_;
            if (!emaPrimed_) {
                emaQ8_ = targetQ8;
                lastSampleUs_ = nowUs;
                emaPrimed_ = true;
            } else {
                const uint64_t dtUs = (nowUs >= lastSampleUs_) ? (nowUs - lastSampleUs_) : 0ULL;
                lastSampleUs_ = nowUs;
                if (dtUs > 0ULL) {
                    uint64_t alphaQ8 = 256ULL;
                    if (dtUs < kIopmEmaTauUs) {
                        alphaQ8 = (dtUs * 256ULL + (kIopmEmaTauUs / 2ULL)) / kIopmEmaTauUs;
                        if (alphaQ8 < 1ULL) alphaQ8 = 1ULL;
                        if (alphaQ8 > 256ULL) alphaQ8 = 256ULL;
                    }
                    const int64_t diff = targetQ8 - emaQ8_;
                    const int64_t prod = diff * static_cast<int64_t>(alphaQ8);
                    const int64_t step = prod >= 0 ? ((prod + 128) >> 8) : -(((-prod) + 128) >> 8);
                    emaQ8_ += step;
                }
            }

            const int filt = roundQ8ToDeciC(emaQ8_);
            unsigned cand = level_;
            if (filt >= kThermalTier3Enter) cand = 3u;
            else if (filt >= kIopmWarn10EnterDeciC && cand < 2u) cand = 2u;
            else if (filt >= kIopmWarn5EnterDeciC && cand < 1u) cand = 1u;
            if (cand == 3u && filt < kThermalTier3Exit) cand = 2u;
            if (cand == 2u && filt < kIopmWarn10ExitDeciC) cand = 1u;
            if (cand == 1u && filt < kIopmWarn5ExitDeciC) cand = 0u;

            if (!complete && cand < level_) cand = level_;
            const unsigned stepCand = (cand > level_) ? (level_ + 1u)
                                    : (cand < level_ ? (level_ - 1u) : level_);

            if (stepCand == level_) {
                pendingActive_ = false;
                pendingLevel_ = level_;
                pendingSinceUs_ = 0ULL;
            } else {
                const bool escalating = (stepCand > level_);
                const uint64_t confirmUs = escalating ? kIopmConfirmUpUs : kIopmConfirmDownUs;
                if (!pendingActive_ || pendingLevel_ != stepCand) {
                    pendingActive_ = true;
                    pendingLevel_ = stepCand;
                    pendingSinceUs_ = nowUs;
                } else if (nowUs >= pendingSinceUs_ && (nowUs - pendingSinceUs_) >= confirmUs) {
                    level_ = stepCand;
                    pendingActive_ = false;
                    pendingLevel_ = stepCand;
                    pendingSinceUs_ = 0ULL;
                }
            }
        }

        const uint32_t warn = warnLevel();
        const uint32_t speed = speedPct();
        const bool warnChanged = !hasDispatched_ || (warn != lastWarn_);
        const bool speedChanged = !hasDispatched_ || (speed != lastSpeed_);
        const bool anyChanged = warnChanged || speedChanged;
        const bool escalating = hasDispatched_ && (warn > lastWarn_ || speed < lastSpeed_);
        const uint64_t minGap = escalating ? kIopmRateLimitUpUs : kIopmRateLimitDownUs;
        const bool rateOk = !hasDispatched_ ||
            (nowUs >= lastDispatchUs_ && (nowUs - lastDispatchUs_) >= minGap);
        const bool dispatch = validTemp && anyChanged && rateOk &&
            (complete || !hasDispatched_ || escalating);
        return {warn, speed, dispatch, dispatch && warnChanged, dispatch && speedChanged};
    }

    void recordDispatched(uint64_t nowUs, uint32_t warn, uint32_t speed)
    {
        lastWarn_ = warn;
        lastSpeed_ = speed;
        lastDispatchUs_ = nowUs;
        hasDispatched_ = true;
    }

    // Always honor outstanding battery/die pressure, even when only the die
    // tracker changed. Do not publish an unconfirmed or rate-limited speed.
    void queueNotification(uint64_t nowUs, const IopmThermalOutput &die,
                           uint32_t pressure, bool pressureChanged)
    {
        if (!die.shouldDispatch && !pressureChanged) return;
        if (die.shouldDispatch) recordDispatched(nowUs, die.warnLevel, die.cpuSpeedPct);
        const uint32_t floor = thermalPressureToSafeIopmWarn(pressure);
        const uint32_t warn = floor > lastWarn_ ? floor : lastWarn_;
        const uint32_t packed = warn | (lastSpeed_ << 8) |
            (die.warnChanged || pressureChanged ? warnBit : 0u) |
            (die.speedChanged ? speedBit : 0u);
        // Keep both pending change bits until consumed. Each value is the
        // latest approved one, so the callback never resends an older level.
        uint32_t prev = __atomic_load_n(&pendingNotification_, __ATOMIC_RELAXED);
        while (!__atomic_compare_exchange_n(&pendingNotification_, &prev,
                                             packed | (prev & (warnBit | speedBit)),
                                             true, __ATOMIC_RELEASE, __ATOMIC_RELAXED)) {}
    }

    IopmThermalOutput takeNotification()
    {
        const uint32_t value = __atomic_exchange_n(&pendingNotification_, 0u, __ATOMIC_ACQUIRE);
        return {value & 0xffu, (value >> 8) & 0xffu, value != 0u,
                (value & warnBit) != 0u, (value & speedBit) != 0u};
    }
};

class CpuBcmTracker {
    unsigned curTier_ = 0u;
    bool synced_ = false;
    bool downPending_ = false;
    uint64_t downSinceUs_ = 0ULL;
    unsigned maxWantDown_ = 0u;
    uint32_t commits_ = 0u;
    uint32_t unvotes_ = 0u;
public:
    unsigned currentTier() const { return curTier_; }
    uint32_t commits() const { return commits_; }
    uint32_t unvotes() const { return unvotes_; }

    static unsigned targetTierFor(bool displaySleeping, bool allIdle,
                                  unsigned c0FreqPct, unsigned c1FreqPct,
                                  bool activeLoad, bool renderActive = false,
                                  unsigned smoothedBusy = 1000u, bool touchActive = true)
    {
        if (displaySleeping) return 0u;
        if (allIdle && !renderActive) return 0u;
        const unsigned peak = c0FreqPct > c1FreqPct ? c0FreqPct : c1FreqPct;
        unsigned tier = 0u;
        if (peak >= 90u && smoothedBusy >= kCpuBcmHighTierMinBusy) tier = 4u;
        else if (peak >= 72u && smoothedBusy >= kCpuBcmHighTierMinBusy) tier = 3u;
        else if (peak >= 52u) tier = 2u;
        else if (peak >= 35u || activeLoad) tier = 1u;
        const bool allowRenderFloor =
            renderActive && (touchActive || smoothedBusy >= kCpuBcmQuietRenderMinBusy);
        if (allowRenderFloor && tier < kCpuBcmRenderMinTier) tier = kCpuBcmRenderMinTier;
        return tier;
    }

    bool evaluate(uint64_t nowUs, bool displaySleeping, bool allIdle,
                  unsigned c0FreqPct, unsigned c1FreqPct, bool activeLoad,
                  unsigned &targetTierOut, bool renderActive = false,
                  unsigned smoothedBusy = 1000u, bool touchActive = true)
    {
        const unsigned want = targetTierFor(displaySleeping, allIdle, c0FreqPct, c1FreqPct,
                                            activeLoad, renderActive, smoothedBusy, touchActive);
        targetTierOut = curTier_;
        if (!synced_) {
            if (want > 0u) {
                downPending_ = false;
                targetTierOut = want;
                return true;
            }
            return false;
        }
        if (want > curTier_) {
            // Step up immediately.
            downPending_ = false;
            targetTierOut = want;
            return true;
        }
        if (want == curTier_) {
            downPending_ = false;
            return false;
        }
        // want < curTier_
        if (displaySleeping) {
            // Immediate unvote on display sleep (0 ms wait).
            downPending_ = false;
            targetTierOut = 0u;
            return true;
        }
        if (!downPending_) {
            downPending_ = true;
            downSinceUs_ = nowUs;
            maxWantDown_ = want;
            return false;
        }
        if (want > maxWantDown_) maxWantDown_ = want;
        if (nowUs >= downSinceUs_ && (nowUs - downSinceUs_) >= kCpuBcmDownHysteresisUs) {
            downPending_ = false;
            if (maxWantDown_ < curTier_) {
                targetTierOut = maxWantDown_;
                return true;
            }
        }
        return false;
    }

    void recordCommitted(unsigned tier)
    {
        curTier_ = tier > kCpuBcmActiveTiers ? kCpuBcmActiveTiers : tier;
        synced_ = true;
        downPending_ = false;
        ++commits_;
        if (curTier_ == 0u) ++unvotes_;
    }
};

// Work Interval snapshot fed from InfinitiMiniClpc into Governor::step().
struct WorkIntervalSnapshot {
    bool valid = false;
    uint64_t caRenderLastUs = 0;
    uint32_t caRenderPeakPermille = 0;
    uint32_t caRenderMissDelta = 0;
    uint32_t caRenderNotifyDelta = 0;
    uint64_t caClientLastUs = 0;
    uint32_t caClientPeakPermille = 0;
    uint32_t caClientMissDelta = 0;
    uint32_t caClientNotifyDelta = 0;
    uint64_t audioLastUs = 0;
    uint32_t audioPeakPermille = 0;
    uint32_t audioMissDelta = 0;
    uint32_t audioNotifyDelta = 0;
    uint32_t rtRunnableLatUs = 0;
    uint32_t normalRunnableLatUs = 0;
};

// Independent DVFS governor policy engine (zero OS/MMIO dependencies).
struct DomainGovState {
    DomainInfo info;
    unsigned curIdx;
    unsigned hwIdx;
    bool hwValid;
    bool lmhClamped;
    uint32_t lmhClampEvents;
    unsigned downCount;
    unsigned maxWantDown;
    unsigned highLoadCount;
    uint64_t lastSetUs;
    bool hasSet;
    uint32_t changes;
    uint32_t consecutiveErrors;
    uint32_t totalErrors;
};

// Per-domain sustained compute-burst bridge: prevents premature 32 ms drop during
// continuous compute and bridges 250 ms inter-workload gaps without cross-domain lock-in.
class ComputeBurstTracker {
    struct DomainState {
        uint64_t lastUs = 0ULL;
        uint64_t hiUs = 0ULL;
        uint64_t loUs = 0ULL;
        uint64_t sustUs = 0ULL;
        unsigned prevRawBusy = 0u;
        bool active = false;
        bool sustained = false;
        bool hasPrev = false;
        uint32_t activations = 0u;
        uint32_t sustainedBridges = 0u;
    };
    DomainState dom_[kDomains]{};
public:
    bool active(unsigned d) const { return d < kDomains ? dom_[d].active : false; }
    bool active() const { return dom_[0].active || dom_[1].active; }
    bool sustained(unsigned d) const { return d < kDomains ? dom_[d].sustained : false; }
    bool sustained() const { return dom_[0].sustained || dom_[1].sustained; }
    uint32_t activations(unsigned d) const { return d < kDomains ? dom_[d].activations : 0u; }
    uint32_t activations() const { return dom_[0].activations + dom_[1].activations; }
    uint32_t sustainedBridges(unsigned d) const { return d < kDomains ? dom_[d].sustainedBridges : 0u; }
    uint32_t sustainedBridges() const { return dom_[0].sustainedBridges + dom_[1].sustainedBridges; }

    bool update(unsigned d, uint64_t nowUs, bool displaySleeping,
                unsigned rawBusy, unsigned meanBusy, unsigned smoothedBusy,
                bool touchActive = false)
    {
        if (d >= kDomains) return false;
        auto &st = dom_[d];
        if (displaySleeping) {
            st.hiUs = st.loUs = st.sustUs = 0ULL;
            st.prevRawBusy = 0u;
            st.active = false;
            st.sustained = false;
            st.lastUs = nowUs;
            st.hasPrev = true;
            return false;
        }
        uint64_t dtUs = kActivePollUs;
        if (st.hasPrev) {
            dtUs = (nowUs > st.lastUs) ? (nowUs - st.lastUs) : 0ULL;
            if (dtUs > 60000000ULL) dtUs = 60000000ULL;
        }
        st.lastUs = nowUs;
        st.hasPrev = true;

        const uint64_t armDtUs = dtUs > kActivePollUs ? kActivePollUs : dtUs;
        const bool c0ConcurrencyOk = (d != 0u) || touchActive || (meanBusy >= kC0BurstMinMeanPermille);
        const bool sat = c0ConcurrencyOk && (rawBusy >= kComputeBurstArmBusyPermille[d]);
        const bool consecutivePeak = (dtUs <= 2ULL * kActivePollUs) &&
            (rawBusy >= kComputeBurstKeepBusyPermille) &&
            (st.prevRawBusy >= kComputeBurstKeepBusyPermille);
        const bool keep = c0ConcurrencyOk &&
                          ((meanBusy >= kComputeBurstKeepMeanPermille) ||
                           (smoothedBusy >= kComputeBurstKeepSmoothedPermille) ||
                           consecutivePeak);
        st.prevRawBusy = rawBusy;

        if (!st.active) {
            st.sustUs = 0ULL;
            st.sustained = false;
            if (sat) {
                st.hiUs = (st.hiUs <= UINT64_MAX - armDtUs) ? (st.hiUs + armDtUs) : UINT64_MAX;
                if (st.hiUs >= kComputeBurstArmUs) {
                    st.active = true;
                    st.loUs = 0ULL;
                    st.sustUs = st.hiUs;
                    ++st.activations;
                    if (st.sustUs >= kComputeBurstSustArmUs) {
                        st.sustained = true;
                        ++st.sustainedBridges;
                    }
                }
            } else {
                st.hiUs = 0ULL;
            }
        } else {
            if (keep) {
                st.loUs = 0ULL;
                st.sustUs = (st.sustUs <= UINT64_MAX - armDtUs) ? (st.sustUs + armDtUs) : UINT64_MAX;
                if (!st.sustained && st.sustUs >= kComputeBurstSustArmUs) {
                    st.sustained = true;
                    ++st.sustainedBridges;
                }
            } else {
                const uint64_t relUs = st.sustained ? kComputeBurstSustRelUs : kComputeBurstShortRelUs;
                st.loUs = (st.loUs <= UINT64_MAX - dtUs) ? (st.loUs + dtUs) : UINT64_MAX;
                if (st.loUs >= relUs) {
                    st.active = false;
                    st.sustained = false;
                    st.hiUs = 0ULL;
                    st.loUs = 0ULL;
                    st.sustUs = 0ULL;
                }
            }
        }
        return st.active;
    }
};

struct StepOutput {
    bool setRequested[kDomains];
    unsigned targetIdx[kDomains];
    uint32_t targetKey[kDomains];
    bool touchBoostActive;
    bool frameBoostActive;
    bool wiBoostActive;
    bool renderActive;
    bool latBoostActive;
    bool computeBurstActive;
    bool computeBurstDomainActive[kDomains];
    bool bootEscortActive;
    bool allIdle;
    uint64_t nextDelayUs;
};

class Governor {
    DomainGovState dom_[kDomains]{};
    ThermalCap thermal_{};
    ScmiCeiling firmwareLimits_[kDomains]{};
    infiniti_odm::GlobalPolicy odm_{};
    infiniti_odm::PrimeTrip primeTrip_{};
    ComputeBurstTracker computeBurst_{};
    unsigned smoothedBusyPermille_[kDomains]{};
    uint64_t initUs_ = 0;
    uint64_t touchBoostUntilUs_ = 0;
    uint64_t frameBoostUntilUs_ = 0;
    uint64_t lastTouchCount_ = 0;
    uint64_t lastFrameBurstUs_ = 0;
    uint64_t lastWiCaNotifyUs_ = 0;
    uint64_t wiRenderStreamUntilUs_ = 0;
    uint32_t touchBoostEvents_ = 0;
    uint32_t frameBoostEvents_ = 0;
    uint32_t wiBoostEvents_ = 0;
    uint32_t wiMissEvents_ = 0;
    uint32_t rtLatBoostEvents_ = 0;
    uint32_t normalLatBoostEvents_ = 0;
    uint32_t idleStreak_ = 0;
    bool prevBoostActive_ = false;
    bool prevWiBoostActive_ = false;
    bool bootEscortDone_ = false;
    bool initialized_ = false;

    static unsigned thermalCeilingIdx(const DomainInfo &info, unsigned capPct,
                                      const infiniti_odm::Limits *odm = nullptr)
    {
        if (!info.count) return 0u;
        const unsigned top = info.fwMaxIdx < info.count ? info.fwMaxIdx : (info.count - 1u);
        const uint32_t maxKHz = info.opps[info.count - 1u].freqKHz;
        // Background quiet caps are workload policy, not thermal requests.
        const uint64_t capKHz = odm ? infiniti_odm::cpuBudget(info.domainId, maxKHz, capPct, *odm)
                                    : uint64_t(maxKHz) * capPct / 100;
        if (capKHz >= info.opps[top].freqKHz) return top;
        unsigned best = 0u;
        for (unsigned i = 0; i <= top; ++i) {
            if (info.opps[i].freqKHz <= capKHz) best = i;
            else break;
        }
        return best;
    }

    static unsigned floorIdxForPct(const DomainInfo &info, unsigned pct, unsigned maxAllowed)
    {
        if (!info.count || !pct) return 0u;
        const uint64_t maxKHz = info.opps[info.count - 1u].freqKHz;
        const uint64_t targetKHz = (maxKHz * uint64_t(pct) + 99ULL) / 100ULL;
        for (unsigned i = 0; i <= maxAllowed; ++i) {
            if (info.opps[i].freqKHz >= targetKHz) return i;
        }
        return maxAllowed;
    }

    static unsigned oppIdxForKHz(const DomainInfo &info, uint64_t needKHz,
                                 unsigned minAllowed, unsigned maxAllowed)
    {
        unsigned idx = minAllowed;
        while (idx < maxAllowed && info.opps[idx].freqKHz < needKHz) ++idx;
        return idx;
    }

    static unsigned effectiveRateLimitUs(const DomainInfo &info)
    {
        if (info.mode == TransportMode::FastChannel && info.fastSet.valid && info.fastSet.rateLimitUs)
            return info.fastSet.rateLimitUs;
        return info.rateLimitUs;
    }

public:
    void init(const DiscoveryResult &disc, uint64_t nowUs,
              uint64_t initialTouchCount = 0, uint64_t initialFrameBurstUs = 0)
    {
        *this = {};
        if (!disc.ok) return;
        for (unsigned d = 0; d < kDomains; ++d) {
            dom_[d].info = disc.domains[d];
            dom_[d].curIdx = disc.domains[d].initialIdx;
            dom_[d].hwIdx = disc.domains[d].initialIdx;
            dom_[d].hwValid = false;
            dom_[d].lmhClamped = false;
            dom_[d].lastSetUs = nowUs;
            dom_[d].hasSet = false;
        }
        initUs_ = nowUs;
        lastTouchCount_ = initialTouchCount;
        lastFrameBurstUs_ = initialFrameBurstUs;
        bootEscortDone_ = false;
        initialized_ = true;
    }

    bool ready() const { return initialized_; }
    const DomainGovState &domain(unsigned d) const { return dom_[d]; }
    const ThermalCap &thermal() const { return thermal_; }
    void refreshOdmPolicy() { odm_.refresh(); }
    const infiniti_odm::GlobalPolicy &odmPolicy() const { return odm_; }
    bool primePauseRequested() const { return primeTrip_.paused || odm_.limits().parkC1; }
    const ScmiCeiling &firmwareLimit(unsigned d) const { return firmwareLimits_[d]; }

    template<class Read>
    void observeFirmwareLimits(unsigned d, uint64_t nowUs, unsigned rateUs, Read read)
    {
        if (!initialized_ || d >= kDomains || !dom_[d].info.count) return;
        firmwareLimits_[d].sample(nowUs, rateUs, read, [&](uint32_t key) {
            return findOppByKey(dom_[d].info, key);
        });
    }

    unsigned thermalIndex(unsigned d, uint64_t /*nowUs*/) const
    {
        if (d >= kDomains) return 0;
        const auto &info = dom_[d].info;
        if (!info.count) return 0;
        const auto &limits = odm_.limits();
        return firmwareLimits_[d].bound(thermalCeilingIdx(info, thermal_.capPct(d), &limits));
    }

    // This percentage is derived from the OPP for diagnostics only.
    unsigned ceilingPct(unsigned d, uint64_t nowUs) const
    {
        if (d >= kDomains || !dom_[d].info.count) return 0;
        const auto &info = dom_[d].info;
        const uint32_t top = info.opps[info.count - 1].freqKHz;
        return top ? unsigned(uint64_t(info.opps[thermalIndex(d, nowUs)].freqKHz) * 100 / top) : 0;
    }
    const ComputeBurstTracker &computeBurst() const { return computeBurst_; }
    uint32_t touchBoostEvents() const { return touchBoostEvents_; }
    uint32_t frameBoostEvents() const { return frameBoostEvents_; }
    uint32_t wiBoostEvents() const { return wiBoostEvents_; }
    uint32_t wiMissEvents() const { return wiMissEvents_; }
    uint32_t rtLatBoostEvents() const { return rtLatBoostEvents_; }
    uint32_t normalLatBoostEvents() const { return normalLatBoostEvents_; }
    uint32_t idleStreak() const { return idleStreak_; }
    bool bootEscortDone() const { return bootEscortDone_; }
    unsigned smoothedBusyPermille(unsigned d) const { return d < kDomains ? smoothedBusyPermille_[d] : 0u; }

    bool touchFloorMet(uint64_t nowUs, bool displaySleeping) const
    {
        if (!initialized_ || displaySleeping || nowUs >= touchBoostUntilUs_) return false;
        for (unsigned d = 0; d < kDomains; ++d) {
            const auto &st = dom_[d];
            if (st.info.mode == TransportMode::ObserverOnly || !st.info.count) continue;
            const unsigned minAllowed = st.info.fwMinIdx < st.info.count ? st.info.fwMinIdx : 0u;
            unsigned maxAllowed = thermalIndex(d, nowUs);
            if (maxAllowed < minAllowed) return false; // no feasible touch floor
            unsigned wantIdx = floorIdxForPct(st.info, kTouchFloorPct[d], maxAllowed);
            if (wantIdx < minAllowed) wantIdx = minAllowed;
            if (st.curIdx < wantIdx) return false;
        }
        return true;
    }

    unsigned effectiveFreqPct(unsigned d) const
    {
        if (d >= kDomains || !dom_[d].info.count) return 0u;
        const auto &st = dom_[d];
        const unsigned effIdx = (st.hwValid && st.hwIdx < st.curIdx) ? st.hwIdx : st.curIdx;
        const uint64_t maxKHz = st.info.opps[st.info.count - 1u].freqKHz;
        if (!maxKHz) return 0u;
        const uint64_t curKHz = st.info.opps[effIdx < st.info.count ? effIdx : (st.info.count - 1u)].freqKHz;
        return static_cast<unsigned>((curKHz * 100ULL + maxKHz / 2ULL) / maxKHz);
    }

    uint32_t effectiveFreqKHz(unsigned d) const
    {
        if (d >= kDomains || !dom_[d].info.count) return 0u;
        const auto &st = dom_[d];
        const unsigned effIdx = (st.hwValid && st.hwIdx < st.curIdx) ? st.hwIdx : st.curIdx;
        return st.info.opps[effIdx < st.info.count ? effIdx : (st.info.count - 1u)].freqKHz;
    }

    void setDomainMode(unsigned d, TransportMode mode)
    {
        if (d < kDomains) dom_[d].info.mode = mode;
    }

    void syncHardwareIdx(unsigned d, unsigned idx)
    {
        if (d < kDomains && idx < dom_[d].info.count) {
            dom_[d].curIdx = idx;
            dom_[d].hwIdx = idx;
            dom_[d].lmhClamped = false;
        }
    }

    // Zero-overhead 8 ms fastGet effective frequency observation with 4 ms settle window.
    // Detects LMh silicon clamping without overwriting curIdx (prevents doorbell storm
    // and enables proportional anti-windup in step()).
    bool observeHardwareLevel(unsigned d, uint32_t hwKey, uint64_t nowUs)
    {
        if (!initialized_ || d >= kDomains) return false;
        auto &st = dom_[d];
        const int idx = findOppByKey(st.info, hwKey);
        if (idx < 0) return false;
        if (st.hasSet && nowUs >= st.lastSetUs && (nowUs - st.lastSetUs) < kFastGetSettleUs) {
            return false;
        }
        const unsigned uIdx = static_cast<unsigned>(idx);
        st.hwIdx = uIdx;
        st.hwValid = true;
        if (uIdx < st.curIdx) {
            if (!st.lmhClamped) ++st.lmhClampEvents;
            st.lmhClamped = true;
        } else {
            st.lmhClamped = false;
            if (uIdx > st.curIdx) {
                // External agent or firmware moved clock above our last vote; track truth.
                st.curIdx = uIdx;
            }
        }
        return true;
    }

    void updateDieThermal(uint64_t nowUs, const infiniti_tsens::Readings &scan)
    {
        primeTrip_.update(scan.group[1].deciC, scan.group[1].complete);
        const auto gpu = scan.group[infiniti_tsens::gpuBank];
        const bool gpuBound = infiniti_tsens::bankCount(scan.binding) > infiniti_tsens::gpuBank;
        for (unsigned d = 0; d < kDomains; ++d) {
            const auto cpu = scan.group[d];
            // GPU heat can cap either CPU domain. Require all contributing
            // banks before lowering an existing effective temperature.
            infiniti_tsens::Peak effective{INT32_MIN, cpu.complete && (!gpuBound || gpu.complete)};
            if (effectiveCpuThermalDeciC(cpu.present(), cpu.deciC, gpu.present(), gpu.deciC,
                                         effective.deciC) && effective.mayUpdate(thermal_.lastDeciC(d)))
                updateThermal(d, true, effective.deciC);
        }
        const auto c1 = scan.group[1];
        if (c1.complete || c1.deciC >= kSustainedHotDieEnterDeciC)
            updateSustainedHotDie(nowUs, true, c1.deciC);
    }

    void updateThermal(unsigned d, bool valid, int deciC)
    {
        (void)thermal_.update(d, valid, deciC);
    }

    void updateBatteryThermal(bool valid, int32_t batCentiC, bool fresh = true)
    {
        thermal_.updateBatteryThermal(valid, batCentiC, fresh);
    }

    void updateSustainedHotDie(uint64_t nowUs, bool valid, int c1DeciC)
    {
        (void)thermal_.updateSustainedHotDie(nowUs, valid, c1DeciC);
    }

    StepOutput step(uint64_t nowUs, const unsigned (&busyPermille)[kDomains],
                    uint64_t touchCount, uint64_t frameBurstUs,
                    uint32_t retiredSwaps = kBootEscortMaxSwaps,
                    bool displaySleeping = false,
                    const unsigned *meanPermille = nullptr,
                    const WorkIntervalSnapshot *wi = nullptr)
    {
        StepOutput out{};
        out.nextDelayUs = displaySleeping ? kSleepPollUs : kIdlePollUs;
        if (!initialized_) return out;

        if (!bootEscortDone_) {
            const uint64_t elapsedUs = (nowUs >= initUs_) ? (nowUs - initUs_) : 0ULL;
            if (retiredSwaps >= kBootEscortMaxSwaps || elapsedUs >= kBootEscortMaxUs) {
                bootEscortDone_ = true;
            }
        }
        const bool tempSafeForEscort =
            thermal_.lastDeciC(0) < kBootEscortMaxDeciC &&
            thermal_.lastDeciC(1) < kBootEscortMaxDeciC;
        const bool bootEscort = !displaySleeping && !bootEscortDone_ && tempSafeForEscort;
        out.bootEscortActive = bootEscort;

        if (displaySleeping) {
            touchBoostUntilUs_ = 0ULL;
            frameBoostUntilUs_ = 0ULL;
            lastWiCaNotifyUs_ = 0ULL;
            wiRenderStreamUntilUs_ = 0ULL;
            lastTouchCount_ = touchCount;
            if (frameBurstUs > lastFrameBurstUs_) lastFrameBurstUs_ = frameBurstUs;
        } else {
            if (touchCount != lastTouchCount_) {
                lastTouchCount_ = touchCount;
                if (nowUs >= touchBoostUntilUs_) ++touchBoostEvents_;
                touchBoostUntilUs_ = (nowUs <= UINT64_MAX - kTouchBoostUs) ?
                    (nowUs + kTouchBoostUs) : UINT64_MAX;
            }
            if (frameBurstUs > lastFrameBurstUs_ && frameBurstUs <= nowUs) {
                lastFrameBurstUs_ = frameBurstUs;
                if (nowUs - frameBurstUs < kFrameBoostUs) {
                    if (nowUs >= frameBoostUntilUs_) ++frameBoostEvents_;
                    frameBoostUntilUs_ = (frameBurstUs <= UINT64_MAX - kFrameBoostUs) ?
                        (frameBurstUs + kFrameBoostUs) : UINT64_MAX;
                }
            }
        }

        // Work Interval & runnable latency closed-loop state (40 ms freshness).
        bool wiRenderActive = false;
        bool wiAudioActive = false;
        bool rtLatHigh = false;
        bool normalLatHigh = false;
        uint32_t wiCaPeakPm = 0u;
        uint32_t wiCaMiss = 0u;
        uint32_t wiAudioMiss = 0u;
        if (!displaySleeping && wi && wi->valid) {
            const bool renderFresh = wi->caRenderLastUs != 0ULL &&
                (nowUs <= wi->caRenderLastUs || (nowUs - wi->caRenderLastUs) <= kWiFreshUs);
            const bool clientFresh = wi->caClientLastUs != 0ULL &&
                (nowUs <= wi->caClientLastUs || (nowUs - wi->caClientLastUs) <= kWiFreshUs);
            const bool audioFresh = wi->audioLastUs != 0ULL &&
                (nowUs <= wi->audioLastUs || (nowUs - wi->audioLastUs) <= kWiFreshUs);
            if (renderFresh && wi->caRenderPeakPermille > wiCaPeakPm) wiCaPeakPm = wi->caRenderPeakPermille;
            if (clientFresh && wi->caClientPeakPermille > wiCaPeakPm) wiCaPeakPm = wi->caClientPeakPermille;
            if (renderFresh || wi->caRenderMissDelta > 0u) wiCaMiss += wi->caRenderMissDelta;
            if (clientFresh || wi->caClientMissDelta > 0u) wiCaMiss += wi->caClientMissDelta;
            if (audioFresh || wi->audioMissDelta > 0u) wiAudioMiss = wi->audioMissDelta;
            wiRenderActive = (wiCaPeakPm > kWiTargetUtilPermille) || (wiCaMiss > 0u);
            wiAudioActive = audioFresh &&
                (wi->audioPeakPermille >= 400u || wiAudioMiss > 0u || wi->audioNotifyDelta > 0u);
            if (wiRenderActive && !prevWiBoostActive_) ++wiBoostEvents_;
            if (wiCaMiss > 0u) wiMissEvents_ += wiCaMiss;

            const uint64_t newestCaUs =
                wi->caRenderLastUs > wi->caClientLastUs ? wi->caRenderLastUs : wi->caClientLastUs;
            const uint32_t caNotifyDelta = wi->caRenderNotifyDelta + wi->caClientNotifyDelta;
            if ((renderFresh || clientFresh) && newestCaUs != 0ULL) {
                if (caNotifyDelta >= 2u ||
                    (lastWiCaNotifyUs_ != 0ULL && newestCaUs > lastWiCaNotifyUs_ &&
                     (newestCaUs - lastWiCaNotifyUs_) <= kWiFreshUs)) {
                    wiRenderStreamUntilUs_ = (nowUs <= UINT64_MAX - kWiFreshUs) ?
                        (nowUs + kWiFreshUs) : UINT64_MAX;
                }
                if (newestCaUs > lastWiCaNotifyUs_) lastWiCaNotifyUs_ = newestCaUs;
            }

            rtLatHigh = (wi->rtRunnableLatUs > kRtRunnableLatBoostUs);
            normalLatHigh = (wi->normalRunnableLatUs > kNormalRunnableLatBoostUs);
            if (rtLatHigh) ++rtLatBoostEvents_;
            if (normalLatHigh) ++normalLatBoostEvents_;
        }
        const bool wiBoostActive = wiRenderActive || wiAudioActive;
        const bool wiJustExpired = prevWiBoostActive_ && !wiBoostActive;
        prevWiBoostActive_ = wiBoostActive;

        const bool touchActive = !displaySleeping && (nowUs < touchBoostUntilUs_);
        const bool frameActive = !displaySleeping && (nowUs < frameBoostUntilUs_);
        const bool wiRenderStreamActive = !displaySleeping && (nowUs < wiRenderStreamUntilUs_);
        const bool latBoostActive = rtLatHigh || normalLatHigh;
        const bool boostActive = touchActive || frameActive || wiBoostActive || latBoostActive || bootEscort;
        const bool boostJustExpired = (prevBoostActive_ && !boostActive) || wiJustExpired;
        prevBoostActive_ = boostActive;
        out.touchBoostActive = touchActive;
        out.frameBoostActive = frameActive;
        out.wiBoostActive = wiBoostActive;
        out.renderActive = !displaySleeping && (touchActive || frameActive || wiRenderActive || wiRenderStreamActive);
        out.latBoostActive = latBoostActive;

        bool anyComputeBurstActive = false;
        bool allIdle = !boostActive;
        uint64_t rateRetryDelayUs = UINT64_MAX;

        for (unsigned d = 0; d < kDomains; ++d) {
            auto &st = dom_[d];
            const auto &info = st.info;
            if (!info.count) continue;
            const unsigned rawBusy = busyPermille[d] > 1000u ? 1000u : busyPermille[d];
            const unsigned prevBusy = smoothedBusyPermille_[d];
            const unsigned smoothedBusy = (prevBusy * 3u + rawBusy * 5u) / 8u;
            smoothedBusyPermille_[d] = smoothedBusy;
            const unsigned mean = meanPermille ?
                (meanPermille[d] > 1000u ? 1000u : meanPermille[d]) : 0u;
            const bool domainBurstActive = computeBurst_.update(
                d, nowUs, displaySleeping, rawBusy, mean, smoothedBusy, touchActive);
            out.computeBurstDomainActive[d] = domainBurstActive;
            if (domainBurstActive) anyComputeBurstActive = true;

            if (info.mode == TransportMode::ObserverOnly) {
                if (rawBusy >= kIdleBusyPermille || smoothedBusy >= kIdleBusyPermille) allIdle = false;
                continue;
            }

            const unsigned minAllowed = info.fwMinIdx < info.count ? info.fwMinIdx : 0u;
            unsigned maxAllowed = thermalIndex(d, nowUs);
            const bool thermalThrottled = thermal_.capPct(d) < 100u || maxAllowed < info.fwMaxIdx;
            // No legal vote below a static firmware floor. Request only the
            // lowest legal level and report the conflict separately.
            if (maxAllowed < minAllowed) maxAllowed = minAllowed;
            const unsigned cur = st.curIdx < info.count ? st.curIdx : (info.count - 1u);
            const unsigned effIdx = (st.hwValid && st.hwIdx < cur) ? st.hwIdx : cur;
            const uint64_t effCurKHz = info.opps[effIdx].freqKHz;
            const uint64_t maxKHz = info.opps[info.count - 1u].freqKHz;
            const bool inTurbo = (maxKHz > 0ULL) && (effCurKHz * 100ULL >= maxKHz * kTurboThresholdPct);
            const bool useTightDeadband = inTurbo || thermalThrottled;
            const unsigned upThresh = useTightDeadband ? kTurboUpBusyPermille : kRampUpBusyPermille;
            const unsigned downThresh = useTightDeadband ? kTurboDownBusyPermille : kRampDownBusyPermille;

            if (rawBusy >= kJumpMaxBusyPermille) {
                if (st.highLoadCount < kJumpMaxConfirmWindows) ++st.highLoadCount;
            } else {
                st.highLoadCount = 0u;
            }

            const bool c1BusyForCa = (dom_[1].info.count > 0u) &&
                ((busyPermille[1] > 1000u ? 1000u : busyPermille[1]) >= kC1BoostActivePermille);
            const bool c0CaRenderOffloaded = (d == 0u) && (meanPermille != nullptr) &&
                c1BusyForCa && (mean < kC0BurstMinMeanPermille);
            const bool c0LowConcurrency = (d == 0u) && !touchActive &&
                (!wiRenderActive || c0CaRenderOffloaded) &&
                !latBoostActive && !bootEscort && (mean < kC0BurstMinMeanPermille);
            const bool clusterSaturated = mean >= kJumpMaxClusterMeanPermille;
            const bool burstSnap = !displaySleeping && !thermalThrottled && !c0LowConcurrency &&
                domainBurstActive && rawBusy >= kComputeBurstSnapBusyPermille[d];
            const bool touchBurstSnap = !displaySleeping && touchActive &&
                rawBusy >= kTouchBurstSnapBusyPermille;
            const bool touchBurstFullMax = touchBurstSnap &&
                (d != 0u || mean >= kC0BurstMinMeanPermille);
            const bool touchBurstC0Capped = touchBurstSnap && !touchBurstFullMax;
            const bool jumpMax = !displaySleeping &&
                ((!c0LowConcurrency && rawBusy >= kJumpMaxBusyPermille &&
                  (st.highLoadCount >= kJumpMaxConfirmWindows || clusterSaturated)) ||
                 burstSnap || touchBurstFullMax);

            unsigned want = minAllowed;
            if (jumpMax) {
                want = maxAllowed;
            } else if (!displaySleeping && rawBusy > upThresh) {
                // Active upward ramp: direct rawPeak proportional scaling (zero EWMA lag,
                // no +2 OPP cap when awake) + truncated-saturation exponential escape
                // (kBurstSeedPct at 8 ms -> 1.625x at 16 ms -> full ceiling at 24 ms).
                uint64_t needKHz = (effCurKHz * uint64_t(rawBusy) + (upThresh - 1u)) / upThresh;
                if (!c0LowConcurrency && rawBusy >= kJumpMaxBusyPermille) {
                    const uint64_t expKHz = (effCurKHz * 13ULL + 7ULL) / 8ULL; // 1.625x per 8 ms tick
                    if (expKHz > needKHz) needKHz = expKHz;
                }
                want = oppIdxForKHz(info, needKHz, minAllowed, maxAllowed);
                if (want <= effIdx && effIdx < maxAllowed) want = effIdx + 1u;
                if (!c0LowConcurrency && rawBusy >= kJumpMaxBusyPermille) {
                    const unsigned seedIdx = floorIdxForPct(info, kBurstSeedPct[d], maxAllowed);
                    if (want < seedIdx) want = seedIdx;
                }
            } else if (displaySleeping && smoothedBusy > upThresh) {
                // Screen-off background work: smoothed ramp capped to <= +2 OPPs/tick.
                const uint64_t needKHz = (effCurKHz * uint64_t(smoothedBusy) + (upThresh - 1u)) / upThresh;
                want = oppIdxForKHz(info, needKHz, minAllowed, maxAllowed);
                if (want <= effIdx && effIdx < maxAllowed) want = effIdx + 1u;
                const unsigned stepCap = effIdx + kSleepSpikeMaxStep;
                if (want > stepCap) want = stepCap;
            } else if ((d == 0u && inTurbo && !touchActive && mean < kC0BurstMinMeanPermille)
                           ? (smoothedBusy >= downThresh)
                           : (smoothedBusy >= downThresh || rawBusy >= downThresh)) {
                // Deadband hold: [42%, 62%] normal, [55%, 68%] Turbo.
                // On unpinned C0 Turbo without touch or cluster concurrency, ignore raw spikes.
                want = effIdx;
            } else if (smoothedBusy > 0u) {
                // Candidate ramp-down using smoothed busy against true effective silicon frequency.
                const uint64_t needKHz = (effCurKHz * uint64_t(smoothedBusy) + (upThresh - 1u)) / upThresh;
                want = oppIdxForKHz(info, needKHz, minAllowed, maxAllowed);
                if (want > effIdx) want = effIdx;
            }
            if (touchBurstC0Capped) {
                const unsigned capIdx = floorIdxForPct(info, kC0TouchBurstSnapCapPct, maxAllowed);
                if (want > capIdx && !thermalThrottled) want = capIdx;
                if (want < capIdx) want = capIdx;
            }
            if (c0LowConcurrency) {
                const unsigned bgCapIdx = thermalCeilingIdx(info, kC0QuietBgCapPct);
                const unsigned effBgCap = bgCapIdx > minAllowed ? bgCapIdx : minAllowed;
                if (want > effBgCap) want = effBgCap;
            }

            // C1 boost gate (150 permille): without touch, WI miss, or C1 busy >= 15%,
            // avoid forcing idle C1 up to 52%/2.44 GHz; during an active WI render stream,
            // keep C1 above kFrameFloorPct[1] so it does not dive to 530 MHz between frames.
            const bool c1Active = (rawBusy >= kC1BoostActivePermille);
            const bool allowC1WiBoost = touchActive || c1Active || (wiCaMiss > 0u);
            const bool allowWiRender = (d == 0u) ? !c0CaRenderOffloaded : allowC1WiBoost;
            unsigned floorPct = 0u;
            if (bootEscort && kBootEscortFloorPct[d] > floorPct) floorPct = kBootEscortFloorPct[d];
            if (frameActive && ((d == 0u) || c1Active) && kFrameFloorPct[d] > floorPct) {
                floorPct = kFrameFloorPct[d];
            }
            if (d == 1u && wiRenderStreamActive && kFrameFloorPct[1] > floorPct) {
                floorPct = kFrameFloorPct[1];
            }
            if (touchActive && kTouchFloorPct[d] > floorPct) floorPct = kTouchFloorPct[d];
            if (wiRenderActive && allowWiRender) {
                if (kWiRenderFloorPct[d] > floorPct) floorPct = kWiRenderFloorPct[d];
                if (wiCaPeakPm > kWiTargetUtilPermille) {
                    const uint64_t wiNeedKHz =
                        (effCurKHz * uint64_t(wiCaPeakPm) + (kWiTargetUtilPermille - 1u)) /
                        kWiTargetUtilPermille;
                    const unsigned wiIdx = oppIdxForKHz(info, wiNeedKHz, minAllowed, maxAllowed);
                    if (want < wiIdx) want = wiIdx;
                }
                if (wiCaMiss > 0u) {
                    const unsigned missIdx = (effIdx + kWiMissStepOpps <= maxAllowed)
                        ? (effIdx + kWiMissStepOpps) : maxAllowed;
                    if (want < missIdx) want = missIdx;
                }
            }
            if (d == 0u && wiAudioActive) {
                if (kWiAudioFloorPct[0] > floorPct) floorPct = kWiAudioFloorPct[0];
                if (wiAudioMiss > 0u) {
                    const unsigned missIdx = (effIdx + kWiMissStepOpps <= maxAllowed)
                        ? (effIdx + kWiMissStepOpps) : maxAllowed;
                    if (want < missIdx) want = missIdx;
                }
            }
            if (rtLatHigh) {
                if ((d == 0u || c1Active) && kWiRenderFloorPct[d] > floorPct) {
                    floorPct = kWiRenderFloorPct[d];
                }
                const unsigned latIdx = (effIdx + kRunnableLatStepOpps <= maxAllowed)
                    ? (effIdx + kRunnableLatStepOpps) : maxAllowed;
                if (want < latIdx) want = latIdx;
            } else if (normalLatHigh && (d == 0u || c1Active)) {
                if (d == 0u && kFrameFloorPct[0] > floorPct) {
                    floorPct = kFrameFloorPct[0];
                }
                const unsigned latIdx = (effIdx + kRunnableLatStepOpps <= maxAllowed)
                    ? (effIdx + kRunnableLatStepOpps) : maxAllowed;
                if (want < latIdx) want = latIdx;
            }
            if (floorPct) {
                const unsigned flIdx = floorIdxForPct(info, floorPct, maxAllowed);
                if (want < flIdx) want = flIdx;
            }
            // LMh anti-windup: while hardware is clamped below our last vote (hwIdx < cur),
            // never wind software target above cur, and while load still demands > effIdx,
            // hold cur steady with zero doorbell oscillation.
            if (st.lmhClamped) {
                if (want > cur) {
                    want = cur;
                } else if ((rawBusy > upThresh || jumpMax) && want > effIdx) {
                    want = cur;
                }
            }
            if (want < minAllowed) want = minAllowed;
            if (want > maxAllowed) want = maxAllowed;

            unsigned nextIdx = cur;
            bool pendingDown = false;
            if (cur > maxAllowed) {
                st.downCount = 0u;
                nextIdx = maxAllowed;
            } else if (want > cur) {
                st.downCount = 0u;
                nextIdx = want;
            } else if (want < cur) {
                const bool fastDrop = displaySleeping ||
                    (boostJustExpired && rawBusy < kIdleBusyPermille && smoothedBusy < kIdleBusyPermille);
                const unsigned downWindows = (!displaySleeping && !thermalThrottled &&
                                              domainBurstActive && !st.lmhClamped)
                    ? kComputeBurstDownWindows : kRampDownWindows;
                if (fastDrop) {
                    st.maxWantDown = want;
                    st.downCount = downWindows;
                    nextIdx = want;
                    pendingDown = true;
                } else {
                    st.maxWantDown = st.downCount ? (want > st.maxWantDown ? want : st.maxWantDown) : want;
                    if (st.downCount < downWindows) ++st.downCount;
                    if (st.downCount >= downWindows) {
                        nextIdx = st.maxWantDown <= maxAllowed ? st.maxWantDown : maxAllowed;
                        if (d == 1u && wiRenderActive && !allowC1WiBoost &&
                            cur > kWiC1RampDownStepOpps && nextIdx < cur - kWiC1RampDownStepOpps) {
                            nextIdx = cur - kWiC1RampDownStepOpps;
                        }
                        pendingDown = true;
                    }
                }
            } else {
                st.downCount = 0u;
            }

            if (nextIdx != cur) {
                const uint64_t minGap = effectiveRateLimitUs(info);
                const bool rateOk = !st.hasSet ||
                    (nowUs >= st.lastSetUs && (nowUs - st.lastSetUs) >= minGap);
                if (rateOk) {
                    out.setRequested[d] = true;
                    out.targetIdx[d] = nextIdx;
                    out.targetKey[d] = info.opps[nextIdx].key;
                    if (pendingDown) st.downCount = 0u;
                } else if (nowUs >= st.lastSetUs && (!displaySleeping || nextIdx < cur)) {
                    const uint64_t rem = minGap - (nowUs - st.lastSetUs);
                    const uint64_t retryUs = rem < 500ULL ? 500ULL : rem;
                    if (retryUs < rateRetryDelayUs) rateRetryDelayUs = retryUs;
                }
            }

            const unsigned effectiveIdx = out.setRequested[d] ? out.targetIdx[d] : cur;
            if (effectiveIdx > minAllowed || rawBusy >= kIdleBusyPermille ||
                smoothedBusy >= kIdleBusyPermille || st.downCount > 0u) {
                allIdle = false;
            }
        }

        out.computeBurstActive = anyComputeBurstActive;
        out.allIdle = allIdle;
        if (displaySleeping) {
            idleStreak_ = 0u;
            out.nextDelayUs = allIdle ? kSleepPollUs : kDeepIdlePollUs;
        } else if (allIdle) {
            if (idleStreak_ < UINT32_MAX) ++idleStreak_;
            if (idleStreak_ > kDeepIdleAfterTicks) {
                out.nextDelayUs = kDeepIdlePollUs;
            } else if (idleStreak_ > kMidIdleAfterTicks) {
                out.nextDelayUs = kMidIdlePollUs;
            } else {
                out.nextDelayUs = kIdlePollUs;
            }
        } else {
            idleStreak_ = 0u;
            out.nextDelayUs = kActivePollUs;
        }
        if (rateRetryDelayUs < out.nextDelayUs) {
            out.nextDelayUs = rateRetryDelayUs;
        }
        return out;
    }

    void recordSetResult(unsigned d, unsigned idx, uint64_t nowUs, bool ok)
    {
        if (d >= kDomains || idx >= dom_[d].info.count) return;
        auto &st = dom_[d];
        st.lastSetUs = nowUs;
        st.hasSet = true;
        if (ok) {
            st.curIdx = idx;
            if (st.hwValid && idx <= st.hwIdx) {
                st.lmhClamped = false;
            }
            ++st.changes;
            st.consecutiveErrors = 0u;
        } else {
            ++st.totalErrors;
            if (++st.consecutiveErrors >= kMaxConsecutiveSetErrors) {
                st.info.mode = TransportMode::ObserverOnly;
            }
        }
    }
};

} // namespace infiniti_dvfs
