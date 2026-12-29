// SPDX-License-Identifier: BSD-2-Clause-Patent
#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
#include <cstdio>
#include <cstdlib>

#if defined(XMETAL_APPLE_REFERENCE)
#define CHECK(x) do { if (!(x)) { std::fprintf(stderr,"%s:%d: %s\n",__FILE__,__LINE__,#x); std::abort(); } } while (0)
#else
#import "../xMetalLibrary.h"
#include "HostChannel.hpp"
#include "A840Context.hpp"
using namespace xmetal::driver;
using namespace xmetal::driver::test;

@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

namespace {
// Check a real submitted IB and its read-only resident program. No host
// shader execution or emulated device output.
struct Capture final : Channel {
    HostChannel host;
    bool compute = false;
    explicit Capture(Events &events) : host(events) {}
    IOReturn map(uint32_t token, void **p, uint64_t *n) override { return host.map(token,p,n); }
    IOReturn unmap(uint32_t token, void *p) override { return host.unmap(token,p); }
    IOReturn close() override { return host.close(); }
    IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t len) override
    {
        if (method != NativeAdrenoMethodWaitFence) return host.call(method,in,n,out,len);
        NativeAdrenoAbiWaitFence w{};
        CHECK(n==sizeof(w) && in && !out && !len && host.busy);
        std::memcpy(&w,in,n);
        CHECK(w.fence==host.events.submissions && w.timeout_ns>0 && host.batch.buffer_count==1);
        const auto &ib=host.ib;
        auto &cmd=host.bo(ib.handle);
        CHECK(ib.bytes && cmd.bytes>=ib.bytes && cmd.permissions==1);
        if (compute) {
            const auto &prefix=sm8850gpu::context::prefix;
            CHECK(ib.bytes>prefix.size()*4 && !std::memcmp(cmd.data,prefix.data(),prefix.size()*4));
            CHECK(host.program(ib,0xa9b3).permissions==1);
        }
        ++host.events.waits;
        host.busy=false;
        return kIOReturnSuccess;
    }
};

void reject(xMetalCommandQueue *queue, Events &events)
{
    auto cmd=[queue commandBuffer];
    const auto allocations=events.allocations, submissions=events.submissions;
    id wrong=[NSObject new], absent=nil;
    for (id obj : @[wrong, [MTLCommandBufferDescriptor new]]) {
        CHECK(![cmd blitCommandEncoderWithDescriptor:obj]);
        CHECK(![cmd computeCommandEncoderWithDescriptor:obj]);
    }
    CHECK(![cmd blitCommandEncoderWithDescriptor:absent]);
    CHECK(![cmd computeCommandEncoderWithDescriptor:absent]);
    CHECK(![cmd computeCommandEncoderWithDispatchType:static_cast<MTLDispatchType>(91)]);
    auto cp=[MTLComputePassDescriptor computePassDescriptor];
    auto bp=[MTLBlitPassDescriptor blitPassDescriptor];
    cp.dispatchType=MTLDispatchTypeConcurrent;
    CHECK(![cmd computeCommandEncoderWithDescriptor:cp]);
    cp.dispatchType=MTLDispatchTypeSerial;
    for (unsigned i=0;i<2;++i) {
        const auto start=i?MTLCounterDontSample:0, end=i?3:MTLCounterDontSample;
        bp.sampleBufferAttachments[0].startOfEncoderSampleIndex=start;
        bp.sampleBufferAttachments[0].endOfEncoderSampleIndex=end;
        cp.sampleBufferAttachments[0].startOfEncoderSampleIndex=start;
        cp.sampleBufferAttachments[0].endOfEncoderSampleIndex=end;
        CHECK(![cmd blitCommandEncoderWithDescriptor:bp]);
        CHECK(![cmd computeCommandEncoderWithDescriptor:cp]);
    }
    // Rejections leave the command available. A second live encoder is
    // still invalid and yields the same exception as the original path.
    bp.sampleBufferAttachments[0]=nil;
    cp.sampleBufferAttachments[0]=nil;
    auto encoder=[cmd blitCommandEncoderWithDescriptor:bp];
    CHECK(encoder);
    bool raised=false;
    @try { (void)[cmd computeCommandEncoderWithDescriptor:cp]; }
    @catch(NSException *) { raised=true; }
    CHECK(raised);
    [encoder endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(!cmd.error && !cmd.submittedFence && !events.submissions && events.submissions==submissions);
    raised=false;
    @try { (void)[cmd blitCommandEncoderWithDescriptor:bp]; }
    @catch(NSException *) { raised=true; }
    CHECK(raised && events.allocations==allocations);
}
}
#endif

int main(int argc, char **argv)
{
    if (argc!=2) return 2;
    @autoreleasepool {
#if defined(XMETAL_APPLE_REFERENCE)
        auto d=MTLCreateSystemDefaultDevice();
#else
        Events ev{};
        auto ch=std::make_unique<Capture>(ev);
        auto *capture=ch.get();
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(ch),session));
        auto d=[[xMetalDevice alloc] initWithSession:session];
#endif
        auto q=[d newCommandQueue];
        CHECK(q);
#if !defined(XMETAL_APPLE_REFERENCE)
        reject(q,ev);
#endif
        auto data=[NSData dataWithContentsOfFile:[NSString stringWithUTF8String:argv[1]]];
        CHECK(data.length);
        auto bytes=dispatch_data_create(data.bytes,data.length,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        NSError *error=nil;
        auto lib=[d newLibraryWithData:bytes error:&error];
        auto fn=[lib newFunctionWithName:@"increment"];
        auto state=[d newComputePipelineStateWithFunction:fn error:&error];
        CHECK(state && !error);
        auto src=[d newBufferWithLength:512 options:MTLResourceStorageModeShared];
        auto dst=[d newBufferWithLength:512 options:MTLResourceStorageModeShared];
        CHECK(src && dst);
        for (unsigned i=0;i<3;++i) @autoreleasepool {
            auto copy=[q commandBuffer];
            auto bp=[MTLBlitPassDescriptor blitPassDescriptor];
            auto blit=[copy blitCommandEncoderWithDescriptor:bp];
            CHECK(blit && blit.device==d);
            [blit fillBuffer:src range:NSMakeRange(0,512) value:i+1];
            [blit endEncoding];
#if !defined(XMETAL_APPLE_REFERENCE)
            capture->compute=false;
#endif
            [copy commit];
            [copy waitUntilCompleted];
            CHECK(copy.status==MTLCommandBufferStatusCompleted && !copy.error);

            auto cmd=[q commandBuffer];
            auto desc=[MTLComputePassDescriptor computePassDescriptor];
            CHECK(desc.dispatchType==MTLDispatchTypeSerial);
            auto encoder=!i ? [cmd computeCommandEncoderWithDescriptor:desc] :
                [cmd computeCommandEncoderWithDispatchType:i==1?MTLDispatchTypeSerial:MTLDispatchTypeConcurrent];
            CHECK(encoder && encoder.device==d);
            desc.dispatchType=MTLDispatchTypeConcurrent;
            CHECK(i==2 || encoder.dispatchType==MTLDispatchTypeSerial);
#if !defined(XMETAL_APPLE_REFERENCE)
            CHECK(encoder.dispatchType==MTLDispatchTypeSerial);
            capture->compute=true;
#endif
            [encoder setComputePipelineState:state];
            [encoder setBuffer:src offset:0 atIndex:0];
            [encoder setBuffer:dst offset:0 atIndex:1];
            [encoder dispatchThreadgroups:MTLSizeMake(2,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
            [encoder endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status==MTLCommandBufferStatusCompleted && !cmd.error);
#if defined(XMETAL_APPLE_REFERENCE)
            for (unsigned j=0;j<128;++j)
                CHECK(static_cast<const uint32_t *>(dst.contents)[j]==0x01010101u*(i+1)+7);
#else
            CHECK(ev.submissions==2*(i+1) && ev.waits==ev.submissions && cmd.submittedFence==ev.waits);
#endif
        }
#if defined(XMETAL_APPLE_REFERENCE)
        std::puts("PASS macOS Metal public blit and compute passes, 384 GPU values");
#else
        std::puts("PASS host pass validation, encoder state, six ordered native IBs");
#endif
    }
}
