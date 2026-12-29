// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalLibrary.h"
#import "../xMetalRender.h"
#import "../RecordedWork.hpp"
#include "TimelineChannel.hpp"
#include "../NativeSampler.hpp"
#include "A840TransformedGraphics.hpp"
#include <map>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
namespace air=xmetal::air;
@interface xMetalDevice (MaterialGraphicsTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

namespace {
struct Trace {
    unsigned draws=0, copies=0, instances=1, base=0;
    bool vertex=false, bank=false;
    std::vector<uint64_t> samples;
    std::vector<std::array<uint32_t,4>> samplers;
    std::map<unsigned,uint32_t> regs;
    void inspect(HostChannel &host,uint64_t va,unsigned words,unsigned depth=0) {
        CHECK(depth<3 && words && words<=0xfffff);
        if (!depth) regs.clear();
        auto *p=reinterpret_cast<const uint32_t *>(host.translate(va,words*4,1));
        auto address=[&](unsigned key) { return regs.at(key)|(uint64_t(regs.at(key+1))<<32); };
        for (unsigned i=0;i<words;) {
            const auto h=p[i++],type=h>>28,n=h&(type==4 ? 127u : 16383u);
            CHECK((type==4 || type==7) && i+n<=words);
            if (type==4) {
                for (unsigned j=0;j<n;++j) regs[((h>>8)&0x3ffff)+j]=p[i+j];
            } else if (((h>>16)&127)==0x3f) {
                CHECK(n==3);
                inspect(host,p[i]|(uint64_t(p[i+1])<<32),p[i+2],depth+1);
            } else if (((h>>16)&127)==0x38) {
                CHECK(n==3 && p[i+1]==instances && regs.at(0xa00f)==base);
                const auto config=regs.at(vertex ? 0xa823 : 0xab04);
                const auto ordinary=bank ? 0u : unsigned(samples.size());
                CHECK((config&3)==(bank ? 3u : 0u) && ((config>>9)&255u)==ordinary &&
                      ((config>>17)&31u)==ordinary && regs.at(vertex ? 0xa822 : 0xa9a7)==ordinary);
                uint64_t at=address(bank ? (vertex ? 0xab0c : 0xab0a) : (vertex ? 0xa8a8 : 0xa9e4));
                if (bank) {
                    const unsigned expectedMask = 1u << unsigned(vertex);
                    CHECK((at&63)==3 && regs.at(0xab08)==expectedMask && regs.at(0xa9c0)==expectedMask);
                    at&=~63ull;
                }
                auto *d=reinterpret_cast<const uint32_t *>(host.translate(at,samples.size()*64,1));
                for (auto gpu:samples) {
                    CHECK(gpu==(d[0]|(uint64_t(d[1]&0x1ffffu)<<32)));
                    d+=16;
                }
                const auto stride=bank ? 64u : 16u;
                const auto state=at+64*samples.size();
                if (!bank) CHECK(state==address(vertex ? 0xa8a0 : 0xa9e0));
                for (const auto &expected:samplers) {
                    const auto index=&expected-samplers.data();
                    auto *data=host.translate(state+index*stride,stride,1);
                    CHECK(!std::memcmp(data,expected.data(),16));
                    for (unsigned b=16;b<stride;++b) CHECK(!data[b]);
                }
                ++draws;
            }
            i+=n;
        }
    }
};

enum Trial { Normal,LatePointer,LateTexture,LateSampler,Inline,Resident,Private,NoChild,MissingTexture,WrongStage,
             WrongTextureStage,WriteOnly,BadPointer,Unaligned,ShortChild,BadTexture,BadSampler,WrongUsage,
             RenderTarget,ShortParent,LateFailure };
void run(id<MTLDevice> device,id<MTLLibrary> lib,NSString *name,Trial trial,Trace *trace,TimelineChannel *wire)
{
    const bool vertex=[name hasSuffix:@"Vertex"], grid=[name hasPrefix:@"materialGrid"];
    const bool pair=[name isEqual:@"materialPair"], array=[name hasPrefix:@"materialLayers"];
    const auto stages=vertex ? MTLRenderStageVertex : MTLRenderStageFragment;
    const auto wrong=vertex ? MTLRenderStageFragment : MTLRenderStageVertex;
    const unsigned nt=grid ? 32u : array ? 2u : 1u, ns=grid ? 17u : array ? 2u : 1u;
    const unsigned children=pair ? 2u : 1u;
    const bool valid=trial<=Private && !(trial==Inline && [name isEqual:@"materialSample"]);
    const bool late=(trial>=LatePointer && trial<=LateSampler) || trial==LateFailure;
    const unsigned before=wire ? wire->snapshot().submissions : 0;
    const unsigned draws=trace ? trace->draws : 0, copies=trace ? trace->copies : 0;
    NSError *error=nil;
    auto vs=[lib newFunctionWithName:vertex ? name : @"materialBase"];
    auto fs=[lib newFunctionWithName:vertex ? @"materialColor" : name];
    auto pd=[MTLRenderPipelineDescriptor new];
    pd.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
    id<MTLRenderPipelineState> pipeline;
    if (trace) pipeline=(id)[(xMetalDevice *)device newRenderPipelineStateWithDescriptor:pd
            vertexFunction:(id)vs fragmentFunction:(id)fs error:&error];
    else {
        pd.vertexFunction=vs;
        pd.fragmentFunction=fs;
        pipeline=[device newRenderPipelineStateWithDescriptor:pd error:&error];
    }
    if (error) NSLog(@"%@ %@",name,error);
    auto queue=[device newCommandQueue];
    auto cmd=trial==LatePointer ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
    CHECK(vs && fs && pipeline && !error && queue && cmd);
    auto buffer=[&] { return [device newBufferWithLength:512 options:MTLResourceStorageModeShared]; };
    auto root=buffer();
    const auto rootBytes=pair || [name isEqual:@"materialSample"] ? 16u : 8u;
    auto parent=[(vertex ? vs : fs) newArgumentEncoderWithBufferIndex:4];
    CHECK(root && parent && parent.encodedLength==rootBytes);
    [parent setArgumentBuffer:root offset:16];
    auto descriptor=[MTLSamplerDescriptor new];
    descriptor.supportArgumentBuffers=YES;
    __attribute__((objc_precise_lifetime)) id<MTLSamplerState> nearest=[device newSamplerStateWithDescriptor:descriptor];
    descriptor.minFilter=descriptor.magFilter=MTLSamplerMinMagFilterLinear;
    __attribute__((objc_precise_lifetime)) id<MTLSamplerState> linear=[device newSamplerStateWithDescriptor:descriptor];
    CHECK(nearest && linear);
    auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
             width:32 height:32 mipmapped:NO];
    desc.storageMode=MTLStorageModeShared;
    desc.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
    auto color=[device newTextureWithDescriptor:desc];
    CHECK(color);
    desc.width=desc.height=2;
    desc.usage=trial==WrongUsage ? MTLTextureUsageShaderWrite : MTLTextureUsageShaderRead;
    __attribute__((objc_precise_lifetime)) id<MTLTexture> textures[32]{};
    for (unsigned i=0;i<children*nt;++i) {
        auto texture=textures[i]=(trial==RenderTarget ? color : [device newTextureWithDescriptor:desc]);
        CHECK(texture);
        if (!trace) {
            uint8_t cells[4][4]{};
            for (unsigned j=0;j<4;++j) {
                cells[j][0]=16+6*i;
                cells[j][1]=16+192*(j&1);
                cells[j][2]=16+192*(j>>1);
                cells[j][3]=255;
            }
            [texture replaceRegion:MTLRegionMake2D(0,0,2,2) mipmapLevel:0 withBytes:cells bytesPerRow:8];
        }
    }
    __attribute__((objc_precise_lifetime)) id<MTLBuffer> tables[2]{};
    for (unsigned i=0;i<children;++i) {
        const auto field=pair && !i ? 2u : 5u;
        auto child=[parent newArgumentEncoderForBufferAtIndex:field];
        CHECK(child && child.encodedLength==8*(nt+ns));
        auto row=tables[i]=buffer();
        CHECK(row);
        [parent setBuffer:row offset:32 atIndex:field];
        [child setArgumentBuffer:row offset:32];
        for (unsigned j=0;j<nt;++j) [child setTexture:textures[i*nt+j] atIndex:3+j];
        for (unsigned j=0;j<ns;++j)
            [child setSamplerState:(j+i)&1 ? linear : nearest atIndex:(grid ? 35u : 9u)+j];
    }
    const auto pointerAt=16+rootBytes-8, textureAt=32+8*(nt-1), samplerAt=32+8*(nt+ns-1);
    auto *address=static_cast<uint64_t *>(root.contents)+pointerAt/8;
    auto last=tables[children-1];
    auto *tokens=static_cast<uint64_t *>(last.contents);
    CHECK(*address==last.gpuAddress+32);
    if (trial==BadPointer) *address=0;
    if (trial==Unaligned) *address+=4;
    if (trial==ShortChild) *address=last.gpuAddress+last.length-8;
    if (trial==BadTexture) tokens[textureAt/8]=nearest.gpuResourceID._impl;
    if (trial==BadSampler) tokens[samplerAt/8]=textures[0].gpuResourceID._impl;
    __attribute__((objc_precise_lifetime)) id<MTLBuffer> upload=nil;
    if (late) {
        auto target=trial==LatePointer ? root : last;
        const auto at=trial==LatePointer ? pointerAt : trial==LateSampler ? samplerAt : textureAt;
        auto *slot=static_cast<uint8_t *>(target.contents)+at;
        upload=[device newBufferWithBytes:slot length:8 options:MTLResourceStorageModeShared];
        if (trial==LateFailure) *static_cast<uint32_t *>(upload.contents)^=UINT32_MAX;
        else std::memset(slot,0,8);
        auto blit=[cmd blitCommandEncoder];
        [blit copyFromBuffer:upload sourceOffset:0 toBuffer:target destinationOffset:at size:trial==LateFailure ? 4 : 8];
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
        tables[0]=copy(tables[0]);
        [parent setBuffer:tables[0] offset:32 atIndex:5];
        root=copy(root);
    }
    const auto instances=vertex ? 3u : 1u, base=vertex ? (grid ? 541u : 1u) : 0u;
    if (trace) {
        trace->vertex=vertex;
        trace->instances=instances;
        trace->base=base;
        trace->bank=grid;
        trace->samples.clear();
        trace->samplers.clear();
        for (unsigned i=0;i<children*nt;++i)
            for (unsigned j=0;j<(array ? 2u : 1u);++j)
                trace->samples.push_back([(xMetalTexture *)textures[i] backing]->gpuAddress());
        for (unsigned j=0;j<(array ? 4u : children*ns);++j) {
            auto state=(xMetalSamplerState *)((j&1) ? linear : nearest);
            sm8850gpu::draw::FragmentSampler sampler{};
            std::array<uint32_t,4> data{};
            CHECK(fragmentSampler((xMetalDevice *)device,state,0,sampler) &&
                  sm8850gpu::draw::detail::sampledSampler(sampler,data.data()));
            trace->samplers.push_back(data);
        }
    }
    auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].loadAction=MTLLoadActionClear;
    pass.colorAttachments[0].storeAction=MTLStoreActionStore;
    id<MTLRenderCommandEncoder> draw;
    if (trace) draw=(id)[(xMetalCommandBuffer *)cmd renderCommandEncoderWithDescriptor:pass colorTexture:(id)color];
    else {
        pass.colorAttachments[0].texture=color;
        draw=[cmd renderCommandEncoderWithDescriptor:pass];
    }
    [draw setRenderPipelineState:pipeline];
    if (trial==Inline) {
        auto *bytes=static_cast<uint8_t *>(root.contents)+16;
        if (vertex) [draw setVertexBytes:bytes length:rootBytes atIndex:4];
        else [draw setFragmentBytes:bytes length:rootBytes atIndex:4];
        std::memset(bytes,0,rootBytes);
    } else {
        const auto at=trial==ShortParent ? root.length-rootBytes+8 : 16u;
        if (vertex) [draw setVertexBuffer:root offset:at atIndex:4];
        else [draw setFragmentBuffer:root offset:at atIndex:4];
        if (trial==BadPointer) {
            // A public slot cannot substitute the compiler's private view.
            if (vertex) [draw setVertexBuffer:tables[0] offset:32 atIndex:0];
            else [draw setFragmentBuffer:tables[0] offset:32 atIndex:0];
        }
    }
    for (unsigned i=0;i<children && trial!=Resident;++i)
        if (trial!=NoChild || i+1!=children)
            [draw useResource:tables[i] usage:trial==WriteOnly ? MTLResourceUsageWrite : MTLResourceUsageRead
                 stages:trial==WrongStage ? wrong : stages];
    for (unsigned i=0;i<children*nt && trial!=Resident;++i)
        if (trial!=MissingTexture || i+1!=children*nt)
            [draw useResource:textures[i] usage:MTLResourceUsageRead stages:trial==WrongTextureStage ? wrong : stages];
    [draw drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3 instanceCount:instances baseInstance:base];
    [draw endEncoding];
    if (trial==Resident) {
        auto residents=[device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
        CHECK(residents && !error);
        for (unsigned i=0;i<children;++i) [residents addAllocation:tables[i]];
        for (unsigned i=0;i<children*nt;++i) [residents addAllocation:textures[i]];
        [residents commit];
        [cmd useResidencySet:residents];
    }
    [cmd commit];
    [cmd waitUntilCompleted];
    if ((cmd.status==MTLCommandBufferStatusCompleted)!=valid) NSLog(@"%@ trial %d %@",name,trial,cmd.error);
    CHECK(cmd.status==(valid ? MTLCommandBufferStatusCompleted : MTLCommandBufferStatusError));
    if (trace) {
        const unsigned transfers=trial==Private ? 5u : unsigned(late);
        const unsigned submits=trial==Private ? 6u : unsigned(valid || trial==LateFailure);
        if (trace->copies!=copies+transfers || wire->snapshot().submissions!=before+submits)
            NSLog(@"%@ trial %d draws %u copies %u submissions %u",name,trial,trace->draws-draws,
                  trace->copies-copies,wire->snapshot().submissions-before);
        CHECK(trace->draws==draws+unsigned(valid) && trace->copies==copies+transfers);
        CHECK(wire->snapshot().submissions==before+submits);
    } else {
        uint8_t pixels[32][32][4]{};
        [color getBytes:pixels bytesPerRow:128 fromRegion:MTLRegionMake2D(0,0,32,32) mipmapLevel:0];
        for (unsigned y=0;y<32;++y) for (unsigned x=0;x<32;++x) {
            const auto last=base+instances-1;
            const auto texture=(vertex ? last : x)%nt;
            const auto state=(vertex ? last/(grid ? 32u : 2u) : y)%ns;
            const auto channel=pair ? 40 : (state&1) ? 64 : 16;
            auto &pixel=pixels[y][x];
            CHECK(pixel[0]==(pair ? 19u : 16+texture*6) && pixel[1]==channel && pixel[2]==channel && pixel[3]==255);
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
            auto shader=lib->compileGraphics(XMETAL_A840_CHIP_ID,e.name,e.stage,{},error);
            if (e.name=="materialWrite") { CHECK(!shader && !error.empty()); continue; }
            CHECK(shader);
            const auto &bin=shader->binary();
            const auto &g=shader->interpolated();
            CHECK(bin.code && bin.code_bytes && !(bin.code_bytes%4) && g.validLookup());
            auto &bytes=binaries[e.name];
            if (warm) CHECK(bytes.size()*4==bin.code_bytes && !std::memcmp(bytes.data(),bin.code,bin.code_bytes));
            else bytes.assign(bin.code,bin.code+bin.code_bytes/4);
            if (e.name.rfind("direct",0)==0) {
                CHECK(g.sampleTables.empty() && g.sampleCount()==1 && g.sample(0).textureIndex==5 &&
                      g.sample(0).samplerIndex==3);
                continue;
            }
            if (e.name=="materialBase" || e.name=="materialColor") { CHECK(g.sampleTables.empty()); continue; }
            const bool pair=e.name=="materialPair", grid=e.name.find("Grid")!=std::string::npos;
            const bool array=e.name.find("Layers")!=std::string::npos;
            CHECK(g.sampleTables.size()==(pair ? 2u : 1u) && g.graphicsTable.enabled()==grid);
            for (unsigned i=0;i<g.sampleTables.size();++i) {
                const auto &v=g.sampleTables[i];
                CHECK(v.parent==4 && v.offset==(e.name=="materialSample" ? 8u : i*8u) && v.alignment==8 &&
                      v.bytes==(grid ? 392u : array ? 32u : 16u) && v.index!=v.parent &&
                      v.constantParent==(e.name!="materialSample"));
            }
            auto bad=g;
            auto &child=bad.sampleTables[0];
            if (pair) {
                child.offset=bad.sampleTables[1].offset;
                CHECK(!bad.validLookup());
                child=g.sampleTables[0];
                child.constantParent=false;
                CHECK(!bad.validLookup());
                child=g.sampleTables[0];
            }
            child.parent=child.index;
            CHECK(!bad.validLookup());
            child=g.sampleTables[0];
            child.bytes-=8;
            CHECK(!bad.validLookup());
            child=g.sampleTables[0];
            child.offset+=4;
            CHECK(!bad.validLookup());
        }
        CHECK(binaries.size()==12 && lib->graphicsCacheHits()==(warm ? 12u : 0u));
    }
    CHECK([fm removeItemAtPath:dir error:&failure]);
    puts("PASS 12 graphics cache reopens and identical IR3, rejected writable, cyclic, short and unaligned tables");
}

void directSamples(id<MTLDevice> device,id<MTLLibrary> lib,Trace *trace)
{
    auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
        width:32 height:32 mipmapped:NO];
    desc.storageMode=MTLStorageModeShared;
    desc.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
    auto color=[device newTextureWithDescriptor:desc];
    auto sampler=[device newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
    auto queue=[device newCommandQueue];
    CHECK(color && sampler && queue);
    for (unsigned i=0;i<(trace ? 9u : 4u);++i) @autoreleasepool {
        const bool valid=i<4, cube=i==2 || i==3 || i==6, array=i==3;
        auto name=array ? @"directCubeArray" : cube ? @"directCube" : @"directImage";
        auto vs=[lib newFunctionWithName:name],fs=[lib newFunctionWithName:@"materialColor"];
        auto pd=[MTLRenderPipelineDescriptor new];
        pd.colorAttachments[0].pixelFormat=color.pixelFormat;
        NSError *error=nil;
        id<MTLRenderPipelineState> pipeline;
        if (trace) pipeline=(id)[(xMetalDevice *)device newRenderPipelineStateWithDescriptor:pd
             vertexFunction:(id)vs fragmentFunction:(id)fs error:&error];
        else {
            pd.vertexFunction=vs;
            pd.fragmentFunction=fs;
            pipeline=[device newRenderPipelineStateWithDescriptor:pd error:&error];
        }
        if (error) NSLog(@"%@ %@",name,error);
        CHECK(pipeline && !error);
        auto t=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:i==0 ? MTLPixelFormatR8Unorm :
               i==1 ? MTLPixelFormatB5G6R5Unorm : MTLPixelFormatRGBA8Unorm width:8 height:8 mipmapped:NO];
        t.storageMode=MTLStorageModeShared;
        t.usage=i==7 ? MTLTextureUsageShaderWrite : MTLTextureUsageShaderRead;
        if (i==2 || i==5) t.textureType=MTLTextureTypeCube;
        if (array) { t.textureType=MTLTextureTypeCubeArray; t.arrayLength=2; }
        auto src=i==4 ? color : [device newTextureWithDescriptor:t];
        CHECK(src);
        if (!trace) {
            std::array<uint8_t,8*8*4> bytes{};
            const unsigned stride=i==0 ? 1 : i==1 ? 2 : 4;
            for(unsigned layer=0;layer<(array ? 12u : cube ? 6u : 1u);++layer) {
                const bool chosen=layer==(array ? 6u : 0u);
                for (unsigned p=0;p<64;++p) {
                    auto *dst=bytes.data()+p*stride;
                    dst[0]=i==0 ? 255 : i==1 ? 0 : chosen ? 255 : 0;
                    if (i==1) dst[1]=0xf8;
                    if (stride==4) dst[3]=255;
                }
                [src replaceRegion:MTLRegionMake2D(0,0,8,8) mipmapLevel:0 slice:layer withBytes:bytes.data()
                    bytesPerRow:8*stride bytesPerImage:0];
            }
        }
        auto cmd=[queue commandBuffer];
        auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].loadAction=MTLLoadActionClear;
        pass.colorAttachments[0].storeAction=MTLStoreActionStore;
        id<MTLRenderCommandEncoder> draw=nil;
        auto previous=trace ? trace->draws : 0;
        if (trace) {
            trace->vertex=true;
            trace->base=0;
            trace->instances=1;
            trace->bank=false;
            trace->samples={[(xMetalTexture *)src backing]->gpuAddress()};
            trace->samplers.clear();
            sm8850gpu::draw::FragmentSampler state{};
            std::array<uint32_t,4> packed{};
            CHECK(fragmentSampler((xMetalDevice *)device,(xMetalSamplerState *)sampler,3,state) &&
                  sm8850gpu::draw::detail::sampledSampler(state,packed.data()));
            trace->samplers.push_back(packed);
            draw=(id)[(xMetalCommandBuffer *)cmd renderCommandEncoderWithDescriptor:pass colorTexture:(id)color];
        } else {
            pass.colorAttachments[0].texture=color;
            draw=[cmd renderCommandEncoderWithDescriptor:pass];
        }
        CHECK(draw);
        [draw setRenderPipelineState:pipeline];
        [draw setVertexTexture:src atIndex:5];
        if (i==8) [draw setVertexTexture:nil atIndex:5];
        [draw setVertexSamplerState:sampler atIndex:3];
        [draw drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [draw endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        if (valid && cmd.error) NSLog(@"direct %u %@",i,cmd.error);
        if (trace) {
            CHECK(cmd.status==(valid ? MTLCommandBufferStatusCompleted : MTLCommandBufferStatusError));
            CHECK(bool([(xMetalCommandBuffer *)cmd submittedFence])==valid && trace->draws==previous+valid);
        } else {
            CHECK(cmd.status==MTLCommandBufferStatusCompleted);
            std::array<uint32_t,32*32> pixels{};
            [color getBytes:pixels.data() bytesPerRow:128 fromRegion:MTLRegionMake2D(0,0,32,32) mipmapLevel:0];
            for(auto v:pixels) CHECK(v==0xff0000ffu);
        }
    }
    puts(trace ? "PASS 4 direct VS PM4 draws, R8/565/Cube/CubeArray, 5 alias/shape/usage/unbound rejects" :
                 "PASS Apple 4 direct VS draws, R8/565/Cube/CubeArray, 4096 pixels");
}

void suite(id<MTLDevice> d,NSString *path,Trace *trace,TimelineChannel *wire)
{
    NSError *error=nil;
    auto lib=[d newLibraryWithURL:[NSURL fileURLWithPath:path] error:&error];
    CHECK(lib && !error);
    for (NSString *name in @[@"materialSample",@"materialSampleVertex",@"materialPair",@"materialLayers",
                              @"materialLayersVertex",@"materialGrid",@"materialGridVertex"]) {
        for (auto t:{Normal,LatePointer,LateTexture,LateSampler,Inline})
            if (trace || t!=Inline || ![name isEqual:@"materialSample"])
                @autoreleasepool { run(d,lib,name,t,trace,wire); }
        if (trace) for (auto t:{Resident,NoChild,MissingTexture,WrongStage,WrongTextureStage,WriteOnly,BadPointer,Unaligned,
                               ShortChild,BadTexture,BadSampler,WrongUsage,RenderTarget,ShortParent,LateFailure})
            @autoreleasepool { run(d,lib,name,t,trace,wire); }
    }
    if (wire) wire->host.allowPrivateBuffers=true;
    for (NSString *name in @[@"materialSample",@"materialSampleVertex"]) run(d,lib,name,Private,trace,wire);
    if (trace) CHECK(trace->draws==43 && trace->copies==38);
    directSamples(d,lib,trace);
    if (!trace) {
        puts("PASS Apple 36 nested VS/FS draws and 36864 filtered pixels, private parents and children");
        return;
    }
    puts("PASS A840 43 nested VS/FS PM4 draws, 7 residency sets, 38 copies, 99 rejected bindings");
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
        channel->allow(128);
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto device=[[xMetalDevice alloc] initWithSession:session];
        suite((id)device,@(argv[1]),&trace,wire);
    }
}
