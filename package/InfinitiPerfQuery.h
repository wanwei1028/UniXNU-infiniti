// SPDX-License-Identifier: BSD-2-Clause-Patent
// PLK110 offline SCMI Performance state machine. Caller-owned memory only.
// No hardware transport, register mapping, notification enable or power policy.
#pragma once
#include "InfinitiPerfResponses.h"

namespace infiniti_perf {
// The archived Android FDT is a board-specific input to the host verifier.
// This digest is a provenance check, never a grant of access to a channel.
constexpr uint8_t auditedFdt[32] = {
    0x95,0xae,0xdb,0xee,0x12,0xd5,0x9e,0x1d,0xe2,0x90,0x4b,0xae,0x4d,0x34,0x21,0xf8,
    0xf2,0xbc,0xb8,0x48,0x69,0xd5,0x6f,0xf6,0xce,0xdc,0x97,0x2a,0x08,0x9e,0xbb,0xb5
};
struct Board {
    uint8_t fdtSha256[32];
    uint8_t cpuDomain[8];
    uint16_t txOffset, rxOffset, slotBytes;
    uint8_t rxMasks[2];
};

inline bool matches(const Board &b)
{
    for (unsigned i = 0; i < 32; ++i) if (b.fdtSha256[i] != auditedFdt[i]) return false;
    for (unsigned i = 0; i < 8; ++i) if (b.cpuDomain[i] != (i < 6 ? 0 : 1)) return false;
    return b.txOffset == 256 && !b.rxOffset && b.slotBytes == 128 && b.rxMasks[0] == 7 && b.rxMasks[1] == 8;
}

// This is a protocol message, NOT a shared-memory slot. It has no address,
// control flags, transfer operation or writes to device memory. The caller
// cannot supply a message ID, argument count or arbitrary payload.
struct Query {
    uint32_t header;
    uint32_t args[2];
    uint8_t length; // bytes, including header
    uint64_t session;
    uint32_t serial;
};
struct Capture {
    uint64_t session;
    uint32_t serial;
    uint64_t observedAt; // same monotonic unit as issue time
    const uint8_t *snapshot;
    size_t bytes;
    // Supplied by the actual channel owner. The synchronous A2P reply reuses
    // the command slot. A P2A event or an unspecified origin is not a reply.
    uint16_t slotOffset = UINT16_MAX;
};

struct Domain {
    Table table;
    Bounds limits;
    Observation current;
    // Limits and current are separate snapshots. A transient outside the
    // last limits must remain visible; never clamp or infer thermal cause.
    bool inLastBounds() const
    {
        return current.observedAt && limits.maximum.observedAt &&
            current.performance >= limits.minimum.performance &&
            current.performance <= limits.maximum.performance;
    }
};

class Reader {
    enum class State : uint8_t { Empty, Prepared, InFlight, Done, Stopped };
    State state_ = State::Empty;
    uint64_t session_ = 0, last_ = 0, deadline_ = 0;
    uint32_t serial_ = 0, firstToken_ = 0;
    uint64_t domainIssue_[2]{};
    uint32_t ticksPerSecond_ = 0;
    uint16_t commandOffset_ = UINT16_MAX;
    bool refresh_ = false;
    Bounds nextBounds_[2]{};
    Observation nextLevel_[2]{};
    uint8_t domain_ = 0;
    Kind kind_ = Kind::Version;
    Metadata pending_{};
    Reply version_{}, attributes_{};
    Domain data_[2]{};
    Error failure_ = Error::Ok;
    int64_t status_ = 0;
    Error stop(Error e) { state_ = State::Stopped; failure_ = e; return e; }
public:
    Reader() = default;
    Reader(const Reader &) = delete;
    Reader &operator=(const Reader &) = delete;
    // All issue and capture timestamps use this monotonic clock. Host
    // fixtures default to microseconds. A real owner must specify its rate.
    Error begin(const Board &b, uint64_t session, uint16_t firstToken,
                uint32_t ticksPerSecond = 1000000)
    {
        if (state_ != State::Empty) return Error::InvalidInput;
        if (!matches(b)) return stop(Error::Unsupported);
        if (!session || firstToken > 1023 || !ticksPerSecond) return stop(Error::BadField);
        ticksPerSecond_ = ticksPerSecond;
        commandOffset_ = b.txOffset;
        session_ = session; firstToken_ = firstToken; state_ = State::Prepared;
        return Error::Ok;
    }
    bool complete() const { return state_ == State::Done; }
    bool active() const { return state_ == State::InFlight; }
    Error failure() const { return failure_; }
    int64_t remoteStatus() const { return status_; }
    const Domain *result(unsigned d) const { return complete() && d < 2 ? &data_[d] : nullptr; }
    // Explicitly request a fresh paired observation only after discovery.
    // Do not reuse a wire token in this session or auto-start a new session.
    Error refresh()
    {
        if (!complete()) return Error::InvalidInput;
        if (serial_ > 1024 - 4) return Error::TooMany;
        refresh_ = true;
        kind_ = Kind::Limits;
        domain_ = 0;
        state_ = State::Prepared;
        return Error::Ok;
    }
    // DEN0056D/E PERFORMANCE_DOMAIN_ATTRIBUTES. This is the normal SCMI
    // message path. FastChannels have their own, separate rate limit.
    uint64_t earliestIssue() const
    {
        if (state_ != State::Prepared) return 0;
        if (!last_) return 1;
        const uint64_t previous = domainIssue_[domain_];
        const uint64_t us = data_[domain_].table.rateLimitUs();
        const uint64_t delay = (us * ticksPerSecond_ + 999999) / 1000000;
        if (previous > UINT64_MAX - delay) return UINT64_MAX;
        const uint64_t next = previous + delay;
        return next > last_ ? next : last_;
    }
    Error issue(uint64_t now, uint64_t deadline, Query &out)
    {
        out = {};
        if (state_ != State::Prepared) return Error::InvalidInput;
        if (!now || now < last_ || now >= deadline) return stop(Error::BadField);
        // Two protocol reports + (domain, up to 32 single-entry pages,
        // limits, current) per domain. The 10-bit token cannot repeat here.
        if ((!refresh_ && serial_ >= 72) || serial_ >= 1024) return stop(Error::TooMany);
        if (now < earliestIssue()) return Error::RateLimited;
        const auto token = uint16_t((firstToken_ + serial_) & 1023u);
        uint32_t skip = 0;
        switch (kind_) {
        case Kind::Version: case Kind::Attributes: out.length = 4; break;
        case Kind::Domain: case Kind::Limits: case Kind::Level:
            out.args[0] = domain_; out.length = 8; break;
        case Kind::Levels:
            skip = data_[domain_].table.count();
            out.args[0] = domain_; out.args[1] = skip; out.length = 12; break;
        default: return stop(Error::Unsupported);
        }
        out.header = uint32_t(kind_) | (0x13u << 10) | (uint32_t(token) << 18);
        out.session = session_; out.serial = ++serial_;
        if (kind_ != Kind::Version && kind_ != Kind::Attributes)
            domainIssue_[domain_] = now;
        pending_ = {session_, domain_, skip, token, kind_, 0};
        last_ = now; deadline_ = deadline; state_ = State::InFlight;
        return Error::Ok;
    }
    Error expire(uint64_t now)
    {
        if (!active() || now < deadline_) return Error::InvalidInput;
        return stop(Error::Incomplete);
    }
    Error consume(const Capture &capture)
    {
        if (!active()) return Error::InvalidInput;
        if (capture.session != session_ || capture.serial != serial_ ||
            capture.slotOffset != commandOffset_)
            return stop(Error::Unmatched);
        if (capture.observedAt < last_ || capture.observedAt >= deadline_)
            return stop(Error::Incomplete);
        Reply r{};
        pending_.observedAt = capture.observedAt;
        auto rc = decode(capture.snapshot, capture.bytes, pending_, r);
        if (rc != Error::Ok) { status_ = r.status; return stop(rc); }
        auto &d = data_[domain_];
        last_ = capture.observedAt;
        state_ = State::Prepared;
        switch (kind_) {
        case Kind::Version:
            if (r.count != 1) return stop(Error::BadLength);
            if (r.values[0] != 0x30000 && r.values[0] != 0x40000) return stop(Error::Unsupported);
            version_ = r; kind_ = Kind::Attributes;
            break;
        case Kind::Attributes:
            if (r.count != 4) return stop(Error::BadLength);
            if ((r.values[0] & 65535u) < 2) return stop(Error::MissingDomain);
            if (r.values[0] >> 16 > 2) return stop(Error::BadField);
            attributes_ = r; kind_ = Kind::Domain;
            break;
        case Kind::Domain:
            if ((rc = d.table.begin(version_, attributes_, r)) != Error::Ok) return stop(rc);
            kind_ = Kind::Levels;
            break;
        case Kind::Levels:
            if ((rc = d.table.append(r)) != Error::Ok) return stop(rc);
            if (d.table.ready()) {
                if (!domain_) { domain_ = 1; kind_ = Kind::Domain; }
                else { domain_ = 0; kind_ = Kind::Limits; }
            }
            break;
        case Kind::Limits:
            if ((rc = d.table.bounds(r, nextBounds_[domain_])) != Error::Ok) return stop(rc);
            kind_ = Kind::Level;
            break;
        case Kind::Level:
            if ((rc = d.table.level(r, nextLevel_[domain_])) != Error::Ok) return stop(rc);
            if (!domain_) { domain_ = 1; kind_ = Kind::Limits; }
            else {
                // Single owner. Do not expose a partial new sample through a
                // pointer retained from the previous completed observation.
                for (unsigned i = 0; i < 2; ++i) {
                    data_[i].limits = nextBounds_[i];
                    data_[i].current = nextLevel_[i];
                }
                state_ = State::Done;
            }
            break;
        default: return stop(Error::Unsupported);
        }
        return Error::Ok;
    }
};
} // namespace infiniti_perf
