// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalRender.h"
#import "../xMetalResourceID.h"
#import "../xMetalIOSurface.h"
#import "../System/LibraryFiles.h"
#include "xMetalAir.hpp"
#include "WallpaperPixels.hpp"
#include "PrivateMask.hpp"
#ifdef XMETAL_WALLPAPER_READBACK
#include "WallpaperReadback.hpp"
#else
#import "../RecordedWork.hpp"
#include "A840Context.hpp"
#include "TimelineChannel.hpp"
#include "IB2Oracle.hpp"
#include <xMetal/tests/A8xxRenderOracle.hpp>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
#include "TriangleDraws.hpp"

@interface xMetalDevice (Wallpaper)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
#endif
@interface xMetalRenderPipelineState (Wallpaper)
- (const xmetal::air::Shader *)vertex;
- (const xmetal::air::Shader *)fragment;
@property(nonatomic,readonly) xMetalBuffer *immutableLookup;
@end

#ifndef XMETAL_WALLPAPER_READBACK
#include "CelosiaDraws.hpp"
#endif

static xMetalFunction *entry(xMetalLibrary *lib,NSString *name,uint32_t value)
{
    auto f=[lib newFunctionWithName:name];
    if (!f.functionConstantsDictionary.count) return f;
    auto constants=[xMetalFunctionConstantValues new];
    for (MTLFunctionConstant *c in f.functionConstantsDictionary.allValues) {
        if (c.required || [name hasSuffix:@"::vfx_vertex"]) {
            uint32_t active=value;
            if ([name hasSuffix:@"::vfx_vertex"])
                active=c.index==400 || c.index==401 || c.index==402 || c.index==464 ||
                       c.index==506 || c.index==510 || c.index==522;
            uint32_t words[4]={active};
            [constants setConstantValue:words type:c.type atIndex:c.index];
        }
    }
    NSError *error=nil;
    f=[lib newFunctionWithName:name constantValues:constants error:&error];
    if (error) NSLog(@"%@ %@",name,error);
    return f;
}

static void checkTables(xMetalRenderPipelineState *state,xMetalFunction *f)
{
    id<MTLRenderPipelineState> p=(id)state;
    auto h=[p functionHandleWithFunction:(id)f stage:MTLRenderStageFragment];
    CHECK(h && h==[p functionHandleWithName:f.name stage:MTLRenderStageFragment]);
    CHECK(h.functionType==MTLFunctionTypeVisible && h.device==p.device && h.gpuResourceID._impl);
    CHECK(![p functionHandleWithName:f.name stage:MTLRenderStageVertex]);
    auto d=[MTLVisibleFunctionTableDescriptor new];
    d.functionCount=3;
    auto t=[p newVisibleFunctionTableWithDescriptor:d stage:MTLRenderStageFragment];
    CHECK(t && t.allocatedSize>=24 && xMetalResolveResourceID(state.device,t.gpuResourceID)==t);
    [t setFunction:h atIndex:2];
    [t setFunction:nil atIndex:2];
    auto i=[MTLIntersectionFunctionTableDescriptor new];
    i.functionCount=2;
    auto it=[p newIntersectionFunctionTableWithDescriptor:i stage:MTLRenderStageFragment];
    CHECK(it && it.device==h.device && it.gpuResourceID._impl!=t.gpuResourceID._impl);
    [it setVisibleFunctionTable:t atBufferIndex:0];
    [it setOpaqueTriangleIntersectionFunctionWithSignature:MTLIntersectionFunctionSignatureTriangleData
                                                withRange:NSMakeRange(0,2)];
    unsigned rejected=0;
    @try { [it setFunction:h atIndex:1]; } @catch (NSException *) { ++rejected; }
    @try { [t setFunction:h atIndex:3]; } @catch (NSException *) { ++rejected; }
    CHECK(rejected==2);
}

static int run(int argc,char **argv)
{
    if (argc!=2) return 2;
    @autoreleasepool {
        NSError *error=nil;
        constexpr unsigned submissions=(24+3*2*24)*3+2;
        unsigned frame=0;
#ifdef XMETAL_WALLPAPER_READBACK
        const bool all=!strcmp(argv[1],"--wallpaper-all");
        const bool motion=!strcmp(argv[1],"--wallpaper-motion");
        if (!all && !motion && strcmp(argv[1],"--wallpaper-pixels")) return 2;
        wallpaper::Pixels previous;
        auto d=[xMetalDevice openWithError:&error];
        if (error) NSLog(@"%@",error);
        CHECK(d && !error && d.chipID==XMETAL_A840_CHIP_ID && d.registryID);
        printf("xMetal chip=%#x registry=%#llx\n",d.chipID,(unsigned long long)d.registryID);
        NSString *root=@"/System/Library";
        unsigned draws=0, unchanged=0;
#else
        const bool all=true;
        NSString *root=@(argv[1]);
        auto channel=std::make_unique<TimelineChannel>();
        auto *trace=channel.get();
        trace->host.device.va_size=128u<<20;
        trace->host.params.max_bo_bytes=32u<<20;
        constexpr unsigned hostSubmissions=submissions+2*celosia_test::submissionsPerProfile;
        trace->allow(hostSubmissions);
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto d=[[xMetalDevice alloc] initWithSession:std::move(session)];
#endif
        auto queue=[d newCommandQueue];
        CHECK(queue);
        xMetalTexture *petals[std::size(private_mask::celosia)]{};
        if (all) for (unsigned slot=0;slot<std::size(petals);++slot) @autoreleasepool {
            const auto p=private_mask::celosia[slot];
            auto mask=[d newTextureWithDescriptor:private_mask::descriptor(MTLStorageModePrivate,p)];
            CHECK(mask && mask.mipmapLevelCount==p.levels && mask.usage==MTLTextureUsageShaderRead);
            petals[slot]=mask;
#ifdef XMETAL_WALLPAPER_READBACK
            CHECK(private_mask::verifyPixels(d,queue,mask,slot));
#endif
        }
        auto load=[&](NSString *path) {
            auto lib=[d newLibraryWithFile:[root stringByAppendingPathComponent:path] error:&error];
            if (error) NSLog(@"%@",error);
            CHECK(lib && !error);
            return lib;
        };
        auto dynamic=load(@"ExtensionKit/Extensions/DynamicBackgroundPosterExtension.appex/default.metallib");
        auto vfx=load(@"PrivateFrameworks/VFX.framework/default.metallib");
        auto mercuryLibrary=[&](NSString *name) {
            return load([NSString stringWithFormat:@"ExtensionKit/Extensions/MercuryPosterExtension.appex/%@.metallib",name]);
        };
        xMetalFunction *symbol=nil;
        if (all) {
            auto intersection=[MTLIntersectionFunctionDescriptor new];
            intersection.name=@"sphereIntersectionFunction";
            auto sphere=[(id<MTLLibrary>)vfx newIntersectionFunctionWithDescriptor:intersection error:&error];
            CHECK(sphere && sphere.functionType==MTLFunctionTypeIntersection && !error);
            symbol=[vfx newFunctionWithName:@"vfx::api::applySystemTreatments"];
            CHECK(symbol && symbol.functionType==MTLFunctionTypeVisible);
        }
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                             width:128 height:64 mipmapped:NO];
        xMetalTexture *source=nil,*line=nil,*layers=nil,*volume=nil;
        xMetalBuffer *buffer=nil;
        xMetalSamplerState *sampler=nil;
        if (all) {
            td.storageMode=MTLStorageModeShared;
            td.usage=MTLTextureUsageShaderRead;
            source=[d newTextureWithDescriptor:td];
            MTLTextureDescriptor *ld=[td copy];
            ld.textureType=MTLTextureType1D;
            ld.height=1;
            line=[d newTextureWithDescriptor:ld];
            CHECK(line && line.textureType==MTLTextureType1D);
            ld.height=7;
            ld.width=17;
            ld.textureType=MTLTextureType2DArray;
            ld.arrayLength=3;
            layers=[d newTextureWithDescriptor:ld];
            ld.textureType=MTLTextureType3D;
            ld.arrayLength=1;
            ld.depth=3;
            volume=[d newTextureWithDescriptor:ld];
            CHECK(layers.arrayLength==3 && volume.depth==3);
#ifdef XMETAL_WALLPAPER_READBACK
            wallpaper::fill(source,0xff806040);
            uint32_t row[128]{}, texels[3][7][17]{};
            [line replaceRegion:MTLRegionMake2D(0,0,128,1) mipmapLevel:0 withBytes:row bytesPerRow:sizeof(row)];
            for (unsigned i=0;i<3;++i)
                [layers replaceRegion:MTLRegionMake2D(0,0,17,7) mipmapLevel:0 slice:i withBytes:texels[i]
                          bytesPerRow:17*4 bytesPerImage:0];
            [volume replaceRegion:MTLRegionMake3D(0,0,0,17,7,3) mipmapLevel:0 slice:0 withBytes:texels
                      bytesPerRow:17*4 bytesPerImage:17*7*4];
#endif
            uint32_t pixels[3][12]{}, result[3][12]{};
            for (unsigned z=0;z<3;++z) {
                std::fill_n(pixels[z],12,z+1);
                auto region=MTLRegionMake2D(3,1,4,3);
                [layers replaceRegion:region mipmapLevel:0 slice:z withBytes:pixels[z] bytesPerRow:16
                          bytesPerImage:(z ? 48 : 0)];
            }
            for (unsigned z=0;z<3;++z)
                [layers getBytes:result[z] bytesPerRow:16 bytesPerImage:(z ? 48 : 0)
                      fromRegion:MTLRegionMake2D(3,1,4,3) mipmapLevel:0 slice:z];
            CHECK(!memcmp(pixels,result,sizeof(result)));
            memset(result,0,sizeof(result));
            auto region=MTLRegionMake3D(3,1,0,4,3,3);
            [volume replaceRegion:region mipmapLevel:0 slice:0 withBytes:pixels bytesPerRow:16 bytesPerImage:48];
            [volume getBytes:result bytesPerRow:16 bytesPerImage:48 fromRegion:region mipmapLevel:0 slice:0];
            CHECK(!memcmp(pixels,result,sizeof(result)));
            sampler=[d newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
            buffer=[d newBufferWithLength:65536 options:MTLResourceStorageModeShared];
            CHECK(buffer.contents && source && sampler);
            memset(buffer.contents,0,buffer.length);
        }
        td.usage=MTLTextureUsageRenderTarget;
        auto draw=[&](xMetalFunction *v,xMetalFunction *f,bool linked,bool readSdf=false) {
            CHECK(v && f);
            const wallpaper::Fixture *probe=nullptr;
            for (const auto &p:wallpaper::probes) if ([f.name isEqualToString:@(p.name)]) probe=&p;
            const bool post=probe && probe->effect==wallpaper::Effect::Mercury;
            const unsigned vertices=post?6:3;
            xMetalTexture *image2D=source,*image3D=volume;
            if (post) {
                auto inputs=wallpaper::mercuryInputs(d,frame);
                image2D=inputs.first;
                image3D=inputs.second;
                CHECK(image2D && image3D);
            }
#ifdef XMETAL_WALLPAPER_READBACK
            wallpaper::Target targets[2];
            wallpaper::Fixture next{};
            if (probe && frame) {
                next=wallpaper::nextFrame(*probe);
                probe=&next;
            }
            printf("compile %s + %s\n",v.name.UTF8String,f.name.UTF8String);
#else
            trace->inspect=[vertices](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
                CHECK(ib.bytes%4==0 && triangleDraws(host,ib.iova,ib.bytes/4,vertices)==1);
            };
#endif
            auto pd=[MTLRenderPipelineDescriptor new];
            const bool sdf=[f.name isEqualToString:@"fluidity::sdfFragmentShader"];
            if (!sdf) pd.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
            const bool dual=[f.name hasPrefix:@"Flocon::"] || [f.name hasPrefix:@"Vitra::"];
            if (sdf || readSdf || dual) pd.colorAttachments[1].pixelFormat=MTLPixelFormatRGBA8Unorm;
            if (readSdf) pd.colorAttachments[1].writeMask=MTLColorWriteMaskNone;
            if (dual) {
                pd.colorAttachments[1].writeMask=MTLColorWriteMaskRed;
            }
            if (linked) {
                auto links=[MTLLinkedFunctions new];
                links.functions=@[(id<MTLFunction>)symbol];
                pd.fragmentLinkedFunctions=links;
            }
            for (MTLVertexAttribute *a in v.vertexAttributes) if (a.active) {
                if (!pd.vertexDescriptor) pd.vertexDescriptor=[MTLVertexDescriptor vertexDescriptor];
                auto field=pd.vertexDescriptor.attributes[a.attributeIndex];
                field.format=a.attributeType==MTLDataTypeInt ? MTLVertexFormatInt :
                    a.attributeType==MTLDataTypeFloat3 ? MTLVertexFormatFloat3 : MTLVertexFormatFloat2;
                field.offset=pd.vertexDescriptor.layouts[0].stride;
                pd.vertexDescriptor.layouts[0].stride+=field.format==MTLVertexFormatInt ? 4 :
                    field.format==MTLVertexFormatFloat3 ? 12 : 8;
            }
            auto state=[d newRenderPipelineStateWithDescriptor:pd vertexFunction:v fragmentFunction:f error:&error];
            if (error) NSLog(@"%@ %@ %@",v.name,f.name,error);
            CHECK(state && !error);
            if (linked) checkTables(state,symbol);
            const auto &fs=state.fragment->interpolated(), &vs=state.vertex->interpolated();
            CHECK(fs.framebufferMask==(readSdf?2u:0u));
            CHECK(state.immutableLookup.length==fs.immutableLookup.size());
            if (!fs.immutableLookup.empty())
                CHECK(!memcmp(state.immutableLookup.contents,fs.immutableLookup.data(),fs.immutableLookup.size()));
            for (auto mode:{xMetalRenderModeSysmem,xMetalRenderModeGmem,xMetalRenderModeGmemCompressed}) @autoreleasepool {
#ifdef XMETAL_WALLPAPER_READBACK
                const char *label=mode==xMetalRenderModeSysmem ? "sysmem" :
                                  mode==xMetalRenderModeGmem ? "gmem" : "gmem-ubwc6";
                printf("begin %u %s %s allocated=%zu\n",draws+1,label,f.name.UTF8String,size_t(d.currentAllocatedSize));
#endif
                td.storageMode=mode==xMetalRenderModeGmemCompressed ? MTLStorageModePrivate : MTLStorageModeShared;
                td.allowGPUOptimizedContents=td.storageMode==MTLStorageModePrivate;
                auto pass=[xMetalRenderPassDescriptor new];
                for (unsigned i=0;i<2;++i) if (pd.colorAttachments[i].pixelFormat!=MTLPixelFormatInvalid) {
                    auto color=[d newTextureWithDescriptor:td];
                    CHECK(color);
#ifdef XMETAL_WALLPAPER_READBACK
                    CHECK(color.storageMode==td.storageMode);
                    targets[i].prepare(d,queue,color);
#endif
                    [pass setColorTexture:color resolveTexture:nil loadAction:MTLLoadActionLoad
                              storeAction:MTLStoreActionStore clearColor:MTLClearColor{} atIndex:i];
                }
                pass.executionMode=mode;
                auto cmd=[queue commandBuffer];
                auto enc=[cmd renderCommandEncoderWithDescriptor:pass];
                CHECK(enc);
                [enc setRenderPipelineState:state];
                if (!vs.attributes.empty()) [enc setVertexBuffer:buffer offset:0 atIndex:0];
                for (auto s:vs.vertexStreams) [enc setVertexBuffer:buffer offset:0 atIndex:s.index];
                for (auto b:vs.buffers) [enc setVertexBuffer:buffer offset:0 atIndex:b.index];
                if (vs.lookupIndex!=UINT32_MAX) {
                    if (mode==xMetalRenderModeSysmem && vs.lookupBytes<=4096) {
                        uint8_t constants[4096]{};
                        [enc setVertexBytes:constants length:vs.lookupBytes atIndex:vs.lookupIndex];
                    } else [enc setVertexBuffer:buffer offset:0 atIndex:vs.lookupIndex];
                }
                if (vs.byteBufferIndex!=UINT8_MAX) [enc setVertexBuffer:buffer offset:0 atIndex:vs.byteBufferIndex];
                for (auto b:fs.buffers) {
                    if (probe) {
                        CHECK(b.index<10 && b.bytes<=16);
                        [enc setFragmentBytes:probe->uniforms[b.index] length:16 atIndex:b.index];
                        continue;
                    }
                    [enc setFragmentBuffer:buffer offset:0 atIndex:b.index];
                }
                if (fs.byteBufferIndex!=UINT8_MAX) [enc setFragmentBuffer:buffer offset:0 atIndex:fs.byteBufferIndex];
                unsigned indirect=0;
                xMetalBuffer *arguments[31]{};
                for (auto a:fs.argumentTextures) {
                    auto image=fs.oneDimensionalTextures&(1u<<a.sample) ? line : source;
                    auto token=[(id<MTLTexture>)image gpuResourceID];
                    CHECK(a.buffer<31 && a.offset+sizeof(token)<=buffer.length);
                    if (!arguments[a.buffer]) {
                        arguments[a.buffer]=[d newBufferWithLength:buffer.length options:MTLResourceStorageModeShared];
                        CHECK(arguments[a.buffer].contents);
                        memset(arguments[a.buffer].contents,0,buffer.length);
                    }
                    memcpy((uint8_t *)arguments[a.buffer].contents+a.offset,&token,sizeof(token));
                    [enc setFragmentBuffer:arguments[a.buffer] offset:0 atIndex:a.buffer];
                    [(id<MTLRenderCommandEncoder>)enc useResource:(id)image usage:MTLResourceUsageRead
                                                           stages:MTLRenderStageFragment];
                    indirect|=1u<<a.sample;
                }
                const bool celosia=[f.name isEqualToString:@"celosia::fragmentShader"];
                unsigned sampledMask=0;
                for (unsigned i=0;i<fs.sampleCount();++i) {
                    auto s=fs.sample(i);
                    auto image=s.shape==1 ? layers : s.shape==2 ? image3D :
                        fs.oneDimensionalTextures&(1u<<i) ? line : image2D;
                    if (celosia) {
                        CHECK(!(indirect&(1u<<i)) && !s.shape && s.textureIndex<std::size(petals));
                        image=petals[s.textureIndex];
                        CHECK(image);
                        sampledMask|=1u<<s.textureIndex;
                    }
                    if (!(indirect&(1u<<i))) [enc setFragmentTexture:image atIndex:s.textureIndex];
                    if (!s.inlineSampler.enabled) [enc setFragmentSamplerState:sampler atIndex:s.samplerIndex];
                }
                CHECK(!celosia || sampledMask==0x83f || sampledMask==0xfff);
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:vertices];
                [enc endEncoding];
#ifdef XMETAL_WALLPAPER_READBACK
                const auto start=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
                const auto fence=wallpaper::submit(cmd);
                const auto elapsed=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)-start;
                ++draws;
                unsigned written=0;
                for (unsigned i=0;i<2;++i) if (targets[i].color) {
                    printf("read %u %s %s slot=%u fence=%llu submit_wait_ns=%llu",draws,label,
                           f.name.UTF8String,i,(unsigned long long)fence,(unsigned long long)elapsed);
                    auto changed=targets[i].inspect(queue,mode,probe,frame);
                    if (pd.colorAttachments[i].writeMask==MTLColorWriteMaskNone) CHECK(!changed);
                    else written+=changed;
                }
                if (!written) { ++unchanged; printf("UNCHANGED %s %s\n",label,f.name.UTF8String); }
                if (motion && mode==xMetalRenderModeSysmem) {
                    if (frame) {
                        auto n=wallpaper::changedPixels(previous,targets[0].baseline);
                        printf("delta=%u/%u\n",n,wallpaper::count);
                        CHECK(n);
                    } else previous=targets[0].baseline;
                }
#else
                [cmd commit];
                [cmd waitUntilCompleted];
                if (cmd.error) NSLog(@"%@ %@",f.name,cmd.error);
                CHECK(cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence);
#endif
            }
#ifndef XMETAL_WALLPAPER_READBACK
            printf("PASS host %s + %s x3, samples=%u indirect=%zu lookup=%u\n",v.name.UTF8String,f.name.UTF8String,fs.sampleCount(),
                   fs.argumentTextures.size(),fs.lookupBytes);
#endif
        };
        if (all) for (NSString *name in @[@"default",@"Space",@"Celosia"]) @autoreleasepool {
            auto mercury=mercuryLibrary(name);
            for (unsigned key:{0u,1u}) @autoreleasepool {
                printf("Mercury %s profile %u\n",name.UTF8String,key);
                auto pair=[&](NSString *v,NSString *f,bool readSdf=false) {
                    @autoreleasepool { draw(entry(mercury,v,key),entry(mercury,f,key),false,readSdf); }
                };
                for (NSString *n in @[@"one",@"two",@"three",@"four",@"five"]) {
                    auto prefix=[NSString stringWithFormat:@"tori::%@::torus",n];
                    pair([prefix stringByAppendingString:@"Vertex"],[prefix stringByAppendingString:@"Fragment"]);
                }
                for (NSString *n in @[@"01",@"02",@"03"])
                    pair(@"Flocon::floconVertex",[NSString stringWithFormat:@"Flocon::Color_%@::floconFragment",n]);
                for (NSString *n in @[@"Background",@"Shape",@"Bloom"])
                    pair(@"Jurin::vert",[NSString stringWithFormat:@"Jurin::%@::frag",n]);
                for (NSString *n in @[@"Background",@"Petal",@"Outline",@"Cone"])
                    pair(@"Ajisai::vert",[NSString stringWithFormat:@"Ajisai::%@::frag",n]);
                pair(@"space::rasterizeMeshVertex",@"space::rasterizeCylinderFragment");
                pair(@"space::rasterizeMeshVertex",@"space::rasterizeArcFragment");
                pair(@"space::rasterizeBackgroundVertex",@"space::rasterizeBackgroundFragment");
                pair(@"fluidity::sdfVertexShader",@"fluidity::sdfFragmentShader");
                pair(@"fluidity::vertexShader",@"fluidity::fragmentShader",!key);
                pair(@"celosia::vertexShader",@"celosia::fragmentShader");
                pair(@"pro24MainVertex",@"pro24MainFragment");
                pair(@"Vitra::vertex_s",@"Vitra::fragment_s");
                pair(@"postVertex",@"postFragment");
            }
        }
        if (all) @autoreleasepool {
            auto celosiaLib=mercuryLibrary(@"Celosia");
            for (unsigned key : {0u,1u}) @autoreleasepool {
                auto v=entry(celosiaLib,@"celosia::vertexShader",key);
                auto f=entry(celosiaLib,@"celosia::fragmentShader",key);
                CHECK(v && f);
                auto pd=[MTLRenderPipelineDescriptor new];
                pd.colorAttachments[0].pixelFormat=MTLPixelFormatBGRA8Unorm_sRGB;
                pd.depthAttachmentPixelFormat=MTLPixelFormatDepth16Unorm;
                pd.rasterSampleCount=2;
                for (MTLVertexAttribute *a in v.vertexAttributes) if (a.active) {
                    if (!pd.vertexDescriptor) pd.vertexDescriptor=[MTLVertexDescriptor vertexDescriptor];
                    auto field=pd.vertexDescriptor.attributes[a.attributeIndex];
                    field.format=a.attributeType==MTLDataTypeInt ? MTLVertexFormatInt :
                        a.attributeType==MTLDataTypeFloat3 ? MTLVertexFormatFloat3 : MTLVertexFormatFloat2;
                    field.offset=pd.vertexDescriptor.layouts[0].stride;
                    pd.vertexDescriptor.layouts[0].stride+=field.format==MTLVertexFormatInt ? 4 :
                        field.format==MTLVertexFormatFloat3 ? 12 : 8;
                }
                auto state=[d newRenderPipelineStateWithDescriptor:pd vertexFunction:v fragmentFunction:f error:&error];
                if (error) NSLog(@"Celosia 2x D16 profile %u %@",key,error);
                CHECK(state && !error && state.rasterSampleCount==2 &&
                      state.depthAttachmentPixelFormat==MTLPixelFormatDepth16Unorm);
                CHECK(!state.fragment->binary().has_kill);
                const auto &fs=state.fragment->interpolated(), &vs=state.vertex->interpolated();
                auto vbo=[d newBufferWithLength:4096 options:MTLResourceStorageModeShared];
                CHECK(vbo && vbo.contents);
                memset(vbo.contents,0,vbo.length);
                const float triPos[3][3]={{-0.5f,-0.5f,0.5f},{0.5f,-0.5f,0.5f},{0.0f,0.5f,0.5f}};
                const float triUV[3][2]={{0.1f,0.1f},{0.9f,0.1f},{0.5f,0.9f}};
                if (pd.vertexDescriptor && pd.vertexDescriptor.layouts[0].stride) {
                    const NSUInteger stride=pd.vertexDescriptor.layouts[0].stride;
                    auto *base=static_cast<uint8_t *>(vbo.contents);
                    for (unsigned vi=0;vi<3;++vi) {
                        for (MTLVertexAttribute *a in v.vertexAttributes) if (a.active) {
                            auto field=pd.vertexDescriptor.attributes[a.attributeIndex];
                            uint8_t *dst=base+vi*stride+field.offset;
                            if (field.format==MTLVertexFormatFloat3) memcpy(dst,triPos[vi],12);
                            else if (field.format==MTLVertexFormatFloat2) memcpy(dst,triUV[vi],8);
                            else if (field.format==MTLVertexFormatInt) {
                                const int32_t idx=int32_t(vi);
                                memcpy(dst,&idx,4);
                            }
                        }
                    }
                } else {
                    const float fallback[3][4]={{-0.5f,-0.5f,0.5f,1.0f},{0.5f,-0.5f,0.5f,1.0f},{0.0f,0.5f,0.5f,1.0f}};
                    memcpy(vbo.contents,fallback,sizeof(fallback));
                }
                auto msaaDesc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB
                                                                                 width:1272 height:2772 mipmapped:NO];
                msaaDesc.textureType=MTLTextureType2DMultisample;
                msaaDesc.sampleCount=2;
                msaaDesc.storageMode=MTLStorageModeMemoryless;
                msaaDesc.usage=MTLTextureUsageRenderTarget;
                auto msaaColor=[d newTextureWithDescriptor:msaaDesc];
                auto depthDesc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth16Unorm
                                                                                  width:1272 height:2772 mipmapped:NO];
                depthDesc.textureType=MTLTextureType2DMultisample;
                depthDesc.sampleCount=2;
                depthDesc.storageMode=MTLStorageModeMemoryless;
                depthDesc.usage=MTLTextureUsageRenderTarget;
                auto msaaDepth=[d newTextureWithDescriptor:depthDesc];
                auto resolveDesc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB
                                                                                    width:1272 height:2772 mipmapped:NO];
                resolveDesc.storageMode=MTLStorageModeShared;
                resolveDesc.usage=MTLTextureUsageRenderTarget;
                auto resolved=[d newTextureWithDescriptor:resolveDesc];
                CHECK(msaaColor && msaaDepth && resolved && !msaaColor.allocatedSize && !msaaDepth.allocatedSize);
                auto dsDesc=[MTLDepthStencilDescriptor new];
                dsDesc.depthWriteEnabled=YES;
                dsDesc.depthCompareFunction=MTLCompareFunctionGreater;
                auto ds=[d newDepthStencilStateWithDescriptor:dsDesc];
                CHECK(ds);
                unsigned darkSlot=UINT32_MAX;
                for (unsigned i=0;i<fs.sampleCount();++i)
                    if (fs.sample(i).textureIndex==11) darkSlot=i;
                CHECK(darkSlot==6u || darkSlot==11u);
#ifndef XMETAL_WALLPAPER_READBACK
                CHECK(resolved.bytesPerRow==5120);
                const uint64_t resolveAddr=resolved.backing->gpuAddress();
                const unsigned descSlots=fs.descriptorCount();
                trace->inspect=[resolveAddr,darkSlot,descSlots](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
                    constexpr auto start=sm8850gpu::context::commonWords;
                    CHECK(ib.bytes%4==0 && ib.bytes>start*4);
                    const auto *words=reinterpret_cast<const uint32_t *>(host.translate(ib.iova,ib.bytes,1));
                    a8xx_test::PassTrace root{};
                    CHECK(root.decode(words+start,ib.bytes/4-start,true));
                    CHECK(root.msaa==1u && root.grasDepth==1u && root.depthBuffer[0]==0x61u);
                    CHECK(root.lrzClear==1u && root.lrzFlush==1u && root.lrzDepthInfo==1u);
                    CHECK(root.starts==3u && root.jumps==root.starts);
                    CHECK(root.child && root.childWords);
                    bool saw88f1=false,saw980b=false,saw8237=false,saw8804=false,saw9b01=false,saw930f=false;
                    CHECK(ib2_test::walk(words,ib.bytes/4,[&](size_t,bool reg,unsigned op,const uint32_t *p,unsigned n) {
                        if (!reg) return true;
                        for (unsigned i=0;i<n;++i) switch (op+i) {
                        case 0x88f1: saw88f1|=p[i]==1u; break;
                        case 0x980b: saw980b|=p[i]==0x00800280u; break;
                        case 0x8237: saw8237|=p[i]==0u; break;
                        case 0x8804: saw8804|=p[i]==0u; break;
                        case 0x9b01: saw9b01|=p[i]==0u; break;
                        case 0x930f: saw930f|=p[i]==0u; break;
                        }
                        return true;
                    }));
                    CHECK(saw88f1 && saw980b && saw8237 && saw8804 && saw9b01 && saw930f);
                    celosia_test::checkResolve(root,resolveAddr);
                    unsigned directDraws=0, indexedDraws=0;
                    uint64_t descAddr=0;
                    const auto *child=reinterpret_cast<const uint32_t *>(host.translate(root.child,4u*root.childWords,1));
                    CHECK(ib2_test::walk(child,root.childWords,[&](size_t,bool reg,unsigned op,const uint32_t *p,unsigned n) {
                        if (reg && op==0xa9e4) { CHECK(n==2); descAddr=ib2_test::address(p); }
                        else if (!reg && op==0x38) {
                            CHECK(descAddr!=0);
                            const auto *table=reinterpret_cast<const uint32_t *>(host.translate(descAddr,80u*descSlots,1));
                            CHECK(table);
                            if (n==3) {
                                CHECK(p[1]==1 && p[2]==3);
                                const uint64_t darkVA=table[16*darkSlot]|(uint64_t(table[16*darkSlot+1]&0x1ffffu)<<32);
                                CHECK(darkVA!=0);
                                ++directDraws;
                            } else {
                                CHECK(n==7 && (p[0]&0x900u)==0x900u && p[1]==1 && p[2]==3 && p[6]==3);
                                CHECK(std::all_of(table+16*darkSlot,table+16*darkSlot+16,[](uint32_t w){return w==0;}));
                                const uint32_t *smp=table+16*descSlots+4*darkSlot;
                                CHECK((smp[0] || smp[1]) && smp[3]==0);
                                ++indexedDraws;
                            }
                            descAddr=0;
                        }
                        return true;
                    }));
                    CHECK(directDraws==1 && indexedDraws==1);
                };
#endif
                auto pass=[xMetalRenderPassDescriptor new];
                pass.colorTexture=msaaColor;
                pass.resolveTexture=resolved;
                pass.loadAction=MTLLoadActionClear;
                pass.storeAction=MTLStoreActionMultisampleResolve;
                pass.depthTexture=msaaDepth;
                pass.depthLoadAction=MTLLoadActionClear;
                pass.depthStoreAction=MTLStoreActionDontCare;
                pass.clearDepth=0.0;
                auto cmd=[queue commandBuffer];
                auto enc=[cmd renderCommandEncoderWithDescriptor:pass];
                CHECK(enc);
                [enc setRenderPipelineState:state];
                [enc setDepthStencilState:ds];
                [enc setCullMode:MTLCullModeBack];
                if (!vs.attributes.empty()) [enc setVertexBuffer:vbo offset:0 atIndex:0];
                for (auto s : vs.vertexStreams) [enc setVertexBuffer:vbo offset:0 atIndex:s.index];
                for (auto b : vs.buffers) [enc setVertexBuffer:buffer offset:0 atIndex:b.index];
                if (vs.lookupIndex!=UINT32_MAX) [enc setVertexBuffer:buffer offset:0 atIndex:vs.lookupIndex];
                if (vs.byteBufferIndex!=UINT8_MAX) [enc setVertexBuffer:buffer offset:0 atIndex:vs.byteBufferIndex];
                for (auto b : fs.buffers) [enc setFragmentBuffer:buffer offset:0 atIndex:b.index];
                if (fs.byteBufferIndex!=UINT8_MAX) [enc setFragmentBuffer:buffer offset:0 atIndex:fs.byteBufferIndex];
                unsigned sampledMask=0;
                for (unsigned i=0;i<fs.sampleCount();++i) {
                    auto s=fs.sample(i);
                    CHECK(!s.shape && s.textureIndex<std::size(petals) && petals[s.textureIndex]);
                    sampledMask|=1u<<s.textureIndex;
                    [enc setFragmentTexture:petals[s.textureIndex] atIndex:s.textureIndex];
                    if (!s.inlineSampler.enabled) [enc setFragmentSamplerState:sampler atIndex:s.samplerIndex];
                }
                CHECK(sampledMask==0x83f || sampledMask==0xfff);
                CHECK(darkSlot==(sampledMask==0x83f ? 6u : 11u));
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                const uint32_t triIdx[3]={0,1,2};
                auto idxBuf=[d newBufferWithBytes:triIdx length:sizeof(triIdx) options:MTLResourceStorageModeShared];
                CHECK(idxBuf);
                [enc setFragmentTexture:nil atIndex:11];
                [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:3 indexType:MTLIndexTypeUInt32
                               indexBuffer:idxBuf indexBufferOffset:0];
                [enc endEncoding];
#ifdef XMETAL_WALLPAPER_READBACK
                (void)wallpaper::submit(cmd);
                ++draws;
#else
                [cmd commit];
                [cmd waitUntilCompleted];
                if (cmd.error) NSLog(@"Celosia 2x D16 draw profile %u %@",key,cmd.error);
                CHECK(cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence);
                printf("PASS host Celosia 2x MSAA + memoryless Depth16Unorm + resolve profile %u\n",key);
                celosia_test::exercise(*trace,queue,state,pass,ds,v,f,buffer,sampler,petals);
                printf("PASS host Celosia synthetic 24408 direct + u16/u32, 2x D16 and 1x GMEM profile %u\n",key);
#endif
            }
        }
        auto glitter=all ? entry(dynamic,@"vfx_custom_shader_Glitter_shader_30::vfx_vertex",0) : nil;
        if (all) for (NSString *n in @[@"Ocean_shader_31",@"Ocean_shader_32",@"clouds_shader_39",@"Glitter_shader_30"]) @autoreleasepool {
            draw(glitter,
                 entry(dynamic,[NSString stringWithFormat:@"vfx_custom_shader_%@::vfx_fragment",n],0),true);
        }
        auto full=entry(vfx,@"vfx_draw_fullscreen_triangle_vertex",0);
        if (all) for (NSString *n in dynamic.functionNames) @autoreleasepool {
            if ([n containsString:@"::fullscreen_frag_"]) draw(full,entry(dynamic,n,0),false);
        }
#ifdef XMETAL_WALLPAPER_READBACK
        if (!all) for (const auto &p:wallpaper::probes) @autoreleasepool {
            const bool post=p.effect==wallpaper::Effect::Mercury;
            auto lib=post ? mercuryLibrary(@"default") : dynamic;
            auto vertex=post ? entry(lib,@"postVertex",0) : full;
            for (frame=0;frame<(motion?2u:1u);++frame)
                draw(vertex,entry(lib,@(p.name),0),false);
        }
        CHECK(draws==(all?submissions:std::size(wallpaper::probes)*3*(motion?2:1)));
        printf("xMetal draws=%u unchanged=%u\n",draws,unchanged);
        if (unchanged) return 4;
#else
        CHECK(trace->snapshot().submissions==hostSubmissions);
        printf("PASS %u A840 draw submissions, Dynamic/VFX and Mercury × 3 libraries × 2 profiles, 3 render modes\n",hostSubmissions);
#endif
    }
    return 0;
}

int main(int argc,char **argv)
{
    setvbuf(stdout,nullptr,_IOLBF,0);
    @autoreleasepool {
        @try {
            try { return run(argc,argv); }
            catch (const std::exception &error) { fprintf(stderr,"wallpaper: %s\n",error.what()); }
        } @catch (NSException *error) { NSLog(@"%@",error); }
    }
    return 1;
}
