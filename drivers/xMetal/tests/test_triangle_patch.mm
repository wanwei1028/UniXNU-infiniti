// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalRender.h"
#import "../System/LibraryFiles.h"
#include "TimelineChannel.hpp"
#include "IB2Oracle.hpp"

using namespace xmetal::driver;
using namespace xmetal::driver::test;

@interface xMetalDevice (PatchTests)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

@protocol TestPatchSubmission
- (BOOL)commitAndWaitUntilSubmitted;
@end

int main(int argc, char **argv)
{
    CHECK(argc==2);
    @autoreleasepool {
        auto channel=std::make_unique<TimelineChannel>();
        auto *wire=channel.get();
        wire->allow(1);
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto d=[[xMetalDevice alloc] initWithSession:session];
        auto dir=[NSString stringWithUTF8String:argv[1]];
        auto lib=[d newLibraryWithFile:[dir stringByAppendingPathComponent:@"vertex-records.metallib"] error:nullptr];
        auto matrix=[d newLibraryWithFile:[dir stringByAppendingPathComponent:@"matrix.metallib"] error:nullptr];
        auto fn=[matrix newFunctionWithName:@"increment"];
        auto compute=[d newComputePipelineStateWithFunction:fn error:nullptr];
        auto pd=[xMetalRenderPipelineDescriptor new];
        pd.vertexFunction=[lib newFunctionWithName:@"triangleRecord"];
        pd.fragmentFunction=[lib newFunctionWithName:@"recordColor"];
        pd.colorPixelFormat=MTLPixelFormatRGBA8Unorm;
        auto vd=[MTLVertexDescriptor vertexDescriptor];
        vd.attributes[2].format=MTLVertexFormatFloat3;
        vd.layouts[0].stepFunction=MTLVertexStepFunctionPerPatchControlPoint;
        vd.layouts[0].stride=12;
        pd.vertexDescriptor=vd;
        auto state=[d newRenderPipelineStateWithDescriptor:pd error:nullptr];
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pd.colorPixelFormat
                                     width:64 height:64 mipmapped:NO];
        td.storageMode=MTLStorageModeShared;
        td.usage=MTLTextureUsageRenderTarget;
        auto pass=[xMetalRenderPassDescriptor new];
        pass.colorTexture=[d newTextureWithDescriptor:td];
        pass.executionMode=xMetalRenderModeSysmem;
        pass.loadAction=MTLLoadActionLoad;
        pass.storeAction=MTLStoreActionStore;
        auto queue=[d newCommandQueue];
        auto vertices=[d newBufferWithLength:108 options:0];
        auto src=[d newBufferWithLength:256 options:0], factors=[d newBufferWithLength:256 options:0];
        CHECK(compute && state && queue && pass.colorTexture && src && factors && vertices);
        unsigned dispatches=0, draws=0;
        const auto from=src.gpuAddress,to=factors.gpuAddress;
        wire->inspect=[&](HostChannel &h,const NativeAdrenoAbiSubmitBuffer &ib) {
            const auto *p=reinterpret_cast<const uint32_t *>(h.translate(ib.iova,ib.bytes,1));
            uint64_t table=0;
            unsigned fetches=0;
            bool instance=false;
            CHECK(ib2_test::walk(p,ib.bytes/4,[&](size_t,bool reg,unsigned op,const uint32_t *v,unsigned n) {
                if (reg && op==0xa9f8 && n==2) table=ib2_test::address(v);
                if (reg && op==0xa00e && n==2) instance=!v[0] && v[1]==1;
                if (reg && op>=0xa010 && op<=0xa018 && n==4 && v[3]==36) ++fetches;
                if (!reg && op==0x33) {
                    // Inject the producer's result at fence retirement. The
                    // draw must see this value instead of stale CPU contents.
                    auto *desc=reinterpret_cast<const uint32_t *>(h.translate(table,128,1));
                    auto address=[&](unsigned i){return desc[i] | (uint64_t(desc[i+1]&0x1ffffu)<<32);};
                    CHECK(address(0)==from && address(16)==to);
                    auto *out=reinterpret_cast<uint32_t *>(h.translate(to,256,3));
                    auto *in=reinterpret_cast<const uint32_t *>(h.translate(from,256,3));
                    for (unsigned i=0;i<64;++i) out[i]=in[i]+7;
                    ++dispatches;
                }
                if (!reg && op==0x38) {
                    CHECK(instance && fetches==3 && n==3 && v[0]==0x184 && v[1]==2 && v[2]==3);
                    ++draws;
                }
                return true;
            }));
        };
        for (unsigned mode=0;mode<4;++mode) @autoreleasepool {
            const bool producer=mode>=2, valid=!(mode&1);
            constexpr uint32_t unit=0x3c003c00u;
            auto *input=static_cast<uint32_t *>(src.contents);
            auto *before=static_cast<uint32_t *>(factors.contents);
            input[4]=unit-7;
            input[5]=(valid ? unit : 0x40003c00u)-7;
            before[4]=before[5]=valid!=producer ? unit : 0;
            auto cmd=[queue commandBuffer];
            if (producer) {
                auto enc=[cmd computeCommandEncoder];
                [enc setComputePipelineState:compute];
                [enc setBuffer:src offset:0 atIndex:0];
                [enc setBuffer:factors offset:0 atIndex:1];
                [enc dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
                [enc endEncoding];
            }
            auto e=[cmd renderCommandEncoderWithDescriptor:pass];
            [e setRenderPipelineState:state];
            [e setVertexBuffer:vertices offset:0 atIndex:0];
            id<MTLRenderCommandEncoder> patches=(id)e;
            [patches setTessellationFactorBuffer:(id)factors offset:16 instanceStride:0];
            [patches drawPatches:3 patchStart:1 patchCount:2 patchIndexBuffer:nil patchIndexBufferOffset:0
                   instanceCount:1 baseInstance:0];
            [e endEncoding];
            const auto submitted=wire->snapshot().submissions;
            __block unsigned callbacks=0;
            auto next=[queue commandBuffer];
            if (producer) {
                [cmd addCompletedHandler:^(xMetalCommandBuffer *) { CHECK(callbacks++==0); }];
                [next addCompletedHandler:^(xMetalCommandBuffer *) { CHECK(callbacks++==1); }];
            }
            [cmd commit];
            if (producer) {
                wire->await(submitted+1,submitted+1);
                // The worker has published the producer's fence, but cannot encode
                // the draw until the CPU reads the generated factors at retirement.
                CHECK([(id<TestPatchSubmission>)next commitAndWaitUntilSubmitted]);
                CHECK(next.status==MTLCommandBufferStatusCommitted);
                wire->allow(valid ? 2 : 1);
                [next waitUntilCompleted];
                CHECK(!next.error && callbacks==2);
            }
            [cmd waitUntilCompleted];
            CHECK(cmd.status==(valid ? MTLCommandBufferStatusCompleted : MTLCommandBufferStatusError));
            CHECK(wire->snapshot().submissions==submitted+unsigned(producer)+unsigned(valid));
        }
        CHECK(draws==2 && dispatches==2);
        std::puts("PASS unit triangle patches, direct and compute-produced factors, two invalid draws rejected");
    }
}
