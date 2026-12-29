// SPDX-License-Identifier: BSD-2-Clause-Patent
// Host ASan+UBSan verification for PLK110 SM8850 CPU DVFS (InfinitiCpuDvfs.h).
#include "InfinitiCpuDvfs.h"
#include "InfinitiMiniClpc.h"
#include <atomic>
#include <cassert>
#include <cstdio>
#include <cstring>
#include <thread>
#include <vector>

using namespace infiniti_dvfs;

namespace {

struct FakeDomainModel {
    uint32_t flags = 0;
    uint32_t rateLimitUs = 0;
    uint32_t sustainedKHz = 0;
    uint32_t sustainedPerf = 0;
    std::vector<OppEntry> opps;
    uint32_t currentKey = 0;
    uint32_t limitMinKey = 0;
    uint32_t limitMaxKey = 0;
    bool limitsSupported = true;
    bool allowLimitsSet = true;
    bool keepLimitsOnSet = false;
    bool allowLevelSet = true;
    bool fastSupported = false;
    bool fastWorks = true;
    bool fastGetSupported = false;
    bool useRawFastAttr = false;
    uint32_t fastAttrRaw = 0;
    bool useRawFastRate = false;
    uint32_t fastRateRaw = 0;
    uint32_t fastGetAttrRaw = 0;
    bool useFastOverrideKey = false;
    uint32_t fastOverrideKey = 0;
    FastChannelInfo fast{};
    FastChannelInfo fastGet{};
    unsigned pageSize = 4;
};

struct FakeScmiHarness {
    uint32_t txSlot[32]{}; // 128 bytes = 32 words
    uint32_t version = 0x40000u;
    uint32_t totalDomains = 2u;
    FakeDomainModel dom[2]{};
    uint64_t timeUs = 10000ULL;
    unsigned doorbells = 0;
    unsigned levelSets = 0;
    unsigned limitsSets = 0;

    // Fault injection knobs
    bool stuckBusyBeforeSend = false;
    bool timeoutOnReply = false;
    bool setLinkErrorOnReply = false;
    bool corruptTokenOnReply = false;
    bool corruptLengthOnReply = false;
    bool corruptFlagsOnReply = false;
    bool failNextCallRemote = false;
    int32_t injectedRemoteStatus = -8;
    bool rejectUnknownKeys = true;

    FakeScmiHarness()
    {
        txSlot[kShmemStatusOff / 4] = kScmiFree;
        txSlot[kShmemFlagsOff / 4] = 0u;
    }

    uint32_t readShmem(unsigned offset) const
    {
        assert((offset & 3u) == 0 && offset < kPdpSlotBytes);
        return txSlot[offset / 4];
    }

    void writeShmem(unsigned offset, uint32_t value)
    {
        assert((offset & 3u) == 0 && offset < kPdpSlotBytes);
        txSlot[offset / 4] = value;
    }

    void barrier() const {}

    uint64_t nowUs() const { return timeUs; }

    void delayUs(unsigned us) { timeUs += us; }

    void ringDoorbell(uint32_t value)
    {
        assert(value != 0);
        ++doorbells;
        if (timeoutOnReply) return;

        const uint32_t header = txSlot[kShmemHeaderOff / 4];
        const uint8_t msgId = uint8_t(header & 0xffu);
        const uint8_t proto = uint8_t((header >> 10) & 0xffu);
        assert(proto == kScmiProtoPerf);
        const uint32_t reqLen = txSlot[kShmemLengthOff / 4];
        assert(reqLen >= 4u && (reqLen & 3u) == 0);
        const unsigned nArgs = (reqLen - 4u) / 4u;
        const uint32_t *args = &txSlot[kShmemPayloadOff / 4];

        auto finish = [&](int32_t status, const std::vector<uint32_t> &words) {
            uint32_t replyHdr = header;
            if (corruptTokenOnReply) replyHdr ^= (1u << 18);
            txSlot[kShmemHeaderOff / 4] = replyHdr;
            txSlot[kShmemPayloadOff / 4] = static_cast<uint32_t>(status);
            for (size_t i = 0; i < words.size(); ++i)
                txSlot[kShmemPayloadOff / 4 + 1 + i] = words[i];
            txSlot[kShmemLengthOff / 4] = corruptLengthOnReply ? 108u :
                static_cast<uint32_t>(8u + words.size() * 4u);
            if (corruptFlagsOnReply) txSlot[kShmemFlagsOff / 4] = 0x4u;
            txSlot[kShmemStatusOff / 4] = setLinkErrorOnReply ? (kScmiFree | kScmiError) : kScmiFree;
        };

        if (failNextCallRemote) {
            failNextCallRemote = false;
            finish(injectedRemoteStatus, {});
            return;
        }

        switch (msgId) {
        case kMsgVersion:
            assert(nArgs == 0);
            finish(0, {version});
            break;
        case kMsgProtocolAttributes:
            assert(nArgs == 0);
            finish(0, {totalDomains, 0u, 0u, 0u});
            break;
        case kMsgDomainAttributes: {
            assert(nArgs == 1 && args[0] < 2);
            const auto &d = dom[args[0]];
            finish(0, {d.flags, d.rateLimitUs, d.sustainedKHz, d.sustainedPerf, 0u, 0u, 0u, 0u});
            break;
        }
        case kMsgDescribeLevels: {
            assert(nArgs == 2 && args[0] < 2);
            const auto &d = dom[args[0]];
            const unsigned skip = args[1];
            assert(skip < d.opps.size());
            const unsigned rem = unsigned(d.opps.size()) - skip;
            const unsigned take = rem > d.pageSize ? d.pageSize : rem;
            const unsigned left = rem - take;
            std::vector<uint32_t> w;
            w.push_back(take | (left << 16));
            const bool v4 = (version >> 16) >= 4u;
            for (unsigned i = 0; i < take; ++i) {
                const auto &o = d.opps[skip + i];
                w.push_back(o.perf);
                w.push_back(100u + (skip + i) * 10u);
                w.push_back(o.latencyUs);
                if (v4) {
                    w.push_back(o.freqKHz);
                    w.push_back(o.key);
                }
            }
            finish(0, w);
            break;
        }
        case kMsgLimitsGet: {
            assert(nArgs == 1 && args[0] < 2);
            const auto &d = dom[args[0]];
            if (!d.limitsSupported) { finish(-8, {}); break; }
            finish(0, {d.limitMaxKey, d.limitMinKey});
            break;
        }
        case kMsgLimitsSet: {
            assert(nArgs == 3 && args[0] < 2);
            auto &d = dom[args[0]];
            ++limitsSets;
            if (!d.allowLimitsSet) { finish(-8, {}); break; }
            if (!d.keepLimitsOnSet) {
                d.limitMaxKey = args[1];
                d.limitMinKey = args[2];
            }
            finish(0, {});
            break;
        }
        case kMsgLevelGet: {
            assert(nArgs == 1 && args[0] < 2);
            finish(0, {dom[args[0]].currentKey});
            break;
        }
        case kMsgLevelSet: {
            assert(nArgs == 2 && args[0] < 2);
            auto &d = dom[args[0]];
            ++levelSets;
            if (rejectUnknownKeys) {
                bool known = false;
                for (const auto &o : d.opps) if (o.key == args[1]) known = true;
                assert(known && "DVFS wrote an OPP key not returned by DESCRIBE_LEVELS!");
            }
            if (!d.allowLevelSet) { finish(-8, {}); break; }
            d.currentKey = args[1];
            finish(0, {});
            break;
        }
        case kMsgDescribeFastChannel: {
            assert(nArgs == 2 && args[0] < 2);
            const auto &d = dom[args[0]];
            if (args[1] == kMsgLevelGet) {
                if (!d.fastGetSupported) {
                    finish(-8, {});
                    break;
                }
                const auto &fg = d.fastGet;
                finish(0, {
                    d.fastGetAttrRaw, fg.rateLimitUs,
                    uint32_t(fg.chanAddr), uint32_t(fg.chanAddr >> 32), fg.chanSize,
                });
                break;
            }
            if (!d.fastSupported || args[1] != kMsgLevelSet) {
                finish(-8, {});
                break;
            }
            const auto &f = d.fast;
            uint32_t widthEnc = 0u;
            switch (f.dbWidthBytes) {
            case 1u: widthEnc = 0u; break;
            case 2u: widthEnc = 1u; break;
            case 4u: widthEnc = 2u; break;
            case 8u: widthEnc = 3u; break;
            default: widthEnc = 0u; break;
            }
            // ARM DEN0056E §4.5.3.13: Bit[0]=hasDoorbell, Bits[2:1]=log2(dbWidthBytes).
            const uint32_t attr = d.useRawFastAttr ? d.fastAttrRaw :
                (f.hasDoorbell ? (1u | (widthEnc << 1)) : 0u);
            const uint32_t rateWord = d.useRawFastRate ? d.fastRateRaw : f.rateLimitUs;
            finish(0, {
                attr, rateWord,
                uint32_t(f.chanAddr), uint32_t(f.chanAddr >> 32), f.chanSize,
                uint32_t(f.dbAddr), uint32_t(f.dbAddr >> 32),
                uint32_t(f.dbSetMask), uint32_t(f.dbSetMask >> 32),
                uint32_t(f.dbPreserveMask), uint32_t(f.dbPreserveMask >> 32),
            });
            break;
        }
        default:
            finish(-8, {});
            break;
        }
    }
};

struct FakeFastOps {
    FakeScmiHarness *scmi = nullptr;
    bool mapOk[2]{true, true};
    bool mapGetOk[2]{true, true};
    bool fastGetMapped[2]{false, false};
    unsigned writes[2]{};
    unsigned dbReads[2]{};
    unsigned dbWrites[2]{};
    mutable unsigned fastGetReads[2]{};
    uint8_t lastDbWidth[2]{};
    uint64_t dbReg[2]{0x12340000ULL, 0x56780000ULL};

    bool map(unsigned d, const FastChannelInfo &info)
    {
        return d < 2 && info.valid && mapOk[d];
    }

    bool mapGet(unsigned d, const FastChannelInfo &info)
    {
        if (d >= 2 || !info.valid || !mapGetOk[d]) return false;
        fastGetMapped[d] = true;
        return true;
    }

    bool readLevel(unsigned d, uint32_t &keyOut) const
    {
        if (d >= 2 || !fastGetMapped[d]) return false;
        ++fastGetReads[d];
        keyOut = scmi->dom[d].currentKey;
        return true;
    }

    bool writeLevel(unsigned d, const FastChannelInfo &info, uint32_t key)
    {
        if (d >= 2 || !info.valid) return false;
        ++writes[d];
        auto &model = scmi->dom[d];
        bool known = false;
        for (const auto &o : model.opps) if (o.key == key) known = true;
        assert(known && "FastChannel wrote an OPP key not returned by DESCRIBE_LEVELS!");
        if (info.hasDoorbell) {
            const bool ok = ringFastDoorbell(
                info,
                [this, d](uint8_t w) -> uint64_t {
                    ++dbReads[d];
                    switch (w) {
                    case 1u: return uint8_t(dbReg[d]);
                    case 2u: return uint16_t(dbReg[d]);
                    case 4u: return uint32_t(dbReg[d]);
                    case 8u: return dbReg[d];
                    default: assert(false); return 0ULL;
                    }
                },
                [this, d](uint8_t w, uint64_t v) {
                    ++dbWrites[d];
                    lastDbWidth[d] = w;
                    switch (w) {
                    case 1u: dbReg[d] = uint8_t(v); break;
                    case 2u: dbReg[d] = uint16_t(v); break;
                    case 4u: dbReg[d] = uint32_t(v); break;
                    case 8u: dbReg[d] = v; break;
                    default: assert(false); break;
                    }
                });
            if (!ok) return false;
        }
        if (model.fastWorks) {
            model.currentKey = model.useFastOverrideKey ? model.fastOverrideKey : key;
        }
        return true;
    }
};

FakeScmiHarness makePlk110V4Harness(bool indexed, bool withFastChannel)
{
    FakeScmiHarness h;
    h.version = 0x40000u;

    // Realistic PLK110 dynamic OPP tables: E-cluster up to 3.6288 GHz (28 OPPs),
    // P-cluster up to 4.608 GHz (29 OPPs) — returned by firmware, NEVER hardcoded in driver!
    static constexpr uint32_t eKhz[28] = {
        384000, 537600, 691200, 787200, 883200, 998400, 1113600, 1228800, 1324800, 1440000,
        1555200, 1670400, 1785600, 1900800, 1996800, 2112000, 2227200, 2361600, 2496000, 2611200,
        2745600, 2899200, 3033600, 3187200, 3302400, 3398400, 3513600, 3628800
    };
    static constexpr uint32_t pKhz[29] = {
        768000, 883200, 1017600, 1132800, 1267200, 1382400, 1497600, 1632000, 1747200, 1862400,
        1977600, 2112000, 2227200, 2438400, 2668800, 2880000, 3129600, 3398400, 3648000, 3763200,
        3859200, 3974400, 4070400, 4185600, 4262400, 4339200, 4396800, 4512000, 4608000
    };

    const uint32_t baseFlags = (1u << 31) | (1u << 30) |
        (withFastChannel ? (1u << 27) : 0u) | (indexed ? (1u << 25) : 0u);

    h.dom[0].flags = baseFlags;
    h.dom[0].rateLimitUs = 4000u;
    h.dom[0].sustainedKHz = 3628800u;
    h.dom[0].sustainedPerf = 28u;
    h.dom[0].pageSize = 4u;
    for (unsigned i = 0; i < 28u; ++i) {
        const uint32_t perf = 100u + i * 10u;
        const uint32_t key = indexed ? (i * 2u) : perf;
        h.dom[0].opps.push_back({key, perf, eKhz[i], 20u});
    }
    // Boot parked at E=1.6704 GHz (idx 11), P=1.7472 GHz (idx 8)
    h.dom[0].currentKey = h.dom[0].opps[11].key;
    h.dom[0].limitMinKey = h.dom[0].opps[0].key;
    h.dom[0].limitMaxKey = h.dom[0].opps[11].key; // parked boot ceiling!

    h.dom[1].flags = baseFlags;
    h.dom[1].rateLimitUs = 4000u;
    h.dom[1].sustainedKHz = 4608000u;
    h.dom[1].sustainedPerf = 29u;
    h.dom[1].pageSize = 3u;
    for (unsigned i = 0; i < 29u; ++i) {
        const uint32_t perf = 200u + i * 10u;
        const uint32_t key = indexed ? (50u + i) : perf;
        h.dom[1].opps.push_back({key, perf, pKhz[i], 20u});
    }
    h.dom[1].currentKey = h.dom[1].opps[8].key;
    h.dom[1].limitMinKey = h.dom[1].opps[0].key;
    h.dom[1].limitMaxKey = h.dom[1].opps[8].key; // parked boot ceiling!

    if (withFastChannel) {
        h.dom[0].fastSupported = true;
        h.dom[0].fast = {true, true, 4u, 1000u, 0x19980200ULL, 4u,
                         0x19980104ULL, 0x1ULL, 0xffff0000ULL};
        h.dom[1].fastSupported = true;
        h.dom[1].fast = {true, true, 8u, 1000u, 0x1a980200ULL, 4u,
                         0x1a980108ULL, 0x10ULL, 0xffffffff00000000ULL};
    }
    return h;
}

void testScmiProbeRange()
{
    // Firmware may apply a narrower range than requested. Probe only a
    // permitted key even if the previously sampled level is far outside.
    for (bool useFast : {false, true}) {
        for (bool above : {false, true}) {
            auto h = makePlk110V4Harness(true, useFast);
            auto &d = h.dom[0];
            d.keepLimitsOnSet = true;
            ScmiClient client;
            auto disc = client.discover(h);
            auto &dom = disc.domains[0];
            assert(disc.ok && dom.initialIdx == 11);
            d.limitMinKey = d.opps[above ? 2 : 20].key;
            d.limitMaxKey = d.opps[above ? 5 : 23].key;
            FakeFastOps fast{&h};
            client.probeDomainControl(h, fast, dom, true);
            assert(h.limitsSets == 1 && dom.initialIdx == (above ? 5u : 20u));
            assert(dom.probeDiag.probeKey == (above ? d.limitMaxKey : d.limitMinKey));
            assert(dom.mode == (useFast ? TransportMode::FastChannel : TransportMode::ScmiMessage));
        }
    }
    // An ACK followed by a failed, unknown or inverted readback must not
    // lead to a speculative FastChannel or message-based LEVEL_SET.
    for (int failure = 0; failure < 3; ++failure) {
        auto h = makePlk110V4Harness(true, true);
        ScmiClient client;
        auto disc = client.discover(h);
        auto &d = h.dom[0];
        d.keepLimitsOnSet = true;
        if (failure == 0) d.limitsSupported = false;
        if (failure == 1) d.limitMaxKey = UINT32_MAX;
        if (failure == 2) d.limitMinKey = d.opps[12].key;
        FakeFastOps fast{&h};
        client.probeDomainControl(h, fast, disc.domains[0], true);
        assert(h.limitsSets == 1 && !h.levelSets && !fast.writes[0]);
        assert(disc.domains[0].mode == TransportMode::ObserverOnly);
    }
    // A rejected LIMITS_SET preserves the known range. A partial move
    // outside its single allowed OPP cannot validate a FastChannel.
    auto h = makePlk110V4Harness(true, true);
    auto &d = h.dom[0];
    d.limitMinKey = d.limitMaxKey = d.opps[5].key;
    d.allowLimitsSet = false;
    d.useFastOverrideKey = true;
    d.fastOverrideKey = d.opps[9].key;
    ScmiClient client;
    auto disc = client.discover(h);
    FakeFastOps fast{&h};
    client.probeDomainControl(h, fast, disc.domains[0], true);
    assert(fast.writes[0] == 1 && h.levelSets == 1 && d.currentKey == d.limitMaxKey);
    assert(disc.domains[0].mode == TransportMode::ScmiMessage);
}

void testDynamicDiscoveryAndTransports()
{
    // 1. PLK110 v4 indexed with FastChannel (32-bit + 64-bit doorbells) & boot limit unlock
    {
        auto h = makePlk110V4Harness(true, true);
        ScmiClient client;
        auto disc = client.discover(h);
        assert(disc.ok && disc.version == 0x40000u && disc.totalDomains == 2u);
        assert(disc.domains[0].count == 28u && disc.domains[0].opps[0].freqKHz == 384000u);
        assert(disc.domains[0].opps[27].freqKHz == 3628800u && disc.domains[0].initialIdx == 11u);
        assert(disc.domains[0].fwMaxIdx == 11u && disc.domains[0].fastSet.valid &&
               disc.domains[0].fastSet.dbWidthBytes == 4u && disc.domains[0].fcDiag.fcAttr == 0x5u);
        assert(disc.domains[1].count == 29u && disc.domains[1].opps[0].freqKHz == 768000u);
        assert(disc.domains[1].opps[28].freqKHz == 4608000u && disc.domains[1].initialIdx == 8u);
        assert(disc.domains[1].fwMaxIdx == 8u && disc.domains[1].fastSet.valid &&
               disc.domains[1].fastSet.dbWidthBytes == 8u && disc.domains[1].fcDiag.fcAttr == 0x7u);

        FakeFastOps fast{&h};
        client.probeDomainControl(h, fast, disc.domains[0], true);
        client.probeDomainControl(h, fast, disc.domains[1], true);
        assert(disc.domains[0].mode == TransportMode::FastChannel);
        assert(disc.domains[1].mode == TransportMode::FastChannel);
        assert(disc.domains[0].initialIdx == 13u && disc.domains[1].initialIdx == 10u);
        assert(disc.domains[0].fwMaxIdx == 27u && disc.domains[1].fwMaxIdx == 28u);
        assert(fast.writes[0] == 1u && fast.writes[1] == 1u);
        assert(fast.dbReads[0] == 1u && fast.dbReads[1] == 1u);
        assert(fast.lastDbWidth[0] == 4u && fast.lastDbWidth[1] == 8u);
        assert(fast.dbReg[0] == 0x12340001ULL);
        assert(fast.dbReg[1] == 0x0000000000000010ULL);
        assert(h.levelSets == 0u);
    }

    // 2. FastChannel unavailable/broken on domain 1 -> clean fallback to SCMI 0x07 LEVEL_SET
    {
        auto h = makePlk110V4Harness(false, true);
        h.dom[1].fastWorks = false;
        ScmiClient client;
        auto disc = client.discover(h);
        assert(disc.ok);
        FakeFastOps fast{&h};
        client.probeDomainControl(h, fast, disc.domains[0], true);
        client.probeDomainControl(h, fast, disc.domains[1], true);
        assert(disc.domains[0].mode == TransportMode::FastChannel);
        assert(disc.domains[1].mode == TransportMode::ScmiMessage);
        assert(h.levelSets == 1u);
    }

    // 3. FastChannel disabled + SCMI 0x07 refused -> cleanly stays ObserverOnly
    {
        auto h = makePlk110V4Harness(true, false);
        h.dom[1].allowLevelSet = false;
        ScmiClient client;
        auto disc = client.discover(h);
        assert(disc.ok);
        FakeFastOps fast{&h};
        client.probeDomainControl(h, fast, disc.domains[0], true);
        client.probeDomainControl(h, fast, disc.domains[1], true);
        assert(disc.domains[0].mode == TransportMode::ScmiMessage);
        assert(disc.domains[1].mode == TransportMode::ObserverOnly);
    }

    // 4. SCMI v3 (3-word DESCRIBE_LEVELS, sustained ratio kHz, including 0-based perf level 0)
    {
        FakeScmiHarness h;
        h.version = 0x30000u;
        for (unsigned d = 0; d < 2; ++d) {
            h.dom[d].flags = (1u << 30);
            h.dom[d].sustainedKHz = d ? 4608000u : 3628800u;
            h.dom[d].sustainedPerf = 9u;
            h.dom[d].pageSize = 5u;
            for (unsigned i = 0; i < 10u; ++i) {
                h.dom[d].opps.push_back({i, i, 0u, 15u});
            }
            h.dom[d].currentKey = 4u;
            h.dom[d].limitsSupported = false;
        }
        ScmiClient client;
        auto disc = client.discover(h);
        assert(disc.ok && disc.version == 0x30000u);
        assert(!disc.domains[0].indexed && disc.domains[0].count == 10u);
        assert(disc.domains[0].opps[0].freqKHz > 0u &&
               disc.domains[0].opps[0].freqKHz < disc.domains[0].opps[1].freqKHz);
        assert(disc.domains[0].opps[9].freqKHz == 3628800u);
        assert(disc.domains[1].opps[9].freqKHz == 4608000u);
    }

    // 5. FastChannel address validation rejects active RX/TX PDP slots, DRAM >= 0x8c0000000, unaligned, zero
    {
        const uint64_t badAddrs[] = {
            0ULL, 0x19980201ULL,
            kPdpShmemPa, kPdpShmemPa + kPdpSlotBytes - 4ULL,
            kPdpShmemPa + kPdpShmemTxOff, kPdpShmemPa + kPdpShmemTxOff + kPdpSlotBytes - 4ULL,
            kMaxMmioPa, kMaxMmioPa + 0x1000ULL
        };
        for (uint64_t addr : badAddrs) {
            auto h = makePlk110V4Harness(true, true);
            h.dom[0].fast.chanAddr = addr;
            ScmiClient client;
            auto disc = client.discover(h);
            assert(disc.ok && !disc.domains[0].fastSet.valid);
        }
        // Straddling the start of the TX slot must also be rejected.
        assert(rangeOverlapsPdpShmem(kPdpShmemPa + kPdpShmemTxOff - 4ULL, 8ULL));

        // Non-overlapping PDP SRAM regions & nearby SRAM MUST be accepted!
        const uint64_t goodAddrs[] = {
            kPdpShmemPa + kPdpSlotBytes,                     // 0x81f08080 (gap between RX and TX)
            kPdpShmemPa + kPdpShmemTxOff + kPdpSlotBytes,    // 0x81f08180 (after TX slot)
            0x81f00000ULL,                                   // base CPUCP/PDP SRAM outside SMT slots
        };
        for (uint64_t addr : goodAddrs) {
            auto h = makePlk110V4Harness(true, true);
            h.dom[0].fast.chanAddr = addr;
            ScmiClient client;
            auto disc = client.discover(h);
            assert(disc.ok && disc.domains[0].fastSet.valid &&
                   disc.domains[0].fastSet.chanAddr == addr);
        }
    }

    // 6. DEN0056E 8/16/32/64-bit FastChannel doorbells + write-only dbPreserveMask==0 (ZERO reads!)
    {
        struct DbCase {
            uint8_t width;
            uint32_t expectedAttr;
            uint64_t goodDbAddr;
            uint64_t badDbAddr;
            uint64_t setMask;
        };
        const DbCase cases[] = {
            {1u, 0x1u, 0x19980105ULL, 0ULL,          0x5aULL},
            {2u, 0x3u, 0x19980106ULL, 0x19980105ULL, 0x1234ULL},
            {4u, 0x5u, 0x19980104ULL, 0x19980106ULL, 0xdeadbeefULL},
            {8u, 0x7u, 0x19980108ULL, 0x19980104ULL, 0x0102030405060708ULL},
        };
        for (const auto &tc : cases) {
            auto h = makePlk110V4Harness(true, true);
            h.dom[0].fast = {true, true, tc.width, 500u, 0x19980200ULL, 4u,
                             tc.goodDbAddr, tc.setMask, 0ULL}; // write-only doorbell!
            ScmiClient client;
            auto disc = client.discover(h);
            assert(disc.ok && disc.domains[0].fastSet.valid);
            assert(disc.domains[0].fastSet.hasDoorbell);
            assert(disc.domains[0].fastSet.dbWidthBytes == tc.width);
            assert(disc.domains[0].fcDiag.fcAttr == tc.expectedAttr);

            FakeFastOps fast{&h};
            fast.dbReg[0] = 0xfeedfacecafebeefULL;
            client.probeDomainControl(h, fast, disc.domains[0], true);
            assert(disc.domains[0].mode == TransportMode::FastChannel);
            assert(fast.dbReads[0] == 0u && "dbPreserveMask==0 MUST NEVER read write-only doorbell!");
            assert(fast.dbWrites[0] == 1u && fast.lastDbWidth[0] == tc.width);
            assert(fast.dbReg[0] == tc.setMask);

            if (tc.badDbAddr != 0ULL) {
                auto hBad = makePlk110V4Harness(true, true);
                hBad.dom[0].fast = {true, true, tc.width, 500u, 0x19980200ULL, 4u,
                                    tc.badDbAddr, tc.setMask, 0ULL};
                auto discBad = client.discover(hBad);
                assert(discBad.ok && !discBad.domains[0].fastSet.valid);
            }
        }

        // Reserved attr bit 3 (0x9) rejected, while diag still captures raw attr
        auto hRes = makePlk110V4Harness(true, true);
        hRes.dom[0].useRawFastAttr = true;
        hRes.dom[0].fastAttrRaw = 0x9u;
        ScmiClient client;
        auto discRes = client.discover(hRes);
        assert(discRes.ok && !discRes.domains[0].fastSet.valid &&
               discRes.domains[0].fcDiag.fcAttr == 0x9u);
    }

    // 7. Message transport refusal and a missing SET capability are distinct.
    // A writable d1 may use FastChannel even when the SMT message is refused.
    {
        for (int clearCanSetBit = 0; clearCanSetBit < 2; ++clearCanSetBit) {
            auto h = makePlk110V4Harness(true, true);
            h.dom[1].allowLevelSet = false; // SMT SCMI 0x07 returns -8
            if (clearCanSetBit) h.dom[1].flags &= ~(1u << 30);
            h.dom[1].fastGetSupported = true;
            h.dom[1].fastGet = {true, false, 0u, 0u, 0x17610128ULL, 4u, 0ULL, 0ULL, 0ULL};
            h.dom[1].fast = {true, true, 4u, 2000u, 0x81f08180ULL, 4u,
                             0x19980104ULL, 0x1ULL, 0ULL}; // 32-bit write-only doorbell (attr=0x5)
            ScmiClient client;
            auto disc = client.discover(h);
            assert(disc.ok && disc.domains[1].fastGet.valid);
            FakeFastOps fast{&h};
            const auto oldKey = h.dom[1].currentKey;
            client.probeDomainControl(h, fast, disc.domains[1], true);
            assert(fast.fastGetMapped[1]);
            if (clearCanSetBit) {
                assert(disc.domains[1].mode == TransportMode::ObserverOnly);
                assert(!disc.domains[1].fastSet.valid && disc.domains[1].fwMaxIdx == 8u);
                assert(!fast.writes[1] && !fast.dbWrites[1] && !h.limitsSets && !h.levelSets);
                uint32_t key = 0;
                assert(fast.readLevel(1u, key) && key == oldKey);
                continue;
            }
            assert(disc.domains[1].fastSet.valid && disc.domains[1].fastSet.dbWidthBytes == 4u);
            assert(disc.domains[1].mode == TransportMode::FastChannel);
            assert(fast.dbReads[1] == 0u && fast.dbWrites[1] == 1u);
            assert(h.levelSets == 0u);
        }
    }

    // 8. rate_limit upper bits [31:20] masked instead of rejected (Linux driver.c:1918)
    {
        auto h = makePlk110V4Harness(true, true);
        h.dom[0].useRawFastRate = true;
        h.dom[0].fastRateRaw = (0xabcu << 20) | 1234u;
        ScmiClient client;
        auto disc = client.discover(h);
        assert(disc.ok && disc.domains[0].fastSet.valid);
        assert(disc.domains[0].fastSet.rateLimitUs == 1234u);
        assert(disc.domains[0].fcDiag.fcRate == ((0xabcu << 20) | 1234u));
    }

    // 9. Optional fastGet (kMsgLevelGet) discovery + probe via fastGet + partial-step probe acceptance
    {
        auto h = makePlk110V4Harness(true, true);
        h.dom[0].fastGetSupported = true;
        h.dom[0].fastGet = {true, false, 0u, 500u, 0x81f08080ULL, 4u, 0ULL, 0ULL, 0ULL};
        // Domain 1: firmware clamps probeIdx (8 -> 10) to 9 (moved toward probeKey!)
        h.dom[1].useFastOverrideKey = true;
        h.dom[1].fastOverrideKey = h.dom[1].opps[9].key;
        ScmiClient client;
        auto disc = client.discover(h);
        assert(disc.ok && disc.domains[0].fastGet.valid &&
               disc.domains[0].fastGet.chanAddr == 0x81f08080ULL);
        assert(!disc.domains[1].fastGet.valid);

        FakeFastOps fast{&h};
        client.probeDomainControl(h, fast, disc.domains[0], true);
        client.probeDomainControl(h, fast, disc.domains[1], true);
        assert(disc.domains[0].mode == TransportMode::FastChannel);
        assert(disc.domains[0].probeDiag.fastGetMapOk && fast.fastGetReads[0] >= 1u);
        assert(disc.domains[0].probeDiag.fastGotValid &&
               disc.domains[0].probeDiag.fastGotKey == disc.domains[0].opps[13].key);
        assert(disc.domains[1].mode == TransportMode::FastChannel);
        assert(disc.domains[1].initialIdx == 9u);
        assert(disc.domains[1].probeDiag.fastGotValid &&
               disc.domains[1].probeDiag.fastGotKey == disc.domains[1].opps[9].key);

        // Non-zero attr on fastGet must be rejected
        auto hBadFg = makePlk110V4Harness(true, true);
        hBadFg.dom[0].fastGetSupported = true;
        hBadFg.dom[0].fastGetAttrRaw = 1u;
        hBadFg.dom[0].fastGet = {true, false, 0u, 500u, 0x81f08080ULL, 4u, 0ULL, 0ULL, 0ULL};
        auto discBadFg = client.discover(hBadFg);
        assert(discBadFg.ok && !discBadFg.domains[0].fastGet.valid);
    }
}

void testScmiErrorsAndFallbacks()
{
    // Channel reserved TX flags/status
    {
        auto h = makePlk110V4Harness(true, false);
        h.txSlot[kShmemFlagsOff / 4] = 0x2u;
        ScmiClient c;
        auto d = c.discover(h);
        assert(!d.ok && d.error == ScmiError::ChannelReserved && h.doorbells == 0u);
    }
    // Channel busy timeout
    {
        auto h = makePlk110V4Harness(true, false);
        h.txSlot[kShmemStatusOff / 4] = 0u;
        ScmiClient c;
        auto d = c.discover(h);
        assert(!d.ok && d.error == ScmiError::ChannelBusyTimeout && h.doorbells == 0u);
    }
    // Reply timeout
    {
        auto h = makePlk110V4Harness(true, false);
        h.timeoutOnReply = true;
        ScmiClient c;
        auto d = c.discover(h);
        assert(!d.ok && d.error == ScmiError::ReplyTimeout && h.doorbells == 1u);
    }
    // Link error bit on completion
    {
        auto h = makePlk110V4Harness(true, false);
        h.setLinkErrorOnReply = true;
        ScmiClient c;
        auto d = c.discover(h);
        assert(!d.ok && d.error == ScmiError::LinkError);
    }
    // Token mismatch
    {
        auto h = makePlk110V4Harness(true, false);
        h.corruptTokenOnReply = true;
        ScmiClient c;
        auto d = c.discover(h);
        assert(!d.ok && d.error == ScmiError::Unmatched);
    }
    // Malformed length
    {
        auto h = makePlk110V4Harness(true, false);
        h.corruptLengthOnReply = true;
        ScmiClient c;
        auto d = c.discover(h);
        assert(!d.ok && d.error == ScmiError::BadLength);
    }
    // Reserved flags on reply
    {
        auto h = makePlk110V4Harness(true, false);
        h.corruptFlagsOnReply = true;
        ScmiClient c;
        auto d = c.discover(h);
        assert(!d.ok && d.error == ScmiError::BadHeader);
    }
    // Remote failure
    {
        auto h = makePlk110V4Harness(true, false);
        h.failNextCallRemote = true;
        h.injectedRemoteStatus = -3;
        ScmiClient c;
        auto d = c.discover(h);
        assert(!d.ok && d.error == ScmiError::RemoteFailure && d.remoteStatus == -3);
    }
    // Non-ordered OPPs rejected
    {
        auto h = makePlk110V4Harness(true, false);
        h.dom[0].opps[5].perf = h.dom[0].opps[4].perf;
        ScmiClient c;
        auto d = c.discover(h);
        assert(!d.ok && d.error == ScmiError::NotOrdered);
    }
    // Duplicate key rejected
    {
        auto h = makePlk110V4Harness(true, false);
        h.dom[0].opps[6].key = h.dom[0].opps[2].key;
        ScmiClient c;
        auto d = c.discover(h);
        assert(!d.ok && d.error == ScmiError::DuplicateKey);
    }
    // Unknown initial LEVEL_GET rejected
    {
        auto h = makePlk110V4Harness(true, false);
        h.dom[1].currentKey = 0xdeadbeefu;
        ScmiClient c;
        auto d = c.discover(h);
        assert(!d.ok && d.error == ScmiError::UnknownLevel);
    }
}

void testFastLevelChannelSize()
{
    auto h = makePlk110V4Harness(true, true);
    h.dom[0].fast.chanSize = 8u; // LIMITS width, not the LEVEL width.
    h.dom[0].fastGetSupported = true;
    h.dom[0].fastGet = {true, false, 0u, 500u, 0x17610120ULL, 8u, 0ULL, 0ULL, 0ULL};

    ScmiClient client;
    auto disc = client.discover(h);
    assert(disc.ok && disc.domains[0].fcDiag.fcSize == 8u);
    assert(!disc.domains[0].fastSet.valid && !disc.domains[0].fastGet.valid);

    FakeFastOps fast{&h};
    client.probeDomainControl(h, fast, disc.domains[0], true);
    assert(disc.domains[0].mode == TransportMode::ScmiMessage);
    assert(fast.writes[0] == 0u && h.levelSets == 1u);
}

void testFastLevelRateFallback()
{
    auto h = makePlk110V4Harness(true, true);
    h.dom[0].fast.rateLimitUs = 0u;
    ScmiClient client;
    auto disc = client.discover(h);
    assert(disc.ok && disc.domains[0].rateLimitUs == 4000u);
    assert(disc.domains[0].fastSet.valid && disc.domains[0].fastSet.rateLimitUs == 0u);

    FakeFastOps fast{&h};
    client.probeDomainControl(h, fast, disc.domains[0], true);
    assert(disc.domains[0].mode == TransportMode::FastChannel);

    Governor gov;
    const uint64_t t = 100000ULL;
    gov.init(disc, t);
    gov.recordSetResult(0, 0u, t, true);

    auto act = gov.step(t + 1000ULL, {1000u, 0u}, 1ULL, 0ULL);
    assert(!act.setRequested[0]);
    act = gov.step(t + 4000ULL, {1000u, 0u}, 1ULL, 0ULL);
    assert(act.setRequested[0] && act.targetIdx[0] > 0u);
}

void testRateLimitedDisplaySleepDownshift()
{
    auto h = makePlk110V4Harness(true, true);
    ScmiClient client;
    auto disc = client.discover(h);
    assert(disc.ok && disc.domains[0].fastSet.rateLimitUs == 1000u);

    FakeFastOps fast{&h};
    client.probeDomainControl(h, fast, disc.domains[0], true);
    assert(disc.domains[0].mode == TransportMode::FastChannel);

    Governor gov;
    const uint64_t t = 100000ULL;
    gov.init(disc, t);
    gov.recordSetResult(0, disc.domains[0].count - 1u, t, true);

    auto act = gov.step(t + 200ULL, {0u, 0u}, 0ULL, 0ULL, kBootEscortMaxSwaps, true);
    assert(!act.setRequested[0] && act.nextDelayUs == 800ULL);
    act = gov.step(t + 1000ULL, {0u, 0u}, 0ULL, 0ULL, kBootEscortMaxSwaps, true);
    assert(act.setRequested[0] && act.targetIdx[0] == 0u);
    assert(act.nextDelayUs == kSleepPollUs);
}

void testCpuBusyCoverage()
{
    CpuStatusLogTracker log(0u);
    constexpr unsigned caps[kDomains]{100u, 55u};
    const uint64_t dt = kCpuStatusStartupIntervalUs;
    assert(!log.observe(1u, false, false, 0, false, caps, {700u, 0u}, 0x3fu));
    auto o = log.observe(dt, false, false, 0, false, caps, {500u, 900u}, 0x81u);
    assert(o.startup && o.busyPct[0] == 60u && o.busyPct[1] == 90u);
    assert(o.busySamples[0] == 2u && o.busySamples[1] == 1u && o.busyPolls == 2u);
    o = log.observe(2u * dt, false, false, 0, false, caps, {0u, 0u}, 0x01u);
    assert(o.busyPct[0] == 0u && o.busySamples[0] == 1u && !o.busySamples[1]);
    assert(!log.observe(2u * dt + 1, false, false, 0, false, caps, {0u, 1000u}, 0x40u));
    assert(!log.observe(0u, false, false, 0, false, caps, {0u, 0u}, 0u));
    for (unsigned i = 1u; i <= kCpuStatusStartupCount - 2u; ++i) {
        o = log.observe(i * dt, false, false, 0, false, caps, {0u, 7u}, 0x40u);
        assert(o.startup && o.busySamples[1] == 1u && o.busyPm[1] == 7u && !o.busyPct[1]);
    }
    o = log.observe(kCpuStatusStartupCount * dt, false, true, 0, false, caps, {600u, 0u}, 0x3fu);
    assert(o.touch && !o.startup && o.busyPolls == 1u && !o.busySamples[1] && o.busyPm[0] == 600u);
}

void testCpuUtilTracker()
{
    CpuUtilTracker tr;
    CpuSample s0[kCpus]{};
    for (unsigned c = 0; c < kCpus; ++c) s0[c] = {1000ULL, 1000ULL, true};
    auto b0 = tr.update(s0);
    assert(b0.validMask == 0u); // first call only primes baseline

    CpuSample s1[kCpus]{};
    for (unsigned c = 0; c < kCpus; ++c) s1[c] = {1000ULL, 2000ULL, true};
    s1[2] = {1600ULL, 1400ULL, true}; // 600 / 1000 = 600 permille on E
    s1[7] = {1900ULL, 1100ULL, true}; // 900 / 1000 = 900 permille on P
    auto b1 = tr.update(s1);
    assert(b1.validMask == 0xffu);
    assert(b1.peakPermille[0] == 600u && b1.peakPermille[1] == 900u);
    assert(b1.meanPermille[0] == 100u && b1.meanPermille[1] == 450u);

    // Offline core & counter regression safely ignored
    CpuSample s2[kCpus]{};
    std::memcpy(s2, s1, sizeof(s2));
    s2[2].valid = false;
    s2[7].busyMach = 500ULL; // regressed
    s2[6].busyMach += 750ULL;
    s2[6].idleMach += 250ULL;
    auto b2 = tr.update(s2);
    assert((b2.validMask & (1u << 2)) == 0u);
    assert((b2.validMask & (1u << 7)) == 0u);
    assert(b2.peakPermille[1] == 750u && b2.meanPermille[1] == 750u);
}

void testGovernorPolicyBoostAndThermal()
{
    // Iron Rule 1: thermal thresholds (88/93/97 C enter, 84/89/93 C exit, 93 C GPU cross-cap) MUST stay intact.
    static_assert(kThermalTier1Enter == 880 && kThermalTier1Exit == 840, "Tier 1 88/84 C");
    static_assert(kThermalTier2Enter == 930 && kThermalTier2Exit == 890, "Tier 2 93/89 C");
    static_assert(kThermalTier3Enter == 970 && kThermalTier3Exit == 930, "Tier 3 97/93 C");
    static_assert(kGpuCrossCapEnter == 930, "GPU cross-cap 93 C");
    static_assert(kThermalCapPct[0] == 100u && kThermalCapPct[1] == 85u &&
                  kThermalCapPct[2] == 70u && kThermalCapPct[3] == 55u, "thermal caps");
    static_assert(kTouchBoostUs == 120000ULL && kFrameBoostUs == 45000ULL &&
                  kFrameBurstWakeGapUs == 20000ULL && kFrameBurstGapUs == 32000ULL, "converged boost windows");
    static_assert(kTouchFloorPct[0] == 55u && kTouchFloorPct[1] == 52u, "touch floors");
    static_assert(kFrameFloorPct[0] == 48u && kFrameFloorPct[1] == 42u, "frame floors");
    static_assert(kRampUpBusyPermille == 620u && kRampDownBusyPermille == 420u &&
                  kTurboThresholdPct == 75u && kTurboDownBusyPermille == 550u &&
                  kTurboUpBusyPermille == 680u &&
                  kBurstSeedPct[0] == 46u && kBurstSeedPct[1] == 38u &&
                  kC1BoostActivePermille == 150u && kRampDownWindows == 4u &&
                  kComputeBurstDownWindows == 12u &&
                  kComputeBurstKeepBusyPermille == 780u &&
                  kComputeBurstKeepMeanPermille == 450u &&
                  kComputeBurstKeepSmoothedPermille == 700u &&
                  kC0BurstMinMeanPermille == 380u &&
                  kC0QuietBgCapPct == 49u &&
                  kComputeBurstArmUs == 40000ULL && kComputeBurstSustArmUs == 400000ULL &&
                  kComputeBurstShortRelUs == 80000ULL && kComputeBurstSustRelUs == 250000ULL &&
                  kJumpMaxBusyPermille == 920u && kJumpMaxConfirmWindows == 2u &&
                  kJumpMaxClusterMeanPermille == 820u && kSleepSpikeMaxStep == 2u,
                  "Proportional ramp, burst bridge, wide Turbo deadband, and C1 gate invariants");
    static_assert(kActivePollUs == 8000ULL && kIdlePollUs == 12000ULL &&
                  kMidIdlePollUs == 24000ULL && kDeepIdlePollUs == 100000ULL &&
                  kSleepPollUs == 1000000ULL, "poll backoff ladder");
    static_assert(kFastGetSettleUs == 4000ULL && kWiFreshUs == 40000ULL &&
                  kWiTargetUtilPermille == 700u && kWiMissStepOpps == 2u &&
                  kWiRenderFloorPct[0] == 52u && kWiRenderFloorPct[1] == 52u &&
                  kRtRunnableLatBoostUs == 4000u && kNormalRunnableLatBoostUs == 8000u &&
                  kRunnableLatStepOpps == 2u,
                  "fastGet settle, Work Interval & runnable latency constants");
    static_assert(kIopmWarn5EnterDeciC == 850 && kIopmWarn5ExitDeciC == 790 &&
                  kIopmWarn10EnterDeciC == 880 && kIopmWarn10ExitDeciC == 820 &&
                  kIopmEmaTauUs == 3200000ULL && kIopmConfirmUpUs == 1000000ULL &&
                  kIopmConfirmDownUs == 2000000ULL && kIopmRateLimitUpUs == 5000000ULL &&
                  kIopmRateLimitDownUs == 8000000ULL, "Q8 EMA IOPM thermal constants");
    static_assert(kCpuBcmDownHysteresisUs == 140000ULL && kCpuBcmRenderMinTier == 2u &&
                  kBcmUnvoteWord == kBcmCommitBit,
                  "MC4/SH5 BCM constants");

    auto h = makePlk110V4Harness(true, true);
    ScmiClient client;
    auto disc = client.discover(h);
    assert(disc.ok);
    FakeFastOps fast{&h};
    client.probeDomainControl(h, fast, disc.domains[0], true);
    client.probeDomainControl(h, fast, disc.domains[1], true);

    Governor gov;
    uint64_t t = 100000ULL;
    gov.init(disc, t, 0ULL, 0ULL);
    assert(gov.ready());

    // 1. Active upward ramp uses direct rawPeak with zero EWMA lag and no +2 OPP cap!
    //    From probed startE=13 (1.90 GHz) / startP=10 (1.98 GHz), 800 permille immediately scales by 800/620 = 1.29x
    //    (staying below 75% max freq so normal-zone [42%, 62%] deadband applies).
    const unsigned startE = gov.domain(0).curIdx;
    const unsigned startP = gov.domain(1).curIdx;
    const unsigned rampMean[kDomains] = {450u, 450u};
    t += kActivePollUs;
    auto act = gov.step(t, {800u, 800u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, rampMean);
    assert(gov.smoothedBusyPermille(0) == 500u && gov.smoothedBusyPermille(1) == 500u);
    assert(act.setRequested[0] && act.targetIdx[0] > startE + 2u); // no active +2 OPP cap!
    assert(act.setRequested[1] && act.targetIdx[1] > startP + 2u);
    assert(act.nextDelayUs == kActivePollUs);
    gov.recordSetResult(0, act.targetIdx[0], t, true);
    gov.recordSetResult(1, act.targetIdx[1], t, true);

    // Normal-zone deadband [42%, 62%] holds steady with zero ping-pong (< 75% max freq),
    // while > 62% (650 permille) ramps up immediately.
    for (unsigned i = 0; i < 4u; ++i) {
        t += kActivePollUs;
        act = gov.step(t, {550u, 550u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, rampMean);
        assert(!act.setRequested[0] && !act.setRequested[1]);
    }
    const unsigned preRampE = gov.domain(0).curIdx;
    const unsigned preRampP = gov.domain(1).curIdx;
    t += kActivePollUs;
    act = gov.step(t, {650u, 650u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, rampMean);
    assert(act.setRequested[0] && act.targetIdx[0] > preRampE);
    assert(act.setRequested[1] && act.targetIdx[1] > preRampP);
    gov.recordSetResult(0, act.targetIdx[0], t, true);
    gov.recordSetResult(1, act.targetIdx[1], t, true);

    // 1b. High-frequency Turbo wide deadband [55%, 68%] above 75% max freq:
    //     690 ramps up, 600 and 550 hold steady with zero ping-pong, 500 (< 550) drops cleanly.
    gov.syncHardwareIdx(0, 22u); // 3033.6 MHz = 83.6% of 3628.8 MHz (Turbo)
    gov.syncHardwareIdx(1, 20u); // 3859.2 MHz = 83.7% of 4608.0 MHz (Turbo)
    const unsigned turboMean[kDomains] = {500u, 500u};
    t += kActivePollUs;
    act = gov.step(t, {690u, 690u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, turboMean);
    assert(act.setRequested[0] && act.targetIdx[0] > 22u);
    assert(act.setRequested[1] && act.targetIdx[1] > 20u);
    gov.recordSetResult(0, act.targetIdx[0], t, true);
    gov.recordSetResult(1, act.targetIdx[1], t, true);
    const unsigned turboE = gov.domain(0).curIdx;
    const unsigned turboP = gov.domain(1).curIdx;
    for (unsigned i = 0; i < 8u; ++i) {
        t += kActivePollUs;
        const unsigned busy = (i & 1u) ? 550u : 600u;
        act = gov.step(t, {busy, busy}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, turboMean);
        assert(!act.setRequested[0] && !act.setRequested[1]);
    }
    bool turboDroppedE = false, turboDroppedP = false;
    for (unsigned i = 0; i < kRampDownWindows + 1u; ++i) {
        t += kActivePollUs;
        act = gov.step(t, {500u, 500u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, turboMean);
        if (act.setRequested[0]) {
            assert(act.targetIdx[0] < turboE);
            gov.recordSetResult(0, act.targetIdx[0], t, true);
            turboDroppedE = true;
        }
        if (act.setRequested[1]) {
            assert(act.targetIdx[1] < turboP);
            gov.recordSetResult(1, act.targetIdx[1], t, true);
            turboDroppedP = true;
        }
    }
    assert(turboDroppedE && turboDroppedP);

    // Drop to floor (l0) before testing truncated-saturation exponential escape.
    for (unsigned w = 0; w < 12u; ++w) {
        t += kActivePollUs;
        act = gov.step(t, {0u, 0u}, 0ULL, 0ULL);
        if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
        if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
    }
    assert(gov.domain(0).curIdx == 0u && gov.domain(1).curIdx == 0u);

    // 2a/2b. Truncated-saturation exponential escape from floor l0:
    //        On C1 (Prime), single-core burst hits burst seed at 8 ms and full max (l28) at 16 ms.
    //        On C0 (Silver), single-core noise (mean=150 < 380, !touch) stays bounded < 1.8 GHz,
    //        while genuine multi-core load (mean=450) hits burst seed at 8 ms and full max (l27) at 16 ms.
    const unsigned singleMean[kDomains] = {150u, 450u};
    t += kActivePollUs;
    act = gov.step(t, {950u, 950u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, singleMean);
    assert(act.setRequested[0] && gov.domain(0).info.opps[act.targetIdx[0]].freqKHz < 1800000u);
    assert(act.setRequested[1] && act.targetIdx[1] < 28u);
    assert(gov.domain(1).info.opps[act.targetIdx[1]].freqKHz * 100ULL >=
           gov.domain(1).info.opps[28].freqKHz * kBurstSeedPct[1]);
    gov.recordSetResult(0, act.targetIdx[0], t, true);
    gov.recordSetResult(1, act.targetIdx[1], t, true);

    // 16 ms (2nd consecutive >= 92% tick): C1 jumps straight to 4.61 GHz; C0 stays bounded < 1.8 GHz!
    t += kActivePollUs;
    act = gov.step(t, {950u, 950u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, singleMean);
    assert(gov.domain(0).info.opps[act.setRequested[0] ? act.targetIdx[0] : gov.domain(0).curIdx].freqKHz < 1800000u);
    assert(act.setRequested[1] && act.targetIdx[1] == 28u);
    if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
    gov.recordSetResult(1, act.targetIdx[1], t, true);

    for (unsigned w = 0; w < 12u; ++w) {
        t += kActivePollUs;
        act = gov.step(t, {0u, 0u}, 0ULL, 0ULL);
        if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
        if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
    }
    assert(gov.domain(0).curIdx == 0u && gov.domain(1).curIdx == 0u);

    const unsigned mcBurstMean[kDomains] = {450u, 450u};
    t += kActivePollUs;
    act = gov.step(t, {950u, 950u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, mcBurstMean);
    assert(act.setRequested[0] && act.targetIdx[0] < 27u);
    assert(gov.domain(0).info.opps[act.targetIdx[0]].freqKHz * 100ULL >=
           gov.domain(0).info.opps[27].freqKHz * kBurstSeedPct[0]);
    gov.recordSetResult(0, act.targetIdx[0], t, true);
    if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
    t += kActivePollUs;
    act = gov.step(t, {950u, 950u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, mcBurstMean);
    assert(act.setRequested[0] && act.targetIdx[0] == 27u);
    assert(act.setRequested[1] && act.targetIdx[1] == 28u);
    gov.recordSetResult(0, act.targetIdx[0], t, true);
    gov.recordSetResult(1, act.targetIdx[1], t, true);

    // 3. Ramp-down with EWMA + 4-window (32 ms) hysteresis settles cleanly to floor (l0) & agile 12 ms idle poll
    for (unsigned w = 0; w < 12u; ++w) {
        t += kActivePollUs;
        act = gov.step(t, {0u, 0u}, 0ULL, 0ULL);
        if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
        if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
        if (gov.domain(0).curIdx == 0u && gov.domain(1).curIdx == 0u && act.nextDelayUs == kIdlePollUs) break;
    }
    assert(gov.domain(0).curIdx == 0u && gov.domain(1).curIdx == 0u);
    assert(act.nextDelayUs == kIdlePollUs);

    // 2c. Multi-core saturated burst (peak >= 92% AND mean >= 82%) jumps to max OPP in 1 tick (8 ms)!
    const unsigned satMean[kDomains] = {850u, 850u};
    t += kIdlePollUs;
    act = gov.step(t, {920u, 920u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, satMean);
    assert(act.setRequested[0] && act.targetIdx[0] == 27u);
    assert(act.setRequested[1] && act.targetIdx[1] == 28u);
    assert(act.nextDelayUs == kActivePollUs);
    gov.recordSetResult(0, act.targetIdx[0], t, true);
    gov.recordSetResult(1, act.targetIdx[1], t, true);

    // Drop back to floor
    for (unsigned w = 0; w < 12u; ++w) {
        t += kActivePollUs;
        act = gov.step(t, {0u, 0u}, 0ULL, 0ULL);
        if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
        if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
    }
    assert(gov.domain(0).curIdx == 0u && gov.domain(1).curIdx == 0u);

    // 2d. Light 20% load (even with isolated 1-tick spikes) NEVER jumps to 4.608 GHz!
    for (unsigned i = 0; i < 20u; ++i) {
        t += kActivePollUs;
        const unsigned rawE = (i == 10u) ? 940u : 200u;
        const unsigned rawP = (i == 10u) ? 940u : 200u;
        const unsigned meanLight[kDomains] = {200u, 200u};
        act = gov.step(t, {rawE, rawP}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, meanLight);
        if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
        if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
        assert(gov.domain(1).curIdx < 28u);
        assert(gov.domain(1).info.opps[gov.domain(1).curIdx].freqKHz < 2000000u);
    }
    for (unsigned w = 0; w < 12u; ++w) {
        t += kActivePollUs;
        act = gov.step(t, {0u, 0u}, 0ULL, 0ULL);
        if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
        if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
    }
    assert(gov.domain(0).curIdx == 0u && gov.domain(1).curIdx == 0u);

    // 4. Touch boost (120 ms) passes straight through to both C0 (>= 55%) and C1 (>= 52%),
    //    even while C1 rawPeak == 0, and drops both cleanly back to 384/768 MHz on idle expiry!
    t += kIdlePollUs;
    uint64_t touchCnt = 1ULL;
    const uint64_t touchStart = t;
    act = gov.step(t, {0u, 0u}, touchCnt, 0ULL);
    assert(act.touchBoostActive && !act.frameBoostActive);
    assert(act.setRequested[0] && act.setRequested[1]);
    assert(gov.domain(0).info.opps[act.targetIdx[0]].freqKHz * 100ULL >=
           gov.domain(0).info.opps[27].freqKHz * 55ULL);
    assert(gov.domain(1).info.opps[act.targetIdx[1]].freqKHz * 100ULL >=
           gov.domain(1).info.opps[28].freqKHz * 52ULL);
    assert(act.nextDelayUs == kActivePollUs);
    gov.recordSetResult(0, act.targetIdx[0], t, true);
    gov.recordSetResult(1, act.targetIdx[1], t, true);

    // Continuous swipe/drag holds both C0 and C1 floors cleanly without re-doorbelling
    for (unsigned step = 0; step < 18u; ++step) {
        t += kActivePollUs;
        ++touchCnt;
        act = gov.step(t, {0u, 149u}, touchCnt, 0ULL);
        assert(act.touchBoostActive && !act.setRequested[0] && !act.setRequested[1]);
    }

    // Drag one more tick at {0, 0} to verify hold during boost window, then expire
    t += kActivePollUs;
    ++touchCnt;
    const uint64_t lastTouchUs = t;
    assert(lastTouchUs - touchStart >= kTouchBoostUs);
    act = gov.step(t, {0u, 0u}, touchCnt, 0ULL);
    assert(act.touchBoostActive && !act.setRequested[0] && !act.setRequested[1]);

    // Still boosted on both C0 and C1 at 110 ms after last touch
    t = lastTouchUs + 110000ULL;
    act = gov.step(t, {0u, 0u}, touchCnt, 0ULL);
    assert(act.touchBoostActive && !act.setRequested[0] && !act.setRequested[1]);

    // Expires at 120 ms -> fast-drops both C0 and C1 immediately to l0 (384/768 MHz)!
    t = lastTouchUs + kTouchBoostUs;
    act = gov.step(t, {0u, 0u}, touchCnt, 0ULL);
    assert(!act.touchBoostActive);
    assert(act.setRequested[0] && act.targetIdx[0] == 0u);
    assert(act.setRequested[1] && act.targetIdx[1] == 0u);
    assert(act.nextDelayUs == kIdlePollUs);
    gov.recordSetResult(0, act.targetIdx[0], t, true);
    gov.recordSetResult(1, act.targetIdx[1], t, true);

    // 5a. Two isolated 20/10 Hz submits folded into one deep-idle tick are not a burst.
    GpuSubmitBursts gpu;
    auto expectIdleGpu = [&]() {
        act = gov.step(t, {0u, 0u}, touchCnt, gpu.latestFrameBurstUs());
        assert(!act.frameBoostActive && !act.setRequested[0] && !act.setRequested[1]);
        assert(act.nextDelayUs >= kIdlePollUs);
    };
    for (uint64_t heartbeatUs : {50000ULL, 100000ULL}) {
        assert(!gpu.noteSubmit(t));
        assert(!gpu.noteSubmit(t + heartbeatUs));
        t += kDeepIdlePollUs;
        expectIdleGpu();
        t += kDeepIdlePollUs;
    }

    // 5b. Two ticks only 8 ms apart also do not make a burst when their submits are 50 ms apart.
    assert(!gpu.noteSubmit(t));
    t += 42000ULL;
    expectIdleGpu();
    t += kActivePollUs;
    assert(!gpu.noteSubmit(t));
    expectIdleGpu();
    assert(gov.frameBoostEvents() == 0u && gpu.latestWakeBurstUs() == 0ULL);

    // 5c. Real 60 Hz burst (1 submit every 16 ms = every 2nd 8 ms tick) ACTIVATES frameBoost:
    //     C0 gets >= 48% floor, idle C1 stays parked at 768 MHz until C1 rawPeak >= 150!
    t += kDeepIdlePollUs;
    assert(!gpu.noteSubmit(t));
    act = gov.step(t, {0u, 0u}, touchCnt, gpu.latestFrameBurstUs());
    assert(!act.frameBoostActive); // 1st submit alone does not boost yet
    t += kActivePollUs;
    act = gov.step(t, {0u, 0u}, touchCnt, gpu.latestFrameBurstUs());
    assert(!act.frameBoostActive);
    t += kActivePollUs;
    const uint64_t seenWake = gpu.latestWakeBurstUs();
    assert(gpu.noteSubmit(t));
    const uint64_t frameStart = t;
    assert(seenWake != frameStart && gpu.latestWakeBurstUs() == frameStart && gpu.latestFrameBurstUs() == frameStart);
    act = gov.step(t, {0u, 0u}, touchCnt, gpu.latestFrameBurstUs());
    assert(act.frameBoostActive && !act.touchBoostActive);
    assert(gov.frameBoostEvents() == 1u);
    assert(act.setRequested[0] && !act.setRequested[1]);
    assert(gov.domain(0).info.opps[act.targetIdx[0]].freqKHz * 100ULL >=
           gov.domain(0).info.opps[27].freqKHz * 48ULL);
    assert(gov.domain(1).curIdx == 0u);
    assert(act.nextDelayUs == kActivePollUs);
    gov.recordSetResult(0, act.targetIdx[0], t, true);

    // Active C1 (rawBusy >= kC1BoostActivePermille = 150) during frameBoost unlocks C1 >= 42%, while 149 stays parked.
    t = frameStart + 4000ULL;
    act = gov.step(t, {0u, kC1BoostActivePermille - 1u}, touchCnt, gpu.latestFrameBurstUs());
    assert(act.frameBoostActive && !act.setRequested[1] && gov.domain(1).curIdx == 0u);

    t = frameStart + kActivePollUs;
    act = gov.step(t, {0u, kC1BoostActivePermille}, touchCnt, gpu.latestFrameBurstUs());
    assert(act.frameBoostActive && act.setRequested[1]);
    assert(gov.domain(1).info.opps[act.targetIdx[1]].freqKHz * 100ULL >=
           gov.domain(1).info.opps[28].freqKHz * 42ULL);
    gov.recordSetResult(1, act.targetIdx[1], t, true);

    // An isolated submit at +40 ms must not refresh either token or extend the hold.
    t = frameStart + 40000ULL;
    assert(!gpu.noteSubmit(t));
    assert(gpu.latestWakeBurstUs() == frameStart && gpu.latestFrameBurstUs() == frameStart);
    act = gov.step(t, {0u, 0u}, touchCnt, gpu.latestFrameBurstUs());
    assert(act.frameBoostActive);
    if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
    t = frameStart + kFrameBoostUs;
    act = gov.step(t, {0u, 0u}, touchCnt, gpu.latestFrameBurstUs());
    assert(!act.frameBoostActive);
    assert(act.setRequested[0] && act.targetIdx[0] == 0u);
    gov.recordSetResult(0, act.targetIdx[0], t, true);
    if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
    assert(gov.domain(0).curIdx == 0u && gov.domain(1).curIdx == 0u);

    // 5d. Two real 120Hz submits can qualify between ticks, but the hold is measured from the event.
    t += kDeepIdlePollUs;
    assert(!gpu.noteSubmit(t));
    assert(gpu.noteSubmit(t + kActivePollUs));
    t += kMidIdlePollUs;
    act = gov.step(t, {0u, 0u}, touchCnt, gpu.latestFrameBurstUs());
    assert(act.frameBoostActive && gov.frameBoostEvents() == 2u);
    assert(act.setRequested[0] && !act.setRequested[1]);
    gov.recordSetResult(0, act.targetIdx[0], t, true);
    t = gpu.latestFrameBurstUs() + kFrameBoostUs;
    act = gov.step(t, {0u, 0u}, touchCnt, gpu.latestFrameBurstUs());
    assert(!act.frameBoostActive && act.setRequested[0] && act.targetIdx[0] == 0u);
    gov.recordSetResult(0, act.targetIdx[0], t, true);

    // Delayed/invalid snapshots cannot create a new boost (exactly 45 ms is stale).
    t += kDeepIdlePollUs;
    assert(!gpu.noteSubmit(t));
    t += kActivePollUs;
    assert(gpu.noteSubmit(t));
    assert(!gov.step(t - 1, {0u, 0u}, touchCnt, gpu.latestFrameBurstUs()).frameBoostActive);
    t += kFrameBoostUs;
    assert(!gov.step(t, {0u, 0u}, touchCnt, gpu.latestFrameBurstUs()).frameBoostActive);
    assert(gov.frameBoostEvents() == 2u);

    // 6. TSENS soft thermal cap with hysteresis (88/93/97 C enter, 84/89/93 C exit -> 85/70/55%)
    // Jump both clusters to max first (4 sustained >= 92% ticks = 32 ms)
    for (unsigned k = 0; k < kJumpMaxConfirmWindows; ++k) {
        t += kActivePollUs;
        act = gov.step(t, {950u, 950u}, touchCnt, gpu.latestFrameBurstUs(),
                       kBootEscortMaxSwaps, false, satMean);
        if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
        if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
    }
    assert(gov.domain(0).curIdx == 27u && gov.domain(1).curIdx == 28u);

    // 87.9 C stays uncapped (100%)
    gov.updateThermal(1, true, 879);
    assert(gov.thermal().capPct(1) == 100u);

    // Hit 88.0 C (880 deciC) on P-cluster -> immediate cap to <= 85% (even with 95% busy + touch!)
    gov.updateThermal(1, true, 880);
    assert(gov.thermal().capPct(1) == 85u);
    t += kActivePollUs;
    ++touchCnt;
    act = gov.step(t, {950u, 950u}, touchCnt, gpu.latestFrameBurstUs()); // also triggers touch boost!
    assert(act.setRequested[1]);
    assert(gov.domain(1).info.opps[act.targetIdx[1]].freqKHz * 100ULL <=
           gov.domain(1).info.opps[28].freqKHz * 85ULL);
    gov.recordSetResult(1, act.targetIdx[1], t, true);

    // Hit 93.0 C (930 deciC) -> cap to <= 70%, overriding 85% touch boost!
    gov.updateThermal(1, true, 930);
    assert(gov.thermal().capPct(1) == 70u);
    t += kActivePollUs;
    act = gov.step(t, {950u, 950u}, touchCnt, gpu.latestFrameBurstUs());
    assert(act.setRequested[1]);
    assert(gov.domain(1).info.opps[act.targetIdx[1]].freqKHz * 100ULL <=
           gov.domain(1).info.opps[28].freqKHz * 70ULL);
    gov.recordSetResult(1, act.targetIdx[1], t, true);

    // Hit 97.0 C (970 deciC) -> cap to <= 55%
    gov.updateThermal(1, true, 970);
    assert(gov.thermal().capPct(1) == 55u);
    t += kActivePollUs;
    act = gov.step(t, {950u, 950u}, touchCnt, gpu.latestFrameBurstUs());
    assert(act.setRequested[1]);
    assert(gov.domain(1).info.opps[act.targetIdx[1]].freqKHz * 100ULL <=
           gov.domain(1).info.opps[28].freqKHz * 55ULL);
    gov.recordSetResult(1, act.targetIdx[1], t, true);

    // Transient invalid TSENS sample MUST retain 55% cap (fail-safe)
    gov.updateThermal(1, false, 0);
    assert(gov.thermal().capPct(1) == 55u);

    // Hysteresis: 93.0 C stays at 55%; 92.9 C -> 70%; 89.0 C stays 70%; 88.9 C -> 85%; 84.0 C stays 85%; 83.9 C -> 100%
    gov.updateThermal(1, true, 930);
    assert(gov.thermal().capPct(1) == 55u);
    gov.updateThermal(1, true, 929);
    assert(gov.thermal().capPct(1) == 70u);
    gov.updateThermal(1, true, 890);
    assert(gov.thermal().capPct(1) == 70u);
    gov.updateThermal(1, true, 889);
    assert(gov.thermal().capPct(1) == 85u);
    gov.updateThermal(1, true, 840);
    assert(gov.thermal().capPct(1) == 85u);
    gov.updateThermal(1, true, 839);
    assert(gov.thermal().capPct(1) == 100u);

    // 6b. GPU->CPU cross-throttle applies ONLY when gpuDeciC >= 930 (93.0 C)
    int eff = 0;
    assert(effectiveCpuThermalDeciC(true, 650, true, 929, eff) && eff == 650);
    assert(effectiveCpuThermalDeciC(true, 650, true, 930, eff) && eff == 930);
    assert(effectiveCpuThermalDeciC(true, 960, true, 940, eff) && eff == 960);
    assert(!effectiveCpuThermalDeciC(false, INT32_MIN, true, 900, eff));
    assert(effectiveCpuThermalDeciC(false, INT32_MIN, true, 940, eff) && eff == 940);

    // 6c. Detailed Q8 EMA IOPM thermal tracker tests live in testIopmThermalTrackerEmaAndOscillation().

    // 7. Consecutive set errors downgrade domain cleanly to ObserverOnly
    for (unsigned e = 0; e < kMaxConsecutiveSetErrors; ++e) {
        t += kActivePollUs;
        gov.recordSetResult(0, 10u, t, false);
    }
    assert(gov.domain(0).info.mode == TransportMode::ObserverOnly);
    assert(gov.domain(1).info.mode == TransportMode::FastChannel);
}

void testGpuSubmitBurstBoundaries()
{
    struct Case { uint64_t gapUs; bool frame; bool urgent; };
    for (auto c : {Case{8000, true, true}, Case{16000, true, true}, Case{20000, true, true},
                   Case{20001, true, false}, Case{24000, true, false}, Case{31999, true, false},
                   Case{32000, false, false}, Case{50000, false, false}, Case{100000, false, false}}) {
        GpuSubmitBursts gpu;
        constexpr uint64_t start = 100000ULL;
        assert(!gpu.noteSubmit(start));
        assert(!gpu.latestFrameBurstUs() && !gpu.latestWakeBurstUs());
        assert(gpu.noteSubmit(start + c.gapUs) == c.urgent);
        assert(gpu.latestFrameBurstUs() == (c.frame ? start + c.gapUs : 0ULL));
        assert(gpu.latestWakeBurstUs() == (c.urgent ? start + c.gapUs : 0ULL));
    }
    assert(classifyGpuSubmitGap(100002ULL, 100000ULL).urgent);
}

void testGpuBurstIdleWakeRace()
{
    enum class Pending { none, delayed, immediate };
    for (unsigned i = 0; i < 68; ++i) {
        GpuSubmitBursts gpu;
        assert(!gpu.noteSubmit(100000ULL));
        const uint64_t seenWake = gpu.latestWakeBurstUs();
        uint32_t idle = 0;
        std::atomic<Pending> queued{Pending::none};
        std::atomic<unsigned> kicks{0};
        auto enterImmediate = [&]() {
            queued.store(Pending::immediate);
            ++kicks;
        };
        auto submit = [&]() {
            if (gpu.noteSubmit(108000ULL) && claimGovernorIdle(idle)) enterImmediate();
        };
        auto arm = [&](bool submitDuringDelay = false) {
            if (armGovernorIdleAfterDelay(idle, [&] {
                    // The ONCE call's queued deadline is replaced by each enqueue.
                    queued.store(Pending::delayed);
                    if (submitDuringDelay) submit();
                }, [&] {
                    const uint64_t wake = gpu.latestWakeBurstUs();
                    if (wake == seenWake) return false;
                    assert(gpu.latestFrameBurstUs() >= wake);
                    return true;
                })) {
                enterImmediate();
            }
        };
        if (i == 0) {
            submit();
            assert(queued == Pending::none);
            arm();
        } else if (i == 1) {
            // A kick queued before this idle deadline is overwritten and must be reinstated.
            idle = 1;
            submit();
            assert(queued == Pending::immediate);
            arm();
        } else if (i == 2) {
            arm(true);
        } else if (i == 3) {
            arm();
            assert(queued == Pending::delayed);
            submit();
        } else {
            std::thread producer(submit);
            arm();
            producer.join();
        }
        assert(queued == Pending::immediate && kicks == (i == 1 ? 2u : 1u));
        assert(idle == 0u && gpu.latestWakeBurstUs() == 108000ULL);
    }
}

void testTouchReplacesSupersededKick()
{
    uint32_t idle = 0, touchWakeQueued = 0;
    unsigned touchCount = 0, immediateKicks = 0;
    bool immediatePending = false;
    auto submitTouch = [&]() {
        ++touchCount;
        const bool wasIdle = claimGovernorIdle(idle);
        if (markGovernorTouchWake(touchWakeQueued, wasIdle)) {
            immediatePending = true;
            ++immediateKicks;
        }
    };

    const unsigned seenTouch = touchCount;
    submitTouch();
    submitTouch();
    assert(immediatePending && immediateKicks == 1u); // Floor-not-ready kicks still deduplicate while active.

    GpuSubmitBursts gpu;
    assert(!gpu.noteSubmit(100000ULL));
    const bool scheduleKick = armGovernorIdleAfterDelay(idle, [&] {
        immediatePending = false; // Delayed enqueue supersedes the first touch kick.
    }, [&] {
        submitTouch(); // Touch claims the new idle deadline before the governor's recheck.
        assert(gpu.noteSubmit(108000ULL) && !claimGovernorIdle(idle));
        return touchCount != seenTouch;
    });
    assert(!scheduleKick && idle == 0u && immediatePending && immediateKicks == 2u);
}

void testIdleRecoveryDisplaySleepAndBackoff()
{
    auto h = makePlk110V4Harness(true, true);
    ScmiClient client;
    auto disc = client.discover(h);
    assert(disc.ok);
    FakeFastOps fast{&h};
    client.probeDomainControl(h, fast, disc.domains[0], true);
    client.probeDomainControl(h, fast, disc.domains[1], true);

    Governor gov;
    uint64_t t = 100000ULL;
    gov.init(disc, t, 0ULL, 0ULL);

    // 1. Reproduce boot138: c0 stuck at l20 (2745 MHz) & c1 stuck at l28 (4608 MHz),
    //    then load drops to 7% / 12% -> must promptly fall to <= 1.0 GHz / <= 1.2 GHz, then floor 384/768 MHz.
    gov.syncHardwareIdx(0, 20u);
    gov.syncHardwareIdx(1, 28u);
    for (unsigned w = 0; w < kRampDownWindows; ++w) {
        t += kActivePollUs;
        auto act = gov.step(t, {70u, 120u}, 0ULL, 0ULL);
        if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
        if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
    }
    assert(gov.domain(0).info.opps[gov.domain(0).curIdx].freqKHz <= 1000000u);
    assert(gov.domain(1).info.opps[gov.domain(1).curIdx].freqKHz <= 1200000u);

    // Continuing at 7% / 12% settles cleanly at minimum OPPs (384 / 768 MHz)
    for (unsigned w = 0; w < kRampDownWindows; ++w) {
        t += kActivePollUs;
        auto act = gov.step(t, {70u, 120u}, 0ULL, 0ULL);
        if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
        if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
    }
    assert(gov.domain(0).curIdx == 0u && gov.domain(0).info.opps[0].freqKHz == 384000u);
    assert(gov.domain(1).curIdx == 0u && gov.domain(1).info.opps[0].freqKHz == 768000u);

    // 2. Periodic isolated 1-tick single-core glitches at idle MUST NEVER spike c1 to 4.608 GHz
    const unsigned glitchMean[kDomains] = {150u, 450u};
    for (unsigned round = 0; round < 5u; ++round) {
        t += kActivePollUs;
        auto act = gov.step(t, {880u, 900u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, glitchMean);
        if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
        if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
        assert(gov.domain(1).curIdx < 28u &&
               gov.domain(1).info.opps[gov.domain(1).curIdx].freqKHz <= 1500000u);
        for (unsigned cool = 0; cool < kRampDownWindows * 2u; ++cool) {
            t += kActivePollUs;
            act = gov.step(t, {70u, 120u}, 0ULL, 0ULL);
            if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
            if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
        }
        assert(gov.domain(0).curIdx == 0u && gov.domain(1).curIdx == 0u);
    }

    // 3. Adaptive screen-on idle poll backoff: 12 ms -> 24 ms -> 100 ms, instant wake to 8 ms on touch/GPU/load
    t += kActivePollUs;
    auto act = gov.step(t, {0u, 0u}, 0ULL, 0ULL); // ensure fresh streak tracking
    // Trigger touch to reset streak to 0 (raises C0 & C1), then expire cleanly back to l0
    t += kActivePollUs;
    act = gov.step(t, {0u, 0u}, 1ULL, 0ULL);
    assert(act.nextDelayUs == kActivePollUs && gov.idleStreak() == 0u);
    assert(act.setRequested[0] && act.setRequested[1]);
    gov.recordSetResult(0, act.targetIdx[0], t, true);
    gov.recordSetResult(1, act.targetIdx[1], t, true);
    t += kTouchBoostUs;
    act = gov.step(t, {0u, 0u}, 1ULL, 0ULL); // tick 1 of idleStreak
    assert(act.setRequested[0] && act.targetIdx[0] == 0u);
    assert(act.setRequested[1] && act.targetIdx[1] == 0u);
    assert(act.nextDelayUs == kIdlePollUs && gov.idleStreak() == 1u);
    gov.recordSetResult(0, act.targetIdx[0], t, true);
    gov.recordSetResult(1, act.targetIdx[1], t, true);

    for (unsigned s = 2u; s <= kMidIdleAfterTicks; ++s) {
        t += act.nextDelayUs;
        act = gov.step(t, {0u, 0u}, 1ULL, 0ULL);
        assert(act.nextDelayUs == kIdlePollUs && gov.idleStreak() == s);
    }
    for (unsigned s = kMidIdleAfterTicks + 1u; s <= kDeepIdleAfterTicks; ++s) {
        t += act.nextDelayUs;
        act = gov.step(t, {0u, 0u}, 1ULL, 0ULL);
        assert(act.nextDelayUs == kMidIdlePollUs && gov.idleStreak() == s);
    }
    for (unsigned s = 0; s < 5u; ++s) {
        t += act.nextDelayUs;
        act = gov.step(t, {0u, 0u}, 1ULL, 0ULL);
        assert(act.nextDelayUs == kDeepIdlePollUs);
    }

    // Touch wakes immediately back to 8 ms active cadence
    t += 4000ULL;
    act = gov.step(t, {0u, 0u}, 2ULL, 0ULL);
    assert(act.touchBoostActive && act.nextDelayUs == kActivePollUs && gov.idleStreak() == 0u);
    if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
    if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);

    // 4. Display sleep clears active touch/frame boosts and drops immediately to low OPP and 1 Hz polling.
    GpuSubmitBursts gpu;
    assert(!gpu.noteSubmit(t));
    t += kActivePollUs;
    assert(gpu.noteSubmit(t));
    act = gov.step(t, {0u, 0u}, 2ULL, gpu.latestFrameBurstUs());
    assert(act.touchBoostActive && act.frameBoostActive);
    gov.syncHardwareIdx(0, 20u);
    gov.syncHardwareIdx(1, 28u);

    // The sleep tick consumes a previously unseen lock-frame burst even if it is fresh.
    t += kActivePollUs;
    assert(gpu.noteSubmit(t));
    const uint64_t lockBurstUs = gpu.latestFrameBurstUs();
    act = gov.step(t, {0u, 0u}, 3ULL, lockBurstUs, 0u, /*displaySleeping=*/true);
    assert(!act.touchBoostActive && !act.frameBoostActive && !act.bootEscortActive);
    assert(act.setRequested[0] && act.targetIdx[0] == 0u);
    assert(act.setRequested[1] && act.targetIdx[1] == 0u);
    assert(act.nextDelayUs == kSleepPollUs);
    gov.recordSetResult(0, act.targetIdx[0], t, true);
    gov.recordSetResult(1, act.targetIdx[1], t, true);

    // Even an immediate wake cannot replay the lock-frame burst or power-button touch.
    t += 1000ULL;
    act = gov.step(t, {0u, 0u}, 3ULL, lockBurstUs);
    assert(!act.touchBoostActive && !act.frameBoostActive && act.nextDelayUs == kIdlePollUs);
    assert(gov.frameBoostEvents() == 1u);

    // Display sleep with 7%/12% residual load immediately drops to floor and 1 Hz polling.
    gov.syncHardwareIdx(0, 20u);
    gov.syncHardwareIdx(1, 28u);
    t += kSleepPollUs;
    act = gov.step(t, {70u, 120u}, 3ULL, lockBurstUs, kBootEscortMaxSwaps, /*displaySleeping=*/true);
    assert(act.setRequested[0] && act.targetIdx[0] == 0u);
    assert(act.setRequested[1] && act.targetIdx[1] == 0u);
    assert(act.nextDelayUs == kSleepPollUs);
    gov.recordSetResult(0, act.targetIdx[0], t, true);
    gov.recordSetResult(1, act.targetIdx[1], t, true);

    // Screen-off 2-tick background spike MUST NOT jump straight to 4.608 GHz
    for (unsigned k = 0; k < 2u; ++k) {
        t += act.nextDelayUs;
        act = gov.step(t, {920u, 920u}, 3ULL, lockBurstUs, kBootEscortMaxSwaps, /*displaySleeping=*/true);
        if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
        if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
    }
    assert(gov.domain(1).curIdx < 28u);

    // Screen-off returns to floor and 1 Hz polling once the background job finishes and EWMA decays.
    for (unsigned w = 0; w < 3u; ++w) {
        t += act.nextDelayUs;
        act = gov.step(t, {0u, 0u}, 3ULL, lockBurstUs, kBootEscortMaxSwaps, /*displaySleeping=*/true);
        if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
        if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
    }
    assert(gov.domain(0).curIdx == 0u && gov.domain(1).curIdx == 0u);
    assert(act.nextDelayUs == kSleepPollUs);

    // Screen wakes -> agile 12 ms idle poll (fresh streak), and touch immediately boosts & returns to 8 ms
    t += kSleepPollUs;
    act = gov.step(t, {0u, 0u}, 3ULL, lockBurstUs, kBootEscortMaxSwaps, /*displaySleeping=*/false);
    assert(act.nextDelayUs == kIdlePollUs && gov.idleStreak() == 1u);
    t += 2000ULL;
    act = gov.step(t, {0u, 0u}, 4ULL, lockBurstUs, kBootEscortMaxSwaps, /*displaySleeping=*/false);
    assert(act.touchBoostActive && act.nextDelayUs == kActivePollUs);
}

void testBootEscortPolicy()
{
    static_assert(kBootEscortFloorPct[0] == 72u && kBootEscortFloorPct[1] == 72u, "boot escort floors");
    static_assert(kBootEscortMaxSwaps == 15u, "boot escort swap exit");
    static_assert(kBootEscortMaxUs == 25000000ULL, "boot escort 25s timeout");
    static_assert(kBootEscortMaxDeciC == 820, "boot escort 82.0C cutoff");

    // 1. Immediate first boot-escort dispatch at t == initUs (retiredSwaps == 0) raises both clusters
    {
        auto h = makePlk110V4Harness(true, true);
        ScmiClient client;
        auto disc = client.discover(h);
        assert(disc.ok);
        FakeFastOps fast{&h};
        client.probeDomainControl(h, fast, disc.domains[0], true);
        client.probeDomainControl(h, fast, disc.domains[1], true);

        Governor gov;
        uint64_t t = 100000ULL;
        gov.init(disc, t, 0ULL, 0ULL);
        auto act = gov.step(t, {0u, 0u}, 0ULL, 0ULL, 0u);
        assert(act.bootEscortActive && !gov.bootEscortDone());
        assert(act.setRequested[0] && act.setRequested[1]);
        assert(gov.domain(0).info.opps[act.targetIdx[0]].freqKHz * 100ULL >=
               gov.domain(0).info.opps[27].freqKHz * 72ULL);
        assert(gov.domain(1).info.opps[act.targetIdx[1]].freqKHz * 100ULL >=
               gov.domain(1).info.opps[28].freqKHz * 72ULL);
        assert(act.nextDelayUs == kActivePollUs);
        gov.recordSetResult(0, act.targetIdx[0], t, true);
        gov.recordSetResult(1, act.targetIdx[1], t, true);

        // Stays active at 14 swaps and < 25 s
        t += kBootEscortMaxUs - 1ULL;
        act = gov.step(t, {0u, 0u}, 0ULL, 0ULL, 14u);
        assert(act.bootEscortActive && !gov.bootEscortDone());

        // Exits cleanly at >= 15 swaps
        t += 1ULL;
        act = gov.step(t - 1000ULL, {0u, 0u}, 0ULL, 0ULL, 15u);
        assert(!act.bootEscortActive && gov.bootEscortDone());
    }

    // 2. Exits cleanly at >= 25 s even with 0 retired swaps, and obeys 82 C hard cutoff
    {
        auto h = makePlk110V4Harness(true, true);
        ScmiClient client;
        auto disc = client.discover(h);
        assert(disc.ok);
        FakeFastOps fast{&h};
        client.probeDomainControl(h, fast, disc.domains[0], true);
        client.probeDomainControl(h, fast, disc.domains[1], true);

        Governor gov;
        uint64_t t = 500000ULL;
        gov.init(disc, t, 0ULL, 0ULL);
        // 81.9 C keeps boot escort active (< 82.0 C)
        gov.updateThermal(0, true, 819);
        gov.updateThermal(1, true, 819);
        auto act = gov.step(t, {0u, 0u}, 0ULL, 0ULL, 0u);
        assert(act.bootEscortActive);
        assert(act.setRequested[0] && act.setRequested[1]);

        // 82.0 C immediately trips hard boot-escort cutoff
        gov.updateThermal(1, true, 820);
        act = gov.step(t + kActivePollUs, {0u, 0u}, 0ULL, 0ULL, 0u);
        assert(!act.bootEscortActive && !gov.bootEscortDone());

        // Cooling below 82.0 C resumes escort until 25 s timeout permanently completes it
        gov.updateThermal(1, true, 780);
        act = gov.step(t + kBootEscortMaxUs - 1ULL, {0u, 0u}, 0ULL, 0ULL, 0u);
        assert(act.bootEscortActive && !gov.bootEscortDone());
        act = gov.step(t + kBootEscortMaxUs, {0u, 0u}, 0ULL, 0ULL, 0u);
        assert(!act.bootEscortActive && gov.bootEscortDone());
    }
}

void testFastLevelWindow()
{
    auto h = makePlk110V4Harness(true, true);
    ScmiClient client;
    auto disc = client.discover(h);
    assert(disc.ok);
    Governor gov;
    const uint64_t t = 1000000u;
    gov.init(disc, t);
    for (unsigned d = 0; d < kDomains; ++d) {
        FastLevelWindow level{};
        const auto &state = gov.domain(d);
        const auto &info = state.info;
        auto tick = [&](uint32_t key, uint64_t when) {
            const bool accepted = gov.observeHardwareLevel(d, key, when);
            level.observe(accepted, info, state.hwIdx);
        };
        const unsigned top = info.count - 1;
        tick(UINT32_MAX, t); // did not return a valid wire key
        assert(!level.currentKHz && level.samples == 0u);
        tick(info.opps[0].key, t + 1);
        assert(level.currentKHz == info.opps[0].freqKHz);
        gov.recordSetResult(d, top, t + 1, true);
        assert(level.currentKHz == info.opps[0].freqKHz); // pre-vote sample
        tick(info.opps[top].key, t + kFastGetSettleUs);
        assert(!level.currentKHz && state.hwValid); // previous key remains in governor only
        tick(info.opps[top].key, t + kFastGetSettleUs + 1u);
        assert(level.currentKHz == info.opps[top].freqKHz);
        level.observe(false, info, state.hwIdx); // mapped read failed
        level.observe(true, info, info.count); // invalid index
        assert(!level.currentKHz && level.samples == 2u && level.polls == 6u);
        assert(level.minKHz == info.opps[0].freqKHz && level.maxKHz == info.opps[top].freqKHz);
        level = {};
        assert(!level.currentKHz && !level.minKHz && !level.maxKHz && !level.polls && !level.samples);
    }
}

void testFastGetLmhAntiWindup()
{
    auto h = makePlk110V4Harness(true, true);
    ScmiClient client;
    auto disc = client.discover(h);
    assert(disc.ok);
    FakeFastOps fast{&h};
    client.probeDomainControl(h, fast, disc.domains[0], true);
    client.probeDomainControl(h, fast, disc.domains[1], true);

    Governor gov;
    uint64_t t = 100000ULL;
    gov.init(disc, t, 0ULL, 0ULL);

    // Ramp C1 to full max (l28 = 4608 MHz) via 1-tick saturated burst.
    const unsigned satMean[kDomains] = {850u, 850u};
    t += kActivePollUs;
    auto act = gov.step(t, {950u, 950u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, satMean);
    assert(act.setRequested[1] && act.targetIdx[1] == 28u);
    gov.recordSetResult(0, act.targetIdx[0], t, true);
    gov.recordSetResult(1, act.targetIdx[1], t, true);

    // 1. Within < 4 ms settle window, fastGet readback is ignored (prevents false LMh detection).
    assert(!gov.observeHardwareLevel(1, disc.domains[1].opps[12].key, t + kFastGetSettleUs - 1ULL));
    assert(!gov.domain(1).lmhClamped && gov.domain(1).lmhClampEvents == 0u);

    // 2. At >= 4 ms, LMh clamps C1 silicon to l12 (2227.2 MHz) while software vote stays at l28.
    assert(gov.observeHardwareLevel(1, disc.domains[1].opps[12].key, t + kFastGetSettleUs));
    assert(gov.domain(1).lmhClamped && gov.domain(1).lmhClampEvents == 1u);
    assert(gov.domain(1).curIdx == 28u && gov.domain(1).hwIdx == 12u);
    assert(gov.effectiveFreqPct(1) == 48u); // 2227.2 / 4608 = 48.3%

    // 3. Sustained high load (850 & 950) under LMh clamp produces ZERO doorbell storm & ZERO oscillation.
    for (unsigned i = 0; i < 10u; ++i) {
        t += kActivePollUs;
        assert(gov.observeHardwareLevel(1, disc.domains[1].opps[12].key, t));
        const unsigned busy = (i & 1u) ? 950u : 850u;
        act = gov.step(t, {900u, busy}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, satMean);
        assert(!act.setRequested[1] && "LMh clamp must hold vote with 0 doorbell storm!");
        assert(gov.domain(1).curIdx == 28u && gov.domain(1).lmhClamped);
    }
    assert(gov.domain(1).lmhClampEvents == 1u);

    // 4. Load drops to 25%: anti-windup scales from real silicon hwIdx (l12 = 2227 MHz), NOT phantom l28 (4608 MHz)!
    //    Tick 1 smoothed=503 holds in [42%, 62%] deadband at hwIdx (l12 < l28), tick 2 drops software vote
    //    from phantom l28 to l12 (<= hwIdx), and subsequent ticks drop below l8 and settle to l0 (768 MHz).
    bool dropped = false;
    for (unsigned i = 0; i < kRampDownWindows + 2u; ++i) {
        t += kActivePollUs;
        (void)gov.observeHardwareLevel(1, disc.domains[1].opps[12].key, t);
        act = gov.step(t, {100u, 250u}, 0ULL, 0ULL);
        if (act.setRequested[1]) {
            assert(act.targetIdx[1] <= 12u && "Anti-windup must drop to/below real hwIdx (l12), not scale from phantom l28!");
            gov.recordSetResult(1, act.targetIdx[1], t, true);
            dropped = true;
            break;
        }
    }
    assert(dropped && !gov.domain(1).lmhClamped);
    for (unsigned i = 0; i < kComputeBurstDownWindows + kRampDownWindows * 2u; ++i) {
        t += kActivePollUs;
        (void)gov.observeHardwareLevel(1, disc.domains[1].opps[gov.domain(1).curIdx].key, t);
        act = gov.step(t, {100u, 250u}, 0ULL, 0ULL);
        if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
    }
    assert(gov.domain(1).curIdx <= 1u);

    // 5. Thermal cap (maxAllowed < curIdx) still overrides immediately even while lmhClamped,
    //    and hardware recovery (hwIdx == curIdx) clears lmhClamped cleanly.
    gov.syncHardwareIdx(1, 28u);
    gov.recordSetResult(1, 28u, t, true);
    t += kFastGetSettleUs;
    assert(gov.observeHardwareLevel(1, disc.domains[1].opps[15].key, t));
    assert(gov.domain(1).lmhClamped);
    gov.updateThermal(1, true, kThermalTier1Enter); // 85% cap (< l28)
    t += kActivePollUs;
    act = gov.step(t, {100u, 950u}, 0ULL, 0ULL);
    assert(act.setRequested[1] && act.targetIdx[1] < 28u);
    gov.recordSetResult(1, act.targetIdx[1], t, true);
    t += kFastGetSettleUs;
    assert(gov.observeHardwareLevel(1, disc.domains[1].opps[gov.domain(1).curIdx].key, t));
    assert(!gov.domain(1).lmhClamped);
}

void testWorkInterval120HzClosedLoop()
{
    auto h = makePlk110V4Harness(true, true);
    ScmiClient client;
    auto disc = client.discover(h);
    assert(disc.ok);
    FakeFastOps fast{&h};
    client.probeDomainControl(h, fast, disc.domains[0], true);
    client.probeDomainControl(h, fast, disc.domains[1], true);

    Governor gov;
    uint64_t t = 200000ULL;
    gov.init(disc, t, 0ULL, 0ULL);
    gov.syncHardwareIdx(0, 0u);
    gov.syncHardwareIdx(1, 0u);

    // 1. C1 15% gate: CA_RENDER > 70% with NO touch, NO miss, and C1 busy < 150 boosts C0 >= 52%
    //    while keeping idle C1 parked at l0 (768 MHz) — zero C1 phantom heat!
    t += kActivePollUs;
    WorkIntervalSnapshot wi{};
    wi.valid = true;
    wi.caRenderLastUs = t - 2000ULL;
    wi.caRenderPeakPermille = 850u;
    wi.caRenderNotifyDelta = 1u;
    auto act = gov.step(t, {100u, kC1BoostActivePermille - 1u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, nullptr, &wi);
    assert(act.wiBoostActive && act.renderActive && gov.wiBoostEvents() == 1u);
    assert(act.setRequested[0] && !act.setRequested[1] && gov.domain(1).curIdx == 0u);
    assert(gov.domain(0).info.opps[act.targetIdx[0]].freqKHz * 100ULL >=
           gov.domain(0).info.opps[27].freqKHz * kWiRenderFloorPct[0]);
    gov.recordSetResult(0, act.targetIdx[0], t, true);

    // 2. When C1 rawBusy >= 150 (active rendering on P), C1 unlocks >= 52% floor & proportional feedforward!
    const unsigned preC0 = gov.domain(0).curIdx;
    t += kActivePollUs;
    wi.caRenderLastUs = t - 1000ULL;
    wi.caRenderPeakPermille = 980u;
    act = gov.step(t, {200u, 200u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, nullptr, &wi);
    assert(act.wiBoostActive && act.setRequested[0] && act.targetIdx[0] > preC0);
    assert(act.setRequested[1]);
    assert(gov.domain(1).info.opps[act.targetIdx[1]].freqKHz * 100ULL >=
           gov.domain(1).info.opps[28].freqKHz * kWiRenderFloorPct[1]);
    gov.recordSetResult(0, act.targetIdx[0], t, true);
    gov.recordSetResult(1, act.targetIdx[1], t, true);

    // 3. Deadline miss ramps BOTH C0 and C1 up immediately (+2 OPPs) even when C1 rawBusy < 150.
    const unsigned beforeMiss0 = gov.domain(0).curIdx;
    const unsigned beforeMiss1 = gov.domain(1).curIdx;
    t += kActivePollUs;
    wi.caRenderLastUs = t - 500ULL;
    wi.caRenderPeakPermille = 710u;
    wi.caRenderMissDelta = 1u;
    act = gov.step(t, {200u, 50u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, nullptr, &wi);
    assert(act.wiBoostActive && gov.wiMissEvents() == 1u);
    assert(act.setRequested[0] && act.targetIdx[0] >= beforeMiss0 + kWiMissStepOpps);
    assert(act.setRequested[1] && act.targetIdx[1] >= beforeMiss1 + kWiMissStepOpps);
    gov.recordSetResult(0, act.targetIdx[0], t, true);
    gov.recordSetResult(1, act.targetIdx[1], t, true);

    // 3b. Once miss clears (WI still active, no touch, C1 busy < 150), C1 steps down gradually (not 1-tick cliff).
    const unsigned postMissC1 = gov.domain(1).curIdx;
    wi.caRenderMissDelta = 0u;
    wi.caRenderPeakPermille = 750u;
    for (unsigned i = 0; i < kRampDownWindows; ++i) {
        t += kActivePollUs;
        wi.caRenderLastUs = t - 1000ULL;
        act = gov.step(t, {200u, 50u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, nullptr, &wi);
        if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
    }
    assert(gov.domain(1).curIdx < postMissC1 && gov.domain(1).curIdx >= postMissC1 - kWiC1RampDownStepOpps);

    // 4a. 30 ms inter-frame gap (<= 40 ms kWiFreshUs) stays active without dropping to 768 MHz.
    t = wi.caRenderLastUs + 30000ULL;
    wi.caRenderNotifyDelta = 0u;
    act = gov.step(t, {100u, 50u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, nullptr, &wi);
    assert(act.wiBoostActive && act.renderActive);

    // 4b. Stale (> 40 ms without notify) expires WI and fast-drops straight to l0 in 1 tick!
    t = wi.caRenderLastUs + kWiFreshUs + 1000ULL;
    act = gov.step(t, {0u, 0u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, nullptr, &wi);
    assert(!act.wiBoostActive);
    assert(act.setRequested[0] && act.targetIdx[0] == 0u);
    assert(act.setRequested[1] && act.targetIdx[1] == 0u);
    gov.recordSetResult(0, act.targetIdx[0], t, true);
    gov.recordSetResult(1, act.targetIdx[1], t, true);

    // 5. CoreAudio fresh notify sets light floor on C0 (>= 30%) and ZERO floor on C1 (even with C1 active).
    t += kActivePollUs;
    WorkIntervalSnapshot audioWi{};
    audioWi.valid = true;
    audioWi.audioLastUs = t - 1000ULL;
    audioWi.audioPeakPermille = 450u;
    audioWi.audioNotifyDelta = 1u;
    act = gov.step(t, {50u, 200u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, nullptr, &audioWi);
    assert(act.wiBoostActive && !act.renderActive && act.setRequested[0] && !act.setRequested[1]);
    assert(gov.domain(0).info.opps[act.targetIdx[0]].freqKHz * 100ULL >=
           gov.domain(0).info.opps[27].freqKHz * kWiAudioFloorPct[0]);
    assert(gov.domain(1).curIdx == 0u);
    gov.recordSetResult(0, act.targetIdx[0], t, true);

    // 6. Display sleep ignores WI completely and drops to l0.
    t += kActivePollUs;
    audioWi.audioLastUs = t - 500ULL;
    act = gov.step(t, {0u, 0u}, 0ULL, 0ULL, kBootEscortMaxSwaps, /*displaySleeping=*/true, nullptr, &audioWi);
    assert(!act.wiBoostActive && !act.renderActive && act.setRequested[0] && act.targetIdx[0] == 0u);
    gov.recordSetResult(0, act.targetIdx[0], t, true);

    // 6b. Smooth 120 Hz WI stream (< 70% util) arms renderActive for BCM >= t2 on 2nd notify within 40 ms,
    //     while a single isolated cursor-blink notify does NOT arm renderActive!
    WorkIntervalSnapshot streamWi{};
    streamWi.valid = true;
    t += kActivePollUs;
    streamWi.caRenderLastUs = t - 1000ULL;
    streamWi.caRenderPeakPermille = 450u;
    streamWi.caRenderNotifyDelta = 1u;
    act = gov.step(t, {50u, 50u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, nullptr, &streamWi);
    assert(!act.wiBoostActive && !act.renderActive);
    t += kActivePollUs;
    streamWi.caRenderLastUs = t - 1000ULL;
    act = gov.step(t, {50u, 50u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, nullptr, &streamWi);
    assert(!act.wiBoostActive && act.renderActive);
    t += kWiFreshUs + 1000ULL;
    streamWi.caRenderNotifyDelta = 0u;
    act = gov.step(t, {50u, 50u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, nullptr, &streamWi);
    assert(!act.renderActive);

    // 7. Runnable latency fallback: rtRunnableLatUs > 4000 and normalRunnableLatUs > 8000.
    WorkIntervalSnapshot latWi{};
    latWi.valid = true;
    latWi.rtRunnableLatUs = kRtRunnableLatBoostUs;         // exact boundary -> no trigger
    latWi.normalRunnableLatUs = kNormalRunnableLatBoostUs; // exact boundary -> no trigger
    t += kActivePollUs;
    act = gov.step(t, {0u, 0u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, nullptr, &latWi);
    assert(!act.latBoostActive && gov.rtLatBoostEvents() == 0u && gov.normalLatBoostEvents() == 0u);

    // normalRunnableLatUs > 8000 boosts C0 (+2 OPPs / >=48% floor) while idle C1 stays parked!
    latWi.rtRunnableLatUs = 0u;
    latWi.normalRunnableLatUs = kNormalRunnableLatBoostUs + 1u;
    t += kActivePollUs;
    act = gov.step(t, {50u, 50u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, nullptr, &latWi);
    assert(act.latBoostActive && gov.normalLatBoostEvents() == 1u && gov.rtLatBoostEvents() == 0u);
    assert(act.setRequested[0] && !act.setRequested[1] && gov.domain(1).curIdx == 0u);
    assert(gov.domain(0).info.opps[act.targetIdx[0]].freqKHz * 100ULL >=
           gov.domain(0).info.opps[27].freqKHz * kFrameFloorPct[0]);
    gov.recordSetResult(0, act.targetIdx[0], t, true);

    // normalRunnableLatUs > 8000 with active C1 (>= 150) boosts C1 too.
    t += kActivePollUs;
    act = gov.step(t, {50u, kC1BoostActivePermille}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, nullptr, &latWi);
    assert(act.latBoostActive && gov.normalLatBoostEvents() == 2u);
    assert(act.setRequested[1] && act.targetIdx[1] >= kRunnableLatStepOpps);
    gov.recordSetResult(1, act.targetIdx[1], t, true);

    // rtRunnableLatUs > 4000 boosts BOTH C0 and C1 immediately (+2 OPPs / C0 >= 52% floor).
    const unsigned preRt0 = gov.domain(0).curIdx;
    const unsigned preRt1 = gov.domain(1).curIdx;
    latWi.rtRunnableLatUs = kRtRunnableLatBoostUs + 500u;
    latWi.normalRunnableLatUs = 0u;
    t += kActivePollUs;
    act = gov.step(t, {50u, 50u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, nullptr, &latWi);
    assert(act.latBoostActive && gov.rtLatBoostEvents() == 1u);
    assert(act.setRequested[0] && act.targetIdx[0] >= preRt0 + kRunnableLatStepOpps);
    assert(act.setRequested[1] && act.targetIdx[1] >= preRt1 + kRunnableLatStepOpps);
    assert(act.nextDelayUs == kActivePollUs);
    gov.recordSetResult(0, act.targetIdx[0], t, true);
    gov.recordSetResult(1, act.targetIdx[1], t, true);

    // Display sleep suppresses runnable latency boosts completely.
    t += kActivePollUs;
    act = gov.step(t, {0u, 0u}, 0ULL, 0ULL, kBootEscortMaxSwaps, /*displaySleeping=*/true, nullptr, &latWi);
    assert(!act.latBoostActive && gov.rtLatBoostEvents() == 1u);
}

void testIopmThermalNotification()
{
    IopmThermalTracker io;
    uint64_t now = 1000000ULL;
    // Battery pressure stays high as TSENS cools. boot202 sent 10 -> 5 -> 0.
    for (const auto &die : {IopmThermalOutput{10u, 70u, true, true, true},
                            IopmThermalOutput{5u, 85u, true, true, true},
                            IopmThermalOutput{0u, 100u, true, true, true}}) {
        io.queueNotification(now, die, kThermalPressureHeavy, die.warnLevel == 10u);
        const auto o = io.takeNotification();
        assert(o.shouldDispatch && o.warnChanged && o.speedChanged);
        assert(o.warnLevel == 10u && o.cpuSpeedPct == die.cpuSpeedPct);
        assert(!io.takeNotification().shouldDispatch);
        now += kIopmRateLimitDownUs;
    }
    const IopmThermalOutput pending{10u, 55u, false, false, false};
    io.queueNotification(now, pending, kThermalPressureNone, true);
    auto o = io.takeNotification();
    assert(o.warnChanged && !o.speedChanged && o.warnLevel == 0u && o.cpuSpeedPct == 100u);
    io.queueNotification(now, pending, kThermalPressureNone, false);
    assert(!io.takeNotification().shouldDispatch);

    // A pressure-only update cannot erase a queued speed change or deliver
    // the unconfirmed next speed early. Reverse order must keep the warning.
    io.queueNotification(now, {5u, 85u, true, true, true}, kThermalPressureNone, false);
    io.queueNotification(now + 1u, pending, kThermalPressureModerate, true);
    o = io.takeNotification();
    assert(o.warnChanged && o.speedChanged && o.warnLevel == 10u && o.cpuSpeedPct == 85u);
    io.queueNotification(now + 2u, pending, kThermalPressureNone, true);
    io.queueNotification(now + 3u, {5u, 70u, true, false, true}, kThermalPressureNone, false);
    o = io.takeNotification();
    assert(o.warnChanged && o.speedChanged && o.warnLevel == 5u && o.cpuSpeedPct == 70u);
    assert(!io.takeNotification().shouldDispatch);

    // TSENS reports signed deci-Celsius, including sub-zero startup samples.
    IopmThermalTracker cold;
    const auto first = cold.evaluate(1u, true, -125);
    assert(first.shouldDispatch && first.warnLevel == 0u && cold.filteredDeciC() == -125);
}

void testIopmThermalTrackerEmaAndOscillation()
{
    // 1. Q8 unbiased EMA convergence, 1s/2s confirm windows, 85/79 C warn5, 88/82 C warn10,
    //    EMA-filtered 97/93 C tier3 (55%), 5s/8s rate limit, strict {0, 5, 10} warn invariant.
    {
        IopmThermalTracker io;
        uint64_t t = 1000000ULL;
        auto o = io.evaluate(t, true, 500);
        assert(o.shouldDispatch && o.warnChanged && o.speedChanged &&
               o.warnLevel == 0u && o.cpuSpeedPct == 100u);
        io.recordDispatched(t, o.warnLevel, o.cpuSpeedPct);

        // Brief 800 ms spike to 90 C (< 1 s confirm window once EMA crosses 85 C) MUST NOT escalate!
        for (unsigned i = 0; i < 8u; ++i) {
            t += 100000ULL;
            o = io.evaluate(t, true, 900);
            assert(!o.shouldDispatch && o.warnLevel == 0u);
        }
        // Sustained 84.0 C stays normal (< 85.0 C warn5 enter).
        for (unsigned i = 0; i < 150u; ++i) {
            t += 100000ULL;
            o = io.evaluate(t, true, 840);
            assert(!o.shouldDispatch && o.warnLevel == 0u && o.cpuSpeedPct == 100u);
        }

        // Sustained 86.0 C converges smoothly (exact 860 deciC), confirms after 1 s above 85.0 C,
        // and dispatches warn=5, speed=85%.
        bool reachedWarn5 = false;
        uint64_t warn5At = 0ULL;
        for (unsigned i = 0; i < 150u; ++i) {
            t += 100000ULL;
            o = io.evaluate(t, true, 860);
            assert(o.warnLevel == 0u || o.warnLevel == 5u || o.warnLevel == 10u);
            if (o.shouldDispatch) {
                assert(o.warnLevel == 5u && o.cpuSpeedPct == 85u && o.warnChanged && o.speedChanged);
                io.recordDispatched(t, o.warnLevel, o.cpuSpeedPct);
                reachedWarn5 = true;
                warn5At = t;
                break;
            }
        }
        assert(reachedWarn5);
        for (unsigned i = 0; i < 200u; ++i) {
            t += 100000ULL;
            o = io.evaluate(t, true, 860);
            assert(!o.shouldDispatch);
        }
        assert(io.filteredDeciC() == 860);

        // 80.0 C is within 6.0 C hysteresis band [79.0, 85.0) -> MUST stay at warn=5 forever!
        for (unsigned i = 0; i < 200u; ++i) {
            t += 100000ULL;
            o = io.evaluate(t, true, 800);
            assert(!o.shouldDispatch && o.warnLevel == 5u && o.cpuSpeedPct == 85u);
        }

        // Jump to extreme 120.0 C -> first escalates to warn=10, speed=70%, then after EMA >= 97 C
        // + 1 s confirm + 5 s rate limit dispatches speedChanged-only warn=10, speed=55% (NEVER 100/110!).
        bool reachedWarn10 = false;
        bool reachedTier3 = false;
        uint64_t warn10At = 0ULL;
        uint64_t tier3At = 0ULL;
        for (unsigned i = 0; i < 200u; ++i) {
            t += 100000ULL;
            o = io.evaluate(t, true, 1200);
            assert(o.warnLevel == 0u || o.warnLevel == 5u || o.warnLevel == 10u);
            if (o.shouldDispatch) {
                if (!reachedWarn10) {
                    assert(o.warnLevel == 10u && o.cpuSpeedPct == 70u && o.warnChanged && o.speedChanged);
                    assert(t - warn5At >= kIopmRateLimitUpUs);
                    io.recordDispatched(t, o.warnLevel, o.cpuSpeedPct);
                    reachedWarn10 = true;
                    warn10At = t;
                } else {
                    assert(o.warnLevel == 10u && o.cpuSpeedPct == 55u && !o.warnChanged && o.speedChanged);
                    assert(t - warn10At >= kIopmRateLimitUpUs);
                    io.recordDispatched(t, o.warnLevel, o.cpuSpeedPct);
                    reachedTier3 = true;
                    tier3At = t;
                    break;
                }
            }
        }
        assert(reachedWarn10 && reachedTier3);

        // 94.0 C is within [93.0, 97.0) Tier 3 hysteresis band -> stays at 55% cleanly!
        for (unsigned i = 0; i < 200u; ++i) {
            t += 100000ULL;
            o = io.evaluate(t, true, 940);
            assert(!o.shouldDispatch && o.warnLevel == 10u && o.cpuSpeedPct == 55u);
        }

        // De-escalation rate limit (8 s) and 2 s confirmation window on cooling to 60.0 C.
        bool returnedNormal = false;
        uint64_t prevDisp = tier3At;
        for (unsigned i = 0; i < 450u; ++i) {
            t += 100000ULL;
            o = io.evaluate(t, true, 600);
            assert(o.warnLevel == 0u || o.warnLevel == 5u || o.warnLevel == 10u);
            if (o.shouldDispatch) {
                assert(t - prevDisp >= kIopmRateLimitDownUs);
                prevDisp = t;
                io.recordDispatched(t, o.warnLevel, o.cpuSpeedPct);
                if (o.warnLevel == 0u && o.cpuSpeedPct == 100u) {
                    returnedNormal = true;
                    break;
                }
            }
        }
        assert(returnedNormal);
    }

    // 2. 120-second heavy thermal oscillation around 85 C / 88 C boundaries: total dispatches <= 6!
    {
        IopmThermalTracker io;
        uint64_t t = 1000000ULL;
        unsigned dispatches = 0u;
        for (unsigned step = 0; step < 1200u; ++step) {
            int temp = 0;
            if (step < 900u) {
                temp = ((step / 15u) % 2u == 0u) ? 900 : 800;
            } else {
                temp = ((step / 20u) % 2u == 0u) ? 860 : 760;
            }
            const auto o = io.evaluate(t, true, temp);
            assert(o.warnLevel == 0u || o.warnLevel == 5u || o.warnLevel == 10u);
            if (o.shouldDispatch) {
                ++dispatches;
                io.recordDispatched(t, o.warnLevel, o.cpuSpeedPct);
            }
            t += 100000ULL;
        }
        assert(dispatches >= 1u && dispatches <= 6u);
    }

    // 3. 120-second 92 C <-> 99 C raw chatter around Tier 3 (97 C / 93 C):
    //    EMA + confirm completely eliminates boot148's 11x 55%<->70% ping-pong!
    {
        IopmThermalTracker io;
        uint64_t t = 1000000ULL;
        // Prime to warn=10, speed=70% at 91.0 C.
        for (unsigned i = 0; i < 150u; ++i) {
            const auto o = io.evaluate(t, true, 910);
            if (o.shouldDispatch) io.recordDispatched(t, o.warnLevel, o.cpuSpeedPct);
            t += 100000ULL;
        }
        assert(io.warnLevel() == 10u && io.speedPct() == 70u);

        unsigned tier3Bounces = 0u;
        for (unsigned step = 0; step < 1200u; ++step) { // 120 s of rapid 92 C <-> 99 C chatter every 1.0 s
            const int temp = ((step / 10u) % 2u == 0u) ? 990 : 920;
            const auto o = io.evaluate(t, true, temp);
            assert(o.warnLevel == 10u);
            if (o.shouldDispatch) {
                ++tier3Bounces;
                io.recordDispatched(t, o.warnLevel, o.cpuSpeedPct);
            }
            t += 100000ULL;
        }
        assert(tier3Bounces == 0u && io.speedPct() == 70u);
    }
}

void testCpuBcmMc4Sh5EncodingAndTracker()
{
    // Verified PLK110 CMD-DB parameters (MC4/SH5 isolated from MC0/SH0).
    const CpuBcmResource mc4{true, 0x5005cu, 5300000u, 16u, 0u};
    const CpuBcmResource sh5{true, 0x5000cu, 5300000u, 64u, 1u};

    // 1. Exact BCM vote encoding, clamping to 0x3FFF, and COMMIT_BIT VALID=0 full unvote.
    assert(encodeCpuBcmWord(mc4, 0u, true) == kBcmCommitBit);
    assert(encodeCpuBcmWord(mc4, 0u, false) == 0u);
    assert(encodeCpuBcmWord(mc4, 1555000u, true) == (kBcmCommitBit | kBcmValidBit | 4694u));
    assert(encodeCpuBcmWord(mc4, 5333000u, true) == (kBcmCommitBit | kBcmValidBit | 16099u));
    assert(encodeCpuBcmWord(mc4, 6000000u, true) == (kBcmCommitBit | kBcmValidBit | kBcmVoteMax));
    assert(encodeCpuBcmWord(sh5, 533000u, true) == (kBcmCommitBit | kBcmValidBit | 6436u));
    assert(encodeCpuBcmWord(sh5, 1350000u, true) == (kBcmCommitBit | kBcmValidBit | 16301u));
    assert(encodeCpuBcmWord(sh5, 2000000u, true) == (kBcmCommitBit | kBcmValidBit | kBcmVoteMax));

    // 2. VCD sorting & batch waitMask: distinct VCDs get independent COMMIT bits;
    //    same VCD commits only on final command; absent resources produce empty batch (graceful disable).
    const auto b0 = buildCpuBcmBatch(mc4, sh5, 1u);
    assert(b0.count == 2u && b0.waitMask == 0x3u);
    assert(b0.cmds[0].addr == mc4.addr && (b0.cmds[0].data & kBcmCommitBit) && (b0.cmds[0].data & kBcmValidBit));
    assert(b0.cmds[1].addr == sh5.addr && (b0.cmds[1].data & kBcmCommitBit) && (b0.cmds[1].data & kBcmValidBit));

    const auto bUnvote = buildCpuBcmBatch(mc4, sh5, 0u);
    assert(bUnvote.count == 2u && bUnvote.waitMask == 0x3u);
    assert(bUnvote.cmds[0].data == kBcmUnvoteWord && bUnvote.cmds[1].data == kBcmUnvoteWord);

    const CpuBcmResource sh5SameVcd{true, 0x5000cu, 5300000u, 64u, 0u};
    const auto bSame = buildCpuBcmBatch(mc4, sh5SameVcd, 2u);
    assert(bSame.count == 2u && bSame.waitMask == 0x2u);
    assert((bSame.cmds[0].data & kBcmCommitBit) == 0u && (bSame.cmds[1].data & kBcmCommitBit) != 0u);

    const CpuBcmResource absent{};
    assert(buildCpuBcmBatch(absent, absent, 3u).count == 0u);

    // 3. Tracker: immediate step-up, 140 ms step-down hysteresis, render/WI >= t2 floor,
    //    full unvote on idle, 0 ms unvote on display sleep.
    CpuBcmTracker tr;
    unsigned tier = 99u;
    uint64_t t = 100000ULL;
    assert(!tr.evaluate(t, false, true, 10u, 16u, false, tier, false));
    assert(tr.commits() == 0u);

    // Render/WI active forces >= t2 (DDR 3187 / LLCC 806 MHz) even at low CPU freq (40% / 16%).
    t += 8000ULL;
    assert(tr.evaluate(t, false, false, 40u, 16u, true, tier, /*renderActive=*/true) && tier == 2u);
    tr.recordCommitted(tier);
    assert(tr.currentTier() == 2u && tr.commits() == 1u);

    // Active load at 75% freq -> immediate step-up to tier 3.
    t += 8000ULL;
    assert(tr.evaluate(t, false, false, 75u, 16u, true, tier, true) && tier == 3u);
    tr.recordCommitted(tier);
    assert(tr.currentTier() == 3u && tr.commits() == 2u);

    // Peak 95% -> immediate step-up to tier 4.
    t += 8000ULL;
    assert(tr.evaluate(t, false, false, 95u, 40u, true, tier, true) && tier == 4u);
    tr.recordCommitted(tier);
    assert(tr.currentTier() == 4u);

    // Drop to allIdle: held across < 140 ms hysteresis (no 48 ms drop-out!), then unvotes to tier 0 at >= 140 ms!
    const uint64_t idleStart = t + 8000ULL;
    assert(!tr.evaluate(idleStart, false, true, 10u, 16u, false, tier, false));
    assert(!tr.evaluate(idleStart + 48000ULL, false, true, 10u, 16u, false, tier, false));
    assert(!tr.evaluate(idleStart + kCpuBcmDownHysteresisUs - 1ULL, false, true, 10u, 16u, false, tier, false));
    assert(tr.evaluate(idleStart + kCpuBcmDownHysteresisUs, false, true, 10u, 16u, false, tier, false) && tier == 0u);
    tr.recordCommitted(tier);
    assert(tr.currentTier() == 0u && tr.unvotes() == 1u);

    // Step back up to tier 2 via renderActive, then display sleep immediately unvotes with 0 ms wait!
    t = idleStart + kCpuBcmDownHysteresisUs + 8000ULL;
    assert(tr.evaluate(t, false, false, 30u, 16u, true, tier, /*renderActive=*/true) && tier == 2u);
    tr.recordCommitted(tier);
    t += 8000ULL;
    assert(tr.evaluate(t, /*displaySleeping=*/true, false, 30u, 16u, true, tier, /*renderActive=*/true) && tier == 0u);
    tr.recordCommitted(tier);
    assert(tr.currentTier() == 0u && tr.unvotes() == 2u);

    // 4. InfinitiCpuBandwidth.h: isolation, ACV memlat boundary, 3-cmd VCD-sorted batch, and retry/unvote recovery.
    {
        const CpuBcmResource mc0{true, 0x50004u, 5300000u, 16u, 0u};
        const CpuBcmResource sh0{true, 0x50008u, 5300000u, 64u, 1u};
        const CpuBcmResource acvBase{true, 0x50020u, 0u, 0u, 2u};

        // Valid 5-resource isolation succeeds.
        CpuBcmResource m = mc4, s = sh5, a = acvBase;
        assert(isolateCpuBcm(mc0, sh0, m, s, a) && m.addr == mc4.addr && s.addr == sh5.addr && a.addr == acvBase.addr);

        // Missing MC0 or SH0 rejects all.
        m = mc4; s = sh5; a = acvBase;
        assert(!isolateCpuBcm({}, sh0, m, s, a) && !m.valid && !s.valid && !a.valid);
        m = mc4; s = sh5; a = acvBase;
        assert(!isolateCpuBcm(mc0, {}, m, s, a) && !m.valid && !s.valid && !a.valid);

        // MC4==MC0, SH5==SH0, or MC4==SH5 rejects pair + ACV.
        m = mc0; s = sh5; a = acvBase;
        assert(!isolateCpuBcm(mc0, sh0, m, s, a) && !m.valid && !s.valid && !a.valid);
        m = mc4; s = sh0; a = acvBase;
        assert(!isolateCpuBcm(mc0, sh0, m, s, a) && !m.valid && !s.valid && !a.valid);
        m = mc4; s = mc4; a = acvBase;
        assert(!isolateCpuBcm(mc0, sh0, m, s, a) && !m.valid && !s.valid && !a.valid);

        // ACV aliasing MC0 drops only ACV; ACV aliasing MC4 or SH5 is ambiguous and rejects all three.
        {
            m = mc4; s = sh5; a = {true, mc0.addr, 0u, 0u, 2u};
            assert(isolateCpuBcm(mc0, sh0, m, s, a) && m.valid && s.valid && !a.valid);
            for (uint32_t bad : {mc4.addr, sh5.addr}) {
                m = mc4; s = sh5; a = {true, bad, 0u, 0u, 2u};
                assert(!isolateCpuBcm(mc0, sh0, m, s, a) && !m.valid && !s.valid && !a.valid);
            }
        }

        // Non-BCM address ((addr>>16)&7 != 5) is rejected.
        m = {true, 0x3005cu, 5300000u, 16u, 0u}; s = sh5; a = acvBase;
        assert(!isolateCpuBcm(mc0, sh0, m, s, a) && !m.valid && !s.valid && !a.valid);
        m = mc4; s = sh5; a = {true, 0x40020u, 0u, 0u, 2u};
        assert(isolateCpuBcm(mc0, sh0, m, s, a) && m.valid && s.valid && !a.valid);

        // memlat.c ceiling boundary (MHz keys: gold > 2035, prime >= 3200).
        assert(encodeAcvVoteWord(false, 2035999u, 3199999u) == kAcvVoteIdleWord);
        assert(encodeAcvVoteWord(false, 2036000u, 0u) == kAcvVoteActiveWord);
        assert(encodeAcvVoteWord(false, 0u, 3199999u) == kAcvVoteIdleWord);
        assert(encodeAcvVoteWord(false, 0u, 3200000u) == kAcvVoteActiveWord);
        assert(encodeAcvVoteWord(true, 4000000u, 4000000u) == kAcvVoteIdleWord);

        // 3-cmd single VCD-sorted batch (ACV placed first when VCD=0, MC4 VCD=1, SH5 VCD=1).
        const CpuBcmResource m1{true, 0x5005cu, 5300000u, 16u, 1u};
        const CpuBcmResource s1{true, 0x5000cu, 5300000u, 64u, 1u};
        const CpuBcmResource a0{true, 0x50020u, 0u, 0u, 0u};
        const auto b3 = buildCpuBcmBatch(m1, s1, 3u, a0, kAcvVoteActiveWord);
        assert(b3.count == 3u && b3.waitMask == 0x5u);
        assert(b3.cmds[0].addr == a0.addr && b3.cmds[0].data == kAcvVoteActiveWord);
        assert(b3.cmds[1].addr == m1.addr && (b3.cmds[1].data & kBcmCommitBit) == 0u);
        assert(b3.cmds[2].addr == s1.addr && (b3.cmds[2].data & kBcmCommitBit) != 0u);
        const auto b3Idle = buildCpuBcmBatch(m1, s1, 0u, a0, kAcvVoteActiveWord);
        assert(b3Idle.count == 3u && b3Idle.cmds[0].data == kAcvVoteIdleWord);

        // CpuBandwidth state machine: single-batch commit, no-op, backoff, full resend, unvote bypass.
        CpuBandwidth bw;
        auto p0 = bw.plan(1000000ULL, mc4, sh5, acvBase, false, 0u, false, 1000000u, 1000000u);
        assert(p0.batch.count == 0u);
        auto p1 = bw.plan(1000000ULL, mc4, sh5, acvBase, true, 2u, true, 2500000u, 1200000u);
        assert(p1.batch.count == 3u && p1.pair && p1.acv && p1.perf);
        bw.finish(1000000ULL, p1, 0);
        assert(bw.batches == 1u && bw.acvCommits == 1u && bw.acvActive && !bw.failures);
        // Unchanged -> no-op.
        assert(bw.plan(1008000ULL, mc4, sh5, acvBase, false, 2u, true, 2500000u, 1200000u).batch.count == 0u);
        // Active failure sets 250 ms backoff and forces full resend after backoff.
        auto p2 = bw.plan(1016000ULL, mc4, sh5, acvBase, true, 3u, true, 2500000u, 1200000u);
        bw.finish(1016000ULL, p2, -1);
        assert(bw.failures == 1u && bw.retryUs == 1266000ULL && !bw.triedOff);
        assert(bw.plan(1200000ULL, mc4, sh5, acvBase, false, 3u, true, 2500000u, 1200000u).batch.count == 0u);
        // Unvote (target==0) bypasses backoff ONCE even before retryUs!
        auto pOff = bw.plan(1200000ULL, mc4, sh5, acvBase, true, 0u, false, 1000000u, 1000000u);
        assert(pOff.batch.count == 3u && pOff.pair && pOff.acv && !pOff.perf);
        bw.finish(1200000ULL, pOff, -1);
        assert(bw.failures == 2u && bw.triedOff);
        assert(bw.plan(1250000ULL, mc4, sh5, acvBase, true, 0u, false, 1000000u, 1000000u).batch.count == 0u);
        // After backoff expires, full resend succeeds and clears failure state.
        auto pRetry = bw.plan(1450000ULL, mc4, sh5, acvBase, false, 0u, false, 1000000u, 1000000u);
        assert(pRetry.batch.count == 3u && pRetry.pair && pRetry.acv && !pRetry.perf);
        bw.finish(1450000ULL, pRetry, 0);
        assert(!bw.failures && !bw.triedOff && !bw.acvActive && bw.batches == 2u && bw.acvCommits == 2u);
        // 8 consecutive failures switch backoff to 2 s.
        for (unsigned i = 0u; i < 8u; ++i) {
            auto pf = bw.plan(5000000ULL + i * 3000000ULL, mc4, sh5, acvBase, true, 1u, true, 2500000u, 1200000u);
            bw.finish(5000000ULL + i * 3000000ULL, pf, -1);
        }
        assert(bw.failures == 8u && bw.retryUs == (5000000ULL + 7u * 3000000ULL + 2000000ULL));
    }
}

void testMiniClpcTgSteeringPolicy()
{
    // 1. UI_APP, CRITICAL, GAME_MODE, and CA_RENDER/CA_CLIENT WI prefer P for FG/IN/FIXPRI/RT,
    //    while overriding NONUI (Default QoS), UTILITY, and BACKGROUND to the 6 E-cores.
    const uint32_t pFlags[] = {
        INFINITI_TG_FLAG_UI_APP,
        INFINITI_TG_FLAG_CRITICAL,
        INFINITI_TG_FLAG_GAME_MODE,
        INFINITI_TG_FLAG_EFFICIENT | INFINITI_TG_FLAG_UI_APP,
    };
    for (uint32_t fl : pFlags) {
        assert(infiniti_mini_clpc_tg_steer(42ULL, fl, false) == INFINITI_TG_STEER_P);
        const auto plan = infiniti_mini_clpc_tg_plan(42ULL, fl, false, false);
        assert(plan.steer == INFINITI_TG_STEER_P && plan.apply && plan.prefer_p);
        assert(plan.override_utility_e && plan.override_background_e && plan.override_nonui_e);
        assert(plan.migrate_runnable && plan.migrate_running && !plan.release_p);
    }
    // Render WI promotes even a default-flag TG to P with NONUI/UTILITY/BACKGROUND overridden to E.
    {
        assert(infiniti_mini_clpc_tg_steer(77ULL, 0u, true) == INFINITI_TG_STEER_P);
        const auto plan = infiniti_mini_clpc_tg_plan(77ULL, 0u, true, false);
        assert(plan.steer == INFINITI_TG_STEER_P && plan.apply && plan.prefer_p && plan.override_nonui_e);
        assert(plan.override_utility_e && plan.override_background_e);
    }

    // 2. Only BACKGROUND / EFFICIENT / BEST_EFFORT pin to E.
    assert(infiniti_mini_clpc_tg_steer(INFINITI_TG_ID_BACKGROUND, 0u, false) == INFINITI_TG_STEER_E);
    assert(infiniti_mini_clpc_tg_steer(20ULL, INFINITI_TG_FLAG_EFFICIENT, false) == INFINITI_TG_STEER_E);
    assert(infiniti_mini_clpc_tg_steer(21ULL, INFINITI_TG_FLAG_BEST_EFFORT, false) == INFINITI_TG_STEER_E);
    {
        const auto plan = infiniti_mini_clpc_tg_plan(20ULL, INFINITI_TG_FLAG_EFFICIENT, false, false);
        assert(plan.steer == INFINITI_TG_STEER_E && plan.apply && !plan.prefer_p);
        assert(!plan.override_utility_e && !plan.override_background_e && !plan.override_nonui_e);
        assert(plan.migrate_runnable && !plan.migrate_running);
    }

    // 3. Ordinary TGs stay unpinned (INFINITI_TG_STEER_EDGE) and NEVER call preferred_psets_set!
    const uint32_t edgeFlags[] = {0u, 0x2u /*APPLICATION*/, 0x200u /*MANAGED*/, 0x400u /*STRICT_TIMERS*/};
    for (uint32_t fl : edgeFlags) {
        assert(infiniti_mini_clpc_tg_steer(99ULL, fl, false) == INFINITI_TG_STEER_EDGE);
        const auto untouched = infiniti_mini_clpc_tg_plan(99ULL, fl, false, false);
        assert(untouched.steer == INFINITI_TG_STEER_EDGE && !untouched.apply && !untouched.release_p);
    }

    // 4. Previously-P-promoted TG losing UI_APP releases cleanly to Edge with zero forced migration.
    {
        const auto rel = infiniti_mini_clpc_tg_plan(99ULL, 0x2u, false, /*was_promoted_p=*/true);
        assert(rel.steer == INFINITI_TG_STEER_EDGE && rel.apply && rel.release_p && !rel.prefer_p);
        assert(!rel.migrate_runnable && !rel.migrate_running && !rel.override_nonui_e);
    }

    // 5. Applied policy encoding & deduplication (steer mode + override_nonui_e):
    //    Unchanged policy skips redundant preferred_psets_set IPIs; any steer or NONUI change re-applies.
    {
        const auto planP = infiniti_mini_clpc_tg_plan(42ULL, INFINITI_TG_FLAG_UI_APP, false, false);
        const auto planPWi = infiniti_mini_clpc_tg_plan(42ULL, INFINITI_TG_FLAG_UI_APP | 0x200u, true, true);
        const auto planE = infiniti_mini_clpc_tg_plan(42ULL, INFINITI_TG_FLAG_EFFICIENT, false, true);
        const auto planRel = infiniti_mini_clpc_tg_plan(42ULL, 0u, false, true);
        auto planPNoNonui = planP;
        planPNoNonui.override_nonui_e = false;

        assert(!infiniti_mini_clpc_policy_unchanged(INFINITI_TG_POLICY_NONE, &planP));
        const uint32_t appliedP = infiniti_mini_clpc_plan_policy(&planP);
        assert(appliedP != INFINITI_TG_POLICY_NONE);
        assert(infiniti_mini_clpc_policy_unchanged(appliedP, &planP));
        assert(infiniti_mini_clpc_policy_unchanged(appliedP, &planPWi));
        assert(!infiniti_mini_clpc_policy_unchanged(appliedP, &planPNoNonui));
        assert(!infiniti_mini_clpc_policy_unchanged(appliedP, &planE));
        assert(!infiniti_mini_clpc_policy_unchanged(appliedP, &planRel));

        const uint32_t appliedE = infiniti_mini_clpc_plan_policy(&planE);
        assert(appliedE != INFINITI_TG_POLICY_NONE && appliedE != appliedP);
        assert(infiniti_mini_clpc_policy_unchanged(appliedE, &planE));
        assert(!infiniti_mini_clpc_policy_unchanged(appliedE, &planP));
    }
}

void testComputeBurstBridgeAndTick1Snap()
{
    auto h = makePlk110V4Harness(true, true);
    ScmiClient client;
    auto disc = client.discover(h);
    assert(disc.ok);
    FakeFastOps fast{&h};
    client.probeDomainControl(h, fast, disc.domains[0], true);
    client.probeDomainControl(h, fast, disc.domains[1], true);

    Governor gov;
    uint64_t t = 500000ULL;
    gov.init(disc, t, 0ULL, 0ULL);
    gov.syncHardwareIdx(0, 0u);
    gov.syncHardwareIdx(1, 0u);

    // 1. Post-idle 100 ms gap followed by a single 950% spike MUST NOT false-arm compute burst.
    t += kDeepIdlePollUs;
    auto act = gov.step(t, {950u, 950u}, 0ULL, 0ULL);
    assert(!act.computeBurstActive && !gov.computeBurst().active());
    if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
    if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);

    // Drop back to floor.
    for (unsigned i = 0; i < 10u; ++i) {
        t += kActivePollUs;
        act = gov.step(t, {0u, 0u}, 0ULL, 0ULL);
        if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
        if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
    }
    assert(gov.domain(0).curIdx == 0u && gov.domain(1).curIdx == 0u);

    // 2. Touch + single-core high busy (>= 85%, meanPermille == nullptr) caps C0 snap at 72%.
    uint64_t touchCnt = 1ULL;
    t += kActivePollUs;
    const uint64_t touchSnapStart = t;
    act = gov.step(t, {860u, 0u}, touchCnt, 0ULL);
    assert(act.touchBoostActive && act.setRequested[0] && act.targetIdx[0] < 27u);
    {
        const auto &c0 = gov.domain(0).info;
        const uint64_t maxKHz = c0.opps[c0.count - 1u].freqKHz;
        const uint64_t capTargetKHz = (maxKHz * uint64_t(kC0TouchBurstSnapCapPct) + 99ULL) / 100ULL;
        unsigned expectedC0Cap = 0u;
        for (unsigned i = 0; i < c0.count; ++i) {
            if (c0.opps[i].freqKHz >= capTargetKHz) { expectedC0Cap = i; break; }
        }
        assert(act.targetIdx[0] == expectedC0Cap);
    }
    assert(act.setRequested[1]);
    gov.recordSetResult(0, act.targetIdx[0], t, true);
    gov.recordSetResult(1, act.targetIdx[1], t, true);
    assert(gov.touchFloorMet(t, false));

    // 2b. Touch + multi-core high busy (mean >= 38%) still snaps C0 straight to max OPP (idx 27).
    const unsigned touchMultiMean[kDomains] = {860u, 0u};
    t += kActivePollUs;
    act = gov.step(t, {860u, 0u}, touchCnt, 0ULL, kBootEscortMaxSwaps, false, touchMultiMean);
    assert(act.touchBoostActive && act.setRequested[0] && act.targetIdx[0] == 27u);
    gov.recordSetResult(0, act.targetIdx[0], t, true);

    // Settle load to idle during touch window, then expire -> 1-tick fastDrop straight to l0!
    for (unsigned i = 0; i < 4u; ++i) {
        t += kActivePollUs;
        act = gov.step(t, {0u, 0u}, touchCnt, 0ULL);
        assert(act.touchBoostActive);
        if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
        if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
    }
    t = touchSnapStart + kTouchBoostUs;
    act = gov.step(t, {0u, 0u}, touchCnt, 0ULL);
    assert(!act.touchBoostActive && !gov.touchFloorMet(t, false));
    assert(act.setRequested[0] && act.targetIdx[0] == 0u);
    assert(act.setRequested[1] && act.targetIdx[1] == 0u);
    gov.recordSetResult(0, act.targetIdx[0], t, true);
    gov.recordSetResult(1, act.targetIdx[1], t, true);

    // 3. Rate-limit retry: touch arriving 200 us after a drop (rateLimitUs=1000) sets nextDelayUs < 8 ms!
    ++touchCnt;
    t += 200ULL;
    act = gov.step(t, {0u, 0u}, touchCnt, 0ULL);
    assert(act.touchBoostActive && !act.setRequested[0] && !act.setRequested[1]);
    assert(act.nextDelayUs < kActivePollUs && act.nextDelayUs >= 500ULL);
    t += act.nextDelayUs;
    act = gov.step(t, {0u, 0u}, touchCnt, 0ULL);
    assert(act.setRequested[0] && act.setRequested[1]);
    gov.recordSetResult(0, act.targetIdx[0], t, true);
    gov.recordSetResult(1, act.targetIdx[1], t, true);
    t += kTouchBoostUs;
    act = gov.step(t, {0u, 0u}, touchCnt, 0ULL);
    if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
    if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
    assert(gov.domain(0).curIdx == 0u && gov.domain(1).curIdx == 0u);

    // 4. Arm per-domain compute burst via 5x 8 ms (40 ms) C0 multi-core saturation; C1 stays unbridged & parked at l0!
    const unsigned c0BurstMean[kDomains] = {480u, 25u};
    for (unsigned i = 0; i < 5u; ++i) {
        t += kActivePollUs;
        act = gov.step(t, {860u, 50u}, touchCnt, 0ULL, kBootEscortMaxSwaps, false, c0BurstMean);
        if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
        if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
    }
    assert(act.computeBurstActive && act.computeBurstDomainActive[0] && !act.computeBurstDomainActive[1]);
    assert(gov.computeBurst().active(0) && !gov.computeBurst().active(1));
    assert(!gov.computeBurst().sustained(0) && !gov.computeBurst().sustained(1));
    assert(gov.domain(0).curIdx == 27u);
    assert(gov.domain(1).curIdx == 0u && "C0 compute burst must NEVER wake idle C1 (<15%)!");

    // 5. Continuous compute burst prevents premature 32 ms drop across a 64 ms (8-tick) pause (< 80 ms short release)!
    for (unsigned i = 0; i < 8u; ++i) {
        t += kActivePollUs;
        act = gov.step(t, {200u, 50u}, touchCnt, 0ULL);
        assert(!act.setRequested[0] && gov.domain(0).curIdx == 27u);
    }

    // 6. Sustain >= 400 ms continuous C0 compute to arm 250 ms per-domain bridge on C0 only.
    for (unsigned i = 0; i < 52u; ++i) {
        t += kActivePollUs;
        act = gov.step(t, {860u, 50u}, touchCnt, 0ULL, kBootEscortMaxSwaps, false, c0BurstMean);
        if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
        if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
    }
    assert(gov.computeBurst().sustained(0) && gov.computeBurst().sustainedBridges(0) >= 1u);
    assert(!gov.computeBurst().active(1) && !gov.computeBurst().sustained(1));

    // 7a. 200 ms (< 250 ms) inter-workload gap on C0: drops cleanly to l0 after ~96 ms idle,
    //     stays bridged on C0, snaps C0 to 3.63 GHz on TICK 1, and does NOT hijack C1!
    const uint64_t gapStart0 = t;
    while (t - gapStart0 < 200000ULL) {
        t += act.nextDelayUs;
        act = gov.step(t, {0u, 0u}, touchCnt, 0ULL);
        if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
        if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
    }
    assert(gov.domain(0).curIdx == 0u && gov.domain(1).curIdx == 0u);
    assert(gov.computeBurst().active(0) && gov.computeBurst().sustained(0));
    assert(!gov.computeBurst().active(1));

    // C0 snaps to l27 on tick 1 (>= 800, mean >= 380), while C1 at 780 scales proportionally (NOT hijacked by C0!).
    t += kActivePollUs;
    const unsigned c0SnapMean[kDomains] = {450u, 390u};
    act = gov.step(t, {820u, 780u}, touchCnt, 0ULL, kBootEscortMaxSwaps, false, c0SnapMean);
    assert(act.computeBurstDomainActive[0] && !act.computeBurstDomainActive[1]);
    assert(act.setRequested[0] && act.targetIdx[0] == 27u);
    assert(act.setRequested[1] && act.targetIdx[1] < 28u && "C0 compute burst must NOT hijack C1 burstSnap!");
    gov.recordSetResult(0, act.targetIdx[0], t, true);
    gov.recordSetResult(1, act.targetIdx[1], t, true);

    // 7b. Independently arm sustained compute on C1 (400 ms), bridge a 200 ms (< 250 ms) gap,
    //     and snap C1 straight to l28 (4.61 GHz) on tick 1 when C1 resumes at 780 permille!
    for (unsigned i = 0; i < 55u; ++i) {
        t += kActivePollUs;
        act = gov.step(t, {50u, 850u}, touchCnt, 0ULL);
        if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
        if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
    }
    assert(gov.computeBurst().sustained(1) && !gov.computeBurst().active(0));
    const uint64_t gapStart1 = t;
    while (t - gapStart1 < 200000ULL) {
        t += act.nextDelayUs;
        act = gov.step(t, {0u, 0u}, touchCnt, 0ULL);
        if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
        if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
    }
    assert(gov.domain(0).curIdx == 0u && gov.domain(1).curIdx == 0u);
    assert(gov.computeBurst().active(1) && gov.computeBurst().sustained(1));

    t += kActivePollUs;
    act = gov.step(t, {50u, 780u}, touchCnt, 0ULL);
    assert(act.computeBurstDomainActive[1] && act.setRequested[1] && act.targetIdx[1] == 28u);
    assert(!act.setRequested[0] && gov.domain(0).curIdx == 0u);
    gov.recordSetResult(1, act.targetIdx[1], t, true);

    // 8. Thermal red line (88 C -> 85%) strictly caps C1 immediately!
    gov.updateThermal(1, true, kThermalTier1Enter);
    t += kActivePollUs;
    act = gov.step(t, {50u, 900u}, touchCnt, 0ULL);
    assert(act.setRequested[1]);
    assert(gov.domain(1).info.opps[act.targetIdx[1]].freqKHz * 100ULL <=
           gov.domain(1).info.opps[28].freqKHz * 85ULL);
    gov.recordSetResult(1, act.targetIdx[1], t, true);
    gov.updateThermal(1, true, 700);

    // 9. Display sleep clears sustained compute burst in 0 ms, drops immediately with 0 hysteresis wait,
    //    and settles to l0 cleanly as EWMA decays!
    const unsigned preSleepIdx = gov.domain(1).curIdx;
    t += kActivePollUs;
    act = gov.step(t, {0u, 0u}, touchCnt, 0ULL, kBootEscortMaxSwaps, /*displaySleeping=*/true);
    assert(!act.computeBurstActive && !gov.computeBurst().active() && !gov.computeBurst().sustained());
    assert(act.setRequested[1] && act.targetIdx[1] < preSleepIdx);
    gov.recordSetResult(1, act.targetIdx[1], t, true);
    for (unsigned i = 0; i < 3u; ++i) {
        t += act.nextDelayUs;
        act = gov.step(t, {0u, 0u}, touchCnt, 0ULL, kBootEscortMaxSwaps, /*displaySleeping=*/true);
        if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
    }
    assert(gov.domain(1).curIdx == 0u && act.nextDelayUs == kSleepPollUs);
}

void testPerDomainComputeBurstAndThermalRatchetRelease()
{
    auto h = makePlk110V4Harness(true, true);
    ScmiClient client;
    auto disc = client.discover(h);
    assert(disc.ok);
    FakeFastOps fast{&h};
    client.probeDomainControl(h, fast, disc.domains[0], true);
    client.probeDomainControl(h, fast, disc.domains[1], true);

    // 1. Daily single-core 60% intermittent load (plus isolated 1-tick 80% spikes) MUST release
    //    within 250 ms sustained bridge timeout instead of locking cb=1/1 for 60 seconds!
    {
        Governor gov;
        uint64_t t = 100000ULL;
        gov.init(disc, t, 0ULL, 0ULL);
        gov.syncHardwareIdx(0, 0u);
        gov.syncHardwareIdx(1, 0u);

        // Arm sustained compute on C1 (400+ ms continuous 860 permille).
        const unsigned armMean[kDomains] = {20u, 430u};
        for (unsigned i = 0; i < 55u; ++i) {
            t += kActivePollUs;
            auto act = gov.step(t, {50u, 860u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, armMean);
            if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
            if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
        }
        assert(gov.computeBurst().active(1) && gov.computeBurst().sustained(1));
        assert(!gov.computeBurst().active(0) && gov.computeBurst().activations(0) == 0u);
        assert(gov.computeBurst().activations(1) == 1u && gov.computeBurst().sustainedBridges(1) == 1u);

        // Simulate 60 seconds (7500 x 8 ms) of daily intermittent single-core 60% load
        // (2-tick 600 permille bursts every 120 ms) + isolated 1-tick 800 permille glitches every 160 ms.
        const uint64_t releaseStartUs = t;
        uint64_t releasedAtUs = 0ULL;
        for (unsigned tick = 0; tick < 7500u; ++tick) {
            t += kActivePollUs;
            unsigned busy1 = 80u;
            unsigned mean1 = 40u;
            if ((tick % 15u) < 2u) { // every 120 ms: 16 ms single-core 60% burst
                busy1 = 600u;
                mean1 = 300u;
            } else if ((tick % 20u) == 10u) { // every 160 ms: isolated 8 ms single-core 80% spike
                busy1 = 800u;
                mean1 = 400u;
            }
            const unsigned dailyMean[kDomains] = {30u, mean1};
            auto act = gov.step(t, {100u, busy1}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, dailyMean);
            if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
            if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
            if (!releasedAtUs && !gov.computeBurst().active(1)) {
                releasedAtUs = t;
            }
        }
        assert(releasedAtUs != 0ULL && "ComputeBurstTracker must release instead of locking for 60s!");
        assert(releasedAtUs - releaseStartUs <= kComputeBurstSustRelUs + 4ULL * kActivePollUs);
        assert(!gov.computeBurst().active(1) && !gov.computeBurst().sustained(1));
        assert(gov.computeBurst().activations(1) == 1u && gov.computeBurst().sustainedBridges(1) == 1u);
    }

    // 2. Per-domain isolation: C0 sustained compute never delays C1 ramp-down (4 windows, not 12)
    //    and never arms C1 burstSnap; genuine multi-core (mean >= 450) & smoothed (>= 700) keep C0 alive.
    {
        Governor gov;
        uint64_t t = 200000ULL;
        gov.init(disc, t, 0ULL, 0ULL);
        gov.syncHardwareIdx(0, 0u);
        gov.syncHardwareIdx(1, 0u);

        const unsigned c0HeavyMean[kDomains] = {900u, 0u};
        for (unsigned i = 0; i < 55u; ++i) {
            t += kActivePollUs;
            auto act = gov.step(t, {950u, 0u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, c0HeavyMean);
            if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
            if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
        }
        assert(gov.computeBurst().active(0) && gov.computeBurst().sustained(0));
        assert(!gov.computeBurst().active(1) && !gov.computeBurst().sustained(1));

        // While C0 stays saturated & active(0)==true, C1 parked at l20 with 10% load drops in 4 windows!
        gov.syncHardwareIdx(1, 20u);
        unsigned c1DropTick = 0u;
        for (unsigned i = 1u; i <= 6u; ++i) {
            t += kActivePollUs;
            auto act = gov.step(t, {950u, 100u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, c0HeavyMean);
            if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
            if (act.setRequested[1]) {
                gov.recordSetResult(1, act.targetIdx[1], t, true);
                if (!c1DropTick) c1DropTick = i;
            }
        }
        assert(c1DropTick == kRampDownWindows && "C0 burst must NOT stretch C1 down-hysteresis to 12 windows!");
        assert(gov.domain(1).curIdx < 20u);

        // Multi-core C0 workload (mean = 480 >= 450, raw = 520) keeps C0 sustained burst alive > 400 ms!
        const unsigned mcMean[kDomains] = {480u, 0u};
        for (unsigned i = 0; i < 50u; ++i) {
            t += kActivePollUs;
            auto act = gov.step(t, {520u, 0u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, mcMean);
            if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
            if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
        }
        assert(gov.computeBurst().active(0) && gov.computeBurst().sustained(0));

        // Single-core C0 background load (raw = 720, mean = 120 < 380, !touch) MUST release C0 burst!
        const unsigned scMean[kDomains] = {120u, 0u};
        for (unsigned i = 0; i < 50u; ++i) {
            t += kActivePollUs;
            auto act = gov.step(t, {720u, 0u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, scMean);
            if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
            if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
        }
        assert(!gov.computeBurst().active(0) && !gov.computeBurst().sustained(0));
    }

    // 3. Thermal Tier >= 1 ratchet release:
    //    (a) burstSnap disabled (proportional ramp instead of snapping to maxAllowed),
    //    (b) 12-window down-hysteresis reverted to 4 windows (32 ms) even while computeBurst active,
    //    (c) tight [55%, 68%] energy-saving deadband enforced even when tcap=70% puts freq < 75%!
    {
        Governor gov;
        uint64_t t = 300000ULL;
        gov.init(disc, t, 0ULL, 0ULL);
        gov.syncHardwareIdx(0, 0u);
        gov.syncHardwareIdx(1, 0u);

        // Arm sustained compute burst on C1.
        const unsigned c1Mean[kDomains] = {20u, 500u};
        for (unsigned i = 0; i < 55u; ++i) {
            t += kActivePollUs;
            auto act = gov.step(t, {50u, 850u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, c1Mean);
            if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
            if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
        }
        assert(gov.computeBurst().active(1) && gov.computeBurst().sustained(1));

        // 3a. Enter Thermal Tier 1 (88.0 C -> 85% cap, maxAllowed = l20 = 3859 MHz).
        //     Place C1 at l8 (1747 MHz): rawBusy=800 (>= 750 snap threshold, < 920) MUST ramp proportionally
        //     instead of snapping straight to maxAllowed (l20)!
        gov.updateThermal(1, true, kThermalTier1Enter);
        assert(gov.thermal().tier(1) == 1u && gov.thermal().capPct(1) == 85u);
        gov.syncHardwareIdx(1, 8u);
        t += kActivePollUs;
        auto act = gov.step(t, {50u, 800u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, c1Mean);
        assert(act.computeBurstDomainActive[1] && act.setRequested[1]);
        assert(act.targetIdx[1] > 8u && act.targetIdx[1] < 20u &&
               "Thermal tier >= 1 must disable burstSnap and use proportional scaling!");
        gov.recordSetResult(1, act.targetIdx[1], t, true);

        // 3b. Enter Thermal Tier 2 (93.0 C -> tcap=70%, maxAllowed = l16 = 3129.6 MHz = 67.9% < 75% Turbo!).
        gov.updateThermal(1, true, kThermalTier2Enter);
        assert(gov.thermal().tier(1) == 2u && gov.thermal().capPct(1) == 70u);

        // Verify upper bound of [55%, 68%] tight deadband under tcap=70% (freq < 75%):
        // 650 permille (> 620 normal upThresh, <= 680 tight upThresh) MUST HOLD at l14 (57.9% < 75%)!
        gov.syncHardwareIdx(1, 14u); // 2668.8 MHz = 57.9% of 4608 MHz
        const unsigned holdMean[kDomains] = {20u, 500u};
        for (unsigned i = 0; i < 4u; ++i) {
            t += kActivePollUs;
            act = gov.step(t, {50u, 650u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, holdMean);
            assert(!act.setRequested[1] && "Thermal tier >= 1 must hold 650 permille in [55%, 68%] deadband!");
        }
        assert(gov.computeBurst().active(1));

        // 3c. Verify lower bound of [55%, 68%] tight deadband AND 4-window (NOT 12-window!) ramp-down
        //     while C1 is capped at l16 (3129.6 MHz = 67.9% < 75%) AND computeBurst().active(1) is STILL true!
        gov.syncHardwareIdx(1, 16u); // 3129.6 MHz = 67.9% of 4608 MHz (tcap=70% ceiling)
        const unsigned coolMean[kDomains] = {20u, 250u};
        // First tick brings smoothed from 650 -> 556, tick 2 brings smoothed -> 521 (< 550);
        // then 4 consecutive windows (ticks 2..5) MUST drop C1 below l16 while active(1) is still true!
        unsigned dropTick = 0u;
        for (unsigned i = 1u; i <= 8u; ++i) {
            t += kActivePollUs;
            act = gov.step(t, {50u, 500u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, coolMean);
            if (act.setRequested[1]) {
                assert(act.targetIdx[1] < 16u);
                assert(gov.computeBurst().active(1) && "Drop must happen in 4 windows even while burst is still active!");
                gov.recordSetResult(1, act.targetIdx[1], t, true);
                dropTick = i;
                break;
            }
        }
        assert(dropTick > 0u && dropTick <= kRampDownWindows + 2u &&
               "Thermal tier >= 1 must drop 500 permille under [55%, 68%] deadband in 4 windows, not 12!");
        assert(gov.domain(1).curIdx < 16u);

        // Cool back below Tier 1 exit (83.9 C -> tier 0, cap 100%): normal [42%, 62%] deadband resumes < 75%.
        gov.updateThermal(1, true, 839);
        assert(gov.thermal().tier(1) == 0u && gov.thermal().capPct(1) == 100u);
        gov.syncHardwareIdx(1, 14u); // 57.9% < 75%
        for (unsigned i = 0; i < 6u; ++i) {
            t += kActivePollUs;
            act = gov.step(t, {50u, 500u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, coolMean);
            assert(!act.setRequested[1] && "At tier 0 (<75% freq), 500 permille holds in normal [42%, 62%] deadband!");
        }
        t += kActivePollUs;
        act = gov.step(t, {50u, 650u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, coolMean);
        assert(act.setRequested[1] && act.targetIdx[1] > 14u &&
               "At tier 0 (<75% freq), 650 permille ramps up above 62% normal threshold!");
    }
}

void testBoot184C0UnpinningAndThermalRelief()
{
    auto h = makePlk110V4Harness(true, true);
    ScmiClient client;
    auto disc = client.discover(h);
    assert(disc.ok);
    FakeFastOps fast{&h};
    client.probeDomainControl(h, fast, disc.domains[0], true);
    client.probeDomainControl(h, fast, disc.domains[1], true);

    static constexpr unsigned spikes[4] = {800u, 860u, 920u, 840u};

    // 1. Prime C0 to Turbo + sustained ComputeBurst + BCM Tier 4 + ACV=1, then simulate boot184
    //    07:34:50 quiet 10-fps screen (mean=268, 1 of 6 C0 cores spiking 800..920, !touchActive).
    {
        Governor gov;
        CpuBcmTracker bcm;
        GpuSubmitBursts gpu;
        uint64_t t = 1000000ULL;
        uint64_t touchCnt = 0ULL;
        gov.init(disc, t, touchCnt, 0ULL);
        gov.syncHardwareIdx(0, 0u);
        gov.syncHardwareIdx(1, 0u);

        const unsigned primeMean[kDomains] = {500u, 50u};
        for (unsigned i = 0; i < 60u; ++i) {
            t += kActivePollUs;
            auto act = gov.step(t, {900u, 80u}, touchCnt, 0ULL, kBootEscortMaxSwaps, false, primeMean);
            if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
            if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
            unsigned target = bcm.currentTier();
            if (bcm.evaluate(t, false, act.allIdle, gov.effectiveFreqPct(0),
                             gov.effectiveFreqPct(1), true, target, act.renderActive)) {
                bcm.recordCommitted(target);
            }
        }
        assert(gov.effectiveFreqKHz(0) >= 3300000u && gov.computeBurst().active(0) && gov.computeBurst().sustained(0));
        assert(bcm.currentTier() == 4u);
        assert(encodeAcvVoteWord(false, gov.effectiveFreqKHz(0), gov.effectiveFreqKHz(1)) == kAcvVoteActiveWord);

        const uint64_t quietStartUs = t;
        uint64_t lastSubmitUs = t;
        uint64_t disarmUs = 0ULL;
        uint64_t drop1800Us = 0ULL;
        uint32_t maxC0After1s = 0u;
        unsigned maxTierAfter1s = 0u;
        for (unsigned i = 0; i < 3750u; ++i) { // 30 s
            t += kActivePollUs;
            if (t - lastSubmitUs >= 100000ULL) {
                assert(!gpu.noteSubmit(t));
                lastSubmitUs = t;
            }
            const unsigned quietMean[kDomains] = {268u, 40u};
            const unsigned quietRaw[kDomains] = {spikes[i & 3u], 60u};
            auto act = gov.step(t, quietRaw, touchCnt, gpu.latestFrameBurstUs(),
                                kBootEscortMaxSwaps, false, quietMean);
            if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
            if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
            const bool activeLoad = quietRaw[0] >= kIdleBusyPermille || quietRaw[1] >= kIdleBusyPermille ||
                act.touchBoostActive || act.frameBoostActive || act.wiBoostActive || act.latBoostActive;
            unsigned target = bcm.currentTier();
            if (bcm.evaluate(t, false, act.allIdle, gov.effectiveFreqPct(0),
                             gov.effectiveFreqPct(1), activeLoad, target, act.renderActive)) {
                bcm.recordCommitted(target);
            }
            const uint32_t mhz0 = gov.effectiveFreqKHz(0) / 1000u;
            if (!disarmUs && !gov.computeBurst().active(0)) disarmUs = t - quietStartUs;
            if (!drop1800Us && mhz0 < 1800u) drop1800Us = t - quietStartUs;
            if (t - quietStartUs >= 1000000ULL) {
                if (mhz0 > maxC0After1s) maxC0After1s = mhz0;
                if (bcm.currentTier() > maxTierAfter1s) maxTierAfter1s = bcm.currentTier();
            }
        }
        assert(disarmUs > 0ULL && disarmUs <= kComputeBurstSustRelUs + 4ULL * kActivePollUs);
        assert(drop1800Us > 0ULL && drop1800Us <= 250000ULL);
        assert(!gov.computeBurst().active(0) && !gov.computeBurst().sustained(0));
        assert(maxC0After1s < 1800u && gov.effectiveFreqKHz(0) < 1800000u);
        assert(maxTierAfter1s < 3u && bcm.currentTier() < 3u);
        assert(encodeAcvVoteWord(false, gov.effectiveFreqKHz(0), gov.effectiveFreqKHz(1)) == kAcvVoteIdleWord);

        // Touch during quiet screen (mean=268 < 380) caps C0 at 72% (~2.6 GHz) and raises C1 >= 52%.
        ++touchCnt;
        t += kActivePollUs;
        const unsigned touchMean[kDomains] = {268u, 40u};
        auto act = gov.step(t, {860u, 60u}, touchCnt, gpu.latestFrameBurstUs(),
                            kBootEscortMaxSwaps, false, touchMean);
        {
            const auto &c0 = gov.domain(0).info;
            const uint64_t capTargetKHz = (c0.opps[c0.count - 1u].freqKHz * uint64_t(kC0TouchBurstSnapCapPct) + 99ULL) / 100ULL;
            unsigned expectedC0Cap = 0u;
            for (unsigned i = 0; i < c0.count; ++i) {
                if (c0.opps[i].freqKHz >= capTargetKHz) { expectedC0Cap = i; break; }
            }
            assert(act.touchBoostActive && act.setRequested[0] && act.targetIdx[0] == expectedC0Cap && act.targetIdx[0] < 27u);
        }
        assert(act.setRequested[1]);
        assert(gov.domain(1).info.opps[act.targetIdx[1]].freqKHz * 100ULL >=
               gov.domain(1).info.opps[28].freqKHz * kTouchFloorPct[1]);
        gov.recordSetResult(0, act.targetIdx[0], t, true);
        gov.recordSetResult(1, act.targetIdx[1], t, true);

        // Multi-core compute (mean >= 500, !touchActive) ramps C0 and C1 to full max in 2 ticks (16 ms).
        t += kTouchBoostUs;
        const unsigned mcMean[kDomains] = {500u, 500u};
        for (unsigned k = 0; k < 12u; ++k) {
            t += kActivePollUs;
            act = gov.step(t, {0u, 0u}, touchCnt, 0ULL, kBootEscortMaxSwaps, false, touchMean);
            if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
            if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
        }
        assert(gov.domain(0).curIdx == 0u && gov.domain(1).curIdx == 0u);
        for (unsigned k = 0; k < kJumpMaxConfirmWindows; ++k) {
            t += kActivePollUs;
            act = gov.step(t, {950u, 950u}, touchCnt, 0ULL, kBootEscortMaxSwaps, false, mcMean);
            if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
            if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
        }
        assert(gov.domain(0).curIdx == 27u && gov.domain(1).curIdx == 28u);

        // Work Interval deadline miss (!touchActive, mean=268) still unlocks C0 above 1.8 GHz.
        gov.syncHardwareIdx(0, 11u);
        t += kActivePollUs;
        WorkIntervalSnapshot wi{};
        wi.valid = true;
        wi.caRenderLastUs = t - 1000ULL;
        wi.caRenderPeakPermille = 950u;
        wi.caRenderMissDelta = 1u;
        act = gov.step(t, {860u, 60u}, touchCnt, 0ULL, kBootEscortMaxSwaps, false, touchMean, &wi);
        assert(act.wiBoostActive && act.setRequested[0] && act.targetIdx[0] > 12u);
    }

    // 2. Cold start on boot184 quiet screen: ComputeBurst NEVER arms across 30 s, C0 < 1.8 GHz, BCM < Tier 3, ACV=0.
    {
        Governor gov;
        CpuBcmTracker bcm;
        uint64_t t = 1000000ULL;
        gov.init(disc, t, 0ULL, 0ULL);
        gov.syncHardwareIdx(0, 0u);
        gov.syncHardwareIdx(1, 0u);
        for (unsigned i = 0; i < 3750u; ++i) {
            t += kActivePollUs;
            const unsigned quietMean[kDomains] = {268u, 40u};
            const unsigned quietRaw[kDomains] = {spikes[i & 3u], 60u};
            auto act = gov.step(t, quietRaw, 0ULL, 0ULL, kBootEscortMaxSwaps, false, quietMean);
            if (act.setRequested[0]) gov.recordSetResult(0, act.targetIdx[0], t, true);
            if (act.setRequested[1]) gov.recordSetResult(1, act.targetIdx[1], t, true);
            unsigned target = bcm.currentTier();
            if (bcm.evaluate(t, false, act.allIdle, gov.effectiveFreqPct(0),
                             gov.effectiveFreqPct(1), true, target, act.renderActive)) {
                bcm.recordCommitted(target);
            }
            assert(gov.effectiveFreqKHz(0) < 1800000u);
            assert(bcm.currentTier() < 3u);
            assert(encodeAcvVoteWord(false, gov.effectiveFreqKHz(0), gov.effectiveFreqKHz(1)) == kAcvVoteIdleWord);
        }
        assert(gov.computeBurst().activations(0) == 0u && !gov.computeBurst().active(0));
    }

    // 3. Unpinned C0 Turbo deadband: rawBusy=600 (<680, >=550) does NOT hold C0 in Turbo when smoothed < 550 & mean < 380.
    {
        Governor gov;
        uint64_t t = 1000000ULL;
        gov.init(disc, t, 0ULL, 0ULL);
        gov.syncHardwareIdx(0, 24u); // 3302.4 MHz (Turbo)
        gov.syncHardwareIdx(1, 0u);
        const unsigned quietMean[kDomains] = {268u, 40u};
        bool dropped = false;
        for (unsigned i = 0; i < kRampDownWindows + 2u; ++i) {
            t += kActivePollUs;
            auto act = gov.step(t, {600u, 40u}, 0ULL, 0ULL, kBootEscortMaxSwaps, false, quietMean);
            if (act.setRequested[0]) {
                assert(gov.domain(0).info.opps[act.targetIdx[0]].freqKHz < 1800000u);
                gov.recordSetResult(0, act.targetIdx[0], t, true);
                dropped = true;
                break;
            }
        }
        assert(dropped);
    }
}

void testQuietDdrUnpinAndSustainedThermalAndPressure()
{
    // 1. Quiet DDR BCM un-pin: no forced t2 on static/quiet frames (<350 & !touch),
    //    and active load (>=450) required before stepping to t3/t4.
    assert(CpuBcmTracker::targetTierFor(false, true, 10u, 16u, false, true, 200u, false) == 0u);
    assert(CpuBcmTracker::targetTierFor(false, false, 40u, 16u, true, true, 349u, false) == 1u);
    assert(CpuBcmTracker::targetTierFor(false, false, 40u, 16u, true, true, 350u, false) == 2u);
    assert(CpuBcmTracker::targetTierFor(false, false, 40u, 16u, true, true, 100u, true) == 2u);
    assert(CpuBcmTracker::targetTierFor(false, false, 75u, 16u, true, true, 449u, false) == 2u);
    assert(CpuBcmTracker::targetTierFor(false, false, 75u, 16u, true, true, 450u, false) == 3u);
    assert(CpuBcmTracker::targetTierFor(false, false, 95u, 40u, true, true, 449u, true) == 2u);
    assert(CpuBcmTracker::targetTierFor(false, false, 95u, 40u, true, true, 450u, false) == 4u);

    // 2. Battery telemetry is independent of TSENS tiers and 10 s C1 hot-die decay.
    {
        ThermalCap tc;
        assert(tc.update(0, true, 880) == 85u && tc.update(1, true, 880) == 85u);
        assert(tc.update(1, true, 930) == 70u && tc.update(1, true, 970) == 55u);
        assert(tc.update(1, true, 930) == 55u);
        assert(tc.update(1, true, 929) == 70u);
        assert(tc.update(1, true, 890) == 70u);
        assert(tc.update(1, true, 889) == 85u);
        assert(tc.update(1, true, 840) == 85u);
        assert(tc.update(1, true, 839) == 100u);

        tc.update(1, true, 550);
        for (int32_t t = -2000; t <= 9000; ++t) {
            tc.updateBatteryThermal(true, t);
            assert(tc.lastBatCentiC() == t);
            assert(tc.capPct(0) == 85u && tc.capPct(1) == 100u);
        }
        tc.updateBatteryThermal(false, 2000);
        tc.updateBatteryThermal(true, 3900, false);
        assert(tc.lastBatCentiC() == 9000);
        assert(tc.capPct(0) == 85u && tc.capPct(1) == 100u);
        tc.updateBatteryThermal(true, 3700);
        assert(tc.lastBatCentiC() == 3700);

        // Cold short-burst C1=930 stays at 70% until 10 s continuous, then steps down to 35%.
        uint64_t t = 1000000ULL;
        assert(tc.update(1, true, 930) == 70u);
        assert(tc.updateSustainedHotDie(t, true, 930) == 70u && !tc.sustainedHotDieDecayed());
        assert(tc.updateSustainedHotDie(t + 5000000ULL, true, 900) == 70u); // >=890 keeps timer
        assert(tc.updateSustainedHotDie(t + 9999999ULL, true, 930) == 70u);
        assert(tc.updateSustainedHotDie(t + 10000000ULL, true, 930) == 35u && tc.sustainedHotDieDecayed());
        assert(tc.updateSustainedHotDie(t + 11000000ULL, true, 890) == 35u); // 890 does not reset
        assert(tc.updateSustainedHotDie(t + 12000000ULL, true, 889) == 70u && !tc.sustainedHotDieDecayed());
        assert(tc.update(1, true, 889) == 85u);

        // Dipping <890 before 10 s resets the timer cleanly.
        assert(tc.updateSustainedHotDie(t + 20000000ULL, true, 940) == 85u);
        assert(tc.updateSustainedHotDie(t + 25000000ULL, true, 889) == 85u);
        assert(tc.updateSustainedHotDie(t + 30000000ULL, true, 940) == 85u);
        assert(tc.updateSustainedHotDie(t + 39999999ULL, true, 940) == 85u && !tc.sustainedHotDieDecayed());
        assert(tc.updateSustainedHotDie(t + 40000000ULL, true, 940) == 35u && tc.sustainedHotDieDecayed());
    }

    // 3. Repeating identical touches across the former pack bands must give
    //    the same requests as a governor without battery telemetry.
    {
        auto h = makePlk110V4Harness(true, true);
        ScmiClient client;
        auto disc = client.discover(h);
        assert(disc.ok);
        FakeFastOps fast{&h};
        client.probeDomainControl(h, fast, disc.domains[0], true);
        client.probeDomainControl(h, fast, disc.domains[1], true);

        Governor gov, control;
        uint64_t t = 100000ULL;
        gov.init(disc, t);
        control.init(disc, t);
        uint64_t touches = 0;
        for (int bat : {3900, 4099, 4100, 4200, 4299, 4300, 4600, 4300, 4100, 3900, 3700}) {
            t += kActivePollUs;
            gov.updateBatteryThermal(true, bat);
            ++touches;
            const auto act = gov.step(t, {950u, 950u}, touches, 0);
            const auto ref = control.step(t, {950u, 950u}, touches, 0);
            assert(act.touchBoostActive && ref.touchBoostActive);
            assert(!gov.primePauseRequested() && gov.thermalIndex(1, t) == 28u);
            for (unsigned d = 0; d < kDomains; ++d) {
                assert(gov.thermalIndex(d, t) == control.thermalIndex(d, t));
                assert(act.setRequested[d] == ref.setRequested[d]);
                if (!act.setRequested[d]) continue;
                assert(act.targetIdx[d] == ref.targetIdx[d]);
                gov.recordSetResult(d, act.targetIdx[d], t, true);
                control.recordSetResult(d, ref.targetIdx[d], t, true);
            }
        }
    }

    // 4. c1_thermal_state hysteresis contract.
    {
        assert(updateC1ThermalState(kC1ThermalOpen, true, 849, false) == kC1ThermalOpen);
        assert(updateC1ThermalState(kC1ThermalOpen, true, 850, false) == kC1ThermalConstrained);
        assert(updateC1ThermalState(kC1ThermalConstrained, true, 800, false) == kC1ThermalConstrained);
        assert(updateC1ThermalState(kC1ThermalConstrained, true, 799, false) == kC1ThermalOpen);
        assert(updateC1ThermalState(kC1ThermalOpen, true, 910, false) == kC1ThermalParked);
        assert(updateC1ThermalState(kC1ThermalOpen, true, 500, true) == kC1ThermalParked);
        assert(updateC1ThermalState(kC1ThermalParked, true, 850, false) == kC1ThermalParked);
        assert(updateC1ThermalState(kC1ThermalParked, true, 849, true) == kC1ThermalParked);
        assert(updateC1ThermalState(kC1ThermalParked, true, 849, false) == kC1ThermalConstrained);
        assert(updateC1ThermalState(kC1ThermalParked, false, 0, false) == kC1ThermalParked);
    }

    // 5. OSThermalPressureLevel {0, 10, 20, 30} hysteresis, multi-level step-down, hard clamp <= 30.
    {
        assert(stepThermalPressureLevel(0u, true, 779, true, 3999) == 0u);
        assert(stepThermalPressureLevel(0u, true, 780, true, 3000) == 10u);
        assert(stepThermalPressureLevel(0u, true, 500, true, 4000) == 10u);
        assert(stepThermalPressureLevel(10u, true, 720, true, 3000) == 10u);
        assert(stepThermalPressureLevel(10u, true, 719, true, 3800) == 10u);
        assert(stepThermalPressureLevel(10u, true, 719, true, 3799) == 0u);
        assert(stepThermalPressureLevel(0u, true, 840, true, 3000) == 20u);
        // Moderate pressure is a die-only vote. Sweep through both former
        // battery transitions and stop before independent heavy protection.
        for (int32_t bat = 4000; bat < 4600; ++bat) {
            assert(stepThermalPressureLevel(0u, true, 500, true, bat) == 10u);
            assert(stepThermalPressureLevel(10u, true, 839, true, bat) == 10u);
            assert(stepThermalPressureLevel(10u, true, 840, true, bat) == 20u);
            assert(stepThermalPressureLevel(20u, true, 780, true, bat) == 20u);
            assert(stepThermalPressureLevel(20u, true, 779, true, bat) == 10u);
            assert(stepThermalPressureLevel(30u, true, 779, true, bat) ==
                   (bat < 4400 ? 10u : 30u));
        }
        assert(stepThermalPressureLevel(20u, true, 780, true, 3000) == 20u);
        assert(stepThermalPressureLevel(20u, true, 779, true, 3000) == 10u);
        assert(stepThermalPressureLevel(0u, true, 900, true, 3000) == 30u);
        assert(stepThermalPressureLevel(0u, true, 500, true, 4600) == 30u);
        assert(stepThermalPressureLevel(30u, true, 840, true, 3000) == 30u);
        assert(stepThermalPressureLevel(30u, true, 839, true, 4400) == 30u);
        assert(stepThermalPressureLevel(30u, true, 839, true, 4399) == 20u);
        assert(stepThermalPressureLevel(30u, true, 700, true, 3500) == 0u);
        assert(stepThermalPressureLevel(50u, true, 1500, true, 9000) == 30u);
        assert(thermalPressureToSafeIopmWarn(0u) == 0u);
        assert(thermalPressureToSafeIopmWarn(10u) == 5u);
        assert(thermalPressureToSafeIopmWarn(20u) == 10u);
        assert(thermalPressureToSafeIopmWarn(30u) == 10u);
    }
}

void testPartialTsensProtection()
{
    using namespace infiniti_tsens;
    const Peak cool{410, true}, missing{}, low{410, false}, hot{1001, false};
    Readings scan{Binding::CpuGpuV2};
    Governor gov;
    scan.group[0] = scan.group[1] = cool;
    scan.group[gpuBank] = hot;
    gov.updateDieThermal(1, scan);
    assert(gov.thermal().tier(0) == 3 && gov.thermal().tier(1) == 3);
    scan.group[gpuBank] = low;
    gov.updateDieThermal(2, scan);
    assert(gov.thermal().tier(0) == 3 && gov.thermal().tier(1) == 3);
    scan.group[gpuBank] = missing;
    gov.updateDieThermal(3, scan);
    assert(gov.thermal().tier(0) == 3 && gov.thermal().tier(1) == 3);
    scan.group[gpuBank] = cool;
    scan.group[1] = low;
    gov.updateDieThermal(4, scan);
    assert(gov.thermal().tier(0) == 0 && gov.thermal().tier(1) == 3);
    scan.group[1] = cool;
    gov.updateDieThermal(5, scan);
    assert(gov.thermal().tier(1) == 0);

    scan.binding = Binding::CpuV1;
    scan.group[gpuBank] = missing;
    scan.group[1] = hot;
    gov.updateDieThermal(6, scan);
    assert(gov.thermal().tier(0) == 0 && gov.thermal().tier(1) == 3);
    gov.updateDieThermal(6 + kSustainedHotDieUs, scan);
    assert(gov.thermal().sustainedHotDieDecayed());
    scan.group[1] = low;
    gov.updateDieThermal(7 + kSustainedHotDieUs, scan);
    assert(gov.thermal().sustainedHotDieDecayed() && gov.thermal().tier(1) == 3);
    scan.group[1] = cool;
    gov.updateDieThermal(8 + kSustainedHotDieUs, scan);
    assert(!gov.thermal().sustainedHotDieDecayed() && gov.thermal().tier(1) == 0);

    auto scheduler = [](unsigned prior, Peak c1) {
        return c1.guardSeverity(prior, updateC1ThermalState(
            prior, c1.present(), c1.deciC, false));
    };
    assert(scheduler(kC1ThermalOpen, hot) == kC1ThermalParked);
    assert(scheduler(kC1ThermalParked, low) == kC1ThermalParked);
    assert(scheduler(kC1ThermalParked, missing) == kC1ThermalParked);
    assert(scheduler(kC1ThermalParked, cool) == kC1ThermalConstrained);
    assert(low.guardSeverity(kThermalPressureHeavy, kThermalPressureNone) == kThermalPressureHeavy);
    assert(hot.guardSeverity(kThermalPressureNone, kThermalPressureHeavy) == kThermalPressureHeavy);

    IopmThermalTracker io;
    auto feed = [&](uint64_t sec, Peak peak) {
        return io.evaluate(sec * 1000000ULL, peak.present(), peak.deciC, peak.complete);
    };
    feed(0, hot);
    feed(1, hot);
    assert(io.speedPct() == 85);
    io.recordDispatched(1000000ULL, io.warnLevel(), io.speedPct());
    feed(5, low);
    assert(io.filteredDeciC() == hot.deciC && io.speedPct() <= 85);
    feed(10, cool); // start a pending decrease
    feed(12, low);  // incomplete must cancel, even if the EMA is already cool
    feed(15, missing);
    assert(io.speedPct() == 85 && io.filteredDeciC() == cool.deciC);
    assert(!feed(16, cool).shouldDispatch && io.speedPct() == 85);
    assert(feed(18, cool).shouldDispatch && io.speedPct() == 100);
    // A not-yet-dispatched relaxation still needs a complete scan.
    assert(!feed(19, low).shouldDispatch && feed(20, cool).shouldDispatch);
}

} // namespace

int main()
{
    testPartialTsensProtection();
    testScmiProbeRange();
    testDynamicDiscoveryAndTransports();
    testScmiErrorsAndFallbacks();
    testFastLevelChannelSize();
    testFastLevelRateFallback();
    testRateLimitedDisplaySleepDownshift();
    testCpuUtilTracker();
    testCpuBusyCoverage();
    testGovernorPolicyBoostAndThermal();
    testGpuSubmitBurstBoundaries();
    testGpuBurstIdleWakeRace();
    testTouchReplacesSupersededKick();
    testIdleRecoveryDisplaySleepAndBackoff();
    testBootEscortPolicy();
    testFastLevelWindow();
    testFastGetLmhAntiWindup();
    testWorkInterval120HzClosedLoop();
    testIopmThermalNotification();
    testIopmThermalTrackerEmaAndOscillation();
    testCpuBcmMc4Sh5EncodingAndTracker();
    testMiniClpcTgSteeringPolicy();
    testComputeBurstBridgeAndTick1Snap();
    testPerDomainComputeBurstAndThermalRatchetRelease();
    testBoot184C0UnpinningAndThermalRelief();
    testQuietDdrUnpinAndSustainedThermalAndPressure();
    std::puts("PASS CPU DVFS: dynamic v3/v4 OPP discovery, DEN0056E 8/16/32/64b FastChannel+write-only DB, "
              "fastGet LMh anti-windup (4ms settle, 0 doorbell storm), proportional + burst-seed (46/38%) "
              "per-domain compute-burst bridge (40/400/80/250ms, mean>=450/smoothed>=700/2xpeak>=780), "
              "thermal tier>=1 ratchet release (no burstSnap, 4-win down, [55..68%] deadband), "
              "real GPU submit gaps (32ms frame floor, 20ms urgent wake), C1 >=15% gate, "
              "Mini-CLPC TG steer (NONUI->E override + policy dedup, Edge unpinned), "
              "120Hz WI (40ms fresh) + runnable_lat (>4/8ms) closed-loop, 8/12/24/100ms idle + 1000ms sleep backoff, "
              "Q8 EMA IOPM {0,5,10} (85/79C warn5, 97/93C EMA tier3, 0 chatter), TSENS 88/93/97C red-line, "
              "isolated MC4/SH5 4-tier BCM (>=t2 render floor, 140ms hyst)");
    return 0;
}
