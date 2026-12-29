// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalIOSurface.h"
#import "../xMetalRender.h"
#import "../NativeImage.hpp"
#import "../xMetalLibrary.h"
#import "../System/LibraryFiles.h"
#include "A840Context.hpp"
#include "A840Texture.hpp"
#include <xMetal/tests/A8xxRenderOracle.hpp>
#include "IB2Oracle.hpp"
#include "PrivateMask.hpp"
#include "TimelineChannel.hpp"

using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (MipTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

@interface xMetalComputePipelineState (MipTest)
- (BOOL)isGeneralCompute;
@end

@interface xMetalCommandBuffer (ResolveTest)
- (xMetalRenderCommandEncoder *)replayRenderPass:(MTLRenderPassDescriptor *)pass;
@end

struct Plane {
    uint64_t pixels,flags;
    bool operator==(Plane p) const { return pixels==p.pixels && flags==p.flags; }
};

static Plane plane(xMetalTexture *t,unsigned level)
{
    auto image=mipImage(t);
    image.baseLevel+=level;
    image.viewLevels=1;
    xmetal::a8xx::ImageView v{};
    CHECK(bindImage(image,t.backing->gpuAddress(),t.backing->length(),v));
    return {v.pixels,v.metadata};
}

struct Capture {
    Plane a[10],b;
    unsigned count=0,stores=0,levels=0,destinationOrigin=0;
    bool half=false;
    void inspect(HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib)
    {
        auto *p=reinterpret_cast<const uint32_t *>(host.translate(ib.iova,ib.bytes,1));
        constexpr auto common=sm8850gpu::context::commonWords;
        CHECK(p && ib.bytes>common*4 && std::equal(p,p+common,sm8850gpu::context::prefix.begin()));
        if (stores<2) {
            a8xx_test::PassTrace pass;
            CHECK(pass.decode(p+common,ib.bytes/4-common) && pass.clears && pass.stores);
            CHECK(pass.transfers.back().base==(stores?b:a[0]).pixels);
            if (half) CHECK(pass.rbMrt0==98 && pass.spMrt0==98 && bool(pass.compressed)==!stores);
            ++stores;
            return;
        }
        CHECK(ib.bytes>4*sm8850gpu::context::blitPrefix.size());
        CHECK(p[common]==sm8850gpu::pkt7(0x65,1) && p[common+1]==12 &&
              ((p[common+2]>>8)&0x3ffff)==0x88e5);
        Plane src{},dst{},tmp{};
        auto addr=[](const uint32_t *q){return q[0]|(uint64_t(q[1])<<32);};
        unsigned steps=0,invalidates=0,rectangles=0,fp16=0;
        CHECK(count<5);
        const bool mip=count==4,alias=count==0 || count==3;
        for (unsigned i=0;i<ib.bytes/4;) {
            const auto h=p[i++],type=h>>28,n=h&(type==4?127:16383);
            CHECK((type==4 || type==7) && i+n<=ib.bytes/4);
            if (type==4) {
                const auto reg=(h>>8)&0x3ffff;
                if (half && (reg==0x8500 || reg==0x8c00)) {
                    CHECK(n==1 && ((p[i]>>24)&7)==3 && ((p[i]>>8)&255)==98);
                    ++fp16;
                }
                if (half && reg==0xa9bf) {
                    CHECK(n==1 && (p[i]&1) && ((p[i]>>3)&255)==98);
                    ++fp16;
                }
                if (reg==0x8501 && !mip)
                    CHECK(n==4 && p[i]==0 && p[i+1]==7*256 && p[i+2]==0 && p[i+3]==7*256);
                if (reg==0x8505 && !mip) {
                    const unsigned tl=alias && !steps ? 0 : destinationOrigin;
                    CHECK(n==2 && p[i]==tl && p[i+1]==tl+0x70007);
                    ++rectangles;
                }
                if (reg==0xb2c0) {
                    CHECK(n==5 && bool(p[i]&0x10000)==mip);
                    if (half) CHECK((p[i]&255)==98);
                    src.pixels=addr(p+i+2);
                }
                if (reg==0x8c17) {
                    CHECK(n==4);
                    if (half) CHECK((p[i]&255)==98);
                    dst.pixels=addr(p+i+1);
                }
                if (reg==0xb2ca || reg==0x8c20) {
                    CHECK(n==3);
                    (reg==0xb2ca?src:dst).flags=addr(p+i);
                }
            } else if (((h>>16)&127)==44) {
                CHECK(src.pixels && dst.pixels && src.pixels!=dst.pixels);
                if (mip) CHECK(steps+1<levels && src==a[steps] && dst==a[steps+1]);
                else {
                    CHECK(src==(steps?tmp:count&1?b:a[0]));
                    if (alias && !steps) {
                        CHECK(!dst.flags && dst.pixels!=a[0].pixels && dst.pixels!=b.pixels);
                        tmp=dst;
                    } else CHECK(dst==(count&2?b:a[0]));
                }
                src=dst={};
                ++steps;
            } else if (((h>>16)&127)==58 && steps) {
                CHECK(i>=2 && p[i-2]==sm8850gpu::cpWaitForIdle);
                ++invalidates;
            }
            i+=n;
        }
        CHECK(steps==(mip?levels-1:alias?2u:1u) && invalidates==steps-mip && (mip || rectangles==steps));
        if (half) CHECK(fp16==(alias?6u:3u));
        ++count;
    }
};

static void repeatedOverlappingCopy(xMetalDevice *device,xMetalCommandQueue *queue,TimelineChannel &trace)
{
    auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                               width:64 height:64 mipmapped:YES];
    desc.storageMode=MTLStorageModePrivate;
    desc.usage=MTLTextureUsageShaderRead|MTLTextureUsageRenderTarget;
    auto texture=[device newTextureWithDescriptor:desc];
    auto view=[texture newTextureViewWithPixelFormat:desc.pixelFormat textureType:MTLTextureType2D
                                              levels:NSMakeRange(0,1) slices:NSMakeRange(0,1)];
    CHECK(texture && view && view.backing==texture.backing);
    const Plane image=plane(texture,0);
    CHECK(image.flags);
    unsigned roots=0;
    trace.inspect=[&](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
        const auto *words=reinterpret_cast<const uint32_t *>(host.translate(ib.iova,ib.bytes,1));
        Plane src{}, dst{}, scratch{};
        unsigned copies=0, waits=0;
        CHECK(ib2_test::walk(words,ib.bytes/4,
            [&](size_t,bool reg,uint32_t key,const uint32_t *p,unsigned n) {
                if (reg && key==0xb2c0) {
                    CHECK(n==5);
                    src.pixels=ib2_test::address(p+2);
                } else if (reg && key==0x8c17) {
                    CHECK(n==4);
                    dst.pixels=ib2_test::address(p+1);
                } else if (reg && (key==0xb2ca || key==0x8c20)) {
                    CHECK(n==3);
                    (key==0xb2ca ? src : dst).flags=ib2_test::address(p);
                } else if (!reg && key==58 && copies) {
                    ++waits;
                } else if (!reg && key==44) {
                    if (copies==0) {
                        CHECK(src==image && dst.pixels && dst.pixels!=image.pixels && !dst.flags);
                        scratch=dst;
                    } else {
                        CHECK(copies==1 && src==scratch && dst==image && waits==1);
                    }
                    src=dst={};
                    ++copies;
                }
                return true;
            }));
        if (copies) {
            CHECK(copies==2 && waits==2);
            ++roots;
        }
    };
    trace.allow(1);
    auto cmd=[queue commandBuffer];
    auto blit=[cmd blitCommandEncoder];
    for (unsigned i=0;i<2;++i)
        [blit copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
                   sourceSize:MTLSizeMake(8,8,1) toTexture:view destinationSlice:0 destinationLevel:0
             destinationOrigin:MTLOriginMake(4,4,0)];
    [blit endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(!cmd.error && cmd.submittedFence && roots==2);
    trace.inspect=nullptr;
    std::puts("PASS two consecutive overlapping copies between views of one compressed texture");
}

static void sampledPetal(xMetalDevice *device,xMetalCommandQueue *queue,TimelineChannel &trace,unsigned slot)
{
    using namespace xmetal::a8xx;
    using private_mask::descriptor;
    const auto petal=private_mask::celosia[slot];
    const auto levels=petal.levels;
    auto upload=[device newTextureWithDescriptor:descriptor(MTLStorageModeShared,petal)];
    auto readback=[device newTextureWithDescriptor:descriptor(MTLStorageModeShared,petal)];
    auto desc=descriptor(MTLStorageModePrivate,petal);
    auto image=[device newTextureWithDescriptor:desc];
    CHECK(upload && readback && image);
    if (!slot) CHECK(upload.allocatedSize==1404928 && readback.allocatedSize==1404928 && image.allocatedSize==1425408);
    CHECK(!image.backing->contents() && image.usage==MTLTextureUsageShaderRead && image.mipmapLevelCount==levels);
    const auto bytes=image.backing->length(), base=image.backing->gpuAddress();
    for (unsigned i=0;i<levels;++i) {
        auto view=[image newTextureViewWithPixelFormat:petal.format textureType:MTLTextureType2D
                     levels:NSMakeRange(i,1) slices:NSMakeRange(0,1)];
        CHECK(view && view.mipBase==i && view.backing==image.backing && view.usage==image.usage);
        ImageSpec render{};
        ImageLayout layout{};
        CHECK(!colorSurface(view,render,layout));
        ImageView ref{};
        CHECK(bindImage(mipImage(view),base,bytes,ref) && ref.layout.tiled);
        const bool bgra=petal.format==MTLPixelFormatBGRA8Unorm;
        CHECK(bool(ref.metadata)==bgra);
        const unsigned side=petal.side>>i;
        using xmetal::air::TextureFormat;
        xmetal::air::TextureBinding b{0,bgra?TextureFormat::BGRA8Unorm:TextureFormat::R8Unorm,1,side,side,1,1,1,
            1,base,bytes,0,view.bytesPerRow,false,{uint16_t(petal.side),uint16_t(petal.side),uint8_t(levels),uint8_t(i),false}};
        std::array<uint32_t,16> words{};
        CHECK(sm8850gpu::compute::texture_detail::fragmentView(words.data(),b,bytes,true) && words==ref.sampled);
    }
    desc.mipmapLevelCount=levels+1;
    CHECK(![device newTextureWithDescriptor:desc]);
    desc.mipmapLevelCount=levels;
    desc.usage|=MTLTextureUsageShaderWrite;
    CHECK(![device newTextureWithDescriptor:desc]);
    for (bool generate:{false,true}) {
        unsigned ibs=0;
        trace.inspect=[&](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
            const bool mip=generate && ibs==1, output=ibs>=(generate ? 2 : levels);
            const auto *words=reinterpret_cast<const uint32_t *>(host.translate(ib.iova,ib.bytes,1));
            const auto &prefix=sm8850gpu::context::blitPrefix;
            CHECK(ib.bytes>4*prefix.size() && std::equal(prefix.begin(),prefix.end(),words));
            unsigned blits=0,invalidates=0;
            Plane src{},dst{};
            CHECK(ib2_test::walk(words+prefix.size(),ib.bytes/4-prefix.size(),
                [&](size_t,bool reg,uint32_t key,const uint32_t *p,uint32_t n) {
                    const unsigned i=mip ? blits : output ? ibs-(generate ? 2 : levels) : ibs;
                    if (reg && key==0xb2c0) {
                        CHECK(n==5 && i<levels && bool(p[0]&0x10000)==mip);
                        src.pixels=ib2_test::address(p+2);
                        if (!slot) {
                            CHECK((p[0]&0x103ff)==(mip?0x10303u:output?0x303u:3u));
                            CHECK(p[4]==(std::max(1024u>>i,mip||output?128u:64u)<<3));
                        }
                    } else if (reg && key==0x8c17) {
                        CHECK(n==4 && i+mip<levels);
                        dst.pixels=ib2_test::address(p+1);
                        if (!slot) {
                            CHECK((p[0]&0x13ff)==(output?3u:0x303u));
                            CHECK(p[3]==(std::max(1024u>>(i+mip),output?64u:128u)>>6));
                        }
                    } else if (reg && (key==0xb2ca || key==0x8c20)) {
                        CHECK(n==3);
                        (key==0xb2ca?src:dst).flags=ib2_test::address(p);
                    } else if (!reg && key==44) {
                        CHECK(src==plane(output||mip?image:upload,i) && dst==plane(output?readback:image,i+mip));
                        ++blits;
                        src=dst={};
                    } else if (!reg && key==58) ++invalidates;
                    return true;
                }));
            CHECK(blits==(mip ? levels-1 : 1) && invalidates==blits-mip);
            ++ibs;
        };
        auto cmd=generate ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
        CHECK(private_mask::transfer(cmd,upload,image,readback,generate) && cmd.submittedFence);
        CHECK(ibs==(generate ? 2+levels : 2*levels));
        trace.inspect=nullptr;
    }
    std::printf("PASS Mercury slot %u: %u sampler views, %u uploads, %u filter steps, %u readbacks in 2 submissions\n",
                slot,levels,levels+1,levels-1,levels*2);
    if (slot) return;
    auto input=[device newBufferWithLength:512 options:MTLResourceStorageModeShared];
    auto output=[device newBufferWithLength:512 options:MTLResourceStorageModeShared];
    unsigned packets=0;
    trace.inspect=[&](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
        const auto *words=reinterpret_cast<const uint32_t *>(host.translate(ib.iova,ib.bytes,1));
        const auto &prefix=sm8850gpu::context::blitPrefix;
        CHECK(ib.bytes>4*prefix.size() && std::equal(prefix.begin(),prefix.end(),words));
        unsigned count=0, invalidates=0;
        uint32_t type=0, first=0, last=0;
        uint64_t src=0,dst=0;
        CHECK(ib2_test::walk(words+prefix.size(),ib.bytes/4-prefix.size(),
            [&](size_t,bool reg,uint32_t key,const uint32_t *p,uint32_t n) {
                if (reg && key==0xb2d2) { CHECK(n==1); type=p[0]>>29; }
                if (reg && key==0xb2c0) {
                    CHECK(n==5 && p[4]==((packets?128u:41u)<<3));
                    src=ib2_test::address(p+2);
                }
                if (reg && key==0x8c17) {
                    CHECK(n==4 && p[3]==(packets?0u:2u));
                    dst=ib2_test::address(p+1);
                }
                if (reg && key==0x8501) {
                    CHECK(n==4 && p[0]==(packets?4u:0u)*256 && p[1]==p[0]+22*256);
                    CHECK(p[2]==(packets?6u+count:0u)*256 && p[3]==p[2]+(packets?0u:7u*256));
                }
                if (reg && key==0x8505) { CHECK(n==2); first=p[0]; last=p[1]; }
                if (!reg && key==58) ++invalidates;
                if (!reg && key==44) {
                    CHECK(type==(packets?1u:5u));
                    if (packets) {
                        CHECK(src==plane(image,5).pixels && !(dst&63) && first<64 && last==first+22);
                        CHECK(dst+first==output.gpuAddress+18+count*47);
                    } else {
                        CHECK(src==input.gpuAddress+13 && dst==plane(image,5).pixels);
                        CHECK(first==0x60004 && last==0xd001a);
                    }
                    ++count;
                }
                return true;
            }));
        CHECK(count==(packets?8u:1u) && invalidates==1);
        ++packets;
    };
    auto direct=[queue commandBufferWithUnretainedReferences];
    CHECK(private_mask::patch(direct,image,input,output) && direct.submittedFence && packets==2);
    trace.inspect=nullptr;
    auto shortInput=[device newBufferWithLength:322 options:MTLResourceStorageModeShared];
    auto shortOutput=[device newBufferWithLength:369 options:MTLResourceStorageModeShared];
    for (bool write:{true,false}) {
        auto invalid=[queue commandBuffer];
        CHECK(!private_mask::patch(invalid,image,write?shortInput:input,write?output:shortOutput));
        CHECK(!invalid.submittedFence && invalid.status==MTLCommandBufferStatusError);
    }
    std::puts("PASS private R8 L5 unaligned buffer upload, 8 readback rows, two insufficient final rows rejected");
}

static void privateLevelTransfers(xMetalDevice *d, xMetalCommandQueue *queue, TimelineChannel &trace)
{
    using namespace xmetal::a8xx;
    struct Case { MTLPixelFormat pixel, raw; MTLTextureUsage usage; bool optimized; };
    constexpr Case cases[] = {
        {MTLPixelFormatBGRA8Unorm_sRGB, MTLPixelFormatBGRA8Unorm, MTLTextureUsageShaderRead, true},
        {MTLPixelFormatRGBA8Unorm_sRGB, MTLPixelFormatRGBA8Unorm, MTLTextureUsageRenderTarget, true},
        {MTLPixelFormatBGRA8Unorm, MTLPixelFormatBGRA8Unorm, MTLTextureUsageUnknown, false},
        {MTLPixelFormatR8Unorm, MTLPixelFormatR8Unorm, MTLTextureUsageShaderRead, true},
    };
    trace.allow(std::size(cases));
    for (auto [fmt,raw,usage,optimized] : cases) @autoreleasepool {
        auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:128 height:64 mipmapped:NO];
        desc.storageMode = MTLStorageModePrivate;
        desc.usage = usage;
        desc.allowGPUOptimizedContents = optimized;
        auto texture = [d newTextureWithDescriptor:desc];
        auto in = [d newBufferWithLength:4096 options:0];
        auto out = [d newBufferWithLength:4096 options:0];
        auto shortBuffer = [d newBufferWithLength:4095 options:0];
        CHECK(texture && !texture.mipRoot && !texture.backing->contents() && in && out && shortBuffer);
        auto spec = attachmentImage(raw,MTLStorageModePrivate,128,64,1,0);
        if (!optimized) spec.placement = Placement::Tiled;
        ImageView v{};
        CHECK(bindImage(spec,texture.backing->gpuAddress(),texture.backing->length(),v));
        const unsigned cpp = v.layout.bytesPerPixel;
        unsigned transfers = 0;
        trace.inspect = [&](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
            auto p = reinterpret_cast<const uint32_t *>(host.translate(ib.iova,ib.bytes,1));
            const auto &prefix = sm8850gpu::context::blitPrefix;
            CHECK(ib.bytes > 4*prefix.size() && std::equal(prefix.begin(),prefix.end(),p));
            Plane src{},dst{};
            const bool read = transfers != 0;
            unsigned count = 0, invalidates = 0;
            CHECK(ib2_test::walk(p+prefix.size(),ib.bytes/4-prefix.size(),
                [&](size_t,bool reg,uint32_t key,const uint32_t *words,uint32_t n) {
                    if (reg && key == 0xb2c0) {
                        CHECK(n == 5 && words[4] == (read ? v.layout.rowBytes : 256u)*8);
                        if (read) CHECK(words[0] == v.src2D);
                        src.pixels = ib2_test::address(words+2);
                    }
                    if (reg && key == 0x8c17) {
                        CHECK(n == 4 && words[3] == (read ? 256u : v.layout.rowBytes)/64);
                        if (!read) CHECK(words[0] == v.dst2D);
                        dst.pixels = ib2_test::address(words+1);
                    }
                    if (reg && (key == 0xb2ca || key == 0x8c20)) {
                        CHECK(n == 3);
                        (key == 0xb2ca ? src : dst).flags = ib2_test::address(words);
                    }
                    if (reg && key == 0x8505) {
                        CHECK(n == 2 && words[0] == (read ? 0u : 0x60004u) && words[1] == words[0]+0xf003f);
                    }
                    if (!reg && key == 58) ++invalidates;
                    if (!reg && key == 44) {
                        CHECK((read ? src : dst) == (Plane{v.pixels,v.metadata}));
                        CHECK((read ? dst : src) == (Plane{read ? out.gpuAddress : in.gpuAddress,0}));
                        ++count;
                    }
                    return true;
                }));
            CHECK(count == 1 && invalidates == 1);
            ++transfers;
        };
        auto run = [&](xMetalBuffer *a,xMetalBuffer *b,NSUInteger span) {
            auto cmd = [queue commandBufferWithUnretainedReferences];
            auto blit = [cmd blitCommandEncoder];
            const auto size = MTLSizeMake(64,16,1);
            const auto origin = MTLOriginMake(4,6,0);
            [blit copyFromBuffer:a sourceOffset:0 sourceBytesPerRow:256 sourceBytesPerImage:span sourceSize:size
                       toTexture:texture destinationSlice:0 destinationLevel:0 destinationOrigin:origin];
            [blit copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:origin sourceSize:size
                         toBuffer:b destinationOffset:0 destinationBytesPerRow:256 destinationBytesPerImage:span];
            [blit endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            return cmd;
        };
        if (cpp == 4) {
            CHECK(!run(shortBuffer,out,4096).submittedFence && !run(in,shortBuffer,4096).submittedFence);
            CHECK(!run(in,out,4092).submittedFence && !transfers);
        }
        CHECK(!run(in,out,NSUIntegerMax).submittedFence && !transfers);
        auto valid = run(in,out,4096);
        CHECK(valid.submittedFence && !valid.error && valid.status == MTLCommandBufferStatusCompleted && transfers == 2);
        trace.inspect = nullptr;
    }
    std::puts("PASS private single-level BGRA/RGBA sRGB, BGRA and R8, 8 A2D transfers, metadata and plane bounds");
}

static void ownedResolves(xMetalDevice *d,xMetalCommandQueue *queue,TimelineChannel &trace)
{
    auto ms=[&](MTLPixelFormat format) {
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:900 height:900 mipmapped:NO];
        td.textureType=MTLTextureType2DMultisample;
        td.sampleCount=4;
        td.storageMode=MTLStorageModeMemoryless;
        td.usage=MTLTextureUsageRenderTarget;
        return [d newTextureWithDescriptor:td];
    };
    auto color=ms(MTLPixelFormatBGRA8Unorm_sRGB);
    auto depth=ms(MTLPixelFormatDepth32Float_Stencil8);
    CHECK(color && depth && !color.allocatedSize && !depth.allocatedSize);
    trace.allow(2);
    for (auto usage:{MTLTextureUsageUnknown,MTLTextureUsageShaderRead}) @autoreleasepool {
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:color.pixelFormat width:900 height:900 mipmapped:NO];
        td.storageMode=MTLStorageModeShared;
        td.usage=usage;
        auto dst=[d newTextureWithDescriptor:td];
        CHECK(dst && dst.bytesPerRow==3648 && dst.allocatedSize>=3648*900 && dst.usage==usage);
        xmetal::a8xx::ImageSpec spec{};
        xmetal::a8xx::ImageLayout layout{};
        CHECK(!attachmentSurface(dst,spec,layout) && resolveSurface(dst,spec,layout));
        unsigned stores=0,averages=0;
        trace.inspect=[&](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
            auto data=reinterpret_cast<const uint32_t *>(host.translate(ib.iova,ib.bytes,1));
            CHECK(ib2_test::walk(data,ib.bytes/4,[&](size_t,bool reg,uint32_t key,const uint32_t *w,unsigned n){
                if (reg && key==0xb2c0) {
                    // GMEM input, sRGB, four samples and average resolve.
                    CHECK(n==5 && (w[0]&0x4e300u)==0x4a200u);
                    ++averages;
                }
                if (reg && key==0x8c17 && n==4) {
                    CHECK(ib2_test::address(w+1)==dst.backing->gpuAddress() && w[3]==3648/64);
                    ++stores;
                }
                return true;
            }));
        };
        auto p=[MTLRenderPassDescriptor renderPassDescriptor];
        auto c=p.colorAttachments[0];
        c.texture=(id)color;
        c.resolveTexture=(id)dst;
        c.loadAction=MTLLoadActionClear;
        c.clearColor=MTLClearColorMake(1,0,0,1);
        c.storeAction=MTLStoreActionMultisampleResolve;
        p.depthAttachment.texture=p.stencilAttachment.texture=(id)depth;
        p.depthAttachment.loadAction=p.stencilAttachment.loadAction=MTLLoadActionDontCare;
        p.depthAttachment.storeAction=p.stencilAttachment.storeAction=MTLStoreActionDontCare;
        auto cmd=[queue commandBuffer];
        auto enc=[cmd replayRenderPass:p];
        CHECK(enc);
        [enc endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(cmd.status==MTLCommandBufferStatusCompleted && !cmd.error && stores && averages==stores);
        trace.inspect=nullptr;
        c.resolveTexture=(id)color;
        CHECK(![[queue commandBuffer] replayRenderPass:p]);
        c.resolveTexture=nil;
        c.texture=(id)dst;
        c.storeAction=MTLStoreActionStore;
        p.depthAttachment.texture=p.stencilAttachment.texture=nil;
        CHECK(![[queue commandBuffer] replayRenderPass:p]);
    }
    std::puts("PASS 900x900 BGRA sRGB memoryless 4x + D32FS8, owned resolve-only targets, alias and MRT refusals");
}

static void sampledTransfers(xMetalDevice *d,xMetalCommandQueue *queue,TimelineChannel &trace)
{
    trace.allow(6);
    for(auto fmt:{MTLPixelFormatR8Unorm,MTLPixelFormatBGRA8Unorm_sRGB,MTLPixelFormatBGRA8Unorm})
        for(auto usage:{MTLTextureUsageShaderRead,MTLTextureUsageUnknown}) @autoreleasepool {
            auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:256 height:256 mipmapped:NO];
            td.storageMode=MTLStorageModeShared;
            td.usage=MTLTextureUsageShaderRead;
            auto a=[d newTextureWithDescriptor:td];
            td.storageMode=MTLStorageModePrivate;
            td.usage=usage;
            auto b=[d newTextureWithDescriptor:td];
            CHECK(a && b && !b.backing->contents());
            using namespace xmetal::a8xx;
            ImageView v{};
            auto spec=attachmentImage(fmt==MTLPixelFormatBGRA8Unorm_sRGB?MTLPixelFormatBGRA8Unorm:fmt,
                                      MTLStorageModePrivate,256,256,1,0);
            CHECK(bindImage(spec,b.backing->gpuAddress(),b.backing->length(),v));
            unsigned copies=0;
            trace.inspect=[&](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
                auto data=reinterpret_cast<const uint32_t *>(host.translate(ib.iova,ib.bytes,1));
                auto shared=a.backing->gpuAddress();
                auto from=copies ? v.pixels : shared;
                auto to=copies ? shared : v.pixels;
                bool src=false,dst=false;
                CHECK(ib2_test::walk(data,ib.bytes/4,[&](size_t,bool reg,uint32_t key,const uint32_t *w,unsigned n){
                    if (reg && key==0xb2c0) {
                        CHECK(n==5 && ib2_test::address(w+2)==from);
                        if (copies) CHECK(w[0]==v.src2D);
                        src=true;
                    }
                    if (reg && key==0x8c17) {
                        CHECK(n==4 && ib2_test::address(w+1)==to);
                        if (!copies) CHECK(w[0]==v.dst2D);
                        dst=true;
                    }
                    return true;
                }));
                CHECK(src && dst);
                ++copies;
            };
            auto cmd=[queue commandBuffer];
            auto e=[cmd blitCommandEncoder];
            for (bool read:{false,true})
                [e copyFromTexture:read?b:a sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
                    sourceSize:MTLSizeMake(256,256,1) toTexture:read?a:b destinationSlice:0 destinationLevel:0
                    destinationOrigin:MTLOriginMake(0,0,0)];
            [e endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status==MTLCommandBufferStatusCompleted && !cmd.error && copies==2);
            trace.inspect=nullptr;
        }
    std::puts("PASS shared sampled to private read-only/unknown and back, 12 A2D copies, raw sRGB descriptors");
}

static void cameraMipDispatch(xMetalDevice *device,xMetalTexture *root,xMetalTexture *leaf,
                              TimelineChannel &trace,const char *path)
{
    NSError *error=nil;
    auto library=[device newLibraryWithFile:@(path) error:&error];
    CHECK(library && !error);
    auto queue=[device newCommandQueue];
    auto swap=MTLTextureSwizzleChannelsMake(MTLTextureSwizzleBlue,MTLTextureSwizzleGreen,
                                            MTLTextureSwizzleRed,MTLTextureSwizzleAlpha);
    auto invalid=[root newTextureViewWithPixelFormat:root.pixelFormat textureType:MTLTextureType2D
                                              levels:NSMakeRange(0,1) slices:NSMakeRange(0,1) swizzle:swap];
    CHECK(invalid && !(invalid.usage & MTLTextureUsageShaderWrite));
    trace.allow(10);
    unsigned launches=0;
    for (bool rw:{false,true}) {
        auto fn=[library newFunctionWithName:rw ? @"scaleBiasClampTexture" : @"clearTexture"];
        auto state=[device newComputePipelineStateWithFunction:fn error:&error];
        CHECK(state && state.isGeneralCompute && !error);
        for (unsigned i=0;i<6;++i) @autoreleasepool {
            auto t=i==5 ? invalid : i==4 ? root : i==2 ? leaf :
                [root newTextureViewWithPixelFormat:root.pixelFormat textureType:MTLTextureType2D
                                             levels:NSMakeRange(i,1) slices:NSMakeRange(0,1)];
            CHECK(t);
            auto spec=mipImage(root);
            spec.baseLevel=i<4 ? i : 0;
            spec.viewLevels=1;
            xmetal::a8xx::ImageView ref{};
            CHECK(bindImage(spec,root.backing->gpuAddress(),root.backing->length(),ref));
            const auto before=launches;
            trace.inspect=[&](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
                auto p=reinterpret_cast<const uint32_t *>(host.translate(ib.iova,ib.bytes,1));
                uint64_t table=0;
                CHECK(ib2_test::walk(p,ib.bytes/4,[&](size_t,bool reg,uint32_t key,const uint32_t *w,unsigned n) {
                    if (reg && key==0xa9f8 && n==2) table=ib2_test::address(w);
                    if (!reg && key==0x33) {
                        CHECK(table && n==4 && w[1]==t.width && w[2]==t.height && w[3]==1);
                        auto words=reinterpret_cast<const uint32_t *>(host.translate(table+(rw?128:0),64,1));
                        CHECK(std::equal(ref.storage.begin(),ref.storage.end(),words));
                        ++launches;
                    }
                    return true;
                }));
            };
            auto cmd=i==2 ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
            auto enc=[cmd computeCommandEncoder];
            [enc setComputePipelineState:state];
            if (rw) {
                const float scale=1, bias=0;
                [enc setBytes:&scale length:sizeof(scale) atIndex:0];
                [enc setBytes:&bias length:sizeof(bias) atIndex:1];
            }
            [enc setTexture:t atIndex:0];
            [enc dispatchThreadgroups:MTLSizeMake(t.width,t.height,1) threadsPerThreadgroup:MTLSizeMake(1,1,1)];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            trace.inspect=nullptr;
            if (t==invalid) CHECK(cmd.status==MTLCommandBufferStatusError && cmd.error && !cmd.submittedFence && launches==before);
            else CHECK(cmd.status==MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence && launches==before+1);
        }
    }
    CHECK(launches==10);
    std::puts("PASS CMCapture private RGBA16F root and four mip views, 10 PM4 storage descriptors, 2 read-only refusals");
}

static void privateStorageMips(xMetalDevice *device, TimelineChannel &trace, const char *camera)
{
    using namespace xmetal::a8xx;
    constexpr auto format=MTLPixelFormatRGBA16Float;
    auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:8 height:8 mipmapped:YES];
    desc.resourceOptions=MTLResourceStorageModePrivate;
    desc.usage=MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
    desc.allowGPUOptimizedContents=YES;
    auto t=[device newTextureWithDescriptor:desc];
    CHECK(t && t.mipRoot==t && t.mipmapLevelCount==4 && t.usage==desc.usage &&
          t.storageMode==MTLStorageModePrivate && !t.backing->contents() && t.allowGPUOptimizedContents);
    const auto base=t.backing->gpuAddress(), bytes=t.backing->length();
    const auto slice=NSMakeRange(0,1);
    auto chain=mipImage(t);
    ImageView bound{};
    CHECK(chain.usage==(Sampled|Storage) && chain.placement==Placement::Linear && chain.viewLevels==4 &&
          bindImage(chain,base,bytes,bound) && bound.layout.bytes==bytes && !bound.layout.tiled && !bound.metadata);
    uint64_t end=0;
    for (unsigned i=0;i<4;++i) {
        auto v=[t newTextureViewWithPixelFormat:format textureType:MTLTextureType2D levels:NSMakeRange(i,1) slices:slice];
        NSUInteger off,pitch;
        CHECK(v && v.backing==t.backing && v.usage==t.usage && v.width==(8u>>i) && v.height==v.width &&
              [t mip:i offset:&off pitch:&pitch] && pitch==v.bytesPerRow && off>=end && pitch>=8*v.width);
        end=off+pitch*v.height;
        CHECK(end<=bytes && ![v mip:1 offset:&off pitch:&pitch]);
        const auto spec=mipImage(v);
        CHECK(spec.levels==4 && spec.baseLevel==i && spec.viewLevels==1 &&
              bindImage(spec,base,bytes,bound) && bound.pixels==base+off && bound.layout.rowBytes==pitch &&
              !bindImage(spec,base,bytes-1,bound));
        xmetal::air::TextureBinding b{0,xmetal::air::TextureFormat::RGBA16Float,3,8u>>i,8u>>i,1,1,1,
            1,base,bytes,off,pitch,true,{8,8,4,uint8_t(i),false}};
        for (bool store:{false,true}) {
            std::array<uint32_t,16> words{};
            CHECK(sm8850gpu::compute::texture_detail::descriptor(words.data(),b,bound.layout.layerBytes,store) &&
                  words==(store ? bound.storage : bound.sampled) && words!=decltype(words){});
        }
    }
    auto sub=[t newTextureViewWithPixelFormat:MTLPixelFormatRGBA16Unorm textureType:MTLTextureType2D
                                      levels:NSMakeRange(1,2) slices:slice];
    auto leaf=[sub newTextureViewWithPixelFormat:format textureType:MTLTextureType2D levels:NSMakeRange(1,1) slices:slice];
    CHECK(sub && sub.usage==t.usage && leaf && leaf.mipBase==2 && leaf.parentRelativeLevel==1 &&
          plane(leaf,0)==plane(t,2));
    if (camera) cameraMipDispatch(device,t,leaf,trace,camera);
    CHECK(![sub newTextureViewWithPixelFormat:format textureType:MTLTextureType2D levels:NSMakeRange(1,2) slices:slice]);
    CHECK(![t newTextureViewWithPixelFormat:format textureType:MTLTextureType2D levels:NSMakeRange(3,2) slices:slice]);
    CHECK(![t newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm]);
    desc.mipmapLevelCount=5;
    CHECK(![device newTextureWithDescriptor:desc]);
    desc.mipmapLevelCount=4;
    desc.usage|=MTLTextureUsageRenderTarget;
    CHECK(![device newTextureWithDescriptor:desc]);
    std::puts("PASS private 8x8 RGBA16F pyramid: four sampled/storage descriptors, nested views and bounds");
}

static void sharedMipStorageMasked(xMetalDevice *d, xMetalCommandQueue *queue, TimelineChannel &trace)
{
    trace.allow(2);
    auto sd=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                               width:64 height:64 mipmapped:YES];
    sd.mipmapLevelCount=3;
    sd.storageMode=MTLStorageModeShared;
    sd.usage=MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    auto sharedMip=[d newTextureWithDescriptor:sd];
    auto pd=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                               width:64 height:64 mipmapped:NO];
    pd.storageMode=MTLStorageModePrivate;
    pd.usage=MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    auto priv=[d newTextureWithDescriptor:pd];
    CHECK(sharedMip && priv);
    unsigned copies=0;
    trace.inspect=[&](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
        auto data=reinterpret_cast<const uint32_t *>(host.translate(ib.iova,ib.bytes,1));
        CHECK(ib2_test::walk(data,ib.bytes/4,[&](size_t,bool,uint32_t key,const uint32_t *,unsigned){
            if (!key) return true;
            if (key==44) ++copies;
            return true;
        }));
    };
    auto cmd=[queue commandBuffer];
    auto e=[cmd blitCommandEncoder];
    [e copyFromTexture:sharedMip sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
            sourceSize:MTLSizeMake(64,64,1) toTexture:priv destinationSlice:0 destinationLevel:0
     destinationOrigin:MTLOriginMake(0,0,0)];
    [e copyFromTexture:priv sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
            sourceSize:MTLSizeMake(64,64,1) toTexture:sharedMip destinationSlice:0 destinationLevel:0
     destinationOrigin:MTLOriginMake(0,0,0)];
    [e endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(cmd.status==MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence && copies==2);
    trace.inspect=nullptr;
    std::puts("PASS shared RW mip root masks Storage bit for A2D copyRegion");
}

int main(int argc,char **argv)
{
    CHECK(argc==1 || argc==2);
    @autoreleasepool {
        Capture capture{};
        auto channel=std::make_unique<TimelineChannel>();
        auto *trace=channel.get();
        trace->host.device.va_size=64u<<20;
        trace->host.params.max_bo_bytes=4u<<20;
        trace->inspect=[&](HostChannel &h,const NativeAdrenoAbiSubmitBuffer &ib){ capture.inspect(h,ib); };
        trace->allow(20);
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto d=[[xMetalDevice alloc] initWithSession:std::move(session)];
        auto queue=[d newCommandQueue];
        struct Case { MTLPixelFormat format; unsigned width,height,levels; };
        constexpr Case cases[]={{MTLPixelFormatBGRA8Unorm,776,24,10},{MTLPixelFormatRG8Unorm,776,24,10},
            {MTLPixelFormatR8Unorm,776,24,10},{MTLPixelFormatRGBA16Float,64,64,4},{MTLPixelFormatRGBA16Float,128,64,4}};
        for (auto [f,width,height,levels]:cases) @autoreleasepool {
            auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:width height:height mipmapped:YES];
            desc.mipmapLevelCount=levels;
            desc.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
            desc.storageMode=MTLStorageModePrivate;
            auto a=[d newTextureWithDescriptor:desc];
            desc.allowGPUOptimizedContents=NO;
            auto b=[d newTextureWithDescriptor:desc];
            CHECK(a && b && a.mipmapLevelCount==levels && b.mipmapLevelCount==levels);
            capture.half=f==MTLPixelFormatRGBA16Float;
            capture.levels=levels;
            if (capture.half) {
                b=[b newTextureViewWithPixelFormat:f textureType:MTLTextureType2D
                                             levels:NSMakeRange(1,2) slices:NSMakeRange(0,1)];
                CHECK(b && b.mipBase==1 && b.width==width/2 && b.height==height/2);
            }
            for (unsigned i=0;i<levels;++i) capture.a[i]=plane(a,i);
            capture.b=plane(b,0);
            CHECK(bool(capture.a[0].flags)==(f!=MTLPixelFormatR8Unorm) && !capture.b.flags);
            const unsigned edge=unsigned(std::min(a.width,b.width))-8;
            for (const auto [x,y]:{std::pair{8u,8u},std::pair{4u,4u},std::pair{0u,0u},
                                    std::pair{edge,8u},std::pair{edge+1,8u}}) {
                const bool inBounds=x<=edge;
                capture.count=capture.stores=0;
                capture.destinationOrigin=x|(y<<16);
                auto cmd=f==MTLPixelFormatRG8Unorm ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
                for (auto t:{a,b}) {
                    auto p=[MTLRenderPassDescriptor renderPassDescriptor];
                    p.colorAttachments[0].loadAction=MTLLoadActionClear;
                    p.colorAttachments[0].storeAction=MTLStoreActionStore;
                    auto enc=[cmd renderCommandEncoderWithDescriptor:p colorTexture:t];
                    CHECK(enc);
                    [enc endEncoding];
                }
                auto blit=[cmd blitCommandEncoder];
                for (unsigned i=0;i<4;++i)
                    [blit copyFromTexture:(i&1?b:a) sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
                       sourceSize:MTLSizeMake(8,8,1) toTexture:(i&2?b:a) destinationSlice:0 destinationLevel:0
                       destinationOrigin:MTLOriginMake(x,y,0)];
                [blit generateMipmapsForTexture:a];
                [blit endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                if (inBounds) {
                    CHECK(cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence && !cmd.error);
                    CHECK(capture.stores==2 && capture.count==5);
                } else {
                    CHECK(cmd.status==MTLCommandBufferStatusError && !cmd.submittedFence && cmd.error);
                    CHECK(!capture.stores && !capture.count);
                }
            }
        }
        CHECK(trace->snapshot().submissions==20);
        std::puts("PASS private BGRA8/RG8/R8/RGBA16F GMEM to A2D: 40 stores, 80 region copies, 40 staged including 20 overlapping, 132 mip steps, 5 out-of-bounds rejected");
        trace->allow(13);
        for (unsigned slot:{0,1,3,5,9,11}) @autoreleasepool { sampledPetal(d,queue,*trace,slot); }
        CHECK(trace->snapshot().submissions==33 && !d.currentAllocatedSize);
        privateLevelTransfers(d,queue,*trace);
        CHECK(trace->snapshot().submissions==37 && !d.currentAllocatedSize);
        ownedResolves(d,queue,*trace);
        sampledTransfers(d,queue,*trace);
        @autoreleasepool { privateStorageMips(d,*trace,argv[1]); }
        sharedMipStorageMasked(d,queue,*trace);
        repeatedOverlappingCopy(d,queue,*trace);
    }
}
