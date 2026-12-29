// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "wave1/SlotDraw.hpp"
#import "../System/LibraryFiles.h"
#include "../NativeTransformed.hpp"
#include "TimelineChannel.hpp"

using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (SlotsTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalRenderPipelineState (SlotsTest)
- (const xmetal::air::Shader *)vertex;
- (const xmetal::air::Shader *)fragment;
@end

namespace {
struct Trace {
    unsigned targets=0, output=0, read=0, draws=0;
    bool lookup=false, coverage=false, mrt=false, face=false;
    unsigned integer=0;
    std::map<unsigned,uint32_t> reg;
    void inspect(HostChannel &h,uint64_t addr,unsigned count,unsigned depth=0)
    {
        CHECK(depth<3 && count && count<=0xfffff);
        auto p=reinterpret_cast<const uint32_t *>(h.translate(addr,count*4,1));
        for (unsigned i=0;i<count;) {
            const auto header=p[i++];
            const unsigned type=header>>28,n=header&(type==4?127:16383);
            CHECK((type==4 || type==7) && i+n<=count);
            if (type==4) {
                for (unsigned j=0;j<n;++j) reg[((header>>8)&0x3ffff)+j]=p[i+j];
            } else if (((header>>16)&127)==0x3f) {
                CHECK(n==3);
                inspect(h,p[i]|(uint64_t(p[i+1])<<32),p[i+2],depth+1);
            } else if (((header>>16)&127)==0x38) {
                const unsigned mask=lookup || mrt ? 15u : coverage ? 3u : 1u;
                auto format=[&](unsigned j) -> unsigned {
                    if (integer) return integer|0x200u;
                    if (mrt) return j==1 ? 69 : 98;
                    return lookup ? 98 : coverage || j!=output ? 69 : 74;
                };
                CHECK(reg.at(0xa98d)==targets && reg.at(0x880c)==targets);
                if (face) {
                    CHECK((reg.at(0xa9c8)&255)<XMETAL_IR3_NO_REG && reg.at(0xa9ae)==0x301);
                    CHECK((reg.at(0x8080)&0x400) && reg.at(0x880a)==4);
                    CHECK(reg.at(0x8209)==(draws%2?0x2014:0x2010));
                }
                CHECK(reg.at(0xa98b)==(mask<<(output*4)) && reg.at(0x880d)==reg.at(0xa98b));
                for (unsigned j=0;j<8;++j) {
                    CHECK((reg.at(0xa98e + j)!=XMETAL_IR3_NO_REG)==(j==output));
                    const auto channels=j==output ? mask : 0u;
                    CHECK(((reg.at(0x8820+j*8)>>7)&15)==channels);
                    CHECK(((reg.at(0xaa04+j)>>7)&15)==channels);
                    if (j<targets) CHECK(reg.at(0xa996+j)==format(j));
                }
                if (integer) {
                    CHECK((reg.at(0x8822)&255)==integer && reg.at(0xa9a7)==2);
                    const auto base=reg.at(0xa9e4)|(uint64_t(reg.at(0xa9e5))<<32);
                    const auto *t=reinterpret_cast<const uint32_t *>(h.translate(base,160,1));
                    CHECK((t[3]&255)==integer && (t[19]&255)==48 && t[33]==0x80000000 && t[37]==0x80000000);
                } else if (read!=UINT32_MAX) {
                    const bool tiled=(reg.at(0x8800)&0x3ff)!=0;
                    const auto base=reg.at(0xa9e4)|(uint64_t(reg.at(0xa9e5))<<32);
                    const unsigned count=mrt ? 5 : lookup ? 3 : 1;
                    CHECK(reg.at(0xa9a7)==count && reg.at(0x8230)==(tiled?0x18:8));
                    CHECK(reg.at(0xa9e0)==uint32_t(base)+64*count);
                    const auto *t=reinterpret_cast<const uint32_t *>(h.translate(base,80*count,1));
                    if (mrt) {
                        CHECK(t[2]==(16|(16<<15)) && std::equal(t,t+16,t+16));
                        CHECK(t[80]!=t[84] && !t[82] && t[86]==1);
                        t+=32;
                    }
                    if (lookup) {
                        CHECK(t[2]==(16|(16<<15)) && (t[17]>>17)==12 && t[18]==8192);
                        const auto *u=reinterpret_cast<const uint16_t *>(h.translate(t[16]|(uint64_t(t[17]&0x1ffff)<<32),16384,3));
                        CHECK(u[0x3400>>3]==0xb800 && !u[0]);
                        t+=32;
                    }
                    for (unsigned j=read;j<(mrt ? 3 : read+1);++j,t+=16) {
                        const auto target=0x8820+8*j;
                        const auto address=tiled ? reg.at(target+7) : reg.at(target+5)|(uint64_t(reg.at(target+6))<<32);
                        CHECK((t[0]|(uint64_t(t[1]&0x1ffff)<<32))==address && (t[3]&255)==format(j));
                    }
                }
                ++draws;
            }
            i+=n;
        }
    }
};

void renderBox(xMetalDevice *d,xMetalLibrary *lib,Trace &trace)
{
    const uint32_t key[]={4096,0,0,80};
    auto values=[MTLFunctionConstantValues new];
    [values setConstantValue:key type:MTLDataTypeUInt4 atIndex:0];
    trace.coverage=true;
    trace.lookup=false;
    trace.mrt=false;
    trace.face=false;
    trace.integer=0;
    trace.targets=1;
    trace.output=0;
    auto queue=[d newCommandQueue];
    for (bool read:{false,true}) {
        trace.read=read?0:UINT32_MAX;
        NSError *error=nil;
        auto v=[lib newFunctionWithName:read?@"accumulator_gradient_vertex":@"primitive__vertex"];
        auto f=[lib newFunctionWithName:read?@"accumulator_coverage_fragment":@"primitive_coverage_fragment"
                         constantValues:values error:&error];
        CHECK(v && f && !error);
        auto pd=[MTLRenderPipelineDescriptor new];
        pd.colorAttachments[1].pixelFormat=MTLPixelFormatRG16Float;
        auto state=[d newRenderPipelineStateWithDescriptor:pd vertexFunction:v fragmentFunction:f error:&error];
        if (error) NSLog(@"%@",error);
        CHECK(state && !error);
        const auto &fs=state.fragment->binary();
        CHECK(fs.output_count==1 && geometry::outputIndex(fs,1)==0 && fs.outputs[0].mask==3);
        CHECK(state.fragment->interpolated().framebufferMask==(read?2u:0u));
        pd.colorAttachments[1].pixelFormat=MTLPixelFormatInvalid;
        pd.colorAttachments[0].pixelFormat=MTLPixelFormatRG16Float;
        CHECK(![d newRenderPipelineStateWithDescriptor:pd vertexFunction:v fragmentFunction:f error:&error] && error);
        for (auto mode:{xMetalRenderModeSysmem,xMetalRenderModeGmem,xMetalRenderModeGmemCompressed})
        for (unsigned invalid=0;invalid<3;++invalid) @autoreleasepool {
            auto t=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float width:256 height:128 mipmapped:NO];
            t.usage=MTLTextureUsageRenderTarget;
            t.storageMode=mode==xMetalRenderModeGmemCompressed ? MTLStorageModePrivate : MTLStorageModeShared;
            t.allowGPUOptimizedContents=t.storageMode==MTLStorageModePrivate;
            __attribute__((objc_precise_lifetime)) xMetalTexture *target=[d newTextureWithDescriptor:t];
            auto p=[xMetalRenderPassDescriptor new];
            p.executionMode=mode;
            [p setColorTexture:target resolveTexture:nil loadAction:MTLLoadActionLoad storeAction:MTLStoreActionStore
                    clearColor:MTLClearColor{} atIndex:invalid==1?0:1];
            auto cmd=read ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
            auto enc=[cmd renderCommandEncoderWithDescriptor:p];
            CHECK(enc);
            p.secondaryColorTexture=nil;
            [enc setRenderPipelineState:state];
            alignas(16) uint8_t bytes[256]{};
            for (auto u:state.vertex->interpolated().buffers) [enc setVertexBytes:bytes length:u.bytes atIndex:u.index];
            for (auto u:state.fragment->interpolated().buffers)
                [enc setFragmentBytes:bytes length:u.bytes-unsigned(invalid==2) atIndex:u.index];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [enc endEncoding];
            trace.reg.clear();
            auto before=trace.draws;
            [cmd commit];
            [cmd waitUntilCompleted];
            if (invalid) CHECK(cmd.status==MTLCommandBufferStatusError && !cmd.submittedFence && before==trace.draws);
            else CHECK(cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence && before+1==trace.draws);
        }
    }
}
}

int main(int argc,char **argv)
{
    if (argc!=2 && argc!=3) return 2;
    @autoreleasepool {
        Trace trace;
        auto channel=std::make_unique<TimelineChannel>();
        channel->inspect=[&](HostChannel &h,const NativeAdrenoAbiSubmitBuffer &ib) { trace.inspect(h,ib.iova,ib.bytes/4); };
        channel->allow(16);
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto d=[[xMetalDevice alloc] initWithSession:std::move(session)];
        auto open=[&](const char *path) { return [d newLibraryWithFile:[NSString stringWithUTF8String:path] error:nil]; };
        auto lib=open(argv[1]);
        for (auto test:{slots::Sparse,slots::Full,slots::Lookup,slots::FetchMRT,slots::Face,
                       slots::UInt16,slots::UInt32}) @autoreleasepool {
            trace.reg.clear();
            trace.lookup=test==slots::Lookup;
            trace.mrt=test==slots::FetchMRT;
            trace.integer=test==slots::UInt16?70:test==slots::UInt32?104:0;
            trace.face=test==slots::Face;
            trace.coverage=trace.face || trace.integer;
            trace.targets=trace.mrt?3:trace.lookup || trace.coverage?1:test==slots::Full?8:2;
            trace.output=trace.mrt?0:trace.targets-1;
            trace.read=trace.face?UINT32_MAX:test==slots::Full?3:0;
            slots::Result result;
            const auto before=trace.draws;
            CHECK(slots::draw(d,lib,test,result) && trace.draws==before+(trace.face?2:1));
        }
        std::puts("PASS sparse 3->7, 8 MRT, R16 lookup, paired samplers + 3 coherent reads, opposite windings, RG16/32Uint");
        if (argc==3) {
            renderBox(d,open(argv[2]),trace);
            CHECK(trace.draws==14);
            std::puts("PASS RenderBox slot 1 RG16Float, 6 coverage draws, 14 invalid bindings");
        }
    }
}
