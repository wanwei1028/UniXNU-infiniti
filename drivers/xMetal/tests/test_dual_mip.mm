// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalLibrary.h"
#import "../System/LibraryFiles.h"
#import "../RecordedWork.hpp"
#include "TimelineChannel.hpp"
#include "A840GeneralCompute.hpp"
#include <map>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
namespace cs=sm8850gpu::compute;
namespace air=xmetal::air;

@interface xMetalDevice (MipTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalComputePipelineState (MipTest)
- (const air::GeneralComputeLayout *)generalTemplate;
@end

namespace {
struct Trace {
    unsigned launches=0, copies=0;
    uint64_t uniformAddress=0, expected[2]{};
    cs::DualMipUniforms params{};
    std::map<unsigned,uint32_t> regs;
    void inspect(HostChannel &host,uint64_t address,unsigned words,unsigned depth=0) {
        CHECK(depth<3 && words && words<=0xfffff);
        auto *p=reinterpret_cast<const uint32_t *>(host.translate(address,words*4,1));
        for (unsigned i=0;i<words;) {
            auto header=p[i++],type=header>>28,n=header&(type==4 ? 127u : 16383u);
            CHECK((type==4 || type==7) && i+n<=words);
            if (type==4) {
                for(unsigned j=0;j<n;++j) regs[((header>>8)&0x3ffff)+j]=p[i+j];
            } else if (((header>>16)&127)==0x3f) {
                CHECK(n==3);
                inspect(host,p[i]|(uint64_t(p[i+1])<<32),p[i+2],depth+1);
            } else if (((header>>16)&127)==0x33) {
                CHECK(n==4 && p[i+1]==(params.baseSize[0]+31u)/32 &&
                      p[i+2]==(params.baseSize[1]+31u)/32 && p[i+3]==1);
                CHECK(regs.at(0xaa00)==3 && regs.at(0xa9b1)==11 && !regs.at(0xa9b6));
                CHECK(regs.at(0xa9d5)==p[i+1]*20 && regs.at(0xa9d7)==p[i+2]*20);
                uint64_t table=regs.at(0xa9f8)|(uint64_t(regs.at(0xa9f9))<<32);
                auto *d=reinterpret_cast<const uint32_t *>(host.translate(table,3*64,1));
                auto va=[&](unsigned j) {return d[16*j]|(uint64_t(d[16*j+1]&0x1ffffu)<<32);};
                CHECK(va(0)!=uniformAddress && va(0)>=table+3*64);
                CHECK(!std::memcmp(host.translate(va(0),sizeof(params),1),&params,sizeof(params)));
                CHECK(va(1)==expected[0] && va(2)==expected[1] && va(1)<va(2));
                CHECK(d[18]==(params.baseSize[0]|(uint32_t(params.baseSize[1])<<15)));
                CHECK(d[34]==(params.nextSize[0]|(uint32_t(params.nextSize[1])<<15)));
                ++launches;
            }
            i+=n;
        }
    }
};
}

int main(int argc,char **argv)
{
    CHECK(argc==2);
    @autoreleasepool {
        Trace trace;
        auto channel=std::make_unique<TimelineChannel>();
        channel->host.device.va_size=128u<<20;
        channel->host.params.max_bo_bytes=32u<<20;
        channel->inspect=[&](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
            auto *start=reinterpret_cast<const uint32_t *>(host.translate(ib.iova,4,1));
            if (*start==0x70758005) {
                host.replay(ib);
                ++trace.copies;
            } else {
                trace.inspect(host,ib.iova,ib.bytes/4);
            }
        };
        channel->allow(24);
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto device=[[xMetalDevice alloc] initWithSession:session];
        NSError *err=nil;
        auto lib=[device newLibraryWithFile:[NSString stringWithUTF8String:argv[1]] error:&err];
        CHECK(lib && !err);
        auto fn=[lib newFunctionWithName:@"variable_blur_copy_base_mip_compute"];
        auto pso=[device newComputePipelineStateWithFunction:fn error:&err];
        CHECK(pso && !err && pso.generalTemplate && pso.generalTemplate->dualMip);
        CHECK(pso.maxTotalThreadsPerThreadgroup==400 && pso.requiredThreadsPerThreadgroup.width==20 && pso.requiredThreadsPerThreadgroup.height==20 &&
              pso.staticThreadgroupMemoryLength==3200 &&
              [pso imageblockMemoryLengthForDimensions:MTLSizeMake(32,32,1)]==8192);
        auto queue=[device newCommandQueue];
        auto uniform=[device newBufferWithLength:64 options:0];
        auto producer=[device newBufferWithLength:sizeof(trace.params) options:0];
        CHECK(uniform && producer);
        trace.uniformAddress=uniform.gpuAddress+8;
        for (auto format:{MTLPixelFormatRGBA8Unorm,MTLPixelFormatBGRA8Unorm,MTLPixelFormatRGBA16Float}) {
            auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:132 height:76 mipmapped:YES];
            td.storageMode=MTLStorageModeShared;
            td.usage=MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite;
            auto dst=[device newTextureWithDescriptor:td];
            td.usage=MTLTextureUsageShaderRead;
            auto src=[device newTextureWithDescriptor:td];
            CHECK(src && dst && dst.mipmapLevelCount>=3);
            for (unsigned test=0;test<17;++test) @autoreleasepool {
                const bool valid=test<3 || test==16;
                const auto before=trace.launches;
                const unsigned level=test==1 ? 1 : 2;
                auto &u=trace.params;
                u={};
                u.level=level;
                u.edge=test%3;
                u.skipBase=test==2;
                for (unsigned i=0;i<2;++i) {
                    uint32_t size=i ? 76 : 132;
                    u.clamp[i+2]=int16_t(size-1);
                    u.baseSize[i]=uint16_t(size>>(level-1));
                    u.nextSize[i]=uint16_t(size>>level);
                    NSUInteger offset=0,pitch=0;
                    CHECK([dst mip:level-1+i offset:&offset pitch:&pitch]);
                    trace.expected[i]=dst.backing->gpuAddress()+offset;
                }
                auto groups=MTLSizeMake((u.baseSize[0]+31u)/32,(u.baseSize[1]+31u)/32,1);
                if (test==3) u.level=0;
                if (test==4) u.level=uint16_t(dst.mipmapLevelCount);
                if (test==5) u.clamp[2]=132;
                if (test==6) ++u.nextSize[0];
                if (test==7) ++groups.height;
                if (test==8) u.edge=3;
                if (test==9) u.skipBase=2;
                if (test==10) u.origin[0]=INT16_MAX;
                auto cmd=test==2 ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
                if (test==16) {
                    // A GPU-produced B0 must retire before the CPU snapshots it.
                    std::memset(uniform.contents,0,uniform.length);
                    std::memcpy(producer.contents,&u,sizeof(u));
                    auto blit=[cmd blitCommandEncoder];
                    [blit copyFromBuffer:producer sourceOffset:0 toBuffer:uniform destinationOffset:8 size:sizeof(u)];
                    [blit endEncoding];
                }
                auto enc=[cmd computeCommandEncoder];
                [enc setComputePipelineState:pso];
                if (test!=11) [enc setImageblockWidth:test==12 ? 20 : 32 height:32];
                if (test==1) {
                    auto copy=u;
                    [enc setBytes:&copy length:sizeof(copy) atIndex:0];
                    copy={};
                } else {
                    if (test!=16) std::memcpy(static_cast<uint8_t *>(uniform.contents)+8,&u,sizeof(u));
                    [enc setBuffer:uniform offset:test==13 ? 40 : 8 atIndex:0];
                }
                [enc setTexture:test==14 ? dst : src atIndex:0];
                [enc setTexture:dst atIndex:1];
                auto size=test==15 ? MTLSizeMake(32,32,1) : MTLSizeMake(20,20,1);
                [enc dispatchThreadgroups:groups threadsPerThreadgroup:size];
                [enc endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                if (valid && cmd.error) NSLog(@"dual mip test %u %@",test,cmd.error);
                CHECK((cmd.status==MTLCommandBufferStatusCompleted)==valid &&
                      bool(cmd.submittedFence)==valid && trace.launches==before+unsigned(valid));
            }
        }
        CHECK(trace.launches==12 && trace.copies==3);
        puts("PASS QuartzCore dual mip export, 12 PM4 dispatches, 3 GPU producers and 39 rejected dispatches");
    }
}
