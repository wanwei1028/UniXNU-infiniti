// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalLibrary.h"
#import "../xMetalRender.h"
#import "../RecordedWork.hpp"
#include "TimelineChannel.hpp"
#include "A840GeneralCompute.hpp"
#include <cmath>
#include <map>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
namespace air=xmetal::air;
@interface xMetalDevice (ChildGainTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

namespace {
// Observe the GPU-visible source bytes and emitted draw or dispatch. No
// renderer or compute simulator is used for the host-side checks.
struct Trace {
    bool compute=false, vertex=false, vector=false, gpu=false, constant=false;
    unsigned draws=0, dispatches=0, copies=0;
    uint64_t root=0, dest=0, child=0, field=0, scratch=0;
    std::vector<uint64_t> textures;
    std::array<float,4> value{};
    std::map<unsigned,uint32_t> regs;
    void inspect(HostChannel &host,uint64_t va,unsigned words,unsigned depth=0) {
        CHECK(depth<3 && words && words<=0xfffff);
        if (!depth) { regs.clear(); constant=false; scratch=0; }
        auto *p=reinterpret_cast<const uint32_t *>(host.translate(va,words*4,1));
        auto addr=[](uint32_t lo,uint32_t hi){ return lo|(uint64_t(hi)<<32); };
        auto table=[&](unsigned reg,const std::vector<uint64_t> &expected) {
            if (expected.empty()) return;
            auto base=addr(regs.at(reg),regs.at(reg+1));
            auto *d=reinterpret_cast<const uint32_t *>(host.translate(base,expected.size()*64,1));
            for (auto gpu:expected) { CHECK(gpu==addr(d[0],d[1]&0x1ffffu)); d+=16; }
        };
        for (unsigned i=0;i<words;) {
            auto h=p[i++],type=h>>28,n=h&(type==4 ? 127u : 16383u),op=(h>>16)&127u;
            CHECK((type==4 || type==7) && i+n<=words);
            if (type==4) {
                for (unsigned j=0;j<n;++j) regs[((h>>8)&0x3ffff)+j]=p[i+j];
            } else if (op==0x3f) {
                CHECK(n==3);
                inspect(host,addr(p[i],p[i+1]),p[i+2],depth+1);
            } else if (op==0x75 && n==5 && gpu && !compute && addr(p[i+1],p[i+2])==field) {
                CHECK(!vector && p[i]==1);
                scratch=addr(p[i+3],p[i+4]);
            } else if (!compute && op==(vertex ? 0x32u : 0x34u) && n>=3 &&
                       ((p[i]>>14)&3)==1 && ((p[i]>>18)&15)==(vertex ? 8u : 12u)) {
                if (gpu && n==3 && ((p[i]>>16)&3)==2) {
                    auto address=addr(p[i+1],p[i+2]);
                    if (address && address==(vector ? field : scratch)) constant=true;
                }
                if (!gpu && n==7 && !std::memcmp(p+i+3,value.data(),16)) constant=true;
            } else if (op==0x38) {
                CHECK(!compute && n==3 && constant);
                CHECK(regs.at(vertex ? 0xa822 : 0xa9a7)==textures.size());
                table(vertex ? 0xa8a8 : 0xa9e4,textures);
                ++draws;
            } else if (op==0x33) {
                CHECK(compute && n==4 && regs.at(0xaa00)==3 && regs.at(0xa9ba)==textures.size());
                table(0xa9f8,{root,dest,child});
                table(0xa9e6,textures);
                CHECK(!std::memcmp(host.translate(field,vector ? 16 : 4,3),value.data(),vector ? 16 : 4));
                ++dispatches;
            }
            i+=n;
        }
    }
};
enum Trial { Normal, LateGain, PartialGain, LatePointer, Resident, Private, MissingChild, MissingTexture,
             WriteOnly, BadPointer, Unaligned, ShortRoot, ShortChild, BadTexture, BadState };
void run(id<MTLDevice> device,id<MTLLibrary> lib,NSString *name,Trial trial,Trace *trace,TimelineChannel *wire)
{
    const bool compute=[name hasSuffix:@"CS"], vertex=[name hasSuffix:@"VS"], vector=[name hasPrefix:@"scale"];
    const bool only=[name isEqual:@"gainOnly"], valid=trial<=Private;
    const auto views=only ? 0u : vector ? 2u : 1u;
    unsigned before=wire ? wire->snapshot().submissions : 0;
    unsigned launched=trace ? trace->draws+trace->dispatches : 0;
    auto fn=[lib newFunctionWithName:name];
    NSError *error=nil;
    id<MTLComputePipelineState> cs=nil;
    id<MTLRenderPipelineState> ps=nil;
    if (compute) cs=[device newComputePipelineStateWithFunction:fn error:&error];
    else {
        auto vs=vertex ? fn : [lib newFunctionWithName:@"gainBase"];
        auto fs=vertex ? [lib newFunctionWithName:@"gainColor"] : fn;
        auto pd=[MTLRenderPipelineDescriptor new];
        pd.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
        if (trace) ps=(id)[(xMetalDevice *)device newRenderPipelineStateWithDescriptor:pd vertexFunction:(id)vs
                            fragmentFunction:(id)fs error:&error];
        else {
            pd.vertexFunction=vs;
            pd.fragmentFunction=fs;
            ps=[device newRenderPipelineStateWithDescriptor:pd error:&error];
        }
    }
    if (error) NSLog(@"%@ %@",name,error);
    CHECK(fn && (compute ? !!cs : !!ps) && !error);
    auto queue=[device newCommandQueue];
    auto cmd=trial==LatePointer ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
    const auto childBytes=vector ? 48u : 24u, pointer=vector ? 5u : 2u;
    const auto childOffset=32u, rootOffset=16u, field=childOffset+(vector ? 0 : 16), pointerAt=rootOffset+(vector ? 8 : 0);
    auto buffer=[&](unsigned n) { return [device newBufferWithLength:n options:MTLResourceStorageModeShared]; };
    auto root=buffer(rootOffset+16),child=buffer(childOffset+childBytes),dest=buffer(16+16*16+16);
    CHECK(queue && cmd && root && child && dest);
    auto parent=[fn newArgumentEncoderWithBufferIndex:4];
    auto row=[parent newArgumentEncoderForBufferAtIndex:pointer];
    CHECK(parent && parent.encodedLength==16 && row && row.encodedLength==childBytes);
    [parent setArgumentBuffer:root offset:rootOffset];
    [parent setBuffer:child offset:childOffset atIndex:pointer];
    [row setArgumentBuffer:child offset:childOffset];
    auto *where=static_cast<float *>([row constantDataAtIndex:vector ? 1 : 11]);
    CHECK(where && reinterpret_cast<uint8_t *>(where)==static_cast<uint8_t *>(child.contents)+field);
    const std::array<float,4> value=vector ? std::array<float,4>{0.5f,0.25f,1.f,0.5f} :
                                             std::array<float,4>{0.5f,0,0,0};
    const auto bytes=vector ? 16u : 4u;
    std::memcpy(where,value.data(),bytes);
    // Last 4 bytes in Child are padding, never a second scalar.
    if (!vector) std::memset(where+1,0xa5,4);
    std::memset(dest.contents,0x5a,dest.length);
    auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
               width:16 height:16 mipmapped:NO];
    desc.storageMode=MTLStorageModeShared;
    desc.usage=MTLTextureUsageShaderRead;
    __attribute__((objc_precise_lifetime)) id<MTLTexture> inputs[2]{};
    for (unsigned i=0;i<views;++i) {
        auto tex=inputs[i]=[device newTextureWithDescriptor:desc];
        CHECK(tex);
        if (!trace) {
            uint8_t pixels[16*16*4];
            std::memset(pixels,64u*(i+1),sizeof(pixels));
            [tex replaceRegion:MTLRegionMake2D(0,0,16,16) mipmapLevel:0 withBytes:pixels bytesPerRow:64];
        }
        [row setTexture:tex atIndex:3+i];
    }
    desc.usage=MTLTextureUsageRenderTarget;
    auto color=[device newTextureWithDescriptor:desc];
    auto sd=[MTLSamplerDescriptor new];
    sd.supportArgumentBuffers=YES;
    sd.magFilter=sd.minFilter=MTLSamplerMinMagFilterLinear;
    __attribute__((objc_precise_lifetime)) id<MTLSamplerState> sampler=[device newSamplerStateWithDescriptor:sd];
    CHECK(color && sampler);
    if (!only) [row setSamplerState:sampler atIndex:vector ? 8 : 7];
    auto *address=static_cast<uint64_t *>(root.contents)+pointerAt/8;
    CHECK(*address==child.gpuAddress+childOffset);
    if (trial==BadPointer) *address=0;
    // Preserve the tokens and all scalar values. These fail solely on
    // alignment or a missing final byte of the reflected record.
    if (trial==Unaligned) {
        const auto shift=vector ? 8u : 4u;
        auto *data=static_cast<uint8_t *>(child.contents)+childOffset;
        std::memmove(data-shift,data,childBytes);
        *address-=shift;
    }
    if (trial==ShortChild) {
        child=[device newBufferWithBytes:child.contents length:child.length-1 options:MTLResourceStorageModeShared];
        CHECK(child && child.length==childOffset+childBytes-1);
        *address=child.gpuAddress+childOffset;
    }
    if (trial==ShortRoot) {
        root=[device newBufferWithBytes:root.contents length:root.length-1 options:MTLResourceStorageModeShared];
        CHECK(root && root.length==rootOffset+15);
    }
    if (trial==BadTexture) static_cast<uint64_t *>(child.contents)[childOffset/8+(vector ? 3 : 0)]=sampler.gpuResourceID._impl;
    if (trial==BadState) static_cast<uint64_t *>(child.contents)[childOffset/8+(vector ? 4 : 1)]=inputs[0].gpuResourceID._impl;
    __attribute__((objc_precise_lifetime)) id<MTLBuffer> upload=nil;
    if (trial==LateGain || trial==PartialGain || trial==LatePointer) {
        const bool pointerWrite=trial==LatePointer;
        auto target=pointerWrite ? root : child;
        const auto at=pointerWrite ? pointerAt : field, size=pointerWrite ? 8u : trial==PartialGain ? 4u : bytes;
        auto *slot=static_cast<uint8_t *>(target.contents)+at;
        upload=[device newBufferWithBytes:slot length:size options:MTLResourceStorageModeShared];
        std::memset(slot,0,size);
        auto blit=[cmd blitCommandEncoder];
        [blit copyFromBuffer:upload sourceOffset:0 toBuffer:target destinationOffset:at size:size];
        [blit endEncoding];
    }
    if (trial==Private) {
        auto copy=[&](id<MTLBuffer> src) {
            auto dst=[device newBufferWithLength:src.length options:MTLResourceStorageModePrivate];
            auto update=[queue commandBuffer];
            auto blit=[update blitCommandEncoder];
            [blit copyFromBuffer:src sourceOffset:0 toBuffer:dst destinationOffset:0 size:src.length];
            [blit endEncoding];
            [update commit];
            [update waitUntilCompleted];
            CHECK(update.status==MTLCommandBufferStatusCompleted && dst.storageMode==MTLStorageModePrivate);
            return dst;
        };
        child=copy(child);
        [parent setBuffer:child offset:childOffset atIndex:pointer];
        root=copy(root);
    }
    if (trace) {
        trace->compute=compute;
        trace->vertex=vertex;
        trace->vector=vector;
        trace->gpu=trial==Private;
        trace->child=child.gpuAddress+childOffset;
        trace->root=root.gpuAddress+rootOffset;
        trace->dest=dest.gpuAddress+16;
        trace->field=child.gpuAddress+field;
        trace->value=value;
        trace->textures.clear();
        for (unsigned i=0;i<views;++i) trace->textures.push_back([(xMetalTexture *)inputs[i] backing]->gpuAddress());
    }
    const auto at=rootOffset;
    if (compute) {
        auto enc=[cmd computeCommandEncoder];
        [enc setComputePipelineState:cs];
        [enc setBuffer:root offset:at atIndex:4];
        [enc setBuffer:dest offset:16 atIndex:0];
        if (trial!=Resident && trial!=MissingChild)
            [enc useResource:child usage:trial==WriteOnly ? MTLResourceUsageWrite : MTLResourceUsageRead];
        if (trial!=Resident && trial!=MissingTexture)
            for (unsigned i=0;i<views;++i) [enc useResource:inputs[i] usage:MTLResourceUsageRead];
        [enc dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(16,1,1)];
        [enc endEncoding];
    } else {
        auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].loadAction=MTLLoadActionClear;
        pass.colorAttachments[0].storeAction=MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc=nil;
        if (trace) enc=(id)[(xMetalCommandBuffer *)cmd renderCommandEncoderWithDescriptor:pass colorTexture:(id)color];
        else {
            pass.colorAttachments[0].texture=color;
            enc=[cmd renderCommandEncoderWithDescriptor:pass];
        }
        [enc setRenderPipelineState:ps];
        if (vertex) [enc setVertexBuffer:root offset:at atIndex:4];
        else [enc setFragmentBuffer:root offset:at atIndex:4];
        const auto stage=vertex ? MTLRenderStageVertex : MTLRenderStageFragment;
        if (trial!=Resident && trial!=MissingChild)
            [enc useResource:child usage:trial==WriteOnly ? MTLResourceUsageWrite : MTLResourceUsageRead stages:stage];
        if (trial!=Resident && trial!=MissingTexture)
            for (unsigned i=0;i<views;++i) [enc useResource:inputs[i] usage:MTLResourceUsageRead stages:stage];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc endEncoding];
    }
    if (trial==Resident) {
        auto resources=[device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
        CHECK(resources && !error);
        [resources addAllocation:child];
        for (unsigned i=0;i<views;++i) [resources addAllocation:inputs[i]];
        [resources commit];
        [cmd useResidencySet:resources];
    }
    [cmd commit];
    [cmd waitUntilCompleted];
    if ((cmd.status==MTLCommandBufferStatusCompleted)!=valid) NSLog(@"%@ trial %d %@",name,trial,cmd.error);
    CHECK(cmd.status==(valid ? MTLCommandBufferStatusCompleted : MTLCommandBufferStatusError));
    if (trace) {
        CHECK(trace->draws+trace->dispatches==launched+unsigned(valid));
        if (!valid) CHECK(wire->snapshot().submissions==before);
        return;
    }
    if (compute) {
        auto *output=static_cast<float *>(dest.contents)+4;
        for (unsigned i=0;i<16;++i) for (unsigned j=0;j<4;++j) {
            const float expected=64.f*(vector ? 1+(i&1) : 1)*value[vector ? j : 0]/255.f;
            CHECK(std::abs(output[4*i+j]-expected)<0.0001f);
        }
        auto *guard=static_cast<uint8_t *>(dest.contents);
        for (unsigned i=0;i<16;++i) CHECK(guard[i]==0x5a && guard[16+16*16+i]==0x5a);
    } else {
        uint8_t pixels[16][16][4]{};
        [color getBytes:pixels bytesPerRow:64 fromRegion:MTLRegionMake2D(0,0,16,16) mipmapLevel:0];
        for (auto &line:pixels) for (unsigned x=0;x<16;++x) for (unsigned j=0;j<4;++j) {
            auto scale=value[vector ? j : 0];
            auto expected=only ? 255.f*scale : 64.f*(vector ? 1+(x&1) : 1)*scale;
            CHECK(std::abs(float(line[x][j])-expected)<=0.5f);
        }
    }
}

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
        auto lib=air::Library::open(static_cast<const uint8_t *>(data.bytes),data.length,error);
        CHECK(lib && lib->enableGraphicsCache(dir.fileSystemRepresentation));
        for (const auto &e:lib->entries()) {
            const bool cs=e.stage==air::Stage::Kernel, vector=e.name.find("scale")==0;
            auto shader=cs ? lib->compileGeneralCompute(XMETAL_A840_CHIP_ID,e.name,{},{16,1,1},64,{},{},false,error)
                           : lib->compileGraphics(XMETAL_A840_CHIP_ID,e.name,e.stage,{},error);
            if (e.name=="writeGain" || e.name=="extraRow") { CHECK(!shader && !error.empty()); continue; }
            CHECK(shader);
            const auto &bin=shader->binary();
            CHECK(bin.code && bin.code_bytes && !(bin.code_bytes%4));
            auto &bytes=binaries[e.name];
            if (warm) CHECK(bytes.size()*4==bin.code_bytes && !std::memcmp(bytes.data(),bin.code,bin.code_bytes));
            else bytes.assign(bin.code,bin.code+bin.code_bytes/4);
            if (e.name=="gainBase" || e.name=="gainColor") continue;
            const auto size=vector ? 48u : 24u, align=vector ? 16u : 8u, offset=vector ? 8u : 0u;
            if (cs) {
                const auto &g=shader->generalCompute();
                CHECK(sm8850gpu::compute::supportsGeneralCompute(*shader) && g.buffers.size()==3);
                CHECK(bin.buffers_read==4 && bin.buffers_written==2);
                const auto &child=g.buffers.back();
                CHECK(g.buffers[0].minimumBytes==16 && child.minimumBytes==size && child.alignment==align &&
                      child.argumentBuffer==4 && child.argumentOffset==offset && child.read && !child.write);
            } else {
                const auto &g=shader->interpolated();
                CHECK(g.validLookup() && g.sampleTables.size()==1 && g.buffers.size()==1);
                const auto &c=g.sampleTables.front();
                CHECK(c.inlineFields && c.parentBytes==16 && c.parent==4 && c.bytes==size &&
                      c.alignment==align && c.offset==offset && c.index==g.buffers.front().index);
                CHECK(bin.uniform_range_count==1 && bin.uniform_ranges[0].slot==0 &&
                      bin.uniform_ranges[0].source_offset==(vector ? 0u : 16u) &&
                      bin.uniform_ranges[0].source_bytes==(vector ? 16u : 4u));
                auto bad=g;
                auto &b=bad.sampleTables.front();
                b.inlineFields=false;
                CHECK(!bad.validLookup());
                b=c;
                b.parentBytes=offset;
                CHECK(!bad.validLookup());
                b=c;
                b.bytes-=align;
                CHECK(!bad.validLookup());
                b=c;
                bad.buffers.front().bytes+=8;
                CHECK(!bad.validLookup());
            }
        }
        CHECK(binaries.size()==8 && lib->graphicsCacheHits()==(warm ? 8u : 0u));
    }
    CHECK([fm removeItemAtPath:dir error:&failure]);
    puts("PASS 8 child constant cache reopens, identical IR3, bounded UBO/SSBO ranges, write and extra row rejected");
}

void suite(id<MTLDevice> d,NSString *path,Trace *trace,TimelineChannel *wire)
{
    NSError *error=nil;
    auto lib=[d newLibraryWithURL:[NSURL fileURLWithPath:path] error:&error];
    CHECK(lib && !error);
    for (NSString *name in @[@"gainVS",@"gainFS",@"gainCS",@"scaleCS",@"scaleFS",@"gainOnly"]) {
        for (auto t:{Normal,LateGain,LatePointer,Private}) @autoreleasepool { run(d,lib,name,t,trace,wire); }
        if ([name hasPrefix:@"scale"]) run(d,lib,name,PartialGain,trace,wire);
        if (trace) for (auto t:{Resident,MissingChild,MissingTexture,WriteOnly,BadPointer,Unaligned,ShortRoot,
                                ShortChild,BadTexture,BadState}) @autoreleasepool {
            if ([name isEqual:@"gainOnly"] && (t==MissingTexture || t==BadTexture || t==BadState)) continue;
            run(d,lib,name,t,trace,wire);
        }
    }
    if (!trace) {
        puts("PASS Apple nested float and float4, 4352 pixels, 576 compute components with guards");
        return;
    }
    CHECK(trace->draws==21 && trace->dispatches==11 && trace->copies==45);
    printf("PASS A840 nested constants, 21 PM4 draws, 11 dispatches, 6 residency sets, %u copies, 51 rejects\n",
           trace->copies);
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
        wire->host.allowPrivateBuffers=true;
        channel->inspect=[&](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
            auto *first=reinterpret_cast<const uint32_t *>(host.translate(ib.iova,4,1));
            if (*first==0x70758005) {
                host.replay(ib);
                ++trace.copies;
            } else trace.inspect(host,ib.iova,ib.bytes/4);
        };
        channel->allow(128);
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto device=[[xMetalDevice alloc] initWithSession:session];
        suite((id)device,@(argv[1]),&trace,wire);
    }
}
