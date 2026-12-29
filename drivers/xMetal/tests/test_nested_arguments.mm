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
@interface xMetalDevice (NestedArgumentsTest)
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
                if (samples.empty()) {
                    CHECK(!regs.at(0xa9ba) && samplers.empty());
                    ++launches;
                    i+=n;
                    continue;
                }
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

enum Trial { Normal, LatePointer, LateTexture, LateSampler, Private, NoChild, MissingTexture, WriteOnly, BadPointer,
             Unaligned, ShortChild, BadTexture, BadSampler, WrongUsage, Overlap, LateFailure, ReadOnlyImage };
void run(id<MTLDevice> device,id<MTLLibrary> lib,NSString *name,Trial trial,Trace *trace,TimelineChannel *wire)
{
    const bool pair=[name isEqual:@"nestedPair"], array=[name isEqual:@"nestedLayers"];
    const bool material=[name isEqual:@"nestedSample"];
    const auto index=material ? 3u : 1u;
    const unsigned childCount=pair ? 2u : 1u, textureCount=array ? 3u : childCount;
    const bool valid=trial<=Private, late=(trial!=Normal && trial<=LateSampler) || trial==LateFailure;
    const unsigned transfers=trial==Private ? 5u : unsigned(late);
    const unsigned before=wire ? wire->snapshot().submissions : 0;
    const unsigned dispatches=trace ? trace->launches : 0, copies=trace ? trace->copies : 0;
    NSError *error=nil;
    auto fn=[lib newFunctionWithName:name];
    auto pipeline=[device newComputePipelineStateWithFunction:fn error:&error];
    if (error) NSLog(@"%@ %@",name,error);
    auto queue=[device newCommandQueue];
    auto cmd=[queue commandBuffer];
    CHECK(fn && pipeline && !error && queue && cmd);
    auto buffer=[&](unsigned bytes) { return [device newBufferWithLength:bytes options:MTLResourceStorageModeShared]; };
    auto root=buffer(128), dst=buffer(288);
    std::memset(dst.contents,0xff,dst.length);
    auto parent=[fn newArgumentEncoderWithBufferIndex:index];
    CHECK(root && dst && parent && parent.encodedLength==(material || pair ? 16u : 8u));
    [parent setArgumentBuffer:root offset:16];
    auto descriptor=[MTLSamplerDescriptor new];
    descriptor.supportArgumentBuffers=YES;
    __attribute__((objc_precise_lifetime)) id<MTLSamplerState> nearest=[device newSamplerStateWithDescriptor:descriptor];
    descriptor.minFilter=descriptor.magFilter=MTLSamplerMinMagFilterLinear;
    __attribute__((objc_precise_lifetime)) id<MTLSamplerState> linear=[device newSamplerStateWithDescriptor:descriptor];
    CHECK(nearest && linear);
    if (trace) {
        trace->buffers={root.gpuAddress+16,dst.gpuAddress+16};
        trace->samples.clear();
        trace->samplers.clear();
    }
    auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
             width:32 height:16 mipmapped:NO];
    desc.storageMode=MTLStorageModeShared;
    desc.usage=trial==WrongUsage ? MTLTextureUsageShaderWrite : MTLTextureUsageShaderRead;
    id<MTLTexture> textures[3]{};
    for (unsigned i=0;i<textureCount;++i) {
        auto texture=textures[i]=[device newTextureWithDescriptor:desc];
        CHECK(texture);
        if (trace) trace->samples.push_back([(xMetalTexture *)texture backing]->gpuAddress());
        else {
            std::array<uint8_t,32*16*4> pixels;
            pixels.fill(32u*(i+1));
            [texture replaceRegion:MTLRegionMake2D(0,0,32,16) mipmapLevel:0 withBytes:pixels.data() bytesPerRow:128];
        }
    }
    id<MTLBuffer> children[2]{};
    for (unsigned i=0;i<childCount;++i) {
        auto field=material ? 5u : i;
        auto child=[parent newArgumentEncoderForBufferAtIndex:field];
        CHECK(child && child.encodedLength==(array ? 40u : 16u));
        auto row=children[i]=(trial==Overlap ? dst : buffer(128));
        CHECK(row);
        [parent setBuffer:row offset:16 atIndex:field];
        [child setArgumentBuffer:row offset:16];
        if (trace) trace->buffers.push_back(row.gpuAddress+16);
        for (unsigned t=0;t<(array ? 3u : 1u);++t)
            [child setTexture:textures[i+t] atIndex:array ? 4+t : 3];
        for (unsigned s=0;s<(array ? 2u : 1u);++s) {
            const bool filtered=i+s!=0;
            [child setSamplerState:filtered ? linear : nearest atIndex:array ? 11+s : 9];
            if (trace) trace->samplers.push_back({0x1242u|(filtered ? 0x14u : 0u),64u|(uint32_t(filtered)<<29),0,0});
        }
    }
    auto *address=static_cast<uint64_t *>(root.contents)+(material || pair ? 3 : 2);
    auto last=children[childCount-1];
    auto *tokens=static_cast<uint64_t *>(last.contents)+2;
    CHECK(*address==last.gpuAddress+16);
    if (trial==BadPointer) *address=0;
    if (trial==Unaligned) *address+=4;
    if (trial==ShortChild) *address=last.gpuAddress+last.length-8;
    if (trial==BadTexture) tokens[array ? 2 : 0]=nearest.gpuResourceID._impl;
    if (trial==BadSampler) tokens[array ? 4 : 1]=textures[0].gpuResourceID._impl;
    if (late) {
        auto target=trial==LatePointer ? root : last;
        const auto at=trial==LatePointer ? (material || pair ? 24u : 16u) :
            trial==LateSampler ? (array ? 48u : 24u) : (array ? 32u : 16u);
        auto *slot=static_cast<uint8_t *>(target.contents)+at;
        auto upload=[device newBufferWithBytes:slot length:8 options:MTLResourceStorageModeShared];
        // Only a partial overwrite prevents the batch builder from
        // forwarding the source directly. Require retirement and rejection.
        if (trial==LateFailure) *static_cast<uint32_t *>(upload.contents)^=UINT32_MAX;
        else std::memset(slot,0,8);
        auto blit=[cmd blitCommandEncoder];
        [blit copyFromBuffer:upload sourceOffset:0 toBuffer:target destinationOffset:at size:trial==LateFailure ? 4 : 8];
        [blit endEncoding];
    }
    if (trial==Private) {
        // Upload and retire both tables before consuming them. Each input
        // (pointer, texture and sampler) needs a private readback on xMetal.
        auto upload=[&](id<MTLBuffer> src) {
            auto gpu=[device newBufferWithLength:src.length options:MTLResourceStorageModePrivate];
            CHECK(gpu && gpu.storageMode==MTLStorageModePrivate);
            auto update=[queue commandBuffer];
            auto blit=[update blitCommandEncoder];
            [blit copyFromBuffer:src sourceOffset:0 toBuffer:gpu destinationOffset:0 size:src.length];
            [blit endEncoding];
            [update commit];
            [update waitUntilCompleted];
            CHECK(update.status==MTLCommandBufferStatusCompleted);
            return gpu;
        };
        children[0]=upload(children[0]);
        [parent setBuffer:children[0] offset:16 atIndex:5];
        root=upload(root);
        if (trace) trace->buffers={root.gpuAddress+16,dst.gpuAddress+16,children[0].gpuAddress+16};
    }
    auto cs=[cmd computeCommandEncoder];
    [cs setComputePipelineState:pipeline];
    [cs setBuffer:root offset:16 atIndex:index];
    [cs setBuffer:dst offset:16 atIndex:0];
    for (unsigned i=0;i<childCount;++i)
        if (trial!=NoChild || i+1!=childCount)
            [cs useResource:children[i] usage:trial==WriteOnly ? MTLResourceUsageWrite : MTLResourceUsageRead];
    for (unsigned i=0;i<textureCount;++i)
        if (trial!=MissingTexture || i+1!=textureCount)
            [cs useResource:textures[i] usage:MTLResourceUsageRead];
    [cs dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(16,1,1)];
    [cs endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    if (valid && cmd.error) NSLog(@"%@ nested dispatch %@",name,cmd.error);
    CHECK(cmd.status==(valid ? MTLCommandBufferStatusCompleted : MTLCommandBufferStatusError));
    if (trace) {
        if (trace->launches!=dispatches+unsigned(valid) || trace->copies!=copies+transfers)
            NSLog(@"%@ trial %d dispatch %u copy %u",name,trial,trace->launches-dispatches,trace->copies-copies);
        CHECK(trace->launches==dispatches+unsigned(valid) && trace->copies==copies+transfers);
        CHECK(wire->snapshot().submissions==before+unsigned(valid)+transfers);
    } else {
        auto *values=static_cast<float *>(dst.contents)+4;
        for (unsigned i=0;i<16;++i) for (unsigned j=0;j<4;++j) {
            float expected=32.f*(pair ? 3u : array ? 1u+i%3 : 1u)/255.f;
            CHECK(std::abs(values[4*i+j]-expected)<0.0001f);
        }
    }
}

void writer(id<MTLDevice> d,id<MTLLibrary> lib,bool constant,Trial trial,Trace *trace,TimelineChannel *wire)
{
    const bool late=trial==LatePointer || trial==LateTexture || trial==LateFailure;
    const bool valid=trial==Normal || trial==LatePointer || trial==LateTexture;
    const auto before=trace ? trace->launches : 0, copies=trace ? trace->copies : 0;
    const auto submissions=wire ? wire->snapshot().submissions : 0;
    auto fn=[lib newFunctionWithName:constant ? @"nestedWriteConst" : @"nestedWrite"];
    NSError *error=nil;
    auto pso=[d newComputePipelineStateWithFunction:fn error:&error];
    auto queue=[d newCommandQueue];
    auto cmd=[queue commandBuffer];
    auto buffer=[&] { return [d newBufferWithLength:288 options:MTLResourceStorageModeShared]; };
    auto root=buffer(), out=buffer(), child=trial==Overlap ? out : buffer();
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
             width:32 height:16 mipmapped:NO];
    td.storageMode=MTLStorageModeShared;
    td.usage=trial==WrongUsage ? MTLTextureUsageShaderRead : MTLTextureUsageShaderWrite;
    auto tex=[d newTextureWithDescriptor:td];
    CHECK(fn && pso && !error && queue && cmd && root && out && child && tex);
    std::memset(out.contents,0xff,out.length);
    const unsigned binding=constant ? 4 : 1;
    auto parent=[fn newArgumentEncoderWithBufferIndex:binding];
    auto leaf=[parent newArgumentEncoderForBufferAtIndex:0];
    CHECK(parent && leaf && parent.encodedLength==8 && leaf.encodedLength==8);
    [parent setArgumentBuffer:root offset:16];
    [parent setBuffer:child offset:16 atIndex:0];
    [leaf setArgumentBuffer:child offset:16];
    [leaf setTexture:tex atIndex:0];
    auto *address=static_cast<uint64_t *>(root.contents)+2;
    auto *image=static_cast<uint64_t *>(child.contents)+2;
    CHECK(*address==child.gpuAddress+16 && *image==tex.gpuResourceID._impl);
    if (trial==BadPointer) *address=0;
    if (trial==Unaligned) *address+=4;
    if (trial==ShortChild) *address=child.gpuAddress+child.length;
    __attribute__((objc_precise_lifetime)) id<MTLSamplerState> bad=nil;
    if (trial==BadTexture) {
        auto desc=[MTLSamplerDescriptor new];
        desc.supportArgumentBuffers=YES;
        bad=[d newSamplerStateWithDescriptor:desc];
        CHECK(bad);
        *image=bad.gpuResourceID._impl;
    }
    std::array<uint8_t,32*16*4> pixels{};
    if (trace) {
        trace->buffers={root.gpuAddress+16};
        if (constant) trace->buffers.push_back(out.gpuAddress+16);
        trace->buffers.push_back(child.gpuAddress+16);
        trace->buffers.push_back([(xMetalTexture *)tex backing]->gpuAddress());
        trace->samples.clear();
        trace->samplers.clear();
    } else [tex replaceRegion:MTLRegionMake2D(0,0,32,16) mipmapLevel:0 withBytes:pixels.data() bytesPerRow:128];
    if (late) {
        auto *slot=trial==LatePointer ? address : image;
        auto upload=[d newBufferWithBytes:slot length:8 options:MTLResourceStorageModeShared];
        if (trial==LateFailure) *static_cast<uint32_t *>(upload.contents)^=UINT32_MAX;
        else *slot=0;
        auto blit=[cmd blitCommandEncoder];
        [blit copyFromBuffer:upload sourceOffset:0 toBuffer:trial==LatePointer ? root : child
              destinationOffset:16 size:trial==LateFailure ? 4 : 8];
        [blit endEncoding];
    }
    auto cs=[cmd computeCommandEncoder];
    [cs setComputePipelineState:pso];
    [cs setBuffer:root offset:16 atIndex:binding];
    if (constant) [cs setBuffer:out offset:16 atIndex:0];
    if (trial!=NoChild) [cs useResource:child usage:trial==WriteOnly ? MTLResourceUsageWrite : MTLResourceUsageRead];
    if (trial!=MissingTexture) [cs useResource:tex usage:trial==ReadOnlyImage ? MTLResourceUsageRead : MTLResourceUsageWrite];
    [cs dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(16,1,1)];
    [cs endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    if (valid && cmd.error) NSLog(@"nested writer %d trial %d %@",constant,trial,cmd.error);
    CHECK(cmd.status==(valid ? MTLCommandBufferStatusCompleted : MTLCommandBufferStatusError));
    if (trace) {
        CHECK(trace->launches==before+unsigned(valid) && trace->copies==copies+unsigned(late));
        CHECK(wire->snapshot().submissions==submissions+unsigned(valid)+unsigned(late));
    } else {
        [tex getBytes:pixels.data() bytesPerRow:128 fromRegion:MTLRegionMake2D(0,0,32,16) mipmapLevel:0];
        for (unsigned i=0;i<pixels.size();++i)
            CHECK(pixels[i]==(i<64 && (!constant || (i&1)) ? 255 : 0));
        auto *values=static_cast<float *>(out.contents);
        if (constant) for (unsigned i=0;i<64;++i) CHECK(values[4+i]==float(i/4));
        for (unsigned i=0;i<4;++i) CHECK(std::isnan(values[i]) && std::isnan(values[68+i]));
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
        auto lib=xmetal::air::Library::open(static_cast<const uint8_t *>(data.bytes),data.length,error);
        CHECK(lib && lib->enableGraphicsCache(dir.fileSystemRepresentation));
        for (auto name:{"nestedSample","nestedConst","nestedLayers","nestedPair"}) {
            auto shader=lib->compileGeneralCompute(XMETAL_A840_CHIP_ID,name,{},{16,1,1},64,{},{},false,error);
            CHECK(shader && sm8850gpu::compute::supportsGeneralCompute(*shader));
            const auto &bin=shader->binary();
            const auto &g=shader->generalCompute();
            const bool pair=!std::strcmp(name,"nestedPair"), layers=!std::strcmp(name,"nestedLayers");
            CHECK(bin.code && bin.code_bytes && !(bin.code_bytes%4) && bin.buffers_written==2);
            CHECK(g.buffers.size()==(pair ? 4u : 3u) && g.samples.size()==(pair ? 2u : layers ? 3u : 1u) &&
                  g.samplers.size()==(pair || layers ? 2u : 1u));
            auto &bytes=binaries[name];
            if (warm) CHECK(bytes.size()*4==bin.code_bytes && !std::memcmp(bytes.data(),bin.code,bin.code_bytes));
            else bytes.assign(bin.code,bin.code+bin.code_bytes/4);
            for (unsigned i=2;i<g.buffers.size();++i) {
                const auto &v=g.buffers[i];
                CHECK(v.argumentBuffer==g.buffers.front().index && v.argumentOffset==(!std::strcmp(name,"nestedSample") ? 8u : (i-2)*8u) &&
                      !v.constantBuffer && v.read && !v.write && v.alignment==8 && v.minimumBytes==(layers ? 40u : 16u));
                CHECK(g.samples[i-2].argumentBuffer==v.index && g.samplers[i-2].argumentBuffer==v.index);
            }
            auto bad=g;
            auto &child=bad.buffers[2];
            child.write=true;
            CHECK(!bad.validSampleSource(bad.samples.front()) && !bad.validSamplerSource(bad.samplers.front()));
            child.write=false;
            child.argumentBuffer=child.index;
            CHECK(!bad.validBufferSource(child) && !bad.validSampleSource(bad.samples.front()));
            child=g.buffers[2];
            child.minimumBytes=8;
            CHECK(!bad.validSamplerSource(bad.samplers.front()));
        }
        std::array<xmetal::air::TextureFormat,128> formats{};
        formats[0]=xmetal::air::TextureFormat::RGBA8Unorm;
        for (auto name:{"nestedWrite","nestedWriteConst"}) {
            auto shader=lib->compileGeneralCompute(XMETAL_A840_CHIP_ID,name,{},{16,1,1},64,formats,{},false,error);
            CHECK(shader && sm8850gpu::compute::supportsGeneralCompute(*shader));
            const auto &bin=shader->binary();
            auto &bytes=binaries[name];
            CHECK(bin.code && bin.code_bytes && !(bin.code_bytes%4));
            if (warm) CHECK(bytes.size()*4==bin.code_bytes && !std::memcmp(bytes.data(),bin.code,bin.code_bytes));
            else bytes.assign(bin.code,bin.code+bin.code_bytes/4);
            auto g=shader->generalCompute();
            CHECK(g.storages.size()==1 && g.buffers.size()==(!std::strcmp(name,"nestedWrite") ? 2u : 3u));
            auto &cell=g.buffers.back();
            auto &image=g.storages.front();
            CHECK(g.validStorageSource(image) && image.argumentBuffer==cell.index && image.write && !image.read);
            cell.write=true;
            CHECK(!g.validStorageSource(image));
            cell.write=false;
            image.argumentOffset=8;
            CHECK(!g.validStorageSource(image));
            image.argumentOffset=0;
            cell.argumentBuffer=cell.index;
            CHECK(!g.validStorageSource(image));
        }
        for (auto name:{"nestedWriteOffset","nestedWriteField"})
            CHECK(!lib->compileGeneralCompute(XMETAL_A840_CHIP_ID,name,{},{16,1,1},64,formats,{},false,error));
        CHECK(lib->graphicsCacheHits()==(warm ? 6u : 0u));
    }
    CHECK([fm removeItemAtPath:dir error:&failure]);
    puts("PASS 6 reloaded nested layouts, byte-identical IR3 and rejection of writable, cyclic and short tables");
}

void suite(id<MTLDevice> d,NSString *path,Trace *trace,TimelineChannel *wire)
{
    NSError *error=nil;
    auto lib=[d newLibraryWithURL:[NSURL fileURLWithPath:path] error:&error];
    CHECK(lib && !error);
    for (NSString *name in @[@"nestedSample",@"nestedConst",@"nestedLayers",@"nestedPair"]) {
        for (auto t:{Normal,LatePointer,LateTexture,LateSampler})
            @autoreleasepool { run(d,lib,name,t,trace,wire); }
        if (trace) for (auto t:{NoChild,MissingTexture,WriteOnly,BadPointer,Unaligned,ShortChild,
                              BadTexture,BadSampler,WrongUsage,Overlap,LateFailure})
            @autoreleasepool { run(d,lib,name,t,trace,wire); }
    }
    if (wire) wire->host.allowPrivateBuffers=true;
    run(d,lib,@"nestedSample",Private,trace,wire);
    if (trace) CHECK(trace->launches==17 && trace->copies==21);
    for (bool constant:{false,true}) {
        for (auto t:{Normal,LatePointer,LateTexture})
            @autoreleasepool { writer(d,lib,constant,t,trace,wire); }
        if (trace) for (auto t:{NoChild,MissingTexture,ReadOnlyImage,WriteOnly,BadPointer,Unaligned,
                               ShortChild,BadTexture,WrongUsage,LateFailure})
            @autoreleasepool { writer(d,lib,constant,t,trace,wire); }
    }
    if (!trace) {
        puts("PASS Apple 17 nested material dispatches, 1088 filtered output components and private parent/child");
        puts("PASS Apple 6 nested image writers, 96 RGBA writes with untouched borders, 48 float4 results");
        return;
    }
    writer(d,lib,true,Overlap,trace,wire);
    CHECK(trace->launches==23 && trace->copies==27);
    puts("PASS A840 nested material, 17 PM4 dispatches, 21 copies and 44 rejected bindings");
    puts("PASS A840 nested image writers, 6 PM4 dispatches, 6 copies, 21 rejected bindings and two rejected kernels");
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
        channel->allow(64);
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto device=[[xMetalDevice alloc] initWithSession:session];
        suite((id)device,@(argv[1]),&trace,wire);
    }
}
