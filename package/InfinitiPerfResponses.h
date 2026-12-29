// SPDX-License-Identifier: BSD-2-Clause-Patent
// PLK110, immutable copies of completed SCMI Performance responses only.
// No MMIO, IPC, doorbell, requests, policy, synthetic OPPs or clock votes.
#pragma once
#include <stddef.h>
#include <stdint.h>

namespace infiniti_perf {

// DEN0056D / DEN0056E, performance protocol major versions 3 and 4.
// The SM8850 board FDT provides 128 bytes per PDP slot. Firmware discovery and
// ownership are separate from decoding. A FREE bit alone never creates a sample.
enum class Kind : uint8_t {
    Version = 0, Attributes = 1, MessageAttributes = 2, Domain = 3,
    Levels = 4, Limits = 6, Level = 8, FastMetadata = 11
};
enum class Error {
    Ok, InvalidInput, Unmatched, Incomplete, LinkError, BadHeader, BadLength,
    RemoteFailure, Unsupported, MissingDomain, BadField, BadPage, TooMany,
    Duplicate, NotOrdered, UnknownLevel, InconsistentLimits, NoFastChannel, RateLimited
};
struct Metadata {
    // A capture's own correlation data retained by the channel owner.
    // Replies alone generally do not contain the domain or skip index.
    uint64_t session;
    uint32_t domain;
    uint32_t skip;
    uint16_t token;
    Kind kind;
    uint64_t observedAt;
    uint8_t subject = 0;  // target of a message-attributes or channel descriptor query
};
struct Reply {
    Metadata context;
    uint32_t values[24];
    size_t count;
    int64_t status;
};
constexpr uint32_t little32(const uint8_t *p)
{
    return uint32_t(p[0]) | uint32_t(p[1]) << 8 | uint32_t(p[2]) << 16 | uint32_t(p[3]) << 24;
}
inline Error decode(const uint8_t *bytes, size_t size, const Metadata &expected, Reply &out)
{
    out = {};
    if (!bytes || size != 128 || expected.token > 1023 || !expected.observedAt)
        return Error::InvalidInput;
    if (!expected.session) return Error::Unmatched;
    switch (expected.kind) {
    case Kind::Version: case Kind::Attributes: case Kind::MessageAttributes: case Kind::Domain:
    case Kind::Levels: case Kind::Limits: case Kind::Level: case Kind::FastMetadata: break;
    default: return Error::Unsupported;
    }
    const uint32_t channel = little32(bytes + 4);
    if (channel & 2) return Error::LinkError;
    if (!(channel & 1)) return Error::Incomplete;
    if (channel != 1 || (little32(bytes + 16) & ~1u)) return Error::BadHeader;
    const uint32_t length = little32(bytes + 20);
    if (length < 8 || length > 104 || (length & 3)) return Error::BadLength;
    const uint32_t header = little32(bytes + 24);
    if ((header >> 28) || ((header >> 8) & 3) || ((header >> 10) & 255) != 0x13)
        return Error::BadHeader;
    if ((header & 255) != uint8_t(expected.kind) || ((header >> 18) & 1023) != expected.token)
        return Error::Unmatched;
    const uint32_t status = little32(bytes + 28);
    out.status = status & 0x80000000u ? int64_t(status) - (INT64_C(1) << 32) : int64_t(status);
    if (out.status) return Error::RemoteFailure;
    out.context = expected;
    out.count = (length - 8) / 4;
    for (size_t i = 0; i < out.count; ++i) out.values[i] = little32(bytes + 32 + i * 4);
    return Error::Ok;
}

struct Opp {
    uint32_t performance, powerCost, latencyUs, indicativeKHz, index;
};
enum class Frequency { Unreported, Indicative, SustainedRatio };
struct Observation {
    uint64_t observedAt;
    uint32_t key, performance;
    uint64_t hertz;
    Frequency source;
};
struct Bounds { Observation maximum, minimum; };

// A session refers to a single boot and negotiated protocol version. Use new
// tables after rediscovery, a reset, or a malformed page. This parser supports
// only the two PLK110 CPU domains and the 32-entry limit of the vendor driver.
class Table {
    static constexpr size_t capacity = 32;
    Opp entries_[capacity]{};
    uint64_t session_ = 0, latestDiscovery_ = 0;
    uint32_t attributes_[4]{};
    uint32_t id_ = 0, version_ = 0, flags_ = 0;
    uint32_t sustainedKHz_ = 0, sustainedPerf_ = 0, rateLimitUs_ = 0;
    uint32_t count_ = 0, total_ = 0;

    bool belongs(const Reply &r, Kind k) const
    {
        return session_ && r.context.session == session_ && r.context.domain == id_ &&
               r.context.kind == k && r.context.observedAt && !r.status && r.count <= 24;
    }
    Error lookup(uint32_t key, uint64_t stamp, Observation &out) const
    {
        if (!ready()) return Error::Incomplete;
        for (unsigned i = 0; i < count_; ++i) {
            const Opp &e = entries_[i];
            if ((indexed() ? e.index : e.performance) != key) continue;
            out = {stamp, key, e.performance, 0, Frequency::Unreported};
            if (e.indicativeKHz) {
                out.hertz = uint64_t(e.indicativeKHz) * 1000;
                out.source = Frequency::Indicative;
            } else if (!indexed() && sustainedKHz_ && sustainedPerf_) {
                // Only publish an exact value when the unit conversion is
                // integral. No default multiplier or device-wide guessed ratio.
                const uint64_t numerator = uint64_t(sustainedKHz_) * 1000;
                if (numerator % sustainedPerf_) return Error::Ok;
                const auto unit = numerator / sustainedPerf_;
                if (e.performance && unit <= UINT64_MAX / e.performance) {
                    out.hertz = unit * e.performance;
                    out.source = Frequency::SustainedRatio;
                }
            }
            return Error::Ok;
        }
        return Error::UnknownLevel;
    }
public:
    bool ready() const { return count_ && count_ == total_; }
    // Performance version and protocol-wide attributes must agree in a
    // single session. Domain capabilities, including indexing, can differ.
    bool sameProtocol(const Table &other) const
    {
        if (!session_ || session_ != other.session_ || version_ != other.version_) return false;
        for (unsigned i = 0; i < 4; ++i)
            if (attributes_[i] != other.attributes_[i]) return false;
        return true;
    }
    uint64_t latestDiscovery() const { return latestDiscovery_; }
    bool indexed() const { return (flags_ & (1u << 25)) != 0; }
    unsigned count() const { return count_; }
    // The capabilities reported by firmware do not grant a local channel.
    uint32_t rateLimitUs() const { return rateLimitUs_; }
    bool advertisesLimitsSet() const { return (flags_ & (1u << 31)) != 0; }
    bool advertisesLevelSet() const { return (flags_ & (1u << 30)) != 0; }
    bool supportsFast() const { return flags_ & (1u << 27); }
    const Opp *row(unsigned i) const { return ready() && i < count_ ? &entries_[i] : nullptr; }

    Error begin(const Reply &version, const Reply &protocol, const Reply &domain)
    {
        *this = {};
        if (!version.context.session || !version.context.observedAt || !protocol.context.observedAt ||
            !domain.context.observedAt || version.context.kind != Kind::Version ||
            protocol.context.kind != Kind::Attributes || domain.context.kind != Kind::Domain ||
            version.status || protocol.status || domain.status ||
            version.context.session != protocol.context.session ||
            version.context.session != domain.context.session) return Error::Unmatched;
        if (version.count != 1 || protocol.count != 4 || domain.count != 8) return Error::BadLength;
        const auto v = version.values[0];
        if (v != 0x30000 && v != 0x40000) return Error::Unsupported;
        const auto id = domain.context.domain;
        if (id > 1 || id >= (protocol.values[0] & 65535u)) return Error::MissingDomain;
        const auto flags = domain.values[0];
        if ((protocol.values[0] >> 16) > 2u || (flags & (v == 0x40000 ? 0x1ffffff : 0x3ffffff)) ||
            domain.values[1] >> 20) return Error::BadField;
        id_ = id; session_ = version.context.session; version_ = v; flags_ = flags;
        for (unsigned i = 0; i < 4; ++i) attributes_[i] = protocol.values[i];
        latestDiscovery_ = version.context.observedAt;
        if (latestDiscovery_ < protocol.context.observedAt) latestDiscovery_ = protocol.context.observedAt;
        if (latestDiscovery_ < domain.context.observedAt) latestDiscovery_ = domain.context.observedAt;
        rateLimitUs_ = domain.values[1];
        sustainedKHz_ = domain.values[2]; sustainedPerf_ = domain.values[3];
        return Error::Ok;
    }
    // Metadata audit only. Do not map, return or access a firmware-provided
    // address. A board-specific ownership and aperture check remains necessary.
    Error auditFastMetadata(const Reply &message, const Reply &descriptor, Kind target) const
    {
        if (target != Kind::Level && target != Kind::Limits) return Error::Unsupported;
        if (!session_ || !message.context.observedAt || message.context.session != session_ ||
            message.context.kind != Kind::MessageAttributes || message.status ||
            !belongs(descriptor, Kind::FastMetadata) || message.context.subject != uint8_t(target) ||
            descriptor.context.subject != uint8_t(target)) return Error::Unmatched;
        if (!supportsFast()) return Error::NoFastChannel;
        if (message.count != 1 || descriptor.count != 11) return Error::BadLength;
        if (message.values[0] != 1u) return Error::NoFastChannel;
        // DEN0056E 4.5.2 disallows a doorbell for GET. Vendor perf.c requires
        // the exact payload size, one word for the level, two for limits.
        const uint32_t bytes = target == Kind::Level ? 4u : 8u;
        const uint64_t address = descriptor.values[2] | (uint64_t(descriptor.values[3]) << 32);
        if (descriptor.values[0] || (descriptor.values[1] >> 20) || descriptor.values[4] != bytes ||
            !address || address & 3u || address > UINT64_MAX - bytes) return Error::BadField;
        return Error::Ok;
    }
    Error append(const Reply &r)
    {
        if (!belongs(r, Kind::Levels)) return Error::Unmatched;
        if (r.count < 1) return Error::BadLength;
        const auto header = r.values[0];
        const auto got = header & 0xfff, left = header >> 16;
        const unsigned width = version_ == 0x40000 ? 5 : 3;
        if (ready() || !got || (header & 0xf000) || r.context.skip != count_)
            return Error::BadPage;
        if (r.count != 1 + size_t(got) * width) return Error::BadLength;
        const auto total = count_ + got + left;
        if (total > capacity) return Error::TooMany;
        if (count_ && total != total_) return Error::BadPage;
        // Validate the complete page before committing any part of it.
        for (unsigned i = 0; i < got; ++i) {
            const auto *e = r.values + 1 + width * i;
            if (e[2] >> 16) return Error::BadField;
            if ((i && e[0] <= r.values[1 + (i - 1) * width]) ||
                (!i && count_ && e[0] <= entries_[count_ - 1].performance)) return Error::NotOrdered;
            if (indexed()) {
                for (unsigned j = 0; j < count_; ++j)
                    if (entries_[j].index == e[4]) return Error::Duplicate;
                for (unsigned j = 0; j < i; ++j)
                    if (r.values[1 + width * j + 4] == e[4]) return Error::Duplicate;
            }
        }
        for (unsigned i = 0; i < got; ++i) {
            const auto *e = r.values + 1 + width * i;
            entries_[count_++] = {e[0], e[1], e[2], width == 5 ? e[3] : 0, indexed() ? e[4] : 0};
        }
        total_ = total;
        if (latestDiscovery_ < r.context.observedAt) latestDiscovery_ = r.context.observedAt;
        return Error::Ok;
    }
    Error level(const Reply &r, Observation &answer) const
    {
        answer = {};
        if (!belongs(r, Kind::Level)) return Error::Unmatched;
        if (r.count != 1) return Error::BadLength;
        return lookup(r.values[0], r.context.observedAt, answer);
    }
    Error bounds(const Reply &r, Bounds &answer) const
    {
        answer = {};
        if (!belongs(r, Kind::Limits)) return Error::Unmatched;
        if (r.count != 2) return Error::BadLength;
        Bounds b{};
        auto rc = lookup(r.values[0], r.context.observedAt, b.maximum);
        if (rc != Error::Ok) return rc;
        rc = lookup(r.values[1], r.context.observedAt, b.minimum);
        if (rc != Error::Ok) return rc;
        if (b.minimum.performance > b.maximum.performance) return Error::InconsistentLimits;
        answer = b;
        return Error::Ok;
    }
};
} // namespace infiniti_perf
