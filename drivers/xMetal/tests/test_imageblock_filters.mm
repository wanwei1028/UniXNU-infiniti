// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalLibrary.h"
#import "../xMetalSampler.h"
#include "A840Texture.hpp"
#include "HostChannel.hpp"

using namespace xmetal::driver;
using namespace xmetal::driver::test;
namespace cs = sm8850gpu::compute;

@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalComputePipelineState (Testing)
- (const xmetal::air::Shader *)program;
@end

namespace {
struct Capture final : Channel {
    HostChannel host;
    std::array<uint32_t,48> expected{};
    bool mip=false, compact=false;
    explicit Capture(Events &events) : host(events) {}
    IOReturn map(uint32_t token,void **p,uint64_t *n) override { return host.map(token,p,n); }
    IOReturn unmap(uint32_t token,void *p) override { return host.unmap(token,p); }
    IOReturn close() override { return host.close(); }
    IOReturn call(uint32_t method,const void *in,size_t n,void *out,size_t len) override
    {
        if (method!=NativeAdrenoMethodWaitFence) return host.call(method,in,n,out,len);
        NativeAdrenoAbiWaitFence wait{};
        CHECK(n==sizeof(wait) && in && !out && !len && host.busy);
        std::memcpy(&wait,in,n);
        CHECK(wait.fence==host.events.submissions && wait.timeout_ns);
        const auto &ib=host.ib;
        CHECK(ib.bytes==sizeof(cs::FilterImage::commands) && host.batch.buffer_count==1);
        auto &table=host.bo(ib.handle-1);
        CHECK(table.permissions==1 && table.bytes>=sizeof(cs::FilterImage::descriptors));
        const auto *data=static_cast<const uint32_t *>(table.data);
        CHECK(std::equal(expected.begin(),expected.end(),data+64));
        if (compact) {
            for (unsigned i : {0u,32u}) {
                CHECK(data[i+2]==(72u|(32u<<15)));
                CHECK((data[i+6]&0xffffffu)==576u*8 && (data[i+7]&0x7fffffu)==5u);
            }
        }
        const bool last=mip && expected[1]==0x10001;
        if (mip) {
            const uint64_t input=data[0]|(uint64_t(data[1]&0xffffu)<<32);
            const uint64_t output=data[32]|(uint64_t(data[33]&0xffffu)<<32);
            CHECK(data[2]==(last?(2u|(1u<<15)):(128u|(64u<<15))));
            CHECK(data[34]==(last?(1u|(1u<<15)):(64u|(32u<<15))));
            CHECK(input+(data[6]&0xffffffu)/8*(last?1:64)<=output);
        }
        const auto *cmd=static_cast<const uint32_t *>(host.bo(ib.handle).data);
        const auto *end=cmd+ib.bytes/4;
        const bool weighted=expected[32]!=0;
        const auto *ubo=std::find(cmd,end,sm8850gpu::pkt7(0x34,weighted?7:5));
        CHECK(end-ubo>=8 && (ubo[4]|(uint64_t(ubo[5]&0x1ffff)<<32))==table.va+256 && (ubo[5]>>17)==(weighted?6u:12u));
        if (weighted) CHECK((ubo[6]|(uint64_t(ubo[7]&0x1ffff)<<32))==table.va+384 && (ubo[7]>>17)==4);
        const auto *grid=std::find(cmd,end,cs::detail::pkt4(0xa9d4,12));
        CHECK(end-grid>=13 && grid[2]==(last?16u:64u) && grid[4]==32 &&
              grid[9]==(last?1u:mip?4u:2u) && grid[10]==1);
        ++host.events.waits;
        host.busy=false;
        return kIOReturnSuccess;
    }
};

void encodeMip(xMetalCommandQueue *queue,xMetalComputePipelineState *state,MTLPixelFormat format,
               Capture &cap,unsigned test=0)
{
    const auto before=cap.host.events.submissions;
    const bool odd=test==8, last=test==9;
    auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:odd?252:256
                  height:odd?124:128 mipmapped:YES];
    desc.storageMode=MTLStorageModeShared;
    desc.usage=MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite;
    auto t=[queue.device newTextureWithDescriptor:desc];
    CHECK(t && t.mipmapLevelCount>=3);
    cap.mip=true;
    cap.expected.fill(0);
    cap.expected[0]=test==1?0x10001:test==2?0x30001:last?0x80007:0x20001;
    cap.expected[1]=test==3?0x200041:odd?0x1f003f:last?0x10001:0x200040;
    cap.expected[2]=0x3c800000;
    cap.expected[3]=0x3d000000;
    auto cmd=[queue commandBuffer];
    auto e=[cmd computeCommandEncoder];
    [e setComputePipelineState:state];
    [e setTexture:t atIndex:0];
    auto dst=test==4?[queue.device newTextureWithDescriptor:desc]:t;
    CHECK(dst && ((t!=dst)==(test==4)));
    [e setTexture:dst atIndex:1];
    [e setBytes:cap.expected.data() length:test==5?15:16 atIndex:0];
    [e setImageblockWidth:test==6?32:16 height:32];
    [e dispatchThreadgroups:MTLSizeMake(test==7?5:last?1:4,1,1) threadsPerThreadgroup:MTLSizeMake(16,32,1)];
    [e endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    if (!test || last) CHECK(!cmd.error && cmd.submittedFence==before+1 && cap.host.events.submissions==before+1);
    else CHECK(cmd.error && !cmd.submittedFence && cap.host.events.submissions==before);
    cap.mip=false;
}

void encode(xMetalCommandQueue *queue,xMetalComputePipelineState *state,MTLPixelFormat format,
            Capture &cap,unsigned test=0)
{
    auto *d=queue.device;
    const unsigned weights=state.program->textures().filterWeights;
    cap.compact=test==20;
    auto cmd=test==1?[queue commandBuffer]:[queue commandBufferWithUnretainedReferences];
    auto make=[&](MTLTextureUsage usage){
        const auto padding=weights && usage==MTLTextureUsageShaderRead?64:0;
        auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                  width:64+padding height:32+padding mipmapped:NO];
        desc.usage=usage;
        desc.storageMode=MTLStorageModeShared;
        if (cap.compact) {
            CHECK(format==MTLPixelFormatRGBA16Float && !weights);
            desc.width=72;
            desc.usage=MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite|MTLTextureUsageRenderTarget;
            auto b=[d newBufferWithLength:576*32 options:0];
            return [b newTextureWithDescriptor:desc offset:0 bytesPerRow:576];
        }
        return [d newTextureWithDescriptor:desc];
    };
    auto src=make(MTLTextureUsageShaderRead);
    auto dst=make(test==16?MTLTextureUsageShaderWrite:MTLTextureUsageShaderWrite|MTLTextureUsageShaderRead);
    auto uniform=[d newBufferWithLength:208 options:0];
    CHECK(src && dst && uniform);
    auto &v=cap.expected;
    v.fill(0);
    v[0]=0x3f800000;
    v[26]=64;
    v[27]=32;
    v[28]=test==7?0x80008:0x200020;
    if (test==8) v[42]=0xffffffff;
    if (test==9) v[43]=0xffffffff;
    if (weights) {
        v.fill(0);
        v[2]=1;
        v[3]=test==19?0x80008:0x200020;
        std::memset(v.data()+8,0x3c,2*weights);
    }
    const auto before=cap.host.events.submissions;
    @autoreleasepool {
        auto e=[cmd computeCommandEncoder];
        [e setComputePipelineState:state];
        [e setTexture:src atIndex:0];
        [e setTexture:test==2?src:dst atIndex:1];
        if (weights) {
            if (test==1) {
                [e setBuffer:uniform offset:16 atIndex:0];
                [e setBuffer:uniform offset:48 atIndex:1];
            } else {
                auto copy=v;
                [e setBytes:copy.data() length:20 atIndex:0];
                if (test!=17) [e setBytes:copy.data()+8 length:2*weights-(test==18) atIndex:1];
                copy.fill(0);
            }
        } else if (test==1 || test==3 || test==4)
            [e setBuffer:uniform offset:test==3?4:test==4?32:16 atIndex:0];
        else if (test!=5) {
            auto copy=v;
            [e setBytes:copy.data() length:test==6?191:192 atIndex:0];
            copy.fill(0);
        }
        [e setImageblockWidth:test==10?8:32 height:test==10?8:32];
        if (test==11) [e setThreadgroupMemoryLength:16 atIndex:0];
        if (test==12) [e setThreadgroupMemoryLength:17 atIndex:0];
        if (test==13) {
            auto sampler=[d newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
            CHECK(sampler);
            [e setSamplerState:sampler atIndex:0];
        }
        [e dispatchThreadgroups:MTLSizeMake(test==14?3:2,1,1) threadsPerThreadgroup:MTLSizeMake(test==15?8:32,32,1)];
        [e setBuffer:nil offset:0 atIndex:0];
        [e endEncoding];
    }
    std::memcpy(static_cast<uint8_t *>(uniform.contents)+16,v.data(),sizeof(v));
    if (weights) {
        v[32]=2;
        v[33]=v[34]=1;
        v[39]=64;
        v[43]=6;
    }
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(src && dst && state && uniform);
    if (test<2 || cap.compact) CHECK(!cmd.error && cmd.submittedFence==before+1 && cap.host.events.submissions==before+1);
    else CHECK(cmd.error && !cmd.submittedFence && cap.host.events.submissions==before);
    cap.compact=false;
}
}

int main(int argc,char **argv)
{
    if (argc!=2) return 2;
    Events events{};
    @autoreleasepool {
        auto channel=std::make_unique<Capture>(events);
        auto *cap=channel.get();
        std::shared_ptr<Session> s;
        CHECK(!Session::open(std::move(channel),s));
        auto d=[[xMetalDevice alloc] initWithSession:s];
        auto q=[d newCommandQueue];
        auto data=[NSData dataWithContentsOfFile:[NSString stringWithUTF8String:argv[1]]];
        CHECK(data.length);
        auto bytes=dispatch_data_create(data.bytes,data.length,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        NSError *error=nil;
        auto lib=[d newLibraryWithData:bytes error:&error];
        CHECK(lib && !error);
        auto pipeline=[&](NSString *name, NSUInteger width) {
            auto fn=[lib newFunctionWithName:name];
            auto pd=[MTLComputePipelineDescriptor new];
            pd.computeFunction=(id)fn;
            pd.requiredThreadsPerThreadgroup=MTLSizeMake(width,32,1);
            pd.maxTotalThreadsPerThreadgroup=width*32;
            auto state=[d newComputePipelineStateWithDescriptor:pd options:MTLPipelineOptionNone
                                                     reflection:nullptr error:&error];
            if (!state) NSLog(@"%@ %@",name,error);
            CHECK(state && !error && state.requiredThreadsPerThreadgroup.width==width &&
                  state.requiredThreadsPerThreadgroup.height==32 && state.requiredThreadsPerThreadgroup.depth==1);
            pd.maxTotalThreadsPerThreadgroup=width*32-1;
            NSError *issue=nil;
            CHECK(![d newComputePipelineStateWithDescriptor:pd options:MTLPipelineOptionNone
                                              reflection:nullptr error:&issue] && issue);
            return state;
        };
        unsigned count=0,rw=0,simd=0;
        for (NSString *name in lib.functionNames) @autoreleasepool {
            if (![name hasPrefix:@"compute_simd_blur_"] && ![name isEqualToString:@"blur_copy_compute"] &&
                !([name containsString:@"_compute"] && ([name hasPrefix:@"narrow_blur_"] ||
                                                        [name hasPrefix:@"downsample_"]))) continue;
            auto p=pipeline(name,32);
            CHECK(p && !error && p.program->textures().imageblockFilter() && p.maxTotalThreadsPerThreadgroup==1024);
            CHECK(p.threadExecutionWidth==32);
            CHECK([p imageblockMemoryLengthForDimensions:MTLSizeMake(32,32,1)]==8192);
            for (auto f:{MTLPixelFormatRGBA8Unorm,MTLPixelFormatBGRA8Unorm,
                         MTLPixelFormatRGBA32Float,MTLPixelFormatRGBA16Float})
                encode(q,p,f,*cap);
            if ([name isEqualToString:@"blur_copy_compute"]) encode(q,p,MTLPixelFormatRGBA16Float,*cap,20);
            if (p.program->textures().filterWeights) {
                if (!simd++) for (unsigned i:{1u,17u,18u,19u}) encode(q,p,MTLPixelFormatBGRA8Unorm,*cap,i);
            } else if (count==simd)
                for (unsigned i=1;i<16;++i) encode(q,p,MTLPixelFormatBGRA8Unorm,*cap,i);
            if (p.program->textures().readWriteImage && !rw++) encode(q,p,MTLPixelFormatBGRA8Unorm,*cap,16);
            ++count;
        }
        CHECK(count==27 && simd==7 && rw==10 && events.submissions==111 && events.waits==111);
        for (NSString *name in @[@"variable_blur_downsample_compute",@"variable_blur_downsample_compute_agx2"]) {
            auto p=pipeline(name,16);
            CHECK(p && !error && p.program->textures().mipFilter() && p.maxTotalThreadsPerThreadgroup==512);
            CHECK(p.threadExecutionWidth==32 && [p imageblockMemoryLengthForDimensions:MTLSizeMake(16,32,1)]==4096);
            for (auto f:{MTLPixelFormatRGBA8Unorm,MTLPixelFormatBGRA8Unorm,MTLPixelFormatRGBA16Float})
                @autoreleasepool { encodeMip(q,p,f,*cap); }
            for (unsigned i=1;i<=9;++i) @autoreleasepool {
                encodeMip(q,p,MTLPixelFormatBGRA8Unorm,*cap,i);
            }
        }
        CHECK(events.submissions==119 && events.waits==119);
    }
    CHECK(events.allocations==events.frees && !events.abandoned);
    std::puts("PASS 29 QuartzCore compute descriptors, 29 undersized workgroup limits rejected");
    std::puts("PASS 27 QuartzCore imageblock pipelines, 7 SIMD, 10 read/write, 111 native 32x32 IBs including a compact RGBA16F buffer pair, C0/C1 snapshots, 18 invalid batches");
    std::puts("PASS 2 variable blur pipelines, 8 native 16x32 mip IBs including 1x1, 16 invalid batches including odd widths");
}
