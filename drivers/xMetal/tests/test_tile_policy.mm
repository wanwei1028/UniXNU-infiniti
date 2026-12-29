// SPDX-License-Identifier: BSD-2-Clause-Patent
// Decode actual A840 commands. Only the two CP counter values are synthetic.
#import "../xMetalRender.h"
#import "../System/LibraryFiles.h"
#import "../RecordedWork.hpp"
#include "HostChannel.hpp"
#include "IB2Oracle.hpp"

using namespace xmetal::driver;
using namespace xmetal::driver::test;

@interface xMetalDevice (TilePolicyTests)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

namespace {
struct Inspect final : Channel {
    HostChannel host;
    unsigned q=0,draws=0;
    bool gmem=false,binned=false,stamped=false,skip=false;
    explicit Inspect(Events &events) : host(events) {
        host.device.va_size = 256u<<20;
        host.params.max_bo_bytes = 64u<<20;
    }
    IOReturn map(uint32_t t,void **a,uint64_t *n) override { return host.map(t,a,n); }
    IOReturn unmap(uint32_t t,void *a) override { return host.unmap(t,a); }
    IOReturn close() override { return host.close(); }
    IOReturn call(uint32_t method,const void *in,size_t n,void *out,size_t m) override {
        if (method!=NativeAdrenoMethodWaitFence) return host.call(method,in,n,out,m);
        CHECK(host.busy && host.batch.buffer_count==1);
        auto &bo=host.bo(host.ib.handle);
        auto *root=static_cast<const uint32_t *>(bo.data);
        const auto words=host.ib.bytes/4;
        CHECK(host.ib.iova==bo.va && host.ib.bytes<=bo.bytes && words>16);
        unsigned calls=0,streams=0,bins=0,stamps=0;
        uint64_t address=0;
        CHECK(ib2_test::walk(root,words,[&](size_t pos,bool reg,uint32_t op,const uint32_t *p,uint32_t count){
            if (reg) return true;
            if (op==0x3e && count==3 && (p[0]&0x3ffff)==0x08e7) {
                CHECK(p[0]==(0x08e7u|(2u<<18)|(1u<<30)));
                CHECK(pos==(stamps ? words-5 : 3));
                if (!stamps) address=ib2_test::address(p+1);
                else CHECK(ib2_test::address(p+1)==address+8);
                CHECK(++stamps<=2);
            }
            streams += op == 0x56 && count == 9 && ib2_test::address(p + 7) != 0;
            bins+=op==0x2e;
            if (op!=0x3f) return true;
            CHECK(count==3 && p[2]);
            const auto child=ib2_test::address(p);
            CHECK(child>=bo.va+host.ib.bytes && child+4ull*p[2]<=bo.va+bo.bytes);
            unsigned emitted=0;
            CHECK(ib2_test::walk(root+(child-bo.va)/4,p[2],
                [&](size_t,bool r,uint32_t k,const uint32_t *,uint32_t){
                    emitted+=!r && k==0x38;
                    return true;
                }));
            CHECK(emitted==draws);
            ++calls;
            return true;
        }));
        CHECK(calls && streams<=1 && (streams ? bins>=3 && calls==bins+1 : !bins));
        gmem=calls>1;
        binned=streams;
        stamped=stamps==2;
        CHECK(!stamps || stamped);
        if (stamped) {
            CHECK(address && !(address&7));
            auto *pair=reinterpret_cast<uint64_t *>(host.translate(address,16,3));
            CHECK(!pair[0] && !pair[1]);
            const unsigned ticks=q ? (gmem ? 1500+1000*(q>384) : 1000+2000*(q>384))
                                   : (binned ? 2000 : 1000+2000*(draws>6));
            if (!skip) {
                pair[0]=UINT64_C(0x1234ffffff00);
                pair[1]=pair[0]+ticks;
            }
        }
        host.busy=false;
        ++host.events.waits;
        return kIOReturnSuccess;
    }
};

void exercise(NSString *path,Events &events) {
    auto ch=std::make_unique<Inspect>(events);
    auto &inspect=*ch;
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(ch),session));
    auto device=[[xMetalDevice alloc] initWithSession:session];
    auto queue=[device newCommandQueue];
    auto lib=[device newLibraryWithFile:path error:nullptr];
    auto desc=[xMetalRenderPipelineDescriptor new];
    desc.vertexFunction=[lib newFunctionWithName:@"panel"];
    desc.fragmentFunction=[lib newFunctionWithName:@"disabled"];
    desc.colorPixelFormat=MTLPixelFormatRGBA8Unorm;
    auto vd=[MTLVertexDescriptor vertexDescriptor];
    vd.attributes[0].format=vd.attributes[1].format=MTLVertexFormatFloat4;
    vd.attributes[1].offset=16;
    vd.layouts[0].stride=32;
    desc.vertexDescriptor=vd;
    auto state=[device newRenderPipelineStateWithDescriptor:desc error:nullptr];
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:desc.colorPixelFormat
                                width:3072 height:4096 mipmapped:NO];
    td.storageMode=MTLStorageModeShared;
    td.allowGPUOptimizedContents=NO;
    td.usage=MTLTextureUsageRenderTarget;
    auto p=[xMetalRenderPassDescriptor new];
    p.colorTexture=[device newTextureWithDescriptor:td];
    p.loadAction=MTLLoadActionLoad;
    p.storeAction=MTLStoreActionStore;
    CHECK(state && p.colorTexture && queue);
    const auto submit=[&](unsigned q,unsigned draws){
        @autoreleasepool {
            inspect.q=q;
            inspect.draws=draws;
            p.executionMode=q ? xMetalRenderModeAutomatic : xMetalRenderModeGmem;
            p.estimatedFragments=0;
            auto cmd=[queue commandBuffer];
            auto enc=[cmd renderCommandEncoderWithDescriptor:p];
            CHECK(enc);
            [enc setRenderPipelineState:state];
            if (q) [enc setScissorRect:MTLScissorRect{0,0,td.width,td.height*q/(256*draws)}];
            float vertices[4][8]={{-1,-1,0,1,1,0,0,1},{1,-1,0,1,0,1,0,1},
                                  {-1,1,0,1,0,0,1,1},{1,1,0,1,1,1,1,1}};
            float matrix[16]{},bias=0.25f;
            matrix[0]=matrix[5]=matrix[10]=matrix[15]=1;
            [enc setVertexBytes:vertices length:sizeof(vertices) atIndex:0];
            [enc setVertexBytes:matrix length:sizeof(matrix) atIndex:2];
            [enc setFragmentBytes:&bias length:sizeof(bias) atIndex:19];
            for (unsigned j=0;j<draws;++j)
                [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [enc endEncoding];
            const auto before=events.waits;
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status==MTLCommandBufferStatusCompleted && events.waits==before+1);
            CHECK((session->binnedFence()==cmd.submittedFence)==inspect.binned);
        }
    };
    using Source=NativePassTiming::Source;
    // A missing write must not complete a trial. Six real pairs are still needed.
    inspect.skip=true;
    submit(128,4);
    CHECK(inspect.stamped);
    inspect.skip=false;
    for (unsigned q:{128,640,256,512}) {
        const bool learn=q==128 || q==640;
        for (unsigned i=0;i<(learn ? 6u : 1u);++i) {
            submit(q,4);
            const auto d=session->lastTileDecision();
            CHECK(d.coverage==q && d.draws==4 && d.gridX*d.gridY>=3 && d.tilePixels);
            CHECK(d.gmemBytes==session->info().gmem_bytes && d.gmemBytes);
            CHECK(d.measure && inspect.stamped && inspect.gmem==d.gmem && !inspect.binned);
            if (!learn) {
                CHECK(d.threshold.low==128 && d.threshold.high==640 && d.threshold.cutoff==384);
                CHECK(d.source==Source::Interpolated && d.gmem==(q>384));
            }
        }
    }
    const auto tile=session->lastTileDecision();
    for (unsigned draws:{2,10,4,8}) {
        const bool learn=draws==2 || draws==10;
        for (unsigned i=0;i<(learn ? 6u : 1u);++i) {
            submit(0,draws);
            const auto d=session->lastVisibilityDecision();
            CHECK(d.draws==draws && d.gridX*d.gridY>=3);
            CHECK(d.measure && inspect.stamped && inspect.gmem && inspect.binned==d.binned);
            if (!learn) {
                CHECK(d.threshold.low==2 && d.threshold.high==10 && d.threshold.cutoff==6);
                CHECK(d.source==Source::Interpolated && d.binned==(draws>6));
            }
        }
    }
    CHECK(session->lastTileDecision().coverage==tile.coverage);
    std::printf("PASS %u submissions, real PM4, synthetic ticks, GMEM %u bytes, %ux%u tiles, "
                "coverage cutoff %u/256, VSC cutoff %u draws\n",events.submissions,tile.gmemBytes,
                tile.gridX,tile.gridY,tile.threshold.cutoff,session->lastVisibilityDecision().threshold.cutoff);
}
}

int main(int argc,char **argv) {
    CHECK(argc==2 && !setenv("XMETAL_GPU_AUTOTUNE","1",1));
    Events ev;
    @autoreleasepool { exercise([NSString stringWithUTF8String:argv[1]],ev); }
    CHECK(ev.waitForClose() && ev.waits==29 && ev.submissions==ev.waits && !ev.abandoned);
}
