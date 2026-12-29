// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalRender.h"
#import "../System/LibraryFiles.h"
#import "../RecordedWork.hpp"
#include "TimelineChannel.hpp"
#include "IB2Oracle.hpp"

using namespace xmetal::driver;
using namespace xmetal::driver::test;

@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

// Synthetic BGRA / 420v profiles. Boot179 recorded the assignment count only.
static MTLFunctionConstantValues *profile(xMetalFunction *fn,unsigned src,unsigned dst,
                                          unsigned srcFourCC=0x42475241,unsigned src1=UINT32_MAX)
{
    MTLDataType types[243]{};
    for (MTLFunctionConstant *c in fn.functionConstantsDictionary.allValues) {
        CHECK(c.index<243 && c.index!=1 && !types[c.index]);
        CHECK(c.type==MTLDataTypeInt || c.type==MTLDataTypeUInt ||
              c.type==MTLDataTypeFloat || c.type==MTLDataTypeBool);
        types[c.index]=c.type;
    }
    auto values=[MTLFunctionConstantValues new];
    for (unsigned i=0;i<243;++i) {
        if (i==1) continue;
        uint32_t v=i>=3 && i<=59 ? UINT32_MAX : 0;
        switch (i) {
        case 0: v=srcFourCC; break;
        case 2: v=0x42475241; break;
        case 7: v=src; break;
        case 8: v=src1; break;
        case 42: v=dst; break;
        case 61: case 63: case 64: case 65: case 69: case 241: case 242: v=1; break;
        case 72: v=2; break;
        }
        [values setConstantValue:&v type:(types[i] ? types[i] : MTLDataTypeInt) atIndex:i];
    }
    return values;
}

int main(int argc,char **argv)
{
    CHECK(argc==2);
    unsigned launches=0;
    uint64_t source=0,ySource=0,uvSource=0,destination=0;
    bool expect420v=false;
    Events closed;
    @autoreleasepool {
        auto ch=std::make_unique<TimelineChannel>();
        auto *wire=ch.get();
        closed=wire->snapshot();
        ch->allow(6);
        ch->inspect=[&](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
            host.program(ib,0xa9b3);
            std::map<unsigned,uint32_t> regs;
            auto texture=[&](unsigned reg,unsigned slot,uint64_t va,unsigned w,unsigned h,
                             unsigned fmt,size_t bytes) {
                const auto table=regs.at(reg)|(uint64_t(regs.at(reg+1))<<32);
                auto d=reinterpret_cast<const uint32_t *>(host.translate(table+64*slot,64,1));
                CHECK((d[0]|(uint64_t(d[1]&0x1ffff)<<32))==va && d[2]==(w|(h<<15)));
                CHECK((!fmt || (d[3]&255)==fmt) && host.translate(va,bytes,3));
            };
            auto p=reinterpret_cast<const uint32_t *>(host.translate(ib.iova,ib.bytes,1));
            CHECK(ib2_test::walk(p,ib.bytes/4,[&](size_t,bool reg,unsigned key,const uint32_t *v,unsigned n) {
                if (reg) {
                    for (unsigned i=0;i<n;++i) regs[key+i]=v[i];
                } else if (key==0x33) {
                    CHECK(n==4 && v[1]==1 && v[2]==1 && v[3]==1);
                    CHECK(regs.at(0xa9ba)==(expect420v ? 2u : 1u) && regs.at(0xaa00)==5);
                    if (expect420v) {
                        texture(0xa9e6,0,ySource,8,8,0,8*8);
                        texture(0xa9e6,1,uvSource,4,4,0,4*8);
                    } else {
                        texture(0xa9e6,0,source,8,8,0x30,8*32);
                    }
                    texture(0xa9f8,4,destination,8,8,0x30,8*32);
                    ++launches;
                }
                return true;
            }));
        };
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(ch),session));
        auto device=[[xMetalDevice alloc] initWithSession:session];
        NSError *error=nil;
        auto lib=[device newLibraryWithFile:@(argv[1]) error:&error];
        CHECK(lib && !error);
        auto queue=[device newCommandQueue];
        auto sampler=[device newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                width:8 height:8 mipmapped:NO];
        td.storageMode=MTLStorageModeShared;
        td.usage=MTLTextureUsageShaderRead;
        auto input=[device newTextureWithDescriptor:td];
        td.usage=MTLTextureUsageShaderWrite;
        auto output=[device newTextureWithDescriptor:td];
        auto yd=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                width:8 height:8 mipmapped:NO];
        yd.storageMode=MTLStorageModeShared;
        yd.usage=MTLTextureUsageShaderRead;
        auto yInput=[device newTextureWithDescriptor:yd];
        auto uvd=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG8Unorm
                                 width:4 height:4 mipmapped:NO];
        uvd.storageMode=MTLStorageModeShared;
        uvd.usage=MTLTextureUsageShaderRead;
        auto uvInput=[device newTextureWithDescriptor:uvd];
        CHECK(queue && sampler && input && output && yInput && uvInput);
        source=input.backing->gpuAddress();
        ySource=yInput.backing->gpuAddress();
        uvSource=uvInput.backing->gpuAddress();
        destination=output.backing->gpuAddress();
        CHECK(source && ySource && uvSource && destination && source!=destination);
        for (NSString *name in @[@"VTMTSComputeFunction",@"VTMTSComputeFunction1x1"]) {
            const bool reduce=[name hasSuffix:@"1x1"];
            auto fn=[lib newFunctionWithName:name];
            CHECK(fn && fn.functionConstantsDictionary.count==(reduce ? 193u : 204u));
            for (auto bad : {[MTLFunctionConstantValues new],profile(fn,1,1),profile(fn,128,0)}) {
                NSError *failure=nil;
                CHECK(![lib newFunctionWithName:name constantValues:bad error:&failure] && failure);
            }
            for (unsigned src : {0u,7u}) @autoreleasepool {
                expect420v=false;
                const unsigned dst=src ? 3 : 1;
                auto kernel=[lib newFunctionWithName:name constantValues:profile(fn,src,dst) error:&error];
                CHECK(kernel && !error && !kernel.functionConstantsDictionary.count);
                auto pd=[MTLComputePipelineDescriptor new];
                pd.computeFunction=(id)kernel;
                MTLComputePipelineReflection *reflection=nil;
                auto pso=[device newComputePipelineStateWithDescriptor:pd options:MTLPipelineOptionBindingInfo
                              reflection:&reflection error:&error];
                CHECK(pso && !error && reflection.bindings.count==(reduce ? 9u : 8u));
                unsigned mask=0;
                for (id<MTLBinding> b in reflection.bindings) if (b.used && b.type==MTLBindingTypeTexture) {
                    if ([b.name isEqual:@"src0HalfTexIndv0"] && b.index==src) mask|=1;
                    else if ([b.name isEqual:@"dstHalfTexIndv0"] && b.index==dst) mask|=2;
                    else CHECK(false);
                }
                CHECK(mask==3);
                auto cmd=[queue commandBuffer];
                auto e=[cmd computeCommandEncoder];
                [e setComputePipelineState:pso];
                [e setTexture:input atIndex:src];
                [e setTexture:output atIndex:dst];
                [e setSamplerState:sampler atIndex:0];
                if (expect420v) [e setSamplerState:sampler atIndex:1];
                const unsigned sizes[]={1000,16,16,212};
                uint32_t data[250]{};
                for (unsigned i=0;i<4;++i) [e setBytes:data length:sizes[i] atIndex:i];
                if (reduce) [e setThreadgroupMemoryLength:1024 atIndex:0];
                [e dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
                [e endEncoding];
                const auto before=launches;
                [cmd commit];
                [cmd waitUntilCompleted];
                if (cmd.error) NSLog(@"%@ %@",name,cmd.error);
                CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence);
                CHECK(launches==before+1 && wire->snapshot().waits==launches);
            }
            @autoreleasepool {
                expect420v=true;
                auto kernel=[lib newFunctionWithName:name constantValues:profile(fn,0,2,0x34323076,1) error:&error];
                CHECK(kernel && !error && !kernel.functionConstantsDictionary.count);
                auto pd=[MTLComputePipelineDescriptor new];
                pd.computeFunction=(id)kernel;
                MTLComputePipelineReflection *reflection=nil;
                auto pso=[device newComputePipelineStateWithDescriptor:pd options:MTLPipelineOptionBindingInfo
                              reflection:&reflection error:&error];
                CHECK(pso && !error && reflection.bindings.count==(reduce ? 10u : 9u));
                unsigned mask=0;
                for (id<MTLBinding> b in reflection.bindings) if (b.used && b.type==MTLBindingTypeTexture) {
                    if ([b.name isEqual:@"src0HalfTexIndv0"] && b.index==0) mask|=1;
                    else if ([b.name isEqual:@"src0HalfTexIndv1"] && b.index==1) mask|=2;
                    else if ([b.name isEqual:@"dstHalfTexIndv0"] && b.index==2) mask|=4;
                    else CHECK(false);
                }
                CHECK(mask==7);
                auto cmd=[queue commandBuffer];
                auto e=[cmd computeCommandEncoder];
                [e setComputePipelineState:pso];
                [e setTexture:yInput atIndex:0];
                [e setTexture:uvInput atIndex:1];
                [e setTexture:output atIndex:2];
                [e setSamplerState:sampler atIndex:0];
                if (expect420v) [e setSamplerState:sampler atIndex:1];
                const unsigned sizes[]={1000,16,16,212};
                uint32_t data[250]{};
                for (unsigned i=0;i<4;++i) [e setBytes:data length:sizes[i] atIndex:i];
                if (reduce) [e setThreadgroupMemoryLength:1024 atIndex:0];
                [e dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
                [e endEncoding];
                const auto before=launches;
                [cmd commit];
                [cmd waitUntilCompleted];
                if (cmd.error) NSLog(@"%@ 420v %@",name,cmd.error);
                CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence);
                CHECK(launches==before+1 && wire->snapshot().waits==launches);
            }
        }
    }
    CHECK(closed.waitForClose() && launches==6);
    puts("PASS VideoToolbox 242 assignments, 2 kernels, 6 A840 dispatches (incl. 420v), 6 invalid profiles");
}
