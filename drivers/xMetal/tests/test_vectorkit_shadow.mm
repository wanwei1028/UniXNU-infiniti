// SPDX-License-Identifier: BSD-2-Clause-Patent
// 24A446 VectorKit. Inspect actual A840 draw packets retired by the local
// HostChannel. No pixel emulation, no dependence on the Apple GPU.
#import "xMetalRender.h"
#import "System/LibraryFiles.h"
#include "TimelineChannel.hpp"
#include "IB2Oracle.hpp"
#include <unistd.h>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (ShadowTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

static xMetalFunction *specialize(xMetalLibrary *lib, NSString *name, NSUInteger enabled)
{
    auto fn=[lib newFunctionWithName:name];
    CHECK(fn);
    auto values=[MTLFunctionConstantValues new];
    for (NSString *k in fn.functionConstantsDictionary) {
        auto fc=fn.functionConstantsDictionary[k];
        CHECK(fc.type==MTLDataTypeBool);
        bool bit=fc.index==enabled;
        [values setConstantValue:&bit type:MTLDataTypeBool atIndex:fc.index];
    }
    NSError *err=nil;
    auto r=[lib newFunctionWithName:name constantValues:values error:&err];
    if (!r) NSLog(@"%@",err);
    CHECK(r && !err);
    return r;
}

struct Trace {
    unsigned draws=0, fetches=0;
    void inspect(HostChannel &h, uint64_t iova, unsigned words, unsigned depth=0) {
        CHECK(depth<4 && words && words<=0xfffff);
        const auto *p=reinterpret_cast<const uint32_t *>(h.translate(iova,words*4,1));
        CHECK(ib2_test::walk(p,words,[&](size_t,bool reg,unsigned op,const uint32_t *v,unsigned n) {
            // VFD_FETCH_BASE and following per-attribute registers.
            if (reg && op<0xa050 && op+n>0xa010) ++fetches;
            if (reg && op==0xa000) {
                CHECK(n>=1);
                if (v[0]) ++fetches;
            }
            if (!reg && op==0x3f) {
                CHECK(n==3);
                inspect(h,ib2_test::address(v),v[2],depth+1);
            }
            if (!reg && op==0x38) {
                CHECK(n==3 && v[0]==0x184 && v[1]==1 && v[2]==3 && fetches==0);
                ++draws;
            }
            return true;
        }));
    }
};
static void submit(xMetalDevice *d,xMetalRenderPipelineState *state, unsigned flag, bool shortInput) {
    const bool depthOnly=state.depthAttachmentPixelFormat!=MTLPixelFormatInvalid;
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:
        depthOnly ? MTLPixelFormatDepth32Float : MTLPixelFormatR32Float width:64 height:64 mipmapped:NO];
    td.storageMode=MTLStorageModePrivate;
    td.usage=MTLTextureUsageRenderTarget;
    auto pass=[xMetalRenderPassDescriptor new];
    pass.executionMode=xMetalRenderModeAutomatic;
    auto target=[d newTextureWithDescriptor:td];
    CHECK(target);
    if (depthOnly) {
        pass.depthTexture=target;
        pass.depthLoadAction=MTLLoadActionClear;
        pass.depthStoreAction=MTLStoreActionStore;
        pass.clearDepth=1;
    } else {
        pass.colorTexture=target;
        pass.loadAction=MTLLoadActionLoad;
        pass.storeAction=MTLStoreActionStore;
    }
    auto queue=[d newCommandQueue];
    auto cmd=[queue commandBuffer];
    auto enc=[cmd renderCommandEncoderWithDescriptor:pass];
    CHECK(queue && cmd && enc);
    [enc setRenderPipelineState:state];
    if (depthOnly) {
        auto ds=[MTLDepthStencilDescriptor new];
        ds.depthWriteEnabled=YES;
        ds.depthCompareFunction=MTLCompareFunctionAlways;
        auto depth=[d newDepthStencilStateWithDescriptor:ds];
        CHECK(depth);
        [enc setDepthStencilState:depth];
    }
    // No binding for descriptor slot 30. Only uniform inputs remain.
    if (flag!=5) {
        alignas(16) uint32_t c[64]={};
        if (flag==32) {
            // Tile::Clipping has a side length followed by one bit mask per row.
            c[0]=32;
            std::fill_n(c+1,32,UINT32_MAX);
        } else {
            c[0]=c[5]=c[10]=c[15]=c[16]=0x3f800000u;
        }
        const auto slot=flag==32 ? 17u : 13u;
        [enc setVertexBytes:&c length:(shortInput ? 2u : sizeof(c)) atIndex:slot];
        if (!depthOnly) [enc setFragmentBytes:&c length:sizeof(c) atIndex:slot];
    }
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
    [cmd commit];[cmd waitUntilCompleted];
    if (cmd.error && !shortInput) NSLog(@"%@",cmd.error);
    CHECK(cmd.status==(shortInput?MTLCommandBufferStatusError:MTLCommandBufferStatusCompleted));
    CHECK(bool(cmd.submittedFence)==!shortInput);
}
int main(int argc,char **argv)
{
    if (argc!=2) return 2;
    alarm(60);
    @autoreleasepool {
        Trace trace;
        auto channel=std::make_unique<TimelineChannel>();
        auto *wire=channel.get();
        wire->host.device.va_size=128u<<20;
        wire->host.params.max_bo_bytes=32u<<20;
        wire->allow(64);
        wire->inspect=[&](HostChannel &h,const NativeAdrenoAbiSubmitBuffer &ib){
            trace.inspect(h,ib.iova,ib.bytes/4);
        };
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto d=[[xMetalDevice alloc] initWithSession:session];
        NSError *err=nil;
        auto lib=[d newLibraryWithFile:@(argv[1]) error:&err];
        if(!lib) NSLog(@"%@",err);
        CHECK(lib);
        for (NSString *name in @[@"DaVinci::groundShadowMap_vertex",@"DaVinci::packed_groundShadowMap_vertex"]) {
            enum Layout { Declared, Extra, Empty, BadStride };
            // #38 keeps live attributes, so its empty descriptor must fail.
            for (unsigned flag:{5u,32u,37u,38u}) {
                auto vs=specialize(lib,name,flag);
                auto fs=flag!=38 ? specialize(lib,@"DaVinci::groundShadowMap_fragment",flag) : nil;
                CHECK(vs.vertexAttributes.count);
                for (auto mode:{Declared,Extra,Empty,BadStride}) @autoreleasepool {
                    auto pd=[xMetalRenderPipelineDescriptor new];
                    pd.vertexFunction=vs;
                    pd.fragmentFunction=fs;
                    if (fs) pd.colorPixelFormat=MTLPixelFormatR32Float;
                    else pd.depthAttachmentPixelFormat=MTLPixelFormatDepth32Float;
                    auto vd=[MTLVertexDescriptor new];
                    if (mode!=Empty) {
                        for (MTLVertexAttribute *a in vs.vertexAttributes) {
                            auto attr=vd.attributes[a.attributeIndex];
                            CHECK(a.attributeType>=MTLDataTypeFloat && a.attributeType<=MTLDataTypeFloat3);
                            attr.format=MTLVertexFormat(MTLVertexFormatFloat+a.attributeType-MTLDataTypeFloat);
                            attr.offset=a.attributeIndex*16;
                            attr.bufferIndex=30;
                        }
                        if (mode==Extra) {
                            vd.attributes[7].format=MTLVertexFormatFloat4;
                            vd.attributes[7].bufferIndex=30;
                        }
                        vd.layouts[30].stride=mode==BadStride ? 4096 : 48;
                    }
                    pd.vertexDescriptor=vd;
                    err=nil;
                    auto state=[d newRenderPipelineStateWithDescriptor:pd error:&err];
                    const bool valid=mode!=BadStride && !(mode==Empty && flag==38);
                    if (valid!=(state!=nil)) NSLog(@"%@ flag=%u layout=%u error=%@",name,flag,unsigned(mode),err);
                    CHECK((state!=nil)==valid && (err!=nil)==!valid);
                    if (mode==Declared && flag!=38) {
                        const auto before=trace.draws;
                        auto count=wire->snapshot().submissions;
                        if (flag!=5) {
                            submit(d,state,flag,true);
                            CHECK(trace.draws==before && wire->snapshot().submissions==count);
                        }
                        submit(d,state,flag,false);
                        CHECK(trace.draws==before+1 && wire->snapshot().submissions==count+1);
                        pd.fragmentFunction=nil;
                        pd.colorPixelFormat=MTLPixelFormatInvalid;
                        pd.depthAttachmentPixelFormat=MTLPixelFormatDepth32Float;
                        auto depth=[d newRenderPipelineStateWithDescriptor:pd error:&err];
                        CHECK(depth && !err);
                        submit(d,depth,flag,false);
                        CHECK(trace.draws==before+2 && wire->snapshot().submissions==count+2);
                    }
                }
            }
        }
        CHECK(trace.draws==12 && trace.fetches==0);
        puts("PASS HostChannel 6 R32Float and 6 depth draws, 0 attribute fetches, "
             "8 bad strides, 2 missing active layouts and 4 short uniforms rejected");
    }
}
