// SPDX-License-Identifier: BSD-2-Clause-Patent
// Metal encoders operating on the real 24A446 QuartzCore library. No simulated
// shader execution. Inspect command words and resident views before retirement.
#import "../xMetalTile.h"
#import "../xMetalRender.h"
#import "../RecordedWork.hpp"
#import "../System/LibraryFiles.h"
#include "../NativeAllocation.hpp"
#include "../NativePrograms.hpp"
#include "A840GeneralCompute.hpp"
#include "TimelineChannel.hpp"
#include <array>
#include <map>
#include <set>
#include <string>
#include <vector>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
namespace air=xmetal::air;
namespace cs=sm8850gpu::compute;
@interface xMetalDevice (QuartzTests)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalLibrary (QuartzTests)
- (const air::Library *)catalog;
@end
@interface xMetalComputePipelineState (QuartzTests)
@property(nonatomic,readonly) BOOL isGeneralCompute;
@property(nonatomic,readonly) BOOL isIndirectCompute;
- (const air::GeneralComputeLayout *)generalTemplate;
- (LiveProgram)generalVariantForLocalSize:(std::array<uint32_t,3>)localSize
                           storageFormats:(const std::array<air::TextureFormat,128> &)formats
                         threadgroupBytes:(const std::array<uint32_t,31> &)tg
                           nonUniformGrid:(BOOL)partial status:(IOReturn *)error;
@end

namespace {
struct Spec {
    const char *name;
    unsigned tile, local, scale=1, taps=0, sums=0;
};
constexpr Spec kernels[]={
    {"tile_downsample_4",16,8,4}, {"tile_downsample_8",16,4,8},
    {"tile_simd_blur_5",32,32,1,5}, {"tile_simd_blur_7",32,32,1,7},
    {"tile_simd_blur_11",32,32,1,11}, {"tile_simd_blur_15",32,32,1,15},
    {"tile_simd_blur_19",32,32,1,19}, {"tile_simd_blur_23",32,32,1,23},
    {"tile_simd_blur_27",32,32,1,27},
    {"tile_average_luma",32,16,1,0,8}, {"tile_average_luma_quad",32,8,1,0,16},
};

// A lane and its three xor peers must jointly visit a square, and exactly
// one quad may write each reduced pixel, including across group boundaries.
void checkCoverage(const Spec &k)
{
    if (k.scale==1) return;
    std::array<unsigned,64*64> reads{},writes{};
    for (unsigned gy=0;gy<4;++gy) for (unsigned gx=0;gx<4;++gx)
    for (unsigned lane=0;lane<k.local*k.local;++lane) {
        const unsigned q=lane/4, w=k.local/2;
        const unsigned x=gx*k.local+2*(q%w)+(lane&1);
        const unsigned y=gy*k.local+2*(q/w)+((lane>>1)&1);
        if (!(lane&3)) ++writes[(y/2)*64+x/2];
        for (unsigned j=0;j<k.scale/2;++j) for (unsigned i=0;i<k.scale/2;++i)
            ++reads[(y*k.scale/2+j)*64+x*k.scale/2+i];
    }
    for (unsigned i=0;i<64*64;++i) {
        CHECK(reads[i]==1);
        CHECK(writes[i]==unsigned(i/64<64/k.scale && i%64<64/k.scale));
    }
}

struct Wire {
    const Spec *spec=nullptr;
    uint64_t src=0, dst=0;
    unsigned count=0;
    bool vertical=false, partial=false;
    void inspect(HostChannel &host, const NativeAdrenoAbiSubmitBuffer &ib)
    {
        CHECK(spec && src && dst && dst!=src);
        const auto &k=*spec;
        std::map<unsigned,uint32_t> regs;
        auto words=reinterpret_cast<const uint32_t *>(host.translate(ib.iova,ib.bytes,1));
        unsigned launches=0;
        auto address=[](const uint32_t *p) {return uint64_t(p[0])|(uint64_t(p[1]&0x1ffffu)<<32);};
        for (unsigned i=0;i<ib.bytes/4;) {
            const uint32_t packet=words[i++], type=packet>>28, n=packet&(type==4?127:16383);
            CHECK((type==4 || type==7) && i+n<=ib.bytes/4);
            if (type==4) {
                for (unsigned j=0;j<n;++j) regs[((packet>>8)&0x3ffff)+j]=words[i+j];
            } else if (((packet>>16)&127)==0x33) {
                const unsigned groups=64/k.tile;
                CHECK(n==4 && words[i+1]==groups && words[i+2]==groups && words[i+3]==1);
                CHECK(regs.at(0xa9d4)==(3u|((k.local-1)<<2)|((k.local-1)<<12)));
                CHECK(regs.at(0xa9d5)==groups*k.local && regs.at(0xa9d7)==groups*k.local);
                CHECK(regs.at(0xa9ba)==1 && regs.at(0xaa00)==(k.sums?2u:3u));
                auto table=[&](unsigned r,unsigned slots) {
                    auto base=regs.at(r)|(uint64_t(regs.at(r+1))<<32);
                    return reinterpret_cast<const uint32_t *>(host.translate(base,slots*64,1));
                };
                const auto *sample=table(0xa9e6,1), *uav=table(0xa9f8,regs.at(0xaa00));
                CHECK(address(sample)==src);
                CHECK(address(uav+16*(k.sums?1:2))==dst);
                CHECK(address(uav) && address(uav)!=src && address(uav)!=dst);
                const auto *params=reinterpret_cast<const uint16_t *>(host.translate(address(uav),72,3));
                if (k.sums) {
                    if (partial) CHECK(params[0]==13 && params[1]==11 && params[2]==5);
                    else CHECK(params[0]==64 && params[1]==64 && params[2]==2);
                    CHECK(uav[2]==2 && uav[18]==(partial?7:4)*k.sums*2);
                } else {
                    CHECK(address(uav+16)==address(uav)+16);
                    CHECK(!params[0] && !params[1]);
                    if (k.taps) {
                        CHECK(params[2]==(vertical?0:32) && params[3]==(vertical?32:0));
                        CHECK(params[4]==!vertical && params[5]==0x3c00);
                        for (unsigned i=0;i<k.taps;++i)
                            CHECK(params[8+i]==(i==k.taps/2?0x3c00:0));
                        CHECK(!params[8+k.taps]);
                    } else CHECK(params[8]==0x3c00 && !params[9]);
                }
                CHECK(host.translate(src,4,3) && host.translate(dst,k.sums?(partial?7:4)*k.sums*8:4,3));
                ++launches;
            }
            i+=n;
        }
        if (partial && !launches) return; // Blit, attachment clear or render barrier.
        CHECK(launches==1);
        ++count;
    }
};

xMetalTexture *texture(xMetalDevice *d,MTLPixelFormat format,unsigned width,unsigned height,MTLTextureUsage usage)
{
    auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
    desc.storageMode=MTLStorageModeShared;
    desc.usage=usage;
    auto t=[d newTextureWithDescriptor:desc];
    CHECK(t && t.backing);
    return t;
}

void exercise(xMetalLibrary *library,xMetalCommandQueue *queue,Wire &wire,const Spec &k,MTLPixelFormat format)
{
    auto d=library.device;
    const bool vertical=format==MTLPixelFormatBGRA8Unorm;
    auto fn=[library newFunctionWithName:[NSString stringWithUTF8String:k.name]];
    auto pd=[MTLTileRenderPipelineDescriptor new];
    pd.colorAttachments[0].pixelFormat=format;
    NSError *error=nil;
    auto state=[d newRenderPipelineStateWithTileDescriptor:pd tileFunction:fn error:&error];
    if (error) NSLog(@"%s %@",k.name,error);
    CHECK(fn && state && !error && state.maxTotalThreadsPerThreadgroup>=k.local*k.local);
    auto color=texture(d,format,64,64,MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead);
    xMetalTexture *tex=nil;
    xMetalBuffer *sums=nil;
    if (k.sums) sums=[d newBufferWithLength:4*k.sums*8+16 options:0];
    else if (k.taps) tex=texture(d,format,vertical?64:96,vertical?96:64,MTLTextureUsageShaderRead);
    else tex=texture(d,format,64/k.scale,64/k.scale,MTLTextureUsageShaderWrite);
    wire.spec=&k; wire.vertical=vertical;
    wire.src=(k.taps?tex:color).backing->gpuAddress();
    wire.dst=k.sums?sums.gpuAddress+16:(k.taps?color:tex).backing->gpuAddress();
    for (unsigned mode=0;mode<5;++mode) @autoreleasepool {
        const auto prev=wire.count;
        auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
        pass.tileWidth=pass.tileHeight=k.tile;
        pass.colorAttachments[0].loadAction=MTLLoadActionLoad;
        pass.colorAttachments[0].storeAction=MTLStoreActionStore;
        auto cmd=[queue commandBuffer];
        auto r=[cmd tileRenderCommandEncoderWithDescriptor:pass colorTexture:color];
        CHECK(r && r.tileWidth==k.tile && r.tileHeight==k.tile);
        [r setRenderPipelineState:state];
        auto bind=[&](const void *data, NSUInteger n, unsigned slot) {
            if (!vertical) [r setTileBytes:data length:n atIndex:slot];
            else {
                auto b=[d newBufferWithLength:n+8 options:0];
                CHECK(b && b.contents);
                std::memcpy(static_cast<unsigned char *>(b.contents)+8,data,n);
                [r setTileBuffer:b offset:8 atIndex:slot];
            }
        };
        if (tex && mode!=1) [r setTileTexture:mode==4?color:tex atIndex:0];
        if (k.sums) {
            uint16_t params[]={64,64,uint16_t(mode==3?1:2),0};
            bind(params,sizeof(params),0);
            if (mode!=1) [r setTileBuffer:sums offset:mode==4?24:16 atIndex:2];
        } else if (k.taps) {
            uint16_t params[]={0,0,uint16_t(vertical?0:32),uint16_t(vertical?32:0),uint16_t(!vertical),0x3c00};
            std::vector<uint16_t> coefficients(k.taps,0);
            coefficients[k.taps/2]=0x3c00;
            bind(params,sizeof(params),0);
            bind(coefficients.data(),2*(k.taps-unsigned(mode==3)),1);
            std::fill(coefficients.begin(),coefficients.end(),0);
        } else {
            uint16_t offset[]={uint16_t(mode==3),0},gain=0x3c00;
            bind(offset,sizeof(offset),9);
            bind(&gain,2,6);
        }
        [r dispatchThreadsPerTile:MTLSizeMake(mode==2?k.local/2:k.local,k.local,1)];
        [r endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        if ((!mode)!=(cmd.status==MTLCommandBufferStatusCompleted)) NSLog(@"%s mode %u %@",k.name,mode,cmd.error);
        CHECK((cmd.status==MTLCommandBufferStatusCompleted)==(!mode) && bool(cmd.submittedFence)==(!mode));
        CHECK(wire.count==prev+unsigned(!mode));
    }
    std::printf("PASS %s %s local=%u tile=%u, PM4 views and four rejections\n",
                k.name,vertical?"BGRA":"RGBA",k.local,k.tile);
}

void partialLuma(xMetalLibrary *lib,xMetalCommandQueue *queue,Wire &wire,const Spec &k)
{
    // Two by two tiles, but only a 13x11 area is active. Even the empty
    // groups write partial sums at stride 5, ending after block 6.
    auto d=lib.device;
    auto fmt=MTLPixelFormatBGRA8Unorm;
    auto pd=[MTLTileRenderPipelineDescriptor new];
    pd.colorAttachments[0].pixelFormat=fmt;
    NSError *error=nil;
    auto fn=[lib newFunctionWithName:[NSString stringWithUTF8String:k.name]];
    auto state=[d newRenderPipelineStateWithTileDescriptor:pd tileFunction:fn error:&error];
    CHECK(state && !error);
    auto attachment=texture(d,fmt,53,39,MTLTextureUsageRenderTarget);
    wire.spec=&k;
    wire.src=attachment.backing->gpuAddress();
    wire.partial=true;
    const uint32_t bytes=7*k.sums*8;
    for (unsigned mode=0;mode<10;++mode) @autoreleasepool {
        auto out=[d newBufferWithLength:16+bytes-unsigned(mode==3) options:0];
        auto src=[d newBufferWithLength:16 options:0];
        auto uniform=[d newBufferWithLength:16 options:0];
        CHECK(out && src && uniform);
        uint16_t params[]={13,11,5,0};
        auto cmd=[queue commandBufferWithUnretainedReferences];
        auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
        pass.tileWidth=pass.tileHeight=k.tile;
        pass.colorAttachments[0].loadAction=mode==1 ? MTLLoadActionClear : MTLLoadActionLoad;
        pass.colorAttachments[0].storeAction=MTLStoreActionStore;
        if (!mode) {
            std::memcpy(src.contents,params,sizeof(params));
            std::memset(uniform.contents,0,16);
            auto blit=[cmd blitCommandEncoder];
            [blit copyFromBuffer:src sourceOffset:0 toBuffer:uniform destinationOffset:8 size:8];
            [blit endEncoding];
        }
        id<MTLRenderCommandEncoder> r=mode==1 || mode==2 ?
            (id)[cmd renderCommandEncoderWithDescriptor:pass colorTexture:attachment] :
            (id)[cmd tileRenderCommandEncoderWithDescriptor:pass colorTexture:attachment];
        CHECK(r && r.tileWidth==k.tile && r.tileHeight==k.tile);
        [r setRenderPipelineState:(id)state];
        // Adjacent regions on one BO are legal, overlapping regions are not.
        auto input=mode==2 || mode==6 ? out : uniform;
        const NSUInteger offset=mode==4 ? 4 : mode==6 ? 16 : 8;
        [r setTileBuffer:(id)input offset:offset atIndex:0];
        [r setTileBuffer:(id)out offset:mode==5 ? 12 : 16 atIndex:2];
        [r dispatchThreadsPerTile:MTLSizeMake(k.local,k.local,1)];
        [r endEncoding];
        if (mode==7) params[0]=54;
        if (mode==8) params[1]=40;
        if (mode==9) params[2]=1;
        if (mode) std::memcpy(static_cast<uint8_t *>(input.contents)+offset,params,sizeof(params));
        wire.dst=out.gpuAddress+16;
        auto before=wire.count;
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK((!cmd.error)==(mode<3) && bool(cmd.submittedFence)==(mode<3));
        CHECK(wire.count==before+unsigned(mode<3));
        CHECK(out && uniform && src && attachment && state);
    }
    wire.partial=false;
}

// Do not count a deferred MTLComputePipelineState until we have a concrete
// supported program. A Metal tile function has a separate factory.
void factories(xMetalLibrary *library)
{
    unsigned eager=0, general=0, tiles=0;
    std::set<std::string> seen;
    for (auto &entry:library.catalog->entries()) @autoreleasepool {
        if (entry.stage!=air::Stage::Kernel) continue;
        air::FunctionInfo info;
        std::string why;
        CHECK(library.catalog->reflect(entry.name,info,why));
        if (!info.constants.empty()) continue;
        CHECK(seen.insert(entry.name).second);
        auto name=[NSString stringWithUTF8String:entry.name.c_str()];
        auto fn=[library newFunctionWithName:name];
        CHECK(fn);
        NSError *error=nil;
        const char *route=nullptr;
        unsigned threads=0;
        if (entry.name.rfind("tile_",0)==0) {
            for (auto format:{MTLPixelFormatRGBA8Unorm,MTLPixelFormatBGRA8Unorm}) {
                auto desc=[MTLTileRenderPipelineDescriptor new];
                desc.colorAttachments[0].pixelFormat=format;
                auto state=[library.device newRenderPipelineStateWithTileDescriptor:desc tileFunction:fn error:&error];
                if (error) NSLog(@"%@ %@",name,error);
                CHECK(state && !error && state.colorPixelFormat==format);
            }
            ++tiles;
            route="tile";
        } else {
            auto state=[library.device newComputePipelineStateWithFunction:fn error:&error];
            if (error) NSLog(@"%@ %@",name,error);
            CHECK(state && !error && !state.isIndirectCompute);
            if (state.isGeneralCompute) {
                auto tpl=state.generalTemplate;
                CHECK(tpl);
                std::array<uint32_t,31> tg{};
                std::array<air::TextureFormat,128> formats{};
                for (auto &slot:tpl->storages)
                    formats.at(slot.index)=slot.unsignedInteger?air::TextureFormat::R16Uint:air::TextureFormat::RGBA8Unorm;
                for (auto &slot:tpl->threadgroupMemory) tg.at(slot.index)=(slot.bytes+15)&~15u;
                const bool pair=entry.name=="variable_blur_copy_base_mip_compute";
                for (unsigned side:{8u,16u,20u,32u}) {
                    IOReturn result=0;
                    auto p=[state generalVariantForLocalSize:(std::array<uint32_t,3>{side,side,1})
                                              storageFormats:formats threadgroupBytes:tg nonUniformGrid:NO status:&result];
                    if (pair) CHECK(bool(p)==(side==20));
                    if (!p) continue;
                    CHECK(p->primary && cs::supportsGeneralCompute(*p->primary));
                    if (!threads) threads=side;
                    if (!pair) break;
                }
                CHECK(threads);
                ++general;
                route="general";
            } else {
                ++eager;
                route="eager";
            }
        }
        std::printf("QC52\t%s\t%s\t%u\n",entry.name.c_str(),route,threads);
    }
    CHECK(seen.size()==52 && tiles==13 && eager+general+tiles==52);
    std::printf("PASS QuartzCore no-constant kernel pipelines 52/52, %u eager, %u concrete general, %u tile\n",
                eager,general,tiles);
}
} // namespace

int main(int argc,char **argv)
{
    CHECK(argc==2);
    @autoreleasepool {
        Wire wire;
        auto channel=std::make_unique<TimelineChannel>();
        channel->host.device.va_size=256u<<20;
        channel->host.params.max_bo_bytes=32u<<20;
        channel->inspect=[&](HostChannel &h,const NativeAdrenoAbiSubmitBuffer &ib){wire.inspect(h,ib);};
        channel->allow(32);
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto d=[[xMetalDevice alloc] initWithSession:std::move(session)];
        NSError *error=nil;
        auto lib=[d newLibraryWithFile:[NSString stringWithUTF8String:argv[1]] error:&error];
        CHECK(lib && !error);
        factories(lib);
        auto q=[d newCommandQueue];
        for (const auto &k:kernels) {
            checkCoverage(k);
            for (auto fmt:{MTLPixelFormatRGBA8Unorm,MTLPixelFormatBGRA8Unorm})
                @autoreleasepool {exercise(lib,q,wire,k,fmt);}
        }
        CHECK(wire.count==22);
        std::puts("PASS QuartzCore 11 implicit tile kernels, 22 submissions and 88 invalid dispatches");
        for (const auto &k:kernels) if (k.sums) partialLuma(lib,q,wire,k);
        CHECK(wire.count==28);
        std::puts("PASS QuartzCore partial luma tiles, 6 submissions and 14 invalid dispatches, blit and render reload");
    }
}
