// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalLibrary.h"
#import "../RecordedWork.hpp"
#include "TimelineChannel.hpp"
#include "A840GeneralCompute.hpp"
#include <array>
#include <cmath>
#include <map>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (AuthorSampleTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

namespace {
struct Trace {
    unsigned launches=0, copies=0;
    std::vector<uint64_t> buffers, samples;
    std::vector<std::array<uint32_t,4>> samplers;
    std::map<unsigned,uint32_t> regs;
    void inspect(HostChannel &host,uint64_t va,unsigned words,unsigned depth=0) {
        CHECK(depth<3 && words && words<=0xfffff);
        if (!depth) regs.clear();
        auto *p=reinterpret_cast<const uint32_t *>(host.translate(va,words*4,1));
        for (unsigned i=0;i<words;) {
            const auto h=p[i++],type=h>>28,n=h&(type==4 ? 127u : 16383u);
            CHECK((type==4 || type==7) && i+n<=words);
            if (type==4) {
                const auto reg=(h>>8)&0x3ffff;
                for (unsigned j=0;j<n;++j) regs[reg+j]=p[i+j];
            } else if (((h>>16)&127)==0x3f) {
                CHECK(n==3);
                inspect(host,p[i]|(uint64_t(p[i+1])<<32),p[i+2],depth+1);
            } else if (((h>>16)&127)==0x33) {
                CHECK(n==4 && p[i+1]==1 && p[i+2]==1 && p[i+3]==1);
                auto table=[&](unsigned base,unsigned count,const auto &expected) {
                    CHECK(regs.at(count)==expected.size());
                    uint64_t address=regs.at(base)|(uint64_t(regs.at(base+1))<<32);
                    auto *d=reinterpret_cast<const uint32_t *>(host.translate(address,expected.size()*64,1));
                    for (auto gpu:expected) {
                        CHECK(gpu==(d[0]|(uint64_t(d[1]&0x1ffffu)<<32)));
                        d+=16;
                    }
                };
                table(0xa9f8,0xaa00,buffers);
                if (samples.empty()) { CHECK(!regs.at(0xa9ba)); ++launches; i+=n; continue; }
                table(0xa9e6,0xa9ba,samples);
                const auto at=regs.at(0xa9e2)|(uint64_t(regs.at(0xa9e3))<<32);
                const size_t size=samplers.size()*sizeof(samplers.front());
                CHECK(!std::memcmp(samplers.data(),host.translate(at,size,1),size));
                ++launches;
            }
            i+=n;
        }
    }
};

void checkCache(NSString *path)
{
    auto data=[NSData dataWithContentsOfFile:path];
    auto dir=[NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    auto fm=NSFileManager.defaultManager;
    NSError *failure=nil;
    CHECK(data && [fm createDirectoryAtPath:dir withIntermediateDirectories:NO attributes:nil error:&failure]);
    std::map<std::string,std::vector<uint32_t>> binaries;
    for (bool warm:{false,true}) {
        std::string error;
        auto lib=xmetal::air::Library::open(static_cast<const uint8_t *>(data.bytes),data.length,error);
        CHECK(lib && lib->enableGraphicsCache(dir.fileSystemRepresentation));
        for (auto name:{"mixAuthor","deviceInput","selectAuthor","selectHandles","sampleThenCopy","computeAndCopy","chooseLoaded","consumeAuthor"}) {
            auto shader=lib->compileGeneralCompute(XMETAL_A840_CHIP_ID,name,{},{32,1,1},32,{},{},false,error);
            CHECK(shader && sm8850gpu::compute::supportsGeneralCompute(*shader));
            const auto &bin=shader->binary();
            const auto &g=shader->generalCompute();
            const bool select=!std::strcmp(name,"selectAuthor") || !std::strcmp(name,"selectHandles");
            const bool copy=!std::strcmp(name,"sampleThenCopy");
            const bool math=!std::strcmp(name,"computeAndCopy"), pointers=!std::strcmp(name,"chooseLoaded");
            const bool read=!std::strcmp(name,"consumeAuthor");
            CHECK(bin.code && bin.code_bytes && !(bin.code_bytes%4) &&
                  bin.buffers_written==(copy || math || read || pointers ? 2u : 4u));
            CHECK(g.buffers.size()==(copy || pointers || read ? 2u : 3u) &&
                  g.samples.size()==(select ? 2u : pointers ? 0u : 1u) && g.samplers.size()==g.samples.size());
            if (math) CHECK(bin.buffers_read==5 && g.buffers[2].argumentBuffer==1);
            auto &bytes=binaries[name];
            if (warm) CHECK(bytes.size()*4==bin.code_bytes && !std::memcmp(bytes.data(),bin.code,bin.code_bytes));
            else bytes.assign(bin.code,bin.code+bin.code_bytes/4);
        }
        CHECK(lib->graphicsCacheHits()==(warm ? 8u : 0u));
        CHECK(!lib->compileGeneralCompute(XMETAL_A840_CHIP_ID,"forbiddenChild",{},{32,1,1},32,{},{},false,error));
    }
    CHECK([fm removeItemAtPath:dir error:&failure]);
    puts("PASS 8 mixed author cache reopens and rejected child-table producer");
}

enum Trial {Normal, Late, BadState, MissingInput, MissingLeaf, MissingConsumer, BadAddress};
struct Row { MTLResourceID image,state; MTLGPUAddress address; uint32_t flag,pad; };
static_assert(sizeof(Row)==32 && offsetof(Row,address)==16);

void run(id<MTLDevice> d,id<MTLLibrary> lib,NSString *name,Trial trial,Trace *trace,TimelineChannel *wire)
{
    const bool math=[name isEqual:@"computeAndCopy"], single=math || [name isEqual:@"sampleThenCopy"];
    const bool handles=[name isEqual:@"selectHandles"];
    const bool select=handles || [name isEqual:@"selectAuthor"], mix=[name isEqual:@"mixAuthor"];
    const bool late=trial==Late, valid=trial==Normal || late;
    const bool produce=valid || trial==MissingConsumer || trial==BadAddress;
    const unsigned before=trace ? trace->launches : 0;
    auto state=[&](NSString *n) {
        NSError *err=nil;
        auto pipeline=[d newComputePipelineStateWithFunction:[lib newFunctionWithName:n] error:&err];
        if (err) NSLog(@"%@ %@",n,err);
        CHECK(pipeline && !err);
        return pipeline;
    };
    auto writer=state(name),reader=state(@"consumeAuthor");
    auto buffer=[&](NSUInteger length){return [d newBufferWithLength:length options:MTLResourceStorageModeShared];};
    auto a=buffer(64), b=buffer(34*32), dst=buffer(34*32), out=buffer(34*256);
    auto *src=static_cast<Row *>(b.contents)+1, *rows=static_cast<Row *>(dst.contents)+1;
    auto *target=static_cast<uint32_t *>(out.contents);
    std::fill_n(target,34*64,UINT32_MAX);
    for (unsigned i=0;i<32;++i) target[64+i]=i;
    std::memset(dst.contents,0,dst.length);
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                  width:32 height:16 mipmapped:NO];
    td.usage=MTLTextureUsageShaderRead;
    td.storageMode=MTLStorageModeShared;
    id<MTLTexture> tex[2]{};
    id<MTLSamplerState> filters[2]{};
    for (unsigned j=0;j<2;++j) {
        auto sd=[MTLSamplerDescriptor new];
        sd.supportArgumentBuffers=YES;
        if (j) sd.magFilter=sd.minFilter=MTLSamplerMinMagFilterLinear;
        filters[j]=[d newSamplerStateWithDescriptor:sd];
        tex[j]=[d newTextureWithDescriptor:td];
        CHECK(tex[j] && filters[j]);
        if (!trace) {
            std::array<uint8_t,2048> data{};
            for (unsigned y=0;y<16;++y) data[128*y+64]=80+40*j;
            [tex[j] replaceRegion:MTLRegionMake2D(0,0,32,16) mipmapLevel:0 withBytes:data.data() bytesPerRow:128];
        }
    }
    Row input{tex[0].gpuResourceID,filters[0].gpuResourceID,out.gpuAddress+256,0,0};
    if (trial==BadState) input.state=input.image;
    *static_cast<Row *>(a.contents)=input;
    for (unsigned i=0;i<32;++i)
        src[i]={tex[unsigned(i%3==0)].gpuResourceID,filters[1-(i&1)].gpuResourceID,out.gpuAddress+(2+i)*256,0,0};

    auto queue=[d newCommandQueue];
    auto cmd=[queue commandBuffer];
    if (late) {
        input.state=filters[1].gpuResourceID;
        auto update=[d newBufferWithBytes:&input.state length:8 options:MTLResourceStorageModeShared];
        auto blit=[cmd blitCommandEncoder];
        [blit copyFromBuffer:update sourceOffset:0 toBuffer:a destinationOffset:8 size:8];
        [blit endEncoding];
    }
    auto expected=[&](unsigned i) {
        const Row &other=src[0];
        Row r{};
        if (single) r=input;
        else if (select) {
            r.image=(i&1) ? input.image : other.image;
            r.state=(i&2) ? other.state : input.state;
            r.address=(i&4) ? input.address : other.address;
        } else {
            r.image=src[mix && !(i&1) ? 31-i : i].image;
            r.state=src[mix && (i&2) ? i : 31-i].state;
            r.address=src[mix && !(i&4) ? 31-i : i].address;
        }
        r.flag=(handles ? (late ? 50 : 70) : select || late ? 40 : 80)+i;
        return r;
    };
    constexpr unsigned row=26;
    const auto ex=expected(row);
    const unsigned sample=ex.image._impl==tex[1].gpuResourceID._impl;
    const unsigned linear=ex.state._impl==filters[1].gpuResourceID._impl;
    auto cs=[cmd computeCommandEncoder];
    [cs setComputePipelineState:writer];
    [cs setBuffer:a offset:0 atIndex:1];
    if (!single) [cs setBuffer:b offset:32 atIndex:2];
    [cs setBuffer:dst offset:32 atIndex:4];
    if (trial!=MissingInput) [cs useResource:tex[0] usage:MTLResourceUsageRead];
    if (select) [cs useResource:tex[1] usage:MTLResourceUsageRead];
    if (math && trial!=MissingLeaf) [cs useResource:out usage:MTLResourceUsageRead|MTLResourceUsageWrite];
    [cs dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];
    [cs endEncoding];
    cs=[cmd computeCommandEncoder];
    [cs setComputePipelineState:reader];
    [cs setBuffer:dst offset:(1+row)*32 atIndex:1];
    [cs useResource:tex[sample] usage:MTLResourceUsageRead];
    if (trial!=MissingConsumer) [cs useResource:out usage:MTLResourceUsageRead|MTLResourceUsageWrite];
    [cs dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];
    [cs endEncoding];

    decltype(wire->inspect) saved;
    if (wire) {
        auto view=[&](unsigned n){ return [(xMetalTexture *)tex[n] backing]->gpuAddress(); };
        auto filter=[](bool l) {return std::array<uint32_t,4>{0x1242u|(l ? 0x14u : 0u),64u|(uint32_t(l)<<29),0,0};};
        trace->buffers={a.gpuAddress};
        if (!single) trace->buffers.push_back(b.gpuAddress+32);
        trace->buffers.push_back(dst.gpuAddress+32);
        if (math) trace->buffers.push_back(input.address);
        trace->samples={view(0)};
        trace->samplers={filter(late)};
        if (select) {
            trace->samples.push_back(view(1));
            trace->samplers.push_back(filter(true));
        }
        saved=wire->inspect;
        wire->inspect=[&,filter,view](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
            const auto current=trace->launches;
            saved(host,ib);
            if (trace->launches==current || current!=before) return;
            // Only publish a CPU reference row after the first IB retires.
            // HostChannel verifies actual PM4, but does not execute IR3.
            rows[row]=ex;
            if (trial==BadAddress) rows[row].address=0;
            trace->buffers={dst.gpuAddress+(1+row)*32,ex.address};
            trace->samples={view(sample)};
            trace->samplers={filter(linear)};
        };
    }
    [cmd commit];
    [cmd waitUntilCompleted];
    if (wire) wire->inspect=saved;
    if ((cmd.status==MTLCommandBufferStatusCompleted)!=valid) NSLog(@"%@ trial %d %@",name,trial,cmd.error);
    CHECK(cmd.status==(valid ? MTLCommandBufferStatusCompleted : MTLCommandBufferStatusError));
    if (trace) CHECK(trace->launches==before+unsigned(produce)+unsigned(valid));
    else {
        for (unsigned i=0;i<32;++i) {
            const auto want=expected(i);
            CHECK(!std::memcmp(rows+i,&want,offsetof(Row,pad)));
        }
        Row zero{};
        CHECK(!std::memcmp(rows-1,&zero,32) && !std::memcmp(rows+32,&zero,32));
        for (unsigned i=0;i<34*64;++i) {
            const unsigned slot=unsigned((ex.address-out.gpuAddress)/4);
            const auto base=i>=64 && i<96 ? i-64 : UINT32_MAX;
            CHECK(target[i]==(i>=slot && i<slot+32 ? ex.flag+((80+40*sample)>>linear) : base));
        }
    }
}

void chooseLoaded(id<MTLDevice> d,id<MTLLibrary> lib,Trace *trace)
{
    struct Pair { MTLGPUAddress a,b; };
    auto src=[d newBufferWithLength:32*sizeof(Pair) options:MTLResourceStorageModeShared];
    auto dst=[d newBufferWithLength:34*sizeof(Pair) options:MTLResourceStorageModeShared];
    auto data=[d newBufferWithLength:4096 options:MTLResourceStorageModeShared];
    auto input=static_cast<Pair *>(src.contents),output=static_cast<Pair *>(dst.contents)+1;
    std::memset(dst.contents,0,dst.length);
    for (unsigned i=0;i<32;++i) input[i]={data.gpuAddress+i*16,data.gpuAddress+2048+i*32};
    NSError *error=nil;
    auto fn=[lib newFunctionWithName:@"chooseLoaded"];
    auto pipeline=[d newComputePipelineStateWithFunction:fn error:&error];
    CHECK(data && fn && pipeline && !error);
    auto command=[[d newCommandQueue] commandBuffer];
    auto cs=[command computeCommandEncoder];
    [cs setComputePipelineState:pipeline];
    [cs setBuffer:src offset:0 atIndex:2];
    [cs setBuffer:dst offset:sizeof(Pair) atIndex:4];
    // Copying an address does not dereference or grant access to the leaf.
    [cs dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];
    [cs endEncoding];
    if (trace) {
        trace->buffers={src.gpuAddress,dst.gpuAddress+sizeof(Pair)};
        trace->samples.clear();
        trace->samplers.clear();
    }
    [command commit];
    [command waitUntilCompleted];
    CHECK(command.status==MTLCommandBufferStatusCompleted);
    if (!trace) {
        for (unsigned i=0;i<32;++i) {
            CHECK(output[i].a==((i&1) ? input[i].a : input[i].b));
            CHECK(output[i].b==((i&2) ? input[i].b : input[i].a));
        }
        CHECK(!output[-1].a && !output[-1].b && !output[32].a && !output[32].b);
    }
}

void suite(id<MTLDevice> d,NSString *path,Trace *trace,TimelineChannel *wire) {
    NSError *err=nil;
    auto lib=[d newLibraryWithURL:[NSURL fileURLWithPath:path] error:&err];
    CHECK(lib && !err);
    chooseLoaded(d,lib,trace);
    for (NSString *name in @[@"mixAuthor",@"selectAuthor",@"selectHandles",@"deviceInput",@"sampleThenCopy",@"computeAndCopy"]) {
        for (auto trial:{Normal,Late}) @autoreleasepool { run(d,lib,name,trial,trace,wire); }
        if (trace) for (auto trial:{BadState,MissingInput,MissingConsumer,BadAddress})
            @autoreleasepool { run(d,lib,name,trial,trace,wire); }
    }
    if (trace) {
        run(d,lib,@"computeAndCopy",MissingLeaf,trace,wire);
        CHECK(trace->launches==37 && trace->copies==6);
        puts("PASS 37 mixed author and dependent PM4 dispatches, 6 late sampler writes, 25 rejections");
    } else puts("PASS Apple 384 sampled table rows, 64 conditional pointers and dependent reads with guards");
}

}
int main(int argc,char **argv)
{
    CHECK(argc==2 || (argc==3 && !std::strcmp(argv[2],"--apple")));
    @autoreleasepool {
        if (argc==3) {
            suite(MTLCreateSystemDefaultDevice(),@(argv[1]),nullptr,nullptr);
            return 0;
        }
        checkCache(@(argv[1]));
        Trace trace;
        auto channel=std::make_unique<TimelineChannel>();
        auto *wire=channel.get();
        channel->inspect=[&](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
            auto *first=reinterpret_cast<const uint32_t *>(host.translate(ib.iova,4,1));
            if (*first==0x70758005) {
                host.replay(ib);
                ++trace.copies;
            } else trace.inspect(host,ib.iova,ib.bytes/4);
        };
        channel->allow(96);
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto device=[[xMetalDevice alloc] initWithSession:session];
        suite((id)device,@(argv[1]),&trace,wire);
    }
}
