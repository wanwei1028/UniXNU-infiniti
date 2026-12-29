// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import "../xMetalLibrary.h"
#include "HostChannel.hpp"
#import "../RecordedWork.hpp"
#include "../NativePrograms.hpp"
#include "A840Context.hpp"
#include <algorithm>
#include <atomic>
#include <thread>
#include <vector>
#include <CommonCrypto/CommonDigest.h>

using namespace xmetal::driver;
using namespace xmetal::driver::test;

@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

@interface xMetalComputePipelineState (Testing)
- (BOOL)pinPrograms:(BorrowedResources::Programs &)programs;
@end

namespace {
// Only validate ownership, a real compiler binary in a GPU read-only BO,
// and submit/notification ordering. Never execute a shader on the CPU.
struct Capture final : Channel {
    HostChannel host;
    std::vector<uint8_t> binary;
    bool drop = false;
    bool mixed = false;
    uint64_t starts[2]{};
    uint32_t words=0;
    uint64_t address(const void *p) const {
        for (const auto &entry:host.bos) if (entry.second.data==p) return entry.second.va;
        std::abort();
    }
    Capture(Events &events) : host(events) {}
    IOReturn map(uint32_t token, void **ptr, uint64_t *n) override { return host.map(token,ptr,n); }
    IOReturn unmap(uint32_t token,void *ptr) override { return host.unmap(token,ptr); }
    IOReturn close() override { return host.close(); }
    IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t len) override
    {
        if (method != NativeAdrenoMethodWaitFence) return host.call(method,in,n,out,len);
        NativeAdrenoAbiWaitFence w{};
        CHECK(n==sizeof(w) && in && !out && !len && host.busy);
        std::memcpy(&w,in,n);
        CHECK(w.fence==host.events.submissions && w.timeout_ns>0);
        if (mixed) {
            ++host.events.waits;
            if (drop) return kIOReturnTimeout;
            host.busy=false;
            return kIOReturnSuccess;
        }
        const auto &ib=host.ib;
        CHECK(!binary.empty() && ib.handle>=3 && ib.bytes==(sm8850gpu::context::prefixWords + 68)*4);
        const auto &prefix=sm8850gpu::context::prefix;
        CHECK(!std::memcmp(host.bo(ib.handle).data,prefix.data(),prefix.size()*4));
        auto &code=host.program(ib,0xa9b3);
        CHECK(code.permissions==1 && !code.mapped && !code.leased && code.bytes>=binary.size());
        CHECK(!std::memcmp(code.data,binary.data(),binary.size()));
        CHECK(host.bo(ib.handle-1).permissions==1 && host.bo(ib.handle).permissions==1);
        if (words) {
            const auto *cmd=static_cast<const uint32_t *>(host.bo(ib.handle).data);
            bool found=false;
            for (size_t i=sm8850gpu::context::prefixWords;i+2<ib.bytes/4;++i) {
                if ((cmd[i]&0xf7ffff7fu)!=(0x40000002u|(0xa9f8u<<8))) continue;
                const auto base=cmd[i+1]|uint64_t(cmd[i+2])<<32;
                const auto &table=host.bo(ib.handle-1);
                CHECK(!found && base==table.va && table.bytes>=128);
                const auto *d=static_cast<const uint32_t *>(table.data);
                for (unsigned j=0;j<2;++j,d+=16) {
                    CHECK((d[0]|uint64_t(d[1]&0x1ffffu)<<32)==starts[j]);
                    CHECK(d[2]==words);
                }
                found=true;
            }
            CHECK(found);
        }
        ++host.events.waits;
        if (drop) return kIOReturnTimeout;
        host.busy=false;
        return kIOReturnSuccess;
    }
};

xMetalDevice *open(Events &e, Capture **capture, bool mismatch=false)
{
    auto ch=std::make_unique<Capture>(e);
    if (mismatch) ch->host.device.ubwc_version^=1;
    *capture=ch.get();
    std::shared_ptr<Session> s;
    CHECK(!Session::open(std::move(ch),s));
    return [[xMetalDevice alloc] initWithSession:std::move(s)];
}

inline dispatch_data_t dispatchBytes(NSData *data)
{
    return dispatch_data_create(data.bytes,data.length,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
}

} // namespace
