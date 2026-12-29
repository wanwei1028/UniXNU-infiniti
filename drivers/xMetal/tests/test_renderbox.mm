// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalRender.h"
#import "../RecordedWork.hpp"
#import "../System/LibraryFiles.h"
#include "../NativeTransformed.hpp"
#include "TimelineChannel.hpp"
#include <set>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalLibrary (Testing)
- (const xmetal::air::Library *)catalog;
@end
@interface xMetalRenderPipelineState (Testing)
- (const xmetal::air::Shader *)vertex;
- (const xmetal::air::Shader *)fragment;
@end

namespace {
constexpr uint32_t stateKey[]={4096,0,0,80};

void archiveFunctions(id<MTLLibrary> lib,id<MTLBinaryArchive> archive)
{
    CHECK(archive && archive.device==lib.device);
    auto request=[MTLFunctionDescriptor functionDescriptor];
    request.name=@"primitive__vertex";
    request.options=MTLFunctionOptionFailOnBinaryArchiveMiss;
    request.binaryArchives=@[archive];
    auto check=[&](MTLFunctionType stage,bool miss) {
        NSError *error=nil;
        auto fn=[lib newFunctionWithDescriptor:request error:&error];
        if (miss) CHECK(!fn && [error.domain isEqual:MTLLibraryErrorDomain] && error.code==MTLLibraryErrorFunctionNotFound);
        else CHECK(fn && !error && fn.functionType==stage && fn.options==request.options &&
                   [fn.name isEqual:request.specializedName ?: request.name]);
    };
    check(MTLFunctionTypeVertex,false);
    request.specializedName=request.name;
    check(MTLFunctionTypeVertex,false);
    request.specializedName=@"va3ba20";
    check(MTLFunctionTypeVertex,true);
    auto values=[MTLFunctionConstantValues new];
    [values setConstantValue:stateKey type:MTLDataTypeUInt4 atIndex:0];
    request.name=@"primitive_color_fragment";
    request.specializedName=nil;
    request.constantValues=values;
    check(MTLFunctionTypeFragment,true);
    request.specializedName=@"fa3ba20";
    check(MTLFunctionTypeFragment,true);
    request.binaryArchives=nil;
    check(MTLFunctionTypeFragment,false);
    request.binaryArchives=@[];
    check(MTLFunctionTypeFragment,false);
    request.options=MTLFunctionOptionNone;
    request.binaryArchives=@[archive];
    check(MTLFunctionTypeFragment,false);
    std::printf("PASS %s RenderBox archive, 5 functions and 3 strict specialization misses\n",lib.device.name.UTF8String);
}

void metadataArchives(id<MTLLibrary> library,NSString *directory,NSString *cache)
{
    auto device=library.device;
    auto descriptor=[MTLBinaryArchiveDescriptor new];
    NSError *error=nil;
    auto check=[&](NSString *path,NSArray<NSString *> *expected) {
        descriptor.url=[NSURL fileURLWithPath:path];
        CHECK(![device newLibraryWithURL:descriptor.url error:&error] &&
              [error.domain isEqual:MTLLibraryErrorDomain] && error.code==MTLLibraryErrorCompileFailure);
        auto archive=[device newBinaryArchiveWithDescriptor:descriptor error:&error];
        CHECK(archive && !error && archive.device==device);
        CHECK([xMetalArchiveEntries(descriptor.url) isEqual:expected]);
        if (cache) {
            descriptor.url=[NSURL fileURLWithPath:[cache stringByAppendingPathComponent:@"metadata.bin"]];
            CHECK([archive serializeToURL:descriptor.url error:&error] && !error);
            CHECK([xMetalArchiveEntries(descriptor.url) isEqual:expected]);
            CHECK([device newBinaryArchiveWithDescriptor:descriptor error:&error] && !error);
        }
        std::printf("PASS %s binary archive %zu modules, no executable AIR\n",path.UTF8String,size_t(expected.count));
        return archive;
    };
    auto root=[directory stringByDeletingLastPathComponent];
    auto canvas=[root stringByAppendingPathComponent:@"AgentCanvasUICore.framework/binary.metallib"];
    auto icon=[root stringByAppendingPathComponent:@"IconRendering.framework/binary.metallib"];
    if ([NSFileManager.defaultManager fileExistsAtPath:canvas])
        check(canvas,@[@"whip_warp_v1",@"whip_alpha_v1"]);
    if ([NSFileManager.defaultManager fileExistsAtPath:icon])
        check(icon,@[@"sdfFill_v1",@"glow_v1",@"clampToEdges_v1",@"shapeAwareGradientMask_v1",@"clampedPlusL_v1",
                     @"simplifiedShapeAwareGradientMask_v1",@"glassHighlight_v1"]);
    auto path=[directory stringByAppendingPathComponent:@"archive.metallib"];
    if (![NSFileManager.defaultManager fileExistsAtPath:path]) return;
    NSString *glass=@"__glassBackground_v1_1", *displace=@"__displacementMap_v1_1";
    auto renderBox=check(path,@[glass,glass,@"fba15dhmha4",@"distanceGradient_v1",@"plane__vertex",@"fa16icopa4",glass,
                 @"fba16fmha4",glass,@"fa16jbmpa4",@"fa16obmpa4",displace,@"fa16gempa4",glass,glass,
                 @"fa16bempa4",@"fa16obopa4",@"glassForeground_v1",displace,@"ovalizeGradient_v1",@"fa16kfmpa4",
                 @"fa16gcopa4",@"fa16kcopa4",@"fba15icoha4",@"fa17fmpa4",@"uber_vertex",displace,glass,
                 @"fa16dhmpa4",glass,displace,@"fa16kampa4",@"fa16ofmpa4"]);
    archiveFunctions(library,renderBox);
    if (!cache) return;
    auto data=[NSMutableData dataWithContentsOfFile:path];
    descriptor.url=[NSURL fileURLWithPath:[cache stringByAppendingPathComponent:@"invalid.bin"]];
    auto reject=[&] {
        CHECK([data writeToURL:descriptor.url atomically:YES]);
        CHECK(![device newBinaryArchiveWithDescriptor:descriptor error:&error] &&
              [error.domain isEqual:MTLBinaryArchiveDomain] && error.code==MTLBinaryArchiveErrorInvalidFile);
    };
    for (NSString *tag in @[@"AIR_METALLIB",@"AIR_MODULE",@"MTLB",@"UUID",@"OFFT",@"ALIS",@"SPCI",@"AIRC"]) {
        auto pos=[data rangeOfData:[tag dataUsingEncoding:NSASCIIStringEncoding] options:0 range:NSMakeRange(0,data.length)];
        CHECK(pos.location!=NSNotFound);
        auto bytes=static_cast<uint8_t *>(data.mutableBytes);
        size_t offset=pos.location;
        if ([tag hasPrefix:@"AIR_"]) {
            uint64_t note,table;
            CHECK(offset+24<=data.length);
            std::memcpy(&note,bytes+offset+16,8);
            CHECK(note<=data.length-8);
            std::memcpy(&table,bytes+note,8);
            CHECK(table<=data.length-40);
            offset=table+([tag isEqual:@"AIR_MODULE"] ? 32 : 16);
        } else if ([tag isEqual:@"MTLB"]) offset+=10;
        else if ([tag isEqual:@"OFFT"]) offset+=22;
        else if (![tag isEqual:@"AIRC"]) offset+=6;
        CHECK(offset<data.length);
        bytes[offset]^=0x80;
        reject();
        bytes[offset]^=0x80;
    }
    data.length-=1;
    reject();
    CHECK([NSFileManager.defaultManager removeItemAtURL:descriptor.url error:&error]);
    std::puts("PASS rejected 8 corrupt archive records and truncation");
}

struct Capture {
    std::map<unsigned,uint32_t> state;
    std::vector<std::pair<uint64_t,uint64_t>> programs;
    bool tiled=false,compressed=false,feedback=false,linkedCustom=false;
    unsigned vertexTables=0;
    bool pixelLinear=false;
    unsigned stores=0;
    uint64_t destinations[2]{}, loaded=0;
    unsigned resolved=0;
    const uint8_t *lookup=nullptr;
    const uint8_t *mask=nullptr;
    unsigned maskSlot=0;
    void record(HostChannel &host, uint64_t address, size_t count, unsigned depth=0)
    {
        CHECK(depth<3 && count && count<=0xfffff);
        const auto *p=reinterpret_cast<const uint32_t *>(host.translate(address,count*4,1));
        for (size_t i=0;i<count;) {
            auto h=p[i++];
            const unsigned type=h>>28, words=h&(type==4?127:16383);
            CHECK((type==4 || type==7) && i+words<=count);
            if (type==4) {
                for (unsigned j=0;j<words;++j) state[((h>>8)&0x3ffff)+j]=p[i+j];
            } else if (((h>>16)&127)==0x3f) {
                CHECK(words==3);
                record(host,p[i]|(uint64_t(p[i+1])<<32),p[i+2],depth+1);
            } else if (stores && ((h>>16)&127)==0x36 && words==3 && p[i]==(0x3a0000u|(stores<<22))) {
                loaded=p[i+1]|(uint64_t(p[i+2])<<32);
            } else if (((h>>16)&127)==0x38 && stores) {
                auto address=[&](unsigned reg){return state.at(reg)|(uint64_t(state.at(reg+1))<<32);};
                CHECK(!state.at(0xa98b) && !state.at(0x880d) && state.at(0x8230)==8);
                CHECK((state.at(0xab04)>>22)==stores && state.at(0xab09)==stores);
                CHECK(state.at(0xa9a7)==(stores==2 ? 4u : 1u) && loaded && loaded==address(0xab1a));
                CHECK(state.at(0x8089)==1 && state.at(0x8870)==1);
                for (unsigned k=0;k<stores;++k) {
                    const auto *dst=reinterpret_cast<const uint32_t *>(host.translate(loaded+64*k,64,1));
                    CHECK((dst[0]|(uint64_t(dst[1]&0x1ffff)<<32))==destinations[k]);
                    CHECK(dst[2]==(256|(256<<15)) && (dst[3]&255)==(k?24u:98u));
                    CHECK((dst[6]&0xffffff)==(k?512u:2048u)*8);
                    CHECK(!((state.at(0x8820+8*k)|state.at(0xaa04+k))&(15u<<7)));
                    auto *src=reinterpret_cast<const uint32_t *>(host.translate(address(0xa9e4)+64*(k+(stores==2?2:0)),64,1));
                    CHECK((src[0]|(uint64_t(src[1]&0x1ffff)<<32))==address(0x8825+8*k));
                }
                ++resolved;
            } else if (((h>>16)&127)==0x38) {
                if (linkedCustom) {
                    auto addressOf=[&](unsigned reg) { return state.at(reg)|(uint64_t(state.at(reg+1))<<32); };
                    programs.emplace_back(addressOf(0xa81c),addressOf(0xa983));
                    i+=words;
                    continue;
                }
                const unsigned exports=pixelLinear ? 0xf : vertexTables ? 0x30 : 0x3f;
                CHECK(words==3 && p[i+2]==4 && state.at(0xa98b)==exports && state.at(0x880d)==exports);
                tiled=(state.at(0x8800)&0x3ff)!=0;
                compressed=state.at(0x8905)!=0;
                CHECK(compressed==(state.at(0x8908)!=0));
                if (tiled) CHECK(depth && (state.at(0x8800)&0x07ff0000));
                CHECK(((state.at(0x8828)>>7)&15)==(exports>>4) && ((state.at(0xaa05)>>7)&15)==(exports>>4));
                if (vertexTables) {
                    CHECK(state.at(0xa822)==vertexTables);
                    auto base=state.at(0xa8a8)|(uint64_t(state.at(0xa8a9))<<32);
                    for (unsigned k=0;k<vertexTables;++k) {
                        auto *t=reinterpret_cast<const uint32_t *>(host.translate(base+64*k,64,1));
                        CHECK(t[2]==(k?63u:47u) && t[3]==0x158c18);
                    }
                }
                if (pixelLinear) {
                    auto base=state.at(0xa9e0)|(uint64_t(state.at(0xa9e1))<<32);
                    auto *s=reinterpret_cast<const uint32_t *>(host.translate(base,16,1));
                    CHECK(s[0]==0x1256 && s[1]==0x80000000 && !s[2] && !s[3]);
                }
                CHECK(p[i+1]==(state.at(0xa000)?5:1));
                if (p[i+1]==5) CHECK(state.at(0xa090)==0x48320000 && state.at(0xa091)==1);
                if (lookup) {
                    CHECK(state.at(0xa9a7)==2u+unsigned(feedback)+unsigned(mask!=nullptr));
                    const auto table=state.at(0xa9e4)|(uint64_t(state.at(0xa9e5))<<32);
                    const auto *t=reinterpret_cast<const uint32_t *>(host.translate(table,128,1));
                    CHECK(t[2]==(256|(256<<15)) && (t[17]>>17)==12 && t[18]==8192 && t[19]==0x158c18);
                    CHECK(host.translate(t[16]|(uint64_t(t[17]&0x1ffff)<<32),16384,3)==lookup);
                }
                if (mask) {
                    CHECK(state.at(0xa9a7)==maskSlot+1);
                    const auto table=state.at(0xa9e4)|(uint64_t(state.at(0xa9e5))<<32);
                    const auto *t=reinterpret_cast<const uint32_t *>(host.translate(table+64*maskSlot,64,1));
                    CHECK((t[1]>>17)==12 && t[2]==32777 && t[3]==0x158c05 && !t[4]);
                    CHECK(host.translate(t[0]|(uint64_t(t[1]&0x1ffff)<<32),32777,3)==mask);
                }
                if (feedback) {
                    CHECK(state.at(0x8230)==(tiled?0x18:0x8));
                    const auto table=state.at(0xa9e4)|(uint64_t(state.at(0xa9e5))<<32);
                    const auto *tex=reinterpret_cast<const uint32_t *>(host.translate(table+(lookup?128:0),64,1));
                    const auto addr=tex[0]|(uint64_t(tex[1]&0x1ffff)<<32);
                    CHECK((tex[4]&7)==(tiled?2:0) && tex[2]==(256|(256<<15)));
                    CHECK(addr==(tiled?state.at(0x882f):state.at(0x882d)|(uint64_t(state.at(0x882e))<<32)));
                }
                auto addressOf=[&](unsigned reg) { return state.at(reg)|(uint64_t(state.at(reg+1))<<32); };
                programs.emplace_back(addressOf(0xa81c),addressOf(0xa983));
            }
            i+=words;
        }
    }
};
}

int main(int argc,char **argv)
{
    if (argc==3 && !std::strcmp(argv[2],"--apple")) @autoreleasepool {
        id<MTLDevice> device=MTLCreateSystemDefaultDevice();
        NSError *error=nil;
        auto lib=[device newLibraryWithURL:[NSURL fileURLWithPath:@(argv[1])] error:&error];
        CHECK(lib && !error);
        auto archive=[device newBinaryArchiveWithDescriptor:[MTLBinaryArchiveDescriptor new] error:&error];
        CHECK(archive && !error);
        archiveFunctions(lib,archive);
        return 0;
    }
    if (argc!=2 && (argc!=4 || (std::strcmp(argv[3],"cold") && std::strcmp(argv[3],"warm")))) return 2;
    std::shared_ptr<CloseSignal> closed;
    @autoreleasepool {
        Capture capture;
        auto channel=std::make_unique<TimelineChannel>();
        auto *trace=channel.get();
        closed=trace->events.closed;
        trace->host.device.va_size=64u<<20;
        trace->inspect=[&](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
            capture.record(host,ib.iova,ib.bytes/4);
        };
        trace->allow(85);
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto d=[[xMetalDevice alloc] initWithSession:std::move(session)];
        NSError *error=nil;
        auto lib=[d newLibraryWithFile:[NSString stringWithUTF8String:argv[1]] error:&error];
        if (argc==4) CHECK(lib && const_cast<xmetal::air::Library *>(lib.catalog)->enableGraphicsCache(argv[2]));
        auto archiveDescriptor=[MTLBinaryArchiveDescriptor new];
        auto directory=[@(argv[1]) stringByDeletingLastPathComponent];
        archiveDescriptor.url=[NSURL fileURLWithPath:@(argv[1])];
        id<MTLDevice> device=(id)d;
        CHECK(![device newBinaryArchiveWithDescriptor:archiveDescriptor error:&error] &&
              [error.domain isEqual:MTLBinaryArchiveDomain] && error.code==MTLBinaryArchiveErrorInvalidFile);
        metadataArchives((id)lib,directory,argc==4 ? @(argv[2]) : nil);
        archiveDescriptor.url=nil;
        auto archive=[device newBinaryArchiveWithDescriptor:archiveDescriptor error:&error];
        CHECK(archive && !error && archive.device==device);
        if (argc==4) {
            archiveDescriptor.url=[NSURL fileURLWithPath:[@(argv[2]) stringByAppendingPathComponent:@"archive.bin"]];
            CHECK([archive serializeToURL:archiveDescriptor.url error:&error] && !error);
            archive=[device newBinaryArchiveWithDescriptor:archiveDescriptor error:&error];
            CHECK(archive && !error && archive.device==device);
        }
        archiveFunctions((id)lib,archive);
        auto request=[MTLFunctionDescriptor functionDescriptor];
        const bool warm=argc==4 && !std::strcmp(argv[3],"warm");
        if (warm) request.binaryArchives=@[archive];
        auto queue=[d newCommandQueue];
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                               width:256 height:256 mipmapped:NO];
        td.storageMode=MTLStorageModeShared;
        td.usage=MTLTextureUsageShaderRead;
        auto source=[d newTextureWithDescriptor:td];
        auto table=[d newBufferWithLength:16384+16 options:MTLResourceStorageModeShared];
        auto mask=[d newBufferWithLength:32777+12 options:MTLResourceStorageModeShared];
        CHECK(mask);
        auto sampling=[MTLSamplerDescriptor new];
        sampling.lodAverage=YES;
        auto sampler=[d newSamplerStateWithDescriptor:sampling];
        td.usage=MTLTextureUsageRenderTarget;
        auto pass=[xMetalRenderPassDescriptor new];
        pass.loadAction=pass.secondaryLoadAction=MTLLoadActionLoad;
        pass.storeAction=pass.secondaryStoreAction=MTLStoreActionStore;
        CHECK(lib && !error && queue && source && sampler && table);
        MTLFunctionConstantValues *constants=warm ?
            [xMetalFunctionConstantValues new] : [MTLFunctionConstantValues new];
        [constants setConstantValue:stateKey type:MTLDataTypeUInt4 atIndex:0];
        auto pd=[MTLRenderPipelineDescriptor new];
        pd.binaryArchives=request.binaryArchives;
        pd.colorAttachments[0].pixelFormat=pd.colorAttachments[1].pixelFormat=MTLPixelFormatRGBA8Unorm;
        pd.colorAttachments[1].writeMask=MTLColorWriteMaskRed|MTLColorWriteMaskGreen;
        auto live=[NSMutableArray<xMetalRenderPipelineState *> array];
        for (NSArray<NSString *> *names in @[@[@"primitive__vertex",@"primitive_color_fragment"],
                             @[@"accumulator_image_vertex",@"accumulator_image_fragment"],
                             @[@"plane_image_stretch_vertex",@"plane_image_stretch_fragment"],
                             @[@"primitive_image_vertex",@"primitive_image_fragment"],
                             @[@"alpha_effect_vertex",@"alpha_effect_fragment"],
                             @[@"accumulator_gradient_vertex",@"accumulator_color_fragment"],
                             @[@"mask__vertex",@"plane_color_fragment"],
                             @[@"mask__vertex",@"mask_color_fragment"],
                             @[@"mask_gradient_vertex",@"mask_gradient_fragment"],
                             @[@"mask_image_vertex",@"mask_image_fragment"],
                             @[@"mask_image_vertex",@"plane_color_fragment"]]) @autoreleasepool {
            NSString *name=names[0];
            request.name=name;
            request.constantValues=[name hasSuffix:@"_image_vertex"] ? constants : nil;
            request.specializedName=request.constantValues ? @"va3ba20" : nil;
            auto v=[lib newFunctionWithDescriptor:request error:&error];
            if (!v) NSLog(@"%@ %@",name,error);
            CHECK(v && !error);
            request.name=names[1];
            request.specializedName=@"fa3ba20";
            request.constantValues=constants;
            auto f=[lib newFunctionWithDescriptor:request error:&error];
            if (!f) NSLog(@"%@ %@",names[1],error);
            CHECK(f && !error);
            auto pipeline=[d newRenderPipelineStateWithDescriptor:pd vertexFunction:v fragmentFunction:f error:&error];
            if (!pipeline) NSLog(@"%@ %@",name,error);
            CHECK(pipeline && !error);
            [live addObject:pipeline];
            const auto &vs=pipeline.vertex->interpolated(), &fs=pipeline.fragment->interpolated();
            const bool instanced=vs.instanceSource!=UINT32_MAX;
            capture.feedback=[name hasPrefix:@"accumulator_"];
            CHECK(fs.framebufferMask==(capture.feedback?2u:0u));
            const bool lookup=[names[1] containsString:@"_image_"];
            capture.lookup=lookup?static_cast<const uint8_t *>(table.contents)+16:nullptr;
            if (lookup) CHECK(fs.lookupIndex==5 && fs.lookupBytes==16384 && fs.textureIndex==0);
            const bool masked=[names[1] hasPrefix:@"mask_"];
            CHECK(fs.byteBufferIndex==(masked?2u:UINT8_MAX));
            capture.mask=masked?static_cast<const uint8_t *>(mask.contents)+12:nullptr;
            capture.maskSlot=fs.sampleCount()+unsigned(lookup);
            CHECK(instanced==[name hasPrefix:@"mask_"] && fs.sampled()==(lookup || [name hasPrefix:@"alpha_"] ||
                  [names[1] isEqualToString:@"mask_gradient_fragment"]));
            for (auto mode:{xMetalRenderModeSysmem,xMetalRenderModeGmem,xMetalRenderModeGmemCompressed})
            for (unsigned invalid=0;invalid<=(masked?3u:unsigned(instanced || lookup));++invalid) @autoreleasepool {
                td.storageMode=mode==xMetalRenderModeGmemCompressed ? MTLStorageModePrivate : MTLStorageModeShared;
                td.allowGPUOptimizedContents=td.storageMode==MTLStorageModePrivate;
                pass.colorTexture=[d newTextureWithDescriptor:td];
                pass.secondaryColorTexture=[d newTextureWithDescriptor:td];
                pass.executionMode=mode;
                CHECK(pass.colorTexture && pass.secondaryColorTexture);
                auto cmd=[queue commandBuffer];
                auto e=[cmd renderCommandEncoderWithDescriptor:pass];
                CHECK(e);
                [e setRenderPipelineState:pipeline];
                alignas(16) uint8_t bytes[4096]{};
                for (auto u:vs.buffers) [e setVertexBytes:bytes length:u.bytes atIndex:u.index];
                for (auto u:fs.buffers) [e setFragmentBytes:bytes length:u.bytes atIndex:u.index];
                if (fs.sampled()) {
                    [e setFragmentTexture:source atIndex:fs.textureIndex];
                    if (!fs.inlineSampler.enabled) [e setFragmentSamplerState:sampler atIndex:fs.samplerIndex];
                }
                if (instanced) [e setVertexBytes:bytes length:80-(invalid==1) atIndex:vs.instanceSource];
                if (lookup) [e setFragmentBuffer:table offset:16+2*(invalid==1) atIndex:5];
                if (masked && invalid!=2) {
                    [e setFragmentBuffer:mask offset:0 atIndex:2];
                    [e setFragmentBufferOffset:invalid==3 ? 32792 : 12 atIndex:2];
                }
                [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4
                     instanceCount:instanced?5:1];
                if (masked) [e setFragmentBuffer:nil offset:0 atIndex:2];
                [e endEncoding];
                auto before=trace->snapshot().submissions;
                capture.state.clear();
                [cmd commit];
                [cmd waitUntilCompleted];
                if (invalid) {
                    CHECK(cmd.status==MTLCommandBufferStatusError && !cmd.submittedFence &&
                          trace->snapshot().submissions==before);
                } else {
                    if (cmd.error) NSLog(@"%@ %@",name,cmd.error);
                    CHECK(cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence &&
                          trace->snapshot().submissions==before+1 && capture.programs.size()==before+1);
                    CHECK(capture.tiled==(mode!=xMetalRenderModeSysmem));
                    CHECK(capture.compressed==(mode==xMetalRenderModeGmemCompressed));
                    std::printf("PASS host RenderBox %s + %s instances=%u mode=%lu\n",name.UTF8String,
                                [names[1] UTF8String],instanced?5u:1u,static_cast<unsigned long>(mode));
                }
            }
        }
        CHECK(capture.programs.size()==33 && live.count==11);
        const auto primitive=capture.programs[0], feedback=capture.programs[5*3], plane=capture.programs[6*3];
        CHECK(primitive.first!=plane.first && primitive.second!=plane.second &&
              primitive.second!=feedback.second);
        for (unsigned i=0;i<5;++i) @autoreleasepool {
            pass.executionMode=i==0 ? xMetalRenderModeSysmem : i==2 ? xMetalRenderModeGmemCompressed : xMetalRenderModeGmem;
            td.storageMode=i==2 ? MTLStorageModePrivate : MTLStorageModeShared;
            td.allowGPUOptimizedContents=i==2;
            pass.colorTexture=[d newTextureWithDescriptor:td];
            pass.secondaryColorTexture=[d newTextureWithDescriptor:td];
            auto cmd=[queue commandBuffer];
            auto e=[cmd renderCommandEncoderWithDescriptor:pass];
            auto draw=[&](xMetalRenderCommandEncoder *encoder,xMetalRenderPipelineState *pipeline) {
                CHECK(encoder);
                [encoder setRenderPipelineState:pipeline];
                alignas(16) uint8_t bytes[4096]{};
                const auto &v=pipeline.vertex->interpolated();
                for (auto u:v.buffers) [encoder setVertexBytes:bytes length:u.bytes atIndex:u.index];
                for (auto u:pipeline.fragment->interpolated().buffers)
                    [encoder setFragmentBytes:bytes length:u.bytes atIndex:u.index];
                if (v.instanceSource!=UINT32_MAX) [encoder setVertexBytes:bytes length:80 atIndex:v.instanceSource];
                [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4
                         instanceCount:v.instanceSource==UINT32_MAX ? 1 : 5];
            };
            draw(e,live[0]);
            if (i==3) {
                [e endEncoding];
                e=[cmd renderCommandEncoderWithDescriptor:pass];
            }
            draw(e,live[i==4 ? 5 : 6]);
            [e endEncoding];
            const auto before=trace->snapshot().submissions;
            const auto first=capture.programs.size();
            capture.state.clear();
            [cmd commit];
            [cmd waitUntilCompleted];
            const unsigned expectedSubmissions=i==3 ? 2u : 1u;
            CHECK(cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence &&
                  trace->snapshot().submissions==before+expectedSubmissions && capture.programs.size()==first+2);
            CHECK(capture.programs[first]==primitive && capture.programs[first+1]==(i==4 ? feedback : plane));
            if (i==4) CHECK(capture.state.at(0x8230)==0x18);
        }
        std::puts("PASS RenderBox VS/FS switch in one submission across 3 modes, cross-pass split and same-pass fetch switch");
        for (NSString *prefix in @[@"stroke_lines",@"stroke_joins",@"filter_custom",@"uber"]) @autoreleasepool {
            const bool stroke=[prefix hasPrefix:@"stroke_"];
            auto name=[prefix stringByAppendingString:@"_vertex"];
            auto vs=stroke ? [lib newFunctionWithName:name constantValues:constants error:&error] : [lib newFunctionWithName:name];
            auto fs=[lib newFunctionWithName:stroke ? [prefix stringByAppendingString:@"_fragment"] : @"filter_blur_fragment"
                                constantValues:constants error:&error];
            pd.colorAttachments[0].writeMask=stroke ? MTLColorWriteMaskNone : MTLColorWriteMaskAll;
            pd.colorAttachments[1].writeMask=stroke ? MTLColorWriteMaskRed|MTLColorWriteMaskGreen : MTLColorWriteMaskNone;
            auto pipeline=[d newRenderPipelineStateWithDescriptor:pd vertexFunction:vs fragmentFunction:fs error:&error];
            if (!pipeline) NSLog(@"%@ %@",name,error);
            CHECK(pipeline && !error);
            [live addObject:pipeline];
            const auto &v=pipeline.vertex->interpolated();
            const bool uber=[prefix isEqualToString:@"uber"];
            capture.vertexTables=uber ? 2 : unsigned(stroke);
            capture.pixelLinear=!stroke;
            CHECK(v.lookupCount()==capture.vertexTables);
            if (uber) CHECK(v.lookupIndex==1 && v.vertexLookupShift==1 && v.byteBufferIndex==0);
            if (stroke || uber) CHECK(v.bufferElementShift==1 && v.instanceSource==UINT32_MAX);
            for (auto mode:{xMetalRenderModeSysmem,xMetalRenderModeGmem,xMetalRenderModeGmemCompressed})
            for (unsigned invalid=0;invalid<=capture.vertexTables;++invalid) @autoreleasepool {
                td.storageMode=mode==xMetalRenderModeGmemCompressed ? MTLStorageModePrivate : MTLStorageModeShared;
                td.allowGPUOptimizedContents=td.storageMode==MTLStorageModePrivate;
                pass.colorTexture=[d newTextureWithDescriptor:td];
                pass.secondaryColorTexture=[d newTextureWithDescriptor:td];
                pass.executionMode=mode;
                auto cmd=[queue commandBuffer];
                auto e=[cmd renderCommandEncoderWithDescriptor:pass];
                [e setRenderPipelineState:pipeline];
                alignas(16) uint8_t data[256]{};
                for (auto u:v.buffers) [e setVertexBytes:data length:u.bytes atIndex:u.index];
                for (auto u:pipeline.fragment->interpolated().buffers) [e setFragmentBytes:data length:u.bytes atIndex:u.index];
                if (uber) [e setVertexBytes:data length:invalid==1?1:94 atIndex:v.lookupIndex];
                if (stroke || uber) [e setVertexBytes:data length:invalid==(uber?2u:1u)?1:(uber?126:94) atIndex:v.byteBufferIndex];
                if (!stroke) [e setFragmentTexture:source atIndex:0];
                [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                [e endEncoding];
                auto before=trace->snapshot().submissions;
                capture.state.clear();
                [cmd commit];
                [cmd waitUntilCompleted];
                if (cmd.error && !invalid) NSLog(@"%@ %@",name,cmd.error);
                CHECK(trace->snapshot().submissions==before+!invalid);
                CHECK(invalid ? (cmd.error && !cmd.submittedFence) : (!cmd.error && cmd.submittedFence));
            }
        }
        CHECK(trace->snapshot().submissions==51);
        std::puts("PASS RenderBox stroke lines, joins, pixel-linear blur and dual vertex tables in 3 modes");
        auto texture=[&](MTLPixelFormat format,MTLTextureUsage usage) {
            auto t=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:256 height:256 mipmapped:NO];
            t.storageMode=MTLStorageModeShared;
            t.usage=usage;
            auto result=[d newTextureWithDescriptor:t];
            CHECK(result);
            return result;
        };
        auto dst=texture(MTLPixelFormatRGBA16Float,MTLTextureUsageShaderWrite);
        auto packed=texture(MTLPixelFormatR16Uint,MTLTextureUsageShaderWrite);
        capture.destinations[0]=dst.backing->gpuAddress();
        capture.destinations[1]=packed.backing->gpuAddress();
        for (bool dual:{false,true}) @autoreleasepool {
            const uint32_t resolveState[]={4096,0,dual?8192u:0u,48};
            [constants setConstantValue:resolveState type:MTLDataTypeUInt4 atIndex:0];
            auto vertex=[lib newFunctionWithName:dual?@"uber_vertex":@"filter_custom_vertex"];
            auto fragment=[lib newFunctionWithName:dual?@"uber_resolve_fragment":@"resolve_color_fragment"
                                     constantValues:constants error:&error];
            auto desc=[MTLRenderPipelineDescriptor new];
            auto render=[xMetalRenderPassDescriptor new];
            capture.stores=1+unsigned(dual);
            for (unsigned k=0;k<capture.stores;++k) {
                desc.colorAttachments[2*k].pixelFormat=MTLPixelFormatRGBA8Unorm;
                [render setColorTexture:texture(MTLPixelFormatRGBA8Unorm,MTLTextureUsageRenderTarget)
                    resolveTexture:nil loadAction:MTLLoadActionLoad storeAction:MTLStoreActionStore
                    clearColor:MTLClearColor{} atIndex:2*k];
            }
            auto pipeline=[d newRenderPipelineStateWithDescriptor:desc vertexFunction:vertex fragmentFunction:fragment error:&error];
            if (!pipeline) NSLog(@"%@ %@",fragment.name,error);
            CHECK(pipeline && !error);
            [live addObject:pipeline];
            for (unsigned i=0;i<(dual?9u:4u);++i) @autoreleasepool {
                render.executionMode=i==0?xMetalRenderModeAutomatic:i==3?xMetalRenderModeGmem:xMetalRenderModeSysmem;
                auto cmd=[queue commandBuffer];
                auto e=[cmd renderCommandEncoderWithDescriptor:render];
                CHECK(e);
                [e setRenderPipelineState:pipeline];
                alignas(16) uint8_t bytes[256]{};
                const auto &v=pipeline.vertex->interpolated();
                for (auto u:v.buffers) [e setVertexBytes:bytes length:u.bytes atIndex:u.index];
                for (auto u:pipeline.fragment->interpolated().buffers) [e setFragmentBytes:bytes length:u.bytes atIndex:u.index];
                if (i!=2) [e setFragmentTexture:dst atIndex:0];
                if (dual) {
                    [e setVertexBytes:bytes length:sizeof(bytes) atIndex:v.lookupIndex];
                    [e setVertexBytes:bytes length:sizeof(bytes) atIndex:v.byteBufferIndex];
                    if (i!=4) [e setFragmentTexture:i==5?dst:packed atIndex:1];
                    if (i!=6) [e setFragmentTexture:source atIndex:3];
                    if (i!=7) [e setFragmentBuffer:table offset:i==8?18:16 atIndex:5];
                }
                [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                [e endEncoding];
                capture.state.clear();
                capture.loaded=0;
                auto before=trace->snapshot().submissions;
                [cmd commit];
                [cmd waitUntilCompleted];
                if (i<2 && cmd.error) NSLog(@"%@ %@",fragment.name,cmd.error);
                CHECK(i<2 ? (!cmd.error && cmd.submittedFence) : (cmd.error && !cmd.submittedFence));
                CHECK(trace->snapshot().submissions==before+(i<2));
            }
        }
        CHECK(capture.resolved==4 && trace->snapshot().submissions==55);
        std::puts("PASS RenderBox color and dual resolve, 4 submissions, 9 rejections, 2 typed storage views");
        if (argc==4) {
            auto hits=lib.catalog->graphicsCacheHits();
            std::printf("RenderBox %s %llu/28 stage hits\n",argv[3],hits);
            CHECK(hits==(!std::strcmp(argv[3],"warm")?28:0));
        }
        // Visible-function specialization (RB::shaderVariant) and cross-library linkage.
        {
            capture.stores=0;
            capture.lookup=nullptr;
            capture.mask=nullptr;
            capture.feedback=false;
            capture.vertexTables=0;
            capture.pixelLinear=false;
            capture.linkedCustom=true;
            auto customVS=[lib newFunctionWithName:@"custom_effect_vertex"];
            const uint32_t dualTexKey[]={4224,0,0,80};
            auto customConsts=[MTLFunctionConstantValues new];
            [customConsts setConstantValue:dualTexKey type:MTLDataTypeUInt4 atIndex:0];
            auto customFS=[lib newFunctionWithName:@"custom_effect_fragment" constantValues:customConsts error:&error];
            CHECK(customVS && customFS && !error);
            auto customPD=[MTLRenderPipelineDescriptor new];
            customPD.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
            td.storageMode=MTLStorageModeShared;
            td.allowGPUOptimizedContents=NO;
            td.usage=MTLTextureUsageRenderTarget;
            auto rt0=[d newTextureWithDescriptor:td];
            CHECK(rt0);
            pass.colorTexture=rt0;
            pass.secondaryColorTexture=nil;
            pass.executionMode=xMetalRenderModeGmem;

            auto linkAndDraw=[&](xMetalLibrary *visLib, NSString *visName, int variant) -> uint64_t {
                auto fnDesc=[MTLFunctionDescriptor functionDescriptor];
                fnDesc.name=visName;
                fnDesc.specializedName=@"custom_fn";
                if (variant>=0) {
                    uint32_t v=uint32_t(variant);
                    auto cv=[MTLFunctionConstantValues new];
                    [cv setConstantValue:&v type:MTLDataTypeUInt atIndex:1];
                    fnDesc.constantValues=cv;
                }
                auto vis=[visLib newFunctionWithDescriptor:fnDesc error:&error];
                if (!vis) NSLog(@"visible %@ v=%d %@",visName,variant,error);
                CHECK(vis && !error && vis.functionType==MTLFunctionTypeVisible);
                auto lf=[MTLLinkedFunctions new];
                lf.privateFunctions=@[(id<MTLFunction>)vis];
                customPD.fragmentLinkedFunctions=lf;
                auto pso=[d newRenderPipelineStateWithDescriptor:customPD vertexFunction:customVS
                                                fragmentFunction:customFS error:&error];
                if (!pso) NSLog(@"linked PSO %@ v=%d %@",visName,variant,error);
                CHECK(pso && !error);
                [live addObject:pso];
                const auto &vs=pso.vertex->interpolated(), &fs=pso.fragment->interpolated();
                auto cmd=[queue commandBuffer];
                auto e=[cmd renderCommandEncoderWithDescriptor:pass];
                CHECK(e);
                [e setRenderPipelineState:pso];
                alignas(16) uint8_t data[4096]{};
                for (auto u:vs.buffers) [e setVertexBytes:data length:u.bytes atIndex:u.index];
                for (auto u:fs.buffers) [e setFragmentBytes:data length:u.bytes atIndex:u.index];
                for (unsigned s=0;s<fs.sampleCount();++s) {
                    const auto slot=fs.sample(s);
                    [e setFragmentTexture:source atIndex:slot.textureIndex];
                    if (!slot.inlineSampler.enabled) [e setFragmentSamplerState:sampler atIndex:slot.samplerIndex];
                }
                if (fs.lookupBytes) [e setFragmentBuffer:table offset:16 atIndex:fs.lookupIndex];
                if (fs.byteBufferIndex!=UINT8_MAX) [e setFragmentBuffer:mask offset:12 atIndex:fs.byteBufferIndex];
                [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                [e endEncoding];
                const auto before=capture.programs.size();
                capture.state.clear();
                [cmd commit];
                [cmd waitUntilCompleted];
                if (cmd.error) NSLog(@"linked draw %@ v=%d %@",visName,variant,cmd.error);
                CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence);
                CHECK(capture.programs.size()==before+1);
                return capture.programs.back().second;
            };

            // Negative: unspecialized visible function with required RB::shaderVariant must be rejected.
            {
                auto unspec=[lib newFunctionWithName:@"displacementMap_v1"];
                CHECK(unspec && unspec.functionType==MTLFunctionTypeVisible);
                auto lf=[MTLLinkedFunctions new];
                lf.privateFunctions=@[(id<MTLFunction>)unspec];
                customPD.fragmentLinkedFunctions=lf;
                CHECK(![d newRenderPipelineStateWithDescriptor:customPD vertexFunction:customVS
                                              fragmentFunction:customFS error:&error] && error);
            }

            std::set<uint64_t> dispAddrs;
            uint64_t dispV2=0;
            for (int v=0;v<4;++v) {
                const uint64_t addr=linkAndDraw(lib,@"displacementMap_v1",v);
                CHECK(addr && dispAddrs.insert(addr).second);
                if (v==2) dispV2=addr;
            }
            CHECK(linkAndDraw(lib,@"displacementMap_v1",2)==dispV2);
            std::puts("PASS RenderBox displacementMap_v1 variants 0..3 distinct PSOs, draws and cache hit");

            std::set<uint64_t> glassAddrs;
            uint64_t glassV5=0;
            for (int v=0;v<8;++v) {
                const uint64_t addr=linkAndDraw(lib,@"glassBackground_v1",v);
                CHECK(addr && glassAddrs.insert(addr).second);
                if (v==5) glassV5=addr;
            }
            CHECK(linkAndDraw(lib,@"glassBackground_v1",5)==glassV5);
            std::puts("PASS RenderBox glassBackground_v1 variants 0..7 distinct PSOs, draws and cache hit");

            NSString *iconPath=nil;
            NSString *rbDir=[@(argv[1]) stringByDeletingLastPathComponent];
            NSArray<NSString *> *candidates=@[
                [[[rbDir stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"IconRendering.framework"]
                    stringByAppendingPathComponent:@"default.metallib"],
                [[[[[rbDir stringByDeletingLastPathComponent] stringByDeletingLastPathComponent]
                    stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"IconRendering.framework"]
                    stringByAppendingPathComponent:@"Versions/A/Resources/default.metallib"]
            ];
            for (NSString *candidate in candidates) {
                if ([[NSFileManager defaultManager] fileExistsAtPath:candidate]) { iconPath=candidate; break; }
            }
            if (iconPath) {
                auto iconLib=[d newLibraryWithFile:iconPath error:&error];
                CHECK(iconLib && !error);
                const uint64_t clampedAddr=linkAndDraw(iconLib,@"clampedPlusL_v1",-1);
                CHECK(clampedAddr && !dispAddrs.count(clampedAddr) && !glassAddrs.count(clampedAddr));
                CHECK(linkAndDraw(iconLib,@"clampedPlusL_v1",-1)==clampedAddr);
                std::puts("PASS RenderBox x IconRendering cross-library clampedPlusL_v1 PSO, draw and cache hit");
            }
        }
    }
    CHECK(closed && closed->wait());
}
