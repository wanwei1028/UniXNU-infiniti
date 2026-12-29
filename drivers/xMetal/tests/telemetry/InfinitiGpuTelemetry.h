// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <stdint.h>

// Private evaluation candidate. No IOKit user selector, MMIO write, cache
// maintenance, DMA, dynamic storage, floating point or global state.
namespace infiniti::telemetry {
constexpr uint32_t chip = 0x44050a31;
constexpr uint64_t xoHz = 19200000;
inline constexpr uint32_t cpAlwaysOn = 0x08e7;
constexpr uint32_t enable = 0x3cc0, clear = 0x3cc1, select0 = 0x3cc2, select1 = 0x3cc3;
constexpr uint32_t counterLow = 0x3cc6;
constexpr unsigned countables[] = {34,35,46,47,112,113,124,125};
constexpr uint64_t bytesPerBeat = 32;
constexpr unsigned retries = 8;
constexpr uint32_t packed(unsigned first)
{
    if (first != 0 && first != 4) return 0;
    return countables[first] | countables[first+1] << 8 |
           countables[first+2] << 16 | countables[first+3] << 24;
}
static_assert(packed(0) == 0x2f2e2322 && packed(4) == 0x7d7c7170);

enum class Status : uint8_t {
    Missing, WrongDevice, UnqualifiedPorts, Unavailable, Configuration, Io,
    Torn, Changed, Fault, Clock, NoWork, Reset, Overflow, Uncalibrated, Ok
};

// Only a board-owned diagnostic may attest these facts. Generation changes
// on reset, a power cycle, any selector write or a new lease. The two AXI
// counts are supported layouts, never an inferred port count for a chip ID.
struct Epoch {
    uint32_t device, ports;
    uint64_t generation, owner, submitted, retired, foreign, faults, suspends, replayed;
    bool healthy, exclusive, idle;
};
constexpr Status eligible(const Epoch &s)
{
    if (s.device != chip) return Status::WrongDevice;
    if (s.ports != 2 && s.ports != 4) return Status::UnqualifiedPorts;
    if (!s.generation || !s.owner || !s.healthy || !s.exclusive || !s.idle ||
        s.submitted != s.retired) return Status::Unavailable;
    return Status::Ok;
}
constexpr Status compare(const Epoch &a, const Epoch &b)
{
    if (a.faults != b.faults || a.suspends != b.suspends || a.replayed != b.replayed)
        return Status::Fault;
    if (a.device != b.device || a.ports != b.ports || a.generation != b.generation ||
        a.owner != b.owner || a.foreign != b.foreign) return Status::Changed;
    return Status::Ok;
}
struct Sample {
    Status status;
    Epoch scope;
    uint64_t before, after, beats[8];
};
template<class Read> Status configured(Read &io, unsigned ports)
{
    uint32_t en = 0, clr = 0, lo = 0, hi = 0;
    if (!io.read(enable, en) || !io.read(clear, clr) || !io.read(select0, lo) ||
        (ports == 4 && !io.read(select1, hi))) return Status::Io;
    const uint32_t mask = ports == 4 ? 0xff : 0xf;
    if ((en & mask) != mask || (clr & mask) || lo != packed(0) ||
        (ports == 4 && hi != packed(4))) return Status::Configuration;
    return Status::Ok;
}
template<class Read> Status counter(Read &io, unsigned index, uint64_t &out)
{
    if (index >= 8) return Status::Configuration;
    const uint32_t low = counterLow + 2 * index;
    for (unsigned r = 0; r < retries; ++r) {
        uint32_t h1 = 0, l = 0, h2 = 0;
        if (!io.read(low + 1, h1) || !io.read(low, l) || !io.read(low + 1, h2))
            return Status::Io;
        if (h1 == h2) {
            out = uint64_t(h1) << 32 | l;
            return Status::Ok;
        }
    }
    return Status::Torn;
}
template<class Read> Sample snapshot(Read &io)
{
    Sample s{};
    s.scope = io.epoch();
    auto fail = [](Status reason) { Sample invalid{}; invalid.status = reason; return invalid; };
    if (auto result = eligible(s.scope); result != Status::Ok) return fail(result);
    if (auto result = configured(io, s.scope.ports); result != Status::Ok) return fail(result);
    if (!io.timestamp(s.before)) return fail(Status::Io);
    for (unsigned i = 0; i < s.scope.ports * 2; ++i)
        if (auto result = counter(io, i, s.beats[i]); result != Status::Ok) return fail(result);
    if (!io.timestamp(s.after)) return fail(Status::Io);
    if (!s.before || s.after < s.before) return fail(Status::Clock);
    if (auto result = configured(io, s.scope.ports); result != Status::Ok) return fail(result);
    const Epoch end = io.epoch();
    if (auto result = eligible(end); result != Status::Ok) return fail(result);
    if (auto result = compare(s.scope, end); result != Status::Ok) return fail(result);
    if (s.scope.submitted != end.submitted) return fail(Status::Changed);
    s.status = Status::Ok;
    return s;
}

struct Traffic {
    Status status;
    uint64_t reads, writes, minTicks, maxTicks;
};
constexpr Traffic delta(const Sample &a, const Sample &b, uint64_t submissions)
{
    auto fail = [](Status reason) { Traffic invalid{}; invalid.status = reason; return invalid; };
    if (a.status != Status::Ok) return fail(a.status);
    if (b.status != Status::Ok) return fail(b.status);
    if (auto result = eligible(a.scope); result != Status::Ok) return fail(result);
    if (auto result = eligible(b.scope); result != Status::Ok) return fail(result);
    if (auto result = compare(a.scope, b.scope); result != Status::Ok) return fail(result);
    if (!submissions || a.scope.submitted >= b.scope.submitted ||
        b.scope.submitted - a.scope.submitted != submissions) return fail(Status::NoWork);
    if (!a.before || a.after < a.before || b.before <= a.after || b.after < b.before)
        return fail(Status::Clock);
    Traffic t{};
    for (unsigned i = 0; i < a.scope.ports * 2; ++i) {
        if (b.beats[i] < a.beats[i]) return fail(Status::Reset);
        const uint64_t change = b.beats[i] - a.beats[i];
        auto &dest = (i & 2) ? t.writes : t.reads;
        if (change > UINT64_MAX - dest) return fail(Status::Overflow);
        dest += change;
    }
    if (!t.reads && !t.writes) return fail(Status::NoWork);
    t.minTicks = b.before - a.after;
    t.maxTicks = b.after - a.before;
    t.status = Status::Ok;
    return t;
}

// The calibration reference is an independent, known-traffic workload.
// Supplying zero or a tolerance outside 0-5% always leaves byte metrics off.
struct Reference {
    Sample first, last;
    uint64_t submissions, knownReadBytes, knownWriteBytes;
};
class Calibration {
    Epoch scope_{};
    uint64_t through_ = 0;
public:
    bool qualify(const Reference &reference, unsigned tolerancePermille)
    {
        *this = {};
        if (tolerancePermille > 50) return false;
        const auto t = delta(reference.first, reference.last, reference.submissions);
        if (t.status != Status::Ok) return false;
        auto near = [&](uint64_t beats, uint64_t bytes) {
            if (!bytes || beats > UINT64_MAX / bytesPerBeat) return false;
            const uint64_t actual = beats * bytesPerBeat;
            const auto difference = actual > bytes ? actual - bytes : bytes - actual;
            const auto tolerance = (bytes / 1000) * tolerancePermille +
                                   (bytes % 1000) * tolerancePermille / 1000;
            return difference <= tolerance;
        };
        if (!near(t.reads, reference.knownReadBytes) || !near(t.writes, reference.knownWriteBytes))
            return false;
        scope_ = reference.last.scope;
        through_ = reference.last.after;
        return true;
    }
    bool covers(const Sample &start) const
    {
        return through_ && start.before >= through_ && start.scope.submitted >= scope_.submitted &&
               compare(scope_, start.scope) == Status::Ok;
    }
};
struct Bytes {
    Status status;
    uint64_t read, written;
};
constexpr bool fits(uint64_t beats) { return beats <= UINT64_MAX / bytesPerBeat; }
inline Bytes measure(const Sample &a, const Sample &b, uint64_t submissions, const Calibration &calibration)
{
    const auto t = delta(a, b, submissions);
    if (t.status != Status::Ok) return {t.status, 0, 0};
    if (!calibration.covers(a)) return {Status::Uncalibrated, 0, 0};
    if (!fits(t.reads) || !fits(t.writes) || !fits(t.reads + t.writes)) return {Status::Overflow, 0, 0};
    return {Status::Ok, t.reads * bytesPerBeat, t.writes * bytesPerBeat};
}

struct CpWindow {
    uint32_t fence, lastIssued, status, replays;
    uint64_t start, end;
    bool confirmedRetirement, healthy;
};
// CP interval only. A pre-join BR stamp is neither display latency nor the
// time to final fence. Never use the driver's submit-to-retire fallback.
constexpr uint64_t cpTicks(const CpWindow &s)
{
    return s.healthy && s.confirmedRetirement && !s.replays && s.fence && s.lastIssued &&
           uint32_t(s.lastIssued - s.fence) < 64 && s.status == 31 &&
           s.start && s.end > s.start && s.end - s.start < xoHz * 60 ? s.end - s.start : 0;
}
constexpr uint64_t cpNanoseconds(const CpWindow &s)
{
    // 19.2 MHz, rounded to the closest whole nanosecond.
    return (cpTicks(s) * 625 + 6) / 12;
}
} // namespace infiniti::telemetry
