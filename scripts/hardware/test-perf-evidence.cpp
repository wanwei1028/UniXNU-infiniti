// SPDX-License-Identifier: BSD-2-Clause-Patent
// Host-only synthetic tables, sparse keys and owner-provided GET copies.
#include "InfinitiPerfEvidence.h"
#include <cassert>
#include <cstdio>
#include <initializer_list>

using namespace infiniti_perf;
using namespace infiniti_perf::evidence;
constexpr auto ok = Error::Ok;
constexpr uint64_t session = 117, epoch = 5;
constexpr uint64_t fixture = 0x105432000ULL;
static Reply record(Kind k, unsigned domain, std::initializer_list<uint32_t> values)
{
    Reply r{};
    r.context = {session, domain, 0, 199, k, 400};
    assert(values.size() <= 24);
    for (auto v : values) r.values[r.count++] = v;
    return r;
}
static unsigned rows(unsigned d) { return d ? 29 : 28; }
static uint32_t level(unsigned d, unsigned row) { return d * 2000 + 20 * (row + 1); }
static uint32_t key(unsigned d, unsigned row, bool indexed)
{
    return indexed ? 0x51234567 - row * 19 - d : level(d, row);
}
static Table table(unsigned d, bool indexed, bool fast = true, bool complete = true,
                   unsigned version = 0, unsigned attr = 4, uint64_t stamp = 400)
{
    Table t;
    if (!version) version = indexed ? 0x40000u : 0x30000u;
    auto v = record(Kind::Version, d, {version});
    auto a = record(Kind::Attributes, d, {2, 0, 0, 0});
    if (attr < 4) a.values[attr] ^= 1u;
    unsigned flags = (fast ? (1u << 27) : 0) | (indexed ? (1u << 25) : 0);
    auto h = record(Kind::Domain, d, {flags, 7, 500, 10, 0, 0, 0, 0});
    assert(t.begin(v, a, h) == ok);
    for (unsigned i = 0; complete && i < rows(d); ++i) {
        auto r = record(Kind::Levels, d, {1u | ((rows(d)-1-i) << 16), level(d, i), i, 12});
        r.context.skip = i;
        r.context.observedAt = stamp;
        if (version == 0x40000u) {
            r.values[r.count++] = i ? 100 + d * 30 + i : 0;
            r.values[r.count++] = key(d, i, indexed);
        }
        assert(t.append(r) == ok);
    }
    assert(t.ready() == complete);
    return t;
}
static void put(Payload &p, unsigned pos, uint32_t word)
{
    assert(pos < 2);
    for (unsigned i = 0; i < 4; ++i) p.bytes[4*pos + i] = uint8_t(word >> (8*i));
}
static Descriptor description(unsigned d, Kind target, uint64_t b)
{
    auto m = record(Kind::MessageAttributes, 0, {1});
    auto c = record(Kind::FastMetadata, d, {0, 8, uint32_t(b), uint32_t(b >> 32),
        target == Kind::Limits ? 8u : 4u, 0, 0, 0, 0, 0, 0});
    m.context.subject = c.context.subject = uint8_t(target);
    c.context.observedAt = 800;
    return {m, c, epoch, fixture, 64, true};
}
static Samples capture(unsigned d, unsigned i, bool indexed)
{
    Samples x{};
    const uint64_t b = fixture + 16*d, stamp = 2010 + 5*d;
    x.limits = description(d, Kind::Limits, b);
    x.level = description(d, Kind::Level, b + 8);
    x.first = {session, epoch, b, stamp, stamp+2, d, 8, Kind::Limits, {}, true};
    put(x.first, 0, key(d, rows(d)-2, indexed));
    put(x.first, 1, key(d, 1, indexed));
    x.current = {session, epoch, b+8, stamp+100, stamp+102, d, 4, Kind::Level, {}, true};
    put(x.current, 0, key(d, i, indexed));
    x.last = x.first;
    x.last.beforeTick += 200;
    x.last.afterTick += 200;
    return x;
}
static Owner owner()
{
    Owner o{{}, session, epoch, infiniti_pdp::base, 2000, 2300, 19200000, 0x13, true};
    for (unsigned i = 0; i < 32; ++i) o.board.fdtSha256[i] = auditedFdt[i];
    o.board.cpuDomain[6] = o.board.cpuDomain[7] = 1;
    o.board.txOffset = 256;
    o.board.slotBytes = 128;
    o.board.rxMasks[0] = 7;
    o.board.rxMasks[1] = 8;
    assert(matches(o.board));
    return o;
}
int main()
{
    unsigned good = 0, rejected = 0;
    Pair out{};
    for (bool idx : {false, true}) {
        const auto e = table(0, idx), p = table(1, idx);
        const auto o = owner();
        for (unsigned i = 0; i < rows(0); ++i) for (unsigned j = 0; j < rows(1); ++j) {
            Samples s[2]{capture(0, i, idx), capture(1, j, idx)};
            assert(observe(o, e, p, s, out) == ok);
            for (unsigned d = 0; d < 2; ++d) {
                const auto &r = out.domain[d];
                const auto row = d ? j : i;
                assert(r.current.key == key(d, row, idx));
                assert(r.current.performance == level(d, row));
                assert(r.current.observedAt == s[d].current.afterTick);
                assert(r.first.maximum.observedAt == s[d].first.afterTick);
                assert(r.last.maximum.observedAt == s[d].last.afterTick);
                assert(r.first.maximum.performance == level(d, rows(d)-2));
                assert(r.last.minimum.performance == level(d, 1));
                assert(r.withinLimits == (row >= 1 && row < rows(d)-1));
                if (idx && !row) assert(!r.current.hertz && r.current.source == Frequency::Unreported);
                else if (idx) assert(r.current.hertz == 1000u*(100+d*30+row) &&
                                    r.current.source == Frequency::Indicative);
                else assert(r.current.hertz == 50000ULL*level(d, row) &&
                            r.current.source == Frequency::SustainedRatio);
            }
            ++good;
        }
        Samples s[2]{capture(0, 2, idx), capture(1, 5, idx)};
        auto bad = [&](auto mutate) {
            Owner x = o;
            Samples f[2]{s[0], s[1]};
            mutate(x, f);
            out.domain[0].current.observedAt = out.domain[1].current.observedAt = 9999;
            assert(observe(x, e, p, f, out) != ok);
            for (const auto &r : out.domain) assert(!r.current.observedAt && !r.withinLimits &&
                !r.first.maximum.observedAt && !r.last.maximum.observedAt);
            ++rejected;
        };
        bad([](Owner &x, auto &) { x.qualified = false; });
        bad([](Owner &x, auto &) { ++x.pdpBase; });
        bad([](Owner &x, auto &) { ++x.session; });
        bad([](Owner &x, auto &) { ++x.generation; });
        bad([](Owner &x, auto &) { x.board.cpuDomain[5] = 1; });
        bad([](Owner &x, auto &) { x.board.fdtSha256[11] ^= 1; });
        bad([](Owner &x, auto &) { x.ticksPerSecond = 1000000; });
        bad([](Owner &x, auto &) { x.protocol = 0x80; });
        bad([](Owner &x, auto &) { x.earliestTick = 2012; });
        bad([](Owner &x, auto &) { x.nowTick = 2216; });
        assert(observe(o, e, table(1, idx, false), s, out) == Error::NoFastChannel);
        assert(observe(o, table(0, idx, true, false), p, s, out) == Error::Incomplete);
        assert(observe(o, p, e, s, out) == Error::Unmatched);
        // Even when both independent payloads and their keys are valid,
        // a session cannot negotiate two different Performance versions.
        Samples mix[2]{s[0], capture(1, 5, !idx)};
        const auto other = table(1, !idx);
        assert(observe(o, e, other, mix, out) == Error::Unmatched);
        assert(!out.domain[0].current.observedAt && !out.domain[1].current.observedAt);
        ++rejected;
        const auto e4 = table(0, idx, true, true, 0x40000);
        const auto p4 = table(1, !idx, true, true, 0x40000);
        assert(observe(o, e4, p4, mix, out) == ok);
        for (unsigned k = 0; k < 4; ++k) {
            const auto wrong = table(1, idx, true, true, 0, k);
            assert(observe(o, e, wrong, s, out) == Error::Unmatched);
            assert(!out.domain[0].current.observedAt && !out.domain[1].current.observedAt);
            ++rejected;
        }
        const auto before = s[0].first.beforeTick;
        const auto exact = table(1, idx, true, true, 0, 4, before);
        assert(observe(o, e, exact, s, out) == ok);
        for (auto at : {before + 1, o.nowTick, o.nowTick + 1}) {
            const auto later = table(1, idx, true, true, 0, 4, at);
            assert(observe(o, e, later, s, out) == Error::Incomplete);
            assert(!out.domain[0].current.observedAt && !out.domain[1].current.observedAt);
            ++rejected;
        }
        for (unsigned d = 0; d < 2; ++d) {
            auto reject = [&](auto change) { bad([&](auto &, auto &v) { change(v[d]); }); };
            reject([](auto &v) { v.current.subject = Kind::Limits; });
            reject([](auto &v) { v.current.coherent = false; });
            reject([](auto &v) { v.last.generation++; });
            reject([](auto &v) { v.first.session++; });
            reject([](auto &v) { ++v.current.base; });
            reject([](auto &v) { ++v.last.domain; });
            reject([](auto &v) { v.current.beforeTick = v.first.beforeTick; });
            reject([](auto &v) { v.last.afterTick = v.last.beforeTick-1; });
            reject([](auto &v) { v.first.afterTick = v.current.afterTick + 1; });
            reject([](auto &v) { put(v.current, 0, UINT32_MAX); });
            reject([&](auto &v) { put(v.last, 1, key(d, 2, idx)); });
            reject([&](auto &v) { put(v.first, 1, key(d, rows(d)-1, idx)); });
            reject([](auto &v) { v.level.channel.context.subject = 7; });
            reject([](auto &v) { v.limits.message.values[0] = 0; });
            reject([](auto &v) { v.level.generation++; });
            reject([](auto &v) { v.level.readOnly = false; });
            reject([](auto &v) { v.level.base++; v.level.length = 2; });
            reject([](auto &v) { v.limits.length = UINT64_MAX; });
            reject([](auto &v) { v.level.channel.context.observedAt = 2111; });
            reject([](auto &v) { v.limits.message.context.observedAt = 840; });
            reject([](auto &v) { v.limits.channel.values[0] |= 1; });
            reject([](auto &v) { v.level.channel.values[2] |= 1; });
            reject([](auto &v) { v.level.channel.values[3] = 0; });
            reject([](auto &v) { v.level.channel.values[4] = 8; });
            reject([](auto &v) { v.level.channel.status = -6; });
            reject([&](auto &v) {
                v.current.base = v.first.base + 4;
                v.level = description(d, Kind::Level, v.current.base);
            });
            reject([&](auto &v) {
                v.current.base = s[1-d].current.base;
                v.level = description(d, Kind::Level, v.current.base);
            });
            reject([&](auto &v) {
                v.current.base = infiniti_pdp::base + 256;
                v.level = description(d, Kind::Level, v.current.base);
                v.level.base = infiniti_pdp::base;
                v.level.length = infiniti_pdp::bytes;
            });
            for (unsigned n = 0; n < 256; ++n) {
                if (n != 4) reject([&](auto &v) { v.current.size = n; });
                if (n != 8) reject([&](auto &v) { v.first.size = n; });
            }
        }
    }
    std::printf("PASS synthetic GET table pairs=%u rejects=%u, v3 + v4 sparse keys, separate limits and readback\n", good, rejected);
}
