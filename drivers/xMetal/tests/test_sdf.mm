// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalRender.h"
#import "../System/LibraryFiles.h"
#include "xMetalAir.hpp"
#include "TimelineChannel.hpp"
#include "IB2Oracle.hpp"
using namespace xmetal::driver;
using namespace xmetal::driver::test;

@interface xMetalLibrary (SDFTest)
- (const xmetal::air::Library *)catalog;
@end

@interface xMetalDevice (SDFTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalRenderPipelineState (SDFTest)
- (const xmetal::air::Shader *)vertex;
- (const xmetal::air::Shader *)fragment;
- (xMetalRenderPipelineState *)pointVariant;
@end

static constexpr uint16_t indices[]={0,1,2,2,1,3};

struct FetchState { uint32_t mode=0, descriptors=0; };

// Snapshots at each actual CP_DRAW_INDX_OFFSET, including nested IB2.
struct PointState {
    uint32_t vpc=0, pc=0, range=0, fallback=0, ij=0, interp=0, sys=0, vertices=0;
    std::array<uint32_t,8> replacement{};
    void update(unsigned reg,uint32_t value) {
        switch (reg) {
        case 0x9300: vpc=value; break;
        case 0x9b02: pc=value; break;
        case 0x820a: range=value; break;
        case 0x820b: fallback=value; break;
        case 0xa9c9: ij=value; break;
        case 0x8080: interp=value; break;
        case 0xa9ae: sys=value; break;
        }
        if (reg-0x9248<replacement.size()) replacement[reg-0x9248]=value;
    }
    void verify(unsigned count,bool coord) const {
        const auto size=(vpc>>16)&255;
        CHECK(vertices==count && size==((vpc>>8)&255)+4 && (vpc&255)==size+1 &&
              pc==(0x100u|unsigned(size+1)) && range==0xffc00001 && fallback==16);
        for (unsigned i=0;i<replacement.size();++i)
            CHECK(replacement[i]==(coord && i==1 ? 0x900u : 0u));
        if (coord) {
            CHECK(size==26 && (interp&9)==9 && (ij&255)<252 && ((ij>>8)&255)<252 &&
                  (ij&255)!=((ij>>8)&255) && sys==0x308);
        }
    }
};

static unsigned indexedDraws(HostChannel &host,uint64_t va,unsigned words,const xMetalBinary &fs,FetchState *fetch,unsigned level=0)
{
    CHECK(level<3 && words && words<=0xfffff);
    auto data=reinterpret_cast<const uint32_t *>(host.translate(va,4*words,1));
    unsigned count=0;
    bool length=false,program=false;
    CHECK(ib2_test::walk(data,words,[&](size_t,bool reg,unsigned op,const uint32_t *p,unsigned n) {
        if (fetch && reg) {
            if (0x8230-op<n) fetch->mode=p[0x8230-op];
            if (0xab04-op<n) fetch->descriptors=p[0xab04-op];
        }
        if (reg && op==0xab05) {
            length=n==1 && p[0]==fs.instruction_groups;
        } else if (reg && op==0xa982) {
            CHECK(n==3);
            auto address=ib2_test::address(p+1);
            program=std::any_of(host.bos.begin(),host.bos.end(),[&](const auto &entry) {
                const auto &bo=entry.second;
                return bo.va==address && bo.permissions==1 && !bo.leased && !bo.mapped &&
                       bo.bytes>=fs.code_bytes && !memcmp(bo.data,fs.code,fs.code_bytes);
            });
        } else if (!reg && op==0x3f) {
            CHECK(n==3);
            count+=indexedDraws(host,ib2_test::address(p),p[2],fs,fetch,level+1);
        } else if (!reg && op==0x38) {
            CHECK(length && program);
            if (fetch) CHECK((fetch->mode==8 || fetch->mode==24) && fetch->descriptors==(0x100|(2<<9)|(2<<17)));
            CHECK(n==7 && p[0]==0x504 && p[1]==1 && p[2]==6 && !p[3] && p[6]==6);
            CHECK(!memcmp(host.translate(ib2_test::address(p+4),sizeof(indices),3),indices,sizeof(indices)));
            ++count;
        }
        return true;
    }));
    return count;
}

enum class Target { None, Color, Fetch, FetchDiscard };

static xMetalFunction *fixed(xMetalLibrary *lib,NSString *name,bool generic,bool perspective,Target target,unsigned coord,bool ext)
{
    auto fn=[lib newFunctionWithName:name];
    auto values=[MTLFunctionConstantValues new];
    for (MTLFunctionConstant *c in fn.functionConstantsDictionary.allValues) {
        if (generic && !c.required && c.index!=3 && c.index!=22) continue;
        uint32_t value=0;
        if (generic) value=c.index==0 || c.index==5 || (c.index>=7 && c.index<=11) ||
                           (c.index>=15 && c.index<=27);
        else switch (c.index) {
        case 4: value=target==Target::Fetch || target==Target::FetchDiscard; break;
        case 5: value=target!=Target::None; break;
        case 7: case 15: case 32: case 51: case 53: value=1; break;
        case 28: value=0x44; break;
        case 29: value=target==Target::FetchDiscard ? 43 : 63; break;
        case 35: case 37: case 39: value=target==Target::FetchDiscard; break;
        case 38: value=ext; break;
        case 46: value=perspective; break;
        case 49: value=coord; break;
        }
        [values setConstantValue:&value type:c.type withName:c.name];
    }
    NSError *error=nil;
    fn=[lib newFunctionWithName:name constantValues:values error:&error];
    if (!fn) NSLog(@"%@ %@",name,error);
    CHECK(fn && !error && !fn.functionConstantsDictionary.count);
    return fn;
}

static MTLVertexDescriptor *layout()
{
    auto vd=[MTLVertexDescriptor vertexDescriptor];
    for (unsigned i=0;i<4;++i) {
        auto a=vd.attributes[i];
        a.bufferIndex=1;
        a.offset=i ? (i+1)*8 : 0;
        a.format=!i ? MTLVertexFormatFloat4 : i!=3 ? MTLVertexFormatFloat2 : MTLVertexFormatHalf4;
    }
    vd.layouts[1].stride=48;
    return vd;
}

int main(int argc,char **argv)
{
    if (argc!=2 && (argc!=4 || (strcmp(argv[3],"cold") && strcmp(argv[3],"warm")))) return 2;
    @autoreleasepool {
        auto channel=std::make_unique<TimelineChannel>();
        auto trace=channel.get();
        trace->host.device.va_size=128u<<20;
        const xMetalBinary *expected=nullptr;
        bool fetchDiscard=false;
        trace->inspect=[&](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
            FetchState fetch;
            CHECK(expected && !(ib.bytes%4) && indexedDraws(host,ib.iova,ib.bytes/4,*expected,fetchDiscard ? &fetch : nullptr)==1);
        };
        trace->allow(512);
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto d=[[xMetalDevice alloc] initWithSession:std::move(session)];
        auto q=[d newCommandQueue];
        NSError *error=nil;
        auto lib=[d newLibraryWithFile:@(argv[1]) error:&error];
        auto b=[d newBufferWithLength:8192 options:MTLResourceStorageModeShared];
        auto ib=[d newBufferWithBytes:indices length:sizeof(indices) options:MTLResourceStorageModeShared];
        auto sampler=[d newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
        CHECK(lib && !error && q && b.contents && sampler && ib);
        if (argc==4) CHECK(const_cast<xmetal::air::Library *>(lib.catalog)->enableGraphicsCache(argv[2]));
        memset(b.contents,0,b.length);
        auto texture=[&](MTLPixelFormat format,MTLTextureUsage usage) {
            auto t=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:64 height:64 mipmapped:NO];
            t.storageMode=MTLStorageModeShared;
            t.usage=usage;
            return [d newTextureWithDescriptor:t];
        };
        auto src=texture(MTLPixelFormatRGBA8Unorm,MTLTextureUsageShaderRead);
        auto uv=texture(MTLPixelFormatRG16Uint,MTLTextureUsageShaderRead);
        auto cube=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:8 height:8 mipmapped:NO];
        cube.textureType=MTLTextureType3D;
        cube.depth=8;
        cube.storageMode=MTLStorageModeShared;
        cube.usage=MTLTextureUsageShaderRead;
        auto lut=[d newTextureWithDescriptor:cube];
        auto table=[d newBufferWithLength:131072 options:MTLResourceStorageModeShared];
        CHECK(src && uv && lut && table.contents);
        memset(table.contents,0,table.length);
        unsigned passed=0,failed=0;
        for (NSString *suffix in @[@"lpf",@"lph"]) {
            auto run=[&](NSString *vs,NSString *fs,MTLPixelFormat fmt,unsigned targetMask=1,bool perspective=false,
                         Target target=Target::Color,unsigned coord=0,bool ext=false) {
                @autoreleasepool {
                    const bool generic=[vs hasSuffix:@"_gen"];
                    const bool spec=[vs hasPrefix:@"fixed_"];
                    auto v=spec ? fixed(lib,vs,generic,perspective,target,coord,ext) : [lib newFunctionWithName:[vs stringByAppendingString:suffix]];
                    auto f=spec ? fixed(lib,fs,generic,perspective,target,coord,ext) : [lib newFunctionWithName:[fs stringByAppendingString:suffix]];
                    CHECK(v && f && targetMask && !(targetMask & ~3u));
                    auto p=[MTLRenderPipelineDescriptor new];
                    p.vertexDescriptor=layout();
                    if (targetMask & 1u) p.colorAttachments[0].pixelFormat=fmt;
                    if (targetMask & 2u) p.colorAttachments[1].pixelFormat=MTLPixelFormatRGBA16Float;
                    auto state=[d newRenderPipelineStateWithDescriptor:p vertexFunction:v fragmentFunction:f error:&error];
                    if (!state || error) {
                        NSLog(@"PSO %@ + %@ format %lu mask %u %@",v.name,f.name,(unsigned long)fmt,targetMask,error);
                        ++failed;
                        return;
                    }
                    auto pass=[xMetalRenderPassDescriptor new];
                    if (targetMask & 1u) pass.colorTexture=texture(fmt,MTLTextureUsageRenderTarget);
                    if (targetMask & 2u) pass.secondaryColorTexture=texture(MTLPixelFormatRGBA16Float,MTLTextureUsageRenderTarget);
                    pass.loadAction=pass.secondaryLoadAction=MTLLoadActionLoad;
                    pass.storeAction=pass.secondaryStoreAction=MTLStoreActionStore;
                    CHECK((!(targetMask & 1u) || pass.colorTexture) && (!(targetMask & 2u) || pass.secondaryColorTexture));
                    auto cmd=[q commandBuffer];
                    auto e=[cmd renderCommandEncoderWithDescriptor:pass];
                    CHECK(e);
                    [e setRenderPipelineState:state];
                    [e setVertexBuffer:b offset:0 atIndex:1];
                    const auto &vert=state.vertex->interpolated();
                    for (auto u:vert.buffers) [e setVertexBytes:b.contents length:u.bytes atIndex:u.index];
                    if (vert.byteBufferIndex!=UINT8_MAX) [e setVertexBuffer:b offset:0 atIndex:vert.byteBufferIndex];
                    if (vert.lookupIndex!=UINT32_MAX) [e setVertexBuffer:b offset:0 atIndex:vert.lookupIndex];
                    const auto &l=state.fragment->interpolated();
                    fetchDiscard=target==Target::FetchDiscard;
                    if (fetchDiscard) {
                        const auto &binary=state.fragment->binary();
                        CHECK(binary.has_kill && l.framebufferMask==1 && l.sampleCount()==1 && binary.texture_count==2);
                    }
                    if (generic) CHECK(l.lookupIndex==7 && l.lookupBytes==table.length && l.byteBufferIndex==8 &&
                                       state.fragment->binary().code_bytes>65536 && state.fragment->binary().needs_pixel_lod &&
                                       state.vertex->binary().constant_vec4s+state.fragment->binary().constant_vec4s<=512);
                    for (auto u:l.buffers) [e setFragmentBuffer:b offset:512 atIndex:u.index];
                    if (l.byteBufferIndex!=UINT8_MAX) [e setFragmentBuffer:b offset:0 atIndex:l.byteBufferIndex];
                    if (l.lookupIndex<31) [e setFragmentBuffer:table offset:0 atIndex:l.lookupIndex];
                    for (unsigned i=0;i<l.sampleCount();++i) {
                        auto s=l.sample(i);
                        auto image=s.shape==2 ? lut : (l.unsignedTextures&(1u<<i)) ? uv : src;
                        [e setFragmentTexture:image atIndex:s.textureIndex];
                        if (!s.inlineSampler.enabled) [e setFragmentSamplerState:sampler atIndex:s.samplerIndex];
                    }
                    [e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:6 indexType:MTLIndexTypeUInt16
                                indexBuffer:ib indexBufferOffset:0];
                    [e endEncoding];
                    expected=&state.fragment->binary();
                    [cmd commit];
                    [cmd waitUntilCompleted];
                    expected=nullptr;
                    if (cmd.error || !cmd.submittedFence || cmd.status!=MTLCommandBufferStatusCompleted) {
                        NSLog(@"draw %@ + %@ format %lu mask %u %@",v.name,f.name,(unsigned long)fmt,targetMask,cmd.error);
                        ++failed;
                    } else ++passed;
                }
            };
            if ([suffix isEqual:@"lph"]) {
                for (auto fmt:{MTLPixelFormatBGRA8Unorm,MTLPixelFormatRGBA16Float,MTLPixelFormatBGR10A2Unorm}) {
                    for (NSString *fs in @[@"fixed_frag_lph_cph",@"fixed_frag_lph_cpf"]) {
                        for (auto target:{Target::None,Target::Color,Target::Fetch})
                            for (bool perspective:{false,true}) run(@"fixed_vert_lph_spc",fs,fmt,1,perspective,target);
                        run(@"fixed_vert_lph_gen",fs,fmt);
                        if (fmt==MTLPixelFormatRGBA16Float)
                            for (unsigned coord:{0u,5u}) for (bool ext:{false,true})
                                run(@"fixed_vert_lph_spc",fs,fmt,1,false,Target::FetchDiscard,coord,ext);
                    }
                }
            }
            for (auto fmt:{MTLPixelFormatBGRA8Unorm,MTLPixelFormatRGBA16Float}) {
                run(@"std_vert1_",@"simple_rim_",fmt);
                run(@"std_vert2_",@"simple_rim_",fmt);
                run(@"variable_blur_vert_",@"displacement_map_",fmt);
                for (unsigned mask:{3u,1u,2u}) {
                    run(@"variable_blur_vert_",@"brim_outline_",fmt,mask);
                    run(@"variable_blur_vert_",@"rim_outline_",fmt,mask);
                }
                run(@"sdf_filter_vert_",@"glass_background_sdf_c_",fmt);
                run(@"sdf_filter_vert_",@"glass_background_sdf_ce_",fmt);
            }
            run(@"std_vert1_",@"brim_init_",MTLPixelFormatRG16Uint);
            run(@"variable_blur_vert_",@"brim_jump_",MTLPixelFormatRG16Uint);
            run(@"sdf_filter_vert_",@"sdf_gen_field_",MTLPixelFormatRGBA16Float);
            run(@"sdf_filter_vert_",@"sdf_gen_gradients_",MTLPixelFormatRGBA16Float);
        }
        printf("QuartzCore SDF PSOs and draws (dual + mask 1/2 subset): %u passed, %u failed, %u submissions\n",
               passed,failed,trace->snapshot().submissions);
        if (argc==4) {
            const auto hits=lib.catalog->graphicsCacheHits();
            printf("SDF %s hits %llu\n",argv[3],hits);
            CHECK(hits==(!strcmp(argv[3],"warm") ? 2*passed : 151));
        }
        if (failed || passed!=102 || trace->snapshot().submissions!=passed) return 1;
        // Verify Fault 1 (draw_lines Float2->float4 + Line/LineStrip) and Fault 2 (same-pass fetch switch,
        // cross-pass RAW/WAR/WAW segment split at passStart, and inline fragment byteBuffer).
        @autoreleasepool {
            std::vector<uint32_t> drawModes;
            unsigned ibDraws = 0, ibClears = 0;
            PointState regs{};
            std::vector<PointState> states;
            uint32_t lastScCntl = 0, drawScCntl = 0;
            std::function<void(HostChannel &, uint64_t, unsigned, unsigned)> scan;
            scan = [&](HostChannel &host, uint64_t va, unsigned words, unsigned level) {
                CHECK(level < 3 && words && words <= 0xfffff);
                auto data = reinterpret_cast<const uint32_t *>(host.translate(va, 4 * words, 1));
                CHECK(ib2_test::walk(data, words, [&](size_t, bool reg, unsigned op, const uint32_t *p, unsigned n) {
                    if (reg) for (unsigned i=0;i<n;++i) regs.update(op+i,p[i]);
                    if (reg && 0x8230 - op < n) lastScCntl = p[0x8230 - op];
                    if (reg && op == 0x88e4 && n >= 1 && p[0]) ++ibClears;
                    if (!reg && op == 0x3f) {
                        CHECK(n == 3);
                        scan(host, ib2_test::address(p), p[2], level + 1);
                    } else if (!reg && op == 0x38) {
                        CHECK(n>=3);
                        regs.vertices=p[2];
                        states.push_back(regs);
                        drawModes.push_back(p[0]);
                        drawScCntl = lastScCntl;
                        ++ibDraws;
                    }
                    return true;
                }));
            };
            trace->inspect = [&](HostChannel &host, const NativeAdrenoAbiSubmitBuffer &ib) {
                CHECK(!(ib.bytes % 4));
                scan(host, ib.iova, uint32_t(ib.bytes / 4), 0);
            };
            // 1a. Pure Lln (fc_vertex_layout=3): fixed_vert_lph_spc + std_vert0_lph with ONLY Float2 position (8B) + Half4 color.
            auto lineOnlyVD = [MTLVertexDescriptor vertexDescriptor];
            lineOnlyVD.attributes[0].format = MTLVertexFormatFloat2;
            lineOnlyVD.attributes[0].bufferIndex = 5;
            lineOnlyVD.attributes[0].offset = 0;
            lineOnlyVD.attributes[3].format = MTLVertexFormatHalf4;
            lineOnlyVD.attributes[3].bufferIndex = 6;
            lineOnlyVD.attributes[3].offset = 0;
            lineOnlyVD.layouts[5].stride = 8;
            lineOnlyVD.layouts[6].stride = 8;
            auto llnVals = [MTLFunctionConstantValues new];
            {
                bool f0 = false; uint8_t l3 = 3, z = 0;
                [llnVals setConstantValue:&f0 type:MTLDataTypeBool atIndex:0];
                [llnVals setConstantValue:&l3 type:MTLDataTypeUChar atIndex:3];
                [llnVals setConstantValue:&f0 type:MTLDataTypeBool atIndex:46];
                [llnVals setConstantValue:&z type:MTLDataTypeUChar atIndex:53];
                [llnVals setConstantValue:&z type:MTLDataTypeUChar atIndex:54];
            }
            auto llnVS = [lib newFunctionWithName:@"fixed_vert_lph_spc" constantValues:llnVals error:&error];
            auto llnFS = [lib newFunctionWithName:@"fixed_frag_lph_cph"];
            {
                auto fvals = [MTLFunctionConstantValues new];
                for (MTLFunctionConstant *c in llnFS.functionConstantsDictionary.allValues) {
                    uint32_t value = 0;
                    if (c.index == 3) value = 3;
                    else if (c.index == 5) value = 1;
                    else if (c.index == 29) value = 63;
                    [fvals setConstantValue:&value type:c.type withName:c.name];
                }
                llnFS = [lib newFunctionWithName:@"fixed_frag_lph_cph" constantValues:fvals error:&error];
            }
            CHECK(llnVS && llnFS && !error);
            auto llnDesc = [MTLRenderPipelineDescriptor new];
            llnDesc.vertexDescriptor = lineOnlyVD;
            llnDesc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
            llnDesc.colorAttachments[0].blendingEnabled = YES;
            llnDesc.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne;
            llnDesc.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
            auto llnPSO = [d newRenderPipelineStateWithDescriptor:llnDesc vertexFunction:llnVS fragmentFunction:llnFS error:&error];
            if (!llnPSO) NSLog(@"llnPSO error: %@", error);
            CHECK(llnPSO && !error);
            auto lineVS = fixed(lib, @"fixed_vert_lph_spc", false, false, Target::Color, 0, false);
            auto colorFS = fixed(lib, @"fixed_frag_lph_cph", false, false, Target::Color, 0, false);
            auto fetchFS = fixed(lib, @"fixed_frag_lph_cph", false, false, Target::FetchDiscard, 0, false);
            auto lineVD = [MTLVertexDescriptor vertexDescriptor];
            lineVD.attributes[0].format = MTLVertexFormatFloat2;
            lineVD.attributes[0].bufferIndex = 5;
            lineVD.attributes[0].offset = 0;
            lineVD.attributes[1].format = MTLVertexFormatFloat2;
            lineVD.attributes[1].bufferIndex = 6;
            lineVD.attributes[1].offset = 0;
            lineVD.attributes[3].format = MTLVertexFormatHalf4;
            lineVD.attributes[3].bufferIndex = 6;
            lineVD.attributes[3].offset = 8;
            lineVD.layouts[5].stride = 8;
            lineVD.layouts[6].stride = 16;
            auto lineDesc = [MTLRenderPipelineDescriptor new];
            lineDesc.vertexDescriptor = lineVD;
            lineDesc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
            lineDesc.colorAttachments[0].blendingEnabled = YES;
            lineDesc.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne;
            lineDesc.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
            auto linePSO = [d newRenderPipelineStateWithDescriptor:lineDesc vertexFunction:lineVS fragmentFunction:colorFS error:&error];
            CHECK(linePSO && !error);
            auto fetchDesc = [MTLRenderPipelineDescriptor new];
            fetchDesc.vertexDescriptor = lineVD;
            fetchDesc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
            auto fetchPSO = [d newRenderPipelineStateWithDescriptor:fetchDesc vertexFunction:lineVS fragmentFunction:fetchFS error:&error];
            CHECK(fetchPSO && !error && fetchPSO.fragment->interpolated().framebufferMask == 1);
            auto pos16 = [d newBufferWithLength:16 options:MTLResourceStorageModeShared];
            auto pos15 = [d newBufferWithLength:15 options:MTLResourceStorageModeShared];
            auto col32 = [d newBufferWithLength:32 options:MTLResourceStorageModeShared];
            auto offscreen = texture(MTLPixelFormatRGBA16Float, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
            auto display = texture(MTLPixelFormatRGBA16Float, MTLTextureUsageRenderTarget);
            CHECK(pos16 && pos15 && col32 && offscreen && display);
            auto bindDraw = [&](xMetalRenderCommandEncoder *e, xMetalRenderPipelineState *pso, xMetalBuffer *pos,
                                xMetalTexture *tex, MTLPrimitiveType prim, NSUInteger count) {
                [e setRenderPipelineState:pso];
                [e setVertexBuffer:pos offset:0 atIndex:5];
                [e setVertexBuffer:(prim==MTLPrimitiveTypePoint ? b : col32) offset:0 atIndex:6];
                for (auto u : pso.vertex->interpolated().buffers)
                    [e setVertexBytes:b.contents length:u.bytes atIndex:u.index];
                const auto &fl = pso.fragment->interpolated();
                for (auto u : fl.buffers) [e setFragmentBuffer:b offset:512 atIndex:u.index];
                if (fl.lookupIndex < 31) [e setFragmentBuffer:table offset:0 atIndex:fl.lookupIndex];
                for (unsigned i = 0; i < fl.sampleCount(); ++i) {
                    auto s = fl.sample(i);
                    [e setFragmentTexture:tex atIndex:s.textureIndex];
                    if (!s.inlineSampler.enabled) [e setFragmentSamplerState:sampler atIndex:s.samplerIndex];
                }
                [e drawPrimitives:prim vertexStart:0 vertexCount:count];
            };
            // 1. Line & LineStrip + 8-byte Float2 extent boundary checks (including pure Lln layout).
            for (unsigned mode = 0; mode < 5; ++mode) {
                drawModes.clear();
                auto before = trace->snapshot().submissions;
                auto pass = [xMetalRenderPassDescriptor new];
                pass.colorTexture = display;
                pass.loadAction = MTLLoadActionLoad;
                pass.storeAction = MTLStoreActionStore;
                auto cmd = [q commandBuffer];
                auto e = [cmd renderCommandEncoderWithDescriptor:pass];
                bindDraw(e, mode == 4 ? llnPSO : linePSO, mode == 2 ? pos15 : pos16, src,
                         mode == 1 ? MTLPrimitiveTypeLineStrip : MTLPrimitiveTypeLine, mode == 3 ? 3 : 2);
                [e endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                if (mode < 2 || mode == 4) {
                    CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted &&
                          trace->snapshot().submissions == before + 1);
                    CHECK(drawModes.size() == 1 && drawModes[0] == (mode == 1 ? 0x183u : 0x182u));
                } else {
                    CHECK(cmd.error && cmd.status == MTLCommandBufferStatusError &&
                          trace->snapshot().submissions == before);
                }
            }
            // 2. Same-pass non-fetch + framebufferFetch pipeline switch in 1 submission.
            {
                drawModes.clear(); ibDraws = 0; lastScCntl = 0; drawScCntl = 0;
                auto before = trace->snapshot().submissions;
                auto pass = [xMetalRenderPassDescriptor new];
                pass.colorTexture = display;
                pass.loadAction = MTLLoadActionClear;
                pass.storeAction = MTLStoreActionStore;
                auto cmd = [q commandBuffer];
                auto e = [cmd renderCommandEncoderWithDescriptor:pass];
                bindDraw(e, linePSO, pos16, src, MTLPrimitiveTypeLine, 2);
                bindDraw(e, fetchPSO, pos16, src, MTLPrimitiveTypeLine, 2);
                [e endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted &&
                      trace->snapshot().submissions == before + 1 && ibDraws == 2 && drawScCntl == 0x18);
            }
            // 3. Cross-pass RAW (blended shared linear target -> sampled) + mid-pass passStart split + WAR reuse.
            {
                drawModes.clear(); ibDraws = 0; ibClears = 0;
                auto before = trace->snapshot().submissions;
                auto cmd = [q commandBuffer];
                auto p1 = [xMetalRenderPassDescriptor new];
                p1.colorTexture = offscreen;
                p1.loadAction = MTLLoadActionClear;
                p1.storeAction = MTLStoreActionStore;
                auto e1 = [cmd renderCommandEncoderWithDescriptor:p1];
                bindDraw(e1, linePSO, pos16, src, MTLPrimitiveTypeLine, 2);
                [e1 endEncoding];
                auto p2 = [xMetalRenderPassDescriptor new];
                p2.colorTexture = display;
                p2.loadAction = MTLLoadActionClear;
                p2.storeAction = MTLStoreActionStore;
                auto e2 = [cmd renderCommandEncoderWithDescriptor:p2];
                // Draw 0 does not touch offscreen; draw 1 samples offscreen -> split before pass 2, keeping pass 2 intact!
                bindDraw(e2, linePSO, pos16, src, MTLPrimitiveTypeLine, 2);
                bindDraw(e2, fetchPSO, pos16, offscreen, MTLPrimitiveTypeLine, 2);
                [e2 endEncoding];
                // Pass 3 reuses offscreen as render target (WAR hazard -> 3rd segment).
                auto e3 = [cmd renderCommandEncoderWithDescriptor:p1];
                bindDraw(e3, linePSO, pos16, src, MTLPrimitiveTypeLine, 2);
                [e3 endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted &&
                      trace->snapshot().submissions == before + 3 && ibDraws == 4);
            }
            // 4. Missing fragment texture (nil) still rejected.
            {
                auto before = trace->snapshot().submissions;
                auto pass = [xMetalRenderPassDescriptor new];
                pass.colorTexture = display;
                pass.loadAction = MTLLoadActionLoad;
                pass.storeAction = MTLStoreActionStore;
                auto cmd = [q commandBuffer];
                auto e = [cmd renderCommandEncoderWithDescriptor:pass];
                bindDraw(e, linePSO, pos16, nil, MTLPrimitiveTypeLine, 2);
                [e endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(cmd.error && cmd.status == MTLCommandBufferStatusError &&
                      trace->snapshot().submissions == before);
            }
            // 5. Inline setFragmentBytes for fragment byteBufferIndex (generic uber shader).
            {
                auto genVS = fixed(lib, @"fixed_vert_lph_gen", true, false, Target::Color, 0, false);
                auto genFS = fixed(lib, @"fixed_frag_lph_cph", true, false, Target::Color, 0, false);
                auto genDesc = [MTLRenderPipelineDescriptor new];
                genDesc.vertexDescriptor = layout();
                genDesc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
                auto genPSO = [d newRenderPipelineStateWithDescriptor:genDesc vertexFunction:genVS fragmentFunction:genFS error:&error];
                CHECK(genPSO && !error);
                auto before = trace->snapshot().submissions;
                auto pass = [xMetalRenderPassDescriptor new];
                pass.colorTexture = display;
                pass.loadAction = MTLLoadActionLoad;
                pass.storeAction = MTLStoreActionStore;
                auto cmd = [q commandBuffer];
                auto e = [cmd renderCommandEncoderWithDescriptor:pass];
                [e setRenderPipelineState:genPSO];
                const auto &vl = genPSO.vertex->interpolated();
                for (auto u : vl.buffers) [e setVertexBytes:b.contents length:u.bytes atIndex:u.index];
                if (vl.byteBufferIndex != UINT8_MAX) [e setVertexBuffer:b offset:0 atIndex:vl.byteBufferIndex];
                if (vl.lookupIndex != UINT32_MAX) [e setVertexBuffer:b offset:0 atIndex:vl.lookupIndex];
                const auto &fl = genPSO.fragment->interpolated();
                CHECK(fl.byteBufferIndex != UINT8_MAX);
                for (auto u : fl.buffers) [e setFragmentBuffer:b offset:512 atIndex:u.index];
                [e setFragmentBytes:b.contents length:256 atIndex:fl.byteBufferIndex];
                [e setFragmentBuffer:table offset:0 atIndex:fl.lookupIndex];
                for (unsigned i = 0; i < fl.sampleCount(); ++i) {
                    auto s = fl.sample(i);
                    auto image = s.shape == 2 ? lut : (fl.unsignedTextures & (1u << i)) ? uv : src;
                    [e setFragmentTexture:image atIndex:s.textureIndex];
                    if (!s.inlineSampler.enabled) [e setFragmentSamplerState:sampler atIndex:s.samplerIndex];
                }
                [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
                [e endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted &&
                      trace->snapshot().submissions == before + 1);
            }
            // An unspecified topology can alternate between point and
            // triangle draws with the exact same generic QuartzCore PSO.
            {
                auto v=fixed(lib,@"fixed_vert_lph_gen",true,false,Target::Color,0,false);
                auto f=fixed(lib,@"fixed_frag_lph_cph",true,false,Target::Color,0,false);
                auto desc=[MTLRenderPipelineDescriptor new];
                desc.vertexDescriptor=layout();
                desc.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA16Float;
                auto state=[d newRenderPipelineStateWithDescriptor:desc vertexFunction:v fragmentFunction:f error:&error];
                CHECK(state && !error && state.vertex->interpolated().declaresPointSize &&
                      !state.vertex->interpolated().pointSize && !state.fragment->interpolated().pointCoord);
                const auto hits=lib.catalog->graphicsCacheHits();
                auto points=[state pointVariant];
                CHECK(points && points!=state && [state pointVariant]==points && points.vertex->interpolated().pointSize &&
                      points.fragment->interpolated().pointCoord);
                if (argc==4 && !strcmp(argv[3],"warm")) CHECK(lib.catalog->graphicsCacheHits()==hits+2);
                auto pass=[xMetalRenderPassDescriptor new];
                pass.colorTexture=display; pass.loadAction=MTLLoadActionLoad; pass.storeAction=MTLStoreActionStore;
                auto cmd=[q commandBuffer];
                auto e=[cmd renderCommandEncoderWithDescriptor:pass];
                [e setRenderPipelineState:state];
                for (auto shader : {state.vertex,points.vertex}) {
                    const auto &vl=shader->interpolated();
                    for (auto u:vl.buffers) [e setVertexBuffer:b offset:0 atIndex:u.index];
                    if (vl.byteBufferIndex!=UINT8_MAX) [e setVertexBuffer:b offset:0 atIndex:vl.byteBufferIndex];
                    if (vl.lookupIndex!=UINT32_MAX) [e setVertexBuffer:table offset:0 atIndex:vl.lookupIndex];
                }
                for (auto shader : {state.fragment,points.fragment}) {
                    const auto &fl=shader->interpolated();
                    for (auto u:fl.buffers) [e setFragmentBuffer:b offset:512 atIndex:u.index];
                    if (fl.byteBufferIndex!=UINT8_MAX) [e setFragmentBuffer:b offset:0 atIndex:fl.byteBufferIndex];
                    if (fl.lookupIndex!=UINT32_MAX) [e setFragmentBuffer:table offset:0 atIndex:fl.lookupIndex];
                    for (unsigned i=0;i<fl.sampleCount();++i) {
                        auto s=fl.sample(i);
                        auto image=s.shape==2?lut:(fl.unsignedTextures&(1u<<i))?uv:src;
                        [e setFragmentTexture:image atIndex:s.textureIndex];
                        if (!s.inlineSampler.enabled) [e setFragmentSamplerState:sampler atIndex:s.samplerIndex];
                    }
                }
                drawModes.clear(); states.clear();
                [e drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:247];
                [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [e drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:251];
                [e endEncoding]; [cmd commit]; [cmd waitUntilCompleted];
                if (cmd.error) NSLog(@"Point generic draw failed %@",cmd.error);
                CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted &&
                      drawModes==std::vector<uint32_t>({0x189,0x184,0x189}) && states.size()==3);
                states[0].verify(247,true);
                CHECK(((states[1].vpc>>16)&255)==255 && !(states[1].pc&0x100));
                for (auto r:states[1].replacement) CHECK(!r);
                states[2].verify(251,true);
            }
            // Specialized point sizes can be constant (layout 1) or a
            // separate float attribute (layout 2). Validate its final byte.
            for (unsigned mode:{1u,2u}) {
                auto function=[&](NSString *name) {
                    auto values=[MTLFunctionConstantValues new];
                    auto fn=[lib newFunctionWithName:name];
                    for (MTLFunctionConstant *c in fn.functionConstantsDictionary.allValues) {
                        uint32_t value=c.index==3?mode:c.index==5?1:c.index==29?63:0;
                        [values setConstantValue:&value type:c.type withName:c.name];
                    }
                    return [lib newFunctionWithName:name constantValues:values error:&error];
                };
                auto v=function(@"fixed_vert_lph_spc"), f=function(@"fixed_frag_lph_cph");
                CHECK(v && f && !error);
                auto desc=[MTLRenderPipelineDescriptor new];
                desc.inputPrimitiveTopology=mode==1?MTLPrimitiveTopologyClassPoint:MTLPrimitiveTopologyClassUnspecified;
                desc.vertexDescriptor=[lineOnlyVD copy];
                if (mode==2) {
                    desc.vertexDescriptor.attributes[4].format=MTLVertexFormatFloat;
                    desc.vertexDescriptor.attributes[4].bufferIndex=7;
                    desc.vertexDescriptor.layouts[7].stride=4;
                }
                desc.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA16Float;
                auto state=[d newRenderPipelineStateWithDescriptor:desc vertexFunction:v fragmentFunction:f error:&error];
                if (error) NSLog(@"Point layout %u failed %@",mode,error);
                CHECK(state && !error);
                const auto count=mode==1?247u:251u;
                const auto draws=mode==1?29u:45u;
                auto size=[d newBufferWithLength:4*count options:MTLResourceStorageModeShared];
                auto shortSize=[d newBufferWithLength:4*count-1 options:MTLResourceStorageModeShared];
                CHECK(size && shortSize);
                for (unsigned test=0;test<3;++test) {
                    auto pass=[xMetalRenderPassDescriptor new];
                    pass.colorTexture=display; pass.loadAction=MTLLoadActionLoad; pass.storeAction=MTLStoreActionStore;
                    auto cmd=[q commandBuffer];
                    auto e=[cmd renderCommandEncoderWithDescriptor:pass];
                    drawModes.clear(); states.clear();
                    const auto before=trace->snapshot().submissions;
                    if (mode==2) [e setVertexBuffer:test==1?shortSize:size offset:0 atIndex:7];
                    if (!test) {
                        for (unsigned i=1;i<draws;++i) bindDraw(e,llnPSO,b,src,MTLPrimitiveTypeLine,2);
                    }
                    bindDraw(e,test==2?llnPSO:state,b,src,test==1 && mode==1?MTLPrimitiveTypeTriangle:MTLPrimitiveTypePoint,count);
                    [e endEncoding]; [cmd commit]; [cmd waitUntilCompleted];
                    if (test) {
                        CHECK(cmd.error && cmd.status==MTLCommandBufferStatusError &&
                              trace->snapshot().submissions==before && states.empty());
                    } else {
                        if (cmd.error) NSLog(@"Point layout %u draw failed %@",mode,cmd.error);
                        CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted &&
                              states.size()==draws && drawModes.back()==0x189);
                        states.back().verify(count,false);
                    }
                }
            }
            puts("PASS QuartzCore native 247/251 points, 29/45 draws, PSIZE, S/T, both IJ modes, topology and size bounds");
            puts("PASS QuartzCore draw_lines (Float2->float4 8B range, Line/LineStrip), same-pass fetch switch, cross-pass RAW/WAR/passStart split, and inline fs byteBuffer");
        }
        return 0;
    }
}
