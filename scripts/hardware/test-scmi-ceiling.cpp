// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "InfinitiCpuDvfs.h"
#include <cassert>
#include <cstdio>
#include <initializer_list>

using namespace infiniti_dvfs;

struct Io {
    uint32_t reg[kPdpSlotBytes / 4]{};
    uint32_t calls = 0;
    unsigned count = 5;
    int status = 0;
    Io() { reg[kShmemStatusOff / 4] = kScmiFree; }

    uint64_t nowUs() const { return 1000; }
    void delayUs(unsigned) { assert(false); }
    void barrier() {}
    uint32_t readShmem(unsigned off) { return reg[off / 4]; }
    void writeShmem(unsigned off, uint32_t value) { reg[off / 4] = value; }
    void ringDoorbell(uint32_t)
    {
        assert((readShmem(kShmemHeaderOff) & 255u) == kMsgDescribeFastChannel);
        assert(readShmem(kShmemLengthOff) == 12);
        const auto d = readShmem(kShmemPayloadOff);
        assert(d < kDomains && readShmem(kShmemPayloadOff + 4) == kMsgLimitsGet);
        ++calls;
        const uint32_t response[] = {0, 200, 0x17610140u + 8 * d, 0, 8, 0, 0, 0, 0, 0, 0, 0};
        writeShmem(kShmemStatusOff, kScmiFree);
        writeShmem(kShmemLengthOff, 8 + 4 * count);
        writeShmem(kShmemPayloadOff, uint32_t(status));
        for (unsigned i = 0; i < count; ++i) writeShmem(kShmemPayloadOff + 4 + 4 * i, response[i]);
    }
};

static DiscoveryResult fixture()
{
    DiscoveryResult disc{};
    disc.ok = true;
    disc.version = 0x40000;
    disc.totalDomains = kDomains;
    for (unsigned d = 0; d < kDomains; ++d) {
        auto &info = disc.domains[d];
        info.domainId = d;
        info.mode = TransportMode::FastChannel;
        info.haveLimits = info.supportsFast = info.probeDiag.fastGetMapOk = true;
        info.fastGet.valid = true;
        info.fastGet.chanAddr = 0x17610120 + 8 * d;
        info.fastGet.chanSize = 4;
        info.count = 28 + d;
        info.initialIdx = info.fwMaxIdx = info.count - 1;
        for (unsigned i = 0; i < info.count; ++i)
            info.opps[i] = {i * 7 + 1, i * 2, 768000u + 128000u * i, 0};
    }
    return disc;
}

static void protocol()
{
    auto disc = fixture();
    ScmiClient client;
    Io io;
    ScmiLimitsChannel channels[kDomains]{};
    auto probe = [&](unsigned d) { return client.discoverLimitsChannel(io, disc, d, channels[0]); };
    disc.version = 0x30000;
    assert(!probe(0));
    disc.version = 0x40000;
    disc.ok = false;
    assert(!probe(0));
    disc.ok = true;
    assert(!probe(2));
    auto &a = disc.domains[0];
    for (auto *f : {&a.haveLimits, &a.supportsFast, &a.probeDiag.fastGetMapOk, &a.fastGet.valid}) {
        *f = false;
        assert(!probe(0));
        *f = true;
    }
    a.mode = TransportMode::ObserverOnly;
    assert(!probe(0) && io.calls == 0);
    a.mode = TransportMode::FastChannel;
    io.status = -8;
    assert(!probe(0));
    io.status = 0;
    for (unsigned count : {0, 1, 4, 6, 10, 12}) {
        io.count = count;
        assert(!probe(0));
    }
    io.count = 11;
    assert(probe(0) && channels[0].rateUs == 200);
    io.count = 5;
    assert(client.discoverLimitsChannel(io, disc, 1, channels[1]));
    auto addr = [&](uintptr_t va) { return channels[0].bind(0, disc.domains, va, channels); };
    assert(addr(0x5120) == 0x5140);
    assert(!addr(0) && !addr(0x120) && !addr(0x5121) && !addr(UINTPTR_MAX - 3));
    assert(channels[1].bind(1,disc.domains,0x8128,channels)==0x8148);
    const auto pa = channels[1].physical;
    channels[1].physical -= 4;
    assert(!addr(0x5120) && !channels[1].bind(1,disc.domains,0x8128,channels));
    channels[1].physical = pa;
    disc.domains[1].fastGet.chanAddr = pa - 4;
    assert(!addr(0x5120));
    disc.domains[1].fastGet.chanAddr = 0x17610128;
    a.fastSet = {true,true,4,0,0x19980118,4,pa-8,1,0};
    assert(!addr(0x5120));
    a.fastSet = {true,false,0,0,pa-8,4,0,0,0};
    assert(!addr(0x5120));
    for (auto address : {0u,0x1760fffcu,0x17610002u,0x17610ffcu,0x17611000u,0x81f08100u}) {
        uint32_t words[5] = {0,0,address,0,8};
        assert(!channels[0].decode(words, 5) && !channels[0].physical);
    }
    for (unsigned i : {0,1,3,4,5,6,7,8,9,10}) {
        uint32_t words[11] = {0,0,0x176100f0,0,8};
        words[i] = UINT32_MAX;
        assert(!channels[0].decode(words, 11) && !channels[0].physical);
    }
}

static void policy()
{
    auto disc = fixture();
    Governor gov;
    gov.init(disc, 0);
    unsigned reads = 0;
    auto feed = [&](unsigned d, uint64_t now, unsigned n0, unsigned n1, unsigned n2, unsigned n3) {
        const unsigned keys[] = {n0,n1,n2,n3};
        unsigned n = 0;
        gov.observeFirmwareLimits(d, now, 100, [&](unsigned off) {
            assert(n < 4 && (n & 1) * 4 == off);
            ++reads;
            return keys[n++];
        });
    };
    feed(2, 100, 0, 0, 0, 0);
    feed(1, 0, 0, 0, 0, 0);
    assert(reads == 0);
    feed(1, 100, 15, 1, 15, 1);
    assert(gov.thermalIndex(1,100) == 2 && gov.firmwareLimit(1).valid());
    for (unsigned t : {2, 100, 199}) feed(1, t, 197, 1, 197, 1);
    assert(reads == 4 && gov.thermalIndex(1,199) == 2);
    feed(1, 200, 197, 1, 197, 8);
    feed(1, 300, 197, 1, 190, 1);
    feed(1, 400, 197, 0, 197, 0);
    feed(1, 500, 8, 15, 8, 15);
    feed(1, 600, 255, 1, 255, 1);
    assert(gov.thermalIndex(1,600) == 2 && !gov.firmwareLimit(1).valid());
    assert(gov.firmwareLimit(1).accepted() == 1 && gov.firmwareLimit(1).rejected() == 5);
    assert(gov.thermalIndex(0,600) == 27);
    feed(1, 700, 197, 1, 197, 1);
    assert(gov.thermalIndex(1,700) == 28);
    gov.updateThermal(1, true, 980);
    const auto hot = gov.thermalIndex(1,800);
    assert(hot < 28);
    feed(1, 800, 197, 190, 197, 190);
    assert(gov.thermalIndex(1,800) == hot);
    const unsigned busy[2]{1000,1000};
    auto act = gov.step(1000,busy,1,990,0);
    assert(act.setRequested[1] && act.targetIdx[1] <= hot);
    unsigned cases = 0;
    for (unsigned d = 0; d < 2; ++d) {
        auto &info = disc.domains[d];
        for (unsigned b = 0; b < info.count; ++b) {
            info.fwMaxIdx = b;
            gov.init(disc, 1000);
            for (unsigned i = 0; i < info.count; ++i) {
                for (unsigned j = 0; j <= i; ++j) {
                    const uint64_t t = 1000 + 8000 * ++cases;
                    const auto hi = info.opps[i].key, lo = info.opps[j].key;
                    feed(d, t, hi, lo, hi, lo);
                    const unsigned expected = i < b ? i : b;
                    assert(gov.thermalIndex(d,t) == expected);
                    act = gov.step(t,busy,t,t,0);
                    const auto effective = act.setRequested[d] ? act.targetIdx[d] : gov.domain(d).curIdx;
                    assert(effective <= expected);
                    if (act.setRequested[d]) gov.recordSetResult(d,effective,t,true);
                }
            }
        }
    }
    std::printf("PASS %u SCMI firmware ceiling combinations, metadata, alias, torn and missing reads, thermal intersection\n",cases);
}

int main()
{
    protocol();
    policy();
}
