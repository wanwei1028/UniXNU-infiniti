// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalRender.h"
#import "../System/LibraryFiles.h"
#import "../RecordedWork.hpp"
#include "HostChannel.hpp"
#include "IB2Oracle.hpp"
#include "A840Context.hpp"

using namespace xmetal::driver;
using namespace xmetal::driver::test;

@interface xMetalDevice (IndexTests)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

namespace {
struct Inspect final : Channel {
    HostChannel host;
    uint64_t indices = 0;
    explicit Inspect(Events &ev) : host(ev) {
        host.device.va_size = 256u<<20;
        host.params.max_bo_bytes = 64u<<20;
    }
    IOReturn map(uint32_t t,void **a,uint64_t *n) override { return host.map(t,a,n); }
    IOReturn unmap(uint32_t t,void *a) override { return host.unmap(t,a); }
    IOReturn close() override { return host.close(); }
    IOReturn call(uint32_t method,const void *in,size_t n,void *out,size_t m) override {
        if (method!=NativeAdrenoMethodWaitFence) return host.call(method,in,n,out,m);
        CHECK(host.busy && host.batch.buffer_count==1);
        const auto &bo=host.bo(host.ib.handle);
        unsigned calls=0,tiles=0,streams=0,clears=0;
        uint64_t renderBody=0;
        uint32_t renderWords=0;
        const auto ibWords = host.ib.bytes/4;
        constexpr auto common = sm8850gpu::context::commonWords;
        CHECK(ibWords > common);
        CHECK(ib2_test::walk(static_cast<const uint32_t *>(bo.data) + common, ibWords - common,
              [&](size_t,bool reg,uint32_t key,const uint32_t *p,uint32_t count) {
            if (reg) return true;
            if (key==0x56 && count==9) {
                if (ib2_test::address(p+7)) ++streams;
                else ++clears;
            }
            tiles+=key==0x2e;
            if (key!=0x3f) return true;
            CHECK(count==3 && p[2]);
            const auto addr=ib2_test::address(p);
            CHECK(addr>=bo.va+host.ib.bytes && addr+4ull*p[2]<=bo.va+bo.bytes);
            const bool positionOnly=streams && !calls;
            if (!positionOnly) {
                if (!renderBody) { renderBody=addr; renderWords=p[2]; }
                CHECK(addr==renderBody && p[2]==renderWords);
            }
            unsigned draws=0,fragments=0,bindings=0;
            uint32_t base=0,instance=0,vertexBytes=0;
            uint64_t vertex=0;
            const auto *ib=static_cast<const uint32_t *>(bo.data)+(addr-bo.va)/4;
            CHECK(ib2_test::walk(ib,p[2],[&](size_t,bool reg,uint32_t op,const uint32_t *q,uint32_t words) {
                if (reg && op==0xa00e) { CHECK(words==2); base=q[0]; instance=q[1]; }
                if (reg && op>=0xa010 && op<0xa090) {
                    CHECK(words==4 && op==0xa010+4*bindings && q[3]==40);
                    if (!bindings) vertex=ib2_test::address(q);
                    CHECK(vertex && ib2_test::address(q)==vertex);
                    if (indices && draws<3) {
                        vertexBytes=draws ? 160 : 200;
                        CHECK(q[2]==vertexBytes);
                        float marker=0;
                        std::memcpy(&marker,host.translate(vertex,vertexBytes,1),sizeof(marker));
                        CHECK(marker==(draws ? 2.0f : 1.0f));
                    }
                    ++bindings;
                }
                if (reg && op==0xa982) {
                    // This pass never changes PSO. Each tile must establish
                    // its own fragment program before draw zero and reuse it.
                    CHECK(!positionOnly && !draws && !fragments && words==3 && !q[0]);
                    const auto fs=ib2_test::address(q+1);
                    bool found=false;
                    for (const auto &[_,program]:host.bos) if (program.va==fs) {
                        CHECK(!found && program.data && program.bytes>=4 && program.permissions==1 &&
                              !program.mapped && !program.leased);
                        found=true;
                    }
                    CHECK(found);
                    ++fragments;
                }
                if (reg || op!=0x38) return true;
                CHECK(fragments==unsigned(!positionOnly));
                CHECK(positionOnly ? bindings>=1 && bindings<=3 : bindings==3);
                bindings=0;
                if (!indices || draws==3) CHECK(words==3 && q[0]==0x186 && q[1]==1 && q[2]==4);
                else {
                    const bool wide=draws==1;
                    CHECK(words==7 && q[0]==(wide?0x906:0x504) && !q[3]);
                    CHECK(q[1]==(draws==2?3u:1u) && q[2]==(wide?4u:6u) && q[6]==q[2]);
                    CHECK(ib2_test::address(q+4)==indices+(wide?16:2));
                    CHECK(base==(draws==2?UINT32_MAX:0) && instance==(draws==2?9u:0u));
                    const unsigned width=wide?4:2;
                    const auto *src=host.translate(ib2_test::address(q+4),q[2]*width,3);
                    int64_t last=-1;
                    for (unsigned j=0;j<q[2];++j) {
                        uint32_t index=0;
                        std::memcpy(&index,src+j*width,width);
                        const int64_t id=int64_t(index)+int32_t(base);
                        CHECK(id>=0 && (id+1)*40<=vertexBytes);
                        last=std::max(last,id);
                    }
                    CHECK((last+1)*40==vertexBytes);
                }
                ++draws;
                return true;
            }));
            CHECK(draws==4);
            ++calls;
            return true;
        }));
#if XMETAL_VSC
        CHECK(streams==1 && clears==1 && tiles>=3 && calls==tiles+1);
#else
        CHECK(!streams && !clears && !tiles && calls>=3);
#endif
        std::printf("PASS panel32 2048x2304, indexed=%u, VSC=%u, IB2=%u\n",unsigned(indices!=0),streams,calls);
        host.busy=false;
        ++host.events.waits;
        return kIOReturnSuccess;
    }
};
void exercise(NSString *path,Events &events)
{
    auto ch=std::make_unique<Inspect>(events);
    auto &inspect=*ch;
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(ch),session));
    auto d=[[xMetalDevice alloc] initWithSession:session];
    auto lib=[d newLibraryWithFile:path error:nullptr];
    auto pd=[xMetalRenderPipelineDescriptor new];
    pd.vertexFunction=[lib newFunctionWithName:@"panel32"];
    pd.fragmentFunction=[lib newFunctionWithName:@"border32"];
    pd.colorPixelFormat=MTLPixelFormatRGBA8Unorm;
    pd.secondaryColorPixelFormat=MTLPixelFormatBGRA8Unorm;
    auto vd=[MTLVertexDescriptor vertexDescriptor];
    vd.attributes[0].format=vd.attributes[3].format=MTLVertexFormatFloat4;
    vd.attributes[1].format=MTLVertexFormatFloat2;
    vd.attributes[1].offset=16;
    vd.attributes[3].offset=24;
    vd.layouts[0].stride=40;
    pd.vertexDescriptor=vd;
    auto state=[d newRenderPipelineStateWithDescriptor:pd error:nullptr];
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pd.colorPixelFormat
                                 width:2048 height:2304 mipmapped:NO];
    td.storageMode=MTLStorageModeShared;
    td.usage=MTLTextureUsageShaderRead;
    auto src=[d newTextureWithDescriptor:td];
    td.usage=MTLTextureUsageRenderTarget;
    auto pass=[xMetalRenderPassDescriptor new];
    pass.colorTexture=[d newTextureWithDescriptor:td];
    td.pixelFormat=pd.secondaryColorPixelFormat;
    pass.secondaryColorTexture=[d newTextureWithDescriptor:td];
    pass.executionMode=xMetalRenderModeGmem;
    pass.loadAction=pass.secondaryLoadAction=MTLLoadActionLoad;
    pass.storeAction=pass.secondaryStoreAction=MTLStoreActionStore;
    auto sampler=[d newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
    auto queue=[d newCommandQueue];
    CHECK(state && queue && sampler && src && pass.colorTexture && pass.secondaryColorTexture);
    for (unsigned i=0; i<10; ++i) @autoreleasepool {
        auto cmd=i==2 || i==3 ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
        auto enc=[cmd renderCommandEncoderWithDescriptor:pass];
        alignas(16) float data[50]{};
        [enc setRenderPipelineState:state];
        alignas(16) float vertices[50]{1.0f};
        [enc setVertexBytes:vertices length:sizeof(vertices) atIndex:0];
        [enc setVertexBytes:data length:64 atIndex:2];
        [enc setVertexBytes:data length:16 atIndex:3];
        [enc setFragmentTexture:src atIndex:3];
        [enc setFragmentSamplerState:sampler atIndex:0];
        [enc setFragmentBytes:data length:32 atIndex:1];
        __attribute__((objc_precise_lifetime)) xMetalBuffer *buffer=nil;
        inspect.indices=0;
        if (i) @autoreleasepool {
            uint16_t data[]{0,1,2,3,3,2,4,0,0,0,1,0,2,0,3,0};
            buffer=[d newBufferWithBytes:data length:sizeof(data) options:MTLResourceStorageModeShared];
            inspect.indices=buffer.backing->gpuAddress();
            [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:6 indexType:MTLIndexTypeUInt16
                           indexBuffer:buffer indexBufferOffset:i==4?3:2];
            vertices[0]=2.0f;
            [enc setVertexBytes:vertices length:160 atIndex:0];
            [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangleStrip indexCount:4
                             indexType:i==5?MTLIndexType(7):MTLIndexTypeUInt32 indexBuffer:buffer
                     indexBufferOffset:i==6?20:i==7?NSUIntegerMax-3:16 instanceCount:1];
            [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:6 indexType:MTLIndexTypeUInt16
                           indexBuffer:buffer indexBufferOffset:2 instanceCount:3
                            baseVertex:i==8?NSIntegerMax:-1 baseInstance:i==9?UINT32_MAX:9];
            if (i!=2) buffer=nil;
        }
        for (unsigned j=i?3:0; j<4; ++j)
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [enc endEncoding];
        auto before=events.submissions;
        [cmd commit];
        [cmd waitUntilCompleted];
        const bool ok=i<3;
        CHECK(cmd.status==(ok?MTLCommandBufferStatusCompleted:MTLCommandBufferStatusError));
        CHECK(bool(cmd.submittedFence)==ok && events.submissions==before+ok);
#if XMETAL_VSC
        if (ok) CHECK(session->binnedFence()==cmd.submittedFence);
#endif
    }
}
}
int main(int argc,char **argv)
{
    CHECK(argc==2);
    Events ev;
    @autoreleasepool { exercise([NSString stringWithUTF8String:argv[1]],ev); }
    CHECK(ev.waitForClose());
    CHECK(ev.waits==3 && ev.allocations==ev.frees && ev.closes==1);
    std::puts("PASS indexed lifetimes, 7 invalid submissions, all BOs retired");
}
