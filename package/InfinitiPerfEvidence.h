// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once

#include "InfinitiPerfQuery.h"
#include "InfinitiPdpStatus.h"

// Offline snapshots only. DEN0056E 4.5.2 supplies the last known valid
// firmware values, without a domain, header or token in the payload.
// An external owner must establish every binding, complete each capture
// and invalidate this data on a reset. There is no transport or mapping.
namespace infiniti_perf::evidence {
struct Owner {
    Board board;
    uint64_t session, generation, pdpBase;
    uint64_t earliestTick, nowTick;
    uint32_t ticksPerSecond, protocol;
    bool qualified;
};
struct Descriptor {
    Reply message, channel;
    // Independently attested GET window. This must not be populated from
    // the firmware descriptor itself. No address is returned or followed.
    uint64_t generation, base, length;
    bool readOnly;
};
struct Payload {
    uint64_t session, generation, base;
    uint64_t beforeTick, afterTick;
    uint32_t domain, size;
    Kind subject;
    uint8_t bytes[8];
    bool coherent;
};
struct Samples {
    Descriptor limits, level;
    Payload first, current, last;
};
struct Reading {
    Bounds first, last;
    Observation current;
    bool withinLimits;
};
struct Pair {
    Reading domain[2];
};
namespace detail {
struct Span {
    uint64_t begin, end;
    bool intersects(Span b) const { return begin < b.end && b.begin < end; }
};
inline Error check(const Owner &o, const Table &t, unsigned domain, const Descriptor &d,
                   Kind target, Span &span)
{
    const auto &m = d.message.context, &c = d.channel.context;
    if (d.generation != o.generation || c.session != o.session || c.domain != domain ||
        m.session != o.session || m.observedAt > c.observedAt || c.observedAt > o.nowTick ||
        !d.readOnly) return Error::Unmatched;
    const auto rc = t.auditFastMetadata(d.message, d.channel, target);
    if (rc != Error::Ok) return rc;
    const auto *v = d.channel.values;
    const uint64_t addr = uint64_t(v[2]) | (uint64_t(v[3]) << 32);
    // auditFastMetadata has already checked alignment, size and overflow.
    const Span range{addr, addr + v[4]};
    const Span control{infiniti_pdp::base, infiniti_pdp::base + infiniti_pdp::bytes};
    if (!d.base || !d.length || d.base > UINT64_MAX - d.length ||
        addr < d.base || range.end > d.base + d.length || control.intersects(range))
        return Error::BadField;
    span = range;
    return Error::Ok;
}
// Normalize copied values for the existing table decoder only. No status,
// token, header, request or wire response is synthesized for a FastChannel.
inline Error unpack(const Owner &o, unsigned domain, const Payload &p, Span span,
                    Kind target, uint64_t notBefore, Reply &decoded)
{
    decoded = {};
    if (!p.coherent || p.session != o.session || p.generation != o.generation ||
        p.domain != domain || p.subject != target || p.base != span.begin)
        return Error::Unmatched;
    if (p.size != span.end - span.begin || p.size > sizeof(p.bytes))
        return Error::BadLength;
    if (p.beforeTick < notBefore || p.beforeTick > p.afterTick || p.afterTick > o.nowTick)
        return Error::Incomplete;
    decoded.context.session = o.session;
    decoded.context.domain = domain;
    decoded.context.kind = target;
    decoded.context.observedAt = p.afterTick;
    decoded.count = p.size / 4;
    for (size_t i = 0; i < decoded.count; ++i)
        decoded.values[i] = little32(p.bytes + 4 * i);
    return Error::Ok;
}
} // namespace detail

// Independently timed observations. Matching limit copies do not imply
// atomic snapshots or exclude changes between reads. Preserve any transient
// outside those limits and never substitute a request, nominal bin or GCLK.
inline Error observe(const Owner &o, const Table &e, const Table &p,
                     const Samples (&samples)[2], Pair &out)
{
    out = {};
    if (!o.qualified || !matches(o.board) || o.pdpBase != infiniti_pdp::base ||
        o.protocol != 0x13 || !o.session || !o.generation || !o.earliestTick ||
        o.earliestTick > o.nowTick || o.ticksPerSecond != 19200000)
        return Error::InvalidInput;
    if (!e.ready() || !p.ready()) return Error::Incomplete;
    if (!e.sameProtocol(p)) return Error::Unmatched;
    detail::Span spans[4]{};
    // An earlier discovery is reusable only within the same owner session.
    // Both tables and all four descriptors must predate the first payload.
    uint64_t start = o.earliestTick;
    if (e.latestDiscovery() > start) start = e.latestDiscovery();
    if (p.latestDiscovery() > start) start = p.latestDiscovery();
    for (unsigned i = 0; i < 4; ++i) {
        const unsigned d = i / 2;
        const auto &desc = i % 2 ? samples[d].level : samples[d].limits;
        const auto kind = i % 2 ? Kind::Level : Kind::Limits;
        auto rc = detail::check(o, d ? p : e, d, desc, kind, spans[i]);
        if (rc != Error::Ok) return rc;
        const auto t = desc.channel.context.observedAt;
        if (t > start) start = t;
        for (unsigned j = 0; j < i; ++j)
            if (spans[i].intersects(spans[j])) return Error::BadField;
    }
    Pair checked{};
    for (unsigned d = 0; d < 2; ++d) {
        const auto &s = samples[d];
        const auto &table = d ? p : e;
        auto &r = checked.domain[d];
        Reply copy{};
        auto rc = detail::unpack(o, d, s.first, spans[2*d], Kind::Limits, start, copy);
        if (rc != Error::Ok) return rc;
        // Wire order is maximum, minimum. The vendor trace reverses them.
        if ((rc = table.bounds(copy, r.first)) != Error::Ok) return rc;
        rc = detail::unpack(o, d, s.current, spans[2*d+1], Kind::Level, s.first.afterTick, copy);
        if (rc != Error::Ok) return rc;
        if ((rc = table.level(copy, r.current)) != Error::Ok) return rc;
        rc = detail::unpack(o, d, s.last, spans[2*d], Kind::Limits, s.current.afterTick, copy);
        if (rc != Error::Ok) return rc;
        if ((rc = table.bounds(copy, r.last)) != Error::Ok) return rc;
        if (r.first.maximum.key != r.last.maximum.key || r.first.minimum.key != r.last.minimum.key)
            return Error::InconsistentLimits;
        r.withinLimits = r.current.performance >= r.last.minimum.performance &&
                         r.current.performance <= r.last.maximum.performance;
    }
    out = checked;
    return Error::Ok;
}
} // namespace infiniti_perf::evidence
